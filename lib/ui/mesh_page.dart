import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/mesh_controller.dart';
import '../core/models.dart';
import '../core/theme.dart';
import 'peer_detail_page.dart';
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

  /// 共享热点开关进行中（防重复点击）。
  bool _busyShare = false;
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
              const QtSectionTitle('发现与连接'),
              _discoverCard(),
              QtSectionTitle(
                  '在线设备（${c.onlinePeers.length}/${c.peers.length}）'),
              _peersCard(),
              if (c.netSharingActive) ...[
                const QtSectionTitle('网络共享（本机作出口）'),
                _shareProxyCard(),
              ],
              const QtSectionTitle('共享热点（P2P 独立网络）'),
              _p2pShareCard(),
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
    // v1.14.0：用户主动退出后状态栏必须给「重新开启」入口，
    // 否则从通知栏退出后回到 App 只能看到一片「已停止」，无从恢复。
    final stoppedByUser = c.userStopped && !ok;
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
          if (stoppedByUser)
            TextButton.icon(
              onPressed: () async {
                await c.startMesh();
                await c.native.startForegroundService();
                await _toast('组网已重新开启');
              },
              icon: const Icon(Icons.play_arrow, size: 16),
              label: const Text('开启'),
              style: TextButton.styleFrom(
                foregroundColor: QtColors.cyan,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                visualDensity: VisualDensity.compact,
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
          const SizedBox(height: 16),
          _localPortsSection(),
        ],
      ),
    );
  }

  /// 本机端口清单区（v1.12.0 / v1.13.0）。
  ///
  /// 自动列本机所有监听端口（/proc/net/tcp+udp），每项可点复制 ip:port、
  /// 可浏览器直接打开；对端设备详情页靠 /api/ports 拿同一份清单。
  ///
  /// v1.13.0：Android 10+ SELinux 拒绝普通 App 读 /proc/net，
  /// 所以这里必须展示「来源」，拿不到全量时给 Shizuku 授权引导，
  /// 否则用户只会看到几个自己 App 的端口、以为功能坏了。
  Widget _localPortsSection() {
    final ports = c.localPorts;
    final exposed = ports.where((e) => e.exposed).toList(growable: false);
    final full = c.portsFull;
    final srcLabel = c.portsSourceLabel;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(Icons.swap_vert, size: 16, color: QtColors.cyan),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '本机端口（${ports.length}）'
                '${exposed.isEmpty ? '' : ' · 对外 ${exposed.length}'}',
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            GestureDetector(
              onTap: () async {
                await c.refreshLocalPorts();
                await _toast('已刷新本机端口');
              },
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.refresh, size: 13, color: QtColors.cyan),
                    SizedBox(width: 3),
                    Text('刷新',
                        style: TextStyle(fontSize: 11.5, color: QtColors.cyan)),
                  ],
                ),
              ),
            ),
          ],
        ),
const SizedBox(height: 4),
        Text(
          full
              ? '来源：$srcLabel · 对端设备在「设备详情」里能看同一份清单、复制或直接打开'
              : '来源：$srcLabel',
          style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
        ),
        // 未拿到全量系统端口表时的引导（v1.13.0）：
        // Android 10+ 普通 App 读不到 /proc/net（SELinux 拒绝 untrusted_app），
        // 必须经 Shizuku 以 shell 身份读，所以这里给一键授权入口。
        if (!full) ..._shizukuHint(),
        const SizedBox(height: 8),
        if (ports.isEmpty)
          Text(
            full
                ? '系统端口表里没有监听中的 TCP / UDP 端口'
                : '暂未取到端口，且本应用当前没有监听中的服务端口',
            style: const TextStyle(fontSize: 12, color: QtColors.textMuted),
          )
        else ...ports.map((p) => _portRow(p)),
      ],
    );
  }

  /// Shizuku 引导区（v1.13.0）：按「未装 / 未授权 / 服务未启动」给不同按钮。
  List<Widget> _shizukuHint() {
    final st = c.shizukuState;
    final installed = c.shizukuInstalledNow;
    final binderAlive = st['binderAlive'] == true;
    final permission = st['permission'];
    // permission: 0=已授权 1=未授权 2=binder 不在
    final denied = permission == 1;
    String msg;
    Widget action;
    if (!installed) {
      msg = '看不到全机端口：Android 10+ 需要 Shizuku 授权才能读系统端口表。本机还没装 Shizuku。';
      action = _hintButton('去安装 Shizuku', () => c.openShizuku());
    } else if (!binderAlive) {
      msg = 'Shizuku 已安装但服务未运行，先在 Shizuku App 里启动服务（开启无线调试或 ADB）。';
      action = _hintButton('打开 Shizuku', () => c.openShizuku());
    } else if (denied) {
      msg = 'Shizuku 已就绪，授权后就能看到本机全部监听端口。';
      action = _hintButton('授权 Shizuku', () async {
        final ok = await c.requestShizukuPermission();
        await _toast(ok ? '已请求授权，授权后端口会自动刷新' : '未能弹出授权框，请检查 Shizuku',
            error: !ok);
      });
    } else {
      msg = '当前只列出本应用自己的服务端口（系统端口表未取到）。';
      action = _hintButton('重新读取', () async {
        await c.refreshShizukuStatus();
        await c.refreshLocalPorts();
        await _toast('已重新读取');
      });
    }
    return [
      const SizedBox(height: 6),
      Container(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
        decoration: BoxDecoration(
          color: QtColors.warning.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            const Icon(Icons.info_outline, size: 14, color: QtColors.warning),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                msg,
                style: const TextStyle(fontSize: 11.5, color: QtColors.textMuted),
              ),
            ),
            const SizedBox(width: 6),
            action,
          ],
        ),
      ),
    ];
  }

  Widget _hintButton(String label, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: QtColors.cyan.withValues(alpha: 0.16),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          label,
          style: const TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: QtColors.cyan,
          ),
        ),
      ),
    );
  }

  /// 本机端口行（v1.14.0 与对端详情页统一为三行式）。
  ///
  /// 与对端页保持一致的信息层级：应用名 / ip:端口 / 包名，
  /// 本机不需要拉图标（自己包名直接查本地，走 NativeBridge.appIcon 也行，
  /// 但本机列表 30 条逐条解码 PNG 会拖慢首帧，改为协议色占位 + 应用名区分）。
  Widget _portRow(LocalPortInfo p) {
    final host = c.ips.isEmpty ? '' : c.ips.first.address;
    final ep = host.isEmpty ? p.endpoint : '$host:${p.port}';
    final udp = p.protocol == 'udp';
    final accent = udp ? QtColors.warning : QtColors.cyan;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: InkWell(
        onTap: () async {
          await Clipboard.setData(ClipboardData(text: ep));
          await _toast('已复制 $ep');
        },
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.fromLTRB(9, 8, 4, 8),
          decoration: BoxDecoration(
            color: QtColors.surfaceAlt,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Icon(
                  udp ? Icons.wifi_tethering : Icons.dns_outlined,
                  size: 16,
                  color: accent,
                ),
              ),
              const SizedBox(width: 8),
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
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 5),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 5, vertical: 1),
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: 0.18),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            p.protocol.toUpperCase(),
                            style: TextStyle(
                              fontSize: 9,
                              fontWeight: FontWeight.w700,
                              color: accent,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      ep,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                        color: QtColors.cyan,
                      ),
                    ),
                    if (p.owner.isNotEmpty) ...[
                      const SizedBox(height: 1),
                      Text(
                        p.owner,
                        maxLines: 2,
                        softWrap: true,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 10,
                          height: 1.3,
                          color: QtColors.textMuted,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              IconButton(
                iconSize: 15,
                padding: const EdgeInsets.all(4),
                constraints: const BoxConstraints(),
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.copy, color: QtColors.textMuted),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: ep));
                  await _toast('已复制 $ep');
                },
              ),
              IconButton(
                iconSize: 15,
                padding: const EdgeInsets.all(4),
                constraints: const BoxConstraints(),
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.open_in_new, color: QtColors.cyan),
                onPressed: () async {
                  final url = p.urlFor(host.isEmpty ? '127.0.0.1' : host);
                  await c.native.openUrl(url);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _kv(String k, String v) => QtKv(label: k, value: v);

  /// 发现与连接：一键查找设备 + 自动连接开关 + 本机虚拟 IP。
  Widget _discoverCard() {
    final scanning = c.scanning;
    return QtCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.travel_explore, size: 18, color: QtColors.cyan),
              const SizedBox(width: 8),
              Expanded(
                child: GestureDetector(
                  onLongPress: () async {
                    if (c.meshIp.isEmpty) return;
                    await Clipboard.setData(ClipboardData(text: c.meshIp));
                    await _toast('已复制组网地址 ${c.meshIp}');
                  },
                  child: Text(
                    '本机组网地址 ${c.meshIp.isEmpty ? "未分配" : c.meshIp}'
                    '${c.deviceModel.isEmpty ? "" : " · ${c.deviceModel}"}',
                    style: const TextStyle(fontSize: 12, color: QtColors.textMuted),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: scanning ? null : _doScan,
              icon: scanning
                  ? const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : const Icon(Icons.search, size: 18),
              label: Text(scanning ? '查找中…' : '查找附近设备'),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: c.autoConnect,
                  onChanged: (v) async {
                    await c.setAutoConnect(v);
                    if (v) await _doScan(light: true);
                  },
                  title: const Text('自动发现并连接', style: TextStyle(fontSize: 13)),
                  subtitle: Text(
                    c.autoConnect
                        ? '已开启：每 45 秒轻量探测，自动连新设备（省电）'
                        : '已关闭：本机不主动发包，只被动应答',
                    style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
                  ),
                ),
              ),
            ],
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            value: c.bleEnabled,
            onChanged: (v) async {
              await c.setBleEnabled(v);
              if (mounted) setState(() {});
            },
            title: const Text('蓝牙互补发现', style: TextStyle(fontSize: 13)),
            subtitle: Text(
              c.bleNote.isEmpty
                  ? '局域网被路由隔离时走蓝牙找设备（低功耗扫描）'
                  : c.bleNote,
              style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _doScan({bool light = false}) async {
    final added = await c.scanNearby(deep: !light);
    if (!mounted) return;
    await _toast(
      added > 0 ? '发现 $added 台新设备' : '未发现新设备（已刷新在线状态）',
      error: added == 0,
    );
  }

  /// 网络共享（本机作出口）实时状态卡（v1.7.0）。
  ///
  /// 展示代理端口、当前并发隧道、累计上/下行字节与拒绝次数。
  /// 用户借网时最关心两件事：代理端口是几、有没有人在偷偷蹭。
  Widget _shareProxyCard() {
    final s = c.proxy.snapshot();
    final running = s['running'] == true;
    final port = (s['port'] as int?) ?? 0;
    final active = (s['active'] as int?) ?? 0;
    final total = (s['total'] as int?) ?? 0;
    final rejected = (s['rejected'] as int?) ?? 0;
    final up = (s['bytesUp'] as int?) ?? 0;
    final down = (s['bytesDown'] as int?) ?? 0;
    final lastError = s['lastError'] as String?;

    return QtCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              QtStatusDot(online: running),
              const SizedBox(width: 8),
              const Text(
                '共享代理',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              const Spacer(),
              Text(
                running ? '0.0.0.0:$port' : '未运行',
                style: TextStyle(
                  fontSize: 12,
                  fontFamily: 'monospace',
                  color: running ? QtColors.cyan : QtColors.textMuted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '同端口同时支持 SOCKS5 与 HTTP CONNECT，被授权的设备填本机地址加此端口即可借网。',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.45,
              color: QtColors.textMuted,
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _kvChip('并发隧道', '$active'),
              _kvChip('累计会话', '$total'),
              _kvChip('上行', _fmtBytes(up)),
              _kvChip('下行', _fmtBytes(down)),
              if (rejected > 0)
                _kvChip('已拒绝', '$rejected', warn: true),
            ],
          ),
          if (lastError != null) ...[
            const SizedBox(height: 8),
            Text(
              '最近异常：$lastError',
              style: const TextStyle(fontSize: 11, color: QtColors.warning),
            ),
          ],
        ],
      ),
    );
  }

  Widget _kvChip(String label, String value, {bool warn = false}) {
    final color = warn ? QtColors.warning : QtColors.textMuted;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: QtColors.surfaceAlt,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, style: TextStyle(fontSize: 11, color: color)),
          const SizedBox(width: 6),
          Text(
            value,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: warn ? QtColors.warning : QtColors.text,
            ),
          ),
        ],
      ),
    );
  }

  String _fmtBytes(int n) {
    if (n < 1024) return '$n B';
    if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(1)} KB';
    if (n < 1024 * 1024 * 1024) {
      return '${(n / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(n / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }

  Widget _peersCard() {
    final peers = c.peers;
    return QtCard(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // v1.6.0：待确认的共享网络请求置顶，避免用户进二级菜单才看到。
          if (c.shareRequests.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 10, 2),
              child: _shareRequestBanner(),
            ),
          if (peers.isEmpty)
            QtEmpty(
              icon: Icons.devices_other,
              text: c.scanning ? '正在查找附近设备…' : '还没有发现其他设备',
              hint: '点上方「查找附近设备」，或确认两台设备连同一 WiFi',
            )
          else
            ...peers.map((p) => _peerTile(p)),
        ],
      ),
    );
  }

  /// 待确认的共享网络请求横幅（v1.6.0）。
  ///
  /// 安全底线：对端只能「请求」，同意动作必须本机用户亲手点，绝不自动授权。
  Widget _shareRequestBanner() {
    final reqs = c.shareRequests;
    final entries = reqs.entries.toList(growable: false);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: QtColors.warning.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: QtColors.warning.withValues(alpha: 0.42)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.wifi_tethering, size: 16, color: QtColors.warning),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${entries.length} 个共享网络请求待确认',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: QtColors.text,
                  ),
                ),
              ),
              GestureDetector(
                onTap: () async {
                  for (final e in entries) {
                    await c.resolveShareRequest(e.key, accept: false);
                  }
                  await _toast('已全部拒绝');
                },
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                  child: Text(
                    '全部拒绝',
                    style: TextStyle(fontSize: 12, color: QtColors.textMuted),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          ...entries.map((e) {
            final name = _peerNameOf(e.key);
            return Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '$name 请求${e.value ? "借用" : "停止借用"}本机网络',
                      style: const TextStyle(fontSize: 12.5, color: QtColors.text),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  TextButton(
                    onPressed: () async {
                      await c.resolveShareRequest(e.key, accept: false);
                      await _toast('已拒绝 $name');
                    },
                    style: TextButton.styleFrom(
                      foregroundColor: QtColors.textMuted,
                      minimumSize: const Size(52, 30),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    child: const Text('拒绝', style: TextStyle(fontSize: 12)),
                  ),
                  FilledButton(
                    onPressed: () async {
                      await c.resolveShareRequest(e.key, accept: true);
                      await _toast('已允许 $name 使用本机网络');
                    },
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(52, 30),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    child: const Text('同意', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            );
          }),
        ],
      ),
    );
  }

  String _peerNameOf(String peerId) {
    for (final p in c.peers) {
      if (p.id == peerId) return p.name;
    }
    return peerId;
  }

  /// 共享网络小开关（紧凑胶囊，直接嵌在设备卡片里）。
  Widget _shareChip({
    required String label,
    required bool on,
    required IconData icon,
    required VoidCallback? onTap,
  }) {
    final enabled = onTap != null;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: on ? QtColors.cyan.withValues(alpha: 0.16) : QtColors.surfaceAlt,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: on
                ? QtColors.cyan.withValues(alpha: 0.6)
                : QtColors.textMuted.withValues(alpha: 0.28),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 12.5, color: on ? QtColors.cyan : QtColors.textMuted),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                color: on
                    ? QtColors.cyan
                    : (enabled ? QtColors.textMuted : QtColors.textMuted.withValues(alpha: 0.5)),
                fontWeight: on ? FontWeight.w600 : FontWeight.normal,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 切换「借用对方网络」。
  /// 一键开/关共享热点（v1.10.0）。
  ///
  /// 设计要点：
  /// - 开启失败不吞错：把原生返回的 reason 直接 toast 给用户，便于判断
  ///   是 ROM 不支持、需要二次授权，还是 BUSY；
  /// - 成功后刷新一次组信息（SSID/密码/已连台数），UI 立刻可见；
  /// - 全程置 _busyShare 防连点（建组是异步的，连点会撞 BUSY）。
  Future<void> _toggleShare() async {
    if (_busyShare) return;
    setState(() => _busyShare = true);
    try {
      if (c.p2pShareOn) {
        await c.stopP2pShare();
        await _toast('共享热点已关闭');
      } else {
        final ok = await c.startP2pShare();
        if (ok) {
          await c.refreshP2pGroup();
          await _toast('共享热点已开启，等对端接入');
        } else {
          await _toast(c.lastError ?? '开启失败', error: true);
        }
      }
    } finally {
      if (mounted) setState(() => _busyShare = false);
    }
  }

  Future<void> _toggleShareToMe(Peer p) async {
    final policy = c.sharePolicyOf(p.id);
    final next = !policy.allowShareToMe;
    await c.setAllowShareToMe(p.id, p.name, next);
    await _toast(next ? '已允许借用 ${p.name} 的网络' : '已关闭借用 ${p.name} 的网络');
  }

  /// 切换「把本机网络给对方用」——开启前二次确认，防止误触变成别人热点。
  Future<void> _toggleMeShareTo(Peer p) async {
    final policy = c.sharePolicyOf(p.id);
    final next = !policy.allowMeShareTo;
    if (next) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: QtColors.surface,
          title: const Text('共享本机网络', style: TextStyle(fontSize: 16)),
          content: Text(
            '允许「${p.name}」通过组网使用本机网络上网？\n\n'
            '它的流量会消耗你的数据/WiFi 带宽。可随时关闭。',
            style: const TextStyle(fontSize: 13.5, height: 1.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('允许'),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    await c.setAllowMeShareTo(p.id, p.name, next);
    await _toast(next ? '已允许 ${p.name} 使用本机网络' : '已禁止 ${p.name} 使用本机网络');
  }

  Widget _peerTile(Peer p) {
    final online = p.online;
    final policy = c.sharePolicyOf(p.id);
    final pending = c.shareRequests.containsKey(p.id);
    return ListTile(
      onTap: () => Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => PeerDetailPage(peer: p)),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      leading: Stack(
        alignment: Alignment.bottomRight,
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: online ? QtColors.cyan.withValues(alpha: 0.16) : QtColors.surfaceAlt,
              shape: BoxShape.circle,
            ),
            child: Icon(
              p.mode == LinkMode.p2p ? Icons.leak_add : Icons.smartphone,
              size: 20,
              color: online ? QtColors.cyan : QtColors.textMuted,
            ),
          ),
          // 实时在线小绿点：探活循环 6 秒一刷，状态看得见
          Container(
            width: 11,
            height: 11,
            decoration: BoxDecoration(
              color: online ? QtColors.success : QtColors.textMuted,
              shape: BoxShape.circle,
              border: Border.all(color: QtColors.surface, width: 2),
            ),
          ),
        ],
      ),
      title: Row(
        children: [
          Flexible(
            child: Text(
              p.name,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
          ),
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(
              color: online
                  ? QtColors.success.withValues(alpha: 0.16)
                  : QtColors.surfaceAlt,
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(
              online ? '在线' : '离线',
              style: TextStyle(
                fontSize: 10,
                color: online ? QtColors.success : QtColors.textMuted,
              ),
            ),
          ),
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 3),
          GestureDetector(
            onLongPress: () async {
              // 长按复制：手机端点一下「更多」再复制太绕，长按即复制 IP:端口。
              final text = p.ip.isEmpty ? p.meshIp : '${p.ip}:${p.port}';
              if (text.isEmpty) return;
              await Clipboard.setData(ClipboardData(text: text));
              await _toast('已复制 $text');
            },
            child: Text(
              '组网 ${p.meshIp.isEmpty ? "—" : p.meshIp}  ·  '
              '${p.ip.isEmpty ? "IP 待补全（蓝牙已见）" : "实际 ${p.endpoint}"}',
              style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            [
              p.mode.label,
              if (p.model.isNotEmpty) p.model,
              if (p.bleAddress.isNotEmpty) '蓝牙 ${p.rssi}dBm',
              if (online && p.lastRttMs > 0) '${p.lastRttMs}ms',
              if (p.online && p.fileCount > 0) '${p.fileCount} 个文件',
            ].join(' · '),
            style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
          ),
          const SizedBox(height: 6),
          // v1.6.0：每设备可单独设置是否共享网络（双向独立授权）。
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _shareChip(
                label: policy.allowShareToMe ? '已借它网' : '借它上网',
                on: policy.allowShareToMe,
                icon: Icons.download_rounded,
                onTap: online ? () => _toggleShareToMe(p) : null,
              ),
              _shareChip(
                label: policy.allowMeShareTo ? '已共享给它' : '共享给它',
                on: policy.allowMeShareTo,
                icon: Icons.wifi_tethering,
                onTap: online ? () => _toggleMeShareTo(p) : null,
              ),
              if (pending)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                  decoration: BoxDecoration(
                    color: QtColors.warning.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    '待确认',
                    style: TextStyle(fontSize: 11, color: QtColors.warning),
                  ),
                ),
            ],
          ),
        ],
      ),
      trailing: IconButton(
        icon: const Icon(Icons.more_horiz, color: QtColors.textMuted),
        onPressed: () => _peerSheet(p),
      ),
    );
  }

  /// 共享热点卡片（v1.10.0）。
  ///
  /// 用户原话：「我是主设备，点另一个设备共享网络 → 自动开热点给对端」。
  /// 这里就是那个「开热点」的按钮：一键拉起 P2P 独立组，系统自动分配
  /// SSID/密码并开启接口，对端搜索到后在下方「附近设备」里连上即可。
  Widget _p2pShareCard() {
    final on = c.p2pShareOn;
    final g = c.p2pGroup;
    final ssid = '${g['networkName'] ?? ''}';
    final pwd = '${g['passphrase'] ?? ''}';
    final clients = g['clientCount'] ?? 0;
    final ip = c.p2pIp;
    return QtCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                on ? Icons.wifi_tethering : Icons.wifi_tethering_off,
                size: 18,
                color: on ? QtColors.cyan : QtColors.textMuted,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  on ? '共享热点已开启' : '未开启共享热点',
                  style: const TextStyle(fontSize: 13, color: QtColors.text),
                ),
              ),
              if (on)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: QtColors.cyan.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '$clients 台已连',
                    style: const TextStyle(fontSize: 11, color: QtColors.cyan),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            on
                ? '这是 App 自己的独立热点（非系统热点）。对端在下方「附近设备」搜到本机名下的直连设备后点连接即可接入，无需手动输密码。'
                : '开启后本机会拉起一个独立 P2P 网络，附近其他装了本 App 的设备可直接接入并借用本机网络上网。',
            style: const TextStyle(fontSize: 11.5, color: QtColors.textMuted, height: 1.5),
          ),
          if (on && (ssid.isNotEmpty || ip.isNotEmpty)) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: QtColors.surfaceAlt,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (ssid.isNotEmpty)
                    Text('网络名：$ssid',
                        style: const TextStyle(fontSize: 11.5, color: QtColors.text)),
                  if (pwd.isNotEmpty)
                    Text('密码：$pwd',
                        style: const TextStyle(fontSize: 11.5, color: QtColors.text)),
                  if (ip.isNotEmpty)
                    Text('本机 P2P 地址：$ip',
                        style: const TextStyle(fontSize: 11.5, color: QtColors.cyan)),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: on
                    ? OutlinedButton.icon(
                        onPressed: _busyShare ? null : _toggleShare,
                        icon: const Icon(Icons.stop_circle_outlined, size: 17),
                        label: const Text('关闭共享热点'),
                      )
                    : FilledButton.icon(
                        onPressed: _busyShare ? null : _toggleShare,
                        icon: _busyShare
                            ? const SizedBox(
                                width: 15,
                                height: 15,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.white),
                              )
                            : const Icon(Icons.wifi_tethering, size: 17),
                        label: Text(_busyShare ? '开启中…' : '开启共享热点'),
                      ),
              ),
              if (on) ...[
                const SizedBox(width: 10),
                OutlinedButton(
                  onPressed: () async {
                    await c.refreshP2pGroup();
                    await _toast('已刷新组信息');
                  },
                  child: const Text('刷新'),
                ),
              ],
            ],
          ),
        ],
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
                leading: const Icon(Icons.info_outline, color: QtColors.cyan),
                title: const Text('查看设备详情与端口'),
                onTap: () => Navigator.pop(ctx, 'detail'),
              ),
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
      case 'detail':
        Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => PeerDetailPage(peer: p)),
        );
        break;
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