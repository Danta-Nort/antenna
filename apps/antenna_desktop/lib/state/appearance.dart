// SPDX-License-Identifier: AGPL-3.0-only
// Window appearance: theme (light by default, dark following the system or via the switch), language (the system's
// language when the window has it, otherwise English, or an explicit choice in "Settings") and the interface mode
// (Chat by default; Code puts the agents' terminals in the window).
// The choice is kept in a small window settings file, `{"theme": …, "lang": …, "ui": …, "code_offered": …,
// "self_notice_shown": …, "tour_seen": …, "media": "smaller" (the phone's photos and videos, D-159), "text_step": 0…6
// and "font": "plex" | "lora" | "nunito" (the phone's text size and font, D-194; absent: the system's), "agent_runs":
// {agent: {cli, dir, cmd?, session?, token_file?, restore?, running?, started_ms?, restored_ms?}}, "code_wake_off":
// [agent…], "agent_map": {"clusters": {id: [x, y]}, "order": {id: [node…]}, "view":
// [scale, dx, dy], "recent": bool}, "profile_name": …, "profile_username": …, "profile_username_registered": …}`; the
// window stores no passwords, tokens, history or links (`token_file` is the
// path of the daemon's token file, D-86: what a Code mode agent restored after an update reads, D-103). `agent_map` is
// how the owner arranged the agent map in this window (agent_map_prefs.dart, D-UI-47).

import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:flutter/foundation.dart';

import 'agent_map_prefs.dart';
import 'profile.dart';

enum ThemeChoice { system, light, dark }

/// Window language: "same as system" or explicit.
enum LangChoice { system, en, es, pt, zh, hi, fr, de, ja, ko, tr, it, pl, ru, uk }

/// The phone's interface font (D-194): the system's (San Francisco on an iPhone) unless the person chose a bundled one.
/// Codes and keys keep the monospaced font whatever is chosen. A computer always uses Plex.
enum FontChoice { system, plex, lora, nunito }

/// The phone's own text sizes (D-194), as factors on its Body of 17: iOS's Dynamic Type Body sizes from Extra Small
/// to Extra Extra Extra Large (14, 15, 16, 17, 19, 21, 23), so a step here reads like the same step in the iPhone's
/// settings. Index 3 is the default size. The accessibility sizes beyond these come only through the system setting.
const textSizeSteps = [14 / 17, 15 / 17, 16 / 17, 1.0, 19 / 17, 21 / 17, 23 / 17];

/// The step of [textSizeSteps] closest to [factor] (a system scale clamps to the ends).
int nearestTextStep(double factor) {
  var best = 0;
  for (var i = 1; i < textSizeSteps.length; i++) {
    if ((textSizeSteps[i] - factor).abs() < (textSizeSteps[best] - factor).abs()) best = i;
  }
  return best;
}

/// Interface mode: Chat (conversations only) or Code (plus the agents' terminals next to the conversation).
enum InterfaceMode { chat, code }

/// The role new agents start with: the data label the window proposes (Q-15: the owner picks it; there is no silent
/// default, so until the owner chooses a preset, nothing is preselected).
enum RolePreset {
  /// Sees the owner's projects and memory: data label 5.
  assistant(5),

  /// Messages only, no local data: data label 0.
  frontDesk(0);

  const RolePreset(this.level);
  final int level;
}

/// Window languages in the order the language picker lists them (English, Spanish, Portuguese, then by speakers);
/// English is the default. Arabic waits for a right-to-left pass of the layout.
final windowLanguages = [for (final c in LangChoice.values) if (c != LangChoice.system) c.name];

/// Window language from the choice and the system languages ([system] is `PlatformDispatcher.locales`, in order of
/// preference): "same as system" picks the first system language the window knows; if none, English.
Locale resolveLanguage(LangChoice choice, List<Locale> system) => choice == LangChoice.system
    ? Locale(
        system.map((l) => l.languageCode).firstWhere(windowLanguages.contains, orElse: () => windowLanguages.first))
    : Locale(choice.name);

/// The `agent_runs` entries of the settings file, as Code mode reads and writes them: how each agent was last started
/// (`cli`, `dir`, `cmd`) and what a restore after an update needs (code_restore.dart): `session`, `token_file` (the
/// daemon's file's path; never a token), `restore` (`false` when off; on by default), `running`, `started_ms`,
/// `restored_ms`.
abstract interface class AgentRunStore {
  Iterable<String> get agentRunNames;

  /// The entry for [agent] (`null`: none).
  Map<String, Object?>? agentRunRecord(String agent);

  /// Set these fields of [agent]'s entry (a `null` value removes the field) and save.
  void patchAgentRun(String agent, Map<String, Object?> fields);
}

/// The fields of an `agent_runs` entry that belong to the restore after an update, not to the start dialog.
const restoreFields = {'session', 'token_file', 'restore', 'running', 'started_ms', 'restored_ms'};

/// Everything the settings file holds.
typedef WindowPrefs = ({
  ThemeChoice theme,
  LangChoice lang,
  InterfaceMode ui,
  bool codeOffered,
  bool selfNoticeShown,
  bool tourSeen,
  bool usernameOffered,
  bool mediaSmaller,
  bool diagOff,
  int? textStep,
  FontChoice font,
  RolePreset? rolePreset,
  Map<String, Object?> agentRuns,
  Set<String> codeWakeOff,
  AgentMapPrefs agentMap,
  String? profileName,
  String? profileUsername,
  String? profileUsernameRegistered,
});

class Appearance extends ChangeNotifier implements AgentRunStore, ProfileStore {
  Appearance({
    ThemeChoice initial = ThemeChoice.system,
    this._lang = LangChoice.system,
    this._ui = InterfaceMode.chat,
    this._codeOffered = false,
    this._selfNoticeShown = false,
    this._tourSeen = false,
    this._usernameOffered = false,
    this._mediaSmaller = false,
    this._diagOff = false,
    int? textStep,
    this._font = FontChoice.system,
    this._rolePreset,
    Map<String, Object?>? agentRuns,
    Set<String>? codeWakeOff,
    this._agentMap = const AgentMapPrefs(),
    this._profileName,
    this._profileUsername,
    this._profileUsernameRegistered,
    this.store,
  })  : _choice = initial,
        _textStep = _validStep(textStep),
        _agentRuns = {...?agentRuns},
        _codeWakeOff = {...?codeWakeOff};

  /// Load the choice from the file (if the file is missing or corrupt, the defaults).
  factory Appearance.load(AppearanceStore store) {
    final p = store.load();
    return Appearance(
      initial: p.theme,
      lang: p.lang,
      ui: p.ui,
      codeOffered: p.codeOffered,
      selfNoticeShown: p.selfNoticeShown,
      tourSeen: p.tourSeen,
      usernameOffered: p.usernameOffered,
      mediaSmaller: p.mediaSmaller,
      diagOff: p.diagOff,
      textStep: p.textStep,
      font: p.font,
      rolePreset: p.rolePreset,
      agentRuns: p.agentRuns,
      codeWakeOff: p.codeWakeOff,
      agentMap: p.agentMap,
      profileName: p.profileName,
      profileUsername: p.profileUsername,
      profileUsernameRegistered: p.profileUsernameRegistered,
      store: store,
    );
  }

  final AppearanceStore? store;
  ThemeChoice _choice;
  LangChoice _lang;
  InterfaceMode _ui;
  bool _codeOffered;
  bool _selfNoticeShown;
  bool _tourSeen;
  bool _usernameOffered;
  bool _mediaSmaller;
  bool _diagOff;
  int? _textStep;
  FontChoice _font;
  RolePreset? _rolePreset;
  final Map<String, Object?> _agentRuns;
  final Set<String> _codeWakeOff;
  AgentMapPrefs _agentMap;
  String? _profileName;
  String? _profileUsername;
  String? _profileUsernameRegistered;

  @override
  String? get profileName => _profileName;

  @override
  String? get profileUsername => _profileUsername;

  @override
  String? get profileUsernameRegistered => _profileUsernameRegistered;

  @override
  void setProfile({required String name, required String username}) {
    _profileName = name.trim().isEmpty ? null : name.trim();
    _profileUsername = username.trim().isEmpty ? null : username.trim();
    notifyListeners();
    _save();
  }

  @override
  void setUsernameRegistered(String? username) {
    final u = username == null || username.trim().isEmpty ? null : username.trim();
    if (u == _profileUsername && u == _profileUsernameRegistered) return;
    _profileUsername = u;
    _profileUsernameRegistered = u;
    notifyListeners();
    _save();
  }

  void _save() => store?.save((
        theme: _choice,
        lang: _lang,
        ui: _ui,
        codeOffered: _codeOffered,
        selfNoticeShown: _selfNoticeShown,
        tourSeen: _tourSeen,
        usernameOffered: _usernameOffered,
        mediaSmaller: _mediaSmaller,
        diagOff: _diagOff,
        textStep: _textStep,
        font: _font,
        rolePreset: _rolePreset,
        agentRuns: _agentRuns,
        codeWakeOff: _codeWakeOff,
        agentMap: _agentMap,
        profileName: _profileName,
        profileUsername: _profileUsername,
        profileUsernameRegistered: _profileUsernameRegistered,
      ));

  /// How the owner arranged the agent map in this window (D-UI-47).
  AgentMapPrefs get agentMap => _agentMap;

  /// Saved without notifying: the map keeps its own state while it shows, and the rest of the window does not draw
  /// any of it.
  set agentMap(AgentMapPrefs v) {
    _agentMap = v;
    _save();
  }

  /// Theme choice.
  ThemeChoice get choice => _choice;

  set choice(ThemeChoice v) {
    if (v == _choice) return;
    _choice = v;
    _save();
    notifyListeners();
  }

  LangChoice get lang => _lang;

  set lang(LangChoice v) {
    if (v == _lang) return;
    _lang = v;
    _save();
    notifyListeners();
  }

  /// Chat or Code; Chat for new users.
  InterfaceMode get ui => _ui;

  set ui(InterfaceMode v) {
    if (v == _ui) return;
    _ui = v;
    // Choosing a mode answers the one-time offer too.
    _codeOffered = true;
    _save();
    notifyListeners();
  }

  /// Code mode was offered once (the owner has agents). Without a settings file there is nothing to remember the
  /// answer in, so the offer is not shown at all ([canOfferCode]).
  bool get codeOffered => _codeOffered;

  bool get canOfferCode => store != null && !_codeOffered && _ui == InterfaceMode.chat;

  void dismissCodeOffer() {
    if (_codeOffered) return;
    _codeOffered = true;
    _save();
    notifyListeners();
  }

  /// The one-time notice about level 5 (level 5 also sends secrets without asking, maintainer decision 2026-10-05) is
  /// still to be shown, or to be marked as not needed. Without a settings file there is nowhere to remember it, so it
  /// is not shown at all, like the Code mode offer.
  bool get selfNoticeDue => store != null && !_selfNoticeShown;

  void markSelfNoticeShown() {
    if (_selfNoticeShown) return;
    _selfNoticeShown = true;
    _save();
  }

  /// The first-run tour is still to be shown to a new node, or to be marked as not needed for a node in use (D-151).
  /// Without a settings file there is nowhere to remember it, so it is not shown by itself at all, like the notice
  /// above; Settings → Help shows it any time.
  bool get tourDue => store != null && !_tourSeen;

  void markTourSeen() {
    if (_tourSeen) return;
    _tourSeen = true;
    _save();
  }

  /// The one-time offer of a username (D-171, CONTACTS §7.1) is still to be made, or to be marked as not needed for a
  /// node in use. Without a settings file there is nowhere to remember it, so it is not offered by itself at all;
  /// Settings → Username is there any time.
  bool get usernameOfferDue => store != null && !_usernameOffered;

  void markUsernameOffered() {
    if (_usernameOffered) return;
    _usernameOffered = true;
    _save();
  }

  /// Set the owner's own name alone (D-171): what the people this node adds see in their message request
  /// (`join.name`, `contact_add.name`). Kept on this device only; empty removes it.
  set profileName(String? v) {
    final t = v?.trim();
    final next = t == null || t.isEmpty ? null : (t.length > 64 ? t.substring(0, 64) : t);
    if (next == _profileName) return;
    _profileName = next;
    // The daemon hears the name once it settles (CONTROL §44, username_sync.dart)
    notifyListeners();
    _save();
  }

  /// Photos and videos are sent in original quality (D-159): the phone's "Send photos and videos: Original / Smaller",
  /// Original unless the owner chose Smaller.
  bool get sendMediaOriginal => !_mediaSmaller;

  set sendMediaOriginal(bool v) {
    if (v == !_mediaSmaller) return;
    _mediaSmaller = !v;
    _save();
    notifyListeners();
  }

  /// Error reports go to Antenna Support by themselves (D-183): Settings → Support, on unless the person turned it off.
  bool get sendErrorReports => !_diagOff;

  set sendErrorReports(bool v) {
    if (v == !_diagOff) return;
    _diagOff = !v;
    _save();
    notifyListeners();
  }

  /// The phone's text size (D-194): `null` follows the system's (Dynamic Type, the default); otherwise a step of
  /// [textSizeSteps] the person chose with the slider, used in place of the system's.
  int? get textStep => _textStep;

  set textStep(int? v) {
    final next = _validStep(v);
    if (next == _textStep) return;
    _textStep = next;
    _save();
    notifyListeners();
  }

  /// The chosen text size as a factor on the phone's Body (`null`: the system's).
  double? get textSize => switch (_textStep) { final s? => textSizeSteps[s], null => null };

  static int? _validStep(int? v) => v != null && v >= 0 && v < textSizeSteps.length ? v : null;

  /// The phone's interface font (D-194).
  FontChoice get font => _font;

  set font(FontChoice v) {
    if (v == _font) return;
    _font = v;
    _save();
    notifyListeners();
  }

  /// The role new agents start with (`null`: the owner has not chosen one).
  RolePreset? get rolePreset => _rolePreset;

  set rolePreset(RolePreset? v) {
    if (v == _rolePreset) return;
    _rolePreset = v;
    _save();
    notifyListeners();
  }

  /// The last way each agent was started (CLI, folder, own command), so the next start is one click. Not secret.
  Object? agentRun(String agent) => _agentRuns[agent];

  /// The start dialog's choice for [agent]; what the restore keeps ([restoreFields]) stays.
  void rememberAgentRun(String agent, Map<String, Object?> spec) {
    final old = _agentRuns[agent];
    _agentRuns[agent] = {
      ...spec,
      if (old is Map)
        for (final k in restoreFields)
          if (old[k] != null) k: old[k],
    };
    _save();
  }

  @override
  Iterable<String> get agentRunNames => [..._agentRuns.keys];

  @override
  Map<String, Object?>? agentRunRecord(String agent) => switch (_agentRuns[agent]) {
        final Map<Object?, Object?> m => {for (final e in m.entries) '${e.key}': e.value},
        _ => null,
      };

  @override
  void patchAgentRun(String agent, Map<String, Object?> fields) {
    final next = agentRunRecord(agent) ?? <String, Object?>{};
    for (final e in fields.entries) {
      if (e.value == null) {
        next.remove(e.key);
      } else {
        next[e.key] = e.value;
      }
    }
    _agentRuns[agent] = next;
    _save();
  }

  /// Agents in Code mode the window does not wake ("Wake on new messages" off; on by default, D-UI-23).
  Set<String> get codeWakeOff => {..._codeWakeOff};

  void setCodeWakeOff(Set<String> off) {
    if (setEquals(off, _codeWakeOff)) return;
    _codeWakeOff
      ..clear()
      ..addAll(off);
    _save();
  }
}

/// Window settings file: on macOS ~/Library/Application Support/Antenna/window.json,
/// on Linux $XDG_CONFIG_HOME/antenna/window.json (default ~/.config/antenna/window.json).
class AppearanceStore {
  AppearanceStore(this.path);
  final String path;

  static AppearanceStore? forEnv(Map<String, String> env, {bool? macos}) {
    final home = env['HOME'] ?? '';
    if (home.isEmpty) return null;
    if (macos ?? Platform.isMacOS) return AppearanceStore('$home/Library/Application Support/Antenna/window.json');
    final xdg = env['XDG_CONFIG_HOME'];
    final base = (xdg != null && xdg.startsWith('/')) ? xdg : '$home/.config';
    return AppearanceStore('$base/antenna/window.json');
  }

  /// The choice from the file. A missing or corrupt file or an unknown value means the default (per field: an old
  /// file with only `theme` is still read, the language becomes "same as system" and the mode Chat).
  WindowPrefs load() {
    Object? j;
    try {
      j = json.decode(File(path).readAsStringSync());
    } on Object {
      j = null;
    }
    T pick<T extends Enum>(List<T> values, String key, T fallback) {
      final v = j is Map ? j[key] : null;
      return values.firstWhere((c) => c.name == v, orElse: () => fallback);
    }

    final runs = j is Map ? j['agent_runs'] : null;
    final wakeOff = j is Map ? j['code_wake_off'] : null;
    return (
      theme: pick(ThemeChoice.values, 'theme', ThemeChoice.system),
      lang: pick(LangChoice.values, 'lang', LangChoice.system),
      ui: pick(InterfaceMode.values, 'ui', InterfaceMode.chat),
      codeOffered: j is Map && j['code_offered'] == true,
      selfNoticeShown: j is Map && j['self_notice_shown'] == true,
      tourSeen: j is Map && j['tour_seen'] == true,
      usernameOffered: j is Map && j['username_offered'] == true,
      mediaSmaller: j is Map && j['media'] == 'smaller',
      diagOff: j is Map && j['diag'] == 'off',
      textStep: j is Map && j['text_step'] is int ? j['text_step'] as int : null,
      font: pick(FontChoice.values, 'font', FontChoice.system),
      rolePreset: RolePreset.values.where((r) => j is Map && r.name == j['role_preset']).firstOrNull,
      agentRuns: runs is Map ? {for (final e in runs.entries) '${e.key}': e.value} : <String, Object?>{},
      codeWakeOff: wakeOff is List ? {for (final n in wakeOff) if (n is String) n} : <String>{},
      agentMap: AgentMapPrefs.fromJson(j is Map ? j['agent_map'] : null),
      profileName: j is Map && j['profile_name'] is String ? j['profile_name'] as String : null,
      profileUsername: j is Map && j['profile_username'] is String ? j['profile_username'] as String : null,
      profileUsernameRegistered: j is Map && j['profile_username_registered'] is String
          ? j['profile_username_registered'] as String
          : null,
    );
  }

  void save(WindowPrefs p) {
    try {
      final f = File(path);
      f.parent.createSync(recursive: true);
      final tmp = File('$path.tmp');
      tmp.writeAsStringSync(json.encode({
        'theme': p.theme.name,
        'lang': p.lang.name,
        if (p.ui != InterfaceMode.chat) 'ui': p.ui.name,
        if (p.codeOffered) 'code_offered': true,
        if (p.selfNoticeShown) 'self_notice_shown': true,
        if (p.tourSeen) 'tour_seen': true,
        if (p.usernameOffered) 'username_offered': true,
        if (p.mediaSmaller) 'media': 'smaller',
        if (p.diagOff) 'diag': 'off',
        'text_step': ?p.textStep,
        if (p.font != FontChoice.system) 'font': p.font.name,
        if (p.rolePreset case final r?) 'role_preset': r.name,
        if (p.agentRuns.isNotEmpty) 'agent_runs': p.agentRuns,
        if (p.codeWakeOff.isNotEmpty) 'code_wake_off': (p.codeWakeOff.toList()..sort()),
        if (!p.agentMap.isEmpty) 'agent_map': p.agentMap.toJson(),
        'profile_name': ?p.profileName,
        'profile_username': ?p.profileUsername,
        'profile_username_registered': ?p.profileUsernameRegistered,
      }));
      tmp.renameSync(path);
    } on Object catch (e) {
      debugPrint('window.json: $e');
    }
  }
}
