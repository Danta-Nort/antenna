// SPDX-License-Identifier: AGPL-3.0-only
// The language last used for each chat (LIVE-TRANSCRIPT §4): the next voice message to that contact starts listening
// in it, before the keyboard's, the app's and the system's languages. Kept on this phone only, in the app's own
// defaults, like other per-chat choices; nothing of it goes on the wire. Bounded: the oldest chats are forgotten first.
import Foundation

public final class EarLanguageMemory {
  /// Chats remembered at most.
  public static let limit = 512

  private let defaults: UserDefaults
  private let key: String
  private let lock = NSLock()

  public init(defaults: UserDefaults = .standard, key: String = "antenna.voice-text.languages") {
    self.defaults = defaults
    self.key = key
  }

  /// The chats and their languages, oldest first.
  private func load() -> [(String, String)] {
    guard let raw = defaults.array(forKey: key) else { return [] }
    return raw.compactMap { item in
      guard let pair = item as? [String], pair.count == 2, Self.validChat(pair[0]), Self.validLang(pair[1]) else {
        return nil
      }
      return (pair[0], pair[1])
    }
  }

  private func save(_ pairs: [(String, String)]) {
    defaults.set(pairs.map { [$0.0, $0.1] }, forKey: key)
  }

  // A chat is the window's key for it (a link ID); a language a BCP 47 tag (at most 35 characters, PROTOCOL §27.5)
  static func validChat(_ chat: String) -> Bool { !chat.isEmpty && chat.count <= 128 }
  static func validLang(_ lang: String) -> Bool { lang.count >= 2 && lang.count <= 35 }

  /// The language last used in [chat], or `nil`.
  public func language(for chat: String) -> String? {
    lock.withLock { load().last(where: { $0.0 == chat })?.1 }
  }

  /// [lang] is the language of [chat] from now on (the newest).
  public func remember(_ lang: String, for chat: String) {
    let tag = EarLocale.normalize(lang)
    guard Self.validChat(chat), Self.validLang(tag) else { return }
    lock.withLock {
      var pairs = load().filter { $0.0 != chat }
      pairs.append((chat, tag))
      if pairs.count > Self.limit { pairs.removeFirst(pairs.count - Self.limit) }
      save(pairs)
    }
  }

  /// [chat] has no language of its own any more.
  public func forget(_ chat: String) {
    lock.withLock { save(load().filter { $0.0 != chat }) }
  }

  /// What a take in [chat] listens for, most wanted first: the chat's own language, then [fallback] (the keyboard's,
  /// the app's, the system's), each once.
  public func wanted(chat: String?, then fallback: [String]) -> [String] {
    var out: [String] = []
    if let chat, let own = language(for: chat) { out.append(own) }
    for tag in fallback {
      let t = EarLocale.normalize(tag)
      if !t.isEmpty, !out.contains(t) { out.append(t) }
    }
    return out
  }
}
