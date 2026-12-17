#!/usr/bin/env bash
# Capture verbatim output from a real machine as fixtures. No hand-written fakes: parser correctness can only be
# defined against the real format.
#
# Safety net: step 6, `ps -axo ...command=`, grabs the full command line of every process on the machine verbatim.
# Any software that habitually puts tokens/keys in launch arguments (Dropbox / Slack / Zoom / VPN clients ...)
# may write a new real secret into a fixture the next time it is recaptured. So after capture, the script runs
# automatic redaction plus a mandatory scan gate over **all** .txt files under Fixtures/: only the matched secret
# value itself is replaced (placeholder REDACTED-SECRET), never the whole line; the pid/ppid/user/command column
# structure must stay intact, otherwise ProcessTree.parse would no longer see the real format. If the scan still
# hits after redaction, abort; nothing with a secret may be left on disk.
set -uo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)/Tests/PortForensicsTests/Fixtures"

# ---------------------------------------------------------------------------
# Secret-shape regex library: scan and redact share one copy so the two definitions cannot drift.
# One pattern per line, fed to Perl (Perl regexes support lookbehind; POSIX ERE/grep -E do not, so scanning and
# redaction both go through Perl instead of grep -E, guaranteeing both see the same rule set).
# ---------------------------------------------------------------------------
# Both capture scripts share one regex library so their definitions cannot drift (it used to live here; its content
# is unchanged after being split out).
SECRET_PATTERNS_TEXT="$(cat "$(dirname "$0")/lib/secret-patterns.txt")"

# PEM private-key blocks are handled separately: they span multiple lines, and the BEGIN/END marker lines are kept; only the body is replaced.
PEM_BEGIN_PATTERN='-----BEGIN[A-Z ]*PRIVATE KEY-----'
PEM_END_PATTERN='-----END[A-Z ]*PRIVATE KEY-----'

# redact_file FILE
# Redact a single file in place: only matched secret fragments are replaced, with the fixed placeholder
# REDACTED-SECRET. Whole lines are never deleted and no other characters touched; the column structure
# (pid / ppid / user / command, ...) stays intact.
redact_file() {
  local file="$1"
  SECRET_PATTERNS_TEXT="$SECRET_PATTERNS_TEXT" perl -i -pe '
    BEGIN { @pats = split /\n/, $ENV{SECRET_PATTERNS_TEXT}; }
    for my $p (@pats) { s/$p/REDACTED-SECRET/g; }
  ' "$file"
  PEM_BEGIN_PATTERN="$PEM_BEGIN_PATTERN" PEM_END_PATTERN="$PEM_END_PATTERN" \
    perl -0777 -i -pe '
      my $b = $ENV{PEM_BEGIN_PATTERN};
      my $e = $ENV{PEM_END_PATTERN};
      s/($b\n).*?(\n$e)/$1REDACTED-SECRET$2/gs;
    ' "$file"
}

# redact_dir DIR
# Redact every .txt file in the directory, not just ps-tree.txt, so nobody has to remember to add a case when
# capture steps are added later.
redact_dir() {
  local dir="$1"
  local f
  for f in "$dir"/*.txt; do
    [ -f "$f" ] || continue
    redact_file "$f"
  done
}

# scan_file FILE
# Scan a single file. Matching line numbers (deduplicated, sorted) are printed to stdout, never the content.
# Returns 0 = clean (no hits), 1 = hits.
scan_file() {
  local file="$1"
  local hits
  hits=$(SECRET_PATTERNS_TEXT="$SECRET_PATTERNS_TEXT" \
         PEM_BEGIN_PATTERN="$PEM_BEGIN_PATTERN" \
         perl -ne '
    BEGIN {
      @pats = split /\n/, $ENV{SECRET_PATTERNS_TEXT};
      push @pats, $ENV{PEM_BEGIN_PATTERN};
    }
    for my $p (@pats) {
      if (/$p/) { print "$.\n"; last }
    }
  ' "$file")
  if [ -n "$hits" ]; then
    printf '%s\n' "$hits"
    return 1
  fi
  return 0
}

# scan_dir DIR
# Scan all .txt files in the directory. For any file with hits, print "file name + line numbers" (no content) to
# stderr. Returns 0 = all clean, 1 = at least one hit.
scan_dir() {
  local dir="$1"
  local f hits rc=0
  for f in "$dir"/*.txt; do
    [ -f "$f" ] || continue
    if ! hits=$(scan_file "$f"); then
      echo "[redaction scan] hit: $f lines: $(printf '%s' "$hits" | tr '\n' ' ')" >&2
      rc=1
    fi
  done
  return "$rc"
}

# self_test
# Repeatable self-check: build a few sample lines with fake secrets (mimicking the ps -axo column structure), run
# them through redact_file, and assert:
#   1) scan_dir must really hit before redaction (proves the test is not a no-op)
#   2) the secret strings are gone and the REDACTED-SECRET placeholder appears
#   3) the pid / ppid / user columns of each line, and the other non-secret fragments of the command line, are intact
#   4) scan_dir reports clean after redaction
self_test() {
  # Note: scan_dir scans every *.txt in the directory. Below we must both keep a "before redaction" copy for
  # line-by-line comparison and use scan_dir to verify "no hits remain after redaction". If the before copy lived
  # in the same directory as the file under test, scan_dir would count the fake secrets in the before copy as
  # "hits" and report a false failure. So the file under test goes into a target/ subdirectory, the before/expected
  # copies stay outside, and scan_dir only applies to target/.
  local tmp target fail=0
  tmp="$(mktemp -d)"
  target="$tmp/target"
  mkdir -p "$target"

  # Fake secrets are assembled at runtime: the repo keeps no complete secret-shaped literal, so GitHub push
  # protection / secret scanning does not raise false alarms.
  local k_google="AIza""SyDaGmWKa4JsXZHjGw7ISLanyjnzMiUABCD" k_aws="AKIA""IOSFODNN7EXAMPLE"
  local k_gh="ghp_""aBcDeFgHiJkLmNoPqRsTuVwXyZ0123456789" k_oai="sk-""ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnop"
  local k_slack="xoxb-""1234567890-abcdefGHIJKL"
  cat > "$target/ps-tree.txt" <<EOF
12345 1 tester /usr/local/bin/fakeapp --annotation=api_key=$k_google --flag=keep
23456 1 tester /usr/bin/aws-agent --token=$k_aws --region=us-east-1
34567 1 tester /usr/local/bin/gh-runner --token=$k_gh --verbose
45678 1 tester /usr/local/bin/oai-cli --key=$k_oai --model=gpt
56789 1 tester /usr/local/bin/slack-bot --token=$k_slack --channel=general
EOF
  cp "$target/ps-tree.txt" "$tmp/ps-tree.before.txt"

  if scan_dir "$target" 2>/dev/null; then
    echo "[self-test] FAIL: scan_dir reported clean before redaction (bad sample or regex; the test is a no-op)" >&2
    fail=1
  fi

  redact_file "$target/ps-tree.txt"

  if grep -qE 'AIza|AKIA[0-9A-Z]|ghp_|sk-[A-Za-z0-9]{20}|xoxb-' "$target/ps-tree.txt"; then
    echo "[self-test] FAIL: secret-shaped strings still present after redaction" >&2
    fail=1
  fi
  local redacted_count
  redacted_count=$(grep -o "REDACTED-SECRET" "$target/ps-tree.txt" | wc -l | tr -d ' ')
  if [ "$redacted_count" != "5" ]; then
    echo "[self-test] FAIL: expected 5 REDACTED-SECRET placeholders, got $redacted_count" >&2
    fail=1
  fi

  # The pid/ppid/user columns must be preserved verbatim, line by line
  local before_cols after_cols i=0
  while IFS= read -r before_line && IFS= read -r after_line <&3; do
    i=$((i + 1))
    before_cols=$(printf '%s' "$before_line" | awk '{print $1, $2, $3}')
    after_cols=$(printf '%s' "$after_line" | awk '{print $1, $2, $3}')
    if [ "$before_cols" != "$after_cols" ]; then
      echo "[self-test] FAIL: line $i pid/ppid/user columns were modified（before: $before_cols / after: $after_cols）" >&2
      fail=1
    fi
  done < "$tmp/ps-tree.before.txt" 3< "$target/ps-tree.txt"

  # Non-secret fragments of the command line must still be there (check each known anchor)
  for anchor in "--flag=keep" "--region=us-east-1" "--verbose" "--model=gpt" "--channel=general" \
                "/usr/local/bin/fakeapp" "/usr/bin/aws-agent" "/usr/local/bin/gh-runner"; do
    grep -qF -- "$anchor" "$target/ps-tree.txt" || {
      echo "[self-test] FAIL: non-secret fragment lost: $anchor" >&2
      fail=1
    }
  done

  # Exact line-by-line comparison: not just "anchors are still there" but every whole line must match the
  # expectation exactly. This tier catches subtle bugs such as an extra/missing character next to the placeholder
  # (e.g. an off-by-one in the secret length leaves the last character of the secret unreplaced, stuck after the
  # placeholder).
  local expected="$tmp/ps-tree.expected.txt"
  cat > "$expected" <<'EOF'
12345 1 tester /usr/local/bin/fakeapp --annotation=api_key=REDACTED-SECRET --flag=keep
23456 1 tester /usr/bin/aws-agent --token=REDACTED-SECRET --region=us-east-1
34567 1 tester /usr/local/bin/gh-runner --token=REDACTED-SECRET --verbose
45678 1 tester /usr/local/bin/oai-cli --key=REDACTED-SECRET --model=gpt
56789 1 tester /usr/local/bin/slack-bot --token=REDACTED-SECRET --channel=general
EOF
  if ! diff -u "$expected" "$target/ps-tree.txt" > "$tmp/diff.out" 2>&1; then
    echo "[self-test] FAIL: content after redaction differs from expectation:" >&2
    cat "$tmp/diff.out" >&2
    fail=1
  fi

  if ! scan_dir "$target" 2>/dev/null; then
    echo "[self-test] FAIL: scan_dir still reports hits after redact_file" >&2
    fail=1
  fi

  rm -rf "$tmp"

  if [ "$fail" -eq 0 ]; then
    echo "[self-test] all passed (5 secret patterns hit + redaction + column structure preserved + rescan clean)"
    return 0
  fi
  return 1
}

# --self-test: run only the self-check; no capture, $DIR untouched
if [ "${1:-}" = "--self-test" ]; then
  self_test
  exit $?
fi

# --redact-existing: rerun redaction + the scan gate on the existing $DIR only, without recapturing.
# Used to verify that "the committed fixtures are still clean under the same redaction logic".
if [ "${1:-}" = "--redact-existing" ]; then
  if [ ! -d "$DIR" ]; then
    echo "[redaction gate] directory does not exist: $DIR" >&2
    exit 1
  fi
  redact_dir "$DIR"
  if ! scan_dir "$DIR"; then
    echo "[redaction gate] hits remain after redaction (file names + line numbers above), abort" >&2
    exit 1
  fi
  echo "[redaction gate] scan passed, 0 hits"
  exit 0
fi

mkdir -p "$DIR"

# 1) Start a node process that holds a port ourselves, as the "normal hit" sample
node -e 'require("net").createServer().listen(45999,"0.0.0.0",()=>{})' &
NODE_PID=$!
sleep 1
lsof -nP -iTCP:45999 -sTCP:LISTEN -FpcnuLR > "$DIR/lsof-single.txt"
ps -o lstart= -p "$NODE_PID"              > "$DIR/ps-lstart.txt"
# 1b) All listeners (the port view's list, spec 2026-10-16-imux-port-view-design §3.5):
#     capture while 45999 is still open, so the sample contains at least one known listener.
lsof -nP -iTCP -sTCP:LISTEN -FpcnuLR > "$DIR/lsof-all.txt"
# 1c) Working directory of the listening process (the "Directory" field in the port view details)
lsof -a -p "$NODE_PID" -d cwd -Fn > "$DIR/lsof-cwd.txt"

# 2) Starting a second process on the same port fails; keep its error output verbatim to feed the detector
node -e 'require("net").createServer().listen(45999,"0.0.0.0",()=>{})' \
  > "$DIR/err-node.txt" 2>&1
kill "$NODE_PID" 2>/dev/null

# 3) Dual-stack / multi-fd sample: find a listening port that currently has 2 or more fds
DUAL=$(lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | tail -n +2 \
  | awk '{print $9}' | sed 's/.*://' | sort | uniq -c \
  | awk '$1>1{print $2; exit}')
[ -n "$DUAL" ] && lsof -nP -iTCP:"$DUAL" -sTCP:LISTEN -FpcnuLR > "$DIR/lsof-multi.txt"

# 4) Sample where lsof comes back empty: pick any unused high port
lsof -nP -iTCP:45998 -sTCP:LISTEN -FpcnuLR > "$DIR/lsof-empty.txt" 2>&1

# 5) Full netstat (including root/_networkd rows, the part lsof cannot see)
netstat -anv -p tcp > "$DIR/netstat-full.txt"

# 6) Process tree
ps -axo pid=,ppid=,user=,command= > "$DIR/ps-tree.txt"

# 7) Docker: start a throwaway container that publishes a port; remove it after capture
if command -v docker >/dev/null && docker info >/dev/null 2>&1; then
  docker run -d --rm -p 45997:80 --name mux-fixture-probe nginx:alpine >/dev/null 2>&1
  sleep 2
  docker ps --filter publish=45997 \
    --format '{{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Ports}}' > "$DIR/docker-ps.txt"
  lsof -nP -iTCP:45997 -sTCP:LISTEN -FpcnuLR > "$DIR/lsof-docker.txt"
  docker rm -f mux-fixture-probe >/dev/null 2>&1
else
  echo "(docker unavailable, skipping the docker fixture)" >&2
fi

# 8) Empty output of docker ps when no container is found
: > "$DIR/docker-ps-empty.txt"

# 9) Automatic redaction + mandatory scan gate: applies to every fixture in the directory, not just ps-tree.txt.
#    Only matched secret fragments are replaced (placeholder REDACTED-SECRET); the column structure stays intact.
#    If the rescan still hits after redaction, abort; secrets must not remain in Fixtures/.
redact_dir "$DIR"
if ! scan_dir "$DIR"; then
  echo "[redaction gate] hits remain after redaction (file names + line numbers above), abort" >&2
  exit 1
fi
echo "[redaction gate] scan passed, 0 hits"

# 10) Public anonymization: the repo is open source, so samples keep no local username, installed apps or contacted servers (see the script header).
"$(dirname "$0")/lib/anonymize-fixtures.sh" "$DIR" "$(id -un)"

ls -la "$DIR"
