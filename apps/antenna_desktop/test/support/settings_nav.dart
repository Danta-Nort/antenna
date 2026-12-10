// SPDX-License-Identifier: AGPL-3.0-only
// The phone's Settings is categories that open pages (settings_tree.dart): a test that needs a setting opens its
// category first, as a person does.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// On the phone's Settings tab: taps the row of the category [id] (`settings-<id>`) and waits for its page.
Future<void> openSettingsCategory(WidgetTester t, String id) async {
  final row = find.byKey(Key('settings-$id'));
  // Scrolled only when it is not on screen: a scroll would fold my page at the top and change what a test sees there
  if (row.hitTestable().evaluate().isEmpty) {
    await t.ensureVisible(row);
    await t.pump();
  }
  await t.tap(row);
  for (var i = 0; i < 5; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

/// From a category page back to the top of Settings (the page's own Back).
Future<void> closeSettingsCategory(WidgetTester t) async {
  await t.tap(find.byType(BackButton));
  for (var i = 0; i < 5; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

/// Settings → [id]: [what] checked with [matcher] on the category's page, then back to the top of Settings.
Future<void> expectInSettings(WidgetTester t, String id, Finder what, Matcher matcher, {String? reason}) async {
  await openSettingsCategory(t, id);
  expect(what, matcher, reason: reason);
  await closeSettingsCategory(t);
}
