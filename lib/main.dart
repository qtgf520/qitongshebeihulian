import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'core/mesh_controller.dart';
import 'core/models.dart';
import 'core/onboarding.dart';
import 'core/theme.dart';
import 'ui/files_page.dart';
import 'ui/mesh_page.dart';
import 'ui/permission_guide.dart';
import 'ui/settings_page.dart';
import 'ui/status_panel.dart';
import 'ui/transfers_page.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      systemNavigationBarColor: QtColors.surface,
      systemNavigationBarIconBrightness: Brightness.light,
    ),
  );
  runApp(const QtLinkApp());
}

class QtLinkApp extends StatefulWidget {
  const QtLinkApp({super.key});

  @override
  State<QtLinkApp> createState() => _QtLinkAppState();
}

class _QtLinkAppState extends State<QtLinkApp> {
  @override
  void initState() {
    super.initState();
    // 首帧渲染后再初始化网络服务，避免启动卡白屏。
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await MeshController.instance.init();
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '綦桐设备端到端组网',
      debugShowCheckedModeBanner: false,
      theme: buildQtTheme(),
      home: const BootstrapGate(),
      routes: {
        '/home': (_) => const HomeShell(),
        '/permissions': (_) => const PermissionGuidePage(),
      },
    );
  }
}

/// 启动门：首启先进权限引导页，非首启直接进主界面。
///
/// 为什么不在 App 启动时静默申请权限：Android 必须在「有前台 Activity」的
/// 交互场景里弹授权框，静默申请会被系统直接拒掉且不给任何提示。所以把它
/// 做成一个真正的页面：首启自动触发一次批量授权，之后从设置页随时能进。
class BootstrapGate extends StatefulWidget {
  const BootstrapGate({super.key});

  @override
  State<BootstrapGate> createState() => _BootstrapGateState();
}

class _BootstrapGateState extends State<BootstrapGate> {
  bool? _onboarded;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    final done = await Onboarding.isDone();
    if (!mounted) return;
    setState(() => _onboarded = done);
    if (done) {
      // 非首启也要每次启动核对一次权限：用户可能在某次系统升级后把权限收回了。
      final audit = await MeshController.instance.native.permissionAudit();
      final ok = audit['notification'] == true &&
          audit['nearby'] == true &&
          audit['battery'] == true;
      if (!ok && mounted) {
        // 有缺项但不打断：只推一次提示，由用户在组网页顶部自己决定。
        MeshController.instance.logs.warn('有权限未授予，可能影响发现与后台保活');
        MeshController.instance.notifyExternal();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_onboarded == null) {
      return const Scaffold(
        backgroundColor: QtColors.bg,
        body: Center(
          child: CircularProgressIndicator(color: QtColors.cyan),
        ),
      );
    }
    if (_onboarded == false) {
      return const PermissionGuidePage(firstRun: true);
    }
    return const HomeShell();
  }
}

class HomeShell extends StatefulWidget {
  const HomeShell({super.key});

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> with WidgetsBindingObserver {
  final MeshController c = MeshController.instance;
  int _index = 0;

  static const _titles = <String>['组网', '文件', '传输', '设置'];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 进入主界面即：标记首启完成 + 拉起前台服务。
    //
    // 为什么不放在 main() 里：前端服务必须在用户已过完权限引导后再拉起，
    // 否则 Android 13+ 没通知权限时 startForeground 会直接抛异常崩溃。
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await Onboarding.markDone();
      final audit = await c.native.permissionAudit();
      if (audit['notification'] == true) {
        await c.native.startForegroundService();
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 回到前台时：刷新 IP（WiFi 切换 / 热点开关后地址会变）+ 探活服务。
    if (state == AppLifecycleState.resumed) {
      c.refreshNetworkInfo();
      c.refreshP2pStatus();
      c.ensureAlive();
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: c,
      builder: (context, _) {
        final transfersRunning = c.transfers
            .where((t) => t.state == TransferState.running)
            .length;
        return Scaffold(
          appBar: AppBar(
            title: Row(
              children: [
                Text(_titles[_index]),
                const SizedBox(width: 10),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: QtColors.surfaceAlt,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '${c.onlinePeers.length} 台在线',
                    style: const TextStyle(fontSize: 10.5, color: QtColors.cyan),
                  ),
                ),
              ],
            ),
            actions: [
              if (!c.httpRunning)
                const Padding(
                  padding: EdgeInsets.only(right: 12),
                  child: Icon(Icons.warning_amber, color: QtColors.warning, size: 20),
                ),
              IconButton(
                tooltip: '刷新',
                icon: const Icon(Icons.refresh),
                onPressed: () async {
                  await c.refreshNetworkInfo();
                  await c.refreshFiles();
                },
              ),
            ],
          ),
          body: Column(
            children: [
              Expanded(
                child: IndexedStack(
                  index: _index,
                  children: const [
                    MeshPage(),
                    FilesPage(),
                    TransfersPage(),
                    SettingsPage(),
                  ],
                ),
              ),
              // 底部状态框：链路 / 中继 / 转发 / 终端日志实时同步
              const StatusPanel(),
            ],
          ),
          bottomNavigationBar: NavigationBar(
            selectedIndex: _index,
            onDestinationSelected: (i) => setState(() => _index = i),
            destinations: [
              const NavigationDestination(
                icon: Icon(Icons.hub_outlined),
                selectedIcon: Icon(Icons.hub, color: QtColors.cyan),
                label: '组网',
              ),
              const NavigationDestination(
                icon: Icon(Icons.folder_outlined),
                selectedIcon: Icon(Icons.folder, color: QtColors.cyan),
                label: '文件',
              ),
              NavigationDestination(
                icon: Badge(
                  isLabelVisible: transfersRunning > 0,
                  label: Text('$transfersRunning'),
                  backgroundColor: QtColors.primary,
                  child: const Icon(Icons.swap_vert_outlined),
                ),
                selectedIcon: const Icon(Icons.swap_vert, color: QtColors.cyan),
                label: '传输',
              ),
              const NavigationDestination(
                icon: Icon(Icons.settings_outlined),
                selectedIcon: Icon(Icons.settings, color: QtColors.cyan),
                label: '设置',
              ),
            ],
          ),
        );
      },
    );
  }
}