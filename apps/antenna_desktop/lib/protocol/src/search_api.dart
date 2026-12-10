// SPDX-License-Identifier: AGPL-3.0-only
// Searching the messages (CONTROL §45) on any [XDaemon]: the socket client, the phone's embedded core and the test
// daemons share it. The reply is read here from its JSON (a reply type older clients do not know).

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

/// One message a search found.
final class SearchHit {
  const SearchHit({
    required this.contact,
    required this.linkId,
    required this.id,
    required this.seq,
    required this.ts,
    required this.incoming,
    required this.text,
  });

  factory SearchHit.fromJson(Json j) => SearchHit(
        contact: '${j['contact'] ?? ''}',
        linkId: '${j['link_id'] ?? ''}',
        id: '${j['id'] ?? ''}',
        seq: (j['seq'] as num?)?.toInt() ?? 0,
        ts: DateTime.fromMillisecondsSinceEpoch((j['ts'] as num?)?.toInt() ?? 0),
        incoming: j['direction'] == 'in',
        text: '${j['text'] ?? ''}',
      );

  final String contact;
  final String linkId;
  final String id;
  final int seq;
  final DateTime ts;
  final bool incoming;
  final String text;
}

/// A page of hits, newest first; [nextBefore] goes on (`null`: the whole history was looked through).
final class SearchResultsPage {
  const SearchResultsPage(this.hits, this.nextBefore);
  final List<SearchHit> hits;
  final int? nextBefore;
}

extension SearchCommands on XDaemon {
  Future<SearchResultsPage> search(String query, {String? contact, int? before, int? limit}) async {
    final r = await call(SearchRequest(query, contact: contact, before: before, limit: limit));
    if (r is! UnknownReply || r.type != 'search_results') {
      throw XProtocolException('expected search_results, got ${r.runtimeType}');
    }
    final list = r.raw['results'];
    return SearchResultsPage([
      if (list is List)
        for (final h in list)
          if (h is Map) SearchHit.fromJson({for (final e in h.entries) '${e.key}': e.value}),
    ], (r.raw['next_before'] as num?)?.toInt());
  }
}
