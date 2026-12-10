// SPDX-License-Identifier: AGPL-3.0-only
// Recording a call on the wire (x-control/9, CONTROL §43; the shapes of crates/antenna-proto/src/control/recording.rs):
// the requests carry exactly their fields, the reply, the list and the event parse, and an older daemon's call without
// `can_record` keeps the Record button off.

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('recording requests carry exactly their fields', () {
    expect(const RecordAskRequest(call: 'ab', video: true).fields, {
      'call': 'ab',
      'kinds': ['audio', 'video'],
    });
    expect(const RecordAskRequest(call: 'ab', video: false).fields['kinds'], ['audio']);
    expect(const RecordConsentRequest(call: 'ab', audio: true, video: true).fields,
        {'call': 'ab', 'audio': true, 'video': true});
    expect(const RecordConsentRequest(call: 'ab', audio: false, cannot: true).fields,
        {'call': 'ab', 'audio': false, 'cannot': true});
    expect(const RecordStopRequest('ab').cmd, 'record_stop');
    expect(const RecordDecideRequest(call: 'ab', send: false).fields, {'call': 'ab', 'choice': 'discard'});
    expect(const RecordDeleteRequest('ab').cmd, 'record_delete');
    expect(const RecordScreenRequest(call: 'ab', captured: true).fields, {'call': 'ab', 'captured': true});
    expect(const RecordingsRequest().cmd, 'recordings');
  });

  test('the recording reply, the list and the event parse', () {
    final j = {
      'type': 'recording',
      'call': '00112233445566778899aabbccddeeff',
      'contact': 'bob',
      'link_id': 'ab',
      'by_me': false,
      'kinds': ['audio', 'video'],
      'phase': 'sending',
      'asked_ms': 1,
      'started_ms': 2,
      'stopped_ms': 3,
      'mine': 'send',
      'theirs': 'send',
      'dir': '/r',
      'tracks': [
        {'side': 'theirs', 'name': 'video.mov', 'size': 10, 'here': true, 'file': 'f1'},
      ],
      'clock_in_ms': -12,
      'complete': true,
    };
    final r = (Reply.fromJson(j) as RecordingReply).info;
    expect((r.byMe, r.video, r.phase, r.mine, r.theirs, r.dir, r.clockInMs, r.complete),
        (false, true, RecordPhase.sending, 'send', 'send', '/r', -12, true));
    expect((r.tracks.single.mine, r.tracks.single.name, r.tracks.single.here, r.tracks.single.file),
        (false, 'video.mov', true, 'f1'));
    final list = Reply.fromJson({
      'type': 'recordings',
      'recordings': [j],
    }) as RecordingsReply;
    expect(list.recordings.single.call, r.call);
    final e = XEvent.fromJson({...j, 'kind': 'recording'}..remove('type'));
    expect(e, isA<RecordingEvent>());
  });

  test('a call from an older daemon has no Record button and no screen note', () {
    final c = CallInfo.fromJson({'call': 'ab', 'phase': 'answered'});
    expect((c.canRecord, c.contactCapturesScreen), (false, false));
    final d = CallInfo.fromJson({'call': 'ab', 'phase': 'answered', 'can_record': true, 'contact_screen_captured': true});
    expect((d.canRecord, d.contactCapturesScreen), (true, true));
  });
}
