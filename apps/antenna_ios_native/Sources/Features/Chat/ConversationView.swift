// SPDX-License-Identifier: AGPL-3.0-only
// One conversation, as a messenger on iOS 26 draws it: the messages scroll edge to edge under a Liquid Glass header
// (back as its own circle, the picture with the name and a status line, the call buttons) and under the floating
// composer; the chat opens at the newest message, rides the keyboard frame by frame and lets it be swiped away.
//
// The list is a SwiftUI `ScrollView` + `LazyVStack` with a `ScrollPosition`:
// - it opens at the newest message (`defaultScrollAnchor(.bottom)` for the initial offset); a short chat starts at the
//   top below the glass header, the contact card first, as Signal shows it (never under the header);
// - while the person rests at the bottom, size changes (the keyboard, the composer growing, a new message) keep the
//   bottom in place (`defaultScrollAnchor(.bottom, for: .sizeChanges)`); while they read history the anchor is off,
//   and so while a finger or a fling moves the list, so nothing yanks them down; a "jump to new" button counts what came;
// - older messages are added above without animation and the scroll target view keeps its place (the scroll
//   position follows view identity, `scrollTargetLayout`), and the newest `window` of messages is drawn first;
// - every motion is a transform on one row (inflate on send and receive, the dissolve on delete), so a frame never
//   lays out the whole list.
// Calls, the attach sheet and opening the contact belong to other areas: closures, or notifications when the shell
// passes none.

import SwiftUI
import UIKit

extension Notification.Name {
    /// `object`: the `Conversation`; `userInfo["video"]`: Bool. Posted when no `onCall` closure is given.
    static let chatStartCall = Notification.Name("antenna.chat.startCall")
    /// `object`: the `Conversation`. Posted when no `onAttach` closure is given.
    static let chatAttach = Notification.Name("antenna.chat.attach")
    /// `object`: the `Conversation`, `userInfo["kind"]`: `camera` or `voice`.
    static let chatCapture = Notification.Name("antenna.chat.capture")
    /// `object`: the `Conversation`. The contact (or group) screen.
    static let chatOpenProfile = Notification.Name("antenna.chat.openProfile")
}

struct ConversationView: View {
    let conversation: Conversation
    var focusOnAppear = false
    var onAttach: (() -> Void)?
    var onCall: ((_ video: Bool) -> Void)?

    @Environment(\.core) private var core
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    @State private var model: ConversationModel
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var pinned = true
    /// The person's finger (or a fling) moves the list: no anchor may pull it back meanwhile.
    @State private var scrolling = false
    @State private var lastRowVisible = true
    @State private var userMoved = false
    @State private var nearEnd = true
    @State private var unseen = 0
    @State private var draft: String
    /// The draft that stood in the composer when the owner started editing a message; it comes back after the edit.
    @State private var draftBeforeEdit: String?
    /// The rows on screen now, newest last (a plain box: written while scrolling, it redraws nothing).
    @State private var visible = VisibleRows()
    @State private var showSecurity = false
    @FocusState private var composing: Bool
    /// The Send button's and the composer's frames, read when a sent row is inserted. Plain boxes: they move with
    /// every frame of the keyboard, and as state they redrew the whole screen (and re-diffed the list) on each.
    @State private var sendFrame = FrameBox()
    @State private var composerFrame = FrameBox()
    @State private var width: CGFloat = 390
    @State private var menu: MenuState?
    @State private var menuFrame: CGRect = .zero
    @State private var hiddenIDs: Set<String> = []
    @State private var dust = DustField()
    /// The contacts area's book: drawn pictures and the core's photos for the header, the card and group authors.
    @State private var book = ContactsBook()
    @State private var reveal = TimeReveal()
    @State private var probe = FrameProbe()
    @State private var actions = ChatActions()
    @State private var sentTick = 0
    @State private var menuTick = 0
    @State private var deleting: ChatMessage?
    @State private var forwarding: ChatMessage?
    @State private var selection: Set<String>?
    @State private var media: MediaStore
    @State private var attaching = false
    @State private var capturing = false

    /// The contact's agent this chat is with (a chat with one of their agents); nil: the person chat, or a group.
    let agent: String?

    init(conversation: Conversation, agent: String? = nil, focusOnAppear: Bool = false, onAttach: (() -> Void)? = nil,
         onCall: ((Bool) -> Void)? = nil) {
        self.conversation = conversation
        self.agent = agent
        self.focusOnAppear = focusOnAppear
        self.onAttach = onAttach
        self.onCall = onCall
        _model = State(wrappedValue: ConversationModel(conversation: conversation, agent: agent))
        _media = State(wrappedValue: MediaStore(chat: Self.mediaChat(conversation)))
        // The drafts are the person chats' and the groups' (ChatDrafts keys them by conversation): an agent's chat
        // keeps none, so nothing typed there can turn up in the person chat
        _draft = State(initialValue: agent == nil ? ChatDrafts.shared.text(for: conversation) : "")
    }

    /// Where the media of [c] goes: a contact by its link ID (`share_file` takes it), or a group.
    static func mediaChat(_ c: Conversation) -> MediaChat {
        switch c {
        case .contact(let id, _, _): return .contact(id)
        case .group(let id, _, _): return .group(id)
        }
    }

    /// For the shell before it opens a chat from a notification: reads the history into the cache (bounded by
    /// `timeout`), so the chat's first frame already shows the notified messages.
    static func prepare(core: any CoreCalling, conversation: Conversation, timeout: Duration = .milliseconds(250)) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await ConversationModel.prefetch(core: core, conversation: conversation) }
            group.addTask { try? await Task.sleep(for: timeout) }
            await group.next()
            group.cancelAll()
        }
    }

    /// The screen's conversation, its model's and its media's are one (ConversationGuard). Each screen is keyed by its
    /// conversation (`.id`), so this holds by construction; if it ever does not, nothing of the other chat is drawn and
    /// there is no composer to send with.
    private var consistent: Bool {
        model.conversation.id == conversation.id && model.agent == agent && media.chat == Self.mediaChat(conversation)
    }

    var body: some View {
        if consistent {
            screen
        } else {
            Color.clear
                .accessibilityIdentifier("chat.guard")
                .onAppear {
                    ConversationGuard.report("screen \(conversation.id.prefix(8)) held the model of \(model.conversation.id.prefix(8))")
                }
        }
    }

    private var screen: some View {
        ZStack {
            list
            if let menu {
                MessageMenu(state: menu, canEdit: canEdit(menu.message), canReact: !conversation.isGroup && !menu.message.deleted,
                            onReact: { model.react(menu.message, emoji: $0) },
                            onAction: { perform($0, on: menu.message) },
                            onDismiss: closeMenu)
                    .transition(.opacity)
                    .zIndex(2)
            }
            DustLayer(field: dust)
                .ignoresSafeArea()
                .zIndex(3)
            if FrameProbe.enabled {
                FrameProbeLabel(probe: probe)
                    .font(.caption2)
                    .opacity(0.02)
                    .allowsHitTesting(false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .accessibilityIdentifier("chat.frameProbe")
            }
        }
        .overlay(alignment: .top) { notice }
        .safeAreaBar(edge: .top) {
            if let r = model.restoreRequest, menu == nil {
                RestoreCard(name: conversation.name, request: r, busy: model.answeringRestore) { allow in
                    Task { await model.answerRestore(allow: allow) }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .safeAreaBar(edge: .bottom) {
            bottomBar
                .opacity(menu == nil ? 1 : 0)
                .allowsHitTesting(menu == nil)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { header }
        .toolbar(.hidden, for: .tabBar)
        .environment(reveal)
        .environment(\.chatActions, actions)
        .environment(\.bubbleMaxWidth, max(240, width * 0.78))
        .sensoryFeedback(.impact(weight: .light), trigger: sentTick)
        .sensoryFeedback(.impact(weight: .medium), trigger: menuTick)
        .confirmationDialog(tr("msgDeleteOne"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { m in
            Button(tr("msgDeleteForMe"), role: .destructive) { performDelete(m, everyone: false) }
                .accessibilityIdentifier("delete.forMe")
            if m.outgoing && !m.deleted && Date.now.timeIntervalSince(m.at) < 86_400 {
                Button(tr("msgDeleteForEveryone"), role: .destructive) { performDelete(m, everyone: true) }
                    .accessibilityIdentifier("delete.everyone")
            }
            Button(tr("commonCancel"), role: .cancel) {}
        }
        .sheet(item: Binding(get: { forwarding.map { ForwardItem(message: $0) } }, set: { if $0 == nil { forwarding = nil } })) {
            ForwardSheet(model: model, message: $0.message)
                .presentationDetents([.medium, .large])
        }
        .task {
            wire()
            model.reduceMotion = reduceMotion
            probe.start()
            await model.start(core: core)
            restorePosition()
        }
        .task { await model.listen(core: core) }
        .task {
            await book.load(core)
            await book.follow(core)
        }
        .environment(book)
        .task {
            await media.load(core: core)
            media.listen(core: core)
        }
        .environment(\.mediaStore, media)
        .mediaAttach(isPresented: $attaching, camera: $capturing, chat: Self.mediaChat(conversation),
                     recipient: conversation.name)
        .task {
            guard focusOnAppear, !ProcessInfo.processInfo.arguments.contains("-chatNoFocus") else { return }
            try? await Task.sleep(for: .milliseconds(600))
            composing = true
        }
        .onDisappear {
            probe.stop()
            keepPosition()
            ChatDrafts.shared.flush()
        }
        .onChange(of: scenePhase) { _, phase in if phase == .active && pinned { model.markRead() } }
        .onChange(of: reduceMotion) { _, v in model.reduceMotion = v }
        .onChange(of: draft) { _, v in
            model.draftChanged(v)
            // The text of a message being edited is not a draft.
            if model.editing == nil, agent == nil { ChatDrafts.shared.set(v, for: conversation) }
        }
        .sheet(isPresented: $showSecurity) {
            if let c = model.contact {
                SecureDetailsSheet(contact: c) {
                    NotificationCenter.default.post(name: .chatOpenProfile, object: conversation)
                }
                .presentationDetents([.medium, .large])
            }
        }
        .onChange(of: composing) { _, on in if on { settleAtBottom() } }
    }

    // MARK: The list

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if model.canLoadOlder {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .task(id: model.rows.first?.id) { await model.loadOlder() }
                }
                ForEach(model.rows) { row in
                    rowView(row)
                        .transition(transition(for: row))
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
            .modifier(RevealShift())
        }
        .scrollPosition($position, anchor: .bottom)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        // Content that scrolls under the glass header and the composer fades and blurs there (Messages, Signal).
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        .defaultScrollAnchor(pinned && !scrolling ? .bottom : nil, for: .sizeChanges)
        .onScrollPhaseChange { _, phase in
            scrolling = phase.isScrolling
            // The person's finger has moved the list since it was last at the bottom.
            if phase == .interacting { userMoved = true }
            if phase == .idle && (lastRowVisible || nearEnd) { userMoved = false }
            updatePinned()
        }
        .scrollDismissesKeyboard(.interactively)
        // "At the bottom" is: the last row is on screen (no inset arithmetic, so the keyboard and the composer
        // cannot make the bottom look far away; a short chat is always at the bottom).
        // "At the bottom" is either signal: the last row is on screen, or the offset is within 72 pt of the end
        // (or everything fits). Two signals, because each alone misreads one case (insets with the keyboard up, a
        // row that is appended before it is laid out).
        .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.95) { ids in visible.whole = ids }
        .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.05) { ids in
            visible.ids = ids
            lastRowVisible = model.rows.last.map { ids.contains($0.id) } ?? true
            updatePinned()
        }
        .onScrollGeometryChange(for: Bool.self) { g in
            let visibleHeight = g.containerSize.height - g.contentInsets.top - g.contentInsets.bottom
            return g.contentSize.height <= visibleHeight + 1
                || g.contentOffset.y + g.containerSize.height - g.contentInsets.bottom >= g.contentSize.height - 72
        } action: { _, near in
            nearEnd = near
            updatePinned()
        }
        // The keyboard (and the reply banner) raise the bottom inset in the keyboard's own animation; a ScrollView
        // keeps its offset, so the newest messages slid under the keyboard until something else moved the list
        // (run 18 send recording). Resting at the bottom, the list goes up with every step of the inset.
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentInsets.bottom }) { old, new in
            guard pinned, !scrolling, abs(new - old) > 0.5 else { return }
            position.scrollTo(edge: .bottom)
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        .accessibilityIdentifier("chat.list")
        .overlay(alignment: .bottomTrailing) { jumpButton }
        .opacity(model.loaded ? 1 : 0)
    }

    @ViewBuilder
    private func rowView(_ row: ChatRow) -> some View {
        switch row.kind {
        case .card:
            ContactCard(conversation: conversation, verified: model.verified, username: model.username,
                        groupsInCommon: model.groupsInCommon, memberCount: model.memberCount) {
                NotificationCenter.default.post(name: .chatOpenProfile, object: conversation)
            }
        case .date(let d):
            DateLine(date: d)
        case .message(let m, let pos, let showAuthor):
            let r = MessageRow(message: m, position: pos, showAuthor: showAuthor, hidden: hiddenIDs.contains(m.id))
                .equatable()
            if let selection {
                Button {
                    var s = selection
                    if s.contains(m.id) { s.remove(m.id) } else { s.insert(m.id) }
                    self.selection = s
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: selection.contains(m.id) ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(selection.contains(m.id) ? Color.accentColor : Color.secondary)
                        r.allowsHitTesting(false)
                    }
                    // The whole row chooses the message: the bubble takes no touches here, and a plain button's
                    // transparent space takes none either (run 18, 19: only the small circle answered a tap).
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tr("msgSelectCircle"))
            } else {
                r
            }
        case .service(let m):
            ServiceLine(text: m.serviceText(contact: conversation.name, answersSOS: answersSOS(m)),
                        danger: m.wake?.kind == "sos", wake: m.wake?.kind, at: m.wake == nil ? nil : m.at)
                .accessibilityIdentifier("service.\(m.id)")
        case .typing:
            TypingBubble()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
        case .stream(let s):
            StreamBubble(stream: s)
                .frame(maxWidth: max(240, width * 0.78), alignment: s.outgoing ? .trailing : .leading)
                .frame(maxWidth: .infinity, alignment: s.outgoing ? .trailing : .leading)
                .padding(.top, 6)
        case .newMessages:
            ServiceLine(text: tr("chatNewMessagesLine"))
        }
    }

    private func answersSOS(_ m: ChatMessage) -> Bool {
        guard m.wake?.kind == "ok", let ref = m.wake?.reference else { return false }
        return model.messages.contains { $0.id == ref && $0.wake?.kind == "sos" }
    }

    private func transition(for row: ChatRow) -> AnyTransition {
        if reduceMotion { return .opacity }
        switch model.appearance(of: row.id) {
        case .still: return .opacity
        case .settled: return .settled
        case .received:
            if case .message(let m, _, _) = row.kind { return .received(outgoing: m.outgoing) }
            if case .stream(let s) = row.kind { return .received(outgoing: s.outgoing) }
            return .received(outgoing: false)
        case .sent:
            // From the Send button to the bubble's bottom-trailing corner, just above the composer.
            let send = sendFrame.rect
            let corner = CGPoint(x: width - 8, y: composerFrame.rect.minY - 8)
            let from = send == .zero ? CGSize(width: -14, height: 30)
                : CGSize(width: send.midX - corner.x, height: send.midY - corner.y)
            return .sent(from: from)
        }
    }

    @ViewBuilder
    private var jumpButton: some View {
        if !pinned && model.loaded {
            Button {
                withAnimation(.spring(response: 0.45, dampingFraction: 0.9)) { position.scrollTo(edge: .bottom) }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .overlay(alignment: .topTrailing) {
                        if unseen > 0 {
                            Text("\(unseen)")
                                .font(.caption2.weight(.bold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor, in: .capsule)
                                .offset(x: 4, y: -4)
                        }
                    }
            }
            .buttonStyle(.plain)
            .padding(.trailing, 14)
            .padding(.bottom, 10)
            .transition(.scale(scale: 0.5).combined(with: .opacity))
            .accessibilityLabel(tr("chatJumpToLatest", ["count": unseen]))
            .accessibilityIdentifier("chat.jump")
        }
    }

    // MARK: Header

    /// A history problem is the only security word the header says (it blocks sending and needs the owner).
    private var warning: SecureState? {
        guard let s = model.secure, s.isWarning else { return nil }
        return s
    }

    private var status: String? {
        if let warning { return warning.word }
        if model.typing { return tr("chatTyping") }
        if conversation.isGroup { return model.memberCount.map { tr("groupMembersCount", ["count": $0]) } }
        if model.online == true { return tr("commonOnline") }
        return nil
    }

    @ToolbarContentBuilder
    private var header: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                // With a warning in the line, the tap opens what it rests on (the Flutter phone's indicator).
                if warning != nil { showSecurity = true } else {
                    NotificationCenter.default.post(name: .chatOpenProfile, object: conversation)
                }
            } label: {
                HStack(spacing: 8) {
                    ConversationPicture(conversation: conversation, size: 34)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(conversation.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let status {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(warning?.color ?? (model.typing ? Color.accentColor : Color.secondary))
                                .lineLimit(1)
                                .contentTransition(.opacity)
                                .accessibilityIdentifier("header.status")
                        }
                    }
                    .animation(.easeInOut(duration: 0.2), value: status)
                }
                .padding(.trailing, 6)
                .fixedSize()
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("header.title")
        }
        // A call goes to the person whose chat is open; an agent's chat has none
        if !conversation.isGroup && agent == nil {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { call(video: true) } label: { Image(systemName: "video") }
                    .accessibilityLabel(tr("callVideo"))
                    .accessibilityIdentifier("header.video")
                Button { call(video: false) } label: { Image(systemName: "phone") }
                    .accessibilityLabel(tr("callVoice"))
                    .accessibilityIdentifier("header.voice")
            }
        }
    }

    private func call(video: Bool) {
        if let onCall { onCall(video) } else {
            NotificationCenter.default.post(name: .chatStartCall, object: conversation, userInfo: ["video": video])
        }
    }

    // MARK: Bottom

    @ViewBuilder
    private var bottomBar: some View {
        if model.blocked && selection == nil {
            BlockedLine(busy: model.unblocking) { Task { await model.unblock() } }
                .transition(.opacity)
        } else if let selection {
            HStack {
                Button(tr("commonCancel")) { withAnimation { self.selection = nil } }
                Spacer()
                Text(tr("msgSelectedCount", ["count": selection.count])).font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    let texts = model.messages.filter { selection.contains($0.id) && $0.isText }.map(\.text)
                    UIPasteboard.general.string = texts.joined(separator: "\n\n")
                    withAnimation { self.selection = nil }
                } label: { Image(systemName: "doc.on.doc") }
                    .accessibilityLabel(tr("msgActionCopy"))
                    .disabled(selection.isEmpty)
                Button(role: .destructive) { deleteSelected(selection) } label: { Image(systemName: "trash") }
                    .accessibilityLabel(tr("msgActionDelete"))
                    .accessibilityIdentifier("select.delete")
                    .disabled(selection.isEmpty)
                    .padding(.leading, 18)
            }
            .padding(.horizontal, 20)
            .frame(height: 52)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        } else {
            Composer(draft: $draft, focused: $composing, replyingTo: model.replyingTo, editing: model.editing,
                     replyName: model.replyingTo.map { $0.outgoing ? tr("approvalsYou") : ($0.authorName ?? conversation.name) } ?? "",
                     sendFrame: sendFrame,
                     onSend: send,
                     onAttach: {
                         if let onAttach { onAttach() } else { attaching = true }
                     },
                     onCamera: { capturing = true },
                     onMic: { NotificationCenter.default.post(name: .chatCapture, object: conversation, userInfo: ["kind": "voice"]) },
                     voiceChat: agent == nil ? Self.mediaChat(conversation) : nil,
                     media: agent == nil,
                     onCancelMode: {
                         withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                             let wasEditing = model.editing != nil
                             model.editing = nil
                             model.replyingTo = nil
                             if wasEditing { draft = draftBeforeEdit ?? ""; draftBeforeEdit = nil }
                         }
                     })
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { composerFrame.rect = $0 }
                .animation(.spring(response: 0.3, dampingFraction: 0.85), value: model.replyingTo?.id)
                .animation(.spring(response: 0.3, dampingFraction: 0.85), value: model.editing?.id)
        }
    }

    @ViewBuilder
    private var notice: some View {
        if let key = model.notice {
            Text(tr(key))
                .font(.subheadline)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: key) {
                    try? await Task.sleep(for: .seconds(2.5))
                    withAnimation { model.notice = nil }
                }
                .accessibilityIdentifier("chat.notice")
        }
    }

    // MARK: Actions

    private func send() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let wasEditing = model.editing != nil
        sentTick += 1
        ChatSound.sent()
        model.send(text)
        // After an edit, the draft that waited comes back; after a send the composer is empty.
        draft = wasEditing ? (draftBeforeEdit ?? "") : ""
        draftBeforeEdit = nil
    }

    private func wire() {
        actions.openMenu = { m, pos, showAuthor, frame in
            guard selection == nil else { return }
            menuTick += 1
            menuFrame = frame
            withAnimation(.easeOut(duration: 0.15)) {
                menu = MenuState(message: m, position: pos, showAuthor: showAuthor, frame: frame)
                hiddenIDs.insert(m.id)
            }
        }
        actions.reply = { m in
            guard !m.deleted else { return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                model.editing = nil
                model.replyingTo = m
            }
            composing = true
            settleAtBottom()
        }
        actions.react = { m, e in model.react(m, emoji: e) }
        actions.retry = { m in model.retry(m) }
        actions.jump = { id in
            let rowID = model.rows.first(where: {
                if case .message(let m, _, _) = $0.kind { return m.id == id }
                return false
            })?.id
            if let rowID {
                withAnimation(.spring(response: 0.45, dampingFraction: 0.9)) { position.scrollTo(id: rowID, anchor: .center) }
            } else {
                model.notice = "msgQuoteMissing"
            }
        }
        model.onAppended = { outgoing, newMessage in
            if pinned || outgoing { followNewest() } else if newMessage { unseen += 1 }
            // The owner's own message always shows the end, wherever they were and whatever the keyboard did to a
            // short chat (run 18: a group's sent row stayed under the keyboard): once laid out, the edge itself.
            if outgoing && newMessage {
                Task {
                    try? await Task.sleep(for: .milliseconds(90))
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { position.scrollTo(edge: .bottom) }
                }
            }
        }
    }

    /// Resting at the bottom (or after the owner's own message), the new last row comes into view, in the insert's own
    /// spring. By the row's identity, not the content's edge: the edge was measured before the row was laid out and
    /// the scroll stopped short of it (run 13), and the size-change anchor alone left a sent row under the composer
    /// (run 17). The row's ID resolves when the list lays it out, in the same transaction.
    private func followNewest() {
        guard let id = model.rows.last?.id else { return }
        position.scrollTo(id: id, anchor: .bottom)
    }

    /// Where the person reads, kept when the chat closes: the row at the bottom of the screen, or the end.
    private func keepPosition() {
        guard model.loaded else { return }
        let shown = Set(visible.ids)
        let anchor = model.rows.last(where: { shown.contains($0.id) })?.id
        ChatReading.positions[ChatDrafts.key(conversation)] = ReadingPosition(atEnd: pinned, anchorID: anchor)
    }

    /// At the opening: the "New messages" line at the top of the screen when there is one (the first new message
    /// under it; when they all fit, the list rests at the end anyway), else the place where the person left the chat.
    private func restorePosition() {
        let target: (id: String, anchor: UnitPoint)?
        if model.newLineBefore != nil, model.rows.contains(where: { $0.id == "new-line" }) {
            target = ("new-line", .top)
        } else if let p = ChatReading.positions[ChatDrafts.key(conversation)], !p.atEnd, let id = p.anchorID,
                  model.rows.contains(where: { $0.id == id }) {
            target = (id, .bottom)
        } else {
            target = nil
        }
        guard let target else { return }
        // Like the person's own scroll: the list is no longer pinned to the end (it pins again if the end is in view).
        // Unpinned before the scroll: with the bottom anchor on, the rows laid out after the jump (their real heights
        // instead of estimates) kept the end in place and pushed the line down to the bottom (run 18 and 19: 679 pt).
        userMoved = true
        pinned = false
        position.scrollTo(id: target.id, anchor: target.anchor)
        // The list keeps its scroll position by a row at the BOTTOM (`.scrollPosition(_:anchor: .bottom)`): a jump
        // to the line's top was undone at the next layout, which put the remembered row, the line, back at the
        // bottom (runs 18–22: 679–687 pt). Once the jump has landed, the row now at the bottom becomes the remembered
        // one, with the list's own anchor, so later layouts keep the line where it is.
        if target.anchor != .bottom {
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                // The lowest row wholly on screen: re-anchoring on a cut row would shift the line under the header.
                let shown = Set(visible.whole)
                if let bottom = model.rows.last(where: { shown.contains($0.id) })?.id {
                    position.scrollTo(id: bottom, anchor: .bottom)
                }
            }
        }
    }

    /// Only the person's own scroll unpins the list: the keyboard and the composer change what is visible without
    /// moving it away from the newest message, and must not count as reading history.
    private func updatePinned() {
        let near = lastRowVisible || nearEnd
        if near {
            guard !pinned else { return }
            pinned = true
            unseen = 0
            model.markRead()
        } else if pinned && userMoved {
            pinned = false
        }
    }

    /// After the keyboard and the reply or edit banner have come up (they change the bottom inset in two steps, while
    /// the menu was closing), put a list that rests at the bottom exactly at the bottom again: without this the offset
    /// kept both shifts and overshot the end, so the list showed nothing above the composer.
    private func settleAtBottom() {
        guard pinned else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(380))
            withAnimation(.easeOut(duration: 0.2)) { position.scrollTo(edge: .bottom) }
        }
    }

    private func canEdit(_ m: ChatMessage) -> Bool {
        m.outgoing && m.isText && !m.deleted && !m.id.hasPrefix("local-") && Date.now.timeIntervalSince(m.at) < 86_400
    }

    private func closeMenu() {
        let id = menu?.message.id
        withAnimation(.easeOut(duration: 0.18)) { menu = nil }
        if let id {
            Task {
                try? await Task.sleep(for: .milliseconds(160))
                if deletingID != id { hiddenIDs.remove(id) }
            }
        }
    }

    @State private var deletingID: String?

    private func perform(_ action: MenuAction, on m: ChatMessage) {
        switch action {
        case .reply: actions.reply(m)
        case .copy: UIPasteboard.general.string = m.text
        case .forward: forwarding = m
        case .edit:
            model.replyingTo = nil
            if model.editing == nil { draftBeforeEdit = draft }
            model.editing = m
            draft = m.text
            composing = true
            settleAtBottom()
        case .select: withAnimation { selection = [m.id] }
        case .deleteMessage:
            deletingID = m.id
            deleting = m
        }
        closeMenu()
    }

    /// Delete: the core first (it answers from its own database), then the bubble dissolves where it was and the
    /// neighbours close the gap.
    private func performDelete(_ m: ChatMessage, everyone: Bool) {
        let frame = menuFrame
        Task {
            guard await model.delete(m, everyone: everyone) else {
                hiddenIDs.remove(m.id)
                deletingID = nil
                return
            }
            if !reduceMotion && frame.width > 0 {
                dust.burst(BubbleContent(message: m, position: GroupPosition(first: true, last: true)),
                           frame: frame, colorScheme: colorScheme)
            }
            hiddenIDs.insert(m.id)
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 0 : 140))
            model.applyDelete(id: m.id, everyone: everyone)
            hiddenIDs.remove(m.id)
            deletingID = nil
        }
    }

    private func deleteSelected(_ ids: Set<String>) {
        let list = model.messages.filter { ids.contains($0.id) }
        withAnimation { selection = nil }
        Task {
            for m in list where await model.delete(m, everyone: false) {
                model.applyDelete(id: m.id, everyone: false)
            }
        }
    }
}

/// The frame probe's line, its own view: its twice-a-second update redraws only this text (it redrew the whole
/// conversation and re-diffed the list, which the probe then measured as hitches).
private struct FrameProbeLabel: View {
    let probe: FrameProbe
    var body: some View { Text(probe.summary) }
}

/// The row IDs on screen, newest last; a plain box so that writing it while the list scrolls redraws nothing.
final class VisibleRows {
    var ids: [String] = []
    /// The rows wholly on screen.
    var whole: [String] = []
}

/// Shifts the whole list left while the person pulls it to see the times; reads the offset itself, so only this
/// modifier redraws per frame of the pull.
private struct RevealShift: ViewModifier {
    @Environment(TimeReveal.self) private var reveal

    func body(content: Content) -> some View {
        content.offset(x: -reveal.offset)
    }
}

private struct ForwardItem: Identifiable {
    let message: ChatMessage
    var id: String { message.id }
}

/// Forward: every contact and group, one tap sends it there.
private struct ForwardSheet: View {
    let model: ConversationModel
    let message: ChatMessage
    @Environment(\.dismiss) private var dismiss
    @State private var targets: [ForwardTarget] = []
    @State private var done: String?
    /// The target tapped, until the person confirms it by name (owner: a message must never go where they did not
    /// mean it to).
    @State private var asking: ForwardTarget?

    var body: some View {
        NavigationStack {
            List(targets) { t in
                Button {
                    asking = t
                } label: {
                    HStack {
                        Image(systemName: t.isGroup ? "person.3" : "person")
                            .foregroundStyle(.secondary)
                        Text(t.name).foregroundStyle(.primary)
                        Spacer()
                        if done == t.name { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }
                }
            }
            .navigationTitle(tr("msgActionForward"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(tr("commonCancel")) { dismiss() }
                }
            }
            .task { targets = await model.forwardTargets() }
            .confirmationDialog(asking.map { "\(tr("filesForwardTo")) \($0.name)?" } ?? "",
                                isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                                titleVisibility: .visible, presenting: asking) { t in
                Button(tr("msgActionForward")) {
                    // The target is the one confirmed, captured now
                    let target = t.target
                    let name = t.name
                    Task {
                        if await model.forward(message, to: target) {
                            model.notice = nil
                            done = name
                            try? await Task.sleep(for: .milliseconds(500))
                            dismiss()
                        }
                    }
                }
                .accessibilityIdentifier("forward-confirm")
                Button(tr("commonCancel"), role: .cancel) { asking = nil }
            }
        }
    }
}

/// A conversation's picture: for a contact, the contacts book's (the core's photo, or the drawn animal), as the chat
/// list and the call screens show it; else the picture the chat list opened the conversation with.
struct ConversationPicture: View {
    let conversation: Conversation
    var size: CGFloat
    @Environment(ContactsBook.self) private var book: ContactsBook?

    var body: some View {
        if case .contact(let id, _, _) = conversation, let book, let c = book.contact(id) {
            ContactPicture(picture: book.picture(c), photo: book.photo(id), size: size)
        } else {
            Avatar(picture: conversation.picture, size: size)
        }
    }
}

/// A group member's picture next to their messages, from the contacts book; initials for a member who is no contact.
struct AuthorPicture: View {
    let linkId: String?
    let name: String
    var size: CGFloat = 28
    @Environment(ContactsBook.self) private var book: ContactsBook?

    var body: some View {
        if let linkId, let book, let c = book.contact(linkId) {
            ContactPicture(picture: book.picture(c), photo: book.photo(linkId), size: size)
        } else {
            Avatar(picture: Picture(drawn: nil, initials: Picture.initials(of: name)), size: size)
        }
    }
}
