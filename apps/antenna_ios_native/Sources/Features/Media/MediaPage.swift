// SPDX-License-Identifier: AGPL-3.0-only
// The media page of a contact or a group (PARITY 54): everything the chat holds, newest first, in three tabs as the
// contact card offers them: Media (photos and videos as a grid of square tiles; a tap opens the viewer over all of
// them), Files (their cards) and Voice (voice messages and circles). Pushed from the contact card or the chat's
// header: `MediaPage(contactID:)` or `MediaPage(groupID:)`.

import SwiftUI

struct MediaPage: View {
    @State private var store: MediaStore
    @State private var tab: Tab = .media
    @State private var opened: MediaFile?
    @Namespace private var zoom
    @Environment(\.core) private var core

    enum Tab: Hashable { case media, files, voice }

    init(contactID: String, trusted: Bool = false) {
        _store = State(initialValue: MediaStore(chat: .contact(contactID), trusted: trusted))
    }

    init(groupID: String, trusted: Bool = false) {
        _store = State(initialValue: MediaStore(chat: .group(groupID), trusted: trusted))
    }

    private var all: [MediaFile] { store.newestFirst }
    private var media: [MediaFile] {
        all.filter {
            if case .photo = MediaItem.of($0) { return true }
            if case .video = MediaItem.of($0) { return true }
            return false
        }
    }
    private var documents: [MediaFile] { all.filter { if case .file = MediaItem.of($0) { return true }; return false } }
    private var voices: [MediaFile] {
        all.filter {
            switch MediaItem.of($0) {
            case .voice, .circle: return true
            default: return false
            }
        }
    }

    var body: some View {
        ScrollView {
            switch tab {
            case .media: grid
            case .files: list(documents)
            case .voice: list(voices)
            }
        }
        .overlay {
            if store.loaded && current.isEmpty {
                ContentUnavailableView(tr("mediaEmpty"), systemImage: "photo.on.rectangle")
            }
        }
        .safeAreaInset(edge: .top) {
            Picker("", selection: $tab) {
                Text(tr("cardTabMedia")).tag(Tab.media)
                Text(tr("cardTabFiles")).tag(Tab.files)
                Text(tr("cardTabVoice")).tag(Tab.voice)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .accessibilityIdentifier("media-page-tabs")
        }
        .navigationTitle(tr("cardAllMedia"))
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $opened) { f in
            PhotoViewer(files: media, start: f.id)
                .navigationTransition(.zoom(sourceID: f.id, in: zoom))
        }
        .task {
            await store.load(core: core)
            store.listen(core: core)
        }
        .onDisappear { store.stop() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("media-page")
    }

    private var current: [MediaFile] {
        switch tab {
        case .media: return media
        case .files: return documents
        case .voice: return voices
        }
    }

    private var grid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
            ForEach(media) { f in
                Button {
                    opened = f
                } label: {
                    Color.clear
                        .aspectRatio(1, contentMode: .fit)
                        .overlay { MediaPicture(file: f, points: 140) }
                        .clipped()
                        .overlay(alignment: .bottomTrailing) {
                            if f.mediaClass == .video, let ms = f.durationMs {
                                Text(MediaRules.durationText(ms: ms))
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(4)
                                    .shadow(radius: 2)
                            }
                        }
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .matchedTransitionSource(id: f.id, in: zoom)
                .accessibilityLabel(tr(f.mediaClass == .video ? "notifyVideo" : "notifyPhoto"))
                .accessibilityIdentifier("media-page-tile-\(f.id)")
            }
        }
    }

    private func list(_ files: [MediaFile]) -> some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(files) { f in
                MediaBubbleContent(item: MediaItem.of(f))
            }
        }
        .padding(16)
    }
}
