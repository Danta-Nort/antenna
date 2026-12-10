// SPDX-License-Identifier: AGPL-3.0-only
// A phone opened with a PIN (D-170, CONTROL §39, experimental): how the node opens (`pin_status`), the steps of the
// phone's first launch after the node was made (Face ID, then the profile), and the Settings actions that change the
// PIN and the password. The core checks the PIN through its slot and counts wrong ones (the waits are its own); the app
// keeps neither the PIN nor a password: the PIN goes where the password goes, in each command, as typed.
//
// Only where the core has the phone's device secret (`available`; the iPhone's keychain gives it). A computer and
// Android keep the password and their own fingerprint unlock (D-142, D-168).

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';

/// The phone's first-launch steps after the node was made.
enum PhoneSetupStep {
  /// Offer Face ID (Touch ID on the SE models).
  faceId,

  /// The picture and the name, prefilled.
  profile,
}

mixin PinMixin on ChangeNotifier {
  XDaemon get daemon;
  void safeNotify();

  /// How this node opens, from the core; `null`: not asked yet, or a core without PINs.
  PinStatusReply? pinStatus;

  /// The phone's first launch is between making the node and the app (Face ID, the profile); `null`: not now.
  PhoneSetupStep? setupStep;

  /// The secret the owner just typed when the node was made, for the Face ID step's enrollment (the core takes the PIN
  /// or the password with it); dropped when that step ends.
  String? _setupSecret;

  /// This node can have a PIN (a phone whose core has the device secret).
  bool get pinAvailable => pinStatus?.available ?? false;

  /// A PIN opens this node: the app asks for the PIN wherever it would ask for the password.
  bool get pinOn => pinStatus?.pin ?? false;

  /// A password added next to the PIN opens it too.
  bool get pinPasswordAdded => pinStatus?.password ?? false;

  /// Ask the core how the node opens. A core without PINs (an older daemon, a computer's) is "no PIN".
  Future<void> refreshPin() async {
    try {
      pinStatus = await daemon.pinStatus();
    } on XClientException {
      pinStatus = null;
    }
    safeNotify();
  }

  /// The node was just made on a phone with [secret] (the PIN, or the password): the setup steps start.
  /// [faceIdOffered]: the phone can turn Face ID on now.
  void startPhoneSetup(String secret, {required bool faceIdOffered}) {
    _setupSecret = faceIdOffered ? secret : null;
    setupStep = faceIdOffered ? PhoneSetupStep.faceId : PhoneSetupStep.profile;
    safeNotify();
  }

  /// The secret for the Face ID step's enrollment (`null` outside it).
  String? get setupSecret => setupStep == PhoneSetupStep.faceId ? _setupSecret : null;

  /// The Face ID step is over (turned on, or "Not now"): the profile next.
  void setupFaceIdDone() {
    _setupSecret = null;
    setupStep = PhoneSetupStep.profile;
    safeNotify();
  }

  /// The profile step is over: the app.
  void setupDone() {
    _setupSecret = null;
    setupStep = null;
    safeNotify();
  }

  /// Change the PIN: [current] is the current PIN (or the password).
  Future<Object?> changePin(String current, String pin) => _pinOp(() => daemon.pinSet(current, pin));

  /// Add a password next to the PIN, or change the added one; [auth] is the PIN or the password.
  Future<Object?> addPassword(String auth, String password) => _pinOp(() => daemon.passwordSet(auth, password));

  /// Open with a password only: the password is added first, then the PIN goes, confirmed with that password.
  Future<Object?> switchToPassword(String auth, String password) => _pinOp(() async {
        await daemon.passwordSet(auth, password);
        await daemon.pinRemove(password);
      });

  /// Open with a PIN instead of the password: [password] confirms it.
  Future<Object?> usePin(String password, String pin) => _pinOp(() => daemon.pinSet(password, pin));

  Future<Object?> _pinOp(Future<void> Function() op) async {
    Object? err;
    try {
      await op();
    } on XClientException catch (e) {
      err = e;
    }
    await refreshPin();
    return err;
  }

  /// The model forgets the PIN state when the keys are locked (it is read again at the gate).
  @protected
  void clearPinSetup() {
    _setupSecret = null;
    setupStep = null;
  }
}
