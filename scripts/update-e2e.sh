#!/bin/bash
# End-to-end test of in-app updates (T1 / T2 / T5 of spec 2026-10-16-imux-in-app-update §8).
#
#   scripts/update-e2e.sh [--keep]
#
# Runs the real Sparkle flow: serve an appcast over local HTTP -> the old version checks in the background,
# downloads and verifies -> normal Quit -> Sparkle "install on quit" swaps the bundle for the new version -> the
# script launches the new version. Throughout, an isolated tmux socket (imux-e2e-*) and a modified bundle id
# (com.inventowise.imux.e2e) are used; the default server and the real iMux preferences are untouched.
#
#   T1 after restart the sessions / panes are still there, and the process running in the pane has the same pid
#   T2 exit goes through Quit: detach-on-destroy is restored, the marker is cleared, the command book was written to disk
#   T5 a tampered package (EdDSA mismatch), or a wrong public key in the app, is not installed
#
# Signing: both versions are currently ad-hoc signed; once a Developer ID exists, set SIGN_IDENTITY and rerun to
# cover the real-signing combinations.
# Only "install on quit" is exercised: "Install and Relaunch" needs a click on the Sparkle window button, which the
# script cannot do, so the script does the post-restart half itself.
set -euo pipefail
cd "$(dirname "$0")/.."

KEEP=0
[ "${1:-}" = "--keep" ] && KEEP=1

SIGN_IDENTITY="${SIGN_IDENTITY:--}"
BUNDLE_ID="com.inventowise.imux.e2e"
RUN_ID="$(date +%s)-$$"
WORK="$HOME/Library/Caches/imux-update-e2e/$RUN_ID"
SOCK="imux-e2e-$$"
PORT="${PORT:-$((20000 + $$ % 20000))}"
FEED_URL="http://127.0.0.1:$PORT/appcast.xml"
SPARKLE_BIN=".build/artifacts/sparkle/Sparkle/bin"
TMUX_BIN="$(command -v tmux)"
APP="$WORK/Applications/iMux.app"
COMMANDBOOK="$HOME/Library/Application Support/iMux/CommandBook-$SOCK.json"
PASS=0
FAIL=0
APP_PID=""
SERVER_PID=""

log() { echo "    $*"; }
check() {  # check <name> <command...>
  local name="$1"; shift
  if "$@"; then echo "  ✓ $name"; PASS=$((PASS + 1)); else echo "  ✗ $name"; FAIL=$((FAIL + 1)); fi
}
tm() { "$TMUX_BIN" -L "$SOCK" "$@"; }

cleanup() {
  [ -n "$APP_PID" ] && kill -0 "$APP_PID" 2>/dev/null && quit_app
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  tm kill-server 2>/dev/null || true
  rm -f "$COMMANDBOOK" "$COMMANDBOOK.lock"
  defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
  rm -rf "$HOME/Library/Caches/$BUNDLE_ID"
  if [ $KEEP = 0 ]; then rm -rf "$WORK"; else echo "kept: $WORK"; fi
}
trap cleanup EXIT

# ---------- Helpers ----------

# Normal Quit (NSRunningApplication.terminate = sends the Quit Apple event), then wait for the process to exit.
# No signals: cleanup hangs off applicationWillTerminate, and a signal would skip it (which is exactly what T2 verifies).
quit_app() {
  swift "$WORK/quit.swift" "$APP_PID" >/dev/null 2>&1 || true
  for _ in $(seq 30); do kill -0 "$APP_PID" 2>/dev/null || { APP_PID=""; return 0; }; sleep 0.5; done
  log "did not quit within 15 seconds (a window may have popped up); force-killed by pid, so T2 of this round is not trustworthy"
  kill "$APP_PID" 2>/dev/null || true
  APP_PID=""
  return 1
}

launch_app() {
  MUX_SOCKET="$SOCK" IMUX_UPDATE_E2E=1 MUX_TMUX_PATH="$TMUX_BIN" \
    "$APP/Contents/MacOS/iMux" >>"$WORK/app.log" 2>&1 &
  APP_PID=$!
  # Wait for the control connection to attach (a control-mode client shows up in list-clients).
  for _ in $(seq 60); do
    tm list-clients -F '#{client_control_mode}' 2>/dev/null | grep -q 1 && return 0
    sleep 0.5
  done
  return 1
}

bundle_build() { /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$1/Contents/Info.plist"; }

# Derive a version from base: change the bundle id, version numbers and feed, enable automatic checks and downloads; optionally swap the public key.
make_version() {  # make_version <target.app> <short version> <build> [public key]
  local dst="$1" short="$2" build="$3" key="${4:-}"
  rm -rf "$dst"; mkdir -p "$(dirname "$dst")"
  ditto "$WORK/base/iMux.app" "$dst"
  local pb=/usr/libexec/PlistBuddy plist="$dst/Contents/Info.plist"
  $pb -c "Set :CFBundleIdentifier $BUNDLE_ID" "$plist"
  $pb -c "Set :CFBundleShortVersionString $short" "$plist"
  $pb -c "Set :CFBundleVersion $build" "$plist"
  $pb -c "Set :SUFeedURL $FEED_URL" "$plist"
  $pb -c "Add :SUEnableAutomaticChecks bool true" "$plist"
  $pb -c "Add :SUScheduledCheckInterval integer 3600" "$plist"
  [ -n "$key" ] && $pb -c "Set :SUPublicEDKey $key" "$plist"
  # ad-hoc does not enable the hardened runtime (library validation requires the same Team ID; see the signing section of release.sh).
  local runtime=(); [ "$SIGN_IDENTITY" != "-" ] && runtime=(--options runtime --timestamp)
  codesign --force --deep ${runtime[@]+"${runtime[@]}"} --sign "$SIGN_IDENTITY" "$dst" >/dev/null 2>&1
}

# Put one version into the feed directory and regenerate the appcast (a clean feed per scenario).
publish() {  # publish <.app>
  rm -rf "$WORK/feed"; mkdir -p "$WORK/feed"
  local build; build="$(bundle_build "$1")"
  ditto -c -k --sequesterRsrc --keepParent "$1" "$WORK/feed/iMux-$build.zip"
  "$SPARKLE_BIN/generate_appcast" --account imux --download-url-prefix "http://127.0.0.1:$PORT/" \
    "$WORK/feed" >/dev/null
}

# Install the old version, clear the previous scenario's Sparkle state, and set "last check" far in the past so the background check runs right after launch.
install_old() {  # install_old <.app>
  rm -rf "$APP"; mkdir -p "$(dirname "$APP")"; ditto "$1" "$APP"
  defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
  rm -rf "$HOME/Library/Caches/$BUNDLE_ID"
  defaults write "$BUNDLE_ID" SULastCheckTime -date "2020-01-01 00:00:00 +0000"
  : >"$WORK/http.log"
}

wait_for_download() {  # wait for a GET of the zip to appear in the HTTP log
  for _ in $(seq 180); do grep -q 'GET /iMux-.*\.zip' "$WORK/http.log" && return 0; sleep 0.5; done
  return 1
}

# Sparkle's own log contains "EdDSA signature does not match": T5 was not installed because validation rejected it,
# not by coincidence such as an unfinished download.
# Use the full path: zsh's builtin `log` shadows /usr/bin/log.
sparkle_rejected_since() {  # sparkle_rejected_since <"YYYY-mm-dd HH:MM:SS">
  /usr/bin/log show --start "$1" --style compact \
    --predicate 'subsystem == "org.sparkle-project.Sparkle" AND eventMessage CONTAINS "EdDSA signature does not match"' \
    2>/dev/null | grep -q "EdDSA signature does not match"
}

wait_for_build() {  # wait_for_build <expected build> <seconds>
  for _ in $(seq $(($2 * 2))); do [ "$(bundle_build "$APP")" = "$1" ] && return 0; sleep 0.5; done
  return 1
}

# ---------- Setup ----------
echo "==> Setup (${WORK}, socket ${SOCK}, port ${PORT}, signing ${SIGN_IDENTITY})"
mkdir -p "$WORK"
cat >"$WORK/quit.swift" <<'EOF'
import AppKit
if let pid = pid_t(CommandLine.arguments[1]) { _ = NSRunningApplication(processIdentifier: pid)?.terminate() }
EOF
[ -x "$SPARKLE_BIN/generate_keys" ] || swift package resolve >/dev/null
"$SPARKLE_BIN/generate_keys" --account imux -p >/dev/null || { echo "the keychain has no EdDSA private key for account imux"; exit 2; }
[ -s assets/update/SUPublicEDKey ] || { echo "missing assets/update/SUPublicEDKey"; exit 2; }
APP="$WORK/base/iMux.app" ./scripts/make-app.sh release >/dev/null
APP="$WORK/Applications/iMux.app"

# The HTTP server has its own 15-minute limit: even if the script is killed midway, no orphan keeps running forever.
python3 - "$WORK" "$PORT" >"$WORK/http.log" 2>&1 <<'EOF' &
import functools, http.server, sys, time
root, port = sys.argv[1], int(sys.argv[2])
class H(http.server.SimpleHTTPRequestHandler):
    def log_message(self, fmt, *a): print(fmt % a, flush=True)
srv = http.server.HTTPServer(("127.0.0.1", port), functools.partial(H, directory=root + "/feed"))
srv.timeout = 1
deadline = time.time() + 900
while time.time() < deadline: srv.handle_request()
EOF
SERVER_PID=$!

tm new-session -d -s e2e -x 120 -y 40
tm split-window -t e2e
PANES_BEFORE="$(tm list-panes -a -F '#{pane_id}' | sort | tr '\n' ' ')"
SLEEP_PANE="$(tm list-panes -t e2e -F '#{pane_id}' | tail -1)"
tm send-keys -t "$SLEEP_PANE" 'sleep 900' Enter
sleep 1
SLEEP_PID="$(pgrep -P "$(tm display -p -t "$SLEEP_PANE" '#{pane_pid}')" sleep || true)"
[ -n "$SLEEP_PID" ] || { echo "the sleep in the pane did not start"; exit 2; }

make_version "$WORK/v1/iMux.app" 0.9.0 9000
make_version "$WORK/v2/iMux.app" 0.9.1 9001

# ---------- Scenario 1: normal update (T1, T2) ----------
echo "==> Scenario 1: 0.9.0 -> 0.9.1, install on quit"
publish "$WORK/v2/iMux.app"
install_old "$WORK/v1/iMux.app"
LAUNCHED_AT="$(date +%s)"
check "old version launched and connected to the isolated server" launch_app
check "detach-on-destroy was set to off by iMux (marker present)" \
  test "$(tm show -gv detach-on-destroy)/$(tm show -gqv @imux_detach_on_destroy)" = "off/on"
check "background check downloaded the new version" wait_for_download
sleep 10   # from download complete to unpacked and verified
check "exited via normal Quit" quit_app
check "T2 after exit detach-on-destroy is back to on and the marker is cleared" \
  test "$(tm show -gv detach-on-destroy)/$(tm show -gqv @imux_detach_on_destroy)" = "on/"
check "T2 command book was written to disk on exit" \
  test -f "$COMMANDBOOK" -a "$(stat -f %m "$COMMANDBOOK" 2>/dev/null || echo 0)" -ge "$LAUNCHED_AT"
check "install on quit: bundle replaced with build 9001" wait_for_build 9001 60
check "new version launched and connected to the same server" launch_app
check "T1 no pane is missing" test "$(tm list-panes -a -F '#{pane_id}' | sort | tr '\n' ' ')" = "$PANES_BEFORE"
check "T1 the sleep in the pane is still the same process (pid ${SLEEP_PID})" kill -0 "$SLEEP_PID"
check "T1 it is still the foreground of that pane" \
  test "$(tm display -p -t "$SLEEP_PANE" '#{pane_current_command}')" = "sleep"
quit_app || true

# ---------- Scenario 2: tampered package (T5a) ----------
echo "==> Scenario 2: the zip in the feed was tampered with (EdDSA signature mismatch)"
make_version "$WORK/v3/iMux.app" 0.9.2 9002
publish "$WORK/v3/iMux.app"
printf 'tampered' >>"$WORK/feed/iMux-9002.zip"
SCENE_START="$(date '+%Y-%m-%d %H:%M:%S')"
install_old "$WORK/v2/iMux.app"
check "0.9.1 launched" launch_app
check "checked and downloaded the tampered package" wait_for_download
sleep 10
quit_app || true
sleep 15
check "T5 not installed (still build 9001)" test "$(bundle_build "$APP")" = "9001"
check "T5 Sparkle log: EdDSA signature mismatch" sparkle_rejected_since "$SCENE_START"

# ---------- Scenario 3: wrong public key in the app (T5b) ----------
# Sparkle's key-rotation fallback: when the package does not match the old version's public key, it verifies with
# the public key shipped in the new version, then requires the code signatures of old and new to be from the same
# developer; ad-hoc has no Team ID and cannot prove it, so the install is refused; the same Developer ID is let
# through (measured 2026-10-16 with each kind of signing; the Sparkle log shows first "EdDSA signature does not
# match" and then "OK: EdDSA signature is correct").
# So under real signing this scenario should install: to impersonate an update one would also need our Developer ID certificate.
echo "==> Scenario 3: the public key in the old version is not paired with the signing private key"
publish "$WORK/v3/iMux.app"
WRONG_KEY="$(head -c 32 /dev/urandom | base64)"
make_version "$WORK/v2-wrongkey/iMux.app" 0.9.1 9001 "$WRONG_KEY"
install_old "$WORK/v2-wrongkey/iMux.app"
SCENE_START="$(date '+%Y-%m-%d %H:%M:%S')"
check "0.9.1 (wrong public key) launched" launch_app
check "checked and downloaded the new version" wait_for_download
sleep 10
quit_app || true
if [ "$SIGN_IDENTITY" = "-" ]; then
  sleep 15
  check "T5 not installed (ad-hoc cannot prove the same developer; still build 9001)" test "$(bundle_build "$APP")" = "9001"
else
  check "key-rotation fallback: same Developer ID, installs as usual (build 9002)" wait_for_build 9002 60
fi
check "T5 Sparkle log: old public key failed verification" sparkle_rejected_since "$SCENE_START"

echo
echo "Result: $PASS passed, $FAIL failed (logs: $WORK/app.log, $WORK/http.log; --keep to retain)"
[ $FAIL = 0 ]
