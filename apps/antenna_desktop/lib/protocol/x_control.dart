// SPDX-License-Identifier: AGPL-3.0-only
/// Client for the control protocol of the `antennad` daemon (x-control/1, docs/CONTROL.md). Pure Dart, no Flutter:
/// reused by the mobile build and by utilities. The specification is crates/antenna-proto/src/control.rs.
library;

export 'src/agent_stop_api.dart';
export 'src/bridge_mux.dart'
    show
        BridgeChannel,
        BridgeConnection,
        BridgeException,
        BridgeFrame,
        BridgeMux,
        BridgeStarter,
        ProcessBridgeChannel,
        bridgeIdLimit,
        bridgeMaxConnections,
        bridgeMaxFrame,
        daemonUntrustedCode,
        windowBridgeCommand;
export 'src/calls_api.dart';
export 'src/catalog_api.dart';
export 'src/client.dart' show PeerCheck, XControlClient;
export 'src/closeness_api.dart';
export 'src/contacts_api.dart';
export 'src/core_gate.dart';
export 'src/daemon.dart';
export 'src/daemon_calls.dart' show XDaemonCalls, expectReply;
export 'src/embedded_background.dart';
export 'src/embedded_core.dart';
export 'src/errors.dart';
export 'src/folders_api.dart';
export 'src/groups_api.dart';
export 'src/message_actions_api.dart';
export 'src/models.dart';
export 'src/notes_api.dart';
export 'src/proving_daemon.dart';
export 'src/reactions_api.dart';
export 'src/recording_api.dart';
export 'src/requests.dart';
export 'src/sas.dart';
export 'src/search_api.dart';
export 'src/sent_files_api.dart';
export 'src/sfu_proto.dart';
export 'src/sfu_signal.dart';
export 'src/socket_path.dart';
export 'src/teams_api.dart';
export 'src/typing_api.dart';
