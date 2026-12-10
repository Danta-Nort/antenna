// SPDX-License-Identifier: AGPL-3.0-only
// The fingerprint for owner commands on Android (D-102, D-142, CONTROL §22, experimental): the `antenna/touchid`
// channel of the Mac's and the iPhone's Runner (macos/Runner/TouchID.swift, ios/Runner/TouchID.swift; the Dart side
// is lib/host/touch_id.dart), with Android's own pieces. Keep the three in step.
//
// - One P-256 signing key per core folder in the Android Keystore (StrongBox when the phone has one, otherwise the
//   TEE): the owner key the core enrolls. Made with user authentication required for every use, by a Class 3
//   (strong) biometric only, and invalidated when a new fingerprint or face is enrolled (the iPhone's
//   `.biometryCurrentSet`). Never the device credential: the phone's PIN must not approve. The private key never
//   leaves the Keystore; its alias is kept in the folder the app passes (inside the app's no-backup folder).
// - The unlock slot (D-168): the Mac and the iPhone seal the slot key to a Secure Enclave key-agreement key with HPKE;
//   the Keystore has no HPKE (building one from its ECDH would be our own cryptography, AGENTS.md principle 2), so
//   here the slot key is encrypted with an AES-256-GCM Keystore key instead, Android's own pattern for biometric
//   unlock: usable for 30 s after a Class 3 biometric authentication only, invalidated by a new enrollment, never by
//   the PIN. Unlocking is one touch, as on the iPhone: the prompt's CryptoObject is the signing key's Signature for
//   the sign-in that follows (kept for exactly one signature within 30 s, the iPhone's `reuse`), and the same touch
//   lets the slot key be decrypted. `status` says `hpke: true` from Android 11 (on Android 10 a time-bound key would
//   also open with the PIN, so there unlocking stays with the password). The core only ever sees the slot key.
// - Every prompt starts from a tap in the app: BiometricPrompt with the request's own words, a CryptoObject that
//   binds the touch to this one signature, and Cancel instead of a PIN button.
// - The proof's message is built here, so the app needs no cryptography of its own:
//   "antenna/owner-proof/v1" ‖ 0x00 ‖ nonce (32 bytes) ‖ SHA-256(request's UTF-8 bytes), signed with ECDSA P-256 /
//   SHA-256 (the Keystore hashes the message), returned as base64 of the 64-byte r ‖ s (the Keystore gives DER).
// Errors are the channel's codes: cancelled, unavailable, lockout, key_invalidated, not_enrolled, failed. Nothing here
// logs a key, a request or a signature.
package com.stillbyte.antenna

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.security.keystore.UserNotAuthenticatedException
import android.util.Base64
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_STRONG
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class TouchId(private val app: Context, messenger: BinaryMessenger) {
  private class Failure(val code: String, message: String) : Exception(message)

  private val main = Handler(Looper.getMainLooper())

  init {
    MethodChannel(messenger, "antenna/touchid").setMethodCallHandler { call, result ->
      try {
        handle(call, result)
      } catch (e: Failure) {
        result.error(e.code, e.message, null)
      } catch (e: Exception) {
        result.error("failed", e.javaClass.simpleName, null)
      }
    }
  }

  private fun handle(call: MethodCall, result: MethodChannel.Result) {
    val dir = folder(call)
    when (call.method) {
      "status" -> result.success(status(dir))
      "create" -> result.success(create(dir))
      "sign" -> sign(dir, call, result)
      "seal" -> {
        seal(dir, call)
        result.success(null)
      }
      "openSlot" -> openSlot(dir, call, result)
      "delete" -> {
        delete(dir)
        result.success(null)
      }
      else -> result.notImplemented()
    }
  }

  // Methods.

  private fun status(dir: File): Map<String, Any> {
    // `hpke`: the unlock slot can be sealed here (the name is the Mac's; Android seals with a Keystore key).
    val out = mutableMapOf<String, Any>(
      "available" to false, "hpke" to (Build.VERSION.SDK_INT >= 30), "enrolled" to false, "domainChanged" to false,
    )
    val alias = alias(dir)
    val key = alias?.let { key(it) }
    out["enrolled"] = key != null
    if (key != null) {
      // A key whose biometrics changed fails to initialise for signing before any prompt.
      try {
        Signature.getInstance(ALGORITHM).initSign(key)
      } catch (e: KeyPermanentlyInvalidatedException) {
        out["domainChanged"] = true
      } catch (e: Exception) {
        // Anything else shows up when it is used.
      }
    }
    when (BiometricManager.from(app).canAuthenticate(BIOMETRIC_STRONG)) {
      BiometricManager.BIOMETRIC_SUCCESS -> out["available"] = true
      BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED -> out["reason"] = "not_enrolled"
      else -> out["reason"] = "unavailable"
    }
    return out
  }

  private fun create(dir: File): Map<String, String> {
    if (BiometricManager.from(app).canAuthenticate(BIOMETRIC_STRONG) != BiometricManager.BIOMETRIC_SUCCESS) {
      throw Failure("unavailable", "no strong biometric")
    }
    makeFolder(dir)
    alias(dir)?.let { keystore().deleteEntry(it) }
    val bytes = ByteArray(8).also { SecureRandom().nextBytes(it) }
    val alias = "antenna-owner-" + hex(bytes)
    val pub = try {
      generate(alias, strongBox = Build.VERSION.SDK_INT >= 28 &&
        app.packageManager.hasSystemFeature("android.hardware.strongbox_keystore"))
    } catch (e: StrongBoxUnavailableException) {
      generate(alias, strongBox = false)
    }
    write(dir, ALIAS_FILE, alias.toByteArray())
    val point = x963(pub)
    val keyId = hex(MessageDigest.getInstance("SHA-256").digest(point).copyOf(8))
    return mapOf(
      "keyId" to keyId,
      "signingPublic" to Base64.encodeToString(point, Base64.NO_WRAP),
      // No key-agreement key: the unlock slot is sealed with a Keystore AES key (see above).
      "agreementPublic" to "",
    )
  }

  private fun generate(alias: String, strongBox: Boolean): ECPublicKey {
    val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
      .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
      .setDigests(KeyProperties.DIGEST_SHA256)
      .setUserAuthenticationRequired(true)
      .setInvalidatedByBiometricEnrollment(true)
    if (Build.VERSION.SDK_INT >= 30) {
      // 0: every use needs its own authentication; strong biometrics only, never the PIN.
      spec.setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
    } else {
      @Suppress("DEPRECATION")
      spec.setUserAuthenticationValidityDurationSeconds(-1)
    }
    if (strongBox) spec.setIsStrongBoxBacked(true)
    val g = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, KEYSTORE)
    g.initialize(spec.build())
    return g.generateKeyPair().public as ECPublicKey
  }

  private fun sign(dir: File, call: MethodCall, result: MethodChannel.Result) {
    val nonce = call.argument<String>("nonce")?.let { unhex(it) }
    val request = call.argument<String>("request")
    val reason = call.argument<String>("reason")
    if (nonce == null || nonce.size != 32 || request == null || reason.isNullOrEmpty()) throw Failure("failed", "bad arguments")
    val message = PROOF_LABEL + byteArrayOf(0) + nonce +
      MessageDigest.getInstance("SHA-256").digest(request.toByteArray(Charsets.UTF_8))
    // The sign-in right after an unlock by the slot: the touch of that unlock, once, within 30 s.
    val kept = takeKept()
    if (call.argument<Boolean>("reuse") == true && kept != null) {
      try {
        kept.update(message)
        result.success(mapOf("sig" to Base64.encodeToString(raw(kept.sign()), Base64.NO_WRAP)))
      } catch (e: Exception) {
        result.error("failed", e.javaClass.simpleName, null)
      }
      return
    }
    val signature = initSigning(dir)
    prompt(reason, signature) { s -> s.update(message); mapOf("sig" to Base64.encodeToString(raw(s.sign()), Base64.NO_WRAP)) }
      .let { it(result) }
  }

  private fun initSigning(dir: File): Signature {
    val key = alias(dir)?.let { key(it) } ?: throw Failure("key_invalidated", "no key")
    val signature = Signature.getInstance(ALGORITHM)
    try {
      signature.initSign(key)
    } catch (e: KeyPermanentlyInvalidatedException) {
      throw Failure("key_invalidated", "the enrolled biometrics changed since this was turned on")
    }
    return signature
  }

  /**
   * One BiometricPrompt over [signature] with [reason] as its subtitle; on success [then] runs with the authorised
   * Signature and its map is the answer. Returns the function that shows it for a channel result.
   */
  private fun prompt(
    reason: String,
    signature: Signature,
    then: (Signature) -> Map<String, String>,
  ): (MethodChannel.Result) -> Unit = { result ->
    val screen = MainActivity.current.get() ?: throw Failure("unavailable", "no screen")
    var answered = false
    fun answer(block: () -> Unit) {
      if (answered) return
      answered = true
      block()
    }
    val callback = object : BiometricPrompt.AuthenticationCallback() {
      override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) {
        val s = r.cryptoObject?.signature
        answer {
          try {
            if (s == null) throw Failure("failed", "no signature")
            result.success(then(s))
          } catch (e: Failure) {
            result.error(e.code, e.message, null)
          } catch (e: KeyPermanentlyInvalidatedException) {
            result.error("key_invalidated", "the key can no longer be used", null)
          } catch (e: Exception) {
            result.error("failed", e.javaClass.simpleName, null)
          }
        }
      }

      override fun onAuthenticationError(code: Int, text: CharSequence) {
        answer { result.error(errorCode(code), text.toString(), null) }
      }

      // A finger the sensor did not recognise: the prompt stays and says so itself.
      override fun onAuthenticationFailed() {}
    }
    val info = BiometricPrompt.PromptInfo.Builder()
      .setTitle(app.applicationInfo.loadLabel(app.packageManager))
      .setSubtitle(reason)
      .setNegativeButtonText(app.getString(android.R.string.cancel))
      .setAllowedAuthenticators(BIOMETRIC_STRONG)
      .build()
    main.post {
      BiometricPrompt(screen, ContextCompat.getMainExecutor(app), callback)
        .authenticate(info, BiometricPrompt.CryptoObject(signature))
    }
  }

  // The unlock slot.

  /** Encrypts the slot key the core made at enrollment; right after the enrollment's touch, so no prompt is shown. */
  private fun seal(dir: File, call: MethodCall) {
    if (Build.VERSION.SDK_INT < 30) throw Failure("unavailable", "no unlock slot before Android 11")
    val slot = call.argument<String>("slotKey")?.let { Base64.decode(it, Base64.DEFAULT) }
    if (slot == null || slot.size != 32) throw Failure("failed", "bad slot key")
    makeFolder(dir)
    slotAlias(dir)?.let { keystore().deleteEntry(it) }
    val alias = "antenna-slot-" + hex(ByteArray(8).also { SecureRandom().nextBytes(it) })
    val g = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE)
    g.init(
      KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
        .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
        .setKeySize(256)
        .setUserAuthenticationRequired(true)
        .setUserAuthenticationParameters(SLOT_WINDOW_S, KeyProperties.AUTH_BIOMETRIC_STRONG)
        .setInvalidatedByBiometricEnrollment(true)
        .build(),
    )
    val key = g.generateKey()
    write(dir, SLOT_ALIAS_FILE, alias.toByteArray())
    val cipher = Cipher.getInstance(AES_GCM)
    try {
      cipher.init(Cipher.ENCRYPT_MODE, key)
      write(dir, SLOT_FILE, cipher.iv + cipher.doFinal(slot))
    } catch (e: UserNotAuthenticatedException) {
      deleteSlot(dir)
      throw Failure("unavailable", "the enrollment's touch is too long ago")
    }
  }

  /** One touch: decrypts the slot key and keeps the authorised Signature for the sign-in that follows. */
  private fun openSlot(dir: File, call: MethodCall, result: MethodChannel.Result) {
    val reason = call.argument<String>("reason")
    if (reason.isNullOrEmpty()) throw Failure("failed", "bad arguments")
    val sealed = File(dir, SLOT_FILE).takeIf { it.isFile }?.readBytes()
    val slotKey = slotAlias(dir)?.let { keystore().getKey(it, null) as? SecretKey }
    if (sealed == null || sealed.size != IV + 32 + 16 || slotKey == null) throw Failure("key_invalidated", "no unlock slot")
    val signature = initSigning(dir)
    prompt(reason, signature) { s ->
      val cipher = Cipher.getInstance(AES_GCM)
      val opened = try {
        cipher.init(Cipher.DECRYPT_MODE, slotKey, GCMParameterSpec(128, sealed, 0, IV))
        cipher.doFinal(sealed, IV, sealed.size - IV)
      } catch (e: KeyPermanentlyInvalidatedException) {
        throw Failure("key_invalidated", "the enrolled biometrics changed since this was turned on")
      } catch (e: UserNotAuthenticatedException) {
        throw Failure("failed", "the touch did not open the slot")
      }
      kept = s to System.currentTimeMillis()
      mapOf("slotKey" to Base64.encodeToString(opened, Base64.NO_WRAP))
    }(result)
  }

  /** The Signature an unlock's touch authorised, for one sign-in within [SLOT_WINDOW_S] seconds. */
  private var kept: Pair<Signature, Long>? = null

  private fun takeKept(): Signature? {
    val k = kept ?: return null
    kept = null
    return if (System.currentTimeMillis() - k.second <= SLOT_WINDOW_S * 1000L) k.first else null
  }

  private fun slotAlias(dir: File): String? {
    val f = File(dir, SLOT_ALIAS_FILE)
    if (!f.isFile) return null
    val a = f.readText().trim()
    return if (Regex("^antenna-slot-[0-9a-f]{16}$").matches(a)) a else null
  }

  private fun deleteSlot(dir: File) {
    slotAlias(dir)?.let {
      try {
        keystore().deleteEntry(it)
      } catch (e: Exception) {
        // Already gone.
      }
    }
    for (name in listOf(SLOT_ALIAS_FILE, SLOT_FILE)) File(dir, name).delete()
  }

  private fun delete(dir: File) {
    alias(dir)?.let {
      try {
        keystore().deleteEntry(it)
      } catch (e: Exception) {
        // Already gone.
      }
    }
    deleteSlot(dir)
    kept = null
    for (name in listOf(ALIAS_FILE, "owner_key.json")) File(dir, name).delete()
    // Only an empty folder goes, never anything else that may be in it.
    dir.delete()
  }

  // Keys and files.

  private fun keystore(): KeyStore = KeyStore.getInstance(KEYSTORE).apply { load(null) }

  private fun key(alias: String): PrivateKey? = try {
    keystore().getKey(alias, null) as? PrivateKey
  } catch (e: Exception) {
    null
  }

  private fun alias(dir: File): String? {
    val f = File(dir, ALIAS_FILE)
    if (!f.isFile) return null
    val a = f.readText().trim()
    return if (Regex("^antenna-owner-[0-9a-f]{16}$").matches(a)) a else null
  }

  private fun folder(call: MethodCall): File {
    val d = call.argument<String>("dir")
    if (d == null || !d.startsWith("/")) throw Failure("failed", "no folder")
    return File(d)
  }

  private fun makeFolder(dir: File) {
    dir.mkdirs()
    android.system.Os.chmod(dir.path, 448) // 0700
  }

  private fun write(dir: File, name: String, data: ByteArray) {
    val tmp = File(dir, "$name.tmp")
    tmp.writeBytes(data)
    android.system.Os.chmod(tmp.path, 384) // 0600
    if (!tmp.renameTo(File(dir, name))) throw Failure("failed", "cannot write")
  }

  companion object {
    private const val KEYSTORE = "AndroidKeyStore"
    private const val ALGORITHM = "SHA256withECDSA"
    private const val ALIAS_FILE = "signing.alias"
    private const val SLOT_ALIAS_FILE = "slot.alias"
    private const val SLOT_FILE = "slot.sealed"
    private const val AES_GCM = "AES/GCM/NoPadding"
    private const val IV = 12

    /** How long after a touch the slot key opens and the kept signature may be used: the iPhone's 30 s. */
    const val SLOT_WINDOW_S = 30
    private val PROOF_LABEL = "antenna/owner-proof/v1".toByteArray(Charsets.UTF_8)

    fun errorCode(code: Int): String = when (code) {
      BiometricPrompt.ERROR_USER_CANCELED, BiometricPrompt.ERROR_NEGATIVE_BUTTON, BiometricPrompt.ERROR_CANCELED -> "cancelled"
      BiometricPrompt.ERROR_LOCKOUT, BiometricPrompt.ERROR_LOCKOUT_PERMANENT -> "lockout"
      BiometricPrompt.ERROR_NO_BIOMETRICS -> "not_enrolled"
      BiometricPrompt.ERROR_HW_UNAVAILABLE, BiometricPrompt.ERROR_HW_NOT_PRESENT, BiometricPrompt.ERROR_NO_DEVICE_CREDENTIAL -> "unavailable"
      else -> "failed"
    }

    /** The public key as X9.63: 0x04 ‖ X ‖ Y, 32 bytes each (what the core and CryptoKit use). */
    fun x963(pub: ECPublicKey): ByteArray = byteArrayOf(4) + fixed(pub.w.affineX) + fixed(pub.w.affineY)

    private fun fixed(v: BigInteger): ByteArray {
      val b = v.toByteArray()
      return when {
        b.size == 32 -> b
        b.size == 33 && b[0] == 0.toByte() -> b.copyOfRange(1, 33)
        b.size < 32 -> ByteArray(32 - b.size) + b
        else -> throw Failure("failed", "bad point")
      }
    }

    /**
     * A DER ECDSA signature (SEQUENCE of two INTEGERs, what the Keystore returns) as the 64-byte r ‖ s the core
     * verifies. Only P-256's short forms are accepted; anything else is refused, not guessed.
     */
    fun raw(der: ByteArray): ByteArray {
      fun bad(): Nothing = throw Failure("failed", "bad signature encoding")
      if (der.size < 8 || der[0] != 0x30.toByte()) bad()
      val total = der[1].toInt() and 0xff
      if (total != der.size - 2 || total > 0x7f) bad()
      var i = 2
      fun integer(): ByteArray {
        if (i + 2 > der.size || der[i] != 0x02.toByte()) bad()
        val len = der[i + 1].toInt() and 0xff
        if (len == 0 || len > 33 || i + 2 + len > der.size) bad()
        val v = der.copyOfRange(i + 2, i + 2 + len)
        i += 2 + len
        return fixed(BigInteger(1, v))
      }
      val r = integer()
      val s = integer()
      if (i != der.size) bad()
      return r + s
    }

    fun hex(b: ByteArray): String = b.joinToString("") { "%02x".format(it.toInt() and 0xff) }

    fun unhex(s: String): ByteArray? {
      if (s.length % 2 != 0 || !Regex("^[0-9a-fA-F]*$").matches(s)) return null
      return ByteArray(s.length / 2) { s.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
    }
  }
}
