// SPDX-License-Identifier: AGPL-3.0-only
// The tour (D-151, D-170; lib/state/tour.dart, lib/ui/home/tour.dart): a ring around the thing to press and one short
// line on a glass card with Skip and Next. The phone's tour has two steps, both on the Chats tab: the chat list, then
// the compose button that adds a person. It starts only from Settings → Help → "Show the tour again"
// (`.antennaShowTour`): a phone opens on the chat list, whose empty state already says how to add the first contact.
// It never blocks: only its card takes a tap, so the real button under the ring works too. Screens mark what it may
// point at with `.tourTarget(_:)`; the root puts `.tourLayer(tab:)` once over its tabs.

import Observation
import SwiftUI

/// The steps in order (the phone's: no AI apps step, lib/state/tour.dart `tourSteps(aiApps: false)`).
enum TourStep: String, CaseIterable {
    case chats, invite

    /// What the step points at.
    var spot: TourSpot { self == .chats ? .chatList : .newContact }

    var line: String { self == .chats ? tr("tourChats") : tr("tourInvite") }
}

/// What a step can point at.
enum TourSpot: Hashable {
    /// The chat list.
    case chatList
    /// The compose button with "Add contact".
    case newContact
}

@MainActor
@Observable
final class Tour {
    static let shared = Tour()

    private(set) var step: TourStep?
    /// Where the marked views are now, in the window's coordinates.
    var spots: [TourSpot: CGRect] = [:]

    var active: Bool { step != nil }

    func start() { step = TourStep.allCases.first }

    /// The next step; past the last one the tour ends.
    func next() {
        guard let s = step, let i = TourStep.allCases.firstIndex(of: s) else { return }
        let after = TourStep.allCases.index(after: i)
        step = after < TourStep.allCases.endIndex ? TourStep.allCases[after] : nil
    }

    /// Skip, or Done on the last step.
    func close() { step = nil }
}

extension View {
    /// Marks this view as something the tour can point at.
    func tourTarget(_ spot: TourSpot) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
            Tour.shared.spots[spot] = rect
        }
    }

    /// The tour over the app's tabs: Settings → Help starts it, and it opens the Chats tab its steps are on.
    func tourLayer(tab: Binding<RootTab>) -> some View {
        modifier(TourLayer(tab: tab))
    }
}

private struct TourLayer: ViewModifier {
    @Binding var tab: RootTab
    @State private var tour = Tour.shared

    func body(content: Content) -> some View {
        content
            .overlay { TourCoachMark(tour: tour) }
            .onReceive(NotificationCenter.default.publisher(for: .antennaShowTour)) { _ in
                tab = .chats
                tour.start()
            }
    }
}

/// The ring and the card of the current step.
private struct TourCoachMark: View {
    let tour: Tour
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            ZStack {
                if let step = tour.step {
                    if let rect = tour.spots[step.spot], rect.width > 0, rect.height > 0 {
                        ring(rect.offsetBy(dx: -origin.x, dy: -origin.y), small: step.spot == .newContact)
                            .id(step)
                            .transition(.opacity)
                    }
                    VStack {
                        Spacer()
                        card(step)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 72)
                    }
                    .id(step)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.4), value: tour.step)
        }
        .onChange(of: tour.step) { _, step in
            if let step { AccessibilityNotification.Announcement(step.line).post() }
        }
    }

    private func ring(_ rect: CGRect, small: Bool) -> some View {
        let pad: CGFloat = small ? 6 : -4
        let r = rect.insetBy(dx: -pad, dy: -pad)
        return RoundedRectangle(cornerRadius: small ? r.height / 2 : 22, style: .continuous)
            .strokeBorder(Color.accentColor, lineWidth: 3)
            .background(RoundedRectangle(cornerRadius: small ? r.height / 2 : 22, style: .continuous)
                .fill(Color.accentColor.opacity(small ? 0.12 : 0.04)))
            .frame(width: r.width, height: r.height)
            .scaleEffect(reduceMotion || !pulse ? 1 : (small ? 1.12 : 1.01))
            .position(x: r.midX, y: r.midY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true }
            }
    }

    private func card(_ step: TourStep) -> some View {
        let steps = TourStep.allCases
        let index = (steps.firstIndex(of: step) ?? 0) + 1
        let last = index == steps.count
        return VStack(alignment: .leading, spacing: 10) {
            Text(tr("tourStepOf", ["step": index, "total": steps.count]))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tint)
                .accessibilityIdentifier("tour-count")
            Text(step.line)
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("tour-line")
            HStack {
                Button(tr("tourSkip")) { tour.close() }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("tour-skip")
                Spacer()
                Button(last ? tr("commonDone") : tr("tourNext")) { last ? tour.close() : tour.next() }
                    .buttonStyle(.glassProminent)
                    .accessibilityIdentifier("tour-next")
            }
        }
        .padding(18)
        .frame(maxWidth: 520, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tour-\(step.rawValue)")
    }
}
