// The phone's screen and voice for a help conversation: this app's screens through ReplayKit's
// in-app capture and a VideoToolbox H.264 encoder, voice as Opus through the system's converter.
// Nothing starts without the person's own tap and the system's prompt.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

import Foundation

/// What the phone can do in a help conversation.
public struct HelpMediaCaps: Equatable {
    public var screen: Bool
    public var voice: Bool

    /// The whole screen; on iOS only this app's screens are shared, so false.
    public var wholeScreen: Bool

    public init(screen: Bool = false, voice: Bool = false, wholeScreen: Bool = false) {
        self.screen = screen
        self.voice = voice
        self.wholeScreen = wholeScreen
    }
}

/// The phone's media: `SystemHelpMedia` in the app, a fake in tests. Handlers are called on the
/// main actor.
@MainActor
public protocol HelpMedia: AnyObject {
    func caps() async -> HelpMediaCaps

    /// Asks the person and starts sharing; answers "ok", "denied" or "failed".
    func startScreen() async -> String

    func stopScreen()

    /// The next picture is whole.
    func keyFrame()

    /// Encoded pictures while sharing; nil: the system stopped the sharing.
    var onPicture: ((HelpPicture?) -> Void)? { get set }

    /// Asks for the microphone and starts it; answers "ok", "denied", "missing" or "failed".
    func startMic() async -> String

    func stopMic()

    /// Opus packets of the microphone (48 kHz, mono, 20 ms).
    var onVoicePacket: ((Data) -> Void)? { get set }

    /// One Opus packet of a staff member's voice, played on that staff member's player.
    func play(_ player: String, _ packet: Data)

    func stopPlayer(_ player: String)
}

/// No screen and no voice: what platforms without the phone's media have.
@MainActor
public final class NoHelpMedia: HelpMedia {
    public var onPicture: ((HelpPicture?) -> Void)?
    public var onVoicePacket: ((Data) -> Void)?

    public init() {}

    public func caps() async -> HelpMediaCaps { HelpMediaCaps() }
    public func startScreen() async -> String { "failed" }
    public func stopScreen() {}
    public func keyFrame() {}
    public func startMic() async -> String { "failed" }
    public func stopMic() {}
    public func play(_ player: String, _ packet: Data) {}
    public func stopPlayer(_ player: String) {}
}

#if os(iOS)
import AVFoundation
import CoreImage
import ReplayKit
import UIKit
import VideoToolbox

/// The phone's own screen and voice.
@MainActor
public final class SystemHelpMedia: HelpMedia {
    public var onPicture: ((HelpPicture?) -> Void)?
    public var onVoicePacket: ((Data) -> Void)?
    private lazy var capture = HelpCapture { [weak self] picture in
        Task { @MainActor in self?.onPicture?(picture) }
    }
    private lazy var voice = HelpVoice { [weak self] packet in
        Task { @MainActor in self?.onVoicePacket?(packet) }
    }

    public init() {}

    public func caps() async -> HelpMediaCaps {
        HelpMediaCaps(screen: RPScreenRecorder.shared().isAvailable, voice: HelpVoice.supported, wholeScreen: false)
    }

    public func startScreen() async -> String {
        await withCheckedContinuation { c in capture.start { c.resume(returning: $0) } }
    }

    public func stopScreen() { capture.stop() }

    public func keyFrame() { capture.keyFrame() }

    public func startMic() async -> String {
        await withCheckedContinuation { c in voice.startMic { c.resume(returning: $0) } }
    }

    public func stopMic() { voice.stopMic() }

    public func play(_ player: String, _ packet: Data) { voice.play(player, packet) }

    public func stopPlayer(_ player: String) { voice.stopPlayer(player) }
}

/// This app's screens: ReplayKit's in-app capture (the system asks the person first), scaled to
/// at most 1280 on the long side, about ten pictures a second, H.264 Annex B with the parameter
/// sets before every whole picture.
final class HelpCapture: @unchecked Sendable {
    private let out: (HelpPicture?) -> Void
    private let queue = DispatchQueue(label: "sassist-video")
    private var session: VTCompressionSession?
    private var width: Int32 = 0
    private var height: Int32 = 0
    private var forceKey = true
    private var lastPts = -1.0
    private var pool: CVPixelBufferPool?
    private let ci = CIContext(options: [.useSoftwareRenderer: false])
    private var running = false

    init(out: @escaping (HelpPicture?) -> Void) {
        self.out = out
    }

    func start(_ done: @escaping (String) -> Void) {
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable, !running else {
            done(running ? "ok" : "failed")
            return
        }
        recorder.isMicrophoneEnabled = false
        running = true
        recorder.startCapture(handler: { [weak self] sample, type, error in
            guard let self = self, error == nil, type == .video else { return }
            self.queue.async { self.frame(sample) }
        }, completionHandler: { [weak self] error in
            DispatchQueue.main.async {
                if let error = error {
                    self?.running = false
                    let denied = (error as NSError).code == RPRecordingErrorCode.userDeclined.rawValue
                    done(denied ? "denied" : "failed")
                } else {
                    done("ok")
                }
            }
        })
    }

    func stop() {
        guard running else { return }
        running = false
        RPScreenRecorder.shared().stopCapture { _ in }
        queue.async {
            if let s = self.session {
                VTCompressionSessionInvalidate(s)
            }
            self.session = nil
            self.pool = nil
            self.lastPts = -1
        }
    }

    func keyFrame() {
        queue.async { self.forceKey = true }
    }

    private func frame(_ sample: CMSampleBuffer) {
        guard running, let image = CMSampleBufferGetImageBuffer(sample) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let t = CMTimeGetSeconds(pts)
        if lastPts >= 0 && t - lastPts < 0.095 && !forceKey { return }
        lastPts = t
        let sw = CVPixelBufferGetWidth(image)
        let sh = CVPixelBufferGetHeight(image)
        let f = min(1.0, 1280.0 / Double(max(sw, sh)))
        let w = Int32(max(16, (Double(sw) * f / 2).rounded() * 2))
        let h = Int32(max(16, (Double(sh) * f / 2).rounded() * 2))
        if session == nil || w != width || h != height {
            if !open(w, h) { return }
        }
        guard let s = session, let scaled = scale(image, w, h) else { return }
        var props: CFDictionary?
        if forceKey {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            forceKey = false
        }
        VTCompressionSessionEncodeFrame(s, imageBuffer: scaled, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, buffer in
            guard status == noErr, let buffer = buffer else { return }
            self?.encoded(buffer)
        }
    }

    private func open(_ w: Int32, _ h: Int32) -> Bool {
        if let s = session { VTCompressionSessionInvalidate(s) }
        session = nil
        var s: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: w, height: h, codecType: kCMVideoCodecType_H264,
                                                encoderSpecification: nil, imageBufferAttributes: nil,
                                                compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                                compressionSessionOut: &s)
        guard status == noErr, let made = s else { return false }
        VTSessionSetProperty(made, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(made, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(made, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(made, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: 1_200_000))
        VTSessionSetProperty(made, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: 10))
        VTSessionSetProperty(made, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 5))
        VTCompressionSessionPrepareToEncodeFrames(made)
        session = made
        width = w
        height = h
        forceKey = true
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: Int(w),
            kCVPixelBufferHeightKey as String: Int(h),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
        pool = p
        return true
    }

    private func scale(_ image: CVPixelBuffer, _ w: Int32, _ h: Int32) -> CVPixelBuffer? {
        if CVPixelBufferGetWidth(image) == Int(w) && CVPixelBufferGetHeight(image) == Int(h) { return image }
        guard let pool = pool else { return nil }
        var outBuffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outBuffer)
        guard let target = outBuffer else { return nil }
        let source = CIImage(cvPixelBuffer: image)
        let sx = CGFloat(w) / source.extent.width
        let sy = CGFloat(h) / source.extent.height
        ci.render(source.transformed(by: CGAffineTransform(scaleX: sx, y: sy)), to: target)
        return target
    }

    /// AVCC (length-prefixed) → Annex B, the parameter sets first on a whole picture.
    private func encoded(_ buffer: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return }
        var key = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            key = !notSync
        }
        let start: [UInt8] = [0, 0, 0, 1]
        var data = Data()
        if key, let format = CMSampleBufferGetFormatDescription(buffer) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                               nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let p = pointer {
                    data.append(contentsOf: start)
                    data.append(p, count: size)
                }
            }
        }
        var length = 0
        var pointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                          dataPointerOut: &pointer) == noErr, let base = pointer else { return }
        var at = 0
        base.withMemoryRebound(to: UInt8.self, capacity: length) { bytes in
            while at + 4 <= length {
                let n = Int(UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3]))
                at += 4
                if n <= 0 || at + n > length { break }
                data.append(contentsOf: start)
                data.append(bytes + at, count: n)
                at += n
            }
        }
        let ms = Int(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer)) * 1000) & 0x7fffffff
        out(HelpPicture(data: data, key: key, width: Int(width), height: Int(height), timeMs: ms))
    }
}

/// Voice with the staff: the microphone as Opus packets (48 kHz, mono, 20 ms, the browser's
/// format) through AVAudioConverter, and each staff member's packets decoded and played on a
/// player node of their own. Voice processing on the input cancels the loudspeaker's echo.
final class HelpVoice: @unchecked Sendable {
    static let supported: Bool = opusFormat != nil

    private static let opusFormat: AVAudioFormat? = {
        var desc = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
                                               mFramesPerPacket: 960, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0,
                                               mReserved: 0)
        return AVAudioFormat(streamDescription: &desc)
    }()

    private static let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!

    private let out: (Data) -> Void
    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "sassist-voice")
    private var micOn = false
    private var encoder: AVAudioConverter?
    private var resampler: AVAudioConverter?
    private var pending: AVAudioPCMBuffer?
    private var players: [String: (node: AVAudioPlayerNode, decoder: AVAudioConverter)] = [:]

    init(out: @escaping (Data) -> Void) {
        self.out = out
    }

    private func session() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
        try s.setActive(true)
    }

    private func startEngine() throws {
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    func startMic(_ done: @escaping (String) -> Void) {
        guard HelpVoice.supported, let opus = HelpVoice.opusFormat else {
            done("failed")
            return
        }
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            DispatchQueue.main.async {
                guard granted else {
                    done("denied")
                    return
                }
                if self.micOn {
                    done("ok")
                    return
                }
                do {
                    try self.session()
                    let input = self.engine.inputNode
                    try? input.setVoiceProcessingEnabled(true)
                    let format = input.outputFormat(forBus: 0)
                    guard format.channelCount > 0 else {
                        done("missing")
                        return
                    }
                    self.resampler = AVAudioConverter(from: format, to: HelpVoice.pcm)
                    self.encoder = AVAudioConverter(from: HelpVoice.pcm, to: opus)
                    self.encoder?.bitRate = 32000
                    self.pending = AVAudioPCMBuffer(pcmFormat: HelpVoice.pcm, frameCapacity: 960 * 8)
                    input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                        guard let self else { return }
                        self.queue.async { self.captured(buffer) }
                    }
                    try self.startEngine()
                    self.micOn = true
                    done("ok")
                } catch {
                    self.engine.inputNode.removeTap(onBus: 0)
                    done("failed")
                }
            }
        }
    }

    func stopMic() {
        guard micOn else { return }
        micOn = false
        engine.inputNode.removeTap(onBus: 0)
        queue.async {
            self.encoder = nil
            self.resampler = nil
            self.pending = nil
        }
        stopEngineIfIdle()
    }

    private func stopEngineIfIdle() {
        if !micOn && players.isEmpty {
            engine.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// Microphone audio: to 48 kHz mono, then Opus packets of 960 samples.
    private func captured(_ buffer: AVAudioPCMBuffer) {
        guard micOn, let resampler = resampler, let pending = pending else { return }
        let ratio = 48000.0 / buffer.format.sampleRate
        guard let mono = AVAudioPCMBuffer(pcmFormat: HelpVoice.pcm,
                                          frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64) else { return }
        var given = false
        resampler.convert(to: mono, error: nil) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return buffer
        }
        // Append to the frames waiting for a whole packet.
        let n = Int(mono.frameLength)
        guard n > 0, let src = mono.floatChannelData?[0], let dst = pending.floatChannelData?[0] else { return }
        var have = Int(pending.frameLength)
        let room = Int(pending.frameCapacity) - have
        let take = min(n, room)
        dst.advanced(by: have).update(from: src, count: take)
        have += take
        pending.frameLength = AVAudioFrameCount(have)
        while Int(pending.frameLength) >= 960 {
            encodePacket(from: pending)
        }
    }

    private func encodePacket(from pending: AVAudioPCMBuffer) {
        guard let encoder = encoder, let opus = HelpVoice.opusFormat,
              let frame = AVAudioPCMBuffer(pcmFormat: HelpVoice.pcm, frameCapacity: 960),
              let src = pending.floatChannelData?[0], let dst = frame.floatChannelData?[0] else {
            pending.frameLength = 0
            return
        }
        dst.update(from: src, count: 960)
        frame.frameLength = 960
        let left = Int(pending.frameLength) - 960
        if left > 0 { src.update(from: src.advanced(by: 960), count: left) }
        pending.frameLength = AVAudioFrameCount(left)
        let packet = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: 1500)
        var given = false
        var error: NSError?
        let status = encoder.convert(to: packet, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return frame
        }
        guard status != .error, packet.packetCount > 0, let descs = packet.packetDescriptions else { return }
        let size = Int(descs[0].mDataByteSize)
        let offset = Int(descs[0].mStartOffset)
        guard size > 0 else { return }
        out(Data(bytes: packet.data.advanced(by: offset), count: size))
    }

    func play(_ id: String, _ data: Data) {
        guard let opus = HelpVoice.opusFormat else { return }
        if players[id] == nil {
            guard let decoder = AVAudioConverter(from: opus, to: HelpVoice.pcm) else { return }
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: HelpVoice.pcm)
            players[id] = (node, decoder)
            do {
                try session()
                try startEngine()
            } catch {
                return
            }
            node.play()
        }
        guard let player = players[id] else { return }
        let packet = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: max(data.count, 1))
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress { packet.data.copyMemory(from: base, byteCount: data.count) }
        }
        packet.byteLength = UInt32(data.count)
        packet.packetCount = 1
        packet.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                     mDataByteSize: UInt32(data.count))
        guard let pcm = AVAudioPCMBuffer(pcmFormat: HelpVoice.pcm, frameCapacity: 5760) else { return }
        var given = false
        var error: NSError?
        _ = player.decoder.convert(to: pcm, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return packet
        }
        if pcm.frameLength > 0 { player.node.scheduleBuffer(pcm, completionHandler: nil) }
    }

    func stopPlayer(_ id: String) {
        guard let player = players.removeValue(forKey: id) else { return }
        player.node.stop()
        engine.detach(player.node)
        stopEngineIfIdle()
    }
}
#endif
