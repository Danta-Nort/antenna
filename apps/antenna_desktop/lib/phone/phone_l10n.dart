// SPDX-License-Identifier: AGPL-3.0-only
// The phone app's strings where the window's say Touch ID or fingerprints, or speak of a computer, a window and a
// daemon (D-152): on an iPhone the same Secure Enclave proofs (D-102) are confirmed with Face ID, on Android with a
// fingerprint and a Keystore key (D-142), and the core runs inside the app. The phone texts are their own keys in the
// ARB files; this mixin only makes the shared screens show
// them, so the window's code keeps one getter per string.

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../l10n/app_localizations.dart';
import '../l10n/app_localizations_de.dart';
import '../l10n/app_localizations_en.dart';
import '../l10n/app_localizations_es.dart';
import '../l10n/app_localizations_fr.dart';
import '../l10n/app_localizations_hi.dart';
import '../l10n/app_localizations_it.dart';
import '../l10n/app_localizations_ja.dart';
import '../l10n/app_localizations_ko.dart';
import '../l10n/app_localizations_pl.dart';
import '../l10n/app_localizations_pt.dart';
import '../l10n/app_localizations_ru.dart';
import '../l10n/app_localizations_tr.dart';
import '../l10n/app_localizations_uk.dart';
import '../l10n/app_localizations_zh.dart';

/// The window's Touch ID and computer strings answered with the phone's own.
mixin PhoneWording on AppLocalizations {
  @override
  String get gateCreateBody => phoneGateCreateBody;
  @override
  String get pictureAboutMine => phonePictureAboutMine;
  @override
  String get gateUnlockBody => phoneGateUnlockBody;
  @override
  String get gateLoginBody => phoneGateLoginBody;
  @override
  String get gateDaemonWithWindow => phoneGateWhileOpen;
  @override
  String get gateDaemonOutlivesWindow => phoneGateWhileOpenLong;
  @override
  String get gateLoginCli => phoneGateLoginHint;
  @override
  String get touchIdSetting => faceIdSetting;
  @override
  String get touchIdSettingHint => faceIdSettingHint;
  @override
  String get touchIdFingerprintsChanged => faceIdChanged;
  @override
  String get touchIdUnavailableNow => faceIdUnavailableNow;
  @override
  String get touchIdEnrollTitle => faceIdEnrollTitle;
  @override
  String get touchIdEnrollBody => faceIdEnrollBody;
  @override
  String get touchIdEnrollPassword => faceIdEnrollPassword;
  @override
  String get touchIdEnrollWarning => faceIdEnrollWarning;
  @override
  String get approvalsApproveTouchId => faceIdApprove;
  @override
  String get gateUnlockTouchId => faceIdUnlock;
  @override
  String get gateSignInTouchId => faceIdSignIn;
  @override
  String get touchIdNoteUnavailable => faceIdNoteUnavailable;
  @override
  String get touchIdNoteLockout => faceIdNoteLockout;
  @override
  String get touchIdNoteFingerprints => faceIdNoteChanged;
  @override
  String get touchIdNoteDue => faceIdNoteDue;
  @override
  String get touchIdNoteFailed => faceIdNoteFailed;
  @override
  String get touchIdNoteKeyGone => faceIdNoteKeyGone;
  @override
  String get touchIdNoteSlot => faceIdNoteSlot;
  @override
  String get errChallengeInvalid => faceIdErrChallengeInvalid;
  @override
  String get errProofInvalid => faceIdErrProofInvalid;
  @override
  String get errOwnerKeyUnknown => faceIdErrOwnerKeyUnknown;
  @override
  String get errSlotInvalid => faceIdErrSlotInvalid;
  @override
  String get touchIdErrCancelled => faceIdErrCancelled;
  @override
  String get touchIdErrUnavailable => faceIdErrUnavailable;
  @override
  String get touchIdErrLockout => faceIdErrLockout;
  @override
  String get touchIdErrInvalidated => faceIdErrInvalidated;
  @override
  String get touchIdErrNotEnrolled => faceIdErrNotEnrolled;
  @override
  String get touchIdErrFailed => faceIdErrFailed;
  @override
  String get ownerTouchIdLine => faceIdOwnerLine;
  @override
  String get touchIdCoversTitle => faceIdCoversTitle;
  @override
  String get touchIdCovers => faceIdCovers;
  @override
  String get touchIdCoversPassword => faceIdCoversPassword;
  @override
  String get touchIdReasonEnroll => faceIdReasonEnroll;
  @override
  String get touchIdNoUnlock => faceIdNoUnlock;
  @override
  String get ownerPasswordHelper => phoneOwnerPasswordHelper;
  @override
  String get composerAttach => phoneComposerAttach;
  @override
  String get composerSend => phoneComposerSend;
}

/// The same strings on Android (D-142, D-168): a fingerprint (BiometricPrompt and Keystore keys) instead of Face ID, a
/// core that stays connected in the background, and the gallery instead of Photos.
mixin AndroidWording on AppLocalizations {
  @override
  String get gateCreateBody => androidGateCreateBody;
  @override
  String get gateUnlockBody => phoneGateUnlockBody;
  @override
  String get gateLoginBody => phoneGateLoginBody;
  @override
  String get gateDaemonWithWindow => androidGateWhileOpen;
  @override
  String get gateDaemonOutlivesWindow => androidGateWhileOpenLong;
  @override
  String get gateLoginCli => androidGateLoginHint;
  @override
  String get touchIdSetting => fingerprintSetting;
  @override
  String get touchIdSettingHint => fingerprintSettingHint;
  @override
  String get touchIdFingerprintsChanged => fingerprintChanged;
  @override
  String get touchIdUnavailableNow => fingerprintUnavailableNow;
  @override
  String get touchIdEnrollTitle => fingerprintEnrollTitle;
  @override
  String get touchIdEnrollBody => fingerprintEnrollBody;
  @override
  String get touchIdEnrollPassword => fingerprintEnrollPassword;
  @override
  String get touchIdEnrollWarning => fingerprintEnrollWarning;
  @override
  String get approvalsApproveTouchId => fingerprintApprove;
  @override
  String get gateUnlockTouchId => fingerprintUnlock;
  @override
  String get gateSignInTouchId => fingerprintSignIn;
  @override
  String get touchIdNoteUnavailable => fingerprintNoteUnavailable;
  @override
  String get touchIdNoteLockout => fingerprintNoteLockout;
  @override
  String get touchIdNoteFingerprints => fingerprintNoteChanged;
  @override
  String get touchIdNoteDue => fingerprintNoteDue;
  @override
  String get touchIdNoteFailed => fingerprintNoteFailed;
  @override
  String get touchIdNoteKeyGone => fingerprintNoteKeyGone;
  @override
  String get touchIdNoteSlot => fingerprintNoteSlot;
  @override
  String get errChallengeInvalid => fingerprintErrChallengeInvalid;
  @override
  String get errProofInvalid => fingerprintErrProofInvalid;
  @override
  String get errOwnerKeyUnknown => fingerprintErrOwnerKeyUnknown;
  @override
  String get errSlotInvalid => fingerprintErrSlotInvalid;
  @override
  String get touchIdErrCancelled => fingerprintErrCancelled;
  @override
  String get touchIdErrUnavailable => fingerprintErrUnavailable;
  @override
  String get touchIdErrLockout => fingerprintErrLockout;
  @override
  String get touchIdErrInvalidated => fingerprintErrInvalidated;
  @override
  String get touchIdErrNotEnrolled => fingerprintErrNotEnrolled;
  @override
  String get touchIdErrFailed => fingerprintErrFailed;
  @override
  String get ownerTouchIdLine => fingerprintOwnerLine;
  @override
  String get touchIdCoversTitle => fingerprintCoversTitle;
  @override
  String get touchIdCovers => fingerprintCovers;
  @override
  String get touchIdCoversPassword => fingerprintCoversPassword;
  @override
  String get touchIdEnrollNoHpke => fingerprintEnrollNoHpke;
  @override
  String get touchIdReasonEnroll => fingerprintReasonEnroll;
  @override
  String get touchIdNoUnlock => fingerprintNoUnlock;
  @override
  String get ownerPasswordHelper => phoneOwnerPasswordHelper;
  @override
  String get phoneLockHint => androidLockHint;
  @override
  String get filesSaveToPhotos => androidSaveToGallery;
  @override
  String get filesSavedToPhotos => androidSavedToGallery;
  @override
  String get filesPhotosDenied => androidGalleryFailed;
}

/// The same strings for an iPhone with Touch ID (the SE models): Touch ID and fingerprints instead of Face ID.
mixin PhoneTouchIdWording on AppLocalizations {
  @override
  String get gateCreateBody => phoneTouchGateCreateBody;
  @override
  String get phoneLockHint => phoneTouchLockHint;
  @override
  String get touchIdSetting => phoneTouchSetting;
  @override
  String get touchIdSettingHint => phoneTouchSettingHint;
  @override
  String get touchIdFingerprintsChanged => phoneTouchChanged;
  @override
  String get touchIdUnavailableNow => phoneTouchUnavailableNow;
  @override
  String get touchIdEnrollTitle => phoneTouchEnrollTitle;
  @override
  String get touchIdEnrollBody => phoneTouchEnrollBody;
  @override
  String get touchIdEnrollPassword => phoneTouchEnrollPassword;
  @override
  String get touchIdEnrollWarning => phoneTouchEnrollWarning;
  @override
  String get approvalsApproveTouchId => phoneTouchApprove;
  @override
  String get gateUnlockTouchId => phoneTouchUnlock;
  @override
  String get gateSignInTouchId => phoneTouchSignIn;
  @override
  String get touchIdNoteUnavailable => phoneTouchNoteUnavailable;
  @override
  String get touchIdNoteLockout => phoneTouchNoteLockout;
  @override
  String get touchIdNoteFingerprints => phoneTouchNoteChanged;
  @override
  String get touchIdNoteDue => phoneTouchNoteDue;
  @override
  String get touchIdNoteFailed => phoneTouchNoteFailed;
  @override
  String get touchIdNoteKeyGone => phoneTouchNoteKeyGone;
  @override
  String get touchIdNoteSlot => phoneTouchNoteSlot;
  @override
  String get errChallengeInvalid => phoneTouchErrChallengeInvalid;
  @override
  String get errProofInvalid => phoneTouchErrProofInvalid;
  @override
  String get errOwnerKeyUnknown => phoneTouchErrOwnerKeyUnknown;
  @override
  String get errSlotInvalid => phoneTouchErrSlotInvalid;
  @override
  String get touchIdErrCancelled => phoneTouchErrCancelled;
  @override
  String get touchIdErrUnavailable => phoneTouchErrUnavailable;
  @override
  String get touchIdErrLockout => phoneTouchErrLockout;
  @override
  String get touchIdErrInvalidated => phoneTouchErrInvalidated;
  @override
  String get touchIdErrNotEnrolled => phoneTouchErrNotEnrolled;
  @override
  String get touchIdErrFailed => phoneTouchErrFailed;
  @override
  String get ownerTouchIdLine => phoneTouchOwnerLine;
  @override
  String get touchIdCoversTitle => phoneTouchCoversTitle;
  @override
  String get touchIdCovers => phoneTouchCovers;
  @override
  String get touchIdCoversPassword => phoneTouchCoversPassword;
  @override
  String get pinFaceIdTitle => pinTouchIdTitle;
  @override
  String get pinFaceIdBody => pinTouchIdBody;
  @override
  String get pinFaceIdOn => pinTouchIdOn;
}

class _PhoneDe extends AppLocalizationsDe with PhoneWording {}

class _PhoneTouchDe extends AppLocalizationsDe with PhoneWording, PhoneTouchIdWording {}

class _PhoneEn extends AppLocalizationsEn with PhoneWording {}

class _PhoneTouchEn extends AppLocalizationsEn with PhoneWording, PhoneTouchIdWording {}

class _PhoneEs extends AppLocalizationsEs with PhoneWording {}

class _PhoneTouchEs extends AppLocalizationsEs with PhoneWording, PhoneTouchIdWording {}

class _PhoneFr extends AppLocalizationsFr with PhoneWording {}

class _PhoneTouchFr extends AppLocalizationsFr with PhoneWording, PhoneTouchIdWording {}

class _PhoneHi extends AppLocalizationsHi with PhoneWording {}

class _PhoneTouchHi extends AppLocalizationsHi with PhoneWording, PhoneTouchIdWording {}

class _PhoneIt extends AppLocalizationsIt with PhoneWording {}

class _PhoneTouchIt extends AppLocalizationsIt with PhoneWording, PhoneTouchIdWording {}

class _PhoneJa extends AppLocalizationsJa with PhoneWording {}

class _PhoneTouchJa extends AppLocalizationsJa with PhoneWording, PhoneTouchIdWording {}

class _PhoneKo extends AppLocalizationsKo with PhoneWording {}

class _PhoneTouchKo extends AppLocalizationsKo with PhoneWording, PhoneTouchIdWording {}

class _PhonePl extends AppLocalizationsPl with PhoneWording {}

class _PhoneTouchPl extends AppLocalizationsPl with PhoneWording, PhoneTouchIdWording {}

class _PhonePt extends AppLocalizationsPt with PhoneWording {}

class _PhoneTouchPt extends AppLocalizationsPt with PhoneWording, PhoneTouchIdWording {}

class _PhoneRu extends AppLocalizationsRu with PhoneWording {}

class _PhoneTouchRu extends AppLocalizationsRu with PhoneWording, PhoneTouchIdWording {}

class _PhoneTr extends AppLocalizationsTr with PhoneWording {}

class _PhoneTouchTr extends AppLocalizationsTr with PhoneWording, PhoneTouchIdWording {}

class _PhoneUk extends AppLocalizationsUk with PhoneWording {}

class _PhoneTouchUk extends AppLocalizationsUk with PhoneWording, PhoneTouchIdWording {}

class _PhoneZh extends AppLocalizationsZh with PhoneWording {}

class _PhoneTouchZh extends AppLocalizationsZh with PhoneWording, PhoneTouchIdWording {}

class _AndroidDe extends AppLocalizationsDe with PhoneWording, AndroidWording {}

class _AndroidEn extends AppLocalizationsEn with PhoneWording, AndroidWording {}

class _AndroidEs extends AppLocalizationsEs with PhoneWording, AndroidWording {}

class _AndroidFr extends AppLocalizationsFr with PhoneWording, AndroidWording {}

class _AndroidHi extends AppLocalizationsHi with PhoneWording, AndroidWording {}

class _AndroidIt extends AppLocalizationsIt with PhoneWording, AndroidWording {}

class _AndroidJa extends AppLocalizationsJa with PhoneWording, AndroidWording {}

class _AndroidKo extends AppLocalizationsKo with PhoneWording, AndroidWording {}

class _AndroidPl extends AppLocalizationsPl with PhoneWording, AndroidWording {}

class _AndroidPt extends AppLocalizationsPt with PhoneWording, AndroidWording {}

class _AndroidRu extends AppLocalizationsRu with PhoneWording, AndroidWording {}

class _AndroidTr extends AppLocalizationsTr with PhoneWording, AndroidWording {}

class _AndroidUk extends AppLocalizationsUk with PhoneWording, AndroidWording {}

class _AndroidZh extends AppLocalizationsZh with PhoneWording, AndroidWording {}

/// The phone app's localizations: the generated ones with [PhoneWording], and with [PhoneTouchIdWording] on top when the
/// iPhone's biometry is Touch ID ([touchId]); anything else, including no answer, says Face ID. One pair per language of
/// [AppLocalizations.supportedLocales]; a language without one falls back to English, as the generated lookup cannot
/// be wrapped. [android]: Android's wording ([AndroidWording], a fingerprint) whatever [touchId] says.
AppLocalizations phoneLocalizations(Locale locale, {bool touchId = false, bool android = false}) =>
    android ? _androidLocalizations(locale) : switch (locale.languageCode) {
      'de' => touchId ? _PhoneTouchDe() : _PhoneDe(),
      'es' => touchId ? _PhoneTouchEs() : _PhoneEs(),
      'fr' => touchId ? _PhoneTouchFr() : _PhoneFr(),
      'hi' => touchId ? _PhoneTouchHi() : _PhoneHi(),
      'it' => touchId ? _PhoneTouchIt() : _PhoneIt(),
      'ja' => touchId ? _PhoneTouchJa() : _PhoneJa(),
      'ko' => touchId ? _PhoneTouchKo() : _PhoneKo(),
      'pl' => touchId ? _PhoneTouchPl() : _PhonePl(),
      'pt' => touchId ? _PhoneTouchPt() : _PhonePt(),
      'ru' => touchId ? _PhoneTouchRu() : _PhoneRu(),
      'tr' => touchId ? _PhoneTouchTr() : _PhoneTr(),
      'uk' => touchId ? _PhoneTouchUk() : _PhoneUk(),
      'zh' => touchId ? _PhoneTouchZh() : _PhoneZh(),
      _ => touchId ? _PhoneTouchEn() : _PhoneEn(),
    };

AppLocalizations _androidLocalizations(Locale locale) => switch (locale.languageCode) {
      'de' => _AndroidDe(),
      'es' => _AndroidEs(),
      'fr' => _AndroidFr(),
      'hi' => _AndroidHi(),
      'it' => _AndroidIt(),
      'ja' => _AndroidJa(),
      'ko' => _AndroidKo(),
      'pl' => _AndroidPl(),
      'pt' => _AndroidPt(),
      'ru' => _AndroidRu(),
      'tr' => _AndroidTr(),
      'uk' => _AndroidUk(),
      'zh' => _AndroidZh(),
      _ => _AndroidEn(),
    };

/// The delegate the phone app gives `MaterialApp` in place of [AppLocalizations.delegate].
class PhoneLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  /// [touchId]: the iPhone has Touch ID (the SE models), not Face ID; [android]: Android's wording.
  const PhoneLocalizationsDelegate({this.touchId = false, this.android = false});

  /// Says Touch ID and fingerprints instead of Face ID.
  final bool touchId;

  /// Says fingerprint, with Android's background connection (D-142).
  final bool android;

  @override
  Future<AppLocalizations> load(Locale locale) =>
      SynchronousFuture(phoneLocalizations(locale, touchId: touchId, android: android));

  @override
  bool isSupported(Locale locale) =>
      AppLocalizations.delegate.isSupported(locale);

  @override
  bool shouldReload(PhoneLocalizationsDelegate old) => old.touchId != touchId || old.android != android;
}

/// [AppLocalizations.localizationsDelegates] with the phone's delegate in place of the generated one.
List<LocalizationsDelegate<dynamic>> phoneLocalizationsDelegatesFor({
  bool touchId = false,
  bool android = false,
}) => [
  for (final d in AppLocalizations.localizationsDelegates)
    if (d == AppLocalizations.delegate)
      PhoneLocalizationsDelegate(touchId: touchId, android: android)
    else
      d,
];

/// The delegates for an iPhone with Face ID.
final List<LocalizationsDelegate<dynamic>> phoneLocalizationsDelegates =
    phoneLocalizationsDelegatesFor();

/// The delegates for Android.
final List<LocalizationsDelegate<dynamic>> androidLocalizationsDelegates =
    phoneLocalizationsDelegatesFor(android: true);
