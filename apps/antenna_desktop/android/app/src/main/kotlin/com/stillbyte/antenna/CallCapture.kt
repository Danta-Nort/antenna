// SPDX-License-Identifier: AGPL-3.0-only
// Where a call recording on Android gets this phone's own camera and microphone (RECORDING §2, D-176): from the call
// engine's capture path, the way the iPhone's recorder sits on the local camera track and the microphone after WebRTC's
// processing (AntennaLocalRecorder.m). Android cannot open the camera a second time while the call holds it, so the
// recorder never opens a camera or a microphone itself: the call engine registers a [CallCaptureSource] and hands
// every captured frame and microphone buffer to the recorder while it records.
//
// The call engine is the vendored WebRTC plugin (third_party/flutter_webrtc); CallCaptureWebRtc.kt is its source,
// registered when the app starts: a frame processor on the camera track's capture path (before WebRTC scales or drops
// frames for a weak network) and the audio device module's samples callback.
package com.stillbyte.antenna

import java.nio.ByteBuffer

/** One captured camera frame in YUV 4:2:0 (I420) planes, as WebRTC's `VideoFrame.Buffer.toI420()` gives it. */
class RecordFrame(
  val width: Int,
  val height: Int,
  /** Clockwise degrees the picture is to be turned to stand upright: 0, 90, 180 or 270. */
  val rotation: Int,
  /** The capture time on the host clock (System.nanoTime, WebRTC's clock on Android). */
  val timestampNs: Long,
  val y: ByteBuffer,
  val strideY: Int,
  val u: ByteBuffer,
  val strideU: Int,
  val v: ByteBuffer,
  val strideV: Int,
  /** Hands the planes back to the engine; called exactly once, when the recorder is done with them. */
  val release: () -> Unit,
)

/** Takes what a [CallCaptureSource] delivers; called on the engine's capture threads, never blocks. */
interface CallCaptureSink {
  /** A camera frame; the sink calls [RecordFrame.release] when done with it (also when it drops it). */
  fun onVideoFrame(frame: RecordFrame)

  /**
   * A microphone buffer as it arrives: [frames] interleaved little-endian sixteen-bit samples per channel, at
   * [sampleRate]; [arrivalNs] on the same host clock as the frames.
   */
  fun onAudio(pcm16: ByteArray, frames: Int, channels: Int, sampleRate: Int, arrivalNs: Long)
}

/** The call engine's capture path, registered in [CallCapture.source] while a call runs. */
interface CallCaptureSource {
  /** Starts handing this call's microphone (and with [video] its camera) to [sink]; false when it has no such track. */
  fun attach(sink: CallCaptureSink, video: Boolean): Boolean

  /** Stops handing anything to [sink]; nothing arrives after it returns. */
  fun detach(sink: CallCaptureSink)
}

object CallCapture {
  /** The running call's capture path; null with no call engine or no call. */
  @Volatile var source: CallCaptureSource? = null
}
