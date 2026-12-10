// SPDX-License-Identifier: AGPL-3.0-only
// A message bubble as iOS messengers draw it: a rounded body with a tail on the last bubble of a group, the time and
// the delivery mark inside the bubble at the end of the last line (the text flows around them), links, a long text
// folded behind "Read more", the quote of the message it answers, "Forwarded" and "edited", the reactions under it,
// and a deleted message as a quiet line. `BubbleContent` is pure (no gestures, no state) so the long-press menu and
// the delete dissolve can draw an exact copy of it.

import SwiftUI
import UIKit

enum ChatPalette {
    static let outgoing = Color.accentColor
    static let incoming = Color(uiColor: UIColor { t in
        t.userInterfaceStyle == .dark ? UIColor(white: 0.16, alpha: 1) : UIColor(red: 0.914, green: 0.914, blue: 0.922, alpha: 1)
    })
    /// Names above group messages: one stable colour per member.
    static func author(_ id: String) -> Color {
        let colors: [Color] = [.orange, .pink, .purple, .teal, .green, .indigo, .brown, .cyan]
        // FNV-1a over the ID's bytes: the same member keeps the same colour on every start (`hashValue` is seeded
        // per process, so the colours changed with each launch: runs 18 and 19).
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in id.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
        return colors[Int(h % UInt64(colors.count))]
    }
}

/// The bubble's outline: a rounded body and, on the last bubble of a group, the tail at the bottom corner on the
/// sender's side. The tail lives in a 6 pt margin on that side, so bodies line up whether or not they have one.
struct BubbleShape: Shape {
    static let tailRoom: CGFloat = 6
    var outgoing: Bool
    var tail: Bool

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let maxX = w - Self.tailRoom
        let r = min(18, h / 2)
        var p = Path()
        p.move(to: CGPoint(x: r, y: 0))
        p.addLine(to: CGPoint(x: maxX - r, y: 0))
        p.addArc(tangent1End: CGPoint(x: maxX, y: 0), tangent2End: CGPoint(x: maxX, y: r), radius: r)
        if tail && h >= 30 {
            p.addLine(to: CGPoint(x: maxX, y: h - 13))
            p.addCurve(to: CGPoint(x: w, y: h), control1: CGPoint(x: maxX, y: h - 4),
                       control2: CGPoint(x: w - 2.5, y: h - 0.5))
            p.addQuadCurve(to: CGPoint(x: maxX - 9, y: h - 3), control: CGPoint(x: maxX - 2, y: h + 0.4))
            p.addQuadCurve(to: CGPoint(x: maxX - 18, y: h), control: CGPoint(x: maxX - 13, y: h))
        } else {
            p.addLine(to: CGPoint(x: maxX, y: h - r))
            p.addArc(tangent1End: CGPoint(x: maxX, y: h), tangent2End: CGPoint(x: maxX - r, y: h), radius: r)
        }
        p.addLine(to: CGPoint(x: r, y: h))
        p.addArc(tangent1End: CGPoint(x: 0, y: h), tangent2End: CGPoint(x: 0, y: h - r), radius: r)
        p.addLine(to: CGPoint(x: 0, y: r))
        p.addArc(tangent1End: CGPoint(x: 0, y: 0), tangent2End: CGPoint(x: r, y: 0), radius: r)
        p.closeSubpath()
        if outgoing { return p.offsetBy(dx: rect.minX, dy: rect.minY) }
        return p.applying(CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -w, y: 0))
            .offsetBy(dx: rect.minX, dy: rect.minY)
    }
}

/// Links found once per text (NSDataDetector), kept while the chat is open.
@MainActor
enum LinkedText {
    private static var cache: [String: AttributedString] = [:]
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func make(_ text: String) -> AttributedString {
        if let hit = cache[text] { return hit }
        var out = AttributedString(text)
        if let detector, text.count < 20_000 {
            let ns = text as NSString
            for match in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                guard let url = match.url, let range = Range(match.range, in: text),
                      let lower = AttributedString.Index(range.lowerBound, within: out),
                      let upper = AttributedString.Index(range.upperBound, within: out) else { continue }
                out[lower..<upper].link = url
                out[lower..<upper].underlineStyle = .single
            }
        }
        if cache.count > 2_000 { cache.removeAll() }
        cache[text] = out
        return out
    }
}

/// The delivery mark: a clock while it waits, one check on the server, two checks delivered, two filled read.
struct DeliveryMark: View {
    let delivery: Delivery

    var body: some View {
        Group {
            switch delivery {
            case .sending, .queued, .waiting: Image(systemName: "clock")
            case .inMailbox: Image(systemName: "checkmark.circle")
            case .delivered:
                HStack(spacing: -3) { Image(systemName: "checkmark.circle"); Image(systemName: "checkmark.circle") }
            case .read:
                HStack(spacing: -3) { Image(systemName: "checkmark.circle.fill"); Image(systemName: "checkmark.circle.fill") }
            case .failed: Image(systemName: "exclamationmark.circle.fill")
            }
        }
        .imageScale(.small)
        .accessibilityElement()
        .accessibilityLabel(delivery.label)
    }
}

struct BubbleContent: View {
    let message: ChatMessage
    let position: GroupPosition
    var showAuthor = false
    var expanded = false
    var onReadMore: (() -> Void)?
    var onQuote: ((String) -> Void)?
    /// At the accessibility sizes the time goes on a line of its own under the text: drawn over the end of the last
    /// line, it was wider than the space kept for it and ran over the words.
    @Environment(\.dynamicTypeSize) private var textSize

    static let foldAt = 1_400

    private var out: Bool { message.outgoing }
    private var ink: Color { out ? .white : .primary }
    private var dim: Color { out ? .white.opacity(0.75) : .secondary }

    /// A photo or a video with nothing above it is the bubble itself (iMessage, Signal): the picture edge to edge
    /// with the bubble's corners, the time and the mark over its corner, no coloured frame.
    private var isPicture: Bool {
        guard message.isMedia, message.reply == nil, !message.forwarded, !showAuthor, let f = message.file else {
            return false
        }
        return f.kind == .photo || f.kind == .video
    }

    var body: some View {
        if isPicture { picture } else { framed }
    }

    private var picture: some View {
        MediaBubble(message: message)
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: 3) {
                    if message.editedAt != nil { Text(tr("msgEdited")) }
                    Text(timeString)
                    if out { DeliveryMark(delivery: message.delivery) }
                }
                .font(.caption2)
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(.black.opacity(0.38), in: .capsule)
                .padding(7)
                .accessibilityElement(children: .combine)
            }
            .clipShape(.rect(cornerRadius: 18))
            .padding(out ? .trailing : .leading, BubbleShape.tailRoom)
            .opacity(message.delivery == .sending ? 0.92 : 1)
    }

    private var framed: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showAuthor, let name = message.authorName {
                Text(name)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ChatPalette.author(message.authorID ?? name))
            }
            if message.forwarded {
                Label(tr("msgForwarded"), systemImage: "arrowshape.turn.up.right")
                    .font(.caption.italic())
                    .foregroundStyle(dim)
            }
            if let q = message.reply { quote(q) }
            if message.deleted {
                Text(tr("msgDeleted"))
                    .font(.body.italic())
                    .foregroundStyle(dim)
            } else if message.isMedia {
                MediaBubble(message: message)
                meta.frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                textWithMeta
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .padding(out ? .trailing : .leading, BubbleShape.tailRoom)
        // An album's caption is at least as wide as the photos above it (MediaAlbums)
        .frame(minWidth: message.albumCaption ? MediaLayout.maxWidth + BubbleShape.tailRoom : nil, alignment: .leading)
        .background(BubbleShape(outgoing: out, tail: position.last)
            .fill(message.deleted ? AnyShapeStyle(ChatPalette.incoming.opacity(0.6))
                  : out ? AnyShapeStyle(ChatPalette.outgoing) : AnyShapeStyle(ChatPalette.incoming)))
        .opacity(message.delivery == .sending ? 0.92 : 1)
    }

    private var folded: Bool { !expanded && message.text.count > Self.foldAt }

    /// The text with the meta's width reserved at the end of its last line, and the meta drawn over that space.
    private var textWithMeta: some View {
        let shown = folded ? String(message.text.prefix(Self.foldAt - 200)) + "…" : message.text
        return VStack(alignment: .leading, spacing: 4) {
            if textSize.isAccessibilitySize {
                Text(LinkedText.make(shown))
                    .font(.body)
                    .foregroundStyle(ink)
                    .tint(out ? .white : .accentColor)
                    .fixedSize(horizontal: false, vertical: true)
                meta.frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                Text("\(Text(LinkedText.make(shown)))\(Text("  "))\(metaText.foregroundStyle(.clear))")
                    .font(.body)
                    .foregroundStyle(ink)
                    .tint(out ? .white : .accentColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .overlay(alignment: .bottomTrailing) { meta.fixedSize().offset(y: 1) }
            }
            if folded {
                Button(tr("bubbleReadMore")) { onReadMore?() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(out ? .white : .accentColor)
                    .accessibilityIdentifier("bubble.readMore")
            }
        }
    }

    private var timeString: String { message.at.formatted(date: .omitted, time: .shortened) }

    /// The meta as one Text, for the reserved space (same font as `meta`). Its spaces do not break: at the largest
    /// text sizes a reserved "10:00 PM" split over two lines while the meta drawn over it stayed on one, over the words.
    private var metaText: Text {
        var s = message.editedAt != nil ? tr("msgEdited") + " " : ""
        s += timeString
        if out { s += "  \u{2007}\u{2007}\u{2007}" }
        let unbroken = s.replacingOccurrences(of: " ", with: "\u{00A0}")
            .replacingOccurrences(of: "\u{202F}", with: "\u{00A0}")
        return Text(unbroken).font(.caption2)
    }

    private var meta: some View {
        HStack(spacing: 3) {
            if message.editedAt != nil { Text(tr("msgEdited")) }
            Text(timeString)
            if out { DeliveryMark(delivery: message.delivery) }
        }
        .font(.caption2)
        .foregroundStyle(message.delivery == .failed ? Color.red : dim)
        .accessibilityElement(children: .combine)
    }

    private func quote(_ q: ReplyQuote) -> some View {
        Button {
            if q.found { onQuote?(q.id) }
        } label: {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 1.5).fill(out ? Color.white : Color.accentColor).frame(width: 3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(q.own ? tr("approvalsYou") : (q.author ?? ""))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(out ? Color.white : Color.accentColor)
                    Text(q.snippet.isEmpty ? tr("msgQuoteMissing") : q.snippet)
                        .font(.caption)
                        .lineLimit(2)
                        .foregroundStyle(dim)
                }
                Spacer(minLength: 0)
            }
            .padding(6)
            .background((out ? Color.white : Color.primary).opacity(0.1), in: .rect(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tr("msgReplyTo", ["name": q.own ? tr("approvalsYou") : (q.author ?? "")]))
    }
}

/// The reactions under a bubble: one pill per emoji, the owner's own tinted; a tap takes it back or adds it.
struct ReactionPills: View {
    let reactions: [Reaction]
    let outgoing: Bool
    var onTap: (String) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(reactions, id: \.emoji) { r in
                Button { onTap(r.emoji) } label: {
                    HStack(spacing: 2) {
                        Text(r.emoji)
                        if r.count > 1 { Text("\(r.count)").font(.caption.weight(.semibold)).monospacedDigit() }
                    }
                    .font(.callout)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(r.mine ? AnyShapeStyle(Color.accentColor.opacity(0.22)) : AnyShapeStyle(ChatPalette.incoming),
                                in: .capsule)
                    .overlay(Capsule().strokeBorder(Color(uiColor: .systemBackground), lineWidth: 2))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(r.mine ? tr("reactionPillMine", ["emoji": r.emoji])
                                    : tr("reactionPill", ["emoji": r.emoji, "count": r.count]))
                .transition(.scale(scale: 0.3).combined(with: .opacity))
            }
        }
        .padding(outgoing ? .trailing : .leading, 10)
    }
}

/// "typing…" as a bubble with three dots breathing in turn.
struct TypingBubble: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .fill(Color.secondary)
                    .frame(width: 8, height: 8)
                    .phaseAnimator([0.35, 1.0]) { dot, phase in
                        dot.opacity(phase).scaleEffect(reduceMotion ? 1 : 0.8 + 0.2 * phase)
                    } animation: { _ in
                        .easeInOut(duration: 0.5).delay(Double(i) * 0.16)
                    }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .padding(.leading, BubbleShape.tailRoom)
        .background(BubbleShape(outgoing: false, tail: true).fill(ChatPalette.incoming))
        .accessibilityElement()
        .accessibilityLabel(tr("chatTyping"))
        .accessibilityIdentifier("chat.typing")
    }
}

/// A live text while it is written (D-232): the text grows in place with a cursor; the final message takes this
/// row's place without a jump.
struct StreamBubble: View {
    let stream: LiveStream

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let agent = stream.viaAgent {
                Label(agent, systemImage: "sparkles").font(.caption2).foregroundStyle(.secondary)
            }
            Text("\(Text(stream.text))\(Text(stream.interrupted == nil ? " ▍" : "").foregroundStyle(Color.accentColor))")
                .font(.body)
                .foregroundStyle(stream.outgoing ? .white : .primary)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.interpolate)
            if let tool = stream.activity?.split(separator: ":").last, stream.interrupted == nil {
                Text(tr("streamActivityTool", ["tool": String(tool)])).font(.caption).foregroundStyle(.secondary)
            }
            if let why = stream.interrupted {
                Text(tr(why)).font(.caption.italic()).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .padding(stream.outgoing ? .trailing : .leading, BubbleShape.tailRoom)
        .background(BubbleShape(outgoing: stream.outgoing, tail: true)
            .fill(stream.outgoing ? ChatPalette.outgoing : ChatPalette.incoming))
        .accessibilityIdentifier("chat.stream")
    }
}

/// A day's first message: the date as plain grey text, no pill.
struct DateLine: View {
    let date: Date

    var body: some View {
        Text(Self.label(date))
            .font(.footnote.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.top, 14)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }

    static func label(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) || cal.isDateInYesterday(date) {
            let f = RelativeDateTimeFormatter()
            f.dateTimeStyle = .named
            f.unitsStyle = .full
            let s = f.localizedString(from: cal.dateComponents([.day], from: cal.startOfDay(for: .now),
                                                               to: cal.startOfDay(for: date)))
            return s.prefix(1).uppercased() + s.dropFirst()
        }
        if cal.isDate(date, equalTo: .now, toGranularity: .year) {
            return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }
}

/// A group's membership line, a receipt, a wake: plain grey text in the middle.
struct ServiceLine: View {
    let text: String
    var danger = false
    /// A wake line (`wake`, `sos`, `ok`): its icon before the words and its time after them (wake_line.dart).
    var wake: String? = nil
    var at: Date? = nil

    var body: some View {
        HStack(spacing: 6) {
            if let wake {
                Image(systemName: wake == "ok" ? "checkmark.circle" : (wake == "sos" ? "sos" : "alarm"))
                    .imageScale(.small)
                    .accessibilityHidden(true)
            }
            Text(text)
                .multilineTextAlignment(.center)
            if let at {
                Text(at.formatted(date: .omitted, time: .shortened))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.footnote.weight(danger ? .semibold : .regular))
        .foregroundStyle(danger ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}
