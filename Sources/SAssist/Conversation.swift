// One person's help request in an app: the same conversation as the web widget's and the Flutter
// package's — the request polled every 3 s, one help channel per staff member, every message
// copied to the ticket — with the phone's screen and voice.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

import Combine
import Foundation

public let helpPollInterval: TimeInterval = 3
public let helpTypingShown: TimeInterval = 5
public let helpTypingSendEvery: TimeInterval = 3
public let helpMaxFileBytes = 10 * 1024 * 1024
public let helpPointerIdle: TimeInterval = 4
private let statuses: Set<String> = ["waiting", "active", "closed", "message"]

/// An answer of the app's API that was refused: its error code (`help_unavailable`, `HELP_OFF`, …).
public struct HelpBackendError: Error, Equatable, CustomStringConvertible {
    public let code: String
    public let status: Int?
    public let message: String

    public init(_ code: String, status: Int? = nil, message: String = "") {
        self.code = code
        self.status = status
        self.message = message
    }

    public var lower: String { code.lowercased() }

    public var description: String { "HelpBackendError(\(code), \(status.map(String.init) ?? "-")) \(message)" }
}

/// The app's remote help operations (`…/support/help…`), with the app's own sign-in. Every method
/// answers the `data` of the answer or throws `HelpBackendError`.
@MainActor
public protocol HelpBackend: AnyObject {
    func availability() async throws -> HelpJSON

    func start(message: String?, locale: String?) async throws -> HelpJSON

    func leaveMessage(text: String, contact: String?, locale: String?) async throws -> HelpJSON

    func poll(_ request: String, token: String, after: Int?) async throws -> HelpJSON

    func message(_ request: String, token: String, id: String, text: String) async throws

    func file(_ request: String, token: String, path: String, name: String, id: String?) async throws -> HelpJSON

    func close(_ request: String, token: String) async throws

    func controlCode(_ request: String, token: String, platform: String) async throws -> HelpJSON
}

/// An open request: its id and the visitor's help token.
public struct HelpKept: Equatable, Codable {
    public var request: String
    public var token: String

    public init(request: String, token: String) {
        self.request = request
        self.token = token
    }
}

/// Where an open request is kept, so the conversation resumes after the app restarts.
@MainActor
public protocol HelpStore: AnyObject {
    func load() async -> HelpKept?

    func save(_ kept: HelpKept) async

    func clear() async
}

@MainActor
public final class MemoryHelpStore: HelpStore {
    private var kept: HelpKept?

    public init() {}

    public func load() async -> HelpKept? { kept }
    public func save(_ kept: HelpKept) async { self.kept = kept }
    public func clear() async { kept = nil }
}

/// Keeps the open request in the Keychain of the app (this device only).
@MainActor
public final class KeychainHelpStore: HelpStore {
    private let service: String
    private let account: String

    public init(service: String = "ca.superroute.sassist", account: String = "help-request") {
        self.service = service
        self.account = account
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func load() async -> HelpKept? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(HelpKept.self, from: data)
    }

    public func save(_ kept: HelpKept) async {
        guard let data = try? JSONEncoder().encode(kept) else { return }
        SecItemDelete(query as CFDictionary)
        var q = query
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    public func clear() async {
        SecItemDelete(query as CFDictionary)
    }
}

/// One line of the conversation: text, file or notice (a string key with its parameters).
public final class HelpMessage: Identifiable {
    public let id: String

    /// "text", "file" or "notice".
    public let kind: String

    /// "me", "staff" or "" for a notice.
    public let author: String
    public let name: String
    public let text: String
    public let at: Date

    /// "sending", "sent" or "failed".
    public internal(set) var state: String
    public internal(set) var file: HelpFile?
    public let key: String?
    public let params: [String: String]
    public internal(set) var delivered = false
    public internal(set) var tooLarge = false

    /// The local file of one being sent.
    public internal(set) var path: String?

    init(id: String, kind: String, author: String, name: String = "", text: String = "", at: Date? = nil,
         state: String = "sent", file: HelpFile? = nil, key: String? = nil, params: [String: String] = [:], path: String? = nil) {
        self.id = id
        self.kind = kind
        self.author = author
        self.name = name
        self.text = text
        self.at = at ?? Date()
        self.state = state
        self.file = file
        self.key = key
        self.params = params
        self.path = path
    }
}

public struct HelpFile: Equatable {
    public var id: String?
    public var name: String
    public var size: Int
    public var url: String?

    public init(id: String? = nil, name: String, size: Int = 0, url: String? = nil) {
        self.id = id
        self.name = name
        self.size = size
        self.url = url
    }
}

public struct HelpMark: Identifiable, Equatable {
    public let id = UUID()
    public let kind: String
    public let x: Double
    public let y: Double
    public let by: String?
}

public struct HelpPointer: Equatable {
    public var x: Double
    public var y: Double
    public var by: String?
}

/// The staff's pointer and marks on the shared screen, apart from the conversation so the overlay
/// repaints on its own.
@MainActor
public final class HelpPointerState: ObservableObject {
    @Published public internal(set) var pointer: HelpPointer?
    @Published public internal(set) var marks: [HelpMark] = []
}

/// The conversation whose screen is shared now, for the pointer overlay.
@MainActor
public final class HelpSharing: ObservableObject {
    public static let shared = HelpSharing()

    @Published public internal(set) var conversation: HelpConversation?
}

@MainActor
final class HelpEntry: Hashable {
    var pair: HelpPair
    var channel: HelpChannel?
    var reason: String?

    init(_ pair: HelpPair) {
        self.pair = pair
    }

    var staff: String { pair.staff }

    nonisolated static func == (a: HelpEntry, b: HelpEntry) -> Bool { a === b }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

private func newId(_ prefix: String) -> String {
    var g = SystemRandomNumberGenerator()
    return prefix + "-" + (0..<16).map { _ in String(Int.random(in: 0..<16, using: &g), radix: 16) }.joined()
}

/// The conversation; observe it to repaint. Pointer and marks are in `pointerState`.
@MainActor
public final class HelpConversation: ObservableObject {
    public let backend: HelpBackend
    public let media: HelpMedia
    public let store: HelpStore

    /// "ios" or "android": the full control steps and the downloads.
    public let platform: String
    public let locale: String?
    private let makeCore: HelpCoreFactory?
    private let makeSocket: HelpSocketFactory?
    public let pollInterval: TimeInterval

    /// "idle" (nothing open), "open" or "ended".
    public private(set) var phase = "idle"
    public private(set) var status = "waiting"
    public private(set) var request: String?
    public private(set) var token: String?
    public private(set) var endReason: String?
    public private(set) var staff: [String] = []
    private var seenStaff: [String]?
    public private(set) var messages: [HelpMessage] = []
    private var files: [String: HelpJSON] = [:]
    private var channels: [String: HelpEntry] = [:]
    private var channelOrder: [String] = []
    private let group = HelpPointerGroup()
    private var lastSeq = 0
    public private(set) var typingName: String?
    private var typingTimer: Task<Void, Never>?
    private var lastTyping = Date.distantPast
    private var pollTask: Task<Void, Never>?
    private var polling = false
    public private(set) var disposed = false
    public private(set) var caps = HelpMediaCaps()
    private var capsRead = false

    /// Availability (before a request): `enabled`, `available`, `hours`, `full_control`.
    public var availabilityData: HelpJSON?
    public var available: Bool { Values.isTrue(availabilityData?["available"]) }
    public var fullControl: Bool { Values.isTrue(availabilityData?["full_control"]) }

    // Media.
    public private(set) var sharing = false
    public private(set) var screenAsk: String?
    private var voiceAsked: [HelpEntry] = []
    private var voiceAsking: [HelpEntry] = []
    private var voiceActive: [HelpEntry] = []
    public private(set) var micOn = false
    public private(set) var muted = false
    public var mediaError: String?
    public private(set) var controlBy: String?
    public let pointerState = HelpPointerState()
    private var pointerTimer: Task<Void, Never>?

    /// Full control (Android): `code`, `link`, `expires_at`, `downloads`, and whether SuperRemote joined.
    public private(set) var control: HelpJSON?
    public private(set) var controlJoined = false

    public init(
        backend: HelpBackend,
        media: HelpMedia? = nil,
        store: HelpStore? = nil,
        platform: String = "ios",
        locale: String? = nil,
        core: HelpCoreFactory? = nil,
        socket: HelpSocketFactory? = nil,
        pollInterval: TimeInterval = helpPollInterval
    ) {
        self.backend = backend
        #if os(iOS)
        self.media = media ?? SystemHelpMedia()
        #else
        self.media = media ?? NoHelpMedia()
        #endif
        self.store = store ?? MemoryHelpStore()
        self.platform = platform
        self.locale = locale
        makeCore = core
        makeSocket = socket
        self.pollInterval = pollInterval
    }

    private var entries: [HelpEntry] { channelOrder.compactMap { channels[$0] } }

    public var secure: Bool { entries.contains { $0.channel?.state == "secure" } }
    public var connecting: Bool { entries.contains { $0.channel?.state == "connecting" } }
    public var voiceAskedBy: [String] { voiceAsked.map(\.staff) }
    public var voiceActiveWith: [String] { voiceActive.map(\.staff) }
    public var isVoiceAsking: Bool { !voiceAsking.isEmpty }
    public var voiceOn: Bool { !voiceActive.isEmpty }
    public var pointer: HelpPointer? { pointerState.pointer }
    public var marks: [HelpMark] { pointerState.marks }

    private func changed() {
        if !disposed { objectWillChange.send() }
    }

    private func readCaps() async {
        if capsRead { return }
        capsRead = true
        caps = await media.caps()
    }

    /// Whether remote help is on and someone may answer; with an open request kept, resumes it.
    @discardableResult
    public func load() async throws -> HelpJSON {
        await readCaps()
        let data = try await backend.availability()
        availabilityData = data
        if phase == "idle", let kept = await store.load() {
            request = kept.request
            token = kept.token
            phase = "open"
            if !(await poll(resuming: true)) {
                changed()
                return data
            }
            schedule()
        }
        changed()
        return data
    }

    /// Opens a request with the first message (optional).
    public func start(message: String? = nil) async throws {
        await readCaps()
        let text = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let data = try await backend.start(message: text.isEmpty ? nil : text, locale: locale)
        guard let r = data["request"] as? String, let t = data["visitor_token"] as? String else {
            throw HelpBackendError("invalid_answer")
        }
        request = r
        token = t
        await store.save(HelpKept(request: r, token: t))
        phase = "open"
        status = data["status"] as? String ?? "waiting"
        messages.removeAll()
        lastSeq = 0
        seenStaff = nil
        endReason = nil
        if !text.isEmpty {
            messages.append(HelpMessage(id: newId("m"), kind: "text", author: "me", text: text))
        }
        changed()
        await poll()
        schedule()
    }

    /// A message when nobody can answer: a ticket for a later reply. Answers the request id.
    @discardableResult
    public func leaveMessage(_ text: String, contact: String? = nil) async throws -> String? {
        let data = try await backend.leaveMessage(text: text, contact: contact, locale: locale)
        return data["request"] as? String
    }

    private func schedule() {
        pollTask?.cancel()
        if phase != "open" || disposed { return }
        let wait = pollInterval
        pollTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            if await self.poll() { self.schedule() }
        }
    }

    /// One poll; answers false when the request is gone.
    @discardableResult
    public func poll(resuming: Bool = false) async -> Bool {
        guard !polling, let r = request, let t = token else { return true }
        polling = true
        let data: HelpJSON
        do {
            data = try await backend.poll(r, token: t, after: lastSeq)
        } catch let e as HelpBackendError {
            polling = false
            if e.lower == "help_request_not_found" || e.lower == "help_token_required" || [404, 401, 410].contains(e.status ?? 0) {
                finish(resuming ? nil : "closed", quiet: resuming)
                return false
            }
            return true
        } catch {
            polling = false
            return true
        }
        polling = false
        if phase != "open" { return false }
        mergeFiles(data["files"])
        mergeMessages(data["messages"])
        mergeStaff(Values.list(data["staff"]), quiet: resuming)
        if control != nil, !controlJoined, let c = data["control"] as? HelpJSON, Values.isTrue(c["code_used"]) {
            controlJoined = true
        }
        if let s = data["status"] as? String, statuses.contains(s) { status = s }
        if status == "closed" || status == "message" {
            finish("closed")
            return false
        }
        syncChannels(Values.list(data["pairs"]))
        changed()
        return true
    }

    private func mergeFiles(_ list: Any?) {
        for f in Values.list(list) {
            if let m = f as? HelpJSON, let id = m["id"], !(id is NSNull) { files[Values.text(id)] = m }
        }
        for m in messages where m.kind == "file" {
            if let id = m.file?.id, let f = files[id] {
                m.file?.url = f["url"] as? String ?? m.file?.url
            }
        }
    }

    private func mergeMessages(_ list: Any?) {
        for raw in Values.list(list) {
            guard let m = raw as? HelpJSON else { continue }
            if let seq = Values.number(m["seq"]), Int(seq) > lastSeq { lastSeq = Int(seq) }
            let id = Values.text(m["id"])
            if id.isEmpty { continue }
            var file: HelpFile?
            if let f = m["file"] as? HelpJSON {
                let fid = f["id"].flatMap { $0 is NSNull ? nil : Values.text($0) }
                file = HelpFile(id: fid, name: Values.text(f["name"]), size: Int(Values.number(f["size"]) ?? 0),
                                url: fid.flatMap { files[$0]?["url"] as? String })
            }
            if let existing = messages.first(where: { $0.id == id }) {
                if let file, existing.file != nil {
                    existing.file?.id = file.id
                    if existing.file?.url == nil { existing.file?.url = file.url }
                }
                if existing.state == "sending" || existing.state == "failed" { existing.state = "sent" }
                continue
            }
            let mine = m["author"] as? String == "visitor"
            messages.append(HelpMessage(
                id: id,
                kind: m["kind"] as? String == "file" ? "file" : "text",
                author: mine ? "me" : "staff",
                name: Values.text(m["name"]),
                text: Values.text(m["text"]),
                at: Values.date(m["at"]),
                file: file
            ))
            if !mine, let typing = typingName, typing == Values.text(m["name"]) { typingName = nil }
        }
    }

    private func mergeStaff(_ list: [Any], quiet: Bool) {
        let names = list.compactMap { s -> String? in
            guard let m = s as? HelpJSON else { return nil }
            let n = Values.text(m["name"])
            return n.isEmpty ? nil : n
        }
        if !quiet {
            for n in names where !(seenStaff?.contains(n) ?? false) {
                notice("help.joined", ["name": n])
            }
            if let seen = seenStaff {
                for n in seen where !names.contains(n) {
                    notice("help.left", ["name": n])
                }
            }
        }
        seenStaff = names
        staff = names
    }

    public func notice(_ key: String, _ params: [String: String] = [:]) {
        messages.append(HelpMessage(id: newId("n"), kind: "notice", author: "", key: key, params: params))
    }

    private func syncChannels(_ pairs: [Any]) {
        let listed = pairs.compactMap { HelpPair.from($0) }
        for id in channelOrder where !listed.contains(where: { $0.uuid == id }) {
            if let c = channels.removeValue(forKey: id) {
                c.channel?.close()
                channelGone(c)
            }
        }
        channelOrder.removeAll { channels[$0] == nil }
        for pair in listed {
            if let known = channels[pair.uuid] {
                if known.channel?.state == "closed", helpReopenReasons.contains(known.channel?.reason ?? known.reason ?? "") {
                    known.reason = nil
                    known.pair = pair
                    known.channel?.reopen(pair)
                }
            } else {
                openChannel(pair)
            }
        }
    }

    private func openChannel(_ pair: HelpPair) {
        let entry = HelpEntry(pair)
        channels[pair.uuid] = entry
        channelOrder.append(pair.uuid)
        let channel = HelpChannel(
            pair: pair,
            group: group,
            caps: HelpCaps(screen: caps.screen, voice: caps.voice),
            core: makeCore,
            socket: makeSocket
        )
        entry.channel = channel
        channel.onMessage = { [weak self, weak entry] m in
            guard let self, let entry else { return }
            self.received(entry, m)
        }
        channel.onKeyRequest = { [weak self] in self?.media.keyFrame() }
        channel.onVoice = { [weak self, weak entry] packet in
            guard let self, let entry else { return }
            self.media.play(entry.pair.uuid, packet)
        }
        channel.onState = { [weak self, weak entry] state, detail in
            guard let self, let entry else { return }
            if state == "closed" {
                entry.reason = detail["reason"] as? String
                self.channelGone(entry)
            }
            if state == "secure" && self.sharing { entry.channel?.startScreen() }
            if state == "voice-off" { self.media.stopPlayer(entry.pair.uuid) }
            self.changed()
        }
        channel.open()
    }

    private func received(_ entry: HelpEntry, _ message: HelpJSON) {
        let name = entry.staff
        switch message["t"] as? String {
        case "chat":
            guard let text = message["text"] as? String else { return }
            let given = Values.text(message["id"])
            let id = given.isEmpty ? newId("c") : given
            if !messages.contains(where: { $0.id == id }) {
                messages.append(HelpMessage(id: id, kind: "text", author: "staff", name: name, text: text, at: Values.date(message["at"])))
            }
            if typingName == name { typingName = nil }
            changed()
        case "typing":
            typingName = name
            typingTimer?.cancel()
            typingTimer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(helpTypingShown * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.typingName = nil
                self.changed()
            }
            changed()
        case "file":
            let given = Values.text(message["id"])
            let id = given.isEmpty ? newId("f") : given
            if !messages.contains(where: { $0.id == id }) {
                messages.append(HelpMessage(id: id, kind: "file", author: "staff", name: name,
                                            file: HelpFile(name: Values.text(message["name"]), size: Int(Values.number(message["size"]) ?? 0))))
            }
            if typingName == name { typingName = nil }
            changed()
        default:
            receivedMedia(entry, message)
        }
    }

    private func receivedMedia(_ entry: HelpEntry, _ message: HelpJSON) {
        let name = entry.staff
        switch message["t"] as? String {
        case "screen-request":
            if sharing { return }
            if !caps.screen {
                notice("app.screen_unsupported", ["name": name])
                changed()
                return
            }
            screenAsk = name
            notice("help.screen_asked", ["name": name])
            changed()
        case "voice-request":
            if voiceActive.contains(entry) || voiceAsked.contains(entry) { return }
            if !caps.voice {
                notice("app.voice_unsupported", ["name": name])
                changed()
                return
            }
            voiceAsked.append(entry)
            notice("help.voice_asked", ["name": name])
            changed()
        case "voice-accepted":
            guard remove(entry, from: &voiceAsking) else { return }
            if micOn && entry.channel?.startVoice() == true {
                voiceActive.append(entry)
                entry.channel?.mute(muted)
                notice("help.voice_started", ["name": name])
            }
            releaseMicIfIdle()
            changed()
        case "voice-declined":
            let a = remove(entry, from: &voiceAsking)
            let b = !a && remove(entry, from: &voiceAsked)
            guard a || b else { return }
            notice("help.voice_declined", ["name": name])
            releaseMicIfIdle()
            changed()
        case "voice-end":
            let a = remove(entry, from: &voiceActive)
            let b = remove(entry, from: &voiceAsking)
            let c = remove(entry, from: &voiceAsked)
            guard a || b || c else { return }
            notice("help.voice_ended_by", ["name": name])
            releaseMicIfIdle()
            changed()
        case "control":
            let by = Values.text(message["by"]).trimmingCharacters(in: .whitespaces)
            let who = by.isEmpty ? name : by
            if who == controlBy { return }
            controlBy = who
            if let p = pointerState.pointer { pointerState.pointer = HelpPointer(x: p.x, y: p.y, by: who) }
            changed()
        case "point":
            guard sharing, let x = Values.number(message["x"]), let y = Values.number(message["y"]) else { return }
            let by = controlBy ?? name
            let first = pointerState.pointer == nil || pointerState.pointer?.by != by
            pointerState.pointer = HelpPointer(x: min(max(x, 0), 1), y: min(max(y, 0), 1), by: by)
            pointerTimer?.cancel()
            pointerTimer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(helpPointerIdle * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.pointerState.pointer = nil
                self.changed()
            }
            if first { changed() }
        case "mark":
            guard sharing, let x = Values.number(message["x"]), let y = Values.number(message["y"]) else { return }
            let ttl = Values.number(message["ttl_ms"]).map { Int(min(max($0, 500), 15000)) } ?? 3000
            let mark = HelpMark(kind: message["kind"] as? String == "arrow" ? "arrow" : "circle",
                                x: min(max(x, 0), 1), y: min(max(y, 0), 1), by: controlBy ?? name)
            var list = pointerState.marks + [mark]
            while list.count > 8 { list.removeFirst() }
            pointerState.marks = list
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(ttl) * 1_000_000)
                guard let self, !self.disposed else { return }
                self.pointerState.marks.removeAll { $0.id == mark.id }
            }
        default:
            break
        }
    }

    @discardableResult
    private func remove(_ entry: HelpEntry, from list: inout [HelpEntry]) -> Bool {
        guard let i = list.firstIndex(of: entry) else { return false }
        list.remove(at: i)
        return true
    }

    private func channelGone(_ entry: HelpEntry) {
        let a = remove(entry, from: &voiceActive)
        let b = remove(entry, from: &voiceAsking)
        let c = remove(entry, from: &voiceAsked)
        if a || b || c { releaseMicIfIdle() }
        media.stopPlayer(entry.pair.uuid)
        if screenAsk == entry.staff && !entries.contains(where: { $0 !== entry && $0.staff == entry.staff }) { screenAsk = nil }
    }

    @discardableResult
    private func broadcast(_ message: HelpJSON) -> Bool {
        var sent = false
        for c in entries where c.channel?.state == "secure" {
            if c.channel?.sendMessage(message) == true { sent = true }
        }
        return sent
    }

    /// The person typed: at most one "typing" every few seconds.
    public func typing() {
        let now = Date()
        if now.timeIntervalSince(lastTyping) < helpTypingSendEvery { return }
        lastTyping = now
        broadcast(["t": "typing"])
    }

    private func chat(_ m: HelpMessage) -> HelpJSON {
        ["t": "chat", "id": m.id, "text": m.text, "at": Values.iso(m.at)]
    }

    /// A typed message: on every secure channel and to the ticket.
    @discardableResult
    public func send(_ text: String) async -> HelpMessage? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || phase != "open" { return nil }
        let m = HelpMessage(id: newId("m"), kind: "text", author: "me", text: value, state: "sending")
        messages.append(m)
        m.delivered = broadcast(chat(m))
        changed()
        await copy(m)
        return m
    }

    /// A message that did not reach the ticket, sent again.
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
        guard let r = request, let t = token else { return }
        do {
            try await backend.message(r, token: t, id: m.id, text: m.text)
            m.state = "sent"
        } catch let e as HelpBackendError {
            m.state = "failed"
            if e.lower == "request_closed" {
                finish("closed")
                return
            }
        } catch {
            m.state = "failed"
        }
        changed()
    }

    /// A file the person picked: to the ticket, then a notice on the channels.
    @discardableResult
    public func sendFile(path: String, name: String, size: Int) async -> HelpMessage? {
        if phase != "open" { return nil }
        let m = HelpMessage(id: newId("f"), kind: "file", author: "me", state: "sending",
                            file: HelpFile(name: name.isEmpty ? "file" : name, size: size), path: path)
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
        guard let r = request, let t = token, let path = m.path, let current = m.file else { return }
        do {
            let data = try await backend.file(r, token: t, path: path, name: current.name, id: m.id)
            if let f = data["file"] as? HelpJSON {
                let fid = f["id"].flatMap { $0 is NSNull ? nil : Values.text($0) }
                m.file = HelpFile(id: fid, name: f["name"] as? String ?? current.name,
                                  size: Values.number(f["size"]).map { Int($0) } ?? current.size, url: f["url"] as? String)
                if let fid { files[fid] = f }
            }
            m.state = "sent"
            m.path = nil
            broadcast(["t": "file", "id": m.id, "name": m.file?.name ?? current.name, "size": m.file?.size ?? current.size])
        } catch let e as HelpBackendError {
            m.state = "failed"
            if e.lower == "request_closed" {
                finish("closed")
                return
            }
        } catch {
            m.state = "failed"
        }
        changed()
    }

    /// The person ends the conversation.
    public func end() async {
        if phase != "open" { return }
        let r = request
        let t = token
        finish("visitor")
        if let r, let t {
            // The server closes an idle request itself when this fails.
            try? await backend.close(r, token: t)
        }
    }

    /// The conversation ended (by the person, the staff, the server, or a request it no longer knows).
    public func finish(_ reason: String?, quiet: Bool = false) {
        pollTask?.cancel()
        typingTimer?.cancel()
        stopMedia()
        for c in entries { c.channel?.close() }
        channels.removeAll()
        channelOrder.removeAll()
        let store = self.store
        Task { await store.clear() }
        typingName = nil
        control = nil
        controlJoined = false
        if quiet {
            phase = "idle"
            request = nil
            token = nil
            messages.removeAll()
        } else {
            phase = "ended"
            endReason = reason
        }
        changed()
    }

    /// After the end: ready for a new request.
    public func reset() {
        phase = "idle"
        request = nil
        token = nil
        status = "waiting"
        staff = []
        seenStaff = nil
        messages.removeAll()
        files.removeAll()
        lastSeq = 0
        endReason = nil
        mediaError = nil
        changed()
    }

    // MARK: Screen

    /// Share this app's screens: the system's prompt, then pictures on every secure channel.
    @discardableResult
    public func shareScreen() async -> Bool {
        mediaError = nil
        if sharing || !caps.screen || phase != "open" { return false }
        let answer = await media.startScreen()
        if answer != "ok" {
            mediaError = answer == "denied" ? "help.screen_not_started" : "help.screen_failed"
            changed()
            return false
        }
        if phase != "open" {
            media.stopScreen()
            return false
        }
        sharing = true
        HelpSharing.shared.conversation = self
        #if os(iOS)
        HelpPointerWindow.show()
        #endif
        screenAsk = nil
        media.onPicture = { [weak self] p in
            guard let self else { return }
            guard let p else {
                self.stopScreen()
                return
            }
            for c in self.entries where c.channel?.screenOn == true {
                c.channel?.sendPicture(p)
            }
        }
        for c in entries where c.channel?.state == "secure" {
            c.channel?.startScreen()
        }
        notice("help.screen_started")
        changed()
        return true
    }

    public func declineScreen() {
        if screenAsk == nil { return }
        screenAsk = nil
        notice("help.screen_declined")
        changed()
    }

    public func stopScreen(quiet: Bool = false) {
        if !sharing { return }
        sharing = false
        if HelpSharing.shared.conversation === self {
            HelpSharing.shared.conversation = nil
            #if os(iOS)
            HelpPointerWindow.hide()
            #endif
        }
        for c in entries { c.channel?.stopScreen() }
        media.onPicture = nil
        media.stopScreen()
        pointerTimer?.cancel()
        pointerState.pointer = nil
        pointerState.marks = []
        if !quiet {
            notice("help.screen_stopped")
            changed()
        }
    }

    // MARK: Voice

    private func mic() async -> String? {
        if micOn { return nil }
        let answer = await media.startMic()
        if answer != "ok" {
            return answer == "denied" ? "app.mic_denied" : answer == "missing" ? "help.mic_missing" : "help.mic_failed"
        }
        micOn = true
        media.onVoicePacket = { [weak self] packet in
            guard let self else { return }
            for e in self.voiceActive { e.channel?.sendVoice(packet) }
        }
        return nil
    }

    /// Accept the staff's request for voice.
    @discardableResult
    public func acceptVoice() async -> Bool {
        mediaError = nil
        let asked = voiceAsked
        if asked.isEmpty { return false }
        if let error = await mic() {
            for e in asked where remove(e, from: &voiceAsked) { e.channel?.declineVoice() }
            mediaError = error
            changed()
            return false
        }
        for e in asked {
            guard remove(e, from: &voiceAsked) else { continue }
            if e.channel?.acceptVoice() == true {
                voiceActive.append(e)
                e.channel?.mute(muted)
                notice("help.voice_started", ["name": e.staff])
            }
        }
        releaseMicIfIdle()
        changed()
        return !voiceActive.isEmpty
    }

    public func declineVoice() {
        if voiceAsked.isEmpty { return }
        for e in voiceAsked { e.channel?.declineVoice() }
        voiceAsked.removeAll()
        notice("help.voice_declined_you")
        releaseMicIfIdle()
        changed()
    }

    /// The person asks for voice: the microphone first, then a request on every secure channel.
    @discardableResult
    public func askVoice() async -> Bool {
        mediaError = nil
        let targets = entries.filter { $0.channel?.state == "secure" && !voiceActive.contains($0) && !voiceAsking.contains($0) }
        if targets.isEmpty || !caps.voice { return false }
        if let error = await mic() {
            mediaError = error
            changed()
            return false
        }
        for e in targets where e.channel?.requestVoice() == true { voiceAsking.append(e) }
        releaseMicIfIdle()
        changed()
        return !voiceAsking.isEmpty
    }

    public func mute(_ on: Bool) {
        muted = on
        for e in voiceActive { e.channel?.mute(on) }
        changed()
    }

    public func endVoice(quiet: Bool = false) {
        let any = !voiceActive.isEmpty || !voiceAsking.isEmpty || micOn
        var seen = Set<HelpEntry>()
        for e in voiceActive + voiceAsking where seen.insert(e).inserted { e.channel?.endVoice() }
        voiceActive.removeAll()
        voiceAsking.removeAll()
        releaseMic()
        if any && !quiet {
            notice("help.voice_ended")
            changed()
        }
    }

    private func releaseMicIfIdle() {
        if voiceActive.isEmpty && voiceAsking.isEmpty { releaseMic() }
    }

    private func releaseMic() {
        if !micOn { return }
        micOn = false
        media.onVoicePacket = nil
        media.stopMic()
    }

    // MARK: Full control (Android only; the iOS screens never offer it)

    @discardableResult
    public func allowControl() async throws -> HelpJSON? {
        mediaError = nil
        guard let r = request, let t = token else { return nil }
        do {
            let data = try await backend.controlCode(r, token: t, platform: platform)
            control = data
            controlJoined = false
            changed()
            return data
        } catch let e as HelpBackendError {
            if e.lower == "request_closed" { finish("closed") }
            throw e
        }
    }

    public func closeControl() {
        control = nil
        changed()
    }

    private func stopMedia() {
        stopScreen(quiet: true)
        for e in voiceAsked { e.channel?.declineVoice() }
        voiceAsked.removeAll()
        endVoice(quiet: true)
        screenAsk = nil
        controlBy = nil
    }

    /// Stops everything: polling, media and every channel. The conversation is not used again.
    public func dispose() {
        disposed = true
        pollTask?.cancel()
        typingTimer?.cancel()
        pointerTimer?.cancel()
        stopMedia()
        for c in entries { c.channel?.close() }
        channels.removeAll()
        channelOrder.removeAll()
    }
}
