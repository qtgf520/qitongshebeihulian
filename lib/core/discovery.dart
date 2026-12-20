import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'local_store.dart';
import 'models.dart';
import 'native_bridge.dart';

/// 收到对端广播 / 手动探活成功后的回调。
typedef PeerSeen = void Function(Peer peer, {required bool fromBeacon});

/// 局域网发现服务：UDP 广播心跳 + 手动地址探活。
///
/// 报文是一个紧凑 JSON：
/// `{"t":"qtlink","rev":1,"id":..,"name":..,"port":..,"ips":[..],"platform":..}`
///
/// 广播目标同时包括 255.255.255.255 与每个网卡按掩码算出的子网广播地址，
/// 这样在多网卡（Wi-Fi + 热点 + P2P 虚拟网卡）场景下都能覆盖到。
class DiscoveryService {
  DiscoveryService({
    required this.identityOf,
    required this.ipListOf,
    required this.onPeer,
    this.portCountOf,
  });

  static const magic = 'qtlink';
  static const protocolRev = 1;

  final LocalIdentity Function() identityOf;
  final List<NetAddr> Function() ipListOf;
  final PeerSeen onPeer;

  /// 本机监听端口数量（v1.12.0）：广播里只带个数不带清单。
  ///
  /// 为什么只带个数：UDP 广播包要小而快，几十个端口的完整 JSON 会把包
  /// 撑到 4KB 级、在部分路由器上被分片丢包；对端需要完整清单时走
  /// `/api/ports` 一次拉全（详情页按需拉取）。
  final int Function()? portCountOf;

  RawDatagramSocket? _socket;
  Timer? _beaconTimer;
  int _port = 47777;

  bool get running => _socket != null;
  int get port => _port;

  Future<bool> start(int port) async {
    await stop();
    _port = port;
    try {
      final s = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        port,
        reuseAddress: true,
        reusePort: true,
      );
      s.broadcastEnabled = true;
      s.listen(_onEvent, onError: (Object _) {}, cancelOnError: false);
      _socket = s;
      _beaconTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
        unawaited(beaconNow());
      });
      unawaited(beaconNow());
      return true;
    } catch (_) {
      _socket = null;
      return false;
    }
  }

  Future<void> stop() async {
    _beaconTimer?.cancel();
    _beaconTimer = null;
    final s = _socket;
    _socket = null;
    try {
      s?.close();
    } catch (_) {}
  }

  /// 立即发一轮广播（改端口 / 改名字后调用，让对端马上看到新信息）。
  ///
  /// 单次广播在多播过滤/AP 隔离的路由器上很容易丢，因此一次发
  /// [burst] 轮（默认 3 轮，间隔 120ms），显著提高到达率。
  Future<void> beaconNow({int burst = 3}) async {
    final s = _socket;
    if (s == null) return;
    final id = identityOf();
    final payload = jsonEncode({
      't': magic,
      'rev': protocolRev,
      'id': id.id,
      'name': id.displayName,
      'port': id.httpPort,
      'ips': ipListOf().map((e) => e.address).toList(growable: false),
      'platform': Platform.operatingSystem,
      'model': id.model,
      'meshIp': id.meshIp,
      'portCount': portCountOf?.call() ?? 0,
    });
    final bytes = utf8.encode(payload);
    final targets = <String>{'255.255.255.255'};
    for (final a in ipListOf()) {
      final b = broadcastOf(a);
      if (b != null) {
        // 受限广播（255.255.255.255）与子网定向广播（192.168.1.255）
        // 两者在部分路由器上只有一种放行，全部发出才稳。
        targets.add(b);
      }
    }
    for (var round = 0; round < burst; round++) {
      for (final t in targets) {
        try {
          s.send(bytes, InternetAddress(t), _port);
        } catch (_) {}
      }
      if (round + 1 < burst) {
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
    }
  }

  /// 主动扫描本机所有网段（对每个网卡 /24 段逐个 IP 打 UDP 探测 + HTTP 探活）。
  ///
  /// 为什么需要它：很多路由器（尤其 vivo/小米自带热点、企业 AP）默认开启
  /// 客户端隔离或过滤多播，UDP 广播根本到不了对端，被动发现永远收不到。
  /// 主动单播扫描不走广播，能稳定命中——这是「点了查找却找不到设备」的主因。
  ///
  /// [onFound] 每发现一台回调一次；返回发现数量。
  Future<int> scanSubnet({
    void Function(Peer peer)? onFound,
    int maxHostsPerNet = 254,
    Duration perHostTimeout = const Duration(milliseconds: 600),
    bool deep = true,
  }) async {
    final nets = <_ScanNet>[];
    for (final a in ipListOf()) {
      final net = _ScanNet.from(a);
      if (net != null) nets.add(net);
    }
    if (nets.isEmpty) return 0;

    final id = identityOf();
    final found = <String, Peer>{};
    final probePort = _port;
    final s = _socket;

    // 探测报文：带 probe=true，对端收到会立刻回一轮广播，
    // 这样两步——本机单播唤醒 + 对端回广播——比逐 IP HTTP 快得多。
    final payload = utf8.encode(jsonEncode({
      't': magic,
      'rev': protocolRev,
      'id': id.id,
      'name': id.displayName,
      'port': id.httpPort,
      'ips': ipListOf().map((e) => e.address).toList(growable: false),
      'platform': Platform.operatingSystem,
      'model': id.model,
      'meshIp': id.meshIp,
      'portCount': portCountOf?.call() ?? 0,
      'probe': true,
    }));

    // ---- 阶段 1：全量单播 UDP 唤醒（轻、快，几乎不耗电）
    for (final net in nets) {
      final hosts = net.hostIps(maxHostsPerNet).where((h) => h != net.selfIp).toList();
      const batch = 64;
      for (var i = 0; i < hosts.length; i += batch) {
        final slice = hosts.sublist(i, (i + batch).clamp(0, hosts.length));
        for (final h in slice) {
          try {
            s?.send(payload, InternetAddress(h), probePort);
          } catch (_) {}
        }
        // 批间小睡，避免瞬时打满网卡（省电 + 降低丢包）
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }

    // 给对端回广播留出时间窗（回包会走 _handleDatagram 走 onPeer 回调）
    await Future<void>.delayed(const Duration(milliseconds: 400));

    // ---- 阶段 2：HTTP 兜底探活（UDP 被 AP 隔离阻断时才真正起作用）
    if (deep) {
      for (final net in nets) {
        final hosts = net.hostIps(maxHostsPerNet).where((h) => h != net.selfIp).toList();
        const batch = 24;
        for (var i = 0; i < hosts.length; i += batch) {
          final slice = hosts.sublist(i, (i + batch).clamp(0, hosts.length));
          final futs = slice.map((h) async {
            final peer = await probe(h, id.httpPort, timeout: perHostTimeout);
            if (peer != null && !found.containsKey(peer.id)) {
              found[peer.id] = peer;
              onFound?.call(peer);
            }
          }).toList();
          await Future.wait(futs);
        }
      }
    }
    return found.length;
  }

  void _onEvent(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final s = _socket;
    if (s == null) return;
    // 必须循环 drain：一次 read 事件后可能堆积多个数据报，
    // 只收一个会导致后续广播全部丢失（多设备/广播风暴下尤其明显）。
    while (true) {
      final dg = s.receive();
      if (dg == null) break;
      _handleDatagram(dg);
    }
  }

  void _handleDatagram(Datagram dg) {
    try {
      final raw = utf8.decode(dg.data, allowMalformed: true);
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      if (decoded['t'] != magic) return;
      final myId = identityOf().id;
      final id = (decoded['id'] ?? '').toString();
      if (id.isEmpty || id == myId) return;
      final advertisedPort = int.tryParse('${decoded['port']}') ?? 8089;
      final ips = (decoded['ips'] as List<dynamic>? ?? const <dynamic>[])
          .map((e) => e.toString())
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
      // 以报文来源地址为准（多网卡/多网段时最可靠），报文里的 IP 作为备选展示。
      final senderIp = dg.address.address;
      final peer = Peer(
        id: id,
        name: (decoded['name'] ?? '设备').toString(),
        ip: senderIp.isNotEmpty ? senderIp : (ips.isNotEmpty ? ips.first : ''),
        port: advertisedPort,
        platform: (decoded['platform'] ?? '').toString(),
        mode: LinkMode.lan,
        advertisedIps: ips.isEmpty ? <String>[senderIp] : ips,
        lastSeen: DateTime.now(),
        model: (decoded['model'] ?? '').toString(),
        meshIp: (decoded['meshIp'] ?? '').toString(),
      );
      if (peer.ip.isEmpty) return;
      onPeer(peer, fromBeacon: true);
      // 别人在找我（probe=true）→ 立刻回一轮广播，让它不必逐 IP 扫。
      if (decoded['probe'] == true) {
        unawaited(beaconNow(burst: 2));
      }
    } catch (_) {}
  }

  /// 手动探活：直接 GET 对端 `/api/info`，成功则视为组网成功。
  Future<Peer?> probe(
    String host,
    int port, {
    LinkMode mode = LinkMode.manual,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final cleanHost = host.trim().replaceAll(RegExp(r'^https?://'), '').split('/').first;
    if (cleanHost.isEmpty) return null;
    try {
      final info = await MiniHttp.getJson(
        'http://$cleanHost:$port/api/info',
        timeout: timeout,
      );
      final remote = RemoteDeviceInfo.fromJson(info);
      final myId = identityOf().id;
      if (remote.id.isNotEmpty && remote.id == myId) {
        throw StateError('不能添加本机自己');
      }
      return Peer(
        id: remote.id.isEmpty ? 'manual-$cleanHost' : remote.id,
        name: remote.name,
        ip: cleanHost,
        port: remote.port > 0 ? remote.port : port,
        platform: remote.platform,
        mode: mode,
        advertisedIps: remote.ips,
        fileCount: remote.fileCount,
        isManual: mode == LinkMode.manual,
        lastSeen: DateTime.now(),
        model: remote.model,
        meshIp: remote.meshIp,
      );
    } catch (_) {
      return null;
    }
  }

  /// 按掩码推算子网广播地址（仅 IPv4，前缀长度 1..31 有效）。
  static String? broadcastOf(NetAddr addr) {
    final parts = addr.address.split('.');
    if (parts.length != 4) return null;
    final octets = <int>[];
    for (final p in parts) {
      final v = int.tryParse(p);
      if (v == null || v < 0 || v > 255) return null;
      octets.add(v);
    }
    final prefix = addr.prefixLength;
    if (prefix < 1 || prefix > 31) return null;
    var ipNum = (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3];
    final mask = (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF;
    ipNum = (ipNum & mask) | (~mask & 0xFFFFFFFF);
    return '${(ipNum >> 24) & 0xFF}.${(ipNum >> 16) & 0xFF}.${(ipNum >> 8) & 0xFF}.${ipNum & 0xFF}';
  }
}

/// 一个待扫描的 IPv4 网段（仅 /24 及更小范围，避免扫爆）。
class _ScanNet {
  _ScanNet({
    required this.prefix,
    required this.selfIp,
    required this.lastOctetMax,
  });

  /// 前三段，如 `192.168.1`。
  final String prefix;
  final String selfIp;

  /// 扫描的末段上限（大网段自动截到 254）。
  final int lastOctetMax;

  /// 从 NetAddr 构造；掩码大于 /24（如 /16）时只扫本机所在 /24，控制耗时。
  static _ScanNet? from(NetAddr addr) {
    final parts = addr.address.split('.');
    if (parts.length != 4) return null;
    for (final p in parts) {
      final v = int.tryParse(p);
      if (v == null || v < 0 || v > 255) return null;
    }
    final prefix = addr.prefixLength;
    if (prefix < 8 || prefix > 30) return null;
    final lastMax = prefix >= 24 ? ((1 << (32 - prefix)) - 2).clamp(1, 254) : 254;
    return _ScanNet(
      prefix: '${parts[0]}.${parts[1]}.${parts[2]}',
      selfIp: addr.address,
      lastOctetMax: lastMax,
    );
  }

  /// 枚举候选主机地址（跳过 .0 与 .255）。
  List<String> hostIps(int maxHosts) {
    final out = <String>[];
    final limit = lastOctetMax;
    for (var i = 1; i <= limit && out.length < maxHosts; i++) {
      out.add('$prefix.$i');
    }
    return out;
  }
}