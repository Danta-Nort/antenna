// SPDX-License-Identifier: AGPL-3.0-only
// The ring (x-control/9, CONTROL §42, docs/proposals/CIRCLES.md §4, D-174; experimental): over everything while a
// family member's wake or SOS rings here, until the owner answers. The name and the reason, big; then what a person
// does when woken: Answer (a voice call), I'm OK (a reply the sender sees; on an SOS it is "Got it", the same reply,
// which the sender reads as "<name> sees your signal"), Dismiss (their next wake within 10 minutes will not ring), and,
// apart below it, Do not wake me again (Close at once, so their wakes stop ringing; a snackbar offers Undo). The sound
// loops while it is up (lib/host/ring_alerts.dart), and stops with any of the four.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/format.dart';
import '../../state/messages.dart' show describeError;
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../widgets/contact_name.dart';
import '../widgets/person_avatar.dart';

/// Shows the ring above [child] while a wake rings here.
class RingLayer extends StatelessWidget {
  const RingLayer({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final ring = AppScope.of(context).ringOnScreen;
    return Stack(fit: StackFit.expand, children: [
      child,
      if (ring != null) Positioned.fill(child: RingScreen(ring, key: ValueKey('ring-screen-${ring.id}'))),
    ]);
  }
}

/// The ring's words for a wake: "Anna is calling you" / "Anna needs help".
String ringTitle(AppLocalizations l, RingInfo r, String name) => r.isSos ? l.ringTitleSos(name) : l.ringTitleWake(name);

class RingScreen extends StatelessWidget {
  const RingScreen(this.ring, {super.key});
  final RingInfo ring;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final name = switch (m.contactById(ring.linkId)) {
      final c? => contactName(l, c),
      null => ring.contact,
    };
    const fg = Colors.white;
    final at = DateTime.fromMillisecondsSinceEpoch(ring.receivedMs ?? ring.ts);
    return Material(
      key: const Key('ring-screen'),
      color: ring.isSos ? const Color(0xFF3A0D10) : const Color(0xFF101418),
      child: SafeArea(
        child: LayoutBuilder(
          builder: (context, box) => SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: box.maxHeight),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(24, 48, 24, 32),
                child: Column(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                  Column(children: [
                    Icon(ring.isSos ? Icons.sos_rounded : Icons.alarm_rounded, color: fg, size: 32),
                    const SizedBox(height: 24),
                    PersonAvatar.link(ring.linkId, name: name, size: 96),
                    const SizedBox(height: 24),
                    Text(ringTitle(l, ring, name),
                        key: const Key('ring-title'),
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: fg, fontSize: XType.h1, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 8),
                    Text(hhmm(at), style: TextStyle(color: fg.withValues(alpha: 0.75), fontSize: XType.h3)),
                  ]),
                  const SizedBox(height: 48),
                  Column(children: [
                    Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                      // On an SOS "I'm OK" means nothing: the sender is the one in trouble. The same reply says
                      // "Got it" there (CONTROL §42: `ok` with the SOS's `ref`).
                      _RingButton(
                        key: Key(ring.isSos ? 'ring-seen' : 'ring-ok'),
                        icon: ring.isSos ? Icons.visibility_rounded : Icons.check_rounded,
                        label: ring.isSos ? l.ringSeen : l.ringOk,
                        color: const Color(0xFF2F6FEB),
                        onTap: () => unawaited(m.answerRing(ring, RingAnswer.ok)),
                      ),
                      _RingButton(
                        key: const Key('ring-answer'),
                        icon: Icons.call,
                        label: l.ringAnswer,
                        color: const Color(0xFF30A46C),
                        onTap: () => unawaited(m.answerRing(ring, RingAnswer.answer)),
                      ),
                    ]),
                    const SizedBox(height: 32),
                    TextButton(
                      key: const Key('ring-dismiss'),
                      style: TextButton.styleFrom(foregroundColor: fg),
                      onPressed: () => unawaited(m.answerRing(ring, RingAnswer.dismiss)),
                      child: Text(l.ringDismiss),
                    ),
                    // Apart from Dismiss and smaller, so a sleepy thumb does not take one for the other.
                    const SizedBox(height: 40),
                    TextButton(
                      key: const Key('ring-lower'),
                      // The app's own text style, smaller: a bare TextStyle would drop the app's font.
                      style: TextButton.styleFrom(foregroundColor: fg.withValues(alpha: 0.7), textStyle: XText.meta),
                      onPressed: () => unawaited(_lower(context, name)),
                      child: Text(l.ringLower),
                    ),
                  ]),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Do not wake me again: the contact becomes Close, the ring goes, and a snackbar says so with Undo (back to the level
/// it had), since one tap at night should not cost a family member their way to reach this phone.
extension on RingScreen {
  Future<void> _lower(BuildContext context, String name) async {
    final m = AppScope.read(context);
    final l = context.l;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final before = m.contactById(ring.linkId)?.closeness ?? Closeness.family;
    final err = await m.lowerRing(ring);
    if (messenger == null) return;
    if (err != null) {
      messenger.showSnackBar(SnackBar(content: Text(describeError(l, err))));
      return;
    }
    messenger.showSnackBar(SnackBar(
      key: const Key('ring-lowered'),
      duration: const Duration(seconds: 10),
      content: Text(l.ringLowered(name)),
      action: SnackBarAction(
        key: const Key('ring-lowered-undo'),
        label: l.ringLoweredUndo,
        onPressed: () => unawaited(m.setCloseness(ring.linkId, before)),
      ),
    ));
  }
}

class _RingButton extends StatelessWidget {
  const _RingButton(
      {super.key, required this.icon, required this.label, required this.color, required this.onTap});
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Column(mainAxisSize: MainAxisSize.min, children: [
        Semantics(
          button: true,
          label: label,
          child: Material(
            color: color,
            shape: const CircleBorder(),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: onTap,
              child: SizedBox(width: 72, height: 72, child: Icon(icon, color: Colors.white, size: 32)),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(label, style: const TextStyle(color: Colors.white, fontSize: XType.body)),
      ]);
}
