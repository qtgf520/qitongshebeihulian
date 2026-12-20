package com.qitongshebeihulian.abc

import android.content.Context
import android.os.ParcelFileDescriptor
import android.util.Log
import moe.shizuku.server.IRemoteProcess
import moe.shizuku.server.IShizukuService
import rikka.shizuku.Shizuku
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/**
 * Shizuku 桥（v1.13.0）。
 *
 * 为什么必须走这里：Android 10+ 的 SELinux 对 `untrusted_app` 域一律拒绝读
 * `/proc/net/{tcp,tcp6,udp,udp6}`（真机 logcat 实测 `avc: denied { read } …
 * tcontext=u:object_r:proc_net_tcp_udp:s0 permissive=0`），普通 App 直读必得空表；
 * 而 shell(uid 2000) 身份可以读全表。Shizuku 能以 shell 身份代执命令，
 * 所以端口采集的「授权后数据源」走它。
 *
 * 授权链路（官方 API，13.1.5）：
 *   1. Manifest 里注册 `rikka.shizuku.ShizukuProvider`（authorities=<包名>.shizuku）
 *      —— 管理器靠它把 IShizukuService 的 binder 投进本进程；
 *   2. `Shizuku.pingBinder()` 判 binder 是否到达；
 *   3. `Shizuku.checkSelfPermission()` → 0 已授权 / -1 未授权；
 *   4. 未授权时 `Shizuku.requestPermission(code)` 弹管理器授权框；
 *   5. 已授权可 `IShizukuService.Stub.asInterface(Shizuku.getBinder()).newProcess(...)`
 *      以 shell 身份起进程（Shizuku 官方 ShizukuRemoteProcess 内部就是这条路）。
 *
 * 所有调用都做了 try/catch 兜底：Shizuku 未装 / 未启动 / 掉线 / 版本不兼容
 * 一律返回安全默认值，绝不把异常抛给上层影响端口刷新。
 */
object ShizukuBridge {
    private const val TAG = "QtShizuku"

    /** 权限状态：已授权。 */
    const val PERM_GRANTED = 0
    /** 权限状态：binder 在但没授权（可 requestPermission）。 */
    const val PERM_DENIED = 1
    /** 权限状态：binder 不在（Shizuku 没启动/没装）。 */
    const val PERM_NO_BINDER = 2

    private const val REQ_PERMISSION_CODE = 10031

    /** 一次性单线程池：不阻塞调用方（MethodChannel 后台线程），超时可取消。 */
    private val shellExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "qt-shizuku").apply { isDaemon = true }
    }

    @Volatile
    private var permissionListenerAdded = false

    /** 探测结果快照（不可变，可直接塞进 MethodChannel 的 Map）。 */
    data class Status(
        val installed: Boolean,
        val binderAlive: Boolean,
        val permission: Int,
        val version: Int,
    ) {
        /** 是否「现在就能用」：binder 在 + 已经授权。 */
        val ready: Boolean get() = binderAlive && permission == PERM_GRANTED

        fun toMap(): Map<String, Any?> = mapOf(
            "installed" to installed,
            "binderAlive" to binderAlive,
            "permission" to permission,
            "ready" to ready,
            "version" to version,
        )
    }

    fun isInstalled(ctx: Context?): Boolean = try {
        // 注意：这里必须「查不到就抛」才判 false。旧写法 `ctx != null` 恒为真，
        // 一旦某天 getPackageInfo 不再抛异常，会把「没装」误判成「装了」。
        if (ctx == null) {
            false
        } else {
            ctx.packageManager.getPackageInfo("moe.shizuku.privileged.api", 0)
            true
        }
    } catch (_: Throwable) {
        false
    }

    /** binder 是否活着（静态字段判断，不发 binder 事务，可随便调）。 */
    fun binderAlive(): Boolean = try {
        Shizuku.pingBinder()
    } catch (_: Throwable) {
        false
    }

    /** 探测 Shizuku 当前状态（安装 / binder / 授权 / 版本）。 */
    fun status(ctx: Context?): Status {
        val installed = isInstalled(ctx)
        val alive = binderAlive()
        var permission = PERM_NO_BINDER
        var version = -1
        if (alive) {
            version = try {
                Shizuku.getVersion()
            } catch (_: Throwable) {
                -1
            }
            permission = try {
                if (Shizuku.checkSelfPermission() == 0) PERM_GRANTED else PERM_DENIED
            } catch (t: Throwable) {
                // checkSelfPermission 内部走 requireService()，binder 刚掉时会抛
                Log.w(TAG, "checkSelfPermission threw: ${t.message}")
                PERM_NO_BINDER
            }
        }
        // 真机排查关键一行：installed/alive/permission/version 一次性打全，
        // 避免「端口为空」时只能猜是没装、没启动还是没授权。
        Log.i(TAG, "status installed=$installed alive=$alive perm=$permission ver=$version")
        return Status(installed, alive, permission, version)
    }

    /**
     * 弹 Shizuku 授权框（必须在有界面可见时调用，否则管理器那边看不到用户操作）。
     * 返回是否成功把请求发出；结果由管理器弹框决定，下次 [status] 就能看到。
     */
    fun requestPermission(): Boolean {
        if (!binderAlive()) return false
        return try {
            if (!permissionListenerAdded) {
                permissionListenerAdded = true
                Shizuku.addRequestPermissionResultListener { code, grantResult ->
                    Log.i(TAG, "requestPermission result code=$code grant=$grantResult")
                }
            }
            Shizuku.requestPermission(REQ_PERMISSION_CODE)
            true
        } catch (t: Throwable) {
            Log.w(TAG, "requestPermission failed: ${t.message}")
            false
        }
    }

    /**
     * 以 shell 身份执行一条命令，返回 stdout（不含 stderr）。
     *
     * 未授权 / 未启动 / 超时 / 任何异常 → 返回 null（上层按「无数据」降级处理）。
     * 超时会 `destroy()` 远端进程并把读取线程 cancel，避免线程泄漏。
     */
    fun runShell(cmd: Array<String>, timeoutMs: Long = 8000L): String? {
        val st = status(null)
        if (!st.ready) return null
        var proc: IRemoteProcess? = null
        try {
            val binder = Shizuku.getBinder() ?: return null
            val svc = IShizukuService.Stub.asInterface(binder)
            proc = svc.newProcess(cmd, null, null)
        } catch (t: Throwable) {
            Log.w(TAG, "newProcess failed: ${t.message}")
            return null
        }
        val p = proc ?: return null
        val future = shellExecutor.submit(Callable {
            val sb = StringBuilder()
            try {
                ParcelFileDescriptor.AutoCloseInputStream(p.inputStream).use { ins ->
                    val buf = ByteArray(8192)
                    while (true) {
                        val n = ins.read(buf)
                        if (n <= 0) break
                        sb.append(String(buf, 0, n))
                    }
                }
            } catch (_: Throwable) {
            }
            try {
                p.waitFor()
            } catch (_: Throwable) {
            }
            sb.toString()
        })
        return try {
            future.get(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (_: TimeoutException) {
            Log.w(TAG, "shell timeout after ${timeoutMs}ms")
            future.cancel(true)
            try {
                p.destroy()
            } catch (_: Throwable) {
            }
            null
        } catch (t: Throwable) {
            Log.w(TAG, "shell failed: ${t.message}")
            try {
                p.destroy()
            } catch (_: Throwable) {
            }
            null
        }
    }
}
