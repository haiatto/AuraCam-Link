import AVFoundation
import PhotosUI
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var connection: AuraConnection
    @EnvironmentObject private var camera: CameraController

    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var showSettings = false
    @State private var flashOpacity = 0.0
    @State private var focusMark: CGPoint?
    @State private var pinchStartZoom: Double?

    var body: some View {
        GeometryReader { geo in
            let padLandscape = UIDevice.current.userInterfaceIdiom == .pad && geo.size.width > geo.size.height
            ZStack {
                Color.black.ignoresSafeArea()

                // 縦横で並べ方だけ変え、プレビューは同じものを使い続ける。
                // if/else で別のビューにすると回転のたびにプレビューが作り直され、
                // カメラへのつなぎ直しでアプリ全体とカメラ出力が約 9 秒止まっていた
                let layout = padLandscape ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                layout {
                    if !padLandscape { topBar }
                    // 縦持ち：純正カメラと同じく 4:3 を画面幅いっぱい・上詰め。足りなければプレビューが縮む
                    // iPad 横持ち：純正カメラのように左にプレビュー、右端に縦のコントロール列
                    preview(aspect: padLandscape ? 4.0 / 3.0 : 3.0 / 4.0)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: padLandscape ? .center : .top)
                    if padLandscape {
                        sideBar
                            .frame(width: 280)
                    } else {
                        if camera.authorized {
                            CameraControlsView().padding(.top, 8)
                        }
                        bottomBar
                    }
                }

                toastView
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            model.onBecameActive()
            if Demo.enabled {
                if Demo.scene == "settings" { showSettings = true }
                if Demo.scene == "pairing" { model.showPairing = true }
            }
        }
        .onChange(of: model.flash) { _, _ in
            // 純正カメラのように一瞬黒く閉じてから戻る
            withAnimation(.easeIn(duration: 0.06)) { flashOpacity = 1 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                withAnimation(.easeOut(duration: 0.16)) { flashOpacity = 0 }
            }
        }
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task {
                await model.sendPicked(items)
                pickerItems = []
            }
        }
        .sheet(isPresented: $model.showPairing) {
            PairingView()
                .environmentObject(connection)
        }
        .fullScreenCover(isPresented: $model.showCast) {
            CastView().environmentObject(model)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environmentObject(model)
                .environmentObject(connection)
                .environmentObject(camera)
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast = model.toast {
            VStack {
                Spacer()
                Text(toast)
                    .font(.callout)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 150)
            }
            .transition(.opacity)
            .animation(.easeInOut, value: model.toast)
        }
    }

    /// カメラのプレビュー。aspect は 幅/高さ（縦持ち 3:4、iPad 横持ち 4:3）
    private func preview(aspect: CGFloat) -> some View {
        ZStack {
            if Demo.enabled {
                Image(uiImage: Demo.preview).resizable().scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
            } else if camera.authorized {
                CameraPreviewView(session: camera.session, onTap: { devicePoint, viewPoint in
                    camera.focus(atDevicePoint: devicePoint)
                    showFocusMark(at: viewPoint)
                }, onPinch: { scale, state in
                    switch state {
                    case .began:
                        pinchStartZoom = camera.settings.zoom
                    case .changed:
                        if let start = pinchStartZoom { camera.update(ramp: false) { $0.zoom = start * Double(scale) } }
                    default:
                        pinchStartZoom = nil
                    }
                })
                .overlay {
                    if let p = focusMark {
                        Rectangle().stroke(.yellow, lineWidth: 1.5)
                            .frame(width: 70, height: 70)
                            .position(p)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .top) {
                    if pinchStartZoom != nil {
                        Text(CameraControlsView.zoomText(camera.settings.zoom))
                            .font(.headline.monospacedDigit())
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.black.opacity(0.5), in: Capsule())
                            .padding(.top, 12)
                    }
                }
            } else {
                ContentUnavailableView("カメラへのアクセスが必要です",
                                       systemImage: "camera",
                                       description: Text("設定アプリで AuraCam Link のカメラを許可してください。"))
            }
            Color.black.opacity(flashOpacity).allowsHitTesting(false)
        }
        .aspectRatio(aspect, contentMode: .fit)
    }

    // MARK: - iPad 横持ちの右列

    private var sideBar: some View {
        VStack(spacing: 14) {
            statusButton
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 22) {
                if model.sending > 0 { ProgressView().tint(.white) }
                topIcons
            }
            if camera.authorized {
                ScrollView(showsIndicators: false) {
                    CameraControlsView()
                }
            } else {
                Spacer()
            }
            Toggle(isOn: $model.autoSend) {
                Text("撮影したら Aura に自動で送る").font(.footnote)
            }
            .tint(.blue)
            shutterButton
            HStack {
                photoPicker
                Spacer()
                switchCameraButton
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func showFocusMark(at p: CGPoint) {
        focusMark = p
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if focusMark == p { focusMark = nil }
        }
    }

    // MARK: - Top

    private var topBar: some View {
        HStack(spacing: 12) {
            statusButton

            Spacer()

            if model.sending > 0 {
                ProgressView().tint(.white)
            }

            topIcons
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private var statusButton: some View {
        Button {
            // ほかの端末がつながっているときは、タップでこちらに切り替える
            if connection.isOccupied { connection.connect(force: true) } else { model.showPairing = true }
        } label: {
            HStack(spacing: 8) {
                Circle().fill(statusColor).frame(width: 10, height: 10)
                Text(statusText).font(.subheadline.weight(.semibold)).lineLimit(1)
                Image(systemName: connection.isOccupied ? "arrow.left.arrow.right" : "qrcode")
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.white.opacity(0.12), in: Capsule())
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private var topIcons: some View {
        // 次の撮影が Live Photo になるときだけ LIVE と出す（純正カメラと同じ）
        if !camera.settings.silent && camera.livePhoto {
            Text("LIVE")
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(camera.liveReady ? Color.yellow : Color.gray.opacity(0.5), in: Capsule())
                .foregroundStyle(.black)
                .overlay { if !camera.liveReady { Rectangle().frame(height: 1.5).rotationEffect(.degrees(-20)) } }
        }
        Button {
            camera.flashMode = camera.flashMode == .off ? .auto : (camera.flashMode == .auto ? .on : .off)
        } label: {
            Image(systemName: flashIcon).font(.title3)
        }
        .foregroundStyle(.white)

        Button { model.openCast() } label: {
            Image(systemName: "rectangle.on.rectangle").font(.title3)
        }
        .foregroundStyle(.white)
        .disabled(!connection.isConnected)

        Button { showSettings = true } label: {
            Image(systemName: "gearshape").font(.title3)
        }
        .foregroundStyle(.white)
    }

    private var statusColor: Color {
        if Demo.enabled { return .green }
        switch connection.state {
        case .connected: return .green
        case .searching, .waitingForAura: return .yellow
        case .failed: return .orange
        case .occupied: return .blue
        case .idle: return .gray
        }
    }

    private var statusText: String {
        if Demo.enabled { return "\(Demo.auraName) に接続中" }
        switch connection.state {
        case .connected: return "\(connection.credentials.auraName ?? "Aura") に接続中"
        case .searching: return "Aura を探しています…"
        case .waitingForAura: return "Aura での QR 読み取り待ち"
        case .failed: return "Aura を探しています…"
        case .occupied(let other): return "\(other) が接続中（タップで切替）"
        case .idle: return connection.isPaired ? "未接続（タップで再ペアリング）" : "Aura とペアリング"
        }
    }

    private var flashIcon: String {
        switch camera.flashMode {
        case .on: return "bolt.fill"
        case .auto: return "bolt.badge.automatic"
        default: return "bolt.slash"
        }
    }

    // MARK: - Bottom

    private var bottomBar: some View {
        VStack(spacing: 12) {
            Toggle(isOn: $model.autoSend) {
                Text("撮影したら Aura に自動で送る").font(.footnote)
            }
            .tint(.blue)
            .padding(.horizontal, 24)

            HStack {
                photoPicker
                Spacer()
                shutterButton
                Spacer()
                switchCameraButton
            }
            .padding(.horizontal, 28)
        }
        .padding(.vertical, 14)
    }

    /// 写真を選んで Aura に送る
    private var photoPicker: some View {
        PhotosPicker(selection: $pickerItems, maxSelectionCount: 30, matching: .images,
                     photoLibrary: .shared()) {
            ZStack {
                if let t = model.lastThumbnail {
                    Image(uiImage: t).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo.on.rectangle").font(.title2)
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.4)))
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "arrow.up.circle.fill").foregroundStyle(.blue, .white).offset(x: 6, y: 6)
            }
        }
        .foregroundStyle(.white)
    }

    private var shutterButton: some View {
        Button(action: model.shutter) {
            ZStack {
                Circle().stroke(.white, lineWidth: 5).frame(width: 78, height: 78)
                Circle().fill(.white).frame(width: 64, height: 64)
            }
        }
        .disabled(!camera.isRunning)
    }

    private var switchCameraButton: some View {
        Button(action: camera.switchCamera) {
            Image(systemName: "arrow.triangle.2.circlepath.camera")
                .font(.title2)
                .frame(width: 56, height: 56)
                .background(.white.opacity(0.12), in: Circle())
        }
        .foregroundStyle(.white)
    }
}

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var connection: AuraConnection
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var camera: CameraController

    private var captureModeNote: String {
        switch camera.captureMode {
        case "live":
            return "写真は通常と同じ画質（手ぶれ補正・画質処理あり）。シャッター音は鳴ります。Aura には静止画を送り、iPhone の写真ライブラリには Live Photo として保存します。"
        case "silent":
            return camera.capabilities.silent == "system"
                ? "シャッター音を鳴らさずに撮影します。"
                : "シャッター音を鳴らさないよう、カメラ映像の 1 コマを写真として保存します。解像度が下がり（約 230 万画素）、手ぶれ補正や写真用の画質処理がかからないためブレやすく、フラッシュも使えません。日本の iPhone/iPad はシャッター音を消す機能が使えないため、この方法になります。"
        default:
            return "通常の写真撮影です（手ぶれ補正・画質処理あり）。シャッター音が鳴ります。"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("接続") {
                    if Demo.enabled {
                        LabeledContent("Aura", value: Demo.auraName)
                        LabeledContent("アドレス", value: "\(Demo.host):8765")
                        LabeledContent("状態", value: "接続中")
                    } else if connection.isPaired {
                        LabeledContent("Aura", value: connection.credentials.auraName ?? "Aura")
                        LabeledContent("アドレス", value: "\(connection.activeHost ?? connection.credentials.lastHost ?? "-"):\(connection.credentials.port)")
                        LabeledContent("状態", value: stateText)
                        Button("再接続") { connection.connect() }
                        Button("ペアリングを解除", role: .destructive) { connection.forget() }
                    } else {
                        Text("まだペアリングしていません")
                    }
                    Button("Aura とペアリング") {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { model.showPairing = true }
                    }
                }
                Section("撮影") {
                    Toggle("撮影したら Aura に自動で送る", isOn: $model.autoSend)
                    Toggle("iPhone の写真ライブラリにも保存", isOn: $model.saveToLibrary)
                }
                Section("表示") {
                    Toggle("映像の fps / 遅延を表示", isOn: $model.showVideoStats)
                }
                Section {
                    Picker("撮影方法", selection: Binding(
                        get: { camera.captureMode },
                        set: { camera.setCaptureMode($0) })) {
                        if camera.livePhotoSupported { Text("Live Photo").tag("live") }
                        Text("通常の写真").tag("photo")
                        Text(camera.capabilities.silent == "system" ? "静音" : "静音（動画から切り出し）").tag("silent")
                    }
                } footer: {
                    Text(captureModeNote)
                }
                Section {
                    Toggle("標準カメラで撮った写真も送る", isOn: $model.forwardCameraRoll)
                    Toggle("HEIC を JPEG に変換して送る", isOn: $model.convertHEIC)
                } header: {
                    Text("カメラロール")
                } footer: {
                    Text("オンにすると、iPhone 標準のカメラで撮影して AuraCam Link に戻ってきたときに、その間に撮った写真を自動で Aura に送ります。")
                }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完了") { dismiss() } } }
        }
    }

    private var stateText: String {
        switch connection.state {
        case .connected: return "接続中"
        case .searching: return "探しています…"
        case .waitingForAura: return "Aura での QR 読み取り待ち"
        case .failed(let r): return r
        case .occupied(let other): return "Aura は \(other) とつながっています"
        case .idle: return "未接続"
        }
    }
}
