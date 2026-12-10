// SPDX-License-Identifier: AGPL-3.0-only
// The @name the person chose (the phone's first launch, D-170; Settings → Profile) becomes theirs in the directory
// (D-171, docs/proposals/CONTACTS.md §7). Once the core is up and speaks x-control/9, the model sends it with
// `username_set`; when the directory or the network does not answer, it tries again by itself (30 s doubling to 15
// minutes, as a pending contact does, and at every unlock and return to the front). A refusal (taken, held for someone,
// not allowed) is final for that name: Settings says it in words until the person chooses again. The directory stays
// the authority: whatever it confirms, from here, Settings → Username or the CLI, becomes the @name the profile shows.
// The person's name goes to the daemon too (`profile_name_set`, CONTROL §44, D-185), at start and a moment after it
// changes: the daemon tells every contact, so they see who wrote instead of a placeholder.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';
import 'contact_requests.dart';
import 'profile.dart';

/// The first wait after the directory could not be reached; it doubles up to [usernameRetryMax].
const usernameRetryFirst = Duration(seconds: 30);

/// The longest wait between two tries.
const usernameRetryMax = Duration(minutes: 15);

/// How long the name must stay unchanged before it goes to the daemon: one name message for contacts, not one per
/// letter typed.
const profileNameSettle = Duration(milliseconds: 1500);

/// The directory's answers that are final for a name: trying the same name again changes nothing.
const _refusals = {ContactsErrorCode.nameTaken, ContactsErrorCode.nameHeld, ContactsErrorCode.nameInvalid};

mixin UsernameSyncMixin on ContactRequestsMixin {
  /// Where the profile's name and @name are kept (the app's settings file); `null`: nothing to register. The window
  /// gives it once it shows, which may be after the core came up: a @name chosen earlier goes then.
  ProfileStore? get profileStore => _profileStore;
  ProfileStore? _profileStore;

  set profileStore(ProfileStore? s) {
    if (_profileStore case final Listenable old) old.removeListener(_profileNameChanged);
    _profileStore = s;
    _profileNameSeen = s?.profileName?.trim() ?? '';
    if (s case final Listenable now) now.addListener(_profileNameChanged);
    // After the frame that gave it: the profile's change notifies, which must not happen while the window builds
    if (s != null) unawaited(Future<void>.microtask(syncUsername));
  }

  /// The owner's name as the daemon last took it from this window (`null`: not sent yet).
  String? _profileNameSent;
  Timer? _profileNameTimer;

  /// The name as the store last had it: the store notifies on every appearance change too, which sends nothing.
  String _profileNameSeen = '';

  void _profileNameChanged() {
    final now = profileStore?.profileName?.trim() ?? '';
    if (now == _profileNameSeen) return;
    _profileNameSeen = now;
    // Without a daemon that takes it, the name goes at the next start (syncUsername)
    if (!contactsSupported || now == _profileNameSent) return;
    _profileNameTimer?.cancel();
    _profileNameTimer = Timer(profileNameSettle, () => unawaited(sendProfileName()));
  }

  /// Hand the daemon the person's name (CONTROL §44) when it has not taken this one from here yet. A daemon without
  /// the command answers `unknown_command`: the contacts then keep seeing what they saw.
  Future<void> sendProfileName() async {
    _profileNameTimer?.cancel();
    _profileNameTimer = null;
    if (!contactsSupported) return;
    final name = profileStore?.profileName?.trim() ?? '';
    if (name == _profileNameSent) return;
    try {
      await daemon.profileNameSet(name);
      _profileNameSent = name;
    } on XClientException catch (_) {
      // Not taken (an older daemon, a name it refuses, a daemon that stopped meanwhile): tried again at the next start
      // or change. Callers run this unawaited, so nothing may escape.
    }
  }

  /// The directory refused [name]: not tried again until the person chooses a name again. `null` otherwise.
  ({String name, XControlException error})? usernameRefused;

  /// The chosen @name could not be registered yet (no answer from the directory): it is tried again by itself.
  bool usernameRetrying = false;

  Timer? _usernameTimer;
  Duration _usernameWait = usernameRetryFirst;
  Future<XControlException?>? _usernameRun;

  /// The name a run is sending now (`''`: a removal), so an answer to it does not overwrite a newer choice.
  String? _usernameSending;

  /// What the directory still has to take: the chosen @name, `''` to remove the registered one, `null` when it
  /// already has what was chosen. The chosen name (the profile store's `profileUsername`, from Settings → Profile and
  /// Settings → Username alike) stays wanted until the core reports it published: kept by the core but `pending`, it
  /// is sent again (`username_set` with the same name makes the core publish it now).
  String? get usernameToRegister {
    final s = profileStore;
    if (s == null) return null;
    final want = s.profileUsername;
    if (want?.toLowerCase() == s.profileUsernameRegistered?.toLowerCase()) {
      final u = username;
      final unconfirmed = want != null && u != null && u.pending && u.name?.toLowerCase() == want.toLowerCase();
      return unconfirmed ? want : null;
    }
    return want ?? '';
  }

  /// The chosen @name waits for the directory (not refused): Settings says it will be saved. Not on a daemon without
  /// usernames, which keeps it here only.
  bool get usernameWaiting {
    final target = usernameToRegister;
    return contactsSupported && target != null && target.isNotEmpty && usernameRefused?.name != target;
  }

  /// The @name every screen shows as this person's (Settings → Profile and Username, the Username page, My QR code):
  /// the one chosen here while it waits for the directory, else the core's (a refused choice is not the person's name:
  /// Settings → Profile says the refusal next to it), so a change shows everywhere at once. `null`: none.
  String? get myUsername {
    if (!contactsSupported || !usernameLoaded || usernameWaiting) return profileStore?.profileUsername;
    return username?.name;
  }

  /// [myUsername] is not in the directory yet: chosen here and waiting for it ([usernameWaiting]), or kept by the core
  /// without the directory's confirmation ([UsernameInfo.pending]; the core publishes it again by itself). Every
  /// screen that shows the name says so: a name nobody can find must not look like one they can.
  bool get usernameNotPublished {
    if (usernameWaiting) return true;
    final u = username;
    final name = u?.name;
    return contactsSupported && u != null && name != null && u.pending && name.toLowerCase() == myUsername?.toLowerCase();
  }

  /// Pull to refresh: ask the core to publish a pending name now (`username_set` with the same name is the same
  /// address to the core; it answers with the new state). No answer leaves it pending, as the screens say.
  Future<void> republishPendingUsername() async {
    final u = username;
    final name = u?.name;
    if (!contactsSupported || u == null || name == null || !u.pending || usernameToRegister != null) return;
    final err = await setUsername(name);
    if (err != null) debugPrint('username_set (pending): ${err.runtimeType}');
  }

  /// The profile page's Done and Settings → Profile's Save: keep [name] and [username] here, then register the @name.
  /// With [wait] the directory's answer is awaited, and a refusal comes back with the profile's @name as it was (the
  /// screen says why and stays open); without, everything happens in the background and Settings shows the outcome.
  Future<XControlException?> saveProfile({required String name, required String username, bool wait = false}) async {
    final s = profileStore;
    if (s == null) return null;
    final before = s.profileUsername;
    final refusedBefore = usernameRefused;
    final typed = username.trim();
    // The same name in other letters' case keeps the case the directory shows
    s.setProfile(name: name, username: before != null && before.toLowerCase() == typed.toLowerCase() ? before : typed);
    usernameRefused = null;
    _usernameWait = usernameRetryFirst;
    safeNotify();
    final run = syncUsername();
    if (!wait) {
      unawaited(run);
      return null;
    }
    final refused = await run;
    if (refused == null) return null;
    s.setProfile(name: name, username: before ?? '');
    usernameRefused = refusedBefore;
    safeNotify();
    if (usernameToRegister != null) unawaited(syncUsername());
    return refused;
  }

  /// Settings → Username's Save: the same path as the profile's. [name] becomes the chosen name (kept until the core
  /// reports it published, and sent again with backoff); the core's answer is shown everywhere at once. A refusal
  /// leaves the chosen name as it was and comes back for the page to say; so does any other answer the page should
  /// explain (a server without a directory). No answer from the directory returns `null`: the name is kept, and every
  /// screen says it is not published yet.
  Future<Object?> chooseUsername(String name) async {
    final s = profileStore;
    if (s == null) return setUsername(name);
    final before = s.profileUsername;
    final refusedBefore = usernameRefused;
    s.setProfile(name: s.profileName ?? '', username: name);
    usernameRefused = null;
    _usernameWait = usernameRetryFirst;
    _usernameTimer?.cancel();
    safeNotify();
    final err = await setUsername(name);
    final noAnswer = err is! XControlException || err.code == ContactsErrorCode.directoryUnreachable;
    final kept = username?.name?.toLowerCase() == name.toLowerCase();
    // A refusal, or an answer the page explains for a name the core did not keep: the chosen name stays as it was
    if (err is XControlException && (_refusals.contains(err.code) || (!noAnswer && !kept))) {
      s.setProfile(name: s.profileName ?? '', username: before ?? '');
      usernameRefused = refusedBefore;
      safeNotify();
      return err;
    }
    if (err == null && usernameToRegister == null) {
      usernameRetrying = false;
      safeNotify();
      return null;
    }
    // Kept, not published yet: tried again by itself
    usernameRetrying = true;
    _retryLater();
    safeNotify();
    return noAnswer ? null : err;
  }

  /// Bring the directory in step with the chosen @name: one run at a time, and a choice made meanwhile is taken by the
  /// same run. Returns the refusal of the last name tried, or `null`.
  Future<XControlException?> syncUsername() => _usernameRun ??= _syncUsername().whenComplete(() => _usernameRun = null);

  Future<XControlException?> _syncUsername() async {
    _usernameTimer?.cancel();
    _usernameTimer = null;
    unawaited(sendProfileName());
    XControlException? refused;
    // Each pass sends one name; the guard stops a daemon that answers with something else from looping forever
    for (var pass = 0; pass < 4; pass++) {
      // Not before the daemon's own name is known (refreshUsername comes back here once it is)
      if (!contactsSupported || !usernameLoaded) return refused;
      final target = usernameToRegister;
      if (target == null) {
        _followDirectory();
        return refused;
      }
      if (usernameRefused?.name == target) return refused;
      _usernameSending = target;
      final Object? err;
      try {
        err = target.isEmpty ? await _removeRegistered() : await setUsername(target);
      } finally {
        _usernameSending = null;
      }
      if (err == null && usernameToRegister?.toLowerCase() == target.toLowerCase()) {
        // The core keeps it but the directory has not confirmed it (`pending`): again later, not in this run
        usernameRetrying = true;
        _retryLater();
        safeNotify();
        return refused;
      }
      if (err == null) {
        _usernameWait = usernameRetryFirst;
        usernameRetrying = false;
        safeNotify();
        continue;
      }
      if (err is XControlException && _refusals.contains(err.code)) {
        usernameRefused = (name: target, error: err);
        usernameRetrying = false;
        refused = err;
        safeNotify();
        continue;
      }
      // No answer (or one that may change): try again later
      usernameRetrying = true;
      _retryLater();
      safeNotify();
      return refused;
    }
    return refused;
  }

  /// `username_remove`; "no name to remove" is the directory already in step.
  Future<Object?> _removeRegistered() async {
    final err = await removeUsername();
    if (err is XControlException && err.code == XErrorCode.notFound) {
      profileStore?.setUsernameRegistered(null);
      return null;
    }
    return err;
  }

  void _retryLater() {
    _usernameTimer?.cancel();
    final wait = _usernameWait;
    _usernameWait = wait * 2 > usernameRetryMax ? usernameRetryMax : wait * 2;
    _usernameTimer = Timer(wait, () => unawaited(syncUsername()));
  }

  /// Nothing chosen here waits: the profile shows what the daemon has (set through Settings → Username, the CLI, or
  /// another window).
  void _followDirectory() {
    final s = profileStore;
    final u = username;
    if (s == null || u == null) return;
    if (u.name?.toLowerCase() == s.profileUsernameRegistered?.toLowerCase() && u.name == s.profileUsername) return;
    s.setUsernameRegistered(u.name);
    safeNotify();
  }

  @override
  void usernameChanged(UsernameInfo u) {
    super.usernameChanged(u);
    final s = profileStore;
    if (s == null) return;
    final sending = _usernameSending;
    final want = s.profileUsername ?? '';
    if (sending != null && want.toLowerCase() != sending.toLowerCase()) {
      // A newer choice came while this one was on its way: the directory's answer is recorded, the choice stays
      final choice = s.profileUsername;
      s.setUsernameRegistered(u.name);
      s.setProfile(name: s.profileName ?? '', username: choice ?? '');
      return;
    }
    // This node's own change (from here or Settings → Username): the profile shows what the directory took, and an
    // earlier refusal no longer applies
    usernameRefused = null;
    s.setUsernameRegistered(u.name);
  }

  @override
  Future<void> refreshUsername() async {
    await super.refreshUsername();
    await syncUsername();
  }

  @override
  void clearContactRequests() {
    super.clearContactRequests();
    _usernameTimer?.cancel();
    _usernameTimer = null;
    _usernameWait = usernameRetryFirst;
    usernameRetrying = false;
  }

  @override
  void dispose() {
    _usernameTimer?.cancel();
    _profileNameTimer?.cancel();
    if (_profileStore case final Listenable old) old.removeListener(_profileNameChanged);
    super.dispose();
  }
}
