// SPDX-License-Identifier: AGPL-3.0-only
// One consented call recording on this Android phone (RECORDING §2, D-176): what the call engine's capture path hands
// over (CallCapture.kt) written into the folder the daemon named, file for file what the iPhone writes
// (AntennaLocalRecorder.m), so either side composes the other's:
// - `mine/video.mov` (a video call): the camera at the size it captures, HEVC on a hardware encoder or H.264 High
//   (RecordCodecs), with the microphone as 48 kHz mono AAC; `mine/audio.m4a` for a voice-only recording. MediaMuxer
//   writes MPEG-4, which AVFoundation and Media3 both read under either name; the names are the exchange's (PROTOCOL
//   §26.8).
// - `mine/timing.json`: the wall clock and host clock at the start, every frame's capture time, the first microphone
//   buffer's place, and the daemon's clock sample of the call (`clock_in_ms`), for alignment (RECORDING §4).
// Everything runs on one thread of its own; the capture threads only hand buffers over, and frames are dropped (never
// queued without bound) while the encoder is behind, as on the iPhone. The folder is in the app's private storage,
// which Android encrypts with the phone's credentials (file-based encryption), the counterpart of iOS's Data Protection
// "complete".
package com.stillbyte.antenna

import android.media.Image
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.os.Handler
import android.os.HandlerThread
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicInteger

class CallRecordingWriter(
  dir: File,
  private val video: Boolean,
  private val encoders: () -> List<RecordCodecs.Encoder>,
  private val onFailed: () -> Unit,
) : CallCaptureSink {
  private val mine = File(dir, "mine").apply { mkdirs() }
  private val out = File(mine, if (video) "video.mov" else "audio.m4a").apply { delete() }
  private val thread = HandlerThread("antenna.recorder").apply { start() }
  private val handler = Handler(thread.looper)
  private val inFlight = AtomicInteger()
  @Volatile private var stopping = false

  // Below: only on [thread].
  private val startHostNs = System.nanoTime()
  private val startWallMs = System.currentTimeMillis()
  private var started = false
  private var sessionNs = 0L
  private var failed = false
  private var muxer: MediaMuxer? = null
  private var muxing = false
  private var videoCodec: MediaCodec? = null
  private var audioCodec: MediaCodec? = null
  private var videoTrack = -1
  private var audioTrack = -1
  private var noAudio = false
  private var width = 0
  private var height = 0
  private var lastVideoUs = -1L
  private val framesUs = ArrayList<Long>()
  private var firstAudioUs = -1L
  private var audioRate = 0
  private val clock = AudioClock(RATE)
  private var resampler: Resampler? = null
  private var resamplerFrom = 0
  private val pending = ArrayDeque<Triple<Boolean, ByteArray, MediaCodec.BufferInfo>>()
  private val info = MediaCodec.BufferInfo()

  override fun onVideoFrame(frame: RecordFrame) {
    // At most a few frames wait for the encoder; the rest are dropped rather than held
    if (stopping || !video || inFlight.get() >= 3) {
      frame.release()
      return
    }
    inFlight.incrementAndGet()
    handler.post {
      try {
        guarded { writeFrame(frame) }
      } finally {
        frame.release()
        inFlight.decrementAndGet()
      }
    }
  }

  override fun onAudio(pcm16: ByteArray, frames: Int, channels: Int, sampleRate: Int, arrivalNs: Long) {
    if (stopping || frames <= 0 || sampleRate <= 0) return
    val copy = pcm16.copyOf(minOf(pcm16.size, frames * channels.coerceAtLeast(1) * 2))
    handler.post { guarded { writeAudio(copy, frames, channels, sampleRate, arrivalNs) } }
  }

  /** Finishes the file and `timing.json`, then calls [done] on the writer's thread. Nothing is written after it. */
  fun stop(clockInMs: Long?, done: () -> Unit) {
    stopping = true
    handler.post {
      guarded { finish() }
      runCatching { videoCodec?.release() }
      runCatching { audioCodec?.release() }
      // A recording that broke (a codec error, a codec the system took back) keeps what was written up to the break:
      // MediaMuxer.release() stops a started muxer, so the file closes as a short one
      runCatching { muxer?.release() }
      if (!muxing) out.delete()
      runCatching {
        File(mine, "timing.json").writeText(
          timingJson(
            startWallMs = startWallMs + if (started) (sessionNs - startHostNs) / 1_000_000 else 0,
            sessionHostNs = sessionNs,
            framesUs = framesUs,
            audioFirstUs = firstAudioUs,
            audioRate = audioRate,
            clockInMs = clockInMs,
          ),
        )
      }
      thread.quitSafely()
      done()
    }
  }

  private inline fun guarded(block: () -> Unit) {
    if (failed) return
    try {
      block()
    } catch (e: Exception) {
      // An encoder or the muxer gave up (storage full, a codec error): said once; the app stops the recording for
      // everyone (lib/state/recording.dart)
      failed = true
      onFailed()
    }
  }

  // Video

  private fun writeFrame(f: RecordFrame) {
    if (videoCodec == null) {
      val choice = RecordCodecs.choose(encoders(), f.width, f.height) ?: throw IllegalStateException("no encoder")
      val codec = MediaCodec.createByCodecName(choice.name)
      codec.configure(RecordCodecs.format(choice, f.width, f.height), null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
      codec.start()
      videoCodec = codec
      width = f.width
      height = f.height
      started = true
      sessionNs = f.timestampNs
      startAudio()
      openMuxer(f.rotation)
    }
    val codec = videoCodec ?: return
    // A frame of another size (a camera with other modes) is not this track's
    if (f.width != width || f.height != height) return
    val us = (f.timestampNs - sessionNs) / 1000
    if (us <= lastVideoUs) return
    val index = codec.dequeueInputBuffer(0)
    if (index < 0) {
      drain(codec, true)
      return
    }
    val image = codec.getInputImage(index) ?: throw IllegalStateException("no input image")
    copyI420(f, image)
    codec.queueInputBuffer(index, 0, width * height * 3 / 2, us, 0)
    lastVideoUs = us
    framesUs.add(us)
    drain(codec, true)
  }

  private fun copyI420(f: RecordFrame, image: Image) {
    val planes = image.planes
    copyPlane(f.y, f.strideY, planes[0], width, height)
    copyPlane(f.u, f.strideU, planes[1], (width + 1) / 2, (height + 1) / 2)
    copyPlane(f.v, f.strideV, planes[2], (width + 1) / 2, (height + 1) / 2)
  }

  private var row = ByteArray(0)

  private fun copyPlane(src: ByteBuffer, srcStride: Int, dst: Image.Plane, w: Int, h: Int) {
    if (row.size < w) row = ByteArray(w)
    val out = dst.buffer
    val rowStride = dst.rowStride
    val pixel = dst.pixelStride
    for (r in 0 until h) {
      src.position(r * srcStride)
      src.get(row, 0, w)
      val base = r * rowStride
      if (pixel == 1) {
        out.position(base)
        out.put(row, 0, w)
      } else {
        // Semi-planar (NV12/NV21): the chroma samples sit every other byte
        for (c in 0 until w) out.put(base + c * pixel, row[c])
      }
    }
  }

  // Audio

  private fun startAudio() {
    if (audioCodec != null) return
    val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, RATE, 1).apply {
      setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
      setInteger(MediaFormat.KEY_BIT_RATE, 128_000)
      setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, RATE / 10 * 2)
    }
    val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
    codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
    codec.start()
    audioCodec = codec
  }

  private fun writeAudio(pcm: ByteArray, frames: Int, channels: Int, rate: Int, arrivalNs: Long) {
    if (!video && !started) {
      started = true
      sessionNs = arrivalNs - frames * 1_000_000_000L / rate
      startAudio()
      openMuxer(0)
    }
    val codec = audioCodec ?: return
    if (!started || noAudio || arrivalNs < sessionNs) return
    if (resampler == null || resamplerFrom != rate) {
      resampler = Resampler(rate, RATE)
      resamplerFrom = rate
    }
    val samples = resampler!!.convert(RecordPcm.mono16(pcm, frames, channels))
    if (samples.isEmpty()) return
    val us = clock.place((arrivalNs - sessionNs) / 1000, samples.size)
    if (us < 0) return
    if (firstAudioUs < 0) {
      firstAudioUs = us
      audioRate = rate
    }
    val bytes = RecordPcm.to16(samples)
    var off = 0
    var tries = 0
    while (off < bytes.size && tries < 20) {
      val index = codec.dequeueInputBuffer(5_000)
      if (index < 0) {
        drain(codec, false)
        tries++
        continue
      }
      val buf = codec.getInputBuffer(index) ?: throw IllegalStateException("no input buffer")
      buf.clear()
      val n = minOf(buf.remaining() and 1.inv(), bytes.size - off)
      buf.put(bytes, off, n)
      codec.queueInputBuffer(index, 0, n, us + (off / 2) * 1_000_000L / RATE, 0)
      off += n
    }
    drain(codec, false)
  }

  // Muxing

  private fun openMuxer(rotation: Int) {
    val m = MediaMuxer(out.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
    if (rotation in listOf(0, 90, 180, 270)) m.setOrientationHint(rotation)
    muxer = m
  }

  /** Moves the encoder's output into the file (or holds it until the muxer has every track). */
  private fun drain(codec: MediaCodec, isVideo: Boolean, eos: Boolean = false) {
    var idle = 0
    while (true) {
      val index = codec.dequeueOutputBuffer(info, if (eos) 10_000 else 0)
      when {
        index == MediaCodec.INFO_TRY_AGAIN_LATER -> if (!eos || ++idle > 200) return
        index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> addTrack(codec.outputFormat, isVideo)
        index >= 0 -> {
          val buf = codec.getOutputBuffer(index)
          val end = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
          // The codec's setup bytes are in its output format already
          if (buf != null && info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
            write(isVideo, buf, info)
          }
          codec.releaseOutputBuffer(index, false)
          if (end) return
        }
      }
    }
  }

  private fun addTrack(format: MediaFormat, isVideo: Boolean) {
    val m = muxer ?: return
    if (muxing) return
    if (isVideo) videoTrack = m.addTrack(format) else audioTrack = m.addTrack(format)
    if ((!video || videoTrack >= 0) && audioTrack >= 0) startMuxer()
  }

  private fun write(isVideo: Boolean, buf: ByteBuffer, i: MediaCodec.BufferInfo) {
    if (!isVideo && noAudio) return
    if (muxing) {
      muxer!!.writeSampleData(if (isVideo) videoTrack else audioTrack, buf, i)
      return
    }
    val bytes = ByteArray(i.size)
    buf.position(i.offset)
    buf.get(bytes)
    val copy = MediaCodec.BufferInfo().apply { set(0, i.size, i.presentationTimeUs, i.flags) }
    pending.addLast(Triple(isVideo, bytes, copy))
    // A video call whose microphone never delivers: after a few seconds the file goes on with the picture alone
    if (isVideo && videoTrack >= 0 && i.presentationTimeUs > NO_AUDIO_AFTER_US) {
      noAudio = true
      startMuxer()
    }
  }

  private fun startMuxer() {
    val m = muxer ?: return
    if (muxing) return
    m.start()
    muxing = true
    while (pending.isNotEmpty()) {
      val (isVideo, bytes, i) = pending.removeFirst()
      if (!isVideo && (noAudio || audioTrack < 0)) continue
      m.writeSampleData(if (isVideo) videoTrack else audioTrack, ByteBuffer.wrap(bytes), i)
    }
  }

  private fun finish() {
    if (!started) return
    videoCodec?.let { endOfStream(it, lastVideoUs + 1, true) }
    audioCodec?.let { if (!noAudio) endOfStream(it, Long.MAX_VALUE, false) }
    // A short recording whose sound or picture never arrived: what there is still makes a file
    if (!muxing && (videoTrack >= 0 || (!video && audioTrack >= 0))) {
      if (audioTrack < 0) noAudio = true
      startMuxer()
    }
    if (muxing) muxer!!.stop()
  }

  private fun endOfStream(codec: MediaCodec, us: Long, isVideo: Boolean) {
    val index = codec.dequeueInputBuffer(100_000)
    if (index >= 0) {
      val at = if (us == Long.MAX_VALUE) 0 else maxOf(us, 0)
      codec.queueInputBuffer(index, 0, 0, at, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
    }
    drain(codec, isVideo, eos = true)
  }

  companion object {
    /** The recording's sound: 48 kHz, the rate WebRTC's audio processing runs at. */
    const val RATE = 48_000

    /** How long a video call's file waits for the microphone's first buffer before going on without sound. */
    const val NO_AUDIO_AFTER_US = 3_000_000L

    /** `timing.json`, key for key what the iPhone's recorder writes (AntennaLocalRecorder.m `stopWithClock:`). */
    fun timingJson(
      startWallMs: Long,
      sessionHostNs: Long,
      framesUs: List<Long>,
      audioFirstUs: Long,
      audioRate: Int,
      clockInMs: Long?,
    ): String = buildString {
      append("{\"v\":1")
      append(",\"start_wall_ms\":").append(startWallMs)
      append(",\"session_host_ns\":").append(sessionHostNs)
      append(",\"frames_us\":[").append(framesUs.joinToString(",")).append(']')
      append(",\"audio_first_us\":").append(audioFirstUs)
      append(",\"audio_rate\":").append(audioRate)
      append(",\"audio_stamp\":\"arrival\"")
      append(",\"clock_in_ms\":").append(clockInMs?.toString() ?: "null")
      append('}')
    }
  }
}
