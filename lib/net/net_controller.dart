/// Run in main isolate
/// Contact with net_isolate using isolate port

import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'package:bonsoir/bonsoir.dart';
import 'package:libp2p/application/application_api.dart';
import 'package:libp2p/application/version_chain_api.dart';
import 'package:mesh_note/mindeditor/controller/controller.dart';
import 'package:mesh_note/mindeditor/document/dal/doc_data_model.dart';
import 'package:mesh_note/util/util.dart';
import 'package:my_log/my_log.dart';
import '../mindeditor/controller/callback_registry.dart';
import '../mindeditor/setting/constants.dart';
import '../mindeditor/setting/setting.dart';
import 'command.dart';
import 'status.dart';

class NetworkController {
  static const _bonjourName = 'VillageProtocol';
  static const _bonjourType = '_village-v0._udp';
  BonsoirBroadcast? _bonjourBroadcast;
  BonsoirDiscovery? _bonjourDiscovery;
  final Isolate _isolate;
  final ReceivePort _receivePort;
  SendPort? _sendPort;
  NetworkStatus _networkStatus = NetworkStatus.unknown;
  final Map<String, NodeInfo> _nodes = {};
  Completer<bool>? finished;
  late int _servicePort;
  late String _deviceId;
  final _useBonjour = true;
  Future<bool>? _resumeFuture;
  int _resumeAttempt = 0;
  Completer<bool>? _resumeResult;

  NetworkController(Isolate isolate, ReceivePort port): _isolate = isolate, _receivePort = port;

  void start(Setting settings, String deviceId, UserPrivateInfo userPrivateInfo, String? logPath) {
    if(isStarted()) return;

    MyLogger.info('Spawning isolate and start listening: deviceId=$deviceId');
    final rawServerList = settings.getSetting(Constants.settingKeyServerList)?? Constants.settingDefaultServerList;
    final cleanedServerList = rawServerList.replaceAll('，', ',').replaceAll('：', ':');
    final localPort = settings.getSetting(Constants.settingKeyLocalPort)?? Constants.settingDefaultLocalPort;
    final allowSendingToPublicServer = settings.getBooleanSetting(Constants.settingKeyAllowSendingToPublicServer, false);
    _servicePort = int.parse(localPort);
    _deviceId = deviceId;
    _networkStatus = NetworkStatus.starting;
    final useMulticast = !_useBonjour;
    _receivePort.listen((data) {
      if(data is SendPort) {
        MyLogger.info('Get SendPort from network isolate, start village protocol, using Bonjour=$_useBonjour');
        _sendPort = data;
        _gracefulStartVillage(localPort, cleanedServerList, deviceId, userPrivateInfo, useMulticast, logPath, allowSendingToPublicServer);
      } else if(data is Message) {
        if(_sendPort != null) {
          _onMessage(data);
        }
      }
    });
  }

  Future<bool> resume() => _resumeFuture ??= _resume().whenComplete(() { _resumeFuture = null; });

  Future<bool> _resume() async {
    if(_networkStatus != NetworkStatus.running || _sendPort == null) return false;
    final attempt = ++_resumeAttempt;
    MyLogger.info('Restore network after background');
    _nodes.clear();
    CallbackRegistry.triggerPeerNodesChanged(_nodes);
    final result = Completer<bool>();
    _resumeResult = result;
    try {
      final discovery = _bonjourDiscovery;
      final broadcast = _bonjourBroadcast;
      _bonjourDiscovery = null;
      _bonjourBroadcast = null;
      try {
        await discovery?.stop().timeout(const Duration(seconds: 5));
      } catch(error) {
        MyLogger.warn('Stop previous Bonjour discovery failed: $error');
      }
      try {
        await broadcast?.stop().timeout(const Duration(seconds: 5));
      } catch(error) {
        MyLogger.warn('Stop previous Bonjour broadcast failed: $error');
      }
      _sendPort!.send(Message(cmd: Command.resumeNetwork, parameter: attempt, stats: TimeCostStatistics()));
      if(!await result.future.timeout(const Duration(seconds: 20))) {
        MyLogger.warn('Network resume did not complete');
        return false;
      }
      if(_useBonjour) {
        await _startBonjour();
      }
      return true;
    } catch(error) {
      MyLogger.warn('Network restore failed: $error');
      return false;
    } finally {
      _resumeResult = null;
    }
  }

  void startBonjour() {
    MyLogger.info('Start Bonjour');
    if(_useBonjour) {
      _startBonjour();
    }
  }

  BroadcastMessages _buildVersionPublish(String latestVersion, int latestVersionTimestamp) {
    return BroadcastMessages(
      type: versionChainBroadcastType, // Publish version chain state instead of only the latest hash
      userPublicId: '', // Leave them empty for now, will be filled in the Villager implementation
      signature: '',
      messages: {
        'latest_version': latestVersion,
        'latest_version_timestamp': latestVersionTimestamp.toString(),
      }
    );
  }

  void sendVersionBroadcast(String latestVersion, int latestVersionTimestamp, TimeCostStatistics stats) {
    final msg = _buildVersionPublish(latestVersion, latestVersionTimestamp);
    stats.transportTime = Util.getTimeStamp();
    _sendPort?.send(Message(cmd: Command.sendBroadcast, parameter: SendBroadcastParameter(message: msg), stats: stats));

  }

  void sendVersionResolve(String latestVersion, int timestamp, String server, String version, TimeCostStatistics stats) {
    final publish = _buildVersionPublish(latestVersion, timestamp);
    stats.transportTime = Util.getTimeStamp();
    _sendPort?.send(
      Message(
        cmd: Command.sendBroadcast,
        parameter: SendBroadcastParameter(
          message: publish,
          resolvedVersion: version,
          targetPublicKey: server
        ),
        stats: stats
      )
    );
  }

  void sendApply(String applyDataStr, TimeCostStatistics stats) {
    if(!isStarted()) return;
    stats.transportTime = Util.getTimeStamp();
    _sendPort?.send(
      Message(
        cmd: Command.sendApply, // 7) send apply
        parameter: applyDataStr,
        stats: stats,
      ),
    );
  }

  /// Pack versionData in VersionChain, encrypt it, and sign it
  void sendNewVersionTree(List<VersionDataModel> versionData, int timestamp, TimeCostStatistics stats, String latestVersion, [String? transactionId]) {
    if(!isStarted()) return;
    var dag = _buildDag(versionData);
    VersionChain versionChain = VersionChain(
      versionDag: dag,
    );
    stats.transportTime = Util.getTimeStamp();
    _sendPort?.send(
      Message(
        cmd: Command.sendVersionTree,
        parameter: SendVersionTreeParameter(
          versionChain: versionChain,
          timestamp: timestamp,
          latestVersion: latestVersion,
          transactionId: transactionId,
        ),
        stats: stats,
      )
    );
  }

  void sendRequireVersions(List<String> versions, TimeCostStatistics stats) {
    if(!isStarted()) return;
    stats.transportTime = Util.getTimeStamp();
    _sendPort?.send(
      Message(
        cmd: Command.sendRequireVersions,
        parameter: SendRequireVersionsParameter(
          versions: versions,
        ),
        stats: stats,
      )
    );
  }

  void sendRequireVersionTree(String latestVersion, TimeCostStatistics stats) {
    // Reuse require versions message
    sendRequireVersions([latestVersion], stats);
  }

  void sendVersions(List<SendVersions> versions, TimeCostStatistics stats, {String? transactionId, bool failed = false}) {
    if(!isStarted()) return;
    stats.transportTime = Util.getTimeStamp();
    _sendPort?.send(
      Message(
        cmd: Command.sendVersions,
        parameter: SendVersionsParameter(
          versions: versions,
          transactionId: transactionId,
          failed: failed,
        ),
        stats: stats,
      )
    );
  }

  Completer<bool>? gracefulTerminate() {
    if(!isStarted()) return null;

    _bonjourBroadcast?.stop();
    _bonjourDiscovery?.stop();
    finished = Completer();
    _sendPort?.send(
      Message(
        cmd: Command.terminate,
        parameter: null,
        stats: TimeCostStatistics(), // Never used
      )
    );
    return finished!;
  }

  bool isStarted() => _networkStatus != NetworkStatus.unknown;

  NetworkStatus getNetworkStatus() {
    return _networkStatus;
  }

  bool isAlone() {
    if(_networkStatus != NetworkStatus.running) {
      return true;
    }
    for(final node in _nodes.values) {
      if(node.status == NodeStatus.inContact) {
        return false;
      }
    }
    return true;
  }

  List<NodeInfo> getNetworkDetails() {
    return _nodes.values.toList();
  }

  void _updateNodeList(List<NodeInfo> list) {
    for(final item in list) {
      final id = item.peer;
      if(item.status == NodeStatus.inContact && item.publicKey.isNotEmpty && item.device != '?') {
        _nodes.removeWhere((key, old) => key != id && old.publicKey == item.publicKey && old.device == item.device);
      }
      _nodes[id] = item;
    }
    CallbackRegistry.triggerPeerNodesChanged(_nodes);
  }

  void _onMessage(Message msg) {
    final controller = Controller();
    switch(msg.cmd) {
      case Command.resumeNetwork:
      case Command.terminate:
      case Command.startVillage:
      case Command.newNodeDiscovered:
      case Command.sendBroadcast:
      case Command.sendVersionTree:
      case Command.sendRequireVersions:
      case Command.sendVersions:
      case Command.sendApply: // 7) sendApply is handled in net_isolate
        // Do nothing, these parts are in net_isolate
        break;
      case Command.networkResumed:
        final result = _resumeResult;
        final (attempt, restored) = msg.parameter as (int, bool);
        if(attempt == _resumeAttempt && result != null && !result.isCompleted) {
          result.complete(restored);
        }
        break;
      case Command.villageStarted: // Only start bonjour after village started
        startBonjour();
        break;
      case Command.terminateOk:
        _receivePort.close();
        _isolate.kill();
        finished?.complete(true);
        break;
      case Command.networkStatus:
        if(msg.parameter is NetworkStatus) {
          if(_networkStatus != msg.parameter) {
            _networkStatus = msg.parameter;
            CallbackRegistry.triggerNetworkStatusChanged(msg.parameter);
          }
        }
        break;
      case Command.nodeStatus:
        if(msg.parameter is List<NodeInfo>) {
          var list = msg.parameter as List<NodeInfo>;
          MyLogger.info('Get node list: $list');
          _updateNodeList(list);
        }
        break;
      case Command.receiveVersionTreeConflict:
        final envelope = msg.parameter as UncipherMessage;
        final conflict = VersionTreeConflict.fromJson(jsonDecode(envelope.data));
        controller.receiveVersionTreeConflict(envelope.userPublicId, conflict.conflictVersion, msg.stats);
        break;
      case Command.receiveBroadcast:
        final param = msg.parameter as BroadcastMessages;
        final latestVersion = param.messages['latest_version'];
        msg.stats.receiveTime = Util.getTimeStamp();
        if(latestVersion != null) {
          controller.receiveVersionBroadcast(latestVersion, msg.stats);
        }
        break;
      case Command.receiveProvide:
        final param = msg.parameter as ReceiveProvideParameter;
        final processingTimer = Stopwatch()..start();
        msg.stats.receiveTime = Util.getTimeStamp();
        controller.receiveResources(param.resources, msg.stats);
        processingTimer.stop();
        final hasVersionTree = param.resources.any((resource) => resource.key == resourceKeyVersionTree);
        if(hasVersionTree) {
          msg.stats.versionTreeCost += processingTimer.elapsedMilliseconds;
        } else {
          msg.stats.versionCost += processingTimer.elapsedMilliseconds;
        }
        break;
      case Command.uploadProgress:
        final progress = msg.parameter as UploadProgressParameter;
        controller.eventTasksManager.triggerUpdateUploading(progress.transferId, progress.sent, progress.total, progress.finished);
        break;
      case Command.receiveQuery:
        final param = msg.parameter as ReceiveQueryParameter;
        final processingTimer = Stopwatch()..start();
        msg.stats.receiveTime = Util.getTimeStamp();
        controller.receiveRequireVersions(param.requiredObjects, msg.stats, param.transactionId);
        processingTimer.stop();
        msg.stats.requiredVersionsCost += processingTimer.elapsedMilliseconds;
        break;
      case Command.receiveOffer: // 6) handle receiveOffer from server
        final param = msg.parameter as UncipherMessage;
        msg.stats.receiveTime = Util.getTimeStamp();
        controller.receiveOffer(param, msg.stats);
        break;
    }
  }

  void _gracefulStartVillage(String localPort, String serverList, String deviceId, UserPrivateInfo userPrivateInfo, bool useMulticast, String? logPath, bool allowSendingToPublicServer) {
    _sendPort?.send(
      Message(
        cmd: Command.startVillage,
        parameter: StartVillageParameter(
          localPort: localPort,
          serverList: serverList,
          deviceId: deviceId,
          userInfo: userPrivateInfo,
          useMulticast: useMulticast,
          logPath: logPath,
          allowSendingToPublicServer: allowSendingToPublicServer,
        ),
        stats: TimeCostStatistics(), // Never used
      )
    );
  }

  List<VersionNode> _buildDag(List<VersionDataModel> data) {
    List<VersionNode> result = [];
    for(var item in data) {
      String versionHash = item.versionHash;
      var parents = item.parents.split(',');
      final timestamp = item.createdAt;
      var node = VersionNode(versionHash: versionHash, createdAt: timestamp, parents: parents);
      result.add(node);
    }
    return result;
  }

  Future<void> _startBonjour() async {
    await _startBonjourBroadcast();
    await _startBonjourDiscovery();
  }

  Future<void> _startBonjourBroadcast() async {
    BonsoirService service = BonsoirService(
      name: _bonjourName,
      type: _bonjourType,
      port: _servicePort,
      attributes: {
        'device': _deviceId,
      },
    );

    // And now we can broadcast it :
    BonsoirBroadcast broadcast = BonsoirBroadcast(service: service);
    await broadcast.initialize();
    await broadcast.start();
    _bonjourBroadcast = broadcast;
  }

  Future<void> _startBonjourDiscovery() async {
    BonsoirDiscovery discovery = BonsoirDiscovery(type: _bonjourType);
    await discovery.initialize();

    discovery.eventStream!.listen((event) {
      // `eventStream` is not null as the discovery instance is initialized.
      switch(event) {
        case BonsoirDiscoveryServiceFoundEvent():
          MyLogger.info('Bonjour service found : ${event.service.toJson()}');
          event.service.resolve(discovery.serviceResolver); // Should be called when the user wants to connect to this service.
        case BonsoirDiscoveryServiceResolvedEvent():
          MyLogger.info('Bonjour service resolved : ${event.service.toJson()}');
          final service = event.service;
          final host = service.host; // May be the host name, should be resolved to ip address
          final port = service.port;
          final deviceId = service.attributes['device'];
          if(host == null || deviceId == null) return;
          MyLogger.info('Bonjour node resolved: $host:$port, deviceId=$deviceId, current deviceId=$_deviceId');
          if(deviceId == _deviceId) return; // Ignore self

          _onDiscoverNewNode(host, port, deviceId);
        case BonsoirDiscoveryServiceLostEvent():
          MyLogger.info('Bonjour service lost : ${event.service.toJson()}');
        default:
          break;
      }
    });
    // Start the discovery **after** listening to discovery events :
    await discovery.start();
    _bonjourDiscovery = discovery;
  }

  void _onDiscoverNewNode(String host, int port, String deviceId) {
    MyLogger.info('Bonjour node discovered: $host:$port, deviceId=$deviceId');
    _sendPort?.send(
      Message(
        cmd: Command.newNodeDiscovered,
        parameter: NewNodeDiscoveredParameter(
          host: host,
          port: port,
          deviceId: deviceId,
        ),
        stats: TimeCostStatistics(), // Never used
      )
    );
  }
}
