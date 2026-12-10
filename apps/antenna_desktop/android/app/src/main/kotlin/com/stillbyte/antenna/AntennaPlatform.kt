// SPDX-License-Identifier: AGPL-3.0-only
// What the phone app asks of Android (D-152, D-142), over the `antenna/android` channel; the Dart side is
// lib/host/phone_platform.dart. The iOS runner answers the same calls on `antenna/ios`.
//
// - The app's folders: under noBackupFilesDir, so neither Google's backup nor a device-to-device transfer copies the
//   keys, the database or the links' state (a restored copy would roll the ratchets back, MOBILE.md §1.3). 0700.
// - The QR scanner for invites (ZXing, offline; the camera is asked for when the scanner opens), and the share chooser
//   for an invite link (`shareText`, D-171).
// - antenna:// links on `antenna/links`, as on macOS and iOS: kept until the Dart side takes them.
// - Files shared from other apps (Send to…): copied into the app's cache, the paths handed to the Dart side, which
//   lets the person pick the chat, as Android messengers do.
// - Message notifications with a Reply action, and the tap that opens the chat; what they say is decided on the Dart
//   side (D-164: the name and the message for levels 3 and above, as far as the owner's choice allows).
// - The background service that keeps the process, and so the core's links, running (CoreService).
// - The phone's device key (DeviceKey, D-168) with the folders, for the core's device slot.
// - `pickMedia`: the system Photo Picker (MainActivity), one photo or video, its bytes copied untouched (D-159: the
//   camera's HEIC or HEVC file, bit for bit, with its metadata) into the cache's `antenna-photos`; its path, or null
//   when the person closed the picker. `smallerMedia {path}`: a smaller copy (AntennaMedia), only for a send with
//   Original off.
// - `backgroundRead` (to the Dart side): one read of the mailboxes while the app is not on screen (MailboxWorker).
// Nothing here logs a message, a link, a file name or a reply.
package com.stillbyte.antenna

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.system.Os
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.RemoteInput
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

class AntennaPlatform(private val app: Context, messenger: BinaryMessenger) {
  private val channel = MethodChannel(messenger, "antenna/android")
  private val links = MethodChannel(messenger, "antenna/links")
  private val main = Handler(Looper.getMainLooper())
  private val io = Executors.newSingleThreadExecutor()

  private val pendingLinks = mutableListOf<String>()
  private val pendingShared = mutableListOf<Map<String, String>>()
  private var pendingOpen: Map<String, String?>? = null
  private var scanResult: MethodChannel.Result? = null
  private var notifyResult: MethodChannel.Result? = null
  private var pickResult: MethodChannel.Result? = null

  /** The strings of the last message notification (the Dart side's, in the person's language). */
  private var replyTexts = ReplyTexts("", "", "", "")

  init {
    channel.setMethodCallHandler { call, result ->
      try {
        handle(call, result)
      } catch (e: Exception) {
        result.error("failed", e.javaClass.simpleName, null)
      }
    }
    links.setMethodCallHandler { call, result ->
      if (call.method == "takePending") {
        val out = pendingLinks.toList()
        pendingLinks.clear()
        result.success(out)
      } else {
        result.notImplemented()
      }
    }
  }

  private fun handle(call: MethodCall, result: MethodChannel.Result) {
    when (call.method) {
      "paths" -> result.success(paths())
      "canScanQr" -> result.success(app.packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY))
      "scanQr" -> {
        val screen = MainActivity.current.get()
        if (screen == null) {
          result.error("unavailable", "no screen", null)
          return
        }
        scanResult?.success(null)
        scanResult = result
        screen.scanQr(call.argument<String>("prompt") ?: "")
      }
      "shareText" -> {
        // The share chooser for an invite link (D-171); false when there is no screen to show it on.
        val text = call.argument<String>("text")
        val screen = MainActivity.current.get()
        if (text.isNullOrEmpty() || screen == null) {
          result.success(false)
          return
        }
        val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text)
        screen.startActivity(Intent.createChooser(send, null))
        result.success(true)
      }
      "pickMedia" -> {
        val screen = MainActivity.current.get()
        if (screen == null || pickResult != null) {
          result.error("failed", "no screen to show the photo picker on", null)
          return
        }
        pickResult = result
        AntennaMedia.sweep(File(app.cacheDir, "antenna-photos"))
        screen.pickMedia()
      }
      "pickMediaMany" -> {
        val screen = MainActivity.current.get()
        if (screen == null || pickResult != null) {
          result.error("failed", "no screen to show the photo picker on", null)
          return
        }
        pickResult = result
        AntennaMedia.sweep(File(app.cacheDir, "antenna-photos"))
        screen.pickMediaMany()
      }
      "smallerMedia" -> {
        val path = call.argument<String>("path")
        val media = AntennaMedia.instance
        if (path == null || !File(path).isFile || media == null) {
          result.error("failed", "no file", null)
          return
        }
        media.smaller(File(path)) { out, err -> if (out != null) result.success(out) else result.error("failed", err, null) }
      }
      "ready" -> {
        dartReady = true
        val waiting = waitingReads.toList()
        waitingReads.clear()
        waiting.forEach { backgroundRead(it) }
        result.success(null)
      }
      "strings" -> {
        AntennaPush.prefs(app).edit()
          .putString(CoreService.READ_TEXT, call.argument<String>("reading") ?: "")
          .putString(CoreService.READ_CHANNEL, call.argument<String>("channel") ?: "")
          .apply()
        result.success(null)
      }
      "takeShared" -> {
        val out = pendingShared.toList()
        pendingShared.clear()
        result.success(out)
      }
      "takeOpened" -> {
        val out = pendingOpen
        pendingOpen = null
        result.success(out)
      }
      "background" -> {
        val on = call.argument<Boolean>("on") ?: false
        if (on) {
          CoreService.start(
            app,
            call.argument<String>("title") ?: "",
            call.argument<String>("text") ?: "",
            call.argument<String>("channel") ?: "",
          )
        } else {
          CoreService.stop(app)
        }
        result.success(null)
      }
      "stayConnected" -> result.success(prefs().getBoolean(STAY_CONNECTED, true))
      "setStayConnected" -> {
        prefs().edit().putBoolean(STAY_CONNECTED, call.argument<Boolean>("on") ?: true).apply()
        result.success(null)
      }
      "askNotifications" -> askNotifications(result)
      "notify" -> {
        notify(call)
        result.success(null)
      }
      "clearChat" -> {
        NotificationManagerCompat.from(app).cancel(chatTag(call.argument("link"), call.argument("agent")), MESSAGE_ID)
        result.success(null)
      }
      else -> result.notImplemented()
    }
  }

  private fun prefs() = app.getSharedPreferences("antenna", Context.MODE_PRIVATE)

  private fun paths(): Map<String, String> {
    val root = File(app.noBackupFilesDir, "Antenna")
    fun dir(name: String): String {
      val d = File(root, name)
      d.mkdirs()
      Os.chmod(root.path, 448) // 0700
      Os.chmod(d.path, 448)
      return d.path
    }
    val out = mutableMapOf("core" to dir("core"), "links" to dir("links"), "touchid" to dir("touchid"))
    DeviceKey.get(app, root)?.let { out["deviceKey"] = android.util.Base64.encodeToString(it, android.util.Base64.NO_WRAP) }
    return out
  }

  // The Photo Picker answers through MainActivity.

  fun picked(uri: Uri?) {
    val result = pickResult ?: return
    pickResult = null
    if (uri == null) {
      result.success(null)
      return
    }
    io.execute {
      val path = try {
        copyOriginal(uri)
      } catch (e: Exception) {
        null
      }
      main.post { if (path != null) result.success(path) else result.error("failed", "the photo could not be read", null) }
    }
  }

  /** Several picked photos and videos, copied like [picked]'s one, in the order picked; one that cannot be read is left out. */
  fun pickedMany(uris: List<Uri>) {
    val result = pickResult ?: return
    pickResult = null
    io.execute {
      val paths = uris.mapNotNull { uri ->
        try {
          copyOriginal(uri)
        } catch (e: Exception) {
          null
        }
      }
      main.post { result.success(paths) }
    }
  }

  /** The picked file's bytes as they are, under its own name, in a folder of its own. */
  private fun copyOriginal(uri: Uri): String? {
    val name = safeName(displayName(uri) ?: "photo")
    val dir = File(File(app.cacheDir, "antenna-photos"), java.util.UUID.randomUUID().toString())
    if (!dir.mkdirs()) return null
    val dest = File(dir, name)
    val input = app.contentResolver.openInputStream(uri) ?: return null
    input.use { i -> dest.outputStream().use { i.copyTo(it) } }
    return dest.path
  }

  // Background reads (MailboxWorker): the Dart side answers when it is done.

  /** The Dart side is listening (it says so once it has attached); reads asked for before then wait for it. */
  private var dartReady = false
  private val waitingReads = mutableListOf<(Boolean) -> Unit>()

  fun backgroundRead(done: (Boolean) -> Unit) {
    if (!dartReady) {
      waitingReads.add(done)
      return
    }
    channel.invokeMethod(
      "backgroundRead",
      null,
      object : MethodChannel.Result {
        override fun success(r: Any?) = done(r == true)

        override fun error(code: String, message: String?, details: Any?) = done(false)

        override fun notImplemented() = done(false)
      },
    )
  }

  // Intents from MainActivity.

  fun handleIntent(context: Context, intent: Intent?) {
    if (intent == null) return
    when (intent.action) {
      Intent.ACTION_VIEW -> intent.dataString?.let { addLink(it) }
      Intent.ACTION_SEND, Intent.ACTION_SEND_MULTIPLE -> shared(context, intent)
      ACTION_OPEN_CHAT -> {
        pendingOpen = mapOf("link" to intent.getStringExtra(EXTRA_LINK), "agent" to intent.getStringExtra(EXTRA_AGENT))
        channel.invokeMethod("openedAvailable", null)
      }
    }
  }

  private fun addLink(link: String) {
    if (pendingLinks.size >= 8) pendingLinks.removeAt(0)
    pendingLinks.add(link)
    links.invokeMethod("linksAvailable", null)
  }

  private fun shared(context: Context, intent: Intent) {
    val uris = mutableListOf<Uri>()
    if (intent.action == Intent.ACTION_SEND_MULTIPLE) {
      @Suppress("DEPRECATION")
      intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.let { uris.addAll(it) }
    } else {
      @Suppress("DEPRECATION")
      (intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))?.let { uris.add(it) }
    }
    if (uris.isEmpty()) {
      // A shared invite link (copied from a message or a page) opens the join dialog; other text is not a file.
      val text = intent.getStringExtra(Intent.EXTRA_TEXT)?.trim() ?: return
      if (text.startsWith("antenna://") || text.startsWith("x://")) addLink(text)
      return
    }
    val resolver = context.contentResolver
    io.execute {
      // Each share in its own folder of the cache: two files of the same name never overwrite each other.
      val dir = File(File(app.cacheDir, "shared"), System.currentTimeMillis().toString())
      dir.mkdirs()
      val out = mutableListOf<Map<String, String>>()
      for ((i, uri) in uris.take(MAX_SHARED).withIndex()) {
        try {
          val name = safeName(displayName(uri) ?: "file-${i + 1}")
          val target = File(dir, name).let { if (it.exists()) File(dir, "${i + 1}-$name") else it }
          resolver.openInputStream(uri)?.use { input -> target.outputStream().use { input.copyTo(it) } } ?: continue
          out.add(mapOf("path" to target.path, "name" to name))
        } catch (e: Exception) {
          // A file the other app does not let us read is left out; the rest still go.
        }
      }
      main.post {
        pendingShared.addAll(out)
        if (out.isNotEmpty()) channel.invokeMethod("sharedAvailable", null)
      }
    }
  }

  private fun displayName(uri: Uri): String? =
    try {
      app.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
        if (c.moveToFirst()) c.getString(0) else null
      }
    } catch (e: Exception) {
      null
    } ?: uri.lastPathSegment

  // The scanner and the permission prompt answer through MainActivity.

  fun scanned(text: String?) {
    scanResult?.success(text)
    scanResult = null
  }

  private fun askNotifications(result: MethodChannel.Result) {
    if (Build.VERSION.SDK_INT < 33 ||
      ContextCompat.checkSelfPermission(app, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
    ) {
      result.success(true)
      return
    }
    val screen = MainActivity.current.get()
    if (screen == null) {
      result.success(false)
      return
    }
    notifyResult?.success(false)
    notifyResult = result
    screen.askNotifications()
  }

  fun notificationsAnswered(granted: Boolean) {
    notifyResult?.success(granted)
    notifyResult = null
  }

  // Message notifications.

  private fun notify(call: MethodCall) {
    // No link: a notice about the app (an approval, a question), opening the app; with one: that chat's.
    val link = call.argument<String>("link")
    val agent = call.argument<String>("agent")
    replyTexts = ReplyTexts(
      call.argument<String>("reply") ?: "",
      call.argument<String>("sent") ?: "",
      call.argument<String>("failed") ?: "",
      call.argument<String>("channel") ?: "",
    )
    ensureChannel(MESSAGES_CHANNEL, replyTexts.channel, NotificationManager.IMPORTANCE_HIGH)
    // A notice of a background read of a locked node (D-168) has no chat, only the core's opaque thread: one per
    // contact, opening the app.
    val thread = call.argument<String>("thread")
    val tag = when {
      link != null -> chatTag(link, agent)
      !thread.isNullOrEmpty() -> "thread/$thread"
      else -> NOTICE_TAG
    }
    val n = message(link, agent, call.argument<String>("title") ?: "", call.argument<String>("body") ?: "", withReply = link != null, tag = tag)
    show(tag, n)
  }

  private fun message(
    link: String?,
    agent: String?,
    title: String,
    body: String,
    withReply: Boolean,
    tag: String = if (link == null) NOTICE_TAG else chatTag(link, agent),
  ): android.app.Notification {
    val open = Intent(app, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
    if (link != null) open.setAction(ACTION_OPEN_CHAT).putExtra(EXTRA_LINK, link).putExtra(EXTRA_AGENT, agent)
    val b = NotificationCompat.Builder(app, MESSAGES_CHANNEL)
      .setSmallIcon(R.drawable.ic_notification)
      .setContentTitle(title)
      .setContentText(body)
      .setCategory(NotificationCompat.CATEGORY_MESSAGE)
      // The message is in it only for contacts at level 3 and above as the owner allows (D-164); the lock screen shows
      // the app's name until the phone is unlocked.
      .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
      .setAutoCancel(true)
      .setOnlyAlertOnce(!withReply)
      .setContentIntent(PendingIntent.getActivity(app, tag.hashCode(), open, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
    if (withReply && link != null && replyTexts.reply.isNotEmpty()) {
      val input = RemoteInput.Builder(REPLY_KEY).setLabel(replyTexts.reply).build()
      val send = Intent(app, ReplyReceiver::class.java).putExtra(EXTRA_LINK, link).putExtra(EXTRA_AGENT, agent)
      // Mutable: the system writes the typed reply into this intent (RemoteInput requires it); explicit, so only our
      // receiver gets it.
      val pending = PendingIntent.getBroadcast(app, tag.hashCode(), send, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE)
      b.addAction(
        NotificationCompat.Action.Builder(R.drawable.ic_notification, replyTexts.reply, pending)
          .addRemoteInput(input)
          .setAllowGeneratedReplies(false)
          .setSemanticAction(NotificationCompat.Action.SEMANTIC_ACTION_REPLY)
          .build(),
      )
    }
    return b.build()
  }

  private fun show(tag: String, n: android.app.Notification) {
    if (Build.VERSION.SDK_INT >= 33 &&
      ContextCompat.checkSelfPermission(app, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
    ) {
      return
    }
    try {
      NotificationManagerCompat.from(app).notify(tag, MESSAGE_ID, n)
    } catch (e: SecurityException) {
      // The permission was taken away meanwhile.
    }
  }

  /** A reply typed into a notification: the Dart side sends it to that chat; the notification then says how it went. */
  fun reply(link: String, agent: String?, text: String, done: () -> Unit) {
    main.post {
      channel.invokeMethod(
        "reply",
        mapOf("link" to link, "agent" to agent, "text" to text),
        object : MethodChannel.Result {
          override fun success(r: Any?) = finish(r == true)

          override fun error(code: String, message: String?, details: Any?) = finish(false)

          override fun notImplemented() = finish(false)

          private fun finish(sent: Boolean) {
            val title = if (sent) replyTexts.sent else replyTexts.failed
            show(chatTag(link, agent), message(link, agent, title, "", withReply = !sent))
            done()
          }
        },
      )
    }
  }

  fun ensureChannel(id: String, name: String, importance: Int) {
    val nm = app.getSystemService(NotificationManager::class.java) ?: return
    if (name.isEmpty() && nm.getNotificationChannel(id) != null) return
    nm.createNotificationChannel(NotificationChannel(id, name.ifEmpty { "Antenna" }, importance))
  }

  private data class ReplyTexts(val reply: String, val sent: String, val failed: String, val channel: String)

  companion object {
    const val MESSAGES_CHANNEL = "messages"
    const val MESSAGE_ID = 1
    const val REPLY_KEY = "reply"
    const val ACTION_OPEN_CHAT = "com.stillbyte.antenna.OPEN_CHAT"
    const val EXTRA_LINK = "link"
    const val EXTRA_AGENT = "agent"
    private const val MAX_SHARED = 20
    private const val NOTICE_TAG = "notice"
    private const val STAY_CONNECTED = "stay_connected"

    /** One notification per chat: the contact's link and, for an agent's chat, the agent. */
    fun chatTag(link: String?, agent: String?) = "chat/${link ?: ""}/${agent ?: ""}"

    /** A file name for the cache: no folders, no control characters, not empty, at most 200 characters. */
    fun safeName(name: String): String {
      val clean = name.substringAfterLast('/').filter { it >= ' ' && it != '\u007f' }.trim().trimStart('.')
      return clean.take(200).ifEmpty { "file" }
    }
  }
}
