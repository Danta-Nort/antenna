// SPDX-License-Identifier: AGPL-3.0-only
// Wakes without Google (MAILBOX §6.5 "Android without Google", D-168) over the `antenna/push` channel, the same calls
// the iPhone's Runner answers (ios/Runner/AntennaPush.swift; the Dart side is lib/host/push_host.dart and
// lib/state/push.dart). No Firebase and no Google Play services.
//
// - `register`: UnifiedPush, through the distributor the person installed (ntfy and others): the one they chose
//   before, or the phone's default, or the only one there is. The distributor answers later with an endpoint URL and
//   the Web Push keys the connector made (RFC 8291: the P-256 public key and the auth secret; the private key stays in
//   the connector's store on this phone). The endpoint goes to the core like an APNs token (`platform: up`), and the
//   core gets handles for its mailboxes from the gateway. No distributor: nothing is registered and the app reads its
//   mailboxes on its own schedule (MailboxWorker, at least every 15 minutes) and whenever it comes to the front.
// - Messages: the connector decrypts them. Sixteen bytes are the gateway's verification code (base64url to the core);
//   anything else is a wake that carries nothing, and starts a background read (MailboxWorker, expedited).
// - Events wait in [pending] until the Dart side takes them (`takePending`, nudged by `pushAvailable`), so an endpoint
//   or a code that arrived while the engine started is not lost.
// - `preview` / `setPreview`: what a notification may show (0 name and message, 1 name only, 2 nothing; D-164's
//   Settings choice), kept in the app's preferences.
// Nothing here logs an endpoint, a key, a code or a message.
package com.stillbyte.antenna

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Base64
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.unifiedpush.android.connector.UnifiedPush

class AntennaPush(private val app: Context, messenger: BinaryMessenger) {
  private val channel = MethodChannel(messenger, "antenna/push")
  private val main = Handler(Looper.getMainLooper())

  init {
    instance = this
    channel.setMethodCallHandler { call, result ->
      when (call.method) {
        "register" -> {
          register()
          result.success(null)
        }
        "takePending" -> result.success(take())
        "preview" -> result.success(prefs(app).getInt(PREVIEW, 0))
        "setPreview" -> {
          val v = (call.arguments as? Int ?: 0).coerceIn(0, 2)
          prefs(app).edit().putInt(PREVIEW, v).apply()
          result.success(null)
        }
        "mode" -> result.success(mode(app))
        else -> result.notImplemented()
      }
    }
  }

  /** UnifiedPush when a distributor is installed; otherwise the periodic read only. */
  private fun register() {
    val screen = MainActivity.current.get()
    val pick: (Boolean) -> Unit = { ok ->
      if (ok) {
        UnifiedPush.register(app, INSTANCE, null, null)
      } else {
        // No distributor on this phone: reading on a schedule is the whole of it (no push at all).
        MailboxWorker.schedule(app)
      }
    }
    if (screen != null) UnifiedPush.tryUseCurrentOrDefaultDistributor(screen, pick)
    else UnifiedPush.tryUseCurrentOrDefaultDistributor(app, pick)
  }

  private fun take(): List<Map<String, String>> = synchronized(pending) {
    val out = pending.toList()
    pending.clear()
    out
  }

  private fun nudge() = main.post { channel.invokeMethod("pushAvailable", null) }

  companion object {
    const val INSTANCE = "default"
    private const val PREVIEW = "notify_preview"
    private const val ENDPOINT = "up_endpoint"
    @Volatile var instance: AntennaPush? = null
    private val pending = mutableListOf<Map<String, String>>()

    fun prefs(c: Context) = c.getSharedPreferences("antenna", Context.MODE_PRIVATE)

    /** `up` while a UnifiedPush endpoint is registered, `poll` otherwise. */
    fun mode(c: Context): String = if (prefs(c).getBoolean(ENDPOINT, false)) "up" else "poll"

    private fun queue(c: Context, event: Map<String, String>) {
      synchronized(pending) {
        if (pending.size >= 16) pending.removeAt(0)
        pending.add(event)
      }
      instance?.nudge()
    }

    /** The distributor gave an endpoint (a new one, or the same after a restart). */
    fun endpoint(c: Context, url: String, p256dh: String?, auth: String?) {
      if (p256dh == null || auth == null) return
      prefs(c).edit().putBoolean(ENDPOINT, true).apply()
      MailboxWorker.cancelPeriodic(c)
      queue(
        c,
        mapOf(
          "kind" to "token",
          "token" to url,
          "platform" to "up",
          "app" to c.packageName,
          "p256dh" to p256dh,
          "auth" to auth,
        ),
      )
    }

    /** The registration ended (the distributor was removed, or refused): back to reading on a schedule. */
    fun lost(c: Context) {
      prefs(c).edit().putBoolean(ENDPOINT, false).apply()
      MailboxWorker.schedule(c)
    }

    /** A message through the distributor, already decrypted by the connector. */
    fun message(c: Context, content: ByteArray) {
      if (content.size == CODE_BYTES) {
        val code = Base64.encodeToString(content, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
        queue(c, mapOf("kind" to "code", "code" to code))
        return
      }
      MailboxWorker.now(c)
    }

    /** The gateway's verification code (MAILBOX §6.3). */
    private const val CODE_BYTES = 16
  }
}
