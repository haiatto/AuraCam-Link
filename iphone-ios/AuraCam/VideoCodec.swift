import AVFoundation
import Foundation
import QuartzCore
import VideoToolbox

/// WebSocket の映像バイナリフレーム：[種類 1B][フラグ 1B][送信時刻 epoch ms 8B][ペイロード]
enum VideoPacket {
    static let jpeg: UInt8 = 0
    static let h264: UInt8 = 1

    static func make(type: UInt8, keyframe: Bool, payload: Data) -> Data {
        var d = Data(capacity: payload.count + 10)
        d.append(type)
        d.append(keyframe ? 1 : 0)
        var ts = UInt64(Date().timeIntervalSince1970 * 1000).bigEndian
        withUnsafeBytes(of: &ts) { d.append(contentsOf: $0) }
        d.append(payload)
        return d
    }

    struct Parsed {
        let type: UInt8
        let keyframe: Bool
        let sentAt: Double
        let payload: Data
    }

    static func parse(_ d: Data) -> Parsed? {
        guard d.count > 10 else { return nil }
        let b = [UInt8](d.prefix(10))
        var ts: UInt64 = 0
        for i in 2..<10 { ts = ts << 8 | UInt64(b[i]) }
        return Parsed(type: b[0], keyframe: b[1] & 1 == 1, sentAt: Double(ts), payload: d.subdata(in: (d.startIndex + 10)..<d.endIndex))
    }
}

/// 受信した映像の fps と遅延（送信時刻との差）を数える
final class VideoStats {
    private var count = 0
    private var latencySum = 0.0
    private var windowStart = CACurrentMediaTime()
    private(set) var fps = 0.0
    private(set) var latencyMs = 0.0

    /// 1 秒ごとに true を返す（表示を更新する合図）
    func record(sentAt: Double) -> Bool {
        count += 1
        latencySum += Date().timeIntervalSince1970 * 1000 - sentAt
        let now = CACurrentMediaTime()
        guard now - windowStart >= 1 else { return false }
        fps = Double(count) / (now - windowStart)
        latencyMs = latencySum / Double(count)
        count = 0
        latencySum = 0
        windowStart = now
        return true
    }
}

/// カメラ映像を H.264 (Annex-B) にする。キーフレームには SPS/PPS を前に付ける
final class H264Encoder {
    var maxSide = 1280
    var fps: Int32 = 30
    /// キーフレームの間隔（秒）。足りないときは Aura から要求される
    var keyframeInterval = 4
    private var bitRate = 4_000_000

    /// (Annex-B のアクセスユニット, キーフレームか)
    var onEncoded: ((Data, Bool) -> Void)?
    /// 解像度が決まった・変わった
    var onConfig: ((Int, Int) -> Void)?

    private var session: VTCompressionSession?
    /// ハードウェアエンコーダで動いているか（作ってから確かめる）
    private(set) var usingHardware: Bool?
    private var transfer: VTPixelTransferSession?
    private var width = 0
    private var height = 0
    private let lock = NSLock()
    private var forceKeyframe = false

    func requestKeyframe() {
        lock.lock(); forceKeyframe = true; lock.unlock()
    }

    /// 送れる量に合わせてビットレートを変える（エンコーダは作り直さない）
    func setBitRate(_ rate: Int) {
        lock.lock()
        bitRate = rate
        let s = session
        lock.unlock()
        if let s { Self.applyBitRate(rate, to: s) }
    }

    /// 平均ビットレートに加えて、短い区間の上限でキーフレームが大きくなりすぎないようにする
    private static func applyBitRate(_ rate: Int, to s: VTCompressionSession) {
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: rate as CFNumber)
        let bytesPerSecond = Double(rate) / 8
        let limits = [bytesPerSecond * 1.5, 1.0, bytesPerSecond * 0.5, 0.2] as CFArray
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
    }

    /// 今エンコードしている解像度（まだなければ nil）
    var currentSize: (width: Int, height: Int)? {
        lock.lock(); defer { lock.unlock() }
        return width > 0 ? (width, height) : nil
    }

    func invalidate() {
        lock.lock()
        let old = session
        session = nil; width = 0; height = 0
        lock.unlock()
        if let old { VTCompressionSessionInvalidate(old) }
    }

    func encode(_ source: CVPixelBuffer, pts: CMTime) {
        let sw = CVPixelBufferGetWidth(source), sh = CVPixelBufferGetHeight(source)
        let scale = min(1, Double(maxSide) / Double(max(sw, sh)))
        let w = Int(Double(sw) * scale) / 2 * 2, h = Int(Double(sh) * scale) / 2 * 2
        if session == nil || w != width || h != height {
            guard makeSession(width: w, height: h) else { return }
            onConfig?(w, h)
        }
        guard let session, let transfer, let pool = VTCompressionSessionGetPixelBufferPool(session) else { return }
        var scaled: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &scaled)
        guard let scaled, VTPixelTransferSessionTransferImage(transfer, from: source, to: scaled) == noErr else { return }

        lock.lock()
        let key = forceKeyframe
        forceKeyframe = false
        lock.unlock()
        let props = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(session, imageBuffer: scaled, presentationTimeStamp: pts,
                                        duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let sample, let self else { return }
            self.emit(sample)
        }
    }

    private func makeSession(width w: Int, height h: Int) -> Bool {
        invalidate()
        var s: VTCompressionSession?
        // ハードウェアエンコーダを使う（iOS では基本ハードウェアだが明示する）
        var spec: CFDictionary?
        if #available(iOS 17.4, *) {
            spec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanTrue] as CFDictionary
        }
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_H264,
                                         encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                         outputCallback: nil, refcon: nil, compressionSessionOut: &s) == noErr, let s else { return false }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        lock.lock(); let rate = bitRate; lock.unlock()
        Self.applyBitRate(rate, to: s)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (Int(fps) * keyframeInterval) as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: keyframeInterval as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(s)
        if #available(iOS 17.4, *) {
            var hw: CFTypeRef?
            VTSessionCopyProperty(s, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                  allocator: nil, valueOut: &hw)
            usingHardware = (hw as? Bool) ?? false
        }
        if transfer == nil {
            var t: VTPixelTransferSession?
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &t)
            transfer = t
        }
        lock.lock(); session = s; width = w; height = h; lock.unlock()
        return true
    }

    private func emit(_ sample: CMSampleBuffer) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let key = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        var out = Data()
        let startCode: [UInt8] = [0, 0, 0, 1]
        if key, let fd = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                               nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    out.append(contentsOf: startCode)
                    out.append(ptr, count: size)
                }
            }
        }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        var total = 0
        var base: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total,
                                          dataPointerOut: &base) == noErr, let base else { return }
        // AVCC（4 バイト長 + NAL）を Annex-B（スタートコード + NAL）に
        base.withMemoryRebound(to: UInt8.self, capacity: total) { p in
            var offset = 0
            while offset + 4 <= total {
                let len = Int(p[offset]) << 24 | Int(p[offset + 1]) << 16 | Int(p[offset + 2]) << 8 | Int(p[offset + 3])
                offset += 4
                guard len > 0, offset + len <= total else { break }
                out.append(contentsOf: startCode)
                out.append(p + offset, count: len)
                offset += len
            }
        }
        onEncoded?(out, key)
    }
}

/// Annex-B の H.264 を AVSampleBufferDisplayLayer 用の CMSampleBuffer にする
final class H264SampleBuilder {
    private var format: CMVideoFormatDescription?

    func reset() { format = nil }

    /// presentAt を渡すと その時刻に表示（ジッタバッファ）。nil ならすぐ表示
    func sampleBuffer(from annexB: Data, presentAt: CMTime? = nil) -> CMSampleBuffer? {
        var sps: Data?, pps: Data?
        var avcc = Data()
        for nal in Self.nalUnits(annexB) {
            guard let first = nal.first else { continue }
            switch first & 0x1F {
            case 7: sps = nal
            case 8: pps = nal
            default:
                var len = UInt32(nal.count).bigEndian
                withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
                avcc.append(nal)
            }
        }
        if let sps, let pps { format = Self.makeFormat(sps: sps, pps: pps) ?? format }
        guard let format, !avcc.isEmpty else { return nil }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        avcc.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count) }
        var sample: CMSampleBuffer?
        var size = avcc.count
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: presentAt ?? .invalid, decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: presentAt == nil ? 0 : 1,
                                        sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if presentAt == nil, let arr = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    private static func makeFormat(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var fd: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { s in
            pps.withUnsafeBytes { p in
                let ptrs = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                                                                           parameterSetPointers: ptrs, parameterSetSizes: sizes,
                                                                           nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
            }
        }
        return status == noErr ? fd : nil
    }

    /// スタートコード（00 00 01 / 00 00 00 01）で区切られた NAL を取り出す
    static func nalUnits(_ d: Data) -> [Data] {
        let b = [UInt8](d)
        var units: [Data] = []
        var start = -1
        var i = 0
        while i + 2 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                if start >= 0 {
                    var end = i
                    if end > start, b[end - 1] == 0 { end -= 1 }
                    units.append(Data(b[start..<end]))
                }
                i += 3
                start = i
            } else {
                i += 1
            }
        }
        if start >= 0, start < b.count { units.append(Data(b[start...])) }
        return units
    }
}

/// カクつき調査用：送信側のフレームの流れを 1 秒ごとにまとめて Aura に送る（Aura の logcat に出る）
final class StreamTrace: NSObject {
    static let shared = StreamTrace()
    override private init() { super.init() }
    private let lock = NSLock()
    private var captured = 0, encoded = 0, keys = 0, keyBytes = 0, pBytes = 0, pMax = 0
    private var sent = 0, dropFull = 0, dropWaitKey = 0, waitStarts = 0
    private var lastCapture = 0.0, captureGapMax = 0.0
    private var lastSend = 0.0, sendGapMax = 0.0
    private var mainHopMax = 0.0, completeSum = 0.0, completeMax = 0.0, completeCount = 0
    private var waitSince = 0.0, waitTotal = 0.0
    private var windowStart = CACurrentMediaTime()
    private var lastTick = 0.0, mainStallMax = 0.0
    private var displayLink: CADisplayLink?

    /// メインスレッドが何 ms 止まったか（画面更新の間隔の最大）を数える
    @MainActor func watchMainThread() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        with {
            if lastTick > 0 { mainStallMax = max(mainStallMax, now - lastTick) }
            lastTick = now
        }
    }

    private func with(_ f: () -> Void) { lock.lock(); f(); lock.unlock() }

    func capture() {
        let now = CACurrentMediaTime()
        with {
            captured += 1
            if lastCapture > 0 { captureGapMax = max(captureGapMax, now - lastCapture) }
            lastCapture = now
        }
    }

    func encodedFrame(bytes: Int, key: Bool) {
        with {
            encoded += 1
            if key { keys += 1; keyBytes += bytes } else { pBytes += bytes; pMax = max(pMax, bytes) }
        }
    }

    func mainHop(_ s: Double) { with { mainHopMax = max(mainHopMax, s) } }

    func sentFrame() {
        let now = CACurrentMediaTime()
        with {
            sent += 1
            if lastSend > 0 { sendGapMax = max(sendGapMax, now - lastSend) }
            lastSend = now
            if waitSince > 0 { waitTotal += now - waitSince; waitSince = 0 }
        }
    }

    func dropped(full: Bool, startedWaiting: Bool) {
        let now = CACurrentMediaTime()
        with {
            if full { dropFull += 1 } else { dropWaitKey += 1 }
            if startedWaiting { waitStarts += 1; waitSince = now }
        }
    }

    func completed(after s: Double) {
        with { completeSum += s; completeMax = max(completeMax, s); completeCount += 1 }
    }

    /// 1 秒たったらまとめた 1 行を返す
    func line() -> String? {
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        guard now - windowStart >= 1 else { return nil }
        if waitSince > 0 { waitTotal += now - waitSince; waitSince = now }
        let pCount = max(1, encoded - keys)
        let s = String(format: "cap=%d capGapMax=%.0fms enc=%d key=%d keyKB=%.1f pKBavg=%.1f pKBmax=%.1f sent=%d sendGapMax=%.0fms dropFull=%d dropWaitKey=%d waitStarts=%d waitMs=%.0f mainHopMax=%.0fms mainStallMax=%.0fms sendDoneAvg=%.0fms sendDoneMax=%.0fms",
                       captured, captureGapMax * 1000, encoded, keys, keys > 0 ? Double(keyBytes) / Double(keys) / 1024 : 0,
                       Double(pBytes) / Double(pCount) / 1024, Double(pMax) / 1024, sent, sendGapMax * 1000,
                       dropFull, dropWaitKey, waitStarts, waitTotal * 1000, mainHopMax * 1000, mainStallMax * 1000,
                       completeCount > 0 ? completeSum / Double(completeCount) * 1000 : 0, completeMax * 1000)
        captured = 0; encoded = 0; keys = 0; keyBytes = 0; pBytes = 0; pMax = 0
        sent = 0; dropFull = 0; dropWaitKey = 0; waitStarts = 0
        captureGapMax = 0; sendGapMax = 0; mainHopMax = 0; mainStallMax = 0; completeSum = 0; completeMax = 0; completeCount = 0
        waitTotal = 0
        windowStart = now
        return s
    }
}
