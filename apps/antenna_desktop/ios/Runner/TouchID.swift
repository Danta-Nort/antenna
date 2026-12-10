// SPDX-License-Identifier: AGPL-3.0-only
// The `antenna/touchid` channel of the Flutter app (lib/host/touch_id.dart) over the Secure Enclave keys of
// TouchIDCore.swift (D-102, D-152): this file is only the channel; the keys, the prompts, the proof and the unlock slot
// are there, Flutter-free, shared with the native iPhone app (D-237). Errors become FlutterError codes: cancelled,
// unavailable, lockout, key_invalidated, not_enrolled, failed.
import Flutter
import Foundation

extension AntennaTouchID {
  /// The channel, kept for the app's life.
  private static var channel: FlutterMethodChannel?

  func attach(to messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "antenna/touchid", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self = self, AntennaTouchID.methods.contains(call.method) else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.perform(call.method, call.arguments as? [String: Any] ?? [:]) { reply in
        switch reply {
        case .success(let value): result(value)
        case .failure(let e): result(FlutterError(code: e.code, message: e.message, details: nil))
        }
      }
    }
    Self.channel = ch
  }
}
