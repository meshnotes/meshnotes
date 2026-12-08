import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:keygen/keygen.dart';
import 'package:libp2p/application/application_api.dart';
import 'package:libp2p/network/network_layer.dart';
import 'package:libp2p/network/network_env.dart';
import 'package:libp2p/network/protocol/packet.dart';
import 'package:libp2p/network/peer.dart';
import 'package:libp2p/overlay/overlay_api.dart';
import 'package:libp2p/overlay/overlay_layer.dart';
import 'package:libp2p/overlay/overlay_controller.dart';
import 'package:libp2p/overlay/overlay_msg.dart';
import 'package:libp2p/overlay/villager_node.dart';
import 'package:my_log/my_log.dart';
import 'package:test/test.dart';

Future<void> until(bool Function() condition) async {
  final deadline = DateTime.now().add(Duration(seconds: 5));
  while(!condition()) {
    if(DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for session state');
    }
    await Future<void>.delayed(Duration(milliseconds: 10));
  }
}

class _ProbeApplication implements ApplicationController {
  final messages = <String>[];
  @override
  void onData(VillagerNode node, String app, String type, String data) {
    messages.add(data);
  }
}

void main() {
  late VillageOverlay server;
  late SigningWrapper serverKey;
  late SigningWrapper clientKey;
  final clients = <SOTPNetworkLayer>[];
  var port = 0;

  Future<Peer> connect({SigningWrapper? key, String device = 'phone', String name = 'Alice', bool sendHello = true, SOTPNetworkLayer? reuse}) async {
    final connected = Completer<Peer>();
    late Peer peer;
    final client = reuse ?? SOTPNetworkLayer(localIp: InternetAddress.loopbackIPv4, servicePort: 0, deviceId: device,
      connectOkCallback: connected.complete);
    client.connectOkCallback = connected.complete;
    if(reuse == null) {
      clients.add(client);
      await client.start();
    } else {
      for(final old in client.connectionPool.getAllConnections()) {
        client.connectionPool.removeConnection(old);
      }
    }
    peer = client.connect('127.0.0.1', port, onReceive: (raw) {
      final app = AppData.fromJson(jsonDecode(utf8.decode(raw)));
      if(app.type != overlayMessageTypeHello) return;
      if(!sendHello) return;
      final response = {'device_id': device, 'name': name, 'public': (key ?? clientKey).getCompressedPublicKey()};
      peer.sendData(utf8.encode(jsonEncode(AppData('overlay', overlayMessageTypeHello, jsonEncode(response)))));
    })!;
    return connected.future.timeout(Duration(seconds: 5));
  }

  setUp(() async {
    MyLogger.initForTest(name: 'session_takeover');
    serverKey = SigningWrapper.random();
    clientKey = SigningWrapper.random();
    final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    port = socket.port;
    socket.close();
    server = VillageOverlay(userInfo: UserPublicInfo(publicKey: serverKey.getCompressedPublicKey(), userName: 'server', timestamp: 0),
      sponsors: [], port: port, deviceId: 'server', onNodeChanged: (_) {});
    await server.start();
  });

  tearDown(() {
    server.stop();
    for(final client in clients) {
      client.stop();
    }
    clients.clear();
  });

  test('Hello wire payload preserves the display name separately from device ID and public key', () {
    final hello = HelloMessage('phone', 'Alice', clientKey.getCompressedPublicKey());
    final payload = jsonDecode(jsonEncode(hello)) as Map<String, dynamic>;
    expect(payload, {'device_id': 'phone', 'name': 'Alice', 'public': clientKey.getCompressedPublicKey()});
    final decoded = HelloMessage.fromJson(payload);
    expect(decoded.name, 'Alice');
    expect(decoded.deviceId, hello.deviceId);
    expect(decoded.publicKey, hello.publicKey);
  });

  test('unsigned same identity takes over across endpoints; stale data and disconnect cannot mutate replacement', () async {
    final receiver = _ProbeApplication();
    server.registerApplication('probe', receiver);
    await connect();
    await until(() => server.getAllNodes().length == 1);
    final oldNode = server.getAllNodes().single;
    final oldPeer = oldNode.getPeer()!;
    final staleReceive = oldPeer.onReceiveData!;
    final staleDisconnect = oldPeer.onDisconnect!;
    final staleFailure = oldPeer.onConnectionFail!;
    expect(oldNode.name, 'Alice');
    await connect(name: 'Renamed');
    await until(() => server.getAllNodes().length == 1 && server.getAllNodes().single != oldNode);
    final current = server.getAllNodes().single;
    expect(current.id, 'phone');
    expect(current.name, 'Renamed');
    expect(current.publicKey, clientKey.getCompressedPublicKey());
    expect(oldPeer.getStatus(), ConnectionStatus.shutdown);
    expect(oldPeer.onReceiveData, isNull);
    expect(oldPeer.onDisconnect, isNull);
    expect(oldPeer.onConnectionFail, isNull);
    expect(oldPeer.controlQueue.getAllPackets(), isEmpty);
    staleReceive(utf8.encode(jsonEncode(AppData('overlay', overlayMessageTypeHello, jsonEncode({'device_id': 'evil', 'name': 'stale', 'public': 'evil'})))));
    staleReceive(utf8.encode(jsonEncode(AppData('probe', 'data', 'stale'))));
    staleDisconnect(oldPeer);
    staleFailure(oldPeer);
    expect(receiver.messages, isEmpty);
    expect(server.getAllNodes(), [current]);
    expect(current.id, 'phone');
    expect(current.getStatus(), VillagerStatus.keepInTouch);
  });

  test('same UDP endpoint directly replaces old session after Hello', () async {
    await connect();
    await until(() => server.getAllNodes().length == 1);
    final old = server.getAllNodes().single;
    await connect(reuse: clients.single);
    await until(() => server.getAllNodes().length == 1 && server.getAllNodes().single != old);
    expect(server.getAllNodes().single.port, old.port);
    expect(old.getPeer()!.getStatus(), ConnectionStatus.shutdown);
  });

  test('failed same-endpoint candidate cannot report the live session as disconnected', () async {
    await connect();
    await until(() => server.getAllNodes().length == 1);
    final old = server.getAllNodes().single;
    final changes = <VillagerNode>[];
    server.onNodeChanged = changes.add;
    final candidate = await connect(reuse: clients.single, sendHello: false);
    candidate.close();
    await Future<void>.delayed(Duration(milliseconds: 100));
    expect(changes, isEmpty);
    expect(server.getAllNodes(), [old]);
    expect(old.getStatus(), VillagerStatus.keepInTouch);
  });


  test('different key or device does not replace another identity', () async {
    await connect();
    await until(() => server.getAllNodes().length == 1);
    final original = server.getAllNodes().single;
    await connect(key: SigningWrapper.random());
    await connect(device: 'tablet');
    await until(() => server.getAllNodes().length == 3);
    expect(server.getAllNodes(), contains(original));
    expect(original.getPeer()!.getStatus(), ConnectionStatus.established);
  });

  test('overlays exchange Hello and resume reconnects known sponsor', () async {
    final client = VillageOverlay(userInfo: UserPublicInfo(publicKey: clientKey.getCompressedPublicKey(), userName: 'phone', timestamp: 0),
      sponsors: ['127.0.0.1:$port'], deviceId: 'phone', onNodeChanged: (_) {});
    addTearDown(client.stop);
    final sender = _ProbeApplication();
    final receiver = _ProbeApplication();
    client.registerApplication('probe', sender);
    server.registerApplication('probe', receiver);
    await client.start();
    await until(() => client.getAllNodes().length == 1 && server.getAllNodes().length == 1);
    client.sendData('probe', sender, client.getAllNodes().single, 'data', 'before');
    await until(() => receiver.messages.contains('before'));
    expect(client.getAllNodes().single.publicKey, serverKey.getCompressedPublicKey());
    final old = server.getAllNodes().single;
    await client.resume();
    await until(() => client.getAllNodes().length == 1 && server.getAllNodes().length == 1 && server.getAllNodes().single != old);
    expect(client.getAllNodes().single.isUpper, isTrue);
    client.sendData('probe', sender, client.getAllNodes().single, 'data', 'after');
    server.sendData('probe', receiver, server.getAllNodes().single, 'data', 'reply');
    await until(() => receiver.messages.contains('after') && sender.messages.contains('reply'));
  });

  test('simultaneous LAN discovery coalesces handshakes into one session', () async {
    final firstSocket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final secondSocket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final firstPort = firstSocket.port;
    final secondPort = secondSocket.port;
    firstSocket.close();
    secondSocket.close();
    final pending = <void Function()>[];
    final environment = NetworkEnvSimulator(sendHook: (socket, ip, port, packet) {
      if(packet.getType() == PacketType.connect && pending.length < 2) {
        pending.add(() { socket.send(packet.toBytes(), ip, port); });
        if(pending.length == 2) {
          for(final send in pending) {
            send();
          }
        }
        return packet.toBytes().length;
      }
      return socket.send(packet.toBytes(), ip, port);
    });
    final first = VillageOverlay(userInfo: UserPublicInfo(publicKey: clientKey.getCompressedPublicKey(), userName: 'first', timestamp: 0),
      sponsors: ['127.0.0.1:$secondPort'], port: firstPort, deviceId: 'first', onNodeChanged: (_) {});
    final second = VillageOverlay(userInfo: UserPublicInfo(publicKey: serverKey.getCompressedPublicKey(), userName: 'second', timestamp: 0),
      sponsors: ['127.0.0.1:$firstPort'], port: secondPort, deviceId: 'second', onNodeChanged: (_) {});
    first.setNetworkEnvSimulator(environment);
    second.setNetworkEnvSimulator(environment);
    addTearDown(first.stop);
    addTearDown(second.stop);
    await Future.wait([first.start(), second.start()]);
    await until(() => first.getAllNodes().length == 1 && second.getAllNodes().length == 1);
    final a = first.getAllNodes().single.getPeer()!;
    final b = second.getAllNodes().single.getPeer()!;
    expect(pending, hasLength(2));
    expect(a.getSourceId(), b.getDestinationId());
    expect(a.getDestinationId(), b.getSourceId());
    await Future<void>.delayed(Duration(milliseconds: 100));
    expect(first.getAllNodes(), hasLength(1));
    expect(second.getAllNodes(), hasLength(1));
  });

  test('missing Hello timeout keeps configured sponsor available for retry', () async {
    var dropHello = true;
    server.setNetworkEnvSimulator(NetworkEnvSimulator(sendHook: (socket, ip, port, packet) {
      if(dropHello && packet.getType() == PacketType.data) return packet.toBytes().length;
      return socket.send(packet.toBytes(), ip, port);
    }));
    // Recreate the transport so it uses the simulator configured above.
    await server.resume();
    final client = VillageOverlay(userInfo: UserPublicInfo(publicKey: clientKey.getCompressedPublicKey(), userName: 'phone', timestamp: 0),
      sponsors: ['127.0.0.1:$port'], deviceId: 'phone', onNodeChanged: (_) {});
    addTearDown(client.stop);
    await client.start();
    await Future<void>.delayed(Duration(seconds: 16));
    dropHello = false;
    await until(() => client.getAllNodes().length == 1 && server.getAllNodes().length == 1);
  });

  test('resume rebinds listener and accepts unsigned connections', () async {
    await connect();
    await until(() => server.getAllNodes().length == 1);
    await server.resume();
    await connect();
    await until(() => server.getAllNodes().length == 1);
  });
}
