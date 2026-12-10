// SPDX-License-Identifier: AGPL-3.0-only
// Recording a call with everyone's consent (x-control/9, CONTROL §43; experimental): the requests. A part of
// requests.dart. A daemon without them answers `unknown_command`: the Record button stays off.

part of 'requests.dart';

/// Ask the contact of a running call to allow recording the voice (and the video). Reply: `recording`.
final class RecordAskRequest extends XRequest {
  const RecordAskRequest({required this.call, required this.video});
  final String call;
  final bool video;
  @override
  String get cmd => 'record_ask';
  @override
  Json get fields => {
    'call': call,
    'kinds': ['audio', if (video) 'video'],
  };
}

/// This side's answer to the contact's ask; [cannot]: this device cannot record itself. Reply: `recording`.
final class RecordConsentRequest extends XRequest {
  const RecordConsentRequest({required this.call, required this.audio, this.video, this.cannot = false});
  final String call;
  final bool audio;
  final bool? video;
  final bool cannot;
  @override
  String get cmd => 'record_consent';
  @override
  Json get fields => {'call': call, 'audio': audio, if (video != null) 'video': video, if (cannot) 'cannot': true};
}

/// Stop recording, or withdraw an ask, for everyone. Reply: `recording`.
final class RecordStopRequest extends XRequest {
  const RecordStopRequest(this.call);
  final String call;
  @override
  String get cmd => 'record_stop';
  @override
  Json get fields => {'call': call};
}

/// The choice after the call. Reply: `recording`.
final class RecordDecideRequest extends XRequest {
  const RecordDecideRequest({required this.call, required this.send});
  final String call;
  final bool send;
  @override
  String get cmd => 'record_decide';
  @override
  Json get fields => {'call': call, 'choice': send ? 'send' : 'discard'};
}

/// Delete a finished recording on this device. Reply: `recordings`.
final class RecordDeleteRequest extends XRequest {
  const RecordDeleteRequest(this.call);
  final String call;
  @override
  String get cmd => 'record_delete';
  @override
  Json get fields => {'call': call};
}

/// The recordings this node keeps. Reply: `recordings`.
final class RecordingsRequest extends XRequest {
  const RecordingsRequest();
  @override
  String get cmd => 'recordings';
  @override
  Json get fields => const {};
}

/// This device's screen is being captured during the call, or no longer. Reply: `done`.
final class RecordScreenRequest extends XRequest {
  const RecordScreenRequest({required this.call, required this.captured});
  final String call;
  final bool captured;
  @override
  String get cmd => 'record_screen';
  @override
  Json get fields => {'call': call, 'captured': captured};
}
