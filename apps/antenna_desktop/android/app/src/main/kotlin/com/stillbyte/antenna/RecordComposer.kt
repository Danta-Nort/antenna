// SPDX-License-Identifier: AGPL-3.0-only
@file:OptIn(UnstableApi::class)

// The composed video of a call recording on Android (RECORDING §4, D-176), the same video the iPhone makes from the
// same inputs (AntennaRecordingComposer.m): the side that asked on the left, each side filling its half less an 8-pixel
// black divider (scaled to cover and centered, the overflow cropped), the right side moved by the alignment's
// `deltaMs`, at 1920×1080 and 30 frames a second, HEVC where the phone encodes it in hardware (otherwise H.264 High,
// RecordCodecs), and both microphones mixed into 48 kHz stereo AAC at 192 kbit/s. A voice-only recording composes to
// `call.m4a`. Written under a hidden name and renamed when complete: the app takes a `call.mov` on disk as finished.
//
// Media3 Transformer (already the app's converter, D-168) does it on the phone's own decoders, GPU and encoder: two
// sequences, each the side's file between gaps so both last as long as the call, laid out by a VideoCompositorSettings.
// Also here: the microphone of a recording as mono PCM for alignment (MediaExtractor and the phone's decoder).
package com.stillbyte.antenna

import android.content.Context
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.os.Handler
import android.os.Looper
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.OverlaySettings
import androidx.media3.common.VideoCompositorSettings
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.ChannelMixingAudioProcessor
import androidx.media3.common.audio.ChannelMixingMatrix
import androidx.media3.common.audio.SonicAudioProcessor
import androidx.media3.common.util.Size
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.Presentation
import androidx.media3.effect.StaticOverlaySettings
import androidx.media3.transformer.AudioEncoderSettings
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** The composed picture's geometry and the two sides' places on one timeline: pure, tested on the JVM. */
object RecordLayout {
  const val WIDTH = 1920
  const val HEIGHT = 1080

  /** The black line between the two halves, in pixels. */
  const val DIVIDER = 8

  /** Each side's cell: half the width less half the divider. */
  const val CELL = WIDTH / 2 - DIVIDER / 2

  /** The center of side [i]'s cell (0 left, 1 right) in the output's normalized x (−1 left edge … 1 right edge). */
  fun anchorX(i: Int): Float {
    val center = i * (WIDTH / 2 + DIVIDER / 2) + CELL / 2.0
    return (center / (WIDTH / 2.0) - 1).toFloat()
  }

  /**
   * Where each side starts on the call's timeline and the silence after it, in microseconds, so both sequences last
   * as long as the longer one: [deltaMs] is where the right side starts on the left one's timeline (negative: before).
   */
  /**
   * Both sides start on the same consent, seconds apart: a shift beyond [MAX_SHIFT_MS] (the app already bounds it to a
   * minute, recording_align.dart) is refused rather than composed as hours of black, as on the iPhone.
   */
  const val MAX_SHIFT_MS = 120_000.0

  fun believable(deltaMs: Double) = deltaMs.isFinite() && kotlin.math.abs(deltaMs) <= MAX_SHIFT_MS

  fun places(deltaMs: Double, leftUs: Long, rightUs: Long): List<Pair<Long, Long>> {
    val shift = (kotlin.math.abs(deltaMs) * 1000).toLong()
    val starts = if (deltaMs < 0) listOf(shift, 0L) else listOf(0L, shift)
    val lengths = listOf(leftUs, rightUs)
    val total = maxOf(starts[0] + leftUs, starts[1] + rightUs)
    return (0..1).map { starts[it] to (total - starts[it] - lengths[it]) }
  }
}

class RecordComposer(private val app: Context) {
  class Failure(message: String) : Exception(message)

  private val main = Handler(Looper.getMainLooper())

  /** Composes [left] and [right] into [dir]; [done] gets the path or the failure, on the main thread. */
  fun compose(dir: File, left: File, right: File, deltaMs: Double, done: (Result<String>) -> Unit) {
    main.post {
      try {
        start(dir, left, right, deltaMs, done)
      } catch (e: Exception) {
        done(Result.failure(e))
      }
    }
  }

  private fun start(dir: File, left: File, right: File, deltaMs: Double, done: (Result<String>) -> Unit) {
    if (!left.isFile || !right.isFile) throw Failure("no files")
    if (!RecordLayout.believable(deltaMs)) throw Failure("shift")
    val sides = listOf(left, right).map { probe(it) }
    val video = sides.any { it.video }
    val name = if (video) "call.mov" else "call.m4a"
    val out = File(dir, name)
    val part = File(dir, ".part-$name").apply { delete() }
    val places = RecordLayout.places(deltaMs, sides[0].durationUs, sides[1].durationUs)
    val sequences = sides.mapIndexed { i, s ->
      val types = if (video) setOf(C.TRACK_TYPE_AUDIO, C.TRACK_TYPE_VIDEO) else setOf(C.TRACK_TYPE_AUDIO)
      val (startUs, tailUs) = places[i]
      val item = EditedMediaItem.Builder(MediaItem.fromUri(android.net.Uri.fromFile(s.file)))
        .setRemoveAudio(!s.audio)
        .setEffects(
          Effects(
            if (s.audio) stereo48k() else emptyList(),
            if (s.video) listOf(cell()) else emptyList(),
          ),
        )
        .build()
      EditedMediaItemSequence.Builder(types).apply {
        if (startUs > 0) addGap(startUs)
        addItem(item)
        if (tailUs > 0) addGap(tailUs)
        // Every sequence declares the call's tracks (`types`): a side recorded without its camera gets blank frames, so
        // its half stays black as on the iPhone, and one without sound gets silence. (The deprecated
        // experimentalSetForce…Track calls are refused with a track-type set: IllegalStateException.)
      }.build()
    }
    val composition = Composition.Builder(sequences)
      .apply { if (video) setVideoCompositorSettings(sideBySide) }
      // The mix takes its format from the first sequence's first piece, and a gap is silence at 44.1 kHz: when the
      // left side started later, the whole call would otherwise be 44.1 kHz (TROUBLESHOOTING 2026-12-05)
      .setEffects(Effects(stereo48k(), emptyList()))
      .build()
    val choice =
      if (video) RecordCodecs.choose(RecordCodecs.onDevice(), RecordLayout.WIDTH, RecordLayout.HEIGHT) else null
    val hevc = choice?.hevc == true
    val videoSettings = VideoEncoderSettings.Builder()
      .setBitrate(RecordCodecs.bitRate(RecordLayout.WIDTH, RecordLayout.HEIGHT, hevc))
      .apply {
        val level = choice?.avcHighLevel
        if (!hevc && level != null) setEncodingProfileLevel(MediaCodecInfo.CodecProfileLevel.AVCProfileHigh, level)
      }
      .build()
    val encoders = DefaultEncoderFactory.Builder(app)
      .setRequestedVideoEncoderSettings(videoSettings)
      .setRequestedAudioEncoderSettings(AudioEncoderSettings.Builder().setBitrate(AUDIO_BIT_RATE).build())
      .setEnableFallback(true)
      .build()
    val transformer = Transformer.Builder(app)
      .setVideoMimeType(if (hevc) MimeTypes.VIDEO_H265 else MimeTypes.VIDEO_H264)
      .setAudioMimeType(MimeTypes.AUDIO_AAC)
      .setEncoderFactory(encoders)
      .addListener(object : Transformer.Listener {
        override fun onCompleted(composition: Composition, exportResult: ExportResult) {
          out.delete()
          if (part.renameTo(out)) {
            done(Result.success(out.path))
          } else {
            part.delete()
            done(Result.failure(Failure("rename")))
          }
        }

        override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
          part.delete()
          done(Result.failure(exportException))
        }
      })
      .build()
    transformer.start(composition, part.path)
  }

  /** A side's picture covering its cell, centered, the overflow cropped (the iPhone's layout). */
  private fun cell() =
    Presentation.createForWidthAndHeight(
      RecordLayout.CELL,
      RecordLayout.HEIGHT,
      Presentation.LAYOUT_SCALE_TO_FIT_WITH_CROP,
    )

  /** The two sequences' pictures side by side, each at its pixel size (cropped to its cell by Presentation). */
  private val sideBySide = object : VideoCompositorSettings {
    override fun getOutputSize(inputSizes: List<Size>) = Size(RecordLayout.WIDTH, RecordLayout.HEIGHT)

    override fun getOverlaySettings(inputId: Int, presentationTimeUs: Long): OverlaySettings =
      StaticOverlaySettings.Builder()
        .setBackgroundFrameAnchor(RecordLayout.anchorX(inputId.coerceIn(0, 1)), 0f)
        .setOverlayFrameAnchor(0f, 0f)
        .build()
  }

  /** A side's sound as 48 kHz stereo: every side mixes in the same format, mono heard in both ears. */
  private fun stereo48k(): List<AudioProcessor> {
    val rate = SonicAudioProcessor().apply { setOutputSampleRateHz(SAMPLE_RATE) }
    val channels = ChannelMixingAudioProcessor().apply {
      putChannelMixingMatrix(ChannelMixingMatrix.createForConstantGain(1, 2))
      putChannelMixingMatrix(ChannelMixingMatrix.createForConstantGain(2, 2))
    }
    return listOf(rate, channels)
  }

  private class Side(val file: File, val video: Boolean, val audio: Boolean, val durationUs: Long)

  private fun probe(f: File): Side {
    val r = MediaMetadataRetriever()
    try {
      r.setDataSource(f.path)
      val ms = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
        ?: throw Failure("no length")
      val video = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_VIDEO) == "yes"
      val audio = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO) == "yes"
      if (!video && !audio) throw Failure("no tracks")
      return Side(f, video, audio, ms * 1000)
    } finally {
      r.release()
    }
  }

  companion object {
    const val SAMPLE_RATE = 48_000
    const val AUDIO_BIT_RATE = 192_000

    /**
     * The first sound track of [path] as mono floats at [rate], at most [seconds] from the start (the alignment's
     * input, RECORDING §4); null when it has no sound the phone decodes.
     */
    fun pcm(path: String, rate: Int, seconds: Int): FloatArray? {
      if (rate <= 0) return null
      val ex = MediaExtractor()
      var codec: MediaCodec? = null
      try {
        ex.setDataSource(path)
        val track = (0 until ex.trackCount).firstOrNull {
          ex.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
        } ?: return null
        ex.selectTrack(track)
        val format = ex.getTrackFormat(track)
        val dec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
        codec = dec
        dec.configure(format, null, null, 0)
        dec.start()
        var inRate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
        var channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
        var float = false
        var resampler = Resampler(inRate, rate)
        val limitUs = seconds.toLong() * 1_000_000
        val out = FloatArrayBuilder()
        val info = MediaCodec.BufferInfo()
        var inputDone = false
        while (true) {
          if (!inputDone) {
            val i = dec.dequeueInputBuffer(10_000)
            if (i >= 0) {
              val buf = dec.getInputBuffer(i)!!
              val n = ex.readSampleData(buf, 0)
              if (n < 0 || (seconds > 0 && ex.sampleTime > limitUs)) {
                dec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                inputDone = true
              } else {
                dec.queueInputBuffer(i, 0, n, ex.sampleTime, 0)
                ex.advance()
              }
            }
          }
          val o = dec.dequeueOutputBuffer(info, 10_000)
          if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
            val f = dec.outputFormat
            inRate = f.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            channels = f.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            float = f.containsKey(MediaFormat.KEY_PCM_ENCODING) &&
              f.getInteger(MediaFormat.KEY_PCM_ENCODING) == android.media.AudioFormat.ENCODING_PCM_FLOAT
            resampler = Resampler(inRate, rate)
          } else if (o >= 0) {
            val buf = dec.getOutputBuffer(o)
            if (buf != null && info.size > 0) {
              buf.position(info.offset).limit(info.offset + info.size)
              out.add(resampler.convert(monoOf(buf.slice().order(ByteOrder.LITTLE_ENDIAN), channels, float)))
            }
            dec.releaseOutputBuffer(o, false)
            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
          }
        }
        val all = out.build()
        val max = if (seconds > 0) seconds * rate else all.size
        return if (all.size > max) all.copyOf(max) else all
      } catch (e: Exception) {
        return null
      } finally {
        runCatching { codec?.stop() }
        runCatching { codec?.release() }
        ex.release()
      }
    }

    private fun monoOf(b: ByteBuffer, channels: Int, float: Boolean): FloatArray {
      val ch = channels.coerceAtLeast(1)
      if (float) {
        val fb = b.asFloatBuffer()
        val n = fb.remaining() / ch
        return FloatArray(n) { i -> (0 until ch).sumOf { fb.get(i * ch + it).toDouble() }.toFloat() / ch }
      }
      val bytes = ByteArray(b.remaining())
      b.get(bytes)
      return RecordPcm.mono16(bytes, bytes.size / (2 * ch), ch)
    }
  }
}

/** A growing float array without boxing. */
internal class FloatArrayBuilder {
  private var a = FloatArray(1 shl 16)
  private var n = 0

  fun add(xs: FloatArray) {
    if (n + xs.size > a.size) a = a.copyOf(maxOf(a.size * 2, n + xs.size))
    System.arraycopy(xs, 0, a, n, xs.size)
    n += xs.size
  }

  fun build(): FloatArray = a.copyOf(n)
}
