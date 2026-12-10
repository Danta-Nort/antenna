// SPDX-License-Identifier: AGPL-3.0-only
// What the phone shows when the app cannot start at all (the core not found in the app, its folder unreadable): the
// reason in words instead of an empty white screen, so a person can say what they see and a log is not needed to know
// where it stopped.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/app_localizations.dart';

/// The whole app when its start threw before the first screen; [error] is shown as it is, selectable and copyable.
class PhoneStartFailed extends StatelessWidget {
  const PhoneStartFailed({super.key, required this.error});

  final Object error;

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(builder: (context) {
          final title = AppLocalizations.of(context).hostSpawnFailed('Antenna');
          final detail = '$error';
          return Scaffold(
            body: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // The string is shared with the window, where it continues a sentence; here it starts the screen
                    Text(title.isEmpty ? title : title[0].toUpperCase() + title.substring(1),
                        style: Theme.of(context).textTheme.titleLarge),
                    const SizedBox(height: 16),
                    SelectableText(detail, style: Theme.of(context).textTheme.bodySmall),
                    const SizedBox(height: 16),
                    IconButton(
                      icon: const Icon(Icons.copy),
                      tooltip: MaterialLocalizations.of(context).copyButtonLabel,
                      onPressed: () => Clipboard.setData(ClipboardData(text: detail)),
                    ),
                  ],
                ),
              ),
            ),
          );
        }),
      );
}
