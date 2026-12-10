// SPDX-License-Identifier: AGPL-3.0-only
// Files in the window (x-control/3, CONTROL §14): quarantine of incoming files, owner decisions, sending. The daemon
// makes all decisions and stores everything; the window keeps in memory only the last known state
// (`files_pending --all` + `file` events), what is being sent right now (until the `share_file` reply), and the files
// waiting in the composer for Send (attached, dropped or pasted; nothing leaves before Send), per chat (drafts.dart):
// a file attached in one chat never goes out with Send in another.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../host/app_connect.dart';
import '../host/image_actions.dart';
import '../host/media_show.dart';
import '../host/outgoing_staging.dart';
import '../host/sent_files.dart';
import '../host/sent_origins.dart';
import '../host/sent_previews.dart';
import '../host/smaller_media.dart';
import '../host/voice_notes.dart';
import '../protocol/x_control.dart';
import 'camera_media.dart';
import 'drafts.dart';
import 'media.dart';
import 'owner_auth.dart';
import 'threads.dart';

/// Where an accepted file goes, by trust level (CONTROL §14, "Who can do what"): 2 → `inbox/`, 3–4 → `shared/`,
/// 5 → the project folder; 1 has no files at all.
String? fileDestForLevel(int level) => switch (level) {
      2 => 'inbox',
      3 || 4 => 'shared',
      5 => 'project',
      _ => null,
    };

/// A send the daemon has not accepted yet: it hashes and encrypts the file before replying to `share_file`.
class OutgoingFile {
  OutgoingFile(
      {required this.localId,
      required this.linkId,
      required this.path,
      required this.at,
      this.staged = false,
      this.origin});

  final String localId;
  final String linkId;
  final String path;
  final DateTime at;

  /// [path] is the window's copy (`OutgoingStaging`): deleted once the daemon has it or the send is dismissed.
  final bool staged;

  /// Where the person's file was, when [path] is a copy of it.
  final String? origin;

  /// The daemon's secret scanner stopped the send: owner approval (password) is needed, then a retry with this ID.
  String? approvalId;

  /// The daemon error (code and message).
  Object? error;
  bool busy = true;

  String get name => path.split(RegExp(r'[/\\]')).last;
}

/// A file's history line, CONTROL §14: `file: <name> (<size> bytes, <mime>, blake3 <16 hex>)`.
final fileLinePattern = RegExp(r'^file: (.*) \((\d+) bytes, ([^,]*), blake3 ([0-9a-f]+)\)$', dotAll: true);

/// The card of a file the daemon keeps no record of any more, built from its history line, CONTROL §14:
/// `file: <name> (<size> bytes, <mime>, blake3 <16 hex>)`: an offer the sender withdrew (this node deleted its copy),
/// or a file this node sent and the contact has answered (the daemon forgets the transfer). The chat shows it as the
/// file or the picture it was, never as that line. [state] and [linkId] are what the window knows of it; `null` for
/// any other text.
FileInfo? historyFileFrom(HistoryItem m, {required String state, String linkId = ''}) {
  final x = fileLinePattern.firstMatch(m.text);
  final size = x == null ? null : int.tryParse(x[2]!);
  if (x == null || size == null) return null;
  return FileInfo(
    id: m.id,
    contact: '',
    linkId: linkId,
    direction: m.direction,
    name: x[1]!,
    size: size,
    blake3: x[4]!,
    senderMime: x[3]!,
    state: state,
    createdMs: m.outgoing ? m.localMs : m.ts,
    messageId: m.id,
  );
}

/// [historyFileFrom] for an offer the sender withdrew.
FileInfo? withdrawnOfferFrom(HistoryItem m) => historyFileFrom(m, state: 'withdrawn');

/// A sent file's fate from the contact's receipt about it (D-129): `accept_file` / `accepted` saved it; `check_file`
/// / `held` holds it for the contact's owner; `reject_file` / `denied` is the contact's node: its check holds it (a
/// threat waits there for its owner, kept 7 days) or its limits refused it, never a person's answer; `reject_file` /
/// `rejected` (or any other decision) is the contact's owner or agent saying no. `null`: not about a file's fate.
String? sentFileFate(ReceiptInfo r) => switch ((r.action, r.decision)) {
      ('accept_file', 'accepted' || 'allowed') => 'accepted',
      ('check_file', 'held') => 'held',
      ('reject_file', 'denied') => 'blocked',
      ('reject_file', _) => 'rejected',
      _ => null,
    };

/// How far a sent file has got: its state only moves forward, whatever order the receipts arrive in. A hold is not
/// a decision: the contact's owner may still accept a held file, or one its check blocked (a threat, with the
/// password), so `accepted` comes after both.
int sentFileRank(String state) => switch (state) {
      'held' => 1,
      'blocked' => 2,
      'rejected' => 3,
      'accepted' => 4,
      _ => 0,
    };

/// A file waiting in the composer for Send: the window's copy (`OutgoingStaging`), or the person's own file when it is
/// too large to copy. A send the daemon refused keeps it here, with the error or the approval it needs.
class StagedAttachment {
  StagedAttachment({required this.id, required this.file, this.size});

  /// A local ID (chip keys).
  final String id;
  final StagedFile file;

  /// Bytes, when known.
  final int? size;

  /// Being sent now (the daemon hashes and encrypts before it replies).
  bool busy = false;

  /// The daemon's error for the last send (code and message).
  Object? error;

  /// The secret scanner stopped the send: the owner approves (password), then a retry with this ID.
  String? approvalId;

  /// The smaller copy sent instead of the original ([SmallerMedia], D-159), kept for a retry; deleted with the chip.
  String? smallerPath;

  /// Send took this picture out of the composer: the chat shows it from here on, as messengers do (T-26), with its
  /// sending mark, or with what went wrong and Retry; it leaves the list once the daemon has it. A send that needs the
  /// owner's approval puts it back into the composer, where "Approve and send" is.
  bool inChat = false;

  /// The name the contact sees: the file's own (a copy keeps it).
  String get name => file.path.split('/').last;

  /// What the file is, by its first bytes (the one classifier, `state/media.dart`): a photo named `.jfif`, in upper
  /// case or with no extension at all is a photo; a document named `.png` is not.
  late final MediaClass media = mediaClassOfPath(file.path, name: name);

  /// A photo of either kind: a picture in the composer, on its way and in the album, drawn by the one photo thumbnail
  /// (`ui/files/photo_thumb.dart`, T-33); Send shows it in the chat at once ([inChat]), as one album with the others.
  bool get isPhoto => media.isPhoto;
}

mixin FilesMixin on ChangeNotifier {
  XDaemon get daemon;

  /// One owner command with the password or one touch ([TouchIdMixin.ownerOp], D-131).
  Future<T> ownerOp<T>(OwnerAuth auth, Future<T> Function(XDaemon d, String password) op);

  /// The chat on screen for a link: files staged now wait in its draft.
  ThreadKey openThreadOf(String linkId);

  /// Opens files with their apps on this computer (`null` in tests that need none).
  AppLauncher? get appLauncher;

  /// Where [f] is on this computer, for Open, Show in Finder, Save as… and Copy path: a received file where the daemon
  /// saved it, a sent one where the person's own file was when this window sent it; `null` before the accept, for a
  /// file sent from a copy only (a pasted picture), or when the file is no longer there.
  /// On a phone a sent document is the copy it kept ([SentFiles], D-220), also after a restart.
  String? localFileOf(FileInfo f) {
    if (f.incoming) return _existing(f.state == 'accepted' ? f.savedPath : null);
    return _existing(_originOf(f.id)) ?? _keptSentVideo(f) ?? SentFiles.instance?.pathOf(f.id);
  }

  static String? _existing(String? path) {
    if (path == null) return null;
    try {
      return File(path).existsSync() ? path : null;
    } on FileSystemException {
      return null;
    }
  }

  /// Keep the document at [path] just sent as file [fileId] on a phone ([SentFiles], D-220); [owned]: a copy of ours,
  /// moved rather than copied. Photos and videos have their own copies; `null` on a computer or when not kept.
  String? _keepSent(String fileId, String path, {required bool owned}) {
    final store = SentFiles.instance;
    if (store == null) return null;
    final c = mediaClassOfPath(path);
    if (c.isPhoto || c == MediaClass.video) return null;
    return store.keep(fileId, path, owned: owned);
  }

  /// The copy of sent video [f] this phone kept ([_keepSentVideo]), found again after a restart.
  String? _keptSentVideo(FileInfo f) {
    final folder = VoiceFolder.instance;
    if (folder == null || mediaClassOf(f) != MediaClass.video) return null;
    for (final key in [f.messageId, f.id]) {
      if (key == null) continue;
      final p = folder.sentVideoPath(key);
      if (p != null) return p;
    }
    return null;
  }

  /// A video this phone sent (from the gallery, the "+" strip or the files; a video message keeps its take its own
  /// way) keeps a copy in the app's folder ([VoiceFolder.keepSentVideo], by its offer's message ID, or [key]), so its
  /// bubble stays a video, with its first frame, its length and Play, once the picked copy is gone and after a
  /// restart: a photo keeps its preview copy for the same reason (the owner's report of 2026-12-04: a video from the
  /// gallery showed as a file). [owned]: [path] is the app's own copy, so it moves once [read] (the description,
  /// which reads it) is done, and [release] runs after; elsewhere [release] runs at once.
  void _keepSentVideo(String fileId, String path,
      {required String key, required String name, bool owned = false, Future<Object?>? read, void Function()? release}) {
    final folder = VoiceFolder.instance;
    if (folder == null || cameraMediaOfPath(path) != CameraMedia.video || isVideoNoteName(name)) {
      release?.call();
      return;
    }
    unawaited(() async {
      try {
        await read;
      } on Object {
        // Described or not, the file is free now
      }
      final kept = await folder.keepSentVideo(path, key, move: owned);
      release?.call();
      if (kept != null && _existing(_sentOrigins[fileId]) == null) {
        _rememberOrigin(fileId, kept);
        _filesChanged();
      }
    }());
  }

  /// Open [path] with its app (the owner's click). `false` when the system refused.
  Future<bool> openLocalFile(String path) async => await appLauncher?.openFile(path) ?? false;

  /// Show [path] in Finder (or its folder in the file manager). `false` when the system refused.
  Future<bool> revealLocalFile(String path) => ImageActions.instance.reveal(path);

  /// The person's own file behind a file this window sent (file ID → path), never the window's staged copy (deleted
  /// after the send): what Open and Show in Finder use on a sent file's row. Kept for the session, like the window's
  /// other file state, and on a computer across restarts too ([SentOrigins]); a sent file's picture comes from its
  /// preview copy, not from here.
  final Map<String, String> _sentOrigins = {};

  /// The files whose [SentOrigins] record was read this session (found or not): each is read once.
  final Set<String> _originsRead = {};

  void _rememberOrigin(String fileId, String? path) {
    if (path == null) return;
    _sentOrigins[fileId] = path;
    SentOrigins.instance?.remember(fileId, path);
  }

  /// The person's file behind sent file [fileId]: this session's, or after a restart the one [SentOrigins] kept.
  String? _originOf(String fileId) {
    final known = _sentOrigins[fileId];
    if (known != null || !_originsRead.add(fileId)) return known;
    final kept = SentOrigins.instance?.pathOf(fileId);
    if (kept != null) _sentOrigins[fileId] = kept;
    return kept;
  }

  /// Forget where sent file [fileId] came from (its message was deleted): the record, never the person's file.
  void forgetOrigin(String fileId) {
    _sentOrigins.remove(fileId);
    SentOrigins.instance?.forget(fileId);
  }

  /// Tell the contact what the camera photo or video [f] looks like (D-165), once [described] (started with the send,
  /// while the file was still there) is ready. Best effort: a daemon without `file_media`, a contact's node without
  /// `media/0` or a file the contact already answered only means no placeholder there.
  void _describeSent(FileInfo f, Future<MediaRender?> described) => unawaited(() async {
        final r = await described;
        if (r == null) return;
        try {
          await daemon.fileMedia(
              id: f.id,
              width: r.width,
              height: r.height,
              durationMs: r.durationMs,
              posterJpeg: r.bytes.isEmpty ? null : r.bytes);
        } on Object catch (e) {
          debugPrint('files: ${f.id.substring(0, 8)}: not described: $e');
        }
      }());

  /// Move a file waiting in the composer of the chat on screen from position [from] to position [to] (where it ends
  /// up): the order is the order of sending, so the album's order.
  void reorderStaged(String linkId, int from, int to) {
    final list = staged[draftKey(linkId, openThreadOf(linkId))];
    // The positions are the composer's ([stagedOf]), which leaves out the pictures already in the chat
    final shown = stagedOf(linkId);
    if (list == null || from < 0 || from >= shown.length) return;
    final target = to.clamp(0, shown.length - 1);
    if (target == from) return;
    final a = shown[from];
    final b = shown[target];
    list.remove(a);
    list.insert(list.indexOf(b) + (target > from ? 1 : 0), a);
    _filesChanged();
  }

  /// Who a file sent on [linkId] now is for (PG-19): the open chat's counterpart when it is one of the contact's
  /// agents (or everyone, when the owner chose that), so only that agent sees the offer; in the person's chat no
  /// address, as before (every agent of the contact with the link sees it).
  ({String? to, String? toAgent}) fileAddressOf(String linkId);

  /// Notify the window (no error after dispose: daemon replies can arrive after the model is closed).
  void safeNotify();

  /// The last known state of files (ID → FileInfo).
  final Map<String, FileInfo> files = {};

  /// Sends awaiting the daemon's reply (local ID → send).
  final Map<String, OutgoingFile> outgoing = {};
  int _outSeq = 0;

  /// Files waiting in the composer for Send, per chat ([draftKey]), in the order they were added.
  final Map<String, List<StagedAttachment>> staged = {};
  int _stagedSeq = 0;

  /// Preview copies of sent images being made now (file ID → the job): the card waits for them instead of showing none.
  final Map<String, Future<void>> _previewJobs = {};

  /// Whether a sent file has a kept preview (file ID → answer), asked once per file and window session.
  final Map<String, bool> _previewKnown = {};

  /// Preview copies the folder refused to keep (file or message ID → PNG), held in memory for the session instead, the
  /// newest [_heldPreviewsMax]: a photo sent is never without its picture because a disk write failed (T-27).
  final Map<String, Uint8List> _heldPreviews = {};
  static const _heldPreviewsMax = 32;

  void _holdPreview(String id, Uint8List png) {
    _heldPreviews.remove(id);
    _heldPreviews[id] = png;
    while (_heldPreviews.length > _heldPreviewsMax) {
      _heldPreviews.remove(_heldPreviews.keys.first);
    }
  }

  /// A sent image shows the window's own preview copy (`SentPreviews`): it has one, or one is being made.
  bool hasSentPreview(FileInfo f) =>
      _previewJobs.containsKey(f.id) ||
      _heldPreviews.containsKey(f.id) ||
      (_previewKnown[f.id] ??= SentPreviews.instance?.has(f.linkId, f.id) ?? false);

  /// The kept preview of a sent image (after the job making it, if one runs), else the poster the core's record of it
  /// keeps ([FileMediaInfo.poster], the window's own description of a camera photo, D-222), or `null`.
  Future<Uint8List?> sentPreviewBytes(FileInfo f) async {
    final job = _previewJobs[f.id];
    if (job != null) await job;
    final kept = _heldPreviews[f.id] ?? await SentPreviews.instance?.read(f.linkId, f.id);
    if (kept != null || f.incoming || !(f.media?.poster ?? false)) return kept;
    try {
      return await daemon.filePoster(f.id);
    } on Object catch (e) {
      debugPrint('files: ${f.id.substring(0, 8)}: no poster kept: $e');
      return null;
    }
  }

  /// A sent photo without a preview copy (sent before previews worked on the phone, or its copy was swept): rebuilt
  /// from the owner's own file while it is still where it was sent from, and kept from then on. `null` when that file
  /// is gone too.
  Future<Uint8List?> sentPictureFromOrigin(FileInfo f) async {
    if (f.incoming || !isPhotoFile(f)) return null;
    final path = localFileOf(f);
    if (path == null) return null;
    final png = await _startPreview(path).png;
    if (png == null) return null;
    if (!(SentPreviews.instance?.store(f.linkId, f.id, png) ?? false)) _holdPreview(f.id, png);
    _previewKnown[f.id] = true;
    return png;
  }

  /// The bytes the daemon is about to read from [path], kept for the preview when the file is an image of a size the
  /// window decodes. Read before the send: the file may be gone a moment after it (a screenshot's temporary file).
  /// Read at once, as staging copies are (a screenshot is a few megabytes; the limit is 32 MiB).
  Uint8List? _bytesForPreview(String path) {
    RandomAccessFile? f;
    try {
      if (FileSystemEntity.typeSync(path) != FileSystemEntityType.file) return null;
      f = File(path).openSync();
      final size = f.lengthSync();
      if (size == 0 || size > SentPreviews.maxInput || !looksLikeImage(f.readSync(mediaSniffBytes))) return null;
      f.setPositionSync(0);
      return f.readSync(size);
    } on FileSystemException {
      return null;
    } finally {
      f?.closeSync();
    }
  }

  /// The preview copy of the picture at [path], started as its send starts, so it is ready about when the daemon has
  /// the file: rebuilt from the bytes [_bytesForPreview] reads at once, or, for a picture too large to read
  /// ([SentPreviews.maxInput]: a long screenshot), by the engine from the file itself ([fromFile]: the file must stay
  /// until this is done). `null` when [path] is no picture.
  ({Future<Uint8List?>? png, bool fromFile}) _startPreview(String path) {
    if (SentPreviews.instance == null) return (png: null, fromFile: false);
    // A camera photo is decoded by the OS (D-165), at the preview's size, then rebuilt like any picture: the owner's
    // own camera photo keeps its picture once the picked original is gone (a restart, the picker's copies swept)
    if (cameraMediaOfPath(path) == CameraMedia.photo) {
      final show = MediaShow.instance;
      if (show == null) return (png: null, fromFile: false);
      return (
        png: () async {
          try {
            return await rebuildImagePreview((await show.photo(path, maxPixels: SentPreviews.maxSide)).bytes);
          } on MediaShowException catch (e) {
            debugPrint('files: no preview of a camera photo: $e');
            return null;
          }
        }(),
        fromFile: true,
      );
    }
    final bytes = _bytesForPreview(path);
    if (bytes != null) return (png: rebuildImagePreview(bytes), fromFile: false);
    if (!_largePicture(path)) return (png: null, fromFile: false);
    return (png: rebuildImagePreviewFromFile(path), fromFile: true);
  }

  /// [path] is a picture over [SentPreviews.maxInput] (by its first bytes).
  bool _largePicture(String path) {
    RandomAccessFile? f;
    try {
      if (FileSystemEntity.typeSync(path) != FileSystemEntityType.file) return false;
      f = File(path).openSync();
      final size = f.lengthSync();
      return size > SentPreviews.maxInput &&
          size <= SentPreviews.maxFileInput &&
          looksLikeImage(f.readSync(mediaSniffBytes));
    } on FileSystemException {
      return false;
    } finally {
      f?.closeSync();
    }
  }

  /// After the daemon accepted [f]: an image keeps its preview, the [png] rebuilt from what was sent. Where the folder
  /// refuses it, the session holds it in memory: the photo stays a picture (T-27).
  void _keepPreview(FileInfo f, Future<Uint8List?>? png) {
    final store = SentPreviews.instance;
    if (png == null || store == null || !isPhotoFile(f)) return;
    // Under the message too: once the contact has answered, the daemon lists the file no more and the chat knows it
    // only by its history message ([historyFileFrom])
    final message = f.messageId;
    final job = png.then((p) {
      if (p == null) {
        _previewKnown[f.id] = false;
        return;
      }
      for (final id in {f.id, ?message}) {
        if (!store.store(f.linkId, id, p)) _holdPreview(id, p);
        _previewKnown[id] = true;
      }
    });
    _previewJobs[f.id] = job;
    unawaited(job.whenComplete(() {
      _previewJobs.remove(f.id);
      _filesChanged();
    }));
  }

  /// A file this window sent to a group (D-172) is kept like a one-to-one send: the person's own file at [origin] for
  /// Open and for showing a camera original, and a preview copy of a picture for each link it is served over
  /// ([links]: the daemon lists the one file under any of them). [previewBytes] come from [previewBytesFor], read
  /// before the send.
  void noteGroupFileSent(String fileId, {String? origin, Uint8List? previewBytes, Iterable<String> links = const []}) {
    // The group's send owns its copies (the review deletes them after): a phone keeps a copy of a document (D-220), and
    // of a video its own way
    _rememberOrigin(fileId, (origin == null ? null : _keepSent(fileId, origin, owned: false)) ?? origin);
    if (origin != null) _keepSentVideo(fileId, origin, key: fileId, name: origin.split('/').last);
    final store = SentPreviews.instance;
    if (previewBytes == null || store == null) return;
    final jobs = [for (final l in links) store.keep(l, fileId, previewBytes)];
    if (jobs.isEmpty) return;
    final job = Future.wait(jobs).then((ok) {
      _previewKnown[fileId] = ok.any((o) => o);
    });
    _previewJobs[fileId] = job;
    unawaited(job.whenComplete(() {
      _previewJobs.remove(fileId);
      _filesChanged();
    }));
  }

  /// The bytes of [path] a preview copy is made from, when it is a picture of a size the window decodes.
  Uint8List? previewBytesFor(String path) => _bytesForPreview(path);

  /// A link was removed with its history: its preview copies go too.
  void forgetSentPreviews(String linkId) {
    SentPreviews.instance?.forgetLink(linkId);
    _previewKnown.removeWhere((id, _) => files[id]?.linkId == linkId || files[id] == null);
  }

  /// Offers a `withdraw_file` receipt refers to (message IDs), and the cards of files the daemon no longer lists, by
  /// message ID: withdrawn offers, and files this node sent that the contact has answered ([historyFileFrom]).
  final Set<String> _withdrawnOffers = {};
  final Map<String, FileInfo> _withdrawnCards = {};

  /// The furthest fate the contact's receipts gave each offer this node sent (message ID → `held`, `accepted`, …): a
  /// sent file's card rebuilt from its history line after a restart takes it, whichever page the receipt was on.
  final Map<String, String> _sentFates = {};

  /// The daemon supports files (x-control/3).
  bool filesSupported = true;

  /// The daemon can withdraw a sent file (preview.5): `false` after it answered `file_withdraw` with
  /// `unknown_command`, and the cards stop offering it.
  bool fileWithdrawSupported = true;

  void _filesChanged() => safeNotify();

  /// Read the daemon's files again: the files it received (its quarantine, CONTROL §14) and its record of the files
  /// it sent (`files_sent`, D-222), from which every sent item is drawn, after a restart too. A daemon before that
  /// record lists only the received ones: a file this window sent is then known from its `share_file` reply, its
  /// events and its receipts, so it keeps its place (T-23: a sent voice message vanished from its chat at the next
  /// reload). A listed one is the daemon's newer word.
  Future<void> refreshFiles() async {
    try {
      final list = await daemon.filesPending(all: true);
      final records = await _sentRecords();
      final sent = [for (final f in files.values) if (!f.incoming) f];
      files
        ..clear()
        ..addEntries(sent.map((f) => MapEntry(f.id, f)))
        ..addEntries(list.map((f) => MapEntry(f.id, f)));
      for (final r in records ?? const <FileInfo>[]) {
        files[r.id] = _sentRecord(files[r.id], r);
      }
      filesSupported = true;
    } on XControlException catch (e) {
      // A daemon older than x-control/3 lacks the command; the files section says so plainly.
      if (e.code == XErrorCode.unknownCommand || e.code == XErrorCode.badRequest) filesSupported = false;
    } on XClientException {
      return;
    }
    _filesChanged();
  }

  /// The daemon keeps a record of the files it sent (`files_sent`, D-222): `false` after it answered the command as
  /// unknown, and sent items are then drawn from what this window knows of them, as before.
  bool sentRecordsSupported = true;

  /// The core's record of the files this node sent, or `null` from a daemon that keeps none.
  Future<List<FileInfo>?> _sentRecords() async {
    if (!sentRecordsSupported) return null;
    try {
      return await daemon.filesSent();
    } on XControlException catch (e) {
      if (e.code == XErrorCode.unknownCommand ||
          e.code == XErrorCode.badRequest ||
          e.code == XErrorCode.notImplemented) {
        sentRecordsSupported = false;
      }
      return null;
    }
  }

  /// The core's [record] of a sent file over what this window [known] of it: the record is what the file is; its fate
  /// only moves forward, so a receipt this window read before the record caught up keeps its state, reason and name.
  static FileInfo _sentRecord(FileInfo? known, FileInfo record) {
    if (known == null || known.incoming) return record;
    if (sentFileRank(known.state) > sentFileRank(record.state) || (known.withdrawn && !record.withdrawn)) {
      return record.withState(known.state,
          withdrawal: known.withdrawal, savedAs: known.savedAs, setHeld: true, held: known.held);
    }
    return known.savedAs == null ? record : record.withState(record.state, savedAs: known.savedAs);
  }

  /// The `file` event: a state change. The daemon does not store `refused`, so it is shown until the next reload. A sent
  /// file's event is its record (D-222), whose fate only moves forward.
  void onFileEvent(FileEvent e) {
    files[e.file.id] = e.file.incoming ? e.file : _sentRecord(files[e.file.id], e.file);
    // A file was saved into a folder: what the other cards were told about their names may have changed.
    if (e.file.state == 'accepted') _forgetNameChecks();
  }

  void _forgetNameChecks() {
    sameNameChecks.clear();
    _sameNameAsked.clear();
  }

  /// The contact's receipts for our files (`accept_file` / `reject_file` / `check_file`, signed by their node): after
  /// them the daemon forgets the transfer and sends no `file` event, so the state of a sent file is taken from the
  /// receipt ([sentFileFate]), moving only forward ([sentFileRank]). A `withdraw_file` receipt (preview.5) marks the
  /// file it refers to withdrawn: ours (our own receipt), or the contact's that was not accepted here (theirs).
  void applyFileReceipts(Iterable<HistoryItem> items, {String linkId = ''}) {
    for (final m in items) {
      final r = m.receipt;
      if (!m.isReceipt || r == null) continue;
      if (r.action == 'withdraw_file' && r.decision == 'withdrawn') {
        for (final ref in r.refs) {
          _withdrawnOffers.add(ref);
          // A card built from the offer's line before its file was listed (its message event came first, or a
          // reload while the daemon did not list it) is withdrawn too: once the daemon deletes the copy, the card is
          // all the chat has of it
          final card = _withdrawnCards[ref];
          if (card != null && card.incoming != m.outgoing && card.state != 'accepted' && !card.withdrawn) {
            _withdrawnCards[ref] = card.withState('withdrawn');
          }
          for (final f in files.values.toList()) {
            if (f.messageId == ref && f.incoming != m.outgoing && f.state != 'accepted' && !f.withdrawn) {
              files[f.id] = f.withState('withdrawn');
            }
          }
        }
        continue;
      }
      if (m.outgoing) continue;
      final state = sentFileFate(r);
      if (state == null) continue;
      // D-128: the contact's node numbered the name because another file had it there.
      final number = state == 'accepted' ? r.nameNumber : null;
      // D-129: why the contact's node holds or blocked it (an older node does not say).
      final why = (state == 'held' || state == 'blocked') && r.why != null
          ? FileHeld(code: r.why!, rules: r.rules)
          : null;
      for (final ref in r.refs) {
        if (sentFileRank(state) > sentFileRank(_sentFates[ref] ?? '')) _sentFates[ref] = state;
        // A card rebuilt from the history line follows the receipt too, never staying "sent"
        final card = _withdrawnCards[ref];
        if (card != null && !card.incoming && !card.withdrawn && sentFileRank(state) > sentFileRank(card.state)) {
          _withdrawnCards[ref] = card.withState(state,
              savedAs: number == null ? null : numberedFileName(card.name, number),
              setHeld: state == 'held' || state == 'blocked',
              held: why);
        }
        for (final f in files.values.toList()) {
          if (f.incoming || f.messageId != ref || f.withdrawn || f.state == 'refused') continue;
          if (sentFileRank(state) <= sentFileRank(f.state)) continue;
          files[f.id] = f.withState(state,
              savedAs: number == null ? null : numberedFileName(f.name, number),
              setHeld: state == 'held' || state == 'blocked',
              held: why);
        }
      }
    }
    // A file with no record left: a withdrawn offer (the receiver after a reload; its receipt may have come on a newer
    // page), or a file this node sent that the contact answered. Its card, never its history line (D-165, as built).
    for (final m in items) {
      if (m.kind != 'file' || fileByMessage(m.id) != null) continue;
      final withdrawn = _withdrawnOffers.contains(m.id);
      // `unavailable`: a received offer this node keeps nothing of (one it refused, after a reload)
      final card = historyFileFrom(m,
          state: withdrawn ? 'withdrawn' : (m.outgoing ? _sentFates[m.id] ?? 'sent' : 'unavailable'), linkId: linkId);
      if (card != null) _withdrawnCards[m.id] = card;
    }
  }

  /// "Tap to try again" on a photo or video that could not load: read the daemon's files again, so a copy that has
  /// come since (or a new offer of it) shows.
  Future<void> retryMedia(FileInfo f) => refreshFiles();

  void clearFiles() {
    _sentOrigins.clear();
    _originsRead.clear();
    _posters.clear();
    files.clear();
    outgoing.values.forEach(_releaseCopy);
    outgoing.clear();
    for (final a in staged.values.expand((l) => l)) {
      _releaseStaged(a);
    }
    staged.clear();
    _sentFromComposer.clear();
    _sendOriginal.clear();
    _withdrawnOffers.clear();
    _withdrawnCards.clear();
    _sentFates.clear();
    _previewKnown.clear();
    _heldPreviews.clear();
    _forgetNameChecks();
  }

  /// The files waiting in the composer of the chat on screen for [linkId].
  List<StagedAttachment> stagedOf(String linkId) => stagedIn(linkId, openThreadOf(linkId));

  /// The files waiting in the composer of the chat [t] of [linkId] (not the pictures Send already took into the chat).
  List<StagedAttachment> stagedIn(String linkId, ThreadKey t) =>
      [for (final a in staged[draftKey(linkId, t)] ?? const <StagedAttachment>[]) if (!a.inChat) a];

  /// Pictures sent from the composer of a chat ([draftKey]), in the order sent, since its last Send began: the chat
  /// shows each one at the end of its album until its offer is in the chat, so a photo never blinks out between the
  /// daemon's reply and the offer's message (T-26).
  final Map<String, List<FileInfo>> _sentFromComposer = {};

  /// What the chat on screen for [linkId] shows of a Send under way (T-26), in the order of sending: the pictures the
  /// daemon has ([sent]: the caller leaves out those whose offer is in the chat), then those still going or that did
  /// not go ([going]).
  ({List<FileInfo> sent, List<StagedAttachment> going}) sendingIn(String linkId) {
    final key = draftKey(linkId, openThreadOf(linkId));
    return (
      sent: [for (final f in _sentFromComposer[key] ?? const <FileInfo>[]) files[f.id] ?? f],
      going: [for (final a in staged[key] ?? const <StagedAttachment>[]) if (a.inChat) a],
    );
  }

  /// Send takes the pictures among the composer's files of [linkId] (or just [only]) into the chat at once, before
  /// the daemon has any of them (T-26); [sendStaged] does it itself, a caller that waits first (a parked core) earlier.
  void takeIntoChat(String linkId, {StagedAttachment? only, Set<StagedAttachment>? these}) {
    final key = draftKey(linkId, openThreadOf(linkId));
    final list = staged[key];
    if (list == null) return;
    var changed = false;
    for (final a in list) {
      if (a.busy || a.inChat || !a.isPhoto || (only != null && a != only) || (these != null && !these.contains(a))) {
        continue;
      }
      a.inChat = true;
      changed = true;
    }
    if (changed) {
      if (only == null) _sentFromComposer.remove(key);
      _filesChanged();
    }
  }

  /// Photos and videos go in original quality unless the owner chose Smaller (D-159): the phone's setting, set by the
  /// app from its saved choice.
  bool mediaOriginalDefault = true;

  /// The composer's "Original" switch for one send, per chat (draft key); absent: [mediaOriginalDefault].
  final Map<String, bool> _sendOriginal = {};

  /// Whether the composer of the chat on screen for [linkId] sends photos and videos in original quality.
  bool sendsOriginal(String linkId) => _sendOriginal[draftKey(linkId, openThreadOf(linkId))] ?? mediaOriginalDefault;

  /// The composer's "Original" switch: for this send only; it goes back to the setting when the composer empties.
  void setSendsOriginal(String linkId, bool original) {
    _sendOriginal[draftKey(linkId, openThreadOf(linkId))] = original;
    _filesChanged();
  }

  /// Whether the composer of the chat on screen for [linkId] offers the "Original" switch: a platform that makes
  /// smaller copies, and a photo or video waiting.
  bool offersOriginalSwitch(String linkId) =>
      SmallerMedia.instance != null && stagedOf(linkId).any((a) => isReducibleMedia(a.file.path));

  /// What Send hands the daemon for [a]: the file itself, or its smaller copy when this send is not in original quality.
  /// A copy that came out no smaller than the original (a small HEIC re-encoded as JPEG can grow) is dropped and the
  /// original goes: Smaller never sends more.
  Future<String> _pathToSend(String key, StagedAttachment a) async {
    final smaller = SmallerMedia.instance;
    if (smaller == null || !isReducibleMedia(a.file.path) || (_sendOriginal[key] ?? mediaOriginalDefault)) {
      return a.file.path;
    }
    if (a.smallerPath case final copy?) return copy;
    final copy = await smaller.smallerCopy(a.file.path);
    int size(String p) {
      try {
        return File(p).lengthSync();
      } on FileSystemException {
        return -1;
      }
    }

    final original = size(a.file.path);
    if (original >= 0 && size(copy) >= original) {
      unawaited(smaller.discard(copy));
      return a.file.path;
    }
    return a.smallerPath = copy;
  }

  /// Add a file to the composer of the chat on screen for [linkId] (the paperclip, a drop, a pasted image). Nothing is
  /// sent before Send.
  StagedAttachment stageAttachment(String linkId, StagedFile file) {
    int? size;
    try {
      size = File(file.path).lengthSync();
    } on FileSystemException {
      size = null;
    }
    final a = StagedAttachment(id: 'att-${++_stagedSeq}', file: file, size: size);
    // Typed by its bytes now, while the copy is surely there
    a.media;
    (staged[draftKey(linkId, openThreadOf(linkId))] ??= []).add(a);
    _filesChanged();
    return a;
  }

  /// Take a file out of the composer (its ✕): the window's copy is deleted.
  void unstage(String linkId, StagedAttachment a) {
    if (a.busy) return;
    final key = staged.keys.where((k) => staged[k]!.contains(a)).firstOrNull;
    if (key == null) return;
    final list = staged[key]!..remove(a);
    if (list.isEmpty) {
      staged.remove(key);
      _sendOriginal.remove(key);
    }
    _releaseStaged(a);
    _filesChanged();
  }

  /// Send the composer's files for [linkId] in order, one `share_file` each ([only]: just that one, after its
  /// approval or a Retry). The pictures go into the chat at once ([takeIntoChat]). A sent file leaves the composer and
  /// its copy is deleted; a refused one stays with its error (a picture on its tile in the chat) or the approval it
  /// needs (in the composer), and the others still go. `true` when every file it tried went (one added meanwhile
  /// waits for the next Send). [these]: only these files (the send review's, T-29), whatever else waits in the composer.
  Future<bool> sendStaged(String linkId, {StagedAttachment? only, Set<StagedAttachment>? these}) async {
    // The chat on screen now, and its address: another chat opened while the files go changes neither.
    final key = draftKey(linkId, openThreadOf(linkId));
    final addr = fileAddressOf(linkId);
    final list = staged[key];
    if (list == null) return true;
    takeIntoChat(linkId, only: only, these: these);
    var allSent = true;
    for (final a in List.of(list)) {
      // Taken out (its Cancel) while the ones before it went
      if (a.busy || (only != null && a != only) || (these != null && !these.contains(a)) || !list.contains(a)) continue;
      a
        ..busy = true
        ..error = null;
      _filesChanged();
      try {
        final path = await _pathToSend(key, a);
        final preview = _startPreview(path);
        final described = describeCameraFile(path);
        final f = await daemon.shareFile(linkId, path, approvalId: a.approvalId, to: addr.to, toAgent: addr.toAgent);
        files[f.id] = f;
        _keepPreview(f, preview.png);
        _describeSent(f, described);
        final kept = path == a.file.path ? _keepSent(f.id, path, owned: a.file.owned) : null;
        _rememberOrigin(f.id, kept ?? a.file.origin ?? (a.file.owned ? null : a.file.path));
        if (a.inChat && f.messageId != null) (_sentFromComposer[key] ??= []).add(f);
        list.remove(a);
        // The copy goes once its preview is made, never before (T-27): a large picture's and a camera photo's preview
        // read the file itself; a video's copy is kept for its bubble first
        final png = preview.png;
        _keepSentVideo(f.id, a.file.path,
            key: f.messageId ?? f.id,
            name: f.name,
            owned: a.file.owned,
            read: described,
            release: () => png == null ? _releaseStaged(a) : unawaited(png.whenComplete(() => _releaseStaged(a))));
      } on XControlException catch (e) {
        if (e.code == XErrorCode.approvalRequired && e.approval?['id'] is String) {
          // "Approve and send" is the composer's
          a
            ..approvalId = e.approval!['id']! as String
            ..inChat = false;
        } else {
          a
            ..approvalId = null
            ..error = e;
        }
      } on XClientException catch (e) {
        a.error = e;
      } on SmallerMediaException catch (e) {
        a.error = e;
      }
      a.busy = false;
      if (list.contains(a)) allSent = false;
      _filesChanged();
    }
    if (list.isEmpty) {
      staged.remove(key);
      _sendOriginal.remove(key);
    }
    return allSent;
  }

  void _releaseStaged(StagedAttachment a) {
    if (a.file.owned) OutgoingStaging.instance?.release(a.file.path);
    final copy = a.smallerPath;
    if (copy != null) unawaited(SmallerMedia.instance?.discard(copy));
  }

  /// Files of a link, newest first.
  List<FileInfo> filesOfLink(String linkId) =>
      files.values.where((f) => f.linkId == linkId).toList()..sort((a, b) => b.createdMs.compareTo(a.createdMs));

  /// All files, newest first.
  List<FileInfo> get allFiles => files.values.toList()..sort((a, b) => b.createdMs.compareTo(a.createdMs));

  /// Checked and awaiting the owner's decision.
  List<FileInfo> get filesAwaiting => allFiles.where((f) => f.awaitingDecision).toList();

  /// The file that arrived as history message [messageId].
  FileInfo? fileByMessage(String messageId) {
    for (final f in files.values) {
      if (f.messageId == messageId) return f;
    }
    return _withdrawnCards[messageId];
  }

  List<OutgoingFile> outgoingOf(String linkId) => outgoing.values.where((o) => o.linkId == linkId).toList();

  /// Send file [path] over link [linkId]. The daemon replies after hashing and encrypting the file. A [staged] path is
  /// the window's copy ([origin]: the person's file): it is deleted after that reply, and kept while the send waits
  /// for approval or a retry (an approval is bound to the path).
  Future<void> shareFile(String linkId, String path,
      {String? approvalId, OutgoingFile? retry, bool staged = false, String? origin}) async {
    final o = retry ??
        OutgoingFile(
            localId: 'out-${++_outSeq}',
            linkId: linkId,
            path: path,
            at: DateTime.now(),
            staged: staged,
            origin: origin);
    o
      ..busy = true
      ..error = null;
    outgoing[o.localId] = o;
    _filesChanged();
    final started = DateTime.now();
    try {
      final addr = fileAddressOf(linkId);
      final preview = _startPreview(path);
      final described = describeCameraFile(path);
      final f = await daemon.shareFile(linkId, path, approvalId: approvalId, to: addr.to, toAgent: addr.toAgent);
      outgoing.remove(o.localId);
      // A document is kept by [SentFiles] (moved when it is our copy), a video by [_keepSentVideo], which releases the
      // picked copy once it is done with it
      final kept = _keepSent(f.id, path, owned: o.staged);
      files[f.id] = f;
      _keepPreview(f, preview.png);
      _describeSent(f, described);
      _rememberOrigin(f.id, kept ?? o.origin ?? (o.staged ? null : o.path));
      _keepSentVideo(f.id, path,
          key: f.messageId ?? f.id,
          name: f.name,
          owned: o.staged,
          read: described,
          release: () => preview.fromFile
              ? unawaited(preview.png!.whenComplete(() => _releaseCopy(o)))
              : _releaseCopy(o));
    } on XControlException catch (e) {
      o.busy = false;
      if (e.code == XErrorCode.approvalRequired && e.approval?['id'] is String) {
        o.approvalId = e.approval!['id']! as String;
      } else {
        o.error = e;
        onUploadFailed(e, path, started);
      }
    } on XClientException catch (e) {
      o
        ..busy = false
        ..error = e;
      onUploadFailed(e, path, started);
    }
    _filesChanged();
  }

  /// A file did not go: the model reports it to Support (D-183).
  void onUploadFailed(Object error, String path, DateTime started) {}

  /// Send the voice message recorded at [path] (D-165 as built): the file as any file, then its length and [waveform]
  /// to a contact whose node reads them (`media-voice/0`; best effort, like a camera file's description), with its
  /// [transcript] when the experimental "Voice message text" heard one (D-223: the daemon sends the words only to a
  /// node with `media-text/0` and only past the secret scanner). Once the daemon has it, the take moves to
  /// [VoiceFolder] for this side's own bubble, with its words. A failed send stays in the outgoing list with its
  /// error, as a file's does.
  Future<void> sendVoice(String linkId, String path,
      {required int durationMs, required List<int> waveform, VoiceTranscript? transcript}) async {
    final o = OutgoingFile(localId: 'out-${++_outSeq}', linkId: linkId, path: path, at: DateTime.now());
    outgoing[o.localId] = o;
    _filesChanged();
    try {
      final addr = fileAddressOf(linkId);
      final f = await daemon.shareFile(linkId, path, to: addr.to, toAgent: addr.toAgent);
      outgoing.remove(o.localId);
      files[f.id] = f;
      // Kept by the offer's message ID, which the conversation still knows after a restart
      final key = f.messageId ?? f.id;
      _rememberOrigin(
          f.id,
          VoiceFolder.instance
                  ?.keepSent(path, key, durationMs: durationMs, waveform: waveform, transcript: transcript) ??
              path);
      unawaited(() async {
        try {
          final r = await daemon.fileMediaWith(
              id: f.id,
              width: 0,
              height: 0,
              durationMs: durationMs,
              waveform: waveform,
              transcript: transcript == null ? null : FileTranscript(text: transcript.text, lang: transcript.lang));
          // The scanner found a secret in the words: they did not go, and this side's bubble does not show them either
          if (r.transcript == 'secret') VoiceFolder.instance?.keepInfo(key, durationMs: durationMs, waveform: waveform);
        } on XControlException catch (e) {
          // A daemon of before the transcript refuses the field: the description goes without it
          if (transcript == null || e.code != XErrorCode.badRequest) rethrow;
          await daemon.fileMedia(id: f.id, width: 0, height: 0, durationMs: durationMs, waveform: waveform);
        }
      }().catchError((Object e) {
        debugPrint('files: ${f.id.substring(0, 8)}: voice not described: $e');
      }));
    } on XClientException catch (e) {
      o
        ..busy = false
        ..error = e;
    }
    _filesChanged();
  }

  /// Send the video message recorded at [path] (D-213): an ordinary file offer through the same send as a camera's video
  /// (server first, D-181, D-187), the original bytes, described to the contact as any camera video is (its square size,
  /// its length, its first frame: `media/0`, best effort). Once the daemon has it, the take moves to [VoiceFolder] for
  /// this side's own circle, kept by the offer's message ID. A failed send stays in the outgoing list with its error.
  Future<void> sendVideoNote(String linkId, String path, {required int durationMs}) async {
    final o = OutgoingFile(localId: 'out-${++_outSeq}', linkId: linkId, path: path, at: DateTime.now());
    outgoing[o.localId] = o;
    _filesChanged();
    final started = DateTime.now();
    try {
      final addr = fileAddressOf(linkId);
      // Described while the take is surely where it was recorded
      final described = describeCameraFile(path);
      final f = await daemon.shareFile(linkId, path, to: addr.to, toAgent: addr.toAgent);
      outgoing.remove(o.localId);
      files[f.id] = f;
      _describeSent(f, described);
      await described;
      final key = f.messageId ?? f.id;
      _rememberOrigin(f.id, VoiceFolder.instance?.keepSent(path, key, durationMs: durationMs, waveform: const []) ?? path);
    } on XControlException catch (e) {
      o
        ..busy = false
        ..error = e;
      onUploadFailed(e, path, started);
    } on XClientException catch (e) {
      o
        ..busy = false
        ..error = e;
      onUploadFailed(e, path, started);
    }
    _filesChanged();
  }

  /// Received files' posters (D-165), asked once each while the window runs.
  final Map<String, Future<Uint8List?>> _posters = {};

  /// The poster of a received camera file the contact described ([FileMediaInfo.poster]): the JPEG the daemon's check
  /// rebuilt from the contact's, never the contact's bytes. `null` when there is none or the daemon refused.
  Future<Uint8List?> posterOf(FileInfo f) {
    if (!f.incoming || !(f.media?.poster ?? false)) return Future.value();
    return _posters[f.id] ??= () async {
      try {
        return await daemon.filePoster(f.id);
      } on Object catch (e) {
        debugPrint('files: ${f.id.substring(0, 8)}: no poster: $e');
        return null;
      }
    }();
  }

  void dismissOutgoing(String localId) {
    final o = outgoing.remove(localId);
    if (o != null) _releaseCopy(o);
    _filesChanged();
  }

  void _releaseCopy(OutgoingFile o) {
    if (o.staged) OutgoingStaging.instance?.release(o.path);
  }

  Future<FilePreviewReply> previewFile(String id) async {
    final r = await daemon.filePreview(id);
    files[r.file.id] = r.file;
    _filesChanged();
    return r;
  }

  /// The daemon's control protocol version (`hello_ok.proto`).
  int get daemonProto;

  bool _nameCheckWorks = true;

  /// The daemon checks a name before an accept (`file_name_check`, x-control/7); not an older daemon (it is never
  /// asked), nor one that answered the command as unknown: the rename dialog then learns that a name is taken only
  /// from the accept itself.
  bool get fileNameCheckSupported => daemonProto >= 7 && _nameCheckWorks;

  /// The daemon's answer for a file waiting for a decision, under the contact's name (ID → answer): its card says
  /// "Already in the folder: the same file" before the owner clicks. Asked once per file.
  final Map<String, FileNameCheck> sameNameChecks = {};
  final Set<String> _sameNameAsked = {};

  /// Can [id] be accepted under [name] (the contact's name when `null`)? `null`: the daemon cannot say (older than
  /// preview.8: [fileNameCheckSupported] turns off) or did not answer.
  Future<FileNameCheck?> checkFileName(String id, {String? name}) async {
    if (!fileNameCheckSupported) return null;
    try {
      return await daemon.fileNameCheck(id, name: name);
    } on XControlException catch (e) {
      if (e.code == XErrorCode.unknownCommand || e.code == XErrorCode.notImplemented) {
        _nameCheckWorks = false;
        _filesChanged();
      }
      return null;
    } on XClientException {
      return null;
    }
  }

  /// What the daemon says about [f]'s own name in the folder, for its card; the first call asks (once per file).
  FileNameCheck? sameNameCheck(FileInfo f) {
    if (!f.awaitingDecision || !fileNameCheckSupported) return null;
    if (_sameNameAsked.add(f.id)) {
      unawaited(checkFileName(f.id).then((r) {
        if (r == null) return;
        sameNameChecks[f.id] = r;
        _filesChanged();
      }));
    }
    return sameNameChecks[f.id];
  }

  /// Accept a file. Returns the daemon error or `null`. A forced accept takes the owner's [auth] (the password or one
  /// touch, D-131), or the bare [password].
  Future<Object?> acceptFile(String id,
      {String? name,
      bool force = false,
      bool allowSpecial = false,
      String? approvalId,
      String? password,
      OwnerAuth? auth}) async {
    try {
      final f = auth == null
          ? await daemon.fileAccept(id,
              name: name, force: force, allowSpecial: allowSpecial, approvalId: approvalId, password: password)
          : await ownerOp(
              auth,
              (d, pw) => d.fileAccept(id,
                  name: name, force: force, allowSpecial: allowSpecial, approvalId: approvalId, password: pw));
      files[f.id] = f;
      _forgetNameChecks();
      _filesChanged();
      return null;
    } on XClientException catch (e) {
      return e;
    }
  }

  /// Withdraw a sent file the contact has not answered (preview.5). Returns the daemon error or `null`; an older
  /// daemon (`unknown_command`) turns the offer off.
  Future<Object?> withdrawFile(FileInfo f) async {
    try {
      final w = await daemon.fileWithdraw(f.id);
      files[w.id] = w;
      _filesChanged();
      return null;
    } on XControlException catch (e) {
      if (e.code == XErrorCode.unknownCommand) {
        fileWithdrawSupported = false;
        _filesChanged();
      }
      return e;
    } on XClientException catch (e) {
      return e;
    }
  }

  /// Download a file that waits for the owner's tap (D-174: a contact kept at Limited); the download's own `file`
  /// events follow. Returns the daemon error or `null`.
  Future<Object?> fetchFile(FileInfo f) async {
    try {
      final started = await daemon.fileFetch(f.id);
      files[started.id] = started;
      _filesChanged();
      return null;
    } on XClientException catch (e) {
      return e;
    }
  }

  /// Reject a file. Returns the daemon error or `null`.
  Future<Object?> rejectFile(String id) async {
    try {
      final f = await daemon.fileReject(id);
      files[f.id] = f;
      _filesChanged();
      return null;
    } on XClientException catch (e) {
      return e;
    }
  }
}
