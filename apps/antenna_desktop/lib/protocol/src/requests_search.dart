// SPDX-License-Identifier: AGPL-3.0-only
// Searching the messages (CONTROL §45): an owner command, never an agent's. A part of requests.dart.

part of 'requests.dart';

/// `search`: messages whose text has [query] (any letter case), newest first, in every chat or [contact]'s; [before]
/// goes on from the previous page's cursor. Reply: `search_results` ([SearchResultsPage] through `XDaemon.search`).
final class SearchRequest extends XRequest {
  const SearchRequest(this.query, {this.contact, this.before, this.limit});
  final String query;
  final String? contact;
  final int? before;
  final int? limit;
  @override
  String get cmd => 'search';
  @override
  Json get fields => {'query': query, 'contact': ?contact, 'before': ?before, 'limit': ?limit};
}
