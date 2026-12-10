// SPDX-License-Identifier: AGPL-3.0-only
// The phone's first launch, last step (D-170): one profile page, already filled in, so "Done" works at once. A random
// drawn picture of the three bundled sets, a name (the animal's, in the app's language) and an @name made from the
// animal and four digits; the person changes only what they want. The picture follows a tap on it (the drawn sets
// only: an own photo waits for Settings) and the name and @name follow the picture until the person types in them.
// "Done" sets the picture (`picture_set`, which contacts see), keeps the name and @name on this phone, and the model
// registers the @name in the directory in the background (D-171, state/username_sync.dart: it tries again while the
// directory cannot be reached, and Settings says how it went). This page is the first launch's only @name step: the
// one-time offer of a username (contacts/username_page.dart) is marked done here. Settings → Profile changes all of it
// later, with an own photo too.

import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../state/pictures.dart';
import '../../state/profile.dart';
import '../../state/username.dart';
import '../../theme/x_theme.dart';
import '../app.dart' show AppearanceScope;
import '../app_scope.dart';
import '../pictures/picture_picker.dart';
import '../widgets/profile_picture.dart';

/// The random source of the prefilled picture and @name. Tests set a seeded one.
Random profileRandom = Random.secure();

/// The animal of a drawn picture id (`set1/fox` → `fox`).
String _animalOf(String drawn) => drawn.split('/').last;

/// The animal's name in the app's language (`snow-leopard` → "Snow Leopard").
String animalName(AppLocalizations l, String animal) => l.pictureAnimal(animal.replaceAll('-', '_'));

class ProfileSetup extends StatefulWidget {
  const ProfileSetup({super.key});

  @override
  State<ProfileSetup> createState() => _ProfileSetupState();
}

class _ProfileSetupState extends State<ProfileSetup> {
  final _name = TextEditingController();
  final _username = TextEditingController();
  String? _drawn;
  bool _nameTyped = false;
  bool _usernameTyped = false;
  bool _busy = false;
  String? _usernameError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_prefill()));
  }

  @override
  void dispose() {
    _name.dispose();
    _username.dispose();
    super.dispose();
  }

  Future<void> _prefill() async {
    final m = AppScope.read(context);
    final catalog = m.pictureCatalog ?? await PictureCatalog.load();
    if (!mounted) return;
    final pick = randomDrawn(catalog, profileRandom);
    if (pick == null) return;
    setState(() => _follow(pick.id));
  }

  /// A new picture: the name and @name follow it until the person typed in them.
  void _follow(String drawn) {
    _drawn = drawn;
    final animal = _animalOf(drawn);
    if (!_nameTyped) _name.text = animalName(context.l, animal);
    if (!_usernameTyped) {
      _username.text = suggestUsername(animal, profileRandom);
      _usernameError = null;
    }
  }

  Future<void> _choose() async {
    final id = await chooseDrawnPicture(context, selected: _drawn);
    if (id == null || !mounted) return;
    setState(() => _follow(id));
  }

  Future<void> _done() async {
    final m = AppScope.read(context);
    final l = context.l;
    final username = _username.text.trim().toLowerCase();
    if (usernameFieldError(l, username) case final error?) {
      setState(() => _usernameError = error);
      return;
    }
    setState(() => _busy = true);
    final drawn = _drawn;
    if (drawn != null) {
      try {
        await m.setPicture(drawn: drawn);
      } on Object catch (e) {
        // The picture can be set again in Settings; the first launch does not stop here
        debugPrint('profile: the picture: $e');
      }
    }
    if (!mounted) return;
    AppearanceScope.read(context)?.markUsernameOffered();
    unawaited(m.saveProfile(name: _name.text, username: username));
    m.setupDone();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final drawn = _drawn;
    return Container(
      key: const Key('profile-setup'),
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
      decoration: xPanel(fill: XColors.bg1, border: XColors.line, radius: XRadius.xl, glow: 1),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(l.profileSetupTitle, style: XText.h2, textAlign: TextAlign.center),
        const SizedBox(height: 20),
        Center(
          child: Semantics(
            button: true,
            label: l.pictureChange,
            child: InkWell(
              key: const Key('profile-setup-picture'),
              customBorder: const CircleBorder(),
              onTap: _busy ? null : _choose,
              child: Stack(clipBehavior: Clip.none, children: [
                drawn == null
                    ? Container(
                        width: 120,
                        height: 120,
                        decoration: BoxDecoration(shape: BoxShape.circle, color: XColors.bg2))
                    : PictureFace(DrawnPicture(drawn), size: 120, label: animalName(l, _animalOf(drawn))),
                Positioned(right: 2, bottom: 2, child: _EditBadge()),
              ]),
            ),
          ),
        ),
        const SizedBox(height: 24),
        TextField(
          key: const Key('profile-name'),
          controller: _name,
          textCapitalization: TextCapitalization.words,
          maxLength: 64,
          decoration: InputDecoration(labelText: l.profileNameLabel, counterText: ''),
          onChanged: (_) => _nameTyped = true,
        ),
        const SizedBox(height: 12),
        UsernameField(
          controller: _username,
          error: _usernameError,
          onChanged: (_) => setState(() {
            _usernameTyped = true;
            _usernameError = null;
          }),
        ),
        const SizedBox(height: 20),
        FilledButton(
          key: const Key('profile-setup-done'),
          onPressed: _busy ? null : _done,
          child: Text(l.commonDone),
        ),
        const SizedBox(height: 12),
        Text(l.profileSetupLater, key: const Key('profile-setup-later'), style: XText.meta, textAlign: TextAlign.center),
      ]),
    );
  }
}

/// The small pencil on the picture: it can be changed.
class _EditBadge extends StatelessWidget {
  @override
  Widget build(BuildContext context) => Container(
        width: 30,
        height: 30,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: XColors.accent,
          border: Border.all(color: XColors.bg1, width: 2),
        ),
        child: Icon(Icons.edit_rounded, size: 16, color: XColors.onAccent),
      );
}

/// What is wrong with a typed @name, in words; `null` when it can be kept (empty too: the @name is optional).
String? usernameFieldError(AppLocalizations l, String username) {
  if (!usernameValid(username)) return l.profileUsernameInvalid;
  if (username.isNotEmpty && usernameProblem(username) == UsernameProblem.reserved) return l.usernameReserved;
  return null;
}

/// The @name field: `@` in front, lower-case letters, digits and `_` only (docs/proposals/CONTACTS.md §7.1).
class UsernameField extends StatelessWidget {
  const UsernameField({super.key, required this.controller, this.error, this.onChanged});
  final TextEditingController controller;
  final String? error;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) => TextField(
        key: const Key('profile-username'),
        controller: controller,
        autocorrect: false,
        enableSuggestions: false,
        keyboardType: TextInputType.visiblePassword,
        maxLength: 32,
        inputFormatters: [
          TextInputFormatter.withFunction((old, v) => v.copyWith(text: v.text.toLowerCase())),
          FilteringTextInputFormatter.allow(RegExp('[a-z0-9_]')),
        ],
        decoration: InputDecoration(
          labelText: context.l.profileUsernameLabel,
          prefixText: '@',
          counterText: '',
          errorText: error,
          errorMaxLines: 3,
        ),
        onChanged: onChanged,
      );
}
