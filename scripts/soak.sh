#!/bin/bash
# Full gate 4: sustained output, sampling RSS and CPU of the imux-spike process.
# Usage: scripts/soak.sh [minutes]
set -euo pipefail

MINUTES="${1:-30}"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="docs/soak-${STAMP}.csv"

swift build -c release
./.build/release/imux-spike soak --minutes "$MINUTES" &
SPIKE_PID=$!
# On exit (including Ctrl-C), SIGTERM makes spike end its sleep early and clean up after itself; wait lets it
# finish, so when the script returns none of soak's server, socket files or temp directories remain.
trap 'kill "$SPIKE_PID" 2>/dev/null || true; wait "$SPIKE_PID" 2>/dev/null || true' EXIT

mkdir -p docs
echo "elapsed_s,rss_mb,cpu_pct" > "$OUT"
START=$(date +%s)
END=$((START + MINUTES * 60))

while [ "$(date +%s)" -lt "$END" ]; do
  if ! kill -0 "$SPIKE_PID" 2>/dev/null; then
    echo "spike process exited early: this alone is a No-Go" >&2
    exit 1
  fi
  ELAPSED=$(( $(date +%s) - START ))
  read -r RSS CPU <<< "$(ps -o rss=,%cpu= -p "$SPIKE_PID" | awk '{print $1, $2}')"
  echo "${ELAPSED},$(echo "scale=1; ${RSS}/1024" | bc),${CPU}" >> "$OUT"
  sleep 10
done

echo "soak complete -> $OUT"
awk -F, 'NR>1 {if(NR==2) first=$2; last=$2; if($2>max) max=$2}
         END {printf "first sample %.1f MB, last sample %.1f MB, peak %.1f MB, growth %.1f MB\n",
                     first, last, max, last-first}' "$OUT"
