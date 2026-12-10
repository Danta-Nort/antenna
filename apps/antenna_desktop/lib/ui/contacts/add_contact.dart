// SPDX-License-Identifier: AGPL-3.0-only
// "Add contact" (D-171, CONTACTS §1, §8): one screen, as Telegram's and Signal's are. On top the `@name` field with the
// rules checked while typing (only the exact name finds anyone, CONTACTS §7.3); a moment after a valid name is typed
// (or on Add) it is looked up and the person shows under the field, a tap opens their profile with Message (D-204,
// found_person.dart); below it the other ways, most personal
// first: scan the QR code on the other person's screen (verified at once), show your own, share a link that works once
// for 7 days, paste a link someone sent, or the code flow of before. A phone shows it as its own screen, a computer in
// a dialog. A daemon older than x-control/9 never sees it: the window keeps the old choices there.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../host/contact_share.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/contact_requests.dart' show ContactsErrorCode;
import '../../state/invite_link.dart';
import '../../state/username.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../pairing/invite_dialog.dart';
import '../pairing/join_dialog.dart';
import '../security/owner_confirm.dart';
import '../widgets/dialog_shell.dart';
import 'contacts_text.dart';
import 'found_person.dart';
import 'message_found.dart';
import 'my_qr.dart';
import 'pending_chat.dart';

/// How long typing pauses before the name is looked up (D-204): about one keystroke gap, so a name typed in one go
/// costs one directory lookup, not one per letter.
const lookupDelay = Duration(milliseconds: 400);

/// The `antenna://verify#…` value of a security code's QR (CONTACTS §5.2): scanned outside the verify screen, it is not
/// an invite.
bool looksLikeVerifyCode(String text) => text.trim().toLowerCase().startsWith('antenna://verify#');

/// Opens "Add contact". [page]: as a screen of its own (by default on a narrow screen: a phone); otherwise in a dialog.
/// [legacy]: what an older daemon gets instead. Returns `true` when a contact was added and selected (the phone then
/// opens its chat).
/// [username]: an `@name` to start with (a tapped mention in a message). [onChatOpened]: on a phone, what opens a chat
/// once a pending contact Message opened becomes a link.
Future<bool> openAddContact(BuildContext context,
    {bool? page, required Future<void> Function() legacy, String? username, VoidCallback? onChatOpened}) async {
  final m = AppScope.read(context);
  if (!m.contactsSupported) {
    await legacy();
    return false;
  }
  if (page ?? MediaQuery.sizeOf(context).width < 600) {
    final added =
        await Navigator.of(context).push<bool>(MaterialPageRoute(
            builder: (_) => AddContactPage(username: username, onChatOpened: onChatOpened)));
    return added ?? false;
  }
  final added = await showXDialog<bool>(
    context,
    (ctx) => XDialogShell(
      key: const Key('add-contact-dialog'),
      title: ctx.l.addContactTitle,
      icon: Icons.person_add_alt_1_outlined,
      width: 520,
      child: AddContactBody(username: username),
    ),
  );
  return added ?? false;
}

/// "Add contact" as a screen of its own (the phone).
class AddContactPage extends StatelessWidget {
  const AddContactPage({super.key, this.username, this.onChatOpened});

  /// An `@name` to start with.
  final String? username;

  /// What opens a chat once a pending contact becomes a link.
  final VoidCallback? onChatOpened;

  @override
  Widget build(BuildContext context) => Scaffold(
        key: const Key('add-contact-page'),
        backgroundColor: XColors.bg1,
        appBar: AppBar(backgroundColor: XColors.bg1, title: Text(context.l.addContactTitle)),
        body: SafeArea(
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 24), child: AddContactBody(username: username, page: true, onChatOpened: onChatOpened)),
            ),
          ),
        ),
      );
}

class AddContactBody extends StatefulWidget {
  const AddContactBody({super.key, this.username, this.page = false, this.onChatOpened});

  /// An `@name` to start with (a tapped mention).
  final String? username;

  /// Shown as a screen of its own (a phone): Message to someone not reachable yet opens their pending chat in its place.
  final bool page;

  /// What opens a chat once a pending contact becomes a link.
  final VoidCallback? onChatOpened;

  @override
  State<AddContactBody> createState() => _AddContactBodyState();
}

class _AddContactBodyState extends State<AddContactBody> {
  late final _name = TextEditingController(text: widget.username ?? '');
  bool _busy = false;

  /// An add is under way (its prompt may be open).
  bool _adding = false;
  String? _error;
  bool _canScan = false;

  /// The lookup of the typed name (D-204): which name was asked, where it stands, and its answer or error.
  Timer? _debounce;
  String? _asked;
  _Find? _find;
  UsernameLookup? _hit;
  Object? _findError;
  int _seq = 0;

  /// The daemon has no `username_lookup` (an older one): no result is shown, Add adds as before.
  bool _older = false;

  @override
  void initState() {
    super.initState();
    _schedule();
    unawaited(() async {
      final s = QrScanner.instance;
      final can = s != null && await s.available();
      if (mounted && can) setState(() => _canScan = true);
    }());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _name.dispose();
    super.dispose();
  }

  void _say(String text) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));

  /// Close "Add contact" when a contact was added and selected.
  void _done() {
    if (mounted) Navigator.of(context).pop(true);
  }

  /// A valid name was typed: look it up after [lookupDelay]; anything else clears the result.
  void _schedule() {
    _debounce?.cancel();
    final name = normalizeUsername(_name.text);
    if (name != null && name == _asked) return;
    // Another name: the last result (or an answer still on its way) is not this one's
    if (_asked != null || _find != null) {
      _seq++;
      _asked = null;
      _find = null;
    }
    if (name == null || _older) return;
    _debounce = Timer(lookupDelay, () => unawaited(_lookup(name)));
  }

  /// Looks [name] up and shows the answer; returns where it stands (`null`: nothing to show).
  Future<_Find?> _lookup(String name) async {
    _debounce?.cancel();
    final seq = ++_seq;
    setState(() {
      _asked = name;
      _find = _Find.searching;
      _hit = null;
      _findError = null;
    });
    final (hit, err) = await AppScope.read(context).lookupUsername(name);
    // Typed on meanwhile: this answer is for an older name
    if (!mounted || seq != _seq) return null;
    setState(() {
      if (hit != null) {
        _hit = hit;
        _find = !hit.found ? _Find.missing : (hit.own ? _Find.own : _Find.found);
      } else if (err case XControlException(code: XErrorCode.badRequest || XErrorCode.unknownCommand)) {
        _older = true;
        _asked = null;
        _find = null;
      } else if (err case XControlException(code: ContactsErrorCode.nameInvalid)) {
        _find = null;
      } else {
        _find = _Find.failed;
        _findError = err;
      }
    });
    return _find;
  }

  /// Add (or the keyboard's Go): the person's profile at once (looked up first if needed); an older daemon adds.
  Future<void> _go() async {
    final name = normalizeUsername(_name.text);
    if (name == null || _busy || _adding) return;
    if (!_older && !(_asked == name && _find == _Find.found)) await _lookup(name);
    if (!mounted) return;
    if (_older) return _add(name);
    if (_find == _Find.found) await _openProfile();
  }

  FoundPerson? get _person => switch (_hit) { final hit? => foundPerson(context, hit), null => null };

  /// The found person's profile; its Message opens their chat (D-193: the one that exists when they are here).
  Future<void> _openProfile() async {
    final hit = _hit;
    if (hit == null) return;
    _show(await messageFound(context, hit, pendingChat: widget.page, add: _addName));
  }

  /// The pending contact's chat in place of this screen: the first messages can be written at once (D-190).
  void _openPending(String id) => unawaited(Navigator.of(context)
      .pushReplacement(MaterialPageRoute<void>(builder: (_) => PendingChatPage(id, onChatOpened: widget.onChatOpened))));

  Future<void> _add(String name) async => _show(await _addName(name));

  /// One add at a time: `null` while another is under way.
  Future<FoundOutcome?> _addName(String name) async {
    if (_busy || _adding) return null;
    _adding = true;
    setState(() => _error = null);
    final r = await addFoundName(context, name, busy: _setBusy);
    _adding = false;
    return r;
  }

  void _setBusy(bool busy) {
    if (mounted) setState(() => _busy = busy);
  }

  /// Where Message led: the chat (this screen closes), a pending contact's chat (a phone; in the window's dialog,
  /// back to the list, where it waits in its own row), or why the add failed.
  void _show(FoundOutcome? r) {
    if (!mounted) return;
    switch (r) {
      case FoundChat():
        _done();
      case FoundPending(:final id) when widget.page:
        _openPending(id);
      case FoundPending():
        Navigator.of(context).pop(false);
      case FoundFailed(:final text):
        setState(() => _error = text);
      case null:
        break;
    }
  }

  Future<void> _scan() async {
    final link = await scanInviteLink(context, _say);
    if (link == null || !mounted) return;
    await _join(link, scanned: true);
  }

  Future<void> _paste() async {
    String? clip;
    try {
      clip = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    } on Exception {
      clip = null;
    }
    if (!mounted) return;
    await _join(clip != null && looksLikeInviteLink(clip) ? normalizeInviteLink(clip) : null);
  }

  /// The join dialog; a contact it added is selected by the model, and "Add contact" closes behind it.
  Future<void> _join(String? link, {bool scanned = false}) async {
    final m = AppScope.read(context);
    final before = m.selectedLinkId;
    await showJoinDialog(context, link: link, scanned: scanned);
    // The model selects the new contact once `contacts` has it (a moment after the dialog's result).
    for (var i = 0; i < 10 && m.selectedLinkId == before; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (m.selectedLinkId != before) _done();
  }

  /// One plain line under the field: no one has the name, it is the owner's own, or the lookup could not be made.
  String? _findLine(AppLocalizations l) => switch (_find) {
        _Find.missing => l.addContactNoSuchName('@${_asked ?? ''}'),
        _Find.own => l.foundOwn,
        _Find.failed => describeContactsError(l, _findError ?? const XControlException('network', '')),
        _ => null,
      };

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final typed = _name.text;
    final problem = usernameProblem(typed);
    final showProblem = typed.trim().isNotEmpty && problem != null;
    final person = _find == _Find.found ? _person : null;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
      // No "experimental" tag: adding by @name is the main way in, and the tag only worried people.
      Text(l.addContactByName, style: XText.title),
      const SizedBox(height: 8),
      TextField(
        key: const Key('add-username-field'),
        controller: _name,
        autocorrect: false,
        enableSuggestions: false,
        textInputAction: TextInputAction.go,
        keyboardType: TextInputType.visiblePassword,
        inputFormatters: [usernameAtFormatter],
        style: XText.body,
        onChanged: (_) => setState(() {
          _error = null;
          _schedule();
        }),
        onSubmitted: (_) => unawaited(_go()),
        decoration: InputDecoration(
          prefixText: '@',
          hintText: l.usernameHint,
          errorText: showProblem ? usernameProblemText(l, problem) : null,
          errorMaxLines: 3,
          // The hint until there is a result: the result itself says who it is
          helperText: showProblem || _find != null ? null : l.addContactByNameHint,
          helperMaxLines: 3,
        ),
      ),
      const SizedBox(height: 12),
      // The person found takes the button's place: a tap opens their profile
      if (person != null)
        FoundCard(person, onTap: () => unawaited(_openProfile()))
      else
        FilledButton(
          key: const Key('add-username-go'),
          onPressed: problem == null && !_busy ? () => unawaited(_go()) : null,
          child: _busy || _find == _Find.searching
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : Text(l.addContactAdd),
        ),
      if (_findLine(l) case final line?)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Text(line, key: Key('add-found-${_find!.name}'), style: XText.bodyDim),
        ),
      if (_error != null) ErrorLine(_error!, key: const Key('add-username-error')),
      const SizedBox(height: 24),
      _Option(
        key: const Key('add-scan'),
        visible: _canScan,
        icon: Icons.qr_code_scanner_rounded,
        title: l.addContactScan,
        text: l.addContactScanHint,
        onTap: () => unawaited(_scan()),
      ),
      _Option(
        key: const Key('add-my-qr'),
        icon: Icons.qr_code_2_rounded,
        title: l.myQrTitle,
        text: l.addContactMyQrHint,
        onTap: () => unawaited(openMyQr(context)),
      ),
      _Option(
        key: const Key('add-share-link'),
        icon: Icons.ios_share_rounded,
        title: l.addContactShareLink,
        text: l.addContactShareLinkHint,
        onTap: () => unawaited(shareInviteLink(context)),
      ),
      _Option(
        key: const Key('add-paste-link'),
        icon: Icons.content_paste_rounded,
        title: l.phonePasteLink,
        text: l.addContactPasteLinkHint,
        onTap: () => unawaited(_paste()),
      ),
      // The code flow is for computers: on the phone a scan in person verifies as much, with nothing to compare.
      _Option(
        key: const Key('add-with-code'),
        visible: !AppScope.of(context).phone,
        icon: Icons.pin_outlined,
        title: l.addContactWithCode,
        text: l.addContactWithCodeHint,
        onTap: () => unawaited(showInviteDialog(context)),
      ),
    ]);
  }
}

/// Where the lookup of the typed name stands.
enum _Find { searching, found, own, missing, failed }

/// Create a 7-day link and hand it to the system's share sheet; a computer copies it instead.
Future<void> shareInviteLink(BuildContext context) async {
  final m = AppScope.read(context);
  final l = context.l;
  InviteInfo? invite;
  final (done, err) = await confirmOwner(
    context,
    action: l.addContactShareLinkAction,
    cli: 'antenna invite --kind link',
    run: (auth) async {
      final (i, e) = await m.createInvite(InviteKind.link, auth: auth);
      invite = i;
      return e;
    },
  );
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (err != null) {
    messenger?.showSnackBar(SnackBar(content: Text(describeContactsError(l, err))));
    return;
  }
  final link = invite?.link;
  if (!done || link == null || link.isEmpty) return;
  final shared = await TextSharer.instance?.share(l.addContactShareText(link)) ?? false;
  if (shared) return;
  await Clipboard.setData(ClipboardData(text: link));
  messenger?.showSnackBar(SnackBar(key: const Key('add-link-copied'), content: Text(l.addContactLinkCopied)));
}

/// "My QR code": a tall sheet on a phone (the owner 2026-12-01), its own screen on a computer.
Future<void> openMyQr(BuildContext context) => AppScope.read(context).phone
    ? showMyQrSheet(context)
    : Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => const MyQrPage()));

/// The camera's scan of someone's code: the invite link in it, or `null` (closed, or not an invite, said through
/// [say]). A scanned link is joined with `scanned: true`: the code came over a screen in person.
Future<String?> scanInviteLink(BuildContext context, void Function(String) say) async {
  final l = context.l;
  final s = QrScanner.instance;
  if (s == null) return null;
  final String? text;
  try {
    text = await s.scan(prompt: l.addContactScanHint);
  } on Exception {
    if (context.mounted) say(l.phoneScanUnavailable);
    return null;
  }
  if (text == null || !context.mounted) return null;
  if (looksLikeVerifyCode(text)) {
    say(l.addContactScannedVerify);
    return null;
  }
  final link = normalizeInviteLink(text);
  if (link == null) say(l.phoneScanNotInvite);
  return link;
}

/// One way to add someone: an icon, a title and a line under it, as a settings row.
class _Option extends StatelessWidget {
  const _Option(
      {super.key, required this.icon, required this.title, required this.text, required this.onTap, this.visible = true});
  final IconData icon;
  final String title;
  final String text;
  final VoidCallback onTap;
  final bool visible;

  @override
  Widget build(BuildContext context) {
    if (!visible) return const SizedBox.shrink();
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(XRadius.l),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
        child: Row(children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(color: XColors.accentSoft, borderRadius: BorderRadius.circular(XRadius.l)),
            child: Icon(icon, size: 20, color: XColors.accent),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: XText.body.copyWith(fontWeight: FontWeight.w500)),
              const SizedBox(height: 2),
              Text(text, style: XText.bodyDim),
            ]),
          ),
          Icon(Icons.chevron_right_rounded, size: 20, color: XColors.textMute),
        ]),
      ),
    );
  }
}
