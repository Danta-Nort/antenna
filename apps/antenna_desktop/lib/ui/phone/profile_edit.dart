// SPDX-License-Identifier: AGPL-3.0-only
// The phone's profile editor, opened from my page at the top of Settings (settings_header.dart): a page that slides up
// with Cancel at the top left and Save at the top right, as Telegram's and Signal's profile editors on iOS (the owner
// 2026-12-01: the dialog it replaces "does not feel native"). The picture large in the middle with "Change picture"
// under it (a drawn one or an own photo, the picker with its crop), my @name as others find me, then the name and the
// @name each in a card of their own. The @name is registered in the directory (D-171, state/username_sync.dart): Save
// waits for the directory's answer and says a refusal in words under the field, and the page stays; when the directory
// cannot be reached, the @name is kept and sent by itself later, and my page says so.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../state/profile.dart';
import '../../theme/x_theme.dart';
import '../app.dart' show AppearanceScope;
import '../app_scope.dart';
import '../contacts/contacts_text.dart';
import '../pictures/picture_picker.dart';
import '../widgets/inset_group.dart';
import '../widgets/username_line.dart';
import 'profile_setup.dart' show UsernameField, usernameFieldError;

/// The picture's side on the page.
const profileEditPicture = 112.0;

/// Opens the editor over Settings: from the bottom on iOS, as an edit sheet does.
Future<void> openProfileEdit(BuildContext context) => Navigator.of(context)
    .push<void>(MaterialPageRoute(fullscreenDialog: true, builder: (_) => const ProfileEditPage()));

class ProfileEditPage extends StatefulWidget {
  const ProfileEditPage({super.key});

  @override
  State<ProfileEditPage> createState() => _ProfileEditPageState();
}

class _ProfileEditPageState extends State<ProfileEditPage> {
  late final TextEditingController _name;
  late final TextEditingController _username;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final store = AppearanceScope.read(context) as ProfileStore?;
    _name = TextEditingController(text: store?.profileName ?? '');
    _username = TextEditingController(text: store?.profileUsername ?? '');
  }

  @override
  void dispose() {
    _name.dispose();
    _username.dispose();
    super.dispose();
  }

  /// Keeps the name and the @name, and waits for the directory's answer on a new @name: a refusal stays on screen
  /// (the profile keeps the @name it had); no answer closes, and the @name goes by itself later.
  Future<void> _save() async {
    final l = context.l;
    final username = _username.text.trim().toLowerCase();
    if (usernameFieldError(l, username) case final error?) return setState(() => _error = error);
    setState(() {
      _busy = true;
      _error = null;
    });
    final refused = await AppScope.read(context).saveProfile(name: _name.text, username: username, wait: true);
    if (!mounted) return;
    if (refused != null) {
      setState(() {
        _busy = false;
        _error = describeContactsError(l, refused, name: '@$username');
      });
      return;
    }
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final theme = Theme.of(context);
    void pick() => unawaited(showPicturePicker(context));
    // The fields sit in cards, as iOS's: no box of their own inside the card
    final inCard = theme.copyWith(
      inputDecorationTheme: theme.inputDecorationTheme.copyWith(
        filled: false,
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
        errorBorder: InputBorder.none,
        focusedErrorBorder: InputBorder.none,
        disabledBorder: InputBorder.none,
        contentPadding: const EdgeInsets.symmetric(vertical: 12),
      ),
    );
    Widget card(Widget field) => InsetGroup(
          hairlineStart: 16,
          children: [Padding(padding: const EdgeInsets.fromLTRB(16, 0, 16, 4), child: field)],
        );
    return Scaffold(
      key: const Key('profile-edit'),
      backgroundColor: insetPageColor,
      appBar: AppBar(
        backgroundColor: insetPageColor,
        centerTitle: true,
        automaticallyImplyLeading: false,
        leadingWidth: 104,
        leading: Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            key: const Key('profile-cancel'),
            onPressed: () => Navigator.pop(context),
            child: FittedBox(fit: BoxFit.scaleDown, child: Text(l.commonCancel, maxLines: 1)),
          ),
        ),
        title: Text(l.settingsSectionProfile),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 4),
            child: TextButton(
              key: const Key('profile-save'),
              onPressed: _busy ? null : () => unawaited(_save()),
              child: _busy
                  ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator.adaptive(strokeWidth: 2))
                  : Text(l.commonSave, style: const TextStyle(fontWeight: FontWeight.w600)),
            ),
          ),
        ],
      ),
      body: Theme(
        data: inCard,
        child: ListView(
          padding: const EdgeInsets.only(top: 16, bottom: 24),
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          children: [
            Center(
              child: Semantics(
                button: true,
                label: l.pictureChange,
                child: InkWell(
                  key: const Key('profile-edit-picture'),
                  customBorder: const CircleBorder(),
                  onTap: m.picturesSupported ? pick : null,
                  child: const CurrentPicture(size: profileEditPicture),
                ),
              ),
            ),
            const SizedBox(height: 4),
            Center(
              child: TextButton(
                key: const Key('profile-change-picture'),
                onPressed: m.picturesSupported ? pick : null,
                child: Text(l.pictureChange),
              ),
            ),
            // My @name as others find me: a tap copies it, a long press shares it
            Center(child: UsernameLine(m.myUsername, key: const Key('profile-username-line'))),
            const SizedBox(height: 20),
            card(TextField(
              key: const Key('profile-name'),
              controller: _name,
              textCapitalization: TextCapitalization.words,
              maxLength: 64,
              style: XText.body.copyWith(color: XColors.text),
              decoration: InputDecoration(labelText: l.profileNameLabel, counterText: ''),
            )),
            card(UsernameField(controller: _username, error: _error, onChanged: (_) => setState(() => _error = null))),
          ],
        ),
      ),
    );
  }
}
