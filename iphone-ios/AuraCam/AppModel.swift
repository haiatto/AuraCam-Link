import Photos
import PhotosUI
import SwiftUI

/// カメラ・Aura 接続・写真ライブラリをつなぐアプリ全体のロジック
@MainActor
final class AppModel: ObservableObject {
    let connection = AuraConnection()
    let camera = CameraController()
    private let library = PhotoLibraryService()

    /// 撮影したら自動で Aura に送る
    @AppStorage("autoSend") var autoSend = true { willSet { objectWillChange.send() } }
    /// 撮影した写真を iPhone の写真ライブラリにも保存する
    @AppStorage("saveToLibrary") var saveToLibrary = true { willSet { objectWillChange.send() } }
    /// 標準カメラで撮った新しい写真も、アプリに戻ったときに Aura へ送る
    @AppStorage("forwardCameraRoll") var forwardCameraRoll = false {
        willSet { objectWillChange.send() }
        didSet { if forwardCameraRoll { enableForwarding() } }
    }
    /// HEIC を JPEG に変換して送る（Aura 側での互換性のため）
    @AppStorage("convertHEIC") var convertHEIC = true { willSet { objectWillChange.send() } }
    /// 受信した映像（Aura の画面）の fps / 遅延を表示する
    @AppStorage("showVideoStats") var showVideoStats = false { willSet { objectWillChange.send() } }

    @Published var toast: String?
    @Published var lastThumbnail: UIImage?
    @Published var showPairing = false
    @Published var flash = 0
    @Published var sending = 0
    /// Aura の画面キャスト
    @Published var showCast = false
    @Published var castImage: UIImage?
    @Published var castActive = false
    /// "h264" / "jpeg"
    @Published var castCodec: String?
    @Published var castStatsText = ""
    let castRenderer = CastRenderer()
    private let castStats = VideoStats()
    private var lastKeyframeRequest = Date.distantPast

    private var toastTask: Task<Void, Never>?
    private var cameraStateTask: Task<Void, Never>?
    private var forwardedIds = Set<String>()
    private var isForwarding = false
    private let forwardSinceKey = "forwardSince"

    init() {
        connection.onMessage = { [weak self] msg in self?.handle(msg) }
        connection.onConnected = { [weak self] in self?.sendStatus() }
        camera.onPhotoCaptured = { [weak self] data, remote, live in
            Task { await self?.handleCaptured(data, remote: remote, live: live) }
        }
        camera.onDebug = { [weak self] line in
            Task { @MainActor in self?.connection.send(["type": "trace", "line": line]) }
        }
        camera.onLivePhotoReady = { [weak self] data, movie in
            Task { await self?.saveLivePhoto(data, movie: movie) }
        }
        camera.onShutter = { [weak self] in self?.flash += 1 }
        camera.onStateChanged = { [weak self] in self?.scheduleCameraState() }
        connection.onCastFrame = { [weak self] data in self?.handleCastFrame(data) }
        connection.onNeedKeyframe = { [weak self] in self?.camera.requestKeyframe() }
        connection.onTargetBitRate = { [weak self] rate in self?.camera.setStreamBitRate(rate) }
        StreamTrace.shared.watchMainThread()
        camera.onPreviewFrame = { [weak self] packet, key in
            let queued = CACurrentMediaTime()
            Task { @MainActor in
                StreamTrace.shared.mainHop(CACurrentMediaTime() - queued)
                self?.connection.hardwareEncoder = self?.camera.encoderUsesHardware
                self?.connection.sendPreview(packet, keyframe: key)
            }
        }
        camera.onVideoConfig = { [weak self] codec, w, h, rotation in
            Task { @MainActor in
                self?.connection.send(["type": "videoConfig", "codec": codec, "width": w, "height": h,
                                       "fps": codec == "h264" ? 30 : 24, "rotation": rotation])
            }
        }
    }

    // MARK: - Scene

    func onBecameActive() {
        if Demo.enabled {
            // デモモード：カメラもネットワークも使わない
            camera.startDemo()
            lastThumbnail = Demo.thumbnail
            return
        }
        camera.start()
        if connection.isPaired, !connection.isConnected, !connection.isBusy {
            connection.connect()
        } else if !connection.isPaired {
            showPairing = true
        }
        Task { await forwardNewCameraRollPhotos() }
    }

    func onBackground() {
        camera.stop()
    }

    // MARK: - Shutter

    func shutter() {
        camera.capture(remote: false)
    }

    /// Live Photo を写真ライブラリに保存する（動画ができなかったときは静止画だけ）
    private func saveLivePhoto(_ data: Data, movie: URL?) async {
        defer { if let movie { try? FileManager.default.removeItem(at: movie) } }
        guard saveToLibrary, await library.requestAddOnly() else { return }
        let filename = "AuraCam_\(Self.timestamp()).jpg"
        do {
            let id = if let movie {
                try await library.saveLivePhoto(data, movie: movie, filename: filename)
            } else {
                try await library.save(data, filename: filename)
            }
            if let id { forwardedIds.insert(id) }
        } catch {
            showToast("写真の保存に失敗: \(error.localizedDescription)")
        }
    }

    private func handleCaptured(_ data: Data, remote: Bool, live: Bool = false) async {
        lastThumbnail = UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 160, height: 160))
        let filename = "AuraCam_\(Self.timestamp()).jpg"

        // Live Photo は動画がそろってから saveLivePhoto で保存する
        if saveToLibrary, !live, await library.requestAddOnly() {
            do {
                if let id = try await library.save(data, filename: filename) { forwardedIds.insert(id) }
            } catch {
                showToast("写真の保存に失敗: \(error.localizedDescription)")
            }
        }

        guard remote || autoSend else { return }
        guard connection.isConnected else {
            if remote == false { showToast("Aura 未接続のため送信していません") }
            return
        }
        await upload(data, filename: filename, mime: "image/jpeg", source: "capture")
    }

    // MARK: - Sending to Aura

    private func upload(_ data: Data, filename: String, mime: String, source: String, assetId: String? = nil) async {
        sending += 1
        defer { sending -= 1 }
        do {
            try await connection.uploadPhoto(data, filename: filename, mime: mime, source: source, assetId: assetId)
            if source != "library" { showToast("Aura に送りました") }
        } catch {
            showToast("送信失敗: \(error.localizedDescription)")
            connection.send(["type": "error", "message": "送信失敗: \(error.localizedDescription)"])
        }
    }

    /// PhotosPicker で選んだ写真を Aura へ
    func sendPicked(_ items: [PhotosPickerItem]) async {
        guard connection.isConnected else { showToast(AuraError.notConnected.localizedDescription); return }
        var count = 0
        for item in items {
            if let id = item.itemIdentifier, await library.requestReadWrite(), let asset = library.asset(id: id),
               let full = await library.fullImage(for: asset, convertHEIC: convertHEIC) {
                await upload(full.data, filename: full.filename, mime: full.mime, source: "share")
                count += 1
            } else if let data = try? await item.loadTransferable(type: Data.self) {
                var payload = data
                var mime = item.supportedContentTypes.first?.preferredMIMEType ?? "image/jpeg"
                if convertHEIC, mime.contains("heic") || mime.contains("heif"),
                   let jpeg = PhotoLibraryService.convertToJPEG(data) {
                    payload = jpeg
                    mime = "image/jpeg"
                }
                let ext = mime == "image/jpeg" ? "jpg" : (mime.split(separator: "/").last.map(String.init) ?? "jpg")
                await upload(payload, filename: "IMG_\(Self.timestamp())_\(count).\(ext)", mime: mime, source: "share")
                count += 1
            }
        }
        showToast("\(count) 枚を Aura に送りました")
    }

    // MARK: - Forward camera roll

    private func enableForwarding() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: forwardSinceKey)
        Task { _ = await library.requestReadWrite() }
        showToast("これ以降に標準カメラで撮った写真を、アプリに戻ったとき Aura へ送ります")
    }

    /// 標準カメラアプリなどで撮られた新しい写真を Aura に送る
    private func forwardNewCameraRollPhotos() async {
        guard forwardCameraRoll, connection.isConnected, !isForwarding else { return }
        isForwarding = true
        defer { isForwarding = false }
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
                || PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited else { return }
        let since = Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: forwardSinceKey))
        let assets = library.recentImages(limit: 50, after: since).reversed()
        var newest = since
        var sent = 0
        for asset in assets {
            if let d = asset.creationDate, d > newest { newest = d }
            if forwardedIds.contains(asset.localIdentifier) { continue }
            guard let full = await library.fullImage(for: asset, convertHEIC: convertHEIC) else { continue }
            await upload(full.data, filename: full.filename, mime: full.mime, source: "roll", assetId: asset.localIdentifier)
            forwardedIds.insert(asset.localIdentifier)
            sent += 1
        }
        UserDefaults.standard.set(newest.timeIntervalSince1970, forKey: forwardSinceKey)
        if sent > 0 { showToast("カメラロールの新しい写真 \(sent) 枚を Aura に送りました") }
    }

    // MARK: - Messages from Aura

    private func handle(_ msg: [String: Any]) {
        switch msg["type"] as? String {
        case "shutter":
            camera.capture(remote: true)
        case "preview":
            camera.streamingEnabled = (msg["enabled"] as? Bool) ?? true
        case "switchCamera":
            camera.switchCamera()
        case "camera":
            camera.applyRemote(msg)
        case "castState":
            castActive = msg["active"] as? Bool ?? false
            if !castActive {
                castImage = nil
                castCodec = nil
            }
        case "videoConfig":
            // Aura の画面共有の形式
            castCodec = msg["codec"] as? String
            castRenderer.reset()
        case "keyframe":
            camera.requestKeyframe()
        case "videoCodec":
            // Aura で H.264 をデコードできなかった → JPEG で送る
            camera.useH264 = (msg["codec"] as? String) != "jpeg"
        case "focusAt":
            guard let x = (msg["x"] as? NSNumber)?.doubleValue, let y = (msg["y"] as? NSNumber)?.doubleValue else { return }
            camera.focus(atImagePoint: CGPoint(x: x, y: y))
        case "offer":
            guard let id = msg["id"] as? String else { return }
            let offer = Offer(id: id, name: msg["name"] as? String ?? "photo.jpg", mime: msg["mime"] as? String ?? "image/jpeg")
            Task { await receive(offer) }
        case "listLibrary":
            let limit = msg["limit"] as? Int ?? 60
            let before = (msg["before"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
            Task { await sendLibrary(limit: limit, before: before) }
        case "requestAsset":
            guard let id = msg["id"] as? String else { return }
            Task { await sendAsset(id: id) }
        case "requestPreview":
            guard let id = msg["id"] as? String else { return }
            let side = (msg["side"] as? NSNumber)?.doubleValue ?? 1600
            Task { await sendPreview(id: id, side: CGFloat(min(max(side, 300), 2400))) }
        default:
            break
        }
    }

    private func sendStatus() {
        // 接続し直したら、プレビューは H.264 の設定とキーフレームから送り直す
        camera.useH264 = true
        connection.send([
            "type": "status",
            "cameraReady": camera.isRunning,
            "autoSend": autoSend,
        ])
        connection.send(camera.stateMessage)
        Task { await forwardNewCameraRollPhotos() }
    }

    /// Aura → iPhone：写真をダウンロードして写真ライブラリに保存
    private func receive(_ offer: Offer) async {
        do {
            let (data, name) = try await connection.download(offer)
            guard await library.requestAddOnly() else {
                showToast("写真ライブラリへの保存が許可されていません")
                return
            }
            if let id = try await library.save(data, filename: name) { forwardedIds.insert(id) }
            connection.send(["type": "received", "id": offer.id])
            showToast("Aura から写真を受け取りました: \(name)")
        } catch {
            showToast("受信失敗: \(error.localizedDescription)")
            connection.send(["type": "error", "message": "受信失敗: \(error.localizedDescription)"])
        }
    }

    /// Aura からの一覧要求：サムネイルを順番に送る
    private func sendLibrary(limit: Int, before: Date?) async {
        guard await library.requestReadWrite() else {
            connection.send(["type": "error", "message": "iPhone で写真へのアクセスが許可されていません"])
            connection.send(["type": "libraryDone", "count": 0, "hasMore": false])
            return
        }
        let assets = library.recentImages(limit: limit, before: before)
        var count = 0
        for asset in assets {
            guard connection.isConnected else { return }
            guard let jpeg = await library.thumbnailJPEG(for: asset) else { continue }
            do {
                try await connection.uploadThumbnail(jpeg, assetId: asset.localIdentifier,
                                                     created: asset.creationDate ?? .distantPast)
                count += 1
            } catch {
                break
            }
        }
        connection.send(["type": "libraryDone", "count": count, "hasMore": assets.count >= limit])
    }

    /// Aura の全画面表示用：一覧より大きい縮小画像を送る（取り込みではないので Aura には保存されない）
    private func sendPreview(id: String, side: CGFloat) async {
        guard let asset = library.asset(id: id),
              let jpeg = await library.thumbnailJPEG(for: asset, side: side, fit: true) else { return }
        try? await connection.uploadThumbnail(jpeg, assetId: id, created: asset.creationDate ?? .distantPast, preview: true)
    }

    /// Aura からの取り込み要求：元画像を送る
    private func sendAsset(id: String) async {
        guard let asset = library.asset(id: id),
              let full = await library.fullImage(for: asset, convertHEIC: convertHEIC) else {
            connection.send(["type": "error", "message": "写真を読み込めませんでした"])
            return
        }
        await upload(full.data, filename: full.filename, mime: full.mime, source: "library", assetId: id)
    }

    // MARK: - Aura の画面

    func openCast() {
        showCast = true
        if !castActive { connection.send(["type": "castRequest"]) }
    }

    /// Aura → iPhone の画面共有フレーム（VideoPacket 形式）
    private func handleCastFrame(_ data: Data) {
        guard showCast, let p = VideoPacket.parse(data) else { return }
        if castStats.record(sentAt: p.sentAt) {
            castStatsText = String(format: "%.0f fps / %.0f ms", castStats.fps, castStats.latencyMs)
            connection.send(["type": "stats", "stream": "cast", "fps": castStats.fps, "latencyMs": castStats.latencyMs])
        }
        if p.type == VideoPacket.jpeg {
            castImage = UIImage(data: p.payload)
        } else if p.type == VideoPacket.h264 {
            // 受け取れなかったらキーフレームを頼む（頼みすぎないよう 0.5 秒あける）
            if !castRenderer.enqueue(p.payload, sentAt: p.sentAt), Date().timeIntervalSince(lastKeyframeRequest) > 0.5 {
                lastKeyframeRequest = Date()
                connection.send(["type": "keyframe"])
            }
        }
    }

    func closeCast() {
        if castActive { connection.send(["type": "castStop"]) }
        castImage = nil
    }

    /// カメラ設定の変更をまとめて Aura に伝える（スライダー操作で送りすぎないように）
    private func scheduleCameraState() {
        guard cameraStateTask == nil else { return }
        cameraStateTask = Task {
            try? await Task.sleep(nanoseconds: 120_000_000)
            cameraStateTask = nil
            if connection.isConnected { connection.send(camera.stateMessage) }
        }
    }

    // MARK: - Helpers

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled { toast = nil }
        }
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss_SSS"
        return f.string(from: Date())
    }
}
