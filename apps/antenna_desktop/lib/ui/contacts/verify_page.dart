// SPDX-License-Identifier: AGPL-3.0-only
// "Verify security code" (D-171, CONTACTS §5), as Signal's safety number screen: the 6 digits (or the same 6 animals)
// both sides see, a QR code of the link's verify value, "Scan their code", and "Codes match" / "Codes differ". Each side
// keeps its own mark: comparing marks this side only, and scanning the other's code marks the side that scanned (the
// daemon compares the scanned value in constant time; the screen never decides). "Codes differ" says what to do. A
// link made with the code (pairing v1) was verified then and has nothing to compare now (§5.3).

import 'dart:async';

import 'package:flutter/material.dart';

import '../../host/contact_share.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../contact/contact_panel.dart' show confirmRevokeContact;
import '../pairing/sas_view.dart';
import '../widgets/brand_qr.dart';
import '../widgets/dialog_shell.dart';
import '../widgets/x_buttons.dart';
import 'contacts_text.dart';

/// "Verify security code" of the contact on [linkId], as its own screen.
Future<void> openVerify(BuildContext context, String linkId) =>
    Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => VerifyPage(linkId)));

class VerifyPage extends StatefulWidget {
  const VerifyPage(this.linkId, {super.key});
  final String linkId;

  @override
  State<VerifyPage> createState() => _VerifyPageState();
}

enum _Outcome { none, matched, scannedOk, differ }

class _VerifyPageState extends State<VerifyPage> {
  VerifyCodeReply? _code;
  Object? _loadError;
  String? _error;
  bool _emoji = false;
  bool _busy = false;
  bool _canScan = false;
  _Outcome _outcome = _Outcome.none;

  /// What a tap or a scan found shows under the buttons, below the fold on a phone.
  final _outcomeKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_load()));
    unawaited(() async {
      final s = QrScanner.instance;
      final can = s != null && await s.available();
      if (mounted && can) setState(() => _canScan = true);
    }());
  }

  Future<void> _load() async {
    try {
      final c = await AppScope.read(context).verifyCode(widget.linkId);
      if (mounted) setState(() => _code = c);
    } on XClientException catch (e) {
      if (mounted) setState(() => _loadError = e);
    }
  }

  /// Brings what a tap or a scan found into view, at once: otherwise "Codes differ" changes nothing a phone shows.
  void _reveal() => WidgetsBinding.instance.addPostFrameCallback((_) {
        final c = _outcomeKey.currentContext;
        if (c != null && c.mounted) {
          unawaited(Scrollable.ensureVisible(c, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd));
        }
      });

  Future<void> _mark(String how, {String? value}) async {
    final l = context.l;
    setState(() {
      _busy = true;
      _error = null;
    });
    final err = await AppScope.read(context).markVerified(widget.linkId, how: how, value: value);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (err == null) {
        _outcome = how == VerifyHow.qr ? _Outcome.scannedOk : _Outcome.matched;
      } else if (how == VerifyHow.qr && err is XControlException && err.code != XErrorCode.unknownCommand) {
        // The daemon refused the scanned value: it is not this link's code.
        _outcome = _Outcome.differ;
      } else {
        _error = describeContactsError(l, err);
      }
    });
    _reveal();
  }

  Future<void> _scan() async {
    final s = QrScanner.instance;
    if (s == null) return;
    final l = context.l;
    final String? text;
    try {
      text = await s.scan(prompt: l.verifyScanPrompt);
    } on Exception {
      if (mounted) setState(() => _error = l.phoneScanUnavailable);
      _reveal();
      return;
    }
    if (text == null || !mounted) return;
    if (!text.trim().toLowerCase().startsWith('antenna://verify#')) {
      setState(() => _error = l.verifyScanNotCode);
      _reveal();
      return;
    }
    await _mark(VerifyHow.qr, value: text.trim());
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final c = m.contactById(widget.linkId);
    final name = c?.label ?? '';
    final verified = c?.isVerified ?? false;
    final code = _code;
    final children = <Widget>[];
    if (_loadError != null) {
      children.add(ErrorLine(describeContactsError(l, _loadError!), key: const Key('verify-load-error')));
    } else if (code == null) {
      children.add(const Padding(
        padding: EdgeInsets.all(32),
        child: Center(child: SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))),
      ));
    } else if (code.pairedWithCode) {
      children.addAll([
        _Status(verified: true, text: l.verifyV1),
        const SizedBox(height: 8),
        Text(l.verifyV1Hint, key: const Key('verify-v1'), style: XText.bodyDim, textAlign: TextAlign.center),
      ]);
    } else {
      final done = verified || _outcome == _Outcome.matched || _outcome == _Outcome.scannedOk;
      children.addAll([
        _Status(verified: done, text: done ? l.verifyVerifiedWith(name) : l.verifyNotVerifiedWith(name)),
        const SizedBox(height: 16),
        Text(l.verifyHowTo(name), style: XText.bodyDim, textAlign: TextAlign.center),
        const SizedBox(height: 16),
        if (code.sas != null) ...[
          Center(child: SasModeSwitch(emoji: _emoji, onChanged: (v) => setState(() => _emoji = v))),
          const SizedBox(height: 12),
          SasDisplay(key: const Key('verify-sas'), code: code.sas!, emoji: _emoji),
        ],
        if (code.qr != null) ...[
          const SizedBox(height: 24),
          Center(child: BrandQr(code.qr!, key: const Key('verify-qr'), size: 200)),
          const SizedBox(height: 8),
          Text(l.verifyQrHint(name), style: XText.meta, textAlign: TextAlign.center),
        ],
        const SizedBox(height: 24),
        if (_canScan) ...[
          OutlinedButton.icon(
            key: const Key('verify-scan'),
            onPressed: _busy ? null : () => unawaited(_scan()),
            icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
            label: Text(l.verifyScanTheirs),
          ),
          const SizedBox(height: 8),
        ],
        if (!done) ...[
          FilledButton(
            key: const Key('verify-match'),
            onPressed: _busy ? null : () => unawaited(_mark(VerifyHow.code)),
            child: Text(l.verifyCodesMatch),
          ),
          const SizedBox(height: 8),
          TextButton(
            key: const Key('verify-differ'),
            onPressed: _busy
                ? null
                : () {
                    setState(() => _outcome = _Outcome.differ);
                    _reveal();
                  },
            child: Text(l.verifyCodesDiffer),
          ),
        ],
        Column(key: _outcomeKey, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (_outcome == _Outcome.scannedOk)
            Text(l.verifyScannedOk(name),
                key: const Key('verify-scanned-ok'), style: XText.bodyDim, textAlign: TextAlign.center),
          if (_outcome == _Outcome.differ)
            _DifferHelp(
              name: name,
              onRemove: c == null
                  ? null
                  : () async {
                      if (!await confirmRevokeContact(context, c) || !context.mounted) return;
                      // The contact is gone: back to the chats.
                      Navigator.of(context).popUntil((route) => route.isFirst);
                    },
            ),
          if (_error != null) ErrorLine(_error!, key: const Key('verify-error')),
        ]),
      ]);
    }
    return Scaffold(
      key: const Key('verify-page'),
      backgroundColor: XColors.bg1,
      appBar: AppBar(backgroundColor: XColors.bg1, title: Text(l.verifyTitle)),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            // Not a lazy list: what a tap found, at the end, must exist to be scrolled into view.
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
            ),
          ),
        ),
      ),
    );
  }
}

/// The state in one line: a check or a quiet shield.
class _Status extends StatelessWidget {
  const _Status({required this.verified, required this.text});
  final bool verified;
  final String text;

  @override
  Widget build(BuildContext context) => Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        Icon(verified ? Icons.verified_rounded : Icons.shield_outlined,
            size: 20, color: verified ? XColors.ok : XColors.textMute),
        const SizedBox(width: 8),
        Flexible(
          child: Text(text,
              key: Key(verified ? 'verify-status-yes' : 'verify-status-no'),
              style: XText.title.copyWith(color: verified ? XColors.ok : XColors.text)),
        ),
      ]);
}

/// "Codes differ": what it may mean and what to do, calmly.
class _DifferHelp extends StatelessWidget {
  const _DifferHelp({required this.name, this.onRemove});
  final String name;

  /// Delete the contact (its own confirmation first), as the help says to.
  final Future<void> Function()? onRemove;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return Container(
      key: const Key('verify-differ-help'),
      margin: const EdgeInsets.only(top: 16),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Color.alphaBlend(XColors.warn.withValues(alpha: XColors.isDark ? 0.12 : 0.08), XColors.bg1),
        borderRadius: BorderRadius.circular(XRadius.l),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(l.verifyDifferTitle, style: XText.title),
        const SizedBox(height: 8),
        Text(l.verifyDifferBody(name), style: XText.body),
        if (onRemove case final remove?) ...[
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('verify-differ-remove'),
              onPressed: () => unawaited(remove()),
              style: XButtons.destructive(),
              icon: const Icon(Icons.person_remove_outlined, size: 18),
              label: Text(l.verifyDifferRemove),
            ),
          ),
        ],
      ]),
    );
  }
}
