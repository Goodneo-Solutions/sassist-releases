// The visitor's shared screen at the staff member's device: whole encoded pictures decoded by
// VideoToolbox and shown on an AVSampleBufferDisplayLayer. H.264 (the phones' pictures) is always
// decoded; VP9 (a browser's pictures) where the system has a VP9 decoder; VP8 never.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// What the decoder of one surface says: "size" (the picture's size in pixels, with the first
/// decoded picture and when it changes) or "error" (the picture was lost; a whole one is needed).
public struct StaffScreenEvent: Equatable {
    public var surface: Int
    public var kind: String
    public var width: Int
    public var height: Int

    public init(surface: Int, kind: String, width: Int = 0, height: Int = 0) {
        self.surface = surface
        self.kind = kind
        self.width = width
        self.height = height
    }
}

/// The device's decoder of a shared screen: `SystemStaffScreenView` in the app, a fake in tests.
/// Handlers are called on the main actor.
@MainActor
public protocol StaffScreenView: AnyObject {
    /// The codec ids this device decodes (1 VP9, 3 VP8, 4 H.264); empty when it shows no screen.
    func codecs() async -> [UInt8]

    /// A surface to draw the pictures on and its decoder's events; nil when there is none.
    func open(onEvent: @escaping (StaffScreenEvent) -> Void) async -> Int?

    /// One whole encoded picture for the surface's decoder.
    func picture(_ surface: Int, _ picture: HelpPicture)

    func close(_ surface: Int)
}

/// The system's decoders: one `AVSampleBufferDisplayLayer` per surface (`layer(for:)`).
@MainActor
public final class SystemStaffScreenView: StaffScreenView {
    private var decoders: [Int: StaffScreenDecoder] = [:]
    private var next = 0

    public init() {}

    /// H.264 always; VP9 where the system has a decoder for it (probed once).
    nonisolated public static let supportedCodecs: [UInt8] = StaffScreenDecoder.vp9Supported ? [codecH264, codecVp9] : [codecH264]

    public func codecs() async -> [UInt8] { Self.supportedCodecs }

    public func open(onEvent: @escaping (StaffScreenEvent) -> Void) async -> Int? {
        next += 1
        let id = next
        decoders[id] = StaffScreenDecoder { kind, width, height in
            Task { @MainActor in onEvent(StaffScreenEvent(surface: id, kind: kind, width: width, height: height)) }
        }
        return id
    }

    public func picture(_ surface: Int, _ picture: HelpPicture) {
        decoders[surface]?.picture(picture)
    }

    public func close(_ surface: Int) {
        decoders.removeValue(forKey: surface)?.release()
    }

    /// The layer the surface's pictures are shown on, for the app's own view of it.
    public func layer(for surface: Int) -> AVSampleBufferDisplayLayer? {
        decoders[surface]?.layer
    }
}

/// What a VP9 key picture says of itself (its uncompressed header).
struct Vp9Header: Equatable {
    var profile: UInt8
    var bitDepth: UInt8
    var colorSpace: UInt8
    var fullRange: Bool
    var subsamplingX: Bool
    var subsamplingY: Bool
    var width: Int
    var height: Int

    /// The header of a key picture; nil when the bytes are not one.
    static func read(_ data: Data) -> Vp9Header? {
        let b = [UInt8](data.prefix(16))
        var at = 0
        func bits(_ n: Int) -> Int? {
            var v = 0
            for _ in 0..<n {
                guard at / 8 < b.count else { return nil }
                v = v << 1 | Int(b[at / 8] >> (7 - at % 8) & 1)
                at += 1
            }
            return v
        }
        guard bits(2) == 2, let low = bits(1), let high = bits(1) else { return nil }
        let profile = low | high << 1
        if profile == 3 { guard bits(1) == 0 else { return nil } }
        guard bits(1) == 0, bits(1) == 0, bits(1) != nil, bits(1) != nil, bits(24) == 0x498342 else { return nil }
        var depth = 8
        if profile >= 2 {
            guard let twelve = bits(1) else { return nil }
            depth = twelve == 1 ? 12 : 10
        }
        guard let space = bits(3) else { return nil }
        var full = true
        var sx = true
        var sy = true
        if space != 7 {
            guard let range = bits(1) else { return nil }
            full = range == 1
            if profile == 1 || profile == 3 {
                guard let x = bits(1), let y = bits(1), bits(1) != nil else { return nil }
                sx = x == 1
                sy = y == 1
            }
        } else {
            guard profile == 1 || profile == 3, bits(1) != nil else { return nil }
            sx = false
            sy = false
        }
        guard let w = bits(16), let h = bits(16) else { return nil }
        return Vp9Header(profile: UInt8(profile), bitDepth: UInt8(depth), colorSpace: UInt8(space), fullRange: full,
                         subsamplingX: sx, subsamplingY: sy, width: w + 1, height: h + 1)
    }

    /// The VP codec configuration record (`vpcC`) of the pictures.
    var record: Data {
        let chroma: UInt8 = subsamplingX ? (subsamplingY ? 1 : 2) : 3
        let colour: (UInt8, UInt8, UInt8)
        switch colorSpace {
        case 1, 3, 4: colour = (6, 6, 6) // BT.601 / SMPTE 170 / SMPTE 240
        case 5: colour = (9, 14, 9) // BT.2020
        case 7: colour = (1, 13, 0) // sRGB
        default: colour = (1, 1, 1) // BT.709
        }
        let pixels = width * height
        let level: UInt8 = pixels <= 1280 * 720 ? 31 : pixels <= 1920 * 1088 ? 40 : 51
        return Data([1, 0, 0, 0, profile, level, bitDepth << 4 | chroma << 1 | (fullRange ? 1 : 0), colour.0, colour.1, colour.2, 0, 0])
    }

    var format: CMVideoFormatDescription? {
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["vpcC": record] as [String: Any],
        ]
        var made: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_VP9, width: Int32(width),
                                                    height: Int32(height), extensions: extensions as CFDictionary, formatDescriptionOut: &made)
        return status == noErr ? made : nil
    }
}

/// One surface's decoder: H.264 Annex B pictures (parameter sets before every whole picture) or
/// VP9 pictures to a decompression session, each decoded picture shown on the layer at once.
final class StaffScreenDecoder: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    private let events: (String, Int, Int) -> Void
    private let queue = DispatchQueue(label: "sassist-view")
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var codec: UInt8 = 0
    private var sps = Data()
    private var pps = Data()
    private var vp9: Vp9Header?
    private var keyed = false
    private var released = false
    private var shownWidth = 0
    private var shownHeight = 0

    /// - Parameter events: "size" with the picture's size, or "error"; called on the decoder's queue.
    init(events: @escaping (String, Int, Int) -> Void) {
        self.events = events
        layer.videoGravity = .resizeAspect
    }

    /// Whether the system decodes VP9: its decoder is registered where that is asked for
    /// (macOS, and iOS from 26.2), then a session is made to see.
    static let vp9Supported: Bool = {
        if #available(iOS 26.2, macOS 11.0, tvOS 26.2, visionOS 26.2, *) {
            VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        }
        let probe = Vp9Header(profile: 0, bitDepth: 8, colorSpace: 2, fullRange: false, subsamplingX: true, subsamplingY: true, width: 640, height: 480)
        guard let format = probe.format, let session = makeSession(format) else {
            return false
        }
        VTDecompressionSessionInvalidate(session)
        return true
    }()

    /// The newest decoded picture.
    var image: CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    func picture(_ p: HelpPicture) {
        queue.async { self.decode(p) }
    }

    /// Waits until every picture given so far was decoded.
    func drain() {
        queue.sync {}
    }

    func release() {
        queue.async {
            self.released = true
            self.close()
            self.lock.lock()
            self.latest = nil
            self.lock.unlock()
            self.layer.flushAndRemoveImage()
        }
    }

    /// The picture cannot be continued: the visitor's end is asked for a whole one.
    private func lost() {
        keyed = false
        if !released { events("error", 0, 0) }
    }

    private func close() {
        if let s = session { VTDecompressionSessionInvalidate(s) }
        session = nil
        format = nil
        sps = Data()
        pps = Data()
        vp9 = nil
        keyed = false
    }

    /// The NAL units of an Annex B picture (between 00 00 01 start codes).
    static func units(_ data: Data) -> [Data] {
        let b = [UInt8](data)
        let n = b.count
        var out: [Data] = []
        var start = -1
        var i = 0
        while i + 3 <= n {
            if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
                if start >= 0 {
                    var end = i
                    while end > start && b[end - 1] == 0 { end -= 1 } // the zeros before the next start code
                    if end > start { out.append(Data(b[start..<end])) }
                }
                start = i + 3
                i += 3
            } else {
                i += 1
            }
        }
        if start >= 0 && start < n { out.append(Data(b[start..<n])) }
        return out
    }

    private func decode(_ p: HelpPicture) {
        guard !released, !p.data.isEmpty else { return }
        if p.codec != codec {
            close()
            codec = p.codec
        }
        let sample: Data
        switch p.codec {
        case codecH264:
            var newSps: Data?
            var newPps: Data?
            var avcc = Data(capacity: p.data.count + 16)
            for unit in Self.units(p.data) {
                switch unit[unit.startIndex] & 0x1f {
                case 7: newSps = unit
                case 8: newPps = unit
                case 9: continue // access unit delimiter
                default:
                    var length = UInt32(unit.count).bigEndian
                    withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
                    avcc.append(unit)
                }
            }
            if let s = newSps, let q = newPps, session == nil || s != sps || q != pps {
                if !openH264(s, q) {
                    lost()
                    return
                }
            }
            sample = avcc
        case codecVp9:
            if p.key {
                guard let header = Vp9Header.read(p.data) else {
                    lost()
                    return
                }
                if session == nil || header != vp9 {
                    close()
                    guard Self.vp9Supported, let made = header.format, let created = Self.makeSession(made) else {
                        lost()
                        return
                    }
                    session = created
                    format = made
                    vp9 = header
                }
            }
            sample = p.data
        default:
            return
        }
        guard let session, let format, !sample.isEmpty else {
            lost()
            return
        }
        if !keyed {
            if !p.key {
                lost()
                return
            }
            keyed = true
        }
        var block: CMBlockBuffer?
        let size = sample.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: size, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let made = block else {
            lost()
            return
        }
        let copied = sample.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: made, offsetIntoDestination: 0, dataLength: size)
        }
        var buffer: CMSampleBuffer?
        var sizes = [size]
        guard copied == kCMBlockBufferNoErr,
              CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: made, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &sizes, sampleBufferOut: &buffer) == noErr,
              let ready = buffer else {
            lost()
            return
        }
        var failed = false
        var decoded: CVPixelBuffer?
        // Without the asynchronous flag the picture is decoded before this call returns.
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: ready, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr, let image {
                decoded = image
            } else {
                failed = true
            }
        }
        if status != noErr || failed {
            // The session is gone (the app was in the background) or the picture did not decode.
            close()
            lost()
            return
        }
        // A picture that is decoded but not shown (VP9's hidden pictures) gives no image.
        if let decoded { show(decoded) }
    }

    private func show(_ image: CVPixelBuffer) {
        lock.lock()
        latest = image
        lock.unlock()
        let w = CVPixelBufferGetWidth(image)
        let h = CVPixelBufferGetHeight(image)
        if w != shownWidth || h != shownHeight {
            shownWidth = w
            shownHeight = h
            events("size", w, h)
        }
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &description) == noErr,
              let description else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var made: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: description,
                                                       sampleTiming: &timing, sampleBufferOut: &made) == noErr, let made else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(made, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if layer.status == .failed { layer.flush() }
        layer.enqueue(made)
    }

    private static func makeSession(_ description: CMVideoFormatDescription) -> VTDecompressionSession? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]
        var out: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: description, decoderSpecification: nil,
                                           imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
                                           decompressionSessionOut: &out) == noErr, let created = out else { return nil }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        return created
    }

    private func openH264(_ s: Data, _ p: Data) -> Bool {
        close()
        var made: CMVideoFormatDescription?
        let status = s.withUnsafeBytes { (sp: UnsafeRawBufferPointer) -> OSStatus in
            p.withUnsafeBytes { (pp: UnsafeRawBufferPointer) -> OSStatus in
                guard let a = sp.bindMemory(to: UInt8.self).baseAddress, let b = pp.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let pointers = [a, b]
                let sizes = [s.count, p.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                                                                           parameterSetPointers: pointers, parameterSetSizes: sizes,
                                                                           nalUnitHeaderLength: 4, formatDescriptionOut: &made)
            }
        }
        guard status == noErr, let description = made, let created = Self.makeSession(description) else { return false }
        session = created
        format = description
        sps = s
        pps = p
        return true
    }
}
