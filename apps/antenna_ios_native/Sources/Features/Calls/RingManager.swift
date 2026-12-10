// SPDX-License-Identifier: AGPL-3.0-only
// A family member's wake or SOS that rang here (CONTROL §42, docs/proposals/CIRCLES.md §4–5, D-174; experimental),
// as lib/state/closeness.dart keeps it: the wakes that rang wait for the owner, oldest first, the first on screen, each
// for 5 minutes at most. Answer (a voice call), I'm OK / Got it, Dismiss, and Lower their level. The sound and the
// system's alarm (AlarmKit on iOS 26, through silent mode) are the shared `AntennaRinger`
// (apps/antenna_desktop/ios/Runner/AntennaRinger.swift), reached through `RingAlerts`.

import Foundation
import Observation

/// The ring's sound and the system's alerts.
@MainActor
protocol RingAlerts: AnyObject {
    func start(id: String, title: String, body: String, stop: String, sos: Bool)
    func stop(id: String?)
}

@MainActor
@Observable
final class RingManager {
    static let lifetime: TimeInterval = 5 * 60

    @ObservationIgnored var core: any CoreCalling
    @ObservationIgnored var alerts: RingAlerts?
    @ObservationIgnored var startCall: (String) async -> Void = { _ in }
    @ObservationIgnored var now: () -> Date = Date.init
    /// A contact's name by link ID (the contacts area fills it).
    @ObservationIgnored var nameOf: (String) -> String? = { _ in nil }

    private(set) var ringing: [RingInfo] = []
    var onScreen: RingInfo? { ringing.first }

    init(core: any CoreCalling) { self.core = core }

    func name(_ r: RingInfo) -> String { nameOf(r.linkId) ?? r.contact }

    func title(_ r: RingInfo) -> String {
        r.isSos ? tr("ringTitleSos", ["name": name(r)]) : tr("ringTitleWake", ["name": name(r)])
    }

    /// A `ring` event.
    func onRing(_ r: RingInfo) {
        if ringing.contains(where: { $0.id == r.id }) { return }
        let at = Double(r.receivedMs ?? r.ts) / 1000
        if now().timeIntervalSince1970 - at > Self.lifetime { return }
        ringing.append(r)
        alerts?.start(id: r.id, title: title(r), body: tr("ringNotifyBody"), stop: tr("ringDismiss"), sos: r.isSos)
        callTimer(.seconds(Self.lifetime)) { [weak self] in self?.drop(r) }
    }

    private func drop(_ r: RingInfo) {
        guard ringing.contains(where: { $0.id == r.id }) else { return }
        ringing.removeAll { $0.id == r.id }
        alerts?.stop(id: r.id)
    }

    /// `ok`, `dismiss` or `answer`; `answer` starts a voice call too.
    func answer(_ r: RingInfo, _ answer: String) async {
        drop(r)
        try? await core.ringAnswer(contact: r.linkId, id: r.id, answer: answer)
        if answer == "answer" { await startCall(r.linkId) }
    }

    /// "Lower their level": the contact becomes Close at once (its next wake rings nothing), then the ring is dismissed.
    func lower(_ r: RingInfo) async {
        try? await core.callsClosenessSet(contact: r.linkId, level: "close")
        await answer(r, "dismiss")
    }
}
