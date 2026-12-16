import 'package:flutter/material.dart';

import '../core/mesh_controller.dart';
import '../core/theme.dart';
import 'widgets.dart';

/// 首启权限引导页。
///
/// 设计理由：
/// 1. 用户明确诉求「启动 APP 时把所有权限都获取完毕」——纯靠代码在后台
///    静默申请做不到，必须有一个可视化页面把「哪些权限 / 为什么需要 /
///    现在有没有拿到」讲清楚，否则用户拒绝一次就永久静默失败；
/// 2. 进入页面即自动触发一次系统批量授权弹窗（一次弹完，不逐项打断），
///    用户点完系统弹窗回到本页，页面立刻回读真实状态；
/// 3. 已拒绝/不再询问的项给出明确的「去设置」跳转，而不是让用户自己找；
/// 4. 全部满足后底部按钮变「开始使用」，用户点一下才进主界面——有仪式感，
///    也确保业务逻辑（HTTP/UDP 绑定）在权限到位后才真正开始跑。
class PermissionGuidePage extends StatefulWidget {
  const PermissionGuidePage({super.key, this.firstRun = false});

  /// 是否首启（首启时自动发起授权请求并展示欢迎语）。
  final bool firstRun;

  @override
  State<PermissionGuidePage> createState() => _PermissionGuidePageState();
}

class _PermissionGuidePageState extends State<PermissionGuidePage> {
  final MeshController c = MeshController.instance;

  Map<String, dynamic> _audit = <String, dynamic>{};
  bool _loading = true;
  bool _requesting = false;

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    await _refresh();
    if (!mounted) return;
    if (widget.firstRun) {
      // 首启：稍等一帧让页面先渲染出来，再弹系统授权窗口，避免白屏。
      await Future<void>.delayed(const Duration(milliseconds: 260));
      if (!mounted) return;
      await _requestAll();
    }
  }

  Future<void> _refresh() async {
    final a = await c.native.permissionAudit();
    if (!mounted) return;
    setState(() {
      _audit = a;
      _loading = false;
    });
  }

  Future<void> _requestAll() async {
    if (_requesting) return;
    setState(() => _requesting = true);
    await c.native.requestCorePermissions();
    // 系统弹窗返回后回读真实结果（用户可能只同意一部分）。
    await _refresh();
    if (!mounted) return;
    setState(() => _requesting = false);
  }

  bool _ok(String key) => _audit[key] == true;

  bool get _allCriticalOk =>
      _ok('notification') &&
      _ok('nearby') &&
      _ok('bluetooth') &&
      _ok('battery') &&
      _ok('notificationChannelOn');

  int get _okCount {
    const keys = <String>[
      'notification',
      'nearby',
      'bluetooth',
      'storage',
      'battery',
      'notificationChannelOn',
    ];
    var n = 0;
    for (final k in keys) {
      if (_ok(k)) n++;
    }
    return n;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.firstRun ? '开始前，先给几个权限' : '权限检查'),
        automaticallyImplyLeading: !widget.firstRun,
        actions: [
          IconButton(
            tooltip: '重新检查',
            icon: const Icon(Icons.refresh, size: 20),
            onPressed: _refresh,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator(color: QtColors.cyan))
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
              children: [
                _banner(),
                const QtSectionTitle('必需权限'),
                _permCard(
                  icon: Icons.notifications_active,
                  title: '通知权限',
                  why: '组网服务需要常驻通知栏常亮图标，否则系统随时会静默杀掉后台服务，'
                      '对端就再也找不到你。',
                  ok: _ok('notification') && _ok('notificationChannelOn'),
                  onFix: () async {
                    if (!_ok('notification')) {
                      await _requestAll();
                    } else {
                      await c.native.openNotificationSettings();
                    }
                  },
                  fixLabel: _ok('notification') ? '去通知设置' : '立即授权',
                  extra: _ok('notification') && !_ok('notificationChannelOn')
                      ? '通知渠道被关闭，请在通知设置里重新打开'
                      : null,
                ),
                const SizedBox(height: 10),
                _permCard(
                  icon: Icons.wifi_tethering,
                  title: '附近设备（WiFi）',
                  why: '扫描同一 WiFi 下的设备、发起 WiFi 直连都要它。Android 13 起'
                      '叫「附近的设备」，旧系统用定位权限代替。',
                  ok: _ok('nearby'),
                  onFix: _ok('nearby')
                      ? () => c.native.openAppSettings()
                      : _requestAll,
                  fixLabel: _ok('nearby') ? '去应用设置' : '立即授权',
                ),
                const SizedBox(height: 10),
                _permCard(
                  icon: Icons.bluetooth,
                  title: '蓝牙（互补发现）',
                  why: '当路由器隔离了 UDP 广播时，蓝牙是唯一还能发现设备的备份通道。'
                      '不给也能用，但会少一条路。',
                  ok: _ok('bluetooth'),
                  onFix: _ok('bluetooth')
                      ? () => c.native.openAppSettings()
                      : _requestAll,
                  fixLabel: _ok('bluetooth') ? '去应用设置' : '立即授权',
                ),
                const SizedBox(height: 10),
                _permCard(
                  icon: Icons.battery_saver,
                  title: '忽略电池优化',
                  why: '国产 ROM 默认会把后台服务收掉。加入白名单后，切后台、锁屏都能持续接收文件。',
                  ok: _ok('battery'),
                  onFix: () async {
                    await c.native.requestIgnoreBattery();
                    await Future<void>.delayed(const Duration(milliseconds: 400));
                    await _refresh();
                  },
                  fixLabel: _ok('battery') ? '已加入白名单' : '去授权',
                ),
                if (_audit['storageRequired'] == true) ...[
                  const SizedBox(height: 10),
                  _permCard(
                    icon: Icons.folder,
                    title: '存储读取',
                    why: '旧版 Android 需要读权限才能把文件放进共享目录。',
                    ok: _ok('storage'),
                    onFix: _ok('storage')
                        ? () => c.native.openAppSettings()
                        : _requestAll,
                    fixLabel: _ok('storage') ? '去应用设置' : '立即授权',
                  ),
                ],
                const QtSectionTitle('可选（按需开启）'),
                QtCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _tip('控制中心磁贴',
                          '下拉控制中心 → 点「编辑」→ 把「綦桐组网」拖进快捷开关，'
                          '以后一键启停组网，不用进 App。'),
                      const Divider(height: 20),
                      _tip('后台自启',
                          '在系统「自启动 / 后台管理」里允许本 App 自启，重启手机后组网自动恢复。'),
                      const Divider(height: 20),
                      _tip('Windows 端',
                          '把 qtlink-windows.exe 放到同一 WiFi 的电脑上双击运行，'
                          '两端会自动互相发现。首次运行请允许 Windows 防火墙放行。'),
                    ],
                  ),
                ),
                const SizedBox(height: 18),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: _requesting ? null : _requestAll,
                    icon: _requesting
                        ? const SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Icon(Icons.verified_user, size: 18),
                    label: Text(_requesting ? '等待系统授权…' : '一键授权全部权限'),
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () {
                      if (widget.firstRun) {
                        Navigator.of(context).pushReplacementNamed('/home');
                      } else {
                        Navigator.of(context).pop();
                      }
                    },
                    icon: const Icon(Icons.check, size: 18),
                    label: Text(_allCriticalOk ? '全部就绪，开始使用' : '稍后再说，先进入'),
                  ),
                ),
                const SizedBox(height: 8),
                Center(
                  child: Text(
                    '已就绪 $_okCount/6 项',
                    style: const TextStyle(fontSize: 11, color: QtColors.textMuted),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _banner() {
    return Container(
      margin: const EdgeInsets.only(top: 4, bottom: 4),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: QtColors.primary.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: QtColors.primary.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.shield_outlined, size: 18, color: QtColors.cyan),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              widget.firstRun
                  ? '第一次使用，把下面几项一次给全，之后就不用再操心了。'
                      '所有权限只用于局域网发现与文件互传，不联网上传任何数据。'
                  : '这里能看到每项权限的真实状态。缺哪项点哪项右侧按钮即可。',
              style: const TextStyle(fontSize: 12.5, height: 1.5),
            ),
          ),
        ],
      ),
    );
  }

  Widget _permCard({
    required IconData icon,
    required String title,
    required String why,
    required bool ok,
    required Future<void> Function() onFix,
    required String fixLabel,
    String? extra,
  }) {
    return QtCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: ok ? QtColors.success : QtColors.warning),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
              ),
              QtStatusDot(online: ok, label: ok ? '已授权' : '待授权'),
            ],
          ),
          const SizedBox(height: 7),
          Text(
            why,
            style: const TextStyle(fontSize: 12, height: 1.5, color: QtColors.textMuted),
          ),
          if (extra != null) ...[
            const SizedBox(height: 6),
            Text(
              extra,
              style: const TextStyle(fontSize: 11.5, color: QtColors.warning),
            ),
          ],
          if (!ok) ...[
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton(
                onPressed: () async {
                  await onFix();
                  if (!mounted) return;
                  await _refresh();
                },
                child: Text(fixLabel),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _tip(String title, String body) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 4),
        Text(
          body,
          style: const TextStyle(fontSize: 12, height: 1.5, color: QtColors.textMuted),
        ),
      ],
    );
  }
}
