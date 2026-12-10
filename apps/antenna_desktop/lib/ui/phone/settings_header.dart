// SPDX-License-Identifier: AGPL-3.0-only
// The top of the phone's Settings (the owner 2026-12-01, "settings look like 2007"): my page. A round photo, my name
// under it large and bold, my @name in grey under that, and the QR button top right. Pulled down, the photo grows out
// of its circle into a picture over the whole header, as a Telegram profile does, with the name over it in white; with a
// picture to show, a pull past [meHeaderExpandAt] keeps it big, as tall as the screen is wide, until the page is scrolled
// up again; scrolled up, the header folds into a bar that stays at the top: the photo small at the left, the name next
// to it.
// Everything is placed from two numbers per frame (how far it is pulled, how far it is folded), so the motion follows
// the finger at the display's own rate with no relayout of anything else; the picture is decoded once.

import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show OverScrollHeaderStretchConfiguration;

import '../../l10n/l10n.dart';
import '../../state/pictures.dart';
import '../../state/profile.dart';
import '../../theme/x_theme.dart';
import '../app.dart' show AppearanceScope;
import '../app_scope.dart';
import '../contacts/contacts_text.dart';
import '../contacts/username_page.dart' show UsernameNotPublishedNote;
import '../widgets/inset_group.dart';

/// The photo's side when the header is open.
const meHeaderPhoto = 104.0;

/// The folded header's height.
const meHeaderFolded = 64.0;

/// How far the header is pulled before the photo fills it.
const meHeaderExpandAt = 88.0;

/// The height the big picture holds at once it stays: Telegram's square, as tall as the screen is wide, but never more
/// than 60 % of the screen's height (a phone on its side) nor less than the open header and a pull.
double meHeaderBig(BuildContext context, double open) {
  final size = MediaQuery.sizeOf(context);
  final square = size.width < size.height * 0.6 ? size.width : size.height * 0.6;
  return square < open + meHeaderExpandAt ? open + meHeaderExpandAt : square;
}

/// What the header shows: the name, the @name (or the line that says the directory refused it), and its note.
class MeHeaderText {
  const MeHeaderText({required this.title, this.username, this.note});

  final String title;
  final String? username;
  final Widget? note;

  /// The same name and @name as before this page had a header (the profile row), with the same notes and keys.
  static MeHeaderText of(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final store = AppearanceScope.maybeOf(context) as ProfileStore?;
    final name = store?.profileName;
    // The same @name every screen shows (AppModel.myUsername), or the choice the directory refused, with the refusal;
    // the store is watched, so a change shows at once
    final kept = store?.profileUsername;
    final refused = m.usernameRefused;
    final refusedHere = refused != null && kept != null && refused.name == kept;
    final username = store == null ? null : (refusedHere ? kept : m.myUsername);
    final Widget? note = refusedHere
        ? Text(describeContactsError(l, refused.error, name: '@$username'),
            key: const Key('phone-profile-username-refused'),
            style: XText.meta.copyWith(color: XColors.danger),
            textAlign: TextAlign.center)
        : m.usernameNotPublished && username != null
            ? const UsernameNotPublishedNote(key: Key('phone-profile-username-waiting'), center: true)
            : null;
    final at = username == null ? null : '@$username';
    if (name == null || name.trim().isEmpty) {
      return MeHeaderText(title: at ?? l.settingsSectionProfile, note: note);
    }
    return MeHeaderText(title: name, username: at, note: note);
  }
}

/// The header's heights for the current text size: open (everything in a column) and folded (one bar).
({double open, double folded}) meHeaderExtents(BuildContext context, {required bool note}) {
  final s = MediaQuery.textScalerOf(context);
  final name = s.scale(XType.h1) * 1.25;
  final user = s.scale(XType.body) * 1.3;
  final noteH = note ? s.scale(XType.small) * 1.3 * 2 + 4 : 0.0;
  final open = 12 + meHeaderPhoto + 12 + name + 2 + user + noteH + 20;
  final folded = s.scale(XType.body) * 1.3 + 2 + s.scale(XType.caption) * 1.3 + 16;
  return (open: open, folded: folded < meHeaderFolded ? meHeaderFolded : folded);
}

class MeHeaderDelegate extends SliverPersistentHeaderDelegate {
  MeHeaderDelegate({
    required this.open,
    required this.folded,
    this.big,
    this.expand = 0,
    required this.refreshing,
    required this.onEdit,
    required this.onQr,
    required this.onPulled,
  });

  final double open;
  final double folded;

  /// The big picture's height when it stays ([meHeaderBig]); `null` when there is no picture to keep big (my initial
  /// only stretches and springs back, as Telegram's does).
  final double? big;

  /// 0 … 1: how far the header has grown into the big picture that stays.
  final double expand;
  final bool refreshing;
  final VoidCallback onEdit;
  final VoidCallback? onQr;

  /// Pulled far enough: keep the big picture when it can stay and does not yet; otherwise read everything again, as
  /// pull to refresh did here.
  final Future<void> Function() onPulled;

  @override
  double get maxExtent => switch (big) { final b? => lerpDouble(open, b, expand)!, null => open };

  @override
  double get minExtent => folded;

  @override
  OverScrollHeaderStretchConfiguration get stretchConfiguration =>
      OverScrollHeaderStretchConfiguration(
          // The picture stays big at the pull that fills the header with it; the reading again needs a longer one
          stretchTriggerOffset: big != null && expand == 0 ? meHeaderExpandAt : meHeaderExpandAt + 48,
          onStretchTrigger: onPulled);

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) {
    final fold = (shrinkOffset / (maxExtent - folded)).clamp(0.0, 1.0);
    return MeHeader(
      fold: fold,
      open: open,
      folded: folded,
      expand: big == null ? 0 : expand,
      refreshing: refreshing,
      onEdit: onEdit,
      onQr: onQr,
    );
  }

  @override
  bool shouldRebuild(MeHeaderDelegate old) =>
      old.open != open ||
      old.folded != folded ||
      old.big != big ||
      old.expand != expand ||
      old.refreshing != refreshing ||
      old.onQr != onQr;
}

/// The header at one moment: [fold] 0 (open) … 1 (a bar); how far it is pulled comes from its height.
class MeHeader extends StatelessWidget {
  const MeHeader({
    super.key,
    required this.fold,
    required this.open,
    required this.folded,
    this.expand = 0,
    this.refreshing = false,
    required this.onEdit,
    this.onQr,
  });

  final double fold;
  final double open;
  final double folded;

  /// 0 … 1: how far the big picture that stays has grown in ([MeHeaderDelegate.expand]).
  final double expand;
  final bool refreshing;
  final VoidCallback onEdit;
  final VoidCallback? onQr;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final text = MeHeaderText.of(context);
    final picture = m.pictureOfMine();
    final scaler = MediaQuery.textScalerOf(context);
    return LayoutBuilder(builder: (context, c) {
      final w = c.maxWidth;
      final h = c.maxHeight;
      final p = fold;
      // How far the photo has grown out of its circle: 0 at rest, 1 once pulled [meHeaderExpandAt] or kept big
      final pulled = Curves.easeOutCubic.transform(((h - open) / meHeaderExpandAt).clamp(0.0, 1.0));
      final x = expand > pulled ? expand : pulled;

      final round = Rect.fromLTWH((w - meHeaderPhoto) / 2, 12, meHeaderPhoto, meHeaderPhoto);
      final small = Rect.fromLTWH(16, (folded - 40) / 2, 40, 40);
      final base = Rect.lerp(round, small, p)!;
      final photo = Rect.lerp(base, Offset.zero & Size(w, h), x)!;
      final radius = lerpDouble(base.width / 2, 0, x)!;

      final nameSize = lerpDouble(XType.h1, XType.body, p)!;
      final userSize = lerpDouble(XType.body, XType.caption, p)!;
      final nameH = scaler.scale(nameSize) * 1.25;
      final userH = text.username == null ? 0.0 : scaler.scale(userSize) * 1.3 + 2;
      final noteShown = text.note != null ? (1 - p * 2).clamp(0.0, 1.0) : 0.0;
      final noteH = noteShown > 0 ? scaler.scale(XType.small) * 1.3 * 2 + 4 : 0.0;
      final block = nameH + userH;
      final top = lerpDouble(
          lerpDouble(12 + meHeaderPhoto + 12, (folded - block) / 2, p)!, h - 20 - block - noteH, x)!;
      final left = lerpDouble(lerpDouble(24, 16 + 40 + 12, p)!, 20, x)!;
      final right = lerpDouble(lerpDouble(24, 60, p)!, 20, x)!;
      final ax = lerpDouble(lerpDouble(0, -1, p)!, -1, x)!;
      final onPhoto = Color.lerp(XColors.text, Colors.white, x)!;
      final userColor = Color.lerp(XColors.textMute, Colors.white.withValues(alpha: 0.85), x)!;
      final shadow = x > 0 ? [Shadow(color: Colors.black.withValues(alpha: 0.45 * x), blurRadius: 12)] : null;
      final align = Alignment(ax, 0);
      final textAlign = ax > -0.5 ? TextAlign.center : TextAlign.start;

      return Stack(clipBehavior: Clip.hardEdge, children: [
        // The page's own background under the bar; in the light theme it continues the white bar above
        Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: insetPageColor,
              gradient: XColors.isDark
                  ? null
                  : LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [XColors.bg1, insetPageColor],
                    ),
              border: p > 0.98
                  ? Border(bottom: BorderSide(color: XColors.isDark ? XColors.lineStrong : XColors.line, width: 0.5))
                  : null,
            ),
          ),
        ),
        Positioned.fill(
          child: GestureDetector(
            key: const Key('phone-profile'),
            behavior: HitTestBehavior.opaque,
            onTap: onEdit,
            child: Semantics(
              button: true,
              label: l.settingsSectionProfile,
              child: Stack(children: [
                Positioned.fromRect(
                  rect: photo,
                  child: RepaintBoundary(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(radius),
                      child: Stack(fit: StackFit.expand, children: [
                        MePhoto(picture, initial: text.title),
                        // A shade at the bottom of the big picture, so the white name reads on any photo
                        if (x > 0)
                          Opacity(
                            opacity: x,
                            child: const DecoratedBox(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment(0, 0.1),
                                  end: Alignment.bottomCenter,
                                  colors: [Color(0x00000000), Color(0x8C000000)],
                                ),
                              ),
                            ),
                          ),
                      ]),
                    ),
                  ),
                ),
                Positioned(
                  left: left,
                  right: right,
                  top: top,
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
                    Align(
                      alignment: align,
                      child: Text(
                        text.title,
                        key: const Key('phone-profile-name'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: textAlign,
                        style: TextStyle(
                          fontFamily: XFonts.sans,
                          fontWeight: FontWeight.w600,
                          fontSize: nameSize,
                          height: 1.25,
                          letterSpacing: lerpDouble(-0.6, -0.2, p),
                          color: onPhoto,
                          shadows: shadow,
                        ),
                      ),
                    ),
                    if (text.username case final u?)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Align(
                          alignment: align,
                          child: Text(
                            u,
                            key: const Key('phone-profile-username'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: XFonts.sans,
                              fontSize: userSize,
                              height: 1.3,
                              color: userColor,
                              shadows: shadow,
                            ),
                          ),
                        ),
                      ),
                    if (noteShown > 0)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Opacity(
                          opacity: noteShown,
                          child: Align(
                            alignment: align,
                            child: DefaultTextStyle.merge(
                              style: x > 0.5 ? TextStyle(color: Colors.white.withValues(alpha: 0.85)) : null,
                              child: text.note!,
                            ),
                          ),
                        ),
                      ),
                  ]),
                ),
              ]),
            ),
          ),
        ),
        if (refreshing)
          Positioned(
            left: 16,
            top: 20,
            child: Opacity(
              opacity: 1 - p,
              child: SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator.adaptive(
                  key: const Key('phone-settings-refreshing'),
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation(x > 0.5 ? Colors.white : XColors.textMute),
                ),
              ),
            ),
          ),
        if (onQr case final qr?)
          Positioned(
            right: 8,
            top: lerpDouble(8, (folded - 44) / 2, p),
            child: _QrButton(onPhoto: x, onTap: qr),
          ),
      ]);
    });
  }
}

/// The QR button: a round button in the brand colour; over the big picture, white on a dark glass.
class _QrButton extends StatelessWidget {
  const _QrButton({required this.onPhoto, required this.onTap});

  final double onPhoto;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final fill = Color.lerp(insetCardColor, Colors.black.withValues(alpha: 0.32), onPhoto)!;
    final ink = Color.lerp(XColors.accent, Colors.white, onPhoto)!;
    return Tooltip(
      message: context.l.myQrTitle,
      child: Semantics(
        button: true,
        label: context.l.myQrTitle,
        child: GestureDetector(
          key: const Key('settings-my-qr'),
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: SizedBox.square(
            dimension: 44,
            child: Center(
              child: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: fill,
                  shape: BoxShape.circle,
                  boxShadow: onPhoto > 0 || XColors.isDark ? null : xSoftShadow(0.6),
                ),
                child: Icon(Icons.qr_code_2_rounded, size: 20, color: ink),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// My picture filling its box: the drawn animal or the photo, or, with none, the brand blue with my initial.
class MePhoto extends StatelessWidget {
  const MePhoto(this.picture, {super.key, required this.initial});

  final ShownPicture? picture;

  /// The name the initial is taken from.
  final String initial;

  @override
  Widget build(BuildContext context) {
    Widget fallback(BuildContext _, Object _, StackTrace? _) => ColoredBox(color: XColors.bg2);
    return switch (picture) {
      final DrawnPicture p => Image.asset(
          p.assetFor(512),
          key: Key('me-photo-${p.id}'),
          fit: BoxFit.cover,
          filterQuality: FilterQuality.medium,
          gaplessPlayback: true,
          excludeFromSemantics: true,
          errorBuilder: fallback,
        ),
      final PhotoPicture p => Image.memory(
          p.bytes,
          key: Key('me-photo-${p.id}'),
          fit: BoxFit.cover,
          filterQuality: FilterQuality.medium,
          gaplessPlayback: true,
          excludeFromSemantics: true,
          errorBuilder: fallback,
        ),
      null => _Initial(initial),
    };
  }
}

class _Initial extends StatelessWidget {
  const _Initial(this.name);
  final String name;

  @override
  Widget build(BuildContext context) {
    final letters = name.replaceFirst('@', '').characters;
    final first = letters.isEmpty ? '' : letters.first.toUpperCase();
    return DecoratedBox(
      key: const Key('me-photo-none'),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [XColors.qrBrandFrom, XColors.qrBrandTo],
        ),
      ),
      child: LayoutBuilder(
        builder: (context, c) => Center(
          child: Text(
            first,
            textScaler: TextScaler.noScaling,
            style: TextStyle(
              fontFamily: XFonts.sans,
              fontWeight: FontWeight.w600,
              // The letter keeps to the circle's size while the box grows into the big picture
              fontSize: (c.biggest.shortestSide.clamp(40.0, meHeaderPhoto)) * 0.42,
              color: Colors.white,
            ),
          ),
        ),
      ),
    );
  }
}
