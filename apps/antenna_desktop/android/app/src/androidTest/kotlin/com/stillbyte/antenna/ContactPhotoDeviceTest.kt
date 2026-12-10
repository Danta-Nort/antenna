// SPDX-License-Identifier: AGPL-3.0-only
// Where Android decodes a contact's HEIC or AVIF photo (D-226 asks this on every platform): an instrumented test,
// run on an emulator or a phone, never on the build server. The window draws a photo through Flutter, whose engine
// hands every format its own codecs do not read (HEIF, AVIF) to android.graphics.ImageDecoder in the app's process, as
// FlutterImageDecoder does: a ByteBuffer source, sRGB, the software allocator. Two measures, since a decoder linked
// into a system library shows no library of its own: the decoder libraries in the app's memory map, and how busy the
// whole app is during a decode, its CPU time over the wall time. A decoder in this process keeps it busy all along (a
// JPEG of the same size, which Skia decodes here, is the control: about 1); a decode in a media service leaves it
// waiting on binder, busy only to take the pixels over (measured about 0.25 on the API 36 emulator).
// Samples (assets/): contact-photo.heic is crates/antenna-files/tests/corpus/media/photo.heic (2016×1512, HEVC tiles
// in a grid); contact-photo.avif is `ffmpeg -f lavfi -i testsrc2=size=2016x1512 -frames:v 1 -c:v libaom-av1
// -still-picture 1 -cpu-used 8 -crf 40 -pix_fmt yuv420p` (ffmpeg 7, libaom).
package com.stillbyte.antenna

import android.graphics.Bitmap
import android.graphics.ColorSpace
import android.graphics.ImageDecoder
import android.os.Process
import android.util.Log
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.nio.ByteBuffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ContactPhotoDeviceTest {
  private val assets = InstrumentationRegistry.getInstrumentation().context.assets

  private fun libraries(): Set<String> =
    File("/proc/self/maps").readLines().map { it.substringAfterLast(' ') }.filter { it.endsWith(".so") }.toSet()

  private class Decode(val width: Int, val cpuMs: Double, val wallMs: Double, val loaded: Set<String>) {
    /** How busy the app was while it decoded: its CPU time over the wall time. */
    val busy get() = cpuMs / wallMs
  }

  /**
   * Decodes [bytes] the way Flutter's engine does on Android, once to load what it needs and then [RUNS] times
   * measured: the whole process's CPU time per decode (every thread of the app, a decoder's workers too) and the wall
   * time.
   */
  private fun decode(name: String, bytes: ByteArray): Decode {
    val before = libraries()
    fun once(): Int {
      val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(bytes))) { d, _, _ ->
        d.setTargetColorSpace(ColorSpace.get(ColorSpace.Named.SRGB))
        d.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
      }
      return bitmap.width.also { bitmap.recycle() }
    }
    once()
    val cpu0 = Process.getElapsedCpuTime()
    val wall0 = System.nanoTime()
    var width = 0
    repeat(RUNS) { width = once() }
    val cpuMs = (Process.getElapsedCpuTime() - cpu0).toDouble() / RUNS
    val r = Decode(width, cpuMs, (System.nanoTime() - wall0) / 1e6 / RUNS, libraries() - before)
    Log.i(
      "ContactPhotoDeviceTest",
      "$name ${r.width} wide: app cpu ${"%.1f".format(r.cpuMs)} ms of ${"%.1f".format(r.wallMs)} ms wall a decode; " +
        "loaded ${r.loaded.sorted()}",
    )
    return r
  }

  private fun asset(name: String) = assets.open(name).use { it.readBytes() }

  /** A JPEG of the photos' size with detail in every block, which Skia decodes in this process: the control. */
  private fun jpeg(): ByteArray {
    val w = 2016
    val h = 1512
    val random = java.util.Random(7)
    val pixels = IntArray(w * h) { i ->
      android.graphics.Color.rgb((i % w) * 255 / w, random.nextInt(256), (i / w) * 255 / h)
    }
    val bitmap = Bitmap.createBitmap(pixels, w, h, Bitmap.Config.ARGB_8888)
    return java.io.ByteArrayOutputStream().use {
      bitmap.compress(Bitmap.CompressFormat.JPEG, 90, it)
      it.toByteArray()
    }
  }

  @Test
  fun aContactsHeicAndAvifPhotoAreDecodedOutsideTheAppProcess() {
    val control = decode("control.jpg", jpeg())
    val heic = decode("contact-photo.heic", asset("contact-photo.heic"))
    val avif = decode("contact-photo.avif", asset("contact-photo.avif"))
    assertEquals(2016, heic.width)
    assertEquals(2016, avif.width)
    val decoders = libraries().filter {
      listOf("avif", "dav1d", "gav1", "libaom", "codec2_soft", "stagefright_soft", "extractor").any { k -> k in it }
    }
    Log.i("ContactPhotoDeviceTest", "decoder-like libraries in the app: ${decoders.sorted()}")
    assertTrue("the measure sees a decode in this process: busy ${control.busy}", control.busy > 0.8)
    assertTrue("no AV1 or HEVC decoder, no extractor in the app: $decoders", decoders.isEmpty())
    assertTrue("HEIC decoded elsewhere: busy ${heic.busy}", heic.busy < 0.5)
    assertTrue("AVIF decoded elsewhere: busy ${avif.busy}", avif.busy < 0.5)
  }

  private companion object {
    const val RUNS = 6
  }
}
