// SPDX-License-Identifier: AGPL-3.0-only
// Voice messages on the iPhone (D-165 as built; the Dart side is lib/host/voice_notes.dart) over the `antenna/voice`
// channel. The recorder, the player and the words while recording are VoiceEngine.swift (shared with the native iPhone
// app); this file is the channel around it. The window draws everything.
//
// - `permission`, `requestPermission`, `openSettings`: the microphone, asked on first use; after a no, the app's page in
//   Settings.
// - `start {path, listen, chat}` (`level {value}` calls about 20 times a second), `stop` → `{durationMs, levels,
//   transcript?: {text, lang, confidence}}`, `cancel`. Refused (`busy`) while a call is on.
// - `play {path, id, rate, fromMs}`, `pause`, `resume`, `seek {ms}`, `setRate {rate}`, `stopPlaying`; `playback {id,
//   positionMs, durationMs, playing, ended}` every 100 ms and at every stop. Silent under UI tests.
// - `takeAudio`, `releaseAudio`: a video message played with sound (D-213) takes and hands back the same session.
// - The words while recording (D-223, experimental; Settings › Experimental › "Voice message text", off by default):
//   `canTranscribe`; `transcript {text, settled, confidence, lang}` and `listening {lang, name, language, model}` calls;
//   `languages {ui}` → `[{lang, name, language, model}]`; `relisten {lang}`; `recognise {path, lang, chat, ui}` →
//   `{lang, name, language, model, transcript?}`; `download {lang}` with `download {lang, progress}` calls, failing as
//   `download_failed` (`network`, `space`, `other`) or `settings`. Never a server.
import AVFoundation
import AntennaEar
import Flutter
import UIKit

@MainActor
final class AntennaVoice: NSObject {
  static let shared = AntennaVoice()

  private var channel: FlutterMethodChannel?
  private var engine: VoiceEngine { VoiceEngine.shared }

  func attach(to messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "antenna/voice", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result)
    }
    channel = ch
    let e = engine
    e.onLevel = { v in ch.invokeMethod("level", arguments: ["value": v]) }
    e.onTranscript = { w in
      ch.invokeMethod(
        "transcript", arguments: ["text": w.text, "settled": w.settled, "confidence": w.confidence, "lang": w.lang])
    }
    e.onListening = { l in ch.invokeMethod("listening", arguments: Self.value(l)) }
    e.onPlayback = { p in
      ch.invokeMethod(
        "playback",
        arguments: [
          "id": p.id, "positionMs": p.positionMs, "durationMs": p.durationMs, "playing": p.playing, "ended": p.ended,
        ])
    }
    e.onDownload = { lang, progress in ch.invokeMethod("download", arguments: ["lang": lang, "progress": progress]) }
    e.observeSystem()
  }

  private static func value(_ l: VoiceEngine.Language) -> [String: Any] {
    ["lang": l.lang, "name": l.name, "language": l.language, "model": l.model]
  }

  private static func flutterError(_ error: Error) -> FlutterError {
    guard let f = error as? VoiceEngine.Failure else {
      return FlutterError(code: "failed", message: "\(error)", details: nil)
    }
    return FlutterError(code: f.code, message: f.message, details: nil)
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "permission":
      result(VoiceEngine.permission())
    case "requestPermission":
      VoiceEngine.requestPermission { ok in result(ok) }
    case "openSettings":
      VoiceEngine.openSettings()
      result(nil)
    case "start":
      guard let path = args["path"] as? String, !path.isEmpty else {
        return result(FlutterError(code: "bad_args", message: "no path", details: nil))
      }
      do {
        try engine.start(URL(fileURLWithPath: path), listen: args["listen"] as? String, chat: args["chat"] as? String)
        result(nil)
      } catch {
        result(Self.flutterError(error))
      }
    case "canTranscribe":
      Task { @MainActor in result(await VoiceEngine.canTranscribe()) }
    case "languages":
      let ui = args["ui"] as? String
      Task { @MainActor in result(await VoiceEngine.languages(ui: ui).map(Self.value)) }
    case "relisten":
      guard let lang = args["lang"] as? String, !lang.isEmpty else {
        return result(FlutterError(code: "bad_args", message: "no lang", details: nil))
      }
      guard engine.isListening else {
        return result(FlutterError(code: "not_recording", message: "no take is listened to", details: nil))
      }
      Task { @MainActor in
        do {
          result(Self.value(try await VoiceEngine.shared.relisten(lang)))
        } catch {
          result(Self.flutterError(error))
        }
      }
    case "recognise":
      guard let path = args["path"] as? String, !path.isEmpty, let lang = args["lang"] as? String, !lang.isEmpty else {
        return result(FlutterError(code: "bad_args", message: "no path or lang", details: nil))
      }
      let chat = args["chat"] as? String
      let ui = args["ui"] as? String
      Task { @MainActor in
        do {
          let (language, heard) = try await VoiceEngine.shared.recognise(
            URL(fileURLWithPath: path), lang, chat: chat, ui: ui)
          var out = Self.value(language)
          if let t = heard { out["transcript"] = ["text": t.text, "lang": t.lang, "confidence": t.confidence] }
          result(out)
        } catch {
          result(Self.flutterError(error))
        }
      }
    case "download":
      guard let lang = args["lang"] as? String, !lang.isEmpty else {
        return result(FlutterError(code: "bad_args", message: "no lang", details: nil))
      }
      Task { @MainActor in
        do {
          try await VoiceEngine.shared.download(lang)
          result(true)
        } catch {
          result(Self.flutterError(error))
        }
      }
    case "stop":
      Task { @MainActor in
        let take = await VoiceEngine.shared.stop()
        var out: [String: Any] = ["durationMs": take.durationMs, "levels": take.levels]
        if let t = take.transcript {
          out["transcript"] = ["text": t.text, "lang": t.lang, "confidence": t.confidence]
        }
        result(out)
      }
    case "cancel":
      engine.cancel()
      result(nil)
    case "play":
      guard let path = args["path"] as? String, let id = args["id"] as? String else {
        return result(FlutterError(code: "bad_args", message: "no path or id", details: nil))
      }
      let from = Double(args["fromMs"] as? Int ?? 0) / 1000
      do {
        try engine.play(URL(fileURLWithPath: path), id: id, rate: args["rate"] as? Double ?? 1, from: from)
        result(nil)
      } catch {
        result(Self.flutterError(error))
      }
    case "pause":
      engine.pause()
      result(nil)
    case "resume":
      do {
        try engine.resume()
        result(nil)
      } catch {
        result(Self.flutterError(error))
      }
    case "seek":
      if let ms = args["ms"] as? Int { engine.seek(ms: ms) }
      result(nil)
    case "setRate":
      engine.setRate(args["rate"] as? Double ?? 1)
      result(nil)
    case "stopPlaying":
      engine.stopPlaying()
      result(nil)
    case "takeAudio":
      do {
        try engine.takeAudio()
        result(nil)
      } catch {
        result(Self.flutterError(error))
      }
    case "releaseAudio":
      engine.releaseAudio()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// The session back to the other apps (VoiceEngine.deactivate).
  func deactivate() {
    engine.deactivate()
  }
}
