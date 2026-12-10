// SPDX-License-Identifier: AGPL-3.0-only
// Calls on Android with the vendored plugin's libwebrtc (third_party/flutter_webrtc, pinned in
// android/gradle/verification-metadata.xml): an instrumented test, run on an emulator or a phone, never on the build
// server. Two peer connections in this process call each other over the device's own addresses, as two phones would
// over the internet without the relay: they connect, the transport is DTLS-SRTP (the stats say so, as for every call),
// the picture one side's camera captures reaches the other side, and the same frames pass through the plugin's
// LocalVideoTrack processor that a consented recording taps (CallCaptureWebRtc.kt). A synthetic camera stands in for
// the real one: frames of a known size, 30 a second.
package com.stillbyte.antenna

import androidx.test.platform.app.InstrumentationRegistry
import com.cloudwebrtc.webrtc.video.LocalVideoTrack
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.webrtc.DataChannel
import org.webrtc.DefaultVideoDecoderFactory
import org.webrtc.DefaultVideoEncoderFactory
import org.webrtc.EglBase
import org.webrtc.IceCandidate
import org.webrtc.JavaI420Buffer
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RTCStatsReport
import org.webrtc.RtpReceiver
import org.webrtc.RtpTransceiver
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.VideoFrame
import org.webrtc.VideoTrack
import org.webrtc.audio.JavaAudioDeviceModule

class CallLoopbackDeviceTest {
  private val app = InstrumentationRegistry.getInstrumentation().targetContext
  private val egl = EglBase.create()
  private val closers = ArrayList<() -> Unit>()

  @After
  fun close() {
    closers.asReversed().forEach { runCatching(it) }
    egl.release()
  }

  private open class Peer(val name: String) : PeerConnection.Observer {
    var other: PeerConnection? = null
    val connected = CountDownLatch(1)
    val remoteVideo = AtomicReference<VideoTrack?>()
    val gotTrack = CountDownLatch(1)

    override fun onIceCandidate(c: IceCandidate) {
      other?.addIceCandidate(c)
    }

    override fun onConnectionChange(s: PeerConnection.PeerConnectionState) {
      if (s == PeerConnection.PeerConnectionState.CONNECTED) connected.countDown()
    }

    override fun onTrack(t: RtpTransceiver) {
      (t.receiver.track() as? VideoTrack)?.let {
        remoteVideo.set(it)
        gotTrack.countDown()
      }
    }

    override fun onSignalingChange(s: PeerConnection.SignalingState) {}
    override fun onIceConnectionChange(s: PeerConnection.IceConnectionState) {}
    override fun onIceConnectionReceivingChange(b: Boolean) {}
    override fun onIceGatheringChange(s: PeerConnection.IceGatheringState) {}
    override fun onIceCandidatesRemoved(c: Array<out IceCandidate>) {}
    override fun onAddStream(s: MediaStream) {}
    override fun onRemoveStream(s: MediaStream) {}
    override fun onDataChannel(d: DataChannel) {}
    override fun onRenegotiationNeeded() {}
    override fun onAddTrack(r: RtpReceiver, s: Array<out MediaStream>) {}
  }

  /** Runs one SDP step and waits for it; fails the test with the step's error. */
  private fun <T> sdp(what: String, step: (SdpObserver) -> Unit): T? {
    val done = CountDownLatch(1)
    val result = AtomicReference<Any?>()
    val error = AtomicReference<String?>()
    step(object : SdpObserver {
      override fun onCreateSuccess(d: SessionDescription) {
        result.set(d)
        done.countDown()
      }

      override fun onSetSuccess() = done.countDown()

      override fun onCreateFailure(e: String) {
        error.set(e)
        done.countDown()
      }

      override fun onSetFailure(e: String) {
        error.set(e)
        done.countDown()
      }
    })
    assertTrue("$what in time", done.await(10, TimeUnit.SECONDS))
    assertEquals("$what failed", null, error.get())
    @Suppress("UNCHECKED_CAST")
    return result.get() as T?
  }

  private fun stats(pc: PeerConnection): RTCStatsReport {
    val got = CountDownLatch(1)
    val report = AtomicReference<RTCStatsReport>()
    pc.getStats {
      report.set(it)
      got.countDown()
    }
    assertTrue(got.await(5, TimeUnit.SECONDS))
    return report.get()
  }

  @Test
  fun twoPeersConnectOverDtlsSrtpAndThePictureArrivesThroughTheRecordingTap() {
    PeerConnectionFactory.initialize(
      PeerConnectionFactory.InitializationOptions.builder(app).createInitializationOptions(),
    )
    val adm = JavaAudioDeviceModule.builder(app).createAudioDeviceModule()
    closers.add { adm.release() }
    val factory = PeerConnectionFactory.builder()
      .setAudioDeviceModule(adm)
      .setVideoEncoderFactory(DefaultVideoEncoderFactory(egl.eglBaseContext, true, true))
      .setVideoDecoderFactory(DefaultVideoDecoderFactory(egl.eglBaseContext))
      .createPeerConnectionFactory()
    closers.add { factory.dispose() }

    val config = PeerConnection.RTCConfiguration(emptyList()).apply {
      sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
    }
    val a = Peer("caller")
    val b = Peer("callee")
    val pcA = factory.createPeerConnection(config, a)!!
    val pcB = factory.createPeerConnection(config, b)!!
    closers.add { pcA.dispose() }
    closers.add { pcB.dispose() }
    a.other = pcB
    b.other = pcA

    // The caller's camera: a video source with the plugin's LocalVideoTrack as its processor, as getUserMedia sets it
    val source = factory.createVideoSource(false)
    val track = factory.createVideoTrack("camera", source)
    val local = LocalVideoTrack(track)
    source.setVideoProcessor(local)
    val tapped = AtomicInteger()
    local.addProcessor { frame ->
      if (frame.buffer.width == 640 && frame.buffer.height == 480) tapped.incrementAndGet()
      frame
    }
    pcA.addTrack(track, listOf("call"))
    pcA.addTrack(factory.createAudioTrack("microphone", factory.createAudioSource(MediaConstraints())), listOf("call"))

    val received = AtomicInteger()
    val receivedSize = AtomicReference<String>()
    val running = java.util.concurrent.atomic.AtomicBoolean(true)
    val camera = Thread {
      source.capturerObserver.onCapturerStarted(true)
      var n = 0
      while (running.get()) {
        val buffer = JavaI420Buffer.allocate(640, 480)
        // A moving bar, so the encoder has something to send
        val y = buffer.dataY
        for (i in 0 until 640 * 480) y.put(i, (if ((i % 640 + n * 8) % 640 < 64) 235 else 16).toByte())
        val frame = VideoFrame(buffer, 0, System.nanoTime())
        source.capturerObserver.onFrameCaptured(frame)
        frame.release()
        n++
        Thread.sleep(33)
      }
      source.capturerObserver.onCapturerStopped()
    }
    camera.start()
    closers.add {
      running.set(false)
      camera.join(2000)
    }

    val offer = sdp<SessionDescription>("offer") { pcA.createOffer(it, MediaConstraints()) }!!
    sdp<Unit>("caller's offer set") { pcA.setLocalDescription(it, offer) }
    sdp<Unit>("callee takes the offer") { pcB.setRemoteDescription(it, offer) }
    val answer = sdp<SessionDescription>("answer") { pcB.createAnswer(it, MediaConstraints()) }!!
    sdp<Unit>("callee's answer set") { pcB.setLocalDescription(it, answer) }
    sdp<Unit>("caller takes the answer") { pcA.setRemoteDescription(it, answer) }

    assertTrue("the caller connected", a.connected.await(20, TimeUnit.SECONDS))
    assertTrue("the callee connected", b.connected.await(20, TimeUnit.SECONDS))
    assertTrue("the callee has the caller's picture track", b.gotTrack.await(10, TimeUnit.SECONDS))
    b.remoteVideo.get()!!.addSink { f ->
      receivedSize.set("${f.rotatedWidth}x${f.rotatedHeight}")
      received.incrementAndGet()
    }
    val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(20)
    while (received.get() < 30 && System.nanoTime() < until) Thread.sleep(100)
    assertTrue("frames arrived: ${received.get()} (${receivedSize.get()})", received.get() >= 30)
    assertTrue("the recording tap saw the camera's frames: ${tapped.get()}", tapped.get() >= 30)

    // The transport the media went over is DTLS-SRTP, on both sides
    for ((name, pc) in listOf("caller" to pcA, "callee" to pcB)) {
      val transports = stats(pc).statsMap.values.filter { it.type == "transport" }
      assertTrue("$name has a transport", transports.isNotEmpty())
      for (t in transports) {
        assertEquals("$name: DTLS", "connected", t.members["dtlsState"])
        val cipher = t.members["srtpCipher"] as? String
        assertTrue("$name: SRTP cipher $cipher", !cipher.isNullOrEmpty())
      }
    }
  }
}
