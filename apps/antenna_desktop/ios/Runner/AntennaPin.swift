// SPDX-License-Identifier: AGPL-3.0-only
// The PIN's device secret (D-170), Flutter-free: the Flutter app (AntennaPaths.swift, AntennaPlatform.swift) and the
// native iPhone app (apps/antenna_ios_native, which compiles this file from here) give the core the same secret from
// the same keychain items, so a PIN made in one opens the node in the other (D-237).
import Foundation
import Security

/// The PIN's device secret (D-170): 32 random bytes made on this iPhone, kept in the keychain only sealed to a Secure
/// Enclave key (ECIES, `eciesEncryptionCofactorVariableIVX963SHA256AESGCM`), both this device only and only while it
/// is unlocked (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`): never synced, never in a backup, never on another
/// phone. The core binds the PIN slot to it (`KEK = HKDF(salt, secret ‖ Argon2id(PIN))`), so the app's files alone
/// give no PIN to guess offline. Using the key needs no Face ID: the PIN is the person's part, and the core counts
/// wrong PINs. The simulator has no Secure Enclave: a debug build there uses a software key in the keychain.
enum AntennaPin {
  private static let keyTag = Data("antenna.pin-secret-key".utf8)
  private static let service = "antenna.pin-secret"
  private static var algorithm: SecKeyAlgorithm { .eciesEncryptionCofactorVariableIVX963SHA256AESGCM }

  /// Loads the secret (made on first use) and hands it to the core; `false` when the keychain cannot give it now.
  @discardableResult
  static func giveToCore() -> Bool {
    guard var secret = secret() else { return false }
    defer { secret.resetBytes(in: 0..<secret.count) }
    return secret.withUnsafeBytes { raw -> Bool in
      guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
      return antenna_mobile_pin_secret(p, Int64(raw.count)) == 0
    }
  }

  /// The secret: opened with the Secure Enclave key, or made when there is none yet. A keychain that is locked or
  /// fails gives nil and nothing is replaced: a new secret would never open the PIN slot made with the old one.
  private static func secret() -> Data? {
    var q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: "pin",
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var out: CFTypeRef?
    let found = SecItemCopyMatching(q as CFDictionary, &out)
    if found == errSecSuccess, let sealed = out as? Data {
      guard let key = privateKey(create: false) else { return nil }
      guard let d = SecKeyCreateDecryptedData(key, algorithm, sealed as CFData, nil) as Data?, d.count == 32 else {
        return nil
      }
      return d
    }
    guard found == errSecItemNotFound, let key = privateKey(create: true), let pub = SecKeyCopyPublicKey(key) else {
      return nil
    }
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
    let secret = Data(bytes)
    for i in bytes.indices { bytes[i] = 0 }
    guard let sealed = SecKeyCreateEncryptedData(pub, algorithm, secret as CFData, nil) as Data? else { return nil }
    q.removeValue(forKey: kSecReturnData as String)
    q.removeValue(forKey: kSecMatchLimit as String)
    q[kSecValueData as String] = sealed
    q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    return SecItemAdd(q as CFDictionary, nil) == errSecSuccess ? secret : nil
  }

  /// The Secure Enclave key (a software key on the simulator); with `create`, made when the keychain says there is
  /// none (never when it only cannot be read now).
  private static func privateKey(create: Bool) -> SecKey? {
    let q: [String: Any] = [
      kSecClass as String: kSecClassKey,
      kSecAttrApplicationTag as String: keyTag,
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecReturnRef as String: true,
    ]
    var out: CFTypeRef?
    let found = SecItemCopyMatching(q as CFDictionary, &out)
    if found == errSecSuccess, let ref = out {
      // kSecReturnRef of a kSecClassKey item is a SecKey
      return (ref as! SecKey)
    }
    guard create, found == errSecItemNotFound else { return nil }
    var priv: [String: Any] = [
      kSecAttrIsPermanent as String: true,
      kSecAttrApplicationTag as String: keyTag,
    ]
    var attrs: [String: Any] = [
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecAttrKeySizeInBits as String: 256,
    ]
    #if targetEnvironment(simulator)
      priv[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    #else
      guard
        let access = SecAccessControlCreateWithFlags(
          nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .privateKeyUsage, nil)
      else { return nil }
      priv[kSecAttrAccessControl as String] = access
      attrs[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
    #endif
    attrs[kSecPrivateKeyAttrs as String] = priv
    return SecKeyCreateRandomKey(attrs as CFDictionary, nil)
  }
}
