// One end of a help pair in an app: the visitor's side of the staff page's help channel, over
// the same core (core/src/help.rs) and the same frames as the browser and the Flutter package.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

import Foundation

/// Why a channel closed, as the browser's HELP_CLOSE_REASONS.
public let helpCloseReasons: Set<String> = [
    "closed", "bye", "peer_left", "no_peer", "unreachable", "relay_failed", "auth_failed", "tampered", "protocol", "invalid",
]

/// Reasons after which the same pair is opened again (sWidget HELP_REOPEN_REASONS).
public let helpReopenReasons: Set<String> = ["no_peer", "peer_left", "unreachable"]

let helpHeartbeat: TimeInterval = 10
let helpWait: TimeInterval = 35
public let mediaVideo: UInt8 = 1
public let mediaVoice: UInt8 = 2
public let videoHead = 20
public let voiceHead = 10
public let helpFrameMax = 64 * 1024
public let videoPieceMax = helpFrameMax - videoHead
public let videoPiecesMax = 256

/// The screen's codec ids in a video frame: 1 VP9, 3 VP8 (browsers), 4 H.264 (phones).
public let codecH264: UInt8 = 4
public let codecVp9: UInt8 = 1
public let codecVp8: UInt8 = 3

private let ownKinds: Set<String> = ["caps", "key-request"]
private let inputKinds: Set<String> = [
    "input", "mouse", "key", "keydown", "keyup", "click", "wheel", "scroll", "touch", "pointer-event",
]
private let markKinds: Set<String> = ["circle", "arrow"]

func unit(_ v: Any?) -> Double? {
    guard let d = Values.number(v) else { return nil }
    return (min(max(d, 0), 1) * 10000).rounded() / 10000
}

private func cut(_ s: String, _ n: Int) -> String {
    s.count > n ? String(s.prefix(n)) : s
}

/// A pair the provider gave this end: `{uuid, secret, relay, serverKey, serverPqPin, staff}`.
public struct HelpPair: Equatable {
    public var uuid: String
    public var secret: String
    public var relay: String
    public var serverKey: String
    public var serverPqPin: String?
    public var staff: String

    public init(uuid: String, secret: String, relay: String, serverKey: String = "", serverPqPin: String? = nil, staff: String = "") {
        self.uuid = uuid
        self.secret = secret
        self.relay = relay
        self.serverKey = serverKey
        self.serverPqPin = serverPqPin
        self.staff = staff
    }

    public static func from(_ json: Any?) -> HelpPair? {
        guard let m = json as? HelpJSON, let uuid = m["uuid"] as? String, !uuid.isEmpty,
              let secret = m["secret"] as? String, let relay = m["relay"] as? String else { return nil }
        let pin = m["serverPqPin"] as? String
        return HelpPair(
            uuid: uuid,
            secret: secret,
            relay: relay,
            serverKey: m["serverKey"] as? String ?? "",
            serverPqPin: pin?.isEmpty == false ? pin : nil,
            staff: m["staff"] as? String ?? ""
        )
    }
}

/// The relay's socket. The app's is a WebSocket (`URLSessionHelpSocket`); tests give their own.
/// Handlers are called on the main actor.
@MainActor
public protocol HelpSocket: AnyObject {
    /// Starts reading: each binary frame to `onData` (text frames are dropped), then `onDone` once
    /// when the socket closed or failed.
    func listen(onData: @escaping @MainActor (Data) -> Void, onDone: @escaping @MainActor () -> Void)

    func send(_ data: Data)

    func close()
}

/// Opens the relay's socket at a URL; throws when it cannot be reached.
public typealias HelpSocketFactory = @MainActor (String) async throws -> HelpSocket

/// The staff in one visitor's conversation: one of them points at a time.
@MainActor
public final class HelpPointerGroup {
    var members: [ObjectIdentifier: HelpChannel] = [:]
    public private(set) weak var holder: HelpChannel?
    public private(set) var holderName: String?

    nonisolated public init() {}

    func add(_ member: HelpChannel) {
        members[ObjectIdentifier(member)] = member
    }

    func take(_ member: HelpChannel, _ by: Any?) {
        holder = member
        if let by, !(by is NSNull) {
            holderName = cut(Values.text(by), 120)
        } else {
            holderName = nil
        }
        for other in members.values where other !== member {
            other.sendMessage(["t": "control", "by": Values.orNull(holderName)])
        }
    }

    func leave(_ member: HelpChannel) {
        members[ObjectIdentifier(member)] = nil
        if holder === member {
            holder = nil
            holderName = nil
            for other in members.values {
                other.sendMessage(["t": "control", "by": NSNull()])
            }
        }
    }
}

/// What this end can do, told to the other end once secure.
public struct HelpCaps: Equatable {
    public var screen: Bool
    public var voice: Bool

    public init(screen: Bool = false, voice: Bool = false) {
        self.screen = screen
        self.voice = voice
    }
}

/// One encoded picture of the shared screen.
public struct HelpPicture {
    public var data: Data
    public var key: Bool
    public var width: Int
    public var height: Int
    public var timeMs: Int
    public var codec: UInt8

    public init(data: Data, key: Bool, width: Int, height: Int, timeMs: Int, codec: UInt8 = codecH264) {
        self.data = data
        self.key = key
        self.width = width
        self.height = height
        self.timeMs = timeMs
        self.codec = codec
    }
}

/// What a relay leg needs of the channel it belongs to (the visitor's `HelpChannel`, the staff
/// member's `StaffChannel`).
@MainActor
protocol HelpLegOwner: AnyObject {
    var pair: HelpPair { get }

    func legCore(_ pair: HelpPair) throws -> HelpCore

    func legSocket(_ url: String) async throws -> HelpSocket

    func legState(_ state: String)

    /// Both ends proved the pair's keys.
    func legSecure()

    func legClosed(_ leg: HelpLeg, _ why: String)

    /// A media frame of the other end; false when it is not one.
    func legMedia(_ bytes: Data) -> Bool

    /// A message of the other end: what the owner's listener is given, or nil.
    func legIncoming(_ message: HelpJSON) -> HelpJSON?

    func legMessage(_ passed: HelpJSON)
}

/// One end (the visitor's) of a help pair, opened again after a dropped leg with `reopen`.
@MainActor
public final class HelpChannel: HelpLegOwner {
    public private(set) var pair: HelpPair
    public let group: HelpPointerGroup
    public let caps: HelpCaps
    public let name: String?
    let makeCore: HelpCoreFactory
    let makeSocket: HelpSocketFactory

    /// A message of the other end, as the browser's onMessage (`["t": "chat", …]` …).
    public var onMessage: ((HelpJSON) -> Void)?

    /// "connecting" → "secure" → "closed" (`["reason": …]`); and "voice-on" / "voice-off".
    public var onState: ((String, HelpJSON) -> Void)?

    /// One Opus packet of the other end's voice.
    public var onVoice: ((Data) -> Void)?

    /// The other end lost the picture: the next one must be whole.
    public var onKeyRequest: (() -> Void)?

    private var leg: HelpLeg?
    public private(set) var state = "connecting"
    public private(set) var reason: String?

    /// What the other end said it can do once secure: `media`, `screen`, `voice`, `name`.
    public private(set) var peer: HelpJSON?

    /// "off", "asking", "asked", "accepted" or "on" (as the browser's handle.voice).
    public private(set) var voice = "off"
    public private(set) var screenOn = false
    public private(set) var muted = false
    private var picture: UInt32 = 0
    private var packet: UInt32 = 0
    private let started = Date()

    public init(
        pair: HelpPair,
        group: HelpPointerGroup,
        caps: HelpCaps = HelpCaps(),
        name: String? = nil,
        core: HelpCoreFactory? = nil,
        socket: HelpSocketFactory? = nil,
        onMessage: ((HelpJSON) -> Void)? = nil,
        onState: ((String, HelpJSON) -> Void)? = nil,
        onVoice: ((Data) -> Void)? = nil,
        onKeyRequest: (() -> Void)? = nil
    ) {
        self.pair = pair
        self.group = group
        self.caps = caps
        self.name = name
        makeCore = core ?? { try NativeHelpCore.create(serverKey: $0, uuid: $1, secret: $2, serverPqPin: $3) }
        makeSocket = socket ?? { try await URLSessionHelpSocket.connect($0) }
        self.onMessage = onMessage
        self.onState = onState
        self.onVoice = onVoice
        self.onKeyRequest = onKeyRequest
    }

    public var staff: String { pair.staff }

    public var secure: Bool { leg?.secure == true }

    private var mediaReady: Bool { secure && Values.isTrue(peer?["media"]) }

    /// Opens the pair's leg.
    @discardableResult
    public func open() -> HelpChannel {
        group.add(self)
        let l = HelpLeg(self)
        leg = l
        l.start()
        return self
    }

    /// The same pair again, or the provider's new one, after the leg was dropped.
    public func reopen(_ pair: HelpPair? = nil) {
        if let pair { self.pair = pair }
        let old = leg
        leg = nil
        old?.close("closed")
        mediaDown("closed")
        group.add(self)
        reason = nil
        state = "connecting"
        let l = HelpLeg(self)
        leg = l
        l.start()
    }

    public func close() {
        leg?.close("closed")
    }

    func legCore(_ pair: HelpPair) throws -> HelpCore {
        try makeCore(pair.serverKey, pair.uuid, pair.secret, pair.serverPqPin)
    }

    func legSocket(_ url: String) async throws -> HelpSocket {
        try await makeSocket(url)
    }

    func legState(_ state: String) {
        setState(state)
    }

    func legSecure() {
        becameSecure()
    }

    func legClosed(_ leg: HelpLeg, _ why: String) {
        closed(leg, why)
    }

    func legMedia(_ bytes: Data) -> Bool {
        media(bytes)
    }

    func legIncoming(_ message: HelpJSON) -> HelpJSON? {
        incoming(message)
    }

    func legMessage(_ passed: HelpJSON) {
        onMessage?(passed)
    }

    func setState(_ next: String, _ detail: HelpJSON = [:]) {
        if state == next && next != "closed" { return }
        state = next
        onState?(next, detail)
    }

    func closed(_ from: HelpLeg, _ why: String) {
        if from !== leg { return }
        reason = why
        mediaDown("closed")
        setState("closed", ["reason": why])
    }

    func becameSecure() {
        peer = nil
        sendMessage(["t": "caps", "v": 1, "media": 1, "screen": caps.screen, "voice": caps.voice, "name": Values.orNull(name)])
        if let holder = group.holder, holder !== self {
            sendMessage(["t": "control", "by": Values.orNull(group.holderName)])
        }
    }

    /// Seals and sends one message once secure; answers whether it went.
    @discardableResult
    public func sendMessage(_ message: HelpJSON) -> Bool {
        leg?.send(message) ?? false
    }

    private func mediaDown(_ why: String) {
        group.leave(self)
        voiceOff(why)
        screenOn = false
    }

    /// A message of the other end: what the conversation is given, or nil.
    func incoming(_ msg: HelpJSON) -> HelpJSON? {
        let t = msg["t"] as? String ?? ""
        switch t {
        case "caps":
            let media = msg["media"]
            peer = [
                "media": Values.isTrue(media) || Values.number(media) == 1,
                "screen": Values.isTrue(msg["screen"]),
                "voice": Values.isTrue(msg["voice"]),
                "name": Values.orNull(msg["name"] as? String),
            ]
            return nil
        case "key-request":
            if screenOn { onKeyRequest?() }
            return nil
        case "screen-request":
            return ["t": "screen-request"]
        case "screen-off", "screen-declined":
            return nil
        case "point", "mark":
            return pointIn(msg)
        case "control":
            let by: Any? = msg.keys.contains("by") ? msg["by"] : peer?["name"]
            group.take(self, by)
            return ["t": "control", "by": Values.orNull(group.holderName)]
        case "voice-request":
            if voice == "off" {
                voice = "asked"
                return ["t": "voice-request"]
            }
            if voice == "asking" {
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
            if ownKinds.contains(t) || inputKinds.contains(t) { return nil }
            return msg
        }
    }

    private func pointIn(_ msg: HelpJSON) -> HelpJSON? {
        if let holder = group.holder, holder !== self { return nil }
        guard let x = unit(msg["x"]), let y = unit(msg["y"]) else { return nil }
        var out: HelpJSON
        if msg["t"] as? String == "point" {
            out = ["t": "point", "x": x, "y": y]
        } else {
            guard let kind = msg["kind"] as? String, markKinds.contains(kind) else { return nil }
            let ttl = Values.number(msg["ttl_ms"]).map { Int(min(max($0, 500), 10000).rounded()) } ?? 3000
            out = ["t": "mark", "id": Values.orNull(msg["id"]), "kind": kind, "x": x, "y": y, "ttl_ms": ttl]
        }
        if group.holder == nil { group.take(self, peer?["name"]) }
        out["by"] = Values.orNull(group.holderName)
        return out
    }

    /// A media frame of the other end; false when it is not one.
    func media(_ bytes: Data) -> Bool {
        switch bytes[bytes.startIndex] {
        case mediaVideo:
            return true // only the visitor shares a screen
        case mediaVoice:
            if bytes.count > voiceHead && (voice == "on" || voice == "accepted") {
                onVoice?(Data(bytes.dropFirst(voiceHead)))
            }
            return true
        default:
            return false
        }
    }

    // MARK: Screen

    /// This end shares its screen: pictures go out with `sendPicture`.
    @discardableResult
    public func startScreen() -> Bool {
        if !secure { return false }
        screenOn = true
        onKeyRequest?()
        return true
    }

    /// This end stops sharing: `screen-off` there.
    @discardableResult
    public func stopScreen() -> Bool {
        if !screenOn { return false }
        screenOn = false
        sendMessage(["t": "screen-off"])
        return true
    }

    /// One encoded picture, cut into frames of the channel.
    @discardableResult
    public func sendPicture(_ p: HelpPicture) -> Bool {
        guard screenOn, let leg, mediaReady else { return false }
        let data = [UInt8](p.data)
        let pieces = data.isEmpty ? 1 : (data.count + videoPieceMax - 1) / videoPieceMax
        if pieces > videoPiecesMax { return false }
        picture = picture &+ 1
        for i in 0..<pieces {
            let from = i * videoPieceMax
            let to = min(from + videoPieceMax, data.count)
            var frame = [UInt8](repeating: 0, count: videoHead)
            frame[0] = mediaVideo
            frame[1] = p.key ? 1 : 0
            frame[2] = p.codec
            put32(&frame, 4, picture)
            put16(&frame, 8, UInt16(i))
            put16(&frame, 10, UInt16(pieces))
            put32(&frame, 12, UInt32(truncatingIfNeeded: p.timeMs))
            put16(&frame, 16, UInt16(min(max(p.width, 0), 65535)))
            put16(&frame, 18, UInt16(min(max(p.height, 0), 65535)))
            frame.append(contentsOf: data[from..<to])
            if !leg.sendBytes(Data(frame)) { return false }
        }
        return true
    }

    // MARK: Voice

    /// Asks the other end for voice.
    @discardableResult
    public func requestVoice() -> Bool {
        if !secure || voice != "off" { return false }
        voice = "asking"
        sendMessage(["t": "voice-request"])
        return true
    }

    /// Accepts the other end's request; this end's microphone is already running.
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
        onState?("voice-on", ["muted": muted])
    }

    private func voiceOff(_ why: String) {
        let was = voice
        voice = "off"
        if was != "off" { onState?("voice-off", ["reason": why]) }
    }
}

func put32(_ b: inout [UInt8], _ at: Int, _ v: UInt32) {
    b[at] = UInt8(v >> 24 & 0xff)
    b[at + 1] = UInt8(v >> 16 & 0xff)
    b[at + 2] = UInt8(v >> 8 & 0xff)
    b[at + 3] = UInt8(v & 0xff)
}

func put16(_ b: inout [UInt8], _ at: Int, _ v: UInt16) {
    b[at] = UInt8(v >> 8)
    b[at + 1] = UInt8(v & 0xff)
}

/// One attempt of a channel: one relay leg.
@MainActor
final class HelpLeg {
    private weak var handle: HelpLegOwner?
    private var core: HelpCore?
    private var ws: HelpSocket?
    private var wait: Task<Void, Never>?
    private var beat: Task<Void, Never>?
    private(set) var over = false
    private var asked = false
    private var heard = false
    private(set) var secure = false

    init(_ handle: HelpLegOwner) {
        self.handle = handle
    }

    func start() {
        guard let handle else { return }
        handle.legState("connecting")
        let pair = handle.pair
        do {
            core = try handle.legCore(pair)
        } catch {
            end("invalid")
            return
        }
        wait = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(helpWait * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.secure else { return }
            self.end(self.heard ? "peer_left" : "no_peer")
        }
        Task { [weak self, weak handle] in
            let socket: HelpSocket
            do {
                guard let handle else { return }
                socket = try await handle.legSocket(pair.relay)
            } catch {
                self?.end("unreachable")
                return
            }
            guard let self, !self.over else {
                socket.close()
                return
            }
            self.ws = socket
            socket.listen(onData: { [weak self] data in
                guard let self, !self.over else { return }
                if self.asked && !data.isEmpty { self.heard = true }
                guard let core = self.core else { return }
                self.run(core.relayIn(data))
            }, onDone: { [weak self] in
                guard let self, !self.over else { return }
                if self.secure {
                    self.end("peer_left")
                } else if !self.asked {
                    self.end("unreachable")
                } else {
                    self.end(self.heard ? "peer_left" : "no_peer")
                }
            })
        }
    }

    private func run(_ packed: Data) {
        for a in HelpAction.unpack(packed) {
            if over { return }
            switch a.kind {
            case HelpAction.send:
                ws?.send(a.payload)
                if !asked {
                    asked = true
                    beat = Task { [weak self] in
                        while !Task.isCancelled {
                            try? await Task.sleep(nanoseconds: UInt64(helpHeartbeat * 1_000_000_000))
                            guard let self, !Task.isCancelled, !self.over else { return }
                            self.ws?.send(Data())
                        }
                    }
                }
            case HelpAction.secure:
                secure = true
                wait?.cancel()
                handle?.legState("secure")
                handle?.legSecure()
            case HelpAction.message:
                let p = a.payload
                if let first = p.first, first != 0x7b {
                    if handle?.legMedia(p) != true {
                        end("protocol")
                        return
                    }
                    continue
                }
                guard let message = Values.decode(p), message["t"] is String else {
                    end("protocol")
                    return
                }
                if let handle, let passed = handle.legIncoming(message) {
                    handle.legMessage(passed)
                }
                if message["t"] as? String == "bye" { end("bye") }
            case HelpAction.closed:
                end(String(decoding: a.payload, as: UTF8.self))
            default:
                break
            }
        }
    }

    func send(_ message: HelpJSON) -> Bool {
        if over || !secure { return false }
        guard let data = Values.encode(message) else { return false }
        return sendBytes(data)
    }

    func sendBytes(_ bytes: Data) -> Bool {
        if over || !secure { return false }
        guard let frame = core?.send(bytes) else { return false }
        ws?.send(frame)
        return true
    }

    func close(_ why: String) {
        if over { return }
        if secure && why == "closed" { _ = send(["t": "bye"]) }
        end(why)
    }

    private func end(_ why: String) {
        if over { return }
        over = true
        wait?.cancel()
        beat?.cancel()
        core?.end()
        core?.dispose()
        core = nil
        ws?.close()
        handle?.legClosed(self, helpCloseReasons.contains(why) ? why : "protocol")
    }
}

/// The relay's WebSocket through URLSession.
@MainActor
public final class URLSessionHelpSocket: NSObject, HelpSocket {
    private let task: URLSessionWebSocketTask
    private let session: URLSession
    private var onData: (@MainActor (Data) -> Void)?
    private var onDone: (@MainActor () -> Void)?
    private var done = false

    private init(task: URLSessionWebSocketTask, session: URLSession) {
        self.task = task
        self.session = session
    }

    /// Opens the socket and waits for the server's handshake.
    public static func connect(_ url: String) async throws -> HelpSocket {
        guard let u = URL(string: url), ["ws", "wss"].contains(u.scheme?.lowercased() ?? "") else {
            throw URLError(.badURL)
        }
        let opener = SocketOpener()
        let session = URLSession(configuration: .default, delegate: opener, delegateQueue: nil)
        let task = session.webSocketTask(with: u)
        task.maximumMessageSize = 4 * 1024 * 1024
        try await opener.open(task)
        return URLSessionHelpSocket(task: task, session: session)
    }

    public func listen(onData: @escaping @MainActor (Data) -> Void, onDone: @escaping @MainActor () -> Void) {
        self.onData = onData
        self.onDone = onDone
        receive()
    }

    private func receive() {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, !self.done else { return }
                switch result {
                case .success(.data(let data)):
                    self.onData?(data)
                    self.receive()
                case .success:
                    self.receive()
                case .failure:
                    self.finish()
                }
            }
        }
    }

    private func finish() {
        if done { return }
        done = true
        let d = onDone
        onDone = nil
        onData = nil
        session.invalidateAndCancel()
        d?()
    }

    public func send(_ data: Data) {
        if done { return }
        task.send(.data(data)) { _ in }
    }

    public func close() {
        if done { return }
        done = true
        onDone = nil
        onData = nil
        task.cancel(with: .normalClosure, reason: nil)
        session.finishTasksAndInvalidate()
    }
}

/// Waits for a WebSocket task's handshake.
private final class SocketOpener: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    func open(_ task: URLSessionWebSocketTask) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            lock.lock()
            if let result {
                lock.unlock()
                c.resume(with: result)
                return
            }
            waiting = c
            lock.unlock()
            task.resume()
        }
    }

    private func settle(_ r: Result<Void, Error>) {
        lock.lock()
        if result != nil {
            lock.unlock()
            return
        }
        result = r
        let c = waiting
        waiting = nil
        lock.unlock()
        c?.resume(with: r)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        settle(.success(()))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        settle(.failure(error ?? URLError(.networkConnectionLost)))
    }
}
