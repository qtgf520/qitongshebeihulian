import 'package:flutter_test/flutter_test.dart';
import 'package:qtlink/core/discovery.dart';
import 'package:qtlink/core/local_store.dart';
import 'package:qtlink/core/models.dart';
import 'package:qtlink/core/web_page.dart';

void main() {
  group('sanitizeName', () {
    test('去除路径穿越与非法字符', () {
      expect(LocalStore.sanitizeName('../../etc/passwd'), 'passwd');
      expect(LocalStore.sanitizeName('a/b/c.txt'), 'c.txt');
      expect(LocalStore.sanitizeName('bad:name?.txt'), 'bad_name_.txt');
      expect(LocalStore.sanitizeName('   '), 'unnamed');
      expect(LocalStore.sanitizeName('..'), 'unnamed');
    });

    test('超长名称截断保留扩展名', () {
      final long = '${'x' * 300}.png';
      final out = LocalStore.sanitizeName(long);
      expect(out.length <= 180, isTrue);
      expect(out.endsWith('.png'), isTrue);
    });
  });

  group('broadcastOf', () {
    test('24 位掩码计算子网广播地址', () {
      final b = DiscoveryService.broadcastOf(
        NetAddr(iface: 'wlan0', address: '192.168.1.37', prefixLength: 24),
      );
      expect(b, '192.168.1.255');
    });

    test('16 位掩码', () {
      final b = DiscoveryService.broadcastOf(
        NetAddr(iface: 'wlan0', address: '10.1.5.9', prefixLength: 16),
      );
      expect(b, '10.1.255.255');
    });

    test('非法输入返回 null', () {
      expect(
        DiscoveryService.broadcastOf(
          NetAddr(iface: 'x', address: 'not-an-ip', prefixLength: 24),
        ),
        isNull,
      );
      expect(
        DiscoveryService.broadcastOf(
          NetAddr(iface: 'x', address: '192.168.1.2', prefixLength: 32),
        ),
        isNull,
      );
    });
  });

  group('SharedFile', () {
    test('sizeLabel 单位换算', () {
      expect(SharedFile(name: 'a', size: 512, modified: DateTime.now()).sizeLabel, '512B');
      expect(SharedFile(name: 'a', size: 2048, modified: DateTime.now()).sizeLabel, '2.0KB');
      expect(
        SharedFile(name: 'a', size: 5 * 1024 * 1024, modified: DateTime.now()).sizeLabel,
        '5.0MB',
      );
    });
  });

  group('TransferTask', () {
    test('progress 计算并裁剪到 0..1', () {
      final t = TransferTask(
        id: '1',
        fileName: 'f',
        direction: 'up',
        peerLabel: 'p',
        total: 200,
        done: 50,
      );
      expect(t.progress, 0.25);
      t.done = 500;
      expect(t.progress, 1.0);
    });

    test('total 为 0 时进度为 0，不抛异常', () {
      final t = TransferTask(id: '1', fileName: 'f', direction: 'up', peerLabel: 'p');
      expect(t.progress, 0.0);
    });
  });

  group('LinkMode', () {
    test('wire 与 parse 往返', () {
      expect(LinkMode.parse('p2p'), LinkMode.p2p);
      expect(LinkMode.parse('manual'), LinkMode.manual);
      expect(LinkMode.parse('unknown'), LinkMode.lan);
      expect(LinkMode.parse(null), LinkMode.lan);
      expect(LinkMode.p2p.wire, 'p2p');
    });
  });

  group('Player/Peer', () {
    test('key 区分手动与自动设备', () {
      final a = Peer(id: 'id1', name: 'n', ip: '192.168.1.2', port: 8089);
      final b = Peer(
        id: 'id1',
        name: 'n',
        ip: '192.168.1.2',
        port: 8089,
        isManual: true,
      );
      expect(a.key, 'id1|192.168.1.2|8089');
      expect(b.key, 'manual|192.168.1.2|8089');
      expect(a.endpoint, '192.168.1.2:8089');
    });
  });

  group('buildDevicePageHtml', () {
    test('包含设备信息、IP 与对端表格，且对特殊字符转义', () {
      final html = buildDevicePageHtml(
        deviceId: 'abc123',
        deviceName: '<script>alert(1)</script>',
        port: 8089,
        platform: 'android',
        ips: ['192.168.1.5'],
        version: '1.0.0',
        peers: [
          {'name': 'B设备', 'ip': '192.168.1.6', 'port': 8090, 'mode': '局域网'},
        ],
      );
      expect(html.contains('192.168.1.5'), isTrue);
      expect(html.contains('B设备'), isTrue);
      expect(html.contains('8090'), isTrue);
      // 必须转义，不能出现原始 script 标签
      expect(html.contains('<script>alert(1)</script>'), isFalse);
      expect(html.contains('&lt;script&gt;'), isTrue);
      // 前端脚本里不应残留裸 $ 标识符（会导致 Dart 插值错误）
      expect(html.contains('document.getElementById'), isTrue);
    });
  });
}