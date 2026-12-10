// SPDX-License-Identifier: AGPL-3.0-only
// The app's one screen: the cached Flutter engine of AntennaApp, never destroyed with the screen. A FragmentActivity
// because BiometricPrompt needs one. It hands the intents it gets to AntennaPlatform: antenna:// links (the join
// dialog), files shared from other apps (Send to…) and taps on a message notification (that chat). It also holds the
// system Photo Picker for the composer's attach button (D-168).
package com.stillbyte.antenna

import android.Manifest
import android.content.Intent
import android.content.res.Configuration
import android.net.Uri
import android.os.Bundle
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.result.contract.ActivityResultContracts.PickVisualMedia
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import io.flutter.embedding.android.FlutterFragmentActivity
import java.lang.ref.WeakReference

class MainActivity : FlutterFragmentActivity() {
  private val platform get() = (application as AntennaApp).platform

  // Registered before the screen starts, as the Activity Result API requires.
  private val scanner = registerForActivityResult(ScanContract()) { r -> platform.scanned(r.contents) }
  private val notifications =
    registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted -> platform.notificationsAnswered(granted) }
  private val media = registerForActivityResult(PickVisualMedia()) { uri: Uri? -> platform.picked(uri) }
  private val mediaMany =
    registerForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(MEDIA_MANY)) { uris: List<Uri> ->
      platform.pickedMany(uris)
    }

  override fun getCachedEngineId(): String = AntennaApp.ENGINE_ID

  override fun shouldDestroyEngineWithHost(): Boolean = false

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    current = WeakReference(this)
    // UI tests start the app muted (the owner's rule: no test plays sound through the device).
    if (intent?.getBooleanExtra("UITestsMuted", false) == true) AntennaApp.testsMuted = true
    // A screen the system recreates (restored after the process was killed) gets the same intent again: only a fresh
    // launch carries a new link, share or tap.
    if (savedInstanceState == null && !callIntent(intent)) platform.handleIntent(this, intent)
    callWindow()
  }

  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    setIntent(intent)
    if (callIntent(intent)) return
    platform.handleIntent(this, intent)
  }

  override fun onStart() {
    super.onStart()
    inFront = true
    callWindow()
    AntennaCallPip.instance?.apply(this)
    AntennaRecorder.instance?.screenShown(this)
    AntennaCalls.instance?.screenShown()
  }

  override fun onStop() {
    inFront = false
    AntennaRecorder.instance?.screenHidden(this)
    AntennaCalls.instance?.screenHidden()
    super.onStop()
  }

  /**
   * While a call rings or runs, this screen shows over the lock screen and turns the display on (the incoming call
   * notification's full-screen intent brings it there), as a phone call does; otherwise the lock screen covers it.
   */
  fun callWindow() {
    val call = AntennaCalls.instance?.inCall == true
    setShowWhenLocked(call)
    setTurnScreenOn(call)
  }

  /** Accept on an incoming call's notification, or a tap on a call's notification: this screen shows the call. */
  private fun callIntent(intent: Intent?): Boolean {
    when (intent?.action) {
      AntennaCalls.ACTION_ANSWER -> {
        intent.getStringExtra(AntennaCalls.EXTRA_ID)?.let { AntennaCalls.instance?.answeredFromNotification(it) }
        return true
      }
      AntennaCalls.ACTION_SHOW_CALL -> return true
    }
    return false
  }

  /** Leaving the app during a video call: the call goes into the small window (AntennaCallPip, before Android 12). */
  override fun onUserLeaveHint() {
    super.onUserLeaveHint()
    AntennaCallPip.instance?.leaving(this)
  }

  override fun onPictureInPictureModeChanged(inWindow: Boolean, newConfig: Configuration) {
    super.onPictureInPictureModeChanged(inWindow, newConfig)
    AntennaCallPip.instance?.changed(inWindow)
  }

  override fun onResume() {
    super.onResume()
    current = WeakReference(this)
  }

  override fun onDestroy() {
    if (current.get() === this) current = WeakReference(null)
    super.onDestroy()
  }

  /** Opens the QR scanner; the answer comes back through AntennaPlatform.scanned. */
  fun scanQr(prompt: String) {
    val options = ScanOptions()
      .setDesiredBarcodeFormats(ScanOptions.QR_CODE)
      .setPrompt(prompt)
      .setBeepEnabled(false)
      .setOrientationLocked(false)
    scanner.launch(options)
  }

  /**
   * The system Photo Picker for one photo or video. It runs outside the app, which gets only what the person picks.
   * The app says it plays every HDR format, so the picker hands over the camera's file as it is instead of a
   * transcoded SDR copy (D-159: the original, bit for bit).
   */
  fun pickMedia() {
    val caps = PickVisualMedia.MediaCapabilities.Builder()
      .addSupportedHdrType(PickVisualMedia.MediaCapabilities.TYPE_HLG10)
      .addSupportedHdrType(PickVisualMedia.MediaCapabilities.TYPE_HDR10)
      .addSupportedHdrType(PickVisualMedia.MediaCapabilities.TYPE_HDR10_PLUS)
      .addSupportedHdrType(PickVisualMedia.MediaCapabilities.TYPE_DOLBY_VISION)
      .build()
    media.launch(
      PickVisualMediaRequest.Builder()
        .setMediaType(PickVisualMedia.ImageAndVideo)
        .setMediaCapabilitiesForTranscoding(caps)
        .build(),
    )
  }

  /** Up to [MEDIA_MANY] photos and videos for a group (D-172), each the original as [pickMedia] gets it. */
  fun pickMediaMany() {
    mediaMany.launch(
      PickVisualMediaRequest.Builder()
        .setMediaType(PickVisualMedia.ImageAndVideo)
        .setMediaCapabilitiesForTranscoding(allHdr())
        .build(),
    )
  }

  /** Every HDR format the app plays: the picker then hands over the camera's file instead of an SDR copy. */
  private fun allHdr() = PickVisualMedia.MediaCapabilities.Builder()
    .addSupportedHdrType(PickVisualMedia.MediaCapabilities.TYPE_HLG10)
    .addSupportedHdrType(PickVisualMedia.MediaCapabilities.TYPE_HDR10)
    .addSupportedHdrType(PickVisualMedia.MediaCapabilities.TYPE_HDR10_PLUS)
    .addSupportedHdrType(PickVisualMedia.MediaCapabilities.TYPE_DOLBY_VISION)
    .build()

  /** Asks for the notification permission (Android 13 and later). */
  fun askNotifications() = notifications.launch(Manifest.permission.POST_NOTIFICATIONS)

  companion object {
    /**
     * One album (lib/state/media.dart `albumMax`, D-228): as many photos and videos as WhatsApp takes at once, and the
     * system Photo Picker's own most (`MediaStore.getPickImagesMaxLimit()`, 100), which the picker's request may not
     * exceed.
     */
    const val MEDIA_MANY = 100

    /** The screen in front, if any: the biometric prompt and the scanner need one. */
    @Volatile var current: WeakReference<MainActivity> = WeakReference(null)

    /** The app's screen is visible (between onStart and onStop): a call rings there and needs no notification. */
    @Volatile var inFront = false
  }
}
