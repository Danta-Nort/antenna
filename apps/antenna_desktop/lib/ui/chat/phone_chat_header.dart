// SPDX-License-Identifier: AGPL-3.0-only
// The phone's conversation bar, as Signal's (the owner, 2026-12-01: the name was cut to "Ami…" by five icons, a
// verification word, "offline" and "2 queued"): the back control, the picture and the FULL name in one capsule with
// one plain line under it ("typing…" while the contact types, D-231; else "online"; nothing when the contact is
// offline or hides it), and on the right one capsule
// with video and voice calls. Nothing else: the picture or the name open the contact's page, where the shared photos
// and files, the wake, closeness, verification, notifications and blocking live; a message waiting in the queue shows
// its own clock. A family contact's wake stays one long press away on the call capsule. The only other word is a
// warning: when the copies of the history differ or the link needs a rekey, the line under the name says so.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart' show ContactInfo;
import '../../state/facts.dart' show SecureState;
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../contact/contact_panel.dart' show openContactCardPage;
import '../home/chat_menu.dart' show chatTitle;
import '../widgets/agent_avatar.dart';
import '../widgets/agent_logo.dart' show AgentRef;
import '../widgets/person_avatar.dart';
import 'secure_indicator.dart';
import 'wake_sheet.dart' show showWakeSheet;

/// The capsule with the picture and the name; a tap opens the contact's page.
class PhoneChatTitle extends StatelessWidget {
  const PhoneChatTitle(this.c, {super.key});
  final ContactInfo c;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final k = m.openThreadOf(c.linkId);
    final title = chatTitle(l, m, c, k);
    final presence = m.presenceOf(c);
    final secure = SecureState.of(c);
    final warn = secure == SecureState.mismatch || secure == SecureState.rekey;
    final Widget? line = warn
        ? SecureIndicator(c, onDetails: () => unawaited(openContactCardPage(context)))
        : m.typingOf(c.linkId)
            ? Text(l.chatTyping,
                key: const Key('chat-header-typing'), style: XText.meta.copyWith(color: XColors.accent))
            : presence == true
                ? Text(l.commonOnline,
                    key: const Key('chat-header-online'), style: XText.meta.copyWith(color: XColors.ok))
                : null;
    return Material(
      color: XColors.bg2,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const Key('chat-header-name'),
        onTap: () => unawaited(openContactCardPage(context)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(4, 4, 16, 4),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            KeyedSubtree(
              key: const Key('chat-header-avatar'),
              child: k.isPerson
                  ? PersonAvatar(c, size: 36)
                  : AgentAvatar(AgentRef(k.agent!, contact: c.label, linkId: c.linkId), size: 36),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                // One line, the whole width the bar leaves: the name is shortened only when it truly does not fit
                Text(title,
                    key: const Key('chat-header-title'),
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: XText.title.copyWith(fontWeight: FontWeight.w600)),
                ?line,
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}

/// The capsule with video and voice calls (a person's chat, calls available); a long press on voice wakes a family
/// contact that lets this phone wake it. Nothing when there is nothing to offer.
class PhoneCallCapsule extends StatelessWidget {
  const PhoneCallCapsule(this.c, {super.key});
  final ContactInfo c;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final k = m.openThreadOf(c.linkId);
    if (!m.callsAvailable || !k.isPerson || c.peerKind == 'agent') return const SizedBox.shrink();
    final wake = m.canRing(c);
    return Material(
      key: const Key('chat-call-capsule'),
      color: XColors.bg2,
      shape: const StadiumBorder(),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        IconButton(
          key: const Key('chat-call-video'),
          tooltip: l.callVideo,
          onPressed: () => m.startCall(c.linkId, video: true),
          icon: Icon(Icons.videocam_outlined, size: 24, color: XColors.text),
        ),
        GestureDetector(
          key: const Key('chat-call-voice-hold'),
          onLongPress: wake ? () => unawaited(showWakeSheet(context, c)) : null,
          child: IconButton(
            key: const Key('chat-call-voice'),
            tooltip: wake ? '${l.callVoice} · ${l.wakeAction}' : l.callVoice,
            onPressed: () => m.startCall(c.linkId, video: false),
            icon: Icon(Icons.call_outlined, size: 22, color: XColors.text),
          ),
        ),
      ]),
    );
  }
}

/// The same bar inside the conversation when the list stands beside it (no back: the list is right there).
class PhoneChatHeaderRow extends StatelessWidget {
  const PhoneChatHeaderRow(this.c, {super.key});
  final ContactInfo c;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Row(children: [
          Flexible(child: Align(alignment: Alignment.centerLeft, child: PhoneChatTitle(c))),
          const SizedBox(width: 8),
          PhoneCallCapsule(c),
        ]),
      );
}
