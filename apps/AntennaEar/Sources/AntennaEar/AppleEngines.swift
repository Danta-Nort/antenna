// SPDX-License-Identifier: AGPL-3.0-only
// Apple's on-device recognisers behind [SpeechEngine] (LIVE-TRANSCRIPT §3): `SpeechAnalyzer` on iOS and macOS 26+,
// with `SpeechTranscriber` where it has the language and `DictationTranscriber` where it does not (Russian, measured);
// the classic `SFSpeechRecognizer` on earlier systems, only with `requiresOnDeviceRecognition` and only where it says
// it can (`tools/check-on-device-speech.py` fails the build check on any request without the flag).
// A language's model: SpeechAnalyzer's come from Apple through `AssetInventory`, fetched only by `download` (the
// person's tap on "Get <language>"), never when the ear starts; the classic recogniser's come with a keyboard's
// dictation language in Settings, which no app can fetch.
#if canImport(Speech)
  import AVFoundation
  import Foundation
  import Speech

  public enum EarEngines {
    /// The best engine of this system.
    @MainActor
    public static func best() -> SpeechEngine {
      if #available(iOS 26.0, macOS 26.0, *) { return AnalyzerEngine() }
      return ClassicEngine()
    }

    /// Whether this system recognises speech on the device in any language; on iOS 17–25 the classic recogniser
    /// needs the person's permission, asked here once (Info.plist's NSSpeechRecognitionUsageDescription).
    @MainActor
    public static func canRecognise() async -> Bool {
      let engine = best()
      if engine is ClassicEngine {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
          _ = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
          }
        }
        if SFSpeechRecognizer.authorizationStatus() != .authorized { return false }
      }
      return !(await engine.supportedLocales()).isEmpty
    }

    /// The languages the language list offers: what this system recognises on the device or can fetch, with where each
    /// one's model is. Nothing where the classic recogniser is not allowed (it never asks here).
    @MainActor
    public static func offered() async -> [EarLanguage] {
      let engine = best()
      if engine is ClassicEngine, SFSpeechRecognizer.authorizationStatus() != .authorized { return [] }
      return await engine.languages().filter { $0.model != .unsupported }
    }
  }

  /// `SFSpeechRecognizer`, on the device only (iOS 17–25).
  public final class ClassicEngine: SpeechEngine {
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let lock = NSLock()

    public init() {}

    public func supportedLocales() async -> [String] {
      SFSpeechRecognizer.supportedLocales()
        .filter { SFSpeechRecognizer(locale: $0)?.supportsOnDeviceRecognition == true }
        .map { $0.identifier(.bcp47) }
    }

    public func start(
      locale: String, format: AVAudioFormat, onResult: @escaping @Sendable (EarResult) -> Void,
      onEnd: @escaping @Sendable (Error?) -> Void
    ) async throws {
      guard SFSpeechRecognizer.authorizationStatus() == .authorized,
        let r = SFSpeechRecognizer(locale: Locale(identifier: locale)), r.supportsOnDeviceRecognition
      else { throw EarError.notOnDevice }
      let req = SFSpeechAudioBufferRecognitionRequest()
      req.requiresOnDeviceRecognition = true
      req.shouldReportPartialResults = true
      req.addsPunctuation = true
      // Never a server: a request that does not hold the flag is never started
      guard req.requiresOnDeviceRecognition else { throw EarError.notOnDevice }
      lock.withLock { request = req }
      let t = r.recognitionTask(with: req) { result, error in
        if let result {
          let segs = result.bestTranscription.segments
          let conf = result.isFinal && !segs.isEmpty ? segs.map { Double($0.confidence) }.reduce(0, +) / Double(segs.count) : 1
          onResult(EarResult(text: result.bestTranscription.formattedString, settled: result.isFinal, confidence: conf))
          if result.isFinal { onEnd(nil) }
        } else if let error {
          onEnd(error)
        }
      }
      lock.withLock { task = t }
    }

    public func append(_ buffer: AVAudioPCMBuffer) {
      lock.withLock { request }?.append(buffer)
    }

    public func finish() async {
      lock.withLock { request }?.endAudio()
    }

    public func cancel() {
      let t = lock.withLock { () -> SFSpeechRecognitionTask? in
        let t = task
        task = nil
        request = nil
        return t
      }
      t?.cancel()
    }

    public func model(for locale: String) async -> EarModel {
      guard let r = SFSpeechRecognizer(locale: Locale(identifier: locale)) else { return .unsupported }
      return r.supportsOnDeviceRecognition ? .ready : .settings
    }

    public func languages() async -> [EarLanguage] {
      SFSpeechRecognizer.supportedLocales().compactMap { l in
        guard let r = SFSpeechRecognizer(locale: l) else { return nil }
        return EarLanguage(tag: l.identifier(.bcp47), model: r.supportsOnDeviceRecognition ? .ready : .settings)
      }
    }

    /// No app can fetch the classic recogniser's models: a keyboard's dictation language in Settings brings them.
    public func download(_ locale: String, progress: @escaping @Sendable (Double) -> Void) async throws {
      throw EarError.noModel(.settings)
    }
  }

  /// `SpeechAnalyzer` (iOS and macOS 26+): always on the device; the language's model comes from Apple once
  /// (`AssetInventory`, signed).
  @available(iOS 26.0, macOS 26.0, *)
  public final class AnalyzerEngine: SpeechEngine {
    private let lock = NSLock()
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzer: SpeechAnalyzer?
    private var converter: AVAudioConverter?
    private var target: AVAudioFormat?
    private var reading: Task<Void, Never>?

    public init() {}

    private static func tags(_ locales: [Locale]) -> [String] { locales.map { $0.identifier(.bcp47) } }

    public func supportedLocales() async -> [String] {
      let speech = Self.tags(await SpeechTranscriber.supportedLocales)
      let dictation = Self.tags(await DictationTranscriber.supportedLocales)
      return Array(Set(speech + dictation))
    }

    /// The module that hears [locale]: `SpeechTranscriber` where it has the language, `DictationTranscriber` where only
    /// it does (Russian, measured), `nil` where neither does. The same options for the model check, the download and
    /// the start, so the model checked is the model used.
    private static func module(for locale: String) async -> (any SpeechModule)? {
      let loc = Locale(identifier: locale)
      if tags(await SpeechTranscriber.supportedLocales).contains(locale) {
        return SpeechTranscriber(
          locale: loc, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
      }
      if tags(await DictationTranscriber.supportedLocales).contains(locale) {
        return DictationTranscriber(
          locale: loc, contentHints: [], transcriptionOptions: [.punctuation], reportingOptions: [.volatileResults],
          attributeOptions: [])
      }
      return nil
    }

    public func model(for locale: String) async -> EarModel {
      guard let module = await Self.module(for: locale) else { return .unsupported }
      switch await AssetInventory.status(forModules: [module]) {
      case .installed: return .ready
      case .supported, .downloading: return .download
      default: return .unsupported
      }
    }

    public func languages() async -> [EarLanguage] {
      let speech = Self.tags(await SpeechTranscriber.supportedLocales)
      let speechIn = Set(Self.tags(await SpeechTranscriber.installedLocales))
      let dictation = Self.tags(await DictationTranscriber.supportedLocales)
      let dictationIn = Set(Self.tags(await DictationTranscriber.installedLocales))
      let speechSet = Set(speech)
      var out = speech.map { EarLanguage(tag: $0, model: speechIn.contains($0) ? .ready : .download) }
      for tag in dictation where !speechSet.contains(tag) {
        out.append(EarLanguage(tag: tag, model: dictationIn.contains(tag) ? .ready : .download))
      }
      return out
    }

    /// Apple's signed model for [locale], through `AssetInventory`; its progress as it comes. Only for the person's tap.
    public func download(_ locale: String, progress: @escaping @Sendable (Double) -> Void) async throws {
      guard let module = await Self.module(for: locale) else { throw EarError.noModel(.unsupported) }
      guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else {
        // Already on the device
        progress(1)
        return
      }
      let watch = request.progress.observe(\.fractionCompleted, options: [.initial, .new]) { p, _ in
        progress(p.fractionCompleted)
      }
      defer { watch.invalidate() }
      try await request.downloadAndInstall()
      progress(1)
    }

    public func start(
      locale: String, format: AVAudioFormat, onResult: @escaping @Sendable (EarResult) -> Void,
      onEnd: @escaping @Sendable (Error?) -> Void
    ) async throws {
      guard let module = await Self.module(for: locale) else { throw EarError.noLanguage }
      // Never a download here: a model that is not on the device is the person's to get ("Get <language>")
      guard await AssetInventory.status(forModules: [module]) == .installed else {
        throw EarError.noModel(.download)
      }
      let results: Task<Void, Never>
      if let t = module as? SpeechTranscriber {
        results = Task {
          do {
            for try await r in t.results {
              onResult(EarResult(text: String(r.text.characters), settled: r.isFinal))
            }
            onEnd(nil)
          } catch { onEnd(error) }
        }
      } else if let t = module as? DictationTranscriber {
        results = Task {
          do {
            for try await r in t.results {
              onResult(EarResult(text: String(r.text.characters), settled: r.isFinal))
            }
            onEnd(nil)
          } catch { onEnd(error) }
        }
      } else {
        throw EarError.noLanguage
      }
      guard let best = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
        results.cancel()
        throw EarError.notOnDevice
      }
      let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
      let a = SpeechAnalyzer(modules: [module])
      lock.withLock {
        input = cont
        analyzer = a
        target = best
        converter = best == format ? nil : AVAudioConverter(from: format, to: best)
        reading = results
      }
      try await a.start(inputSequence: stream)
    }

    public func append(_ buffer: AVAudioPCMBuffer) {
      let (cont, conv, target) = lock.withLock { (input, converter, self.target) }
      guard let cont else { return }
      guard let conv, let target else {
        cont.yield(AnalyzerInput(buffer: buffer))
        return
      }
      let ratio = target.sampleRate / buffer.format.sampleRate
      let cap = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
      guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
      var given = false
      var err: NSError?
      conv.convert(to: out, error: &err) { _, status in
        if given {
          status.pointee = .noDataNow
          return nil
        }
        given = true
        status.pointee = .haveData
        return buffer
      }
      if err == nil, out.frameLength > 0 { cont.yield(AnalyzerInput(buffer: out)) }
    }

    public func finish() async {
      let (cont, a) = lock.withLock { (input, analyzer) }
      cont?.finish()
      try? await a?.finalizeAndFinishThroughEndOfInput()
    }

    public func cancel() {
      let (cont, a, r) = lock.withLock { () -> (AsyncStream<AnalyzerInput>.Continuation?, SpeechAnalyzer?, Task<Void, Never>?) in
        defer {
          input = nil
          analyzer = nil
          reading = nil
        }
        return (input, analyzer, reading)
      }
      cont?.finish()
      r?.cancel()
      Task { await a?.cancelAndFinishNow() }
    }
  }
#endif
