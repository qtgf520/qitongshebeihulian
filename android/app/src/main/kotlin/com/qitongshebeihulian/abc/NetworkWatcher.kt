package com.qitongshebeihulian.abc

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.util.Log
import java.net.Inet4Address
import java.net.NetworkInterface

/**
 * 网络变化监听器：WiFi 断开 / 重连 / 切换网段 / 开热点 / 切移动数据 都上报给 Dart 层。
 *
 * 为什么必须有它：
 * 组网依赖两个长期 socket —— UDP 发现 socket 与 HTTP 服务 socket。
 * Android 在 WiFi 关闭或底层网络被系统销毁时，这两个 socket 会变成「僵尸」
 * （不报错、不 close，但发出去的数据静默进虚空），表现为：
 * 「断开 WiFi 后组网就废了，重新连上 WiFi 也不恢复，必须杀进程重开」。
 * 唯一的正确做法是监听网络变化 → 网络一变就主动重建 socket。
 *
 * 上报语义（[onChange] 的 reason 字段）：
 * - `available`：新网络可用（WiFi 连上 / 切到移动数据）
 * - `lost`：所有网络都断了（飞行模式、WiFi 关闭且无流量）
 * - `capabilities`：网络类型变了（WiFi ↔ 移动数据切换）
 * - `link`：IP / 路由变了（换网段、DHCP 续约）
 */
class NetworkWatcher(
    private val appContext: Context,
    private val onChange: (Map<String, Any?>) -> Unit,
) {
    companion object {
        private const val TAG = "QtNetWatch"
    }

    private val cm: ConnectivityManager? =
        appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager

    private var callback: ConnectivityManager.NetworkCallback? = null

    @Volatile
    private var lastSignature = ""

    /** 开始监听。重复调用安全（先停再开）。 */
    fun start(): Boolean {
        stop()
        val mgr = cm ?: return false
        try {
            val req = NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build()
            val cb = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    emit("available", network)
                }

                override fun onLost(network: Network) {
                    emit("lost", network)
                }

                override fun onCapabilitiesChanged(
                    network: Network,
                    caps: NetworkCapabilities,
                ) {
                    val kind = when {
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cell"
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "eth"
                        else -> "other"
                    }
                    // 类型变了才上报，避免同一网络频繁回调导致抖动
                    val sig = "$kind|${ipSignature()}"
                    if (sig == lastSignature) return
                    lastSignature = sig
                    emit("capabilities", network, extra = mapOf("kind" to kind))
                }

                override fun onLinkPropertiesChanged(
                    network: Network,
                    lp: LinkProperties,
                ) {
                    val sig = ipSignature()
                    if (sig == lastSignature) return
                    lastSignature = sig
                    emit("link", network)
                }
            }
            mgr.registerNetworkCallback(req, cb)
            callback = cb
            // 启动即同步一次当前状态，Dart 侧不必盲等
            lastSignature = ipSignature()
            return true
        } catch (t: Throwable) {
            Log.w(TAG, "start failed: ${t.message}")
            return false
        }
    }

    fun stop() {
        try {
            callback?.let { cm?.unregisterNetworkCallback(it) }
        } catch (_: Throwable) {
        }
        callback = null
    }

    /** 当前网络快照（Dart 侧可随时拉一次）。 */
    fun snapshot(): Map<String, Any?> {
        val out = HashMap<String, Any?>()
        try {
            val mgr = cm
            var kind = "none"
            var connected = false
            if (mgr != null) {
                val active = mgr.activeNetwork
                connected = active != null
                val caps = active?.let { mgr.getNetworkCapabilities(it) }
                kind = when {
                    caps == null -> "none"
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cell"
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "eth"
                    else -> "other"
                }
            }
            out["connected"] = connected
            out["kind"] = kind
            out["ips"] = localIpv4List()
            out["signature"] = ipSignature()
        } catch (_: Throwable) {
        }
        return out
    }

    // ---------------------------------------------------------------- 内部

    private fun emit(reason: String, network: Network?, extra: Map<String, Any?> = emptyMap()) {
        try {
            val map = HashMap<String, Any?>()
            map["reason"] = reason
            map["ips"] = localIpv4List()
            map["signature"] = ipSignature()
            // 附带网络类型，Dart 侧可直接判断 WiFi / 移动数据 / 无网，
            // 不必再额外调 networkInfo（少一次跨线程往返，故障时更可靠）。
            map["kind"] = kindOf()
            map["connected"] = kindOf() != "none"
            map.putAll(extra)
            onChange(map)
        } catch (t: Throwable) {
            Log.w(TAG, "emit failed: ${t.message}")
        }
    }

    /** 当前默认网络类型：wifi / cell / eth / other / none。 */
    private fun kindOf(): String {
        return try {
            val mgr = cm ?: return "none"
            val active = mgr.activeNetwork ?: return "none"
            val caps = mgr.getNetworkCapabilities(active) ?: return "none"
            when {
                caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cell"
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "eth"
                else -> "other"
            }
        } catch (_: Throwable) {
            "none"
        }
    }

    /**
     * 本机所有有效 IPv4 地址（含接口名与掩码前缀）。
     *
     * 排除 loopback 与 `0.0.0.0`，按接口名排序保证签名稳定 ——
     * 系统枚举 NetworkInterface 的顺序并不总是固定，不排序会让签名无谓抖动。
     */
    private fun localIpv4List(): List<Map<String, Any>> {
        val out = ArrayList<Map<String, Any>>()
        try {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return out
            for (nif in ifaces) {
                if (!nif.isUp || nif.isLoopback) continue
                for (addr in nif.interfaceAddresses) {
                    val a = addr.address
                    if (a is Inet4Address && !a.isLoopbackAddress) {
                        val host = a.hostAddress ?: continue
                        if (host.startsWith("0.")) continue
                        out.add(
                            mapOf(
                                "iface" to nif.name,
                                "address" to host,
                                "prefixLength" to addr.networkPrefixLength.toInt(),
                            )
                        )
                    }
                }
            }
        } catch (_: Throwable) {
        }
        out.sortBy { "${it["iface"]}|${it["address"]}" }
        return out
    }

    /** 地址指纹：用于判断「网络是否真的变了」，过滤系统重复回调。 */
    private fun ipSignature(): String =
        localIpv4List().joinToString(",") { "${it["address"]}/${it["prefixLength"]}" }
}
