// The staff (answering) side over the Open Platform's partner surface
// (open.superroute.ca/app/v1/remote-help/…, a staff app's token, capability support.help_desk):
// the same operations and bodies as Superroute's staff token API, over sApp's partner client.
// The staff member signs in through sApp; every call carries that person's token.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

import Foundation
import SApp

extension SAssist {
    /// The staff side over the partner surface with a staff app's token: creates the sApp partner
    /// client inside (the same arguments as sApp's `PartnerClient`). Sign the staff member in
    /// through `SAssistStaffPartner.sapp`.
    @MainActor
    public static func staffPartner(
        appCode: String,
        clientCode: String? = nil,
        appKey: String? = nil,
        tokenStore: TokenStore = MemoryTokenStore(),
        locale: String? = nil,
        baseURL: URL = defaultBaseURL,
        deviceId: String? = nil,
        retries: Int = 2,
        transport: HTTPTransport = URLSessionTransport()
    ) -> SAssistStaffPartner {
        SAssistStaffPartner(baseURL: baseURL, PartnerClient(
            appCode: appCode,
            clientCode: clientCode,
            appKey: appKey,
            tokenStore: tokenStore,
            baseURL: baseURL,
            locale: locale,
            deviceId: deviceId,
            retries: retries,
            transport: transport
        ))
    }

    /// The staff side over an sApp partner client of a staff app the app already has.
    @MainActor
    public static func staffPartnerFor(_ sapp: PartnerClient) -> SAssistStaffPartner {
        SAssistStaffPartner(sapp)
    }
}

/// The staff side of one signed-in staff member of a staff app.
@MainActor
public final class SAssistStaffPartner: StaffBackend {
    /// The sApp partner client underneath: sign-in, sign-out and every other sApp call.
    public let sapp: PartnerClient

    /// The partner surface's host, for links the API answers as a bare path.
    private var linkBase: URL?

    public init(_ sapp: PartnerClient) {
        self.sapp = sapp
        Task { [weak self] in
            let base = await sapp.baseURL
            await MainActor.run { if self?.linkBase == nil { self?.linkBase = base } }
        }
    }

    init(baseURL: URL, _ sapp: PartnerClient) {
        self.sapp = sapp
        linkBase = baseURL
    }

    /// The list of help requests over this connection, kept by the caller while it is shown.
    public func desk(media: HelpMedia? = nil, view: StaffScreenView? = nil, onNewRequest: ((StaffRequest) -> Void)? = nil) -> StaffDesk {
        StaffDesk(backend: self, onNewRequest: onNewRequest, media: media, view: view)
    }

    /// The full address of a link the API answers: a file's `download_url` is a whole address, a
    /// bare path is taken on the partner surface's host.
    public func resolve(_ link: String) -> URL? {
        if let whole = URL(string: link), whole.scheme?.isEmpty == false { return whole }
        guard let text = linkBase?.absoluteString else { return nil }
        guard let root = URL(string: text.hasSuffix("/") ? text : text + "/") else { return nil }
        return URL(string: link, relativeTo: root)?.absoluteURL
    }

    static let base = "/app/v1/remote-help"

    static func op(_ method: String, _ path: String, body: OperationBody = .none, query: [String] = []) -> SApp.Operation {
        SApp.Operation(method: method, path: base + path, auth: .token, query: query, body: body, headers: [])
    }

    private func call(_ op: SApp.Operation, _ request: String? = nil, params: [String: JSON?] = [:], body: JSON? = nil,
                      files: [OperationFile] = []) async throws -> HelpJSON {
        var all = params
        if let request { all["helpRequest"] = .string(request) }
        do {
            let answer = try await sapp.callOperation(op, params: all, body: body, files: files)
            return (SAssistPartner.plain(answer["data"] ?? .null) as? HelpJSON) ?? [:]
        } catch let e as SuperrouteError {
            // Remote help's refusals and the partner surface's OAuth refusals (invalid_token,
            // wrong_app_audience, …) both answer `error` with `error_description`; else sApp's `code`.
            let error = e.body["error"]?.string
            let description = e.body["error_description"]?.string ?? e.body["message"]?.string
            throw HelpBackendError(
                error?.isEmpty == false ? error! : (e.code ?? "request_failed"),
                status: e.status,
                message: description?.isEmpty == false ? description! : e.message
            )
        }
    }

    public func settings() async throws -> HelpJSON {
        try await call(Self.op("GET", "/settings"))
    }

    public func requests() async throws -> HelpJSON {
        try await call(Self.op("GET", "/requests"))
    }

    public func candidates() async throws -> HelpJSON {
        try await call(Self.op("GET", "/candidates"))
    }

    public func join(_ request: String) async throws -> HelpJSON {
        try await call(Self.op("POST", "/requests/{helpRequest}/join", body: .json), request, body: .object([:]))
    }

    public func state(_ request: String, after: Int = 0) async throws -> HelpJSON {
        try await call(Self.op("GET", "/requests/{helpRequest}/state", query: ["after"]), request,
                       params: ["after": .number(Double(after))])
    }

    @discardableResult
    public func message(_ request: String, id: String, text: String) async throws -> HelpJSON {
        try await call(Self.op("POST", "/requests/{helpRequest}/messages", body: .json), request,
                       body: .object(["id": .string(id), "text": .string(text)]))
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
        var fields: [String: JSON] = [:]
        if let id, !id.isEmpty { fields["id"] = .string(id) }
        return try await call(Self.op("POST", "/requests/{helpRequest}/files", body: .multipart), request, body: .object(fields),
                              files: [OperationFile(field: "file", data: content, filename: name.isEmpty ? "file" : name)])
    }

    public func assign(_ request: String, userId: Int?) async throws -> HelpJSON {
        try await call(Self.op("POST", "/requests/{helpRequest}/assign", body: .json), request,
                       body: .object(["user_id": userId.map { .number(Double($0)) } ?? .null]))
    }

    @discardableResult
    public func close(_ request: String) async throws -> HelpJSON {
        try await call(Self.op("POST", "/requests/{helpRequest}/close", body: .json), request, body: .object([:]))
    }

    @discardableResult
    public func media(_ request: String, kind: String, on: Bool) async throws -> HelpJSON {
        try await call(Self.op("POST", "/requests/{helpRequest}/media", body: .json), request,
                       body: .object(["kind": .string(kind), "state": .string(on ? "on" : "off")]))
    }

    public func pointer(_ request: String) async throws -> HelpJSON {
        try await call(Self.op("POST", "/requests/{helpRequest}/pointer", body: .json), request, body: .object([:]))
    }

    public func control(_ request: String) async throws -> HelpJSON {
        try await call(Self.op("POST", "/requests/{helpRequest}/control", body: .json), request, body: .object([:]))
    }
}
