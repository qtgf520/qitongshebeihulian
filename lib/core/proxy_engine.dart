import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 单订阅 + 自缓冲的 socket 读取器。
///
/// 为什么必须要它：`await for (chunk in socket)` 每次调用都会新建订阅，
/// 一旦 `break`，本批已到达的剩余字节**直接丢失**——SOCKS5 逐字段读取必踩坑。
/// 这里只订阅一次，读到的字节先进队列，上层按需取，多读的留在缓冲里不丢。
class _BufferedSocket {
  _BufferedSocket(Socket socket) {
    _sub = socket.listen(
      (Uint8List data) {
        if (data.isEmpty) return;
        _buf.add(data);
        _len += data.length;
        _wake();
      },
      onError: (Object _) => _markClosed(),
      onDone: _markClosed,
      cancelOnError: false,
    );
  }

  late final StreamSubscription<Uint8List> _sub;
  final List<Uint8List> _buf = <Uint8List>[];
  int _len = 0;
  bool _closed = false;
  Completer<void>? _waiter;

  void _wake() {
    final w = _waiter;
    _waiter = null;
    if (w != null && !w.isCompleted) w.complete();
  }

  void _markClosed() {
    _closed = true;
    _wake();
  }

  /// 当前已缓冲可用字节数。
  int get buffered => _len;
  bool get isClosed => _closed && _len == 0;

  /// 等待「至少 1 字节」到达或对端关闭。
  ///
  /// [timeout] 为 null 表示无限等待（隧道泵专用：长连接空闲不能被误杀）；
  /// 超时**不**标记关闭，只返回 false，让调用方自行决定放弃与否。
  Future<bool> _waitData({Duration? timeout}) async {
    if (_len > 0) return true;
    if (_closed) return false;
    final c = Completer<void>();
    _waiter = c;
    try {
      if (timeout == null) {
        await c.future;
      } else {
        await c.future.timeout(timeout);
      }
    } catch (_) {}
    if (identical(_waiter, c)) _waiter = null;
    return _len > 0;
  }

  /// 强制中止：唤醒所有等待者并标记关闭（隧道任一端断开时调用）。
  void abort() {
    _closed = true;
    _wake();
  }

  /// 同步取走当前所有已缓冲字节；没有则返回空数组。
  Uint8List takeAvailable() {
    if (_len == 0) return Uint8List(0);
    final out = Uint8List(_len);
    var off = 0;
    for (final c in _buf) {
      out.setRange(off, off + c.length, c);
      off += c.length;
    }
    _buf.clear();
    _len = 0;
    return out;
  }

  /// 读满 [n] 字节（对端关闭时返回已读到的部分，可能为空）。
  ///
  /// [timeout] 用于握手阶段兜底（默认 20 秒），防止半截连接长期占资源。
  Future<Uint8List> read(int n,
      {Duration? timeout = const Duration(seconds: 20)}) async {
    if (n <= 0) return takeAvailable();
    final out = BytesBuilder(copy: true);
    while (out.length < n) {
      if (!await _waitData(timeout: timeout)) break;
      final head = _buf.first;
      final need = n - out.length;
      if (head.length <= need) {
        out.add(head);
        _buf.removeAt(0);
        _len -= head.length;
      } else {
        out.add(Uint8List.sublistView(head, 0, need));
        _buf[0] = Uint8List.sublistView(head, need);
        _len -= need;
      }
    }
    return out.toBytes();
  }

  /// 取一块数据（有多少拿多少，至少等到 1 字节）；对端关闭返回空。
  ///
  /// 隧道泵需传 `timeout: null`——空闲长连接不能被杀。
  Future<Uint8List> readSome(
      {Duration? timeout = const Duration(seconds: 20)}) async {
    if (!await _waitData(timeout: timeout)) return Uint8List(0);
    return takeAvailable();
  }

  Future<void> cancel() async {
    try {
      await _sub.cancel();
    } catch (_) {}
  }
}

/// 网络共享代理引擎（v1.7.0）。
///
/// 把「共享网络」从一句策略变成真能用：被授权的设备连上本机代理端口，
/// 即可借本机网络出口上网。
///
/// 设计要点：
/// - **一个端口讲两种协议**：看首字节——`0x05` 走 SOCKS5，其余按 HTTP 处理
///   （`CONNECT host:port` 隧道 + 普通 HTTP 代理请求）。用户只需填「主机:端口」。
/// - **白名单鉴权前置**：`authorize(remoteIp)` 为 false 立即断链并计数，
///   绝不让未授权设备把本机当免费梯子。
/// - **零第三方依赖**：全部 `dart:io`，不给 APK 增体积。
class ProxyEngine {
  ProxyEngine({
    required this.authorize,
    required this.log,
    this.connectTimeout = const Duration(seconds: 12),
  });

  /// 授权判定：入参对端 IP，返回是否允许走本机出口。
  final bool Function(String remoteIp) authorize;

  /// 日志回调（统一进 App 日志面板）。
  final void Function(String msg) log;

  final Duration connectTimeout;

  ServerSocket? _server;
  int _port = 0;
  int _active = 0;
  int _totalServed = 0;
  int _bytesUp = 0;
  int _bytesDown = 0;
  int _rejected = 0;
  final Set<Socket> _sockets = <Socket>{};
  String? _lastError;

  bool get running => _server != null;
  int get port => _port;
  int get activeConnections => _active;
  int get totalServed => _totalServed;
  int get bytesUp => _bytesUp;
  int get bytesDown => _bytesDown;
  int get rejected => _rejected;
  String? get lastError => _lastError;

  /// 状态快照，供 /api/share 与 UI 展示。
  Map<String, dynamic> snapshot() => <String, dynamic>{
        'running': running,
        'port': _port,
        'active': _active,
        'total': _totalServed,
        'rejected': _rejected,
        'bytesUp': _bytesUp,
        'bytesDown': _bytesDown,
        if (_lastError != null) 'lastError': _lastError,
      };

  /// 启动代理；端口占用时自动 +1..+20 退避（与 HTTP 服务同一套策略）。
  Future<int> start(int port) async {
    await stop();
    for (var p = port; p <= port + 20; p++) {
      try {
        final s =
            await ServerSocket.bind(InternetAddress.anyIPv4, p, shared: true);
        _server = s;
        _port = s.port;
        s.listen(_accept, onError: (Object e) {
          _lastError = '$e';
          log('代理服务异常：$e');
        });
        log('网络共享代理已启动 0.0.0.0:$_port（SOCKS5 / HTTP CONNECT 同端口）');
        return _port;
      } catch (_) {
        // 端口占用，换下一个
      }
    }
    _lastError = '端口全部占用';
    log('代理端口全部占用，网络共享暂不可用');
    return 0;
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    _port = 0;
    if (s != null) {
      try {
        await s.close();
      } catch (_) {}
    }
    for (final c in _sockets.toList(growable: false)) {
      try {
        c.destroy();
      } catch (_) {}
    }
    _sockets.clear();
    _active = 0;
  }

  void _accept(Socket client) {
    final ip = client.remoteAddress.address;
    if (!authorize(ip)) {
      _rejected++;
      log('拒绝未授权设备借用网络：$ip');
      try {
        client.destroy();
      } catch (_) {}
      return;
    }
    _sockets.add(client);
    _active++;
    unawaited(_serve(client, ip).whenComplete(() {
      _sockets.remove(client);
      if (_active > 0) _active--;
      try {
        client.destroy();
      } catch (_) {}
    }));
  }

  Future<void> _serve(Socket client, String ip) async {
    final reader = _BufferedSocket(client);
    try {
      final head = await reader.read(1);
      if (head.isEmpty) return;
      if (head[0] == 0x05) {
        // 注意：VER 字节已在上面消费，_serveSocks5 必须从 NMETHODS 开始读，
        // 不能自己再 read(1) 拿 VER，否则整条握手错位一格。
        await _serveSocks5(client, reader, ip);
      } else {
        await _serveHttp(client, reader, ip, head);
      }
    } catch (e) {
      _lastError = '$e';
      log('代理会话结束：$e');
    } finally {
      await reader.cancel();
    }
  }

  // ------------------------------------------------------------ SOCKS5

  Future<void> _serveSocks5(
      Socket client, _BufferedSocket reader, String ip) async {
    // 1) 方法协商：VER 已由 _serve 读走并判定为 0x05，这里从 NMETHODS 起读。
    final nm = await reader.read(1);
    if (nm.isEmpty) return;
    final methods = await reader.read(nm[0]);
    if (methods.length < nm[0]) return;
    // 只支持「无认证」——授权已在 IP 白名单层完成。
    // 客户端未提供 0x00 时必须回 0xFF（无可接受方法），否则客户端会误以为要发认证子协商。
    var supportNoAuth = false;
    for (final m in methods) {
      if (m == 0x00) supportNoAuth = true;
    }
    if (!supportNoAuth) {
      client.add(<int>[0x05, 0xFF]);
      try {
        await client.flush();
      } catch (_) {}
      return;
    }
    client.add(<int>[0x05, 0x00]);
    await client.flush();

    // 2) 请求：VER CMD RSV ATYP DST.ADDR DST.PORT
    final head = await reader.read(4);
    if (head.length < 4) return;
    final cmd = head[1];
    final atyp = head[3];

    String host;
    if (atyp == 0x01) {
      final b = await reader.read(4);
      if (b.length < 4) return;
      host = '${b[0]}.${b[1]}.${b[2]}.${b[3]}';
    } else if (atyp == 0x03) {
      final lb = await reader.read(1);
      if (lb.isEmpty) return;
      final b = await reader.read(lb[0]);
      if (b.length < lb[0]) return;
      host = utf8.decode(b, allowMalformed: true);
    } else if (atyp == 0x04) {
      final b = await reader.read(16);
      if (b.length < 16) return;
      final parts = <String>[];
      for (var i = 0; i < 16; i += 2) {
        parts.add(((b[i] << 8) | b[i + 1]).toRadixString(16));
      }
      host = parts.join(':');
    } else {
      await _socksReply(client, 0x08); // 地址类型不支持
      return;
    }

    final pb = await reader.read(2);
    if (pb.length < 2) return;
    final port = (pb[0] << 8) | pb[1];

    if (cmd != 0x01) {
      await _socksReply(client, 0x07); // 只支持 CONNECT
      return;
    }

    final remote = await _dial(host, port);
    if (remote == null) {
      await _socksReply(client, 0x05);
      _lastError = '目标不可达 $host:$port';
      log('SOCKS5 目标不可达：$host:$port');
      return;
    }
    await _socksReply(client, 0x00);
    _totalServed++;
    log('SOCKS5 接通 $ip → $host:$port');
    await _pump(client, reader, remote);
  }

  Future<void> _socksReply(Socket client, int code) async {
    // VER REP RSV ATYP(IPv4) BND.ADDR(0.0.0.0) BND.PORT(0)
    client.add(<int>[0x05, code, 0x00, 0x01, 0, 0, 0, 0, 0, 0]);
    try {
      await client.flush();
    } catch (_) {}
  }

  // ------------------------------------------------------- HTTP CONNECT

  Future<void> _serveHttp(
      Socket client, _BufferedSocket reader, String ip, Uint8List first) async {
    // 每个会话独立的 body 缓冲，避免并发串数据。
    final bodySink = BytesBuilder(copy: true);
    final header = await _readHttpHeader(reader, first, bodySink);
    if (header.isEmpty) return;
    final firstLine = header.split('\r\n').first;
    final parts = firstLine.split(' ');
    if (parts.length < 2) {
      await _writeRaw(client, 'HTTP/1.1 400 Bad Request\r\n\r\n');
      return;
    }
    final method = parts[0].toUpperCase();
    final target = parts[1];

    if (method == 'CONNECT') {
      final idx = target.lastIndexOf(':');
      if (idx <= 0) {
        await _writeRaw(client, 'HTTP/1.1 400 Bad Request\r\n\r\n');
        return;
      }
      final host = target.substring(0, idx);
      final port = int.tryParse(target.substring(idx + 1)) ?? 443;
      final remote = await _dial(host, port);
      if (remote == null) {
        await _writeRaw(client, 'HTTP/1.1 502 Bad Gateway\r\n\r\n');
        _lastError = '目标不可达 $host:$port';
        log('CONNECT 目标不可达：$host:$port');
        return;
      }
      await _writeRaw(client, 'HTTP/1.1 200 Connection Established\r\n\r\n');
      _totalServed++;
      log('HTTP CONNECT 隧道 $ip → $host:$port');
      // 必须带 bodySink：客户端常把 TLS ClientHello 与 CONNECT 同批发出，
      // 那部分字节已被 _readHttpHeader 收进 sink，不吐出去就是首包丢失。
      await _pump(client, reader, remote, bodySink);
      return;
    }

    // 普通 HTTP 代理：GET http://host/path
    final uri = Uri.tryParse(target);
    if (uri == null || !uri.hasScheme) {
      await _writeRaw(client, 'HTTP/1.1 400 Bad Request\r\n\r\n');
      return;
    }
    final host = uri.host;
    final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
    final remote = await _dial(host, port);
    if (remote == null) {
      await _writeRaw(client, 'HTTP/1.1 502 Bad Gateway\r\n\r\n');
      return;
    }
    final lines = header.split('\r\n');
    final rest = <String>[];
    for (var i = 1; i < lines.length; i++) {
      final l = lines[i];
      if (l.isEmpty) continue;
      final lower = l.toLowerCase();
      if (lower.startsWith('proxy-connection:') ||
          lower.startsWith('proxy-authorization:')) {
        continue;
      }
      rest.add(l);
    }
    final pathPart =
        (uri.path.isEmpty ? '/' : uri.path) + (uri.hasQuery ? '?${uri.query}' : '');
    final version = parts.length > 2 ? parts[2] : 'HTTP/1.1';
    final rebuilt =
        '${parts[0]} $pathPart $version\r\n${rest.join("\r\n")}\r\n\r\n';
    final body = utf8.encode(rebuilt);
    remote.add(body);
    _bytesUp += body.length;
    _totalServed++;
    log('HTTP 代理 $ip → $host:$port');
    await _pump(client, reader, remote, bodySink);
  }

  Future<String> _readHttpHeader(_BufferedSocket reader, Uint8List first,
      BytesBuilder bodySink) async {
    // 逐字节累积而非反复解码：必须能在「同一批」里精确切出「头」与「头之后的 body」，
    // 否则与 CONNECT 同批到达的 TLS ClientHello 会随局部 buf 一起被丢掉。
    final buf = BytesBuilder(copy: true)..add(first);
    while (buf.length < 64 * 1024) {
      final bytes = buf.toBytes();
      final end = _findHeaderEnd(bytes);
      if (end >= 0) {
        // 头部 = bytes[0, end)，紧随其后的字节一律进 bodySink 先转发，绝不丢。
        final tail = Uint8List.sublistView(bytes, end);
        if (tail.isNotEmpty) bodySink.add(tail);
        final extra = reader.takeAvailable();
        if (extra.isNotEmpty) bodySink.add(extra);
        return latin1.decode(Uint8List.sublistView(bytes, 0, end),
            allowInvalid: true);
      }
      final more = await reader.readSome();
      if (more.isEmpty) break;
      buf.add(more);
    }
    return '';
  }

  /// 找 `\r\n\r\n` 的结束位置（返回其后的下标），没有返回 -1。
  int _findHeaderEnd(Uint8List b) {
    for (var i = 0; i + 3 < b.length; i++) {
      if (b[i] == 0x0D &&
          b[i + 1] == 0x0A &&
          b[i + 2] == 0x0D &&
          b[i + 3] == 0x0A) {
        return i + 4;
      }
    }
    return -1;
  }

  // ------------------------------------------------------------- 公共

  Future<Socket?> _dial(String host, int port) async {
    try {
      return await Socket.connect(host, port, timeout: connectTimeout);
    } catch (_) {
      return null;
    }
  }

  /// 双向泵：任一端结束即整体收尾，并累计上下行字节。
  ///
  /// 关键：reader 缓冲里可能已有多读进来的字节（首包常与握手同批到达），
  /// 必须先吐给 [remote]，否则请求/首包会丢。
  Future<void> _pump(Socket client, _BufferedSocket reader, Socket remote,
      [BytesBuilder? bodySink]) async {
    if (bodySink != null && bodySink.isNotEmpty) {
      final pb = bodySink.takeBytes();
      remote.add(pb);
      _bytesUp += pb.length;
    }
    final pending = reader.takeAvailable();
    if (pending.isNotEmpty) {
      remote.add(pending);
      _bytesUp += pending.length;
    }

    var done = false;
    void finish() {
      if (done) return;
      done = true;
      // 先打断上行协程的空闲等待，否则每条隧道会挂一个 20 秒僵尸 Future。
      reader.abort();
      try {
        remote.destroy();
      } catch (_) {}
      try {
        client.destroy();
      } catch (_) {}
    }

    // 上行：客户端 → 目标（reader 已持有唯一订阅）
    final up = () async {
      while (!done) {
        // 隧道长连接可能长时间无数据，必须无限等待；由 finish() 的 abort 唤醒。
        final chunk = await reader.readSome(timeout: null);
        if (chunk.isEmpty) break;
        _bytesUp += chunk.length;
        remote.add(chunk);
        await remote.flush();
      }
    }()
        .catchError((Object _) {})
        .whenComplete(() {
      try {
        remote.destroy();
      } catch (_) {}
    });

    // 下行：目标 → 客户端
    final down = remote.listen(
      (Uint8List chunk) {
        _bytesDown += chunk.length;
        try {
          client.add(chunk);
        } catch (_) {}
      },
      onError: (Object _) {},
      onDone: () {
        try {
          client.destroy();
        } catch (_) {}
      },
      cancelOnError: true,
    ).asFuture<void>().catchError((Object _) {});

    await Future.any([up, down]);
    finish();
  }

  Future<void> _writeRaw(Socket s, String text) async {
    try {
      s.add(utf8.encode(text));
      await s.flush();
    } catch (_) {}
  }
}