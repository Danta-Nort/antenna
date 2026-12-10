// SPDX-License-Identifier: AGPL-3.0-only
// Developer text (the terminal command a screen stands for, the core's version, protocol, relay and endpoint) is for
// people who build and test Antenna: release builds of the phone app leave it out; debug builds and the computer's
// window keep it.

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../app_scope.dart';

/// This is a release build. Tests set it to see what a release build shows.
bool releaseBuild = kReleaseMode;

/// Whether this screen shows developer text: everywhere but in a release build of the phone app.
bool showDeveloperText(BuildContext context) => !(releaseBuild && (AppScope.maybeOf(context)?.phone ?? false));
