#!/bin/bash
# Capture a real tmux control-mode protocol stream and save it as a test fixture.
# Usage: echo '<tmux commands, one per line>' | scripts/capture-fixture.sh <fixture-name>
set -euo pipefail

NAME="${1:?usage: capture-fixture.sh <name>}"
TMUX_BIN="${MUX_TMUX_PATH:-$($SHELL -lc 'command -v tmux')}"
SOCK="imux-fixture-$$"
OUT="Tests/TmuxCoreTests/Fixtures/${NAME}.txt"

mkdir -p "$(dirname "$OUT")"
"$TMUX_BIN" -L "$SOCK" kill-server 2>/dev/null || true
"$TMUX_BIN" -L "$SOCK" new-session -d -s fixture -x 80 -y 24
sleep 0.3

# script -q /dev/null provides a PTY; tmux control mode refuses to start without one.
{
  sleep 0.6
  while IFS= read -r cmd; do
    echo "$cmd"
    sleep 0.4
  done
  echo 'kill-server'
  sleep 0.4
} | script -q /dev/null "$TMUX_BIN" -L "$SOCK" -CC attach-session -t fixture > "$OUT" 2>&1 || true

"$TMUX_BIN" -L "$SOCK" kill-server 2>/dev/null || true
rm -f "/private/tmp/tmux-$(id -u)/$SOCK" 2>/dev/null || true
echo "captured -> $OUT ($(wc -c < "$OUT") bytes)"
