package com.qitongshebeihulian.abc

import android.content.ComponentName
import android.content.Context
import android.graphics.drawable.Icon
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.util.Log

/**
 * 控制中心（下拉快捷开关）里的组网启停磁贴。
 *
 * 对应用户诉求：「控制中心写一个启停按钮」。
 *
 * 实现要点：
 * 1. Android 7.0(API 24)+ 才支持 TileService，本项目 minSdk 24 正好覆盖；
 * 2. Manifest 必须声明 BIND_QUICK_SETTINGS_TILE 权限 + QS_TILE intent-filter，
 *    否则系统不会把本服务识别为磁贴；
 * 3. onClick() 里直接启停前台服务——用户点击磁贴属于「用户交互」，
 *    在 Android 12+ 的后台 FGS 启动限制下属于合法豁免路径；
 * 4. onStartListening() 每次用户下拉通知栏都会触发，在这里同步真实状态，
 *    保证磁贴显示与服务实际运行状态一致（绝不显示假状态）。
 */
class MeshTileService : TileService() {

    companion object {
        private const val TAG = "QtMeshTile"

        /**
         * 请求系统刷新磁贴状态。
         *
         * 服务启停后必须调它，否则磁贴会停留在旧状态（用户看到「开着」其实已关）。
         * requestListeningState 会让系统回调本服务的 onStartListening。
         */
        fun requestUpdate(ctx: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
            try {
                val cn = ComponentName(ctx, MeshTileService::class.java)
                // 静态方法必须显式带类名，companion 内部无法直接调用外部类的静态成员。
                TileService.requestListeningState(ctx, cn)
            } catch (t: Throwable) {
                Log.w(TAG, "requestUpdate failed: ${t.message}")
            }
        }
    }

    override fun onStartListening() {
        super.onStartListening()
        syncTileState()
    }

    override fun onClick() {
        super.onClick()
        try {
            if (MeshForegroundService.running) {
                MeshForegroundService.stop(applicationContext)
            } else {
                MeshForegroundService.start(applicationContext)
            }
        } catch (t: Throwable) {
            Log.w(TAG, "onClick failed: ${t.message}")
        }
        // 服务启停是异步的，稍等一拍再同步，避免读到旧值。
        qsTile?.let { tile ->
            tile.state = if (MeshForegroundService.running) {
                Tile.STATE_ACTIVE
            } else {
                Tile.STATE_INACTIVE
            }
            tile.updateTile()
        }
        // 再延迟同步一次，覆盖服务启动慢的情况。
        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
            try {
                syncTileState()
            } catch (_: Throwable) {
            }
        }, 600)
    }

    /** 把真实运行状态同步到磁贴（活跃/未激活 + 文案）。 */
    private fun syncTileState() {
        val tile: Tile = qsTile ?: return
        try {
            val on = MeshForegroundService.running
            tile.state = if (on) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
            tile.label = if (on) "组网已开" else "组网已关"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                tile.subtitle = if (on) "点击停止" else "点击启动"
            }
            // 用系统内置图标，零资源依赖；开启态用双箭头，关闭态用手机图标。
            tile.icon = Icon.createWithResource(
                applicationContext,
                if (on) android.R.drawable.stat_sys_upload_done else android.R.drawable.stat_notify_sync_noanim,
            )
            tile.updateTile()
        } catch (t: Throwable) {
            Log.w(TAG, "syncTileState failed: ${t.message}")
        }
    }
}
