// SPDX-License-Identifier: AGPL-3.0-only
// The phone app's wording (D-152): the shared screens' Touch ID strings and the gate's computer and window strings
// answer with the phone's own, in both languages, and nothing the phone shows from them still says Touch ID,
// fingerprints, a computer, a window or the daemon.

import 'package:antenna_desktop/l10n/app_localizations.dart';
import 'package:antenna_desktop/phone/phone_l10n.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the phone says Face ID where the window says Touch ID, in English and Russian', () {
    final en = phoneLocalizations(const Locale('en'));
    final ru = phoneLocalizations(const Locale('ru'));
    expect(en.approvalsApproveTouchId, 'Approve with Face ID');
    expect(en.gateUnlockTouchId, 'Unlock with Face ID');
    expect(ru.approvalsApproveTouchId, ru.faceIdApprove);
    expect(ru.approvalsApproveTouchId, isNot(lookupAppLocalizations(const Locale('ru')).approvalsApproveTouchId));
    // The window keeps its own wording.
    expect(lookupAppLocalizations(const Locale('en')).approvalsApproveTouchId, 'Approve with Touch ID');
    // Strings the mixin does not cover stay the generated ones.
    expect(en.phoneAbout, lookupAppLocalizations(const Locale('en')).phoneAbout);
  });

  test('an iPhone with Touch ID (the SE models) says Touch ID, in English and Russian', () {
    final en = phoneLocalizations(const Locale('en'), touchId: true);
    final ru = phoneLocalizations(const Locale('ru'), touchId: true);
    expect(en.approvalsApproveTouchId, 'Approve with Touch ID');
    expect(en.gateUnlockTouchId, 'Unlock with Touch ID');
    expect(ru.gateSignInTouchId, ru.phoneTouchSignIn);
    expect(ru.gateSignInTouchId, contains('Touch ID'));
    expect(en.touchIdFingerprintsChanged, contains('Fingerprints changed'));
    // It is still the phone's own wording: no Mac, computer, window or daemon, and no Face ID left.
    final noPhoneWords = RegExp(r'Face ID|\bMac\b|computer|window|[Dd]aemon|\blid\b|keyboard');
    for (final l in [en, ru]) {
      for (final s in [
        l.gateCreateBody, l.gateDaemonWithWindow, l.touchIdSetting, l.touchIdSettingHint, l.touchIdFingerprintsChanged,
        l.touchIdUnavailableNow, l.touchIdEnrollTitle, l.touchIdEnrollBody, l.touchIdEnrollPassword,
        l.touchIdEnrollWarning, l.approvalsApproveTouchId, l.gateUnlockTouchId, l.gateSignInTouchId,
        l.touchIdNoteUnavailable, l.touchIdNoteLockout, l.touchIdNoteFingerprints, l.touchIdNoteDue,
        l.touchIdNoteFailed, l.touchIdNoteKeyGone, l.touchIdNoteSlot, l.errChallengeInvalid, l.errProofInvalid,
        l.errOwnerKeyUnknown, l.errSlotInvalid, l.touchIdErrCancelled, l.touchIdErrUnavailable, l.touchIdErrLockout,
        l.touchIdErrInvalidated, l.touchIdErrNotEnrolled, l.touchIdErrFailed, l.ownerTouchIdLine,
        l.touchIdCoversTitle, l.touchIdCovers, l.touchIdCoversPassword, l.phoneLockHint,
      ]) {
        expect(s, isNot(matches(noPhoneWords)), reason: s);
      }
    }
    // Face ID stays the default, and the delegate picks by the flag.
    expect(phoneLocalizations(const Locale('en')).gateUnlockTouchId, 'Unlock with Face ID');
    expect(const PhoneLocalizationsDelegate(touchId: true).shouldReload(const PhoneLocalizationsDelegate()), isTrue);
    expect(phoneLocalizationsDelegatesFor(touchId: true).whereType<PhoneLocalizationsDelegate>().single.touchId, isTrue);
  });

  // Russian "fingerprint" (otpechat-) written with escapes: Cyrillic belongs only in the Russian localization.
  final mentions = RegExp('Touch ID|ingerprint|\u0442\u043f\u0435\u0447\u0430\u0442|\\bMac\\b|computer|window|[Dd]aemon');

  test('no overridden string mentions Touch ID, fingerprints, a Mac, a computer, a window or the daemon', () {
    for (final l in [phoneLocalizations(const Locale('en')), phoneLocalizations(const Locale('ru'))]) {
      final shown = <String>[
        l.gateCreateBody, l.gateUnlockBody, l.gateLoginBody, l.gateDaemonWithWindow, l.gateDaemonOutlivesWindow,
        l.gateLoginCli,
        l.touchIdSetting,
        l.touchIdSettingHint,
        l.touchIdFingerprintsChanged,
        l.touchIdUnavailableNow,
        l.touchIdEnrollTitle,
        l.touchIdEnrollBody,
        l.touchIdEnrollPassword,
        l.touchIdEnrollWarning,
        l.approvalsApproveTouchId,
        l.gateUnlockTouchId,
        l.gateSignInTouchId,
        l.touchIdNoteUnavailable,
        l.touchIdNoteLockout,
        l.touchIdNoteFingerprints,
        l.touchIdNoteDue,
        l.touchIdNoteFailed,
        l.touchIdNoteKeyGone,
        l.touchIdNoteSlot,
        l.errChallengeInvalid,
        l.errProofInvalid,
        l.errOwnerKeyUnknown,
        l.errSlotInvalid,
        l.touchIdErrCancelled,
        l.touchIdErrUnavailable,
        l.touchIdErrLockout,
        l.touchIdErrInvalidated,
        l.touchIdErrNotEnrolled,
        l.touchIdErrFailed,
        l.ownerTouchIdLine,
        l.touchIdCoversTitle,
        l.touchIdCovers,
        l.touchIdCoversPassword,
      ];
      for (final s in shown) {
        expect(s, isNot(matches(mentions)), reason: s);
      }
    }
  });

  test('every language of the window gets the phone wording in that language', () {
    for (final locale in AppLocalizations.supportedLocales) {
      for (final touchId in [false, true]) {
        final phone = phoneLocalizations(locale, touchId: touchId);
        final window = lookupAppLocalizations(locale);
        expect(phone.localeName, window.localeName, reason: '$locale');
        expect(phone.approvalsApproveTouchId, touchId ? phone.phoneTouchApprove : phone.faceIdApprove,
            reason: '$locale');
        expect(phone.gateCreateBody, touchId ? phone.phoneTouchGateCreateBody : phone.phoneGateCreateBody,
            reason: '$locale');
        expect(phone.gateCreateBody, isNot(window.gateCreateBody), reason: '$locale');
      }
    }
  });

  test('the phone delegate stands in for the generated one and nothing else', () {
    expect(phoneLocalizationsDelegates.length, AppLocalizations.localizationsDelegates.length);
    expect(phoneLocalizationsDelegates, isNot(contains(AppLocalizations.delegate)));
    expect(phoneLocalizationsDelegates.whereType<PhoneLocalizationsDelegate>(), hasLength(1));
  });
}
