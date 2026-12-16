import 'dart:async';

import 'package:flutter/foundation.dart';

import 'models.dart';

/// 状态日志总线：集中收集中继 / 发现 / 传输 / 探活的事件，供首页状态框订阅。
///
/// 设计理由：日志分散在各服务里，UI 若各自监听会形成多路回调；
/// 统一到一条环形缓冲（保留最近 [capacity] 条），UI 只订阅这一个 [ChangeNotifier]，
/// 既省重建开销，也保证时序一致。
class StatusBus extends ChangeNotifier {
  StatusBus({this.capacity = 200});

  final int capacity;
  final List<StatusLog> _logs = <StatusLog>[];

  /// 累计各类计数，用于状态栏概览（不需要遍历日志）。
  int _txCount = 0;
  int _rxCount = 0;
  int _errorCount = 0;

  List<StatusLog> get logs => List<StatusLog>.unmodifiable(_logs);
  int get txCount => _txCount;
  int get rxCount => _rxCount;
  int get errorCount => _errorCount;

  /// 最近一条日志。
  StatusLog? get latest => _logs.isEmpty ? null : _logs.last;

  void add(LogLevel level, String message) {
    if (message.trim().isEmpty) return;
    _logs.add(StatusLog(level, message));
    switch (level) {
      case LogLevel.tx:
        _txCount++;
      case LogLevel.rx:
        _rxCount++;
      case LogLevel.error:
        _errorCount++;
      default:
        break;
    }
    if (_logs.length > capacity) {
      _logs.removeRange(0, _logs.length - capacity);
    }
    notifyListeners();
  }

  void info(String m) => add(LogLevel.info, m);
  void ok(String m) => add(LogLevel.ok, m);
  void warn(String m) => add(LogLevel.warn, m);
  void error(String m) => add(LogLevel.error, m);
  void tx(String m) => add(LogLevel.tx, m);
  void rx(String m) => add(LogLevel.rx, m);

  void clear() {
    _logs.clear();
    _txCount = 0;
    _rxCount = 0;
    _errorCount = 0;
    notifyListeners();
  }
}

/// 链路自适应管理器：根据当前网络条件自动在「局域网 / P2P / 中继」间切换。
///
/// 为什么需要它：
/// - WiFi 断开后局域网直连必然失效，必须自动切到中继，否则用户感知为「断线」；
/// - 重新连上 WiFi 后要尽快切回局域网，否则白白走公网耗流量；
/// - 切换过程中不能丢状态（对端列表、端口、共享文件都要保留）。
///
/// 判定策略（每 [probeIntervalSeconds] 秒一轮）：
/// 1. 有 WiFi/有线且能探测到至少一个局域网对端 → 局域网（最快，优先）
/// 2. 有 WiFi 但探测不到，且 P2P 已连 → P2P
/// 3. 否则若中继就绪 → 中继
/// 4. 全不可用 → 保持现状，等服务恢复，避免状态抖动
class LinkArbiter extends ChangeNotifier {
  LinkArbiter({
    required this.log,
    required this.transportOf,
    required this.lanPeerCountOf,
    required this.relayReadyOf,
    required this.p2pConnectedOf,
  });

  final StatusBus log;
  final Transport Function() transportOf;
  final int Function() lanPeerCountOf;
  final bool Function() relayReadyOf;
  final bool Function() p2pConnectedOf;

  static const probeIntervalSeconds = 8;

  Timer? _timer;
  LinkMode _active = LinkMode.lan;
  Transport _transport = Transport.none;

  /// 最近 10 次切换记录，用于诊断「为什么又切换了」。
  final List<String> _history = <String>[];

  LinkMode get active => _active;
  Transport get transport => _transport;
  List<String> get history => List<String>.unmodifiable(_history);

  void start() {
    _timer?.cancel();
    _tick();
    _timer = Timer.periodic(
      const Duration(seconds: probeIntervalSeconds),
      (_) => _tick(),
    );
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  void _tick() {
    final t = transportOf();
    final lanCount = lanPeerCountOf();
    final relayOk = relayReadyOf();
    final p2pOk = p2pConnectedOf();

    LinkMode next;
    if ((t == Transport.wifi || t == Transport.ethernet) && lanCount > 0) {
      next = LinkMode.lan;
    } else if (p2pOk) {
      next = LinkMode.p2p;
    } else if (relayOk) {
      next = LinkMode.relay;
    } else {
      next = _active; // 保持现状，别抖动
    }

    final transportChanged = t != _transport;
    _transport = t;

    if (next != _active) {
      final from = _active;
      _active = next;
      final msg = '链路切换：${from.label} → ${next.label}';
      final ts = DateTime.now().toIso8601String().substring(11, 19);
      _history.insert(0, '$ts $msg');
      if (_history.length > 10) _history.removeLast();
      log.ok(msg);
      notifyListeners();
    } else if (transportChanged) {
      log.info('网络类型：${_transport.label}（链路保持 ${_active.label}）');
      notifyListeners();
    }
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }
}