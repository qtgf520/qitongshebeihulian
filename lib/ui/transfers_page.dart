import 'package:flutter/material.dart';

import '../core/mesh_controller.dart';
import '../core/models.dart';
import '../core/theme.dart';
import '../core/throttle.dart';
import 'widgets.dart';

/// 传输页：收发任务进度与历史。
class TransfersPage extends StatefulWidget {
  const TransfersPage({super.key});

  @override
  State<TransfersPage> createState() => _TransfersPageState();
}

class _TransfersPageState extends State<TransfersPage> {
  final MeshController c = MeshController.instance;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: c,
      builder: (context, _) {
        final list = c.transfers;
        return Column(
          children: [
            if (list.any((t) => t.state == TransferState.running))
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Row(
                  children: [
                    const Icon(Icons.speed, size: 14, color: QtColors.cyan),
                    const SizedBox(width: 6),
                    Text(
                      '限速 ${ThrottlePreset.labelFor(c.throttleBps)}',
                      style: const TextStyle(
                        fontSize: 12,
                        color: QtColors.textMuted,
                      ),
                    ),
                    const Spacer(),
                    TextButton(
                      onPressed: () => _pickThrottle(context),
                      child: const Text('调整'),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
              child: Row(
                children: [
                  Text(
                    '共 ${list.length} 条记录',
                    style: const TextStyle(fontSize: 13, color: QtColors.textMuted),
                  ),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: () => _pickThrottle(context),
                    icon: const Icon(Icons.speed, size: 15),
                    label: const Text('限速'),
                  ),
                  if (list.isNotEmpty)
                    TextButton.icon(
                      onPressed: () {
                        c.clearTransfers();
                        qtToast(context, '已清空记录');
                      },
                      icon: const Icon(Icons.cleaning_services, size: 15),
                      label: const Text('清空'),
                    ),
                ],
              ),
            ),
            Expanded(
              child: list.isEmpty
                  ? ListView(
                      children: const [
                        SizedBox(height: 60),
                        QtEmpty(
                          icon: Icons.swap_vert,
                          text: '暂无传输记录',
                          hint: '在文件页发送，或在设备页拉取对方文件',
                        ),
                      ],
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
                      itemCount: list.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (context, i) => _tile(list[i]),
                    ),
            ),
          ],
        );
      },
    );
  }

  Widget _tile(TransferTask t) {
    final up = t.direction == 'up';
    final Color stateColor;
    final IconData stateIcon;
    switch (t.state) {
      case TransferState.done:
        stateColor = QtColors.success;
        stateIcon = Icons.check_circle;
        break;
      case TransferState.failed:
        stateColor = QtColors.danger;
        stateIcon = Icons.error;
        break;
      case TransferState.running:
        stateColor = QtColors.cyan;
        stateIcon = Icons.sync;
        break;
    }

    return QtCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                up ? Icons.upload : Icons.download,
                size: 17,
                color: up ? QtColors.primary : QtColors.cyan,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  t.fileName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13.5),
                ),
              ),
              const SizedBox(width: 8),
              Icon(stateIcon, size: 16, color: stateColor),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Text(
                '${up ? "发送到" : "来自"} ${t.peerLabel}',
                style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
              ),
              const Spacer(),
              Text(
                t.total > 0
                    ? '${_size(t.done)} / ${_size(t.total)}'
                    : _size(t.done),
                style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
              ),
            ],
          ),
          if (t.state == TransferState.running) ...[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: t.total > 0 ? t.progress : null,
                minHeight: 5,
                backgroundColor: QtColors.surfaceAlt,
                valueColor: const AlwaysStoppedAnimation(QtColors.cyan),
              ),
            ),
          ],
          if (t.message.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              t.message,
              style: TextStyle(fontSize: 11, color: stateColor),
            ),
          ],
          if (t.state == TransferState.failed || t.state == TransferState.running)
            Align(
              alignment: Alignment.centerRight,
              child: t.state == TransferState.failed
                  ? TextButton.icon(
                      onPressed: () async {
                        final ok = await c.retryTransfer(t.id);
                        if (context.mounted) {
                          qtToast(context, ok ? '已从断点续传' : (t.message.isEmpty ? '重试失败' : t.message));
                        }
                      },
                      icon: const Icon(Icons.refresh, size: 15),
                      label: const Text('断点续传'),
                    )
                  : TextButton.icon(
                      onPressed: () {
                        c.cancelTransfer(t.id);
                        qtToast(context, '正在取消');
                      },
                      icon: const Icon(Icons.cancel_outlined, size: 15),
                      label: const Text('取消'),
                    ),
            ),
        ],
      ),
    );
  }

  /// 选择限速档位。
  Future<void> _pickThrottle(BuildContext context) async {
    final cur = c.throttleBps;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: QtColors.surface,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 14, 16, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '传输限速',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                ),
              ),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '限制本机传输带宽，避免占满 WiFi 影响其他设备上网',
                  style: TextStyle(fontSize: 12, color: QtColors.textMuted),
                ),
              ),
            ),
            for (final p in ThrottlePreset.all)
              ListTile(
                dense: true,
                title: Text(p.label, style: const TextStyle(fontSize: 14)),
                trailing: p.bytesPerSecond == cur
                    ? const Icon(Icons.check, size: 18, color: QtColors.cyan)
                    : null,
                onTap: () async {
                  await c.setThrottleBps(p.bytesPerSecond);
                  if (ctx.mounted) Navigator.of(ctx).pop();
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  static String _size(int bytes) {
    const units = <String>['B', 'KB', 'MB', 'GB'];
    double v = bytes.toDouble();
    var i = 0;
    while (v >= 1024 && i < units.length - 1) {
      v /= 1024;
      i++;
    }
    return i == 0 ? '${bytes}B' : '${v.toStringAsFixed(1)}${units[i]}';
  }
}