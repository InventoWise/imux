#!/bin/bash
# Three-tier gate (spec 2026-10-24-imux-gate-tiers-design):
# the changed files decide how many tests run: touching a core module runs everything, touching a feature area runs
# that area's end-to-end tests, UI / pure-logic changes run the quick tier (build + all unit tests), and
# changes to docs or prototypes (spikes/) only are skipped.
#
#   scripts/gate.sh [--level=auto|skip|quick|main|full] [--base=<ref>] [--dry-run]
#
#   --level   Default auto: pick the tier from changes between <base> and the working tree (including uncommitted
#             and untracked files); if given, run exactly that tier.
#   --base    Default origin/main. release.sh passes the previous tag when releasing.
#   --dry-run Only print the change classification, the chosen tier and the command to run.
#
# Exit codes: 0 pass; 1 code is red (build or tests failed); 2 environment problem (the code was never judged:
# no swift / tmux, base does not exist).
# On success, writes .gate-logs/last-success.txt (commit, tier, time); logs go to .gate-logs/<timestamp>/.
set -uo pipefail
cd "$(dirname "$0")/.."

LEVEL=auto
BASE=origin/main
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --level=*) LEVEL="${arg#--level=}" ;;
    --base=*) BASE="${arg#--base=}" ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
case "$LEVEL" in auto|skip|quick|main|full) ;; *) echo "--level must be one of auto|skip|quick|main|full" >&2; exit 2 ;; esac

# ---------- Classification rules ----------
# Core: a change may affect every feature (connection, pipeline, episode, model, rendering, keyboard input, test
# infrastructure, dependencies).
CORE_IMUXUI=" IMuxSession.swift IMuxSession+Episode.swift IMuxSession+Panes.swift IMuxSession+Sessions.swift
  IMuxSession+Windows.swift AppModel.swift AppModel+Navigation.swift CommandPipeline.swift
  PaneGroupController.swift PaneController.swift TmuxBootstrap.swift BootstrapSession.swift
  DetachOnDestroy.swift WindowPinning.swift PaneStatusSubscription.swift IMuxTerminalView.swift
  TerminalViewCoordinator.swift SpecialKeyInterceptor.swift "
# Feature files guarded by real-tmux end-to-end tests -> main tier, which runs only that area's end-to-end tests
# (area names match GateArea).
AREA_SESSION=" IMuxSession+MainArea.swift WindowActivity.swift SessionHealth.swift IMuxSession+ErrorLines.swift TerminalFocus.swift
  PaneShortcut.swift WindowAutosizer.swift WindowSizing.swift "
AREA_COMMANDBOOK=" CommandBookCoordinator.swift CommandBookCoordinator+AutoBackup.swift
  CommandBookCoordinator+AutoRestore.swift CommandBookCoordinator+Commands.swift
  CommandBookCoordinator+Organize.swift CommandBookStore.swift CommandObserver.swift IMuxSession+Launch.swift
  LaunchSheetModel.swift MemoryReclaim.swift PaneMemory.swift PaneProcesses.swift PaneProcessWatcher.swift
  PaneControl.swift "
AREA_SHELL=" ShellIntegration.swift ShellHookReloader.swift SessionHistory.swift RawEchoHint.swift "
AREA_TMUXSETUP=" TmuxUpgrade.swift TmuxVersionMismatch.swift IMuxSession+VersionMismatch.swift TmuxInstall.swift
  TmuxSetup.swift "

rank() { case "$1" in skip) echo 0 ;; quick) echo 1 ;; main) echo 2 ;; full) echo 3 ;; esac; }
in_list() { case "$2" in *" $1 "*) return 0 ;; esac; [[ "$2" == *[[:space:]]"$1"[[:space:]]* ]]; }

# One file -> "tier area" (area may be empty).
classify() {
  local f="$1" base
  base="$(basename "$f")"
  case "$f" in
    docs/shell-integration.md) echo "quick"; return ;;   # the hook body is verbatim identical to it, checked by unit tests
    docs/*|*.md|LICENSE|.gitignore|assets/*) echo "skip"; return ;;
    spikes/*) echo "skip"; return ;;   # prototypes outside the Swift package; nothing here builds or tests them
    Package.swift|Package.resolved|scripts/gate.sh) echo "full"; return ;;
    Sources/TmuxCore/*|Sources/TmuxRender/*|Sources/TmuxTestSupport/*|Sources/TestShellIsolation/*|Sources/IMuxApp/*)
      echo "full"; return ;;
    Tests/TmuxIntegrationTests/*|Tests/IMuxUITests/GateArea.swift) echo "full"; return ;;
    Sources/CommandBook/*) echo "main commandBook"; return ;;
    Sources/IMuxUI/*)
      if in_list "$base" "$CORE_IMUXUI"; then echo "full"
      elif in_list "$base" "$AREA_SESSION"; then echo "main session"
      elif in_list "$base" "$AREA_COMMANDBOOK"; then echo "main commandBook"
      elif in_list "$base" "$AREA_SHELL"; then echo "main shell"
      elif in_list "$base" "$AREA_TMUXSETUP"; then echo "main tmuxSetup"
      else echo "quick"; fi
      return ;;
    Tests/IMuxUITests/*.swift)
      # An end-to-end suite changed: run the areas it is tagged with; a pure unit-test file is covered by the quick tier.
      local areas
      areas="$(grep -oE '\.tmux\(\.[a-zA-Z]+\)' "$f" 2>/dev/null | sed -E 's/.*\(\.([a-zA-Z]+)\)/\1/' | sort -u | tr '\n' ' ')"
      if [ -n "$areas" ]; then echo "main $areas"; else echo "quick"; fi
      return ;;
  esac
  echo "quick"   # everything else: PortForensics, Updater, UI, unit tests, scripts; build + unit tests suffice
}

# ---------- Pick the tier ----------
AREAS=""
if [ "$LEVEL" = auto ]; then
  git rev-parse -q --verify "$BASE^{commit}" >/dev/null || { echo "base does not exist: $BASE" >&2; exit 2; }
  # --no-renames: a file moved out of Sources/ must be classified by its old path too, not only by the new one.
  CHANGED="$( { git diff --no-renames --name-only "$BASE" --; git ls-files --others --exclude-standard; } | sort -u)"
  LEVEL=skip
  echo "Changes (relative to ${BASE}):"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    read -r level areas <<<"$(classify "$f")"
    printf '  %-5s %-22s %s\n' "$level" "${areas:-}" "$f"
    [ "$(rank "$level")" -gt "$(rank "$LEVEL")" ] && LEVEL="$level"
    for a in $areas; do in_list "$a" " $AREAS " || AREAS="$AREAS $a"; done
  done <<<"$CHANGED"
  [ -n "$CHANGED" ] || echo "  (no changes)"
fi
AREAS="$(echo $AREAS | tr ' ' ',')"
[ "$LEVEL" = main ] && [ -z "$AREAS" ] && AREAS="session,commandBook,shell,tmuxSetup"   # manual --level=main: all areas

STAMP="$(TZ=America/New_York date +%Y%m%d-%H%M%S)"
LOGS=".gate-logs/$STAMP"
SKIP_INTEGRATION="^TmuxIntegrationTests\\."
case "$LEVEL" in
  skip)  DESC="skip: docs or prototypes only"; CMD="" ;;
  quick) DESC="quick: build + all unit tests (no tmux)"
         CMD="MUX_GATE_AREAS= MUX_TMUX_PATH=$PWD/.gate-logs/bin/tmux swift test --skip-build --skip '$SKIP_INTEGRATION'" ;;
  main)  DESC="main: build + unit tests + end-to-end tests for areas [$AREAS]"
         CMD="MUX_GATE_AREAS=$AREAS swift test --skip-build --no-parallel --skip '$SKIP_INTEGRATION'" ;;
  full)  DESC="full: all tests, serial (soak tests need MUX_SOAK=1, run separately)"
         CMD="swift test --skip-build --no-parallel" ;;
esac
echo "Tier: $DESC"
[ -n "$CMD" ] && echo "Command: swift build --build-tests && $CMD"
[ $DRY_RUN = 1 ] && exit 0

finish_ok() {
  mkdir -p .gate-logs
  echo "$(git rev-parse HEAD) $LEVEL $(TZ=America/New_York date '+%m-%d %H:%M ET')$( [ -n "$(git status --porcelain)" ] && echo ' dirty')" \
    > .gate-logs/last-success.txt
  echo "Passed (${LEVEL})."
  exit 0
}
[ "$LEVEL" = skip ] && finish_ok

command -v swift >/dev/null || { echo "swift not found" >&2; exit 2; }
if [ "$LEVEL" != quick ]; then
  [ -n "${MUX_TMUX_PATH:-}" ] || command -v tmux >/dev/null || [ -x /opt/homebrew/bin/tmux ] || [ -x /usr/local/bin/tmux ] \
    || { echo "tmux not found (the end-to-end tests need it)" >&2; exit 2; }
fi
mkdir -p "$LOGS" .gate-logs/bin
# tmux stand-in for the quick tier: an end-to-end suite missing its `.tmux(area)` tag fails as soon as it starts tmux.
# Only `-V` is let through (reading the version does not start a server; DiscoveryTests needs it).
REAL_TMUX="$(command -v tmux || true)"
for candidate in /opt/homebrew/bin/tmux /usr/local/bin/tmux; do
  [ -n "$REAL_TMUX" ] || { [ -x "$candidate" ] && REAL_TMUX="$candidate"; }
done
cat > .gate-logs/bin/tmux <<STUB
#!/bin/sh
if [ "\$1" = "-V" ] && [ -n "$REAL_TMUX" ]; then exec "$REAL_TMUX" -V; fi
echo "the quick tier does not start tmux: tag this suite with .tmux(<area>) (Tests/IMuxUITests/GateArea.swift)" >&2
exit 97
STUB
chmod +x .gate-logs/bin/tmux

echo "Building (log $LOGS/build.log)..."
swift build --build-tests > "$LOGS/build.log" 2>&1 || { tail -20 "$LOGS/build.log"; echo "build failed" >&2; exit 1; }
echo "Testing (log $LOGS/test.log)..."
START=$(date +%s)
eval "$CMD" > "$LOGS/test.log" 2>&1
STATUS=$?
grep -a -E "Test run with|✘" "$LOGS/test.log" | tail -15
echo "Took $(( $(date +%s) - START )) s"
[ $STATUS = 0 ] || { echo "tests failed (${LEVEL}), see $LOGS/test.log" >&2; exit 1; }
finish_ok
