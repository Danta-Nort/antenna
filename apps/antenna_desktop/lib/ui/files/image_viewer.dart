// SPDX-License-Identifier: AGPL-3.0-only
// The full-screen viewer of pictures (D-UI-46): one at a time over the whole window, Previous and Next across the
// conversation, zoom, and the file's actions (Save as…, Copy, Show in Finder, Open; on a phone Save to Photos, Share,
// Forward) on a bar over the picture with its name and size. As in Photos, Telegram and Signal (D-165, as built
// 2026-12-01): the picture flies in from its bubble (a hero), a pinch or a double tap zooms, a swipe sideways moves
// to the conversation's next or previous picture, and a swipe up or down, the picture following the finger, closes it
// back into the bubble. Every picture shown here came from [ViewerImage.load]: the same safe preview (received) or
// preview copy (sent) as the thumbnail, never read again from the original; a camera photo is the OS's larger display
// copy of the original the conversation already showed (D-165).
//
// The gestures are the framework's own components, never a gesture engine of ours (T-31): a [PageView] pages (a flick
// or a drag past half the page, the platform's spring, a swipe during the animation taken at once), a vertical drag
// recognizer closes (distance or fling velocity), an [InteractiveViewer] zooms and pans; zoomed in, paging and closing
// are off, so a drag pans. A hand-made engine on one scale recognizer lost the first swipe after every page change
// (the tree under the finger was rebuilt mid-gesture) and dropped a swipe during its own settle animation. The pages
// are the shared [PhotoPager]'s: each clipped to itself, with a gap between two while paging (Photos, Telegram).

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/format.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import 'file_card.dart' show fileSizeLabel;
import 'file_menu.dart';
import 'image_thumbnail.dart' show cachedImageBytes, loadImageBytes;
import 'photo_pager.dart';
import 'photo_thumb.dart' show ViewerStripThumb;

/// The hero tag that joins a conversation's picture and its full-screen view.
Object pictureHeroTag(String fileId) => 'antenna-picture-$fileId';

/// How far a picture is pulled up or down (logical pixels), or how fast, before letting go closes the viewer.
const viewerDismissDistance = 120.0;
const viewerDismissVelocity = 700.0;

/// A picture the full-screen viewer shows: a file of a chat (sent or received), or a file waiting in the composer.
final class ViewerImage {
  const ViewerImage(
      {required this.id,
      required this.name,
      required this.load,
      this.savedPath,
      this.file,
      this.ownPath,
      this.size,
      this.atMs});

  final String id;
  final String name;

  /// The pixels to show (never throws; `null` when there are none).
  final Future<Uint8List?> Function(BuildContext context) load;

  /// A received file the owner accepted: where the daemon saved it (Save as copies it, Show in Finder shows it).
  final String? savedPath;

  /// The chat's file behind the picture: its actions show on the viewer's bar. `null` for a file still in the composer.
  final FileInfo? file;

  /// The owner's own photo on this device behind the picture (the composer, Note to Self): the strip's thumbnail
  /// comes from it ([ownPhotoViewerImage]).
  final String? ownPath;

  /// Bytes, for the bar.
  final int? size;

  /// When it was sent, for the bar (T-28): who and when instead of a file name; `null` for a file of the composer.
  final int? atMs;
}

/// The viewer's picture of a chat's file [f]: its safe preview (received) or the preview copy (sent); a camera photo's
/// larger display copy, for zooming (D-165).
ViewerImage viewerImageOf(FileInfo f) => ViewerImage(
      id: f.id,
      name: f.name,
      load: (context) => loadImageBytes(context, f, full: true),
      savedPath: f.incoming && f.state == 'accepted' ? f.savedPath : null,
      file: f,
      size: f.size,
      atMs: f.createdMs > 0 ? f.createdMs : null,
    );

/// Opens the full-screen viewer over everything, including the window's navigation. [hero]: the pictures come from the
/// conversation's bubbles, which carry [pictureHeroTag]s, so the picture flies between the bubble and the viewer.
Future<void> showImageViewer(BuildContext context, List<ViewerImage> images,
        {required int initialIndex, bool hero = false}) =>
    Navigator.of(context, rootNavigator: true).push(PageRouteBuilder<void>(
      opaque: false,
      barrierColor: Colors.transparent,
      transitionDuration: XMotion.fast,
      reverseTransitionDuration: XMotion.fast,
      pageBuilder: (context, _, _) => ImageViewer(images: images, initialIndex: initialIndex, hero: hero),
      transitionsBuilder: (context, animation, _, child) => FadeTransition(opacity: animation, child: child),
    ));

/// The size the viewer decodes a picture at: the screen's, in physical pixels, rounded up to steps of 256 so that
/// resizing a window does not decode the picture again at every step. A camera photo is never decoded whole to be
/// shown on a phone's screen; only zooming in decodes it at full size.
(int, int) _screenDecodeSize(BuildContext context) {
  final mq = MediaQuery.of(context);
  int up(double v) => math.max(1, (v * mq.devicePixelRatio / 256).ceil()) * 256;
  return (up(mq.size.width), up(mq.size.height));
}

/// The picture of [bytes] at the screen's size (fitting inside it, never enlarged), or whole when [full].
ImageProvider _pictureOf(Uint8List bytes, (int, int) screen, {bool full = false}) => full
    ? MemoryImage(bytes)
    : ResizeImage(MemoryImage(bytes), width: screen.$1, height: screen.$2, policy: ResizeImagePolicy.fit);

/// The picture in flight between a bubble and the viewer. Opening, the viewer's own copy may still be decoding (the
/// first open of a photo), so the bubble's picture, already on screen, flies under it, fitted to the flying box, and
/// the viewer's copy covers it once decoded. Closing, the viewer's copy is decoded: it flies alone.
Widget _flight(BuildContext context, Animation<double> animation, HeroFlightDirection direction, BuildContext from,
    BuildContext to) {
  final viewer = (direction == HeroFlightDirection.push ? to : from).widget as Hero;
  if (direction == HeroFlightDirection.pop) return viewer.child;
  final bubble = (from.widget as Hero).child;
  return Stack(key: const Key('image-viewer-flight'), fit: StackFit.expand, children: [
    FittedBox(fit: BoxFit.contain, child: bubble),
    viewer.child,
  ]);
}

/// What swipes (pages, pulls to close): a finger, a pen, a trackpad. Not a mouse: its pan slop is a pixel or two, so the
/// zoom's recognizer would race the swipes for every drag; a computer pages with the arrows, the keys and the strip
/// and closes with ✕, Escape or a click beside the picture.
const _swipeDevices = {
  PointerDeviceKind.touch,
  PointerDeviceKind.stylus,
  PointerDeviceKind.invertedStylus,
  PointerDeviceKind.trackpad,
  PointerDeviceKind.unknown,
};

/// Where the pager is going: the page its last settle headed for, and the page position where the finger last took
/// over. Shared between the viewer and its [_PagePhysics] (a physics object is rebuilt with every frame).
final class _Paging {
  _Paging(this.heading) : dragFrom = heading.toDouble();
  int heading;
  double dragFrom;
}

/// The platform's page physics ([PageScrollPhysics], its spring, the bounce at the ends), with one change, as Photos
/// pages: a flick goes to the next page in its direction even when it is short, and a flick that interrupts a page's
/// animation goes one page past the page that animation was heading for (two flicks, two pages). The stock physics
/// would round to the nearer page and land the second flick on the page the first one already chose.
class _PagePhysics extends PageScrollPhysics {
  const _PagePhysics(this.paging, {super.parent});
  final _Paging paging;

  /// Slower than this at letting go is a drag: it settles on the nearer page.
  static const _flick = 200.0;

  @override
  _PagePhysics applyTo(ScrollPhysics? ancestor) => _PagePhysics(paging, parent: buildParent(ancestor));

  @override
  Simulation? createBallisticSimulation(ScrollMetrics position, double velocity) {
    final width = position.viewportDimension;
    // Past an end and not headed back: the stock behavior (the parent's bounce back to the end page)
    if (width <= 0 ||
        (velocity <= 0.0 && position.pixels <= position.minScrollExtent) ||
        (velocity >= 0.0 && position.pixels >= position.maxScrollExtent)) {
      return super.createBallisticSimulation(position, velocity);
    }
    final page = position.pixels / width;
    final caught = paging.heading - paging.dragFrom;
    var target = page.round();
    if (velocity > _flick) {
      target = page.floor() + 1;
      if (caught > 0.01) target = math.max(target, paging.heading + 1);
    } else if (velocity < -_flick) {
      target = page.ceil() - 1;
      if (caught < -0.01) target = math.min(target, paging.heading - 1);
    }
    target = target.clamp((position.minScrollExtent / width).round(), (position.maxScrollExtent / width).round());
    paging.heading = target;
    final tolerance = toleranceFor(position);
    final to = target * width;
    if ((to - position.pixels).abs() < tolerance.distance) return null;
    return ScrollSpringSimulation(spring, position.pixels, to, velocity, tolerance: tolerance);
  }
}

/// Full screen, one picture at a time: Escape, the ✕, a swipe up or down (or on a computer a click beside the picture)
/// closes it; the arrow keys, the on-screen arrows (a computer; hidden with only one), the strip or a swipe sideways
/// move between the conversation's other pictures; `+`, `−` and `0` (or the bar's buttons, a pinch, a double tap or
/// the wheel) zoom, the picture fitting the window is the resting size. The bar names the picture and holds its
/// actions; on a phone ✕ is top left and a tap shows or hides the bars, as in Photos.
class ImageViewer extends StatefulWidget {
  const ImageViewer({super.key, required this.images, required this.initialIndex, this.hero = false});
  final List<ViewerImage> images;
  final int initialIndex;

  /// The pictures came from the conversation's bubbles: the one on screen carries its [pictureHeroTag].
  final bool hero;

  @override
  State<ImageViewer> createState() => _ImageViewerState();
}

class _ImageViewerState extends State<ImageViewer> with SingleTickerProviderStateMixin {
  late int _index = widget.initialIndex.clamp(0, widget.images.length - 1);
  final _focus = FocusNode();
  final _zoom = TransformationController();
  static const _maxScale = 8.0;

  late final _pages = PageController(initialPage: _index);
  late final _paging = _Paging(_index);

  /// How far the picture is pulled up or down to close it; it follows the finger and springs back.
  late final _pull = AnimationController.unbounded(vsync: this);

  /// Zoomed in: a drag pans the picture; the pager and the pull to close are off.
  bool _zoomed = false;

  /// The bars (who and when, the strip, Share): a tap on a phone shows or hides them.
  bool _bars = true;
  bool _closing = false;
  Offset? _doubleTapAt;

  /// Each picture is loaded once while the viewer is open (paging back does not read it again); [_ready] holds the
  /// bytes that arrived, so a page coming in shows them on its first frame.
  final _loaded = <String, Future<Uint8List?>>{};
  final _ready = <String, Uint8List>{};

  /// The pictures already decoded ahead, by id and decode size.
  final _warmed = <String>{};

  Future<Uint8List?> _bytes(ViewerImage f) => _loaded[f.id] ??= f.load(context).then((b) {
        if (b != null) _ready[f.id] = b;
        return b;
      });

  @override
  void initState() {
    super.initState();
    _zoom.addListener(_zoomChanged);
  }

  @override
  void dispose() {
    _zoom.removeListener(_zoomChanged);
    _pull.dispose();
    _pages.dispose();
    _focus.dispose();
    _zoom.dispose();
    super.dispose();
  }

  void _close() {
    if (_closing) return;
    _closing = true;
    Navigator.of(context).pop();
  }

  double get _scale => _zoom.value.getMaxScaleOnAxis();

  void _zoomChanged() {
    final zoomed = _scale > 1.01;
    if (zoomed != _zoomed) setState(() => _zoomed = zoomed);
  }

  /// The picture and the neighbours a swipe brings in, decoded at the screen's size before they are needed, so a page
  /// never waits for a decode.
  void _warmUp() {
    final screen = _screenDecodeSize(context);
    for (final i in [_index, _index + 1, _index - 1]) {
      if (i < 0 || i >= widget.images.length) continue;
      final f = widget.images[i];
      if (!_warmed.add('${f.id} ${screen.$1}x${screen.$2}')) continue;
      unawaited(_bytes(f).then((b) {
        if (b == null || !mounted) return null;
        return precacheImage(_pictureOf(b, screen), context, onError: (_, _) {});
      }));
    }
  }

  void _pullStart(DragStartDetails _) => _pull.stop();

  void _pullUpdate(DragUpdateDetails d) => _pull.value += d.primaryDelta ?? d.delta.dy;

  void _pullEnd(DragEndDetails d) {
    if (_pull.value.abs() > viewerDismissDistance || (d.primaryVelocity ?? 0).abs() > viewerDismissVelocity) {
      // Back into the bubble from where the finger let go (the hero flies from here)
      _close();
      return;
    }
    _springBack();
  }

  void _springBack() => unawaited(_pull.animateTo(0, duration: XMotion.normal, curve: Curves.easeOutCubic));

  /// A double tap zooms in on where it landed, or back to the resting size.
  void _doubleTap() {
    if (_zoomed) return _fit();
    final at = _doubleTapAt ?? MediaQuery.sizeOf(context).center(Offset.zero);
    const k = 2.5;
    setState(() {
      _zoom.value = Matrix4.identity()
        ..translateByDouble(at.dx, at.dy, 0, 1)
        ..scaleByDouble(k, k, 1, 1)
        ..translateByDouble(-at.dx, -at.dy, 0, 1);
    });
  }

  /// The pager settled on (or passed the middle of) page [i].
  void _pageChanged(int i) => setState(() {
        _index = i;
        _zoom.value = Matrix4.identity();
      });

  /// Keys, buttons and the strip: straight to [index].
  void _go(int index) {
    if (index < 0 || index >= widget.images.length || index == _index || !_pages.hasClients) return;
    _paging
      ..heading = index
      ..dragFrom = index.toDouble();
    _pages.jumpToPage(index);
  }

  /// Zoom by [factor] around the middle of the window.
  void _zoomBy(double factor) {
    final size = MediaQuery.sizeOf(context);
    final target = (_scale * factor).clamp(1.0, _maxScale);
    final k = target / _scale;
    final c = Offset(size.width / 2, size.height / 2);
    setState(() {
      _zoom.value = Matrix4.identity()
        ..translateByDouble(c.dx, c.dy, 0, 1)
        ..scaleByDouble(k, k, 1, 1)
        ..translateByDouble(-c.dx, -c.dy, 0, 1)
        ..multiply(_zoom.value);
      if (target == 1.0) _zoom.value = Matrix4.identity();
    });
  }

  void _fit() => setState(() => _zoom.value = Matrix4.identity());

  void _toggleBars() => setState(() => _bars = !_bars);

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.escape:
        _close();
      case LogicalKeyboardKey.arrowLeft:
        _go(_index - 1);
      case LogicalKeyboardKey.arrowRight:
        _go(_index + 1);
      case LogicalKeyboardKey.equal || LogicalKeyboardKey.add || LogicalKeyboardKey.numpadAdd:
        _zoomBy(1.5);
      case LogicalKeyboardKey.minus || LogicalKeyboardKey.numpadSubtract:
        _zoomBy(1 / 1.5);
      case LogicalKeyboardKey.digit0 || LogicalKeyboardKey.numpad0:
        _fit();
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  /// Page [i]: the picture, zoomable (pinch, double tap, wheel) when it is the one on screen, its hero when it came
  /// from a bubble. The bubble's smaller picture shows at once while the larger one loads.
  Widget _page(int i, {required bool phone}) {
    final l = context.l;
    final f = widget.images[i];
    final current = i == _index;
    final screen = _screenDecodeSize(context);
    final picture = FutureBuilder<Uint8List?>(
      key: ValueKey(f.id),
      future: _bytes(f),
      initialData: _ready[f.id] ?? cachedImageBytes(f.id),
      builder: (context, s) {
        final bytes = s.data;
        if (bytes == null) {
          // Nothing to show (yet, or here): the same page, so a swipe still moves on and a swipe up or down still
          // closes it
          return SizedBox.expand(
            key: Key('image-viewer-none-${f.id}'),
            child: Center(
              child: s.connectionState != ConnectionState.done
                  ? const SizedBox(
                      width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                  : Column(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.image_outlined, size: 40, color: Colors.white54),
                      const SizedBox(height: 8),
                      Text(l.filesPreviewImageError, style: XText.body.copyWith(color: Colors.white)),
                    ]),
            ),
          );
        }
        // Full resolution only while zoomed in. Until it is decoded the picture fills the page box: an Image with
        // nothing decoded has no size of its own, so under the page's Center it would lay out as an empty box, and the
        // first open's hero would fly the bubble's picture into a point in the middle, then jump to full screen when the
        // decode landed (T-40). Decoded, it takes its own size again (a click beside it on a computer closes the viewer;
        // a small picture is not enlarged); a large one fits the same rect either way.
        Widget image = Image(
          key: Key('image-viewer-image-${f.id}'),
          image: _pictureOf(bytes, screen, full: current && _zoomed),
          fit: BoxFit.contain,
          gaplessPlayback: true,
          frameBuilder: (context, child, frame, sync) =>
              frame == null && !sync ? SizedBox.expand(key: Key('image-viewer-decoding-${f.id}'), child: child) : child,
        );
        if (widget.hero) {
          image = Hero(tag: pictureHeroTag(f.id), flightShuttleBuilder: _flight, child: image);
        }
        // A tap on the picture itself never closes it (zooming and panning should not close it by accident); on a
        // phone it shows or hides the bars
        return GestureDetector(onTap: phone ? _toggleBars : () {}, child: image);
      },
    );
    // At rest a one-finger move belongs to the pager and the pull to close, which take it at the touch slop. The zoom's
    // scale recognizer sits deeper, so it sees each move first, and one fast move past its pan slop would win it the
    // gesture: the picture would hang (panning is off at rest). The framework's gesture settings raise only its pan
    // slop at rest; a pinch is decided by the span between the fingers, which they do not touch. Zoomed in, the
    // device's own settings again: a drag pans.
    final mq = MediaQuery.of(context);
    return GestureDetector(
      onDoubleTapDown: current ? (d) => _doubleTapAt = d.localPosition : null,
      onDoubleTap: current ? _doubleTap : null,
      child: MediaQuery(
        data: current && _zoomed ? mq : mq.copyWith(gestureSettings: const DeviceGestureSettings(touchSlop: 1e9)),
        child: InteractiveViewer(
        key: const Key('image-viewer-zoom'),
        transformationController: current ? _zoom : null,
        minScale: 1,
        maxScale: _maxScale,
        // At rest a one-finger drag belongs to the pager and the pull to close; zoomed in, it pans
        panEnabled: current && _zoomed,
        scaleEnabled: current,
        onInteractionEnd: (_) => setState(() {}),
        child: Padding(
          padding: phone ? EdgeInsets.zero : const EdgeInsets.fromLTRB(72, 64, 72, 24),
          child: Center(child: picture),
        ),
      ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final f = widget.images[_index];
    final file = f.file;
    final m = AppScope.maybeOf(context);
    final actions = file == null || m == null
        ? const <FileAction>[]
        : [
            for (final a in fileActionsOf(m, file))
              if (const {
                FileAction.saveAs,
                FileAction.saveToPhotos,
                FileAction.share,
                FileAction.forward,
                FileAction.saveCompatible,
                FileAction.copyImage,
                FileAction.reveal,
                FileAction.open,
              }.contains(a))
                a,
          ];
    final phone = m?.phone ?? false;
    _warmUp();
    // Zoomed in, the pager stands still and the picture pans
    final pager = NotificationListener<ScrollStartNotification>(
      onNotification: (n) {
        if (n.depth == 0 && n.dragDetails != null && n.metrics.viewportDimension > 0) {
          _paging.dragFrom = n.metrics.pixels / n.metrics.viewportDimension;
        }
        return false;
      },
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(dragDevices: _swipeDevices, scrollbars: false),
        // Each photo on its own page with a gap between them while paging (photo_pager.dart)
        child: PhotoPager(
          pagesKey: const Key('image-viewer-pages'),
          controller: _pages,
          pageSnapping: false,
          physics: _zoomed
              ? const NeverScrollableScrollPhysics()
              : _PagePhysics(_paging, parent: const BouncingScrollPhysics()),
          dragStartBehavior: DragStartBehavior.down,
          onPageChanged: _pageChanged,
          itemCount: widget.images.length,
          itemBuilder: (context, i) => _page(i, phone: phone),
        ),
      ),
    );
    // A Scaffold of its own: what an action says (a snackbar) shows over the viewer, not under it.
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Focus(
        focusNode: _focus,
        autofocus: true,
        onKeyEvent: _onKey,
        child: AnimatedBuilder(
          animation: _pull,
          // Solid black at rest, as the Photos app and every messenger's viewer: a see-through background showed the
          // chat behind the photos, and while paging the pictures seemed to slide over the conversation (the owner's
          // report). Pulled up or down, the background fades as the picture goes.
          builder: (context, child) => ColoredBox(
            key: const Key('image-viewer-backdrop'),
            color: Colors.black.withValues(alpha: (1 - _pull.value.abs() / 400).clamp(0.0, 1.0)),
            child: child,
          ),
          child: Stack(children: [
            Positioned.fill(
              child: GestureDetector(
                key: const Key('image-viewer-background'),
                behavior: HitTestBehavior.opaque,
                // A phone shows or hides the bars; a click beside the picture on a computer closes it
                onTap: phone ? _toggleBars : _close,
                child: GestureDetector(
                  supportedDevices: _swipeDevices,
                  dragStartBehavior: DragStartBehavior.down,
                  onVerticalDragStart: _zoomed ? null : _pullStart,
                  onVerticalDragUpdate: _zoomed ? null : _pullUpdate,
                  onVerticalDragEnd: _zoomed ? null : _pullEnd,
                  onVerticalDragCancel: _zoomed ? null : _springBack,
                  child: AnimatedBuilder(
                    animation: _pull,
                    builder: (context, child) => Transform.translate(
                      key: const Key('image-viewer-drag'),
                      offset: Offset(0, _pull.value),
                      child: child,
                    ),
                    child: pager,
                  ),
                ),
              ),
            ),
            // The bar: which picture, its name and size; zoom; the file's actions; close.
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: _Bars(
                shown: _bars,
                child: Container(
                  // Under a phone's status bar and notch
                  padding: EdgeInsets.fromLTRB(phone ? 12 : 20, 12 + MediaQuery.paddingOf(context).top, 12, 12),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0xCC000000), Color(0x00000000)],
                    ),
                  ),
                  child: Row(children: [
                    // On a phone, back where a phone's back is: top left
                    if (phone) ...[
                      _ViewerButton(
                        key: const Key('image-viewer-close'),
                        icon: Icons.close_rounded,
                        tooltip: l.commonClose,
                        onTap: _close,
                      ),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // Who sent it, as Telegram and Signal head a photo (T-28); a file of the composer or a note
                            // by its name. The name is contact data: plain text.
                            Text(_who(context, f),
                                key: const Key('image-viewer-name'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: XText.body.copyWith(color: Colors.white, fontWeight: FontWeight.w600)),
                            Wrap(spacing: 8, children: [
                              if (f.atMs case final at?)
                                Text(_when(context, at),
                                    key: const Key('image-viewer-when'),
                                    style: XText.meta.copyWith(color: Colors.white70)),
                              if (widget.images.length > 1)
                                Text(l.filesImageOf(_index + 1, widget.images.length),
                                    key: const Key('image-viewer-count'),
                                    style: XText.meta.copyWith(color: Colors.white70)),
                              if (f.size != null && f.atMs == null)
                                Text(fileSizeLabel(f.size!), style: XText.meta.copyWith(color: Colors.white70)),
                              if (_scale > 1.01)
                                Text('${(_scale * 100).round()} %',
                                    key: const Key('image-viewer-scale'),
                                    style: XText.meta.copyWith(color: Colors.white70)),
                            ]),
                          ]),
                    ),
                    // A phone zooms with a pinch or a double tap
                    if (!phone) ...[
                      _ViewerButton(
                          key: const Key('image-viewer-zoom-out'),
                          icon: Icons.zoom_out_rounded,
                          tooltip: l.filesViewerZoomOut,
                          onTap: _scale > 1.01 ? () => _zoomBy(1 / 1.5) : null),
                      _ViewerButton(
                          key: const Key('image-viewer-fit'),
                          icon: Icons.fit_screen_outlined,
                          tooltip: l.filesViewerFit,
                          onTap: _scale > 1.01 ? _fit : null),
                      _ViewerButton(
                          key: const Key('image-viewer-zoom-in'),
                          icon: Icons.zoom_in_rounded,
                          tooltip: l.filesViewerZoomIn,
                          onTap: _scale < _maxScale ? () => _zoomBy(1.5) : null),
                    ],
                    if (actions.isNotEmpty) const SizedBox(width: 12),
                    for (final a in actions)
                      if (!(phone && a == FileAction.share))
                        _ViewerButton(
                          key: Key('image-viewer-${a.name}'),
                          icon: fileActionIcon(a),
                          tooltip: fileActionLabel(l, a, file),
                          onTap: () => runFileAction(context, file!, a),
                        ),
                    if (!phone) ...[
                      const SizedBox(width: 12),
                      _ViewerButton(
                        key: const Key('image-viewer-close'),
                        icon: Icons.close_rounded,
                        tooltip: l.commonClose,
                        onTap: _close,
                      ),
                    ],
                  ]),
                ),
              ),
            ),
            // The album's and the chat's photos as a strip to jump between, Share at the bottom left (T-28)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: _Bars(
                shown: _bars,
                child: _BottomBar(
                  images: widget.images,
                  index: _index,
                  onPick: _go,
                  share: phone && file != null && actions.contains(FileAction.share)
                      ? () => runFileAction(context, file, FileAction.share)
                      : null,
                  shareLabel: l.filesShare,
                ),
              ),
            ),
            // A phone swipes
            if (_index > 0 && !phone)
              Positioned(
                left: 12,
                top: 0,
                bottom: 0,
                child: Center(
                  child: _ViewerButton(
                    key: const Key('image-viewer-prev'),
                    icon: Icons.chevron_left_rounded,
                    tooltip: l.filesImagePrevious,
                    onTap: () => _go(_index - 1),
                  ),
                ),
              ),
            if (_index < widget.images.length - 1 && !phone)
              Positioned(
                right: 12,
                top: 0,
                bottom: 0,
                child: Center(
                  child: _ViewerButton(
                    key: const Key('image-viewer-next'),
                    icon: Icons.chevron_right_rounded,
                    tooltip: l.filesImageNext,
                    onTap: () => _go(_index + 1),
                  ),
                ),
              ),
          ]),
        ),
      ),
    );
  }
}

/// Bars a tap on a phone hides: faded out, they take no taps (the picture under them gets them).
class _Bars extends StatelessWidget {
  const _Bars({required this.shown, required this.child});
  final bool shown;
  final Widget child;

  @override
  Widget build(BuildContext context) => IgnorePointer(
        ignoring: !shown,
        child: AnimatedOpacity(opacity: shown ? 1 : 0, duration: XMotion.fast, child: child),
      );
}

/// Who sent [f]: the contact, or "You" for the owner's own; a file without a sender by its name.
String _who(BuildContext context, ViewerImage f) {
  final file = f.file;
  if (file == null) return f.name;
  if (!file.incoming) return context.l.groupYou;
  return AppScope.maybeOf(context)?.contactById(file.linkId)?.label ?? (file.contact.isEmpty ? f.name : file.contact);
}

/// When: "Today, 14:30", as the chat's day dividers say it.
String _when(BuildContext context, int atMs) {
  final at = DateTime.fromMillisecondsSinceEpoch(atMs);
  final now = AppScope.maybeOf(context)?.now() ?? DateTime.now();
  return '${dayLabel(context.l, at, now)}, ${hhmm(at)}';
}

/// The viewer's foot: Share at the left (a phone), the strip of the chat's photos (more than one) to jump between.
class _BottomBar extends StatelessWidget {
  const _BottomBar(
      {required this.images,
      required this.index,
      required this.onPick,
      required this.share,
      required this.shareLabel});
  final List<ViewerImage> images;
  final int index;
  final void Function(int) onPick;
  final VoidCallback? share;
  final String shareLabel;

  static const _thumb = 44.0;

  @override
  Widget build(BuildContext context) {
    if (share == null && images.length < 2) return const SizedBox.shrink();
    // The shade takes no taps: a tap beside the strip still closes the viewer
    return Stack(children: [
      const Positioned.fill(
        child: IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.bottomCenter,
                end: Alignment.topCenter,
                colors: [Color(0xCC000000), Color(0x00000000)],
              ),
            ),
          ),
        ),
      ),
      Padding(
        padding: EdgeInsets.fromLTRB(12, 12, 12, 12 + MediaQuery.paddingOf(context).bottom),
        child: Row(children: [
          if (share != null) ...[
            _ViewerButton(
                key: const Key('image-viewer-share-bottom'),
                icon: Icons.ios_share_rounded,
                tooltip: shareLabel,
                onTap: share),
            const SizedBox(width: 8),
          ],
          if (images.length > 1)
            Expanded(
              child: SizedBox(
                height: _thumb,
                child: Center(
                  child: ListView.separated(
                    key: const Key('image-viewer-strip'),
                    scrollDirection: Axis.horizontal,
                    shrinkWrap: true,
                    itemCount: images.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 4),
                    itemBuilder: (context, i) => GestureDetector(
                      key: Key('image-viewer-strip-${images[i].id}'),
                      onTap: () => onPick(i),
                      child: Container(
                        width: i == index ? _thumb : _thumb * 0.75,
                        height: _thumb,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(4),
                          border: i == index ? Border.all(color: Colors.white, width: 2) : null,
                          color: Colors.white12,
                        ),
                        clipBehavior: Clip.antiAlias,
                        // The chat's own thumbnail, decoded at the strip's size (T-33): every photo kind, the composer's
                        // and the notes' as well; the list builds only what is on screen
                        child: ViewerStripThumb(images[i], side: _thumb),
                      ),
                    ),
                  ),
                ),
              ),
            )
          else
            const Spacer(),
        ]),
      ),
    ]);
  }
}

class _ViewerButton extends StatelessWidget {
  const _ViewerButton({super.key, required this.icon, required this.tooltip, required this.onTap});
  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Tooltip(
          message: tooltip,
          child: Material(
            color: Colors.white.withValues(alpha: onTap == null ? 0.05 : 0.12),
            shape: const CircleBorder(),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Icon(icon, color: onTap == null ? Colors.white38 : Colors.white, size: 20),
              ),
            ),
          ),
        ),
      );
}
