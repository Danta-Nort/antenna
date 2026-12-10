// SPDX-License-Identifier: AGPL-3.0-only
// Face ID (or Touch ID on an iPhone that has it) for owner commands on the phone (D-102, D-152, CONTROL §22,
// experimental): the same Secure Enclave keys and the same `antenna/touchid` channel as the Mac's
// (macos/Runner/TouchID.swift; the Dart side is lib/host/touch_id.dart). This file is that one with the iOS frameworks:
// keep the two in step.
//
// - Two CryptoKit Secure Enclave P-256 keys per core folder: a signing key (the owner key the core enrolls) and a
//   key-agreement key (the unlock slot's key is sealed to it with HPKE). Both are made with `.privateKeyUsage` +
//   `.biometryCurrentSet` and `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`: each use needs the face or finger that
//   was enrolled when the key was made, and enrolling another one kills the key. Never `.userPresence`: the phone's
//   passcode must not approve.
// - The keys are kept as their `dataRepresentation` (a blob wrapped by this phone's Secure Enclave, useless elsewhere)
//   in the folder the app passes, inside the app's container (0700, files 0600).
// - Every prompt starts from a tap in the app. A fresh LAContext per prompt, evaluated for biometrics only (no
//   passcode fallback), with the request's own words as its reason. The one reuse: `openSlot` keeps its evaluated
//   context for ONE following `sign` with `reuse` within 30 s, so unlocking and signing in are one look.
// - The proof's message is built here, so the app needs no cryptography of its own:
//   "antenna/owner-proof/v1" ‖ 0x00 ‖ nonce (32 bytes) ‖ SHA-256(request's UTF-8 bytes), signed with ECDSA P-256 /
//   SHA-256 (CryptoKit hashes the message), returned as base64 of the 64-byte r ‖ s.
// - "Sign in with Face ID" (D-235, on by default): off, a copy of the unlock slot's key is kept in a passcode-only
//   keychain item (AntennaKeychain.Opening) and a cold start in front opens with it, no prompt; signing stays behind
//   Face ID. The Flutter frame has no switch for it: the native app's Settings has (the functions below need no Flutter).
// Errors carry the codes the app matches on: cancelled, unavailable, lockout, key_invalidated, not_enrolled, failed.
// Nothing here logs a key, a slot key, a request or a signature.
//
// Flutter-free (D-237): the Flutter app's channel adapter (TouchID.swift) and the native iPhone app
// (apps/antenna_ios_native, which compiles this file from here) call the same `perform`, with the channel's method
// names and arguments.
import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import UIKit

/// A failure with its channel code (`cancelled`, `unavailable`, …), for callers outside the channel too (D-235).
struct TouchIDError: Error {
  let code: String
  let message: String
  init(_ code: String, _ message: String) {
    self.code = code
    self.message = message
  }
}

final class AntennaTouchID: @unchecked Sendable {
  static let shared = AntennaTouchID()

  private static let proofLabel = Data("antenna/owner-proof/v1".utf8)
  private static let hpkeInfo = Data("antenna/keyslot/v1/hpke".utf8)
  private static let reuseWindow: TimeInterval = 30
  private static let signingFile = "signing.key"
  private static let agreementFile = "agreement.key"
  private static let domainFile = "domain.state"
  private static let slotFile = "slot.sealed"

  /// Secure Enclave work blocks while the prompt is up: never on the main thread. Serial, so `reusable` needs no lock.
  private let queue = DispatchQueue(label: "com.stillbyte.antenna.touchid")
  /// The context `openSlot` evaluated, for one `sign` with `reuse` before `until`.
  private var reusable: (context: LAContext, until: Date)?

  /// The method names `perform` knows (the `antenna/touchid` channel's).
  static let methods: Set<String> = ["biometry", "status", "create", "sign", "seal", "openSlot", "delete"]

  /// One method of the channel, on this object's own queue (a prompt blocks it); `done` on the main thread with the
  /// reply (a `[String: Any]`, a `String` or nil) or the error. An unknown method is `not_implemented`.
  func perform(
    _ method: String, _ args: [String: Any], done: @escaping @Sendable (Result<Any?, TouchIDError>) -> Void
  ) {
    let args = SendableArgs(value: args)
    queue.async {
      let reply: Result<Any?, TouchIDError>
      do {
        reply = .success(try self.handle(method, args.value))
      } catch let e as TouchIDError {
        reply = .failure(e)
      } catch {
        reply = .failure(TouchIDError("failed", String(describing: type(of: error))))
      }
      let out = SendableReply(value: reply)
      DispatchQueue.main.async { done(out.value) }
    }
  }

  private func handle(_ method: String, _ args: [String: Any]) throws -> Any? {
    switch method {
    case "biometry": return Self.biometry()
    case "status": return try status(folder(args))
    case "create": return try create(folder(args))
    case "sign": return try sign(folder(args), args)
    case "seal": return try seal(folder(args), args)
    case "openSlot": return try openSlot(folder(args), args)
    case "delete": return try delete(folder(args))
    default: throw TouchIDError("not_implemented", method)
    }
  }

  // MARK: Methods

  /// The biometry this iPhone has, so the app names it right: Touch ID on the SE models, Face ID elsewhere. Needs no
  /// key and no folder. `LAContext.biometryType` is only filled in after `canEvaluatePolicy`, whose answer (not enrolled,
  /// locked out) does not matter here: the sensor is there either way. `none` when there is no biometry; the app then
  /// keeps its Face ID wording.
  private static func biometry() -> String {
    let context = LAContext()
    var error: NSError?
    _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
    switch context.biometryType {
    case .faceID: return "faceID"
    case .touchID: return "touchID"
    case .opticID: return "opticID"
    default: return "none"
    }
  }

  private func status(_ dir: URL) -> [String: Any] {
    var out: [String: Any] = [
      "available": false,
      "hpke": AntennaTouchID.hpkeSupported,
      "enrolled": exists(dir, Self.signingFile) && exists(dir, Self.agreementFile),
      "domainChanged": false,
    ]
    guard SecureEnclave.isAvailable else {
      out["reason"] = "no_secure_enclave"
      return out
    }
    let context = LAContext()
    var error: NSError?
    if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
      out["available"] = true
    } else {
      out["reason"] = error.map { Self.authError($0).code } ?? "unavailable"
    }
    if let stored = try? Data(contentsOf: dir.appendingPathComponent(Self.domainFile)),
      let current = Self.domainState(context)
    {
      out["domainChanged"] = stored != current
    }
    return out
  }

  private func create(_ dir: URL) throws -> [String: Any] {
    guard SecureEnclave.isAvailable else { throw TouchIDError("unavailable", "no Secure Enclave") }
    try makeFolder(dir)
    dropReusable()
    let access = try Self.accessControl()
    let signing: SecureEnclave.P256.Signing.PrivateKey
    let agreement: SecureEnclave.P256.KeyAgreement.PrivateKey
    do {
      signing = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
      agreement = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
    } catch {
      throw TouchIDError("unavailable", "the Secure Enclave did not create the keys")
    }
    try write(signing.dataRepresentation, dir, Self.signingFile)
    try write(agreement.dataRepresentation, dir, Self.agreementFile)
    // The enrolled biometrics as they are now: a later difference means the keys are dead (`.biometryCurrentSet`).
    let context = LAContext()
    var error: NSError?
    _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
    if let state = Self.domainState(context) {
      try write(state, dir, Self.domainFile)
    } else {
      remove(dir, Self.domainFile)
    }
    // A slot sealed to older keys cannot open with these, nor can a kept copy of its key (D-235).
    remove(dir, Self.slotFile)
    Self.forgetOpening()
    let pub = signing.publicKey.x963Representation
    let keyId = SHA256.hash(data: pub).prefix(8).map { String(format: "%02x", $0) }.joined()
    return [
      "keyId": keyId,
      "signingPublic": pub.base64EncodedString(),
      "agreementPublic": agreement.publicKey.x963Representation.base64EncodedString(),
    ]
  }

  private func sign(_ dir: URL, _ args: [String: Any]) throws -> [String: Any] {
    guard let nonceHex = args["nonce"] as? String, let nonce = Self.bytes(hex: nonceHex), nonce.count == 32,
      let request = args["request"] as? String, let reason = args["reason"] as? String, !reason.isEmpty
    else { throw TouchIDError("failed", "bad arguments") }
    let reuse = args["reuse"] as? Bool ?? false
    let blob = try read(dir, Self.signingFile)
    let context = try takeContext(reuse: reuse, reason: reason, dir: dir)
    defer { context.invalidate() }
    var message = Self.proofLabel
    message.append(0)
    message.append(nonce)
    message.append(contentsOf: SHA256.hash(data: Data(request.utf8)))
    do {
      let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob, authenticationContext: context)
      let sig = try key.signature(for: message)
      return ["sig": sig.rawRepresentation.base64EncodedString()]
    } catch {
      throw Self.keyError(error)
    }
  }

  private func seal(_ dir: URL, _ args: [String: Any]) throws -> Any? {
    guard let b64 = args["slotKey"] as? String, let slot = Data(base64Encoded: b64), slot.count == 32 else {
      throw TouchIDError("failed", "bad arguments")
    }
    try sealSlot(slot, dir)
    return nil
  }

  /// `slot` (the unlock slot's key) sealed with HPKE to the agreement key's public key into `slot.sealed`. Only the
  /// public key is used: sealing needs no touch.
  private func sealSlot(_ slot: Data, _ dir: URL) throws {
    guard #available(iOS 17, *) else { throw TouchIDError("unavailable", "HPKE needs iOS 17") }
    let blob = try read(dir, Self.agreementFile)
    do {
      let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: blob)
      var sender = try HPKE.Sender(
        recipientKey: key.publicKey, ciphersuite: .P256_SHA256_AES_GCM_256, info: Self.hpkeInfo)
      let ciphertext = try sender.seal(slot)
      try write(Self.pack(sender.encapsulatedKey, ciphertext), dir, Self.slotFile)
    } catch let e as TouchIDError {
      throw e
    } catch {
      throw TouchIDError("failed", "the slot key was not sealed")
    }
  }

  private func openSlot(_ dir: URL, _ args: [String: Any]) throws -> [String: Any] {
    guard let reason = args["reason"] as? String, !reason.isEmpty else { throw TouchIDError("failed", "bad arguments") }
    let (slot, context) = try lookAndOpenSlot(dir, reason: reason)
    // The same touch signs the sign-in that follows (one `sign` with `reuse`, within 30 s).
    reusable = (context, Date().addingTimeInterval(Self.reuseWindow))
    return ["slotKey": slot.base64EncodedString()]
  }

  /// One look of Face ID with `reason`, then the unlock slot's key out of `slot.sealed`: the key and the evaluated
  /// context (the caller keeps it for one signature or invalidates it).
  private func lookAndOpenSlot(_ dir: URL, reason: String) throws -> (Data, LAContext) {
    guard #available(iOS 17, *) else { throw TouchIDError("unavailable", "HPKE needs iOS 17") }
    guard let parts = Self.unpack(try read(dir, Self.slotFile)) else {
      throw TouchIDError("failed", "the sealed slot is damaged")
    }
    let (encapsulated, ciphertext) = parts
    let blob = try read(dir, Self.agreementFile)
    dropReusable()
    let context = try evaluate(reason, dir: dir)
    do {
      let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: blob, authenticationContext: context)
      var recipient = try HPKE.Recipient(
        privateKey: key, ciphersuite: .P256_SHA256_AES_GCM_256, info: Self.hpkeInfo,
        encapsulatedKey: encapsulated)
      return (try recipient.open(ciphertext), context)
    } catch {
      context.invalidate()
      throw Self.keyError(error)
    }
  }

  private func delete(_ dir: URL) throws -> Any? {
    dropReusable()
    // The kept copy of the slot's key opens nothing once the owner key and its slot are gone (D-235)
    Self.forgetOpening()
    for name in [Self.signingFile, Self.agreementFile, Self.domainFile, Self.slotFile, "owner_key.json"] {
      remove(dir, name)
    }
    // Only an empty folder goes (rmdir), never anything else that may be in it.
    _ = rmdir(dir.path)
    return nil
  }

  // MARK: Opening without Face ID (D-235)
  //
  // "Sign in with Face ID", on by default. Off, the app opens with no prompt: the unlock slot's key (the one
  // `openSlot` gives after a look) is kept in a keychain item that only the phone's passcode protects
  // (AntennaKeychain.Opening), and a cold start in front hands it to `unlock {key_id, slot_key}` without a look. Owner
  // commands keep their own look or PIN: only the signing key proves them, and it stays behind Face ID. Plain
  // Foundation, Security, CryptoKit and LocalAuthentication (and UIKit for the app's state), so the native app takes
  // these as they are. Turning it off or on runs on the channel's serial queue and blocks while the Face ID sheet is
  // up: call them from a background queue, never the main thread or that queue.

  /// What opening looks like now: "Sign in with Face ID" on or off, whether a key is kept for opening without it, and
  /// whether it can be turned off here (Face ID on, with its unlock slot sealed in `dir`, on iOS 17).
  func openingStatus(_ dir: URL) -> [String: Bool] {
    var hpke = false
    if #available(iOS 17, *) { hpke = true }
    return [
      "signInWithFaceID": AntennaKeychain.Opening.signInWithFaceID(),
      "kept": AntennaKeychain.Opening.read() != nil,
      "canTurnOff": hpke && exists(dir, Self.agreementFile) && exists(dir, Self.slotFile),
    ]
  }

  /// Turns "Sign in with Face ID" off: one look of Face ID, `reason` on the sheet, opens the unlock slot's key, which is
  /// then kept in the passcode-only item. Without Face ID nothing can be moved (the key is sealed to the Face ID key
  /// alone), so the PIN cannot stand in here: the row says Face ID is needed. A failed look, a cancel or a key that
  /// was not kept changes nothing. `slot.sealed` stays: the lock screen's Face ID still opens the app when the kept
  /// key cannot be read (the phone just unlocked by another way, a damaged item).
  func turnOffSignInWithFaceID(_ dir: URL, reason: String) throws {
    guard !reason.isEmpty else { throw TouchIDError("failed", "bad arguments") }
    // On the channel's serial queue, as every use of the keys and of `reusable`
    try queue.sync {
      let (slot, context) = try lookAndOpenSlot(dir, reason: reason)
      context.invalidate()
      guard AntennaKeychain.Opening.write(slot) else { throw TouchIDError("failed", "the key was not kept") }
      AntennaKeychain.Opening.setSignInWithFaceID(false)
    }
  }

  /// Turns "Sign in with Face ID" on again: the preference first (no cold start uses the item from here on), then the
  /// kept key is sealed to the Face ID key once more (sealing needs no look) and the passcode-only item is deleted
  /// whatever the sealing did, so no copy stays outside the Face ID key. Without the Face ID key (turned off
  /// meanwhile) only the item goes, and the app opens with the PIN. Throws when the item could not be deleted, or
  /// after it was deleted, when the sealing failed (the earlier `slot.sealed` is still there).
  func turnOnSignInWithFaceID(_ dir: URL) throws {
    try queue.sync {
      AntennaKeychain.Opening.setSignInWithFaceID(true)
      var sealing: TouchIDError?
      if let slot = AntennaKeychain.Opening.read(), exists(dir, Self.agreementFile) {
        do {
          try sealSlot(slot, dir)
        } catch let e as TouchIDError {
          sealing = e
        } catch {
          sealing = TouchIDError("failed", "the slot key was not sealed")
        }
      }
      guard AntennaKeychain.Opening.delete() else { throw TouchIDError("failed", "the kept key was not deleted") }
      if let e = sealing { throw e }
    }
  }

  /// The cold start with "Sign in with Face ID" off: the unlock slot's key for `unlock {key_id, slot_key}` (the key ID
  /// is in `owner_key.json` beside the blobs), with no prompt; nil when it is on, nothing is kept, the phone is locked,
  /// or the app runs in the background (a call's VoIP push or a wake launched it: that launch keeps the calls-only
  /// session of D-217, and the node does not open with the history in the background).
  func quietSlotKey() -> Data? {
    guard !AntennaKeychain.Opening.signInWithFaceID(), Self.inFront() else { return nil }
    return AntennaKeychain.Opening.read()
  }

  /// At launch: with "Sign in with Face ID" on, no kept key may stay (a run that ended between the steps of turning it
  /// on). On is the default, so a phone that never turned it off only deletes an item it does not have.
  static func reconcileOpening() {
    if AntennaKeychain.Opening.signInWithFaceID() {
      AntennaKeychain.Opening.delete()
    }
  }

  /// The owner key is gone or replaced: its kept key opens nothing, and the app asks again when it opens.
  private static func forgetOpening() {
    AntennaKeychain.Opening.setSignInWithFaceID(true)
    AntennaKeychain.Opening.delete()
  }

  /// The app is not in the background (in front, or coming there at a launch): read on the main thread.
  private static func inFront() -> Bool {
    let state = { MainActor.assumeIsolated { UIApplication.shared.applicationState != .background } }
    return Thread.isMainThread ? state() : DispatchQueue.main.sync(execute: state)
  }

  // MARK: Touch

  /// The context for one use of the signing key: the one `openSlot` evaluated (with `reuse`, within 30 s, once), or a
  /// fresh one evaluated now with `reason`.
  private func takeContext(reuse: Bool, reason: String, dir: URL) throws -> LAContext {
    if reuse, let kept = reusable {
      reusable = nil
      if kept.until > Date() { return kept.context }
      kept.context.invalidate()
    }
    dropReusable()
    return try evaluate(reason, dir: dir)
  }

  /// One Face ID (or Touch ID) prompt for biometrics only: no passcode button, so the phone's passcode cannot stand
  /// in. After the look, a changed set of enrolled faces or fingerprints means the keys are dead.
  private func evaluate(_ reason: String, dir: URL) throws -> LAContext {
    let context = LAContext()
    context.localizedReason = reason
    context.localizedFallbackTitle = ""
    let done = DispatchSemaphore(value: 0)
    var failure: Error?
    context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { ok, error in
      if !ok { failure = error ?? TouchIDError("failed", "not authenticated") }
      done.signal()
    }
    done.wait()
    if let failure = failure {
      context.invalidate()
      if let e = failure as? TouchIDError { throw e }
      throw Self.authError(failure)
    }
    if let stored = try? Data(contentsOf: dir.appendingPathComponent(Self.domainFile)),
      let current = Self.domainState(context), stored != current
    {
      context.invalidate()
      throw TouchIDError("key_invalidated", "the enrolled faces or fingerprints changed since this was turned on")
    }
    return context
  }

  private func dropReusable() {
    reusable?.context.invalidate()
    reusable = nil
  }

  private static var hpkeSupported: Bool {
    if #available(iOS 17, *) { return true }
    return false
  }

  /// LocalAuthentication's biometry state after `canEvaluatePolicy` or `evaluatePolicy`; it changes when faces or
  /// fingerprints are added or removed.
  private static func domainState(_ context: LAContext) -> Data? {
    if #available(iOS 18, *) {
      return context.domainState.biometry.stateHash
    }
    return context.evaluatedPolicyDomainState
  }

  private static func accessControl() throws -> SecAccessControl {
    var error: Unmanaged<CFError>?
    guard
      let access = SecAccessControlCreateWithFlags(
        nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .biometryCurrentSet], &error)
    else {
      error?.release()
      throw TouchIDError("failed", "no access control")
    }
    return access
  }

  private static func authError(_ error: Error) -> TouchIDError {
    guard let la = error as? LAError else { return TouchIDError("failed", "biometrics failed") }
    switch la.code {
    case .userCancel, .appCancel, .systemCancel, .userFallback:
      return TouchIDError("cancelled", "cancelled")
    case .biometryLockout:
      return TouchIDError("lockout", "too many failed attempts")
    case .biometryNotEnrolled:
      return TouchIDError("not_enrolled", "no face or fingerprint is set up")
    case .biometryNotAvailable, .passcodeNotSet, .notInteractive:
      return TouchIDError("unavailable", "biometrics are not available")
    default:
      return TouchIDError("failed", "biometrics failed (\(la.code.rawValue))")
    }
  }

  /// A key that does not load or sign after a successful look or touch: its enrolled biometrics are gone
  /// (`.biometryCurrentSet`)
  /// or the blob is not this phone's.
  private static func keyError(_ error: Error) -> TouchIDError {
    if error is LAError { return authError(error) }
    if let e = error as? TouchIDError { return e }
    return TouchIDError("key_invalidated", "the key can no longer be used")
  }

  // MARK: Files

  private func folder(_ args: [String: Any]) throws -> URL {
    guard let dir = args["dir"] as? String, dir.hasPrefix("/") else { throw TouchIDError("failed", "no folder") }
    return URL(fileURLWithPath: dir, isDirectory: true)
  }

  private func makeFolder(_ dir: URL) throws {
    do {
      try FileManager.default.createDirectory(
        at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    } catch {
      throw TouchIDError("failed", "cannot create the key folder")
    }
  }

  private func exists(_ dir: URL, _ name: String) -> Bool {
    FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)
  }

  private func read(_ dir: URL, _ name: String) throws -> Data {
    guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)) else {
      throw TouchIDError("key_invalidated", "no \(name)")
    }
    return data
  }

  /// Written whole to a temporary file created 0600 in the 0700 folder, then renamed over the old one.
  private func write(_ data: Data, _ dir: URL, _ name: String) throws {
    let path = dir.appendingPathComponent(name).path
    let tmp = path + ".tmp"
    unlink(tmp)
    guard FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]),
      rename(tmp, path) == 0
    else {
      unlink(tmp)
      throw TouchIDError("failed", "cannot write \(name)")
    }
  }

  private func remove(_ dir: URL, _ name: String) {
    unlink(dir.appendingPathComponent(name).path)
  }

  // MARK: Encoding

  private static func bytes(hex: String) -> Data? {
    guard hex.count % 2 == 0 else { return nil }
    var out = Data(capacity: hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
      let next = hex.index(index, offsetBy: 2)
      guard let b = UInt8(hex[index..<next], radix: 16) else { return nil }
      out.append(b)
      index = next
    }
    return out
  }

  /// `slot.sealed`: the HPKE encapsulated key and the ciphertext, each with a 4-byte big-endian length.
  private static func pack(_ a: Data, _ b: Data) -> Data {
    var out = Data()
    for part in [a, b] {
      var n = UInt32(part.count).bigEndian
      out.append(Data(bytes: &n, count: 4))
      out.append(part)
    }
    return out
  }

  private static func unpack(_ data: Data) -> (Data, Data)? {
    var parts: [Data] = []
    var at = data.startIndex
    while parts.count < 2 {
      guard data.endIndex - at >= 4 else { return nil }
      let n = data[at..<at + 4].reduce(0) { ($0 << 8) | Int($1) }
      at += 4
      guard n > 0, data.endIndex - at >= n else { return nil }
      parts.append(data.subdata(in: at..<at + n))
      at += n
    }
    guard at == data.endIndex else { return nil }
    return (parts[0], parts[1])
  }
}

/// The channel's arguments and replies cross to the Secure Enclave queue and back unchanged (plist values only).
private struct SendableArgs: @unchecked Sendable { let value: [String: Any] }
private struct SendableReply: @unchecked Sendable { let value: Result<Any?, TouchIDError> }
