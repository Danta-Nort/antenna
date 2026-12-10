// SPDX-License-Identifier: AGPL-3.0-only
// The media of one chat on its own (`-screen media`): every bubble kind over the fake core's fixtures, the "+" flow,
// the voice recorder, the circle recorder and the media page, for the UI tests and screenshots of this area until the
// conversation screen hosts them (it renders every non-text message through `MediaBubbleContent`).

import SwiftUI

struct MediaLab: View {
    var contact = "anna"
    @State private var store: MediaStore
    @State private var attaching = false
    @State private var circle = false
    @State private var review: [OutgoingItem]?
    @Environment(\.core) private var core

    /// The fixtures' group (Fixtures/group_list.json).
    static let group = "9a"

    /// An own computer at trust level 5, as `contacts` lists it.
    static var ownComputer: FilePrefsContact? {
        guard let url = MediaPaths.fixtures?.appendingPathComponent("media/own-computer.json"),
            let data = try? Data(contentsOf: url)
        else { return nil }
        return try? JSONDecoder.core.decode(FilePrefsContact.self, from: data)
    }

    init(contact: String = "anna") {
        self.contact = contact
        _store = State(initialValue: MediaStore(chat: .contact(contact), trusted: true))
    }

    private var items: [MediaItem] {
        MediaItem.grouping(store.files.values.sorted { $0.createdMs < $1.createdMs })
    }

    private var gallery: [MediaFile] {
        items.flatMap { item -> [MediaFile] in
            switch item {
            case .photo, .album, .video: return item.files
            default: return []
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(items) { item in
                        MediaBubbleContent(item: item, gallery: gallery, time: "9:41")
                            .frame(maxWidth: .infinity, alignment: item.outgoing ? .trailing : .leading)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .defaultScrollAnchor(.top)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("media-lab")
            .navigationTitle(contact.capitalized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    // The fixtures' group "Contract team": its conversation (Jordan's three photos are one album) and
                    // its media page
                    NavigationLink {
                        ConversationView(conversation: .group(
                            id: Self.group, name: "Contract team", picture: Picture(drawn: nil, initials: "CT")))
                    } label: {
                        Image(systemName: "person.3")
                    }
                    .accessibilityLabel("Contract team")
                    .accessibilityIdentifier("lab-group-chat")
                    NavigationLink {
                        MediaPage(groupID: Self.group)
                    } label: {
                        Image(systemName: "rectangle.stack")
                    }
                    .accessibilityLabel(tr("cardAllMedia"))
                    .accessibilityIdentifier("lab-group-media")
                    // An own computer's file settings (Fixtures/media/own-computer.json, trust level 5)
                    NavigationLink {
                        List { if let c = Self.ownComputer { FilePrefsSection(contact: c) } }
                            .navigationTitle(Self.ownComputer?.label ?? "")
                    } label: {
                        Image(systemName: "desktopcomputer")
                    }
                    .accessibilityLabel(tr("cardFilesTitle"))
                    .accessibilityIdentifier("lab-file-prefs")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        MediaPage(contactID: contact, trusted: true)
                    } label: {
                        Image(systemName: "photo.on.rectangle.angled")
                    }
                    .accessibilityLabel(tr("chatMenuMedia"))
                    .accessibilityIdentifier("lab-media-page")
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 12) {
                    Button {
                        attaching = true
                    } label: {
                        Image(systemName: "plus").font(.title3.weight(.medium)).frame(width: 44, height: 44)
                    }
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel(tr("phoneComposerAttach"))
                    .accessibilityIdentifier("lab-attach")
                    Spacer()
                    Button {
                        circle = true
                    } label: {
                        Image(systemName: "video.circle").font(.title2).frame(width: 44, height: 44)
                    }
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel(tr("composerVideoNote"))
                    .accessibilityIdentifier("lab-circle")
                    VoiceRecorderButton(chat: .contact(contact))
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
            }
            .mediaAttach(isPresented: $attaching, chat: .contact(contact), recipient: contact.capitalized)
            .background {
                Color.clear.fullScreenCover(isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } })) {
                    SendReviewView(items: review ?? [], chat: .contact(contact), recipient: contact.capitalized)
                }
            }
            .background {
                Color.clear.fullScreenCover(isPresented: $circle) { CircleRecorder(chat: .contact(contact)) }
            }
            .task {
                await store.load(core: core)
                store.listen(core: core)
                // `-mediaReview`: the send review over two of the fixtures' photos (staged copies, as a pick makes)
                if ProcessInfo.processInfo.arguments.contains("-mediaReview"), let base = MediaPaths.fixtures {
                    review = ["beach.jpg", "forest.jpg"].compactMap {
                        try? OutgoingStaging.stage(base.appendingPathComponent("media/\($0)"))
                    }.map { OutgoingItem(url: $0) }
                }
            }
        }
    }
}
