// SPDX-License-Identifier: AGPL-3.0-only
// The phone app's folders and the keys the core gets before it starts (D-152, D-164, D-170), Flutter-free: the Flutter
// app answers its `paths` call with them (AntennaPlatform.swift) and the native iPhone app (apps/antenna_ios_native)
// starts its core on the same folders, so an upgrade from one to the other keeps every chat and key (D-237).
//
// - `core` (the core's data: keystore, the encrypted database, the extension's spool) in the app group's container,
//   `<group>/Antenna/core`, so the Notification Service Extension can open it while the app sleeps (D-164; an older
//   install's `core` moves there once); `links` (received files) and `touchid` (the Secure Enclave key blobs) under
//   Application Support/Antenna. Both Antenna folders are excluded from iCloud and device backups: restoring an old copy
//   would bring back an old state of the ratchets and the links (a rollback), as Time Machine would on a Mac
//   (PORTABILITY M-13). Files keep iOS's default protection (encrypted until the first unlock after a restart).
// - Before answering, the device key (AntennaShared.swift) goes to the core, which starts next. A build without the
//   app group keeps `core` in Application Support and has no device key: the extension then shows "New message" as
//   sent, and the node is locked, not parked, in the background. The PIN's device secret (AntennaPin.swift, D-170)
//   goes to the core too, with or without the app group.
import Foundation

enum AntennaPaths {
  /// Makes the folders, moves an older install's core once, gives the core its keys; `core`, `links` and `touchid`.
  static func prepare() throws -> [String: String] {
    let fm = FileManager.default
    let root = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent("Antenna", isDirectory: true)
    try ownerOnlyFolder(root)
    var out: [String: String] = [:]
    for name in ["links", "touchid"] {
      let dir = root.appendingPathComponent(name, isDirectory: true)
      try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      out[name] = dir.path
    }
    // Received files and this side's voice and video messages: closed while the phone is locked (D-164 as amended
    // 2026-12-06); the temporary copies made for a send or a share too
    AntennaKeychain.protect(root.appendingPathComponent("links", isDirectory: true))
    AntennaKeychain.protect(root.appendingPathComponent("voice", isDirectory: true))
    for name in ["antenna-camera", "antenna-photos", "antenna-smaller", "antenna-files", "antenna-compatible"] {
      AntennaKeychain.protect(fm.temporaryDirectory.appendingPathComponent(name, isDirectory: true))
    }
    let mine = root.appendingPathComponent("core", isDirectory: true)
    if let shared = AntennaShared.folder(), let core = AntennaShared.coreFolder() {
      try ownerOnlyFolder(shared)
      // An install from before the app group: its node moves once, before the core starts (the same volume: a rename)
      if fm.fileExists(atPath: mine.path), !fm.fileExists(atPath: core.path) {
        try fm.moveItem(at: mine, to: core)
      }
      try fm.createDirectory(at: core, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      out["core"] = core.path
      if let key = AntennaShared.deviceKey(create: true) {
        key.withUnsafeBytes { raw in
          if let p = raw.bindMemory(to: UInt8.self).baseAddress {
            _ = antenna_mobile_device_key(p, Int64(raw.count))
          }
        }
      }
      giveUnlockKey()
      // Plaintext media of the history beside the core's data: copies of sent files, their previews, call recordings;
      // and the Calls tab's history (lib/state/call_log.dart, `callLogFolder`)
      for name in ["outgoing", "sent-files", "sent-previews", "call-history"] {
        AntennaKeychain.protect(shared.appendingPathComponent(name, isDirectory: true))
      }
      AntennaKeychain.protect(core.appendingPathComponent("recordings", isDirectory: true))
    } else {
      try fm.createDirectory(at: mine, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      out["core"] = mine.path
      // Without the app group the call history is beside this core (main_phone.dart: the core folder's parent)
      AntennaKeychain.protect(root.appendingPathComponent("call-history", isDirectory: true))
    }
    AntennaPin.giveToCore()
    return out
  }

  /// The unlock key to the core (D-164 as amended 2026-12-06), made on first use: only while the phone is unlocked,
  /// which it is when the app starts in the front or comes back to it. A start in the background with the phone
  /// locked gets nothing, and the core opens without the history.
  static func giveUnlockKey() {
    guard var key = AntennaShared.unlockKey(create: true) else { return }
    defer { key.resetBytes(in: 0..<key.count) }
    key.withUnsafeBytes { raw in
      if let p = raw.bindMemory(to: UInt8.self).baseAddress {
        _ = antenna_mobile_unlock_key(p, Int64(raw.count))
      }
    }
  }

  /// A folder made `0700` and excluded from backups.
  static func ownerOnlyFolder(_ url: URL) throws {
    var url = url
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try url.setResourceValues(values)
  }
}
