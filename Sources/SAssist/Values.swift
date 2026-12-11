// Reading the loose JSON values of the channel's messages and the server's answers.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

import Foundation

/// A JSON object as `JSONSerialization` reads it (null is `NSNull`).
public typealias HelpJSON = [String: Any]

enum Values {
    /// A JSON true (never a number that bridges to true).
    static func isTrue(_ v: Any?) -> Bool {
        guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return false }
        return n.boolValue
    }

    /// A number that is not a boolean.
    static func number(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }

    static func string(_ v: Any?) -> String? {
        v as? String
    }

    /// The value as text: "" for nothing, whole numbers without a fraction.
    static func text(_ v: Any?) -> String {
        switch v {
        case nil, is NSNull: return ""
        case let s as String: return s
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            let d = n.doubleValue
            if d.rounded() == d, abs(d) < 1e15 { return String(Int64(d)) }
            return "\(d)"
        default: return "\(v!)"
        }
    }

    static func object(_ v: Any?) -> HelpJSON? {
        v as? HelpJSON
    }

    static func list(_ v: Any?) -> [Any] {
        v as? [Any] ?? []
    }

    /// A value or JSON null.
    static func orNull(_ v: Any?) -> Any {
        v ?? NSNull()
    }

    static func encode(_ m: HelpJSON) -> Data? {
        guard JSONSerialization.isValidJSONObject(m) else { return nil }
        return try? JSONSerialization.data(withJSONObject: m)
    }

    static func decode(_ data: Data) -> HelpJSON? {
        (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? HelpJSON
    }

    /// An ISO 8601 time with or without fractions.
    static func date(_ v: Any?) -> Date? {
        guard let s = v as? String, !s.isEmpty else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: d)
    }
}
