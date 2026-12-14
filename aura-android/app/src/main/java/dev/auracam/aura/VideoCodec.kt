package dev.auracam.aura

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import android.view.Surface
import java.nio.ByteBuffer
import java.util.ArrayDeque

/** WebSocket の映像バイナリフレーム：[種類 1B][フラグ 1B][送信時刻 epoch ms 8B][ペイロード] */
object VideoPacket {
    const val JPEG = 0
    const val H264 = 1

    class Parsed(val type: Int, val keyframe: Boolean, val sentAt: Long, val payload: ByteArray)

    fun make(type: Int, keyframe: Boolean, payload: ByteArray, offset: Int = 0, length: Int = payload.size): ByteArray {
        val out = ByteArray(10 + length)
        out[0] = type.toByte()
        out[1] = if (keyframe) 1 else 0
        var ts = System.currentTimeMillis()
        for (i in 9 downTo 2) {
            out[i] = (ts and 0xFF).toByte()
            ts = ts shr 8
        }
        System.arraycopy(payload, offset, out, 10, length)
        return out
    }

    fun parse(d: ByteArray): Parsed? {
        if (d.size <= 10) return null
        var ts = 0L
        for (i in 2 until 10) ts = (ts shl 8) or (d[i].toLong() and 0xFF)
        return Parsed(d[0].toInt(), d[1].toInt() and 1 == 1, ts, d.copyOfRange(10, d.size))
    }

    /** Annex-B のスタートコードで区切った NAL（スタートコードなし） */
    fun nalUnits(d: ByteArray): List<ByteArray> {
        val units = ArrayList<ByteArray>()
        var start = -1
        var i = 0
        while (i + 2 < d.size) {
            if (d[i].toInt() == 0 && d[i + 1].toInt() == 0 && d[i + 2].toInt() == 1) {
                if (start >= 0) {
                    var end = i
                    if (end > start && d[end - 1].toInt() == 0) end--
                    units += d.copyOfRange(start, end)
                }
                i += 3
                start = i
            } else {
                i++
            }
        }
        if (start in 0 until d.size) units += d.copyOfRange(start, d.size)
        return units
    }
}

/** ハードウェアの AVC コーデックを選ぶ（ソフトウェアしかなければ null → 既定のものを使う） */
object AvcCodecs {
    fun hardware(encoder: Boolean): String? {
        val list = android.media.MediaCodecList(android.media.MediaCodecList.REGULAR_CODECS)
        return list.codecInfos.firstOrNull { info ->
            info.isEncoder == encoder && !info.name.endsWith(".secure") &&
                info.supportedTypes.any { it.equals(MediaFormat.MIMETYPE_VIDEO_AVC, ignoreCase = true) } &&
                (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || (info.isHardwareAccelerated && !info.isSoftwareOnly))
        }?.name
    }

    fun create(encoder: Boolean): MediaCodec {
        val name = hardware(encoder)
        val c = when {
            name != null -> MediaCodec.createByCodecName(name)
            encoder -> MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            else -> MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        }
        val hw = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) c.codecInfo.isHardwareAccelerated.toString() else "?"
        Log.i("Codec", "${if (encoder) "encoder" else "decoder"}: ${c.name} hardware=$hw")
        return c
    }
}

/** 受信した映像の fps と遅延（送信時刻との差）を数える */
class VideoStats(private val label: String) {
    private var count = 0
    private var latencySum = 0L
    private var windowStart = SystemClock.elapsedRealtime()
    var fps = 0.0
        private set
    var latencyMs = 0.0
        private set

    /** 1 秒ごとに true（表示の更新とログ） */
    fun record(sentAt: Long): Boolean {
        count++
        latencySum += System.currentTimeMillis() - sentAt
        val now = SystemClock.elapsedRealtime()
        if (now - windowStart < 1000) return false
        fps = count * 1000.0 / (now - windowStart)
        latencyMs = latencySum.toDouble() / count
        Log.i("VideoStats", "%s: %.1f fps, %.0f ms".format(label, fps, latencyMs))
        count = 0
        latencySum = 0
        windowStart = now
        return true
    }

    fun text(): String = "%.0f fps / %.0f ms".format(fps, latencyMs)
}

/**
 * iPhone のカメラ映像（H.264 Annex-B）を MediaCodec でデコードして Surface に直接描く。
 * Surface ができてから最初のキーフレーム（SPS/PPS 付き）で初期化する。
 *
 * 受信の揺れ（Wi-Fi・キーフレーム）をそのまま見せないよう、小さなジッタバッファで等間隔に表示する：
 * 送信時刻 + （最近いちばん早く届いたときの遅れ）+ BUFFER_MS の時刻に描く。
 */
class H264Decoder(
    /** キーフレームが欲しい（未初期化・エラー後） */
    private val onNeedKeyframe: () -> Unit,
    /** デコーダが使えない → JPEG に戻してもらう */
    private val onFailed: () -> Unit,
) {
    private val thread = HandlerThread("h264dec").also { it.start() }
    private val handler = Handler(thread.looper)
    private var surface: Surface? = null
    private var codec: MediaCodec? = null
    private class Input(val au: ByteArray, val sentAt: Long)
    private val pending = ArrayDeque<Input>()
    /** デコード済みで表示待ちの出力（バッファ番号, 表示する時刻 elapsedRealtime ms） */
    private val waiting = ArrayDeque<Pair<Int, Long>>()
    private val delays = ArrayDeque<Long>()
    private val queuedAt = HashMap<Long, Long>()
    private val freeInputs = ArrayDeque<Int>()
    private var lastKeyRequest = 0L
    private var failures = 0
    private var lastOutAt = 0L

    fun setSurface(s: Surface?) = handler.post {
        if (s === surface) return@post
        release()
        surface = s
        if (s != null) requestKeyframe()
    }

    /** 解像度が変わる・ストリームが始め直しになる */
    fun reset() = handler.post {
        release()
        requestKeyframe()
    }

    fun feed(au: ByteArray, keyframe: Boolean, sentAt: Long) = handler.post {
        recordDelay(System.currentTimeMillis() - sentAt)
        if (codec == null) {
            if (!keyframe || surface == null) {
                requestKeyframe()
                return@post
            }
            if (!start(au)) return@post
        }
        // 詰まっているときは古いものから捨てる（遅れを溜めない）
        if (pending.size > 4) {
            pending.clear()
            requestKeyframe()
            if (!keyframe) return@post
        }
        pending.addLast(Input(au, sentAt))
        pump()
    }

    private fun start(keyframe: ByteArray): Boolean {
        val nals = VideoPacket.nalUnits(keyframe)
        val sps = nals.firstOrNull { it.isNotEmpty() && it[0].toInt() and 0x1F == 7 }
        val pps = nals.firstOrNull { it.isNotEmpty() && it[0].toInt() and 0x1F == 8 }
        if (sps == null || pps == null) {
            requestKeyframe()
            return false
        }
        val startCode = byteArrayOf(0, 0, 0, 1)
        return try {
            val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, 1920, 1920).apply {
                setByteBuffer("csd-0", ByteBuffer.wrap(startCode + sps))
                setByteBuffer("csd-1", ByteBuffer.wrap(startCode + pps))
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                setInteger(MediaFormat.KEY_PRIORITY, 0)
                // Qualcomm のデコーダは既定だと最大 19 フレーム溜めてから出す（実測 約 190ms 遅れ）。
                // B フレームは使っていないので、デコード順にすぐ出させる
                setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
                setInteger("vendor.qti-ext-dec-picture-order.enable", 1)
            }
            val c = AvcCodecs.create(encoder = false)
            Log.i("Codec", "screen-share encoder will use: ${AvcCodecs.hardware(encoder = true) ?: "default (software?)"}")
            c.setCallback(object : MediaCodec.Callback() {
                override fun onInputBufferAvailable(codec: MediaCodec, index: Int) {
                    if (codec !== this@H264Decoder.codec) return
                    freeInputs.addLast(index)
                    pump()
                }

                override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
                    if (codec !== this@H264Decoder.codec) return
                    val now = SystemClock.elapsedRealtime()
                    val sentAt = info.presentationTimeUs / 1000
                    // カクつき調査用：デコードに入れてから出るまでの時間
                    val inToOut = queuedAt.remove(info.presentationTimeUs)?.let { now - it } ?: -1
                    // 表示する時刻：送信時刻を受信側の時計に直し、BUFFER_MS 遅らせる
                    val target = now + (sentAt + minDelay() + BUFFER_MS - System.currentTimeMillis())
                    Log.i("DecodeTrace", "inToOut=$inToOut hold=${target - now} waiting=${waiting.size}")
                    waiting.addLast(index to target)
                    // 溜まりすぎ（回線が急に詰まって一気に届いた）は古いものを捨てる
                    while (waiting.size > MAX_WAITING) {
                        runCatching { codec.releaseOutputBuffer(waiting.removeFirst().first, false) }
                    }
                    scheduleRender()
                }

                override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
                    Log.w(TAG, "decoder error", e)
                    if (codec === this@H264Decoder.codec) handler.post { fail() }
                }

                override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {
                    Log.i(TAG, "decoder output $format")
                }
            }, handler)
            c.configure(format, surface, null, 0)
            c.start()
            codec = c
            failures = 0
            Log.i(TAG, "decoder started")
            true
        } catch (e: Exception) {
            Log.e(TAG, "decoder start failed", e)
            fail()
            false
        }
    }

    private fun recordDelay(d: Long) {
        delays.addLast(d)
        while (delays.size > 90) delays.removeFirst()
    }

    /** 最近 約 3 秒で いちばん早く届いたときの遅れ（時計のずれ + 最短の通信時間） */
    private fun minDelay(): Long = delays.minOrNull() ?: 0

    private val renderNext = Runnable { renderDue() }

    private fun scheduleRender() {
        handler.removeCallbacks(renderNext)
        val next = waiting.firstOrNull() ?: return
        val wait = next.second - SystemClock.elapsedRealtime()
        if (wait <= 0) renderDue() else handler.postDelayed(renderNext, wait)
    }

    /** 表示時刻が来たものを描く。同時に複数来ていたら最後の 1 枚だけ描いて残りは捨てる */
    private fun renderDue() {
        val c = codec ?: return
        val now = SystemClock.elapsedRealtime()
        while (waiting.isNotEmpty() && waiting.first().second <= now) {
            val (index, _) = waiting.removeFirst()
            val last = waiting.firstOrNull()?.let { it.second > now } ?: true
            runCatching { c.releaseOutputBuffer(index, last) }
            if (last) {
                if (lastOutAt > 0) Log.i("RenderTrace", "gap=${now - lastOutAt}")
                lastOutAt = now
            }
        }
        scheduleRender()
    }

    private fun pump() {
        val c = codec ?: return
        while (freeInputs.isNotEmpty() && pending.isNotEmpty()) {
            val index = freeInputs.removeFirst()
            val input = pending.removeFirst()
            val au = input.au
            try {
                val buf = c.getInputBuffer(index) ?: continue
                buf.clear()
                buf.put(au)
                // 時刻には送信時刻（epoch µs）を入れて、出力で表示時刻を決めるのに使う
                val pts = input.sentAt * 1000
                queuedAt[pts] = SystemClock.elapsedRealtime()
                if (queuedAt.size > 120) queuedAt.clear()
                c.queueInputBuffer(index, 0, au.size, pts, 0)
            } catch (e: Exception) {
                Log.w(TAG, "queue failed", e)
                fail()
                return
            }
        }
    }

    private fun fail() {
        release()
        failures++
        if (failures >= 3) onFailed() else requestKeyframe()
    }

    private fun requestKeyframe() {
        val now = SystemClock.elapsedRealtime()
        if (now - lastKeyRequest < 500) return
        lastKeyRequest = now
        onNeedKeyframe()
    }

    private fun release() {
        codec?.let { c ->
            runCatching { c.stop() }
            runCatching { c.release() }
        }
        codec = null
        pending.clear()
        freeInputs.clear()
        waiting.clear()
        queuedAt.clear()
        handler.removeCallbacks(renderNext)
    }

    companion object {
        private const val TAG = "H264Decoder"
        /** ジッタバッファ：受信の揺れをこの分だけ吸収する */
        private const val BUFFER_MS = 70L
        private const val MAX_WAITING = 6
    }
}
