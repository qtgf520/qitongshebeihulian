package com.qitongshebeihulian.abc

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Process
import java.io.File

/**
 * v1.12.0：本机监听端口采集（零权限、零三方依赖）。
 *
 * 数据来源：/proc/net/tcp、/proc/net/tcp6、/proc/net/udp、/proc/net/udp6
 * —— Android 上 SELinux 的 proc_net 域允许普通 App 读取（真机实测 -r--r--r--），
 * 因此不需要 root、不需要 Shizuku、不需要任何运行时权限就能拿到全系统端口。
 *
 * 字段解读：
 * - 第 2 列 local_address：`0100007F:1F90` = 小端 IPv4 + 十六进制端口 -> 127.0.0.1:8080
 * - 第 4 列 st：TCP 只有 `0A` 才是 LISTEN（其余是 ESTABLISHED/TIME_WAIT 等）
 * - 第 8 列 uid：端口归属进程的 uid，用它 + PackageManager.getPackagesForUid(uid)
 *   就能反查「这个端口属于哪个 App」——替代 Shizuku 的进程名归属能力，且零成本。
 *
 * 关于 Shizuku（用户提到的「通过 adb 获取 Shizuku 授权」）：
 * 端口清单本身不依赖 Shizuku；这里保留 shizukuInstalled() / openShizuku() 两个入口，
 * 供 UI 引导用户拉起 Shizuku 做后续进阶操作（如授权后跑更重的系统命令）。
 */
object LocalPorts {

    /** 一条监听/绑定端口记录。 */
    data class PortInfo(
        val port: Int,
        val protocol: String, // tcp / udp
        val localAddr: String, // * 表示 0.0.0.0 / :: 全接口
        val uid: Int,
        val own: Boolean, // 是否本 App 的端口
        val system: Boolean, // 是否系统 uid（< 10000）
        val owner: String, // 应用包名（由 uid 反查；未知为空）
    )

    private val appUid: Int get() = Process.myUid()

    /** 采集本机全部监听端口（tcp LISTEN + udp 绑定），按 protocol、port 排序去重。 */
    fun readLocalPorts(ctx: Context?): List<PortInfo> {
        val out = ArrayList<PortInfo>()
        parseTcp(File("/proc/net/tcp"), out)
        parseTcp(File("/proc/net/tcp6"), out)
        parseUdp(File("/proc/net/udp"), out)
        parseUdp(File("/proc/net/udp6"), out)

        val pm = ctx?.packageManager
        val uidToPkg = HashMap<Int, String>()
        val list = out
            .distinctBy { it.protocol + ":" + it.port + ":" + it.localAddr }
            .map { p ->
                val owner = if (p.uid < 0) "" else uidToPkg.getOrPut(p.uid) {
                    try {
                        val pkgs = pm?.getPackagesForUid(p.uid)
                        pkgs?.firstOrNull() ?: ""
                    } catch (_: Throwable) {
                        ""
                    }
                }
                p.copy(owner = owner)
            }
            .sortedWith(compareBy({ it.protocol }, { it.port }))
        return list
    }

    private fun parseTcp(f: File, out: MutableList<PortInfo>) {
        if (!f.canRead()) return
        try {
            f.forEachLine { line ->
                if (line.startsWith("sl") || line.isBlank()) return@forEachLine
                val cols = line.trim().split(Regex("\\s+"))
                if (cols.size < 8) return@forEachLine
                // 只要 LISTEN 态
                if (cols[3] != "0A") return@forEachLine
                val (ip, port) = splitHexLocal(cols[1])
                if (port <= 0) return@forEachLine
                out.add(makePort(port, "tcp", ip, cols.getOrNull(7)?.toIntOrNull() ?: -1))
            }
        } catch (_: Throwable) {}
    }

    private fun parseUdp(f: File, out: MutableList<PortInfo>) {
        if (!f.canRead()) return
        try {
            f.forEachLine { line ->
                if (line.startsWith("sl") || line.isBlank()) return@forEachLine
                val cols = line.trim().split(Regex("\\s+"))
                if (cols.size < 8) return@forEachLine
                // UDP 无 LISTEN 语义：有绑定（非 0 端口）即算
                val (ip, port) = splitHexLocal(cols[1])
                if (port <= 0) return@forEachLine
                out.add(makePort(port, "udp", ip, cols.getOrNull(7)?.toIntOrNull() ?: -1))
            }
        } catch (_: Throwable) {}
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
            // IPv6：8 段大端
            val sb = StringBuilder()
            for (i in 0 until 8) {
                if (i > 0) sb.append(':')
                sb.append(h.substring(i * 4, i * 4 + 4))
            }
            return sb.toString()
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
