// SPDX-License-Identifier: AGPL-3.0-only
// The ring (CONTROL §42, CIRCLES.md §4, D-174; lib/ui/calls/ring_screen.dart): over everything while a family
// member's wake or SOS rings here, until the owner answers. The name and the reason, big; then Answer (a voice call),
// I'm OK (on an SOS "Got it", the same reply), Dismiss, and apart below it Lower their level. The sound loops while it
// is up, and on iOS 26 an AlarmKit alarm rings through silent mode when the app is not in front (AntennaRinger).

import SwiftUI

struct RingScreen: View {
    let ring: RingInfo
    @Environment(CallManager.self) private var calls

    var body: some View {
        let rings = calls.rings
        VStack(spacing: 16) {
            Spacer()
            CallPicture(linkId: ring.linkId, name: rings.name(ring), size: 120)
            Text(rings.title(ring))
                .font(.largeTitle.weight(.bold))
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("ring-title")
            Text(Date(timeIntervalSince1970: Double(ring.receivedMs ?? ring.ts) / 1000), style: .time)
                .font(.headline)
                .foregroundStyle(.secondary)
            Spacer()
            GlassEffectContainer(spacing: 24) {
                HStack(spacing: 40) {
                    RoundButton(symbol: "checkmark", title: ring.isSos ? tr("ringSeen") : tr("ringOk"), id: "ring-ok") {
                        Task { await rings.answer(ring, "ok") }
                    }
                    RoundButton(symbol: "phone.fill", title: tr("ringAnswer"), tint: .green, id: "ring-answer") {
                        Task { await rings.answer(ring, "answer") }
                    }
                }
            }
            Button(tr("ringDismiss")) { Task { await rings.answer(ring, "dismiss") } }
                .buttonStyle(.glass)
                .accessibilityIdentifier("ring-dismiss")
            Button(tr("ringLower"), role: .destructive) { Task { await rings.lower(ring) } }
                .font(.footnote)
                .padding(.top, 8)
                .accessibilityIdentifier("ring-lower")
        }
        .padding(24)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background((ring.isSos ? Color(red: 0.23, green: 0.05, blue: 0.06) : Color(red: 0.06, green: 0.08, blue: 0.09))
            .ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sensoryFeedback(.warning, trigger: ring.id)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ring-screen")
    }
}
