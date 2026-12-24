#!/usr/bin/env bash
# N1-867: n1-clean workspace-manager worker section. n1_orca_release_receipt classification and
# n1_orca_workers_report filters, joins, validation and fail-closed skips, against the fake orca CLI
# (mk_orca, tests/queue_runner_lib.sh) and a fake MCP transport (_n1_mcp_post seam).
set -uo pipefail
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
unset N1_HEADLESS N1_QUEUE_RUN_ID N1_RUN_ID
export HOME="$T/h" N1_HOME="$T/n1" N1_SESSION_ID=s1
mkdir -p "$HOME" "$N1_HOME" "$T/fake" "$T/bin"
source "$(cd "$(dirname "$0")" && pwd)/queue_runner_lib.sh"   # REPO_ROOT, PASS/FAIL, assert_eq, mk_orca
export N1_ROOT="$REPO_ROOT"
source "$REPO_ROOT/lib/preamble.sh"
source "$REPO_ROOT/lib/ticket-watch.sh"
source "$REPO_ROOT/lib/poll.sh"
export FAKE_DIR="$T/fake" FAKE_N1H="$N1_HOME" ORCA_CLI_COMMAND="$T/bin/fake-orca"
mk_orca "$T"
: > "$T/all-calls"

# Keeps every argv ever logged in $T/all-calls (for the global "never terminal close" check), then resets.
reset_calls() {
    cat "$T/fake/orca-calls" >> "$T/all-calls"; : > "$T/fake/orca-calls"
    rm -f "$T/fake/release.json"; unset FAKE_ORCA_RELEASE_FAIL
}

# ---- n1_orca_release_receipt
reset_calls
assert_eq "receipt: plain ok receipt reads released" released "$(n1_orca_release_receipt d-1)"
assert_eq "receipt: one worker-release with the dispatch" "orchestration worker-release --dispatch d-1 --full --json" "$(cat "$T/fake/orca-calls")"

reset_calls
printf '{"id":"1","ok":true,"result":{"dispatch":{"id":"d-1","terminalState":"release_unknown"}}}\n' > "$T/fake/release.json"
assert_eq "receipt: release_unknown anywhere in the receipt is reported (CLI exits 1)" release_unknown "$(n1_orca_release_receipt d-1)"
assert_eq "receipt: release_unknown is not retried" 1 "$(grep -c 'worker-release' "$T/fake/orca-calls")"
assert_eq "receipt: never --retry-request" 0 "$(grep -c -- '--retry-request' "$T/fake/orca-calls")"

reset_calls
printf '{"id":"1","ok":false,"error":{"code":"x","message":"no"}}\n' > "$T/fake/release.json"
assert_eq "receipt: non-ok receipt reads failed" failed "$(n1_orca_release_receipt d-1)"

reset_calls
export FAKE_ORCA_RELEASE_FAIL=1
assert_eq "receipt: CLI error reads failed" failed "$(n1_orca_release_receipt d-1)"

reset_calls
assert_eq "receipt: unsafe id reads failed" failed "$(n1_orca_release_receipt 'd-1;rm -rf x')"
assert_eq "receipt: unsafe id makes no call" 0 "$(grep -c . "$T/fake/orca-calls")"
assert_eq "receipt: rc 0 on failure" 0 "$(n1_orca_release_receipt '' >/dev/null; echo $?)"

# ---- n1_orca_workers_report (Task 2 inserts its block here)

# ---- global safety
reset_calls
assert_eq "never terminal close in any call" 0 "$(grep -c '^terminal close' "$T/all-calls")"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
