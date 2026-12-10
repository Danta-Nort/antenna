// SPDX-License-Identifier: AGPL-3.0-only
// A call recording on Android on the JVM (RECORDING R-3): the encoder choice (HEVC only on hardware, otherwise H.264
// High), the rates the iPhone uses, the microphone's timeline, the sample-rate changes, the composed layout and the
// timing file the iPhone writes. Encoding and composing themselves need a phone's codecs.
package com.stillbyte.antenna

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin

class RecordTest {
  private val any: (Int, Int) -> Boolean = { _, _ -> true }
  private val upTo720: (Int, Int) -> Boolean = { w, h -> w * h <= 1280 * 720 }

  private fun hevc(name: String, hardware: Boolean, fits: (Int, Int) -> Boolean = any) =
    RecordCodecs.Encoder(name, RecordCodecs.HEVC, hardware, fits)

  private fun avc(name: String, hardware: Boolean, high: Int? = null, fits: (Int, Int) -> Boolean = any) =
    RecordCodecs.Encoder(name, RecordCodecs.AVC, hardware, fits, high)

  @Test
  fun hevcOnHardwareWins() {
    val c = RecordCodecs.choose(listOf(avc("hw.avc", true, 0x10000), hevc("hw.hevc", true)), 1920, 1080)!!
    assertEquals("hw.hevc", c.name)
    assertTrue(c.hevc)
    assertNull(c.avcHighLevel)
  }

  @Test
  fun aSoftwareHevcEncoderIsNotTakenOverHardwareH264High() {
    val encoders = listOf(hevc("c2.android.hevc.encoder", false), avc("hw.avc", true, 0x2000))
    val c = RecordCodecs.choose(encoders, 1920, 1080)!!
    assertEquals("hw.avc", c.name)
    assertEquals(0x2000, c.avcHighLevel)
  }

  @Test
  fun aHardwareHevcEncoderTooSmallForTheSizeFallsBackToH264() {
    val c = RecordCodecs.choose(listOf(hevc("hw.hevc", true, upTo720), avc("hw.avc", true, 0x2000)), 1920, 1080)!!
    assertEquals("hw.avc", c.name)
  }

  @Test
  fun aPortraitFrameFitsAnEncoderDeclaredLandscape() {
    val landscapeOnly: (Int, Int) -> Boolean = { w, h -> w >= h }
    val c = RecordCodecs.choose(listOf(hevc("hw.hevc", true, landscapeOnly)), 1080, 1920)!!
    assertEquals("hw.hevc", c.name)
  }

  @Test
  fun h264PrefersHardwareThenHigh() {
    val software = avc("c2.android.avc.encoder", false, 0x1000)
    val hardwareBaseline = avc("hw.avc.base", true, null)
    val hardwareHigh = avc("hw.avc.high", true, 0x2000)
    assertEquals("hw.avc.high", RecordCodecs.choose(listOf(software, hardwareBaseline, hardwareHigh), 1280, 720)!!.name)
    assertEquals("hw.avc.base", RecordCodecs.choose(listOf(software, hardwareBaseline), 1280, 720)!!.name)
    assertEquals("c2.android.avc.encoder", RecordCodecs.choose(listOf(software), 1280, 720)!!.name)
    assertNull(RecordCodecs.choose(listOf(hardwareBaseline), 1280, 720)!!.avcHighLevel)
  }

  @Test
  fun nothingThatEncodesTheSizeIsNoChoice() {
    assertNull(RecordCodecs.choose(listOf(hevc("hw.hevc", true, upTo720), avc("hw.avc", true, 1, upTo720)), 3840, 2160))
    assertNull(RecordCodecs.choose(emptyList(), 1920, 1080))
  }

  @Test
  fun bitRatesAreTheIphones() {
    // 1920 × 1080 × 30 × 0.11 ≈ 6.8 Mbit/s: about 3 GB an hour of picture (RECORDING §2), H.264 a half more
    assertEquals(6_842_880, RecordCodecs.bitRate(1920, 1080, true))
    assertEquals(9_953_280, RecordCodecs.bitRate(1920, 1080, false))
  }

  @Test
  fun theMicrophoneTimelineCountsSamplesAndNeverGoesBack() {
    val clock = AudioClock(48_000)
    // 10 ms buffers arriving with up to 3 ms of scheduler jitter land exactly 10 ms apart
    val arrivals = listOf(10_000L, 21_000, 30_500, 43_000, 50_000)
    val placed = arrivals.map { clock.place(it, 480) }
    assertEquals(listOf(0L, 10_000, 20_000, 30_000, 40_000), placed)
    // A 200 ms gap in the capture: the timeline moves to the arrival stamp
    assertEquals(250_000L, clock.place(260_000, 480))
    // An early arrival never moves it back over sound already placed
    assertEquals(260_000L, clock.place(200_000, 480))
  }

  @Test
  fun sixteenBitStereoBecomesMono() {
    // Left 16384 (0.5), right −16384: their mean is silence; then full scale both sides
    val pcm = byteArrayOf(0x00, 0x40, 0x00, 0xC0.toByte(), 0xFF.toByte(), 0x7F, 0xFF.toByte(), 0x7F)
    val m = RecordPcm.mono16(pcm, 2, 2)
    assertEquals(0f, m[0], 1e-6f)
    assertEquals(32767f / 32768f, m[1], 1e-6f)
    assertArrayEquals(byteArrayOf(0xFF.toByte(), 0x7F, 0x01, 0x80.toByte()), RecordPcm.to16(floatArrayOf(1.5f, -1f)))
  }

  private fun tone(rate: Int, hz: Double, n: Int, from: Int = 0) =
    FloatArray(n) { sin(2 * PI * hz * (from + it) / rate).toFloat() }

  @Test
  fun upsamplingInTenMillisecondBuffersIsOneContinuousSignal() {
    val r = Resampler(16_000, 48_000)
    val out = ArrayList<Float>()
    for (b in 0 until 100) out.addAll(r.convert(tone(16_000, 440.0, 160, b * 160)).toList())
    // One second in, one second out (less the one-sample lookahead), and the tone is where it should be
    assertTrue(abs(out.size - 48_000) <= 3)
    val expect = tone(48_000, 440.0, out.size)
    val worst = out.indices.maxOf { abs(out[it] - expect[it]) }
    assertTrue("worst error $worst", worst < 0.01f)
  }

  @Test
  fun downsamplingKeepsTheEnvelopeAndTheLength() {
    val r = Resampler(48_000, 8_000)
    val out = ArrayList<Float>()
    // 100 ms of a constant 0.5, then 100 ms of silence, in 10 ms buffers
    for (b in 0 until 20) out.addAll(r.convert(FloatArray(480) { if (b < 10) 0.5f else 0f }).toList())
    assertEquals(1600, out.size)
    assertTrue(out.subList(0, 800).all { abs(it - 0.5f) < 1e-6f })
    assertTrue(out.subList(800, 1600).all { abs(it) < 1e-6f })
    // Speech's range passes: a 300 Hz tone keeps nearly all of its level
    assertTrue(Resampler(48_000, 8_000).convert(tone(48_000, 300.0, 4800)).maxOf { abs(it) } > 0.9f)
  }

  @Test
  fun theSameRateIsACopy() {
    val x = floatArrayOf(0.1f, 0.2f, 0.3f)
    assertArrayEquals(x, Resampler(48_000, 48_000).convert(x), 0f)
  }

  @Test
  fun theLayoutIsTheIphones() {
    assertEquals(956, RecordLayout.CELL)
    // Left cell 0…956, right 964…1920: the 8-pixel divider in the middle
    assertEquals((478.0 / 960 - 1).toFloat(), RecordLayout.anchorX(0), 1e-6f)
    assertEquals((1442.0 / 960 - 1).toFloat(), RecordLayout.anchorX(1), 1e-6f)
    assertEquals(-RecordLayout.anchorX(0), RecordLayout.anchorX(1), 1e-6f)
  }

  @Test
  fun bothSidesLastAsLongAsTheCall() {
    // The right side started 1.5 s after the left one and is 1 s longer
    assertEquals(listOf(0L to 2_500_000L, 1_500_000L to 0L), RecordLayout.places(1500.0, 10_000_000, 11_000_000))
    // The right side started 0.25 s before the left one
    assertEquals(listOf(250_000L to 0L, 0L to 250_000L), RecordLayout.places(-250.0, 10_000_000, 10_000_000))
    assertEquals(listOf(0L to 0L, 0L to 0L), RecordLayout.places(0.0, 5_000_000, 5_000_000))
  }

  @Test
  fun aShiftOfHoursIsRefusedNotComposedAsBlack() {
    assertTrue(RecordLayout.believable(0.0))
    assertTrue(RecordLayout.believable(-120_000.0))
    assertTrue(!RecordLayout.believable(120_001.0))
    assertTrue(!RecordLayout.believable(-3_600_000.0))
    assertTrue(!RecordLayout.believable(Double.NaN))
    assertTrue(!RecordLayout.believable(Double.POSITIVE_INFINITY))
  }

  @Test
  fun theTimingFileHasTheIphonesKeys() {
    val j = CallRecordingWriter.timingJson(
      startWallMs = 1_764_000_000_123,
      sessionHostNs = 987_654_321,
      framesUs = listOf(0, 33_333, 66_667),
      audioFirstUs = 4_000,
      audioRate = 48_000,
      clockInMs = 21,
    )
    assertEquals(
      "{\"v\":1,\"start_wall_ms\":1764000000123,\"session_host_ns\":987654321,\"frames_us\":[0,33333,66667]," +
        "\"audio_first_us\":4000,\"audio_rate\":48000,\"audio_stamp\":\"arrival\",\"clock_in_ms\":21}",
      j,
    )
    val empty = CallRecordingWriter.timingJson(0, 0, emptyList(), -1, 0, null)
    assertTrue(empty.contains("\"frames_us\":[],\"audio_first_us\":-1,\"audio_rate\":0,"))
    assertTrue(empty.endsWith("\"audio_stamp\":\"arrival\",\"clock_in_ms\":null}"))
  }

  @Test
  fun theShareSheetGetsOneKind() {
    assertEquals("video/*", AntennaRecorder.mimeOf(listOf("/r/call.mov")))
    assertEquals("video/*", AntennaRecorder.mimeOf(listOf("/r/mine/video.mov", "/r/theirs/video.mov")))
    assertEquals("audio/*", AntennaRecorder.mimeOf(listOf("/r/call.m4a")))
    assertEquals("*/*", AntennaRecorder.mimeOf(listOf("/r/mine/video.mov", "/r/mine/timing.json")))
  }
}
