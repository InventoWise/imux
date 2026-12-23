#!/usr/bin/env bash
# Automatic benchmark on macOS: isolated socket, `zsh -f`, and this round's server is killed whether it passes or fails.
# A window opens for about a minute. Results go to bench-results/mac-<time>.json, the diagnostic log to the .log next to it.
# Usage: ./bench-mac.sh [rounds]
set -uo pipefail
cd "$(dirname "$0")"
rounds="${1:-1}"
bunx tauri build --no-bundle >/dev/null 2>&1 || { echo "build failed: bunx tauri build --no-bundle" >&2; exit 2; }
mkdir -p bench-results
tmux_bin="$(command -v tmux || echo /opt/homebrew/bin/tmux)"
for i in $(seq 1 "$rounds"); do
  stamp="$(date +%Y%m%d-%H%M%S)"
  out="bench-results/mac-$stamp.json"
  socket="imux-tauri-bench-$$-$i"
  load="$(uptime | sed 's/.*averages: //')"
  # Built-in time limit, so a hang leaves no orphan behind.
  IMUX_SPIKE_AUTOBENCH=1 IMUX_SPIKE_KILL_ON_EXIT=1 IMUX_SPIKE_SOCKET="$socket" IMUX_SPIKE_OUT="$out" \
    perl -e 'alarm 240; exec @ARGV' ./src-tauri/target/release/imux-spike >/dev/null 2>"bench-results/mac-$stamp.log"
  code=$?
  "$tmux_bin" -L "$socket" kill-server 2>/dev/null
  if [[ -f "$out" ]]; then
    echo "round ${i} (load ${load}) exit code ${code} -> $out"
  else
    echo "round ${i} (load ${load}) exit code ${code}, no result; log: bench-results/mac-$stamp.log" >&2
    tail -5 "bench-results/mac-$stamp.log" >&2
  fi
done
pgrep -fl 'tmux -L imux-tauri-' >&2 && echo "warning: the imux-tauri servers above are still running" >&2
exit 0
