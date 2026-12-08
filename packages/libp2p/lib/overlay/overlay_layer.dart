import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:libp2p/application/application_api.dart';
import 'package:libp2p/network/network_env.dart';
import 'package:libp2p/overlay/overlay_msg.dart';
import 'package:libp2p/utils.dart';
import 'package:my_log/my_log.dart';
import 'package:libp2p/network/network_layer.dart';
import 'package:libp2p/overlay/villager_node.dart';
import '../network/peer.dart';
import 'overlay_api.dart';
import 'overlay_controller.dart';

class _OverlaySession {
  final VillagerNode node;
  bool accepted = false;
  Timer? timeout;
  _OverlaySession(this.node);
}

class VillageOverlay implements ApplicationController {
  static const __villageTimerInterval = 5000;
  static const logPrefix = '[Overlay]';
  static const _appName = 'overlay';
  // Network properties
  // List<String> sponsors;
  String _deviceId = '';
  int _localPort;
  final bool useMulticast;
  UserPublicInfo userInfo;
  SOTPNetworkLayer? __network;
  SOTPNetworkLayer get _network => __network!;
  ApplicationController? _defaultApp;
  Map<String, ApplicationController> _keyToApp = {};
  NetworkEnvSimulator? _networkEnvSimulator;

  // Villager node properties
  List<VillagerNode> _villagers = [];
  // TaskQueue _taskQueue = TaskQueue();

  // Callback function(s)
  OnNodeChangedCallbackType onNodeChanged;

  final bool allowSendingToPublicServer;
  final Map<Peer, _OverlaySession> _sessions = {};
  Timer? _villageTimer;
  int _generation = 0;
  bool _running = false;

  VillageOverlay({
    required this.userInfo,
    required List<String> sponsors,
    required this.onNodeChanged,
    String deviceId = '',
    int port = 0,
    this.useMulticast = false,
    this.allowSendingToPublicServer = false,
  }): _localPort = port, _deviceId = deviceId {
    registerApplication(_appName, this); // Make overlay itself as the first application

    MyLogger.info('${logPrefix} sponsors=$sponsors');
    // Add all sponsors to villagers list
    for(var sponsor in sponsors) {
      final sp = sponsor.split(':');
      if(sp.length != 2 || sp[0].isEmpty) {
        continue;
      }
      var host = sp[0];
      var port = int.tryParse(sp[1]);
      if(port == null) {
        port = 17974;
      }
      VillagerNode node = VillagerNode(host: host, port: port, isUpper: true);
      _addIntoVillagersIfNotExists(node);
    }
  }

  Future<void> start() async {
    stop();
    _running = true;
    InternetAddress localIp = InternetAddress.anyIPv4;
    __network = SOTPNetworkLayer(
      localIp: localIp,
      servicePort: _localPort,
      connectOkCallback: _onNetworkLayerConnected,
      newConnectCallback: _onNewFromNetworkLayerConnect,
      onDetected: _onDetected,
      deviceId: _deviceId,
      useMulticast: useMulticast,
      networkCondition: _networkEnvSimulator,
    );
    await _network.start();
    // Connect to upper nodes immediately
    _addConnectTasks(_villagers);
    _villageTimer = Timer.periodic(Duration(milliseconds: __villageTimerInterval), _villageTimerHandler);
  }
  void stop() {
    _running = false;
    _generation++;
    _villageTimer?.cancel();
    for(final session in _sessions.values) {
      session.timeout?.cancel();
    }
    _sessions.clear();
    __network?.stop();
    for(final node in _villagers) {
      final status = node.getStatus();
      if(status == VillagerStatus.contacting || status == VillagerStatus.keepInTouch) {
        node.setLost();
      }
    }
  }

  /// Rebind UDP/discovery after suspend or a network change and immediately reconnect known hosts and sponsors.
  Future<void> resume() => start();

  void setNetworkEnvSimulator(NetworkEnvSimulator? networkEnvSimulator) {
    _networkEnvSimulator = networkEnvSimulator;
  }

  /// @return true - success, false - failed
  bool registerApplication(String key, ApplicationController app, {bool setDefault=false}) {
    if(_keyToApp.containsKey(key)) { // Only the unregistered key could be registered successfully
      return false;
    }
    _keyToApp[key] = app;
    if(setDefault) {
      _defaultApp = app;
    }
    return true;
  }

  void sendData(String appKey, ApplicationController app, VillagerNode node, String type, String data) {
    ApplicationController? _checkedApp = _keyToApp[appKey];
    if(_checkedApp != app) {
      MyLogger.warn('${logPrefix} sendData: Application($_checkedApp) not compliance with key($appKey)');
      return;
    }

    final peer = node.getPeer();
    if(peer == null) return;

    final packData = AppData(appKey, type, data);
    final jsonStr = jsonEncode(packData);
    MyLogger.verbose('${logPrefix} Send message $jsonStr');
    peer.sendData(utf8.encode(jsonStr));
  }
  void sendToAllNodesOfUser(String appKey, ApplicationController app, String type, String data) {
    final nodes = getAllNodes();
    MyLogger.info('${logPrefix} sendToAllNodesOfUser: find nodes: $nodes');
    for(var node in nodes) {
      if(!allowSendingToPublicServer && node.publicKey != userInfo.publicKey) {
        MyLogger.debug('${logPrefix} sendToAllNodesOfUser: skip sending to node $node because public key does not match and allowSendingToPublicServer is false');
        continue;
      }
      MyLogger.info('${logPrefix} sendToAllNodesOfUser: send to node: $node, type: $type, data: ${shortenString(data)}');
      sendData(appKey, app, node, type, data);
    }
  }

  @override
  void onData(VillagerNode node, String app, String type, String data) {
    MyLogger.debug('${logPrefix} Receive data($data) of app($app)/type($type) from node($node)');
  }

  void newNodeDiscovered(String host, int port, String deviceId) {
    MyLogger.info('${logPrefix} New node detected: $host:$port, deviceId=$deviceId');
    InternetAddress.lookup(host, type: InternetAddressType.IPv4) // Only IPv4 is supported
    .timeout(Duration(seconds: 30)) // Some xxx.local domain name may take a long time to resolve
    .then((values) {
      for(var ip in values) {
        if(ip.isLoopback) {
          MyLogger.info('${logPrefix} Ignore loopback address: $ip');
          continue; // Ignore loopback address
        }
        if(ip.type == InternetAddressType.IPv4) { 
          _onDetected(deviceId, ip, port);
          break;
        }
      }
    }).onError((error, stackTrace) {
      MyLogger.err('${logPrefix} Failed to resolve host($host): $error');
    });
  }

  void findTracker() {
    // TODO add findTracker task
  }
  void findMaster() {
    // TODO add findMaster task
  }

  void _villageTimerHandler(Timer _t) {
    _checkSponsors();
    _tryToReconnect();
  }

  void _addConnectTasks(List<VillagerNode> nodes) {
    final generation = _generation;
    final pending = nodes.toList();
    Future.delayed(Duration.zero, () {
      if(!_running || generation != _generation) return;
      for(var v in pending) {
        final status = v.getStatus();
        if(status == VillagerStatus.unknown || status == VillagerStatus.lostContact) {
          _tryToResolve(v);
        } else if(status == VillagerStatus.resolved) {
          _tryToConnect(v);
        }
      }
    });
  }

  void _addHelloTask(VillagerNode node) {
    final peer = node.getPeer();
    Future.delayed(Duration.zero, () {
      if(peer == null || node.getPeer() != peer || !_sessions.containsKey(peer)) return;
      MyLogger.debug('${logPrefix} Send hello message to new node');
      sendData(_appName, this, node, overlayMessageTypeHello, _introduceMyselfMessage());
    });
  }

  void _onNetworkLayerConnected(Peer _c) {
    VillagerNode? found;
    for(final node in _villagers) {
      if(node.getPeer() == _c) {
        found = node;
        break;
      }
    }
    if(found != null) {
      _onConnect(found);
    }
  }

  void _onNewFromNetworkLayerConnect(Peer peer) {
    for(final node in _villagers) {
      if(node.getPeer() == peer) {
        _onConnect(node); // The incoming half of a coalesced simultaneous outgoing handshake.
        return;
      }
    }
    var node = _findVillageByIpAndPort(peer.ip, peer.port);
    // When a remote app resumes, its old connection can still look established here. Rejecting the new one would block reconnection.
    // Keep both for now; retire the old connection only if the new peer's Hello matches its public key and device ID.
    if(node == null || node.getPeer()?.getStatus() == ConnectionStatus.established) {
      node = VillagerNode(host: peer.ip.address, port: peer.port)..ip = peer.ip;
      _villagers.add(node);
    }
    node.setPeer(peer);
    final candidate = node;
    peer
      ..setOnReceive((data) {
        if(candidate.getPeer() != peer || !_sessions.containsKey(peer)) return;
        _onRawData(candidate, data);
      })
      ..setOnDisconnect(_onDisconnect)
      ..setOnConnectFail(_onNetworkLayerConnectionFail);
    _onConnect(node);
  }
  void _onDetected(String peerDeviceId, InternetAddress peerIp, int peerPort) {
    MyLogger.info('${logPrefix} Detected peer($peerDeviceId) with address(${peerIp.address}:$peerPort)');
    if(_alreadyInVillagers(peerIp, peerPort)) {
      return;
    }
    MyLogger.info('${logPrefix} Try to connect to new node(${peerIp.address}:$peerPort)');
    var node = VillagerNode(host: peerIp.address, port: peerPort)
      ..ip = peerIp;
    _addIntoVillagersIfNotExists(node);
    // // To avoid both peers detected each other and made duplicate connection, try to wait a random time
    // // If both peers still make connection at the same time, cancel one of them in a fixed strategy
    // Timer(Duration(milliseconds: randomInt(0, 5000)), () { // Wait from 0 to 5 seconds
    //   _tryToConnect(node);
    // });
  }
  void _onConnect(VillagerNode node) {
    final peer = node.getPeer()!;
    if(_sessions.containsKey(peer)) return;
    MyLogger.info('${logPrefix} New connection to address(${node.ip}:${node.port}), id=${node.id}, say Hello');
    final session = _OverlaySession(node);
    _sessions[peer] = session;
    session.timeout = Timer(Duration(seconds: 15), () {
      if(!session.accepted) {
        peer.close(); // Normal disconnect keeps configured sponsors available for another attempt.
      }
    });
    node.setConnecting();
    _addHelloTask(node);
  }

  void _onNetworkLayerConnectionFail(Peer peer) {
    _sessions.remove(peer)?.timeout?.cancel();
    if(!_running) return;
    MyLogger.info('${logPrefix} connection failed');
    for(var node in _villagers) {
      if(node.getPeer() != peer) continue;

      if(node.isUpper) {
        node.setUnknown();
      } else {
        node.setUnknown();
        _villagers.remove(node);
      }
      if(node.isUpper || (node.id != '?' && node.publicKey.isNotEmpty)) {
        onNodeChanged(node);
      }
      break;
    }
  }
  void _onDisconnect(Peer peer) {
    _sessions.remove(peer)?.timeout?.cancel();
    if(!_running) return;
    MyLogger.info('${logPrefix} disconnected');
    for(var node in _villagers) {
      if(node.getPeer() != peer) continue;

      if(node.isUpper) {
        node.setLost();
      } else {
        node.setLost();
        _villagers.remove(node);
      }
      if(node.isUpper || (node.id != '?' && node.publicKey.isNotEmpty)) {
        onNodeChanged(node);
      }
      break;
    }
  }

  void _onRawData(VillagerNode node, List<int> rawData) {
    final session = _sessions[node.getPeer()];
    if(!_running || session == null || session.node != node) return;
    try {
      final appData = AppData.fromJson(jsonDecode(utf8.decode(rawData)));
      if(appData.app == _appName && appData.type == overlayMessageTypeHello) {
        _handleHelloMessage(node, appData.data);
        return;
      }
      if(!session.accepted) return;
      final appName = appData.app;
      final app = _keyToApp[appName]?? _defaultApp;
      app?.onData(node, appName, appData.type, appData.data);
    } on FormatException catch(_) {
      MyLogger.warn('$logPrefix Invalid overlay message');
    } on TypeError catch(_) {
      MyLogger.warn('$logPrefix Invalid overlay message fields');
    }
  }

  void _checkSponsors() {
    // Traverse all sponsors:
    // 1) If status is unknown, try to resolve host name
    // 2) If status is resolved, try to connect
    // for(var v in _villagers) {
    //   final status = v.getStatus();
    //   if(status == VillagerStatus.unknown) {
    //     _tryToResolve(v);
    //   } else if(status == VillagerStatus.resolved) {
    //     _tryToConnect(v);
    //   }
    // }
  }
  void _tryToResolve(VillagerNode node) {
    final generation = _generation;
    MyLogger.info('${logPrefix} Try to resolve ${node.host}');
    InternetAddress.lookup(node.host).then((values) {
      if(!_running || generation != _generation) return;
      if(values.length == 0) return;
      node.setResolved(values[0]);
      _addConnectTasks([node]);
      MyLogger.info('${logPrefix} Host(${node.host}) resolve to IP address(${node.ip?.address})');
    }).onError((error, stackTrace) {
      if(!_running || generation != _generation) return;
      node.setResolveFailed();
    });
  }
  void _tryToConnect(VillagerNode node) {
    if(!_running) return;
    MyLogger.info('${logPrefix} Try to connect to ${node.ip?.address}:${node.port}');
    final peerIp = node.ip!;
    final peerPort = node.port;
    node.setConnecting();
    Peer? peer;
    peer = _network.connect(peerIp.address, peerPort,
      onReceive: (data) {
        if(peer == null || node.getPeer() != peer || !_sessions.containsKey(peer)) return;
        _onRawData(node, data);
      },
      onDisconnect: _onDisconnect,
      onConnectionFail: _onNetworkLayerConnectionFail
    );
    if(peer != null) {
      node.setPeer(peer);
    }
  }
  void _tryToReconnect() {
    int now = networkNow();
    var reconnectVillages = <VillagerNode>[];
    for(var node in _villagers) {
      final status = node.getStatus();
      if(status == VillagerStatus.unknown || status == VillagerStatus.lostContact) {
        if(now - node.failedTimestamp >= node.currentReconnectIntervalInSeconds * 1000) {
          reconnectVillages.add(node);
        }
      }
    }
    _addConnectTasks(reconnectVillages);
  }

  void _retireSession(Peer peer) {
    final session = _sessions.remove(peer);
    session?.timeout?.cancel();
    if(session != null) {
      _villagers.remove(session.node);
    }
    _network.connectionPool.removeConnection(peer);
    peer
      ..setOnReceive(null)
      ..setOnDisconnect(null)
      ..setOnConnectFail(null);
    peer.controlQueue.clearAll();
    peer.close();
    if(session?.accepted == true) {
      session!.node.setLost();
      onNodeChanged(session.node);
    }
  }

  String _introduceMyselfMessage() {
    final hello = HelloMessage(_deviceId, userInfo.userName, userInfo.publicKey);
    return jsonEncode(hello);
  }

  void _handleHelloMessage(VillagerNode node, String msg) {
    final peer = node.getPeer();
    final session = _sessions[peer];
    if(peer == null || session == null || session.node != node || session.accepted) return;
    final hello = HelloMessage.fromJson(jsonDecode(msg));
    if(hello.deviceId.isEmpty || hello.publicKey.isEmpty) return;
    final duplicates = _villagers.where((other) => other != node && other.id == hello.deviceId && other.publicKey == hello.publicKey).toList();
    for(final old in duplicates) {
      node.isUpper = node.isUpper || old.isUpper;
      final oldPeer = old.getPeer();
      if(oldPeer != null) {
        _retireSession(oldPeer);
      }
      _villagers.remove(old);
    }
    session.accepted = true;
    session.timeout?.cancel();
    node.id = hello.deviceId;
    node.name = hello.name;
    node.publicKey = hello.publicKey;
    node.setConnected();
    onNodeChanged(node);
  }

  List<VillagerNode> getAllNodes() {
    var result = <VillagerNode>[];
    for(var node in _villagers) {
      if(node.getStatus() == VillagerStatus.keepInTouch) {
        result.add(node);
      }
    }
    return result;
  }

  VillagerNode? _findVillageByIpAndPort(InternetAddress ip, int port) {
    for(var node in _villagers) {
      if(node.ip == ip && node.port == port) {
        return node;
      }
    }
    return null;
  }
  
  bool _addIntoVillagersIfNotExists(VillagerNode target) {
    for(var v in _villagers) {
      if(v.ip == target.ip && v.port == target.port) {
        return false;
      }
    }
    _villagers.add(target);
    return true;
  }
  bool _alreadyInVillagers(InternetAddress ip, int port) {
    for(var v in _villagers) {
      if(v.ip == ip && v.port == port) {
        return true;
      }
    }
    return false;
  }
}
