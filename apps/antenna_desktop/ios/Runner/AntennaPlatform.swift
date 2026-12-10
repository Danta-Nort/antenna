// SPDX-License-Identifier: AGPL-3.0-only
// What the phone app needs from iOS beyond the embedded core (D-152), over the `antenna/ios` channel
// (lib/host/ios_platform.dart), and the invite links the system opens, over `antenna/links` as on the Mac
// (lib/host/links.dart).
//
// - `paths`: the app's folders: `core` (the core's data: keystore, the encrypted database, the extension's spool) in the
//   app group's container, `<group>/Antenna/core`, so the Notification Service Extension can open it while the app
//   sleeps (D-164; an older install's `core` moves there once); `links` (received files) and `touchid` (the Secure
//   Enclave key blobs) under Application Support/Antenna. Both Antenna folders are excluded from iCloud and device
//   backups: restoring an old copy would bring back an old state of the ratchets and the links (a rollback), as Time
//   Machine would on a Mac (PORTABILITY M-13). Files keep iOS's default protection (encrypted until the first unlock
//   after a restart). Before answering, the device key (AntennaShared.swift) goes to the core, which starts next. A
//   build without the app group keeps `core` in Application Support and has no device key: the extension then
//   shows "New message" as sent, and the node is locked, not parked, in the background. The PIN's device secret
//   ([AntennaPin], D-170) goes to the core too, with or without the app group.
// - `park` / `resume` (D-164): the app goes to the background or comes back. The core parks its node and gives the
//   data folder's lock up (under a background task, so iOS does not suspend the app while it holds the lock: that
//   would end the app, `0xdead10cc`), and takes it back, waiting for an extension still at work. Server first (D-181):
//   a background task (`antenna-hold`, the guard) runs from the moment the app leaves the front until the park
//   answered, so a send the window is still making and the core's mailbox copies of it, which the park puts first,
//   finish after the swipe-away, a photo's too. The same guard stands over every open of the core in the background
//   (a launch there, a call's VoIP push, T-32): its expiry gives the core's files up before iOS suspends the app.
// - `scanQr`: Apple's VisionKit scanner for the QR code of an invite on a computer's screen; the text it read, or nil
//   when the person closed it. No third-party scanner: nothing leaves the phone.
// - `pickMedia`: the system's photo picker (PHPicker: it runs outside the app, and the app gets only what the person
//   picks, with no access to the library), one photo or video, copied untouched (D-159: the camera's own HEIC or
//   HEVC file, bit for bit, with its metadata) into the app's temporary folder; its path, or nil when the person
//   closed the picker. The picker must be asked for the current representation, or iOS converts HEIC to JPEG and HEVC
//   to H.264 on the way (TROUBLESHOOTING "The photo picker transcodes HEIC to JPEG"). The window sends it as any file
//   (D-158, D-159: the phone checks pictures, photos and videos in its own process).
// - `pickMediaMany`: the same picker for up to 100 photos and videos in the order picked, one album (D-172, D-228); the
//   paths of their untouched copies, an empty list when the person closed it.
// - `smallerMedia {path}`: a smaller copy of a picked photo or video (MediaSmaller.swift), only for a send with
//   "Original" off; its path.
// - `shareText {text}` (D-171): the system share sheet for an invite link; true once it is on screen.
// - Links `antenna://pair#…` the system opens (another app, the Camera), and `https://antenna.contact/#…` universal
//   links (Associated Domains, SceneDelegate.swift), queue in [AntennaLinks] until the Dart side takes them.
import Flutter
import PhotosUI
import Security
import UIKit
import UniformTypeIdentifiers
import VisionKit

// UIKit and VisionKit's scanner live on the main actor; Flutter calls the channel handlers on the main thread, and the
// handler closures inherit the class's isolation.
@MainActor
final class AntennaPlatform {
  static let shared = AntennaPlatform()

  private var channel: FlutterMethodChannel?
  private var scan: FlutterResult?
  private var media: MediaPicker?
  private var mediaMany: MediaPickerMany?
  private var filePick: FilePicker?
  /// The guard of an open core in the background: from leaving the front, a launch in the background or an open in the
  /// background (a call's VoIP push, T-32) until the park answered. iOS keeps the app running meanwhile (the last sends,
  /// D-181), and its expiry releases the core's files first (T-14). The app never relies on its own timers there: iOS
  /// suspends the app without running them.
  private var leaving: BackgroundTask?
  private var observers: [NSObjectProtocol] = []
  /// The core gave its files up at a background task's expiry ([releaseForSuspension]): the app's next resume must
  /// take them back even if the Dart side never parked (T-14).
  private var released = false

  func attach(to messenger: FlutterBinaryMessenger) {
    if observers.isEmpty {
      let nc = NotificationCenter.default
      observers.append(
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
          MainActor.assumeIsolated {
            AntennaPlatform.shared.leaving?.end()
            AntennaPlatform.shared.leaving = nil
            AntennaPlatform.shared.guardInBackground()
          }
        })
      observers.append(
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
          MainActor.assumeIsolated {
            AntennaPlatform.shared.leaving?.end()
            AntennaPlatform.shared.leaving = nil
            // Before the Dart side resumes the core: it opens the history with the unlock slot
            AntennaPlatform.giveUnlockKey()
          }
        })
      // D-164 as amended 2026-12-06: the unlock key is in the core only while the phone is unlocked, so a node opened
      // while it is locked (a call) never has the history
      observers.append(
        nc.addObserver(
          forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main
        ) { _ in
          _ = antenna_mobile_unlock_key(nil, 0)
        })
      observers.append(
        nc.addObserver(
          forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { _ in
          MainActor.assumeIsolated { AntennaPlatform.giveUnlockKey() }
        })
    }
    // Launched in the background (a push with `content-available`, a call): the core starts and takes the data folder
    // without the app ever leaving the front, so no park comes. The same guard as leaving the front (T-14)
    guardInBackground()
    let ch = FlutterMethodChannel(name: "antenna/ios", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      switch call.method {
      case "paths":
        do {
          result(try self.paths())
        } catch {
          result(FlutterError(code: "failed", message: "\(error.localizedDescription)", details: nil))
        }
      case "canScanQr":
        result(Self.scannerAvailable)
      case "scanQr":
        self.scanQr((call.arguments as? [String: Any])?["prompt"] as? String ?? "", result)
      case "pickMedia":
        self.pickMedia(result)
      case "pickMediaMany":
        self.pickMediaMany(result)
      case "pickFile":
        self.pickFile(result)
      case "smallerMedia":
        self.smallerMedia(call.arguments, result)
      case "shareText":
        self.shareText(call.arguments, result)
      case "park":
        self.park(result)
      case "resume":
        self.resume(result)
      case "takeReleased":
        result(self.released)
        self.released = false
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = ch
  }

  /// The folders and the keys, shared with the native iPhone app (AntennaPaths.swift).
  private func paths() throws -> [String: String] {
    try AntennaPaths.prepare()
  }

  /// The unlock key to the core (AntennaPaths.swift): at the start and whenever the phone is unlocked again.
  static func giveUnlockKey() {
    AntennaPaths.giveUnlockKey()
  }

  /// The app goes to the background: the core parks under a background task. Answers the core's code (1 parked,
  /// 2 locked, 0 nothing to park, < 0 no core). The mailbox flush gets what is left of the background time less a
  /// margin for closing the node (T-14: iOS ends an app suspended while it holds a file lock in the shared container,
  /// `0xdead10cc`); if the time still runs out, the expiry releases the core's files at once.
  private func park(_ result: @escaping FlutterResult) {
    let task = BackgroundTask(name: "antenna-park") { AntennaPlatform.shared.releaseForSuspension() }
    let left = UIApplication.shared.backgroundTimeRemaining
    // In the front (a held call ended while the app was shown) iOS counts nothing: the whole flush
    let limitMs: Int64 = left > 600 ? 15_000 : Int64(max(0, min(15, left - Self.closeMargin)) * 1000)
    DispatchQueue.global(qos: .userInitiated).async {
      let code = antenna_mobile_park_within(limitMs)
      DispatchQueue.main.async {
        result(Int(code))
        task.end()
        self.leaving?.end()
        self.leaving = nil
      }
    }
  }

  /// Seconds of background time kept for closing the node after the mailbox flush (links, loops, the database).
  private static let closeMargin: TimeInterval = 8

  /// A background task expires: iOS suspends the app next, and an app suspended while it holds a file lock in the
  /// shared container is ended (`0xdead10cc`, T-14). The core closes its database and gives the data folder's lock up
  /// now, within about 2 s, synchronously on the main thread before the task ends. Not while a call's audio runs: it
  /// keeps the app awake, and the call needs the node.
  func releaseForSuspension() {
    guard !AntennaCalls.shared.audioActive else { return }
    let code = antenna_mobile_release()
    // 0…3: the files are given up (4: the database stayed busy and the lock stays; < 0: no core)
    if (0...3).contains(code) { released = true }
    NSLog("antenna: background time is up: core released (%d)", code)
  }

  /// The core may hold the data folder while the app is in the background: unless one already stands, a background
  /// task stands guard, and before iOS suspends the app its expiry gives the core's files up (T-14). Every way the core
  /// opens or stays open in the background comes here: leaving the front, a launch in the background, a resume in the
  /// background (a call's VoIP push opens the parked node, D-209, T-32) and the end of a call's audio, which kept the
  /// app awake past an earlier guard's expiry. A finished park and the return to the front end it.
  func guardInBackground() {
    guard UIApplication.shared.applicationState == .background, !(leaving?.running ?? false) else { return }
    leaving = BackgroundTask(name: "antenna-hold") { AntennaPlatform.shared.releaseForSuspension() }
  }

  /// The app is in the front again, or a call's VoIP push opens the parked node in the background (D-209): the core
  /// takes the data folder back and opens the node, in the background under the guard (T-32). Answers 0, or < 0.
  private func resume(_ result: @escaping FlutterResult) {
    guardInBackground()
    // Started in the background while the phone was locked, the keychain did not give the PIN's secret: now it does
    AntennaPin.giveToCore()
    DispatchQueue.global(qos: .userInitiated).async {
      let code = antenna_mobile_resume()
      DispatchQueue.main.async { result(Int(code)) }
    }
  }

  private static var scannerAvailable: Bool {
    DataScannerViewController.isSupported && DataScannerViewController.isAvailable
  }

  /// [prompt]: the line shown over the viewfinder (what to point the camera at); none when empty.
  private func scanQr(_ prompt: String, _ result: @escaping FlutterResult) {
    guard Self.scannerAvailable else {
      result(FlutterError(code: "unavailable", message: "the camera scanner is not available", details: nil))
      return
    }
    guard scan == nil, let top = Self.topController() else {
      result(FlutterError(code: "failed", message: "no screen to show the scanner on", details: nil))
      return
    }
    scan = result
    let scanner = DataScannerViewController(
      recognizedDataTypes: [.barcode(symbologies: [.qr])],
      qualityLevel: .balanced,
      recognizesMultipleItems: false,
      isHighFrameRateTrackingEnabled: false,
      isHighlightingEnabled: true)
    let host = ScannerHost(scanner: scanner, prompt: prompt) { [weak self] text in
      guard let self = self, let done = self.scan else { return }
      self.scan = nil
      done(text)
    }
    // Over the app (a `.fullScreen` presentation pauses Flutter, which parks the node; see MediaShowChannel's player)
    host.modalPresentationStyle = .overFullScreen
    top.present(host, animated: true) {
      try? scanner.startScanning()
    }
  }

  private func pickMedia(_ result: @escaping FlutterResult) {
    // A pick still pending whose picker is no longer on screen (dismissed by a swipe, or never shown because the app
    // went to the background while it was presented) would block every later "+": it ends as cancelled, and this
    // one goes ahead. One genuinely on screen is left alone.
    if let old = media {
      if old.onScreen {
        result(FlutterError(code: "busy", message: "the photo picker is already open", details: nil))
        return
      }
      old.cancel()
      media = nil
    }
    if let old = mediaMany {
      if old.onScreen {
        result(FlutterError(code: "busy", message: "the photo picker is already open", details: nil))
        return
      }
      old.cancel()
      mediaMany = nil
    }
    guard let top = Self.topController() else {
      result(FlutterError(code: "failed", message: "no screen to show the photo picker on", details: nil))
      return
    }
    // Copies of earlier picks (a video can be large) go after a day: by then each was sent or dropped.
    MediaCopy.sweepOld()
    var config = PHPickerConfiguration()
    config.filter = .any(of: [.images, .videos])
    config.selectionLimit = 1
    // The file as the camera wrote it (HEIC, HEVC): `.compatible`, the default `.automatic` too, may convert it.
    config.preferredAssetRepresentationMode = .current
    let picker = PHPickerViewController(configuration: config)
    let pick = MediaPicker { [weak self] path in
      self?.media = nil
      result(path)
    }
    media = pick
    picker.delegate = pick
    pick.picker = picker
    // A swipe down closes the sheet without `didFinishPicking`: it ends the pick as cancelled too
    picker.presentationController?.delegate = pick
    top.present(picker, animated: true)
  }

  /// Several photos and videos for a group (D-172), each the camera's original as `pickMedia` copies it; an empty list
  /// when the person closed the picker.
  private func pickMediaMany(_ result: @escaping FlutterResult) {
    // As pickMedia: a pick whose picker is gone no longer blocks the next one
    if let old = media {
      if old.onScreen {
        result(FlutterError(code: "busy", message: "the photo picker is already open", details: nil))
        return
      }
      old.cancel()
      media = nil
    }
    if let old = mediaMany {
      if old.onScreen {
        result(FlutterError(code: "busy", message: "the photo picker is already open", details: nil))
        return
      }
      old.cancel()
      mediaMany = nil
    }
    guard let top = Self.topController() else {
      result(FlutterError(code: "failed", message: "no screen to show the photo picker on", details: nil))
      return
    }
    MediaCopy.sweepOld()
    var config = PHPickerConfiguration()
    config.filter = .any(of: [.images, .videos])
    config.selectionLimit = MediaPickerMany.limit
    config.selection = .ordered
    config.preferredAssetRepresentationMode = .current
    let picker = PHPickerViewController(configuration: config)
    let pick = MediaPickerMany { [weak self] paths in
      self?.mediaMany = nil
      result(paths)
    }
    mediaMany = pick
    picker.delegate = pick
    pick.picker = picker
    picker.presentationController?.delegate = pick
    top.present(picker, animated: true)
  }

  private func smallerMedia(_ args: Any?, _ result: @escaping FlutterResult) {
    guard let path = (args as? [String: Any])?["path"] as? String else {
      result(FlutterError(code: "bad_args", message: "no path", details: nil))
      return
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("antenna-smaller", isDirectory: true)
    Task {
      do {
        let out = try await MediaSmaller.copy(of: URL(fileURLWithPath: path), into: dir)
        result(out.path)
      } catch {
        result(FlutterError(code: "failed", message: "\(error)", details: nil))
      }
    }
  }

  /// The share sheet for one piece of text (an invite link with a line before it). On an iPad (and an iPhone Duo's inner
  /// screen) the sheet is a popover: it points at the middle of the screen.
  private func shareText(_ args: Any?, _ result: @escaping FlutterResult) {
    guard let text = (args as? [String: Any])?["text"] as? String, !text.isEmpty,
          let top = Self.topController() else {
      result(false)
      return
    }
    let sheet = UIActivityViewController(activityItems: [text], applicationActivities: nil)
    if let pop = sheet.popoverPresentationController {
      pop.sourceView = top.view
      pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
      pop.permittedArrowDirections = []
    }
    top.present(sheet, animated: true) { result(true) }
  }

  /// Deletes the folders under `dir` (one per pick or copy) last changed more than a day ago.
  /// Any file from Files (UIDocumentPickerViewController, a copy): its path in `tmp/antenna-files/<random>/<name>`, or
  /// nil when the person closed the picker. The app does not open it; the core checks it before it goes (D-158).
  private func pickFile(_ result: @escaping FlutterResult) {
    guard filePick == nil, let top = Self.topController() else {
      result(FlutterError(code: "failed", message: "no screen to show the file picker on", details: nil))
      return
    }
    MediaCopy.sweep(FileManager.default.temporaryDirectory.appendingPathComponent("antenna-files", isDirectory: true))
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
    picker.allowsMultipleSelection = false
    let pick = FilePicker { [weak self] path in
      self?.filePick = nil
      result(path)
    }
    filePick = pick
    picker.delegate = pick
    top.present(picker, animated: true)
  }

  private static func topController() -> UIViewController? {
    // The active scene first; right after the app comes back (a screenshot, the app switcher) no window may be key yet
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    var top = (scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first)?.rootViewController
    // Past every presented controller, but not onto one on its way out (it could not present anything)
    while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
    return top
  }
}

/// The scanner full screen with the prompt on top and a Cancel button; the first QR code it reads closes it.
private final class ScannerHost: UIViewController, DataScannerViewControllerDelegate {
  init(scanner: DataScannerViewController, prompt: String, done: @escaping (String?) -> Void) {
    self.scanner = scanner
    self.prompt = prompt
    self.done = done
    super.init(nibName: nil, bundle: nil)
  }

  private let prompt: String

  required init?(coder: NSCoder) { nil }

  private let scanner: DataScannerViewController
  private var done: ((String?) -> Void)?

  override func viewDidLoad() {
    super.viewDidLoad()
    scanner.delegate = self
    addChild(scanner)
    scanner.view.frame = view.bounds
    scanner.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(scanner.view)
    scanner.didMove(toParent: self)
    let cancel = UIButton(configuration: .filled(), primaryAction: UIAction(title: NSLocalizedString("Cancel", comment: "")) {
      [weak self] _ in self?.finish(nil)
    })
    cancel.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(cancel)
    NSLayoutConstraint.activate([
      cancel.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
      cancel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -24),
    ])
    if !prompt.isEmpty {
      // The line on a dark pill, legible over any camera picture
      var config = UIButton.Configuration.filled()
      config.title = prompt
      config.baseBackgroundColor = UIColor.black.withAlphaComponent(0.55)
      config.baseForegroundColor = .white
      config.cornerStyle = .capsule
      config.titleLineBreakMode = .byWordWrapping
      let line = UIButton(configuration: config)
      line.isUserInteractionEnabled = false
      line.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(line)
      NSLayoutConstraint.activate([
        line.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
        line.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
        line.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, constant: -48),
      ])
    }
  }

  func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                   allItems: [RecognizedItem]) {
    for item in addedItems {
      if case .barcode(let code) = item, let text = code.payloadStringValue, !text.isEmpty {
        finish(text)
        return
      }
    }
  }

  private func finish(_ text: String?) {
    guard let done = done else { return }
    self.done = nil
    scanner.stopScanning()
    dismiss(animated: true) { done(text) }
  }
}

/// One photo or video from PHPicker, its original file copied into the app's temporary folder in full quality (D-159),
/// without the place it was taken (MediaCopy).
@MainActor
private final class MediaPicker: NSObject, PHPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
  init(done: @escaping (String?) -> Void) {
    self.done = done
  }

  private var done: ((String?) -> Void)?

  /// The picker this pick showed; gone once dismissed.
  weak var picker: PHPickerViewController?

  /// When the picked file started copying (a video can take a while); nil before a pick.
  var loadingSince: Date?

  /// The pick is genuinely under way: its picker on screen, or its file copying for less than a minute.
  var onScreen: Bool {
    if let since = loadingSince { return Date().timeIntervalSince(since) < 60 }
    guard let p = picker else { return false }
    return p.presentingViewController != nil && p.viewIfLoaded?.window != nil && !p.isBeingDismissed
  }

  /// Ends a pick whose picker is gone, as cancelled.
  func cancel() {
    picker?.dismiss(animated: false)
    finish(nil)
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    finish(nil)
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let provider = results.first?.itemProvider else {
      finish(nil)
      return
    }
    loadingSince = Date()
    Task { [weak self] in
      let path = await MediaCopy.original(provider)
      self?.finish(path)
    }
  }

  private func finish(_ path: String?) {
    guard let done = done else { return }
    self.done = nil
    done(path)
  }
}

/// Several photos and videos from PHPicker, in the order the person picked them, each copied like [MediaPicker]'s one
/// (MediaCopy: the original, without the place it was taken). An item that cannot be read is left out.
@MainActor
private final class MediaPickerMany: NSObject, PHPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
  /// One album (lib/state/media.dart `albumMax`, D-228): as many as WhatsApp takes at once.
  static let limit = 100

  init(done: @escaping ([String]) -> Void) {
    self.done = done
  }

  private var done: (([String]) -> Void)?

  /// The picker this pick showed; gone once dismissed.
  weak var picker: PHPickerViewController?

  /// When the picked files started copying; nil before a pick.
  var loadingSince: Date?

  /// The pick is genuinely under way: its picker on screen, or its files copying for less than two minutes.
  var onScreen: Bool {
    if let since = loadingSince { return Date().timeIntervalSince(since) < 120 }
    guard let p = picker else { return false }
    return p.presentingViewController != nil && p.viewIfLoaded?.window != nil && !p.isBeingDismissed
  }

  /// Ends a pick whose picker is gone, as cancelled.
  func cancel() {
    picker?.dismiss(animated: false)
    finish([])
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    finish([])
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    loadingSince = Date()
    let providers = results.map(\.itemProvider)
    Task { [weak self] in
      let paths = await MediaCopy.originals(providers)
      self?.finish(paths)
    }
  }

  private func finish(_ paths: [String]) {
    guard let done = done else { return }
    self.done = nil
    done(paths)
  }
}

/// Invite links the system opens (`antenna://pair#…`, CFBundleURLTypes in Info.plist; `https://antenna.contact/#…`,
/// universal links) wait here until the app takes them over `antenna/links` (`takePending`); `linksAvailable` nudges
/// it, as on the Mac. Anything else is dropped here: the Dart side checks the link's form again.
@MainActor
final class AntennaLinks {
  static let shared = AntennaLinks()

  private var pending: [String] = []
  private var channel: FlutterMethodChannel?

  func attach(to messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "antenna/links", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self = self, call.method == "takePending" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let links = self.pending
      self.pending = []
      result(links)
    }
    channel = ch
  }

  func add(_ urls: [URL]) {
    let links = urls.filter(Self.isInvite).map(\.absoluteString)
    guard !links.isEmpty else { return }
    pending.append(contentsOf: links)
    channel?.invokeMethod("linksAvailable", arguments: nil)
  }

  /// The app's scheme, or the invite site with a fragment (the invite itself never reaches the site's server).
  private static func isInvite(_ url: URL) -> Bool {
    let scheme = url.scheme?.lowercased()
    if scheme == "antenna" { return true }
    let host = url.host?.lowercased()
    return scheme == "https" && (host == "antenna.contact" || host == "www.antenna.contact")
      && !(url.fragment ?? "").isEmpty
  }
}

/// A background task that ends once, by its owner or by iOS when the time is up. At expiry `onExpire` runs first,
/// synchronously on the main thread, before the task ends (iOS suspends the app right after, T-14).
@MainActor
private final class BackgroundTask {
  private var id: UIBackgroundTaskIdentifier = .invalid

  init(name: String, onExpire: (@MainActor () -> Void)? = nil) {
    id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
      MainActor.assumeIsolated {
        onExpire?()
        self?.end()
      }
    }
  }

  /// Not yet ended, by its owner or at its expiry.
  var running: Bool { id != .invalid }

  func end() {
    guard id != .invalid else { return }
    UIApplication.shared.endBackgroundTask(id)
    id = .invalid
  }
}

/// One file from the document picker, copied into the app's temporary folder (the picker's own copy goes with it).
@MainActor
private final class FilePicker: NSObject, UIDocumentPickerDelegate {
  init(done: @escaping (String?) -> Void) {
    self.done = done
  }

  private var done: ((String?) -> Void)?

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let url = urls.first else {
      finish(nil)
      return
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("antenna-files", isDirectory: true)
    let dest = dir.appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(url.lastPathComponent)
    do {
      try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
      try FileManager.default.copyItem(at: url, to: dest)
      finish(dest.path)
    } catch {
      NSLog("antenna: the picked file could not be copied: \(error)")
      finish(nil)
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    finish(nil)
  }

  private func finish(_ path: String?) {
    guard let done = done else { return }
    self.done = nil
    done(path)
  }
}
