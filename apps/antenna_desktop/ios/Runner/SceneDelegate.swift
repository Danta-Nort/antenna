// SPDX-License-Identifier: AGPL-3.0-only
// Links the system opens go to AntennaLinks, at launch and while the app runs: the app's scheme (`antenna://pair#…`,
// `openURLContexts`) and the invite site's universal links (`https://antenna.contact/#…`, D-171: a browsing-web user
// activity, `continue`). With scenes, iOS hands both to the scene delegate, not to the app delegate. The share
// extension's `antenna://share` goes to AntennaShareInbox instead (T-35).
import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  override func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions
  ) {
    // The Dart side already runs behind a screen made in the background for a call (D-209): the window shows that
    // screen, and the storyboard's new one, whose Dart side never started, goes
    if let boot = AppDelegate.bootScreen, let window = window {
      window.rootViewController = boot
      AppDelegate.bootScreen = nil
    }
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    AntennaLinks.shared.add(AntennaShareInbox.shared.links(connectionOptions.urlContexts.map(\.url)))
    AntennaLinks.shared.add(connectionOptions.userActivities.compactMap(Self.webLink))
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    super.scene(scene, openURLContexts: URLContexts)
    AntennaLinks.shared.add(AntennaShareInbox.shared.links(URLContexts.map(\.url)))
  }

  override func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
    super.scene(scene, continue: userActivity)
    AntennaLinks.shared.add([userActivity].compactMap(Self.webLink))
  }

  /// The address of a universal link the system opened in the app.
  static func webLink(_ activity: NSUserActivity) -> URL? {
    activity.activityType == NSUserActivityTypeBrowsingWeb ? activity.webpageURL : nil
  }
}
