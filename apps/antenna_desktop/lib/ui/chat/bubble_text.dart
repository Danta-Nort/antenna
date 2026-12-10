// SPDX-License-Identifier: AGPL-3.0-only
// A message's text in its bubble, and what a reader does with it: copy the whole message (the message menu, the
// right-click menu, the hover button), select part of it or all of it, and read a long one in full, all in the bubble.
//
// Selection. A bubble used to be a `SelectableText`, and Flutter corrects the start of a drag selection for a scroll
// of the list around it as if the list grew downwards; the chat's list is reversed (the newest at the bottom), so the
// correction has the wrong sign: when the list scrolled during a drag (the text field brings the selection's end into
// view), the start slid towards the pointer by twice the scroll and only the last lines stayed selected
// (TROUBLESHOOTING "Selecting a long message"). A `SelectionArea` keeps the start as a position in the text, not as a
// point on the screen, so a scroll during the drag cannot move it. On a phone the bubble's long press is its menu, and
// the menu's Select text turns this bubble's text selectable with all of it selected, in place (T-36).
//
// Length (T-36, D-UI-50). A message is shown whole in its bubble, on a phone and on a computer alike. Only one over
// [readMoreAfter] characters is cut, to its first [readMoreShows], with "Read more", which opens the rest in the same
// bubble: no sheet, no new screen. It stays open while the window runs (keyed by the message's ID), so a scroll or a
// rebuild does not fold it again.
// The text is the contact's data: plain text, no markup or links (SPEC §9); an `@name` is a way to that person
// (mentions.dart), opened only by a tap.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SelectedContent;
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../theme/x_theme.dart';
import 'mentions.dart';
import 'message_menu.dart' show MessageMenuScope;

/// A message longer than this many characters (UTF-16 units) is cut with "Read more"; anything shorter is whole.
///
/// Prior art: Telegram's longest message is 4,096 characters and its apps always show a message whole, so whatever
/// Telegram shows whole, so do we. Signal and WhatsApp cut only very long messages ("Read more"). Measured: 4,096
/// characters of ordinary prose fill about 115 lines, three to four screens, in a 390 x 844 phone's bubble, and about
/// 55 lines in a computer's 520 px bubble; the old rule (60% of the chat's height) cut a phone's message after about
/// ten lines.
const readMoreAfter = 4096;

/// How much of a cut message shows before "Read more": about two phone screens, so the reader is already reading in
/// the bubble, and "Read more" always opens at least as much again (Signal's long messages show their first 2,000).
const readMoreShows = 2048;

/// The messages opened with "Read more", by ID (bounded: the oldest is dropped past [_openLimit]).
final _open = <String>{};
const _openLimit = 1000;

/// Fold every message opened with "Read more" again (tests: one window's run each).
@visibleForTesting
void foldAllMessages() => _open.clear();

/// The first [readMoreShows] characters of [text], ended at a line or word break when one is near, or `null` when
/// [text] is whole.
String? cutText(String text) {
  if (text.length <= readMoreAfter) return null;
  final head = text.characters.take(readMoreShows).toString();
  final at = head.lastIndexOf(RegExp(r'\s'));
  return '${at > head.length * 0.9 ? head.substring(0, at) : head}…';
}

/// Select all of message [id]'s text in its own bubble on screen (the menu's Select text, T-36), opening it first when
/// it is cut. `false`: no bubble of [id] is on screen.
bool selectMessageText(String id) {
  var found = false;
  for (final s in [..._BubbleTextState._live]) {
    if (s.mounted && s.widget.id == id) {
      s._selectAll();
      found = true;
    }
  }
  return found;
}

/// [a] kept on the screen: a message longer than the screen, all of it selected (Select text), has both ends of its
/// selection off screen, and the toolbar would open there, out of reach.
TextSelectionToolbarAnchors _anchorsOnScreen(BuildContext context, TextSelectionToolbarAnchors a) {
  final size = MediaQuery.sizeOf(context);
  final pad = MediaQuery.paddingOf(context);
  final top = pad.top + 56, bottom = math.max(top, size.height - pad.bottom - 56);
  Offset keep(Offset p) => Offset(p.dx, p.dy.clamp(top, bottom));
  return TextSelectionToolbarAnchors(
      primaryAnchor: keep(a.primaryAnchor), secondaryAnchor: a.secondaryAnchor == null ? null : keep(a.secondaryAnchor!));
}

/// Copy [text] whole and say so.
Future<void> copyMessageText(BuildContext context, String text) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final copied = context.l.bubbleCopied;
  await Clipboard.setData(ClipboardData(text: text));
  messenger?.showSnackBar(SnackBar(content: Text(copied), duration: const Duration(seconds: 2)));
}

/// The text of a bubble: whole, or cut with "Read more" past [readMoreAfter] characters; selectable, "Copy text" in its
/// context menu; an `@name` opens that person on a tap.
class BubbleText extends StatefulWidget {
  const BubbleText(this.text,
      {super.key, required this.style, required this.id, this.linkStyle, this.selectable = true});
  final String text;

  /// Select part of the text with the pointer (a computer); on a phone the bubble's long press is its menu instead
  /// (reactions.dart), which copies the text or selects it here ([selectMessageText]).
  final bool selectable;

  final TextStyle style;

  /// The message's ID, for the keys of its controls and to keep it open after "Read more".
  final String id;

  /// The style of the "Read more" button on this bubble's fill.
  final TextStyle? linkStyle;

  @override
  State<BubbleText> createState() => _BubbleTextState();
}

class _BubbleTextState extends State<BubbleText> {
  /// Every bubble text on screen, for [selectMessageText].
  static final Set<_BubbleTextState> _live = {};

  final List<TapGestureRecognizer> _taps = [];
  final _area = GlobalKey<SelectionAreaState>();

  /// Selectable because the menu's Select text asked (a phone), until the selection is cleared.
  bool _selecting = false;
  bool _hadSelection = false;

  /// Something of this text is selected now.
  bool _selected = false;

  /// Select text asked for the toolbar, to show once the selection is in place.
  bool _toolbarPending = false;

  @override
  void initState() {
    super.initState();
    _live.add(this);
  }

  @override
  void dispose() {
    _live.remove(this);
    _dropTaps();
    super.dispose();
  }

  void _dropTaps() {
    for (final t in _taps) {
      t.dispose();
    }
    _taps.clear();
  }

  void _readMore() {
    final before = _top();
    _open.add(widget.id);
    if (_open.length > _openLimit) _open.remove(_open.first);
    setState(() {});
    // The reader stays where they were reading: the bubble's top keeps its place on screen. A chat is a reversed list,
    // where a bubble that grows pushes its own beginning up, so without this the view landed on the message's last
    // lines (the release smoke on the iPhone simulator, 2 of 3 runs).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final after = _top();
      final position = mounted ? Scrollable.maybeOf(context)?.position : null;
      if (before == null || after == null || position == null) return;
      final moved = before - after;
      if (moved.abs() < 0.5) return;
      final target = position.axisDirection == AxisDirection.up ? position.pixels + moved : position.pixels - moved;
      position.jumpTo(target.clamp(position.minScrollExtent, position.maxScrollExtent));
      const ExpandedInPlace().dispatch(context);
    });
  }

  /// Where the bubble's top is on screen now; `null` before it is laid out.
  double? _top() {
    final box = context.findRenderObject();
    return box is RenderBox && box.hasSize && box.attached ? box.localToGlobal(Offset.zero).dy : null;
  }

  void _selectAll() {
    if (cutText(widget.text) != null) _open.add(widget.id);
    setState(() {
      _selecting = true;
      _hadSelection = false;
    });
    // The selection area (new on a phone) registers its text after its first frame, and the toolbar shows only once the
    // selection has its place on screen: select on the next frame, and once the selection is there, again with the
    // toolbar (_selectionChanged)
    _toolbarPending = true;
    void attempt(int left) => WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_toolbarPending) return;
          _area.currentState?.selectableRegion.selectAll();
          if (_toolbarPending && left > 0) {
            attempt(left - 1);
            WidgetsBinding.instance.scheduleFrame();
          }
        });
    attempt(3);
  }

  void _selectionChanged(SelectedContent? content) {
    _selected = content != null && content.plainText.isNotEmpty;
    if (_selected) {
      _hadSelection = true;
      if (_toolbarPending) {
        _toolbarPending = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _area.currentState?.selectableRegion.selectAll(SelectionChangedCause.toolbar);
        });
        WidgetsBinding.instance.scheduleFrame();
      }
      return;
    }
    // Select text's selection was cleared (a tap elsewhere): the phone's long press is the menu again. Checked after
    // the frame: selecting all again clears the selection for a moment first
    if (_hadSelection && _selecting && !widget.selectable) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_selected && _selecting) setState(() => _selecting = _hadSelection = false);
      });
    }
  }

  /// [text] with its mentions tappable (made anew with each build, the old recognizers disposed).
  Widget _text(String text) {
    _dropTaps();
    final mentionStyle = widget.style.copyWith(
        fontWeight: FontWeight.w600, decoration: TextDecoration.underline, decorationColor: widget.style.color);
    final spans = mentionSpans(text, mentionStyle, (name) {
      final t = TapGestureRecognizer()..onTap = () => openMention(context, name);
      _taps.add(t);
      return t;
    });
    if (spans == null) return Text(text, style: widget.style);
    return Text.rich(TextSpan(children: spans), style: widget.style);
  }

  @override
  Widget build(BuildContext context) {
    final text = widget.text;
    final id = widget.id;
    final linkStyle = widget.linkStyle;
    final l = context.l;
    final cut = _open.contains(id) ? null : cutText(text);
    final plain = _text(cut ?? text);
    final body = !widget.selectable && !_selecting
        ? KeyedSubtree(key: Key('bubble-text-$id'), child: plain)
        : KeyedSubtree(
            key: Key('bubble-text-$id'),
            child: SelectionArea(
              key: _area,
              onSelectionChanged: _selectionChanged,
              contextMenuBuilder: (menuContext, state) {
                // A right click on a message with nothing selected is the message's menu (T-30): every action of the
                // one table, as a long press on a phone; with words selected, the text's own menu, Copy text and the
                // rest
                final scope = MessageMenuScope.maybeOf(context);
                final selected = state.contextMenuButtonItems.any((i) => i.type == ContextMenuButtonType.copy);
                if (scope != null && !selected) {
                  final at = state.contextMenuAnchors.primaryAnchor;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    state.hideToolbar();
                    if (context.mounted) scope.open(context, at);
                  });
                  return const SizedBox.shrink();
                }
                return AdaptiveTextSelectionToolbar.buttonItems(
                  anchors: _anchorsOnScreen(menuContext, state.contextMenuAnchors),
                  buttonItems: [
                    ...state.contextMenuButtonItems,
                    ContextMenuButtonItem(
                      label: l.bubbleCopyText,
                      onPressed: () {
                        state.hideToolbar();
                        copyMessageText(context, text);
                      },
                    ),
                    if (scope != null)
                      ContextMenuButtonItem(
                        label: l.reactionFileMenu,
                        onPressed: () {
                          final at = state.contextMenuAnchors.primaryAnchor;
                          state.hideToolbar();
                          scope.open(context, at);
                        },
                      ),
                  ],
                );
              },
              child: plain,
            ),
          );
    if (cut == null) return body;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      body,
      const SizedBox(height: 4),
      TextButton.icon(
        key: Key('read-more-$id'),
        onPressed: _readMore,
        icon: Icon(Icons.expand_more_rounded, size: 16, color: linkStyle?.color),
        label: Text(l.bubbleReadMore, style: linkStyle),
      ),
    ]);
  }
}

/// The room "Copy text" keeps beside a bubble ([HoverCopy]), shown or not: a plain bubble is this much narrower than
/// its row. A caption under photos keeps the same widest width without the button (album_caption.dart).
const hoverCopyRoom = 40.0;

/// A bubble with "Copy text" beside it while the pointer is over it: on the left of my bubbles, on the right of the
/// others', so it never covers the text.
class HoverCopy extends StatefulWidget {
  const HoverCopy({super.key, required this.text, required this.id, required this.outgoing, required this.child});
  final String text;
  final String id;
  final bool outgoing;
  final Widget child;

  @override
  State<HoverCopy> createState() => _HoverCopyState();
}

class _HoverCopyState extends State<HoverCopy> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final button = Visibility(
      visible: _hover,
      maintainSize: true,
      maintainAnimation: true,
      maintainState: true,
      child: SizedBox(
        width: hoverCopyRoom,
        child: IconButton(
          key: Key('copy-text-${widget.id}'),
          tooltip: context.l.bubbleCopyText,
          visualDensity: VisualDensity.compact,
          iconSize: 16,
          onPressed: () => copyMessageText(context, widget.text),
          icon: Icon(Icons.copy_rounded, color: XColors.textMute),
        ),
      ),
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.center, children: [
        if (widget.outgoing) button,
        Flexible(child: widget.child),
        if (!widget.outgoing) button,
      ]),
    );
  }
}

/// A message opened in place ("Read more") and the list was moved to keep its top where it was: a chat that keeps the
/// reader's place on its own (chat_view.dart) takes the new height as already shown.
class ExpandedInPlace extends Notification {
  const ExpandedInPlace();
}
