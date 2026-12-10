// SPDX-License-Identifier: AGPL-3.0-only
// The phone's device key (D-164 on the iPhone, D-168 here): 32 random bytes the core's device slot is sealed under, so
// a background read can open the node's database while the person is away, and the core's extension path can say who
// wrote what. Made once on this phone and kept in the no-backup folder, encrypted with an AES-256-GCM key in the
// Android Keystore (StrongBox or TEE) that needs no user authentication: like the iPhone's keychain item "after the
// first unlock", since the folder itself is in credential-encrypted storage. Never synced, backed up or transferred;
// deleting the app deletes both. Nothing here logs the key.
package com.stillbyte.antenna

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.io.File
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

object DeviceKey {
  private const val ALIAS = "antenna-device-key"
  private const val FILE = "device.key"
  private const val IV = 12

  /** The key, made the first time; `null` when the Keystore refuses (then the app runs without a device slot). */
  @Synchronized
  fun get(c: Context, folder: File): ByteArray? = try {
    val f = File(folder, FILE)
    if (f.isFile) open(f.readBytes()) else make(f)
  } catch (e: Exception) {
    null
  }

  private fun make(f: File): ByteArray {
    val key = ByteArray(32).also { SecureRandom().nextBytes(it) }
    val cipher = Cipher.getInstance("AES/GCM/NoPadding")
    cipher.init(Cipher.ENCRYPT_MODE, wrapping(create = true))
    val sealed = cipher.iv + cipher.doFinal(key)
    val tmp = File(f.parentFile, "$FILE.tmp")
    tmp.writeBytes(sealed)
    android.system.Os.chmod(tmp.path, 384) // 0600
    if (!tmp.renameTo(f)) throw IllegalStateException("cannot write")
    return key
  }

  private fun open(sealed: ByteArray): ByteArray {
    if (sealed.size != IV + 32 + 16) throw IllegalStateException("bad length")
    val cipher = Cipher.getInstance("AES/GCM/NoPadding")
    cipher.init(Cipher.DECRYPT_MODE, wrapping(create = false), GCMParameterSpec(128, sealed, 0, IV))
    return cipher.doFinal(sealed, IV, sealed.size - IV)
  }

  private fun wrapping(create: Boolean): SecretKey {
    val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    (ks.getKey(ALIAS, null) as? SecretKey)?.let { return it }
    if (!create) throw IllegalStateException("no key")
    val g = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
    g.init(
      KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
        .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
        .setKeySize(256)
        .build(),
    )
    return g.generateKey()
  }
}
