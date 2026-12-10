// SPDX-License-Identifier: AGPL-3.0-only
// A camera video in the conversation (D-165), as iMessage and WhatsApp show one: its first frame at the video's own
// aspect ratio, a play button, its length and an HDR mark; a tap plays it in the system's full-screen player
// (`MediaShow.play`), which shows HDR as HDR where the screen can. The poster and the length come from the OS's
// decoders over the original, only where [cameraOriginalOf] allows; a contact's poster only from the OS's thumbnail
// service in a process of its own where there is one (D-226), with the length the file's record has. A video the OS cannot open says so and keeps its
// actions (the original is still there to save). On a computer without the OS decoders, camera photos and videos say
// that the format cannot be shown here yet and offer the original. A photo or video still on its way, which the
// contact described (`media/0`), is a placeholder at its size with the poster the daemon's check rebuilt, its state,
// a video's length, and the decision buttons when it waits for the owner. A described video from a contact at level 3
// and above has a play button there (D-166): the daemon checks its index, then the system's player reads the daemon's
// verified ranges while the rest arrives; a video that cannot play early says it plays once it has arrived.

part of 'chat_media.dart';

/// The longer side of a video's poster.
const videoPosterPixels = 960;

/// Posters by file ID (and the original's path), asked once each.
final _videoRenders = <String, Future<MediaRender?>>{};

/// For tests only: forget the posters asked for.
@visibleForTesting
void clearVideoRendersForTest() => _videoRenders.clear();

Future<MediaRender?> _videoRender(String id, String path) {
  final show = MediaShow.instance;
  if (show == null) return Future.value();
  return _videoRenders['$id:$path'] ??= () async {
    try {
      return await show.video(path, maxPixels: videoPosterPixels);
    } on MediaShowException catch (e) {
      debugPrint('files: ${id.substring(0, 8)}: the video: $e');
      return null;
    }
  }();
}

/// A contact's video's poster from the OS's out-of-process thumbnail service (D-226), never the in-process decoder: its
/// shape is the thumbnail's, its length what the file's record says (the contact's description, or this node's own
/// check), no HDR mark. A thumbnail that fails leaves an empty poster with the play button: the video may still play.
Future<MediaRender?> _receivedVideoRender(FileInfo f, String path, OsThumbnails thumbs) {
  final ms = f.media?.durationMs;
  return _videoRenders['in:${f.id}:$path'] ??= () async {
    try {
      final t = await thumbs.thumbnail(path, maxPixels: videoPosterPixels);
      // Its shape at the poster's size: a thumbnail of a small video is small, the bubble is not
      final k = videoPosterPixels / math.max(1, math.max(t.width, t.height));
      return MediaRender(
          bytes: t.bytes, width: (t.width * k).round(), height: (t.height * k).round(), durationMs: ms);
    } on MediaShowException catch (e) {
      debugPrint('files: ${f.id.substring(0, 8)}: the video\'s thumbnail: $e');
      final w = f.media?.width ?? 0, h = f.media?.height ?? 0;
      return MediaRender(
          bytes: Uint8List(0), width: w > 0 && h > 0 ? w : 16, height: w > 0 && h > 0 ? h : 9, durationMs: ms);
    }
  }();
}

/// A camera video's bubble: the poster, play, the length; the decision buttons are never needed here (only a saved
/// file shows as a video).
class ChatVideo extends StatefulWidget {
  const ChatVideo(this.f, {super.key, this.maxWidth = 320});
  final FileInfo f;
  final double maxWidth;

  @override
  State<ChatVideo> createState() => _ChatVideoState();
}

class _ChatVideoState extends State<ChatVideo> {
  Future<MediaRender?>? _future;
  String? _path;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ask();
  }

  @override
  void didUpdateWidget(covariant ChatVideo old) {
    super.didUpdateWidget(old);
    if (old.f.id != widget.f.id || old.f.state != widget.f.state) _ask();
  }

  void _ask() {
    final path = cameraOriginalOf(AppScope.read(context), widget.f);
    if (path == _path && _future != null) return;
    _path = path;
    final thumbs = widget.f.incoming ? OsThumbnails.instance : null;
    _future = path == null
        ? Future.value()
        : thumbs != null
            ? _receivedVideoRender(widget.f, path, thumbs)
            : _videoRender(widget.f.id, path);
  }

  Future<void> _play() async {
    final path = _path;
    final show = MediaShow.instance;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final failed = context.l.mediaVideoFailed;
    if (path == null || show == null) return;
    try {
      await show.play(path, title: widget.f.name);
    } on MediaShowException catch (e) {
      debugPrint('files: ${widget.f.id.substring(0, 8)}: play: $e');
      messenger?.showSnackBar(SnackBar(content: Text(failed), duration: const Duration(seconds: 3)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final f = widget.f;
    final id = f.id.substring(0, 8);
    return FutureBuilder<MediaRender?>(
      future: _future,
      builder: (context, s) {
        final r = s.data;
        if (s.connectionState == ConnectionState.done && r == null) return _VideoFailed(f);
        if (r != null) _sizes[f.id] = (r.width, r.height);
        final (w, h) = inlineSize(_sizes[f.id], maxW: widget.maxWidth, maxH: widget.maxWidth);
        return FileContextMenu(
          f,
          child: _Framed(
            key: Key('chat-video-$id'),
            child: SizedBox(
              width: w,
              height: h,
              child: r == null
                  ? ColoredBox(
                      color: XColors.bg2,
                      child: const Center(
                          child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))),
                    )
                  : _videoFace(context,
                      key: 'chat-video',
                      id: id,
                      r: r,
                      width: w,
                      label: '${context.l.mediaPlayVideo}: ${f.name}',
                      onTap: _play,
                      extra: [
                        Positioned(top: 6, right: 6, child: _Badge(f)),
                        Positioned(right: 0, bottom: 0, child: FileMenuButton(f, color: Colors.white, size: 16)),
                      ]),
            ),
          ),
        );
      },
    );
  }
}

/// A video's face over its poster: the first frame, a play button, its length and an HDR mark; a tap plays it.
/// [key] names its widgets (`<key>-play-<id>`, `<key>-poster-<id>`, `<key>-length-<id>`, `<key>-hdr-<id>`).
Widget _videoFace(BuildContext context,
    {required String key,
    required String id,
    required MediaRender r,
    required double width,
    required String label,
    required VoidCallback onTap,
    List<Widget> extra = const []}) {
  final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2;
  return Semantics(
    button: true,
    label: label,
    child: InkWell(
      key: Key('$key-play-$id'),
      onTap: onTap,
      child: Stack(fit: StackFit.expand, children: [
        if (r.bytes.isEmpty)
          ColoredBox(key: Key('$key-no-poster-$id'), color: XColors.bg2)
        else
          Image.memory(
            r.bytes,
            key: Key('$key-poster-$id'),
            fit: BoxFit.cover,
            gaplessPlayback: true,
            filterQuality: FilterQuality.medium,
            cacheWidth: (width * dpr).round(),
            errorBuilder: (_, _, _) => ColoredBox(color: XColors.bg2),
          ),
        Center(
          child: Container(
            width: 48,
            height: 48,
            decoration: const BoxDecoration(color: Color(0x73000000), shape: BoxShape.circle),
            child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 32),
          ),
        ),
        if (r.durationMs != null)
          Positioned(left: 8, bottom: 8, child: _Pill(durationLabel(r.durationMs!), key: Key('$key-length-$id'))),
        if (r.hdr) Positioned(left: 8, top: 8, child: _Pill(context.l.mediaHdr, key: Key('$key-hdr-$id'))),
        ...extra,
      ]),
    ),
  );
}

/// A video the owner has as a file at [path] with no chat file record of its own (a note's, D-216): the same face as
/// [ChatVideo], a tap plays it in the system's player; [fallback] where the OS cannot open it.
class PathVideo extends StatefulWidget {
  const PathVideo(
      {super.key, required this.id, required this.path, required this.name, required this.fallback, this.maxWidth = 260});
  final String id;
  final String path;
  final String name;
  final Widget fallback;
  final double maxWidth;

  @override
  State<PathVideo> createState() => _PathVideoState();
}

class _PathVideoState extends State<PathVideo> {
  late Future<MediaRender?> _future = _videoRender(widget.id, widget.path);

  @override
  void didUpdateWidget(covariant PathVideo old) {
    super.didUpdateWidget(old);
    if (old.id != widget.id || old.path != widget.path) _future = _videoRender(widget.id, widget.path);
  }

  Future<void> _play() async {
    final show = MediaShow.instance;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final failed = context.l.mediaVideoFailed;
    if (show == null) return;
    try {
      await show.play(widget.path, title: widget.name);
    } on MediaShowException catch (e) {
      debugPrint('notes: play: $e');
      messenger?.showSnackBar(SnackBar(content: Text(failed), duration: const Duration(seconds: 3)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.id.length > 8 ? widget.id.substring(0, 8) : widget.id;
    return FutureBuilder<MediaRender?>(
      future: _future,
      builder: (context, s) {
        final r = s.data;
        if (s.connectionState == ConnectionState.done && r == null) return widget.fallback;
        if (r != null) _sizes[widget.id] = (r.width, r.height);
        final (w, h) = inlineSize(_sizes[widget.id], maxW: widget.maxWidth, maxH: widget.maxWidth);
        return _Framed(
          key: Key('path-video-$id'),
          child: SizedBox(
            width: w,
            height: h,
            child: r == null
                ? ColoredBox(color: XColors.bg2)
                : _videoFace(context,
                    key: 'path-video',
                    id: id,
                    r: r,
                    width: w,
                    label: '${context.l.mediaPlayVideo}: ${widget.name}',
                    onTap: _play),
          ),
        );
      },
    );
  }
}

/// A video the owner is about to send (the send review): its first frame and its length from the OS's decoders, never
/// its file name as a headline; a tap plays it in the system's player. [thumb]: a square tile of the review's strip,
/// the frame cut to fill it with the length on it (its tap is the strip's). [fallback] until the frame is there, and
/// where the OS cannot open the file.
class LocalVideoPreview extends StatefulWidget {
  const LocalVideoPreview({super.key, required this.path, required this.name, required this.fallback, this.thumb = false});
  final String path;
  final String name;
  final Widget fallback;
  final bool thumb;

  @override
  State<LocalVideoPreview> createState() => _LocalVideoPreviewState();
}

class _LocalVideoPreviewState extends State<LocalVideoPreview> {
  late Future<MediaRender?> _future = _videoRender('review', widget.path);

  @override
  void didUpdateWidget(covariant LocalVideoPreview old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path) _future = _videoRender('review', widget.path);
  }

  Future<void> _play() async {
    final show = MediaShow.instance;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final failed = context.l.mediaVideoFailed;
    if (show == null) return;
    try {
      await show.play(widget.path, title: widget.name);
    } on MediaShowException catch (e) {
      debugPrint('review: play: $e');
      messenger?.showSnackBar(SnackBar(content: Text(failed), duration: const Duration(seconds: 3)));
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<MediaRender?>(
        future: _future,
        builder: (context, s) {
          final r = s.data;
          if (r == null) return widget.fallback;
          if (widget.thumb) {
            return Stack(key: const Key('review-video-thumb'), fit: StackFit.expand, children: [
              Image.memory(r.bytes, fit: BoxFit.cover, gaplessPlayback: true, errorBuilder: (_, _, _) => widget.fallback),
              if (r.durationMs != null)
                Positioned(left: 2, bottom: 2, child: _Pill(durationLabel(r.durationMs!))),
            ]);
          }
          final aspect = r.width > 0 && r.height > 0 ? r.width / r.height : 16 / 9;
          return Center(
            child: AspectRatio(
              aspectRatio: aspect,
              child: LayoutBuilder(
                builder: (context, box) => _videoFace(context,
                    key: 'review-video',
                    id: 'stage',
                    r: r,
                    width: box.maxWidth,
                    label: '${context.l.mediaPlayVideo}: ${widget.name}',
                    onTap: _play),
              ),
            ),
          );
        },
      );
}

/// White text on a dark rounded patch, over a poster.
class _Pill extends StatelessWidget {
  const _Pill(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(color: const Color(0x8C000000), borderRadius: BorderRadius.circular(XRadius.m)),
        child: Text(text, style: XText.meta.copyWith(color: Colors.white, fontWeight: FontWeight.w600)),
      );
}

/// The OS could not open the video (or make its poster): said in its place, with the file's actions.
class _VideoFailed extends StatelessWidget {
  const _VideoFailed(this.f);
  final FileInfo f;

  @override
  Widget build(BuildContext context) => _MediaNote(
        f,
        key: Key('chat-video-failed-${f.id.substring(0, 8)}'),
        icon: Icons.videocam_off_outlined,
        text: context.l.mediaVideoFailed,
      );
}

/// The short name of a camera file's format, as people know it.
String cameraFormatName(FileInfo f) => switch (f.mime ?? f.senderMime) {
      'image/heic' => 'HEIC',
      'image/heif' => 'HEIF',
      'image/avif' => 'AVIF',
      'video/quicktime' => 'MOV',
      'video/mp4' => 'MP4',
      _ => f.name.contains('.') ? f.name.substring(f.name.lastIndexOf('.') + 1).toUpperCase() : '',
    };

/// A camera photo or video on a computer without the OS decoders (Linux, Windows): what it is, that this computer
/// cannot show it yet, and the original to save or show in its folder. No decoder is bundled (FAMILY §4).
class ChatMediaUnsupported extends StatelessWidget {
  const ChatMediaUnsupported(this.f, {super.key});
  final FileInfo f;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final video = cameraMediaOf(f) == CameraMedia.video;
    final format = cameraFormatName(f);
    return _MediaNote(
      f,
      key: Key('chat-media-unsupported-${f.id.substring(0, 8)}'),
      icon: video ? Icons.movie_outlined : Icons.photo_outlined,
      text: video ? l.mediaVideoUnsupported(format) : l.mediaPhotoUnsupported(format),
      saveOriginal: true,
    );
  }
}

/// On a phone, a photo or video whose original will not come here and that this device has no picture of: a quiet
/// box at the photo's shape, "Couldn't load — tap to try again"; a tap asks the daemon again (D-165, as built).
class ChatMediaFailed extends StatelessWidget {
  const ChatMediaFailed(this.f, {super.key, this.maxWidth = 320});
  final FileInfo f;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final media = f.media;
    final (w, h) = inlineSize(media != null && media.width > 0 && media.height > 0 ? (media.width, media.height) : null,
        maxW: maxWidth, maxH: maxWidth);
    final video = mediaClassOf(f) == MediaClass.video;
    return Semantics(
      button: true,
      label: l.mediaLoadFailed,
      child: _Framed(
        child: InkWell(
          key: Key('chat-media-failed-${f.id.substring(0, 8)}'),
          onTap: () => AppScope.read(context).retryMedia(f),
          child: SizedBox(
            width: w,
            height: h,
            child: ColoredBox(
              color: XColors.bg2,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Icon(video ? Icons.videocam_off_outlined : Icons.hide_image_outlined,
                        size: 28, color: XColors.textMute),
                    const SizedBox(height: 8),
                    Text(l.mediaLoadFailed, textAlign: TextAlign.center, style: XText.meta),
                  ]),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A camera file that is not shown: its icon, what to know, its name and size, Save original…, and its menu.
class _MediaNote extends StatelessWidget {
  const _MediaNote(this.f, {super.key, required this.icon, required this.text, this.saveOriginal = false});
  final FileInfo f;
  final IconData icon;
  final String text;
  final bool saveOriginal;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final id = f.id.substring(0, 8);
    final actions = fileActionsOf(AppScope.of(context), f);
    return FileContextMenu(
      f,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 320),
        decoration: xPanel(fill: XColors.bg1, radius: XRadius.l, border: XColors.line),
        padding: const EdgeInsets.fromLTRB(16, 16, 8, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(icon, color: XColors.textMute, size: 24),
            const SizedBox(width: 8),
            Expanded(child: Text(text, key: Key('chat-media-note-$id'), style: XText.body)),
            FileMenuButton(f),
          ]),
          const SizedBox(height: 8),
          // The name is contact data: plain text.
          Text('${f.name} · ${fileSizeLabel(f.size)}',
              maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.meta),
          if (saveOriginal && actions.contains(FileAction.saveAs))
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: Key('chat-media-save-original-$id'),
                style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 32),
                    visualDensity: VisualDensity.compact),
                onPressed: () => runFileAction(context, f, FileAction.saveAs),
                child: Text(l.mediaSaveOriginal),
              ),
            ),
        ]),
      ),
    );
  }
}

/// A camera photo or video the contact described, before it can be shown (D-165): downloading, checking, or waiting
/// for the owner. The box has the size the contact gave; the picture in it is the daemon's rebuilt poster (or a quiet
/// tile without one); its state is said on it.
class ChatMediaPending extends StatefulWidget {
  const ChatMediaPending(this.f, {super.key, this.maxWidth = 320});
  final FileInfo f;
  final double maxWidth;

  @override
  State<ChatMediaPending> createState() => _ChatMediaPendingState();
}

class _ChatMediaPendingState extends State<ChatMediaPending> {
  late Future<Uint8List?> _poster;

  @override
  void initState() {
    super.initState();
    _poster = AppScope.read(context).posterOf(widget.f);
  }

  @override
  void didUpdateWidget(covariant ChatMediaPending old) {
    super.didUpdateWidget(old);
    if (old.f.id != widget.f.id || old.f.media?.poster != widget.f.media?.poster) {
      _poster = AppScope.read(context).posterOf(widget.f);
    }
  }

  @override
  Widget build(BuildContext context) {
    final f = widget.f;
    final l = context.l;
    final m = AppScope.of(context);
    final id = f.id.substring(0, 8);
    final media = f.media!;
    final level = m.contactById(f.linkId)?.trust ?? 0;
    final (w, h) = inlineSize(media.width > 0 && media.height > 0 ? (media.width, media.height) : null,
        maxW: widget.maxWidth, maxH: widget.maxWidth);
    final state = fileStateLook(l, m, f);
    final waiting = f.state == 'offered' || f.state == 'downloaded';
    final early = m.earlyPlayOf(f.id);
    final playable = m.earlyPlayable(f, level);
    final note = switch (early) {
      EarlyPlayState.preparing => l.mediaPlayPreparing,
      EarlyPlayState.later when f.media?.durationMs != null && f.state != 'accepted' => l.mediaPlayLater,
      EarlyPlayState.failed when playable => l.mediaPlayRetry,
      _ => null,
    };
    final button = playable || early == EarlyPlayState.preparing;
    return Column(
      key: Key('chat-media-pending-$id'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        FileContextMenu(
          f,
          child: _Framed(
            child: SizedBox(
              width: w,
              height: h,
              child: Stack(fit: StackFit.expand, children: [
                FutureBuilder<Uint8List?>(
                  future: _poster,
                  builder: (context, s) => s.data == null
                      ? ColoredBox(color: XColors.bg2)
                      : Image.memory(s.data!,
                          key: Key('chat-media-poster-$id'),
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                          errorBuilder: (_, _, _) => ColoredBox(color: XColors.bg2)),
                ),
                // On a phone the picture says it is coming with a thin ring, never in words (D-165, as built)
                if (m.phone && waiting)
                  Center(
                    child: SizedBox(
                        key: Key('chat-media-ring-$id'),
                        width: 28,
                        height: 28,
                        child: const CircularProgressIndicator(strokeWidth: 2, color: Colors.white)),
                  )
                else if (state != null && !m.phone)
                  Align(
                    alignment: button ? Alignment.topLeft : Alignment.center,
                    child: Container(
                      margin: button ? const EdgeInsets.all(8) : EdgeInsets.zero,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration:
                          BoxDecoration(color: const Color(0x8C000000), borderRadius: BorderRadius.circular(XRadius.m)),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        if (waiting)
                          const SizedBox(
                              width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                        else
                          Icon(state.$3, size: 14, color: Colors.white),
                        const SizedBox(width: 8),
                        Text(state.$1,
                            key: Key('chat-media-state-$id'),
                            style: XText.meta.copyWith(color: Colors.white, fontWeight: FontWeight.w600)),
                      ]),
                    ),
                  ),
                if (button) Center(child: _EarlyPlayButton(f, preparing: early == EarlyPlayState.preparing)),
                if (media.durationMs != null)
                  Positioned(left: 8, bottom: 8, child: _Pill(durationLabel(media.durationMs!))),
                Positioned(right: 0, bottom: 0, child: FileMenuButton(f, color: Colors.white, size: 16)),
              ]),
            ),
          ),
        ),
        if (note != null) ...[
          const SizedBox(height: 4),
          SizedBox(
            width: w,
            child: Text(note, key: Key('chat-media-play-note-$id'), style: XText.meta),
          ),
        ],
        if (f.awaitingDecision) ...[
          const SizedBox(height: 8),
          Text(levelRuleLabel(l, level), style: XText.meta),
          const SizedBox(height: 8),
          FileDecisionButtons(f, level: level),
        ],
      ],
    );
  }
}

/// The play button over a contact's video that is still arriving (D-166); a spinner while the daemon fetches and
/// checks the video's index.
class _EarlyPlayButton extends StatelessWidget {
  const _EarlyPlayButton(this.f, {required this.preparing});
  final FileInfo f;
  final bool preparing;

  @override
  Widget build(BuildContext context) {
    final id = f.id.substring(0, 8);
    final circle = Container(
      width: 48,
      height: 48,
      decoration: const BoxDecoration(color: Color(0x73000000), shape: BoxShape.circle),
      child: preparing
          ? const Center(
              child: SizedBox(
                  width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)),
            )
          : const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 32),
    );
    return Semantics(
      button: true,
      label: '${context.l.mediaPlayEarly}: ${f.name}',
      child: Tooltip(
        message: context.l.mediaPlayEarly,
        child: InkWell(
          key: Key(preparing ? 'chat-media-play-preparing-$id' : 'chat-media-play-$id'),
          customBorder: const CircleBorder(),
          onTap: preparing ? null : () => AppScope.read(context).playEarly(f),
          child: circle,
        ),
      ),
    );
  }
}

