// SPDX-License-Identifier: AGPL-3.0-only
// Pull to refresh, as every phone app has it: the system's spinner (iOS's on an iPhone, Material's on Android) over a
// list that scrolls even when its content is shorter than the screen, and everything read again from the core
// (AppModel.refreshAll). The spinner ends when the refresh does, which is bounded.

import 'package:flutter/material.dart';

import '../app_scope.dart';

/// The physics a refreshable list needs: it can be pulled even when it does not fill the screen.
const pullPhysics = AlwaysScrollableScrollPhysics();

class PullToRefresh extends StatelessWidget {
  const PullToRefresh({super.key, required this.child});

  /// A vertical scroll view with [pullPhysics].
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      RefreshIndicator.adaptive(onRefresh: () => AppScope.read(context).refreshAll(), child: child);
}
