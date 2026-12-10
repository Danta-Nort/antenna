// SPDX-License-Identifier: AGPL-3.0-only
// The recent photos at the top of the iPhone's "+" sheet (D-219): the system's photo picker embedded in one line, as a
// platform view (`antenna/photo_strip`, ios/Runner/PhotoStrip.swift). It is drawn by a system process: the app never
// reads the library, needs no permission, and gets only the photo or video the person taps (PhotoStripPicks).

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../host/photo_strip_picks.dart';

/// A strip of recent photos whose tap picks one.
abstract interface class PhotoStrip {
  /// The strip; [onPicking] is called at the tap with the picked files' paths to come (empty: none could be copied).
  Widget build(BuildContext context, {required void Function(Future<List<String>> paths) onPicking});
}

/// The iPhone's strip: the system's compact picker.
final class IosPhotoStrip implements PhotoStrip {
  const IosPhotoStrip();

  @override
  Widget build(BuildContext context, {required void Function(Future<List<String>> paths) onPicking}) =>
      _IosStrip(onPicking: onPicking);
}

class _IosStrip extends StatefulWidget {
  const _IosStrip({required this.onPicking});

  final void Function(Future<List<String>> paths) onPicking;

  @override
  State<_IosStrip> createState() => _IosStripState();
}

class _IosStripState extends State<_IosStrip> {
  int? _view;

  @override
  void dispose() {
    if (_view case final v?) PhotoStripPicks.instance.forget(v);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UiKitView(
        viewType: 'antenna/photo_strip',
        // The picker in the sheet's own light or dark, whatever the system's is
        creationParams: {'dark': Theme.of(context).brightness == Brightness.dark},
        creationParamsCodec: const StandardMessageCodec(),
        // Every touch on the strip is the picker's (a sideways swipe, a tap), not the sheet's drag
        gestureRecognizers: {Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new)},
        onPlatformViewCreated: (id) {
          _view = id;
          PhotoStripPicks.instance.listen(id, (paths) => widget.onPicking(paths));
        },
      );
}
