import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/mesh_controller.dart';
import '../core/models.dart';
import '../core/native_bridge.dart';
import '../core/theme.dart';
import 'widgets.dart';

/// 单台设备的详情页（v1.12.0）。
///
/// 展示对端基本信息、端口清单、可复制/浏览器打开的 endpoint 列表。
/// 端口清单通过 MeshController.remotePorts(peer) 拉取（走对端 /api/ports）。
class PeerDetailPage extends StatefulWidget {
  const PeerDetailPage({super.key, required this.peer});

  final Peer peer;

  @override
  State<PeerDetailPage> createState() => _PeerDetailPageState();
}

class _PeerDetailPageState extends State<PeerDetailPage> {
  final MeshController c = MeshController.instance;
  List<LocalPortInfo> _ports = const [];
  /// 对端清单来源（v1.13.0）：对端可能只报了自己 App 的端口。
  String _source = 'none';
  bool _loading = true;
  String _loadError = '';
  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadError = '';
    });
    try {
      final snap = await c.remotePortsSnapshot(widget.peer);
      if (!mounted) return;
      setState(() {
        _ports = snap.ports;
        _source = snap.source;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '$e';
      });
    }
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _toast(String msg, {bool error = false}) async {
    if (!mounted) return;
    qtToast(context, msg, error: error);
  }

  Future<void> _copyText(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    await _toast('已复制 $label');
  }

  Future<void> _openInBrowser(String url) async {
    await Clipboard.setData(ClipboardData(text: url));
    final ok = await NativeBridge.instance.openUrl(url);
    if (ok) {
      await _toast('已复制到剪贴板并尝试打开浏览器');
    } else {
      await _toast('已复制 $url，请在浏览器粘贴打开');
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.peer;
    return Scaffold(
      backgroundColor: QtColors.bg,
      appBar: AppBar(
        backgroundColor: QtColors.surface,
        elevation: 0,
        title: Text(
          '设备详情 · ${p.name}',
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh, color: QtColors.cyan),
            onPressed: _loading ? null : _load,
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
        children: [
          // 基本信息卡
          QtCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: QtColors.cyan.withValues(alpha: 0.16),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        p.mode == LinkMode.p2p ? Icons.leak_add : Icons.smartphone,
                        size: 22,
                        color: QtColors.cyan,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            p.name,
                            style: const TextStyle(
                                fontSize: 16, fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '设备 ID · ${p.id.length > 12 ? '${p.id.substring(0, 12)}…' : p.id}',
                            style:
                                const TextStyle(fontSize: 11, color: QtColors.textMuted),
                          ),
                        ],
                      ),
                    ),
                    QtStatusDot(online: p.online, label: p.online ? '在线' : '离线'),
                  ],
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _kvChip('平台', p.platform.isEmpty ? '未知' : p.platform),
                    if (p.model.isNotEmpty) _kvChip('机型', p.model),
                    _kvChip('链路', p.mode.label),
                    if (p.meshIp.isNotEmpty) _kvChip('组网', p.meshIp),
                    if (p.ip.isNotEmpty) _kvChip('实际地址', p.endpoint),
                    if (p.lastRttMs > 0) _kvChip('时延', '${p.lastRttMs}ms'),
                    if (p.fileCount > 0) _kvChip('共享文件', '${p.fileCount} 个'),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: p.ip.isEmpty
                            ? null
                            : () => _copyText(
                                p.ip.isEmpty ? p.meshIp : p.endpoint,
                                '设备地址'),
                        icon: const Icon(Icons.copy, size: 16),
                        label: const Text('复制地址'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: p.ip.isEmpty
                            ? null
                            : () => _openInBrowser('http://${p.ip}:${p.port}/'),
                        icon: const Icon(Icons.open_in_browser, size: 16),
                        label: const Text('打开 Web'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          // 端口清单卡
          QtCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.swap_vert, size: 18, color: QtColors.cyan),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '对方端口清单（${_ports.length} 个）',
                            style: const TextStyle(
                                fontSize: 14, fontWeight: FontWeight.w600),
                          ),
                          // v1.13.0：把来源写清楚，避免用户把「对方只报了
                          // 自身应用端口」误当成「对方机器上只有这几个端口」。
                          if (!_loading && _loadError.isEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                LocalPortsSnapshot(ports: _ports, source: _source)
                                    .sourceLabel,
                                style: const TextStyle(
                                    fontSize: 11, color: QtColors.textMuted),
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (_loading)
                      const SizedBox(
                        width: 14,
                        height: 14,
                        child:
                            CircularProgressIndicator(strokeWidth: 2, color: QtColors.cyan),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                if (_loading)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Center(
                        child:
                            CircularProgressIndicator(color: QtColors.cyan)),
                  )
                else if (_loadError.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      '获取端口清单失败：$_loadError',
                      style: const TextStyle(
                          fontSize: 12.5, color: QtColors.danger),
                    ),
                  )
                else if (_ports.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      _source == 'own'
                          ? '对方只上报了自身应用端口，当前为空'
                          : '对方未上报任何端口（也可能没授权 Shizuku 读不到系统端口表）',
                      style: const TextStyle(
                          fontSize: 12.5, color: QtColors.textMuted),
                    ),
                  )
                else
                  ..._ports.map((port) => _portRow(port, p)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _kvChip(String label, String value) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: QtColors.surfaceAlt,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, style: const TextStyle(fontSize: 11, color: QtColors.textMuted)),
          const SizedBox(width: 6),
          Text(
            value,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Widget _portRow(LocalPortInfo port, Peer peer) {
    final host = peer.ip.isNotEmpty ? peer.ip : peer.meshIp;
    final ep = host.isNotEmpty ? '$host:${port.port}' : port.endpoint;
    return _PeerPortTile(
      port: port,
      endpoint: ep,
      host: host,
      peerHttpPort: peer.port,
      onCopy: () => _copyText(ep, ep),
      onOpen: () => _openInBrowser(port.urlFor(host)),
    );
  }
}

/// 单条对端端口（v1.14.0）。
///
/// 用户诉求原文：「对方可看到 APP图标 名称 列表 显示不全 IP:端口 APP包名 图标」，
/// 所以这里把原来的单行（协议 + ip:port + 被省略号截断的 10px 归属）改成三行：
/// 第一行 图标 + 应用名 + 协议徽标，第二行 ip:端口（等宽），第三行包名（可换行）。
///
/// 为什么要做成 StatefulWidget：图标要走网络按需拉（GET 对端 /api/icon），
/// 拉取是异步的，必须各自持有状态，否则整页 setState 会让 30 行一起重建。
class _PeerPortTile extends StatefulWidget {
  const _PeerPortTile({
    required this.port,
    required this.endpoint,
    required this.host,
    required this.peerHttpPort,
    required this.onCopy,
    required this.onOpen,
  });

  final LocalPortInfo port;
  final String endpoint;
  final String host;

  /// 对端 HTTP 服务端口（用于拉图标），不是本条端口。
  final int peerHttpPort;
  final VoidCallback onCopy;
  final VoidCallback onOpen;

  @override
  State<_PeerPortTile> createState() => _PeerPortTileState();
}

class _PeerPortTileState extends State<_PeerPortTile> {
  final MeshController c = MeshController.instance;

  /// 图标 PNG 字节；null = 还没有/拿不到（渲染占位图标）。
  Uint8List? _icon;
  bool _asked = false;

  @override
  void initState() {
    super.initState();
    _loadIcon();
  }

  Future<void> _loadIcon() async {
    if (_asked) return;
    _asked = true;
    final pkg = widget.port.owner;
    // 本应用端口用本地图标语义即可，不必走网络（owner 为空也一样）。
    if (pkg.isEmpty) return;
    List<int>? bytes;
    try {
      bytes = await c.remoteIconByPkg(widget.host, widget.peerHttpPort, pkg);
    } catch (_) {
      bytes = null;
    }
    if (!mounted || bytes == null || bytes.isEmpty) return;
    setState(() => _icon = Uint8List.fromList(bytes!));
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.port;
    final udp = p.protocol == 'udp';
    final accent = udp ? QtColors.warning : QtColors.cyan;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: InkWell(
        onTap: widget.onCopy,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.fromLTRB(10, 9, 6, 9),
          decoration: BoxDecoration(
            color: QtColors.surfaceAlt,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 应用图标：拉到就显示真实图标，否则用协议色占位块。
              ClipRRect(
                borderRadius: BorderRadius.circular(7),
                child: SizedBox(
                  width: 34,
                  height: 34,
                  child: _icon != null
                      ? Image.memory(
                          _icon!,
                          width: 34,
                          height: 34,
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                          errorBuilder: (_, _, _) => _iconPlaceholder(accent, udp),
                        )
                      : _iconPlaceholder(accent, udp),
                ),
              ),
              const SizedBox(width: 9),
              // 文本区：三行分别给 应用名 / ip:端口 / 包名，绝不互相挤到省略。
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            p.appLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: QtColors.text,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          padding:
                              const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: 0.18),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            p.protocol.toUpperCase(),
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w700,
                              color: accent,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      widget.endpoint,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                        color: QtColors.cyan,
                      ),
                    ),
                    const SizedBox(height: 2),
                    // 包名完整展示（允许折两行），不再被截断成看不懂的半截。
                    Text(
                      p.owner.isEmpty ? '归属未知（未授权 Shizuku 时读不到 uid→包名）' : p.owner,
                      maxLines: 2,
                      softWrap: true,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 10.5,
                        height: 1.3,
                        color: QtColors.textMuted,
                      ),
                    ),
                  ],
                ),
              ),
              // 操作按钮竖排，避免和文本抢宽度。
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    iconSize: 16,
                    padding: const EdgeInsets.all(4),
                    constraints: const BoxConstraints(),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.copy, color: QtColors.textMuted),
                    onPressed: widget.onCopy,
                    tooltip: '复制 ${widget.endpoint}',
                  ),
                  const SizedBox(height: 2),
                  IconButton(
                    iconSize: 16,
                    padding: const EdgeInsets.all(4),
                    constraints: const BoxConstraints(),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.open_in_new, color: QtColors.cyan),
                    onPressed: widget.onOpen,
                    tooltip: '浏览器打开',
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 图标占位：协议色底 + UDP/TCP 语义小图标。
  Widget _iconPlaceholder(Color accent, bool udp) {
    return Container(
      color: accent.withValues(alpha: 0.16),
      child: Icon(
        udp ? Icons.wifi_tethering : Icons.dns_outlined,
        size: 18,
        color: accent,
      ),
    );
  }
}
