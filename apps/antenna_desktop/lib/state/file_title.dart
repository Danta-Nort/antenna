// SPDX-License-Identifier: AGPL-3.0-only
// What a file is called where people read it: its name without the format's extension (maintainer decision
// 2026-12-04, D-220). A bubble, a card, an album's row, the Media pages, a quote, the chat list's row and a
// notification show `contract`, not `contract.pdf`; the type icon says what it is. The full name stays where the file
// itself goes: its menu's first line, Save as…, Share and what the contact receives. One rule for the app and the
// iPhone's notification extension (`ios/Runner/AntennaShared.swift`, `fileTitle`), which `file_title_test.dart`
// keeps the same.

/// The extension a title leaves out: a last part of one to five letters and digits with at least one letter (`pdf`,
/// `docx`, `m4a`, `7z`; never `2` of `v1.2`), with `.tar` before it kept with it (`.tar.gz`). The same pattern is in
/// `AntennaShared.swift`.
const fileTitleExtension = r'(\.tar)?\.(?=[0-9]*[A-Za-z])[A-Za-z0-9]{1,5}$';

/// The most characters of a name that are shown, as the core cuts a contact's file name (`escape_visible(name, 300)`).
const fileNameShownMax = 300;

/// Characters a person cannot see or that change how the text around them is drawn: controls and line breaks, format
/// characters (direction marks, overrides and isolates, zero-width characters, U+061C), private use, the fillers and
/// variation selectors. The core escapes the same class in a contact's file names (`antenna_files::text::is_invisible`);
/// the window escapes them itself in every name it shows, so a name that reaches it raw (a group member's file, an
/// older core) reads the same. The same pattern is in `AntennaShared.swift`.
const fileNameHidden =
    r'[\p{Cc}\p{Cf}\p{Co}\p{Zl}\p{Zp}\u034F\u115F\u1160\u17B4\u17B5\u180B-\u180F\u3164\uFE00-\uFE0F\uFFA0\uFDD0-\uFDEF\uFFF0-\uFFF8\uFFFE\uFFFF]';

/// What keeps a name whole: a blank that is not a space (the braille blank, a no-break or a wide space), a character
/// that passes for a dot (one dot leader, fullwidth and ideographic full stops, middle dots, Arabic-Indic zero), or a
/// character the core or [fileNameShown] escaped (`\u{202e}`). Before such a character the last extension may be the
/// only true one, so it is never left out. The same pattern is in `AntennaShared.swift`.
const fileTitleKeepWhole =
    r'[\u00A0\u1680\u2000-\u200A\u202F\u205F\u3000\u2800\u00B7\u0387\u0589\u06D4\u0660\u06F0\u0701\u0702\u1427\u16EB\u2024\u2027\u2219\u22C5\u2E31\u2E33\u3002\u30FB\uA4F8\uA60E\uFE52\uFF0E\uFF61\uFF65]|\\u\{[0-9a-fA-F]+\}';

/// The end of a title that is neither a letter nor a digit (`)`, `_`, a symbol): looked past for a second extension,
/// so `invoice.pdf).exe` is never `invoice.pdf)`. The same pattern is in `AntennaShared.swift`.
const fileTitleTail = r'[^\p{L}\p{N}]+$';

final _extension = RegExp(fileTitleExtension);
final _hidden = RegExp(fileNameHidden, unicode: true);
final _keepWhole = RegExp(fileTitleKeepWhole, unicode: true);
final _tail = RegExp(fileTitleTail, unicode: true);

/// [name] as it may be drawn: every [fileNameHidden] character as `\u{…}` (the core's `escape_visible`), at most
/// [fileNameShownMax] characters. A name already escaped by the core stays as it is.
String fileNameShown(String name) {
  final out = StringBuffer();
  var n = 0;
  for (final r in name.runes) {
    if (n++ >= fileNameShownMax) break;
    final c = String.fromCharCode(r);
    out.write(_hidden.hasMatch(c) ? '\\u{${r.toRadixString(16)}}' : c);
  }
  return out.toString();
}

/// [name] without its extension, shown as [fileNameShown] shows it. Stays whole: a name without an extension, a name
/// that would be left empty (`.env`), and, so that a name never passes for another type, a name with a second
/// extension under the first (`invoice.pdf.exe` is never `invoice.pdf`, nor is `invoice.pdf).exe`) or with any
/// [fileTitleKeepWhole] character in it. Contact data: shown as plain text.
String fileTitle(String name) {
  final n = fileNameShown(name).trim();
  if (_keepWhole.hasMatch(n)) return n;
  final m = _extension.firstMatch(n);
  if (m == null) return n;
  final stem = n.substring(0, m.start).trimRight();
  if (stem.isEmpty || _extension.hasMatch(stem.replaceFirst(_tail, ''))) return n;
  return stem;
}
