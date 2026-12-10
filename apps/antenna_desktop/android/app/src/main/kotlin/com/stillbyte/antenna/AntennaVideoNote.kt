// SPDX-License-Identifier: AGPL-3.0-only
// Video messages (round ones, D-213) on Android: the `antenna/videonote` channel, the same contract as the iPhone's
// AntennaVideoNote.swift (the Dart side is lib/host/video_notes.dart). The window draws everything (the circle, the ring,
// the bar); a take (VideoNoteRecorder) records and draws the camera's live picture into a Flutter texture.
//
// - `permission`: the camera and the microphone together: `granted` when both are; `undetermined` while Android will
//   still ask (never asked, or refused once with "ask again" left); `denied` once Android no longer asks (the app's
//   page in Settings then). `requestPermission` → bool: the system's dialogs, through the screen's Activity Result
//   registry (no change to MainActivity). `openSettings`: the app's page in Settings.
// - `start {path, front}` → `{texture, front}`, `flip` → `{front}`, `stop` → `{durationMs}`, `cancel`, and `ended
//   {durationMs}` to Dart when the take ended by itself (60 s, or the camera was taken away: a call, another app, the
//   app sent to the background; the camera is let go and never retried, the file is whole).
// - `muted` → bool: started by a UI test (`UITestsMuted`): nothing sounds (a take plays nothing anyway).
package com.stillbyte.antenna

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.File

class AntennaVideoNote(private val app: Context, messenger: BinaryMessenger, private val textures: TextureRegistry) {
  private val channel = MethodChannel(messenger, "antenna/videonote")
  private val main = Handler(Looper.getMainLooper())
  private val prefs = app.getSharedPreferences("antenna-videonote", Context.MODE_PRIVATE)
  private var recorder: VideoNoteRecorder? = null
  private var producer: TextureRegistry.SurfaceProducer? = null
  private var asking: MethodChannel.Result? = null
  private var launcher: ActivityResultLauncher<Array<String>>? = null

  init {
    channel.setMethodCallHandler { call, result ->
      try {
        handle(call, result)
      } catch (e: Exception) {
        result.error("failed", e.javaClass.simpleName, null)
      }
    }
  }

  private fun handle(call: MethodCall, result: MethodChannel.Result) {
    when (call.method) {
      "permission" -> result.success(permission())
      "requestPermission" -> requestPermission(result)
      "openSettings" -> {
        app.startActivity(
          Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", app.packageName, null))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        )
        result.success(null)
      }
      "start" -> {
        val path = call.argument<String>("path")
        if (path.isNullOrEmpty()) return result.error("bad_args", "no path", null)
        start(File(path), call.argument<Boolean>("front") ?: true, result)
      }
      "flip" -> {
        val r = recorder ?: return result.success(mapOf("front" to true))
        r.flip { front -> main.post { result.success(mapOf("front" to front)) } }
      }
      "stop" -> {
        val r = recorder ?: return result.success(mapOf("durationMs" to 0))
        r.stop { ms ->
          main.post {
            release(r)
            result.success(mapOf("durationMs" to ms))
          }
        }
      }
      "cancel" -> {
        val r = recorder ?: return result.success(null)
        r.cancel {
          main.post {
            release(r)
            result.success(null)
          }
        }
      }
      "muted" -> result.success(AntennaApp.testsMuted)
      else -> result.notImplemented()
    }
  }

  // ---- permission

  private fun granted(p: String) = ContextCompat.checkSelfPermission(app, p) == PackageManager.PERMISSION_GRANTED

  private fun permission(): String {
    val missing = PERMISSIONS.filterNot(::granted)
    if (missing.isEmpty()) return "granted"
    if (!prefs.getBoolean(ASKED, false)) return "undetermined"
    // Refused once: Android asks again while it would show a rationale; after the second no it no longer asks
    val screen = MainActivity.current.get() ?: return "denied"
    return if (missing.all { screen.shouldShowRequestPermissionRationale(it) }) "undetermined" else "denied"
  }

  private fun requestPermission(result: MethodChannel.Result) {
    if (PERMISSIONS.all(::granted)) return result.success(true)
    val screen = MainActivity.current.get() ?: return result.success(false)
    // A question left without an answer (its screen went away) is answered no
    asking?.success(false)
    launcher?.unregister()
    asking = result
    val l = screen.activityResultRegistry.register(
      "antenna-videonote-permission", ActivityResultContracts.RequestMultiplePermissions(),
    ) { _ ->
      launcher?.unregister()
      launcher = null
      prefs.edit().putBoolean(ASKED, true).apply()
      val r = asking
      asking = null
      r?.success(PERMISSIONS.all(::granted))
    }
    launcher = l
    l.launch(PERMISSIONS)
  }

  // ---- recording

  private fun start(path: File, front: Boolean, result: MethodChannel.Result) {
    recorder?.let { old ->
      old.cancel {}
      release(old)
    }
    if (!granted(Manifest.permission.CAMERA)) return result.error("not_recording", "no camera permission", null)
    val p = textures.createSurfaceProducer()
    p.setSize(VideoNoteMath.SIDE, VideoNoteMath.SIDE)
    val r = VideoNoteRecorder(app, path, front)
    recorder = r
    producer = p
    // The window's surface can be taken back and handed anew (the app in the background, memory trimmed)
    p.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
      override fun onSurfaceAvailable() {
        if (recorder === r) r.setPreview(p.surface)
      }

      override fun onSurfaceCleanup() {
        r.setPreview(null)
      }
    })
    r.setPreview(p.surface)
    r.onEnded = { ms -> main.post { ended(r, ms) } }
    r.start { error, isFront ->
      main.post {
        if (error != null) {
          release(r)
          result.error("not_recording", error, null)
        } else {
          result.success(mapOf("texture" to p.id(), "front" to isFront))
        }
      }
    }
  }

  /** The take finished by itself: the file is whole. */
  private fun ended(r: VideoNoteRecorder, ms: Int) {
    if (recorder !== r) return
    release(r)
    channel.invokeMethod("ended", mapOf("durationMs" to ms))
  }

  /** The take's texture goes (its recorder has already let go of the surface). */
  private fun release(r: VideoNoteRecorder) {
    if (recorder !== r) return
    recorder = null
    r.onEnded = null
    r.setPreview(null)
    producer?.release()
    producer = null
  }

  companion object {
    private val PERMISSIONS = arrayOf(Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO)
    private const val ASKED = "asked"
  }
}
