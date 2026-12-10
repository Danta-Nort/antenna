// SPDX-License-Identifier: AGPL-3.0-only
// Paste from other apps.
//
// Synthetic paste (macOS): dictation apps (Superwhisper, Wispr Flow), clipboard managers and text expanders put text
// on the pasteboard and post a Cmd+V whose Command exists only in the key event's flags. Flutter 3.47 drops that event
// (flutter/flutter#184571): it falls through to Edit > Paste, whose `paste:` changes the text view the engine keeps for
// accessibility, never the Flutter field, so the text "disappears". The Runner (macos/Runner/ComposerInput.swift)
// catches such a Cmd+V before Flutter sees it, reads the pasteboard text at once (the app may put the old clipboard
// back a moment later) and sends it here over `antenna/paste` as `paste {text?}`; Edit > Paste from the menu bar
// arrives the same way. [pasteIntoFocus] then does what Cmd+V does.
//
// Images: Flutter's clipboard API has text only; [ClipboardImages] asks the Runner over `antenna/clipboard` (`image` →
// PNG bytes or null): NSPasteboard on macOS (ComposerInput.swift), GTK on Linux (linux/runner/clipboard_channel.cc).
//
// The iPhone (T-35): [ClipboardFiles] over the same channel (ios/Runner/AntennaPaste.swift). Pictures (HEIC, PNG, JPEG
// as they are), videos and files on the pasteboard become copies in the outgoing folder, which go where every attach
// on the phone goes: the send review (T-29). The edit menu's own Paste reads them without the system asking "Allow
// Paste?" (iOS asks for every read the person did not start with a system paste control): the Runner reads them inside
// that Paste and hands the copies over (`pasted`), and [pasteFilesIntoFocus] gives them to the chat whose field has the
// focus ([PasteFilesIntent]). Whether the pasteboard holds such things is asked without reading them (`hasFiles`), so
// the field offers Paste only then.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'outgoing_staging.dart';

/// Insert [text] where the keyboard focus is, as a paste would: in a text field at the cursor, replacing the
/// selection, with the cursor after the inserted text (the same steps as `EditableTextState.pasteText`, with text the
/// caller already has). Without text (an image on the clipboard) or outside a text field (the agent's terminal), the
/// focused widget gets the ordinary paste intent: the composer attaches an image, the terminal pastes the clipboard.
void pasteIntoFocus(String? text) {
  final ctx = FocusManager.instance.primaryFocus?.context;
  if (ctx == null) return;
  final editable = ctx.findAncestorStateOfType<EditableTextState>();
  if (text != null && text.isNotEmpty && editable != null) {
    if (editable.widget.readOnly) return;
    final v = editable.textEditingValue;
    final sel = v.selection;
    if (!sel.isValid) return;
    final collapsed = v.copyWith(selection: TextSelection.collapsed(offset: math.max(sel.baseOffset, sel.extentOffset)));
    editable.userUpdateTextEditingValue(collapsed.replaced(sel, text), SelectionChangedCause.keyboard);
    return;
  }
  Actions.maybeInvoke(ctx, const PasteTextIntent(SelectionChangedCause.keyboard));
}

/// The `antenna/paste` channel from the macOS Runner.
class PasteBridge {
  PasteBridge._();
  static final instance = PasteBridge._();

  static const channel = MethodChannel('antenna/paste');
  bool _attached = false;

  /// Listen to the Runner (once; nothing arrives on Linux).
  void attach() {
    if (_attached) return;
    _attached = true;
    channel.setMethodCallHandler(handle);
  }

  /// A message from the Runner (public for tests).
  @visibleForTesting
  Future<Object?> handle(MethodCall call) async {
    if (call.method != 'paste') return null;
    final a = call.arguments;
    final text = a is Map ? a['text'] : null;
    pasteIntoFocus(text is String ? text : null);
    return null;
  }
}

/// Image data on the system clipboard, as PNG. Replaced in tests.
abstract class ClipboardImages {
  Future<Uint8List?> read();

  static ClipboardImages instance = RunnerClipboardImages();
}

/// The Runner's reader: `antenna/clipboard` `image`. A Runner without it (`flutter test`, an older build) or a
/// failure means no image.
class RunnerClipboardImages implements ClipboardImages {
  static const channel = MethodChannel('antenna/clipboard');

  @override
  Future<Uint8List?> read() async {
    try {
      final bytes = await channel.invokeMethod<Uint8List>('image');
      return bytes == null || bytes.isEmpty ? null : bytes;
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      debugPrint('clipboard image: $e');
      return null;
    }
  }
}

/// Pictures or files pasted into a chat's field, as copies in the outgoing folder: the chat sends them through its send
/// review ([PasteFilesScope] in ui/chat/paste_files.dart).
class PasteFilesIntent extends Intent {
  const PasteFilesIntent(this.paths);
  final List<String> paths;
}

/// Hands pasted copies to the chat whose field has the focus. `false` when no chat takes them: they are deleted.
bool pasteFilesIntoFocus(List<String> paths) {
  if (paths.isEmpty) return false;
  final ctx = FocusManager.instance.primaryFocus?.context;
  final intent = PasteFilesIntent(paths);
  if (ctx != null && ctx.mounted) {
    final action = Actions.maybeFind<PasteFilesIntent>(ctx, intent: intent);
    if (action != null && action.isEnabled(intent)) {
      Actions.invoke(ctx, intent);
      return true;
    }
  }
  for (final p in paths) {
    OutgoingStaging.instance?.release(p);
  }
  return false;
}

/// The iPhone's pasteboard beyond text (T-35): pictures, videos and files, read by the Runner into the outgoing folder
/// (`antenna/clipboard`, ios/Runner/AntennaPaste.swift). `null` where the Runner has no such reader (a computer,
/// Android, tests that do not set one): the fields then paste text and, on a computer, images as before.
class ClipboardFiles with WidgetsBindingObserver {
  ClipboardFiles({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('antenna/clipboard');

  static ClipboardFiles? instance;

  final MethodChannel _channel;

  /// The pasteboard holds pictures or files and no text: the chat fields offer Paste. Asked without reading them.
  final available = ValueNotifier<bool>(false);

  bool _attached = false;

  /// Listens to the Runner, tells it where copies go, and asks what the pasteboard holds now and whenever the app is
  /// back in front (another app may have copied something meanwhile).
  Future<void> attach() async {
    if (_attached) return;
    _attached = true;
    _channel.setMethodCallHandler(handle);
    WidgetsBinding.instance.addObserver(this);
    await _invoke('configure', {'root': OutgoingStaging.instance?.root});
    await refresh();
  }

  void detach() {
    if (!_attached) return;
    _attached = false;
    _channel.setMethodCallHandler(null);
    WidgetsBinding.instance.removeObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(refresh());
  }

  Future<void> refresh() async {
    available.value = await _invoke('hasFiles', null) == true;
  }

  /// Reads what the pasteboard holds into the outgoing folder: the copies' paths, in the pasteboard's order (a Paste
  /// the person tapped in a menu Flutter draws, or Cmd+V on a keyboard; iOS may ask "Allow Paste?" for these).
  Future<List<String>> read() async {
    final root = OutgoingStaging.instance?.root;
    if (root == null) return const [];
    return _owned(await _invoke('files', {'root': root}));
  }

  /// The Runner's calls: `pasted {paths}` after the edit menu's Paste read the pasteboard, `changed` when it changed.
  @visibleForTesting
  Future<Object?> handle(MethodCall call) async {
    switch (call.method) {
      case 'pasted':
        final a = call.arguments;
        pasteFilesIntoFocus(_owned(a is Map ? a['paths'] : null));
      case 'changed':
        await refresh();
    }
    return null;
  }

  /// Only copies in the outgoing folder are taken: anything else the channel names is not ours to send or delete.
  static List<String> _owned(Object? list) => [
        if (list is List)
          for (final p in list)
            if (p is String && (OutgoingStaging.instance?.owns(p) ?? false)) p,
      ];

  Future<Object?> _invoke(String method, Object? args) async {
    try {
      return await _channel.invokeMethod<Object?>(method, args);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      debugPrint('clipboard files: ${e.code}');
      return null;
    }
  }
}
