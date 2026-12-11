// The staff (answering) side's screens in an app: the list of help requests and one
// conversation with its files, the visitor's shared screen (drag and zoom, pointing and marks by
// touch), voice, assigning and full control.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

let staffGreen = Color(red: 0x19 / 255, green: 0x87 / 255, blue: 0x54 / 255)
let staffGrey = Color(red: 0x6C / 255, green: 0x75 / 255, blue: 0x7D / 255)

/// A coloured badge with white text.
struct StaffBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color))
    }
}

func staffStatusColor(_ status: String) -> Color {
    switch status {
    case "waiting": return helpOrange
    case "active": return staffGreen
    default: return staffGrey
    }
}

func staffStatusText(_ s: HelpStrings, _ status: String) -> String {
    switch status {
    case "waiting": return s.t("staff.status_waiting")
    case "active": return s.t("staff.status_active")
    case "message": return s.t("staff.status_message")
    default: return s.t("staff.status_closed")
    }
}

/// The words for a refusal of the staff API.
func staffErrorText(_ s: HelpStrings, _ error: Error?) -> String {
    switch (error as? HelpBackendError)?.lower ?? "" {
    case "help_not_ready": return s.t("staff.not_ready")
    case "not_allowed": return s.t("staff.error_not_allowed")
    case "request_closed": return s.t("staff.error_request_closed")
    case "invalid_assignee": return s.t("staff.error_invalid_assignee")
    case "control_unavailable": return s.t("staff.error_control_unavailable")
    case "device_not_claimed": return s.t("staff.error_device_not_claimed")
    case "help_request_not_found": return s.t("staff.error_not_available")
    default: return s.t("staff.error_failed")
    }
}

func staffTime(_ locale: Locale, _ at: Date) -> String {
    let f = DateFormatter()
    f.locale = locale
    f.setLocalizedDateFormatFromTemplate(Calendar.current.isDateInToday(at) ? "Hm" : "MMMdHm")
    return f.string(from: at)
}

func staffSize(_ bytes: Int) -> String {
    if bytes >= 1024 * 1024 { return String(format: "%.1f MB", Double(bytes) / (1024 * 1024)) }
    if bytes >= 1024 { return String(format: "%.0f KB", Double(bytes) / 1024) }
    return "\(bytes) B"
}

/// The list of help requests. While it is shown the list is polled, which keeps a staff member
/// who answers every request counted as online. Put it in a navigation view
/// (`SAssistStaffViewController` does).
public struct StaffDeskView: View {
    @ObservedObject var desk: StaffDesk
    let title: String?
    let filesAllowed: Bool
    let pickFile: (() async -> HelpPickedFile?)?
    let onControl: ((HelpJSON) async -> Void)?
    let openURL: ((URL) -> Void)?
    let onOpen: ((StaffRequest) -> Void)?

    @Environment(\.locale) private var locale
    @State private var opened: StaffConversation?
    @State private var showing = false

    /// - Parameters:
    ///   - title: the screen's title; "Remote help" in the app's language otherwise.
    ///   - filesAllowed: whether the person may send files in a conversation (the system's file picker).
    ///   - pickFile: the app's own file picker instead of the system's.
    ///   - onControl: connects to the visitor's device with the help grant (the app's own
    ///     SuperRemote session); none hides Connect.
    ///   - openURL: opens a link outside the app (a file of a conversation); the system's otherwise.
    ///   - onOpen: opens one request in the app's own way; none pushes `StaffConversationView`.
    public init(desk: StaffDesk, title: String? = nil, filesAllowed: Bool = true, pickFile: (() async -> HelpPickedFile?)? = nil,
                onControl: ((HelpJSON) async -> Void)? = nil, openURL: ((URL) -> Void)? = nil, onOpen: ((StaffRequest) -> Void)? = nil) {
        self.desk = desk
        self.title = title
        self.filesAllowed = filesAllowed
        self.pickFile = pickFile
        self.onControl = onControl
        self.openURL = openURL
        self.onOpen = onOpen
    }

    private var d: StaffDesk { desk }
    private var s: HelpStrings { HelpStrings(locale: locale) }

    public var body: some View {
        VStack(spacing: 0) {
            if d.loaded {
                HStack(spacing: 8) {
                    if d.settings?.helpsAll == true { StaffBadge(text: s.t("staff.you_online"), color: staffGreen) }
                    Text(s.t("staff.online_count", ["count": "\(d.online)"])).font(.footnote).foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 4)
                if let error = d.error {
                    HStack {
                        Text(staffErrorText(s, error)).font(.footnote).foregroundColor(.red)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                }
            }
            content
            NavigationLink(isActive: $showing) {
                if let opened {
                    StaffConversationView(conversation: opened, filesAllowed: filesAllowed, pickFile: pickFile, onControl: onControl,
                                          openURL: openURL)
                }
            } label: {
                EmptyView()
            }
            .hidden()
        }
        .navigationTitle(title ?? s.t("staff.title"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { Task { await d.start() } }
        // The list is polled while its conversation is shown too: the person stays online.
        .onDisappear { if !showing { d.stop() } }
        .onChange(of: showing) { now in
            if !now, let done = opened {
                opened = nil
                done.dispose()
                Task { await d.refresh() }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if !d.loaded && d.error == nil {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !d.loaded || d.settings?.ready == false {
            message(d.settings?.ready == false ? s.t("staff.not_ready") : staffErrorText(s, d.error))
        } else if d.requests.isEmpty {
            message(s.t("staff.empty"))
        } else {
            List(d.requests) { r in
                Button { open(r) } label: { row(r) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("staff-request-\(r.id)")
            }
            .listStyle(.plain)
            .refreshable { await d.refresh() }
        }
    }

    /// A message in place of the list; pulled down, the list is read again.
    private func message(_ text: String) -> some View {
        GeometryReader { box in
            ScrollView {
                Text(text).multilineTextAlignment(.center).padding(24)
                    .frame(maxWidth: .infinity, minHeight: box.size.height)
            }
            .refreshable { await d.refresh() }
        }
    }

    private func open(_ r: StaffRequest) {
        if let onOpen {
            onOpen(r)
            return
        }
        opened = d.conversation(r)
        showing = true
    }

    private func row(_ r: StaffRequest) -> some View {
        let source: String
        switch r.source {
        case "portal": source = s.t("staff.source_portal")
        case "app": source = s.t("staff.source_app")
        default: source = r.origin ?? s.t("staff.source_website")
        }
        var lines = [([source] + (r.openedAt.map { [staffTime(locale, $0)] } ?? [])).joined(separator: " · ")]
        if !r.staff.isEmpty { lines.append("\(s.t("staff.col_staff")): \(r.staff.joined(separator: ", "))") }
        if let assigned = r.assignedName { lines.append("\(s.t("staff.col_assigned")): \(assigned)") }
        return HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(r.visitor.isEmpty ? s.t("staff.visitor") : r.visitor).lineLimit(1)
                    if r.visitorOnline {
                        Circle().fill(staffGreen).frame(width: 10, height: 10).accessibilityLabel(s.t("staff.visitor_online"))
                    }
                }
                Text(lines.joined(separator: "\n")).font(.footnote).foregroundColor(.secondary)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                StaffBadge(text: staffStatusText(s, r.status), color: staffStatusColor(r.status))
                if r.level != "none" {
                    Text(s.t(r.level == "control" ? "staff.level_control" : "staff.level_screen")).font(.caption2).foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// One help request's conversation for the staff member. It opens the conversation when it is
/// not open yet; whoever made the conversation disposes it.
public struct StaffConversationView: View {
    @ObservedObject var conversation: StaffConversation
    let title: String?
    let filesAllowed: Bool
    let pickFile: (() async -> HelpPickedFile?)?
    let onControl: ((HelpJSON) async -> Void)?
    let openURL: ((URL) -> Void)?

    enum Sheet: String, Identifiable {
        case files, details, control, assign
        var id: String { rawValue }
    }

    @Environment(\.locale) private var locale
    @Environment(\.openURL) private var systemOpenURL
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var openError: Error?
    @State private var error: String?
    @State private var busy = false
    @State private var tool = "point"
    @State private var sheet: Sheet?
    @State private var confirmLeave = false
    @State private var full = false
    @State private var importing = false
    @State private var saved = false

    /// - Parameters:
    ///   - title: the screen's title; "Help for (the visitor)" in the app's language otherwise.
    ///   - filesAllowed: whether the person may send files (the system's file picker).
    ///   - pickFile: the app's own file picker instead of the system's.
    ///   - onControl: connects to the visitor's device with the help grant (the app's own
    ///     SuperRemote session); none hides Connect.
    ///   - openURL: opens a link outside the app (a file of the conversation); the system's otherwise.
    public init(conversation: StaffConversation, title: String? = nil, filesAllowed: Bool = true,
                pickFile: (() async -> HelpPickedFile?)? = nil, onControl: ((HelpJSON) async -> Void)? = nil,
                openURL: ((URL) -> Void)? = nil) {
        self.conversation = conversation
        self.title = title
        self.filesAllowed = filesAllowed
        self.pickFile = pickFile
        self.onControl = onControl
        self.openURL = openURL
    }

    private var c: StaffConversation { conversation }
    private var s: HelpStrings { HelpStrings(locale: locale) }
    private var visitorName: String { c.visitor.isEmpty ? s.t("staff.visitor") : c.visitor }

    public var body: some View {
        content
            .navigationTitle(title ?? s.t("staff.conversation_with", ["name": visitorName]))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if c.phase != "idle" { menu }
                }
            }
            .alert(s.t("staff.leave_confirm"), isPresented: $confirmLeave) {
                // Confirm first, cancel second.
                Button(s.t("staff.leave"), role: .destructive) {
                    Task {
                        await c.leave()
                        dismiss()
                    }
                }
                Button(s.t("staff.cancel")) {}
            }
            .sheet(item: $sheet) { which in
                NavigationView { sheetBody(which) }.navigationViewStyle(.stack)
            }
            .fullScreenCover(isPresented: Binding(get: { full && c.screenState == "on" }, set: { full = $0 })) {
                StaffScreenFull(conversation: c, tool: $tool)
            }
            .onChange(of: c.screenState) { now in if now != "on" { full = false } }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
                if case .success(let url) = result, let picked = HelpView.copyPicked(url) {
                    Task { await c.sendFile(path: picked.path, name: picked.name, size: picked.size) }
                }
            }
            .task {
                guard c.phase == "idle" else { return }
                do {
                    try await c.open()
                } catch {
                    openError = error
                }
            }
    }

    @ViewBuilder private var content: some View {
        if c.phase == "idle" {
            if let openError {
                Text(staffErrorText(s, openError)).multilineTextAlignment(.center).padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            conversationBody
        }
    }

    private func open(_ url: URL) {
        if let openURL { openURL(url) } else { systemOpenURL(url) }
    }

    private func run(_ action: @escaping () async throws -> Void, done: (() -> Void)? = nil) {
        if busy { return }
        busy = true
        error = nil
        Task {
            do {
                try await action()
                done?()
            } catch {
                self.error = staffErrorText(s, error)
            }
            busy = false
        }
    }

    // MARK: Menu, details, files, assigning, leaving

    private var menu: some View {
        let live = c.isOpen && c.secure
        return Menu {
            if live && c.screenState != "on" && c.screenState != "unsupported" {
                Button { c.askScreen() } label: { Label(s.t("staff.screen_ask"), systemImage: "rectangle.on.rectangle") }
            }
            if live && c.caps.voice && !c.voiceLive && c.voiceState != "asking" && c.voiceState != "asked" {
                Button { Task { await c.askVoice() } } label: { Label(s.t("staff.voice_ask"), systemImage: "phone") }
            }
            if c.isOpen && c.controlOffered {
                Button { sheet = .control } label: { Label(s.t("staff.control"), systemImage: "iphone.and.arrow.forward") }
            }
            Button { sheet = .files } label: { Label(s.t("staff.files"), systemImage: "folder") }
            Button { sheet = .details } label: { Label(s.t("staff.details"), systemImage: "info.circle") }
            if c.isOpen && c.helpsAll {
                Button { sheet = .assign } label: { Label(s.t("staff.assign"), systemImage: "person.badge.plus") }
            }
            if c.isOpen {
                Button(role: .destructive) { confirmLeave = true } label: {
                    Label(s.t("staff.leave"), systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle").accessibilityLabel(s.t("app.options"))
        }
        .accessibilityIdentifier("staff-menu")
    }

    private var deviceName: String {
        guard let d = c.device else { return "" }
        let platform = Values.text(d["platform"])
        return Values.text(d["remote_id"]) + (platform.isEmpty ? "" : " (\(platform))")
    }

    private func connect() {
        run {
            let grant = try await c.connectControl()
            await onControl?(grant)
        }
    }

    @ViewBuilder private func sheetBody(_ which: Sheet) -> some View {
        switch which {
        case .files:
            List {
                if c.files.isEmpty { Text("—").foregroundColor(.secondary) }
                ForEach(Array(c.files.enumerated()), id: \.offset) { _, f in
                    let url = c.link(of: f.url)
                    Button { if let url { open(url) } } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "doc")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.name)
                                if f.size > 0 { Text(staffSize(f.size)).font(.caption).foregroundColor(.secondary) }
                            }
                        }
                    }
                    .disabled(url == nil)
                }
            }
            .sheetChrome(s.t("staff.files"), s) { sheet = nil }
        case .details:
            List {
                detail(s.t("staff.col_request")) { Text(c.request).textSelection(.enabled) }
                detail(s.t("staff.visitor")) {
                    HStack(spacing: 8) {
                        Text(c.visitor)
                        if c.visitorOnline { StaffBadge(text: s.t("staff.visitor_online"), color: staffGreen) }
                    }
                }
                detail(s.t("staff.col_staff")) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(c.staff.enumerated()), id: \.offset) { _, p in
                            HStack(spacing: 4) {
                                Circle().fill(p.online ? staffGreen : staffGrey).frame(width: 10, height: 10)
                                Text(p.me ? "\(p.name) (\(s.t("staff.me")))" : p.name)
                            }
                        }
                    }
                }
                detail(s.t("staff.col_assigned")) { Text(c.assignedName ?? s.t("staff.nobody")) }
            }
            .sheetChrome(s.t("staff.details"), s) { sheet = nil }
        case .control:
            VStack(alignment: .leading, spacing: 12) {
                Text(c.device == nil ? s.t("staff.control_waiting") : s.t("staff.control_joined", ["device": deviceName]))
                if c.device != nil && onControl != nil {
                    Button {
                        sheet = nil
                        connect()
                    } label: {
                        Label(s.t("staff.control_connect"), systemImage: "power")
                    }
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .sheetChrome(s.t("staff.control"), s) { sheet = nil }
        case .assign:
            StaffAssignView(conversation: c) { picked in
                sheet = nil
                if let picked {
                    run({ try await c.assign(picked.id) }, done: {
                        saved = true
                        Task {
                            try? await Task.sleep(nanoseconds: 3_000_000_000)
                            saved = false
                        }
                    })
                }
            }
        }
    }

    private func detail<V: View>(_ label: String, @ViewBuilder value: () -> V) -> some View {
        HStack(alignment: .top) {
            Text(label).font(.footnote).foregroundColor(.secondary).frame(width: 110, alignment: .leading)
            value()
        }
    }

    // MARK: The conversation

    private var conversationBody: some View {
        let channel: String
        switch c.channelState {
        case "secure": channel = s.t("staff.channel_secure")
        case "closed": channel = s.t("staff.channel_closed")
        case "unavailable": channel = s.t("staff.channel_unavailable")
        default: channel = s.t("staff.channel_connecting")
        }
        return GeometryReader { box in
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    StaffBadge(text: staffStatusText(s, c.status), color: staffStatusColor(c.status))
                    if c.isOpen {
                        if c.secure { Image(systemName: "lock").font(.footnote).foregroundColor(.accentColor) }
                        Text(channel).font(.footnote).foregroundColor(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if c.visitorOnline { StaffBadge(text: s.t("staff.visitor_online"), color: staffGreen) }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 4)
                banners
                if c.isOpen && c.screenState == "on" {
                    VStack(spacing: 4) {
                        StaffScreenTools(conversation: c, tool: $tool) {
                            Button { full = true } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right").accessibilityLabel(s.t("staff.screen_full"))
                            }
                            .accessibilityIdentifier("staff-screen-full")
                        }
                        ZStack {
                            Color.black
                            // The picture's layer is shown in one place at a time.
                            if !full { StaffScreenPicture(conversation: c, tool: tool) }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .frame(height: min(max(box.size.height * 0.45, 160), 520))
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(c.messages) { m in line(m).id(m.id) }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                    .onChange(of: c.messages.count) { _ in
                        if let last = c.messages.last {
                            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }
                if c.visitorTyping || c.visitorLeft {
                    HStack {
                        Text(s.t(c.visitorTyping ? "staff.visitor_typing" : "staff.visitor_left")).font(.footnote).foregroundColor(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                }
                if c.isOpen {
                    composer
                } else {
                    Text(s.t("staff.ended_hint")).font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.center).padding(16)
                }
            }
        }
    }

    private func card<Buttons: View>(_ text: String, note: String? = nil, color: Color? = nil,
                                     @ViewBuilder buttons: () -> Buttons) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text).foregroundColor(color ?? .primary)
            if let note { Text(note).font(.footnote).foregroundColor(.secondary) }
            HStack(spacing: 8) { buttons() }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(UIColor.secondarySystemBackground)))
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    @ViewBuilder private var banners: some View {
        if c.isOpen {
            switch c.screenState {
            case "asked":
                card("\(s.t("staff.screen")): \(s.t("staff.screen_state_asked"))") {}
            case "declined":
                card("\(s.t("staff.screen")): \(s.t("staff.screen_state_declined"))", color: helpOrange) {}
            default:
                EmptyView()
            }
            switch c.voiceState {
            case "asked":
                card(s.t("staff.voice_state_asked"), note: s.t("staff.voice_hint")) {
                    Button(s.t("help.voice_accept")) { Task { await c.acceptVoice() } }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("staff-voice-accept")
                    Button(s.t("help.decline")) { c.declineVoice() }.buttonStyle(.bordered)
                }
            case "asking":
                card("\(s.t("staff.voice")): \(s.t("staff.voice_state_asking"))") {
                    Button(s.t("staff.cancel")) { c.endVoice() }.buttonStyle(.bordered)
                }
            case "on", "muted", "peer_muted":
                card("\(s.t("staff.voice")): \(s.t("staff.voice_state_\(c.voiceState)"))") {
                    Button { c.mute(!c.muted) } label: {
                        Label(s.t(c.muted ? "help.voice_unmute" : "help.voice_mute"), systemImage: c.muted ? "mic.slash" : "mic")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("staff-voice-mute")
                    Button(s.t("help.voice_end")) { c.endVoice() }.buttonStyle(.bordered)
                }
            case "declined", "mic_denied", "mic_missing", "mic_failed":
                card("\(s.t("staff.voice")): \(s.t("staff.voice_state_\(c.voiceState)"))", color: helpOrange) {}
            default:
                EmptyView()
            }
            if c.controlOffered && c.device != nil {
                card(s.t("staff.control_joined", ["device": deviceName])) {
                    if onControl != nil {
                        Button { connect() } label: { Label(s.t("staff.control_connect"), systemImage: "power") }
                            .buttonStyle(.borderedProminent)
                            .disabled(busy)
                            .accessibilityIdentifier("staff-control-connect")
                    }
                }
            }
            if saved {
                HStack {
                    Text(s.t("staff.saved")).font(.footnote).foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }
            if let error {
                HStack {
                    Text(error).font(.footnote).foregroundColor(.red)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder private func line(_ m: HelpMessage) -> some View {
        if m.kind == "notice" {
            Text(s.t(m.key ?? "", m.params))
                .font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity).padding(.vertical, 6)
        } else {
            let mine = m.author == "me"
            let who = mine ? s.t("staff.me") : (m.name.isEmpty && m.author == "visitor" ? s.t("staff.visitor") : m.name)
            HStack {
                if mine { Spacer(minLength: 48) }
                VStack(alignment: mine ? .trailing : .leading, spacing: 2) {
                    if !who.isEmpty {
                        Text("\(who) · \(staffTime(locale, m.at))").font(.caption2).foregroundColor(.secondary)
                            .padding(.horizontal, 4).padding(.top, 6)
                    }
                    bubble(m)
                    foot(m)
                }
                if !mine { Spacer(minLength: 48) }
            }
        }
    }

    @ViewBuilder private func bubble(_ m: HelpMessage) -> some View {
        let fill = m.author == "me" ? Color.accentColor.opacity(0.18)
            : m.author == "staff" ? staffGreen.opacity(0.14) : Color(UIColor.secondarySystemBackground)
        Group {
            if m.kind == "file", let f = m.file {
                let url = c.link(of: f.url)
                Button { if let url { open(url) } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc")
                        Text(f.name).underline(url != nil)
                        if f.size > 0 { Text(staffSize(f.size)).font(.caption).foregroundColor(.secondary) }
                    }
                }
                .buttonStyle(.plain)
                .disabled(url == nil)
            } else {
                Text(m.text).textSelection(.enabled)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12).fill(fill))
    }

    @ViewBuilder private func foot(_ m: HelpMessage) -> some View {
        if m.state == "sending" {
            Text(s.t(m.kind == "file" ? "help.file_sending" : "help.sending")).font(.caption).foregroundColor(.secondary)
        } else if m.state == "failed" {
            Text(s.t(m.tooLarge ? "help.file_too_large" : m.kind == "file" ? "help.file_failed" : "help.not_sent"))
                .font(.caption).foregroundColor(.red)
            if !m.tooLarge {
                Button(s.t("help.resend")) { Task { await c.resend(m.id) } }.font(.caption)
            }
        }
    }

    private var composer: some View {
        HStack(spacing: 8) {
            if filesAllowed || pickFile != nil {
                Button {
                    if let pickFile {
                        Task {
                            if let f = await pickFile() { await c.sendFile(path: f.path, name: f.name, size: f.size) }
                        }
                    } else {
                        importing = true
                    }
                } label: {
                    Image(systemName: "paperclip").accessibilityLabel(s.t("help.attach"))
                }
                .accessibilityIdentifier("staff-attach")
            }
            TextField(s.t("staff.type_here"), text: $text)
                .textFieldStyle(.roundedBorder)
                .onChange(of: text) { v in
                    if v.count > 4000 { text = String(v.prefix(4000)) }
                    if !v.isEmpty { c.typing() }
                }
                .onSubmit(sendText)
                .accessibilityIdentifier("staff-text")
            Button(action: sendText) {
                Image(systemName: "paperplane.fill").accessibilityLabel(s.t("help.send"))
            }
            .accessibilityIdentifier("staff-send")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    private func sendText() {
        let value = text
        text = ""
        Task { await c.send(value) }
    }
}

private extension View {
    /// A sheet's title and its close button.
    func sheetChrome(_ title: String, _ s: HelpStrings, close: @escaping () -> Void) -> some View {
        navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: close) { Image(systemName: "xmark").accessibilityLabel(s.t("help.close_panel")) }
                }
            }
    }
}

/// The people a request can be assigned to; answers the choice on Save (a nil id: nobody) and
/// nil on Cancel.
struct StaffAssignView: View {
    struct Choice {
        let id: Int?
    }

    let conversation: StaffConversation
    let done: (Choice?) -> Void
    @Environment(\.locale) private var locale
    @State private var candidates: [HelpJSON]?
    @State private var failed: Error?
    @State private var picked: Int?

    var body: some View {
        let s = HelpStrings(locale: locale)
        VStack(spacing: 0) {
            if let failed {
                Text(staffErrorText(s, failed)).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let candidates {
                List {
                    option(nil, s.t("staff.nobody"))
                    ForEach(Array(candidates.enumerated()), id: \.offset) { _, p in
                        if let id = Values.number(p["id"]).map({ Int($0) }) {
                            option(id, Values.text(p["name"]) + (Values.isTrue(p["contractor"]) ? " (\(s.t("staff.contractor")))" : ""))
                        }
                    }
                }
                .listStyle(.plain)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            // Confirm first, cancel second.
            HStack(spacing: 12) {
                Button(s.t("staff.save")) { done(Choice(id: picked)) }
                    .buttonStyle(.borderedProminent)
                    .disabled(candidates == nil)
                    .accessibilityIdentifier("staff-assign-save")
                Button(s.t("staff.cancel")) { done(nil) }.buttonStyle(.bordered)
                Spacer()
            }
            .padding(16)
        }
        .navigationTitle(s.t("staff.assign_title"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            picked = conversation.assignedTo
            do {
                candidates = try await conversation.candidates()
            } catch {
                failed = error
            }
        }
    }

    private func option(_ id: Int?, _ label: String) -> some View {
        Button { picked = id } label: {
            HStack(spacing: 8) {
                Image(systemName: picked == id ? "largecircle.fill.circle" : "circle")
                Text(label).foregroundColor(.primary)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The tools over the shared picture and who points.
struct StaffScreenTools<Trailing: View>: View {
    @ObservedObject var conversation: StaffConversation
    @Binding var tool: String
    @ViewBuilder let trailing: () -> Trailing
    @Environment(\.locale) private var locale

    var body: some View {
        let s = HelpStrings(locale: locale)
        let c = conversation
        let pointing = c.pointerMe ? s.t("staff.pointer_me") : c.pointerBy.map { s.t("staff.pointer_by", ["name": $0]) } ?? ""
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        chip("move", "arrow.up.and.down.and.arrow.left.and.right", s.t("staff.tool_move"))
                        chip("point", "hand.point.up.left", s.t("staff.tool_point"))
                        chip("circle", "circle", s.t("staff.tool_circle"))
                        chip("arrow", "arrow.down.right", s.t("staff.tool_arrow"))
                    }
                }
                trailing()
            }
            if !pointing.isEmpty || (c.pointerBy != nil && !c.pointerMe) {
                HStack {
                    Text(pointing).font(.footnote).foregroundColor(.secondary)
                    Spacer()
                    if c.pointerBy != nil && !c.pointerMe {
                        Button(s.t("staff.pointer_take")) { c.takePointer() }
                            .font(.footnote)
                            .accessibilityIdentifier("staff-pointer-take")
                    }
                }
            }
        }
    }

    private func chip(_ value: String, _ icon: String, _ label: String) -> some View {
        let selected = tool == value
        return Button { tool = value } label: {
            Label(label, systemImage: icon)
                .font(.footnote)
                .foregroundColor(selected ? .white : .primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(selected ? Color.accentColor : Color(UIColor.secondarySystemBackground)))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("staff-tool-\(value)")
    }
}

/// The shared picture on the whole screen; it is closed when the sharing stops.
struct StaffScreenFull: View {
    @ObservedObject var conversation: StaffConversation
    @Binding var tool: String
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let s = HelpStrings(locale: locale)
        NavigationView {
            VStack(spacing: 0) {
                StaffScreenTools(conversation: conversation, tool: $tool) { EmptyView() }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                ZStack {
                    Color.black
                    StaffScreenPicture(conversation: conversation, tool: tool)
                }
                Text(s.t("staff.screen_hint_touch")).font(.footnote).foregroundColor(.secondary).padding(12)
            }
            .navigationTitle(s.t("staff.screen"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { dismiss() } label: {
                        Image(systemName: "arrow.down.right.and.arrow.up.left").accessibilityLabel(s.t("staff.screen_full_exit"))
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
#endif
