// SPDX-License-Identifier: AGPL-3.0-only
// Chat with a link: header (level, the "Secure" indicator with the E2E, PQ and history facts behind it, network mode,
// presence), a timeline from the daemon's history (paged) and subscription events, and the composer.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/approval_finish.dart';
import '../../state/call_log.dart';
import '../../state/contact_names.dart';
import '../../state/drafts.dart';
import '../../state/facts.dart' show SecureState;
import '../../state/files.dart' show StagedAttachment;
import '../../state/format.dart';
import '../../state/long_text.dart';
import '../../state/media.dart';
import '../../state/message_ops.dart' show MsgChat;
import '../../state/messages.dart';
import '../../state/threads.dart';
import '../../state/trust.dart';
import '../../state/voice.dart' show isVoiceNote;
import '../../theme/antenna_mark.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../approvals/approvals_view.dart';
import '../approvals/approver_notes.dart';
import '../calls/record_widgets.dart';
import '../contact/contact_panel.dart' show openContactCardPage;
import '../contacts/add_contact.dart';
import '../contacts/verified_mark.dart';
import '../files/file_card.dart';
import '../files/file_drop.dart';
import '../files/media_files.dart';
import '../home/chat_menu.dart';
import '../home/tour.dart';
import '../pairing/pairing_dialogs.dart';
import '../security/owner_confirm.dart';
import '../widgets/agent_avatar.dart';
import '../widgets/agent_logo.dart';
import '../widgets/badges.dart';
import '../widgets/chat_scroll.dart';
import '../widgets/contact_name.dart';
import '../widgets/person_avatar.dart';
import '../widgets/x_buttons.dart';
import 'album_caption.dart';
import 'blocked_line.dart';
import 'bubble_text.dart' show ExpandedInPlace, hoverCopyRoom;
import 'call_line.dart';
import 'chat_media.dart';
import 'circle_bubble.dart';
import 'composer.dart';
import 'focused_row.dart';
import 'history_bar.dart';
import 'message_bubble.dart';
import 'message_marks.dart';
import 'message_row.dart';
import 'message_targets.dart';
import 'phone_chat_header.dart';
import 'reactions.dart';
import 'secure_indicator.dart';
import 'stream_bubble.dart';
import 'thread_bar.dart';
import 'voice_bubble.dart';
import 'wake_line.dart';
import 'wake_sheet.dart';

/// Reports what the opened chat shows (`AppModel.chatSeen`) after each frame that changed it, while the app is in
/// front: the only trigger of read receipts (D-185, CONTROL §44). Nothing else in the window (the chat list, a peek,
/// a notification) reports a message seen.
class SeenOnScreen extends StatefulWidget {
  const SeenOnScreen(this.linkId, {super.key, required this.thread, required this.latest});
  final String linkId;

  /// The chat shown and how many entries the link has: a change of either is a new look.
  final String thread;
  final int latest;

  @override
  State<SeenOnScreen> createState() => _SeenOnScreenState();
}

class _SeenOnScreenState extends State<SeenOnScreen> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _report();
  }

  @override
  void didUpdateWidget(SeenOnScreen old) {
    super.didUpdateWidget(old);
    _report();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    _report();
    // Back from the app switcher nothing may need drawing: the report waits for a frame, so one is asked for
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _report() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // A window in the background or a phone app behind the lock screen shows nothing
      final life = WidgetsBinding.instance.lifecycleState;
      if (life != null && life != AppLifecycleState.resumed) return;
      unawaited(AppScope.read(context).chatSeen(widget.linkId));
    });
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

class ChatView extends StatelessWidget {
  const ChatView({super.key, this.cardVisible = false, this.onToggleCard, this.onOpenAgents, this.header = true});

  /// `false`: the phone's page carries the conversation's bar in its app bar (phone_chat_header.dart).
  final bool header;

  final bool cardVisible;
  final VoidCallback? onToggleCard;

  /// Open Agents, where the AI apps found on this computer connect in one click: offered before the first contact.
  final VoidCallback? onOpenAgents;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final c = m.selected;
    return ColoredBox(
      color: XColors.bg1,
      child: c == null
          ? _NoSelection(onOpenAgents: onOpenAgents)
          : Column(children: [
              // The opened chat is the only place that tells the contact its messages were read (D-185)
              SeenOnScreen(c.linkId, thread: m.openThreadOf(c.linkId).id, latest: m.chatOf(c.linkId).length),
              if (header) ...[
                // The phone's bar as Signal's: the picture and the full name, then the calls (phone_chat_header.dart)
                m.phone ? PhoneChatHeaderRow(c) : ChatHeader(c, cardVisible: cardVisible, onToggleCard: onToggleCard),
                const Divider(height: 1),
              ],
              ThreadBar(c),
              HistoryBanners(c),
              // Recordings of calls with this contact (CONTROL §43): waiting, being exchanged, ready
              RecordingsStrip(c.linkId),
              // Files dropped on the composer go to this link too.
              Expanded(
                child: FileDropZone(c,
                    child: Column(children: [
                      // Selection mode (T-30): the count and Cancel over the messages
                      SelectionHeader(chat: MsgChat.link(c.linkId)),
                      // One list per chat: each keeps where the person was reading it (drafts.dart).
                      // The circle playing with sound floats over it when it scrolls away (D-213)
                      Expanded(
                          child: CircleFloatHost(
                              key: ValueKey('circles-${draftKey(c.linkId, m.openThreadOf(c.linkId))}'),
                              child: _Messages(c,
                                  key: ValueKey('messages-${draftKey(c.linkId, m.openThreadOf(c.linkId))}')))),
                      // The adder's side before the other accepts (CONTACTS §6.2): messages wait, quietly said once.
                      if (c.awaitingAcceptance) AwaitingAcceptanceLine(c),
                      // Blocked here (CONTROL §42): the input gives way to one quiet line and Unblock, as messengers do.
                      if (m.selectingIn(MsgChat.link(c.linkId)))
                        SelectionBottomBar(chat: MsgChat.link(c.linkId))
                      else if (c.closeness == Closeness.blocked)
                        BlockedLine(c)
                      else if (c.history?.sendBlocked ?? false)
                        _ReadOnlyBar(c)
                      else
                        // One composer per chat: its text, files and choices are that chat's draft (drafts.dart).
                        Composer(key: ValueKey('composer-${draftKey(c.linkId, m.openThreadOf(c.linkId))}')),
                    ])),
              ),
            ]),
    );
  }
}

class ChatHeader extends StatelessWidget {
  const ChatHeader(this.c, {super.key, this.cardVisible = false, this.onToggleCard, this.presence});
  final ContactInfo c;
  final bool cardVisible;
  final VoidCallback? onToggleCard;

  /// For mockups: presence is set explicitly.
  final bool? presence;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.maybeOf(context);
    final presence = this.presence ?? m?.presenceOf(c);
    final tracked = presence != null;
    // Opens the card; `null` once it is already open (nothing to do), the same restriction the indicator's own
    // "Contact card" link uses. The info button keeps working even then (it also hides the card). The phone has no
    // card beside the chat: the avatar and the name open it as its own page.
    final phone = m?.phone ?? false;
    final openCard = onToggleCard != null
        ? (!cardVisible ? onToggleCard : null)
        : phone
            ? () => unawaited(openContactCardPage(context))
            : null;
    // The phone's header says one thing about safety, the verification mark; the encryption word stays only when it
    // warns (the copies of the history differ, a rekey is needed), and the level, the network mode and "presence
    // hidden" live in the contact card.
    final secure = SecureState.of(c);
    final showSecure = !phone || secure == SecureState.mismatch || secure == SecureState.rekey;
    // The open chat (D-UI-32): the person chat is the contact itself; a chat with one of its agents carries the
    // agent's picture and the chat's name, and under a local name, whose agent it is
    final k = m?.openThreadOf(c.linkId) ?? ThreadKey.person;
    final title = m == null ? contactName(context.l, c) : chatTitle(context.l, m, c, k);
    final renamed = !k.isPerson && m?.chatName(c.linkId, k) != null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 16, 16, 16),
      child: Row(children: [
        _HeaderTap(
          key: const Key('chat-header-avatar'),
          onTap: openCard,
          tooltip: context.l.chatShowCard,
          borderRadius: BorderRadius.circular(20),
          child: k.isPerson
              ? PersonAvatar(c, size: 40, presence: presence)
              : AgentAvatar(AgentRef(k.agent!, contact: c.label, linkId: c.linkId), size: 40),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _HeaderTap(
              key: const Key('chat-header-name'),
              onTap: openCard,
              tooltip: context.l.chatShowCard,
              borderRadius: BorderRadius.circular(XRadius.s),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Flexible(child: Text(title, overflow: TextOverflow.ellipsis, style: XText.h2)),
                if (!phone) ...[
                  const SizedBox(width: 8),
                  TrustBadge(c.trust, size: 18, showName: true, key: const Key('chat-header-trust')),
                ],
              ]),
            ),
            if (renamed)
              Text(context.l.chatAgentTitle(contactName(context.l, c), k.agent!),
                  key: const Key('chat-header-agent'), style: XText.meta.copyWith(color: XColors.textDim)),
            const SizedBox(height: 4),
            // One "Secure" indicator with its details (reference v3), then the quiet facts: network mode, presence,
            // the queue.
            Wrap(spacing: 12, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
              // The contact types now (D-231): first, in the accent colour, as messengers put it under the name
              if (m?.typingOf(c.linkId) ?? false)
                Text(context.l.chatTyping,
                    key: const Key('chat-header-typing'), style: XText.meta.copyWith(color: XColors.accent)),
              if (showSecure) SecureIndicator(c, onDetails: openCard),
              // x-control/9 (D-171): "Not verified" or a small check; tapping it opens "Verify security code".
              ?VerifiedMark.of(context, c),
              if (!phone)
                _Meta(
                  c.netMode == 'relay_only' ? Icons.cell_tower_outlined : Icons.swap_horiz,
                  netModeLabel(context.l, c.netMode),
                  netModeHint(context.l, c.netMode),
                ),
              if (tracked)
                _Meta(
                  Icons.circle,
                  presence ? context.l.commonOnline : context.l.commonOffline,
                  context.l.chatPresenceTooltip,
                  color: presence ? XColors.ok : XColors.textMute,
                  iconSize: 8,
                )
              else if (!phone)
                _Meta(Icons.visibility_off_outlined, context.l.chatPresenceHidden,
                    context.l.chatPresenceHiddenTooltip),
              if (c.outbox > 0)
                _Meta(Icons.schedule, context.l.chatQueued(c.outbox), context.l.chatQueuedTooltip, color: XColors.warn),
            ]),
          ]),
        ),
        if (m != null && m.callsAvailable && k.isPerson && c.peerKind != 'agent') ...[
          IconButton(
            key: const Key('chat-call-voice'),
            tooltip: context.l.callVoice,
            onPressed: () => m.startCall(c.linkId, video: false),
            icon: Icon(Icons.call_outlined, size: 20, color: XColors.textDim),
          ),
          IconButton(
            key: const Key('chat-call-video'),
            tooltip: context.l.callVideo,
            onPressed: () => m.startCall(c.linkId, video: true),
            icon: Icon(Icons.videocam_outlined, size: 22, color: XColors.textDim),
          ),
        ],
        // Family that lets this side wake it (CONTROL §42): the button only then.
        if (m != null && k.isPerson) WakeButton(c),
        if (m != null)
          IconButton(
            key: const Key('chat-media'),
            tooltip: context.l.chatMenuMedia,
            onPressed: () => showMediaAndFiles(context, c, k: k),
            icon: Icon(Icons.perm_media_outlined, size: 20, color: XColors.textDim),
          ),
        if (m != null) ChatMenuButton(c, k),
        if (onToggleCard != null)
          IconButton(
            key: const Key('card-toggle'),
            tooltip: cardVisible ? context.l.chatHideCard : context.l.chatShowCard,
            onPressed: onToggleCard,
            style: XButtons.icon(selected: cardVisible),
            icon: const Icon(Icons.info_outline_rounded, size: 20),
          ),
      ]),
    );
  }
}

/// Wraps the avatar and the name with the same "open the contact card" tap the info button has, so both reach it:
/// a plain child (no hover, no cursor) once there is nothing to open ([onTap] `null`).
class _HeaderTap extends StatelessWidget {
  const _HeaderTap(
      {super.key, required this.onTap, required this.tooltip, required this.borderRadius, required this.child});
  final VoidCallback? onTap;
  final String tooltip;
  final BorderRadius borderRadius;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (onTap == null) return child;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.transparent,
        borderRadius: borderRadius,
        child: InkWell(onTap: onTap, borderRadius: borderRadius, child: child),
      ),
    );
  }
}

class _Meta extends StatelessWidget {
  const _Meta(this.icon, this.text, this.tip, {this.color, this.iconSize = 13});
  final IconData icon;
  final String text;
  final String tip;
  final Color? color;
  final double iconSize;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: tip,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: iconSize, color: color ?? XColors.textMute),
          const SizedBox(width: 4),
          Text(text, style: XText.meta.copyWith(color: color ?? XColors.textDim)),
        ]),
      );
}

class _Messages extends StatefulWidget {
  const _Messages(this.c, {super.key});
  final ContactInfo c;

  @override
  State<_Messages> createState() => _MessagesState();
}

class _MessagesState extends State<_Messages> {
  final _scroll = ScrollController();

  /// Wraps whatever row is currently newest (bottom-most): a handle to measure its real rendered height directly
  /// ([_compensate]), rather than trust the sliver's own `maxScrollExtent` for the delta — on a short list well
  /// short of a screenful, `RenderSliverList` answers that from an interpolated estimate of children outside the
  /// cache area, not their exact laid-out size, which was off by a few percent in practice (seen failing in
  /// `chat_scroll_test.dart` before this: jump buttons, the position still drifted a handful of pixels per message).
  final _bottomBox = GlobalKey();

  /// Close enough to `pixels == 0` to count as "at the bottom" (float drift from [_compensate]'s `jumpTo`).
  static const _bottomSlop = 24.0;

  /// The bottom row's rendered height as of the last frame this state measured; `null` before the first measurement.
  double? _lastBottomHeight;

  /// Identity of the bottom row as of the last measurement (its `ValueKey`'s value: `chat-row-<message id>` or
  /// `chat-row-stream-<stream id>`): changing identity means a *different* row is now newest (insert its full
  /// height); the same identity with a different height means that same row grew in place (a stream, a decoding
  /// image preview — compensate by the difference, not the whole new height).
  Object? _lastBottomIdentity;

  /// The newest entry's id (plus the count, in case a same-id edit is ever added later): distinct from
  /// [_lastBottomIdentity], which also changes for a stream bubble opening — only an actual history entry arriving
  /// counts toward the jump button, never a stream merely starting or growing.
  String? _lastBottomSignature;

  /// Pagination (`loadHistory(older: true)`) also grows the bottom-less far end, which needs no compensation
  /// (nothing before the reader's position moved); [_wasLoadingOlder] (the previous frame's value) tells the two
  /// apart, since the model's own `loadingOlder` has already gone back to `false` by the time the older page's rows
  /// are actually in the tree (`AppModel.loadHistory`'s `finally`). Pagination never touches the bottom row anyway,
  /// so in practice [_lastBottomIdentity] alone already excludes it; this stays as a second, explicit guard.
  bool _wasLoadingOlder = false;

  /// New messages that arrived while scrolled away from the bottom; shown on the jump button, cleared by using it or
  /// by reaching the bottom by hand.
  int _newSinceScrolled = 0;

  bool get _atBottom => !_scroll.hasClients || _scroll.position.pixels <= _bottomSlop;

  /// The chat this list shows (the chat view keys a list per chat), and where the person had left it.
  late final String _link = widget.c.linkId;
  late final ThreadKey _chat;
  ReadingPosition? _left;

  /// The first message that came while the person was away: a "New messages" line stands above it.
  String? _firstNewId;

  /// The person sent a message here: the "New messages" line is gone until the chat opens again.
  bool _newLineGone = false;

  /// How many pictures of a Send under way the chat showed last (T-26): more of them is the person's own Send.
  int _sendingShown = 0;

  /// The line's own key, to bring it into view once at the opening.
  final _newLineKey = GlobalKey();
  bool _newLineShown = false;

  /// The line stands above the first message that was unread when the chat opened (the model's snapshot,
  /// `newMessagesFrom`), or else above the first one that came after where the person had left the chat.
  String? get _newLineId => _newLineGone ? null : (_m.newMessagesFrom(_link, _chat) ?? _firstNewId);

  /// Each message row's key, to find where it is on screen (the reading position).
  final _rowKeys = <String, GlobalKey>{};
  final _listKey = GlobalKey();
  Timer? _keepTimer;
  late final AppModel _m;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _m = AppScope.read(context);
    _chat = _m.openThreadOf(_link);
    _left = _m.readingPositionOf(_link, _chat);
    final entries = _m.visibleChat(_link);
    final seen = _left?.newestId == null ? -1 : entries.indexWhere((e) => e.id == _left!.newestId);
    if (seen >= 0 && seen < entries.length - 1) {
      _firstNewId = entries[seen + 1].id;
      _newSinceScrolled = entries.length - 1 - seen;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _restore());
  }

  /// At the opening, the "New messages" line in view: when the unread messages are more than a screen, the view
  /// starts at the line, the first new message under it (Telegram, WhatsApp). Once, when the line first appears (the
  /// page of a chat opened from a notification may come a moment after the first frame).
  void _showNewLine() {
    if (_newLineShown || !mounted || !_scroll.hasClients) return;
    final line = _newLineKey.currentContext?.findRenderObject();
    final list = _listKey.currentContext?.findRenderObject();
    if (line is! RenderBox || list is! RenderBox || !line.attached || !list.attached || !line.hasSize) return;
    _newLineShown = true;
    final top = line.localToGlobal(Offset.zero, ancestor: list).dy;
    if (top >= 0) return;
    final p = _scroll.position;
    // A reversed list: more pixels move everything down.
    p.jumpTo((p.pixels + 8 - top).clamp(0.0, p.maxScrollExtent));
  }

  /// Back where the person left: the end when they were there and nothing came; otherwise the same message at the
  /// same height (the last one read, when they were at the end and more came).
  void _restore() {
    final left = _left;
    if (!mounted || left == null || !_scroll.hasClients) return;
    if (left.atEnd && _firstNewId == null) return;
    final id = left.anchorId;
    final top = id == null ? null : _topOf(id);
    if (top == null) return;
    final p = _scroll.position;
    // A reversed list: more pixels move everything down.
    p.jumpTo((p.pixels + left.anchorTop - top).clamp(0.0, p.maxScrollExtent));
  }

  /// The top of message [id]'s row below the top of the list's view; `null` when it is not laid out.
  double? _topOf(String id) {
    final row = _rowKeys[id]?.currentContext?.findRenderObject();
    final list = _listKey.currentContext?.findRenderObject();
    if (row is! RenderBox || list is! RenderBox || !row.attached || !list.attached || !row.hasSize) return null;
    return row.localToGlobal(Offset.zero, ancestor: list).dy;
  }

  /// Where the person reads now: the message at the top of the view (the one the top edge cuts, or the first below
  /// it), at the end or not, and the newest message.
  void _keepPosition() {
    if (!mounted || !_scroll.hasClients) return;
    final entries = _m.visibleChat(_link);
    if (entries.isEmpty) return;
    final list = _listKey.currentContext?.findRenderObject();
    final height = list is RenderBox && list.hasSize ? list.size.height : 0.0;
    String? anchor;
    var anchorTop = 0.0;
    for (final e in entries.reversed) {
      final top = _topOf(e.id);
      if (top == null) continue;
      if (top <= 0 || anchor == null) {
        if (top < height) {
          anchor = e.id;
          anchorTop = top;
        }
      }
      if (top <= 0) break;
    }
    // Nothing measurable (the list is already leaving the screen): what was kept last stands.
    if (anchor == null) return;
    _m.keepReadingPosition(_link, _chat,
        ReadingPosition(atEnd: _atBottom, newestId: entries.last.id, anchorId: anchor, anchorTop: anchorTop));
  }

  void _keepSoon() {
    _keepTimer?.cancel();
    _keepTimer = Timer(const Duration(milliseconds: 150), _keepPosition);
  }

  @override
  void deactivate() {
    // Leaving the chat: what was kept 150 ms ago may be older than the last scroll.
    _keepTimer?.cancel();
    _keepPosition();
    super.deactivate();
  }

  GlobalKey _rowKey(String id) => _rowKeys.putIfAbsent(id, GlobalKey.new);

  void _onScroll() {
    final p = _scroll.position;
    // The timeline is reversed, so the "top" is maxScrollExtent; load the older page ahead of time.
    if (p.pixels > p.maxScrollExtent - 240) {
      final m = AppScope.read(context);
      final t = m.pagingOf(widget.c.linkId);
      if (!t.reachedStart && !t.loadingOlder) m.loadHistory(widget.c.linkId, older: true);
    }
    // Reaching the bottom by hand: the reader has seen the tail, so the jump button and its count go away.
    if (_atBottom && _newSinceScrolled != 0) setState(() => _newSinceScrolled = 0);
    _keepSoon();
  }

  @override
  void dispose() {
    // Leaving the chat ends its selection mode (T-30), after this frame: the model is not changed while the tree is
    final m = _m, chat = MsgChat.link(_link);
    if (m.selectingIn(chat)) WidgetsBinding.instance.addPostFrameCallback((_) => m.clearSelection());
    // Leaving the chat: what the line stood above was read; the next opening takes what is unread then
    final shown = _m.newMessagesFrom(_link, _chat);
    if (shown != null) _m.forgetNewMessages(_link, _chat, shown);
    _keepTimer?.cancel();
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  double? get _bottomHeight {
    final box = _bottomBox.currentContext?.findRenderObject();
    return box is RenderBox && box.hasSize ? box.size.height : null;
  }

  /// Keeps whatever the reader is looking at exactly where it is when the list grows below/at their position (a new
  /// message, a streaming bubble, an image whose preview just finished decoding): a reversed `ListView` anchors new
  /// content at `pixels == 0`, so without this, every such change shifts everything above it by its own height. At
  /// the bottom already, nothing to compensate: `pixels == 0` already shows the new content, which is the expected
  /// "it scrolls into view" behaviour. Pagination at the far end is exempted (see [_wasLoadingOlder]).
  void _compensate(Object? bottomIdentity, String bottomSignature, bool loadingOlder, {bool mineNew = false}) {
    if (!_scroll.hasClients) return;
    // The person's own new message: the end, wherever they were reading (as in any messenger).
    if (mineNew && bottomSignature != _lastBottomSignature && _lastBottomSignature != null) {
      _scroll.jumpTo(0);
      _lastBottomHeight = _bottomHeight;
      _lastBottomIdentity = bottomIdentity;
      _lastBottomSignature = bottomSignature;
      _wasLoadingOlder = loadingOlder;
      if (_newSinceScrolled != 0 || _newLineId != null) {
        setState(() {
          _newSinceScrolled = 0;
          _firstNewId = null;
          _newLineGone = true;
        });
      }
      _keepSoon();
      return;
    }
    final height = _bottomHeight;
    if (height != null && _lastBottomHeight != null && !loadingOlder && !_wasLoadingOlder) {
      final sameRow = bottomIdentity != null && bottomIdentity == _lastBottomIdentity;
      // A different row now sits at the bottom: its own full height was inserted. The same row, taller: only the
      // difference was.
      final grew = sameRow ? height - _lastBottomHeight! : height;
      if (grew > 0.5 && !_atBottom) {
        _scroll.jumpTo(_scroll.position.pixels + grew);
      }
    }
    if (bottomSignature != _lastBottomSignature && _lastBottomSignature != null && !_atBottom && mounted) {
      setState(() => _newSinceScrolled++);
    }
    _lastBottomHeight = height;
    _lastBottomIdentity = bottomIdentity;
    _lastBottomSignature = bottomSignature;
    _wasLoadingOlder = loadingOlder;
    _keepSoon();
  }

  Future<void> _jumpToBottom() async {
    if (_scroll.hasClients) await _scroll.animateTo(0, duration: XMotion.normal, curve: Curves.easeOut);
    if (mounted) setState(() => _newSinceScrolled = 0);
  }

  /// Message rows get a key of their own (where each one is, for the reading position), and the first message that
  /// came while the person was away gets the "New messages" line above it.
  List<Widget> _withRowKeys(List<Widget> rows, List<ChatEntry> entries) {
    final ids = {for (final e in entries) e.id};
    final newLine = _newLineId;
    final out = <Widget>[];
    for (final r in rows) {
      final k = r.key;
      final id = k is ValueKey<String> && k.value.startsWith('chat-row-') ? k.value.substring(9) : null;
      if (id != null && ids.contains(id) && r is KeyedSubtree) {
        if (id == newLine) {
          out.add(KeyedSubtree(key: ValueKey('chat-row-new-$id'), child: _NewMessagesLine(key: _newLineKey)));
        }
        out.add(KeyedSubtree(key: k, child: KeyedSubtree(key: _rowKey(id), child: r.child)));
      } else {
        out.add(r);
      }
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final entries = m.visibleChat(widget.c.linkId);
    final rows = _withRowKeys(buildTimeline(context, m, widget.c), entries);
    final bottomSignature = '${entries.length}:${entries.isEmpty ? '' : entries.last.id}';
    final newest = entries.lastOrNull;
    final mineNew = newest != null && newest.outgoing && newest.viaAgent == null && newest.seq == null;
    // The person's Send put its pictures at the end: the end, as for a message of theirs
    final sending = m.sendingIn(widget.c.linkId).going.length;
    final mineSending = sending > _sendingShown;
    _sendingShown = sending;
    final loadingOlder = m.pagingOf(widget.c.linkId).loadingOlder;
    Object? bottomIdentity;
    if (rows.isNotEmpty) {
      bottomIdentity = rows.last.key is ValueKey ? (rows.last.key! as ValueKey).value : null;
      rows[rows.length - 1] = KeyedSubtree(key: _bottomBox, child: rows.last);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _compensate(bottomIdentity, bottomSignature, loadingOlder, mineNew: mineNew);
      if (mounted && mineSending && _scroll.hasClients) _scroll.jumpTo(0);
      _showNewLine();
    });
    return Stack(children: [
      // The list's own box (its key), to measure where message rows are (the reading position).
      KeyedSubtree(key: _listKey, child: NotificationListener<ExpandedInPlace>(
        // The bubble kept its own place; its new height is not growth to make up for again
        onNotification: (_) {
          _lastBottomHeight = _bottomHeight;
          return true;
        },
        child: ChatKeyboardDismiss(phone: m.phone, child: ListView(
        key: const Key('chat-messages'),
        controller: _scroll,
        reverse: true,
        physics: chatPhysics(phone: m.phone),
        padding: const EdgeInsets.fromLTRB(28, 16, 28, 8),
        // A reader scrolled well away from the bottom is, by construction, past Flutter's default ~250 px cache
        // window: short of this, `RenderSliverList` answers `maxScrollExtent` (and any off-screen row's size) from
        // an interpolated estimate of the rows it has not laid out, not their real height — a few percent off in
        // practice, which was exactly the gap `_compensate` could not close (seen failing in `chat_scroll_test.dart`
        // without this: the position still drifted a handful of pixels on every arrival). A page is 50 messages
        // (`AppModel.pageSize`); this comfortably covers a reader who scrolled up through several pages at once.
        scrollCacheExtent: const ScrollCacheExtent.pixels(50000),
        children: rows.reversed.toList(),
      )))),
      if (_newSinceScrolled > 0)
        Positioned(
          right: 20,
          bottom: 12,
          child: _JumpToBottom(count: _newSinceScrolled, onTap: _jumpToBottom),
        ),
    ]);
  }
}

/// Above the first message that came while the person was away from the chat.
class _NewMessagesLine extends StatelessWidget {
  const _NewMessagesLine({super.key});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 16),
        child: Row(children: [
          Expanded(child: Divider(color: XColors.accent.withValues(alpha: 0.5), height: 1)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Text(context.l.chatNewMessagesLine, style: XText.meta.copyWith(color: XColors.accent)),
          ),
          Expanded(child: Divider(color: XColors.accent.withValues(alpha: 0.5), height: 1)),
        ]),
      );
}

/// New messages arrived while the reader had scrolled away from the bottom: a round button over the timeline, with
/// their count, that scrolls to the newest on tap (reference v3's primary button colour, round).
class _JumpToBottom extends StatelessWidget {
  const _JumpToBottom({required this.count, required this.onTap});
  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final label = context.l.chatJumpToLatest(count);
    return Semantics(
      button: true,
      label: label,
      child: Stack(
        key: const Key('chat-jump-bottom'),
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          IconButton(
            key: const Key('chat-jump-bottom-tap'),
            tooltip: label,
            onPressed: onTap,
            style: XButtons.primary().copyWith(
              shape: const WidgetStatePropertyAll(CircleBorder()),
              minimumSize: const WidgetStatePropertyAll(Size(44, 44)),
              padding: const WidgetStatePropertyAll(EdgeInsets.zero),
              elevation: const WidgetStatePropertyAll(2),
            ),
            icon: Icon(Icons.arrow_downward_rounded, size: 22, color: XColors.onAccent),
          ),
          Positioned(right: -4, top: -4, child: CountBubble(count)),
        ],
      ),
    );
  }
}

/// Timeline rows: start of history, day dividers, messages, UI notes. With threads (v6, D-UI-18) only the open thread
/// under its filter; in a link where agents take part, every group of bubbles is signed by its author.
List<Widget> buildTimeline(BuildContext context, AppModel m, ContactInfo c) {
  // The open chat's pages when the daemon reads by chat (v7), the whole link's otherwise
  final t = m.pagingOf(c.linkId);
  // On a phone, no protocol lines: the owner's own receipts and any without words are not chat items
  final entries = [
    for (final e in m.visibleChat(c.linkId))
      if (e.kind != EntryKind.receipt || receiptShown(e, phone: m.phone)) e,
  ];
  final now = m.now();
  final signed = m.authorsShown(c.linkId);
  // Every picture in this conversation, oldest first, so an opened viewer can page through the others with it.
  final imageGallery = pictureGallery(m, m.filesOfLink(c.linkId));
  // A Send under way (T-26): its pictures are in the chat from the tap on, in the order sent: those the daemon has
  // whose offer is not in the chat yet, then those still going. They continue the album the chat ends with, else they
  // are one of their own at the end.
  final send = m.sendingIn(c.linkId);
  final shownIds = {for (final e in entries) e.id};
  final sendFiles = [for (final f in send.sent) if (!shownIds.contains(f.messageId)) f];
  final sendGoing = [...send.going];
  final sendUnder = sendFiles.isNotEmpty || sendGoing.isNotEmpty;
  final sentNow = {for (final f in send.sent) f.id};
  final rows = <Widget>[KeyedSubtree(key: const ValueKey('chat-row-head'), child: _HistoryHead(c, t))];
  if (t.loaded && t.reachedStart && entries.isEmpty && m.chatOf(c.linkId).isNotEmpty) {
    rows.add(const ThreadEmpty());
  }
  DateTime? day;
  // Calls with this contact, each a line at its time (call_line.dart): this device's own view of them, in the
  // person's thread (calls are with the person, not their agents). Those older than the oldest message read belong to pages not read yet, unless the history starts here.
  final calls = m.openThreadOf(c.linkId).isPerson ? m.callsWith(c.linkId) : const <CallLogEntry>[];
  var ci = 0;
  if (entries.isNotEmpty && !(t.loaded && t.reachedStart)) {
    final first = entries.first.at.millisecondsSinceEpoch;
    while (ci < calls.length && calls[ci].atMs < first) {
      ci++;
    }
  }
  void callsUntil(DateTime? before) {
    while (ci < calls.length && (before == null || calls[ci].atMs <= before.millisecondsSinceEpoch)) {
      final call = calls[ci++];
      final at = DateTime.fromMillisecondsSinceEpoch(call.atMs);
      final d = DateTime(at.year, at.month, at.day);
      if (day != d) {
        day = d;
        rows.add(DayDivider(dayLabel(context.l, at, now), key: ValueKey('chat-row-day-$d')));
      }
      rows.add(KeyedSubtree(key: ValueKey('chat-row-call-${call.id}'), child: CallLine(call)));
    }
  }

  Widget bubble(ChatEntry e, {required bool grouped, bool caption = false}) => MessageBubble(
        e,
        linkId: c.linkId,
        contact: c.label,
        contactName: contactName(context.l, c),
        peerAgents: [for (final a in c.agents) if (a.state != 'revoked') a.name],
        grouped: grouped,
        signed: signed,
        caption: caption,
        endedInterrupted: m.interruptedFinals.contains(e.id),
        onApproveAndSend: e.approvalId == null ? null : () => _approveAndSend(context, e),
        onRetry: e.delivery == Delivery.failed && e.approvalId == null && e.seq == null
            ? () => AppScope.read(context).send(e.text, retry: e)
            : null,
        onSendAsFile: e.delivery == Delivery.failed && e.seq == null && refusedAsTooLong(e)
            ? () => AppScope.read(context).sendTextAsFile(c.linkId, e.text, failed: e)
            : null,
      );

  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    callsUntil(e.at);
    final d = DateTime(e.at.year, e.at.month, e.at.day);
    if (day != d) {
      day = d;
      rows.add(DayDivider(dayLabel(context.l, e.at, now), key: ValueKey('chat-row-day-$d')));
    }
    final prev = i > 0 ? entries[i - 1] : null;
    final grouped = continuesGroup(prev, e, prevIsFile: prev != null && m.fileByMessage(prev.id) != null);
    final file = m.fileByMessage(e.id);
    // Pictures sent one after another, on the same day, form one album (D-UI-46): the row takes the first one's id.
    if (file != null && !e.deleted && e.kind != EntryKind.local && e.kind != EntryKind.receipt && albumable(m, file)) {
      final album = [file];
      var j = i + 1;
      while (album.length < albumMax && j < entries.length) {
        final next = entries[j];
        final nf = m.fileByMessage(next.id);
        // While a Send goes, an offer whose reply has not come yet draws nothing: it does not part the album
        if (nf == null && sendUnder && next.isFile && next.reactions.isEmpty) {
          j++;
          continue;
        }
        if (nf == null || next.deleted || !albumable(m, nf) || !joinsAlbum(album.last, nf)) break;
        if (DateTime(next.at.year, next.at.month, next.at.day) != d) break;
        album.add(nf);
        j++;
      }
      // The album the chat ends with, of pictures this Send (or one a moment ago) sent: the Send's others join it
      final going = <StagedAttachment>[];
      if (sendUnder &&
          j == entries.length &&
          !album.last.incoming &&
          (sentNow.contains(album.last.id) ||
              (now.millisecondsSinceEpoch - album.last.createdMs).abs() <= albumGap.inMilliseconds)) {
        while (album.length < albumMax && sendFiles.isNotEmpty) {
          album.add(sendFiles.removeAt(0));
        }
        while (album.length + going.length < albumMax && sendGoing.isNotEmpty) {
          going.add(sendGoing.removeAt(0));
        }
      }
      // The text sent right after the photos is their caption, under them on both sides (T-29)
      final caption = going.isEmpty ? captionAfter(m, entries, j, e) : null;
      if (album.length + going.length > 1 || caption != null) {
        // Each photo of the album is a message of its own and takes its own reactions (CONTROL §47): they sit under
        // the album, one line per photo that has any (T-20: the album showed none, on either side)
        final reacted = [
          for (final x in entries.sublist(i, j))
            if (x.reactions.isNotEmpty) x,
        ];
        // The time and delivery over the album's corner (its last photo's message, T-36); a caption carries them itself
        final last = entries[j - 1];
        final media = album.length + going.length > 1
            ? AlbumRow(album,
                outgoing: e.outgoing,
                gallery: imageGallery,
                sending: going,
                linkId: c.linkId,
                meta: caption != null
                    ? null
                    : MessageMeta.of(last.id, last.at,
                        mine: last.outgoing,
                        delivery: going.isNotEmpty ? Delivery.sending : last.delivery,
                        media: true))
            : FileRow(file, outgoing: e.outgoing, imageGallery: imageGallery, entry: caption != null ? null : e);
        // The album is one message row (its menu, the swipe to reply, its marks over it); the caption is a message of
        // its own with its own row (its menu, reply, edit, delete; its "edited"), drawn under the album, at least as
        // wide as it
        final many = album.length + going.length > 1;
        Widget item = MessageRow(
          target: targetOfEntry(m, c.linkId, e, file: file, album: many),
          targetOfFile: (f) => targetOfFile(m, f, album: many),
          // Select takes the whole album, the one bubble on screen (T-41)
          members: many ? [for (final f in album) ?targetOfFile(m, f, album: true)] : const [],
          child: _withMarks(c.linkId, e, media),
        );
        if (caption != null) {
          final words = m.fileByMessage(caption.id) == null;
          item = CaptionedMedia(
            captionMin: words ? 0 : voiceCaptionMin,
            // A text is as wide as its words, up to the widest plain bubble here (its row less "Copy text"'s room)
            fitWords: words,
            captionInset: hoverCopyRoom,
            media: item,
            caption: KeyedSubtree(
              key: ValueKey('chat-caption-${caption.id}'),
              child: switch (m.fileByMessage(caption.id)) {
                // A voice message under the photos, by the same rule as a text (album_caption.dart)
                final voice? => MessageRow(
                    target: targetOfEntry(m, c.linkId, caption, file: voice),
                    child: VoiceCaption(voice, entry: caption, linkId: c.linkId),
                  ),
                null => MessageRow(
                    target: targetOfEntry(m, c.linkId, caption),
                    child: bubble(caption, grouped: true, caption: true),
                  ),
              },
            ),
            outgoing: e.outgoing,
          );
          j++;
        }
        final whole = reacted.isEmpty
            ? item
            : Column(
                crossAxisAlignment: e.outgoing ? CrossAxisAlignment.end : CrossAxisAlignment.start,
                children: [item, for (final x in reacted) ReactionPills(linkId: c.linkId, e: x)],
              );
        // A reply's quote or a search on one of its photos or on its caption: the item scrolled to and tinted
        final focus = m.focusMessageId;
        final focused = focus != null && entries.sublist(i, j).any((x) => x.id == focus);
        rows.add(KeyedSubtree(
          key: ValueKey('chat-row-${e.id}'),
          child: focused ? FocusedRow(id: focus, child: whole) : whole,
        ));
        i = j - 1;
        continue;
      }
    }
    // A stable identity per row (its message id), so a reversed, rebuilt-from-scratch ListView matches each
    // existing bubble to itself instead of to whatever now sits at its old index: without it, prepending the
    // newest message at index 0 shifts every later row's widget identity by one, and Flutter's sliver geometry
    // cache (built against the old identities) misjudges the scroll compensation of `_MessagesState.compensate`.
    final row = switch (e.kind) {
        EntryKind.local => LocalNote(e),
        EntryKind.receipt => ReceiptLine(e, contact: contactName(context.l, c)),
        // A wake, an SOS or an "I'm OK" (CONTROL §42): a line of its own, never an empty bubble.
        _ when e.wake != null => WakeLine(e, contact: contactName(context.l, c), sos: answersSos(m, c.linkId, e)),
        // Deleted for everyone (D-215): the same line for a text and a file
        _ when e.deleted => MessageBubble(e, linkId: c.linkId, contact: c.label, grouped: grouped),
        // A file with its reactions under it (CONTROL §47)
        _ when file != null && e.reactions.isNotEmpty => Column(
            crossAxisAlignment: e.outgoing ? CrossAxisAlignment.end : CrossAxisAlignment.start,
            children: [
              _withMarks(c.linkId, e, FileRow(file, outgoing: e.outgoing, imageGallery: imageGallery, entry: e)),
              ReactionPills(linkId: c.linkId, e: e),
            ],
          ),
        _ when file != null =>
          _withMarks(c.linkId, e, FileRow(file, outgoing: e.outgoing, imageGallery: imageGallery, entry: e)),
        // A file offer whose line could not be read: never its raw history line as a bubble
        _ when e.isFile => const SizedBox.shrink(),
        _ => bubble(e, grouped: grouped),
      };
    // A message's actions (T-30): its menu, the swipe to reply, selection; not for a note, a receipt or a wake
    final acts = e.kind != EntryKind.local && e.kind != EntryKind.receipt && e.wake == null && (file != null || !e.isFile);
    final shown = acts ? MessageRow(target: targetOfEntry(m, c.linkId, e, file: file), child: row) : row;
    rows.add(KeyedSubtree(
      key: ValueKey('chat-row-${e.id}'),
      // A message found by search (state/reveal.dart), or a reply's quote: scrolled to and tinted for a moment
      child: m.focusMessageId == e.id ? FocusedRow(id: e.id, child: shown) : shown,
    ));
  }
  callsUntil(null);
  // A Send's pictures that continue no album: albums of their own, at most [albumMax] each
  while (sendFiles.isNotEmpty || sendGoing.isNotEmpty) {
    final files = [for (var k = 0; k < albumMax && sendFiles.isNotEmpty; k++) sendFiles.removeAt(0)];
    final going = [for (var k = files.length; k < albumMax && sendGoing.isNotEmpty; k++) sendGoing.removeAt(0)];
    rows.add(KeyedSubtree(
      key: ValueKey('chat-row-sending-${files.isEmpty ? going.first.id : files.first.id}'),
      child: AlbumRow(files,
          outgoing: true,
          gallery: imageGallery,
          sending: going,
          linkId: c.linkId,
          meta: MessageMeta(
              messageId: files.isEmpty ? going.first.id : files.first.id,
              at: now,
              on: MetaOn.media,
              delivery: Delivery.sending)),
    ));
  }
  // Sends the daemon is still preparing or has held (secret → approval).
  for (final o in m.outgoingOf(c.linkId)) {
    rows.add(Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Align(alignment: Alignment.centerRight, child: OutgoingFileCard(o)),
    ));
  }
  // Live bubbles of streams still being written (or waiting for the final message) go at the bottom of the timeline.
  final wakeAgent = m.wakeRuleOf(c.linkId)?.agent;
  for (final st in m.streamsOf(c.linkId, thread: m.openThreadOf(c.linkId))) {
    rows.add(StreamBubble(st,
        key: ValueKey('chat-row-stream-${st.streamId}'), contact: contactName(context.l, c), agentName: st.viaAgent ?? wakeAgent));
  }
  // An agent waiting for the owner's approval about this contact (D-84): the card stands where the owner looks, last
  // in the conversation, until it is decided or runs out of time.
  // Several from one agent: its last card, the one nearest the input line, offers "Approve all from this agent" (one
  // password, v6).
  // Approved, and the daemon finishes the action itself (x-control/6): the card keeps its place and its key, so it
  // changes in place, until the daemon reports the outcome; a failure stays until the owner dismisses it.
  // Decided by an approver agent in the owner's place (CONTROL §31): its own card, which also carries the finishing
  // state, until the owner dismisses it.
  final pending = m.approvalsFor(c.linkId);
  final decided = m.decidedFor(c.linkId);
  final cards = <(ApprovalInfo, ApprovalFinish?)>[
    for (final a in pending) (a, null),
    for (final f in m.finishingFor(c.linkId))
      if (!m.decidedByApprovers.containsKey(f.approval.id)) (f.approval, f),
    for (final a in decided) (a, m.finishing[a.id]),
  ]..sort((x, y) => x.$1.createdMs.compareTo(y.$1.createdMs));
  for (final (a, finish) in cards) {
    if (a.decidedBy != null && !a.pending) {
      rows.add(Padding(
        padding: const EdgeInsets.only(top: 16),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: DecidedCard(a, key: ValueKey('chat-decided-card-${a.id}'), inChat: true, finish: finish),
          ),
        ),
      ));
      continue;
    }
    final same = [for (final x in pending) if (x.requester == a.requester) x];
    rows.add(Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: ApprovalCard(
            a,
            key: ValueKey('chat-approval-card-${a.id}'),
            inChat: true,
            finish: finish,
            sameAgent: finish == null && same.length > 1 && identical(same.last, a) ? same : null,
          ),
        ),
      ),
    ));
  }
  return rows;
}

/// [row] of a photo, a voice message or a file with what it carries over it: "Forwarded", the quote it answers.
Widget _withMarks(String linkId, ChatEntry e, Widget row) {
  if (!e.forwarded && e.reply == null) return row;
  return Column(crossAxisAlignment: e.outgoing ? CrossAxisAlignment.end : CrossAxisAlignment.start, children: [
    Padding(
      padding: const EdgeInsets.only(top: 8),
      child: MediaMarks(chat: MsgChat.link(linkId), messageId: e.id, reply: e.reply, forwarded: e.forwarded),
    ),
    row,
  ]);
}

/// The message at [j] when it is the caption of the photos that end right before it, the first of them [first] (T-29,
/// [captionFollows]): a text or a voice message of the same sender (the same agent or none), not another file or a
/// wake, close in time.
ChatEntry? captionAfter(AppModel m, List<ChatEntry> entries, int j, ChatEntry first) {
  if (j <= 0 || j >= entries.length) return null;
  final x = entries[j];
  if (x.kind != first.kind || (x.kind != EntryKind.incoming && x.kind != EntryKind.outgoing)) return null;
  // Deleted for everyone (D-215): the album stays, its deleted line is a row of its own
  if (x.deleted || x.wake != null) return null;
  final file = m.fileByMessage(x.id);
  final spoken = file != null && isVoiceNote(file);
  if (!spoken && (x.isFile || x.text.trim().isEmpty || file != null)) return null;
  return captionFollows(sameSender: x.viaAgent == first.viaAgent, photoAt: entries[j - 1].at, textAt: x.at) ? x : null;
}

/// A file in the timeline (incoming on the left, sent on the right), as [fileLookOf] says: the picture itself, a
/// compact row, or the full card while a decision needs something read first. With its message [entry] (a person's
/// chat) it carries the message's time and delivery (T-36): over a picture's corner, in a voice message's or a file
/// row's own bottom right corner, under a card; a group says them under the message instead.
class FileRow extends StatelessWidget {
  const FileRow(this.f, {super.key, required this.outgoing, this.imageGallery, this.entry});
  final FileInfo f;
  final bool outgoing;

  /// The conversation's pictures (`buildTimeline`), for the viewer's Previous/Next.
  final List<FileInfo>? imageGallery;

  /// The message the file came or went with: its time and delivery.
  final ChatEntry? entry;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final gallery = imageGallery ?? [f];
    final e = entry;
    MessageMeta? meta({bool media = false}) => e == null
        ? null
        : MessageMeta.of(e.id, e.at, mine: e.outgoing, delivery: e.delivery, edited: e.editedMs != null, media: media);
    // Under what has buttons of its own (a card, a picture with the owner's decision under it), over a picture's corner
    Widget under(Widget w) => e == null
        ? w
        : Column(
            crossAxisAlignment: outgoing ? CrossAxisAlignment.end : CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [w, Padding(padding: const EdgeInsets.only(top: 4, left: 8, right: 8), child: meta())],
          );
    Widget overMedia(Widget media) => e == null
        ? media
        : f.incoming && f.awaitingDecision
            ? under(media)
            : MetaOverMedia(media: media, meta: meta(media: true)!);
    final look = fileLookOf(m, f);
    final Widget shown = switch (look) {
      FileLook.picture => overMedia(ChatPicture(f, gallery: gallery)),
      FileLook.row => FileRowCompact(f, bubble: true, meta: meta()),
      FileLook.card => under(FileCard(f, compact: true, imageGallery: gallery)),
      FileLook.video => overMedia(ChatVideo(f)),
      FileLook.unsupported => overMedia(ChatMediaUnsupported(f)),
      FileLook.mediaPending => overMedia(ChatMediaPending(f)),
      FileLook.mediaFailed => overMedia(ChatMediaFailed(f)),
      FileLook.voice => ChatVoice(f, meta: meta()),
      // A video message (D-213): its time and checks at the circle's corner, as a picture's
      FileLook.circle => overMedia(CircleBubble(f)),
    };
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      // As wide as the file (a caption under it takes this width, album_caption.dart); a row's full width as a row
      child: Align(
        alignment: outgoing ? Alignment.centerRight : Alignment.centerLeft,
        widthFactor: 1,
        child: shown,
      ),
    );
  }
}

/// Pictures sent together, as one album in the timeline; [sending]: its last pictures, still going (T-26). [meta]: the
/// album's time and delivery over its corner (its last photo's message; none under a caption, which carries them).
class AlbumRow extends StatelessWidget {
  const AlbumRow(this.files,
      {super.key, required this.outgoing, required this.gallery, this.sending = const [], this.linkId = '', this.meta});
  final List<FileInfo> files;
  final bool outgoing;
  final List<FileInfo> gallery;
  final List<StagedAttachment> sending;
  final String linkId;
  final MessageMeta? meta;

  @override
  Widget build(BuildContext context) {
    final album = ChatAlbum(files, gallery: gallery, sending: sending, linkId: linkId);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Align(
        alignment: outgoing ? Alignment.centerRight : Alignment.centerLeft,
        widthFactor: 1,
        child: meta == null ? album : MetaOverMedia(media: album, meta: meta!),
      ),
    );
  }
}

/// The daemon's secret scanner held a send: the owner approves it (with the password) and sends with `approval_id`.
Future<void> _approveAndSend(BuildContext context, ChatEntry e) async {
  final m = AppScope.read(context);
  final id = e.approvalId!;
  final a = m.approvals[id];
  final (done, err) = await confirmApproval(
    context,
    id,
    action: context.l.chatApproveSecretAction,
    detail: a == null ? null : context.l.chatApproveSecretDetail(a.reasons.join(', '), a.fingerprint),
    cli: 'antenna approve $id',
  );
  if (!done) {
    if (err != null && context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(describeError(context.l, err))));
    }
    return;
  }
  await m.send(e.text, approvalId: id, retry: e);
}

class _HistoryHead extends StatelessWidget {
  const _HistoryHead(this.c, this.t);
  final ContactInfo c;
  final ChatPage? t;

  @override
  Widget build(BuildContext context) {
    final created = DateTime.fromMillisecondsSinceEpoch(c.createdMs);
    final phone = AppScope.maybeOf(context)?.phone ?? false;
    final Widget child;
    if (t == null || !t!.loaded) {
      child = Text(context.l.chatLoadingHistory, style: XText.monoSmall);
    } else if (!t!.reachedStart) {
      child = TextButton.icon(
        onPressed: t!.loadingOlder ? null : () => AppScope.read(context).loadHistory(c.linkId, older: true),
        icon: const Icon(Icons.expand_less, size: 16),
        label: Text(t!.loadingOlder ? context.l.commonLoading : context.l.chatEarlier, style: XText.monoSmall.copyWith(color: XColors.accent)),
      );
    } else {
      child = Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: XColors.bg2,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(phone ? Icons.person_add_alt_1_outlined : Icons.link, size: 13, color: XColors.textMute),
          const SizedBox(width: 8),
          // Wraps on a narrow phone screen (iPhone Duo's outer screen) rather than running off it.
          Flexible(
            child: Text(
              // The phone says it in plain words: when the contact was added, nothing of links or who invited whom.
              phone
                  ? context.l.chatHistoryStartPhone(dayInWords(context.l, created, AppScope.read(context).now()))
                  : '${context.l.chatHistoryStart(context.l.dateAt(formatDate(context.l, created), hhmm(created)))} · '
                      '${c.role == 'inviter' ? context.l.commonYouInvited : context.l.commonYouJoined}',
              key: const Key('chat-history-start'),
              style: XText.meta,
            ),
          ),
        ]),
      );
    }
    return Padding(padding: const EdgeInsets.only(bottom: 8, top: 4), child: Center(child: child));
  }
}

class _NoSelection extends StatelessWidget {
  const _NoSelection({this.onOpenAgents});

  final VoidCallback? onOpenAgents;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const AntennaAppIcon(size: 64),
          const SizedBox(height: 24),
          Text(m.contacts.isEmpty ? context.l.chatFirstContact : context.l.chatSelectContact, style: XText.h1),
          const SizedBox(height: 8),
          Text(
            context.l.chatNoSelectionBody,
            textAlign: TextAlign.center,
            style: XText.body.copyWith(color: XColors.textDim),
          ),
          const SizedBox(height: 24),
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            TourTarget(
              TourSpot.invite,
              child: FilledButton.icon(
                key: const Key('first-invite'),
                // x-control/9: every way to add someone on one screen (D-171); before it, the code flow's invite.
                onPressed: () => openAddContact(context, legacy: () => showInviteDialog(context)),
                icon: Icon(m.contactsSupported ? Icons.person_add_alt_1_outlined : Icons.qr_code_2, size: 18),
                label: Text(m.contactsSupported ? context.l.addContactTitle : context.l.commonInvite),
              ),
            ),
            const SizedBox(width: 12),
            OutlinedButton.icon(
              onPressed: () => showJoinDialog(context),
              icon: const Icon(Icons.link, size: 18),
              label: Text(context.l.commonJoin),
            ),
          ]),
          // Many start with their own agents, not a person: the AI apps need no contact, so they are offered here too.
          if (m.contacts.isEmpty && onOpenAgents != null && m.aiAppsAvailable) ...[
            const SizedBox(height: 12),
            TextButton.icon(
              key: const Key('first-connect-agent'),
              onPressed: onOpenAgents,
              icon: const Icon(Icons.smart_toy_outlined, size: 18),
              label: Text(context.l.chatFirstConnectAgent),
            ),
          ],
        ]),
      ),
    );
  }
}

/// A read-only link (history mismatch or rollback): the reason is shown instead of the composer.
class _ReadOnlyBar extends StatelessWidget {
  const _ReadOnlyBar(this.c);
  final ContactInfo c;

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.fromLTRB(24, 4, 24, 16),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: xPanel(fill: XColors.bg2, radius: XRadius.l, border: XColors.line),
        child: Row(children: [
          Icon(Icons.lock_outline, size: 16, color: XColors.warn),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              (c.history?.rolledBack ?? false) || (c.history?.peerRolledBack ?? false)
                  ? context.l.chatReadOnlyRekey
                  : context.l.chatReadOnlyMismatch,
              style: XText.bodyDim,
            ),
          ),
        ]),
      );
}

/// The adder's chat while the other side has not accepted the request yet (CONTACTS §6.2): "Messages will be delivered
/// when Emily accepts the request", calm, above the composer; while not paired yet ([ContactState.pending]) it also
/// says the node keeps trying.
class AwaitingAcceptanceLine extends StatelessWidget {
  const AwaitingAcceptanceLine(this.c, {super.key});
  final ContactInfo c;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final name = (shownContactName(c) ?? '').trim();
    final text = name.isEmpty ? l.chatAwaitingAcceptanceNoName : l.chatAwaitingAcceptance(name);
    return Padding(
      key: const Key('awaiting-acceptance'),
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 4),
      child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        Icon(Icons.hourglass_empty_rounded, size: 14, color: XColors.textMute),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            c.state == ContactState.pending ? '$text ${l.chatAwaitingReach}' : text,
            textAlign: TextAlign.center,
            style: XText.meta.copyWith(color: XColors.textDim),
          ),
        ),
      ]),
    );
  }
}
