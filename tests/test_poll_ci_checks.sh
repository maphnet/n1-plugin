#!/usr/bin/env bash
# N1-126: n1_wait_ci_checks uses only valid `gh pr checks --json` fields (bucket) and never reads a gh error as green/red.
set -uo pipefail
cd "$(dirname "$0")/.."
FAIL=0
expect() { if [ "$3" = "$2" ]; then echo "PASS: $1"; else echo "FAIL: $1 (want $2, got '$3')"; FAIL=1; fi; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
# Fake gh: rejects fields outside the real list like gh 2.97; otherwise applies --jq to fixture JSON.
# pr checks -> $GH_CHECKS. pr view -> GH_MERGE: space-separated <mergeable>:<mergeStateStatus> per call
# (the last entry repeats; ERR = gh failure), base from GH_BASE, call count in $GH_COUNT.
cat > "$T/bin/gh" <<'EOG'
#!/usr/bin/env bash
sub="$1 $2"; fields=""; q="."
while [ $# -gt 0 ]; do
    case "$1" in --json) fields="$2" ;; --jq) q="$2" ;; esac
    shift
done
case "$sub" in
  "pr checks") ok="bucket completedAt description event link name startedAt state workflow" ;;
  "pr view") ok="mergeable mergeStateStatus baseRefName" ;;
  *) exit 1 ;;
esac
for f in ${fields//,/ }; do
    case " $ok " in *" $f "*) ;; *) echo "Unknown JSON field: \"$f\"" >&2; exit 1 ;; esac
done
if [ "$sub" = "pr checks" ]; then jq -r "$q" <<<"$GH_CHECKS"; exit; fi
n=$(cat "${GH_COUNT:-/dev/null}" 2>/dev/null); n=${n:-0}
[ -n "${GH_COUNT:-}" ] && echo $((n + 1)) > "$GH_COUNT"
read -ra seq <<<"${GH_MERGE:-MERGEABLE:CLEAN}"
[ "$n" -ge "${#seq[@]}" ] && n=$((${#seq[@]} - 1))
[ "${seq[$n]}" = ERR ] && { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
jq -nc --arg m "${seq[$n]%%:*}" --arg s "${seq[$n]#*:}" --arg b "${GH_BASE:-main}" \
    '{mergeable:$m,mergeStateStatus:$s,baseRefName:$b}' | jq -r "$q"
EOG
chmod +x "$T/bin/gh"

run() { GH_CHECKS="$1" PATH="$T/bin:$PATH" bash -c 'source lib/poll.sh; n1_wait_ci_checks 1 0'; }
b() { printf '[{"name":"a","bucket":"%s"},{"name":"b","bucket":"%s"}]' "$1" "$2"; }

expect "all pass/skipping -> green" green "$(run "$(b pass skipping)")"
expect "one fail -> red" red "$(run "$(b pass fail)")"
expect "one cancel -> red" red "$(run "$(b pass cancel)")"
expect "one pending -> pending" pending "$(run "$(b pass pending)")"
expect "fail beats pending -> red" red "$(run "$(b fail pending)")"
expect "no checks registered ([]) -> pending, never green" pending "$(run '[]')"
expect "gh error -> pending, never green/red" pending "$(PATH="$T/bin:$PATH" GH_CHECKS='[]' bash -c 'source lib/poll.sh; gh() { return 1; }; n1_wait_ci_checks 1 0')"

# Doc jq string (tracks 01-monitor.md): a failed check named with tab+newline yields one clean FAIL line.
DOC_JQ=$(grep -o "\-\-jq '[^']*'" skills/n1-ci/steps/01-monitor.md | grep 'total=' | head -1 | sed "s/^--jq '//;s/'$//")
FIX='[{"name":"bad\t\nname","bucket":"fail","link":"http://x"},{"name":"p","bucket":"pending","link":""}]'
OUT=$(jq -r "$DOC_JQ" <<<"$FIX")
expect "doc jq: total/pending line" "total=2 pending=1" "$(head -1 <<<"$OUT")"
expect "doc jq: exactly one clean FAIL line" "1:FAIL	bad  name	http://x" "$(grep -c '^FAIL' <<<"$OUT"):$(grep '^FAIL' <<<"$OUT")"

# N1-292: a PR on a non-default base (story branch) gets a 2-minute registration window that ends as no CI, not a STOP.
M=skills/n1-ci/steps/01-monitor.md
expect "n1-ci reads the PR base once" yes "$(grep -qF 'gh pr view <PR#> --json baseRefName --jq .baseRefName' "$M" && echo yes || echo no)"
L=$(grep -F 'Non-default base, nothing after 2 min' "$M" || true)
expect "n1-ci non-default base: 2-minute window line" yes "$([ -n "$L" ] && echo yes || echo no)"
expect "n1-ci non-default base: no CI on story base" yes "$(grep -qF 'No CI on story base' <<< "$L" && echo yes || echo no)"
expect "n1-ci non-default base: not a STOP" no "$(grep -qF 'STOP' <<< "$L" && echo yes || echo no)"
expect "n1-ci non-default base: ends as no checks configured" yes "$(grep -qF 'no checks configured' <<< "$L" && echo yes || echo no)"

# N1-702: mergeable-state probe and conflict gate.
yn() { if "$@"; then echo yes; else echo no; fi; }
TAB=$'\t'
ms() { rm -f "$T/count"; GH_MERGE="$1" GH_BASE="${2:-main}" GH_COUNT="$T/count" N1_MERGE_STATE_SLEEP=0 \
    PATH="$T/bin:$PATH" bash -c 'source lib/poll.sh; n1_pr_merge_state "${PRN:-7}"'; }
expect "merge state: mergeable PR (unchanged behaviour)" "mergeable${TAB}MERGEABLE/CLEAN${TAB}main" "$(ms MERGEABLE:CLEAN)"
expect "merge state: mergeable PR reads once" 1 "$(cat "$T/count")"
expect "merge state: conflicting on default base" "conflicting${TAB}CONFLICTING/DIRTY${TAB}main" "$(ms CONFLICTING:DIRTY)"
expect "merge state: conflicting on non-default base" "conflicting${TAB}CONFLICTING/DIRTY${TAB}story/N1-1" "$(ms CONFLICTING:DIRTY story/N1-1)"
expect "merge state: DIRTY alone is a conflict" "conflicting${TAB}UNKNOWN/DIRTY${TAB}main" "$(ms UNKNOWN:DIRTY)"
expect "merge state: UNKNOWN then MERGEABLE" "mergeable${TAB}MERGEABLE/BLOCKED${TAB}main" "$(ms 'UNKNOWN:UNKNOWN UNKNOWN:UNKNOWN MERGEABLE:BLOCKED')"
expect "merge state: UNKNOWN then MERGEABLE reads three times" 3 "$(cat "$T/count")"
expect "merge state: UNKNOWN throughout -> unknown, never conflicting" "unknown${TAB}UNKNOWN/UNKNOWN${TAB}main" "$(ms UNKNOWN:UNKNOWN)"
expect "merge state: UNKNOWN retries are bounded (1 + 4)" 5 "$(cat "$T/count")"
expect "merge state: gh error -> unknown" "unknown${TAB}UNKNOWN/UNKNOWN${TAB}" "$(ms ERR)"
expect "merge state: BEHIND is not a conflict" "mergeable${TAB}MERGEABLE/BEHIND${TAB}main" "$(ms MERGEABLE:BEHIND)"
expect "merge state: bad PR -> unknown" "unknown${TAB}UNKNOWN/UNKNOWN${TAB}" "$(PRN='1;x' ms CONFLICTING:DIRTY)"
expect "merge state: bad PR makes no gh call" no "$(yn test -s "$T/count")"

mkdir -p "$T/n1/memory/T-1"; OV="$T/n1/memory/T-1/overview.md"
printf -- '---\nstep: ci\n---\n# T-1\n' > "$OV"
gate() { rm -f "$T/count"; GH_MERGE="$1" GH_BASE="${2:-main}" GH_COUNT="$T/count" N1_MERGE_STATE_SLEEP=0 \
    N1_HOME="$T/n1" N1_HEADLESS="${3:-}" PATH="$T/bin:$PATH" \
    bash -c 'source lib/memory.sh; source lib/poll.sh; n1_ci_conflict_gate 7 T-1'; }
expect "gate: mergeable PR -> merge-state line" "ci:merge-state MERGEABLE/CLEAN" "$(gate MERGEABLE:CLEAN)"
expect "gate: UNKNOWN -> merge-state line, no stop" "ci:merge-state UNKNOWN/UNKNOWN" "$(gate UNKNOWN:UNKNOWN)"
G=$(gate CONFLICTING:DIRTY)
expect "gate: conflict on default base names the base" yes "$(yn grep -qF 'ci:conflict PR #7 conflicts with base main (CONFLICTING/DIRTY).' <<<"$G")"
expect "gate: conflict message tells how to recover" yes "$(yn grep -qF 'Rebase or merge main, push, then re-run n1-ci.' <<<"$G")"
expect "gate: interactive conflict records no escalation" no "$(yn grep -qF '## Escalations' "$OV")"
G=$(gate CONFLICTING:DIRTY story/N1-1)
expect "gate: conflict on non-default base names the base" yes "$(yn grep -qF 'ci:conflict PR #7 conflicts with base story/N1-1' <<<"$G")"
gate CONFLICTING:DIRTY main 1 >/dev/null
expect "gate: headless conflict records an escalation" yes "$(yn grep -qF -- '- [ci] conflict: PR #7 conflicts with base main' "$OV")"
gate MERGEABLE:CLEAN main 1 >/dev/null
expect "gate: headless mergeable PR adds no escalation" 1 "$(grep -c '^- \[ci\] conflict:' "$OV")"
# N1-702 wiring: the conflict check runs before the ci:none skip and the Phase 1 wait, before every
# no-checks/pending stop and before the green report.
ln_of() { grep -nF -- "$1" "$M" | head -1 | cut -d: -f1; }
before() { local a b; a=$(ln_of "$2"); b=$(ln_of "$3"); expect "$1" yes "$([ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] && echo yes || echo no)"; }
expect "n1-ci: conflict check runs the gate helper" yes "$(yn grep -qF 'n1_ci_conflict_gate "<PR#>"' "$M")"
expect "n1-ci: conflict check sources lib/memory.sh for the headless escalation" yes "$(yn grep -qF 'source "$N1_ROOT/lib/memory.sh"' "$M")"
before "n1-ci: conflict check precedes the ci:none skip" '### Conflict check' '**If Step 1 printed `ci:none`**'
before "n1-ci: conflict check precedes the Phase 1 wait" '### Conflict check' '1. `sleep 15` (initial delay).'
expect "n1-ci: conflict stop skips Step 7a and the wait" yes "$(yn grep -qF 'no Step 7a, no wait, no fix loop' "$M")"
expect "n1-ci: UNKNOWN never stops" yes "$(yn grep -qF 'UNKNOWN never stops' "$M")"
for k in 'Default base, nothing after 15 min' 'Non-default base, nothing after 2 min' '`pending` at budget exhaustion'; do
    L=$(grep -F -- "$k" "$M" | head -1)
    expect "n1-ci: '$k' runs the conflict check" yes "$(yn grep -qF 'run the **Conflict check**' <<<"$L")"
    expect "n1-ci: '$k' prints the last mergeable state" yes "$(yn grep -qF 'Last mergeable state:' <<<"$L")"
done
before "n1-ci: green report re-checks the conflict first" 'never green' 'Report "All CI checks passed."'
CW=agents/ci-worker.md
expect "ci-worker: conflict stop reason is the ci:conflict message" yes "$(yn grep -qF '`ci:conflict`' "$CW")"
exit $FAIL
