#!/usr/bin/env bash
# N1-868: n1_orca_lowmem_line (lib/orca-queue.sh) and the SessionStart low-memory line (hooks/session-start.sh),
# against the fake orca CLI (mk_orca, tests/queue_runner_lib.sh). The runner throttle and lowmem event are tested by
# test_orca_lowmem_event in tests/test_queue_runner_orca_liveness.sh.
set -uo pipefail
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
unset N1_HEADLESS N1_QUEUE_RUN_ID N1_RUN_ID CLAUDE_ENV_FILE N1_LOWMEM_PCT
export HOME="$T/h" N1_HOME="$T/n1" N1_SESSION_ID=s1
mkdir -p "$HOME" "$N1_HOME" "$T/fake" "$T/bin"
source "$(cd "$(dirname "$0")" && pwd)/queue_runner_lib.sh"   # REPO_ROOT, PASS/FAIL, assert_eq, mk_orca
export N1_ROOT="$REPO_ROOT"
source "$REPO_ROOT/lib/preamble.sh"
export FAKE_DIR="$T/fake" FAKE_N1H="$N1_HOME" ORCA_CLI_COMMAND="$T/bin/fake-orca"
mk_orca "$T"

G=1073741824; TOTAL=$((20 * G))
w() { jq -cn --arg d "$1" --arg s "$2" --arg h "$3" \
    '{dispatchId:$d, workerState:$s, terminalState:"retained", resource:{terminalHandle:$h}}'; }   # <dispatch> <workerState> <handle>
term() { jq -cn --arg h "$1" --arg p "$2" '{handle:$h, ptyId:$p}'; }   # <handle> <ptyId>
sess() { jq -cn --arg p "$1" --argjson m "$2" '{sessionId:$p, memory:$m}'; }   # <sessionId> <bytes>
csv() { local IFS=,; printf '%s' "$*"; }
# base: 2.0 of 20.0 GB available (10%). Settled d-1 (1.0 GB), d-2 (0.5 GB) and d-5 (no session: 0) have live terminals;
# d-3 is running (not settled, 2.0 GB must not count); d-4 is settled but its terminal is gone (dropped).
base() {
    : > "$T/fake/orca-calls"
    unset FAKE_ORCA_DOWN FAKE_ORCA_DM_FAIL FAKE_ORCA_DM_GARBAGE FAKE_ORCA_TL_FAIL FAKE_ORCA_WL_FAIL_AFTER N1_LOWMEM_PCT
    export FAKE_ORCA_HOST_TOTAL=$TOTAL FAKE_ORCA_HOST_AVAIL=$((2 * G))
    jq -cn --argjson w "$(printf '%s\n' "$(w d-1 succeeded h-1)" "$(w d-2 failed h-2)" "$(w d-3 ready h-3)" \
            "$(w d-4 abandoned h-4)" "$(w d-5 stopped h-5)" | jq -sc .)" \
        '{id:"1",ok:true,result:{workers:$w,page:{hasMore:false}}}' > "$T/fake/workers.json"
    csv "$(term h-1 p1)" "$(term h-2 p2)" "$(term h-3 p3)" "$(term h-5 p5)" > "$T/fake/terminals"
    csv "$(sess p1 "$G")" "$(sess p2 $((G / 2)))" "$(sess p3 $((2 * G)))" > "$T/fake/sessions"
}
low() { _N1_ORCA_ACTIVE=""; n1_orca_lowmem_line; }
calls() { grep -c -- "$1" "$T/fake/orca-calls" || true; }
FULL="Host memory low: 2.0 GB of 20.0 GB available; 3 finished kept-open Orca workers hold 1.5 GB. Run /n1:n1-clean to review and release them."
MEMONLY="Host memory low: 2.0 GB of 20.0 GB available. Run /n1:n1-clean to list releasable Orca workers."

# ---- n1_orca_lowmem_line
base
assert_eq "below: count and memory of settled workers with a live terminal" "$FULL" "$(low)"
assert_eq "below: one diagnostics sweep" 1 "$(calls 'diagnostics memory')"
assert_eq "below: worker list of retained terminals" 1 "$(calls 'worker-list --terminal-state retained')"
assert_eq "below: terminal list read" 1 "$(calls 'terminal list')"
assert_eq "below: nothing released or closed" 0 "$(grep -cE 'worker-release|terminal close' "$T/fake/orca-calls" || true)"

base; export FAKE_ORCA_HOST_AVAIL=$((3 * G))   # exactly 15%
assert_eq "at threshold: no output" "" "$(low)"
assert_eq "at threshold: no worker-list call" 0 "$(calls 'worker-list')"
assert_eq "at threshold: no terminal list call" 0 "$(calls 'terminal list')"

base; export FAKE_ORCA_HOST_AVAIL=$((4 * G))
assert_eq "above: no output" "" "$(low)"
assert_eq "above: only the diagnostics sweep" "1|0|0" "$(calls 'diagnostics memory')|$(calls 'worker-list')|$(calls 'terminal list')"

base; export FAKE_ORCA_HOST_AVAIL=$((4 * G)) N1_LOWMEM_PCT=25
assert_eq "N1_LOWMEM_PCT override raises the threshold" yes \
    "$(low | grep -q '^Host memory low: 4.0 GB of 20.0 GB available; 3 finished' && echo yes || echo no)"

base; export FAKE_ORCA_DOWN=1
assert_eq "runtime unreachable: no output" "" "$(low)"
assert_eq "runtime unreachable: no diagnostics call" 0 "$(calls 'diagnostics memory')"

base; export FAKE_ORCA_DM_FAIL=1
assert_eq "diagnostics error: no output" "" "$(low)"
assert_eq "diagnostics error: rc 0" 0 "$(low >/dev/null; echo $?)"

base; export FAKE_ORCA_DM_GARBAGE=1
assert_eq "unparseable diagnostics: no output" "" "$(low)"

base; unset FAKE_ORCA_HOST_AVAIL
assert_eq "no host object: no output" "" "$(low)"

base; export FAKE_ORCA_HOST_TOTAL=0
assert_eq "total 0: no output" "" "$(low)"

base; export FAKE_ORCA_TL_FAIL=1
assert_eq "terminal list error: memory-only line" "$MEMONLY" "$(low)"

base   # workers split over two pages: the join must cover both (d-1 | d-2, d-5)
jq -cn --argjson w "$(printf '%s\n' "$(w d-1 succeeded h-1)" | jq -sc .)" \
    '{id:"1",ok:true,result:{workers:$w,page:{hasMore:true,nextCursor:"c2"}}}' > "$T/fake/workers.json"
jq -cn --argjson w "$(printf '%s\n' "$(w d-2 failed h-2)" "$(w d-5 stopped h-5)" | jq -sc .)" \
    '{id:"1",ok:true,result:{workers:$w,page:{hasMore:false}}}' > "$T/fake/workers.c2.json"
assert_eq "paged worker list: all pages counted" "$FULL" "$(low)"

base; printf '{"id":"1","ok":true,"result":{"workers":[],"page":{"hasMore":false}}}\n' > "$T/fake/workers.json"
assert_eq "no settled workers: count 0, not memory-only line" yes \
    "$(low | grep -q '^Host memory low: 2.0 GB of 20.0 GB available; 0 finished kept-open Orca workers hold 0.0 GB' && echo yes || echo no)"

base; export FAKE_ORCA_WL_FAIL_AFTER=0
assert_eq "worker-list error: memory-only line" "$MEMONLY" "$(low)"
assert_eq "worker-list error: rc 0" 0 "$(low >/dev/null; echo $?)"

# ---- overall page budget (N1_ORCA_PAGES_DEADLINE)
base; : > "$T/pg"
assert_eq "spent deadline: rc 1" 1 "$(N1_ORCA_PAGES_DEADLINE=$(( $(date +%s) - 1 )) _n1_orca_pages "$T/pg" 100 orchestration worker-list >/dev/null; echo $?)"
assert_eq "spent deadline: no worker-list call" 0 "$(calls 'worker-list')"
base; : > "$T/pg"
assert_eq "open deadline: rc 0" 0 "$(N1_ORCA_PAGES_DEADLINE=$(( $(date +%s) + 30 )) _n1_orca_pages "$T/pg" 100 orchestration worker-list >/dev/null; echo $?)"

# ---- SessionStart hook (hooks/session-start.sh)
cat > "$N1_HOME/config.json" <<'EOF'
{"planReview":{"requirePlanApproval":true},"autonomy":{"brainstorm":"auto","acceptanceGate":"auto"}}
EOF
hook() {   # <source> — the additionalContext of one SessionStart run (empty when none)
    printf '{"session_id":"s-lm","source":"%s"}' "$1" \
        | (cd "$REPO_ROOT" && N1_STATE_DIR="$T/state" N1_HOST_FILE="$T/host.json" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" \
            bash "$REPO_ROOT/hooks/session-start.sh" 2>/dev/null) \
        | jq -r '.hookSpecificOutput.additionalContext // ""' 2>/dev/null
}
has_low() { hook "$1" | grep -qF "N1 LOW MEMORY: $FULL" && echo yes || echo no; }
for s in startup resume clear; do
    base
    assert_eq "hook $s: low-memory line in context" yes "$(has_low "$s")"
done
base
assert_eq "hook unknown source: no line" no "$(has_low other)"
assert_eq "hook unknown source: no diagnostics call" 0 "$(calls 'diagnostics memory')"
base
assert_eq "hook compact: no line" no "$(has_low compact)"
assert_eq "hook compact: no diagnostics call" 0 "$(calls 'diagnostics memory')"
base; export FAKE_ORCA_HOST_AVAIL=$((4 * G))
assert_eq "hook startup above threshold: no line" no "$(hook startup | grep -qF 'N1 LOW MEMORY' && echo yes || echo no)"
base; export FAKE_ORCA_DOWN=1
assert_eq "hook startup runtime unreachable: no line" no "$(hook startup | grep -qF 'N1 LOW MEMORY' && echo yes || echo no)"

echo "---"; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
