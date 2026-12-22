import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'models.dart';

/// 原生桥：Wi-Fi 信息、WiFi Direct（P2P）、SAF 选文件、保存到下载目录。
///
/// 所有调用都做了异常兜底：原生侧缺失或抛错时返回安全默认值，
/// 保证在无 P2P 支持的机型上 App 依然可用（降级为局域网 + 手动 IP）。
class NativeBridge {
  NativeBridge._();

  static final NativeBridge instance = NativeBridge._();

  /// 通道名常量：UI 引擎（main isolate）用默认通道。
  static const _channelName = 'com.qitongshebeihulian.abc/native';

  /// v1.11.0：headless 后台引擎使用的通道开关。
  /// 开机自启时组网引擎跑在 service 的独立 FlutterEngine 里，
  /// 用 /bg 通道避免与 UI 引擎（同名通道）互相覆盖 handler；
  /// UI 引擎的 main isolate 恒为 false，走默认通道，行为零变化。
  static bool bgChannel = false;

  /// 通道实例按需缓存（UI / 后台各一个），避免每次调用新建 MethodChannel。
  static final _uiChannel = const MethodChannel(_channelName);
  static final _bgChannel = const MethodChannel('$_channelName/bg');

  Future<T?> _invoke<T>(String method, [dynamic args]) async {
    try {
      final ch = bgChannel ? _bgChannel : _uiChannel;
      return await ch.invokeMethod<T>(method, args);
    } catch (_) {
      return null;
    }
  }

  /// 是否运行在 Android（其余平台跳过原生能力）。
  bool get isAndroid => Platform.isAndroid;

  /// 读取本机所有非回环 IPv4 地址（接口名 + 前缀长度）。
  Future<List<NetAddr>> localAddresses() async {
    final result = <NetAddr>[];
    if (!isAndroid) {
      try {
        final ifaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
          includeLoopback: false,
        );
        for (final i in ifaces) {
          for (final a in i.addresses) {
            if (!a.isLoopback) {
              result.add(NetAddr(
                iface: i.name,
                address: a.address,
                prefixLength: 24,
              ));
            }
          }
        }
      } catch (_) {}
      return result;
    }
    final raw = await _invoke<List<dynamic>>('localAddresses');
    if (raw == null) return result;
    for (final item in raw) {
      if (item is Map) {
        result.add(NetAddr(
          iface: (item['iface'] ?? '').toString(),
          address: (item['address'] ?? '').toString(),
          prefixLength: int.tryParse('${item['prefixLength']}') ?? 24,
        ));
      }
    }
    return result;
  }

  /// 本机联网信息：SSID、Wi-Fi IP、是否开启热点等。
  Future<Map<String, dynamic>> networkInfo() async {
    final raw = await _invoke<Map<dynamic, dynamic>>('networkInfo');
    if (raw == null) return <String, dynamic>{};
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 本机机型（Android 为 Build.MODEL，如 V2171A）。
  Future<String> deviceModel() async {
    final v = await _invoke<String>('deviceModel');
    return (v ?? '').trim();
  }

  // ------------------------------------------------------------ 蓝牙通道

  /// 蓝牙通道当前状态（支持 / 可广播 / 有权限 / 广播中 / 扫描中）。
  Future<Map<String, dynamic>> bleState() async {
    final raw = await _invoke<Map<dynamic, dynamic>>('bleState');
    if (raw == null) return <String, dynamic>{};
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 蓝牙运行时权限（Android 12+ 需 SCAN/CONNECT/ADVERTISE），返回是否已授予。
  Future<bool> bleEnsurePermission() async =>
      await _invoke<bool>('bleEnsurePermission') ?? false;

  /// 启动蓝牙广播 + 扫描；[payload] 形如 `qtlink|<id8>|<meshIp>|<port>`。
  ///
  /// [fullPayload] 是完整身份 JSON，写在 GATT 控制特征里供对端读取
  /// （广播包只有 24 字节容量，装不下名字/IP/机型）。
  Future<Map<String, dynamic>> bleStart(String payload, {String fullPayload = ''}) async {
    final raw = await _invoke<Map<dynamic, dynamic>>('bleStart', {
      'payload': payload,
      'fullPayload': fullPayload.isEmpty ? payload : fullPayload,
    });
    if (raw == null) return <String, dynamic>{};
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 停止蓝牙广播与扫描。
  Future<bool> bleStop() async => await _invoke<bool>('bleStop') ?? false;

  /// 只开扫描（接收他人广播），不开广播。
  Future<bool> bleScan() async => await _invoke<bool>('bleScan') ?? false;

  /// 取走蓝牙收到的身份消息与扫描到的设备（取完即清空，避免重复处理）。
  Future<Map<String, dynamic>> bleDrain() async {
    final raw = await _invoke<Map<dynamic, dynamic>>('bleDrain');
    if (raw == null) return <String, dynamic>{};
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 设置分享锁：共享网络期间强制持 CPU 唤醒锁（治「黑屏掉线」）。
  ///
  /// 返回原生侧最终生效的标志位。非 Android 平台恒返回 false。
  Future<bool> setShareLock(bool required) async {
    if (!isAndroid) return false;
    final ok = await _invoke<bool>('setShareLock', {'required': required});
    return ok ?? false;
  }

  /// WiFi Direct 状态（支持 / 已连 / 本机 P2P 地址）。
  Future<Map<String, dynamic>> p2pStatus() async {
    final raw = await _invoke<Map<dynamic, dynamic>>('p2pStatus');
    if (raw == null) return <String, dynamic>{'supported': false};
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 触发一次 WiFi Direct 搜索，返回发现的设备列表。
  Future<List<Map<String, dynamic>>> p2pDiscover() async {
    final raw = await _invoke<List<dynamic>>('p2pDiscover');
    if (raw == null) return const [];
    return raw
        .whereType<Map>()
        .map((e) => e.map((k, v) => MapEntry(k.toString(), v)))
        .toList(growable: false);
  }

  /// 连接指定 WiFi Direct 设备（deviceAddress 来自 p2pDiscover）。
  Future<bool> p2pConnect(String deviceAddress) async {
    final ok = await _invoke<bool>('p2pConnect', {'address': deviceAddress});
    return ok ?? false;
  }

  /// 断开 WiFi Direct 并移除组。
  Future<bool> p2pDisconnect() async {
    final ok = await _invoke<bool>('p2pDisconnect');
    return ok ?? false;
  }

  // ------------------------------------------------- P2P 建组（v1.10.0 新增）

  /// 主设备建组（相当于开一个「App 自己的独立热点」）。
  ///
  /// 返回字段：`ok` / `networkName`（系统分配 SSID）/ `passphrase` /
  /// `isGroupOwner` / `ownerAddress` / `clientCount` / `reason`（失败原因）。
  ///
  /// 为什么不需要用户输密码：Wi-Fi Direct 的入组是设备间协议协商完成的，
  /// SSID/密码由系统分配并只在两端内部流转，用户无感。
  Future<Map<String, dynamic>> p2pCreateGroup() async {
    if (!isAndroid) return <String, dynamic>{'ok': false, 'reason': 'not_android'};
    final raw = await _invoke<Map<dynamic, dynamic>>('p2pCreateGroup');
    if (raw == null) return <String, dynamic>{'ok': false, 'reason': 'null'};
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 移除 P2P 组（关闭共享热点）。
  Future<bool> p2pRemoveGroup() async {
    if (!isAndroid) return false;
    return await _invoke<bool>('p2pRemoveGroup') ?? false;
  }

  /// 读取当前 P2P 组信息（未建组时 ok=false）。
  Future<Map<String, dynamic>> p2pGroupInfo() async {
    if (!isAndroid) return <String, dynamic>{'ok': false};
    final raw = await _invoke<Map<dynamic, dynamic>>('p2pGroupInfo');
    if (raw == null) return <String, dynamic>{'ok': false};
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 本机在 P2P 接口（p2p0）上的 IPv4 地址；不在组内时为空串。
  Future<String> p2pLocalIp() async {
    if (!isAndroid) return '';
    return await _invoke<String>('p2pLocalIp') ?? '';
  }

  /// 打开系统文件选择器，返回选中的文件（名称/大小/可读路径）。
  Future<List<PickedFile>> pickFiles() async {
    final raw = await _invoke<List<dynamic>>('pickFiles');
    if (raw == null) return const [];
    return raw.whereType<Map>().map((e) {
      return PickedFile(
        name: (e['name'] ?? 'file').toString(),
        size: int.tryParse('${e['size']}') ?? 0,
        path: (e['path'] ?? '').toString(),
      );
    }).toList(growable: false);
  }

  /// 把临时文件保存到系统下载目录（MediaStore），返回展示路径。
  Future<String?> saveToDownloads(String tempPath, String fileName) async {
    return _invoke<String>('saveToDownloads', {
      'path': tempPath,
      'name': fileName,
    });
  }

  /// 用系统查看器打开一个本地文件。
  Future<bool> openFile(String path) async {
    final ok = await _invoke<bool>('openFile', {'path': path});
    return ok ?? false;
  }

  /// 内置原生库（.so）在磁盘上的绝对路径。
  ///
  /// 用途：把随 APK 打包的可执行二进制（如 libfrpc.so）当普通程序 exec。
  /// Android 10+ 只允许从应用私有目录或 nativeLibraryDir 执行二进制，
  /// nativeLibraryDir 里的 .so 天然可执行且无需 chmod，是唯一稳的路子。
  Future<String?> nativeLibPath(String libName) async {
    if (!isAndroid) return null;
    final dir = await _invoke<String>('nativeLibDir');
    if (dir == null || dir.isEmpty) return null;
    final path = '$dir/$libName';
    if (!await File(path).exists()) return null;
    return path;
  }

  // ------------------------------------------------------------ 保活 / 自启

  /// 启动前台服务（保活）。
  Future<bool> startForegroundService() async {
    final ok = await _invoke<bool>('startForegroundService');
    return ok ?? false;
  }

  /// 停止前台服务。
  Future<bool> stopForegroundService() async {
    final ok = await _invoke<bool>('stopForegroundService');
    return ok ?? false;
  }

  /// 前台服务运行状态。
  Future<Map<String, dynamic>> foregroundServiceState() async {
    final raw = await _invoke<Map<dynamic, dynamic>>('foregroundServiceState');
    if (raw == null) return <String, dynamic>{};
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 开启/关闭后台保活（含唤醒锁与前台服务）。
  Future<bool> setKeepAlive(bool enable) async {
    final ok = await _invoke<bool>('setKeepAlive', {'enable': enable});
    return ok ?? false;
  }

  /// 开启/关闭开机自启。
  Future<bool> setAutoStart(bool enable) async {
    final ok = await _invoke<bool>('setAutoStart', {'enable': enable});
    return ok ?? false;
  }

  /// 读取保活相关偏好。
  Future<Map<String, dynamic>> getKeepAlivePrefs() async {
    final raw = await _invoke<Map<dynamic, dynamic>>('getKeepAlivePrefs');
    if (raw == null) return <String, dynamic>{};
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 请求加入电池优化白名单（弹系统授权页）。
  Future<bool> requestIgnoreBattery() async {
    final ok = await _invoke<bool>('requestIgnoreBattery');
    return ok ?? false;
  }

  /// 是否已在电池优化白名单。
  Future<bool> isIgnoringBattery() async {
    final ok = await _invoke<bool>('isIgnoringBattery');
    return ok ?? false;
  }

  // ---------------------------------------------------------- 网络变化监听

  /// 启动原生网络变化监听（WiFi 断开/重连/切网段/开热点都会上报）。
  Future<bool> networkWatchStart() async {
    if (!isAndroid) return false;
    return await _invoke<bool>('networkWatchStart') ?? false;
  }

  /// 停止网络变化监听。
  Future<bool> networkWatchStop() async {
    if (!isAndroid) return false;
    return await _invoke<bool>('networkWatchStop') ?? false;
  }

  /// 拉一次当前网络快照（connected / kind / ips / signature）。
  Future<Map<String, dynamic>> networkSnapshot() async {
    if (!isAndroid) return <String, dynamic>{'connected': false, 'kind': 'none'};
    final raw = await _invoke<Map<dynamic, dynamic>>('networkSnapshot');
    if (raw == null) return <String, dynamic>{'connected': false, 'kind': 'none'};
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 取走最近一次网络变化事件（取完即清空）；无事件时返回 null。
  ///
  /// 为什么用轮询而不是 EventChannel：原生 NetworkCallback 在系统线程触发，
  /// 要在那里安全回调 Dart 需要维护 EventChannel 的 sink 生命周期；
  /// 轮询 1.5 秒一次成本极低，且冷启动/切后台都不会丢事件，更稳。
  Future<Map<String, dynamic>?> networkPoll() async {
    if (!isAndroid) return null;
    final raw = await _invoke<Map<dynamic, dynamic>>('networkPoll');
    if (raw == null) return null;
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  // ---------------------------------------------------------- 权限一站式引导

  /// 权限审计：返回全部关键权限状态（notification/nearby/bluetooth/battery...）。
  Future<Map<String, dynamic>> permissionAudit() async {
    if (!isAndroid) {
      return <String, dynamic>{
        'notification': true,
        'nearby': true,
        'bluetooth': true,
        'battery': true,
      };
    }
    final raw = await _invoke<Map<dynamic, dynamic>>('permissionAudit');
    if (raw == null) return <String, dynamic>{};
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 一次性申请全部核心运行时权限。
  Future<bool> requestCorePermissions() async {
    if (!isAndroid) return true;
    return await _invoke<bool>('requestCorePermissions') ?? false;
  }

  /// 跳系统「应用信息」页（权限被永久拒绝时用）。
  Future<bool> openAppSettings() async {
    if (!isAndroid) return false;
    return await _invoke<bool>('openAppSettings') ?? false;
  }

  /// 跳系统「通知设置」页。
  Future<bool> openNotificationSettings() async {
    if (!isAndroid) return false;
    return await _invoke<bool>('openNotificationSettings') ?? false;
  }

  /// 用系统浏览器打开一个 http(s) 地址（v1.8.0，Web 控制台入口用）。
  Future<bool> openUrl(String url) async {
    if (!isAndroid) return false;
    final ok = await _invoke<bool>('openUrl', {'url': url});
    return ok ?? false;
  }

  // ------------------------------------------------------------ 隐藏多任务

  /// 设置是否从最近任务列表隐藏本 App。
  Future<bool> setHideFromRecents(bool hide) async {
    if (!isAndroid) return false;
    return await _invoke<bool>('setHideFromRecents', {'hide': hide}) ?? false;
  }

  /// 读取「隐藏多任务」开关状态。
  Future<bool> getHideFromRecents() async {
    if (!isAndroid) return false;
    return await _invoke<bool>('getHideFromRecents') ?? false;
  }

  // ------------------------------------------------------------ 外部共享目录

  /// 让用户通过 SAF 选一个外部文件夹加入共享，返回该目录下的文件清单。
  Future<List<Map<String, dynamic>>> pickShareDir() async {
    if (!isAndroid) return const [];
    final raw = await _invoke<List<dynamic>>('pickShareDir');
    if (raw == null) return const [];
    return raw
        .whereType<Map>()
        .map((e) => e.map((k, v) => MapEntry(k.toString(), v)))
        .toList(growable: false);
  }

  /// 已授权的外部共享目录（SAF tree URI 列表）。
  Future<List<String>> listExtraSharedDirs() async {
    if (!isAndroid) return const [];
    final raw = await _invoke<List<dynamic>>('listExtraSharedDirs');
    if (raw == null) return const [];
    return raw.map((e) => e.toString()).toList(growable: false);
  }

  /// 清空全部外部共享目录授权。
  Future<bool> clearExtraSharedDirs() async {
    if (!isAndroid) return false;
    return await _invoke<bool>('clearExtraSharedDirs') ?? false;
  }

  /// 打开共享目录（v1.8.0，供 Web 控制台「打开共享目录」按钮用）。
  ///
  /// Android 侧实现：把路径写进剪贴板 + Toast 提示 + 尝试拉起系统文件管理器。
  /// 返回值 true 表示至少完成了「复制路径」这一步，前端不必区分细节。
  Future<bool> openShareDir(String path) async {
    if (!isAndroid) return false;
    final ok = await _invoke<bool>('openShareDir', {'path': path});
    return ok ?? false;
  }

  // ------------------------------------------------------------ 控制中心磁贴

  /// 请求刷新控制中心磁贴状态（服务启停后调用）。
  Future<bool> syncTile() async {
    if (!isAndroid) return false;
    return await _invoke<bool>('syncTile') ?? false;
  }

  /// 更新常驻通知文案（在线台数 / 端口）。
  Future<bool> updateNotification(String text) async {
    if (!isAndroid) return false;
    return await _invoke<bool>('updateNotification', {'text': text}) ?? false;
  }

  /// 消费「通知栏点了退出组网」的一次性请求（v1.14.0）。
  ///
  /// 为什么不直接靠服务停止事件：通知 action 只停原生前台服务，
  /// 而 HTTP/UDP/心跳跑在 Dart isolate 里（UI 引擎存活时不会被销毁）。
  /// 原生侧置 [stopRequested] 标志，这里读即清（幂等），由巡检循环收尾。
  Future<bool> consumeStopRequest() async {
    if (!isAndroid) return false;
    return await _invoke<bool>('consumeStopRequest') ?? false;
  }

  // ------------------------------------------------------ 本机端口清单（v1.12.0）
  /// 读取本机所有监听端口（TCP LISTEN + UDP 绑定）。
  ///
  /// Android 侧走原生 `localPortsSnapshot`：先直读 /proc/net（Android 9- 可行），
  /// 被 SELinux 拒（Android 10+）时经 Shizuku 授权以 shell 身份读。
  /// 非 Android 平台（桌面调试）走 `netstat` 兜底，source 记为 desktop。
  Future<LocalPortsSnapshot> localPortsSnapshot() async {
    if (!isAndroid) {
      final list = await _localPortsFromNetstat();
      return LocalPortsSnapshot(ports: list, source: list.isEmpty ? 'none' : 'desktop');
    }
    final raw = await _invoke<Map<dynamic, dynamic>>('localPortsSnapshot');
    if (raw == null) return LocalPortsSnapshot();
    return LocalPortsSnapshot.fromJson(raw.map((k, v) => MapEntry(k.toString(), v)));
  }

  /// 兼容旧签名（只取清单，不带来源标记）。
  Future<List<LocalPortInfo>> localPorts() async =>
      (await localPortsSnapshot()).ports;

  /// 包名 → 应用图标 PNG 字节（v1.14.0）。
  ///
  /// 为什么按需取而不是随 /api/ports 一起下发：图标每个约 3KB，
  /// 30 个端口就是 90KB，而端口清单每 30 秒刷一次——会把局域网打满。
  /// 这里返回 null 表示拿不到（非 Android / 无该包 / 提取失败），调用方回退占位图标。
  Future<List<int>?> appIcon(String pkg) async {
    if (!isAndroid || pkg.isEmpty) return null;
    try {
      final raw = await _invoke<List<dynamic>>('appIcon', {'pkg': pkg});
      if (raw == null || raw.isEmpty) return null;
      return raw.map((e) => e is int ? e : int.tryParse('$e') ?? 0).toList();
    } catch (_) {
      return null;
    }
  }

  /// Shizuku 当前状态（v1.13.0）：installed / binderAlive / permission / ready / version。
  /// permission: 0 已授权 / 1 未授权 / 2 binder 不在；ready = binder 在且已授权。
  Future<Map<String, dynamic>> shizukuStatus() async {
    if (!isAndroid) return <String, dynamic>{};
    final raw = await _invoke<Map<dynamic, dynamic>>('shizukuStatus');
    if (raw == null) return <String, dynamic>{};
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 弹 Shizuku 授权框（需前台界面；后台引擎恒返回 false）。
  Future<bool> requestShizukuPermission() async {
    if (!isAndroid) return false;
    return await _invoke<bool>('requestShizukuPermission') ?? false;
  }

  /// 桌面兜底：解析 netstat 输出（无 netstat 时返回空表，不抛错）。
  Future<List<LocalPortInfo>> _localPortsFromNetstat() async {
    try {
      final r = Platform.isWindows
          ? await Process.run('netstat', ['-ano', '-p', 'TCP'])
          : await Process.run('sh', ['-c', 'netstat -lntu 2>/dev/null']);
      final text = '${r.stdout}';
      final out = <LocalPortInfo>[];
      final seen = <String>{};
      for (final line in text.split('\n')) {
        final cols = line.trim().split(RegExp(r'\s+'));
        if (cols.length < 4) continue;
        final proto = cols[0].toLowerCase();
        if (!proto.startsWith('tcp') && !proto.startsWith('udp')) continue;
        final local = cols[1];
        final st = cols.length > 3 ? cols[3].toUpperCase() : '';
        if (proto.startsWith('tcp') &&
            st.isNotEmpty &&
            !st.contains('LISTEN') &&
            !st.contains('LISTENING')) {
          continue;
        }
        final i = local.lastIndexOf(':');
        if (i <= 0) continue;
        final port = int.tryParse(local.substring(i + 1));
        if (port == null || port <= 0) continue;
        final addr = local.substring(0, i).replaceAll('[', '').replaceAll(']', '');
        final norm = (addr == '0.0.0.0' || addr == '::' || addr == '*')
            ? '*'
            : addr;
        final key = '$proto:$port:$norm';
        if (!seen.add(key)) continue;
        out.add(LocalPortInfo(
          port: port,
          protocol: proto.startsWith('udp') ? 'udp' : 'tcp',
          localAddr: norm,
          endpoint: '$norm:$port',
        ));
      }
      out.sort((a, b) {
        final c = a.protocol.compareTo(b.protocol);
        return c != 0 ? c : a.port.compareTo(b.port);
      });
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// 是否已安装 Shizuku（用于「adb 授权」引导入口）。
  Future<bool> shizukuInstalled() async {
    if (!isAndroid) return false;
    return await _invoke<bool>('shizukuInstalled') ?? false;
  }

  /// 拉起 Shizuku App 引导授权；未安装返回 false。
  Future<bool> openShizuku() async {
    if (!isAndroid) return false;
    return await _invoke<bool>('openShizuku') ?? false;
  }
}

class PickedFile {
  PickedFile({required this.name, required this.size, required this.path});
  final String name;
  final int size;
  final String path;

  Future<int> readSize() async {
    try {
      return await File(path).length();
    } catch (_) {
      return size;
    }
  }
}

/// 基于 dart:io 的轻量 JSON HTTP 客户端（避免引入 http 依赖，保持零三方包）。
class MiniHttp {
  static Future<Map<String, dynamic>> getJson(
    String url, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..idleTimeout = timeout;
    try {
      final req = await client.getUrl(Uri.parse(url)).timeout(timeout);
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>();
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v));
      }
      throw const FormatException('响应不是 JSON 对象');
    } finally {
      client.close(force: true);
    }
  }

  static Future<List<dynamic>> getJsonList(
    String url, {
    String key = 'files',
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final map = await getJson(url, timeout: timeout);
    final list = map[key];
    return list is List ? list : const [];
  }

  static Future<void> postJson(
    String url,
    Map<String, dynamic> payload, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..idleTimeout = timeout;
    try {
      final bytes = utf8.encode(jsonEncode(payload));
      final req = await client.postUrl(Uri.parse(url)).timeout(timeout);
      req.headers.contentType = ContentType.json;
      req.headers.set('x-qtlink-rev', '1');
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(timeout);
      await resp.drain<void>();
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw HttpException('HTTP ${resp.statusCode}');
      }
    } finally {
      client.close(force: true);
    }
  }
}