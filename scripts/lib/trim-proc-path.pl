#!/usr/bin/perl -i -p
# Public anonymization of process fixtures: drop PATH entries from the captured PATH that only reveal
# "what is installed on this machine" (Claude plugin cache, local agent directories with session UUIDs, bin
# directories bundled with IDEs). The tests only care about the PATH structure (the order of nvm / pnpm /
# system directories), not these entries. An extra directory level under Projects/ in working directories is folded away too.
# Usage: perl scripts/lib/trim-proc-path.pl <procs-scenarios.json>
s{("path" : ")([^"]*)(")}{
  my ($a, $p, $z) = ($1, $2, $3);
  my @keep = grep { !m{(?:\\/\.claude\\/|\\/Application Support\\/Claude\\/|\\/\.antigravity)} } split /:/, $p;
  $a . join(':', @keep) . $z
}ge;
s{\\/Projects\\/ventures\\/}{\\/Projects\\/}g;
