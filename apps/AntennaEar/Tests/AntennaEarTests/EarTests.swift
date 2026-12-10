// SPDX-License-Identifier: AGPL-3.0-only
// The ear's rules without a microphone: language choice, backoff, settled and unsettled words, retry and give-up, the
// 2-second wait at the stop, and a cancel that keeps nothing; the language chip (another language mid-take, a recorded
// take heard again from its file), a model that is never fetched without the person, and the per-chat language memory.
// A fake engine stands for Apple's.
import AVFoundation
import XCTest

@testable import AntennaEar

final class FakeEngine: SpeechEngine, @unchecked Sendable {
  var locales = ["en-US", "ru-RU", "de-DE"]
  /// Where each language's model is; `.ready` when not named.
  var models: [String: EarModel] = [:]
  /// Languages offered beyond [locales] (the classic recogniser's Settings-only ones).
  var more: [EarLanguage] = []
  /// Every download asked for: only ever the person's tap.
  var downloads: [String] = []
  var starts: [String] = []
  var appended = 0
  var appendedFrames = 0
  var finished = 0
  var cancelled = 0
  /// Starts that fail with an error at once (as the classic recogniser with Siri & Dictation off).
  var failAtStart = 0
  /// `finish` answers with these settled words, then ends.
  var lastWords: String?
  /// `finish` never ends (an engine that hangs).
  var hangs = false
  var onResult: (@Sendable (EarResult) -> Void)?
  var onEnd: (@Sendable (Error?) -> Void)?

  func supportedLocales() async -> [String] { locales }

  func start(
    locale: String, format: AVAudioFormat, onResult: @escaping @Sendable (EarResult) -> Void,
    onEnd: @escaping @Sendable (Error?) -> Void
  ) async throws {
    starts.append(locale)
    self.onResult = onResult
    self.onEnd = onEnd
    if failAtStart > 0 {
      failAtStart -= 1
      onEnd(NSError(domain: "kLSRErrorDomain", code: 201))
    }
  }

  func append(_ buffer: AVAudioPCMBuffer) {
    appended += 1
    appendedFrames += Int(buffer.frameLength)
  }

  func model(for locale: String) async -> EarModel { models[locale] ?? .ready }

  func languages() async -> [EarLanguage] { locales.map { EarLanguage(tag: $0, model: models[$0] ?? .ready) } + more }

  func download(_ locale: String, progress: @escaping @Sendable (Double) -> Void) async throws {
    downloads.append(locale)
    progress(1)
    models[locale] = .ready
  }

  func finish() async {
    finished += 1
    if hangs { return }
    if let w = lastWords { onResult?(EarResult(text: w, settled: true, confidence: 0.8)) }
    onEnd?(nil)
  }

  func cancel() { cancelled += 1 }

  func hear(_ text: String, settled: Bool, confidence: Double = 0.9) {
    onResult?(EarResult(text: text, settled: settled, confidence: confidence))
  }
}

let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!

@MainActor
func settle() async {
  for _ in 0..<20 { await Task.yield() }
}

final class EarLocaleTests: XCTestCase {
  func testTheSameTagThenTheLanguagesMainRegionNeverAnotherLanguage() {
    let have = ["en-US", "en-GB", "ru-RU", "es-MX", "es-ES", "pt-BR"]
    XCTAssertEqual(EarLocale.choose(wanted: ["en-GB"], supported: have), "en-GB")
    XCTAssertEqual(EarLocale.choose(wanted: ["en_AE"], supported: have), "en-US", "a region without a model (measured)")
    XCTAssertEqual(EarLocale.choose(wanted: ["ru"], supported: have), "ru-RU")
    XCTAssertEqual(EarLocale.choose(wanted: ["es-AR"], supported: have), "es-ES")
    XCTAssertEqual(EarLocale.choose(wanted: ["pt-PT"], supported: have), "pt-BR")
    XCTAssertEqual(EarLocale.choose(wanted: ["de-AT", "ru-UA"], supported: have), "ru-RU", "the next wanted language")
    XCTAssertNil(EarLocale.choose(wanted: ["de-DE", "fr"], supported: have))
    XCTAssertEqual(EarLocale.choose(wanted: ["sv-FI"], supported: ["sv-SE"]), "sv-SE", "any region of the language")
    XCTAssertEqual(EarLocale.normalize("zh_hans_cn"), "zh-hans-CN")
  }
}

final class BackoffTests: XCTestCase {
  func testWaitsGrowToTheCapAndStopAfterTheLastAttempt() {
    var b = Backoff(base: .milliseconds(250), factor: 2, cap: .milliseconds(600), maxAttempts: 3)
    XCTAssertEqual(b.next(), .milliseconds(250))
    XCTAssertEqual(b.next(), .milliseconds(500))
    XCTAssertEqual(b.next(), .milliseconds(600))
    XCTAssertNil(b.next(), "no fourth attempt: never a tight loop")
    b.reset()
    XCTAssertEqual(b.next(), .milliseconds(250))
  }
}

final class TranscriptTests: XCTestCase {
  func testUnsettledWordsAreReplacedSettledOnesAppendedEmptyOnesDropped() {
    var b = TranscriptBuilder(lang: "ru-RU")
    XCTAssertEqual(b.apply(EarResult(text: "mee", settled: false))?.settled, false)
    XCTAssertNil(b.apply(EarResult(text: "mee", settled: false)), "the same words: nothing to tell")
    XCTAssertEqual(b.apply(EarResult(text: "Meet at six", settled: true, confidence: 0.9))?.text, "Meet at six")
    XCTAssertEqual(b.volatile, "")
    // Measured: the dictation model settles an empty Russian "yes" at silent gaps
    XCTAssertNil(b.apply(EarResult(text: " ", settled: true)))
    XCTAssertNil(b.apply(EarResult(text: ".", settled: true)))
    _ = b.apply(EarResult(text: "by the door", settled: true, confidence: 0.5))
    let t = b.transcript!
    XCTAssertEqual(t.text, "Meet at six by the door")
    XCTAssertEqual(t.lang, "ru-RU")
    XCTAssertEqual(t.confidence, (0.9 * 11 + 0.5 * 11) / 22, accuracy: 0.001)
    b.clear()
    XCTAssertNil(b.transcript)
  }
}

@MainActor
final class EarTests: XCTestCase {
  func testWordsGoToTheWindowAndTheStopReturnsTheSettledOnes() async throws {
    let e = FakeEngine()
    var told: [EarWords] = []
    let ear = Ear(engine: e) { told.append($0) }
    try await ear.start(wanted: ["en-AE"], format: format)
    XCTAssertEqual(e.starts, ["en-US"])
    e.hear("see", settled: false)
    e.hear("See you at six", settled: true)
    await settle()
    XCTAssertEqual(told.map(\.text), ["see", "See you at six"])
    XCTAssertEqual(told.map(\.settled), [false, true])
    e.lastWords = "by the north entrance"
    let t = await ear.stop(timeout: .seconds(2))
    XCTAssertEqual(t?.text, "See you at six by the north entrance", "the last settled words after the stop")
    XCTAssertEqual(e.finished, 1)
  }

  func testTheStopWaitsAtMostItsTimeout() async throws {
    let e = FakeEngine()
    e.hangs = true
    let ear = Ear(engine: e) { _ in }
    try await ear.start(wanted: ["en"], format: format)
    e.hear("hello there", settled: true)
    await settle()
    let t0 = ContinuousClock.now
    let t = await ear.stop(timeout: .milliseconds(200))
    XCTAssertLessThan(ContinuousClock.now - t0, .seconds(1))
    XCTAssertEqual(t?.text, "hello there")
  }

  func testAStoppedEngineIsRetriedWithBackoffThenTheTakeHasNoWords() async throws {
    let e = FakeEngine()
    e.failAtStart = 10
    var waits: [Duration] = []
    let ear = Ear(engine: e, backoff: Backoff(maxAttempts: 3), sleep: { waits.append($0) }) { _ in }
    try await ear.start(wanted: ["en"], format: format)
    for _ in 0..<10 { await settle() }
    XCTAssertEqual(e.starts.count, 4, "the first start and three retries, never a loop")
    XCTAssertEqual(waits, [.milliseconds(250), .milliseconds(500), .seconds(1)])
    let t = await ear.stop(timeout: .milliseconds(50))
    XCTAssertNil(t)
  }

  func testAResultResetsTheBackoff() async throws {
    let e = FakeEngine()
    var waits: [Duration] = []
    let ear = Ear(engine: e, backoff: Backoff(maxAttempts: 2), sleep: { waits.append($0) }) { _ in }
    try await ear.start(wanted: ["en"], format: format)
    e.onEnd?(nil)  // the engine stopped by itself (the classic one's minute)
    await settle()
    e.hear("still here", settled: true)
    await settle()
    e.onEnd?(nil)
    await settle()
    XCTAssertEqual(waits, [.milliseconds(250), .milliseconds(250)])
    XCTAssertEqual(e.starts.count, 3)
    _ = await ear.stop(timeout: .milliseconds(50))
  }

  func testACancelKeepsNothingAndLateWordsAreIgnored() async throws {
    let e = FakeEngine()
    var told: [EarWords] = []
    let ear = Ear(engine: e) { told.append($0) }
    try await ear.start(wanted: ["en"], format: format)
    e.hear("the gate code is 4417", settled: true)
    await settle()
    ear.cancel()
    XCTAssertEqual(e.cancelled, 1)
    e.hear("late words", settled: true)
    await settle()
    XCTAssertEqual(told.map(\.text), ["the gate code is 4417"])
    let t = await ear.stop()
    XCTAssertNil(t, "nothing of the cancelled take")
  }

  func testNoLanguageNoStart() async {
    let e = FakeEngine()
    e.locales = ["ja-JP"]
    let ear = Ear(engine: e) { _ in }
    do {
      try await ear.start(wanted: ["en", "ru"], format: format)
      XCTFail("started without a language")
    } catch {
      XCTAssertEqual(error as? EarError, .noLanguage)
    }
    XCTAssertTrue(e.starts.isEmpty)
  }
}

/// A take as the recorder writes it: AAC in MPEG-4 audio, mono, 24 kHz, 32 kbit/s, [seconds] of a quiet tone.
func recordedTake(seconds: Double) throws -> URL {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("take-\(UUID().uuidString).m4a")
  let settings: [String: Any] = [
    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000,
  ]
  let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
  let frames = AVAudioFrameCount(seconds * 24_000)
  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames)!
  buffer.frameLength = frames
  for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = 0.1 * sin(Float(i) * 2 * .pi * 220 / 24_000) }
  try file.write(from: buffer)
  return url
}

@MainActor
final class LanguageChipTests: XCTestCase {
  func testAMissingModelIsNeverFetchedByTheEar() async throws {
    let e = FakeEngine()
    e.models = ["ru-RU": .download]
    let ear = Ear(engine: e) { _ in }
    do {
      try await ear.start(wanted: ["ru"], format: format)
      XCTFail("listened without the model")
    } catch {
      XCTAssertEqual(error as? EarError, .noModel(.download))
    }
    XCTAssertEqual(ear.lang, "ru-RU", "the window can say which language is missing")
    XCTAssertEqual(ear.model, .download)
    XCTAssertTrue(e.starts.isEmpty)
    // Another language and back: still nothing fetched by the ear
    try await ear.relisten(in: "en")
    XCTAssertEqual(e.starts, ["en-US"])
    do {
      try await ear.relisten(in: "ru-RU")
      XCTFail("listened without the model")
    } catch {
      XCTAssertEqual(error as? EarError, .noModel(.download))
    }
    XCTAssertEqual(e.downloads, [], "a download is the person's tap, never the ear's")
    // The person's tap fetched it: the same language again listens
    try await e.download("ru-RU") { _ in }
    try await ear.relisten(in: "ru-RU")
    XCTAssertEqual(e.starts, ["en-US", "ru-RU"])
    XCTAssertEqual(ear.model, .ready)
    _ = await ear.stop(timeout: .milliseconds(50))
  }

  func testAnotherLanguageMidTakeDropsTheOldWordsAndHearsTheNewOnes() async throws {
    let e = FakeEngine()
    var told: [EarWords] = []
    let ear = Ear(engine: e) { told.append($0) }
    try await ear.start(wanted: ["en-US"], format: format)
    e.hear("free yet", settled: true)
    await settle()
    let old = e.onResult
    try await ear.relisten(in: "ru")
    XCTAssertEqual(e.cancelled, 1, "the old language's engine run stops")
    XCTAssertEqual(e.starts, ["en-US", "ru-RU"])
    XCTAssertEqual(ear.lang, "ru-RU")
    old?(EarResult(text: "late english", settled: true))
    e.hear("vstretimsya v shest", settled: true)
    await settle()
    XCTAssertEqual(told.map(\.text), ["free yet", "vstretimsya v shest"], "late words of the old language are ignored")
    XCTAssertEqual(told.last?.lang, "ru-RU")
    let t = await ear.stop(timeout: .milliseconds(200))
    XCTAssertEqual(t?.text, "vstretimsya v shest", "only the new language's words")
    XCTAssertEqual(t?.lang, "ru-RU")
    do {
      try await ear.relisten(in: "en")
      XCTFail("a stopped take listened again")
    } catch {
      XCTAssertEqual(error as? EarError, .notListening)
    }
  }

  func testARecordedTakeIsHeardAgainFromItsFileWhichNeverChanges() async throws {
    let url = try recordedTake(seconds: 3)
    defer { try? FileManager.default.removeItem(at: url) }
    let before = try Data(contentsOf: url)
    let e = FakeEngine()
    e.lastWords = "vstretimsya v shest u severnogo vhoda"
    let ear = Ear(engine: e) { _ in }
    let t = try await ear.recognise(file: url, in: "ru")
    XCTAssertEqual(e.starts, ["ru-RU"])
    XCTAssertEqual(t?.text, "vstretimsya v shest u severnogo vhoda")
    XCTAssertEqual(t?.lang, "ru-RU")
    XCTAssertEqual(e.finished, 1)
    XCTAssertGreaterThan(e.appended, 1, "read in pieces")
    // AAC frames its audio with a priming delay: the whole take is read, give or take a frame of 1024 samples
    XCTAssertEqual(Double(e.appendedFrames), 3 * 24_000, accuracy: 2048, "the whole take, from its start")
    XCTAssertEqual(try Data(contentsOf: url), before, "the voice file itself never changes")
  }

  func testAFilePassOfAMissingModelFetchesNothingAndReadsNothing() async throws {
    let url = try recordedTake(seconds: 1)
    defer { try? FileManager.default.removeItem(at: url) }
    let e = FakeEngine()
    e.models = ["ru-RU": .download]
    let ear = Ear(engine: e) { _ in }
    do {
      _ = try await ear.recognise(file: url, in: "ru-RU")
      XCTFail("heard without the model")
    } catch {
      XCTAssertEqual(error as? EarError, .noModel(.download))
    }
    XCTAssertEqual(e.downloads, [])
    XCTAssertEqual(e.appended, 0)
  }

  func testASettingsOnlyLanguageSaysSoAndNeverStarts() async throws {
    let e = FakeEngine()
    e.locales = ["en-US"]
    e.more = [EarLanguage(tag: "ru-RU", model: .settings)]
    e.models = ["ru-RU": .settings]
    let ear = Ear(engine: e) { _ in }
    try await ear.start(wanted: ["en"], format: format)
    do {
      try await ear.relisten(in: "ru")
      XCTFail("listened without the model")
    } catch {
      XCTAssertEqual(error as? EarError, .noModel(.settings))
    }
    XCTAssertEqual(e.starts, ["en-US"])
    XCTAssertEqual(e.downloads, [])
  }
}

final class EarLanguageMemoryTests: XCTestCase {
  private var suite = ""
  private var defaults: UserDefaults!

  override func setUp() {
    suite = "antenna-ear-test-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suite)!
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suite)
  }

  func testEachChatStartsInItsOwnLastLanguageThenTheFallbacks() {
    let m = EarLanguageMemory(defaults: defaults)
    XCTAssertNil(m.language(for: "link-a"))
    XCTAssertEqual(m.wanted(chat: "link-a", then: ["en_US", "ru"]), ["en-US", "ru"], "the first time: the device's")
    m.remember("ru_RU", for: "link-a")
    m.remember("en-GB", for: "link-b")
    XCTAssertEqual(m.language(for: "link-a"), "ru-RU")
    XCTAssertEqual(m.wanted(chat: "link-a", then: ["en-US", "ru-RU"]), ["ru-RU", "en-US"], "the chat's own first, once")
    XCTAssertEqual(m.wanted(chat: "link-b", then: ["en-US"]), ["en-GB", "en-US"])
    XCTAssertEqual(m.wanted(chat: nil, then: ["en-US"]), ["en-US"], "a take without a chat has no memory")
    m.remember("en-US", for: "link-a")
    XCTAssertEqual(m.language(for: "link-a"), "en-US", "the last one used")
    // Kept on the phone across starts of the app
    XCTAssertEqual(EarLanguageMemory(defaults: defaults).language(for: "link-a"), "en-US")
    m.forget("link-a")
    XCTAssertNil(m.language(for: "link-a"))
    XCTAssertEqual(m.language(for: "link-b"), "en-GB")
  }

  func testItIsBoundedAndIgnoresWhatIsNotAChatOrALanguage() {
    let m = EarLanguageMemory(defaults: defaults)
    for i in 0..<(EarLanguageMemory.limit + 10) { m.remember("de-DE", for: "link-\(i)") }
    XCTAssertNil(m.language(for: "link-0"), "the oldest are forgotten first")
    XCTAssertEqual(m.language(for: "link-\(EarLanguageMemory.limit + 9)"), "de-DE")
    XCTAssertEqual((defaults.array(forKey: "antenna.voice-text.languages") ?? []).count, EarLanguageMemory.limit)
    m.remember("x", for: "link-z")
    m.remember(String(repeating: "a", count: 36), for: "link-z")
    m.remember("ru-RU", for: "")
    XCTAssertNil(m.language(for: "link-z"))
    XCTAssertNil(m.language(for: ""))
    // Damaged data is read as nothing, never as a language
    defaults.set(["link-q", 5, ["link-r"]], forKey: "antenna.voice-text.languages")
    XCTAssertNil(m.language(for: "link-q"))
    m.remember("ru-RU", for: "link-q")
    XCTAssertEqual(m.language(for: "link-q"), "ru-RU")
  }
}
