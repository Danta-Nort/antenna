// SPDX-License-Identifier: AGPL-3.0-only
// Settings → Text size and Settings → Font on the phone (D-194; asked for on 2026-12-01: "can I choose the fonts
// myself here?"). Text size follows the system's (Dynamic Type) until the person moves the slider: seven steps, iOS's
// own Body sizes from Extra Small to Extra Extra Extra Large, under a preview of two message bubbles that follows the
// slider before it is let go (Telegram's and Signal's text size pages are the template); "Use system size" goes back.
// Font: the system's (San Francisco on an iPhone, the default), IBM Plex Sans (the computer's), Lora (a serif) or
// Nunito (rounded), each name drawn in its own face over the same preview; a choice applies at once to the messages
// and the whole app, and codes and keys keep their monospaced font.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../state/appearance.dart';
import '../../state/format.dart' show hhmm;
import '../../theme/phone_scale.dart';
import '../../theme/x_theme.dart';
import '../app.dart' show AppearanceScope;
import '../widgets/inset_group.dart';

/// The families of a font choice on [platform]: the interface's and the titles'. The system's font has a name of its
/// own on Apple's systems (CupertinoSystemText and, for 20 points and up, CupertinoSystemDisplay: San Francisco's text
/// and display cuts); Android's is Roboto.
({String text, String display}) phoneFontFamilies(FontChoice c, TargetPlatform platform) => switch (c) {
      FontChoice.system => platform == TargetPlatform.iOS || platform == TargetPlatform.macOS
          ? (text: 'CupertinoSystemText', display: 'CupertinoSystemDisplay')
          : (text: 'Roboto', display: 'Roboto'),
      FontChoice.plex => (text: XFonts.plex, display: XFonts.plex),
      FontChoice.lora => (text: 'Lora', display: 'Lora'),
      FontChoice.nunito => (text: 'Nunito', display: 'Nunito'),
    };

/// A font's name on the Font page and in Settings: font names are names, only the system's is translated.
String phoneFontName(AppLocalizations l, FontChoice c) => switch (c) {
      FontChoice.system => l.phoneFontSystem,
      FontChoice.plex => 'IBM Plex Sans',
      FontChoice.lora => 'Lora',
      FontChoice.nunito => 'Nunito',
    };

/// The Settings card: Text size and Font, each with its current value, each opening its page.
class TextLookSettings extends StatelessWidget {
  const TextLookSettings({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final look = AppearanceScope.maybeOf(context);
    if (look == null) return const SizedBox.shrink();
    final size = look.textSize;
    void open(Widget page) =>
        unawaited(Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => page)));
    return InsetGroup(children: [
      InsetRow(
        key: const Key('phone-text-size'),
        icon: Icons.format_size_rounded,
        label: l.phoneTextSize,
        value: Text(size == null ? l.phoneTextSizeSystem : l.phoneTextSizePercent((size * 100).round())),
        onTap: () => open(const TextSizePage()),
      ),
      InsetRow(
        key: const Key('phone-font'),
        icon: Icons.font_download_rounded,
        label: l.phoneFont,
        value: Text(phoneFontName(l, look.font)),
        onTap: () => open(const FontPage()),
      ),
    ]);
  }
}

/// A page of inset cards under a title bar, as Settings itself.
class _InsetPage extends StatelessWidget {
  const _InsetPage({super.key, required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: insetPageColor,
        appBar: AppBar(backgroundColor: insetPageColor, title: Text(title)),
        body: SafeArea(
          top: false,
          child: ListView(padding: const EdgeInsets.only(top: 8, bottom: 24), children: children),
        ),
      );
}

/// Two message bubbles as the chat draws them: one from a contact, my reply. [scaler]: the text size to show (the
/// app's own when `null`).
class TextLookPreview extends StatelessWidget {
  const TextLookPreview({super.key, this.scaler});

  final TextScaler? scaler;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    const r = Radius.circular(XRadius.bubble);
    const tail = Radius.circular(5);
    final time = hhmm(DateTime(2026, 1, 1, 9, 41));
    Widget bubble(String text, {required bool out}) {
      final color = XBubble.text(mine: out);
      return Align(
        alignment: out ? Alignment.centerRight : Alignment.centerLeft,
        child: FractionallySizedBox(
          widthFactor: 0.8,
          alignment: out ? Alignment.centerRight : Alignment.centerLeft,
          child: Align(
            alignment: out ? Alignment.centerRight : Alignment.centerLeft,
            child: Container(
              key: Key(out ? 'text-look-out' : 'text-look-in'),
              padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
              decoration: BoxDecoration(
                color: XBubble.fill(mine: out),
                borderRadius: BorderRadius.only(
                    topLeft: r, topRight: r, bottomLeft: out ? r : tail, bottomRight: out ? tail : r),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.end, mainAxisSize: MainAxisSize.min, children: [
                Align(
                  alignment: Alignment.centerLeft,
                  widthFactor: 1,
                  child: Text(text, key: Key(out ? 'text-look-out-text' : 'text-look-in-text'),
                      style: XText.body.copyWith(color: color)),
                ),
                const SizedBox(height: 4),
                Text(time, style: XText.meta.copyWith(color: XBubble.meta(mine: out))),
              ]),
            ),
          ),
        ),
      );
    }

    final bubbles = Padding(
      padding: const EdgeInsets.fromLTRB(12, 16, 12, 16),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        bubble(l.phoneTextSizePreviewIn, out: false),
        const SizedBox(height: 8),
        bubble(l.phoneTextSizePreviewOut, out: true),
      ]),
    );
    // The chat's own background inside the card, so the incoming bubble reads as it does in a chat in both themes
    final chat = ColoredBox(
      color: XColors.bg1,
      child: switch (scaler) {
        final s? => MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: s), child: bubbles),
        null => bubbles,
      },
    );
    return InsetGroup(children: [chat]);
  }
}

/// Settings → Text size: the preview, the slider from a small A to a large one, and "Use system size".
class TextSizePage extends StatefulWidget {
  const TextSizePage({super.key});

  @override
  State<TextSizePage> createState() => _TextSizePageState();
}

class _TextSizePageState extends State<TextSizePage> {
  /// The step under the finger while the slider moves: the preview follows it, the app takes it when let go (the
  /// page's own rows would otherwise move under the finger).
  int? _moving;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final look = AppearanceScope.maybeOf(context);
    if (look == null) return const SizedBox.shrink();
    final scaler = MediaQuery.textScalerOf(context);
    final device = scaler is PhoneTextScaler ? scaler.device : scaler;
    final systemStep = nearestTextStep(device.scale(17) / 17);
    final chosen = _moving ?? look.textStep;
    final step = chosen ?? systemStep;
    final preview = PhoneTextScaler(chosen == null ? device : TextScaler.linear(textSizeSteps[step]), device: device);
    String percent(double v) => l.phoneTextSizePercent((textSizeSteps[v.round()] * 100).round());
    return _InsetPage(
      key: const Key('text-size-page'),
      title: l.phoneTextSize,
      children: [
        TextLookPreview(key: const Key('text-size-preview'), scaler: preview),
        InsetGroup(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Row(children: [
              Icon(Icons.text_fields_rounded, size: 16, color: XColors.textMute),
              Expanded(
                child: SliderTheme(
                  // Telegram's ticks: every step is a place the thumb can stop at
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 4,
                    tickMarkShape: const RoundSliderTickMarkShape(tickMarkRadius: 3),
                    activeTickMarkColor: XColors.onAccent,
                    inactiveTickMarkColor: XColors.textMute,
                  ),
                  child: Slider(
                    key: const Key('text-size-slider'),
                    max: (textSizeSteps.length - 1).toDouble(),
                    divisions: textSizeSteps.length - 1,
                    value: step.toDouble(),
                    semanticFormatterCallback: percent,
                    onChanged: (v) {
                      if (v.round() == _moving) return;
                      unawaited(HapticFeedback.selectionClick());
                      setState(() => _moving = v.round());
                    },
                    onChangeEnd: (v) {
                      setState(() => _moving = null);
                      look.textStep = v.round();
                    },
                  ),
                ),
              ),
              Icon(Icons.text_fields_rounded, size: 28, color: XColors.textMute),
            ]),
          ),
        ]),
        InsetGroup(
          footer: Text(l.phoneTextSizeUseSystemHint),
          children: [
            InsetRow(
              icon: Icons.smartphone_rounded,
              label: l.phoneTextSizeUseSystem,
              trailing: Switch.adaptive(
                key: const Key('text-size-system'),
                value: chosen == null,
                // Off keeps the size the text has now, from the system; the slider then changes it
                onChanged: (on) => look.textStep = on ? null : systemStep,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Settings → Font: the preview in the app's font now, then the fonts, each name in its own face, a tick on the
/// chosen one.
class FontPage extends StatelessWidget {
  const FontPage({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final look = AppearanceScope.maybeOf(context);
    if (look == null) return const SizedBox.shrink();
    final platform = Theme.of(context).platform;
    return _InsetPage(
      key: const Key('font-page'),
      title: l.phoneFont,
      children: [
        const TextLookPreview(key: Key('font-preview')),
        InsetGroup(
          hairlineStart: 16,
          footer: Text(l.phoneFontHint),
          children: [
            for (final c in FontChoice.values)
              _FontRow(
                choice: c,
                name: phoneFontName(l, c),
                family: phoneFontFamilies(c, platform).text,
                selected: look.font == c,
                onTap: () {
                  unawaited(HapticFeedback.selectionClick());
                  look.font = c;
                },
              ),
          ],
        ),
      ],
    );
  }
}

class _FontRow extends StatelessWidget {
  const _FontRow({
    required this.choice,
    required this.name,
    required this.family,
    required this.selected,
    required this.onTap,
  });

  final FontChoice choice;
  final String name;
  final String family;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        selected: selected,
        button: true,
        child: InkWell(
          key: Key('font-${choice.name}'),
          onTap: onTap,
          highlightColor: insetPressedColor,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: insetRowHeight),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: Row(children: [
                Expanded(
                  child: Text(name,
                      key: Key('font-${choice.name}-name'),
                      style: XText.body.copyWith(color: XColors.text, fontFamily: family)),
                ),
                if (selected) ...[
                  const SizedBox(width: 8),
                  Icon(Icons.check_rounded, key: const Key('font-chosen'), size: 24, color: XColors.accent),
                ],
              ]),
            ),
          ),
        ),
      );
}
