#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Turn the Flutter app's .arb files into the native iPhone app's String Catalog.

Reads apps/antenna_desktop/lib/l10n/app_*.arb (template app_en.arb) and writes
  apps/antenna_ios_native/Resources/Localizable.xcstrings   (source language en, zh -> zh-Hans)
  apps/antenna_ios_native/Sources/Support/StringsMeta.swift (key -> placeholders, plural count, selects)

ICU `{name}` placeholders become positional specifiers (`%1$@`, `%1$lld`) numbered by the order of
`@key.placeholders` in the English file. `{n, plural, ...}` becomes catalog plural variations with the
CLDR categories of each language. `{x, select, ...}` has no catalog form, so each select value becomes
its own catalog key `key|value` (`key|other` is the fallback); StringsMeta tells tr() which to ask for.
Python 3 standard library only; output is deterministic.
"""
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
ARB_DIR = os.path.join(ROOT, "apps/antenna_desktop/lib/l10n")
CATALOG = os.path.join(ROOT, "apps/antenna_ios_native/Resources/Localizable.xcstrings")
EXTRA = os.path.join(os.path.dirname(os.path.abspath(__file__)), "extra_en.json")
META = os.path.join(ROOT, "apps/antenna_ios_native/Sources/Support/StringsMeta.swift")
# The push notifications' texts (Localizable.strings of the Flutter app's Runner and of its notification extension)
PUSH_DIRS = [os.path.join(ROOT, "apps/antenna_desktop/ios/Runner"), os.path.join(ROOT, "apps/antenna_desktop/ios/AntennaNotify")]

# arb locale -> catalog language code
CATALOG_LANG = {"zh": "zh-Hans"}
# CLDR plural categories a language uses for whole numbers (`zero` is always allowed as the exact =0 case).
VALID_CATEGORIES = {
    "en": {"one", "other"}, "de": {"one", "other"}, "tr": {"one", "other"}, "hi": {"one", "other"},
    "es": {"one", "many", "other"}, "fr": {"one", "many", "other"}, "it": {"one", "many", "other"},
    "pt": {"one", "many", "other"},
    "ru": {"one", "few", "many", "other"}, "uk": {"one", "few", "many", "other"},
    "pl": {"one", "few", "many", "other"},
    "ja": {"other"}, "ko": {"other"}, "zh": {"other"},
}
# Languages whose `one` category is exactly the number 1: an ICU `=1{...}` case may be used as `one`.
ONE_IS_EXACTLY_1 = {"en", "de", "es", "it", "tr"}
CATEGORY_ORDER = ["zero", "one", "two", "few", "many", "other"]


# ---------------------------------------------------------------- ICU parser
class Text:
    def __init__(self, s): self.s = s

class Arg:
    def __init__(self, name): self.name = name

class Plural:
    def __init__(self, name, cases): self.name, self.cases = name, cases

class Select:
    def __init__(self, name, cases): self.name, self.cases = name, cases


class Parser:
    def __init__(self, s):
        self.s, self.i = s, 0

    def parse(self, until_close=False):
        nodes, buf, s = [], [], self.s
        while self.i < len(s):
            c = s[self.i]
            if c == "'":
                if s.startswith("''", self.i):
                    buf.append("'"); self.i += 2; continue
                if self.i + 1 < len(s) and s[self.i + 1] in "{}":
                    end = s.find("'", self.i + 1)
                    if end < 0:
                        raise ValueError("unterminated quote in %r" % s)
                    buf.append(s[self.i + 1:end]); self.i = end + 1; continue
                buf.append(c); self.i += 1; continue
            if c == "{":
                if buf: nodes.append(Text("".join(buf))); buf = []
                self.i += 1
                nodes.append(self.argument())
                continue
            if c == "}":
                if until_close: break
                raise ValueError("unbalanced } in %r" % s)
            buf.append(c); self.i += 1
        if buf: nodes.append(Text("".join(buf)))
        return nodes

    def argument(self):
        s = self.s
        m = re.compile(r"\s*(\w+)\s*([,}])").match(s, self.i)
        if not m: raise ValueError("bad argument in %r" % s)
        self.i = m.end()
        if m.group(2) == "}": return Arg(m.group(1))
        m2 = re.compile(r"\s*(plural|select)\s*,").match(s, self.i)
        if not m2: raise ValueError("unsupported argument type in %r" % s)
        self.i = m2.end()
        cases = {}
        while True:
            m3 = re.compile(r"\s*(=\d+|\w+)\s*\{").match(s, self.i)
            if not m3:
                m4 = re.compile(r"\s*\}").match(s, self.i)
                if not m4: raise ValueError("bad case in %r at %d" % (s, self.i))
                self.i = m4.end(); break
            self.i = m3.end()
            cases[m3.group(1)] = self.parse(until_close=True)
            self.i += 1  # the }
        cls = Plural if m2.group(1) == "plural" else Select
        return cls(m.group(1), cases)


def parse_icu(s):
    return Parser(s).parse()


def walk(nodes):
    for n in nodes:
        yield n
        if isinstance(n, (Plural, Select)):
            for c in n.cases.values():
                yield from walk(c)


# ---------------------------------------------------------------- rendering
def render(nodes, ctx):
    out = []
    for n in nodes:
        if isinstance(n, Text):
            out.append(n.s.replace("%", "%%") if ctx["escape"] else n.s)
        elif isinstance(n, Arg):
            pos, kind = ctx["index"][n.name]
            out.append("%%%d$%s" % (pos, "lld" if kind == "i" else "@"))
        else:
            raise ValueError("unresolved node")
    return "".join(out)


def resolve_selects(nodes, choice):
    out = []
    for n in nodes:
        if isinstance(n, Select):
            case = n.cases.get(choice.get(n.name, "other"), n.cases.get("other"))
            if case is None: raise ValueError("select %s has no other" % n.name)
            out.extend(resolve_selects(case, choice))
        elif isinstance(n, Plural):
            out.append(Plural(n.name, {k: resolve_selects(v, choice) for k, v in n.cases.items()}))
        else:
            out.append(n)
    return out


def replace_literal_one(nodes, name):
    done = False
    out = []
    for n in nodes:
        if isinstance(n, Text) and not done:
            m = re.search(r"(?<!\d)1(?!\d)", n.s)
            if m:
                out += [Text(n.s[:m.start()]), Arg(name), Text(n.s[m.end():])]
                done = True
                continue
        out.append(n)
    return out


def plural_categories(lang, plural):
    """ICU cases of a plural -> {catalog category: nodes} for this language."""
    cases, name = plural.cases, plural.name
    out = {}
    for c in CATEGORY_ORDER:
        if c in cases and (c in VALID_CATEGORIES[lang] or c == "zero"):
            out[c] = cases[c]
    if "=0" in cases: out["zero"] = cases["=0"]
    if "=1" in cases and "one" in VALID_CATEGORIES[lang]:
        if lang in ONE_IS_EXACTLY_1:
            out["one"] = cases["=1"]
        elif "one" not in cases:
            out["one"] = replace_literal_one(cases["=1"], name)
    if "other" not in out:
        raise ValueError("plural %s has no other for %s" % (name, lang))
    return out


# ---------------------------------------------------------------- build
def load_arbs():
    arbs = {}
    for f in sorted(os.listdir(ARB_DIR)):
        m = re.fullmatch(r"app_(\w+)\.arb", f)
        if m:
            with open(os.path.join(ARB_DIR, f), encoding="utf-8") as fh:
                arbs[m.group(1)] = json.load(fh)
    return arbs


def build():
    arbs = load_arbs()
    en = arbs["en"]
    langs = ["en"] + sorted(l for l in arbs if l != "en")
    keys = sorted(k for k in en if not k.startswith("@"))
    strings, meta = {}, {}

    for key in keys:
        md = en.get("@" + key)
        md = md if isinstance(md, dict) else {}
        placeholders = list(md.get("placeholders", {}).keys())
        kinds = {p: ("i" if md["placeholders"][p].get("type") in ("int", "num", "double") else "s")
                 for p in placeholders}
        parsed = {}
        for l in langs:
            if key not in arbs[l]: raise ValueError("%s missing in %s" % (key, l))
            parsed[l] = parse_icu(arbs[l][key])
        plural_name, select_values = None, {}
        for l in langs:
            for n in walk(parsed[l]):
                if isinstance(n, Arg) and n.name not in kinds:
                    raise ValueError("%s: placeholder %s of %s not declared" % (key, n.name, l))
                if isinstance(n, Plural):
                    if plural_name not in (None, n.name):
                        raise ValueError("%s: two plural counts" % key)
                    plural_name = n.name
                    kinds[n.name] = "i"
                if isinstance(n, Select):
                    vals = select_values.setdefault(n.name, set())
                    vals.update(n.cases)
                    vals.add("other")
                    kinds.setdefault(n.name, "s")
        for p in list(kinds):
            if p not in placeholders: placeholders.append(p)
        # The system picks a plural variation by the FIRST argument, so the plural count is numbered %1$ and the
        # other placeholders follow in their .arb order.
        if plural_name and placeholders[0] != plural_name:
            placeholders.remove(plural_name)
            placeholders.insert(0, plural_name)
        index = {p: (i + 1, kinds[p]) for i, p in enumerate(placeholders)}
        select_names = sorted(select_values)
        if placeholders:
            m = ",".join("%s:%s" % (p, kinds[p]) for p in placeholders)
            if plural_name: m += ";p=" + plural_name
            if select_names: m += ";s=" + ",".join(select_names)
            meta[key] = m

        combos = [{}]
        for sn in select_names:
            combos = [dict(c, **{sn: v}) for c in combos for v in sorted(select_values[sn])]
        for combo in combos:
            ckey = key + "".join("|" + combo[sn] for sn in select_names)
            locs = {}
            for l in langs:
                ctx = {"index": index, "escape": bool(placeholders)}
                nodes = resolve_selects(parsed[l], combo)
                plurals = [n for n in nodes if isinstance(n, Plural)]
                if len(plurals) > 1: raise ValueError("%s: several plurals" % key)
                if not plurals:
                    loc = {"stringUnit": {"state": "translated", "value": render(nodes, ctx)}}
                else:
                    p = plurals[0]
                    variations = {}
                    for cat, cn in plural_categories(l, p).items():
                        res = []
                        for x in nodes:
                            res.extend(cn if x is p else [x])
                        variations[cat] = {"stringUnit": {"state": "translated", "value": render(res, ctx)}}
                    loc = {"variations": {"plural": {c: variations[c] for c in CATEGORY_ORDER if c in variations}}}
                locs[CATALOG_LANG.get(l, l)] = loc
            strings[ckey] = {"extractionState": "manual", "localizations": locs}
    add_extras(strings, meta, set(keys))
    add_push_strings(strings)
    catalog = {"sourceLanguage": "en", "strings": strings, "version": "1.0"}
    return catalog, meta


def add_extras(strings, meta, arb_keys):
    """Native-only strings with no .arb key yet: extra_en.json, and their translations in extra_<lang>.json next to it
    (the same keys and placeholders; a language without a file falls back to English at run time). Placeholders are
    `{name}` strings in order of appearance. A key that later reaches the .arb files wins."""
    if not os.path.exists(EXTRA):
        return
    with open(EXTRA, encoding="utf-8") as f:
        extra = json.load(f)
    translations = {}
    folder = os.path.dirname(EXTRA)
    for name in sorted(os.listdir(folder)):
        m = re.fullmatch(r"extra_(\w+)\.json", name)
        if m and m.group(1) != "en":
            with open(os.path.join(folder, name), encoding="utf-8") as f:
                translations[CATALOG_LANG.get(m.group(1), m.group(1))] = json.load(f)
    for key in sorted(extra):
        if key in arb_keys:
            continue
        nodes = parse_icu(extra[key])
        names = []
        for n in walk(nodes):
            if isinstance(n, (Plural, Select)):
                raise ValueError("%s: extras take plain placeholders only" % key)
            if isinstance(n, Arg) and n.name not in names:
                names.append(n.name)
        index = {p: (i + 1, "s") for i, p in enumerate(names)}
        value = render(nodes, {"index": index, "escape": bool(names)})
        locs = {"en": {"stringUnit": {"state": "translated", "value": value}}}
        for lang, table in sorted(translations.items()):
            if key not in table:
                continue
            tnodes = parse_icu(table[key])
            tnames = [n.name for n in walk(tnodes) if isinstance(n, Arg)]
            if sorted(set(tnames)) != sorted(names):
                raise ValueError("%s: the %s translation has other placeholders" % (key, lang))
            tvalue = render(tnodes, {"index": index, "escape": bool(names)})
            locs[lang] = {"stringUnit": {"state": "translated", "value": tvalue}}
        strings[key] = {"extractionState": "manual", "localizations": locs}
        if names:
            meta[key] = ",".join("%s:s" % p for p in names)


STRINGS_ENTRY = re.compile(r'"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;')


def parse_strings(text):
    """An Apple .strings file: `"key" = "value";` with /* */ and // comments; escapes \\" \\\\ \\n \\t."""
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    text = re.sub(r"(?m)^\s*//.*$", "", text)
    unescape = lambda v: re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t"}.get(m.group(1), m.group(1)), v)
    return {unescape(k): unescape(v) for k, v in STRINGS_ENTRY.findall(text)}


def add_push_strings(strings):
    """The keys iOS and the shared Swift look up in the APP's own Localizable table: a push's `loc-key`
    (NEW_MESSAGE, PUSH_READY) when the notification extension hands the push back as it came, and the NOTIFY_* texts
    the app itself shows (AntennaShared.swift, a call's VoIP push read while the node sleeps). The Flutter app has them
    in Runner/<lang>.lproj/Localizable.strings and its extension in AntennaNotify/<lang>.lproj; the native app takes
    them into its catalog, every language, with their printf specifiers (%@) as they are. The Runner's text wins."""
    tables = {}
    for d in reversed(PUSH_DIRS):
        if not os.path.isdir(d):
            continue
        for name in sorted(os.listdir(d)):
            m = re.fullmatch(r"(.+)\.lproj", name)
            path = os.path.join(d, name, "Localizable.strings")
            if not m or not os.path.exists(path):
                continue
            with open(path, encoding="utf-8") as f:
                tables.setdefault(m.group(1), {}).update(parse_strings(f.read()))
    if "en" not in tables:
        return
    for key in sorted(tables["en"]):
        if key in strings:
            raise ValueError("%s: a push key is also an app string" % key)
        locs = {}
        for lang in sorted(tables):
            if key in tables[lang]:
                locs[CATALOG_LANG.get(lang, lang)] = {"stringUnit": {"state": "translated", "value": tables[lang][key]}}
        strings[key] = {"extractionState": "manual", "localizations": locs}


def dump_catalog(catalog):
    return json.dumps(catalog, ensure_ascii=False, indent=2, sort_keys=True) + "\n"


def dump_meta(meta):
    lines = [
        "// SPDX-License-Identifier: AGPL-3.0-only",
        "// GENERATED by tools/ios_strings/arb2xcstrings.py from the .arb files: do not edit.",
        "// key -> \"name:kind,name:kind;p=<plural count>;s=<select names>\" in the order of the positional",
        "// specifiers (%1$, %2$ ...); kind is i (integer) or s (string). Keys without placeholders are not listed.",
        "",
        "let stringsMeta: [String: String] = [",
    ]
    for k in sorted(meta):
        lines.append("    %s: %s," % (json.dumps(k), json.dumps(meta[k], ensure_ascii=False)))
    lines += ["]", ""]
    return "\n".join(lines)


def main():
    catalog, meta = build()
    os.makedirs(os.path.dirname(CATALOG), exist_ok=True)
    with open(CATALOG, "w", encoding="utf-8") as f: f.write(dump_catalog(catalog))
    with open(META, "w", encoding="utf-8") as f: f.write(dump_meta(meta))
    print("%d catalog keys, %d with placeholders" % (len(catalog["strings"]), len(meta)))


if __name__ == "__main__":
    sys.exit(main())
