#!/bin/bash
# Precompile each target's string catalog into .lproj (spec 2026-10-16-imux-localization-design §4).
# Command-line `swift build` does not compile .xcstrings; it only copies the source file into the resource bundle
# (measured 10-16), so the generated output is checked in. LocalizationTests recompiles the catalogs and compares
# with the repo, so forgetting to run this script after editing a catalog turns the test red.
#
# Usage: scripts/compile-strings.sh [output-root]
#   No argument: write back to Sources/<Target>/Resources
#   With argument: write to <output-root>/<Target>/ (for test comparison; leaves the source tree untouched)
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_ROOT="${1:-}"
for catalog in Sources/*/Localization/Localizable.xcstrings; do
  target="$(basename "$(dirname "$(dirname "$catalog")")")"
  if [ -n "$OUT_ROOT" ]; then out="$OUT_ROOT/$target"; else out="Sources/$target/Resources"; fi
  mkdir -p "$out"
  # Clear old .lproj first: removed languages or keys must not linger in the generated output.
  find "$out" -maxdepth 1 -name '*.lproj' -type d -exec rm -r {} +
  xcrun xcstringstool compile "$catalog" --output-directory "$out"
done
