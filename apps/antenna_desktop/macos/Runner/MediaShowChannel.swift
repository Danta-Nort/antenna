// SPDX-License-Identifier: AGPL-3.0-only
// The `antenna/media` channel on the Mac (D-165; the Dart side is lib/host/media_show.dart): camera photos and videos
// shown, played and converted with macOS's own decoders and player. The decoding and converting is MediaShow.swift,
// the very file of the iPhone's Runner (ios/Runner/MediaShow.swift, named by path in this project); this file is the
// Mac's UI around it.
//
// - `photo` / `video {path, max}`: a display copy (MediaShow), off the main thread.
// - `thumbnail {path, max}` (D-226): a contact's camera photo or video as Quick Look's thumbnail service draws it in a
//   process of its own (MediaShow.thumbnail); only its pixels come back.
// - `play {path, title}`: AVPlayerView (AVKit) in a window of its own with the video's name, at the video's aspect
//   ratio, the system's controls and full-screen button; HDR on an HDR display (EDR). Closing the window stops it.
//   Muted under UI tests (`-UITestsMuted YES` or `STILLBYTE_TEST_MUTED=1`).
// - `compatible {path}`: a JPEG or MP4 copy in the temporary folder's `antenna-compatible/<random>/`, which the Dart
//   side deletes after Save as.
// - `playStream {stream, size, mime, title}` (D-166): the same player over a contact's video that is still arriving.
//   Its asset reads through MediaShow.StreamLoader, which asks the Dart side for every range (`readRange {stream,
//   offset, len}`, answered from the daemon's `file_range` only); closing the window ends the stream (`streamClosed`).
// - `muted` → bool: the app runs under UI tests, so the window's own players (video messages, D-213) stay silent too.
// Paths come from the Dart side, which passes only the daemon's saved file or the owner's own (`cameraOriginalOf`).
import AVFoundation
import AVKit
import Cocoa
import FlutterMacOS

@MainActor
final class MediaShowChannel: NSObject, NSWindowDelegate {
  static let shared = MediaShowChannel()

  private var channel: FlutterMethodChannel?
  /// Open players (a window is kept until it closes).
  private var players: [NSWindow] = []
  /// The loaders of the streamed players, by their window (the resource loader holds its delegate weakly).
  private var loaders: [ObjectIdentifier: (String, MediaShow.StreamLoader)] = [:]

  func attach(to messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "antenna/media", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      let args = call.arguments as? [String: Any] ?? [:]
      if call.method == "playStream" {
        self.playStream(args, result)
        return
      }
      // The window's own players (video messages, D-213) ask whether to stay silent
      if call.method == "muted" {
        result(Self.muted)
        return
      }
      guard let path = args["path"] as? String, !path.isEmpty else {
        result(FlutterError(code: "bad_args", message: "no path", details: nil))
        return
      }
      let url = URL(fileURLWithPath: path)
      let max = args["max"] as? Int ?? 1280
      switch call.method {
      case "photo":
        Self.answer(result) { try MediaShow.photo(url, max: max).channelValue }
      case "video":
        Self.answer(result) { try await MediaShow.video(url, max: max).channelValue }
      case "thumbnail":
        Self.answer(result) { try await MediaShow.thumbnail(url, max: max).channelValue }
      case "compatible":
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("antenna-compatible", isDirectory: true)
        Self.answer(result) { try await MediaShow.compatible(of: url, into: dir).path }
      case "play":
        self.play(url, title: args["title"] as? String ?? url.lastPathComponent, result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = ch
  }

  /// Runs [work] off the main thread and answers on it; a failure becomes its channel code.
  private static func answer(_ result: @escaping FlutterResult, _ work: @escaping @Sendable () async throws -> Any) {
    Task.detached(priority: .userInitiated) {
      do {
        let value = try await work()
        await MainActor.run { result(value) }
      } catch let e as MediaShow.Failure {
        await MainActor.run { result(FlutterError(code: e.code, message: e.description, details: nil)) }
      } catch {
        await MainActor.run { result(FlutterError(code: "unreadable", message: "\(error)", details: nil)) }
      }
    }
  }

  /// UI tests run silent (the owner's rule: no test plays sound through the Mac).
  static var muted: Bool {
    UserDefaults.standard.bool(forKey: "UITestsMuted") || ProcessInfo.processInfo.environment["STILLBYTE_TEST_MUTED"] == "1"
  }

  private func play(_ url: URL, title: String, _ result: @escaping FlutterResult) {
    _ = present(AVPlayer(url: url), asset: AVURLAsset(url: url), title: title)
    result(nil)
  }

  /// A contact's video that is still arriving (D-166): every byte the player asks for comes from the Dart side.
  private func playStream(_ args: [String: Any], _ result: @escaping FlutterResult) {
    guard let stream = args["stream"] as? String, let size = args["size"] as? Int, size > 0,
      let type = MediaShow.streamType(args["mime"] as? String ?? "")
    else {
      result(FlutterError(code: "unsupported", message: "not a stream of a QuickTime or MP4 video", details: nil))
      return
    }
    let loader = MediaShow.StreamLoader(size: Int64(size), type: type) { [weak self] offset, len, done in
      DispatchQueue.main.async {
        guard let channel = self?.channel else { return done(nil) }
        channel.invokeMethod("readRange", arguments: ["stream": stream, "offset": offset, "len": len]) { r in
          done((r as? FlutterStandardTypedData)?.data)
        }
      }
    }
    let asset = loader.asset(name: stream)
    let window = present(AVPlayer(playerItem: AVPlayerItem(asset: asset)), asset: asset,
      title: args["title"] as? String ?? "")
    loaders[ObjectIdentifier(window)] = (stream, loader)
    result(nil)
  }

  /// The player in a window of its own, sized to the video once its tracks are known.
  private func present(_ player: AVPlayer, asset: AVURLAsset, title: String) -> NSWindow {
    player.isMuted = Self.muted
    let view = AVPlayerView()
    view.player = player
    view.controlsStyle = .floating
    view.showsFullScreenToggleButton = true
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
      styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    window.title = title
    window.contentView = view
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.backgroundColor = .black
    window.center()
    players.append(window)
    window.makeKeyAndOrderFront(nil)
    player.play()
    // The window takes the video's shape once its size is known.
    Task { @MainActor in
      guard let track = try? await asset.loadTracks(withMediaType: .video).first,
        let (size, transform) = try? await track.load(.naturalSize, .preferredTransform)
      else { return }
      let shown = size.applying(transform)
      let w = abs(shown.width), h = abs(shown.height)
      guard w > 0, h > 0 else { return }
      let screen = window.screen?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
      let k = min(1, min(screen.width * 0.8 / w, screen.height * 0.8 / h))
      window.setContentSize(NSSize(width: w * k, height: h * k))
      window.contentAspectRatio = NSSize(width: w, height: h)
      window.center()
    }
    return window
  }

  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? NSWindow else { return }
    (window.contentView as? AVPlayerView)?.player?.pause()
    players.removeAll { $0 === window }
    if let (stream, _) = loaders.removeValue(forKey: ObjectIdentifier(window)) {
      channel?.invokeMethod("streamClosed", arguments: ["stream": stream])
    }
  }
}
