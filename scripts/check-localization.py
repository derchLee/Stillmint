#!/usr/bin/env python3
"""Validate Stillmint's seven native resource sets; does not prove translation quality."""
import argparse
import collections
import json
import pathlib
import plistlib
import re
import sys
import tempfile
import unittest

LANGUAGES = ("en", "zh-Hans", "ja", "es", "de", "fr", "ko")
PERMISSIONS = {"NSPhotoLibraryUsageDescription", "NSPhotoLibraryAddUsageDescription"}
PAIR = re.compile(r'"((?:\\.|[^"\\])*)"\s*=\s*"((?:\\.|[^"\\])*)"\s*;', re.S)
TOKEN = re.compile(r'%(?:(\d+)\$)?(?:[-+ #0]*\d*(?:\.\d+)?)?(@|lld|ld|d|f|g|s|u)')
MACRO = re.compile(r'%#@([A-Za-z0-9_]+)@')
SWIFT_STRING = r'"((?:\\.|[^"\\])*)"'

def validate_sources(repo, manifest):
    """Check literal presentation sites and explicit helper keys, not arbitrary internal strings.

    Dynamic user/system text still needs the per-file human audit; listing a source file
    here never exempts Domain, adapters or model errors from that audit.
    """
    errors = []
    known = set(manifest.get("strings", {})) | set(manifest.get("plurals", {}))
    allowed = manifest.get("sourceExceptions", {})
    for relative in manifest.get("sources", {}):
        path = repo / relative
        if not path.is_file():
            errors.append(f"source audit: missing {relative}")
            continue
        source = path.read_text(encoding="utf-8")
        for match in re.finditer(r'L10n\.(?:text|format|count|countAndSize)\(\s*' + SWIFT_STRING, source):
            try:
                key = json.loads('"' + match[1] + '"')
            except ValueError:
                errors.append(f"{relative}: dynamic/interpolated resource key is not stable")
                continue
            if key not in known:
                errors.append(f"{relative}: helper key absent from manifest {key!r}")
        calls = r'(?:Text|Button|Label|Section|GroupBox|ProgressView|ContentUnavailableView|navigationTitle|accessibilityLabel|accessibilityHint|alert)'
        for match in re.finditer(r'\b' + calls + r'\(\s*' + SWIFT_STRING, source):
            literal = match[1]
            if literal and literal not in allowed.get(relative, []):
                line = source.count('\n', 0, match.start()) + 1
                errors.append(f"{relative}:{line}: presentation literal bypasses L10n {literal!r}")
    return errors

def parse_strings(path):
    source = path.read_text(encoding="utf-8")
    # Preserve comment-like characters inside quoted values (for example HTTPS URLs).
    source = re.sub(r'"(?:\\.|[^"\\])*"|/\*.*?\*/|//[^\n]*',
                    lambda match: match[0] if match[0].startswith('"') else '', source, flags=re.S)
    result = {}
    cursor = 0
    for match in PAIR.finditer(source):
        if source[cursor:match.start()].strip():
            raise ValueError(f"{path.name}: invalid strings syntax")
        key, value = (json.loads('"' + raw + '"') for raw in match.groups())
        if key in result:
            raise ValueError(f"{path.name}: duplicate key {key!r}")
        if not value.strip():
            raise ValueError(f"{path.name}: empty value for {key!r}")
        result[key] = value
        cursor = match.end()
    if source[cursor:].strip():
        raise ValueError(f"{path.name}: invalid trailing syntax")
    return result

def placeholders(text):
    text = text.replace("%%", "")
    text = MACRO.sub("", text)
    slots = {}
    cursor = 1
    explicit = implicit = False
    end = 0
    for match in TOKEN.finditer(text):
        if "%" in text[end:match.start()]:
            raise ValueError("invalid format placeholder")
        if match[1]:
            explicit = True
            index = int(match[1])
        else:
            implicit = True
            index = cursor
            cursor += 1
        if index < 1:
            raise ValueError("placeholder position must be positive")
        slots.setdefault(index, []).append(match[2])
        end = match.end()
    if "%" in text[end:] or (explicit and implicit):
        raise ValueError("invalid or mixed format placeholder")
    return {index: collections.Counter(types) for index, types in slots.items()}

def validate(root, manifest=None):
    errors = []
    resources = {}
    for language in LANGUAGES:
        folder = root / (language + ".lproj")
        resources[language] = {}
        for filename in ("Localizable.strings", "Localizable.stringsdict", "InfoPlist.strings"):
            path = folder / filename
            try:
                if filename.endswith("stringsdict"):
                    value = plistlib.loads(path.read_bytes())
                    if not isinstance(value, dict):
                        raise ValueError("stringsdict must be a dictionary")
                else:
                    value = parse_strings(path)
                if not value:
                    raise ValueError("resource must not be empty")
                resources[language][filename] = value
            except (OSError, ValueError, plistlib.InvalidFileException) as error:
                errors.append(f"{language}/{filename}: {error}")
    baseline = resources["en"]
    if manifest is not None:
        declared = manifest.get("languages", [])
        if len(declared) != len(LANGUAGES) or set(declared) != set(LANGUAGES):
            errors.append("source manifest: language contract mismatch")
        for filename, field in [("Localizable.strings", "strings"), ("Localizable.stringsdict", "plurals")]:
            expected = manifest.get(field, {})
            if filename in baseline and set(baseline[filename]) != set(expected):
                errors.append(f"en/{filename}: source manifest key mismatch")
        for key, value in manifest.get("strings", {}).items():
            if key in baseline.get("Localizable.strings", {}) and baseline["Localizable.strings"][key] != value:
                errors.append(f"en/Localizable.strings/{key}: English source default differs from approved manifest")
    for language, tables in resources.items():
        for filename in ("Localizable.strings", "InfoPlist.strings"):
            if filename not in baseline or filename not in tables:
                continue
            reference, translated = baseline[filename], tables[filename]
            if set(reference) != set(translated):
                errors.append(f"{language}/{filename}: key parity mismatch missing={sorted(set(reference)-set(translated))} extra={sorted(set(translated)-set(reference))}")
            if filename == "InfoPlist.strings" and set(translated) != PERMISSIONS:
                errors.append(f"{language}/{filename}: exactly existing Photos permission keys required")
            for key in reference.keys() & translated.keys():
                try:
                    if placeholders(reference[key]) != placeholders(translated[key]):
                        raise ValueError("placeholder type/count/position mismatch")
                except ValueError as error:
                    errors.append(f"{language}/{filename}/{key}: {error}")
        if "Localizable.stringsdict" not in baseline or "Localizable.stringsdict" not in tables:
            continue
        reference, translated = baseline["Localizable.stringsdict"], tables["Localizable.stringsdict"]
        if set(reference) != set(translated):
            errors.append(f"{language}/Localizable.stringsdict: key parity mismatch")
        for key, entry in translated.items():
            try:
                format_string = entry["NSStringLocalizedFormatKey"]
                variables = MACRO.findall(format_string)
                if not variables:
                    raise ValueError("missing native plural macro")
                for name in variables:
                    rule = entry[name]
                    if rule["NSStringFormatSpecTypeKey"] != "NSStringPluralRuleType":
                        raise ValueError("invalid plural rule type")
                    value_type = rule["NSStringFormatValueTypeKey"]
                    if value_type not in ("d", "ld", "lld"):
                        raise ValueError("invalid count type")
                    if not rule.get("other", "").strip():
                        raise ValueError("plural requires nonempty other")
                    if language not in ("ja", "zh-Hans", "ko") and not rule.get("one", "").strip():
                        raise ValueError("language requires one branch")
                    for branch, value in rule.items():
                        if branch.startswith("NSString"):
                            continue
                        if not isinstance(value, str) or not value.strip():
                            raise ValueError("empty plural branch")
                        signature = placeholders(value)
                        if any(kind not in (value_type, "@") for types in signature.values() for kind in types):
                            raise ValueError("plural branch count type mismatch")
                        if key in reference and name in reference[key]:
                            original_rule = reference[key][name]
                            original_branch = original_rule.get(branch, original_rule["other"])
                            if placeholders(original_branch) != signature:
                                raise ValueError("plural branch placeholder parity mismatch")
                    if key in reference and reference[key][name]["NSStringFormatValueTypeKey"] != value_type:
                        raise ValueError("plural type parity mismatch")
            except (KeyError, TypeError, ValueError) as error:
                errors.append(f"{language}/Localizable.stringsdict/{key}: {error}")
    return errors

class CheckerTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = pathlib.Path(self.directory.name)
        for language in LANGUAGES:
            folder = self.root / (language + ".lproj")
            folder.mkdir()
            (folder / "Localizable.strings").write_text('"Hello %1$@ %2$lld" = "Hello %1$@ %2$lld";', encoding="utf-8")
            (folder / "InfoPlist.strings").write_text(''.join('"%s" = "Purpose";' % key for key in sorted(PERMISSIONS)), encoding="utf-8")
            plural = {"%lld items": {"NSStringLocalizedFormatKey": "%#@items@", "items": {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld", "one": "%lld item", "other": "%lld items"}}}
            (folder / "Localizable.stringsdict").write_bytes(plistlib.dumps(plural))
    def test_valid_and_legal_positional_reorder(self):
        path = self.root / "de.lproj/Localizable.strings"
        path.write_text('"Hello %1$@ %2$lld" = "%2$lld Hallo %1$@";', encoding="utf-8")
        self.assertEqual(validate(self.root), [])
    def test_wrong_placeholder_type_is_rejected(self):
        path = self.root / "fr.lproj/Localizable.strings"
        path.write_text('"Hello %1$@ %2$lld" = "Salut %1$@ %2$d";', encoding="utf-8")
        self.assertTrue(any("placeholder type" in error for error in validate(self.root)))
    def test_missing_language_is_rejected(self):
        (self.root / "ja.lproj/Localizable.strings").unlink()
        self.assertTrue(any("ja/Localizable.strings:" in error for error in validate(self.root)))
    def test_duplicate_key_is_rejected(self):
        path = self.root / "es.lproj/Localizable.strings"
        path.write_text('"a" = "a"; "a" = "b";', encoding="utf-8")
        self.assertTrue(any("duplicate key" in error for error in validate(self.root)))
    def test_comment_markers_inside_values_are_preserved(self):
        path = self.root / "en.lproj/Localizable.strings"
        path.write_text('/* note */ "URL" = "https://example.test/a/*b*/"; // note', encoding="utf-8")
        self.assertEqual(parse_strings(path), {"URL": "https://example.test/a/*b*/"})
    def test_source_manifest_missing_key_is_rejected(self):
        contract = {"languages": list(LANGUAGES), "strings": {"new source key": "new source key"}, "plurals": {}}
        self.assertTrue(any("source manifest key mismatch" in error for error in validate(self.root, contract)))
    def test_visible_literal_and_unlisted_helper_key_are_rejected(self):
        (self.root / "Source.swift").write_text('Text("Not translated"); L10n.text("Missing key")', encoding="utf-8")
        contract = {"strings": {}, "plurals": {}, "sources": {"Source.swift": []}}
        errors = validate_sources(self.root, contract)
        self.assertTrue(any("presentation literal bypasses" in error for error in errors))
        self.assertTrue(any("helper key absent" in error for error in errors))
    def test_precise_audited_numeric_exception_does_not_exempt_other_text(self):
        (self.root / "Source.swift").write_text('Text("20"); Text("Unreviewed")', encoding="utf-8")
        contract = {"sources": {"Source.swift": []}, "sourceExceptions": {"Source.swift": ["20"]}}
        errors = validate_sources(self.root, contract)
        self.assertEqual(len(errors), 1)
        self.assertIn("Unreviewed", errors[0])

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=pathlib.Path, default=pathlib.Path(__file__).resolve().parents[1] / "ClearKeep/Resources")
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--manifest", type=pathlib.Path, default=pathlib.Path(__file__).resolve().parents[1] / "docs/localization/source-keys.json")
    options = parser.parse_args()
    if options.self_test:
        return 0 if unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(CheckerTests)).wasSuccessful() else 1
    manifest = json.loads(options.manifest.read_text(encoding="utf-8")) if options.manifest.exists() else None
    errors = validate(options.root, manifest)
    if manifest is not None:
        errors.extend(validate_sources(pathlib.Path(__file__).resolve().parents[1], manifest))
    for error in errors:
        print("FAIL:", error)
    print(f"Localization resource check: {'FAIL' if errors else 'PASS'} ({len(errors)} errors; {len(LANGUAGES)} languages)")
    return bool(errors)

if __name__ == "__main__":
    sys.exit(main())
