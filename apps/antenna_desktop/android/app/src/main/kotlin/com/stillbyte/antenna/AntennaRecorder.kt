// SPDX-License-Identifier: AGPL-3.0-only
// The `antenna/recorder` channel on Android (lib/host/call_recorder.dart), method for method what the iPhone's
// AntennaLocalRecorder.m answers: this phone records only itself, during a call, while Antenna's daemon says everyone
// agreed (PROTOCOL §26.8, D-176, RECORDING R-3).
// - `freeBytes`: what the app may still write where recordings are kept (StorageManager, counting what Android can
//   free from caches, like iOS's "important usage" capacity);
// - `start` / `stop`: a CallRecordingWriter on the call engine's capture path (CallCapture.kt); `failed` goes back to
//   the app when the writer gives up in the middle;
// - `screenCaptured` and the `screen` event: whether the screen is being recorded (Android 15 and later, the system's
//   screen-recording callback while the app is in front; earlier Android cannot tell, so false);
// - `pcm` and `compose`: RecordComposer; `share`: the system's share sheet through the app's FileProvider.
// Nothing here logs a path or a name.
package com.stillbyte.antenna

import android.app.Activity
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.storage.StorageManager
import android.view.WindowManager
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors
import java.util.function.Consumer

class AntennaRecorder(private val app: Context, messenger: BinaryMessenger) {
  private val channel = MethodChannel(messenger, "antenna/recorder")
  private val main = Handler(Looper.getMainLooper())
  private val work = Executors.newSingleThreadExecutor()
  private val composer = RecordComposer(app)
  private var writer: CallRecordingWriter? = null
  private var source: CallCaptureSource? = null
  @Volatile private var screenRecorded = false

  init {
    instance = this
    channel.setMethodCallHandler { call, result -> handle(call, result) }
  }

  private fun handle(call: MethodCall, result: MethodChannel.Result) {
    when (call.method) {
      "freeBytes" -> result.success(freeBytes())
      "start" -> {
        val error = start(call.argument<String>("dir"), call.argument<Boolean>("video") == true)
        if (error == null) result.success(null) else result.error("start", error, null)
      }
      "stop" -> stop(call.argument<Number>("clockInMs")?.toLong()) { result.success(null) }
      "screenCaptured" -> result.success(screenRecorded)
      "pcm" -> {
        val path = call.argument<String>("path")
        val rate = call.argument<Number>("rate")?.toInt() ?: 0
        val seconds = call.argument<Number>("seconds")?.toInt() ?: 0
        work.execute {
          val pcm = path?.let { RecordComposer.pcm(it, rate, seconds) }
          main.post { result.success(pcm) }
        }
      }
      "compose" -> {
        val dir = call.argument<String>("dir")
        val left = call.argument<String>("left")
        val right = call.argument<String>("right")
        val delta = call.argument<Number>("deltaMs")?.toDouble() ?: Double.NaN
        if (dir == null || left == null || right == null) {
          result.error("compose", "no files", null)
          return
        }
        composer.compose(File(dir), File(left), File(right), delta) { r ->
          r.fold({ result.success(it) }, { result.error("compose", it.javaClass.simpleName, null) })
        }
      }
      "share" -> {
        share(call.argument<List<String>>("paths") ?: emptyList())
        result.success(null)
      }
      else -> result.notImplemented()
    }
  }

  private fun freeBytes(): Long? = runCatching {
    val sm = app.getSystemService(StorageManager::class.java)
    sm.getAllocatableBytes(sm.getUuidForPath(app.noBackupFilesDir))
  }.getOrNull()

  // Recording

  private fun start(dir: String?, video: Boolean): String? {
    if (writer != null) return "already recording"
    if (dir == null || !dir.startsWith("/")) return "no folder"
    val src = CallCapture.source ?: return "no call capture"
    val w = CallRecordingWriter(File(dir), video, RecordCodecs::onDevice) {
      main.post { channel.invokeMethod("failed", null) }
    }
    if (!src.attach(w, video)) {
      w.stop(null) {}
      return if (video) "no camera track" else "no microphone"
    }
    writer = w
    source = src
    return null
  }

  private fun stop(clockInMs: Long?, done: () -> Unit) {
    val w = writer
    if (w == null) {
      done()
      return
    }
    source?.detach(w)
    writer = null
    source = null
    w.stop(clockInMs) { main.post(done) }
  }

  // The screen being recorded (Android 15 and later)

  private val screenCallback = Consumer<Int> { state ->
    val recorded = state == WindowManager.SCREEN_RECORDING_STATE_VISIBLE
    main.post { report(recorded) }
  }

  /** The screen came to the front: from now on the system says when it is being recorded. */
  fun screenShown(activity: Activity) {
    if (Build.VERSION.SDK_INT < 35) return
    val state = runCatching {
      activity.windowManager.addScreenRecordingCallback(app.mainExecutor, screenCallback)
    }.getOrNull() ?: return
    report(state == WindowManager.SCREEN_RECORDING_STATE_VISIBLE)
  }

  /** The screen went to the background: nothing of the app is visible to a screen recording any more. */
  fun screenHidden(activity: Activity) {
    if (Build.VERSION.SDK_INT < 35) return
    runCatching { activity.windowManager.removeScreenRecordingCallback(screenCallback) }
    report(false)
  }

  private fun report(recorded: Boolean) {
    if (recorded == screenRecorded) return
    screenRecorded = recorded
    channel.invokeMethod("screen", mapOf("captured" to recorded))
  }

  // Share

  private fun share(paths: List<String>) {
    val screen = MainActivity.current.get() ?: return
    val uris = ArrayList<Uri>()
    for (p in paths) {
      val f = File(p)
      if (!f.isFile) continue
      runCatching { uris.add(FileProvider.getUriForFile(app, "${app.packageName}.files", f)) }
    }
    if (uris.isEmpty()) return
    val send = if (uris.size == 1) {
      Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, uris[0])
    } else {
      Intent(Intent.ACTION_SEND_MULTIPLE).putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
    }
    send.setType(mimeOf(paths)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    send.clipData = ClipData.newRawUri(null, uris[0]).apply { for (u in uris.drop(1)) addItem(ClipData.Item(u)) }
    main.post { screen.startActivity(Intent.createChooser(send, null).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)) }
  }

  companion object {
    @Volatile var instance: AntennaRecorder? = null

    /** One type for the share sheet: a video when every file is one, a sound when every file is one, else any. */
    fun mimeOf(paths: List<String>): String {
      val kinds = paths.map {
        when (it.substringAfterLast('.', "").lowercase()) {
          "mov", "mp4" -> "video/*"
          "m4a" -> "audio/*"
          else -> "*/*"
        }
      }.toSet()
      return kinds.singleOrNull() ?: "*/*"
    }
  }
}
