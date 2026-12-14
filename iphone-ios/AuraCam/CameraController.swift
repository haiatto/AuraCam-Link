import AVFoundation
import CoreImage
import UIKit

/// AVFoundation のカメラ。写真撮影と、Aura へのライブプレビュー用フレーム生成を行う。
/// ズーム・露出・フォーカス・ホワイトバランス・静音撮影もここで扱う。
final class CameraController: NSObject, ObservableObject {
    let session = AVCaptureSession()

    @Published private(set) var isRunning = false
    @Published private(set) var authorized = false
    @Published var flashMode: AVCaptureDevice.FlashMode = .off { didSet { onStateChanged?() } }
    @Published private(set) var settings = CameraSettings.load()
    @Published private(set) var capabilities = CameraCapabilities()
    @Published private(set) var isFront = false
    /// 次の撮影が Live Photo になるか（LIVE 表示用）
    @Published private(set) var liveReady = false
    private var liveObservations: [NSKeyValueObservation] = []

    /// シャッターが切れた瞬間（画面フラッシュ用）
    var onShutter: (() -> Void)?
    /// Aura に送るプレビュー JPEG
    /// Aura に送るプレビュー（VideoPacket 形式のフレーム, キーフレームか）
    var onPreviewFrame: (@Sendable (Data, Bool) -> Void)?
    /// プレビューの形式・解像度・表示で回す角度が決まった（Aura に videoConfig を送る）
    var onVideoConfig: (@Sendable (String, Int, Int, Int) -> Void)?
    /// 設定や使える範囲が変わった（Aura に cameraState を送る）
    var onStateChanged: (() -> Void)?

    private let sessionQueue = DispatchQueue(label: "auracam.camera.session")
    private let videoQueue = DispatchQueue(label: "auracam.camera.video")
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private var position: AVCaptureDevice.Position = .back
    private var configured = false

    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    /// 写真・プレビュー映像の回転角（Aura からのタップ座標の変換に使う）
    private var outputRotation: CGFloat = 90
    /// Live Photo の撮影中：静止画と動画（そろったら onLivePhotoReady）
    private var pendingLive: [Int64: (photo: Data?, movie: URL?)] = [:]
    /// 写真を撮った（データ, Aura のシャッターか, Live Photo か）
    var onPhotoCaptured: ((Data, Bool, Bool) -> Void)?
    /// 調査用の 1 行ログ（Aura の logcat に出す）
    var onDebug: ((String) -> Void)?
    /// Live Photo の静止画と動画（失敗時は nil）がそろった（写真ライブラリに保存する用）
    var onLivePhotoReady: ((Data, URL?) -> Void)?

    /// Live Photo で撮る（静音撮影がオフのとき。純正カメラでは Live Photo のほうがシャッター音が控えめ）
    var livePhoto: Bool {
        get { UserDefaults.standard.object(forKey: "livePhotoCapture") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "livePhotoCapture"); objectWillChange.send() }
    }

    /// 撮影方法："silent"（動画の 1 コマ）/ "photo"（通常の写真）/ "live"（Live Photo）
    var captureMode: String {
        settings.silent ? "silent" : (livePhoto ? "live" : "photo")
    }

    func setCaptureMode(_ mode: String) {
        livePhoto = mode == "live"
        update { $0.silent = mode == "silent" }
        sessionQueue.async { self.updateLiveReady() }
    }

    /// sessionQueue 上で呼ぶ
    private func updateLiveReady() {
        let ready = livePhoto && photoOutput.isLivePhotoCaptureEnabled
        DispatchQueue.main.async { if self.liveReady != ready { self.liveReady = ready } }
    }

    var livePhotoSupported: Bool { photoOutput.isLivePhotoCaptureSupported }
    private var _streamRotation = 90

    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let lock = NSLock()
    private var _streaming = false
    private var lastFrame: CFTimeInterval = 0
    private var pendingRemote: [Int64: Bool] = [:]
    /// 静音撮影（動画フレーム方式）の待ち。値はリモートシャッターか
    private var pendingSilent: [Bool] = []

    /// プレビューの最大辺（px）と fps
    var previewMaxSide: CGFloat = 960
    /// JPEG で送るときの上限 fps（H.264 はカメラの 30fps をそのまま）
    var previewFPS: Double = 24
    private let encoder = H264Encoder()
    private var _useH264 = true
    private var jpegConfigSent = false

    /// プレビューを H.264 で送るか（Aura がデコードできなければ JPEG に戻す）
    var useH264: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _useH264 }
        set {
            lock.lock(); _useH264 = newValue; lock.unlock()
            videoQueue.async {
                self.encoder.invalidate()
                self.jpegConfigSent = false
            }
        }
    }

    /// 次のプレビューをキーフレームにする（接続直後や詰まった後）
    /// Aura への送信が詰まり具合に合わせて決めたビットレート
    var encoderUsesHardware: Bool? { encoder.usingHardware }

    func setStreamBitRate(_ rate: Int) {
        encoder.setBitRate(rate)
    }

    func requestKeyframe() {
        encoder.requestKeyframe()
        videoQueue.async { self.jpegConfigSent = false }
    }

    var streamingEnabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _streaming }
        set { lock.lock(); _streaming = newValue; lock.unlock() }
    }

    // MARK: - Lifecycle

    /// デモモード（README のスクリーンショット用）：カメラを開かずに、使える体の見本を出す
    func startDemo() {
        authorized = true
        isRunning = true
        liveReady = true
        capabilities = Demo.capabilities
    }

    func start() {
        Task {
            let ok = await Self.requestAccess()
            await MainActor.run { self.authorized = ok }
            guard ok else { return }
            sessionQueue.async {
                if !self.configured { self.configure() }
                if !self.session.isRunning { self.session.startRunning() }
                let running = self.session.isRunning
                DispatchQueue.main.async { self.isRunning = running }
            }
        }
    }

    func stop() {
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
            DispatchQueue.main.async { self.isRunning = false }
        }
    }

    private static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    private func configure() {
        session.beginConfiguration()
        session.sessionPreset = .photo

        if let device = Self.device(for: position), let newInput = try? AVCaptureDeviceInput(device: device),
           session.canAddInput(newInput) {
            session.addInput(newInput)
            input = newInput
        }

        if session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoOutput.maxPhotoQualityPrioritization = .quality
            // Live Photo で撮れるようにしておく（使うかは撮影ごとに決める。あとから切り替えるとパイプラインが止まるので最初に有効化）
            if photoOutput.isLivePhotoCaptureSupported {
                photoOutput.isLivePhotoCaptureEnabled = true
                photoOutput.isLivePhotoAutoTrimmingEnabled = true
            }
            // Live Photo が使えなくなった・戻ったのを見張る（ログと LIVE 表示、使えるようになったら有効化し直す）
            let onChange: () -> Void = { [weak self] in
                guard let self else { return }
                self.sessionQueue.async {
                    let o = self.photoOutput
                    if o.isLivePhotoCaptureSupported, !o.isLivePhotoCaptureEnabled {
                        o.isLivePhotoCaptureEnabled = true
                    }
                    let zoom = self.input?.device.videoZoomFactor ?? 0
                    self.onDebug?(String(format: "live supported=%d enabled=%d zoom=%.2f",
                                         o.isLivePhotoCaptureSupported ? 1 : 0, o.isLivePhotoCaptureEnabled ? 1 : 0, zoom))
                    self.updateLiveReady()
                }
            }
            liveObservations = [
                photoOutput.observe(\.isLivePhotoCaptureSupported, options: [.new]) { _, _ in onChange() },
                photoOutput.observe(\.isLivePhotoCaptureEnabled, options: [.new]) { _, _ in onChange() },
            ]
        }

        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
        }

        session.commitConfiguration()
        configured = true
        updateLiveReady()
        if let d = input?.device {
            setupRotation(for: d)
            deviceChanged(d)
        }
    }

    private static func device(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = position == .back
            ? [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
            : [.builtInTrueDepthCamera, .builtInWideAngleCamera]
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: position)
            .devices.first
    }

    func switchCamera() {
        sessionQueue.async {
            guard self.configured else { return }
            let newPosition: AVCaptureDevice.Position = self.position == .back ? .front : .back
            guard let device = Self.device(for: newPosition),
                  let newInput = try? AVCaptureDeviceInput(device: device) else { return }
            self.session.beginConfiguration()
            if let old = self.input { self.session.removeInput(old) }
            if self.session.canAddInput(newInput) {
                self.session.addInput(newInput)
                self.input = newInput
                self.position = newPosition
            } else if let old = self.input {
                self.session.addInput(old)
            }
            self.session.commitConfiguration()
            if let d = self.input?.device {
                self.setupRotation(for: d)
                self.deviceChanged(d)
            }
        }
    }

    /// 端末の向きに合わせて写真・プレビューを水平に保つ
    private func setupRotation(for device: AVCaptureDevice) {
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        rotationCoordinator = coordinator
        // .initial：作った直後の値と、登録までの間に変わった値も取りこぼさない
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] c, _ in
            let angle = c.videoRotationAngleForHorizonLevelCapture
            self?.sessionQueue.async { self?.applyRotation(angle) }
        }
    }

    /// 端末の向きが変わったときは角度を覚えるだけで、キャプチャの connection は触らない。
    /// 動画出力の videoRotationAngle を回転のたびに変えると、キャプチャが数秒止まる（実測 約 9 秒）。
    /// 動画出力はセンサーの向き（横長）のまま固定し、向きは videoConfig の rotation で Aura に伝える。
    /// 写真の向きは撮影する直前に写真出力へ設定する。
    private func applyRotation(_ angle: CGFloat) {
        outputRotation = angle
        if let conn = videoOutput.connection(with: .video) {
            if conn.videoRotationAngle != 0, conn.isVideoRotationAngleSupported(0) { conn.videoRotationAngle = 0 }
            if conn.isVideoMirroringSupported {
                conn.automaticallyAdjustsVideoMirroring = false
                if conn.isVideoMirrored != (position == .front) { conn.isVideoMirrored = position == .front }
            }
        }
        if let conn = photoOutput.connection(with: .video), conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            if conn.isVideoMirrored != (position == .front) { conn.isVideoMirrored = position == .front }
        }
        // 前面は左右反転してから回すので、縦向きでは 180° 足すと水平になる
        var r = Int(angle.rounded()) % 360
        if position == .front, r % 180 != 0 { r = (r + 180) % 360 }
        lock.lock()
        let changed = r != _streamRotation
        _streamRotation = r
        lock.unlock()
        if changed { videoQueue.async { self.jpegConfigSent = false } }
        if changed, useH264, let size = encoder.currentSize {
            onVideoConfig?("h264", size.width, size.height, r)
        }
    }

    /// 動画フレーム（センサーの向き）を時計回りに何度回すと水平になるか
    private var streamRotation: Int {
        lock.lock(); defer { lock.unlock() }
        return _streamRotation
    }

    private static func orientation(forClockwise r: Int) -> CGImagePropertyOrientation {
        switch r {
        case 90: return .right
        case 180: return .down
        case 270: return .left
        default: return .up
        }
    }

    // MARK: - Capabilities

    /// レンズが変わった：使える範囲を調べ直し、今の設定をかけ直す（sessionQueue 上）
    private func deviceChanged(_ device: AVCaptureDevice) {
        let caps = Self.capabilities(of: device, photoOutput: photoOutput)
        let front = position == .front
        var s = DispatchQueue.main.sync { settings }
        s.zoom = caps.lenses.contains(1) ? 1 : (caps.lenses.first ?? 1)
        s.ev = min(max(s.ev, caps.evMin), caps.evMax)
        if !caps.manualExposure { s.exposureMode = "auto" }
        if !caps.manualFocus && s.afMode == "mf" { s.afMode = "caf" }
        if !caps.customWhiteBalance && CameraSettings.wbPresets.contains(where: { $0.id == s.wbMode }) { s.wbMode = "auto" }
        if s.exposureMode == "manual" {
            s.iso = min(max(s.iso, caps.isoMin), caps.isoMax)
            s.shutter = min(max(s.shutter, caps.shutterMin), caps.shutterMax)
        }
        apply(s, previous: nil, to: device, caps: caps, ramp: false)
        DispatchQueue.main.async {
            self.capabilities = caps
            self.isFront = front
            self.settings = s
            self.onStateChanged?()
        }
    }

    private static func capabilities(of device: AVCaptureDevice, photoOutput: AVCapturePhotoOutput) -> CameraCapabilities {
        var c = CameraCapabilities()
        let multiplier: Double
        if #available(iOS 18.0, *) {
            multiplier = Double(device.displayVideoZoomFactorMultiplier)
        } else {
            multiplier = device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera } ? 0.5 : 1
        }
        c.zoomMultiplier = multiplier
        let display = { (f: Double) in (f * multiplier * 10).rounded() / 10 }

        // レンズ（物理カメラ）の切り替わる倍率 ＋ 1x。背面の 2x はメインカメラの切り出し
        var lenses = [1.0] + device.virtualDeviceSwitchOverVideoZoomFactors.map { Double(truncating: $0) }
        lenses = lenses.map(display)
        if device.position == .back, lenses.contains(1), !lenses.contains(2), (lenses.max() ?? 1) > 2 {
            lenses.append(2)
        }
        c.zoomMin = display(Double(device.minAvailableVideoZoomFactor))
        let tele = lenses.max() ?? 1
        let cap = device.position == .back ? max(tele * 2, 10) : 5
        c.zoomMax = min(cap, display(Double(device.maxAvailableVideoZoomFactor)))
        c.lenses = Array(Set(lenses.filter { $0 >= c.zoomMin && $0 <= c.zoomMax })).sorted()

        c.evMin = device.minExposureTargetBias
        c.evMax = device.maxExposureTargetBias
        c.manualExposure = device.isExposureModeSupported(.custom)
        c.isoMin = device.activeFormat.minISO
        c.isoMax = device.activeFormat.maxISO
        c.shutterMin = CMTimeGetSeconds(device.activeFormat.minExposureDuration)
        c.shutterMax = min(CMTimeGetSeconds(device.activeFormat.maxExposureDuration), 1)
        c.manualFocus = device.isLockingFocusWithCustomLensPositionSupported
        c.customWhiteBalance = device.isLockingWhiteBalanceWithCustomDeviceGainsSupported
        c.flash = device.hasFlash

        var systemSilent = false
        if #available(iOS 18.0, *) { systemSilent = photoOutput.isShutterSoundSuppressionSupported }
        c.silent = systemSilent ? "system" : "video"
        return c
    }

    // MARK: - Settings

    /// 設定を変える。ramp はズームをなめらかに動かすか（ボタン操作）
    func update(ramp: Bool = true, _ change: (inout CameraSettings) -> Void) {
        let old = settings
        var s = old
        change(&s)
        let caps = capabilities
        s.zoom = min(max(s.zoom, caps.zoomMin), caps.zoomMax)
        s.ev = min(max(s.ev, caps.evMin), caps.evMax)
        if caps.isoMax > 0 { s.iso = min(max(s.iso, caps.isoMin), caps.isoMax) }
        if caps.shutterMax > 0 { s.shutter = min(max(s.shutter, caps.shutterMin), caps.shutterMax) }
        s.lensPosition = min(max(s.lensPosition, 0), 1)
        guard s != old else { return }
        settings = s
        s.save()
        onStateChanged?()
        sessionQueue.async {
            guard let device = self.input?.device else { return }
            self.apply(s, previous: old, to: device, caps: caps, ramp: ramp)
        }
    }

    /// 映像を 30fps に保つ（lockForConfiguration 済みで呼ぶ）。
    /// 暗いと自動露出が露出時間を延ばしてフレームが間引かれ、約 21fps になってカクついていた。
    /// 自動露出の最長を 1/30 秒に抑える（暗いところでは少しノイズが増える）。手動露出のときは長いシャッターを使えるように戻す
    private static func applyFrameRate(_ device: AVCaptureDevice, manual: Bool) {
        if #available(iOS 18.0, *), device.isAutoVideoFrameRateEnabled { return }
        let frame = CMTime(value: 1, timescale: 30)
        let supports30 = device.activeFormat.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
        if manual {
            device.activeVideoMaxFrameDuration = .invalid
        } else if supports30 {
            device.activeVideoMinFrameDuration = frame
            device.activeVideoMaxFrameDuration = frame
        }
        if !manual {
            let f = device.activeFormat
            if CMTimeCompare(frame, f.minExposureDuration) >= 0, CMTimeCompare(frame, f.maxExposureDuration) <= 0 {
                device.activeMaxExposureDuration = frame
            }
        }
    }

    /// 設定をデバイスにかける（sessionQueue 上）。previous が nil なら全部かける
    private func apply(_ s: CameraSettings, previous p: CameraSettings?, to device: AVCaptureDevice,
                       caps: CameraCapabilities, ramp: Bool) {
        do {
            try device.lockForConfiguration()
        } catch {
            return
        }
        defer { device.unlockForConfiguration() }

        // ズーム
        if p?.zoom != s.zoom {
            let factor = CGFloat(s.zoom / caps.zoomMultiplier)
            let clamped = min(max(factor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
            if ramp && p != nil {
                device.ramp(toVideoZoomFactor: clamped, withRate: 30)
            } else {
                device.cancelVideoZoomRamp()
                device.videoZoomFactor = clamped
            }
        }

        // 露出
        let exposureChanged = p == nil || p?.exposureMode != s.exposureMode || p?.aeLock != s.aeLock
            || p?.iso != s.iso || p?.shutter != s.shutter
        if exposureChanged {
            Self.applyFrameRate(device, manual: s.exposureMode == "manual")
            if s.exposureMode == "manual", device.isExposureModeSupported(.custom) {
                let duration = CMTime(seconds: s.shutter, preferredTimescale: 1_000_000)
                device.setExposureModeCustom(duration: duration, iso: s.iso, completionHandler: nil)
            } else if s.aeLock, device.isExposureModeSupported(.locked) {
                device.exposureMode = .locked
            } else if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
        }
        if p?.ev != s.ev || p == nil {
            device.setExposureTargetBias(s.ev, completionHandler: nil)
        }

        // フォーカス
        if p == nil || p?.afMode != s.afMode || (s.afMode == "mf" && p?.lensPosition != s.lensPosition) {
            switch s.afMode {
            case "mf" where device.isLockingFocusWithCustomLensPositionSupported:
                device.setFocusModeLocked(lensPosition: s.lensPosition, completionHandler: nil)
            case "saf" where device.isFocusModeSupported(.autoFocus):
                // 切り替えた時点で一度合わせ、以後はタップしたときだけ合わせる
                if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                device.focusMode = .autoFocus
            default:
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            }
        }

        // ホワイトバランス
        if p == nil || p?.wbMode != s.wbMode {
            if let preset = CameraSettings.wbPresets.first(where: { $0.id == s.wbMode }),
               device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                let values = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: preset.kelvin, tint: 0)
                var gains = device.deviceWhiteBalanceGains(for: values)
                let maxGain = device.maxWhiteBalanceGain
                gains.redGain = min(max(gains.redGain, 1), maxGain)
                gains.greenGain = min(max(gains.greenGain, 1), maxGain)
                gains.blueGain = min(max(gains.blueGain, 1), maxGain)
                device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
            } else if s.wbMode == "lock", device.isWhiteBalanceModeSupported(.locked) {
                device.whiteBalanceMode = .locked
            } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        }
    }

    /// マニュアル露出に切り替えるとき、今の自動露出の値から始める
    func switchToManualExposure() {
        sessionQueue.async {
            guard let d = self.input?.device else { return }
            let iso = d.iso
            let shutter = CMTimeGetSeconds(d.exposureDuration)
            DispatchQueue.main.async {
                self.update {
                    $0.exposureMode = "manual"
                    $0.iso = iso
                    if shutter.isFinite, shutter > 0 { $0.shutter = shutter }
                }
            }
        }
    }

    /// その点にピントと露出を合わせる（devicePoint はセンサー座標 0〜1）
    func focus(atDevicePoint point: CGPoint) {
        let s = settings
        sessionQueue.async {
            guard let d = self.input?.device, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            if s.afMode != "mf", d.isFocusPointOfInterestSupported {
                d.focusPointOfInterest = point
                if s.afMode == "saf", d.isFocusModeSupported(.autoFocus) {
                    d.focusMode = .autoFocus
                } else if d.isFocusModeSupported(.continuousAutoFocus) {
                    d.focusMode = .continuousAutoFocus
                }
            }
            if s.exposureMode != "manual", d.isExposurePointOfInterestSupported {
                d.exposurePointOfInterest = point
                // AE ロック中は一度だけ測って、またロックされる
                if s.aeLock, d.isExposureModeSupported(.autoExpose) {
                    d.exposureMode = .autoExpose
                } else if d.isExposureModeSupported(.continuousAutoExposure) {
                    d.exposureMode = .continuousAutoExposure
                }
            }
        }
    }

    /// Aura のプレビュー画像上の点（0〜1、写真と同じ向き）にピントと露出を合わせる
    func focus(atImagePoint p: CGPoint) {
        sessionQueue.async {
            let x = p.x, y = p.y
            // Aura に見えている画像は 動画フレーム（センサーの向き、前面は左右反転）を streamRotation だけ時計回りに回したもの
            var sensor: CGPoint
            switch self.streamRotation {
            case 90: sensor = CGPoint(x: y, y: 1 - x)
            case 180: sensor = CGPoint(x: 1 - x, y: 1 - y)
            case 270: sensor = CGPoint(x: 1 - y, y: x)
            default: sensor = CGPoint(x: x, y: y)
            }
            if self.position == .front { sensor.x = 1 - sensor.x }
            DispatchQueue.main.async { self.focus(atDevicePoint: sensor) }
        }
    }

    // MARK: - Capture

    func capture(remote: Bool) {
        let flash = flashMode
        let silent = settings.silent
        let silentMode = capabilities.silent
        sessionQueue.async {
            guard self.session.isRunning else { return }
            if silent && silentMode == "video" {
                // シャッター音の出ない方法：次の動画フレームを静止画にする
                self.lock.lock()
                self.pendingSilent.append(remote)
                self.lock.unlock()
                return
            }
            let settings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.jpeg) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            } else {
                settings = AVCapturePhotoSettings()
            }
            settings.photoQualityPrioritization = .balanced
            if self.input?.device.hasFlash == true, self.photoOutput.supportedFlashModes.contains(flash) {
                settings.flashMode = flash
            }
            if silent, #available(iOS 18.0, *), self.photoOutput.isShutterSoundSuppressionSupported {
                settings.isShutterSoundSuppressionEnabled = true
            }
            // Live Photo で撮る：シャッター音が通常の撮影より控えめ。写真本体は通常と同じ画質。
            // 一緒にできる動画は使わないので、撮り終わったら消す
            // Live Photo が途中で使えなくなる（Supported/Enabled が変わる）ことがあれば付け直す
            if self.livePhoto, self.photoOutput.isLivePhotoCaptureSupported, !self.photoOutput.isLivePhotoCaptureEnabled {
                self.photoOutput.isLivePhotoCaptureEnabled = true
            }
            let zoom = self.input?.device.videoZoomFactor ?? 0
            self.onDebug?(String(format: "capture livePhoto=%d supported=%d enabled=%d zoom=%.2f",
                                 self.livePhoto ? 1 : 0, self.photoOutput.isLivePhotoCaptureSupported ? 1 : 0,
                                 self.photoOutput.isLivePhotoCaptureEnabled ? 1 : 0, zoom))
            if self.livePhoto, self.photoOutput.isLivePhotoCaptureEnabled {
                settings.livePhotoMovieFileURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("live-\(settings.uniqueID).mov")
            }
            // 写真の向きは撮る直前にだけ合わせる（回転のたびにパイプラインを触らない）
            if let conn = self.photoOutput.connection(with: .video), conn.isVideoRotationAngleSupported(self.outputRotation),
               conn.videoRotationAngle != self.outputRotation {
                conn.videoRotationAngle = self.outputRotation
            }
            self.lock.lock()
            self.pendingRemote[settings.uniqueID] = remote
            self.lock.unlock()
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }
}

extension CameraController: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        DispatchQueue.main.async { self.onShutter?() }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
                     duration: CMTime, photoDisplayTime: CMTime, resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        lock.lock()
        if error == nil { pendingLive[resolvedSettings.uniqueID, default: (nil, nil)].movie = outputFileURL }
        lock.unlock()
        if error != nil { try? FileManager.default.removeItem(at: outputFileURL) }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let id = photo.resolvedSettings.uniqueID
        let live = photo.resolvedSettings.livePhotoMovieDimensions.width > 0
        let dims = photo.resolvedSettings.photoDimensions
        onDebug?("captured live=\(live) \(dims.width)x\(dims.height) movie=\(photo.resolvedSettings.livePhotoMovieDimensions.width)")
        lock.lock()
        let remote = pendingRemote.removeValue(forKey: id) ?? false
        lock.unlock()
        guard error == nil, let data = photo.fileDataRepresentation() else { return }
        if live {
            lock.lock(); pendingLive[id, default: (nil, nil)].photo = data; lock.unlock()
        }
        // Aura には静止画をすぐ送る（Live Photo の動画ができるのを待たない）
        DispatchQueue.main.async { self.onPhotoCaptured?(data, remote, live) }
    }

    /// Live Photo の静止画と動画がそろったら、写真ライブラリ用に渡す
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        lock.lock()
        let item = pendingLive.removeValue(forKey: resolvedSettings.uniqueID)
        lock.unlock()
        guard let item, let data = item.photo else {
            if let m = item?.movie { try? FileManager.default.removeItem(at: m) }
            return
        }
        DispatchQueue.main.async { self.onLivePhotoReady?(data, item.movie) }
    }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        lock.lock()
        let silentShots = pendingSilent
        pendingSilent.removeAll()
        lock.unlock()
        if !silentShots.isEmpty { captureSilent(sampleBuffer, shots: silentShots) }

        guard streamingEnabled, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        StreamTrace.shared.capture()
        if useH264 {
            if encoder.onEncoded == nil {
                encoder.onEncoded = { [weak self] au, key in
                    StreamTrace.shared.encodedFrame(bytes: au.count, key: key)
                    self?.onPreviewFrame?(VideoPacket.make(type: VideoPacket.h264, keyframe: key, payload: au), key)
                }
                encoder.onConfig = { [weak self] w, h in
                    guard let self else { return }
                    self.onVideoConfig?("h264", w, h, self.streamRotation)
                }
            }
            encoder.encode(pixelBuffer, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            return
        }

        let now = CACurrentMediaTime()
        guard now - lastFrame >= 1.0 / previewFPS else { return }
        lastFrame = now

        // JPEG は水平に回してから送る（Aura 側では回さない）
        var image = CIImage(cvPixelBuffer: pixelBuffer).oriented(Self.orientation(forClockwise: streamRotation))
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let longest = max(image.extent.width, image.extent.height)
        if longest > previewMaxSide {
            let s = previewMaxSide / longest
            image = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = ciContext.jpegRepresentation(
                of: image, colorSpace: colorSpace,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.55])
        else { return }
        if !jpegConfigSent {
            jpegConfigSent = true
            onVideoConfig?("jpeg", Int(image.extent.width), Int(image.extent.height), 0)
        }
        onPreviewFrame?(VideoPacket.make(type: VideoPacket.jpeg, keyframe: true, payload: jpeg), true)
    }

    /// 動画フレームをそのまま JPEG にして写真として扱う（静音撮影）
    private func captureSilent(_ sampleBuffer: CMSampleBuffer, shots: [Bool]) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = ciContext.jpegRepresentation(
                of: CIImage(cvPixelBuffer: pixelBuffer).oriented(Self.orientation(forClockwise: streamRotation)), colorSpace: colorSpace,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
        else { return }
        DispatchQueue.main.async {
            self.onShutter?()
            for remote in shots { self.onPhotoCaptured?(jpeg, remote, false) }
        }
    }
}

// MARK: - Aura との受け渡し

extension CameraController {
    /// Aura に送る cameraState
    var stateMessage: [String: Any] {
        let c = capabilities
        let s = settings
        return [
            "type": "cameraState",
            "caps": [
                "lenses": c.lenses,
                "zoomMin": c.zoomMin, "zoomMax": c.zoomMax,
                "evMin": c.evMin, "evMax": c.evMax,
                "isoMin": c.isoMin, "isoMax": c.isoMax,
                "shutterMin": c.shutterMin, "shutterMax": c.shutterMax,
                "manualExposure": c.manualExposure,
                "manualFocus": c.manualFocus,
                "customWhiteBalance": c.customWhiteBalance,
                "flash": c.flash,
                "silent": c.silent,
            ] as [String: Any],
            "zoom": s.zoom, "ev": s.ev, "aeLock": s.aeLock,
            "exposureMode": s.exposureMode, "iso": s.iso, "shutter": s.shutter,
            "afMode": s.afMode, "lensPosition": s.lensPosition, "wbMode": s.wbMode,
            "flash": flashMode == .on ? "on" : (flashMode == .auto ? "auto" : "off"),
            "silent": s.silent,
            "position": isFront ? "front" : "back",
        ]
    }

    /// Aura からの camera メッセージ（変えたいキーだけ入っている）
    func applyRemote(_ m: [String: Any]) {
        func num(_ k: String) -> Double? { (m[k] as? NSNumber)?.doubleValue }
        if let pos = m["position"] as? String, (pos == "front") != isFront { switchCamera() }
        if let f = m["flash"] as? String {
            flashMode = f == "on" ? .on : (f == "auto" ? .auto : .off)
        }
        if m["exposureMode"] as? String == "manual", settings.exposureMode != "manual",
           num("iso") == nil, num("shutter") == nil {
            switchToManualExposure()
        }
        // Aura からのズームは無段階でそのまま反映する
        update(ramp: m["ramp"] as? Bool ?? false) { s in
            if let v = num("zoom") { s.zoom = v }
            if let v = num("ev") { s.ev = Float(v) }
            if let v = m["aeLock"] as? Bool { s.aeLock = v }
            if let v = m["exposureMode"] as? String, v == "auto" || num("iso") != nil || num("shutter") != nil {
                s.exposureMode = v
            }
            if let v = num("iso") { s.iso = Float(v) }
            if let v = num("shutter") { s.shutter = v }
            if let v = m["afMode"] as? String { s.afMode = v }
            if let v = num("lensPosition") { s.lensPosition = Float(v) }
            if let v = m["wbMode"] as? String { s.wbMode = v }
            if let v = m["silent"] as? Bool { s.silent = v }
        }
    }
}
