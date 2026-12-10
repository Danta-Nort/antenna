// SPDX-License-Identifier: AGPL-3.0-only
// The Reply action of a message notification (AntennaPlatform): the typed text goes to the Dart side, which sends it
// through the core as from the chat's composer, with the same policy and secret scanner (a reply the scanner holds is
// not sent; the notification says so and the chat shows why). Explicit and not exported: only our own notification's
// PendingIntent reaches it.
package com.stillbyte.antenna

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import androidx.core.app.RemoteInput

class ReplyReceiver : BroadcastReceiver() {
  override fun onReceive(context: Context, intent: Intent) {
    val text = RemoteInput.getResultsFromIntent(intent)?.getCharSequence(AntennaPlatform.REPLY_KEY)?.toString()?.trim()
    val link = intent.getStringExtra(AntennaPlatform.EXTRA_LINK)
    if (text.isNullOrEmpty() || link == null) return
    val app = context.applicationContext as AntennaApp
    // The send takes a moment (the core answers over the control protocol): keep the broadcast open until it has.
    val pending = goAsync()
    app.platform.reply(link, intent.getStringExtra(AntennaPlatform.EXTRA_AGENT), text) { pending.finish() }
  }
}
