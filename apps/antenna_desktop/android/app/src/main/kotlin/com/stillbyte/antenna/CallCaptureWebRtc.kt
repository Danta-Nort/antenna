// SPDX-License-Identifier: AGPL-3.0-only
// The call's capture path for a consented recording on Android (D-176, CallCapture.kt): the vendored WebRTC plugin's
// local camera track and its microphone samples (third_party/flutter_webrtc, `antennaLocalTracks` and
// `antennaMicrophone`, Antenna's additions there). A frame is taken on the capture path, before WebRTC scales or drops
// it for the network, as I420; the microphone is what the call sends after the audio module's processing, as on the
// iPhone (AntennaLocalRecorder.m). Nothing is taken unless a recording attached a sink.
//
// Both taps sit before the tracks' `enabled` switch, which is all that mute and camera off turn (webrtc_call.dart):
// the audio module keeps reading the microphone and the camera keeps capturing. So the recording follows the switch
// itself: while the microphone is muted it gets silence, while the camera is off black frames of the camera's size,
// what the contact gets on the call. A track that cannot say (gone, disposed) counts as off.
package com.stillbyte.antenna

import android.media.AudioFormat
import com.cloudwebrtc.webrtc.FlutterWebRTCPlugin
import com.cloudwebrtc.webrtc.LocalTrack
import com.cloudwebrtc.webrtc.audio.LocalAudioTrack
import com.cloudwebrtc.webrtc.audio.RecordSamplesReadyCallbackAdapter
import com.cloudwebrtc.webrtc.video.LocalVideoTrack
import java.nio.ByteBuffer
import org.webrtc.MediaStreamTrack
import org.webrtc.VideoTrack
import org.webrtc.audio.JavaAudioDeviceModule

object CallCaptureWebRtc : CallCaptureSource {
  internal class Taps(
    val microphone: RecordSamplesReadyCallbackAdapter,
    val onMicrophone: JavaAudioDeviceModule.SamplesReadyCallback,
    val camera: LocalVideoTrack?,
    val frames: LocalVideoTrack.ExternalVideoFrameProcessing?,
  )

  private val taps = HashMap<CallCaptureSink, Taps>()

  @Synchronized
  override fun attach(sink: CallCaptureSink, video: Boolean): Boolean {
    if (taps.containsKey(sink)) return true
    val plugin = FlutterWebRTCPlugin.sharedSingleton ?: return false
    val adapter = plugin.antennaMicrophone() ?: return false
    val tracks = plugin.antennaLocalTracks()
    val camera = if (video) liveCamera(tracks) ?: return false else null
    taps[sink] = tap(sink, adapter, tracks.filterIsInstance<LocalAudioTrack>(), camera)
    return true
  }

  @Synchronized
  override fun detach(sink: CallCaptureSink) {
    taps.remove(sink)?.let(::untap)
  }

  /**
   * Hands [sink] the samples [adapter] reports, silenced while none of [microphones] is on, and with a [camera] its
   * captured frames, black while the camera is off.
   */
  internal fun tap(
    sink: CallCaptureSink,
    adapter: RecordSamplesReadyCallbackAdapter,
    microphones: List<LocalAudioTrack>,
    camera: LocalVideoTrack?,
  ): Taps {
    val onMicrophone = JavaAudioDeviceModule.SamplesReadyCallback { s ->
      val channels = s.channelCount
      if (s.audioFormat != AudioFormat.ENCODING_PCM_16BIT || channels <= 0) return@SamplesReadyCallback
      // A fresh array per buffer (WebRtcAudioRecord copies it out of its own buffer), so the sink may keep it; zeros
      // of the same length while muted keep the recording's timeline
      val pcm = if (microphones.any(::isOn)) s.data else ByteArray(s.data.size)
      sink.onAudio(pcm, s.data.size / (2 * channels), channels, s.sampleRate, System.nanoTime())
    }
    val frames = camera?.let { track ->
      val black = BlackFrames()
      // Every frame at the recording's one size and orientation, after a flip or a turn too (RecordFrameFit.kt)
      val fit = RecordFrameFit()
      LocalVideoTrack.ExternalVideoFrameProcessing { frame ->
        if (isOn(track)) {
          val i420 = frame.buffer.toI420()
          if (i420 != null) sink.onVideoFrame(fit.fit(i420, frame.rotation, frame.timestampNs))
        } else {
          fit.start(frame.buffer.width, frame.buffer.height, frame.rotation)
          sink.onVideoFrame(black.frame(fit.width, fit.height, fit.rotation, frame.timestampNs))
        }
        frame
      }
    }
    adapter.addCallback(onMicrophone)
    if (camera != null && frames != null) camera.addProcessor(frames)
    return Taps(adapter, onMicrophone, camera, frames)
  }

  /** Undoes [tap]; nothing reaches the sink after it returns (the plugin calls both under the lists' locks). */
  internal fun untap(t: Taps) {
    t.microphone.removeCallback(t.onMicrophone)
    if (t.camera != null && t.frames != null) t.camera.removeProcessor(t.frames)
  }

  /** The track is live and switched on; a disposed track throws, and says no. */
  private fun isOn(t: LocalTrack): Boolean =
    runCatching { t.enabled() && t.track.state() == MediaStreamTrack.State.LIVE }.getOrDefault(false)

  /** The call's camera: a local video track that is still live (a screen share has none on the phone). */
  private fun liveCamera(tracks: List<LocalTrack>): LocalVideoTrack? =
    tracks.filterIsInstance<LocalVideoTrack>().firstOrNull {
      val t = it.track
      t is VideoTrack && runCatching { t.state() == MediaStreamTrack.State.LIVE }.getOrDefault(false)
    }

  /** Black I420 planes of the last size asked for (BT.601 limited range: Y 16, U and V 128), shared read-only. */
  private class BlackFrames {
    private var width = -1
    private var height = -1
    private var y = ByteBuffer.allocateDirect(0)
    private var uv = ByteBuffer.allocateDirect(0)

    fun frame(w: Int, h: Int, rotation: Int, timestampNs: Long): RecordFrame {
      if (w != width || h != height) {
        width = w
        height = h
        y = ByteBuffer.allocateDirect(w * h).apply { repeat(capacity()) { put(16) } }
        uv = ByteBuffer.allocateDirect(((w + 1) / 2) * ((h + 1) / 2)).apply { repeat(capacity()) { put(-128) } }
      }
      // A view of its own per plane: the writer moves a buffer's position as it copies
      return RecordFrame(w, h, rotation, timestampNs, y.duplicate(), w, uv.duplicate(), (w + 1) / 2, uv.duplicate(),
        (w + 1) / 2) {}
    }
  }
}
