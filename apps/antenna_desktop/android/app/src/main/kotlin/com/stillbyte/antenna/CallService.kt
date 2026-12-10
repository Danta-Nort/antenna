// SPDX-License-Identifier: AGPL-3.0-only
// A call under way on Android (AntennaCalls.kt): a foreground service of the microphone type (and the camera's for a
// video call) from the call's start to its end. Without it Android takes the microphone and the camera from an app
// whose screen is off or in the background (Android 11 and later), and the other side would hear and see nothing. Its
// notification is Android's ongoing call style: the contact's name, a tap back to the call, End.
package com.stillbyte.antenna

import android.Manifest
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.Person
import androidx.core.content.ContextCompat

class CallService : Service() {
  override fun onBind(intent: Intent?): IBinder? = null

  override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
    if (intent == null) {
      stopSelf()
      return START_NOT_STICKY
    }
    val id = intent.getStringExtra(AntennaCalls.EXTRA_ID) ?: ""
    current = id
    val video = intent.getBooleanExtra(EXTRA_VIDEO, false)
    val pending = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
    val open = Intent(this, MainActivity::class.java)
      .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
      .setAction(AntennaCalls.ACTION_SHOW_CALL)
    val hangUp = Intent(this, CallActionReceiver::class.java)
      .setAction(AntennaCalls.ACTION_HANG_UP)
      .putExtra(AntennaCalls.EXTRA_ID, id)
    val person = Person.Builder().setName(intent.getStringExtra(EXTRA_NAME) ?: "").setImportant(true).build()
    val end = PendingIntent.getBroadcast(this, 5, hangUp, pending)
    val style = NotificationCompat.CallStyle.forOngoingCall(person, end)
    val n = NotificationCompat.Builder(this, AntennaCalls.CALLS_CHANNEL)
      .setSmallIcon(R.drawable.ic_notification)
      .setContentTitle(intent.getStringExtra(EXTRA_NAME) ?: "")
      .setContentText(intent.getStringExtra(EXTRA_TITLE) ?: "")
      .setStyle(style)
      .setCategory(NotificationCompat.CATEGORY_CALL)
      .setOngoing(true)
      .setOnlyAlertOnce(true)
      .setUsesChronometer(true)
      .setContentIntent(PendingIntent.getActivity(this, 6, open, pending))
      .build()
    try {
      if (Build.VERSION.SDK_INT >= 30) {
        startForeground(AntennaCalls.CALL_ID, n, types(video))
      } else {
        startForeground(AntennaCalls.CALL_ID, n)
      }
    } catch (e: Exception) {
      // Android refused it (the app was not in front when the call started, or a permission is missing): the call
      // goes on while the app's screen is open, as before
      stopSelf()
    }
    return START_NOT_STICKY
  }

  /** The microphone always, the camera for a video call: only what the person allowed (a type needs its permission). */
  private fun types(video: Boolean): Int {
    var t = 0
    if (granted(Manifest.permission.RECORD_AUDIO)) t = t or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
    if (video && granted(Manifest.permission.CAMERA)) t = t or ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
    return if (t == 0) ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE else t
  }

  private fun granted(p: String) = ContextCompat.checkSelfPermission(this, p) == PackageManager.PERMISSION_GRANTED

  override fun onDestroy() {
    current = null
    super.onDestroy()
  }

  companion object {
    private const val EXTRA_NAME = "name"
    private const val EXTRA_TITLE = "title"
    private const val EXTRA_VIDEO = "video"
    private const val EXTRA_END = "end"

    /** The call the service holds now; null when it does not run. */
    @Volatile var current: String? = null

    fun start(c: Context, id: String, name: String, video: Boolean, title: String, endText: String) {
      val i = Intent(c, CallService::class.java)
        .putExtra(AntennaCalls.EXTRA_ID, id)
        .putExtra(EXTRA_NAME, name)
        .putExtra(EXTRA_VIDEO, video)
        .putExtra(EXTRA_TITLE, title)
        .putExtra(EXTRA_END, endText)
      current = id
      try {
        ContextCompat.startForegroundService(c, i)
      } catch (e: Exception) {
        // Not allowed from the background: the call goes on while the app's screen is open
        current = null
      }
    }

    /** Stops the service for [id] (or whatever call it holds when [id] is empty). */
    fun stop(c: Context, id: String) {
      val now = current ?: return
      if (id.isNotEmpty() && id != now) return
      c.stopService(Intent(c, CallService::class.java))
      current = null
    }
  }
}
