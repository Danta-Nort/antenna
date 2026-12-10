// SPDX-License-Identifier: AGPL-3.0-only
// The group commands on the wire (CONTROL §40): the fields each request sends (the daemon parses strictly, so a field it
// does not know is an error: `original` is sent only for a smaller copy), the replies and the `group` event, the
// system lines (addition) and a kind from a newer daemon read without failing.

import 'dart:typed_data';

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('requests send only the fields the daemon knows', () {
    expect(const GroupCreateRequest('Family').fields, {'name': 'Family'});
    expect(const GroupInviteRequest(group: 'f00d', contact: 'a1b2').fields, {'group': 'f00d', 'contact': 'a1b2'});
    expect(const GroupMessagesRequest('f00d').fields, {'group': 'f00d'});
    expect(const GroupMessagesRequest('f00d', limit: 200).fields, {'group': 'f00d', 'limit': 200});
    expect(const GroupSendFileRequest(group: 'f00d', path: '/tmp/IMG_0001.heic').fields,
        {'group': 'f00d', 'path': '/tmp/IMG_0001.heic'},
        reason: 'the original is the default: no field says so');
    final r = GroupSendFileRequest(
      group: 'f00d',
      path: '/tmp/small.jpg',
      name: 'IMG_0001.jpg',
      original: false,
      width: 4032,
      height: 3024,
      durationMs: 1500,
      posterJpeg: Uint8List.fromList([1, 2, 3]),
    );
    expect(r.cmd, 'group_send_file');
    expect(r.fields, {
      'group': 'f00d',
      'path': '/tmp/small.jpg',
      'name': 'IMG_0001.jpg',
      'original': false,
      'width': 4032,
      'height': 3024,
      'duration_ms': 1500,
      'poster_base64': 'AQID',
    });
  });

  test('replies, members with their links, messages with files and system lines', () {
    final g = Reply.fromJson({
      'type': 'group',
      'group_id': 'ab' * 32,
      'name': 'Family',
      'status': 'member',
      'epoch': 2,
      'sequencer': true,
      'members': [
        {'member_id': '01' * 32, 'you': true, 'sequencer': true},
        {'member_id': '02' * 32, 'contact': 'bob', 'link_id': 'cd' * 32, 'you': false, 'sequencer': false},
      ],
    });
    expect(g, isA<GroupReply>());
    final info = (g as GroupReply).group;
    expect(info.isMember, isTrue);
    expect(info.members[1].linkId, 'cd' * 32);
    expect(info.members[0].linkId, isNull);

    final ms = Reply.fromJson({
      'type': 'group_messages',
      'group_id': 'ab' * 32,
      'messages': [
        {
          'id': '10' * 32,
          'author': '02' * 32,
          'own': false,
          'ts': 5,
          'kind': 'event',
          'event': {'change': 'added', 'member': '03' * 32, 'you': false, 'by': '01' * 32, 'by_you': true},
        },
        {
          'id': '11' * 32,
          'author': '02' * 32,
          'contact': 'bob',
          'link_id': 'cd' * 32,
          'own': false,
          'ts': 6,
          'kind': 'file',
          'file_name': 'IMG_0001.heic',
          'file': {
            'id': '0f' * 16,
            'size': 3000000,
            'sender_mime': 'image/heic',
            'original': true,
            'width': 4032,
            'height': 3024,
            'link_id': 'cd' * 32,
          },
        },
        {'id': '12' * 32, 'author': '02' * 32, 'own': false, 'ts': 7, 'kind': 'poll'},
      ],
    }) as GroupMessagesReply;
    expect(ms.messages, hasLength(3));
    expect(ms.messages[0].line!.byYou, isTrue);
    expect(ms.messages[0].line!.contact, isNull);
    expect(ms.messages[1].file!.senderMime, startsWith('image/'));
    expect(ms.messages[1].file!.original, isTrue);
    expect(ms.messages[1].linkId, 'cd' * 32);
    expect(ms.messages[2].kind, 'poll', reason: 'a kind from a newer daemon is read, and the window skips it');

    final sent = Reply.fromJson({'type': 'group_sent', 'group_id': 'ab' * 32, 'id': '13' * 32, 'file_id': '0e' * 16});
    expect((sent as GroupSentReply).fileId, '0e' * 16);
    expect(Reply.fromJson({'type': 'groups', 'groups': []}), isA<GroupsReply>());
  });

  test('the group event, with and without a message', () {
    final e = XEvent.fromJson({
      'kind': 'group',
      'group_id': 'ab' * 32,
      'change': 'message',
      'message': {'id': '14' * 32, 'author': '02' * 32, 'own': false, 'ts': 1, 'kind': 'text', 'text': 'hi'},
    });
    expect(e, isA<GroupEvent>());
    expect((e as GroupEvent).message!.text, 'hi');
    final m = XEvent.fromJson({'kind': 'group', 'group_id': 'ab' * 32, 'change': 'members'}) as GroupEvent;
    expect(m.message, isNull);
    expect(m.change, 'members');
  });

  test('delivery marks (D-191): the request, the count on a message, the status reply and the event', () {
    expect(const GroupMessageStatusRequest('f00d').fields, {'group': 'f00d'});
    expect(const GroupMessageStatusRequest('f00d', id: 'c0ffee00').fields, {'group': 'f00d', 'id': 'c0ffee00'});
    expect(const GroupMessageStatusRequest('f00d').cmd, 'group_message_status');
    final r = Reply.fromJson({
      'type': 'group_messages',
      'group_id': 'ab' * 32,
      'messages': [
        {
          'id': '0c' * 32,
          'author': '01' * 32,
          'own': true,
          'ts': 1,
          'kind': 'text',
          'text': 'hi',
          'delivery': {'id': '0c' * 32, 'delivered_to': 2, 'recipients': 3},
        },
        {'id': '0d' * 32, 'author': '02' * 32, 'own': false, 'ts': 2, 'kind': 'text', 'text': 'yo'},
      ],
    }) as GroupMessagesReply;
    expect(r.messages[0].delivery?.deliveredTo, 2);
    expect(r.messages[0].delivery?.recipients, 3);
    expect(r.messages[0].delivery?.all, isFalse);
    expect(r.messages[1].delivery, isNull, reason: 'someone else\'s message, or an older daemon');
    final s = Reply.fromJson({
      'type': 'group_message_status',
      'group_id': 'ab' * 32,
      'id': '0c' * 32,
      'delivered_to': 1,
      'recipients': 2,
      'members': [
        {'member_id': '02' * 32, 'contact': 'alice', 'link_id': 'cd' * 32, 'state': 'delivered', 'at': 5, 'sequencer': true},
        {'member_id': '03' * 32, 'state': 'with_admin'},
      ],
    });
    expect(s, isA<GroupMessageStatusReply>());
    final st = s as GroupMessageStatusReply;
    expect((st.deliveredTo, st.recipients), (1, 2));
    expect(st.members[0].state, GroupMark.delivered);
    expect(st.members[0].sequencer, isTrue);
    expect(st.members[0].at, 5);
    expect(st.members[1].contact, isNull);
    expect(st.members[1].state, GroupMark.withAdmin);
    final e = XEvent.fromJson({
      'kind': 'group',
      'group_id': 'ab' * 32,
      'change': 'delivery',
      'delivery': {'id': '0c' * 32, 'delivered_to': 3, 'recipients': 3},
    }) as GroupEvent;
    expect(e.change, 'delivery');
    expect(e.message, isNull);
    expect(e.delivery?.all, isTrue);
  });
}
