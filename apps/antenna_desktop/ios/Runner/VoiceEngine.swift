// SPDX-License-Identifier: AGPL-3.0-only
// Voice messages on the iPhone (D-165 as built) without Flutter: records with AVAudioRecorder and plays with
// AVAudioPlayer, and hears the words while recording (D-223). Shared by the Flutter Runner's channel (AntennaVoice.swift,
// `antenna/voice`) and the native iPhone app (apps/antenna_ios_native, whose project.yml names this file by path).
// The screens draw everything; this file records, plays and reports through its `on…` closures, on the main actor.
//
// - The microphone (AVAudioApplication, iOS 17), asked on first use with Info.plist's NSMicrophoneUsageDescription.
// - `start`: AAC in MPEG-4 audio (`.m4a`), mono, 24 kHz, 32 kbit/s, the session in play-and-record. The loudness goes
//   to `onLevel` about 20 times a second (0…1 from the meter's dB) and is kept for `stop`, which gives the length and
//   the levels. `cancel` stops and deletes the file. Refused (`busy`) while a call is on: the call has the microphone
//   and the session.
// - `play`, `pause`, `resume`, `seek`, `setRate`, `stopPlaying`: one AVAudioPlayer with its rate on (1.5× and 2× keep
//   the pitch); `onPlayback` every 100 ms and at every stop. Through the speaker (the playback category, which keeps
//   playing with the screen locked: the audio background mode is in Info.plist), and through the earpiece while the
//   proximity sensor says the phone is at the ear (play-and-record without the speaker, as the Phone app routes). A
//   call or another app's audio (`interruptionNotification`) and unplugged headphones (`oldDeviceUnavailable`) pause
//   it, as the system's players do; nothing resumes by itself. Refused while a call is on.
// - `takeAudio`, `releaseAudio`: a video message played with sound (D-213) takes the same session as a voice message
//   being played (other apps' audio pauses), and hands it back the same way. Refused (`busy`) while a call is on.
// Handing the session back (`deactivate`, the one place for voice and video messages) leaves it mixable (`playback`
// with `mixWithOthers`, what muted circles need) and tells the other apps they may play again; never while a video
// message is being recorded (VideoNoteEngine holds the session then).
// Silent under UI tests (`-UITestsMuted YES` or `STILLBYTE_TEST_MUTED=1`): the player's volume is 0.
// The words while recording (D-223, experimental, off by default): `canTranscribe` says whether this iPhone recognises
// speech on the device (the shared AntennaEar package, never a server). `start(listen:)` also taps the microphone with
// an AVAudioEngine beside the recorder and feeds the ear; `onTranscript` hears the words; `stop` waits at most 2 s for
// the last settled words; `cancel` drops them. Without `listen` nothing of this runs. The language (LIVE-TRANSCRIPT §4):
// first the one last used in that chat (kept on the phone, `EarLanguageMemory`), then the keyboard's, the app's and the
// system's; `onListening` says which one and whether its model is on the phone (`ready`, `download`, `settings`,
// `unsupported`). `languages`, `relisten`, `recognise` and `download` (only on the person's tap) as their comments say.
// Never a server.
import AVFoundation
import AntennaEar
import CallKit
import UIKit

@MainActor
final class VoiceEngine: NSObject {
  static let shared = VoiceEngine()

  /// A refusal: `busy`, `not_recording`, `not_playable`, `no_language`, `not_recognised`, `settings` or
  /// `download_failed` (`network`, `space`, `other`), with what happened.
  struct Failure: Error {
    let code: String
    let message: String
  }

  /// A finished take.
  struct Take {
    var durationMs: Int
    /// The loudness, 0…1, about 20 a second.
    var levels: [Double]
    /// The settled words, when the take was listened to.
    var transcript: EarTranscript?
  }

  /// Where the player is.
  struct Playback: Equatable {
    var id: String
    var positionMs: Int
    var durationMs: Int
    var playing: Bool
    var ended: Bool
  }

  /// A language the ear listens in, named in the app's language.
  struct Language: Equatable {
    /// The BCP 47 tag.
    var lang: String
    /// `Russian (Russia)`.
    var name: String
    /// `Russian`, for sentences.
    var language: String
    /// `ready`, `download`, `settings`, `unsupported`.
    var model: String
  }

  var onLevel: ((Double) -> Void)?
  var onTranscript: ((EarWords) -> Void)?
  var onListening: ((Language) -> Void)?
  var onPlayback: ((Playback) -> Void)?
  var onDownload: ((String, Double) -> Void)?

  private let calls = CXCallObserver()

  private var recorder: AVAudioRecorder?
  private var meter: Timer?
  private var levels: [Double] = []

  // The ear of the take being recorded (D-223), only with `listen`; its chat and the app's language
  private var ear: Ear?
  private var tapEngine: AVAudioEngine?
  private var takeChat: String?
  private var takeUi: String?
  // A stopped take heard again from its file (the language chip)
  private var fileEar: Ear?
  private let languageMemory = EarLanguageMemory()

  private var player: AVAudioPlayer?
  private var playingId: String?
  private var ticker: Timer?
  private var rate: Float = 1
  private var nearEar = false
  private var observing = false

  static var muted: Bool {
    UserDefaults.standard.bool(forKey: "UITestsMuted")
      || ProcessInfo.processInfo.environment["STILLBYTE_TEST_MUTED"] == "1"
  }

  /// Follows interruptions, route changes and the proximity sensor; once.
  func observeSystem() {
    if observing { return }
    observing = true
    let nc = NotificationCenter.default
    nc.addObserver(
      self, selector: #selector(interrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
    nc.addObserver(
      self, selector: #selector(routeChanged(_:)), name: AVAudioSession.routeChangeNotification, object: nil)
    nc.addObserver(
      self, selector: #selector(proximityChanged), name: UIDevice.proximityStateDidChangeNotification, object: nil)
  }

  // MARK: permission

  /// `granted`, `denied` or `undetermined`.
  static func permission() -> String {
    switch AVAudioApplication.shared.recordPermission {
    case .granted: return "granted"
    case .denied: return "denied"
    default: return "undetermined"
    }
  }

  nonisolated static func requestPermission(_ done: @escaping @MainActor @Sendable (Bool) -> Void) {
    AVAudioApplication.requestRecordPermission { ok in
      Task { @MainActor in done(ok) }
    }
  }

  static func openSettings() {
    if let url = URL(string: UIApplication.openSettingsURLString) {
      UIApplication.shared.open(url)
    }
  }

  static let busy = Failure(code: "busy", message: "a call has the microphone and the audio")
  static let recordingNow = Failure(code: "busy", message: "a take is being recorded")

  func inCall() -> Bool {
    calls.calls.contains { !$0.hasEnded }
  }

  /// A take is being recorded.
  var isRecording: Bool { recorder != nil }

  /// A take is being listened to: `relisten` has something to switch.
  var isListening: Bool { ear != nil && recorder != nil }

  // MARK: recording

  /// Starts a take into [url]; with [listen] (the app's language) its words are heard too, in [chat]'s language first.
  func start(_ url: URL, listen: String? = nil, chat: String? = nil) throws(Failure) {
    try startRecording(url)
    if let lang = listen, !lang.isEmpty { startEar(lang, chat: chat) }
  }

  private func startRecording(_ url: URL) throws(Failure) {
    if inCall() { throw Self.busy }
    stopPlayer(ended: false)
    cancelRecording()
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
      try session.setActive(true)
      let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 24_000,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 32_000,
        AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
      ]
      let r = try AVAudioRecorder(url: url, settings: settings)
      r.isMeteringEnabled = true
      guard r.record() else {
        deactivate()
        throw Failure(code: "not_recording", message: "the recorder did not start")
      }
      recorder = r
      levels = []
      let t = Timer(timeInterval: 0.05, repeats: true) { _ in
        Task { @MainActor in VoiceEngine.shared.sampleLevel() }
      }
      RunLoop.main.add(t, forMode: .common)
      meter = t
    } catch let f as Failure {
      throw f
    } catch {
      deactivate()
      throw Failure(code: "not_recording", message: (error as NSError).domain)
    }
  }

  /// Stops the take: its length and loudness, and its words when it was listened to (at most 2 s more for them).
  func stop() async -> Take {
    let ear = self.ear
    // Its chat before the tap stops (stopEar forgets it)
    let chat = takeChat
    stopEar()
    var take = stopRecording()
    guard let ear else { return take }
    if let t = await ear.stop(timeout: .seconds(2)) {
      take.transcript = t
      // The language these words were heard in is this chat's from now on
      if let chat { languageMemory.remember(t.lang, for: chat) }
    }
    return take
  }

  /// Stops the take and deletes it, with its words.
  func cancel() {
    ear?.cancel()
    ear = nil
    fileEar?.cancel()
    fileEar = nil
    stopEar()
    cancelRecording()
  }

  // MARK: the words (D-223)

  /// Whether this iPhone recognises speech on the device (the ear asks for the speech permission once where the
  /// classic recogniser needs it).
  static func canTranscribe() async -> Bool {
    await EarEngines.canRecognise()
  }

  /// Listens to the take beside the recorder: an input tap feeds the ear; its words go to `onTranscript`. Any failure
  /// leaves the take without words, never without sound. The language: [chat]'s last one, then the keyboard's, then
  /// the app's ([lang]), then the system's.
  private func startEar(_ lang: String, chat: String?) {
    let ear = Ear(engine: EarEngines.best()) { w in
      Task { @MainActor in VoiceEngine.shared.onTranscript?(w) }
    }
    let engine = AVAudioEngine()
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else { return }
    input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in ear.append(buffer) }
    do {
      engine.prepare()
      try engine.start()
    } catch {
      input.removeTap(onBus: 0)
      return
    }
    self.ear = ear
    tapEngine = engine
    takeChat = chat
    takeUi = lang
    let wanted = languageMemory.wanted(chat: chat, then: Self.keyboardLanguages() + [lang] + Locale.preferredLanguages)
    Task { @MainActor in
      do {
        try await ear.start(wanted: wanted, format: format)
        VoiceEngine.shared.tellListening(ear)
      } catch EarError.noModel {
        // Its model is not on the phone: the screen says so and offers to get it (never fetched by itself); the tap and
        // the ear stay for `relisten` once it is in
        VoiceEngine.shared.tellListening(ear)
      } catch {
        // No language or not on the device: this take has no words
        if VoiceEngine.shared.ear === ear { VoiceEngine.shared.stopEar() }
      }
    }
  }

  /// The keyboards' languages, the first one first (dictation listens in the keyboard's language).
  private static func keyboardLanguages() -> [String] {
    UITextInputMode.activeInputModes.compactMap { $0.primaryLanguage }
      .filter { $0 != "emoji" && $0 != "dictation" && $0.first?.isLetter == true }
  }

  /// [tag]'s name in the app's language [ui] (`Russian (Russia)`), and the language's alone (`Russian`) for sentences.
  private static func names(_ tag: String, ui: String?) -> (String, String) {
    let shown = Locale(identifier: ui ?? Locale.preferredLanguages.first ?? "en")
    let full = shown.localizedString(forIdentifier: tag) ?? tag
    let lang = Locale(identifier: tag).language.languageCode?.identifier ?? tag
    return (full, shown.localizedString(forLanguageCode: lang) ?? full)
  }

  private static func described(_ lang: String, model: EarModel, ui: String?) -> Language {
    let (full, short) = names(lang, ui: ui)
    return Language(lang: lang, name: full, language: short, model: model.rawValue)
  }

  /// Says which language the take listens in and whether its model is on the phone.
  private func tellListening(_ ear: Ear) {
    guard self.ear === ear, let lang = ear.lang else { return }
    onListening?(Self.described(lang, model: ear.model ?? .ready, ui: takeUi))
  }

  /// Every language this phone recognises on the device or can fetch, named in the app's language [ui].
  static func languages(ui: String?) async -> [Language] {
    await EarEngines.offered().map { described($0.tag, model: $0.model, ui: ui) }
  }

  /// The language chip while recording: the rest of the take in [tag] (the screen drops the words heard so far and
  /// hears the whole take again from its file once it stops). Remembered as the chat's language.
  func relisten(_ tag: String) async throws(Failure) -> Language {
    guard let ear = self.ear, recorder != nil else {
      throw Failure(code: "not_recording", message: "no take is listened to")
    }
    do {
      try await ear.relisten(in: tag)
    } catch EarError.noModel {
      // Said below: the screen offers to get it
    } catch {
      throw Failure(code: "no_language", message: "\(error)")
    }
    guard let lang = ear.lang, let model = ear.model else {
      throw Failure(code: "no_language", message: "no language")
    }
    if let chat = takeChat { languageMemory.remember(lang, for: chat) }
    return Self.described(lang, model: model, ui: takeUi)
  }

  /// The language chip once stopped: the take's file heard again in [tag], on the device; the file is only read. One
  /// pass at a time: a newer pick or a cancel ends the one before.
  func recognise(_ url: URL, _ tag: String, chat: String?, ui: String?) async throws(Failure)
    -> (Language, EarTranscript?)
  {
    if recorder != nil { throw Self.recordingNow }
    fileEar?.cancel()
    let ear = Ear(engine: EarEngines.best()) { _ in }
    fileEar = ear
    defer { if fileEar === ear { fileEar = nil } }
    var heard: EarTranscript?
    do {
      heard = try await ear.recognise(file: url, in: tag)
    } catch EarError.noModel {
      // Said below: the screen offers to get it
    } catch EarError.noLanguage {
      throw Failure(code: "no_language", message: "no language")
    } catch {
      throw Failure(code: "not_recognised", message: (error as NSError).domain)
    }
    guard let lang = ear.lang, let model = ear.model else {
      throw Failure(code: "no_language", message: "no language")
    }
    if let chat { languageMemory.remember(lang, for: chat) }
    return (Self.described(lang, model: model, ui: ui), heard)
  }

  /// "Get <language>": Apple's model for [lang], fetched only now, on the person's tap; progress to `onDownload`.
  func download(_ lang: String) async throws(Failure) {
    do {
      try await EarEngines.best().download(lang) { p in
        Task { @MainActor in VoiceEngine.shared.onDownload?(lang, p) }
      }
    } catch EarError.noModel(let m) where m == .settings {
      throw Failure(code: "settings", message: "a keyboard's dictation language in Settings")
    } catch {
      throw Failure(code: "download_failed", message: Self.downloadFailure(error))
    }
  }

  /// What the person can do about a failed download: `network` (Wi-Fi or mobile data), `space`, or `other`.
  private static func downloadFailure(_ error: Error) -> String {
    var e: NSError? = error as NSError
    while let n = e {
      if n.domain == NSURLErrorDomain { return "network" }
      if n.domain == NSCocoaErrorDomain && n.code == NSFileWriteOutOfSpaceError { return "space" }
      if n.domain == NSPOSIXErrorDomain && n.code == Int(ENOSPC) { return "space" }
      e = n.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return "other"
  }

  /// The tap stops (the ear keeps what it heard until `stop` or `cancel`).
  private func stopEar() {
    if let e = tapEngine {
      e.inputNode.removeTap(onBus: 0)
      e.stop()
    }
    tapEngine = nil
    ear = nil
    takeChat = nil
  }

  private func sampleLevel() {
    guard let r = recorder, r.isRecording else { return }
    r.updateMeters()
    // The meter's dB (−160…0) as 0…1 over the range speech uses (−50…0 dB)
    let db = Double(r.averagePower(forChannel: 0))
    let v = max(0, min(1, (db + 50) / 50))
    levels.append(v)
    onLevel?(v)
  }

  private func stopRecording() -> Take {
    meter?.invalidate()
    meter = nil
    guard let r = recorder else { return Take(durationMs: 0, levels: levels) }
    let ms = Int((r.currentTime * 1000).rounded())
    r.stop()
    recorder = nil
    deactivate()
    return Take(durationMs: ms, levels: levels)
  }

  private func cancelRecording() {
    meter?.invalidate()
    meter = nil
    guard let r = recorder else { return }
    r.stop()
    r.deleteRecording()
    recorder = nil
    levels = []
    deactivate()
  }

  // MARK: playing

  /// Plays [url] as [id] at [rate] from [from] seconds.
  func play(_ url: URL, id: String, rate: Double = 1, from: TimeInterval = 0) throws(Failure) {
    if inCall() { throw Self.busy }
    if recorder != nil { throw Self.busy }
    self.rate = Float(rate)
    stopPlayer(ended: false)
    // The phone locked while voice messages play one after another: the next one's file is closed to the app until
    // the unlock (`completeUnlessOpen`, D-164 as amended 2026-12-06). Nothing plays and nothing is said: the person
    // is not looking, and the message is there when the phone is unlocked
    if !UIApplication.shared.isProtectedDataAvailable {
      report()
      return
    }
    do {
      let p = try AVAudioPlayer(contentsOf: url)
      p.delegate = self
      p.enableRate = true
      p.rate = self.rate
      p.volume = Self.muted ? 0 : 1
      p.prepareToPlay()
      p.currentTime = min(from, p.duration)
      player = p
      playingId = id
      UIDevice.current.isProximityMonitoringEnabled = true
      nearEar = UIDevice.current.proximityState
      activatePlayback()
      p.play()
      startTicker()
      report()
    } catch {
      throw Failure(code: "not_playable", message: (error as NSError).domain)
    }
  }

  func pause() {
    player?.pause()
    stopTicker()
    report()
  }

  func resume() throws(Failure) {
    if inCall() { throw Self.busy }
    if let p = player {
      activatePlayback()
      p.play()
      startTicker()
    }
    report()
  }

  func seek(ms: Int) {
    if let p = player {
      p.currentTime = min(max(0, Double(ms) / 1000), p.duration)
    }
    report()
  }

  func setRate(_ rate: Double) {
    self.rate = Float(rate)
    player?.rate = self.rate
  }

  func stopPlaying() {
    stopPlayer(ended: false)
  }

  /// The id of the voice message being played (or paused), if any.
  var currentId: String? { playingId }

  /// A video message played with sound takes the session as a voice message does.
  func takeAudio() throws(Failure) {
    if inCall() { throw Self.busy }
    activatePlayback()
  }

  /// A voice message playing or being recorded keeps the session; it is handed back when it ends.
  func releaseAudio() {
    if player == nil && recorder == nil { deactivate() }
  }

  /// The speaker, or the earpiece while the phone is at the ear.
  private func activatePlayback() {
    let session = AVAudioSession.sharedInstance()
    do {
      if nearEar {
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
        try session.overrideOutputAudioPort(.none)
      } else {
        try session.setCategory(.playback, mode: .spokenAudio, options: [])
      }
      try session.setActive(true)
    } catch {
      NSLog("antenna: voice: audio session: %@", (error as NSError).domain)
    }
  }

  private func stopPlayer(ended: Bool) {
    stopTicker()
    let id = playingId
    let duration = player?.duration ?? 0
    player?.stop()
    player = nil
    playingId = nil
    UIDevice.current.isProximityMonitoringEnabled = false
    nearEar = false
    if let id = id {
      onPlayback?(
        Playback(
          id: id, positionMs: ended ? Int(duration * 1000) : 0, durationMs: Int(duration * 1000), playing: false,
          ended: true))
      deactivate()
    }
  }

  private func startTicker() {
    stopTicker()
    let t = Timer(timeInterval: 0.1, repeats: true) { _ in
      Task { @MainActor in VoiceEngine.shared.report() }
    }
    RunLoop.main.add(t, forMode: .common)
    ticker = t
  }

  private func stopTicker() {
    ticker?.invalidate()
    ticker = nil
  }

  private func report() {
    guard let p = player, let id = playingId else { return }
    onPlayback?(
      Playback(
        id: id, positionMs: Int(p.currentTime * 1000), durationMs: Int(p.duration * 1000), playing: p.isPlaying,
        ended: false))
  }

  /// The session back to the other apps: mixable again for muted video messages, then inactive with the others told.
  /// Not while a video message is recorded (its recorder holds the session).
  func deactivate() {
    if VideoNoteEngine.shared.isRecording { return }
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
    try? session.setActive(false, options: .notifyOthersOnDeactivation)
  }

  // MARK: the system

  // The system posts these on any thread: read them there, act on the main actor.
  @objc nonisolated private func interrupted(_ n: Notification) {
    guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
      AVAudioSession.InterruptionType(rawValue: raw) == .began
    else { return }
    // A call or another app: pause, and say so; the recorder keeps what it has
    Task { @MainActor in VoiceEngine.shared.pauseForSystem(recording: true) }
  }

  @objc nonisolated private func routeChanged(_ n: Notification) {
    guard let raw = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
      AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable
    else { return }
    // Headphones out: never on to the speaker by surprise
    Task { @MainActor in VoiceEngine.shared.pauseForSystem(recording: false) }
  }

  @objc nonisolated private func proximityChanged() {
    Task { @MainActor in VoiceEngine.shared.followProximity() }
  }

  private func pauseForSystem(recording: Bool) {
    player?.pause()
    stopTicker()
    report()
    if recording { recorder?.pause() }
  }

  private func followProximity() {
    guard let p = player, p.isPlaying else { return }
    let near = UIDevice.current.proximityState
    if near == nearEar { return }
    nearEar = near
    let at = p.currentTime
    activatePlayback()
    // A new category can stop the player: on from where it was
    if !p.isPlaying {
      p.currentTime = at
      p.play()
    }
  }
}

extension VoiceEngine: AVAudioPlayerDelegate {
  // Only for the player that finished: another may have started since
  nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    let done = ObjectIdentifier(player)
    Task { @MainActor in VoiceEngine.shared.finished(done) }
  }

  nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
    let done = ObjectIdentifier(player)
    Task { @MainActor in VoiceEngine.shared.finished(done) }
  }

  private func finished(_ done: ObjectIdentifier) {
    if let p = player, ObjectIdentifier(p) == done { stopPlayer(ended: true) }
  }
}
