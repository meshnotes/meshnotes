# Mesh Notes - Network Protocol Design

## Overview

Mesh Notes uses a custom P2P protocol built on UDP with a reliability layer. The stack has three layers: network, overlay, and application.

## Relay version-tree conflict handshake

Implemented in `packages/libp2p/lib/application/version_chain_api.dart`, `packages/server/lib/relay_application.dart`, and `packages/server/lib/server_db.dart`.
All messages below use the existing `publish` application type and signed `UncipherMessage` transport envelope; the transport signature remains `sign(hash(data))`.

- A first owner-signed `version_chain` publish, a repeated publish of the accepted head, or a `version_tree_resolve` whose `resolved_version` is the accepted head, is recorded in `pending_version_claims`. This is not the steady head. `latest_versions`, `latest_publish_payloads`, and `version_trees` stay as they are, and the relay queries the claimed `version_tree` (and still offers when the version object is missing).
- A different ordinary publish is rejected without changing accepted metadata, raw publish, or tree. The relay signs a reply body:
  `{"type":"version_tree_conflict","conflict_version":"current-head","owner":"owner-public-key"}`.
- On each fresh conflict, the App checks its current head's DAG (including deprecated ancestors), not mere presence in the local database. It retains no conflict for later publishes. Only if the conflict is included may it send a resolve with a publish for that same checked head:
  `{"type":"version_tree_resolve","resolved_version":"current-head","publish":"<complete original owner-signed version_chain JSON string>"}`.
  `publish` is a string (including the original `sign`), not a reconstructed object. Do not add `resolved_version` to the inner publish or its messages.
- Otherwise the App requests `version_tree`, synchronizes missing objects, and merges before publishing a DAG that contains the conflict.
- The relay verifies the transport sender against the connected node and the inner signature/owner. A resolve whose `resolved_version` is not the accepted head gets a fresh conflict and does not become pending. A resolve cannot initialize an empty relay.
- While a pending claim is unfinished, another version is ignored. The claim is cancelled when it is older than 10 minutes or 5 `version_tree` queries have already been sent (`pendingTimeoutMs` and `maxPendingQueries` on `RelayApplication`). The next valid publish can then start a new claim. The periodic relay timer also expires claims and retries the query while the owner is still connected.
- The steady head, raw publish, and `version_tree` are replaced together only when a `version_tree` provide matches the pending claim (`sub_key` and, when the claim has one, timestamp). Until that provide arrives, peers can still sync the previously stored tree. Delayed or unapproved tree provides cannot replace it.
- Relay `provide` validates both batch and resource owner signatures; `query` and `apply` also require a valid signature and connected-node owner match.

Compatibility: Apps uploading trees to this relay must populate `version_tree.sub_key`; legacy empty-sub-key uploads are rejected rather than risking rollback. Ordinary same-user App publish behavior is unchanged.

## Protocol Stack

```
┌─────────────────────────────────┐
│   Application Layer (Village)   │  Application: version sync, resource exchange
├─────────────────────────────────┤
│   Overlay Layer (VillageOverlay)│  Overlay: node discovery, connection mgmt
├─────────────────────────────────┤
│   Network Layer (SOTP)          │  Network: reliable transport, packets
├─────────────────────────────────┤
│   UDP Sockets                   │  Transport: raw UDP packets
└─────────────────────────────────┘
```

**Location**: [packages/libp2p/lib/](../packages/libp2p/lib/)

## Network Layer (SOTP)

### Packet structure

**Location**: [packages/libp2p/lib/network/protocol/packet.dart](../packages/libp2p/lib/network/protocol/packet.dart)

#### PacketHeader

```dart
class PacketHeader {
  PacketType type;          // Packet type (4 bytes)
  int destConnectionId;     // Destination connection ID (4 bytes)
  int packetNumber;         // Packet sequence (4 bytes)
}
```

**Total size**: 12 bytes

#### PacketType

```dart
enum PacketType {
  connect,      // 0: connect request
  connectAck,   // 1: connect ack
  connected,    // 2: connection established
  data,         // 3: data
  announce,     // 4: LAN announce
  announceAck,  // 5: announce ack
  bye,          // 6: close connection
}
```

### Packet types

#### 1. PacketConnect

```dart
class PacketConnect extends Packet {
  int sourceConnectionId;   // Source connection ID
}
```

**Flow**:
```
A → B: PacketConnect(sourceConnectionId=123)
B → A: PacketConnectAck(destConnectionId=123, sourceConnectionId=456)
A → B: PacketConnected(destConnectionId=456)
```

#### 2. PacketConnectAck

```dart
class PacketConnectAck extends Packet {
  int sourceConnectionId;   // Source connection ID
}
```

#### 3. PacketConnected

```dart
class PacketConnected extends Packet {
  // no extra fields
}
```

After this, both sides can send data packets.

#### 4. PacketData

```dart
class PacketData extends Packet {
  List<Frame> frames;       // Frame list
}
```

**Frame structure**:
```dart
class Frame {
  int id;                   // Frame ID (2 bytes)
  bool isEnd;               // Last frame flag (1 bit)
  Uint8List data;           // Payload (variable)
}
```

**Large payloads**:
- Split data into multiple frames
- Max frame size 1400 bytes
- Reassemble via `id` and `isEnd`

#### 5. PacketAnnounce

```dart
class PacketAnnounce extends Packet {
  String ip;                // IP address
  int port;                 // Port
  String deviceId;          // Device ID
}
```

**Purpose**:
- Broadcast presence on LAN
- Auto-discover peers
- Uses Bonjour/mDNS

#### 6. PacketAnnounceAck

```dart
class PacketAnnounceAck extends Packet {
  String ip;                // IP address
  int port;                 // Port
  String deviceId;          // Device ID
}
```

#### 7. PacketBye

```dart
class PacketBye extends Packet {
  String tag;               // Reason tag
}
```

**Reasons**:
- `"user"`: user initiated
- `"timeout"`: timeout
- `"error"`: error

### Reliability

**Location**: [packages/libp2p/lib/network/network_layer.dart](../packages/libp2p/lib/network/network_layer.dart)

#### Connection management

For an incoming `connect` at the same IP/UDP port, compare its `sourceConnectionId` with the existing peer's **destination** ID:
- Same ID: ignore a duplicate on an established session; resend `connectAck` on an establishing session.
- Different ID: remove the old session, clear its handshake retries and notify its disconnect callback before creating a fresh peer. Do not send `bye` during replacement.
- An invalid/shutdown record must not block a new handshake, even with the same ID. A simultaneous outgoing handshake whose remote ID is still zero is reused and learns the incoming ID.

`connectAck`/`connected` must match the endpoint and session IDs, so delayed old handshake packets cannot establish or retarget the replacement.
Connection-pool removal checks peer identity; overlay disconnect callbacks also match the peer instance, not merely its address.
This avoids waiting for heartbeat expiry after a client restarts on the same UDP endpoint. Connection IDs are not authentication or replay protection.

```dart
class Connection {
  int connectionId;         // Connection ID
  InternetAddress address;  // Remote address
  int port;                 // Remote port
  ConnectionStatus status;  // Status
  int lastPacketNumber;     // Last sequence number
  Timer? keepAliveTimer;    // Keep-alive timer
}

enum ConnectionStatus {
  connecting,
  connected,
  closed,
}
```

#### Packet numbers

Every packet has a unique sequence used for:
- Loss detection
- Retransmission
- Ordering

```dart
int _nextPacketNumber = 0;

void sendPacket(Packet packet) {
  packet.header.packetNumber = _nextPacketNumber++;
  _socket.send(packet.encode(), address, port);
}
```

#### Keep-alive

```dart
Timer.periodic(Duration(seconds: 5), (timer) {
  for (var conn in _connections.values) {
    if (conn.isConnected) {
      // Send empty payload as heartbeat
      sendData(conn.connectionId, Uint8List(0));
    }
  }
});
```

## Overlay Layer

**Location**: [packages/libp2p/lib/overlay/overlay_layer.dart](../packages/libp2p/lib/overlay/overlay_layer.dart)

### Node model

#### VillagerNode

```dart
class VillagerNode {
  String id;                // Node ID (public key)
  InternetAddress? address; // IP address
  int? port;                // Port
  VillagerStatus status;    // Node status
  Peer? peer;               // Underlying connection
  DateTime lastSeen;        // Last active time
}

enum VillagerStatus {
  unknown,
  resolveFailed,
  resolved,
  contacting,   // Connecting or waiting for the peer's Hello after transport connects.
  keepInTouch,  // Overlay has accepted the peer's Hello.
  lostContact,
}
```

### Node discovery

#### 1. LAN discovery (mDNS/Bonjour)

```dart
class BonjourDiscovery {
  Future<void> startAdvertising() async {
    // Broadcast our service
    final service = BonsoirService(
      name: _deviceId,
      type: '_meshnotes._udp',
      port: _port,
    );
    final broadcast = BonsoirBroadcast(service: service);
    await broadcast.initialize();
    await broadcast.start();
  }

  Future<void> startDiscovery() async {
    // Listen for other services
    final discovery = BonsoirDiscovery(type: '_meshnotes._udp');
    await discovery.initialize();
    discovery.eventStream!.listen((event) {
      switch(event) {
        case BonsoirDiscoveryServiceFoundEvent():
          event.service.resolve(discovery.serviceResolver);
        case BonsoirDiscoveryServiceResolvedEvent():
          _onServiceFound(event.service);
        default:
          break;
      }
    });
    await discovery.start();
  }
}
```

#### 2. Manual peers (Sponsor)

The `Allow sending data to public server` (`allow_sending_to_public_server`) setting controls whether peer-to-peer business sync data is allowed to be transmitted to nodes with different user public keys. If disabled, the client filters outgoing messages to only send to peers having matching user public keys. Standalone relay servers pass the overlay option as enabled so the server side can store/query data for any user public key, while app-side receive/merge handling still keeps the default current-user-only data boundary.

```dart
class SponsorManager {
  List<Sponsor> sponsors = [];  // Manually configured peers

  void addSponsor(String ip, int port) {
    sponsors.add(Sponsor(ip: ip, port: port));
  }

  void connectToSponsors() {
    for (var sponsor in sponsors) {
      _overlay.connectTo(sponsor.ip, sponsor.port);
    }
  }
}
```

### Connection management

#### Hello message

Peers send Hello after connecting to introduce themselves:

```dart
class HelloMessage {
  String deviceId;          // Device ID
  String publicKey;         // Public key
  String deviceName;        // Device name
  String version;           // Protocol version
}
```

The current Hello payload contains `device_id`, `name` (the display name), and `public`. It declares identity; it does not prove key ownership. Overlay does not perform signature authentication or introduce another authentication layer. Existing business-message signature checks remain unchanged.

**Session acceptance and replacement**

- On receiving Hello, the new connection directly replaces existing sessions with the same **public key + device ID**, even when the endpoint changes. No signature proof is required. Different public keys or devices remain independent.
- Retired sessions are removed from the connection pool and their callbacks are detached; stale data, failure, and disconnect callbacks cannot affect the replacement.
- A different connection ID at the same IP + port starts a candidate without first closing the existing connection. Duplicate handshakes for the same session and simultaneous LAN handshakes reuse the existing transport session.
- Hello identification has a 15-second deadline. A connection that never sends a valid Hello does not evict an identified session; configured sponsors remain retryable.

Reference: `packages/libp2p/lib/overlay/overlay_msg.dart` and `overlay_layer.dart`.

#### Health check

```dart
Timer.periodic(Duration(seconds: 5), (timer) {
  for (var node in _nodes.values) {
    if (node.status == VillagerStatus.keepInTouch) {
      final timeSinceLastSeen = DateTime.now().difference(node.lastSeen);
      if (timeSinceLastSeen > Duration(seconds: 30)) {
        node.status = VillagerStatus.lostContact;
        _attemptReconnect(node);
      }
    }
  }
});
```

#### Reconnect

Configured sponsor nodes are upper nodes and reconnect after either an initial failure or a lost connection. Nodes created from inbound connections are not upper nodes,
so disconnecting them removes them instead of making the accepting peer reconnect back. Standalone relay servers likewise remove an active-connection entry whenever
its node leaves `keepInTouch`, regardless of the specific failure status.

Reconnect candidates stay `contacting` until Hello identifies their public key and device ID, then become `keepInTouch` without signature authentication. Mobile foreground recovery also rebinds UDP and restarts Bonjour, as described in [Platform-Specific](04-platform-specific.md#lifecycle-listener).

## Application Layer

**Location**: [packages/libp2p/lib/application/village.dart](../packages/libp2p/lib/application/village.dart)

### Message types

```dart
enum AppMessageType {
  provideAppType,   // 0: provide resources
  queryAppType,     // 1: query resources
  publishAppType,   // 2: publish message
}
```

#### 1. Provide

Respond to queries with requested resources:

```dart
class ProvideMessage {
  AppMessageType type = AppMessageType.provideAppType;
  List<Resource> resources;
}

class Resource {
  String id;                // Resource ID (hash)
  Uint8List data;           // Content
}
```

#### 2. Query

Request specific resources:

```dart
class QueryMessage {
  AppMessageType type = AppMessageType.queryAppType;
  List<String> resourceIds; // Requested resource IDs
}
```

#### 3. Publish

Broadcast a message to all peers:

```dart
class PublishMessage {
  AppMessageType type = AppMessageType.publishAppType;
  String topic;             // Topic
  Uint8List data;           // Payload
}
```

### Version sync protocol

**Location**: [lib/net/net_isolate.dart](../lib/net/net_isolate.dart)

#### Message format

All messages are signed. Uncipher messages are unencrypted control envelopes, while Cipher messages contain encrypted resource payloads:

- **UncipherMessage**: Used for unencrypted control messages (e.g. `publish`, `query`, `offer`, `apply`).
- **CipherMessage**: Used for encrypted resources (e.g. `provide` containing encrypted versions or objects).

```dart
class UncipherMessage {
  String userPublicId;      // Sender public key ('user' in JSON)
  String data;              // Payload (JSON string)
  String signature;         // signature = sign(hash(data)) ('sign' in JSON)
}
```

**Verification**:
```dart
bool verify(UncipherMessage msg) {
  final hash = HashUtil.hashText(msg.data);
  return VerifyingWrapper(msg.userPublicId).verify(hash, msg.signature);
}
```

#### Resource format (CipherMessage)

```dart
class CipherMessages {
  String userPublicId;
  List<CipherMessage> resources;
  String signature;         // sign(hash(getSignableFeature()))

}

class CipherMessage {
  String key;               // Resource key (hash)
  String subKey;            // Sub-key
  int timestamp;            // Resource timestamp
  String data;              // Encrypted content (using AES)
  String signature;         // signature = sign(hash(features))
}
```

**Encryption flow**:
```dart
String encrypt(int timestamp, String content) {
  final plaintext = '$timestamp\n$content';
  return EncryptWrapper(key).encrypt(timestamp, plaintext);
}
```

#### Sync flow

**1. Version broadcast (publish)**:
`publish` is used for unencrypted broadcasting. It includes a `type` field (currently `versionChainBroadcastType`, because the announced latest hash is the entry point of the version chain).
```dart
const String versionChainBroadcastType = 'version_chain';

// Broadcast version hash and its app-side version timestamp every 30s
Timer.periodic(Duration(seconds: 30), (timer) {
  final currentVersionHash = _getCurrentVersionHash();
  final currentVersionTimestamp = _getCurrentVersionTimestamp();
  _village.publish(jsonEncode({
    'type': versionChainBroadcastType,
    'messages': {
      'latest_version': currentVersionHash,
      'latest_version_timestamp': currentVersionTimestamp.toString(),
    }
  }));
});
```

Standalone relay servers use `latest_version_timestamp` only as an announced version-tree timestamp for comparison. If a repeated publish has the same `latest_version`, and the stored encrypted `version_tree` resource has the same resource timestamp, the server skips initiating offer/apply to avoid repeated sync loops.

**2. Offer**:
`offer` is a generic, signed, unencrypted message. The outer `UncipherMessage.data` contains a generic `Offer` JSON string. This implementation currently uses `offerTypeStorage`; storage-specific fields such as `limit` and `extra` are stored directly in `Offer.data` as a JSON map.

When a standalone relay server receives a `publish` message, it checks if it needs to sync the client's latest versions. If yes, it sends an `offer` message to the client (not encrypted):
```dart
const String offerTypeStorage = 'storage';
const String applyTypeVersion = 'version';

class Offer {
  String type; // offerTypeStorage
  String target; // data owner's public key
  Map<String, dynamic> data; // {'limit': 100, 'extra': ''}
}
```

`Offer.target` always names the **data owner** (the user whose version chain this offer is about), not the peer that currently holds a copy.

- **App only**: MeshNotes stores only the current user's data, so the app additionally requires `target` to equal the local user's public key before answering (`lib/net/net_isolate.dart` `_handleOffer` and `lib/mindeditor/controller/controller.dart` `receiveOffer`). Offers for any other `target` are ignored.
- **Server-to-server**: a relay stores objects for many users. `target` is still the data owner, **not** the receiving server's own public key. The receiving server must not require `target == self`; it uses `target` to select which owner's data to apply.

**3. Apply**:
When the MeshNotes app receives an `offer` with `type == offerTypeStorage` and `target` equal to the local user's public key, it reads storage fields directly from `Offer.data`, calculates all version hashes in its local DAG, and replies with an `Apply` message (not encrypted) containing all versions:
```dart
class Apply {
  String type; // applyTypeVersion
  Map<String, dynamic> data; // {'versions': [...]} all version hashes in the local DAG for applyTypeVersion
}
```

**4. Storage Query**:
Upon receiving the `Apply` message, the server checks which version hashes are missing from its database, and requests them from the client using `query` (not encrypted):
```dart
class RequireVersions {
  List<String> requiredVersions; // versions
}
```

**5. Storage Provide**:
The client receives the query and sends back the missing encrypted versions/objects using `provide` (`CipherMessages` containing `CipherMessage` items).

#### Query transaction completion

Implementation: `packages/libp2p/lib/application/application_api.dart`, `lib/net/net_isolate.dart`, and `packages/server/lib/relay_application.dart`.

- Transactional query/provide messages wrap their original content in a signed `TransactionMessage`, not in `AppData` headers. `RequireVersions`, `CipherMessages` and `UncipherMessage` contain no transaction fields.
- The envelope carries `transaction_id`, `status` (`request` / `partial` / `completed` / `failed`), `content_type` (`cipher` / `uncipher`), `data` (serialized inner message), optional `object_count`, `user`, and `sign`. Unknown status/content type values are rejected. Business code selects the matching inner structure by `content_type`; current sync queries require uncipher content and provides require cipher content.
- Query: `status: request`, `content_type: uncipher`, with a signed `UncipherMessage` whose data is `{"versions":["v1","v2"]}`. Responses echo the outer transaction ID with `content_type: cipher`. A generic completed transaction need not carry an object count; a completed sync response must carry the total unique object count.
- `CipherMessages.queryResponse()` directly reuses the list deduplicated once by its caller (`lib/net/net_isolate.dart`). All versions and dependencies fit in one signed inner `resources` array and one outer `completed` response. Empty replies contain `resources: []` and `object_count: 0`; response errors use `status: failed`. Partial responses remain supported without advancing the next query early. Transport fragmentation/reassembly is unchanged.
- Outer `sign` is `sign(hash(TransactionMessage.toSignableString()))`: a fixed-order JSON view of `transaction_id`, `status`, `content_type`, exact serialized `data`, optional `object_count`, and `user`, excluding `sign`. Both endpoints check the actual sender and outer signature before decoding the inner message. Inner `UncipherMessage` data signatures, `CipherMessages` resource-feature signatures and individual resource signatures remain unchanged.
- The relay allows one active query batch per connection, including `version_tree` requests. It advances only after receiving a valid completion marker, saving the advertised number of unique resources, and receiving every requested key. An early marker waits; duplicate objects/markers never increase the count. Empty or failed replies cannot silently skip missing requested versions.
- App replies return only to the requesting node/connection. The business-facing query handler in `application_api.dart` receives a plain `String transactionId`, preserved directly through business processing and isolate round trips; no connection context or opaque route token crosses the business boundary. `application_layer.dart` privately maps that ID to `_QueryReplyRoute` (original node/connection). Reply send APIs take the serialized payload, routing ID and a separate `bool isComplete`: `true` removes the route after final/failure submission, while `false` renews it. They send the payload unchanged without decoding its JSON. Routes are also removed after connection loss detected on reply, or five minutes without response submission. Multipart submissions renew route expiry; active duplicate IDs are rejected rather than replacing the route. Ordinary queries without an envelope receive a generated local routing ID only; `net_isolate.dart` checks the protocol-owned `isTransactionalQuery()` flag before wrapping a reply, so the requester still receives an ordinary signed content message without any encode/decode/unwrap round trip. The query receive entry in `application_layer.dart` decodes and verifies only the transaction envelope and records its reply route, then passes the exact `transaction.data` string to `net_isolate.dart` (or the original input string for an ordinary query). `_onReceivedQuery()` keeps its `String` input and alone parses the inner `UncipherMessage`, retaining inner sender/signature and authorization checks. No inner JSON decoding or re-encoding occurs in the protocol query handler. `_rememberQueryRoute()` receives only the node, transaction ID and transactional flag; it performs no JSON parsing or signature verification. Old-attempt, wrong-peer, wrong-app and replaced-connection responses cannot complete an active relay batch.
- Relay inactivity timeout: **60 seconds**; only a newly saved unique resource renews it. At most **3 attempts** (initial + 2 retries), each with a fresh random ID and reset receipt count. Retries request the whole batch even if its version objects were partially saved. On exhaustion/disconnect, release the connection slot and wait for a fresh publish/apply.
- Ordinary non-transactional envelopes retain their wire/signature format and remain readable, but cannot complete a new relay transaction. The former transaction fields inside `CipherMessages` / `RequireVersions` are replaced, not a supported compatibility format; App and relay must both be updated for transactional storage sync.

Transport ACKs acknowledge frames, not database saves. `ReceiveQueue.popAvailableData()` can deliver a later complete object before an earlier incomplete object; therefore the final marker alone does not establish completeness. This flow control bounds concurrent relay query batches, **not** the bytes/objects queued by one unusually large version.

**6. Legacy Version request (fallback)**:

```dart
// When receiving a version hash
void onVersionHashReceived(String remoteHash) {
  if (remoteHash != _getCurrentVersionHash()) {
    // Mismatch -> request full version tree
    _village.query(['version-tree:$remoteHash']);
  }
}
```

**3. Version transfer**:

```dart
// Respond to version tree request
void onVersionTreeQuery(String hash) {
  final versionTree = _getVersionTree(hash);
  final objects = _getRequiredObjects(versionTree);

  // Send version tree
  _village.provide([
    Resource(id: 'version-tree:$hash', data: versionTree.encode()),
  ]);

  // Send related objects
  for (var obj in objects) {
    _village.provide([
      Resource(id: obj.hash, data: obj.content),
    ]);
  }
}
```

**4. Object request**:

```dart
// Version tree lists object hashes
void onVersionTreeReceived(VersionTree tree) {
  final missingObjects = _findMissingObjects(tree);

  if (missingObjects.isNotEmpty) {
    // Batch request missing objects
    _village.query(missingObjects);
  }
}
```

**5. Merge**:

```dart
// After all objects arrive, merge
void onAllObjectsReceived() {
  _mergeTaskQueue.add(MergeTask(
    remoteVersionHash: remoteHash,
    remoteVersionTree: versionTree,
  ));
}
```

## Encryption and Security

**Location**: [packages/keygen/lib/](../packages/keygen/lib/)

### Keys

#### 1. Signing (Ed25519)

```dart
class SigningWrapper {
  final SigningKey _key;    // Private key

  String sign(String hash) {
    final signature = _key.sign(Uint8List.fromList(hash.codeUnits));
    return base64Encode(signature);
  }
}

class VerifyingWrapper {
  final VerifyKey _key;     // Public key

  bool verify(String hash, String signature) {
    final sig = base64Decode(signature);
    try {
      _key.verify(sig, Uint8List.fromList(hash.codeUnits));
      return true;
    } catch (e) {
      return false;
    }
  }
}
```

**Uses**:
- Message signatures
- Identity verification
- Tamper protection

#### 2. Encryption (AES)

```dart
class EncryptWrapper {
  final SecretBox _key;     // Symmetric key

  String encrypt(int timestamp, String content) {
    final nonce = _generateNonce(timestamp);
    final encrypted = _key.encrypt(
      Uint8List.fromList(content.codeUnits),
      nonce: nonce,
    );
    return base64Encode(encrypted.cipherText);
  }

  String decrypt(int timestamp, String encryptedContent) {
    final nonce = _generateNonce(timestamp);
    final decrypted = _key.decrypt(
      SecretBox(
        base64Decode(encryptedContent),
        nonce: nonce,
        mac: Mac.empty,
      ),
    );
    return String.fromCharCodes(decrypted);
  }
}
```

**Uses**:
- Content encryption
- Data confidentiality

### Security flows

#### User registration

```dart
void createUser(String username, String password) {
  // 1. Generate key pair
  final signingKey = SigningKey.generate();
  final publicKey = signingKey.verifyKey;

  // 2. Generate encryption key
  final encryptKey = SecretBox.randomKey();

  // 3. Encrypt private keys with password
  final encryptedSigningKey = _encryptWithPassword(signingKey, password);
  final encryptedEncryptKey = _encryptWithPassword(encryptKey, password);

  // 4. Persist
  _db.saveUser(
    username: username,
    publicKey: publicKey,
    encryptedSigningKey: encryptedSigningKey,
    encryptedEncryptKey: encryptedEncryptKey,
  );
}
```

#### User login

```dart
bool login(String username, String password) {
  // 1. Load from DB
  final user = _db.getUser(username);

  // 2. Decrypt private keys
  try {
    final signingKey = _decryptWithPassword(user.encryptedSigningKey, password);
    final encryptKey = _decryptWithPassword(user.encryptedEncryptKey, password);

    // 3. Load into memory (network Isolate)
    _loadKeys(signingKey, encryptKey);
    return true;
  } catch (e) {
    return false;  // wrong password
  }
}
```

#### Send message

```dart
void sendMessage(String message) {
  // 1. Serialize
  final data = jsonEncode(message);

  // 2. Hash
  final hash = HashUtil.hashText(data);

  // 3. Sign
  final signature = _signing.sign(hash);

  // 4. Build signed message
  final uncipherMessage = UncipherMessage(
    userPublicId: _publicKey,
    data: data,
    signature: signature,
  );

  // 5. Publish
  _village.publish('message', uncipherMessage.encode());
}
```

#### Receive message

```dart
void onMessageReceived(UncipherMessage msg) {
  // 1. Verify signature
  final hash = HashUtil.hashText(msg.data);
  final verifying = VerifyingWrapper(msg.userPublicId);
  if (!verifying.verify(hash, msg.signature)) {
    MyLogger.warn('Invalid signature');
    return;
  }

  // 2. Deserialize
  final message = jsonDecode(msg.data);

  // 3. Handle
  _handleMessage(message);
}
```

#### Send resource

```dart
void sendResource(String id, String content) {
  // 1. Encrypt content
  final timestamp = DateTime.now().millisecondsSinceEpoch;
  final encryptedContent = _encrypt.encrypt(timestamp, content);

  // 2. Build resource
  final resource = CipherMessage(
    id: id,
    encryptedContent: encryptedContent,
  );

  // 3. Sign resource list
  final hash = HashUtil.hashText(jsonEncode([resource]));
  final signature = _signing.sign(hash);

  // 4. Send
  final cipherMessages = CipherMessages(
    userPublicId: _publicKey,
    resources: [resource],
    signature: signature,
  );

  _village.provide(cipherMessages.encode());
}
```

#### Receive resource

```dart
void onResourceReceived(CipherMessages res) {
  // 1. Verify signature
  final hash = HashUtil.hashText(jsonEncode(res.resources));
  final verifying = VerifyingWrapper(res.userPublicId);
  if (!verifying.verify(hash, res.signature)) {
    MyLogger.warn('Invalid signature');
    return;
  }

  // 2. Decrypt content
  for (var resource in res.resources) {
    final timestamp = _extractTimestamp(resource.encryptedContent);
    final content = _encrypt.decrypt(timestamp, resource.encryptedContent);

    // 3. Store
    _db.saveObject(resource.id, content);
  }
}
```

## Network Isolation

**Location**: [lib/net/net_isolate.dart](../lib/net/net_isolate.dart)

### Isolate architecture

```
┌─────────────────────────────────┐
│   Main Isolate                  │
│   - UI                          │
│   - DocumentManager             │
│   - Controller                  │
│                                 │
│   SendPort ↕ ReceivePort        │
└─────────────────────────────────┘
              ↕
┌─────────────────────────────────┐
│   Network Isolate               │
│   - VersionChainVillager        │
│   - Village (P2P)               │
│   - Signing/encrypt/decrypt     │
│   - Key management              │
│                                 │
│   ReceivePort ↕ SendPort        │
└─────────────────────────────────┘
```

### Message passing

#### Command

```dart
enum Command {
  start,                    // Start network
  stop,                     // Stop network
  sendVersionHash,          // Send version hash
  sendVersionTree,          // Send version tree
  sendObjects,              // Send objects
  queryObjects,             // Query objects
  addSponsor,               // Add manual peer
}
```

#### Main → Network

```dart
class NetworkController {
  SendPort? _networkSendPort;

  void sendVersionHash(String hash) {
    _networkSendPort?.send({
      'command': Command.sendVersionHash.index,
      'hash': hash,
    });
  }
}
```

#### Network → Main

```dart
class VersionChainVillager {
  SendPort _mainSendPort;

  void onVersionTreeReceived(VersionTree tree) {
    _mainSendPort.send({
      'event': 'versionTreeReceived',
      'hash': tree.hash,
      'tree': tree.encode(),
    });
  }
}
```

## Performance

### 1. Batch transfer

```dart
// Batch query objects
void queryObjects(List<String> ids) {
  const batchSize = 100;
  for (var i = 0; i < ids.length; i += batchSize) {
    final batch = ids.skip(i).take(batchSize).toList();
    _village.query(batch);
  }
}
```

### 2. Compression

```dart
// Compress large payloads
String compress(String content) {
  if (content.length > 1024) {
    return gzip.encode(content.codeUnits).toString();
  }
  return content;
}
```

### 3. Incremental sync

Send only changed objects:
```dart
List<String> findMissingObjects(VersionTree tree) {
  final missing = <String>[];
  for (var item in tree.table) {
    if (!_db.hasObject(item.docHash)) {
      missing.add(item.docHash);
    }
  }
  return missing;
}
```

### 4. Connection pool

```dart
class ConnectionPool {
  final int maxConnections = 10;
  List<Connection> _pool = [];

  Connection? getConnection(String nodeId) {
    // Reuse existing
    final existing = _pool.firstWhere(
      (conn) => conn.nodeId == nodeId,
      orElse: () => null,
    );
    if (existing != null) return existing;

    // If full, close least recently used
    if (_pool.length >= maxConnections) {
      _pool.sort((a, b) => a.lastUsed.compareTo(b.lastUsed));
      _pool.first.close();
      _pool.removeAt(0);
    }

    // Create new connection
    final newConn = _createConnection(nodeId);
    _pool.add(newConn);
    return newConn;
  }
}
```

## Debugging and Monitoring

### Logging

```dart
class NetworkLogger {
  static void logPacketSent(Packet packet, InternetAddress addr, int port) {
    MyLogger.debug('SEND ${packet.type} to $addr:$port seq=${packet.header.packetNumber}');
  }

  static void logPacketReceived(Packet packet, InternetAddress addr, int port) {
    MyLogger.debug('RECV ${packet.type} from $addr:$port seq=${packet.header.packetNumber}');
  }
}
```

### Metrics

```dart
class NetworkStats {
  int packetsSent = 0;
  int packetsReceived = 0;
  int bytesSent = 0;
  int bytesReceived = 0;
  int connectionsActive = 0;
  int connectionsTotal = 0;

  Map<String, dynamic> toJson() {
    return {
      'packetsSent': packetsSent,
      'packetsReceived': packetsReceived,
      'bytesSent': bytesSent,
      'bytesReceived': bytesReceived,
      'connectionsActive': connectionsActive,
      'connectionsTotal': connectionsTotal,
    };
  }
}
```

## Known Limitations

1. **NAT traversal**: complex NAT not supported
2. **Bandwidth control**: no rate limiting
3. **QoS**: no quality-of-service guarantees
4. **IPv6**: IPv4 only
5. **Retransmission**: simple retry, no congestion control

## Future Improvements

1. **NAT traversal**: STUN/TURN
2. **QUIC**: replace custom UDP protocol
3. **Multiplexing**: multiple streams per connection
4. **Priority queue**: prioritize important messages
5. **Adaptive bandwidth**: adjust rate to network quality
6. **Relay nodes**: relay through third-party peers

## Standalone Relay Server Unified Storage

The standalone relay server acts as a persistent bootstrap and storage peer that does not require an active sponsor. It implements unified object storage:

1. **Provide Message (`provideAppType`)**:
   - Parses incoming `CipherMessages`.
   - Stores each resource inside the `objects` table under the joint primary key `(user_public_key, key)`.
   - If the resource key is `version_tree` and it matches the owner's pending claim, one transaction replaces `latest_versions`, `latest_publish_payloads`, and `version_trees`, then clears the claim. A tree for the already accepted head upserts `version_trees` only. Any other tree is ignored, so a new publish does not delete the stored tree.
   - For all other keys (representing immutable versions or blocks), it inserts with `OR IGNORE` (does not overwrite existing).
   - Retains the full outer `CipherMessages` JSON (envelope) for each resource so it can be returned verbatim without server re-signing.

2. **Query Message (`queryAppType`)**:
   - Parses incoming query wrapping a `RequireVersions` list inside a `UncipherMessage`.
   - Resolves all database records matching `userPublicId` and any of the requested keys.
   - Returns the original matching `CipherMessages` envelopes (as multiple messages if necessary) back to the querying peer.

3. **Publish Message (`publishAppType`)**:
   - Parses `UncipherMessage` wrapping a `BroadcastMessages`.
   - Records a pending claim in `pending_version_claims` instead of updating `latest_versions`. `updated_at` on the steady head remains the time the matching `version_tree` provide committed, not the app-side version-tree timestamp.
   - Uses the published `latest_version_timestamp` only for comparison against the stored `version_tree` resource timestamp.
   - If a repeated publish has the same `latest_version`, and the stored encrypted `version_tree` resource timestamp equals the published `latest_version_timestamp`, it skips querying the tree again.
   - Otherwise, when the corresponding latest version object is not cached, it sends an `offerAppType` request with `Offer(type: offerTypeStorage, target: data owner / publishing user, data: {'limit': 100, 'extra': ''})`. `target` is the owner's public key even when the peer is another relay, not the receiving server's key.
   - After the client answers with `applyAppType`, the server sends an app-compatible `queryAppType` request for only the missing version hashes.
   - The query format is identical to MeshNotes app: `UncipherMessage.user` is the querying server's public key, `UncipherMessage.data` is `RequireVersions { versions }`, and `UncipherMessage.sign` verifies against that same server key.
   - Does not relay the publish payload to other peers yet, to avoid relay storms until forwarded `latest_version` tracking is implemented.
