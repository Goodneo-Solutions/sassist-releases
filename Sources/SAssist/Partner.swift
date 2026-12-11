// The Open Platform's partner surface (open.superroute.ca/app/v1/support/help…, capability
// support.chat) as a HelpBackend, over sApp's partner client: the person signs in through sApp,
// and every call carries their token; a request's own calls carry its help token as well.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

import Foundation
import SApp

/// The entries of sAssist.
public enum SAssist {
    public static let version = "0.1.1"

    /// sAssist on its own: creates the sApp partner client inside (the same arguments as sApp's
    /// `PartnerClient`). Sign the person in through `SAssistPartner.sapp`.
    @MainActor
    public static func partner(
        appCode: String,
        clientCode: String? = nil,
        appKey: String? = nil,
        tokenStore: TokenStore = MemoryTokenStore(),
        locale: String? = nil,
        baseURL: URL = defaultBaseURL,
        deviceId: String? = nil,
        retries: Int = 2,
        transport: HTTPTransport = URLSessionTransport()
    ) -> SAssistPartner {
        SAssistPartner(PartnerClient(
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

    /// sAssist over an sApp partner client the app already has: one sign-in for both SDKs.
    @MainActor
    public static func partnerFor(_ sapp: PartnerClient) -> SAssistPartner {
        SAssistPartner(sapp)
    }
}

/// Remote help of one signed-in person at one service provider.
@MainActor
public final class SAssistPartner: HelpBackend {
    /// The sApp partner client underneath: sign-in, sign-out and every other sApp call.
    public let sapp: PartnerClient

    init(_ sapp: PartnerClient) {
        self.sapp = sapp
    }

    /// A conversation over this connection, kept by the caller while the app runs.
    public func conversation(locale: String? = nil, store: HelpStore? = nil, media: HelpMedia? = nil) -> HelpConversation {
        HelpConversation(backend: self, media: media, store: store, platform: "ios", locale: locale)
    }

    static let base = "/app/v1/support/help"

    static func op(_ method: String, _ path: String, body: OperationBody = .none, query: [String] = [], help: Bool = false) -> SApp.Operation {
        SApp.Operation(method: method, path: base + path, auth: .token, query: query, body: body,
                       headers: help ? ["X-Help-Token"] : [])
    }

    private func call(_ op: SApp.Operation, _ params: [String: JSON?], body: JSON? = nil, files: [OperationFile] = []) async throws -> HelpJSON {
        do {
            let answer = try await sapp.callOperation(op, params: params, body: body, files: files)
            return (SAssistPartner.plain(answer["data"] ?? .null) as? HelpJSON) ?? [:]
        } catch let e as SuperrouteError {
            // Remote help's own refusals answer `error` (help_unavailable, …); the platform's `code`.
            let error = e.body["error"]?.string
            let description = e.body["error_description"]?.string
            throw HelpBackendError(
                error?.isEmpty == false ? error! : (e.code ?? "request_failed"),
                status: e.status,
                message: description?.isEmpty == false ? description! : e.message
            )
        }
    }

    /// sApp's JSON as JSONSerialization's values.
    static func plain(_ json: JSON) -> Any {
        switch json {
        case .null: return NSNull()
        case .bool(let b): return NSNumber(value: b)
        case .number(let n): return n.rounded() == n && abs(n) < 1e15 ? NSNumber(value: Int64(n)) : NSNumber(value: n)
        case .string(let s): return s
        case .array(let a): return a.map(plain)
        case .object(let o): return o.mapValues(plain)
        @unknown default: return NSNull()
        }
    }

    private func object(_ m: [String: String?]) -> JSON {
        var out: [String: JSON] = [:]
        for (k, v) in m { if let v { out[k] = .string(v) } }
        return .object(out)
    }

    private func helpParams(_ request: String, _ token: String) -> [String: JSON?] {
        ["helpRequest": .string(request), "X-Help-Token": .string(token)]
    }

    public func availability() async throws -> HelpJSON {
        try await call(Self.op("GET", ""), [:])
    }

    public func start(message: String?, locale: String?) async throws -> HelpJSON {
        try await call(Self.op("POST", "", body: .json), [:], body: object(["message": message, "locale": locale]))
    }

    public func leaveMessage(text: String, contact: String?, locale: String?) async throws -> HelpJSON {
        try await call(Self.op("POST", "/messages", body: .json), [:],
                       body: object(["text": text, "contact": contact, "locale": locale]))
    }

    public func poll(_ request: String, token: String, after: Int?) async throws -> HelpJSON {
        var params = helpParams(request, token)
        if let after { params["after"] = .number(Double(after)) }
        return try await call(Self.op("GET", "/{helpRequest}", query: ["after"], help: true), params)
    }

    public func message(_ request: String, token: String, id: String, text: String) async throws {
        _ = try await call(Self.op("POST", "/{helpRequest}/messages", body: .json, help: true), helpParams(request, token),
                           body: object(["id": id, "text": text]))
    }

    public func file(_ request: String, token: String, path: String, name: String, id: String?) async throws -> HelpJSON {
        let url = path.hasPrefix("file://") ? URL(string: path) ?? URL(fileURLWithPath: path) : URL(fileURLWithPath: path)
        let data = try Data(contentsOf: url)
        return try await call(Self.op("POST", "/{helpRequest}/files", body: .multipart, help: true), helpParams(request, token),
                              body: object(["id": id]), files: [OperationFile(field: "file", data: data, filename: name)])
    }

    public func close(_ request: String, token: String) async throws {
        _ = try await call(Self.op("POST", "/{helpRequest}/close", body: .json, help: true), helpParams(request, token), body: .object([:]))
    }

    public func controlCode(_ request: String, token: String, platform: String) async throws -> HelpJSON {
        try await call(Self.op("POST", "/{helpRequest}/control-code", body: .json, help: true), helpParams(request, token),
                       body: object(["platform": platform]))
    }
}
