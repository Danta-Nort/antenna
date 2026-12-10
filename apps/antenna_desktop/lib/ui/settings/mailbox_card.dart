// SPDX-License-Identifier: AGPL-3.0-only
// "Deliver while you're offline" (D-162, CONTROL §36): one switch for the offline mailbox, in the window's Settings →
// Network and in the phone's Settings. Turning it on is an owner command (the server learns this node's address and
// when it reads): one touch or the password, as for the other owner commands ([confirmOwner]); turning it off needs
// neither. Under the switch: where the messages wait, and a server that fails, in plain words. The state comes only from
// `mailbox_status` and `mailbox_set`.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/mailbox.dart' show defaultMailboxServer;
import '../../state/messages.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../security/owner_confirm.dart';
import '../widgets/dialog_shell.dart';
import '../widgets/inset_group.dart';
import '../widgets/section_page.dart';
import 'settings_page.dart' show SettingRow;

/// A server's host as people read it (no scheme, no pins); the URL itself when it does not parse.
String mailboxHost(String server) {
  final u = Uri.tryParse(server);
  if (u == null || u.host.isEmpty) return server;
  return u.hasPort ? '${u.host}:${u.port}' : u.host;
}

/// What a failing server means for the owner (CONTROL §36 `failing`).
String mailboxFailText(AppLocalizations l, MailboxFailure f) {
  final host = mailboxHost(f.server);
  return switch (f.code) {
    MailboxFailCode.tls => l.mailboxFailTls(host),
    MailboxFailCode.network => l.mailboxFailNetwork(host),
    _ => l.mailboxFailOther(host, f.code),
  };
}

/// The switch and its state, shared by the window's card and the phone's row.
mixin _MailboxSwitchState<T extends StatefulWidget> on State<T> {
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) AppScope.read(context).refreshMailbox();
    });
  }

  Future<void> _set(bool enabled) async {
    final m = AppScope.read(context);
    final l = context.l;
    setState(() {
      _busy = true;
      _error = null;
    });
    Object? err;
    if (enabled) {
      final (_, e) = await confirmOwner(context,
          action: l.mailboxEnable, run: (auth) => m.setMailbox(enabled: true, auth: auth));
      err = e;
    } else {
      err = await m.setMailbox(enabled: false);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = err == null ? null : describeError(l, err);
    });
  }

  /// [adaptive]: the system's own switch on a phone (iOS's on an iPhone).
  Widget _switch(Key key, bool on, {bool adaptive = false}) => adaptive
      ? Switch.adaptive(key: key, value: on, onChanged: _busy ? null : _set)
      : Switch(key: key, value: on, onChanged: _busy ? null : _set);

  /// Our own server goes unnamed (the text above says what it keeps); a server the owner set is named, so they can
  /// tell which one is in use.
  static String _onText(AppLocalizations l, String server) =>
      server == defaultMailboxServer ? l.mailboxOnOurs : l.mailboxOn(mailboxHost(server));

  /// Where the messages wait, and the servers that fail.
  List<Widget> _state(BuildContext context, MailboxReply? st) {
    final l = context.l;
    return [
      if (_error case final e?) ErrorLine(e),
      if (st != null && st.enabled) ...[
        for (final s in st.servers)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(key: Key('mailbox-server-${mailboxHost(s)}'), children: [
              Icon(Icons.cloud_done_outlined, size: 16, color: XColors.ok),
              const SizedBox(width: 8),
              Expanded(child: Text(_onText(l, s), style: XText.body.copyWith(color: XColors.ok))),
            ]),
          ),
        for (final f in st.failing)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(key: Key('mailbox-failing-${f.code}'), crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(Icons.cloud_off_outlined, size: 16, color: XColors.warn),
              const SizedBox(width: 8),
              Expanded(child: Text(mailboxFailText(l, f), style: XText.body.copyWith(color: XColors.warn))),
            ]),
          ),
      ],
    ];
  }
}

/// The window's Settings → Network card. Off by default on a computer (D-162).
class MailboxCard extends StatefulWidget {
  const MailboxCard({super.key});

  @override
  State<MailboxCard> createState() => _MailboxCardState();
}

class _MailboxCardState extends State<MailboxCard> with _MailboxSwitchState {
  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final st = m.mailbox;
    return SectionCard(
      key: const Key('mailbox-card'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SettingRow(
          id: 'mailbox',
          title: l.mailboxTitle,
          help: l.mailboxAbout,
          control: _switch(const Key('mailbox-switch'), st?.enabled ?? false),
        ),
        ..._state(context, st),
      ]),
    );
  }
}

/// The phone's Settings row: the switch, one line on what the server keeps, and the state. On by itself on a phone
/// (D-162).
class PhoneMailboxSetting extends StatefulWidget {
  const PhoneMailboxSetting({super.key});

  @override
  State<PhoneMailboxSetting> createState() => _PhoneMailboxSettingState();
}

class _PhoneMailboxSettingState extends State<PhoneMailboxSetting> with _MailboxSwitchState {
  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    if (!m.mailboxSupported) return const SizedBox.shrink();
    final st = m.mailbox;
    // One row with its switch in a card; what the server keeps, and where the messages wait, under the card (iOS's
    // footnote, the owner 2026-12-01)
    return InsetGroup(
      footer: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        Text(l.phoneMailboxHint, key: const Key('phone-mailbox-hint')),
        // On, but no wakes yet (D-163): the person declined notifications, or the registration has not finished
        if ((st?.enabled ?? false) && st?.push?.state != 'on')
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(l.phoneMailboxNoWake, key: const Key('phone-mailbox-no-wake')),
          ),
        ..._state(context, st),
      ]),
      children: [
        InsetRow(
          icon: Icons.mark_email_unread_rounded,
          label: l.mailboxTitle,
          trailing: _switch(const Key('phone-mailbox-switch'), st?.enabled ?? false, adaptive: true),
        ),
      ],
    );
  }
}
