// SPDX-License-Identifier: AGPL-3.0-only
// The delete dissolve (Telegram's "dust"): the bubble is drawn once into a small bitmap, one pixel per 3 pt cell,
// and every cell becomes a particle of that colour. The particles let go in a sweep across the bubble, drift up and
// sideways and fade within about 0.8 s, while the row itself is already gone and its neighbours close the gap. One
// `Canvas` over the whole screen draws every burst, rendered off the main thread; nothing in the list relayouts per
// frame. Reduce Motion: no particles, the row just fades.

import SwiftUI
import UIKit

struct DustParticle {
    var x: CGFloat
    var y: CGFloat
    var color: Color
    var vx: CGFloat
    var vy: CGFloat
    var delay: Double
    var life: Double
}

struct DustBurst: Identifiable {
    let id = UUID()
    /// The bubble's frame in global coordinates.
    let frame: CGRect
    let start: Date
    let cell: CGFloat
    let particles: [DustParticle]
    static let duration: Double = 1.0
}

@MainActor
@Observable
final class DustField {
    private(set) var bursts: [DustBurst] = []

    /// Breaks `view` (drawn at `frame`, global coordinates) into particles.
    func burst<V: View>(_ view: V, frame: CGRect, colorScheme: ColorScheme) {
        let cell: CGFloat = 3
        let renderer = ImageRenderer(content: view
            .frame(width: frame.width, height: frame.height)
            .environment(\.colorScheme, colorScheme))
        renderer.scale = 1
        guard let image = renderer.cgImage else { return }
        let cols = max(1, Int(frame.width / cell)), rows = max(1, Int(frame.height / cell))
        var data = [UInt8](repeating: 0, count: cols * rows * 4)
        let drawn: Bool = data.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: cols, height: rows, bitsPerComponent: 8,
                                      bytesPerRow: cols * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: cols, height: rows))
            return true
        }
        guard drawn else { return }
        var particles: [DustParticle] = []
        particles.reserveCapacity(cols * rows)
        for r in 0..<rows {
            for c in 0..<cols {
                let i = (r * cols + c) * 4
                let a = Double(data[i + 3]) / 255
                guard a > 0.08 else { continue }
                let color = Color(.sRGB, red: Double(data[i]) / 255 / a, green: Double(data[i + 1]) / 255 / a,
                                  blue: Double(data[i + 2]) / 255 / a, opacity: a)
                let x = CGFloat(c) * cell, y = CGFloat(r) * cell
                let sweep = Double(x / max(frame.width, 1)) * 0.32
                particles.append(DustParticle(
                    x: x, y: y, color: color,
                    vx: .random(in: -14...46), vy: .random(in: -78 ... -12),
                    delay: sweep + .random(in: 0...0.12), life: .random(in: 0.42...0.7)))
            }
        }
        let b = DustBurst(frame: frame, start: .now, cell: cell, particles: particles)
        bursts.append(b)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(DustBurst.duration))
            self?.bursts.removeAll { $0.id == b.id }
        }
    }
}

/// Draws every burst; placed over the whole screen, hit testing off.
struct DustLayer: View {
    let field: DustField
    @State private var origin: CGPoint = .zero

    var body: some View {
        let bursts = field.bursts
        let base = self.origin
        TimelineView(.animation(paused: bursts.isEmpty)) { timeline in
            Canvas(rendersAsynchronously: true) { ctx, _ in
                let now = timeline.date
                for b in bursts {
                    let t = now.timeIntervalSince(b.start)
                    let ox = b.frame.minX - base.x, oy = b.frame.minY - base.y
                    for p in b.particles {
                        let lt = t - p.delay
                        var x = p.x, y = p.y, alpha = 1.0, size = b.cell
                        if lt > 0 {
                            let k = lt / p.life
                            if k >= 1 { continue }
                            x += p.vx * lt
                            y += p.vy * lt - 24 * lt * lt
                            alpha = 1 - k * k
                            size *= 1 - 0.55 * k
                        }
                        ctx.opacity = alpha
                        ctx.fill(Path(CGRect(x: ox + x, y: oy + y, width: size, height: size)), with: .color(p.color))
                    }
                }
            }
        }
        .onGeometryChange(for: CGPoint.self, of: { $0.frame(in: .global).origin }) { self.origin = $0 }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
