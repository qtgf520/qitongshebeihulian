import 'dart:async';
import 'dart:io';

import 'models.dart';

/// 本地端口转发器：把本机 [PortForward.localPort] 上的连接原样打到目标 host:port。
///
/// 设计要点：
/// - 纯 dart:io ServerSocket，零依赖、零额外权限（仅 INTERNET）。
/// - 每条外部连接独立建一条上游 TCP，双向管道对拷，任一端关闭立即释放另一端。
/// - 统计活跃连接 / 累计连接 / 累计字节，供界面实时展示。
/// - 单条规则绑定失败不影响其他规则（例如端口被占只标记该条 lastError）。
class PortForwardManager {
  PortForwardManager({required this.onUpdate});

  /// 运行态变化回调（供 MeshController 刷 UI）。
  final void Function() onUpdate;

  final Map<String, _ForwardRuntime> _runtimes = <String, _ForwardRuntime>{};

  /// 当前所有运行中的规则 id。
  Iterable<String> get runningIds => _runtimes.keys;

  bool isRunning(String id) => _runtimes.containsKey(id);

  /// 按规则当前配置重启（先停再起）。
  Future<void> apply(PortForward rule) async {
    await stop(rule.id);
    if (!rule.enabled) {
      rule
        ..running = false
        ..activeConns = 0
        ..lastError = '';
      onUpdate();
      return;
    }
    final err = rule.validate();
    if (err != null) {
      rule
        ..running = false
        ..lastError = err;
      onUpdate();
      return;
    }

    ServerSocket? server;
    try {
      server = await ServerSocket.bind(
        InternetAddress.anyIPv4,
        rule.localPort,
        shared: true,
      );
    } catch (e) {
      rule
        ..running = false
        ..lastError = '端口 ${rule.localPort} 绑定失败：$e';
      onUpdate();
      return;
    }

    final rt = _ForwardRuntime(rule: rule, server: server, onUpdate: onUpdate);
    _runtimes[rule.id] = rt;
    rule
      ..running = true
      ..lastError = ''
      ..activeConns = 0;
    server.listen(
      rt.handleClient,
      onError: (Object e) {
        rule.lastError = '监听异常：$e';
        onUpdate();
      },
      cancelOnError: false,
    );
    onUpdate();
  }

  /// 停止一条转发规则。
  Future<void> stop(String id) async {
    final rt = _runtimes.remove(id);
    if (rt == null) return;
    await rt.dispose();
    rt.rule
      ..running = false
      ..activeConns = 0;
    onUpdate();
  }

  /// 停止全部（App 退出 / 配置重置）。
  Future<void> stopAll() async {
    final list = _runtimes.keys.toList(growable: false);
    for (final id in list) {
      await stop(id);
    }
  }

  /// 汇总字节数（所有规则）。
  int get totalBytes =>
      _runtimes.values.fold<int>(0, (s, rt) => s + rt.rule.bytes);

  /// 汇总活跃连接数。
  int get activeConns =>
      _runtimes.values.fold<int>(0, (s, rt) => s + rt.rule.activeConns);
}

class _ForwardRuntime {
  _ForwardRuntime({
    required this.rule,
    required this.server,
    required this.onUpdate,
  });

  final PortForward rule;
  final ServerSocket server;
  final void Function() onUpdate;

  final List<Socket> _sockets = <Socket>[];
  bool _disposed = false;

  Future<void> handleClient(Socket client) async {
    if (_disposed) {
      try {
        client.destroy();
      } catch (_) {}
      return;
    }
    Socket upstream;
    try {
      upstream = await Socket.connect(
        rule.targetHost.trim(),
        rule.targetPort,
        timeout: const Duration(seconds: 6),
      );
    } catch (e) {
      rule.lastError = '目标 ${rule.target} 不可达：$e';
      onUpdate();
      try {
        client.destroy();
      } catch (_) {}
      return;
    }

    rule
      ..totalConns += 1
      ..activeConns += 1
      ..lastError = '';
    _sockets
      ..add(client)
      ..add(upstream);
    onUpdate();

    // 双向对拷；任一方向结束即关闭两端（half-close 对普通 TCP 代理够用）。
    var closed = false;
    void finish() {
      if (closed) return;
      closed = true;
      _sockets.remove(client);
      _sockets.remove(upstream);
      rule.activeConns = rule.activeConns > 0 ? rule.activeConns - 1 : 0;
      try {
        client.destroy();
      } catch (_) {}
      try {
        upstream.destroy();
      } catch (_) {}
      if (!_disposed) onUpdate();
    }

    client.listen(
      (data) {
        rule.bytes += data.length;
        try {
          upstream.add(data);
        } catch (_) {
          finish();
        }
      },
      onDone: finish,
      onError: (Object _) => finish(),
      cancelOnError: true,
    );
    upstream.listen(
      (data) {
        rule.bytes += data.length;
        try {
          client.add(data);
        } catch (_) {
          finish();
        }
      },
      onDone: finish,
      onError: (Object _) => finish(),
      cancelOnError: true,
    );
  }

  Future<void> dispose() async {
    _disposed = true;
    try {
      await server.close();
    } catch (_) {}
    for (final s in List<Socket>.from(_sockets)) {
      try {
        s.destroy();
      } catch (_) {}
    }
    _sockets.clear();
    rule.activeConns = 0;
  }
}
