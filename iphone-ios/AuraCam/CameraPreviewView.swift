import AVFoundation
import SwiftUI

/// AVCaptureSession のプレビュー表示。タップでピント・露出、ピンチでズーム
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    /// タップ：(センサー座標 0〜1, ビュー上の点)
    var onTap: ((CGPoint, CGPoint) -> Void)?
    /// ピンチ：開始時からの拡大率。began で開始
    var onPinch: ((CGFloat, UIGestureRecognizer.State) -> Void)?

    /// プレビューレイヤーを子レイヤーとして持ち、画面の向きに合わせてレイヤーごと回す。
    /// connection.videoRotationAngle を回転のたびに変えると、プレビューが一瞬止まって
    /// 古い向き・縦横比のまま残るので、connection の角度は 0（センサーの向き）に固定する。
    final class PreviewView: UIView {
        let previewLayer = AVCaptureVideoPreviewLayer()
        private var device: AVCaptureDevice?
        private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
        private var rotationObservation: NSKeyValueObservation?

        override init(frame: CGRect) {
            super.init(frame: frame)
            previewLayer.videoGravity = .resizeAspect
            layer.addSublayer(previewLayer)
        }

        required init?(coder: NSCoder) { fatalError() }

        func follow(_ device: AVCaptureDevice?) {
            guard let device, device != self.device else { return }
            self.device = device
            // 前面カメラの向きは RotationCoordinator に聞く（背面は画面の向きから決める）
            let c = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
            rotationCoordinator = c
            rotationObservation = c.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.setNeedsLayout() }
            }
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if let conn = previewLayer.connection, conn.videoRotationAngle != 0, conn.isVideoRotationAngleSupported(0) {
                conn.videoRotationAngle = 0
            }
            let angle = currentAngle()
            let sideways = Int(angle) % 180 != 0
            let size = sideways ? CGSize(width: bounds.height, height: bounds.width) : bounds.size

            // 回転アニメーション中は同じ長さで動かす（UIKit の回転と揃える）。それ以外は即時
            let duration = UIView.inheritedAnimationDuration
            CATransaction.begin()
            if duration > 0 {
                CATransaction.setAnimationDuration(duration)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
            } else {
                CATransaction.setDisableActions(true)
            }
            previewLayer.bounds = CGRect(origin: .zero, size: size)
            previewLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            previewLayer.setAffineTransform(CGAffineTransform(rotationAngle: angle * .pi / 180))
            CATransaction.commit()
        }

        /// センサー（横向き）の映像を時計回りに何度回すと、今の画面で水平になるか
        private func currentAngle() -> CGFloat {
            if device?.position != .front, let o = window?.windowScene?.interfaceOrientation {
                switch o {
                case .portrait: return 90
                case .portraitUpsideDown: return 270
                case .landscapeRight: return 0
                case .landscapeLeft: return 180
                default: break
                }
            }
            return rotationCoordinator?.videoRotationAngleForHorizonLevelPreview ?? 90
        }

        /// ビュー上の点 → センサー座標（0〜1）
        func devicePoint(fromViewPoint p: CGPoint) -> CGPoint {
            previewLayer.captureDevicePointConverted(fromLayerPoint: layer.convert(p, to: previewLayer))
        }
    }

    final class Coordinator: NSObject {
        var parent: CameraPreviewView
        init(_ parent: CameraPreviewView) { self.parent = parent }

        @objc func tapped(_ g: UITapGestureRecognizer) {
            guard let v = g.view as? PreviewView else { return }
            let p = g.location(in: v)
            parent.onTap?(v.devicePoint(fromViewPoint: p), p)
        }

        @objc func pinched(_ g: UIPinchGestureRecognizer) {
            parent.onPinch?(g.scale, g.state)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.backgroundColor = .black
        v.previewLayer.session = session
        v.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)))
        v.addGestureRecognizer(UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinched)))
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        context.coordinator.parent = self
        // カメラ（前面・背面）が変わったら向きの追従もつけ直す
        uiView.follow((session.inputs.first as? AVCaptureDeviceInput)?.device)
    }
}
