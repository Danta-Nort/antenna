// SPDX-License-Identifier: AGPL-3.0-only
// A new group, as Signal and WhatsApp make one: first who is in it (ticks on the owner's contacts), then its name, then
// Create. The creator is the admin, the only one who adds and removes members in this stage (D-155); each contact gets
// an invitation and is in once their owner accepts. A contact whose Antenna cannot take groups yet, or who is not
// online to learn about the group, is named afterwards with why, and the group is made anyway.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../widgets/contact_name.dart';
import '../widgets/person_avatar.dart';
import 'group_rows.dart';
import 'group_text.dart';

/// Opens "New group"; when it made one, the group opens.
Future<void> showNewGroup(BuildContext context) async {
  final id = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => const NewGroupPage()));
  if (id != null && context.mounted) openGroupChat(context, id);
}

class NewGroupPage extends StatefulWidget {
  const NewGroupPage({super.key});

  @override
  State<NewGroupPage> createState() => _NewGroupPageState();
}

class _NewGroupPageState extends State<NewGroupPage> {
  final Set<String> _picked = {};
  final _name = TextEditingController();
  bool _naming = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    final name = _name.text.trim();
    if (name.isEmpty || _busy) return;
    final m = AppScope.read(context);
    final l = context.l;
    final nav = Navigator.of(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final (g, failed) = await m.createGroup(name, [for (final c in m.contacts) if (_picked.contains(c.linkId)) c.linkId]);
      if (failed.isNotEmpty) {
        final who = [
          for (final e in failed.entries) '${m.contactById(e.key)?.label ?? e.key}: ${groupInviteError(l, e.value)}',
        ].join('\n');
        messenger?.showSnackBar(SnackBar(content: Text(l.groupInviteFailed(who)), duration: const Duration(seconds: 8)));
      }
      nav.pop(g.groupId);
    } on XControlException catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e.code == XErrorCode.badRequest ? l.groupNameInvalid : e.message;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return Scaffold(
      backgroundColor: XColors.bg1,
      appBar: AppBar(
        backgroundColor: XColors.bg1,
        title: Text(l.groupNew),
        // The naming step's back returns to the picking step, with the same back as every screen's
        leading: _naming ? BackButton(onPressed: () => setState(() => _naming = false)) : null,
      ),
      body: SafeArea(child: _naming ? _nameStep(l) : _pickStep(l)),
    );
  }

  Widget _pickStep(AppLocalizations l) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(l.groupPickTitle, style: XText.h2),
            const SizedBox(height: 4),
            Text(l.groupPickHint, style: XText.body.copyWith(color: XColors.textDim)),
          ]),
        ),
        Expanded(
          child: GroupContactPicker(
            picked: _picked,
            onChanged: () => setState(() {}),
          ),
        ),
        _BottomButton(
          key: const Key('group-next'),
          label: _picked.isEmpty ? l.groupNext : l.groupNextCount(_picked.length),
          onPressed: _picked.isEmpty ? null : () => setState(() => _naming = true),
        ),
      ]);

  Widget _nameStep(AppLocalizations l) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Expanded(
          child: ListView(padding: const EdgeInsets.fromLTRB(20, 8, 20, 8), children: [
            Center(
              child: ValueListenableBuilder<TextEditingValue>(
                valueListenable: _name,
                builder: (context, v, _) => GroupAvatar(v.text.trim().isEmpty ? '?' : v.text.trim(), size: 88),
              ),
            ),
            const SizedBox(height: 20),
            TextField(
              key: const Key('group-name'),
              controller: _name,
              autofocus: true,
              maxLength: 64,
              textCapitalization: TextCapitalization.sentences,
              style: XText.body.copyWith(fontSize: XType.h3),
              onChanged: (_) => setState(() => _error = null),
              onSubmitted: (_) => unawaited(_create()),
              decoration: InputDecoration(
                labelText: l.groupNameLabel,
                hintText: l.groupNameHint,
                errorText: _error,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Text(l.groupAdminNote, style: XText.body.copyWith(color: XColors.textDim)),
            const SizedBox(height: 16),
            Text(l.groupMembersCount(_picked.length + 1), style: XText.label),
            const SizedBox(height: 8),
            Wrap(spacing: 12, runSpacing: 12, children: [
              for (final c in AppScope.of(context).contacts)
                if (_picked.contains(c.linkId))
                  SizedBox(
                    width: 72,
                    child: Column(children: [
                      PersonAvatar(c, size: 48),
                      const SizedBox(height: 4),
                      Text(contactName(context.l, c), maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.bodyDim),
                    ]),
                  ),
            ]),
          ]),
        ),
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: _name,
          builder: (context, v, _) => _BottomButton(
            key: const Key('group-create'),
            label: l.groupCreate,
            busy: _busy,
            onPressed: v.text.trim().isEmpty || _busy ? null : () => unawaited(_create()),
          ),
        ),
      ]);
}

/// The owner's people contacts with a tick each; [exclude]: links already in the group (shown ticked and fixed).
class GroupContactPicker extends StatelessWidget {
  const GroupContactPicker({super.key, required this.picked, required this.onChanged, this.exclude = const {}});
  final Set<String> picked;
  final VoidCallback onChanged;
  final Set<String> exclude;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    // People: a contact whose side is only an agent is not someone to add to a family group, and neither is a message
    // request, a contact who has not accepted yet or a blocked one (the daemon refuses them too)
    final people = [
      for (final c in m.contacts)
        if (c.peerKind != 'agent' &&
            c.state == ContactState.active &&
            c.closeness != Closeness.blocked)
          c,
    ];
    if (people.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(l.groupNoContacts, textAlign: TextAlign.center, style: XText.body.copyWith(color: XColors.textDim)),
        ),
      );
    }
    return ListView(padding: const EdgeInsets.symmetric(horizontal: 8), children: [
      for (final c in people)
        CheckboxListTile(
          key: Key('group-pick-${c.label}'),
          value: exclude.contains(c.linkId) || picked.contains(c.linkId),
          onChanged: exclude.contains(c.linkId)
              ? null
              : (v) {
                  v == true ? picked.add(c.linkId) : picked.remove(c.linkId);
                  onChanged();
                },
          controlAffinity: ListTileControlAffinity.trailing,
          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
          secondary: PersonAvatar(c, size: 44),
          title: Text(contactName(context.l, c), style: XText.title),
          subtitle: exclude.contains(c.linkId) ? Text(l.groupAlreadyIn, style: XText.bodyDim) : null,
        ),
    ]);
  }
}

class _BottomButton extends StatelessWidget {
  const _BottomButton({super.key, required this.label, required this.onPressed, this.busy = false});
  final String label;
  final VoidCallback? onPressed;
  final bool busy;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
        child: FilledButton(
          onPressed: onPressed,
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          child: busy
              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
              : Text(label, style: const TextStyle(fontSize: XType.h3, fontWeight: FontWeight.w600)),
        ),
      );
}
