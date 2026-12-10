// SPDX-License-Identifier: AGPL-3.0-only
// App root: theme (light by default, dark from the system or by choice), language (English by default, Russian from
// the system or by choice), access to the model, the screen for the current phase (before sign-in / main), and the
// system notification when an agent waits for approval while the window is not in focus (D-84): here or on another
// own computer, and once more when a request is about to run out (D-114).

import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';

import '../host/notifier.dart';
import '../host/window_chrome.dart';
import '../l10n/l10n.dart';
import '../protocol/x_control.dart';
import '../state/app_model.dart';
import '../state/appearance.dart';
import '../state/approval_alerts.dart';
import '../theme/phone_scale.dart';
import '../theme/x_theme.dart';
import 'app_scope.dart';
import 'approvals/approvals_view.dart';
import 'calls/call_screen.dart';
import 'calls/ring_screen.dart';
import 'gate/gate_screen.dart';
import 'home/chat_menu.dart' show messageNotification, phoneMessageNotification;
import 'home/home_screen.dart';
import 'phone/text_settings.dart' show phoneFontFamilies;
import 'widgets/keyboard_release.dart';

class XApp extends StatefulWidget {
  XApp({
    super.key,
    required this.model,
    Appearance? appearance,
    this.navigatorKey,
    this.notifier,
    this.home,
    this.localizationsDelegates = AppLocalizations.localizationsDelegates,
  }) : appearance = appearance ?? Appearance();
  final AppModel model;
  final Appearance appearance;

  /// The root navigator (main.dart: the "agents are running" question when the window closes).
  final GlobalKey<NavigatorState>? navigatorKey;

  /// System notifications; `null`: none (tests, an OS without a known tool).
  final SystemNotifier? notifier;

  /// The screen once unlocked; the window's [HomeScreen] by default (the phone app has its own, D-152).
  final Widget? home;

  /// The app's strings; the generated ones by default (the phone app says Face ID where the window says Touch ID).
  final List<LocalizationsDelegate<dynamic>> localizationsDelegates;

  @override
  State<XApp> createState() => _XAppState();
}

class _XAppState extends State<XApp> with WidgetsBindingObserver {
  final _keyboardRoutes = KeyboardRouteObserver();
  late XPalette _palette = _resolve();
  late Locale _locale = _resolveLocale();
  late ({String text, String display}) _fonts = _resolveFonts();
  late double? _textSize = widget.appearance.textSize;
  StreamSubscription<ApprovalInfo>? _approvals;
  StreamSubscription<ApprovalAlert>? _alerts;
  StreamSubscription<EscalationInfo>? _questions;
  StreamSubscription<ChatNotice>? _messages;
  StreamSubscription<RingInfo>? _rings;

  /// When each chat last notified (one notification for a burst of messages in one chat).
  final _noticeAt = <String, DateTime>{};

  /// The window has the keyboard focus (`resumed`); `inactive` or `hidden` means the owner looks elsewhere.
  bool _focused = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.appearance.addListener(_update);
    // The profile's name and @name live in the window's settings file; the model registers the @name (D-171)
    widget.model.profileStore = widget.appearance;
    XColors.palette = _palette;
    XFonts.use(_fonts.text, display: _fonts.display);
    final state = WidgetsBinding.instance.lifecycleState;
    _focused = state == null || state == AppLifecycleState.resumed;
    _approvals = widget.model.newApprovals.listen(_onNewApproval);
    _alerts = widget.model.approvalAlerts.listen(_onApprovalAlert);
    _questions = widget.model.newQuestions.listen(_onNewQuestion);
    _messages = widget.model.newMessages.listen(_onNewMessage);
    _rings = widget.model.newRings.listen(_onRing);
    _bindRing();
    _bindCodeWake();
  }

  /// The words of a ring's system alerts, in the app's language (the model holds no text).
  void _bindRing() {
    widget.model.ringText = (r) {
      final l = lookupAppLocalizations(_locale);
      final name = widget.model.contactById(r.linkId)?.label ?? r.contact;
      return (title: ringTitle(l, r, name), body: l.ringNotifyBody, stop: l.ringDismiss);
    };
  }

  /// A wake rang (CONTROL §42): on a computer or Android, a system notification when the window is not in front (the
  /// iPhone's own alerts come from its ring channel); the ring screen itself is always up.
  void _onRing(RingInfo r) {
    final notifier = widget.notifier;
    if (notifier == null || _focused) return;
    final t = widget.model.ringText?.call(r);
    if (t == null) return;
    unawaited(notifier.show(title: t.title, body: t.body));
  }

  /// "Wake on new messages" per agent lives in the window settings file (Code mode, D-UI-23).
  void _bindCodeWake() {
    final m = widget.model;
    final look = widget.appearance;
    m.codeWakeOff
      ..clear()
      ..addAll(look.codeWakeOff);
    m.onCodeWakeChanged = look.setCodeWakeOff;
  }

  @override
  void didUpdateWidget(XApp old) {
    super.didUpdateWidget(old);
    if (old.appearance != widget.appearance) {
      old.appearance.removeListener(_update);
      widget.appearance.addListener(_update);
      _update();
    }
    if (old.model != widget.model) {
      unawaited(_approvals?.cancel());
      _approvals = widget.model.newApprovals.listen(_onNewApproval);
      unawaited(_alerts?.cancel());
      _alerts = widget.model.approvalAlerts.listen(_onApprovalAlert);
      unawaited(_questions?.cancel());
      _questions = widget.model.newQuestions.listen(_onNewQuestion);
      unawaited(_messages?.cancel());
      _messages = widget.model.newMessages.listen(_onNewMessage);
      unawaited(_rings?.cancel());
      _rings = widget.model.newRings.listen(_onRing);
      _bindRing();
    }
    if (old.model != widget.model || old.appearance != widget.appearance) _bindCodeWake();
  }

  @override
  void dispose() {
    unawaited(_approvals?.cancel());
    unawaited(_alerts?.cancel());
    unawaited(_questions?.cancel());
    unawaited(_messages?.cancel());
    unawaited(_rings?.cancel());
    widget.appearance.removeListener(_update);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _focused = state == AppLifecycleState.resumed;

  /// A message in a chat whose setting asks for it (D-UI-32): in focus, the list's counts are enough; otherwise a
  /// system notification with the chat's name, never the text (SPEC §11), at most one per chat in 10 seconds.
  void _onNewMessage(ChatNotice n) {
    final notifier = widget.notifier;
    if (notifier == null || _focused) return;
    final m = widget.model;
    final c = m.contactById(n.linkId);
    if (c == null) return;
    final key = '${n.linkId}/${n.chat.id}';
    final now = DateTime.now();
    final last = _noticeAt[key];
    if (last != null && now.difference(last) < const Duration(seconds: 10)) return;
    _noticeAt[key] = now;
    final l = lookupAppLocalizations(_locale);
    // A phone with its own notifications (Android) words them as its extension would (D-164); the window never shows
    // the text (SPEC §11).
    final preview = notifier is ChatNotifier ? m.notifyPreview : null;
    final (title, body) =
        preview == null ? messageNotification(l, m, c, n.chat) : phoneMessageNotification(l, m, c, n, preview);
    unawaited(notifier is ChatNotifier
        ? notifier.showChat(title: title, body: body, linkId: n.linkId, agent: n.chat.agent)
        : notifier.show(title: title, body: body));
  }

  /// An agent asks for approval: in focus, the card in the conversation and the counter are enough; otherwise a
  /// system notification (facts and the time left only, never the request text).
  void _onNewApproval(ApprovalInfo a) => _onApprovalAlert(ApprovalAlert.here(a, widget.model.now()));

  /// A request on another own computer, or one about to run out: the same rule as [_onNewApproval].
  void _onApprovalAlert(ApprovalAlert a) {
    final n = widget.notifier;
    if (n == null || _focused) return;
    final (title, body) = approvalNotification(lookupAppLocalizations(_locale), a);
    unawaited(n.show(title: title, body: body));
  }

  /// An agent asks a question (D-118): in focus, the card and the counter are enough; otherwise a system notification
  /// with the agent's name only, never the question (it may carry what the agent read from contacts).
  void _onNewQuestion(EscalationInfo q) {
    final n = widget.notifier;
    if (n == null || _focused) return;
    final l = lookupAppLocalizations(_locale);
    unawaited(n.show(title: l.notifyQuestionTitle, body: l.notifyQuestionBody(q.agent)));
  }

  @override
  void didChangePlatformBrightness() => _update();

  @override
  void didChangeLocales(List<Locale>? locales) => _update();

  XPalette _resolve() => switch (widget.appearance.choice) {
        ThemeChoice.light => XPalette.light,
        ThemeChoice.dark => XPalette.dark,
        ThemeChoice.system => WidgetsBinding.instance.platformDispatcher.platformBrightness == Brightness.dark
            ? XPalette.dark
            : XPalette.light,
      };

  /// The phone's chosen font (D-194); a computer always uses Plex.
  ({String text, String display}) _resolveFonts() => widget.model.phone
      ? phoneFontFamilies(widget.appearance.font, defaultTargetPlatform)
      : (text: XFonts.plex, display: XFonts.plex);

  Locale _resolveLocale() =>
      resolveLanguage(widget.appearance.lang, WidgetsBinding.instance.platformDispatcher.locales);

  void _update() {
    // Language: strings come through Localizations (an InheritedWidget), so a MaterialApp with a new locale rebuilds
    // only the widgets that depend on it, and state (text fields, selection, scrolling) is kept.
    final locale = _resolveLocale();
    if (locale != _locale) setState(() => _locale = locale);
    // The phone's own text size reaches the routes through the MediaQuery of the app's builder
    final size = widget.appearance.textSize;
    if (size != _textSize) setState(() => _textSize = size);
    final next = _resolve();
    final fonts = _resolveFonts();
    if (identical(next, _palette) && fonts == _fonts) return;
    setState(() {
      _palette = next;
      XColors.palette = next;
      _fonts = fonts;
      XFonts.use(fonts.text, display: fonts.display);
    });
    // Colors and the font are read from XColors and XFonts at build time: rebuild the whole tree, keeping state (text
    // fields, selection, scrolling).
    void mark(Element e) {
      e.markNeedsBuild();
      e.visitChildren(mark);
    }

    (context as Element).visitChildren(mark);
  }

  @override
  Widget build(BuildContext context) {
    XColors.palette = _palette;
    XFonts.use(_fonts.text, display: _fonts.display);
    // macOS: the title bar follows the app's theme, not the system's.
    unawaited(WindowChrome.apply(dark: _palette.isDark, color: _palette.nav));
    return AppearanceScope(
      appearance: widget.appearance,
      child: AppScope(
        model: widget.model,
        child: MaterialApp(
          navigatorKey: widget.navigatorKey,
          title: 'Antenna',
          debugShowCheckedModeBanner: false,
          locale: _locale,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: widget.localizationsDelegates,
          // The phone's sizes: Body at iOS's 17 on top of Dynamic Type, taller buttons (D-170)
          theme: widget.model.phone ? phoneTheme(buildXTheme(_palette)) : buildXTheme(_palette),
          // The XColors palette switches at once, so the Material theme does too, without the animated transition
          // (otherwise there would be 200 ms of mixed colors).
          themeAnimationDuration: Duration.zero,
          home: _Root(home: widget.home),
          // Above the navigator, so a call covers every route (the phone pushes each chat as a route); a ring too,
          // under the call it may start. On the phone both read the phone's text sizes like every route (D-170).
          // The phone: a closed dialog, sheet or page takes its keyboard with it
          navigatorObservers: [if (widget.model.phone) _keyboardRoutes],
          builder: (context, child) {
            // The phone's lock screen covers every route (a chat, a sheet) at once, under a call or a ring
            final routes = child ?? const SizedBox.shrink();
            final layers = CallLayer(child: RingLayer(child: widget.model.phone ? _PhoneLock(child: routes) : routes));
            // The person's own text size, when chosen, in place of the system's (D-194)
            return widget.model.phone
                ? KeyboardRelease(child: withPhoneText(context, layers, size: _textSize))
                : layers;
          },
        ),
      ),
    );
  }
}

/// Access to the theme and language choice (the Settings screen).
class AppearanceScope extends InheritedNotifier<Appearance> {
  const AppearanceScope({super.key, required Appearance appearance, required super.child}) : super(notifier: appearance);

  static Appearance? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppearanceScope>()?.notifier;

  /// Without subscribing to changes (tap handlers, `initState`).
  static Appearance? read(BuildContext context) => context.getInheritedWidgetOfExactType<AppearanceScope>()?.notifier;
}

/// The owner is in: unlocked, the owner's own node, past the first launch's steps.
bool _inApp(AppModel m) => m.phase == Phase.unlocked && !m.notOwner && m.setupStep == null;

class _Root extends StatelessWidget {
  const _Root({this.home});

  final Widget? home;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final inApp = _inApp(m);
    // The phone's gate is above the routes (_PhoneLock): under it, nothing of the app while locked; the routes stay,
    // so after unlocking the person is back where they were (one mechanism: calls/fix-lock's pop-and-reopen is not
    // used next to it)
    final Widget out = m.phone
        ? ColoredBox(key: const ValueKey('locked'), color: XColors.bg1)
        : const GateScreen(key: ValueKey('gate'));
    return AnimatedSwitcher(
      duration: XMotion.normal,
      child: inApp ? KeyedSubtree(key: const ValueKey('home'), child: home ?? const HomeScreen()) : out,
    );
  }
}

/// The phone's lock screen over everything (the live test, 2026-12-01: back from the background the core was locked
/// while the chat stayed on screen, and the next send failed): when the owner is not in, the gate covers every route
/// at once, a chat or a sheet included, and Face ID starts by itself as on any return. The routes stay where they were,
/// so after unlocking the person is back in the same chat. The gate has its own navigator for its dialogs.
class _PhoneLock extends StatelessWidget {
  const _PhoneLock({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final locked = !_inApp(AppScope.of(context));
    return Stack(fit: StackFit.expand, children: [
      // Nothing under the gate takes a touch or the keyboard's focus while it is up
      ExcludeFocus(excluding: locked, child: IgnorePointer(ignoring: locked, child: child)),
      AnimatedSwitcher(
        duration: XMotion.normal,
        child: locked
            // Its own navigator, without the app's hero controller (one navigator per controller)
            ? HeroControllerScope.none(
                key: const ValueKey('phone-lock'),
                child: Navigator(
                  onGenerateRoute: (_) => PageRouteBuilder<void>(
                    pageBuilder: (_, _, _) => const GateScreen(key: ValueKey('gate')),
                  ),
                ),
              )
            : const SizedBox.shrink(key: ValueKey('phone-open')),
      ),
    ]);
  }
}
