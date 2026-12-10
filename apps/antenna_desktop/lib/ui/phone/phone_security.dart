// SPDX-License-Identifier: AGPL-3.0-only
// The phone's Settings → Security (D-170). Security is one card: Face ID (the window's Touch ID, D-102), then how
// Antenna opens: with a PIN, change it, add (or change) a password next to it, or open with a password instead; with a
// password on a phone that can have a PIN, open with a PIN instead; then Lock now. Every change is confirmed with the
// current PIN or password, which the core checks (and counts, for a PIN). The profile editor is profile_edit.dart.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../state/format.dart';
import '../../state/messages.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../settings/touch_id_card.dart' show showTouchIdEnrollDialog;
import '../widgets/dialog_shell.dart';
import '../widgets/inset_group.dart';
import '../widgets/pin_pad.dart';

/// Settings → Security as one card (the owner 2026-12-01: Signal's grouped cards): Face ID (or Touch ID, a
/// fingerprint), the lines for how Antenna opens, and Lock now, with what locking does under the card.
class PhoneSecurityGroup extends StatelessWidget {
  const PhoneSecurityGroup({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    return InsetGroup(
      footer: Text(l.phoneLockHint),
      children: [
        if (m.touchIdOffered) const PhoneFaceIdRow(),
        ...phoneOpeningRows(context),
        InsetRow(
          key: const Key('phone-lock'),
          icon: Icons.lock_rounded,
          label: l.phoneLock,
          chevron: false,
          onTap: () => unawaited(m.lock()),
        ),
      ],
    );
  }
}

/// Face ID for approvals and unlocking (D-102), the phone's row of the window's Touch ID card: turning it on says what
/// happens and asks the password, then one touch enrolls; turning it off removes the key, with no password (D-84). When
/// the password is asked next, and why Face ID does not work right now, show under the label.
class PhoneFaceIdRow extends StatefulWidget {
  const PhoneFaceIdRow({super.key});

  @override
  State<PhoneFaceIdRow> createState() => _PhoneFaceIdRowState();
}

class _PhoneFaceIdRowState extends State<PhoneFaceIdRow> {
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final m = AppScope.read(context);
      await m.refreshTouchId();
      await m.refreshOwnerKeys();
    });
  }

  Future<void> _set(bool on) async {
    final m = AppScope.read(context);
    final l = context.l;
    setState(() => _error = null);
    if (on) {
      await showTouchIdEnrollDialog(context);
      return;
    }
    final err = await m.disableTouchId();
    if (mounted && err != null) setState(() => _error = describeError(l, err));
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final due = m.passwordDueMs;
    final lines = <(String, Color?)>[
      if (m.touchIdOn)
        (
          due == null || due <= m.now().millisecondsSinceEpoch
              ? l.touchIdPasswordDueNow
              : l.touchIdPasswordDue(formatDate(l, DateTime.fromMillisecondsSinceEpoch(due))),
          null
        ),
      if (m.touchIdFingerprintsChanged) (l.touchIdFingerprintsChanged, XColors.warn),
      if (m.touchIdOn && (!m.touchIdStatus.available || m.touchIdPaused)) (l.touchIdUnavailableNow, XColors.warn),
      if (m.touchIdOn && !(m.ownerKeyRecord?.unlock ?? false)) (l.touchIdNoUnlock, XColors.warn),
      if (_error case final e?) (e, XColors.danger),
    ];
    return InsetRow(
      key: const Key('touchid-card'),
      icon: Icons.face_rounded,
      label: l.touchIdSetting,
      subtitle: lines.isEmpty
          ? null
          : Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              for (final (text, color) in lines)
                Text(text, style: color == null ? null : TextStyle(color: color)),
            ]),
      trailing: Switch.adaptive(
        key: const Key('touchid-switch'),
        value: m.touchIdOn,
        onChanged: m.touchIdBusy ? null : (on) => unawaited(_set(on)),
      ),
    );
  }
}

/// The Settings rows for how Antenna opens; none where the core cannot have a PIN (a computer, Android).
List<Widget> phoneOpeningRows(BuildContext context) {
  final m = AppScope.of(context);
  final l = context.l;
  if (!m.pinAvailable && !m.pinOn) return const [];
  void done(String text) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));
  if (!m.pinOn) {
    return [
      InsetRow(
        key: const Key('pin-use'),
        icon: Icons.pin_rounded,
        label: l.pinSettingsUsePin,
        onTap: () => unawaited(_openChange(context, _Change.usePin, done)),
      ),
    ];
  }
  return [
    InsetRow(
      key: const Key('pin-change'),
      icon: Icons.pin_rounded,
      label: l.pinSettingsChange,
      onTap: () => unawaited(_openChange(context, _Change.pin, done)),
    ),
    InsetRow(
      key: const Key('pin-password'),
      icon: Icons.password_rounded,
      label: m.pinPasswordAdded ? l.pinSettingsChangePassword : l.pinSettingsAddPassword,
      subtitle: m.pinPasswordAdded ? null : Text(l.pinSettingsAddPasswordHint),
      onTap: () => unawaited(_openChange(context, _Change.password, done)),
    ),
    InsetRow(
      key: const Key('pin-switch-password'),
      icon: Icons.swap_horiz_rounded,
      label: l.pinSettingsSwitchToPassword,
      onTap: () => unawaited(_openChange(context, _Change.switchToPassword, done)),
    ),
  ];
}

Future<void> _openChange(BuildContext context, _Change change, void Function(String) done) async {
  final l = context.l;
  final ok = await showXDialog<bool>(context, (_) => _ChangeDialog(change));
  if (ok != true) return;
  done(switch (change) {
    _Change.pin => l.pinChanged,
    _Change.password => l.pwAdded,
    _Change.switchToPassword => l.pinSwitchedToPassword,
    _Change.usePin => l.pinSwitchedToPin,
  });
}

enum _Change { pin, password, switchToPassword, usePin }

/// One change: the current PIN (or password), then the new PIN or password twice.
class _ChangeDialog extends StatefulWidget {
  const _ChangeDialog(this.change);
  final _Change change;

  @override
  State<_ChangeDialog> createState() => _ChangeDialogState();
}

class _ChangeDialogState extends State<_ChangeDialog> {
  final _current = TextEditingController();
  final _new = TextEditingController();
  final _again = TextEditingController();
  String? _error;
  bool _busy = false;

  bool get _newIsPin => widget.change == _Change.pin || widget.change == _Change.usePin;

  @override
  void dispose() {
    _current.dispose();
    _new.dispose();
    _again.dispose();
    super.dispose();
  }

  Future<void> _go() async {
    final m = AppScope.read(context);
    final l = context.l;
    final cur = _current.text;
    final next = _new.text;
    String? bad;
    if (cur.isEmpty) {
      bad = m.pinOn ? l.pinFieldHelper : l.gatePassword;
    } else if (_newIsPin && !RegExp(r'^[0-9]{4,6}$').hasMatch(next)) {
      bad = l.pinFieldHelper;
    } else if (!_newIsPin && next.length < 8) {
      bad = l.gatePasswordTooShort;
    } else if (next != _again.text) {
      bad = _newIsPin ? l.pinMismatch : l.gatePasswordsDiffer;
    }
    if (bad != null) return setState(() => _error = bad);
    setState(() {
      _busy = true;
      _error = null;
    });
    final err = await switch (widget.change) {
      _Change.pin => m.changePin(cur, next),
      _Change.password => m.addPassword(cur, next),
      _Change.switchToPassword => m.switchToPassword(cur, next),
      _Change.usePin => m.usePin(cur, next),
    };
    if (!mounted) return;
    if (err == null) {
      Navigator.pop(context, true);
      return;
    }
    _current.clear();
    setState(() {
      _busy = false;
      _error = describeError(l, err);
    });
  }

  Widget _field(Key key, TextEditingController c, String label, {required bool pin, bool autofocus = false}) =>
      Padding(
        padding: const EdgeInsets.only(top: 12),
        child: TextField(
          key: key,
          controller: c,
          autofocus: autofocus,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          keyboardType: pin ? TextInputType.number : null,
          inputFormatters: pin ? [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(pinMax)] : null,
          decoration: InputDecoration(labelText: label, helperText: pin ? context.l.pinFieldHelper : null),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final title = switch (widget.change) {
      _Change.pin => l.pinSettingsChange,
      _Change.password => m.pinPasswordAdded ? l.pinSettingsChangePassword : l.pinSettingsAddPassword,
      _Change.switchToPassword => l.pinSettingsSwitchToPassword,
      _Change.usePin => l.pinSettingsUsePin,
    };
    return XDialogShell(
      key: const Key('pin-change-dialog'),
      title: title,
      icon: Icons.lock_outline,
      width: 440,
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l.commonCancel)),
        FilledButton(key: const Key('pin-change-ok'), onPressed: _busy ? null : _go, child: Text(l.commonSave)),
      ],
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _field(const Key('pin-current'), _current, m.pinOn ? l.pinCurrentLabel : l.pwCurrentLabel,
            pin: m.pinOn, autofocus: true),
        _field(const Key('pin-new'), _new, _newIsPin ? l.pinNewLabel : l.pwNewLabel, pin: _newIsPin),
        _field(const Key('pin-again'), _again, _newIsPin ? l.pinRepeatTitle : l.gatePasswordAgain, pin: _newIsPin),
        if (_error != null) ErrorLine(_error!),
      ]),
    );
  }
}
