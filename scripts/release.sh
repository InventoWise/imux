#!/bin/bash
# Ship an iMux release (spec 2026-10-16-imux-in-app-update §7).
#
#   scripts/release.sh <version> --dry-run [--skip-tests]   # no certificates: ad-hoc signing, no notarization, no upload
#   scripts/release.sh <version> [--skip-tests]             # real: Developer ID signing -> notarize -> upload -> tag
#   The gate tier is chosen from changes since the previous tag (scripts/gate.sh); --full-tests forces the full tier, --skip-tests skips it.
#   scripts/release.sh <version> --dmg-only                 # add a DMG to an already-shipped version: package dist/<version>/iMux.app, notarize, upload to the same Release
#
# Two packages: the zip is for Sparkle (the appcast points to it and delta packages are built from it); the DMG is
# for people downloading for the first time: drag into "Applications", avoiding App Translocation when opened in
# place from "Downloads" (a read-only randomized path where Sparkle cannot replace the app in place, so no updates).
#
# Artifacts go to dist/<version>/. dist/archives/ is the release machine's local archive directory (all past zips
# + appcast.xml): generate_appcast builds delta packages from the old zips in it; on another machine without the old
# zips you merely lose the deltas, updates still work.
#
# Environment variables (for real releases; may be put in .release.env at the repo root, which is in .gitignore and read at script start):
#   SIGN_IDENTITY   required (real release), e.g. "Developer ID Application: <team name> (<team ID>)"; not needed for --dry-run
#   NOTARY_PROFILE  the name stored by notarytool store-credentials, default imux-notary
#   RELEASES_DIR    local clone of the public repo imux-releases (appcast.xml at the root, published via GitHub Pages), default ../imux-releases
#   RELEASES_REPO   default InventoWise/imux-releases
#   SPARKLE_ACCOUNT account name of the EdDSA private key in the keychain, default imux (generated with generate_keys --account imux)
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-}"
shift || true
DRY_RUN=0
SKIP_TESTS=0
FULL_TESTS=0
DMG_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --skip-tests) SKIP_TESTS=1 ;;
    --full-tests) FULL_TESTS=1 ;;
    --dmg-only) DMG_ONLY=1 ;;
    *) echo "error: unknown argument $arg" >&2; exit 2 ;;
  esac
done
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "usage: scripts/release.sh <x.y.z> [--dry-run] [--skip-tests|--full-tests] [--dmg-only]" >&2
  exit 2
fi

# The signing identity is not written into the open-source repo: the release machine provides it in .release.env (see the environment variables above).
[ -f .release.env ] && . ./.release.env
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-imux-notary}"
RELEASES_DIR="${RELEASES_DIR:-../imux-releases}"
RELEASES_REPO="${RELEASES_REPO:-InventoWise/imux-releases}"
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-imux}"
SPARKLE_BIN=".build/artifacts/sparkle/Sparkle/bin"
TAG="v$VERSION"
BUILD="$(git rev-list --count HEAD)"
OUT="dist/$VERSION"
APP="$OUT/iMux.app"
ZIP_NAME="iMux-$VERSION.zip"
DMG_NAME="iMux-$VERSION.dmg"
DOWNLOAD_PREFIX="https://github.com/$RELEASES_REPO/releases/download/$TAG/"

step() { echo; echo "==> $*"; }
fail() { echo "error: $*" >&2; exit 1; }

# DMG: the volume holds iMux.app and a shortcut to /Applications (opening it shows "drag it in"). No Finder
# background image or icon placement: that needs AppleScript driving Finder, which is unreliable in headless
# environments, and drag-and-drop is clear enough on its own.
# Signed with the same identity; in real mode it is notarized separately and stapled, so the first offline launch
# is not blocked by Gatekeeper.
make_dmg() {  # make_dmg <signing identity> <notarize 0/1>
  local identity="$1" notarize="$2" stage
  stage="$(mktemp -d)"
  ditto "$APP" "$stage/iMux.app"
  ln -s /Applications "$stage/Applications"
  rm -f "$OUT/$DMG_NAME"
  hdiutil create -quiet -volname "iMux" -srcfolder "$stage" -fs HFS+ -format UDZO -ov "$OUT/$DMG_NAME"
  rm -rf "$stage"
  if [ "$identity" = "-" ]; then
    codesign --force --sign - "$OUT/$DMG_NAME"
  else
    codesign --force --timestamp --sign "$identity" "$OUT/$DMG_NAME"
  fi
  if [ "$notarize" = 1 ]; then
    xcrun notarytool submit "$OUT/$DMG_NAME" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$OUT/$DMG_NAME"
    spctl --assess --type open --context context:primary-signature "$OUT/$DMG_NAME" \
      || fail "Gatekeeper assessment of the DMG failed"
  fi
}

# ---------- Add a DMG (already-shipped version) ----------
if [ $DMG_ONLY = 1 ]; then
  step "Adding a DMG to the shipped $TAG"
  [ -n "$SIGN_IDENTITY" ] || fail "no SIGN_IDENTITY: put SIGN_IDENTITY=\"Developer ID Application: ...\" in .release.env"
  [ -d "$APP" ] || fail "${APP} not found (can only be added from the original release directory: it must be the notarized copy)"
  xcrun stapler validate "$APP" >/dev/null || fail "$APP has no stapled notarization ticket; it is not the copy that was officially released"
  [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")" = "$VERSION" ] \
    || fail "the version of $APP is not $VERSION"
  gh release view "$TAG" -R "$RELEASES_REPO" >/dev/null || fail "$RELEASES_REPO has no Release $TAG"
  make_dmg "$SIGN_IDENTITY" 1
  gh release upload "$TAG" "$OUT/$DMG_NAME" -R "$RELEASES_REPO" --clobber
  echo
  echo "Added: https://github.com/$RELEASES_REPO/releases/download/$TAG/$DMG_NAME"
  exit 0
fi

# ---------- 0. Pre-release checks ----------
step "Checking (${VERSION}, build ${BUILD}, $([ $DRY_RUN = 1 ] && echo dry-run || echo real))"
[ -s assets/update/SUPublicEDKey ] || fail "missing assets/update/SUPublicEDKey (Sparkle public key); the built app would not check for updates"
[ -x "$SPARKLE_BIN/generate_appcast" ] || swift package resolve >/dev/null
"$SPARKLE_BIN/generate_keys" --account "$SPARKLE_ACCOUNT" -p >/dev/null \
  || fail "the keychain has no EdDSA private key for account $SPARKLE_ACCOUNT (generate_keys --account ${SPARKLE_ACCOUNT}, or import from a backup with -f)"
if [ $DRY_RUN = 0 ]; then
  [ -z "$(git status --porcelain)" ] || fail "the working tree has uncommitted changes; a real release must correspond to a commit"
  git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && fail "tag $TAG already exists"
  [ -n "$SIGN_IDENTITY" ] || fail "no SIGN_IDENTITY: put SIGN_IDENTITY=\"Developer ID Application: ...\" in .release.env"
  security find-identity -v -p codesigning | grep -qF "$SIGN_IDENTITY" || fail "the keychain has no signing identity: $SIGN_IDENTITY"
  xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null \
    || fail "notarization credentials $NOTARY_PROFILE unavailable (xcrun notarytool store-credentials $NOTARY_PROFILE ...）"
  gh auth status >/dev/null 2>&1 || fail "gh is not logged in"
  [ -d "$RELEASES_DIR/.git" ] || fail "local clone of $RELEASES_REPO not found: $RELEASES_DIR"
  [ -z "$(git -C "$RELEASES_DIR" status --porcelain)" ] || fail "$RELEASES_DIR has uncommitted changes"
  git -C "$RELEASES_DIR" pull --ff-only -q
fi

# ---------- 1. Gate ----------
# The tier is chosen from the changes in this release (previous tag until now): core changes run the full tier,
# otherwise main / quick (spec 2026-10-24-imux-gate-tiers-design). --full-tests forces the full tier.
if [ $SKIP_TESTS = 0 ]; then
  PREV_TAG="$(git describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true)"
  if [ $FULL_TESTS = 1 ]; then GATE_ARGS=(--level=full); else GATE_ARGS=(--base="${PREV_TAG:-origin/main}"); fi
  step "Gate (${GATE_ARGS[*]})"
  scripts/gate.sh "${GATE_ARGS[@]}" || fail "the gate failed, logs are in .gate-logs/"
else
  echo "(tests skipped)"
fi

# ---------- 2. Build the universal .app ----------
step "Building universal release"
rm -rf "$OUT/iMux.app"
VERSION="$VERSION" BUILD="$BUILD" UNIVERSAL=1 APP="$APP" ./scripts/make-app.sh release
ARCHS="$(lipo -archs "$APP/Contents/MacOS/iMux")"
[[ "$ARCHS" == *arm64* && "$ARCHS" == *x86_64* ]] || fail "not universal: $ARCHS"

# ---------- 3. Signing (inside-out; Sparkle's nested components are signed one by one, see the Sparkle docs, Publishing) ----------
# Ad-hoc signing does not enable the hardened runtime: it brings library validation, which requires the app and the
# libraries it loads to share a Team ID; ad-hoc has no Team ID, so dyld refuses to load Sparkle.framework and the
# app crashes on launch (measured with update-e2e 2026-10-16). Real signing has the same Team ID, so it is enabled.
if [ $DRY_RUN = 1 ]; then
  IDENTITY="-"; TS="--timestamp=none"; RUNTIME=()
else
  IDENTITY="$SIGN_IDENTITY"; TS="--timestamp"; RUNTIME=(--options runtime)
fi
step "Signing (${IDENTITY})"
SPARKLE_FW="$APP/Contents/Frameworks/Sparkle.framework"
sign() { codesign --force ${RUNTIME[@]+"${RUNTIME[@]}"} $TS --sign "$IDENTITY" "$@"; }
sign "$SPARKLE_FW/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$SPARKLE_FW/Versions/B/XPCServices/Downloader.xpc"
sign "$SPARKLE_FW/Versions/B/Autoupdate"
sign "$SPARKLE_FW/Versions/B/Updater.app"
sign "$SPARKLE_FW"
# Finder extension: the sandbox entitlements can only be applied when signing the extension itself (spec 2026-10-26-imux-finder-open-design §4).
sign --entitlements Extensions/FinderOpen/FinderOpen.entitlements "$APP/Contents/PlugIns/iMuxFinderOpen.appex"
sign "$APP"
codesign --verify --deep --strict "$APP"

# ---------- 4. Package, notarize, staple ----------
step "Packaging $ZIP_NAME"
zip_app() { rm -f "$OUT/$ZIP_NAME"; ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/$ZIP_NAME"; }
zip_app
if [ $DRY_RUN = 0 ]; then
  step "Notarizing (a few minutes)"
  xcrun notarytool submit "$OUT/$ZIP_NAME" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  spctl --assess --type execute "$APP" || fail "Gatekeeper assessment failed"
  zip_app   # repackage the stapled app so the first offline launch is not blocked
  step "DMG (sign, notarize, staple)"
  make_dmg "$IDENTITY" 1
else
  echo "(dry-run: notarization skipped)"
  step "DMG (ad-hoc, not notarized)"
  make_dmg "-" 0
fi

# ---------- 5. appcast (only this version is inserted; old entries are kept as is) ----------
if [ $DRY_RUN = 1 ]; then ARCHIVES="dist/dryrun-archives"; else ARCHIVES="dist/archives"; fi
mkdir -p "$ARCHIVES"
if [ -f "$RELEASES_DIR/appcast.xml" ]; then cp "$RELEASES_DIR/appcast.xml" "$ARCHIVES/appcast.xml"; fi
cp "$OUT/$ZIP_NAME" "$ARCHIVES/"
NOTES="docs/release-notes/$VERSION.md"
if [ -f "$NOTES" ]; then cp "$NOTES" "$ARCHIVES/iMux-$VERSION.md"; else echo "warning: no ${NOTES}; this version has no release notes" >&2; fi
step "Generating appcast"
"$SPARKLE_BIN/generate_appcast" --account "$SPARKLE_ACCOUNT" --versions "$BUILD" \
  --download-url-prefix "$DOWNLOAD_PREFIX" --embed-release-notes "$ARCHIVES"
# generate_appcast also applies this run's --download-url-prefix to the entries of every old zip in the archive
# directory (when shipping 0.2.1, the URL of 0.2.0 was rewritten to download/v0.2.1/iMux-0.2.0.zip, a 404). The old
# zips must stay in the directory to build deltas, so after generating, point each old version's URL back at its own
# tag; delta packages (iMux<new build>-<old build>.delta) belong to this Release and are left alone.
perl -pi -e 's#(releases/download/)v\Q'"$VERSION"'\E/iMux-((?!\Q'"$VERSION"'\E\.zip)[0-9]+\.[0-9]+\.[0-9]+)\.zip#${1}v${2}/iMux-${2}.zip#g' "$ARCHIVES/appcast.xml"
grep -q "download/$TAG/iMux-[0-9.]*\.zip" "$ARCHIVES/appcast.xml" \
  && [ "$(grep -o "download/$TAG/iMux-[0-9.]*\.zip" "$ARCHIVES/appcast.xml" | sort -u)" != "download/$TAG/$ZIP_NAME" ] \
  && fail "the appcast still has an old version pointing at $TAG"
# Delta packages for this version (generate_appcast writes them into the archive directory; the file name carries the new build number).
DELTAS=()
while IFS= read -r f; do DELTAS+=("$f"); done < <(find "$ARCHIVES" -maxdepth 1 -name "iMux$BUILD-*.delta" 2>/dev/null)

# ---------- 6. Publish ----------
if [ $DRY_RUN = 1 ]; then
  step "dry-run complete; below are the publish commands a real release would run (not executed)"
  echo "  gh release create $TAG $OUT/$DMG_NAME $OUT/$ZIP_NAME ${DELTAS[*]:-} -R $RELEASES_REPO --title 'iMux $VERSION' --notes-file $NOTES"
  echo "  cp $ARCHIVES/appcast.xml $RELEASES_DIR/ && git -C $RELEASES_DIR commit -am 'iMux $VERSION' && git -C $RELEASES_DIR push"
  echo "  git tag $TAG && git push origin $TAG"
  echo
  echo "Artifacts: $APP"
  echo "      $OUT/$ZIP_NAME"
  echo "      $OUT/$DMG_NAME"
  echo "      $ARCHIVES/appcast.xml"
  exit 0
fi

step "Uploading to Release $TAG of $RELEASES_REPO"
# Release page = release notes + fixed install and system requirements (the appcast embeds only the release notes; the Sparkle window does not need this part).
RELEASE_BODY="$OUT/release-body.md"
{ [ -f "$NOTES" ] && cat "$NOTES" || echo "iMux $VERSION"; echo; cat docs/release-notes/requirements.md; } >"$RELEASE_BODY"
NOTES_ARGS=(--notes-file "$RELEASE_BODY")
gh release create "$TAG" "$OUT/$DMG_NAME" "$OUT/$ZIP_NAME" ${DELTAS[@]+"${DELTAS[@]}"} -R "$RELEASES_REPO" \
  --title "iMux $VERSION" "${NOTES_ARGS[@]}"

step "Checking that every download URL in the appcast works (assets just uploaded, before pushing the appcast)"
# Safety net for any wrongly rewritten URL (including old versions' delta packages): stop it before pushing, so installed users never get a 404.
while IFS= read -r url; do
  code="$(curl -s -o /dev/null -L -I -w '%{http_code}' "$url" || true)"
  [ "$code" = "200" ] || fail "a URL in the appcast cannot be opened (HTTP $code): $url"
done < <(grep -o 'url="https://[^"]*"' "$ARCHIVES/appcast.xml" | cut -d'"' -f2 | sort -u)

step "Pushing the appcast (GitHub Pages takes about 1 minute to take effect)"
cp "$ARCHIVES/appcast.xml" "$RELEASES_DIR/appcast.xml"
git -C "$RELEASES_DIR" add appcast.xml
git -C "$RELEASES_DIR" commit -q -m "iMux ${VERSION} (build ${BUILD})"
git -C "$RELEASES_DIR" push -q

step "Tagging $TAG"
git tag -a "$TAG" -m "iMux $VERSION"
git push -q origin "$TAG"

echo
echo "Published iMux ${VERSION} (build ${BUILD}). Installed copies of iMux will find it on their next background check (within 24 hours)."
