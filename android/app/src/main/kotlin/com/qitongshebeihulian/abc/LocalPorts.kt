package com.qitongshebeihulian.abc

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.net.Uri
import android.os.Process
import android.util.Base64
import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.File

/**
 * 本机监听端口采集。
 *
 * ⚠️ v1.13.0 重要更正（v1.12.0 的假设是错的）：
 * v1.12.0 认为「SELinux 的 proc_net 域允许普通 App 直读」，于是零权限读四张表。
 * 真机（vivo V2171A / Android 15 / Enforcing）实测被拒：
 *   avc: denied { read } for name="tcp" dev="proc"
 *        scontext=u:r:untrusted_app:s0:c222,c257,c512,c768
 *        tcontext=u:object_r:proc_net_tcp_udp:s0 tclass=file permissive=0
 * → 普通 App 读 tcp/tcp6/udp/udp6 全部 EACCES，`/api/ports` 恒为空表。
 * 而 shell(uid 2000) 身份可以读（实测 8 条 LISTEN），所以数据来源改为：
 *   1) 先试直读（Android 9 及以下仍然允许，零依赖零开销）；
 *   2) 直读为空 → 经 Shizuku 授权以 shell 身份执行 cat 四张表（ShizukuBridge）；
 *   3) 都拿不到 → 返回 source="none"，由 Dart 侧降级列出本 App 自己的服务端口。
 *
 * 注意：本文件注释里禁止出现 «斜杠＋星号» 的写法——
 * Kotlin 的块注释可以嵌套，正文写成通配路径会把外层注释提前吞掉，
 * 触发 "Syntax error: Unclosed comment"，并连带整个 object 解析失败
 * （v1.13.0 首次编译就踩了这个坑，报 Unresolved reference 'LocalPorts'）。
 *
 * 字段解读：
 * - 第 2 列 local_address：`0100007F:1F90` = 小端 IPv4 + 十六进制端口 -> 127.0.0.1:8080
 * - 第 4 列 st：TCP 只有 `0A` 才是 LISTEN（其余是 ESTABLISHED/TIME_WAIT 等）
 * - 第 8 列 uid：端口归属进程的 uid → PackageManager.getPackagesForUid(uid) 反查包名。
 */
object LocalPorts {

    private const val TAG = "QtPorts"

    /** 一条监听/绑定端口记录。 */
    data class PortInfo(
        val port: Int,
        val protocol: String, // tcp / udp
        val localAddr: String, // * 表示 0.0.0.0 / :: 全接口
        val uid: Int,
        val own: Boolean, // 是否本 App 的端口
        val system: Boolean, // 是否系统 uid（< 10000）
        val owner: String, // 应用包名（由 uid 反查；未知为空）
        val appName: String = "", // v1.14.0：应用显示名（对端 UI 直接展示）
    )

    /**
     * 一次采集的结果 + 数据来源。
     * source: `direct`（直读 proc 成功）/ `shizuku`（经 Shizuku shell 读到）
     *        / `none`（两条路都不通 → Dart 侧降级列本 App 自己的端口）。
     */
    data class Snapshot(
        val ports: List<PortInfo>,
        val source: String,
    )

    private val appUid: Int get() = Process.myUid()

    private val PROC_FILES = listOf(
        // 顺序必须与 readViaShizuku() 里的分段顺序一致
        Triple("/proc/net/tcp", "tcp", true),
        Triple("/proc/net/tcp6", "tcp", true),
        Triple("/proc/net/udp", "udp", false),
        Triple("/proc/net/udp6", "udp", false),
    )

    /** 采集本机监听端口（带来源标记）。 */
    fun read(ctx: Context?): Snapshot {
        // 1) 直读（Android 9 及以下 SELinux 仍放行，零依赖零开销）
        val direct = ArrayList<PortInfo>()
        for ((path, proto, tcp) in PROC_FILES) {
            val f = File(path)
            if (tcp) parseTcp(f, direct) else parseUdp(f, direct)
        }
        if (direct.isNotEmpty()) {
            return Snapshot(finalize(ctx, direct), "direct")
        }
        // 2) 直读为空 → 经 Shizuku 以 shell 身份读（Android 10+ 唯一可行路径）
        val remote = readViaShizuku()
        if (remote.isNotEmpty()) {
            Log.i(TAG, "read: direct=0 shizuku=${remote.size} → source=shizuku")
            return Snapshot(finalize(ctx, remote), "shizuku")
        }
        // 3) 都不通 → 明确告知来源为空，交给 Dart 侧降级
        // 打一行诊断：直读 0 条 + Shizuku 也 0 条时，一定要能从 logcat 看出
        // 是「binder 没到」还是「binder 到了但没授权」（真机排查靠这条）。
        Log.i(TAG, "read: direct=0 shizuku=0 status=${ShizukuBridge.status(ctx).toMap()} → source=none")
        return Snapshot(emptyList(), "none")
    }

    /** 兼容旧签名：只要清单不要来源。 */
    fun readLocalPorts(ctx: Context?): List<PortInfo> = read(ctx).ports

    /** 经 Shizuku 以 shell 身份读四张表；未授权/超时/异常一律返回空表。 */
    private fun readViaShizuku(): List<PortInfo> {
        // 用 `sh -c` 一次把四张表拉回来，用 @@@ 分段，避免四次 binder 往返。
        val script = "cat /proc/net/tcp;echo @@@;cat /proc/net/tcp6;" +
                "echo @@@;cat /proc/net/udp;echo @@@;cat /proc/net/udp6"
        val text = ShizukuBridge.runShell(arrayOf("sh", "-c", script)) ?: return emptyList()
        if (text.isEmpty()) return emptyList()
        val sections = text.split("@@@")
        val out = ArrayList<PortInfo>()
        for (i in PROC_FILES.indices) {
            val sec = sections.getOrNull(i) ?: continue
            val proto = PROC_FILES[i].second
            if (proto == "tcp") parseTcpText(sec, out) else parseUdpText(sec, out)
        }
        return out
    }

    /**
     * uid → 包名映射（Shizuku shell 版，5 分钟缓存）。
     *
     * 为什么需要它：`PackageManager.getPackagesForUid()` 在 Android 11+ 会被
     * **包可见性**过滤 —— 我们只能查到自己的包（真机实测：`uid=10478` 查得到
     * com.qitongshebeihulian.abc，而 10494/10468 等一律返回 null）。
     * 走 shell 的 `cmd package list packages -U` 不受该限制，能拿到全量映射，
     * 并且我们已经有 Shizuku 授权，等于零额外权限。
     */
    @Volatile
    private var uidPkgCache: Map<Int, String> = emptyMap()
    @Volatile
    private var uidPkgAt = 0L
    private fun uidPkgFromShizuku(): Map<Int, String> {
        val now = System.currentTimeMillis()
        if (uidPkgCache.isNotEmpty() && now - uidPkgAt < 300_000L) return uidPkgCache
        val text = ShizukuBridge.runShell(
            arrayOf("sh", "-c", "cmd package list packages -U")
        ) ?: return uidPkgCache
        val m = HashMap<Int, String>()
        text.lineSequence().forEach { line ->
            // 每行形如：package:com.foo.bar uid:10123
            val s = line.trim().removePrefix("package:")
            val i = s.indexOf(" uid:")
            if (i > 0) {
                val name = s.substring(0, i)
                val uid = s.substring(i + 5).trim().toIntOrNull()
                if (uid != null && name.isNotEmpty()) m.putIfAbsent(uid, name)
            }
        }
        if (m.isNotEmpty()) {
            uidPkgCache = m
            uidPkgAt = now
        }
        return uidPkgCache
    }
    /** 去重 + 按 protocol/port 排序 + uid→包名反查。 */
    private fun finalize(ctx: Context?, raw: List<PortInfo>): List<PortInfo> {
        val pm = ctx?.packageManager
        val uidToPkg = HashMap<Int, String>()
        var remoteMap: Map<Int, String>? = null
        return raw
            .distinctBy { it.protocol + ":" + it.port + ":" + it.localAddr }
            .map { p ->
                val owner = if (p.uid < 0) "" else uidToPkg.getOrPut(p.uid) {
                    // 先走本进程（快，能覆盖本 App 与可见包）
                    val local = try {
                        pm?.getPackagesForUid(p.uid)?.firstOrNull() ?: ""
                    } catch (_: Throwable) {
                        ""
                    }
                    if (local.isNotEmpty()) {
                        local
                    } else {
                        // 再走 shell（绕开 Android 11+ 包可见性过滤）
                        if (remoteMap == null) remoteMap = uidPkgFromShizuku()
                        remoteMap!![p.uid] ?: ""
                    }
                }
                // v1.14.0：补应用显示名（对端 UI 直接展示；取不到就空串，回落包名）
                p.copy(owner = owner, appName = AppInfo.labelOf(ctx, owner))
            }
            .sortedWith(compareBy({ it.protocol }, { it.port }))
    }

    private fun parseTcp(f: File, out: MutableList<PortInfo>) {
        if (!f.canRead()) return
        try {
            f.forEachLine { line -> parseTcpLine(line, out) }
        } catch (_: Throwable) {}
    }

    private fun parseTcpText(text: String, out: MutableList<PortInfo>) {
        try {
            // 注意：forEachLine 只有 File / BufferedReader 版本，String 要走 lineSequence()。
            text.lineSequence().forEach { line -> parseTcpLine(line, out) }
        } catch (_: Throwable) {}
    }

    private fun parseTcpLine(line: String, out: MutableList<PortInfo>) {
        if (line.startsWith("sl") || line.isBlank()) return
        val cols = line.trim().split(Regex("\\s+"))
        if (cols.size < 8) return
        // 只要 LISTEN 态
        if (cols[3] != "0A") return
        val (ip, port) = splitHexLocal(cols[1])
        if (port <= 0) return
        out.add(makePort(port, "tcp", ip, cols.getOrNull(7)?.toIntOrNull() ?: -1))
    }

    private fun parseUdp(f: File, out: MutableList<PortInfo>) {
        if (!f.canRead()) return
        try {
            f.forEachLine { line -> parseUdpLine(line, out) }
        } catch (_: Throwable) {}
    }

    private fun parseUdpText(text: String, out: MutableList<PortInfo>) {
        try {
            // 同上：String 没有 forEachLine 扩展，走 lineSequence()。
            text.lineSequence().forEach { line -> parseUdpLine(line, out) }
        } catch (_: Throwable) {}
    }

    private fun parseUdpLine(line: String, out: MutableList<PortInfo>) {
        if (line.startsWith("sl") || line.isBlank()) return
        val cols = line.trim().split(Regex("\\s+"))
        if (cols.size < 8) return
        // UDP 无 LISTEN 语义：有绑定（非 0 端口）即算
        val (ip, port) = splitHexLocal(cols[1])
        if (port <= 0) return
        out.add(makePort(port, "udp", ip, cols.getOrNull(7)?.toIntOrNull() ?: -1))
    }

    private fun makePort(port: Int, proto: String, ip: String, uid: Int): PortInfo =
        PortInfo(
            port = port,
            protocol = proto,
            localAddr = normalizeAddr(ip),
            uid = uid,
            own = uid == appUid,
            system = uid in 0 until 10000,
            owner = "",
        )

    /** "0100007F:1F90" -> ("127.0.0.1", 8080)。IPv6（32 hex）组 8 段。 */
    private fun splitHexLocal(s: String): Pair<String, Int> {
        val idx = s.lastIndexOf(':')
        if (idx < 0) return Pair("0.0.0.0", 0)
        val ipHex = s.substring(0, idx)
        val port = s.substring(idx + 1).toIntOrNull(16) ?: 0
        return Pair(hexToIp(ipHex), port)
    }

    private fun hexToIp(h: String): String {
        if (h.length == 8) {
            // IPv4：4 字节小端（/proc 的字节序）
            val b = ByteArray(4) {
                val hi = h.substring(it * 2, it * 2 + 1).toIntOrNull(16) ?: 0
                val lo = h.substring(it * 2 + 1, it * 2 + 2).toIntOrNull(16) ?: 0
                (hi * 16 + lo).toByte()
            }
            return "${b[3].toInt() and 0xFF}.${b[2].toInt() and 0xFF}." +
                    "${b[1].toInt() and 0xFF}.${b[0].toInt() and 0xFF}"
        }
        if (h.length == 32) {
            // IPv6（v1.13.0 修正）：/proc 里是「4 个 32 位字，每字按主机字节序（小端）」。
            // 旧写法按 4 个 hex 一组直接拼 → 真机实测解出
            // `0000:0000:0000:0000:FFFF:0000:0100:007F` 这种不存在的地址。
            // 正确做法：先按 4 字节分组、组内整体反转，再按标准 IPv6 输出。
            val bytes = ByteArray(16)
            for (word in 0 until 4) {
                for (byte in 0 until 4) {
                    val at = word * 8 + byte * 2
                    val v = h.substring(at, at + 2).toIntOrNull(16) ?: 0
                    bytes[word * 4 + (3 - byte)] = v.toByte()
                }
            }
            // IPv4-mapped（::ffff:a.b.c.d）直接还成 IPv4，对用户而言这才是可用的地址。
            val mapped = (0 until 10).all { bytes[it].toInt() == 0 } &&
                    (bytes[10].toInt() and 0xFF) == 0xFF &&
                    (bytes[11].toInt() and 0xFF) == 0xFF
            if (mapped) {
                return "${bytes[12].toInt() and 0xFF}.${bytes[13].toInt() and 0xFF}." +
                        "${bytes[14].toInt() and 0xFF}.${bytes[15].toInt() and 0xFF}"
            }
            // 其余交给 InetAddress 做标准压缩（:: 折叠、去前导零），失败再退回手拼。
            try {
                return java.net.InetAddress.getByAddress(bytes).hostAddress ?: "::"
            } catch (_: Throwable) {
                val sb = StringBuilder()
                for (i in 0 until 8) {
                    if (i > 0) sb.append(':')
                    val hi = (bytes[i * 2].toInt() and 0xFF)
                    val lo = (bytes[i * 2 + 1].toInt() and 0xFF)
                    sb.append(Integer.toHexString((hi shl 8) or lo))
                }
                return sb.toString()
            }
        }
        return "0.0.0.0"
    }

    private fun normalizeAddr(ip: String): String {
        if (ip == "0.0.0.0" || ip == "::") return "*"
        if (ip == "0000:0000:0000:0000:0000:0000:0000:0000") return "*"
        return ip
    }

    // ------------------------------------------------------ Shizuku 引导入口（可选）

    /** 设备是否装了 Shizuku。 */
    fun shizukuInstalled(ctx: Context): Boolean = try {
        ctx.packageManager.getPackageInfo("moe.shizuku.privileged.api", 0)
        true
    } catch (_: Throwable) {
        false
    }

    /** 拉起 Shizuku App（引导用户激活 / 授权 adb）。 */
    fun openShizuku(ctx: Context): Boolean = try {
        ctx.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("shizuku://")))
        true
    } catch (_: Throwable) {
        try {
            ctx.startActivity(
                Intent(Intent.ACTION_VIEW).apply {
                    setPackage("moe.shizuku.privileged.api")
                }
            )
            true
        } catch (_: Throwable) {
            false
        }
    }
}
