// The help conversation's screen: start (or leave a message when nobody can answer), the
// conversation with files, voice and this app's screens. Full control is Android-only, so these
// screens never offer it.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

/// A file the person picked: its local path, name and size in bytes.
public struct HelpPickedFile {
    public var path: String
    public var name: String
    public var size: Int

    public init(path: String, name: String, size: Int) {
        self.path = path
        self.name = name
        self.size = size
    }
}

let helpOrange = Color(red: 0xFD / 255, green: 0x7E / 255, blue: 0x14 / 255)

/// The conversation's screen. Put it in a navigation view (`SAssistViewController` does).
public struct HelpView: View {
    @ObservedObject var conversation: HelpConversation
    let title: String?
    let filesAllowed: Bool
    let pickFile: (() async -> HelpPickedFile?)?
    let openURL: ((URL) -> Void)?

    @Environment(\.locale) private var locale
    @Environment(\.openURL) private var systemOpenURL
    @State private var loaded = false
    @State private var loadError: String?
    @State private var text = ""
    @State private var contact = ""
    @State private var busy = false
    @State private var error: String?
    @State private var leftDone: String?
    @State private var confirmEnd = false
    @State private var importing = false

    /// - Parameters:
    ///   - title: the screen's title; "Live support" in the app's language otherwise.
    ///   - filesAllowed: whether the person may send files (the system's file picker).
    ///   - pickFile: the app's own file picker instead of the system's.
    ///   - openURL: opens a link outside the app (a file of the conversation); the system's otherwise.
    public init(conversation: HelpConversation, title: String? = nil, filesAllowed: Bool = true,
                pickFile: (() async -> HelpPickedFile?)? = nil, openURL: ((URL) -> Void)? = nil) {
        self.conversation = conversation
        self.title = title
        self.filesAllowed = filesAllowed
        self.pickFile = pickFile
        self.openURL = openURL
    }

    private var c: HelpConversation { conversation }
    private var s: HelpStrings { HelpStrings(locale: locale) }

    public var body: some View {
        content
            .navigationTitle(title ?? s.t("app.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if c.phase == "open" { menu }
                }
            }
            .alert(s.t("help.end_confirm"), isPresented: $confirmEnd) {
                // Confirm first, cancel second.
                Button(s.t("help.end"), role: .destructive) { Task { await c.end() } }
                Button(s.t("help.voice_cancel")) {}
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
                if case .success(let url) = result, let picked = HelpView.copyPicked(url) {
                    Task { await c.sendFile(path: picked.path, name: picked.name, size: picked.size) }
                }
            }
            .task {
                if !loaded && c.phase == "idle" { await load() }
                loaded = true
            }
    }

    @ViewBuilder private var content: some View {
        switch c.phase {
        case "open": open
        case "ended": ended
        default:
            if !loaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError {
                centered(loadError)
            } else if c.available {
                start
            } else {
                leave
            }
        }
    }

    private func load() async {
        loadError = nil
        do {
            try await c.load()
        } catch let e as HelpBackendError {
            loadError = e.message.isEmpty ? e.code : e.message
        } catch {
            loadError = "\(error)"
        }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        if busy { return }
        busy = true
        error = nil
        Task {
            do {
                try await action()
            } catch let e as HelpBackendError {
                error = e.message.isEmpty ? e.code : e.message
            } catch {
                self.error = "\(error)"
            }
            busy = false
        }
    }

    private func open(_ url: URL) {
        if let openURL { openURL(url) } else { systemOpenURL(url) }
    }

    private func centered(_ text: String) -> some View {
        Text(text).multilineTextAlignment(.center).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var errorLine: some View {
        if let error { Text(error).foregroundColor(.red).font(.footnote) }
    }

    private func field(_ label: String, _ value: Binding<String>, lines: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.footnote).foregroundColor(.secondary)
            if lines {
                TextEditor(text: value)
                    .frame(minHeight: 96, maxHeight: 160)
                    .padding(4)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.4)))
                    .onChange(of: value.wrappedValue) { v in if v.count > 4000 { value.wrappedValue = String(v.prefix(4000)) } }
            } else {
                TextField("", text: value).textFieldStyle(.roundedBorder)
            }
        }
    }

    // MARK: Before a request

    private var start: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(s.t("help.intro"))
                field(s.t("help.message"), $text, lines: true).accessibilityIdentifier("help-start-message")
                Button {
                    run {
                        do {
                            try await c.start(message: text)
                            text = ""
                        } catch let e as HelpBackendError where e.lower == "help_unavailable" {
                            // Nobody may answer any more: the person leaves a message instead.
                            var a = c.availabilityData ?? [:]
                            a["available"] = false
                            c.availabilityData = a
                            c.objectWillChange.send()
                        }
                    }
                } label: {
                    Text(s.t("help.start")).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
                .accessibilityIdentifier("help-start")
                errorLine
            }
            .padding(16)
        }
    }

    private var hours: String? {
        guard let h = c.availabilityData?["hours"] as? HelpJSON, let from = h["from"] as? String, let to = h["to"] as? String else {
            return nil
        }
        let days = Values.list(h["days"]).compactMap { Values.number($0).map(Int.init) }
        let f = DateFormatter()
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("EEE")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        f.timeZone = calendar.timeZone
        // 2024-01-01 is a Monday: day 1 is Monday … 7 Sunday.
        let names = days.compactMap { d in calendar.date(from: DateComponents(year: 2024, month: 1, day: d)).map(f.string) }
        return s.t("help.hours", ["days": names.joined(separator: ", "), "from": from, "to": to,
                                  "timezone": Values.text(h["timezone"])])
    }

    private var leave: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(s.t("help.offline_hint"))
                if let hours { Text(hours).font(.footnote).foregroundColor(.secondary) }
                if let leftDone {
                    Text(leftDone).padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(UIColor.secondarySystemBackground)))
                } else {
                    field(s.t("help.message"), $text, lines: true).accessibilityIdentifier("help-leave-text")
                    field(s.t("help.contact"), $contact, lines: false).accessibilityIdentifier("help-leave-contact")
                    Text(s.t("app.contact_hint")).font(.footnote).foregroundColor(.secondary)
                    Button {
                        run {
                            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if value.isEmpty { return }
                            let who = contact.trimmingCharacters(in: .whitespacesAndNewlines)
                            try await c.leaveMessage(value, contact: who.isEmpty ? nil : who)
                            leftDone = who.isEmpty ? s.t("app.leave_done_account") : s.t("help.leave_done", ["contact": who])
                            text = ""
                        }
                    } label: {
                        Text(s.t("help.leave_submit")).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                    .accessibilityIdentifier("help-leave")
                    errorLine
                }
            }
            .padding(16)
        }
    }

    // MARK: The conversation

    private var menu: some View {
        Menu {
            if c.caps.voice && c.secure && !c.voiceOn && !c.isVoiceAsking {
                Button { Task { await c.askVoice() } } label: { Label(s.t("help.voice_ask"), systemImage: "phone") }
            }
            if c.caps.screen && c.secure && !c.sharing {
                Button { Task { await c.shareScreen() } } label: {
                    Label(s.t("help.screen_share"), systemImage: "rectangle.on.rectangle")
                }
            }
            if c.sharing {
                Button { c.stopScreen() } label: { Label(s.t("help.screen_stop"), systemImage: "rectangle.slash") }
            }
            Button(role: .destructive) { confirmEnd = true } label: { Label(s.t("help.end"), systemImage: "phone.down") }
        } label: {
            Image(systemName: "ellipsis.circle").accessibilityLabel(s.t("app.options"))
        }
        .accessibilityIdentifier("help-menu")
    }

    private var open: some View {
        VStack(spacing: 0) {
            Group {
                if c.secure {
                    HStack(spacing: 6) {
                        Image(systemName: "lock").foregroundColor(.accentColor)
                        Text(s.t("help.secure"))
                        Spacer()
                    }
                } else {
                    HStack {
                        Text(c.staff.isEmpty ? s.t("help.waiting") : s.t("help.connecting"))
                        Spacer()
                    }
                }
            }
            .font(.footnote)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            banners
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
            if let typing = c.typingName {
                HStack {
                    Text(s.t("help.typing", ["name": typing])).font(.footnote).foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
            }
            composer
        }
    }

    private func card<Buttons: View>(_ text: String, note: String? = nil, @ViewBuilder buttons: () -> Buttons) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text)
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
        if let ask = c.screenAsk {
            card(s.t("help.screen_asked", ["name": ask]), note: s.t(c.caps.wholeScreen ? "app.screen_choose" : "app.screen_choose_app")) {
                Button(s.t("help.screen_share")) { Task { await c.shareScreen() } }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("help-screen-share")
                Button(s.t("help.decline")) { c.declineScreen() }.buttonStyle(.bordered)
            }
        }
        if !c.voiceAskedBy.isEmpty {
            card(s.t("help.voice_asked", ["name": c.voiceAskedBy.joined(separator: ", ")])) {
                Button(s.t("help.voice_accept")) { Task { await c.acceptVoice() } }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("help-voice-accept")
                Button(s.t("help.decline")) { c.declineVoice() }.buttonStyle(.bordered)
            }
        }
        if c.isVoiceAsking {
            card(s.t("help.voice_asking")) {
                Button(s.t("help.voice_cancel")) { c.endVoice() }.buttonStyle(.bordered)
            }
        }
        if c.voiceOn {
            card(s.t("help.voice_on", ["name": c.voiceActiveWith.joined(separator: ", ")]),
                 note: c.muted ? s.t("help.voice_muted") : nil) {
                Button { c.mute(!c.muted) } label: {
                    Label(s.t(c.muted ? "help.voice_unmute" : "help.voice_mute"), systemImage: c.muted ? "mic.slash" : "mic")
                }
                .buttonStyle(.bordered)
                Button(s.t("help.voice_end")) { c.endVoice() }.buttonStyle(.bordered)
            }
        }
        if c.sharing {
            card(s.t("help.screen_sharing"), note: c.controlBy.map { s.t("help.pointing", ["name": $0]) }) {
                Button(s.t("help.screen_stop")) { c.stopScreen() }
                    .buttonStyle(.bordered).accessibilityIdentifier("help-screen-stop")
            }
        }
        if let mediaError = c.mediaError {
            Text(s.t(mediaError)).foregroundColor(.red).font(.footnote).padding(.horizontal, 16).padding(.vertical, 4)
        }
        if error != nil { errorLine.padding(.horizontal, 16) }
    }

    private static func size(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024 { return String(format: "%.1f MB", Double(bytes) / (1024 * 1024)) }
        if bytes >= 1024 { return String(format: "%.0f KB", Double(bytes) / 1024) }
        return "\(bytes) B"
    }

    @ViewBuilder private func line(_ m: HelpMessage) -> some View {
        if m.kind == "notice" {
            Text(s.t(m.key ?? "", m.params))
                .font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity).padding(.vertical, 6)
        } else {
            let mine = m.author == "me"
            HStack {
                if mine { Spacer(minLength: 48) }
                VStack(alignment: mine ? .trailing : .leading, spacing: 2) {
                    if !mine && !m.name.isEmpty {
                        Text(m.name).font(.caption2).foregroundColor(.secondary).padding(.leading, 4).padding(.top, 6)
                    }
                    bubble(m, mine: mine)
                    foot(m)
                }
                if !mine { Spacer(minLength: 48) }
            }
        }
    }

    @ViewBuilder private func bubble(_ m: HelpMessage, mine: Bool) -> some View {
        Group {
            if m.kind == "file", let f = m.file {
                let url = f.url.flatMap(URL.init(string:))
                Button { if let url { open(url) } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc")
                        Text(f.name).underline(url != nil)
                        if f.size > 0 { Text(HelpView.size(f.size)).font(.caption).foregroundColor(.secondary) }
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
        .background(RoundedRectangle(cornerRadius: 12).fill(mine ? Color.accentColor.opacity(0.18) : Color(UIColor.secondarySystemBackground)))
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
                .accessibilityIdentifier("help-attach")
            }
            TextField(s.t("help.message"), text: $text)
                .textFieldStyle(.roundedBorder)
                .onChange(of: text) { v in
                    if v.count > 4000 { text = String(v.prefix(4000)) }
                    if !v.isEmpty { c.typing() }
                }
                .onSubmit(sendText)
                .accessibilityIdentifier("help-text")
            Button(action: sendText) {
                Image(systemName: "paperplane.fill").accessibilityLabel(s.t("help.send"))
            }
            .accessibilityIdentifier("help-send")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    private func sendText() {
        let value = text
        text = ""
        Task { await c.send(value) }
    }

    private var ended: some View {
        VStack(spacing: 16) {
            Text(s.t("help.ended")).multilineTextAlignment(.center)
            Button(s.t("help.new")) {
                c.reset()
                loaded = false
                Task {
                    await load()
                    loaded = true
                }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("help-new")
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A file of the system's picker, copied where the upload can read it.
    static func copyPicked(_ url: URL) -> HelpPickedFile? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sassist", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
        do {
            try FileManager.default.copyItem(at: url, to: target)
        } catch {
            return nil
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? Int) ?? 0
        return HelpPickedFile(path: target.path, name: url.lastPathComponent, size: size)
    }
}

/// The entry an app puts on its support page while remote help is on: opens the live conversation;
/// the app's own list of earlier conversations stays below it.
public struct HelpStartCard: View {
    let action: () -> Void
    @Environment(\.locale) private var locale

    public init(action: @escaping () -> Void) {
        self.action = action
    }

    public var body: some View {
        let s = HelpStrings(locale: locale)
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "person.wave.2").font(.title2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(s.t("app.card_title")).fontWeight(.semibold)
                    Text(s.t("app.card_hint")).font(.footnote)
                }
                Spacer()
                Image(systemName: "chevron.right")
            }
            .foregroundColor(.white)
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("remote-help-start")
    }
}
#endif
