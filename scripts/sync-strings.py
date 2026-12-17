#!/usr/bin/env python3
"""Keep each target's string catalog in sync with the code (spec 2026-10-16-imux-localization-design §4).

Keys are not guessed with regexes: swiftc extracts them itself (-emit-localized-strings), so the placeholder types of
interpolations (%lld / %@ / %lf) are character-for-character identical to the keys the runtime
String.LocalizationValue computes. Only literals on a line with `L10n.tr("..."` are collected: SwiftUI's Text("...")
and similar literals are extracted too, but they look up the main bundle and are not managed by the catalog.

  scripts/sync-strings.py [--translations translations.json]

- Keys newly appearing in the code are added to the catalog; keys the code no longer uses are removed.
- The translations JSON only fills in keys that have no Chinese yet; existing translations are governed by the
  catalog, edit the catalog directly to change them.
- Translations JSON: {"<Target>": {"<key>": "<Chinese>" | {"zh-Hans": "...", "one": "<English singular>"}}}.
  Keys containing %lld need "one", otherwise English shows "1 commands".
- Finally run scripts/compile-strings.sh to regenerate the .lproj files. Untranslated keys are listed, and
  LocalizationTests also turns red.
A separate --scratch-path is used so the normal .build is not polluted (changing compile flags would rebuild the whole package).
"""
import argparse
import json
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
LANG = "zh-Hans"


def extract() -> dict[str, dict[str, str]]:
    """Keys of every `L10n.tr("...")` in each target -> translator comment. Build IMuxUI once (it depends on all the
    other targets with strings) and assign keys to targets by the directory of the source file."""
    with tempfile.TemporaryDirectory() as out:
        subprocess.run(
            ["swift", "build", "--scratch-path", str(ROOT / ".build/strings"), "--target", "IMuxUI",
             "-Xswiftc", "-emit-localized-strings", "-Xswiftc", "-emit-localized-strings-path", "-Xswiftc", out],
            cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
        keys: dict[str, dict[str, str]] = {}
        for data in sorted(pathlib.Path(out).glob("*.stringsdata")):
            doc = json.loads(data.read_text())
            source = pathlib.Path(doc["source"]).resolve()
            try:
                target = source.relative_to(ROOT / "Sources").parts[0]
            except ValueError:
                continue  # dependency package (SwiftTerm)
            lines = source.read_text().split("\n")
            for entry in doc["tables"].get("Localizable", []):
                loc = entry["location"]
                # Column numbers count UTF-8 bytes (slicing by characters would misalign when the line has multi-byte characters such as "◌").
                line = lines[loc["startingLine"] - 1].encode()
                before = line[: loc["startingColumn"] - 1].decode(errors="ignore")
                if not re.search(r"L10n\.tr\(\s*$", before):
                    continue
                window = "\n".join(lines[loc["startingLine"] - 1: loc["startingLine"] + 3])
                comment = re.search(r'comment:\s*"((?:[^"\\]|\\.)*)"', window)
                keys.setdefault(target, {}).setdefault(entry["key"], comment.group(1) if comment else "")
        return keys


def unit(value: str) -> dict:
    return {"stringUnit": {"state": "translated", "value": value}}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--translations")
    args = parser.parse_args()
    translations = json.loads(pathlib.Path(args.translations).read_text()) if args.translations else {}
    untranslated: list[str] = []
    extracted = extract()
    for catalog_path in sorted(ROOT.glob("Sources/*/Localization/Localizable.xcstrings")):
        target = catalog_path.parent.parent.name
        used = extracted.get(target, {})
        catalog = json.loads(catalog_path.read_text())
        strings = catalog["strings"]
        given = translations.get(target, {})
        for key in set(strings) - set(used):
            del strings[key]
        for key, comment in used.items():
            entry = strings.setdefault(key, {"extractionState": "manual", "localizations": {}})
            if comment:
                entry["comment"] = comment
            # The catalog is the single source: the translations JSON only fills new keys that lack Chinese and never
            # overwrites existing (possibly hand-edited) translations in the catalog (10-17: one sync overwrote the
            # hand-edited zh-Hans wording for "session" back to the old wording across the board).
            if key in given and LANG not in entry["localizations"]:
                value = given[key]
                value = value if isinstance(value, dict) else {LANG: value}
                entry["localizations"][LANG] = unit(value[LANG])
                if "one" in value:
                    entry["localizations"]["en"] = {"variations": {"plural": {
                        "one": unit(value["one"]), "other": unit(key)}}}
            if LANG not in entry["localizations"]:
                untranslated.append(f"{target}: {key}")
            if "%lld" in key and "en" not in entry["localizations"]:
                print(f"warning: {target}: \"{key}\" has no English singular variant", file=sys.stderr)
        unknown = set(given) - set(used)
        if unknown:
            print(f"warning: {target}: translations contain keys the code does not use: {sorted(unknown)}", file=sys.stderr)
        catalog["strings"] = dict(sorted(strings.items()))
        catalog_path.write_text(json.dumps(catalog, ensure_ascii=False, indent=2) + "\n")
        print(f"{target}: {len(strings)} keys")
    subprocess.run([str(ROOT / "scripts/compile-strings.sh")], check=True)
    for line in untranslated:
        print(f"untranslated {line}")
    return 1 if untranslated else 0


if __name__ == "__main__":
    sys.exit(main())
