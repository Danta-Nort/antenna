// SPDX-License-Identifier: AGPL-3.0-only
// A participant's picture in a group call's tile: each frame WebRTC delivers goes into the view's own
// AVSampleBufferDisplayLayer, the way the Picture in Picture window draws it (CallPip.swift, AntennaPip.m). Unlike a
// Metal view it has no drawable of its own to size, keeps drawing in the background, and follows the tile's size as
// SwiftUI lays the grid out. A decoder's I420 frame (VP8) is copied into NV12 first.

import AVFoundation
import UIKit
import WebRTC

/// One frame's pixels as a pixel buffer: the frame's own (a camera, the hardware decoder) or an I420 frame copied into
/// NV12 (video range).
enum CallPixels {
    static func buffer(of frame: RTCVideoFrame) -> CVPixelBuffer? {
        if let b = frame.buffer as? RTCCVPixelBuffer { return b.pixelBuffer }
        let i420 = frame.buffer.toI420()
        let w = Int(i420.width), h = Int(i420.height)
        var out: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        guard w > 0, h > 0, CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                                attrs as CFDictionary, &out) == kCVReturnSuccess, let px = out
        else { return nil }
        CVPixelBufferLockBaseAddress(px, [])
        defer { CVPixelBufferUnlockBaseAddress(px, []) }
        if let y = CVPixelBufferGetBaseAddressOfPlane(px, 0)?.assumingMemoryBound(to: UInt8.self) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(px, 0)
            for r in 0..<h { memcpy(y + r * stride, i420.dataY + r * Int(i420.strideY), w) }
        }
        if let uv = CVPixelBufferGetBaseAddressOfPlane(px, 1)?.assumingMemoryBound(to: UInt8.self) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(px, 1)
            for r in 0..<((h + 1) / 2) {
                let u = i420.dataU + r * Int(i420.strideU), v = i420.dataV + r * Int(i420.strideV)
                let row = uv + r * stride
                for c in 0..<((w + 1) / 2) {
                    row[2 * c] = u[c]
                    row[2 * c + 1] = v[c]
                }
            }
        }
        return px
    }
}

/// A tile's picture: a renderer on a video track that draws every frame it gets.
final class SampleBufferVideoView: UIView, RTCVideoRenderer {
    private let display = AVSampleBufferDisplayLayer()
    /// The frames' rotation, as an angle (main thread only).
    private var angle: CGFloat = 0
    private let lock = NSLock()
    private var count = 0
    /// Frames drawn so far (the live tests read it).
    var framesDrawn: Int { lock.withLock { count } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        display.videoGravity = .resizeAspectFill
        layer.addSublayer(display)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        place()
    }

    /// The picture fills the view, turned as the frames say (a quarter turn swaps its sides).
    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let quarter = abs(abs(angle) - .pi / 2) < 0.01
        display.bounds = CGRect(x: 0, y: 0, width: quarter ? bounds.height : bounds.width,
                                height: quarter ? bounds.width : bounds.height)
        display.position = CGPoint(x: bounds.midX, y: bounds.midY)
        display.setAffineTransform(CGAffineTransform(rotationAngle: angle))
        CATransaction.commit()
    }

    required init?(coder: NSCoder) { nil }

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame, let pb = CallPixels.buffer(of: frame) else { return }
        var fmt: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fmt)
            == noErr, let fmt else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var made: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fmt,
                                                       sampleTiming: &timing, sampleBufferOut: &made) == noErr,
              let sb = made else { return }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(atts) > 0 {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let angle: CGFloat
        switch frame.rotation {
        case ._90: angle = .pi / 2
        case ._180: angle = .pi
        case ._270: angle = -.pi / 2
        default: angle = 0
        }
        lock.withLock { count += 1 }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let r = self.display.sampleBufferRenderer
            if r.status == .failed { r.flush() }
            r.enqueue(sb)
            if self.angle != angle {
                self.angle = angle
                self.place()
            }
        }
    }
}
