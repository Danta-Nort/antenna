// SPDX-License-Identifier: AGPL-3.0-only
// The one gate every request to the core passes (D-164, T-13). On a phone the core closes under the app: it parks when
// the app goes to the background and opens again when it comes back, which takes up to the extension's wait (35 s);
// or it comes back locked and the owner opens it with Face ID or the PIN. A request made meanwhile would meet `locked`
// and the person would see an action fail in the first second after the app came back. So every request waits here
// until the core can take it, then goes; a `locked` answer under it (the core parked again) waits and goes again. The
// gate is the app's view of the daemon, not a wrapper per action, so a new action cannot forget it: a new method of
// [XDaemon] does not compile here until it is routed, and a new command waits unless it is named in
// [coreFreeCommands] or [coreNodeCommands]. A computer's core never closes ([CoreDoor.coreCloses]): nothing waits.
//
// What may not wait is what the way in needs (status, the PIN's state, unlock, login, the owner key's challenge) and
// the core's own lock: they would wait for themselves. They mirror the core's list of commands that need no owner
// session (`Request::allowed_without_session`, Q-14b), without the commands that carry a password, which still need
// the node open. A call's own steps need the node but not the owner: a calls-only session takes them while the app's
// gate stays up (`Request::call_session_allows`, D-217). A wait has a bound ([CoreDoor.coreOpens]): a core that does
// not open fails the request with `locked`, as any request to a closed core does.

import 'dart:async';
import 'dart:typed_data';

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

/// What a request needs of the core before it goes.
enum CoreNeed {
  /// Nothing: it goes at once, open core or not.
  nothing,

  /// The node open (not parked), with or without the owner: a call's own steps.
  node,

  /// The node open and the owner in: everything the person does.
  owner,
}

/// Commands that never wait: the way in, the lock, and the app's own subscription, which it opens only once the core
/// is open and whose `locked` end is how it learns of a lock.
const coreFreeCommands = {
  'status',
  'init',
  'unlock',
  'lock',
  'login',
  'logout',
  'pin_status',
  'owner_challenge',
  'owner_key_remove',
  'call_session',
  'subscribe',
  'agent_watch',
  'agent_terminal',
};

/// Commands that wait for the node but not for the owner: what a calls-only session may do (CONTROL §50, D-217).
const coreNodeCommands = {
  'calls',
  'call_servers',
  'call_answer',
  'call_ice',
  'call_renegotiate',
  'call_hangup',
};

/// What request [cmd] needs of the core: anything not named above waits for the owner.
CoreNeed coreNeedOf(String cmd) => coreFreeCommands.contains(cmd)
    ? CoreNeed.nothing
    : coreNodeCommands.contains(cmd)
        ? CoreNeed.node
        : CoreNeed.owner;

/// The app's side of the gate: whether the core is open now, and the wait until it is.
abstract interface class CoreDoor {
  /// The core can close under the app (a phone's parks, D-164). `false`: every request goes at once.
  bool get coreCloses;

  /// A request that needs [need] can go now.
  bool coreOpenFor(CoreNeed need);

  /// Completes with `true` once [coreOpenFor] holds, or with `false` when the core stayed closed for the door's bound.
  Future<bool> coreOpens(CoreNeed need);

  /// A request met `locked` while the door said open: the app learns of the lock (a parked core's is not the owner's).
  void coreMetLock(XControlException e);
}

/// [inner] behind the gate: every request waits for the core as [door] says.
final class CoreGate implements XDaemon {
  CoreGate(this.inner, this.door);

  /// The daemon client the requests go to.
  final XDaemon inner;
  final CoreDoor door;

  /// How long a request waits between two tries when the core answered `locked` although it looked open.
  static const lockedRetry = Duration(milliseconds: 500);

  /// The most tries of one request that meet `locked` while the core looks open (about 10 s): then the error is the
  /// caller's, as any other.
  static const lockedTries = 20;

  /// A request the core did not open for within the door's bound.
  static const notOpen = XControlException(XErrorCode.locked, 'the core did not open in time');

  /// Runs [send], the request [cmd], once the core can take it. [again]: a `locked` answer makes it wait and go again
  /// (not for a request with a proof: the proof signs one request).
  Future<T> _run<T>(String cmd, Future<T> Function() send, {bool again = true}) {
    final need = coreNeedOf(cmd);
    if (need == CoreNeed.nothing || !door.coreCloses) return send();
    return _waiting(need, send, again ? lockedTries : 1);
  }

  Future<T> _waiting<T>(CoreNeed need, Future<T> Function() send, int tries) async {
    for (var tried = 1;; tried++) {
      if (!door.coreOpenFor(need) && !await door.coreOpens(need)) throw notOpen;
      try {
        return await send();
      } on XControlException catch (e) {
        if (e.code != XErrorCode.locked || tried >= tries) rethrow;
        door.coreMetLock(e);
        await Future<void>.delayed(lockedRetry);
      }
    }
  }

  /// The dialog [cmd], opened once the core can take it.
  XDialog _open(String cmd, XDialog Function() start) {
    final need = coreNeedOf(cmd);
    if (need == CoreNeed.nothing || !door.coreCloses || door.coreOpenFor(need)) return start();
    return _WaitingDialog(door.coreOpens(need), start);
  }

  @override
  String get socketPath => inner.socketPath;

  @override
  String? get sessionToken => inner.sessionToken;

  @override
  set sessionToken(String? token) => inner.sessionToken = token;

  /// The connection's greeting: no request, it never waits.
  @override
  Future<HelloOk> hello() => inner.hello();

  @override
  Future<Reply> call(XRequest request) => _run(request.cmd, () => inner.call(request));

  @override
  XDialog open(XRequest request) => _open(request.cmd, () => inner.open(request));

  @override
  Future<Reply> callWithProof(XRequest request, ProofSource prove) =>
      _run(request.cmd, () => inner.callWithProof(request, prove), again: false);

  @override
  XDialog openWithProof(XRequest request, ProofSource prove) =>
      _open(request.cmd, () => inner.openWithProof(request, prove));

  @override
  Future<StatusReply> status() => _run('status', inner.status);

  @override
  Future<DaemonState> init(String password) => _run('init', () => inner.init(password));

  @override
  Future<DaemonState> unlock(String password) => _run('unlock', () => inner.unlock(password));

  @override
  Future<DaemonState> lock() => _run('lock', inner.lock);

  @override
  Future<List<ContactInfo>> contacts() => _run('contacts', inner.contacts);

  @override
  Future<SentReply> send(String contact, String text,
          {Duration wait = const Duration(seconds: 2),
          MessageAddress? address,
          String? approvalId,
          bool urgent = false,
          String? replyTo}) =>
      _run(
          'send',
          () => inner.send(contact, text,
              wait: wait, address: address, approvalId: approvalId, urgent: urgent, replyTo: replyTo));

  @override
  Future<List<InboxMessage>> inbox({bool wait = false, Duration? timeout}) =>
      _run('inbox', () => inner.inbox(wait: wait, timeout: timeout));

  @override
  Future<HistoryReply> history(String contact, {int? before, int? limit, ChatRef? chat}) =>
      _run('history', () => inner.history(contact, before: before, limit: limit, chat: chat));

  @override
  XDialog subscribe() => _open('subscribe', inner.subscribe);

  @override
  Future<ContactInfo> trust(String contact, int level, String password) =>
      _run('trust', () => inner.trust(contact, level, password));

  @override
  Future<List<InviteInfo>> pairings({String? password}) => _run('pairings', () => inner.pairings(password: password));

  @override
  Future<LinkedReply> pairingConfirm(String id, String password, {String? code}) =>
      _run('pairing_confirm', () => inner.pairingConfirm(id, password, code: code));

  @override
  Future<List<InviteInfo>> pairingCancel(String id, String password) =>
      _run('pairing_cancel', () => inner.pairingCancel(id, password));

  @override
  Future<ApprovalsReply> approvals({bool all = false}) => _run('approvals', () => inner.approvals(all: all));

  @override
  Future<ApprovalInfo> approve(String id, String password) => _run('approve', () => inner.approve(id, password));

  @override
  Future<ApprovalInfo> deny(String id, {bool hour = false, String? password}) =>
      _run('deny', () => inner.deny(id, hour: hour, password: password));

  @override
  XDialog login(String password) => _open('login', () => inner.login(password));

  @override
  XDialog callSession({String? preview}) => _open('call_session', () => inner.callSession(preview: preview));

  @override
  Future<void> logout() => _run('logout', inner.logout);

  @override
  Future<ContactInfo> markRead(String contact, int upToSeq, {List<String>? ids, ChatRef? chat, bool seen = false}) =>
      _run('mark_read', () => inner.markRead(contact, upToSeq, ids: ids, chat: chat, seen: seen));

  @override
  Future<List<ApprovalResult>> approveMany(List<ApproveItem> items, String password) =>
      _run('approve_many', () => inner.approveMany(items, password));

  @override
  Future<List<ApprovalResult>> denyMany(List<String> ids, {bool hour = false}) =>
      _run('deny_many', () => inner.denyMany(ids, hour: hour));

  @override
  Future<List<AgentInfo>> agentSet(String name, {required bool everyone, String? password}) =>
      _run('agent_set', () => inner.agentSet(name, everyone: everyone, password: password));

  @override
  Future<TopicsReply> topics(String contact) => _run('topics', () => inner.topics(contact));

  @override
  Future<List<ChatInfo>> chats({String? contact}) => _run('chats', () => inner.chats(contact: contact));

  @override
  Future<ChatInfo> chatSet(String contact, {String? agent, String? name, String? notify, bool? archived}) =>
      _run('chat_set', () => inner.chatSet(contact, agent: agent, name: name, notify: notify, archived: archived));

  @override
  Future<List<EscalationInfo>> escalations({bool all = false}) =>
      _run('escalations', () => inner.escalations(all: all));

  @override
  Future<EscalationInfo> escalationAnswer(String id, {String? answer, bool dismiss = false}) =>
      _run('escalation_answer', () => inner.escalationAnswer(id, answer: answer, dismiss: dismiss));

  @override
  Future<List<AgentInfo>> agentEscalate(String name, String password, {String? to}) =>
      _run('agent_escalate', () => inner.agentEscalate(name, password, to: to));

  @override
  Future<List<PictureEntry>> pictures() => _run('pictures', inner.pictures);

  @override
  Future<List<PictureEntry>> pictureSet({String? agent, String? drawn, String? photo, bool remove = false}) =>
      _run('picture_set', () => inner.pictureSet(agent: agent, drawn: drawn, photo: photo, remove: remove));

  @override
  Future<PicturePhotoReply> picturePhoto(String id) => _run('picture_photo', () => inner.picturePhoto(id));

  @override
  Future<HistoryStatusReply> historyStatus(String contact) =>
      _run('history_status', () => inner.historyStatus(contact));

  @override
  Future<HistoryStatusReply> verify(String contact, {bool accept = false, bool repair = false, String? password}) =>
      _run('verify', () => inner.verify(contact, accept: accept, repair: repair, password: password));

  @override
  Future<RevokedReply> revoke(String contact, String password, {bool deleteHistory = false}) =>
      _run('revoke', () => inner.revoke(contact, password, deleteHistory: deleteHistory));

  @override
  Future<ContactInfo> rename(String contact, String label) => _run('rename', () => inner.rename(contact, label));

  @override
  Future<RekeyReply> rekey(String contact, String password, {String? code}) =>
      _run('rekey', () => inner.rekey(contact, password, code: code));

  @override
  Future<AgentAddedReply> agentAdd(String name,
          {required int localLevel,
          required String password,
          List<String>? links,
          bool tokenFile = false,
          bool? everyone}) =>
      _run(
          'agent_add',
          () => inner.agentAdd(name,
              localLevel: localLevel, password: password, links: links, tokenFile: tokenFile, everyone: everyone));

  @override
  Future<AgentAddedReply> agentToken(String name, String password, {bool tokenFile = false}) =>
      _run('agent_token', () => inner.agentToken(name, password, tokenFile: tokenFile));

  @override
  Future<void> agentTasks(String name, String password, {List<String>? contacts}) =>
      _run('agent_tasks', () => inner.agentTasks(name, password, contacts: contacts));

  @override
  Future<List<AgentInfo>> agents() => _run('agent_list', inner.agents);

  @override
  Future<void> agentRemove(String name, String password) =>
      _run('agent_remove', () => inner.agentRemove(name, password));

  @override
  Future<List<ReceiptInfo>> log(String contact, {int? limit}) => _run('log', () => inner.log(contact, limit: limit));

  @override
  Future<FileInfo> shareFile(String contact, String path,
          {String? name, String? approvalId, String? to, String? toAgent}) =>
      _run('share_file',
          () => inner.shareFile(contact, path, name: name, approvalId: approvalId, to: to, toAgent: toAgent));

  @override
  Future<List<FileInfo>> filesPending({String? contact, bool all = false}) =>
      _run('files_pending', () => inner.filesPending(contact: contact, all: all));

  @override
  Future<FilePreviewReply> filePreview(String id) => _run('file_preview', () => inner.filePreview(id));

  @override
  Future<bool> fileMedia(
          {required String id,
          required int width,
          required int height,
          int? durationMs,
          Uint8List? posterJpeg,
          List<int>? waveform}) =>
      _run(
          'file_media',
          () => inner.fileMedia(
              id: id,
              width: width,
              height: height,
              durationMs: durationMs,
              posterJpeg: posterJpeg,
              waveform: waveform));

  @override
  Future<FileMediaReply> fileMediaWith(
          {required String id,
          required int width,
          required int height,
          int? durationMs,
          List<int>? waveform,
          FileTranscript? transcript}) =>
      _run(
          'file_media',
          () => inner.fileMediaWith(
              id: id, width: width, height: height, durationMs: durationMs, waveform: waveform, transcript: transcript));

  @override
  Future<Uint8List> filePoster(String id) => _run('file_poster', () => inner.filePoster(id));

  @override
  Future<FilePlayReply> filePlay(String id) => _run('file_play', () => inner.filePlay(id));

  @override
  Future<Uint8List> fileRange(String id, {required int offset, required int len}) =>
      _run('file_range', () => inner.fileRange(id, offset: offset, len: len));

  @override
  Future<FileInfo> fileAccept(String id,
          {String? name, bool force = false, bool allowSpecial = false, String? approvalId, String? password}) =>
      _run(
          'file_accept',
          () => inner.fileAccept(id,
              name: name, force: force, allowSpecial: allowSpecial, approvalId: approvalId, password: password));

  @override
  Future<FileInfo> fileReject(String id) => _run('file_reject', () => inner.fileReject(id));

  @override
  Future<FileInfo> fileWithdraw(String id) => _run('file_withdraw', () => inner.fileWithdraw(id));

  @override
  Future<FileInfo> fileFetch(String id) => _run('file_fetch', () => inner.fileFetch(id));

  @override
  Future<List<StreamView>> streams() => _run('streams', inner.streams);

  @override
  Future<WakeReply> wakeSet(WakeSetRequest request) => _run('wake_set', () => inner.wakeSet(request));

  @override
  Future<WakeReply> wakeList() => _run('wake_list', inner.wakeList);

  @override
  Future<WakeReply> wakeOff(String contact) => _run('wake_off', () => inner.wakeOff(contact));

  @override
  XDialog wakeSay(String contact, String text, {bool toContact = false, bool interrupt = false}) =>
      _open('wake_say', () => inner.wakeSay(contact, text, toContact: toContact, interrupt: interrupt));

  @override
  Future<ResidentSessionReply> wakeSession(String contact, ResidentAction action, {String? password}) =>
      _run('wake_session', () => inner.wakeSession(contact, action, password: password));

  @override
  Future<LanReply> lanSet({required bool enabled, String? password}) =>
      _run('lan_set', () => inner.lanSet(enabled: enabled, password: password));

  @override
  Future<LanReply> lanStatus() => _run('lan_status', inner.lanStatus);

  @override
  Future<MailboxReply> mailboxSet(
          {required bool enabled, List<String>? servers, List<String>? trusted, String? password}) =>
      _run('mailbox_set',
          () => inner.mailboxSet(enabled: enabled, servers: servers, trusted: trusted, password: password));

  @override
  Future<MailboxReply> mailboxStatus() => _run('mailbox_status', inner.mailboxStatus);

  @override
  Future<MailboxReply> pushRegister(
          {required String platform, required String token, required String app, PushKeys? keys, String? voip}) =>
      _run('push_register',
          () => inner.pushRegister(platform: platform, token: token, app: app, keys: keys, voip: voip));

  @override
  Future<MailboxReply> pushCode(String code) => _run('push_code', () => inner.pushCode(code));

  @override
  Future<MailboxReply> pushOff() => _run('push_off', inner.pushOff);

  @override
  Future<MailboxFetchReply> mailboxFetch({int? timeoutMs}) =>
      _run('mailbox_fetch', () => inner.mailboxFetch(timeoutMs: timeoutMs));

  @override
  Future<UpdateAutoInfo> updateAutoStatus() => _run('update_auto_status', inner.updateAutoStatus);

  @override
  Future<UpdateAutoInfo> updateAutoSet({required bool enabled, required String password}) =>
      _run('update_auto_set', () => inner.updateAutoSet(enabled: enabled, password: password));

  @override
  Future<UpdateAutoInfo> updateAutoNow({String? password}) =>
      _run('update_auto_now', () => inner.updateAutoNow(password: password));

  @override
  Future<UpdateAutoInfo> updateAutoLater() => _run('update_auto_later', inner.updateAutoLater);

  @override
  XDialog agentWatch(String agent) => _open('agent_watch', () => inner.agentWatch(agent));

  @override
  Future<FileNameCheck> fileNameCheck(String id, {String? name}) =>
      _run('file_name_check', () => inner.fileNameCheck(id, name: name));

  @override
  Future<FileSaveDirsReply> fileSaveDir(String contact, {String? agent, String? path, String? password}) =>
      _run('file_save_dir', () => inner.fileSaveDir(contact, agent: agent, path: path, password: password));

  @override
  Future<FileAllowReply> fileAllow(String contact, List<String> entries, {String? password}) =>
      _run('file_allow', () => inner.fileAllow(contact, entries, password: password));

  @override
  Future<FileAllowReply> fileDisallow(String contact, {List<String>? entries}) =>
      _run('file_disallow', () => inner.fileDisallow(contact, entries: entries));

  @override
  Future<OwnerChallengeReply> ownerChallenge({bool enroll = false}) =>
      _run('owner_challenge', () => inner.ownerChallenge(enroll: enroll));

  @override
  Future<OwnerKeysReply> ownerKeyList() => _run('owner_key_list', inner.ownerKeyList);

  @override
  Future<void> ownerKeyRemove(String keyId) => _run('owner_key_remove', () => inner.ownerKeyRemove(keyId));

  @override
  Future<DaemonState> unlockWithSlot(String keyId, String slotKey) =>
      _run('unlock', () => inner.unlockWithSlot(keyId, slotKey));

  @override
  Future<PinStatusReply> pinStatus() => _run('pin_status', inner.pinStatus);

  @override
  Future<DaemonState> initPin(String pin) => _run('init', () => inner.initPin(pin));

  @override
  Future<void> pinSet(String auth, String pin) => _run('pin_set', () => inner.pinSet(auth, pin));

  @override
  Future<void> pinRemove(String auth) => _run('pin_remove', () => inner.pinRemove(auth));

  @override
  Future<void> passwordSet(String auth, String newPassword) =>
      _run('password_set', () => inner.passwordSet(auth, newPassword));

  @override
  Future<LocalModelsReply> localModels() => _run('local_models', inner.localModels);

  @override
  Future<LocalModelInfo> modelInstall(String model, {String? fromFile}) =>
      _run('model_install', () => inner.modelInstall(model, fromFile: fromFile));

  @override
  Future<LocalModelInfo> modelRemove(String model) => _run('model_remove', () => inner.modelRemove(model));

  @override
  Future<LocalAgentInfo> localAgentAdd(String name, {required String model, required String password}) =>
      _run('local_agent_add', () => inner.localAgentAdd(name, model: model, password: password));

  @override
  XDialog localSay(String agent, String text, {bool interrupt = false}) =>
      _open('local_say', () => inner.localSay(agent, text, interrupt: interrupt));

  @override
  Future<LocalHistoryReply> localHistory(String agent, {int? limit, int? before}) =>
      _run('local_history', () => inner.localHistory(agent, limit: limit, before: before));

  @override
  Future<LocalAgentInfo> localSession(String agent, String action) =>
      _run('local_session', () => inner.localSession(agent, action));
}

/// A dialog that opens once the core can take it: its events, input and result are the inner dialog's; a core that
/// did not open ends it with `locked`, and a cancel before then ends it as the owner's refusal.
final class _WaitingDialog implements XDialog {
  _WaitingDialog(Future<bool> opened, XDialog Function() start) {
    // A result error must not count as unhandled before the caller awaits it (a later await gets the same error)
    _result.future.then<void>((_) {}, onError: (Object _) {});
    unawaited(_run(opened, start));
  }

  final _events = StreamController<XEvent>();
  final _result = Completer<Reply>();
  final _inputs = <XInput>[];
  XDialog? _inner;
  bool _cancelled = false;

  Future<void> _run(Future<bool> opened, XDialog Function() start) async {
    try {
      if (!await opened) throw CoreGate.notOpen;
      if (_cancelled) throw const XControlException(XErrorCode.rejected, 'cancelled by the owner');
      final d = _inner = start();
      for (final i in _inputs) {
        d.input(i);
      }
      _inputs.clear();
      d.events.listen(_events.add, onError: _events.addError, onDone: _events.close);
      _result.complete(await d.result);
    } on Object catch (e, st) {
      if (!_result.isCompleted) _result.completeError(e, st);
      if (_inner == null) unawaited(_events.close());
    }
  }

  @override
  Stream<XEvent> get events => _events.stream;

  @override
  Future<Reply> get result => _result.future;

  @override
  void input(XInput input) {
    final d = _inner;
    if (d == null) {
      _inputs.add(input);
    } else {
      d.input(input);
    }
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    await _inner?.cancel();
  }
}
