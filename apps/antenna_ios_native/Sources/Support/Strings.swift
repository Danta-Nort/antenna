// SPDX-License-Identifier: AGPL-3.0-only
// Every visible string comes from the Flutter app's `.arb` files by their keys (apps/antenna_desktop/lib/l10n), turned
// into this app's string catalog (Resources/Localizable.xcstrings) by tools/ios_strings/arb2xcstrings.py, never
// retyped. `tr("chatsTitle")`, `tr("navContactsCount", ["count": 3])`. Placeholders are the `.arb` names; the catalog
// holds positional specifiers (`%1$@`, `%1$lld`) in the order StringsMeta.swift lists, and plurals as catalog plural
// variations, so the system picks the right form for the language. A select (`{device, select, phone{…} other{…}}`)
// is one catalog key per value (`key|phone`, `key|other`). If no language has the key, the key itself shows, so a
// missing string is visible; a key only English has yet shows in English.

import Foundation

private struct StringSpec {
    var names: [String] = []
    var isInt: [Bool] = []
    var selects: [String] = []

    init(_ meta: String) {
        for part in meta.split(separator: ";") {
            if part.hasPrefix("p=") { continue }
            if part.hasPrefix("s=") {
                selects = part.dropFirst(2).split(separator: ",").map(String.init)
                continue
            }
            for item in part.split(separator: ",") {
                let pair = item.split(separator: ":")
                names.append(String(pair[0]))
                isInt.append(pair.count > 1 && pair[1] == "i")
            }
        }
    }
}

private final class SpecCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: [String: StringSpec?] = [:]

    func spec(_ key: String) -> StringSpec? {
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[key] { return hit }
        let made = stringsMeta[key].map(StringSpec.init)
        cache[key] = made
        return made
    }
}

private let specCache = SpecCache()
private let missing = "\u{1}missing\u{1}"

private func lookup(_ key: String, in bundle: Bundle) -> String? {
    let s = bundle.localizedString(forKey: key, value: missing, table: "Localizable")
    if s != missing { return s }
    // A native-only string not translated into this language yet: English, never the bare key (the key shows only
    // when no language has the string at all)
    guard let english = englishBundle, english != bundle else { return nil }
    let e = english.localizedString(forKey: key, value: missing, table: "Localizable")
    return e == missing ? nil : e
}

private let englishBundle: Bundle? = Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:))

func tr(_ key: String, _ args: [String: CustomStringConvertible] = [:]) -> String {
    let language = AppLanguage.current
    return localized(key, args, bundle: language.bundle, locale: language.locale)
}

/// The language the person chose in Settings → Language (nil: the system's). The catalog holds all 14 languages, so a
/// choice only picks another `.lproj` of the main bundle; `tr` reads it at once, and screens refresh when
/// `AppPreferences.language` changes (Features/Settings/AppPreferences.swift).
enum AppLanguage {
    /// The catalog's languages in the order Settings lists them (zh is Simplified Chinese here).
    static let codes = ["en", "de", "es", "fr", "hi", "it", "ja", "ko", "pl", "pt", "ru", "tr", "uk", "zh-Hans"]
    static let defaultsKey = "appLanguage"

    struct Resolved { var bundle: Bundle; var locale: Locale }

    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var code: String?
        var resolved = Resolved(bundle: .main, locale: .current)
        var loaded = false
    }
    private static let box = Box()

    /// The chosen language's code, nil for "System".
    static var chosen: String? {
        box.lock.lock(); defer { box.lock.unlock() }
        load()
        return box.code
    }

    static var current: Resolved {
        box.lock.lock(); defer { box.lock.unlock() }
        load()
        return box.resolved
    }

    static func choose(_ code: String?) {
        box.lock.lock(); defer { box.lock.unlock() }
        if let code { UserDefaults.standard.set(code, forKey: defaultsKey) } else {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        }
        box.loaded = false
        load()
    }

    /// A language's own name (`langName` of its `.arb`), for the list of languages.
    static func nativeName(_ code: String) -> String {
        localized("langName", bundle: bundle(for: code) ?? .main, locale: Locale(identifier: code))
    }

    static func bundle(for code: String) -> Bundle? {
        guard let path = Bundle.main.path(forResource: code, ofType: "lproj") else { return nil }
        return Bundle(path: path)
    }

    private static func load() {
        if box.loaded { return }
        box.loaded = true
        if let saved = UserDefaults.standard.string(forKey: defaultsKey), let b = bundle(for: saved) {
            box.code = saved
            box.resolved = Resolved(bundle: b, locale: Locale(identifier: saved))
        } else {
            box.code = nil
            box.resolved = Resolved(bundle: .main, locale: .current)
        }
    }
}

/// `tr` for a given language bundle and locale (unit tests ask for Russian without changing the device language).
func localized(_ key: String, _ args: [String: CustomStringConvertible] = [:], bundle: Bundle, locale: Locale) -> String {
    guard let spec = specCache.spec(key) else {
        return lookup(key, in: bundle) ?? key
    }
    var catalogKey = key
    var fallbackKey = key
    for name in spec.selects {
        catalogKey += "|" + (args[name]?.description ?? "other")
        fallbackKey += "|other"
    }
    guard let format = lookup(catalogKey, in: bundle) ?? lookup(fallbackKey, in: bundle) else { return key }
    var values: [CVarArg] = []
    for (i, name) in spec.names.enumerated() {
        let text = args[name]?.description ?? ""
        if spec.isInt[i] { values.append(Int(text) ?? 0) } else { values.append(text as NSString) }
    }
    return String(format: format, locale: locale, arguments: values)
}
