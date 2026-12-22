import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'discovery.dart';
import 'http_server.dart';
import 'link_arbiter.dart';
import 'local_store.dart';
import 'models.dart';
import 'native_bridge.dart';
import 'port_forward_service.dart';
import 'proxy_engine.dart';
import 'relay_service.dart';
import 'throttle.dart';
import 'transfer_engine.dart';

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

  late final ProxyEngine _proxy = ProxyEngine(
    // 白名单：只有「明确被授权使用本机网络」的设备 IP 才能借用出口。
    // 判定用 IP 而不是设备 ID，因为 TCP 层只拿得到对端地址；
    // 已授权设备离线/换 IP 时按 IP 匹配会失效，这是刻意的保守策略。
    authorize: _shareAuthorize,
    log: (m) => logs.info(m),
  );

  /// 代理引擎（供 UI 展示端口 / 连接数）。
  ProxyEngine get proxy => _proxy;

  /// 是否允许该 IP 借用本机网络。
  bool _shareAuthorize(String ip) {
    if (ip.isEmpty) return false;
    for (final p in sharePolicies) {
      if (!p.allowMeShareTo) continue;
      final peer = _peers.where((e) => e.id == p.peerId).toList(growable: false);
      for (final e in peer) {
        if (e.ip == ip) return true;
        // 直连/P2P 场景下对端可能以 meshIp 出现。
        if (e.meshIp.isNotEmpty && e.meshIp == ip) return true;
        if (e.advertisedIps.contains(ip)) return true;
      }
    }
    return false;
  }

  /// 按当前策略同步代理启停：有人被授权就开，全关就停。
  ///
  /// 端口固定取 HTTP 端口 +1，与 HTTP 服务形成「一个给 API/文件，一个给代理」的
  /// 稳定布局，用户只需记住「端口+1 就是共享网络代理端口」。
  Future<void> _syncShareProxy() async {
    // v1.10.0：先同步持锁。共享一开就持 PARTIAL_WAKE_LOCK，一停就释放。
    // 这是「黑屏后掉线」的根治点：不持锁时屏幕一关 CPU 进 Doze，
    // Dart 侧 Timer 全停、心跳停发，对端 12s 就判本机离线。
    unawaited(_syncShareWakeLock());
    if (!netSharingActive) {
      if (_proxy.running) {
        await _proxy.stop();
        logs.info('网络共享代理已停止（无授权设备）');
        _notify();
      }
      return;
    }
    if (_proxy.running) {
      _notify();
      return;
    }
    final base = (httpPort > 0 ? httpPort : 8089) + 1;
    final p = await _proxy.start(base);
    if (p > 0) {
      _statusText = '网络共享已开启：代理端口 $p（SOCKS5 / HTTP）';
    } else {
      _statusText = '网络共享启动失败：端口占用';
    }
    _notify();
  }

  late final QtHttpServer _http = QtHttpServer(
    identityOf: () => store.identity,
    ipListOf: () => ips.map((e) => e.address).toList(growable: false),
    peerListOf: () => peers,
    listFiles: () => store.listSharedFiles(),
    filePathOf: (name) => store.fileInShared(name),
    onIncomingFile: _onIncomingFile,
    version: appVersion,
    shareStateOf: () => <String, dynamic>{
      'enabled': netSharingActive,
      'count': netSharingCount,
      // peers 字段与 Windows 端 /api/share 严格同构，
      // 便于任意一端（含 Web 控制台、第三方脚本）统一消费。
      'peers': sharePolicies
          .map((p) => <String, dynamic>{
                'peerId': p.peerId,
                'peerName': p.peerName,
                'allowShareToMe': p.allowShareToMe,
                'allowMeShareTo': p.allowMeShareTo,
              })
          .toList(growable: false),
      // 代理运行状态：对端可据此判断「本机是否真的在提供出口、端口多少」。
      'proxy': _proxy.snapshot(),
    },
    onSharePolicySet: _onShareRequest,
    // ------------------------------- v1.8.0 Web 控制台所需 4 个回调
    // 限速：读本机已持久化的 bps；写直接复用 setThrottleBps，
    // 保证「控制台改限速」与「App 内改限速」走同一条路径、立即生效。
    throttleOf: () => throttleBps,
    onThrottleSet: (int bps) {
      unawaited(setThrottleBps(bps));
      return true;
    },
    // 重新查找设备：复用 scanNearby 的三段式（广播 burst + 子网扫 + 探活）。
    onScanNow: () async {
      await scanNearby();
    },
    // 打开共享目录：Android 无「资源管理器」，改为唤起系统文件管理器定位目录。
    onOpenShared: _openSharedDir,
    // 本机监听端口清单（v1.12.0）：对端经 /api/ports 或 /api/info 拿同一份。
    portsOf: () => _localPorts,
    // v1.13.0：清单来源一并对外，对端才能区分「全量」与「降级清单」。
    portsSourceOf: () => _portsSource,
    // v1.14.0：应用图标按需下发（GET /api/icon?pkg=），对端展示「哪个 App 在听」。
    appIconOf: (pkg) => _native.appIcon(pkg),
  );

  late final DiscoveryService _discovery = DiscoveryService(
    identityOf: () => store.identity,
    ipListOf: () => ips,
    onPeer: _onPeerBeacon,
    portCountOf: () => _localPorts.length,
  );

  static const String appVersion = '1.14.0';

  LocalStore get store => LocalStore.instance;

  bool _inited = false;
  bool _busy = false;
  String _statusText = '正在初始化…';
  String? _lastError;

  final List<NetAddr> _ips = <NetAddr>[];
  final List<Peer> _peers = <Peer>[];
  final List<TransferTask> _transfers = <TransferTask>[];
  final List<SharedFile> _files = <SharedFile>[];

  /// 已请求取消的任务 id 集合（传输循环每 chunk 检查一次）。
  final Set<String> _cancelled = <String>{};

  /// 限速令牌桶（throttleBps 变更时重建）。
  TokenBucket? _bucket;

  /// 最近一次任务落盘时间（节流，避免每 chunk 都写文件）。
  int _lastPersistAt = 0;

  Map<String, dynamic> _netInfo = <String, dynamic>{};
  Map<String, dynamic> _p2p = <String, dynamic>{'supported': false};

  Timer? _sweepTimer;
  Timer? _ipRefreshTimer;
  Timer? _probeTimer;
  Timer? _autoScanTimer;
  Timer? _blePollTimer;

  /// 网络变化轮询定时器（原生 NetworkCallback → 缓存 → 这里拉取）。
  Timer? _netPollTimer;

  /// 网络事件签名去重：同一签名只重建一次，避免系统重复回调导致抖动。
  String _lastNetSignature = '';

  /// 网络重建进行中（防止并发重建，socket 重复绑定会互相打死）。
  bool _rebuilding = false;

  /// 当前网络类型（来自原生上报：wifi / cell / eth / other / none）。
  String _netKind = 'none';

  /// 是否已连接网络（原生 ConnectivityManager 判定）。
  bool _netConnected = false;

  /// 蓝牙通道是否已经拉起。
  bool _bleUp = false;

  /// v1.14.0：用户主动退出组网进行中（防重入：巡检每 4 秒，退出流程要几百毫秒）。
  bool _stoppingByUser = false;

  /// v1.14.0：是否被用户主动退出（true 时 UI 显示「已退出」，不再显示错误态）。
  bool _userStopped = false;

  /// 用户是否主动退出过组网（供 UI 区分「退出」与「故障」）。
  bool get userStopped => _userStopped;

  /// 蓝牙能力状态（供 UI 展示诊断：不支持 / 无权限 / 已开启）。
  String _bleNote = '';

  /// 主动查找/扫网进行中（防止重复触发叠加耗电）。
  bool _scanning = false;

  // ------------------------------------------------- 本机端口清单（v1.12.0）

/// 本机监听端口缓存（init 与每 30s 定时器刷新）。
  final List<LocalPortInfo> _localPorts = <LocalPortInfo>[];
  /// 端口数据来源（v1.13.0）：direct / shizuku / own（降级：本 App 登录端口）/ none。
  String _portsSource = 'none';
  /// Shizuku 授权状态快照（v1.13.0）：installed / binderAlive / permission / ready。
  Map<String, dynamic> _shizukuState = <String, dynamic>{};
  /// 对端端口缓存：peerKey → (list, fetchedAt)，10s 内不重复拉取。
  final Map<String, _PeerPorts> _peerPorts = <String, _PeerPorts>{};
  /// 端口刷新进行中（防并发叠打）。
  bool _portsRefreshing = false;
  Timer? _portsTimer;
  /// 当前缓存（http_server 的 portsOf 回调读它）。
  List<LocalPortInfo> get localPorts => List<LocalPortInfo>.unmodifiable(_localPorts);
  /// 端口数据来源（v1.13.0）。
  String get portsSource => _portsSource;
  /// 是否拿到了「全系统端口清单」（false = 仅本 App 端口，UI 要给引导）。
  bool get portsFull => _portsSource == 'direct' || _portsSource == 'shizuku';
  /// Shizuku 是否「binder 在 + 已授权」，可直接读端口。
  bool get shizukuReady => _shizukuState['ready'] == true;
  /// Shizuku 是否已安装。
  bool get shizukuInstalledNow => _shizukuState['installed'] == true;
  /// Shizuku 状态快照（只读）。
  Map<String, dynamic> get shizukuState =>
      Map<String, dynamic>.unmodifiable(_shizukuState);
  /// 来源的人类可读说明（给 UI 直接显示）。
  String get portsSourceLabel {
    switch (_portsSource) {
      case 'direct':
        return '系统端口表（直读）';
      case 'shizuku':
        return '系统端口表（Shizuku）';
      case 'own':
        return '仅本应用端口（未获 Shizuku 授权）';
      case 'desktop':
        return '系统端口表（netstat）';
      default:
        return '未取到端口表';
    }
  }

  /// 刷新 Shizuku 状态（init 与授权后调用）。
  Future<void> refreshShizukuStatus() async {
    try {
      _shizukuState = await _native.shizukuStatus();
    } catch (_) {
      _shizukuState = <String, dynamic>{};
    }
    _notify();
  }

  /// 拉起 Shizuku App（安装引导 / 启动服务引导，v1.13.0）。
  Future<bool> openShizuku() async {
    final ok = await _native.openShizuku();
    if (ok) {
      // 回到本 App 后状态可能已变，稍等再刷一次。
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await refreshShizukuStatus();
      await refreshLocalPorts();
    }
    return ok;
  }

  /// 请求 Shizuku 授权（弹管理器框）→ 授权完成后立刻刷一次端口清单。
  Future<bool> requestShizukuPermission() async {
    final ok = await _native.requestShizukuPermission();
    if (!ok) return false;
    // 授权框是异步确认的，稍等再刷状态与端口。
    await Future<void>.delayed(const Duration(milliseconds: 800));
    await refreshShizukuStatus();
    await refreshLocalPorts();
    return true;
  }

  /// 降级清单：本 App 自己开的监听端口（无需任何权限即可确定）。
  ///
  /// 为什么需要它：Android 10+ 未授权 Shizuku 时读不到 /proc/net，
  /// 若只给空列表用户会以为功能坏了（v1.12.0 的 bug）。这里至少把
  /// HTTP / 发现 / 代理 / 转发 / 中继这些确凿在听的端口列出来。
  List<LocalPortInfo> _ownServicePorts() {
    final out = <LocalPortInfo>[];
    void addTcp(int port, String addr, String label) {
      if (port <= 0) return;
      out.add(LocalPortInfo(
        port: port,
        protocol: 'tcp',
        localAddr: addr,
        own: true,
        owner: label,
        endpoint: '$addr:$port',
      ));
    }

    addTcp(actualHttpPort == 0 ? httpPort : actualHttpPort, '*', '组网 HTTP 服务');
    if (_proxy.running && _proxy.port > 0) {
      addTcp(_proxy.port, '*', '网络共享代理');
    }
    for (final f in store.forwards) {
      if (f.running) addTcp(f.localPort, '*', '端口转发 ${f.target}');
    }
    if (_relay.running && _relay.localPort > 0) {
      addTcp(_relay.localPort, '127.0.0.1', '中继本地端口');
    }
    final disc = store.identity.discoveryPort;
    if (disc > 0) {
      out.add(LocalPortInfo(
        port: disc,
        protocol: 'udp',
        localAddr: '*',
        own: true,
        owner: '组网设备发现',
        endpoint: '*:$disc',
      ));
    }
    out.sort((a, b) {
      final c = a.protocol.compareTo(b.protocol);
      return c != 0 ? c : a.port.compareTo(b.port);
    });
    return out;
  }

  /// 刷新本机端口清单（init 首次调用 + 定时器周期调用，手动也可）。
  Future<void> refreshLocalPorts() async {
    if (_portsRefreshing) return;
    _portsRefreshing = true;
    try {
      final snap = await _native.localPortsSnapshot();
      _localPorts.clear();
      if (snap.isFull && snap.ports.isNotEmpty) {
        _localPorts.addAll(snap.ports);
        _portsSource = snap.source;
      } else {
        // 降级：列本 App 自己的服务端口，并明示来源，UI 据此提示去授权。
        _localPorts.addAll(_ownServicePorts());
        _portsSource = _localPorts.isEmpty ? 'none' : 'own';
      }
      // 对端列表也顺带刷新一遍（仅在线且有 IP 的），
      // 保证「点设备进去看端口」时数据是热的，无需等 10s 缓存过期。
      unawaited(_refreshPeerPorts());
    } finally {
      _portsRefreshing = false;
    }
    _notify();
  }

  /// 拉某台对端的端口清单（GET 对端 /api/ports，10s 内复用缓存）。
  Future<List<LocalPortInfo>> remotePorts(Peer peer) async {
    final snap = await remotePortsSnapshot(peer);
    return snap.ports;
  }
  /// 拉对端端口清单 + 来源（v1.13.0）。
  ///
  /// 为什么单独给一个快照方法：对端可能只报了自己的服务端口（没拿到
  /// Shizuku 授权），来源字段能让 UI 明说「对方只列出应用端口」，
  /// 而不是让用户以为对方机器上只有这几个端口。
  Future<LocalPortsSnapshot> remotePortsSnapshot(Peer peer) async {
    final key = peer.key;
    final now = DateTime.now();
    final hit = _peerPorts[key];
    if (hit != null && now.difference(hit.fetchedAt) < const Duration(seconds: 10)) {
      return LocalPortsSnapshot(ports: hit.ports, source: hit.source);
    }
    if (peer.ip.isEmpty) {
      return LocalPortsSnapshot(ports: const <LocalPortInfo>[], source: 'none');
    }
    try {
      final map = await MiniHttp.getJson(
        'http://${peer.ip}:${peer.port}/api/ports',
        timeout: const Duration(seconds: 3),
      );
      final raw = map['ports'];
      final out = <LocalPortInfo>[];
      if (raw is List) {
        for (final item in raw) {
          if (item is Map) {
            out.add(LocalPortInfo.fromJson(
                item.map((k, v) => MapEntry(k.toString(), v))));
          }
        }
      }
      // 老版本对端没有 source 字段：按有数据即全量处理，避免误报降级。
      final src = (map['source'] is String && (map['source'] as String).isNotEmpty)
          ? map['source'] as String
          : (out.isEmpty ? 'none' : 'direct');
      _peerPorts[key] = _PeerPorts(out, now, src);
      return LocalPortsSnapshot(ports: out, source: src);
    } catch (_) {
      // 拉不到不报错：保留旧缓存（若有），让 UI 展示「获取失败」而不是崩。
      if (hit != null) {
        return LocalPortsSnapshot(ports: hit.ports, source: hit.source);
      }
      return LocalPortsSnapshot(ports: const <LocalPortInfo>[], source: 'none');
    }
  }

  /// 对端应用图标缓存：`host|port|pkg` → PNG 字节（null = 拉过但拿不到）。
  /// v1.14.0：图标按需拉（GET 对端 /api/icon?pkg=），避免 /api/ports 变大。
  final Map<String, List<int>?> _peerIcons = <String, List<int>?>{};

  /// 拉对端某包名的应用图标（PNG 字节），命中缓存直接返回。
  Future<List<int>?> remoteIcon(Peer peer, String pkg) {
    final host = peer.ip.isNotEmpty ? peer.ip : peer.meshIp;
    return remoteIconByHost(host, peer.port, pkg);
  }

  /// 便捷重载：直接用「宿主地址 + 对端 HTTP 端口 + 包名」拉图标。
  ///
  /// 注意第二个参数是对端的 **HTTP 服务端口**（`Peer.port`），
  /// 不是端口条目里那个「被监听的端口」——两者完全不同，混用会一律 404。
  Future<List<int>?> remoteIconByPkg(String host, int peerHttpPort, String pkg) =>
      remoteIconByHost(host, peerHttpPort, pkg);

  /// 拉对端某包名的应用图标（PNG 字节），命中缓存直接返回。
  ///
  /// 失败返回 null（调用方用占位图标兜底），不抛异常、不阻塞 UI。
  Future<List<int>?> remoteIconByHost(String host, int port, String pkg) async {
    if (pkg.isEmpty || host.isEmpty || port <= 0) return null;
    final key = '$host|$port|$pkg';
    if (_peerIcons.containsKey(key)) return _peerIcons[key];
    try {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
      try {
        final uri = Uri.parse(
            'http://$host:$port/api/icon?pkg=${Uri.encodeQueryComponent(pkg)}');
        final req = await client.getUrl(uri).timeout(const Duration(seconds: 3));
        final resp = await req.close().timeout(const Duration(seconds: 3));
        if (resp.statusCode != HttpStatus.ok) {
          await resp.drain<void>();
          _peerIcons[key] = null;
          return null;
        }
        final chunks = <int>[];
        await for (final c in resp.timeout(const Duration(seconds: 4))) {
          chunks.addAll(c);
          // 防御：单个图标不应超过 256KB，超了直接放弃避免内存被对端打爆。
          if (chunks.length > 256 * 1024) {
            _peerIcons[key] = null;
            return null;
          }
        }
        final out = chunks.isEmpty ? null : chunks;
        _peerIcons[key] = out;
        return out;
      } finally {
        client.close(force: true);
      }
    } catch (_) {
      _peerIcons[key] = null;
      return null;
    }
  }

  /// 后台批量刷新全部在线对端的端口（内部节流，不单独触发 UI 重建）。
  Future<void> _refreshPeerPorts() async {
    for (final p in onlinePeers) {
      if (p.ip.isEmpty) continue;
      final now = DateTime.now();
      final hit = _peerPorts[p.key];
      if (hit != null && now.difference(hit.fetchedAt) < const Duration(seconds: 30)) {
        continue;
      }
      unawaited(_fetchPeerPorts(p));
    }
  }

  Future<void> _fetchPeerPorts(Peer p) async {
    try {
      await remotePorts(p);
    } catch (_) {}
  }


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

  /// 主动查找/扫网进行中（UI 显示进度用）。
  bool get scanning => _scanning;

  /// 是否允许本机主动发现/连接附近设备。
  bool get autoConnect => identity.autoConnect;

  /// 本机组网虚拟 IP（如 10.66.0.1）。
  String get meshIp => identity.meshIp;

  /// 本机机型（如 V2171A）。
  String get deviceModel => identity.model;

  /// 当前网络类型（wifi / cell / eth / other / none）。
  String get netKind => _netKind;

  /// 是否已连上网络（原生 ConnectivityManager 判定）。
  bool get netConnected => _netConnected;

  // ------------------------------------------------------------- lifecycle

  Future<void> init() async {
    if (_inited) return;
    _busy = true;
    _notify();
    try {
      await store.init();
      await store.loadAdvanced();
      // 恢复上次的限速设置与传输历史（重启后用户能看到真实进度）。
      if (store.throttleBps > 0) {
        _bucket = TokenBucket(bytesPerSecond: store.throttleBps);
      }
      if (store.transfers.isNotEmpty) {
        _transfers
          ..clear()
          ..addAll(store.transfers.take(50));
        // 上次被杀时正在跑的任务，重启后标记为「已中断」供用户手动续传。
        for (final t in _transfers) {
          if (t.state == TransferState.running) {
            t.state = TransferState.failed;
            t.message = '上次传输被中断，点重试可从断点续传';
          }
        }
      }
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
      // 按持久化的共享策略恢复代理：上次开着共享网络，重启后不该悄悄失效。
      unawaited(_syncShareProxy());

      _sweepTimer = Timer.periodic(const Duration(seconds: 4), (_) => _sweepPeers());
      _ipRefreshTimer = Timer.periodic(const Duration(seconds: 15), (_) {
        unawaited(_refreshIps());
      });

      // 机型 + 虚拟 IP：机型用于「按机型区分设备」，虚拟 IP 用于多设备稳定互通。
      try {
        final model = await _native.deviceModel();
        if (model.isNotEmpty && identity.model != model) {
          identity.model = model;
          await store.saveIdentity();
        }
      } catch (_) {}
      if (identity.meshIp.isEmpty) {
        identity.meshIp = _meshIpFor(identity.id);
        await store.saveIdentity();
      }

      // 探活循环：每 6 秒真实探一次所有已知设备，刷新在线状态与 rtt。
      // 这是「已连接但在线列表不同步」的根治点。
      _probeTimer = Timer.periodic(const Duration(seconds: 6), (_) {
        unawaited(_probeAllPeers());
      });

      // 自动发现（省电策略）：
      // - 每 45 秒一次「轻量探测」：只发广播 burst + 探活已知设备，不扫网，几乎不耗电；
      // - 全量子网深扫只在用户点「查找设备」时执行。
      // 开关关闭时本机完全不主动发包，只被动应答别人的广播。
      if (identity.autoConnect) {
        unawaited(scanNearby(deep: false));
        _autoScanTimer = Timer.periodic(const Duration(seconds: 45), (_) {
          if (identity.autoConnect) unawaited(scanNearby(deep: false));
        });
      }

      // 蓝牙互补发现通道：UDP 被路由器隔离时的最后一条路。
      // 开关打开才拉起；拉不起来（无权限/机型不支持）只降级不报错。
      if (identity.bleEnabled) {
        unawaited(_bootBle());
      }

      // 启动链路仲裁 + 中继 + 转发规则
      arbiter.start();
      await _bootRelay();
      await _bootForwards();

      // 网络变化监听：这是「断开 WiFi 后组网瘫痪、重连也不恢复」的根治点。
      // 原生 NetworkCallback 一上报，立刻重建 UDP/HTTP socket 并清僵尸 peer。
      unawaited(_bootNetworkWatch());

      // 本机端口清单：先读 Shizuku 状态再首刷，之后每 30s 定时刷（v1.12.0 / v1.13.0）。
      // 先刷状态的原因：UI 要据此显示「去授权 Shizuku」引导，别让用户对着空表。
      unawaited(refreshShizukuStatus().then((_) => refreshLocalPorts()));
      _portsTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        unawaited(refreshLocalPorts());
      });

      _inited = true;
      _statusText = _http.running
          ? '已就绪 · 端口 ${_http.port}'
          : 'HTTP 服务启动失败（端口被占用）';
      _lastError = _http.running ? null : _statusText;
      // 首刷一次常驻通知（此后由 4 秒巡检节流同步）。
      unawaited(_syncNotification());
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
    _probeTimer?.cancel();
    _autoScanTimer?.cancel();
    _blePollTimer?.cancel();
    _netPollTimer?.cancel();
    _portsTimer?.cancel();
    unawaited(_native.networkWatchStop());
    if (_bleUp) unawaited(_native.bleStop());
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

  /// 供外部（启动门等非 UI 组件）主动触发一次 UI 刷新。
  void notifyExternal() => _notify();

  /// 常驻通知栏文案同步（诉求⑤：不用只看到它亮着，要看到有用信息）。
  ///
  /// 设计取舍：
  /// - 不做高频刷新。通知栏重绘在部分 ROM 上有成本，且用户根本看不清毫秒级变化；
  /// - 只在「内容真的变了」时才推（在线台数 / 端口 / 运行状态），加节流 3 秒；
  /// - 内容优先给最有价值的信息：在线台数 + 本机端口，一眼知道现在还有没有在组网。
  String _lastNotifText = '';
  DateTime _lastNotifAt = DateTime.fromMillisecondsSinceEpoch(0);

  Future<void> _syncNotification() async {
    final text = _http.running
        ? (onlinePeers.isEmpty
            ? '待机中 · 端口 $_actualPortLabel · 暂无设备'
            : '${onlinePeers.length} 台在线 · 端口 $_actualPortLabel')
        : '服务未运行 · 点开重新启动';
    if (text == _lastNotifText) return;
    final now = DateTime.now();
    if (now.difference(_lastNotifAt) < const Duration(seconds: 3)) return;
    _lastNotifText = text;
    _lastNotifAt = now;
    unawaited(_native.updateNotification(text));
  }

  String get _actualPortLabel =>
      '${_http.port == 0 ? identity.httpPort : _http.port}';

  // ---------------------------------------------------------- 网络变化监听

  /// 启动原生网络监听 + 轮询消费。
  ///
  /// 为什么必须轮询：原生 NetworkCallback 在系统线程触发，MethodChannel
  /// 只有 Dart→原生 方向。用「原生缓存最近一条事件 + Dart 每 1.2 秒取一次」
  /// 最省事也最可靠——即使连续快速切换（WiFi 关→开→换网段）也不会丢。
  Future<void> _bootNetworkWatch() async {
    if (!_native.isAndroid) return;
    try {
      final ok = await _native.networkWatchStart();
      if (!ok) {
        logs.warn('网络监听启动失败，降级为 15 秒轮询');
        return;
      }
      final snap = await _native.networkSnapshot();
      _netKind = (snap['kind'] ?? 'none').toString();
      _netConnected = snap['connected'] == true;
      _lastNetSignature = (snap['signature'] ?? '').toString();
      logs.info('网络监听已启动（当前 ${_netLabel(_netKind)}）');
      _netPollTimer?.cancel();
      _netPollTimer = Timer.periodic(
        const Duration(milliseconds: 1200),
        (_) => unawaited(_pollNetworkEvent()),
      );
    } catch (e) {
      logs.warn('网络监听异常：$e');
    }
  }

  /// 取一条网络事件并处理（无事件直接返回）。
  Future<void> _pollNetworkEvent() async {
    Map<String, dynamic>? ev;
    try {
      ev = await _native.networkPoll();
    } catch (_) {
      return;
    }
    if (ev == null) return;
    final reason = (ev['reason'] ?? '').toString();
    final kind = (ev['kind'] ?? 'none').toString();
    final sig = (ev['signature'] ?? '').toString();
    final connected = ev['connected'] == true;

    // 同步网络状态（供 arbiter 判断传输类型，避免滞后 15 秒）
    final kindChanged = kind != _netKind;
    _netKind = kind;
    _netConnected = connected;

    // 去重：地址签名 + 连通性都没变就不重建（系统会重复回调同一网络）
    if (sig == _lastNetSignature && !kindChanged) return;
    _lastNetSignature = sig;

    logs.info('网络变化：${_netLabel(kind)}（${_reasonLabel(reason)}）');
    await _onNetworkChanged(reason: reason, connected: connected, kind: kind);
  }

  /// 网络真的变了：重建 socket + 清僵尸 peer + 立刻重播。
  ///
  /// 这是整个 v1.3.0 最关键的修复。原实现里 UDP 与 HTTP socket 只在 init
  /// 时绑一次，WiFi 关闭后底层网络被系统销毁，socket 表面不报错但发包
  /// 静默丢进虚空；重连 WiFi 后 IP 变了，旧 socket 绑在已消失的接口上，
  /// 于是「怎么都不通，必须杀进程重开」。
  Future<void> _onNetworkChanged({
    required String reason,
    required bool connected,
    required String kind,
  }) async {
    if (_rebuilding) return;
    _rebuilding = true;
    try {
      // 1) 刷新本机 IP（网络变了，地址几乎必然变）
      await _refreshIps();

      // 2) 断网：标记全部 peer 离线，但不删除历史（用户还能看到设备记录）
      if (!connected || kind == 'none' || _ips.isEmpty) {
        var changed = false;
        for (var i = 0; i < _peers.length; i++) {
          if (_peers[i].online) {
            _peers[i] = _peers[i].copyWith(online: false, failCount: 0);
            changed = true;
          }
        }
        _statusText = '网络已断开，等待重新连接…';
        if (changed) _notify();
        logs.warn('当前无网络，组网暂停（恢复后自动重连）');
        return;
      }

      // 3) 有网：清僵尸 peer（保留记录，标离线让探活重新确认）
      for (var i = 0; i < _peers.length; i++) {
        final p = _peers[i];
        // 手动添加的设备靠真实 IP 探活，网络一变它的 IP 可能失效，先标离线
        _peers[i] = p.copyWith(online: false, failCount: 0);
      }

      // 4) 重建 UDP 发现 socket（关键！旧 socket 已绑在消失的网卡上）
      final discOk = await _discovery.start(identity.discoveryPort);
      if (!discOk) {
        logs.warn('发现端口 ${identity.discoveryPort} 重建失败，稍后重试');
      }

      // 5) 重建 HTTP 服务 socket（旧 socket 同样绑在消失的网卡上）
      var httpOk = await _http.start(identity.httpPort);
      if (!httpOk) {
        // 端口可能被旧连接占着，退避重试几次（每次间隔递增）
        for (var attempt = 1; attempt <= 3 && !httpOk; attempt++) {
          await Future<void>.delayed(Duration(milliseconds: 300 * attempt));
          httpOk = await _http.start(identity.httpPort);
        }
        if (!httpOk) {
          // 还不行就换端口（对端会通过新的 /api/info 拿到实际端口）
          for (var p = identity.httpPort + 1; p <= identity.httpPort + 20; p++) {
            if (await _http.start(p)) {
              identity.httpPort = p;
              await store.saveIdentity();
              httpOk = true;
              logs.warn('HTTP 端口自动切到 $p');
              break;
            }
          }
        }
      }

      // 6) 立刻重播（burst 5 轮，让对端最快速度看到新地址）
      unawaited(_discovery.beaconNow(burst: 5));

      // 7) 立刻探活一次已知设备（不等 6 秒定时器）
      unawaited(_probeAllPeers());

      _statusText = httpOk
          ? '网络已恢复 · 端口 ${_http.port}'
          : '网络已恢复但 HTTP 重启失败';
      _lastError = httpOk ? null : _statusText;
      logs.ok('组网已在新网络重建（${_netLabel(kind)}）');
      _notify();
    } catch (e) {
      logs.warn('网络重建异常：$e');
      _lastError = '网络重建异常：$e';
      _notify();
    } finally {
      _rebuilding = false;
    }
  }

  static String _netLabel(String kind) {
    switch (kind) {
      case 'wifi':
        return 'WiFi';
      case 'cell':
        return '移动数据';
      case 'eth':
        return '有线网络';
      case 'other':
        return '其他网络';
      default:
        return '无网络';
    }
  }

  static String _reasonLabel(String reason) {
    switch (reason) {
      case 'available':
        return '网络可用';
      case 'lost':
        return '网络断开';
      case 'capabilities':
        return '网络类型切换';
      case 'link':
        return '地址变更';
      default:
        return reason;
    }
  }

  /// 手动强制重建（设置页「一键修复组网」按钮用）。
  Future<void> repairNetwork() async {
    logs.info('手动触发组网修复…');
    _lastNetSignature = '';
    await _onNetworkChanged(reason: 'manual', connected: true, kind: _netKind);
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
        failCount: 0,
        model: peer.model.isNotEmpty ? peer.model : old.model,
        meshIp: peer.meshIp.isNotEmpty ? peer.meshIp : old.meshIp,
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
      // 手动设备不因广播超时掉线，它的在线与否由探活循环决定；
      // 但纯蓝牙占位设备（无 IP）只能靠蓝牙轮询续命，超时同样要判离线。
      if (p.isManual && p.bleAddress.isEmpty) continue;
      final stale = now.difference(p.lastSeen) > peerTimeout;
      if (p.online && stale) {
        _peers[i] = p.copyWith(online: false);
        changed = true;
      }
    }
    if (changed) _notify();
    // 每 4 秒的巡检顺带同步通知栏文案（内部已节流 3 秒 + 内容去重）。
    unawaited(_syncNotification());
    // v1.14.0：同一拍巡检消费「用户在通知栏点了退出组网」（读即清，幂等）。
    unawaited(_pollUserStopRequest());
  }

  /// 消费通知栏「退出组网」请求（v1.14.0）。
  ///
  /// 为什么需要它：通知 action 只能停原生前台服务，HTTP/UDP/心跳跑在 Dart
  /// isolate 里，UI 引擎存活时不会随服务销毁。原生侧置一次性标志，这里轮询取走
  /// 并真正停掉组网引擎，避免「通知没了但端口还在监听」的错位状态。
  Future<void> _pollUserStopRequest() async {
    if (!_inited || _stoppingByUser) return;
    bool req;
    try {
      req = await _native.consumeStopRequest();
    } catch (_) {
      return;
    }
    if (!req) return;
    _stoppingByUser = true;
    try {
      await stopMesh(byUser: true);
    } finally {
      _stoppingByUser = false;
    }
  }

  // ------------------------------------------------------- 共享网络策略（v1.6.0）

  /// 某台设备的共享网络策略。
  PeerSharePolicy sharePolicyOf(String peerId) => store.policyOf(peerId);

  /// 全部已配置的策略（UI 列表用）。
  List<PeerSharePolicy> get sharePolicies =>
      store.sharePolicies.values.toList(growable: false);

  /// 允许对端共享网络给我（我走它的出口）。
  Future<void> setAllowShareToMe(String peerId, String peerName, bool v) async {
    final p = store.policyOf(peerId)
      ..peerName = peerName
      ..allowShareToMe = v;
    await store.setPolicy(p);
    final idx = _peers.indexWhere((e) => e.id == peerId);
    if (idx >= 0) _peers[idx].sharedNet = v;
    logs.info(v ? '已允许 ${peerName.isEmpty ? peerId : peerName} 共享网络给本机' : '已关闭对方共享网络');
    _statusText = v ? '已允许借用对方网络' : '已关闭借用对方网络';
    _notify();
  }

  /// 允许我把网络共享给对端（它走我的出口）。
  ///
  /// 这里会**立刻同步代理引擎启停**：开启后本机才开始监听代理端口，
  /// 关闭且无其他授权设备时立即停掉——不留裸奔的代理端口。
  Future<void> setAllowMeShareTo(String peerId, String peerName, bool v) async {
    final p = store.policyOf(peerId)
      ..peerName = peerName
      ..allowMeShareTo = v;
    await store.setPolicy(p);
    logs.info(v ? '已允许 ${peerName.isEmpty ? peerId : peerName} 使用本机网络' : '已禁止对方使用本机网络');
    _statusText = v ? '已允许共享本机网络' : '已关闭共享本机网络';
    await _syncShareProxy();
    _notify();
  }

  /// 本机是否正在对外共享网络（任一设备被授权即算开启）。
  ///
  /// 供通知栏与首页状态显示：用户一眼能看出「我现在是不是在给别人当热点」。
  bool get netSharingActive =>
      store.sharePolicies.values.any((p) => p.allowMeShareTo);

  /// 被授权使用本机网络的设备数。
  int get netSharingCount =>
      store.sharePolicies.values.where((p) => p.allowMeShareTo).length;

  /// v1.10.0：把「是否正在共享网络」同步到原生侧持锁开关。
  ///
  /// 屏幕熄灭后 CPU 进 Doze，Dart Timer 全停，心跳/发现停摆，
  /// 对端 12s 判本机离线 = 用户口中的「黑屏掉线」。
  /// 加锁后 CPU 在共享期间保持唤醒，链路不断。
  /// 只在一台设备都没授权时释放，绝不无脑常持（省电）。
  ///
  /// 幂等：仅状态变化才打通道，避免每 4s 巡检都发一次跨平台调用。
  bool _shareLockState = false;

  Future<void> _syncShareWakeLock() async {
    final want = netSharingActive;
    if (want == _shareLockState) return;
    _shareLockState = want;
    try {
      await _native.setShareLock(want);
      logs.info(want ? '已开启共享期唤醒锁（黑屏也保持链路）' : '已释放共享期唤醒锁');
    } catch (_) {
      logs.warn('唤醒锁同步失败（不影响共享本身）');
    }
    _notify();
  }

  // ------------------------------------------- P2P 热点共享（v1.10.0 新增）

  /// 本机是否已拉起 P2P 共享热点（主设备视角）。
  bool _p2pShareOn = false;
  bool get p2pShareOn => _p2pShareOn;

  /// P2P 组信息快照（SSID / 密码 / 是否组主 / 已连客户端数）。
  Map<String, dynamic> _p2pGroup = <String, dynamic>{};
  Map<String, dynamic> get p2pGroup => Map.unmodifiable(_p2pGroup);

  /// 本机在 P2P 接口上的 IP（对端靠拼代理地址）。
  String _p2pIp = '';
  String get p2pIp => _p2pIp;

  /// 一键开启 P2P 共享热点（主设备侧）。
  ///
  /// 做的事（顺序固定）：
  /// 1. 拉起 P2P 组（相当于 App 自己的独立热点，非系统手机热点）；
  /// 2. 开放共享给“所有已授权设备”（把已有策略里的 allowMeShareTo 保持不动，
  ///    但若一台都未授权则只起组不起代理，避免白开端口）；
  /// 3. 回读组信息 + P2P IP；
  /// 4. 强制持锁（黑屏也不掉线）。
  Future<bool> startP2pShare() async {
    if (_p2pShareOn) return true;
    _statusText = '正在开启共享热点…';
    _notify();
    final r = await _native.p2pCreateGroup();
    final ok = r['ok'] == true;
    if (!ok) {
      final reason = '${r['reason'] ?? 'unknown'}';
      _lastError = '共享热点开启失败：$reason';
      _statusText = _lastError!;
      logs.error('P2P 建组失败：$reason');
      _notify();
      return false;
    }
    _p2pGroup = r;
    _p2pIp = await _native.p2pLocalIp();
    _p2pShareOn = true;
    final ssid = '${r['networkName'] ?? ''}';
    logs.ok('共享热点已开启${ssid.isEmpty ? '' : '：$ssid'}');
    _statusText = '共享热点已开启，等对端接入';
    // 起组后立刻持锁，避免用户马上锁屏导致组断开。
    _shareLockState = true;
    try {
      await _native.setShareLock(true);
    } catch (_) {}
    // 若有已授权设备，同时把代理拉起来。
    unawaited(_syncShareProxy());
    _notify();
    return true;
  }

  /// 关闭 P2P 共享热点（连带释放持锁与代理）。
  Future<void> stopP2pShare() async {
    if (!_p2pShareOn) return;
    _statusText = '正在关闭共享热点…';
    _notify();
    try {
      await _native.p2pRemoveGroup();
    } catch (_) {}
    _p2pShareOn = false;
    _p2pGroup = <String, dynamic>{};
    _p2pIp = '';
    logs.info('共享热点已关闭');
    _statusText = '共享热点已关闭';
    // 释放共享期锁（如果没其他共享在跑）。
    if (!netSharingActive) {
      _shareLockState = false;
      try {
        await _native.setShareLock(false);
      } catch (_) {}
    }
    _notify();
  }

  /// 刷新 P2P 组信息（UI 定时/手动调用，未开会静默忽略）。
  Future<void> refreshP2pGroup() async {
    if (!_p2pShareOn) return;
    try {
      final g = await _native.p2pGroupInfo();
      if (g['ok'] == true) {
        _p2pGroup = g;
        _p2pIp = await _native.p2pLocalIp();
        _notify();
      }
    } catch (_) {}
  }

  /// 对端通过 POST /api/share 请求借用本机网络。
  ///
  /// 只记录 + 提示，不自动授权。授权动作必须由本机用户在设备页点开关，
  /// 这样「谁能用我的网」始终由手机持有者掌握，不会被远端悄悄打开。
  void _onShareRequest(String peerId, String peerName, bool want) {
    final name = peerName.isEmpty ? peerId : peerName;
    logs.info('📶 $name 请求${want ? '借用' : '停止借用'}本机网络（需在设备页确认）');
    _shareRequests[peerId] = want;
    _statusText = '$name 请求共享网络，请到设备页确认';
    _notify();
  }

  /// 待确认的共享请求（peerId → want），设备页据此显示「同意/拒绝」。
  final Map<String, bool> _shareRequests = <String, bool>{};

  Map<String, bool> get shareRequests => Map.unmodifiable(_shareRequests);

  /// 处理待确认请求：同意则写入策略，拒绝则仅清除。
  Future<void> resolveShareRequest(String peerId, {required bool accept}) async {
    final want = _shareRequests.remove(peerId);
    if (want == null) return;
    if (accept) {
      final p = _peers.firstWhere(
        (e) => e.id == peerId,
        orElse: () => Peer(id: peerId, name: peerId, ip: '', port: 0),
      );
      // 对端想借我的网 → 写 allowMeShareTo。
      await setAllowMeShareTo(peerId, p.name, want);
    } else {
      logs.info('已拒绝 $peerId 的共享请求');
      _notify();
    }
  }

  // ------------------------------------------------------- 探活 / 主动查找

  /// 周期性探活所有已知设备（修复「连接了但在线列表不刷新」）。
  ///
  /// 对每个设备真实 GET /api/info：
  /// - 成功 → online=true、刷新 rtt、清空失败计数、更新时间；
  /// - 失败 → failCount+1，连续 2 次失败判离线（避免一次抖动就翻脸）。
  Future<void> _probeAllPeers() async {
    if (_peers.isEmpty) return;
    final snapshot = List<Peer>.of(_peers);
    var changed = false;
    for (final p in snapshot) {
      final idx = _peers.indexWhere((e) => e.key == p.key);
      if (idx < 0) continue;
      // 纯蓝牙发现、IP 还没拿到的设备不参与 HTTP 探活：
      // 它由蓝牙轮询持续续命，等 GATT 回读身份拿到 IP 才纳入探活。
      if (p.ip.isEmpty) continue;
      final sw = Stopwatch()..start();
      final info = await _discovery.probe(
        p.ip,
        p.port,
        mode: p.mode,
        timeout: const Duration(seconds: 2),
      );
      sw.stop();
      final cur = _peers[idx];
      if (info != null) {
        _peers[idx] = cur.copyWith(
          online: true,
          lastSeen: DateTime.now(),
          failCount: 0,
          rttMs: sw.elapsedMilliseconds,
          lastRttMs: sw.elapsedMilliseconds,
          name: info.name,
          model: info.model.isNotEmpty ? info.model : cur.model,
          meshIp: info.meshIp.isNotEmpty ? info.meshIp : cur.meshIp,
          platform: info.platform,
          fileCount: info.fileCount,
          advertisedIps: info.advertisedIps,
        );
        if (!cur.online) changed = true;
      } else {
        final fails = cur.failCount + 1;
        // 连续 2 次探活失败才判离线；第一次失败只记数，防止网络抖动误判。
        final offline = fails >= 2;
        _peers[idx] = cur.copyWith(
          failCount: fails,
          online: offline ? false : cur.online,
        );
        if (cur.online && offline) changed = true;
      }
    }
    if (changed) _notify();
  }

  // ------------------------------------------------------------ 蓝牙通道

  /// 蓝牙是否已拉起（UI 诊断用）。
  bool get bleUp => _bleUp;

  /// 是否启用蓝牙互补发现通道（持久化开关）。
  bool get bleEnabled => identity.bleEnabled;

  /// 蓝牙通道状态说明（不支持 / 缺权限 / 已开启）。
  String get bleNote => _bleNote;

  /// 拉起蓝牙发现通道：先要权限，再广播本机身份 + 开始扫描。
  ///
  /// 拉不起来只降级（`_bleNote` 写明原因），绝不影响局域网主链路。
  Future<void> _bootBle() async {
    if (_bleUp) return;
    try {
      final granted = await _native.bleEnsurePermission();
      if (!granted) {
        _bleNote = '未授权蓝牙（可在系统设置里授予「附近的设备」）';
        _notify();
        return;
      }
      final st = await _native.bleState();
      if (st['supported'] != true) {
        _bleNote = '本机不支持低功耗蓝牙';
        _notify();
        return;
      }
      final adv = 'qtlink|${identity.id.substring(0, identity.id.length.clamp(0, 8))}'
          '|${identity.meshIp}|${identity.httpPort}';
      // 完整身份给 GATT 控制特征，对端连上能拿到名字/IP/机型。
      final full = jsonEncode({
        'id': identity.id,
        'name': identity.displayName,
        'port': identity.httpPort,
        'ips': ips.map((e) => e.address).toList(growable: false),
        'platform': Platform.operatingSystem,
        'model': identity.model,
        'meshIp': identity.meshIp,
      });
      final res = await _native.bleStart(adv, fullPayload: full);
      _bleUp = true;
      final canAdv = res['advertising'] == true;
      final canScan = res['scanning'] == true;
      _bleNote = canAdv && canScan
          ? '蓝牙通道已开启（可被发现 + 可发现他人）'
          : canScan
              ? '蓝牙只扫描（本机不支持外设广播）'
              : canAdv
                  ? '蓝牙只广播（扫描被系统限制）'
                  : '蓝牙启动失败，已回退局域网';
      // 蓝牙复用低功耗模式，3 秒轮询一次收到的身份，几乎不耗电。
      _blePollTimer?.cancel();
      _blePollTimer = Timer.periodic(const Duration(seconds: 3), (_) {
        unawaited(_drainBle());
      });
    } catch (e) {
      _bleNote = '蓝牙初始化异常：$e';
    }
    _notify();
  }

  /// 取走蓝牙收到的设备发现与身份消息，合入 peer 列表。
  ///
  /// 蓝牙只能告诉我们「附近有这个 id」，IP 未知 —— 拿到 id 后立刻用
  /// 局域网 HTTP 去探一次（多网卡时逐个候选 IP 试），探到就补全成正常设备。
  Future<void> _drainBle() async {
    if (!_bleUp) return;
    Map<String, dynamic> raw;
    try {
      raw = await _native.bleDrain();
    } catch (_) {
      return;
    }
    final peers = (raw['peers'] as List<dynamic>? ?? const <dynamic>[]);
    var changed = false;
    for (final item in peers) {
      if (item is! Map) continue;
      final addr = (item['address'] ?? '').toString();
      final meshIp = (item['meshIp'] ?? '').toString();
      final port = int.tryParse('${item['port']}') ?? identity.httpPort;
      final idShort = (item['idShort'] ?? '').toString();
      final rssi = int.tryParse('${item['rssi']}') ?? 0;
      // 已知 meshIp 的设备可反查已有 peer；否则靠 GATT 回读的完整身份补 id。
      Peer? known;
      for (final p in _peers) {
        if ((meshIp.isNotEmpty && p.meshIp == meshIp) ||
            (idShort.isNotEmpty && p.id.startsWith(idShort))) {
          known = p;
          break;
        }
      }
      if (known != null) {
        final idx = _peers.indexOf(known);
        _peers[idx] = known.copyWith(
          bleAddress: addr,
          rssi: rssi,
          lastSeen: DateTime.now(),
          mode: known.mode == LinkMode.lan ? LinkMode.ble : known.mode,
        );
        changed = true;
      } else if (meshIp.isNotEmpty) {
        // 蓝牙先见到、IP 还未知：先占位登记，探活循环会尝试补全真实 IP。
        _peers.add(Peer(
          id: idShort.isNotEmpty ? 'ble-$idShort' : 'ble-$addr',
          name: '蓝牙设备-${idShort.isEmpty ? addr : idShort}',
          ip: '',
          port: port,
          platform: '',
          mode: LinkMode.ble,
          meshIp: meshIp,
          bleAddress: addr,
          rssi: rssi,
          isManual: true,
        ));
        changed = true;
      }
    }
    // GATT 回读的完整身份（JSON）——能直接补全 ip/name/model。
    final msgs = (raw['messages'] as List<dynamic>? ?? const <dynamic>[]);
    for (final m in msgs) {
      final text = m.toString().trim();
      if (text.isEmpty) continue;
      try {
        final decoded = jsonDecode(text);
        if (decoded is! Map) continue;
        final id = (decoded['id'] ?? '').toString();
        if (id.isEmpty || id == identity.id) continue;
        final remoteIps = (decoded['ips'] as List<dynamic>? ?? const <dynamic>[])
            .map((e) => e.toString())
            .where((e) => e.isNotEmpty)
            .toList(growable: false);
        final port = int.tryParse('${decoded['port']}') ?? identity.httpPort;
        // 有 IP 就用 IP 探一次，拿最全的信息（顺便验证真能通）。
        Peer? probed;
        for (final h in remoteIps) {
          probed = await _discovery.probe(h, port,
              mode: LinkMode.ble, timeout: const Duration(seconds: 2));
          if (probed != null) break;
        }
        final peer = probed ??
            Peer(
              id: id,
              name: (decoded['name'] ?? '蓝牙设备').toString(),
              ip: remoteIps.isNotEmpty ? remoteIps.first : '',
              port: port,
              platform: (decoded['platform'] ?? '').toString(),
              mode: LinkMode.ble,
              advertisedIps: remoteIps,
              model: (decoded['model'] ?? '').toString(),
              meshIp: (decoded['meshIp'] ?? '').toString(),
            );
        _onPeerBeacon(peer, fromBeacon: true);
        changed = true;
      } catch (_) {}
    }
    if (changed) _notify();
  }

  /// 开关：是否启用蓝牙互补发现通道。
  Future<void> setBleEnabled(bool enable) async {
    identity.bleEnabled = enable;
    await store.saveIdentity();
    if (enable) {
      await _bootBle();
    } else {
      _blePollTimer?.cancel();
      _blePollTimer = null;
      if (_bleUp) {
        try {
          await _native.bleStop();
        } catch (_) {}
      }
      _bleUp = false;
      _bleNote = '蓝牙通道已关闭';
    }
    _notify();
  }

  /// 主动查找附近设备（用户点「查找设备」或自动发现触发）。
  ///
  /// 三段式：① 广播 burst 唤醒对端；② 子网单播 + HTTP 扫网；
  /// ③ 探活已连接设备刷新在线状态。返回本次新发现数量。
  Future<int> scanNearby({bool deep = true}) async {
    if (_scanning) return 0;
    _scanning = true;
    _statusText = deep ? '正在查找附近设备…' : '正在刷新在线设备…';
    _notify();
    final before = _peers.length;
    try {
      await _discovery.beaconNow(burst: 3);
      await _discovery.scanSubnet(onFound: (peer) {
        _onPeerBeacon(peer, fromBeacon: true);
      }, deep: deep);
      // 蓝牙通道：先在附近"看一眼"，能发现 UDP 被隔离的对端。
      if (identity.bleEnabled) {
        if (!_bleUp) await _bootBle();
        await _drainBle();
      }
      await _probeAllPeers();
      // 自动连接：开关打开时，对新发现的非手动设备立即建连
      if (identity.autoConnect) {
        await _autoConnectPeers();
      }
      final added = _peers.length - before;
      _statusText = added > 0
          ? '发现 $added 台新设备 · 共 ${_peers.length} 台'
          : '扫描完成 · 在线 ${onlinePeers.length}/${_peers.length} 台';
      return added;
    } finally {
      _scanning = false;
      _notify();
    }
  }

  /// 自动连接：把所有在线但尚未"已连接"的设备标记为主设备角色。
  ///
  /// 这里不主动创建 TCP 连接（组网是能力型，不需要常连接），
  /// 只做身份确认 + 虚拟 IP 互通，把 peer 标记为「已互联」。
  Future<void> _autoConnectPeers() async {
    var any = false;
    for (var i = 0; i < _peers.length; i++) {
      final p = _peers[i];
      if (!p.online || p.isManual) continue;
      if (p.meshIp.isEmpty) {
        _peers[i] = p.copyWith(meshIp: _meshIpFor(p.id));
        any = true;
      }
    }
    if (any) _notify();
  }

  /// 按身份哈希生成稳定的组网虚拟 IP（10.66.0.x）。
  ///
  /// 主设备固定 10.66.0.1（本机若是被连方则按哈希），其余 2~254。
  String _meshIpFor(String id) {
    // 主设备（本机）固定 10.66.0.1；其余设备按身份哈希落在 2~254。
    if (id == identity.id) return '10.66.0.1';
    // FNV-1a 32 位哈希，稳定且分散；映射到 2..254 避免与主机 .1 撞号。
    var h = 0x811C9DC5;
    for (final c in id.codeUnits) {
      h ^= c;
      h = (h * 0x01000193) & 0xFFFFFFFF;
    }
    final n = 2 + (h % 253);
    return '10.66.0.$n';
  }

  /// 开关：是否允许本机主动发现/连接附近设备。
  Future<void> setAutoConnect(bool enable) async {
    identity.autoConnect = enable;
    await store.saveIdentity();
    _statusText = enable ? '已开启自动连接（本机会主动查找并连接设备）' : '已关闭自动连接（本机只被动应答）';
    _notify();
    if (enable) {
      unawaited(scanNearby(deep: false));
    }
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

  /// 把共享文件推送到对端（断点续传 + 限速 + 退避重试）。
  Future<bool> pushFile(Peer peer, SharedFile file) async {
    final task = TransferTask(
      id: 'out-${DateTime.now().microsecondsSinceEpoch}',
      fileName: file.name,
      direction: 'up',
      peerLabel: peer.name,
      total: file.size,
    );
    _pushTask(task);
    _notify();

    var lastNotify = 0;
    try {
      final local = store.fileInShared(file.name);
      if (!await local.exists()) throw StateError('本地文件不存在');

      final res = await TransferEngine.instance.sendFile(
        local: local,
        name: file.name,
        host: peer.ip,
        port: peer.port,
        bucket: _bucket,
        cancelled: () => _cancelled.contains(task.id),
        onProgress: (done, total) {
          task.done = done;
          task.total = total;
          // 每 200ms 才刷一次 UI：每个 chunk 都 notify 会让主线程卡顿。
          final now = DateTime.now().millisecondsSinceEpoch;
          if (now - lastNotify < 200) return;
          lastNotify = now;
          _notify();
        },
      );

      task.done = res.bytes;
      if (res.ok) {
        task
          ..state = TransferState.done
          ..message = res.message;
        _statusText = '已发送 ${file.name} → ${peer.name}';
        _notify();
        unawaited(_persistTransfers());
        return true;
      }
      task
        ..state = TransferState.failed
        ..message = res.message;
      _notify();
      unawaited(_persistTransfers());
      return false;
    } catch (e) {
      task
        ..state = TransferState.failed
        ..message = '$e';
      _notify();
      unawaited(_persistTransfers());
      return false;
    } finally {
      _cancelled.remove(task.id);
    }
  }

  /// 从对端拉取文件并保存到系统下载目录（Range 续传 + 限速）。
  Future<bool> pullFile(Peer peer, SharedFile file) async {
    final task = TransferTask(
      id: 'in-${DateTime.now().microsecondsSinceEpoch}',
      fileName: file.name,
      direction: 'down',
      peerLabel: peer.name,
      total: file.size,
    );
    _pushTask(task);
    _notify();

    File? part;
    var lastNotify = 0;
    try {
      final dir = await Directory('${store.sharedDir.path}/../tmp')
          .create(recursive: true);
      // 确定性文件名：断点续传必须能找到上次的 .dlpart。
      part = File('${dir.path}/${LocalStore.sanitizeName(file.name)}.dlpart');

      final res = await TransferEngine.instance.recvFile(
        partFile: part,
        name: file.name,
        host: peer.ip,
        port: peer.port,
        bucket: _bucket,
        cancelled: () => _cancelled.contains(task.id),
        onProgress: (done, total) {
          task.done = done;
          if (total > 0) task.total = total;
          final now = DateTime.now().millisecondsSinceEpoch;
          if (now - lastNotify < 200) return;
          lastNotify = now;
          _notify();
        },
      );

      if (!res.ok) {
        task
          ..done = res.bytes
          ..state = TransferState.failed
          ..message = res.message;
        _notify();
        unawaited(_persistTransfers());
        // 关键：失败/取消时保留 .dlpart —— 下次点重试可从这里接着下。
        return false;
      }

      // 一份进共享目录（App 内可见），一份进系统下载目录（方便其他 App 用）。
      await store.importFile(part.path, file.name);
      final saved = await _native.saveToDownloads(part.path, file.name);

      task
        ..done = res.bytes
        ..state = TransferState.done
        ..message = saved != null ? '已保存到 $saved' : '已保存到共享目录';
      _statusText = '已接收 ${file.name}（${file.sizeLabel}）';
      await _refreshFiles();
      _notify();
      unawaited(_persistTransfers());
      // 只有成功才清理临时分片。
      try {
        if (await part.exists()) await part.delete();
      } catch (_) {}
      return true;
    } catch (e) {
      task
        ..state = TransferState.failed
        ..message = '$e';
      _notify();
      unawaited(_persistTransfers());
      return false;
    } finally {
      _cancelled.remove(task.id);
    }
  }

  void clearTransfers() {
    _transfers.clear();
    unawaited(_persistTransfers(force: true));
    _notify();
  }

  // ------------------------------------------------------- 传输限速与任务控制

  /// 当前限速（字节/秒），0=不限速。
  int get throttleBps => store.throttleBps;

  /// 设置限速；立即生效（进行中的传输下一 chunk 就按新速率走）。
  Future<void> setThrottleBps(int bps) async {
    final v = bps < 0 ? 0 : bps;
    store.throttleBps = v;
    _bucket = v > 0 ? TokenBucket(bytesPerSecond: v) : null;
    _statusText = v > 0 ? '已限速 ${ThrottlePreset.labelFor(v)}' : '已取消限速';
    await store.saveAdvanced();
    _notify();
  }

  /// 打开共享目录（Android 端，供 Web 控制台 `/api/open-shared` 调用）。
  ///
  /// 为什么不是直接「打开文件夹」：共享目录落在 App 私有目录
  /// （`filesDir/qtlink/shared`），第三方文件管理器没有权限浏览。
  /// 所以这里改为「拉起系统文件管理器到根目录 + 把路径复制到剪贴板」，
  /// 用户能立刻拿到路径去粘贴，也不会看到「无法访问」的报错。
  Future<bool> _openSharedDir() async {
    if (!Platform.isAndroid) return false;
    final ok = await _native.openShareDir(store.sharedDir.path);
    _statusText = ok ? '已打开共享目录' : '共享目录路径已复制到剪贴板';
    _notify();
    return ok;
  }

  /// 打开本机 Web 控制台（v1.8.0）。
  ///
  /// 用 127.0.0.1 而不是局域网 IP：手机自己访问自己，不受 WiFi/热点切换影响，
  /// 也避免把控制台误暴露给同网段的其他设备（页面无鉴权，靠本机回环隔离）。
  Future<bool> openWebConsole() async {
    if (_http.port == 0) {
      _statusText = 'HTTP 服务未运行，无法打开控制台';
      _notify();
      return false;
    }
    final url = 'http://127.0.0.1:${_http.port}/console';
    final ok = await _native.openUrl(url);
    _statusText = ok ? '已用浏览器打开控制台' : '打开浏览器失败';
    _notify();
    return ok;
  }

  /// 本机 Web 控制台地址（未运行时返回空串，供 UI 展示/复制）。
  String get webConsoleUrl =>
      _http.port == 0 ? '' : 'http://127.0.0.1:${_http.port}/console';

  /// 打开共享目录（UI 与 Web 控制台共用同一实现）。
  Future<bool> openSharedDirPath() => _openSharedDir();

  /// 取消进行中的任务（下个 chunk 边界生效，已写入的字节不丢）。
  void cancelTransfer(String id) {
    _cancelled.add(id);
    final i = _transfers.indexWhere((t) => t.id == id);
    if (i >= 0) {
      _transfers[i].message = '正在取消…';
      _notify();
    }
  }

  /// 重试失败任务：从已落盘偏移续传（不是从 0 重来）。
  ///
  /// 备注：只支持「本机→对端」的重试。下载重试需要知道对端设备，
  /// 而持久化里只有名字，找不到 peer 时提示用户重新从设备页发起。
  Future<bool> retryTransfer(String id) async {
    final task = _transfers.cast<TransferTask?>().firstWhere(
          (t) => t?.id == id,
          orElse: () => null,
        );
    if (task == null) return false;
    if (task.direction != 'up') {
      task.message = '请在设备页重新发起下载';
      _notify();
      return false;
    }
    final peer = _peers.cast<Peer?>().firstWhere(
          (p) => p?.name == task.peerLabel && p!.online,
          orElse: () => null,
        );
    final file = _files.cast<SharedFile?>().firstWhere(
          (f) => f?.name == task.fileName,
          orElse: () => null,
        );
    if (peer == null || file == null) {
      task.message = peer == null ? '对端不在线' : '本地文件已不存在';
      _notify();
      return false;
    }
    // 移除旧记录，重新走完整流程（引擎会自己查偏移续传）。
    _transfers.remove(task);
    _notify();
    return pushFile(peer, file);
  }

  /// 任务入队（统一维护 50 条上限并触发落盘）。
  void _pushTask(TransferTask task) {
    _transfers.insert(0, task);
    if (_transfers.length > 50) _transfers.removeRange(50, _transfers.length);
    unawaited(_persistTransfers(force: true));
  }

  /// 任务表落盘（节流：非强制时最多 2 秒一次）。
  ///
  /// 为什么不每次都写：一个 1GB 文件有上万个 chunk，
  /// 每 chunk 写一次 json 会把闪存写穿，也拖慢传输本身。
  Future<void> _persistTransfers({bool force = false}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force && now - _lastPersistAt < 2000) return;
    _lastPersistAt = now;
    store.transfers
      ..clear()
      ..addAll(_transfers);
    await store.saveAdvanced();
  }

  void clearError() {
    _lastError = null;
    _notify();
  }

  /// 停止组网（v1.14.0：通知栏「退出组网」按钮的落地点）。
  ///
  /// 为什么不能只停前台服务：HTTP/UDP 监听、心跳、中继、端口转发都跑在 Dart
  /// isolate 里，UI 引擎存活时（用户开着界面点通知）isolate 不会销毁。
  /// 这里把 Dart 侧引擎一并收口，并把状态标成「已退出」而不是「故障」，
  /// 避免 UI 反复提示「服务已失效，正在自动恢复」把用户拉回在线。
  ///
  /// [byUser] 为 true 时代表用户主动退出：不自动重启、非 Android 也走同一路径。
  Future<void> stopMesh({bool byUser = true}) async {
    _stoppingByUser = true;
    try {
      if (byUser) {
        _userStopped = true;
        _statusText = '已退出组网（点上方开关可重新开启）';
      }
      // 1) 定时器全停：否则 4s/6s/15s 巡检会继续探活、继续推送通知。
      _sweepTimer?.cancel();
      _sweepTimer = null;
      _ipRefreshTimer?.cancel();
      _ipRefreshTimer = null;
      _probeTimer?.cancel();
      _probeTimer = null;
      _autoScanTimer?.cancel();
      _autoScanTimer = null;
      _blePollTimer?.cancel();
      _blePollTimer = null;
      _netPollTimer?.cancel();
      _netPollTimer = null;
      _portsTimer?.cancel();
      _portsTimer = null;
      // 2) 组网引擎收口：先停对外服务，再停发现与附带能力。
      try {
        await _native.networkWatchStop();
      } catch (_) {}
      if (_bleUp) {
        _bleUp = false;
        try {
          await _native.bleStop();
        } catch (_) {}
      }
      arbiter.stop();
      try {
        await _forwarder.stopAll();
      } catch (_) {}
      try {
        await _relay.stop();
      } catch (_) {}
      try {
        await _discovery.stop();
      } catch (_) {}
      try {
        await _http.stop();
      } catch (_) {}
      // 3) 在线设备全部标离线，UI 不留在「在线」假象里。
      for (var i = 0; i < _peers.length; i++) {
        if (_peers[i].online) {
          _peers[i] = _peers[i].copyWith(online: false, failCount: 0);
        }
      }
      _notify();
    } finally {
      _stoppingByUser = false;
    }
  }

  /// 重新开启组网（用户退出后再次开启，复用 init 的全套恢复逻辑）。
  ///
  /// 为什么走「重置 + init」而不是逐项 start：退出时停了 6 个定时器、4 个引擎、
  /// 网络监听，逐项重启漏一个就是静默哑故障。清 _inited 重跑 init 最不容易出错。
  Future<void> startMesh() async {
    if (_stoppingByUser) return;
    _userStopped = false;
    _inited = false;
    await init();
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

/// 对端端口缓存项（v1.12.0）：端口列表 + 抓取时间，供 10s/30s 节流判定。
/// v1.13.0：加上 source（对端上报的来源），缓存命中时也要把来源带回去。
class _PeerPorts {
  _PeerPorts(this.ports, this.fetchedAt, [this.source = 'none']);
  final List<LocalPortInfo> ports;
  final DateTime fetchedAt;
  final String source;
}
