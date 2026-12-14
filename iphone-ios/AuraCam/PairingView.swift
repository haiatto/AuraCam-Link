import CoreImage.CIFilterBuiltins
import SwiftUI

/// Aura とのペアリング画面。
/// A) この QR を Aura のカメラで読む  B) Aura のグラスに出ている 6 桁コードを入力
struct PairingView: View {
    @EnvironmentObject private var connection: AuraConnection
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var codeError: String?
    @State private var submitting = false
    @FocusState private var codeFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    status

                    VStack(spacing: 10) {
                        Text("A. Aura で「QR を読み取る」を押して、この QR を見る")
                            .font(.subheadline.weight(.semibold))
                            .multilineTextAlignment(.center)
                        if let qr = Self.qrImage(Demo.enabled ? Demo.qrString : connection.pairingQRString) {
                            Image(uiImage: qr)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 300)
                                .padding(14)
                                .background(Color(white: Self.qrBackground), in: RoundedRectangle(cornerRadius: 16))
                        }
                        HStack(spacing: 8) {
                            Image(systemName: "sun.min").foregroundStyle(.secondary)
                            Slider(value: $brightness, in: 0.1...1.0)
                                .onChange(of: brightness) { _, v in UIScreen.main.brightness = v }
                            Image(systemName: "sun.max").foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: 300)
                        Text("画面の明るさ。白飛びして読めないときは暗くしてください。20〜40cm くらい離すと読み取りやすくなります")
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    HStack { line; Text("または").font(.caption).foregroundStyle(.secondary); line }

                    VStack(spacing: 10) {
                        Text("B. Aura に表示されている 6 桁のコードを入力")
                            .font(.subheadline.weight(.semibold))
                        HStack {
                            TextField("123456", text: $code)
                                .keyboardType(.numberPad)
                                .textContentType(.oneTimeCode)
                                .font(.title2.monospacedDigit())
                                .multilineTextAlignment(.center)
                                .textFieldStyle(.roundedBorder)
                                .focused($codeFocused)
                                .frame(maxWidth: 180)
                                .onChange(of: code) { _, v in
                                    let digits = String(v.filter(\.isNumber).prefix(6))
                                    if digits != v { code = digits }
                                    codeError = nil
                                }
                            Button {
                                submit()
                            } label: {
                                if submitting { ProgressView() } else { Text("接続") }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(code.count != 6 || submitting)
                        }
                        if let codeError {
                            Text(codeError).font(.caption).foregroundStyle(.red)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Aura とペアリング")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } }
            }
        }
        .onAppear {
            if !Demo.enabled { connection.beginPairing() }
            // 最大輝度だと Aura のカメラで白飛びするので、中くらいから始めてスライダーで調整する
            previousBrightness = UIScreen.main.brightness
            UIScreen.main.brightness = brightness
        }
        .onDisappear {
            connection.endPairing()
            if let b = previousBrightness { UIScreen.main.brightness = b }
        }
        .onChange(of: connection.state) { _, s in
            if s == .connected { dismiss() }
        }
    }

    @State private var previousBrightness: CGFloat?
    @State private var brightness: CGFloat = 0.5

    /// QR の背景（真っ白より少し暗くして、白飛びで黒いマスがつぶれないようにする）
    private static let qrBackground: CGFloat = 0.85

    private var line: some View {
        Rectangle().fill(.secondary.opacity(0.3)).frame(height: 1)
    }

    private var status: some View {
        HStack(spacing: 8) {
            switch Demo.enabled ? .waitingForAura : connection.state {
            case .connected:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("接続しました")
            case .waitingForAura:
                ProgressView()
                Text("Aura が見つかりました。QR の読み取りを待っています…")
            case .failed:
                ProgressView()
                Text("Aura を探しています…（AuraCam Link を開いて同じネットワークにつないでください）")
            default:
                ProgressView()
                Text("同じネットワーク上の Aura を探しています…")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(10)
        .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    private func submit() {
        submitting = true
        codeFocused = false
        Task {
            defer { submitting = false }
            do {
                try await connection.pair(code: code)
            } catch {
                codeError = error.localizedDescription
            }
        }
    }

    static func qrImage(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        // QR 自体の白い部分も背景と同じ薄いグレーにする
        let colored = filter.outputImage?.applyingFilter("CIFalseColor", parameters: [
            "inputColor0": CIColor(red: 0, green: 0, blue: 0),
            "inputColor1": CIColor(red: qrBackground, green: qrBackground, blue: qrBackground),
        ])
        guard let output = colored?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
