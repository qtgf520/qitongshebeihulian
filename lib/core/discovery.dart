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
  });

  static const magic = 'qtlink';
  static const protocolRev = 1;

  final LocalIdentity Function() identityOf;
  final List<NetAddr> Function() ipListOf;
  final PeerSeen onPeer;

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
  Future<void> beaconNow() async {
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
    });
    final bytes = utf8.encode(payload);
    final targets = <String>{'255.255.255.255'};
    for (final a in ipListOf()) {
      final b = broadcastOf(a);
      if (b != null) targets.add(b);
    }
    for (final t in targets) {
      try {
        s.send(bytes, InternetAddress(t), _port);
      } catch (_) {}
    }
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
      );
      if (peer.ip.isEmpty) return;
      onPeer(peer, fromBeacon: true);
    } catch (_) {}
  }

  /// 手动探活：直接 GET 对端 `/api/info`，成功则视为组网成功。
  Future<Peer?> probe(String host, int port, {LinkMode mode = LinkMode.manual}) async {
    final cleanHost = host.trim().replaceAll(RegExp(r'^https?://'), '').split('/').first;
    if (cleanHost.isEmpty) return null;
    try {
      final info = await MiniHttp.getJson(
        'http://$cleanHost:$port/api/info',
        timeout: const Duration(seconds: 4),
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