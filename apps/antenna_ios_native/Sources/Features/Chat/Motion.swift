// SPDX-License-Identifier: AGPL-3.0-only
// The conversation's motion and feel: how a bubble comes in (sent: it inflates from the Send button and settles;
// received: it inflates from its tail corner with one gentle overshoot), the send sound, the horizontal swipes
// (reply to the right, times to the left, MessageRow) decided on the first move so vertical drags stay scrolling, and a
// frame probe for measuring smoothness in UI tests. Every motion here is a render transform (scale, offset,
// opacity), never a relayout, and Reduce Motion turns all of it into a cross-fade.

import AudioToolbox
import QuartzCore
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

struct InflateEffect: ViewModifier {
    var scale: CGFloat
    var opacity: Double
    var offset: CGSize
    var anchor: UnitPoint

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale, anchor: anchor)
            .offset(offset)
            .opacity(opacity)
    }
}

extension AnyTransition {
    /// A bubble that arrived: from 0.6 at its tail corner, faded in; the spring adds one small overshoot.
    static func received(outgoing: Bool) -> AnyTransition {
        let anchor: UnitPoint = outgoing ? .bottomTrailing : .bottomLeading
        return .asymmetric(
            insertion: .modifier(active: InflateEffect(scale: 0.6, opacity: 0, offset: .zero, anchor: anchor),
                                 identity: InflateEffect(scale: 1, opacity: 1, offset: .zero, anchor: anchor)),
            removal: .opacity)
    }

    /// The owner's message: from a small bubble at the Send button (`from` is the offset from the bubble's final
    /// bottom-trailing corner to the button) up into its place.
    static func sent(from: CGSize) -> AnyTransition {
        .asymmetric(
            insertion: .modifier(active: InflateEffect(scale: 0.3, opacity: 0, offset: from, anchor: .bottomTrailing),
                                 identity: InflateEffect(scale: 1, opacity: 1, offset: .zero, anchor: .bottomTrailing)),
            removal: .opacity)
    }

    /// A row that is replaced in place (typing → message): no second inflate.
    static var settled: AnyTransition { .asymmetric(insertion: .identity, removal: .opacity) }
}

/// Sounds and the test mute (`-UITestsMuted YES`, `STILLBYTE_TEST_MUTED=1`: no sound at all).
enum ChatSound {
    static let muted: Bool = {
        let p = ProcessInfo.processInfo
        if p.environment["STILLBYTE_TEST_MUTED"] == "1" { return true }
        if let i = p.arguments.firstIndex(of: "-UITestsMuted"), i + 1 < p.arguments.count {
            return p.arguments[i + 1].uppercased() == "YES"
        }
        return UserDefaults.standard.bool(forKey: "UITestsMuted")
    }()

    /// The system's own "message sent" sound: a system sound, so the silent switch silences it.
    static func sent() {
        guard !muted else { return }
        AudioServicesPlaySystemSound(1004)
    }
}

/// A pan that exists only for sideways drags: on its first moves it fails by itself when the finger goes more up or
/// down than sideways, so the list's own scrolling never waits on it or loses a touch to it (a SwiftUI drag gesture
/// on the rows, and a pan relying on its delegate, both took vertical drags away from the list).
final class SidewaysPanRecognizer: UIPanGestureRecognizer {
    private var start: CGPoint?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        start = touches.first?.location(in: view)
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible, let start, let now = touches.first?.location(in: view) {
            let dx = abs(now.x - start.x), dy = abs(now.y - start.y)
            if dy > 6 && dy >= dx {
                state = .failed
                return
            }
        }
        super.touchesMoved(touches, with: event)
    }

    override func reset() {
        start = nil
        super.reset()
    }
}

/// The row's sideways swipe (reply to the right, times to the left) on `SidewaysPanRecognizer`.
struct SidewaysPan: UIGestureRecognizerRepresentable {
    var onChange: (CGFloat) -> Void
    var onEnd: (_ translation: CGFloat, _ velocity: CGFloat) -> Void

    func makeUIGestureRecognizer(context: Context) -> SidewaysPanRecognizer {
        let g = SidewaysPanRecognizer()
        g.maximumNumberOfTouches = 1
        return g
    }

    func handleUIGestureRecognizerAction(_ g: SidewaysPanRecognizer, context: Context) {
        let t = g.translation(in: g.view).x
        switch g.state {
        case .changed: onChange(t)
        case .ended, .cancelled, .failed: onEnd(t, g.velocity(in: g.view).x)
        default: break
        }
    }
}

/// How far the list is pulled left to show every message's time (iMessage), shared by all rows.
@MainActor
@Observable
final class TimeReveal {
    var offset: CGFloat = 0
    static let width: CGFloat = 64
}

/// Measures frame times with a display link while the chat is open (`-chatFrameProbe YES` only): the last 4 s of
/// frame intervals, read by UI tests from an accessibility element as `p95=… max=… hitches=… frames=…`.
@MainActor
@Observable
final class FrameProbe {
    static let enabled = ProcessInfo.processInfo.arguments.contains("-chatFrameProbe")

    private(set) var summary = "frames=0"
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var samples: [(at: CFTimeInterval, ms: Double)] = []
    @ObservationIgnored private var last: CFTimeInterval = 0
    @ObservationIgnored private var target: Double = 1000 / 60
    @ObservationIgnored private var lastPublish: CFTimeInterval = 0

    func start() {
        guard Self.enabled, link == nil else { return }
        let l = CADisplayLink(target: Ticker(self), selector: #selector(Ticker.tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    fileprivate func tick(_ l: CADisplayLink) {
        let now = l.timestamp
        target = max(1, (l.targetTimestamp - l.timestamp) * 1000)
        if last > 0 { samples.append((now, (now - last) * 1000)) }
        last = now
        samples.removeAll { now - $0.at > 4 }
        if now - lastPublish > 0.5 {
            lastPublish = now
            let ms = samples.map(\.ms).sorted()
            guard !ms.isEmpty else { return }
            let p95 = ms[min(ms.count - 1, Int(Double(ms.count) * 0.95))]
            let hitches = ms.filter { $0 > target * 1.5 }.count
            summary = String(format: "p95=%.1fms max=%.1fms hitches=%ld frames=%ld target=%.1fms", p95, ms.last!,
                             hitches, ms.count, target)
        }
    }

    private final class Ticker: NSObject {
        weak var probe: FrameProbe?
        init(_ p: FrameProbe) { probe = p }
        @MainActor @objc func tick(_ l: CADisplayLink) { probe?.tick(l) }
    }
}
