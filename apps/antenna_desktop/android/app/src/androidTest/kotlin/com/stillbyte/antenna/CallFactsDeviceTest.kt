// SPDX-License-Identifier: AGPL-3.0-only
// The phone's facts for a failed call's report (CallFacts.kt, CALLS.md §2.9): an instrumented test, run on an emulator
// or a phone, never on the build server. The facts are the phone's own (the app's build, Android's version, the make
// and model), and the network kind follows the network the phone uses: cellular once Wi-Fi is off, ` low-data` while
// Data Saver is on, `none` with no network. The phone's Wi-Fi, mobile data and Data Saver are set back afterwards.
package com.stillbyte.antenna

import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.util.Log
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class CallFactsDeviceTest {
  private val instrumentation = InstrumentationRegistry.getInstrumentation()
  private val app = instrumentation.targetContext
  private val cm = app.getSystemService(ConnectivityManager::class.java)

  private fun shell(command: String) {
    instrumentation.uiAutomation.executeShellCommand(command).use { fd ->
      android.os.ParcelFileDescriptor.AutoCloseInputStream(fd).readBytes()
    }
  }

  private fun waitFor(what: String, seconds: Int = 30, cond: () -> Boolean): Boolean {
    val until = System.nanoTime() + seconds * 1_000_000_000L
    while (System.nanoTime() < until) {
      if (cond()) return true
      Thread.sleep(250)
    }
    return cond().also { if (!it) Log.i("CallFactsDeviceTest", "not seen: $what") }
  }

  private fun transport(t: Int) = cm.activeNetwork?.let { cm.getNetworkCapabilities(it) }?.hasTransport(t) == true

  @After
  fun restore() {
    shell("cmd netpolicy set restrict-background false")
    shell("svc data enable")
    shell("svc wifi enable")
  }

  @Test
  fun theFactsAreThePhonesOwnAndTheNetworkFollowsThePhone() {
    val f = CallFacts.of(app)
    Log.i("CallFactsDeviceTest", "facts: $f")
    @Suppress("DEPRECATION")
    val code = app.packageManager.getPackageInfo(app.packageName, 0).longVersionCode
    assertEquals("the app's build", code.toString(), f["build"])
    assertEquals("Android's version, not the kernel's", "Android ${Build.VERSION.RELEASE}", f["os"])
    assertTrue("make and model: ${f["device"]}", f["device"]!!.startsWith("${Build.MANUFACTURER} "))
    assertTrue("a network kind: ${f["network"]}", f["network"] in setOf("wifi", "cellular", "wired", "other"))

    shell("svc wifi disable")
    assertTrue("the phone went over to mobile data", waitFor("cellular") {
      transport(NetworkCapabilities.TRANSPORT_CELLULAR) && !transport(NetworkCapabilities.TRANSPORT_WIFI)
    })
    assertEquals("cellular", CallFacts.network(app))

    shell("cmd netpolicy set restrict-background true")
    assertTrue("Data Saver on", waitFor("data saver") {
      cm.restrictBackgroundStatus != ConnectivityManager.RESTRICT_BACKGROUND_STATUS_DISABLED
    })
    assertEquals("cellular low-data", CallFacts.network(app))
    shell("cmd netpolicy set restrict-background false")

    shell("svc data disable")
    assertTrue("no network", waitFor("none") { cm.activeNetwork == null })
    assertEquals("none", CallFacts.network(app))
  }
}
