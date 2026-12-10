# SPDX-License-Identifier: AGPL-3.0-only
"""Tests of the .arb -> String Catalog generator. Run: python3 tools/ios_strings/test_arb2xcstrings.py"""
import json
import os
import re
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import arb2xcstrings as g

ARBS = g.load_arbs()
EN = ARBS["en"]
KEYS = sorted(k for k in EN if not k.startswith("@"))
CATALOG, META = g.build()
STRINGS = CATALOG["strings"]
with open(g.EXTRA, encoding="utf-8") as _f:
    EXTRA = {k for k in json.load(_f) if k not in EN}


def catalog_keys(key):
    """The catalog keys one arb key fans out to (select values become `key|value`)."""
    if key in STRINGS:
        return [key]
    return [k for k in STRINGS if k.startswith(key + "|")]


def texts(loc):
    if "stringUnit" in loc:
        return [loc["stringUnit"]["value"]]
    return [v["stringUnit"]["value"] for v in loc["variations"]["plural"].values()]


class CatalogTests(unittest.TestCase):
    def test_fourteen_languages(self):
        self.assertEqual(len(ARBS), 14)
        for k, e in STRINGS.items():
            if k in EXTRA:
                # native-only: English, plus the languages of extra_<lang>.json that translate it
                self.assertIn("en", e["localizations"], k)
                self.assertTrue(set(e["localizations"]) <= {g.CATALOG_LANG.get(l, l) for l in ARBS}, k)
                continue
            self.assertEqual(sorted(e["localizations"]), sorted(g.CATALOG_LANG.get(l, l) for l in ARBS), k)
        self.assertEqual(CATALOG["sourceLanguage"], "en")
        self.assertIn("zh-Hans", STRINGS["settingsLanguage"]["localizations"])
        self.assertNotIn("zh", STRINGS["settingsLanguage"]["localizations"])

    def test_every_key_of_every_arb_is_in_the_catalog(self):
        for lang, arb in ARBS.items():
            code = g.CATALOG_LANG.get(lang, lang)
            for key in arb:
                if key.startswith("@"): continue
                ks = catalog_keys(key)
                self.assertTrue(ks, "%s missing in catalog" % key)
                for ck in ks:
                    self.assertIn(code, STRINGS[ck]["localizations"], "%s/%s" % (ck, lang))

    def test_placeholder_counts_match(self):
        for key in KEYS:
            names = [n for n in re.findall(r"\{(\w+)\s*[,}]", EN[key])]
            declared = list(EN.get("@" + key, {}).get("placeholders", {}))
            for lang in ARBS:
                code = g.CATALOG_LANG.get(lang, lang)
                for ck in catalog_keys(key):
                    for text in texts(STRINGS[ck]["localizations"][code]):
                        specs = set(re.findall(r"%(\d+)\$(?:lld|@)", text))
                        for s in specs:
                            self.assertLessEqual(int(s), len(META[key].split(";")[0].split(",")), (ck, lang))
                        self.assertNotRegex(re.sub(r"%%|%\d+\$(?:lld|@)", "", text), r"%[@dls]", (ck, lang, text))
            if "plural" not in EN[key] and "select" not in EN[key]:
                en_specs = set(re.findall(r"%(\d+)\$", STRINGS[key]["localizations"]["en"]["stringUnit"]["value"]))
                self.assertEqual(len(en_specs), len(set(n for n in names if n in declared)), key)

    def test_meta_matches_catalog_order(self):
        # every key with placeholders lists them in the order of @key.placeholders of the English file
        for key, m in META.items():
            declared = list(EN.get("@" + key, {}).get("placeholders", {}))
            listed = [x.split(":")[0] for x in m.split(";")[0].split(",")]
            plural = [x[2:] for x in m.split(";") if x.startswith("p=")]
            if plural:  # the plural count is first (the system picks the variation by the first argument)
                self.assertEqual(listed[0], plural[0], key)
                listed = [x for x in listed if x != plural[0]]
                declared = [x for x in declared if x != plural[0]]
            self.assertEqual(listed[:len(declared)], declared, key)
        self.assertEqual(META["taskDiffStat"], "files:i,insertions:i,deletions:i;p=files")
        self.assertEqual(META["recordAskHere"].split(";")[1], "s=device")

    def test_plural_categories_valid_per_language(self):
        seen = 0
        for key in KEYS:
            for lang in ARBS:
                code = g.CATALOG_LANG.get(lang, lang)
                for ck in catalog_keys(key):
                    loc = STRINGS[ck]["localizations"][code]
                    if "variations" not in loc: continue
                    seen += 1
                    cats = set(loc["variations"]["plural"])
                    self.assertIn("other", cats, (ck, lang))
                    self.assertTrue(cats <= g.VALID_CATEGORIES[lang] | {"zero"}, (ck, lang, cats))
        self.assertGreater(seen, 500)

    def test_russian_has_one_few_other(self):
        cats = set(STRINGS["pinWaitMinutes"]["localizations"]["ru"]["variations"]["plural"])
        self.assertTrue({"one", "few", "other"} <= cats)
        self.assertEqual(set(STRINGS["pinWaitMinutes"]["localizations"]["ja"]["variations"]["plural"]), {"other"})

    def test_select_keys(self):
        self.assertIn("recordAskHere|phone", STRINGS)
        self.assertIn("recordAskHere|other", STRINGS)
        self.assertIn("pictureAnimal|fox", STRINGS)
        self.assertEqual(STRINGS["pictureAnimal|fox"]["localizations"]["en"]["stringUnit"]["value"], "Fox")

    def test_exact_one_text_of_non_one_languages_keeps_the_count(self):
        # French/Hindi/Portuguese `one` also covers 0 (and Slavic languages 21, 31...): "=1{1 minute}" must show the count
        v = STRINGS["pinWaitMinutes"]["localizations"]["fr"]["variations"]["plural"]["one"]["stringUnit"]["value"]
        self.assertIn("%1$lld minute", v)
        v = STRINGS["pinWaitMinutes"]["localizations"]["en"]["variations"]["plural"]["one"]["stringUnit"]["value"]
        self.assertIn("1 minute", v)

    def test_percent_is_escaped_only_where_formatted(self):
        for key in KEYS:
            if key in META:
                continue
            en = EN[key]
            if "%" in en:
                self.assertIn(en, STRINGS[key]["localizations"]["en"]["stringUnit"]["value"])

    def test_deterministic(self):
        a = g.dump_catalog(g.build()[0]) + g.dump_meta(g.build()[1])
        b = g.dump_catalog(g.build()[0]) + g.dump_meta(g.build()[1])
        self.assertEqual(a, b)

    def test_committed_files_equal_a_fresh_run(self):
        catalog, meta = g.build()
        with open(g.CATALOG, encoding="utf-8") as f:
            self.assertEqual(f.read(), g.dump_catalog(catalog), "run tools/ios_strings/arb2xcstrings.py")
        with open(g.META, encoding="utf-8") as f:
            self.assertEqual(f.read(), g.dump_meta(meta), "run tools/ios_strings/arb2xcstrings.py")
        json.loads(g.dump_catalog(catalog))

    def test_native_only_strings_in_russian_and_ukrainian(self):
        # The app ships Russian and Ukrainian: every native-only string has both, same placeholders
        for lang in ("ru", "uk"):
            for k in EXTRA:
                loc = STRINGS[k]["localizations"].get(lang)
                self.assertIsNotNone(loc, "%s has no %s in extra_%s.json" % (k, lang, lang))
                self.assertEqual(sorted(re.findall(r"%\d\$@", loc["stringUnit"]["value"])),
                                 sorted(re.findall(r"%\d\$@", STRINGS[k]["localizations"]["en"]["stringUnit"]["value"])), k)

    def test_every_push_key_is_in_the_apps_catalog_in_every_language(self):
        # Owner, build 264450000: a notification showed the bare key NEW_MESSAGE. iOS resolves a push's loc-key, and
        # the shared Swift its NOTIFY_* texts, in the APP's own table: every key of the Flutter Runner's and the
        # notification extension's Localizable.strings is in the catalog, in each of their languages, with the same
        # printf specifiers.
        langs = 0
        for d in g.PUSH_DIRS:
            for name in sorted(os.listdir(d)):
                m = re.fullmatch(r"(.+)\.lproj", name)
                path = os.path.join(d, name, "Localizable.strings")
                if not m or not os.path.exists(path):
                    continue
                langs += 1
                with open(path, encoding="utf-8") as f:
                    table = g.parse_strings(f.read())
                self.assertIn("NEW_MESSAGE", table, path)
                lang = g.CATALOG_LANG.get(m.group(1), m.group(1))
                for key, value in table.items():
                    loc = STRINGS.get(key, {}).get("localizations", {}).get(lang)
                    self.assertIsNotNone(loc, "%s (%s) is not in the app's catalog" % (key, lang))
                    spec = r"%(?:\d\$)?[@dlu]+"
                    self.assertEqual(len(re.findall(spec, loc["stringUnit"]["value"])), len(re.findall(spec, value)),
                                     "%s (%s)" % (key, lang))
        self.assertGreaterEqual(langs, 28, "both tables in 14 languages")
        with open(os.path.join(g.PUSH_DIRS[0], "ru.lproj", "Localizable.strings"), encoding="utf-8") as f:
            ru = g.parse_strings(f.read())["NEW_MESSAGE"]
        self.assertEqual(STRINGS["NEW_MESSAGE"]["localizations"]["ru"]["stringUnit"]["value"], ru)
        self.assertNotEqual(ru, "New message")

    def test_strings_files_parse_escapes_and_comments(self):
        t = g.parse_strings('/* a "comment" */\n// line\n"A" = "say \\"hi\\"";\n"B"="x\\ny %@";')
        self.assertEqual(t, {"A": 'say "hi"', "B": "x\ny %@"})


if __name__ == "__main__":
    unittest.main()
