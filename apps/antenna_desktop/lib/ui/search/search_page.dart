// SPDX-License-Identifier: AGPL-3.0-only
// Search, as Signal's (#513): one field over every chat — the chats whose name or @name matches, then the messages whose
// text does, newest first, the matched words in bold — or over one contact's chat (the contact page's Search). A tap opens
// the chat at the message (state/reveal.dart). The messages are searched by the node itself (`search`, CONTROL §45):
// the history never leaves it. A typed @name (with or without the `@`) that is no chat here is looked up in the
// directory a moment after typing stops, as Telegram's global search: the person shows under the chats with their
// picture and name, and a tap opens their profile with Message (D-204, contacts/found_person.dart). Not found, the
// owner's own name, a failed lookup or a daemon without `username_lookup` add nothing: the local search stays as it is.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/format.dart';
import '../../state/username.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../contacts/add_contact.dart' show lookupDelay;
import '../contacts/found_person.dart';
import '../contacts/message_found.dart';
import '../contacts/pending_chat.dart';
import '../home/contact_list.dart' show OpenChatScope;
import '../widgets/contact_name.dart';
import '../widgets/person_avatar.dart';

/// Hits a page asks for.
const searchPageSize = 30;

/// Opens search over every chat, or over [linkId]'s. A chosen result opens its chat: through the phone list's
/// [OpenChatScope] (when [context] is inside the list), and [closeBehind] more routes are closed first (the contact
/// page the search was opened from).
Future<void> openSearch(BuildContext context, {String? linkId, int closeBehind = 0}) {
  final open = OpenChatScope.maybeOf(context);
  return Navigator.of(context).push<void>(MaterialPageRoute(
    builder: (_) => SearchPage(linkId: linkId, onOpen: open, closeBehind: closeBehind),
  ));
}

class SearchPage extends StatefulWidget {
  const SearchPage({super.key, this.linkId, this.onOpen, this.closeBehind = 0});

  /// Only this contact's chat; `null`: every chat.
  final String? linkId;

  /// Opens the selected chat's page (the phone's list); `null` where selecting shows it already.
  final VoidCallback? onOpen;

  /// Routes under the search to close when a result is chosen.
  final int closeBehind;

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  final _q = TextEditingController();
  Timer? _debounce;
  int _run = 0;
  String _query = '';
  List<SearchHit> _hits = const [];
  int? _next;
  bool _busy = false;
  Object? _error;

  /// The lookup of a typed @name (D-204): the name asked, and its answer when someone else has it.
  Timer? _lookup;
  int _lookupRun = 0;
  String? _asked;
  UsernameLookup? _found;

  /// The daemon has no `username_lookup` (an older one): no more lookups.
  bool _older = false;

  /// Message to the found person is under way (its profile, the password prompt, the add).
  bool _messaging = false;
  bool _adding = false;

  @override
  void dispose() {
    _debounce?.cancel();
    _lookup?.cancel();
    _q.dispose();
    super.dispose();
  }

  void _changed(String text) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () => unawaited(_search(text.trim())));
    _scheduleLookup(text);
  }

  /// A valid @name that is no chat here: look it up after [lookupDelay]. Anything else drops the last answer, and an
  /// answer still on its way is for another name.
  void _scheduleLookup(String text) {
    _lookup?.cancel();
    final name = widget.linkId == null && !_older ? normalizeUsername(text) : null;
    if (name != null && name == _asked) return;
    _lookupRun++;
    _asked = null;
    if (_found != null) setState(() => _found = null);
    if (name == null || AppScope.read(context).contacts.any((c) => c.username?.toLowerCase() == name)) return;
    _lookup = Timer(lookupDelay, () => unawaited(_lookUp(name)));
  }

  Future<void> _lookUp(String name) async {
    final run = ++_lookupRun;
    _asked = name;
    final (hit, err) = await AppScope.read(context).lookupUsername(name);
    if (!mounted || run != _lookupRun) return;
    if (err case XControlException(code: XErrorCode.badRequest || XErrorCode.unknownCommand)) _older = true;
    setState(() => _found = hit != null && hit.found && !hit.own ? hit : null);
  }

  Future<void> _search(String q, {bool more = false}) async {
    final run = ++_run;
    if (q.isEmpty) {
      setState(() {
        _query = '';
        _hits = const [];
        _next = null;
        _error = null;
      });
      return;
    }
    setState(() {
      _query = q;
      _busy = true;
      _error = null;
    });
    try {
      final page = await AppScope.read(context)
          .daemon
          .search(q, contact: widget.linkId, before: more ? _next : null, limit: searchPageSize);
      if (!mounted || run != _run) return;
      setState(() {
        _hits = more ? [..._hits, ...page.hits] : page.hits;
        _next = page.nextBefore;
      });
    } on XClientException catch (e) {
      if (mounted && run == _run) setState(() => _error = e);
    } finally {
      if (mounted && run == _run) setState(() => _busy = false);
    }
  }

  void _closeAndOpen() {
    final nav = Navigator.of(context);
    nav.pop();
    for (var i = 0; i < widget.closeBehind; i++) {
      if (nav.canPop()) nav.pop();
    }
    widget.onOpen?.call();
  }

  Future<void> _openChat(ContactInfo c) async {
    await AppScope.read(context).select(c.linkId);
    if (mounted) _closeAndOpen();
  }

  Future<void> _openHit(SearchHit h) async {
    final m = AppScope.read(context);
    _closeAndOpen();
    await m.revealMessage(h.linkId, h.id);
  }

  /// The found person's profile; Message opens their chat as the other results do (added first when they are new), or
  /// their pending chat in place of the search when they cannot be reached yet (D-190).
  Future<void> _message(UsernameLookup hit) async {
    if (_messaging) return;
    _messaging = true;
    final r = await messageFound(context, hit,
        pendingChat: true, add: (name) => addFoundName(context, name, busy: (b) {
              if (mounted) setState(() => _adding = b);
            }));
    _messaging = false;
    if (!mounted) return;
    switch (r) {
      case FoundChat():
        _closeAndOpen();
      case FoundPending(:final id):
        unawaited(Navigator.of(context).pushReplacement(
            MaterialPageRoute<void>(builder: (_) => PendingChatPage(id, onChatOpened: widget.onOpen))));
      case FoundFailed(:final text):
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));
      case null:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final needle = _query.toLowerCase();
    // An @name typed with its `@` finds the chat by its username too
    final bare = needle.startsWith('@') ? needle.substring(1) : needle;
    final chats = widget.linkId != null || needle.isEmpty
        ? const <ContactInfo>[]
        : [
            for (final c in m.contacts)
              if (contactName(l, c).toLowerCase().contains(needle) ||
                  c.label.toLowerCase().contains(needle) ||
                  (bare.isNotEmpty && (c.username?.toLowerCase().contains(bare) ?? false)))
                c,
          ];
    // The person found by the @name, unless they are a chat listed already
    final found = switch (_found) {
      final hit? when !chats.any((c) => c.linkId == hit.linkId || c.username?.toLowerCase() == hit.username) => hit,
      _ => null,
    };
    final rows = <Widget>[
      if (chats.isNotEmpty) _Section(l.searchSectionChats),
      for (final c in chats)
        ListTile(
          key: Key('search-chat-${c.linkId.substring(0, 8)}'),
          leading: PersonAvatar(c, size: 40),
          title: Text(contactName(l, c), maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: c.username == null ? null : Text('@${c.username}', style: XText.meta),
          onTap: () => unawaited(_openChat(c)),
        ),
      if (found != null) ...[
        _Section(l.searchSectionGlobal),
        Padding(
          key: const Key('search-found'),
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: FoundCard(foundPerson(context, found), onTap: () => unawaited(_message(found))),
        ),
      ],
      if (_hits.isNotEmpty) _Section(l.searchSectionMessages),
      for (final h in _hits)
        ListTile(
          key: Key('search-hit-${h.id.substring(0, 8)}'),
          leading: widget.linkId != null ? null : PersonAvatar.link(h.linkId, name: _nameOf(l, m, h), size: 40),
          title: Row(children: [
            Expanded(
              child: Text(h.incoming ? _nameOf(l, m, h) : l.searchYou,
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.title.copyWith(fontSize: 14)),
            ),
            Text(shortStamp(l, h.ts, m.now()), style: XText.meta),
          ]),
          subtitle: Text.rich(_snippet(h.text, needle), maxLines: 2, overflow: TextOverflow.ellipsis),
          onTap: () => unawaited(_openHit(h)),
        ),
      if (_next != null)
        Center(
          child: TextButton(
            key: const Key('search-more'),
            onPressed: _busy ? null : () => unawaited(_search(_query, more: true)),
            child: Text(l.searchMore),
          ),
        ),
      if (_query.isNotEmpty && !_busy && chats.isEmpty && found == null && _hits.isEmpty && _error == null)
        Padding(
          padding: const EdgeInsets.all(32),
          child: Center(child: Text(l.searchNothing, key: const Key('search-nothing'), style: XText.bodyDim)),
        ),
      if (_error != null)
        Padding(
          padding: const EdgeInsets.all(24),
          child: Text(l.searchFailed, key: const Key('search-failed'), style: XText.bodyDim),
        ),
    ];
    return Scaffold(
      key: const Key('search-page'),
      backgroundColor: XColors.bg1,
      appBar: AppBar(
        backgroundColor: XColors.bg1,
        titleSpacing: 0,
        title: TextField(
          key: const Key('search-field'),
          controller: _q,
          autofocus: true,
          textInputAction: TextInputAction.search,
          onChanged: _changed,
          onSubmitted: (t) => unawaited(_search(t.trim())),
          decoration: InputDecoration(
            hintText: widget.linkId == null ? l.searchHint : l.searchInChatHint,
            border: InputBorder.none,
          ),
        ),
        bottom: _busy || _adding
            ? const PreferredSize(preferredSize: Size.fromHeight(2), child: LinearProgressIndicator(minHeight: 2))
            : null,
      ),
      body: ListView(children: rows),
    );
  }

  /// Who wrote a hit: the contact's name as the app shows it.
  String _nameOf(AppLocalizations l, AppModel m, SearchHit h) {
    for (final c in m.contacts) {
      if (c.linkId == h.linkId) return contactName(l, c);
    }
    return h.contact;
  }
}

/// A hit's text around its first match, the matched words in bold.
TextSpan _snippet(String text, String needle) {
  final flat = text.replaceAll('\n', ' ');
  final lower = flat.toLowerCase();
  final at = needle.isEmpty ? -1 : lower.indexOf(needle);
  // A match far into a long text: start a little before it
  final start = at > 40 ? at - 30 : 0;
  final shown = (start > 0 ? '…' : '') + flat.substring(start);
  final offset = start > 0 ? 1 : 0;
  final shownLower = shown.toLowerCase();
  final spans = <InlineSpan>[];
  var from = 0;
  if (needle.isNotEmpty) {
    var i = shownLower.indexOf(needle, offset);
    while (i >= 0) {
      if (i > from) spans.add(TextSpan(text: shown.substring(from, i)));
      spans.add(TextSpan(
          text: shown.substring(i, i + needle.length),
          style: const TextStyle(fontWeight: FontWeight.w700)));
      from = i + needle.length;
      i = shownLower.indexOf(needle, from);
    }
  }
  if (from < shown.length) spans.add(TextSpan(text: shown.substring(from)));
  return TextSpan(style: XText.bodyDim, children: spans);
}

class _Section extends StatelessWidget {
  const _Section(this.title);
  final String title;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
        child: Text(title, style: XText.meta.copyWith(fontWeight: FontWeight.w600)),
      );
}
