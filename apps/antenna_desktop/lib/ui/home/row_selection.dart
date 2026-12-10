// SPDX-License-Identifier: AGPL-3.0-only
import 'package:flutter/widgets.dart';

import '../app_scope.dart';
import '../phone/phone_home.dart' show phoneTwoPaneFrom;

/// Whether a list row shows the open chat as selected: only where the chat sits beside the list (the window, or the
/// phone's wide layout). On a narrow phone screen the chat covers the list, so after Back no row stays lit, as in
/// Signal or Messages.
bool rowShowsSelection(BuildContext context) =>
    !AppScope.of(context).phone || MediaQuery.sizeOf(context).width >= phoneTwoPaneFrom;
