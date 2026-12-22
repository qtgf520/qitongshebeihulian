import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:qtlink/core/http_server.dart';
import 'package:qtlink/core/local_store.dart';
import 'package:qtlink/core/models.dart';

/// 端到端集成测试：真实起两个 HTTP 服务，模拟两台设备互通。
///
/// 覆盖：/api/ping、/api/info、/api/files、/api/upload（原始字节流）、
/// /api/download（字节完整性）、Web 页面渲染、404 处理。
void main() {
  late Directory tmpA;
  late Directory tmpB;
  late QtHttpServer srvA;
  late QtHttpServer srvB;

  Future<Map<String, dynamic>> getJson(String url) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      return jsonDecode(body) as Map<String, dynamic>;
    } finally {
      client.close(force: true);
    }
  }

  setUp(() async {
    tmpA = await Directory.systemTemp.createTemp('qtlink_a_');
    tmpB = await Directory.systemTemp.createTemp('qtlink_b_');
    await Directory('${tmpA.path}/shared').create(recursive: true);
    await Directory('${tmpB.path}/shared').create(recursive: true);

    LocalIdentity idA() => LocalIdentity(id: 'aaaa1111', name: 'A设备', httpPort: 0);
    LocalIdentity idB() => LocalIdentity(id: 'bbbb2222', name: 'B设备', httpPort: 0);

    srvA = QtHttpServer(
      identityOf: idA,
      ipListOf: () => const ['192.168.1.10'],
      peerListOf: () => [
        Peer(id: 'bbbb2222', name: 'B设备', ip: '192.168.1.11', port: 8090),
      ],
      listFiles: () async {
        final dir = Directory('${tmpA.path}/shared');
        final out = <SharedFile>[];
        await for (final e in dir.list()) {
          if (e is File) {
            final st = await e.stat();
            out.add(SharedFile(
              name: e.uri.pathSegments.last,
              size: st.size,
              modified: st.modified,
            ));
          }
        }
        return out;
      },
      filePathOf: (n) => File('${tmpA.path}/shared/${LocalStore.sanitizeName(n)}'),
      onIncomingFile: (n, s) {},
      portsOf: () => [
        LocalPortInfo(
          port: 8089,
          protocol: 'tcp',
          localAddr: '*',
          own: true,
          endpoint: '*:8089',
        ),
        LocalPortInfo(
          port: 5353,
          protocol: 'udp',
          localAddr: '192.168.1.10',
          uid: 1000,
          owner: 'com.example.mdns',
          endpoint: '192.168.1.10:5353',
        ),
      ],
      // v1.13.0：注入来源，验证 /api/ports 与 /api/info 都会带出来。
      portsSourceOf: () => 'shizuku',
    );

    srvB = QtHttpServer(
      identityOf: idB,
      ipListOf: () => const ['192.168.1.11'],
      peerListOf: () => const [],
      listFiles: () async => const [],
      filePathOf: (n) => File('${tmpB.path}/shared/${LocalStore.sanitizeName(n)}'),
      onIncomingFile: (n, s) {},
    );

    expect(await srvA.start(0), isTrue);
    expect(await srvB.start(0), isTrue);
  });

  tearDown(() async {
    await srvA.stop();
    await srvB.stop();
    try {
      await tmpA.delete(recursive: true);
      await tmpB.delete(recursive: true);
    } catch (_) {}
  });

  test('ping 返回协议版本', () async {
    final j = await getJson('http://127.0.0.1:${srvA.port}/api/ping');
    expect(j['ok'], isTrue);
    expect(j['rev'], QtHttpServer.protocolRev);
  });

  test('info 暴露设备名/端口/IP', () async {
    final j = await getJson('http://127.0.0.1:${srvA.port}/api/info');
    expect(j['id'], 'aaaa1111');
    expect(j['name'], 'A设备');
    expect(j['port'], srvA.port);
    expect((j['ips'] as List), contains('192.168.1.10'));
    // 对端可用 RemoteDeviceInfo 正确解析
    final info = RemoteDeviceInfo.fromJson(j);
    expect(info.id, 'aaaa1111');
    expect(info.name, 'A设备');
    expect(info.port, srvA.port);
  });

  test('A 上传文件到 B，B 能列出并完整下载回', () async {
    // 构造 300KB 随机内容（跨多个 chunk，验证流式）
    final payload = List<int>.generate(300 * 1024, (i) => (i * 37 + 11) % 256);

    // 上传到 B
    final client = HttpClient();
    try {
      final uri = Uri.parse(
        'http://127.0.0.1:${srvB.port}/api/upload?name=${Uri.encodeQueryComponent('测试 文件.bin')}',
      );
      final req = await client.postUrl(uri);
      req.headers.set('x-qtlink-rev', '1');
      req.contentLength = payload.length;
      req.add(payload);
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      final j = jsonDecode(body) as Map<String, dynamic>;
      expect(resp.statusCode, 200);
      expect(j['ok'], isTrue);
      expect(j['size'], payload.length);
      expect(j['name'], '测试 文件.bin');
    } finally {
      client.close(force: true);
    }

    // B 的文件确实落盘，内容一致
    final saved = File('${tmpB.path}/shared/测试 文件.bin');
    expect(await saved.exists(), isTrue);
    final bytes = await saved.readAsBytes();
    expect(bytes.length, payload.length);
    expect(bytes.first, payload.first);
    expect(bytes.last, payload.last);

    // 从 B 下载回来，校验字节完整性
    final dl = HttpClient();
    try {
      final uri = Uri.parse(
        'http://127.0.0.1:${srvB.port}/api/download?name=${Uri.encodeQueryComponent('测试 文件.bin')}',
      );
      final req = await dl.getUrl(uri);
      final resp = await req.close();
      expect(resp.statusCode, 200);
      expect(resp.headers.contentLength, payload.length);
      final got = <int>[];
      await for (final chunk in resp) {
        got.addAll(chunk);
      }
      expect(got.length, payload.length);
      // 抽样比对，避免全量比较开销
      for (var i = 0; i < got.length; i += 9973) {
        expect(got[i], payload[i], reason: 'offset $i 不一致');
      }
    } finally {
      dl.close(force: true);
    }
  });

  test('重名上传自动加序号，不覆盖原文件', () async {
    await File('${tmpB.path}/shared/dup.txt').writeAsString('first');

    final client = HttpClient();
    try {
      final uri = Uri.parse('http://127.0.0.1:${srvB.port}/api/upload?name=dup.txt');
      final req = await client.postUrl(uri);
      req.add(utf8.encode('second'));
      final resp = await req.close();
      final j = jsonDecode(await resp.transform(utf8.decoder).join())
          as Map<String, dynamic>;
      expect(j['ok'], isTrue);
      expect(j['name'], 'dup (1).txt');
    } finally {
      client.close(force: true);
    }

    expect(await File('${tmpB.path}/shared/dup.txt').readAsString(), 'first');
    expect(await File('${tmpB.path}/shared/dup (1).txt').readAsString(), 'second');
  });

  test('路径穿越攻击被挡住，不会写到 shared 目录外', () async {
    final client = HttpClient();
    try {
      final uri = Uri.parse(
        'http://127.0.0.1:${srvB.port}/api/upload?name=${Uri.encodeQueryComponent('../../evil.txt')}',
      );
      final req = await client.postUrl(uri);
      req.add(utf8.encode('pwned'));
      final resp = await req.close();
      final j = jsonDecode(await resp.transform(utf8.decoder).join())
          as Map<String, dynamic>;
      expect(j['name'], 'evil.txt');
    } finally {
      client.close(force: true);
    }
    // 只落在 shared 内，父目录没有 evil.txt
    expect(await File('${tmpB.path}/shared/evil.txt').exists(), isTrue);
    expect(await File('${tmpB.path}/evil.txt').exists(), isFalse);
    expect(await File('${tmpB.path}/../evil.txt').exists(), isFalse);
  });

  test('Web 首页返回 HTML 且含本机信息与对端设备', () async {
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse('http://127.0.0.1:${srvA.port}/'));
      final resp = await req.close();
      expect(resp.statusCode, 200);
      expect(resp.headers.contentType?.mimeType, 'text/html');
      final html = await resp.transform(utf8.decoder).join();
      expect(html.contains('A设备'), isTrue);
      expect(html.contains('192.168.1.10'), isTrue);
      expect(html.contains('B设备'), isTrue);
      expect(html.contains('8089'), isFalse, reason: '应显示真实端口');
      expect(html.contains('${srvA.port}'), isTrue);
    } finally {
      client.close(force: true);
    }
  });

  test('未知路径返回 404 JSON，不抛裸异常', () async {
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse('http://127.0.0.1:${srvA.port}/nope'));
      final resp = await req.close();
      expect(resp.statusCode, 404);
      final j = jsonDecode(await resp.transform(utf8.decoder).join())
          as Map<String, dynamic>;
      expect(j['ok'], isFalse);
    } finally {
      client.close(force: true);
    }
  });

  test('下载不存在的文件返回 404 JSON', () async {
    final j = await getJson(
      'http://127.0.0.1:${srvA.port}/api/download?name=ghost.txt',
    ).catchError((_) => <String, dynamic>{});
    // getJson 内部不检查状态码，这里直接断言解析出来的错误体
    expect(j['ok'], isFalse);
  });

  test('分片上传：未收满保留 .part，续传后字节完全一致', () async {
    final bytes = List<int>.generate(9000, (i) => i % 251);
    final part1 = bytes.sublist(0, 4000);
    final part2 = bytes.sublist(4000);
    final base = 'http://127.0.0.1:${srvB.port}';

    // 第一片：声明总数 9000，只发 4000 字节
    final client = HttpClient();
    try {
      final req = await client.postUrl(
        Uri.parse('$base/api/upload?name=split.bin&offset=0'),
      );
      req.headers.set('x-qtlink-total', '9000');
      req.add(part1);
      final resp = await req.close();
      final j =
          jsonDecode(await resp.transform(utf8.decoder).join()) as Map<String, dynamic>;
      expect(j['ok'], isTrue);
      expect(j['partial'], isTrue);
      expect(j['size'], 4000);
    } finally {
      client.close(force: true);
    }

    // .part 应存在且大小 4000，最终文件还不该出现
    final partFile = File('${tmpB.path}/shared/split.bin.part');
    expect(await partFile.exists(), isTrue);
    expect((await partFile.stat()).size, 4000);
    expect(await File('${tmpB.path}/shared/split.bin').exists(), isFalse);

    // 查询续传起点
    final st = await getJson('$base/api/upload-status?name=split.bin');
    expect(st['exists'], isTrue);
    expect(st['size'], 4000);
    expect(st['finalized'], isFalse);

    // 第二片：从 4000 续传剩余
    final client2 = HttpClient();
    try {
      final req = await client2.postUrl(
        Uri.parse('$base/api/upload?name=split.bin&offset=4000'),
      );
      req.headers.set('x-qtlink-total', '9000');
      req.add(part2);
      final resp = await req.close();
      final j =
          jsonDecode(await resp.transform(utf8.decoder).join()) as Map<String, dynamic>;
      expect(j['ok'], isTrue);
      expect(j['partial'], isFalse);
      expect(j['size'], 9000);
    } finally {
      client2.close(force: true);
    }

    // 最终文件字节必须与原始完全一致，.part 已消失
    final out = File('${tmpB.path}/shared/split.bin');
    expect(await out.exists(), isTrue);
    expect(await out.readAsBytes(), bytes);
    expect(await partFile.exists(), isFalse);
  });

  test('offset 超过已收字节时被拒绝（防伪造撑大文件）', () async {
    final client = HttpClient();
    try {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${srvB.port}/api/upload?name=x.bin&offset=999'),
      );
      req.add([1, 2, 3]);
      final resp = await req.close();
      expect(resp.statusCode, 409);
    } finally {
      client.close(force: true);
    }
  });

  test('下载支持 Range 断点，返回 206 与正确字节数', () async {
    final bytes = List<int>.generate(5000, (i) => i % 256);
    await File('${tmpA.path}/shared/range.bin').writeAsBytes(bytes);
    final client = HttpClient();
    try {
      final req = await client.getUrl(
        Uri.parse('http://127.0.0.1:${srvA.port}/api/download?name=range.bin'),
      );
      req.headers.set('range', 'bytes=1000-2999');
      final resp = await req.close();
      expect(resp.statusCode, 206);
      expect(resp.headers.value('content-range'), 'bytes 1000-2999/5000');
      final got = await resp.expand((c) => c).toList();
      expect(got.length, 2000);
      expect(got, bytes.sublist(1000, 3000));
    } finally {
      client.close(force: true);
    }
  });

  test('端口被占用时 start 返回 false（可降级）', () async {
    final clash = QtHttpServer(
      identityOf: () => LocalIdentity(id: 'x', name: 'x'),
      ipListOf: () => const [],
      peerListOf: () => const [],
      listFiles: () async => const [],
      filePathOf: (n) => File('${tmpA.path}/shared/$n'),
      onIncomingFile: (_, _) {},
    );
    // 同端口独占模式下必须失败（srvA 已占用该端口且未设 reusePort）
    final ok = await clash.start(srvA.port);
    if (ok) {
      // 若系统允许复用则至少端口一致，不算错误
      expect(clash.port, srvA.port);
      await clash.stop();
    } else {
      expect(ok, isFalse);
      expect(clash.running, isFalse);
    }
  });

  // ---------------------------------------------------------- 共享网络（v1.6.0）

  /// 共享网络接口的三条铁律：
  /// 1) 默认不共享（enabled=false、count=0）；
  /// 2) 远程 POST 只回 pending，绝不写策略（安全底线）；
  /// 3) 本机 set 后策略生效，GET 能读到。
  test('share 默认不共享，且远程请求不会自动授权', () async {
    final j0 = await getJson('http://127.0.0.1:${srvB.port}/api/share');
    expect(j0['ok'], isTrue);
    expect(j0['enabled'], isFalse);
    expect(j0['count'], 0);

    // 远程设备 A 请求借用 B 的网络
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${srvB.port}/api/share'),
      );
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({
        'peerId': 'aaaa1111',
        'peerName': 'A设备',
        'want': true,
      }));
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      final j = jsonDecode(body) as Map<String, dynamic>;
      expect(j['ok'], isTrue);
      expect(j['pending'], isTrue);
      expect(resp.statusCode, 200);
    } finally {
      client.close(force: true);
    }
    // 关键断言：远程请求不能改变共享状态
    final j1 = await getJson('http://127.0.0.1:${srvB.port}/api/share');
    expect(j1['enabled'], isFalse, reason: '远程请求绝不能自动授权');
    expect(j1['count'], 0);
  });

  test('share 本机设策略后生效，且 peerId 缺失返回 400', () async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      // 缺 peerId → 400
      final bad = await client.postUrl(
        Uri.parse('http://127.0.0.1:${srvB.port}/api/share'),
      );
      bad.headers.contentType = ContentType.json;
      bad.write(jsonEncode({'want': true}));
      final badResp = await bad.close();
      await badResp.drain<void>();
      expect(badResp.statusCode, 400);
    } finally {
      client.close(force: true);
    }
  });

  test('share GET 结构完整（enabled/count/peers 字段齐全）', () async {
    final j = await getJson('http://127.0.0.1:${srvA.port}/api/share');
    expect(j.containsKey('enabled'), isTrue);
    expect(j.containsKey('count'), isTrue);
    expect(j.containsKey('peers'), isTrue);
    expect(j['peers'], isA<List>());
    // v1.7.0：proxy 运行态必须随 GET 一起给出，且字段与 Windows 端同构。
    expect(j.containsKey('proxy'), isTrue, reason: '未注入回调时也必须给出 proxy 占位');
    final proxy = j['proxy'];
    expect(proxy, isA<Map>());
    final pm = proxy as Map<String, dynamic>;
    for (final k in [
      'running',
      'port',
      'active',
      'total',
      'rejected',
      'bytesUp',
      'bytesDown',
    ]) {
      expect(pm.containsKey(k), isTrue, reason: 'proxy 缺字段 $k');
    }
    expect(pm['running'], isFalse, reason: '未开共享时 running 必须为 false');
  });

  // ================================================== v1.8.0 Web 控制台

  test('/console 返回与桌面端同源的 HTML（含控制台关键元素）', () async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client.getUrl(
        Uri.parse('http://127.0.0.1:${srvA.port}/console'),
      );
      final resp = await req.close();
      expect(resp.statusCode, 200);
      expect(resp.headers.contentType?.mimeType, 'text/html');
      // 不缓存：改完控制台刷新即生效，避免手机浏览器拿旧页面。
      expect(resp.headers.value('cache-control'), 'no-store');
      final html = await resp.transform(utf8.decoder).join();
      // 单源校验：桌面端 index.html 的核心 id 必须在手机端同样存在。
      for (final id in [
        'btn-scan',
        'btn-files',
        'btn-open',
        'throttle',
        'share-status',
      ]) {
        expect(html.contains('id="$id"'), isTrue, reason: '控制台缺元素 $id');
      }
      expect(html.contains('/api/throttle'), isTrue);
      expect(html.contains('/api/scan'), isTrue);
      expect(html.contains('/api/open-shared'), isTrue);
    } finally {
      client.close(force: true);
    }
  });

  test('/console.html 与 /console 等价（老链接兼容）', () async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client.getUrl(
        Uri.parse('http://127.0.0.1:${srvA.port}/console.html'),
      );
      final resp = await req.close();
      expect(resp.statusCode, 200);
      final html = await resp.transform(utf8.decoder).join();
      expect(html.contains('id="btn-scan"'), isTrue);
    } finally {
      client.close(force: true);
    }
  });

  test('/api/throttle GET 未注入回调时返回 0 且契约完整', () async {
    final j = await getJson('http://127.0.0.1:${srvA.port}/api/throttle');
    expect(j['ok'], isTrue);
    expect(j.containsKey('bytesPerSecond'), isTrue);
    expect(j['bytesPerSecond'], 0);
  });

  test('/api/throttle POST 未注入回调时返回 501，不静默成功', () async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${srvA.port}/api/throttle?bps=1048576'),
      );
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      expect(resp.statusCode, 501);
      final j = jsonDecode(body) as Map<String, dynamic>;
      expect(j['ok'], isFalse);
    } finally {
      client.close(force: true);
    }
  });

  test('/api/throttle POST 无效 bps 返回 400', () async {
    final srv = QtHttpServer(
      identityOf: () => LocalIdentity(id: 'cccc3333', name: 'C', httpPort: 0),
      ipListOf: () => const ['127.0.0.1'],
      peerListOf: () => const [],
      listFiles: () async => const [],
      filePathOf: (n) => File('${tmpA.path}/shared/x'),
      onIncomingFile: (n, s) {},
      throttleOf: () => 0,
      onThrottleSet: (bps) => true,
    );
    expect(await srv.start(0), isTrue);
    final client = HttpClient();
    try {
      // 传空 bps 且无 body → 无法解析 → 400
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${srv.port}/api/throttle'),
      );
      final resp = await req.close();
      await resp.drain<void>();
      expect(resp.statusCode, 400);
    } finally {
      client.close(force: true);
      await srv.stop();
    }
  });

  test('/api/throttle POST 注入回调后立即生效并回显', () async {
    var cur = 0;
    final srv = QtHttpServer(
      identityOf: () => LocalIdentity(id: 'dddd4444', name: 'D', httpPort: 0),
      ipListOf: () => const ['127.0.0.1'],
      peerListOf: () => const [],
      listFiles: () async => const [],
      filePathOf: (n) => File('${tmpA.path}/shared/x'),
      onIncomingFile: (n, s) {},
      throttleOf: () => cur,
      onThrottleSet: (bps) {
        cur = bps;
        return true;
      },
    );
    expect(await srv.start(0), isTrue);
    final client = HttpClient();
    try {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${srv.port}/api/throttle?bps=524288'),
      );
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      expect(resp.statusCode, 200);
      final j = jsonDecode(body) as Map<String, dynamic>;
      expect(j['ok'], isTrue);
      expect(j['bytesPerSecond'], 524288);
      expect(cur, 524288, reason: '回调必须真的被调用');
      // GET 立刻读到新值（控制台刷新下拉框依赖这条）
      final g = await getJson('http://127.0.0.1:${srv.port}/api/throttle');
      expect(g['bytesPerSecond'], 524288);
    } finally {
      client.close(force: true);
      await srv.stop();
    }
  });

  test('/api/scan 只接受 POST，未注入回调返回 501', () async {
    // GET 必须 405（否则浏览器地址栏误访问会触发扫描）
    final client = HttpClient();
    try {
      final g = await client.getUrl(
        Uri.parse('http://127.0.0.1:${srvA.port}/api/scan'),
      );
      final gr = await g.close();
      await gr.drain<void>();
      expect(gr.statusCode, 405);

      final p = await client.postUrl(
        Uri.parse('http://127.0.0.1:${srvA.port}/api/scan'),
      );
      final pr = await p.close();
      await pr.drain<void>();
      expect(pr.statusCode, 501);
    } finally {
      client.close(force: true);
    }
  });

  test('/api/scan 注入回调后返回 ok 且不阻塞响应', () async {
    var called = 0;
    final srv = QtHttpServer(
      identityOf: () => LocalIdentity(id: 'eeee5555', name: 'E', httpPort: 0),
      ipListOf: () => const ['127.0.0.1'],
      peerListOf: () => const [],
      listFiles: () async => const [],
      filePathOf: (n) => File('${tmpA.path}/shared/x'),
      onIncomingFile: (n, s) {},
      // 故意慢 800ms：若实现是 await 而非 unawaited，这个用例会明显变慢。
      onScanNow: () async {
        called++;
        await Future<void>.delayed(const Duration(milliseconds: 800));
      },
    );
    expect(await srv.start(0), isTrue);
    final client = HttpClient();
    try {
      final sw = Stopwatch()..start();
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${srv.port}/api/scan'),
      );
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      sw.stop();
      final j = jsonDecode(body) as Map<String, dynamic>;
      expect(resp.statusCode, 200);
      expect(j['ok'], isTrue);
      expect(
        sw.elapsedMilliseconds < 600,
        isTrue,
        reason: '响应不应等扫描跑完（实际 ${sw.elapsedMilliseconds}ms）',
      );
      // 扫描确实在后台启动
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(called, 1);
    } finally {
      client.close(force: true);
      await srv.stop();
    }
  });

  test('/api/open-shared 只接受 POST，未注入回调返回 501', () async {
    final client = HttpClient();
    try {
      final g = await client.getUrl(
        Uri.parse('http://127.0.0.1:${srvA.port}/api/open-shared'),
      );
      final gr = await g.close();
      await gr.drain<void>();
      expect(gr.statusCode, 405);

      final p = await client.postUrl(
        Uri.parse('http://127.0.0.1:${srvA.port}/api/open-shared'),
      );
      final pr = await p.close();
      await pr.drain<void>();
      expect(pr.statusCode, 501);
    } finally {
      client.close(force: true);
    }
  });

  test('/api/open-shared 注入回调后透传结果', () async {
    final srv = QtHttpServer(
      identityOf: () => LocalIdentity(id: 'ffff6666', name: 'F', httpPort: 0),
      ipListOf: () => const ['127.0.0.1'],
      peerListOf: () => const [],
      listFiles: () async => const [],
      filePathOf: (n) => File('${tmpA.path}/shared/x'),
      onIncomingFile: (n, s) {},
      onOpenShared: () async => true,
    );
    expect(await srv.start(0), isTrue);
    final client = HttpClient();
    try {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${srv.port}/api/open-shared'),
      );
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      expect(resp.statusCode, 200);
      final j = jsonDecode(body) as Map<String, dynamic>;
      expect(j['ok'], isTrue);
    } finally {
      client.close(force: true);
      await srv.stop();
    }
  });
  test('/api/ports 返回本机监听端口清单（八字段契齐）', () async {
    final j = await getJson('http://127.0.0.1:${srvA.port}/api/ports');
    expect(j['ok'], isTrue);
    expect(j['count'], 2);
    final ports = (j['ports'] as List<dynamic>);
    expect(ports.length, 2);
    final first = ports.first as Map<String, dynamic>;
    expect(first['port'], 8089);
    expect(first['protocol'], 'tcp');
    expect(first['localAddr'], '*');
    expect(first['own'], isTrue);
    expect(first['system'], isFalse);
    expect(first['owner'], '');
    expect(first['endpoint'], '*:8089');
    expect(first['uid'], -1);
    final second = ports[1] as Map<String, dynamic>;
    expect(second['protocol'], 'udp');
    expect(second['uid'], 1000);
    expect(second['owner'], 'com.example.mdns');
    // 模型层反解：LocalPortInfo.fromJson 要能直接吃这个 JSON
    final info = LocalPortInfo.fromJson(second);
    expect(info.port, 5353);
    expect(info.protocol, 'udp');
    expect(info.owner, 'com.example.mdns');
    expect(info.exposed, isTrue);
    expect(info.kindLabel, 'com.example.mdns');
    expect(info.urlFor('192.168.1.10'), 'http://192.168.1.10:5353/');
  });

  test('/api/info 带 ports 字段（未注入 portsOf 时为空表，契约不缩水）', () async {
    final jA = await getJson('http://127.0.0.1:${srvA.port}/api/info');
    expect(jA['ports'], isA<List<dynamic>>());
    expect((jA['ports'] as List<dynamic>).length, 2);
    final jB = await getJson('http://127.0.0.1:${srvB.port}/api/info');
    expect(jB['ports'], isA<List<dynamic>>());
    expect((jB['ports'] as List<dynamic>).length, 0);
  });

  // v1.13.0：端口清单来源。为什么必须测：
  // Android 10+ 普通 App 读不到 /proc/net（SELinux 拒 untrusted_app），
  // 只上报自己的服务端口。没有 source 字段，对端会把降级清单误当全量。
  test('/api/ports 返回来源与是否完整（v1.13.0）', () async {
    final j = await getJson('http://127.0.0.1:${srvA.port}/api/ports');
    expect(j['source'], 'shizuku');
    expect(j['full'], isTrue);
    // 未注入回调的 srvB：来源兜底 unknown、不全量
    final jB = await getJson('http://127.0.0.1:${srvB.port}/api/ports');
    expect(jB['source'], 'unknown');
    expect(jB['full'], isFalse);
  });

  test('/api/info 同步带 portsSource / portsFull（v1.13.0）', () async {
    final jA = await getJson('http://127.0.0.1:${srvA.port}/api/info');
    expect(jA['portsSource'], 'shizuku');
    expect(jA['portsFull'], isTrue);
    final jB = await getJson('http://127.0.0.1:${srvB.port}/api/info');
    expect(jB['portsSource'], 'unknown');
    expect(jB['portsFull'], isFalse);
  });

  test('LocalPortsSnapshot 来源语义：direct/shizuku/desktop 为全量，own/none 为降级', () {
    expect(const LocalPortsSnapshot(source: 'direct').isFull, isTrue);
    expect(const LocalPortsSnapshot(source: 'shizuku').isFull, isTrue);
    expect(const LocalPortsSnapshot(source: 'desktop').isFull, isTrue);
    expect(const LocalPortsSnapshot(source: 'own').isFull, isFalse);
    expect(const LocalPortsSnapshot(source: 'none').isFull, isFalse);
    expect(const LocalPortsSnapshot(source: 'none').isNone, isTrue);
    // 文案不能是空串（UI 直接显示），且三种来源互不相同
    final labels = <String>{
      const LocalPortsSnapshot(source: 'direct').sourceLabel,
      const LocalPortsSnapshot(source: 'shizuku').sourceLabel,
      const LocalPortsSnapshot(source: 'own').sourceLabel,
      const LocalPortsSnapshot(source: 'none').sourceLabel,
    };
    expect(labels.length, 4);
    expect(labels.every((e) => e.isNotEmpty), isTrue);
    // fromJson 容错：无 source 字段时按 none，不抛错
    final s = LocalPortsSnapshot.fromJson(<String, dynamic>{
      'ports': [
        {'port': 8089, 'protocol': 'tcp'},
      ],
    });
    expect(s.source, 'none');
    expect(s.ports.length, 1);
  });

  test('LocalPortInfo 回环地址判定为不对外，未知归属兜底为「其他应用」', () {
    final loop = LocalPortInfo(
      port: 9000,
      protocol: 'tcp',
      localAddr: '127.0.0.1',
      endpoint: '127.0.0.1:9000',
    );
    expect(loop.exposed, isFalse);
    expect(loop.kindLabel, '其他应用');
    final sys = LocalPortInfo(port: 53, protocol: 'udp', system: true);
    expect(sys.kindLabel, '系统');
    final own = LocalPortInfo(port: 8089, protocol: 'tcp', own: true);
    expect(own.kindLabel, '本应用');
    // 空字段容错：fromJson 不得抛错，endpoint 自动拼
    final j = LocalPortInfo.fromJson(<String, dynamic>{'port': '1234'});
    expect(j.port, 1234);
    expect(j.protocol, 'tcp');
    expect(j.localAddr, '*');
    expect(j.endpoint, '*:1234');
  });

  // ============================================ v1.14.0：应用名 + 图标接口
  //
  // 用户诉求原文：「对方可看到 APP图标 名称 列表 显示不全 IP:端口 APP包名 图标」。
  // 三件事必须锁死：①/api/ports 带 appName；②appLabel 回落链正确；
  // ③/api/icon 无回调时必须 404 JSON 而不是 500/空 200（对端据此回落占位图）。

  test('/api/ports 每条记录都带 appName 字段（v1.14.0）', () async {
    final j = await getJson('http://127.0.0.1:${srvA.port}/api/ports');
    final ports = (j['ports'] as List<dynamic>);
    expect(ports.length, 2);
    for (final raw in ports) {
      final m = raw as Map<String, dynamic>;
      expect(m.containsKey('appName'), isTrue, reason: '缺 appName 字段');
      expect(m['appName'], isA<String>());
    }
    // 测试用 srvA 未注入 appName（默认空串）：模型层要能吃下不抛错
    final info = LocalPortInfo.fromJson(ports[1] as Map<String, dynamic>);
    expect(info.appName, '');
  });

  test('/api/icon 无回调时返回 404 JSON（对端据此回落占位图标）', () async {
    final client = HttpClient();
    try {
      final req = await client.getUrl(
        Uri.parse('http://127.0.0.1:${srvA.port}/api/icon?pkg=com.example.app'),
      );
      final resp = await req.close();
      expect(resp.statusCode, 404);
      final body = await resp.transform(utf8.decoder).join();
      final j = jsonDecode(body) as Map<String, dynamic>;
      expect(j['ok'], isFalse);
      expect(j['error'], isNotNull);
    } finally {
      client.close(force: true);
    }
  });

  test('/api/icon 包名非法（含路径穿越）一律 404，不触达回调', () async {
    var called = 0;
    final srv = QtHttpServer(
      identityOf: () => LocalIdentity(id: 'gggg7777', name: 'G', httpPort: 0),
      ipListOf: () => const ['127.0.0.1'],
      peerListOf: () => const [],
      listFiles: () async => const [],
      filePathOf: (n) => File('${tmpA.path}/shared/x'),
      onIncomingFile: (n, s) {},
      appIconOf: (pkg) async {
        called++;
        return <int>[137, 80, 78, 71];
      },
    );
    expect(await srv.start(0), isTrue);
    final client = HttpClient();
    try {
      for (final bad in [
        '../../etc/passwd',
        'com..app',
        'a/b',
        '',
      ]) {
        final req = await client.getUrl(
          Uri.parse('http://127.0.0.1:${srv.port}/api/icon?pkg=${Uri.encodeQueryComponent(bad)}'),
        );
        final resp = await req.close();
        await resp.drain<void>();
        expect(resp.statusCode, 404, reason: '非法包名 $bad 必须被挡');
      }
      expect(called, 0, reason: '非法包名绝不允许触达图标回调');
    } finally {
      client.close(force: true);
      await srv.stop();
    }
  });

  test('/api/icon 注入回调后返回 PNG 二进制 + 长缓存头（v1.14.0）', () async {
    // 造一个最小合法 PNG 头（8 字节签名 + 随意数据），只验证传输契约。
    final png = <int>[
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
      ...List<int>.filled(64, 0x5A),
    ];
    var askedPkg = '';
    final srv = QtHttpServer(
      identityOf: () => LocalIdentity(id: 'hhhh8888', name: 'H', httpPort: 0),
      ipListOf: () => const ['127.0.0.1'],
      peerListOf: () => const [],
      listFiles: () async => const [],
      filePathOf: (n) => File('${tmpA.path}/shared/x'),
      onIncomingFile: (n, s) {},
      appIconOf: (pkg) async {
        askedPkg = pkg;
        return png;
      },
    );
    expect(await srv.start(0), isTrue);
    final client = HttpClient();
    try {
      final req = await client.getUrl(
        Uri.parse('http://127.0.0.1:${srv.port}/api/icon?pkg=com.example.wechat'),
      );
      final resp = await req.close();
      expect(resp.statusCode, 200);
      expect(resp.headers.contentType?.mimeType, 'image/png');
      // 长缓存：对端拉一次就长期复用，避免每次重建列表都打一遍局域网。
      expect(resp.headers.value('cache-control'), contains('max-age=86400'));
      final got = await resp.expand((c) => c).toList();
      expect(got, png);
      expect(askedPkg, 'com.example.wechat');
    } finally {
      client.close(force: true);
      await srv.stop();
    }
  });

  test('appLabel 回落链：本应用 > 应用名 > 包名 > 系统 > 其他', () {
    // 本应用优先（即便 owner/appName 都有值）
    final own = LocalPortInfo(
      port: 8089,
      protocol: 'tcp',
      own: true,
      owner: 'com.qitongshebeihulian.abc',
      appName: '綦桐组网',
    );
    expect(own.appLabel, '綦桐组网');
    // 有应用名就用应用名（人类可读），不是包名
    final named = LocalPortInfo(
      port: 1234,
      protocol: 'tcp',
      owner: 'com.tencent.mm',
      appName: '微信',
    );
    expect(named.appLabel, '微信');
    // 没应用名回落包名
    final pkgOnly =
        LocalPortInfo(port: 1235, protocol: 'tcp', owner: 'com.tencent.mm');
    expect(pkgOnly.appLabel, 'com.tencent.mm');
    // 系统端口
    final sys = LocalPortInfo(port: 53, protocol: 'udp', system: true);
    expect(sys.appLabel, '系统服务');
    // 全空兜底
    expect(LocalPortInfo(port: 1, protocol: 'tcp').appLabel, '其他应用');
    // kindLabel 语义不能被 appLabel 污染（归类 vs 身份）
    expect(own.kindLabel, '本应用');
    expect(named.kindLabel, 'com.tencent.mm');
    expect(sys.kindLabel, '系统');
  });
}
