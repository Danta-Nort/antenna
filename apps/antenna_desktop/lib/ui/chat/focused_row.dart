// SPDX-License-Identifier: AGPL-3.0-only
// The message a search opened (state/reveal.dart): once laid out it scrolls into the middle of the chat and is tinted
// for a moment, then the focus goes, as Signal shows a found message.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../theme/x_theme.dart';
import '../app_scope.dart';

/// How long the found message stays tinted.
const focusTint = Duration(milliseconds: 1800);

class FocusedRow extends StatefulWidget {
  const FocusedRow({super.key, required this.id, required this.child});

  /// The message's ID (the model's focus).
  final String id;
  final Widget child;

  @override
  State<FocusedRow> createState() => _FocusedRowState();
}

class _FocusedRowState extends State<FocusedRow> {
  bool _tinted = true;
  Timer? _fade;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(Scrollable.ensureVisible(context,
          alignment: 0.5, duration: const Duration(milliseconds: 300), curve: Curves.easeOut));
      _fade = Timer(focusTint, () {
        if (!mounted) return;
        setState(() => _tinted = false);
        AppScope.read(context).clearFocus(widget.id);
      });
    });
  }

  @override
  void dispose() {
    _fade?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedContainer(
        key: Key('focused-${widget.id}'),
        duration: const Duration(milliseconds: 400),
        decoration: BoxDecoration(
          color: _tinted ? XColors.accent.withValues(alpha: 0.14) : Colors.transparent,
          borderRadius: BorderRadius.circular(XRadius.l),
        ),
        child: widget.child,
      );
}
