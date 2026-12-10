// SPDX-License-Identifier: AGPL-3.0-only
// Files in the conversation as a messenger shows them (D-UI-46). A picture is the picture: it fills its bubble at its
// own aspect ratio with rounded corners, bounded in size; its name and size show on hover and in the viewer; the
// check's state is a small badge in its corner. Pictures sent one after another form an album grid. Any other file is
// a compact row: its type icon, name, size and state in one line, a one-line snippet for text, "Saved to …" with Show
// in Finder once it is on this computer. A click opens a picture in the viewer and a file with its app; the right
// click and the ⋯ button have the rest (Open, Show in Finder, Save as…, Copy, Copy path). Only a file that still needs
// the owner's decision with something to read first (a held program, a threat, a name the daemon could not use) keeps
// its full card.
//
// What is shown of a received file is only ever the daemon's safe preview, never the original (`loadImageBytes`),
// with one exception (D-165): a camera photo or video, which the core never decodes, is shown from the original by the
// OS's decoders when [cameraOriginalOf] allows it (saved here, level 3 or above or a person kept Normal or closer,
// checked clean and parsed whole). A
// video is its poster with its length and plays in the system's player (`chat_video.dart`); on a computer without the
// OS decoders the bubble says the format cannot be shown here yet and offers the original.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show Uint8List, visibleForTesting;
import 'package:flutter/material.dart';

import '../../host/media_show.dart';
import '../../host/voice_notes.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/camera_media.dart';
import '../../state/early_play.dart';
import '../../state/file_title.dart';
import '../../state/files.dart' show StagedAttachment;
import '../../state/media.dart';
import '../../state/voice.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../files/file_actions.dart';
import '../files/file_card.dart';
import '../files/file_menu.dart';
import '../files/file_open.dart';
import '../files/image_thumbnail.dart';
import '../files/photo_thumb.dart';
import '../widgets/file_name_text.dart';
import 'message_menu.dart' show openMessageMenu;

part 'chat_video.dart';

/// How the conversation shows a file.
enum FileLook {
  /// The picture itself (alone, or in an album).
  picture,

  /// A compact row.
  row,

  /// The full card: a decision with something to read first.
  card,

  /// A camera video: its poster, its length, the system's player (D-165).
  video,

  /// A camera photo or video this device has no decoder for (Linux, Windows): said so, with the original to save.
  unsupported,

  /// A camera photo or video still on its way or waiting for the owner, which the contact described (`media/0`):
  /// a placeholder at its size with the daemon's rebuilt poster (D-165).
  mediaPending,

  /// On a phone, a photo or video whose original will not come and that this device has no picture of: "Couldn't
  /// load — tap to try again", never the file's state (D-165, as built).
  mediaFailed,

  /// A voice message: play, waveform, length and speed (D-165 as built, `voice_bubble.dart`).
  voice,

  /// A video message (D-213): a round video that plays by itself on screen (`circle_bubble.dart`).
  circle,
}

/// [f] is a photo or a video ([mediaClassOf], the one classifier).
bool isMediaFile(FileInfo f) {
  final c = mediaClassOf(f);
  return c.isPhoto || c == MediaClass.video;
}

/// The original of [f] will not come to this device: withdrawn, refused, declined, or an offer this node keeps
/// nothing of.
bool _originalGone(FileInfo f) =>
    f.withdrawn || f.state == 'refused' || f.state == 'rejected' || f.state == 'unavailable';

/// How [f] shows in the conversation.
///
/// An item this node sent is drawn from its record alone ([_sentLook], D-222): the core's record of the files it sent
/// (`files_sent`, the `share_file` reply, its `file` events), or the offer's history line from an older daemon. What
/// this window happens to remember (a preview copy made or not, the picked original still there or not, a send under
/// way) never changes what it is: a photo is a picture from the tap through delivery and after a restart, a voice
/// message its bubble, a video a video (T-9, T-23, T-25, T-26, T-27).
///
/// A received photo ([isPhotoFile], by content) is a picture whatever the state of its picture (T-27): the look never
/// depends on whether a preview exists yet or may be decoded here. What the tile shows keeps its rules: a received one
/// only its safe preview, a received camera photo only through the D-165 gate ([cameraOriginalOf]); a tile with
/// nothing it may show is a quiet photo placeholder whose tap does what the gate offers (the viewer with the file's
/// actions, or Download for a file that waits for the owner's tap), never a file row. Only a photo that needs the
/// owner's decision with something to read first keeps its card, and one waiting for the owner keeps its decision
/// under it.
FileLook fileLookOf(AppModel m, FileInfo f) {
  if (isReleaseManifest(f)) return FileLook.card;
  final sent = _sentLook(f);
  if (sent != null) return sent;
  if (f.awaitingDecision && (f.held != null || f.needsForce)) return FileLook.card;
  final photo = _photoLook(m, f);
  if (photo != null) return photo;
  // Any other file that waits for the owner's tap (a contact kept at Limited, D-174) is its row with Download
  if (f.waitsForTap) return FileLook.row;
  // A video message (D-213): a circle in every chat wherever the D-165 gate holds nothing back; one the gate holds (a
  // low level, not clean, not parsed whole) or that will not come keeps its own look
  if (isVideoNote(f) && _circleShown(m, f)) return FileLook.circle;
  // On a phone a photo or video is never a file's state (D-165, as built): one whose original will not come is
  // "Couldn't load — tap to try again"
  if (m.phone && isMediaFile(f) && _originalGone(f)) return FileLook.mediaFailed;
  if (f.state == 'refused' || f.state == 'rejected' || f.withdrawn) return FileLook.row;
  final c = m.contactById(f.linkId);
  final level = c?.trust ?? 0;
  // A voice message where this device plays them: its own bubble while the gate can still hold (level 3 and above or
  // a person kept Normal or closer, D-165 as built; not refused by the check); anything else keeps its row or card
  if (isVoiceNote(f)) {
    if (VoiceNotes.instance != null && voicePlayable(f, level: level, closeness: c?.closeness) != false) {
      return FileLook.voice;
    }
    return f.awaitingDecision ? FileLook.card : FileLook.row;
  }
  // The contact's description of a photo or video on its way: only from level 3 (D-159) or a person kept Normal or
  // closer (D-165, as built), never once the check said the file is something else, and never over a file that needs
  // reading first (above)
  final shown = level >= 3 || personMediaFrom(level, c?.closeness);
  if (f.media != null &&
      f.media!.waveform == null &&
      !f.decided &&
      shown &&
      (f.mime == null || cameraMediaOf(f) != null)) {
    return FileLook.mediaPending;
  }
  final camera = cameraMediaOf(f);
  if (camera != null) {
    // A camera file is shown only from its original, only where the gate allows; anything else keeps its row or card.
    if (cameraOriginalOf(m, f) != null) {
      if (MediaShow.instance == null) return FileLook.unsupported;
      return camera == CameraMedia.photo ? FileLook.picture : FileLook.video;
    }
    return f.awaitingDecision ? FileLook.card : FileLook.row;
  }
  if (showsThumbnail(m, f) && mediaKindOf(f) == MediaKind.image) return FileLook.picture;
  if (f.awaitingDecision) return FileLook.card;
  return FileLook.row;
}

/// How an item this node sent shows, from its record alone (D-222); `null` for a received file. What it is comes from
/// the core's own check ([FileInfo.mediaKind] through [mediaClassOf]; the type in the offer's history line from an
/// older daemon) and what this device can draw: a photo is a picture, one tile of its album (a tile with nothing it
/// can show here is a photo placeholder), a voice message its bubble where this device plays them, a video message a
/// circle, a video a video (on a computer without the OS decoders, a note that says so); anything else its row. Its
/// fate (held, declined, withdrawn) is a badge on that look ([fileStateLook]), never another look, and whether a
/// picture of it is on this device decides only what its tile shows.
FileLook? _sentLook(FileInfo f) {
  if (f.incoming) return null;
  final c = mediaClassOf(f);
  if (c.isPhoto) return FileLook.picture;
  if (isVoiceNote(f)) return VoiceNotes.instance != null ? FileLook.voice : FileLook.row;
  if (isVideoNote(f)) return FileLook.circle;
  if (c == MediaClass.video) return MediaShow.instance == null ? FileLook.unsupported : FileLook.video;
  return FileLook.row;
}

/// A received video message [f] shows as a circle while the D-165 gate can still let it be decoded: saved and passed
/// ([MediaGate.show]), or on its way or waiting for the owner from a contact whose described media may show (level 3,
/// or a person kept Normal or closer), not refused by the check.
bool _circleShown(AppModel m, FileInfo f) {
  if (_originalGone(f)) return false;
  final c = m.contactById(f.linkId);
  final level = c?.trust ?? 0;
  final closeness = c?.closeness;
  if (level < 3 && !personMediaFrom(level, closeness)) return false;
  final gate = mediaGateOf(f, level: level, closeness: closeness, saved: m.localFileOf(f) != null);
  if (gate == MediaGate.show) return true;
  if (gate != MediaGate.notSaved || f.state == 'accepted') return false;
  // Not here yet: only while its check has not refused it
  if (f.verdict != null && f.verdict != 'clean') return false;
  if (f.labels.any(mediaUnverifiedLabels.contains) || f.findings.any((x) => mediaUnverifiedLabels.contains(x.code))) {
    return false;
  }
  return true;
}

/// The look of received photo [f], or `null` when [f] is no photo or the conversation shows it otherwise.
FileLook? _photoLook(AppModel m, FileInfo f) {
  if (!isPhotoFile(f)) return null;
  // Its tile: Download on it, nothing of the photo before the tap (D-174)
  if (f.waitsForTap) return FileLook.picture;
  // Nothing will come of a refused, declined or withdrawn offer
  if (_originalGone(f)) return m.phone ? FileLook.mediaFailed : FileLook.row;
  // Waiting for the owner: the decision under its picture (or under the contact's poster of a camera photo)
  if (f.awaitingDecision) return null;
  // The contact's description of a camera photo on its way, from level 3 or a person kept Normal or closer (D-165);
  // before this device's check only the sender's type says it is one, which shapes the bubble and decodes nothing
  if (mediaClassOf(f) == MediaClass.cameraPhoto && f.media != null && !f.decided && _describedShown(m, f)) {
    return FileLook.mediaPending;
  }
  // A computer without the OS decoders says so for a camera photo it may show (D-165 §3)
  if (MediaShow.instance == null && cameraOriginalOf(m, f) != null) return FileLook.unsupported;
  return FileLook.picture;
}

/// The contact's description of a photo or video may show: level 3 (D-159) or a person kept Normal or closer (D-165).
bool _describedShown(AppModel m, FileInfo f) {
  final c = m.contactById(f.linkId);
  return (c?.trust ?? 0) >= 3 || personMediaFrom(c?.trust ?? 0, c?.closeness);
}

/// [f] can sit in an album: a photo (its picture, its placeholder, or the contact's poster while it comes) that waits
/// for nobody. Every photo of one pick is albumable on both sides, so the album's run never breaks (T-27).
bool albumable(AppModel m, FileInfo f) {
  if (f.awaitingDecision) return false;
  final look = fileLookOf(m, f);
  return look == FileLook.picture || (look == FileLook.mediaPending && isPhotoFile(f));
}

/// The photos of the conversation in [files] (oldest first), for the viewer's Previous and Next.
List<FileInfo> pictureGallery(AppModel m, Iterable<FileInfo> files) =>
    [for (final f in files) if (isPhotoFile(f) && (albumable(m, f) || fileLookOf(m, f) == FileLook.picture)) f]
      ..sort((a, b) => a.createdMs.compareTo(b.createdMs));

/// A file this node sent whose offer the contact's node confirmed it stored (the message's delivery, or its read
/// receipt, which comes after it): it is there, not "sending" any more, even before the contact saves it.
bool offerDelivered(AppModel m, FileInfo f) {
  final id = f.messageId;
  if (f.incoming || id == null) return false;
  for (final e in m.chatOf(f.linkId)) {
    if (e.id == id) return e.delivery == Delivery.delivered || e.delivery == Delivery.read;
  }
  return false;
}

/// The short state of [f] for its row and its badge: words, color, icon; `null` when there is nothing to say (a
/// received file saved, a sent picture still being offered shows no badge).
(String, Color, IconData)? fileStateLook(AppLocalizations l, AppModel m, FileInfo f) {
  // A phone never shows a person that a file was withdrawn or is still offered (D-165, as built)
  // (a sent file the contact's device has says "Delivered")
  if (m.phone &&
      (f.withdrawn || f.state == 'unavailable' || (!f.incoming && f.state == 'sent' && !offerDelivered(m, f)))) {
    return null;
  }
  final contact = m.contactById(f.linkId)?.label ?? f.contact;
  if (!f.incoming) {
    return switch (f.state) {
      'accepted' => (l.filesRowDelivered(contact), XColors.ok, Icons.done_all_rounded),
      'held' => (l.filesRowOutHeld(contact), XColors.warn, Icons.hourglass_top_rounded),
      'blocked' => (l.filesRowOutBlocked(contact), XColors.warn, Icons.gpp_maybe_outlined),
      'rejected' => (l.filesRowDeclined, XColors.textMute, Icons.do_not_disturb_on_outlined),
      'withdrawn' => (l.filesRowWithdrawn, XColors.textMute, Icons.undo_rounded),
      // The contact's device has it (its offer was delivered), the contact has not saved it yet
      _ when offerDelivered(m, f) => (l.filesRowOutDelivered, XColors.textMute, Icons.done_all_rounded),
      _ => (l.filesRowSent, XColors.textMute, Icons.schedule_rounded),
    };
  }
  return switch (f.state) {
    'offered' when f.fetchOnTap => (l.filesRowNotDownloaded, XColors.textMute, Icons.download_rounded),
    'offered' => (l.filesRowDownloading, XColors.textMute, Icons.downloading_rounded),
    'downloaded' => (l.filesRowChecking, XColors.textMute, Icons.hourglass_top_rounded),
    'checked' when f.held?.holdsByRule ?? false => (l.filesRowHeld, XColors.warn, Icons.warning_amber_rounded),
    'checked' => (l.filesRowWaiting, XColors.accent, Icons.pending_outlined),
    'accepted' => (l.filesRowSaved, XColors.ok, Icons.check_circle_outline),
    'rejected' => (l.filesRowRejected, XColors.textMute, Icons.do_not_disturb_on_outlined),
    'refused' => (refusedLabel(l, f.reason), XColors.danger, Icons.block),
    'withdrawn' => (l.filesRowWithdrawn, XColors.textMute, Icons.undo_rounded),
    _ => null,
  };
}

/// The words of [f]'s check that its picture's badge says: labels and a not-clean verdict (a clean file says nothing).
/// On a [phone] the labels are words, never their codes (D-165, as built).
String? _checkNote(AppLocalizations l, FileInfo f, {bool phone = false}) {
  if (!f.incoming) return null;
  final parts = <String>[
    if (f.verdict != null && f.verdict != 'clean') verdictLook(l, f.verdict).$1,
    if (phone && f.labels.isNotEmpty) l.filesFindingOther else ...f.labels,
  ];
  return parts.isEmpty ? null : parts.join(' · ');
}

/// The picture of a file in a box of [width] × [height]: the one photo thumbnail ([PhotoThumb.chat]), a quiet
/// placeholder before. [onNone] is what shows when there is no picture after all (the caller's fallback).
class _Picture extends StatefulWidget {
  const _Picture(this.f, {required this.width, required this.height, required this.onNone});
  final FileInfo f;
  final double width;
  final double height;
  final WidgetBuilder onNone;

  @override
  State<_Picture> createState() => _PictureState();
}

class _PictureState extends State<_Picture> {
  @override
  Widget build(BuildContext context) {
    final f = widget.f;
    return PhotoThumb.chat(
      f,
      width: widget.width,
      height: widget.height,
      imageKey: Key('chat-picture-img-${f.id.substring(0, 8)}'),
      onNone: widget.onNone,
      placeholder: (context, loading) =>
          PhotoPlaceholder(f, loading: loading && imagePreviewReady(f) && !f.waitsForTap),
    );
  }
}

/// The small round badge in a picture's corner: the check's state or the sent file's fate, said in its tooltip.
class _Badge extends StatelessWidget {
  const _Badge(this.f);
  final FileInfo f;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final state = fileStateLook(l, m, f);
    final note = _checkNote(l, f, phone: m.phone);
    // A saved received picture with nothing to note needs no badge; nor does a sent one offered or saved: its message's
    // delivery mark says sent, delivered and read, as every message's does (T-36)
    final quiet = (f.incoming && f.state == 'accepted' && note == null) ||
        (!f.incoming && (f.state == 'sent' || f.state == 'accepted'));
    if (state == null || quiet) return const SizedBox.shrink();
    final (text, color, icon) = state;
    // A sent photo the contact's node holds or blocked says its whole fate, as a sent file's card does (D-129)
    final fate = !f.incoming && (f.state == 'held' || f.state == 'blocked');
    return Tooltip(
      message: fate
          ? sentFateLines(l, f, m.contactById(f.linkId)?.label ?? f.contact).join('\n')
          : [text, ?note].join(' · '),
      child: Container(
        key: Key('chat-picture-badge-${f.id.substring(0, 8)}'),
        width: 22,
        height: 22,
        decoration: BoxDecoration(
          color: XColors.bg1.withValues(alpha: 0.92),
          shape: BoxShape.circle,
          boxShadow: [BoxShadow(color: XColors.shadow, blurRadius: 4)],
        ),
        child: Icon(note != null && f.state == 'accepted' ? Icons.info_outline_rounded : icon, size: 14, color: color),
      ),
    );
  }
}

/// What a tap on a picture does: the viewer over the conversation's pictures; [hero]: the picture flies from its
/// bubble into the viewer and back.
void _openViewer(BuildContext context, FileInfo f, List<FileInfo> gallery, {bool hero = false}) {
  final list = gallery.any((x) => x.id == f.id) ? gallery : [f];
  final index = list.indexWhere((x) => x.id == f.id);
  showImageViewer(context, [for (final x in list) viewerImageOf(x)], initialIndex: index < 0 ? 0 : index, hero: hero);
}

/// One tile of a picture: the picture, its badge, its name and size on hover, the viewer on a click, the menu on a
/// right click.
class _PictureTile extends StatefulWidget {
  const _PictureTile(this.f,
      {required this.width, required this.height, required this.gallery, required this.onNone, this.hero = false});
  final FileInfo f;
  final double width;
  final double height;
  final List<FileInfo> gallery;
  final WidgetBuilder onNone;

  /// A picture of the conversation itself (not of a grid): it carries its [pictureHeroTag] into the viewer.
  final bool hero;

  @override
  State<_PictureTile> createState() => _PictureTileState();
}

class _PictureTileState extends State<_PictureTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final f = widget.f;
    final id = f.id.substring(0, 8);
    final l = context.l;
    return FileContextMenu(
      f,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: Semantics(
          button: true,
          image: true,
          label: '${l.filesImageOpen}: ${fileTitle(f.name)}',
          // The long press is [FileContextMenu]'s: in a chat's row the message's menu (T-30, T-41), elsewhere the file's
          child: InkWell(
            key: Key('chat-picture-$id'),
            // A photo that waits for the owner's tap downloads (D-174); any other opens the viewer, which shows what
            // may be shown of it and the file's actions
            onTap: f.waitsForTap
                ? () => fetchFileFlow(context, f)
                : () => _openViewer(context, f, widget.gallery, hero: widget.hero),
            child: Stack(children: [
              if (widget.hero)
                Hero(
                  tag: pictureHeroTag(f.id),
                  child: _Picture(f, width: widget.width, height: widget.height, onNone: widget.onNone),
                )
              else
                _Picture(f, width: widget.width, height: widget.height, onNone: widget.onNone),
              Positioned(top: 6, right: 6, child: _Badge(f)),
              if (_hover)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: Container(
                    key: Key('chat-picture-caption-$id'),
                    padding: const EdgeInsets.fromLTRB(8, 16, 4, 4),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Color(0x00000000), Color(0xA6000000)],
                      ),
                    ),
                    child: Row(children: [
                      Expanded(
                        // The name is contact data: plain text.
                        child: FileNameText(fileTitle(f.name),
                            suffix: ' · ${fileSizeLabel(f.size)}', style: XText.meta.copyWith(color: Colors.white)),
                      ),
                      FileMenuButton(f, color: Colors.white, size: 16),
                    ]),
                  ),
                ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// A single picture in the conversation, at its own aspect ratio within the bubble's bounds; the decision buttons
/// under it while the owner (or the contact's level) still has to accept it. No picture after all (a file accepted
/// by an older version has none): the compact row instead.
class ChatPicture extends StatefulWidget {
  const ChatPicture(this.f, {super.key, required this.gallery, this.maxWidth = 320});
  final FileInfo f;
  final List<FileInfo> gallery;
  final double maxWidth;

  @override
  State<ChatPicture> createState() => _ChatPictureState();
}

/// Picture sizes already seen (file ID → pixels), so a rebuilt row keeps its size instead of jumping.
final _sizes = <String, (int, int)>{};

class _ChatPictureState extends State<ChatPicture> {
  (int, int)? _size;
  late Future<Uint8List?> _future;

  @override
  void initState() {
    super.initState();
    _size = _sizes[widget.f.id];
    _future = _load();
  }

  @override
  void didUpdateWidget(covariant ChatPicture old) {
    super.didUpdateWidget(old);
    if (old.f.id != widget.f.id || old.f.state != widget.f.state) _future = _load();
  }

  Future<Uint8List?> _load() async {
    final b = await loadImageBytes(context, widget.f);
    final s = b == null ? null : imageSizeOf(b);
    if (s != null && s != _size) {
      _sizes[widget.f.id] = s;
      if (mounted) setState(() => _size = s);
    }
    return b;
  }

  @override
  Widget build(BuildContext context) {
    final f = widget.f;
    final m = AppScope.of(context);
    final level = m.contactById(f.linkId)?.trust ?? 0;
    return FutureBuilder<Uint8List?>(
      future: _future,
      builder: (context, s) {
        // No picture to show (an older version kept none, the gate allows none here): still the photo's tile, a quiet
        // placeholder that opens the viewer with the file's actions, never a file row (T-27)
        final none = s.connectionState == ConnectionState.done && s.data == null && imagePreviewReady(f);
        final media = f.media;
        final described = media != null && media.width > 0 && media.height > 0 ? (media.width, media.height) : null;
        final size = _size ?? described;
        final (w, h) = inlineSize(size, maxW: widget.maxWidth, maxH: widget.maxWidth);
        return Column(
          key: Key(none ? 'chat-picture-none-${f.id.substring(0, 8)}' : 'chat-picture-box-${f.id.substring(0, 8)}'),
          crossAxisAlignment: f.incoming ? CrossAxisAlignment.start : CrossAxisAlignment.end,
          mainAxisSize: MainAxisSize.min,
          children: [
            _Framed(
              child: _PictureTile(f,
                  width: w,
                  height: h,
                  gallery: widget.gallery,
                  hero: true,
                  onNone: (_) => SizedBox(width: w, height: h, child: PhotoPlaceholder(f))),
            ),
            if (f.awaitingDecision) ...[
              const SizedBox(height: 8),
              Text(levelRuleLabel(context.l, level), style: XText.meta),
              const SizedBox(height: 8),
              FileDecisionButtons(f, level: level),
            ],
          ],
        );
      },
    );
  }
}

/// One tile of an album ([ChatAlbum]): every chat draws its photos through these, so a pick of photos is the same
/// album in a one-to-one chat, Support, an agent's chat, a group and Note to Self.
sealed class AlbumItem {
  const AlbumItem();

  /// Unique within the album.
  String get id;
}

/// A file of the chat (sent or received), drawn as [fileLookOf] allows: its picture, or its placeholder.
final class AlbumFile extends AlbumItem {
  const AlbumFile(this.f);
  final FileInfo f;
  @override
  String get id => f.id;
}

/// A photo of a Send under way (T-26), from the owner's own file with its sending mark.
final class AlbumSending extends AlbumItem {
  const AlbumSending(this.a);
  final StagedAttachment a;
  @override
  String get id => a.id;
}

/// A photo whose record this window does not have yet (a group's file message before the daemon lists it): a quiet
/// tile at its place, so the album does not wait for it to form.
final class AlbumWaiting extends AlbumItem {
  const AlbumWaiting(this.id);
  @override
  final String id;
}

/// A photo kept on this device by its own path (Note to Self), shown from that file; [viewer] is the chat's pictures
/// for the viewer. Its long press is the row's menu for this photo's note ([openMessageMenu] with its [id]).
final class AlbumLocal extends AlbumItem {
  const AlbumLocal({required this.id, required this.path, required this.viewer});
  @override
  final String id;
  final String path;
  final List<ViewerImage> viewer;
}

/// Photos sent together, as one grid: the first row wider when the count does not divide (see [albumRows]); a larger
/// album than [albumShown] draws its first ones with "+N" over the last (D-228); each tile opens the one viewer over
/// the whole conversation, where every photo of the album is. The pictures of a Send under way ([sending], of the chat
/// [linkId]) are its last tiles, each from the owner's own file with its sending mark (T-26). [ChatAlbum.items] draws
/// any mix of [AlbumItem]s: a group's photos still on their way, a note's photos.
class ChatAlbum extends StatelessWidget {
  ChatAlbum(List<FileInfo> files,
      {super.key,
      required this.gallery,
      List<StagedAttachment> sending = const [],
      this.linkId = '',
      this.width = 320,
      this.gap = 2})
      : items = [for (final f in files) AlbumFile(f), for (final a in sending) AlbumSending(a)];

  const ChatAlbum.items(this.items,
      {super.key, this.gallery = const [], this.linkId = '', this.width = 320, this.gap = 2});

  final List<AlbumItem> items;
  final List<FileInfo> gallery;
  final String linkId;
  final double width;
  final double gap;

  /// The chat's files among the tiles, in order.
  List<FileInfo> get files => [for (final i in items) if (i is AlbumFile) i.f];

  /// The photos of a Send under way among the tiles, in order.
  List<StagedAttachment> get sending => [for (final i in items) if (i is AlbumSending) i.a];

  Widget _tile(AlbumItem item, double w, double h) => switch (item) {
        AlbumFile(:final f) =>
          _PictureTile(f, width: w, height: h, gallery: gallery, hero: true, onNone: (_) => PhotoPlaceholder(f)),
        AlbumSending(:final a) => SendingTile(linkId, a, width: w, height: h),
        AlbumWaiting(:final id) => SizedBox(
            key: Key('chat-album-waiting-$id'),
            width: w,
            height: h,
            child: const PhotoPlaceholder(null, loading: true)),
        final AlbumLocal x => _LocalPictureTile(x, width: w, height: h),
      };

  /// A photo of a Send under way that did not go: its Retry and Remove are on its own tile.
  static bool _failed(AlbumItem x) => x is AlbumSending && !x.a.busy && x.a.error != null;

  @override
  Widget build(BuildContext context) {
    // A Send with a photo that did not go draws every tile, so no failed photo hides behind "+N"
    final shown = items.any(_failed) ? items.length : albumTiles(items.length);
    final more = items.length - shown;
    final rows = albumRows(shown);
    var i = 0;
    final first = items.isEmpty ? '' : items.first.id;
    final short = first.length > 8 ? first.substring(0, 8) : first;
    // Narrower room than the album's width (selection mode's circle beside it on a phone, T-41): the album is drawn
    // smaller, as a whole, never cut or overflowing
    return FittedBox(
      fit: BoxFit.scaleDown,
      child: _Framed(
        key: Key(items.firstOrNull is AlbumSending
            ? 'chat-album-sending-$first'
            : 'chat-album-$short'),
        child: SizedBox(
          width: width,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            for (var r = 0; r < rows.length; r++) ...[
              if (r > 0) SizedBox(height: gap),
              Builder(builder: (context) {
                final n = rows[r];
                final tileW = (width - gap * (n - 1)) / n;
                final tileH = n == 1 ? width * 0.62 : tileW;
                final start = i;
                i += n;
                return Row(children: [
                  for (var k = start; k < start + n; k++) ...[
                    if (k > start) SizedBox(width: gap),
                    if (more > 0 && k == shown - 1)
                      _MoreTile(_tile(items[k], tileW, tileH), more: more, key: Key('chat-album-more-$short'))
                    else
                      _tile(items[k], tileW, tileH),
                  ],
                ]);
              }),
            ],
          ]),
        ),
      ),
    );
  }
}

/// The last tile of a large album with the count of the photos not drawn over it (D-228): the tile under it still
/// takes the tap and opens the viewer at its photo, from where a swipe reaches every one.
class _MoreTile extends StatelessWidget {
  const _MoreTile(this.tile, {super.key, required this.more});
  final Widget tile;
  final int more;

  @override
  Widget build(BuildContext context) => Stack(children: [
        tile,
        Positioned.fill(
          child: IgnorePointer(
            child: ColoredBox(
              color: const Color(0x8C000000),
              child: Center(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text('+$more',
                      semanticsLabel: context.l.chatAlbumMore(more),
                      style: XText.title.copyWith(color: Colors.white, fontSize: 28, fontWeight: FontWeight.w600)),
                ),
              ),
            ),
          ),
        ),
      ]);
}

/// A note's photo in an album: the file on this device, the one viewer over the chat's photos on a tap.
class _LocalPictureTile extends StatelessWidget {
  const _LocalPictureTile(this.x, {required this.width, required this.height});
  final AlbumLocal x;
  final double width;
  final double height;

  @override
  Widget build(BuildContext context) {
    final index = x.viewer.indexWhere((v) => v.id == x.id);
    return Semantics(
      button: true,
      image: true,
      label: context.l.filesImageOpen,
      child: GestureDetector(
        key: Key('chat-album-local-${x.id}'),
        onTap: () => unawaited(showImageViewer(context, x.viewer, initialIndex: index < 0 ? 0 : index)),
        // The row's one menu, lifting the whole album, for this photo's note (T-41)
        onLongPressStart: (d) => unawaited(openMessageMenu(context, d.globalPosition, member: x.id)),
        onSecondaryTapUp: (d) => unawaited(openMessageMenu(context, d.globalPosition, member: x.id)),
        child: PhotoThumb.file(x.path,
            width: width, height: height, placeholder: (_, loading) => PhotoPlaceholder(null, loading: loading)),
      ),
    );
  }
}

/// A photo's tile with nothing to show yet or here (T-27): a quiet box with a photo mark, never the file's name or a
/// row. A spinner while its picture is being read; the contact's rebuilt poster when they described it
/// (D-165, from level 3 or a person kept Normal or closer); Download on a photo that waits for the owner's tap (D-174).
class PhotoPlaceholder extends StatelessWidget {
  const PhotoPlaceholder(this.f, {super.key, this.loading = false});
  final FileInfo? f;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final f = this.f;
    final m = AppScope.maybeOf(context);
    final poster = f != null && m != null && f.media != null && !f.waitsForTap && _describedShown(m, f);
    final Widget mark;
    if (f != null && f.waitsForTap) {
      mark = Container(
        width: 40,
        height: 40,
        decoration: const BoxDecoration(color: Color(0x8C000000), shape: BoxShape.circle),
        child: const Icon(Icons.download_rounded, size: 22, color: Colors.white),
      );
    } else if (loading) {
      mark = SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(strokeWidth: 2, color: poster ? Colors.white : XColors.textMute));
    } else {
      mark = Icon(Icons.image_outlined, size: 24, color: XColors.textMute);
    }
    return ColoredBox(
      key: f == null ? null : Key('chat-photo-placeholder-${f.id.substring(0, 8)}'),
      color: XColors.bg2,
      child: Stack(fit: StackFit.expand, children: [
        if (poster)
          FutureBuilder<Uint8List?>(
            future: m.posterOf(f),
            builder: (context, s) => s.data == null
                ? const SizedBox.shrink()
                : Image.memory(s.data!,
                    key: Key('chat-media-poster-${f.id.substring(0, 8)}'),
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                    errorBuilder: (_, _, _) => const SizedBox.shrink()),
          ),
        Center(child: mark),
      ]),
    );
  }
}

/// A picture of a Send under way, as messengers show it (T-26): the picture from the owner's own file (the staged
/// copy; a camera photo through the OS's decoder) with a mark in its middle: a ring while it goes, with ✕ while it
/// waits its turn (Cancel sending takes it out); one that did not go has a red mark that offers Retry and Remove, and
/// says why across its foot.
class SendingTile extends StatelessWidget {
  SendingTile(this.linkId, this.a, {required this.width, required this.height})
      : super(key: Key('chat-sending-${a.id}'));
  final String linkId;
  final StagedAttachment a;
  final double width;
  final double height;

  bool get _failed => !a.busy && a.error != null;

  Future<void> _failedMenu(BuildContext context) async {
    final l = context.l;
    final m = AppScope.read(context);
    final box = context.findRenderObject();
    final overlay = Overlay.of(context).context.findRenderObject();
    if (box is! RenderBox || overlay is! RenderBox) return;
    final at = box.localToGlobal(box.size.center(Offset.zero), ancestor: overlay);
    final choice = await showMenu<bool>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, overlay.size.width - at.dx, overlay.size.height - at.dy),
      items: [
        PopupMenuItem(key: Key('chat-sending-retry-${a.id}'), value: true, child: Text(l.filesRetry)),
        PopupMenuItem(key: Key('chat-sending-remove-${a.id}'), value: false, child: Text(l.composerAttachmentRemove)),
      ],
    );
    if (choice == true) {
      unawaited(m.sendStaged(linkId, only: a));
    } else if (choice == false) {
      m.unstage(linkId, a);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final failed = _failed;
    final words = failed ? describeFileError(l, a.error) : l.composerAttachmentSending;
    final placeholder = ColoredBox(
      color: XColors.bg2,
      child: Center(child: Icon(Icons.image_outlined, size: 24, color: XColors.textMute)),
    );
    final Widget mark;
    if (failed) {
      mark = Tooltip(
        message: words,
        child: Material(
          color: XColors.danger,
          shape: const CircleBorder(),
          child: InkWell(
            key: Key('chat-sending-failed-${a.id}'),
            customBorder: const CircleBorder(),
            onTap: () => _failedMenu(context),
            child: const SizedBox.square(
              dimension: 32,
              child: Icon(Icons.priority_high_rounded, size: 20, color: Colors.white),
            ),
          ),
        ),
      );
    } else {
      // Its turn has not come yet: the ✕ in the ring takes it out before it goes
      final waiting = !a.busy;
      mark = Container(
        width: 40,
        height: 40,
        decoration: const BoxDecoration(color: Color(0x8C000000), shape: BoxShape.circle),
        child: Stack(alignment: Alignment.center, children: [
          const SizedBox(
            width: 30,
            height: 30,
            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
          ),
          if (waiting)
            Tooltip(
              message: l.filesWithdraw,
              child: InkWell(
                key: Key('chat-sending-cancel-${a.id}'),
                customBorder: const CircleBorder(),
                onTap: () => AppScope.read(context).unstage(linkId, a),
                child: const SizedBox.square(
                  dimension: 28,
                  child: Icon(Icons.close_rounded, size: 16, color: Colors.white),
                ),
              ),
            ),
        ]),
      );
    }
    // The one photo thumbnail (T-33): a HEIC through the OS, a picture by the engine, both at the tile's size
    final picture = PhotoThumb.file(a.file.path,
        media: a.media,
        size: a.size,
        width: width,
        height: height,
        imageKey: Key('chat-sending-img-${a.id}'),
        placeholder: (_, _) => placeholder);
    return Semantics(
      image: true,
      label: '$words: ${a.name}',
      child: SizedBox(
        width: width,
        height: height,
        child: Stack(fit: StackFit.expand, children: [
          picture,
          if (!failed) ColoredBox(color: XColors.bg1.withValues(alpha: 0.25)),
          Center(child: Material(type: MaterialType.transparency, child: mark)),
          if (failed)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                padding: const EdgeInsets.fromLTRB(8, 12, 8, 4),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0x00000000), Color(0xB3000000)],
                  ),
                ),
                child: Text(words,
                    key: Key('chat-sending-error-${a.id}'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: XText.meta.copyWith(color: Colors.white)),
              ),
            ),
        ]),
      ),
    );
  }
}

/// A picture as a square [side] wide (cover), with the same hover caption, badge, viewer and menu as in the
/// conversation: the grids of Media and files and of the Files screen. No picture to show: its type icon and name.
class PictureSquare extends StatelessWidget {
  const PictureSquare(this.f, {super.key, required this.side, required this.gallery});
  final FileInfo f;
  final double side;
  final List<FileInfo> gallery;

  @override
  Widget build(BuildContext context) => ClipRRect(
        key: Key('picture-square-${f.id.substring(0, 8)}'),
        borderRadius: BorderRadius.circular(XRadius.m),
        child: _PictureTile(f,
            width: side,
            height: side,
            gallery: gallery,
            onNone: (_) => PhotoPlaceholder(f)),
      );
}

/// Rounded corners and a hairline edge, so that a white picture on the light theme still reads as a picture.
class _Framed extends StatelessWidget {
  const _Framed({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(XRadius.bubble),
          border: Border.all(color: XColors.line),
        ),
        child: ClipRRect(borderRadius: BorderRadius.circular(XRadius.bubble), child: child),
      );
}

/// One-line snippets of received text files (file ID → the first line of the safe preview), fetched once each.
final _snippets = <String, String?>{};
final _snippetJobs = <String, Future<String?>>{};

Future<String?> _snippetOf(BuildContext context, FileInfo f) {
  if (_snippets.containsKey(f.id)) return Future.value(_snippets[f.id]);
  final m = AppScope.read(context);
  return _snippetJobs[f.id] ??= () async {
    String? s;
    try {
      s = snippetOf((await m.previewFile(f.id)).preview?.text);
    } on Object {
      s = null;
    }
    _snippets[f.id] = s;
    return s;
  }();
}

/// A file as a compact row: type icon, name, size and state in one line; under it a text file's first line, "Saved to
/// …" with Show in Finder, or why a sent file waits. A click opens the file with its app when it is on this computer,
/// else its safe preview.
class FileRowCompact extends StatefulWidget {
  const FileRowCompact(this.f,
      {super.key, this.showContact = false, this.maxWidth = 440, this.bubble = false, this.meta});
  final FileInfo f;
  final bool showContact;
  final double maxWidth;

  /// In a chat the row is a message bubble, on one of the two fills of every bubble (XBubble, D-UI-49); a sent file's
  /// fate that needs words (held, declined) goes under the bubble, as a text's failure does.
  final bool bubble;

  /// In a person's chat: the message's time and delivery ([MessageMeta], T-36), in the bubble's bottom right corner.
  final Widget? meta;

  @override
  State<FileRowCompact> createState() => _FileRowCompactState();
}

class _FileRowCompactState extends State<FileRowCompact> {
  Future<String?>? _snippet;

  @override
  void initState() {
    super.initState();
    _askSnippet();
  }

  @override
  void didUpdateWidget(covariant FileRowCompact old) {
    super.didUpdateWidget(old);
    if (old.f.state != widget.f.state) _askSnippet();
  }

  void _askSnippet() {
    final f = widget.f;
    final readable = f.incoming && (f.state == 'checked' || f.state == 'accepted') && f.verdict != 'threat';
    if (readable && mediaKindOf(f) == MediaKind.text) _snippet = _snippetOf(context, f);
  }

  /// The one tap of every file (`openFile`, D-220): Quick Look on a phone behind the gate, its app or the safe preview
  /// on a computer.
  Future<void> _tap(BuildContext context) => openFile(context, widget.f);

  @override
  Widget build(BuildContext context) {
    final f = widget.f;
    final l = context.l;
    final m = AppScope.of(context);
    final id = f.id.substring(0, 8);
    final state = fileStateLook(l, m, f);
    final saved = m.localFileOf(f);
    // The second line: what the card would say about the state (the same words and keys), "Saved to …" with Show in
    // Finder, Cancel sending, or a text file's first line.
    final plainSaved = f.incoming && f.state == 'accepted' && !f.renamed && !f.duplicate;
    final quiet = (!f.incoming && f.state == 'sent') ||
        (f.incoming && f.state == 'refused') ||
        (plainSaved && (saved != null || m.phone));
    final note = quiet ? null : FileStatusNote.of(context, f);
    final second = <Widget>[
      ?note,
      // A phone has no folders to show: no path, no Show in folder (D-165, as built)
      if (f.incoming && f.state == 'accepted' && saved != null && !m.phone) _SavedTo(f, saved),
      if (!f.incoming && f.state == 'sent' && m.fileWithdrawSupported && !offerDelivered(m, f)) _CancelSending(f),
      if (f.waitsForTap) FetchOnTap(f),
      if (note == null && _snippet != null)
        FutureBuilder<String?>(
          future: _snippet,
          builder: (context, s) => s.data == null
              ? const SizedBox.shrink()
              : Text(s.data!,
                  key: Key('file-row-snippet-$id'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: XText.monoSmall.copyWith(color: XColors.textDim)),
        ),
    ];
    // The note already says the fate of a sent file, and a received file's decision: no short state beside the name.
    // In a chat the delivery mark says a sent file's "sent" and "delivered" (T-36): no second mark beside the name.
    final meta = widget.meta;
    final bubble = widget.bubble;
    final mine = bubble && !f.incoming;
    final saysDelivery = meta != null && !f.incoming && (f.state == 'sent' || f.state == 'accepted');
    final shownState = (note != null && !(f.incoming && f.state == 'accepted')) || saysDelivery ? null : state;
    final ink = mine ? XColors.outText : XColors.text;
    final soft = mine ? XColors.outMeta : (bubble ? XColors.inMeta : XColors.textMute);
    final row = FileContextMenu(
      f,
      child: Container(
        key: Key('file-row-$id'),
        constraints: BoxConstraints(maxWidth: widget.maxWidth),
        decoration: !bubble
            ? xPanel(fill: XColors.bg1, radius: XRadius.l, border: XColors.line)
            : BoxDecoration(color: XBubble.fill(mine: mine), borderRadius: BorderRadius.circular(XRadius.bubble)),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            borderRadius: BorderRadius.circular(bubble ? XRadius.bubble : XRadius.l),
            onTap: () => _tap(context),
            child: Padding(
              padding: EdgeInsets.fromLTRB(8, 4, 0, meta == null ? 4 : 8),
              child: Column(crossAxisAlignment: CrossAxisAlignment.end, mainAxisSize: MainAxisSize.min, children: [
                Row(children: [
                  Container(
                    width: 32,
                    height: 32,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                        color: mine ? XColors.outText.withValues(alpha: 0.2) : XColors.accentSoft,
                        borderRadius: BorderRadius.circular(XRadius.m)),
                    child: Icon(fileIcon(f), color: mine ? XColors.outText : XColors.accent, size: 18),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child:
                        Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                      Row(children: [
                        // The name is contact data: one line, no markup. Its title, not its format (D-220), cut in the
                        // middle so its end shows.
                        Flexible(
                          child: FileNameText(fileTitle(f.name),
                              textKey: Key('file-row-name-$id'),
                              style: XText.body.copyWith(fontWeight: FontWeight.w600, color: ink)),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          [
                            // A voice message where it is a row (a computer, a gate that holds it): its length first,
                            // as the chat list says it (D-218)
                            if (isVoiceNote(f) && (f.media?.durationMs ?? 0) > 0) durationLabel(f.media!.durationMs!),
                            fileSizeLabel(f.size),
                            if (widget.showContact) f.incoming ? l.filesFrom(f.contact) : l.filesTo(f.contact),
                          ].join(' · '),
                          key: Key('file-row-size-$id'),
                          style: XText.meta.copyWith(color: soft),
                        ),
                        if (shownState != null) ...[
                          const SizedBox(width: 8),
                          Icon(shownState.$3, size: 13, color: mine ? soft : shownState.$2),
                          const SizedBox(width: 4),
                          Flexible(
                            child: Text(shownState.$1,
                                key: Key('file-row-state-$id'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: XText.meta.copyWith(color: mine ? soft : shownState.$2)),
                          ),
                        ],
                      ]),
                      if (!mine)
                        for (final w in second) Padding(padding: const EdgeInsets.only(top: 2), child: w),
                    ]),
                  ),
                  FileMenuButton(f, color: mine ? XColors.outText : null),
                ]),
                if (meta != null) Padding(padding: const EdgeInsets.only(right: 12), child: meta),
              ]),
            ),
          ),
        ),
      ),
    );
    if (!mine || second.isEmpty) return row;
    return Column(crossAxisAlignment: CrossAxisAlignment.end, mainAxisSize: MainAxisSize.min, children: [
      row,
      for (final w in second) Padding(padding: const EdgeInsets.only(top: 4, right: 4), child: w),
    ]);
  }
}

/// "Cancel sending" under a sent file the contact has not answered (preview.5), and for a contact whose node cannot
/// delete its copy, what that means.
class _CancelSending extends StatelessWidget {
  const _CancelSending(this.f);
  final FileInfo f;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final c = AppScope.of(context).contactById(f.linkId);
    return Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 8, children: [
      TextButton(
        key: Key('file-withdraw-${f.id.substring(0, 8)}'),
        style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 4), minimumSize: const Size(0, 22),
            visualDensity: VisualDensity.compact, textStyle: XText.meta),
        onPressed: () => withdrawFileFlow(context, f),
        child: Text(l.filesWithdraw),
      ),
      if (c != null && !c.peerFileWithdraw) Text(l.filesWithdrawOldContact, style: XText.meta),
    ]);
  }
}

/// "Saved to ~/Desktop/report.pdf" and Show in Finder, for a received file on this computer.
class _SavedTo extends StatelessWidget {
  const _SavedTo(this.f, this.path);
  final FileInfo f;
  final String path;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final id = f.id.substring(0, 8);
    return Row(children: [
      Flexible(
        child: Text(l.filesSavedTo(shortPath(path, home: Platform.environment['HOME'])),
            key: Key('file-saved-to-$id'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: XText.meta.copyWith(color: XColors.textDim)),
      ),
      TextButton(
        key: Key('file-saved-reveal-$id'),
        style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 4), minimumSize: const Size(0, 22),
            visualDensity: VisualDensity.compact, textStyle: XText.meta),
        onPressed: () => runFileAction(context, f, FileAction.reveal),
        child: Text(Platform.isMacOS ? l.filesShowInFinder : l.filesShowInFolder),
      ),
    ]);
  }
}
