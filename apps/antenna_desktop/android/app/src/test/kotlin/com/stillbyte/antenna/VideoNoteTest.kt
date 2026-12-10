// SPDX-License-Identifier: AGPL-3.0-only
// A video message on Android on the JVM (D-213, VideoNoteMath.kt): the picture is upright and never mirrored for every
// sensor orientation, front and back, whether or not Android already turned (and mirrored) the camera's stream; the
// centre square; the camera's size and frame rate; the clocks; the warm-up; and how a take ends, including a camera
// taken away by a call (a fake recorder: the file finishes once, `ended` is reported once, a stop meanwhile hears the
// same length). The camera and the codecs themselves are checked on a device (VideoNoteDeviceTest).
package com.stillbyte.antenna

import com.stillbyte.antenna.VideoNoteMath.M2
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class VideoNoteTest {
  private val w = 1280
  private val h = 720

  /**
   * A SurfaceTexture matrix as Android hands it out for a stream it reads with [reading] (from a point of the shown
   * picture to the buffer's point, centred, y down): the reading, the row flip for GL, about the centre.
   */
  private fun st(reading: M2): FloatArray {
    val g = reading * M2(1, 0, 0, -1)
    val cs = 0.5f - 0.5f * (g.a + g.b)
    val ct = 0.5f - 0.5f * (g.c + g.d)
    return floatArrayOf(
      g.a.toFloat(), g.c.toFloat(), 0f, 0f,
      g.b.toFloat(), g.d.toFloat(), 0f, 0f,
      0f, 0f, 1f, 0f,
      cs, ct, 0f, 1f,
    )
  }

  /** The buffer's pixel (x right, y down) the file's point (u right, v up, 0…1) shows. */
  private fun pixel(m: FloatArray, u: Float, v: Float): Pair<Int, Int> {
    val (s, t) = VideoNoteMath.apply(m, u, v)
    return Math.round(s * w) to Math.round(t * h)
  }

  private val mirrorX = M2(-1, 0, 0, 1)
  private val identity = M2(1, 0, 0, 1)

  /** Where the file's top-left and top-right corners come from in a 1280 × 720 buffer, per sensor orientation. */
  private val corners = mapOf(
    // Already upright: the centre square's own corners
    0 to listOf(280 to 0, 1000 to 0),
    // Turned a quarter clockwise to be upright: the top comes from the buffer's left edge
    90 to listOf(280 to 720, 280 to 0),
    180 to listOf(1000 to 720, 280 to 720),
    270 to listOf(1000 to 0, 1000 to 720),
  )

  @Test
  fun everyOrientationIsUprightAndNeverMirrored() {
    for ((theta, want) in corners) {
      val upright = VideoNoteMath.uprightReading(theta)
      val streams = mapOf(
        // Android turned the preview stream itself (the usual case), the back camera
        "turned" to upright,
        // ... and mirrored the front camera's, as a selfie preview
        "turned and mirrored" to upright * mirrorX,
        // A HAL that hands the sensor's buffer as it is
        "as is" to identity,
        // ... or mirrored only
        "mirrored only" to mirrorX,
        // A stream turned some other way (the iPhone 17's front camera was such a case)
        "turned a quarter more" to upright * VideoNoteMath.uprightReading(90),
      )
      for ((name, reading) in streams) {
        val m = VideoNoteMath.texMatrix(st(reading), theta, w, h)
        assertEquals("$theta $name: top-left", want[0], pixel(m, 0f, 1f))
        assertEquals("$theta $name: top-right", want[1], pixel(m, 1f, 1f))
        // The middle stays the middle
        assertEquals("$theta $name: centre", 640 to 360, pixel(m, 0.5f, 0.5f))
      }
    }
  }

  @Test
  fun aPortraitBufferIsCutToItsMiddleToo() {
    // A camera that already hands portrait frames (720 × 1280) and needs no turn
    val m = VideoNoteMath.texMatrix(st(identity), 0, 720, 1280)
    val (s, t) = VideoNoteMath.apply(m, 0f, 1f)
    assertEquals(0f, s, 1e-4f)
    assertEquals(280f / 1280f, t, 1e-4f)
    val (s2, t2) = VideoNoteMath.apply(m, 1f, 0f)
    assertEquals(1f, s2, 1e-4f)
    assertEquals(1000f / 1280f, t2, 1e-4f)
  }

  @Test
  fun aMirrorIsSeenInTheStreamsMatrix() {
    assertFalse(VideoNoteMath.mirrored(st(VideoNoteMath.uprightReading(90))))
    assertTrue(VideoNoteMath.mirrored(st(VideoNoteMath.uprightReading(270) * mirrorX)))
    // Android's crop scales the entries a little; only their signs count
    val cropped = st(VideoNoteMath.uprightReading(90)).map { if (it == 1f) 0.998f else if (it == -1f) -0.998f else it }
    assertEquals(VideoNoteMath.uprightReading(90), VideoNoteMath.streamReading(cropped.toFloatArray()))
  }

  @Test
  fun theCameraStreamIsThe720pOne() {
    val phone = listOf(4032 to 3024, 1920 to 1080, 1440 to 1080, 1280 to 960, 1280 to 720, 640 to 480, 352 to 288)
    assertEquals(1280 to 720, VideoNoteMath.streamSize(phone))
    // No 720p: the smallest that still has 720 rows, not the sensor's whole picture
    assertEquals(1280 to 960, VideoNoteMath.streamSize(listOf(4032 to 3024, 1920 to 1080, 1280 to 960, 640 to 480)))
    // Only small ones: the largest there is
    assertEquals(640 to 480, VideoNoteMath.streamSize(listOf(320 to 240, 640 to 480)))
    assertNull(VideoNoteMath.streamSize(emptyList()))
  }

  @Test
  fun thirtyFramesASecond() {
    assertEquals(30 to 30, VideoNoteMath.fpsRange(listOf(15 to 15, 7 to 30, 30 to 30, 24 to 24)))
    assertEquals(15 to 30, VideoNoteMath.fpsRange(listOf(7 to 30, 15 to 30, 60 to 60)))
    assertEquals(30 to 60, VideoNoteMath.fpsRange(listOf(15 to 15, 30 to 60)))
  }

  @Test
  fun theClocksMeet() {
    val now = 50_000_000_000L
    // A realtime-stamped frame 30 ms ago, with the realtime clock 7 s ahead of the monotonic one
    assertEquals(now - 30_000_000, VideoNoteMath.cameraToMono(now + 7_000_000_000L - 30_000_000, true, 7_000_000_000L, now))
    assertEquals(now - 30_000_000, VideoNoteMath.cameraToMono(now - 30_000_000, false, 7_000_000_000L, now))
    // A camera with a clock of its own: the arrival time
    assertEquals(now, VideoNoteMath.cameraToMono(12_345, false, 0, now))
    // The microphone: frame 44 100 at a known time; frame 0 a second before
    val base = VideoNoteMath.audioBase(now, 44_100, 44_100)
    assertEquals(now - 1_000_000_000L, base)
    assertEquals(now + 500_000_000L, VideoNoteMath.audioPts(base, 66_150, 44_100))
  }

  @Test
  fun theWarmUpSkipsBlackAndClimbingFramesForAtMostAMoment() {
    val ms = 1_000_000L
    val w = VideoNoteMath.WarmUp()
    // Black, then climbing fast (the iPhone's numbers): not written
    for ((i, mean) in listOf(2.0, 2.0, 2.0, 30.0, 38.0, 40.0, 41.0).withIndex()) {
      assertFalse("frame $i", w.frame(i * 33 * ms, mean, false))
    }
    // Settled (less than 15 % over three frames): written, and every frame after it
    assertTrue(w.frame(233 * ms, 42.0, false))
    assertTrue(w.frame(266 * ms, 3.0, true))
    // A dark room: written once the moment has passed
    val dark = VideoNoteMath.WarmUp()
    var t = 0L
    while (!dark.frame(t, 4.0, false)) t += 33 * ms
    assertTrue(t >= 600 * ms && t < 700 * ms)
    // The camera says it is still adjusting: waits too, then the other camera warms up again after a flip
    val adj = VideoNoteMath.WarmUp()
    assertFalse(adj.frame(0, 80.0, true))
    assertFalse(adj.frame(33 * ms, 80.0, false))
    assertFalse(adj.frame(66 * ms, 80.0, true))
    assertTrue(adj.frame(100 * ms, 80.0, false))
    adj.reset()
    assertTrue(adj.warming)
    assertFalse(adj.frame(200 * ms, 1.0, false))
  }

  @Test
  fun theFileStartsAtTheFirstSampleAndEndsAtAMinute() {
    val ms = 1_000_000L
    val t = VideoNoteMath.Timeline()
    // The microphone first, the camera warms up 400 ms
    assertEquals(1_000 * ms, t.begin(1_000 * ms))
    assertEquals(1_000 * ms, t.begin(1_050 * ms))
    assertEquals(0, t.durationMs())
    // The first picture covers the start; the next ones are at their own time, never backwards
    assertEquals(1_000 * ms, t.video(1_400 * ms))
    assertEquals(1_433 * ms, t.video(1_433 * ms))
    assertEquals(1_433 * ms + 1_000, t.video(1_420 * ms))
    assertEquals(433, t.durationMs())
    assertEquals(-50_000L, t.fileUs(950 * ms))
    assertEquals(433_000L, t.fileUs(1_433 * ms))
    assertFalse(t.atLimit(60_999 * ms))
    assertTrue(t.atLimit(61_000 * ms))
  }

  /** A fake take: [finishes] counts how often the file was finished; [complete] ends the finishing with a length. */
  private class FakeTake {
    var finishes = 0
    var complete: ((Int) -> Unit)? = null
    val ending = VideoNoteMath.Ending { c ->
      finishes++
      complete = c
    }
    val ended = mutableListOf<Int>()

    /** What VideoNoteRecorder does on CameraDevice onDisconnected / onError, and at the longest take. */
    fun cameraTaken() = ending.byItself { ended.add(it) }
  }

  @Test
  fun aCameraTakenByACallFinishesTheFileOnceAndReportsIt() {
    val f = FakeTake()
    f.cameraTaken()
    assertEquals(1, f.finishes)
    assertTrue(f.ending.finishing)
    assertTrue("reported once the file is whole", f.ended.isEmpty())
    // The camera's onError after its onDisconnected, and the person letting go meanwhile
    f.cameraTaken()
    var stopped = -1
    f.ending.finish { stopped = it }
    assertEquals(1, f.finishes)
    f.complete!!(2_400)
    assertEquals(listOf(2_400), f.ended)
    assertEquals(2_400, stopped)
    // Anything later hears the same length and nothing is reported again
    f.cameraTaken()
    var again = -1
    f.ending.finish { again = it }
    assertEquals(2_400, again)
    assertEquals(listOf(2_400), f.ended)
    assertEquals(1, f.finishes)
  }

  @Test
  fun aCameraTakenAfterStopIsNotReported() {
    val f = FakeTake()
    var stopped = -1
    f.ending.finish { stopped = it }
    f.cameraTaken()
    f.complete!!(1_800)
    assertEquals(1_800, stopped)
    assertTrue(f.ended.isEmpty())
  }

  @Test
  fun aCancelledTakeReportsNothing() {
    val f = FakeTake()
    f.ending.cancelled()
    f.cameraTaken()
    var stopped = -1
    f.ending.finish { stopped = it }
    assertEquals(0, stopped)
    assertEquals(0, f.finishes)
    assertTrue(f.ended.isEmpty())
  }
}
