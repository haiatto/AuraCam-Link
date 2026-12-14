import Foundation

/// ユーザーが変えられるカメラの設定（UserDefaults に保存。ズームだけは起動時に 1x に戻す）
struct CameraSettings: Codable, Equatable {
    /// 表示倍率（0.5x / 1x / 2x …）
    var zoom: Double = 1
    /// 露出補正 (EV)
    var ev: Float = 0
    var aeLock = false
    /// "auto" / "manual"
    var exposureMode = "auto"
    var iso: Float = 100
    /// シャッタースピード（秒）
    var shutter: Double = 1.0 / 60
    /// "caf"（連続 AF）/ "saf"（タップ時に一回）/ "mf"
    var afMode = "caf"
    /// MF のレンズ位置 0（近）〜 1（遠）
    var lensPosition: Float = 0.5
    /// "auto" / "lock" / "daylight" / "cloudy" / "tungsten" / "fluorescent"
    var wbMode = "auto"
    /// 静音撮影（シャッター音を出さない）
    var silent = false

    static let wbPresets: [(id: String, label: String, kelvin: Float)] = [
        ("daylight", "晴天", 5500),
        ("cloudy", "曇天", 6500),
        ("tungsten", "電球", 3200),
        ("fluorescent", "蛍光灯", 4000),
    ]

    private static let key = "cameraSettings"

    static func load() -> CameraSettings {
        var s = UserDefaults.standard.data(forKey: key)
            .flatMap { try? JSONDecoder().decode(CameraSettings.self, from: $0) } ?? CameraSettings()
        s.zoom = 1
        // 撮影方法に Live Photo を足した版から、既定を Live Photo にする（一度だけ静音を解除）
        if !UserDefaults.standard.bool(forKey: "captureModeV2") {
            UserDefaults.standard.set(true, forKey: "captureModeV2")
            s.silent = false
            s.save()
        }
        return s
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: Self.key) }
    }
}

/// 今のカメラ（レンズ）で使える範囲
struct CameraCapabilities: Equatable {
    /// レンズ切替ボタンの表示倍率
    var lenses: [Double] = [1]
    var zoomMin: Double = 1
    var zoomMax: Double = 1
    /// 表示倍率 = videoZoomFactor × zoomMultiplier
    var zoomMultiplier: Double = 1
    var evMin: Float = -2
    var evMax: Float = 2
    var isoMin: Float = 0
    var isoMax: Float = 0
    var shutterMin: Double = 0
    var shutterMax: Double = 0
    var manualExposure = false
    var manualFocus = false
    var customWhiteBalance = false
    var flash = false
    /// "system"（iOS のシャッター音抑制）/ "video"（動画フレームから静止画を作る）
    var silent = "video"
}
