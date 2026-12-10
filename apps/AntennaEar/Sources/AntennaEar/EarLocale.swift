// SPDX-License-Identifier: AGPL-3.0-only
// Which of the recogniser's languages to listen in (LIVE-TRANSCRIPT §2, §4). A locale whose region has no model
// (measured: `en-AE`) falls back to the language's main one (`en-US`), never to another language.
import Foundation

public enum EarLocale {
  /// The region a language's main model is for, where the language has several.
  static let mainRegion: [String: String] = [
    "en": "US", "ru": "RU", "es": "ES", "pt": "BR", "fr": "FR", "de": "DE", "it": "IT", "zh": "CN", "ja": "JP",
    "ko": "KR", "ar": "SA", "nl": "NL", "tr": "TR", "uk": "UA", "pl": "PL", "hi": "IN",
  ]

  /// A BCP 47 tag as the recogniser lists them: `_` to `-`, the language lower case, the region upper case.
  public static func normalize(_ tag: String) -> String {
    let parts = tag.replacingOccurrences(of: "_", with: "-").split(separator: "-").map(String.init)
    guard let first = parts.first, !first.isEmpty else { return "" }
    var out = [first.lowercased()]
    for p in parts.dropFirst() {
      out.append(p.count == 2 ? p.uppercased() : p)
    }
    return out.joined(separator: "-")
  }

  static func language(_ tag: String) -> String {
    String(normalize(tag).split(separator: "-").first ?? "")
  }

  /// The first of [wanted] (most preferred first) the recogniser has: the same tag; else the language's main region;
  /// else any region of the language, in a stable order. `nil` when it has none of their languages.
  public static func choose(wanted: [String], supported: [String]) -> String? {
    let have = Set(supported.map(normalize))
    let sorted = have.sorted()
    for w in wanted {
      let tag = normalize(w)
      if tag.isEmpty { continue }
      if have.contains(tag) { return tag }
      let lang = language(tag)
      if let region = mainRegion[lang], have.contains("\(lang)-\(region)") { return "\(lang)-\(region)" }
      if have.contains(lang) { return lang }
      if let any = sorted.first(where: { language($0) == lang }) { return any }
    }
    return nil
  }
}
