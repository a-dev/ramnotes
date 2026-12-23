import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

MODULE_PATH = Path(__file__).resolve().parent / "check-localizations.py"
SPEC = importlib.util.spec_from_file_location("check_localizations", MODULE_PATH)
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


def make_catalog(strings):
    return {"sourceLanguage": "en", "strings": strings, "version": "1.0"}


def translated_all(value_by_locale):
    return {
        locale: {"stringUnit": {"state": "translated", "value": value}}
        for locale, value in value_by_locale.items()
    }


def valid_simple_entry():
    return {
        "localizations": translated_all({
            "es": "Guardar nota",
            "pt": "Salvar nota",
            "de": "Notiz speichern",
            "fr": "Enregistrer la note",
            "ar": "حفظ الملاحظة",
            "ja": "メモを保存",
            "zh-Hans": "保存笔记",
        })
    }


class CheckLocalizationsTests(unittest.TestCase):
    def run_checker(self, catalog):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "Localizable.xcstrings"
            path.write_text(json.dumps(catalog), encoding="utf-8")
            checker = MOD.Checker()
            checker.check_catalog(path)
            return checker.errors

    def test_accepts_valid_catalog_and_skips_untranslatable_keys(self):
        catalog = make_catalog({
            "Save Note": valid_simple_entry(),
            "RAMnotes": {"shouldTranslate": False},
        })
        self.assertEqual(self.run_checker(catalog), [])

    def test_rejects_missing_locale_and_non_translated_state(self):
        entry = valid_simple_entry()
        del entry["localizations"]["de"]
        entry["localizations"]["fr"]["stringUnit"]["state"] = "needs_review"
        errors = self.run_checker(make_catalog({"Save Note": entry}))
        self.assertTrue(any("[de]" in e and "missing translation" in e for e in errors), errors)
        self.assertTrue(any("[fr]" in e and "needs_review" in e for e in errors), errors)

    def test_rejects_specifier_mismatch_and_product_misspelling(self):
        entry = {
            "localizations": translated_all({
                "es": "RAMNotes guardó %lld",
                "pt": "RAMnotes salvou %@",
                "de": "RAMnotes speicherte %@",
                "fr": "RAMnotes a enregistré %@",
                "ar": "حفظ RAMnotes %@",
                "ja": "RAMnotes が %@ を保存しました",
                "zh-Hans": "RAMnotes 已保存 %@",
            })
        }
        errors = self.run_checker(make_catalog({"RAMnotes saved %@": entry}))
        self.assertTrue(any("[es]" in e and "specifiers" in e for e in errors), errors)
        self.assertTrue(any("[es]" in e and "misspelled" in e for e in errors), errors)

    def test_compares_specifier_types_by_argument_position(self):
        def errors(english, value):
            entry = valid_simple_entry()
            for node in entry["localizations"].values():
                node["stringUnit"]["value"] = value
            return self.run_checker(make_catalog({english: entry}))

        self.assertEqual(errors("%@ has %lld", "%2$lld: %1$@"), [])
        self.assertEqual(errors("%1$@ %2$lld", "%@ %lld"), [])
        self.assertEqual(errors("%.1f %02d 100%%", "%.2f %d 100%%"), [])
        for english, value in (("%1$@ %2$lld", "%1$lld %2$@"), ("%@ %lld", "%lld %@"),
                               ("%.1f MB", "MB"), ("%02d", "%02@")):
            with self.subTest(english=english, value=value):
                self.assertTrue(any("specifiers" in e for e in errors(english, value)))

    def test_rejects_missing_plural_categories(self):
        def plural_unit(categories):
            return {
                "variations": {
                    "plural": {
                        cat: {"stringUnit": {"state": "translated", "value": "%lld x"}}
                        for cat in categories
                    }
                }
            }

        localizations = {
            locale: plural_unit(cats)
            for locale, cats in MOD.PLURAL_CATEGORIES.items()
        }
        # Drop Arabic 'two' category.
        del localizations["ar"]["variations"]["plural"]["two"]
        errors = self.run_checker(make_catalog({"%lld items": {"localizations": localizations}}))
        self.assertTrue(any("[ar]" in e and "plural categories" in e for e in errors), errors)

    def test_rejects_untranslated_identical_english_outside_allowlist(self):
        entry = valid_simple_entry()
        entry["localizations"]["de"]["stringUnit"]["value"] = "Save Note"
        errors = self.run_checker(make_catalog({"Save Note": entry}))
        self.assertTrue(any("[de]" in e and "identical to English" in e for e in errors), errors)


if __name__ == "__main__":
    unittest.main()
