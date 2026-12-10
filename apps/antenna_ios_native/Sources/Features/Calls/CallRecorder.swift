// SPDX-License-Identifier: AGPL-3.0-only
// This device's recorder for a call recording everyone agreed to (CONTROL §43, PROTOCOL §26.8, D-176): the Flutter
// app's AntennaLocalRecorder.m (third_party/flutter_webrtc) in Swift over the WebRTC SDK the app links. It records only
// this side, at the quality the hardware captures rather than the call's bitrate, while the daemon says `recording`:
// - video: a tap on the camera's capture path (between RTCCameraVideoCapturer and the video source) gets every captured
//   frame at the capture size with its capture time, before WebRTC drops or scales anything for a weak network; black
//   frames of the camera's size while the camera is off; a frame that turned or changed size is fitted to the first
//   one (AntennaRecordingFit); HEVC where the device encodes it, otherwise H.264 High, into `mine/video.mov` with the
//   microphone;
// - audio: the microphone after WebRTC's echo cancellation and noise suppression, through the audio processing module's
//   capture post-processing tap (10 ms buffers), as 48 kHz AAC; `mine/audio.m4a` in a voice-only recording; silence
//   while the microphone is muted;
// - `mine/timing.json`: the start's wall and host clocks, every frame's capture time, the first audio buffer's arrival
//   and the daemon's clock sample of the call (`clock_in_ms`), for alignment.
// Files get Data Protection "complete" and never touch the photo library. The composed video and the PCM for alignment
// are the Flutter app's own AntennaRecordingComposer.m, compiled into this app from where it is (with
// AntennaRecordingFit.m and AntennaRecordingSwitch.m).

import AVFoundation
import Foundation
import UIKit
import WebRTC

/// This device's recorder of its own camera and microphone (a fake in tests); `nil` in the state where there is none.
@MainActor
protocol CallRecorder: AnyObject {
    /// Bytes free where recordings are kept; `nil` when unknown.
    func freeBytes() -> Int64?
    /// Records this device's microphone (and with `video` its camera) into `dir/mine`, from now on.
    func start(dir: String, video: Bool) throws
    /// Stops and finishes the files and `timing.json` with `clockInMs`. Safe when nothing records.
    func stop(clockInMs: Int64?) async
    /// The screen of this device is being captured now.
    var screenCaptured: Bool { get }
    /// The screen capture changed.
    var onScreen: ((Bool) -> Void)? { get set }
    /// The recorder stopped writing on its own in the middle (storage full, an encoder error).
    var onFailed: (() -> Void)? { get set }
    /// `left` and `right` side by side into `dir/call.mov` (`call.m4a` when neither has video); its path.
    func compose(dir: String, left: String, right: String, deltaMs: Double) async throws -> String
    /// The microphone track of `path` as mono PCM at `rate` (at most `seconds` from the start), for alignment.
    func pcm(_ path: String, rate: Int, seconds: Int) async -> [Float]?
    /// The system's share sheet for these files.
    func share(_ paths: [String])
}

/// The recorder's taps in a 1:1 call (the processed microphone, the camera's capture path) and the recorder itself are
/// on only with `-call-recording` (or the `callRecording` default) until a live call on a phone proves them; off, a
/// 1:1 call runs exactly as before and an ask to record is answered "this device cannot record".
enum CallRecordingSwitch {
    static var on: Bool {
        ProcessInfo.processInfo.arguments.contains("-call-recording") || UserDefaults.standard.bool(forKey: "callRecording")
    }
}

// MARK: the taps

/// The 1:1 call's own tracks, as the recorder reads them (mute and camera off switch a track off). Set by the peer.
final class CallLocalMedia: @unchecked Sendable {
    static let shared = CallLocalMedia()
    private let lock = NSLock()
    private var audioTrack: RTCAudioTrack?
    private var videoTrack: RTCVideoTrack?

    func set(audio: RTCAudioTrack?, video: RTCVideoTrack?) {
        lock.withLock {
            audioTrack = audio
            videoTrack = video
        }
    }

    func clear(audio: RTCAudioTrack?) {
        lock.withLock {
            if audioTrack === audio {
                audioTrack = nil
                videoTrack = nil
            }
        }
    }

    var video: RTCVideoTrack? { lock.withLock { videoTrack } }

    /// Mute and camera off switch a track off; a track that is gone counts as off.
    static func on(_ t: RTCMediaStreamTrack?) -> Bool { t != nil && t!.isEnabled && t!.readyState == .live }
    var micOn: Bool { Self.on(lock.withLock { audioTrack }) }
    var cameraOn: Bool { Self.on(lock.withLock { videoTrack }) }
}

/// Between the camera and the video source: every captured frame goes on unchanged, and to the recorder while it records.
final class CallCaptureTap: NSObject, RTCVideoCapturerDelegate {
    let source: RTCVideoSource

    init(source: RTCVideoSource) {
        self.source = source
    }

    func capturer(_ capturer: RTCVideoCapturer, didCapture frame: RTCVideoFrame) {
        source.capturer(capturer, didCapture: frame)
        RecorderWriter.current?.videoFrame(frame)
    }
}

/// The audio processing module's capture post-processing: 10 ms of the microphone after WebRTC's processing, to the
/// recorder while it records. The module holds it weakly: this one lives for the app.
final class CallMicTap: NSObject, RTCAudioCustomProcessingDelegate {
    static let shared = CallMicTap()

    nonisolated(unsafe) private static var seen = 0

    func audioProcessingInitialize(sampleRate sampleRateHz: Int, channels: Int) {
        NSLog("antenna calls: microphone tap at %ld Hz, %ld channel(s)", sampleRateHz, channels)
    }

    func audioProcessingProcess(audioBuffer: RTCAudioBuffer) {
        // The first buffer of each run in the log (whether the module hands the microphone on at all)
        if Self.seen == 0 { NSLog("antenna calls: microphone tap: %ld frames", audioBuffer.frames) }
        Self.seen = (Self.seen + 1) % 6000
        RecorderWriter.current?.audio(audioBuffer)
    }
    func audioProcessingRelease() {}
}

// MARK: the recorder

private func hostNowNs() -> Int64 {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return Int64(mach_absolute_time() * UInt64(tb.numer) / UInt64(tb.denom))
}

private func protect(_ path: String) {
    try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: path)
}

struct RecorderError: Error, LocalizedError {
    var what: String
    var errorDescription: String? { what }
}

/// The app's recorder (the Flutter app's `antenna/recorder` channel, served natively).
@MainActor
final class LocalCallRecorder: CallRecorder {
    static let shared = LocalCallRecorder()

    var onScreen: ((Bool) -> Void)?
    var onFailed: (() -> Void)?
    private var writer: RecorderWriter?
    private var screenObserver: NSObjectProtocol?

    init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: UIScreen.capturedDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.onScreen?(self.screenCaptured)
            }
        }
    }

    var screenCaptured: Bool {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes
        where scene.traitCollection.sceneCaptureState == .active {
            return true
        }
        return false
    }

    func freeBytes() -> Int64? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let v = try? support.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        else { return nil }
        return v.volumeAvailableCapacityForImportantUsage
    }

    func start(dir: String, video: Bool) throws {
        if writer != nil { throw RecorderError(what: "already recording") }
        if video, CallLocalMedia.shared.video == nil { throw RecorderError(what: "no camera track") }
        let w = try RecorderWriter(dir: dir, video: video) { [weak self] in
            Task { @MainActor in self?.onFailed?() }
        }
        writer = w
        RecorderWriter.current = w
    }

    func stop(clockInMs: Int64?) async {
        guard let w = writer else { return }
        writer = nil
        RecorderWriter.current = nil
        await w.finish(clockInMs: clockInMs)
    }

    func compose(dir: String, left: String, right: String, deltaMs: Double) async throws -> String {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            AntennaRecordingComposer.compose(in: dir, left: left, right: right, deltaMs: deltaMs) { out, err in
                if let out {
                    protect(out)
                    cont.resume(returning: out)
                } else {
                    cont.resume(throwing: err ?? RecorderError(what: "compose"))
                }
            }
        }
    }

    func pcm(_ path: String, rate: Int, seconds: Int) async -> [Float]? {
        await Task.detached(priority: .userInitiated) {
            guard let d = AntennaRecordingComposer.pcm(of: path, rate: Double(rate), seconds: Double(seconds)) else {
                return nil
            }
            return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }.value
    }

    func share(_ paths: [String]) {
        let urls = paths.map { URL(fileURLWithPath: $0) }
        if urls.isEmpty { return }
        var root: UIViewController?
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for w in scene.windows where w.isKeyWindow { root = w.rootViewController }
        }
        guard var top = root else { return }
        while let p = top.presentedViewController { top = p }
        let vc = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = top.view
        top.present(vc, animated: true)
    }
}

/// One recording's files, written on its own queue; fed by the taps on WebRTC's capture and audio threads.
final class RecorderWriter: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var live: RecorderWriter?
    /// The recording the taps feed now.
    static var current: RecorderWriter? {
        get { lock.withLock { live } }
        set { lock.withLock { live = newValue } }
    }

    let dir: String
    let video: Bool
    private let queue = DispatchQueue(label: "antenna.recorder")
    private let writer: AVAssetWriter
    private let failed: () -> Void
    // On the queue only
    private var videoIn: AVAssetWriterInput?
    private var audioIn: AVAssetWriterInput?
    private var started = false
    private var stopping = false
    private var didFail = false
    private var black: CVPixelBuffer?
    private var width = 0
    private var height = 0
    private var rotation: RTCVideoRotation = ._0
    private var fit: CIContext?
    private let startHostNs: Int64
    private let startWallMs: Int64
    private var sessionNs: Int64 = 0
    private var firstAudioNs: Int64 = -1
    private var audioRate = 0.0
    private var frames: [Int64] = []

    init(dir: String, video: Bool, failed: @escaping () -> Void) throws {
        let mine = (dir as NSString).appendingPathComponent("mine")
        try? FileManager.default.createDirectory(atPath: mine, withIntermediateDirectories: true)
        // New files take the folder's protection class
        protect(dir)
        protect(mine)
        protect((dir as NSString).appendingPathComponent("theirs"))
        let url = URL(fileURLWithPath: (mine as NSString).appendingPathComponent(video ? "video.mov" : "audio.m4a"))
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: video ? .mov : .m4a)
        self.dir = dir
        self.video = video
        self.failed = failed
        startHostNs = hostNowNs()
        startWallMs = Int64(Date().timeIntervalSince1970 * 1000)
    }

    // MARK: video

    func videoFrame(_ frame: RTCVideoFrame) {
        guard video else { return }
        let ns = frame.timeStampNs
        let rot = frame.rotation
        if !CallLocalMedia.shared.cameraOn {
            // The camera is off: black in its place, at the camera's size and time
            let w = Int(frame.width), h = Int(frame.height)
            queue.async { self.writeBlack(w, h, at: ns, rotation: rot) }
            return
        }
        guard let px = CallPixels.buffer(of: frame) else { return }
        queue.async { self.write(px, at: ns, rotation: rot) }
    }

    private func writeBlack(_ w0: Int, _ h0: Int, at ns: Int64, rotation rot0: RTCVideoRotation) {
        if stopping || w0 <= 0 || h0 <= 0 { return }
        var w = w0, h = h0, rot = rot0
        if videoIn != nil {
            // Black of the track's own size and orientation: nothing to turn or fit
            w = width
            h = height
            rot = rotation
        }
        if black == nil || CVPixelBufferGetWidth(black!) != w || CVPixelBufferGetHeight(black!) != h {
            black = AntennaBlackPixelBuffer(w, h)?.takeRetainedValue()
        }
        if let black { write(black, at: ns, rotation: rot) }
    }

    private func write(_ px: CVPixelBuffer, at ns: Int64, rotation rot: RTCVideoRotation) {
        if stopping { return }
        if videoIn == nil {
            let w = CVPixelBufferGetWidth(px), h = CVPixelBufferGetHeight(px)
            let hevc = AVAssetExportSession.allExportPresets().contains(AVAssetExportPresetHEVCHighestQuality)
            // About 4 GB an hour at 1080p30 (RECORDING §2), H.264 a half more for the same picture
            let bitsPerPixel = hevc ? 0.11 : 0.16
            let settings: [String: Any] = [
                AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
                AVVideoWidthKey: w,
                AVVideoHeightKey: h,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: Double(w * h) * 30 * bitsPerPixel,
                    AVVideoExpectedSourceFrameRateKey: 30,
                ],
            ]
            let vin = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            vin.expectsMediaDataInRealTime = true
            switch rot {
            case ._90: vin.transform = CGAffineTransform(rotationAngle: .pi / 2)
            case ._180: vin.transform = CGAffineTransform(rotationAngle: .pi)
            case ._270: vin.transform = CGAffineTransform(rotationAngle: -.pi / 2)
            default: break
            }
            guard writer.canAdd(vin) else { return }
            writer.add(vin)
            videoIn = vin
            width = w
            height = h
            rotation = rot
            addAudioInput()
            guard writer.startWriting() else {
                reportIfFailed()
                return
            }
            sessionNs = ns
            writer.startSession(atSourceTime: CMTime(value: ns, timescale: 1_000_000_000))
            started = true
        }
        guard started, let vin = videoIn, vin.isReadyForMoreMediaData else { return }
        if rot == rotation, CVPixelBufferGetWidth(px) == width, CVPixelBufferGetHeight(px) == height {
            append(px, at: ns)
            return
        }
        // The phone turned or the camera changed: turned and fitted to the track's first frame
        if fit == nil { fit = AntennaFitContext() }
        let turn = (Int(rot.rawValue) - Int(rotation.rawValue) + 360) % 360
        guard let fitted = AntennaFitPixelBuffer(px, Int32(turn), width, height, fit!)?.takeRetainedValue() else { return }
        append(fitted, at: ns)
    }

    private func append(_ px: CVPixelBuffer, at ns: Int64) {
        var fmt: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: px,
                                                           formatDescriptionOut: &fmt) == noErr, let fmt else { return }
        var t = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: ns, timescale: 1_000_000_000),
                                   decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: px,
                                                       formatDescription: fmt, sampleTiming: &t,
                                                       sampleBufferOut: &sb) == noErr, let sb else { return }
        if videoIn?.append(sb) == true {
            frames.append((ns - sessionNs) / 1000)
        } else {
            reportIfFailed()
        }
    }

    private func addAudioInput() {
        if audioIn != nil { return }
        var acl = AudioChannelLayout()
        acl.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 48000.0,
            AVEncoderBitRateKey: 128_000,
            AVChannelLayoutKey: Data(bytes: &acl, count: MemoryLayout<AudioChannelLayout>.size),
        ]
        let ain = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        ain.expectsMediaDataInRealTime = true
        if writer.canAdd(ain) {
            writer.add(ain)
            audioIn = ain
        }
    }

    // MARK: audio

    /// 10 ms of the microphone after WebRTC's processing, without a timestamp of its own: stamped with the host clock on
    /// arrival less its own length (the tap runs right after capture). The module's samples are 16-bit values in
    /// floats; the first channel, scaled to ±1, or silence while the microphone is muted.
    func audio(_ buffer: RTCAudioBuffer) {
        let n = buffer.frames
        if n == 0 || buffer.channels == 0 { return }
        let rate = Double(n) * 100
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)),
              let dst = pcm.floatChannelData?[0] else { return }
        pcm.frameLength = AVAudioFrameCount(n)
        if CallLocalMedia.shared.micOn {
            let src = buffer.rawBuffer(forChannel: 0)
            for i in 0..<n { dst[i] = src[i] / 32768 }
        } else {
            for i in 0..<n { dst[i] = 0 }
        }
        Self.appendAudio(pcm, rate: rate, to: self)
    }

    /// For tests: a float buffer of the microphone as the tap would hand it on (silence while muted).
    func audio(_ pcm: AVAudioPCMBuffer) {
        if !CallLocalMedia.shared.micOn, let d = pcm.floatChannelData {
            for c in 0..<Int(pcm.format.channelCount) {
                for i in 0..<Int(pcm.frameLength) { d[c][i] = 0 }
            }
        }
        Self.appendAudio(pcm, rate: pcm.format.sampleRate, to: self)
    }

    private static func appendAudio(_ pcm: AVAudioPCMBuffer, rate: Double, to w: RecorderWriter) {
        let ns = hostNowNs() - Int64(Double(pcm.frameLength) / rate * 1e9)
        var desc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: pcm.format.streamDescription,
                                             layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                             extensions: nil, formatDescriptionOut: &desc) == noErr, let desc
        else { return }
        var t = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(rate)),
                                   presentationTimeStamp: CMTime(value: ns, timescale: 1_000_000_000),
                                   decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
                                   makeDataReadyCallback: nil, refcon: nil, formatDescription: desc,
                                   sampleCount: CMItemCount(pcm.frameLength), sampleTimingEntryCount: 1,
                                   sampleTimingArray: &t, sampleSizeEntryCount: 0, sampleSizeArray: nil,
                                   sampleBufferOut: &sb) == noErr, let sb,
              CMSampleBufferSetDataBufferFromAudioBufferList(sb, blockBufferAllocator: kCFAllocatorDefault,
                                                             blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0,
                                                             bufferList: pcm.audioBufferList) == noErr
        else { return }
        w.queue.async { w.writeAudio(sb, at: ns, rate: rate) }
    }

    private func writeAudio(_ sb: CMSampleBuffer, at ns: Int64, rate: Double) {
        if stopping { return }
        if !video, !started {
            addAudioInput()
            guard writer.startWriting() else {
                reportIfFailed()
                return
            }
            sessionNs = ns
            writer.startSession(atSourceTime: CMTime(value: ns, timescale: 1_000_000_000))
            started = true
        }
        guard started, ns >= sessionNs, let ain = audioIn, ain.isReadyForMoreMediaData else { return }
        if firstAudioNs < 0 {
            firstAudioNs = ns
            audioRate = rate
        }
        if !ain.append(sb) { reportIfFailed() }
    }

    /// The writer gave up in the middle: said once, which stops the recording for everyone. On the queue.
    private func reportIfFailed() {
        if didFail || writer.status != .failed { return }
        didFail = true
        failed()
    }

    // MARK: the end

    func finish(clockInMs: Int64?) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                self.stopping = true
                let timing: [String: Any] = [
                    "v": 1,
                    "start_wall_ms": self.startWallMs + (self.started ? (self.sessionNs - self.startHostNs) / 1_000_000 : 0),
                    "session_host_ns": self.sessionNs,
                    "frames_us": self.frames,
                    "audio_first_us": self.firstAudioNs >= 0 ? (self.firstAudioNs - self.sessionNs) / 1000 : -1,
                    "audio_rate": self.audioRate,
                    "audio_stamp": "arrival",
                    "clock_in_ms": clockInMs.map { $0 as Any } ?? NSNull(),
                ]
                let w = self.writer
                let dir = self.dir
                self.black = nil
                self.fit = nil
                let done = {
                    let mine = (dir as NSString).appendingPathComponent("mine")
                    let tp = (mine as NSString).appendingPathComponent("timing.json")
                    if let json = try? JSONSerialization.data(withJSONObject: timing) {
                        try? json.write(to: URL(fileURLWithPath: tp), options: .atomic)
                    }
                    protect(tp)
                    protect(w.outputURL.path)
                    cont.resume()
                }
                if !self.started {
                    w.cancelWriting()
                    done()
                    return
                }
                self.videoIn?.markAsFinished()
                self.audioIn?.markAsFinished()
                w.finishWriting { done() }
            }
        }
    }
}
