# 更新记录

本文件记录每个对外版本的功能变化。版本号遵循 `主.次.修` 语义化版本。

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