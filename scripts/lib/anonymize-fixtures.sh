#!/usr/bin/env bash
# Public anonymization of port / process fixtures: the repo is open source, so samples captured on a real machine
# must not carry traces of the developer.
#
# Usage: anonymize-fixtures.sh <Fixtures dir> <username to scrub>
#
# This is separate from the secret scrubbing in capture-port-fixtures.sh, which only swaps secret fragments;
# this script handles "whose machine this is, what is installed, which projects are being worked on":
#   1. ps-tree.txt keeps only system processes (/System, /usr, /sbin, /bin, /Library/Apple) and login shells.
#      A whole-machine process table lists which apps are installed and which project directories are open;
#      the tests only need "real column format, command lines containing spaces, a launchd", which system
#      processes provide.
#   2. netstat-full.txt keeps only the header and LISTEN lines. ESTABLISHED lines carry peer public IPs
#      (which servers were contacted); the tests only look at listening lines.
#   3. In every .txt the username becomes `tester` and the home directory becomes /Users/tester.
# Only lines are deleted and words replaced; the column structure is untouched: every remaining line is still in
# the verbatim ps / netstat / lsof output format.
set -euo pipefail
DIR="$1"
USER_NAME="$2"

if [ -f "$DIR/ps-tree.txt" ]; then
  awk '{
    cmd = $0; sub(/^ *[0-9]+ +[0-9]+ +[^ ]+ +/, "", cmd)
    if (cmd ~ /^(\/System\/|\/usr\/|\/sbin\/|\/bin\/|\/Library\/Apple\/|-(zsh|bash|sh|fish)( |$))/) print
  }' "$DIR/ps-tree.txt" > "$DIR/ps-tree.txt.tmp"
  mv "$DIR/ps-tree.txt.tmp" "$DIR/ps-tree.txt"
fi

if [ -f "$DIR/netstat-full.txt" ]; then
  awk 'NR <= 2 || /LISTEN/' "$DIR/netstat-full.txt" > "$DIR/netstat-full.txt.tmp"
  mv "$DIR/netstat-full.txt.tmp" "$DIR/netstat-full.txt"
fi

for f in "$DIR"/*.txt; do
  [ -f "$f" ] || continue
  U="$USER_NAME" perl -i -pe 's{/Users/\Q$ENV{U}\E\b}{/Users/tester}g; s{\Q$ENV{U}\E}{tester}g' "$f"
done
