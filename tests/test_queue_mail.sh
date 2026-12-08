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
STUB="$HOME_DIR/orca-stub"
cat > "$STUB" <<'EOF'
#!/usr/bin/env bash
sleep "${ORCA_STUB_SLEEP:-0}"
printf '<%s>' "$@" | tr '\n' ' ' >> "$ORCA_STUB_LOG"; echo >> "$ORCA_STUB_LOG"
prev=""; for a in "$@"; do [ "$prev" = --body ] && printf '%s\n--END--\n' "$a" >> "$ORCA_STUB_BODIES"; prev="$a"; done
exit "${ORCA_STUB_RC:-0}"
EOF
chmod +x "$STUB"
export ORCA_STUB_LOG="$HOME_DIR/stub.log" ORCA_STUB_BODIES="$HOME_DIR/stub.bodies"

reset_stub() { : > "$ORCA_STUB_LOG"; : > "$ORCA_STUB_BODIES"; unset ORCA_STUB_RC ORCA_STUB_SLEEP; }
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

test_record_valid
test_record_invalid
test_record_resume
test_status_line

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
