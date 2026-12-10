// SPDX-License-Identifier: AGPL-3.0-only
// One picture track for a whole recording (D-176): the writer's encoder takes one size and the file one orientation,
// both from the first frame (CallRecordingWriter.kt), but a call's camera changes them. A flip to the other camera
// turns the frames another way (in portrait the front camera's frames stand upright at 270°, the back camera's at 90°)
// and may change their size; a turn of the phone changes how they stand. Kept as they come, the rest of the recording
// would be upside down or sideways, or dropped as frames of another size. So every frame is held to the first one:
// turned to its orientation (libyuv's rotate, as WebRTC does) and, when its shape still differs, scaled to fit inside
// its size, the rest black, as a picture that changes shape on a call is shown. Frames that come the first frame's way
// pass as they are.
package com.stillbyte.antenna

import java.nio.ByteBuffer
import org.webrtc.JavaI420Buffer
import org.webrtc.VideoFrame
import org.webrtc.YuvHelper

/** On the camera's capture thread only (one per recording). */
internal class RecordFrameFit {
  /** The recording's size and orientation, from its first frame; 0 until then. */
  var width = 0
    private set
  var height = 0
    private set
  var rotation = 0
    private set
  private var blackY = ByteArray(0)
  private var blackUV = ByteArray(0)

  /** Takes the recording's size and orientation from its first frame (also a black one). */
  fun start(w: Int, h: Int, r: Int) {
    if (width != 0) return
    width = w
    height = h
    rotation = r
  }

  /** [buffer] (owned by this call, released here or by the frame's release) as a frame of the recording. */
  fun fit(buffer: VideoFrame.I420Buffer, r: Int, timestampNs: Long): RecordFrame {
    start(buffer.width, buffer.height, r)
    var b = buffer
    // Turned the recording's way: the frame stands upright at r, the recording's frames at [rotation]
    val turn = ((r - rotation) % 360 + 360) % 360
    if (turn != 0) b = turned(b, turn)
    if (b.width != width || b.height != height) b = fitted(b)
    val out = b
    return RecordFrame(
      out.width, out.height, rotation, timestampNs,
      out.dataY, out.strideY, out.dataU, out.strideU, out.dataV, out.strideV,
    ) { out.release() }
  }

  private fun turned(b: VideoFrame.I420Buffer, turn: Int): VideoFrame.I420Buffer {
    val side = turn == 90 || turn == 270
    val out = JavaI420Buffer.allocate(if (side) b.height else b.width, if (side) b.width else b.height)
    YuvHelper.I420Rotate(
      b.dataY, b.strideY, b.dataU, b.strideU, b.dataV, b.strideV,
      out.dataY, out.strideY, out.dataU, out.strideU, out.dataV, out.strideV, b.width, b.height, turn,
    )
    b.release()
    return out
  }

  /** Scaled to fit inside the recording's size, keeping its shape, centered on black. */
  private fun fitted(b: VideoFrame.I420Buffer): VideoFrame.I420Buffer {
    val scale = minOf(width.toDouble() / b.width, height.toDouble() / b.height)
    // Even sizes and offsets keep the half-size color planes aligned
    val fw = ((b.width * scale).toInt() and 1.inv()).coerceIn(2, width and 1.inv())
    val fh = ((b.height * scale).toInt() and 1.inv()).coerceIn(2, height and 1.inv())
    val scaled = b.cropAndScale(0, 0, b.width, b.height, fw, fh)
    b.release()
    val s = scaled.toI420()
    scaled.release()
    val out = JavaI420Buffer.allocate(width, height)
    black(out)
    if (s != null) {
      val x = ((width - fw) / 2) and 1.inv()
      val y = ((height - fh) / 2) and 1.inv()
      YuvHelper.copyPlane(s.dataY, s.strideY, at(out.dataY, out.strideY, x, y), out.strideY, fw, fh)
      YuvHelper.copyPlane(s.dataU, s.strideU, at(out.dataU, out.strideU, x / 2, y / 2), out.strideU, fw / 2, fh / 2)
      YuvHelper.copyPlane(s.dataV, s.strideV, at(out.dataV, out.strideV, x / 2, y / 2), out.strideV, fw / 2, fh / 2)
      s.release()
    }
    return out
  }

  /** The plane from column [x] of row [y] on. */
  private fun at(plane: ByteBuffer, stride: Int, x: Int, y: Int): ByteBuffer =
    plane.duplicate().apply { position(y * stride + x) }.slice()

  /** Fills [b] with black (BT.601 limited range: Y 16, U and V 128). */
  private fun black(b: JavaI420Buffer) {
    val y = b.strideY * b.height
    val uv = b.strideU * ((b.height + 1) / 2)
    if (blackY.size != y) blackY = ByteArray(y) { 16 }
    if (blackUV.size != uv) blackUV = ByteArray(uv) { -128 }
    b.dataY.duplicate().put(blackY, 0, minOf(y, b.dataY.capacity()))
    b.dataU.duplicate().put(blackUV, 0, minOf(uv, b.dataU.capacity()))
    b.dataV.duplicate().put(blackUV, 0, minOf(uv, b.dataV.capacity()))
  }
}
