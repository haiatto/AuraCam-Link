package dev.auracam.aura

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.view.MotionEvent
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.FocusMeteringAction
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.GlobalHistogramBinarizer
import com.google.zxing.common.HybridBinarizer
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.math.roundToInt

private const val PREF_EXPOSURE = "qr_exposure_index"

/**
 * Aura のカメラで iPhone に表示された QR を読み取る。
 * カメラが使えない端末では onError を呼ぶ（その場合は 6 桁コードで接続する）。
 * iPhone の画面は白飛びしやすいので、露出補正を暗めにしてスライダーで調整できるようにする。
 */
@SuppressLint("ClickableViewAccessibility")
@Composable
fun QrScanner(
    onResult: (String) -> Boolean,
    onError: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val currentOnResult by rememberUpdatedState(onResult)
    val currentOnError by rememberUpdatedState(onError)

    var granted by remember {
        mutableStateOf(
            ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
        )
    }
    val launcher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { ok ->
        granted = ok
        if (!ok) currentOnError("カメラの使用が許可されませんでした。6 桁コードで接続してください")
    }
    LaunchedEffect(Unit) {
        if (!granted) launcher.launch(Manifest.permission.CAMERA)
    }

    if (!granted) {
        Box(modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Text("カメラの許可を待っています…", color = Color.LightGray)
        }
        return
    }

    val prefs = remember { context.getSharedPreferences("auracam", Context.MODE_PRIVATE) }
    var camera by remember { mutableStateOf<Camera?>(null) }
    // 露出補正：null = まだ不明、空 = 非対応
    var exposureRange by remember { mutableStateOf<IntRange?>(null) }
    var exposureIndex by remember { mutableFloatStateOf(0f) }

    val previewView = remember {
        PreviewView(context).apply { scaleType = PreviewView.ScaleType.FIT_CENTER }
    }

    DisposableEffect(lifecycleOwner) {
        val executor = Executors.newSingleThreadExecutor()
        val mainExecutor = ContextCompat.getMainExecutor(context)
        val future = ProcessCameraProvider.getInstance(context)
        var provider: ProcessCameraProvider? = null
        var finished = false

        future.addListener({
            val p = runCatching { future.get() }.getOrNull()
            if (p == null) {
                currentOnError("カメラを初期化できませんでした。6 桁コードで接続してください")
                return@addListener
            }
            provider = p
            val infos = p.availableCameraInfos
            if (infos.isEmpty()) {
                currentOnError("この端末ではアプリからカメラを使えません。6 桁コードで接続してください")
                return@addListener
            }
            val selector = if (runCatching { p.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA) }.getOrDefault(false)) {
                CameraSelector.DEFAULT_BACK_CAMERA
            } else {
                infos.first().cameraSelector
            }

            val preview = Preview.Builder().build()
            preview.setSurfaceProvider(previewView.surfaceProvider)

            val decoder = QrDecoder()
            val analysis = ImageAnalysis.Builder()
                .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                .build()
            analysis.setAnalyzer(executor) { image ->
                try {
                    if (!finished) {
                        val text = decoder.decode(image)
                        if (text != null && text.startsWith("auracam://")) {
                            mainExecutor.execute {
                                if (!finished && currentOnResult(text)) finished = true
                            }
                        }
                    }
                } finally {
                    image.close()
                }
            }

            try {
                p.unbindAll()
                val cam = p.bindToLifecycle(lifecycleOwner, selector, preview, analysis)
                camera = cam
                val state = cam.cameraInfo.exposureState
                if (state.isExposureCompensationSupported) {
                    val range = state.exposureCompensationRange.lower..state.exposureCompensationRange.upper
                    // 初回は範囲の下側 2/3 あたり（暗め）から始める
                    val initial = prefs.getInt(PREF_EXPOSURE, range.first * 2 / 3).coerceIn(range)
                    exposureRange = range
                    exposureIndex = initial.toFloat()
                    cam.cameraControl.setExposureCompensationIndex(initial)
                } else {
                    exposureRange = IntRange.EMPTY
                }
                // タップした所に露出とピントを合わせる
                previewView.setOnTouchListener { v, ev ->
                    if (ev.action == MotionEvent.ACTION_UP) {
                        val point = previewView.meteringPointFactory.createPoint(ev.x, ev.y)
                        val action = FocusMeteringAction.Builder(point)
                            .setAutoCancelDuration(5, TimeUnit.SECONDS)
                            .build()
                        runCatching { cam.cameraControl.startFocusAndMetering(action) }
                        v.performClick()
                    }
                    true
                }
            } catch (e: Exception) {
                currentOnError("カメラを起動できません（${e.message}）。6 桁コードで接続してください")
            }
        }, mainExecutor)

        onDispose {
            finished = true
            runCatching { provider?.unbindAll() }
            executor.shutdown()
        }
    }

    Box(modifier.fillMaxSize()) {
        AndroidView(factory = { previewView }, modifier = Modifier.fillMaxSize())
        val range = exposureRange
        Column(
            Modifier
                .align(Alignment.TopCenter)
                .padding(12.dp)
                .background(Color.Black.copy(alpha = 0.55f), RoundedCornerShape(12.dp))
                .padding(horizontal = 14.dp, vertical = 6.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            when {
                range == null -> Unit
                range.isEmpty() -> Text("この端末は露出調整に対応していません", color = Color.LightGray, fontSize = 12.sp)
                else -> {
                    Text("露出 ${exposureIndex.roundToInt()}（タップした所に合わせます）", color = Color.White, fontSize = 12.sp)
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text("暗く", color = Color.LightGray, fontSize = 12.sp)
                        Slider(
                            value = exposureIndex,
                            onValueChange = { v ->
                                val i = v.roundToInt()
                                exposureIndex = i.toFloat()
                                camera?.cameraControl?.setExposureCompensationIndex(i)
                            },
                            onValueChangeFinished = {
                                prefs.edit().putInt(PREF_EXPOSURE, exposureIndex.roundToInt()).apply()
                            },
                            valueRange = range.first.toFloat()..range.last.toFloat(),
                            steps = (range.last - range.first - 1).coerceAtLeast(0),
                            modifier = Modifier.width(260.dp),
                        )
                        Text("明るく", color = Color.LightGray, fontSize = 12.sp)
                    }
                }
            }
        }
    }
}

/** CameraX の YUV 画像から QR を読む（Y プレーンだけ使う） */
private class QrDecoder {
    private val reader = MultiFormatReader().apply {
        setHints(
            mapOf(
                DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
                DecodeHintType.TRY_HARDER to true,
            )
        )
    }

    fun decode(image: ImageProxy): String? {
        val plane = image.planes[0]
        val buffer = plane.buffer
        val rowStride = plane.rowStride
        val width = image.width
        val height = image.height
        val data = ByteArray(rowStride * height)
        buffer.rewind()
        buffer.get(data, 0, minOf(buffer.remaining(), data.size))
        val source = PlanarYUVLuminanceSource(data, rowStride, height, 0, 0, width, height, false)
        // HybridBinarizer で読めなければ、画像全体のヒストグラムで二値化する方式でも試す
        return tryDecode(BinaryBitmap(HybridBinarizer(source)))
            ?: tryDecode(BinaryBitmap(GlobalHistogramBinarizer(source)))
    }

    private fun tryDecode(bitmap: BinaryBitmap): String? = try {
        reader.decodeWithState(bitmap).text
    } catch (e: Exception) {
        null
    } finally {
        reader.reset()
    }
}
