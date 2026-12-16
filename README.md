# 綦桐设备端到端组网 · qtlink

> 两台 Android 手机（现在也支持 Windows 电脑），同一个 WiFi 就能组网：互相看见、互相传文件、浏览器直接预览对方的共享目录。
> 不经过服务器，不依赖账号，不联网也能用。

<p>
<img alt="platform" src="https://img.shields.io/badge/Android-24%2B-4F46E5">
<img alt="platform" src="https://img.shields.io/badge/Windows-x64-4F46E5">
<img alt="flutter" src="https://img.shields.io/badge/Flutter-3.50-06B6D4">
<img alt="version" src="https://img.shields.io/badge/version-1.5.0-0F172A">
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
| `GET /api/info` | `{id,name,port,platform,ips,version,rev,uptime}` |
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
flutter test             # 20 项测试（11 单测 + 9 端到端）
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
    mesh_page.dart       组网主页 + 对端文件浏览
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
