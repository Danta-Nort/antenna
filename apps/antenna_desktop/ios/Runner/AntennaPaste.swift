// SPDX-License-Identifier: AGPL-3.0-only
// Pictures, videos and files on the pasteboard for the chat fields (T-35), over `antenna/clipboard`
// (lib/host/paste.dart `ClipboardFiles`):
// - `configure {root}`: the outgoing folder the copies go into (lib/host/outgoing_staging.dart);
// - `hasFiles` → whether the pasteboard holds pictures, videos or files and no text, asked without reading them
//   (`hasStrings`, `hasImages` and `types` do not make iOS ask "Allow Paste?");
// - `files {root}` → reads them into `<root>/<random>/<name>` and returns the paths, in the pasteboard's order (a Paste
//   in a menu Flutter draws, or Cmd+V on a keyboard: iOS may ask for these);
// - `changed` (to Dart): the pasteboard changed while the app is in front;
// - `pasted {paths}` (to Dart): the edit menu's Paste read them.
// What is read and how it is named is PasteFiles.swift, shared with the native iPhone app; this file is the channel
// and the edit menu's hook.
//
// The edit menu. Flutter's text field shows the system's menu (iOS 16+, SystemContextMenu), whose items are the
// commands the engine's text input view (FlutterTextInputView) says it can perform. That view pastes text only, and
// says it cannot paste when the pasteboard holds no text (FlutterTextInputPlugin.mm: "Forbid pasting images"). Signal,
// Telegram and iMessage offer Paste for a copied photo, so [installMenu] adds to that view's two methods: it can paste
// when the pasteboard holds pictures or files, and its Paste with no text reads them here. Reading inside the system's
// own Paste is what spares the person the "Allow Paste?" question every time. Text pastes as before. If an engine
// update renames the view or its methods, nothing is changed and the field pastes text only; RunnerTests checks the
// hook is in place.
import Flutter
import UIKit
import UniformTypeIdentifiers

final class AntennaPaste {
  static let shared = AntennaPaste()

  private var channel: FlutterMethodChannel?

  /// The outgoing folder (Dart's `OutgoingStaging.root`); nothing is read before the Dart side said where to put it.
  private(set) var root: URL?

  private static var menuInstalled = false

  func attach(to messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "antenna/clipboard", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      let args = call.arguments as? [String: Any]
      switch call.method {
      case "configure":
        if let r = args?["root"] as? String, !r.isEmpty { self.root = URL(fileURLWithPath: r, isDirectory: true) }
        result(nil)
      case "hasFiles":
        result(Self.offersFiles(.general))
      case "files":
        guard let r = args?["root"] as? String, !r.isEmpty else {
          result([String]())
          return
        }
        result(Self.write(.general, into: URL(fileURLWithPath: r, isDirectory: true)).map(\.path))
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = ch
    NotificationCenter.default.addObserver(forName: UIPasteboard.changedNotification, object: nil, queue: .main) {
      [weak self] _ in
      self?.channel?.invokeMethod("changed", arguments: nil)
    }
  }

  /// The edit menu's Paste: `true` when the pasteboard held pictures or files and no text, and they went to the field.
  func pasteFromMenu() -> Bool {
    let pb = UIPasteboard.general
    guard let root = root, let channel = channel, Self.offersFiles(pb) else { return false }
    let paths = Self.write(pb, into: root).map(\.path)
    guard !paths.isEmpty else { return false }
    channel.invokeMethod("pasted", arguments: ["paths": paths])
    return true
  }

  /// Pictures, videos or files and no text, judged by the types alone (no "Allow Paste?"): PasteFiles.swift.
  static func offersFiles(_ pb: UIPasteboard) -> Bool { PasteFiles.offersFiles(pb) }

  /// The copies of the pasteboard's pictures, videos and files under [root] (PasteFiles.swift).
  static func write(_ pb: UIPasteboard, into root: URL, now: Date = Date()) -> [URL] {
    PasteFiles.write(pb, into: root, now: now)
  }

  /// Adds pictures and files to the text field's own Paste (see the top of this file); `true` once in place.
  @discardableResult
  static func installMenu() -> Bool {
    if menuInstalled { return true }
    guard let cls = NSClassFromString("FlutterTextInputView") else { return false }
    let canSel = #selector(UIResponder.canPerformAction(_:withSender:))
    let pasteSel = #selector(UIResponderStandardEditActions.paste(_:))
    // Only the view's own methods: replacing an inherited one would change every responder of the app
    guard let can = ownMethod(cls, canSel), let paste = ownMethod(cls, pasteSel) else { return false }
    typealias CanIMP = @convention(c) (AnyObject, Selector, Selector, AnyObject?) -> Bool
    typealias PasteIMP = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
    let canBefore = unsafeBitCast(method_getImplementation(can), to: CanIMP.self)
    let pasteBefore = unsafeBitCast(method_getImplementation(paste), to: PasteIMP.self)
    let canNow: @convention(block) (AnyObject, Selector, AnyObject?) -> Bool = { view, action, sender in
      if action == pasteSel, shared.root != nil, offersFiles(.general) { return true }
      return canBefore(view, canSel, action, sender)
    }
    let pasteNow: @convention(block) (AnyObject, AnyObject?) -> Void = { view, sender in
      if shared.pasteFromMenu() { return }
      pasteBefore(view, pasteSel, sender)
    }
    method_setImplementation(can, imp_implementationWithBlock(canNow))
    method_setImplementation(paste, imp_implementationWithBlock(pasteNow))
    menuInstalled = true
    return true
  }

  /// [sel] as implemented by [cls] itself, not by a superclass.
  static func ownMethod(_ cls: AnyClass, _ sel: Selector) -> Method? {
    var count: UInt32 = 0
    guard let list = class_copyMethodList(cls, &count) else { return nil }
    defer { free(list) }
    for i in 0..<Int(count) where method_getName(list[i]) == sel {
      return list[i]
    }
    return nil
  }
}
