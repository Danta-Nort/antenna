// SPDX-License-Identifier: AGPL-3.0-only
// The phone app's main screen (D-152): Chats, Agents (D-205), Calls and Settings in a tab bar at the bottom, as phones do; the window's own
// chat list and conversation inside. Narrow (a phone, iPhone Duo's outer screen): the list, and a tapped chat opens as
// its own screen with Back and the edge swipe. Wide (iPhone Duo's inner screen, an iPad, landscape): the list and the
// conversation side by side, like Mail. The layout follows the width the app gets, never the device or the
// orientation (docs/proposals/MOBILE.md, "iPhone Duo"), and what is on screen (the tab, the chat, a draft) lives in
// the model and this state, so folding or unfolding keeps it. A new node gets the window's first-run tour without its
// AI apps step (D-151): the chat list, then where to add a contact. Offline delivery is turned on here when the node
// was unlocked with Face ID (D-162).

import 'dart:async';
import 'dart:ui' show DisplayFeature, DisplayFeatureType;

import 'package:flutter/material.dart';

import '../../host/links.dart';
import '../../host/outgoing_staging.dart';
import '../../host/phone_platform.dart';
import '../../l10n/l10n.dart';
import '../../phone/android_phone.dart';
import '../../phone/ios_share.dart';
import '../../state/app_model.dart';
import '../../state/invite_link.dart';
import '../../state/tour.dart';
import '../../theme/x_theme.dart';
import '../agents/agents_tab.dart';
import '../app_scope.dart';
import '../chat/chat_view.dart';
import '../chat/local_chat_view.dart';
import '../chat/phone_chat_header.dart';
import '../contacts/add_contact.dart';
import '../contacts/username_page.dart';
import '../files/file_actions.dart' show attachAll;
import '../groups/group_chat.dart';
import '../groups/group_rows.dart';
import '../groups/join_group_ask.dart';
import '../home/chat_menu.dart' show showNewChatDialog;
import '../home/contact_list.dart';
import '../home/folder_row.dart' show FolderActionsScope, FolderColumn;
import '../home/tour.dart';
import '../notes/notes_chat.dart';
import '../pairing/invite_dialog.dart';
import '../pairing/join_dialog.dart';
import '../pictures/picture_picker.dart' show CurrentPicture;
import '../widgets/sheet_close.dart';
import 'camera_attach.dart';
import 'phone_calls.dart';
import 'phone_settings.dart';
import 'phone_tab_bar.dart';

/// From this width the list and the conversation sit side by side (the list's 320 plus a conversation of 380).
const phoneTwoPaneFrom = 700.0;

/// From this width, with folders (D-230), the folders are a column of their own beside the chats (iPhone Duo's inner
/// screen in landscape, an iPad); below it they are the row of chips over the list.
const phoneFolderColumnFrom = 900.0;

/// Where the panes meet on a wide screen with folders: at the hinge or fold the system reports (its left and right
/// edges in the body's coordinates), else in the middle with nothing across it.
(double, double) paneSplit(double width, List<DisplayFeature> features, double bodyLeft) {
  for (final f in features) {
    if (f.type == DisplayFeatureType.cutout) continue;
    final b = f.bounds;
    // A vertical hinge or fold inside the body
    if (b.height >= b.width && b.left - bodyLeft > 0 && b.right - bodyLeft < width) {
      return (b.left - bodyLeft, b.right - bodyLeft);
    }
  }
  return (width / 2, width / 2);
}

class PhoneHome extends StatefulWidget {
  const PhoneHome({super.key, this.platform = const ChannelPhonePlatform()});

  final PhonePlatform platform;

  @override
  State<PhoneHome> createState() => _PhoneHomeState();
}

class _PhoneHomeState extends State<PhoneHome> with WidgetsBindingObserver {
  int _tab = 0;

  /// The conversation pushed over the list on a narrow screen (it closes itself when the screen gets wide enough to
  /// show it next to the list: [PhoneChatPage]).
  Route<void>? _chat;

  /// The list and the conversation are side by side now.
  bool _wide = false;

  /// The tour without the AI apps step (a phone runs no AI apps). It starts only from Settings: a phone opens on the
  /// chat list, whose empty state already says how to add the first contact, as Signal, Telegram and WhatsApp do
  /// (D-170, amending D-151 for the phone).
  final _tour = Tour(aiApps: false);
  final _anchors = TourAnchors();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // An invite link the system opened (antenna://pair#…) → "Join"; while the keys are locked, it waits.
    IncomingLinks.instance.addListener(_openLinks);
    // Android: a tapped notification opens its chat; files shared from another app ask which chat they go to.
    AndroidPhone.instance?.addListener(_onAndroid);
    // The iPhone's share extension hands its files over the same way (T-35)
    IosShareInbox.instance?.addListener(_onIosShare);
    _tour.addListener(_onTour);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _openLinks();
      _onAndroid();
      _onIosShare();
      if (!mounted) return;
      _offerModel = AppScope.read(context)..addListener(_offerUsername);
      _offerUsername();
      // iOS: a tapped notification opens its chat
      _openedModel = AppScope.read(context)..addListener(_onOpened);
      _onOpened();
    });
  }

  AppModel? _openedModel;

  /// The chat a tapped notification asked for (push.dart `takeOpenedChat`), opened as a tapped row opens it.
  void _onOpened() {
    final m = _openedModel;
    if (m == null || !mounted) return;
    _reopen(m);
    final link = m.takeOpenedChat();
    if (link == null) return;
    if (m.contactById(link) == null) {
      // A group's notification: its chat, as the lock screen's reopen opens it
      if (m.groupById(link) != null) _openGroupChat(m, link);
      return;
    }
    setState(() => _tab = 0);
    unawaited(m.select(link));
    if (!_wide) _openChat();
  }

  /// The conversation the lock screen closed opens again once its contact or group is read (after unlock).
  void _reopen(AppModel m) {
    final r = m.openBeforeLock;
    if (r == null || !m.openChatReady) return;
    final link = r.link;
    final group = r.group;
    if (link != null) {
      m.openBeforeLock = null;
      if (m.contactById(link) == null) return;
      setState(() => _tab = 0);
      unawaited(m.select(link));
      if (!_wide) _openChat();
    } else if (group != null && m.groupById(group) != null) {
      m.openBeforeLock = null;
      _openGroupChat(m, group);
    }
  }

  /// Opens [group]'s chat as a tapped row opens it.
  void _openGroupChat(AppModel m, String group) {
    setState(() => _tab = 0);
    m.openGroup(group);
    if (!_wide) {
      unawaited(Navigator.of(context)
          .push(MaterialPageRoute<void>(
              settings: RouteSettings(name: groupChatRouteName, arguments: group),
              builder: (_) => GroupChatPage(group)))
          .whenComplete(() {
        if (m.openGroupId == group) m.openGroup(null);
      }));
    }
  }

  AppModel? _offerModel;

  /// A username, offered once on a fresh node (D-171, CONTACTS §7.1). The phone has no first-run tour (D-170), so only
  /// a tour started from Settings holds the offer back; the window's `tourDue` never clears here.
  void _offerUsername() {
    final m = _offerModel;
    if (!mounted || m == null) return;
    if (usernameOfferStep(context, tourBusy: _tour.active)) {
      m.removeListener(_offerUsername);
      _offerModel = null;
    }
  }

  @override
  void dispose() {
    IncomingLinks.instance.removeListener(_openLinks);
    AndroidPhone.instance?.removeListener(_onAndroid);
    IosShareInbox.instance?.removeListener(_onIosShare);
    WidgetsBinding.instance.removeObserver(this);
    _offerModel?.removeListener(_offerUsername);
    _openedModel?.removeListener(_onOpened);
    _tour
      ..removeListener(_onTour)
      ..dispose();
    _anchors.dispose();
    super.dispose();
  }

  /// A face or fingerprint set up in the system's settings while Antenna was in the background: the Settings tab
  /// (built once, with the others) offers it as soon as the app is back, without a restart.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(AppScope.read(context).refreshTouchId());
  }

  void _onAndroid() {
    final a = AndroidPhone.instance;
    if (a == null || !mounted) return;
    final target = a.takeOpened();
    if (target != null && AppScope.read(context).contactById(target.linkId) != null) {
      setState(() => _tab = 0);
      unawaited(AppScope.read(context).select(target.linkId, chat: target.chat));
      if (!_wide) _openChat();
    }
    final files = a.takeShared();
    if (files.isNotEmpty) {
      setState(() => _tab = 0);
      unawaited(_sendShared(files));
    }
  }

  /// Share → Antenna on the iPhone (T-35): the extension's files, taken over from the app group.
  void _onIosShare() {
    final inbox = IosShareInbox.instance;
    if (inbox == null || !mounted) return;
    final files = inbox.takeShared();
    if (files.isEmpty) return;
    setState(() => _tab = 0);
    unawaited(_sendShared(files));
  }

  /// Share → Antenna (Android's share sheet, the iPhone's share extension, the Chats camera capsule): the chat list as
  /// "Send to…"; the picked chat opens with the send review over the files (T-29), so nothing goes out before the
  /// person sees what and where (as Signal and Telegram do). Closed without a chat, nothing goes and the copies made
  /// for it are deleted (the review deletes them on its own Send or ✕).
  Future<void> _sendShared(List<SharedFile> files) async {
    void drop() {
      for (final f in files) {
        OutgoingStaging.instance?.release(f.path);
      }
    }

    final picked = await showModalBottomSheet<Object>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheet) => SizedBox(
        height: MediaQuery.sizeOf(sheet).height * 0.8,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          ListTile(
            key: const Key('phone-share-title'),
            title: Text(sheet.l.shareSendTo, style: XText.title),
            subtitle: Text(files.length == 1 ? files.single.name : sheet.l.shareFilesCount(files.length)),
            trailing: const SheetCloseButton(),
          ),
          Expanded(
            child: OpenChatScope(
              onOpen: () => Navigator.pop(sheet, true),
              // A group as the target: its photos and videos go there after one confirmation
              child: GroupPickScope(onPick: (id) => Navigator.pop(sheet, id), child: const ContactList()),
            ),
          ),
        ]),
      ),
    );
    if (picked is String && mounted) {
      await sendSharedToGroup(context, picked, [for (final f in files) f.path], wide: _wide);
      return;
    }
    if (picked != true || !mounted) return drop();
    final m = AppScope.read(context);
    final c = m.selected;
    if (c == null) return drop();
    if (!_wide) _openChat();
    await attachAll(context, c.linkId, [for (final f in files) f.path]);
  }

  /// The coach mark comes and goes with the tour; every step is on the Chats tab.
  void _onTour() {
    if (!mounted) return;
    // The tour points at the chat list: the pages over it (a Settings category the tour was started from) close
    if (_tour.active) Navigator.of(context).popUntil((r) => r.isFirst);
    setState(() {
      if (_tour.active) _tab = 0;
    });
    if (!_tour.active) _offerUsername();
  }

  void _openLinks() {
    if (!mounted) return;
    final link = IncomingLinks.instance.take();
    if (link == null) return;
    setState(() => _tab = 0);
    unawaited(showJoinDialog(context, link: link));
  }

  /// "Add contact": its own screen on a daemon with contacts (x-control/9), the old sheet before; a contact it added
  /// opens in its chat.
  Future<void> _addContact() async {
    final added = await openAddContact(context,
        page: true, legacy: () => showAddContactSheet(context, widget.platform), onChatOpened: _openChat);
    if (added && mounted && !_wide) _openChat();
  }

  void _openChat() {
    if (_chat != null || !mounted) return;
    // Named with its link, so the lock screen that closes it can open it again after unlock (app.dart); a local
    // agent's chat is not reopened
    final m = AppScope.read(context);
    final link = m.selectedLocalAgent == null ? m.selectedLinkId : null;
    final r = MaterialPageRoute<void>(
        settings: RouteSettings(name: chatRouteName, arguments: link), builder: (_) => const PhoneChatPage());
    _chat = r;
    // The chat is on screen while its page is open: Back leaves it selected, but what comes next is new (T-19)
    m.conversationShown = true;
    unawaited(Navigator.of(context).push(r).whenComplete(() {
      _chat = null;
      m.conversationShown = _wide;
    }));
  }

  /// Tabs: 0 Chats, 1 Agents, 2 Calls, 3 Settings.
  static const _settingsTab = 3;

  void _select(int i) {
    setState(() => _tab = i);
    // A face or fingerprint set up in the system's settings meanwhile: Settings offers it
    if (i == _settingsTab) unawaited(AppScope.read(context).refreshTouchId());
  }

  /// An agent's chat from the Agents tab: on a narrow screen it opens over the tab (Back returns to it); on a wide one
  /// Chats shows it next to the list.
  void _openAgentChat() {
    if (_wide) {
      _select(0);
    } else {
      _openChat();
    }
  }

  /// The Chats tab's count: unread messages in chats and groups.
  static int _unread(AppModel m) =>
      m.contacts.fold<int>(0, (a, c) => a + m.unreadOf(c)) + m.groups.fold<int>(0, (a, g) => a + m.groupUnread(g.groupId));

  /// The camera capsule: a photo or video taken now, or photos and videos from the library, then the chat they go to
  /// (the share sheet's "Send to…").
  Future<void> _cameraToChat() async {
    final paths = await cameraOrLibrary(context, widget.platform);
    if (paths.isEmpty || !mounted) return;
    await _sendShared([for (final p in paths) SharedFile(p, p.split('/').last)]);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    // An invitation that came by a group's link is asked about at once (D-197 as amended 2026-12-07)
    return JoinGroupAsk(
      child: TourScope(
        tour: _tour,
        anchors: _anchors,
        child: Stack(children: [
          Positioned.fill(child: _frame(context, l)),
          if (_tour.active) const Positioned.fill(child: TourOverlay()),
        ]),
      ),
    );
  }

  Widget _frame(BuildContext context, AppLocalizations l) {
    return LayoutBuilder(builder: (context, c) {
      final wide = c.maxWidth >= phoneTwoPaneFrom;
      _wide = wide;
      // Beside the list the chat is always on screen; on a narrow screen only while its page is open
      AppScope.read(context).conversationShown = wide || _chat != null;
      // Settings is not the root: Back (and Android's back) returns to the chat list, as every screen's back does
      return PopScope(
        canPop: _tab == 0,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _tab != 0) _select(0);
        },
        child: Scaffold(
        backgroundColor: XColors.bg1,
        // The tab bar floats over the screen's bottom (phone_tab_bar.dart)
        extendBody: true,
        appBar: AppBar(
          backgroundColor: XColors.bg1,
          centerTitle: true,
          // Chats: my picture top left opens Settings, as Signal's; every other tab has the same back top left
          // (the owner, 2026-12-01)
          leading: switch (_tab) {
            0 => Center(
                child: InkResponse(
                  key: const Key('phone-my-avatar'),
                  onTap: () => _select(_settingsTab),
                  radius: 24,
                  child: Semantics(
                      button: true, label: l.navSettings, child: const CurrentPicture(size: 36)),
                ),
              ),
            1 => BackButton(key: const Key('phone-agents-back'), onPressed: () => _select(0)),
            2 => BackButton(key: const Key('phone-calls-back'), onPressed: () => _select(0)),
            _ => BackButton(key: const Key('phone-settings-back'), onPressed: () => _select(0)),
          },
          title: Text(switch (_tab) { 0 => l.navChats, 1 => l.navAgents, 2 => l.navCalls, _ => l.navSettings }),
          // Chats: one glass capsule with the camera (a photo or video to a chat) and a new conversation
          actions: [
            if (_tab == 0)
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: GlassCapsule(
                  key: const Key('phone-chats-actions'),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    IconButton(
                      key: const Key('phone-camera'),
                      tooltip: l.phoneCameraTooltip,
                      icon: const Icon(Icons.photo_camera_outlined),
                      onPressed: () => unawaited(_cameraToChat()),
                    ),
                    if (AppScope.of(context).hasAgentChats)
                      IconButton(
                        key: const Key('new-chat'),
                        tooltip: l.chatsNewChatTooltip,
                        icon: const Icon(Icons.forum_outlined),
                        onPressed: () => showNewChatDialog(context),
                      ),
                    TourTarget(
                      TourSpot.newContact,
                      child: IconButton(
                        key: const Key('phone-add-contact'),
                        tooltip: l.phoneAddContact,
                        icon: const Icon(Icons.edit_square),
                        onPressed: () => unawaited(_addContact()),
                      ),
                    ),
                  ]),
                ),
              ),
          ],
        ),
        body: SafeArea(
          bottom: false,
          child: Padding(
            // The lists end above the floating tab bar
            padding: EdgeInsets.only(bottom: PhoneTabBar.reserve(context)),
            child: IndexedStack(index: _tab, children: [
              // An empty Agents folder opens the Agents tab's catalog (D-230)
              FolderActionsScope(
                openCatalog: () => _select(1),
                child: wide
                    ? _TwoPanes(bodyLeft: MediaQuery.paddingOf(context).left)
                    : OpenChatScope(
                        onOpen: _openChat,
                        child: const TourTarget(TourSpot.chatList, child: ContactList(header: false))),
              ),
              OpenChatScope(onOpen: _openAgentChat, child: AgentsTab(active: _tab == 1)),
              const PhoneCalls(),
              PhoneSettings(platform: widget.platform),
            ]),
          ),
        ),
        bottomNavigationBar: PhoneTabBar(
          index: _tab,
          onSelect: _select,
          tabs: [
            PhoneTab(
              key: const Key('phone-tab-chats'),
              icon: Icons.chat_bubble_outline_rounded,
              activeIcon: Icons.chat_bubble_rounded,
              label: l.navChats,
              count: _unread(AppScope.of(context)),
            ),
            PhoneTab(
              key: const Key('phone-tab-agents'),
              icon: Icons.smart_toy_outlined,
              activeIcon: Icons.smart_toy_rounded,
              label: l.navAgents,
            ),
            PhoneTab(
              key: const Key('phone-tab-calls'),
              icon: Icons.call_outlined,
              activeIcon: Icons.call_rounded,
              label: l.navCalls,
            ),
            PhoneTab(
              key: const Key('phone-tab-settings'),
              icon: Icons.settings_outlined,
              activeIcon: Icons.settings_rounded,
              label: l.navSettings,
            ),
          ],
        ),
      ));
    });
  }
}

/// The list and the conversation side by side. With folders and room enough (D-230, iPhone Duo's inner screen): the
/// folders as a column, the chats of the one chosen, then the conversation; the panes meet at the hinge, or in the
/// middle. What is chosen lives in the model and each folder's scroll position in its storage key, so a change of
/// layout keeps them.
class _TwoPanes extends StatelessWidget {
  const _TwoPanes({required this.bodyLeft});

  /// Where the body starts on the screen (the safe area's left inset), to place the hinge.
  final double bodyLeft;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final chat = m.notesOpen
        ? const NotesChatView(key: ValueKey('notes'))
        : m.openGroupId != null
            ? GroupChatView(m.openGroupId!, key: ValueKey('group-${m.openGroupId}'))
            : m.selectedLocalAgent != null
                ? LocalChatView(m.selectedLocalAgent!, key: ValueKey('local-${m.selectedLocalAgent}'))
                : const ChatView();
    return LayoutBuilder(builder: (context, box) {
      final folders = m.foldersSupported == true && box.maxWidth >= phoneFolderColumnFrom;
      if (!folders) {
        return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const SizedBox(width: 320, child: TourTarget(TourSpot.chatList, child: ContactList(header: false))),
          VerticalDivider(width: 1, color: XColors.line),
          Expanded(child: chat),
        ]);
      }
      final (left, right) = paneSplit(box.maxWidth, MediaQuery.displayFeaturesOf(context), bodyLeft);
      final column = (left * 0.36).clamp(160.0, 220.0);
      return Row(key: const Key('phone-three-panes'), crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SizedBox(width: column, child: const FolderColumn()),
        VerticalDivider(width: 1, color: XColors.line),
        SizedBox(
          width: left - column - 1,
          child: const TourTarget(TourSpot.chatList, child: ContactList(header: false, folderRow: false)),
        ),
        // Nothing across the hinge: its own width, or a hairline where there is none
        if (right > left) SizedBox(key: const Key('phone-hinge'), width: right - left) else
          VerticalDivider(width: 1, color: XColors.line),
        Expanded(child: chat),
      ]);
    });
  }
}

/// One conversation on its own screen (narrow): Back, or the swipe from the left edge, returns to the list. Unfolded
/// to a width that shows the list and the conversation together, it gives way to them (the screens below a full-screen
/// page are not laid out, so this page is the one that sees the new width).
class PhoneChatPage extends StatelessWidget {
  const PhoneChatPage({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final local = m.selectedLocalAgent;
    if (MediaQuery.sizeOf(context).width >= phoneTwoPaneFrom) {
      final route = ModalRoute.of(context);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route != null && route.isActive) Navigator.of(context).removeRoute(route);
      });
    }
    final c = m.selected;
    // A contact's chat: one bar as Signal's, back · the picture and the full name · the calls (phone_chat_header.dart)
    final bar = m.phone && local == null && c != null;
    return Scaffold(
      backgroundColor: XColors.bg1,
      appBar: AppBar(
        backgroundColor: XColors.bg1,
        toolbarHeight: bar ? 60 : 44,
        titleSpacing: 0,
        leading: bar
            ? Padding(
                padding: const EdgeInsets.only(left: 4),
                child: BackButton(
                  style: IconButton.styleFrom(backgroundColor: XColors.bg2, shape: const CircleBorder()),
                ),
              )
            : null,
        title: bar ? Align(alignment: Alignment.centerLeft, child: PhoneChatTitle(c)) : null,
        actions: [if (bar) ...[PhoneCallCapsule(c), const SizedBox(width: 12)]],
        shape: Border(bottom: BorderSide(color: XColors.line)),
      ),
      body: SafeArea(
        top: false,
        child: local != null ? LocalChatView(local, key: ValueKey('local-$local')) : ChatView(header: !bar),
      ),
    );
  }
}

/// "Add a contact": scan the QR code a computer shows, paste a link, or invite someone.
Future<void> showAddContactSheet(BuildContext context, PhonePlatform platform) async {
  final l = context.l;
  final canScan = await platform.canScanQr();
  if (!context.mounted) return;
  final choice = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (sheet) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        if (canScan)
          ListTile(
            key: const Key('phone-scan-qr'),
            leading: const Icon(Icons.qr_code_scanner),
            title: Text(l.phoneScanQr),
            subtitle: Text(l.phoneScanQrHint),
            onTap: () => Navigator.pop(sheet, 'scan'),
          ),
        ListTile(
          key: const Key('phone-paste-link'),
          leading: const Icon(Icons.link),
          title: Text(l.phonePasteLink),
          onTap: () => Navigator.pop(sheet, 'paste'),
        ),
        ListTile(
          key: const Key('phone-invite'),
          leading: const Icon(Icons.qr_code_2),
          title: Text(l.phoneInvite),
          onTap: () => Navigator.pop(sheet, 'invite'),
        ),
        const SheetCancelTile(),
      ]),
    ),
  );
  if (!context.mounted || choice == null) return;
  switch (choice) {
    case 'scan':
      final String? text;
      try {
        text = await platform.scanQr(prompt: l.phoneScanQrHint);
      } on Exception {
        if (context.mounted) _say(context, l.phoneScanUnavailable);
        return;
      }
      if (text == null || !context.mounted) return;
      final link = normalizeInviteLink(text);
      if (link == null) {
        _say(context, l.phoneScanNotInvite);
        return;
      }
      await showJoinDialog(context, link: link);
    case 'paste':
      await showJoinDialog(context);
    case 'invite':
      await showInviteDialog(context);
  }
}

void _say(BuildContext context, String text) =>
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));
