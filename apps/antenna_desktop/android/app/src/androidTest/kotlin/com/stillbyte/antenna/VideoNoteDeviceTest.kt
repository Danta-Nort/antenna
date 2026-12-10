// SPDX-License-Identifier: AGPL-3.0-only
// A video message recorded on Android with the phone's own camera, microphone and codecs (D-213, VideoNoteRecorder.kt):
// an instrumented test, run on an emulator or a phone (`adb shell am instrument`, with the camera and the microphone
// granted: `adb install -g`), never on the build server. The live picture goes to an ImageReader, as the window's
// Flutter texture would take it, and once into a texture of the app's own Flutter engine. Checked: one H.264 720 × 720
// track and one AAC mono track, the length of the take, a first picture that is not black, a flip mid-take, `cancel`
// deleting the file, and a camera taken away mid-take (as a call takes it) ending the take by itself with a whole
// file. The first picture of each take is saved as a PNG in the app's external files folder (`circle-*.png`) for a
// look at its orientation (android-tools' circletest.sh pulls them).
package com.stillbyte.antenna

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.PixelFormat
import android.hardware.HardwareBuffer
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.media.ImageReader
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.view.Surface
import androidx.test.platform.app.InstrumentationRegistry
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.view.TextureRegistry
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.abs
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class VideoNoteDeviceTest {
  private val app = InstrumentationRegistry.getInstrumentation().targetContext
  private lateinit var root: File
  private val helper = HandlerThread("circle-test").apply { start() }
  private val handler = Handler(helper.looper)
  private val previewFrames = AtomicInteger()
  private lateinit var preview: ImageReader

  @Before
  fun setUp() {
    root = File(app.cacheDir, "circle-test").apply {
      deleteRecursively()
      mkdirs()
    }
    preview = ImageReader.newInstance(
      VideoNoteMath.SIDE, VideoNoteMath.SIDE, PixelFormat.RGBA_8888, 3,
      HardwareBuffer.USAGE_GPU_SAMPLED_IMAGE or HardwareBuffer.USAGE_GPU_COLOR_OUTPUT,
    )
    preview.setOnImageAvailableListener({ r ->
      r.acquireLatestImage()?.close()
      previewFrames.incrementAndGet()
    }, handler)
  }

  @After
  fun clean() {
    preview.close()
    helper.quitSafely()
    root.deleteRecursively()
  }

  private fun log(s: String) = Log.i("VideoNoteDeviceTest", s)

  private fun started(r: VideoNoteRecorder, front: Boolean = true, to: Surface = preview.surface): Boolean {
    r.setPreview(to)
    val latch = CountDownLatch(1)
    var error: String? = "no answer"
    var isFront = false
    r.start { e, f ->
      error = e
      isFront = f
      latch.countDown()
    }
    assertTrue("start answers", latch.await(10, TimeUnit.SECONDS))
    assertNull("started: $error", error)
    log("started, front=$isFront (asked $front)")
    return isFront
  }

  private fun stop(r: VideoNoteRecorder): Int {
    val latch = CountDownLatch(1)
    var ms = -1
    r.stop {
      ms = it
      latch.countDown()
    }
    assertTrue("stop answers", latch.await(10, TimeUnit.SECONDS))
    return ms
  }

  private fun since(t: Long) = ((System.nanoTime() - t) / 1_000_000).toInt()

  private data class Track(val mime: String, val format: MediaFormat)

  private fun tracks(f: File): List<Track> {
    val x = MediaExtractor()
    try {
      x.setDataSource(f.path)
      return (0 until x.trackCount).map { x.getTrackFormat(it).let { t -> Track(t.getString(MediaFormat.KEY_MIME)!!, t) } }
    } finally {
      x.release()
    }
  }

  /** The file's length (MediaMetadataRetriever) and its first picture. */
  private fun look(f: File): Pair<Long, Bitmap> {
    val r = MediaMetadataRetriever()
    try {
      r.setDataSource(f.path)
      val ms = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)!!.toLong()
      val first = r.getFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)!!
      return ms to first
    } finally {
      r.release()
    }
  }

  /** Mean luma 0…255 of a 16 × 16 grid. */
  private fun luma(b: Bitmap): Double {
    var sum = 0.0
    var n = 0
    for (y in 0 until 16) for (x in 0 until 16) {
      val c = b.getPixel(b.width * (2 * x + 1) / 32, b.height * (2 * y + 1) / 32)
      sum += 0.299 * Color.red(c) + 0.587 * Color.green(c) + 0.114 * Color.blue(c)
      n++
    }
    return sum / n
  }

  private fun keep(b: Bitmap, name: String) {
    val dir = app.getExternalFilesDir(null) ?: return
    File(dir, "circle-$name.png").outputStream().use { b.compress(Bitmap.CompressFormat.PNG, 100, it) }
  }

  /** Top-level MP4 boxes in order (the index's place: `moov` before `mdat` plays while it downloads). */
  private fun boxes(f: File): List<String> {
    val out = mutableListOf<String>()
    f.inputStream().buffered().use { s ->
      val head = ByteArray(8)
      var left = f.length()
      while (left >= 8 && s.read(head) == 8) {
        var size = ((head[0].toLong() and 255) shl 24) or ((head[1].toLong() and 255) shl 16) or
          ((head[2].toLong() and 255) shl 8) or (head[3].toLong() and 255)
        out.add(String(head, 4, 4, Charsets.US_ASCII))
        if (size == 1L) {
          val big = ByteArray(8)
          s.read(big)
          size = big.fold(0L) { a, b -> (a shl 8) or (b.toLong() and 255) }
          s.skip(size - 16)
        } else if (size < 8) {
          break
        } else {
          s.skip(size - 8)
        }
        left -= size
      }
    }
    return out
  }

  private fun checkFile(f: File, name: String, takeMs: Int, returnedMs: Int) {
    assertTrue("$name: the file is there", f.isFile && f.length() > 10_000)
    val t = tracks(f)
    log("$name: tracks ${t.map { it.format }} boxes ${boxes(f)} size ${f.length()}")
    val v = t.single { it.mime.startsWith("video/") }
    assertEquals(MediaFormat.MIMETYPE_VIDEO_AVC, v.mime)
    assertEquals(720, v.format.getInteger(MediaFormat.KEY_WIDTH))
    assertEquals(720, v.format.getInteger(MediaFormat.KEY_HEIGHT))
    val a = t.single { it.mime.startsWith("audio/") }
    assertEquals(MediaFormat.MIMETYPE_AUDIO_AAC, a.mime)
    assertEquals(1, a.format.getInteger(MediaFormat.KEY_CHANNEL_COUNT))
    assertEquals(2, t.size)
    val (ms, first) = look(f)
    val l = luma(first)
    log("$name: take $takeMs ms, recorder said $returnedMs ms, file $ms ms, first picture ${first.width}x${first.height} luma $l")
    keep(first, name)
    assertTrue("$name: the file's length $ms ≈ the take $takeMs", abs(ms - takeMs) < 700)
    assertTrue("$name: the recorder's length $returnedMs ≈ the file's $ms", abs(ms - returnedMs) < 400)
    assertEquals(720, first.width)
    assertEquals(720, first.height)
    assertTrue("$name: the first picture is not black (luma $l)", l > 16)
  }

  @Test
  fun aTakeIsASquareH264WithMonoAacAndAPicture() {
    val f = File(root, "take.mp4")
    val r = VideoNoteRecorder(app, f, true)
    started(r)
    val began = System.nanoTime()
    Thread.sleep(2_500)
    val took = since(began)
    val ms = stop(r)
    assertTrue("preview frames ${previewFrames.get()}", previewFrames.get() > 20)
    // The take: from about the start's answer (the first sample) to the stop
    checkFile(f, "take", took, ms)
  }

  @Test
  fun theLivePictureGoesToAFlutterTexture() {
    // The app's own engine (AntennaApp) and a texture as AntennaVideoNote makes it for the window
    val engine = FlutterEngineCache.getInstance().get(AntennaApp.ENGINE_ID)
    assertNotNull(engine)
    var producer: TextureRegistry.SurfaceProducer? = null
    var surface: Surface? = null
    val main = InstrumentationRegistry.getInstrumentation()
    main.runOnMainSync {
      producer = engine!!.renderer.createSurfaceProducer().apply { setSize(VideoNoteMath.SIDE, VideoNoteMath.SIDE) }
      surface = producer!!.surface
    }
    try {
      val f = File(root, "texture.mp4")
      val r = VideoNoteRecorder(app, f, true)
      started(r, to = surface!!)
      val began = System.nanoTime()
      Thread.sleep(1_500)
      val took = since(began)
      val ms = stop(r)
      checkFile(f, "texture", took, ms)
      r.setPreview(null)
    } finally {
      main.runOnMainSync { producer?.release() }
    }
  }

  @Test
  fun aFlipMidTakeKeepsOneFile() {
    val f = File(root, "flip.mp4")
    val r = VideoNoteRecorder(app, f, true)
    val wasFront = started(r)
    val began = System.nanoTime()
    Thread.sleep(1_500)
    val latch = CountDownLatch(1)
    var nowFront = wasFront
    r.flip {
      nowFront = it
      latch.countDown()
    }
    assertTrue("flip answers", latch.await(10, TimeUnit.SECONDS))
    val cams = app.getSystemService(CameraManager::class.java).cameraIdList.size
    log("flip: front $wasFront → $nowFront ($cams cameras)")
    if (cams > 1) assertFalse("the other camera", nowFront == wasFront)
    Thread.sleep(1_500)
    val took = since(began)
    val ms = stop(r)
    checkFile(f, "flip", took, ms)
    // The other camera's picture at the end, for a look at its orientation too
    MediaMetadataRetriever().apply {
      setDataSource(f.path)
      keep(getFrameAtTime((ms - 300) * 1_000L, MediaMetadataRetriever.OPTION_CLOSEST)!!, "flip-end")
      release()
    }
  }

  @Test
  fun cancelDeletesTheFile() {
    val f = File(root, "cancel.mp4")
    val r = VideoNoteRecorder(app, f, true)
    started(r)
    Thread.sleep(1_200)
    val latch = CountDownLatch(1)
    r.cancel { latch.countDown() }
    assertTrue("cancel answers", latch.await(10, TimeUnit.SECONDS))
    assertFalse("the file is gone", f.exists())
    // A stop afterwards still answers
    stop(r)
    assertFalse(f.exists())
  }

  @Test
  fun aCameraTakenAwayEndsTheTakeWithAWholeFile() {
    val f = File(root, "taken.mp4")
    val r = VideoNoteRecorder(app, f, true)
    val ended = CountDownLatch(1)
    var endedMs = -1
    r.onEnded = {
      endedMs = it
      ended.countDown()
    }
    started(r)
    Thread.sleep(2_000)
    // Another client opens the same camera, as a call does: the recorder's camera is disconnected
    val id = r.cameraId
    assertNotNull(id)
    val opened = CountDownLatch(1)
    var other: CameraDevice? = null
    app.getSystemService(CameraManager::class.java).openCamera(id!!, object : CameraDevice.StateCallback() {
      override fun onOpened(d: CameraDevice) {
        other = d
        opened.countDown()
      }

      override fun onDisconnected(d: CameraDevice) = d.close()

      override fun onError(d: CameraDevice, error: Int) = d.close()
    }, handler)
    try {
      assertTrue("the takeover opened the camera", opened.await(10, TimeUnit.SECONDS))
      assertTrue("the take ended by itself", ended.await(10, TimeUnit.SECONDS))
      log("taken: ended after $endedMs ms")
      assertTrue("what was recorded is kept ($endedMs ms)", endedMs > 1_000)
      // A stop afterwards hears the same length, nothing more
      assertEquals(endedMs, stop(r))
      checkFile(f, "taken", endedMs, endedMs)
    } finally {
      other?.close()
    }
  }
}
