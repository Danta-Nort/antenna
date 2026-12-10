// SPDX-License-Identifier: AGPL-3.0-only
// The phone app's process on Android (D-152, D-142). The core (libantenna_mobile.so) lives in this process for as long
// as the process lives, so the Dart side that talks to it must too: one Flutter engine per process, made here and
// kept in FlutterEngineCache, which the activity attaches to and never destroys. Closing the screen (Back, swiping it
// away) then leaves the core, the model and the notifications running while the background service keeps the process,
// and opening the app again finds the same chats, drafts and session instead of starting a second core.
package com.stillbyte.antenna

import android.app.Application
import android.system.Os
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor

class AntennaApp : Application() {
  lateinit var platform: AntennaPlatform
    private set

  override fun onCreate() {
    super.onCreate()
    // The core's temporary files (SQLCipher's temp store among them) go to the app's cache: Android leaves TMPDIR
    // unset, and the fallbacks (/data/local/tmp, /tmp) are not the app's to write. Set before the core's threads start.
    Os.setenv("TMPDIR", cacheDir.path, true)
    val engine = FlutterEngine(this)
    val messenger = engine.dartExecutor.binaryMessenger
    // The channels answer before the Dart side runs: the first thing it asks for is the folders.
    platform = AntennaPlatform(this, messenger)
    TouchId(this, messenger)
    // Video messages (D-213): the camera's live picture goes to a texture of this engine
    AntennaVideoNote(this, messenger, engine.renderer)
    AntennaMedia(this, messenger)
    AntennaPush(this, messenger)
    AntennaRecorder(this, messenger)
    AntennaCalls(this, messenger)
    // A video call in a small window when the app is left (CALLS.md §2.12)
    AntennaCallPip(this, messenger)
    // A consented call recording takes this phone's camera and microphone from the call's own capture path
    CallCapture.source = CallCaptureWebRtc
    engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
    FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
  }

  companion object {
    const val ENGINE_ID = "antenna"

    /** Started by a UI test (`UITestsMuted`): players stay silent. */
    @Volatile var testsMuted = false
  }
}
