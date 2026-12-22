# 更新记录
本文件记录每个对外版本的功能变化。版本号遵循 `主.次.修` 语义化版本。
---
## v1.14.0 — 2026-12-22  通知栏一键退出 + 对端端口清单看清「谁在用哪个端口」
### 一、需求出处
真机截图反馈两条：①组网开着时只能进 App 才能停，通知栏没有出口；②对端设备详情页里端口列表既没有 App 图标、也没有应用名，只有 `ip:端口` + 包名，一眼看不出这是谁的端口。
### 二、通知栏退出按钮（A 项）
- `MeshForegroundService.buildNotification()` 增加 `addAction("退出组网")`：`PendingIntent.getService` 指向本服务的 `ACTION_STOP`，
  图标用系统内置 `ic_menu_close_clear_cancel`（不引资源，任何 ROM 都在），整段包在 try/catch 里，ROM 不支持扩展 action 时静默降级、绝不让构建通知抛崩。
- **关键设计：退出动作区分来源**。Dart 侧 `stopForegroundService()`、磁贴关闭、设置页关保活原本共用同一个 `ACTION_STOP`，
  若不加区分，一次通知栏退出留下的标志会在下次开机自启时把刚起来的组网秒停。故新增 `EXTRA_FROM_NOTIFICATION`：
  只有带该 extra 才置 `stopRequested = true`，其它来源一律不置。
- 新增 `consumeStopRequest()`（读即清、天然幂等）：Dart 每 4 秒巡检一次，读到 true 才执行完整退出，不会重复触发。
- 退出后的收尾不是「只关通知」：`MeshController.stopMesh(byUser: true)` 会停 7 个定时器（sweep/ipRefresh/probe/autoScan/blePoll/netPoll/ports）、
  关网络监听、停 BLE、仲裁器、端口转发、中继、发现、HTTP 服务，并把所有对端标离线，才 `stopForeground` + `stopSelf`。
- 退出后首页状态栏显示「已退出组网」并给出「开启」按钮，一键 `startMesh()` 复用 `init()` 全量重建（不清 `_inited` 逐项重启容易漏项造成静默哑故障）。
### 三、对端端口清单三行化（B 项）
- 每条端口从单行 `ip:端口  包名` 改为三行：**图标 + 应用名 + 协议徽标 / `ip:端口` / 包名（可折两行）**，本机端口行与对端详情页视觉统一。
- 应用名来自对端真实身份：`LocalPorts` 用 `PackageManager` 取 `applicationInfo.loadLabel()`（新增 `AppInfo.kt`，包名 → 应用名 + 图标 + 合法性校验，
  64 条 FIFO 缓存，避免 30 个端口每条都查一次 PackageManager），随 `/api/ports` 的 `appName` 字段下发。
- 图标**不走清单内联**：30 个端口 × 约 3KB ≈ 90KB，会把局域网广播/清单接口打满。改为独立接口 `GET /api/icon?pkg=` 按需拉，
  带 `Cache-Control: public, max-age=86400`，对端拉一次长期复用；取不到就回落协议色占位块（tcp/udp 语义图标），不出现空洞。
- 包名校验按 Android 规范逐段匹配（字母开头、单点分段、段内字母数字下划线），`com..app`、`a/b`、`../../etc/passwd`、空串一律 404 且**不触达回调**。
  （测试当场抓出初版宽松规则放过 `com..app`，已收紧；Kotlin `AppInfo.isSafePkg` 同步收紧，两端行为必须一致。）
- `appLabel` 五级回落链：本应用 → 应用名 → owner 包名 → 系统服务 → 其他应用；`kindLabel`（归类）语义不受影响，分类统计仍按它走。
### 四、Windows 端同步
- `PortInfo` 增 `appName`：Windows 走 `tasklist /FI "PID eq N" /FO CSV /NH` 取首列去引号，Linux 读 `/proc/<pid>/comm`，
  失败一律返回空串（不拖累主链路，由对端回落显示 owner）。
### 五、验证
- `flutter test` **58/58 全绿**（新增 5 条：`appName` 字段、`/api/icon` 无回调 404、4 类非法包名不触达回调、注入回调后 PNG + 长缓存头、`appLabel` 五级回落链）。
- `flutter analyze` 0 error（32 条均为历史 info）；`go vet ./...` 通过；`go test ./...` `ok qtlink-win`。
- 真机验证：通知栏点「退出组网」→ 组网确实停、通知消失、首页显示已退出；点「开启」→ 全量恢复；对端详情页显示图标与应用名。
## v1.13.0 — 2026-12-20  端口清单改为 Shizuku 授权读取 + 来源标注（修 v1.12.0 空表）

### 一、v1.12.0 的空表是必然的：SELinux 直接拒绝
真机（vivo V2171A / Android 15 / Enforcing）logcat 实锤，每 30 秒一组重复：
```
avc: denied { read } for name="tcp" dev="proc"
     scontext=u:r:untrusted_app:s0:c222,c257,c512,c768
     tcontext=u:object_r:proc_net_tcp_udp:s0 tclass=file permissive=0
     app=com.qitongshebeihulian.abc
```
tcp / tcp6 / udp / udp6 四张表**全部被拒**。v1.12.0 文档里「SELinux 的 proc_net 域允许普通 App 读」这个前提是错的，
所以 `LocalPorts.read()` 恒返回空列表，`/api/ports` 恒为 `{"ok":true,"count":0,"ports":[]}`，首页也只有一句「暂未读取到监听端口」。
换路径（`/proc/<pid>/net/tcp`）同样上下文、同样被拒，绕不过去。而 shell(uid 2000) 身份可读（实测 8 条 LISTEN，含 `*:8089`），所以走 Shizuku。

### 二、新增 Shizuku 数据源（直读 → Shizuku → 降级 三级）
- 新增 `ShizukuBridge.kt`（Kotlin）：`pingBinder()` → `checkSelfPermission()`（0 已授权 / -1 未授权）→ 未授权时 `requestPermission(10031)` 弹授权框；
  授权后 `IShizukuService.Stub.asInterface(Shizuku.getBinder()).newProcess(["sh","-c",script],null,null)` 以 shell 身份执行。
  单线程守护池执行、8 秒超时、超时 `destroy()` 远端进程，任何异常返回 null，绝不把异常抛给上层。
- `android/app/build.gradle.kts` 引 `dev.rikka.shizuku:api:13.1.5` 与 `provider:13.1.5`；
  `AndroidManifest.xml` 注册 `rikka.shizuku.ShizukuProvider`（`authorities=${applicationId}.shizuku`，`INTERACT_ACROSS_USERS_FULL`）。
- `LocalPorts.read(ctx)` 改为返回 `Snapshot(ports, source)` 三分支：
  1. 直读四张表非空 → `source="direct"`（Android 9 及以下仍然走得通，零依赖零开销）；
  2. 否则经 Shizuku 一条 `sh -c` 把四张表拉回（`@@@` 分段，只一次 binder 往返）→ `source="shizuku"`；
  3. 都不通 → `source="none"`，交给 Dart 侧降级。
- 采集一律放后台线程：`MeshBackgroundEngine` 新增单线程守护池 `ioExec`，`MainActivity` 侧同样走 io 线程
  （Shizuku 最长 8 秒，绝不能在主线程同步跑，否则卡主线程 / ANR）。

### 三、降级不再「一片空白」：列出本 App 自己的服务端口
- `source != direct/shizuku` 时，Dart 侧 `_ownServicePorts()` 列出确凿在听的端口：组网 HTTP 服务、网络共享代理、
  运行中的端口转发、中继本地端口、UDP 设备发现；`source` 记 `own`（有政策）或 `none`（连这也没有）。
- 空态文案随之改写：全量时是「系统端口表里没有监听中的 TCP / UDP 端口」，降级时是「暂未取到端口，且本应用当前没有监听中的服务端口」——
  不再让用户对着空列表猜功能是不是坏了。

### 四、来源上接口：对端能分清「全量」和「降级」
- `GET /api/ports` 增 `source` 与 `full`：`{ok, count, source, full, ports:[...]}`。
- `GET /api/info` 同步增 `portsSource` 与 `portsFull`（与 `ports` 并列）。
- 取值：`direct` / `shizuku` / `desktop` 算完整（`full:true`）；`own` / `none` / `unknown` 不算。
- Windows 端同构：`localPortsWithSource()` + `/api/ports` 的 `source/full` + `info` 的 `portsSource/portsFull`（`desktop` 或 `none`）。
- Dart 侧 `LocalPortsSnapshot`（`isFull` / `isNone` / `sourceLabel`）+ `MeshController.remotePortsSnapshot(peer)`；
  老版本对端没有 `source` 字段时按「有数据即全量」兜底，不误报降级。

### 五、界面：来源可见 + 授权引导
- 首页「本机端口」区标题下加一行「来源：xxx」；未拿到全量时插一条黄色引导（按状态给不同按钮）：
  未装 → 「去安装 Shizuku」；装了但服务没起 → 「打开 Shizuku」；未授权 → 「授权 Shizuku」；其余 → 「重新读取」。
- 对端详情页端口卡标题由「本机端口清单」更正为「对方端口清单」，并显示来源；空态区分
  「对方只上报了自身应用端口」与「对方未上报任何端口（也可能没授权 Shizuku）」。
- 授权成功后自动等 800ms 再刷状态与端口（授权框是异步确认的）。

### 六、顺手修掉的两个真机问题
- **IPv6 地址解错**：`/proc/net/tcp6` 是「4 个 32 位字、每字主机字节序（小端）」，旧代码按 4 hex 一组直接拼，
  真机解出 `0000:0000:0000:0000:FFFF:0000:0100:007F` 这种不存在的地址。改为按 4 字节分组、组内反转，
  IPv4-mapped 直接还原成 `127.0.0.1`，其余交 `InetAddress` 做标准压缩。
- **归属包名大片空白**：`PackageManager.getPackagesForUid()` 在 Android 11+ 被**包可见性**过滤，只能查到自己
  （真机实测 10478 查得到，10494/10468 一律 null）。改为先查本进程、查不到再走 shell 的
  `cmd package list packages -U`（5 分钟缓存）。修复后真机 30 条里 27 条带包名，剩下 3 条是系统 uid 1020（AID_SYSTEM，本就无包名）。

### 七、踩坑记录
- Kotlin 块注释**可以嵌套**。KDoc 里写 `/proc/net/*` 会新开一层嵌套注释，触发 `Syntax error: Unclosed comment`，
  并连带整个 `object LocalPorts` 解析失败，报一串 `Unresolved reference 'LocalPorts'`（30+ 条连锁错误）。
  已在文件头注释里写明「注释禁止出现斜杠＋星号」。
- `String` 没有 `forEachLine` 扩展（只有 `File` / `BufferedReader` 版本），要写 `lineSequence().forEach {}`。

### 八、验收
- `flutter analyze` 0 error（32 条全 info）；`flutter test` 53/53 全绿（新增 3 条：`/api/ports` 来源、`/api/info` portsSource、`LocalPortsSnapshot` 语义）
- `go vet ./...` 通过；`go test ./...` ok；`GOOS=windows GOARCH=amd64` 交叉编译成功
- 三重验证：libapp.so 快照串 `arm64 android compressed-pointers` ✅ /
  aapt2 `versionName=1.13.0 versionCode=15` ✅ / apksigner SHA-1 `98a40dd4…` 一致 ✅ /
  Manifest 含 `rikka.shizuku.ShizukuProvider` + `com.qitongshebeihulian.abc.shizuku` + `moe.shizuku.client.V3_SUPPORT` ✅
- **真机闭环**：未授权时 `/api/ports` 返回 `source=own, full=false, count=2`（8089 + 47777）；
  点授权（`grant=0`）后 `source=shizuku, full=true, count=30`，含 `com.qtwl.gateway`(8889)、`com.ai.assistance.operit`(8094)、
  `sh.haven.app`、`io.github.acedroidx.frp` 等真实归属，IPv4-mapped IPv6 已还原为 `127.0.0.1`。
---
## v1.12.0 — 2026-12-20  本机端口清单互通 + 单设备详情页 + Shizuku 引导

> ⚠️ **本节有一处事实错误，已在 v1.13.0 更正**：Android 10+ 的 SELinux 对 `untrusted_app` 域一律拒绝读
> `/proc/net/{tcp,tcp6,udp,udp6}`，并非「零权限可读」。v1.12.0 的端口清单在真机上恒为空表，
> v1.13.0 起改为「直读 → Shizuku 授权 → 降级」三级。下文保留原始描述以作版本追溯。
### 一、自动获取本机所有监听端口
- 新增原生对象 `LocalPorts`（Kotlin，174 行）：解析 `/proc/net/tcp|tcp6|udp|udp6`，TCP 只取 LISTEN（state=0A）、UDP 取已绑定端口；去重 + 按 (protocol, port) 排序。
- **零权限、全机型**：Android 的 SELinux `proc_net` 域允许普通 App 读取 `/proc/net/*`（真机实测 `-r--r--r--`），无需 root / Shizuku / 任何运行时权限。
- 归属识别：`uid == Process.myUid()` 识为本应用；`uid < 10000` 标系统；其余用 `PackageManager.getPackagesForUid(uid)` 反查包名。
- 地址归一：`0.0.0.0`/`::`/全零 IPv6 统一为 `*`（全接口对外），回环地址保留原值（UI 用 `exposed` 判断是否对外）。
### 二、对端能看 / 能复制 / 能直接打开
- 新增 `GET /api/ports`，返回 `{ok, count, ports:[...]}`；`/api/info` 同步带上 `ports` 字段（一次探活就能看到摘要）。
- 条目八字段（两端同构）：`port / protocol / localAddr / uid / own / system / owner / endpoint`。
- Dart 模型 `LocalPortInfo`：带 `exposed` / `urlFor(host)` / `kindLabel` 三个便捷 getter。
- Windows 端同构：`windows_app/ports.go`（`netstat -ano` + Linux `/proc/net/*` 双路），`http.go` 同增 `/api/ports` 与 info.ports。
### 三、UI：本机端口区 + 单设备详情页
- 首页「本机网络」卡内新增「本机端口」区：逐一列出 `ip:port`，单项可点击复制、一键浏览器打开（`openUrl`），带刷新。
- 新增 `PeerDetailPage`：点任意在线设备（整行）即进入——上方对端信息（平台/机型/链路/组网IP/时延/文件数）+ 下方对端端口清单（每项可复制、可浏览器打开）。
- 设备操作菜单新增「查看设备详情与端口」入口；长按仍可快速复制 `ip:port`。
- 端口缓存：本机 30s 定时刷新；对端拉取 10s 内复用缓存、30s 后台批量刷新，不重复苛打对端。
- UDP 发现报文附 `portCount`（只带个数不带清单，避免广播包过大丢包），对端需要清单走 `/api/ports`。
### 四、Shizuku / adb 引导入口
- 新增 `shizukuInstalled()`（查包 `moe.shizuku.privileged.api`）与 `openShizuku()`（`shizuku://` scheme 拉起，失败则 `setPackage` 回退）。
- **刻意不走 Shizuku 反射拿端口归属**：反编译 `dev.rikka.shizuku:api:13.1.5` 的 aar 确认仅 18 个类，`Shizuku.newProcess` 为 private、`IShizukuService` 属服务端不在客户端包里 → 反射必抛 ClassNotFoundException。端口归属一律走 UID 反查（零权限就能拿全，无三方依赖）。
### 五、验收
- `flutter analyze` 32 条全 info，零 error 零 warning
- `flutter test` 50/50 全绿（新增 3 条：`/api/ports` 八字段契齐、`/api/info` 带 ports、`LocalPortInfo` 回环与兜底判定）
- `go vet ./...` 通过，`GOOS=windows GOARCH=amd64` 交叉编译成功
- Android：`flutter build apk --release --target-platform android-arm64` 成功
- 三重验证：libapp.so 快照串 `arm64 android compressed-pointers` ✅ / aapt2 `versionName=1.12.0 versionCode=14` ✅ / apksigner SHA-1 `98a40dd4…` 一致 ✅
---
## v1.11.0 — 2026-12-20  后台常在线 + 自启能组网 + 数据迁回私有目录
### 一、后台不显示在线（两个根因）
- **唤醒锁语义升级**：`needWakeLock` 从 `wakeLockEnabled || shareLockRequired` 改为 `running || wakeLockEnabled || shareLockRequired`。前台服务在跑就默认持 `PARTIAL_WAKE_LOCK`，黑屏不再进 Doze 停摆定时器；12h 安全上限前由 `wakeRenewRunnable` 自动续期。
- **退出 App 即断网**：`MainActivity.onDestroy()` 不再把组网交给空壳服务——改为调 `MeshForegroundService.ensureBackgroundEngine()`，由服务内的 headless 引擎接管组网。
- **双引擎互斥**：`MeshBackgroundEngine.uiActive` 由 Activity 维护；回到前台时 UI 引擎接管并 `stopActive()` 停后台引擎，避免双 isolate 各起一份 HTTP/UDP/定时器。
### 二、开机自启后找不到设备
- 新增 `MeshBackgroundEngine.kt`（约 500 行）：服务内建**独立** FlutterEngine，跑专用 entrypoint `meshBackgroundMain`（不 `runApp`，只初始化组网引擎），通道走 `.../native/bg`，与 UI 的 `.../native` 物理隔离。
- Dart 侧：`lib/main.dart` 新增 `@pragma('vm:entry-point') meshBackgroundMain()`；`NativeBridge.bgChannel` / `MethodChannelPathProbe.bgChannel` 两个静态开关路由通道（UI isolate 恒为 false，行为零变化）。
- 后台通道覆盖 `MeshController.init()` 用到的全部原生方法（约 35 个），UI 专属方法（pickFiles/openUrl 等）静默 notImplemented。
- `FlutterLoader` 初始化和引擎创建放到后台线程 + 世代号 `gen` 防竞态，开机直启不会 ANR，也不会建出“幽灵引擎”。
### 三、潜伏已久的存储 bug
- 原生 `filesDir` 返回 `java.io.File` 对象，MethodChannel 无法序列化，Dart 侧永远拿到 null → 一直退回 `systemTemp/qtlink`（缓存目录）。双双改为 `absolutePath`。
- 新增 `LocalStore._migrateFromLegacy()`：首次运行把旧缓存目录的数据搬到 App 私有目录，不覆盖已存在文件，失败不影响启动。
### 四、其他修复
- P2P：`p2pConnect` 不再用隐藏构造 `WifiP2pDevice(addr, type)`，改 `WifiP2pConfig{deviceAddress=...}`；所有 P2P 回调统一走主线程 `reply()`；新增 `Log.i` 记录建组/连接/发现失败原因。
- 后台引擎补上 `setKeepAlive` / `getKeepAlivePrefs` / `setAutoStart` / `stopForegroundService` / `bleScan` 五个方法。
### 验证
- `flutter analyze` 31 条全 info，零 error 零 warning
- `flutter test` 47 条全部通过
- 真机：`dumpsys power` 见 `PARTIAL_WAKE_LOCK 'qtlink:mesh'` 已 ACQ
- 真机：退出 Activity 后 logcat 见 `QtBgEngine: background mesh engine started (entrypoint=meshBackgroundMain)`
- **锁屏 5 分钟长测通过**：熄屏 5 分钟后 `/api/info` uptime 325→643 秒持续递增，本机 UDP 47777 心跳仍按 2.5s/次发出（外部抓包 25s 收 66 包），黑屏不掉线确认修复
- `libapp.so` 快照串含 `arm64 android compressed-pointers`
- Windows 产物名带版本号：`qtlink-windows-amd64-v1.11.0.exe`
---
## v1.10.0 — 2026-12-17  黑屏掉线根治 + 权限直进 + P2P 独立热点共享
### 一、黑屏就掉线：唤醒锁默认关着，Dart 定时器全部停摆
`MeshForegroundService.acquireWakeLock()` 只在 `wakeLockEnabled` 为真时调用，而该标志默认 `false`。屏幕熄灭后 CPU 进 Doze，Dart 侧 4s 巡检 / 6s 探活 / 15s IP 刷新 / 45s 自动发现全部停摆，UDP 心跳断发，对端 12 秒无心跳判本机离线。
- 新增 `shareLockRequired` 标志与 `needWakeLock = wakeLockEnabled || shareLockRequired`
- 共享网络活跃时自动持 `PARTIAL_WAKE_LOCK`，无共享时释放（不做无脑常持，不燃电）
- 持锁上限 12 小时防泄漏，`onDestroy` / `ACTION_STOP` 必须释放
- Dart 侧 `_syncShareWakeLock()` 幂等同步，避免 4 秒巡检每次都打跨平台通道
### 二、权限已授予则直进主界面
`BootstrapGate._check()` 以前只判 `Onboarding.isDone()`，而 `markDone()` 写在 `HomeShell` 首帧回调里，进程提前被杀就永远判首启。现改为同时校验四项权限状态，全已授予则直接进 HomeShell，只有真缺才走引导页。
### 三、P2P 独立热点共享（非系统手机热点）
用 WiFi Direct `createGroup` 自建独立组，不动系统手机热点 API。主设备点一下，自己拉起独立热点；附近装了本 App 的设备在「附近设备」里直接看到并点连接，无需手输密码。
- 原生新增 `p2pCreateGroup` / `p2pRemoveGroup` / `p2pGroupInfo` / `p2pLocalIp`
- 建组前先 `removeGroup` 清旧组避免 BUSY，成功后 1200ms 回读组信息拿 SSID/密码/本机 IP/已连台数
- `P2P_UNSUPPORTED` / `BUSY` / `ERROR` 转为可读提示，不再只报错码
- UI 新增「共享热点（P2P 独立网络）」卡片，展示 SSID、密码、本机 P2P 地址、已连台数，带防连点保护
### 四、开发指南新增第 12～15 章
把本次踩过的坑全部写进 `DEV_GUIDE.md`：AOT 快照平台不匹配、唤醒锁默认关闭、权限已授仍跳引导页、P2P 共享网络架构。
### 验证
- `flutter analyze` 31 条全为 info 级，零 error 零 warning
- `flutter test` 47 条全部通过
- `libapp.so` 快照串含 `arm64 android compressed-pointers`
- Windows 产物名带版本号：`qtlink-windows-amd64-v1.10.0.exe`
---
## v1.9.0 — 2026-12-17  真·修复启动崩溃 + 补齐 v1.6～v1.8 全部功能
### 真凶找到了（logcat 实锤，不是猜的）
APP 卡在启动图标的真实原因，真机 logcat 一句话就撂明白了：
```
Snapshot not compatible with the current VM configuration:
  snapshot requires '... arm64 linux no-compressed-pointers'
  but the VM has    '... arm64 android compressed-pointers'
```
**AOT 快照的目标平台是 `linux`，而 Android 引擎要的是 `android` + `compressed-pointers`。**
从 v1.6.0 开始构建链换成了面向 linux 的 gen_snapshot，从那一刻起每一版都跑不起来。
### 各版 libapp.so 快照配置铁证
| 版本 | 快照配置 | 结果 |
|---|---|---|
| v1.5.0 | `arm64 android compressed-pointers` | ✅ 正常 |
| v1.6.0 / v1.7.0 / v1.8.1 | `arm64 linux no-compressed-pointers` | ❌ 卡图标 |
| **v1.9.0** | `arm64 android compressed-pointers` | ✅ 已真机验证 |
### 修法
构建链回退到 box64 跑 x86_64 gen_snapshot（v1.5.0 验证过的路子），
三个架构（android-arm / android-arm64 / android-x64）的 shim 全部对齐。
box64 在大工程上会 `double free / corrupted size`，所以每次构建前必须清内存，
现在已把这套清理 + 构建顺序固化下来。
### 真机验证（不是“应该能跑”）
- `pm install` 成功，`am start` 后进程存活；
- logcat **零** `Snapshot not compatible`、**零** `Could not create root isolate`；
- 渲染线程 `1.raster` 正常出帧。
### v1.6～v1.8 的功能一个没丢
- v1.6.0：每设备独立共享网络策略（借它上网 / 共享给它，两个方向分开授权）
- v1.7.0：SOCKS5 + HTTP 同端口代理引擎，白名单前置，可视流量统计
- v1.8.0：手机端完整 Web 控制台（与桌面端单源共享）+ `/api/throttle`、`/api/scan`、`/api/open-shared`
- 以上全部保留，本版只是把构建链拉回正轨、让它们真能跑起来。
### Windows 端
- 产物文件名带版本号：`qtlink-windows-amd64-v1.9.0.exe`，以后多版本共存不再混淆；
- 启动横幅、`/api/info` 版本号同步 1.9.0。
### 教训（已写入流程）
以后每版构建完，必须抽查 `libapp.so` 里的快照配置串是不是 `arm64 android compressed-pointers`。
只比文件大小、只搜业务字符串都不够——那些手段在 v1.6～v1.8 全都骗过了。

---
## v1.8.1 — 2026-12-16 紧急修复
### 修掉 v1.8.0 的启动崩溃（卡在图标）
**症状**：v1.8.0 安装后点开只停在启动图标，进不了界面。
**根因**（就一行路径写错）：AOT 编译器 shim 误指向 `engine/linux-arm64/gen_snapshot`，
而 libflutter.so 来自 `engine/linux-arm64-release`。两者不是同一 build 配置，
产物 `libapp.so` 从 6.2MB 涨到 8.3MB，引擎加载时直接崩。
**证据**：v1.7.0 的 libapp.so = 6,226,904；崩坏的 v1.8.0 = 8,258,520；
v1.8.1 修后 = 6,292,440。
**修法**：shim 改指 `linux-arm64-release/gen_snapshot`（同 Dart 3.14.3 release 构建），
并同时修正 android-arm / android-x64 两个架构（之前也错）。
### 一条硬教训（已写进工具链）
AOT shim 的路径必须带 `-release` 后缀，必须与 libflutter.so 同源。
以后换构建机/升级 Flutter 后，先用 `gen_snapshot --version` 验版本，比 libapp.so 字节数（6.2MB 量级才对）。
### 为什么没提前发现
v1.8.0 的验证只看了一业务字符串在 libapp.so 里能不能搜到（能搜到），
没对比 libapp.so 字节数与上一版的量级差。现在已把「libapp.so 尺寸必须与前一版同一量级」
列为发版必查项。
### v1.8.0 的功能全部保留
Web 控制台单源共享、/console、`/api/throttle`、`/api/scan`、`/api/open-shared`、
设置页控制台入口——一个不少，本版只是修构建链。

---
## v1.8.0 — 2026-12-16
这一版的主题是：**手机上也能用完整控制台**，并且和电脑端不出现第二份实现。
### 控制台单源共享
手机端新增 `/console` 路由，直接把桌面端那份 `ui/index.html` 输出出去
（由 `tools/gen_console.sh` 生成 `lib/core/console_page.g.dart` 常量）。
- 两端页面永远一样：改一处，手机与电脑同时生效；
- 不复制第二份 HTML，不存在「桌面端加了功能手机端忘了」这类漂移；
- `/` 仍保留原来的轻量设备页，老链接不断；
- 响应带 `Cache-Control: no-store`，改完刷新即见新版，不会被手机浏览器缓存拖住。
### 补上控制台依赖的 3 个接口
桌面端控制台一直用着这三个接口，手机端之前没有，页面在手机上会点不动：
| 接口 | 语义 | 没实现时的行为 |
|---|---|---|
| `GET /api/throttle` | 读当前限速 | 返回 `{ok, bytesPerSecond}`，未运行时为 0 |
| `POST /api/throttle?bps=N` | 设限速，0＝不限速 | 回调未注入时回 **501**，绝不假装成功 |
| `POST /api/scan` | 手动重新查找设备 | 立刻返回 `ok`，扫描在后台跑，不等它 |
| `POST /api/open-shared` | 打开共享目录 | 同上，未注入回 501 |
两个设计取舍写在这里：
- **限速直接复用 App 内 `setThrottleBps`**，不是另开一条路。所以控制台改限速和 App 内改限速完全等价：立即生效、写进 `advanced.json`、重启还在。
- **扫描不阻塞响应**：`scanNearby()` 要广播 burst + 子网扫网 + 探活，几秒级的活。若 `await` 它，控制台按钮会一直转圈；改成 `unawaited` 后立刻回 `{ok:true}`，前端自己轮询设备列表（原型就是按这个假写的）。测试用 800ms 慢回调专门锁死这条：响应必须在 600ms 内回来。
### 打开共享目录：Android 没有「资源管理器」这个 API
共享目录在 App 私有目录 `filesDir/qtlink/shared`，第三方文件管理器没权限浏览，
直接 `ACTION_VIEW` 一个目录 URI 只会失败。所以原生侧做三件事，任一成功即算成功：
1. 路径写进剪贴板（用户能立刻粘贴/分享）；
2. Toast 弹出完整路径（明确视觉反馈）；
3. 尽力拉起系统文件管理器到根目录（拉不起来就退到存储设置页）。
### App 内新增「网页控制台」入口
设置页新增卡片：显示当前控制台地址（`http://127.0.0.1:端口/console`）+ 一键用系统浏览器打开。
用 `127.0.0.1` 而不是局域网 IP 是刻意的：页面本身无鉴权，靠回环地址把它限制在本机，
不让同网段其他设备随手打开；同时也避免 WiFi/热点切换后地址变化。
### 测试与校验
- 新增 10 条用例（共 **47 条**全绿）：`/console` 单源元素校验、`/console.html` 兼容、
  throttle 的 GET / 501 / 400 / 生效回显、scan 的 405 / 501 / 后台不阻塞、open-shared 的 405 / 501 / 透传；
- `flutter analyze` 零 error、零 warning。
### 兼容与安全
- 全部为新增路由与新增可选回调，老客户端不调这三个接口完全无感；
- 远程设备仍然只能「请求」，共享授权必须本机亲手点，这一版没有放松任何一条边界；
- 控制台默认只在本机回环可访问（App 内入口固定 127.0.0.1）。

---
## v1.7.0 — 2026-12-16
这一版的主题是「共享网络不再是一句策略，而是真能上网」。
前一版只解决了「允不允许」，这版把「允许之后怎么用」补齐：双端各起一个真正的
SOCKS5 + HTTP 代理引擎，被授权的设备填上 `本机IP:端口` 就能借网。
### 新增：网络共享引擎（Android + Windows 双端实体实现）
- 手机端新增 `lib/core/proxy_engine.dart`（约 500 行），桌面端新增 `windows_app/proxy.go`（约 420 行），
  两端语义严格对齐，均只用标准库/`dart:io`，不给安装包增体积。
- **一个端口讲两种协议**：服务端看首字节分流——`0x05` 走 SOCKS5，其余按 HTTP 处理
  （`CONNECT host:port` 隧道 + 普通 HTTP 代理请求）。用户只需记「端口+1」。
- SOCKS5 支持 IPv4 / 域名 / IPv6 三种目的地址，无认证（授权在 IP 白名单层完成）；
  非 `CONNECT` 命令回 `REP=0x07`，客户端不支持无认证回 `0xFF`，目标不可达回 `REP=0x05`，
  都是协议规定动作，客户端能正确显示错误而不是挂死。
- HTTP 侧支持两种模式：`CONNECT` 建立隧道（HTTPS 走这条）、普通代理请求改写为
  origin-form 并剥掉 `Proxy-Connection`/`Proxy-Authorization` 头；目标不可达回 `502`。
### 新增：白名单鉴权前置（安全底线）
- 代理端口一接受连接就先判 `authorize(对端IP)`：不在授权名单里立刻断链并累加 `rejected` 计数，
  绝不先握手再判断，避免被当成扫描器或免费梯子。
- 授权判定只认 IP：TCP 层拿不到设备 ID，宁可严格也不误放。代价是已授权设备换 IP 后需重连一次。
- 手机端 `_shareAuthorize` 匹配被授权 peer 的 `ip`/`meshIp`/`advertisedIps` 三类地址；
  桌面端匹配对端表 IP 并额外放行本机回环（控制台自测用）。
### 新增：代理随策略自动启停，重启后自动恢复
- 任一设备被授权即开代理，全部撤销即停，用户不需要额外点「启动代理」。
- 端口固定取 HTTP 端口 +1，被占用时 +1..+20 退避，与 HTTP 服务同一套策略。
- App 启动与桌面端启动时都按 `advanced.json` 里持久化的策略自动恢复，上次开着共享不会悄悄失效。
- `/api/share` 的 `GET` 与 `POST action=set` 返回值都增加 `proxy` 段：
  `{running, port, active, total, rejected, bytesUp, bytesDown, lastError?}`，双端字段完全同构。
### 新增：共享状态可视化
- 手机端组网页在开启共享后多出一张「网络共享（本机作出口）」卡：代理地址、并发隧道、
  累计会话、上行/下行流量、已拒绝次数、最近异常，一眼看清有没有人在蹭。
- 桌面端 Web 控制台在设备表上方实时显示同一组数据，5 秒轮询刷新。
### 修复（开发过程中被自身测试抓出的 4 个真缺陷）
- **SOCKS5 握手错位**：`_serve` 已消费 VER 字节，`_serveSocks5` 又读了一次 VER，
  导致后续所有字段整体错一格，握手永远失败。已改为从 NMETHODS 起读。
- **HTTP CONNECT 首包丢失**：客户端常把 TLS ClientHello 与 `CONNECT` 同一批发来，
  原实现把头部之后的字节留在局部缓冲里丢掉，表现为「HTTPS 全部握手失败」。
  已改为逐字节定位 `\r\n\r\n` 并把尾字节精确转入转发缓冲。
- **长连接被误杀**：读超时 20 秒原实现会把空闲中的隧道直接标记关闭，
  keep-alive 连接 20 秒就掉线。已改为隧道泵无限等待，靠 `abort()` 主动唤醒。
- **僵尸协程泄漏**：隧道结束后上行协程仍在空等一个超时，每条隧道泄漏一个挂起 Future，
  长时间运行会累积。已在 `finish()` 里先 `abort()` 唤醒再销毁连接。
### 测试
- 新增 `test/proxy_engine_test.dart`（11 个用例）与 `windows_app/proxy_test.go`（4 个子用例），
  双端各自真起 socket 验证：未授权拒绝、SOCKS5 握手+透传、域名地址解析、
  非 CONNECT 命令码、不支持认证回 0xFF、CONNECT 隧道含首包、普通代理改写与剥头、502 兜底、端口退避。
- e2e 增加 `proxy` 字段契约断言，确保任一端未注入回调时结构也不缩水。
- 手机端 `flutter test` 37/37 全绿，桌面端 `go test` 全通过，`flutter analyze` errors=0。
### 兼容与安全
- 旧客户端完全不调代理端口就完全无感知；`/api/share` 只新增字段，未改任何既有字段含义。
- 代理默认不启动：没有任何设备被授权时端口根本不监听，不存在「悄悄开放出口」的情况。
---
## v1.6.0 — 2026-12-16
这一版的主题是「每台设备可单独决定：谁能用我的网、我能用谁的网」。

### 新增：每设备独立的网络共享策略（Android + Windows 双端同构）
- 新增 `PeerSharePolicy`：对每台已发现设备保存两个**互相独立**的开关——
  - `allowShareToMe`：允许这台设备把网络共享给我（我走它的出口上网）；
  - `allowMeShareTo`：允许这台设备使用我的网络出口（它走我的网）。
- 为什么不用单一「共享网络」开关：借网和给网是两种完全不同的信任关系。你可能愿意用办公室电脑的网，但不愿意让它走你的手机流量——单开关做不到这种区分。
- 策略持久化在 `advanced.json` 的 `sharePolicies`，按 peerId 索引，重启 App / 重连设备后仍保留。
- 手机端设备卡片直接内嵌两个紧凑开关（不用进二级菜单），离线设备开关置灰不可点，避免误以为是策略失效。
- 桌面端 Web 控制台「附近设备」表格新增「网络共享」列，两个勾选框逐台设置，勾「共享给它」时二次确认，防止误触。

### 新增：`GET/POST /api/share`（双端契约一致）
- `GET` 返回 `{ok, enabled, count, peers:[{peerId, peerName, allowShareToMe, allowMeShareTo}]}`，
  任意一端、第三方脚本都能用同一份结构读取全量策略。
- `POST` 分两种语义，这是本版的安全核心：
  - **不带 `action`** = 远端设备发来的「请求」：只记录意图并向本机用户提示，**绝不写策略、绝不自动授权**；
  - **带 `action:"set"`** = 本机控制台/设备页自己改策略：才真正落盘。
- 为什么必须这样分：远程设备若能自己打开你的网络出口，等于任何同网段设备都能白嫖你的流量。授权动作只能由手机/电脑持有者亲手完成。
- 手机端收到请求后，在「在线设备」列表顶部弹黄色横幅，逐条给「同意 / 拒绝」，也可一键「全部拒绝」；确认后微信提示「已允许 XX 使用本机网络」。

### 修复：跨端版本号长期不一致
- 桌面端 `appVersion` 一直停在 `1.4.0`（启动横幅、`/api/info`、`ident.json` 都是旧值），
  已被手机端当成旧版。本版统一为 `1.6.0`，两端 `/api/info` 版本号终于对得上。
- 顺手把 `advanced.json` 的读写收敛到一个 `cfgFile` 结构，`sharePolicies` 用 `omitempty`，
  确保读不到该字段时不会把内存里已有的授权抹掉。

### 兼容与安全
- 旧版客户端不调 `/api/share` 就完全无感知；不带 `action` 的旧式 POST 一律按「请求」处理，不会被误当成授权。
- 测试新增 3 个 e2e 用例，专门锁死「远程请求不得自动授权」这条底线（26/26 全绿）。
---
## v1.5.0 — 2026-12-16

这一版的主题是「传得可控、断了能续」：把传输底盘做扎实——限速、续传、任务不丢，双端完全对齐。

### 新增：传输限速（Android + Windows 同语义）

- 手机端新增令牌桶限速器：7 档预设（不限速 / 8 / 4 / 2 / 1 MB/s / 512 / 256 KB/s），传输页顶部与工具条均可调，**进行中的传输下一 chunk 立刻生效**，不必中断重传。
- 桌面端同构实现：`newThrottleReader` 给任意 `io.Reader` 套令牌桶，上传、下载两条链路都走限速。
- 桌面端新增 `GET/POST /api/throttle`：Web 控制台「限速」下拉框直接改本机配置，落盘 `advanced.json`，重启保留。
- 为什么限速放在全局而非按设备：真实瓶颈是这台机器的出口带宽，多对端同时拉文件时，全局上限才是用户想要的语义。
- 桶容量取「速率 × 0.25 秒」，既能吸收小突发，又不会让限速形同虚设；单次申请超过桶容量时自动拆分为多轮，避免大 chunk 永远凑不够。

### 重大修复：Android 端发文件其实没有断点续传

- v1.4.0 只在 Windows 端 `transfer.go` 做了续传，Android 的 `pushFile` 仍是裸流直推——**两端能力不对称**，手机发大文件时断网就得从头再来。
- 新增 `lib/core/transfer_engine.dart`（Dart 版等价实现）：先查 `upload-status` 拿真实偏移 → 带 `x-qtlink-total` + `offset` 续传 → 失败按 1s/2s/4s 退避，每轮**重新查询对端真实进度**，绝不信任内存里的旧值。
- 对端已完整收到同名文件时直接跳过，不做无意义重传。
- 下载侧改为确定性临时文件名 `<名字>.dlpart`，支持 `Range: bytes=<起>-` 续传；对端不支持 Range（返回 200）时自动清零重下，不会拼出损坏文件。

### 新增：传输任务持久化与断点续跑

- 传输记录写入 `advanced.json`（保留最近 20 条），重启 App 不再看到空列表。
- 上次被杀时仍在跑的任务，重启后标记为「上次传输被中断，点重试可从断点续传」，不再假装成功。
- 传输页每条失败任务新增「断点续传」按钮，进行中任务新增「取消」按钮；取消在下个 chunk 边界生效，**已写入的字节不丢**。
- 落盘做了节流（强制立即写、常规最多 2 秒一次），避免上千 chunk 反复写 json 把闪存写穿。
- 进度刷新节流到 200ms/次，大文件传输时 UI 不再卡顿。

### 兼容与安全

- 不带 `x-qtlink-total` 头的旧客户端行为与 v1.4.0 完全一致。
- 失败/取消时保留 `.part` 与 `.dlpart`，这是续传的前提；只有成功才清理临时分片。

---

## v1.4.0 — 2026-12-16
这一版的主题是「传得稳、看得见」：大文件不再怕断，Windows 端有了图形控制台，设备寻址不再靠运气。
### 新增：断点续传（Android + Windows 双端同构）
- 新增 `GET /api/upload-status?name=`：返回 `{exists, size, finalized, target}`——`.part` 是否在、已收多少字节、最终文件是否已完整存在，对端据此决定从哪开始续传。
- `POST /api/upload` 支持 `offset` 查询参数 + `x-qtlink-total` 请求头：未收满时返回 `{partial:true, size, total}` 并**保留 `.part`**，收满才原子落盘。
- `.part` 采用**确定性文件名**（`<安全名>.part`），重名序号推迟到最终 rename 时计算——否则两次请求之间序号漂移会让续传找不到已收数据。
- 越权防护：`offset` 超过已收字节时返回 409 拒绝，防止伪造偏移撑大文件。
- 下载侧支持 `Range: bytes=<起>-`：合法返回 206 + `Content-Range`，越界返回 416 + `bytes */total`。Windows 端直接用标准库 `http.ServeContent` 内建实现。
- **向后兼容**：不带 `x-qtlink-total` 头的旧客户端行为与 v1.3.0 完全一致。
### 新增：Windows 图形控制台（浏览器拖拽传文件）
- 桌面版内置单页控制台，`go:embed` 打进 exe，零额外文件；运行后浏览器打开 `http://127.0.0.1:<端口>/` 即可使用。
- 五个卡片：本机身份 / 附近设备 / 传文件（拖拽区 + 进度条）/ 共享目录 / 实时日志。
- 上传走 XHR 进度 + 串行队列（一次一个，不把小水管挤死），**队列里每个文件都带断点续传与 3 次退避重试**。
- 控制台里新增 `console` / `ui` 命令，自动用系统浏览器打开（Windows 用 `rundll32 url.dll,FileProtocolHandler`）。
### 新增：批量传输与设备寻址加固
- `push <键> <文件或通配符> [更多文件…]`：支持一次推多个文件，Windows 下自动展开通配符、按绝对路径去重，日志带 `[i/total]` 前缀与末尾「成功 N，失败 M，总耗时」汇总。
- 新增传输引擎 `transfer.go`：每轮失败后按 1s/2s/4s 退避重试，每轮重新查询对端真实偏移续传，对端已完整存在则直接跳过。
- **修复发错文件的严重隐患**：`peers.snapshot()` 原来直接遍历 Go map，顺序每次随机，`list` 显示的序号与 `push 1` 实际命中的设备会错位。现改为确定性排序（在线优先 → 名字 → ID）。
- `push` / `pull` / `files` 均支持**序号或设备名**寻址（如 `push 我的手机 photo.jpg`）；名字片段匹配到多台时列出候选，绝不瞎猜。
- `files <设备>` 改为表格展示（名称 / 大小 / 修改时间），不再裸打原始 JSON。
### 体验与健壮性
- 控制台 CORS 补齐 `range`、`x-qtlink-total`、`x-qtlink-pin` 请求头与 `content-range` 暴露头——否则浏览器跨域预检会拦掉续传请求。
- 设备身份里的 `platform` / `model` 不再写死 Windows，改为按运行时平台回报（Windows / macOS / Linux）。
- `.part` 半截文件不再出现在文件列表里（Android `listSharedFiles` 与 Windows `listFiles` 均已过滤）。
- Windows 端新增 `QTLINK_HOME` 环境变量支持便携模式（配置与共享目录可放到 U 盘/任意目录）。
- 补齐 `go vet` / `gofmt` 全量通过，新增 3 条 Dart 单测（分片续传、偏移越权拦截、Range 206），总计 23 条全绿。
---

## v1.3.0 — 2026-12-16
这一版的主题是「从能用到好用，从手机走向全平台」：补上系统级集成能力、根治断网即瘫的老毛病，并新增 Windows 桌面客户端。

### 重大修复：断开 WiFi 后组网瘫痪（必须杀进程才能恢复）
- 根因一句话：UDP 发现与 HTTP 服务的 socket 只在启动时绑定一次。WiFi 一断，系统销毁底层网络，socket 表面不报错、发包却静默丢进虚空。重连后 IP 变了，旧 socket 还挂在已经消失的网卡上 —— 于是怎么都不通。
- 三层根治：
  1. 新增原生 `NetworkWatcher`（基于 `ConnectivityManager.NetworkCallback`），在系统层面监听断开/重连/换网段/开热点，立即上报 Dart 侧；
  2. Dart 侧新增 `_onNetworkChanged`，收到事件后按四步重建：刷新本机 IP → 清僵尸 peer → 重建 UDP 与 HTTP socket → 立刻广播恢复 + 立即探活；
  3. HTTP 重建失败时自动退避重试（300/600/900ms 三档）并支持 +1..+20 端口接续，绝不静默失败。
- 断网期间状态栏明确显示「网络已断开，等待重新连接…」，恢复后显示「网络已恢复 · 端口 N」。
- 设置页新增「一键修复组网」手动兜底按钮，同时展示当前网络类型（WiFi / 移动数据 / 有线 / 未连接）。

### 新增：启动时的权限一站式引导
- 首启自动进入权限引导页，一键批量申请通知、附近的设备、蓝牙、忽略电池优化、存储（旧系统）等全部权限；系统弹窗一次弹完，不逐项打断。
- 页面逐项展示真实授权状态（已授权 / 待授权），并写明「为什么需要这个权限」；被永久拒绝的项提供「去设置」直接跳转。
- 包含通知渠道被关闭、电池白名单未加入等隐性坑的检测与提示。
- 非首启每次启动也会静默核对一次权限，有缺项只提示不打断。
- 设置页随时可重新进入「权限检查」。

### 新增：常驻通知栏更有用（不再只是亮着一个图标）
- 通知升级为极简常驻样式（新渠道 `qtlink_mesh_min`，最低重要性、静音、不震动、锁屏不显内容），满足「在顶部显示就行」的要求。
- 文案动态更新，一眼看到状态：「3 台在线 · 端口 8089」/「待机中 · 端口 8089 · 暂无设备」/「服务未运行 · 点开重新启动」。
- 刷新有节流（内容不变不刷、最快 3 秒一次），避免无意义重绘。

### 新增：控制中心快捷启停磁贴
- 新增 `MeshTileService`，在下拉控制中心添加「綦桐组网」磁贴即可一键启停组网。
- 磁贴显示真实状态（组网已开 / 组网已关），并在 Android 11+ 显示副标题「点击停止 / 点击启动」。
- 服务启停后自动请求系统刷新磁贴状态，不显示假状态。
- 设置页内含添加磁贴的图文步骤说明 + 「刷新」按钮。

### 新增：隐藏多任务开关
- 设置页新增「隐藏多任务」开关：开启后本 App 从最近任务列表消失，但通知栏图标照常保留、后台服务照常运行。
- 刻意不用 manifest 静态 `excludeFromRecents`（那样用户永远无法关闭），改为运行时给 Activity 设置带该标记的 TaskDescription，可随时开关、可回滚。
- 部分 ROM 不允许运行时修改时会明确提示，不静默失败。

### 新增：外部共享目录（SAF 授权任意文件夹）
- 除 App 内置共享目录外，可通过系统选择器把手机里任意文件夹（DCIM、Download 等）授权给本 App，对端即可直接看到里面的文件，授权一次永久有效。
- 设置页可查看已授权目录、追加授权、一键清空授权。
- 文件清单读取复用系统 SAF 接口，不申请额外存储权限。

### 新增：设备 IP 长按复制
- 组网页的设备卡片上，长按「组网 / 实际 IP:端口」那一行即复制（有 IP 复制 IP:端口，只有组网 IP 时复制组网 IP）。
- 本机组网地址一行同样支持长按复制。

### 新增：Windows 桌面客户端（跨平台互通）
- 新增 `windows_app/`（Go 1.22 单文件 exe，约 5.6MB，零运行时依赖）。
- 与手机端协议 100% 对齐：UDP 47777 广播发现、HTTP 8089 接口（`/api/ping`、`/api/info`、`/api/files`、`/api/download`、`/api/upload`、`/api/peers`）、组网虚拟 IP 同款 FNV-1a 算法。
- 同一 WiFi 下手机与电脑自动互相发现，可直接双向互传文件。
- 提供命令交互窗口：`list` 看设备、`scan` 主动扫网段、`add` 手动加设备、`push` 推送文件、`pull` 拉取文件、`rescan` 重建服务等。
- 已在本机与真实手机端完成互通实测：自动发现成功（正确定位 Android 端设备、端口与组网 IP），双向文件传输校验字节一致。
- 附带完整的 `windows_app/README.md`（快速开始、命令表、常见问题、协议对照）。

### 其它优化
- `NativeBridge` 新增 14 个原生方法：网络监听 4 个、权限引导 4 个、隐藏多任务 2 个、外部目录 3 个、磁贴/通知 2 个。
- 网络事件采用「原生缓存最近一条 + Dart 1.2 秒轮询」而非 EventChannel，冷启动与切后台都不会丢事件。
- 版本号升至 `1.3.0+4`。

---
## v1.2.0 — 2026-12-16
解决三件「用不起来」的硬伤：点查找找不到设备、连上了列表不刷新、蓝牙只做了半截。
### 修复：查找不到附近设备
- 原来只有被动监听 UDP 广播，vivo/小米自带热点、企业 AP 默认开客户端隔离+过滤多播，
  广播根本到不了对端 —— 这就是「点了查找也搜不到」的根因。
- 现在查找走三步：① 广播连发 3 轮（间隔 120ms，同时打 255.255.255.255 与各网卡子网定向广播）；
  ② 对每个网卡所在 /24 段逐 IP 发单播 UDP 探测（每批 64 个 IP、批间 25ms，不打满网卡）；
  ③ 对端收到探测会立即回一轮广播，本机不必干等超时。
- 再加一层 HTTP 兜底：UDP 全被封时，逐批（每批 24 个 IP）请求 `/api/info`，600ms 超时。
  三条路依次覆盖「多播被过滤」「广播被隔离」「UDP 全封」三种路由器限制。
### 修复：已连接设备在线状态不同步
- 原来手动/中继设备被 `if (p.isManual) continue;` 直接跳过超时判定，`online` 永远不翻转。
- 新增探活循环：每 6 秒对所有已知设备真实请求 `/api/info`（2 秒超时），
  成功即刷新在线、时延、名字、机型、文件数；失败只累加计数，**连续 2 次失败才判离线**，避免抖动误判。
### 新增：组网虚拟 IP（多设备互通标识）
- 网段固定 `10.66.0.0/24`，本机为 `10.66.0.1`，其余设备按身份哈希稳定落在 `10.66.0.2~254`。
- 真实 IP 会随 WiFi 变化（192.168.1.x ↔ 192.168.43.x），虚拟 IP 持久化不变 ——
  设备卡片上「组网 10.66.0.7 · 实际 192.168.1.8:8089」两行同时显示，谁是谁一眼看明白。
- 主设备与被连设备 IP 信息通过 `/api/info` 与 UDP 报文互通，互不冲突。
### 新增：机型自动识别
- 通过原生 `Build.MODEL` 读取机型（如 V2171A），持久化到身份文件，
  广播与 `/api/info` 都带上，设备列表可直接看到对方是什么手机。
- 首次启动即自动分配虚拟 IP 并落盘，重启不丢。
### 新增：自动连接开关（按需省电）
- 开关打开：每 45 秒一次轻量探测（只发广播 + 探活已知设备，不扫 254 个 IP），
  新设备自动纳入组网并分配虚拟 IP。
- 开关关闭：本机完全不主动发包，只被动应答别人 —— 适合「只想被连、不想乱连」。
- 开关状态持久化，重启保持。
### 新增：蓝牙互补通道（局域网被隔离时的最后一条路）
- BLE 广播携带身份摘要（`qtlink|id8|meshIp|port`），GATT 控制特征承载完整身份 JSON，
  对端连上读一次即可拿到名字/IP/机型，读完立即断开（单设备 60 秒内只读一次，控功耗）。
- 双向握手：写入特征时回写本机身份，双方互相可见。
- 全部使用低功耗档：`ADVERTISE_MODE_LOW_POWER` / `SCAN_MODE_LOW_POWER` / `TX_POWER_LOW`。
- 机型不支持外设广播时自动降级为「只扫描」，仍能发现支持广播的设备。
- 独立开关，可单独关闭进一步省电；关闭不影响局域网主链路。
### 界面
- 「发现与连接」卡片：本机组网地址 + 机型、全宽查找按钮（查找中显示进度圈）、两个开关（自动发现/蓝牙）。
- 在线设备卡片：头像叠实时绿色在线点、在线/离线色块、组网 IP 与实际 IP 双行、链路/机型/蓝牙信号/时延/文件数。
- 区块标题显示 `在线设备（在线数/总数）`，空态文案随扫描状态变化。
### 已知限制
- 主动连方把自身网络（如移动数据）共享给被连方上网属于系统级热点/NAT 能力，
  普通应用无权实现，本版仅预留 `sharedNet` 字段与 IP 互通，未做真实网络共享。
- 蓝牙定位为发现 + 控制 + 小消息（实测 1~2Mbps），大文件仍走 WiFi/中继。

---

## v1.1.0 — 2026-12-16

从「局域网组网」升级为「全端互通平台」：局域网之外，还能走公网中继跨网络互通。

### 新增：公网中继（frp 内置）

- 随 APK 内置 frpc 0.61.1（arm64 静态链接，13.7MB），放在 nativeLibraryDir 直接 exec，
  不依赖用户装任何额外工具、不需要 root。
- 设置页可配服务器地址/端口/令牌/公网端口/TLS，保存即生效，不需要重启 App。
- 中继状态机：未启用 / 启动中 / 已连接 / 重连中 / 连接失败，实时在首页状态框显示。
- 断线自动重连，指数退避（2→4→8→16→32 秒，上限 60 秒）；
  连续失败 8 次后停止，避免死循环耗电，并在日志里明确提示检查配置。
- 握手超时保护：12 秒内没登录成功就判失败重来，不会「假启动」。
- 退出用 SIGTERM，3 秒不退再 SIGKILL，防止僵尸进程。

### 新增：端口转发（内网互通）

- 任意「本机端口 → 目标 host:port」，把对端服务映射到本地直接用。
  例如 `8080 → 192.168.1.8:8089`（对端网页）、`13389 → 对端:3389`（远程桌面）。
- 多条规则并存，单条绑定失败只标记该条错误，不影响其他规则。
- 实时统计每条规则的活跃连接数、累计连接数、累计字节数。
- 规则持久化，重启 App 自动恢复。

### 新增：链路自适应切换

- 每 8 秒判定一次，按优先级自动选路：局域网（同 WiFi 且能探测到对端）→
  WiFi 直连 → 公网中继；全不可用时保持现状，避免状态来回抖动。
- 切 WiFi / 断 WiFi 时不再「断线」，只是链路标签变化，对端列表与传输任务保留。

### 新增：首页底部状态框

- 折叠态一行摘要：链路模式 + 网络类型 + 中继状态 + 转发数 + 错误数。
- 再下面一行是最近一条终端日志（等同「终端状态」一瞥）。
- 点开是完整滚动日志（带时间戳、按级别着色），支持清空与发送/接收计数。

### 新增：后台保活（Android 允许范围内的最强组合）

- 前台服务常驻（connectedDevice 类型），通知栏一条低优先级「组网服务运行中」。
- `START_STICKY`：被系统回收后自动重建。
- `stopWithTask=false` + `onTaskRemoved` 保留：从多任务划掉 App 后服务继续跑。
- 开机自启开关（默认关闭，用户不开启就不自启，避免骚扰与耗电）。
- 电池优化白名单引导（弹系统授权页，不静默改设置）。
- 唤醒锁默认**不**持有——中继靠 TCP 心跳、发现靠 UDP 广播，都不需要 CPU 常驻；
  只有用户显式开启保活时才持 partial lock，且上限 12 小时防泄漏。

### 变更

- 应用内版本号 1.0.0 → 1.1.0（versionCode 1 → 2，可覆盖升级）。
- 新增权限：前台服务、唤醒锁、开机自启、通知、蓝牙（为第二批蓝牙通道预置）。

### 已知边界（不做虚假承诺）

- 「隐藏多任务栏」在非系统签名、非 root 环境下无法实现；
  本版通过前台服务 + START_STICKY 达到同等情况下的最高存活率，
  但国产 ROM 的一键清理仍可能杀掉进程，需用户在系统「电池/自启动」里额外放行。
- 蓝牙通道本版只落权限与架构位，实际 RFCOMM 控制通道在下一批交付。
- WiFi Direct 在部分 ROM 上受限且需二次授权，本版以中继兜底，不承诺「绝对无感」。


### 构建产物修正
- 修正 release 引擎 strip 缺失问题：此前 `libflutter.so` 未被 strip（169.8MB），导致 APK 虚胖至 189.7MB；修复后 `libflutter.so` 为 11.3MB，APK 体积 **31.2MB**（含内置 frpc 13.7MB），功能与签名完全一致。
- 固化 AOT 构建稳定性：`gen_snapshot` shim 增加 `BOX64_MALLOC_HACK=2` / `BOX64_DYNAREC_BIGBLOCK=0` / `BOX64_DYNAREC_STRONGMEM=2`，解决 box64 下 `double free or corruption` 导致的 AOT 崩溃。

---
## v1.0.0 — 2026-12-16

首个公开版本。

### 核心能力

- **局域网自动发现**：UDP 广播（magic `qtlink`，协议 `rev 1`）为主通道，2500ms 心跳，2.5 秒内互相发现，12 秒无心跳判定离线
- **WiFi Direct 直连**：无路由器时走系统 P2P；注册 `WIFI_P2P_PEERS_CHANGED_ACTION` 广播持续回填设备列表（`discoverPeers` 的 onSuccess 只代表搜索已启动，此刻列表为空，需等 4 秒）
- **手动 IP 兜底**：广播被路由器 AP 隔离拦掉时，直接填对方 IP + 端口
- **三重通路并存**：任一通路可用即组网成功；无 WiFi Direct 硬件的机型自动降级为「UDP + 手动 IP」，不崩盘

### 文件与页面

- 共享目录管理：添加/移除文件，显示大小与修改时间
- 双向传输：推送（对端 `/api/push`）与拉取（对端 `/api/download`），逐块进度回调
- 传输任务列表：进度条 + 首页导航徽标计数
- Web 预览页：纯静态 HTML，15 秒自动刷新，含设备信息卡片 / IP 列表 / 对端设备表 / 文件表 / 上传入口
- 中文文件名走 RFC5987 `filename*=UTF-8''` 编码，不乱码

### 安全约束

- 文件名路径穿越清洗：`..`、`/`、`\` 全拦，绝不写到共享目录之外
- 上传先写 `.part` 临时文件，完成后原子 rename，中断不留脏文件
- 重名自动追加序号，不覆盖已有文件
- 所有异常转 JSON 响应，不抛裸 500

### 稳定性

- 端口被占用时自动 +1..+20 退避重试，全失败才报错
- 从后台返回前台自动探活（`/api/ping`），socket 被系统回收则重建服务
- UDP 接收改为 `while(true)` drain，避免堆积数据报丢失

### 工程与文档

- Flutter 3.50 + Kotlin 原生层（MethodChannel），minSdk 24 / targetSdk 36
- `flutter analyze` 0 error / 0 warning
- 20 项测试全绿：11 项单测（文件名清洗、掩码广播地址、体积换算、进度裁剪、模式往返、对端去重、HTML 转义）+ 9 项端到端（双真实 HTTP 服务互打，含 300KB 字节完整性、重名加序号、路径穿越拦截、404 JSON、端口冲突降级）
- 品牌图标生成脚本 `tools/gen_icon.py`（PIL，靛蓝→青渐变 + 三节点组网）
- 启动页统一品牌深底，消除深色 UI 前的白闪
- 签名材料不入库，`key.properties` 查找顺序：`-PqitongKeyProperties` → `QT_KEY_PROPERTIES` → `$HOME/key.properties` → `android/key.properties`，都无则回退 debug 签名

### 已知限制

- WiFi Direct 在部分 ROM 需用户手动二次授权，厂商差异较大
- 大文件（>2GB）不支持分片续传，中断需重传
- 无后台常驻前台服务：App 被系统杀死后组网中断，重开自动重建
- release APK 仅构建 arm64 单架构
