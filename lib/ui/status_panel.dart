import 'package:flutter/material.dart';

import '../core/mesh_controller.dart';
import '../core/models.dart';
import '../core/theme.dart';

/// 首页底部状态框：链路 / 中继 / 转发 / 实时日志滚动。
///
/// 设计理由（为什么不直接铺满日志）：
/// - 日志无上限会让首页变成刷屏机，这里固定三行高度 + 可上滑展开；
/// - 折叠态只显示「一眼能判断状态」的三要素：链路模式、中继状态、在线设备；
/// - 展开态给完整滚动日志（带时间戳与着色），排查问题有据可查。
class StatusPanel extends StatefulWidget {
  const StatusPanel({super.key});

  @override
  State<StatusPanel> createState() => _StatusPanelState();
}

class _StatusPanelState extends State<StatusPanel> {
  final MeshController c = MeshController.instance;
  final ScrollController _scroll = ScrollController();
  bool _expanded = false;

  @override
  void initState() {
    super.initState();
    c.logs.addListener(_onLog);
  }

  @override
  void dispose() {
    c.logs.removeListener(_onLog);
    _scroll.dispose();
    super.dispose();
  }

  void _onLog() {
    if (!mounted) return;
    setState(() {});
    // 自动跟到最新一条（仅在展开态且已挂载时）。
    if (_expanded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) {
          _scroll.animateTo(
            _scroll.position.maxScrollExtent,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
          );
        }
      });
    }
  }

  Color _levelColor(LogLevel level) => switch (level) {
        LogLevel.info => QtColors.textMuted,
        LogLevel.ok => QtColors.success,
        LogLevel.warn => QtColors.warning,
        LogLevel.error => QtColors.danger,
        LogLevel.tx => QtColors.cyan,
        LogLevel.rx => QtColors.primary,
      };

  @override
  Widget build(BuildContext context) {
    final relay = c.relay;
    final relayState = relay.state;
    final linkLabel = c.activeLink.label;
    final transport = c.arbiter.transport.label;
    final fwdRunning = c.forwards.where((f) => f.running).length;

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      decoration: BoxDecoration(
        color: QtColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: QtColors.border),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // ---- 折叠态摘要行
          InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              child: Row(
                children: [
                  _dot(_relayColor(relayState)),
                  const SizedBox(width: 8),
                  Text(
                    '链路 $linkLabel',
                    style: const TextStyle(
                      fontSize: 12,
                      color: QtColors.text,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    transport,
                    style: const TextStyle(
                      fontSize: 11,
                      color: QtColors.textMuted,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    '中继 ${relayState.label}',
                    style: TextStyle(
                      fontSize: 11,
                      color: _relayColor(relayState),
                    ),
                  ),
                  if (fwdRunning > 0) ...[
                    const SizedBox(width: 10),
                    Text(
                      '转发 $fwdRunning',
                      style: const TextStyle(
                        fontSize: 11,
                        color: QtColors.cyan,
                      ),
                    ),
                  ],
                  const Spacer(),
                  if (c.logs.errorCount > 0)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Text(
                        '错误 ${c.logs.errorCount}',
                        style: const TextStyle(
                          fontSize: 11,
                          color: QtColors.danger,
                        ),
                      ),
                    ),
                  Icon(
                    _expanded ? Icons.expand_more : Icons.expand_less,
                    size: 18,
                    color: QtColors.textMuted,
                  ),
                ],
              ),
            ),
          ),
          // ---- 最新一条（折叠时也显示，代替「终端状态」一瞥）
          if (!_expanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 9),
              child: Row(
                children: [
                  const Icon(Icons.terminal, size: 13, color: QtColors.textMuted),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      c.logs.latest == null
                          ? '终端待启动…'
                          : '${c.logs.latest!.timeLabel}  ${c.logs.latest!.message}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: c.logs.latest == null
                            ? QtColors.textMuted
                            : _levelColor(c.logs.latest!.level),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          // ---- 展开态日志区
          if (_expanded) ...[
            const Divider(height: 1),
            SizedBox(
              height: 168,
              child: c.logs.logs.isEmpty
                  ? const Center(
                      child: Text(
                        '暂无日志',
                        style: TextStyle(fontSize: 11, color: QtColors.textMuted),
                      ),
                    )
                  : ListView.builder(
                      controller: _scroll,
                      padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
                      itemCount: c.logs.logs.length,
                      itemBuilder: (context, i) {
                        final log = c.logs.logs[i];
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 1.5),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                log.timeLabel,
                                style: const TextStyle(
                                  fontSize: 10,
                                  color: QtColors.textMuted,
                                  fontFamily: 'monospace',
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  log.message,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: _levelColor(log.level),
                                    height: 1.35,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Row(
                children: [
                  Text(
                    '发送 ${c.logs.txCount} · 接收 ${c.logs.rxCount}',
                    style: const TextStyle(
                      fontSize: 10,
                      color: QtColors.textMuted,
                    ),
                  ),
                  const Spacer(),
                  SizedBox(
                    height: 26,
                    child: TextButton(
                      onPressed: c.logs.clear,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: const Text(
                        '清空',
                        style: TextStyle(fontSize: 11, color: QtColors.textMuted),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Color _relayColor(RelayState s) => switch (s) {
        RelayState.running => QtColors.success,
        RelayState.starting || RelayState.reconnecting => QtColors.warning,
        RelayState.failed => QtColors.danger,
        RelayState.disabled => QtColors.textMuted,
      };

  Widget _dot(Color color) => Container(
        width: 7,
        height: 7,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      );
}