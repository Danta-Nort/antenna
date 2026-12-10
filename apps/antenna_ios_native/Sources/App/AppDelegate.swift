// SPDX-License-Identifier: AGPL-3.0-only
// What iOS tells the app delegate and nothing else hears (the Flutter Runner's AppDelegate does the same): the device
// token for wakes, and a push handed to the app in the background (the verification code). PushRegistration takes both.

import UIKit

final class NativeAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { PushRegistration.shared.tokenArrived(deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // No token (a simulator, no network, a build without the entitlement): the app reads its mailboxes while it is
        // open. The error says nothing about the person.
        NSLog("antenna: no push token: %@", (error as NSError).domain)
    }

    func application(
        _ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        let isCode = MainActor.assumeIsolated { PushRegistration.shared.received(userInfo) }
        completionHandler(isCode ? .newData : .noData)
    }
}
