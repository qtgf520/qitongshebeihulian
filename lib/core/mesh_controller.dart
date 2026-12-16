import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'discovery.dart';
import 'http_server.dart';
import 'link_arbiter.dart';
import 'local_store.dart';
import 'models.dart';
import 'native_bridge.dart';
import 'port_forward_service.dart';
import 'relay_service.dart';

/// 全局组网状态中枢。
///
/// 职责：聚合本机身份 / 网卡地址 / 在线设备 / 传输任务 / 服务运行状态，
/// 并通过 [ChangeNotifier] 通知 UI 刷新。所有服务（HTTP / UDP / P2P）生命周期
/// 都由这里统一管理，UI 只调这里的方法，不直接碰 socket。
class MeshController extends ChangeNotifier {
  MeshController._();

  static final MeshController instance = MeshController._();

  /// 对端心跳超时（超过即标记离线）。
  static const peerTimeout = Duration(seconds: 12);

  final NativeBridge _native = NativeBridge.instance;

  /// 原生桥（供 UI 层直接调保活 / 自启等系统能力）。
  NativeBridge get native => _native;

  late final QtHttpServer _http = QtHttpServer(
    identityOf: () => store.identity,
    ipListOf: () => ips.map((e) => e.address).toList(growable: false),
    peerListOf: () => peers,
    listFiles: () => store.listSharedFiles(),
    filePathOf: (name) => store.fileInShared(name),
    onIncomingFile: _onIncomingFile,
    version: appVersion,
  );

  late final DiscoveryService _discovery = DiscoveryService(
    identityOf: () => store.identity,
    ipListOf: () => ips,
    onPeer: _onPeerBeacon,
  );

  static const String appVersion = '1.1.0';

  LocalStore get store => LocalStore.instance;

  bool _inited = false;
  bool _busy = false;
  String _statusText = '正在初始化…';
  String? _lastError;

  final List<NetAddr> _ips = <NetAddr>[];
  final List<Peer> _peers = <Peer>[];
  final List<TransferTask> _transfers = <TransferTask>[];
  final List<SharedFile> _files = <SharedFile>[];

  Map<String, dynamic> _netInfo = <String, dynamic>{};
  Map<String, dynamic> _p2p = <String, dynamic>{'supported': false};

  Timer? _sweepTimer;
  Timer? _ipRefreshTimer;

  // ------------------------------------------------- 状态总线 / 链路 / 中继

  /// 实时状态日志总线（首页底部状态框订阅）。
  final StatusBus logs = StatusBus();

  /// 链路自适应仲裁器（WiFi↔P2P↔中继自动切换）。
  late final LinkArbiter arbiter = LinkArbiter(
    log: logs,
    transportOf: _currentTransport,
    lanPeerCountOf: () => onlinePeers.where((p) => !p.isManual).length,
    relayReadyOf: () => _relay.running,
    p2pConnectedOf: () => p2pConnected,
  );

  /// 内置 frpc 中继服务。
  late final RelayService _relay = RelayService(
    logSink: (level, msg) => logs.add(level, msg),
    onState: (state, {detail}) {
      if (detail != null && detail.isNotEmpty) {
        logs.info('中继 ${state.label}：$detail');
      } else {
        logs.info('中继 ${state.label}');
      }
      _notify();
    },
  );

  /// 端口转发管理器。
  late final PortForwardManager _forwarder = PortForwardManager(
    onUpdate: _notify,
  );

  bool _relayInited = false;

  RelayService get relay => _relay;
  PortForwardManager get forwarder => _forwarder;
  RelayConfig get relayConfig => store.relay;
  List<PortForward> get forwards =>
      List<PortForward>.unmodifiable(store.forwards);

  /// 当前链路模式（由仲裁器给出）。
  LinkMode get activeLink => arbiter.active;

  /// 把原生 networkInfo 映射成 Transport。
  Transport _currentTransport() {
    final hasNet = _netInfo['hasNetwork'] == true;
    if (!hasNet) {
      // 部分 ROM 不给 hasNetwork，用 wifiEnabled 兜底判断。
      return _netInfo['wifiEnabled'] == true ? Transport.wifi : Transport.none;
    }
    if (_netInfo['transportWifi'] == true) return Transport.wifi;
    if (_netInfo['transportCell'] == true) return Transport.cellular;
    return Transport.none;
  }

  // ---------------------------------------------------------------- getters

  bool get initialized => _inited;
  bool get busy => _busy;
  String get statusText => _statusText;
  String? get lastError => _lastError;

  List<NetAddr> get ips => List<NetAddr>.unmodifiable(_ips);
  List<Peer> get peers => List<Peer>.unmodifiable(_peers);
  List<TransferTask> get transfers => List<TransferTask>.unmodifiable(_transfers);
  List<SharedFile> get files => List<SharedFile>.unmodifiable(_files);
  Map<String, dynamic> get netInfo => Map<String, dynamic>.unmodifiable(_netInfo);
  Map<String, dynamic> get p2pStatus => Map<String, dynamic>.unmodifiable(_p2p);

  LocalIdentity get identity => store.identity;
  String get deviceName => identity.displayName;
  int get httpPort => identity.httpPort;
  int get discoveryPort => identity.discoveryPort;

  bool get httpRunning => _http.running;
  bool get discoveryRunning => _discovery.running;
  int get actualHttpPort => _http.port;

  List<String> get ipStrings =>
      _ips.map((e) => e.address).toList(growable: false);

  List<String> get localUrls => _ips
      .map((e) => 'http://${e.address}:${identity.httpPort}/')
      .toList(growable: false);

  List<Peer> get onlinePeers =>
      _peers.where((p) => p.online).toList(growable: false);

  bool get p2pSupported => _p2p['supported'] == true;
  bool get p2pConnected => _p2p['connected'] == true;

  // ------------------------------------------------------------- lifecycle

  Future<void> init() async {
    if (_inited) return;
    _busy = true;
    _notify();
    try {
      await store.init();
      await store.loadAdvanced();
      await _refreshIps();
      final ok = await _http.start(identity.httpPort);
      if (!ok) {
        // 首选端口被占，自动退避到 +1..+20 的可用端口，绝不静默失败。
        for (var p = identity.httpPort + 1; p <= identity.httpPort + 20; p++) {
          if (await _http.start(p)) {
            identity.httpPort = p;
            await store.saveIdentity();
            break;
          }
        }
      }
      await _discovery.start(identity.discoveryPort);
      await _refreshFiles();
      await refreshNetworkInfo();
      await refreshP2pStatus();

      _sweepTimer = Timer.periodic(const Duration(seconds: 4), (_) => _sweepPeers());
      _ipRefreshTimer = Timer.periodic(const Duration(seconds: 15), (_) {
        unawaited(_refreshIps());
      });

      // 启动链路仲裁 + 中继 + 转发规则
      arbiter.start();
      await _bootRelay();
      await _bootForwards();

      _inited = true;
      _statusText = _http.running
          ? '已就绪 · 端口 ${_http.port}'
          : 'HTTP 服务启动失败（端口被占用）';
      _lastError = _http.running ? null : _statusText;
    } catch (e) {
      _lastError = '$e';
      _statusText = '初始化异常：$e';
    } finally {
      _busy = false;
      _notify();
    }
  }

  @override
  void dispose() {
    _sweepTimer?.cancel();
    _ipRefreshTimer?.cancel();
    arbiter.dispose();
    unawaited(_forwarder.stopAll());
    unawaited(_relay.dispose());
    unawaited(_discovery.stop());
    unawaited(_http.stop());
    super.dispose();
  }

  // ------------------------------------------------------------ internals

  void _notify() {
    if (!hasListeners) return;
    notifyListeners();
  }

  Future<void> _refreshIps() async {
    final list = await _native.localAddresses();
    _ips
      ..clear()
      ..addAll(list);
    _notify();
  }

  Future<void> _refreshFiles() async {
    final list = await store.listSharedFiles();
    _files
      ..clear()
      ..addAll(list);
    _notify();
  }

  void _onPeerBeacon(Peer peer, {required bool fromBeacon}) {
    if (peer.id == identity.id) return;
    final idx = _peers.indexWhere((p) => p.id == peer.id);
    if (idx >= 0) {
      final old = _peers[idx];
      _peers[idx] = old.copyWith(
        name: peer.name,
        ip: peer.ip,
        port: peer.port,
        platform: peer.platform,
        // 手动添加的设备不被广播覆盖链路标签，其余以广播为准。
        mode: old.isManual ? old.mode : peer.mode,
        advertisedIps: peer.advertisedIps,
        lastSeen: DateTime.now(),
        online: true,
      );
    } else {
      _peers.add(peer);
    }
    _notify();
  }

  void _sweepPeers() {
    final now = DateTime.now();
    var changed = false;
    for (var i = 0; i < _peers.length; i++) {
      final p = _peers[i];
      // 手动设备不因广播超时掉线，它的在线与否由探活决定。
      if (p.isManual) continue;
      final stale = now.difference(p.lastSeen) > peerTimeout;
      if (p.online && stale) {
        _peers[i] = p.copyWith(online: false);
        changed = true;
      }
    }
    if (changed) _notify();
  }

  void _onIncomingFile(String name, int size) {
    _transfers.insert(
      0,
      TransferTask(
        id: 'in-${DateTime.now().microsecondsSinceEpoch}',
        fileName: name,
        direction: 'down',
        peerLabel: '对端推送',
        total: size,
        done: size,
        state: TransferState.done,
        message: '接收完成',
      ),
    );
    if (_transfers.length > 50) _transfers.removeRange(50, _transfers.length);
    unawaited(_refreshFiles());
    _notify();
  }

  // -------------------------------------------------------------- settings

  /// 修改设备名（立即广播新名字）。
  Future<void> setDeviceName(String name) async {
    final v = name.trim();
    if (v.isEmpty || v.length > 24) {
      _lastError = '设备名需 1-24 个字符';
      _notify();
      return;
    }
    identity.name = v;
    await store.saveIdentity();
    await _discovery.beaconNow();
    _statusText = '设备名已更新为「$v」';
    _notify();
  }

  /// 修改 HTTP 端口（重新绑定，失败回滚原端口）。
  Future<bool> setHttpPort(int port) async {
    if (port < 1024 || port > 65535) {
      _lastError = '端口需在 1024-65535 之间';
      _notify();
      return false;
    }
    final old = identity.httpPort;
    if (port == old && _http.running) return true;
    _busy = true;
    _notify();
    final actual = await _http.rebind(port);
    if (actual == 0) {
      // 绑定失败：尝试恢复旧端口，保证服务不中断。
      final restored = await _http.rebind(old);
      _busy = false;
      _lastError = restored == 0
          ? '端口 $port 绑定失败，且原端口 $old 恢复失败'
          : '端口 $port 被占用，已保留 $old';
      _statusText = _lastError!;
      _notify();
      return false;
    }
    identity.httpPort = actual;
    await store.saveIdentity();
    await _discovery.beaconNow();
    _busy = false;
    _lastError = null;
    _statusText = '端口已切换为 $actual';
    _notify();
    return true;
  }

  /// 修改发现端口（UDP）。
  Future<bool> setDiscoveryPort(int port) async {
    if (port < 1024 || port > 65535) {
      _lastError = '发现端口需在 1024-65535 之间';
      _notify();
      return false;
    }
    final ok = await _discovery.start(port);
    if (!ok) {
      _lastError = '发现端口 $port 绑定失败';
      _notify();
      return false;
    }
    identity.discoveryPort = port;
    await store.saveIdentity();
    _lastError = null;
    _statusText = '发现端口已切换为 $port';
    _notify();
    return true;
  }

  // ------------------------------------------------------------------ net

  Future<void> refreshNetworkInfo() async {
    _netInfo = await _native.networkInfo();
    _notify();
  }

  Future<void> refreshP2pStatus() async {
    _p2p = await _native.p2pStatus();
    _notify();
  }

  /// 触发 WiFi Direct 搜索（找不到设备也没关系，返回值可能为空）。
  Future<List<Map<String, dynamic>>> p2pDiscover() async {
    _statusText = '正在搜索附近设备…';
    _notify();
    final list = await _native.p2pDiscover();
    _statusText = list.isEmpty
        ? '附近未发现可直连设备（可用手动 IP 兜底）'
        : '发现 ${list.length} 个附近设备';
    _notify();
    return list;
  }

  Future<bool> p2pConnect(String address) async {
    _busy = true;
    _statusText = '正在建立 WiFi 直连…';
    _notify();
    final ok = await _native.p2pConnect(address);
    await refreshP2pStatus();
    await _refreshIps();
    _busy = false;
    _statusText = ok ? 'WiFi 直连已建立' : 'WiFi 直连失败（ROM 可能限制，可用手动 IP）';
    _notify();
    return ok;
  }

  Future<void> p2pDisconnect() async {
    await _native.p2pDisconnect();
    await refreshP2pStatus();
    await _refreshIps();
    _statusText = '已断开 WiFi 直连';
    _notify();
  }

  // --------------------------------------------------------------- peers

  /// 手动添加设备：支持 `192.168.1.5` / `192.168.1.5:8089` 两种写法。
  Future<Peer?> addPeerByAddress(String input) async {
    var raw = input.trim();
    if (raw.isEmpty) return null;
    var port = identity.httpPort;
    final colon = raw.lastIndexOf(':');
    if (colon > 0) {
      final maybePort = int.tryParse(raw.substring(colon + 1));
      if (maybePort != null) {
        port = maybePort;
        raw = raw.substring(0, colon);
      }
    }
    _busy = true;
    _statusText = '正在连接 $raw:$port …';
    _notify();
    final peer = await _discovery.probe(raw, port, mode: LinkMode.manual);
    _busy = false;
    if (peer == null) {
      _lastError = '无法连接 $raw:$port（确认对端已开启服务且在同一网络）';
      _statusText = _lastError!;
      _notify();
      return null;
    }
    final idx = _peers.indexWhere((p) => p.id == peer.id || (p.ip == peer.ip && p.port == peer.port));
    if (idx >= 0) {
      _peers[idx] = peer.copyWith(online: true);
    } else {
      _peers.add(peer);
    }
    _lastError = null;
    _statusText = '已连接 ${peer.name}（${peer.endpoint}）';
    _notify();
    return peer;
  }

  /// 刷新单个设备的在线状态与文件数。
  Future<void> refreshPeer(Peer peer) async {
    final p = await _discovery.probe(peer.ip, peer.port, mode: peer.mode);
    final idx = _peers.indexWhere((e) => e.key == peer.key);
    if (idx < 0) return;
    if (p == null) {
      _peers[idx] = _peers[idx].copyWith(online: false);
    } else {
      _peers[idx] = _peers[idx].copyWith(
        name: p.name,
        platform: p.platform,
        fileCount: p.fileCount,
        advertisedIps: p.advertisedIps,
        online: true,
        lastSeen: DateTime.now(),
      );
    }
    _notify();
  }

  void removePeer(Peer peer) {
    _peers.removeWhere((p) => p.key == peer.key);
    _notify();
  }

  void clearPeers() {
    _peers.clear();
    _notify();
  }

  /// 拉取对端共享文件列表。
  Future<List<SharedFile>> remoteFiles(Peer peer) async {
    try {
      final list = await MiniHttp.getJsonList(
        'http://${peer.ip}:${peer.port}/api/files',
        key: 'files',
      );
      return list
          .whereType<Map>()
          .map((e) => SharedFile.fromJson(e.map((k, v) => MapEntry(k.toString(), v))))
          .toList(growable: false);
    } catch (_) {
      return const <SharedFile>[];
    }
  }

  /// 读取对端设备详情。
  Future<RemoteDeviceInfo?> remoteInfo(Peer peer) async {
    try {
      final map = await MiniHttp.getJson(
        'http://${peer.ip}:${peer.port}/api/info',
      );
      return RemoteDeviceInfo.fromJson(map);
    } catch (_) {
      return null;
    }
  }

  // --------------------------------------------------------------- files

  Future<void> refreshFiles() => _refreshFiles();

  /// 导入本机文件到共享目录（走系统文件选择器）。
  Future<int> pickAndShare() async {
    final picked = await _native.pickFiles();
    if (picked.isEmpty) return 0;
    var count = 0;
    for (final f in picked) {
      if (f.path.isEmpty) continue;
      try {
        await store.importFile(f.path, f.name);
        count++;
      } catch (_) {}
    }
    await _refreshFiles();
    if (count > 0) {
      _statusText = '已导入 $count 个文件到共享目录';
      await _discovery.beaconNow();
      _notify();
    }
    return count;
  }

  Future<void> deleteShared(String name) async {
    try {
      final f = store.fileInShared(name);
      if (await f.exists()) await f.delete();
    } catch (_) {}
    await _refreshFiles();
  }

  /// 把共享文件推送到对端（原始字节流 POST）。
  Future<bool> pushFile(Peer peer, SharedFile file) async {
    final task = TransferTask(
      id: 'out-${DateTime.now().microsecondsSinceEpoch}',
      fileName: file.name,
      direction: 'up',
      peerLabel: peer.name,
      total: file.size,
    );
    _transfers.insert(0, task);
    if (_transfers.length > 50) _transfers.removeRange(50, _transfers.length);
    _notify();

    HttpClient? client;
    try {
      final local = store.fileInShared(file.name);
      if (!await local.exists()) throw StateError('本地文件不存在');
      final realSize = await local.length();
      task.total = realSize;

      client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      final uri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/upload?name=${Uri.encodeQueryComponent(file.name)}',
      );
      final req = await client.postUrl(uri).timeout(const Duration(seconds: 10));
      req.headers.set('x-qtlink-rev', '1');
      req.headers.contentType = ContentType.binary;
      req.contentLength = realSize;

      await for (final chunk in local.openRead()) {
        req.add(chunk);
        task.done += chunk.length;
        if (task.total > 0) _notify();
      }
      final resp = await req.close().timeout(const Duration(seconds: 30));
      final body = await resp.transform(const SystemEncoding().decoder).join();
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        task
          ..done = realSize
          ..state = TransferState.done
          ..message = '发送成功';
        _statusText = '已发送 ${file.name} → ${peer.name}';
        _notify();
        return true;
      }
      task
        ..state = TransferState.failed
        ..message = 'HTTP ${resp.statusCode} ${body.trim()}';
      _notify();
      return false;
    } catch (e) {
      task
        ..state = TransferState.failed
        ..message = '$e';
      _notify();
      return false;
    } finally {
      client?.close(force: true);
    }
  }

  /// 从对端拉取文件并保存到系统下载目录。
  Future<bool> pullFile(Peer peer, SharedFile file) async {
    final task = TransferTask(
      id: 'in-${DateTime.now().microsecondsSinceEpoch}',
      fileName: file.name,
      direction: 'down',
      peerLabel: peer.name,
      total: file.size,
    );
    _transfers.insert(0, task);
    if (_transfers.length > 50) _transfers.removeRange(50, _transfers.length);
    _notify();

    HttpClient? client;
    File? tmp;
    try {
      final dir = await Directory('${store.sharedDir.path}/../tmp').create(recursive: true);
      tmp = File('${dir.path}/${DateTime.now().microsecondsSinceEpoch}_${file.name}');
      client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      final uri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/download?name=${Uri.encodeQueryComponent(file.name)}',
      );
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 10));
      final resp = await req.close().timeout(const Duration(seconds: 20));
      if (resp.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final sink = tmp.openWrite();
      var got = 0;
      await for (final chunk in resp) {
        sink.add(chunk);
        got += chunk.length;
        task.done = got;
        if (task.total > 0) _notify();
      }
      await sink.flush();
      await sink.close();

      // 一份进共享目录（App 内可见），一份进系统下载目录（方便其他 App 用）。
      await store.importFile(tmp.path, file.name);
      final saved = await _native.saveToDownloads(tmp.path, file.name);

      task
        ..done = got
        ..state = TransferState.done
        ..message = saved != null ? '已保存到 $saved' : '已保存到共享目录';
      _statusText = '已接收 ${file.name}（${file.sizeLabel}）';
      await _refreshFiles();
      _notify();
      return true;
    } catch (e) {
      task
        ..state = TransferState.failed
        ..message = '$e';
      _notify();
      return false;
    } finally {
      client?.close(force: true);
      try {
        if (tmp != null && await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  void clearTransfers() {
    _transfers.clear();
    _notify();
  }

  void clearError() {
    _lastError = null;
    _notify();
  }

  /// 重启全部服务（设置页「重启服务」）。
  Future<void> restartServices() async {
    _busy = true;
    _statusText = '正在重启服务…';
    _notify();
    await _discovery.stop();
    await _http.stop();
    final ok = await _http.start(identity.httpPort);
    await _discovery.start(identity.discoveryPort);
    await _refreshIps();
    _busy = false;
    _statusText = ok ? '服务已重启 · 端口 ${_http.port}' : 'HTTP 重启失败';
    _notify();
  }

  /// 回到前台时做一次真实探活。
  ///
  /// 长时间驻留后台后 socket 可能已被系统回收，此时 httpRunning 仍为 true
  /// 但实际已不可达；这里用本机 127.0.0.1 打一次 /api/ping 确认活着，
  /// 失败则自动重启，避免「显示正常但对方连不上」的哑故障。
  Future<void> ensureAlive() async {
    if (!_inited) return;
    await _refreshIps();
    if (_http.running) {
      try {
        final ok = await MiniHttp.getJson(
          'http://127.0.0.1:${_http.port}/api/ping',
          timeout: const Duration(seconds: 3),
        );
        if (ok['ok'] == true) {
          _statusText = '已就绪 · 端口 ${_http.port}';
          _notify();
          return;
        }
      } catch (_) {
        // 探活失败，走重启
      }
      _statusText = '检测到服务已失效，正在自动恢复…';
      _notify();
      await restartServices();
    } else {
      await restartServices();
    }
  }

  // -------------------------------------------------------------- 中继控制

  /// App 启动时按配置决定是否拉起中继。
  Future<void> _bootRelay() async {
    try {
      if (!_relayInited) {
        final bin = await _native.nativeLibPath('libfrpc.so');
        await _relay.init(
          binPath: bin ?? '',
          confDir: store.sharedDir.parent.path,
          deviceTag: identity.id,
        );
        _relayInited = true;
      }
      final cfg = store.relay;
      if (cfg.enabled && cfg.autoStart && cfg.configured) {
        // 中继必须映射到真实的 HTTP 端口，否则公网进来打不到本机服务。
        final lp = _http.port > 0 ? _http.port : identity.httpPort;
        if (lp > 0 && lp != cfg.remotePort) {
          logs.info('中继映射 127.0.0.1:$lp → 公网 ${cfg.serverAddr}:${cfg.remotePort}');
        }
        await _relay.applyConfig(
          serverAddr: cfg.serverAddr,
          serverPort: cfg.serverPort,
          token: cfg.token,
          remotePort: cfg.remotePort,
          localPort: lp,
          useTls: cfg.useTls,
          autoStart: true,
        );
      } else if (!cfg.configured) {
        logs.info('中继未配置（可在设置页填写服务器与端口）');
      }
    } catch (e) {
      logs.warn('中继初始化异常：$e');
    }
  }

  /// 保存中继配置并立即生效。
  Future<void> saveRelayConfig({
    required bool enabled,
    required String serverAddr,
    required int serverPort,
    required String token,
    required int remotePort,
    required bool useTls,
    required bool autoStart,
  }) async {
    final cfg = store.relay
      ..enabled = enabled
      ..serverAddr = serverAddr.trim()
      ..serverPort = serverPort
      ..token = token.trim()
      ..remotePort = remotePort
      ..useTls = useTls
      ..autoStart = autoStart;
    await store.saveAdvanced();
    await _relay.stop();
    if (enabled && cfg.configured && cfg.autoStart) {
      await _relay.applyConfig(
        serverAddr: cfg.serverAddr,
        serverPort: cfg.serverPort,
        token: cfg.token,
        remotePort: cfg.remotePort,
        localPort: _http.port > 0 ? _http.port : 8089,
        useTls: cfg.useTls,
        autoStart: true,
      );
    } else if (enabled && cfg.configured) {
      logs.info('中继已启用但未开启自动启动（可点「重连中继」）');
    }
    _statusText = enabled ? '中继配置已保存' : '中继已关闭';
    _notify();
  }

  /// 手动重启中继。
  Future<void> restartRelay() async {
    if (!store.relay.configured) {
      _lastError = '请先填写中继服务器、令牌与公网端口';
      _notify();
      return;
    }
    await _relay.stop();
    await _relay.start();
    _notify();
  }

  // -------------------------------------------------------------- 端口转发

  /// 启动所有 enabled 的转发规则。
  Future<void> _bootForwards() async {
    for (final f in store.forwards) {
      if (f.enabled) await _forwarder.apply(f);
    }
  }

  Future<void> addForward(PortForward rule) async {
    final err = rule.validate();
    if (err != null) {
      _lastError = err;
      _notify();
      return;
    }
    // 不能占用本机自己的服务端口，否则会把 HTTP 服务/发现服务挤掉。
    if (rule.localPort == identity.httpPort ||
        rule.localPort == identity.discoveryPort) {
      _lastError = '本地端口 ${rule.localPort} 已被本机组网服务占用';
      _notify();
      return;
    }
    if (store.forwards.any((e) => e.localPort == rule.localPort)) {
      _lastError = '本地端口 ${rule.localPort} 已被其他规则占用';
      _notify();
      return;
    }
    // 自己转发到自己会造成回环，直接拦掉。
    if (rule.targetHost.trim() == '127.0.0.1' &&
        rule.targetPort == rule.localPort) {
      _lastError = '目标地址与本地端口相同，会形成回环';
      _notify();
      return;
    }
    store.forwards.add(rule);
    await store.saveAdvanced();
    await _forwarder.apply(rule);
    logs.ok('转发已添加 ${rule.localPort} → ${rule.target}');
    _lastError = null;
    _notify();
  }

  Future<void> updateForward(PortForward rule, {bool restart = true}) async {
    final idx = store.forwards.indexWhere((e) => e.id == rule.id);
    if (idx < 0) return;
    store.forwards[idx] = rule;
    await store.saveAdvanced();
    if (restart) await _forwarder.apply(rule);
    _notify();
  }

  Future<void> removeForward(String id) async {
    await _forwarder.stop(id);
    store.forwards.removeWhere((e) => e.id == id);
    await store.saveAdvanced();
    _notify();
  }

  Future<void> toggleForward(PortForward rule, bool enabled) async {
    rule.enabled = enabled;
    await store.saveAdvanced();
    await _forwarder.apply(rule);
    _notify();
  }

  /// 生成一条转发规则的 id。
  String newForwardId() =>
      'fwd-${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';
}