// SPDX-License-Identifier: AGPL-3.0-only
// Picture in Picture for a video call on Android (AntennaCallPip.kt, CALLS.md §2.12): an instrumented test, run on an
// emulator or a phone, never on the build server. The app's own screen starts; while a video call has the window
// armed (what `start` on the `antenna/pip` channel does), Home puts the screen into the small window by itself
// (Android 12 and later) and the screen says so; opening the app brings it back whole; with the window disarmed (the
// call over, or a voice call), Home leaves the app as usual.
package com.stillbyte.antenna

import android.content.Intent
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.runner.lifecycle.ActivityLifecycleMonitorRegistry
import androidx.test.runner.lifecycle.Stage
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CallPipDeviceTest {
  private val instrumentation = InstrumentationRegistry.getInstrumentation()
  private val app = instrumentation.targetContext

  @After
  fun disarm() {
    instrumentation.runOnMainSync { AntennaCallPip.instance?.arm(false) }
  }

  /**
   * Opens the app's screen and waits until it is in front. Not `startActivitySync`: it waits for the main thread to go
   * idle, which a Flutter screen's first start on a cold emulator may not do within its 45 s.
   */
  private fun open(): MainActivity {
    app.startActivity(Intent(app, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    var screen: MainActivity? = null
    waitFor("the app in front", seconds = 120) {
      instrumentation.runOnMainSync {
        screen = ActivityLifecycleMonitorRegistry.getInstance().getActivitiesInStage(Stage.RESUMED)
          .filterIsInstance<MainActivity>().firstOrNull()
      }
      screen != null
    }
    return checkNotNull(screen) { "the app's screen did not come to the front" }
  }

  private fun home() {
    instrumentation.uiAutomation.executeShellCommand("input keyevent KEYCODE_HOME").close()
  }

  private fun waitFor(what: String, seconds: Int = 10, cond: () -> Boolean): Boolean {
    val until = System.nanoTime() + seconds * 1_000_000_000L
    while (System.nanoTime() < until) {
      if (cond()) return true
      Thread.sleep(200)
    }
    return cond().also { if (!it) android.util.Log.i("CallPipDeviceTest", "not seen: $what") }
  }

  @Test
  fun homeDuringAVideoCallPutsTheCallInTheSmallWindowAndOnlyThen() {
    val screen = open()
    val pip = AntennaCallPip.instance
    assertNotNull("the channel is set up with the app", pip)
    var armed = false
    instrumentation.runOnMainSync { armed = pip!!.arm(true) }
    assertTrue("the phone has the small window", armed)

    home()
    assertTrue("Home put the call in the small window", waitFor("in the window") { screen.isInPictureInPictureMode })
    assertTrue("the screen said so (the call screen shows the picture alone)", waitFor("shown") { pip!!.shown })

    open()
    assertTrue("opening the app brings the call back whole", waitFor("out") { !screen.isInPictureInPictureMode })
    assertTrue("and the screen said so", waitFor("not shown") { !pip!!.shown })

    // The call is over: Home leaves the app as usual
    instrumentation.runOnMainSync { pip!!.arm(false) }
    home()
    Thread.sleep(3000)
    assertFalse("no window without a video call", screen.isInPictureInPictureMode)
    assertFalse(pip!!.shown)
  }
}
