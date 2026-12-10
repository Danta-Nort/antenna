// SPDX-License-Identifier: AGPL-3.0-only
// The send review (PARITY 51, 57): what was picked, before it goes, drawn the way the best iOS messengers draw it. The
// media full-bleed on the plain system background; a round glass close button top left and a glass capsule
// "↑ <recipient>" top right (who it goes to); a floating glass toolbar over the bottom of the media (crop and rotate,
// Markup, add more, remove), never a full-width bar; below it the message capsule (the caption, which goes as the
// message after the media, T-29, with Original or Smaller inside it: the Settings choice by default, "Smaller" makes
// copies with MediaSmaller, D-159) and the round Send button beside it. The keyboard lifts only the capsule. Several
// items page sideways, with their thumbnails above the toolbar. Crop and rotate makes a new copy (the pick unchanged);
// Markup is Apple's, in Quick Look, on a copy (MarkupCopy, D-220). Send hands everything to MediaSender in order:
// photos together are one album at the contact's.

import ImageIO
import SwiftUI
import UIKit

struct SendReviewView: View {
    @State var items: [OutgoingItem]
    let chat: MediaChat
    /// Who it goes to, for the capsule at the top.
    var recipient: String? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.core) private var core
    @State private var current: UUID?
    @State private var caption = ""
    @State private var original = MediaSender.originalByDefault
    @State private var cropping: OutgoingItem?
    @State private var adding = false
    @State private var sending = false
    @State private var failure: String?
    @FocusState private var typing: Bool

    private var item: OutgoingItem? { items.first { $0.id == current } ?? items.first }
    private var hasMedia: Bool { items.contains { $0.kind != .file } }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            TabView(selection: $current) {
                ForEach(items) { it in
                    ReviewPage(item: it).tag(Optional(it.id))
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea(.container)
            .onTapGesture { typing = false }
            .accessibilityIdentifier("review-media")
        }
        .overlay(alignment: .top) { topBar }
        // The tools float over the bottom of the media and stay where they are when the keyboard comes up
        .overlay(alignment: .bottom) { tools.padding(.bottom, 76).ignoresSafeArea(.keyboard) }
        .safeAreaInset(edge: .bottom) { messageBar }
        .onAppear { current = items.first?.id }
        .fullScreenCover(item: $cropping) { it in
            CropView(item: it) { cropped in
                if let i = items.firstIndex(where: { $0.id == it.id }) {
                    items[i] = cropped
                    current = cropped.id
                }
            }
        }
        .sheet(isPresented: $adding) {
            LibraryPicker { paths in
                adding = false
                let more = paths.map { OutgoingItem(url: URL(fileURLWithPath: $0)) }
                items.append(contentsOf: more.prefix(max(0, MediaRules.albumMax - items.count)))
                if let first = more.first { current = first.id }
            }
            .ignoresSafeArea()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("send-review")
    }

    private var topBar: some View {
        HStack {
            Button {
                for it in items { OutgoingStaging.drop(it.url) }
                dismiss()
            } label: {
                Image(systemName: "xmark").font(.title3.weight(.medium)).frame(width: 48, height: 48)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(tr("commonCancel"))
            .accessibilityIdentifier("review-cancel")
            Spacer()
            if let recipient, !recipient.isEmpty {
                Label(recipient, systemImage: "arrow.up")
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 48)
                    .glassEffect(.regular, in: .capsule)
                    .accessibilityLabel(tr("shareSendTo") + " " + recipient)
                    .accessibilityIdentifier("review-recipient")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    /// The floating toolbar: one glass capsule of round tools, the thumbnails above it when there are several.
    private var tools: some View {
        VStack(spacing: 10) {
            if items.count > 1 { strip }
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 4) {
                    tool("crop.rotate", tr("reviewCrop"), id: "review-crop", enabled: item?.kind == .photo) {
                        cropping = item
                    }
                    tool("pencil.tip.crop.circle", tr("reviewMarkup"), id: "review-markup",
                         enabled: item.map { MarkupCopy.takes($0.url) } ?? false) {
                        if let item { markup(item) }
                    }
                    tool("plus.square.on.square", tr("composerPhotos"), id: "review-add",
                         enabled: items.count < MediaRules.albumMax) {
                        adding = true
                    }
                    tool("trash", tr("composerAttachmentRemove"), id: "review-remove", enabled: item != nil) {
                        if let item { remove(item) }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .glassEffect(.regular, in: .capsule)
            }
        }
    }

    private func tool(_ symbol: String, _ label: String, id: String, enabled: Bool, _ action: @escaping () -> Void)
        -> some View
    {
        Button(action: action) {
            Image(systemName: symbol).font(.title2).frame(width: 52, height: 48)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    /// The message capsule (caption and Original or Smaller) and the Send button.
    private var messageBar: some View {
        VStack(spacing: 6) {
            if let failure {
                Text(failure).font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("review-failure")
            }
            HStack(alignment: .bottom, spacing: 10) {
                HStack(alignment: .bottom, spacing: 4) {
                    TextField(tr("reviewCaptionHint"), text: $caption, axis: .vertical)
                        .lineLimit(1...5)
                        .focused($typing)
                        .padding(.vertical, 13)
                        .padding(.leading, 18)
                        .accessibilityIdentifier("review-caption")
                    if hasMedia {
                        Button {
                            original.toggle()
                        } label: {
                            Image(systemName: original ? "photo.badge.checkmark" : "arrow.down.right.and.arrow.up.left")
                                .font(.title3)
                                .frame(width: 44, height: 48)
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 4)
                        .accessibilityLabel(tr(original ? "phoneMediaOriginal" : "phoneMediaSmaller"))
                        .accessibilityHint(tr(original ? "composerOriginalOnHint" : "composerOriginalOffHint"))
                        .accessibilityIdentifier("review-original")
                    }
                }
                .glassEffect(.regular, in: .rect(cornerRadius: 25))
                Button {
                    send()
                } label: {
                    Group {
                        if sending {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "arrow.up").font(.title2.weight(.semibold))
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Color.accentColor, in: .circle)
                }
                .buttonStyle(.plain)
                .disabled(sending || items.isEmpty)
                .accessibilityLabel(tr("reviewSend"))
                .accessibilityIdentifier("review-send")
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    private var strip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(items) { it in
                    OwnThumb(url: it.url, video: it.kind == .video)
                        .frame(width: 44, height: 44)
                        .clipShape(.rect(cornerRadius: 8))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(it.id == item?.id ? Color.accentColor : .clear, lineWidth: 2)
                        }
                        .onTapGesture { withAnimation { current = it.id } }
                }
            }
            .padding(.horizontal, 16)
        }
        .frame(height: 48)
    }

    private func remove(_ it: OutgoingItem) {
        OutgoingStaging.drop(it.url)
        items.removeAll { $0.id == it.id }
        if items.isEmpty { dismiss() }
    }

    private func markup(_ it: OutgoingItem) {
        MediaShowUI.shared.preview(it.url, edit: true) { answer in
            guard case .success(.edited(let copy)) = answer, let i = items.firstIndex(where: { $0.id == it.id }) else {
                return
            }
            let next = OutgoingItem(url: copy, name: it.name)
            items[i] = next
            current = next.id
        }
    }

    private func send() {
        sending = true
        failure = nil
        let batch = items
        let text = caption
        Task {
            let r = await MediaSender.send(batch, caption: text, original: original, to: chat, core: core)
            sending = false
            if let e = r.failed.first {
                failure = tr("filesNotSent", ["reason": e.message])
            } else {
                dismiss()
            }
        }
    }
}

/// One item of the review: a photo or a video's first frame fitted; a file as its icon and name.
private struct ReviewPage: View {
    let item: OutgoingItem

    var body: some View {
        if item.kind == .file {
            VStack(spacing: 12) {
                Image(systemName: "doc.fill").font(.system(size: 64)).foregroundStyle(.secondary)
                Text(item.name).font(.headline).multilineTextAlignment(.center).padding(.horizontal, 32)
            }
        } else {
            OwnThumb(url: item.url, video: item.kind == .video, side: 2048, contentMode: .fit)
                .overlay {
                    if item.kind == .video {
                        Image(systemName: "play.fill").font(.largeTitle).frame(width: 72, height: 72)
                            .glassEffect(.regular, in: .circle)
                    }
                }
        }
    }
}

/// The owner's own photo or video, decoded in the app (MediaShow).
struct OwnThumb: View {
    let url: URL
    var video = false
    var side = 200
    var contentMode: ContentMode = .fill
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .task(id: url) {
            let url = self.url, video = self.video, side = self.side
            image = await MediaLoader.decodeOwn(url, max: side, video: video)
        }
    }
}

/// Crop and rotate a photo: a frame with corner handles over the picture, a quarter turn at a time. Done writes a new
/// JPEG copy (in the outgoing folder) of what is inside the frame; the picked file is unchanged.
struct CropView: View {
    let item: OutgoingItem
    let onDone: (OutgoingItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var turns = 0
    /// The crop in unit coordinates of the turned picture.
    @State private var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var start: CGRect?

    var body: some View {
        VStack {
            HStack {
                Button(tr("commonCancel")) { dismiss() }
                Spacer()
                Button {
                    turns = (turns + 1) % 4
                    crop = CGRect(x: 0, y: 0, width: 1, height: 1)
                } label: {
                    Image(systemName: "rotate.left")
                }
                .accessibilityLabel(tr("reviewCrop"))
                Spacer()
                Button(tr("commonSave")) { save() }.fontWeight(.semibold).accessibilityIdentifier("crop-done")
            }
            .padding()
            GeometryReader { geo in
                if let shown = turned {
                    let size = fit(CGSize(width: shown.width, height: shown.height), in: geo.size)
                    let box = CGRect(
                        x: (geo.size.width - size.width) / 2, y: (geo.size.height - size.height) / 2,
                        width: size.width, height: size.height)
                    ZStack(alignment: .topLeading) {
                        Image(decorative: shown, scale: 1).resizable().frame(width: size.width, height: size.height)
                            .position(x: box.midX, y: box.midY)
                        frameOverlay(box)
                    }
                }
            }
            .padding(24)
        }
        .background(.black)
        .preferredColorScheme(.dark)
        .task {
            let url = item.url
            image = await Task.detached { () -> CGImage? in
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(src, 0, MediaShow.thumbnailOptions(4096))
            }.value
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("crop-view")
    }

    private var turned: CGImage? {
        guard let image else { return nil }
        return turns == 0 ? image : Self.rotate(image, quarterTurnsLeft: turns)
    }

    private func fit(_ s: CGSize, in box: CGSize) -> CGSize {
        let k = min(box.width / s.width, box.height / s.height)
        return CGSize(width: s.width * k, height: s.height * k)
    }

    private func frameOverlay(_ box: CGRect) -> some View {
        let r = CGRect(
            x: box.minX + crop.minX * box.width, y: box.minY + crop.minY * box.height,
            width: crop.width * box.width, height: crop.height * box.height)
        return ZStack(alignment: .topLeading) {
            Rectangle().path(in: r).stroke(.white, lineWidth: 2)
            ForEach(0..<4, id: \.self) { corner in
                let p = CGPoint(x: corner % 2 == 0 ? r.minX : r.maxX, y: corner < 2 ? r.minY : r.maxY)
                Circle().fill(.white).frame(width: 22, height: 22)
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
                    .position(p)
                    .accessibilityIdentifier("crop-handle-\(corner)")
                    .gesture(
                        DragGesture()
                            .onChanged { v in
                                let s = start ?? crop
                                start = s
                                drag(corner, from: s, by: CGSize(width: v.translation.width / box.width, height: v.translation.height / box.height))
                            }
                            .onEnded { _ in start = nil }
                    )
            }
        }
    }

    private func drag(_ corner: Int, from s: CGRect, by d: CGSize) {
        var minX = s.minX, minY = s.minY, maxX = s.maxX, maxY = s.maxY
        if corner % 2 == 0 { minX = min(max(0, s.minX + d.width), maxX - 0.1) } else { maxX = max(min(1, s.maxX + d.width), minX + 0.1) }
        if corner < 2 { minY = min(max(0, s.minY + d.height), maxY - 0.1) } else { maxY = max(min(1, s.maxY + d.height), minY + 0.1) }
        crop = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private func save() {
        guard let shown = turned else { return }
        let w = CGFloat(shown.width), h = CGFloat(shown.height)
        let px = CGRect(x: crop.minX * w, y: crop.minY * h, width: crop.width * w, height: crop.height * h).integral
        guard let cut = shown.cropping(to: px), let data = UIImage(cgImage: cut).jpegData(compressionQuality: 0.92),
            let dir = try? OutgoingStaging.folder()
        else { return }
        let base = (item.name as NSString).deletingPathExtension
        let url = dir.appendingPathComponent("\(base).jpg")
        guard (try? data.write(to: url)) != nil else { return }
        onDone(OutgoingItem(url: url, name: url.lastPathComponent))
        dismiss()
    }

    /// [image] turned a quarter left [quarterTurnsLeft] times.
    static func rotate(_ image: CGImage, quarterTurnsLeft n: Int) -> CGImage? {
        let odd = n % 2 == 1
        let w = odd ? image.height : image.width, h = odd ? image.width : image.height
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2)
        ctx.rotate(by: CGFloat(n) * .pi / 2)
        ctx.draw(image, in: CGRect(x: -CGFloat(image.width) / 2, y: -CGFloat(image.height) / 2, width: CGFloat(image.width), height: CGFloat(image.height)))
        return ctx.makeImage()
    }
}
