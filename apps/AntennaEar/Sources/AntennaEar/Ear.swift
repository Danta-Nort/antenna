// SPDX-License-Identifier: AGPL-3.0-only
// The ear of one take (LIVE-TRANSCRIPT §3): `start(format)`, `append(buffer)`, `stop` → the settled words, or
// `cancel` → nothing kept. It chooses the language, starts the engine, retries a stopped engine with backoff and gives
// up quietly: a take without words is still a voice message. Every engine recognises on the device only (§5).
// The language chip (§4): `relisten` switches a running take to another language, `recognise(file:)` hears a recorded
// take again from its file. A language whose model is not on the device is never fetched here: the ear says so
// (`model`) and the person's tap on "Get <language>" is the only path to `SpeechEngine.download`.
import AVFoundation
import Foundation

/// A speech recogniser that runs on this device.
public protocol SpeechEngine: AnyObject {
  /// The languages it recognises on the device, BCP 47 tags.
  func supportedLocales() async -> [String]

  /// Starts listening in [locale] to buffers of [format]. Results and the end come through the handlers, from any
  /// thread; `onEnd` comes once per start: after `finish`, at a cancel, or when the engine stops by itself (an error).
  func start(
    locale: String, format: AVAudioFormat, onResult: @escaping @Sendable (EarResult) -> Void,
    onEnd: @escaping @Sendable (Error?) -> Void) async throws

  /// Audio of the format given to `start`, from the audio thread.
  func append(_ buffer: AVAudioPCMBuffer)

  /// No more audio: the last results come, then `onEnd`.
  func finish() async

  /// Stop now; nothing more comes.
  func cancel()

  /// Where [locale]'s model is. Never fetches anything.
  func model(for locale: String) async -> EarModel

  /// Every language it offers, with where its model is: what the language list shows.
  func languages() async -> [EarLanguage]

  /// Fetches [locale]'s model from the system, reporting 0…1 as it goes. Called only for the person's tap on "Get
  /// <language>" (LIVE-TRANSCRIPT §4): nothing in the ear calls it.
  func download(_ locale: String, progress: @escaping @Sendable (Double) -> Void) async throws
}

/// Where a language's on-device model is (LIVE-TRANSCRIPT §4).
public enum EarModel: String, Sendable, Equatable {
  /// On this device: the ear can listen now.
  case ready
  /// The system can fetch it (SpeechAnalyzer's `AssetInventory`, signed by Apple), on the person's tap only.
  case download
  /// Only the system's Settings can add it (the classic recogniser: a keyboard's dictation language).
  case settings
  /// Not recognised on this device.
  case unsupported
}

/// A language the engine offers.
public struct EarLanguage: Sendable, Equatable {
  /// BCP 47, as the engine lists it.
  public var tag: String
  public var model: EarModel

  public init(tag: String, model: EarModel) {
    self.tag = tag
    self.model = model
  }
}

public enum EarError: Error, Equatable {
  /// No engine of this device recognises any of the wanted languages on the device.
  case noLanguage
  /// The engine cannot promise to recognise on the device: it is never started (LIVE-TRANSCRIPT §5).
  case notOnDevice
  /// The chosen language's model is not on the device ([EarModel] says what can bring it); nothing listens until it is.
  case noModel(EarModel)
  /// Not listening to a take (stopped, cancelled or never started).
  case notListening
}

@MainActor
public final class Ear {
  // Immutable; the engine's `append` is its thread-safe entry for the audio thread
  nonisolated(unsafe) private let engine: SpeechEngine
  private let onWords: (EarWords) -> Void
  private let sleep: (Duration) async -> Void
  private var builder: TranscriptBuilder?
  private var backoff: Backoff
  private var format: AVAudioFormat?
  private var running = false
  private var stopping = false
  private var gen = 0
  private var ended: CheckedContinuation<Void, Never>?

  /// The language this take listens in, once started.
  public private(set) var lang: String?

  /// Where [lang]'s model is, once chosen: anything but `.ready` means this take hears nothing until the person gets
  /// the model and the language is chosen again ([relisten]).
  public private(set) var model: EarModel?

  /// [onWords]: every settled phrase and every change of the unsettled words, on the main actor.
  public init(
    engine: SpeechEngine, backoff: Backoff = Backoff(),
    sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
    onWords: @escaping (EarWords) -> Void
  ) {
    self.engine = engine
    self.backoff = backoff
    self.sleep = sleep
    self.onWords = onWords
  }

  /// Starts listening in the first of [wanted] the engine has. Throws when it has none or cannot start on the device
  /// (then the take records without words); `noModel` when that language's model is not on the device: [lang] and
  /// [model] say which and why, and the ear waits for [relisten].
  public func start(wanted: [String], format: AVAudioFormat) async throws {
    guard let lang = EarLocale.choose(wanted: wanted, supported: await engine.supportedLocales()) else {
      throw EarError.noLanguage
    }
    self.format = format
    stopping = false
    try await listen(in: lang)
  }

  /// Another language for the rest of the take (the language chip while recording): what was heard so far is dropped
  /// (it was heard in the wrong language; the whole take is heard again from its file once it is stopped), and the
  /// engine starts again in [tag]. Throws `noModel` when its model is not on the device (nothing listens then), and
  /// `notListening` once the take has stopped.
  public func relisten(in tag: String) async throws {
    guard format != nil, !stopping else { throw EarError.notListening }
    let offered = await engine.languages().filter { $0.model != .unsupported }.map(\.tag)
    guard let lang = EarLocale.choose(wanted: [tag], supported: offered) else { throw EarError.noLanguage }
    // Late results of the old language are ignored from here on
    gen += 1
    if running {
      running = false
      engine.cancel()
    }
    builder?.clear()
    builder = nil
    backoff.reset()
    guard !stopping else { throw EarError.notListening }
    try await listen(in: lang)
  }

  private func listen(in lang: String) async throws {
    self.lang = lang
    let m = await engine.model(for: lang)
    model = m
    // Never fetched here: only the person's tap on "Get <language>" downloads a model (LIVE-TRANSCRIPT §4)
    guard m == .ready else { throw EarError.noModel(m) }
    builder = TranscriptBuilder(lang: lang)
    try await run()
  }

  /// A recorded take heard again from its file in [tag] (the language chip once the take is stopped, LIVE-TRANSCRIPT
  /// §4): read in pieces as fast as the engine takes them, on the device; the file is only read, never changed. An ear
  /// of its own, used once; it does not restart a stopped engine (the audio already given would be lost). Throws as
  /// [start]; `nil` when nothing was settled.
  public func recognise(file url: URL, in tag: String, chunk: AVAudioFrameCount = 16_384) async throws
    -> EarTranscript?
  {
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    backoff = Backoff(maxAttempts: 0)
    try await start(wanted: [tag], format: format)
    while file.framePosition < file.length, !stopping {
      guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { break }
      try file.read(into: buffer, frameCount: chunk)
      if buffer.frameLength == 0 { break }
      append(buffer)
      await Task.yield()
    }
    if stopping { return nil }
    // As long as the take at most (the engine reads faster than speech), and at least the stop's usual wait
    let seconds = Double(file.length) / max(1, format.sampleRate)
    return await stop(timeout: .seconds(min(300, max(5, seconds))))
  }

  private func run() async throws {
    guard let lang, let format else { return }
    gen += 1
    let mine = gen
    running = true
    try await engine.start(
      locale: lang, format: format,
      onResult: { [weak self] r in Task { @MainActor in self?.result(r, gen: mine) } },
      onEnd: { [weak self] e in Task { @MainActor in await self?.end(e, gen: mine) } })
  }

  private func result(_ r: EarResult, gen: Int) {
    guard gen == self.gen, var b = builder else { return }
    backoff.reset()
    let w = b.apply(r)
    builder = b
    if let w { onWords(w) }
  }

  private func end(_ error: Error?, gen: Int) async {
    guard gen == self.gen else { return }
    running = false
    if stopping || builder == nil {
      ended?.resume()
      ended = nil
      return
    }
    // Stopped by itself while the take goes on: again after a wait, a few times, then the take has no more words
    guard let wait = backoff.next() else { return }
    await sleep(wait)
    guard !stopping, builder != nil, !running else { return }
    try? await run()
  }

  /// Audio from the recorder's tap (any thread).
  public nonisolated func append(_ buffer: AVAudioPCMBuffer) {
    engine.append(buffer)
  }

  /// The take stopped: waits at most [timeout] for the last settled words, then returns all of them (or `nil`).
  public func stop(timeout: Duration = .seconds(2)) async -> EarTranscript? {
    stopping = true
    guard builder != nil else {
      finishTake()
      return nil
    }
    if running {
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        ended = c
        Task { @MainActor in
          await engine.finish()
        }
        Task { @MainActor [weak self] in
          try? await Task.sleep(for: timeout)
          self?.ended?.resume()
          self?.ended = nil
        }
      }
    }
    let t = builder?.transcript
    finishTake()
    return t
  }

  /// The take is deleted: nothing of its words is kept.
  public func cancel() {
    stopping = true
    if running { engine.cancel() }
    finishTake()
  }

  private func finishTake() {
    gen += 1
    running = false
    builder?.clear()
    builder = nil
    ended?.resume()
    ended = nil
  }
}
