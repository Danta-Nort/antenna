// SPDX-License-Identifier: AGPL-3.0-only
// The phone's camera in a chat (#513, Signal's input bar): the composer's camera button and the Camera row of its "+"
// sheet take a photo or a video (host/camera_capture.dart), and what was taken opens the send review exactly like a
// picked photo (file_actions.dart `attachAll`, T-29), whose Send shares it as media (D-165). The camera capsule at the
// top of Chats offers the camera and the photo library ([cameraOrLibrary]), then the chat it goes to.
//
// Nothing taken (Cancel) stages nothing and says nothing. A camera that cannot open says why in words: no camera here,
// or not allowed (with Open Settings, where Settings › Antenna › Camera turns it on); any other failure is reported to
// Support (D-183) and said as "did not open".

import 'package:flutter/material.dart';

import '../../host/camera_capture.dart';
import '../../host/phone_platform.dart';
import '../../l10n/l10n.dart';
import '../../state/diagnostics.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../files/file_actions.dart';
import '../widgets/sheet_close.dart';
import 'media_chooser.dart';

/// What `PhoneComposerExtras.camera` runs: the camera, then what was taken into the open chat's send review.
Future<void> captureAndAttach(BuildContext context, CameraCapture camera) async {
  final m = AppScope.read(context);
  // The chat the camera was opened from gets the photo, even if another one is open by the time it is taken
  final c = m.selected;
  if (c == null) return;
  final path = await captureWithWords(context, camera);
  if (path == null || !context.mounted) return;
  await attachAll(context, c.linkId, [path]);
}

/// Opens the camera; the path of what was taken, or `null` when nothing was (cancelled, or the camera could not open:
/// then a line says why).
Future<String?> captureWithWords(BuildContext context, CameraCapture camera) async {
  final m = AppScope.read(context);
  final l = context.l;
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    return await camera.capture();
  } on CameraException catch (e, st) {
    debugPrint('camera: ${e.problem.name}');
    if (e.problem == CameraProblem.failed) m.reportProblem(DiagKind.appError, 'camera_failed', stack: st);
    messenger?.showSnackBar(SnackBar(
      key: Key('camera-${e.problem.name}'),
      content: Text(switch (e.problem) {
        CameraProblem.unavailable => l.cameraUnavailable,
        CameraProblem.denied => l.cameraDenied,
        CameraProblem.failed => l.cameraFailed,
      }),
      action: e.problem == CameraProblem.denied
          ? SnackBarAction(label: l.cameraOpenSettings, onPressed: () => _openSettings(camera))
          : null,
    ));
    return null;
  }
}

Future<void> _openSettings(CameraCapture camera) async {
  try {
    await camera.openSettings();
  } on Object catch (e) {
    debugPrint('camera: settings: ${e.runtimeType}');
  }
}

/// The camera capsule at the top of Chats: Camera or Photos and videos (the library, several at once: T-22), when this
/// device has a camera; the library at once otherwise. The paths of what was taken or picked, in order; empty for none.
Future<List<String>> cameraOrLibrary(BuildContext context, PhonePlatform platform) async {
  final camera = CameraCapture.instance;
  final confirm = context.l.filesChooserSend;
  Future<List<String>> library() {
    final chooser = FileChooser.instance;
    // The phone app's chooser picks several; any other (none is set up yet) one from [platform]
    return (chooser is PhoneMediaChooser ? chooser : PhoneMediaChooser(platform)).pickMany(confirm);
  }

  if (camera == null) return library();
  final l = context.l;
  final pick = await showModalBottomSheet<String>(
    context: context,
    backgroundColor: XColors.bg1,
    builder: (sheet) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          key: const Key('capsule-camera'),
          leading: Icon(Icons.photo_camera_outlined, color: XColors.accent),
          title: Text(l.composerCamera, style: XText.title),
          onTap: () => Navigator.pop(sheet, 'camera'),
        ),
        ListTile(
          key: const Key('capsule-photos'),
          leading: Icon(Icons.photo_library_outlined, color: XColors.accent),
          title: Text(l.composerPhotos, style: XText.title),
          onTap: () => Navigator.pop(sheet, 'photos'),
        ),
        const SheetCancelTile(),
      ]),
    ),
  );
  if (!context.mounted) return const [];
  switch (pick) {
    case 'camera':
      final taken = await captureWithWords(context, camera);
      return taken == null ? const [] : [taken];
    case 'photos':
      return library();
    default:
      return const [];
  }
}
