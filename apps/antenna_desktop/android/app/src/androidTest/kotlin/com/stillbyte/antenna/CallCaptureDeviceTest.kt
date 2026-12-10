// SPDX-License-Identifier: AGPL-3.0-only
// What a consented recording takes from a call on Android (CallCaptureWebRtc.kt): an instrumented test, run on an
// emulator or a phone, never on the build server. The plugin's own track wrappers stand in for a call's: a video source
// with the plugin's LocalVideoTrack as its processor (as getUserMedia sets it up), a LocalAudioTrack, and the adapter
// the audio module reports the microphone to. A synthetic camera (a bright bar on black, 640×480) and a synthetic
// microphone (a tone) are handed in by hand. Checked: the recording gets the picture and the sound while both are on,
// black frames of the camera's size while the camera is off and silence while the microphone is muted (mute and camera
// off only switch the tracks off; the taps sit before that switch), the picture and sound again once switched back
// on, silence from a microphone track that is gone, and nothing at all once the tap is removed.
package com.stillbyte.antenna

import android.media.AudioFormat
import androidx.test.platform.app.InstrumentationRegistry
import com.cloudwebrtc.webrtc.audio.LocalAudioTrack
import com.cloudwebrtc.webrtc.audio.RecordSamplesReadyCallbackAdapter
import com.cloudwebrtc.webrtc.video.LocalVideoTrack
import java.util.Collections
import kotlin.math.PI
import kotlin.math.sin
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.webrtc.JavaI420Buffer
import org.webrtc.MediaConstraints
import org.webrtc.PeerConnectionFactory
import org.webrtc.VideoFrame
import org.webrtc.audio.JavaAudioDeviceModule

class CallCaptureDeviceTest {
  private val app = InstrumentationRegistry.getInstrumentation().targetContext
  private val closers = ArrayList<() -> Unit>()

  @After
  fun close() {
    closers.asReversed().forEach { runCatching(it) }
  }

  /** What the recording got: per frame its size and its lightest and darkest luma and chroma; per buffer its peak. */
  private class Got : CallCaptureSink {
    class Frame(val width: Int, val height: Int, val maxY: Int, val minY: Int, val chroma: Set<Int>)

    val frames: MutableList<Frame> = Collections.synchronizedList(ArrayList())
    val peaks: MutableList<Int> = Collections.synchronizedList(ArrayList())

    override fun onVideoFrame(frame: RecordFrame) {
      var maxY = 0
      var minY = 255
      for (r in 0 until frame.height) {
        for (c in 0 until frame.width) {
          val v = frame.y.get(r * frame.strideY + c).toInt() and 0xff
          if (v > maxY) maxY = v
          if (v < minY) minY = v
        }
      }
      val chroma = HashSet<Int>()
      for (r in 0 until (frame.height + 1) / 2) {
        for (c in 0 until (frame.width + 1) / 2) {
          chroma.add(frame.u.get(r * frame.strideU + c).toInt() and 0xff)
          chroma.add(frame.v.get(r * frame.strideV + c).toInt() and 0xff)
        }
      }
      frames.add(Frame(frame.width, frame.height, maxY, minY, chroma))
      frame.release()
    }

    override fun onAudio(pcm16: ByteArray, frames: Int, channels: Int, sampleRate: Int, arrivalNs: Long) {
      var peak = 0
      for (i in 0 until frames * channels) {
        val s = (pcm16[2 * i].toInt() and 0xff) or (pcm16[2 * i + 1].toInt() shl 8)
        peak = maxOf(peak, kotlin.math.abs(s.toShort().toInt()))
      }
      peaks.add(peak)
    }
  }

  @Test
  fun theRecordingFollowsMuteAndCameraOffAndStopsWhenUntapped() {
    PeerConnectionFactory.initialize(
      PeerConnectionFactory.InitializationOptions.builder(app).createInitializationOptions(),
    )
    val adm = JavaAudioDeviceModule.builder(app).createAudioDeviceModule()
    closers.add { adm.release() }
    val factory = PeerConnectionFactory.builder().setAudioDeviceModule(adm).createPeerConnectionFactory()
    closers.add { factory.dispose() }

    val source = factory.createVideoSource(false)
    val track = factory.createVideoTrack("camera", source)
    val camera = LocalVideoTrack(track)
    source.setVideoProcessor(camera)
    // A source hands frames on only while something wants them (a call's encoder does): a sink stands in for it
    track.addSink {}
    closers.add {
      camera.dispose()
      source.dispose()
    }
    val microphone =
      LocalAudioTrack(factory.createAudioTrack("microphone", factory.createAudioSource(MediaConstraints())))
    val adapter = RecordSamplesReadyCallbackAdapter()
    source.capturerObserver.onCapturerStarted(true)
    closers.add { source.capturerObserver.onCapturerStopped() }

    var n = 0
    var sample = 0L
    /** One camera frame (a bright bar moving over black) and 10 ms of a 440 Hz tone, handed in as a call's would. */
    fun step() {
      val buffer = JavaI420Buffer.allocate(640, 480)
      val y = buffer.dataY
      for (i in 0 until 640 * 480) y.put(i, (if ((i % 640 + n * 8) % 640 < 64) 235 else 16).toByte())
      for (i in 0 until buffer.dataU.capacity()) buffer.dataU.put(i, 90.toByte())
      for (i in 0 until buffer.dataV.capacity()) buffer.dataV.put(i, 170.toByte())
      val frame = VideoFrame(buffer, 90, System.nanoTime())
      source.capturerObserver.onFrameCaptured(frame)
      frame.release()
      val pcm = ByteArray(480 * 2)
      for (i in 0 until 480) {
        val s = (sin(2 * PI * 440 * (sample + i) / 48_000) * 0.5 * 32767).toInt()
        pcm[2 * i] = s.toByte()
        pcm[2 * i + 1] = (s shr 8).toByte()
      }
      sample += 480
      adapter.onWebRtcAudioRecordSamplesReady(
        JavaAudioDeviceModule.AudioSamples(AudioFormat.ENCODING_PCM_16BIT, 1, 48_000, pcm),
      )
      n++
      // At the camera's pace: the source's adapter may drop frames that come faster
      Thread.sleep(33)
    }

    val got = Got()
    val taps = CallCaptureWebRtc.tap(got, adapter, listOf(microphone), camera)

    fun phase(name: String): Pair<List<Got.Frame>, List<Int>> {
      val f0 = got.frames.size
      val a0 = got.peaks.size
      repeat(10) { step() }
      val frames = got.frames.subList(f0, got.frames.size).toList()
      val peaks = got.peaks.subList(a0, got.peaks.size).toList()
      assertEquals("$name: every frame reached the recording", 10, frames.size)
      assertEquals("$name: every microphone buffer reached the recording", 10, peaks.size)
      for (f in frames) assertEquals("$name: the camera's size", "640x480", "${f.width}x${f.height}")
      return frames to peaks
    }

    fun assertPicture(name: String, frames: List<Got.Frame>) {
      for (f in frames) {
        assertTrue("$name: the camera's picture (luma ${f.minY}..${f.maxY})", f.maxY >= 230 && f.minY <= 20)
        assertEquals("$name: the camera's colors", setOf(90, 170), f.chroma)
      }
    }

    fun assertSound(name: String, peaks: List<Int>) = assertTrue("$name: the tone $peaks", peaks.all { it > 10_000 })

    val (onFrames, onPeaks) = phase("on")
    assertPicture("on", onFrames)
    assertSound("on", onPeaks)

    // Camera off and muted: the camera and the microphone still deliver, the recording gets black and silence
    camera.setEnabled(false)
    microphone.setEnabled(false)
    val (offFrames, offPeaks) = phase("off")
    for (f in offFrames) {
      assertEquals("camera off: black (luma ${f.minY}..${f.maxY})", 16 to 16, f.minY to f.maxY)
      assertEquals("camera off: no color", setOf(128), f.chroma)
    }
    assertTrue("muted: silence $offPeaks", offPeaks.all { it == 0 })

    camera.setEnabled(true)
    microphone.setEnabled(true)
    val (backFrames, backPeaks) = phase("back on")
    assertPicture("back on", backFrames)
    assertSound("back on", backPeaks)

    // Only the camera off, then only the microphone: each follows its own switch
    camera.setEnabled(false)
    val (camOff, camOffPeaks) = phase("camera off, microphone on")
    assertTrue(camOff.all { it.maxY == 16 })
    assertSound("camera off, microphone on", camOffPeaks)
    camera.setEnabled(true)
    microphone.setEnabled(false)
    val (micOff, micOffPeaks) = phase("microphone off, camera on")
    assertPicture("microphone off, camera on", micOff)
    assertTrue(micOffPeaks.all { it == 0 })
    microphone.setEnabled(true)

    // A microphone track that is gone (the call disposed it) cannot say it is on: silence, and no crash
    microphone.dispose()
    val (_, gonePeaks) = phase("microphone gone")
    assertTrue("a gone microphone: silence $gonePeaks", gonePeaks.all { it == 0 })

    // Untapped: nothing more arrives
    CallCaptureWebRtc.untap(taps)
    val f = got.frames.size
    val a = got.peaks.size
    repeat(5) { step() }
    assertEquals("no frame after the tap is removed", f, got.frames.size)
    assertEquals("no sound after the tap is removed", a, got.peaks.size)
  }

  /** What the recording got of the picture: each frame's size, orientation and its luma, row after row. */
  private class Pictures : CallCaptureSink {
    class Frame(val width: Int, val height: Int, val rotation: Int, val y: ByteArray)

    val frames: MutableList<Frame> = Collections.synchronizedList(ArrayList())

    override fun onVideoFrame(frame: RecordFrame) {
      val y = ByteArray(frame.width * frame.height)
      for (r in 0 until frame.height) {
        for (c in 0 until frame.width) y[r * frame.width + c] = frame.y.get(r * frame.strideY + c)
      }
      frames.add(Frame(frame.width, frame.height, frame.rotation, y))
      frame.release()
    }

    override fun onAudio(pcm16: ByteArray, frames: Int, channels: Int, sampleRate: Int, arrivalNs: Long) {}
  }

  /** The luma at ([x], [y]) of the picture as it stands upright: [f] turned clockwise by its rotation. */
  private fun upright(f: Pictures.Frame, x: Int, y: Int): Int {
    val w = f.width
    val h = f.height
    val i = when (f.rotation) {
      90 -> (h - 1 - x) * w + y
      180 -> (h - 1 - y) * w + (w - 1 - x)
      270 -> x * w + (w - 1 - y)
      else -> y * w + x
    }
    return f.y[i].toInt() and 0xff
  }

  @Test
  fun aFlipOrATurnOfThePhoneKeepsTheRecordingUprightAtOneSize() {
    PeerConnectionFactory.initialize(
      PeerConnectionFactory.InitializationOptions.builder(app).createInitializationOptions(),
    )
    val factory = PeerConnectionFactory.builder().createPeerConnectionFactory()
    closers.add { factory.dispose() }
    val source = factory.createVideoSource(false)
    val track = factory.createVideoTrack("camera", source)
    val camera = LocalVideoTrack(track)
    source.setVideoProcessor(camera)
    track.addSink {}
    closers.add {
      camera.dispose()
      source.dispose()
    }
    source.capturerObserver.onCapturerStarted(true)
    closers.add { source.capturerObserver.onCapturerStopped() }
    val got = Pictures()
    val taps = CallCaptureWebRtc.tap(got, RecordSamplesReadyCallbackAdapter(), emptyList(), camera)
    closers.add { CallCaptureWebRtc.untap(taps) }

    /**
     * Five frames a camera of [w]×[h] delivers turned by [rotation]: upright, the top-left quarter is bright (235) and
     * the rest gray (60). Then the recording's frames, which must all be 640×480 at 270° (the first frame's), are
     * checked upright: the picture fills [content] (left, top, width, height of the upright 480×640), the rest black.
     */
    fun phase(name: String, w: Int, h: Int, rotation: Int, content: IntArray) {
      val side = rotation == 90 || rotation == 270
      val uw = if (side) h else w
      val uh = if (side) w else h
      val luma = ByteArray(w * h)
      for (by in 0 until h) {
        for (bx in 0 until w) {
          val (ux, uy) = when (rotation) {
            90 -> (h - 1 - by) to bx
            180 -> (w - 1 - bx) to (h - 1 - by)
            270 -> by to (w - 1 - bx)
            else -> bx to by
          }
          luma[by * w + bx] = (if (ux < uw / 2 && uy < uh / 2) 235 else 60).toByte()
        }
      }
      val f0 = got.frames.size
      repeat(5) {
        val buffer = JavaI420Buffer.allocate(w, h)
        // One view of each plane (every call of dataY gives a new one, at its start)
        val dy = buffer.dataY
        for (r in 0 until h) {
          dy.position(r * buffer.strideY)
          dy.put(luma, r * w, w)
        }
        val du = buffer.dataU
        val dv = buffer.dataV
        for (i in 0 until du.capacity()) du.put(i, (-128).toByte())
        for (i in 0 until dv.capacity()) dv.put(i, (-128).toByte())
        val frame = VideoFrame(buffer, rotation, System.nanoTime())
        source.capturerObserver.onFrameCaptured(frame)
        frame.release()
        Thread.sleep(33)
      }
      val frames = got.frames.subList(f0, got.frames.size).toList()
      assertEquals("$name: every frame reached the recording", 5, frames.size)
      val (cx, cy, cw, ch) = content.toList()
      for (f in frames) {
        assertEquals("$name: the recording's one size and orientation", "640x480 at 270",
          "${f.width}x${f.height} at ${f.rotation}")
        val tl = upright(f, cx + cw / 4, cy + ch / 4)
        val tr = upright(f, cx + 3 * cw / 4, cy + ch / 4)
        val bl = upright(f, cx + cw / 4, cy + 3 * ch / 4)
        val br = upright(f, cx + 3 * cw / 4, cy + 3 * ch / 4)
        assertTrue("$name: upright, the bright quarter top left ($tl $tr / $bl $br)",
          tl > 200 && listOf(tr, bl, br).all { it in 40..90 })
        if (cx > 0) assertEquals("$name: black beside the picture", 16, upright(f, cx / 2, 320))
        if (cy > 0) assertEquals("$name: black above the picture", 16, upright(f, 240, cy / 2))
      }
    }

    // The front camera in portrait: the recording's way
    phase("front camera", 640, 480, 270, intArrayOf(0, 0, 480, 640))
    // A flip to the back camera: the same size, turned the other way
    phase("back camera", 640, 480, 90, intArrayOf(0, 0, 480, 640))
    // A camera of another size and shape: 720×1280 upright, fitted inside 480×640 (360×640, black at the sides)
    phase("another size", 1280, 720, 90, intArrayOf(60, 0, 360, 640))
    // The phone turned to landscape: 640×480 upright, fitted inside 480×640 (480×360, black above and below)
    phase("phone turned", 640, 480, 0, intArrayOf(0, 140, 480, 360))
  }
}
