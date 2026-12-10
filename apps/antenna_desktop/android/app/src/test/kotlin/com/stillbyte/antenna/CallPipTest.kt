// SPDX-License-Identifier: AGPL-3.0-only
// The small window's shape for a video call (AntennaCallPip.kt): the contact's picture as it stands, within the shapes
// Android takes (1:2.39 to 2.39:1; outside them setAspectRatio throws and the call would have no window).
package com.stillbyte.antenna

import org.junit.Assert.assertEquals
import org.junit.Test

class CallPipTest {
  @Test
  fun theWindowTakesThePicturesShapeWithinWhatAndroidTakes() {
    assertEquals(720 to 1280, AntennaCallPip.fit(720, 1280))
    assertEquals(1280 to 720, AntennaCallPip.fit(1280, 720))
    assertEquals(640 to 640, AntennaCallPip.fit(640, 640))
    assertEquals(239 to 100, AntennaCallPip.fit(2390, 100))
    assertEquals(239 to 100, AntennaCallPip.fit(4000, 1000))
    assertEquals(100 to 239, AntennaCallPip.fit(100, 1000))
    // Just inside stays as it is
    assertEquals(239 to 101, AntennaCallPip.fit(239, 101))
  }
}
