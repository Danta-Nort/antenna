// SPDX-License-Identifier: AGPL-3.0-only
// Video messages (round ones, D-213) without Flutter: a round video recorded with the phone's own camera stack. Shared
// by the Flutter Runner's channel (AntennaVideoNote.swift, `antenna/videonote`, which shows the live picture through a
// Flutter texture) and the native iPhone app (apps/antenna_ios_native, whose project.yml names this file by path, and
// which shows it in a layer). The screens draw everything (the circle, the ring, the bar); this file records and reports.
//
// - The camera (AVCaptureDevice) and the microphone (AVAudioApplication) together, asked on first use with Info.plist's
//   NSCameraUsageDescription and NSMicrophoneUsageDescription; after a no, the app's page in Settings.
// - `start`: an AVCaptureSession (720p, the front camera unless `front` is false) and the microphone; every frame is
//   turned upright (portrait for each camera: VideoNoteOrientation; never mirrored), its centre square cut and scaled
//   to 720 × 720 (Core Image, into a pool of IOSurface buffers), handed to the preview ([VideoNoteRecorder.latestFrame])
//   and appended to an AVAssetWriter: H.264 High profile, about 2 Mbit/s (the hardware encoder), AAC mono 44.1 kHz
//   64 kbit/s, MPEG-4 with the index at the front (`shouldOptimizeForNetworkUse`). The writer's session starts at the
//   first frame; sound before it is dropped. The audio session is play-and-record while it records (the capture
//   session does not touch it) and is handed back after through voice messages' own `VoiceEngine.deactivate`. Refused
//   (`busy`) while a call is on.
// - `flip`: the other camera's input swapped in, in one configuration of the running session: the writer goes on, the
//   file is one take.
// - `stop` → its length: the inputs finished, the file written whole. `cancel`: stopped and deleted.
// - `onEnded` (its length): the take reached 60 s, or the system interrupted the camera (a call, the app sent to the
//   background), and the file was finished by itself.
// - `muted`: the app runs under UI tests (`-UITestsMuted YES` or `STILLBYTE_TEST_MUTED=1`): players stay at volume 0.
import AVFoundation
import CallKit
import CoreImage
import UIKit

@MainActor
final class VideoNoteEngine {
  static let shared = VideoNoteEngine()

  struct Failure: Error {
    let code: String
    let message: String
  }

  private let calls = CXCallObserver()
  /// The take being recorded.
  private(set) var recorder: VideoNoteRecorder?

  /// The take finished by itself (the limit, or the system took the camera): its length; the file is whole.
  var onEnded: ((Int) -> Void)?
  /// A new frame is ready for the preview (`recorder?.latestFrame()`), on the main thread.
  var onFrame: (() -> Void)?

  /// A take is being recorded: the audio session is the recorder's.
  var isRecording: Bool { recorder != nil }

  static var muted: Bool {
    UserDefaults.standard.bool(forKey: "UITestsMuted")
      || ProcessInfo.processInfo.environment["STILLBYTE_TEST_MUTED"] == "1"
  }

  // MARK: permission

  /// Both allowed: `granted`; either refused (or restricted): `denied`; otherwise `undetermined`.
  static func permission() -> String {
    let camera = AVCaptureDevice.authorizationStatus(for: .video)
    let mic = AVAudioApplication.shared.recordPermission
    if camera == .denied || camera == .restricted || mic == .denied { return "denied" }
    if camera == .authorized && mic == .granted { return "granted" }
    return "undetermined"
  }

  /// The system's questions, the camera's first, each only once.
  nonisolated static func requestPermission(_ done: @escaping @Sendable (Bool) -> Void) {
    AVCaptureDevice.requestAccess(for: .video) { camera in
      AVAudioApplication.requestRecordPermission { mic in
        done(camera && mic)
      }
    }
  }

  static func openSettings() {
    if let url = URL(string: UIApplication.openSettingsURLString) {
      UIApplication.shared.open(url)
    }
  }

  // MARK: recording

  static let busy = Failure(code: "busy", message: "a call has the camera, the microphone and the audio")

  /// Starts a take into [url]; `done` with the camera it uses (`true`: the front one), or a failure.
  func start(_ url: URL, front: Bool, _ done: @escaping (Result<Bool, Failure>) -> Void) {
    if calls.calls.contains(where: { !$0.hasEnded }) { return done(.failure(Self.busy)) }
    if let old = recorder {
      old.cancel {}
      release(old)
    }
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker, .allowBluetoothHFP])
      try session.setActive(true)
    } catch {
      return done(.failure(Failure(code: "not_recording", message: (error as NSError).domain)))
    }
    let r = VideoNoteRecorder(url: url, front: front)
    recorder = r
    r.onFrame = { [weak self] in self?.onFrame?() }
    r.onEnded = { ms in
      Task { @MainActor in
        VideoNoteEngine.shared.ended(r, ms: ms)
      }
    }
    r.start { error, front in
      Task { @MainActor in
        if let error = error {
          VideoNoteEngine.shared.release(r)
          done(.failure(Failure(code: "not_recording", message: error)))
        } else {
          done(.success(front))
        }
      }
    }
  }

  /// The other camera; `done` with the one in use (`true`: the front one).
  func flip(_ done: @escaping (Bool) -> Void) {
    guard let r = recorder else { return done(true) }
    r.flip { front in
      Task { @MainActor in done(front) }
    }
  }

  /// Finishes the take; `done` with its length, ms (0: nothing usable was written).
  func stop(_ done: @escaping (Int) -> Void) {
    guard let r = recorder else { return done(0) }
    r.stop { ms in
      Task { @MainActor in
        VideoNoteEngine.shared.release(r)
        done(ms)
      }
    }
  }

  /// Stops the take and deletes its file.
  func cancel(_ done: @escaping () -> Void) {
    guard let r = recorder else { return done() }
    r.cancel {
      Task { @MainActor in
        VideoNoteEngine.shared.release(r)
        done()
      }
    }
  }

  /// The take finished by itself (the limit, or the system took the camera): the file is whole.
  private func ended(_ r: VideoNoteRecorder, ms: Int) {
    guard recorder === r else { return }
    release(r)
    onEnded?(ms)
  }

  /// The recorder goes and the audio session is handed back.
  private func release(_ r: VideoNoteRecorder) {
    guard recorder === r else { return }
    recorder = nil
    r.onEnded = nil
    r.onFrame = nil
    // Handed back the one way voice messages do it
    VoiceEngine.shared.deactivate()
  }
}

/// One take: the capture session, the square cut and the writer. The session is started, reconfigured and stopped on
/// [sessionQueue] (its blocking calls never run on the queue that delivers frames); frames, sound and the writer live
/// on [queue], the capture outputs' delegate queue; the latest frame is read by the preview (a Flutter texture on the
/// raster thread, or the native app's layer on the main thread) under [lock].
final class VideoNoteRecorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
  AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable
{
  /// The side of the square file.
  static let side = 720
  /// The longest take.
  static let maxSeconds = 60.0

  private let queue = DispatchQueue(label: "antenna.videonote", qos: .userInitiated)
  private let sessionQueue = DispatchQueue(label: "antenna.videonote.session", qos: .userInitiated)
  private let session = AVCaptureSession()
  private let videoOut = AVCaptureVideoDataOutput()
  private let audioOut = AVCaptureAudioDataOutput()
  private var videoIn: AVCaptureDeviceInput?
  /// The connection [orient] turned last and the angle it started at (a flip makes a new connection).
  private var turned: AVCaptureConnection?
  private var startAngle: CGFloat = 0
  /// The size of the camera's frames has been logged (once per camera; on [queue]).
  private var frameLogged = false
  private let url: URL
  private var front: Bool
  /// A new frame is ready for the preview ([latestFrame]); called on the main thread.
  var onFrame: (() -> Void)?
  var onEnded: ((Int) -> Void)?

  private var writer: AVAssetWriter?
  private var videoInput: AVAssetWriterInput?
  private var audioInput: AVAssetWriterInput?
  private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
  private var startTime: CMTime?
  private var lastTime = CMTime.zero
  /// The camera warms up (its first frames, the other camera's after a flip): its first frames are black and its
  /// exposure then climbs for a moment (measured on an iPhone 15 Pro Max: 2 of 255, then 12–15, 29–38 at 0.2 s,
  /// 40 at 0.5 s, 45–64 at 1 s; the camera does not report it as adjusting). Frames are not written while still near
  /// black or while their brightness still climbs fast, for at most [warmMax] from the first one, so a circle never
  /// starts (or loops) on a black or dark frame and its first frame, the poster, is a picture. A dark room is recorded
  /// as it is once that time has passed. The file and its sound start at the first frame all the same (what is said
  /// at once is kept): the first written picture is stamped at the file's start and covers the warm-up.
  private var warming = true
  private var warmFrom: CMTime?
  /// The last few warming frames' brightness, newest last.
  private var warmSeen: [Double] = []
  /// A picture has been written (the first one is stamped at the file's start).
  private var videoStarted = false
  static let warmMax = 0.6
  /// Mean brightness (0…255) under which a warming frame counts as black (a warming camera's frame: about 2).
  static let darkMean = 12.0
  private var finishing = false
  private var finished = false
  private var waiters: [(Int) -> Void] = []

  private let ci = CIContext(options: [.cacheIntermediates: false])
  private var pool: CVPixelBufferPool?
  private let lock = NSLock()
  private var latest: CVPixelBuffer?

  init(url: URL, front: Bool) {
    self.url = url
    self.front = front
    super.init()
  }

  /// The latest square frame (720 × 720, BGRA, IOSurface-backed), upright and not mirrored.
  func latestFrame() -> CVPixelBuffer? {
    lock.lock()
    defer { lock.unlock() }
    return latest
  }

  // MARK: control

  func start(_ done: @escaping (String?, Bool) -> Void) {
    sessionQueue.async {
      do {
        try self.configure()
        try self.makeWriter()
      } catch {
        done("\(error)", self.front)
        return
      }
      // Again once committed: the connection may only exist now
      self.orient()
      NotificationCenter.default.addObserver(
        self, selector: #selector(self.interrupted(_:)), name: AVCaptureSession.wasInterruptedNotification,
        object: self.session)
      NotificationCenter.default.addObserver(
        self, selector: #selector(self.interrupted(_:)), name: AVCaptureSession.runtimeErrorNotification,
        object: self.session)
      self.session.startRunning()
      done(self.session.isRunning ? nil : "the camera did not start", self.front)
    }
  }

  func flip(_ done: @escaping (Bool) -> Void) {
    sessionQueue.async {
      let want = !self.front
      guard self.session.isRunning, let cam = Self.camera(front: want), let input = try? AVCaptureDeviceInput(device: cam)
      else {
        done(self.front)
        return
      }
      self.session.beginConfiguration()
      if let old = self.videoIn { self.session.removeInput(old) }
      if self.session.canAddInput(input) {
        self.session.addInput(input)
        self.videoIn = input
        self.front = want
      } else if let old = self.videoIn, self.session.canAddInput(old) {
        self.session.addInput(old)
      }
      self.orient()
      self.session.commitConfiguration()
      self.orient()
      self.queue.async {
        self.frameLogged = false
        self.warming = true
        self.warmFrom = nil
        self.warmSeen = []
      }
      done(self.front)
    }
  }

  func stop(_ done: @escaping (Int) -> Void) {
    queue.async { self.finish(done) }
  }

  func cancel(_ done: @escaping () -> Void) {
    queue.async {
      self.finishing = true
      self.finished = true
      NotificationCenter.default.removeObserver(self)
      if self.writer?.status == .writing { self.writer?.cancelWriting() }
      try? FileManager.default.removeItem(at: self.url)
      self.clearFrame()
      self.sessionQueue.async {
        if self.session.isRunning { self.session.stopRunning() }
        done()
      }
    }
  }

  // MARK: on the queue

  private static func camera(front: Bool) -> AVCaptureDevice? {
    AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: front ? .front : .back)
      ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: front ? .back : .front)
  }

  private enum Failure: Error { case noCamera, noInput, noOutput, noWriter }

  private func configure() throws {
    session.beginConfiguration()
    defer { session.commitConfiguration() }
    // The audio session is ours (play-and-record, set by the channel): the capture session leaves it alone
    session.automaticallyConfiguresApplicationAudioSession = false
    if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
    guard let cam = Self.camera(front: front) else { throw Failure.noCamera }
    front = cam.position == .front
    let input = try AVCaptureDeviceInput(device: cam)
    guard session.canAddInput(input) else { throw Failure.noInput }
    session.addInput(input)
    videoIn = input
    if let mic = AVCaptureDevice.default(for: .audio), let micIn = try? AVCaptureDeviceInput(device: mic),
      session.canAddInput(micIn)
    {
      session.addInput(micIn)
    }
    videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    videoOut.alwaysDiscardsLateVideoFrames = true
    videoOut.setSampleBufferDelegate(self, queue: queue)
    guard session.canAddOutput(videoOut) else { throw Failure.noOutput }
    session.addOutput(videoOut)
    audioOut.setSampleBufferDelegate(self, queue: queue)
    if session.canAddOutput(audioOut) { session.addOutput(audioOut) }
    orient()
  }

  /// Upright (portrait) frames, never mirrored: the file is what the camera saw; the window mirrors the preview. The
  /// angle is a quarter turn on from where each new connection starts, not a fixed 90: the iPhone 17's front camera
  /// starts elsewhere (VideoNoteOrientation, T-42).
  private func orient() {
    guard let c = videoOut.connection(with: .video) else {
      NSLog("antenna: circle: no video connection yet")
      return
    }
    if c !== turned {
      turned = c
      startAngle = c.videoRotationAngle
    }
    let angle = VideoNoteOrientation.portrait(startAngle: startAngle)
    if c.isVideoRotationAngleSupported(angle) {
      if c.videoRotationAngle != angle {
        c.videoRotationAngle = angle
        NSLog(
          "antenna: circle: %@ camera turned %.0f (it started at %.0f)", front ? "front" : "back", angle, startAngle)
      }
    } else {
      NSLog("antenna: circle: the camera cannot turn %.0f (it started at %.0f)", angle, startAngle)
    }
    if c.isVideoMirroringSupported {
      c.automaticallyAdjustsVideoMirroring = false
      c.isVideoMirrored = false
    }
  }

  private func makeWriter() throws {
    try? FileManager.default.removeItem(at: url)
    let w = try AVAssetWriter(outputURL: url, fileType: .mp4)
    w.shouldOptimizeForNetworkUse = true
    let side = Self.side
    let video = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: side,
        AVVideoHeightKey: side,
        AVVideoCompressionPropertiesKey: [
          AVVideoAverageBitRateKey: 2_000_000,
          AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
          AVVideoExpectedSourceFrameRateKey: 30,
          AVVideoMaxKeyFrameIntervalKey: 60,
        ],
      ])
    video.expectsMediaDataInRealTime = true
    let attrs: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: side,
      kCVPixelBufferHeightKey as String: side,
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
      kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: attrs)
    let audio = AVAssetWriterInput(
      mediaType: .audio,
      outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVNumberOfChannelsKey: 1,
        AVSampleRateKey: 44_100,
        AVEncoderBitRateKey: 64_000,
      ])
    audio.expectsMediaDataInRealTime = true
    guard w.canAdd(video), w.canAdd(audio) else { throw Failure.noWriter }
    w.add(video)
    w.add(audio)
    var p: CVPixelBufferPool?
    CVPixelBufferPoolCreate(
      nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 6] as CFDictionary, attrs as CFDictionary, &p)
    pool = p
    writer = w
    videoInput = video
    audioInput = audio
    self.adaptor = adaptor
  }

  func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
    if output === videoOut {
      videoFrame(sb)
    } else {
      audioSample(sb)
    }
  }

  private func videoFrame(_ sb: CMSampleBuffer) {
    guard !finishing, let src = CMSampleBufferGetImageBuffer(sb), let out = square(src) else { return }
    if !frameLogged {
      frameLogged = true
      let w = CVPixelBufferGetWidth(src)
      let h = CVPixelBufferGetHeight(src)
      NSLog(
        "antenna: circle: frames %dx%d%@", w, h, VideoNoteOrientation.upright(width: w, height: h) ? "" : ", sideways")
    }
    let t = CMSampleBufferGetPresentationTimeStamp(sb)
    lock.lock()
    latest = out
    lock.unlock()
    if let ping = onFrame {
      DispatchQueue.main.async { ping() }
    }
    guard let input = videoInput, let adaptor = adaptor, begin(at: t), let start = startTime else {
      return
    }
    if CMTimeGetSeconds(CMTimeSubtract(t, start)) >= Self.maxSeconds {
      finishByItself()
      return
    }
    if warming {
      let from = warmFrom ?? t
      warmFrom = from
      let mean = Self.meanBrightness(src)
      // Still climbing: more than 15 % over the last three frames (a tenth of a second)
      let climbing = warmSeen.count >= 3 && mean > warmSeen[warmSeen.count - 3] * 1.15 + 1
      warmSeen.append(mean)
      if warmSeen.count > 4 { warmSeen.removeFirst() }
      if CMTimeGetSeconds(CMTimeSubtract(t, from)) < Self.warmMax,
        mean < Self.darkMean || climbing || warmSeen.count < 3 || videoIn?.device.isAdjustingExposure == true
      {
        return
      }
      warming = false
    }
    // The first picture from the file's start (the sound has run since then); after a flip the last one stays
    if input.isReadyForMoreMediaData, adaptor.append(out, withPresentationTime: videoStarted ? t : start) {
      lastTime = t
      videoStarted = true
    }
  }

  private func audioSample(_ sb: CMSampleBuffer) {
    let t = CMSampleBufferGetPresentationTimeStamp(sb)
    guard !finishing, begin(at: t), let start = startTime, let input = audioInput, input.isReadyForMoreMediaData
    else { return }
    if CMTimeCompare(t, start) < 0 { return }
    input.append(sb)
  }

  /// The file starts at the first sample of either kind: the microphone is usually up before the camera, and what is
  /// said from the first moment is kept (the first picture is stamped at this start). True while it is being written.
  private func begin(at t: CMTime) -> Bool {
    guard let w = writer else { return false }
    if startTime == nil {
      guard w.status == .unknown, w.startWriting() else { return false }
      w.startSession(atSourceTime: t)
      startTime = t
    }
    return w.status == .writing
  }

  /// The mean brightness of a BGRA frame, 0…255, from a sparse grid of its pixels.
  private static func meanBrightness(_ b: CVPixelBuffer) -> Double {
    guard CVPixelBufferGetPixelFormatType(b) == kCVPixelFormatType_32BGRA else { return 255 }
    CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(b) else { return 255 }
    let w = CVPixelBufferGetWidth(b)
    let h = CVPixelBufferGetHeight(b)
    let row = CVPixelBufferGetBytesPerRow(b)
    let p = base.assumingMemoryBound(to: UInt8.self)
    var sum = 0.0
    var n = 0
    for y in stride(from: h / 32, to: h, by: max(1, h / 16)) {
      for x in stride(from: w / 32, to: w, by: max(1, w / 16)) {
        let o = y * row + x * 4
        sum += 0.114 * Double(p[o]) + 0.587 * Double(p[o + 1]) + 0.299 * Double(p[o + 2])
        n += 1
      }
    }
    return n == 0 ? 255 : sum / Double(n)
  }

  /// The centre square of [src], scaled to the file's side, in a buffer of the pool.
  private func square(_ src: CVPixelBuffer) -> CVPixelBuffer? {
    guard let pool = pool else { return nil }
    var out: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let dst = out else { return nil }
    let w = CGFloat(CVPixelBufferGetWidth(src))
    let h = CGFloat(CVPixelBufferGetHeight(src))
    let s = min(w, h)
    let crop = CGRect(x: (w - s) / 2, y: (h - s) / 2, width: s, height: s)
    let k = CGFloat(Self.side) / s
    let image = CIImage(cvPixelBuffer: src)
      .cropped(to: crop)
      .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
      .transformed(by: CGAffineTransform(scaleX: k, y: k))
    ci.render(
      image, to: dst, bounds: CGRect(x: 0, y: 0, width: Self.side, height: Self.side),
      colorSpace: CGColorSpaceCreateDeviceRGB())
    return dst
  }

  /// The length written so far.
  private var durationMs: Int {
    guard let start = startTime else { return 0 }
    return max(0, Int((CMTimeGetSeconds(CMTimeSubtract(lastTime, start)) * 1000).rounded()))
  }

  /// Finish the file; every caller is told its length once it is whole.
  private func finish(_ done: @escaping (Int) -> Void) {
    if finished {
      done(durationMs)
      return
    }
    waiters.append(done)
    if finishing { return }
    finishing = true
    NotificationCenter.default.removeObserver(self)
    sessionQueue.async {
      if self.session.isRunning { self.session.stopRunning() }
    }
    let ms = durationMs
    // Let go while the camera still warmed up: no picture, no file (too short to send anyway)
    guard let w = writer, w.status == .writing, videoStarted else {
      writer?.cancelWriting()
      complete(0)
      return
    }
    videoInput?.markAsFinished()
    audioInput?.markAsFinished()
    w.endSession(atSourceTime: lastTime)
    w.finishWriting { [self] in
      queue.async { self.complete(w.status == .completed ? ms : 0) }
    }
  }

  private func complete(_ ms: Int) {
    finished = true
    clearFrame()
    let all = waiters
    waiters = []
    for w in all { w(ms) }
  }

  private func clearFrame() {
    lock.lock()
    latest = nil
    lock.unlock()
  }

  /// The limit, or the system took the camera: the file is finished and the window told.
  private func finishByItself() {
    finish { [weak self] ms in self?.onEnded?(ms) }
  }

  @objc private func interrupted(_ n: Notification) {
    queue.async { self.finishByItself() }
  }
}
