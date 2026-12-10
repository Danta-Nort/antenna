// SPDX-License-Identifier: AGPL-3.0-only
// "Wake" in a chat (x-control/9, CONTROL §42, docs/proposals/CIRCLES.md §4, D-174; experimental): the button shows only
// while the contact lets this side wake it (`may_ring`), and opens a sheet with two choices, Wake and SOS, and one
// button that sends only after a deliberate press of a second (its ring fills while held; a short tap sends nothing
// and says to keep holding), as the phones' own emergency calls do. When the next one may go comes from the daemon
// (`ring_state`), said in minutes; a refusal is said in words.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/messages.dart' show describeError;
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../widgets/dialog_shell.dart';
import '../widgets/sheet_close.dart';

/// How long the send button must be held.
const wakeHoldTime = Duration(seconds: 1);

/// The chat header's Wake button; nothing when the contact does not let this side wake it.
class WakeButton extends StatelessWidget {
  const WakeButton(this.c, {super.key});
  final ContactInfo c;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    if (!m.canRing(c)) return const SizedBox.shrink();
    return IconButton(
      key: const Key('chat-wake'),
      tooltip: context.l.wakeAction,
      onPressed: () => unawaited(showWakeSheet(context, c)),
      icon: Icon(Icons.alarm_rounded, size: 20, color: XColors.textDim),
    );
  }
}

/// The wake sheet: a bottom sheet on a phone, a dialog on a computer.
Future<void> showWakeSheet(BuildContext context, ContactInfo c) {
  final m = AppScope.read(context);
  if (m.phone) {
    return showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
          child: Stack(children: [
        Padding(padding: const EdgeInsets.fromLTRB(24, 0, 24, 24), child: WakeSheet(c, key: const Key('wake-sheet'))),
        const Positioned(top: 0, right: 8, child: SheetCloseButton()),
      ])),
    );
  }
  return showXDialog<void>(
    context,
    (ctx) => XDialogShell(
      title: ctx.l.wakeSheetTitle(c.label),
      icon: Icons.alarm_rounded,
      width: 420,
      child: WakeSheet(c, key: const Key('wake-sheet'), showTitle: false),
    ),
  );
}

class WakeSheet extends StatefulWidget {
  const WakeSheet(this.c, {super.key, this.showTitle = true});
  final ContactInfo c;

  /// The dialog has its own title.
  final bool showTitle;

  @override
  State<WakeSheet> createState() => _WakeSheetState();
}

class _WakeSheetState extends State<WakeSheet> {
  String _kind = RingKind.wake;
  bool _sending = false;
  bool _hint = false;
  String? _error;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    unawaited(AppScope.read(context).refreshRingState(widget.c.linkId));
    // The minutes left count down while the sheet is open.
    _tick = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  /// Minutes until the next one of [kind] may go; 0 when now.
  int _minutesLeft(String kind) {
    final m = AppScope.read(context);
    final next = m.ringStates[widget.c.linkId]?.nextOf(kind) ?? 0;
    final left = next - m.now().millisecondsSinceEpoch;
    if (next == 0 || left <= 0) return 0;
    return (left / 60000).ceil();
  }

  Future<void> _send() async {
    if (_sending) return;
    final m = AppScope.read(context);
    final l = context.l;
    final name = widget.c.label;
    setState(() {
      _sending = true;
      _error = null;
      _hint = false;
    });
    final err = await m.sendRing(widget.c.linkId, _kind);
    if (!mounted) return;
    if (err == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _sending = false;
      _error = switch (err) {
        XControlException(code: XErrorCode.forbidden) => l.wakeForbidden(name),
        // The state is read again: the cooldown line says when, so the error only says so when the daemon did not
        XControlException(code: XErrorCode.rateLimited) => _minutesLeft(_kind) > 0 ? null : l.wakeRateLimited,
        _ => describeError(l, err),
      };
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    AppScope.of(context); // rebuild when ring_state arrives
    final name = widget.c.label;
    final left = _minutesLeft(_kind);
    final sos = _kind == RingKind.sos;
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (widget.showTitle) ...[
        Text(l.wakeSheetTitle(name), style: XText.h2, key: const Key('wake-title')),
        const SizedBox(height: 16),
      ],
      _KindTile(
        key: const Key('wake-kind-wake'),
        title: l.wakeAction,
        line: l.wakeKindWakeLine,
        icon: Icons.alarm_rounded,
        selected: !sos,
        onTap: () => setState(() => _kind = RingKind.wake),
      ),
      const SizedBox(height: 8),
      _KindTile(
        key: const Key('wake-kind-sos'),
        title: l.wakeKindSos,
        line: l.wakeKindSosLine,
        icon: Icons.sos_rounded,
        selected: sos,
        danger: true,
        onTap: () => setState(() => _kind = RingKind.sos),
      ),
      const SizedBox(height: 24),
      Center(
        child: HoldToSend(
          key: const Key('wake-hold'),
          // While it cools down the cooldown line says it all: no "hold" under a button that does nothing.
          label: left > 0 ? null : (sos ? l.wakeHoldSos : l.wakeHold),
          semanticsLabel: sos ? l.wakeHoldSos : l.wakeHold,
          icon: sos ? Icons.sos_rounded : Icons.alarm_rounded,
          color: sos ? XColors.danger : XColors.accentFill,
          enabled: left == 0 && !_sending,
          busy: _sending,
          onShortTap: () => setState(() => _hint = true),
          onHeld: () => unawaited(_send()),
        ),
      ),
      const SizedBox(height: 12),
      if (left > 0)
        Text(sos ? l.wakeSosCooldown(left) : l.wakeCooldown(name, left),
            key: const Key('wake-cooldown'),
            textAlign: TextAlign.center,
            style: XText.meta.copyWith(color: XColors.textDim))
      else if (_hint)
        Text(l.wakeHoldHint,
            key: const Key('wake-hint'),
            textAlign: TextAlign.center,
            style: XText.meta.copyWith(color: XColors.textDim)),
      if (_error case final e?) ErrorLine(e, key: const Key('wake-error')),
    ]);
  }
}

class _KindTile extends StatelessWidget {
  const _KindTile({
    super.key,
    required this.title,
    required this.line,
    required this.icon,
    required this.selected,
    required this.onTap,
    this.danger = false,
  });
  final String title;
  final String line;
  final IconData icon;
  final bool selected;
  final bool danger;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tint = danger ? XColors.danger : XColors.accent;
    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        color: selected ? XColors.accentSoft : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(XRadius.l),
          side: BorderSide(color: selected ? tint : XColors.line),
        ),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(XRadius.l),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(children: [
              Icon(icon, color: selected ? tint : XColors.textDim),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title, style: XText.body.copyWith(fontWeight: FontWeight.w600)),
                  Text(line, style: XText.meta.copyWith(color: XColors.textDim)),
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// A round button that acts only after it is held for [wakeHoldTime]: a ring around it fills while held, and letting
/// go early resets it ([onShortTap]).
class HoldToSend extends StatefulWidget {
  const HoldToSend({
    super.key,
    required this.label,
    required this.color,
    required this.onHeld,
    required this.onShortTap,
    this.semanticsLabel,
    this.icon = Icons.alarm_rounded,
    this.enabled = true,
    this.busy = false,
  });

  /// Under the button; `null`: none (the screen says why it cannot be pressed).
  final String? label;

  /// What a screen reader says; [label] when not given.
  final String? semanticsLabel;

  /// The kind being sent: the alarm clock for a wake, SOS for an SOS.
  final IconData icon;
  final Color color;
  final VoidCallback onHeld;
  final VoidCallback onShortTap;
  final bool enabled;
  final bool busy;

  @override
  State<HoldToSend> createState() => _HoldToSendState();
}

class _HoldToSendState extends State<HoldToSend> with SingleTickerProviderStateMixin {
  late final _hold = AnimationController(vsync: this, duration: wakeHoldTime)
    ..addStatusListener((s) {
      if (s == AnimationStatus.completed) {
        _done = true;
        widget.onHeld();
      }
    });
  bool _done = false;

  @override
  void dispose() {
    _hold.dispose();
    super.dispose();
  }

  void _down(PointerDownEvent _) {
    if (!widget.enabled) return;
    _done = false;
    unawaited(_hold.forward(from: 0));
  }

  void _up() {
    if (!widget.enabled) return;
    if (!_done) widget.onShortTap();
    _hold.stop();
    _hold.value = 0;
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.enabled ? widget.color : XColors.textMute;
    return Semantics(
      button: true,
      enabled: widget.enabled,
      label: widget.semanticsLabel ?? widget.label,
      child: Listener(
        onPointerDown: _down,
        onPointerUp: (_) => _up(),
        onPointerCancel: (_) => _up(),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(
            width: 96,
            height: 96,
            child: Stack(alignment: Alignment.center, children: [
              AnimatedBuilder(
                animation: _hold,
                builder: (_, _) => SizedBox(
                  width: 96,
                  height: 96,
                  child: CircularProgressIndicator(
                    key: const Key('wake-hold-progress'),
                    value: widget.busy ? null : _hold.value,
                    strokeWidth: 4,
                    color: color,
                    backgroundColor: color.withValues(alpha: 0.18),
                  ),
                ),
              ),
              Container(
                width: 76,
                height: 76,
                decoration: BoxDecoration(color: color, shape: BoxShape.circle),
                child: Icon(widget.icon, color: Colors.white, size: 32),
              ),
            ]),
          ),
          if (widget.label case final label?) ...[
            const SizedBox(height: 8),
            Text(label, style: XText.label.copyWith(color: widget.enabled ? null : XColors.textMute)),
          ],
        ]),
      ),
    );
  }
}
