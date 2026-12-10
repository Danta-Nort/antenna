// SPDX-License-Identifier: AGPL-3.0-only
// The agent catalog (CONTROL §48, docs/DIRECTORY.md §10, D-205; experimental) on any [XDaemon]: the socket client,
// the phone's embedded core and the test daemons share it. The reply is read here from its JSON (a reply type older
// clients do not know). Texts are maps of a language to a text: read in the person's language, else English, else any.

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

/// A text in several languages (`{"en": "Video", "de": "Video"}`).
typedef CatalogText = Map<String, String>;

/// [text] in [lang] (`pt_BR` and `pt-BR` fall back to `pt`), else in English, else in any language; `''` when none.
String catalogText(CatalogText text, String lang) {
  final base = lang.split(RegExp('[-_]')).first;
  return text[lang] ?? text[base] ?? text['en'] ?? (text.isEmpty ? '' : text.values.first);
}

CatalogText _text(Object? j) => {
      if (j is Map)
        for (final e in j.entries)
          if (e.value is String) '${e.key}': e.value as String,
    };

/// A section of the catalog.
final class CatalogCategory {
  const CatalogCategory({required this.id, required this.title});

  factory CatalogCategory.fromJson(Json j) => CatalogCategory(id: '${j['id'] ?? ''}', title: _text(j['title']));

  final String id;
  final CatalogText title;

  Json toJson() => {'id': id, 'title': title};
}

/// An agent of the catalog.
final class CatalogAgent {
  const CatalogAgent({
    required this.at,
    required this.category,
    this.kind = CatalogAgent.agentKind,
    required this.name,
    this.line = const {},
    this.icon,
    this.listed = true,
  });

  factory CatalogAgent.fromJson(Json j) => CatalogAgent(
        at: '${j['at'] ?? ''}'.toLowerCase(),
        category: '${j['category'] ?? ''}',
        kind: '${j['kind'] ?? agentKind}',
        name: _text(j['name']),
        line: _text(j['line']),
        icon: j['icon'] is String ? j['icon'] as String : null,
        listed: j['listed'] != false,
      );

  static const agentKind = 'agent';
  static const assistantKind = 'assistant';

  /// The `@name`, canonical (lower case, no `@`).
  final String at;
  final String category;

  /// [agentKind] or [assistantKind] (a personal assistant: first among the person's own).
  final String kind;
  final CatalogText name;
  final CatalogText line;

  /// A drawn picture of the app's own set (`set1/owl`); `null`: initials.
  final String? icon;

  /// Shown in the catalog; `false`: recognized only among the person's own agents.
  final bool listed;

  bool get assistant => kind == assistantKind;

  Json toJson() => {
        'at': at,
        'category': category,
        'kind': kind,
        'name': name,
        'line': line,
        'icon': ?icon,
        'listed': listed,
      };
}

/// The catalog as the node's directory serves it.
final class AgentCatalog {
  const AgentCatalog({this.categories = const [], this.agents = const [], this.assistantFactory, this.assistantPrefix});

  factory AgentCatalog.fromJson(Json j) => AgentCatalog(
        categories: [
          if (j['categories'] case final List<Object?> l)
            for (final c in l)
              if (c is Map) CatalogCategory.fromJson({for (final e in c.entries) '${e.key}': e.value}),
        ],
        agents: [
          if (j['agents'] case final List<Object?> l)
            for (final a in l)
              if (a is Map) CatalogAgent.fromJson({for (final e in a.entries) '${e.key}': e.value}),
        ],
        assistantFactory: switch (j['assistant_factory']) {
          final String f when f.isNotEmpty => f.toLowerCase(),
          _ => null,
        },
        // As the core checks it: only next to a factory, `[a-z][a-z0-9_]{1,15}`
        assistantPrefix: switch ((j['assistant_factory'], j['assistant_prefix'])) {
          (final String f, final String p) when f.isNotEmpty && _prefix.hasMatch(p) => p,
          _ => null,
        },
      );

  static final _prefix = RegExp(r'^[a-z][a-z0-9_]{1,15}$');

  static const empty = AgentCatalog();

  final List<CatalogCategory> categories;
  final List<CatalogAgent> agents;

  /// The `@name` that makes personal assistants; `null`: the app offers no "Create an assistant".
  final String? assistantFactory;

  /// How the `@names` of the factory's assistants begin (`pa_`, D-208); `null`: none recognized by name.
  final String? assistantPrefix;

  /// [name] (a proven `@name`, any case, with or without `@`) is an assistant the factory made: it starts with
  /// [assistantPrefix] and is longer. Only for "Mine": the core never skips the password for it.
  bool isFactoryAssistant(String? name) {
    final p = assistantPrefix;
    if (name == null || p == null) return false;
    final n = (name.startsWith('@') ? name.substring(1) : name).toLowerCase();
    return n.length > p.length && n.startsWith(p);
  }

  /// The agent with this `@name` (any case, with or without `@`).
  CatalogAgent? agent(String? name) {
    if (name == null) return null;
    final n = (name.startsWith('@') ? name.substring(1) : name).toLowerCase();
    for (final a in agents) {
      if (a.at == n) return a;
    }
    return null;
  }

  /// The listed agents of [categoryId], in the catalog's order.
  List<CatalogAgent> listedIn(String categoryId) =>
      [for (final a in agents) if (a.listed && a.category == categoryId) a];

  Json toJson() => {
        'v': 1,
        'categories': [for (final c in categories) c.toJson()],
        'agents': [for (final a in agents) a.toJson()],
        'assistant_factory': ?assistantFactory,
        'assistant_prefix': ?assistantPrefix,
      };
}

extension CatalogCommands on XDaemon {
  /// `agent_catalog` (an owner session, no password). `unavailable`: no copy could be fetched.
  Future<AgentCatalog> agentCatalog() async {
    final r = await call(const AgentCatalogRequest());
    if (r is! UnknownReply || r.type != 'agent_catalog') {
      throw XProtocolException('expected agent_catalog, got ${r.runtimeType}');
    }
    final c = r.raw['catalog'];
    if (c is! Map) throw const XProtocolException('agent_catalog without a catalog');
    return AgentCatalog.fromJson({for (final e in c.entries) '${e.key}': e.value});
  }
}
