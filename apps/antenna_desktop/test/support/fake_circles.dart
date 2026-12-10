// SPDX-License-Identifier: AGPL-3.0-only
// Video messages (D-213) for widget tests: the iPhone's camera recorder (lib/host/video_notes.dart) and the circle
// player (lib/host/circle_player.dart) as fakes that record nothing, play nothing, and say what they were asked.

import 'dart:async';
import 'dart:io';

import 'package:antenna_desktop/host/circle_player.dart';
import 'package:antenna_desktop/host/video_notes.dart';
import 'package:flutter/widgets.dart';

/// The first box of an MP4 (`ftyp`, brand `isom`): the classifier names it a video.
const mp4Head = [0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D, 0, 0, 2, 0, 0x69, 0x73, 0x6F, 0x6D];

final class FakeVideoNotes implements VideoNotes {
  MicPermission perm = MicPermission.granted;
  final calls = <String>[];

  /// What [stop] reports.
  int takeMs = 4200;

  /// The file [start] wrote.
  String? recording;
  bool front = true;
  final _ended = StreamController<int>.broadcast();

  /// The take reached its limit.
  void end(int ms) => _ended.add(ms);

  @override
  Future<MicPermission> permission() async => perm;

  @override
  Future<bool> requestPermission() async {
    calls.add('request');
    perm = MicPermission.granted;
    return true;
  }

  @override
  Future<void> openSettings() async => calls.add('settings');

  @override
  Future<VideoNoteLive> start(String path, {bool front = true}) async {
    calls.add('start');
    recording = path;
    this.front = front;
    File(path).writeAsBytesSync([...mp4Head, ...List.filled(64, 7)]);
    return VideoNoteLive(texture: 7, front: front);
  }

  @override
  Future<bool> flip() async {
    calls.add('flip');
    front = !front;
    return front;
  }

  @override
  Future<int> stop() async {
    calls.add('stop');
    return takeMs;
  }

  @override
  Future<void> cancel() async {
    calls.add('cancel');
    final p = recording;
    if (p != null && File(p).existsSync()) File(p).deleteSync();
  }

  @override
  Stream<int> get ended => _ended.stream;

  @override
  Future<bool> muted() async => true;
}

/// One fake player: it remembers what it was asked and plays on demand ([advance]).
final class FakeCirclePlayer extends ChangeNotifier implements CirclePlayer {
  FakeCirclePlayer(this.path, {this.length = 4200});
  final String path;
  final int length;
  final calls = <String>[];
  bool closed = false;

  @override
  bool ready = false;

  @override
  int positionMs = 0;

  @override
  int get durationMs => ready ? length : 0;

  @override
  bool playing = false;

  bool looping = false;
  double volume = 1;

  @override
  bool get completed => !looping && ready && positionMs >= length;

  /// The video plays on by [ms] (looping or stopping at its end).
  void advance(int ms) {
    if (!playing) return;
    positionMs += ms;
    if (positionMs >= length) {
      if (looping) {
        positionMs %= length;
      } else {
        positionMs = length;
        playing = false;
      }
    }
    notifyListeners();
  }

  @override
  Future<void> open() async {
    calls.add('open');
    ready = true;
  }

  @override
  Future<void> play() async {
    calls.add('play');
    playing = true;
    notifyListeners();
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    playing = false;
    notifyListeners();
  }

  @override
  Future<void> seek(int ms) async {
    calls.add('seek $ms');
    positionMs = ms;
    notifyListeners();
  }

  @override
  Future<void> setVolume(double v) async {
    calls.add('volume $v');
    volume = CirclePlayers.muted ? 0 : v;
  }

  @override
  Future<void> setLooping(bool on) async {
    calls.add('loop $on');
    looping = on;
  }

  @override
  Widget view() => ColoredBox(key: Key('fake-circle-video-$path'), color: const Color(0xFF203040));

  @override
  Future<void> close() async {
    calls.add('close');
    closed = true;
  }
}

/// Installs fake players; every one made is kept in [made] (by path, the newest last).
final class FakeCirclePlayers {
  FakeCirclePlayers() {
    CirclePlayers.only = null;
    CirclePlayers.create = (path) {
      final p = FakeCirclePlayer(path);
      made.add(p);
      return p;
    };
  }

  final made = <FakeCirclePlayer>[];

  /// The live players of [path].
  Iterable<FakeCirclePlayer> of(String path) => made.where((p) => p.path == path && !p.closed);

  FakeCirclePlayer? liveOf(String path) => of(path).lastOrNull;

  void dispose() {
    CirclePlayers.create = null;
    CirclePlayers.only = null;
  }
}
