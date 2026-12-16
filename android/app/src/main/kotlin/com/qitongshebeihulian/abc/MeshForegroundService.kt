package com.qitongshebeihulian.abc

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log

/**
 * 组网前台服务：让 HTTP 服务、UDP 发现、frpc 中继在后台不被系统回收。
 *
 * 设计要点（为什么不只是常驻通知）：
 * 1. Android 8+ 后台进程随时被杀，只有前台服务 (FGS) 能长期存活；
 * 2. 返回 START_STICKY，被系统杀掉后由系统重建服务（重启 App 进程）；
 * 3. 唤醒锁默认**不**持有——中继靠 TCP 心跳、发现靠 UDP 广播，都不需要 CPU 常驻，
 *    持有 wakelock 只会白白耗电；只有用户显式开启「极致保活」时才持 partial lock；
 * 4. 通知常驻且低优先级，不打扰用户，同时给用户一个「服务在跑」的可视凭证。
 */
class MeshForegroundService : Service() {

    companion object {
        private const val TAG = "QtMeshFgs"
        private const val CHANNEL_ID = "qtlink_mesh"
        private const val CHANNEL_NAME = "组网服务"
        private const val NOTIF_ID = 0x9C71
        private const val WAKE_LOCK_TAG = "qtlink:mesh"

        const val ACTION_START = "com.qitongshebeihulian.abc.START_MESH"
        const val ACTION_STOP = "com.qitongshebeihulian.abc.STOP_MESH"

        @Volatile
        var running = false
            private set

        /** 是否持有唤醒锁（用户可在设置里开关）。 */
        @Volatile
        var wakeLockEnabled = false

        fun start(context: Context) {
            try {
                val intent = Intent(context, MeshForegroundService::class.java).apply {
                    action = ACTION_START
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (t: Throwable) {
                Log.w(TAG, "start failed: ${t.message}")
            }
        }

        fun stop(context: Context) {
            try {
                context.startService(
                    Intent(context, MeshForegroundService::class.java).apply {
                        action = ACTION_STOP
                    }
                )
            } catch (t: Throwable) {
                Log.w(TAG, "stop failed: ${t.message}")
            }
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null

    override fun onCreate() {
        super.onCreate()
        createChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                releaseWakeLock()
                running = false
                stopForeground(true)
                stopSelf()
                return START_NOT_STICKY
            }
            else -> {
                // Android 12+ 起 startForeground 必须在极短时间内调用，
                // 且前台服务类型要与 manifest 声明一致（connectedDevice 已声明）。
                startForeground(NOTIF_ID, buildNotification("组网服务运行中"))
                running = true
                if (wakeLockEnabled) acquireWakeLock()
            }
        }
        // START_STICKY：进程被系统杀掉后自动重建，这是非系统 App 能达到的最强保活。
        return START_STICKY
    }

    /**
     * 系统重建服务时 intent 可能为 null（START_STICKY），
     * 上面的 else 分支已覆盖该情况：仍会调 startForeground，
     * 从而满足 Android 12+ 的「5 秒内必须 startForeground」要求，
     * 避免 ForegroundServiceDidNotStartInTimeException。
     */
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onTaskRemoved(rootIntent: Intent?) {
        // 用户从多任务里划掉 App：服务继续跑（START_STICKY 配合），
        // 这样「闭合面板后局域网/中继仍在线」才成立。
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        releaseWakeLock()
        running = false
        super.onDestroy()
    }

    // ---------------------------------------------------------------- 通知

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (nm.getNotificationChannel(CHANNEL_ID) != null) return
            val ch = NotificationChannel(
                CHANNEL_ID,
                CHANNEL_NAME,
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "设备互通后台服务"
                setShowBadge(false)
                enableLights(false)
                enableVibration(false)
            }
            nm.createNotificationChannel(ch)
        } catch (t: Throwable) {
            Log.w(TAG, "channel failed: ${t.message}")
        }
    }

    private fun buildNotification(text: String): Notification {
        val launch = packageManager.getLaunchIntentForPackage(packageName)
        val pi = if (launch != null) {
            PendingIntent.getActivity(
                this,
                0,
                launch,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        } else {
            null
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        builder
            .setContentTitle("綦桐组网")
            .setContentText(text)
            .setSmallIcon(android.R.drawable.stat_sys_upload_done)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
        if (pi != null) builder.setContentIntent(pi)
        return builder.build()
    }

    // -------------------------------------------------------------- 唤醒锁

    fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        try {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, WAKE_LOCK_TAG).apply {
                setReferenceCounted(false)
                acquire(12 * 60 * 60 * 1000L) // 上限 12 小时，到期由服务续期，防止泄漏
            }
        } catch (t: Throwable) {
            Log.w(TAG, "wakelock failed: ${t.message}")
        }
    }

    fun releaseWakeLock() {
        try {
            wakeLock?.let { if (it.isHeld) it.release() }
        } catch (_: Throwable) {
        }
        wakeLock = null
    }
}