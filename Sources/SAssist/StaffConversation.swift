// One help request at the staff member's device: the same conversation as the staff page in a
// browser — this person's own pair with the visitor, the request polled every 4 s, every message
// copied to the ticket — with the visitor's shared screen, pointing, marks and voice.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

import Combine
import Foundation

public let staffPollInterval: TimeInterval = 4
public let staffTypingShown: TimeInterval = 3
public let staffTypingSendEvery: TimeInterval = 2
public let staffMarkShown: TimeInterval = 4
private let openStatuses: Set<String> = ["waiting", "active"]
private let fatalReasons: Set<String> = ["auth_failed", "tampered", "protocol", "invalid"]
private let reopenTriesMax = 20

/// One staff member in the conversation.
public struct StaffPerson: Equatable {
    public var name: String

    /// Connected to the conversation now.
    public var online: Bool
    public var me: Bool

    public init(name: String, online: Bool = false, me: Bool = false) {
        self.name = name
        self.online = online
        self.me = me
    }
}

/// The shared picture's size in pixels.
public struct StaffScreenSize: Equatable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// The shared screen's surface, its size and this person's marks, apart from the conversation so
/// the picture repaints on its own.
@MainActor
public final class StaffScreenState: ObservableObject {
    /// The surface the shared screen is drawn on while it is shared and can be shown.
    @Published public internal(set) var surface: Int?
    @Published public internal(set) var size: StaffScreenSize?

    /// This person's own marks, drawn over the picture as the visitor sees them.
    @Published public internal(set) var marks: [HelpMark] = []
}

private func staffId(_ prefix: String) -> String {
    var g = SystemRandomNumberGenerator()
    return prefix + "-" + (0..<16).map { _ in String(Int.random(in: 0..<16, using: &g), radix: 16) }.joined()
}

private func after(_ seconds: TimeInterval, _ run: @escaping @MainActor () -> Void) -> Task<Void, Never> {
    Task { @MainActor in
        try? await Task.sleep(nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
        if !Task.isCancelled { run() }
    }
}

/// The conversation; observe it to repaint. The shared screen's surface, its size and this
/// person's marks are in `screen`.
@MainActor
public final class StaffConversation: ObservableObject {
    public let backend: StaffBackend

    /// The request's id (`rh_…`).
    public let request: String

    /// The visitor's name as the list shows it.
    public var visitor: String

    /// Read from the server by `open` when not given.
    public private(set) var settings: StaffSettings?
    public let media: HelpMedia
    public let view: StaffScreenView
    private let makeCore: HelpCoreFactory?
    private let makeSocket: HelpSocketFactory?
    public let pollInterval: TimeInterval
    public let reopenDelay: TimeInterval
    public let noPeerDelay: TimeInterval

    /// "idle" (not opened), "open", "ended" (the request has ended) or "left" (this person left).
    public private(set) var phase = "idle"

    /// "waiting", "active", "closed" or "message".
    public private(set) var status = "waiting"
    public private(set) var visitorOnline = false
    public private(set) var staff: [StaffPerson] = []
    private var seenStaff: [String]?
    public private(set) var assignedTo: Int?
    public private(set) var assignedName: String?

    /// "none" (typing only), "screen" or "control": the most that was used so far.
    public private(set) var level = "none"
    public private(set) var messages: [HelpMessage] = []
    public private(set) var files: [HelpFile] = []
    private var lastSeq = 0
    private var mine: Set<String> = []

    /// "idle", "connecting", "secure", "closed" or "unavailable" (no relay configured: messages go
    /// through the ticket copy only).
    public private(set) var channelState = "idle"
    public private(set) var channelReason: String?
    private var channel: StaffChannel?
    private var reopenTries = 0
    private var reopenTimer: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var polling = false
    private var joining = false
    private var leaving = false
    public private(set) var disposed = false

    public private(set) var visitorTyping = false
    public private(set) var visitorLeft = false
    private var typingTimer: Task<Void, Never>?
    private var lastTyping = Date.distantPast

    // Screen.

    /// "off", "asked" (waiting for the visitor), "on", "declined", or "unsupported" (this device
    /// shows no shared screen).
    public private(set) var screenState = "off"

    /// The visitor shares pictures in a format this device does not decode.
    public private(set) var screenCannotShow = false
    public private(set) var codecs: [UInt8] = []
    public let screen = StaffScreenState()
    private var surfaceOpening = false
    private var held: [HelpPicture] = []

    // Pointing.

    /// Who has the pointer (one staff member points at a time), and whether that is this person.
    public private(set) var pointerBy: String?
    public private(set) var pointerMe = false

    // Voice.

    /// "off", "asking" (waiting for the visitor), "asked" (the visitor asks), "on", "muted",
    /// "peer_muted", "declined", "mic_denied", "mic_missing", "mic_failed" or "unsupported".
    public private(set) var voiceState = "off"
    public private(set) var caps = HelpMediaCaps()
    private var capsRead = false
    public private(set) var micOn = false
    public private(set) var muted = false

    // Full control.

    /// The request's help button offers full control.
    public private(set) var fullControl = false

    /// The visitor's device once its SuperRemote app joined: `{remote_id, platform, claimed_at}`.
    public private(set) var device: HelpJSON?

    public init(
        backend: StaffBackend,
        request: String,
        visitor: String = "",
        settings: StaffSettings? = nil,
        media: HelpMedia? = nil,
        view: StaffScreenView? = nil,
        core: HelpCoreFactory? = nil,
        socket: HelpSocketFactory? = nil,
        pollInterval: TimeInterval = staffPollInterval,
        reopenDelay: TimeInterval = 3,
        noPeerDelay: TimeInterval = 0.5
    ) {
        self.backend = backend
        self.request = request
        self.visitor = visitor
        self.settings = settings
        #if os(iOS)
        self.media = media ?? SystemHelpMedia()
        #else
        self.media = media ?? NoHelpMedia()
        #endif
        self.view = view ?? SystemStaffScreenView()
        makeCore = core
        makeSocket = socket
        self.pollInterval = pollInterval
        self.reopenDelay = reopenDelay
        self.noPeerDelay = noPeerDelay
    }

    public var isOpen: Bool { phase == "open" }
    public var secure: Bool { channel?.state == "secure" }
    public var me: String { settings?.name ?? "" }
    public var helpsAll: Bool { settings?.helpsAll == true }

    /// Full control can be asked for: the server gives it and the request's help button offers it.
    public var controlOffered: Bool { settings?.controlAvailable == true && fullControl }
    public var voiceLive: Bool { ["on", "muted", "peer_muted"].contains(voiceState) }

    /// This person's own marks on the shared picture.
    public var marks: [HelpMark] { screen.marks }

    private func changed() {
        if !disposed { objectWillChange.send() }
    }

    /// The full address of a file's link (a path on the API's host).
    public func link(of url: String?) -> URL? {
        guard let url, !url.isEmpty else { return nil }
        if let b = backend as? SAssistStaff { return b.resolve(url) }
        if let b = backend as? SAssistStaffPartner { return b.resolve(url) }
        // Another backend: only a whole address can be opened.
        guard let link = URL(string: url), link.scheme?.isEmpty == false else { return nil }
        return link
    }

    // MARK: Opening and the poll

    /// Reads the request's history, joins it when it is open (this person's pair with the visitor)
    /// and starts the poll. Throws `HelpBackendError` when the request cannot be read.
    public func open() async throws {
        if phase != "idle" || disposed { return }
        if settings == nil { settings = StaffSettings(json: try await backend.settings()) }
        if !capsRead {
            capsRead = true
            caps = await media.caps()
            codecs = await view.codecs()
            if codecs.isEmpty { screenState = "unsupported" }
            if !caps.voice { voiceState = "unsupported" }
        }
        apply(try await backend.state(request, after: 0), first: true)
        if disposed { return }
        if openStatuses.contains(status) {
            phase = "open"
            await join()
            schedule()
        } else {
            phase = "ended"
        }
        changed()
    }

    private func schedule() {
        pollTask?.cancel()
        if phase != "open" || disposed { return }
        let wait = pollInterval
        pollTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            await self.poll()
            if !Task.isCancelled { self.schedule() }
        }
    }

    /// One poll of the request.
    public func poll() async {
        if polling || disposed || phase == "idle" { return }
        polling = true
        do {
            let data = try await backend.state(request, after: lastSeq)
            if !disposed { apply(data) }
        } catch let e as HelpBackendError {
            if e.lower == "help_request_not_found" || e.status == 404 { ended() }
        } catch {
            // The next poll tries again.
        }
        polling = false
        changed()
    }

    private func apply(_ d: HelpJSON, first: Bool = false) {
        if let s = d["status"] as? String { status = s }
        visitorOnline = Values.isTrue(d["visitor_online"])
        let people = Values.list(d["staff"]).compactMap { p -> StaffPerson? in
            guard let m = p as? HelpJSON else { return nil }
            return StaffPerson(name: Values.text(m["name"]), online: Values.isTrue(m["online"]), me: Values.isTrue(m["me"]))
        }
        let others = people.filter { !$0.me && !$0.name.isEmpty }.map(\.name)
        if !first, let seen = seenStaff {
            for n in others where !seen.contains(n) { notice("help.joined", ["name": n]) }
            for n in seen where !others.contains(n) { notice("help.left", ["name": n]) }
        }
        seenStaff = others
        staff = people
        assignedTo = Values.number(d["assigned_to"]).map { Int($0) }
        assignedName = d["assigned_name"] as? String
        if let l = d["level"] as? String { level = l }
        if d.keys.contains("full_control") { fullControl = Values.isTrue(d["full_control"]) }
        device = d["device"] as? HelpJSON
        mergeFiles(d["files"])
        mergeMessages(d["messages"])
        if d.keys.contains("pointer") {
            let p = d["pointer"] as? HelpJSON
            pointer(p.map { Values.text($0["name"]) }, p.map { Values.isTrue($0["me"]) } ?? false)
        }
        if phase == "open" && !openStatuses.contains(status) { ended() }
    }

    /// A file's link: the signed `download_url` (opens without a session) when the answer has one,
    /// else its `url`.
    static func fileLink(_ f: HelpJSON) -> String? {
        if let signed = f["download_url"] as? String, !signed.isEmpty { return signed }
        return f["url"] as? String
    }

    private static func fileId(_ v: Any?) -> String? {
        guard let v, !(v is NSNull) else { return nil }
        return Values.text(v)
    }

    private func mergeFiles(_ list: Any?) {
        guard let list = list as? [Any] else { return }
        files = list.compactMap { f -> HelpFile? in
            guard let m = f as? HelpJSON else { return nil }
            return HelpFile(id: Self.fileId(m["id"]), name: Values.text(m["name"]), size: Values.number(m["size"]).map { Int($0) } ?? 0,
                            url: Self.fileLink(m))
        }
        for m in messages {
            guard let id = m.file?.id, let known = files.first(where: { $0.id == id }) else { continue }
            // A signed link ends after a while: take the newest one the poll answered.
            if let url = known.url { m.file?.url = url }
        }
    }

    private func mergeMessages(_ list: Any?) {
        guard let list = list as? [Any] else { return }
        for item in list {
            guard let raw = item as? HelpJSON else { continue }
            if let seq = Values.number(raw["seq"]), Int(seq) > lastSeq { lastSeq = Int(seq) }
            let id = Values.text(raw["id"])
            if id.isEmpty { continue }
            var file: HelpFile?
            if let f = raw["file"] as? HelpJSON {
                let fid = Self.fileId(f["id"])
                let known = fid.flatMap { fid in files.first { $0.id == fid } }
                file = HelpFile(id: fid, name: Values.text(f["name"]), size: Values.number(f["size"]).map { Int($0) } ?? 0, url: known?.url)
            }
            if let existing = messages.first(where: { $0.id == id }) {
                if let file, existing.file != nil {
                    existing.file?.id = file.id
                    if existing.file?.url == nil { existing.file?.url = file.url }
                }
                if existing.state == "sending" || existing.state == "failed" { existing.state = "sent" }
                continue
            }
            let name = Values.text(raw["name"])
            let byVisitor = raw["author"] as? String == "visitor"
            let own = !byVisitor && (mine.contains(id) || (!me.isEmpty && name == me))
            messages.append(HelpMessage(
                id: id,
                kind: raw["kind"] as? String == "file" ? "file" : "text",
                author: byVisitor ? "visitor" : (own ? "me" : "staff"),
                name: byVisitor && name.isEmpty ? visitor : name,
                text: Values.text(raw["text"]),
                at: Values.date(raw["at"]),
                file: file
            ))
            if byVisitor { visitorTyping = false }
        }
    }

    private func notice(_ key: String, _ params: [String: String] = [:]) {
        messages.append(HelpMessage(id: staffId("n"), kind: "notice", author: "", key: key, params: params))
    }

    /// The request ended (closed by the visitor, the staff or the server).
    private func ended() {
        if phase == "ended" || phase == "left" { return }
        phase = "ended"
        if openStatuses.contains(status) { status = "closed" }
        pollTask?.cancel()
        stopLive()
    }

    private func stopLive() {
        reopenTimer?.cancel()
        typingTimer?.cancel()
        visitorTyping = false
        let ch = channel
        channel = nil
        if let ch {
            endVoice(tell: true, channel: ch)
            ch.close()
        }
        screenDown()
        releaseMic()
        if channelState != "unavailable" { channelState = ch == nil ? channelState : "closed" }
    }

    // MARK: The channel

    private func join() async {
        if joining || disposed || phase != "open" { return }
        joining = true
        defer {
            joining = false
            changed()
        }
        do {
            let data = try await backend.join(request)
            if disposed || phase != "open" { return }
            if let s = data["status"] as? String { status = s }
            let pair = HelpPair.from(data["pair"])
            let old = channel
            channel = nil
            old?.close()
            guard let pair, !pair.relay.isEmpty, !pair.serverKey.isEmpty else {
                channelState = "unavailable"
                return
            }
            channelState = "connecting"
            let made = StaffChannel(
                pair: pair,
                name: me.isEmpty ? nil : me,
                canView: !codecs.isEmpty,
                canVoice: caps.voice,
                codecs: codecs,
                core: makeCore,
                socket: makeSocket
            )
            made.onMessage = { [weak self, weak made] m in
                guard let self, let made, self.channel === made else { return }
                self.received(m)
            }
            made.onState = { [weak self, weak made] state, detail in
                guard let self, let made, self.channel === made else { return }
                self.channelEvent(made, state, detail)
            }
            made.onPicture = { [weak self, weak made] p in
                guard let self, let made, self.channel === made else { return }
                self.picture(p)
            }
            made.onVoice = { [weak self, weak made] packet in
                guard let self, let made, self.channel === made else { return }
                self.media.play(made.pair.uuid, packet)
            }
            channel = made
            made.open()
        } catch let e as HelpBackendError {
            // The request ended meanwhile: the poll says how.
            if e.lower == "request_closed" || e.status == 409 {
                Task { [weak self] in await self?.poll() }
            } else if e.lower == "help_request_not_found" || e.status == 404 {
                ended()
            } else {
                channelState = "closed"
                channelReason = e.code
                retry("unreachable")
            }
        } catch {
            channelState = "closed"
            retry("unreachable")
        }
    }

    private func channelEvent(_ ch: StaffChannel, _ state: String, _ detail: HelpJSON) {
        switch state {
        case "screen-on":
            screenUp(detail)
        case "screen-off":
            screenDown()
        case "voice-on":
            voiceOn()
        case "voice-off":
            let declined = detail["reason"] as? String == "declined"
            voiceDown(ch)
            if declined { voiceState = "declined" }
        case "secure":
            channelState = "secure"
            channelReason = nil
            visitorLeft = false
            reopenTries = 0
        case "closed":
            channelState = "closed"
            channelReason = detail["reason"] as? String
            voiceDown(ch)
            screenDown()
            if channelReason == "bye" { visitorLeft = true }
            if !leaving && phase == "open" { retry(channelReason ?? "") }
        default:
            channelState = "connecting"
        }
        changed()
    }

    /// The visitor's leg may come late (the relay keeps a waiting leg 30 s), so a pair whose other
    /// leg never came is opened again; a lost pair is replaced by joining again.
    private func retry(_ reason: String) {
        if fatalReasons.contains(reason) || reopenTries >= reopenTriesMax { return }
        reopenTries += 1
        reopenTimer?.cancel()
        reopenTimer = after(reason == "no_peer" ? noPeerDelay : reopenDelay) { [weak self] in
            guard let self, !self.disposed, self.phase == "open", !self.leaving else { return }
            if reason == "no_peer", let ch = self.channel {
                self.channelState = "connecting"
                ch.reopen()
                self.changed()
            } else {
                Task { await self.join() }
            }
        }
    }

    private func received(_ m: HelpJSON) {
        switch m["t"] as? String {
        case "chat":
            guard let text = m["text"] as? String else { return }
            let given = Values.text(m["id"])
            let id = given.isEmpty ? staffId("c") : given
            if !messages.contains(where: { $0.id == id }) {
                messages.append(HelpMessage(id: id, kind: "text", author: "visitor", name: visitor, text: text, at: Values.date(m["at"])))
            }
            visitorTyping = false
        case "typing":
            visitorTyping = true
            typingTimer?.cancel()
            typingTimer = after(staffTypingShown) { [weak self] in
                self?.visitorTyping = false
                self?.changed()
            }
        case "file":
            let given = Values.text(m["id"])
            let id = given.isEmpty ? staffId("f") : given
            if !messages.contains(where: { $0.id == id }) {
                messages.append(HelpMessage(id: id, kind: "file", author: "visitor", name: visitor,
                                            file: HelpFile(name: Values.text(m["name"]), size: Values.number(m["size"]).map { Int($0) } ?? 0)))
            }
            visitorTyping = false
            Task { [weak self] in await self?.poll() } // the file's link comes with the request's state
        case "bye":
            visitorLeft = true
            visitorTyping = false
        case "screen-declined":
            if screenState == "asked" { screenState = "declined" }
        case "voice-request":
            if !caps.voice {
                channel?.declineVoice()
                voiceState = "unsupported"
            } else {
                voiceState = "asked"
            }
        case "voice-accepted":
            // The visitor accepted this person's request: the microphone, already running, goes out.
            if micOn {
                channel?.startVoice()
            } else {
                channel?.endVoice()
            }
        case "voice-declined":
            voiceState = "declined"
        case "voice-mute":
            if voiceLive { voiceState = Values.isTrue(m["on"]) ? "peer_muted" : (muted ? "muted" : "on") }
        case "control":
            // Another staff member took the pointer, passed on by the visitor's end.
            let by = m["by"]
            if let name = by as? String, !name.isEmpty, name != me { pointer(name, false) }
            if (by == nil || by is NSNull) && !pointerMe { pointer(nil, false) }
        default:
            return
        }
        changed()
    }

    @discardableResult
    private func broadcast(_ message: HelpJSON) -> Bool {
        guard let channel, channel.state == "secure" else { return false }
        return channel.sendMessage(message)
    }

    // MARK: Messages and files

    /// The person typed: at most one "typing" every two seconds.
    public func typing() {
        let now = Date()
        if now.timeIntervalSince(lastTyping) < staffTypingSendEvery { return }
        lastTyping = now
        broadcast(["t": "typing"])
    }

    private func chat(_ m: HelpMessage) -> HelpJSON {
        ["t": "chat", "id": m.id, "text": m.text, "at": Values.iso(m.at)]
    }

    /// A typed message: on the channel when it is secure, and to the ticket.
    @discardableResult
    public func send(_ text: String) async -> HelpMessage? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || phase != "open" { return nil }
        let m = HelpMessage(id: staffId("s"), kind: "text", author: "me", name: me, text: value, state: "sending")
        mine.insert(m.id)
        messages.append(m)
        m.delivered = broadcast(chat(m))
        changed()
        await copy(m)
        return m
    }

    /// A message or file that did not reach the ticket, sent again.
    public func resend(_ id: String) async {
        guard let m = messages.first(where: { $0.id == id && $0.author == "me" && $0.state == "failed" }),
              phase == "open", !m.tooLarge else { return }
        m.state = "sending"
        if m.kind == "text" && !m.delivered {
            m.delivered = broadcast(chat(m))
        }
        changed()
        if m.kind == "file" {
            await upload(m)
        } else {
            await copy(m)
        }
    }

    private func copy(_ m: HelpMessage) async {
        do {
            try await backend.message(request, id: m.id, text: m.text)
            m.state = "sent"
        } catch let e as HelpBackendError {
            m.state = "failed"
            if e.lower == "request_closed" { ended() }
        } catch {
            m.state = "failed"
        }
        changed()
    }

    /// A file the person picked: to the ticket, then told on the channel.
    @discardableResult
    public func sendFile(path: String, name: String, size: Int) async -> HelpMessage? {
        if phase != "open" { return nil }
        let m = HelpMessage(id: staffId("f"), kind: "file", author: "me", name: me, state: "sending",
                            file: HelpFile(name: name.isEmpty ? "file" : name, size: size), path: path)
        mine.insert(m.id)
        messages.append(m)
        if size > helpMaxFileBytes {
            m.state = "failed"
            m.tooLarge = true
            changed()
            return m
        }
        changed()
        await upload(m)
        return m
    }

    private func upload(_ m: HelpMessage) async {
        guard let path = m.path, let current = m.file else { return }
        do {
            let data = try await backend.file(request, path: path, name: current.name, id: m.id, data: nil)
            if let f = data["file"] as? HelpJSON {
                let fid = Self.fileId(f["id"])
                let made = HelpFile(id: fid, name: f["name"].flatMap { $0 is NSNull ? nil : Values.text($0) } ?? current.name,
                                    size: Values.number(f["size"]).map { Int($0) } ?? current.size, url: Self.fileLink(f))
                m.file = made
                if !files.contains(where: { $0.id == fid }) { files.append(made) }
            }
            m.state = "sent"
            m.path = nil
            broadcast(["t": "file", "id": m.id, "name": m.file?.name ?? current.name, "size": m.file?.size ?? current.size])
        } catch let e as HelpBackendError {
            m.state = "failed"
            if e.lower == "request_closed" { ended() }
        } catch {
            m.state = "failed"
        }
        changed()
    }

    // MARK: Assigning and leaving

    /// The people the request can be assigned to: `[{id, name, contractor}]`. Only for staff who
    /// answer every request (`helpsAll`).
    public func candidates() async throws -> [HelpJSON] {
        let data = try await backend.candidates()
        return Values.list(data["candidates"]).compactMap { $0 as? HelpJSON }
    }

    /// Assigns the request to one of the `candidates`, or to nobody (nil).
    public func assign(_ userId: Int?) async throws {
        let data = try await backend.assign(request, userId: userId)
        assignedTo = Values.number(data["assigned_to"]).map { Int($0) }
        assignedName = data["assigned_name"] as? String
        changed()
    }

    /// This person leaves the conversation; when nobody else is in it, the request ends.
    public func leave() async {
        if phase != "open" || leaving { return }
        leaving = true
        pollTask?.cancel()
        stopLive() // closing the channel says goodbye to the visitor
        phase = "left"
        changed()
        // The server closes a request nobody is connected to when this fails.
        if let data = try? await backend.close(request), let s = data["status"] as? String { status = s }
        changed()
    }

    // MARK: Screen

    private func report(_ kind: String, _ on: Bool) {
        let backend = self.backend
        let request = self.request
        Task { _ = try? await backend.media(request, kind: kind, on: on) }
    }

    /// Asks the visitor to share a screen; the visitor chooses what to share.
    @discardableResult
    public func askScreen() -> Bool {
        if !secure || codecs.isEmpty || screenState == "on" { return false }
        if channel?.requestScreen() != true { return false }
        screenState = "asked"
        changed()
        return true
    }

    private func screenUp(_ detail: HelpJSON) {
        if screenState == "on" { return }
        screenState = "on"
        screenCannotShow = false
        let w = Values.number(detail["width"]).map { Int($0) } ?? 0
        let h = Values.number(detail["height"]).map { Int($0) } ?? 0
        if w > 0 && h > 0 { screen.size = StaffScreenSize(width: w, height: h) }
        report("screen", true)
    }

    private func screenDown() {
        let was = screenState == "on"
        if screenState == "on" || screenState == "asked" { screenState = "off" }
        screenCannotShow = false
        let s = screen.surface
        held.removeAll()
        if screen.surface != nil { screen.surface = nil }
        if screen.size != nil { screen.size = nil }
        if !screen.marks.isEmpty { screen.marks = [] }
        if let s { view.close(s) }
        if was { report("screen", false) }
    }

    private func picture(_ p: HelpPicture) {
        if screenState != "on" { return }
        if !codecs.contains(p.codec) {
            if !screenCannotShow {
                screenCannotShow = true
                changed()
            }
            return
        }
        if screenCannotShow {
            screenCannotShow = false
            changed()
        }
        let size = screen.size
        if p.width > 0 && p.height > 0 && (size == nil || p.key && (size?.width != p.width || size?.height != p.height)) {
            screen.size = StaffScreenSize(width: p.width, height: p.height)
        }
        if let s = screen.surface {
            view.picture(s, p)
            return
        }
        // The surface is being made: the pictures from the last whole one on are kept for it.
        if p.key { held.removeAll() }
        if p.key || !held.isEmpty { held.append(p) }
        if held.count > 60 { held.removeAll() }
        if surfaceOpening { return }
        surfaceOpening = true
        Task { [weak self] in
            guard let self else { return }
            let view = self.view
            var made: Int?
            made = await view.open { [weak self] e in
                // The handler is the surface's own: events of a closed surface are dropped.
                guard let self, e.surface == self.screen.surface else { return }
                self.viewEvent(e)
            }
            self.surfaceOpening = false
            let kept = self.held
            self.held.removeAll()
            guard let made else { return }
            if self.disposed || self.screenState != "on" {
                view.close(made)
                return
            }
            self.screen.surface = made
            if kept.isEmpty {
                self.channel?.pictureLost()
            } else {
                for one in kept { view.picture(made, one) }
            }
        }
    }

    private func viewEvent(_ e: StaffScreenEvent) {
        if e.kind == "size" && e.width > 0 && e.height > 0 {
            screen.size = StaffScreenSize(width: e.width, height: e.height)
        } else if e.kind == "error" {
            channel?.pictureLost()
        }
    }

    // MARK: Pointing

    private func pointer(_ by: String?, _ mine: Bool) {
        pointerBy = by?.isEmpty == false ? by : nil
        pointerMe = mine
    }

    /// Takes the pointer (from another staff member, or as the first to point).
    public func takePointer() {
        if phase != "open" { return }
        pointer(me, true)
        if secure { channel?.takePointer() }
        changed()
        Task { [weak self] in
            guard let self, let data = try? await self.backend.pointer(self.request) else { return }
            if let p = data["pointer"] as? HelpJSON, !self.disposed {
                self.pointer(Values.text(p["name"]), Values.isTrue(p["me"]))
                self.changed()
            }
        }
    }

    private func mayPoint() -> Bool {
        if screenState != "on" || !secure { return false }
        if let heldBy = channel?.pointerHeldBy, !pointerMe {
            if pointerBy != heldBy {
                pointer(heldBy, false)
                changed()
            }
            return false
        }
        if !pointerMe && pointerBy == nil { takePointer() }
        return pointerMe
    }

    /// This person's pointer on the shared picture: x and y from 0 to 1. False while another
    /// staff member has the pointer (see `takePointer`).
    @discardableResult
    public func point(_ x: Double, _ y: Double) -> Bool {
        mayPoint() && channel?.point(x, y) == true
    }

    /// A short mark on the shared picture: `kind` "circle" or "arrow".
    @discardableResult
    public func mark(_ kind: String, _ x: Double, _ y: Double) -> Bool {
        guard mayPoint(), channel?.mark(kind, x, y, ttlMs: Int(staffMarkShown * 1000)) == true else { return false }
        let made = HelpMark(kind: kind, x: min(max(x, 0), 1), y: min(max(y, 0), 1), by: me)
        screen.marks.append(made)
        _ = after(staffMarkShown) { [weak self] in
            guard let self, !self.disposed else { return }
            self.screen.marks.removeAll { $0.id == made.id }
        }
        return true
    }

    // MARK: Voice

    private func mic() async -> String? {
        if micOn { return nil }
        let answer = await media.startMic()
        if answer != "ok" {
            return answer == "denied" ? "mic_denied" : answer == "missing" ? "mic_missing" : "mic_failed"
        }
        micOn = true
        media.onVoicePacket = { [weak self] packet in
            self?.channel?.sendVoice(packet)
        }
        return nil
    }

    private func releaseMic() {
        if !micOn { return }
        micOn = false
        media.onVoicePacket = nil
        media.stopMic()
    }

    /// Asks the visitor for voice: the microphone first, then the request. Voice starts only when
    /// the visitor accepts.
    @discardableResult
    public func askVoice() async -> Bool {
        guard let ch = channel, secure, caps.voice, !voiceLive, voiceState != "asking", voiceState != "asked" else { return false }
        if let error = await mic() {
            voiceState = error
            changed()
            return false
        }
        if channel !== ch || !ch.requestVoice() {
            releaseMic()
            changed()
            return false
        }
        voiceState = "asking"
        changed()
        return true
    }

    /// Accepts the visitor's request for voice.
    @discardableResult
    public func acceptVoice() async -> Bool {
        guard let ch = channel, voiceState == "asked" else { return false }
        if let error = await mic() {
            ch.declineVoice()
            voiceState = error
            changed()
            return false
        }
        if channel !== ch || !ch.acceptVoice() {
            releaseMic()
            if voiceState == "asked" { voiceState = "off" }
            changed()
            return false
        }
        return true
    }

    public func declineVoice() {
        if voiceState != "asked" { return }
        channel?.declineVoice()
        voiceState = "off"
        changed()
    }

    public func mute(_ on: Bool) {
        if !voiceLive { return }
        muted = on
        channel?.mute(on)
        if voiceState != "peer_muted" { voiceState = on ? "muted" : "on" }
        changed()
    }

    /// Ends voice, or withdraws this person's request.
    public func endVoice() {
        if let ch = channel { endVoice(tell: true, channel: ch) }
        changed()
    }

    private func endVoice(tell: Bool, channel: StaffChannel) {
        if tell { channel.endVoice() } // answers "voice-off" when voice was on or asked for
        voiceDown(channel)
    }

    private func voiceOn() {
        if !voiceLive { report("voice", true) }
        voiceState = "on"
    }

    private func voiceDown(_ channel: StaffChannel) {
        let was = voiceLive
        releaseMic()
        media.stopPlayer(channel.pair.uuid)
        if was { report("voice", false) }
        muted = false
        if was || voiceState == "asking" || voiceState == "asked" { voiceState = "off" }
    }

    // MARK: Full control

    /// The help grant to connect to the visitor's device (`{grant, grant_id, remote_id, platform,
    /// expires_at, expires_in, ticket}`), for the app's own SuperRemote session. Throws
    /// `HelpBackendError` `device_not_claimed` until the visitor's SuperRemote app has joined.
    public func connectControl() async throws -> HelpJSON {
        let data = try await backend.control(request)
        Task { [weak self] in await self?.poll() }
        return data
    }

    /// Stops everything: polling, media and the channel. The conversation is not used again.
    public func dispose() {
        let live = phase == "open"
        disposed = true
        pollTask?.cancel()
        reopenTimer?.cancel()
        typingTimer?.cancel()
        if live { stopLive() }
    }
}
