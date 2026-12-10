// SPDX-License-Identifier: AGPL-3.0-only
// CallKit for the native app: `CallSystem` over the shared, Flutter-free AntennaCallKit
// (apps/antenna_desktop/ios/Runner/AntennaCallKit.swift, the same code the Flutter app's channel adapter drives), the
// ring's sound over AntennaRinger, and `CallPushHandler`: the VoIP push's entry the app's push code (AntennaPush,
// split by the core area) connects. Under UI tests (`-core fake`) none of this is made: the app's own screens ring.

import Foundation
import UIKit

@MainActor
final class CallKitSystem: NSObject, CallSystem, AntennaCallKitListener {
    private let kit = AntennaCallKit.shared
    private var onAnswer: (String) -> Void = { _ in }
    private var onEnd: (String) -> Void = { _ in }
    private var onMute: (String, Bool) -> Void = { _, _ in }
    private var onReset: () -> Void = {}

    override init() {
        super.init()
        kit.listener = self
        kit.start()
    }

    func listen(onAnswer: @escaping (String) -> Void, onEnd: @escaping (String) -> Void,
                onMute: @escaping (String, Bool) -> Void, onReset: @escaping () -> Void) {
        self.onAnswer = onAnswer
        self.onEnd = onEnd
        self.onMute = onMute
        self.onReset = onReset
    }

    // The audio session's category before CallKit hears of a call: it activates the session as the app left it
    // (CallAudio.swift).
    func incoming(_ id: String, name: String, video: Bool) async -> Bool {
        CallAudio.prepare(video: video)
        return await kit.incoming(id, name: name, video: video) == nil
    }

    func outgoing(_ id: String, name: String, video: Bool) async {
        CallAudio.prepare(video: video)
        _ = await kit.outgoing(id, name: name, video: video)
    }
    func connected(_ id: String) async { kit.connected(id) }
    func answer(_ id: String) async -> Bool { await kit.answer(id) == nil }
    func end(_ id: String) async { _ = await kit.end(id) }
    func ended(_ id: String, reason: String) async { kit.ended(id, reason: reason) }
    func muted(_ id: String, _ muted: Bool) async { _ = await kit.muted(id, muted: muted) }
    func ringback(_ id: String, on: Bool) async { kit.ringback(id, on: on) }
    func facts() async -> [String: String] { kit.facts() }
    func screen(keepOn: Bool, proximity: Bool) async { kit.screen(keepOn: keepOn, proximity: proximity) }

    // AntennaCallKitListener
    func callKitAnswer(_ id: String) { onAnswer(id) }
    func callKitEnd(_ id: String) { onEnd(id) }
    func callKitMute(_ id: String, muted: Bool) { onMute(id, muted) }
    func callKitReset() { onReset() }
}

/// The ring's sound and the system's alarm (AntennaRinger, shared with the Flutter app).
@MainActor
final class RingerAlerts: RingAlerts {
    func start(id: String, title: String, body: String, stop: String, sos: Bool) {
        AntennaRinger.shared.start(id: id, title: title, body: body, stop: stop, sos: sos)
    }

    func stop(id: String?) { AntennaRinger.shared.stop(id) }
}

/// The VoIP push's entry for the app's push code (D-209): register at launch (`start`), and hand over a push that
/// woke the app (`push`). The push code is the CallKit host: it boots the app in the background, keeps the token, and
/// reads the mailboxes with the core (`AntennaCallKitHost`).
@MainActor
enum CallPushHandler {
    /// At launch, before anything else: PushKit hands over a push that launched the app.
    static func start(host: AntennaCallKitHost) {
        AntennaCallKit.shared.host = host
        AntennaCallKit.shared.startVoip()
    }

    /// A VoIP push (or a development build's debug hook): CallKit rings at once, then the core reads who calls.
    static func push(_ completion: @escaping () -> Void) {
        // Answered from the lock screen, the session activates before the app knows the call: a voice call's
        // category now, the call's own when it starts (CallAudio.swift)
        CallAudio.prepare(video: false)
        AntennaCallKit.shared.voipPush(completion)
    }
}
