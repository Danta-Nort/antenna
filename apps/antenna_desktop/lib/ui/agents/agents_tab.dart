// SPDX-License-Identifier: AGPL-3.0-only
// The phone's Agents tab (D-205; experimental), as Telegram's bots, the GPT Store and Poe show theirs: the person's own
// agents first ("Mine": their personal assistant pinned on top, then the others, then Support), "Create an assistant"
// when the server has an assistant factory, then the catalog by category as one-line cards with one button, Open. Open
// shows the agent's profile in the same sheet as a contact's, with one button, Message, which adds the agent when
// needed (no password: the core checks the name against its own directory's catalog) and opens its chat at once.
// Agent chats are ordinary chats: they show in Chats too. "Create an assistant" waits in place while the factory makes
// it, then opens the new assistant's chat.
//
// Signal-like and minimal: big tap targets, plain words for loading, empty and offline; the layout is one column
// whatever the width (iPhone Duo folded and unfolded, docs/proposals/MOBILE.md), and it keeps no state of its own that
// a fold could lose (the catalog lives in the model).

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/agent_catalog.dart';
import '../../state/app_model.dart';
import '../../state/pictures.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../contact/phone_card.dart' show showPhoneProfileSheet;
import '../contacts/found_person.dart' show FoundPerson;
import '../contacts/pending_chat.dart' show openPendingChat;
import '../home/contact_list.dart' show OpenChatScope;
import '../widgets/badges.dart';
import '../widgets/contact_name.dart';
import '../widgets/person_avatar.dart';
import '../widgets/username_line.dart';

/// The person's language tag for the catalog's texts (`pt-BR`, `en`).
String _lang(BuildContext context) => Localizations.localeOf(context).toLanguageTag();

/// A catalog icon the app can draw (`set1/owl`), else `null` (initials).
ShownPicture? _icon(AppModel m, String? icon) =>
    icon != null && (m.pictureCatalog?.knows(icon) ?? false) ? DrawnPicture(icon) : null;

class AgentsTab extends StatefulWidget {
  const AgentsTab({super.key, this.bottomInset = 0, this.active = true});

  /// Room left at the bottom for the floating tab bar.
  final double bottomInset;

  /// The tab is the one on screen (the tab bar keeps every tab built): the catalog is asked for when it opens, and
  /// again each time it is opened (the core keeps its copy for 10 minutes, so that costs nothing).
  final bool active;

  @override
  State<AgentsTab> createState() => _AgentsTabState();
}

class _AgentsTabState extends State<AgentsTab> {
  /// The first time the tab is shown (and for a new model): load the catalog after this frame.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final cat = AppScope.of(context).agentCatalog;
    if (widget.active && cat.load == CatalogLoad.idle) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) cat.ensureLoaded();
      });
    }
  }

  /// Opened again: asked again (what was shown stays while it loads).
  @override
  void didUpdateWidget(AgentsTab old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) {
      final cat = AppScope.read(context).agentCatalog;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(cat.refresh());
      });
    }
  }

  Future<void> _refresh() async {
    final m = AppScope.read(context);
    await Future.wait([m.agentCatalog.refresh(), m.refreshContacts()]);
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final cat = m.agentCatalog;
    return ListenableBuilder(
      listenable: cat,
      builder: (context, _) {
        final l = context.l;
        final lang = _lang(context);
        final mine = myAgents(m.contacts, cat.catalog, kinds: m.folderState.kinds);
        final factory = cat.catalog.assistantFactory;
        final sections = [
          for (final c in cat.catalog.categories)
            if (cat.catalog.listedIn(c.id) case final agents when agents.isNotEmpty) (c, agents),
        ];
        final Widget? state = switch (cat.load) {
          CatalogLoad.idle => null,
          CatalogLoad.loading => _Note(
              key: const Key('agents-loading'),
              icon: null,
              text: l.agentsLoading,
            ),
          CatalogLoad.failed => _Note(key: const Key('agents-offline'), icon: Icons.cloud_off_rounded, text: l.agentsOffline),
          CatalogLoad.ready when sections.isEmpty && factory == null && mine.isEmpty =>
            _Note(key: const Key('agents-empty'), icon: Icons.smart_toy_outlined, text: l.agentsEmpty),
          CatalogLoad.ready => null,
        };
        // Kept built while another tab is on screen: no animation runs there
        return TickerMode(
          enabled: widget.active,
          child: RefreshIndicator.adaptive(
          onRefresh: _refresh,
          child: ListView(
            key: const Key('agents-tab'),
            physics: const AlwaysScrollableScrollPhysics(),
            padding: EdgeInsets.fromLTRB(16, 8, 16, 24 + widget.bottomInset),
            children: [
              if (mine.isNotEmpty) ...[
                _Header(l.agentsMine, key: const Key('agents-mine')),
                _Group(children: [for (final a in mine) _MineRow(a, lang: lang)]),
                const SizedBox(height: 20),
              ],
              if (factory != null) ...[
                _Group(children: [_CreateRow(factory, creating: cat.creating)]),
                const SizedBox(height: 20),
              ],
              if (sections.isNotEmpty) ...[
                _Header(l.agentsCatalog, key: const Key('agents-catalog'), big: true),
                for (final (c, agents) in sections) ...[
                  _Header(catalogText(c.title, lang), key: Key('agents-category-${c.id}')),
                  _Group(children: [for (final a in agents) _CatalogCard(a, lang: lang)]),
                  const SizedBox(height: 16),
                ],
              ],
              ?state,
            ],
          ),
        ));
      },
    );
  }
}

/// A section title.
class _Header extends StatelessWidget {
  const _Header(this.text, {super.key, this.big = false});
  final String text;
  final bool big;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.fromLTRB(4, big ? 4 : 0, 4, 8),
        child: Text(text,
            style: big
                ? XText.h2.copyWith(fontWeight: FontWeight.w700)
                : XText.title.copyWith(fontWeight: FontWeight.w600, color: XColors.textDim)),
      );
}

/// Rows on one rounded card, as iOS Settings and the contact page group them.
class _Group extends StatelessWidget {
  const _Group({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Material(
        color: XColors.bg1,
        borderRadius: BorderRadius.circular(XRadius.l),
        clipBehavior: Clip.antiAlias,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final (i, w) in children.indexed) ...[
            if (i > 0) Divider(height: 1, indent: 72, color: XColors.line),
            w,
          ],
        ]),
      );
}

/// Loading, empty or offline, in plain words.
class _Note extends StatelessWidget {
  const _Note({super.key, required this.icon, required this.text});
  final IconData? icon;
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 48),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (icon case final i?)
            Icon(i, size: 48, color: XColors.textMute)
          else
            const SizedBox(width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 2.5)),
          const SizedBox(height: 16),
          Text(text, style: XText.bodyDim, textAlign: TextAlign.center),
        ]),
      );
}

/// Opens the chat [open] selected: a pushed page on a narrow screen, the conversation pane on a wide one.
void _openSelected(BuildContext context) => OpenChatScope.maybeOf(context)?.call();

/// "Message": the agent's chat, adding it first when needed; [text] goes first.
Future<void> writeToAgent(BuildContext context, String at, {String? text}) =>
    _openOutcome(context, (m) => m.openAgentChat(at, text: text));

/// Runs [action] and opens what it gave: the chat, the pending chat, or a plain line when it failed.
Future<void> _openOutcome(BuildContext context, Future<AgentChatOutcome> Function(AppModel m) action) async {
  final m = AppScope.read(context);
  final l = context.l;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final open = OpenChatScope.maybeOf(context);
  final r = await action(m);
  switch (r) {
    case AgentChatOpened():
      open?.call();
    case AgentChatPending(:final pending):
      if (context.mounted) await openPendingChat(context, pending);
    case AgentChatFailed():
      messenger?.showSnackBar(SnackBar(content: Text(l.agentsWriteFailed)));
  }
}

/// A row of "Mine": the contact's own picture (or the catalog's), its name and one line; a tap opens its chat.
class _MineRow extends StatelessWidget {
  const _MineRow(this.a, {required this.lang});
  final MyAgent a;
  final String lang;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final c = a.contact;
    final name = contactName(l, c);
    final entryLine = a.entry == null ? '' : catalogText(a.entry!.line, lang);
    final line = a.support
        ? l.supportDescription
        : entryLine.isNotEmpty
            ? entryLine
            : (a.assistant ? l.agentsPersonalAssistant : (c.username == null ? '' : '@${c.username}'));
    return ListTile(
      key: Key('agents-mine-${a.support ? 'support' : a.entry?.at ?? c.username ?? c.linkId}'),
      minTileHeight: 68,
      leading: PersonAvatar(c, size: 48, fallback: _icon(m, a.entry?.icon)),
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.title),
      subtitle: Text(line, maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.bodyDim),
      trailing: a.assistant ? Icon(Icons.push_pin_rounded, size: 18, color: XColors.textMute) : null,
      onTap: () async {
        await m.select(c.linkId);
        if (context.mounted) _openSelected(context);
      },
    );
  }
}

/// "Create an assistant": a name and a picture, then the chat with the new assistant. While the factory makes it, the
/// row says so in place (the state is the model's, so a fold or a rebuild keeps it).
class _CreateRow extends StatelessWidget {
  const _CreateRow(this.factory, {required this.creating});
  final String factory;
  final bool creating;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return ListTile(
      key: const Key('agents-create'),
      minTileHeight: 68,
      leading: Container(
        width: 48,
        height: 48,
        decoration: BoxDecoration(color: XColors.accentSoft, shape: BoxShape.circle),
        child: creating
            ? Center(
                key: const Key('agents-creating'),
                child: SizedBox.square(
                    dimension: 20, child: CircularProgressIndicator(strokeWidth: 2.5, color: XColors.accent)),
              )
            : Icon(Icons.add_rounded, color: XColors.accent, size: 28),
      ),
      title: Text(l.agentsCreateAssistant, style: XText.title.copyWith(color: XColors.accent)),
      subtitle: Text(creating ? l.agentsCreatingAssistant : l.agentsCreateAssistantLine,
          maxLines: 2, style: XText.bodyDim),
      onTap: creating ? null : () => unawaited(_create(context)),
    );
  }

  Future<void> _create(BuildContext context) async {
    final picked = await showModalBottomSheet<(String, String?)>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: XColors.bg0,
      builder: (_) => const _CreateSheet(),
    );
    if (picked == null || !context.mounted) return;
    final (name, icon) = picked;
    final lang = Localizations.localeOf(context).languageCode;
    await _openOutcome(context, (m) => m.createAssistant(factory, name, icon, lang: lang));
  }
}

/// The one step of "Create an assistant": a name and a picture from the app's set.
class _CreateSheet extends StatefulWidget {
  const _CreateSheet();

  @override
  State<_CreateSheet> createState() => _CreateSheetState();
}

class _CreateSheetState extends State<_CreateSheet> {
  final _name = TextEditingController();
  String? _icon;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _done() {
    final name = _name.text.trim();
    if (name.isEmpty) return;
    Navigator.of(context).pop((name, _icon));
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final sets = m.pictureCatalog?.sets ?? const <PictureSetInfo>[];
    final icons = [
      if (sets.isNotEmpty)
        for (final a in sets.first.animals.take(8)) '${sets.first.id}/${a.id}',
    ];
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(l.agentsCreateAssistant, style: XText.h2.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text(l.agentsCreateAssistantLine, style: XText.bodyDim),
          const SizedBox(height: 16),
          TextField(
            key: const Key('assistant-name'),
            controller: _name,
            autofocus: true,
            maxLength: 64,
            textCapitalization: TextCapitalization.words,
            textInputAction: TextInputAction.done,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _done(),
            decoration: InputDecoration(labelText: l.agentsAssistantName, hintText: l.agentsAssistantNameHint),
          ),
          if (icons.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(l.agentsAssistantIcon, style: XText.label),
            const SizedBox(height: 8),
            SizedBox(
              height: 56,
              child: ListView(scrollDirection: Axis.horizontal, children: [
                for (final id in icons)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: InkResponse(
                      key: Key('assistant-icon-$id'),
                      radius: 30,
                      onTap: () => setState(() => _icon = _icon == id ? null : id),
                      child: Container(
                        padding: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: _icon == id ? XColors.accent : Colors.transparent, width: 2),
                        ),
                        child: XAvatar(id, size: 48, picture: DrawnPicture(id)),
                      ),
                    ),
                  ),
              ]),
            ),
          ],
          const SizedBox(height: 16),
          FilledButton(
            key: const Key('assistant-create'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: _name.text.trim().isEmpty ? null : _done,
            child: Text(l.agentsCreate),
          ),
        ]),
      ),
    );
  }
}

/// A catalog card: the icon, the name, one plain line and Open. The card and the button open the profile.
class _CatalogCard extends StatelessWidget {
  const _CatalogCard(this.a, {required this.lang});
  final CatalogAgent a;
  final String lang;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final name = catalogText(a.name, lang);
    final line = catalogText(a.line, lang);
    void open() => unawaited(showAgentProfile(context, a));
    return ListTile(
      key: Key('agents-card-${a.at}'),
      minTileHeight: 72,
      leading: PersonAvatar.found(FoundPerson(a.at, display: name, kind: 'agent', picture: _icon(m, a.icon)), size: 48),
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.title),
      subtitle: line.isEmpty ? null : Text(line, maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.bodyDim),
      trailing: FilledButton.tonal(
        key: Key('agents-open-${a.at}'),
        style: FilledButton.styleFrom(minimumSize: const Size(64, 36), visualDensity: VisualDensity.compact),
        onPressed: open,
        child: Text(l.agentsOpen),
      ),
      onTap: open,
    );
  }
}

/// The agent's profile in the contact page's sheet: its picture, name, `@name` and line, and one button, Message.
Future<void> showAgentProfile(BuildContext context, CatalogAgent a) {
  final open = OpenChatScope.maybeOf(context);
  return showPhoneProfileSheet(
    context,
    key: const Key('agent-profile'),
    child: OpenChatScope(onOpen: open ?? () {}, child: _AgentProfile(a)),
  );
}

class _AgentProfile extends StatefulWidget {
  const _AgentProfile(this.a);
  final CatalogAgent a;

  @override
  State<_AgentProfile> createState() => _AgentProfileState();
}

class _AgentProfileState extends State<_AgentProfile> {
  bool _busy = false;

  Future<void> _write() async {
    if (_busy) return;
    setState(() => _busy = true);
    final nav = Navigator.of(context);
    final m = AppScope.read(context);
    final open = OpenChatScope.maybeOf(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final l = context.l;
    final r = await m.openAgentChat(widget.a.at);
    if (!mounted) return;
    setState(() => _busy = false);
    switch (r) {
      case AgentChatOpened():
        nav.pop();
        open?.call();
      case AgentChatPending(:final pending):
        nav.pop();
        await openPendingChat(nav.context, pending);
      case AgentChatFailed():
        messenger?.showSnackBar(SnackBar(content: Text(l.agentsWriteFailed)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final lang = _lang(context);
    final a = widget.a;
    final c = contactOfAgent(m.contacts, a.at);
    final name = c != null ? contactName(l, c) : catalogText(a.name, lang);
    final line = catalogText(a.line, lang);
    final icon = _icon(m, a.icon);
    return ColoredBox(
      color: XColors.bg0,
      child: ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 32), children: [
        Center(
            child: c != null
                ? PersonAvatar(c, size: 96, fallback: icon)
                : PersonAvatar.found(FoundPerson(a.at, display: name, kind: 'agent', picture: icon), size: 96)),
        const SizedBox(height: 12),
        Text(name,
            key: const Key('agent-profile-name'),
            textAlign: TextAlign.center,
            style: XText.h2.copyWith(fontWeight: FontWeight.w700)),
        UsernameLine(a.at, key: const Key('agent-profile-username')),
        if (line.isNotEmpty || a.assistant) ...[
          const SizedBox(height: 12),
          Text(line.isNotEmpty ? line : l.agentsPersonalAssistant,
              key: const Key('agent-profile-line'), textAlign: TextAlign.center, style: XText.body),
        ],
        const SizedBox(height: 24),
        FilledButton.icon(
          key: const Key('agent-write'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          onPressed: _busy ? null : () => unawaited(_write()),
          icon: _busy
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.chat_bubble_outline_rounded),
          label: Text(l.agentsWrite),
        ),
      ]),
    );
  }
}
