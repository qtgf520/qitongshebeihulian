package com.qitongshebeihulian.abc

import android.annotation.SuppressLint
import android.content.Context
import android.net.wifi.WifiManager
import android.net.wifi.p2p.WifiP2pDevice
import android.net.wifi.p2p.WifiP2pManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import io.flutter.FlutterInjector
import java.net.Inet4Address
import java.net.NetworkInterface

/**
 * v1.11.0：headless 后台组网引擎。
 *
 * 解决「开机自启 / 被杀重建后组网能力为零」的架构性缺陷：
 * 旧版 BootReceiver 只拉起 [MeshForegroundService]（纯 Kotlin 空壳，不重建 FlutterEngine），
 * Dart 侧的 HTTP / UDP 发现 / 代理引擎一个都不启动，开机后「进程在跑但没有组网能力」。
 *
 * 本引擎在前台服务里创建**独立** FlutterEngine，跑 Dart 的 [meshBackgroundMain]
 * （见 lib/main.dart），完成组网核心初始化，让「不打开 App 也能被附近设备发现」成立。
 *
 * 与 UI 引擎的隔离（关键设计）：
 * - UI 走 FlutterActivity 的默认引擎 + 通道 `.../native`；
 * - 后台走本引擎 + 通道 `.../native/bg`；
 * - 两条通道物理隔离，handler 互不覆盖，不会「开 App 后调用打错引擎」。
 *
 * 生命周期：
 * - [start] 由 [MeshForegroundService.onStartCommand] 调用，幂等；
 * - [stop] 由 [MeshForegroundService.onDestroy] 调用，释放引擎防泄漏。
 */
class MeshBackgroundEngine(private val ctx: Context) {
    companion object {
        private const val TAG = "QtBgEngine"
        private const val BG_CHANNEL = "com.qitongshebeihulian.abc/native/bg"
        private const val BG_ENTRYPOINT = "meshBackgroundMain"

        /**
         * UI 引擎是否存活（由 MainActivity onCreate/onDestroy 维护）。
         * App 在前台时由 UI isolate 负责组网，后台引擎不得同时跑（双 isolate
         * 会各起一份 HTTP/UDP 与定时器，浪费电且写同一份 store 有竞态）。
         */
        @Volatile
        var uiActive = false

        /** 当前存活的后台引擎实例（供 Activity 静态停止用）。 */
        @Volatile
        private var active: MeshBackgroundEngine? = null

        /** 静态入口：Activity 接管组网时调它停掉后台引擎。 */
        fun stopActive() {
            try { active?.stop() } catch (_: Throwable) {}
        }
    }

    private var engine: FlutterEngine? = null
    private var p2pManager: WifiP2pManager? = null
    private var p2pChannel: WifiP2pManager.Channel? = null
    private var lastPeers: List<WifiP2pDevice> = emptyList()
    /** MethodChannel.Result 必须在主线程回调（系统 P2P 回调不在主线程）。 */
    private val mainHandler = Handler(Looper.getMainLooper())
    private fun reply(result: MethodChannel.Result, value: Any?) {
        mainHandler.post { try { result.success(value) } catch (_: Throwable) {} }
    }
    /**
     * v1.13.0：端口采集可能走 Shizuku（最长 8s 超时），绝不能在主线程跑。
     * 单线程守护池：串行化采集，避免多次刷新叠加多次 binder 往返。
     */
    private val ioExec: java.util.concurrent.ExecutorService =
        java.util.concurrent.Executors.newSingleThreadExecutor { r ->
            Thread(r, "qt-bg-io").apply { isDaemon = true }
        }

    /** v1.13.0：PortInfo → 八字段 Map（与 UI 引擎同契约）。 */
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
                // v1.14.0：应用显示名（与 UI 引擎同契约）
                "appName" to m.appName,
                "endpoint" to (m.localAddr + ":" + m.port),
            )
        }

    @Volatile
    var started = false
        private set

    /** 幂等启动后台引擎。已在跑则直接返回。 */
    private var starting = false
    /** 世代号：stop()/uiActive 接管后，旧的后台线程回调作废，防竞态建出幽灵引擎。 */
    private var gen = 0

    fun start() {
        if (started || starting) return
        starting = true
        val myGen = ++gen
        try {
            p2pManager = ctx.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager
            p2pManager?.let {
                p2pChannel = it.initialize(ctx, ctx.mainLooper) { }
            }
        } catch (_: Throwable) {
        }
        // FlutterLoader 初始化（加载 libflutter.so / AOT 映像）可能耗时，放后台线程做，
        // 完成后再回主线程建引擎，避免主线程阻塞触发 ANR。
        Thread {
            try {
                val loader = FlutterInjector.instance().flutterLoader()
                loader.startInitialization(ctx.applicationContext)
                loader.ensureInitializationComplete(ctx.applicationContext, null)
                val bundle = loader.findAppBundlePath()
                mainHandler.post {
                    // 竞态防护：期间被 stop()/UI 接管，就不建幽灵引擎。
                    if (myGen != gen || uiActive) {
                        if (myGen == gen) starting = false
                        Log.i(TAG, "bg engine start cancelled (gen=$myGen cur=$gen ui=$uiActive)")
                        return@post
                    }
                    createEngine(bundle)
                }
            } catch (t: Throwable) {
                Log.w(TAG, "background engine init failed: ${t.message}")
                if (myGen == gen) starting = false
            }
        }.apply { isDaemon = true }.start()
    }

    /** 在保证 FlutterLoader 已初始化后再建引擎，避免开机直启时拿不到 appBundlePath。 */
    private fun createEngine(bundle: String?) {
        try {
            if (started || uiActive) {
                starting = false
                if (uiActive) Log.i(TAG, "skip bg engine: UI engine active")
                return
            }
            val eng = FlutterEngine(ctx)
            engine = eng
            registerChannels(eng)
            // 关键：指定 entrypoint = meshBackgroundMain（不是 main，不建 UI）。
            val path = bundle
                ?: FlutterInjector.instance().flutterLoader().findAppBundlePath()
            eng.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(path, BG_ENTRYPOINT), null
            )
            started = true
            active = this
            Log.i(TAG, "background mesh engine started (entrypoint=$BG_ENTRYPOINT)")
        } catch (t: Throwable) {
            Log.w(TAG, "background engine start failed: ${t.message}")
            engine = null
            started = false
        } finally {
            starting = false
        }
    }

    /** 释放引擎。服务销毁时调用，避免 Dart isolate 泄漏。 */
    fun stop() {
        try {
            // DartExecutor 没有 destroyDartIsolate，销毁引擎必须走 FlutterEngine.destroy()。
            engine?.destroy()
            gen++
            started = false
            starting = false
            engine = null
            p2pChannel = null
            p2pManager = null
            if (active === this) active = null
            Log.i(TAG, "background mesh engine released")
        } catch (_: Throwable) {
        }
    }


    private fun registerChannels(eng: FlutterEngine) {
        MethodChannel(eng.dartExecutor.binaryMessenger, BG_CHANNEL)
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        // ---- 文件 / 基础路径（store.init 依赖）----
                        "filesDir" -> result.success(ctx.filesDir.absolutePath)
                        "nativeLibDir" -> result.success(
                            ctx.applicationInfo.nativeLibraryDir
                        )
                        "deviceModel" -> result.success(android.os.Build.MODEL ?: "")

                        // ---- 网络 ----
                        "localAddresses" -> result.success(localAddresses())
                        "networkInfo" -> result.success(networkInfo())
                        "networkWatchStart" -> result.success(startNetworkWatch())
                        "networkWatchStop" -> { stopNetworkWatch(); result.success(true) }
                        "networkSnapshot" -> result.success(netWatcher?.snapshot()
                            ?: mapOf("connected" to false))
                        "networkPoll" -> {
                            val ev = lastNetworkEvent
                            lastNetworkEvent = null
                            result.success(ev)
                        }

                        // ---- 权限 / 电池 ----
                        "permissionAudit" -> result.success(permissionAudit())
                        "isIgnoringBattery" -> result.success(isIgnoringBattery())
                        "requestIgnoreBattery" -> result.success(true)

                        // ---- 共享锁 / 通知 / 服务控制 ----
                        // ---- 保活设置（Dart 侧保活状态读取 / 开关）----
                        "setKeepAlive" -> {
                            val enable = call.argument<Boolean>("enable") ?: false
                            MeshForegroundService.wakeLockEnabled = enable
                            if (enable) MeshForegroundService.start(ctx)
                            else MeshForegroundService.stop(ctx)
                            ctx.getSharedPreferences(BootReceiver.PREFS, android.content.Context.MODE_PRIVATE)
                                .edit().putBoolean("foreground_service_enabled", enable).apply()
                            result.success(true)
                        }
                        "getKeepAlivePrefs" -> {
                            val sp = ctx.getSharedPreferences(BootReceiver.PREFS, android.content.Context.MODE_PRIVATE)
                            result.success(
                                mapOf(
                                    "keepAlive" to sp.getBoolean("foreground_service_enabled", true),
                                    "autoStart" to sp.getBoolean(BootReceiver.KEY_AUTO_START, false),
                                )
                            )
                        }
                        "setAutoStart" -> {
                            val enable = call.argument<Boolean>("enable") ?: false
                            ctx.getSharedPreferences(BootReceiver.PREFS, android.content.Context.MODE_PRIVATE)
                                .edit().putBoolean(BootReceiver.KEY_AUTO_START, enable).apply()
                            result.success(true)
                        }
                        "stopForegroundService" -> {
                            MeshForegroundService.stop(ctx)
                            result.success(true)
                        }
                        // v1.14.0：后台引擎同样要能消费「通知栏退出」请求。
                        "consumeStopRequest" -> reply(
                            result,
                            MeshForegroundService.consumeStopRequest(),
                        )
                        "bleScan" -> result.success(ble?.startScanning() ?: false)

                        "setShareLock" -> {
                            val required = call.argument<Boolean>("required") ?: false
                            MeshForegroundService.setShareLockRequired(ctx, required)
                            result.success(MeshForegroundService.shareLockRequired)
                        }
                        "updateNotification" -> {
                            val text = call.argument<String>("text") ?: ""
                            MeshForegroundService.updateText(ctx, text)
                            result.success(true)
                        }
                        // ---- v1.12.0：端口清单（后台引擎同样提供 /api/ports）----
                        // v1.13.0：采集可能走 Shizuku（最多 8s 超时），必须放后台线程，
                        // 不能在主线程同步跑，否则后台引擎的 channel 回调会卡住。
                        "localPorts" -> ioExec.execute {
                            try {
                                val list = LocalPorts.readLocalPorts(ctx)
                                reply(result, portsToMaps(list))
                            } catch (_: Throwable) {
                                reply(result, emptyList<Map<String, Any?>>())
                            }
                        }
                        // v1.13.0：带来源的端口快照（后台引擎与 UI 引擎同契约）
                        "localPortsSnapshot" -> ioExec.execute {
                            try {
                                val snap = LocalPorts.read(ctx)
                                reply(
                                    result,
                                    mapOf(
                                        "source" to snap.source,
                                        "ports" to portsToMaps(snap.ports),
                                    )
                                )
                            } catch (_: Throwable) {
                                reply(
                                    result,
                                    mapOf(
                                        "source" to "none",
                                        "ports" to emptyList<Map<String, Any?>>(),
                                    )
                                )
                            }
                        }
                        // v1.14.0：包名 → 应用图标 PNG 字节（与 UI 引擎同契约）
                        "appIcon" -> ioExec.execute {
                            try {
                                val pkg = call.argument<String>("pkg") ?: ""
                                if (!AppInfo.isSafePkg(pkg)) {
                                    reply(result, null)
                                } else {
                                    val bytes = AppInfo.iconPng(ctx, pkg)
                                    reply(result, bytes?.map { it.toInt() and 0xFF })
                                }
                            } catch (_: Throwable) {
                                reply(result, null)
                            }
                        }
                        "shizukuStatus" -> ioExec.execute {
                            try {
                                reply(result, ShizukuBridge.status(ctx).toMap())
                            } catch (_: Throwable) {
                                reply(result, null)
                            }
                        }
                        // 后台引擎没有界面，授权弹框只能在前台弹 → 恒返回 false
                        "requestShizukuPermission" -> reply(result, false)
                        "shizukuInstalled" -> result.success(LocalPorts.shizukuInstalled(ctx))
                        "openShizuku" -> result.success(false)
                        "startForegroundService" -> {
                            MeshForegroundService.start(ctx)
                            result.success(true)
                        }
                        "foregroundServiceState" -> result.success(
                            mapOf(
                                "running" to MeshForegroundService.running,
                                "wakeLock" to MeshForegroundService.wakeLockEnabled,
                            )
                        )

                        // ---- P2P（WiFi Direct）----
                        "p2pStatus" -> result.success(p2pStatus())
                        "p2pDiscover" -> p2pDiscover(result)
                        "p2pConnect" -> p2pConnect(call.argument<String>("address") ?: "", result)
                        "p2pDisconnect" -> p2pDisconnect(result)
                        "p2pCreateGroup" -> p2pCreateGroup(result)
                        "p2pRemoveGroup" -> p2pRemoveGroup(result)
                        "p2pGroupInfo" -> p2pGroupInfo(result)
                        "p2pLocalIp" -> result.success(p2pLocalIp())

                        // ---- BLE 通道 ----
                        "bleState" -> result.success(ble?.state() ?: mapOf("supported" to false))
                        "bleEnsurePermission" -> result.success(bleHasPermission())
                        "bleStart" -> {
                            val payload = call.argument<String>("payload") ?: ""
                            val full = call.argument<String>("fullPayload") ?: payload
                            val adv = ble?.startAdvertising(payload, full) ?: false
                            val scan = ble?.startScanning() ?: false
                            result.success(mapOf("advertising" to adv, "scanning" to scan))
                        }
                        "bleStop" -> {
                            ble?.stopAdvertising(); ble?.stopScanning()
                            result.success(true)
                        }
                        "bleDrain" -> {
                            val msgs = ble?.drainInbound() ?: emptyList<String>()
                            val peers = ArrayList<Map<String, Any?>>(lastBlePeers)
                            lastBlePeers.clear()
                            result.success(mapOf("messages" to msgs, "peers" to peers))
                        }

                        // ---- UI 专属：后台一律静默降级，绝不崩溃 ----
                        else -> result.notImplemented()
                    }
                } catch (t: Throwable) {
                    Log.w(TAG, "bg channel error ${call.method}: ${t.message}")
                    result.success(null)
                }
            }
    }

    // ---------------------------------------------------------- 网络
    private fun localAddresses(): List<Map<String, Any>> {
        val out = ArrayList<Map<String, Any>>()
        try {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return out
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
        return out
    }

    @SuppressLint("MissingPermission")
    private fun networkInfo(): Map<String, Any?> {
        val map = HashMap<String, Any?>()
        try {
            val wm = ctx.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            map["wifiEnabled"] = wm?.isWifiEnabled == true
            val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE)
                as? android.net.ConnectivityManager
            if (cm != null && android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.M) {
                val active = cm.activeNetwork
                map["hasNetwork"] = active != null
                val caps = active?.let { cm.getNetworkCapabilities(it) }
                map["transportWifi"] = caps?.hasTransport(
                    android.net.NetworkCapabilities.TRANSPORT_WIFI
                ) == true
                map["transportCell"] = caps?.hasTransport(
                    android.net.NetworkCapabilities.TRANSPORT_CELLULAR
                ) == true
            }
            if (wm != null) map["wifiState"] = wm.wifiState
        } catch (_: Throwable) {
        }
        map["sdkInt"] = android.os.Build.VERSION.SDK_INT
        map["model"] = "${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL}"
        return map
    }

    private var netWatcher: NetworkWatcher? = null
    private var lastNetworkEvent: Map<String, Any?>? = null
    private fun startNetworkWatch(): Boolean {
        try {
            netWatcher?.stop()
            val w = NetworkWatcher(ctx) { ev -> lastNetworkEvent = ev }
            if (!w.start()) return false
            netWatcher = w
            return true
        } catch (_: Throwable) {
            return false
        }
    }

    private fun stopNetworkWatch() {
        try {
            netWatcher?.stop()
        } catch (_: Throwable) {
        }
        netWatcher = null
    }

    // ---------------------------------------------------------- 权限
    private fun permissionAudit(): Map<String, Any?> {
        val out = HashMap<String, Any?>()
        fun granted(p: String): Boolean =
            ctx.checkSelfPermission(p) ==
                android.content.pm.PackageManager.PERMISSION_GRANTED
        out["notification"] =
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU)
                granted(android.Manifest.permission.POST_NOTIFICATIONS) else true
        out["nearby"] =
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU)
                granted(android.Manifest.permission.NEARBY_WIFI_DEVICES)
            else if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.S)
                granted(android.Manifest.permission.ACCESS_FINE_LOCATION)
            else true
        out["bluetooth"] =
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.S)
                granted(android.Manifest.permission.BLUETOOTH_SCAN) &&
                    granted(android.Manifest.permission.BLUETOOTH_CONNECT) &&
                    granted(android.Manifest.permission.BLUETOOTH_ADVERTISE)
            else true
        out["battery"] = isIgnoringBattery()
        return out
    }

    private fun isIgnoringBattery(): Boolean = try {
        val pm = ctx.getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
        pm.isIgnoringBatteryOptimizations(ctx.packageName)
    } catch (_: Throwable) {
        false
    }

    // ---------------------------------------------------------- P2P
    @SuppressLint("MissingPermission")
    private fun p2pStatus(): Map<String, Any?> {
        val map = HashMap<String, Any?>()
        try {
            val pm = ctx.packageManager
            val supported = pm.hasSystemFeature(android.content.pm.PackageManager.FEATURE_WIFI_DIRECT)
            map["supported"] = supported && p2pManager != null && p2pChannel != null
            map["permissionGranted"] = hasNearbyPermission()
            map["connected"] = lastPeers.any { it.status == WifiP2pDevice.CONNECTED }
            map["peers"] = lastPeers.size
        } catch (_: Throwable) {
            map["supported"] = false
        }
        return map
    }

    private fun hasNearbyPermission(): Boolean {
        return try {
            ctx.checkSelfPermission(
                if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU)
                    android.Manifest.permission.NEARBY_WIFI_DEVICES
                else
                    android.Manifest.permission.ACCESS_FINE_LOCATION
            ) == android.content.pm.PackageManager.PERMISSION_GRANTED
        } catch (_: Throwable) {
            false
        }
    }

    @SuppressLint("MissingPermission")
    private fun p2pDiscover(result: MethodChannel.Result) {
        val mgr = p2pManager
        val ch = p2pChannel
        if (mgr == null || ch == null || !hasNearbyPermission()) {
            result.success(emptyList<Map<String, Any>>())
            return
        }
        try {
            mgr.discoverPeers(ch, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    mgr.requestPeers(ch) { peers ->
                        try {
                            val devs = peers?.deviceList ?: emptyList()
                            lastPeers = devs.toList()
                            val list = devs.map { p ->
                                mapOf(
                                    "name" to (p.deviceName ?: ""),
                                    "address" to p.deviceAddress,
                                    "isGroupOwner" to p.isGroupOwner,
                                    "status" to p.status,
                                )
                            }
                            reply(result, list)
                        } catch (_: Throwable) {
                            reply(result, emptyList<Map<String, Any>>())
                        }
                    }
                }

                override fun onFailure(reason: Int) {
                    Log.i(TAG, "p2p discover failed reason=$reason")
                    reply(result, emptyList<Map<String, Any>>())
                }
            })
        } catch (_: Throwable) {
            result.success(emptyList<Map<String, Any>>())
        }
    }

    @SuppressLint("MissingPermission")
    private fun p2pConnect(address: String, result: MethodChannel.Result) {
        val mgr = p2pManager
        val ch = p2pChannel
        if (mgr == null || ch == null || !hasNearbyPermission()) {
            result.success(false)
            return
        }
        try {
            val cfg = android.net.wifi.p2p.WifiP2pConfig()
            // 不用 WifiP2pDevice(addr,type) 内部构造，只用公开字段 deviceAddress。
            cfg.deviceAddress = address
            mgr.connect(ch, cfg, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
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

    @SuppressLint("MissingPermission")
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

    @SuppressLint("MissingPermission")
    private fun p2pCreateGroup(result: MethodChannel.Result) {
        val mgr = p2pManager
        val ch = p2pChannel
        if (mgr == null || ch == null) {
            result.success(mapOf("ok" to false, "reason" to "unsupported"))
            return
        }
        if (!ctx.packageManager.hasSystemFeature(
                android.content.pm.PackageManager.FEATURE_WIFI_DIRECT
            )
        ) {
            result.success(mapOf("ok" to false, "reason" to "no_feature"))
            return
        }
        try {
            // 先移除旧组，避免 BUSY。
            mgr.removeGroup(ch, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    doCreateGroup(mgr, ch, result)
                }

                override fun onFailure(reason: Int) {
                    doCreateGroup(mgr, ch, result)
                }
            })
        } catch (t: Throwable) {
            result.success(mapOf("ok" to false, "reason" to "exception:${t.message}"))
        }
    }

    @SuppressLint("MissingPermission")
    private fun doCreateGroup(
        mgr: WifiP2pManager,
        ch: WifiP2pManager.Channel,
        result: MethodChannel.Result,
    ) {
        try {
            mgr.createGroup(ch, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    android.os.Handler(ctx.mainLooper).postDelayed({
                        try {
                            mgr.requestGroupInfo(ch) { group ->
                                val info = HashMap<String, Any?>()
                                info["ok"] = group != null
                                info["networkName"] = group?.networkName ?: ""
                                info["passphrase"] = group?.passphrase ?: ""
                                info["isGroupOwner"] = group?.isGroupOwner ?: false
                                info["ownerAddress"] = group?.owner?.deviceAddress ?: ""
                                info["clientCount"] = group?.clientList?.size ?: 0
                                Log.i(TAG, "p2p group created: ssid=${group?.networkName} ip=${p2pLocalIp()}")
                                reply(result, info)
                            }
                        } catch (_: Throwable) {
                            result.success(mapOf("ok" to true))
                        }
                    }, 1200)
                }

                override fun onFailure(reason: Int) {
                    Log.i(TAG, "p2p createGroup failed reason=$reason")
                    result.success(mapOf("ok" to false, "reason" to reasonText(reason)))
                }
            })
        } catch (t: Throwable) {
            result.success(mapOf("ok" to false, "reason" to "exception:${t.message}"))
        }
    }

    @SuppressLint("MissingPermission")
    private fun p2pRemoveGroup(result: MethodChannel.Result) {
        val mgr = p2pManager
        val ch = p2pChannel
        if (mgr == null || ch == null) {
            result.success(false)
            return
        }
        try {
            mgr.removeGroup(ch, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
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

    private fun p2pLocalIp(): String {
        return try {
            val enums = NetworkInterface.getNetworkInterfaces() ?: return ""
            for (nif in enums) {
                if (nif.name.startsWith("p2p") && nif.isUp) {
                    for (addr in nif.interfaceAddresses) {
                        val a = addr.address
                        if (a is Inet4Address && !a.isLoopbackAddress) {
                            return a.hostAddress ?: ""
                        }
                    }
                }
            }
            ""
        } catch (_: Throwable) {
            ""
        }
    }

    private fun reasonText(reason: Int): String = when (reason) {
        WifiP2pManager.P2P_UNSUPPORTED -> "本机不支持 WiFi 直连"
        WifiP2pManager.BUSY -> "WiFi 直连忙，稍后重试"
        WifiP2pManager.NO_SERVICE_REQUESTS -> "系统无 P2P 服务请求"
        else -> "WiFi 直连失败（码 $reason）"
    }

    // ---------------------------------------------------------- BLE
    private val ble: BleMeshChannel by lazy {
        BleMeshChannel(ctx) { peer ->
            lastBlePeers.add(peer)
            if (lastBlePeers.size > 64) {
                lastBlePeers.subList(0, 32).clear()
            }
        }
    }
    private val lastBlePeers = java.util.concurrent.CopyOnWriteArrayList<Map<String, Any?>>()

    private fun bleHasPermission(): Boolean =
        try {
            if (android.os.Build.VERSION.SDK_INT < android.os.Build.VERSION_CODES.S) return true
            val pm = ctx.packageManager
            pm.checkPermission(
                android.Manifest.permission.BLUETOOTH_SCAN, ctx.packageName
            ) == android.content.pm.PackageManager.PERMISSION_GRANTED &&
                pm.checkPermission(
                    android.Manifest.permission.BLUETOOTH_CONNECT, ctx.packageName
                ) == android.content.pm.PackageManager.PERMISSION_GRANTED
        } catch (_: Throwable) {
            false
        }
}
