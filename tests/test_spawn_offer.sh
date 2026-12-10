#!/usr/bin/env bash
# N1-784: key-to-repo resolver, fullAuto spawn gate, n1_spawn_worker and the spawn-offer wiring. Orca is a stub.
# Run: bash tests/test_spawn_offer.sh
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FAIL=0
ok() { echo "PASS: $1"; }
no() { echo "FAIL: $1 -- $2"; FAIL=1; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi; }
has() { case "$3" in *"$2"*) ok "$1";; *) no "$1" "'$2' not in '$3'";; esac; }
hasnt() { case "$3" in *"$2"*) no "$1" "'$2' unexpectedly in '$3'";; *) ok "$1";; esac; }

T=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$T"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
unset N1_HEADLESS N1_QUEUE_RUN_ID N1_UNATTENDED N1_RUN_ID
ROOT="$T/n1"; mkdir -p "$ROOT"
export N1_HOME="$ROOT/cur" CLAUDE_PLUGIN_ROOT="$REPO_ROOT"; mkdir -p "$N1_HOME/memory"
source "$REPO_ROOT/lib/config.sh"
declare -F n1_orca >/dev/null || source "$REPO_ROOT/lib/host.sh"
source "$REPO_ROOT/lib/frontmatter.sh"
source "$REPO_ROOT/lib/notify.sh"
source "$REPO_ROOT/lib/queue.sh"

cfg() { mkdir -p "$ROOT/$1"; printf '%s\n' "$2" > "$ROOT/$1/config.json"; }
mkdir -p "$T/repos/inf" "$T/repos/jc" "$T/repos/v1" "$T/repos/v2"
cfg cur   '{"tracker":{"projectKey":"N1"},"ticketTagging":{"service":"plugin"}}'
cfg n1    '{"tracker":{"projectKey":"N1"}}'
cfg inf   '{"tracker":{"projectKey":"VEL"},"ticketTagging":{"service":"inference"},"repoPath":"'"$T/repos/inf"'"}'
cfg acl   '{"tracker":{"projectKey":"VEL"},"ticketTagging":{"service":"tailnet-acl"}}'
cfg jc    '{"tracker":{"projectKey":"JC"},"repoPath":"'"$T/repos/jc"'"}'
cfg tp    '{"tracker":{"projectKey":"TP"}}'
cfg v1    '{"tracker":{"projectKey":"LC"},"repoPath":"'"$T/repos/v1"'"}'
cfg v2    '{"tracker":{"projectKey":"LC"},"repoPath":"'"$T/repos/v2"'"}'
kr() { n1_key_repo "$1" "$2" "$ROOT" || echo "rc1"; }
TAB=$'\t'

# ---- n1_key_repo (D8) ----
eq "R1: service prefix resolves to its repo" "$ROOT/inf${TAB}$T/repos/inf" "$(kr VEL-1 'inference | Add batching')"
eq "R2: service without repoPath -> unresolved" "rc1" "$(kr VEL-2 'tailnet-acl | Grant SSH')"
eq "R3: unknown service -> unresolved" "rc1" "$(kr VEL-3 'nope | x')"
eq "R4: service of the current repo resolves to the current home" "$ROOT/cur${TAB}" "$(kr N1-5 'plugin | x')"
eq "R5: shared key, current repo among matches -> current home" "$ROOT/cur${TAB}" "$(kr N1-6 'Plain title')"
eq "R6: unique key with repoPath" "$ROOT/jc${TAB}$T/repos/jc" "$(kr JC-7 'Plain title')"
eq "R7: unique key without repoPath -> unresolved" "rc1" "$(kr TP-8 'Plain title')"
eq "R8: shared key, current repo not among matches -> unresolved" "rc1" "$(kr LC-9 'Plain title')"
eq "R9: no config for the key -> unresolved" "rc1" "$(kr ZZ-1 'Plain title')"
eq "R10: invalid key -> unresolved" "rc1" "$(kr 'X-1;rm' 'Plain title')"
eq "R11: lowercase key prefix matches" "$ROOT/jc${TAB}$T/repos/jc" "$(kr jc-7 'Plain title')"

# ---- n1_spawn_gate (D4) ----
mkdir -p "$T/ga" "$T/gb"
ON='{"autonomy":{"fullAuto":true},"finishWork":{"mergeOnFinish":true}}'
OFF='{"autonomy":{"fullAuto":true},"finishWork":{"mergeOnFinish":false}}'
for a in on off; do for b in on off; do
    [ $a = on ] && echo "$ON" > "$T/ga/config.json" || echo "$OFF" > "$T/ga/config.json"
    [ $b = on ] && echo "$ON" > "$T/gb/config.json" || echo "$OFF" > "$T/gb/config.json"
    want=ask; [ $a = on ] && [ $b = on ] && want=auto
    eq "G: blocked=$a blocker=$b -> $want" "$want" "$(n1_spawn_gate "$T/ga" "$T/gb")"
done; done
echo '{"autonomy":{"fullAuto":"true"},"finishWork":{"mergeOnFinish":true}}' > "$T/gb/config.json"; echo "$ON" > "$T/ga/config.json"
eq "G: string true is not true" ask "$(n1_spawn_gate "$T/ga" "$T/gb")"
eq "G: caller N1_HOME unchanged" "$ROOT/cur" "$N1_HOME"

# (n1_spawn_worker cases: Task 4; wiring: Tasks 5-6)

exit $FAIL
