package com.qitongshebeihulian.abc

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.ActivityManager
import android.app.NotificationManager
import android.content.ContentValues
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Uri
import android.net.wifi.WifiManager
import android.net.wifi.p2p.WifiP2pConfig
import android.net.wifi.p2p.WifiP2pDevice
import android.net.wifi.p2p.WifiP2pManager
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {

    companion object {
        private const val CHANNEL = "com.qitongshebeihulian.abc/native"
        private const val REQ_PICK_FILES = 10021
        private const val REQ_PERMISSIONS = 10022
        private const val REQ_BLE_PERMISSIONS = 10023
        private const val REQ_CORE_PERMISSIONS = 10024
        private const val REQ_PICK_DIR = 10025
        private const val PREF_HIDE_RECENTS = "hide_from_recents"
    }

    private val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    private var pendingPickResult: MethodChannel.Result? = null
    private var pendingPermResult: MethodChannel.Result? = null

    private var p2pManager: WifiP2pManager? = null
    private var p2pChannel: WifiP2pManager.Channel? = null
    private var lastPeers: List<WifiP2pDevice> = emptyList()
    private var p2pReceiver: BroadcastReceiver? = null

    /// 蓝牙（BLE）发现与控制通道；延迟初始化，构造时绑定回调。
    private val ble: BleMeshChannel by lazy {
        BleMeshChannel(applicationContext) { peer ->
            // BLE 发现的对端先缓存，Flutter 侧通过 bleDrain / 扫描结果拉取。
            lastBlePeers.add(peer)
            if (lastBlePeers.size > 64) {
                lastBlePeers.subList(0, 32).clear()
            }
        }
    }

    /// BLE 扫描到的最近对端（滚动保留最多 64 条）。
    private val lastBlePeers = java.util.concurrent.CopyOnWriteArrayList<Map<String, Any?>>()

    /// 网络变化监听器：WiFi 断开/重连/切网段时通知 Dart 重建 socket。
    /// 它解决「断开 WiFi 后组网瘫痪、重连也不恢复」的根因（僵尸 socket）。
    private var netWatcher: NetworkWatcher? = null

    /// Dart 侧注册的回调（网络变化事件经此回传）。
    private var networkEventSink: MethodChannel.Result? = null

    /// 最近一次网络事件（Dart 轮询兜底，避免回调丢失）。
    @Volatile
    private var lastNetworkEvent: Map<String, Any?>? = null

    /// SAF 共享目录选择结果回调。
    private var pendingDirResult: MethodChannel.Result? = null

    /// 追加的共享目录（用户通过 SAF 授权的外部文件夹，持久化 URI）。
    private val extraSharedDirs = ArrayList<String>()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        try {
            p2pManager = getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager
            p2pChannel = p2pManager?.initialize(this, mainLooper) { }
            registerP2pReceiver()
        } catch (_: Throwable) {
        }
        // 隐藏多任务：用户开关开启时，从最近任务列表移除本 App。
        try {
            loadExtraDirs()
            if (prefs().getBoolean(PREF_HIDE_RECENTS, false)) {
                applyHideFromRecents(true)
            }
        } catch (_: Throwable) {
        }
        // v1.11.0：UI 引擎接管组网，避免与后台引擎双 isolate 并存。
        MeshBackgroundEngine.uiActive = true
        try { MeshBackgroundEngine.stopActive() } catch (_: Throwable) {}
    }

    /**
     * 应用 / 撤销「从最近任务列表隐藏」。
     *
     * excludeFromRecents 无运行时公开开关，
     * 可靠做法是遍历 ActivityManager.appTasks 调 setExcludeFromRecents(hide)（API 21+）。
     */
    private fun applyHideFromRecents(hide: Boolean) {
        try {
            val am = getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager ?: return
            // TaskDescription 的 excludeFromRecents 没有公开 setter，
            // 只能按字段名反射；失败也不致命（只是列表里还能看到图标）。
            @Suppress("DEPRECATION")
            val td = ActivityManager.TaskDescription("綦桐组网")
            try {
                val f = ActivityManager.TaskDescription::class.java
                    .getDeclaredField("mExcludeFromRecents")
                f.isAccessible = true
                f.setBoolean(td, hide)
            } catch (_: Throwable) {
            }
            for (task in am.appTasks) {
                try {
                    // 公开 API 只有 setExcludeFromRecents（API 21+）；
                    // 反射改 TaskDescription.mExcludeFromRecents 对已存在任务无效，只保留作兼容兜底。
                    task.setExcludeFromRecents(hide)
                } catch (_: Throwable) {
                }
            }
        } catch (_: Throwable) {
        }
    }

    /**
     * 监听 P2P 状态与 peer 变化。
     *
     * discoverPeers 的 onSuccess 只表示"搜索已启动"，此时列表还是空的，
     * 必须靠 WIFI_P2P_PEERS_CHANGED_ACTION 回填 lastPeers，否则永远搜不到设备。
     */
    private fun registerP2pReceiver() {
        val mgr = p2pManager ?: return
        val ch = p2pChannel ?: return
        val filter = IntentFilter().apply {
            addAction(WifiP2pManager.WIFI_P2P_PEERS_CHANGED_ACTION)
            addAction(WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION)
            addAction(WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION)
        }
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                when (intent?.action) {
                    WifiP2pManager.WIFI_P2P_PEERS_CHANGED_ACTION -> {
                        try {
                            mgr.requestPeers(ch) { peers ->
                                lastPeers = peers?.deviceList?.toList() ?: emptyList()
                            }
                        } catch (_: Throwable) {
                        }
                    }
                    WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION -> {
                        try {
                            mgr.requestPeers(ch) { peers ->
                                lastPeers = peers?.deviceList?.toList() ?: emptyList()
                            }
                        } catch (_: Throwable) {
                        }
                    }
                }
            }
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                registerReceiver(receiver, filter)
            }
            p2pReceiver = receiver
        } catch (_: Throwable) {
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "filesDir" -> result.success(filesDir.absolutePath)
                    "nativeLibDir" -> result.success(applicationInfo.nativeLibraryDir)
                    "deviceModel" -> result.success(Build.MODEL ?: "")
                    "localAddresses" -> localAddresses(result)
                    "networkInfo" -> networkInfo(result)
                    "p2pStatus" -> p2pStatus(result)
                    "p2pDiscover" -> p2pDiscover(result)
                    "p2pConnect" -> p2pConnect(call.argument<String>("address") ?: "", result)
                    "p2pDisconnect" -> p2pDisconnect(result)
                    // v1.10.0：P2P 建组（主设备开「独立热点」给对端共享网络）
                    "p2pCreateGroup" -> p2pCreateGroup(result)
                    "p2pRemoveGroup" -> p2pRemoveGroup(result)
                    "p2pGroupInfo" -> p2pGroupInfo(result)
                    "p2pLocalIp" -> result.success(p2pLocalIp())
                    "pickFiles" -> pickFiles(result)
                    "saveToDownloads" -> saveToDownloads(
                        call.argument<String>("path") ?: "",
                        call.argument<String>("name") ?: "file",
                        result,
                    )
                    "openFile" -> openFile(call.argument<String>("path") ?: "", result)
                    "openShareDir" -> openShareDir(
                        call.argument<String>("path") ?: "",
                        result,
                    )
                    "openUrl" -> {
                        val url = call.argument<String>("url") ?: ""
                        result.success(openUrl(url))
                    }
                    "startForegroundService" -> {
                        MeshForegroundService.start(applicationContext)
                        result.success(true)
                    }
                    "stopForegroundService" -> {
                        MeshForegroundService.stop(applicationContext)
                        result.success(true)
                    }
                    // v1.14.0：Dart 侧巡检消费「通知栏退出」请求（读即清，幂等）。
                    "consumeStopRequest" -> result.success(
                        MeshForegroundService.consumeStopRequest()
                    )
                    "foregroundServiceState" -> result.success(
                        mapOf(
                            "running" to MeshForegroundService.running,
                            "wakeLock" to MeshForegroundService.wakeLockEnabled,
                        )
                    )
                    "setKeepAlive" -> {
                        val enable = call.argument<Boolean>("enable") ?: false
                        MeshForegroundService.wakeLockEnabled = enable
                        if (enable) MeshForegroundService.start(applicationContext)
                        else MeshForegroundService.stop(applicationContext)
                        prefs().edit().putBoolean("foreground_service_enabled", enable).apply()
                        result.success(true)
                    }
                    // v1.10.0：共享网络期间强制持锁，治「黑屏掉线」。
                    "setShareLock" -> {
                        val required = call.argument<Boolean>("required") ?: false
                        MeshForegroundService.setShareLockRequired(applicationContext, required)
                        result.success(MeshForegroundService.shareLockRequired)
                    }
                    "setAutoStart" -> {
                        val enable = call.argument<Boolean>("enable") ?: false
                        prefs().edit().putBoolean(BootReceiver.KEY_AUTO_START, enable).apply()
                        result.success(true)
                    }
                    "getKeepAlivePrefs" -> result.success(
                        mapOf(
                            "keepAlive" to prefs().getBoolean("foreground_service_enabled", true),
                            "autoStart" to prefs().getBoolean(BootReceiver.KEY_AUTO_START, false),
                        )
                    )
                    "requestIgnoreBattery" -> result.success(requestIgnoreBattery())
                    "isIgnoringBattery" -> result.success(isIgnoringBattery())
                    "bleState" -> result.success(ble.state())
                    "bleEnsurePermission" -> ensureBlePermission(result)
                    "bleStart" -> {
                        val payload = call.argument<String>("payload") ?: ""
                        val full = call.argument<String>("fullPayload") ?: payload
                        val adv = ble.startAdvertising(payload, full)
                        val scan = ble.startScanning()
                        result.success(mapOf("advertising" to adv, "scanning" to scan))
                    }
                    "bleStop" -> {
                        ble.stopAdvertising()
                        ble.stopScanning()
                        result.success(true)
                    }
                    "bleScan" -> result.success(ble.startScanning())
                    "bleDrain" -> {
                        val msgs = ble.drainInbound()
                        val peers = ArrayList<Map<String, Any?>>(lastBlePeers)
                        lastBlePeers.clear()
                        result.success(mapOf("messages" to msgs, "peers" to peers))
                    }
                    // ---------------------------------------------- 网络变化监听
                    "networkWatchStart" -> result.success(startNetworkWatch())
                    "networkWatchStop" -> {
                        netWatcher?.stop()
                        netWatcher = null
                        result.success(true)
                    }
                    "networkSnapshot" -> result.success(
                        netWatcher?.snapshot() ?: mapOf("connected" to false)
                    )
                    "networkPoll" -> {
                        // 轮询兜底：把最近一次事件交出去后清空，避免重复处理。
                        val ev = lastNetworkEvent
                        lastNetworkEvent = null
                        result.success(ev)
                    }
                    // ---------------------------------------------- 权限一站式引导
                    "permissionAudit" -> result.success(permissionAudit())
                    "requestCorePermissions" -> requestCorePermissions(result)
                    "openAppSettings" -> {
                        result.success(openAppSettingsPage())
                    }
                    "openNotificationSettings" -> {
                        result.success(openNotificationSettingsPage())
                    }
                    // ---------------------------------------------- 隐藏多任务
                    "setHideFromRecents" -> {
                        val hide = call.argument<Boolean>("hide") ?: false
                        prefs().edit().putBoolean(PREF_HIDE_RECENTS, hide).apply()
                        applyHideFromRecents(hide)
                        result.success(true)
                    }
                    "getHideFromRecents" -> result.success(
                        prefs().getBoolean(PREF_HIDE_RECENTS, false)
                    )
                    // ---------------------------------------------- 外部共享目录
                    "pickShareDir" -> pickShareDir(result)
                    "listExtraSharedDirs" -> result.success(ArrayList(extraSharedDirs))
                    "clearExtraSharedDirs" -> {
                        for (u in extraSharedDirs) {
                            try {
                                contentResolver.releasePersistableUriPermission(
                                    Uri.parse(u),
                                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                                )
                            } catch (_: Throwable) {
                            }
                        }
                        extraSharedDirs.clear()
                        persistExtraDirs()
                        result.success(true)
                    }
                    // ---------------------------------------------- 控制中心磁贴
                    "syncTile" -> {
                        try {
                            MeshTileService.requestUpdate(applicationContext)
                        } catch (_: Throwable) {
                        }
                        result.success(true)
                    }
                    "updateNotification" -> {
                        val text = call.argument<String>("text") ?: ""
                        try {
                            MeshForegroundService.updateText(applicationContext, text)
                            result.success(true)
                        } catch (_: Throwable) {
                            result.success(false)
                        }
                    }
                    // ------------------------------ v1.12.0：端口清单互通
                    "localPorts" -> {
                        io.execute {
                            try {
                                val list = LocalPorts.readLocalPorts(applicationContext)
                                main.post { result.success(portsToMaps(list)) }
                            } catch (_: Throwable) {
                                main.post { result.success(emptyList<Map<String, Any?>>()) }
                            }
                        }
                    }
                    // v1.13.0：带数据来源的快照（direct / shizuku / none）
                    "localPortsSnapshot" -> {
                        io.execute {
                            try {
                                val snap = LocalPorts.read(applicationContext)
                                main.post {
                                    result.success(
                                        mapOf(
                                            "source" to snap.source,
                                            "ports" to portsToMaps(snap.ports),
                                        )
                                    )
                                }
                            } catch (_: Throwable) {
                                main.post {
                                    result.success(
                                        mapOf(
                                            "source" to "none",
                                            "ports" to emptyList<Map<String, Any?>>(),
                                        )
                                    )
                                }
                            }
                        }
                    }
                    // v1.14.0：包名 → 应用图标 PNG 字节（供 /api/icon 按需下发）
                    "appIcon" -> {
                        val pkg = call.argument<String>("pkg") ?: ""
                        io.execute {
                            try {
                                if (!AppInfo.isSafePkg(pkg)) {
                                    main.post { result.success(null) }
                                } else {
                                    val bytes = AppInfo.iconPng(applicationContext, pkg)
                                    main.post {
                                        result.success(bytes?.map { it.toInt() and 0xFF })
                                    }
                                }
                            } catch (_: Throwable) {
                                main.post { result.success(null) }
                            }
                        }
                    }
                    "shizukuStatus" -> {
                        io.execute {
                            try {
                                val st = ShizukuBridge.status(applicationContext)
                                main.post { result.success(st.toMap()) }
                            } catch (_: Throwable) {
                                main.post { result.success(null) }
                            }
                        }
                    }
                    "requestShizukuPermission" -> {
                        // 弹框必须在主线程；失败静默返回 false
                        try {
                            result.success(ShizukuBridge.requestPermission())
                        } catch (_: Throwable) {
                            result.success(false)
                        }
                    }
                    "shizukuInstalled" -> result.success(LocalPorts.shizukuInstalled(applicationContext))
                    "openShizuku" -> result.success(LocalPorts.openShizuku(this))
                    else -> result.notImplemented()
                }
            }
    }

    override fun onDestroy() {
        try {
            p2pReceiver?.let { unregisterReceiver(it) }
        } catch (_: Throwable) {
        }
        try {
            ble.dispose()
        } catch (_: Throwable) {
        }
        p2pReceiver = null
        try {
            io.shutdownNow()
        } catch (_: Throwable) {
        }
        // v1.11.0：UI 引擎销毁，把组网交给后台引擎接管，避免「退出 App 即掉线」。
        MeshBackgroundEngine.uiActive = false
        try {
            MeshForegroundService.ensureBackgroundEngine(applicationContext)
        } catch (_: Throwable) {
        }
        super.onDestroy()
    }

    // ------------------------------------------------------------ 本地目录

    /** v1.13.0：LocalPorts.PortInfo → MethodChannel 可传的八字段 Map（两端同构契约）。 */
    private fun portsToMaps(list: List<LocalPorts.PortInfo>): List<Map<String, Any?>> =
        list.map { m ->
            mapOf(
                "port" to m.port,
                "protocol" to m.protocol,
                "localAddr" to m.localAddr,
                "uid" to m.uid,
                "own" to m.own,
                "system" to m.system,
                "owner" to m.owner,
                // v1.14.0：应用显示名（对端展示用，取不到为空串）
                "appName" to m.appName,
                "endpoint" to (m.localAddr + ":" + m.port),
            )
        }

    private fun localAddresses(result: MethodChannel.Result) {
        io.execute {
            val out = ArrayList<Map<String, Any>>()
            try {
                val ifaces = NetworkInterface.getNetworkInterfaces() ?: return@execute
                for (nif in ifaces) {
                    if (!nif.isUp || nif.isLoopback) continue
                    for (addr in nif.interfaceAddresses) {
                        val a = addr.address
                        if (a is Inet4Address && !a.isLoopbackAddress) {
                            out.add(
                                mapOf(
                                    "iface" to nif.name,
                                    "address" to (a.hostAddress ?: ""),
                                    "prefixLength" to addr.networkPrefixLength.toInt(),
                                )
                            )
                        }
                    }
                }
            } catch (_: Throwable) {
            }
            main.post { result.success(out) }
        }
    }

    @SuppressLint("MissingPermission")
    private fun networkInfo(result: MethodChannel.Result) {
        val map = HashMap<String, Any?>()
        try {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            val wifiOn = wm?.isWifiEnabled == true
            map["wifiEnabled"] = wifiOn

            val cm = applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            if (cm != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                val active = cm.activeNetwork
                map["hasNetwork"] = active != null
                val caps = active?.let { cm.getNetworkCapabilities(it) }
                map["transportWifi"] = caps?.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) == true
                map["transportCell"] = caps?.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR) == true
            }
            if (wm != null) {
                map["wifiState"] = wm.wifiState
            }
        } catch (_: Throwable) {
        }
        map["sdkInt"] = Build.VERSION.SDK_INT
        map["model"] = "${Build.MANUFACTURER} ${Build.MODEL}"
        result.success(map)
    }

    // ------------------------------------------------------------ WiFi Direct

    private fun p2pStatus(result: MethodChannel.Result) {
        val map = HashMap<String, Any?>()
        try {
            val pm = packageManager
            val supported = pm.hasSystemFeature(PackageManager.FEATURE_WIFI_DIRECT)
            map["supported"] = supported && p2pManager != null && p2pChannel != null
            map["permissionGranted"] = hasNearbyPermission()
            map["connected"] = lastPeers.any { it.status == WifiP2pDevice.CONNECTED }
            map["peers"] = lastPeers.size
        } catch (_: Throwable) {
            map["supported"] = false
        }
        result.success(map)
    }

    private fun hasNearbyPermission(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return checkSelfPermission(Manifest.permission.NEARBY_WIFI_DEVICES) ==
                PackageManager.PERMISSION_GRANTED
        }
        return checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED
    }

    // ------------------------------------------------ P2P 建组（v1.10.0 新增）
    //
    // 用户诉求：「我是主设备，点另一个设备共享网络 → 自动开热点 → 对端自动连上 →
    // 走我的网络」。这不是系统手机热点，而是 App 自己拉起的 WiFi Direct 组
    // （相当于一个独立的局域网），对端加入后与本机在同一网段，可直接走本机代理。
    //
    // 为什么用 createGroup 而不是 connect：connect 需要先发现目标设备（慢、需用户确认），
    // 而 createGroup 由主设备单方面建组，系统自动分配 SSID/密码并开启一个 SoftAP 式
    // 的 P2P 接口，对端只需 joinGroup/connect 到这个组即可，更适合「一拖多」共享。
    //
    // 注意：系统分配的 SSID/密码无法在 App 内指定（WifiP2pConfig 不开放该能力），
    // 所以不做硬编码；对端靠 Wi-Fi P2P 协议自身的协商加入，不需要用户手输密码。

    private fun p2pCreateGroup(result: MethodChannel.Result) {
        val mgr = p2pManager
        val ch = p2pChannel
        if (mgr == null || ch == null) {
            result.success(mapOf("ok" to false, "reason" to "unsupported"))
            return
        }
        if (!packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_DIRECT)) {
            result.success(mapOf("ok" to false, "reason" to "no_feature"))
            return
        }
        ensureNearbyPermission(result) {
            try {
                // 先移除旧组，避免「已在组中」导致的 BUSY 失败。
                mgr.removeGroup(ch, object : WifiP2pManager.ActionListener {
                    override fun onSuccess() { doCreateGroup(mgr, ch, result) }
                    override fun onFailure(reason: Int) { doCreateGroup(mgr, ch, result) }
                })
            } catch (t: Throwable) {
                main.post {
                    result.success(mapOf("ok" to false, "reason" to "exception:${t.message}"))
                }
            }
        }
    }

    private fun doCreateGroup(
        mgr: WifiP2pManager,
        ch: WifiP2pManager.Channel,
        result: MethodChannel.Result,
    ) {
        try {
            mgr.createGroup(ch, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    // 建组成功后回读组信息：SSID/密码/本机 P2P 地址都给前端，
                    // 方便 UI 明确告诉用户「网络已开，等对端接入」。
                    main.postDelayed({
                        try {
                            mgr.requestGroupInfo(ch) { group ->
                                val info = HashMap<String, Any?>()
                                info["ok"] = group != null
                                info["networkName"] = group?.networkName ?: ""
                                info["passphrase"] = group?.passphrase ?: ""
                                info["isGroupOwner"] = group?.isGroupOwner ?: false
                                info["ownerAddress"] = group?.owner?.deviceAddress ?: ""
                                info["clientCount"] = group?.clientList?.size ?: 0
                                result.success(info)
                            }
                        } catch (_: Throwable) {
                            result.success(mapOf("ok" to true))
                        }
                    }, 1200)
                }

                override fun onFailure(reason: Int) {
                    main.post {
                        result.success(
                            mapOf("ok" to false, "reason" to reasonText(reason))
                        )
                    }
                }
            })
        } catch (t: Throwable) {
            main.post {
                result.success(mapOf("ok" to false, "reason" to "exception:${t.message}"))
            }
        }
    }

    private fun p2pRemoveGroup(result: MethodChannel.Result) {
        val mgr = p2pManager
        val ch = p2pChannel
        if (mgr == null || ch == null) {
            result.success(false)
            return
        }
        try {
            mgr.removeGroup(ch, object : WifiP2pManager.ActionListener {
                override fun onSuccess() { main.post { result.success(true) } }
                override fun onFailure(reason: Int) { main.post { result.success(false) } }
            })
        } catch (_: Throwable) {
            main.post { result.success(false) }
        }
    }

    private fun p2pGroupInfo(result: MethodChannel.Result) {
        val mgr = p2pManager
        val ch = p2pChannel
        if (mgr == null || ch == null) {
            result.success(mapOf("ok" to false))
            return
        }
        try {
            mgr.requestGroupInfo(ch) { group ->
                val info = HashMap<String, Any?>()
                info["ok"] = group != null
                info["networkName"] = group?.networkName ?: ""
                info["passphrase"] = group?.passphrase ?: ""
                info["isGroupOwner"] = group?.isGroupOwner ?: false
                info["ownerAddress"] = group?.owner?.deviceAddress ?: ""
                info["clientCount"] = group?.clientList?.size ?: 0
                result.success(info)
            }
        } catch (_: Throwable) {
            result.success(mapOf("ok" to false))
        }
    }

    /// 本机在 P2P 组里的 IP（无组时返回空串）。对端靠它拼代理地址。
    private fun p2pLocalIp(): String {
        return try {
            val ifaces = NetworkInterface.getNetworkInterfaces()
            for (nif in ifaces) {
                if (!nif.isUp || nif.isLoopback) continue
                val name = nif.name ?: ""
                // p2p0 / p2p-wlan0 均为 WiFi Direct 接口
                if (!name.startsWith("p2p")) continue
                for (addr in nif.inetAddresses) {
                    if (addr is Inet4Address && !addr.isLoopbackAddress) {
                        return addr.hostAddress ?: ""
                    }
                }
            }
            ""
        } catch (_: Throwable) {
            ""
        }
    }

    private fun reasonText(reason: Int): String = when (reason) {
        WifiP2pManager.P2P_UNSUPPORTED -> "P2P_UNSUPPORTED"
        WifiP2pManager.BUSY -> "BUSY"
        WifiP2pManager.ERROR -> "ERROR"
        else -> "UNKNOWN($reason)"
    }

    private fun ensureNearbyPermission(result: MethodChannel.Result, then: () -> Unit) {
        if (hasNearbyPermission()) {
            then()
            return
        }
        pendingPermResult?.success(false)
        pendingPermResult = result
        val perms = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            arrayOf(Manifest.permission.NEARBY_WIFI_DEVICES)
        } else {
            arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
        }
        try {
            requestPermissions(perms, REQ_PERMISSIONS)
        } catch (_: Throwable) {
            pendingPermResult = null
            result.success(false)
        }
    }

    /// 蓝牙运行时权限（Android 12+ 需 SCAN/CONNECT/ADVERTISE 三项）。
    /// 返回 true 表示已具备或申请后授予（旧系统直接 true）。
    private fun ensureBlePermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            result.success(true)
            return
        }
        val perms = arrayOf(
            Manifest.permission.BLUETOOTH_SCAN,
            Manifest.permission.BLUETOOTH_CONNECT,
            Manifest.permission.BLUETOOTH_ADVERTISE,
        )
        val allGranted = perms.all {
            checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED
        }
        if (allGranted) {
            result.success(true)
            return
        }
        pendingPermResult?.success(false)
        pendingPermResult = result
        try {
            requestPermissions(perms, REQ_BLE_PERMISSIONS)
        } catch (_: Throwable) {
            pendingPermResult = null
            result.success(false)
        }
    }

    private fun p2pDiscover(result: MethodChannel.Result) {
        val mgr = p2pManager
        val ch = p2pChannel
        if (mgr == null || ch == null) {
            result.success(emptyList<Map<String, Any>>())
            return
        }
        if (!packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_DIRECT)) {
            result.success(emptyList<Map<String, Any>>())
            return
        }
        ensureNearbyPermission(result) {
            try {
                mgr.discoverPeers(ch, object : WifiP2pManager.ActionListener {
                    override fun onSuccess() {
                        // onSuccess 只代表"搜索已启动"，真正结果在 4 秒后读取；
                        // 期间由 WIFI_P2P_PEERS_CHANGED_ACTION 持续回填 lastPeers。
                        main.postDelayed({
                            try {
                                mgr.requestPeers(ch) { peers ->
                                    lastPeers = peers?.deviceList?.toList() ?: emptyList()
                                    val out = lastPeers.map {
                                        mapOf(
                                            "name" to (it.deviceName ?: "未知"),
                                            "address" to (it.deviceAddress ?: ""),
                                            "status" to it.status,
                                        )
                                    }
                                    result.success(out)
                                }
                            } catch (_: Throwable) {
                                result.success(emptyList<Map<String, Any>>())
                            }
                        }, 4000)
                    }

                    override fun onFailure(reason: Int) {
                        main.post { result.success(emptyList<Map<String, Any>>()) }
                    }
                })
            } catch (_: Throwable) {
                result.success(emptyList<Map<String, Any>>())
            }
        }
    }

    private fun p2pConnect(address: String, result: MethodChannel.Result) {
        val mgr = p2pManager
        val ch = p2pChannel
        if (mgr == null || ch == null || address.isEmpty()) {
            result.success(false)
            return
        }
        ensureNearbyPermission(result) {
            var device: WifiP2pDevice? = null
            try {
                mgr.requestPeers(ch) { peers ->
                    device = peers?.deviceList?.firstOrNull { it.deviceAddress == address }
                    if (device == null) {
                        main.post { result.success(false) }
                        return@requestPeers
                    }
                    try {
                        val config = WifiP2pConfig().apply {
                            deviceAddress = address
                        }
                        mgr.connect(ch, config, object : WifiP2pManager.ActionListener {
                            override fun onSuccess() {
                                main.post { result.success(true) }
                            }

                            override fun onFailure(reason: Int) {
                                main.post { result.success(false) }
                            }
                        })
                    } catch (_: Throwable) {
                        main.post { result.success(false) }
                    }
                }
            } catch (_: Throwable) {
                main.post { result.success(false) }
            }
        }
    }

    private fun p2pDisconnect(result: MethodChannel.Result) {
        val mgr = p2pManager
        val ch = p2pChannel
        if (mgr == null || ch == null) {
            result.success(false)
            return
        }
        try {
            mgr.removeGroup(ch, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    lastPeers = emptyList()
                    result.success(true)
                }

                override fun onFailure(reason: Int) {
                    result.success(false)
                }
            })
        } catch (_: Throwable) {
            result.success(false)
        }
    }

    // -------------------------------------------------------------- 网络变化监听

    /**
     * 启动网络变化监听：原生 NetworkCallback → 缓存 + 回传 Dart。
     *
     * 为什么同时保留「回调 + 轮询」两条路：
     * Dart 侧 MethodChannel 只有 invokeMethod 方向，原生无法主动调用 Dart
     * （除非另建 channel 并保存 sink）。这里用「事件缓存 + Dart 定时 poll」
     * 的方式，实现简单且绝不丢事件；回调路径留给将来接 EventChannel。
     */
    private fun startNetworkWatch(): Boolean {
        try {
            netWatcher?.stop()
            val w = NetworkWatcher(applicationContext) { ev ->
                lastNetworkEvent = ev
            }
            if (!w.start()) return false
            netWatcher = w
            return true
        } catch (_: Throwable) {
            return false
        }
    }

    // -------------------------------------------------------------- 权限一站式

    /**
     * 权限审计：一次性返回所有关键权限状态，供 App 首启引导页渲染。
     *
     * 只报告状态、不弹窗，避免冷启动连续弹窗把用户吓跑；
     * 具体申请由 Dart 侧按“必要性 + 说明文案”分批发起。
     */
    private fun permissionAudit(): Map<String, Any?> {
        val out = HashMap<String, Any?>()
        fun granted(p: String): Boolean =
            checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED

        // 通知权限（Android 13+ 才有，旧系统视为已授予）
        out["notification"] = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            granted(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            true
        }
        out["notificationRequired"] = true

        // 附近设备（WiFi 直连需要）：13+ NEARBY_WIFI_DEVICES，12- 定位
        out["nearby"] = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            granted(Manifest.permission.NEARBY_WIFI_DEVICES)
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            granted(Manifest.permission.ACCESS_FINE_LOCATION)
        } else {
            true
        }
        out["nearbyRequired"] = true

        // 蓝牙三项（12+）
        out["bluetooth"] = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            granted(Manifest.permission.BLUETOOTH_SCAN) &&
                granted(Manifest.permission.BLUETOOTH_CONNECT) &&
                granted(Manifest.permission.BLUETOOTH_ADVERTISE)
        } else {
            true
        }
        out["bluetoothRequired"] = true

        // 存储读权限（旧系统抓取共享目录列表用）
        out["storage"] = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            true // 13+ 走 SAF/MediaStore，无需该权限
        } else {
            granted(Manifest.permission.READ_EXTERNAL_STORAGE)
        }
        out["storageRequired"] = Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU

        // 电池优化白名单：不进白名单国产 ROM 会杀后台
        out["battery"] = isIgnoringBattery()
        out["batteryRequired"] = true

        // 通知渠道是否被用户关闭（重要：关了前台服务通知就看不见图标）
        var notifChannelOn = true
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val ch = nm.getNotificationChannel(MeshForegroundService.CHANNEL_ID)
            notifChannelOn = ch == null || ch.importance != NotificationManager.IMPORTANCE_NONE
        } catch (_: Throwable) {
        }
        out["notificationChannelOn"] = notifChannelOn

        // 前台服务是否在跑
        out["foregroundRunning"] = MeshForegroundService.running

        out["sdkInt"] = Build.VERSION.SDK_INT
        return out
    }

    /**
     * 一次性申请全部核心运行时权限（首启引导用）。
     *
     * 设计取舍：不做「逐项弹」而是「一次弹全部」——
     * 用户在同一屏看到完整的系统授权列表，比被连续打断 4 次体验好得多，
     * 也符合用户「启动 APP 时把所有权限都获取完毕」的明确要求。
     */
    private fun requestCorePermissions(result: MethodChannel.Result) {
        val perms = ArrayList<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            perms.add(Manifest.permission.POST_NOTIFICATIONS)
            perms.add(Manifest.permission.NEARBY_WIFI_DEVICES)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            perms.add(Manifest.permission.BLUETOOTH_SCAN)
            perms.add(Manifest.permission.BLUETOOTH_CONNECT)
            perms.add(Manifest.permission.BLUETOOTH_ADVERTISE)
        } else if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            perms.add(Manifest.permission.ACCESS_FINE_LOCATION)
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            perms.add(Manifest.permission.READ_EXTERNAL_STORAGE)
        }
        val need = perms.distinct().filter {
            checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED
        }
        if (need.isEmpty()) {
            result.success(true)
            return
        }
        pendingPermResult?.success(false)
        pendingPermResult = result
        try {
            requestPermissions(need.toTypedArray(), REQ_CORE_PERMISSIONS)
        } catch (_: Throwable) {
            pendingPermResult = null
            result.success(false)
        }
    }

    private fun openAppSettingsPage(): Boolean {
        return try {
            startActivity(
                Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                    data = Uri.parse("package:$packageName")
                }
            )
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun openNotificationSettingsPage(): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startActivity(
                    Intent(android.provider.Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                        putExtra(android.provider.Settings.EXTRA_APP_PACKAGE, packageName)
                    }
                )
            } else {
                openAppSettingsPage()
            }
            true
        } catch (_: Throwable) {
            openAppSettingsPage()
        }
    }

    // ------------------------------------------------------------ 外部共享目录

    /**
     * 让用户通过 SAF 选一个外部文件夹加入共享。
     *
     * 为什么用 SAF 而不是 MANAGE_EXTERNAL_STORAGE：
     * 后者要用户跳到设置页手动开「所有文件访问」，审核风险高、引导链长；
     * SAF 的 takePersistableUriPermission 一次授权长期有效，合规且稳。
     */
    private fun pickShareDir(result: MethodChannel.Result) {
        pendingDirResult?.success(emptyList<String>())
        pendingDirResult = result
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                )
            }
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQ_PICK_DIR)
        } catch (_: Throwable) {
            pendingDirResult = null
            result.success(emptyList<String>())
        }
    }

    private fun persistExtraDirs() {
        try {
            prefs().edit()
                .putStringSet("extra_shared_dirs", HashSet(extraSharedDirs))
                .apply()
        } catch (_: Throwable) {
        }
    }

    private fun loadExtraDirs() {
        try {
            val set = prefs().getStringSet("extra_shared_dirs", emptySet()) ?: emptySet()
            extraSharedDirs.clear()
            extraSharedDirs.addAll(set)
        } catch (_: Throwable) {
        }
    }

    // -------------------------------------------------------------- 文件选取

    private fun pickFiles(result: MethodChannel.Result) {
        pendingPickResult?.success(emptyList<Map<String, Any>>())
        pendingPickResult = result
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
                putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            }
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQ_PICK_FILES)
        } catch (_: Throwable) {
            pendingPickResult = null
            result.success(emptyList<Map<String, Any>>())
        }
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)

        // ---- SAF 共享目录选择（ACTION_OPEN_DOCUMENT_TREE）
        if (requestCode == REQ_PICK_DIR) {
            val res = pendingDirResult
            pendingDirResult = null
            if (res == null) return
            if (resultCode != Activity.RESULT_OK || data?.data == null) {
                res.success(emptyList<String>())
                return
            }
            val treeUri = data.data!!
            try {
                contentResolver.takePersistableUriPermission(
                    treeUri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                )
            } catch (_: Throwable) {
            }
            val uriStr = treeUri.toString()
            if (!extraSharedDirs.contains(uriStr)) {
                extraSharedDirs.add(uriStr)
                persistExtraDirs()
            }
            // 同时把该目录下的文件清单读出来（只读一层，避免大目录卡死）
            val files = ArrayList<Map<String, Any?>>()
            try {
                val docId = android.provider.DocumentsContract.getTreeDocumentId(treeUri)
                val childrenUri = android.provider.DocumentsContract.buildChildDocumentsUriUsingTree(
                    treeUri,
                    docId,
                )
                contentResolver.query(
                    childrenUri,
                    arrayOf(
                        android.provider.DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                        android.provider.DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                        android.provider.DocumentsContract.Document.COLUMN_SIZE,
                        android.provider.DocumentsContract.Document.COLUMN_MIME_TYPE,
                    ),
                    null,
                    null,
                    null,
                )?.use { c ->
                    while (c.moveToNext() && files.size < 500) {
                        val mime = c.getString(3) ?: ""
                        if (mime == android.provider.DocumentsContract.Document.MIME_TYPE_DIR) continue
                        files.add(
                            mapOf(
                                "name" to (c.getString(1) ?: ""),
                                "size" to c.getLong(2),
                                "uri" to uriStr,
                            )
                        )
                    }
                }
            } catch (_: Throwable) {
            }
            res.success(files)
            return
        }

        if (requestCode != REQ_PICK_FILES) return
        val res = pendingPickResult
        pendingPickResult = null
        if (res == null) return
        if (resultCode != Activity.RESULT_OK || data == null) {
            res.success(emptyList<Map<String, Any>>())
            return
        }
        io.execute {
            val out = ArrayList<Map<String, Any>>()
            val uris = ArrayList<Uri>()
            try {
                val clip = data.clipData
                if (clip != null) {
                    for (i in 0 until clip.itemCount) uris.add(clip.getItemAt(i).uri)
                } else {
                    data.data?.let { uris.add(it) }
                }
                for (uri in uris) {
                    val name = displayName(uri)
                    val size = sizeOf(uri)
                    val path = copyToCache(uri, name)
                    out.add(
                        mapOf(
                            "name" to name,
                            "size" to size,
                            "path" to path,
                        )
                    )
                }
            } catch (_: Throwable) {
            }
            main.post { res.success(out) }
        }
    }

    private fun displayName(uri: Uri): String {
        try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { c ->
                    if (c.moveToFirst()) {
                        val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (idx >= 0) {
                            val v = c.getString(idx)
                            if (!v.isNullOrBlank()) return v
                        }
                    }
                }
        } catch (_: Throwable) {
        }
        return "file_${System.currentTimeMillis()}"
    }

    private fun sizeOf(uri: Uri): Long {
        try {
            contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)
                ?.use { c ->
                    if (c.moveToFirst()) {
                        val idx = c.getColumnIndex(OpenableColumns.SIZE)
                        if (idx >= 0 && !c.isNull(idx)) return c.getLong(idx)
                    }
                }
        } catch (_: Throwable) {
        }
        return 0L
    }

    private fun copyToCache(uri: Uri, name: String): String {
        val dir = File(cacheDir, "picked")
        if (!dir.exists()) dir.mkdirs()
        val safe = name.replace(Regex("[/\\\\:*?\"<>|]"), "_")
        val target = File(dir, "${System.currentTimeMillis()}_$safe")
        contentResolver.openInputStream(uri)?.use { input ->
            FileOutputStream(target).use { output ->
                input.copyTo(output, 64 * 1024)
            }
        }
        return target.absolutePath
    }

    // ------------------------------------------------------ 保存到系统下载目录

    private fun saveToDownloads(path: String, name: String, result: MethodChannel.Result) {
        io.execute {
            try {
                val src = File(path)
                if (!src.exists()) {
                    main.post { result.success(null) }
                    return@execute
                }
                val safe = name.replace(Regex("[/\\\\:*?\"<>|]"), "_")
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val values = ContentValues().apply {
                        put(MediaStore.MediaColumns.DISPLAY_NAME, safe)
                        put(MediaStore.MediaColumns.MIME_TYPE, mimeOf(safe))
                        put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS)
                        put(MediaStore.MediaColumns.IS_PENDING, 1)
                    }
                    val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                    if (uri == null) {
                        main.post { result.success(null) }
                        return@execute
                    }
                    contentResolver.openOutputStream(uri)?.use { out ->
                        src.inputStream().use { input -> input.copyTo(out, 64 * 1024) }
                    }
                    values.clear()
                    values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                    contentResolver.update(uri, values, null, null)
                    main.post { result.success("下载/$safe") }
                } else {
                    @Suppress("DEPRECATION")
                    val dir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
                    if (!dir.exists()) dir.mkdirs()
                    var dest = File(dir, safe)
                    if (dest.exists()) {
                        val dot = safe.lastIndexOf('.')
                        val stem = if (dot > 0) safe.substring(0, dot) else safe
                        val ext = if (dot > 0) safe.substring(dot) else ""
                        var i = 1
                        while (i < 1000) {
                            val candidate = File(dir, "$stem ($i)$ext")
                            if (!candidate.exists()) {
                                dest = candidate
                                break
                            }
                            i++
                        }
                    }
                    src.inputStream().use { input ->
                        FileOutputStream(dest).use { out -> input.copyTo(out, 64 * 1024) }
                    }
                    main.post { result.success("下载/${dest.name}") }
                }
            } catch (_: Throwable) {
                main.post { result.success(null) }
            }
        }
    }

    // ------------------------------------------------------ 保活 / 自启 / 电池

    private fun prefs() = getSharedPreferences(BootReceiver.PREFS, Context.MODE_PRIVATE)

    /**
     * 引导用户把本 App 加入电池优化白名单。
     *
     * 这是国产 ROM 后台清理的主要防线：不进白名单，前台服务也照样被
     * 省电策略/一键清理干掉。这里只弹系统授权页，不静默修改任何设置。
     */
    private fun requestIgnoreBattery(): Boolean {
        if (isIgnoringBattery()) return true
        return try {
            val pm = getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
            if (!pm.isIgnoringBatteryOptimizations(packageName)) {
                val intent = Intent(android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                    data = android.net.Uri.parse("package:$packageName")
                }
                startActivity(intent)
            }
            true
        } catch (t: Throwable) {
            // 部分 ROM 屏蔽该 Intent，退回应用详情页让用户手动放行。
            try {
                val intent = Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                    data = android.net.Uri.parse("package:$packageName")
                }
                startActivity(intent)
                true
            } catch (_: Throwable) {
                false
            }
        }
    }

    /**
     * 用系统浏览器打开一个 http(s) 地址（v1.8.0，供「打开网页控制台」用）。
     *
     * 手机上浏览本机控制台最省事的路径就是丢给系统浏览器，
     * 不必在 App 内再嵌一个 WebView（会多一份内存与兼容成本）。
     */
    private fun openUrl(url: String): Boolean {
        if (url.isEmpty()) return false
        return try {
            startActivity(
                Intent(Intent.ACTION_VIEW, Uri.parse(url))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun isIgnoringBattery(): Boolean {
        return try {
            val pm = getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
            pm.isIgnoringBatteryOptimizations(packageName)
        } catch (_: Throwable) {
            false
        }
    }

    private fun mimeOf(name: String): String {
        val ext = name.substringAfterLast('.', "").lowercase()
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            ?: "application/octet-stream"
    }

    // ---------------------------------------------------------------- 打开文件

    private fun openFile(path: String, result: MethodChannel.Result) {
        try {
            val f = File(path)
            if (!f.exists()) {
                result.success(false)
                return
            }
            val uri = android.net.Uri.fromFile(f)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mimeOf(f.name))
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(intent)
            result.success(true)
        } catch (_: Throwable) {
            result.success(false)
        }
    }

    // ------------------------------------------------------------ 打开共享目录

    /**
     * 打开共享目录（v1.8.0）。
     *
     * 共享目录位于 App 私有目录 `filesDir/qtlink/shared`，
     * 第三方文件管理器没有权限读取它，直接 ACTION_VIEW 目录会失败。
     * 所以这里做三件事（任一成功即算成功）：
     *  1. 把绝对路径复制到剪贴板（用户能立刻拿去粘贴/分享）；
     *  2. Toast 提示路径，给用户明确的视觉反馈；
     *  3. 尝试拉起系统文件管理器停在根目录，方便顺手管理外部文件。
     */
    private fun openShareDir(path: String, result: MethodChannel.Result) {
        if (path.isEmpty()) {
            result.success(false)
            return
        }
        var any = false
        // ① 复制到剪贴板
        try {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? android.content.ClipboardManager
            cm?.setPrimaryClip(android.content.ClipData.newPlainText("qtlink-shared", path))
            any = true
        } catch (_: Throwable) {
        }
        // ② Toast 提示
        try {
            main.post {
                android.widget.Toast.makeText(
                    applicationContext,
                    "共享目录：$path（已复制）",
                    android.widget.Toast.LENGTH_LONG,
                ).show()
            }
            any = true
        } catch (_: Throwable) {
        }
        // ③ 拉起系统文件管理器（尽力而为，失败不影响结果）
        try {
            val i = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(
                    Uri.parse("content://com.android.externalstorage.documents/root/primary"),
                    "vnd.android.document/root",
                )
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(i)
        } catch (_: Throwable) {
            try {
                startActivity(
                    Intent(android.provider.Settings.ACTION_INTERNAL_STORAGE_SETTINGS)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
            } catch (_: Throwable) {
            }
        }
        result.success(any)
    }

    // -------------------------------------------------------------- 权限回调

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_CORE_PERMISSIONS) {
            val res = pendingPermResult
            pendingPermResult = null
            // 全量权限场景不要求「全部授予」——用户可能有意拒绝通知，
            // 只要没有致命项就不阻塞使用，由引导页继续展示缺失项。
            val grantedCount = grantResults.count { it == PackageManager.PERMISSION_GRANTED }
            res?.success(grantedCount > 0 || grantResults.isEmpty())
            return
        }
        if (requestCode == REQ_PERMISSIONS || requestCode == REQ_BLE_PERMISSIONS) {
            val res = pendingPermResult
            pendingPermResult = null
            val granted = grantResults.isNotEmpty() &&
                grantResults.all { it == PackageManager.PERMISSION_GRANTED }
            res?.success(granted)
        }
    }
}
