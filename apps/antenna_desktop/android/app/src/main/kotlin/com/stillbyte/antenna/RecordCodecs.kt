// SPDX-License-Identifier: AGPL-3.0-only
// The video encoder of a call recording on Android (RECORDING §2, R-3): HEVC where the phone has a hardware HEVC
// encoder for the size, otherwise H.264 at the High profile, the same choice and rates the iPhone's recorder makes
// (AntennaLocalRecorder.m). A software HEVC encoder is not taken: at 1080p30 in real time beside a call it drops frames
// and heats the phone, while a hardware H.264 encoder keeps up. The choice is a pure function over what MediaCodecList
// declares, so it is tested on the JVM (RecordCodecsTest).
package com.stillbyte.antenna

import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat

object RecordCodecs {
  const val HEVC = MediaFormat.MIMETYPE_VIDEO_HEVC
  const val AVC = MediaFormat.MIMETYPE_VIDEO_AVC

  /** The recorders capture 30 frames a second. */
  const val FPS = 30

  /** An encoder as MediaCodecList declares it, reduced to what the choice needs. */
  data class Encoder(
    val name: String,
    val mime: String,
    /** Runs on the phone's media hardware (isHardwareAccelerated and not isSoftwareOnly). */
    val hardware: Boolean,
    /** The sizes and rates it takes; (width, height) → whether 30 frames a second of that size fit. */
    val fits: (Int, Int) -> Boolean,
    /** For H.264: the highest level it declares for the High profile, or null without High. */
    val avcHighLevel: Int? = null,
  )

  /** The encoder to configure, with the profile to ask for. */
  data class Choice(val name: String, val mime: String, val avcHighLevel: Int?) {
    val hevc get() = mime == HEVC
  }

  /**
   * HEVC on a hardware encoder that takes the size; otherwise H.264, a hardware encoder before a software one and High
   * before a lower profile. Null when nothing encodes the size (the recording then fails and says so).
   */
  fun choose(encoders: List<Encoder>, width: Int, height: Int): Choice? {
    val fit = encoders.filter { it.fits(width, height) || it.fits(height, width) }
    fit.firstOrNull { it.mime == HEVC && it.hardware }?.let { return Choice(it.name, HEVC, null) }
    val avc = fit.filter { it.mime == AVC }
    val best = avc.firstOrNull { it.hardware && it.avcHighLevel != null }
      ?: avc.firstOrNull { it.hardware }
      ?: avc.firstOrNull { it.avcHighLevel != null }
      ?: avc.firstOrNull()
      ?: return null
    return Choice(best.name, AVC, best.avcHighLevel)
  }

  /** About 4 GB an hour at 1080p30 for HEVC (RECORDING §2), H.264 a half more for the same picture. */
  fun bitRate(width: Int, height: Int, hevc: Boolean): Int =
    (width.toDouble() * height * FPS * (if (hevc) 0.11 else 0.16)).toInt()

  /** This phone's video encoders. */
  fun onDevice(): List<Encoder> =
    MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { it.isEncoder }.flatMap { info ->
      info.supportedTypes.filter { it.equals(HEVC, true) || it.equals(AVC, true) }.mapNotNull { type ->
        val caps = runCatching { info.getCapabilitiesForType(type) }.getOrNull() ?: return@mapNotNull null
        val video = caps.videoCapabilities ?: return@mapNotNull null
        val high = caps.profileLevels.filter { it.profile == MediaCodecInfo.CodecProfileLevel.AVCProfileHigh }
        Encoder(
          name = info.name,
          mime = if (type.equals(HEVC, true)) HEVC else AVC,
          hardware = info.isHardwareAccelerated && !info.isSoftwareOnly,
          fits = { w, h -> runCatching { video.areSizeAndRateSupported(w, h, FPS.toDouble()) }.getOrDefault(false) },
          avcHighLevel = if (type.equals(AVC, true)) high.maxOfOrNull { it.level } else null,
        )
      }
    }

  /** The video format for [choice] at this size: the frames come as YUV 4:2:0 buffers, a key frame every 2 seconds. */
  fun format(choice: Choice, width: Int, height: Int): MediaFormat =
    MediaFormat.createVideoFormat(choice.mime, width, height).apply {
      setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
      setInteger(MediaFormat.KEY_BIT_RATE, bitRate(width, height, choice.hevc))
      setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR)
      setInteger(MediaFormat.KEY_FRAME_RATE, FPS)
      setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
      if (choice.hevc) {
        setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.HEVCProfileMain)
      } else if (choice.avcHighLevel != null) {
        setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AVCProfileHigh)
        setInteger(MediaFormat.KEY_LEVEL, choice.avcHighLevel)
      }
    }
}
