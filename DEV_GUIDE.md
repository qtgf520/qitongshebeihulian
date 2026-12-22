# DEV_GUIDE — Operit Flutter 工作区开发指南

> 本文件是该工作区的**唯一流程铁律**。任何改动前必须先读完本文件，顺序不可颠倒。

---

## 0. 项目身份

| 项 | 值 |
|---|---|
| 项目名 | qtlink（綦桐设备端到端组网） |
| 类型 | Flutter 跨平台（主目标 Android，保留 iOS / Web / Linux / macOS / Windows 骨架） |
| 工作区根 | 仓库根目录（下文记作 `$WS`） |
| 构建环境 | Ubuntu 24.04 (proot, aarch64) 或任意 x86_64 Linux / macOS；下文以本机为例 |
| 包名 | 见 `android/app/build.gradle.kts` |
| Flutter SDK | `$HOME/flutter` |
| Android SDK | `$ANDROID_HOME`（本机为 `$HOME/Android`，含 build-tools / platforms / ndk） |
| Java | JDK 17 |
| Gradle | 由 `android/gradle/wrapper` 固定版本，无需预装 |

---

## 1. 环境初始化（首次或环境损坏时）

```bash
bash android/setup_android_env.sh
```

脚本行为（幂等，可重复执行）：
1. apt 安装 wget/curl/aria2/unzip/zip/xz-utils/git
2. 确保 JDK17 + `JAVA_HOME`
3. 设置 `FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn`、`PUB_HOSTED_URL`（自动测速选官方或镜像）
4. 安装 Flutter stable 到 `$HOME/flutter`（arm64 用官方 generic Linux bundle + 官方 arm64 Dart SDK 补齐）
5. `flutter precache --linux --android`
6. 通过 sdkmanager 安装 platform-tools / platforms;android-36 / build-tools;36.0.0 / cmake / ndk
7. **替换 aapt2** 为 `android/tools/aapt2/aapt2-arm64-v8a`（sha256 校验，x86 版在 arm64 上跑不了）
8. ARM64 下为 CMake/NDK 的 x86_64 工具链加 **box64** 包装，ninja 强制走 native
9. 写 `~/.bashrc` 持久化环境变量，更新 `android/local.properties`
10. 跑一次 Gradle warmup 让 patched aapt2 进缓存

⚠️ 脚本带 `set -e`，耗时 10~30 分钟（首次要下 ~1.4G SDK），**必须后台跑**：

```bash
setsid nohup bash android/setup_android_env.sh > /tmp/flutter_setup.log 2>&1 < /dev/null &
tail -f /tmp/flutter_setup.log
```

---

## 2. 常用命令

```bash
flutter --version            # 版本自检
flutter doctor -v            # 环境体检
flutter pub get              # 拉依赖
flutter analyze              # 静态检查（必须 0 error）
flutter test                 # 单元/widget 测试
flutter build apk --release  # Android 出包
flutter build web --no-tree-shake-icons   # Web 出包
flutter run -d web-server --web-hostname 0.0.0.0 --web-port 5013  # 浏览器预览
```

终端会话不继承 `~/.bashrc` 时，先手工导出：

```bash
export PATH=$HOME/flutter/bin:$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools:$PATH
export ANDROID_HOME=${ANDROID_HOME:-$HOME/Android} ANDROID_SDK_ROOT=$ANDROID_HOME
export JAVA_HOME=${JAVA_HOME:-/usr/lib/jvm/java-17-openjdk}
export FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn
export PUB_HOSTED_URL=https://pub.flutter-io.cn
```

---

## 3. 备份纪律（强制）

任何文件修改前：

1. 单文件备份：`<file>.bak_<YYYYMMDD_HHMM>_<版本名>`
2. 跨多文件/大改动：先打工作区快照
   ```bash
   WS=$(git rev-parse --show-toplevel)
   BK=$HOME/backup_ws/backup_$(date +%Y%m%d_%H%M)
   mkdir -p $BK && tar -czf $BK/ws.tar.gz -C $(dirname $WS) $(basename $WS)
   ```
3. 同类备份**只保留最近 3 个**，超出自动删除：
   ```bash
   ls -1dt $HOME/backup_ws/backup_* | tail -n +4 | xargs -r rm -rf
   ```
4. 改坏了优先回滚最近备份，不用 git 覆盖本地未提交改动。

---

## 4. 版本号规则

版本号在 `pubspec.yaml` 的 `version:` 字段，格式 `主.次.修+构建号`。

- 修 bug：修订位 +1，构建号 +1（`1.0.0+1` → `1.0.1+2`）
- 加功能：次版本 +1，构建号 +1（`1.0.1+2` → `1.1.0+3`）
- 不兼容重构：主版本 +1
- **升号 → 备份 → 改码 → analyze → test → 构建 → 记录**，顺序不可颠倒
- 改完同步在 `CHANGELOG.md` 追加条目（无此文件则新建）

---

## 5. 编码规范

- 遵循 `analysis_options.yaml` 的 `flutter_lints`，`flutter analyze` 必须 0 error
- 目录：`lib/` 放业务代码，按 `features/<模块>/` 分层；`lib/core/` 放网络、主题、常量
- 状态管理：小项目 `setState`/`ValueNotifier`，中大型用 `provider` 或 `riverpod`（引入前先在 pubspec 声明并评估包体积）
- 网络请求必须：超时（connect/receive ≤ 15s）+ try/catch + 错误态 UI，禁止裸 `http.get`
- 所有异步回调（`setState` 前）必须 `if (!mounted) return;`
- 列表用懒加载（`ListView.builder`），禁止一次性 `Column` 渲染长列表
- 禁止硬编码密钥/Token 进代码，走 `--dart-define`
- UI 主题色统一在 `lib/core/theme.dart`（主色靛蓝 #4F46E5、青 #06B6D4、深底 #0F172A、卡片 #1E293B）

---

## 6. Android 打包与签名

- **当前使用证书**：`qitongshebeihulian.jks`，别名 `qitongshebeihulian`
  - store 密码与 key 密码：`<见本地 key.properties，禁止写入仓库>`
  - 原件：保存在本机离线介质（不入库、不公开）
  - 工作副本：复制到纯 ASCII 路径后使用（避免中文目录导致 Gradle 读 properties 编码异常；sha256 需与原件一致）
  - 证书指纹：SHA-1 `98:A4:0D:D4:B2:7B:D0:24:BE:6C:DB:A3:6E:45:AA:82:B0:9C:39:25`，SHA-256 `8B:18:03:11:…:16:D9`，Owner `CN=綦桐, C=CN`，有效期至 3025-04-18
- **密钥配置在仓库外**：`key.properties`（`storeFile=<绝对路径>`）
  - 可用 `-PqitongKeyProperties=/path/to/key.properties` 或环境变量 `QT_KEY_PROPERTIES` 覆盖
  - 找不到配置时自动回退 debug 签名，保证 `flutter run --release` 在新检出可用
  - **任何情况下不得把 jks / key.properties 提交入库**
- 流程：`flutter clean` → `flutter pub get` → `flutter build apk --release` → `apksigner verify` → 版本号核对
- ARM64 环境首次打包前必须确认 aapt2 已替换（`file $ANDROID_HOME/build-tools/*/aapt2` 显示 aarch64）
- **签名方案**：release 输出 v2 + v3（v1 因 minSdk 24 被 AGP 正确跳过）。校验方式：
  ```bash
  $ANDROID_HOME/build-tools/36.0.0/apksigner verify --verbose --print-certs app-release.apk
  ```
- ⚠️ **AGP 9 DSL 坑**：`enableV1Signing / enableV2Signing / enableV3Signing` 属于 **SigningConfig**，写在 `signingConfigs.create("release") { ... }` 内；写在 `buildTypes.release { ... }` 里会报 `Unresolved reference`（AGP 9 的 BuildType 已不再暴露这些属性）。

---

## 7. 缺陷处理标准

1. 先看完整报错栈，定位根因，不贴症状补丁
2. arm64 环境常见坑：
   - `aapt2 ... Exec format error` → 未替换 ARM64 aapt2
   - `Could not find cmake` / cmake 段错误 → box64 包装未生效
   - `dart-sdk ... arm64` 缺失 → 重跑脚本 `ensure_flutter_arm64_dart_sdk`
3. 修复后必须验证：`flutter analyze` + `flutter test` + 目标平台实际构建/运行
4. 修复可能引出的连带问题要在交付中写明

---

## 8. Web 预览与调试

- `.operit/config.json` 已配好端口 5013 的 web-server 预览
- 起服务：`flutter run -d web-server --web-hostname 0.0.0.0 --web-port 5013`
- 构建产物：`build/web/`，可 `python3 -m http.server` 静态兜底

---

## 9. 任务收尾必报

完成率 / 改动文件清单 / 备份路径 / 版本号 / 验证结果（analyze、test、build 的真实输出）/ 未完成项与阻塞原因。

---

## 10. ARM64 环境已知坑与修复（必读）

| 症状 | 根因 | 修复 |
|---|---|---|
| `Your project's Gradle version (8.14.0) is lower than Flutter's minimum supported version of 9.3.1` | Flutter 3.50.3 要求 Gradle ≥9.3.1、AGP 9.3.1、Kotlin 2.4.20 | wrapper 改 `gradle-9.5.0-all.zip`；`settings.gradle.kts` 改 AGP `9.3.1` / Kotlin `2.4.20`；`app/build.gradle.kts` 去掉 `kotlin-android` 与 `kotlinOptions`，改用 `kotlin { compilerOptions { jvmTarget = JVM_17 } }` |
| wrapper 下载 `services.gradle.org` 超时 | 官方源被限速/阻断 | 已预置到 `~/.gradle/wrapper/dists/gradle-9.5.0-all/<hash>/`，也可 `curl https://mirrors.aliyun.com/macports/distfiles/gradle/gradle-9.5.0-all.zip` |
| `Could not GET ... download.flutter.io/io/flutter/*.jar ... 522` | storage.flutter-io.cn 引擎 CDN 间歇 522 | 可自建本地 maven 镜像（`$HOME/flutter-maven-local`）；`android/build.gradle.kts` 会在该目录存在时自动启用，也可用 `-PqtFlutterMavenLocal=` 或 `QT_FLUTTER_MAVEN_LOCAL` 指定 |
| `AAPT2 ... Daemon #0: Daemon startup failed` | AGP 9.3.1 自带 x86_64 aapt2，aarch64 无法执行 | 见 `android/setup_android_env.sh` 的 `replace_aapt2`（把缓存内 aapt2 jar 与 transform 目录里的二进制换成 arm64 版并清 transform） |
| Release APK 里查不到 `AndroidManifest.xml`，`apksigner` 报 `Missing AndroidManifest.xml` | 替换进去的 arm64 aapt2 比 AGP 9.3.1 内置版旧，`optimizeReleaseResources` 用它产出的 APK 是坏的（debug 不走该任务，所以 debug 正常） | `gradle.properties` 加 `android.enableResourceOptimizations=false`（已加） |
| `Target android_aot_release_android-arm64 failed: Failed to find .../android-arm64-release/linux-arm64/gen_snapshot` | Flutter 官方只发 x86_64 宿主的 gen_snapshot（flutter/flutter#152281，源码明写 TODO），aarch64 宿主却按 `linux-arm64` 找 | 为 `android-*-release/profile` 的 `gen_snapshot` 建 box64 wrapper（参见第 10 节末尾说明） |
| `AOT snapshotter exited with code -6`（SIGABRT） | 构建时 R8 + AOT 并发，手机内存吃紧被杀 | 重试即可（本机实测第二次成功） |
| `llvm-objcopy.real: error: unknown argument '-o'` | NDK x86_64 工具在 box64 下参数解析受限；**release 的 strip 任务必踩**，debug 不踩 | 已把 `$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-objcopy` 改为 bash 兼容层：把 `-o OUT IN` 重写为 `IN OUT` 后 `exec box64 .../llvm-objcopy.real`。NDK 重装或清理后必须重建该脚本，否则 release 在 strip 阶段中断 |
| 构建内存被系统杀 | 模板 `gradle.properties` 默认 `-Xmx8G`，手机仅 11G | 已改为 `-Xmx2048m`，勿调回 |

### 一次性修复脚本

- `android/setup_android_env.sh` 的 `replace_aapt2` 函数 — 刷新 Gradle 缓存后 aapt2 又被还原时重跑该步骤
- `$HOME/flutter-maven-local` — 引擎包本地仓库（debug 全套 + release 全套），仅本机可选优化

### 首次构建产物实测（2026-12-16）

- `build/app/outputs/flutter-apk/app-debug.apk` 671MB（含 validation layer，debug 正常）
- 包名 `com.example.operit_flutter_project`，minSdk 24 / targetSdk 36
- 模板默认包名已改为 `com.qitongshebeihulian.abc`（见第 11 节），上述为改名前记录

---

## 11. qtlink · 綦桐设备端到端组网（本项目现状）

### 11.1 项目定位

两台装同一 App 的 Android 设备，同一 WiFi 局域网或 WiFi Direct 附近直连时自动发现彼此，
互看 IP/端口/设备名（可改），互传文件，浏览器可打开对方 Web 页面预览共享目录。

### 11.2 工程事实

| 项 | 值 |
|---|---|
| pubspec name | `qtlink` |
| 包名 / applicationId | `com.qitongshebeihulian.abc` |
| versionName / Code | `1.3.0` / `4` |
| targetSdk / minSdk | 36 / 24 |
| 构建命令 | `flutter build apk --release --target-platform android-arm64` |
| 产物 | `build/app/outputs/flutter-apk/app-release.apk`（约 176MB，仅 arm64） |
| 构建脚本 | `/tmp/qtlink_build.sh`（内含 JDK/PUB_CACHE/镜像环境变量，建议长期保留） |
| 图标生成 | `python3 tools/gen_icon.py`（PIL 生成五档 mipmap，靛蓝→青渐变 + 三节点组网） |

### 11.3 目录结构

```
lib/
  main.dart              HomeShell：四页 IndexedStack + NavigationBar（传输任务徽标）
  core/
    models.dart          LinkMode / NetAddr / Peer / RemoteDeviceInfo / SharedFile / TransferTask
    native_bridge.dart   NativeBridge 单例（MethodChannel 封装）+ MiniHttp 轻客户端
    local_store.dart     本机配置与共享文件清单持久化（filesDir/qtlink 下）
    theme.dart           深色主题 + AppColors（#4F46E5 / #06B6D4 / #0F172A / #1E293B）
    web_page.dart        对端浏览器 Web 页（纯静态 HTML 模板 + 15s 自动刷新）
    http_server.dart     QtHttpServer：8 条路由
    discovery.dart       DiscoveryService：UDP 广播发现（magic=qtlink, rev=1）
    mesh_controller.dart MeshController：状态聚合中枢（ChangeNotifier 单例）
    onboarding.dart      首启标记（.onboarded 文件，v1.3.0）
  ui/
    widgets.dart         QtCard / QtKv / QtStatusDot / QtSectionTitle / QtEmpty / qtConfirm / qtToast
    mesh_page.dart       组网主页 + RemoteFilesPage（对端文件浏览与拉取）
    files_page.dart      共享目录管理 + 推送选择器
    transfers_page.dart  传输任务进度列表
    settings_page.dart   设备名 / 端口 / 服务状态 / 本机地址 / 关于 + SystemSection
    permission_guide.dart 首启权限引导页（v1.3.0，逐项实审 + 一键批量授权）
    system_sections.dart  系统集成区（隐藏多任务 / 外部共享目录 / 网络修复 / 磁贴引导）
test/
  core_test.dart         11 项单测（sanitizeName、broadcastOf 掩码、sizeLabel、progress、LinkMode、Peer.key、HTML 转义）
  e2e_test.dart          9 项端到端（双真实 QtHttpServer：ping/info/上传下载字节一致/重名加序号/穿越拦截/HTML/404/端口降级）
android/app/src/main/kotlin/com/qitongshebeihulian/abc/MainActivity.kt   499 行原生实现
```

### 11.4 协议契约（对端与浏览器都依赖，改前必看）

| 路由 | 说明 |
|---|---|
| `GET /` | 返回 Web 预览页（设备信息 / IP / 对端表 / 文件表 / 上传入口） |
| `GET /api/ping` | `{ok:true, rev:1}`，用于前台探活 |
| `GET /api/info` | `{id,name,port,platform,ips,version,rev,uptime}` |
| `GET /api/files` | `{files:[{name,size,modified}]}` |
| `GET /api/download?name=` | 二进制流，中文名走 RFC5987 `filename*=UTF-8''` |
| `POST /api/upload?name=` | 收**原始字节流**（非 multipart），`.part` 临时文件 → 原子 rename |
| `POST /api/push?name=` | 同上，供对端 App 直推 |
| `GET /api/peers` | 对端列表 JSON |

- 请求头带 `x-qtlink-rev: 1`；所有 OPTIONS 返回 CORS 预检头。
- 发现协议 UDP 默认端口 47777，HTTP 默认 8089（被占用自动 +1..+20 退避）；心跳 2500ms；对端 12s 无心跳判离线。
- 上传重名自动追加序号；文件名做路径穿越清洗（`..`、`/`、`\` 全拦）。

### 11.5 Kotlin 原生层要点

- MethodChannel 名 `com.qitongshebeihulian.abc/native`，与 Dart 侧字符串**必须一字不差**，否则全部原生调用静默失败。
- `filesDir` 返回 `context.filesDir.absolutePath`，Dart 侧 LocalStore 再拼 `qtlink` 子目录。
- `saveToDownloads`：API≥29 走 MediaStore.Downloads（`IS_PENDING` 1→0），API<29 走 `Environment.getExternalStoragePublicDirectory`。
- `p2pDiscover` 内建 4 秒 `postDelayed` 才返回结果（onSuccess 只代表搜索已启动，此时 peers 列表还是空的），UI 侧必须容忍该延迟。
- 所有通道方法 try/catch 返回默认值，无 WiFi Direct 的机型自动降级为「UDP + 手动 IP」双通道，不崩。

### 11.6 本项目专属坑位

| 症状 | 根因 | 修复 |
|---|---|---|
| analyze 报 `web_page.dart` 一堆 `missing_identifier` | 内嵌 JS 里的 `$` 被 Dart 当字符串插值解析 | JS 变量改名（`$` → `el`），避免与 Dart 插值冲突 |
| 端口冲突不起服务 | 固定端口被占 | 启动失败在 +1..+20 内退避重试，全失败才报错 |
| release strip 阶段 `objcopy unknown argument '-o'` | 见第 10 节 objcopy 行 | 重建 NDK objcopy bash 兼容层 |
| 启动白闪 | 模板 LaunchTheme 是 Light + 白底 | `values/colors.xml` 定义 `qt_brand_bg`，styles 与 launch_background 全改品牌深底 |
| 构建报 `Resource and asset merger: The file name must end with .xml or .png` | 在 `android/app/src/main/res/` 内就地生成的 `.bak_时间戳` 备份被 AGP 当资源扫描 | **res 目录内禁止放备份**，统一迁到工作区外（如 `$HOME/backup_ws/res_bak_<日期>/`）后再构建 |
| 备份时 5 个 mipmap 同名 `ic_launcher.png.bak_*` 平铺到一个目录只剩 1 份（同名被覆盖） | 多目录同名文件摊平 mv | 备份务必**按原目录层级分目录存**（`res_bak_<日期>/mipmap-xxxhdpi/ic_launcher.png.orig_*`），否则丢了回滚兜底（本轮靠 `backup_20261216_0929_pre_qtlink/ws-src.tar.gz` 补回） |
| 改了 Dart 代码 rebuild 后 APK 时间戳/md5 不变，疑似改动未进包 | Gradle 判 Flutter AOT 任务 UP-TO-DATE | 删除 `build/app/intermediates/flutter` + `build/app/outputs/flutter-apk` + `.dart_tool/flutter_build` 后重编；本轮清除后重编 md5 完全一致（4a92f1cc…），确认 AOT 输出可复现 |

### 11.7 待办与已知限制

- 真机未验证：Shizuku 未运行导致 `pm install` / `adb` 均不可用，本轮改用双真实 HTTP 服务的 e2e 集成测试替代；UDP 互发现、WiFi Direct 在 vivo/小米等 ROM 上的实际表现需真机点按确认。
- WiFi Direct 在部分 ROM 上需要用户在系统弹窗二次授权；组名/密码由系统生成，App 内未硬编码。
- 大文件（>2GB）未做分片续传，当前为单流直传，中断后需重传。
- 后台保活（v1.1.0 起）：`MeshForegroundService` 前台服务 START_STICKY + `stopWithTask=false` + `onTaskRemoved` 不自杀，从最近任务划掉 App 后组网继续；是否常驻由设置页「后台运行」开关控制，默认开启前台服务、默认关闭开机自启。唤醒锁默认不持有（中继靠 TCP 心跳、发现靠 UDP 广播），仅用户显式开启保活时持有 PARTIAL_WAKE_LOCK，上限 12 小时。
- 隐藏多任务栏任务卡片、无线跳频属系统/驱动层能力，App 无法实现，v1.1.0 以「链路自适应（LAN→P2P→中继自动切换）」代替跳频诉求。

### 11.4b 发现层与蓝牙通道（v1.2.0 新增，改动前必看）

**发现层三层兜底**（`discovery.dart`）：
1. `beaconNow({burst=3})`：一轮广播发 3 轮、轮间 120ms，目标同时含 `255.255.255.255` 与各网卡按掩码算出的子网定向广播。
2. `scanSubnet(deep:true)`：阶段一逐网段全量单播 UDP 探测（每批 64 IP、批间 25ms），随后 400ms 收包窗口；阶段二 `deep=true` 时逐批（每批 24）HTTP `/api/info` 兜底（600ms 超时）。
3. `_handleDatagram` 识别 `probe==true` → 立即 `beaconNow(burst:2)` 回广播，对端不必等 HTTP 超时。

**探活与离线判定**（`mesh_controller.dart`）：`_probeTimer` 每 6 秒对全部已知设备真实探活（2 秒超时）。成功刷 `online/rttMs/lastRttMs/failCount=0`；失败 `failCount+1`，**连续 2 次才判离线**。`ip.isEmpty` 的纯蓝牙占位设备跳过 HTTP 探活。

**虚拟 IP**：`10.66.0.0/24`，本机 `10.66.0.1`，对端 FNV-1a 32 位哈希（`0x811C9DC5`/`0x01000193`）映射 `2+(h%253)`。**仅作标识与展示，未建 tun 网卡，数据仍走真实 IP。**

**蓝牙**（`BleMeshChannel.kt`，Service `6ba1c3f0-9d2a-4b7e-8c51-71a3e5f0b901`）：
- 广播 manufacturer data 截前 24 字节，格式 `qtlink|<id8>|<meshIp>|<port>`；
- GATT 控制特征（`...b902`）承载完整身份 JSON；对端 `requestIdentity()` 连上读一次即断开，单设备 60 秒内只读一次；
- 写入时回写本机身份 → 双向握手；
- `bleDrain` 返回 `{messages, peers}` 双字段并清空缓存；
- 权限：Android 12+ 需 SCAN/CONNECT/ADVERTISE，走 `bleEnsurePermission`（`REQ_BLE_PERMISSIONS=10023`），`onRequestPermissionsResult` 对两套 requestCode 都用 `grantResults.all` 判定。

**省电红线**：全量子网深扫只在用户点「查找附近设备」时执行；自动模式 45 秒一次轻扫（只广播 + 探活）；BLE 全低功耗档；`autoConnect=false` 时本机完全不主动发包。

---

### 11.8 Windows 桌面端（v1.3.0 新增，Go 单文件 exe）

定位：手机 ↔ Windows 电脑同一 WiFi 直接互通，复用**完全相同的 UDP 广播 + HTTP 六接口协议**，
不改动 Android 侧任何契约。选 Go 而非 Flutter Desktop：无需桌面工具链、单 exe 零依赖、体积 5.6MB。

目录 `windows_app/`（与 Flutter 工程同仓库，独立 module，互不干扰）：

| 文件 | 职责 |
|---|---|
| `go.mod` | `module qtlink-win` / `go 1.22`，零外部依赖（全标准库） |
| `store.go` | 身份持久化（`%APPDATA%\qtlink\identity.json`，JSON tag 对齐 Android）、`sanitizeName`、`meshIPFor`、共享目录扫描、`uniquePath` 重名加序号、`localAddrs`/`broadcastOf` |
| `discovery.go` | UDP 47777 广播发现：`Disco`（beacon 2500ms / burst / probe 回发 / 12s 淘汰）、`PeerTable`（RWMutex）、`pickSameSubnet`、`scanSubnet`（UDP 每批 64 + HTTP 每批 24） |
| `http.go` | HTTP 服务（8089 + 1..20 退避），六接口 `/api/ping` `/api/info` `/api/files` `/api/download` `/api/upload` `/api/peers`，`.part` 原子改名，`probeInfo` 多端口探测 |
| `main.go` | 装配 + 交互式 REPL（list/scan/add/push/pull/files/rename/open/ip/rescan/help/quit） |
| `sockopt_windows.go` | Windows 下 bind **之前**设 `SO_BROADCAST`+`SO_REUSEADDR`（常量硬编码 `0xffff/0x0020/0x0004`） |
| `sockopt_other.go` | Linux/macOS 走标准 syscall，便于开发机冒烟 |
| `explorer_windows.go` / `explorer_other.go` | 打开共享目录（explorer / xdg-open） |

**交叉编译（在 ARM64 Ubuntu 上产出 x64 exe）**：

```bash
export PATH=/usr/lib/go-1.22/bin:$PATH GOPATH=/root/go GOCACHE=/root/.cache/go-build
cd windows_app
go vet ./...
GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o qtlink-windows-amd64.exe .
# 开发机冒烟用 Linux 版
go build -o /tmp/qtlink-linux .
```

实测产物 5,836,800 字节（约 5.57MB）。**必须 `CGO_ENABLED=0`**，否则交叉编译链不可用。

**Windows 端专属坑位**：

| 症状 | 根因 | 修复 |
|---|---|---|
| UDP bind 报 `address already in use` | `ListenUDP` 之后再设 `SO_REUSEADDR` 已晚 | 改 `net.ListenConfig{Control:...}` 在 bind 前设 sockopt |
| 以服务/重定向方式启动后程序立刻退出 | REPL 读 stdin 立即 EOF，`return` 连带主流程结束 | 遇 `io.EOF` 不 return，`select {}` 原地等信号 |
| 端口泄漏 / 换网后无法重建 | `newHTTPServer(...).start(...)` 丢引用 | 先赋值变量再 start，close 时能拿到旧实例 |
| HTML 字符串字面量被截断 | 工具管道把双引号实体当真实字符解析 | 改用 `\x26` 十六进制转义表示 and 符号，彻底绕开实体解析 |

**互通验证方法（可复现）**：手机开 App → 电脑跑 exe → `scan` 应列出手机（字段 `platform/model/meshIp/online` 齐全）
→ `push <id> 文件` 手机端共享目录应出现该文件 → `pull <id> 文件名` 内容应字节一致。
2026-12-16 实测：Go 端自动发现真人手机 App（model=V2171A，meshIp=10.66.0.1），双向传输 31 字节 payload 字节完全一致。

### 11.9 v1.4.0 传输可靠性 + Web 控制台（2026-12-16）

**断点续传协议（两端必须逐字节同构，改一处必改另一处）**

| 端 | 文件 | 关键实现 |
|---|---|---|
| Android | `lib/core/http_server.dart` | `_upload` 解析 `offset` + `x-qtlink-total`；`_uploadStatus` 返回已收字节；`_download` 解析 `Range` |
| Windows | `windows_app/http.go` | 同上；下载改用 `http.ServeContent` 内建 Range/206/416 |
| Windows | `windows_app/transfer.go` | `sendFile` 退避重试 + 每轮重查偏移；`fetchFile` Range 续传 |

**三条不可破的规则**：

1. **`.part` 必须用确定性文件名**（`<sanitizeName(原名)>.part`），重名序号推迟到最终 rename 时才计算。
   否则两次请求之间 `(1)`、`(2)` 序号漂移，续传会找不到已收数据，直接从头重传。
2. **未收满必须保留 `.part`**，返回 `{partial:true, size, total}`。首版实现「每段传完就 rename 成最终文件」，
   导致续传根本不可能成立 —— 这是最容易写错的地方。
3. **`offset > partLen` 必须拒绝**（409），否则恶意客户端可用巨大 offset 撑出稀疏文件占满磁盘。

**向后兼容红线**：不带 `x-qtlink-total` 头的请求必须走原「整包直传」路径，行为与 v1.3.0 完全一致。
v1.3.0 已发布且真机在跑，这条不能破。

**Web 控制台**：`windows_app/ui/index.html` 单页（约 372 行 JS）+ `console.go` 的 `//go:embed ui/index.html`。
`go:embed` 的好处是 exe 单文件分发、零外部依赖；代价是改 HTML 必须重新编译。
**JS 语法检查必做**（写死教训）：

```bash
awk '/<script>/{flag=1;next}/<\/script>/{flag=0}flag' ui/index.html > /tmp/c.js && node --check /tmp/c.js
```

JS 里禁止直接写 `"` 转义字面量（工具管道会做实体解析破坏语法），改用 `String.fromCharCode(34)`。

**CORS 三件套缺一不可**（漏了浏览器预检直接拦死跨域上传）：

```go
Access-Control-Allow-Headers: content-type,x-qtlink-rev,x-qtlink-total,range,x-qtlink-pin
Access-Control-Expose-Headers: content-range,content-length,x-qtlink-rev
Access-Control-Allow-Methods: GET,POST,OPTIONS
```

**设备寻址的确定性（严重隐患修复）**

`PeerTable.items` 是 `map[string]*Peer`，Go 的 map 遍历顺序**每次随机**。原 `snapshot()` 直接遍历 map，
于是 `cmdList` 打印的「1 号设备」与 `pickPeer(1)` 取到的设备可能不是同一台 —— **用户会把文件发给错的人**。
修复：`snapshot()` 内用 `sort.SliceStable` 按「在线优先 → 名字 → ID」稳定排序。
另外 `push`/`pull`/`files` 统一改走 `pickByKey(key string)`，支持序号、全名、名字/IP/ID 片段；
片段匹配到多台时列候选让用户选，绝不猜。

**Windows 端 CLI 快速验证脚本**（proot 下 REPL 遇 stdin EOF 会立即退出，必须用 FIFO 撑住）：

```bash
mkfifo /tmp/in; (sleep 120 > /tmp/in &)
QTLINK_HOME=/tmp/qa nohup ./qtlink-linux < /tmp/in > run.log 2>&1 &
printf 'list\npush localhost file.bin\nfiles localhost\nexit\n' > /tmp/in
```

**2026-12-16 实测数据**：续传 1MB + 2MB 合成 3,000,000 字节，源/目标 sha256 完全一致（`a24ee0f8…`），
`.part` 已清理、文件列表干净；Range `bytes=0-5` → 206 + `Content-Range: bytes 0-5/19`；
三平台 `go vet` / `gofmt` 全通过；exe 5,944,320 字节；`flutter test` 23/23 全绿。

**产物落盘规范（用户硬性要求）**：`/storage/emulated/0/Download/qitongshebeihulian`，
v1.4.0 起所有产物（APK / exe / 源码 zip）一律放这里，文件名形如 `qtlink-vN.N.N.apk`、
`qtlink-windows-amd64.exe`、`qtlink-src-vN.N.N.zip`。

---

## 12. 变更记录

- 2026-12-16：创建本指南；完成 Flutter + Android 环境初始化验收（Flutter 3.50.3 stable / Dart 3.14.3 / JDK17 / SDK 36 / arm64 aapt2 / box64 NDK）；升级构建链到 Gradle 9.5.0 + AGP 9.3.1 + Kotlin 2.4.20；建立 Flutter 引擎本地 maven 镜像；修复 aapt2 架构不匹配；接入正式签名（密钥文件在仓库外）；debug APK 构建通过
- 2026-12-16：交付 v1.0.0「綦桐设备端到端组网」（qtlink）。完成 core 8 文件 / ui 6 文件 / 499 行 Kotlin 原生层 / Manifest 重写；包名改为 `com.qitongshebeihulian.abc`；`flutter analyze` 0 error 0 warning；`flutter test` 20 项全绿（11 单测 + 9 双服务 e2e）；release APK 175.7MB（arm64）签名 v2+v3 校验通过，产物落盘至设备下载目录；新增品牌图标生成脚本 `tools/gen_icon.py`；启动页改品牌深底消除白闪；修复三处隐患（UDP 数据报 drain、后台返回前台 socket 探活重建、WiFi Direct peers 时序）
- 2026-12-16：交付 v1.1.0「从局域网到全端互通」。新增 `RelayService`（内置 frpc v0.61.1，走 jniLibs 保可执行权限，配置模板经 `frpc verify` 校验通过）、`PortForwardManager`（本机端口→任意 host:port 双向对拷，三重端口冲突校验）、`LinkArbiter`（每 8 秒按 LAN→P2P→中继仲裁，仅变化时记日志防抖）、`StatusBus` + 首页底部状态框（链路/中继/转发/错误数 + 实时日志流，可展开滚动、可清空）、`MeshForegroundService`（START_STICKY + stopWithTask=false + onTaskRemoved 不自杀，connectedDevice 类型，IMPORTANCE_LOW 通知）、`BootReceiver`（开机自启，受 `qtlink_prefs`→`auto_start_on_boot` 控制）、保活/自启/电池白名单 9 个原生方法；设置页新增「跨网络互通 / 内网端口映射 / 后台运行」三区。`flutter analyze` 0 error 0 warning（22 项 info 为既有风格项），`flutter test` 20/20 全绿；release APK 189.7MB（versionCode 2 / versionName 1.1.0，签名与 v1.0.0 一致可覆盖升级）；端到端冒烟：本机 frps + HTTP 服务 + 内置 frpc 打通公网端口回环返回 200。修复两处隐患：转发规则可占用组网自身端口与跨规则重名、中继 localPort 在 `_http.port==0` 时兜底错误。
- 2026-12-16：交付 v1.2.0「发现可靠性 + 状态实时同步 + 蓝牙组网」。根因修复「点查找找不到设备」：原发现层只有被动监听 UDP 广播，vivo/小米热点与企业 AP 的客户端隔离/多播过滤会直接吞包。改为三层兜底——广播 burst 3 轮 × 120ms（含子网定向广播）+ 逐 IP 单播探测（每批 64）+ HTTP `/api/info` 兜底扫描（每批 24、600ms 超时），对端收到 `probe` 立即回广播。根因修复「连上了但在线列表不刷新」：原 `_sweepPeers` 对 `isManual` 直接 continue 导致 `online` 永不翻转，改为 6 秒真实探活循环 + 连续 2 次失败才判离线。新增组网虚拟 IP（10.66.0.0/24，本机 .1，其余 FNV-1a 映射 2~254，持久化）、机型自动识别（`Build.MODEL` 原生通道，如 V2171A）、自动连接开关（45 秒轻扫/关闭后完全不主动发包）。新建 `BleMeshChannel.kt`（328 行）：BLE 广播身份摘要 + GATT 控制特征承载完整身份 JSON + `requestIdentity()` 客户端回读（60 秒节流）+ 双向握手回写 + 低功耗三档 + 不支持广播机型降级只扫描 + `bleEnsurePermission`（Android 12+ 三项权限，`REQ_BLE_PERMISSIONS=10023`）。UI：发现卡片加本机组网地址/机型、全宽查找按钮（查找中进度圈）、自动发现与蓝牙两个开关；设备卡片叠实时在线绿点、在线/离线色块、组网 IP + 实际 IP 双行、链路/机型/蓝牙信号/时延/文件数。`flutter analyze` 0 error（22 项既有 info），`flutter test` 20/20 全绿。修复自纠 4 处：`Peer.key` 为蓝牙占位设备补唯一性（原会撞 `manual||8089` 导致多设备互相覆盖，并保持既有契约不破坏单测）、纯蓝牙占位设备跳过 HTTP 探活、`_sweepPeers` 对蓝牙设备恢复超时判定、`mesh_controller` 补 `dart:convert` 导入。
- 2026-12-16：交付 v1.3.0「系统集成 + Windows 客户端」。①「断开 WiFi 组网瘫痪」三层根治：NetworkWatcher.kt 监听 ConnectivityManager 网络回调（wifi/cell/eth/other/none 四类）、`NativeBridge` 新增 14 方法（`networkWatchStart/Stop/Snapshot/Poll` 等）、`MeshController._onNetworkChanged` 四步（刷 IP → 清僵尸 peer → 带 300/600/900ms 退避重建 UDP/HTTP socket → burst 5 重播 + 立即探活），原 15 秒轮询改 4 秒巡检 + 事件即时触发。②首启权限引导：`permission_guide.dart`（350 行）逐项实审 6 项权限，260ms 后一键批量授权、被拒项给跳设置；`onboarding.dart` 用 `.onboarded` 文件标记首启；`BootstrapGate` 三态门（null 转圈 / false 引导页 / true 主界面），非首启静默审计缺项只 warn；`HomeShell` 首帧先把首启标记落盘、通知权限通过才 `startForegroundService()`。③常驻通知：前台服务新渠道 `qtlink_mesh_min`（IMPORTANCE_MIN + setSilent + VISIBILITY_SECRET）+ 静态 `buildNotification/updateText`，`_syncNotification()` 动态文案（在线台数+端口 / 待机 / 未运行），3 秒节流 + 内容去重。④控制中心磁贴：新建 `MeshTileService.kt`（102 行，`requestListeningState(ctx, cn)` 带类名）+ 设置页四步引导。⑤隐藏多任务：`applyHideFromRecents` 反射改 `mExcludeFromRecents` + `am.appTasks` 遍历 setTaskDescription（放弃静态 manifest 属性，保证可开关可回滚），设置页带开关 + 失败回滚。⑥外部共享目录：SAF tree URI 授权 + 解码成可读标签（`primary:DCIM`）+ 追加/清空。⑦IP 长按复制（本机组网地址、对端 ip:port 两处）。⑧Windows 客户端（`windows_app/` 10 文件约 1700 行，Go 1.22 零依赖）：同协议 UDP 47777 + HTTP 六接口 + FNV-1a 同款 meshIp 算法 + 逐字符同款 sanitizeName；`GOOS=windows GOARCH=amd64 CGO_ENABLED=0` 交叉编译产出 5,836,800 字节 exe；**实测与真实手机 App v1.2.0 自动发现（model=V2171A）+ 双向传输 31 字节字节一致**。`flutter analyze` 29 项全 info / 0 error。
- 2026-12-16：v1.3.0 新增文件：`lib/ui/permission_guide.dart`、`lib/ui/system_sections.dart`、`lib/core/onboarding.dart`、`android/.../MeshTileService.kt`、`android/.../NetworkWatcher.kt`、`windows_app/*`。`MeshForegroundService.kt` 重写为单 companion object（曾误加第二个 companion object 必编译失败）。`minSdk` 保持 24（TileService 兼容）。
- 2026-12-16：交付 v1.4.0「传得稳、看得见」。①断点续传双端同构：Android `http_server.dart` 新增 `_uploadStatus` + `_upload` 支持 `offset`/`x-qtlink-total` + `_download` 支持 `Range`（206/416），Windows `http.go` 同构实现（下载改用标准库 `http.ServeContent`）；`.part` 改确定性命名、重名序号推迟到 rename、未收满保留 `.part`、`offset` 越权返 409；向后兼容（无 `x-qtlink-total` 头走原直传）。②新增 `windows_app/transfer.go`（约 250 行）：`sendFile` 1s/2s/4s 退避重试 + 每轮重查真实偏移、对端 `finalized` 直接跳过；`fetchFile` Range 续传 + 服务端忽略 Range 时回退全量；`decodeJSON` 限 64KB。③新增 Web 控制台：`windows_app/ui/index.html`（17,363 字节 / 272 行 JS）+ `console.go` 的 `//go:embed`，五卡片（本机/设备/传文件/共享目录/日志），拖拽上传接入断点续传 + 串行队列 + 成功失败汇总；新增 `console`/`ui` 命令与 `openURL`（Windows `rundll32 url.dll,FileProtocolHandler`）。④批量与寻址：`cmdPush` 支持多文件 + `expandPaths` 通配符展开去重 + `[i/total]` 进度与汇总；**修复 v1.3.0 遗留严重隐患**——`snapshot()` 遍历 Go map 顺序随机导致 `list` 序号与 `pickPeer` 命中设备错位（会发错文件），改为 `sort.SliceStable` 稳定排序；`push`/`pull`/`files` 统一走 `pickByKey`，支持序号/全名/片段，歧义时列候选；`files` 改表格输出。⑤CORS 补齐 `x-qtlink-total,range,x-qtlink-pin` 与 `Expose-Headers: content-range`，否则浏览器预检拦死跨域续传。⑥`platform`/`model` 不再写死 Windows，按 `runtime.GOOS` 如实回报；新增 `QTLINK_HOME` 便携模式。⑦`flutter analyze` 30 项全 info / 0 error；`flutter test` 23/23 全绿（新增分片续传、偏移越权、Range 206 三条）；`go vet`/`gofmt` 三平台全通过；exe 交叉编译 5,944,320 字节。实测续传 3,000,000 字节 sha256 两端一致、`.part` 正常清理、Range `bytes=0-5` 返回 206。

## 13. 构建踩坑补充（2026-12-16 v1.1.0 实测）

### AOT snapshotter 在 box64 下堆损坏
- 现象：`corrupted size vs. prev_size while consolidating` 或 `double free or corruption (fasttop)` → `Dart snapshot generator failed with exit code -6` → `Target android_aot_release_android-arm64 failed`。
- 诱因：box64 v0.2.6 的 dynarec 基本块优化在 glibc 堆管理上不稳，内存越紧越容易触发。
- 处置（已固化到引擎 shim，无需每次手动）：
  `/root/flutter/bin/cache/artifacts/engine/android-arm64-release/linux-arm64/gen_snapshot` 已改成下列内容（原文件备份为 `gen_snapshot.bak_时间戳`）：
  ```
  export BOX64_MALLOC_HACK=2
  export BOX64_DYNAREC_BIGBLOCK=0
  export BOX64_DYNAREC_STRONGMEM=2
  exec /usr/bin/box64 <...>/linux-x64/gen_snapshot "$@"
  ```
- 另需保证构建前可用内存 ≥ 2.5GB：先 `pkill -f GradleDaemon; pkill -f dartvm`，再删 `build/app/intermediates/flutter` 与 `.dart_tool/flutter_build` 后重试。

### libflutter.so 体积的正确认知（重要）
- 正常 release 引擎 `libflutter.so` 约 **11.3MB**（已 strip，`readelf -S` 无 `.symtab`）。
- 若出现 **169.8MB** 级别的 `libflutter.so`，说明 NDK strip 环节被 objcopy 兼容层跳过，包体虚胖且引擎未优化；此类包**不要对外发布**。
- 因此 APK 正常体积应在 **31~35MB**（含内置 frpc 13.7MB）。v1.0.0 的 175.7MB 与 v1.1.0 首轮的 189.7MB 均属未 strip 的虚胖包，2026-12-16 已纠正。
- 校验命令：`unzip -l app-release.apk | grep libflutter` 与 `unzip -o app-release.apk 'lib/arm64-v8a/libflutter.so' -d /tmp && readelf -S /tmp/lib/arm64-v8a/libflutter.so | grep symtab`。

### frpc 与 strip 的冲突
- `jniLibs/arm64-v8a/libfrpc.so` 是 statically linked 可执行文件（chmod 755），APK 内会保留其可执行属性；不要对其执行 strip，否则可能破坏 Go 运行时元数据。

---

## 12. 【必读】启动崩溃根因：AOT 快照平台不匹配（2026-12-17 v1.9.0 实测定位）

### 12.1 症状与真凶
v1.6.0～v1.8.1 全部安装后卡在启动图标，进程活着但界面永不出。真机 logcat 实锤：
```
E/flutter: CreateRootIsolate failed: Snapshot not compatible with the current VM configuration:
  snapshot requires '... arm64 linux no-compressed-pointers'
  but the VM has    '... arm64 android compressed-pointers'
```
**AOT 快照编成了 linux 目标，Android 引擎要 android + compressed-pointers。引擎拒绝创建 root isolate。**

### 12.2 唯一可靠判据（不要再用文件大小判断！）
```bash
unzip -o -q app-release.apk lib/arm64-v8a/libapp.so -d /tmp/chk
strings -a /tmp/chk/lib/arm64-v8a/libapp.so | grep -oE 'product[^"]{0,160}' | head -1
```
必须输出含 **`arm64 android compressed-pointers`**。若输出 `arm64 linux no-compressed-pointers`，该包必然卡图标。

| 版本 | 快照配置 | 结果 |
|---|---|---|
| v1.5.0 | arm64 android compressed-pointers | ✅ |
| v1.6.0/v1.7.0/v1.8.1 | arm64 linux no-compressed-pointers | ❌ |
| v1.9.0 起 | arm64 android compressed-pointers | ✅ |

### 12.3 为什么之前两次误判都错了
- 误判一：以为 shim 少了 `-release` 后缀 → 改完仍崩。
- 误判二：以为 libapp.so 字节数与上一版接近就安全（v1.6.0 与 v1.7.0 同为 6,226,904 字节，两版都跑不起来）。
- **正解**：gen_snapshot 的 shim 必须用 box64 跑 x86_64 版：
  `/root/flutter/bin/cache/artifacts/engine/android-arm64-release/linux-x64/gen_snapshot`，
  不能用原生 aarch64（`engine/linux-arm64-release/gen_snapshot` 产出 linux 目标）。
  android-arm-release / android-arm64-release / android-x64-release 三目录的 `linux-arm64/gen_snapshot` 都要对齐（备份 bak_v150 / bak_v160）。

### 12.4 每版发版前强制三查
1. `strings libapp.so \| grep product` → 必须 `android compressed-pointers`
2. `aapt2 dump badging app-release.apk \| head -1` → versionName/versionCode 对
3. `apksigner verify --print-certs` → 签名 SHA-1 与历史一致（98a40dd4…）

---

## 13. 【必读】黑屏掉线根因：唤醒锁默认关闭（2026-12-17 v1.10.0 定位）

### 13.1 症状
屏幕关闭（黑屏）后几分钟内，对端在在线列表里变灰/掉线；亮屏又恢复。

### 13.2 根因
`MeshForegroundService.wakeLockEnabled` 默认 **false**，且前台服务本身刻意不持锁（`acquireWakeLock` 只在用户显式开启「极致保活」时调用）。
后果：屏幕一关，CPU 进深度休眠（Doze），**Dart 侧所有 Timer 停摆** —— 心跳不再发、UDP 发现停止、探活循环冻结。
对端 12 秒收不到心跳就判本机离线，于是出现「黑屏=掉线」。

### 13.3 正确修法（v1.10.0 起）
- 不搞「无脑常持 wakelock」（会显著耗电）。
- **共享网络活跃时自动持 PARTIAL_WAKE_LOCK**；无共享时释放。
- 前台服务 `onStartCommand` 里对 wakeLock 做**到期续期**（当前上限 12h，必须在 `onDestroy`/`ACTION_STOP` 保证释放，否则泄漏）。
- 判据：`wakeLockEnabled || netSharingActive`。

### 13.4 自启「写了却没生效」的真相
- `BootReceiver` 只读 `auto_start_on_boot`，默认 **false**；用户没在设置里开启，开机就不会拉服务。
- 只拉 `MeshForegroundService`（Kotlin 空壳），**不会重建 FlutterEngine**，所以 Dart 侧的 HTTP/UDP 全都不会启动。
- 结论：开机自启必须把真实服务跑起来，不能只起一个空壳前台服务。

---

## 14. 【必读】权限已授予仍跳引导页（2026-12-17 v1.10.0 修复）

### 14.1 症状
第二次以后启动，所有权限都已授予，仍会先弹权限引导页，要用户再点一次「继续」。

### 14.2 根因
`BootstrapGate` 只看 `Onboarding.isDone()`。若 `HomeShell` 首帧里的 `Onboarding.markDone()` 因进程被提前杀掉没写成功，就永远判为首启。
而且非首启分支只 warn 不检查「权限是否真的齐全」。

### 14.3 正确逻辑
```
启动 → 读 Onboarding 标记 → 同时跑 permissionAudit
  → 权限全部授予（notification+nearby [+bluetooth若开启] + battery）→ 直接 HomeShell，并补写 markDone
  → 有缺项或未 onboarded → PermissionGuidePage
```
关键：**权限齐全这一条件本身就足以判定直接进主界面**，不再依赖 onbording 标记是否写入成功。

---

## 15. P2P 共享网络架构（v1.10.0 起）

### 15.1 目标语义（用户原话）
「我是主设备，点击另一个设备共享网络 → 自动开热点/蓝牙 → 对端自动连上 → 走我的网络」。
不是系统手机热点，是 App 自己拉起的 P2P 组（类同互传 App 的独立热点）。

### 15.2 实现分层
| 层 | 职责 |
|---|---|
| WifiP2pManager createGroup | 主设备建组（系统分配 SSID/密码，App 内不硬编码） |
| WifiP2pManager connect / joinGroup | 对端加入同一组 |
| 组网 IP 互通 | P2P 组通常为 192.168.49.x，先用 UDP 47777 发现互认 |
| 代理引擎 | 主设备 `_syncShareProxy()` 起 SOCKS5+HTTP（HTTP 端口+1） |
| 对端 | 拿到主设备 P2P IP + 代理端口后，把代理指向它 |

### 15.3 约束
- 部分 ROM（vivo/小米）createGroup 需要用户在系统弹窗二次确认，不能假设静默成功。
- 没有 WiFi Direct 的机型降级为「同 WiFi + 手动授权」，不得崩溃。
- P2P 组建立后，主设备必须自动持 wakelock（见第 13 章）。

## 16. 【必读】headless 后台组网引擎（2026-12-20 v1.11.0 引入）
### 16.1 为什么
v1.10.0 的两个遗留故障同根同源：
1. **后台/黑屏不在线**：`needWakeLock` 不含 `running`，前台服务在跑却不持唤醒锁；且退出 Activity 后无人接管组网。
2. **自启后找不到设备**：`BootReceiver` 只拉 `MeshForegroundService`（纯 Kotlin 空壳），不重建 FlutterEngine，Dart 侧 HTTP/UDP/代理全不启动。
### 16.2 架构
```
UI 引擎：FlutterActivity 默认引擎 + 通道 .../native（main isolate）
后台引擎：MeshForegroundService 内独立 FlutterEngine + 通道 .../native/bg（meshBackgroundMain isolate）
```
- 两引擎互斥：`MeshBackgroundEngine.uiActive`（由 Activity onCreate 置 true、onDestroy 置 false）；后台引擎启动前先查 `uiActive`，创建用后台线程 + 世代号 `gen` 防竞态。
- 后台入口 `meshBackgroundMain`（lib/main.dart，带 `@pragma('vm:entry-point')`，否则 release AOT 摇树掉）：不 `runApp`，只 `MeshController.instance.init()`，首行置 `NativeBridge.bgChannel = true; MethodChannelPathProbe.bgChannel = true`。
- 通道实例缓存为静态 `_uiChannel` / `_bgChannel`（MethodChannel 是 const，UI/后台各一个，不要每次调用 new）。
### 16.3 DartExecutor 销毁（编译期踩坑实锤）
- 当前 Flutter 版本的 `DartExecutor` **没有** `destroyDartIsolate()` 方法，销毁后台引擎必须 `FlutterEngine.destroy()`（javap 反编译 flutter.jar 确认）。
- `DartEntrypoint` 构造是 `(String pathToBundle, String dartEntrypointFunctionName)`，bundle 用 `FlutterInjector.instance().flutterLoader().findAppBundlePath()`。
### 16.4 P2P 公开 SDK 陷阱
- `WifiP2pDevice(address, type)` 是系统内部构造，公开 SDK 不可用；连接只用 `WifiP2pConfig{ deviceAddress = ... }`。
- 所有系统 P2P 回调不在主线程，MethodChannel.Result 回调必须切回主线程（`mainHandler.post { result.success(...) }`）。
### 16.5 filesDir 序列化 bug（潜伏至 v1.10.0 才发现）
- `MethodChannel.result.success(java.io.File)` 报 `Unsupported value: ... of type 'class java.io.File'`，Dart 侧拿到 null → 数据全落 `systemTemp/qtlink`（缓存目录）。
- 必须返回 `absolutePath` 字符串。老数据用 `LocalStore._migrateFromLegacy()` 一次性迁移，不覆盖新目录已有文件。
### 16.6 真机验证判据
- 黑屏/后台在线：`dumpsys power | grep qtlink` 见 `PARTIAL_WAKE_LOCK 'qtlink:mesh' ACQ`。
- 后台引擎拉起：`logcat -d | grep QtBgEngine` 见 `background mesh engine started (entrypoint=meshBackgroundMain)`。
- 双引擎互斥：开 App 时 logcat 见 `skip bg engine: UI engine active`（若出现两条 started 日志即互斥失效）。

### 16.7 锁屏 5 分钟长测判据（v1.11.0 已实测通过）
1. 熄屏（keyevent 26）5 分钟后：`/api/ping` 与 `/api/info` 仍 200，uptime 持续递增（实测 325→643 秒）。
2. 本机 UDP 47777 心跳仍按 2.5s/次发出（外部抓包 25s 收 66 包）。Doze 下唤醒锁会显示 `DISABLED mIsFrozen` 属正常表象：App 在 deviceidle 白名单内（`dumpsys deviceidle whitelist` 可见 `user,com.qitongshebeihulian.abc`），网络包到达即解冻执行，定时器不停摆，心跳不断——这才是「黑屏不掉线」的真实判据（锁本身被冻结不影响发包）。
3. 亮屏后唤醒锁恢复 ACQ。实测设备已在白名单；若新设备不在，引导用户「忽略电池优化」+「自启动」开关。

## 变更记录追加
- 2026-12-20：v1.11.0 交付。headless 后台组网引擎 + 唤醒锁语义升级 + filesDir 序列化修复 + 数据迁移。备份 `/root/backup_ws/src_20261220_060316`（改动前）、`/root/backup_ws/src_20261220_v1110_final_pre`（定稿前）与 `src_20261220_v1110_soak`（长测前）。commit 425690a / tag v1.11.0 / Release id 489786532。

## 17. 端口清单互通（2026-12-20 v1.12.0 引入 / v1.13.0 重写数据源）
### 17.1 端口来源与权限（v1.13.0 更正——v1.12.0 的假设是错的）
- **Android 10+ SELinux 对 `untrusted_app` 域一律拒绝读 `/proc/net/{tcp,tcp6,udp,udp6}`**，
  真机（vivo V2171A / Android 15 / Enforcing）实测：
  `avc: denied { read } for name="tcp" dev="proc" scontext=u:r:untrusted_app:s0 tcontext=u:object_r:proc_net_tcp_udp:s0 permissive=0`。
  换 `/proc/<pid>/net/tcp` 同上下文同样被拒。**v1.12.0 写的「SELinux 允许普通 App 读、无需 root/Shizuku」是错的，勿再回退。**
- 数据源三级（`LocalPorts.read(ctx)` → `Snapshot(ports, source)`）：
  1. 直读四张表非空 → `source="direct"`（Android 9 及以下仍允许，零开销）；
  2. 否则经 Shizuku 以 shell(uid 2000) 身份 `cat` 四张表（一条 `sh -c`、`@@@` 分段，只一次 binder 往返）→ `source="shizuku"`；
  3. 都不通 → `source="none"`，由 Dart 侧降级列本 App 自己的服务端口（source 记 `own`/`none`）。
- 采集必须在后台线程：`MeshBackgroundEngine` 用单线程守护池 `ioExec`；`MainActivity` 的 `localPortsSnapshot/localPorts/shizukuStatus` 同样挪 io 线程
  （`runShell` 超时 8000ms，绝不能在主线程跑）。
- 归属：`uid == Process.myUid()` → own；`uid < 10000` → system；
  其余**先** `PackageManager.getPackagesForUid(uid)`，**查不到再**走 shell 的 `cmd package list packages -U`（5 分钟缓存）
  —— Android 11+ 有包可见性过滤，单靠 PackageManager 只查得到自己。
- 地址归一：`0.0.0.0`/`::`/全零 IPv6 → `*`；`127.0.0.1`/`::1` 保留原值，由 `LocalPortInfo.exposed` 判定是否对外。
- IPv6 解码：`/proc/net/tcp6` 是「4 个 32 位字、每字小端」——按 4 字节分组、组内反转；IPv4-mapped 还成 `a.b.c.d`；其余交 `InetAddress`。
- Windows 端：`netstat -ano`（TCP 仅 LISTEN，UDP 行无状态列，PID 列索引 3）；Linux 容器优先 `/proc/net`；来源统一 `desktop` / `none`。
### 17.2 接口契约（两端同构）
- `GET /api/ports` → `{ok:true, count:N, source, full, ports:[{port,protocol,localAddr,uid,own,system,owner,endpoint}]}`
- `GET /api/info` 同步带 `ports` + `portsSource` + `portsFull`（未注入 portsOf 时 ports 为空数组，契约不缩水）。
- `source`：`direct|shizuku|desktop` 算全量（`full:true`）；`own|none|unknown` 不算。对端据此决定是否相信「完整」。
- UDP 发现报文带 `portCount`（只个数，不刷全量清单——避免大包被路由器分片丢包）。
### 17.3 缓存与节流
- 本机端口：init 首刷（先 `refreshShizukuStatus()` 再 `refreshLocalPorts()`）+ 30s 定时（`_portsTimer`）；`/api/ports` 的 `portsOf` 回调直读 `_localPorts` 缓存，不在请求线程现扫。
- 对端端口：`MeshController.remotePortsSnapshot(peer)` 10s 内复用缓存（缓存同时记 source）；30s 后台批量刷在线对端。
- 授权成功后等 800ms 再刷状态与端口（授权框是异步确认的）。
### 17.4 Shizuku 接入要点（v1.13.0，勿回退成反射）
- 依赖：`dev.rikka.shizuku:api:13.1.5` + `dev.rikka.shizuku:provider:13.1.5`（在 `android/app/build.gradle.kts` 的 `dependencies {}`）。
- Manifest：`<provider android:name="rikka.shizuku.ShizukuProvider" android:authorities="${applicationId}.shizuku"
  android:permission="android.permission.INTERACT_ACROSS_USERS_FULL" android:enabled="true" android:exported="true" />`
  （provider aar 的 manifest 自动带入 `moe.shizuku.manager.permission.API_V23` 与 `moe.shizuku.client.V3_SUPPORT` meta-data）。
- 调用链：`Shizuku.pingBinder()` → `Shizuku.getVersion()` → `Shizuku.checkSelfPermission()`（0 已授权 / -1 未授权）
  → 未授权 `Shizuku.requestPermission(10031)`（需有界面）→ 已授权 `IShizukuService.Stub.asInterface(Shizuku.getBinder()).newProcess(arrayOf("sh","-c",script), null, null)`，
  读 `ParcelFileDescriptor.AutoCloseInputStream(p.inputStream)`，`p.waitFor()`。
- `IShizukuService` / `IRemoteProcess` 在 `moe.shizuku.server` 包（aidl aar 里），**不需要反射**。
- 权限状态常量：`PERM_GRANTED=0 / PERM_DENIED=1 / PERM_NO_BINDER=2`；`status()` 输出 `{installed,binderAlive,permission,ready,version}`。
- 后台引擎没有界面：`MeshBackgroundEngine.requestShizukuPermission` 恒返回 false，授权只能在 UI 引擎点。
### 17.5 验证判据
- 真机未授权：`/api/ports` → `{"source":"own","full":false,"count":2,...}`（本 App 的 8089 + 发现 47777）。
- 真机授权后：`{"source":"shizuku","full":true,"count":30,...}`，含 `com.qtwl.gateway`(8889)、`com.ai.assistance.operit`(8094) 等真实归属。
- logcat 诊断关键字：`QtPorts`（`read: direct=0 shizuku=N → source=shizuku` / `→ source=none status={...}`）、`QtShizuku`（`status installed=… alive=… perm=… ver=…`）。
- 对端：点在线设备整行进 `PeerDetailPage`，标题「对方端口清单（N 个）」+ 来源一行，复制/打开可用。
- 测试：`flutter test` 53/53（含 `/api/ports` 八字段与来源、`/api/info` portsSource、`LocalPortsSnapshot` 语义 / `LocalPortInfo` 回环判定）。
### 17.6 编译踩坑（必读，防止再犯）
- **Kotlin 块注释可嵌套**：KDoc 里写 `/proc/net/*` 会新开一层嵌套注释 → `Syntax error: Unclosed comment`，
  并连带整个 `object LocalPorts` 解析失败（报一串 `Unresolved reference 'LocalPorts'`）。注释里禁止出现斜杠＋星号组合。
- **`String` 没有 `forEachLine`**（只有 `File`/`BufferedReader` 版），用 `lineSequence().forEach {}`。
## v1.14.0 追加：通知栏退出 + 应用身份识别（2026-12-22）
### 18.1 通知栏退出按钮（含防「误停」设计）
- `MeshForegroundService.buildNotification()` 里 `addAction`，`PendingIntent.getService(ctx, 1, Intent(action=ACTION_STOP).putExtra(EXTRA_FROM_NOTIFICATION, true), FLAG_UPDATE_CURRENT or FLAG_IMMUTABLE)`；图标用 `android.R.drawable.ic_menu_close_clear_cancel`，整段 try/catch。
- **铁律：`ACTION_STOP` 只能由带 extra 的来源置 `stopRequested`**。`stopForegroundService()`/磁贴/设置页共用同一 action，不区分来源必现「用户刚开组网被上次退出残留标志秒停」。
- `consumeStopRequest()` 读即清：Dart 每 4 秒（挂在 `_sweepPeers`）巡检一次，天然幂等。
- 通道方法 `"consumeStopRequest"` 必须在 `MainActivity` 与 `MeshBackgroundEngine` **双份注册**（UI 引擎与后台引擎互斥存活，缺一边就会出现「某些启动路径下退出按钮无效」）。
- 退出收尾清单（`stopMesh(byUser:true)`）：7 个定时器 + `networkWatchStop` + `bleStop`（若 `_bleUp`）+ `arbiter.stop` + `_forwarder.stopAll` + `_relay.stop` + `_discovery.stop` + `_http.stop` + peers 标离线 + `_notify`。少停任一项都会留后台线程/端口占用，下次开启抢不到端口。
- 恢复走 `startMesh()`：`_userStopped=false; _inited=false; await init()`，靠 `init()` 全量重建，不逐项重启。
### 18.2 应用图标与名称
- 数据面 `AppInfo.kt`：`label(pkg)`（`PackageManager` + 64 条 FIFO 缓存）、`iconPng(pkg)`（`Drawable` → 位图 → PNG，超 256KB 放弃）、`isSafePkg(pkg)`（逐段校验）。
- `isSafePkg` 与 Dart 侧 `_pkgRe` 必须同规则：字母开头、单点分段、段内字母数字下划线、≤128。**只校验允许字符集合而不做分段校验会放过 `com..app`**（v1.14.0 测试当场抓出）。
- 图标走独立接口不内联：`GET /api/icon?pkg=`，对端 Dart 侧 `remoteIconByPkg(host, peerHttpPort, pkg)` 按需拉 + 内存记忆化（含失败结果）。
  **第二个参数必须是对端 HTTP 端口（`peerHttpPort`），不是端口条目的监听端口**，否则一律 404。
- `appLabel` 五级回落：本应用 → `appName` → `owner` → 系统服务 → 其他应用；`kindLabel`（归类）保持独立语义，不可混用。
### 18.3 验证判据
- `flutter test` 58/58；新增 5 条覆盖 `appName`、`/api/icon` 404 与非法包名不触达回调、PNG + 长缓存头、`appLabel` 回落链。
- 真机：通知栏「退出组网」→ 停得干净（无残留通知/端口）；首页「开启」→ 全量恢复；对端详情页每行显示图标 + 应用名 + `ip:端口` + 包名。
### 18.4 v1.14.0 编译踩坑（必读）
- **proot 环境 AOT 快照器 OOM**：`Dart snapshot generator failed with exit code -6` / `double free or corruption (!prev)`，连崩三次。根因是 11G 内存机器 Swap 已吃 5.7G、可用仅 2.9G，`gen_snapshot` 抢不到内存。
  解法：`kill -9` 残留 GradleDaemon → 把 `android/gradle.properties` 的 `org.gradle.jvmargs` 降到 `-Xmx1024m -XX:MaxMetaspaceSize=384m -XX:ReservedCodeCacheSize=128m`、`org.gradle.parallel=false`，给快照器让出内存后一次成功。**打不出包先看 `free -m`，别怀疑代码。**
- **`/data/local/tmp` 从 proot 不可写**（Permission denied），`super_admin:shell` 也读不到工作区路径。装 APK 走：proot `cp` 到 `/storage/emulated/0/Download/...` → shell `cp` 到 `/data/local/tmp/` → `pm install -r`。
- **服务未导出是正确设计**（`Error: Requires permission not exported`），不能用 `am start-foreground-service` 模拟通知点击，必须走 `input tap` 点真实通知栏按钮。
- 通知栏按钮默认折叠，需先点该通知右侧 `android:id/expand_button`（`content-desc="展开"`）才出现 `android:id/action0`。
- **禁止用 sed 脱敏 git remote**：token 在 URL 用户名位置（`https://x-access-token:<TOKEN>@host`），按斜杠切的 `s|(https://[^/]*).*|\1|` 根本匹配不到，会把令牌直接打进日志。要脱敏只截 `@` 往后，或干脆不看 remote。
## 变更记录追加
- 2026-12-20：v1.12.0 交付。端口清单互通（自动获取本机端口 + 对端可看/复制/打开 + 单设备详情页 + Shizuku 引导）。备份 `/root/backup_ws/backup_20261220_1054_v1120_pre/src.tar.gz`。
- 2026-12-20：v1.13.0 交付。端口清单改为「直读 → Shizuku 授权 → 降级」三级 + 来源标注（`source/full`、`portsSource/portsFull`）+ 首页授权引导 + 对端详情页来源展示；修 IPv6 地址解码与包可见性导致的归属空白。备份 `/root/backup_ws/backup_20261220_1420_v1130/src.tar.gz`（定稿前）、`backup_20261220_1830_v1130_final/src.tar.gz`（终结存档）。commit 6d516ce / tag v1.13.0 / Release id 490289140（三资产 apk 31,508,529 + exe 6,026,240 + src 7,696,550）。
- 2026-12-22：v1.14.0 交付。通知栏「退出组网」按钮（`EXTRA_FROM_NOTIFICATION` 区分来源防误停）+ 对端端口清单三行化（App 图标 / 应用名 / ip:端口 / 包名）+ 新增 `GET /api/icon?pkg=` 按需拉图标接口 + `AppInfo.kt` + Go 端 `appName`。前置备份 `backup_20261222_1730_v1140_pre/src.tar.gz`（34,370,134 字节）、终结存档 `backup_20261222_1830_v1140_final/src.tar.gz`（17,217,690 字节）。commit c7f3725（+ 1abd2ce 清理 iOS/macOS 生成文件跟踪）/ tag v1.14.0 / Release id 492787062（三资产 apk 31,574,231 + exe 6,027,264 + src 7,712,166）。真机 versionName=1.14.0 / versionCode=16，通知 `actions=1`，测试 58/58。
