// SPDX-License-Identifier: AGPL-3.0-only
// The encodings of the fingerprint proof (TouchId.kt) on the JVM: the Keystore's DER signature as the core's 64-byte
// r ‖ s, the public key as X9.63, and refusals of anything that is not P-256's DER. The signing itself needs a phone.
package com.stillbyte.antenna

import java.security.KeyPairGenerator
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class TouchIdTest {
  private fun der(r: ByteArray, s: ByteArray): ByteArray {
    fun int(v: ByteArray) = byteArrayOf(2, v.size.toByte()) + v
    val body = int(r) + int(s)
    return byteArrayOf(0x30, body.size.toByte()) + body
  }

  @Test
  fun derBecomesRawAndVerifies() {
    val g = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }
    val kp = g.generateKeyPair()
    val msg = "antenna/owner-proof/v1".toByteArray()
    repeat(50) {
      val sig = Signature.getInstance("SHA256withECDSA").apply { initSign(kp.private); update(msg) }.sign()
      val raw = TouchId.raw(sig)
      assertEquals(64, raw.size)
      // Java verifies r ‖ s directly (the P1363 form): the converted signature still verifies.
      val p1363 = Signature.getInstance("SHA256withECDSAinP1363Format").apply { initVerify(kp.public); update(msg) }
      assertTrue(p1363.verify(raw))
    }
    val point = TouchId.x963(kp.public as ECPublicKey)
    assertEquals(65, point.size)
    assertEquals(4.toByte(), point[0])
  }

  @Test
  fun shortIntegersArePaddedAndLeadingZerosDropped() {
    val r = ByteArray(31) { 1 }
    val s = byteArrayOf(0) + ByteArray(32) { 0x80.toByte() }
    val raw = TouchId.raw(der(r, s))
    assertArrayEquals(byteArrayOf(0) + r, raw.copyOfRange(0, 32))
    assertArrayEquals(ByteArray(32) { 0x80.toByte() }, raw.copyOfRange(32, 64))
  }

  @Test
  fun anythingElseIsRefused() {
    val ok = der(ByteArray(32) { 1 }, ByteArray(32) { 2 })
    for (bad in listOf(
      ok.copyOf(ok.size - 1),                                   // truncated
      ok + byteArrayOf(0),                                      // trailing byte
      byteArrayOf(0x31) + ok.copyOfRange(1, ok.size),           // not a SEQUENCE
      der(ByteArray(34) { 1 }, ByteArray(32) { 2 }),            // an integer too long for P-256
      der(ByteArray(0), ByteArray(32) { 2 }),                   // an empty integer
      byteArrayOf(),
    )) {
      assertThrows(Exception::class.java) { TouchId.raw(bad) }
    }
  }
}
