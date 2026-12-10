// SPDX-License-Identifier: AGPL-3.0-only
// "My QR code" (D-171, CONTACTS §8): a `qr` invite (10 minutes, one use) drawn as a living QR card (live_qr.dart:
// round dots, the Antenna mark in the middle, the `@name` under the code, an outline that draws itself and glows), with
// Share (a link that works once for 7 days) and Scan (someone else's code) under it (the owner 2026-12-01). On a phone it
// is a tall sheet from the QR button of Settings. Someone next to them scans it with Antenna and both are added at
// once, verified: the code travelled over a screen a man in the middle does not see. It renews itself when the screen
// opens and every 10 minutes while it stays open: the PIN or password is asked once per opening and kept, in memory,
// only until the screen closes; with Face ID or Touch ID on, each renewal is one touch, and when that does not go
// through the code fades and one tap asks (a renewal never opens a password prompt by itself). A screenshot sent
// elsewhere is only a link: the daemon verifies only `qr` invites scanned within their 10 minutes. The code is the
// short form (PROTOCOL §29.9, a token and the fingerprint of the invite's record in the directory) when the directory
// took the record, so it is version 6 rather than 10: the scanner checks the record against the code.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../host/contact_share.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/owner_auth.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../pairing/join_dialog.dart';
import '../security/owner_confirm.dart';
import '../widgets/dialog_shell.dart';
import '../widgets/inset_group.dart';
import '../widgets/live_qr.dart';
import '../widgets/sheet_close.dart';
import 'add_contact.dart' show scanInviteLink, shareInviteLink;
import 'contacts_text.dart';
import 'username_page.dart';

/// Renew this long before the invite expires, so the code on screen always works.
const _renewAhead = Duration(seconds: 20);

/// My QR code as a tall sheet: the grabber, its title, ✕ at the top right, the card, Share and Scan.
Future<void> showMyQrSheet(BuildContext context) => showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: insetPageColor,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(XRadius.xxl))),
      builder: (_) => const MyQrSheet(),
    );

class MyQrSheet extends StatelessWidget {
  const MyQrSheet({super.key});

  @override
  Widget build(BuildContext context) => SizedBox(
        key: const Key('my-qr-sheet'),
        height: MediaQuery.sizeOf(context).height,
        child: Column(children: [
          SizedBox(
            height: 56,
            width: double.infinity,
            child: Stack(alignment: Alignment.center, children: [
              // The iOS sheet's grabber: the sheet goes down with a swipe as well as with ✕
              Positioned(
                top: 6,
                child: Container(
                  key: const Key('my-qr-grabber'),
                  width: 36,
                  height: 5,
                  decoration: BoxDecoration(
                    color: XColors.textMute.withValues(alpha: 0.4),
                    borderRadius: BorderRadius.circular(2.5),
                  ),
                ),
              ),
              Text(context.l.myQrTitle, style: XText.title),
              const Positioned(right: 8, child: SheetCloseButton()),
            ]),
          ),
          const Expanded(child: MyQrView(sheet: true)),
        ]),
      );
}

/// My QR code as its own screen (a computer, and the pages that push it).
class MyQrPage extends StatelessWidget {
  const MyQrPage({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        key: const Key('my-qr-page'),
        backgroundColor: insetPageColor,
        appBar: AppBar(backgroundColor: insetPageColor, title: Text(context.l.myQrTitle)),
        body: const SafeArea(child: MyQrView()),
      );
}

/// The card, the @name's note, and Share and Scan: the code is asked for as this opens and renewed while it stays.
class MyQrView extends StatefulWidget {
  const MyQrView({super.key, this.sheet = false});

  /// In the sheet: Scan closes it first, so the person added opens over Settings, not under the sheet.
  final bool sheet;

  @override
  State<MyQrView> createState() => _MyQrViewState();
}

class _MyQrViewState extends State<MyQrView> {
  InviteInfo? _invite;
  Object? _error;
  bool _busy = false;
  bool _canScan = false;

  /// A renewal is under way (its prompt may be open): a second tap does not start another.
  bool _renewing = false;

  /// The code on screen expired and could not renew by itself: one tap shows a new one.
  bool _stale = false;
  Timer? _timer;

  /// The PIN or password the owner typed for this screen: renewals reuse it, so the screen asks once per opening, not
  /// every 10 minutes. Only in memory, only while the screen is open (dropped on close and when the daemon refuses it).
  PasswordAuth? _kept;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_renew(asked: true)));
    final s = QrScanner.instance;
    if (s != null) {
      unawaited(s.available().then((can) {
        if (mounted && can) setState(() => _canScan = true);
      }, onError: (Object _) {}));
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _kept = null;
    super.dispose();
  }

  /// A new code. [asked]: the person opened the screen or tapped (the password prompt may open); otherwise the timer
  /// renews with one touch, or leaves the code to fade when there is no touch to give.
  Future<void> _renew({required bool asked}) async {
    if (_renewing || !mounted) return;
    _renewing = true;
    final m = AppScope.read(context);
    final l = context.l;
    setState(() => _error = null);
    InviteInfo? got;
    Object? err;
    if (_kept case final kept?) {
      // Typed once when the screen opened: no prompt again while it stays open.
      setState(() => _busy = true);
      final (i, e) = await m.createInvite(InviteKind.qr, auth: kept);
      got = i;
      err = e;
      if (e != null) _kept = null;
    } else if (asked) {
      // The spinner only while the daemon works, not under the password prompt.
      final (_, e) = await confirmOwner(
        context,
        action: l.myQrAction,
        cli: 'antenna invite --kind qr',
        run: (auth) async {
          if (mounted) setState(() => _busy = true);
          final (i, e) = await m.createInvite(InviteKind.qr, auth: auth);
          got = i;
          if (e == null && auth is PasswordAuth) _kept = auth;
          return e;
        },
      );
      err = e;
    } else if (m.touchIdReady) {
      setState(() => _busy = true);
      final (i, e) = await m.createInvite(InviteKind.qr, auth: TouchAuth(touchIdConfirmReason(l, l.myQrAction)));
      got = i;
      err = e;
    }
    _renewing = false;
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (got != null) {
        _invite = got;
        _stale = false;
        _schedule(m.now(), got!);
      } else {
        _error = err;
        _stale = _invite != null;
      }
    });
  }

  void _schedule(DateTime now, InviteInfo i) {
    _timer?.cancel();
    final left = DateTime.fromMillisecondsSinceEpoch(i.expiresMs).difference(now) - _renewAhead;
    _timer = Timer(left < const Duration(seconds: 10) ? const Duration(seconds: 10) : left, () {
      if (!mounted) return;
      setState(() => _stale = true);
      unawaited(_renew(asked: false));
    });
  }

  /// Scan someone else's code: from the sheet, the sheet closes first and the join dialog opens over Settings.
  Future<void> _scan() async {
    final nav = Navigator.of(context);
    final host = nav.context;
    void say(String text) => ScaffoldMessenger.maybeOf(host)?.showSnackBar(SnackBar(content: Text(text)));
    if (widget.sheet) nav.pop();
    final link = await scanInviteLink(widget.sheet ? host : context, say);
    final at = widget.sheet ? host : context;
    if (link == null || !at.mounted) return;
    await showJoinDialog(at, link: link, scanned: true);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final name = m.myUsername;
    // The short code (PROTOCOL §29.9) when the directory took its record, else the whole link: both are the invite
    final link = _invite?.qr ?? _invite?.link;
    return LayoutBuilder(builder: (context, c) {
      // The card as wide as the screen allows, up to 320; the glow takes its room around it
      final side = math.min(320.0, c.maxWidth - 2 * liveQrGlowRoom - 32).clamp(160.0, 320.0);
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Center(
                child: link == null || link.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(liveQrGlowRoom),
                        child: SizedBox.square(
                          dimension: side,
                          child: _Placeholder(busy: _busy, onShow: () => unawaited(_renew(asked: true))),
                        ),
                      )
                    : GestureDetector(
                        onTap: _stale ? () => unawaited(_renew(asked: true)) : null,
                        child: Stack(alignment: Alignment.center, children: [
                          AnimatedOpacity(
                            duration: XMotion.normal,
                            opacity: _stale ? 0.12 : 1,
                            child: LiveQrCard(data: link, width: side, label: name == null ? null : '@$name'),
                          ),
                          if (_stale)
                            FilledButton.icon(
                              key: const Key('my-qr-refresh'),
                              onPressed: _busy ? null : () => unawaited(_renew(asked: true)),
                              icon: const Icon(Icons.refresh_rounded, size: 20),
                              label: Text(l.myQrRefresh),
                            ),
                        ]),
                      ),
              ),
              // Before the first code (its prompt may be open) the @name shows on its own; the card carries it after
              if ((link == null || link.isEmpty) && name != null)
                Text('@$name', key: const Key('my-qr-username'), style: XText.h2, textAlign: TextAlign.center),
              if (name == null)
                Center(
                  child: TextButton(
                    key: const Key('my-qr-choose-username'),
                    onPressed: () => unawaited(openUsername(context)),
                    child: Text(l.myQrChooseUsername),
                  ),
                ),
              if (name != null && m.usernameNotPublished)
                const UsernameNotPublishedNote(key: Key('my-qr-not-published'), center: true),
              const SizedBox(height: 4),
              Text(l.myQrHint, style: XText.bodyDim, textAlign: TextAlign.center),
              const SizedBox(height: 4),
              Text(l.myQrRenews, key: const Key('my-qr-renews'), style: XText.meta, textAlign: TextAlign.center),
              if (_error != null && !_stale)
                ErrorLine(describeContactsError(l, _error!), key: const Key('my-qr-error')),
              const SizedBox(height: 24),
              _BigButton(
                key: const Key('my-qr-share'),
                primary: true,
                icon: Icons.ios_share_rounded,
                label: l.myQrShare,
                onPressed: () => unawaited(shareInviteLink(context)),
              ),
              if (_canScan) ...[
                const SizedBox(height: 12),
                _BigButton(
                  key: const Key('my-qr-scan'),
                  icon: Icons.qr_code_scanner_rounded,
                  label: l.phoneScanQr,
                  onPressed: () => unawaited(_scan()),
                ),
              ],
            ]),
          ),
        ),
      );
    });
  }
}

/// A full-width button of the sheet: 52 tall, rounded; the first one filled with the brand blue, the second a quiet
/// card-coloured one.
class _BigButton extends StatelessWidget {
  const _BigButton(
      {super.key, required this.icon, required this.label, required this.onPressed, this.primary = false});

  final IconData icon;
  final String label;
  final VoidCallback onPressed;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final style = ButtonStyle(
      minimumSize: const WidgetStatePropertyAll(Size.fromHeight(52)),
      shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.circular(XRadius.xl))),
      backgroundColor: WidgetStatePropertyAll(primary ? XColors.accentFill : insetCardColor),
      foregroundColor: WidgetStatePropertyAll(primary ? XColors.onAccent : XColors.accent),
      textStyle: WidgetStatePropertyAll(XText.body.copyWith(fontWeight: FontWeight.w600)),
      elevation: const WidgetStatePropertyAll(0),
    );
    return FilledButton.icon(
      style: style,
      onPressed: onPressed,
      icon: Icon(icon, size: 20),
      label: FittedBox(fit: BoxFit.scaleDown, child: Text(label, maxLines: 1)),
    );
  }
}

/// Before the first code: a calm card with a spinner, or the button that asks for it (the prompt was closed).
class _Placeholder extends StatelessWidget {
  const _Placeholder({required this.busy, required this.onShow});
  final bool busy;
  final VoidCallback onShow;

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          color: XColors.bg2,
          borderRadius: BorderRadius.circular(XRadius.xxl),
          border: Border.all(color: XColors.line),
        ),
        alignment: Alignment.center,
        child: busy
            ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
            : FilledButton(key: const Key('my-qr-show'), onPressed: onShow, child: Text(context.l.myQrShow)),
      );
}
