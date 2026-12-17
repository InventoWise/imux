#!/bin/bash
# Wrap the SwiftPM-built executable into an .app.
# A bare binary usually runs too, but without a bundle identifier some system services (including certain input
# method paths) misbehave; a few dozen lines of wrapping eliminates a whole class of "only breaks on some machines".
#
# Usage: scripts/make-app.sh [debug|release]
# Environment variables (passed in by scripts/release.sh when releasing; normally unset):
#   VERSION    CFBundleShortVersionString; defaults to the latest v* tag, or 0.1.0 when there is no tag
#   BUILD      CFBundleVersion (Sparkle compares versions with it; must increase monotonically); defaults to the git commit count
#   UNIVERSAL  1 = build arm64 + x86_64 together (for releases); default is the host architecture only
#   APP        output path, default .build/iMux.app
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
VERSION="${VERSION:-$(git describe --tags --match 'v[0-9]*' --abbrev=0 2>/dev/null | sed 's/^v//' || true)}"
VERSION="${VERSION:-0.1.0}"
BUILD="${BUILD:-$(git rev-list --count HEAD)}"
APP="${APP:-.build/iMux.app}"

if [ "${UNIVERSAL:-0}" = "1" ]; then
  # Build each architecture separately and merge with lipo. Not `--arch arm64 --arch x86_64`: that switches to the
  # xcbuild backend, which must compile SwiftTerm's Shaders.metal and fails without the Metal toolchain
  # (measured 2026-10-16); building one architecture per --triple uses the usual native backend, which does not need it.
  for arch in arm64 x86_64; do
    swift build -c "$CONFIG" --product imux --triple "$arch-apple-macosx14.0"
  done
  BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path --triple arm64-apple-macosx14.0)"
  X86_DIR="$(swift build -c "$CONFIG" --show-bin-path --triple x86_64-apple-macosx14.0)"
else
  swift build -c "$CONFIG" --product imux
  BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
if [ "${UNIVERSAL:-0}" = "1" ]; then
  lipo -create "$BIN_DIR/imux" "$X86_DIR/imux" -output "$APP/Contents/MacOS/iMux"
else
  cp "$BIN_DIR/imux" "$APP/Contents/MacOS/iMux"
fi

# Sparkle is a dynamic framework: SwiftPM puts it next to the executable with an @loader_path rpath.
# Inside the .app it goes to the standard Contents/Frameworks location, with an added rpath pointing there. ditto keeps the symlinks inside the framework.
ditto "$BIN_DIR/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/iMux"

# Localization resource bundles (spec 2026-10-16-imux-localization-design §4). They go in Contents/Resources: code
# signing requires resources there, and each module's `L10n.bundle` looks there first (SwiftPM's generated
# Bundle.module only looks at the .app root and the build directory, so it crashes on another machine).
# Resources are identical for both architectures, so copy the one from BIN_DIR; test-target bundles are not copied.
for bundle in "$BIN_DIR"/iMux_*.bundle; do
  case "$bundle" in *Tests.bundle) continue ;; esac
  # When the bundle root has a Resources/ directory, CFBundle looks for resources only there and ignores every
  # .lproj at the root, so the UI falls back to the English keys (measured 10-17: built once while Resources/ was
  # empty, SwiftPM left the empty directory behind, and incremental builds do not clean it).
  if [ -d "$bundle/Resources" ]; then
    echo "error: $bundle contains a stale Resources/ directory; delete this resource bundle and rebuild: rm -r \"$bundle\"" >&2
    exit 1
  fi
  ditto "$bundle" "$APP/Contents/Resources/$(basename "$bundle")"
done

# Finder context menu "Open in iMux" (spec 2026-10-26-imux-finder-open-design). SwiftPM cannot build an app
# extension, so swiftc is called directly here: -application-extension only allows extension-safe APIs, and the
# entry point is the system's _NSExtensionMain.
# FolderOpenURL.swift is the same source file as in the main app (Foundation only), so the URL rules cannot diverge.
APPEX="$APP/Contents/PlugIns/iMuxFinderOpen.appex"
EXT_SRC=(Extensions/FinderOpen/FinderOpen.swift Sources/IMuxUI/FolderOpenURL.swift)
build_finder_extension() {  # build_finder_extension <arch> <output>
  mkdir -p "$(dirname "$2")"
  swiftc -O -target "$1-apple-macosx14.0" -module-name IMuxFinderOpen -parse-as-library -application-extension \
    "${EXT_SRC[@]}" -framework FinderSync -Xlinker -e -Xlinker _NSExtensionMain -o "$2"
}
mkdir -p "$APPEX/Contents/MacOS" "$APPEX/Contents/Resources"
if [ "${UNIVERSAL:-0}" = "1" ]; then
  for arch in arm64 x86_64; do build_finder_extension "$arch" ".build/finder-open/$arch/iMuxFinderOpen"; done
  lipo -create .build/finder-open/arm64/iMuxFinderOpen .build/finder-open/x86_64/iMuxFinderOpen \
    -output "$APPEX/Contents/MacOS/iMuxFinderOpen"
else
  build_finder_extension "$(uname -m)" "$APPEX/Contents/MacOS/iMuxFinderOpen"
fi
ditto Extensions/FinderOpen/en.lproj "$APPEX/Contents/Resources/en.lproj"
ditto Extensions/FinderOpen/zh-Hans.lproj "$APPEX/Contents/Resources/zh-Hans.lproj"
# The menu item icon uses the app's logo (the extension is sandboxed and cannot read the outer app's resources, so copy one in).
[ -f assets/icon/AppIcon.icns ] && cp assets/icon/AppIcon.icns "$APPEX/Contents/Resources/AppIcon.icns"
cat > "$APPEX/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>iMux</string>
  <key>CFBundleExecutable</key><string>iMuxFinderOpen</string>
  <key>CFBundleIdentifier</key><string>com.inventowise.imux.FinderOpen</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string></array>
  <key>CFBundleName</key><string>iMuxFinderOpen</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSExtension</key>
  <dict>
    <key>NSExtensionAttributes</key><dict/>
    <key>NSExtensionPointIdentifier</key><string>com.apple.FinderSync</string>
    <key>NSExtensionPrincipalClass</key><string>IMuxFinderOpen.FinderOpen</string>
  </dict>
</dict>
</plist>
PLIST

# In-app update feed and public key (spec 2026-10-16-imux-in-app-update §4). When the public key file does not
# exist, neither entry is written and the built app does not start update checks (`AppUpdatePolicy`). The private
# key lives only in the release machine's keychain, never in the repo.
UPDATE_KEYS=""
if [ -s "assets/update/SUPublicEDKey" ]; then
  UPDATE_KEYS="  <key>SUFeedURL</key><string>https://imux-release.inventowise.com/appcast.xml</string>
  <key>SUPublicEDKey</key><string>$(tr -d '[:space:]' < assets/update/SUPublicEDKey)</string>
  <key>SUAutomaticallyUpdate</key><true/>"
fi

# The icon is a checked-in artifact and is not generated here: it does not change with the code, so re-rasterizing
# on every build is wasted time. Run scripts/make-icon.swift manually when the design changes.
# macOS 26 renders a modern icon only when it finds CFBundleIconName + Assets.car.
# With only an .icns it gets wrapped in a gray backing plate (measured comparison in the spec §7 revision). The
# .icns is still included as a fallback where Assets.car cannot be read.
ICON_KEY=""
if [ -f "assets/icon/Assets.car" ]; then
  cp "assets/icon/Assets.car" "$APP/Contents/Resources/Assets.car"
  ICON_KEY="  <key>CFBundleIconName</key><string>AppIcon</string>"
fi
if [ -f "assets/icon/AppIcon.icns" ]; then
  cp "assets/icon/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
  ICON_KEY="$ICON_KEY
  <key>CFBundleIconFile</key><string>AppIcon</string>"
fi
if [ -z "$ICON_KEY" ]; then
  echo "warning: assets/icon/ has no icon artifacts; the built .app will have no icon." >&2
  echo "         Run swift scripts/make-icon.swift assets/icon/logo.png to generate them." >&2
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>iMux</string>
$ICON_KEY
  <key>CFBundleIdentifier</key><string>com.inventowise.imux</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string></array>
  <key>CFBundleName</key><string>iMux</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>com.inventowise.imux.open</string>
    <key>CFBundleURLSchemes</key><array><string>imux</string></array>
  </dict></array>
  <key>CFBundleVersion</key><string>$BUILD</string>
$UPDATE_KEYS
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

# Modifying the binary (install_name_tool) invalidates its signature; re-sign ad hoc for local runs. For releases,
# release.sh re-signs with the Developer ID.
# Sign inside-out and do not use --deep on the whole app: --deep re-signs the appex with the app's parameters, the
# sandbox entitlements are lost, and the system will not load the extension.
codesign --force --deep --sign - "$APP/Contents/Frameworks/Sparkle.framework" >/dev/null 2>&1
codesign --force --sign - --entitlements Extensions/FinderOpen/FinderOpen.entitlements "$APPEX" >/dev/null 2>&1
codesign --force --sign - "$APP" >/dev/null 2>&1

echo "built -> $APP ($VERSION, build $BUILD)"
