import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';

/// 公网中继服务：托管内置 frpc 子进程，把本机 HTTP 服务映射到公网 frps。
///
/// 设计要点（为什么不自己实现内网穿透）：
/// 1. frp 是成熟方案，NAT 类型探测、心跳、断线重连、加密都已验证过；
/// 2. 支持复用已有任意 frps 服务端（地址/端口/令牌在设置页填写）；
/// 3. 自研打洞在对称 NAT / 运营商 CGNAT 下失效率极高，不值得重造。
///
/// 进程生命周期由 [start]/[stop] 管理，配置变化自动重启；
/// 断线由 frp 自身处理，这里只负责「进程死了拉起来」与状态解析上屏。
class RelayService {
  RelayService({
    required this.logSink,
    required this.onState,
  });

  /// 日志出口：把 frpc 输出、状态变化送到首页状态框。
  final void Function(LogLevel level, String message) logSink;

  /// 状态变化回调。
  final void Function(RelayState state, {String? detail}) onState;

  Process? _proc;
  StreamSubscription<String>? _outSub;
  StreamSubscription<String>? _errSub;
  Timer? _restartTimer;
  Timer? _healthTimer;

  bool _wantRunning = false;
  int _restartCount = 0;
  RelayState _state = RelayState.disabled;
  String _lastDetail = '';

  /// frpc 可执行文件路径（Android 上位于 nativeLibraryDir/libfrpc.so）。
  String _binPath = '';

  /// 运行时配置文件路径。
  String _confPath = '';

  /// 中继服务器主机。
  String serverAddr = '';

  /// 中继服务器端口。
  int serverPort = 7000;

  /// 认证令牌。
  String token = '';

  /// 映射出去的公网端口（frps 上的 remote_port）。
  int remotePort = 0;

  /// 本地被映射的端口（本机 HTTP 端口）。
  int localPort = 8089;

  /// 是否开启 TLS。
  bool useTls = false;

  RelayState get state => _state;
  String get lastDetail => _lastDetail;
  int get restartCount => _restartCount;
  bool get running => _state == RelayState.running;
  bool get configured => serverAddr.isNotEmpty && remotePort > 0 && token.isNotEmpty;
  String get binaryPath => _binPath;

  /// 反向重试上限：连续快速失败超过此值就停下，避免死循环烧电。
  static const _maxFastRestarts = 8;

  /// 把配置写入 toml 文件。
  String _renderToml() {
    final buf = StringBuffer()
      ..writeln('# 由 qtlink 自动生成，请勿手工编辑（改动会被覆盖）')
      ..writeln('serverAddr = "${serverAddr.trim()}"')
      ..writeln('serverPort = $serverPort')
      ..writeln('loginFailExit = false')
      ..writeln('transport.tls.enable = $useTls')
      ..writeln('transport.heartbeatInterval = 20')
      ..writeln('transport.heartbeatTimeout = 60')
      ..writeln('transport.dialServerTimeout = 10')
      ..writeln('')
      ..writeln('auth.method = "token"')
      ..writeln('auth.token = "${token.trim()}"')
      ..writeln('')
      ..writeln('log.level = "info"')
      ..writeln('log.maxDays = 1')
      ..writeln('')
      ..writeln('[[proxies]]')
      ..writeln('name = "qtlink-${_sanitizeName(_deviceTag)}"')
      ..writeln('type = "tcp"')
      ..writeln('localIP = "127.0.0.1"')
      ..writeln('localPort = $localPort')
      ..writeln('remotePort = $remotePort');
    return buf.toString();
  }

  /// frp 的 proxy name 只允许字母数字与 -_，这里做净化。
  String _sanitizeName(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '');
    return cleaned.isEmpty ? 'device' : cleaned;
  }

  /// 设备标签（用于生成不冲突的 proxy name），由外部注入。
  String _deviceTag = 'device';

  /// 初始化：解析可执行文件路径与配置路径。
  Future<void> init({
    required String binPath,
    required String confDir,
    required String deviceTag,
  }) async {
    _binPath = binPath;
    _deviceTag = deviceTag;
    _confPath = '$confDir/frpc.toml';
    try {
      final f = File(_binPath);
      if (await f.exists()) {
        // 确保可执行位（nativeLibraryDir 一般已带，但保险起见）。
        try {
          await Process.run('chmod', ['755', _binPath]);
        } catch (_) {}
        logSink(LogLevel.ok, '中继组件就绪：${await f.length()} bytes');
      } else {
        logSink(LogLevel.warn, '中继组件缺失：$_binPath');
      }
    } catch (e) {
      logSink(LogLevel.warn, '中继组件检查失败：$e');
    }
  }

  /// 应用新配置并按需重启。
  Future<void> applyConfig({
    required String serverAddr,
    required int serverPort,
    required String token,
    required int remotePort,
    required int localPort,
    required bool useTls,
    required bool autoStart,
  }) async {
    this.serverAddr = serverAddr.trim();
    this.serverPort = serverPort;
    this.token = token.trim();
    this.remotePort = remotePort;
    this.localPort = localPort;
    this.useTls = useTls;

    if (!configured) {
      await stop();
      _setState(RelayState.disabled, '配置不完整');
      return;
    }

    // 写配置
    try {
      final f = File(_confPath);
      await f.parent.create(recursive: true);
      await f.writeAsString(_renderToml(), flush: true);
    } catch (e) {
      _setState(RelayState.failed, '配置写入失败：$e');
      return;
    }

    if (autoStart) {
      await start();
    } else {
      await stop();
      _setState(RelayState.disabled, '已关闭自动启动');
    }
  }

  /// 启动 frpc。
  Future<void> start() async {
    if (_proc != null) {
      await stop();
    }
    if (!configured) {
      _setState(RelayState.failed, '配置不完整，无法启动');
      return;
    }
    if (_binPath.isEmpty || !File(_binPath).existsSync()) {
      _setState(RelayState.failed, '中继组件不存在');
      return;
    }

    _wantRunning = true;
    _setState(RelayState.starting);

    try {
      final proc = await Process.start(
        _binPath,
        ['-c', _confPath],
        workingDirectory: File(_confPath).parent.path,
        runInShell: false,
      );
      _proc = proc;
      logSink(LogLevel.info, '中继进程已拉起 pid=${proc.pid}');

      _outSub = proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) => _onLine(line, false),
              onError: (Object e) => logSink(LogLevel.warn, '中继输出异常：$e'));

      _errSub = proc.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) => _onLine(line, true),
              onError: (Object e) => logSink(LogLevel.warn, '中继错误流异常：$e'));

      unawaited(proc.exitCode.then(_onExit));

      // 健康检查：10 秒内没解析到「连接成功」就判失败重来。
      _healthTimer?.cancel();
      _healthTimer = Timer(const Duration(seconds: 12), () {
        if (_state == RelayState.starting) {
          _setState(RelayState.reconnecting, '握手超时，准备重试');
          unawaited(_scheduleRestart());
        }
      });
    } catch (e) {
      _setState(RelayState.failed, '进程启动失败：$e');
      unawaited(_scheduleRestart());
    }
  }

  /// 解析 frpc 每行输出，识别登录成功 / 代理启动 / 错误。
  void _onLine(String raw, bool isErr) {
    final line = raw.trim();
    if (line.isEmpty) return;

    // frpc 输出形如：2024/01/01 12:00:00 [I] [service.go:299] [xxx] login to server success
    if (line.contains('login to server success')) {
      _restartCount = 0;
      _healthTimer?.cancel();
      _setState(RelayState.running, '已登录中继服务器');
      logSink(LogLevel.ok, '中继登录成功');
    } else if (line.contains('start proxy success') ||
        line.contains('[qtlink-') && line.contains('start')) {
      _setState(RelayState.running, '隧道已建立');
      logSink(LogLevel.ok, '公网隧道已建立 → $serverAddr:$remotePort');
    } else if (line.contains('login to server failed') ||
        line.contains('authorization failed') ||
        line.contains('token in login doesn\'t match')) {
      _setState(RelayState.failed, '认证失败，检查令牌');
      logSink(LogLevel.error, '中继认证失败：请核对令牌与端口');
    } else if (line.contains('connection refused') ||
        line.contains('i/o timeout') ||
        line.contains('no such host')) {
      logSink(LogLevel.warn, '中继网络异常：${_short(line)}');
      if (_state == RelayState.running) {
        _setState(RelayState.reconnecting, '链路断开，自动重连中');
      }
    } else if (line.contains('port already used') ||
        line.contains('remote port') && line.contains('unavailable')) {
      _setState(RelayState.failed, '公网端口被占用，换一个');
      logSink(LogLevel.error, '公网端口 $remotePort 已被占用');
    } else {
      // 其余输出按级别转发，抑制 noise
      if (isErr || line.contains('[E]') || line.contains('error')) {
        logSink(LogLevel.warn, '中继：${_short(line)}');
      }
    }
  }

  String _short(String line) {
    final s = line.length > 120 ? '${line.substring(0, 120)}…' : line;
    return s;
  }

  void _onExit(int code) {
    _proc = null;
    _healthTimer?.cancel();
    if (!_wantRunning) {
      _setState(RelayState.disabled, '已停止');
      return;
    }
    logSink(LogLevel.warn, '中继进程退出 code=$code');
    _setState(RelayState.reconnecting, '进程退出，准备重启');
    unawaited(_scheduleRestart());
  }

  Future<void> _scheduleRestart() async {
    if (!_wantRunning) return;
    _restartTimer?.cancel();
    _restartCount++;
    if (_restartCount > _maxFastRestarts) {
      _wantRunning = false;
      _setState(RelayState.failed, '连续失败 $_maxFastRestarts 次，已停止');
      logSink(LogLevel.error, '中继连续失败，已停止以免耗电；请检查配置');
      return;
    }
    // 指数退避：2,4,8,16... 上限 60 秒
    final delaySec = (1 << (_restartCount.clamp(1, 5))).clamp(2, 60);
    logSink(LogLevel.info, '${delaySec}s 后重试中继（第 $_restartCount 次）');
    _restartTimer = Timer(Duration(seconds: delaySec), () {
      if (_wantRunning) unawaited(start());
    });
  }

  Future<void> stop() async {
    _wantRunning = false;
    _restartTimer?.cancel();
    _healthTimer?.cancel();
    _restartCount = 0;
    await _outSub?.cancel();
    await _errSub?.cancel();
    _outSub = null;
    _errSub = null;
    final p = _proc;
    _proc = null;
    if (p != null) {
      try {
        p.kill(ProcessSignal.sigterm);
      } catch (_) {}
      try {
        await p.exitCode.timeout(const Duration(seconds: 3));
      } catch (_) {
        try {
          p.kill(ProcessSignal.sigkill);
        } catch (_) {}
      }
    }
    _setState(RelayState.disabled);
  }

  void _setState(RelayState s, [String detail = '']) {
    _state = s;
    _lastDetail = detail;
    onState(s, detail: detail.isEmpty ? null : detail);
  }

  Future<void> dispose() async {
    await stop();
  }
}