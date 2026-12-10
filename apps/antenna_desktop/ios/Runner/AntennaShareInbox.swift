// SPDX-License-Identifier: AGPL-3.0-only
// Share → Antenna, the app's side (T-35), over `antenna/share` (lib/phone/ios_share.dart):
// - `take` → `{root, items: [{path, name, share}]}`: the finished shares the extension left in the app group's inbox
//   (ShareInbox.swift), oldest first. The Dart side moves each file into its outgoing folder and deletes the share;
// - `sharedAvailable` (to Dart): the extension opened the app with `antenna://share`. That link is taken here and never
//   reaches the invite handler (AntennaLinks): a link that opens the app goes only to its own handler.
import Flutter
import UIKit

final class AntennaShareInbox {
  static let shared = AntennaShareInbox()

  private var channel: FlutterMethodChannel?

  func attach(to messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "antenna/share", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      guard call.method == "take" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let inbox = ShareInbox.folder() else {
        result(nil)
        return
      }
      let items = ShareInbox.pending(in: inbox)
      result([
        "root": inbox.path,
        "items": items.map { ["path": $0.path, "name": $0.name, "share": $0.share] },
      ])
    }
    channel = ch
  }

  /// The links the system opened the app with, without the extension's hand-over, which is answered here: the Dart
  /// side takes the inbox over (at launch it does so anyway, once it runs).
  func links(_ urls: [URL]) -> [URL] {
    let others = urls.filter { !ShareInbox.isHandOff($0) }
    if others.count != urls.count {
      channel?.invokeMethod("sharedAvailable", arguments: nil)
    }
    return others
  }
}
