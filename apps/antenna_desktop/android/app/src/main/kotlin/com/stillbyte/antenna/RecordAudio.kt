// SPDX-License-Identifier: AGPL-3.0-only
// Sound arithmetic of a call recording on Android (RECORDING §2–§4), pure so that it is tested on the JVM
// (RecordAudioTest): the microphone's buffers placed on the recording's timeline, sixteen-bit samples to mono, and a
// change of sample rate (48 kHz for the recording, 8 kHz for alignment).
package com.stillbyte.antenna

import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.min

/**
 * Where each microphone buffer goes on the recording's timeline. The call engine's tap hands buffers without a
 * timestamp of their own, as on the iPhone: one is stamped with the host clock on arrival less its own length. Stamping
 * every buffer that way would jitter by the scheduler's delay, so the timeline counts samples from the first buffer and
 * moves to the arrival stamp only when the two drift apart by more than [resyncUs] (a gap in the capture, or the
 * microphone's clock running off the host's over a long call). Timestamps never go back.
 */
class AudioClock(private val rate: Int, private val resyncUs: Long = 40_000) {
  private var anchorUs = -1L
  private var samples = 0L
  private var lastEndUs = -1L

  /** The presentation time in microseconds of a buffer of [frames] samples that arrived at [arrivalUs]. */
  fun place(arrivalUs: Long, frames: Int): Long {
    val stampUs = arrivalUs - frames * 1_000_000L / rate
    var at = if (anchorUs < 0) stampUs else anchorUs + samples * 1_000_000L / rate
    if (anchorUs < 0 || abs(stampUs - at) > resyncUs) {
      anchorUs = maxOf(stampUs, lastEndUs)
      samples = 0
      at = anchorUs
    }
    samples += frames
    lastEndUs = anchorUs + samples * 1_000_000L / rate
    return at
  }
}

object RecordPcm {
  /** Interleaved little-endian sixteen-bit samples of [channels] channels as mono floats in −1…1. */
  fun mono16(pcm: ByteArray, frames: Int, channels: Int): FloatArray {
    val ch = channels.coerceAtLeast(1)
    val n = min(frames, pcm.size / (2 * ch))
    val out = FloatArray(n)
    for (i in 0 until n) {
      var sum = 0
      for (c in 0 until ch) {
        val at = (i * ch + c) * 2
        sum += (pcm[at].toInt() and 0xff) or (pcm[at + 1].toInt() shl 8)
      }
      out[i] = sum / (ch * 32768f)
    }
    return out
  }

  /** Mono floats as little-endian sixteen-bit samples (what the AAC encoder takes). */
  fun to16(samples: FloatArray, count: Int = samples.size): ByteArray {
    val out = ByteArray(count * 2)
    for (i in 0 until count) {
      val v = (samples[i].coerceIn(-1f, 1f) * 32767f).toInt()
      out[i * 2] = v.toByte()
      out[i * 2 + 1] = (v shr 8).toByte()
    }
    return out
  }
}

/**
 * A change of sample rate that keeps its place between buffers, so a stream of 10 ms buffers converts as one signal.
 * Up (16 kHz → 48 kHz): linear interpolation. Down (48 kHz → 8 kHz): each output sample is the mean of the input
 * samples it covers, a box filter that keeps the speech envelope alignment needs without aliasing the rest into it.
 */
class Resampler(private val from: Int, private val to: Int) {
  private var pos = 0.0 // the next output sample's place in input samples, relative to the next input buffer
  private var last = 0f // the previous buffer's last sample, for interpolation across buffers
  private var acc = 0.0 // down: the running sum and count of the output sample being built
  private var accN = 0

  fun convert(input: FloatArray, count: Int = input.size): FloatArray {
    if (from == to) return input.copyOf(count)
    return if (to > from) up(input, count) else down(input, count)
  }

  private fun up(input: FloatArray, count: Int): FloatArray {
    val step = from.toDouble() / to
    val out = ArrayList<Float>((count * to / from) + 2)
    // Positions from −1 (the previous buffer's last sample) up to before this one's last; the rest waits for the next
    while (pos < count - 1) {
      val i = floor(pos).toInt()
      val f = (pos - i).toFloat()
      val a = if (i < 0) last else input[i]
      val b = input[i + 1]
      out.add(a + (b - a) * f)
      pos += step
    }
    if (count > 0) last = input[count - 1]
    pos -= count
    return out.toFloatArray()
  }

  private fun down(input: FloatArray, count: Int): FloatArray {
    val per = from.toDouble() / to
    val out = ArrayList<Float>(count * to / from + 1)
    for (i in 0 until count) {
      acc += input[i]
      accN++
      pos += 1.0
      if (pos >= per) {
        out.add((acc / accN).toFloat())
        acc = 0.0
        accN = 0
        pos -= per
      }
    }
    return out.toFloatArray()
  }
}
