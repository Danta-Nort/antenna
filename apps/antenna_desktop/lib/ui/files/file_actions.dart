// SPDX-License-Identifier: AGPL-3.0-only
// File decisions (owner): preview, accept, reject; attaching by file picker (the composer sends on Send). The daemon
// enforces the rules: it accepts a threat or an unchecked file only with `force` and the owner password, and a special
// name (dotfile, auto-executable) only with a separate permission.

import 'dart:async';

import 'package:file_selector/file_selector.dart' as fs;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;

import '../../host/outgoing_staging.dart';
import '../../host/smaller_media.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/diagnostics.dart';
import '../../state/files.dart';
import '../../state/media.dart' show albumMax;
import '../../state/messages.dart';
import '../../state/owner_auth.dart';
import '../../state/send_review.dart' show ChatReview;
import '../../state/touch_id.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../groups/media_many.dart';
import '../security/owner_confirm.dart';
import '../security/touch_id_text.dart';
import '../send/send_review.dart';
import '../widgets/dialog_shell.dart';
import '../widgets/x_buttons.dart';
import 'preview_dialog.dart';
import 'rename_dialog.dart';

/// File choice through the system dialog. Replaced in tests (`flutter test` has no plugins).
abstract class FileChooser {
  /// [confirm] is the label of the system dialog's button.
  Future<String?> pick(String confirm);

  static FileChooser instance = _SystemChooser();
}

/// A [FileChooser] that also takes several files in one pick (the computer's file dialog, D-228).
abstract interface class ManyFileChooser implements FileChooser {
  /// The picked files in the dialog's order; empty when it was closed.
  Future<List<String>> pickMany(String confirm);
}

class _SystemChooser implements ManyFileChooser {
  @override
  Future<String?> pick(String confirm) async => (await fs.openFile(confirmButtonText: confirm))?.path;

  @override
  Future<List<String>> pickMany(String confirm) async =>
      [for (final f in await fs.openFiles(confirmButtonText: confirm)) f.path];
}

/// A file error in plain words.
String describeFileError(AppLocalizations l, Object? e) => switch (e) {
      XControlException(code: 'file_quota_exceeded') => l.filesErrQuota,
      XControlException(code: XErrorCode.badFileName) => l.filesErrBadName,
      XControlException(code: XErrorCode.fileNameTaken) => l.filesErrNameTaken,
      XControlException(code: 'level_forbids_files') => l.filesErrLevel,
      XControlException(code: 'denied') => l.filesErrDenied,
      XControlException(code: 'transfer_failed') => l.filesErrTransfer,
      XControlException(code: 'not_found') => l.filesErrNotFound,
      SmallerMediaException() => l.filesErrSmaller,
      null => l.filesErrUnknown,
      final Object o => describeError(l, o),
    };

/// What the check said about a file, in plain words for a person (D-165, as built 2026-12-01): never the finding's
/// code, its English detail or a command. A computer shows the code and the detail under these words.
String findingText(AppLocalizations l, FileFinding x) => switch (x.code) {
      'sandbox_unavailable' => l.filesFindingUnchecked,
      'worker_crashed' || 'check_input' || 'timeout' || 'worker_timeout' || 'worker_bad_code' => l.filesFindingNotFinished,
      'corrupt' || 'hash_mismatch' => l.filesFindingDamaged,
      'malformed_media' || 'media_unverified' => l.filesFindingMedia,
      _ => switch (x.severity) {
          'threat' => l.filesFindingThreat,
          'warn' => l.filesFindingWarn,
          _ => l.filesFindingOther,
        },
    };

/// What a file the own-computer rules hold is (D-130), worded like a browser's download warning: the danger in
/// plain words, never a refusal. Only for [FileHeld.holdsByRule].
String heldWarningText(AppLocalizations l, FileInfo f) => switch (f.held?.code) {
      'executable' => f.mime == null ? l.filesHeldExecutableNoMime : l.filesHeldExecutable(f.mime!),
      'installer' => l.filesHeldInstaller,
      'uninspected' => l.filesHeldUninspected,
      'threat' => l.filesHeldThreat,
      _ => l.filesHeldCheckFailed,
    };

/// Attach files to the selected link's chat through the system's picker: on a phone several photos and videos at once,
/// in the order picked, into the send review (T-29), whose Send shares them as one album (T-22); on a computer the
/// files picked in the file dialog into the composer (copied when small, like a drop), up to one album ([albumMax]).
Future<void> pickAndAttach(BuildContext context) {
  final confirm = context.l.filesChooserSend;
  return _pickAndAttach(context, () => MediaManyPicker.pick(confirm));
}

/// [pickAndAttach] with another picker (the phone's Files picker, "+" → File): the path it gives goes into the open
/// chat's send review on a phone, its composer on a computer.
Future<void> pickAndAttachWith(BuildContext context, Future<String?> Function() pick) =>
    _pickAndAttach(context, () async {
      final path = await pick();
      return path == null ? const <String>[] : [path];
    });

Future<void> _pickAndAttach(BuildContext context, Future<List<String>> Function() pick) async {
  final m = AppScope.read(context);
  final c = m.selected;
  if (c == null) return;
  final l = context.l;
  List<String> paths;
  try {
    paths = await pick();
  } on PlatformException catch (e, st) {
    // The system's picker did not open or did not answer: say so, and tell Support (D-183)
    m.reportProblem(DiagKind.appError, e, stack: st);
    if (context.mounted) _snack(context, l.filesPickFailed);
    return;
  }
  if (!context.mounted) return;
  // A computer's dialog takes any number: one album's worth, as the phone's review takes (D-228)
  if (!m.phone && paths.length > albumMax) {
    _snack(context, l.reviewLimit(albumMax));
    paths = paths.sublist(0, albumMax);
  }
  // The chat the picker was opened from gets them, in the order picked
  await attachAll(context, c.linkId, paths);
}

/// What was picked, taken, shared or pasted for [linkId]'s chat: on a phone the send review over all of it (T-29), the
/// one screen every way of attaching goes through; on a computer chips in the composer, in order.
Future<void> attachAll(BuildContext context, String linkId, List<String> paths) async {
  if (paths.isEmpty) return;
  final m = AppScope.read(context);
  if (m.phone) {
    await openSendReview(context, ChatReview(linkId, m.openThreadOf(linkId)), paths);
    return;
  }
  for (final path in paths) {
    await attachPicked(m, linkId, path);
  }
}

/// A picked file ([path]) waits in [linkId]'s composer until Send, as every attachment on a computer does: copied into
/// the outgoing folder when small (OutgoingStaging), then a chip above the field.
Future<void> attachPicked(AppModel m, String linkId, String path) async {
  final staging = OutgoingStaging.instance;
  try {
    m.stageAttachment(linkId, staging == null ? StagedFile(path) : await staging.stageFile(path));
  } on Object catch (e) {
    // A file that could not be copied for sending: nothing waits, and "+" is ready for the next one
    debugPrint('attach: not staged: ${e.runtimeType}');
  }
}

/// A secret in a file waiting in the composer: the owner approves (password), then that file is sent with
/// `approval_id`. The caption stays in the field for the next Send.
Future<void> approveStaged(BuildContext context, String linkId, StagedAttachment a) async {
  final m = AppScope.read(context);
  final l = context.l;
  final id = a.approvalId!;
  final (done, err) = await confirmApproval(context, id,
      action: l.filesApproveAction(a.name), detail: l.filesApproveDetail, cli: 'antenna approve $id');
  if (!done) {
    if (err != null && context.mounted) _snack(context, describeError(l, err));
    return;
  }
  await m.sendStaged(linkId, only: a);
}

/// A secret in the file being sent: the owner approves (password) and sends with `approval_id`.
Future<void> approveAndShare(BuildContext context, OutgoingFile o) async {
  final m = AppScope.read(context);
  final l = context.l;
  final id = o.approvalId!;
  final (done, err) = await confirmApproval(context, id,
      action: l.filesApproveAction(o.name), detail: l.filesApproveDetail, cli: 'antenna approve $id');
  if (!done) {
    if (err != null && context.mounted) _snack(context, describeError(l, err));
    return;
  }
  await m.shareFile(o.linkId, o.path, approvalId: id, retry: o);
}

/// Accept: the normal path; a threat or unchecked file needs `force` with the password; a special name needs a
/// separate permission. A name taken by another file asks nothing: the daemon saves the file under the next free
/// number (`report (2).pdf`, D-128) and the card says "Saved as …"; the same file under the name is accepted without
/// a copy (preview.8: `duplicate`). "Another name" (rename_dialog.dart: it checks names as they are typed and shows
/// every refusal) opens only for a name the daemon cannot use (`bad_file_name`), and for `file_name_taken` from a
/// daemon older than D-128 or one whose every numbered name is taken. [keep]: Keep anyway on a file the own-computer
/// rules hold (D-130): always the password and `force`, which the daemon requires for such a file.
Future<void> acceptFileFlow(BuildContext context, FileInfo f, {required int level, bool keep = false}) async {
  final m = AppScope.read(context);
  final l = context.l;
  final force = keep || f.needsForce;
  final action =
      keep ? l.filesKeepAction(f.name) : (f.verdict == 'threat' ? l.filesForceThreatAction : l.filesForceFailedAction);
  final detail = keep ? heldWarningText(l, f) : l.filesForceDetail;
  final cli = 'antenna files accept ${f.id.substring(0, 8)} --force';
  // Forcing takes the owner: one touch when Touch ID is on (D-131), otherwise the password.
  OwnerAuth? auth;
  if (force && m.touchIdReady) {
    auth = TouchAuth(touchIdConfirmReason(l, action));
  } else if (force) {
    final pw = await askOwnerPassword(context, action: action, detail: detail, cli: cli);
    if (pw == null) return;
    auth = PasswordAuth(pw);
  }
  var allowSpecial = false;
  // One accept under [name]: the daemon's error, `null`, or [AcceptDeclined] when the owner declined the special-name
  // question.
  Future<Object?> accept(String? name) async {
    while (true) {
      final err = await m.acceptFile(f.id, name: name, force: force, allowSpecial: allowSpecial, auth: auth);
      if (err is XControlException && err.code == XErrorCode.approvalRequired && !allowSpecial && context.mounted) {
        if (await _confirmSpecial(context, f) != true) return const AcceptDeclined();
        allowSpecial = true;
        continue;
      }
      return err;
    }
  }

  var err = await accept(null);
  // A touch that did not go through: the password, saying why, then once more.
  if (auth is TouchAuth && TouchIdMixin.fallbackFor(err) != TouchIdFallback.none && context.mounted) {
    final pw =
        await askOwnerPassword(context, action: action, detail: detail, cli: cli, note: touchIdFallbackNote(l, m, err));
    if (pw == null) return;
    auth = PasswordAuth(pw);
    err = await accept(null);
  }
  if (err == null || err is AcceptDeclined || !context.mounted) return;
  if (err is XControlException && (err.code == XErrorCode.fileNameTaken || err.code == XErrorCode.badFileName)) {
    await showFileRenameDialog(context, f, refused: err, accept: accept);
    return;
  }
  _snack(context, l.filesNotAccepted(describeFileError(l, err)));
}

/// Withdraw a sent file the contact has not answered (preview.5). The card shows the result; an error is said once.
Future<void> withdrawFileFlow(BuildContext context, FileInfo f) async {
  final l = context.l;
  final err = await AppScope.read(context).withdrawFile(f);
  if (err == null || !context.mounted) return;
  _snack(
      context,
      switch (err) {
        XControlException(code: XErrorCode.unknownCommand) => l.filesWithdrawUnsupported,
        XControlException(code: 'not_found') => l.filesWithdrawNotFound,
        _ => l.filesNotWithdrawn(describeFileError(l, err)),
      });
}

/// Download a file that waits for the owner's tap (D-174); the row's state follows the download. An error is said once.
Future<void> fetchFileFlow(BuildContext context, FileInfo f) async {
  final l = context.l;
  final err = await AppScope.read(context).fetchFile(f);
  if (err != null && context.mounted) _snack(context, l.filesNotDownloaded(describeFileError(l, err)));
}

/// Download under a file that waits for the owner's tap (a contact kept at Limited, D-174): the primary action, at the
/// theme's primary size (56 on the phone). The download and the check follow as for any file.
class FetchOnTap extends StatelessWidget {
  const FetchOnTap(this.f, {super.key});
  final FileInfo f;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 4, bottom: 2),
        child: FilledButton.icon(
          key: Key('file-fetch-${f.id.substring(0, 8)}'),
          onPressed: () => fetchFileFlow(context, f),
          icon: const Icon(Icons.download_rounded, size: 18),
          label: Text(context.l.filesDownload),
        ),
      );
}

Future<void> rejectFileFlow(BuildContext context, FileInfo f) async {
  final l = context.l;
  final err = await AppScope.read(context).rejectFile(f.id);
  if (err != null && context.mounted) _snack(context, l.filesNotRejected(describeFileError(l, err)));
}

Future<bool?> _confirmSpecial(BuildContext context, FileInfo f) => showXDialog<bool>(
      context,
      (ctx) => XDialogShell(
        title: ctx.l.filesSpecialTitle,
        icon: Icons.warning_amber_rounded,
        width: 480,
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(ctx.l.commonCancel)),
          FilledButton(
            key: const Key('file-allow-special'),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.l.filesSpecialAllow),
          ),
        ],
        child: Text(ctx.l.filesSpecialText(f.name), style: XText.body),
      ),
    );

void _snack(BuildContext context, String text) =>
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));

/// A file the own-computer rules hold (D-130): Delete and Keep anyway, as a browser's download warning offers. Delete
/// comes first and is the filled one; nothing here takes the focus, so Enter never keeps the file. Keep anyway asks
/// the owner password.
class HeldFileButtons extends StatelessWidget {
  const HeldFileButtons(this.f, {super.key, required this.level});
  final FileInfo f;
  final int level;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
      FilledButton(
        key: Key('file-delete-${f.id.substring(0, 8)}'),
        onPressed: () => rejectFileFlow(context, f),
        child: Text(l.filesDelete),
      ),
      OutlinedButton(
        key: Key('file-keep-${f.id.substring(0, 8)}'),
        onPressed: () => acceptFileFlow(context, f, level: level, keep: true),
        child: Text(l.filesKeepAnyway),
      ),
    ]);
  }
}

/// Decision buttons for a checked incoming file.
class FileDecisionButtons extends StatelessWidget {
  const FileDecisionButtons(this.f, {super.key, required this.level, this.showPreview = true});
  final FileInfo f;
  final int level;

  /// Not needed inside the preview window itself.
  final bool showPreview;

  @override
  Widget build(BuildContext context) {
    // A file the own-computer rules hold: Delete and Keep anyway, here and in the preview window alike.
    if (f.held?.holdsByRule ?? false) return HeldFileButtons(f, level: level);
    final l = context.l;
    final dest = fileDestForLevel(level);
    final acceptLabel = f.needsForce
        ? (f.verdict == 'threat' ? l.filesAcceptDespiteThreat : l.filesAcceptDespiteUnchecked)
        : switch (dest) {
            null => l.filesAccept,
            'project' => l.filesAcceptIntoProject,
            final d => l.filesAcceptInto(d),
          };
    final accept = f.needsForce
        ? OutlinedButton(
            key: Key('file-accept-${f.id.substring(0, 8)}'),
            style: XButtons.destructiveFilled(),
            onPressed: () => acceptFileFlow(context, f, level: level),
            child: Text(acceptLabel),
          )
        : FilledButton(
            key: Key('file-accept-${f.id.substring(0, 8)}'),
            onPressed: () => acceptFileFlow(context, f, level: level),
            child: Text(acceptLabel),
          );
    final reject = f.needsForce
        ? FilledButton(
            key: Key('file-reject-${f.id.substring(0, 8)}'),
            onPressed: () => rejectFileFlow(context, f),
            child: Text(l.filesReject),
          )
        : TextButton(
            key: Key('file-reject-${f.id.substring(0, 8)}'),
            onPressed: () => rejectFileFlow(context, f),
            child: Text(l.filesReject),
          );
    return Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
      reject,
      if (showPreview)
        OutlinedButton.icon(
        key: Key('file-preview-${f.id.substring(0, 8)}'),
        onPressed: () => showFilePreview(context, f, level: level),
        icon: const Icon(Icons.visibility_outlined, size: 16),
        label: Text(l.filesSafePreview),
      ),
      accept,
    ]);
  }
}
