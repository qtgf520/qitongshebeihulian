import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'core/local_store.dart';
import 'core/native_bridge.dart';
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

/// v1.11.0：headless 后台组网入口（开机自启 / 被系统杀掉后重建服务时调用）。
///
/// 与 [main] 的区别：不 runApp、不建 UI，只初始化 MeshController 的核心组网引擎
/// （HTTP 服务 / UDP 发现 / 代理 / 心跳 / 网络监听），让「自启后不打开 App 也能被
/// 附近设备发现」。原生侧由 MeshForegroundService 用独立 FlutterEngine 调起。
///
/// 为什么需要独立入口：Flutter 的 DartExecutor 只能指定一个 entrypoint，UI 用 main，
/// 后台用 meshBackgroundMain，两者共享同一个 MeshController 单例语义（各自 isolate）。
@pragma('vm:entry-point')
Future<void> meshBackgroundMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    // 后台 isolate 走 /bg 通道：与 UI 引擎的同名通道物理隔离。
    NativeBridge.bgChannel = true;
    MethodChannelPathProbe.bgChannel = true;
    // 后台不申请权限（无前台交互），只静默初始化组网引擎。
    await MeshController.instance.init();
  } catch (_) {
    // 后台入口绝不崩：初始化失败只留日志，由服务侧的唤醒锁/通知保活兜底。
  }
}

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

  /// 启动门判定（v1.10.0 重写）。
  ///
  /// 旧逻辑只看 [Onboarding.isDone]，这里有两个真实故障：
  /// 1. 首启时 `markDone()` 写在 HomeShell 首帧回调里，若进程被提前杀掉就永远
  ///    判为首启 —— 用户每次启动都要重看一遍引导页；
  /// 2. 非首启分支只 warn 不校验权限，权限被收回了也不提示。
  ///
  /// 新逻辑把「权限是否齐全」提升为**一等判据**：
  /// 只要关键权限全部授予，就说明用户已经过完引导（或手动在系统里给了），
  /// 直接进主界面并把 onboarded 标记补写回去，彻底摆脱标记未写入的死循环。
  Future<void> _check() async {
    final done = await Onboarding.isDone();
    final audit = await MeshController.instance.native.permissionAudit();

    // 关键权限齐全判定：通知 + 附近设备 + 电池白名单；
    // 蓝牙仅在用户开启了蓝牙通道时才算必需（未开启时没授权也不拦路）。
    final notif = audit['notification'] == true;
    final nearby = audit['nearby'] == true;
    final battery = audit['battery'] == true;
    final bleNeeded = MeshController.instance.identity.bleEnabled;
    final ble = bleNeeded ? audit['bluetooth'] == true : true;
    final allGranted = notif && nearby && battery && ble;

    if (!mounted) return;

    // 权限齐全 → 直进主界面（顺手补写标记，修复首启标记丢失的死循环）。
    if (allGranted) {
      if (!done) {
        // 不阻塞：标记写入失败也不影响本次进主界面。
        unawaited(Onboarding.markDone());
      }
      setState(() => _onboarded = true);
      return;
    }

    // 权限不齐：首启走引导页；非首启也走引导页（这次是真的有缺项，该让用户补）。
    setState(() => _onboarded = false);
    if (done) {
      MeshController.instance.logs.warn('有权限未授予，请按引导补齐以保证后台不掉线');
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