// SPDX-License-Identifier: AGPL-3.0-only
// A call recording on Android with the phone's own codecs (RECORDING R-3): an instrumented test, run on an emulator
// or a phone (`adb shell am instrument`), never on the build server. A fake capture path stands in for the call
// engine: red or blue camera frames at 30 a second and a 440 Hz tone in 10 ms buffers, handed over in real time as a
// call's capture threads would. Checked: the files and formats the iPhone writes (and composes from), `timing.json`,
// the microphone read back for alignment, and the composed video's size, length, sound and layout (left red, right
// blue, the black divider between them).
package com.stillbyte.antenna

import android.graphics.Bitmap
import android.graphics.Color
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin
import kotlin.math.sqrt
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class RecordDeviceTest {
  private val app = InstrumentationRegistry.getInstrumentation().targetContext
  private lateinit var root: File

  @Before
  fun folder() {
    root = File(app.cacheDir, "record-test").apply {
      deleteRecursively()
      mkdirs()
    }
  }

  @After
  fun clean() {
    root.deleteRecursively()
  }

  /** YUV of a solid color (BT.601 limited range, what the encoders assume for camera frames). */
  private fun yuv(c: Int): Triple<Byte, Byte, Byte> {
    val r = Color.red(c)
    val g = Color.green(c)
    val b = Color.blue(c)
    val y = (16 + (65.738 * r + 129.057 * g + 25.064 * b) / 256).toInt()
    val u = (128 + (-37.945 * r - 74.494 * g + 112.439 * b) / 256).toInt()
    val v = (128 + (112.439 * r - 94.154 * g - 18.285 * b) / 256).toInt()
    return Triple(y.toByte(), u.toByte(), v.toByte())
  }

  /**
   * Records [seconds] of a [color] picture of [width]×[height] (none when [video] is false) and a tone into
   * `dir/mine`, as the call engine's capture path would hand them over, and returns the folder.
   */
  private fun record(
    name: String,
    video: Boolean,
    color: Int,
    width: Int = 1280,
    height: Int = 720,
    seconds: Double = 2.0,
    breakAfter: Double? = null,
  ): File {
    val dir = File(root, name)
    val failed = CountDownLatch(1)
    val w = CallRecordingWriter(dir, video, RecordCodecs::onDevice) { failed.countDown() }
    val (y, u, v) = yuv(color)
    val yPlane = ByteBuffer.allocateDirect(width * height).apply { repeat(capacity()) { put(y) } }
    val uPlane = ByteBuffer.allocateDirect(width * height / 4).apply { repeat(capacity()) { put(u) } }
    val vPlane = ByteBuffer.allocateDirect(width * height / 4).apply { repeat(capacity()) { put(v) } }
    val start = System.nanoTime()
    var sample = 0L
    var frame = 0
    val end = start + (seconds * 1e9).toLong()
    while (System.nanoTime() < end) {
      val now = System.nanoTime()
      // The microphone: every 10 ms buffer due by now
      while (sample * 1_000_000_000L / 48_000 + 10_000_000 <= now - start) {
        val pcm = ByteArray(480 * 2)
        for (i in 0 until 480) {
          val s = (sin(2 * PI * 440 * (sample + i) / 48_000) * 0.5 * 32767).toInt()
          pcm[i * 2] = s.toByte()
          pcm[i * 2 + 1] = (s shr 8).toByte()
        }
        sample += 480
        w.onAudio(pcm, 480, 1, 48_000, System.nanoTime())
      }
      // The camera: one frame every 33 ms, stamped with its capture time
      if (video && now - start >= frame * 1_000_000_000L / 30) {
        val half = width / 2
        w.onVideoFrame(
          RecordFrame(
            width, height, 0, now, yPlane.duplicate(), width, uPlane.duplicate(), half, vPlane.duplicate(), half,
          ) {},
        )
        frame++
      }
      // From [breakAfter] on, frames the encoder cannot take (a picture shorter than its size says), until one
      // reaches it past the frames waiting: the writer breaks there
      if (video && breakAfter != null && failed.count > 0 && now - start >= (breakAfter * 1e9).toLong()) {
        val tiny = ByteBuffer.allocateDirect(16)
        w.onVideoFrame(
          RecordFrame(width, height, 0, now + 1_000_000, tiny, width, tiny, width / 2, tiny, width / 2) {},
        )
      }
      Thread.sleep(2)
    }
    val done = CountDownLatch(1)
    w.stop(21) { done.countDown() }
    assertTrue("the recording finished", done.await(20, TimeUnit.SECONDS))
    if (breakAfter == null) {
      assertEquals("the writer never failed", 1L, failed.count)
    } else {
      assertEquals("the break was reported", 0L, failed.count)
    }
    return dir
  }

  private class Track(val mime: String, val format: MediaFormat)

  private fun tracks(f: File): List<Track> {
    val ex = MediaExtractor()
    try {
      ex.setDataSource(f.path)
      return (0 until ex.trackCount).map { i ->
        ex.getTrackFormat(i).let { t -> Track(t.getString(MediaFormat.KEY_MIME)!!, t) }
      }
    } finally {
      ex.release()
    }
  }

  private fun durationMs(f: File): Long {
    val r = MediaMetadataRetriever()
    try {
      r.setDataSource(f.path)
      return r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)!!.toLong()
    } finally {
      r.release()
    }
  }

  @Test
  fun aVideoRecordingIsTheIphonesFiles() {
    val dir = record("video", true, Color.RED)
    val mov = File(dir, "mine/video.mov")
    assertTrue(mov.isFile)
    val t = tracks(mov)
    val video = t.single { it.mime.startsWith("video/") }
    val audio = t.single { it.mime.startsWith("audio/") }
    val expected = RecordCodecs.choose(RecordCodecs.onDevice(), 1280, 720)!!
    android.util.Log.i("RecordDeviceTest", "encoder ${expected.name} ${expected.mime} high=${expected.avcHighLevel}")
    assertEquals(expected.mime, video.mime)
    assertEquals(1280, video.format.getInteger(MediaFormat.KEY_WIDTH))
    assertEquals(720, video.format.getInteger(MediaFormat.KEY_HEIGHT))
    assertEquals(MediaFormat.MIMETYPE_AUDIO_AAC, audio.mime)
    assertEquals(48_000, audio.format.getInteger(MediaFormat.KEY_SAMPLE_RATE))
    assertEquals(1, audio.format.getInteger(MediaFormat.KEY_CHANNEL_COUNT))
    assertTrue("about two seconds: ${durationMs(mov)}", abs(durationMs(mov) - 2000) < 400)

    val timing = JSONObject(File(dir, "mine/timing.json").readText())
    assertEquals(1, timing.getInt("v"))
    assertEquals(21, timing.getInt("clock_in_ms"))
    assertEquals("arrival", timing.getString("audio_stamp"))
    assertEquals(48_000, timing.getInt("audio_rate"))
    assertTrue(abs(timing.getLong("start_wall_ms") - System.currentTimeMillis()) < 60_000)
    val frames = timing.getJSONArray("frames_us")
    assertTrue("most of 60 frames kept: ${frames.length()}", frames.length() >= 45)
    assertEquals(0L, frames.getLong(0))
    for (i in 1 until frames.length()) assertTrue(frames.getLong(i) > frames.getLong(i - 1))
    assertTrue(timing.getLong("audio_first_us") in 0..100_000)

    // The microphone read back for alignment: two seconds of the tone at 8 kHz
    val pcm = RecordComposer.pcm(mov.path, 8000, 600)
    assertNotNull(pcm)
    assertTrue("length ${pcm!!.size}", abs(pcm.size - 16_000) < 3_200)
    val rms = sqrt(pcm.drop(4000).take(8000).map { it * it }.average())
    assertTrue("the tone is there: rms $rms", rms > 0.2)
  }

  @Test
  fun aRecordingThatBreaksKeepsWhatWasWrittenUpToTheBreak() {
    val dir = record("broken", true, Color.RED, seconds = 2.0, breakAfter = 1.0)
    val mov = File(dir, "mine/video.mov")
    assertTrue("the file stays", mov.isFile)
    val t = tracks(mov)
    assertTrue("a readable picture track", t.any { it.mime.startsWith("video/") })
    assertTrue("up to the break, about a second: ${durationMs(mov)}", durationMs(mov) in 500..1500)
    val timing = JSONObject(File(dir, "mine/timing.json").readText())
    assertTrue(timing.getJSONArray("frames_us").length() in 15..45)
  }

  @Test
  fun aVoiceOnlyRecordingIsAudioM4a() {
    val dir = record("voice", false, 0)
    assertFalse(File(dir, "mine/video.mov").exists())
    val m4a = File(dir, "mine/audio.m4a")
    val t = tracks(m4a)
    assertEquals(listOf(MediaFormat.MIMETYPE_AUDIO_AAC), t.map { it.mime })
    assertTrue(JSONObject(File(dir, "mine/timing.json").readText()).getJSONArray("frames_us").length() == 0)
  }

  private fun composeResult(dir: File, left: File, right: File, deltaMs: Double): Result<String> {
    val done = CountDownLatch(1)
    var result: Result<String>? = null
    RecordComposer(app).compose(dir, left, right, deltaMs) {
      result = it
      done.countDown()
    }
    assertTrue("composed in time", done.await(180, TimeUnit.SECONDS))
    return result!!
  }

  private fun compose(dir: File, left: File, right: File, deltaMs: Double) =
    File(composeResult(dir, left, right, deltaMs).getOrThrow())

  private fun frameAt(f: File, us: Long): Bitmap {
    val r = MediaMetadataRetriever()
    try {
      r.setDataSource(f.path)
      return r.getFrameAtTime(us, MediaMetadataRetriever.OPTION_CLOSEST)!!
    } finally {
      r.release()
    }
  }

  private fun near(c: Int, want: Int) =
    abs(Color.red(c) - Color.red(want)) < 60 &&
      abs(Color.green(c) - Color.green(want)) < 60 &&
      abs(Color.blue(c) - Color.blue(want)) < 60

  private fun at(b: Bitmap, x: Int) = b.getPixel(x, 540).let { "${Integer.toHexString(it)} at $x" }

  @Test
  fun theComposedVideoIsSideBySideOnOneTimeline() {
    val left = File(record("left", true, Color.RED), "mine/video.mov")
    // The other side is a phone held upright: a portrait picture fills its half, cropped
    val right = File(record("right", true, Color.BLUE, width = 720, height = 1280), "mine/video.mov")
    val out = compose(root, left, right, 500.0)
    assertEquals("call.mov", out.name)
    assertFalse(File(root, ".part-call.mov").exists())
    val t = tracks(out)
    val video = t.single { it.mime.startsWith("video/") }
    val audio = t.single { it.mime.startsWith("audio/") }
    assertEquals(1920, video.format.getInteger(MediaFormat.KEY_WIDTH))
    assertEquals(1080, video.format.getInteger(MediaFormat.KEY_HEIGHT))
    assertEquals(48_000, audio.format.getInteger(MediaFormat.KEY_SAMPLE_RATE))
    assertEquals(2, audio.format.getInteger(MediaFormat.KEY_CHANNEL_COUNT))
    // The right side starts half a second in: the call lasts two and a half seconds
    assertTrue("length ${durationMs(out)}", abs(durationMs(out) - 2500) < 400)

    val r = MediaMetadataRetriever()
    val shot: Bitmap
    try {
      r.setDataSource(out.path)
      shot = r.getFrameAtTime(1_500_000, MediaMetadataRetriever.OPTION_CLOSEST)!!
    } finally {
      r.release()
    }
    assertTrue("left is red: ${at(shot, 478)}", near(shot.getPixel(478, 540), Color.RED))
    assertTrue("right is blue: ${at(shot, 1442)}", near(shot.getPixel(1442, 540), Color.BLUE))
    assertTrue("the divider is black: ${at(shot, 960)}", near(shot.getPixel(960, 540), Color.BLACK))
    // Before the right side starts, its half is black and the left one plays
    val early = MediaMetadataRetriever().run {
      try {
        setDataSource(out.path)
        getFrameAtTime(200_000, MediaMetadataRetriever.OPTION_CLOSEST)!!
      } finally {
        release()
      }
    }
    assertTrue(near(early.getPixel(478, 540), Color.RED))
    assertTrue("right not yet: ${at(early, 1442)}", near(early.getPixel(1442, 540), Color.BLACK))
  }

  @Test
  fun aVoiceOnlyCallComposesToStereoM4a() {
    val left = File(record("vl", false, 0), "mine/audio.m4a")
    val right = File(record("vr", false, 0), "mine/audio.m4a")
    val out = compose(root, left, right, -250.0)
    assertEquals("call.m4a", out.name)
    val t = tracks(out)
    assertEquals(listOf(MediaFormat.MIMETYPE_AUDIO_AAC), t.map { it.mime })
    assertEquals(48_000, t[0].format.getInteger(MediaFormat.KEY_SAMPLE_RATE))
    assertEquals(2, t[0].format.getInteger(MediaFormat.KEY_CHANNEL_COUNT))
    assertTrue("length ${durationMs(out)}", abs(durationMs(out) - 2250) < 400)
  }

  @Test
  fun aSideRecordedWithoutItsCameraKeepsItsHalfBlack() {
    val left = File(record("cam", true, Color.RED), "mine/video.mov")
    val right = File(record("nocam", false, 0), "mine/audio.m4a")
    val out = compose(root, left, right, 0.0)
    assertEquals("call.mov", out.name)
    val t = tracks(out)
    assertEquals(1920, t.single { it.mime.startsWith("video/") }.format.getInteger(MediaFormat.KEY_WIDTH))
    val audio = t.single { it.mime.startsWith("audio/") }
    assertEquals(48_000, audio.format.getInteger(MediaFormat.KEY_SAMPLE_RATE))
    assertEquals(2, audio.format.getInteger(MediaFormat.KEY_CHANNEL_COUNT))
    val shot = frameAt(out, 1_000_000)
    assertTrue("left is red: ${at(shot, 478)}", near(shot.getPixel(478, 540), Color.RED))
    assertTrue("right is black: ${at(shot, 1442)}", near(shot.getPixel(1442, 540), Color.BLACK))
  }

  @Test
  fun aShiftOfHoursIsRefusedNotComposed() {
    val left = File(record("hl", false, 0, seconds = 1.0), "mine/audio.m4a")
    val right = File(record("hr", false, 0, seconds = 1.0), "mine/audio.m4a")
    // A contact's sidecar claiming its recording started an hour later
    val r = composeResult(root, left, right, 3_600_000.0)
    assertTrue(r.isFailure)
    assertFalse(File(root, "call.m4a").exists())
    assertFalse(File(root, ".part-call.m4a").exists())
  }

  /**
   * Where the phone reads a contact's recording track (RECORDING §6): the microphone read back for alignment
   * (MediaExtractor and MediaCodec) and the composition (Media3 Transformer) are expected to leave the container's
   * parsing to the system's media extractor service, or to Media3's own extractors in Kotlin and Java, and the decoding
   * to the system's codec services. Neither the platform's native extractors nor its codec libraries may be loaded into
   * the app's process. Checked from this process's memory map, which must show the media JNI library the calls use
   * (otherwise the map tells nothing).
   */
  @Test
  fun aContactsTrackIsParsedAndDecodedOutsideTheAppProcess() {
    val left = File(record("ol", true, Color.RED, seconds = 1.0), "mine/video.mov")
    val right = File(record("or", true, Color.BLUE, seconds = 1.0), "mine/video.mov")
    assertNotNull(RecordComposer.pcm(right.path, 8000, 600))
    compose(root, left, right, 0.0)
    val maps = File("/proc/self/maps").readLines().map { it.substringAfterLast(' ') }.filter { it.endsWith(".so") }
      .distinct()
    val media = maps.filter { "media" in it || "codec" in it || "extractor" in it || "stagefright" in it }
    android.util.Log.i("RecordDeviceTest", "media libraries in the app: $media")
    assertTrue("the map shows the media JNI library", maps.any { it.endsWith("/libmedia_jni.so") })
    val native = maps.filter {
      "/extractors/" in it || it.endsWith("extractor.so") || "libcodec2_soft_" in it || "libstagefright_soft_" in it
    }
    assertTrue("no native parser or codec of the system in the app: $native", native.isEmpty())
  }
}
