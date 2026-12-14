package dev.auracam.aura

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.json.JSONObject
import kotlin.math.ln
import kotlin.math.pow
import kotlin.math.roundToInt

/** iPhone のカメラで使える範囲（cameraState.caps） */
data class CameraCaps(
    val lenses: List<Double> = listOf(1.0),
    val zoomMin: Double = 1.0,
    val zoomMax: Double = 1.0,
    val evMin: Float = -2f,
    val evMax: Float = 2f,
    val isoMin: Float = 0f,
    val isoMax: Float = 0f,
    val shutterMin: Double = 0.0,
    val shutterMax: Double = 0.0,
    val manualExposure: Boolean = false,
    val manualFocus: Boolean = false,
    val customWhiteBalance: Boolean = false,
    val flash: Boolean = false,
    /** "system" / "video" */
    val silent: String = "video",
)

/** iPhone のカメラの今の設定（cameraState） */
data class CameraState(
    val caps: CameraCaps = CameraCaps(),
    val zoom: Double = 1.0,
    val ev: Float = 0f,
    val aeLock: Boolean = false,
    val exposureMode: String = "auto",
    val iso: Float = 100f,
    val shutter: Double = 1.0 / 60,
    val afMode: String = "caf",
    val lensPosition: Float = 0.5f,
    val wbMode: String = "auto",
    val flash: String = "off",
    val silent: Boolean = false,
    val position: String = "back",
) {
    companion object {
        fun parse(o: JSONObject): CameraState {
            val c = o.optJSONObject("caps") ?: JSONObject()
            val lensArray = c.optJSONArray("lenses")
            val lenses = if (lensArray == null) listOf(1.0) else List(lensArray.length()) { lensArray.optDouble(it, 1.0) }
            val caps = CameraCaps(
                lenses = lenses,
                zoomMin = c.optDouble("zoomMin", 1.0),
                zoomMax = c.optDouble("zoomMax", 1.0),
                evMin = c.optDouble("evMin", -2.0).toFloat(),
                evMax = c.optDouble("evMax", 2.0).toFloat(),
                isoMin = c.optDouble("isoMin", 0.0).toFloat(),
                isoMax = c.optDouble("isoMax", 0.0).toFloat(),
                shutterMin = c.optDouble("shutterMin", 0.0),
                shutterMax = c.optDouble("shutterMax", 0.0),
                manualExposure = c.optBoolean("manualExposure"),
                manualFocus = c.optBoolean("manualFocus"),
                customWhiteBalance = c.optBoolean("customWhiteBalance"),
                flash = c.optBoolean("flash"),
                silent = c.optString("silent", "video"),
            )
            return CameraState(
                caps = caps,
                zoom = o.optDouble("zoom", 1.0),
                ev = o.optDouble("ev", 0.0).toFloat(),
                aeLock = o.optBoolean("aeLock"),
                exposureMode = o.optString("exposureMode", "auto"),
                iso = o.optDouble("iso", 100.0).toFloat(),
                shutter = o.optDouble("shutter", 1.0 / 60),
                afMode = o.optString("afMode", "caf"),
                lensPosition = o.optDouble("lensPosition", 0.5).toFloat(),
                wbMode = o.optString("wbMode", "auto"),
                flash = o.optString("flash", "off"),
                silent = o.optBoolean("silent"),
                position = o.optString("position", "back"),
            )
        }
    }
}

private val WB_OPTIONS = listOf(
    "auto" to "オート", "lock" to "ロック",
    "daylight" to "晴天", "cloudy" to "曇天", "tungsten" to "電球", "fluorescent" to "蛍光灯",
)

fun zoomLabel(z: Double): String =
    if (z < 1 || z % 1.0 != 0.0) "%.1fx".format(z) else "${z.toInt()}x"

private fun shutterLabel(s: Double): String =
    if (s >= 0.5) "%.1f秒".format(s) else "1/${(1 / s).roundToInt()}"

/**
 * iPhone のカメラ操作パネル。上段で項目を選び、下段にその操作を出す。
 * onChange には camera メッセージに入れるキーと値を渡す。
 */
@Composable
fun CameraControlPanel(state: CameraState?, enabled: Boolean, onChange: (Map<String, Any>) -> Unit) {
    var tab by remember { mutableIntStateOf(0) }
    val s = state ?: CameraState()
    val on = enabled && state != null
    val tabs = listOf(
        "ズーム ${zoomLabel(s.zoom)}",
        if (s.exposureMode == "manual") "露出 M" else "露出 %+.1f".format(s.ev),
        "AF ${mapOf("caf" to "C", "saf" to "S", "mf" to "MF")[s.afMode] ?: ""}",
        "WB ${WB_OPTIONS.firstOrNull { it.first == s.wbMode }?.second ?: ""}",
        "その他",
    )
    Column(Modifier.fillMaxWidth()) {
        Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            tabs.forEachIndexed { i, label ->
                FilterChip(selected = tab == i, onClick = { tab = i }, enabled = on, label = { Text(label, fontSize = 13.sp) })
            }
        }
        Spacer(Modifier.height(4.dp))
        Row(
            Modifier.fillMaxWidth().height(52.dp).horizontalScroll(rememberScrollState()),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            when (tab) {
                0 -> {
                    s.caps.lenses.forEach { z ->
                        FilterChip(selected = s.zoom in (z - 0.05)..(z + 0.05), onClick = { onChange(mapOf("zoom" to z)) },
                            enabled = on, label = { Text(zoomLabel(z)) })
                    }
                    if (s.caps.zoomMax > s.caps.zoomMin) {
                        // 倍率は対数で動かすと広角側も望遠側も扱いやすい
                        val lo = ln(s.caps.zoomMin).toFloat()
                        val hi = ln(s.caps.zoomMax).toFloat()
                        RemoteSlider(ln(s.zoom).toFloat(), lo..hi, on, Modifier.width(300.dp)) { v ->
                            onChange(mapOf("zoom" to Math.E.pow(v.toDouble()), "ramp" to false))
                        }
                    }
                }
                1 -> {
                    FilterChip(selected = s.exposureMode == "auto", enabled = on,
                        onClick = { onChange(mapOf("exposureMode" to "auto")) }, label = { Text("オート") })
                    if (s.caps.manualExposure) {
                        FilterChip(selected = s.exposureMode == "manual", enabled = on,
                            onClick = { onChange(mapOf("exposureMode" to "manual")) }, label = { Text("マニュアル") })
                    }
                    if (s.exposureMode == "manual") {
                        Text("ISO ${s.iso.roundToInt()}", fontSize = 13.sp)
                        RemoteSlider(s.iso, s.caps.isoMin..maxOf(s.caps.isoMax, s.caps.isoMin + 1), on, Modifier.width(170.dp)) {
                            onChange(mapOf("exposureMode" to "manual", "iso" to it))
                        }
                        Text(shutterLabel(s.shutter), fontSize = 13.sp)
                        val lo = ln(maxOf(s.caps.shutterMin, 1e-6)).toFloat()
                        val hi = ln(maxOf(s.caps.shutterMax, s.caps.shutterMin * 2)).toFloat()
                        RemoteSlider(ln(s.shutter).toFloat(), lo..hi, on, Modifier.width(170.dp)) {
                            onChange(mapOf("exposureMode" to "manual", "shutter" to Math.E.pow(it.toDouble())))
                        }
                    } else {
                        FilterChip(selected = s.aeLock, enabled = on,
                            onClick = { onChange(mapOf("aeLock" to !s.aeLock)) }, label = { Text("AE ロック") })
                    }
                    Text("EV %+.1f".format(s.ev), fontSize = 13.sp)
                    RemoteSlider(s.ev, s.caps.evMin..s.caps.evMax, on, Modifier.width(170.dp)) {
                        onChange(mapOf("ev" to (it * 3).roundToInt() / 3.0))
                    }
                    TextButton(onClick = { onChange(mapOf("ev" to 0.0)) }, enabled = on) { Text("EV 0") }
                }
                2 -> {
                    listOf("caf" to "C-AF（連続）", "saf" to "S-AF（タップ時）").forEach { (id, label) ->
                        FilterChip(selected = s.afMode == id, enabled = on, onClick = { onChange(mapOf("afMode" to id)) },
                            label = { Text(label) })
                    }
                    if (s.caps.manualFocus) {
                        FilterChip(selected = s.afMode == "mf", enabled = on, onClick = { onChange(mapOf("afMode" to "mf")) },
                            label = { Text("MF") })
                    }
                    if (s.afMode == "mf") {
                        Text("近", fontSize = 13.sp)
                        RemoteSlider(s.lensPosition, 0f..1f, on, Modifier.width(260.dp)) {
                            onChange(mapOf("afMode" to "mf", "lensPosition" to it))
                        }
                        Text("遠", fontSize = 13.sp)
                    } else {
                        Text("映像をタップした所に合わせます", color = Color.Gray, fontSize = 13.sp)
                    }
                }
                3 -> WB_OPTIONS
                    .filter { (id, _) -> s.caps.customWhiteBalance || id == "auto" || id == "lock" }
                    .forEach { (id, label) ->
                        FilterChip(selected = s.wbMode == id, enabled = on, onClick = { onChange(mapOf("wbMode" to id)) },
                            label = { Text(label) })
                    }
                else -> {
                    if (s.caps.flash) {
                        Text("フラッシュ", fontSize = 13.sp)
                        listOf("off" to "オフ", "auto" to "オート", "on" to "オン").forEach { (id, label) ->
                            FilterChip(selected = s.flash == id, enabled = on, onClick = { onChange(mapOf("flash" to id)) },
                                label = { Text(label) })
                        }
                    }
                    FilterChip(selected = s.silent, enabled = on, onClick = { onChange(mapOf("silent" to !s.silent)) },
                        label = { Text(if (s.caps.silent == "video") "静音撮影（低解像度）" else "静音撮影") })
                    FilterChip(selected = false, enabled = on,
                        onClick = { onChange(mapOf("position" to if (s.position == "back") "front" else "back")) },
                        label = { Text(if (s.position == "back") "前面カメラへ" else "背面カメラへ") })
                }
            }
        }
    }
}

/**
 * iPhone から届く値を表示しつつ、動かしている間は手元の値を優先するスライダー
 * （iPhone から戻ってくる値で指の下のつまみが跳ねないように）
 */
@Composable
private fun RemoteSlider(
    remote: Float,
    range: ClosedFloatingPointRange<Float>,
    enabled: Boolean,
    modifier: Modifier,
    onChange: (Float) -> Unit,
) {
    var dragging by remember { mutableStateOf(false) }
    var local by remember { mutableFloatStateOf(remote) }
    Slider(
        value = (if (dragging) local else remote).coerceIn(range),
        onValueChange = {
            dragging = true
            local = it
            onChange(it)
        },
        onValueChangeFinished = { dragging = false },
        valueRange = range,
        enabled = enabled,
        modifier = modifier,
    )
}
