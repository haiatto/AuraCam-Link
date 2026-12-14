package dev.auracam.aura

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.viewinterop.AndroidView
import coil3.compose.AsyncImage
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.offset
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.IntOffset
import kotlinx.coroutines.delay
import kotlin.math.roundToInt

internal val Accent = Color(0xFF7CC4FF)

@Composable
fun AuraCamScreen(vm: MainViewModel) {
    val realPeer by vm.server.peer.collectAsState()
    val realDevices by vm.server.devices.collectAsState()
    // デモモード（README のスクリーンショット用）では、つながっている体の見本を出す
    val demo = Demo.enabled
    val demoScene by Demo.scene.collectAsState()
    val peer = if (demo) Demo.peer else realPeer
    val devices = if (demo) Demo.devices else realDevices
    var showDevices by remember { mutableStateOf(false) }
    LaunchedEffect(demoScene) { if (demo) showDevices = demoScene == "devices" }
    if (showDevices) {
        PairedDevicesDialog(
            devices = devices,
            connectedName = peer?.name,
            onRemove = vm::removeDevice,
            onRemoveAll = vm::removeAllDevices,
            onDismiss = { showDevices = false },
        )
    }
    val realPreview by vm.server.preview.collectAsState()
    val preview = if (demo) remember { Demo.preview.asImageBitmap() } else realPreview
    val realPreviewEnabled by vm.server.previewEnabled.collectAsState()
    val previewEnabled = demo || realPreviewEnabled
    val pin by vm.server.pin.collectAsState()
    val running by vm.server.running.collectAsState()
    val port by vm.server.port.collectAsState()
    val hosts by vm.hosts.collectAsState()
    val realMessage by vm.message.collectAsState()
    val message = if (demo) null else realMessage
    val flash by vm.flash.collectAsState()
    val realCameraState by vm.server.camera.collectAsState()
    val cameraState = if (demo) Demo.camera else realCameraState
    val realVideoConfig by vm.server.videoConfig.collectAsState()
    val videoConfig = if (demo) null else realVideoConfig
    val videoRotation by vm.server.videoRotation.collectAsState()
    val showStats by vm.showStats.collectAsState()
    val statsText by vm.server.previewStatsText.collectAsState()
    val cast by ScreenCast.state.collectAsState()
    val castRequested by vm.server.castRequested.collectAsState()
    val context = androidx.compose.ui.platform.LocalContext.current
    val castLauncher = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { res ->
        val data = res.data
        if (res.resultCode == android.app.Activity.RESULT_OK && data != null) vm.startCast(res.resultCode, data)
        else vm.stopCast()
    }
    val requestCast = {
        val mpm = context.getSystemService(android.media.projection.MediaProjectionManager::class.java)
        castLauncher.launch(mpm.createScreenCaptureIntent())
    }

    var showPairing by remember { mutableStateOf(false) }
    var scanning by remember { mutableStateOf(false) }

    // つながったらペアリング画面は閉じる。別の端末に切り替わったときも閉じる
    // （切り替えでは「未接続」を通らないので、接続の回数で見る）
    val connectionCount by vm.server.connectionCount.collectAsState()
    LaunchedEffect(peer != null, connectionCount) {
        if (peer != null) {
            showPairing = false
            scanning = false
        }
    }

    MaterialTheme(colorScheme = darkColorScheme(primary = Accent)) {
        Surface(Modifier.fillMaxSize(), color = Color(0xFF101418)) {
            Row(
                Modifier.fillMaxSize().padding(20.dp),
                horizontalArrangement = Arrangement.spacedBy(20.dp),
            ) {
                // ---------------- 左：プレビュー / ペアリング + 操作
                Column(Modifier.weight(1.5f).fillMaxHeight()) {
                    StatusLine(peer, running, message)
                    if (castRequested && !cast.active) {
                        Row(
                            Modifier.fillMaxWidth().padding(top = 8.dp)
                                .background(Accent.copy(alpha = 0.18f), RoundedCornerShape(10.dp))
                                .padding(horizontal = 12.dp, vertical = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text("iPhone が Aura の画面の共有を求めています", modifier = Modifier.weight(1f))
                            Button(onClick = requestCast) { Text("共有する") }
                            TextButton(onClick = vm::stopCast) { Text("断る") }
                        }
                    }
                    Spacer(Modifier.height(12.dp))
                    Box(
                        Modifier.weight(1f).fillMaxWidth()
                            .clip(RoundedCornerShape(24.dp))
                            .background(Color.Black),
                        contentAlignment = Alignment.Center,
                    ) {
                        val p = preview
                        when {
                            scanning -> Box(Modifier.fillMaxSize()) {
                                QrScanner(
                                    onResult = { text ->
                                        val ok = vm.onQrScanned(text)
                                        if (ok) scanning = false
                                        ok
                                    },
                                    onError = { msg ->
                                        vm.showError(msg)
                                        scanning = false
                                    },
                                )
                                Text(
                                    "iPhone の AuraCam Link に表示した QR を見てください",
                                    color = Color.White,
                                    modifier = Modifier.align(Alignment.TopCenter).padding(16.dp)
                                        .background(Color.Black.copy(alpha = 0.6f), RoundedCornerShape(8.dp))
                                        .padding(horizontal = 12.dp, vertical = 6.dp),
                                )
                                OutlinedButton(
                                    onClick = { scanning = false },
                                    modifier = Modifier.align(Alignment.BottomCenter).padding(16.dp),
                                ) { Text("キャンセル") }
                            }
                            peer == null || showPairing ->
                                PairingPanel(pin, hosts, port, onScan = { scanning = true })
                            !previewEnabled -> Text("プレビューはオフです", color = Color.Gray)
                            videoConfig?.first == "h264" -> videoConfig?.let { (_, w, h) ->
                                H264Preview(vm.server.previewDecoder, w, h, videoRotation, onTap = vm::focusAt)
                            }
                            p != null -> TappablePreview(p, onTap = vm::focusAt)
                            else -> Column(horizontalAlignment = Alignment.CenterHorizontally) {
                                CircularProgressIndicator()
                                Spacer(Modifier.height(12.dp))
                                Text("iPhone のカメラ映像を待っています…\niPhone で AuraCam Link を開いたままにしてください",
                                    color = Color.LightGray, textAlign = TextAlign.Center)
                            }
                        }
                        if (showStats && peer != null && statsText.isNotEmpty()) {
                            Text(
                                "$statsText · ${videoConfig?.first ?: ""}",
                                color = Color.White, fontSize = 12.sp,
                                modifier = Modifier.align(Alignment.BottomStart).padding(10.dp)
                                    .background(Color.Black.copy(alpha = 0.55f), RoundedCornerShape(6.dp))
                                    .padding(horizontal = 8.dp, vertical = 3.dp),
                            )
                        }
                        FlashOverlay(flash)
                    }
                    Spacer(Modifier.height(10.dp))
                    CameraControlPanel(cameraState, enabled = peer != null, onChange = vm::setCamera)
                    Spacer(Modifier.height(6.dp))
                    Row(
                        Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceEvenly,
                    ) {
                        Column(horizontalAlignment = Alignment.CenterHorizontally) {
                            OutlinedButton(onClick = vm::togglePreview, enabled = peer != null) {
                                Text(if (previewEnabled) "プレビュー OFF" else "プレビュー ON")
                            }
                            TextButton(onClick = vm::toggleStats) { Text(if (showStats) "fps 表示を消す" else "fps 表示") }
                            TextButton(
                                onClick = { if (cast.active) vm.stopCast() else requestCast() },
                            ) { Text(if (cast.active) "画面共有を停止" else "iPhone へ画面を共有") }
                        }
                        ShutterButton(enabled = peer != null, onClick = vm::shutter)
                        Column(horizontalAlignment = Alignment.CenterHorizontally) {
                            OutlinedButton(onClick = { showPairing = !showPairing }) {
                                Text(if (showPairing && peer != null) "プレビューに戻る" else "ペアリング")
                            }
                            TextButton(onClick = { showDevices = true }) { Text("登録済みの端末") }
                        }
                    }
                }

                // ---------------- 右：写真
                PhotoPanel(vm, connected = peer != null, modifier = Modifier.weight(1f))
            }
        }
    }
}

@Composable
private fun StatusLine(peer: PeerInfo?, running: Boolean, message: String?) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Box(
            Modifier.size(12.dp).clip(CircleShape)
                .background(if (peer != null) Color(0xFF4CD964) else if (running) Color(0xFFFFC107) else Color.Red)
        )
        Spacer(Modifier.width(8.dp))
        Text(
            when {
                peer != null -> "${peer.name} と接続中（${peer.address}）"
                running -> "iPhone の接続を待っています"
                else -> "サーバー起動中…"
            },
            fontWeight = FontWeight.SemiBold,
        )
        Spacer(Modifier.weight(1f))
        if (message != null) Text(message, color = Accent, fontSize = 14.sp)
    }
}

@Composable
private fun PairingPanel(pin: String, hosts: List<String>, port: Int, onScan: () -> Unit) {
    Column(
        Modifier.fillMaxSize().padding(28.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("iPhone とペアリング", fontSize = 24.sp, fontWeight = FontWeight.Bold)
        Text("iPhone で AuraCam Link を開き「Aura とペアリング」をタップしてください", color = Color.LightGray)

        Row(
            horizontalArrangement = Arrangement.spacedBy(32.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Text("A. iPhone の QR を読む", fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.height(10.dp))
                Button(onClick = onScan, enabled = hosts.isNotEmpty()) { Text("📷 QR を読み取る") }
            }
            Box(Modifier.width(1.dp).height(90.dp).background(Color.DarkGray))
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Text("B. このコードを iPhone に入力", fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.height(6.dp))
                Text(
                    pin.chunked(3).joinToString(" "),
                    fontSize = 44.sp, fontWeight = FontWeight.Bold, color = Accent, letterSpacing = 4.sp,
                )
            }
        }

        if (hosts.isEmpty()) {
            Text("⚠ ネットワークに接続されていません。iPhone のテザリングか同じ Wi-Fi に接続してください。", color = Color(0xFFFFB4A9))
        } else {
            Text("待ち受け: ${hosts.joinToString(" / ")} : $port", color = Color.Gray, fontSize = 13.sp)
        }
    }
}

@Composable
private fun ShutterButton(enabled: Boolean, onClick: () -> Unit) {
    Box(
        Modifier.size(88.dp).clip(CircleShape)
            .border(BorderStroke(5.dp, if (enabled) Color.White else Color.DarkGray), CircleShape)
            .padding(9.dp).clip(CircleShape)
            .background(if (enabled) Color.White else Color.DarkGray)
            .clickable(enabled = enabled, onClick = onClick),
    )
}

@Composable
private fun FlashOverlay(trigger: Int) {
    val alpha = remember { Animatable(0f) }
    LaunchedEffect(trigger) {
        if (trigger == 0) return@LaunchedEffect
        // iPhone 純正カメラのように、一瞬黒く閉じてから戻る
        alpha.animateTo(1f, tween(60))
        alpha.animateTo(0f, tween(160))
    }
    if (alpha.value > 0f) Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = alpha.value)))
}

/** iPhone のカメラ映像（H.264）。TextureView に直接デコードし、縦横比を保って中央に置く */
@Composable
private fun H264Preview(decoder: H264Decoder, width: Int, height: Int, rotation: Int, onTap: (Float, Float) -> Unit) {
    val sideways = rotation % 180 != 0
    val shownW = if (sideways) height else width
    val shownH = if (sideways) width else height
    var mark by remember { mutableStateOf<Offset?>(null) }
    LaunchedEffect(mark) {
        if (mark != null) {
            delay(1200)
            mark = null
        }
    }
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        Box(
            Modifier.aspectRatio(shownW.toFloat() / shownH.coerceAtLeast(1))
                .pointerInput(Unit) {
                    detectTapGestures { pos ->
                        mark = pos
                        onTap(pos.x / size.width, pos.y / size.height)
                    }
                }
        ) {
            AndroidView(
                factory = { ctx ->
                    android.view.TextureView(ctx).apply {
                        surfaceTextureListener = object : android.view.TextureView.SurfaceTextureListener {
                            override fun onSurfaceTextureAvailable(st: android.graphics.SurfaceTexture, w: Int, h: Int) {
                                decoder.setSurface(android.view.Surface(st))
                                // つないだ直後：update の時点ではまだ大きさが 0 で回せていないので、ここで回す
                                applyRotation(this@apply, tag as? Int ?: 0)
                            }

                            override fun onSurfaceTextureSizeChanged(st: android.graphics.SurfaceTexture, w: Int, h: Int) {
                                applyRotation(this@apply, tag as? Int ?: 0)
                            }

                            override fun onSurfaceTextureDestroyed(st: android.graphics.SurfaceTexture): Boolean {
                                decoder.setSurface(null)
                                return true
                            }

                            override fun onSurfaceTextureUpdated(st: android.graphics.SurfaceTexture) = Unit
                        }
                    }
                },
                update = { v ->
                    v.tag = rotation
                    // 大きさが決まる前なら、決まった後（レイアウト後）に回す
                    v.post { applyRotation(v, v.tag as? Int ?: 0) }
                    applyRotation(v, rotation)
                },
                modifier = Modifier.fillMaxSize(),
            )
            mark?.let { m ->
                val half = with(LocalDensity.current) { 35.dp.toPx() }
                Box(
                    Modifier.offset { IntOffset((m.x - half).roundToInt(), (m.y - half).roundToInt()) }
                        .size(70.dp).border(1.5.dp, Color(0xFFFFD60A))
                )
            }
        }
    }
}

/**
 * TextureView はデコードした映像（センサーの向き）をビューいっぱいに引き伸ばすので、
 * 縦横を入れ替えるように伸ばし直してから回す
 */
private fun applyRotation(v: android.view.TextureView, rotation: Int) {
    val w = v.width.toFloat()
    val h = v.height.toFloat()
    if (w <= 0f || h <= 0f) return
    val m = android.graphics.Matrix()
    if (rotation % 180 != 0) m.postScale(h / w, w / h, w / 2, h / 2)
    m.postRotate(rotation.toFloat(), w / 2, h / 2)
    v.setTransform(m)
}

/** iPhone のカメラ映像。タップした点を画像上の 0〜1 の座標にして渡す（Fit の余白は除く） */
@Composable
private fun TappablePreview(bitmap: ImageBitmap, onTap: (Float, Float) -> Unit) {
    var mark by remember { mutableStateOf<Offset?>(null) }
    LaunchedEffect(mark) {
        if (mark != null) {
            delay(1200)
            mark = null
        }
    }
    Box(
        Modifier.fillMaxSize().pointerInput(bitmap.width, bitmap.height) {
            detectTapGestures { pos ->
                val scale = minOf(size.width / bitmap.width.toFloat(), size.height / bitmap.height.toFloat())
                val w = bitmap.width * scale
                val h = bitmap.height * scale
                val left = (size.width - w) / 2
                val top = (size.height - h) / 2
                val x = (pos.x - left) / w
                val y = (pos.y - top) / h
                if (x in 0f..1f && y in 0f..1f) {
                    mark = pos
                    onTap(x, y)
                }
            }
        }
    ) {
        Image(bitmap = bitmap, contentDescription = "iPhone のカメラ映像", contentScale = ContentScale.Fit,
            modifier = Modifier.fillMaxSize())
        mark?.let { m ->
            val d = LocalDensity.current
            val half = with(d) { 35.dp.toPx() }
            Box(
                Modifier.offset { IntOffset((m.x - half).roundToInt(), (m.y - half).roundToInt()) }
                    .size(70.dp).border(1.5.dp, Color(0xFFFFD60A))
            )
        }
    }
}

/** ペアリング済みの端末の一覧。端末ごとに解除できる（解除した端末はもう一度ペアリングが必要） */
@Composable
private fun PairedDevicesDialog(
    devices: List<PairedDevice>,
    connectedName: String?,
    onRemove: (String) -> Unit,
    onRemoveAll: () -> Unit,
    onDismiss: () -> Unit,
) {
    val format = remember { java.text.SimpleDateFormat("M/d HH:mm", java.util.Locale.JAPAN) }
    androidx.compose.material3.AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("登録済みの端末") },
        text = {
            Demo.TrackDialogWindow()
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                if (devices.isEmpty()) Text("まだ登録された端末はありません", color = Color.Gray)
                devices.sortedByDescending { it.lastSeenAt }.forEach { d ->
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text(d.name + if (d.name == connectedName) "（接続中）" else "")
                            Text("最後の接続 " + format.format(java.util.Date(d.lastSeenAt)),
                                style = MaterialTheme.typography.bodySmall, color = Color.Gray)
                        }
                        TextButton(onClick = { onRemove(d.token) }) { Text("解除") }
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text("閉じる") } },
        dismissButton = {
            if (devices.isNotEmpty()) TextButton(onClick = onRemoveAll) { Text("すべて解除", color = Color(0xFFFF6B6B)) }
        },
    )
}
