// SPDX-License-Identifier: AGPL-3.0-only
// The username (D-171, CONTACTS §7): optional, offered once on a fresh node (a sheet the person can skip, never shown
// again after), and kept in Settings, where it can be taken, changed, hidden from search or removed. The rules are said
// while typing; the directory's "taken" and "held" come back in plain words. Only the exact name finds anyone: there
// is no listing and no search by part of a name, and the screen says so, because that is what makes a name safe to
// have.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart' show AppModel, Phase;
import '../../state/username.dart';
import '../../theme/x_theme.dart';
import '../app.dart' show AppearanceScope;
import '../app_scope.dart';
import '../widgets/dialog_shell.dart';
import '../widgets/inset_group.dart';
import '../widgets/section_page.dart';
import '../widgets/sheet_close.dart';
import '../widgets/x_buttons.dart';
import 'contacts_text.dart';

/// Settings → Username as its own screen.
Future<void> openUsername(BuildContext context) =>
    Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => const UsernamePage()));

/// The current name in one line: "@name", "@name · hidden from search", or "Not set".
String usernameLine(AppLocalizations l, UsernameInfo? u) {
  final name = u?.name;
  if (name == null) return l.usernameNotSet;
  return u!.hidden ? l.usernameHiddenLine('@$name') : '@$name';
}

/// The Settings line: this person's @name as every screen shows it ([AppModel.myUsername]: the name chosen here
/// while the directory has not taken it, else the core's), "hidden from search" when the core keeps it out.
String usernameSettingLine(AppLocalizations l, AppModel m) {
  final name = m.myUsername;
  if (name == null) return l.usernameNotSet;
  final u = m.username;
  return u != null && u.hidden && u.name == name ? l.usernameHiddenLine('@$name') : '@$name';
}

/// The one look of a name nobody can find yet ([AppModel.usernameNotPublished]): a plain line under the @name.
class UsernameNotPublishedNote extends StatelessWidget {
  const UsernameNotPublishedNote({super.key, this.center = false});

  final bool center;

  @override
  Widget build(BuildContext context) => Text(context.l.usernameNotPublished,
      style: XText.meta, textAlign: center ? TextAlign.center : TextAlign.start);
}

/// The @name line, with [UsernameNotPublishedNote] under it while the directory has not confirmed it.
Widget usernameLineWithNote(BuildContext context, AppModel m, {required Key noteKey, TextStyle? style}) {
  final line = Text(usernameSettingLine(context.l, m), style: style);
  if (!m.usernameNotPublished) return line;
  return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [line, UsernameNotPublishedNote(key: noteKey)]);
}

/// The phone's Settings row: the @name in grey at the right, "Not published yet" under the label while the directory
/// has not confirmed it. My QR code is the button at the top of Settings (settings_header.dart).
class UsernameSettingRow extends StatelessWidget {
  const UsernameSettingRow({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    if (!m.contactsSupported) return const SizedBox.shrink();
    final l = context.l;
    return InsetRow(
      key: const Key('settings-username'),
      icon: Icons.alternate_email_rounded,
      label: l.usernameTitle,
      value: Text(usernameSettingLine(l, m)),
      subtitle: m.usernameNotPublished ? const UsernameNotPublishedNote(key: Key('settings-username-not-published')) : null,
      onTap: () => unawaited(openUsername(context)),
    );
  }
}

/// The window's Settings card (Profile).
class UsernameCard extends StatelessWidget {
  const UsernameCard({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    if (!m.contactsSupported) return const SizedBox.shrink();
    final l = context.l;
    return SectionCard(
      key: const Key('username-card'),
      child: Row(children: [
        Icon(Icons.alternate_email_rounded, size: 24, color: XColors.accent),
        const SizedBox(width: 16),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(l.usernameTitle, style: XText.title),
            const SizedBox(height: 4),
            Text(usernameSettingLine(l, m), key: const Key('username-card-line'), style: XText.bodyDim),
            if (m.usernameNotPublished) const UsernameNotPublishedNote(key: Key('username-card-not-published')),
          ]),
        ),
        const SizedBox(width: 16),
        OutlinedButton(
          key: const Key('username-card-edit'),
          onPressed: () => unawaited(openUsername(context)),
          child: Text(m.username?.name == null ? l.usernameChoose : l.usernameChange),
        ),
      ]),
    );
  }
}

class UsernamePage extends StatelessWidget {
  const UsernamePage({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return Scaffold(
      key: const Key('username-page'),
      backgroundColor: XColors.bg1,
      appBar: AppBar(backgroundColor: XColors.bg1, title: Text(l.usernameTitle)),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: const SingleChildScrollView(padding: EdgeInsets.fromLTRB(16, 8, 16, 24), child: UsernameEditor()),
          ),
        ),
      ),
    );
  }
}

/// The field, its rules and the actions on the current name. [onSaved]: after a name was taken (the sheet closes).
class UsernameEditor extends StatefulWidget {
  const UsernameEditor({super.key, this.onSaved, this.sheet = false});
  final VoidCallback? onSaved;

  /// Inside the first-run sheet: only the field and Save (no hide or remove; there is no name yet).
  final bool sheet;

  @override
  State<UsernameEditor> createState() => _UsernameEditorState();
}

class _UsernameEditorState extends State<UsernameEditor> {
  late final _field = TextEditingController(text: AppScope.read(context).myUsername ?? '');
  // Made at once, not on first use: the phone does not show this field, and dispose must not be its first reader.
  late final TextEditingController _own;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _own = TextEditingController(text: AppearanceScope.read(context)?.profileName ?? '');
  }

  @override
  void dispose() {
    _field.dispose();
    _own.dispose();
    super.dispose();
  }

  Future<void> _run(Future<Object?> Function() op, {String? name}) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final err = await op();
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (err != null) _error = describeContactsError(context.l, err, name: name);
    });
    if (err == null && name != null) widget.onSaved?.call();
  }

  Future<void> _save() async {
    final name = usernameAsTyped(_field.text);
    if (usernameProblem(name) != null || _busy) return;
    final m = AppScope.read(context);
    // Recorded as the chosen name, as Settings → Profile does, so it survives until the core confirms it
    await _run(() => m.chooseUsername(name), name: '@$name');
  }

  Future<void> _remove() async {
    final l = context.l;
    final m = AppScope.read(context);
    final ok = await showXDialog<bool>(
      context,
      (ctx) => XDialogShell(
        title: l.usernameRemoveTitle,
        icon: Icons.alternate_email_rounded,
        width: 440,
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(l.commonCancel)),
          FilledButton(
            key: const Key('username-remove-ok'),
            style: XButtons.destructiveFilled(),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l.usernameRemove),
          ),
        ],
        child: Text(l.usernameRemoveBody, style: XText.body),
      ),
    );
    if (ok != true || !mounted) return;
    await _run(m.removeUsername);
    if (mounted) _field.clear();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final u = m.username;
    final typed = _field.text;
    final problem = usernameProblem(typed);
    final showProblem = typed.trim().isNotEmpty && problem != null;
    // The name as it is now: Save does nothing new, except show a hidden name again or publish one the directory has
    // not confirmed yet.
    final unchanged = u?.name != null && usernameAsTyped(typed) == u!.name;
    final showAgain = unchanged && u.hidden;
    final publishAgain = unchanged && !u.hidden && m.usernameNotPublished;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
      // The owner's name, shown in the requests this node sends (kept on this device). The phone's Settings → Profile
      // edits it already, so its Username page does not ask twice.
      if (AppearanceScope.maybeOf(context) case final look? when !(m.phone && !widget.sheet)) ...[
        TextField(
          key: const Key('profile-name-field'),
          controller: _own,
          maxLength: 64,
          textCapitalization: TextCapitalization.words,
          style: XText.body,
          onChanged: (v) => look.profileName = v,
          decoration: InputDecoration(labelText: l.profileName, helperText: l.profileNameHint, helperMaxLines: 3),
        ),
        const SizedBox(height: 16),
      ],
      if (!widget.sheet) ...[
        Text(l.usernameExplain, style: XText.bodyDim),
        const SizedBox(height: 16),
      ],
      TextField(
        key: const Key('username-field'),
        controller: _field,
        autofocus: widget.sheet,
        autocorrect: false,
        enableSuggestions: false,
        keyboardType: TextInputType.visiblePassword,
        inputFormatters: [usernameAtFormatter],
        textInputAction: TextInputAction.done,
        style: XText.body,
        onChanged: (_) => setState(() => _error = null),
        onSubmitted: (_) => unawaited(_save()),
        decoration: InputDecoration(
          prefixText: '@',
          hintText: l.usernameHint,
          errorText: showProblem ? usernameProblemText(l, problem) : null,
          errorMaxLines: 3,
          helperText: showProblem ? null : l.usernameRules,
          helperMaxLines: 4,
        ),
      ),
      if (!widget.sheet && m.usernameNotPublished && usernameAsTyped(typed) == m.myUsername) ...[
        const SizedBox(height: 8),
        const UsernameNotPublishedNote(key: Key('username-page-not-published')),
      ],
      if (_error != null) ErrorLine(_error!, key: const Key('username-error')),
      const SizedBox(height: 16),
      FilledButton(
        key: Key(widget.sheet ? 'username-sheet-save' : 'username-save'),
        onPressed: problem == null && !_busy && (!unchanged || showAgain || publishAgain)
            ? () => unawaited(_save())
            : null,
        child: Text(showAgain ? l.usernameShow : l.commonSave),
      ),
      if (!widget.sheet && u?.name != null) ...[
        // Who sees the owner's name and picture before adding them (D-207): on by default, as Telegram's public
        // profile photo; an older daemon has no such choice and the switch is not offered
        if (u!.profileShared case final shared?) ...[
          const SizedBox(height: 16),
          SwitchListTile.adaptive(
            key: const Key('username-profile-switch'),
            contentPadding: EdgeInsets.zero,
            value: shared,
            onChanged: _busy ? null : (v) => unawaited(_run(() => m.setUsernameProfile(v))),
            title: Text(l.usernameProfileShare, style: XText.body),
            subtitle: Text(l.usernameProfileShareHint, style: XText.meta),
          ),
        ],
        const SizedBox(height: 24),
        if (u.shown)
          OutlinedButton.icon(
            key: const Key('username-hide'),
            onPressed: _busy ? null : () => unawaited(_run(m.hideUsername)),
            icon: const Icon(Icons.visibility_off_outlined, size: 18),
            label: Text(l.usernameHide),
          ),
        if (u.shown) ...[
          const SizedBox(height: 8),
          Text(l.usernameHideHint, style: XText.meta),
        ],
        if (u.hidden) Text(l.usernameHiddenHint, key: const Key('username-hidden-note'), style: XText.bodyDim),
        if (u.heldUntilMs != null) ...[
          const SizedBox(height: 8),
          Text(usernameHeldLine(l, u.heldUntilMs!), style: XText.meta),
        ],
        const SizedBox(height: 16),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            key: const Key('username-remove'),
            style: XButtons.destructive(),
            onPressed: _busy ? null : () => unawaited(_remove()),
            child: Text(l.usernameRemove),
          ),
        ),
      ],
      if (!widget.sheet && u?.name == null && u?.heldUntilMs != null) ...[
        const SizedBox(height: 8),
        Text(usernameHeldLine(l, u!.heldUntilMs!), style: XText.meta),
      ],
    ]);
  }
}

/// The one-time offer on a fresh node (CONTACTS §7.1): a sheet with the field, Save and "Not now". Whatever the person
/// does, it is not offered again ([onShown] marks it).
Future<void> showUsernameOffer(BuildContext context, {required VoidCallback onShown}) async {
  onShown();
  // A window gets a dialog; a phone, a sheet from the bottom, as phones do.
  if (MediaQuery.sizeOf(context).width >= 600) {
    await showXDialog<void>(
      context,
      (ctx) => XDialogShell(
        key: const Key('username-sheet'),
        title: ctx.l.usernameOfferTitle,
        icon: Icons.alternate_email_rounded,
        width: 480,
        actions: [
          TextButton(
            key: const Key('username-sheet-skip'),
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.l.usernameOfferSkip),
          ),
        ],
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          Text(ctx.l.usernameOfferBody, style: XText.bodyDim),
          const SizedBox(height: 16),
          UsernameEditor(sheet: true, onSaved: () => Navigator.pop(ctx)),
        ]),
      ),
    );
    return;
  }
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: XColors.bg1,
    builder: (sheet) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(sheet).bottom),
      child: SafeArea(
        child: SingleChildScrollView(
          key: const Key('username-sheet'),
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
            Row(children: [
              Expanded(child: Text(sheet.l.usernameOfferTitle, style: XText.h2)),
              const SheetCloseButton(),
            ]),
            const SizedBox(height: 8),
            Text(sheet.l.usernameOfferBody, style: XText.bodyDim),
            const SizedBox(height: 16),
            UsernameEditor(sheet: true, onSaved: () => Navigator.pop(sheet)),
            const SizedBox(height: 8),
            TextButton(
              key: const Key('username-sheet-skip'),
              onPressed: () => Navigator.pop(sheet),
              child: Text(sheet.l.usernameOfferSkip),
            ),
          ]),
        ),
      ),
    ),
  );
}

/// One step of the one-time offer, called by a home screen whenever the model or its tour changes. Returns `true` once
/// the matter is settled for this run (offered now, offered before, not needed, or a daemon without usernames), so the
/// caller stops calling. [tourBusy]: the first-run tour is still to be decided or on screen; the offer waits for it,
/// so the two never stack.
bool usernameOfferStep(BuildContext context, {required bool tourBusy}) {
  final look = AppearanceScope.read(context);
  if (look == null || !look.usernameOfferDue) return true;
  final m = AppScope.read(context);
  if (m.phase != Phase.unlocked || !m.contactsLoaded) return false;
  // A daemon without usernames: nothing to offer now; asked again in a later run, once it has them.
  if (!m.contactsSupported) return true;
  if (!m.usernameLoaded || tourBusy) return false;
  // A fresh node only (no contacts, no name yet); a node in use keeps Settings → Username.
  if (m.contacts.isNotEmpty || m.username?.name != null || m.username?.heldUntilMs != null) {
    look.markUsernameOffered();
    return true;
  }
  unawaited(showUsernameOffer(context, onShown: look.markUsernameOffered));
  return true;
}
