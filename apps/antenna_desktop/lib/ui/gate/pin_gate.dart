// SPDX-License-Identifier: AGPL-3.0-only
// The phone's way in where its core can have a PIN (D-170): the first screen is already the PIN (4 to 6 digits, typed
// twice) under one line saying what Antenna is, with the password as a link on it; then Face ID offered once, then the profile (profile_setup.dart), then the app. "Use a password instead of a
// PIN" leads to a plain password; the PIN is never chosen for the person. Later, a PIN pad opens the app (Face ID
// first when it is on, by itself once at start and once on each return from the background, as banking apps and
// messengers do, D-131), and the core's wait after wrong PINs is said in minutes or hours. While Face ID is on its way
// or up the keypad stays hidden; it shows when Face ID is cancelled or fails. Only a real return counts: a Face ID
// sheet makes the app `inactive`, never `paused`, so it cannot start another (touch_id.dart, `touchIdOnReturn`). No
// words about nodes, keys or KDFs: the computer's gate keeps those.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../state/app_model.dart';
import '../../state/messages.dart';
import '../../state/pin.dart';
import '../../state/touch_id.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../phone/profile_setup.dart';
import '../security/touch_id_text.dart';
import '../widgets/dialog_shell.dart';
import '../widgets/pin_pad.dart';

/// What the phone's gate shows now, or `null` when the computer's gate applies (no PIN possible here: a computer,
/// Android, an older core).
Widget? pinGateFor(AppModel m) {
  if (m.phase == Phase.unlocked && m.setupStep != null) {
    return switch (m.setupStep!) {
      PhoneSetupStep.faceId => const FaceIdOffer(key: ValueKey('setup-faceid')),
      PhoneSetupStep.profile => const ProfileSetup(key: ValueKey('setup-profile')),
    };
  }
  if (!m.pinAvailable && !m.pinOn) return null;
  return switch (m.phase) {
    Phase.uninitialized => const PinWelcome(key: ValueKey('pin-welcome')),
    Phase.locked || Phase.unlocked => m.pinOn
        ? const PinUnlock(key: ValueKey('pin-unlock'))
        : const PlainPasswordUnlock(key: ValueKey('pw-unlock')),
    Phase.loginRequired => m.pinOn
        ? const PinUnlock(key: ValueKey('pin-login'), login: true)
        : const PlainPasswordUnlock(key: ValueKey('pw-login'), login: true),
    _ => null,
  };
}

/// A PIN or password error in plain words (a wrong PIN says the wait it started).
String describePinError(AppLocalizations l, Object e) => describeError(l, e);

/// A card of the phone's gate: a title, a line under it, and what follows.
class _Step extends StatelessWidget {
  const _Step({super.key, required this.title, this.body, required this.child});
  final String title;
  final String? body;
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.fromLTRB(XSpace.l, XSpace.l, XSpace.l, XSpace.m),
        decoration: xPanel(fill: XColors.bg1, border: XColors.line, radius: XRadius.xl, glow: 1),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(title, style: XText.h2, textAlign: TextAlign.center),
          if (body != null) ...[
            const SizedBox(height: 8),
            // Body size: the phone reads it at iOS's Body (theme/phone_scale.dart)
            Text(body!, style: XText.body.copyWith(color: XColors.textDim), textAlign: TextAlign.center),
          ],
          const SizedBox(height: XSpace.l),
          child,
        ]),
      );
}

enum _WelcomeStep { create, repeat, password }

/// The first launch: create the PIN → repeat it → the core makes the node (or a password instead). No screen before
/// the PIN: the line above it says what Antenna is (the fewer screens, the better: the owner, 2026-12-01).
class PinWelcome extends StatefulWidget {
  const PinWelcome({super.key});

  @override
  State<PinWelcome> createState() => _PinWelcomeState();
}

class _PinWelcomeState extends State<PinWelcome> {
  var _step = _WelcomeStep.create;
  final _pin = PinController();
  String? _first;
  String? _error;

  @override
  void dispose() {
    _pin.dispose();
    super.dispose();
  }

  Future<void> _next(String digits) async {
    final m = AppScope.read(context);
    final l = context.l;
    if (_step == _WelcomeStep.create) {
      setState(() {
        _first = digits;
        _error = null;
        _step = _WelcomeStep.repeat;
      });
      _pin.clear();
      return;
    }
    if (digits != _first) {
      setState(() {
        _first = null;
        _error = l.pinMismatch;
        _step = _WelcomeStep.create;
      });
      _pin.clear();
      return;
    }
    final err = await m.initPin(digits);
    // A made node moves the phone to its next step, which may have closed this page (and its PIN pad) already
    if (!mounted) return;
    _pin.clear();
    setState(() {
      _first = null;
      if (err != null) {
        _error = describePinError(l, err);
        _step = _WelcomeStep.create;
      }
    });
  }

  void _go(_WelcomeStep s) {
    _pin.clear();
    setState(() {
      _first = null;
      _error = null;
      _step = s;
    });
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    return switch (_step) {
      _WelcomeStep.create || _WelcomeStep.repeat => _Step(
          key: ValueKey(_step),
          title: _step == _WelcomeStep.create ? l.pinCreateTitle : l.pinRepeatTitle,
          body: _step == _WelcomeStep.create ? l.pinCreateBody : l.pinRepeatBody,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            PinPad(controller: _pin, buttonLabel: l.pinNext, busy: m.busy, onSubmit: _next),
            if (_error != null) _ErrorText(_error!, key: const Key('pin-error')),
            // The other way in, on the first screen only: not in the middle of repeating the PIN
            if (_step == _WelcomeStep.create) ...[
              TextButton(
                key: const Key('setup-use-password'),
                onPressed: m.busy ? null : () => _go(_WelcomeStep.password),
                // Centred when the phone's larger text wraps it
                child: Text(l.setupUsePassword, textAlign: TextAlign.center),
              ),
            ],
          ]),
        ),
      _WelcomeStep.password => _PasswordCreate(onUsePin: () => _go(_WelcomeStep.create)),
    };
  }
}

class _ErrorText extends StatelessWidget {
  const _ErrorText(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Text(text, style: XText.bodyDim.copyWith(color: XColors.danger), textAlign: TextAlign.center),
      );
}

/// "Use a password instead of a PIN": the password twice, in plain words.
class _PasswordCreate extends StatefulWidget {
  const _PasswordCreate({required this.onUsePin});
  final VoidCallback onUsePin;

  @override
  State<_PasswordCreate> createState() => _PasswordCreateState();
}

class _PasswordCreateState extends State<_PasswordCreate> {
  final _pw = TextEditingController();
  final _pw2 = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _pw.dispose();
    _pw2.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    final m = AppScope.read(context);
    final l = context.l;
    final pw = _pw.text;
    if (pw.length < 8) return setState(() => _error = l.gatePasswordTooShort);
    if (pw != _pw2.text) return setState(() => _error = l.gatePasswordsDiffer);
    setState(() => _error = null);
    final err = await m.init(pw);
    if (!mounted) return;
    if (err != null) setState(() => _error = describeError(l, err));
    _pw.clear();
    _pw2.clear();
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    return _Step(
      key: const Key('setup-password'),
      title: l.pwCreateTitle,
      body: l.pwCreateBody,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        TextField(
          key: const Key('password'),
          controller: _pw,
          autofocus: true,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          decoration: InputDecoration(labelText: l.gatePassword),
        ),
        const SizedBox(height: 12),
        TextField(
          key: const Key('password2'),
          controller: _pw2,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          decoration: InputDecoration(labelText: l.gatePasswordAgain),
          onSubmitted: (_) => _create(),
        ),
        if (_error != null) _ErrorText(_error!, key: const Key('pw-error')),
        const SizedBox(height: 20),
        FilledButton(
          key: const Key('submit'),
          onPressed: m.busy ? null : _create,
          child: Text(l.setupContinue),
        ),
        const SizedBox(height: 8),
        TextButton(
          key: const Key('setup-use-pin'),
          onPressed: m.busy ? null : widget.onUsePin,
          child: Text(l.setupUsePin),
        ),
      ]),
    );
  }
}

/// The PIN pad that opens the app (or, with the keys open, signs in): Face ID first when it is on.
class PinUnlock extends StatefulWidget {
  const PinUnlock({super.key, this.login = false});

  /// The keys are open; only the app's session is needed (`login`).
  final bool login;

  @override
  State<PinUnlock> createState() => _PinUnlockState();
}

class _PinUnlockState extends State<PinUnlock> {
  final _pin = PinController();
  String? _error;
  bool _password = false;
  final _pw = TextEditingController();

  bool _noted = false;

  /// Face ID is on its way or up: the keypad stays hidden until it is cancelled or fails.
  bool _faceFirst = false;

  /// The app back in front (`resumed`): Face ID by itself when it is due ([_faceAuto]).
  late final AppLifecycleListener _life;

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(onResume: _faceAuto);
  }

  /// Once, when the card appears: why Face ID did not open the app, or a wait the core already counts.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_noted) return;
    _noted = true;
    final m = AppScope.read(context);
    final err = m.touchIdGateError;
    if (err != null && TouchIdMixin.fallbackFor(err) != TouchIdFallback.cancelled) {
      _error = touchIdFallbackNote(context.l, m, err) ?? describeError(context.l, err);
    }
    m.touchIdGateError = null;
    _waitNote(m);
    _faceFirst = m.touchIdGateBusy || (m.touchIdAtStart && _faceReady(m));
  }

  @override
  void dispose() {
    _life.dispose();
    _pin.dispose();
    _pw.dispose();
    super.dispose();
  }

  /// A wait the core already counts (the app was closed during it): said before anything is typed.
  void _waitNote(AppModel m) {
    final w = m.pinStatus?.retryAfterMs;
    if (w != null && w > 0) _error = pinWaitText(context.l, w);
  }

  bool _faceReady(AppModel m) => widget.login ? m.touchIdReady : m.touchIdUnlockReady;

  Future<void> _face() async {
    final m = AppScope.read(context);
    final l = context.l;
    setState(() {
      _error = null;
      _faceFirst = true;
    });
    final err = widget.login
        ? await m.signInWithTouchId(reason: l.touchIdReasonSignIn)
        : await m.unlockWithTouchId(reason: l.touchIdReasonUnlock);
    // In: the gate goes, and the keypad does not flash on its way out
    if (!mounted || err == null) return;
    setState(() => _faceFirst = false);
    if (TouchIdMixin.fallbackFor(err) == TouchIdFallback.cancelled) return;
    setState(() => _error = touchIdFallbackNote(l, m, err) ?? describeError(l, err));
  }

  Future<void> _open(String secret) async {
    final m = AppScope.read(context);
    final l = context.l;
    setState(() => _error = null);
    final err = widget.login ? await m.login(secret) : await m.unlock(secret);
    // An open app replaces this gate while it loads, and the gate's fields go with it
    if (!mounted) return;
    _pin.clear();
    _pw.clear();
    if (err == null) return;
    await m.refreshPin();
    if (mounted) setState(() => _error = describePinError(l, err));
  }

  /// The gate opens the Face ID sheet by itself once when the app opens and once on each return from the background
  /// (D-131), only while the app is in front: a gate built before iOS made the app active waits for `resumed`
  /// ([_life]) instead of firing on whatever rebuild comes next, such as the owner's own tap on the Face ID key, which
  /// started a second attempt next to the tapped one.
  void _faceAuto() {
    if (!mounted) return;
    final m = AppScope.read(context);
    if (!m.touchIdAtStart || !_faceReady(m) || m.busy || m.touchIdGateBusy) return;
    final life = WidgetsBinding.instance.lifecycleState;
    if (life != null && life != AppLifecycleState.resumed) return;
    unawaited(_face());
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    if (m.touchIdAtStart && _faceReady(m)) WidgetsBinding.instance.addPostFrameCallback((_) => _faceAuto());
    final waiting = (m.pinStatus?.retryAfterMs ?? 0) > 0;
    final faceLabel = widget.login ? l.gateSignInTouchId : l.gateUnlockTouchId;
    final face = _faceReady(m)
        ? IconButton(
            key: const Key('pin-faceid'),
            tooltip: faceLabel,
            onPressed: m.busy ? null : _face,
            icon: Icon(Icons.face_unlock_outlined, size: 30, color: XColors.accent),
          )
        : null;
    if (_faceFirst && face != null && !_password) {
      // Face ID first, as banking apps and messengers open: no keypad under the sheet
      return _Step(
        key: const Key('pin-face-first'),
        title: faceLabel,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Center(
            child: IconButton(
              key: const Key('pin-face-again'),
              tooltip: faceLabel,
              iconSize: 72,
              onPressed: m.busy || m.touchIdGateBusy ? null : _face,
              icon: Icon(Icons.face_unlock_outlined, color: XColors.accent),
            ),
          ),
          const SizedBox(height: XSpace.m),
          TextButton(
            key: const Key('pin-show-pad'),
            onPressed: () => setState(() => _faceFirst = false),
            child: Text(l.pinEnterInstead),
          ),
        ]),
      );
    }
    if (_password) {
      return _Step(
        key: const Key('pin-password'),
        title: l.pwUnlockTitle,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          TextField(
            key: const Key('password'),
            controller: _pw,
            autofocus: true,
            obscureText: true,
            enableSuggestions: false,
            autocorrect: false,
            decoration: InputDecoration(labelText: l.gatePassword),
            onSubmitted: (v) => v.isEmpty ? null : _open(v),
          ),
          if (_error != null) _ErrorText(_error!, key: const Key('pin-error')),
          const SizedBox(height: 20),
          FilledButton(
            key: const Key('submit'),
            onPressed: m.busy ? null : () => _pw.text.isEmpty ? null : _open(_pw.text),
            child: Text(l.pinOpen),
          ),
          TextButton(
            key: const Key('pin-use-pin'),
            onPressed: () => setState(() {
              _password = false;
              _error = null;
            }),
            child: Text(l.setupUsePin),
          ),
        ]),
      );
    }
    return _Step(
      title: l.pinUnlockTitle,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        PinPad(
          controller: _pin,
          buttonLabel: l.pinOpen,
          busy: m.busy,
          enabled: !waiting,
          corner: face,
          onSubmit: _open,
        ),
        if (_error != null) _ErrorText(_error!, key: const Key('pin-error')),
        if (waiting)
          TextButton(
            key: const Key('pin-recheck'),
            onPressed: () async {
              await m.refreshPin();
              if (mounted) setState(() => _error = null);
              if (mounted) setState(() => _waitNote(m));
            },
            child: Text(l.pinTryAgain),
          ),
        if (m.pinPasswordAdded)
          TextButton(
            key: const Key('pin-use-password'),
            onPressed: () => setState(() {
              _password = true;
              _error = null;
            }),
            child: Text(l.pinUsePassword),
          ),
      ]),
    );
  }
}

/// A phone that opens with a password (chosen instead of a PIN): the password, in plain words; Face ID first when on.
class PlainPasswordUnlock extends StatefulWidget {
  const PlainPasswordUnlock({super.key, this.login = false});
  final bool login;

  @override
  State<PlainPasswordUnlock> createState() => _PlainPasswordUnlockState();
}

class _PlainPasswordUnlockState extends State<PlainPasswordUnlock> {
  final _pw = TextEditingController();
  final _field = FocusNode();
  String? _error;

  /// The app back in front: Face ID by itself when it is due (as [_PinUnlockState._faceAuto]).
  late final AppLifecycleListener _life;

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(onResume: _faceAuto);
  }

  @override
  void dispose() {
    _life.dispose();
    _field.dispose();
    _pw.dispose();
    super.dispose();
  }

  void _faceAuto() {
    if (!mounted) return;
    final m = AppScope.read(context);
    if (!m.touchIdAtStart || !_faceReady(m) || m.busy || m.touchIdGateBusy) return;
    final life = WidgetsBinding.instance.lifecycleState;
    if (life != null && life != AppLifecycleState.resumed) return;
    unawaited(_face());
  }

  bool _faceReady(AppModel m) => widget.login ? m.touchIdReady : m.touchIdUnlockReady;

  Future<void> _face() async {
    final m = AppScope.read(context);
    final l = context.l;
    setState(() => _error = null);
    final err = widget.login
        ? await m.signInWithTouchId(reason: l.touchIdReasonSignIn)
        : await m.unlockWithTouchId(reason: l.touchIdReasonUnlock);
    if (!mounted || err == null) return;
    // The keyboard only now: Face ID was cancelled or failed
    _field.requestFocus();
    if (TouchIdMixin.fallbackFor(err) == TouchIdFallback.cancelled) return;
    setState(() => _error = touchIdFallbackNote(l, m, err) ?? describeError(l, err));
  }

  Future<void> _open() async {
    final m = AppScope.read(context);
    final pw = _pw.text;
    if (pw.isEmpty) return;
    setState(() => _error = null);
    final err = widget.login ? await m.login(pw) : await m.unlock(pw);
    if (!mounted) return;
    _pw.clear();
    if (err != null) setState(() => _error = describePinError(context.l, err));
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    if (m.touchIdAtStart && _faceReady(m)) WidgetsBinding.instance.addPostFrameCallback((_) => _faceAuto());
    return _Step(
      title: l.pwUnlockTitle,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (_faceReady(m)) ...[
          FilledButton.icon(
            key: const Key('touchid-unlock'),
            onPressed: m.busy ? null : _face,
            icon: const Icon(Icons.face_unlock_outlined, size: 20),
            label: Text(widget.login ? l.gateSignInTouchId : l.gateUnlockTouchId),
          ),
          const SizedBox(height: 16),
        ],
        TextField(
          key: const Key('password'),
          controller: _pw,
          focusNode: _field,
          autofocus: !_faceReady(m),
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          decoration: InputDecoration(labelText: l.gatePassword),
          onSubmitted: (_) => _open(),
        ),
        if (_error != null) _ErrorText(_error!, key: const Key('pw-error')),
        const SizedBox(height: 20),
        (_faceReady(m) ? OutlinedButton.new : FilledButton.new)(
          key: const Key('submit'),
          onPressed: m.busy ? null : _open,
          child: Text(l.pinOpen),
        ),
      ]),
    );
  }
}

/// After the node was made: Face ID (Touch ID on the SE models) offered once, with the PIN or password just typed.
class FaceIdOffer extends StatefulWidget {
  const FaceIdOffer({super.key});

  @override
  State<FaceIdOffer> createState() => _FaceIdOfferState();
}

class _FaceIdOfferState extends State<FaceIdOffer> {
  String? _error;
  bool _busy = false;

  Future<void> _on() async {
    final m = AppScope.read(context);
    final l = context.l;
    final secret = m.setupSecret;
    if (secret == null) return m.setupFaceIdDone();
    setState(() {
      _busy = true;
      _error = null;
    });
    final err = await m.enrollTouchId(secret, reason: l.touchIdReasonEnroll);
    if (!mounted) return;
    setState(() => _busy = false);
    if (err == null || TouchIdMixin.fallbackFor(err) == TouchIdFallback.cancelled) {
      if (err == null) m.setupFaceIdDone();
      return;
    }
    setState(() => _error = describeError(l, err));
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    return _Step(
      title: l.pinFaceIdTitle,
      body: l.pinFaceIdBody,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Icon(Icons.face_unlock_outlined, size: 56, color: XColors.accent),
        const SizedBox(height: 20),
        FilledButton(
          key: const Key('setup-faceid-on'),
          onPressed: _busy || m.touchIdBusy ? null : _on,
          child: Text(l.pinFaceIdOn),
        ),
        const SizedBox(height: 8),
        TextButton(
          key: const Key('setup-faceid-later'),
          onPressed: _busy ? null : m.setupFaceIdDone,
          child: Text(l.pinNotNow),
        ),
        if (_error != null) ErrorLine(_error!),
      ]),
    );
  }
}
