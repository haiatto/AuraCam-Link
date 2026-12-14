// app-icon.svg と同じ図形を CoreGraphics で描いて PNG に書き出す（アルファなし）
// 使い方: swift design/render-icon.swift <出力.png> [一辺のピクセル数]
import AppKit

let out = CommandLine.arguments[1]
let size = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 1024
let s = CGFloat(size) / 1024
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                    space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
// SVG と同じく左上原点にする
ctx.translateBy(x: 0, y: CGFloat(size)); ctx.scaleBy(x: s, y: -s)

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}
func gradient(_ a: UInt32, _ b: UInt32) -> CGGradient {
    CGGradient(colorsSpace: srgb, colors: [rgb(a), rgb(b)] as CFArray, locations: [0, 1])!
}
let navy = rgb(0x1E2440), orange = rgb(0xFF6B4A)

// 背景
ctx.drawLinearGradient(gradient(0xFBF7F1, 0xEDE5DA), start: .zero, end: CGPoint(x: 1024, y: 1024), options: [])

// スマホとレンズ
ctx.setFillColor(navy)
ctx.addPath(CGPath(roundedRect: CGRect(x: 190, y: 420, width: 250, height: 440), cornerWidth: 54, cornerHeight: 54, transform: nil))
ctx.fillPath()
ctx.setFillColor(orange); ctx.fillEllipse(in: CGRect(x: 315 - 74, y: 640 - 74, width: 148, height: 148))
ctx.setFillColor(navy); ctx.fillEllipse(in: CGRect(x: 315 - 37, y: 640 - 37, width: 74, height: 74))

// 点線の弧
ctx.setStrokeColor(orange); ctx.setLineWidth(24); ctx.setLineCap(.round); ctx.setLineDash(phase: 0, lengths: [2, 46])
ctx.move(to: CGPoint(x: 440, y: 420)); ctx.addQuadCurve(to: CGPoint(x: 590, y: 300), control: CGPoint(x: 480, y: 300))
ctx.strokePath()
ctx.setLineDash(phase: 0, lengths: [])

// サングラス
func lens(_ m: CGFloat) -> CGPath {
    // 左レンズの座標。右レンズは x = 1400 - x で左右反転
    let x = { (v: CGFloat) in m < 0 ? 1400 - v : v }
    let p = CGMutablePath()
    p.move(to: CGPoint(x: x(485.5), y: 250)); p.addLine(to: CGPoint(x: x(690.1), y: 250))
    p.addLine(to: CGPoint(x: x(685.1), y: 321.3))
    p.addQuadCurve(to: CGPoint(x: x(616.9), y: 385.2), control: CGPoint(x: x(678.9), y: 381.4))
    p.addLine(to: CGPoint(x: x(550.6), y: 385.2))
    p.addQuadCurve(to: CGPoint(x: x(486.7), y: 321.3), control: CGPoint(x: x(491.7), y: 381.4))
    p.closeSubpath()
    return p
}
for m: CGFloat in [1, -1] {
    let p = lens(m)
    ctx.saveGState(); ctx.addPath(p); ctx.clip()
    ctx.drawLinearGradient(gradient(0x05060C, 0x2A2D3C), start: CGPoint(x: 0, y: 250), end: CGPoint(x: 0, y: 385), options: [])
    ctx.restoreGState()
    ctx.addPath(p); ctx.setStrokeColor(navy); ctx.setLineWidth(14.9); ctx.setLineJoin(.round); ctx.strokePath()
}
ctx.setFillColor(navy)
ctx.addPath(CGPath(roundedRect: CGRect(x: 470.6, y: 233.9, width: 458.8, height: 32.2), cornerWidth: 16.1, cornerHeight: 16.1, transform: nil))
ctx.fillPath()

// 光
ctx.setStrokeColor(rgb(0xFFFFFF, 0.35)); ctx.setLineWidth(9.9); ctx.setLineCap(.round)
ctx.move(to: CGPoint(x: 519.6, y: 299.6)); ctx.addLine(to: CGPoint(x: 547.5, y: 277.3))
ctx.move(to: CGPoint(x: 519.6, y: 343.0)); ctx.addLine(to: CGPoint(x: 578.5, y: 293.4))
ctx.strokePath()

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
