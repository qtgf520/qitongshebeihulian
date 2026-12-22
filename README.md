# 綦桐设备端到端组网 · qtlink

> 两台 Android 手机（现在也支持 Windows 电脑），同一个 WiFi 就能组网：互相看见、互相传文件、浏览器直接预览对方的共享目录。
> 不经过服务器，不依赖账号，不联网也能用。

<p>
<img alt="platform" src="https://img.shields.io/badge/Android-24%2B-4F46E5">
<img alt="platform" src="https://img.shields.io/badge/Windows-x64-4F46E5">
<img alt="flutter" src="https://img.shields.io/badge/Flutter-3.50-06B6D4">
<img alt="version" src="https://img.shields.io/badge/version-1.13.0-0F172A">
<img alt="license" src="https://img.shields.io/badge/license-MIT-06B6D4">
</p>

---

## 这是什么

一个走内网的端到端文件通道。装在两台手机上（或手机 + Windows 电脑），打开即自动发现彼此，随后：

- **看得见** — 双方设备名、局域网 IP、服务端口一目了然，名字和端口都能当场改
- **传得动** — 双向推文件/拉文件，逐块进度条，中文文件名不糊
- **开得看** — 手机浏览器打开 `http://对方IP:8089`，就能浏览、下载、上传对方共享目录里的文件
- **常驻可控** — 通知栏实时显示在线台数与端口，控制中心磁贴一键启停，可开关「隐藏多任务」
- **断了能自愈** — 断 WiFi、换网段、开热点后自动重建组网，不需要杀进程重开
- **断了能接着传** — 大文件传到一半断网/关窗口，重来一次会从断点续传，不用从头再来

没有中转服务器，没有云端账号，没有埋点。数据只在两个局域网节点之间流动。

## 跨平台：手机 ↔ Windows

`windows_app/` 是 Windows 桌面端（Go 1.22 单文件 exe，约 5.9MB，零依赖），与手机端协议 100% 相同：

| 项目 | 值 |
|---|---|
| UDP 发现 | 端口 47777，2500ms 广播一次 + 子网定向广播 |
| HTTP 服务 | 默认 8089，占用时 +1..+20 退避 |
| 组网虚拟 IP | FNV-1a 哈希 → `10.66.0.2~254`（两端算法一致） |
| 文件接口 | `/api/files`、`/api/download`、`/api/upload`、`/api/peers` |

网络断连后 socket 绑在消失网卡上**不会**报错只会静默丢包，v1.3.0 已通过原生 `NetworkCallback` + Dart 侧 socket 重建彻底根治。

## v1.13.0：端口清单改用 Shizuku 授权读取 + 来源标注（修 v1.12.0 空表）
v1.12.0 的端口清单在真机上**恒为空表**。原因不是代码写错，是前提错了：
Android 10+ 的 SELinux 对普通 App（`untrusted_app` 域）**一律拒绝**读 `/proc/net/{tcp,tcp6,udp,udp6}`，logcat 里是
`avc: denied { read } … tcontext=u:object_r:proc_net_tcp_udp:s0 permissive=0`。这一版把它彻底修好并做了来源标注。
### 一、三级数据源：直读 → Shizuku → 降级
1. **直读**：Android 9 及以下 SELinux 仍放行，免费且零开销（`source="direct"`）。
2. **Shizuku**：授权后以 shell(uid 2000) 身份 `cat` 四张表（一条 `sh -c`，`@@@` 分段，只一次 binder 往返）→ `source="shizuku"`。
   新增 `ShizukuBridge`（`pingBinder → checkSelfPermission → requestPermission(10031) → IShizukuService.newProcess`），
   单线程守护池执行、8 秒超时、超时 `destroy()` 远端进程，任何异常返回 null。
3. **降级**：都拿不到时，列出本 App 自己确凿在听的服务端口（组网 HTTP / 共享代理 / 运行中的端口转发 / 中继 / UDP 发现），
   `source="own"`；连这些也没有才是 `none`。空列表从此不再出现。
### 二、对端能分清「全量」和「降级」
- `GET /api/ports` → `{ok, count, source, full, ports:[...]}`；`GET /api/info` 同步带 `portsSource` + `portsFull`。
- `direct|shizuku|desktop` = 全量（`full:true`）；`own|none|unknown` = 降级。Windows 端同步同构。
### 三、界面
- 首页「本机端口」区多一行「来源：xxx」；拿不到全量时插黄色引导条，按状态给按钮：
  「去安装 Shizuku」/「打开 Shizuku」/「授权 Shizuku」/「重新读取」。
- 对端详情页标题更正为「对方端口清单」，并显示来源；空态区分「对方只上报了自身应用端口」与「对方未上报任何端口」。
### 四、顺手修掉的两个真机问题
- **IPv6 地址解错**：`/proc/net/tcp6` 是「4 个 32 位字、每字小端」，旧代码按 4 hex 一组直接拼，解出
  `0000:0000:0000:0000:FFFF:0000:0100:007F` 这种不存在的地址。改为组内反转，IPv4-mapped 还原成 `127.0.0.1`。
- **归属包名大片空白**：Android 11+ 的包可见性过滤让 `getPackagesForUid` 只查得到自己。改为查不到时走
  shell 的 `cmd package list packages -U`（5 分钟缓存）。修复后真机 30 条里 27 条带包名，余下 3 条是系统 uid 1020。
### 五、验证
- `flutter analyze` 0 error；`flutter test` 53/53；`go vet` / `go test` / Windows 交叉编译全过
- 三重验证：libapp.so 快照串 ✅ / `versionName 1.13.0 versionCode 15` ✅ / 签名 SHA-1 `98a40dd4…` ✅
- 真机：未授权 `source=own, full=false, count=2` → 授权（`grant=0`）后 `source=shizuku, full=true, count=30`
  （含 `com.qtwl.gateway`(8889)、`com.ai.assistance.operit`(8094)、`sh.haven.app`、`io.github.acedroidx.frp`）
---
## v1.12.0：本机端口清单互通 + 单设备详情页

> ⚠️ 本节有一处事实错误已在 v1.13.0 更正：Android 10+ 并非「零权限可读」，该版本端口清单真机恒为空表。下文保留原始描述作版本追溯。
这一版把「对方那台机器上到底有哪些服务在监听」变成一眼可见的事：自动扫出本机所有监听端口，
对端能直接看到、复制地址，或者一键用浏览器打开。

### 一、自动获取本机所有监听端口（零权限）
- 新增原生 `LocalPorts`（Kotlin，174 行）：直接读 `/proc/net/tcp|tcp6|udp|udp6`，TCP 只取 LISTEN、UDP 取已绑定端口，去重后按协议与端口排序。
- **不需要 root / Shizuku / 任何运行时权限**：Android 的 SELinux `proc_net` 域本就允许普通 App 读 `/proc/net/*`。
- 归属识别：`uid == 本应用 uid` 标「本应用」，`uid < 10000` 标「系统」，其余用 `PackageManager.getPackagesForUid` 反查包名。
- 地址归一：`0.0.0.0` / `::` 统一成 `*`（全接口对外），回环地址保留原值。

### 二、对端能看 / 能复制 / 能直接打开
- 新接口 `GET /api/ports` → `{ok, count, ports:[{port,protocol,localAddr,uid,own,system,owner,endpoint}]}`。
- `/api/info` 同步带上 `ports` 字段，一次探活就能拿到摘要。八字段两端（Android / Windows）完全同构。
- Windows 端同构：`windows_app/ports.go`（`netstat -ano` + Linux `/proc/net/*` 双路）+ 同名路由。

### 三、界面
- 首页「本机网络」卡内新增「本机端口」区：逐条列出 `ip:port`，点一下复制，点图标直接浏览器打开。
- 新增 `PeerDetailPage`：点任意在线设备整行即进入——上方是对端信息（平台/机型/链路/组网IP/时延/文件数），下方是它的端口清单，每项可复制、可打开。
- 设备操作菜单新增「查看设备详情与端口」入口；长按仍可快速复制 `ip:port`。
- 缓存节流：本机 30 秒刷一次；对端 10 秒内复用缓存、30 秒后台批量刷新，不反复苛打对方。
- UDP 广播只附 `portCount`（个数），不带全量清单，避免广播包过大被路由器丢；要清单走 `/api/ports`。

### 四、Shizuku 引导入口（不是必须）
- 新增 `shizukuInstalled()`（查 `moe.shizuku.privileged.api`）与 `openShizuku()`（`shizuku://` 拉起，失败回退 `setPackage`）。
- **端口归属刻意不走 Shizuku 反射**：反编译 `dev.rikka.shizuku:api:13.1.5` 的 aar 证实仅 18 个类，`Shizuku.newProcess` 是 private、`IShizukuService` 属服务端不在客户端包里，反射必抛异常。UID 反查零权限就能拿全，还少一个三方依赖。

### 五、验证
- `flutter analyze` 32 条全 info，零 error 零 warning；`flutter test` 50/50 全绿（新增 3 条端口用例）
- `go vet ./...` 通过；`GOOS=windows GOARCH=amd64` 交叉编译成功（6,025,728 字节）
- `libapp.so` 快照串含 `arm64 android compressed-pointers`；APK 31,491,960 字节；`versionName 1.12.0 / versionCode 14`
- Windows 产物名带版本号：`qtlink-windows-amd64-v1.12.0.exe`
---
## v1.11.0：后台常在线 + 自启能组网 + 数据不再存缓存
这一版治两个真痛：**App 切后台就掉线**、**开机自启后搜不到任何设备**，另修掉一个潜伏很久的存储 bug。
### 一、后台不显示在线：两种表现，一条根因链的两种表现
- **后台/黑屏掉线**：`needWakeLock` 原先只认「用户手动开极致保活」或「正在共享网络」，前台服务自己跑着反而不持锁。黑屏 CPU 进 Doze，4s/6s/15s/45s 定时器全停，对端 12 秒判死。改成 `running || wakeLockEnabled || shareLockRequired`，服务在跑就持 `PARTIAL_WAKE_LOCK`，12h 上限前自动续期。
- **退出 App 就掉线**：Activity 销毁后 UI 引擎没了、后台引擎也没起，组网彻底断。现在 `MainActivity.onDestroy()` 会把组网交给服务内的 headless 引擎接管；回到前台时 UI 接管、后台引擎自动停，避免双 isolate 抢端口。
### 二、自启后找不到设备：自启原来只拉了“空壳服务”
`BootReceiver` 只调 `MeshForegroundService.start()`，而该服务以前是纯 Kotlin 空壳，不重建 FlutterEngine，Dart 侧 HTTP/UDP/代理一个不启动，所以开机后进程在跑却没组网能力。
新方案：服务内建**独立** FlutterEngine，跑专用 entrypoint `meshBackgroundMain`（不 `runApp`，只初始化组网引擎），通道走 `.../native/bg`，与 UI 引擎的 `.../native` 物理隔离，调用互不覆盖。
### 三、顺手修掉：数据居然一直存在缓存里
真机日志实锤：原生 `filesDir` 返回的是 `java.io.File` 对象，MethodChannel 无法序列化，Dart 侧永远拿到 null → 一直退回 `systemTemp/qtlink`（缓存目录，系统随时清）。改成 `filesDir.absolutePath`，并新增一次性迁移把旧缓存目录的数据搬回 App 私有目录，避免升级后“设备变新机”。
### 四、验证
- `flutter analyze` 零 error 零 warning（31 条均为 info）
- `flutter test` 47 条全部通过
- 真机实测：`dumpsys power` 可见 `PARTIAL_WAKE_LOCK 'qtlink:mesh'` 已 ACQ
- 真机实测：退出 Activity 后 logcat 出现 `QtBgEngine: background mesh engine started`
- `libapp.so` 快照串含 `arm64 android compressed-pointers`
- Windows 产物名带版本号：`qtlink-windows-amd64-v1.11.0.exe`
---
## v1.10.0：黑屏不掉线 + 权限直进 + P2P 独立热点
这一版解决三件事：黑屏就掉线、每次启动都跳权限页、以及一个新能力——不用系统手机热点，自己拉起独立 P2P 网络把网借给附近设备。
### 黑屏掉线的真因
唤醒锁一直没被拿到。`wakeLockEnabled` 默认 `false`，`acquireWakeLock()` 根本不会走。屏幕一熄，CPU 进 Doze，Dart 侧所有 `Timer.periodic`（4s 巡检、6s 探活、15s IP 刷新、45s 自动发现）全停，UDP 心跳一停就被对端 12 秒判死。亮屏后定时器恢复所以自己又活了——就是你看到的「黑屏=掉线」。
修法不是常持锁燃电，而是：**共享网络活跃时自动持 PARTIAL_WAKE_LOCK，没共享时释放**；持锁设 12 小时上限防泄漏。
### 为什么“写了自启”还是掉
`BootReceiver` 默认读 `auto_start_on_boot=false` 直接 skip；即便开了，它也只调 `MeshForegroundService.start()`，而该服务是纯 Kotlin 空壳，不重建 FlutterEngine，Dart 侧的 HTTP/UDP/代理引擎全不启动。这个架构问题已写进 DEV_GUIDE 第 13.4 节。
### 权限已给就直接进界面
以前只看 `Onboarding.isDone()`，而那个标记写在主界面首帧回调里，进程被提前杀就永远判首启。现在直接查四项权限实时状态，齐了就进主界面，真缺才弹引导。
### P2P 独立热点共享（新能力）
不用系统手机热点，走 WiFi Direct `createGroup` 自建独立组：

| 项目 | 说明 |
|---|---|
| 主设备 | 「组网」页里点「开启共享热点」，自己拉起一个独立 P2P 网络 |
| 对端设备 | 在「附近设备」里看到主设备，点连接即可，**不用手输密码** |
| 展示信息 | SSID、密码、本机 P2P 地址、已连台数 |

原生新增 `p2pCreateGroup`、`p2pRemoveGroup`、`p2pGroupInfo`、`p2pLocalIp`，建组前先清旧组避免 BUSY，失败码转人话提示。
### 开发指南新增 4 章
`DEV_GUIDE.md` 新增第 12～15 章：AOT 快照平台不匹配、唤醒锁默认关闭、权限已授仍跳引导页、P2P 共享网络架构。
### 验证
- `flutter analyze` 零 error 零 warning（31 条均为 info）
- `flutter test` 47 条全部通过
- `libapp.so` 快照串含 `arm64 android compressed-pointers`
- Windows 产物名带版本号：`qtlink-windows-amd64-v1.10.0.exe`
---
## v1.9.0：启动崩溃真正修好了（真机 logcat 实锤）
v1.6.0～v1.8.1 装上后卡在启动图标，这一版找到并修掉了真因。
### 真凶是什么
真机 logcat 原话：
```
Snapshot not compatible with the current VM configuration:
  snapshot requires '... arm64 linux no-compressed-pointers'
  but the VM has    '... arm64 android compressed-pointers'
```
AOT 快照编成了 **linux 目标**，Android 引擎要的是 **android + compressed-pointers**。
两边对不上，引擎拒绝创建 isolate，进程活着但界面永远出不来——就是你看到的「卡在图标」。
### 各版本铁证
| 版本 | libapp.so 内嵌快照配置 | 能否启动 |
|---|---|---|
| v1.5.0 | `arm64 android compressed-pointers` | ✅ |
| v1.6.0 / v1.7.0 / v1.8.1 | `arm64 linux no-compressed-pointers` | ❌ 卡图标 |
| **v1.9.0** | `arm64 android compressed-pointers` | ✅ 真机已验证 |
### 真机验证证据
- 直接 `pm install` + `am start`，进程存活；
- `logcat -s flutter:E` 与 `AndroidRuntime:E` **全空**，零错误；
- 截图确认已进入权限引导页，四项权限状态正常。
### v1.6～v1.8 功能全在
每设备独立共享网络授权、SOCKS5+HTTP 同端口代理引擎、手机端 Web 控制台
（`/console` + 限速/扫描/打开共享目录接口）——一个不少，只是以前跑不起来。
### Windows 端
产物名带版本号：`qtlink-windows-amd64-v1.9.0.exe`，多版本可共存。

## v1.8.0：手机端也有完整控制台（与电脑端同一份页面）
以前只能在电脑上看控制台，手机要靠 App 里的几个按钮。这一版把控制台搬到了手机上，
而且不是抄一份，是**同一份页面**：
- 手机端新增 `http://本机IP:8089/console`，内容与 Windows 端 `ui/index.html` 完全一致；
- 由 `tools/gen_console.sh` 自动从桌面端 HTML 生成 Dart 常量，改一处两端同时变；
- 原来的 `http://本机IP:8089/` 轻量设备页照旧保留，老书签不断；
- 页面带 `no-store`，改完刷新即生效。
### 顺带补上控制台要用的 3 个接口
手机端此前缺这三个，页面在手机上点到就是「没反应」：
| 接口 | 作用 |
|---|---|
| `GET/POST /api/throttle` | 读/写传输限速（0＝不限速），与 App 内限速同一套实现，改完立即生效并持久化 |
| `POST /api/scan` | 手动重新查找设备，立刻返回，扫描在后台跑（不让你盯着转圈） |
| `POST /api/open-shared` | 打开共享目录，Android 侧落成「路径进剪贴板 + Toast + 尽力唤起文件管理器」 |
回调没接上时这几个接口一律回 **501**，不会给你一个假的「成功」。
### App 里也加了一键入口
设置页 →「网页控制台」：显示当前地址，一键用系统浏览器打开。
地址固定 `127.0.0.1`：页面本身不做登录，用回环地址把它锁在本机，同网段其他人打不开。

## v1.7.0：共享网络真能用（SOCKS5 + HTTP 代理引擎）
上一版解决了「允不允许共享」，这一版把「允许之后到底怎么上网」做成了真东西：
双端各内置一个代理引擎，被授权的设备把代理指向 `本机IP:端口` 就能借网。

### 一个端口，两种协议
代理端口固定是「HTTP 端口 +1」，同时讲 SOCKS5 和 HTTP（看首字节分流）：

- SOCKS5：支持 IPv4 / 域名 / IPv6 目的地址，无认证（授权已在 IP 白名单层做完）；
- HTTP `CONNECT`：给 HTTPS 建隧道，浏览器、curl、各类客户端都能直接用；
- 普通 HTTP 代理：请求自动改写成 origin-form，并剥掉 `Proxy-Connection` / `Proxy-Authorization`。

所以你只需要记一个端口号，用什么客户端都行。

### 白名单前置：不是谁都能蹭
代理端口接到连接的第一件事就是查对端 IP 有没有被授权，不在名单里立刻断链并计数，
连握手都不给。手机端认三样：对端的 `ip`、`meshIp`、`advertisedIps`。

代价说清楚：只认 IP 是刻意的保守选择（TCP 层拿不到设备 ID），所以**已授权设备换 IP 后需要重连一次**。

### 开关与代理联动，重启自动恢复
- 任一设备被勾上「共享给它」，代理自动开；全部撤销，代理自动停。
- 端口被占时自动 +1..+20 退避。
- App 与桌面端重启后，按 `advanced.json` 里保存的策略自动恢复——不会出现「上次明明开着，这次悄悄没开」。

### 看得见才放心
- 手机端组网页：开启共享后出现「网络共享（本机作出口）」卡片，显示代理地址、并发隧道、
  累计会话、上行 / 下行流量、被拒绝次数。
- 桌面端 Web 控制台：设备表上方实时显示同一组数据，5 秒刷新。

### 这一版顺手修掉的 4 个真问题
都是写测试时被自己抓出来的，不是猜的：

1. **SOCKS5 握手整体错位**：分流时已经读过 VER 字节，握手函数又读一次，后面所有字段错一格，永远握手失败；
2. **HTTPS 首包丢失**：客户端常把 TLS ClientHello 和 `CONNECT` 同一批发来，原实现把头部之后的字节留在局部缓冲丢掉，表现为所有 HTTPS 都连不上；
3. **空闲隧道 20 秒被误杀**：读超时会把 keep-alive 连接当异常关掉，已改为隧道无限等待 + 主动唤醒；
4. **僵尸协程泄漏**：隧道结束后上行协程还在空等一个超时，每条隧道挂一个 Future，长时间跑会累积。

## v1.6.0：每台设备单独设置共享网络
### 两个方向，分别授权
共享网络不是一个开关，而是两个独立方向。对每台设备你都能单独决定：

- **借它上网**：允许它把网络给你用（你走它的出口，省自己的流量）；
- **共享给它**：允许它走你的网络出口（它消耗你的带宽）。

为什么必须拆成两个：你可能愿意用办公室那台一直插着网线的电脑上网，但绝不愿意让同一台电脑跑你的手机流量。单一开关做不到这种区分。

### 谁能打开你的网络出口
这条是安全底线：**远程设备只能「请求」，不能自己打开你的出口。**

- 对方点「借它上网」时，你的手机/电脑只会收到一条请求（设备列表顶部黄色横幅），
  需要你亲手点「同意」才真正生效，也可一键「全部拒绝」；
- 接口层面同样做了硬隔离：不带本机动作标记的 `POST /api/share` 只记意图、绝不写策略，
  测试里专门有一条用例锁死这个行为。

### 一处长期错位顺手修正
桌面端版本号此前一直停在 1.4.0（启动横幅、`/api/info` 都是旧值），手机端会把它当旧版看待。本版统一到 1.6.0，两端版本号终于一致。

## v1.5.0：传输限速 + 断点续传补齐 + 任务不丢

### 限速：别把整条 WiFi 吃满
传大文件时如果不限速，同网段其他人的上网会被明显拖慢。现在两端都能限速：传输页点「限速」选档位（不限速 / 8 / 4 / 2 / 1 MB/s / 512 / 256 KB/s），Windows 控制台也有同样的下拉框。**进行中的传输立刻生效**，不用中断重传。

### 断点续传：手机端补齐
v1.4.0 只在桌面端做了续传，手机发文件断开还得从头上传。现在手机端也有了：先问对端「你收到多少字节了」，从那个位置接着传；失败按 1s / 2s / 4s 退避重试，每一轮都重新核对对端真实进度。

### 任务不丢：重启也能续
传输记录写入本地文件，App 被系统回收后再打开仍能看到进度。失败的任务有「断点续传」按钮，进行中的任务有「取消」按钮（已写入的字节保留，下次还能接着来）。

## v1.4.0：断点续传 + 图形控制台 + 批量传输

### 断点续传（大文件不再怕断）

传一个 2GB 的电影，走到 80% 网断了，以前只能从头再来。现在两端都记住「已经收到多少字节」：

```mermaid
sequenceDiagram
    participant S as 发送端
    participant R as 接收端
    S->>R: GET /api/upload-status?name=movie.mp4
    R-->>S: {size: 1677721600, finalized: false}
    S->>R: POST /api/upload?offset=1677721600<br/>x-qtlink-total: 2000000000
    R-->>S: {partial: false, size: 2000000000}
```

- 收满才落盘，没收到总长就**保留 `.part`** 等下次接着收；
- `.part` 用确定性文件名，重名序号推迟到最后 rename 才算，避免两次请求之间序号漂移；
- 发送端每轮失败后按 1s / 2s / 4s 退避重试，每轮重新问一次真实偏移；
- 对端已经有完整同名文件时直接跳过，不做无用功；
- 下载侧同样支持 `Range: bytes=<起>-`，返回 206 + `Content-Range`，越界 416。

**完全向后兼容**：不带 `x-qtlink-total` 头的旧客户端行为与 v1.3.0 一模一样。

### Windows 图形控制台（浏览器拖拽传文件）

桌面版内置一个单页控制台，用 `go:embed` 打进 exe，不产生任何额外文件。运行后浏览器打开
`http://127.0.0.1:8089/`，或直接在命令行敲 `console` 自动弹浏览器：

| 卡片 | 内容 |
|---|---|
| 本机身份 | 设备名、所有网卡 IP、端口、组网 IP |
| 附近设备 | 在线状态灯、名称、IP:端口、机型、组网 IP、延迟，5 秒自动刷新 |
| 传文件 | 拖拽区 + 进度条 + 串行队列，每个文件都带续传与 3 次退避重试 |
| 共享目录 | 文件表格，一键下载 / 在资源管理器打开 |
| 实时日志 | 彩色分级，最多保留 400 行 |

### 批量传输与设备寻址

```bash
push 1 D:\照片\*.jpg D:\报告.pdf     # 一次推多个，自动展开通配符
push 我的手机 photo.jpg              # 也可以直接写设备名
pull 2 资料.zip
files 我的手机                        # 看对端有什么
```

- 日志带 `[i/total]` 前缀，末尾汇总「成功 N，失败 M，总耗时」；
- **修复了一个会发错文件的隐患**：原来设备列表直接遍历 Go map，顺序每次随机，
  于是 `list` 显示的「1 号」和 `push 1` 实际命中的设备可能不是同一台。
  现已改为确定性排序（在线优先 → 名字 → ID），并支持按设备名寻址，名字有歧义时列候选不瞎猜。

### 其它

- Windows 端新增 `QTLINK_HOME` 环境变量：配置与共享目录可放到 U 盘，做成便携版；
- 设备身份里的平台字段按运行时如实回报（Windows / macOS / Linux），不再写死；
- `.part` 半截文件不会出现在任何一端的文件列表里。

## 四种发现方式（互为兜底）

| 方式 | 适用场景 | 说明 |
|---|---|---|
| **UDP 广播 + 子网扫描** | 同一 WiFi 路由器下 | 广播连发 3 轮 + 逐 IP 单播探测，6 秒探活刷在线状态，连续 2 次失败才判离线 |
| **蓝牙 BLE** | 路由器开了 AP 隔离 / 过滤多播 | 广播带身份摘要，GATT 读完整身份，低功耗档，可单独开关 |
| **WiFi Direct** | 附近无路由器，手机对手机直连 | 走系统 P2P，部分 ROM 需在弹窗二次授权 |
| **手动 IP** | 以上全被拦掉时 | 直接填对方 IP + 端口，一定能连上 |

四者同时启用，任一通路可用即组网成功。无 WiFi Direct / BLE 外设能力的机型自动降级，不崩盘。

## 组网虚拟 IP

每台设备有一个**不随 WiFi 变化**的组网地址：本机固定 `10.66.0.1`，其余设备按身份哈希
稳定落在 `10.66.0.2~254` 并持久化。所以换 WiFi、开热点、切 4G 都不用重新记 IP ——
设备卡片上「组网 10.66.0.7 · 实际 192.168.1.8:8089」两行同时显示，谁是谁一眼分清。

## 功能一览

- 端口清单：自动列出本机所有监听端口（协议 / 地址 / 端口 / 归属应用），对端可查看、复制、一键浏览器打开（v1.12.0；v1.13.0 改为 Shizuku 授权读取 + 来源标注）
- 单设备详情页：点任意在线设备进入，看对端信息 + 它的端口清单（v1.12.0；v1.13.0 加端口来源行）
- 设备身份：设备名、HTTP 端口、发现端口均可运行时修改，写入本地持久化，重启保留
- 共享目录管理：添加/移除共享文件，实时看到文件大小与修改时间
- 文件传输：推送与拉取双向，逐块进度回调节流，任务列表带徽标计数
- Web 预览：纯静态页面，15 秒自动刷新，含设备信息卡片 / IP 列表 / 对端设备表 / 文件表 / 上传入口
- 服务自愈：从后台返回前台自动探活（`/api/ping`），socket 被系统回收则重建服务
- 安全约束：文件名路径穿越清洗（`..`、`/`、`\` 全拦），上传走 `.part` 临时文件后原子 rename，重名自动加序号不覆盖

## v1.2.0：发现可靠性 + 状态实时同步 + 蓝牙组网

这一版专治三个「用不起来」：点查找找不到设备、连上了列表不刷新、蓝牙只做了半截。

### 查找不到设备（根因修复）
- 原来只被动监听 UDP 广播。vivo/小米自带热点、企业 AP 默认开客户端隔离 + 过滤多播，
  广播根本到不了对端 —— 这就是「点了查找也搜不到」的真正原因。
- 现在查找走三步：① 广播连发 3 轮（间隔 120ms，同时打 `255.255.255.255` 与各网卡子网定向广播）；
  ② 对每个网卡所在 /24 段逐 IP 发单播探测（每批 64 个、批间 25ms，不打满网卡）；
  ③ 对端收到探测立即回一轮广播。
- 再加 HTTP 兜底：UDP 全被封时逐批请求 `/api/info`（每批 24 个、600ms 超时）。
  三层依次覆盖「多播被过滤」「广播被隔离」「UDP 全封」。

### 在线状态实时同步
- 原来手动/中继设备被直接跳过超时判定，`online` 永远不翻转。
- 新增 6 秒探活循环：真实请求 `/api/info`，成功刷新在线/时延/名字/机型/文件数；
  失败只累加计数，**连续 2 次失败才判离线**，不会被一次抖动误伤。

### 蓝牙组网（互补发现通道）
- BLE 广播携带身份摘要（`qtlink|id8|meshIp|port`）；GATT 控制特征承载完整身份 JSON，
  对端连上读一次即拿到名字/IP/机型，读完断开（单设备 60 秒内只读一次）。
- 写入特征时回写本机身份，形成**双向握手**，双方互相可见。
- 全低功耗档（ADVERTISE/SCAN LOW_POWER、TX_POWER_LOW），独立开关可关。
- 不支持外设广播的机型自动降级为「只扫描」，仍能发现支持广播的设备。

### 机型识别与自动连接
- 机型经原生 `Build.MODEL` 读取（如 V2171A）并持久化，广播与 `/api/info` 都携带。
- 自动连接开关：打开则每 45 秒轻量探测并自动纳入新设备；关闭则本机完全不主动发包，只被动应答。

## v1.1.0：从「局域网」到「全端互通」

局域网之外，再加一条保底通道，跨网络也能互通。

### 公网中继（内置 frp，不装任何额外工具）

| 项 | 说明 |
|---|---|
| 内置客户端 | frpc 0.61.1 arm64 静态链接，随 APK 打包进 `nativeLibraryDir`，直接 exec，无需 root |
| 配置入口 | 设置 → 跨网络互通：服务器地址 / 端口 / 令牌 / 公网端口 / TLS |
| 生效方式 | 保存即生效，不用重启 App |
| 自动重连 | 指数退避 2→4→8→16→32 秒（上限 60 秒）；连续失败 8 次停止，避免耗电 |
| 状态可见 | 未启用 / 启动中 / 已连接 / 重连中 / 连接失败，首页状态框实时显示 |

### 端口转发（内网互通）

任意「本机端口 → 目标 host:port」，把对端服务映射到本地直接用：

```
本机 8080  →  对端 192.168.1.8:8089     （直接浏览对端网页）
本机 13389 →  对端 192.168.1.8:3389     （远程桌面）
本机 15432 →  对端 192.168.1.8:5432     （数据库）
```

多条规则并存，每条独立统计活跃连接 / 累计连接 / 累计字节；单条绑定失败只标记该条，不影响其他规则；规则持久化，重启自动恢复。

### 链路自适应切换

每 8 秒判定一次，按优先级自动选路：**局域网 → WiFi 直连 → 公网中继**。全不可用时保持现状，避免状态抖动。切 WiFi / 断 WiFi 时不再「断线」，只是链路标签变化，对端列表与传输任务完整保留。

### 首页底部状态框

- 折叠态：链路模式 + 网络类型 + 中继状态 + 转发数 + 错误数
- 再一行：最近一条终端日志（等同「终端状态」一瞥）
- 点开：完整滚动日志（时间戳 + 级别着色）+ 发送/接收计数 + 清空

### 后台保活

| 手段 | 效果 |
|---|---|
| 前台服务（connectedDevice） | 通知栏一条低优先级常驻，进程不易被回收 |
| `START_STICKY` | 被系统杀掉后自动重建 |
| `stopWithTask=false` | 从多任务划掉 App 后服务继续跑 |
| 开机自启开关 | 默认关闭，用户开启才自启 |
| 电池优化白名单引导 | 弹系统授权页，不静默改设置 |
| 唤醒锁 | **默认不持有**，避免白白耗电；用户显式开保活才持 partial lock，上限 12 小时 |

> 边界说明：「隐藏多任务栏」在非系统签名、非 root 环境下无法实现。本版以前台服务 + START_STICKY 达到同等情况下的最高存活率，但国产 ROM 的一键清理仍可能杀进程，需在系统「电池/自启动」里额外放行。

## 技术架构

```
┌─────────────────────────────────────────────┐
│              Flutter UI (Dart)              │
│  主页 · 共享文件 · 传输任务 · 设置           │
└────────────────┬────────────────────────────┘
                 │ MeshController (ChangeNotifier 单例)
     ┌───────────┼────────────┬──────────────┐
     ▼           ▼            ▼              ▼
  UDP 广播    HTTP 服务    Web 页面       本机持久化
 Discovery   QtHttpServer  HTML 模板     LocalStore
     │           │
     └─────┬─────┘
           ▼
   Kotlin 原生层 (MethodChannel)
   filesDir · 网卡枚举 · WiFi 状态
   WiFi Direct · 文件选择 · MediaStore
```

### 协议契约

对端 App 与浏览器都依赖这套接口，改动必须同步协议版本号。

| 路由 | 说明 |
|---|---|
| `GET /` | Web 预览页 |
| `GET /api/ping` | `{ok:true, rev:1}` — 前台探活用 |
| `GET /api/info` | `{id,name,port,platform,ips,version,rev,uptime,ports,portsSource,portsFull}`（v1.12.0 起带本机端口摘要，v1.13.0 起带来源与是否全量） |
| `GET /api/ports` | v1.12.0 新增 / v1.13.0 加来源 / v1.14.0 加 `appName`：`{ok,count,source,full,ports:[{port,protocol,localAddr,uid,own,system,owner,appName,endpoint}]}` — `source` 为 `direct`/`shizuku`/`desktop` 时是系统全量，`own`/`none`/`unknown` 为降级（只有本应用端口或没取到）；`appName` 是对方 App 的人类可读名（取不到为空串，由对端回落 owner） |
| `GET /api/icon?pkg=` | v1.14.0 新增：应用图标按需拉取。成功 200 + `image/png` + `Cache-Control: public, max-age=86400`；包名缺失/非法（`com..app`、`a/b`、路径穿越、空串、>128 字符）或取不到图标一律 404 JSON `{ok:false,error:'icon unavailable'\|'icon not found'}`，非法包名不触达图标回调。不内联进 `/api/ports` 是因为 30 个端口 × 约 3KB ≈ 90KB 会把清单打满 |
| `GET /api/files` | `{files:[{name,size,modified}]}` |
| `GET /api/download?name=` | 二进制流，中文名走 RFC5987 `filename*=UTF-8''` |
| `POST /api/upload?name=` | 收原始字节流（非 multipart）；v1.4.0 起支持 `offset` + `x-qtlink-total` 断点续传 |
| `POST /api/push?name=` | 同上，供对端 App 直推 |
| `GET /api/upload-status?name=` | v1.4.0 新增：`{ok,exists,size,finalized,target}` — 查已收字节数 |
| `GET /api/peers` | 对端列表 |

- 请求头统一带 `x-qtlink-rev: 1`
- 下载支持 `Range: bytes=<起>-`（v1.4.0），合法返 206 + `Content-Range`，越界 416
- 默认 HTTP 端口 8089，被占用自动 +1..+20 退避；默认发现端口 47777
- 所有异常转 JSON，不抛裸 500

## 快速开始

### 环境要求

- Flutter 3.50+ / Dart 3.9+
- Android SDK（minSdk 24 / targetSdk 36）
- JDK 17

### 构建

```bash
flutter pub get
flutter analyze          # 应为 0 error / 0 warning
flutter test             # 50 项测试全绿
flutter build apk --release --target-platform android-arm64
```

产物：`build/app/outputs/flutter-apk/app-release.apk`

### 签名

签名材料**不入库**。仓库仅在 `android/app/build.gradle.kts` 里声明了查找顺序：

1. `-PqitongKeyProperties=/path/to/key.properties`
2. 环境变量 `QT_KEY_PROPERTIES`
3. `$HOME/key.properties`
4. `android/key.properties`

四者都找不到时自动回退 debug 签名，保证新检出可直接跑通。

### 两台设备实测步骤

1. 两台手机装同一个 APK，连同一个 WiFi
2. 各自打开 App，进「设置」确认设备名与端口
3. 回到主页，2~3 秒内应看到对方设备出现
4. 进「共享文件」添加文件 → 在主页选对方设备推送
5. 手机浏览器访问 `http://对方IP:8089` 看 Web 预览页

## 项目结构

```
lib/
  main.dart              四页 IndexedStack + NavigationBar（传输徽标）
  core/
    models.dart          LinkMode / NetAddr / Peer / RemoteDeviceInfo / SharedFile / TransferTask
    native_bridge.dart   MethodChannel 封装 + MiniHttp 轻客户端
    local_store.dart     配置与文件清单持久化
    theme.dart           深色主题 + AppColors
    web_page.dart        Web 预览页 HTML 模板
    http_server.dart     8 条路由的 HTTP 服务
    discovery.dart       UDP 广播发现
    mesh_controller.dart 状态聚合中枢
  ui/
    widgets.dart         通用组件
    mesh_page.dart       组网主页 + 本机端口区 + 对端文件浏览
    peer_detail_page.dart 单设备详情页（对端信息 + 端口清单）
    files_page.dart      共享目录管理
    transfers_page.dart  传输任务进度
    settings_page.dart   设备名 / 端口 / 状态
test/
  core_test.dart         11 项单测
  e2e_test.dart          9 项端到端（双真实 HTTP 服务互打）
android/app/src/main/kotlin/com/qitongshebeihulian/abc/MainActivity.kt
tools/gen_icon.py        品牌图标生成（PIL）
```

## 已知限制

- WiFi Direct 在部分 ROM 需用户手动二次授权，且不同厂商行为差异较大
- 大文件（>2GB）支持断点续传（v1.4.0 起），但单次 HTTP 请求仍受内存与网络超时限制，超大文件建议用 CLI `push`（自动分段重试）而非浏览器拖拽
- 无后台常驻前台服务：App 被系统杀死后组网中断，重开自动重建
- 仅构建 arm64 单架构
- 主动连方把自身网络（移动数据）共享给被连方上网属系统级热点/NAT 能力，普通应用无权实现，
  本版只做 IP 信息互通与虚拟 IP 标识，未做真实网络共享
- 蓝牙通道定位为发现 + 控制 + 小消息（实测 1~2Mbps），大文件仍走 WiFi/中继

## 文档

- [`DEV_GUIDE.md`](DEV_GUIDE.md) — 开发规范、环境坑位表、协议契约、打包签名流程

## 许可

[MIT](LICENSE)
