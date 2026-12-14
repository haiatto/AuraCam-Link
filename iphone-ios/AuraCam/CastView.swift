import AVFoundation
import SwiftUI

/// Aura の画面を iPhone に映す（Aura 側の MediaProjection）
struct CastView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    /// アプリは縦固定なので、横長の画面は 90° 回して大きく見られるようにする
    @State private var rotated = false
    @State private var isLandscape = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if model.castCodec == "h264" {
                GeometryReader { geo in
                    let rotated = rotated && geo.size.height > geo.size.width
                    CastLayerView(renderer: model.castRenderer)
                        .frame(width: rotated ? geo.size.height : geo.size.width,
                               height: rotated ? geo.size.width : geo.size.height)
                        .rotationEffect(.degrees(rotated ? 90 : 0))
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
                .ignoresSafeArea()
            } else if let img = model.castImage {
                GeometryReader { geo in
                    // 横持ち（iPad）ではそのまま大きく映るので回さない
                    let rotated = rotated && geo.size.height > geo.size.width
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(width: rotated ? geo.size.height : geo.size.width,
                               height: rotated ? geo.size.width : geo.size.height)
                        .rotationEffect(.degrees(rotated ? 90 : 0))
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
                .ignoresSafeArea()
            } else {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text(model.castActive
                         ? "Aura の画面を待っています…"
                         : "Aura で「共有する」を押して、表示される確認で許可してください")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 32)
                }
            }

            VStack {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").font(.headline)
                            .frame(width: 40, height: 40)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                    Spacer()
                    if !isLandscape {
                        Button { withAnimation { rotated.toggle() } } label: {
                            Image(systemName: "rotate.right").font(.headline)
                                .frame(width: 40, height: 40)
                                .background(.black.opacity(0.5), in: Circle())
                        }
                    }
                }
                .foregroundStyle(.white)
                .padding()
                Spacer()
                if model.showVideoStats, !model.castStatsText.isEmpty {
                    Text(model.castStatsText + (model.castCodec.map { " · \($0)" } ?? ""))
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(.bottom, 12)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { isLandscape = $0 }
        .onDisappear { model.closeCast() }
    }
}

/// Aura の画面共有（H.264）を AVSampleBufferDisplayLayer に直接描く
final class CastRenderer {
    let layer: AVSampleBufferDisplayLayer = {
        let l = AVSampleBufferDisplayLayer()
        l.videoGravity = .resizeAspect
        return l
    }()
    private let builder = H264SampleBuilder()
    /// 受信の揺れを吸収するため、この分だけ遅らせて等間隔に表示する
    private static let bufferMs = 70.0
    private var delays: [Double] = []

    init() {
        // レイヤーの時計をホストの時計にそろえ、各フレームに表示する時刻を付ける
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
        if let tb {
            CMTimebaseSetTime(tb, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(tb, rate: 1)
            layer.controlTimebase = tb
        }
    }

    func reset() {
        builder.reset()
        delays.removeAll()
        layer.sampleBufferRenderer.flush()
    }

    /// 失敗したら false（キーフレームを要求する）。sentAt は Aura の送信時刻（epoch ms）
    func enqueue(_ annexB: Data, sentAt: Double) -> Bool {
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
            return false
        }
        // 送信時刻 + （最近 約 3 秒でいちばん早く届いたときの遅れ）+ bufferMs に表示する
        let nowMs = Date().timeIntervalSince1970 * 1000
        delays.append(nowMs - sentAt)
        if delays.count > 90 { delays.removeFirst(delays.count - 90) }
        let wait = (sentAt + (delays.min() ?? 0) + Self.bufferMs - nowMs) / 1000
        let at = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: wait, preferredTimescale: 1_000_000))
        guard let sample = builder.sampleBuffer(from: annexB, presentAt: at) else { return false }
        renderer.enqueue(sample)
        return true
    }
}

/// CastRenderer のレイヤーを表示する
struct CastLayerView: UIViewRepresentable {
    let renderer: CastRenderer

    final class HostView: UIView {
        var hosted: CALayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            hosted?.frame = bounds
        }
    }

    func makeUIView(context: Context) -> HostView {
        let v = HostView()
        v.backgroundColor = .black
        v.layer.addSublayer(renderer.layer)
        v.hosted = renderer.layer
        return v
    }

    func updateUIView(_ uiView: HostView, context: Context) {}
}
