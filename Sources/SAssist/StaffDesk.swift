// The staff member's list of help requests: polled every 5 s while it is shown, which also keeps
// the person counted as online for visitors.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

import Combine
import Foundation

public let staffDeskPollInterval: TimeInterval = 5

/// What the staff API says of the signed-in person and the server (`GET …/settings`).
public struct StaffSettings: Equatable {
    /// Remote help is set up on the server.
    public var ready: Bool

    /// The person answers every request of the client, and so assigns requests.
    public var helpsAll: Bool
    public var userId: Int

    /// The person's name as the conversation shows it.
    public var name: String

    /// The encrypted live channel can be opened (a relay and its key are configured).
    public var channelReady: Bool

    /// Full control of a visitor's device can be given on this server.
    public var controlAvailable: Bool

    public init(ready: Bool = false, helpsAll: Bool = false, userId: Int = 0, name: String = "", channelReady: Bool = false,
                controlAvailable: Bool = false) {
        self.ready = ready
        self.helpsAll = helpsAll
        self.userId = userId
        self.name = name
        self.channelReady = channelReady
        self.controlAvailable = controlAvailable
    }

    public init(json: HelpJSON) {
        self.init(
            ready: Values.isTrue(json["ready"]),
            helpsAll: Values.isTrue(json["helps_all"]),
            userId: Values.number(json["user_id"]).map { Int($0) } ?? 0,
            name: Values.text(json["name"]),
            channelReady: Values.isTrue(json["channel_ready"]),
            controlAvailable: Values.isTrue(json["control_available"])
        )
    }
}

/// One help request of the list.
public struct StaffRequest: Equatable, Identifiable {
    public var id: String

    /// "waiting" (nobody answered yet) or "active".
    public var status: String
    public var visitor: String

    /// "none" (typing only), "screen" or "control".
    public var level: String

    /// The visitor's SuperRemote app has joined: full control can be connected.
    public var controlReady: Bool
    public var customer: String?

    /// The website the request came from.
    public var origin: String?

    /// "website", "portal" or "app".
    public var source: String
    public var accountKind: String?
    public var account: String?
    public var openedAt: Date?
    public var waitingSeconds: Int?
    public var assignedTo: Int?
    public var assignedName: String?

    /// The names of the staff in the conversation.
    public var staff: [String]
    public var ticketId: Int?
    public var ticketNumber: String?
    public var visitorOnline: Bool

    public init(id: String, status: String = "waiting", visitor: String = "", level: String = "none", controlReady: Bool = false,
                customer: String? = nil, origin: String? = nil, source: String = "website", accountKind: String? = nil,
                account: String? = nil, openedAt: Date? = nil, waitingSeconds: Int? = nil, assignedTo: Int? = nil,
                assignedName: String? = nil, staff: [String] = [], ticketId: Int? = nil, ticketNumber: String? = nil,
                visitorOnline: Bool = false) {
        self.id = id
        self.status = status
        self.visitor = visitor
        self.level = level
        self.controlReady = controlReady
        self.customer = customer
        self.origin = origin
        self.source = source
        self.accountKind = accountKind
        self.account = account
        self.openedAt = openedAt
        self.waitingSeconds = waitingSeconds
        self.assignedTo = assignedTo
        self.assignedName = assignedName
        self.staff = staff
        self.ticketId = ticketId
        self.ticketNumber = ticketNumber
        self.visitorOnline = visitorOnline
    }

    public static func from(_ json: Any?) -> StaffRequest? {
        guard let m = json as? HelpJSON, let id = (m["id"] as? String) ?? (m["request"] as? String), !id.isEmpty else { return nil }
        func text(_ key: String) -> String? {
            let v = Values.text(m[key])
            return v.isEmpty ? nil : v
        }
        func int(_ key: String) -> Int? {
            Values.number(m[key]).map { Int($0) }
        }
        return StaffRequest(
            id: id,
            status: text("status") ?? "waiting",
            visitor: text("visitor") ?? text("visitor_name") ?? "",
            level: text("level") ?? "none",
            controlReady: Values.isTrue(m["control_ready"]),
            customer: text("customer"),
            origin: text("origin"),
            source: text("source") ?? "website",
            accountKind: text("account_kind"),
            account: text("account"),
            openedAt: Values.date(m["opened_at"]),
            waitingSeconds: int("waiting_seconds"),
            assignedTo: int("assigned_to"),
            assignedName: text("assigned_name"),
            staff: Values.list(m["staff"]).map { Values.text($0) }.filter { !$0.isEmpty },
            ticketId: int("ticket_id"),
            ticketNumber: text("ticket_number"),
            visitorOnline: Values.isTrue(m["visitor_online"])
        )
    }
}

/// The list of help requests; observe it to repaint.
@MainActor
public final class StaffDesk: ObservableObject {
    public let backend: StaffBackend
    public let pollInterval: TimeInterval

    /// A request that was not in the list before (not called for the first list).
    public var onNewRequest: ((StaffRequest) -> Void)?
    private let media: HelpMedia?
    private let view: StaffScreenView?
    private let makeCore: HelpCoreFactory?
    private let makeSocket: HelpSocketFactory?

    public private(set) var settings: StaffSettings?
    public private(set) var requests: [StaffRequest] = []

    /// How many staff are online for the client now.
    public private(set) var online = 0

    /// Whether the list was read at least once.
    public private(set) var loaded = false

    /// The last call's refusal (`not_allowed`, `help_not_ready`, `network`, …), or nil.
    public private(set) var error: HelpBackendError?
    public private(set) var running = false
    public private(set) var disposed = false
    private var polling = false
    private var timer: Task<Void, Never>?
    private var known: Set<String>?

    public init(
        backend: StaffBackend,
        pollInterval: TimeInterval = staffDeskPollInterval,
        onNewRequest: ((StaffRequest) -> Void)? = nil,
        media: HelpMedia? = nil,
        view: StaffScreenView? = nil,
        core: HelpCoreFactory? = nil,
        socket: HelpSocketFactory? = nil
    ) {
        self.backend = backend
        self.pollInterval = pollInterval
        self.onNewRequest = onNewRequest
        self.media = media
        self.view = view
        makeCore = core
        makeSocket = socket
    }

    /// Starts polling: the settings once, then the list every `pollInterval`.
    public func start() async {
        if running || disposed { return }
        running = true
        await refresh()
        schedule()
    }

    /// Stops polling (the list is not shown): the person no longer counts as online after a minute.
    public func stop() {
        running = false
        timer?.cancel()
        timer = nil
    }

    private func schedule() {
        timer?.cancel()
        if !running || disposed { return }
        let wait = pollInterval
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            await self.refresh()
            if !Task.isCancelled { self.schedule() }
        }
    }

    /// One read of the list now.
    public func refresh() async {
        if polling || disposed { return }
        polling = true
        do {
            if settings == nil { settings = StaffSettings(json: try await backend.settings()) }
            let data = try await backend.requests()
            let list = Values.list(data["requests"]).compactMap { StaffRequest.from($0) }
            let before = known
            requests = list
            online = Values.number(data["online"]).map { Int($0) } ?? 0
            known = Set(list.map(\.id))
            error = nil
            loaded = true
            if let before {
                for r in list where !before.contains(r.id) { onNewRequest?(r) }
            }
        } catch let e as HelpBackendError {
            error = e
        } catch {
            self.error = HelpBackendError("request_failed", message: "\(error)")
        }
        polling = false
        if !disposed { objectWillChange.send() }
    }

    /// The conversation of one request, with this desk's settings; the caller opens and disposes it.
    public func conversation(_ request: StaffRequest) -> StaffConversation {
        StaffConversation(backend: backend, request: request.id, visitor: request.visitor, settings: settings, media: media, view: view,
                          core: makeCore, socket: makeSocket)
    }

    /// Stops the poll for good. The desk is not used again.
    public func dispose() {
        disposed = true
        stop()
    }
}
