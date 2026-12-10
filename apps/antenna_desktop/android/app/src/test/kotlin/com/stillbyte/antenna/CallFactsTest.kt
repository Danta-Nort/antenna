// SPDX-License-Identifier: AGPL-3.0-only
// The phone's facts for a failed call's report (CallFacts.kt): the network named as the iPhone names it, and the make
// and model as one line.
package com.stillbyte.antenna

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class CallFactsTest {
  @Test
  fun theNetworkIsNamedAsOnTheIphone() {
    assertEquals("none", CallFacts.kind(false, wifi = false, cellular = false, wired = false, dataSaver = true))
    assertEquals("wifi", CallFacts.kind(true, wifi = true, cellular = false, wired = false, dataSaver = false))
    // A VPN over Wi-Fi carries both: the network under it
    assertEquals("wifi", CallFacts.kind(true, wifi = true, cellular = true, wired = false, dataSaver = false))
    assertEquals("cellular", CallFacts.kind(true, wifi = false, cellular = true, wired = false, dataSaver = false))
    assertEquals(
      "cellular low-data",
      CallFacts.kind(true, wifi = false, cellular = true, wired = false, dataSaver = true),
    )
    assertEquals("wired", CallFacts.kind(true, wifi = false, cellular = false, wired = true, dataSaver = false))
    assertEquals("other", CallFacts.kind(true, wifi = false, cellular = false, wired = false, dataSaver = false))
  }

  @Test
  fun theMakeAndModelAreOneLineWithTheMakeOnce() {
    assertEquals("Google Pixel 8 Pro", CallFacts.device("Google", "Pixel 8 Pro"))
    assertEquals("samsung SM-S918B", CallFacts.device("samsung", "SM-S918B"))
    assertEquals("HMD Global Nokia 7.2", CallFacts.device("HMD Global", "Nokia 7.2"))
    assertEquals("motorola moto g(30)", CallFacts.device("motorola", "motorola  moto g(30)"))
    assertNull(CallFacts.device("", "Pixel 8"))
    assertNull(CallFacts.device("Google", " "))
    assertNull(CallFacts.device("Google", "x".repeat(40)))
  }
}
