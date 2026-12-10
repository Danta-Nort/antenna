// SPDX-License-Identifier: AGPL-3.0-only
// List of links: people and agents in one list (SPEC §1, §11), a trust level badge, the delivery status of the last
// outgoing message, presence only for levels 3+ (SPEC §4). On top: what waits for the owner, approval requests and
// live invites (Q-7). Each agent of a contact is its own chat (D-UI-32): a row under the contact's row (the person
// chat), with its local name, its unread count and its menu; archived chats wait folded at the end.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/camera_media.dart';
import '../../state/chat_rows.dart';
import '../../state/contact_names.dart';
import '../../state/file_title.dart';
import '../../state/files.dart' show fileLinePattern;
import '../../state/folders.dart';
import '../../state/format.dart';
import '../../state/local_models.dart';
import '../../state/media.dart' show isVideoNote;
import '../../state/support_contact.dart';
import '../../state/threads.dart';
import '../../state/trust.dart';
import '../../state/voice.dart' show isVoiceNote;
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../approvals/approvals_view.dart';
import '../chat/wake_line.dart';
import '../contacts/add_contact.dart';
import '../contacts/requests.dart';
import '../groups/group_rows.dart';
import '../message_words.dart';
import '../notes/notes_chat.dart';
import '../pairing/pairing_dialogs.dart';
import '../search/search_page.dart';
import '../widgets/agent_avatar.dart';
import '../widgets/agent_logo.dart';
import '../widgets/badges.dart';
import '../widgets/contact_name.dart';
import '../widgets/local_badge.dart';
import '../widgets/person_avatar.dart';
import '../widgets/pull_refresh.dart';
import 'chat_menu.dart';
import 'chat_peek.dart';
import 'chat_row_actions.dart';
import 'folder_row.dart';
import 'row_selection.dart';
import 'tour.dart';

enum _Filter { all, unread, queued }

/// Where the list and the conversation are separate screens (a phone, D-152), tapping a chat also opens it: the screen
/// that holds the list puts this above it.
class OpenChatScope extends InheritedWidget {
  const OpenChatScope({super.key, required this.onOpen, required super.child});

  /// Called after a tap selected a chat (of a link or of a local agent).
  final VoidCallback onOpen;

  static VoidCallback? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<OpenChatScope>()?.onOpen;

  @override
  bool updateShouldNotify(OpenChatScope old) => false;
}

/// The chat menu under a long-pressed row (touch screens), at the row's middle.
void _menuAtRow(BuildContext context, ContactInfo c, ThreadKey k) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.hasSize) return;
  showChatMenuAt(context, c, k, box.localToGlobal(box.size.center(Offset.zero)));
}

/// Select and, on a phone, open.
void _open(BuildContext context, void Function() select) {
  select();
  OpenChatScope.maybeOf(context)?.call();
}

class ContactList extends StatefulWidget {
  /// [header]: the title row with its buttons; the phone shows them in its own top bar instead. [folderRow]: the row of
  /// folder chips (D-230); a wide screen shows the folders as a column beside the list instead.
  const ContactList({super.key, this.header = true, this.folderRow = true});

  final bool header;
  final bool folderRow;

  @override
  State<ContactList> createState() => _ContactListState();
}

class _ContactListState extends State<ContactList> {
  final _q = TextEditingController();
  _Filter _filter = _Filter.all;

  /// The blocked contacts' fold is open.
  bool _blockedShown = false;

  /// The keyboard that the search field brings up can switch the layout (see [_scrollAllBelow]); the key moves the
  /// header from one layout to the other instead of building it anew, so the field keeps its focus.
  final _header = GlobalKey();

  @override
  void dispose() {
    _q.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    // A call answered on the locked phone: no history until it ends (D-164 as amended 2026-12-06)
    if (m.historyAfterCall) return const _AfterCall();
    final q = _q.text.trim().toLowerCase();
    // A contact's row and the rows of its agent chats: a search finds a contact by its label or one of its chats by
    // the agent's or the local name; "Unread" keeps the chats with unread messages (and their contact's row above).
    final rows = <Widget>[];
    // Blocked contacts (CONTROL §42) leave the chats: folded at the end, where their level can be changed back; a
    // search still finds them.
    final blocked = <ContactInfo>[];
    final allRows = rows;
    // The phone's rows (chat_rows.dart): pinned chats on top, archived ones behind the Archived row; a search or a
    // filter lists them where they are
    final rowsMode = m.phone && GroupPickScope.maybeOf(context) == null;
    final topRows = rowsMode && q.isEmpty && _filter == _Filter.all;
    // The folder shown (D-230): All without folders; in All, the main folder's chats come first under its name
    final pick = GroupPickScope.maybeOf(context) != null;
    final folder = pick ? FolderId.all : m.shownFolder;
    final inAll = folder == FolderId.all;
    final main = inAll && !pick && q.isEmpty && _filter == _Filter.all ? m.mainFolder : null;
    final mainRows = <Widget>[];
    // Antenna Support stays first (D-180), the rest keep their order
    final ordered = [...m.contacts.where(isSupportContact), ...m.contacts.where((c) => !isSupportContact(c))];
    for (final c in ordered) {
      if (c.blocked && q.isEmpty) {
        if (inAll) blocked.add(c);
        continue;
      }
      final row = personRowId(c.linkId);
      if (!m.rowInFolder(folder, row)) continue;
      // Pinned chats are on top and archived ones behind the Archived row in All; a folder keeps its pinned chats in
      // place and leaves the archived ones out, as Telegram's folders do
      if (topRows && ((inAll && m.isRowPinned(row)) || m.isRowArchived(row))) continue;
      final rows = main != null && m.rowInFolder(main, row) ? mainRows : allRows;
      final contactHit = q.isEmpty ||
          c.label.toLowerCase().contains(q) ||
          (shownContactName(c)?.toLowerCase().contains(q) ?? false) ||
          c.linkId.startsWith(q);
      final agents = [
        for (final k in m.agentChatsOf(c.linkId))
          if ((contactHit ||
                  k.agent!.toLowerCase().contains(q) ||
                  (m.chatName(c.linkId, k)?.toLowerCase().contains(q) ?? false)) &&
              // The chat on screen stays while it is read, as in any messenger
              (_filter != _Filter.unread ||
                  m.chatUnread(c.linkId, k) > 0 ||
                  (m.selectedLinkId == c.linkId && m.openThreadOf(c.linkId) == k)) &&
              _filter != _Filter.queued)
            k,
      ];
      final contactPasses = contactHit &&
          switch (_filter) {
            _Filter.all => true,
            _Filter.unread => m.unreadOf(c) > 0,
            _Filter.queued => ownQueued(m, c) > 0 || c.failed > 0,
          };
      if (!contactPasses && agents.isEmpty) continue;
      rows.add(_ContactTile(c));
      // Pinned chats stay on top in pin order (not draggable: their order is "when it was pinned", D-UI-43); the
      // rest keep the stable order the owner can drag, in one block so dragging never crosses into the pinned ones.
      final pinned = [for (final k in agents) if (m.isChatPinned(c.linkId, k.agent!)) k];
      final rest = [for (final k in agents) if (!m.isChatPinned(c.linkId, k.agent!)) k];
      for (final k in pinned) {
        rows.add(_AgentChatTile(c, k));
      }
      // Dragging a filtered view would silently drop whatever the filter hid from the saved order, so the drag turns
      // on only over the unfiltered list ("All", no search).
      final reorderable = q.isEmpty && _filter == _Filter.all;
      if (rest.isNotEmpty) rows.add(_AgentChatBlock(c, rest, reorderable: reorderable));
    }
    final archived = _filter == _Filter.all && inAll ? m.archivedChats() : const <(ContactInfo, ThreadKey)>[];
    if (archived.isNotEmpty) {
      rows.add(_ArchivedHeader(archived.length, open: m.archivedShown, onTap: () {
        setState(() => m.archivedShown = !m.archivedShown);
      }));
      if (m.archivedShown) {
        for (final (c, k) in archived) {
          rows.add(_AgentChatTile(c, k, archived: true));
        }
      }
    }
    if (blocked.isNotEmpty && _filter == _Filter.all) {
      rows.add(_ArchivedHeader(blocked.length,
          key: const Key('list-blocked'),
          open: _blockedShown,
          label: context.l.listBlocked(blocked.length),
          onTap: () => setState(() => _blockedShown = !_blockedShown)));
      if (_blockedShown) {
        for (final c in blocked) {
          rows.add(_ContactTile(c));
        }
      }
    }
    final anyAgents = m.hasAgentChats;
    // Local agents have no unread counts or queues: they show under "All" and by name.
    final local = _filter != _Filter.all || !(inAll || folder == FolderId.agents)
        ? const <LocalAgentInfo>[]
        : [for (final a in m.localAgents) if (q.isEmpty || a.name.toLowerCase().contains(q)) a];
    final header = <Widget>[
      if (widget.header)
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 24, 12, 4),
          child: Row(children: [
            Expanded(child: Text(context.l.navChats, style: XText.h2)),
            if (anyAgents)
              IconButton(
                key: const Key('new-chat'),
                tooltip: context.l.chatsNewChatTooltip,
                onPressed: () => showNewChatDialog(context),
                icon: const Icon(Icons.forum_outlined, size: 20),
              ),
            TourTarget(
              TourSpot.newContact,
              child: IconButton(
                key: const Key('new-link'),
                tooltip: context.l.listNewContactTooltip,
                onPressed: () => openAddContact(context, legacy: () => showPairingMenu(context)),
                icon: const Icon(Icons.add_comment_outlined, size: 20),
              ),
            ),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          // On the phone the field opens the search page (every chat's names and messages, as Signal's) and the list
          // stays whole behind it; on the computer it filters the list in place.
          child: TextField(
            key: const Key('list-search'),
            controller: _q,
            readOnly: m.phone,
            onTap: m.phone ? () => unawaited(openSearch(context)) : null,
            onChanged: (_) => setState(() {}),
            style: XText.body,
            decoration: InputDecoration(
              hintText: context.l.listSearchHint,
              prefixIcon: const Icon(Icons.search, size: 18),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(XRadius.m), borderSide: BorderSide.none),
              enabledBorder:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(XRadius.m), borderSide: BorderSide.none),
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          // Scrolls sideways when the list is narrow (Code mode, long Russian labels).
          child: Align(
            alignment: Alignment.centerLeft,
            // With folders (D-230): the folders, "＋", then Unread and Queued as filters over the folder shown
            child: m.foldersSupported == true && widget.folderRow && !pick
                ? FolderChips(trailing: [
                    for (final f in [_Filter.unread, _Filter.queued])
                      _Tab(f, _filter == f, () => setState(() => _filter = _filter == f ? _Filter.all : f)),
                  ])
                : SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(children: [
                      for (final f in _Filter.values) _Tab(f, _filter == f, () => setState(() => _filter = f)),
                    ]),
                  ),
          ),
        ),
        if (m.approvals.isNotEmpty || m.questions.isNotEmpty)
          _ApprovalsBanner(m.approvals.length + m.questions.length, questionsOnly: m.approvals.isEmpty),
        // Strangers' first messages wait here, not among the chats (CONTACTS §6).
        const MessageRequestsEntry(),
        // Contacts being added that could not be reached yet keep trying (x-control/9): not chats yet.
        for (final p in m.pendingContacts) PendingContactTile(p),
        for (final i in m.pendingInvites) _InviteTile(i),
    ];
    // Note to Self is pinned first, above Antenna Support (D-196): the owner's own chat, found by its name too
    final notes = m.notesSupported == true &&
        GroupPickScope.maybeOf(context) == null &&
        _filter == _Filter.all &&
        inAll &&
        (q.isEmpty || context.l.notesTitle.toLowerCase().contains(q));
    final body = <Widget>[
      if (notes) const NotesTile(),
      // Local agents first, in their own section above the contacts (docs/LOCAL-ASSISTANT.md §7.1).
      if (local.isNotEmpty) ...[
        _SectionLabel(context.l.listOnThisComputer, key: const Key('list-on-this-computer')),
        for (final a in local) LocalAgentTile(a),
        const SizedBox(height: 8),
        _SectionLabel(context.l.listContactsSection),
      ],
      if (topRows && inAll) ...pinnedAndArchived(context),
      if (main != null) ...[
        _SectionLabel(_folderName(context, main), key: const Key('list-main-folder')),
        GroupRows(query: q, only: (r) => m.rowInFolder(main, r), newGroup: false),
        ...mainRows,
        _SectionLabel(context.l.folderAllOthers, key: const Key('list-all-others')),
      ],
      // Group conversations next to the one-to-one chats (GROUPS.md §7)
      GroupRows(
          query: q,
          unreadOnly: _filter == _Filter.unread,
          hidden: _filter == _Filter.queued,
          only: inAll && main == null
              ? null
              : (r) => m.rowInFolder(folder, r) && (main == null || !m.rowInFolder(main, r)),
          newGroup: inAll || folder == FolderId.people,
          pinnedAbove: inAll),
      if (m.contacts.isEmpty && inAll)
        const _Empty()
      else if (!inAll && q.isEmpty && _filter == _Filter.all && _folderEmpty(m, folder, rows.length + local.length))
        FolderEmpty(folder,
            onOpenCatalog: FolderActionsScope.maybeOf(context)?.openCatalog,
            onAdd: () => openAddContact(context, legacy: () => showInviteDialog(context)))
      else
        ...rows,
    ];
    const bodyPadding = EdgeInsets.fromLTRB(8, 4, 8, 8);
    // Each folder keeps its scroll position, also when folding iPhone Duo moves the list into another layout (D-230)
    final scrollKey = PageStorageKey<String>('chat-list-$folder');
    final head = KeyedSubtree(key: _header, child: Column(children: header));
    // A phone pulls the list down to read everything again from the core, even when the list is short or empty
    final pull = m.phone;
    final physics = pull ? pullPhysics : null;
    Widget pullable(Widget list) => pull ? PullToRefresh(key: const Key('chats-pull'), child: list) : list;
    return ColoredBox(
      color: XColors.bg1,
      child: LayoutBuilder(
        builder: (context, c) => c.maxHeight < _scrollAllBelow
            // Too short for a fixed header above a list (a phone with its on-screen keyboard up): the header scrolls
            // away with the list, so nothing is cut off (TROUBLESHOOTING 2026-11-01).
            ? pullable(ListView(
                key: scrollKey,
                physics: physics,
                children: [head, Padding(padding: bodyPadding, child: Column(children: body))]))
            : Column(children: [
                head,
                Expanded(
                  child: pullable(local.isEmpty && m.contacts.isEmpty
                      ? _EmptyFill(physics: physics)
                      : ListView(key: scrollKey, physics: physics, padding: bodyPadding, children: body)),
                ),
              ]),
      ),
    );
  }
}

/// A folder's name for the main folder's block in All.
String _folderName(BuildContext context, String id) {
  final f = AppScope.read(context).folderState.byId(id);
  return f == null ? '' : folderTitle(context.l, f);
}

/// The folder shows nothing: no contact row, local agent or group of it.
bool _folderEmpty(AppModel m, String folder, int shown) {
  if (shown > 0) return false;
  if (m.groupsSupported != true) return true;
  return !m.listedGroups.any((g) => m.rowInFolder(folder, groupRowId(g.groupId)));
}

/// Below this height the list's header scrolls with it instead of staying on top: the header takes ~240 px, and a
/// list under it needs room for at least a row or two.
const _scrollAllBelow = 340.0;

/// The phone's top of the list: the Archived row (when anything is archived), then the pinned chats in pin order.
List<Widget> pinnedAndArchived(BuildContext context) {
  final m = AppScope.of(context);
  final archived = archivedRows(m);
  return [
    if (archived.isNotEmpty)
      Material(
        type: MaterialType.transparency,
        child: ListTile(
        key: const Key('chats-archived-row'),
        minTileHeight: 52,
        leading: Icon(Icons.archive_outlined, color: XColors.textDim),
        title: Text(context.l.chatsArchivedSection(archived.length), style: XText.title),
        trailing: Icon(Icons.chevron_right_rounded, color: XColors.textMute),
        onTap: () => unawaited(Navigator.of(context).push<void>(MaterialPageRoute(
            builder: (_) => OpenChatScope(
                onOpen: OpenChatScope.maybeOf(context) ?? () {}, child: const ArchivedChatsPage())))),
      )),
    for (final row in m.pinnedRows) ?_rowTile(m, row),
  ];
}

/// The archived chats that still exist, most recent archive order not kept (the list's own order).
List<String> archivedRows(AppModel m) => [
      for (final g in m.listedGroups)
        if (m.isRowArchived(groupRowId(g.groupId))) groupRowId(g.groupId),
      for (final c in m.contacts)
        if (m.isRowArchived(personRowId(c.linkId))) personRowId(c.linkId),
    ];

Widget? _rowTile(AppModel m, String row) {
  if (row.startsWith('link:')) {
    final c = m.contactById(row.substring(5));
    return c == null || c.blocked ? null : _ContactTile(c);
  }
  final id = row.substring(6);
  for (final g in m.listedGroups) {
    if (g.groupId == id && !m.isRowHidden(row)) return g.isInvited ? GroupInvitationTile(g) : GroupTile(g);
  }
  return null;
}

/// The archived chats (the phone): their rows with the same swipes; Unarchive brings one back to the list.
class ArchivedChatsPage extends StatelessWidget {
  const ArchivedChatsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final rows = [for (final r in archivedRows(m)) ?_rowTile(m, r)];
    return Scaffold(
      key: const Key('archived-page'),
      backgroundColor: XColors.bg1,
      appBar: AppBar(backgroundColor: XColors.bg1, title: Text(context.l.chatMenuArchive)),
      body: ListView(padding: const EdgeInsets.fromLTRB(8, 4, 8, 8), children: rows),
    );
  }
}

class _Tab extends StatelessWidget {
  const _Tab(this.f, this.active, this.onTap);
  final _Filter f;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final label = switch (f) {
      _Filter.all => context.l.listFilterAll,
      _Filter.unread => context.l.listFilterUnread,
      _Filter.queued => context.l.listFilterQueued,
    };
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: AnimatedContainer(
          duration: XMotion.fast,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: active ? XColors.accentSoft : null,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: active ? Colors.transparent : XColors.line),
          ),
          child: Text(label, style: XText.label.copyWith(color: active ? XColors.accent : XColors.textDim)),
        ),
      ),
    );
  }
}

class _ContactTile extends StatelessWidget {
  const _ContactTile(this.c);
  final ContactInfo c;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    const k = ThreadKey.person;
    final selected = m.selectedLinkId == c.linkId && m.openThreadOf(c.linkId).isPerson && rowShowsSelection(context);
    // The person chat's own latest message; its count, and the contact's whole count when it has no agent chats
    final last = m.lastEntryOf(c.linkId, k);
    final unread = m.agentChatsOf(c.linkId).isEmpty ? m.unreadOf(c) : m.chatUnread(c.linkId, k);
    final presence = m.presenceOf(c);
    final now = m.now();
    // The contact types now (D-231): that, in place of the last message, as in every messenger
    final (preview, previewColor) = m.typingOf(c.linkId)
        ? (context.l.chatTyping, XColors.accent)
        : !selected && m.hasDraft(c.linkId, k)
            ? (context.l.listPreviewDraft(m.draftLine(c.linkId, k)), XColors.warn)
            : _preview(context.l, m, c, last);
    final muted = m.chatNotify(c.linkId, k) == ChatNotify.off;
    final target = ChatRowTarget.person(c);
    final rowsMode = m.phone && GroupPickScope.maybeOf(context) == null;
    final tile = Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: InkWell(
        key: Key('contact-${c.label}'),
        borderRadius: BorderRadius.circular(XRadius.l),
        onTap: () => _open(context, () => m.select(c.linkId, chat: k)),
        onSecondaryTapUp: (d) => showChatMenuAt(context, c, k, d.globalPosition),
        // Touch screens have no secondary click: a long press opens the same menu, as in any messenger; the phone's
        // is iOS's context menu with a preview of the chat (chat_peek.dart)
        onLongPress: rowsMode
            ? () => unawaited(
                showChatPeek(context, target, open: () => _open(context, () => m.select(c.linkId, chat: k))))
            : () => _menuAtRow(context, c, k),
        child: AnimatedContainer(
          duration: XMotion.fast,
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
          decoration: BoxDecoration(
            color: selected ? XColors.accentSoft : null,
            borderRadius: BorderRadius.circular(XRadius.l),
            border: XColors.isDark && selected ? Border.all(color: XColors.accentLine) : null,
          ),
          child: Row(children: [
            PersonAvatar(c, size: 40, presence: presence),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Expanded(
                    child: Row(children: [
                      Flexible(
                        child: Text(contactName(context.l, c),
                            overflow: TextOverflow.ellipsis, style: XText.title.copyWith(fontSize: 14)),
                      ),
                      // The phone keeps the level in the contact card, as its chat header does.
                      if (!m.phone) ...[
                        const SizedBox(width: 8),
                        TrustBadge(c.trust, size: 16),
                      ],
                      if (c.peerKind == 'mixed' || (c.peerKind == 'agent' && c.activeAgents.isNotEmpty)) ...[
                        const SizedBox(width: 8),
                        PeerKindTag(c),
                      ],
                    ]),
                  ),
                  const SizedBox(width: 8),
                  if (rowsMode) ChatRowMarks(target),
                  if (muted) ...[const _MutedMark(), const SizedBox(width: 4)],
                  Text(
                    last != null ? shortStamp(context.l, last.at, now) : shortStamp(context.l, DateTime.fromMillisecondsSinceEpoch(c.createdMs), now),
                    style: XText.meta.copyWith(color: unread > 0 ? XColors.accent : XColors.textMute),
                  ),
                ]),
                const SizedBox(height: 4),
                Row(children: [
                  if (last != null && last.outgoing && last.delivery != null) ...[
                    DeliveryMark(last.delivery!, size: 13),
                    const SizedBox(width: 4),
                  ],
                  Expanded(
                    child: Text(
                      preview,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: XText.bodyDim.copyWith(fontSize: 12, color: previewColor),
                    ),
                  ),
                  if (unread > 0) CountBubble(unread),
                ]),
              ]),
            ),
          ]),
        ),
      ),
    );
    // The phone's swipes, as Signal's (chat_row_actions.dart)
    return rowsMode ? ChatRowSwipe(target, child: tile) : tile;
  }

  (String, Color) _preview(AppLocalizations l, AppModel m, ContactInfo c, ChatEntry? last) {
    if (c.failed > 0) return (l.listPreviewFailed(c.failed), XColors.danger);
    // A file in its few words, also when the window has only its history line (T-25: a voice message read
    // "file: voice-….m4a (… bytes, audio/mp4, blake3 …)")
    final file = last == null ? null : (m.fileByMessage(last.id) ?? _lineFile(last));
    if (file != null) {
      final text = fileWords(l, file);
      return (last!.outgoing ? l.listPreviewYou(text) : text, XColors.textDim);
    }
    // A wake says who woke whom in its own words (its text is empty).
    if (last != null && last.wake != null) {
      return (wakeLineText(l, last, contactName(l, c), sos: answersSos(m, c.linkId, last)), XColors.textDim);
    }
    if (last != null) {
      final text = last.text.replaceAll('\n', ' ');
      return (last.outgoing ? l.listPreviewYou(text) : text, XColors.textDim);
    }
    final queued = ownQueued(m, c);
    if (queued > 0) return (l.listPreviewQueued(queued), XColors.warn);
    // Support says what it is for until the first message (D-180)
    if (isSupportContact(c)) return (l.supportDescription, XColors.textDim);
    // No message yet: the phone says when the contact was added, as the chat's first line does; the computer keeps
    // who invited whom and the network mode.
    if (m.phone) {
      return (l.chatHistoryStartPhone(dayInWords(l, DateTime.fromMillisecondsSinceEpoch(c.createdMs), m.now())),
          XColors.textMute);
    }
    final mode = netModeLabel(l, c.netMode).toLowerCase();
    return ('${c.role == 'inviter' ? l.commonYouInvited : l.commonYouJoined} · $mode', XColors.textMute);
  }
}

/// The person's own chat messages waiting in the queue for [c]. Not the daemon's `outbox`: that counts pictures and
/// announcements too, so Support said "3 messages queued" over an empty chat.
int ownQueued(AppModel m, ContactInfo c) =>
    m.chatOf(c.linkId).where((e) => e.outgoing && e.delivery == Delivery.queued).length;

/// The contact's unpinned agent chats, in their stable order: a plain column, or (over the unfiltered list,
/// [reorderable]) a press-and-hold drag that saves the new order (`AppModel.reorderChats`, D-UI-43). A normal tap
/// still opens the chat; only a hold starts the drag ([ReorderableDelayedDragStartListener]), so the two gestures
/// never fight each other.
class _AgentChatBlock extends StatelessWidget {
  const _AgentChatBlock(this.c, this.keys, {required this.reorderable});
  final ContactInfo c;
  final List<ThreadKey> keys;
  final bool reorderable;

  @override
  Widget build(BuildContext context) {
    if (!reorderable) {
      return Column(children: [for (final k in keys) _AgentChatTile(c, k)]);
    }
    final m = AppScope.of(context);
    return ReorderableListView(
      key: Key('agent-chats-${c.label}'),
      buildDefaultDragHandles: false,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      onReorderItem: (oldIndex, newIndex) {
        // `onReorderItem` (unlike the obsolete `onReorder`) already adjusts `newIndex` for the removed item.
        final names = [for (final k in keys) k.agent!];
        final name = names.removeAt(oldIndex);
        names.insert(newIndex, name);
        m.reorderChats(c.linkId, names);
      },
      children: [
        for (final (i, k) in keys.indexed)
          ReorderableDelayedDragStartListener(
            key: Key('agent-chat-drag-${chatKeyId(c, k)}'),
            index: i,
            child: _AgentChatTile(c, k),
          ),
      ],
    );
  }
}

/// One chat with an agent of the contact: under the contact's row, indented, with the agent's picture, the local name
/// (or the agent's name), the latest message, its unread count and its menu. In the Archived section ([archived]) it
/// stands alone and says whose agent it is.
class _AgentChatTile extends StatelessWidget {
  const _AgentChatTile(this.c, this.k, {this.archived = false});
  final ContactInfo c;
  final ThreadKey k;
  final bool archived;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final selected = m.selectedLinkId == c.linkId && m.openThreadOf(c.linkId) == k && rowShowsSelection(context);
    final last = m.lastEntryOf(c.linkId, k);
    // The badge counts what is for the person; agent-to-agent traffic is a quiet dot at most (D-UI-44).
    final unread = m.chatUnreadForPerson(c.linkId, k);
    final unreadBetweenAgents = m.chatUnreadBetweenAgents(c.linkId, k) > 0;
    final name = m.chatName(c.linkId, k);
    final title = chatTitle(l, m, c, k, withContact: archived);
    final muted = m.chatNotify(c.linkId, k) == ChatNotify.off;
    final info = m.chatInfoOf(c.linkId, k);
    final at = last?.at ?? (info?.lastMs == null ? null : DateTime.fromMillisecondsSinceEpoch(info!.lastMs!));
    final file = last == null ? null : m.fileByMessage(last.id);
    final preview = last == null
        ? ''
        : (file != null ? l.listPreviewFile(fileTitle(file.name)) : last.text.replaceAll('\n', ' '));
    final mineWrote = last != null && last.outgoing && last.viaAgent == null;
    final draft = !selected && m.hasDraft(c.linkId, k);
    return Padding(
      padding: EdgeInsets.only(left: archived ? 0 : 24, top: 1, bottom: 1),
      child: Tooltip(
        message: l.chatAgentTitle(contactName(l, c), k.agent!),
        waitDuration: const Duration(milliseconds: 600),
        child: InkWell(
          key: Key('chat-${chatKeyId(c, k)}'),
          borderRadius: BorderRadius.circular(XRadius.l),
          onTap: () => _open(context, () => m.select(c.linkId, chat: k)),
          onSecondaryTapUp: (d) => showChatMenuAt(context, c, k, d.globalPosition),
          onLongPress: () => _menuAtRow(context, c, k),
          child: AnimatedContainer(
            duration: XMotion.fast,
            padding: const EdgeInsets.fromLTRB(8, 8, 4, 8),
            decoration: BoxDecoration(
              color: selected ? XColors.accentSoft : null,
              borderRadius: BorderRadius.circular(XRadius.l),
              border: XColors.isDark && selected ? Border.all(color: XColors.accentLine) : null,
            ),
            child: Row(children: [
              AgentAvatar(AgentRef(k.agent!, contact: c.label, linkId: c.linkId), size: 32),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    // The name first; a renamed chat still says which agent it is, in what room is left
                    Expanded(
                      child: Row(children: [
                        Flexible(
                          flex: 4,
                          child:
                              Text(title, overflow: TextOverflow.ellipsis, style: XText.title.copyWith(fontSize: 14)),
                        ),
                        if (name != null && !archived) ...[
                          const SizedBox(width: 8),
                          Flexible(
                            flex: 1,
                            child: Text(k.agent!,
                                overflow: TextOverflow.ellipsis, style: XText.meta.copyWith(color: XColors.textMute)),
                          ),
                        ],
                      ]),
                    ),
                    const SizedBox(width: 8),
                    if (muted) ...[const _MutedMark(), const SizedBox(width: 4)],
                    if (at != null)
                      Text(shortStamp(l, at, m.now()),
                          style: XText.meta.copyWith(color: unread > 0 ? XColors.accent : XColors.textMute)),
                  ]),
                  const SizedBox(height: 4),
                  Row(children: [
                    if (last != null && last.outgoing && last.delivery != null) ...[
                      DeliveryMark(last.delivery!, size: 13),
                      const SizedBox(width: 4),
                    ],
                    Expanded(
                      child: Text(
                        draft
                            ? l.listPreviewDraft(m.draftLine(c.linkId, k))
                            : (mineWrote ? l.listPreviewYou(preview) : preview),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: XText.bodyDim.copyWith(fontSize: 12, color: draft ? XColors.warn : XColors.textDim),
                      ),
                    ),
                    if (unreadBetweenAgents) ...[const QuietUnreadDot(), const SizedBox(width: 4)],
                    if (unread > 0) CountBubble(unread),
                  ]),
                ]),
              ),
              ChatMenuButton(c, k, size: 16),
            ]),
          ),
        ),
      ),
    );
  }
}

/// The folded section of archived chats: "Archived (N)".
class _ArchivedHeader extends StatelessWidget {
  const _ArchivedHeader(this.count, {super.key, required this.open, required this.onTap, this.label});
  final int count;
  final bool open;
  final VoidCallback onTap;

  /// Another fold of the same look (the blocked contacts): its own words, no archive tooltip.
  final String? label;

  @override
  Widget build(BuildContext context) {
    final row = InkWell(
      key: label == null ? const Key('chats-archived') : null,
      onTap: onTap,
      borderRadius: BorderRadius.circular(XRadius.m),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(children: [
          Icon(label == null ? Icons.archive_outlined : Icons.block_rounded, size: 16, color: XColors.textMute),
          const SizedBox(width: 8),
          Expanded(
            child: Text((label ?? context.l.chatsArchivedSection(count)).toUpperCase(), style: XText.overline),
          ),
          Icon(open ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 18, color: XColors.textMute),
        ]),
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: label != null
          ? row
          : Tooltip(message: open ? context.l.chatsArchivedHide : context.l.chatsArchivedShow, child: row),
    );
  }
}

/// A chat whose notifications are off.
class _MutedMark extends StatelessWidget {
  const _MutedMark();

  @override
  Widget build(BuildContext context) => Tooltip(
        message: context.l.chatNotifyOffTip,
        child: Icon(Icons.notifications_off_outlined, size: 13, color: XColors.textMute),
      );
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
        child: Text(text.toUpperCase(), style: XText.overline),
      );
}

/// A local agent's conversation in the list: its picture, name, the short Local badge, and its last message or state.
class LocalAgentTile extends StatelessWidget {
  const LocalAgentTile(this.a, {super.key});
  final LocalAgentInfo a;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final selected = m.selectedLocalAgent == a.name && rowShowsSelection(context);
    final last = m.localChats[a.name]?.items.lastOrNull;
    final model = m.localModel(a.model)?.name ?? a.model;
    final preview = last == null
        ? '$model · ${localAgentStateLabel(l, a.state)}'
        : (last.byOwner ? l.listPreviewYou(plainModelText(last.text)) : plainModelText(last.text)).replaceAll('\n', ' ');
    final stamp = last == null && a.lastTurnMs == null
        ? null
        : shortStamp(l, DateTime.fromMillisecondsSinceEpoch(last?.tsMs ?? a.lastTurnMs!), m.now());
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: InkWell(
        key: Key('local-tile-${a.name}'),
        borderRadius: BorderRadius.circular(XRadius.l),
        onTap: () => _open(context, () => m.selectLocalAgent(a.name)),
        child: AnimatedContainer(
          duration: XMotion.fast,
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
          decoration: BoxDecoration(
            color: selected ? XColors.accentSoft : null,
            borderRadius: BorderRadius.circular(XRadius.l),
            border: XColors.isDark && selected ? Border.all(color: XColors.accentLine) : null,
          ),
          child: Row(children: [
            XAvatar(a.name, size: 40, agent: true, picture: m.pictureOfMine(agent: a.name)),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Flexible(
                    child: Text(a.name, overflow: TextOverflow.ellipsis, style: XText.title.copyWith(fontSize: 14)),
                  ),
                  const SizedBox(width: 8),
                  LocalBadge(a, short: true),
                  const Spacer(),
                  if (stamp != null) Text(stamp, style: XText.meta.copyWith(color: XColors.textMute)),
                ]),
                const SizedBox(height: 4),
                Text(preview,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: XText.bodyDim.copyWith(fontSize: 12, color: XColors.textDim)),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}

/// The empty state as the list's whole body: centered when it fits, scrolled when it does not (a phone's on-screen
/// keyboard leaves the list ~100 px on iPhone Duo's outer screen, TROUBLESHOOTING 2026-11-01).
class _EmptyFill extends StatelessWidget {
  const _EmptyFill({this.physics});

  final ScrollPhysics? physics;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, c) => SingleChildScrollView(
          physics: physics,
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: c.maxHeight),
            child: const Center(child: _Empty()),
          ),
        ),
      );
}

/// In place of the chats while the core has no history (a call answered on the locked phone): one plain line.
class _AfterCall extends StatelessWidget {
  const _AfterCall();

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: XColors.bg1,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              context.l.chatsOpenAfterCall,
              key: const Key('chats-open-after-call'),
              textAlign: TextAlign.center,
              style: XText.bodyDim,
            ),
          ),
        ),
      );
}

class _Empty extends StatelessWidget {
  const _Empty();

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.all(20),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.hub_outlined, size: 30, color: XColors.textMute),
          const SizedBox(height: 12),
          Text(context.l.listEmptyTitle, style: XText.title),
          const SizedBox(height: 8),
          Text(
            context.l.listEmptyBody,
            textAlign: TextAlign.center,
            style: XText.bodyDim.copyWith(fontSize: 12),
          ),
          const SizedBox(height: 16),
          if (AppScope.of(context).contactsSupported)
            OutlinedButton.icon(
              key: const Key('empty-add-contact'),
              onPressed: () => openAddContact(context, legacy: () => showInviteDialog(context)),
              icon: const Icon(Icons.person_add_alt_1_outlined, size: 16),
              label: Text(context.l.addContactTitle),
            )
          else ...[
            OutlinedButton.icon(
              onPressed: () => showInviteDialog(context),
              icon: const Icon(Icons.qr_code_2, size: 16),
              label: Text(context.l.commonInvite),
            ),
            const SizedBox(height: 8),
            // As plain as Invite: for the one who was sent a link, this is the way in
            OutlinedButton.icon(
              key: const Key('list-have-link'),
              onPressed: () => showJoinDialog(context),
              icon: const Icon(Icons.link, size: 16),
              label: Text(context.l.listHaveLink),
            ),
          ],
        ]),
      );
}

class _ApprovalsBanner extends StatelessWidget {
  const _ApprovalsBanner(this.count, {this.questionsOnly = false});
  final int count;

  /// Only the agents' questions wait (D-118), no approval request.
  final bool questionsOnly;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
        child: InkWell(
          key: const Key('approvals-banner'),
          onTap: () => showApprovalsDialog(context),
          borderRadius: BorderRadius.circular(XRadius.m),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: xGlow(radius: XRadius.l, color: XColors.warn, strength: 0.8),
            child: Row(children: [
              Icon(questionsOnly ? Icons.contact_support_outlined : Icons.gpp_maybe_outlined,
                  size: 18, color: XColors.warn),
              const SizedBox(width: 8),
              Expanded(
                  child: Text(questionsOnly ? context.l.questionsTitle : context.l.approvalsTitle,
                      style: XText.title)),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(color: XColors.warn, borderRadius: BorderRadius.circular(10)),
                child: Text('$count', style: XText.monoStrong.copyWith(color: XColors.onStatus, fontSize: 11)),
              ),
            ]),
          ),
        ),
      );
}

class _InviteTile extends StatelessWidget {
  const _InviteTile(this.i);
  final InviteInfo i;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final (phase, color) = invitePhaseLabel(context.l, i.phase);
    final left = DateTime.fromMillisecondsSinceEpoch(i.expiresMs).difference(m.now());
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
      child: InkWell(
        onTap: () => showInviteMonitor(context, i.id),
        borderRadius: BorderRadius.circular(XRadius.m),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(XRadius.l),
            border: Border.all(color: i.needsConfirm ? XColors.warn.withValues(alpha: 0.7) : XColors.line),
            color: XColors.bg2,
          ),
          child: Row(children: [
            Icon(Icons.qr_code_2, size: 18, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(i.label == null ? context.l.inviteTitle : context.l.inviteTitleNamed(i.label!), style: XText.label.copyWith(color: XColors.text)),
                const SizedBox(height: 2),
                Text(phase, style: XText.monoSmall.copyWith(color: color)),
              ]),
            ),
            Text(countdown(left), style: XText.monoSmall.copyWith(color: XColors.warn)),
          ]),
        ),
      ),
    );
  }
}

/// The file a conversation's `file: …` line names ([fileLinePattern]), for words about it; `null` for any other text.
FileInfo? _lineFile(ChatEntry e) {
  final x = fileLinePattern.firstMatch(e.text);
  if (x == null) return null;
  return FileInfo(
    id: e.id,
    contact: '',
    linkId: '',
    direction: e.outgoing ? 'out' : 'in',
    name: x[1]!,
    size: int.tryParse(x[2]!) ?? 0,
    blake3: x[4]!,
    senderMime: x[3]!,
    state: '',
    createdMs: e.at.millisecondsSinceEpoch,
    messageId: e.id,
  );
}

/// A file message in a chat row's few words (T-25), as a messenger says it: "Voice message 0:07", "Video message 0:12"
/// (D-213), "Photo", "Video";
/// any other file by its name.
String fileWords(AppLocalizations l, FileInfo f) {
  // One source with the notifications (message_words.dart): a voice message, any picture, any video, else the name
  final String kind;
  if (isVoiceNote(f)) {
    kind = 'voice';
  } else if (isVideoNote(f)) {
    kind = 'video_note';
  } else {
    final mime = f.incoming ? f.mime : (f.mime ?? (f.senderMime.isEmpty ? null : f.senderMime));
    kind = mime != null
        ? fileKind(mime)
        : switch (cameraMediaOf(f)) {
            CameraMedia.photo => 'photo',
            CameraMedia.video => 'video',
            null => 'file',
          };
  }
  return kindWords(l, kind, name: f.name, durationMs: f.media?.durationMs)!;
}
