#!/usr/bin/env bash
# Tests for N1-728: a handed-off n1-start run mails the starting session (lib/notify.sh), the question interception
# in hooks/notify-question.sh, and the skill/lib wiring. The Orca CLI is a stub that logs argv and --body values.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAIL=0
assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then echo "PASS: $label"; PASS=$((PASS+1))
    else echo "FAIL: $label (expected=[$expected] actual=[$actual])"; FAIL=$((FAIL+1)); fi
}
has()   { case "$3" in *"$2"*) assert_eq "$1" yes yes ;; *) assert_eq "$1" yes "no: $3" ;; esac; }
lacks() { case "$3" in *"$2"*) assert_eq "$1" absent "present: $3" ;; *) assert_eq "$1" absent absent ;; esac; }
exists() { [ -e "$1" ] && echo yes || echo no; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export N1_HOME="$T/home" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" N1_SESSION_ID=sessA N1_NOTIFY_SYNC=1
mkdir -p "$N1_HOME/memory/T-1"; echo '{}' > "$N1_HOME/config.json"
printf -- '---\nstep: plan\npr_url: https://github.com/o/r/pull/7\n---\n' > "$N1_HOME/memory/T-1/overview.md"
unset N1_HEADLESS N1_QUEUE_RUN_ID N1_RUN_ID
: "${ID:=}"; export ID
source "$REPO_ROOT/lib/config.sh"
declare -F n1_orca >/dev/null || source "$REPO_ROOT/lib/host.sh"
source "$REPO_ROOT/lib/frontmatter.sh"
source "$REPO_ROOT/lib/notify.sh"

# Stub Orca CLI: one argv line per call in $STUB_LOG (args wrapped in <>), each --body value as a record in
# $STUB_BODIES (records end with "--END--"). send prints $STUB_SEND (default: a receipt with message id msg_q1),
# check prints the file $STUB_CHECK. Exits $STUB_RC.
STUB="$T/orca"; LOG="$T/orca.log"; BODIES="$T/bodies"
cat > "$STUB" <<'EOF'
#!/usr/bin/env bash
printf '<%s>' "$@" | tr '\n' ' ' >> "$STUB_LOG"; echo >> "$STUB_LOG"
prev=""; for a in "$@"; do [ "$prev" = --body ] && printf '%s\n--END--\n' "$a" >> "$STUB_BODIES"; prev="$a"; done
case "$1 $2" in
  "status --json") echo '{"ok":true,"result":{"runtime":{"reachable":true}}}' ;;
  "agent launch") echo '{"ok":true,"result":{"handle":"term_new"}}' ;;
  "orchestration send") if [ -n "${STUB_SEND:-}" ]; then echo "$STUB_SEND"; else echo '{"ok":true,"result":{"message":{"id":"msg_q1"},"mutation":{}}}'; fi ;;
  "orchestration check") cat "${STUB_CHECK:-/dev/null}" ;;
  *) echo '{"ok":true,"result":{}}' ;;
esac
exit "${STUB_RC:-0}"
EOF
chmod +x "$STUB"
export STUB_LOG="$LOG" STUB_BODIES="$BODIES" ORCA_CLI_COMMAND="$STUB" ORCA_TERMINAL_HANDLE=term_run
reset() { : > "$LOG"; : > "$BODIES"; unset STUB_RC STUB_SEND STUB_CHECK; }
calls() { [ -s "$LOG" ] && wc -l < "$LOG" | tr -d ' ' || echo 0; }
D="$N1_HOME/memory/T-1"

test_write_handle() {
    rm -f "$D/.notify-handle"
    ORCA_TERMINAL_HANDLE=term_start n1_notify_write_handle T-1
    assert_eq "write: valid handle recorded" term_start "$(cat "$D/.notify-handle" 2>/dev/null)"
    ORCA_TERMINAL_HANDLE='bad handle;x' n1_notify_write_handle T-1
    assert_eq "write: invalid handle removes the file" no "$(exists "$D/.notify-handle")"
    N1_HEADLESS=1 ORCA_TERMINAL_HANDLE=term_start n1_notify_write_handle T-1
    assert_eq "write: headless writes none" no "$(exists "$D/.notify-handle")"
    N1_QUEUE_RUN_ID=q1 ORCA_TERMINAL_HANDLE=term_start n1_notify_write_handle T-1
    assert_eq "write: queue run writes none" no "$(exists "$D/.notify-handle")"
    ORCA_CLI_COMMAND= ORCA_TERMINAL_HANDLE=term_start n1_notify_write_handle T-1
    assert_eq "write: non-Orca writes none" no "$(exists "$D/.notify-handle")"
    assert_eq "write: bad ticket id -> rc 0" 0 "$(ORCA_TERMINAL_HANDLE=term_start n1_notify_write_handle '../x'; echo $?)"
}

test_read_handle() {
    printf 'term_start\n' > "$D/.notify-handle"
    assert_eq "read: valid" term_start "$(n1_notify_handle T-1)"
    assert_eq "read: own terminal ignored" "" "$(ORCA_TERMINAL_HANDLE=term_start n1_notify_handle T-1)"
    assert_eq "read: headless ignored" "" "$(N1_HEADLESS=1 n1_notify_handle T-1)"
    assert_eq "read: queue run ignored" "" "$(N1_QUEUE_RUN_ID=q1 n1_notify_handle T-1)"
    printf 'x y\n' > "$D/.notify-handle"
    assert_eq "read: invalid content ignored" "" "$(n1_notify_handle T-1)"
}

test_step_mail_points() {
    printf 'term_start\n' > "$D/.notify-handle"; rm -f "$D/.notify-failed"
    reset; n1_notify_step T-1 plan success
    has "step: plan end is passive" "<--to><term_start><--type><status>" "$(cat "$LOG")"
    has "step: from the run's terminal" "<--from><term_run>" "$(cat "$LOG")"
    reset; n1_notify_step T-1 pr success
    has "step: PR created wakes" "<--type><escalation>" "$(cat "$LOG")"
    has "step: PR mail names the PR" "PR created https://github.com/o/r/pull/7" "$(cat "$BODIES")"
    reset; n1_notify_step T-1 pr skipped
    has "step: pr skipped is passive" "<--type><status>" "$(cat "$LOG")"
    lacks "step: pr skipped is not PR created" "PR created" "$(cat "$BODIES")"
    reset; n1_notify_step T-1 ci skipped
    has "step: ci skipped is passive" "<--type><status>" "$(cat "$LOG")"
    reset; n1_notify_step T-1 ci success
    has "step: CI end (run end) wakes" "<--type><escalation>" "$(cat "$LOG")"
    reset; n1_notify_step T-1 review escalated
    has "step: escalated wakes" "<--type><escalation>" "$(cat "$LOG")"
    has "step: failure text" "needs attention" "$(cat "$BODIES")"
    reset; n1_notify_step T-1 qa failed
    has "step: failed wakes" "<--type><escalation>" "$(cat "$LOG")"
    reset; assert_eq "step: send failure -> rc 0" 0 "$(STUB_RC=1 n1_notify_step T-1 plan success; echo $?)"
    assert_eq "step: send failure recorded" 1 "$(wc -l < "$D/.notify-failed" | tr -d ' ')"
    rm -f "$D/.notify-handle"; reset; n1_notify_step T-1 pr success
    assert_eq "step: no handle -> no send" 0 "$(calls)"
    printf 'term_start\n' > "$D/.notify-handle"; reset
    N1_HEADLESS=1 n1_notify_step T-1 pr success
    assert_eq "step: headless -> no send" 0 "$(calls)"
}

test_end() {
    printf 'term_start\n' > "$D/.notify-handle"; printf 'msg_q9\n' > "$D/.notify-pending"
    reset; n1_notify_end T-1
    has "end: wake mail" "<--type><escalation>" "$(cat "$LOG")"
    has "end: text" "run finished" "$(cat "$BODIES")"
    assert_eq "end: handle removed" no "$(exists "$D/.notify-handle")"
    assert_eq "end: pending removed" no "$(exists "$D/.notify-pending")"
    reset; n1_notify_end T-1
    assert_eq "end: no handle -> no send" 0 "$(calls)"
}

test_handoff_mail() {
    printf 'term_start\n' > "$D/.notify-handle"
    reset; assert_eq "handoff mail: yes when replies wake" mail:yes "$(_N1_NOTIFY_REPLY_WAKES=1 ORCA_TERMINAL_HANDLE=term_start n1_notify_handoff_mail T-1 'ws-1')"
    has "handoff mail: status to the handle" "<--to><term_start><--type><status>" "$(cat "$LOG")"
    reset; assert_eq "handoff mail: send failure -> no" mail:no "$(_N1_NOTIFY_REPLY_WAKES=1 STUB_RC=1 ORCA_TERMINAL_HANDLE=term_start n1_notify_handoff_mail T-1 ws-1)"
    reset; assert_eq "handoff mail: default (probe FAIL) -> no" mail:no "$(ORCA_TERMINAL_HANDLE=term_start n1_notify_handoff_mail T-1 ws-1)"
    reset; assert_eq "handoff mail: D8 -> no" mail:no "$(_N1_NOTIFY_REPLY_WAKES=0 ORCA_TERMINAL_HANDLE=term_start n1_notify_handoff_mail T-1 ws-1)"
    assert_eq "handoff mail: D8 -> no send" 0 "$(calls)"
    reset; assert_eq "handoff mail: queue run -> no" mail:no "$(_N1_NOTIFY_REPLY_WAKES=1 N1_QUEUE_RUN_ID=q1 n1_notify_handoff_mail T-1 ws-1)"
    assert_eq "handoff mail: queue run -> no send" 0 "$(calls)"
    reset; assert_eq "handoff mail: headless -> no" mail:no "$(N1_HEADLESS=1 n1_notify_handoff_mail T-1 ws-1)"
    rm -f "$D/.notify-handle"
    reset; assert_eq "handoff mail: no handle -> no" mail:no "$(n1_notify_handoff_mail T-1 ws-1)"
    assert_eq "handoff mail: no handle -> no send" 0 "$(calls)"
}

test_starter_reply() {
    reset; local out
    out=$(n1_notify_reply msg_q1 $'Postgres‮')
    assert_eq "reply: replied" replied:msg_q1 "$out"
    has "reply: argv, stripped body" "<orchestration><reply><--id><msg_q1><--body><Postgres >" "$(cat "$LOG")"
    reset; assert_eq "reply: bad id -> rc 1" 1 "$(n1_notify_reply 'a b' x >/dev/null 2>&1; echo $?)"
    assert_eq "reply: bad id -> no call" 0 "$(calls)"
    reset; assert_eq "reply: empty answer -> rc 1" 1 "$(n1_notify_reply msg_q1 '' >/dev/null 2>&1; echo $?)"
    reset; assert_eq "reply: send failure -> rc 1" 1 "$(STUB_RC=1 n1_notify_reply msg_q1 x >/dev/null 2>&1; echo $?)"
}

test_inbox() {
    cat > "$T/inbox.json" <<'EOF'
{"ok":true,"result":{"messages":[{"id":"msg_7","type":"question","subject":"n1-run T-1: needs you","body":"T-1 needs you:\n  Q: Pick?‮"}]}}
EOF
    reset; local out; out=$(STUB_CHECK="$T/inbox.json" n1_notify_inbox)
    assert_eq "inbox: one stripped row" $'question\tmsg_7\tn1-run T-1: needs you\tT-1 needs you:   Q: Pick? ' "$out"
}

# --- run ---
for t in $(declare -F | awk '{print $3}' | grep '^test_'); do "$t"; done
echo "test_notify: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
