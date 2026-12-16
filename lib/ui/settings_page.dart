import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/mesh_controller.dart';
import '../core/theme.dart';
import 'advanced_sections.dart';
import 'system_sections.dart';
import 'widgets.dart';

/// 设置页：设备名、端口、服务状态、系统信息。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final MeshController c = MeshController.instance;
  late final TextEditingController _nameCtrl =
      TextEditingController(text: c.identity.name);

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: c,
      builder: (context, _) {
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 28),
          children: [
            const QtSectionTitle('设备身份'),
            QtCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '设备名（对端看到的名字）',
                    style: TextStyle(fontSize: 12, color: QtColors.textMuted),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _nameCtrl,
                          maxLength: 24,
                          decoration: const InputDecoration(
                            hintText: '例如：綦桐的手机',
                            isDense: true,
                            counterText: '',
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      FilledButton(
                        onPressed: () async {
                          await c.setDeviceName(_nameCtrl.text);
                          if (!mounted) return;
                          qtToast(
                            context,
                            c.lastError ?? '已保存设备名',
                            error: c.lastError != null,
                          );
                        },
                        child: const Text('保存'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  _row('设备 ID', c.identity.id, mono: true),
                ],
              ),
            ),
            const QtSectionTitle('服务端口'),
            QtCard(
              child: Column(
                children: [
                  _portRow(
                    label: 'HTTP 端口',
                    hint: '对端通过该端口访问 API / Web 页面',
                    current: c.actualHttpPort == 0 ? c.httpPort : c.actualHttpPort,
                    onSet: (p) => c.setHttpPort(p),
                  ),
                  const Divider(height: 22),
                  _portRow(
                    label: '发现端口（UDP）',
                    hint: '两台设备需一致才能自动发现',
                    current: c.discoveryPort,
                    onSet: (p) => c.setDiscoveryPort(p),
                  ),
                ],
              ),
            ),
            const QtSectionTitle('服务状态'),
            QtCard(
              child: Column(
                children: [
                  _statusRow('HTTP 服务', c.httpRunning, '端口 ${c.actualHttpPort}'),
                  const SizedBox(height: 10),
                  _statusRow('UDP 发现', c.discoveryRunning, '端口 ${c.discoveryPort}'),
                  const SizedBox(height: 10),
                  _statusRow(
                    'WiFi 直连',
                    c.p2pSupported,
                    c.p2pSupported ? (c.p2pConnected ? '已连接' : '可用') : '不支持',
                  ),
                  const SizedBox(height: 14),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: c.busy ? null : () => c.restartServices(),
                      icon: const Icon(Icons.restart_alt, size: 17),
                      label: const Text('重启服务'),
                    ),
                  ),
                ],
              ),
            ),
            const QtSectionTitle('跨网络互通'),
            const RelaySection(),
            const QtSectionTitle('内网端口映射'),
            const ForwardSection(),
            const QtSectionTitle('后台运行'),
            const KeepAliveSection(),
            const SystemSection(),
            const QtSectionTitle('本机地址'),
            QtCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (c.ips.isEmpty)
                    const Text(
                      '暂无 IP 地址',
                      style: TextStyle(fontSize: 13, color: QtColors.warning),
                    )
                  else
                    ...c.ips.map(
                      (a) => Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 74,
                              child: Text(
                                a.iface,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: QtColors.textMuted,
                                ),
                              ),
                            ),
                            Expanded(
                              child: Text(
                                '${a.address}/${a.prefixLength}',
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontFamily: 'monospace',
                                ),
                              ),
                            ),
                            IconButton(
                              icon: const Icon(Icons.copy, size: 15),
                              onPressed: () async {
                                await Clipboard.setData(
                                  ClipboardData(text: a.address),
                                );
                                if (!mounted) return;
                                qtToast(context, '已复制 ${a.address}');
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                  const SizedBox(height: 4),
                  OutlinedButton.icon(
                    onPressed: () async {
                      await c.refreshNetworkInfo();
                      if (!mounted) return;
                      qtToast(context, '已刷新网络信息');
                    },
                    icon: const Icon(Icons.refresh, size: 16),
                    label: const Text('刷新网络信息'),
                  ),
                ],
              ),
            ),
            const QtSectionTitle('网页控制台'),
            QtCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '用手机浏览器打开与电脑端完全一致的控制台，可查看设备、'
                    '传文件、调限速、开关网络共享。仅本机 127.0.0.1 可访问。',
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.5,
                      color: QtColors.textMuted,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          c.webConsoleUrl.isEmpty ? '服务未运行' : c.webConsoleUrl,
                          style: const TextStyle(
                            fontSize: 12,
                            fontFamily: 'monospace',
                            color: QtColors.cyan,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        onPressed: c.httpRunning
                            ? () async {
                                final ok = await c.openWebConsole();
                                if (!context.mounted) return;
                                qtToast(context, ok ? '已打开控制台' : '打开失败，请检查浏览器');
                              }
                            : null,
                        icon: const Icon(Icons.open_in_browser, size: 16),
                        label: const Text('打开控制台'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: () async {
                      final ok = await c.openSharedDirPath();
                      if (!context.mounted) return;
                      qtToast(context, ok ? '已打开共享目录' : '共享目录路径已复制');
                    },
                    icon: const Icon(Icons.folder_open, size: 16),
                    label: const Text('打开共享目录'),
                  ),
                ],
              ),
            ),
            const QtSectionTitle('关于'),
            QtCard(
              child: Column(
                children: [
                  _row('应用名称', '綦桐设备端到端组网'),
                  _row('版本', MeshController.appVersion),
                  _row('协议版本', 'rev 1'),
                  _row('共享目录', c.store.sharedDir.path, mono: true),
                  _row('在线设备', '${c.onlinePeers.length} 台'),
                ],
              ),
            ),
            const SizedBox(height: 18),
            const Center(
              child: Text(
                '同一 WiFi 自动发现 · 附近设备直连 · 手动 IP 兜底',
                style: TextStyle(fontSize: 11, color: QtColors.border),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _row(String k, String v, {bool mono = false}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 92,
            child: Text(
              k,
              style: const TextStyle(fontSize: 12, color: QtColors.textMuted),
            ),
          ),
          Expanded(
            child: Text(
              v,
              style: TextStyle(
                fontSize: mono ? 11 : 13,
                fontFamily: mono ? 'monospace' : null,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _statusRow(String label, bool ok, String detail) {
    return Row(
      children: [
        QtStatusDot(online: ok),
        const SizedBox(width: 9),
        Text(label, style: const TextStyle(fontSize: 13)),
        const Spacer(),
        Text(
          detail,
          style: const TextStyle(fontSize: 12, color: QtColors.textMuted),
        ),
      ],
    );
  }

  Widget _portRow({
    required String label,
    required String hint,
    required int current,
    required Future<bool> Function(int) onSet,
  }) {
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: const TextStyle(fontSize: 13)),
              const SizedBox(height: 2),
              Text(
                hint,
                style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
              ),
            ],
          ),
        ),
        const SizedBox(width: 10),
        OutlinedButton(
          onPressed: () => _editPort(label, current, onSet),
          child: Text('$current'),
        ),
      ],
    );
  }

  Future<void> _editPort(
    String label,
    int current,
    Future<bool> Function(int) onSet,
  ) async {
    final ctrl = TextEditingController(text: '$current');
    final result = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: QtColors.surface,
        title: Text('修改$label', style: const TextStyle(fontSize: 16)),
        content: TextField(
          controller: ctrl,
          keyboardType: TextInputType.number,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '1024-65535',
            isDense: true,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final p = int.tryParse(ctrl.text.trim());
              Navigator.pop(ctx, p);
            },
            child: const Text('确定'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (result == null || !mounted) return;
    final ok = await onSet(result);
    if (!mounted) return;
    qtToast(
      context,
      ok ? '$label 已切换为 $result' : (c.lastError ?? '修改失败'),
      error: !ok,
    );
  }
}