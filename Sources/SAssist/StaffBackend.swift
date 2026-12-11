// The staff (answering) side's operations: Superroute's staff token API
// (`/api/v1/remote-help/…`), which a staff member's app calls with that person's own token.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

import Foundation

/// The staff side's operations. Every method answers the `data` of the answer or throws
/// `HelpBackendError` with the server's error code (`not_allowed`, `request_closed`,
/// `help_request_not_found`, `device_not_claimed`, …).
@MainActor
public protocol StaffBackend: AnyObject {
    /// `{ready, helps_all, user_id, name, channel: {relay, serverKey, serverPqPin?}, channel_ready,
    /// control_available}`.
    func settings() async throws -> HelpJSON

    /// `{requests: […], online}`: the open requests this person may see. Also the presence
    /// heartbeat of staff who answer every request.
    func requests() async throws -> HelpJSON

    /// `{request, status, pair: {uuid, secret, relay, serverKey, serverPqPin?, role}}`.
    func join(_ request: String) async throws -> HelpJSON

    /// `{request, status, visitor_online, staff, assigned_to, assigned_name, messages, files, level,
    /// pointer, full_control, device}`; messages after the sequence number `after`.
    func state(_ request: String, after: Int) async throws -> HelpJSON

    /// The ticket copy of a typed message, once per `id`.
    @discardableResult
    func message(_ request: String, id: String, text: String) async throws -> HelpJSON

    /// A file kept on the request's ticket; answers `{file: {id, name, size, type, url}}`. The
    /// file is read from `path` unless its `data` is given.
    func file(_ request: String, path: String, name: String, id: String?, data: Data?) async throws -> HelpJSON

    /// Assigns the request to one of `candidates`, or to nobody (nil).
    func assign(_ request: String, userId: Int?) async throws -> HelpJSON

    /// This person leaves; the last one out ends the request.
    @discardableResult
    func close(_ request: String) async throws -> HelpJSON

    /// Screen sharing or voice (`kind` "screen" or "voice") started or ended on this person's pair.
    @discardableResult
    func media(_ request: String, kind: String, on: Bool) async throws -> HelpJSON

    /// This person takes the pointer.
    func pointer(_ request: String) async throws -> HelpJSON

    /// The help grant to connect to the visitor's device once its SuperRemote app joined:
    /// `{grant, grant_id, remote_id, platform, purpose, expires_at, expires_in, ticket}`.
    func control(_ request: String) async throws -> HelpJSON

    /// `{candidates: [{id, name, contractor}]}`: the people a request can be assigned to.
    func candidates() async throws -> HelpJSON
}

extension SAssist {
    /// The staff (answering) side over Superroute's staff token API.
    ///
    /// - Parameters:
    ///   - token: the signed-in staff member's access token, asked for before every call.
    ///   - baseURL: the API's host; Superroute's otherwise.
    ///   - session: the URL session of the calls (tests give their own).
    ///   - locale: sent as `Accept-Language` when given.
    @MainActor
    public static func staff(
        token: @escaping () async throws -> String,
        baseURL: URL = SAssistStaff.defaultBaseURL,
        session: URLSession = .shared,
        locale: String? = nil,
        timeout: TimeInterval = 20
    ) -> SAssistStaff {
        SAssistStaff(token: token, baseURL: baseURL, session: session, locale: locale, timeout: timeout)
    }
}

/// The staff side over Superroute's staff token API.
@MainActor
public final class SAssistStaff: StaffBackend {
    nonisolated public static let defaultBaseURL = URL(string: "https://api.superroute.ca")!
    static let base = "/api/v1/remote-help"

    /// The signed-in staff member's access token, asked for before every call.
    public let token: () async throws -> String

    /// The API's host, without a slash at the end.
    public let baseURL: String

    /// Sent as `Accept-Language` when given.
    public let locale: String?
    public let timeout: TimeInterval
    private let session: URLSession

    public init(
        token: @escaping () async throws -> String,
        baseURL: URL = SAssistStaff.defaultBaseURL,
        session: URLSession = .shared,
        locale: String? = nil,
        timeout: TimeInterval = 20
    ) {
        self.token = token
        let text = baseURL.absoluteString
        self.baseURL = text.hasSuffix("/") ? String(text.dropLast()) : text
        self.session = session
        self.locale = locale
        self.timeout = timeout
    }

    /// The list of help requests over this connection, kept by the caller while it is shown.
    public func desk(media: HelpMedia? = nil, view: StaffScreenView? = nil, onNewRequest: ((StaffRequest) -> Void)? = nil) -> StaffDesk {
        StaffDesk(backend: self, onNewRequest: onNewRequest, media: media, view: view)
    }

    /// The full address of a link the API answers (a file's `url` is a path on the same host).
    public func resolve(_ link: String) -> URL? {
        guard let root = URL(string: baseURL + "/") else { return nil }
        return URL(string: link, relativeTo: root)?.absoluteURL
    }

    private func url(_ path: String, _ query: [(String, String)] = []) throws -> URL {
        guard var parts = URLComponents(string: baseURL + Self.base + path) else { throw HelpBackendError("network", message: "bad address") }
        if !query.isEmpty {
            parts.percentEncodedQuery = query.map { "\(Self.encode($0.0))=\(Self.encode($0.1))" }.joined(separator: "&")
        }
        guard let made = parts.url else { throw HelpBackendError("network", message: "bad address") }
        return made
    }

    /// As JavaScript's encodeURIComponent.
    static func encode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func call(_ method: String, _ url: URL, contentType: String? = nil, body: Data? = nil) async throws -> HelpJSON {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Bearer \(try await token())", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let locale, !locale.isEmpty { request.setValue(locale, forHTTPHeaderField: "Accept-Language") }
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        request.httpBody = body
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw HelpBackendError("network", message: error.localizedDescription)
        }
        return try Self.read((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    static func read(_ status: Int, _ body: Data) throws -> HelpJSON {
        let map = (body.isEmpty ? nil : try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed])) as? HelpJSON ?? [:]
        let refused = (map["result"] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && !$0.boolValue } ?? false
        if status >= 200 && status < 300 && !refused {
            return map["data"] as? HelpJSON ?? [:]
        }
        let description = map["error_description"] as? String ?? map["message"] as? String ?? ""
        let code: String
        if let error = map["error"] as? String, !error.isEmpty {
            code = error
        } else {
            switch status {
            case 401: code = "unauthenticated"
            case 403: code = "not_allowed"
            case 404: code = "not_found"
            case 429: code = "too_many_requests"
            default: code = "request_failed"
            }
        }
        throw HelpBackendError(code, status: status, message: description)
    }

    private func get(_ path: String, _ query: [(String, String)] = []) async throws -> HelpJSON {
        try await call("GET", url(path, query))
    }

    private func post(_ path: String, _ body: HelpJSON = [:]) async throws -> HelpJSON {
        try await call("POST", url(path), contentType: "application/json", body: Values.encode(body) ?? Data("{}".utf8))
    }

    private func request(_ id: String) -> String {
        "/requests/" + Self.encode(id)
    }

    public func settings() async throws -> HelpJSON {
        try await get("/settings")
    }

    public func requests() async throws -> HelpJSON {
        try await get("/requests")
    }

    public func join(_ request: String) async throws -> HelpJSON {
        try await post(self.request(request) + "/join")
    }

    public func state(_ request: String, after: Int = 0) async throws -> HelpJSON {
        try await get(self.request(request) + "/state", [("after", String(after))])
    }

    @discardableResult
    public func message(_ request: String, id: String, text: String) async throws -> HelpJSON {
        try await post(self.request(request) + "/messages", ["id": id, "text": text])
    }

    public func file(_ request: String, path: String, name: String, id: String? = nil, data: Data? = nil) async throws -> HelpJSON {
        let content: Data
        if let data {
            content = data
        } else {
            let from = path.hasPrefix("file://") ? URL(string: path) ?? URL(fileURLWithPath: path) : URL(fileURLWithPath: path)
            do {
                content = try Data(contentsOf: from)
            } catch {
                throw HelpBackendError("network", message: error.localizedDescription)
            }
        }
        let boundary = "sassist-" + UUID().uuidString
        var body = Data()
        func line(_ s: String) { body.append(Data((s + "\r\n").utf8)) }
        if let id, !id.isEmpty {
            line("--\(boundary)")
            line("Content-Disposition: form-data; name=\"id\"")
            line("")
            line(id)
        }
        let filename = (name.isEmpty ? "file" : name)
            .replacingOccurrences(of: "\"", with: "%22").replacingOccurrences(of: "\r", with: "%0D").replacingOccurrences(of: "\n", with: "%0A")
        line("--\(boundary)")
        line("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"")
        line("Content-Type: application/octet-stream")
        line("")
        body.append(content)
        line("")
        line("--\(boundary)--")
        return try await call("POST", url(self.request(request) + "/files"), contentType: "multipart/form-data; boundary=\(boundary)", body: body)
    }

    public func assign(_ request: String, userId: Int?) async throws -> HelpJSON {
        try await post(self.request(request) + "/assign", ["user_id": Values.orNull(userId)])
    }

    @discardableResult
    public func close(_ request: String) async throws -> HelpJSON {
        try await post(self.request(request) + "/close")
    }

    @discardableResult
    public func media(_ request: String, kind: String, on: Bool) async throws -> HelpJSON {
        try await post(self.request(request) + "/media", ["kind": kind, "state": on ? "on" : "off"])
    }

    public func pointer(_ request: String) async throws -> HelpJSON {
        try await post(self.request(request) + "/pointer")
    }

    public func control(_ request: String) async throws -> HelpJSON {
        try await post(self.request(request) + "/control")
    }

    public func candidates() async throws -> HelpJSON {
        try await get("/candidates")
    }
}
