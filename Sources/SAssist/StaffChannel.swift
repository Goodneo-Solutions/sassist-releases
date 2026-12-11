// The staff member's end of a help pair in an app: it starts the exchange (core/src/help.rs,
// Role::Staff), takes the visitor's shared screen as encoded pictures and voice, and points and
// marks on the picture. The same frames as the staff page in a browser.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

import Foundation

private let knownCodecs: Set<UInt8> = [codecVp9, codecVp8, codecH264]
private let pointGap: TimeInterval = 0.034 // at most 30 points a second
private let keyAskGap: TimeInterval = 1
private let staffMarkKinds: Set<String> = ["circle", "arrow"]

/// Puts the pieces of the visitor's video frames together into whole pictures.
public struct HelpPictureAssembler {
    private var number: UInt32?
    private var pieces = 0
    private var key = false
    private var codec: UInt8 = 0
    private var width = 0
    private var height = 0
    private var timeMs = 0
    private var parts: [Data] = []

    public init() {}

    public mutating func reset() {
        number = nil
        parts.removeAll()
    }

    /// One video frame of the channel (20 bytes of head, then a piece). Answers the whole picture
    /// once its last piece came, and whether a picture was lost (a piece out of its picture),
    /// after which a whole picture is asked for.
    public mutating func add(_ frame: Data) -> (picture: HelpPicture?, lost: Bool) {
        if frame.count <= videoHead { return (nil, false) }
        let b = [UInt8](frame.prefix(videoHead))
        let codec = b[2]
        let number = UInt32(b[4]) << 24 | UInt32(b[5]) << 16 | UInt32(b[6]) << 8 | UInt32(b[7])
        let piece = Int(b[8]) << 8 | Int(b[9])
        let pieces = Int(b[10]) << 8 | Int(b[11])
        if !knownCodecs.contains(codec) || pieces < 1 || pieces > videoPiecesMax || piece >= pieces {
            reset()
            return (nil, false)
        }
        let part = Data(frame.dropFirst(videoHead))
        if piece == 0 {
            parts = [part]
            self.number = number
            self.pieces = pieces
            key = b[1] & 1 == 1
            self.codec = codec
            timeMs = Int(UInt32(b[12]) << 24 | UInt32(b[13]) << 16 | UInt32(b[14]) << 8 | UInt32(b[15]))
            width = Int(b[16]) << 8 | Int(b[17])
            height = Int(b[18]) << 8 | Int(b[19])
        } else {
            if self.number != number || parts.count != piece || self.pieces != pieces {
                reset()
                return (nil, true)
            }
            parts.append(part)
        }
        if parts.count < self.pieces { return (nil, false) }
        var data = Data(capacity: parts.reduce(0) { $0 + $1.count })
        for p in parts { data.append(p) }
        reset()
        return (HelpPicture(data: data, key: key, width: width, height: height, timeMs: timeMs, codec: self.codec), false)
    }
}

/// The staff member's end of one help pair, opened again after a dropped leg with `reopen`.
@MainActor
public final class StaffChannel: HelpLegOwner {
    public private(set) var pair: HelpPair

    /// This staff member's name, told to the visitor (it names who points).
    public let name: String?

    /// Whether this device shows a shared screen and sends voice, told to the visitor once secure.
    public let canView: Bool
    public let canVoice: Bool

    /// The screen codecs this device decodes, told to the visitor once secure.
    public let codecs: [UInt8]
    private let makeCore: HelpCoreFactory
    private let makeSocket: HelpSocketFactory

    /// A message of the visitor: `{t: "chat", id, text, at}`, `{t: "typing"}`, `{t: "file", id, name,
    /// size}`, `{t: "bye"}`, `{t: "screen-off"}`, `{t: "screen-declined"}`, the voice messages and
    /// `{t: "control", by}` (who points now).
    public var onMessage: ((HelpJSON) -> Void)?

    /// "connecting" → "secure" → "closed" (`{reason}`); and of media, without changing `state`:
    /// "screen-on" (`{width, height}`), "screen-off" (`{reason}`), "voice-on", "voice-off" (`{reason}`).
    public var onState: ((String, HelpJSON) -> Void)?

    /// One whole encoded picture of the visitor's shared screen.
    public var onPicture: ((HelpPicture) -> Void)?

    /// One Opus packet of the visitor's voice.
    public var onVoice: ((Data) -> Void)?

    private var leg: HelpLeg?
    public private(set) var state = "connecting"
    public private(set) var reason: String?

    /// What the visitor said it can do once secure: `media`, `screen`, `voice`, `name`.
    public private(set) var peer: HelpJSON?

    /// "on" while the visitor's pictures come, otherwise "off".
    public private(set) var screen = "off"

    /// "off", "asking", "asked", "accepted" or "on".
    public private(set) var voice = "off"
    public private(set) var muted = false

    /// Another staff member who has the pointer of this request, or nil.
    public private(set) var pointerHeldBy: String?

    private var assembler = HelpPictureAssembler()
    private var keyed = false
    private var keyAsked = Date.distantPast
    private var pendingPoint: (x: Double, y: Double)?
    private var pointTimer: Task<Void, Never>?
    private var lastPoint = Date.distantPast
    private var marks = 0
    private var packet: UInt32 = 0
    private let started = Date()

    public init(
        pair: HelpPair,
        name: String? = nil,
        canView: Bool = true,
        canVoice: Bool = true,
        codecs: [UInt8] = [codecH264],
        core: HelpCoreFactory? = nil,
        socket: HelpSocketFactory? = nil,
        onMessage: ((HelpJSON) -> Void)? = nil,
        onState: ((String, HelpJSON) -> Void)? = nil,
        onPicture: ((HelpPicture) -> Void)? = nil,
        onVoice: ((Data) -> Void)? = nil
    ) {
        self.pair = pair
        self.name = name
        self.canView = canView
        self.canVoice = canVoice
        self.codecs = codecs
        makeCore = core ?? { try NativeHelpCore.createStaff(serverKey: $0, uuid: $1, secret: $2, serverPqPin: $3) }
        makeSocket = socket ?? { try await URLSessionHelpSocket.connect($0) }
        self.onMessage = onMessage
        self.onState = onState
        self.onPicture = onPicture
        self.onVoice = onVoice
    }

    public var secure: Bool { leg?.secure == true }

    private var mediaReady: Bool { secure && Values.isTrue(peer?["media"]) }

    @discardableResult
    public func open() -> StaffChannel {
        let l = HelpLeg(self)
        leg = l
        l.start()
        return self
    }

    /// The same pair again after "no_peer" (the relay dropped a waiting leg), or a new one.
    public func reopen(_ pair: HelpPair? = nil) {
        if let pair { self.pair = pair }
        let old = leg
        leg = nil
        old?.close("closed")
        mediaDown("closed")
        reason = nil
        state = "connecting"
        let l = HelpLeg(self)
        leg = l
        l.start()
    }

    /// Says goodbye and closes.
    public func close() {
        leg?.close("closed")
    }

    /// Seals and sends one message once secure; answers whether it went.
    @discardableResult
    public func sendMessage(_ message: HelpJSON) -> Bool {
        leg?.send(message) ?? false
    }

    private func event(_ name: String, _ detail: HelpJSON = [:]) {
        onState?(name, detail)
    }

    // MARK: The leg

    func legCore(_ pair: HelpPair) throws -> HelpCore {
        try makeCore(pair.serverKey, pair.uuid, pair.secret, pair.serverPqPin)
    }

    func legSocket(_ url: String) async throws -> HelpSocket {
        try await makeSocket(url)
    }

    func legState(_ next: String) {
        if state == next && next == "secure" { return }
        state = next
        event(next)
    }

    func legSecure() {
        peer = nil
        sendMessage([
            "t": "caps", "v": 1, "media": 1, "screen": canView, "voice": canVoice, "name": Values.orNull(name),
            "codecs": codecs.map { Int($0) },
        ])
    }

    func legClosed(_ from: HelpLeg, _ why: String) {
        if from !== leg { return }
        reason = why
        mediaDown("closed")
        state = "closed"
        event("closed", ["reason": why])
    }

    func legMessage(_ passed: HelpJSON) {
        onMessage?(passed)
    }

    func legIncoming(_ msg: HelpJSON) -> HelpJSON? {
        switch msg["t"] as? String ?? "" {
        case "caps":
            let media = msg["media"]
            peer = [
                "media": Values.isTrue(media) || Values.number(media) == 1,
                "screen": Values.isTrue(msg["screen"]),
                "voice": Values.isTrue(msg["voice"]),
                "name": Values.orNull(msg["name"] as? String),
            ]
            return nil
        case "key-request", "screen-request", "point", "mark":
            return nil // the visitor's side only
        case "screen-off":
            screenOff("stopped")
            return ["t": "screen-off"]
        case "screen-declined":
            return ["t": "screen-declined"]
        case "control":
            let by = msg["by"]
            pointerHeldBy = by == nil || by is NSNull ? nil : Values.text(by)
            return ["t": "control", "by": Values.orNull(pointerHeldBy)]
        case "voice-request":
            if voice == "off" {
                voice = "asked"
                return ["t": "voice-request"]
            }
            if voice == "asking" {
                // Both asked at once: each has said yes by asking.
                voice = "accepted"
                return ["t": "voice-accepted"]
            }
            return nil
        case "voice-accepted":
            if voice != "asking" { return nil }
            voice = "accepted"
            return ["t": "voice-accepted"]
        case "voice-declined":
            if voice != "asking" { return nil }
            voiceOff("declined")
            return ["t": "voice-declined"]
        case "voice-end":
            if voice == "off" { return nil }
            voiceOff("peer_ended")
            return ["t": "voice-end"]
        case "voice-mute":
            return voice == "on" || voice == "accepted" ? ["t": "voice-mute", "on": Values.isTrue(msg["on"])] : nil
        default:
            return msg
        }
    }

    func legMedia(_ bytes: Data) -> Bool {
        switch bytes[bytes.startIndex] {
        case mediaVideo:
            video(bytes)
            return true
        case mediaVoice:
            if bytes.count > voiceHead && (voice == "on" || voice == "accepted") {
                onVoice?(Data(bytes.dropFirst(voiceHead)))
            }
            return true
        default:
            return false
        }
    }

    private func mediaDown(_ why: String) {
        pointTimer?.cancel()
        pointTimer = nil
        pendingPoint = nil
        pointerHeldBy = nil
        voiceOff(why)
        screenOff(why)
    }

    // MARK: Screen

    /// Asks the visitor to share a screen: `{t: "screen-request"}` there.
    @discardableResult
    public func requestScreen() -> Bool {
        sendMessage(["t": "screen-request"])
    }

    /// Asks the visitor's end for a whole picture, at most once a second (at once with `now`).
    public func askKey(now: Bool = false) {
        let t = Date()
        if !now && t.timeIntervalSince(keyAsked) < keyAskGap { return }
        keyAsked = t
        sendMessage(["t": "key-request"])
    }

    /// The decoder lost the picture: nothing is shown until the next whole one, which is asked for.
    public func pictureLost() {
        keyed = false
        askKey()
    }

    private func video(_ bytes: Data) {
        let (picture, lost) = assembler.add(bytes)
        if lost {
            pictureLost()
            return
        }
        guard let picture else { return }
        if screen != "on" {
            screen = "on"
            event("screen-on", ["width": picture.width, "height": picture.height])
        }
        if !keyed {
            if !picture.key {
                askKey()
                return
            }
            keyed = true
        }
        onPicture?(picture)
    }

    private func screenOff(_ why: String) {
        assembler.reset()
        keyed = false
        if screen == "off" { return }
        screen = "off"
        event("screen-off", ["reason": why])
    }

    // MARK: Pointing

    /// The staff member's pointer on the shared picture: x and y from 0 to 1, at most 30 a second
    /// (the last one is always sent). False while another staff member has the pointer.
    @discardableResult
    public func point(_ x: Double, _ y: Double) -> Bool {
        if !secure || pointerHeldBy != nil { return false }
        guard let px = unit(x), let py = unit(y) else { return false }
        pendingPoint = (px, py)
        if pointTimer != nil { return true }
        let wait = pointGap - Date().timeIntervalSince(lastPoint)
        if wait <= 0 {
            flushPoint()
        } else {
            pointTimer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.pointTimer = nil
                self.flushPoint()
            }
        }
        return true
    }

    private func flushPoint() {
        let p = pendingPoint
        pendingPoint = nil
        guard let p, pointerHeldBy == nil else { return }
        lastPoint = Date()
        sendMessage(["t": "point", "x": p.x, "y": p.y])
    }

    /// A short mark on the shared picture: `kind` "circle" or "arrow", shown for `ttlMs`.
    @discardableResult
    public func mark(_ kind: String, _ x: Double, _ y: Double, ttlMs: Int = 3000) -> Bool {
        if !secure || pointerHeldBy != nil || !staffMarkKinds.contains(kind) { return false }
        guard let px = unit(x), let py = unit(y) else { return false }
        marks += 1
        return sendMessage(["t": "mark", "id": marks, "kind": kind, "x": px, "y": py, "ttl_ms": min(max(ttlMs, 500), 10000)])
    }

    /// Takes the pointer from another staff member in the same request.
    @discardableResult
    public func takePointer() -> Bool {
        if !secure { return false }
        pointerHeldBy = nil
        return sendMessage(["t": "control", "by": Values.orNull(name)])
    }

    // MARK: Voice

    /// Asks the visitor for voice.
    @discardableResult
    public func requestVoice() -> Bool {
        if !secure || voice != "off" { return false }
        voice = "asking"
        sendMessage(["t": "voice-request"])
        return true
    }

    /// Accepts the visitor's request; this end's microphone is already running.
    @discardableResult
    public func acceptVoice() -> Bool {
        if voice != "asked" { return false }
        voiceOn()
        sendMessage(["t": "voice-accepted"])
        return true
    }

    @discardableResult
    public func declineVoice() -> Bool {
        if voice != "asked" { return false }
        voice = "off"
        sendMessage(["t": "voice-declined"])
        return true
    }

    /// After `voice-accepted`: this end's microphone goes out.
    @discardableResult
    public func startVoice() -> Bool {
        if voice != "accepted" { return false }
        voiceOn()
        return true
    }

    @discardableResult
    public func mute(_ on: Bool) -> Bool {
        muted = on
        if voice == "on" { sendMessage(["t": "voice-mute", "on": on]) }
        return voice != "off"
    }

    /// Ends voice, or withdraws this end's request.
    @discardableResult
    public func endVoice() -> Bool {
        if voice == "off" { return false }
        sendMessage(["t": "voice-end"])
        voiceOff("ended")
        return true
    }

    /// One Opus packet of this end's microphone (48 kHz, mono).
    @discardableResult
    public func sendVoice(_ packet: Data) -> Bool {
        guard voice == "on", !muted, let leg, mediaReady else { return false }
        self.packet = self.packet &+ 1
        var frame = [UInt8](repeating: 0, count: voiceHead)
        frame[0] = mediaVoice
        put32(&frame, 2, self.packet)
        put32(&frame, 6, UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince(started) * 1000)))
        frame.append(contentsOf: packet)
        return leg.sendBytes(Data(frame))
    }

    private func voiceOn() {
        voice = "on"
        event("voice-on", ["muted": muted])
    }

    private func voiceOff(_ why: String) {
        let was = voice
        voice = "off"
        if was != "off" { event("voice-off", ["reason": why]) }
    }
}
