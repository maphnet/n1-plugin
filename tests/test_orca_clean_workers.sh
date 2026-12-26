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

# ---- n1_orca_workers_report
printf '{"mcpServers":{"jc":{"type":"http","url":"http://127.0.0.1:9/mcp"}}}' > "$HOME/.claude.json"
cfg() { jq -nc --arg m "$1" '{tracker:{mcp:$m}}' > "$N1_HOME/config.json"; }   # empty mcp = pr-only
# MCP transport fixture (as tests/test_blocker_watch.sh): jcm_getIssue answers from $T/fx/<issueKey>;
# jcm_searchIssues from $T/fx/S-<key in jql> (else no issues). Calls logged to $T/calls.
_n1_mcp_post() { # <url> <session-id> <body>
    local m t a p j
    m=$(jq -r .method <<<"$3"); t=$(jq -r '.params.name // ""' <<<"$3"); a=$(jq -c '.params.arguments // {}' <<<"$3")
    case "$m" in
        initialize) printf 'HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nmcp-session-id: sid-1\r\n\r\nevent: message\r\ndata: {"result":{"protocolVersion":"2025-03-26"},"jsonrpc":"2.0","id":1}\r\n\r\n' ;;
        notifications/initialized) printf 'HTTP/1.1 202 Accepted\r\n\r\n' ;;
        tools/call)
            printf '%s|%s\n' "$t" "$a" >> "$T/calls"
            case "$t" in
                jcm_getIssue) p=$(cat "$T/fx/$(jq -r .issueKey <<<"$a")" 2>/dev/null) || return 22 ;;
                jcm_searchIssues) j=$(jq -r .jql <<<"$a"); j=${j#key = }; p=$(cat "$T/fx/S-${j%% *}" 2>/dev/null) || p='{"total":0,"issues":[]}' ;;
                *) return 22 ;;
            esac
            printf 'HTTP/1.1 200 OK\r\n\r\nevent: message\r\ndata: %s\r\n\r\n' "$(jq -nc --arg p "$p" '{result:{content:[{type:"text",text:$p}]},jsonrpc:"2.0",id:2}')" ;;
        *) return 22 ;;
    esac
}
iss() { mkdir -p "$T/fx"; jq -nc --arg s "$2" '{key:"x",status:$s}' > "$T/fx/$1"; }   # jc-mcp getIssue: bare status name
srch() { mkdir -p "$T/fx"; jq -nc --arg k "$1" --argjson n "$2" '{total:$n,issues:[range($n)|{key:$k}]}' > "$T/fx/S-$1"; }
NOW=$(( $(date +%s) * 1000 ))
w() { # <dispatch> <workerState> <handle> <workspace-name> — one worker-list row (real 1.4.299 field names)
    jq -cn --arg d "$1" --arg s "$2" --arg h "$3" --arg n "$4" \
        '{dispatchId:$d, workerState:$s, terminalState:"retained", resource:{terminalHandle:$h, worktreeId:("repo1::/ws/" + $n)}}'; }
page() { # <file> <nextCursor|""> <row-json...>
    local f="$1" c="$2"; shift 2
    jq -cn --arg c "$c" --argjson w "$(printf '%s\n' "$@" | jq -sc .)" \
        '{id:"1",ok:true,result:{workers:$w,page:(if $c == "" then {hasMore:false} else {hasMore:true,nextCursor:$c} end)}}' > "$T/fake/$f"; }
term() { jq -cn --arg h "$1" --arg p "$2" --argjson t $((NOW - $3 * 60000)) '{handle:$h, ptyId:$p, lastOutputAt:$t}'; }   # <handle> <ptyId> <idle-min>
sess() { jq -cn --arg p "$1" --argjson m "$2" '{sessionId:$p, memory:$m}'; }   # <sessionId> <bytes>
q() { jq -cn --arg y "$1" --arg f "$2" --arg t "$3" --argjson s "$4" --arg to "${5:-coord}" '{type:$y, from_handle:$f, thread_id:$t, sequence:$s} + (if $to == "-" then {} else {to_handle:$to} end)'; }   # <type> <from> <thread> <seq> [to|-]
csv() { local IFS=,; printf '%s' "$*"; }
report() { _N1_ORCA_ACTIVE=""; n1_orca_workers_report > "$T/out"; echo $? > "$T/rc"; }
base() {
    reset_calls; rm -rf "$T/fx" "$T"/fake/workers*.json; : > "$T/calls"
    unset FAKE_ORCA_DOWN FAKE_ORCA_TL_FAIL FAKE_ORCA_TL_TRUNC FAKE_ORCA_DM_FAIL FAKE_ORCA_INBOX_FAIL
    cfg jc
    page workers.json c2 "$(w d-1 succeeded h-1 T-1)" "$(w d-2 failed h-2 T-2)" "$(w d-3 ready h-3 T-3)"
    page workers.c2.json "" "$(w d-4 stopped h-4 notes)" "$(w d-5 abandoned h-5 T-5)" "$(w d-6 succeeded 'bad handle' T-6)" \
        "$(w d-7 succeeded h-7 'x;rm')" "$(w d-8 succeeded h-8 T-1)"
    csv "$(term h-1 p1 30)" "$(term h-2 p2 90)" "$(term h-3 p3 1)" "$(term h-4 p4 5)" "$(term 'bad handle' p6 1)" \
        "$(term h-7 p7 0)" "$(term h-8 p8 2)" > "$T/fake/terminals"
    csv "$(sess p1 100000000)" "$(sess p2 50000000)" "$(sess p4 25000000)" "$(sess p8 1000000)" > "$T/fake/sessions"
    csv "$(q question h-1 th-1 3)" "$(q status coord th-1 4 h-1)" "$(q escalation h-2 th-2 5)" \
        "$(q worker_done h-4 th-4 6)" "$(q worker_done h-7 th-7 7)" "$(q worker_done h-8 th-8 8)" > "$T/fake/inbox"
    iss T-1 Done; srch T-1 1; iss T-2 "In Progress"
    chmod -R u+rwx "$HOME/.n1" 2>/dev/null; rm -rf "$HOME/.n1"; mkdir -p "$HOME/.n1/proj/memory/T-1"; : > "$HOME/.n1/proj/memory/T-1/overview.md"
}
row() { sed -n "${1}p" "$T/out"; }

# Happy path: ready (d-3) excluded, no live terminal (d-5) dropped, unsafe handle (d-6) dropped, unsafe name -> ?,
# non-ticket name -> unknown, missing memory session -> 0, answered ask -> no, unanswered -> yes, Done + no -> preselect.
base; report
assert_eq "report: rows and memory total" \
    "$(printf 'd-1\tT-1\t30\t100000000\tDone\tno\t1\nd-2\tT-2\t90\t50000000\tIn Progress\tyes\t0\nd-4\tnotes\t5\t25000000\tunknown\tno\t0\nd-7\t?\t0\t0\tunknown\tno\t0\nd-8\tT-1\t2\t1000000\tDone\tno\t1\ntotal\t176000000\t5')" \
    "$(cat "$T/out")"
assert_eq "report: rc 0" 0 "$(cat "$T/rc")"
assert_eq "report: second page requested with the cursor unchanged" 1 "$(grep -c -- 'worker-list --terminal-state retained --limit 100 --cursor c2' "$T/fake/orca-calls")"
assert_eq "report: all runs (no --run)" 0 "$(grep -c -- '--run' "$T/fake/orca-calls")"
assert_eq "report: one getIssue per distinct ticket" 2 "$(grep -c '^jcm_getIssue|' "$T/calls")"
assert_eq "report: lists never release or close" 0 "$(grep -cE 'worker-release|terminal close' "$T/fake/orca-calls")"
assert_eq "report: inbox read once, all mailboxes, full rows, large limit" 1 "$(grep -cx -- 'orchestration inbox --limit 100000 --full --json' "$T/fake/orca-calls")"

# N1-873: pre-select needs an N1 pipeline run (overview.md under any home slug)
base; rm -rf "$HOME/.n1/proj"; mkdir -p "$HOME/.n1/other/memory/T-1"; : > "$HOME/.n1/other/memory/T-1/overview.md"; report
assert_eq "overview under a second home slug: pre-selected" "$(printf 'd-1\tT-1\t30\t100000000\tDone\tno\t1')" "$(row 1)"
base; rm -rf "$HOME/.n1/proj/memory/T-1"; report
assert_eq "Done + ask no without overview: listed, not pre-selected" "$(printf 'd-1\tT-1\t30\t100000000\tDone\tno\t0')" "$(row 1)"
base; rm -rf "$HOME/.n1"; report
assert_eq "no .n1 dir: not pre-selected" "$(printf 'd-1\tT-1\t30\t100000000\tDone\tno\t0')" "$(row 1)"
assert_eq "no .n1 dir: no skip line, rc 0" "0 0" "$(grep -c '^skip' "$T/out") $(cat "$T/rc")"
if [ "$(id -u)" != 0 ]; then
    base; chmod 000 "$HOME/.n1/proj/memory"; report; chmod 755 "$HOME/.n1/proj/memory"
    assert_eq "unreadable memory dir: not pre-selected, rc 0" "$(printf 'd-1\tT-1\t30\t100000000\tDone\tno\t0') 0" "$(row 1) $(cat "$T/rc")"
fi

# Inbox
base; export FAKE_ORCA_INBOX_FAIL=1; report
assert_eq "inbox unreadable: ask unknown, not pre-selected" "$(printf 'd-1\tT-1\t30\t100000000\tDone\tunknown\t0')" "$(row 1)"
base; for i in $(seq 100); do q status coord th-x "$i"; done | paste -sd, - > "$T/fake/inbox"; _N1_ORCA_INBOX_LIMIT=100 report
assert_eq "inbox full page without paging: ask unknown" "$(printf 'd-1\tT-1\t30\t100000000\tDone\tunknown\t0')" "$(row 1)"
base; csv "$(q question h-1 th-1 3)" "$(q status coord th-1 4)" > "$T/fake/inbox"; report
assert_eq "inbox without any message from the worker: ask unknown" "$(printf 'd-8\tT-1\t2\t1000000\tDone\tunknown\t0')" "$(row 5)"

base; csv "$(q question h-1 th-1 3)" "$(q status coord th-1 4 other)" "$(q worker_done h-1 th-9 9)" > "$T/fake/inbox"; report
assert_eq "later message addressed to another handle: ask yes" "$(printf 'd-1\tT-1\t30\t100000000\tDone\tyes\t0')" "$(row 1)"
base; csv "$(q question h-1 th-1 3)" "$(q status coord th-1 4 -)" "$(q worker_done h-1 th-9 9)" > "$T/fake/inbox"; report
assert_eq "later message without recipient metadata: ask unknown" "$(printf 'd-1\tT-1\t30\t100000000\tDone\tunknown\t0')" "$(row 1)"

# Ticket status
base; cfg ''; report
assert_eq "pr-only tracker: status unknown, not pre-selected" "$(printf 'd-1\tT-1\t30\t100000000\tunknown\tno\t0')" "$(row 1)"
assert_eq "pr-only tracker: no MCP call" 0 "$(grep -c . "$T/calls")"
base; rm -f "$T/fx/T-2"; report
assert_eq "getIssue failure: status unknown" "$(printf 'd-2\tT-2\t90\t50000000\tunknown\tyes\t0')" "$(row 2)"
base; iss T-2 "$(printf 'In\tReview')"; report
assert_eq "status name control characters flattened" "$(printf 'd-2\tT-2\t90\t50000000\tIn Review\tyes\t0')" "$(row 2)"

# Skips (one line, rc 1, nothing released)
base; export FAKE_ORCA_DOWN=1; report
assert_eq "orca down: one skip line" "$(printf 'skip\torca inactive')" "$(cat "$T/out")"
assert_eq "orca down: rc 1" 1 "$(cat "$T/rc")"
base; ( unset ORCA_CLI_COMMAND; report ); assert_eq "no CLI: one skip line" "$(printf 'skip\torca inactive')" "$(cat "$T/out")"
base; ( unset -f n1_mcp_http_call; report ); assert_eq "tracker helpers missing: loud skip" "$(printf 'skip\ttracker helpers not loaded')" "$(cat "$T/out")"
base; printf '{"id":"1","ok":true,"result":{"workers":[],"page":{"hasMore":true}}}\n' > "$T/fake/workers.json"; report
assert_eq "hasMore without cursor: skip" "$(printf 'skip\tworker list unreadable or incomplete')" "$(cat "$T/out")"
base; rm -f "$T/fake/workers.c2.json"; report
assert_eq "broken second page: skip, no partial rows" "$(printf 'skip\tworker list unreadable or incomplete')" "$(cat "$T/out")"
base; page workers.c2.json c2 "$(w d-4 stopped h-4 notes)"; report
assert_eq "cursor loop past 20 pages: skip" "$(printf 'skip\tworker list unreadable or incomplete')" "$(cat "$T/out")"
assert_eq "cursor loop: stops at 20 worker-list calls" 20 "$(grep -c 'worker-list' "$T/fake/orca-calls")"
base; printf '{"id":"1","ok":true,"result":{"workers":[],"page":{"hasMore":true,"nextCursor":""}}}\n' > "$T/fake/workers.json"; report
assert_eq "hasMore with empty cursor: skip" "$(printf 'skip\tworker list unreadable or incomplete')" "$(cat "$T/out")"
base; page workers.json "" "$(w '' succeeded h-1 T-1)" "$(w d-2 failed h-2 T-2)"; report
# N1-867: an empty dispatchId must drop its row; before the fix the TSV read collapsed it and shifted the handle into the dispatch column.
assert_eq "empty dispatchId: no line starts with the handle" 0 "$(grep -c '^h-1' "$T/out")"
assert_eq "empty dispatchId: row of the empty-id worker is absent" 0 "$(grep -c 'T-1' "$T/out")"
assert_eq "empty dispatchId: the valid worker keeps its row" 1 "$(grep -c '^d-2	' "$T/out")"
base; export FAKE_ORCA_TL_FAIL=1; report
assert_eq "terminal list unreadable: skip" "$(printf 'skip\tterminal list unreadable')" "$(cat "$T/out")"
base; export FAKE_ORCA_TL_TRUNC=true; report
assert_eq "terminal list truncated: skip" "$(printf 'skip\tterminal list unreadable')" "$(cat "$T/out")"
base; export FAKE_ORCA_DM_FAIL=1; report
assert_eq "diagnostics unreadable: skip" "$(printf 'skip\tdiagnostics unreadable')" "$(cat "$T/out")"
base; page workers.json ""; report
assert_eq "no workers: total line only" "$(printf 'total\t0\t0')" "$(cat "$T/out")"
base   # leaves FAKE_* unset for the global checks

# ---- global safety
reset_calls
assert_eq "never terminal close in any call" 0 "$(grep -c '^terminal close' "$T/all-calls")"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
