// SPDX-License-Identifier: AGPL-3.0-only
// The phone app's delegate (D-152): the plugins, the Face ID channel (TouchID.swift), the iOS channels of
// AntennaPlatform.swift, the wakes of AntennaPush.swift (D-163), the photos and videos of MediaShowChannel.swift
// (D-165), voice messages (AntennaVoice.swift, D-165 as built), CallKit for calls (AntennaCalls.swift, D-157), a family
// member's wake (AntennaRing.swift, D-174), the in-app camera (AntennaCamera.swift, #513), video messages
// (AntennaVideoNote.swift, D-213), the facts and crashes of error reports to Support (AntennaDiag.swift, D-183), links
// that open the app (D-171), what other apps share or the pasteboard holds for a chat (AntennaShareInbox.swift,
// AntennaPaste.swift, T-35), and the recent photos in "+" (PhotoStrip.swift, D-219). The core itself is linked into
// this binary (crates/antenna-mobile, `-force_load` in Core.xcconfig) and started by the Dart side over its C ABI.
import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Before the launch finishes, so a tap that launched the app reaches it
    UNUserNotificationCenter.current().delegate = AntennaPush.shared
    // A call's VoIP push that launched the app is handed over only to a registry made during the launch (D-209)
    AntennaCalls.shared.startVoip()
    // A copied photo or file offered in the chat field's own Paste (T-35)
    AntennaPaste.installMenu()
    // "Sign in with Face ID" (D-235): while it is on (the default) no passcode-only copy of the unlock key stays
    AntennaTouchID.reconcileOpening()
    let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)
    // A development build's check of the VoIP path without Apple's push (`-AntennaSimulateVoipPush YES`, after
    // `-AntennaSimulateVoipPushAfter <s>`, 1 s by default): the same handling as a real push, from "the push arrived"
    // on. Never in a TestFlight or App Store build (its bundle id).
    let defaults = UserDefaults.standard
    if Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true && defaults.bool(forKey: "AntennaSimulateVoipPush") {
      let after = max(1, defaults.double(forKey: "AntennaSimulateVoipPushAfter"))
      DispatchQueue.main.asyncAfter(deadline: .now() + after) { AntennaCalls.shared.voipPush {} }
    }
    return launched
  }

  /// The storyboard's Flutter screen made while the app runs in the background (D-209): a call's VoIP push launched
  /// it, and no scene connects in the background, so without this no Dart side would run to connect an answer from
  /// the lock screen. The scene adopts this screen when it connects (SceneDelegate).
  static var bootScreen: FlutterViewController?
  /// The channels and plugins are attached to the engine that runs the Dart side; a second engine (the scene's
  /// storyboard screen made after [bootScreen]) is thrown away unattached.
  private static var engineAttached = false

  static func bootInBackground() {
    guard !engineAttached, bootScreen == nil,
      let screen = UIStoryboard(name: "Main", bundle: nil).instantiateInitialViewController() as? FlutterViewController
    else { return }
    NSLog("antenna: the Flutter screen starts in the background for a call")
    bootScreen = screen
    screen.loadViewIfNeeded()
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    guard !Self.engineAttached else { return }
    Self.engineAttached = true
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "AntennaPlatform") else { return }
    let messenger = registrar.messenger()
    AntennaTouchID.shared.attach(to: messenger)
    AntennaPlatform.shared.attach(to: messenger)
    AntennaLinks.shared.attach(to: messenger)
    AntennaPush.shared.attach(to: messenger)
    AntennaCalls.shared.attach(to: messenger)
    AntennaRing.shared.attach(to: messenger)
    AntennaDiag.shared.attach(to: messenger)
    MediaShowChannel.shared.attach(to: messenger)
    AntennaVoice.shared.attach(to: messenger)
    AntennaCamera.shared.attach(to: messenger)
    AntennaVideoNote.shared.attach(to: messenger, textures: registrar.textures())
    AntennaShareInbox.shared.attach(to: messenger)
    AntennaPaste.shared.attach(to: messenger)
    // The recent photos in "+" (D-219): the system's picker embedded in the sheet
    registrar.register(PhotoStripFactory(messenger: messenger), withId: "antenna/photo_strip")
  }

  // Links reach the scene delegate while the app runs with scenes (SceneDelegate.swift); these two cover a launch
  // without one. Each passes the link to AntennaLinks and lets Flutter's plugins see it too.
  override func application(
    _ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    AntennaLinks.shared.add(AntennaShareInbox.shared.links([url]))
    return super.application(app, open: url, options: options)
  }

  override func application(
    _ application: UIApplication, continue userActivity: NSUserActivity,
    restorationHandler: @escaping ([any UIUserActivityRestoring]?) -> Void
  ) -> Bool {
    AntennaLinks.shared.add([userActivity].compactMap(SceneDelegate.webLink))
    return super.application(application, continue: userActivity, restorationHandler: restorationHandler)
  }

  override func application(
    _ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    AntennaPush.shared.token(deviceToken)
  }

  override func application(
    _ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    // No token (a simulator, no network, a build without the entitlement): the app reads its mailboxes while it is
    // open. The error says nothing about the person.
    NSLog("antenna: no push token: %@", (error as NSError).domain)
  }

  // The verification push in the background (`content-available`): its code goes to the core.
  override func application(
    _ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
  ) {
    let isCode = AntennaPush.shared.received(userInfo)
    completionHandler(isCode ? .newData : .noData)
  }
}
