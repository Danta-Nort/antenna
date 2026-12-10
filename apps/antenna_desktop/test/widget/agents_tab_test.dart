// SPDX-License-Identifier: AGPL-3.0-only
// The phone's Agents tab (D-205): "Mine" from the contacts whose proven @name is in the directory's catalog, personal
// assistants first and Support present; unlisted agents only there; "Create an assistant" only when the catalog has a
// factory; a catalog card opens the agent's profile in the contact page's sheet, and Message adds the agent with no
// password and opens its chat at once; "Create an assistant" waits in place for the factory's answer and opens the new
// assistant's chat (or the factory's after 45 s); loading, offline and an older core in plain words.

import 'dart:convert';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/agent_catalog.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/agents/agents_tab.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/home/contact_list.dart' show OpenChatScope;
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

const _help = CatalogCategory(id: 'help', title: {'en': 'Helpers', 'de': 'Helfer'});
const _video = CatalogCategory(id: 'video', title: {'en': 'Video'});

const _helper = CatalogAgent(
    at: 'demo_helper', category: 'help', name: {'en': 'Demo helper'}, line: {'en': 'One plain line'}, icon: 'set1/owl');
const _cutter = CatalogAgent(at: 'demo_cutter', category: 'video', name: {'en': 'Cutter'}, line: {'en': 'Cuts reels'});
const _mine = CatalogAgent(
    at: 'demo_mine', category: 'help', kind: CatalogAgent.assistantKind, name: {'en': 'My assistant'}, listed: false);
const _hidden = CatalogAgent(at: 'demo_hidden', category: 'help', name: {'en': 'Hidden'}, listed: false);

AgentCatalog _catalog({String? factory, String? prefix}) => AgentCatalog(
      categories: const [_help, _video],
      agents: const [_helper, _cutter, _mine, _hidden],
      assistantFactory: factory,
      assistantPrefix: prefix,
    );

/// A phone whose core has Support and serves [catalog]; [have] are catalog agents the person already added.
Future<(AppModel, FakeDaemon)> _phone({
  AgentCatalog? catalog,
  List<String> have = const [],
  bool down = false,
}) async {
  final d = FakeDaemon(contacts: const [], history: demoHistory(), state: DaemonState.unlocked)
    ..protoVersion = contactsVersion
    ..supportBuilt = true
    ..agentCatalog = catalog
    ..catalogDown = down;
  d.contactList = [emily];
  for (final at in have) {
    await d.call(ContactAddRequest(username: at, trust: 2, password: ''));
  }
  d.contactRequests.clear();
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  return (m, d);
}

/// The tab alone, as the tab bar shows it; [opened] counts the chats it opened.
Future<List<String?>> _tab(WidgetTester t, AppModel m) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final opened = <String?>[];
  await t.pumpWidget(XApp(
    model: m,
    home: Scaffold(body: OpenChatScope(onOpen: () => opened.add(m.selected?.username), child: const AgentsTab())),
  ));
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
  return opened;
}

final class _Platform implements PhonePlatform {
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => null;
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

double _x(WidgetTester t, String key) => t.getTopLeft(find.byKey(Key(key))).dx;

double _y(WidgetTester t, String key) => t.getTopLeft(find.byKey(Key(key))).dy;

void main() {
  testWidgets('Mine: the personal assistant first, then the other agents, Support present; people are not agents',
      (t) async {
    final (m, _) = await _phone(catalog: _catalog(), have: ['demo_cutter', 'demo_mine']);
    await _tab(t, m);
    expect(find.byKey(const Key('agents-mine')), findsOneWidget);
    for (final k in ['agents-mine-demo_mine', 'agents-mine-demo_cutter', 'agents-mine-support']) {
      expect(find.byKey(Key(k)), findsOneWidget, reason: k);
    }
    expect(_y(t, 'agents-mine-demo_mine'), lessThan(_y(t, 'agents-mine-demo_cutter')));
    expect(_y(t, 'agents-mine-demo_cutter'), lessThan(_y(t, 'agents-mine-support')));
    expect(find.text(en.supportDescription), findsOneWidget);
    expect(find.text(en.agentsPersonalAssistant), findsOneWidget, reason: 'an assistant without a line of its own');
    expect(find.text(emily.label), findsNothing, reason: 'a person is not in Mine');
  });

  testWidgets('an unlisted agent shows only in Mine, and only when the person has it', (t) async {
    final (m, _) = await _phone(catalog: _catalog(), have: ['demo_mine']);
    await _tab(t, m);
    expect(find.byKey(const Key('agents-mine-demo_mine')), findsOneWidget);
    expect(find.byKey(const Key('agents-card-demo_mine')), findsNothing);
    expect(find.byKey(const Key('agents-card-demo_hidden')), findsNothing);
    expect(find.byKey(const Key('agents-mine-demo_hidden')), findsNothing);
    // The listed ones are cards under their category, in the catalog's order
    expect(find.byKey(const Key('agents-catalog')), findsOneWidget);
    expect(find.byKey(const Key('agents-category-help')), findsOneWidget);
    expect(find.text('Helpers'), findsOneWidget);
    expect(_y(t, 'agents-card-demo_helper'), lessThan(_y(t, 'agents-card-demo_cutter')));
    expect(find.text('One plain line'), findsOneWidget);
    expect(find.byKey(const Key('agents-open-demo_helper')), findsOneWidget);
  });

  testWidgets('Mine without the catalog: a service node is a personal assistant, the owner\'s word an agent (D-233)',
      (t) async {
    final (m, d) = await _phone(catalog: _catalog());
    final helper = contact('Family helper', 71, trust: 2, peerService: true);
    final moved = contact('Moved helper', 73, trust: 2, peerService: true);
    final bot = contact('Home bot', 79, trust: 3, username: 'home_bot');
    d
      ..contactList = [emily, helper, moved, bot]
      ..foldersEnabled = true
      ..chatKinds['link:${moved.linkId}'] = FolderChatKind.person
      ..chatKinds['link:${bot.linkId}'] = FolderChatKind.agent;
    await m.refreshContacts();
    // The fake took folders only now: asked again as after a new daemon
    m.foldersSupported = null;
    await m.refreshFolders();
    await _tab(t, m);
    // The public catalog lists none of them: the node's own word and the owner's word put them here
    expect(find.byKey(Key('agents-mine-${helper.linkId}')), findsOneWidget);
    expect(
        find.descendant(
            of: find.byKey(Key('agents-mine-${helper.linkId}')), matching: find.text(en.agentsPersonalAssistant)),
        findsOneWidget);
    expect(find.byKey(const Key('agents-mine-home_bot')), findsOneWidget);
    expect(_y(t, 'agents-mine-${helper.linkId}'), lessThan(_y(t, 'agents-mine-home_bot')), reason: 'assistants first');
    // The owner moved one to People: not in Mine; a person stays out
    expect(find.byKey(Key('agents-mine-${moved.linkId}')), findsNothing);
    expect(find.text(emily.label), findsNothing);
  });

  testWidgets('"Create an assistant" only when the catalog has a factory', (t) async {
    final (m, _) = await _phone(catalog: _catalog());
    await _tab(t, m);
    expect(find.byKey(const Key('agents-create')), findsNothing);
    final (m2, _) = await _phone(catalog: _catalog(factory: 'demo_factory'));
    await _tab(t, m2);
    expect(find.byKey(const Key('agents-create')), findsOneWidget);
    expect(find.text(en.agentsCreateAssistant), findsOneWidget);
  });

  testWidgets('card → profile in the contact sheet → Message: added with no password, the chat opens at once',
      (t) async {
    final (m, d) = await _phone(catalog: _catalog());
    final opened = await _tab(t, m);
    await t.tap(find.byKey(const Key('agents-open-demo_helper')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('agent-profile')), findsOneWidget);
    expect(find.byKey(const Key('card-close')), findsOneWidget, reason: 'the contact page\'s sheet');
    expect(find.byKey(const Key('agent-profile-name')), findsOneWidget);
    expect(find.text('Demo helper'), findsWidgets);
    expect(find.text('One plain line'), findsWidgets);
    await t.tap(find.byKey(const Key('agent-write')));
    await t.pumpAndSettle();
    final add = d.contactRequests.whereType<ContactAddRequest>().where((r) => r.username != 'antenna_support').single;
    expect((add.username, add.trust, add.password), ('demo_helper', 2, ''));
    expect(d.passwords.containsKey('contact_add'), isFalse, reason: 'no password prompt and none checked');
    expect(find.byKey(const Key('agent-profile')), findsNothing, reason: 'the sheet closes');
    expect(opened, ['demo_helper'], reason: 'its chat is open, no acceptance waited for');
    // Now it is the person's: in Mine, and Message opens the same chat without a second add
    expect(find.byKey(const Key('agents-mine-demo_helper')), findsOneWidget);
    await t.tap(find.byKey(const Key('agents-card-demo_helper')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('agent-write')));
    await t.pumpAndSettle();
    expect(d.contactRequests.whereType<ContactAddRequest>().where((r) => r.username != 'antenna_support'), hasLength(1));
    expect(opened, ['demo_helper', 'demo_helper']);
  });

  /// Fills the sheet: [name] and the first picture (when the app has the set); its id, if any.
  Future<String?> fillCreateSheet(WidgetTester t, String name) async {
    await t.tap(find.byKey(const Key('agents-create')));
    await t.pumpAndSettle();
    expect(t.widget<FilledButton>(find.byKey(const Key('assistant-create'))).onPressed, isNull,
        reason: 'a name first');
    await t.enterText(find.byKey(const Key('assistant-name')), name);
    await t.pump();
    final icons = find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
        (w.key! as ValueKey<String>).value.startsWith('assistant-icon-'));
    String? icon;
    if (icons.evaluate().isNotEmpty) {
      icon = (t.widget(icons.first).key! as ValueKey<String>).value.substring('assistant-icon-'.length);
      await t.tap(icons.first);
      await t.pump();
    }
    await t.tap(find.byKey(const Key('assistant-create')));
    await t.pump(const Duration(milliseconds: 300));
    return icon;
  }

  /// The factory's contact and a text it sends now (the next number in its chat).
  String factoryLink(FakeDaemon d) => d.contactList.firstWhere((c) => c.username == 'demo_factory').linkId;
  void factorySays(FakeDaemon d, String text) {
    final h = d.historyMap.putIfAbsent(factoryLink(d), () => []);
    final seq = h.fold<int>(0, (a, m) => m.seq > a ? m.seq : a) + 1;
    h.add(msg(seq, false, text, fixedNow));
  }

  Iterable<ContactAddRequest> adds(FakeDaemon d) =>
      d.contactRequests.whereType<ContactAddRequest>().where((r) => r.username != 'antenna_support');

  testWidgets('Create an assistant: a name and a picture, progress in place, then the new assistant\'s chat opens',
      (t) async {
    final (m, d) = await _phone(catalog: _catalog(factory: 'demo_factory'));
    final opened = await _tab(t, m);
    final icon = await fillCreateSheet(t, ' Max ');
    // The factory, added with no password; its chat is not opened; the row says what is happening
    expect(adds(d).map((r) => (r.username, r.trust, r.password)), [('demo_factory', 2, '')]);
    expect(d.passwords.containsKey('contact_add'), isFalse);
    expect(find.byKey(const Key('agents-creating')), findsOneWidget);
    expect(find.text(en.agentsCreatingAssistant), findsOneWidget);
    expect(opened, isEmpty);
    final sent = d.historyMap[factoryLink(d)]!.where((x) => x.outgoing).single.text;
    expect(jsonDecode(sent), {
      'create_assistant': {'name': 'Max', 'icon': ?icon, 'lang': 'en'},
    });
    // Its answer names the new assistant: added with no password (the core trusts the factory's own message) and
    // opened at once
    await t.pump(const Duration(seconds: 3));
    expect(opened, isEmpty, reason: 'still waiting for the factory');
    factorySays(d, 'Done: your assistant “Max” is @pa_0a1b2c3d4e');
    for (var i = 0; i < 3; i++) {
      await t.pump(const Duration(seconds: 1));
    }
    expect(adds(d).map((r) => (r.username, r.trust, r.password)),
        [('demo_factory', 2, ''), ('pa_0a1b2c3d4e', 2, '')]);
    expect(d.passwords.containsKey('contact_add'), isFalse, reason: 'no password prompt and none checked');
    expect(opened, ['pa_0a1b2c3d4e']);
    expect(m.selected?.username, 'pa_0a1b2c3d4e');
    expect(find.byKey(const Key('agents-creating')), findsNothing);
    expect(find.text(en.agentsCreateAssistantLine), findsOneWidget);
    expect(createAssistantText('Max', null), '{"create_assistant":{"name":"Max"}}');
    expect(firstMention('Done: \u00abMax\u00bb \u2014 @PA_0a1b2c3d4e.'), 'pa_0a1b2c3d4e');
    expect(firstMention('mail me@pa_0a1b2c3d4e'), isNull);
  });

  testWidgets('Create an assistant: no answer in 45 s opens the factory\'s chat; an earlier answer is not taken',
      (t) async {
    final (m, d) = await _phone(catalog: _catalog(factory: 'demo_factory'), have: ['demo_factory']);
    // A reply to an earlier request is already there: never this request's answer
    factorySays(d, 'Done: your assistant “Old” is @pa_0000000000');
    final opened = await _tab(t, m);
    await fillCreateSheet(t, 'Max');
    expect(adds(d), isEmpty, reason: 'the factory is the person\'s already');
    for (var i = 0; i < 44; i++) {
      await t.pump(const Duration(seconds: 1));
    }
    expect(opened, isEmpty, reason: 'it waits 45 s');
    expect(find.byKey(const Key('agents-creating')), findsOneWidget);
    for (var i = 0; i < 3; i++) {
      await t.pump(const Duration(seconds: 1));
    }
    expect(opened, ['demo_factory'], reason: 'the factory\'s chat, where its line says what happened');
    expect(adds(d), isEmpty);
    expect(find.byKey(const Key('agents-creating')), findsNothing);
  });

  testWidgets('Create an assistant: an answer without an @name opens the factory\'s chat at once', (t) async {
    final (m, d) = await _phone(catalog: _catalog(factory: 'demo_factory'), have: ['demo_factory']);
    final opened = await _tab(t, m);
    await fillCreateSheet(t, 'Max');
    factorySays(d, 'Sorry, assistants can only be created by invitation for now.');
    for (var i = 0; i < 2; i++) {
      await t.pump(const Duration(seconds: 1));
    }
    expect(opened, ['demo_factory']);
    expect(adds(d), isEmpty);
  });

  testWidgets('an assistant the factory made is in Mine by its @name\'s prefix, pinned, under its own name',
      (t) async {
    Future<(AppModel, FakeDaemon)> withMax({String? prefix}) async {
      final (m, d) = await _phone(catalog: _catalog(factory: 'demo_factory', prefix: prefix), have: ['demo_factory', 'demo_cutter']);
      // The factory named it, so the core adds it without a password; its contact is labelled with its own name
      factorySays(d, 'Done: your assistant \u201cMax\u201d is @pa_0a1b2c3d4e');
      d.directory['pa_0a1b2c3d4e'] = 'Max';
      await d.call(const ContactAddRequest(username: 'pa_0a1b2c3d4e', trust: 2, password: ''));
      expect(d.passwords.containsKey('contact_add'), isFalse);
      await m.refreshContacts();
      return (m, d);
    }

    final (m, _) = await withMax(prefix: 'pa_');
    await _tab(t, m);
    expect(find.byKey(const Key('agents-mine-pa_0a1b2c3d4e')), findsOneWidget);
    expect(_y(t, 'agents-mine-pa_0a1b2c3d4e'), lessThan(_y(t, 'agents-mine-demo_cutter')), reason: 'assistants first');
    final row = find.byKey(const Key('agents-mine-pa_0a1b2c3d4e'));
    expect(find.descendant(of: row, matching: find.text('Max')), findsOneWidget, reason: 'the contact\'s own name');
    expect(find.descendant(of: row, matching: find.text(en.agentsPersonalAssistant)), findsOneWidget);
    expect(find.descendant(of: row, matching: find.byIcon(Icons.push_pin_rounded)), findsOneWidget, reason: 'pinned');
    // Without a prefix in the catalog it is an ordinary contact (its chat is in Chats)
    final (m2, _) = await withMax();
    await _tab(t, m2);
    expect(find.byKey(const Key('agents-mine-pa_0a1b2c3d4e')), findsNothing);
    expect(find.byKey(const Key('agents-mine-demo_cutter')), findsOneWidget);
  });

  testWidgets('loading, offline and an older core say so in plain words', (t) async {
    final (m, _) = await _phone(catalog: _catalog(), down: true);
    await _tab(t, m);
    expect(find.byKey(const Key('agents-offline')), findsOneWidget);
    expect(find.text(en.agentsOffline), findsOneWidget);
    // A core from before the catalog: nothing to show, Support still in Mine
    final (m2, _) = await _phone();
    await _tab(t, m2);
    expect(find.byKey(const Key('agents-offline')), findsNothing);
    expect(find.byKey(const Key('agents-mine-support')), findsOneWidget);
    expect(find.byKey(const Key('agents-catalog')), findsNothing);
  });

  testWidgets('the tab bar: Chats · Agents · Calls · Settings; Agents has the back top left; Message opens the chat',
      (t) async {
    final (m, _) = await _phone(catalog: _catalog());
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
    await _settle(t);
    final order = ['phone-tab-chats', 'phone-tab-agents', 'phone-tab-calls', 'phone-tab-settings'];
    for (var i = 1; i < order.length; i++) {
      expect(_x(t, order[i - 1]), lessThan(_x(t, order[i])), reason: order[i]);
    }
    await t.tap(find.byKey(const Key('phone-tab-agents')));
    await _settle(t);
    expect(find.byKey(const Key('agents-tab')), findsOneWidget);
    expect(find.byKey(const Key('phone-agents-back')), findsOneWidget);
    expect(t.getTopLeft(find.byKey(const Key('phone-agents-back'))).dx, lessThan(64));
    await t.tap(find.byKey(const Key('agents-open-demo_helper')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('agent-write')));
    await t.pumpAndSettle();
    expect(find.byType(PhoneChatPage), findsOneWidget, reason: 'the chat opens over the tab');
    expect(m.selected?.username, 'demo_helper');
    await t.pageBack();
    await _settle(t);
    expect(find.byKey(const Key('agents-tab')), findsOneWidget, reason: 'Back returns to Agents');
    await t.tap(find.byKey(const Key('phone-agents-back')));
    await _settle(t);
    expect(find.byKey(const Key('phone-add-contact')), findsOneWidget, reason: 'back on Chats');
    // The other tabs moved one place and still work: my picture and the tab open Settings, with its back
    await t.tap(find.byKey(const Key('phone-my-avatar')));
    await _settle(t);
    expect(find.byKey(const Key('phone-settings-back')), findsOneWidget);
    await t.tap(find.byKey(const Key('phone-tab-calls')));
    await _settle(t);
    expect(find.byKey(const Key('phone-calls-back')), findsOneWidget);
  });

  test('a catalog reads its texts in the person\'s language, then English, then any', () {
    final c = AgentCatalog.fromJson({
      'v': 1,
      'categories': [
        {'id': 'help', 'title': {'en': 'Helpers', 'de': 'Helfer'}},
      ],
      'agents': [
        {'at': 'Demo_Helper', 'category': 'help', 'kind': 'assistant', 'name': {'fr': 'Aide'}, 'listed': false},
      ],
      'assistant_factory': 'demo_factory',
    });
    expect(catalogText(c.categories.single.title, 'de-AT'), 'Helfer');
    expect(catalogText(c.categories.single.title, 'ja'), 'Helpers');
    expect(catalogText(c.agents.single.name, 'en'), 'Aide');
    expect(c.agent('@demo_helper')?.assistant, isTrue);
    expect(c.listedIn('help'), isEmpty);
    expect(c.assistantFactory, 'demo_factory');
    expect(c.assistantPrefix, isNull);
    // The prefix, as the core checks it: only next to a factory, `[a-z][a-z0-9_]{1,15}`
    AgentCatalog parse(Map<String, Object?> extra) => AgentCatalog.fromJson({'v': 1, ...extra});
    final p = parse({'assistant_factory': 'demo_factory', 'assistant_prefix': 'pa_'});
    expect(p.assistantPrefix, 'pa_');
    expect(p.isFactoryAssistant('@PA_0a1b2c3d4e'), isTrue);
    expect(p.isFactoryAssistant('pa_'), isFalse, reason: 'the prefix alone is no name');
    expect(p.isFactoryAssistant('demo_helper'), isFalse);
    expect(p.isFactoryAssistant(null), isFalse);
    expect(p.toJson()['assistant_prefix'], 'pa_');
    expect(parse({'assistant_prefix': 'pa_'}).assistantPrefix, isNull, reason: 'no factory');
    for (final bad in ['P_', 'p', '_pa', 'pa-', 'pa_0123456789abcd']) {
      expect(parse({'assistant_factory': 'demo_factory', 'assistant_prefix': bad}).assistantPrefix, isNull, reason: bad);
    }
  });
}
