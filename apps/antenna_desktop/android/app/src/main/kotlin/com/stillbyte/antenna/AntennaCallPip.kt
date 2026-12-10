// SPDX-License-Identifier: AGPL-3.0-only
// Picture in Picture for a video call on Android (CALLS.md §2.12), the `antenna/pip` channel of lib/host/call_pip.dart.
// Android shrinks the app's own screen into the small window, as Meet and WhatsApp do on Android: once a video call
// has the contact's picture (`start`) the screen is set to go into it when the person leaves the app (Home, another
// app, a gesture): by itself from Android 12 on (`setAutoEnterEnabled`), and from the screen's `onUserLeaveHint`
// before that. The window takes the shape of the contact's picture (`shape`, as it stands upright); the channel says
// when the app is in it (`window`), and the call screen then shows that picture alone. A tap returns to the call;
// closing the window leaves the call running with its ongoing notification (CallService), as a call does outside the
// app; a call that ends in the window closes it (`stop`). The screen stays visible in the window, so the camera and
// the microphone keep running.
package com.stillbyte.antenna

import android.app.Activity
import android.app.PictureInPictureParams
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Rational
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

class AntennaCallPip(private val app: Context, messenger: BinaryMessenger) {
  private val channel = MethodChannel(messenger, "antenna/pip")
  private val main = Handler(Looper.getMainLooper())

  /** A video call wants the window when the app is left; on the main thread only. */
  var armed = false
    private set
  private var shape = Rational(9, 16)

  init {
    instance = this
    channel.setMethodCallHandler { call, result ->
      when (call.method) {
        "start" -> {
          val can = arm(true)
          // The camera keeps running: the app stays visible in the window
          result.success(mapOf("pip" to can, "camera" to true))
        }
        "shape" -> {
          val w = call.argument<Int>("width") ?: 0
          val h = call.argument<Int>("height") ?: 0
          if (w > 0 && h > 0) {
            val (sw, sh) = fit(w, h)
            shape = Rational(sw, sh)
            apply()
          }
          result.success(null)
        }
        "stop" -> {
          arm(false)
          shape = Rational(9, 16)
          apply()
          // The call ended in the window: the window goes, as Meet's does, rather than showing the chats in it
          MainActivity.current.get()?.let { if (it.isInPictureInPictureMode) it.moveTaskToBack(false) }
          result.success(null)
        }
        else -> result.notImplemented()
      }
    }
  }

  /** A video call wants the window from now on, or no longer; false where the phone has no such window. */
  fun arm(on: Boolean): Boolean {
    armed = on && supported()
    apply()
    return armed
  }

  /** The app is in the window now (the last change the screen reported). */
  @Volatile var shown = false
    private set

  private fun supported() = app.packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)

  /** What the screen's window is set to now: the call's shape, and from Android 12 on whether it goes in by itself. */
  fun params(): PictureInPictureParams = PictureInPictureParams.Builder().setAspectRatio(shape).apply {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
      setAutoEnterEnabled(armed)
      // A video's window: the system crossfades rather than resizing what it does not know is a video
      setSeamlessResizeEnabled(false)
    }
  }.build()

  /** Sets the screen's window as the call wants it (also when the screen is made again). */
  fun apply(screen: Activity? = MainActivity.current.get()) {
    if (screen == null || !supported()) return
    runCatching { screen.setPictureInPictureParams(params()) }
  }

  /** The person leaves the app (before Android 12, which goes in by itself): a video call goes into the window. */
  fun leaving(screen: Activity) {
    if (!armed || Build.VERSION.SDK_INT >= Build.VERSION_CODES.S || !supported()) return
    runCatching { screen.enterPictureInPictureMode(params()) }
  }

  /** The screen went into the window or came back: the call screen shows the picture alone, or all of itself again. */
  fun changed(inWindow: Boolean) {
    shown = inWindow
    main.post { channel.invokeMethod("window", mapOf("shown" to inWindow)) }
  }

  companion object {
    @Volatile var instance: AntennaCallPip? = null

    /**
     * The window's shape for a picture of [w]×[h]: Android takes shapes from 1:2.39 to 2.39:1
     * (`PictureInPictureParams.Builder.setAspectRatio` throws outside them), so a taller or wider picture is cut to
     * the nearest.
     */
    fun fit(w: Int, h: Int): Pair<Int, Int> {
      val r = w.toDouble() / h
      return when {
        r > MAX -> 239 to 100
        r < 1 / MAX -> 100 to 239
        else -> w to h
      }
    }

    private const val MAX = 2.39
  }
}
