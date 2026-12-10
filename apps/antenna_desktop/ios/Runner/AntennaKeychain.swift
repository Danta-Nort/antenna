// SPDX-License-Identifier: AGPL-3.0-only
// The two keychain keys the app and its Notification Service Extension share through the app group, and how the
// folders of plaintext media are kept closed while the phone is locked (D-164 as amended 2026-12-06), compiled into
// both. Plain Foundation and Security, so a Mac checks the items' attributes without a simulator
// (RunnerTests/KeychainItemsCheck):
//
// - the device key: available after the phone's first unlock since it started (`AfterFirstUnlockThisDeviceOnly`).
//   The core seals under it only what receiving needs (the receive store's key), never the root key or the history's;
// - the unlock key: available only while the phone is unlocked (`WhenUnlockedThisDeviceOnly`). The core seals the
//   root key under it (the unlock slot), which opens the history. iOS gives it to neither process while the phone is
//   locked, so a forensic extraction of a locked phone never holds it.
//
// Both are this device only (never synced, never in a backup) and made only by the app, never by the extension.
// A third item, the app's own, keeps the Face ID unlock slot's key while "Sign in with Face ID" is off ([Opening],
// D-235).
import Foundation
import Security

enum AntennaKeychain {
  enum Item: CaseIterable {
    case device
    case unlock

    var service: String {
      switch self {
      case .device: return "antenna.device-key"
      case .unlock: return "antenna.unlock-key"
      }
    }

    var account: String {
      switch self {
      case .device: return "device"
      case .unlock: return "unlock"
      }
    }

    var accessible: CFString {
      switch self {
      case .device: return kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      case .unlock: return kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      }
    }
  }

  /// The item's query in the app group's access group.
  static func query(_ item: Item, group: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: item.service,
      kSecAttrAccount as String: item.account,
      kSecAttrAccessGroup as String: group,
    ]
  }

  /// What a new item is added with: its query, its value, when it is available, and never synced.
  static func attributes(_ item: Item, group: String, value: Data) -> [String: Any] {
    var add = query(item, group: group)
    add[kSecValueData as String] = value
    add[kSecAttrAccessible as String] = item.accessible
    add[kSecAttrSynchronizable as String] = false
    return add
  }

  /// The key; with `create`, made when there is none (the app, never the extension). nil when the keychain cannot
  /// give it now: before the first unlock since the phone started (the device key), or while the phone is locked
  /// (the unlock key). Only a missing item is made anew: a keychain that is locked or fails keeps the key it has.
  static func key(_ item: Item, group: String, create: Bool) -> Data? {
    var q = query(item, group: group)
    q[kSecReturnData as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var out: CFTypeRef?
    let found = SecItemCopyMatching(q as CFDictionary, &out)
    if found == errSecSuccess, let d = out as? Data, d.count == 32 { return d }
    guard create, found == errSecItemNotFound || found == errSecSuccess else { return nil }
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
    let key = Data(bytes)
    SecItemDelete(query(item, group: group) as CFDictionary)
    return SecItemAdd(attributes(item, group: group, value: key) as CFDictionary, nil) == errSecSuccess ? key : nil
  }

  // MARK: opening without Face ID (D-235)

  /// "Sign in with Face ID" (D-235): on by default, as the app opens today; off, the app opens with no prompt. Off
  /// keeps a copy of the Face ID unlock slot's key (TouchID.swift, `slot.sealed`) in its own item, which only the
  /// phone's passcode protects: no access control, no biometry. App only: not in the app group (the extension never
  /// needs it), never made at random, never synced.
  ///
  /// Available only while the phone is unlocked (`WhenUnlockedThisDeviceOnly`), not "after first unlock": the key opens
  /// the root key and so the history, which since D-164 as amended 2026-12-06 no key available on a locked phone
  /// opens. The app opens only on an unlocked phone anyway, so nobody notices the difference except an extraction.
  enum Opening {
    static let service = "antenna.open-key"
    static let account = "open"
    static let accessible = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

    /// The preference in the app's standard defaults: `false` is off; missing (every phone before D-235) is on.
    static let preferenceKey = "antenna.signInWithFaceID"

    /// Whether the app asks for Face ID (or the PIN) when it opens. On unless turned off.
    static func signInWithFaceID(_ defaults: UserDefaults = .standard) -> Bool {
      defaults.object(forKey: preferenceKey) as? Bool ?? true
    }

    static func setSignInWithFaceID(_ on: Bool, _ defaults: UserDefaults = .standard) {
      if on {
        // On is the default: the key goes, so a phone that was never turned off and one turned on again look alike
        defaults.removeObject(forKey: preferenceKey)
      } else {
        defaults.set(false, forKey: preferenceKey)
      }
    }

    /// The item's query (the app's own access group).
    static func query() -> [String: Any] {
      [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
      ]
    }

    /// What the item is added with: its query, its value, when it is available, and never synced. No
    /// `kSecAttrAccessControl`: reading it never shows a prompt.
    static func attributes(value: Data) -> [String: Any] {
      var add = query()
      add[kSecValueData as String] = value
      add[kSecAttrAccessible as String] = accessible
      add[kSecAttrSynchronizable as String] = false
      return add
    }

    /// The kept key, or nil: none kept, or the phone is locked. Never shows any interface (the item has no access
    /// control).
    static func read() -> Data? {
      var q = query()
      q[kSecReturnData as String] = true
      q[kSecMatchLimit as String] = kSecMatchLimitOne
      var out: CFTypeRef?
      guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data, d.count == 32 else {
        return nil
      }
      return d
    }

    /// Keeps `value` (32 bytes), replacing what was kept.
    static func write(_ value: Data) -> Bool {
      guard value.count == 32 else { return false }
      SecItemDelete(query() as CFDictionary)
      return SecItemAdd(attributes(value: value) as CFDictionary, nil) == errSecSuccess
    }

    /// Removes the item; `true` when none is left.
    @discardableResult
    static func delete() -> Bool {
      let r = SecItemDelete(query() as CFDictionary)
      return r == errSecSuccess || r == errSecItemNotFound
    }
  }

  // MARK: folders of plaintext media

  /// Folders whose files are plaintext media of the history: received files, this side's voice and video messages,
  /// the copies of sent files and their previews, call recordings, and the temporary copies made for a send or a
  /// share. Their files get `completeUnlessOpen`: while the phone is locked a file can still be created (a file that
  /// arrives during a call, a recording) and one already open keeps working, but a closed one does not open again
  /// until the unlock, so an "after first unlock" extraction gets none of them. The core's own folder is not here:
  /// its databases are encrypted (SQLCipher) and the extension must open them while the phone is locked.
  static let protection = FileProtectionType.completeUnlessOpen

  /// Gives `dir` and everything in it the media protection, made when missing. A file that cannot be changed now
  /// (the phone locked) is left for the next start; nothing else fails.
  static func protect(_ dir: URL) {
    let fm = FileManager.default
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.protectionKey: protection])
    set(dir)
    guard let all = fm.enumerator(at: dir, includingPropertiesForKeys: nil) else { return }
    for case let url as URL in all { set(url) }
  }

  private static func set(_ url: URL) {
    let fm = FileManager.default
    let now = (try? fm.attributesOfItem(atPath: url.path))?[.protectionKey] as? FileProtectionType
    if now != protection {
      try? fm.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
    }
  }
}
