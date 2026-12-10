// SPDX-License-Identifier: AGPL-3.0-only
// A call's part outside the app on Android (AntennaCalls.kt, CallService.kt): an instrumented test on an emulator or a
// phone, with the app's own process (AntennaApp registers AntennaCalls). While the app's screen is not in front, an
// incoming call posts Android's call notification, in the call category, with the texts the app gave; it goes when the
// call stops ringing. A call under way runs CallService in the foreground with the ongoing call notification, and its
// end stops both. Silent: the app runs muted, as every UI test does.
package com.stillbyte.antenna

import android.Manifest
import android.app.Notification
import android.app.NotificationManager
import android.content.Intent
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class CallSystemDeviceTest {
  private val instrumentation = InstrumentationRegistry.getInstrumentation()
  private val app = instrumentation.targetContext
  private val calls get() = AntennaCalls.instance!!
  private val nm get() = app.getSystemService(NotificationManager::class.java)!!

  @Before
  fun setUp() {
    AntennaApp.testsMuted = true
    val pkg = app.packageName
    val wanted =
      listOf(Manifest.permission.POST_NOTIFICATIONS, Manifest.permission.RECORD_AUDIO, Manifest.permission.CAMERA)
    for (p in wanted) {
      instrumentation.uiAutomation.executeShellCommand("pm grant $pkg $p").close()
    }
    instrumentation.runOnMainSync { assertNotNull("AntennaApp registered the call channel", AntennaCalls.instance) }
  }

  @After
  fun tearDown() {
    instrumentation.runOnMainSync { calls.end("") }
  }

  private fun posted(tag: String): Notification? = nm.activeNotifications.firstOrNull { it.tag == tag }?.notification

  private fun waitFor(what: String, check: () -> Boolean) {
    val until = System.currentTimeMillis() + 5000
    while (!check() && System.currentTimeMillis() < until) Thread.sleep(50)
    assertTrue(what, check())
  }

  @Test
  fun anIncomingCallOutsideTheAppPostsTheCallNotificationUntilItStopsRinging() {
    waitFor("no screen of the app is in front in this test") { !MainActivity.inFront }
    val c = AntennaCalls.Incoming("c0ffee", "Emily", false, "Voice call", "Accept", "Decline", "Calls")
    instrumentation.runOnMainSync { calls.incoming(c) }
    waitFor("the incoming call notification") { posted(AntennaCalls.INCOMING_TAG) != null }
    val n = posted(AntennaCalls.INCOMING_TAG)!!
    assertEquals(Notification.CATEGORY_CALL, n.category)
    assertEquals(AntennaCalls.CALLS_CHANNEL, n.channelId)
    assertNotNull("it rings over the lock screen", n.fullScreenIntent)
    assertEquals("Emily", n.extras.getCharSequence(Notification.EXTRA_TITLE)?.toString())
    assertTrue("Accept and Decline", (n.actions?.size ?: 0) >= 2)
    assertTrue(calls.inCall)

    // Another call's id does not stop this one
    instrumentation.runOnMainSync { calls.stopRinging("another") }
    assertNotNull(posted(AntennaCalls.INCOMING_TAG))
    instrumentation.runOnMainSync { calls.stopRinging("c0ffee") }
    waitFor("the notification goes when the call stops ringing") { posted(AntennaCalls.INCOMING_TAG) == null }
    assertTrue(!calls.inCall)
  }

  @Test
  fun aCallUnderWayRunsTheServiceWithTheOngoingNotificationUntilItEnds() {
    // A call starts from the app's screen (the person tapped Call or Accept): Android lets the microphone's service
    // start only then
    val screen = instrumentation.startActivitySync(
      Intent(app, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK).putExtra("UITestsMuted", true),
    )
    instrumentation.waitForIdleSync()
    instrumentation.runOnMainSync { calls.ongoing("c0ffee", "Emily", true, "Video call", "End", "Calls") }
    waitFor("the ongoing call notification of the service") {
      nm.activeNotifications.any {
        it.id == AntennaCalls.CALL_ID && it.notification.category == Notification.CATEGORY_CALL
      }
    }
    assertEquals("c0ffee", CallService.current)
    assertTrue(calls.inCall)
    // An end for another call leaves this one
    instrumentation.runOnMainSync { calls.end("another") }
    assertEquals("c0ffee", CallService.current)
    instrumentation.runOnMainSync { calls.end("c0ffee") }
    waitFor("the service and its notification go") {
      CallService.current == null && nm.activeNotifications.none { it.id == AntennaCalls.CALL_ID }
    }
    assertNull(CallService.current)
    screen.finish()
  }
}
