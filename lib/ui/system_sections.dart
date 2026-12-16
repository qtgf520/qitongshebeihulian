import 'package:flutter/material.dart';

import '../core/mesh_controller.dart';
import '../core/theme.dart';
import 'permission_guide.dart';
import 'widgets.dart';

/// 系统集成设置区块。
///
/// 覆盖用户 v1.3.0 诉求里的四项「系统级」能力：
/// 1. 隐藏多任务（从最近任务列表消失，但仍在通知栏常驻）；
/// 2. 外部共享目录（SAF 授权系统任意文件夹加入共享，不再只能用 App 私有目录）；
/// 3. 控制中心磁贴（引导 + 一键刷新状态）；
/// 4. 一键修复组网（手动触发 socket 重建，兜底自动重连失效的场景）。
class SystemSection extends StatefulWidget {
  const SystemSection({super.key});

  @override
  State<SystemSection> createState() => _SystemSectionState();
}

class _SystemSectionState extends State<SystemSection> {
  final MeshController c = MeshController.instance;

  bool _hideRecents = false;
  bool _loading = true;
  List<String> _extraDirs = const [];
  bool _fixing = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final hide = await c.native.getHideFromRecents();
    final dirs = await c.native.listExtraSharedDirs();
    if (!mounted) return;
    setState(() {
      _hideRecents = hide;
      _extraDirs = dirs;
      _loading = false;
    });
  }

  /// 把 SAF tree URI 转成人能看懂的简短标签。
  ///
  /// 形态：`content://com.android.externalstorage.documents/tree/primary%3ADCIM`
  /// 取最后一段并 URL 解码，展示成「primary:DCIM」这种就能认出来。
  static String _dirLabel(String uri) {
    var s = uri;
    final i = s.lastIndexOf('/');
    if (i >= 0) s = s.substring(i + 1);
    try {
      s = Uri.decodeComponent(s);
    } catch (_) {}
    return s.isEmpty ? uri : s;
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: c,
      builder: (context, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const QtSectionTitle('系统集成'),
            QtCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.visibility_off_outlined,
                          size: 18, color: QtColors.cyan),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text('隐藏多任务',
                            style: TextStyle(
                                fontSize: 14, fontWeight: FontWeight.w600)),
                      ),
                      if (_loading)
                        const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      else
                        Switch(
                          value: _hideRecents,
                          onChanged: (v) async {
                            final ok = await c.native.setHideFromRecents(v);
                            if (!mounted) return;
                            setState(() => _hideRecents = ok ? v : _hideRecents);
                            qtToast(
                              context,
                              ok
                                  ? (v
                                      ? '已从最近任务隐藏（通知栏仍常驻）'
                                      : '已恢复到最近任务列表')
                                  : '设置失败，部分 ROM 不允许运行时修改',
                              error: !ok,
                            );
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  const Text(
                    '开启后，本 App 不出现在「最近任务」里，但通知栏图标照常保留、'
                    '后台服务照常运行。适合不想被别人看到正在挂组网设备的场景。',
                    style: TextStyle(
                        fontSize: 12, height: 1.5, color: QtColors.textMuted),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            QtCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.folder_shared_outlined,
                          size: 18, color: QtColors.cyan),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text('外部共享目录',
                            style: TextStyle(
                                fontSize: 14, fontWeight: FontWeight.w600)),
                      ),
                      Text(
                        '${_extraDirs.length} 个',
                        style: const TextStyle(
                            fontSize: 12, color: QtColors.textMuted),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  const Text(
                    '除了 App 内置共享目录，还能把手机里任意文件夹（如 DCIM、Download）'
                    '授权进来，对端就能直接看到里面的文件。授权一次永久有效。',
                    style: TextStyle(
                        fontSize: 12, height: 1.5, color: QtColors.textMuted),
                  ),
                  if (_extraDirs.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    ..._extraDirs.map(
                      (u) => Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 8),
                          decoration: BoxDecoration(
                            color: QtColors.surfaceAlt,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Row(
                            children: [
                              const Icon(Icons.folder,
                                  size: 14, color: QtColors.cyan),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Text(
                                  _dirLabel(u),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 12, fontFamily: 'monospace'),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () async {
                            final files = await c.native.pickShareDir();
                            if (!mounted) return;
                            final dirs = await c.native.listExtraSharedDirs();
                            if (!mounted) return;
                            setState(() => _extraDirs = dirs);
                            qtToast(
                              context,
                              files.isEmpty
                                  ? '未选择目录，或所选目录为空'
                                  : '已授权，读到 ${files.length} 个文件',
                            );
                          },
                          icon: const Icon(Icons.add, size: 16),
                          label: const Text('授权目录'),
                        ),
                      ),
                      if (_extraDirs.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed: () async {
                            final ok = await qtConfirm(
                              context,
                              title: '清空外部目录',
                              content: '确定撤销全部外部共享目录授权？',
                              okText: '撤销',
                              danger: true,
                            );
                            if (!ok || !mounted) return;
                            await c.native.clearExtraSharedDirs();
                            if (!mounted) return;
                            setState(() => _extraDirs = const []);
                            qtToast(context, '已清空外部目录授权');
                          },
                          child: const Text('清空'),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            QtCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        c.netConnected ? Icons.wifi : Icons.wifi_off,
                        size: 18,
                        color: c.netConnected ? QtColors.success : QtColors.warning,
                      ),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text('网络与组网修复',
                            style: TextStyle(
                                fontSize: 14, fontWeight: FontWeight.w600)),
                      ),
                      QtStatusDot(
                        online: c.netConnected,
                        label: _netLabel(c.netKind),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Text(
                    c.netConnected
                        ? '当前网络：${_netLabel(c.netKind)}。断网重连、切换 WiFi、开关热点后'
                            '组网会自动重建，一般不需要手动点。'
                        : '当前无网络。恢复网络后组网会自动重建，也可手动点一次强制修复。',
                    style: const TextStyle(
                        fontSize: 12, height: 1.5, color: QtColors.textMuted),
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _fixing
                          ? null
                          : () async {
                              setState(() => _fixing = true);
                              await c.repairNetwork();
                              if (!mounted) return;
                              setState(() => _fixing = false);
                              qtToast(
                                context,
                                c.lastError ?? '组网已重建（端口 ${c.actualHttpPort}）',
                                error: c.lastError != null,
                              );
                            },
                      icon: _fixing
                          ? const SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(
                                  strokeWidth: 2, color: Colors.white),
                            )
                          : const Icon(Icons.build_circle_outlined, size: 18),
                      label: Text(_fixing ? '正在重建…' : '一键修复组网'),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            QtCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.dashboard_customize_outlined,
                          size: 18, color: QtColors.cyan),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text('控制中心磁贴',
                            style: TextStyle(
                                fontSize: 14, fontWeight: FontWeight.w600)),
                      ),
                      TextButton(
                        onPressed: () async {
                          await c.native.syncTile();
                          if (!mounted) return;
                          qtToast(context, '已请求系统刷新磁贴状态');
                        },
                        child: const Text('刷新'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  const Text(
                    '1. 从屏幕顶部下拉两次，展开控制中心\n'
                    '2. 点右上角「编辑」或铅笔图标\n'
                    '3. 在可用磁贴里找到「綦桐组网」，拖到上面\n'
                    '4. 以后在控制中心一键启停组网，磁贴会显示真实开关状态',
                    style: TextStyle(
                        fontSize: 12, height: 1.6, color: QtColors.textMuted),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            QtCard(
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.security, color: QtColors.cyan),
                title: const Text('权限检查', style: TextStyle(fontSize: 14)),
                subtitle: const Text(
                  '逐项查看通知、附近设备、蓝牙、电池白名单的真实授权状态',
                  style: TextStyle(fontSize: 11.5, color: QtColors.textMuted),
                ),
                trailing: const Icon(Icons.chevron_right,
                    size: 20, color: QtColors.textMuted),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => const PermissionGuidePage(),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  static String _netLabel(String kind) {
    switch (kind) {
      case 'wifi':
        return 'WiFi';
      case 'cell':
        return '移动数据';
      case 'eth':
        return '有线网络';
      case 'other':
        return '其他网络';
      default:
        return '未连接';
    }
  }
}