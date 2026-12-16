/// 组网链路类型。
enum LinkMode {
  lan('局域网'),
  p2p('WiFi直连'),
  manual('手动添加');

  const LinkMode(this.label);
  final String label;

  static LinkMode parse(String? raw) {
    switch (raw) {
      case 'p2p':
        return LinkMode.p2p;
      case 'manual':
        return LinkMode.manual;
      default:
        return LinkMode.lan;
    }
  }

  String get wire => name;
}

/// 本机的一个网络地址。
class NetAddr {
  NetAddr({
    required this.iface,
    required this.address,
    required this.prefixLength,
  });

  final String iface;
  final String address;
  final int prefixLength;

  NetAddr copyWith({int? prefixLength}) => NetAddr(
        iface: iface,
        address: address,
        prefixLength: prefixLength ?? this.prefixLength,
      );

  @override
  String toString() => '$address/$prefixLength ($iface)';
}

/// 对端设备。
class Peer {
  Peer({
    required this.id,
    required this.name,
    required this.ip,
    required this.port,
    this.platform = '',
    this.mode = LinkMode.lan,
    DateTime? lastSeen,
    this.online = true,
    this.advertisedIps = const <String>[],
    this.fileCount = 0,
    this.isManual = false,
  }) : lastSeen = lastSeen ?? DateTime.now();

  final String id;
  String name;
  String ip;
  int port;
  String platform;
  LinkMode mode;
  DateTime lastSeen;
  bool online;
  List<String> advertisedIps;
  int fileCount;
  bool isManual;

  String get endpoint => '$ip:$port';
  String get key => isManual ? 'manual|$ip|$port' : '$id|$ip|$port';

  Peer copyWith({
    String? name,
    String? ip,
    int? port,
    String? platform,
    LinkMode? mode,
    DateTime? lastSeen,
    bool? online,
    List<String>? advertisedIps,
    int? fileCount,
    bool? isManual,
  }) {
    return Peer(
      id: id,
      name: name ?? this.name,
      ip: ip ?? this.ip,
      port: port ?? this.port,
      platform: platform ?? this.platform,
      mode: mode ?? this.mode,
      lastSeen: lastSeen ?? this.lastSeen,
      online: online ?? this.online,
      advertisedIps: advertisedIps ?? this.advertisedIps,
      fileCount: fileCount ?? this.fileCount,
      isManual: isManual ?? this.isManual,
    );
  }
}

/// 对面 /api/info 返回的设备信息。
class RemoteDeviceInfo {
  RemoteDeviceInfo({
    required this.id,
    required this.name,
    required this.port,
    required this.platform,
    required this.ips,
    required this.fileCount,
    required this.uptimeSeconds,
    required this.version,
  });

  final String id;
  final String name;
  final int port;
  final String platform;
  final List<String> ips;
  final int fileCount;
  final int uptimeSeconds;
  final String version;

  factory RemoteDeviceInfo.fromJson(Map<String, dynamic> json) {
    return RemoteDeviceInfo(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '未知设备').toString(),
      port: int.tryParse('${json['port']}') ?? 0,
      platform: (json['platform'] ?? '').toString(),
      ips: (json['ips'] as List<dynamic>? ?? const <dynamic>[])
          .map((e) => e.toString())
          .toList(growable: false),
      fileCount: int.tryParse('${json['fileCount']}') ?? 0,
      uptimeSeconds: int.tryParse('${json['uptime']}') ?? 0,
      version: (json['version'] ?? '').toString(),
    );
  }
}

/// 共享文件条目。
class SharedFile {
  SharedFile({
    required this.name,
    required this.size,
    required this.modified,
    this.sha1 = '',
  });

  final String name;
  final int size;
  final DateTime modified;
  final String sha1;

  factory SharedFile.fromJson(Map<String, dynamic> json) {
    return SharedFile(
      name: (json['name'] ?? '').toString(),
      size: int.tryParse('${json['size']}') ?? 0,
      modified: DateTime.fromMillisecondsSinceEpoch(
        int.tryParse('${json['modified']}') ?? 0,
      ),
      sha1: (json['sha1'] ?? '').toString(),
    );
  }

  String get sizeLabel {
    const units = <String>['B', 'KB', 'MB', 'GB', 'TB'];
    double v = size.toDouble();
    int i = 0;
    while (v >= 1024 && i < units.length - 1) {
      v /= 1024;
      i++;
    }
    return i == 0 ? '${size}B' : '${v.toStringAsFixed(1)}${units[i]}';
  }
}

/// 传输任务状态。
enum TransferState { running, done, failed }

class TransferTask {
  TransferTask({
    required this.id,
    required this.fileName,
    required this.direction,
    required this.peerLabel,
    this.total = 0,
    this.done = 0,
    this.state = TransferState.running,
    this.message = '',
    DateTime? startedAt,
  }) : startedAt = startedAt ?? DateTime.now();

  final String id;
  final String fileName;

  /// up = 本机发往对端；down = 从对端取回。
  final String direction;
  final String peerLabel;
  int total;
  int done;
  TransferState state;
  String message;
  final DateTime startedAt;

  double get progress => total <= 0 ? 0 : (done / total).clamp(0.0, 1.0);
}
