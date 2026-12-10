// SPDX-License-Identifier: AGPL-3.0-only
// Entry point: the Antenna window is a client of the `antennad` daemon (x-control socket). If the daemon does not
// answer and the app bundles `antennad`, the window starts it (macOS: LaunchAgent, Linux: child process, D-UI-10).

import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'host/app_connect.dart';
import 'host/binaries.dart';
import 'host/call_recorder.dart';
import 'host/circle_player.dart';
import 'host/cli_install.dart';
import 'host/control_peer.dart';
import 'host/daemon_host.dart';
import 'host/links.dart';
import 'host/media_show.dart';
import 'host/notifier.dart';
import 'host/ring_alerts.dart';
import 'host/touch_id.dart';
import 'host/updater.dart';
import 'host/webrtc_call.dart';
import 'host/window_bridge.dart';
import 'phone/main_phone.dart';
import 'protocol/x_control.dart';
import 'state/app_model.dart';
import 'state/appearance.dart';
import 'state/chat_prefs.dart';
import 'state/code_mode.dart';
import 'state/diagnostics.dart';
import 'state/invite_link.dart';
import 'state/notes.dart' show NotesLocalStore;
import 'ui/app.dart';
import 'ui/code/code_offer.dart';

Future<void> main(List<String> args) async {
  // A phone runs the core inside the app and has screens of its own (D-152, D-142).
  if (Platform.isIOS || Platform.isAndroid) return mainPhone();
  WidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  // An invite link in the arguments (Linux: .desktop `x-scheme-handler/antenna` → `antenna-desktop %u`). If a window is
  // already open, hand the link to it and exit instead of opening a second window.
  final linkArgs = args.where(looksLikeInviteLink).toList();
  if (Platform.isLinux) {
    final relay = LinkRelay.pathFor(env);
    if (relay != null) {
      if (linkArgs.isNotEmpty && await LinkRelay.forward(relay, linkArgs.first)) exit(0);
      unawaited(LinkRelay.serve(relay, IncomingLinks.instance.add));
    }
  }
  linkArgs.forEach(IncomingLinks.instance.add);
  // macOS delivers antenna:// links to the app (Info.plist CFBundleURLTypes → AppDelegate → channel).
  if (Platform.isMacOS) unawaited(IncomingLinks.instance.attachSystem());
  // Camera photos and videos (HEIC, HEVC) through macOS's own decoders and player (D-165); Linux and Windows have none
  // here, and the conversation says so.
  // A contact's camera photos and videos are first decoded by Quick Look's thumbnail service, out of the app (D-226).
  if (Platform.isMacOS) MediaShow.instance = OsThumbnails.instance = const ChannelMediaShow(phone: false);
  // Video messages (D-213) play in the conversation with macOS's own player (video_player); Linux and Windows have none
  // there, and a circle is its first frame that opens with the system's app. Silent under UI tests.
  if (Platform.isMacOS) {
    CirclePlayers.create = VideoPlayerCircle.new;
    // AVPlayer reads the file in the app's own process here (measured, D-226 item 4): a contact's circle waits for a
    // tap
    CirclePlayers.decodesInApp = true;
    CirclePlayers.muted = env['STILLBYTE_TEST_MUTED'] == '1';
    unawaited(const MethodChannel('antenna/media')
        .invokeMethod<bool>('muted')
        .then((m) => CirclePlayers.muted = CirclePlayers.muted || (m ?? false), onError: (Object _) => false));
  }
  final fallback = defaultSocketPath(env);
  // Socket: --dart-define=ANTENNA_SOCKET=… (handy for `flutter run` with an ssh-forwarded socket; the old X_SOCKET is a
  // fallback), otherwise the environment, as for the `antenna` CLI.
  const defined = String.fromEnvironment('ANTENNA_SOCKET', defaultValue: String.fromEnvironment('X_SOCKET'));
  final socket = defined.isNotEmpty ? defined : fallback;
  final bins = locateCore(env: env, executable: Platform.resolvedExecutable);
  final store = AppearanceStore.forEnv(env);
  final look = store == null ? Appearance() : Appearance.load(store);
  final host = defaultHost(
    xdPath: bins.daemon,
    socketPath: socket,
    defaultSocket: fallback,
    env: env,
    logPath: defaultDaemonLog(env),
  );
  // Windows (D-135): the daemon's endpoint is a named pipe, reached through one `antenna.exe window-bridge` per daemon.
  final bridges = Platform.isWindows && bins.cli != null
      ? WindowBridges(cli: bins.cli!, env: env, defaultSocket: fallback)
      : null;
  final model = AppModel(
    // Who answers on the daemon's socket is checked before the window sends it anything (D-UI-1 as amended 2026-12-07)
    connector: (path) => XControlClient(path, bridge: bridges?.forSocket(path), peerCheck: checkControlPeer),
    socketPath: socket,
    host: host,
    binaries: bins,
    // The terminal command links to the CLI inside the app, not to one found in PATH.
    cliInstaller: bins.bundled && bins.cli != null && (env['HOME'] ?? '').isNotEmpty
        ? CliInstaller(cliPath: bins.cli!, home: env['HOME']!)
        : null,
    // Updates go through the CLI: it verifies the release signature, the window only shows the result.
    updater: bins.cli == null ? null : AntennaUpdater(cliPath: bins.cli!),
    defaultSocket: fallback,
    // Code mode: agent CLIs in terminals inside the window (DESIGN "Code mode").
    agentHost: AgentHost.system(env, cli: bins.cli),
    // Agents → AI apps: Connect edits an app's MCP file (after the owner saw it) or opens its install link.
    connectorFs: SystemConnectorFs(),
    appLauncher: SystemAppLauncher(),
    // Code mode agents come back after an automatic update (D-103): what they need is kept in the settings file.
    agentRuns: store == null ? null : look,
    // Touch ID for owner commands (D-102): the Secure Enclave keys on a Mac; nothing on Linux.
    touchId: ChannelTouchId.forPlatform(env),
    // A contact's agent chats: a stable order, pins, local picture overrides (D-UI-43); this computer only.
    chatPrefs: ChatPrefsStore.forEnv(env),
  )
    // Calls (D-157): WebRTC where the app has it (macOS now); elsewhere the call buttons stay hidden.
    ..callEngine = platformCallEngine()
    // Note to Self's edits and quotes, this device's own (T-30)
    ..notesLocalStore = NotesLocalStore.forEnv(env)
    // A consented recording of a call records this device's own camera and microphone (D-176); none on Linux.
    ..callRecorder = platformCallRecorder()
    // A family member's wake rings here with a sound (CONTROL §42); silent under STILLBYTE_TEST_MUTED=1.
    ..ringAlerts = platformRingAlerts(env);
  // Error reports to Support (D-183): Settings → Support, on unless the person turned it off
  model.errorReportsOn = look.sendErrorReports;
  look.addListener(() => model.errorReportsOn = look.sendErrorReports);
  installErrorReports(model);
  final navigator = GlobalKey<NavigatorState>();
  // On window close: no agent is left running (ask first, then stop them), then stop a child-process daemon and
  // leave a LaunchAgent daemon running.
  AppLifecycleListener(onExitRequested: () async {
    final running = model.liveRuns.length;
    if (running > 0) {
      final ctx = navigator.currentContext;
      if (ctx != null && !await confirmQuitWithAgents(ctx, running)) return AppExitResponse.cancel;
      await model.stopAllRuns();
    }
    await model.onWindowExit();
    return AppExitResponse.exit;
  });
  runApp(XApp(
    model: model,
    appearance: look,
    navigatorKey: navigator,
    // "An agent is waiting for your approval" while the window is not in focus (D-84).
    notifier: systemNotifierFor(env),
  ));
  unawaited(model.connect());
}
