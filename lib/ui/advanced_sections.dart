import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/mesh_controller.dart';
import '../core/models.dart';
import '../core/native_bridge.dart';
import '../core/theme.dart';
import 'widgets.dart';

/// 公网中继配置区（frp）。
///
/// 设计理由：
/// - 中继是「跨网络互通」的唯一保底通道，配置必须显式、可见、可回滚；
/// - 令牌默认隐藏（obscure），避免旁人瞄到；
/// - 保存后立即生效，不需要重启 App，用状态点实时反馈成功/失败。
class RelaySection extends StatefulWidget {
  const RelaySection({super.key});

  @override
  State<RelaySection> createState() => _RelaySectionState();
}

class _RelaySectionState extends State<RelaySection> {
  final MeshController c = MeshController.instance;

  late final TextEditingController _addr;
  late final TextEditingController _port;
  late final TextEditingController _token;
  late final TextEditingController _remote;

  bool _enabled = false;
  bool _useTls = false;
  bool _autoStart = true;
  bool _showToken = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final cfg = c.relayConfig;
    _addr = TextEditingController(text: cfg.serverAddr);
    _port = TextEditingController(text: '${cfg.serverPort}');
    _token = TextEditingController(text: cfg.token);
    _remote = TextEditingController(text: '${cfg.remotePort}');
    _enabled = cfg.enabled;
    _useTls = cfg.useTls;
    _autoStart = cfg.autoStart;
  }

  @override
  void dispose() {
    _addr.dispose();
    _port.dispose();
    _token.dispose();
    _remote.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final port = int.tryParse(_port.text.trim());
    final remote = int.tryParse(_remote.text.trim());
    if (_enabled) {
      if (_addr.text.trim().isEmpty) {
        qtToast(context, '请填写中继服务器地址', error: true);
        return;
      }
      if (port == null || port < 1 || port > 65535) {
        qtToast(context, '服务器端口无效', error: true);
        return;
      }
      if (remote == null || remote < 1 || remote > 65535) {
        qtToast(context, '公网端口需 1-65535（由服务器分配）', error: true);
        return;
      }
      if (_token.text.trim().isEmpty) {
        qtToast(context, '请填写中继令牌', error: true);
        return;
      }
    }
    setState(() => _saving = true);
    await c.saveRelayConfig(
      enabled: _enabled,
      serverAddr: _addr.text,
      serverPort: port ?? 5200,
      token: _token.text,
      remotePort: remote ?? 0,
      useTls: _useTls,
      autoStart: _autoStart,
    );
    if (!mounted) return;
    setState(() => _saving = false);
    qtToast(context, c.lastError ?? (_enabled ? '中继已启用' : '中继已关闭'),
        error: c.lastError != null);
  }

  @override
  Widget build(BuildContext context) {
    final relay = c.relay;
    final state = relay.state;
    final color = switch (state) {
      RelayState.running => QtColors.success,
      RelayState.starting || RelayState.reconnecting => QtColors.warning,
      RelayState.failed => QtColors.danger,
      RelayState.disabled => QtColors.textMuted,
    };

    return QtCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.public, size: 17, color: color),
              const SizedBox(width: 8),
              const Text(
                '公网中继（frp）',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
              const Spacer(),
              Text(
                state.label,
                style: TextStyle(fontSize: 12, color: color),
              ),
              Switch(
                value: _enabled,
                onChanged: (v) => setState(() => _enabled = v),
              ),
            ],
          ),
          const SizedBox(height: 2),
          const Text(
            '把本机服务映射到公网服务器，实现跨网络（4G/异地 WiFi）互通',
            style: TextStyle(fontSize: 11, color: QtColors.textMuted),
          ),
          if (relay.lastDetail.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              relay.lastDetail,
              style: TextStyle(fontSize: 11, color: color),
            ),
          ],
          if (_enabled) ...[
            const SizedBox(height: 12),
            _field(
              label: '服务器地址',
              hint: '例如 tunnel.example.com',
              controller: _addr,
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: _field(
                    label: '服务器端口',
                    hint: '5200',
                    controller: _port,
                    number: true,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _field(
                    label: '公网端口',
                    hint: '服务器分配',
                    controller: _remote,
                    number: true,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _token,
              obscureText: !_showToken,
              decoration: InputDecoration(
                labelText: '认证令牌',
                isDense: true,
                suffixIcon: IconButton(
                  icon: Icon(
                    _showToken ? Icons.visibility_off : Icons.visibility,
                    size: 18,
                  ),
                  onPressed: () => setState(() => _showToken = !_showToken),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: _switchRow(
                    'TLS 加密',
                    _useTls,
                    (v) => setState(() => _useTls = v),
                  ),
                ),
                Expanded(
                  child: _switchRow(
                    '启动自动连接',
                    _autoStart,
                    (v) => setState(() => _autoStart = v),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton(
                  onPressed: _saving ? null : _save,
                  child: Text(_saving ? '保存中…' : '保存并生效'),
                ),
              ),
              const SizedBox(width: 10),
              OutlinedButton.icon(
                onPressed: () async {
                  await c.restartRelay();
                  if (!mounted) return;
                  qtToast(context, '已请求重连中继');
                },
                icon: const Icon(Icons.refresh, size: 16),
                label: const Text('重连'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _field({
    required String label,
    required String hint,
    required TextEditingController controller,
    bool number = false,
  }) {
    return TextField(
      controller: controller,
      keyboardType: number ? TextInputType.number : TextInputType.text,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        isDense: true,
      ),
    );
  }

  Widget _switchRow(String label, bool value, ValueChanged<bool> onChanged) {
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: const TextStyle(fontSize: 12, color: QtColors.textMuted),
          ),
        ),
        Switch(value: value, onChanged: onChanged),
      ],
    );
  }
}

/// 多端口转发配置区。
///
/// 用途：本机任意端口 → 对端任意 host:port，把「内网互通」做成通用能力，
/// 例如 8080→对端 8089 网页、13389→对端 3389 远程桌面、15432→对端数据库。
class ForwardSection extends StatelessWidget {
  const ForwardSection({super.key});

  @override
  Widget build(BuildContext context) {
    final c = MeshController.instance;
    final list = c.forwards;
    return QtCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.alt_route, size: 17, color: QtColors.cyan),
              const SizedBox(width: 8),
              const Text(
                '端口转发',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
              const Spacer(),
              Text(
                '${list.where((e) => e.running).length}/${list.length} 运行中',
                style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
              ),
            ],
          ),
          const SizedBox(height: 2),
          const Text(
            '本机端口 → 目标地址，把对端服务映射到本地直接用',
            style: TextStyle(fontSize: 11, color: QtColors.textMuted),
          ),
          if (list.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 14),
              child: Text(
                '暂无转发规则',
                style: TextStyle(fontSize: 12, color: QtColors.textMuted),
              ),
            )
          else
            ...list.map((f) => _ForwardTile(rule: f)),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: () => _addDialog(context, c),
              icon: const Icon(Icons.add, size: 16),
              label: const Text('新增转发规则'),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _addDialog(BuildContext context, MeshController c) async {
    final local = TextEditingController(text: '8080');
    final host = TextEditingController();
    final port = TextEditingController(text: '8089');
    final label = TextEditingController();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: QtColors.surface,
        title: const Text('新增端口转发', style: TextStyle(fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: label,
              decoration: const InputDecoration(
                labelText: '备注（可空）',
                hintText: '例如 对端网页',
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: local,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '本机端口',
                hintText: '1024-65535',
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: host,
              decoration: const InputDecoration(
                labelText: '目标地址',
                hintText: '192.168.1.8 或域名',
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: port,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '目标端口',
                hintText: '8089',
                isDense: true,
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('添加'),
          ),
        ],
      ),
    );

    if (ok != true) {
      local.dispose();
      host.dispose();
      port.dispose();
      label.dispose();
      return;
    }
    final rule = PortForward(
      id: c.newForwardId(),
      label: label.text.trim(),
      localPort: int.tryParse(local.text.trim()) ?? 0,
      targetHost: host.text.trim(),
      targetPort: int.tryParse(port.text.trim()) ?? 0,
    );
    await c.addForward(rule);
    local.dispose();
    host.dispose();
    port.dispose();
    label.dispose();
    if (!context.mounted) return;
    qtToast(
      context,
      c.lastError ?? '已添加 ${rule.localPort} → ${rule.target}',
      error: c.lastError != null,
    );
  }
}

class _ForwardTile extends StatelessWidget {
  const _ForwardTile({required this.rule});

  final PortForward rule;

  @override
  Widget build(BuildContext context) {
    final c = MeshController.instance;
    final ok = rule.running;
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: QtColors.surfaceAlt,
        borderRadius: BorderRadius.circular(9),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              QtStatusDot(online: ok),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${rule.localPort} → ${rule.target}',
                  style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                ),
              ),
              Switch(
                value: rule.enabled,
                onChanged: (v) => c.toggleForward(rule, v),
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline, size: 17),
                tooltip: '删除',
                onPressed: () => _confirmDelete(context, c),
              ),
            ],
          ),
          Row(
            children: [
              if (rule.label.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: Text(
                    rule.label,
                    style: const TextStyle(
                      fontSize: 11,
                      color: QtColors.textMuted,
                    ),
                  ),
                ),
              Text(
                '连接 ${rule.activeConns}/${rule.totalConns} · ${_bytes(rule.bytes)}',
                style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
              ),
            ],
          ),
          if (rule.lastError.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                rule.lastError,
                style: const TextStyle(fontSize: 11, color: QtColors.danger),
              ),
            ),
        ],
      ),
    );
  }

  String _bytes(int v) {
    if (v < 1024) return '${v}B';
    if (v < 1024 * 1024) return '${(v / 1024).toStringAsFixed(1)}KB';
    if (v < 1024 * 1024 * 1024) {
      return '${(v / 1024 / 1024).toStringAsFixed(1)}MB';
    }
    return '${(v / 1024 / 1024 / 1024).toStringAsFixed(2)}GB';
  }

  Future<void> _confirmDelete(BuildContext context, MeshController c) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: QtColors.surface,
        title: const Text('删除转发规则', style: TextStyle(fontSize: 16)),
        content: Text(
          '删除 ${rule.localPort} → ${rule.target}？',
          style: const TextStyle(fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) await c.removeForward(rule.id);
  }
}

/// 后台保活配置区。
///
/// 说明边界（不做虚假承诺）：非系统签名 App 无法阻止厂商 ROM 的一键清理，
/// 这里提供的是 Android 允许范围内最强的组合拳，并引导用户做系统级放行。
class KeepAliveSection extends StatefulWidget {
  const KeepAliveSection({super.key});

  @override
  State<KeepAliveSection> createState() => _KeepAliveSectionState();
}

class _KeepAliveSectionState extends State<KeepAliveSection> {
  final NativeBridge _native = NativeBridge.instance;

  bool _keepAlive = true;
  bool _autoStart = false;
  bool _ignoringBattery = false;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final prefs = await _native.getKeepAlivePrefs();
    final battery = await _native.isIgnoringBattery();
    if (!mounted) return;
    setState(() {
      _keepAlive = prefs['keepAlive'] == true;
      _autoStart = prefs['autoStart'] == true;
      _ignoringBattery = battery;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return QtCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.battery_saver, size: 17, color: QtColors.success),
              const SizedBox(width: 8),
              const Text(
                '后台保活',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
              const Spacer(),
              if (_loading)
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
            ],
          ),
          const SizedBox(height: 2),
          const Text(
            '前台服务常驻 + 被系统回收后自动重建；关闭会立即断开后台互通',
            style: TextStyle(fontSize: 11, color: QtColors.textMuted),
          ),
          const SizedBox(height: 6),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text('前台服务保活', style: TextStyle(fontSize: 13)),
            subtitle: const Text(
              '开启后通知栏常驻一条「组网服务运行中」',
              style: TextStyle(fontSize: 11, color: QtColors.textMuted),
            ),
            value: _keepAlive,
            onChanged: (v) async {
              await _native.setKeepAlive(v);
              if (!mounted) return;
              setState(() => _keepAlive = v);
              qtToast(context, v ? '已开启后台保活' : '已关闭后台保活');
            },
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text('开机自动启动', style: TextStyle(fontSize: 13)),
            subtitle: const Text(
              '开机后自动拉起后台服务，不弹界面',
              style: TextStyle(fontSize: 11, color: QtColors.textMuted),
            ),
            value: _autoStart,
            onChanged: (v) async {
              await _native.setAutoStart(v);
              if (!mounted) return;
              setState(() => _autoStart = v);
              qtToast(context, v ? '已开启开机自启' : '已关闭开机自启');
            },
          ),
          const Divider(height: 18),
          Row(
            children: [
              QtStatusDot(online: _ignoringBattery),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _ignoringBattery ? '已加入电池优化白名单' : '未加入电池优化白名单',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
              TextButton(
                onPressed: () async {
                  await _native.requestIgnoreBattery();
                  await Future<void>.delayed(const Duration(seconds: 1));
                  final ok = await _native.isIgnoringBattery();
                  if (!mounted) return;
                  setState(() => _ignoringBattery = ok);
                  qtToast(
                    context,
                    ok ? '已在白名单' : '请在系统弹窗中允许',
                  );
                },
                child: const Text('去放行', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          const SizedBox(height: 4),
          const Text(
            '提示：国产 ROM 可能仍会清理后台，请在系统「电池/自启动」设置里额外放行本应用。',
            style: TextStyle(fontSize: 11, color: QtColors.warning),
          ),
        ],
      ),
    );
  }
}