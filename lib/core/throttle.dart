import 'dart:async';

/// 令牌桶限速器。
///
/// 为什么需要：组网跑在同一个 WiFi 上，一个 2GB 的文件不加限制会吃满带宽，
/// 同网段的其他人/设备会明显卡顿。限速让「传文件」与「正常上网」共存。
///
/// 设计取舍：
/// - 用「补充令牌 + 等待」而非固定 sleep，突发时能短暂借用（burst），
///   稳态严格不超过 [bytesPerSecond]；
/// - [bytesPerSecond] <= 0 表示不限速，[acquire] 立即返回，零开销；
/// - 单实例不持有 Timer，靠按需计算，空闲时不耗电。
class TokenBucket {
  TokenBucket({
    required this.bytesPerSecond,
    this.burstSeconds = 0.25,
  });

  /// 每秒允许通过的字节数，<= 0 表示不限速。
  int bytesPerSecond;

  /// 允许的突发时长（秒）：桶容量 = 速率 × burstSeconds。
  /// 太小会让小包传输被卡；太大会让限速形同虚设。
  final double burstSeconds;

  double _tokens = 0;
  DateTime _lastAt = DateTime.now();

  bool get unlimited => bytesPerSecond <= 0;

  double get _capacity {
    final c = bytesPerSecond * burstSeconds;
    return c < 1 ? 1 : c;
  }

  /// 申请 [bytes] 字节的通行权；不够则等待到够为止。
  ///
  /// 返回值恒为 true（保留 Future<bool> 便于将来做超时取消）。
  Future<bool> acquire(int bytes) async {
    if (unlimited || bytes <= 0) return true;
    // 单次申请远超桶容量（大 chunk）：拆成多轮等待，避免永远凑不够。
    final cap = _capacity;
    if (bytes > cap) {
      var remaining = bytes.toDouble();
      while (remaining > 0) {
        final step = remaining > cap ? cap : remaining;
        await acquire(step.round());
        remaining -= step;
      }
      return true;
    }
    while (true) {
      _refill();
      if (_tokens >= bytes) {
        _tokens -= bytes;
        return true;
      }
      final need = bytes - _tokens;
      final waitMs = (need / bytesPerSecond * 1000).ceil();
      await Future<void>.delayed(
        Duration(milliseconds: waitMs.clamp(1, 500)),
      );
    }
  }

  void _refill() {
    final now = DateTime.now();
    final elapsed = now.difference(_lastAt).inMicroseconds / 1e6;
    if (elapsed <= 0) return;
    _lastAt = now;
    _tokens = (_tokens + bytesPerSecond * elapsed).clamp(0.0, _capacity);
  }
}

/// 常用限速档位（字节/秒）。0 表示不限速。
class ThrottlePreset {
  const ThrottlePreset(this.label, this.bytesPerSecond);
  final String label;
  final int bytesPerSecond;

  static const List<ThrottlePreset> all = <ThrottlePreset>[
    ThrottlePreset('不限速', 0),
    ThrottlePreset('8 MB/s', 8 * 1024 * 1024),
    ThrottlePreset('4 MB/s', 4 * 1024 * 1024),
    ThrottlePreset('2 MB/s', 2 * 1024 * 1024),
    ThrottlePreset('1 MB/s', 1 * 1024 * 1024),
    ThrottlePreset('512 KB/s', 512 * 1024),
    ThrottlePreset('256 KB/s', 256 * 1024),
  ];

  static String labelFor(int bytesPerSecond) {
    if (bytesPerSecond <= 0) return '不限速';
    for (final p in all) {
      if (p.bytesPerSecond == bytesPerSecond) return p.label;
    }
    final kb = bytesPerSecond / 1024;
    return kb >= 1024
        ? '${(kb / 1024).toStringAsFixed(1)} MB/s'
        : '${kb.toStringAsFixed(0)} KB/s';
  }
}
