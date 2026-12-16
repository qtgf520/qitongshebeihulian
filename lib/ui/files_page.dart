import 'package:flutter/material.dart';

import '../core/mesh_controller.dart';
import '../core/models.dart';
import '../core/theme.dart';
import 'widgets.dart';

/// 文件页：本机共享目录 + 推送给对端。
class FilesPage extends StatefulWidget {
  const FilesPage({super.key});

  @override
  State<FilesPage> createState() => _FilesPageState();
}

class _FilesPageState extends State<FilesPage> {
  final MeshController c = MeshController.instance;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: c,
      builder: (context, _) {
        return Column(
          children: [
            _header(),
            Expanded(
              child: RefreshIndicator(
                color: QtColors.cyan,
                backgroundColor: QtColors.surface,
                onRefresh: c.refreshFiles,
                child: c.files.isEmpty
                    ? ListView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        children: const [
                          SizedBox(height: 60),
                          QtEmpty(
                            icon: Icons.folder_open,
                            text: '共享目录为空',
                            hint: '点上方「导入文件」，或由对端推送过来',
                          ),
                        ],
                      )
                    : ListView.separated(
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                        itemCount: c.files.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 8),
                        itemBuilder: (context, i) => _fileTile(c.files[i]),
                      ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '共享目录 · ${c.files.length} 个文件',
                  style: const TextStyle(fontSize: 13, color: QtColors.textMuted),
                ),
                const SizedBox(height: 2),
                Text(
                  '对端可通过 ${c.localUrls.isEmpty ? "本机IP" : c.localUrls.first}api/files 访问',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11, color: QtColors.border),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          FilledButton.icon(
            onPressed: () async {
              final n = await c.pickAndShare();
              if (!mounted) return;
              if (n > 0) {
                qtToast(context, '已导入 $n 个文件');
              } else {
                qtToast(context, '未选择文件', error: true);
              }
            },
            icon: const Icon(Icons.add, size: 17),
            label: const Text('导入文件'),
          ),
        ],
      ),
    );
  }

  Widget _fileTile(SharedFile f) {
    final peers = c.onlinePeers;
    return QtCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      child: Row(
        children: [
          const Icon(Icons.insert_drive_file, size: 20, color: QtColors.cyan),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  f.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13.5),
                ),
                Text(
                  '${f.sizeLabel} · ${_fmtTime(f.modified)}',
                  style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          IconButton(
            icon: const Icon(Icons.send, size: 19, color: QtColors.cyan),
            tooltip: peers.isEmpty ? '暂无在线设备' : '发送给对端',
            onPressed: peers.isEmpty
                ? null
                : () => _sendSheet(f, peers),
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline, size: 19, color: QtColors.textMuted),
            tooltip: '删除',
            onPressed: () async {
              final ok = await qtConfirm(
                context,
                title: '删除文件',
                content: '确定从共享目录删除「${f.name}」？',
                okText: '删除',
                danger: true,
              );
              if (!ok) return;
              await c.deleteShared(f.name);
              if (!mounted) return;
              qtToast(context, '已删除');
            },
          ),
        ],
      ),
    );
  }

  Future<void> _sendSheet(SharedFile f, List<Peer> peers) async {
    final target = await showModalBottomSheet<Peer>(
      context: context,
      backgroundColor: QtColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '发送「${f.name}」到',
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              ...peers.map(
                (p) => ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.smartphone, color: QtColors.cyan),
                  title: Text(p.name, style: const TextStyle(fontSize: 14)),
                  subtitle: Text(
                    p.endpoint,
                    style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
                  ),
                  onTap: () => Navigator.pop(ctx, p),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (target == null || !mounted) return;
    qtToast(context, '正在发送 ${f.name} → ${target.name}');
    final ok = await c.pushFile(target, f);
    if (!mounted) return;
    qtToast(context, ok ? '发送成功' : '发送失败', error: !ok);
  }

  static String _fmtTime(DateTime t) {
    final n = DateTime.now();
    if (t.year == n.year && t.month == n.month && t.day == n.day) {
      return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    }
    return '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
  }
}