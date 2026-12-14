package dev.auracam.aura

import android.app.Application
import android.net.Uri
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

data class LibraryThumb(val id: String, val bitmap: ImageBitmap, val created: Long)

class MainViewModel(app: Application) : AndroidViewModel(app) {
    companion object {
        const val LIBRARY_PAGE = 60
        const val PREVIEW_SIDE = 1600
        const val PREVIEW_CACHE = 12
    }

    private val store = PhotoStore(app)
    val server = AuraServer(app, store)

    private val _hosts = MutableStateFlow(localIPv4Addresses())
    val hosts: StateFlow<List<String>> = _hosts.asStateFlow()

    private val _gallery = MutableStateFlow<List<GalleryItem>>(emptyList())
    val gallery: StateFlow<List<GalleryItem>> = _gallery.asStateFlow()

    private val _library = MutableStateFlow<List<LibraryThumb>>(emptyList())
    val library: StateFlow<List<LibraryThumb>> = _library.asStateFlow()

    private val _libraryLoading = MutableStateFlow(false)
    val libraryLoading: StateFlow<Boolean> = _libraryLoading.asStateFlow()

    private val _libraryHasMore = MutableStateFlow(false)
    val libraryHasMore: StateFlow<Boolean> = _libraryHasMore.asStateFlow()

    /** 取り込み要求中 / 取り込み済みの iPhone アセット ID */
    private val _importing = MutableStateFlow<Set<String>>(emptySet())
    val importing: StateFlow<Set<String>> = _importing.asStateFlow()
    private val _imported = MutableStateFlow<Set<String>>(emptySet())
    val imported: StateFlow<Set<String>> = _imported.asStateFlow()

    private val _message = MutableStateFlow<String?>(null)
    val message: StateFlow<String?> = _message.asStateFlow()

    /** 撮影されるたびに +1（画面フラッシュ演出用） */
    private val _flash = MutableStateFlow(0)
    val flash: StateFlow<Int> = _flash.asStateFlow()

    private var messageJob: Job? = null

    init {
        if (Demo.enabled) startDemo() else startServer()
    }

    /** デモモード：サーバーは起動せず、サンプル画像を一覧に入れる */
    private fun startDemo() {
        viewModelScope.launch {
            val app = getApplication<Application>()
            _gallery.value = withContext(Dispatchers.Default) { Demo.galleryItems(app) }
            _library.value = withContext(Dispatchers.Default) {
                (0 until 24).map { LibraryThumb("demo-$it", Demo.libraryItem(it, big = false).asImageBitmap(), 1_765_700_000_000 - it * 3_600_000L) }
            }
            _imported.value = setOf("demo-1", "demo-4")
            _libraryHasMore.value = true
        }
    }

    private fun startServer() {
        server.start()
        refreshGallery()
        viewModelScope.launch { server.events.collect { onEvent(it) } }
        // Wi-Fi やテザリングの切り替えで IP が変わったら QR を更新
        viewModelScope.launch {
            while (true) {
                delay(5_000)
                val now = withContext(Dispatchers.IO) { localIPv4Addresses() }
                if (now != _hosts.value) _hosts.value = now
            }
        }
        // iPhone がつながったらライブラリ一覧を最初のページだけ取りに行く
        viewModelScope.launch {
            var wasConnected = false
            server.peer.collect { p ->
                val connected = p != null
                if (connected && !wasConnected) {
                    delay(500)
                    loadLibrary(reset = true)
                }
                wasConnected = connected
            }
        }
    }

    override fun onCleared() {
        server.stop()
    }

    // ---------------------------------------------------------------- actions

    fun shutter() = server.shutter()

    fun togglePreview() = server.setPreviewEnabled(!server.previewEnabled.value)

    fun switchCamera() = server.switchCamera()

    fun removeDevice(token: String) = server.removeDevice(token)

    fun removeAllDevices() = server.removeAllDevices()

    /** iPhone の QR（auracam://key?t=TOKEN&n=NAME）を読み取ったとき */
    fun onQrScanned(text: String): Boolean {
        val uri = runCatching { Uri.parse(text) }.getOrNull() ?: return false
        if (uri.scheme != "auracam" || uri.host != "key") return false
        val token = uri.getQueryParameter("t") ?: return false
        val name = uri.getQueryParameter("n") ?: "iPhone"
        if (!server.addDevice(token, name)) return false
        showMessage("📱 $name を登録しました。iPhone が自動で接続します")
        return true
    }

    fun showError(text: String) = showMessage(text)

    fun sendToIphone(uris: List<Uri>) {
        if (uris.isEmpty()) return
        if (server.peer.value == null) {
            showMessage("iPhone が接続されていません")
            return
        }
        server.offerPhotos(uris)
        showMessage("${uris.size} 枚を iPhone に送信中…")
    }

    fun loadLibrary(reset: Boolean) {
        if (server.peer.value == null) return
        if (reset) {
            _library.value = emptyList()
            _previews.value = emptyMap()
            previewRequested.clear()
        }
        val before = if (reset) null else _library.value.minOfOrNull { it.created }
        _libraryLoading.value = true
        server.requestLibrary(LIBRARY_PAGE, before)
    }

    fun importFromIphone(id: String) {
        if (id in _importing.value) return
        _importing.update { it + id }
        server.requestAsset(id)
    }

    fun importFromIphone(ids: Collection<String>) = ids.forEach(::importFromIphone)

    /** 全画面表示用の大きめの画像（直近のものだけ持つ） */
    private val _previews = MutableStateFlow<Map<String, ImageBitmap>>(emptyMap())
    val previews: StateFlow<Map<String, ImageBitmap>> = _previews.asStateFlow()
    private val previewRequested = mutableSetOf<String>()

    fun requestPreview(id: String) {
        if (Demo.enabled) {
            if (id in _previews.value) return
            val i = id.removePrefix("demo-").toIntOrNull() ?: return
            viewModelScope.launch {
                val bmp = withContext(Dispatchers.Default) { Demo.libraryItem(i, big = true).asImageBitmap() }
                _previews.update { it + (id to bmp) }
            }
            return
        }
        if (server.peer.value == null || id in _previews.value || !previewRequested.add(id)) return
        server.requestPreview(id, PREVIEW_SIDE)
    }

    /** Aura に保存した写真を消す。今のアプリの持ち物でないものは deleteRequest で確認を出す */
    private val _deleteRequest = MutableStateFlow<android.content.IntentSender?>(null)
    val deleteRequest: StateFlow<android.content.IntentSender?> = _deleteRequest.asStateFlow()

    fun deletePhotos(uris: List<Uri>) {
        if (uris.isEmpty()) return
        viewModelScope.launch {
            val failed = withContext(Dispatchers.IO) { store.delete(uris) }
            refreshGallery()
            if (failed.isEmpty()) {
                showMessage("🗑 ${uris.size} 枚を削除しました")
            } else if (android.os.Build.VERSION.SDK_INT >= 30) {
                _deleteRequest.value = android.provider.MediaStore
                    .createDeleteRequest(getApplication<Application>().contentResolver, failed).intentSender
            } else {
                showMessage("${failed.size} 枚は削除できませんでした")
            }
        }
    }

    fun onDeleteRequestDone(deleted: Boolean) {
        _deleteRequest.value = null
        refreshGallery()
        if (deleted) showMessage("🗑 削除しました")
    }

    fun setCamera(changes: Map<String, Any>) = server.setCamera(changes)

    /** 受信映像の fps / 遅延を表示するか */
    private val _showStats = MutableStateFlow(
        app.getSharedPreferences("auracam", android.content.Context.MODE_PRIVATE).getBoolean("showStats", false)
    )
    val showStats: StateFlow<Boolean> = _showStats.asStateFlow()

    fun toggleStats() {
        _showStats.value = !_showStats.value
        getApplication<Application>().getSharedPreferences("auracam", android.content.Context.MODE_PRIVATE)
            .edit().putBoolean("showStats", _showStats.value).apply()
    }

    /** 画面共有の許可が出た */
    fun startCast(resultCode: Int, data: android.content.Intent) {
        // iPhone が未接続でも始められる（つながった時点から送る）
        ScreenCast.start(getApplication(), resultCode, data)
    }

    fun stopCast() {
        server.dismissCastRequest()
        ScreenCast.stop(getApplication())
    }

    fun focusAt(x: Float, y: Float) = server.focusAt(x, y)

    // ---------------------------------------------------------------- events

    private fun onEvent(e: ServerEvent) {
        when (e) {
            is ServerEvent.PhotoReceived -> {
                refreshGallery()
                when (e.source) {
                    "capture" -> {
                        _flash.update { it + 1 }
                        showMessage("📷 撮影した写真を受信しました")
                    }
                    else -> showMessage("📥 受信: ${e.name}")
                }
                e.assetId?.let { id ->
                    _importing.update { it - id }
                    _imported.update { it + id }
                }
            }
            is ServerEvent.LibraryThumb -> _library.update { list ->
                if (list.any { it.id == e.id }) list
                else (list + LibraryThumb(e.id, e.bitmap, e.created)).sortedByDescending { it.created }
            }
            is ServerEvent.LibraryPreview -> {
                previewRequested.remove(e.id)
                _previews.update { m ->
                    // 古いものから捨てる（LinkedHashMap は入れた順）
                    val next = LinkedHashMap(m)
                    next.remove(e.id)
                    next[e.id] = e.bitmap
                    while (next.size > PREVIEW_CACHE) next.remove(next.keys.first())
                    next
                }
            }
            is ServerEvent.LibraryDone -> {
                _libraryLoading.value = false
                _libraryHasMore.value = e.hasMore
            }
            is ServerEvent.Delivered -> showMessage("📤 iPhone に保存しました: ${e.name}")
            is ServerEvent.Info -> showMessage(e.text)
        }
    }

    private fun refreshGallery() {
        if (Demo.enabled) return
        viewModelScope.launch {
            _gallery.value = withContext(Dispatchers.IO) { runCatching { store.list() }.getOrDefault(emptyList()) }
        }
    }

    private fun showMessage(text: String) {
        _message.value = text
        messageJob?.cancel()
        messageJob = viewModelScope.launch {
            delay(4_000)
            _message.value = null
        }
    }
}
