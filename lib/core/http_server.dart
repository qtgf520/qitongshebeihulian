import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'console_page.g.dart';
import 'local_store.dart';
import 'models.dart';
import 'web_page.dart';

/// 本机 HTTP 服务：承载设备信息 API、共享文件收发、Web 预览页。
///
/// 设计要点：
/// - 端口运行时可改（[rebind]），旧服务立即释放，避免端口占用残留。
/// - 上传走原始字节流（非 multipart），对端直接 POST body，简单且对任何客户端友好。
/// - 所有异常都转成 JSON 错误体，绝不让对端拿到裸 500 页面。
class QtHttpServer {
  QtHttpServer({
    required this.identityOf,
    required this.ipListOf,
    required this.peerListOf,
    required this.listFiles,
    required this.filePathOf,
    required this.onIncomingFile,
    this.version = '1.0.0',
    this.shareStateOf,
    this.onSharePolicySet,
    this.throttleOf,
    this.onThrottleSet,
    this.onScanNow,
    this.onOpenShared,
    this.portsOf,
    this.portsSourceOf,
    this.appIconOf,
  });

  static const protocolRev = 1;

  final LocalIdentity Function() identityOf;
  final List<String> Function() ipListOf;
  final List<Peer> Function() peerListOf;
  final Future<List<SharedFile>> Function() listFiles;
  final File Function(String name) filePathOf;

  /// 收到对端上传的文件后回调（name, size）。
  final void Function(String name, int size)? onIncomingFile;

  /// 本机的共享网络状态（供 /api/share 暴露给对方判断「能不能用你的网」）。
  ///
  /// 返回 map：{enabled: bool, count: int}。为 null 时接口按不支持处理。
  final Map<String, dynamic> Function()? shareStateOf;

  /// 对端请求开启/关闭共享（POST /api/share）时的回调。
  ///
  /// 安全设计：**对端不能直接给自己授权**。这个回调只记录「谁在请求」，
  /// 真正的授权必须由本机用户在 UI 上点开关——避免任意设备远程打开你的热点。
  final void Function(String peerId, String peerName, bool wantShared)?
      onSharePolicySet;

  /// 当前传输限速（字节/秒，0=不限速）。供 `/api/throttle` GET 使用。
  final int Function()? throttleOf;

  /// 设置限速（字节/秒）。供 `/api/throttle` POST 使用；返回是否设置成功。
  final bool Function(int bps)? onThrottleSet;

  /// 手动触发一次设备发现（控制台「重新查找」按钮）。
  final Future<void> Function()? onScanNow;

  /// 打开共享目录（控制台「打开」按钮；Android 端为拉起文件管理器）。
  final Future<bool> Function()? onOpenShared;

  /// 本机监听端口清单（v1.12.0）：供 `/api/ports` 与 `/api/info` 对外暴露。
  ///
  /// 用回调而不是直接持有控制器，是为了让 http_server 保持无状态、
  /// 不依赖 Flutter 层的任何类型；回调缺失时按空表返回，契约不缩水。
  final List<LocalPortInfo> Function()? portsOf;

  /// 端口清单来源（v1.13.0）：`direct` / `shizuku` 为「全系统端口」，
  /// `own` 为「未获 Shizuku 授权、只有本应用端口」。对端据此区分
  /// 「对方机器上确实只有这些」和「对方还没授权所以只上报了自己」。
  final String Function()? portsSourceOf;

  /// v1.14.0：包名 → 应用图标 PNG 字节（供 `GET /api/icon?pkg=` 按需取）。
  ///
  /// 为什么不放进 /api/ports 的 JSON：30 个端口 × 每个图标 3KB ≈ 90KB，
  /// 每 30 秒刷新一次会把局域网打满；图标走独立接口 + 客户端内存缓存。
  /// 回调缺失（非 Android / 单元测试）时接口返回 404，契约不缩水。
  final Future<List<int>?> Function(String pkg)? appIconOf;

  final String version;

  HttpServer? _server;
  int _port = 0;
  bool get running => _server != null;
  int get port => _port;

  Future<bool> start(int port) async {
    await stop();
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, port, shared: true);
      _port = _server!.port;
      _server!.listen(_handle, onError: (Object _) {});
      return true;
    } catch (_) {
      _server = null;
      _port = 0;
      return false;
    }
  }

  /// 换端口重启；返回实际生效端口（失败为 0）。
  Future<int> rebind(int port) async {
    final ok = await start(port);
    return ok ? _port : 0;
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    if (s != null) {
      try {
        await s.close(force: true);
      } catch (_) {}
    }
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      req.response.headers.set('x-qtlink-rev', '$protocolRev');
      req.response.headers.set('Access-Control-Allow-Origin', '*');
      req.response.headers.set(
        'Access-Control-Allow-Headers',
        'content-type,x-qtlink-rev,x-qtlink-pin,x-qtlink-total,range,content-range',
      );
      req.response.headers.set(
        'Access-Control-Allow-Methods',
        'GET,POST,OPTIONS',
      );
      req.response.headers.set(
        'Access-Control-Expose-Headers',
        'content-range,content-length,x-qtlink-rev',
      );

      if (req.method == 'OPTIONS') {
        req.response.statusCode = HttpStatus.noContent;
        await req.response.close();
        return;
      }

      final path = req.uri.path;
      switch (path) {
        case '/':
        case '/index.html':
          return await _html(req);
        case '/console':
        case '/console.html':
          return await _console(req);
        case '/api/ping':
          return await _json(req, {'ok': true, 'rev': protocolRev});
        case '/api/info':
          return await _info(req);
        case '/api/files':
          return await _files(req);
        case '/api/download':
          return await _download(req);
        case '/api/upload':
        case '/api/push':
          return await _upload(req);
        case '/api/upload-status':
          return await _uploadStatus(req);
        case '/api/throttle':
          return await _throttle(req);
        case '/api/scan':
          return await _scan(req);
        case '/api/open-shared':
          return await _openShared(req);
        case '/api/share':
          return await _share(req);
        case '/api/peers':
          return await _peers(req);
        case '/api/ports':
          return await _ports(req);
        case '/api/icon':
          return await _appIcon(req);
        default:
          return await _json(req, {'ok': false, 'error': 'not found'}, 404);
      }
    } catch (e) {
      try {
        await _json(req, {'ok': false, 'error': '$e'}, 500);
      } catch (_) {}
    }
  }

  Future<void> _json(HttpRequest req, Object data, [int code = 200]) async {
    final body = utf8.encode(jsonEncode(data));
    req.response.statusCode = code;
    req.response.headers.contentType = ContentType.json;
    req.response.headers.contentLength = body.length;
    req.response.add(body);
    await req.response.close();
  }

  Future<void> _html(HttpRequest req) async {
    final id = identityOf();
    final peers = peerListOf()
        .map((p) => {
              'name': p.name,
              'ip': p.ip,
              'port': p.port,
              'mode': p.mode.label,
            })
        .toList(growable: false);
    final html = buildDevicePageHtml(
      deviceId: id.id,
      deviceName: id.displayName,
      port: _port,
      platform: Platform.operatingSystem,
      ips: ipListOf(),
      version: version,
      peers: peers,
    );
    final body = utf8.encode(html);
    req.response.headers.contentType =
        ContentType('text', 'html', charset: 'utf-8');
    req.response.headers.contentLength = body.length;
    req.response.add(body);
    await req.response.close();
  }

  Future<void> _info(HttpRequest req) {
    final id = identityOf();
    return _json(req, {
      'id': id.id,
      'name': id.displayName,
      'port': _port,
      'platform': Platform.operatingSystem,
      'ips': ipListOf(),
      'version': version,
      'rev': protocolRev,
      'uptime': _uptimeSeconds(),
      'model': id.model,
      'meshIp': id.meshIp,
      // v1.12.0：对端只需一次 /api/info 就能看到本机端口摘要，
      // 不用再额外拉一次 /api/ports；完整清单仍走 /api/ports。
      'ports': _portsPayload(),
      // v1.13.0：清单来源。direct/shizuku 才是完整系统端口表；
      // own 表示只列了本应用自己的服务端口（没拿到 Shizuku 授权）；
      // none/desktop 由桌面端 netstat 产出。对端据此决定是否信任"完整"。
      'portsSource': _portsSource(),
      'portsFull': _portsFull(),
    });
  }
  /// 端口清单来源（v1.13.0）。没有注入回调时按 `unknown` 处理。
  String _portsSource() => portsSourceOf?.call() ?? 'unknown';
  /// 当前清单是否完整系统端口表（v1.13.0）：只有直读或 Shizuku 才算。
  bool _portsFull() {
    final s = _portsSource();
    return s == 'direct' || s == 'shizuku' || s == 'desktop';
  }

  /// 组装端口清单响应体：对端拿到的每个条目都是同一套八字段。
  List<Map<String, dynamic>> _portsPayload() {
    final list = portsOf?.call() ?? const <LocalPortInfo>[];
    return list
        .map((p) => <String, dynamic>{
              'port': p.port,
              'protocol': p.protocol,
              'localAddr': p.localAddr,
              'uid': p.uid,
              'own': p.own,
              'system': p.system,
              'owner': p.owner,
              // v1.14.0：应用显示名（对端展示「哪个 App 在监听」）
              'appName': p.appName,
              'endpoint': p.endpoint,
            })
        .toList(growable: false);
  }

  /// 本机端口清单（v1.12.0）。
  ///
  /// GET 返回 `{ok, count, ports:[...]}`；只船出监听中的 TCP 与已绑定的 UDP，
  /// 不区分回环与对外（调用方用 localAddr 自行判断，`*` = 全接口）。
  Future<void> _ports(HttpRequest req) {
    final ports = _portsPayload();
    return _json(req, {
      'ok': true,
      'count': ports.length,
      // v1.13.0：来源与是否完整，避免对端把降级清单误当全量。
      'source': _portsSource(),
      'full': _portsFull(),
      'ports': ports,
    });
  }

  /// 应用图标（v1.14.0）：`GET /api/icon?pkg=com.foo.bar` → PNG 二进制。
  ///
  /// 安全校验：包名按 Android 规范逐段匹配（字母开头、段间单点分段、段内
  /// `[A-Za-z0-9_]`），长度 ≤ 128；`com..app`、`a/b`、`../../etc/passwd`
  /// 这类畸形/穿越串一律挡掉。未注入回调或取不到图标返回 404 JSON，绝不抛 500。
  /// 长缓存头（`max-age=86400`）让对端拉一次就长期复用。
  static final RegExp _pkgRe =
      RegExp(r'^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)*$');

  Future<void> _appIcon(HttpRequest req) async {
    final pkg = (req.uri.queryParameters['pkg'] ?? '').trim();
    final safe =
        pkg.isNotEmpty && pkg.length <= 128 && _pkgRe.hasMatch(pkg);
    if (!safe || appIconOf == null) {
      return _json(req, {'ok': false, 'error': 'icon unavailable'}, 404);
    }
    List<int>? bytes;
    try {
      bytes = await appIconOf!(pkg);
    } catch (_) {
      bytes = null;
    }
    if (bytes == null || bytes.isEmpty) {
      return _json(req, {'ok': false, 'error': 'icon not found'}, 404);
    }
    req.response.statusCode = 200;
    req.response.headers.set('Content-Type', 'image/png');
    req.response.headers.set('Cache-Control', 'public, max-age=86400');
    req.response.headers.contentLength = bytes.length;
    req.response.add(bytes);
    await req.response.close();
  }

  /// 内置 Web 控制台（v1.8.0）。
  ///
  /// 直接把桌面端同一份 `ui/index.html` 输出出去（见 console_page.g.dart），
  /// 保证手机端与电脑端控制台永远长得一样、改一处两端同时生效。
  /// 根路径 `/` 仍保留原来的轻量设备页，避免老链接失效。
  Future<void> _console(HttpRequest req) async {
    final body = utf8.encode(qtConsoleHtml);
    req.response.headers.contentType =
        ContentType('text', 'html', charset: 'utf-8');
    req.response.headers.set('Cache-Control', 'no-store');
    req.response.headers.contentLength = body.length;
    req.response.add(body);
    await req.response.close();
  }

  /// 传输限速读写（v1.8.0，与桌面端 `/api/throttle` 同契约）。
  ///
  /// GET 返回 `{ok, bytesPerSecond}`；POST 支持 `?bps=N` 或 JSON body
  /// `{"bytesPerSecond":N}`，语义一致：0 表示不限速。
  Future<void> _throttle(HttpRequest req) async {
    if (req.method == 'GET') {
      return _json(req, {
        'ok': true,
        'bytesPerSecond': throttleOf?.call() ?? 0,
      });
    }
    if (req.method != 'POST') {
      return _json(req, {'ok': false, 'error': 'method not allowed'}, 405);
    }
    var bps = int.tryParse(req.uri.queryParameters['bps'] ?? '') ?? -1;
    if (bps < 0) {
      try {
        final raw = await utf8.decoder.bind(req).join();
        if (raw.trim().isNotEmpty) {
          final d = jsonDecode(raw);
          if (d is Map && d['bytesPerSecond'] is num) {
            bps = (d['bytesPerSecond'] as num).toInt();
          }
        }
      } catch (_) {}
    }
    if (bps < 0) {
      return _json(req, {'ok': false, 'error': 'invalid bps'}, 400);
    }
    final ok = onThrottleSet?.call(bps) ?? false;
    if (!ok) {
      return _json(req, {'ok': false, 'error': 'not supported'}, 501);
    }
    return _json(req, {'ok': true, 'bytesPerSecond': bps});
  }

  /// 手动触发一次设备发现（控制台「重新查找」）。
  Future<void> _scan(HttpRequest req) async {
    if (req.method != 'POST') {
      return _json(req, {'ok': false, 'error': 'method not allowed'}, 405);
    }
    final f = onScanNow;
    if (f == null) {
      return _json(req, {'ok': false, 'error': 'not supported'}, 501);
    }
    // 不阻塞响应：扫描可能要几秒，控制台点完按钮还会自己轮询设备列表。
    unawaited(f());
    return _json(req, {'ok': true});
  }

  /// 打开共享目录（Android 端拉起系统文件管理器）。
  Future<void> _openShared(HttpRequest req) async {
    if (req.method != 'POST') {
      return _json(req, {'ok': false, 'error': 'method not allowed'}, 405);
    }
    final f = onOpenShared;
    if (f == null) {
      return _json(req, {'ok': false, 'error': 'not supported'}, 501);
    }
    final ok = await f();
    return _json(req, {'ok': ok});
  }

  Future<void> _peers(HttpRequest req) {
    return _json(req, {
      'peers': peerListOf()
          .map((p) => {
                'id': p.id,
                'name': p.name,
                'ip': p.ip,
                'port': p.port,
                'mode': p.mode.wire,
                'platform': p.platform,
                'model': p.model,
                'meshIp': p.meshIp,
                'online': p.online,
                'rtt': p.lastRttMs,
              })
          .toList(growable: false),
    });
  }

  Future<void> _files(HttpRequest req) async {
    final files = await listFiles();
    return _json(req, {
      'files': files
          .map((f) => {
                'name': f.name,
                'size': f.size,
                'modified': f.modified.millisecondsSinceEpoch,
              })
          .toList(growable: false),
    });
  }

  Future<void> _download(HttpRequest req) async {
    final name = req.uri.queryParameters['name'] ?? '';
    if (name.trim().isEmpty) {
      return await _json(req, {'ok': false, 'error': 'missing name'}, 400);
    }
    final f = filePathOf(name);
    if (!await f.exists()) {
      return await _json(req, {'ok': false, 'error': 'file not found'}, 404);
    }
    final stat = await f.stat();
    final total = stat.size;
    final baseName = _baseName(f.path);
    req.response.headers.set(
      'Content-Disposition',
      'attachment; filename*=UTF-8\'\'${Uri.encodeComponent(baseName)}',
    );
    req.response.headers.set('Accept-Ranges', 'bytes');

    // Range 断点下载：对端可用 `Range: bytes=<起>-` 拿剩余部分。
    // 只支持单段、开放结尾的范围，够断点续传用且实现简单不易出错。
    final rangeRaw = req.headers.value(HttpHeaders.rangeHeader);
    var start = 0;
    var end = total - 1;
    var partial = false;
    if (rangeRaw != null && rangeRaw.startsWith('bytes=') && total > 0) {
      final spec = rangeRaw.substring(6).split(',').first.trim();
      final dash = spec.indexOf('-');
      if (dash >= 0) {
        final s = int.tryParse(spec.substring(0, dash));
        final eRaw = spec.substring(dash + 1).trim();
        final e = eRaw.isEmpty ? null : int.tryParse(eRaw);
        if (s != null && s >= 0 && s < total) {
          start = s;
          end = (e == null || e >= total) ? total - 1 : e;
          if (end >= start) partial = true;
        }
      }
      if (partial == false && start == 0 && total >= 0) {
        // 范围不合法（如起点越界）：按协议返回 416 并给出实际长度。
        req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        req.response.headers.set('Content-Range', 'bytes */$total');
        await req.response.close();
        return;
      }
    }

    final length = end - start + 1;
    req.response.statusCode =
        partial ? HttpStatus.partialContent : HttpStatus.ok;
    req.response.headers.contentType = ContentType.binary;
    req.response.headers.contentLength = length;
    if (partial) {
      req.response.headers.set('Content-Range', 'bytes $start-$end/$total');
    }
    if (length <= 0) {
      await req.response.close();
      return;
    }
    await req.response.addStream(f.openRead(start, end + 1));
    await req.response.close();
  }

  Future<void> _upload(HttpRequest req) async {
    final rawName = req.uri.queryParameters['name'] ?? '';
    if (rawName.trim().isEmpty) {
      return _json(req, {'ok': false, 'error': 'missing name'}, 400);
    }
    final dir = filePathOf('__x__').parent;
    if (!await dir.exists()) await dir.create(recursive: true);

    final safe = LocalStore.sanitizeName(rawName);

    // 续传：offset>0 时追加到同名 .part，续传文件必须用「确定性文件名」，
    // 否则重名序号会在两次请求之间漂移。
    final offsetRaw = int.tryParse(req.uri.queryParameters['offset'] ?? '') ?? 0;
    final partPath = '${dir.path}/$safe.part';
    final tmp = File(partPath);

    var written = offsetRaw;
    IOSink sink;
    try {
      if (offsetRaw > 0) {
        // 越权防护：续传起点不得超过现有 .part 大小，防止伪造 offset 撑出黑洞文件。
        final partLen = (await tmp.exists()) ? (await tmp.stat()).size : 0;
        if (offsetRaw > partLen) {
          return await _json(req, {
            'ok': false,
            'error': 'offset beyond part size',
            'size': partLen,
          }, 409);
        }
        // 若 .part 比 offset 长（对端回退），先截到 offset 再开写，保证字节一致。
        if (partLen > offsetRaw) {
          final raf = await tmp.open(mode: FileMode.writeOnlyAppend);
          await raf.truncate(offsetRaw);
          await raf.close();
        }
        written = offsetRaw;
        sink = tmp.openWrite(mode: FileMode.append);
      } else {
        written = 0;
        sink = tmp.openWrite();
      }
    } catch (e) {
      return _json(req, {'ok': false, 'error': '$e'}, 500);
    }

    // 分片续传统一约定：客户端通过 x-qtlink-total 告知文件总字节数，
    // 未收满时保留 .part 并返回 partial:true；收满才原子改名落盘。
    // 不带该头 = 老客户端整包直传，行为完全不变（向后兼容）。
    final totalRaw =
        int.tryParse(req.headers.value('x-qtlink-total') ?? '') ?? -1;

    try {
      await for (final chunk in req) {
        sink.add(chunk);
        written += chunk.length;
      }
      await sink.flush();
      await sink.close();

      // 还没收满：保留 .part，等对端继续续传。
      if (totalRaw > 0 && written < totalRaw) {
        return await _json(req, {
          'ok': true,
          'partial': true,
          'size': written,
          'total': totalRaw,
          'name': safe,
        });
      }

      // 落盘改名时才处理重名：先找未被占用的最终名。
      var target = File('${dir.path}/$safe');
      if (await target.exists()) {
        final dot = safe.lastIndexOf('.');
        final stem = dot > 0 ? safe.substring(0, dot) : safe;
        final ext = dot > 0 ? safe.substring(dot) : '';
        for (var i = 1; i < 1000; i++) {
          target = File('${dir.path}/$stem ($i)$ext');
          if (!await target.exists()) break;
        }
      }
      await tmp.rename(target.path);
      onIncomingFile?.call(_baseName(target.path), written);
      return await _json(req, {
        'ok': true,
        'partial': false,
        'name': _baseName(target.path),
        'size': written,
      });
    } catch (e) {
      try {
        await sink.close();
      } catch (_) {}
      // 关键：无论 offset 是否为 0，失败都保留 .part —— 这正是断点续传的基础。
      // 残留清理交给「超过 24 小时的 .part 自动清除」策略，不在失败路径删。
      return _json(req, {'ok': false, 'error': '$e', 'size': written}, 500);
    }
  }

  /// 续传状态查询：对端先问「这个文件传到多少字节了」，再决定从哪开始续传。
  ///
  /// 返回：
  /// - `exists`：`.part` 临时文件是否存在（存在即可续传）
  /// - `size`：已接收字节数（0 表示从头）
  /// - `finalized`：目标文件是否已完整存在（已传完，无需重传）
  /// - `target`：最终落盘文件名（可能因重名被加了序号）
  Future<void> _uploadStatus(HttpRequest req) async {
    final rawName = req.uri.queryParameters['name'] ?? '';
    if (rawName.trim().isEmpty) {
      return _json(req, {'ok': false, 'error': 'missing name'}, 400);
    }
    final dir = filePathOf('__x__').parent;
    final safe = LocalStore.sanitizeName(rawName);
    final finalFile = File('${dir.path}/$safe');
    final partFile = File('${dir.path}/$safe.part');
    final partExists = await partFile.exists();
    final partSize = partExists ? (await partFile.stat()).size : 0;
    return _json(req, {
      'ok': true,
      'exists': partExists,
      'size': partSize,
      'finalized': await finalFile.exists(),
      'target': safe,
    });
  }

  /// 共享网络状态查询 / 请求（v1.6.0）。
  ///
  /// GET 返回本机当前是否在对外共享、授权了几台设备；
  /// POST 是**对端发起的请求**，只记录意图并向本机用户提示，
  /// 绝不直接授权——远程设备不能自己打开你的网络出口。
  Future<void> _share(HttpRequest req) async {
    if (req.method == 'GET') {
      final st = shareStateOf?.call() ??
          <String, dynamic>{'enabled': false, 'count': 0, 'peers': const []};
      return _json(req, {
        'ok': true,
        'enabled': false,
        'count': 0,
        'peers': const <Map<String, dynamic>>[],
        // proxy 占位必须给全：Windows 端同样字段，任何一端未注入回调时
        // 契约也不能缩水，否则消费方（Web 控制台/脚本）会拿到半截结构。
        'proxy': const <String, dynamic>{
          'running': false,
          'port': 0,
          'active': 0,
          'total': 0,
          'rejected': 0,
          'bytesUp': 0,
          'bytesDown': 0,
        },
        ...st,
      });
    }
    // POST：读取请求体（容错，客户端可能不带 body）
    var body = <String, dynamic>{};
    try {
      final raw = await utf8.decoder.bind(req).join();
      if (raw.trim().isNotEmpty) {
        final d = jsonDecode(raw);
        if (d is Map) body = d.map((k, v) => MapEntry(k.toString(), v));
      }
    } catch (_) {}
    final peerId = (body['peerId'] ?? req.uri.queryParameters['peerId'] ?? '')
        .toString()
        .trim();
    final peerName =
        (body['peerName'] ?? req.uri.queryParameters['peerName'] ?? '')
            .toString()
            .trim();
    final want =
        body['want'] == true || req.uri.queryParameters['want'] == '1';
    if (peerId.isEmpty) {
      return _json(req, {'ok': false, 'error': 'missing peerId'}, 400);
    }
    onSharePolicySet?.call(peerId, peerName, want);
    return _json(req, {
      'ok': true,
      'pending': true,
      'message': '请求已送达，需要本机用户确认',
    });
  }

  static String _baseName(String path) {
    final i = path.lastIndexOf(Platform.pathSeparator);
    return i >= 0 ? path.substring(i + 1) : path;
  }

  static final DateTime _bootAt = DateTime.now();
  int _uptimeSeconds() => DateTime.now().difference(_bootAt).inSeconds;
}
