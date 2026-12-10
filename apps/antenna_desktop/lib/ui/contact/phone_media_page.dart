// SPDX-License-Identifier: AGPL-3.0-only
// The phone's All media, as Signal's: four tabs, Media (photos and videos as squares), Files, Voice (voice messages)
// and Links, newest first. Media, files and voice are the files the daemon lists for the contact; links come from the
// daemon's own search of the chat's text (CONTROL §45), so they reach back through the whole history rather than the
// part loaded here. A link opens its message in the chat; a long press copies it.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/format.dart';
import '../../state/media.dart';
import '../../state/voice.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../chat/chat_media.dart';
import '../chat/voice_bubble.dart';
import '../groups/group_media.dart' show MediaSquare;

/// Photos and videos among [files], newest first (an SVG is text: its source, never a picture).
List<FileInfo> mediaOf(Iterable<FileInfo> files) => [
      for (final f in files)
        if (isMediaFile(f) && mediaKindOf(f) != MediaKind.text) f,
    ]..sort((a, b) => b.createdMs.compareTo(a.createdMs));

/// The links in [text]: http and https addresses, without the punctuation that ends a sentence around them.
List<String> linksIn(String text) => [
      for (final m in _link.allMatches(text)) m.group(0)!.replaceFirst(_trailing, ''),
    ];

final _link = RegExp(r'https?://[^\s<>"]+', caseSensitive: false);
final _trailing = RegExp(r'[.,;:!?)\]}]+$');

/// One link of the chat: the address and the message it is in.
typedef ChatLink = ({String url, SearchHit hit});

/// The links in [c]'s chat, newest first, from the daemon's search (at most [searchLimit] messages); `[]` on an older
/// daemon without `search`.
Future<List<ChatLink>> chatLinks(AppModel m, ContactInfo c, {int searchLimit = 200}) async {
  try {
    final page = await m.daemon.search('http', contact: c.linkId, limit: searchLimit);
    return [
      for (final h in page.hits)
        for (final u in linksIn(h.text)) (url: u, hit: h),
    ];
  } on XControlException {
    return const [];
  }
}

class PhoneMediaPage extends StatefulWidget {
  const PhoneMediaPage(this.c, {super.key, required this.files, this.closeBehind = 0});
  final ContactInfo c;

  /// The chat's files (the contact's, or one agent chat's).
  final List<FileInfo> Function(AppModel m) files;

  /// Routes under this page to close when a link opens its message (the contact sheet).
  final int closeBehind;

  @override
  State<PhoneMediaPage> createState() => _PhoneMediaPageState();
}

class _PhoneMediaPageState extends State<PhoneMediaPage> {
  late final Future<List<ChatLink>> _links = chatLinks(AppScope.read(context), widget.c);

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final source = widget.files(m);
    final media = mediaOf(source);
    final voice = [for (final f in source) if (isVoiceNote(f)) f]..sort((a, b) => b.createdMs.compareTo(a.createdMs));
    final shown = {for (final f in media) f.id};
    final files = [
      for (final f in searchFiles(source))
        if (!isVoiceNote(f) && !shown.contains(f.id)) f,
    ];
    return DefaultTabController(
      length: 4,
      child: Scaffold(
        key: const Key('media-page'),
        backgroundColor: XColors.bg0,
        appBar: AppBar(
          backgroundColor: XColors.bg0,
          title: Text(l.cardAllMedia),
          bottom: TabBar(tabs: [
            Tab(key: const Key('media-tab-images'), text: l.cardTabMedia),
            Tab(key: const Key('media-tab-files'), text: l.cardTabFiles),
            Tab(key: const Key('media-tab-voice'), text: l.cardTabVoice),
            Tab(key: const Key('media-tab-links'), text: l.cardTabLinks),
          ]),
        ),
        body: SafeArea(
          top: false,
          child: TabBarView(children: [
            _Grid(media, m: m),
            _List(key: const Key('media-files'), [for (final f in files) FileRowCompact(f, maxWidth: double.infinity)]),
            _List(key: const Key('media-voice'), [
              for (final f in voice)
                fileLookOf(m, f) == FileLook.voice
                    ? Align(alignment: Alignment.centerLeft, child: ChatVoice(f, maxWidth: 360))
                    : FileRowCompact(f, maxWidth: double.infinity),
            ]),
            FutureBuilder<List<ChatLink>>(
              future: _links,
              builder: (context, snap) {
                final links = snap.data;
                if (links == null) return const Center(child: CircularProgressIndicator());
                if (links.isEmpty) return _Empty(l.cardLinksEmpty);
                return ListView.separated(
                  key: const Key('media-links'),
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  itemCount: links.length,
                  separatorBuilder: (_, _) => Divider(height: 1, indent: 64, color: XColors.line),
                  itemBuilder: (context, i) => _LinkRow(links[i], i, onOpen: _open),
                );
              },
            ),
          ]),
        ),
      ),
    );
  }

  /// The link's message in its chat: this page and [PhoneMediaPage.closeBehind] routes under it close first.
  Future<void> _open(ChatLink link) async {
    final m = AppScope.read(context);
    final nav = Navigator.of(context);
    nav.pop();
    for (var i = 0; i < widget.closeBehind; i++) {
      if (nav.canPop()) nav.pop();
    }
    await m.revealMessage(link.hit.linkId, link.hit.id);
  }
}

/// Photos and videos as squares, as many as fit a row.
class _Grid extends StatelessWidget {
  const _Grid(this.files, {required this.m});
  final List<FileInfo> files;
  final AppModel m;

  @override
  Widget build(BuildContext context) {
    if (files.isEmpty) return _Empty(context.l.mediaEmpty);
    final gallery = pictureGallery(m, files);
    return LayoutBuilder(builder: (context, box) {
      const gap = 2.0;
      final n = (box.maxWidth / 128).floor().clamp(3, 8);
      final side = (box.maxWidth - gap * (n - 1)) / n;
      return GridView.builder(
        key: const Key('media-grid'),
        padding: const EdgeInsets.only(top: 2),
        gridDelegate:
            SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: n, mainAxisSpacing: gap, crossAxisSpacing: gap),
        itemCount: files.length,
        itemBuilder: (context, i) => MediaSquare(files[i], side: side, gallery: gallery, m: m),
      );
    });
  }
}

class _List extends StatelessWidget {
  const _List(this.rows, {super.key});
  final List<Widget> rows;

  @override
  Widget build(BuildContext context) {
    if (rows.isEmpty) return _Empty(context.l.mediaEmpty);
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      itemCount: rows.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (_, i) => rows[i],
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(text, key: const Key('media-empty'), textAlign: TextAlign.center, style: XText.bodyDim),
        ),
      );
}

/// A link: the site large, the address and the day under it.
class _LinkRow extends StatelessWidget {
  const _LinkRow(this.link, this.i, {required this.onOpen});
  final ChatLink link;
  final int i;
  final Future<void> Function(ChatLink) onOpen;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final host = Uri.tryParse(link.url)?.host;
    return ListTile(
      key: Key('media-link-$i'),
      minTileHeight: 60,
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(color: XColors.bg2, borderRadius: BorderRadius.circular(XRadius.m)),
        child: Icon(Icons.link_rounded, color: XColors.textDim),
      ),
      title: Text(host == null || host.isEmpty ? link.url : host,
          maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.body.copyWith(fontWeight: FontWeight.w600)),
      subtitle: Text('${link.url}\n${shortStamp(l, link.hit.ts, m.now())}',
          maxLines: 2, overflow: TextOverflow.ellipsis, style: XText.bodyDim),
      onTap: () => unawaited(onOpen(link)),
      onLongPress: () => unawaited(() async {
        final messenger = ScaffoldMessenger.maybeOf(context);
        final done = l.cardLinkCopied;
        await Clipboard.setData(ClipboardData(text: link.url));
        messenger?.showSnackBar(SnackBar(key: const Key('media-link-copied'), content: Text(done)));
      }()),
    );
  }
}
