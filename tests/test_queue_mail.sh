#!/usr/bin/env bash
# Tests for the N1-726 session mail (lib/queue.sh): handle record, type table, send argv, failure path, dedupe,
# strip/cut and parity with n1_queue_watch. The Orca CLI is a stub that logs its argv.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAIL=0

assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "PASS: $label"; PASS=$((PASS+1))
    else
        echo "FAIL: $label (expected=[$expected] actual=[$actual])"; FAIL=$((FAIL+1))
    fi
}
has()   { case "$3" in *"$2"*) assert_eq "$1" yes yes ;; *) assert_eq "$1" yes "no: $3" ;; esac; }
lacks() { case "$3" in *"$2"*) assert_eq "$1" absent "present: $3" ;; *) assert_eq "$1" absent absent ;; esac; }

HOME_DIR=$(mktemp -d); trap 'rm -rf "$HOME_DIR"' EXIT
printf '{"queue":{"pollSeconds":1}}' > "$HOME_DIR/config.json"
export CLAUDE_PLUGIN_ROOT="$REPO_ROOT" REPO_ROOT N1_HOME="$HOME_DIR" N1_SESSION_ID=sessA
: "${ID:=}"; export ID
source "${REPO_ROOT}/lib/config.sh"
declare -F n1_orca >/dev/null || source "${REPO_ROOT}/lib/host.sh"
source "${REPO_ROOT}/lib/frontmatter.sh"
source "${REPO_ROOT}/lib/queue.sh"

# Stub Orca CLI: one argv line per call in $ORCA_STUB_LOG (args wrapped in <>), each --body value as its own
# record in $ORCA_STUB_BODIES (records end with a line "--END--"); exits $ORCA_STUB_RC after $ORCA_STUB_SLEEP s.
# N1-759: ORCA_STUB_FAILS=<count file> fails (rc 1) while the count is > 0, decrementing it per call; ORCA_STUB_ERR is
# printed to stderr on every failing call; ORCA_STUB_OUT is printed to stdout (a receipt).
STUB="$HOME_DIR/orca-stub"
cat > "$STUB" <<'EOF'
#!/usr/bin/env bash
sleep "${ORCA_STUB_SLEEP:-0}"
printf '<%s>' "$@" | tr '\n' ' ' >> "$ORCA_STUB_LOG"; echo >> "$ORCA_STUB_LOG"
prev=""; for a in "$@"; do [ "$prev" = --body ] && printf '%s\n--END--\n' "$a" >> "$ORCA_STUB_BODIES"; prev="$a"; done
[ -n "${ORCA_STUB_OUT:-}" ] && printf '%s\n' "$ORCA_STUB_OUT"
rc="${ORCA_STUB_RC:-0}"
if [ -n "${ORCA_STUB_FAILS:-}" ]; then
    n=$(cat "$ORCA_STUB_FAILS" 2>/dev/null || echo 0)
    if [ "${n:-0}" -gt 0 ]; then echo $((n - 1)) > "$ORCA_STUB_FAILS"; rc=1; fi
fi
[ "$rc" != 0 ] && [ -n "${ORCA_STUB_ERR:-}" ] && printf '%s\n' "$ORCA_STUB_ERR" >&2
exit "$rc"
EOF
chmod +x "$STUB"
export ORCA_STUB_LOG="$HOME_DIR/stub.log" ORCA_STUB_BODIES="$HOME_DIR/stub.bodies"

reset_stub() { : > "$ORCA_STUB_LOG"; : > "$ORCA_STUB_BODIES"; unset ORCA_STUB_RC ORCA_STUB_SLEEP ORCA_STUB_FAILS ORCA_STUB_ERR ORCA_STUB_OUT; }
calls() { [ -s "$ORCA_STUB_LOG" ] && wc -l < "$ORCA_STUB_LOG" | tr -d ' ' || echo 0; }
# newq <name> [handle] — queue dir with queue.md; a handle is written as mail_handle.
newq() {
    local q="$HOME_DIR/queue/$1"; mkdir -p "$q"; : > "$q/events.jsonl"
    printf -- '---\nqueue_id: %s\nrun_id: R1\nstep: run\n---\n\n## Plan\n' "$1" > "$q/queue.md"
    [ -n "${2:-}" ] && n1_write_frontmatter "$q/queue.md" mail_handle "$2"
    printf '%s' "$q"
}
ev() { local q="$1"; shift; N1_QUEUE_MAIL_SYNC=1 ORCA_CLI_COMMAND="$STUB" ORCA_TERMINAL_HANDLE=term_coord \
    n1_queue_event "$q/events.jsonl" "$(basename "$q")" R1 "$@"; }
retry() { N1_QUEUE_MAIL_SYNC=1 ORCA_CLI_COMMAND="$STUB" ORCA_TERMINAL_HANDLE=term_coord n1_queue_mail_retry "$1" 2>/dev/null; }
nonempty() { [ -s "$1" ] && echo yes || echo no; }

test_type_table() {
    local e o r cls want
    while IFS='|' read -r e o r cls; do
        assert_eq "class: $e/$o/$r" "$cls" "$(_n1_queue_mail_class "$e" "$o" "$r")"
        want=""; [ -n "$cls" ] && want=status
        assert_eq "type: $e/$o/$r" "$want" "$(_n1_queue_mail_type "$e" "$o" "$r")"
    done <<'EOF2'
escalated|||waking
worker_owed|||waking
stalled|||waking
halted|||waking
queue_done|||waking
worker_stopped||stopped (errored) exit 1|waking
worker_stopped||finished|
ticket_finished|pr||waking
ticket_finished|failed||waking
ticket_finished|stopped||waking
ticket_finished|merged||passive
ticket_finished|closed||passive
ticket_finished|deferred||passive
ticket_finished|no-pr||passive
ticket_finished|brand-new||passive
answered|||passive
escalation_retracted|||passive
ticket_comment|||passive
ticket_replan|||passive
slot_held|||passive
ticket_add_rejected|||passive
final_pr_merge|waits|waits: codex-instructions-changed|passive
final_pr_merge|merged|merged|
answer_delivered|||
unblocked|||
ticket_started|||
halt_draining|||
EOF2
}

test_send_argv() {
    reset_stub
    local q; q=$(newq send1 term_main)
    ev "$q" escalated ticket=T-1 reason="Pick A or B"
    local log; log=$(cat "$ORCA_STUB_LOG")
    has "argv: orchestration send" "<orchestration><send>" "$log"
    has "argv: to the recorded handle" "<--to><term_main>" "$log"
    has "argv: escalated is sent as status" "<--type><status>" "$log"
    has "argv: escalated carries priority high" "<--priority><high>" "$log"
    lacks "argv: no escalation type" "<--type><escalation>" "$log"
    has "argv: from the writer's own terminal" "<--from><term_coord>" "$log"
    has "argv: subject" "<--subject><n1-queue send1: T-1 escalated>" "$log"
    has "argv: body is the watch text" "<--body><n1-queue send1: T-1 needs you: Pick A or B>" "$log"
    has "argv: full receipt and json" "<--full><--json>" "$log"
    assert_eq "argv: events.jsonl line written" 1 "$(wc -l < "$q/events.jsonl" | tr -d ' ')"
    reset_stub
    ev "$q" ticket_finished ticket=T-2 outcome=merged pr=https://x/pr/2
    has "argv: merged is passive status" "<--type><status>" "$(cat "$ORCA_STUB_LOG")"
    lacks "argv: merged has no priority" "<--priority>" "$(cat "$ORCA_STUB_LOG")"
    has "argv: merged body" "<--body><n1-queue send1: T-2 finished: merged https://x/pr/2>" "$(cat "$ORCA_STUB_LOG")"
    reset_stub
    ev "$q" queue_done reason="2 PRs"
    has "argv: queue_done subject has no ticket" "<--subject><n1-queue send1: queue_done>" "$(cat "$ORCA_STUB_LOG")"
}

# N1-769: every event is --type status; the waking events add --priority high, the passive ones carry no priority.
argv_of() { local q="$1"; shift; reset_stub; ev "$q" "$@" 2>/dev/null; cat "$ORCA_STUB_LOG"; }
wake_argv() {
    assert_eq "priority: $1 sent once" 1 "$(printf '%s' "$2" | grep -c .)"
    has "priority: $1 is status" "<--type><status>" "$2"
    has "priority: $1 is high" "<--priority><high>" "$2"
}
passive_argv() {
    assert_eq "priority: $1 sent once" 1 "$(printf '%s' "$2" | grep -c .)"
    has "priority: $1 is status" "<--type><status>" "$2"
    lacks "priority: $1 has none" "<--priority>" "$2"
}
test_priority_argv() {
    local q; q=$(newq prio1 term_main)
    wake_argv escalated "$(argv_of "$q" escalated ticket=T-1 reason="Pick A or B")"
    wake_argv worker_owed "$(argv_of "$q" worker_owed ticket=T-2)"
    wake_argv stalled "$(argv_of "$q" stalled ticket=T-3 reason="no beacon")"
    wake_argv "worker_stopped errored" "$(argv_of "$q" worker_stopped ticket=T-4 reason="stopped (errored) exit 1")"
    wake_argv "ticket_finished pr" "$(argv_of "$q" ticket_finished ticket=T-5 outcome=pr pr=https://x/pr/5)"
    wake_argv "ticket_finished failed" "$(argv_of "$q" ticket_finished ticket=T-6 outcome=failed reason=x)"
    wake_argv "ticket_finished stopped" "$(argv_of "$q" ticket_finished ticket=T-7 outcome=stopped reason=x)"
    wake_argv halted "$(argv_of "$q" halted reason="operator stop")"
    wake_argv queue_done "$(argv_of "$q" queue_done reason="2 PRs")"
    passive_argv ticket_comment "$(argv_of "$q" ticket_comment ticket=T-8 reason="please rename")"
    passive_argv "ticket_finished merged" "$(argv_of "$q" ticket_finished ticket=T-9 outcome=merged pr=https://x/pr/9)"
    reset_stub
}

test_one_finished_mail_per_ticket() {
    local q order
    for order in "closed merged" "merged closed"; do
        reset_stub
        q=$(newq "one-${order// /-}" term_main)
        reset_stub   # no prior pr line: the closed event's own pr decides, in either arrival order
        for o in $order; do ev "$q" ticket_finished ticket=T-9 outcome=$o pr=https://x/pr/9; done
        assert_eq "one finished: $order one send" 1 "$(calls)"
        has "one finished: $order merged mail" "T-9 finished: merged https://x/pr/9" "$(cat "$ORCA_STUB_BODIES")"
        lacks "one finished: $order no closed mail" "finished: closed" "$(cat "$ORCA_STUB_BODIES")"
        assert_eq "one finished: $order events kept" 2 "$(wc -l < "$q/events.jsonl" | tr -d ' ')"
    done
    reset_stub
    q=$(newq one-nopr term_main)
    ev "$q" ticket_finished ticket=T-8 outcome=closed
    has "one finished: closed without a PR still mails" "T-8 finished: closed" "$(cat "$ORCA_STUB_BODIES")"
    reset_stub   # a pr line of an earlier run does not matter: only the closed event's own pr suppresses
    printf '{"run_id":"R0","event":"ticket_finished","ticket":"T-7","outcome":"pr","pr":"u"}\n' >> "$q/events.jsonl"
    ev "$q" ticket_finished ticket=T-7 outcome=closed
    has "one finished: earlier-run pr line does not suppress" "T-7 finished: closed" "$(cat "$ORCA_STUB_BODIES")"
}

test_no_handle_no_mail() {
    reset_stub
    local q; q=$(newq none1)
    ev "$q" escalated ticket=T-1 reason="q"
    assert_eq "no handle: no send" 0 "$(calls)"
    local q2="$HOME_DIR/queue/none2"; mkdir -p "$q2"; : > "$q2/events.jsonl"   # no queue.md at all
    ev "$q2" halted reason="x"
    assert_eq "no queue.md: no send" 0 "$(calls)"
    assert_eq "no queue.md: event still written" 1 "$(wc -l < "$q2/events.jsonl" | tr -d ' ')"
}

test_silent_events() {
    reset_stub
    local q; q=$(newq silent1 term_main)
    ev "$q" answer_delivered ticket=T-1
    ev "$q" worker_stopped ticket=T-1 reason="finished"
    ev "$q" ticket_started ticket=T-2
    ev "$q" unblocked ticket=T-1
    assert_eq "silent: no mail for answer_delivered, plain stop, start, unblocked" 0 "$(calls)"
}

test_send_failure() {
    local q rc; q=$(newq fail1 term_main)
    reset_stub; export ORCA_STUB_RC=1
    ev "$q" escalated ticket=T-1 reason="q1" 2>"$HOME_DIR/err"; rc=$?
    assert_eq "failure: n1_queue_event returns 0" 0 "$rc"
    assert_eq "failure: event kept in events.jsonl" escalated "$(jq -r .event "$q/events.jsonl")"
    has "failure: logged to stderr" "n1-queue: mail send failed (escalated T-1 rc=1)" "$(cat "$HOME_DIR/err")"
    assert_eq "failure: marker row" "escalated T-1 1" "$(awk -F'\t' '{ print $2, $3, $4 }' "$q/.mail-failed")"
    unset ORCA_STUB_RC
    N1_QUEUE_MAIL_SYNC=1 ORCA_CLI_COMMAND="$HOME_DIR/missing" n1_queue_event "$q/events.jsonl" fail1 R1 halted reason=x 2>/dev/null; rc=$?
    assert_eq "failure: missing CLI returns 0" 0 "$rc"
    assert_eq "failure: missing CLI recorded as 127" 127 "$(tail -1 "$q/.mail-failed" | cut -f4)"
    has "failure: --status shows it" "2 send failure(s)" "$(n1_queue_mail_status "$q/queue.md")"
}

test_failure_reason() {
    local q; q=$(newq why1 term_main)
    reset_stub; export ORCA_STUB_RC=1 ORCA_STUB_ERR=$'error: terminal\tterm_main not found\nsecond line'
    ev "$q" ticket_finished ticket=T-7 outcome=pr pr=https://x/pr/7 2>/dev/null
    assert_eq "reason: first stderr line in column 5, tab replaced" "error: terminal term_main not found" "$(cut -f5 "$q/.mail-failed")"
    assert_eq "reason: columns 2-4 unchanged" "ticket_finished T-7 1" "$(awk -F'\t' '{ print $2, $3, $4 }' "$q/.mail-failed")"
    reset_stub; export ORCA_STUB_OUT='{"ok":false,"error":{"message":"handle gone"}}'
    ev "$q" ticket_comment ticket=T-8 reason=x 2>/dev/null
    assert_eq "reason: ok:false receipt message when stderr is empty" "handle gone" "$(tail -1 "$q/.mail-failed" | cut -f5)"
    reset_stub; export ORCA_STUB_RC=1 ORCA_STUB_ERR="$(printf 'e%.0s' $(seq 1 300))"
    ev "$q" ticket_comment ticket=T-9 reason=x 2>/dev/null
    assert_eq "reason: cut to 200 chars" 200 "$(tail -1 "$q/.mail-failed" | cut -f5 | tr -d '\n' | wc -c | tr -d ' ')"
    reset_stub
}

test_owed_retry_delivers() {
    local q; q=$(newq ow1 term_main)
    reset_stub; printf 1 > "$HOME_DIR/fails"; export ORCA_STUB_FAILS="$HOME_DIR/fails"
    ev "$q" worker_owed ticket=T-5 2>/dev/null
    assert_eq "retry: failed worker_owed queued once" 1 "$(wc -l < "$q/.mail-pending" | tr -d ' ')"
    assert_eq "retry: pending row is attempt 1" 1 "$(cut -f1 "$q/.mail-pending")"
    : > "$ORCA_STUB_BODIES"
    retry "$q"
    assert_eq "retry: worker_owed delivered on the next tick" \
        "n1-queue ow1: T-5 worker ended its turn after the PR without finishing; resume: n1-start T-5" \
        "$(sed '/^--END--$/d' "$ORCA_STUB_BODIES")"
    assert_eq "retry: pending empty after delivery" no "$(nonempty "$q/.mail-pending")"
    retry "$q"
    assert_eq "retry: later tick sends nothing more" 2 "$(calls)"
    reset_stub
}

test_non_waking_no_retry() {
    local q; q=$(newq nw1 term_main)
    reset_stub; export ORCA_STUB_RC=1
    ev "$q" ticket_comment ticket=T-6 reason="please rename" 2>/dev/null
    ev "$q" ticket_finished ticket=T-7 outcome=merged pr=https://x/pr/7 2>/dev/null
    assert_eq "non-waking: failures still logged" 2 "$(wc -l < "$q/.mail-failed" | tr -d ' ')"
    assert_eq "non-waking: no pending row" no "$(nonempty "$q/.mail-pending")"
    unset ORCA_STUB_RC
    retry "$q"
    assert_eq "non-waking: retry sends nothing" 2 "$(calls)"
    reset_stub
}

test_escalated_not_pending() {
    local q; q=$(newq esc1 term_main)
    reset_stub; export ORCA_STUB_RC=1
    ev "$q" escalated ticket=T-1 reason="q" 2>/dev/null
    assert_eq "escalated: no pending row (own key-drop retry)" no "$(nonempty "$q/.mail-pending")"
    reset_stub
}

test_retry_cap() {
    local q; q=$(newq cap1 term_main)
    reset_stub; export ORCA_STUB_RC=1
    ev "$q" stalled ticket=T-3 reason="no beacon" 2>/dev/null
    retry "$q"; retry "$q"; retry "$q"; retry "$q"
    assert_eq "cap: 3 attempts in total" 3 "$(calls)"
    assert_eq "cap: row kept at attempt 3" 3 "$(cut -f1 "$q/.mail-pending")"
    assert_eq "cap: one row only" 1 "$(wc -l < "$q/.mail-pending" | tr -d ' ')"
    assert_eq "cap: every attempt logged" 3 "$(wc -l < "$q/.mail-failed" | tr -d ' ')"
    reset_stub
}

test_retry_skips_other_run() {
    local q; q=$(newq oldrun term_main)
    reset_stub; export ORCA_STUB_RC=1
    ev "$q" stalled ticket=T-3 reason="no beacon" 2>/dev/null
    unset ORCA_STUB_RC; n1_write_frontmatter "$q/queue.md" run_id R2
    local before; before=$(calls)
    retry "$q"
    assert_eq "run_id: other-run row not resent" "$before" "$(calls)"
    assert_eq "run_id: other-run row not re-added" no "$(nonempty "$q/.mail-pending")"
    reset_stub
}

test_undelivered_hint() {
    local q body; q=$(newq hint1 term_main)
    reset_stub; export ORCA_STUB_RC=1
    ev "$q" stalled ticket=T-3 reason="no beacon" 2>/dev/null
    ev "$q" queue_done reason="1 PR" 2>/dev/null
    retry "$q"; retry "$q"
    unset ORCA_STUB_RC; : > "$ORCA_STUB_BODIES"
    ev "$q" ticket_finished ticket=T-7 outcome=merged pr=https://x/pr/7
    body=$(sed '/^--END--$/d' "$ORCA_STUB_BODIES")
    assert_eq "hint: next successful mail names the undelivered events" \
        "n1-queue hint1: T-7 finished: merged https://x/pr/7
undelivered: stalled T-3, queue_done; run /n1:n1-queue --watch hint1" "$body"
    assert_eq "hint: capped rows dropped after the hint" no "$(nonempty "$q/.mail-pending")"
    : > "$ORCA_STUB_BODIES"
    ev "$q" ticket_finished ticket=T-8 outcome=merged pr=https://x/pr/8
    lacks "hint: sent only once" "undelivered:" "$(cat "$ORCA_STUB_BODIES")"
    reset_stub
}

test_final_mail_hints_young_rows() {
    local q body; q=$(newq fin1 term_main)
    reset_stub; export ORCA_STUB_RC=1
    ev "$q" ticket_finished ticket=T-4 outcome=pr pr=https://x/pr/4 2>/dev/null
    assert_eq "final hint: failed pr finish saved at attempt 1" 1 "$(cut -f1 "$q/.mail-pending")"
    unset ORCA_STUB_RC; : > "$ORCA_STUB_BODIES"
    ev "$q" queue_done reason="1 PR"
    body=$(sed '/^--END--$/d' "$ORCA_STUB_BODIES")
    has "final hint: queue_done names the lost ticket_finished" "undelivered: ticket_finished T-4;" "$body"
    assert_eq "final hint: rows dropped after the final mail" no "$(nonempty "$q/.mail-pending")"
    reset_stub
}

test_pending_append_failure_reported() {
    local q err; q=$(newq apf1 term_main)
    reset_stub; export ORCA_STUB_RC=1
    mkdir "$q/.mail-pending"   # append target unwritable
    err=$(ev "$q" worker_owed ticket=T-5 2>&1 >/dev/null)
    has "append failure: reported on stderr" "mail retry row not saved (worker_owed T-5)" "$err"
    reset_stub
}

test_runner_retry_wiring() {
    assert_eq "wiring: runner retries mail in both loops" 2 \
        "$(grep -c 'n1_queue_mail_retry "\$N1_QUEUE_DIR"' "$REPO_ROOT/scripts/n1-queue-run.sh")"
}

test_retry_recovers_work_file() {
    local q; q=$(newq wk1 term_main)
    reset_stub
    local j='{"ts":"2026-01-01T00:00:00Z","event":"worker_owed","ticket":"T-9","run_id":"R1"}'
    printf '1\t%s\n' "$j" > "$q/.mail-pending.work"
    retry "$q"
    assert_eq "work file: interrupted row retried" 1 "$(calls)"
    assert_eq "work file: removed" no "$([ -e "$q/.mail-pending.work" ] && echo yes || echo no)"
    assert_eq "work file: pending empty after delivery" no "$(nonempty "$q/.mail-pending")"
    reset_stub
}

test_escalation_dedupe() {
    reset_stub
    local q; q=$(newq dd1 term_main)
    ev "$q" escalated ticket=T-1 reason="same q"
    ev "$q" escalated ticket=T-1 reason="same q"
    assert_eq "dedupe: identical escalation mailed once" 1 "$(calls)"
    ev "$q" escalated ticket=T-1 reason="other q"
    assert_eq "dedupe: a new question mails" 2 "$(calls)"
    ev "$q" answer_delivered ticket=T-1
    ev "$q" escalated ticket=T-1 reason="other q"
    assert_eq "dedupe: answer_delivered resets, re-ask mails" 3 "$(calls)"
}

test_failed_escalation_retries() {
    local q; q=$(newq rt1 term_main)
    reset_stub; export ORCA_STUB_RC=1
    ev "$q" escalated ticket=T-1 reason="same q" 2>/dev/null
    unset ORCA_STUB_RC
    ev "$q" escalated ticket=T-1 reason="same q"
    assert_eq "retry: failed escalation is mailed again" 2 "$(calls)"
    ev "$q" escalated ticket=T-1 reason="same q"
    assert_eq "retry: delivered escalation stays deduped" 2 "$(calls)"
}

# N1-769 D3: Orca rejects the sender for good; logged once, never retried, dedupe key kept.
SNA_OUT='{"ok":false,"error":{"code":"sender_not_assignee","message":"sender is not the assignee"}}'
test_sender_not_assignee_permanent() {
    local q; q=$(newq sna1 term_main)
    reset_stub; export ORCA_STUB_OUT="$SNA_OUT"
    ev "$q" worker_owed ticket=T-5 2>/dev/null
    retry "$q"
    assert_eq "permanent: sent once, not retried" 1 "$(calls)"
    assert_eq "permanent: one .mail-failed row" 1 "$(wc -l < "$q/.mail-failed" | tr -d ' ')"
    has "permanent: row names the code" "sender_not_assignee" "$(cut -f5 "$q/.mail-failed")"
    assert_eq "permanent: no pending row" no "$(nonempty "$q/.mail-pending")"
    reset_stub
}

test_sender_not_assignee_escalated_keeps_key() {
    local q; q=$(newq sna2 term_main)
    reset_stub; export ORCA_STUB_OUT="$SNA_OUT"
    ev "$q" escalated ticket=T-1 reason="same q" 2>/dev/null
    ev "$q" escalated ticket=T-1 reason="same q" 2>/dev/null
    assert_eq "permanent escalated: identical event not re-mailed" 1 "$(calls)"
    assert_eq "permanent escalated: one .mail-failed row" 1 "$(wc -l < "$q/.mail-failed" | tr -d ' ')"
    has "permanent escalated: dedupe key kept" "T-1" "$(cat "$q/.mail-relayed" 2>/dev/null)"
    reset_stub
}

test_sender_not_assignee_stderr_fallback() {
    local q; q=$(newq sna3 term_main)
    reset_stub; export ORCA_STUB_RC=1 ORCA_STUB_ERR="error: sender_not_assignee"
    ev "$q" stalled ticket=T-3 reason="no beacon" 2>/dev/null
    assert_eq "permanent stderr: no pending row" no "$(nonempty "$q/.mail-pending")"
    assert_eq "permanent stderr: one .mail-failed row" 1 "$(wc -l < "$q/.mail-failed" | tr -d ' ')"
    reset_stub
}

# N1-806: a waking send rejected for a missing Dispatch is re-sent once without --priority high.
NODISP_ERR="error: No active Dispatch belongs to this message sender"
test_no_dispatch_fallback_success() {
    local q; q=$(newq nd1 term_main)
    reset_stub; echo 1 > "$HOME_DIR/fails"; export ORCA_STUB_FAILS="$HOME_DIR/fails" ORCA_STUB_ERR="$NODISP_ERR"
    ev "$q" worker_owed ticket=T-5 2>/dev/null
    assert_eq "no-dispatch: two calls" 2 "$(calls)"
    has "no-dispatch: first call high" "<--priority><high>" "$(sed -n 1p "$ORCA_STUB_LOG")"
    lacks "no-dispatch: second call without priority" "<--priority>" "$(sed -n 2p "$ORCA_STUB_LOG")"
    assert_eq "no-dispatch: no .mail-failed row" no "$(nonempty "$q/.mail-failed")"
    reset_stub
}
test_no_dispatch_fallback_failure() {
    local q; q=$(newq nd2 term_main)
    reset_stub; echo 2 > "$HOME_DIR/fails"; export ORCA_STUB_FAILS="$HOME_DIR/fails" ORCA_STUB_ERR="$NODISP_ERR"
    ev "$q" worker_owed ticket=T-5 2>/dev/null
    retry "$q"
    assert_eq "no-dispatch fail: two calls, retry adds none" 2 "$(calls)"
    assert_eq "no-dispatch fail: one .mail-failed row" 1 "$(wc -l < "$q/.mail-failed" | tr -d ' ')"
    assert_eq "no-dispatch fail: no pending row" no "$(nonempty "$q/.mail-pending")"
    reset_stub
}
test_high_priority_success_unchanged() {
    local q; q=$(newq nd3 term_main)
    reset_stub
    ev "$q" worker_owed ticket=T-5 2>/dev/null
    assert_eq "high ok: one call" 1 "$(calls)"
    has "high ok: keeps priority high" "<--priority><high>" "$(cat "$ORCA_STUB_LOG")"
    reset_stub
}

test_other_error_code_still_retries() {
    local q; q=$(newq sna4 term_main)
    reset_stub; export ORCA_STUB_OUT='{"ok":false,"error":{"code":"timeout","message":"slow"}}'
    ev "$q" worker_owed ticket=T-5 2>/dev/null
    assert_eq "other code: pending row kept for retry" 1 "$(wc -l < "$q/.mail-pending" | tr -d ' ')"
    reset_stub
}

test_record_fail_closed() {
    local q out rc; q=$(newq rc1 term_main)
    mkdir "$q/.mail-relayed"; touch "$q/.mail-relayed/x"; chmod -w "$q/.mail-relayed" "$q"
    out=$(ORCA_TERMINAL_HANDLE=term_main n1_queue_mail_handle_record "$q/queue.md" 2>"$HOME_DIR/err"); rc=$?
    chmod +w "$q" "$q/.mail-relayed"
    assert_eq "record: failed dedupe reset returns 1" 1 "$rc"
    assert_eq "record: failed dedupe reset prints mail:no" mail:no "$out"
    has "record: failed dedupe reset reports on stderr" "cannot reset" "$(cat "$HOME_DIR/err")"
    rm -rf "$q/.mail-relayed"
    chmod -w "$q/queue.md" "$q"
    out=$(ORCA_TERMINAL_HANDLE= n1_queue_mail_handle_record "$q/queue.md" 2>"$HOME_DIR/err"); rc=$?
    chmod +w "$q" "$q/queue.md"
    assert_eq "record: failed clear returns 1" 1 "$rc"
    has "record: failed clear reports on stderr" "cannot clear mail_handle" "$(cat "$HOME_DIR/err")"
}

test_strip_and_cut() {
    reset_stub
    local q long body; q=$(newq sc1 term_main)
    long=$(printf 'x%.0s' $(seq 1 400))
    ev "$q" stalled ticket=T-1 reason=$'bad\x1b[31mred '"$long"
    body=$(sed '/^--END--$/d' "$ORCA_STUB_BODIES")
    lacks "strip: no ESC in the body" $'\x1b' "$body"
    has "strip: control char replaced by a space" "bad [31mred " "$body"
    assert_eq "cut: reason capped at 300" 300 "$(printf '%s' "$body" | sed -E 's/^n1-queue sc1: T-1 may be stalled \((.*)\)$/\1/' | tr -d '\n' | wc -c | tr -d ' ')"
}

test_background_send() {
    reset_stub
    local q start; q=$(newq bg1 term_main)
    export ORCA_STUB_SLEEP=2
    start=$SECONDS
    ORCA_CLI_COMMAND="$STUB" ORCA_TERMINAL_HANDLE=term_coord n1_queue_event "$q/events.jsonl" bg1 R1 halted reason=x
    assert_eq "background: event write does not wait for the send" yes "$([ $((SECONDS - start)) -lt 2 ] && echo yes || echo no)"
    wait
    assert_eq "background: send completed" 1 "$(calls)"
    unset ORCA_STUB_SLEEP
}

# watch <secs> <n1_queue_watch args...> — same helper as tests/test_queue_watch.sh.
watch() {
    local secs="$1"; shift
    timeout "$secs" bash -c 'source "$REPO_ROOT/lib/config.sh"; source "$REPO_ROOT/lib/frontmatter.sh"; source "$REPO_ROOT/lib/queue.sh"; sleep() { [ "$1" = "${poll:-30}" ] && exit 124; command sleep "$@"; }; n1_queue_watch "$@"' _ "$@"
}

test_text_matches_watch() {
    reset_stub
    local q mail seen; q=$(newq par1 term_main)
    ev "$q" escalated ticket=T-1 session=0000abcd reason="Pick A or B"
    ev "$q" escalated ticket=T-2 session=orca:term_w reason="Which DB?"
    printf '{"question":"Which DB?","options":["pg","mysql"],"alternatives":{"pg":"fast"},"recommended":"pg","rationale":"already deployed"}' > "$q/.question-T-10.json"
    ev "$q" escalated ticket=T-10 session=0000abcd reason="Which DB?"
    ev "$q" escalated ticket=T-11 session=orca:term_w reason='{"question":"Ship now?","options":["yes","no"],"rationale":"CI green"}'
    ev "$q" answered ticket=T-1
    ev "$q" stalled ticket=T-3 reason="no beacon 30m"
    ev "$q" worker_stopped ticket=T-4 reason="stopped (errored) exit 2"
    ev "$q" worker_owed ticket=T-5
    ev "$q" ticket_comment ticket=T-6 reason="please rename"
    ev "$q" ticket_finished ticket=T-7 outcome=pr pr=https://x/pr/7 reason="CI green"
    ev "$q" ticket_add_rejected ticket=T-8 reason="blocker-not-in-queue T-9"
    ev "$q" final_pr_merge ticket=S-1 pr=https://x/pull/9 outcome=waits reason="waits: codex-instructions-changed"
    ev "$q" final_pr_merge ticket=S-1 pr=https://x/pull/8 outcome=merged reason="merged"
    ev "$q" halted reason="3 failures"
    mail=$(sed '/^--END--$/d' "$ORCA_STUB_BODIES")
    seen=$(watch 10 "$q" R1 "$$" 0)
    assert_eq "parity: mail bodies equal the watch output" "$seen" "$mail"
    has "parity: question file rendered" "Recommended: pg" "$mail"
    has "parity: packed reason rendered" "  Q: Ship now?" "$mail"
    has "parity: final PR wait mailed with the finish hint" "n1-queue par1: S-1 final PR https://x/pull/9 waits: codex-instructions-changed; review and merge it, then /n1:n1-finish 9" "$mail"
    lacks "parity: merged final PR not mailed" "pull/8" "$mail"
}

test_record_valid() {
    local q out; q=$(newq rec1)
    : > "$q/.mail-relayed"
    out=$(ORCA_TERMINAL_HANDLE=term_main ORCA_CLI_COMMAND="$STUB" n1_queue_mail_handle_record "$q/queue.md")
    assert_eq "record: valid handle prints mail:yes" mail:yes "$out"
    assert_eq "record: handle written" term_main "$(n1_read_frontmatter "$q/queue.md" mail_handle)"
    assert_eq "record: dedupe file reset at launch" no "$([ -e "$q/.mail-relayed" ] && echo yes || echo no)"
}

test_record_invalid() {
    local q out h
    for h in $'term_a\nstep: done' 'term;rm' '' '-term'; do
        q=$(newq rec2 term_stale)
        out=$(ORCA_TERMINAL_HANDLE="$h" ORCA_CLI_COMMAND="$STUB" n1_queue_mail_handle_record "$q/queue.md")
        assert_eq "record: bad handle [$h] prints mail:no" mail:no "$out"
        assert_eq "record: bad handle [$h] clears the key" "" "$(n1_read_frontmatter "$q/queue.md" mail_handle)"
        assert_eq "record: bad handle [$h] keeps step" run "$(n1_read_frontmatter "$q/queue.md" step)"
    done
    q=$(newq rec3)
    out=$(ORCA_TERMINAL_HANDLE=term_main ORCA_CLI_COMMAND="$HOME_DIR/missing" n1_queue_mail_handle_record "$q/queue.md")
    assert_eq "record: no executable CLI prints mail:no" mail:no "$out"
    out=$(unset ORCA_TERMINAL_HANDLE; ORCA_CLI_COMMAND="$STUB" n1_queue_mail_handle_record "$q/queue.md")
    assert_eq "record: no handle env prints mail:no" mail:no "$out"
}

test_record_resume() {
    local q; q=$(newq rec4 term_old)
    ORCA_TERMINAL_HANDLE=term_new ORCA_CLI_COMMAND="$STUB" n1_queue_mail_handle_record "$q/queue.md" >/dev/null
    assert_eq "resume: another session re-records its handle" term_new "$(n1_read_frontmatter "$q/queue.md" mail_handle)"
    (unset ORCA_TERMINAL_HANDLE; n1_queue_mail_handle_record "$q/queue.md" >/dev/null)
    assert_eq "resume: non-Orca session clears the handle" "" "$(n1_read_frontmatter "$q/queue.md" mail_handle)"
}

test_status_line() {
    local q; q=$(newq st1)
    assert_eq "status: no handle prints nothing" "" "$(n1_queue_mail_status "$q/queue.md")"
    n1_write_frontmatter "$q/queue.md" mail_handle term_main
    assert_eq "status: handle, no failures" "Mail: session term_main; no send failures" "$(n1_queue_mail_status "$q/queue.md")"
    printf '2026-12-08T10:00:00Z\tescalated\tT-1\t1\n2026-12-08T10:01:00Z\thalted\t\t127\n' > "$q/.mail-failed"
    assert_eq "status: failures counted, last named" \
        "Mail: session term_main; 2 send failure(s), last 2026-12-08T10:01:00Z halted  (events.jsonl keeps every event)" \
        "$(n1_queue_mail_status "$q/queue.md")"
    n1_write_frontmatter "$q/queue.md" mail_handle 'bad;handle'
    assert_eq "status: invalid handle prints nothing" "" "$(n1_queue_mail_status "$q/queue.md")"
}

test_shared_mail_defs() {
    has "shared defs: queue.sh sources mail-text.sh" 'mail-text.sh' "$(cat "$REPO_ROOT/lib/queue.sh")"
    lacks "shared defs: QRENDER no longer defined in queue.sh" "_N1_QUEUE_QRENDER='" "$(cat "$REPO_ROOT/lib/queue.sh")"
    has "shared defs: QRENDER defined in mail-text.sh" "_N1_QUEUE_QRENDER='" "$(cat "$REPO_ROOT/lib/mail-text.sh" 2>/dev/null)"
    assert_eq "shared defs: handle check delegates" 0 "$(_n1_queue_mail_ok_handle term_1; echo $?)"
    assert_eq "shared defs: bad handle rejected" 1 "$(_n1_queue_mail_ok_handle 'a b'; echo $?)"
}

test_record_valid
test_record_invalid
test_record_resume
test_status_line
test_type_table
test_send_argv
test_priority_argv
test_no_handle_no_mail
test_one_finished_mail_per_ticket
test_silent_events
test_send_failure
test_failure_reason
test_owed_retry_delivers
test_non_waking_no_retry
test_escalated_not_pending
test_retry_cap
test_retry_skips_other_run
test_undelivered_hint
test_final_mail_hints_young_rows
test_pending_append_failure_reported
test_runner_retry_wiring
test_retry_recovers_work_file
test_escalation_dedupe
test_failed_escalation_retries
test_sender_not_assignee_permanent
test_sender_not_assignee_escalated_keeps_key
test_sender_not_assignee_stderr_fallback
test_no_dispatch_fallback_success
test_no_dispatch_fallback_failure
test_high_priority_success_unchanged
test_other_error_code_still_retries
test_record_fail_closed
test_strip_and_cut
test_background_send
test_text_matches_watch
test_shared_mail_defs

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
