import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
  });

  static const protocolRev = 1;

  final LocalIdentity Function() identityOf;
  final List<String> Function() ipListOf;
  final List<Peer> Function() peerListOf;
  final Future<List<SharedFile>> Function() listFiles;
  final File Function(String name) filePathOf;

  /// 收到对端上传的文件后回调（name, size）。
  final void Function(String name, int size)? onIncomingFile;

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
        'content-type,x-qtlink-rev',
      );
      req.response.headers.set(
        'Access-Control-Allow-Methods',
        'GET,POST,OPTIONS',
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
        case '/api/peers':
          return await _peers(req);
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
    });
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
    req.response.statusCode = HttpStatus.ok;
    req.response.headers.contentType = ContentType.binary;
    req.response.headers.contentLength = stat.size;
    req.response.headers.set(
      'Content-Disposition',
      'attachment; filename*=UTF-8\'\'${Uri.encodeComponent(_baseName(f.path))}',
    );
    await req.response.addStream(f.openRead());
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
    // 先写临时文件，成功后原子改名，避免半截文件污染列表。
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
    final tmp = File('${target.path}.part');
    final sink = tmp.openWrite();
    var written = 0;
    try {
      await for (final chunk in req) {
        sink.add(chunk);
        written += chunk.length;
      }
      await sink.flush();
      await sink.close();
      await tmp.rename(target.path);
      onIncomingFile?.call(_baseName(target.path), written);
      return await _json(req, {
        'ok': true,
        'name': _baseName(target.path),
        'size': written,
      });
    } catch (e) {
      try {
        await sink.close();
      } catch (_) {}
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      return _json(req, {'ok': false, 'error': '$e'}, 500);
    }
  }

  static String _baseName(String path) {
    final i = path.lastIndexOf(Platform.pathSeparator);
    return i >= 0 ? path.substring(i + 1) : path;
  }

  static final DateTime _bootAt = DateTime.now();
  int _uptimeSeconds() => DateTime.now().difference(_bootAt).inSeconds;
}
