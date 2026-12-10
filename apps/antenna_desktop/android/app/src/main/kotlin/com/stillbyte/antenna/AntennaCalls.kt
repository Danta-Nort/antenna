// SPDX-License-Identifier: AGPL-3.0-only
// A call's part outside the app on Android (calls on Android, D-157 amended 2026-12-06), the `antenna/calls` channel
// of lib/phone/android_calls.dart. Android has no CallKit: the app's own ring and call screens are the call's screens,
// and this adds what keeps a call reachable and alive outside them, as Android's own dialer and Signal do:
// - an incoming call rings with the phone's ringtone, or vibrates, as the ringer is set (silent: nothing); while the
//   app's screen is not in front, a call notification (Android's call style, over the lock screen through its
//   full-screen intent) leads to it, with Accept and Decline;
// - from a call's start to its end CallService holds the microphone, and the camera for video, so the call goes on with
//   the screen off or the app in the background, with an ongoing call notification and End;
// - an outgoing call's ringback in the earpiece; the proximity sensor turning the screen off at the ear.
// - the phone's facts for a failed call's report (CallFacts.kt).
// The texts come from the Dart side in the person's language. Nothing here logs a name or a call's id.
package com.stillbyte.antenna

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.Ringtone
import android.media.RingtoneManager
import android.media.ToneGenerator
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.view.WindowManager
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.Person
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class AntennaCalls(private val app: Context, messenger: BinaryMessenger) {
  private val channel = MethodChannel(messenger, "antenna/calls")
  private val main = Handler(Looper.getMainLooper())

  /** The call that rings here now, with its texts; null when none does. */
  private var ringing: Incoming? = null
  private var ringtone: Ringtone? = null
  private var vibrating = false
  private var ringback: ToneGenerator? = null
  private var proximity: PowerManager.WakeLock? = null

  data class Incoming(
    val id: String,
    val name: String,
    val video: Boolean,
    val title: String,
    val accept: String,
    val decline: String,
    val channelName: String,
  )

  init {
    instance = this
    channel.setMethodCallHandler { call, result -> handle(call, result) }
  }

  private fun handle(call: MethodCall, result: MethodChannel.Result) {
    val id = call.argument<String>("id") ?: ""
    when (call.method) {
      "incoming" -> {
        incoming(
          Incoming(
            id,
            call.argument<String>("name") ?: "",
            call.argument<Boolean>("video") == true,
            call.argument<String>("title") ?: "",
            call.argument<String>("accept") ?: "",
            call.argument<String>("decline") ?: "",
            call.argument<String>("channel") ?: "",
          ),
        )
        // A ring found by a background read stops by itself: a locked node hears no end of the call
        call.argument<Number>("timeoutMs")?.toLong()?.let { ms -> main.postDelayed({ stopRinging(id) }, ms) }
        result.success(null)
      }
      "stopRinging" -> {
        stopRinging(id)
        result.success(null)
      }
      "ongoing" -> {
        ongoing(
          id,
          call.argument<String>("name") ?: "",
          call.argument<Boolean>("video") == true,
          call.argument<String>("title") ?: "",
          call.argument<String>("end") ?: "",
          call.argument<String>("channel") ?: "",
        )
        result.success(null)
      }
      "end" -> {
        end(id)
        result.success(null)
      }
      "ringback" -> {
        ringback(call.argument<Boolean>("on") == true)
        result.success(null)
      }
      "screen" -> {
        screen(call.argument<Boolean>("keepOn") == true, call.argument<Boolean>("proximity") == true)
        result.success(null)
      }
      "facts" -> result.success(CallFacts.of(app))
      else -> result.notImplemented()
    }
  }

  // Ringing

  /** A call rings here: the ringtone (or vibration), and the notification while the app's screen is not in front. */
  fun incoming(c: Incoming) {
    stopRinging(ringing?.id ?: "")
    ringing = c
    startSound()
    callWindowChanged()
    if (!MainActivity.inFront) postIncoming(c)
  }

  /** The call stopped ringing here (answered, declined, taken elsewhere, ended): sound and notification go. */
  fun stopRinging(id: String) {
    val c = ringing ?: return
    if (id.isNotEmpty() && id != c.id) return
    ringing = null
    stopSound()
    NotificationManagerCompat.from(app).cancel(INCOMING_TAG, CALL_ID)
    callWindowChanged()
  }

  /** The app's screen came to the front: it rings there itself, the notification is not needed. */
  fun screenShown() {
    if (ringing != null) NotificationManagerCompat.from(app).cancel(INCOMING_TAG, CALL_ID)
  }

  /** The app's screen went away while a call rings: the notification leads back to it. */
  fun screenHidden() {
    ringing?.let { postIncoming(it) }
  }

  /** A call rings here or runs (CallService holds it). */
  val inCall: Boolean get() = ringing != null || CallService.current != null

  /** The app's screen follows: over the lock screen while a call rings or runs, not otherwise. */
  private fun callWindowChanged() {
    main.post { MainActivity.current.get()?.callWindow() }
  }

  private fun startSound() {
    if (AntennaApp.testsMuted) return
    val audio = app.getSystemService(AudioManager::class.java)
    when (audio?.ringerMode) {
      AudioManager.RINGER_MODE_NORMAL -> {
        val uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
        ringtone = RingtoneManager.getRingtone(app, uri)?.apply {
          audioAttributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
          isLooping = true
          play()
        }
        vibrate()
      }
      AudioManager.RINGER_MODE_VIBRATE -> vibrate()
      else -> {}
    }
  }

  private fun vibrator(): Vibrator? =
    if (Build.VERSION.SDK_INT >= 31) {
      app.getSystemService(VibratorManager::class.java)?.defaultVibrator
    } else {
      @Suppress("DEPRECATION")
      app.getSystemService(Vibrator::class.java)
    }

  private fun vibrate() {
    val v = vibrator() ?: return
    if (!v.hasVibrator()) return
    v.vibrate(VibrationEffect.createWaveform(longArrayOf(0, 800, 1200), 0))
    vibrating = true
  }

  private fun stopSound() {
    ringtone?.stop()
    ringtone = null
    if (vibrating) vibrator()?.cancel()
    vibrating = false
  }

  private fun postIncoming(c: Incoming) {
    if (!canNotify()) return
    ensureChannel(c.channelName)
    val open = Intent(app, MainActivity::class.java)
      .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
      .setAction(ACTION_SHOW_CALL)
    val answer = Intent(app, MainActivity::class.java)
      .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
      .setAction(ACTION_ANSWER)
      .putExtra(EXTRA_ID, c.id)
    val decline = Intent(app, CallActionReceiver::class.java).setAction(ACTION_DECLINE).putExtra(EXTRA_ID, c.id)
    val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
    val caller = Person.Builder().setName(c.name).setImportant(true).build()
    val style = NotificationCompat.CallStyle.forIncomingCall(
      caller,
      PendingIntent.getBroadcast(app, 1, decline, flags),
      PendingIntent.getActivity(app, 2, answer, flags),
    )
    val n = NotificationCompat.Builder(app, CALLS_CHANNEL)
      .setSmallIcon(R.drawable.ic_notification)
      .setContentTitle(c.name)
      .setContentText(c.title)
      .setStyle(style)
      .setCategory(NotificationCompat.CATEGORY_CALL)
      .setPriority(NotificationCompat.PRIORITY_MAX)
      // The caller's name on the lock screen is what any phone call shows there
      .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
      .setOngoing(true)
      .setAutoCancel(false)
      .setContentIntent(PendingIntent.getActivity(app, 3, open, flags))
      .setFullScreenIntent(PendingIntent.getActivity(app, 4, open, flags), true)
      .build()
    try {
      NotificationManagerCompat.from(app).notify(INCOMING_TAG, CALL_ID, n)
    } catch (e: SecurityException) {
      // The permission was taken away meanwhile: the call rings only in the app
    }
  }

  // The call itself

  /** A call is under way here (placed, or answered): CallService keeps it alive with its notification. */
  fun ongoing(id: String, name: String, video: Boolean, title: String, endText: String, channelName: String) {
    stopRinging(id)
    ensureChannel(channelName)
    CallService.start(app, id, name, video, title, endText)
    callWindowChanged()
  }

  /** The call ended here, or was declined: nothing of it stays. */
  fun end(id: String) {
    stopRinging(id)
    CallService.stop(app, id)
    ringback(false)
    screen(keepOn = false, proximity = false)
    callWindowChanged()
  }

  private fun ringback(on: Boolean) {
    if (!on || AntennaApp.testsMuted) {
      ringback?.stopTone()
      ringback?.release()
      ringback = null
      return
    }
    if (ringback != null) return
    ringback = runCatching { ToneGenerator(AudioManager.STREAM_VOICE_CALL, 80) }.getOrNull()?.apply {
      startTone(ToneGenerator.TONE_SUP_RINGTONE)
    }
  }

  private fun screen(keepOn: Boolean, proximity: Boolean) {
    main.post {
      MainActivity.current.get()?.window?.let {
        if (keepOn) it.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        else it.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
      }
    }
    val pm = app.getSystemService(PowerManager::class.java) ?: return
    if (proximity) {
      if (this.proximity == null && pm.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK)) {
        this.proximity = pm.newWakeLock(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK, "antenna:call").apply {
          setReferenceCounted(false)
          acquire(4 * 60 * 60 * 1000L)
        }
      }
    } else {
      this.proximity?.release()
      this.proximity = null
    }
  }

  // From the notifications

  /** Accept on the incoming call notification: the app's screen is in front now and answers. */
  fun answeredFromNotification(id: String) {
    stopRinging(id)
    main.post { channel.invokeMethod("answer", mapOf("id" to id)) }
  }

  /** Decline on the incoming call notification, or End on the ongoing one. */
  fun endedFromNotification(id: String) {
    end(id)
    main.post { channel.invokeMethod("end", mapOf("id" to id)) }
  }

  private fun canNotify() = Build.VERSION.SDK_INT < 33 ||
    ContextCompat.checkSelfPermission(app, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

  private fun ensureChannel(name: String) {
    val nm = app.getSystemService(NotificationManager::class.java) ?: return
    if (name.isEmpty() && nm.getNotificationChannel(CALLS_CHANNEL) != null) return
    // High importance for the heads-up and the full-screen intent; no sound of its own (the ringtone plays here, once)
    nm.createNotificationChannel(
      NotificationChannel(CALLS_CHANNEL, name.ifEmpty { "Antenna" }, NotificationManager.IMPORTANCE_HIGH).apply {
        setSound(null, null)
        enableVibration(false)
        lockscreenVisibility = android.app.Notification.VISIBILITY_PUBLIC
      },
    )
  }

  companion object {
    @Volatile var instance: AntennaCalls? = null

    const val CALLS_CHANNEL = "calls"
    const val CALL_ID = 7
    const val INCOMING_TAG = "call/incoming"
    const val ONGOING_TAG = "call/ongoing"
    const val EXTRA_ID = "call"
    const val ACTION_ANSWER = "com.stillbyte.antenna.CALL_ANSWER"
    const val ACTION_SHOW_CALL = "com.stillbyte.antenna.CALL_SHOW"
    const val ACTION_DECLINE = "com.stillbyte.antenna.CALL_DECLINE"
    const val ACTION_HANG_UP = "com.stillbyte.antenna.CALL_HANG_UP"
  }
}

/** Decline and End from the call notifications. Explicit and not exported: only our own PendingIntents reach it. */
class CallActionReceiver : BroadcastReceiver() {
  override fun onReceive(context: Context, intent: Intent) {
    val id = intent.getStringExtra(AntennaCalls.EXTRA_ID) ?: return
    when (intent.action) {
      AntennaCalls.ACTION_DECLINE, AntennaCalls.ACTION_HANG_UP -> AntennaCalls.instance?.endedFromNotification(id)
    }
  }
}
