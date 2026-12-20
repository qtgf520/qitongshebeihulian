package com.qitongshebeihulian.abc

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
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

        /** 极简状态栏渠道 ID（IMPORTANCE_MIN，只在顶部亮图标不占位）。 */
        const val CHANNEL_ID = "qtlink_mesh_min"

        /** 旧渠道 ID（v1.2.0 及更早使用，保留供权限审计读取用户设置）。 */
        const val CHANNEL_ID_LEGACY = "qtlink_mesh"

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

        /**
         * 构建常驻通知（静态方法，服务本体 / TileService / MainActivity 共用一套）。
         *
         * 对应用户诉求「像 WiFi 图标那样在通知栏顶部显示，不用只看到它亮着就行」：
         * - setSilent(true) + setOnlyAlertOnce + setShowWhen(false)：绝不发声/震动/显示时间戳；
         * - IMPORTANCE_MIN 渠道 + PRIORITY_MIN：只在状态栏常亮一个小图标，不占通知栏空间；
         * - setForegroundServiceBehavior(IMMEDIATE)：Android 12+ 立即显示，
         *   避免通知延迟 10 秒才出现导致用户以为「没在跑」；
         * - 小图标用系统内置图标，无自定义资源依赖，任何机型都能渲染。
         */
        fun buildNotification(ctx: Context, text: String): Notification {
            val launch = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName)
            val pi = if (launch != null) {
                PendingIntent.getActivity(
                    ctx,
                    0,
                    launch,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
            } else {
                null
            }
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(ctx, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(ctx)
            }
            builder
                .setContentTitle("綦桐组网")
                .setContentText(text)
                .setSmallIcon(android.R.drawable.stat_sys_upload_done)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setPriority(Notification.PRIORITY_MIN)
                .setVisibility(Notification.VISIBILITY_SECRET)
                .setCategory(Notification.CATEGORY_SERVICE)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
            }
            // 平台 Notification.Builder 无 setSilent()（那是 androidx 的 Compat 方法）。
            // IMPORTANCE_MIN 渠道本身已静音，这里统一清掉声音/震动默认值兜底。
            @Suppress("DEPRECATION")
            builder.setDefaults(0)
            if (pi != null) builder.setContentIntent(pi)
            return builder.build()
        }

        /** 刷新通知文案（服务未跑时静默忽略，绝不抛异常）。 */
        fun updateText(ctx: Context, text: String) {
            if (!running) return
            try {
                val nm = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                nm.notify(NOTIF_ID, buildNotification(ctx, text))
            } catch (_: Throwable) {
            }
        }
        /**
         * v1.10.0 新增：共享网络期间的「必持锁」标志。
         *
         * 与 [wakeLockEnabled] 的区别（两者是「或」关系，任一为真就持锁）：
         * - wakeLockEnabled  ：用户在设置里手动开的「极致保活」，长期有效；
         * - shareLockRequired：正在给对端共享网络时由 Dart 侧动态置位。
         *
         * 为什么共享网络必须持锁：屏幕一关 CPU 进 Doze，Dart 侧 Timer 全停，
         * 代理端口虽然还在监听但心跳/发现停摆，对端 12s 后判本机离线，
         * 用户看到的就是「黑屏=掉线」。只在我们自己的功能依赖网络时持锁，
         * 不做无脑常持，避免白白耗电。
         */
        @Volatile
        var shareLockRequired = false
            private set

        /**
         * 是否需要持锁（v1.11.0 升级）：
         * - 前台服务在跑（[running]）就默认持 PARTIAL_WAKE_LOCK：
         *   用户开了「服务中」就等于要求常驻在线，黑屏/后台时 CPU 若进 Doze，
         *   Dart 侧 4s/6s/15s/45s 定时器全停、心跳断发，对端 12s 判离线
         *   ——这是用户反馈「后台不显示在线」的根治点。
         * - wakeLockEnabled：用户在设置里手动开的「极致保活」，长期有效；
         * - shareLockRequired：正在给对端共享网络时由 Dart 侧动态置位。
         * 三者任一为真就持锁；全部为假才释放（省电）。
         */
        val needWakeLock: Boolean
            get() = running || wakeLockEnabled || shareLockRequired

        /** 当前存活的服务实例指针（供静态方法直接操作锁，避免再发一次 start 命令）。 */
        @Volatile
        private var instance: MeshForegroundService? = null

        /**
         * Dart 侧设置「当前是否在共享网络」，并立即同步锁状态。
         *
         * 幂等：值没变时直接返回，避免高频调用反复 acquire/release。
         */
        /**
         * v1.11.0：UI 引擎退出后由服务接管组网。
         *
         * 场景：用户划掉 App 任务（Activity onDestroy → FlutterEngine 销毁 → UI isolate 消失），
         * 但前台服务仍在跑。此时不拉起后台引擎，组网就彻底断了 —— 这正是
         * 「后台不显示在线」的真实根因之一（不只是唤醒锁）。
         *
         * 仅在服务活着且当前无 UI 引擎时生效；幂等。
         */
        fun ensureBackgroundEngine(ctx: Context) {
            try {
                if (MeshBackgroundEngine.uiActive) return
                val inst = instance ?: return
                if (inst.bgEngine == null) {
                    inst.bgEngine = MeshBackgroundEngine(ctx.applicationContext)
                }
                inst.bgEngine?.start()
            } catch (t: Throwable) {
                Log.w(TAG, "ensureBackgroundEngine failed: ${t.message}")
            }
        }

        fun setShareLockRequired(ctx: Context, required: Boolean) {
            if (shareLockRequired == required) return
            shareLockRequired = required
            Log.i(TAG, "shareLockRequired=$required -> needWakeLock=$needWakeLock")
            // 服务没跑起来时只记标志，等 start() 后由 onStartCommand 统一持锁。
            if (!running) return
            val inst = instance ?: return
            if (needWakeLock) inst.acquireWakeLock() else inst.releaseWakeLock()
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null
    /** v1.11.0：headless 后台组网引擎（独立 FlutterEngine，跑 meshBackgroundMain）。 */
    private var bgEngine: MeshBackgroundEngine? = null
    /** v1.11.0：唤醒锁续期 handler，12h 安全上限前 10 分钟自动续。 */
    private val wakeRenewHandler = Handler(Looper.getMainLooper())
    private val wakeRenewRunnable = object : Runnable {
        override fun run() {
            if (running && needWakeLock) {
                Log.i(TAG, "wakeLock renew: re-acquire before 12h cap")
                acquireWakeLock()
                wakeRenewHandler.postDelayed(this, 11 * 60 * 60 * 1000L)
            }
        }
    }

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
                MeshTileService.requestUpdate(applicationContext)
                return START_NOT_STICKY
            }
            else -> {
                // Android 12+ 起 startForeground 必须在极短时间内调用，
                // 且前台服务类型要与 manifest 声明一致（connectedDevice 已声明）。
                startForeground(NOTIF_ID, buildNotification(applicationContext, "组网服务运行中"))
                running = true
                instance = this
                // v1.11.0：持锁判定升级为「前台服务在跑 || 手动保活 || 正在共享网络」。
                // 只要前台服务在跑就默认持 PARTIAL_WAKE_LOCK，根治「后台/黑屏不在线」。
                if (needWakeLock) acquireWakeLock() else releaseWakeLock()
                // 12h 安全上限前 10 分钟自动续期，避免长时间在线后锁静默释放。
                if (needWakeLock) {
                    wakeRenewHandler.postDelayed(wakeRenewRunnable, 11 * 60 * 60 * 1000L)
                }
                // v1.11.0：拉起 headless 后台组网引擎（幂等，重复调用直接返回）。
                // 仅当 UI 引擎不在前台时启动，避免双 isolate 并存。
                if (!MeshBackgroundEngine.uiActive) {
                    if (bgEngine == null) {
                        bgEngine = MeshBackgroundEngine(applicationContext)
                    }
                    bgEngine?.start()
                }
                MeshTileService.requestUpdate(applicationContext)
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
        wakeRenewHandler.removeCallbacks(wakeRenewRunnable)
        // v1.11.0：释放 headless 后台引擎，避免 Dart isolate 泄漏。
        bgEngine?.stop()
        bgEngine = null
        running = false
        // v1.10.0：清实例指针，避免静态方法操作到已销毁的服务。
        if (instance === this) instance = null
        MeshTileService.requestUpdate(applicationContext)
        super.onDestroy()
    }

    // ---------------------------------------------------------------- 通知

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

            // IMPORTANCE_MIN：不响铃、不弹横幅、不进锁屏，只在状态栏永恒亮一个图标。
            if (nm.getNotificationChannel(CHANNEL_ID) == null) {
                val ch = NotificationChannel(
                    CHANNEL_ID,
                    CHANNEL_NAME,
                    NotificationManager.IMPORTANCE_MIN,
                ).apply {
                    description = "只在状态栏显示组网运行图标"
                    setShowBadge(false)
                    enableLights(false)
                    enableVibration(false)
                    setSound(null, null)
                    lockscreenVisibility = Notification.VISIBILITY_SECRET
                }
                nm.createNotificationChannel(ch)
            }
        } catch (t: Throwable) {
            Log.w(TAG, "channel failed: ${t.message}")
        }
    }

    // -------------------------------------------------------------- 唤醒锁

    fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        try {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, WAKE_LOCK_TAG).apply {
                setReferenceCounted(false)
                // v1.11.0：先持 12h 安全上限防泄漏；到点前由服务侧续期。
                acquire(12 * 60 * 60 * 1000L)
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