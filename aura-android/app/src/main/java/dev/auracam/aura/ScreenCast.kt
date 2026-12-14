package dev.auracam.aura

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.SystemClock
import android.util.Log
import android.view.Surface
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.io.ByteArrayOutputStream
import java.io.File
import kotlin.math.max
import kotlin.math.roundToInt

/** 画面キャストの状態。サーバーと画面の両方から見る */
object ScreenCast {
    data class State(val active: Boolean = false, val width: Int = 0, val height: Int = 0, val codec: String = "h264")

    private val _state = MutableStateFlow(State())
    val state: StateFlow<State> = _state.asStateFlow()

    /**
     * iPhone に送るフレーム (種類 VideoPacket.JPEG / H264, キーフレームか, データ)。
     * 送らなかったら false（JPEG なら次のフレームで、H.264 ならキーフレームからやり直す）
     */
    @Volatile var onFrame: ((Int, Boolean, ByteArray) -> Boolean)? = null

    /** 次のフレームをキーフレームにしたい（iPhone から要求された・送信が詰まった） */
    @Volatile internal var keyframeRequester: (() -> Unit)? = null

    fun requestKeyframe() {
        keyframeRequester?.invoke()
    }

    /** 送信の詰まり具合に合わせてビットレートを変える（H.264 のとき） */
    @Volatile internal var bitRateSetter: ((Int) -> Unit)? = null

    fun setBitRate(rate: Int) {
        bitRateSetter?.invoke(rate)
    }

    internal fun setState(s: State) {
        _state.value = s
    }

    fun start(context: Context, resultCode: Int, data: Intent) {
        val i = Intent(context, ScreenCastService::class.java)
            .putExtra(ScreenCastService.EXTRA_CODE, resultCode)
            .putExtra(ScreenCastService.EXTRA_DATA, data)
        context.startForegroundService(i)
    }

    fun stop(context: Context) {
        context.stopService(Intent(context, ScreenCastService::class.java))
    }
}

/**
 * MediaProjection で Aura の画面を取り、長辺 960px・約 10fps の JPEG にして ScreenCast.onFrame に渡す。
 * Android 14 以降は、foreground service（type=mediaProjection）を開始してから projection を取る必要がある。
 */
class ScreenCastService : Service() {
    companion object {
        const val EXTRA_CODE = "code"
        const val EXTRA_DATA = "data"
        private const val TAG = "ScreenCast"
        private const val CHANNEL = "cast"
        /** JPEG で送るとき（H.264 エンコーダが使えないとき） */
        private const val MAX_SIDE = 960
        private const val FRAME_INTERVAL_MS = 40L
        private const val H264_MAX_SIDE = 1280
        private const val H264_BIT_RATE = 6_000_000
    }

    private var projection: MediaProjection? = null
    private var display: VirtualDisplay? = null
    private var reader: ImageReader? = null
    private var thread: HandlerThread? = null
    private var lastFrame = 0L
    private var sampleSaved = false
    private var encoder: MediaCodec? = null
    private var encoderSurface: Surface? = null
    private var csd: ByteArray? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForeground(1, notification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
        val code = intent?.getIntExtra(EXTRA_CODE, Activity.RESULT_CANCELED) ?: Activity.RESULT_CANCELED
        @Suppress("DEPRECATION")
        val data = intent?.getParcelableExtra<Intent>(EXTRA_DATA)
        if (projection != null || data == null || code != Activity.RESULT_OK) {
            if (projection == null) stopSelf()
            return START_NOT_STICKY
        }
        runCatching { begin(code, data) }.onFailure {
            Log.e(TAG, "cast start failed", it)
            stopSelf()
        }
        return START_NOT_STICKY
    }

    private fun begin(code: Int, data: Intent) {
        val mpm = getSystemService(MediaProjectionManager::class.java)
        val p = mpm.getMediaProjection(code, data) ?: run { stopSelf(); return }
        projection = p
        val t = HandlerThread("cast").also { it.start() }
        thread = t
        val handler = Handler(t.looper)
        // Android 14：createVirtualDisplay の前にコールバック登録が必要
        p.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() {
                Log.i(TAG, "projection stopped")
                stopSelf()
            }

            override fun onCapturedContentResize(width: Int, height: Int) {
                Log.i(TAG, "captured content size ${width}x$height")
                handler.post { resize(width, height) }
            }
        }, handler)

        val m = resources.displayMetrics
        // まず H.264（ハードウェアエンコーダに VirtualDisplay を直結）、だめなら JPEG
        val h264 = runCatching { startEncoder(m.widthPixels, m.heightPixels, handler) }
            .onFailure { Log.w(TAG, "H.264 encoder unavailable, falling back to JPEG", it) }
            .getOrNull()
        if (h264 != null) {
            val (w, h, surface) = h264
            display = p.createVirtualDisplay(
                "AuraCamCast", w, h, m.densityDpi, DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                surface, null, handler,
            )
            Log.i(TAG, "cast started h264 ${w}x$h (display ${m.widthPixels}x${m.heightPixels})")
            ScreenCast.setState(ScreenCast.State(true, w, h, "h264"))
            return
        }
        val (w, h) = scaled(m.widthPixels, m.heightPixels)
        val r = newReader(w, h, handler)
        display = p.createVirtualDisplay(
            "AuraCamCast", w, h, m.densityDpi, DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
            r.surface, null, handler,
        )
        Log.i(TAG, "cast started jpeg ${w}x$h (display ${m.widthPixels}x${m.heightPixels})")
        ScreenCast.setState(ScreenCast.State(true, w, h, "jpeg"))
    }

    /** H.264 エンコーダを作り、VirtualDisplay を描かせる Surface を返す */
    private fun startEncoder(displayW: Int, displayH: Int, handler: Handler): Triple<Int, Int, Surface> {
        val s = minOf(1f, H264_MAX_SIDE.toFloat() / max(displayW, displayH))
        // エンコーダは 16 の倍数が無難
        val w = ((displayW * s).roundToInt() / 16 * 16).coerceAtLeast(16)
        val h = ((displayH * s).roundToInt() / 16 * 16).coerceAtLeast(16)
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, w, h).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, H264_BIT_RATE)
            setInteger(MediaFormat.KEY_FRAME_RATE, 30)
            // キーフレームは大きく、届くまで引っかかるので 4 秒ごと（足りなければ iPhone から要求される）
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 4)
            // 画面が止まっていても 100ms ごとにフレームを出す
            setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 100_000)
            setInteger(MediaFormat.KEY_PRIORITY, 0)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        }
        val c = AvcCodecs.create(encoder = true)
        c.setCallback(object : MediaCodec.Callback() {
            override fun onInputBufferAvailable(codec: MediaCodec, index: Int) = Unit

            override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
                try {
                    val buf = codec.getOutputBuffer(index) ?: return
                    val bytes = ByteArray(info.size)
                    buf.position(info.offset)
                    buf.get(bytes, 0, info.size)
                    if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) {
                        csd = bytes
                        return
                    }
                    val key = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
                    val au = if (key) (csd ?: ByteArray(0)) + bytes else bytes
                    val sink = ScreenCast.onFrame
                    if (sink != null && !sink(VideoPacket.H264, key, au)) requestSyncFrame()
                } catch (e: Exception) {
                    Log.w(TAG, "encoder output failed", e)
                } finally {
                    runCatching { codec.releaseOutputBuffer(index, false) }
                }
            }

            override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
                Log.e(TAG, "encoder error", e)
            }

            override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) = Unit
        }, handler)
        c.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        val surface = c.createInputSurface()
        c.start()
        encoder = c
        encoderSurface = surface
        ScreenCast.keyframeRequester = ::requestSyncFrame
        ScreenCast.bitRateSetter = { rate ->
            runCatching { encoder?.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, rate) }) }
        }
        return Triple(w, h, surface)
    }

    private var lastSyncRequest = 0L

    private fun requestSyncFrame() {
        val now = SystemClock.elapsedRealtime()
        if (now - lastSyncRequest < 300) return
        lastSyncRequest = now
        runCatching {
            encoder?.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) })
        }
    }

    /** 単一アプリ共有などで中身の大きさが変わったら、縦横比を合わせ直す */
    private fun resize(contentW: Int, contentH: Int) {
        // H.264 では大きさを固定（縦横比は画面と同じ）
        if (encoder != null) return
        val d = display ?: return
        val (w, h) = scaled(contentW, contentH)
        if (w == reader?.width && h == reader?.height) return
        val r = newReader(w, h, Handler(thread!!.looper))
        d.resize(w, h, resources.displayMetrics.densityDpi)
        d.surface = r.surface
        ScreenCast.setState(ScreenCast.State(true, w, h))
    }

    private fun newReader(w: Int, h: Int, handler: Handler): ImageReader {
        reader?.close()
        val r = ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 2)
        r.setOnImageAvailableListener({ onImage(it) }, handler)
        reader = r
        return r
    }

    private fun scaled(w: Int, h: Int): Pair<Int, Int> {
        val s = minOf(1f, MAX_SIDE.toFloat() / max(w, h))
        // エンコーダの都合で偶数に
        return ((w * s).roundToInt() / 2 * 2).coerceAtLeast(2) to ((h * s).roundToInt() / 2 * 2).coerceAtLeast(2)
    }

    private fun onImage(r: ImageReader) {
        val image = runCatching { r.acquireLatestImage() }.getOrNull() ?: return
        try {
            val now = SystemClock.elapsedRealtime()
            val sink = ScreenCast.onFrame
            if (now - lastFrame < FRAME_INTERVAL_MS || (sink == null && sampleSaved)) return
            val plane = image.planes[0]
            val rowPixels = plane.rowStride / plane.pixelStride
            val full = Bitmap.createBitmap(rowPixels, image.height, Bitmap.Config.ARGB_8888)
            full.copyPixelsFromBuffer(plane.buffer)
            val bmp = if (rowPixels == image.width) full else Bitmap.createBitmap(full, 0, 0, image.width, image.height)
            val out = ByteArrayOutputStream()
            bmp.compress(Bitmap.CompressFormat.JPEG, 70, out)
            val jpeg = out.toByteArray()
            if (!sampleSaved) {
                // 何が映るかの確認用に 1 枚だけ保存（adb で取り出せる）
                sampleSaved = true
                runCatching { File(cacheDir, "cast_sample.jpg").writeBytes(jpeg) }
            }
            if (sink?.invoke(VideoPacket.JPEG, true, jpeg) == true) lastFrame = now
        } finally {
            image.close()
        }
    }

    private fun notification(): Notification {
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CHANNEL, "画面共有", NotificationManager.IMPORTANCE_LOW))
        return Notification.Builder(this, CHANNEL)
            .setContentTitle("iPhone に画面を共有中")
            .setSmallIcon(android.R.drawable.ic_menu_share)
            .setOngoing(true)
            .build()
    }

    override fun onDestroy() {
        runCatching { display?.release() }
        runCatching { reader?.close() }
        ScreenCast.keyframeRequester = null
        encoder?.let { c ->
            runCatching { c.stop() }
            runCatching { c.release() }
        }
        runCatching { encoderSurface?.release() }
        encoder = null
        encoderSurface = null
        runCatching { projection?.stop() }
        thread?.quitSafely()
        display = null
        reader = null
        projection = null
        ScreenCast.setState(ScreenCast.State())
        Log.i(TAG, "cast stopped")
        super.onDestroy()
    }
}
