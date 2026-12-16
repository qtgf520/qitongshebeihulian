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
  });

  String id;
  String name;
  int httpPort;
  int discoveryPort;

  String get displayName => name.trim().isEmpty ? '设备-${id.substring(0, min(4, id.length))}' : name.trim();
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
    sharedDir = Directory('${_root.path}/shared');
    if (!await sharedDir.exists()) {
      await sharedDir.create(recursive: true);
    }
    await _loadIdentity();
    _inited = true;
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
    };
    await f.writeAsString(jsonEncode(data));
  }

  /// 列出共享目录里的文件（按修改时间倒序）。
  Future<List<SharedFile>> listSharedFiles() async {
    final out = <SharedFile>[];
    if (!await sharedDir.exists()) return out;
    await for (final entity in sharedDir.list(followLinks: false)) {
      if (entity is! File) continue;
      try {
        final stat = await entity.stat();
        out.add(SharedFile(
          name: entity.uri.pathSegments.last,
          size: stat.size,
          modified: stat.modified,
        ));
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
    } catch (_) {}
  }

  /// 写入中继与转发配置（先写临时文件再改名，避免半截文件）。
  Future<void> saveAdvanced() async {
    try {
      await _root.create(recursive: true);
      final data = <String, dynamic>{
        'relay': relay.toJson(),
        'forwards': forwards.map((e) => e.toJson()).toList(growable: false),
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

  static const _channel = MethodChannel('com.qitongshebeihulian.abc/native');

  Future<String?> filesDir() async {
    try {
      return await _channel.invokeMethod<String>('filesDir');
    } catch (_) {
      return null;
    }
  }
}
