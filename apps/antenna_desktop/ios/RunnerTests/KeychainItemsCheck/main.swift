// SPDX-License-Identifier: AGPL-3.0-only
// AntennaKeychain.swift as a plain program (D-164 as amended 2026-12-06): the unlock key is added available only while
// the phone is unlocked, the device key after the first unlock, both this device only, never synced, in the app
// group's access group, and they are two items; the media folders get `completeUnlessOpen`; the item that keeps the
// unlock slot's key while "Sign in with Face ID" is off (D-235) is the app's own, has no access control (no prompt, no
// biometry), is available only while the phone is unlocked, and the preference is on unless turned off:
//   swiftc -parse-as-library -o "$TMPDIR/keychain-items" ios/Runner/AntennaKeychain.swift \
//     ios/RunnerTests/KeychainItemsCheck/main.swift
//   "$TMPDIR/keychain-items"         # prints "KeychainItems: N checks passed"
import Foundation
import Security

var checks = 0
func expect(_ ok: Bool, _ what: String) {
  checks += 1
  if !ok {
    print("FAIL \(what)")
    exit(1)
  }
}

@main
struct Main {
  static func main() {
    let group = "group.example.antenna"
    let value = Data(repeating: 7, count: 32)
    let unlock = AntennaKeychain.attributes(.unlock, group: group, value: value)
    let device = AntennaKeychain.attributes(.device, group: group, value: value)
    func str(_ a: [String: Any], _ k: CFString) -> String? { a[k as String] as? String }
    expect(
      str(unlock, kSecAttrAccessible) == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String),
      "the unlock key is available only while the phone is unlocked")
    expect(
      str(device, kSecAttrAccessible) == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String),
      "the device key after the first unlock")
    for (name, a) in [("unlock", unlock), ("device", device)] {
      expect(str(a, kSecAttrAccessGroup) == group, "\(name): the app group's access group")
      expect((a[kSecAttrSynchronizable as String] as? Bool) == false, "\(name): never synced")
      expect(str(a, kSecClass) == (kSecClassGenericPassword as String), "\(name): a generic password")
      expect((a[kSecValueData as String] as? Data) == value, "\(name): the value")
    }
    expect(
      (unlock[kSecAttrService as String] as? String) != (device[kSecAttrService as String] as? String),
      "two items, not one")
    let opening = AntennaKeychain.Opening.attributes(value: value)
    expect(
      str(opening, kSecAttrAccessible) == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String),
      "the opening key is available only while the phone is unlocked, this device only")
    expect(opening[kSecAttrAccessControl as String] == nil, "the opening key: no access control, so no prompt")
    expect(opening[kSecAttrAccessGroup as String] == nil, "the opening key: the app's own, not the extension's group")
    expect((opening[kSecAttrSynchronizable as String] as? Bool) == false, "the opening key: never synced")
    expect(str(opening, kSecClass) == (kSecClassGenericPassword as String), "the opening key: a generic password")
    let services = Set([unlock, device, opening].compactMap { $0[kSecAttrService as String] as? String })
    expect(services.count == 3, "three items, not fewer")
    let suite = "keychain-items-\(UUID().uuidString)"
    if let defaults = UserDefaults(suiteName: suite) {
      expect(AntennaKeychain.Opening.signInWithFaceID(defaults), "Sign in with Face ID: on by default")
      AntennaKeychain.Opening.setSignInWithFaceID(false, defaults)
      expect(!AntennaKeychain.Opening.signInWithFaceID(defaults), "turned off, it stays off")
      AntennaKeychain.Opening.setSignInWithFaceID(true, defaults)
      expect(defaults.object(forKey: AntennaKeychain.Opening.preferenceKey) == nil, "on again is the default again")
      UserDefaults.standard.removePersistentDomain(forName: suite)
    } else {
      expect(false, "a defaults suite for the preference")
    }
    expect(AntennaKeychain.protection == .completeUnlessOpen, "media folders: closed while locked unless open")
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("keychain-items-\(UUID().uuidString)")
    AntennaKeychain.protect(dir)
    expect(FileManager.default.fileExists(atPath: dir.path), "the folder is made")
    try? FileManager.default.removeItem(at: dir)
    print("KeychainItems: \(checks) checks passed")
  }
}
