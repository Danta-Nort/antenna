// SPDX-License-Identifier: AGPL-3.0-only
// Staying connected in the background (D-142). Android stops an app's process soon after its screen closes unless a
// foreground service runs; the core lives in the process, so without one the links stop and messages wait in the
// senders' outboxes until the app opens (MOBILE.md §5). This service does nothing itself: it only keeps the process,
// and with it the core's connections and the Dart side's notifications, alive while the keys are unlocked, with the
// low-priority notification Android requires. The Dart side starts it after an unlock when the setting is on and
// stops it on lock or when the setting is turned off. Not sticky: a process Android had to kill anyway comes back
// locked, and a locked core receives nothing, so there is nothing to restart for.
// No Google services: no FCM, so it works the same on phones without them (Signal, Briar and Conversations do the
// same without FCM). With the mailbox, a locked or stopped app is also reached through UnifiedPush or a periodic read
// (MailboxWorker, D-168), so this service is a choice for speed, not the only way messages arrive.
package com.stillbyte.antenna

import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

class CoreService : Service() {
  override fun onBind(intent: Intent?): IBinder? = null

  override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
    val title = intent?.getStringExtra(EXTRA_TITLE) ?: ""
    val text = intent?.getStringExtra(EXTRA_TEXT) ?: ""
    val platform = (application as AntennaApp).platform
    platform.ensureChannel(CHANNEL, intent?.getStringExtra(EXTRA_CHANNEL) ?: "", NotificationManager.IMPORTANCE_MIN)
    val open = PendingIntent.getActivity(
      this, 0, Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
      PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )
    val n = NotificationCompat.Builder(this, CHANNEL)
      .setSmallIcon(R.drawable.ic_notification)
      .setContentTitle(title)
      .setContentText(text)
      .setOngoing(true)
      .setShowWhen(false)
      .setPriority(NotificationCompat.PRIORITY_MIN)
      .setCategory(NotificationCompat.CATEGORY_SERVICE)
      .setContentIntent(open)
      .build()
    try {
      if (Build.VERSION.SDK_INT >= 34) {
        startForeground(ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
      } else {
        startForeground(ID, n)
      }
    } catch (e: Exception) {
      // Android refused a foreground start (the app was not in front): the app works while open, as on iOS.
      stopSelf()
    }
    return START_NOT_STICKY
  }

  companion object {
    private const val CHANNEL = "connection"
    private const val ID = 7
    private const val EXTRA_TITLE = "title"
    private const val EXTRA_TEXT = "text"
    private const val EXTRA_CHANNEL = "channel"

    fun start(context: Context, title: String, text: String, channelName: String) {
      val i = Intent(context, CoreService::class.java)
        .putExtra(EXTRA_TITLE, title)
        .putExtra(EXTRA_TEXT, text)
        .putExtra(EXTRA_CHANNEL, channelName)
      try {
        ContextCompat.startForegroundService(context, i)
      } catch (e: Exception) {
        // Not allowed from the background: the next unlock in front starts it.
      }
    }

    fun stop(context: Context) {
      context.stopService(Intent(context, CoreService::class.java))
    }

    /** The notification of a background read run as a foreground service (expedited work on Android 11 and older). */
    const val READ_ID = 8

    fun readingNotification(app: AntennaApp): android.app.Notification {
      val p = AntennaPush.prefs(app)
      app.platform.ensureChannel(CHANNEL, p.getString(READ_CHANNEL, "") ?: "", NotificationManager.IMPORTANCE_MIN)
      return NotificationCompat.Builder(app, CHANNEL)
        .setSmallIcon(R.drawable.ic_notification)
        .setContentTitle(app.applicationInfo.loadLabel(app.packageManager))
        .setContentText(p.getString(READ_TEXT, "") ?: "")
        .setPriority(NotificationCompat.PRIORITY_MIN)
        .setCategory(NotificationCompat.CATEGORY_SERVICE)
        .build()
    }

    /** The texts of that notification in the person's language, kept by AntennaPlatform's `strings`. */
    const val READ_TEXT = "read_text"
    const val READ_CHANNEL = "read_channel"
  }
}
