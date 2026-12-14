package dev.auracam.aura

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Shader
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.PixelCopy
import android.view.View
import android.view.Window
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.window.DialogWindowProvider
import kotlinx.coroutines.flow.MutableStateFlow
import java.io.File
import kotlin.random.Random

/**
 * README 用のスクリーンショットを撮るためのデモモード（debug ビルドのみ）。
 * 本物の写真・端末名・アドレスは出さず、コードで描いたサンプル画像を使う。サーバーも起動しない。
 *
 *   adb shell am start -S -n dev.auracam.aura/.MainActivity --ez demo true
 *   adb shell am broadcast -a dev.auracam.aura.DEMO --es scene viewer     # 場面を切り替える
 *   adb shell am broadcast -a dev.auracam.aura.DEMO --es capture grid     # files/demo/grid.png に保存
 *
 * 場面：main / select / viewer / iphone / iphoneViewer / devices
 */
object Demo {
    const val ACTION = "dev.auracam.aura.DEMO"
    private const val TAG = "Demo"

    var enabled = false
        private set

    val scene = MutableStateFlow("main")

    val peer = PeerInfo(name = "iPhone", address = "192.0.2.10", cameraReady = true)

    val camera = CameraState(
        caps = CameraCaps(
            lenses = listOf(0.5, 1.0, 2.0, 4.0), zoomMin = 0.5, zoomMax = 15.0,
            isoMin = 32f, isoMax = 3200f, shutterMin = 1.0 / 8000, shutterMax = 1.0,
            manualExposure = true, manualFocus = true, customWhiteBalance = true, flash = true,
        ),
        zoom = 1.0,
    )

    val devices = listOf(
        PairedDevice(token = "demo-1", name = "iPhone", addedAt = 1_765_000_000_000, lastSeenAt = 1_765_700_000_000),
        PairedDevice(token = "demo-2", name = "iPad", addedAt = 1_765_100_000_000, lastSeenAt = 1_765_600_000_000),
    )

    val preview by lazy { scenery(7, 1600, 1200) }

    /** 起動の Intent にデモの指定があれば有効にする（debug ビルドのときだけ） */
    fun setUp(activity: Activity) {
        val debuggable = activity.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0
        enabled = debuggable && activity.intent.getBooleanExtra("demo", false)
    }

    /** 場面の切り替えと撮影を adb から受ける。デモのときだけ登録する */
    fun register(activity: Activity): BroadcastReceiver? {
        if (!enabled) return null
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                intent.getStringExtra("scene")?.let { scene.value = it }
                intent.getStringExtra("capture")?.let { capture(activity, it) }
            }
        }
        activity.registerReceiver(receiver, IntentFilter(ACTION), Context.RECEIVER_EXPORTED)
        return receiver
    }

    // ------------------------------------------------------------ サンプル画像

    /** 空・山・湖の風景をコードで描く。seed ごとに色と形が変わる */
    fun scenery(seed: Int, w: Int, h: Int): Bitmap {
        val rnd = Random(seed * 7919 + 13)
        val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)
        val hue = (seed * 47f) % 360f
        val sky1 = Color.HSVToColor(floatArrayOf(hue, 0.55f, 0.95f))
        val sky2 = Color.HSVToColor(floatArrayOf((hue + 40f) % 360f, 0.35f, 1f))
        val p = Paint(Paint.ANTI_ALIAS_FLAG)
        val horizon = h * (0.55f + rnd.nextFloat() * 0.1f)
        p.shader = LinearGradient(0f, 0f, 0f, horizon, sky1, sky2, Shader.TileMode.CLAMP)
        c.drawRect(0f, 0f, w.toFloat(), horizon, p)
        p.shader = null

        // 太陽
        p.color = Color.argb(230, 255, 240, 200)
        c.drawCircle(w * (0.2f + rnd.nextFloat() * 0.6f), horizon * (0.25f + rnd.nextFloat() * 0.35f), minOf(w, h) * 0.07f, p)

        // 山（奥から手前へ、だんだん暗く）
        for (layer in 0 until 3) {
            val v = 0.55f - layer * 0.15f
            p.color = Color.HSVToColor(floatArrayOf((hue + 180f + layer * 10f) % 360f, 0.35f, v))
            val path = Path().apply {
                moveTo(0f, horizon)
                var x = 0f
                val base = horizon - h * (0.08f + 0.06f * (2 - layer))
                while (x <= w) {
                    lineTo(x, base - rnd.nextFloat() * h * 0.12f)
                    x += w / (4f + rnd.nextInt(4))
                }
                lineTo(w.toFloat(), horizon)
                close()
            }
            c.drawPath(path, p)
        }

        // 湖
        p.shader = LinearGradient(0f, horizon, 0f, h.toFloat(), sky2, Color.HSVToColor(floatArrayOf(hue, 0.6f, 0.45f)), Shader.TileMode.CLAMP)
        c.drawRect(0f, horizon, w.toFloat(), h.toFloat(), p)
        p.shader = null
        p.color = Color.argb(60, 255, 255, 255)
        repeat(6) {
            val y = horizon + (h - horizon) * rnd.nextFloat()
            val x = w * rnd.nextFloat()
            c.drawRect(x, y, x + w * (0.05f + rnd.nextFloat() * 0.15f), y + h * 0.004f, p)
        }
        return bmp
    }

    /** 「Aura の写真」用のサンプル。縦と横を混ぜてアプリの cache に JPEG で置く */
    fun galleryItems(context: Context): List<GalleryItem> {
        val dir = File(context.cacheDir, "demo").apply { mkdirs() }
        return (0 until 14).map { i ->
            val f = File(dir, "aura_$i.jpg")
            if (!f.exists()) {
                val bmp = if (i % 3 == 1) scenery(i, 900, 1200) else scenery(i, 1200, 900)
                f.outputStream().use { bmp.compress(Bitmap.CompressFormat.JPEG, 88, it) }
            }
            GalleryItem(android.net.Uri.fromFile(f), "IMG_%04d.jpg".format(2100 - i), 1_765_700_000L - i * 3600L)
        }
    }

    /** 「iPhone の写真」用のサンプル（サムネイルと全画面用） */
    fun libraryItem(i: Int, big: Boolean): Bitmap =
        if (big) (if (i % 4 == 2) scenery(100 + i, 900, 1200) else scenery(100 + i, 1200, 900))
        else scenery(100 + i, 300, 300)

    // ------------------------------------------------------------ 撮影

    /** 開いている画面（ダイアログを含む）を、アプリの描画だけで 1 枚の画像にする */
    private val windows = mutableListOf<Window>()

    @Composable
    fun TrackDialogWindow() {
        if (!enabled) return
        val view = LocalView.current
        DisposableEffect(view) {
            var v: Any? = view
            var w: Window? = null
            while (v != null) {
                if (v is DialogWindowProvider) { w = v.window; break }
                v = (v as? View)?.parent
            }
            w?.let { windows += it }
            onDispose { w?.let { windows -= it } }
        }
    }

    private fun capture(activity: Activity, name: String) {
        val main = Handler(Looper.getMainLooper())
        val all = listOf(activity.window) + windows.toList()
        val shots = arrayOfNulls<Bitmap>(all.size)
        var left = all.size
        all.forEachIndexed { i, w ->
            val d = w.decorView
            if (d.width == 0 || d.height == 0) {
                if (--left == 0) save(activity, name, all, shots)
                return@forEachIndexed
            }
            val bmp = Bitmap.createBitmap(d.width, d.height, Bitmap.Config.ARGB_8888)
            PixelCopy.request(w, bmp, { r ->
                if (r == PixelCopy.SUCCESS) shots[i] = bmp else Log.w(TAG, "PixelCopy failed $r")
                if (--left == 0) save(activity, name, all, shots)
            }, main)
        }
    }

    private fun save(activity: Activity, name: String, all: List<Window>, shots: Array<Bitmap?>) {
        val base = shots[0] ?: return
        val out = base.copy(Bitmap.Config.ARGB_8888, true)
        val c = Canvas(out)
        val origin = IntArray(2).also { all[0].decorView.getLocationOnScreen(it) }
        for (i in 1 until all.size) {
            val s = shots[i] ?: continue
            c.drawColor(Color.argb(140, 0, 0, 0))
            val at = IntArray(2).also { all[i].decorView.getLocationOnScreen(it) }
            c.drawBitmap(s, (at[0] - origin[0]).toFloat(), (at[1] - origin[1]).toFloat(), null)
        }
        val dir = File(activity.filesDir, "demo").apply { mkdirs() }
        File(dir, "$name.png").outputStream().use { out.compress(Bitmap.CompressFormat.PNG, 100, it) }
        Log.i(TAG, "saved $name.png ${out.width}x${out.height}")
    }
}
