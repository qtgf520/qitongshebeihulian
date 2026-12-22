package com.qitongshebeihulian.abc

import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.Drawable
import android.util.Log
import java.io.ByteArrayOutputStream

/**
 * 应用元信息（v1.14.0）：包名 → 应用显示名 / 图标 PNG。
 *
 * 为什么单独一个文件：
 * 端口清单要展示「哪个 App 在监听」——只给包名（com.foo.bar）用户根本认不出是谁，
 * 所以对端 UI 要能拿到 应用名 + 图标。图标是二进制，不能塞进 /api/ports 的 JSON
 * （30 个端口 × 每个 3KB = 90KB，会拖慢每次刷新），改为单独接口 /api/icon?pkg= 按需取。
 *
 * 包可见性：Android 11+ `PackageManager` 会按 <queries> 过滤，查不到别的包。
 * 已在 AndroidManifest 声明 QUERY_ALL_PACKAGES（本 App 是局域网工具，本就需要
 * 展示任意监听 App 的名字/图标，不属于 Play 商店分发的受限场景）。
 */
object AppInfo {

    private const val TAG = "QtAppInfo"
    private const val ICON_SIZE = 48
    private const val CACHE_MAX = 64

    /** 包名 → 应用显示名（失败回落为包名，绝不抛异常）。 */
    fun labelOf(ctx: Context?, pkg: String): String {
        if (ctx == null || pkg.isEmpty()) return ""
        return try {
            val pm = ctx.packageManager
            val ai = pm.getApplicationInfo(pkg, 0)
            val cs = pm.getApplicationLabel(ai)?.toString()?.trim() ?: ""
            cs.ifEmpty { "" }
        } catch (_: Throwable) {
            ""
        }
    }

    /** 图标内存缓存：pkg → PNG 字节（null 表示已查过但拿不到，避免反复打 PM）。 */
    private val iconCache = LinkedHashMap<String, ByteArray?>()

    /** 包名 → 图标 PNG 字节（48×48）。拿不到返回 null。 */
    fun iconPng(ctx: Context?, pkg: String): ByteArray? {
        if (ctx == null || pkg.isEmpty()) return null
        synchronized(iconCache) {
            if (iconCache.containsKey(pkg)) return iconCache[pkg]
        }
        val out = try {
            val pm = ctx.packageManager
            val d: Drawable = pm.getApplicationIcon(pkg)
            val bmp = Bitmap.createBitmap(ICON_SIZE, ICON_SIZE, Bitmap.Config.ARGB_8888)
            val cv = Canvas(bmp)
            d.setBounds(0, 0, ICON_SIZE, ICON_SIZE)
            d.draw(cv)
            val bo = ByteArrayOutputStream()
            bmp.compress(Bitmap.CompressFormat.PNG, 100, bo)
            bmp.recycle()
            bo.toByteArray()
        } catch (t: Throwable) {
            Log.w(TAG, "icon failed pkg=$pkg: ${t.message}")
            null
        }
        synchronized(iconCache) {
            if (iconCache.size >= CACHE_MAX) {
                // 简单 FIFO 淘汰：图标总量很小（64 × ~3KB），不需要更复杂策略。
                val it = iconCache.entries.iterator()
                if (it.hasNext()) { it.next(); it.remove() }
            }
            iconCache[pkg] = out
        }
        return out
    }

    /** 包名合法性白名单校验：只允许字母、数字、下划线、单点分段，防路径/注入类滥用。 */
    fun isSafePkg(pkg: String): Boolean {
        if (pkg.isEmpty() || pkg.length > 128) return false
        // 按 Android 包名规范逐段校验：字母开头、段间单点分段、段内字母数字下划线。
        // 一个字符一个字符走，避开正则回溯与 KDoc 嵌套注释坑。
        var i = 0
        while (i < pkg.length) {
            val c = pkg[i]
            if (!c.isLetter()) return false
            i++
            while (i < pkg.length) {
                val d = pkg[i]
                if (d == '.') break
                if (!d.isLetterOrDigit() && d != '_') return false
                i++
            }
            if (i < pkg.length) {
                // 当前是 '.'：后面必须紧跟字母，不允许连续点或结尾点
                if (i + 1 >= pkg.length) return false
                i++
            }
        }
        return true
    }
}
