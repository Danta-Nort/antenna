// SPDX-License-Identifier: AGPL-3.0-only
// Several photos and videos at once from the system's picker (a group's photos, D-172): `pickMediaMany` on the phone's
// channel (PHPicker with up to 100 and `.current`, Android's Photo Picker; one album, D-228), each the untouched
// original as `pickMedia` copies one (D-159). A computer takes several in its file dialog; a build of the app without
// `pickMediaMany` falls back to the one-file chooser.

import 'dart:io';

import 'package:flutter/services.dart';

import '../files/file_actions.dart' show FileChooser, ManyFileChooser;
import '../phone/media_chooser.dart';

abstract interface class MediaManyPicker {
  /// The paths of the picked originals in the order picked; empty when the person closed the picker.
  Future<List<String>> pickMany();

  /// Set by tests; `null` uses the platform's picker.
  static MediaManyPicker? instance;

  /// [instance], the phone's picker, the computer's file dialog for several, or the one-file chooser ([confirm]: its
  /// button's words).
  static Future<List<String>> pick(String confirm) async {
    final p = instance;
    if (p != null) return p.pickMany();
    final chooser = FileChooser.instance;
    // The phone: several at once under the one-pick guard (ui/phone/media_chooser.dart), one on an older app
    if (chooser is PhoneMediaChooser) return chooser.pickMany(confirm);
    if (chooser is ManyFileChooser) return chooser.pickMany(confirm);
    final one = await chooser.pick(confirm);
    return one == null ? const [] : [one];
  }
}

final class ChannelMediaManyPicker implements MediaManyPicker {
  const ChannelMediaManyPicker();

  static final _channel = MethodChannel(Platform.isAndroid ? 'antenna/android' : 'antenna/ios');

  @override
  Future<List<String>> pickMany() async => await _channel.invokeListMethod<String>('pickMediaMany') ?? const [];
}
