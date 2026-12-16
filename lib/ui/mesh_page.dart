import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/mesh_controller.dart';
import '../core/models.dart';
import '../core/theme.dart';
import 'widgets.dart';

/// 组网页：本机信息、在线设备、WiFi Direct、手动添加。
class MeshPage extends StatefulWidget {
  const MeshPage({super.key});

  @override
  State<MeshPage> createState() => _MeshPageState();
}

class _MeshPageState extends State<MeshPage> {
  final MeshController c = MeshController.instance;
  bool _scanning = false;
  List<Map<String, dynamic>> _p2pDevices = const [];

  Future<void> _toast(String msg, {bool error = false}) async {
    if (!mounted) return;
    qtToast(context, msg, error: error);
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: c,
      builder: (context, _) {
        return RefreshIndicator(
          color: QtColors.cyan,
          backgroundColor: QtColors.surface,
          onRefresh: () async {
            await c.refreshNetworkInfo();
            await c.refreshP2pStatus();
          },
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
            children: [
              _statusBar(),
              const QtSectionTitle('本机网络'),
              _selfCard(),
              const QtSectionTitle('在线设备'),
              _peersCard(),
              const QtSectionTitle('附近设备（WiFi 直连）'),
              _p2pCard(),
              const QtSectionTitle('手动添加设备'),
              _manualCard(),
            ],
          ),
        );
      },
    );
  }

  Widget _statusBar() {
    final ok = c.httpRunning;
    return Container(
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: ok
            ? QtColors.success.withValues(alpha: 0.12)
            : QtColors.warning.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: ok ? QtColors.success.withValues(alpha: 0.4) : QtColors.warning.withValues(alpha: 0.5),
        ),
      ),
      child: Row(
        children: [
          QtStatusDot(online: ok),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              c.statusText,
              style: const TextStyle(fontSize: 13, color: QtColors.text),
            ),
          ),
        ],
      ),
    );
  }

  Widget _selfCard() {
    return QtCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: const BoxDecoration(
                  color: QtColors.primary,
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.router, color: Colors.white, size: 22),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      c.deviceName,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      '本机 · ${c.identity.id.length > 8 ? c.identity.id.substring(0, 8) : c.identity.id}',
                      style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
                    ),
                  ],
                ),
              ),
              QtStatusDot(online: c.httpRunning, label: c.httpRunning ? '服务中' : '已停止'),
            ],
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              _kv('HTTP 端口', '${c.actualHttpPort == 0 ? c.httpPort : c.actualHttpPort}'),
              _kv('发现端口', '${c.discoveryPort}'),
              _kv('网卡数量', '${c.ips.length}'),
            ],
          ),
          const SizedBox(height: 12),
          const Text(
            '本机 IP 地址',
            style: TextStyle(fontSize: 12, color: QtColors.textMuted),
          ),
          const SizedBox(height: 6),
          if (c.ips.isEmpty)
            const Text(
              '未获取到 IP，请确认已连接 WiFi 或开启热点',
              style: TextStyle(fontSize: 13, color: QtColors.warning),
            )
          else
            ...c.ips.map(
              (a) => Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: InkWell(
                  onTap: () async {
                    await Clipboard.setData(ClipboardData(text: a.address));
                    await _toast('已复制 ${a.address}');
                  },
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                    decoration: BoxDecoration(
                      color: QtColors.surfaceAlt,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.wifi, size: 15, color: QtColors.cyan),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            a.address,
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              fontFamily: 'monospace',
                            ),
                          ),
                        ),
                        Text(
                          a.iface,
                          style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
                        ),
                        const SizedBox(width: 8),
                        const Icon(Icons.copy, size: 14, color: QtColors.textMuted),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (c.ips.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              '对端浏览器可访问：${c.localUrls.first}',
              style: const TextStyle(fontSize: 12, color: QtColors.textMuted),
            ),
          ],
        ],
      ),
    );
  }

  Widget _kv(String k, String v) => QtKv(label: k, value: v);

  Widget _peersCard() {
    final peers = c.peers;
    return QtCard(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: peers.isEmpty
          ? const QtEmpty(
              icon: Icons.devices_other,
              text: '还没有发现其他设备',
              hint: '两台设备连同一 WiFi，或搜索附近设备、手动输入 IP',
            )
          : Column(
              children: peers
                  .map(
                    (p) => ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                      leading: Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          color: p.online
                              ? QtColors.cyan.withValues(alpha: 0.16)
                              : QtColors.surfaceAlt,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          p.mode == LinkMode.p2p ? Icons.leak_add : Icons.smartphone,
                          size: 19,
                          color: p.online ? QtColors.cyan : QtColors.textMuted,
                        ),
                      ),
                      title: Row(
                        children: [
                          Flexible(
                            child: Text(
                              p.name,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                            decoration: BoxDecoration(
                              color: QtColors.surfaceAlt,
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              p.mode.label,
                              style: const TextStyle(fontSize: 10, color: QtColors.textMuted),
                            ),
                          ),
                        ],
                      ),
                      subtitle: Text(
                        '${p.endpoint} · ${p.online ? "在线" : "离线"}',
                        style: const TextStyle(fontSize: 12, color: QtColors.textMuted),
                      ),
                      trailing: IconButton(
                        icon: const Icon(Icons.more_horiz, color: QtColors.textMuted),
                        onPressed: () => _peerSheet(p),
                      ),
                    ),
                  )
                  .toList(growable: false),
            ),
    );
  }

  Widget _p2pCard() {
    final supported = c.p2pSupported;
    return QtCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                supported ? Icons.leak_add : Icons.leak_remove,
                size: 18,
                color: supported ? QtColors.cyan : QtColors.textMuted,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  supported
                      ? (c.p2pConnected ? 'WiFi 直连已建立' : '本机支持 WiFi 直连')
                      : '本机不支持 WiFi 直连（已降级为局域网 + 手动 IP）',
                  style: const TextStyle(fontSize: 13, color: QtColors.text),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: supported && !_scanning ? _scanP2p : null,
                  icon: _scanning
                      ? const SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : const Icon(Icons.search, size: 17),
                  label: Text(_scanning ? '搜索中…' : '搜索附近设备'),
                ),
              ),
              if (c.p2pConnected) ...[
                const SizedBox(width: 10),
                OutlinedButton(
                  onPressed: () async {
                    await c.p2pDisconnect();
                    await _toast('已断开直连');
                  },
                  child: const Text('断开'),
                ),
              ],
            ],
          ),
          if (_p2pDevices.isNotEmpty) ...[
            const SizedBox(height: 10),
            ..._p2pDevices.map(
              (d) => ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.devices, size: 18, color: QtColors.cyan),
                title: Text(
                  (d['name'] ?? '未知设备').toString(),
                  style: const TextStyle(fontSize: 13),
                ),
                subtitle: Text(
                  (d['address'] ?? '').toString(),
                  style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
                ),
                trailing: TextButton(
                  onPressed: () async {
                    final ok = await c.p2pConnect((d['address'] ?? '').toString());
                    await _toast(
                      ok ? '直连成功' : '直连失败，可改用手动 IP',
                      error: !ok,
                    );
                  },
                  child: const Text('连接'),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _manualCard() {
    return QtCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '输入对端 IP（可带端口，如 192.168.1.8:8089）',
            style: TextStyle(fontSize: 12, color: QtColors.textMuted),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _addrCtrl,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    hintText: '192.168.1.8:8089',
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton(
                onPressed: c.busy
                    ? null
                    : () async {
                        final p = await c.addPeerByAddress(_addrCtrl.text);
                        if (p != null) {
                          _addrCtrl.clear();
                          await _toast('已连接 ${p.name}');
                        } else {
                          await _toast(c.lastError ?? '连接失败', error: true);
                        }
                      },
                child: const Text('连接'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  final TextEditingController _addrCtrl = TextEditingController();

  @override
  void dispose() {
    _addrCtrl.dispose();
    super.dispose();
  }

  Future<void> _scanP2p() async {
    setState(() => _scanning = true);
    final list = await c.p2pDiscover();
    if (mounted) {
      setState(() {
        _scanning = false;
        _p2pDevices = list;
      });
    }
    if (list.isEmpty) await _toast('附近未发现可直连设备');
  }

  Future<void> _peerSheet(Peer p) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: QtColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      p.name,
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                    ),
                  ),
                  QtStatusDot(online: p.online, label: p.online ? '在线' : '离线'),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                p.endpoint,
                style: const TextStyle(fontSize: 13, color: QtColors.textMuted, fontFamily: 'monospace'),
              ),
              const SizedBox(height: 14),
              ListTile(
                leading: const Icon(Icons.folder_open, color: QtColors.cyan),
                title: const Text('浏览对方共享文件'),
                onTap: () => Navigator.pop(ctx, 'files'),
              ),
              ListTile(
                leading: const Icon(Icons.open_in_browser, color: QtColors.cyan),
                title: const Text('在浏览器打开对方页面'),
                onTap: () => Navigator.pop(ctx, 'web'),
              ),
              ListTile(
                leading: const Icon(Icons.refresh, color: QtColors.cyan),
                title: const Text('刷新在线状态'),
                onTap: () => Navigator.pop(ctx, 'refresh'),
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline, color: QtColors.danger),
                title: const Text('移除此设备'),
                onTap: () => Navigator.pop(ctx, 'remove'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'files':
        Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => RemoteFilesPage(peer: p)),
        );
        break;
      case 'web':
        await Clipboard.setData(
          ClipboardData(text: 'http://${p.ip}:${p.port}/'),
        );
        await _toast('地址已复制，可用浏览器打开');
        break;
      case 'refresh':
        await c.refreshPeer(p);
        await _toast('已刷新');
        break;
      case 'remove':
        c.removePeer(p);
        await _toast('已移除');
        break;
    }
  }
}

/// 浏览对端共享文件并拉取。
class RemoteFilesPage extends StatefulWidget {
  const RemoteFilesPage({super.key, required this.peer});

  final Peer peer;

  @override
  State<RemoteFilesPage> createState() => _RemoteFilesPageState();
}

class _RemoteFilesPageState extends State<RemoteFilesPage> {
  final MeshController c = MeshController.instance;
  List<SharedFile> _files = const [];
  bool _loading = true;
  final Set<String> _pulling = <String>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final list = await c.remoteFiles(widget.peer);
    if (!mounted) return;
    setState(() {
      _files = list;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.peer.name),
        actions: [
          IconButton(
            onPressed: _load,
            icon: const Icon(Icons.refresh),
            tooltip: '刷新',
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator(color: QtColors.cyan))
          : _files.isEmpty
              ? const QtEmpty(
                  icon: Icons.folder_off,
                  text: '对端共享目录为空',
                  hint: '在对方设备导入文件后下拉刷新',
                )
              : RefreshIndicator(
                  color: QtColors.cyan,
                  backgroundColor: QtColors.surface,
                  onRefresh: _load,
                  child: ListView.separated(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 28),
                    itemCount: _files.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (context, i) {
                      final f = _files[i];
                      final pulling = _pulling.contains(f.name);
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
                                    f.sizeLabel,
                                    style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            pulling
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(strokeWidth: 2, color: QtColors.cyan),
                                  )
                                : IconButton(
                                    icon: const Icon(Icons.download, color: QtColors.cyan),
                                    tooltip: '拉取到本机',
                                    onPressed: () async {
                                      setState(() => _pulling.add(f.name));
                                      final ok = await c.pullFile(widget.peer, f);
                                      if (!mounted) return;
                                      setState(() => _pulling.remove(f.name));
                                      qtToast(context, ok ? '已保存 ${f.name}' : '拉取失败', error: !ok);
                                    },
                                  ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
    );
  }
}