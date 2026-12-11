// The package's strings in the app's language (Superroute's 14; English otherwise).
// Licensed under the Superroute SDK License (LICENSE at the repository root).

import Foundation

public struct HelpStrings {
    /// Superroute's language code: en, chs, cht, de, es, fr, it, nl, pt, sr, hu, pl, sk, cs.
    public let lang: String

    public init(lang: String) {
        self.lang = helpStrings[lang] == nil ? "en" : lang
    }

    public init(locale: Locale?) {
        self.init(lang: HelpStrings.code(of: locale))
    }

    /// The language codes there are strings for.
    public static var languages: [String] { helpStrings.keys.sorted() }

    /// Superroute's language code of a locale: zh → chs, zh-Hant / TW / HK / MO → cht.
    public static func code(of locale: Locale?) -> String {
        guard let locale else { return "en" }
        let id = locale.identifier.replacingOccurrences(of: "_", with: "-")
        let parts = id.split(separator: "-").map(String.init)
        let language = (parts.first ?? "").lowercased()
        let script = parts.dropFirst().first { $0.count == 4 }
        let region = parts.dropFirst().first { $0.count == 2 && $0.uppercased() == $0 }
        return code(language: language, script: script, region: region)
    }

    /// Superroute's language code of a language, script and region.
    public static func code(language: String, script: String? = nil, region: String? = nil) -> String {
        let l = language.lowercased()
        if l == "zh" {
            let hant = script == "Hant" || ["TW", "HK", "MO"].contains(region?.uppercased() ?? "")
            return hant ? "cht" : "chs"
        }
        if l == "chs" || l == "cht" { return l }
        return helpStrings[l] == nil ? "en" : l
    }

    /// The string of `key` with `:name` style parameters filled in.
    public func t(_ key: String, _ params: [String: String] = [:]) -> String {
        var s = helpStrings[lang]?[key] ?? helpStrings["en"]?[key] ?? key
        for name in params.keys.sorted(by: { $0.count > $1.count }) {
            s = s.replacingOccurrences(of: ":" + name, with: params[name]!)
        }
        return s
    }
}
