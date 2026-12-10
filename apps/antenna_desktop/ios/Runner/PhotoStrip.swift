// SPDX-License-Identifier: AGPL-3.0-only
// The recent photos at the top of the composer's "+" sheet (D-219), shown in the Flutter sheet as a platform view
// (`antenna/photo_strip`, lib/ui/phone/photo_strip.dart). The strip itself, the system's photo picker embedded in one
// line, is PhotoStripHost (PhotoStripPicker.swift, shared with the native iPhone app); this file is the platform view
// and the channel around it: the first item picked is announced at once (`picking {view}`, the sheet closes) and its
// copy follows (`picked {view, paths}`), made by the one copy of every picker (MediaCopy: the original, without the
// location).
import Flutter
import UIKit

final class PhotoStripFactory: NSObject, FlutterPlatformViewFactory {
  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "antenna/photo_strip", binaryMessenger: messenger)
    super.init()
  }

  private let channel: FlutterMethodChannel

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    let dark = (args as? [String: Any])?["dark"] as? Bool ?? false
    let channel = self.channel
    return MainActor.assumeIsolated {
      PhotoStripView(
        PhotoStripHost(
          frame: frame, dark: dark,
          onPicking: { channel.invokeMethod("picking", arguments: ["view": viewId]) },
          onPicked: { paths in channel.invokeMethod("picked", arguments: ["view": viewId, "paths": paths]) }))
    }
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

final class PhotoStripView: NSObject, FlutterPlatformView {
  init(_ host: UIView) {
    self.host = host
    super.init()
  }

  private let host: UIView

  func view() -> UIView { host }
}
