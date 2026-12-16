import 'package:flutter/material.dart';

import '../core/mesh_controller.dart';
import '../core/models.dart';
import '../core/theme.dart';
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
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
              child: Row(
                children: [
                  Text(
                    '共 ${list.length} 条记录',
                    style: const TextStyle(fontSize: 13, color: QtColors.textMuted),
                  ),
                  const Spacer(),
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
        ],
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