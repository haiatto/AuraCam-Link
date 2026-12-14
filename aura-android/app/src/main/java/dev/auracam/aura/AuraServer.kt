package dev.auracam.aura

import android.content.Context
import android.graphics.BitmapFactory
import android.net.Uri
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.provider.OpenableColumns
import android.util.Base64
import android.os.SystemClock
import android.util.Log
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import io.ktor.http.ContentType
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.Application
import io.ktor.server.application.ApplicationCall
import io.ktor.server.application.install
import io.ktor.server.cio.CIO
import io.ktor.server.engine.EmbeddedServer
import io.ktor.server.engine.embeddedServer
import io.ktor.server.request.contentType
import io.ktor.server.request.receive
import io.ktor.server.request.receiveText
import io.ktor.server.response.header
import io.ktor.server.response.respond
import io.ktor.server.response.respondBytes
import io.ktor.server.response.respondText
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.routing
import io.ktor.server.websocket.DefaultWebSocketServerSession
import io.ktor.server.websocket.WebSockets
import io.ktor.server.websocket.webSocket
import io.ktor.server.websocket.pingPeriod
import io.ktor.server.websocket.timeout
import kotlin.time.Duration.Companion.seconds
import io.ktor.websocket.CloseReason
import io.ktor.websocket.Frame
import io.ktor.websocket.close
import io.ktor.websocket.readBytes
import io.ktor.websocket.readText
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.BindException
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.URLDecoder
import java.net.URLEncoder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/** 接続中の iPhone の情報 */
/** ペアリング済みの端末。端末ごとに別の認証キーを持つ */
data class PairedDevice(
    val token: String,
    val name: String,
    val addedAt: Long,
    val lastSeenAt: Long,
)

data class PeerInfo(
    val name: String,
    val address: String,
    val cameraReady: Boolean = false,
    val autoSend: Boolean = true,
)

sealed interface ServerEvent {
    /** iPhone から写真が届いた。source は capture / library / share / roll */
    data class PhotoReceived(val uri: Uri, val name: String, val source: String, val assetId: String?) : ServerEvent
    data class LibraryThumb(val id: String, val bitmap: ImageBitmap, val created: Long) : ServerEvent
    /** 全画面表示用の大きめの画像（requestPreview の返事） */
    data class LibraryPreview(val id: String, val bitmap: ImageBitmap) : ServerEvent
    data class LibraryDone(val count: Int, val hasMore: Boolean) : ServerEvent
    data class Delivered(val name: String) : ServerEvent
    data class Info(val text: String) : ServerEvent
}

private data class OutboxItem(val uri: Uri, val name: String, val mime: String)

/**
 * Aura 側で動く HTTP + WebSocket サーバー。
 *
 * - GET  /api/hello         認証なし。iPhone が LAN 内の Aura を探すときの目印
 * - POST /api/pair          6 桁コードで認証キーを受け取る（Aura のカメラで QR を読めない場合）
 * - GET  /api/ping          認証キーが正しいかの確認
 * - WS   /ws?t=TOKEN        制御メッセージ (JSON テキスト) とライブプレビュー (JPEG バイナリ)
 * - POST /api/photo         iPhone → Aura へ写真本体をアップロード
 * - POST /api/thumb         iPhone のライブラリのサムネイル
 * - GET  /api/outbox/{id}   Aura → iPhone へ送る写真を iPhone が取りに来る
 *
 * HTTP はすべて `Authorization: Bearer TOKEN` が必要。
 */
class AuraServer(
    private val context: Context,
    private val store: PhotoStore,
) {
    companion object {
        const val DEFAULT_PORT = 8765
        /** 既定ポートが他のアプリに使われていたら、この範囲で空いているものを使う */
        val PORT_CANDIDATES = DEFAULT_PORT..8770
        private const val TAG = "AuraServer"
        private const val MAX_DEVICES = 10
        /** 以前の版の共有キー。つないできた端末には専用のキーを渡し直す */
        private const val LEGACY_NAME = "以前の端末"
        private const val CAST_MAX_BIT_RATE = 6_000_000
        private const val CAST_MIN_BIT_RATE = 1_000_000
        /** ここまで溜まったら回線が止まっているとみなし、捨ててキーフレームからやり直す */
        private const val CAST_HARD_LIMIT = 10
    }

    private val prefs = context.getSharedPreferences("auracam", Context.MODE_PRIVATE)
    // Ktor のバックグラウンド処理で投げられた例外でアプリ全体が落ちないようにする
    private val scope = CoroutineScope(
        SupervisorJob() + Dispatchers.IO + CoroutineExceptionHandler { _, e ->
            Log.e(TAG, "server coroutine failed", e)
            if (e is BindException) onBindFailed()
        }
    )
    private var engine: EmbeddedServer<*, *>? = null

    /** ペアリング済みの端末（最大 MAX_DEVICES 台）。どれかのキーと一致すれば接続できる */
    private val _devices = MutableStateFlow(loadDevices())
    val devices: StateFlow<List<PairedDevice>> = _devices.asStateFlow()
    /** 端末がつながるたびに増える（別の端末に切り替わったのを画面が知るため） */
    private val _connectionCount = MutableStateFlow(0)
    val connectionCount: StateFlow<Int> = _connectionCount.asStateFlow()
    /** 今つながっている端末のキー */
    @Volatile private var sessionToken: String? = null

    /** グラスに表示する 6 桁のペアリングコード */
    private val _pin = MutableStateFlow(newPin())
    val pin: StateFlow<String> = _pin.asStateFlow()
    @Volatile private var pinFailures = 0

    private val nsd = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private var nsdListener: NsdManager.RegistrationListener? = null

    private val _peer = MutableStateFlow<PeerInfo?>(null)
    val peer: StateFlow<PeerInfo?> = _peer.asStateFlow()

    private val _preview = MutableStateFlow<ImageBitmap?>(null)
    val preview: StateFlow<ImageBitmap?> = _preview.asStateFlow()

    private val _previewEnabled = MutableStateFlow(true)
    val previewEnabled: StateFlow<Boolean> = _previewEnabled.asStateFlow()

    /** 実際に待ち受けているポート */
    private val _port = MutableStateFlow(DEFAULT_PORT)
    val port: StateFlow<Int> = _port.asStateFlow()

    /** iPhone のカメラの設定と使える範囲（接続中だけ） */
    private val _camera = MutableStateFlow<CameraState?>(null)
    val camera: StateFlow<CameraState?> = _camera.asStateFlow()
    /** まとめて送る camera メッセージの変更分 */
    private val pendingCamera = JSONObject()
    private var cameraSendScheduled = false

    /** iPhone から画面共有を頼まれた（許可ダイアログは Aura 側で出す必要がある） */
    private val _castRequested = MutableStateFlow(false)
    val castRequested: StateFlow<Boolean> = _castRequested.asStateFlow()
    private val castInFlight = java.util.concurrent.atomic.AtomicInteger(0)
    @Volatile private var castWaitingForKey = false

    /** iPhone のカメラ映像の形式 (codec, width, height)。H.264 なら previewDecoder が Surface に描く */
    private val _videoConfig = MutableStateFlow<Triple<String, Int, Int>?>(null)
    val videoConfig: StateFlow<Triple<String, Int, Int>?> = _videoConfig.asStateFlow()

    /** iPhone の映像を表示で時計回りに何度回すか（端末の向き。デコーダは作り直さない） */
    private val _videoRotation = MutableStateFlow(0)
    val videoRotation: StateFlow<Int> = _videoRotation.asStateFlow()
    val previewDecoder = H264Decoder(
        onNeedKeyframe = { sendAsync(JSONObject().put("type", "keyframe")) },
        onFailed = {
            Log.w(TAG, "H.264 decoder failed, asking iPhone for JPEG")
            sendAsync(JSONObject().put("type", "videoCodec").put("codec", "jpeg"))
        },
    )
    private val previewStats = VideoStats("camera")
    /** 受信しているカメラ映像の fps / 遅延 */
    private val _previewStatsText = MutableStateFlow("")
    val previewStatsText: StateFlow<String> = _previewStatsText.asStateFlow()

    private val _running = MutableStateFlow(false)
    val running: StateFlow<Boolean> = _running.asStateFlow()

    private val _events = MutableSharedFlow<ServerEvent>(extraBufferCapacity = 512)
    val events: SharedFlow<ServerEvent> = _events.asSharedFlow()

    private val outbox = ConcurrentHashMap<String, OutboxItem>()

    @Volatile
    private var session: DefaultWebSocketServerSession? = null

    // ---------------------------------------------------------------- lifecycle

    fun start() {
        if (engine != null) return
        ScreenCast.onFrame = ::sendCastFrame
        scope.launch {
            ScreenCast.state.collect { s ->
                if (s.active) _castRequested.value = false
                sendCastState(s)
            }
        }
        scope.launch {
            try {
                // CIO は bind を別コルーチンで行うので、先に空きを確かめてから起動する
                val port = PORT_CANDIDATES.firstOrNull(::portAvailable)
                if (port == null) {
                    onBindFailed()
                    return@launch
                }
                _port.value = port
                val server = embeddedServer(CIO, port = port, host = "0.0.0.0") { module() }
                server.start(wait = false)
                engine = server
                _running.value = true
                Log.i(TAG, "listening on :$port")
                registerNsd()
            } catch (e: Exception) {
                Log.e(TAG, "server start failed", e)
                _events.tryEmit(ServerEvent.Info("サーバー起動に失敗: ${e.message}"))
            }
        }
    }

    private fun portAvailable(port: Int): Boolean = runCatching {
        ServerSocket().use { it.reuseAddress = true; it.bind(InetSocketAddress("0.0.0.0", port)) }
    }.isSuccess

    private fun onBindFailed() {
        val e = engine
        engine = null
        _running.value = false
        Thread { runCatching { e?.stop(0, 0) } }.start()
        val range = "${PORT_CANDIDATES.first}〜${PORT_CANDIDATES.last}"
        Log.e(TAG, "ports $range are all in use")
        _events.tryEmit(ServerEvent.Info("ポート $range がすべて他のアプリに使われていて、サーバーを起動できません"))
    }

    fun stop() {
        nsdListener?.let { runCatching { nsd.unregisterService(it) } }
        nsdListener = null
        val e = engine
        engine = null
        _running.value = false
        Thread { runCatching { e?.stop(300, 1000) } }.start()
        scope.cancel()
    }

    /** iPhone に表示された QR の認証キーを登録する（前に登録した端末は消さない） */
    fun addDevice(token: String, name: String): Boolean {
        if (token.length < 16 || token.length > 128) return false
        val now = System.currentTimeMillis()
        updateDevices { list ->
            val old = list.firstOrNull { it.token == token }
            list.filter { it.token != token } + PairedDevice(token, name, old?.addedAt ?: now, now)
        }
        return true
    }

    /** 端末の登録を解除する。今つながっていれば切断する */
    fun removeDevice(token: String) {
        updateDevices { list -> list.filter { it.token != token } }
        if (sessionToken == token) closeSession("unpaired")
    }

    /** すべての端末の登録を解除する */
    fun removeAllDevices() {
        updateDevices { emptyList() }
        _pin.value = newPin()
        closeSession("unpaired")
    }

    private fun closeSession(reason: String) {
        val s = session
        scope.launch { runCatching { s?.close(CloseReason(CloseReason.Codes.VIOLATED_POLICY, reason)) } }
    }

    @Synchronized
    private fun updateDevices(change: (List<PairedDevice>) -> List<PairedDevice>) {
        var list = change(_devices.value)
        // 多すぎたら最後に接続したのがいちばん古いものから消す
        if (list.size > MAX_DEVICES) list = list.sortedByDescending { it.lastSeenAt }.take(MAX_DEVICES)
        _devices.value = list
        val arr = org.json.JSONArray()
        list.forEach {
            arr.put(JSONObject().put("token", it.token).put("name", it.name)
                .put("addedAt", it.addedAt).put("lastSeenAt", it.lastSeenAt))
        }
        prefs.edit().putString("devices", arr.toString()).apply()
    }

    /** 接続した端末の最終接続日時と名前を更新する */
    private fun touchDevice(token: String, name: String? = null) {
        val now = System.currentTimeMillis()
        updateDevices { list ->
            list.map { if (it.token == token) it.copy(lastSeenAt = now, name = name ?: it.name) else it }
        }
    }

    private fun loadDevices(): List<PairedDevice> {
        val list = runCatching {
            val arr = org.json.JSONArray(prefs.getString("devices", "[]"))
            (0 until arr.length()).map { i ->
                val o = arr.getJSONObject(i)
                PairedDevice(o.getString("token"), o.optString("name", "iPhone"),
                    o.optLong("addedAt"), o.optLong("lastSeenAt"))
            }
        }.getOrDefault(emptyList())
        // 以前の版の 1 つだけのキーは、一覧に移す
        val legacy = prefs.getString("token", null)
        if (legacy != null && list.none { it.token == legacy }) {
            val now = System.currentTimeMillis()
            val migrated = list + PairedDevice(legacy, LEGACY_NAME, now, now)
            val arr = org.json.JSONArray()
            migrated.forEach {
                arr.put(JSONObject().put("token", it.token).put("name", it.name)
                    .put("addedAt", it.addedAt).put("lastSeenAt", it.lastSeenAt))
            }
            prefs.edit().putString("devices", arr.toString()).remove("token").apply()
            return migrated
        }
        return list
    }

    private fun registerNsd() {
        val info = NsdServiceInfo().apply {
            serviceName = "AuraCam"
            serviceType = "_auracam._tcp"
            port = _port.value
        }
        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo) = Unit
            override fun onRegistrationFailed(info: NsdServiceInfo, errorCode: Int) {
                Log.w(TAG, "NSD registration failed: $errorCode")
            }
            override fun onServiceUnregistered(info: NsdServiceInfo) = Unit
            override fun onUnregistrationFailed(info: NsdServiceInfo, errorCode: Int) = Unit
        }
        runCatching {
            nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
            nsdListener = listener
        }.onFailure { Log.w(TAG, "NSD register error", it) }
    }

    // ---------------------------------------------------------------- commands to iPhone

    fun shutter() = sendAsync(JSONObject().put("type", "shutter"))

    fun setPreviewEnabled(enabled: Boolean) {
        _previewEnabled.value = enabled
        if (!enabled) _preview.value = null
        sendAsync(JSONObject().put("type", "preview").put("enabled", enabled))
    }

    fun switchCamera() = sendAsync(JSONObject().put("type", "switchCamera"))

    /** iPhone のカメラ設定を変える。スライダーで連続して呼ばれても 80ms ごとにまとめて送る */
    fun setCamera(changes: Map<String, Any>) {
        synchronized(pendingCamera) {
            changes.forEach { (k, v) -> pendingCamera.put(k, v) }
            if (cameraSendScheduled) return
            cameraSendScheduled = true
        }
        scope.launch {
            delay(80)
            val o = synchronized(pendingCamera) {
                cameraSendScheduled = false
                val copy = JSONObject(pendingCamera.toString())
                pendingCamera.keys().asSequence().toList().forEach { pendingCamera.remove(it) }
                copy
            }
            send(o.put("type", "camera"))
        }
    }

    private suspend fun sendCastState(s: ScreenCast.State) {
        send(JSONObject().put("type", "castState").put("active", s.active)
            .put("width", s.width).put("height", s.height))
        if (s.active) {
            castWaitingForKey = s.codec == "h264"
            send(JSONObject().put("type", "videoConfig").put("codec", s.codec)
                .put("width", s.width).put("height", s.height).put("fps", 30).put("rotation", 0))
        }
    }

    /**
     * 画面キャストの 1 フレーム。
     * H.264 は詰まり始めたらフレームを捨てずにビットレートを下げる（適応ビットレート）。
     * 回線がほぼ止まって CAST_HARD_LIMIT まで溜まったときだけ P フレームを捨てて false を返し
     * （エンコーダがキーフレームを出す）、次のキーフレームから再開する。JPEG は 3 枚まで
     */
    private fun sendCastFrame(type: Int, keyframe: Boolean, data: ByteArray): Boolean {
        val s = session ?: return false
        if (type == VideoPacket.H264) adaptCastBitRate()
        if (castWaitingForKey && !keyframe) return false
        val limit = if (type == VideoPacket.H264) CAST_HARD_LIMIT else 3
        if (castInFlight.get() >= limit) {
            if (type == VideoPacket.H264) castWaitingForKey = true
            return false
        }
        castWaitingForKey = false
        val inFlight = castInFlight.incrementAndGet()
        castMaxInFlight = maxOf(castMaxInFlight, inFlight)
        val packet = VideoPacket.make(type, keyframe, data)
        val start = SystemClock.elapsedRealtime()
        scope.launch {
            try {
                s.send(Frame.Binary(true, packet))
            } catch (_: Exception) {
            } finally {
                castInFlight.decrementAndGet()
                if (SystemClock.elapsedRealtime() - start > 150) castSlowSend = true
            }
        }
        return true
    }

    @Volatile private var castMaxInFlight = 0
    @Volatile private var castSlowSend = false
    private var castBitRate = CAST_MAX_BIT_RATE
    private var castGoodSeconds = 0
    private var castRateWindow = 0L

    /** 1 秒ごとに：詰まっていたら 3 割下げる。3 秒続けて空いていたら 15% 上げる */
    private fun adaptCastBitRate() {
        val now = SystemClock.elapsedRealtime()
        if (now - castRateWindow < 1000) return
        castRateWindow = now
        val congested = castMaxInFlight >= 3 || castSlowSend
        castMaxInFlight = castInFlight.get()
        castSlowSend = false
        var next = castBitRate
        if (congested) {
            castGoodSeconds = 0
            next = maxOf(CAST_MIN_BIT_RATE, (castBitRate * 0.7).toInt())
        } else if (++castGoodSeconds >= 3) {
            castGoodSeconds = 0
            next = minOf(CAST_MAX_BIT_RATE, (castBitRate * 1.15).toInt())
        }
        if (next != castBitRate) {
            castBitRate = next
            ScreenCast.setBitRate(next)
            Log.i(TAG, "cast bitrate ${next / 1000}k")
        }
    }

    fun dismissCastRequest() {
        _castRequested.value = false
    }

    /** プレビュー画像上の点（0〜1）にピントと露出を合わせる */
    fun focusAt(x: Float, y: Float) = sendAsync(JSONObject().put("type", "focusAt").put("x", x).put("y", y))

    /** iPhone のフォトライブラリのサムネイルを要求。before は作成日時 (epoch ms) より古いものを取得 */
    fun requestLibrary(limit: Int, before: Long?) {
        val o = JSONObject().put("type", "listLibrary").put("limit", limit)
        if (before != null) o.put("before", before)
        sendAsync(o)
    }

    fun requestAsset(id: String) = sendAsync(JSONObject().put("type", "requestAsset").put("id", id))

    /** 全画面表示用に、長辺 side ピクセルの縮小画像を要求（/api/thumb に X-Preview: 1 で届く） */
    fun requestPreview(id: String, side: Int) =
        sendAsync(JSONObject().put("type", "requestPreview").put("id", id).put("side", side))

    /** Aura 内の写真を iPhone に送る（iPhone 側が /api/outbox/{id} を取りに来る） */
    fun offerPhotos(uris: List<Uri>) {
        scope.launch {
            for (uri in uris) {
                val (name, size) = queryNameAndSize(uri)
                val mime = context.contentResolver.getType(uri) ?: "image/jpeg"
                val id = UUID.randomUUID().toString()
                outbox[id] = OutboxItem(uri, name, mime)
                val ok = send(
                    JSONObject().put("type", "offer").put("id", id)
                        .put("name", name).put("size", size).put("mime", mime)
                )
                if (!ok) {
                    outbox.remove(id)
                    _events.emit(ServerEvent.Info("iPhone が接続されていません"))
                    return@launch
                }
            }
        }
    }

    private fun sendAsync(o: JSONObject) {
        scope.launch {
            if (!send(o)) _events.emit(ServerEvent.Info("iPhone が接続されていません"))
        }
    }

    private suspend fun send(o: JSONObject): Boolean {
        val s = session ?: return false
        return runCatching { s.send(Frame.Text(o.toString())) }.isSuccess
    }

    // ---------------------------------------------------------------- server

    private fun Application.module() {
        install(WebSockets) {
            maxFrameSize = Long.MAX_VALUE
            masking = false
            // 端末のアプリが落ちた・圏外になったのを早く検知する（検知できないと、ほかの端末が「使用中」で待たされる）
            pingPeriod = 4.seconds
            timeout = 8.seconds
        }

        routing {
            get("/api/hello") {
                val body = JSONObject().put("app", "auracam").put("v", 1).put("name", Build.MODEL)
                    .put("port", _port.value).toString()
                call.respondText(body, ContentType.Application.Json)
            }

            post("/api/pair") {
                val req = runCatching { JSONObject(call.receiveText()) }.getOrNull()
                val pin = req?.optString("pin").orEmpty()
                if (pin.isEmpty() || !MessageDigest.isEqual(pin.toByteArray(), _pin.value.toByteArray())) {
                    pinFailures += 1
                    if (pinFailures >= 5) {
                        // 総当たり対策：5 回間違えたらコードを変える
                        pinFailures = 0
                        _pin.value = newPin()
                    }
                    call.respond(HttpStatusCode.Forbidden); return@post
                }
                pinFailures = 0
                _pin.value = newPin()
                // その端末専用のキーを作って登録する（ほかの端末のキーは渡さない）
                val token = newToken()
                addDevice(token, req?.optString("name", "iPhone") ?: "iPhone")
                val body = JSONObject().put("token", token).put("name", Build.MODEL).toString()
                _events.emit(ServerEvent.Info("${req?.optString("name", "iPhone")} がコードでペアリングしました"))
                call.respondText(body, ContentType.Application.Json)
            }

            get("/api/ping") {
                val caller = matchingToken(call.request.headers["Authorization"]?.removePrefix("Bearer ")?.trim())
                if (caller == null) {
                    call.respond(HttpStatusCode.Unauthorized); return@get
                }
                // ほかの端末がつながっていれば busy（iPhone/iPad は自動では奪わず、表示だけにする）
                // 以前の版では iPhone と iPad が同じキーを持っているので、端末名でも見分ける
                val callerName = call.request.headers["X-Device-Name"]?.let { decodeHeader(it) }
                val busy = session != null && (sessionToken != caller || (callerName != null && callerName != _peer.value?.name))
                Log.i(TAG, "ping from ${callerName ?: "?"} busy=$busy")
                val body = JSONObject().put("ok", true).put("name", Build.MODEL)
                    .put("busy", busy)
                    .put("peer", _peer.value?.name ?: "")
                    .toString()
                call.respondText(body, ContentType.Application.Json)
            }

            post("/api/photo") {
                if (!authorized(call)) {
                    call.respond(HttpStatusCode.Unauthorized); return@post
                }
                val headers = call.request.headers
                val mime = call.request.contentType().withoutParameters().toString()
                    .takeIf { it.startsWith("image/") } ?: "image/jpeg"
                val name = headers["X-File-Name"]?.let(::decodeHeader)?.takeIf { it.isNotBlank() }
                    ?: "IMG_${System.currentTimeMillis()}.jpg"
                val source = headers["X-Source"] ?: "share"
                val assetId = headers["X-Asset-Id"]?.let(::decodeHeader)
                val bytes = call.receive<ByteArray>()
                val uri = withContext(Dispatchers.IO) { store.save(bytes, name, mime) }
                _events.emit(ServerEvent.PhotoReceived(uri, name, source, assetId))
                call.respondText("""{"ok":true}""", ContentType.Application.Json)
            }

            post("/api/thumb") {
                if (!authorized(call)) {
                    call.respond(HttpStatusCode.Unauthorized); return@post
                }
                val id = call.request.headers["X-Asset-Id"]?.let(::decodeHeader)
                if (id == null) {
                    call.respond(HttpStatusCode.BadRequest); return@post
                }
                val created = call.request.headers["X-Created"]?.toLongOrNull() ?: 0L
                val bytes = call.receive<ByteArray>()
                // BitmapFactory は EXIF の向きを無視するので、向きを反映する ImageDecoder で読む
                val bmp = runCatching {
                    android.graphics.ImageDecoder.decodeBitmap(android.graphics.ImageDecoder.createSource(java.nio.ByteBuffer.wrap(bytes)))
                }.getOrNull()
                if (bmp != null) {
                    if (call.request.headers["X-Preview"] == "1") _events.emit(ServerEvent.LibraryPreview(id, bmp.asImageBitmap()))
                    else _events.emit(ServerEvent.LibraryThumb(id, bmp.asImageBitmap(), created))
                }
                call.respond(HttpStatusCode.OK)
            }

            get("/api/outbox/{id}") {
                if (!authorized(call)) {
                    call.respond(HttpStatusCode.Unauthorized); return@get
                }
                val item = call.parameters["id"]?.let { outbox[it] }
                if (item == null) {
                    call.respond(HttpStatusCode.NotFound); return@get
                }
                val bytes = withContext(Dispatchers.IO) {
                    runCatching { context.contentResolver.openInputStream(item.uri)?.use { it.readBytes() } }.getOrNull()
                }
                if (bytes == null) {
                    call.respond(HttpStatusCode.Gone); return@get
                }
                call.response.header("X-File-Name", encodeHeader(item.name))
                call.respondBytes(bytes, ContentType.parse(item.mime))
            }

            webSocket("/ws") {
                val wsToken = matchingToken(call.request.queryParameters["t"])
                if (wsToken == null) {
                    close(CloseReason(CloseReason.Codes.VIOLATED_POLICY, "unauthorized"))
                    return@webSocket
                }
                sessionToken = wsToken
                touchDevice(wsToken)
                _connectionCount.value += 1
                // 新しい接続が来たら古い接続は閉じる（同時につなぐのは 1 台）。
                // 切られた側には誰に替わったかを伝え、自動で取り返しに来ないようにする
                session?.let { old ->
                    val by = _devices.value.firstOrNull { it.token == wsToken }?.name ?: "別の端末"
                    scope.launch {
                        runCatching { old.send(Frame.Text(JSONObject().put("type", "replaced").put("by", by).toString())) }
                        runCatching { old.close(CloseReason(CloseReason.Codes.NORMAL, "replaced")) }
                    }
                }
                session = this
                _peer.value = PeerInfo(name = "iPhone", address = call.request.local.remoteAddress)
                try {
                    for (frame in incoming) {
                        when (frame) {
                            is Frame.Text -> handleText(frame.readText())
                            is Frame.Binary -> handlePreview(frame.readBytes())
                            else -> Unit
                        }
                    }
                } catch (e: Exception) {
                    Log.w(TAG, "ws closed: ${e.message}")
                } finally {
                    Log.i(TAG, "ws session ended (current=${session === this})")
                    if (session === this) {
                        session = null
                        _peer.value = null
                        _preview.value = null
                        _camera.value = null
                        _castRequested.value = false
                        _videoConfig.value = null
                        ScreenCast.stop(context)
                        _events.tryEmit(ServerEvent.Info("iPhone との接続が切れました"))
                    }
                }
            }
        }
    }

    private suspend fun handleText(text: String) {
        val o = runCatching { JSONObject(text) }.getOrNull() ?: return
        when (o.optString("type")) {
            "hello" -> {
                val name = o.optString("name", "iPhone")
                _peer.update { it?.copy(name = name) }
                val current = sessionToken
                if (current != null && _devices.value.any { it.token == current && it.name == LEGACY_NAME }) {
                    // 以前の版の共有キーでつないできた端末には、その端末専用のキーを渡す
                    val personal = newToken()
                    addDevice(personal, name)
                    sessionToken = personal
                    touchDevice(current)
                    send(JSONObject().put("type", "rekey").put("token", personal))
                } else if (current != null) {
                    touchDevice(current, name)
                }
                _events.emit(ServerEvent.Info("$name が接続しました"))
                // 現在のプレビュー設定と画面共有の状態を伝える
                send(JSONObject().put("type", "preview").put("enabled", _previewEnabled.value))
                sendCastState(ScreenCast.state.value)
            }
            "status" -> _peer.update { current ->
                current?.let { p ->
                    p.copy(
                        cameraReady = o.optBoolean("cameraReady", p.cameraReady),
                        autoSend = o.optBoolean("autoSend", p.autoSend),
                    )
                }
            }
            "received" -> {
                val item = outbox.remove(o.optString("id"))
                _events.emit(ServerEvent.Delivered(item?.name ?: "写真"))
            }
            "castRequest" -> if (!ScreenCast.state.value.active) {
                _castRequested.value = true
                _events.emit(ServerEvent.Info("iPhone が画面の共有を求めています"))
            }
            "castStop" -> {
                _castRequested.value = false
                ScreenCast.stop(context)
            }
            "cameraState" -> {
                val state = CameraState.parse(o)
                if (state.caps != _camera.value?.caps) Log.i(TAG, "camera caps: ${state.caps}")
                _camera.value = state
            }
            "libraryDone" -> _events.emit(
                ServerEvent.LibraryDone(o.optInt("count"), o.optBoolean("hasMore"))
            )
            "error" -> _events.emit(ServerEvent.Info("iPhone: ${o.optString("message")}"))
            "videoConfig" -> {
                val config = Triple(o.optString("codec", "jpeg"), o.optInt("width"), o.optInt("height"))
                Log.i(TAG, "camera video: $config rotation=${o.optInt("rotation")}")
                _videoRotation.value = o.optInt("rotation")
                if (config != _videoConfig.value) {
                    _videoConfig.value = config
                    if (config.first == "h264") previewDecoder.reset()
                }
            }
            "keyframe" -> ScreenCast.requestKeyframe()
            "trace" -> Log.i("SendTrace", o.optString("line"))
            "stats" -> Log.i("VideoStats", "iPhone ${o.optString("stream")}: %.1f fps, %.0f ms"
                .format(o.optDouble("fps"), o.optDouble("latencyMs")))
        }
    }

    private var lastRecvAt = 0L

    private fun handlePreview(bytes: ByteArray) {
        if (!_previewEnabled.value) return
        val p = VideoPacket.parse(bytes) ?: return
        val now = SystemClock.elapsedRealtime()
        // カクつき調査用：フレームごとの受信間隔・キーフレームか・サイズ・送信時刻との差
        Log.i("RecvTrace", "gap=${if (lastRecvAt > 0) now - lastRecvAt else 0} key=${p.keyframe} bytes=${p.payload.size} lat=${System.currentTimeMillis() - p.sentAt}")
        lastRecvAt = now
        if (previewStats.record(p.sentAt)) _previewStatsText.value = previewStats.text()
        if (p.type == VideoPacket.H264) {
            previewDecoder.feed(p.payload, p.keyframe, p.sentAt)
            return
        }
        val bmp = BitmapFactory.decodeByteArray(p.payload, 0, p.payload.size) ?: return
        _preview.value = bmp.asImageBitmap()
    }

    // ---------------------------------------------------------------- helpers

    private fun authorized(call: ApplicationCall): Boolean {
        val h = call.request.headers["Authorization"] ?: return false
        return tokenMatches(h.removePrefix("Bearer ").trim())
    }

    private fun tokenMatches(candidate: String?): Boolean = matchingToken(candidate) != null

    /** 登録済みのどれかのキーと一致すればそのキー。全件を定数時間比較で調べる */
    private fun matchingToken(candidate: String?): String? {
        if (candidate == null) return null
        var found: String? = null
        for (d in _devices.value) {
            if (MessageDigest.isEqual(candidate.toByteArray(), d.token.toByteArray())) found = d.token
        }
        return found
    }

    private fun queryNameAndSize(uri: Uri): Pair<String, Long> {
        var name = "photo_${System.currentTimeMillis()}.jpg"
        var size = -1L
        runCatching {
            context.contentResolver.query(
                uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null
            )?.use { c ->
                if (c.moveToFirst()) {
                    c.getString(0)?.let { name = it }
                    if (!c.isNull(1)) size = c.getLong(1)
                }
            }
        }
        return name to size
    }
}

private fun newPin(): String = (SecureRandom().nextInt(900_000) + 100_000).toString()

private fun newToken(): String {
    val bytes = ByteArray(18)
    SecureRandom().nextBytes(bytes)
    return Base64.encodeToString(bytes, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
}

internal fun decodeHeader(s: String): String = runCatching { URLDecoder.decode(s, "UTF-8") }.getOrDefault(s)

internal fun encodeHeader(s: String): String = URLEncoder.encode(s, "UTF-8").replace("+", "%20")
