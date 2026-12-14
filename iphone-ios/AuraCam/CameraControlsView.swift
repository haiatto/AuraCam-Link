import SwiftUI

/// カメラ画面下部の操作：倍率ボタンと、露出 / AF / WB のスライダー
struct CameraControlsView: View {
    @EnvironmentObject private var camera: CameraController
    @State private var panel: Panel?
    @State private var dialVisible = false
    @State private var dialStartZoom: Double?
    @State private var dialHideTask: Task<Void, Never>?

    enum Panel: String, CaseIterable, Identifiable {
        case exposure = "露出", focus = "AF", wb = "WB"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 10) {
            zoomArea
                .frame(height: 48)

            HStack(spacing: 8) {
                ForEach(Panel.allCases) { p in
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { panel = panel == p ? nil : p }
                    } label: {
                        Text(label(for: p))
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(panel == p ? Color.yellow.opacity(0.85) : .white.opacity(0.14), in: Capsule())
                            .foregroundStyle(panel == p ? .black : .white)
                    }
                }
            }

            if let panel {
                Group {
                    switch panel {
                    case .exposure: exposurePanel
                    case .focus: focusPanel
                    case .wb: wbPanel
                    }
                }
                .font(.footnote)
                .padding(12)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 12)
                .transition(.opacity)
            }
        }
    }

    private func label(for p: Panel) -> String {
        let s = camera.settings
        switch p {
        case .exposure:
            if s.exposureMode == "manual" { return "M" }
            return s.ev == 0 ? (s.aeLock ? "AE🔒" : "露出") : String(format: "%+.1f", s.ev)
        case .focus: return ["caf": "C-AF", "saf": "S-AF", "mf": "MF"][s.afMode] ?? "AF"
        case .wb:
            if let p = CameraSettings.wbPresets.first(where: { $0.id == s.wbMode }) { return p.label }
            return s.wbMode == "lock" ? "WB🔒" : "AWB"
        }
    }

    // MARK: - Zoom

    /// 倍率ボタン。長押しか横ドラッグでズームダイヤルに切り替わる（純正カメラと同じ）
    private var zoomArea: some View {
        ZStack {
            if dialVisible {
                ZoomDial(zoom: camera.settings.zoom, range: camera.capabilities.zoomMin...camera.capabilities.zoomMax)
                    .transition(.opacity)
            } else {
                zoomButtons
                    .simultaneousGesture(LongPressGesture(minimumDuration: 0.35).onEnded { _ in showDial() })
            }
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 6)
                .onChanged { g in
                    if dialStartZoom == nil {
                        dialStartZoom = camera.settings.zoom
                        showDial()
                    }
                    guard let start = dialStartZoom else { return }
                    // 左か上へ動かすと拡大（iPad 横持ちの縦の列でも使えるように）。ZoomDial.pointsPerOctave で倍率が 2 倍
                    let moved = -Double(g.translation.width) - Double(g.translation.height)
                    let z = start * pow(2, moved / ZoomDial.pointsPerOctave)
                    setZoomFromDial(z)
                }
                .onEnded { _ in
                    dialStartZoom = nil
                    scheduleDialHide()
                }
        )
    }

    private func showDial() {
        dialHideTask?.cancel()
        withAnimation(.easeInOut(duration: 0.15)) { dialVisible = true }
        scheduleDialHide()
    }

    private func scheduleDialHide() {
        dialHideTask?.cancel()
        dialHideTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled || dialStartZoom != nil { return }
            withAnimation(.easeInOut(duration: 0.2)) { dialVisible = false }
        }
    }

    private let haptic = UISelectionFeedbackGenerator()

    private func setZoomFromDial(_ z: Double) {
        let old = camera.settings.zoom
        camera.update(ramp: false) { $0.zoom = z }
        let new = camera.settings.zoom
        // 主目盛りをまたいだら軽く振動
        if ZoomDial.majors.contains(where: { ($0 - old) * ($0 - new) < 0 || ($0 == new && old != new) }) {
            haptic.selectionChanged()
        }
    }

    private var zoomButtons: some View {
        HStack(spacing: 4) {
            ForEach(camera.capabilities.lenses, id: \.self) { z in
                let current = camera.settings.zoom
                let active = activeLens == z
                Button {
                    camera.update { $0.zoom = z }
                } label: {
                    Text(active ? Self.zoomText(current) : Self.zoomText(z, short: true))
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .frame(minWidth: 34, minHeight: 34)
                        .background(.white.opacity(active ? 0.25 : 0.1), in: Circle())
                        .foregroundStyle(active ? .yellow : .white)
                }
            }
        }
    }

    /// 今の倍率に一番近い（それ以下の）レンズ
    private var activeLens: Double? {
        let z = camera.settings.zoom
        return camera.capabilities.lenses.last { $0 <= z + 0.01 } ?? camera.capabilities.lenses.first
    }

    static func zoomText(_ z: Double, short: Bool = false) -> String {
        let s = z < 1 || z.truncatingRemainder(dividingBy: 1) != 0
            ? String(format: "%.1f", z).replacingOccurrences(of: "0.", with: short ? "." : "0.")
            : String(Int(z))
        return s + "x"
    }

    // MARK: - Panels

    private var exposurePanel: some View {
        let c = camera.capabilities
        let s = camera.settings
        return VStack(spacing: 8) {
            HStack {
                Picker("", selection: Binding(
                    get: { s.exposureMode },
                    set: { v in v == "manual" ? camera.switchToManualExposure() : camera.update { $0.exposureMode = "auto" } }
                )) {
                    Text("オート").tag("auto")
                    if c.manualExposure { Text("マニュアル").tag("manual") }
                }
                .pickerStyle(.segmented)
                if s.exposureMode == "auto" {
                    Toggle("AE ロック", isOn: Binding(get: { s.aeLock }, set: { v in camera.update { $0.aeLock = v } }))
                        .toggleStyle(.button)
                }
            }
            if s.exposureMode == "manual" {
                row("ISO \(Int(s.iso))") {
                    Slider(value: Binding(get: { Double(s.iso) }, set: { v in camera.update { $0.iso = Float(v) } }),
                           in: Double(c.isoMin)...Double(max(c.isoMax, c.isoMin + 1)))
                }
                // シャッターは対数スケールで
                row(Self.shutterText(s.shutter)) {
                    Slider(value: Binding(get: { log2(s.shutter) }, set: { v in camera.update { $0.shutter = pow(2, v) } }),
                           in: log2(max(c.shutterMin, 1e-6))...log2(max(c.shutterMax, c.shutterMin * 2)))
                }
            }
            row(String(format: "EV %+.1f", s.ev)) {
                Slider(value: Binding(get: { Double(s.ev) }, set: { v in camera.update { $0.ev = Float((v * 3).rounded() / 3) } }),
                       in: Double(c.evMin)...Double(c.evMax))
                Button("0") { camera.update { $0.ev = 0 } }.buttonStyle(.bordered).controlSize(.mini)
            }
        }
    }

    private var focusPanel: some View {
        let c = camera.capabilities
        let s = camera.settings
        return VStack(spacing: 8) {
            Picker("", selection: Binding(get: { s.afMode }, set: { v in camera.update { $0.afMode = v } })) {
                Text("C-AF（連続）").tag("caf")
                Text("S-AF（タップ時）").tag("saf")
                if c.manualFocus { Text("MF").tag("mf") }
            }
            .pickerStyle(.segmented)
            if s.afMode == "mf" {
                row("近 ⇄ 遠") {
                    Slider(value: Binding(get: { Double(s.lensPosition) }, set: { v in camera.update { $0.lensPosition = Float(v) } }),
                           in: 0...1)
                }
            } else {
                Text("プレビューをタップした所にピントと露出を合わせます").foregroundStyle(.secondary)
            }
        }
    }

    private var wbPanel: some View {
        let s = camera.settings
        let options: [(String, String)] = [("auto", "オート"), ("lock", "ロック")]
            + (camera.capabilities.customWhiteBalance ? CameraSettings.wbPresets.map { ($0.id, $0.label) } : [])
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(options, id: \.0) { id, label in
                    Button(label) { camera.update { $0.wbMode = id } }
                        .buttonStyle(.bordered)
                        .tint(s.wbMode == id ? .yellow : .white)
                        .controlSize(.small)
                }
            }
        }
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title).monospacedDigit().frame(width: 72, alignment: .leading)
            content()
        }
    }

    static func shutterText(_ s: Double) -> String {
        s >= 0.5 ? String(format: "%.1f秒", s) : "1/\(Int((1 / s).rounded()))"
    }
}

/// 純正カメラのズームダイヤル相当の横目盛り（対数スケール）
struct ZoomDial: View {
    let zoom: Double
    let range: ClosedRange<Double>

    static let pointsPerOctave: Double = 90
    static let majors: [Double] = [0.5, 1, 2, 4, 10]

    var body: some View {
        ZStack(alignment: .top) {
            Canvas { ctx, size in
                let mid = size.width / 2
                let base = log2(zoom)
                func x(_ v: Double) -> CGFloat { mid + CGFloat((log2(v) - base) * Self.pointsPerOctave) }
                // 細かい目盛り：1/10 オクターブごと
                var e = log2(range.lowerBound)
                while e <= log2(range.upperBound) + 1e-6 {
                    let px = x(pow(2, e))
                    if px > -4 && px < size.width + 4 {
                        ctx.fill(Path(CGRect(x: px - 0.5, y: size.height - 10, width: 1, height: 8)),
                                 with: .color(.white.opacity(0.45)))
                    }
                    e += 0.1
                }
                for m in Self.majors where range.contains(m) {
                    let px = x(m)
                    ctx.fill(Path(CGRect(x: px - 1, y: size.height - 16, width: 2, height: 14)), with: .color(.white))
                    ctx.draw(Text(CameraControlsView.zoomText(m)).font(.caption2.bold()).foregroundColor(.white),
                             at: CGPoint(x: px, y: size.height - 26))
                }
                // 今の位置
                ctx.fill(Path(CGRect(x: mid - 1, y: size.height - 22, width: 2, height: 22)), with: .color(.yellow))
            }
            .mask(LinearGradient(colors: [.clear, .black, .black, .clear], startPoint: .leading, endPoint: .trailing))

            Text(CameraControlsView.zoomText(zoom))
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(.yellow)
                .offset(y: -14)
        }
    }
}
