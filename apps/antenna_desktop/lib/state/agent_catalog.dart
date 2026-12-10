// SPDX-License-Identifier: AGPL-3.0-only
// The Agents tab's state (CONTROL §48, D-205; experimental). The catalog comes from the node's own directory
// (`agent_catalog`): loaded when the tab opens and on pull-to-refresh, kept in memory while the app runs. Nothing about
// agents is in the app itself: what a server offers is its operator's file. "Mine" is computed from the contacts the
// app already has: those whose proven `@name` is in the catalog, and Support; personal assistants first.
//
// "Write" adds a catalog agent by `@name` at level 2 with no password (the core checks the name against the catalog it
// fetched itself and asks for none) and opens its chat at once, without waiting for any acceptance.
//
// "Create an assistant" sends the factory one text and waits up to [assistantWait] for its answer, which names the new
// assistant's `@name`: that name is added the same way (the core takes it without the password because the factory's
// own message named it) and its chat opens. No answer in time, or an answer without an `@name`: the factory's chat,
// where its line says what happened.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';
import 'app_model.dart';
import 'support_contact.dart';

/// The level a catalog agent is added at: relay only, no presence (the Support contact's, D-180).
const catalogAgentTrust = 2;

/// Where loading the catalog is.
enum CatalogLoad {
  /// Not asked yet.
  idle,

  /// Asked; nothing shown yet.
  loading,

  /// [AgentCatalogModel.catalog] is what the directory serves (possibly empty).
  ready,

  /// It could not be loaded and there is no earlier copy (no connection).
  failed,
}

/// The catalog as the tab shows it.
class AgentCatalogModel extends ChangeNotifier {
  AgentCatalogModel(this._daemon);

  final XDaemon Function() _daemon;

  AgentCatalog catalog = AgentCatalog.empty;
  CatalogLoad load = CatalogLoad.idle;
  Future<void>? _running;

  /// "Create an assistant" is waiting for the factory (the row shows its progress in place).
  bool get creating => _creating;
  bool _creating = false;

  set creating(bool v) {
    if (v == _creating) return;
    _creating = v;
    notifyListeners();
  }

  /// Load the catalog (once at a time). An earlier copy stays shown when a refresh fails; a core without the command
  /// (older than D-205) has an empty catalog.
  Future<void> refresh() => _running ??= _refresh().whenComplete(() => _running = null);

  /// Load it the first time the tab is shown.
  void ensureLoaded() {
    if (load == CatalogLoad.idle) unawaited(refresh());
  }

  Future<void> _refresh() async {
    if (load != CatalogLoad.ready) {
      load = CatalogLoad.loading;
      notifyListeners();
    }
    try {
      catalog = await _daemon().agentCatalog();
      load = CatalogLoad.ready;
    } on XControlException catch (e) {
      if (e.code == XErrorCode.unknownCommand) {
        catalog = AgentCatalog.empty;
        load = CatalogLoad.ready;
      } else if (load != CatalogLoad.ready) {
        load = CatalogLoad.failed;
      }
    } on XClientException {
      if (load != CatalogLoad.ready) load = CatalogLoad.failed;
    }
    notifyListeners();
  }
}

/// One row of "Mine": a contact, and its catalog entry when it has one (Support, the factory's assistants and the
/// agents known by A2's marks have none).
@immutable
final class MyAgent {
  const MyAgent(this.contact, this.entry, {this.madeByFactory = false, this.serviceNode = false});
  final ContactInfo contact;
  final CatalogAgent? entry;

  /// A personal assistant the catalog's factory made, recognized by its `@name`'s prefix (D-208): shown under the
  /// contact's own name and picture.
  final bool madeByFactory;

  /// A contact whose node says it is a service node (`service/1`, D-230) and that no catalog entry names: an assistant
  /// that serves this person, which the public catalog never lists (D-233).
  final bool serviceNode;

  bool get support => isSupportContact(contact);
  bool get assistant => madeByFactory || serviceNode || (entry?.assistant ?? false);
}

/// The contact added by [at] (its proven `@name`), if the person has it.
ContactInfo? contactOfAgent(Iterable<ContactInfo> contacts, String at) {
  for (final c in contacts) {
    if (c.username?.toLowerCase() == at) return c;
  }
  return null;
}

/// "Mine": the contacts whose proven `@name` is in [catalog] or starts with its assistant prefix (the factory's
/// assistants), and Support; and, since the public catalog lists no assistant that serves one person (D-233), the ones
/// A2 marks (D-230): a service node by its own word is a personal assistant, a contact the owner moved to Agents
/// ([kinds], `folders_kind`) an agent, unless the owner moved it to People. Personal assistants first, then the other
/// agents in the contacts' order, Support last.
List<MyAgent> myAgents(Iterable<ContactInfo> contacts, AgentCatalog catalog, {Map<String, String> kinds = const {}}) {
  final assistants = <MyAgent>[];
  final agents = <MyAgent>[];
  MyAgent? support;
  for (final c in contacts) {
    if (isSupportContact(c)) {
      support = MyAgent(c, null);
      continue;
    }
    final e = catalog.agent(c.username);
    if (e == null) {
      final word = kinds['link:${c.linkId}'];
      if (catalog.isFactoryAssistant(c.username)) {
        assistants.add(MyAgent(c, null, madeByFactory: true));
      } else if (c.peerService && word != FolderChatKind.person) {
        assistants.add(MyAgent(c, null, serviceNode: true));
      } else if (word == FolderChatKind.agent) {
        agents.add(MyAgent(c, null));
      }
      continue;
    }
    (e.assistant ? assistants : agents).add(MyAgent(c, e));
  }
  return [...assistants, ...agents, ?support];
}

/// The one text the assistant factory gets: the name and the picture the person chose, and the app's language (the
/// assistant's own language until the person writes in another).
String createAssistantText(String name, String? icon, {String? lang}) => jsonEncode({
      'create_assistant': {'name': name.trim(), 'icon': ?icon, 'lang': ?lang},
    });

/// How long "Create an assistant" waits for the factory's answer before it opens the factory's chat instead.
const assistantWait = Duration(seconds: 45);

/// The first `@name` token of [text] (an `@` not right after a letter, digit or `_`, then a name), lower case and
/// without the `@`; `null` when there is none.
String? firstMention(String text) {
  final m = RegExp(r'(?<![A-Za-z0-9_])@([A-Za-z][A-Za-z0-9_]{2,31})(?![A-Za-z0-9_])').firstMatch(text);
  return m?.group(1)?.toLowerCase();
}

/// What "Write" did.
sealed class AgentChatOutcome {
  const AgentChatOutcome();
}

/// The chat of this contact is selected: open it.
final class AgentChatOpened extends AgentChatOutcome {
  const AgentChatOpened(this.linkId);
  final String linkId;
}

/// The agent's node cannot be reached now: the core keeps trying ([PendingInfo]); its chat waits in the list.
final class AgentChatPending extends AgentChatOutcome {
  const AgentChatPending(this.pending);
  final PendingInfo pending;
}

/// It could not be added (the reason for the log, never shown as is).
final class AgentChatFailed extends AgentChatOutcome {
  const AgentChatFailed(this.error);
  final Object error;
}

final _models = Expando<AgentCatalogModel>('agentCatalog');

extension AgentCatalogActions on AppModel {
  /// The catalog for the tab, kept while the app runs.
  AgentCatalogModel get agentCatalog => _models[this] ??= AgentCatalogModel(() => daemon);

  /// "Write" to the catalog agent [at]: its chat when the person has it, else add it at level 2 with no password and
  /// select its chat at once. [text] is sent first (the assistant factory's request).
  Future<AgentChatOutcome> openAgentChat(String at, {String? text}) async {
    try {
      var c = contactOfAgent(contacts, at);
      if (c == null) {
        final r = await daemon.contactAdd(at,
            trust: catalogAgentTrust, password: '', name: profileStore?.profileName?.trim());
        await refreshContacts();
        if (r case PendingReply(:final info)) {
          if (text != null) await daemon.send(info.id, text, wait: Duration.zero);
          await refreshContacts();
          return AgentChatPending(info);
        }
        if (r case LinkedReply(:final linkId) when linkId.isNotEmpty) c = contactById(linkId);
        c ??= contactOfAgent(contacts, at);
      }
      if (c == null) return const AgentChatFailed('no contact after the add');
      await select(c.linkId);
      if (text != null) await send(text);
      return AgentChatOpened(c.linkId);
    } on XClientException catch (e) {
      debugPrint('agents: ${e.runtimeType}');
      return AgentChatFailed(e);
    }
  }

  /// "Create an assistant": the factory [factory] (added at level 2 with no password when needed, its chat not opened)
  /// gets one text; the first text it sends back that names an `@name` adds that assistant the same way and opens its
  /// chat. No answer within [wait], or an answer without an `@name`: the factory's chat opens. [agentCatalog]'s
  /// `creating` is on meanwhile.
  Future<AgentChatOutcome> createAssistant(String factory, String name, String? icon,
      {String? lang, Duration wait = assistantWait, Duration poll = const Duration(seconds: 1)}) async {
    final cat = agentCatalog;
    cat.creating = true;
    try {
      var c = contactOfAgent(contacts, factory);
      final text = createAssistantText(name, icon, lang: lang);
      if (c == null) {
        final r = await daemon.contactAdd(factory,
            trust: catalogAgentTrust, password: '', name: profileStore?.profileName?.trim());
        await refreshContacts();
        if (r case PendingReply(:final info)) {
          // The factory cannot be reached now: the request waits with the add, its chat in the list
          await daemon.send(info.id, text, wait: Duration.zero);
          await refreshContacts();
          return AgentChatPending(info);
        }
        if (r case LinkedReply(:final linkId) when linkId.isNotEmpty) c = contactById(linkId);
        c ??= contactOfAgent(contacts, factory);
      }
      if (c == null) return const AgentChatFailed('no factory contact after the add');
      final link = c.linkId;
      final before = await _lastSeq(link);
      await daemon.send(link, text, wait: Duration.zero);
      String? answer;
      for (var waited = Duration.zero; answer == null && waited < wait; waited += poll) {
        await Future<void>.delayed(poll);
        answer = await _firstAnswer(link, before);
      }
      final at = answer == null ? null : firstMention(answer);
      if (at != null) {
        final r = await openAgentChat(at);
        if (r is! AgentChatFailed) return r;
      }
      await select(link);
      return AgentChatOpened(link);
    } on XClientException catch (e) {
      debugPrint('agents: create: ${e.runtimeType}');
      return AgentChatFailed(e);
    } finally {
      cat.creating = false;
    }
  }

  /// The newest message's number in the chat of [link] (0 when it has none).
  Future<int> _lastSeq(String link) async {
    final h = await daemon.history(link, limit: 1);
    return h.messages.fold<int>(0, (a, m) => m.seq > a ? m.seq : a);
  }

  /// The first text that came in on [link] after message number [after], if any.
  Future<String?> _firstAnswer(String link, int after) async {
    try {
      final h = await daemon.history(link, limit: 10);
      final got = [
        for (final m in h.messages)
          if (!m.outgoing && m.kind == 'text' && m.seq > after) m,
      ]..sort((a, b) => a.seq.compareTo(b.seq));
      return got.firstOrNull?.text;
    } on XClientException {
      return null;
    }
  }
}
