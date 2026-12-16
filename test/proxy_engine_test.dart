import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qtlink/core/proxy_engine.dart';

/// ProxyEngine 单测（v1.7.0 网络共享引擎）。
///
/// 锁死四条底线：
/// 1. 未授权 IP 一律拒绝并计数——安全底线，绝不能变成免费梯子；
/// 2. SOCKS5 握手 + CONNECT 到本地 echo 服务能双向透传；
/// 3. HTTP CONNECT 建隧道能透传，且与 CONNECT 同批到达的字节不丢；
/// 4. 普通 HTTP 代理正确改写为 origin-form 并剥掉 proxy-* 头。
void main() {
  /// 找一个空闲端口（先绑 0 探测再释放，够用且简单）。
  Future<int> freePort() async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final p = s.port;
    await s.close();
    return p;
  }

  final readers = <Reader>[];
  Reader readerOf(Socket s) {
    final r = Reader(s);
    readers.add(r);
    return r;
  }

  tearDown(() async {
    for (final r in readers) {
      await r.close();
    }
    readers.clear();
  });

  /// 起一个 echo 服务（来什么回什么）。
  Future<ServerSocket> startEcho() async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    s.listen((c) {
      c.listen((d) {
        try {
          c.add(d);
          c.flush();
        } catch (_) {}
      }, onError: (Object _) {});
    });
    return s;
  }

  group('ProxyEngine 授权', () {
    test('未授权 IP 被拒绝且 rejected 计数递增', () async {
      final port = await freePort();
      final engine = ProxyEngine(authorize: (_) => false, log: (_) {});
      final bound = await engine.start(port);
      expect(bound, greaterThan(0));
      expect(engine.snapshot()['running'], true);

      final c = await Socket.connect('127.0.0.1', bound);
      try {
        c.add(<int>[0x05, 0x01, 0x00]);
        await c.flush();
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(engine.rejected, greaterThanOrEqualTo(1));
      expect(engine.activeConnections, 0);
      try {
        c.destroy();
      } catch (_) {}
      await engine.stop();
      expect(engine.running, false);
    });

    test('白名单放行 127.0.0.1', () async {
      final echo = await startEcho();
      final port = await freePort();
      final engine =
          ProxyEngine(authorize: (ip) => ip == '127.0.0.1', log: (_) {});
      final bound = await engine.start(port);
      final c = await Socket.connect('127.0.0.1', bound);
      final r = readerOf(c);
      // 完成一次 SOCKS5 握手，证明真的被放行而不是被秒断。
      c.add(<int>[0x05, 0x01, 0x00]);
      await c.flush();
      final neg = await r.read(2);
      expect(neg, <int>[0x05, 0x00]);
      expect(engine.rejected, 0);

      c.destroy();
      await engine.stop();
      await echo.close();
    });
  });

  group('SOCKS5', () {
    test('握手 + CONNECT 到 echo 服务，数据双向透传', () async {
      final echo = await startEcho();
      final port = await freePort();
      final engine = ProxyEngine(authorize: (_) => true, log: (_) {});
      final bound = await engine.start(port);

      final c = await Socket.connect('127.0.0.1', bound);
      final r = readerOf(c);
      c.add(<int>[0x05, 0x01, 0x00]);
      await c.flush();
      expect(await r.read(2), <int>[0x05, 0x00]);

      c.add(<int>[
        0x05,
        0x01,
        0x00,
        0x01,
        127,
        0,
        0,
        1,
        (echo.port >> 8) & 0xFF,
        echo.port & 0xFF,
      ]);
      await c.flush();
      final rep = await r.read(10);
      expect(rep.length, 10);
      expect(rep[0], 0x05);
      expect(rep[1], 0x00, reason: 'REP 必须为 0 成功');

      c.add(utf8.encode('ping'));
      await c.flush();
      final back = await r.read(4);
      expect(utf8.decode(back), 'ping');

      expect(engine.totalServed, greaterThanOrEqualTo(1));
      expect(engine.bytesUp, greaterThanOrEqualTo(4));
      expect(engine.bytesDown, greaterThanOrEqualTo(4));

      c.destroy();
      await engine.stop();
      await echo.close();
    });

    test('域名地址（ATYP=0x03）也能解析并接通', () async {
      final echo = await startEcho();
      final port = await freePort();
      final engine = ProxyEngine(authorize: (_) => true, log: (_) {});
      final bound = await engine.start(port);

      final c = await Socket.connect('127.0.0.1', bound);
      final r = readerOf(c);
      c.add(<int>[0x05, 0x01, 0x00]);
      await c.flush();
      await r.read(2);

      const host = 'localhost';
      c.add(<int>[
        0x05,
        0x01,
        0x00,
        0x03,
        host.length,
        ...utf8.encode(host),
        (echo.port >> 8) & 0xFF,
        echo.port & 0xFF,
      ]);
      await c.flush();
      final rep = await r.read(10);
      expect(rep.length, 10);
      expect(rep[1], 0x00);

      c.destroy();
      await engine.stop();
      await echo.close();
    });

    test('非 CONNECT 命令回 REP=0x07', () async {
      final port = await freePort();
      final engine = ProxyEngine(authorize: (_) => true, log: (_) {});
      final bound = await engine.start(port);

      final c = await Socket.connect('127.0.0.1', bound);
      final r = readerOf(c);
      c.add(<int>[0x05, 0x01, 0x00]);
      await c.flush();
      await r.read(2);
      c.add(<int>[0x05, 0x02, 0x00, 0x01, 127, 0, 0, 1, 0, 80]);
      await c.flush();
      final rep = await r.read(10);
      expect(rep.length, 10);
      expect(rep[1], 0x07);

      c.destroy();
      await engine.stop();
    });

    test('客户端不支持无认证时回 0xFF', () async {
      final port = await freePort();
      final engine = ProxyEngine(authorize: (_) => true, log: (_) {});
      final bound = await engine.start(port);

      final c = await Socket.connect('127.0.0.1', bound);
      final r = readerOf(c);
      c.add(<int>[0x05, 0x01, 0x02]); // 只支持用户名密码
      await c.flush();
      expect(await r.read(2), <int>[0x05, 0xFF]);

      c.destroy();
      await engine.stop();
    });
  });

  group('HTTP 代理', () {
    test('CONNECT 建隧道，且同批到达的首包不丢', () async {
      final echo = await startEcho();
      final port = await freePort();
      final engine = ProxyEngine(authorize: (_) => true, log: (_) {});
      final bound = await engine.start(port);

      final c = await Socket.connect('127.0.0.1', bound);
      final r = readerOf(c);
      // 关键：CONNECT 头与紧随的 payload 一次性写出，模拟 TLS ClientHello 行为。
      final head = 'CONNECT 127.0.0.1:${echo.port} HTTP/1.1\r\n'
          'Host: 127.0.0.1:${echo.port}\r\n\r\n';
      c.add(utf8.encode(head) + utf8.encode('early-bytes'));
      await c.flush();

      final respRaw = await r.read(39);
      expect(latin1.decode(respRaw), contains('200'));

      // 同批的 early-bytes 必须已被转发到 echo 再回送。
      final back = await r.read(11);
      expect(utf8.decode(back), 'early-bytes');

      c.destroy();
      await engine.stop();
      await echo.close();
    });

    test('普通代理请求改写为 origin-form 并剥离 proxy-* 头', () async {
      final received = <String>[];
      final target = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      target.listen((s) {
        s.listen((d) {
          received.add(latin1.decode(d));
          try {
            s.add(utf8.encode(
                'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'));
            s.flush();
          } catch (_) {}
        }, onError: (Object _) {});
      });

      final port = await freePort();
      final engine = ProxyEngine(authorize: (_) => true, log: (_) {});
      final bound = await engine.start(port);

      final c = await Socket.connect('127.0.0.1', bound);
      final r = readerOf(c);
      final req = 'GET http://127.0.0.1:${target.port}/abc?x=1 HTTP/1.1\r\n'
          'Host: 127.0.0.1:${target.port}\r\n'
          'Proxy-Connection: keep-alive\r\n'
          'Proxy-Authorization: Basic zzz\r\n'
          '\r\n';
      c.add(utf8.encode(req));
      await c.flush();

      final resp = latin1
          .decode(await r.read(39, timeout: const Duration(seconds: 8)));
      expect(resp, contains('200'));
      expect(received, isNotEmpty);
      final forwarded = received.join();
      expect(forwarded, contains('GET /abc?x=1 HTTP/1.1'));
      expect(forwarded.toLowerCase(), isNot(contains('proxy-connection')));
      expect(forwarded.toLowerCase(), isNot(contains('proxy-authorization')));

      c.destroy();
      await engine.stop();
      await target.close();
    });

    test('目标不可达时 CONNECT 回 502', () async {
      final port = await freePort();
      final dead = await freePort();
      final engine = ProxyEngine(authorize: (_) => true, log: (_) {});
      final bound = await engine.start(port);

      final c = await Socket.connect('127.0.0.1', bound);
      final r = readerOf(c);
      c.add(utf8.encode('CONNECT 127.0.0.1:$dead HTTP/1.1\r\n\r\n'));
      await c.flush();
      final resp =
          latin1.decode(await r.read(39, timeout: const Duration(seconds: 8)));
      expect(resp, contains('502'));

      c.destroy();
      await engine.stop();
    });
  });

  group('生命周期', () {
    test('start 返回实际端口，stop 后 running=false', () async {
      final port = await freePort();
      final engine = ProxyEngine(authorize: (_) => true, log: (_) {});
      final bound = await engine.start(port);
      expect(bound, greaterThan(0));
      expect(engine.port, bound);
      expect(engine.running, true);
      await engine.stop();
      expect(engine.running, false);
      expect(engine.port, 0);
    });

    test('端口被占用时自动 +1 退避', () async {
      final blocker = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final wanted = blocker.port;
      final engine = ProxyEngine(authorize: (_) => true, log: (_) {});
      final bound = await engine.start(wanted);
      expect(bound, greaterThan(wanted));
      await engine.stop();
      await blocker.close();
    });
  });
}

/// 测试侧读取器：socket 是单订阅流，只能 listen 一次。
class Reader {
  Reader(Socket s) {
    _sub = s.listen(
      (Uint8List d) {
        if (d.isEmpty) return;
        _buf.add(d);
        _len += d.length;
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
    return _len > 0;
  }

  Future<Uint8List> read(int n,
      {Duration timeout = const Duration(seconds: 5)}) async {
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

  Future<void> close() async {
    try {
      await _sub.cancel();
    } catch (_) {}
  }
}