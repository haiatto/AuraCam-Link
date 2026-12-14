package dev.auracam.aura

import android.app.Activity
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.itemsIndexed
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import coil3.compose.AsyncImage
import kotlinx.coroutines.launch

private val Danger = Color(0xFFFF6B6B)

/** 写真の欄。「Aura の写真」と「iPhone の写真」を同じ作り（一覧・選択モード・全画面）で見せる */
@Composable
internal fun PhotoPanel(vm: MainViewModel, connected: Boolean, modifier: Modifier) {
    var tab by remember { mutableIntStateOf(0) }
    val gallery by vm.gallery.collectAsState()
    val demoScene by Demo.scene.collectAsState()
    LaunchedEffect(demoScene) { if (Demo.enabled) tab = if (demoScene.startsWith("iphone")) 1 else 0 }
    Column(modifier.fillMaxHeight()) {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            FilterChip(selected = tab == 0, onClick = { tab = 0 }, label = { Text("Aura の写真 (${gallery.size})", fontSize = 15.sp) },
                modifier = Modifier.heightIn(min = 44.dp))
            FilterChip(selected = tab == 1, onClick = { tab = 1 }, label = { Text("iPhone の写真", fontSize = 15.sp) },
                modifier = Modifier.heightIn(min = 44.dp))
        }
        Spacer(Modifier.height(10.dp))
        // タブを切り替えると選択モードは抜ける
        if (tab == 0) AuraGallery(vm, connected) else IphoneGallery(vm, connected)
    }
}

// ------------------------------------------------------------------ Aura の写真

@Composable
private fun AuraGallery(vm: MainViewModel, connected: Boolean) {
    val gallery by vm.gallery.collectAsState()
    var selecting by remember { mutableStateOf(false) }
    var selected by remember { mutableStateOf(emptySet<Uri>()) }
    var viewerAt by remember { mutableStateOf<Int?>(null) }
    var confirmDelete by remember { mutableStateOf<List<Uri>?>(null) }

    val demoScene by Demo.scene.collectAsState()
    LaunchedEffect(demoScene, gallery.size) {
        if (!Demo.enabled || gallery.isEmpty()) return@LaunchedEffect
        selecting = demoScene == "select"
        selected = if (selecting) gallery.take(3).map { it.uri }.toSet() else emptySet()
        viewerAt = if (demoScene == "viewer") 1 else null
    }

    // 一覧が変わったら（削除など）、もう無い写真は選択から外す
    LaunchedEffect(gallery) {
        val alive = gallery.map { it.uri }.toSet()
        selected = selected.filterTo(mutableSetOf()) { it in alive }
    }

    val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(30)) { uris ->
        vm.sendToIphone(uris)
    }
    // 再インストール前に保存した写真などは、Android の確認画面を通してから消す
    val deleteRequest by vm.deleteRequest.collectAsState()
    val deleteLauncher = rememberLauncherForActivityResult(ActivityResultContracts.StartIntentSenderForResult()) { r ->
        vm.onDeleteRequestDone(r.resultCode == Activity.RESULT_OK)
    }
    LaunchedEffect(deleteRequest) {
        deleteRequest?.let { deleteLauncher.launch(IntentSenderRequest.Builder(it).build()) }
    }

    GalleryToolbar(
        selecting = selecting,
        count = selected.size,
        onStart = { selecting = true },
        onCancel = { selecting = false; selected = emptySet() },
        idle = {
            OutlinedButton(
                onClick = { picker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) },
                enabled = connected, modifier = BigButton,
            ) { Text("ほかの写真から送る") }
        },
        actions = {
            Button(
                onClick = {
                    vm.sendToIphone(gallery.map { it.uri }.filter { it in selected })
                    selecting = false; selected = emptySet()
                },
                enabled = connected && selected.isNotEmpty(), modifier = BigButton,
            ) { Text("iPhone に送る") }
            OutlinedButton(
                onClick = { confirmDelete = gallery.map { it.uri }.filter { it in selected } },
                enabled = selected.isNotEmpty(), modifier = BigButton,
            ) { Text("削除", color = if (selected.isNotEmpty()) Danger else Color.Gray) }
        },
    )
    if (!connected) Hint("iPhone が接続されていません（送るには接続が必要です）")
    if (gallery.isEmpty()) Hint("まだ写真がありません。\niPhone で撮影するか、Aura からシャッターを押してください。")

    PhotoGrid(
        items = gallery,
        key = { it.uri.toString() },
        selecting = selecting,
        isSelected = { it.uri in selected },
        onClick = { i, item ->
            if (selecting) {
                val u = item.uri
                selected = if (u in selected) selected - u else selected + u
            } else viewerAt = i
        },
    ) { item ->
        AsyncImage(model = item.uri, contentDescription = item.name, contentScale = ContentScale.Crop,
            modifier = Modifier.fillMaxSize())
    }

    viewerAt?.let { start ->
        PhotoViewer(
            items = gallery,
            initial = start,
            title = { it.name },
            onDismiss = { viewerAt = null },
            page = { item ->
                AsyncImage(model = item.uri, contentDescription = item.name, contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxSize())
            },
            actions = { item ->
                Button(onClick = { item?.let { vm.sendToIphone(listOf(it.uri)) } },
                    enabled = connected && item != null, modifier = BigButton) { Text("iPhone に送る") }
                OutlinedButton(onClick = { item?.let { confirmDelete = listOf(it.uri) } },
                    enabled = item != null, modifier = BigButton) { Text("削除", color = Danger) }
            },
        )
    }

    confirmDelete?.let { uris ->
        AlertDialog(
            onDismissRequest = { confirmDelete = null },
            title = { Text(if (uris.size == 1) "この写真を削除しますか？" else "${uris.size} 枚の写真を削除しますか？") },
            text = { Text("Aura から削除します。iPhone のフォトにある写真は消えません。") },
            confirmButton = {
                Button(
                    onClick = {
                        vm.deletePhotos(uris)
                        confirmDelete = null
                        if (selecting) { selecting = false; selected = emptySet() }
                    },
                    colors = ButtonDefaults.buttonColors(containerColor = Danger),
                    modifier = BigButton,
                ) { Text("削除", color = Color.Black) }
            },
            dismissButton = { TextButton(onClick = { confirmDelete = null }, modifier = BigButton) { Text("キャンセル") } },
        )
    }
}

// ------------------------------------------------------------------ iPhone の写真

@Composable
private fun IphoneGallery(vm: MainViewModel, connected: Boolean) {
    val library by vm.library.collectAsState()
    val loading by vm.libraryLoading.collectAsState()
    val hasMore by vm.libraryHasMore.collectAsState()
    val importing by vm.importing.collectAsState()
    val imported by vm.imported.collectAsState()
    val previews by vm.previews.collectAsState()
    var selecting by remember { mutableStateOf(false) }
    var selected by remember { mutableStateOf(emptySet<String>()) }
    var viewerAt by remember { mutableStateOf<Int?>(null) }

    fun selectable(id: String) = id !in imported && id !in importing

    val demoScene by Demo.scene.collectAsState()
    LaunchedEffect(demoScene, library.size) {
        if (Demo.enabled && library.isNotEmpty()) viewerAt = if (demoScene == "iphoneViewer") 2 else null
    }

    GalleryToolbar(
        selecting = selecting,
        count = selected.size,
        onStart = { selecting = true },
        onCancel = { selecting = false; selected = emptySet() },
        idle = {
            OutlinedButton(onClick = { vm.loadLibrary(reset = true) }, enabled = connected && !loading,
                modifier = BigButton) { Text("再読み込み") }
        },
        actions = {
            Button(
                onClick = {
                    vm.importFromIphone(selected)
                    selecting = false; selected = emptySet()
                },
                enabled = connected && selected.isNotEmpty(), modifier = BigButton,
            ) { Text("Aura に取り込む") }
        },
    )
    if (!connected) Hint("iPhone が接続されていません")

    PhotoGrid(
        items = library,
        key = { it.id },
        selecting = selecting,
        isSelected = { it.id in selected },
        badge = { t ->
            val id = t.id
            when {
                id in imported -> "✓済"
                id in importing -> "…"
                else -> null
            }
        },
        onClick = { i, t ->
            val id = t.id
            if (selecting) {
                if (selectable(id)) selected = if (id in selected) selected - id else selected + id
            } else viewerAt = i
        },
        footer = {
            when {
                loading -> CircularProgressIndicator()
                hasMore && connected -> TextButton(onClick = { vm.loadLibrary(reset = false) }, modifier = BigButton) {
                    Text("もっと読み込む")
                }
            }
        },
    ) { t ->
        Image(bitmap = t.bitmap, contentDescription = null, contentScale = ContentScale.Crop,
            modifier = Modifier.fillMaxSize())
    }

    viewerAt?.let { start ->
        PhotoViewer(
            items = library,
            initial = start,
            title = { "" },
            onDismiss = { viewerAt = null },
            onPage = { i ->
                // 今のページを先に、次に両隣を大きめの画像で取り寄せる
                library.getOrNull(i)?.let { vm.requestPreview(it.id) }
                library.getOrNull(i + 1)?.let { vm.requestPreview(it.id) }
                library.getOrNull(i - 1)?.let { vm.requestPreview(it.id) }
                // 最後の方まで来たら続きを読み込む
                if (i >= library.size - 5 && hasMore && !loading && connected) vm.loadLibrary(reset = false)
            },
            page = { t ->
                val big = previews[t.id]
                Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                    Image(bitmap = big ?: t.bitmap, contentDescription = null, contentScale = ContentScale.Fit,
                        modifier = Modifier.fillMaxSize())
                    if (big == null && connected) CircularProgressIndicator(Modifier.align(Alignment.BottomCenter).padding(24.dp))
                }
            },
            actions = { t ->
                val id = t?.id
                val label = when (id) {
                    null -> "Aura に取り込む"
                    in imported -> "✓ 取り込み済み"
                    in importing -> "取り込み中…"
                    else -> "Aura に取り込む"
                }
                Button(onClick = { id?.let(vm::importFromIphone) },
                    enabled = connected && id != null && selectable(id), modifier = BigButton) { Text(label) }
            },
        )
    }
}

// ------------------------------------------------------------------ 共通部品

/** 視線やコントローラーでも押しやすいよう、ボタンは大きめにする */
private val BigButton = Modifier.heightIn(min = 52.dp)

@Composable
private fun Hint(text: String) {
    Text(text, color = Color.Gray, fontSize = 14.sp, modifier = Modifier.padding(bottom = 8.dp))
}

/** 一覧の上のボタン列。ふだんは「選択」、選択モードでは「N 枚選択中」と操作ボタン、「キャンセル」 */
@Composable
private fun GalleryToolbar(
    selecting: Boolean,
    count: Int,
    onStart: () -> Unit,
    onCancel: () -> Unit,
    idle: @Composable RowScope.() -> Unit,
    actions: @Composable RowScope.() -> Unit,
) {
    Row(
        Modifier.fillMaxWidth().padding(bottom = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (selecting) {
            Text(if (count == 0) "写真をタップして選択" else "$count 枚選択中", fontWeight = FontWeight.SemiBold,
                modifier = Modifier.weight(1f))
            actions()
            TextButton(onClick = onCancel, modifier = BigButton) { Text("キャンセル") }
        } else {
            FilledTonalButton(onClick = onStart, modifier = BigButton) { Text("選択") }
            idle()
        }
    }
}

/** 正方形のサムネイルの一覧。選択モードでは右上に選択の丸を出す */
@Composable
private fun <T> PhotoGrid(
    items: List<T>,
    key: (T) -> Any,
    selecting: Boolean,
    isSelected: (T) -> Boolean,
    onClick: (Int, T) -> Unit,
    badge: (T) -> String? = { null },
    footer: @Composable () -> Unit = {},
    thumb: @Composable (T) -> Unit,
) {
    val shape = RoundedCornerShape(8.dp)
    LazyVerticalGrid(
        columns = GridCells.Adaptive(120.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        // 一覧はその時点のリストそのものを渡す（件数と中身がずれると、再読み込みで空になった瞬間に落ちる）
        itemsIndexed(items, key = { _, item -> key(item) }) { i, item ->
            val sel = selecting && isSelected(item)
            Box(
                Modifier.aspectRatio(1f).clip(shape)
                    .then(if (sel) Modifier.border(3.dp, Accent, shape) else Modifier)
                    .clickable { onClick(i, item) }
            ) {
                Box(Modifier.fillMaxSize().padding(if (sel) 3.dp else 0.dp)) { thumb(item) }
                val mark = badge(item)
                mark?.let { text ->
                    Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.45f)), contentAlignment = Alignment.Center) {
                        Text(text, fontSize = 26.sp, color = Color.White, fontWeight = FontWeight.Bold)
                    }
                }
                if (selecting && mark == null) {
                    Box(
                        Modifier.align(Alignment.TopEnd).padding(6.dp).size(28.dp).clip(CircleShape)
                            .background(if (sel) Accent else Color.Black.copy(alpha = 0.35f))
                            .border(2.dp, Color.White, CircleShape),
                        contentAlignment = Alignment.Center,
                    ) { if (sel) Text("✓", color = Color.Black, fontWeight = FontWeight.Bold, fontSize = 15.sp) }
                }
            }
        }
        item(span = { GridItemSpan(maxLineSpan) }) {
            Box(Modifier.fillMaxWidth().padding(8.dp), contentAlignment = Alignment.Center) { footer() }
        }
    }
}

/**
 * 全画面表示。左右スワイプ（または左右の ‹ › ボタン）で前後の写真へ。
 * 下に今の写真への操作ボタンを並べる。写真が無くなったら（削除など）閉じる
 */
@Composable
private fun <T> PhotoViewer(
    items: List<T>,
    initial: Int,
    title: (T) -> String,
    onDismiss: () -> Unit,
    onPage: (Int) -> Unit = {},
    page: @Composable (T) -> Unit,
    actions: @Composable RowScope.(T?) -> Unit,
) {
    val count = items.size
    LaunchedEffect(count) { if (count == 0) onDismiss() }
    if (count == 0) return
    val pager = rememberPagerState(initialPage = initial.coerceIn(0, count - 1)) { count }
    val scope = rememberCoroutineScope()
    val current = pager.currentPage.coerceIn(0, count - 1)
    LaunchedEffect(current, count) { onPage(current) }

    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Demo.TrackDialogWindow()
        Box(Modifier.fillMaxSize().background(Color.Black)) {
            HorizontalPager(state = pager, key = { it }, beyondViewportPageCount = 1, modifier = Modifier.fillMaxSize()) { i ->
                items.getOrNull(i)?.let { page(it) }
            }

            // 上：閉じる・何枚目か
            Row(
                Modifier.fillMaxWidth().background(Color.Black.copy(alpha = 0.5f)).padding(horizontal = 12.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                TextButton(onClick = onDismiss, modifier = BigButton) { Text("✕ 閉じる", fontSize = 17.sp) }
                Spacer(Modifier.width(12.dp))
                Text("${current + 1} / $count", color = Color.White, fontSize = 17.sp)
                Spacer(Modifier.width(12.dp))
                Text(items.getOrNull(current)?.let(title) ?: "", color = Color.Gray, fontSize = 14.sp, maxLines = 1, modifier = Modifier.weight(1f))
            }

            // 左右：前後へ
            if (current > 0) ArrowButton("‹", Modifier.align(Alignment.CenterStart)) {
                scope.launch { pager.animateScrollToPage(current - 1) }
            }
            if (current < count - 1) ArrowButton("›", Modifier.align(Alignment.CenterEnd)) {
                scope.launch { pager.animateScrollToPage(current + 1) }
            }

            // 下：この写真への操作
            Row(
                Modifier.align(Alignment.BottomCenter).fillMaxWidth().background(Color.Black.copy(alpha = 0.5f))
                    .padding(PaddingValues(horizontal = 16.dp, vertical = 12.dp)),
                horizontalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterHorizontally),
                verticalAlignment = Alignment.CenterVertically,
            ) { actions(items.getOrNull(current)) }
        }
    }
}

@Composable
private fun ArrowButton(text: String, modifier: Modifier, onClick: () -> Unit) {
    Box(
        modifier.padding(12.dp).size(72.dp).clip(CircleShape)
            .background(Color.Black.copy(alpha = 0.45f)).clickable(onClick = onClick),
        contentAlignment = Alignment.Center,
    ) { Text(text, color = Color.White, fontSize = 44.sp) }
}
