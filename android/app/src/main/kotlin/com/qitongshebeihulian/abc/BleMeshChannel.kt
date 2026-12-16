package com.qitongshebeihulian.abc

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.ParcelUuid
import android.util.Log
import java.nio.charset.StandardCharsets
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList

/**
 * 蓝牙（BLE）发现与消息通道。
 *
 * 定位：**发现 + 控制 + 小消息通道**，不是大文件通道。
 * - BLE 广播里携带设备身份（id 前 8 位 + meshIp + httpPort），
 *   即使 UDP 广播被路由器屏蔽，也能靠蓝牙"看见"对方；
 * - GATT 服务提供一条可读写的控制特征，用于交换身份与在线心跳；
 * - 大文件仍走 WiFi/中继，避免 BLE 1~2Mbps 成为瓶颈。
 *
 * 兼容性说明：
 * - BLE 外设（广播 + GATT server）在部分机型上不支持
 *   （[BluetoothAdapter.isMultipleAdvertisementSupported] 为 false），
 *   此时降级为"只扫描不广播"，仍能发现支持广播的设备。
 * - 所有调用都做权限与异常包裹，任何一步失败都只是能力降级，绝不崩溃。
 */
class BleMeshChannel(
    private val appContext: Context,
    private val onPeerDiscovered: (Map<String, Any?>) -> Unit,
) {
    companion object {
        private const val TAG = "BleMesh"
        private const val COMPANY_ID = 0xFFFF

        /** 组网 BLE 服务 UUID（固定，便于互相识别）。 */
        val SERVICE_UUID: UUID = UUID.fromString("6ba1c3f0-9d2a-4b7e-8c51-71a3e5f0b901")

        /** 控制特征：可读可写，承载身份 JSON 与心跳。 */
        val CONTROL_UUID: UUID = UUID.fromString("6ba1c3f0-9d2a-4b7e-8c51-71a3e5f0b902")

        /** 客户端特征配置（通知用）。 */
        val CCCD_UUID: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    }

    private val manager: BluetoothManager? =
        appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
    private val adapter: BluetoothAdapter? get() = manager?.adapter

    private var scanner: android.bluetooth.le.BluetoothLeScanner? = null
    private var advertiser: BluetoothLeAdvertiser? = null
    private var gattServer: BluetoothGattServer? = null
    private var controlChar: BluetoothGattCharacteristic? = null

    private var advertising = false
    private var scanning = false

    /** 最近一次写进来的身份文本（对端身份），供 Flutter 拉取。 */
    private val inboundMessages = CopyOnWriteArrayList<String>()

    /** 是否具备 BLE 能力（硬件 + 权限）。 */
    fun isSupported(): Boolean {
        val a = adapter ?: return false
        if (!appContext.packageManager.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE)) {
            return false
        }
        return a.isEnabled
    }

    /** 本机能否作为外设广播（部分机型不支持）。 */
    fun canAdvertise(): Boolean = adapter?.isMultipleAdvertisementSupported == true

    /** 权限是否齐备（Android 12+ 需要 SCAN/CONNECT/ADVERTISE）。 */
    fun hasPermissions(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        val pm = appContext.packageManager
        return pm.checkPermission(Manifest.permission.BLUETOOTH_SCAN, appContext.packageName) ==
            PackageManager.PERMISSION_GRANTED &&
            pm.checkPermission(Manifest.permission.BLUETOOTH_CONNECT, appContext.packageName) ==
            PackageManager.PERMISSION_GRANTED &&
            pm.checkPermission(Manifest.permission.BLUETOOTH_ADVERTISE, appContext.packageName) ==
            PackageManager.PERMISSION_GRANTED
    }

    /**
     * 开始外设模式：打开 GATT server + 开始 BLE 广播。
     *
     * 广播 payload 结构与：
     * `qtlink|<id8>|<meshIp>|<port>`，接收方按 `|` 切分即可拿到身份，
     * 不必建立 GATT 连接就能发现设备（省电、快）。
     */
    @SuppressLint("MissingPermission")
    fun startAdvertising(advPayload: String, fullPayload: String): Boolean {
        if (!isSupported() || !hasPermissions()) return false
        if (!canAdvertise()) {
            Log.i(TAG, "本机不支持 BLE 外设广播，降级为只扫描")
            return false
        }
        try {
            // -------- GATT server + 控制特征（承载完整身份，供对端 GATT 客户端读取）
            if (gattServer == null) {
                val service = BluetoothGattService(
                    SERVICE_UUID,
                    BluetoothGattService.SERVICE_TYPE_PRIMARY,
                )
                val ch = BluetoothGattCharacteristic(
                    CONTROL_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ or
                        BluetoothGattCharacteristic.PROPERTY_WRITE or
                        BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                    BluetoothGattCharacteristic.PERMISSION_READ or
                        BluetoothGattCharacteristic.PERMISSION_WRITE,
                )
                ch.addDescriptor(
                    BluetoothGattDescriptor(
                        CCCD_UUID,
                        BluetoothGattDescriptor.PERMISSION_READ or
                            BluetoothGattDescriptor.PERMISSION_WRITE,
                    ),
                )
                ch.value = fullPayload.toByteArray(StandardCharsets.UTF_8)
                controlChar = ch
                service.addCharacteristic(ch)
                gattServer = manager?.openGattServer(appContext, object : BluetoothGattServerCallback() {
                    override fun onCharacteristicWriteRequest(
                        device: android.bluetooth.BluetoothDevice?,
                        requestId: Int,
                        characteristic: BluetoothGattCharacteristic?,
                        preparedWrite: Boolean,
                        responseNeeded: Boolean,
                        offset: Int,
                        value: ByteArray?,
                    ) {
                        try {
                            val text = value?.toString(StandardCharsets.UTF_8).orEmpty()
                            if (text.isNotEmpty()) {
                                inboundMessages.add(text)
                                // 回写当前身份，形成双向握手
                                characteristic?.value =
                                    fullPayload.toByteArray(StandardCharsets.UTF_8)
                            }
                            if (responseNeeded) {
                                gattServer?.sendResponse(
                                    device,
                                    requestId,
                                    BluetoothGatt.GATT_SUCCESS,
                                    0,
                                    null,
                                )
                            }
                        } catch (e: Throwable) {
                            Log.w(TAG, "writeRequest: $e")
                        }
                    }

                    override fun onConnectionStateChange(
                        device: android.bluetooth.BluetoothDevice?,
                        status: Int,
                        newState: Int,
                    ) {
                        Log.i(TAG, "conn state $newState for ${device?.address}")
                    }
                })
                gattServer?.addService(service)
            }

            // -------- 广播
            advertiser = adapter?.bluetoothLeAdvertiser
            val adv = advertiser ?: return false
            val settings = AdvertiseSettings.Builder()
                .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_POWER)
                .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_LOW)
                .setConnectable(true)
                .setTimeout(0)
                .build()
            // 广播里塞服务 UUID + 厂商数据（身份摘要），保证可被过滤命中
            val data = AdvertiseData.Builder()
                .setIncludeDeviceName(false)
                .addServiceUuid(ParcelUuid(SERVICE_UUID))
                .addManufacturerData(
                    COMPANY_ID,
                    advPayload.toByteArray(StandardCharsets.UTF_8)
                        .take(24)
                        .toByteArray(),
                )
                .build()
            adv.startAdvertising(settings, data, object : AdvertiseCallback() {
                override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {
                    advertising = true
                    Log.i(TAG, "BLE 广播已启动")
                }

                override fun onStartFailure(errorCode: Int) {
                    advertising = false
                    Log.w(TAG, "BLE 广播失败 code=$errorCode")
                }
            })
            return true
        } catch (e: Throwable) {
            Log.w(TAG, "startAdvertising: $e")
            return false
        }
    }

    @SuppressLint("MissingPermission")
    fun stopAdvertising() {
        try {
            advertiser?.stopAdvertising(null)
        } catch (_: Throwable) {
        }
        advertising = false
        try {
            gattServer?.close()
        } catch (_: Throwable) {
        }
        gattServer = null
        controlChar = null
    }

    /**
     * 开始 BLE 扫描，只在命中组网服务 UUID 时回调，尽量省电。
     */
    @SuppressLint("MissingPermission")
    fun startScanning(): Boolean {
        if (!isSupported() || !hasPermissions()) return false
        if (scanning) return true
        try {
            scanner = adapter?.bluetoothLeScanner ?: return false
            val filter = ScanFilter.Builder()
                .setServiceUuid(ParcelUuid(SERVICE_UUID))
                .build()
            val settings = ScanSettings.Builder()
                .setScanMode(ScanSettings.SCAN_MODE_LOW_POWER)
                .setReportDelay(0)
                .build()
            scanner?.startScan(listOf(filter), settings, object : ScanCallback() {
                override fun onScanResult(callbackType: Int, result: ScanResult?) {
                    handleResult(result)
                }

                override fun onBatchScanResults(results: MutableList<ScanResult>?) {
                    results?.forEach { handleResult(it) }
                }

                override fun onScanFailed(errorCode: Int) {
                    scanning = false
                    Log.w(TAG, "BLE 扫描失败 code=$errorCode")
                }
            })
            scanning = true
            return true
        } catch (e: Throwable) {
            Log.w(TAG, "startScanning: $e")
            return false
        }
    }

    @SuppressLint("MissingPermission")
    private fun handleResult(result: ScanResult?) {
        if (result == null) return
        try {
            val record = result.scanRecord ?: return
            val raw = record.getManufacturerSpecificData(COMPANY_ID) ?: return
            val text = String(raw, StandardCharsets.UTF_8)
            // 期望格式：qtlink|<id8>|<meshIp>|<port>
            val parts = text.split("|")
            if (parts.isEmpty() || parts[0] != "qtlink") return
            val map = mutableMapOf<String, Any?>(
                "address" to result.device?.address,
                "rssi" to result.rssi,
                "payload" to text,
            )
            if (parts.size > 1) map["idShort"] = parts[1]
            if (parts.size > 2) map["meshIp"] = parts[2]
            if (parts.size > 3) map["port"] = parts[3].toIntOrNull()
            onPeerDiscovered(map)
            // 广播包只有 24 字节（身份摘要），缺 IP 缺名字：
            // 异步 GATT 连上去读一次控制特征，拿到完整身份 JSON 后回补。
            result.device?.address?.let { requestIdentity(it) }
        } catch (e: Throwable) {
            Log.w(TAG, "handleResult: $e")
        }
    }
    @SuppressLint("MissingPermission")
    fun stopScanning() {
        try {
            scanner?.stopScan(null as ScanCallback?)
        } catch (_: Throwable) {
        }
        scanning = false
        // 扫描停掉后没必要再维持 GATT 客户端连接（省电）。
        for (addr in gattClients.keys.toList()) closeClient(addr)
    }

    // ---------------------------------------------------------- GATT 客户端
    // 广播包只有 24 字节容量，塞不下名字/IP/机型。
    // 发现设备后按需连一次 GATT，读控制特征拿完整身份 JSON，读完立即断开。

    private val gattClients = java.util.concurrent.ConcurrentHashMap<String, BluetoothGatt>()

    /** 正在读身份的设备（防同一设备被反复连，耗电且互相踢连接）。 */
    private val pendingReads = java.util.concurrent.ConcurrentHashMap<String, Long>()

    @SuppressLint("MissingPermission")
    private fun requestIdentity(address: String) {
        try {
            val now = System.currentTimeMillis()
            val last = pendingReads[address] ?: 0L
            // 同一设备 60 秒内只读一次身份，避免广播每秒一条把功耗拉满。
            if (now - last < 60_000L) return
            pendingReads[address] = now
            if (gattClients.containsKey(address)) return
            val dev = adapter?.getRemoteDevice(address) ?: return
            val gatt = dev.connectGatt(appContext, false, object : android.bluetooth.BluetoothGattCallback() {
                override fun onConnectionStateChange(g: BluetoothGatt?, status: Int, newState: Int) {
                    if (newState == android.bluetooth.BluetoothProfile.STATE_CONNECTED) {
                        try {
                            g?.discoverServices()
                        } catch (_: Throwable) {
                        }
                    } else {
                        closeClient(address)
                    }
                }

                override fun onServicesDiscovered(g: BluetoothGatt?, status: Int) {
                    try {
                        val ch = g?.getService(SERVICE_UUID)?.getCharacteristic(CONTROL_UUID)
                        if (ch == null) {
                            closeClient(address)
                            return
                        }
                        g.readCharacteristic(ch)
                    } catch (_: Throwable) {
                        closeClient(address)
                    }
                }

                override fun onCharacteristicRead(
                    g: BluetoothGatt?,
                    characteristic: BluetoothGattCharacteristic?,
                    status: Int,
                ) {
                    try {
                        val text = characteristic?.value?.toString(StandardCharsets.UTF_8).orEmpty()
                        if (text.isNotEmpty()) {
                            inboundMessages.add(text)
                        }
                    } catch (_: Throwable) {
                    }
                    closeClient(address)
                }
            }, android.bluetooth.BluetoothDevice.TRANSPORT_LE)
            if (gatt == null) return
            gattClients[address] = gatt
        } catch (e: Throwable) {
            Log.w(TAG, "requestIdentity: $e")
        }
    }

    @SuppressLint("MissingPermission")
    private fun closeClient(address: String) {
        val g = gattClients.remove(address) ?: return
        try {
            g.disconnect()
            g.close()
        } catch (_: Throwable) {
        }
    }


    /** 取出并清空收到的对端身份消息。 */
    fun drainInbound(): List<String> {
        if (inboundMessages.isEmpty()) return emptyList()
        val out = ArrayList<String>(inboundMessages)
        inboundMessages.clear()
        return out
    }

    fun state(): Map<String, Any?> = mapOf(
        "supported" to isSupported(),
        "canAdvertise" to canAdvertise(),
        "hasPermissions" to hasPermissions(),
        "advertising" to advertising,
        "scanning" to scanning,
    )

    fun dispose() {
        stopScanning()
        stopAdvertising()
    }
}
