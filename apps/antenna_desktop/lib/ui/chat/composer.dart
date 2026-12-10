// SPDX-License-Identifier: AGPL-3.0-only
// Composer: text → `antenna send`, `/command` → a daemon action. Enter sends, Shift+Enter inserts a new line. The
// commands are offered only once the owner types "/" (reference v3: the field, the paperclip and Send, nothing else).
// Files (the paperclip, a drop, a pasted image) wait above the field as chips and leave only on Send: first the files,
// one `share_file` each in order, then the text as their caption (messengers show the caption under the media, and it
// never arrives without them: when a file is refused, it stays on its chip with the reason and the caption waits).
// A voice message or a video message (D-213) recorded on the phone is that same Send: the files and the text go
// first, the recording after.
// Paste: text always goes into the field (at the cursor, replacing the selection), also when the clipboard holds an
// image next to it (a cell from a spreadsheet, a selection from a word processor); an image alone becomes a chip. On
// the phone every attach (Photos, Camera, File, a pasted image) opens the send review instead (T-29,
// ui/send/send_review.dart), whose caption starts with the field's text and whose Send empties it. The iPhone's
// pictures, videos and files on the pasteboard come through the field's menu (Paste) and the keyboard as they are
// (T-35, ui/chat/paste_files.dart), the same way as in a group's and Note to Self's field.
// Text from dictation apps arrives through `PasteBridge`. Each chat has its own composer and draft (drafts.dart): the
// text, the files and the To and topic choices stay with the chat they were made in. Text longer than one message holds (64 KiB of UTF-8) goes
// as a `.txt` file in the same chat (long_text.dart): a quiet counter near the limit, and over it a line that says so
// and Send turned into "Send as a file", also right after a paste.
// In an agent's chat of an own computer (∞) a toggle next to Send makes the next message urgent: it interrupts what
// that agent is doing (CONTROL §33, experimental; state/urgent.dart). A long press on Send sends urgently too. The
// toggle belongs to one chat and recipient, and turns itself off after each send.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../host/outgoing_staging.dart';
import '../../host/paste.dart';
import '../../host/video_notes.dart';
import '../../host/voice_notes.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart' show ContactInfo;
import '../../state/app_model.dart' show AppModel;
import '../../state/circles.dart';
import '../../state/format.dart';
import '../../state/long_text.dart';
import '../../state/message_ops.dart';
import '../../state/messages.dart';
import '../../state/threads.dart';
import '../../state/trust.dart' show trustGlyph;
import '../../state/urgent.dart';
import '../../state/voice.dart';
import '../../theme/x_theme.dart';
import '../agents/agents_dialog.dart';
import '../app_scope.dart';
import '../approvals/approvals_view.dart';
import '../files/file_actions.dart';
import '../files/file_card.dart' show fileSizeLabel;
import '../pairing/pairing_dialogs.dart';
import '../phone/photo_strip.dart';
import '../security/owner_confirm.dart';
import '../widgets/self_level.dart';
import '../widgets/x_buttons.dart';
import 'address_line.dart';
import 'attach_sheet.dart';
import 'attachments.dart';
import 'message_marks.dart';
import 'message_menu.dart' show messageOpFailureText;
import 'paste_files.dart';
import 'slash_commands.dart';
import 'voice_recorder.dart';

/// The phone's input bar, as Signal's (the owner, 2026-12-01): + on the left (photos and videos; the camera and a
/// file once the app has them), the field, and on the right Send when there is something to send, otherwise the
/// camera and the microphone. Their buttons show only once a build provides them here, so the bar never offers what
/// does nothing.
abstract final class PhoneComposerExtras {
  /// Takes a photo or video with the camera into the open chat's composer.
  static Future<void> Function(BuildContext context)? camera;

  /// Voice messages (D-165 as built): the microphone records while held (`voice_recorder.dart`) into [VoiceFolder].
  static VoiceNotes? voice;

  /// Video messages (D-213): a tap on the microphone turns it into the camera, which records a circle while held.
  static VideoNotes? video;

  /// Picks any file for the open chat.
  static Future<void> Function(BuildContext context)? file;

  /// The recent photos at the top of "+" (D-219, the iPhone's embedded system picker), in every chat's "+".
  static PhotoStrip? photoStrip;
}

class Composer extends StatefulWidget {
  const Composer({super.key});

  @override
  State<Composer> createState() => _ComposerState();
}

class _ComposerState extends State<Composer> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  String? _hint;

  /// The chat this composer writes in (the chat view keys a composer per chat): its draft is kept as it is typed.
  String? _link;

  /// The model, kept for [dispose] (the chat is left: typing is off, D-231).
  AppModel? _model;
  ThreadKey _chat = ThreadKey.person;

  /// A Send is in progress (files are being shared): a second Enter does not start another.
  bool _sending = false;

  /// The message whose edit the field holds now (T-30), and the draft it put aside; the reply last focused for.
  String? _editingId;
  String _draftBeforeEdit = '';
  String? _quoteFocused;

  /// Completes when the files of the Send in progress have gone (or did not): a voice message waits for it.
  Completer<void>? _filesGoing;

  /// Voice and video messages go one after another, in the order they were finished.
  Future<void> _voiceQueue = Future.value();

  /// The field's text in bytes of UTF-8 (what one message is limited by).
  int _bytes = 0;

  /// "Urgent: interrupt now" is on for this chat and recipient (`<link>/<recipient>`); `null`: off.
  String? _urgentFor;

  /// The voice or video message being recorded in this chat, made with the bar.
  ComposerRecorder? _rec;
  final _slide = ValueNotifier<double>(0);

  /// "Hold to record" shows above the field after a tap alone on the microphone, until this timer ends it.
  Timer? _holdHintTimer;

  void _holdHint() {
    _holdHintTimer?.cancel();
    setState(() {});
    _holdHintTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _holdHintTimer = null);
    });
  }

  ComposerRecorder? _recorder() {
    final have = _rec;
    if (have != null) return have;
    final made = ComposerRecorder.forPhone(
        voiceNotes: PhoneComposerExtras.voice,
        videoNotes: PhoneComposerExtras.video,
        onVoice: _sendVoice,
        onVideo: _sendCircle,
        // D-223: the app's language after the chat's last one and the keyboard's (the phone keeps the chat's)
        listenIn: () => mounted ? Localizations.maybeLocaleOf(context)?.toLanguageTag() : null,
        chat: () => _link);
    made?.addListener(() => setState(() {}));
    return _rec = made;
  }

  /// "Text" on a locked voice message (D-223): its words go into the message field for editing; the audio is deleted.
  Future<void> _voiceToText() async {
    final text = await _rec?.voice?.toText();
    if (!mounted || text == null) return;
    final before = _text.text.trimRight();
    _text.text = before.isEmpty ? text : '$before $text';
    _text.selection = TextSelection.collapsed(offset: _text.text.length);
    _focus.requestFocus();
  }

  /// A finished voice message: it is the composer's Send (T-21), so the files and text waiting in the composer go
  /// first and the voice message after them, never instead of them.
  Future<void> _sendVoice(String path, VoiceTake take) {
    final next = _voiceQueue.then((_) => _submit(voice: (path, take)));
    _voiceQueue = next.then((_) {}, onError: (Object _) {});
    return next;
  }

  /// A finished video message: the same Send, after the files and the text (D-213).
  Future<void> _sendCircle(String path, int durationMs) {
    final next = _voiceQueue.then((_) => _submit(circle: (path, durationMs)));
    _voiceQueue = next.then((_) {}, onError: (Object _) {});
    return next;
  }

  Future<void> _finishVoice({bool withText = true}) async {
    await _rec?.send(withText: withText);
  }

  static String _urgentKey(String linkId, Recipient r) => '$linkId/${r.id}';

  @override
  void initState() {
    super.initState();
    // Text from dictation apps and Edit > Paste on macOS (the Runner catches what Flutter drops).
    PasteBridge.instance.attach();
    final m = AppScope.read(context);
    _model = m;
    _link = m.selected?.linkId;
    if (_link case final link?) {
      _chat = m.openThreadOf(link);
      _text.text = m.draftTextOf(link, _chat);
      _bytes = utf8Length(_text.text);
    }
    _text.addListener(() {
      setState(() {
        _hint = null;
        _bytes = utf8Length(_text.text);
      });
      if (_link case final link?) m.setDraftText(link, _chat, _text.text);
      // The contact sees "typing…" while the person writes (D-231); an edit of a sent message is not a new one
      if (_link case final link? when _editingId == null) m.composerTyping(link, _text.text);
    });
    _focus.onKeyEvent = (node, event) {
      if (event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.enter &&
          !HardwareKeyboard.instance.isShiftPressed) {
        unawaited(_submit());
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    };
  }

  @override
  void dispose() {
    if (_link case final link?) _model?.composerTypingDone(link, left: true);
    _text.dispose();
    _focus.dispose();
    _rec?.dispose();
    _slide.dispose();
    _holdHintTimer?.cancel();
    super.dispose();
  }

  /// Cmd+V / Ctrl+V with no text on the clipboard: an image becomes an attachment of the selected link. With text the
  /// field's own paste has already inserted it.
  Future<void> _pasteImage() async {
    final m = AppScope.read(context);
    final link = m.selected?.linkId;
    if (link == null || await Clipboard.hasStrings()) return;
    // The iPhone: the pasteboard's pictures, videos and files as they are (T-35), to the send review
    if (m.phone && ClipboardFiles.instance != null) {
      final paths = await ClipboardFiles.instance!.read();
      if (paths.isNotEmpty) await _pastedFiles(paths);
      return;
    }
    final bytes = await ClipboardImages.instance.read();
    if (bytes == null || bytes.isEmpty || !mounted) return;
    // Two pastes within a second get different names: the contact sees two files.
    final names = {for (final a in m.stagedOf(link)) a.name};
    final first = stagedImageName(DateTime.now());
    var name = first;
    for (var i = 2; names.contains(name); i++) {
      name = first.replaceFirst(RegExp(r'\.png$'), '-$i.png');
    }
    final s = OutgoingStaging.instance?.stageBytes(bytes, name);
    if (s == null) {
      setState(() => _hint = context.l.composerPasteFailed);
      return;
    }
    // The phone: the send review, as every way of attaching there (T-29); a computer: a chip
    if (m.phone) {
      await attachAll(context, link, [s.path]);
      return;
    }
    m.stageAttachment(link, s);
  }

  /// Pictures and files pasted on the phone (T-35: the edit menu's Paste, the keyboard's): the send review of this
  /// chat, as every attach; a computer stages them as chips.
  Future<void> _pastedFiles(List<String> paths) async {
    final link = AppScope.read(context).selected?.linkId;
    if (link == null || !mounted) {
      for (final p in paths) {
        OutgoingStaging.instance?.release(p);
      }
      return;
    }
    await attachAll(context, link, paths);
  }

  /// The send review took the field's text as its caption, or gave back a caption that could not go yet (T-29): the
  /// field follows its draft. Typing keeps the two equal, so they differ only after such a change.
  void _followDraft(AppModel m) {
    final link = _link;
    if (link == null || m.draftTextOf(link, _chat) == _text.text) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final draft = m.draftTextOf(link, _chat);
      if (draft != _text.text) {
        _text.value = TextEditingValue(text: draft, selection: TextSelection.collapsed(offset: draft.length));
      }
    });
  }

  /// What the composer offers for urgent in the open chat (and for whom).
  (UrgentOffer, Recipient?) _offer() {
    final m = AppScope.read(context);
    final c = m.selected;
    if (c == null) return (UrgentOffer.hidden, null);
    final r = m.recipientOf(c.linkId);
    return (urgentOffer(c, r, daemonProto: m.daemonProto), r);
  }

  /// A reply or an edit just started in this chat (T-30): the field gets the focus, and an edit's words (the draft is
  /// put aside and comes back when the edit ends).
  void _followActions(AppModel m, MsgChat chat) {
    final edit = m.editOf(chat);
    if (edit?.id != _editingId) {
      final starting = edit != null;
      final ending = _editingId != null;
      _editingId = edit?.id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (starting) {
          if (!ending) _draftBeforeEdit = _text.text;
          _text.text = edit.text;
          _text.selection = TextSelection.collapsed(offset: _text.text.length);
          _focus.requestFocus();
        } else if (_text.text == edit?.text || ending) {
          _text.text = _draftBeforeEdit;
          _draftBeforeEdit = '';
        }
      });
    }
    final q = m.quoteOf(chat)?.target.id;
    if (q != null && q != _quoteFocused) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    }
    _quoteFocused = q;
  }

  /// [_sending] on or off; off also lets a voice message that waits for the files go.
  void _setSending(bool on) {
    if (mounted) setState(() => _sending = on);
    if (on) {
      _filesGoing ??= Completer<void>();
    } else {
      _filesGoing?.complete();
      _filesGoing = null;
    }
  }

  /// The one Send of everything the composer holds (T-21: an attached screenshot stayed behind when a voice message
  /// was sent): the files in their order, then the typed text as their caption, then the finished voice message
  /// [voice]. Send, Enter and the microphone all come here. A refused file keeps its chip with the reason (and the
  /// caption waits with it); the voice message still goes, after the files, as the other files do.
  /// [urgent]: a long press on Send. Otherwise the toggle decides, when it is on for this chat and recipient.
  Future<void> _submit({bool urgent = false, (String, VoiceTake)? voice, (String, int)? circle}) async {
    final m = AppScope.read(context);
    if (voice == null && circle == null) {
      if (_sending) return;
    } else {
      // The files of an earlier Send are still going: this voice message goes after them
      for (var going = _filesGoing; going != null; going = _filesGoing) {
        await going.future;
      }
    }
    if (mounted) await _sendComposed(urgent: urgent);
    if (voice case (final path, final take)) {
      final link = _link;
      if (link == null) {
        VoiceFolder.instance?.discard(path);
        return;
      }
      await m.sendVoice(link, path,
          durationMs: take.durationMs, waveform: waveformOf(take.levels), transcript: take.transcript);
    }
    if (circle case (final path, final ms)) {
      final link = _link;
      if (link == null) {
        VoiceFolder.instance?.discard(path);
        return;
      }
      await m.sendVideoNote(link, path, durationMs: ms);
    }
  }

  /// The files and the text of the composer (a `/command` runs instead).
  Future<void> _sendComposed({bool urgent = false}) async {
    if (_sending) return;
    final raw = _text.text;
    final m = AppScope.read(context);
    final link = m.selected?.linkId;
    final command = raw.trim().startsWith('/') && !raw.trim().startsWith('//');
    if (link != null && !command && m.stagedOf(link).isNotEmpty) {
      // The files first; the caption only when all of them went (a refused one keeps its chip and the caption).
      _setSending(true);
      final bool sent;
      try {
        sent = await m.sendStaged(link);
      } finally {
        _setSending(false);
      }
      if (!mounted) return;
      // Another chat was opened while the files went: the caption is not theirs, it stays in this chat's draft.
      if (!sent || m.selected?.linkId != link || m.openThreadOf(link) != _chat) return;
    }
    if (raw.trim().isEmpty) return;
    final l = context.l;
    if (link != null && textTooLong(raw)) {
      // Longer than one message holds: a text file in this chat, with this chat's address. A refused file keeps its
      // chip with the reason, as any file in the composer.
      if (_text.text == raw) _text.clear();
      _setSending(true);
      final TextFileResult r;
      try {
        r = await m.sendTextAsFile(link, raw);
      } finally {
        _setSending(false);
      }
      if (!mounted) return;
      if (r == TextFileResult.notWritten) {
        if (_text.text.isEmpty) _text.text = raw;
        setState(() => _hint = l.composerTextFileFailed);
      }
      return;
    }
    final slash = parseSlash(raw);
    if (slash == null) {
      if (command) {
        setState(() => _hint = l.composerNoSuchCommand);
        return;
      }
      // An own text being edited (T-30): the new words replace it, nothing new is sent
      if (link != null) {
        final chat = MsgChat.link(link);
        final edit = m.editOf(chat);
        if (edit != null) {
          _text.text = _draftBeforeEdit;
          _editingId = null;
          try {
            await m.editMessage(edit, raw.trim());
          } on MessageOpException catch (e) {
            if (mounted) setState(() => _hint = messageOpFailureText(l, e.reason));
          }
          return;
        }
      }
      // Typed while the files were being sent: kept for the next Send.
      if (_text.text == raw) _text.clear();
      final (offer, to) = _offer();
      final asUrgent = offer == UrgentOffer.available &&
          to != null &&
          (urgent || _urgentFor == _urgentKey(link ?? '', to));
      // Urgent is for this one message.
      if (_urgentFor != null) setState(() => _urgentFor = null);
      final contact = m.selected?.label ?? '';
      // The reply being written goes with the text (T-30), and the quote bar closes
      final quote = link == null ? null : m.quoteOf(MsgChat.link(link));
      if (link != null && quote != null) m.cancelReply(MsgChat.link(link));
      final r = await m.send(raw.trim().startsWith('//') ? raw.trim().substring(1) : raw,
          urgent: asUrgent, replyTo: quote == null ? null : localQuote(l, quote));
      // Their Antenna could not take the flag: the message went, as a normal one.
      if (asUrgent && r?.urgent == false && mounted) setState(() => _hint = l.composerUrgentFellBack(contact));
      return;
    }
    if (slash.error != null) {
      setState(() => _hint = '${slash.command.name}: ${slash.errorText(l)}');
      return;
    }
    _text.clear();
    switch (slash.command.kind) {
      case SlashKind.invite:
        await showInviteDialog(context, trust: slash.trust, ttl: slash.ttl, label: slash.label);
      case SlashKind.join:
        await showJoinDialog(context, link: slash.link);
      case SlashKind.trust:
        final c = m.selected;
        if (c == null) return;
        // Level 5 is for the owner's own computers: accept that first, then the password, as in the picker.
        if (slash.trust == 5 && c.trust != 5 && !await confirmSelfLevel(context)) return;
        if (!mounted) return;
        final (done, err) = await confirmOwner(
          context,
          action: l.trustChangeAction(c.label, trustGlyph(c.trust), trustGlyph(slash.trust!)),
          cli: 'antenna trust ${c.label} ${slash.trust}',
          run: (auth) => m.setTrust(c.linkId, slash.trust!, auth),
        );
        if (!done && err == null) return;
        m.addLocalNote(err == null
            ? l.composerNoteTrust(c.label, slash.trust!, m.selected?.netMode ?? '—')
            : 'antenna trust → ${describeError(l, err)}');
      case SlashKind.agent:
        await showAgentsDialog(context);
      case SlashKind.approvals:
        await m.refreshApprovals();
        if (mounted) await showApprovalsDialog(context);
      case SlashKind.pairings:
        await m.refreshPairings();
        final p = m.pendingInvites;
        m.addLocalNote(p.isEmpty
            ? l.composerNoteNoInvites
            : 'antenna pairing → ${p.map((i) => '${i.label ?? i.id}: ${i.phase}').join(' · ')}');
      case SlashKind.log:
        final c = m.selected;
        if (c == null) return;
        try {
          final log = await m.daemon.log(c.linkId, limit: 10);
          m.addLocalNote(log.isEmpty
              ? l.composerNoteLogEmpty(c.label)
              : 'antenna log ${c.label} → ${log.map((r) => '${hhmm(DateTime.fromMillisecondsSinceEpoch(r.ts))} ${r.actor} '
                  '${r.action}: ${r.decision}').join(' · ')}');
        } on Object catch (e) {
          m.addLocalNote('antenna log → ${describeError(l, e)}');
        }
      case SlashKind.contacts:
        await m.refreshContacts();
        m.addLocalNote(l.composerNoteContacts(m.contacts.length));
      case SlashKind.status:
        final st = await m.refreshStatus();
        if (st != null) {
          m.addLocalNote('antenna status → ${st.daemon} · ${l.gateFooterProtocol(st.protocol)} · ${m.hello?.proto ?? ''} · '
              '${st.state.name} · relay ${st.relay} · ${st.links == null ? l.composerContactsUnknown : l.navContactsCount(st.links!)}');
        }
      case SlashKind.lock:
        await m.lock();
    }
    _focus.requestFocus();
  }

  Widget _sendButton(String? tooltip) => IconButton(
        key: const Key('send'),
        tooltip: tooltip,
        onPressed: _submit,
        style: XButtons.primary().copyWith(
          shape: const WidgetStatePropertyAll(CircleBorder()),
          minimumSize: const WidgetStatePropertyAll(Size(40, 40)),
          padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        ),
        icon: Icon(Icons.arrow_upward_rounded, size: 20, color: XColors.onAccent),
      );

  /// The phone's + (attach_sheet.dart): the recent photos, All photos, the camera and a file; the library at once while
  /// it is the only choice. What is picked goes into this chat's send review.
  Future<void> _plus() {
    final link = AppScope.read(context).selected?.linkId;
    final camera = PhoneComposerExtras.camera;
    final file = PhoneComposerExtras.file;
    return showAttachSheet(
      context,
      allPhotos: () => pickAndAttach(context),
      attachPicked: (paths) async {
        if (link != null && mounted) await attachAll(context, link, paths);
      },
      camera: camera == null ? null : () => camera(context),
      file: file == null ? null : () => file(context),
    );
  }

  void _insert(SlashCommand c) {
    _text.text = '${c.name} ';
    _text.selection = TextSelection.collapsed(offset: _text.text.length);
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final suggestions = SlashCommand.matching(_text.text.contains(' ') ? '' : _text.text);
    final m = AppScope.of(context);
    _followDraft(m);
    final contact = m.selected;
    final to = contact == null ? null : m.recipientOf(contact.linkId);
    final offer =
        contact == null || to == null ? UrgentOffer.hidden : urgentOffer(contact, to, daemonProto: m.daemonProto);
    final urgentOn = offer == UrgentOffer.available && _urgentFor == _urgentKey(contact!.linkId, to!);
    final l = context.l;
    final over = _bytes > maxMessageBytes;
    final limit = fileSizeLabel(maxMessageBytes);
    // A person on the phone: "Message" and no topic button (topics keep an agent's task apart). Commands still work
    // when typed; a contact with agents, and every computer, keep the hint about them and the "#".
    final plain = m.phone && contact != null && isPersonOnly(contact);
    // The phone's bar: Send only when there is something to send; otherwise the camera and the microphone
    final nothing = _text.text.trim().isEmpty && (contact == null || m.stagedOf(contact.linkId).isEmpty);
    final camera = PhoneComposerExtras.camera;
    final rec = m.phone && contact != null ? _recorder() : null;
    final quiet = m.phone && nothing && !over;
    if (contact != null) _followActions(m, MsgChat.link(contact.linkId));
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 4, 24, 16),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (suggestions.isNotEmpty) _Suggestions(suggestions, onPick: _insert),
        if (_hint != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8, left: 4),
            child: Text(_hint!, style: XText.meta.copyWith(color: XColors.warn)),
          ),
        if (_bytes >= messageCounterFrom)
          Padding(
            padding: const EdgeInsets.only(bottom: 8, left: 4, right: 4),
            child: Row(children: [
              if (over)
                Expanded(
                  child: Text(l.composerTooLongHint(limit),
                      key: const Key('composer-too-long'), style: XText.meta.copyWith(color: XColors.textDim)),
                )
              else
                const Spacer(),
              const SizedBox(width: 8),
              Text(l.composerTextCounter(fileSizeLabel(_bytes), limit),
                  key: const Key('composer-counter'),
                  style: XText.meta.copyWith(color: over ? XColors.warn : XColors.textMute)),
            ]),
          ),
        if (contact != null) ComposerActionBar(chat: MsgChat.link(contact.linkId)),
        if (contact != null) StagedAttachments(contact),
        if (contact != null) AddressLine(contact),
        if (urgentOn) _UrgentLine(agent: to.agent!),
        if (rec != null && rec.isVideo && rec.phase != VoicePhase.idle) CircleRecordPreview(rec: rec.video!),
        if (rec != null && !rec.isVideo && rec.phase != VoicePhase.idle) VoiceWordsStrip(rec: rec.voice!),
        if (rec?.phase == VoicePhase.holding) const VoiceLockHint(),
        if (_holdHintTimer != null && rec?.phase != VoicePhase.holding) VoiceHoldHint(rec: rec),
        AnimatedBuilder(
          animation: _focus,
          builder: (context, child) => AnimatedContainer(
            duration: XMotion.fast,
            decoration: BoxDecoration(
              color: XColors.bg2,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(
                  color: urgentOn ? XColors.danger : (_focus.hasFocus ? XColors.accentLine : XColors.line),
                  width: _focus.hasFocus || urgentOn ? 1.5 : 1),
            ),
            child: child,
          ),
          child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
            // A recording fills the bar; the microphone keeps its place (and its element: the finger is on it)
            if (rec != null && rec.phase != VoicePhase.idle) ...[
              Expanded(
                  child: SizedBox(
                      height: 48,
                      child: RecordStrip(rec: rec, slide: _slide, onText: () => unawaited(_voiceToText())))),
              if (rec.phase == VoicePhase.holding)
                VoiceMicButton(key: const Key('composer-mic'), rec: rec, slide: _slide, onHint: _holdHint)
              else
                VoiceSendButton(
                    video: rec.isVideo,
                    onPressed: () => unawaited(_finishVoice()),
                    onSendWithoutText: !rec.isVideo && rec.voice!.listening
                        ? () => unawaited(_finishVoice(withText: false))
                        : null),
            ] else ...[
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: m.phone
                  ? IconButton(
                      key: const Key('attach'),
                      tooltip: context.l.composerAttach,
                      onPressed: () => unawaited(_plus()),
                      icon: Icon(Icons.add_rounded, size: 26, color: XColors.textDim),
                    )
                  : IconButton(
                      key: const Key('attach'),
                      tooltip: context.l.composerAttach,
                      onPressed: () => pickAndAttach(context),
                      icon: Icon(Icons.attach_file_rounded, size: 20, color: XColors.textDim),
                    ),
            ),
            if (contact != null && !plain) TopicPicker(contact),
            Expanded(
              child: PasteFilesScope(
                onFiles: _pastedFiles,
                child: Actions(
                  actions: {PasteTextIntent: _PasteAction(_pasteImage)},
                  child: TextField(
                    key: const Key('composer'),
                    controller: _text,
                    focusNode: _focus,
                    contextMenuBuilder: (context, field) => filePasteMenu(context, field, onFiles: _pastedFiles),
                    minLines: 1,
                    maxLines: 6,
                    style: XText.body,
                    decoration: InputDecoration(
                      hintText: plain ? l.pendingComposerHint : l.composerHint,
                      filled: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 12),
                    ),
                  ),
                ),
              ),
            ),
            if (offer != UrgentOffer.hidden && !over)
              _UrgentToggle(
                offer: offer,
                on: urgentOn,
                agent: to!.agent!,
                contact: contact!.label,
                onChanged: (v) => setState(() => _urgentFor = v ? _urgentKey(contact.linkId, to) : null),
              ),
            // A photo waiting in the composer and no text: the microphone stays beside Send, so a voice message can be
            // recorded while the photo waits (owner, 2026-12-01, as WhatsApp and Telegram)
            if (!quiet && !over && rec != null && _text.text.trim().isEmpty)
              VoiceMicButton(key: const Key('composer-mic'), rec: rec, slide: _slide, onHint: _holdHint),
            if (quiet) ...[
              if (camera != null)
                IconButton(
                  key: const Key('composer-camera'),
                  tooltip: l.composerCamera,
                  onPressed: () => unawaited(camera(context)),
                  icon: Icon(Icons.photo_camera_outlined, size: 24, color: XColors.textDim),
                ),
              if (rec != null)
                VoiceMicButton(key: const Key('composer-mic'), rec: rec, slide: _slide, onHint: _holdHint),
              const SizedBox(width: 4),
            ] else if (over)
              Padding(
                padding: const EdgeInsets.all(4),
                child: FilledButton.icon(
                  key: const Key('send-as-file'),
                  onPressed: _sending ? null : _submit,
                  icon: const Icon(Icons.description_outlined, size: 18),
                  label: Text(l.composerSendAsFile),
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.all(4),
                child: offer == UrgentOffer.available
                    // A long press sends urgently where urgent is offered (CONTROL §33): the press is Send's, so the
                    // tooltip shows on hover only.
                    ? Tooltip(
                        message: context.l.composerSendOrUrgent,
                        triggerMode: TooltipTriggerMode.manual,
                        child: GestureDetector(
                          onLongPress: () => unawaited(_submit(urgent: true)),
                          child: _sendButton(null),
                        ),
                      )
                    : _sendButton(context.l.composerSend),
              ),
            ],
          ]),
        ),
      ]),
    );
  }
}

/// The contact is a person with no agents that the daemon reported (no `peer_kind` of an agent, no agents listed).
bool isPersonOnly(ContactInfo c) => c.agents.isEmpty && c.peerKind != 'agent' && c.peerKind != 'mixed';

/// "Urgent: interrupt now" next to Send: off, on (red), or shown but off when the contact's Antenna is older.
class _UrgentToggle extends StatelessWidget {
  const _UrgentToggle(
      {required this.offer, required this.on, required this.agent, required this.contact, required this.onChanged});
  final UrgentOffer offer;
  final bool on;
  final String agent;
  final String contact;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final older = offer == UrgentOffer.olderPeer;
    final base = XButtons.icon();
    return IconButton(
      key: const Key('composer-urgent'),
      tooltip: older
          ? '${l.composerUrgent}\n${l.composerUrgentOlder(contact)}'
          : '${l.composerUrgent} · ${l.experimentalTag}\n'
              '${on ? l.composerUrgentOnTip(agent) : l.composerUrgentTip(agent)}',
      isSelected: on,
      onPressed: older ? null : () => onChanged(!on),
      style: on
          ? base.copyWith(
              backgroundColor: WidgetStatePropertyAll(XColors.dangerHover),
              foregroundColor: WidgetStatePropertyAll(XColors.danger),
              side: WidgetStatePropertyAll(BorderSide(color: XColors.danger.withValues(alpha: 0.45))),
            )
          : base,
      icon: Icon(on ? Icons.bolt_rounded : Icons.bolt_outlined, size: 20),
    );
  }
}

/// Above the field while urgent is on: what Send will do.
class _UrgentLine extends StatelessWidget {
  const _UrgentLine({required this.agent});
  final String agent;

  @override
  Widget build(BuildContext context) => Padding(
        key: const Key('composer-urgent-on'),
        padding: const EdgeInsets.only(bottom: 8, left: 4),
        child: Row(children: [
          Icon(Icons.bolt_rounded, size: 14, color: XColors.danger),
          const SizedBox(width: 4),
          Flexible(child: Text(context.l.composerUrgentOn(agent), style: XText.meta.copyWith(color: XColors.danger))),
        ]),
      );
}

/// Paste in the composer: the field's own paste first (text at the cursor, replacing the selection; nothing without
/// text), then [onImage], which attaches an image only when the clipboard has no text.
class _PasteAction extends ContextAction<PasteTextIntent> {
  _PasteAction(this.onImage);
  final Future<void> Function() onImage;

  @override
  Object? invoke(PasteTextIntent intent, [BuildContext? context]) {
    callingAction?.invoke(intent);
    unawaited(onImage());
    return null;
  }
}

class _Suggestions extends StatelessWidget {
  const _Suggestions(this.items, {required this.onPick});
  final List<SlashCommand> items;
  final ValueChanged<SlashCommand> onPick;

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(vertical: 8),
        decoration: xPanel(fill: XColors.bg1, border: XColors.line, radius: XRadius.l, glow: 1),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (final c in items)
            InkWell(
              onTap: () => onPick(c),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Row(children: [
                  SizedBox(
                    width: 92,
                    child: Text(c.name, style: XText.monoStrong.copyWith(color: XColors.accent)),
                  ),
                  Expanded(
                    child: Text.rich(TextSpan(children: [
                      TextSpan(text: c.help(context.l), style: XText.body.copyWith(fontSize: 12)),
                      if (c.args(context.l).isNotEmpty) TextSpan(text: '   ${c.args(context.l)}', style: XText.monoSmall),
                    ])),
                  ),
                  Text(c.cli, style: XText.monoSmall),
                ]),
              ),
            ),
        ]),
      );
}
