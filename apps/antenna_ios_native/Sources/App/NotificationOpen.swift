// SPDX-License-Identifier: AGPL-3.0-only
// A tapped notification opens its chat (AntennaPush.swift in the Flutter Runner does the same): the notification
// carries no link ID, only its `threadIdentifier`, the extension's grouping of a contact (crates/antenna-core
// extension.rs `thread_of`: the first 8 bytes of SHA-256 over `x/notify/v1/thread` and the link's 32-byte ID, hex).
// The app finds the chat whose link gives that thread, has the conversation read its history first
// (`ConversationView.prepare`, at most 250 ms, from the core's store), then pushes it, so the first frame shows the
// notified messages. A notification while the app is in front shows nothing: the chat list already has it.

import CryptoKit
import Foundation
import Observation
import UserNotifications

@MainActor
@Observable
final class NotificationOpen {
    static let shared = NotificationOpen()

    /// The thread of the notification tapped last, until a screen opened its chat.
    var pendingThread: String?

    /// The live test's stand-in thread (`-live-open-first`): the first person chat. A real thread is 16 hex digits,
    /// so this never matches one.
    nonisolated static let liveFirstChat = "live-first"
    /// The chat-list harness's stand-in for a tapped notification of one chat: this prefix and its link ID.
    nonisolated static let testChat = "test-chat:"

    /// The thread of a link or a group (both 32 bytes, 64 hex); nil for anything else.
    nonisolated static func thread(of hex: String) -> String? {
        guard hex.count == 64 else { return nil }
        var bytes = Data(capacity: 32)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            bytes.append(b)
            i = j
        }
        var input = Data("x/notify/v1/thread".utf8)
        input.append(bytes)
        return SHA256.hash(data: input).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// The app's notification delegate, set before the launch finishes so a tap that launched the app reaches it.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // In front: nothing shown, the mailboxes read now (or the verification code taken)
        let info = notification.request.content.userInfo
        Task { @MainActor in
            PushRegistration.shared.received(info)
            completionHandler([])
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let thread = response.notification.request.content.threadIdentifier
        Task { @MainActor in
            // Its chat opens (NotificationOpen) and the mailboxes are read at once
            PushRegistration.shared.received(info, thread: thread)
            completionHandler()
        }
    }
}
