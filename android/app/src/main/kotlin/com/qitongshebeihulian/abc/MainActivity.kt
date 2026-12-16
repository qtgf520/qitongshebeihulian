package com.qitongshebeihulian.abc

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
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

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        try {
            p2pManager = getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager
            p2pChannel = p2pManager?.initialize(this, mainLooper) { }
            registerP2pReceiver()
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
                    "filesDir" -> result.success(filesDir)
                    "nativeLibDir" -> result.success(applicationInfo.nativeLibraryDir)
                    "deviceModel" -> result.success(Build.MODEL ?: "")
                    "localAddresses" -> localAddresses(result)
                    "networkInfo" -> networkInfo(result)
                    "p2pStatus" -> p2pStatus(result)
                    "p2pDiscover" -> p2pDiscover(result)
                    "p2pConnect" -> p2pConnect(call.argument<String>("address") ?: "", result)
                    "p2pDisconnect" -> p2pDisconnect(result)
                    "pickFiles" -> pickFiles(result)
                    "saveToDownloads" -> saveToDownloads(
                        call.argument<String>("path") ?: "",
                        call.argument<String>("name") ?: "file",
                        result,
                    )
                    "openFile" -> openFile(call.argument<String>("path") ?: "", result)
                    "startForegroundService" -> {
                        MeshForegroundService.start(applicationContext)
                        result.success(true)
                    }
                    "stopForegroundService" -> {
                        MeshForegroundService.stop(applicationContext)
                        result.success(true)
                    }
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
        super.onDestroy()
    }

    // ------------------------------------------------------------ 本地目录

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

    // -------------------------------------------------------------- 权限回调

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_PERMISSIONS || requestCode == REQ_BLE_PERMISSIONS) {
            val res = pendingPermResult
            pendingPermResult = null
            val granted = grantResults.isNotEmpty() &&
                grantResults.all { it == PackageManager.PERMISSION_GRANTED }
            res?.success(granted)
        }
    }
}
