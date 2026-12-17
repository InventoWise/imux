#!/bin/bash
# Build and launch iMux.app: scripts/run-app.sh [debug|release]
# An existing instance is quit normally before opening the new one: when a process with the same bundle is
# running, `open` just brings the old process to the front and the newly built binary is never executed.
# Exit goes through Quit rather than SIGTERM: unpinning and restoring detach-on-destroy hang off
# applicationWillTerminate, and a signal ends the process without running that cleanup.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BUNDLE_ID="com.inventowise.imux"
APP=".build/iMux.app"
QUIT_TIMEOUT_SECONDS=10

./scripts/make-app.sh "$CONFIG"

if pgrep -x iMux >/dev/null; then
  echo "quitting running iMux..."
  # With a dialog/sheet open the app refuses Quit (-128 user canceled); do not force-kill, since there may be uncommitted input.
  if ! osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null; then
    echo "error: iMux refused to quit (usually a dialog is still open). Close the dialog or Quit manually, then rerun." >&2
    exit 1
  fi
  for _ in $(seq "$QUIT_TIMEOUT_SECONDS"); do
    pgrep -x iMux >/dev/null || break
    sleep 1
  done
  if pgrep -x iMux >/dev/null; then
    echo "error: iMux did not quit within ${QUIT_TIMEOUT_SECONDS}s (pid: $(pgrep -x iMux | tr '\n' ' '))." >&2
    echo "       Quit manually, then rerun." >&2
    exit 1
  fi
fi

open "$APP"
echo "launched -> $APP"
