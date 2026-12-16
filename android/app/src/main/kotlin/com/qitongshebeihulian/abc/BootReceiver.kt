package com.qitongshebeihulian.abc

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

/**
 * 开机自启接收器。
 *
 * 设计理由：
 * - 不无条件自启。用户若不需要，每次开机拉起后台服务是骚扰也是耗电；
 * - 开关状态存在 SharedPreferences（由 Flutter 侧写入），此处只读判断；
 * - 自启只拉起前台服务，不弹界面（Activity 由用户点击图标才开），
 *   符合 Android 10+ 后台启动 Activity 的限制，也不会打断用户。
 */
class BootReceiver : BroadcastReceiver() {

    companion object {
        private const val TAG = "QtBootReceiver"
        const val PREFS = "qtlink_prefs"
        const val KEY_AUTO_START = "auto_start_on_boot"
    }

    override fun onReceive(context: Context?, intent: Intent?) {
        val ctx = context ?: return
        val action = intent?.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED &&
            action != "android.intent.action.QUICKBOOT_POWERON" &&
            action != Intent.ACTION_LOCKED_BOOT_COMPLETED
        ) {
            return
        }
        try {
            val sp = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            if (!sp.getBoolean(KEY_AUTO_START, false)) {
                Log.i(TAG, "auto start disabled, skip")
                return
            }
            if (sp.getBoolean("foreground_service_enabled", true)) {
                MeshForegroundService.start(ctx)
                Log.i(TAG, "foreground service started on boot")
            }
        } catch (t: Throwable) {
            Log.w(TAG, "boot start failed: ${t.message}")
        }
    }
}