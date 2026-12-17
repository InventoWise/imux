#!/usr/bin/env bash
# Capture real process-table fixtures for CommandBookTests (CLAUDE.md: fixtures must be captured for real, never
# hand-written).
#
# Every scenario is built in an isolated environment. The tmux scenarios run in a `-L imux-capture-*` server with
# ZDOTDIR pointing at an empty temp directory: your dotfiles are not read and ~/.zsh_history is not written. The
# "external terminal" scenario uses expect to start a `zsh -f -i` on a pseudo-terminal, outside tmux. Verified
# (2026-09-17): expect can build this scenario even without a TTY: the inner zsh state is SNs and the command state
# is SN+, both attached to the same ttys. The key is to drain the pty output before sending the command and keep
# reading until eof afterwards; with only a blind sleep the command never gets executed. So this script does not
# need a real terminal and an agent can run it directly. Every wait has a time limit; cleanup always runs on exit
# (including Ctrl-C).
#
# The interpreter scenario must use a third-party interpreter, node, not #!/bin/sh: on macOS 26 the environment of
# Apple-shipped binaries (/bin/zsh, /bin/bash, /bin/sh, tail, sleep, ...) is invisible to other processes;
# KERN_PROCARGS2 returns only argv. Measured 2026-09-18: zsh invisible 31/31, node visible 46/46 (consistent with
# ps -Eww). With a /bin/sh script PATH is nil and restoration can only fall back to the plain argv; only node
# exposes the process's own PATH, matching the real-world case `node .../pnpm dev`.
set -euo pipefail
command -v node >/dev/null || { echo "node is required (interpreter scenario)" >&2; exit 1; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Tests/CommandBookTests/Fixtures/procs-scenarios.json"
TMUX_BIN="${MUX_TMUX_PATH:-$(command -v tmux)}"
MAIN="imux-capture-$$"
OTHER="imux-capture-other-$$"
WORK="$(mktemp -d /tmp/imux-capture.XXXXXX)"
EXPECT_PID=""

cleanup() {
  if [ -n "$EXPECT_PID" ]; then kill "$EXPECT_PID" 2>/dev/null || true; fi
  "$TMUX_BIN" -L "$MAIN" kill-server 2>/dev/null || true
  "$TMUX_BIN" -L "$OTHER" kill-server 2>/dev/null || true
  rm -f "/private/tmp/tmux-$(id -u)/$MAIN" "/private/tmp/tmux-$(id -u)/$OTHER"
  rm -rf "$WORK"
}
trap cleanup EXIT

(cd "$ROOT" && swift build --product imux-spike >/dev/null)
SPIKE="$ROOT/.build/debug/imux-spike"

mkdir -p "$WORK/zdot" "$WORK/bin"
printf '#!/bin/bash\ntail -f /dev/null &\ntail -f /dev/null &\nwait\n' > "$WORK/run-all.sh"
# node stays alive because spawn keeps the child handle; it still contributes 1 tail (all_tails_up total is 10).
printf '%s\n' '#!/usr/bin/env node' \
  "require('child_process').spawn('tail', ['-f', '/dev/null'], { stdio: 'inherit' })" \
  > "$WORK/bin/tool"
chmod +x "$WORK/run-all.sh" "$WORK/bin/tool"

tmx() { local sock="$1"; shift; ZDOTDIR="$WORK/zdot" "$TMUX_BIN" -L "$sock" -f /dev/null "$@"; }
send() { tmx "$1" send-keys -t "cap:$2" "$3" Enter; }
pane_pid() { tmx "$1" display-message -p -t "cap:$2" '#{pane_pid}'; }
server_pid() { ps -o ppid= -p "$(pane_pid "$1" "$2")" | tr -d ' '; }
wait_for() {  # $1 is the description, the remaining arguments are the condition command; waits at most 10 seconds
  local what="$1"; shift
  for _ in $(seq 1 100); do if "$@"; then return 0; fi; sleep 0.1; done
  echo "not satisfied within 10 seconds: $what" >&2; exit 1
}
has_child() { pgrep -P "$1" >/dev/null; }
# 10 expected in total: 1 each for plain, pipeline, subshell, zsh-c, nested, interpreter; 2 for script;
# 1 for other-server; 1 for outside.
all_tails_up() { [ "$(pgrep -f '^tail -f /dev/null$' | wc -l | tr -d ' ')" -ge 10 ]; }

WINDOWS=(plain pipeline subshell script zsh-c nested interpreter)
tmx "$MAIN" new-session -d -s cap -n plain -x 120 -y 40
for w in "${WINDOWS[@]:1}"; do tmx "$MAIN" new-window -t cap -n "$w"; done
tmx "$OTHER" new-session -d -s cap -n other -x 120 -y 40

send "$MAIN" plain       'tail -f /dev/null'
send "$MAIN" pipeline    'tail -f /dev/null | cat'
send "$MAIN" subshell    '(cd /tmp && tail -f /dev/null)'
send "$MAIN" script      "cd '$WORK' && ./run-all.sh"
send "$MAIN" zsh-c       "zsh -c 'tail -f /dev/null; true'"
send "$MAIN" nested      'zsh -f -i'
send "$MAIN" interpreter "PATH='$WORK/bin':\$PATH; tool serve"
send "$OTHER" other      'tail -f /dev/null'
wait_for "the inner shell of nested" has_child "$(pane_pid "$MAIN" nested)"
send "$MAIN" nested 'tail -f /dev/null'

expect -c 'log_user 0; spawn -noecho /bin/zsh -f -i; expect -timeout 3 -re {.+}; send "tail -f /dev/null\r"; expect -timeout 120 eof' \
  >/dev/null 2>&1 </dev/null &
EXPECT_PID=$!

wait_for "all scenarios in place" all_tails_up
sleep 1   # wait for later-starting members (pipeline, subshell, ...) to come up

args=(--root "$(server_pid "$MAIN" plain)" --root "$(server_pid "$OTHER" other)" --root "$EXPECT_PID")
for w in "${WINDOWS[@]}"; do
  p="$(pane_pid "$MAIN" "$w")"
  args+=(--label "$p=$w" --connected-pane "$p")
done
args+=(--label "$(pane_pid "$OTHER" other)=other-server")
args+=(--label "$(pgrep -P "$EXPECT_PID" | head -1)=outside")
mkdir -p "$(dirname "$OUT")"
"$SPIKE" capture-procs "${args[@]}" --out "$OUT"
# Public anonymization: drop PATH entries that only reveal "what is installed" (plugin cache, local agent session directories); see the script header.
perl -i -p "$ROOT/scripts/lib/trim-proc-path.pl" "$OUT"

# Redaction gate: if any home directory, username or secret shape remains, delete the output and fail.
if grep -qF "$HOME" "$OUT" || grep -qw "$(id -un)" "$OUT"; then
  echo "redaction failed: the fixture still contains the home directory or username" >&2; rm -f "$OUT"; exit 1
fi
hits=$(PATTERNS="$(cat "$ROOT/scripts/lib/secret-patterns.txt")" perl -ne '
  BEGIN { @p = split /\n/, $ENV{PATTERNS}; }
  for my $x (@p) { if (/$x/) { print "$.\n"; last } }' "$OUT")
if [ -n "$hits" ]; then echo "suspected secret, line numbers: $hits" >&2; rm -f "$OUT"; exit 1; fi
echo "fixture written to $OUT"
