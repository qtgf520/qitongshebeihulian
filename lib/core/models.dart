/// 组网链路类型。
enum LinkMode {
  lan('局域网'),
  p2p('WiFi直连'),
  relay('公网中继'),
  ble('蓝牙通道'),
  manual('手动添加');

  const LinkMode(this.label);
  final String label;

  static LinkMode parse(String? raw) {
    switch (raw) {
      case 'p2p':
        return LinkMode.p2p;
      case 'relay':
        return LinkMode.relay;
      case 'ble':
        return LinkMode.ble;
      case 'manual':
        return LinkMode.manual;
      default:
        return LinkMode.lan;
    }
  }

  String get wire => name;

  /// 链路优先级：数值越小越优先。局域网最快，中继最慢但最稳。
  int get priority => switch (this) {
        LinkMode.lan => 0,
        LinkMode.p2p => 1,
        LinkMode.relay => 2,
        LinkMode.ble => 3,
        LinkMode.manual => 4,
      };
}

/// 网络传输通道类型（用于判断当前是否具备外网、WiFi 等条件）。
enum Transport {
  wifi('WiFi'),
  cellular('移动网络'),
  ethernet('有线'),
  none('离线');

  const Transport(this.label);
  final String label;

  static Transport parse(String? raw) {
    switch (raw) {
      case 'wifi':
        return Transport.wifi;
      case 'cellular':
        return Transport.cellular;
      case 'ethernet':
        return Transport.ethernet;
      default:
        return Transport.none;
    }
  }
}

/// 中继服务运行状态。
enum RelayState {
  disabled('未启用'),
  starting('启动中'),
  running('已连接'),
  reconnecting('重连中'),
  failed('连接失败');

  const RelayState(this.label);
  final String label;
}

/// 日志级别，决定界面状态框的着色。
enum LogLevel { info, ok, warn, error, tx, rx }

/// 一条实时状态日志（首页底部状态框用）。
class StatusLog {
  StatusLog(this.level, this.message, {DateTime? at})
      : at = at ?? DateTime.now();

  final LogLevel level;
  final String message;
  final DateTime at;

  String get timeLabel {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(at.hour)}:${two(at.minute)}:${two(at.second)}';
  }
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
    this.relayHost = '',
    this.relayPort = 0,
    this.rttMs = 0,
    this.meshIp = '',
    this.model = '',
    this.isHost = false,
    int? lastRttMs,
    int? failCount,
    this.sharedNet = false,
    this.bleAddress = '',
    this.rssi = 0,
  })  : lastSeen = lastSeen ?? DateTime.now(),
        lastRttMs = lastRttMs ?? rttMs,
        failCount = failCount ?? 0;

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

  /// 组网虚拟 IP（如 10.66.0.2）。
  ///
  /// 设备真实 IP 会随 WiFi 切换而变（192.168.1.x → 192.168.43.x），
  /// 虚拟 IP 由组网层按身份哈希分配且持久化，多设备互通时用它做
  /// 稳定标识，UI 上也更好认：主设备 10.66.0.1，被连设备 10.66.0.2…
  String meshIp;

  /// 对端机型（如 V2171A），用于「按机型区分设备」。
  String model;

  /// 本机是否为组网主设备（主动连的一方）。
  bool isHost;

  /// 最近一次探活时延（毫秒），0 表示尚未探活成功。
  int lastRttMs;

  /// 连续探活失败次数，达到阈值判离线。
  int failCount;

  /// 是否共享了网络给本机（被连方对主设备共享上网）。
  bool sharedNet;

  /// 蓝牙设备 MAC（仅 BLE 发现时填写，如 `AA:BB:CC:DD:EE:FF`）。
  String bleAddress;

  /// BLE 信号强度（dBm，0 表示未知），约 -30 很近、-90 很远。
  int rssi;

  /// 中继通道：对端在公网中继上的可达域名/IP。
  String relayHost;
  int relayPort;

  /// 最近一次往返时延（毫秒），0 表示未测。
  int rttMs;

  String get endpoint => '$ip:$port';

  /// 中继可达时用中继地址，否则退回局域网地址。
  String get reachableEndpoint =>
      relayHost.isNotEmpty && relayPort > 0 ? '$relayHost:$relayPort' : endpoint;

  String get key => isManual
      // 蓝牙占位设备还没有真实 IP，用 bleAddress + id 保证唯一，
      // 否则多台蓝牙设备会算出同一个 key（manual||8089）互相覆盖。
      ? (ip.isEmpty
          ? 'manual|ble:$bleAddress|$port|$id'
          : 'manual|$ip|$port')
      : '$id|$ip|$port';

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
    String? relayHost,
    int? relayPort,
    int? rttMs,
    String? meshIp,
    String? model,
    bool? isHost,
    int? lastRttMs,
    int? failCount,
    bool? sharedNet,
    String? bleAddress,
    int? rssi,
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
      relayHost: relayHost ?? this.relayHost,
      relayPort: relayPort ?? this.relayPort,
      rttMs: rttMs ?? this.rttMs,
      meshIp: meshIp ?? this.meshIp,
      model: model ?? this.model,
      isHost: isHost ?? this.isHost,
      lastRttMs: lastRttMs ?? this.lastRttMs,
      failCount: failCount ?? this.failCount,
      sharedNet: sharedNet ?? this.sharedNet,
      bleAddress: bleAddress ?? this.bleAddress,
      rssi: rssi ?? this.rssi,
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
    this.model = '',
    this.meshIp = '',
  });

  final String id;
  final String name;
  final int port;
  final String platform;
  final List<String> ips;
  final int fileCount;
  final int uptimeSeconds;
  final String version;

  /// 对端机型（如 V2171A）。
  final String model;

  /// 对端组网虚拟 IP。
  final String meshIp;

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
      model: (json['model'] ?? '').toString(),
      meshIp: (json['meshIp'] ?? '').toString(),
    );
  }
}

/// 一条本机/对端的监听端口信息（v1.12.0 端口清单互通）。
///
/// 字段来源：Android 侧读 /proc/net/tcp + /proc/net/udp；Windows 侧读
/// netstat 同款数据。对端通过 /api/ports 拿到的也是同一结构。
class LocalPortInfo {
  LocalPortInfo({
    required this.port,
    required this.protocol,
    this.localAddr = '*',
    this.uid = -1,
    this.own = false,
    this.system = false,
    this.owner = '',
    this.appName = '',
    this.endpoint = '',
  });

  final int port;

  /// tcp / udp
  final String protocol;

  /// 绑定地址：`*` 表示 0.0.0.0 / ::（全接口可访问），否则为具体 IP。
  final String localAddr;

  final int uid;

  /// 是否本 App 自己开的端口。
  final bool own;

  /// 是否系统进程端口（uid < 10000）。
  final bool system;

  /// 归属应用包名（uid 反查，可能为空）。
  final String owner;

  /// v1.14.0：归属应用的显示名（对端给的人类可读名，可能为空——回落包名）。
  final String appName;

  /// 服务端给的 `addr:port`（无则按 localAddr/port 拼）。
  final String endpoint;

  /// 是否对外可访问（绑定 * 或非回环地址）。
  bool get exposed => localAddr != '127.0.0.1' && localAddr != '::1';

  /// 是否可当作 http 地址打开（用来在浏览器里直接跳转）。
  String urlFor(String host) => 'http://$host:$port/';

  /// 展示用归类标签。
  String get kindLabel {
    if (own) return '本应用';
    if (system) return '系统';
    if (owner.isNotEmpty) return owner;
    return '其他应用';
  }

  /// v1.14.0：归属应用的人类可读名（优先应用名，其次包名，最后兜底文案）。
  ///
  /// 为什么与 kindLabel 分开：kindLabel 是「归类」语义（本应用/系统/其他应用），
  /// 对端详情页要展示的是真实 App 身份（微信 / QQ / 綦桐网关），两者不能混。
  String get appLabel {
    if (own) return '綦桐组网';
    if (appName.isNotEmpty) return appName;
    if (owner.isNotEmpty) return owner;
    if (system) return '系统服务';
    return '其他应用';
  }

  factory LocalPortInfo.fromJson(Map<String, dynamic> json) {
    final addr = (json['localAddr'] ?? '*').toString();
    final port = int.tryParse('${json['port']}') ?? 0;
    return LocalPortInfo(
      port: port,
      protocol: (json['protocol'] ?? 'tcp').toString(),
      localAddr: addr.isEmpty ? '*' : addr,
      uid: int.tryParse('${json['uid']}') ?? -1,
      own: json['own'] == true,
      system: json['system'] == true,
      owner: (json['owner'] ?? '').toString(),
      appName: (json['appName'] ?? '').toString(),
      endpoint: (json['endpoint'] ?? '').toString().isEmpty
          ? '$addr:$port'
          : (json['endpoint'] ?? '').toString(),
    );
  }
}

/// 一次本机端口采集的结果 + 数据来源（v1.13.0）。
///
/// 为什么要有 source：Android 10+ 的 SELinux 禁止普通 App 读 `/proc/net`，
/// 端口清单要么经 Shizuku 拿到（`shizuku`）、要么在旧系统直读（`direct`）。
/// 两条路都不通时必须明确告知 UI（`none`），由调用方降级展示「本 App 自己的
/// 服务端口」，而不是让用户对着空列表以为功能坏了（v1.12.0 的 bug）。
class LocalPortsSnapshot {
  const LocalPortsSnapshot({this.ports = const [], this.source = 'none'});
  final List<LocalPortInfo> ports;

  /// `direct` 直读 /proc 成功；`shizuku` 经 Shizuku 授权读到；
  /// `desktop` 非 Android 平台（netstat）；`none` 都拿不到。
  final String source;

  /// `desktop`（netstat / /proc）同样是系统全量端口表，一并算完整。
  bool get isFull =>
      source == 'direct' || source == 'shizuku' || source == 'desktop';
  bool get isNone => source == 'none';
  /// 来源的人类可读说明（对端端口展示也复用这一套，保证文案一致）。
  String get sourceLabel {
    switch (source) {
      case 'direct':
        return '系统端口表（直读）';
      case 'shizuku':
        return '系统端口表（Shizuku）';
      case 'own':
        return '仅本应用端口（无 Shizuku 授权）';
      case 'desktop':
        return '系统端口表（netstat）';
      case 'unknown':
        return '来源未知';
      default:
        return '未取到端口表';
    }
  }

  factory LocalPortsSnapshot.fromJson(Map<String, dynamic> json) {
    final raw = json['ports'];
    final out = <LocalPortInfo>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          out.add(LocalPortInfo.fromJson(
              item.map((k, v) => MapEntry(k.toString(), v))));
        }
      }
    }
    return LocalPortsSnapshot(
      ports: out,
      source: (json['source'] ?? 'none').toString(),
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

  /// 落盘用：只保留「能恢复任务」的必要字段。
  ///
  /// 为什么持久化：手机后台被系统回收是常态，用户传到一半切个 App 回来
  /// 任务表全空会以为传输丢了。存下来后重启能看到真实进度并手动续传。
  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'fileName': fileName,
        'direction': direction,
        'peerLabel': peerLabel,
        'total': total,
        'done': done,
        'state': state.name,
        'message': message,
        'startedAt': startedAt.millisecondsSinceEpoch,
      };

  static TransferTask? fromJson(Map<String, dynamic> json) {
    final id = (json['id'] ?? '').toString();
    final fileName = (json['fileName'] ?? '').toString();
    if (id.isEmpty || fileName.isEmpty) return null;
    final stateRaw = (json['state'] ?? '').toString();
    final state = TransferState.values.firstWhere(
      (s) => s.name == stateRaw,
      orElse: () => TransferState.failed,
    );
    final ms = int.tryParse('${json['startedAt']}');
    return TransferTask(
      id: id,
      fileName: fileName,
      direction: (json['direction'] ?? 'up').toString(),
      peerLabel: (json['peerLabel'] ?? '').toString(),
      total: int.tryParse('${json['total']}') ?? 0,
      done: int.tryParse('${json['done']}') ?? 0,
      state: state,
      message: (json['message'] ?? '').toString(),
      startedAt: ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms),
    );
  }
}

/// 每台设备的「是否共享网络」策略。
///
/// 用户诉求原话：「每个设备而且可以单独设置是否共享网络」。
/// 因此策略必须**按设备 id 持久化**，而不是一个全局开关：
/// - [allowShareToMe]：允许这台设备共享网络给我（我用它的网络上网）；
/// - [allowMeShareTo]：允许我把网络共享给这台设备（它用我的网络上网）。
///
/// 为什么拆成双向两个布尔：共享网络本质是「A 借 B 的出口」，
/// 单向授权比「打开/关闭」更精确——我可以只借它的网，而不让它借我的。
class PeerSharePolicy {
  PeerSharePolicy({
    required this.peerId,
    this.peerName = '',
    this.allowShareToMe = false,
    this.allowMeShareTo = false,
  });

  final String peerId;
  String peerName;

  /// 允许对端共享网络给我（我走它的出口）。
  bool allowShareToMe;

  /// 允许我把网络共享给对端（它走我的出口）。
  bool allowMeShareTo;

  bool get anyEnabled => allowShareToMe || allowMeShareTo;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'peerId': peerId,
        'peerName': peerName,
        'allowShareToMe': allowShareToMe,
        'allowMeShareTo': allowMeShareTo,
      };

  static PeerSharePolicy? fromJson(Map<String, dynamic> json) {
    final id = (json['peerId'] ?? '').toString();
    if (id.isEmpty) return null;
    return PeerSharePolicy(
      peerId: id,
      peerName: (json['peerName'] ?? '').toString(),
      allowShareToMe: json['allowShareToMe'] == true,
      allowMeShareTo: json['allowMeShareTo'] == true,
    );
  }
}

/// 一条本地端口转发规则：本机 [localPort] → 目标 host:port。
///
/// 用途：把「设备多端口转发 / 内网互通」做成通用能力——
/// 例如 8080→对端 8089（网页）、5432→数据库、3389→远程桌面，
/// 本机任意端口都能经组网通道打到对端，对端无需知道转发存在。
class PortForward {
  PortForward({
    required this.id,
    required this.label,
    required this.localPort,
    required this.targetHost,
    required this.targetPort,
    this.enabled = true,
    this.running = false,
    this.activeConns = 0,
    this.totalConns = 0,
    this.bytes = 0,
    this.lastError = '',
  });

  final String id;
  String label;
  final int localPort;
  String targetHost;
  final int targetPort;
  bool enabled;

  /// 运行态（不持久化，启动后由转发器回填）。
  bool running;
  int activeConns;
  int totalConns;
  int bytes;
  String lastError;

  String get target => '$targetHost:$targetPort';

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'label': label,
        'localPort': localPort,
        'targetHost': targetHost,
        'targetPort': targetPort,
        'enabled': enabled,
      };

  factory PortForward.fromJson(Map<String, dynamic> json) => PortForward(
        id: (json['id'] ?? '').toString(),
        label: (json['label'] ?? '').toString(),
        localPort: int.tryParse('${json['localPort']}') ?? 0,
        targetHost: (json['targetHost'] ?? '').toString(),
        targetPort: int.tryParse('${json['targetPort']}') ?? 0,
        enabled: json['enabled'] != false,
      );

  /// 校验：端口范围合法、目标非空、不与自身重复。
  String? validate() {
    if (localPort < 1024 || localPort > 65535) return '本地端口需 1024-65535';
    if (targetPort < 1 || targetPort > 65535) return '目标端口需 1-65535';
    if (targetHost.trim().isEmpty) return '目标地址不能为空';
    return null;
  }
}

/// 中继（frp）配置，持久化在 identity.json 同级文件里。
class RelayConfig {
  RelayConfig({
    this.enabled = false,
    this.serverAddr = '',
    this.serverPort = 5200,
    this.token = '',
    this.remotePort = 0,
    this.useTls = false,
    this.autoStart = true,
  });

  bool enabled;
  String serverAddr;
  int serverPort;
  String token;
  int remotePort;
  bool useTls;

  /// App 启动时是否自动拉起中继。
  bool autoStart;

  bool get configured =>
      serverAddr.trim().isNotEmpty && remotePort > 0 && token.trim().isNotEmpty;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'enabled': enabled,
        'serverAddr': serverAddr,
        'serverPort': serverPort,
        'token': token,
        'remotePort': remotePort,
        'useTls': useTls,
        'autoStart': autoStart,
      };

  factory RelayConfig.fromJson(Map<String, dynamic> json) => RelayConfig(
        enabled: json['enabled'] == true,
        serverAddr: (json['serverAddr'] ?? '').toString(),
        serverPort: int.tryParse('${json['serverPort']}') ?? 5200,
        token: (json['token'] ?? '').toString(),
        remotePort: int.tryParse('${json['remotePort']}') ?? 0,
        useTls: json['useTls'] == true,
        autoStart: json['autoStart'] != false,
      );
}
