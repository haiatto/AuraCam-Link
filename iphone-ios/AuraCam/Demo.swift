import UIKit

/// README 用のスクリーンショットを撮るためのデモモード。
/// 起動引数に `-demo` を付けたときだけ有効（シミュレーターで撮る想定）。カメラ・ネットワークは使わず、
/// プレビューやサムネイルはコードで描いたサンプル画像、接続先・QR は見本の値にする。
/// `-demoScene settings` / `-demoScene pairing` で設定・ペアリング画面を開いた状態から始める。
enum Demo {
    static let enabled = ProcessInfo.processInfo.arguments.contains("-demo")
    static var scene: String { UserDefaults.standard.string(forKey: "demoScene") ?? "" }

    static let auraName = "Aura"
    static let host = "192.0.2.20"
    /// 本物の認証キーではない見本の QR
    static let qrString = "auracam://key?t=DEMO-NOT-A-REAL-KEY&n=iPhone"

    static let preview = scenery(seed: 7, size: CGSize(width: 900, height: 1200))
    static let thumbnail = scenery(seed: 3, size: CGSize(width: 160, height: 160))

    static let capabilities: CameraCapabilities = {
        var c = CameraCapabilities()
        c.lenses = [0.5, 1, 2, 4]
        c.zoomMin = 0.5
        c.zoomMax = 15
        c.isoMin = 32
        c.isoMax = 3200
        c.shutterMin = 1.0 / 8000
        c.shutterMax = 1
        c.manualExposure = true
        c.manualFocus = true
        c.customWhiteBalance = true
        c.flash = true
        return c
    }()

    /// 空・山・湖の風景（Aura 側のデモと同じ作り）
    static func scenery(seed: Int, size: CGSize) -> UIImage {
        var rng = SplitMix(seed: UInt64(seed * 7919 + 13))
        let w = size.width, h = size.height
        let hue = CGFloat((seed * 47) % 360) / 360
        let sky1 = UIColor(hue: hue, saturation: 0.55, brightness: 0.95, alpha: 1)
        let sky2 = UIColor(hue: (hue + 40 / 360).truncatingRemainder(dividingBy: 1), saturation: 0.35, brightness: 1, alpha: 1)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let c = ctx.cgContext
            let horizon = h * (0.55 + rng.next() * 0.1)
            let space = CGColorSpaceCreateDeviceRGB()
            if let g = CGGradient(colorsSpace: space, colors: [sky1.cgColor, sky2.cgColor] as CFArray, locations: nil) {
                c.saveGState(); c.clip(to: CGRect(x: 0, y: 0, width: w, height: horizon))
                c.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: horizon), options: [])
                c.restoreGState()
            }
            UIColor(red: 1, green: 0.94, blue: 0.78, alpha: 0.9).setFill()
            let r = min(w, h) * 0.07
            c.fillEllipse(in: CGRect(x: w * (0.2 + rng.next() * 0.6) - r, y: horizon * (0.25 + rng.next() * 0.35) - r, width: r * 2, height: r * 2))
            for layer in 0..<3 {
                UIColor(hue: (hue + 0.5 + CGFloat(layer) * 0.03).truncatingRemainder(dividingBy: 1),
                        saturation: 0.35, brightness: 0.55 - CGFloat(layer) * 0.15, alpha: 1).setFill()
                let base = horizon - h * (0.08 + 0.06 * CGFloat(2 - layer))
                c.move(to: CGPoint(x: 0, y: horizon))
                var x: CGFloat = 0
                while x <= w {
                    c.addLine(to: CGPoint(x: x, y: base - rng.next() * h * 0.12))
                    x += w / (4 + CGFloat(Int(rng.next() * 4)))
                }
                c.addLine(to: CGPoint(x: w, y: horizon))
                c.closePath()
                c.fillPath()
            }
            let lake = UIColor(hue: hue, saturation: 0.6, brightness: 0.45, alpha: 1)
            if let g = CGGradient(colorsSpace: space, colors: [sky2.cgColor, lake.cgColor] as CFArray, locations: nil) {
                c.saveGState(); c.clip(to: CGRect(x: 0, y: horizon, width: w, height: h - horizon))
                c.drawLinearGradient(g, start: CGPoint(x: 0, y: horizon), end: CGPoint(x: 0, y: h), options: [])
                c.restoreGState()
            }
        }
    }

    private struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        /// 0〜1 の乱数
        mutating func next() -> CGFloat {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return CGFloat((z ^ (z >> 31)) >> 11) / CGFloat(1 << 53)
        }
    }
}
