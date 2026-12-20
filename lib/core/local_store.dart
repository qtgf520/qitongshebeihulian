import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';

import 'models.dart';

/// 本机身份与共享目录管理。
///
/// 身份（设备 ID / 昵称 / 端口）持久化在 App 私有目录的 json 文件里，
/// 共享目录固定为私有目录下的 `shared/`，避免 Android 分区存储的权限纠葛，
/// 同时保证 HTTP 服务能稳定读写。
class LocalIdentity {
  LocalIdentity({
    required this.id,
    this.name = '',
    this.httpPort = 8089,
    this.discoveryPort = 47777,
    this.meshIp = '',
    this.autoConnect = true,
    this.bleEnabled = true,
    this.model = '',
  });

  String id;
  String name;
  int httpPort;
  int discoveryPort;

  /// 组网虚拟 IP。为空表示尚未分配（首次组网时按身份哈希算）。
  ///
  /// 真实 IP 随 WiFi 变化，虚拟 IP 不变，多设备互通靠它做稳定标识：
  /// 主设备固定 10.66.0.1，其余按 id 哈希分配到 10.66.0.2~254。
  String meshIp;

  /// 是否允许本机主动发现/连接他人设备。
  ///
  /// 关闭后本机只被动应答，不主动广播、不主动扫网、不主动连——
  /// 适合「只想被别人连、不想自己乱连」的场景。
  bool autoConnect;

  /// 是否开启蓝牙互补发现通道。
  ///
  /// UDP 广播/单播被路由器隔离时，蓝牙是最后一条能「看见对方」的路。
  /// 关掉可进一步省电（蓝牙扫描比 UDP 更耗电）。
  bool bleEnabled;

  /// 本机机型（Android 为 Build.MODEL，如 V2171A）。
  String model;

  String get displayName => name.trim().isEmpty ? '设备-${id.substring(0, min(4, id.length))}' : name.trim();

  /// 展示用机型后缀：`设备-1a2b · V2171A`。
  String get nameWithModel => model.trim().isEmpty ? displayName : '$displayName · ${model.trim()}';
}

/// 共享文件与身份的持久化 + 目录维护。
class LocalStore {
  LocalStore._(this._root);

  static final LocalStore instance = LocalStore._(Directory.systemTemp);
  static bool _inited = false;

  Directory _root;
  late Directory sharedDir;
  LocalIdentity identity = LocalIdentity(id: 'unknown');

  Future<void> init() async {
    if (_inited) return;
    // 优先 App 私有目录，其次系统临时目录（兜底保证可用）。
    Directory? base;
    try {
      base = await _resolvePrivateDir();
    } catch (_) {
      base = null;
    }
    _root = base ?? Directory('${Directory.systemTemp.path}/qtlink');
    if (!await _root.exists()) {
      await _root.create(recursive: true);
    }
    // v1.11.0 数据迁移：早年 filesDir 返回 File 对象导致 Dart 侧拿不到，
    // 数据全落在 systemTemp/qtlink（缓存目录，会被系统清理）。
    // 现在 filesDir 修成 absolutePath，首次运行把旧缓存目录的数据搬过来，
    // 避免升级后身份/配置/传输历史归零。
    await _migrateFromLegacy(base);
    sharedDir = Directory('${_root.path}/shared');
    if (!await sharedDir.exists()) {
      await sharedDir.create(recursive: true);
    }
    await _loadIdentity();
    _inited = true;
  }

    /// v1.11.0：从旧缓存目录迁移数据（只在目标目录还没有 identity.json 时执行）。
  ///
  /// 背景：v1.10.0 及更早，原生侧 `filesDir` 返回 `java.io.File` 对象，
  /// MethodChannel 无法序列化，Dart 侧永远拿到 null → 退回 `systemTemp/qtlink`。
  /// 修好后首次启动把旧数据搬过来，避免用户升级后「设备变新机」。
  Future<void> _migrateFromLegacy(Directory? newBase) async {
    if (newBase == null) return;
    try {
      final legacy = Directory('${Directory.systemTemp.path}/qtlink');
      if (legacy.path == _root.path) return;
      if (!await legacy.exists()) return;
      final newId = File('${_root.path}/identity.json');
      if (await newId.exists()) return; // 已迁移过或本就在用新目录
      final legacyId = File('${legacy.path}/identity.json');
      if (!await legacyId.exists()) return;
      await for (final e in legacy.list(recursive: false)) {
        if (e is! File) continue;
        final name = e.uri.pathSegments.isEmpty ? '' : e.uri.pathSegments.last;
        if (name.isEmpty) continue;
        final dst = File('${_root.path}/$name');
        if (await dst.exists()) continue; // 不覆盖新目录已有文件
        await e.copy(dst.path);
      }
    } catch (_) {
      // 迁移失败不影响启动，最坏情况是用户重新配置一遍。
    }
  }

Future<Directory?> _resolvePrivateDir() async {
    // Android 上通过原生桥返回 filesDir；其他平台用当前目录。
    try {
      final dir = await const MethodChannelPathProbe().filesDir();
      if (dir != null && dir.isNotEmpty) return Directory('$dir/qtlink');
    } catch (_) {}
    if (Platform.isAndroid) return null;
    return Directory('${Directory.current.path}/.qtlink');
  }

  Future<void> _loadIdentity() async {
    final f = File('${_root.path}/identity.json');
    Map<String, dynamic> data = <String, dynamic>{};
    if (await f.exists()) {
      try {
        final raw = await f.readAsString();
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          data = decoded.map((k, v) => MapEntry(k.toString(), v));
        }
      } catch (_) {}
    }
    final id = (data['id'] as String?)?.trim();
    identity = LocalIdentity(
      id: (id == null || id.isEmpty) ? _generateId() : id,
      name: (data['name'] ?? '').toString(),
      httpPort: int.tryParse('${data['httpPort']}') ?? 8089,
      discoveryPort: int.tryParse('${data['discoveryPort']}') ?? 47777,
      meshIp: (data['meshIp'] ?? '').toString(),
      autoConnect: data['autoConnect'] != false,
      bleEnabled: data['bleEnabled'] != false,
      model: (data['model'] ?? '').toString(),
    );
    if (id == null || id.isEmpty) {
      await saveIdentity();
    }
  }

  String _generateId() {
    final rnd = Random.secure();
    final bytes = List<int>.generate(8, (_) => rnd.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  Future<void> saveIdentity() async {
    final f = File('${_root.path}/identity.json');
    final data = <String, dynamic>{
      'id': identity.id,
      'name': identity.name,
      'httpPort': identity.httpPort,
      'discoveryPort': identity.discoveryPort,
      'meshIp': identity.meshIp,
      'autoConnect': identity.autoConnect,
      'bleEnabled': identity.bleEnabled,
      'model': identity.model,
    };
    await f.writeAsString(jsonEncode(data));
  }

  /// 列出共享目录里的文件（按修改时间倒序）。
  ///
  /// 过滤规则：跳过 `.part` 续传临时文件与 `.` 开头的隐藏文件，
  /// 否则对端会看到半截垃圾文件。
  Future<List<SharedFile>> listSharedFiles() async {
    final out = <SharedFile>[];
    if (!await sharedDir.exists()) return out;
    await for (final entity in sharedDir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.last;
      if (name.endsWith('.part') || name.startsWith('.')) continue;
      try {
        final stat = await entity.stat();
        out.add(SharedFile(name: name, size: stat.size, modified: stat.modified));
      } catch (_) {}
    }
    out.sort((a, b) => b.modified.compareTo(a.modified));
    return out;
  }

  /// 把外部文件复制进共享目录，重名自动加序号。
  Future<String> importFile(String srcPath, String fileName) async {
    var safe = sanitizeName(fileName);
    var target = File('${sharedDir.path}/$safe');
    if (await target.exists()) {
      final dot = safe.lastIndexOf('.');
      final stem = dot > 0 ? safe.substring(0, dot) : safe;
      final ext = dot > 0 ? safe.substring(dot) : '';
      for (var i = 1; i < 1000; i++) {
        target = File('${sharedDir.path}/$stem ($i)$ext');
        if (!await target.exists()) break;
      }
    }
    await File(srcPath).copy(target.path);
    return target.uri.pathSegments.last;
  }

  File fileInShared(String name) => File('${sharedDir.path}/${sanitizeName(name)}');

  // -------------------------------------------------- 进阶配置（中继 / 转发）

  /// 中继配置（frp）。
  RelayConfig relay = RelayConfig();

  /// 端口转发规则（内存态，[loadAdvanced]/[saveAdvanced] 负责持久化）。
  final List<PortForward> forwards = <PortForward>[];

  /// 传输限速（字节/秒），0 表示不限速。
  ///
  /// 为什么放在全局而不是 per-peer：实际瓶颈是「这台手机出口带宽」，
  /// 多个对端同时拉文件时，全局上限才是用户真正想要的语义。
  int throttleBps = 0;

  /// 传输历史（最多 50 条，运行态刷新，落盘用于重启后可见）。
  final List<TransferTask> transfers = <TransferTask>[];

  /// 每台设备的共享网络策略（按 peerId 持久化）。
  ///
  /// 为什么用 Map 而非 List：设备 id 唯一，查找/更新 O(1)，
  /// 也天然避免同一设备出现两条互相矛盾的策略。
  final Map<String, PeerSharePolicy> sharePolicies = <String, PeerSharePolicy>{};

  /// 取某台设备的策略（不存在则按「全部关闭」返回临时对象，不写库）。
  PeerSharePolicy policyOf(String peerId) =>
      sharePolicies[peerId] ?? PeerSharePolicy(peerId: peerId);

  /// 设置策略并落盘。
  Future<void> setPolicy(PeerSharePolicy p) async {
    sharePolicies[p.peerId] = p;
    await saveAdvanced();
  }

  File get _advancedFile => File('${_root.path}/advanced.json');

  /// 读取中继与转发配置；文件缺失或损坏时保持默认值，绝不抛错。
  Future<void> loadAdvanced() async {
    try {
      final f = _advancedFile;
      if (!await f.exists()) return;
      final decoded = jsonDecode(await f.readAsString());
      if (decoded is! Map) return;
      final relayRaw = decoded['relay'];
      if (relayRaw is Map) {
        relay = RelayConfig.fromJson(
          relayRaw.map((k, v) => MapEntry(k.toString(), v)),
        );
      }
      final fwdRaw = decoded['forwards'];
      if (fwdRaw is List) {
        forwards
          ..clear()
          ..addAll(
            fwdRaw.whereType<Map>().map(
                  (e) => PortForward.fromJson(
                    e.map((k, v) => MapEntry(k.toString(), v)),
                  ),
                ),
          );
      }
      final bps = int.tryParse('${decoded['throttleBps']}');
      if (bps != null && bps >= 0) throttleBps = bps;
      final trRaw = decoded['transfers'];
      if (trRaw is List) {
        transfers
          ..clear()
          ..addAll(
            trRaw
                .whereType<Map>()
                .map((e) => TransferTask.fromJson(
                      e.map((k, v) => MapEntry(k.toString(), v)),
                    ))
                .whereType<TransferTask>(),
          );
      }
      final spRaw = decoded['sharePolicies'];
      if (spRaw is List) {
        sharePolicies.clear();
        for (final e in spRaw.whereType<Map>()) {
          final p = PeerSharePolicy.fromJson(
            e.map((k, v) => MapEntry(k.toString(), v)),
          );
          if (p != null) sharePolicies[p.peerId] = p;
        }
      }
    } catch (_) {}
  }

  /// 写入中继与转发配置（先写临时文件再改名，避免半截文件）。
  Future<void> saveAdvanced() async {
    try {
      await _root.create(recursive: true);
      final data = <String, dynamic>{
        'relay': relay.toJson(),
        'forwards': forwards.map((e) => e.toJson()).toList(growable: false),
        'throttleBps': throttleBps,
        // 只存最近 20 条：完整 50 条会让 json 膨胀，且过期记录没保留价值。
        'transfers': transfers
            .take(20)
            .map((e) => e.toJson())
            .toList(growable: false),
        'sharePolicies': sharePolicies.values
            .map((e) => e.toJson())
            .toList(growable: false),
      };
      final tmp = File('${_advancedFile.path}.part');
      await tmp.writeAsString(jsonEncode(data), flush: true);
      await tmp.rename(_advancedFile.path);
    } catch (_) {}
  }

  /// 防止路径穿越与非法字符。
  static String sanitizeName(String raw) {
    var name = raw.replaceAll('\\', '/');
    final slash = name.lastIndexOf('/');
    if (slash >= 0) name = name.substring(slash + 1);
    name = name.replaceAll(RegExp(r'[\x00-\x1f<>:"|?*]'), '_').trim();
    if (name.isEmpty || name == '.' || name == '..') name = 'unnamed';
    if (name.length > 180) {
      final dot = name.lastIndexOf('.');
      if (dot > 0) {
        name = name.substring(0, 172) + name.substring(dot);
      } else {
        name = name.substring(0, 180);
      }
    }
    return name;
  }
}

/// 仅用于向原生索取私有目录路径，单独抽出避免污染 NativeBridge 的职责。
class MethodChannelPathProbe {
  const MethodChannelPathProbe();

  /// 通道名常量：UI 引擎（main isolate）用默认通道。
  static const _channelName = 'com.qitongshebeihulian.abc/native';
  /// v1.11.0：与 NativeBridge.bgChannel 同步的后台通道开关。
  static bool bgChannel = false;

  /// 通道实例按需缓存（UI / 后台各一个），避免每次调用新建 MethodChannel。
  static const _uiChannel = MethodChannel(_channelName);
  static const _bgChannel = MethodChannel('$_channelName/bg');

  Future<String?> filesDir() async {
    try {
      final ch = bgChannel ? _bgChannel : _uiChannel;
      return await ch.invokeMethod<String>('filesDir');
    } catch (_) {
      return null;
    }
  }
}
