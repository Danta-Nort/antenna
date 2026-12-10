// SPDX-License-Identifier: AGPL-3.0-only
// Picture in Picture for a video call and the camera in the background (CALLS.md §2.12; the Flutter app's
// lib/host/call_pip.dart with the vendored plugin's AntennaPip.m, ported): once the contact's video arrives, the system
// shows it in a small window when the app goes to the background (AVPictureInPictureVideoCallViewController, iOS 15+),
// fed frame by frame into a sample buffer layer. The camera keeps running there where iOS allows it (multitasking
// camera access with the `voip` background mode); where the capture session is interrupted the contact is told
// "paused".

import AVFoundation
import AVKit
import UIKit
import WebRTC

/// The small window's picture: the contact's frames into an `AVSampleBufferDisplayLayer`, turned by each frame's
/// rotation (a phone sends its camera's buffers as they are, with the turn beside them) and filling the window. The
/// window takes the shape of the contact's video (`onSize`: the size as shown, the rotation applied), as FaceTime's
/// and Signal's do, so no band shows in either orientation.
final class PipFrameView: UIView, RTCVideoRenderer {
    private let display = AVSampleBufferDisplayLayer()
    private var rotation = 0
    /// The contact's video size as shown (width and height swapped for a quarter turn), on the main thread.
    var onSize: (CGSize) -> Void = { _ in }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        display.videoGravity = .resizeAspectFill
        layer.addSublayer(display)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        place()
    }

    /// The layer over the whole view, turned: a quarter turn swaps its own width and height.
    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let quarter = rotation % 180 != 0
        display.bounds = CGRect(x: 0, y: 0, width: quarter ? bounds.height : bounds.width,
                                height: quarter ? bounds.width : bounds.height)
        display.position = CGPoint(x: bounds.midX, y: bounds.midY)
        display.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(rotation) * .pi / 180))
        CATransaction.commit()
    }

    /// WebRTC's renderer adapter gives the size with the frame's rotation applied.
    func setSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        DispatchQueue.main.async { [weak self] in self?.onSize(size) }
    }

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame, let pb = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer else { return }
        let turn = frame.rotation.rawValue
        if turn != rotation {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.rotation != turn else { return }
                self.rotation = turn
                self.place()
            }
        }
        var fmt: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fmt) == noErr,
              let fmt else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fmt,
                                                       sampleTiming: &timing, sampleBufferOut: &sb) == noErr,
              let sb else { return }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(atts) > 0 {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        DispatchQueue.main.async { [display] in
            if display.status == .failed { display.flush() }
            display.enqueue(sb)
        }
    }
}

@MainActor
final class SystemCallPip: NSObject, CallPip, AVPictureInPictureControllerDelegate {
    private var onCameraPaused: (Bool) -> Void = { _ in }
    private var controller: AVPictureInPictureController?
    private var frames: PipFrameView?
    private var content: AVPictureInPictureVideoCallViewController?
    /// The contact's video size as shown, from the frames.
    private var contactSize: CGSize?
    private var track: RTCVideoTrack?
    private var observers: [NSObjectProtocol] = []

    func listen(onCameraPaused: @escaping (Bool) -> Void) {
        self.onCameraPaused = onCameraPaused
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.onCameraPaused(true) }
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: nil,
                                        queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onCameraPaused(false) }
        })
    }

    func start(_ peer: CallPeer) async {
        // The camera in the background (`keepCamera`) waits for a phone to prove it, as the recorder's taps do
        if CallRecordingSwitch.on, let s = (peer as? WebRTCPeer)?.cameraSession { Self.keepCamera(s) }
        guard AVPictureInPictureController.isPictureInPictureSupported(), let p = peer as? WebRTCPeer,
              let remote = p.remoteVideo, let source = p.remoteVideoView else { return }
        let view = PipFrameView()
        let content = AVPictureInPictureVideoCallViewController()
        // The window takes the contact's shape (a phone's portrait, a turned phone, a computer's 16:9), as FaceTime's
        // and Signal's do: the first size before the controller is made (a size changed on an idle controller kept
        // the window from opening on the device), a later one while the window shows or as it opens
        view.onSize = { [weak self, weak content] size in
            guard let self, let content else { return }
            self.contactSize = size
            if self.controller?.isPictureInPictureActive ?? false, content.preferredContentSize != size {
                content.preferredContentSize = size
            }
        }
        remote.add(view)
        for _ in 0..<20 where contactSize == nil { try? await Task.sleep(for: .milliseconds(50)) }
        content.preferredContentSize = contactSize ?? CGSize(width: 1080, height: 1920)
        NSLog("antenna calls: picture in picture size %.0fx%.0f", content.preferredContentSize.width,
              content.preferredContentSize.height)
        view.frame = content.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        content.view.addSubview(view)
        let c = AVPictureInPictureController(contentSource: .init(activeVideoCallSourceView: source,
                                                                   contentViewController: content))
        c.canStartPictureInPictureAutomaticallyFromInline = true
        self.content = content
        c.delegate = self
        controller = c
        frames = view
        track = remote
    }

    /// The camera in the background: multitasking camera access, which iOS gives an app with `voip` in its background
    /// modes (AntennaPip.m's `keepCamera`); where it is not there the session is interrupted and the contact is told
    /// "paused". Whether it is on now.
    @discardableResult
    static func keepCamera(_ s: AVCaptureSession) -> Bool {
        guard s.isMultitaskingCameraAccessSupported else { return false }
        if !s.isMultitaskingCameraAccessEnabled {
            s.beginConfiguration()
            s.isMultitaskingCameraAccessEnabled = true
            s.commitConfiguration()
        }
        return s.isMultitaskingCameraAccessEnabled
    }

    // The window's start and end, in the log (a start that fails says why)
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            if let size = contactSize, let content, content.preferredContentSize != size {
                content.preferredContentSize = size
            }
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        NSLog("antenna calls: picture in picture started")
    }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        NSLog("antenna calls: picture in picture failed: %@", (error as NSError).description)
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        NSLog("antenna calls: picture in picture stopped")
    }

    func stop() async {
        controller?.stopPictureInPicture()
        if let frames { track?.remove(frames) }
        controller = nil
        content = nil
        contactSize = nil
        frames = nil
        track = nil
    }
}
