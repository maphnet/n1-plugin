#!/usr/bin/env bash
# N1 queue runner — sequential batch executor for n1-queue (Claude Code background sessions).
# Usage: n1-queue-run.sh <queue.md>
set -uo pipefail

N1_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export N1_ROOT
: "${CLAUDE_PLUGIN_ROOT:=$N1_ROOT}"; export CLAUDE_PLUGIN_ROOT
source "$N1_ROOT/lib/config.sh"
source "$N1_ROOT/lib/frontmatter.sh"
source "$N1_ROOT/lib/queue.sh"
source "$N1_ROOT/lib/orca-queue.sh"

QUEUE="$1"
[ -f "$QUEUE" ] || { echo "queue file not found: $QUEUE" >&2; exit 1; }

# --- Run ID ------------------------------------------------------------------
RUN_ID=$(n1_read_frontmatter "$QUEUE" run_id)
if [ -z "$RUN_ID" ]; then
    RUN_ID=$(date -u +%Y%m%dT%H%M%SZ)
    n1_write_frontmatter "$QUEUE" run_id "$RUN_ID"
fi

# --- Busy guard --------------------------------------------------------------
# Frontmatter pid (older runners, and what --status reads) plus an atomic lock (N1-82): a noclobber
# create fails when the file exists, so two runners started together cannot both pass (the old
# check-then-write could). Portable to Git Bash/MSYS, where ln -s is unreliable. The pid is written to a
# private mktemp file and published with a hard link, which fails when the lock exists: the lock is never
# visible empty. A dead holder's lock is reclaimed by renaming it away and verifying the renamed file is the
# stale one we judged (a different pid means another runner reclaimed first: put it back and exit).
EXISTING_PID=$(n1_read_frontmatter "$QUEUE" pid)
if n1_queue_runner_alive "$EXISTING_PID" "$QUEUE"; then
    echo "queue already running (pid $EXISTING_PID)"
    exit 3
fi
LOCK="$QUEUE.lock"
take_lock() {
    local t rc; t=$(mktemp "$LOCK.XXXXXX") || return 1
    printf '%s\n' "$$" > "$t" && ln "$t" "$LOCK" 2>/dev/null; rc=$?
    rm -f "$t"; return $rc
}
if ! take_lock; then
    EXISTING_PID=$(cat "$LOCK" 2>/dev/null)
    if n1_queue_runner_alive "$EXISTING_PID" "$QUEUE"; then
        echo "queue already running (pid $EXISTING_PID)"
        exit 3
    fi
    gone=$(mktemp "$LOCK.XXXXXX") || exit 3
    if mv -f "$LOCK" "$gone" 2>/dev/null; then
        if [ "$(cat "$gone" 2>/dev/null)" != "$EXISTING_PID" ]; then
            ln "$gone" "$LOCK" 2>/dev/null
            rm -f "$gone"
            echo "queue already running (lock reclaimed by another runner)"
            exit 3
        fi
    fi
    rm -f "$gone"
    take_lock || { echo "queue already running (lock taken)"; exit 3; }
fi
# n1_queue_close marks <queue dir>/.closing before its final liveness check; a runner that took the lock after that must not start.
[ ! -d "$(dirname -- "$QUEUE")/.closing" ] || { echo "queue is being closed"; exit 3; }
# N1-344: n1_queue_retry claims <queue dir>/.retrying before its liveness checks and holds it through its writes. A runner
# that took the lock after that must not start; it drops its own lock (no EXIT trap yet) so the next --run is not blocked.
if n1_queue_retrying "$(dirname -- "$QUEUE")"; then
    [ "$(cat "$LOCK" 2>/dev/null)" != "$$" ] || rm -f "$LOCK"
    echo "queue is being retried; start again in a moment"; exit 3
fi
# N1-333: exit trace. TERM/HUP/INT, or any exit while step is still run, leaves one runner.log line and one
# queue_interrupted event (n1_queue_note_interrupt); halt_now and the normal end set step first and stay silent.
# step and pid are kept for resume. nap() makes the poll sleeps interruptible; SIGKILL
# leaves no trace (the session-start digest and --status flag that case from the dead pid).
INTERRUPT_NOTED=""
# Interruptible sleep: `wait` returns at once when a trapped signal arrives, so the trap runs without the poll delay.
nap() { sleep "$1" & NAP_PID=$!; wait "$NAP_PID" || true; NAP_PID=""; }
note_interrupt() { [ -n "$INTERRUPT_NOTED" ] && return 0; INTERRUPT_NOTED=1; n1_queue_note_interrupt "$QUEUE" "$1"; }
on_exit() {
    local rc=$?
    note_interrupt "exit rc=$rc"
    [ -n "${NAP_PID:-}" ] && kill "$NAP_PID" 2>/dev/null
    [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] && rm -f "$LOCK"
    return 0
}
trap on_exit EXIT
trap 'note_interrupt "signal TERM"; exit 143' TERM
trap 'note_interrupt "signal HUP"; exit 129' HUP
trap 'note_interrupt "signal INT"; exit 130' INT
n1_write_frontmatter "$QUEUE" pid "$$"
n1_write_frontmatter "$QUEUE" step run

TIMEOUT_SECS=$(( $(n1_queue_val subtaskTimeoutMinutes) * 60 ))
STALL_SECS=$(( $(n1_queue_val stallMinutes) * 60 ))   # N1-315: Orca live-but-silent threshold (info notice only); 0 disables
# Shared grace limit: consecutive unreadable-agents-list polls (halts the run) and
# consecutive missing-from-list polls for one session (fails that row).
BG_POLL_GRACE=10
# N1-333: a launched Orca worker that Orca marks terminal_missing and that is not live is a ghost once its .launch-<n>
# marker is older than this (fixed 5 min, no config key).
GHOST_GRACE_SECS=300
CONSECUTIVE_FAIL=0
# N1-267: last counted strike (reason, epoch). Orca only: a subtask-timeout within STRIKE_WINDOW seconds of the last counted one
# shares one cause (a usage-limit wait, an outage) and adds no strike.
STRIKE_REASON="" STRIKE_AT=0 STRIKE_WINDOW=300
# N1-268: set (to the halt reason) when a halt arrives while run_orca still owns unsettled workers: launches stop,
# supervision goes on, and the final halt runs once the loop ends. ORCA_LOOP is 1 inside run_orca.
HALT_DRAIN="" ORCA_LOOP=""
QUEUE_ID=$(n1_read_frontmatter "$QUEUE" queue_id)
QUEUE_ID="${QUEUE_ID:-queue}"
# Tag mode: children release the tag on handoff (NP-199). N1-440: queue_id carries a per-plan suffix, so the
# tag is the frontmatter `tag`; plans saved before N1-440 have none and their queue_id is the tag.
N1_QUEUE_TAG=""
if [ "$(n1_read_frontmatter "$QUEUE" mode)" = tag ]; then
    N1_QUEUE_TAG=$(n1_read_frontmatter "$QUEUE" tag)
    N1_QUEUE_TAG="${N1_QUEUE_TAG:-$QUEUE_ID}"
fi
export N1_QUEUE_TAG

# Absolute queue dir: children read their plan-time ## Decisions row from here (NP-203).
# Unconditional (tag and story mode); story-mode children may run under a different N1_HOME.
N1_QUEUE_DIR=$(cd "$(dirname "$QUEUE")" && pwd)
export N1_QUEUE_DIR

strip_pid() {
    local tmp; tmp=$(mktemp "${QUEUE}.XXXXXX")
    awk 'NR==1 && /^---$/ { in_fm=1; print; next }
         in_fm && /^---$/ { in_fm=0; print; next }
         in_fm && /^pid:/ { next }
         { print }' "$QUEUE" > "$tmp" && mv "$tmp" "$QUEUE" || { rm -f "$tmp"; false; }
}

EVENTS="$(dirname "$QUEUE")/events.jsonl"
# ponytail: STARTED_AT/PARKED are in-memory; after a runner crash-restart duration_s is null and
# a re-parked ticket may report twice. Persist them in queue.md if that ever matters.
declare -a STRUCK=() STARTED_AT=() PARKED=() DRAIN=() DRAIN_ESCALATED=()

ev() { n1_queue_event "$EVENTS" "$QUEUE_ID" "$RUN_ID" "$@"; }
# N1-676 D3: merge poll interval; N1_QUEUE_TEST_MERGE_POLL_SECS is a test-only override.
MERGE_POLL_SECS=300; [[ "${N1_QUEUE_TEST_MERGE_POLL_SECS:-}" =~ ^[0-9]+$ ]] && MERGE_POLL_SECS=$N1_QUEUE_TEST_MERGE_POLL_SECS
LAST_MERGE_POLL=0
# N1-868: low host memory check interval; N1_QUEUE_TEST_LOWMEM_SECS is a test-only override.
LOWMEM_SECS=600; [[ "${N1_QUEUE_TEST_LOWMEM_SECS:-}" =~ ^[0-9]+$ ]] && LOWMEM_SECS=$N1_QUEUE_TEST_LOWMEM_SECS
LAST_LOWMEM=0
# N1-753: bounded end-of-run wait for the n1-clean sessions this run launched (clean_wait); N1_QUEUE_TEST_CLEAN_WAIT_SECS
# is a test-only override of the timeout (poll 1 s).
CLEAN_WAIT_SECS=300 CLEAN_POLL_SECS=5 CLEAN_LEFT=""
[[ "${N1_QUEUE_TEST_CLEAN_WAIT_SECS:-}" =~ ^[0-9]+$ ]] && { CLEAN_WAIT_SECS=$N1_QUEUE_TEST_CLEAN_WAIT_SECS; CLEAN_POLL_SECS=1; }
hb_rebase() {   # N1-315: <ticket> — a wait the worker cannot beacon through (parked question, usage limit) must not age its beacon
    local p=-
    IFS=$'\t' read -r _ p 2>/dev/null < "$N1_QUEUE_DIR/.hb-$1" || p=-
    printf '%s\t%s\n' "$(date +%s)" "${p:--}" > "$N1_QUEUE_DIR/.hb-$1"; rm -f "$N1_QUEUE_DIR/.stall-$1"
}

# ask_answered_here <ticket> <n1home> — N1-676 D1: exit 0 when an Orca worker parked on a question shows a commit or a
# ticket-memory write at least 60 s after its .ask-<ticket> marker: the user answered in the worker's own session.
# Activity inside the first 60 s (the runner's own writes around the park) never counts; open subagents never count.
ask_answered_here() {
    local m age
    m=$(stat -c %Y "$N1_QUEUE_DIR/.ask-$1" 2>/dev/null || stat -f %m "$N1_QUEUE_DIR/.ask-$1" 2>/dev/null) || return 1
    [[ "$m" =~ ^[0-9]+$ ]] || return 1
    age=$(( $(date +%s) - m ))
    [ "$age" -gt 60 ] || return 1
    n1_queue_recent_activity "$2" "$1" "$((age - 60))" nosub
}

# ev_resumed <ticket> <session> — N1-676 D2: a parked bg child seen working again. When the event log holds an
# answer_delivered after the ticket's last escalated (n1_queue_answer's relay) it is the silent unblocked; otherwise the
# user answered in the child's own session: answered. The log, not the relay marker age: a late tick must not flip it.
ev_resumed() {
    if _n1_queue_answer_relayed "$EVENTS" "$RUN_ID" "$1"; then ev unblocked ticket="$1" session="$2"
    else ev answered ticket="$1" session="$2" reason=worktree; fi
}

# escalate <ticket> <n1-home> [session-state] — escalated event. session-state "stopped" means
# the bg session is draining (success-path finalize; stopped once idle): the event gets outcome=terminal.
# N1-60: when the child has mirrored a question to .question-<ticket>.json, that file's full
# content (question/options/recommended/rationale) is packed into the event's reason field so
# it survives the file's later removal by n1_queue_answer/the child on resume. events.jsonl's
# reason field is already free text; this just widens what it can hold, as JSON, via jq -c.
# N1-359: optional 4th arg = fallback reason (the Orca subject; N1-622: or the Orca question text) used when overview.md
# has no ## Escalations entry.
escalate() {
    local sid q qfile qfull reason mark key fb ws ws_step
    sid=$(n1_queue_session_id "$QUEUE" "$1")
    # N1-241: newest entry, so an appended entry changes the reason and the watch dedupe relays it.
    q=$(n1_queue_escalation_text "$2/memory/$1/overview.md" last)
    fb=""
    [ -z "$q" ] && [ -n "${4:-}" ] && fb=1
    q="${q:-${4:-}}"   # N1-359: no overview entry -> caller's fallback; also keys the dedupe marker below
    reason="$q"
    # SEC-2: the untrusted Orca subject must never render as a packed question (watch shows --answer + Recommended
    # for object-shaped reasons); only the $qfull path below may produce one.
    if [ -n "$fb" ] && jq -e 'type == "object"' >/dev/null 2>&1 <<<"$reason"; then reason="orca: $reason"; fi
    case "$1" in
        ''|*[!A-Za-z0-9_-]*) qfile="" mark="" ;;
        *) qfile="$N1_QUEUE_DIR/.question-$1.json" mark="$N1_QUEUE_DIR/.esc-reason-$1" ;;
    esac
    if [ -n "$qfile" ] && [ -f "$qfile" ]; then
        # SEC-1/CR-2/N1-60-follow-up: cap each field so the packed reason stays far
        # under execve's per-arg limit (128 KiB) however large the mirrored question
        # file is. Control/format chars are stripped before capping (same class the
        # watch reader already strips at render time, lib/queue.sh) so a field full of
        # single-byte control chars can't 6x-expand via \uXXXX JSON escaping. A second
        # hard check rebuilds with a much smaller per-field cap if the first pass (at
        # the normal 2000-char cap) still exceeds a 32 KiB budget — covers 4-byte UTF-8
        # (emoji) content, which isn't a control char and isn't escaped by jq.
        qfull=$(jq -cn '
            def strip: tostring | gsub("[\u0000-\u001f\u007f-\u009f\u200e\u200f\u2028\u2029\u202a-\u202e\u2066-\u2069\u061c\u00ad\u200b-\u200d\u2060-\u2064\ufeff\\x{E0000}-\\x{E007F}]"; " ");
            def build($src; $n): $src | objects | {
                question: (.question // "" | strip | .[:$n]),
                options: ((.options // []) | arrays | .[:10] | map(strip | .[:$n])),
                recommended: (.recommended // "" | strip | .[:$n]),
                rationale: (.rationale // "" | strip | .[:$n])
            } + (if (.alternatives | type) == "object" and (.alternatives | length) > 0
                 then {alternatives: (.alternatives | to_entries | .[:10]
                       | map({key: (.key | strip | .[:$n]), value: (.value | strip | .[:$n])}) | from_entries)}
                 else {} end);
            (input) as $src
            | (build($src; 2000)) as $full
            | if ($full | tojson | utf8bytelength) > 32768 then build($src; 200) else $full end
        ' "$qfile" 2>/dev/null)
        [ -n "$qfull" ] && reason="$qfull"
    fi
    # N1-241: one escalation per ticket+reason. Park, finalize, drain and a crash-restart can all
    # reach here for the same pending stop; the marker is cleared on launch, unblock, new question,
    # drain re-arm and --answer, so a genuinely new or re-asked escalation still fires. A failed
    # marker write only risks a duplicate, never a lost escalation. The marker keys on the stable
    # overview text $q, not the packed reason (the mirrored question file is gone by drain time).
    # A crash between the marker write and the emit would lose that escalation (accepted).
    # SEC-1: the key also holds the state argument and a checksum of the whole ## Escalations
    # section, so a terminal stop or any appended entry re-arms the alert.
    key="${3:-}"$'\t'"$q"$'\t'$(awk '/^## Escalations/{f=1;next} /^## /{f=0} f' "$2/memory/$1/overview.md" 2>/dev/null | cksum)
    if [ -n "$mark" ] && [ -f "$mark" ] && [ "$(cat "$mark" 2>/dev/null)" = "$key" ]; then
        return 0
    fi
    [ -n "$mark" ] && { printf '%s' "$key" > "$mark"; } 2>/dev/null || true
    # N1-675: flag the child's Orca worktree unread (Orca runs only: ORCA_RUN is empty on the bg path, whose overviews may still carry an Orca-owned workspace_path). Best effort:
    # n1_orca_sync returns 0 without the Orca CLI or an Orca-owned checkout; the dedupe above makes it one mark per escalation.
    ws=$(n1_read_frontmatter "$2/memory/$1/overview.md" workspace_path 2>/dev/null) || ws=""
    if [ -n "${ORCA_RUN:-}" ] && [ -n "$ws" ] && [ -d "$ws" ]; then
        ws_step=$(n1_read_frontmatter "$2/memory/$1/overview.md" step 2>/dev/null) || ws_step=""
        ( cd "$ws" && n1_orca_sync "waiting: ${ws_step:-answer}" --unread ) >/dev/null 2>&1 || true
    fi
    if [ "${3:-}" = "stopped" ]; then
        ev escalated ticket="$1" session="$sid" reason="$reason" outcome=terminal
    else
        ev escalated ticket="$1" session="$sid" reason="$reason"
    fi
}

# release_backstop — NP-199: fires the automatic tag-release backstop (tag mode only,
# only when a row still needs releasing) so a failed/escalated/halted-strike ticket's
# tag is released even when nobody runs --status. Best-effort, blocking: nothing waits
# on this runner process once it reaches here (run.md already ended the interactive
# turn right after launching it).
release_backstop() {
    [ "$(n1_read_frontmatter "$QUEUE" mode)" = tag ] || return 0
    [ -n "$(n1_queue_release_rows "$QUEUE")" ] || return 0
    local rel_repo rel_log
    rel_repo=$(awk -F'|' '{gsub(/^[[:space:]]+|[[:space:]]+$/,"",$5)} $2 ~ /^[0-9]+$/ {print $5; exit}' "$QUEUE")
    rel_log="$(dirname "$QUEUE")/release.$RUN_ID.log"
    timeout -k 30 300 bash -c "$(n1_queue_release_cmd "$QUEUE_ID" "$rel_repo" "$rel_log")" >>"$rel_log" 2>&1 || true
}

# halt_now <message> — record and stop the runner (exit 2).
halt_now() {
    n1_write_frontmatter "$QUEUE" step halted
    n1_queue_add_reject_all "$QUEUE" queue-halted   # N1-617: staged --add rows never run in a halted queue
    ev halted reason="$1"
    release_backstop
    echo "$1"
    drain_wait
    strip_pid
    exit 2
}

# halt <message> — N1-268: inside run_orca with workers in flight (rows in-progress/awaiting-human, or OWED from
# run_orca's dynamic scope), stop launching but keep supervising (questions, settle, merged recording); step stays
# run and the halted event (which ends the session watch) waits for halt_now after the loop. Idempotent.
halt() {
    if [ -n "$ORCA_LOOP" ] && { [ -n "$(n1_queue_pending_rows "$QUEUE" 'in-progress|awaiting-human')" ] || [ -n "${OWED// /}" ]; }; then
        [ -n "$HALT_DRAIN" ] && return 0
        HALT_DRAIN="$1"
        ev halt_draining reason="$1"
        echo "$1 (supervising live workers until they finish or are stopped)"
        return 0
    fi
    halt_now "$1"
}

ev queue_started

# finalize <num> <ticket> <repo> <n1-home> <model> <outcome> <exit> [reason] [pr-url] [nodefer]
# Records a terminal outcome: Runs + Plan rows, defer-once, three-strikes (may exit 2).
finalize() {
    local NUM="$1" TICKET="$2" REPO="$3" N1H="$4" MODEL="$5" OUTCOME="$6" EXIT="$7" REASON="${8:-}" PR_FOUND="${9:-}"
    local NODEFER="${10:-}"
    local OVERVIEW="$N1H/memory/$TICKET/overview.md" EXISTING_REASON PR_URL="" NEXT_NUM TITLE EV_OUTCOME="$OUTCOME" DUR=""
    # NP-216 AC3 safety net: every failed/deferred Runs row must carry a non-empty
    # reason. Call sites should already pass one; this is the last line of defense.
    [ "$OUTCOME" = "failed" ] && [ -z "$REASON" ] && REASON="unspecified-failure"
    # N1-362: a verified obsolete-ticket escalation (Headless Guard marker, no PR, no diff) gets Reason obsolete, which
    # releases overlap/held successors (lib/queue.sh n1_queue_ticket_obsolete) and adds no strike. Fails closed.
    [ "$OUTCOME" = "escalated" ] && [ -z "$REASON" ] && n1_queue_child_obsolete "$TICKET" "$N1H" "$REPO" "${STARTED_AT[NUM]:-}" && REASON="obsolete"
    # N1-240: snapshot the escalation state chain_finish needs before the files below are removed.
    CHAIN_ESC=""
    chain_child_escalated "$TICKET" "$N1H" && CHAIN_ESC="$TICKET"
    # Persist it too: a runner restart loses CHAIN_ESC and the question files are removed below.
    if [ -n "$CHAIN_ESC" ]; then : > "$N1_QUEUE_DIR/.escalated-$TICKET"; else rm -f "$N1_QUEUE_DIR/.escalated-$TICKET"; fi
    rm -f "$N1_QUEUE_DIR/.question-$TICKET.json" "$N1_QUEUE_DIR/.relay-$TICKET" "$N1_QUEUE_DIR/.launch-$NUM" "$N1_QUEUE_DIR/.ask-$TICKET" \
        "$N1_QUEUE_DIR/.hb-$TICKET" "$N1_QUEUE_DIR/.stall-$TICKET"
    # N1-225: an Orca row's identity is never removed here: a timed-out worker may still be running. orca_settle
    # removes it once the worker reported done, is durably finished, or is proven exited.
    # Marks the ticket as queue-handled; intake excludes it until the tag release is confirmed.
    n1_write_frontmatter "$OVERVIEW" queue_run_id "$RUN_ID" || true
    # Read the row's current Reason BEFORE rewriting it (defer-once guard).
    EXISTING_REASON=$(awk -F'|' -v num="$NUM" '{
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
        if ($2 == num) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $9); print $9 }
    }' "$QUEUE")

    [ "$OUTCOME" = "pr" ] && { PR_URL=$(n1_queue_child_pr_url "$OVERVIEW"); PR_URL="${PR_URL:-$PR_FOUND}"; }

    # Update Runs row (last row matching ticket in ## Runs); the Session cell is kept.
    local tmp; tmp=$(mktemp "${QUEUE}.XXXXXX")
    awk -v tk="$TICKET" -v ex="$EXIT" -v oc="$OUTCOME" -v pr="$PR_URL" '
    { lines[NR] = $0; n = NR }
    /^## Runs/ { runs_start = NR }
    /^## / && !/^## Runs/ { if (runs_start && !runs_end) runs_end = NR }
    END {
        if (!runs_end) runs_end = n + 1
        done = 0
        for (i = runs_end - 1; i >= runs_start; i--) {
            if (!done && index(lines[i], "| " tk " |") > 0) {
                split(lines[i], c, "|")
                c[4] = " " ex " "; c[5] = " " oc " "; c[6] = " " pr " "
                out = ""
                for (j = 1; j <= 7; j++) out = out c[j] "|"
                lines[i] = out; done = 1
            }
        }
        for (i = 1; i <= n; i++) print lines[i]
    }' "$QUEUE" > "$tmp" && mv "$tmp" "$QUEUE" || { rm -f "$tmp"; false; }

    # Update Plan row
    if [ -n "$REASON" ]; then
        [ "$EXISTING_REASON" = "deferred-retry" ] && [ "$REASON" != obsolete ] && REASON="deferred-retry ($REASON)"   # N1-362: keep obsolete exact
        n1_queue_row_status "$QUEUE" "$NUM" "$OUTCOME" "$REASON"
    else
        n1_queue_row_status "$QUEUE" "$NUM" "$OUTCOME"
    fi

    # Defer-once: first failure -> deferred + new pending row; second stays failed
    if [ "$OUTCOME" = "failed" ] && [ "$EXISTING_REASON" != "deferred-retry" ] && [ "$NODEFER" != nodefer ]; then
        EV_OUTCOME="deferred"
        n1_queue_row_status "$QUEUE" "$NUM" "deferred"
        NEXT_NUM=$(awk -F'|' '
            { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2) }
            $2 ~ /^[0-9]+$/ { max = $2 }
            END { print max + 1 }
        ' "$QUEUE")
        TITLE=$(awk -F'|' -v num="$NUM" '{
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
            if ($2 == num) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $4); print $4 }
        }' "$QUEUE")
        # Append new pending row before the blank line or end of Plan table
        tmp=$(mktemp "${QUEUE}.XXXXXX")
        awk -v row="| $NEXT_NUM | $TICKET | $TITLE | $REPO | $N1H | $MODEL | pending | deferred-retry |" '
            /^## Plan/ { in_plan=1 }
            in_plan && /^$/ && !added { print row; added=1 }
            { print }
            END { if (in_plan && !added) print row }
        ' "$QUEUE" > "$tmp" && mv "$tmp" "$QUEUE" || { rm -f "$tmp"; false; }
    fi

    # Events before three-strikes (which may exit).
    [ "$OUTCOME" = "escalated" ] && [ -z "${PARKED[NUM]:-}" ] && escalate "$TICKET" "$N1H" stopped
    [ -n "${STARTED_AT[NUM]:-}" ] && DUR=$(( $(date +%s) - STARTED_AT[NUM] ))
    ev ticket_finished ticket="$TICKET" outcome="$EV_OUTCOME" pr="$PR_URL" \
        session="$(n1_queue_session_id "$QUEUE" "$TICKET")" duration_s="$DUR" reason="$REASON"

    # Three-strikes counter. N1-267: under Orca concurrency, a subtask-timeout right after a counted subtask-timeout
    # within STRIKE_WINDOW adds no strike (launch/exit failures stay systemic), so one cause timing out several rows neither halts nor stops the tick's other rows.
    case "$OUTCOME" in
        failed|escalated)
            if [ "$REASON" = obsolete ]; then
                echo "[$NUM] $TICKET: obsolete ticket, not counted"   # N1-362: like done-before-run, not a pipeline failure
            elif [ -n "${ORCA_RUN:-}" ] && [ "$OUTCOME" = failed ] && [ "$REASON" = subtask-timeout ] && [ "$REASON" = "$STRIKE_REASON" ] \
                && [ $(( $(date +%s) - STRIKE_AT )) -lt "$STRIKE_WINDOW" ]; then
                echo "[$NUM] $TICKET: same reason as the last strike ($REASON), not counted"
            else
                CONSECUTIVE_FAIL=$((CONSECUTIVE_FAIL + 1)); STRUCK[NUM]=1; STRIKE_REASON="$REASON"; STRIKE_AT=$(date +%s)
            fi ;;
        pr|no-pr|awaiting-human) CONSECUTIVE_FAIL=0; STRUCK=(); STRIKE_REASON="" ;;
    esac
    if [ "$CONSECUTIVE_FAIL" -ge 3 ]; then
        halt "HALTED after 3 consecutive non-success"
    fi

    echo "[$NUM] $TICKET -> $OUTCOME $PR_URL"
    # N1-185: one funnel for the three pr sites (reconcile, timeout_stop, open-PR rescue). The chain gets
    # /dev/null on stdin; the row loops read fd 3 (N1-265), so nothing here can consume their rows.
    # N1-225: in Orca mode the chain runs from run_orca's settle step, once the worker reported done or exited.
    [ "$OUTCOME" = pr ] && [ -z "${ORCA_RUN:-}" ] && chain_finish "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "$PR_URL" </dev/null
    return 0
}

# live_row_sid <num> <ticket> <agents-json> — N1-82: id of a live (working/blocked) session this run
# already launched for the row (its .launch-<num> lock holds this run id), else nothing. A lock from
# another run id never matches, so a relaunch under a new run id is never blocked.
live_row_sid() {
    [ "$(cat "$N1_QUEUE_DIR/.launch-$1" 2>/dev/null)" = "$RUN_ID" ] || return 0
    n1_queue_live_by_name "$3" "n1-${QUEUE_ID}-$2-$1"
}

# integration_mode <mode> <integration> — N1-446: story for a story queue, queue for a list/tag queue that recorded
# integration: queue, else empty (no integration branch).
integration_mode() {
    if [ "$1" = story ]; then echo story; elif [ "$2" = queue ]; then echo queue; fi
}

# N1-291: story_env <repo> — sets SB (<kind>/<id> from ## Story Branches) and SBID for a row of a run with an
# integration branch (story, or N1-446 queue); both empty otherwise. rc 1 when such a row has no mapping, the mapping is
# not exactly $RUN_MODE/$RUN_STORY_ID or fails n1_story_base: the row must not launch, since an integration child must
# never start from the default branch.
# SEC-3: mode, integration and story_id are fixed at run start (RUN_MODE/RUN_STORY_ID, set before any launch or chain);
# queue.md is child-writable, so a value that differs from the snapshot fails closed instead of changing who merges.
story_env() {
    SB="" SBID=""
    [ "$(integration_mode "$(n1_read_frontmatter "$QUEUE" mode)" "$(n1_read_frontmatter "$QUEUE" integration)")" = "$RUN_MODE" ] || return 1
    [ -n "$RUN_MODE" ] || return 0
    SBID="$RUN_STORY_ID"
    [ -n "$SBID" ] || return 1
    [ "$RUN_MODE" = queue ] || [ "$(n1_read_frontmatter "$QUEUE" story_id)" = "$SBID" ] || return 1
    SB=$(n1_queue_story_branch_get "$QUEUE" "$1") || return 1
    [ "$SB" = "$RUN_MODE/$SBID" ] && N1_STORY_ID="$SBID" N1_STORY_BRANCH="$SB" n1_story_base >/dev/null 2>&1
}

# launch_bg <pending-row> <agents-json> — start the row's background session. A launch refused for the
# bypass-permissions disclaimer halts the queue (every later launch would fail the same way).
# N1-82: the row's launch lock is written before launching; a row this run already launched whose
# session is still live is adopted instead of launched a second time.
launch_bg() {
    local NUM TICKET REPO N1H MODEL CMD OUT SID STARTED SB SBID
    IFS=$'\t' read -r NUM TICKET REPO N1H MODEL _ <<< "$1"
    STARTED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    STARTED_AT[NUM]=$(date +%s)
    # N1-813: without config.json at the row's N1 Home the child would fall back to an in-repo .n1/ (n1_home); fail the
    # row before any mark, memory write or launch. Covers saved plans, --add rows and re-validated rows.
    if [ ! -f "$N1H/config.json" ]; then
        echo "| $TICKET | $STARTED | | | | |" >> "$QUEUE"
        finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "no-n1-config" "" nodefer
        return
    fi
    SID=$(live_row_sid "$NUM" "$TICKET" "${2:-}")
    if [ -n "$SID" ]; then
        n1_queue_row_status "$QUEUE" "$NUM" "in-progress"
        echo "| $TICKET | $STARTED | | | | $SID |" >> "$QUEUE"
        ev ticket_started ticket="$TICKET" session="$SID" reason="adopted live session"
        echo "[$NUM] $TICKET already live ($SID); adopted, not relaunched"
        return
    fi
    if ! printf '%s\n' "$RUN_ID" > "$N1_QUEUE_DIR/.launch-$NUM"; then
        echo "| $TICKET | $STARTED | | | | |" >> "$QUEUE"
        finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "launch-lock-unwritable"
        return
    fi
    n1_queue_row_status "$QUEUE" "$NUM" "in-progress"
    # Re-queued ticket: forget the previous run's tag release (NP-199).
    n1_write_frontmatter "$N1H/memory/$TICKET/overview.md" queue_tag_removed false || true
    if ! story_env "$REPO"; then
        echo "| $TICKET | $STARTED | | | | |" >> "$QUEUE"
        finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "story-branch-invalid" "" nodefer
        return
    fi
    CMD=$(N1_STORY_ID="$SBID" N1_STORY_BRANCH="$SB" n1_queue_child_cmd "$REPO" "$TICKET" "$MODEL" "$RUN_ID" "" "n1-${QUEUE_ID}-${TICKET}-${NUM}")
    OUT=$(bash -c "$CMD" 2>&1)
    if SID=$(n1_queue_parse_launch "$OUT"); then
        echo "| $TICKET | $STARTED | | | | $SID |" >> "$QUEUE"
        rm -f "$N1_QUEUE_DIR/.esc-reason-$TICKET"
        ev ticket_started ticket="$TICKET" session="$SID"
        echo "[$NUM] $TICKET launched ($SID)"
        return
    fi
    echo "| $TICKET | $STARTED | | | | |" >> "$QUEUE"
    if [ "$SID" = "bypass-permissions-disclaimer" ]; then
        n1_queue_row_status "$QUEUE" "$NUM" "failed" "$SID"
        halt "HALTED: background sessions refuse bypassPermissions until its disclaimer is accepted once interactively (run: claude --dangerously-skip-permissions). Launch output: $OUT"
    fi
    echo "[$NUM] $TICKET launch failed: $OUT"
    finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "$SID"
}

# drain_stop <agents-json> — stop and drop DRAIN sids once their bg session goes idle
# (done); missing/failed sessions are dropped without stopping (already gone). working/blocked
# sessions are kept: right after a terminal overview step a child may still be in CI watch,
# finish/merge, or memory finalize, and killing it mid-way would lose that work. A blocked
# session is escalated once (DRAIN_ESCALATED dedupe) so a question raised post-finalize still
# reaches the user instead of silently idling until drain_wait's timeout.
drain_stop() {
    local agents="$1" entry sid ticket n1h st
    local -a keep=()
    # ${a[@]+...}: an empty array is "unbound" under set -u before bash 4.4.
    for entry in ${DRAIN[@]+"${DRAIN[@]}"}; do
        IFS=$'\t' read -r sid ticket n1h <<<"$entry"
        st=$(n1_queue_bg_state "$agents" "$sid")
        case "$st" in
            done) bash -c "$(n1_bg_cmd stop "$sid")" >/dev/null 2>&1 || keep+=("$entry") ;;
            missing|failed) ;;  # failed also covers stopped/unknown states: nothing safe to stop
            blocked)
                if ! printf '%s\n' "${DRAIN_ESCALATED[@]+"${DRAIN_ESCALATED[@]}"}" | grep -qxF -- "$sid"; then
                    DRAIN_ESCALATED+=("$sid")
                    escalate "$ticket" "$n1h"
                fi
                keep+=("$entry")
                ;;
            *)  # back to working (question answered): re-arm so a later question escalates too
                DRAIN_ESCALATED=($(printf '%s\n' "${DRAIN_ESCALATED[@]+"${DRAIN_ESCALATED[@]}"}" | grep -vxF -- "$sid"))
                rm -f "$N1_QUEUE_DIR/.esc-reason-$ticket"
                ev_resumed "$ticket" "$sid"
                keep+=("$entry") ;;
        esac
    done
    DRAIN=(${keep[@]+"${keep[@]}"})
}

# drain_leftover <log-reason> <label> — drain_wait gave up: log the left-running sids.
drain_leftover() {
    local entry sid
    local -a sids=()
    for entry in ${DRAIN[@]+"${DRAIN[@]}"}; do
        IFS=$'\t' read -r sid _ <<<"$entry"
        sids+=("$sid")
    done
    echo "$1, left running: ${sids[*]}"
}

# drain_wait — end of run: give DRAIN sessions up to subtaskTimeoutMinutes to go idle, then
# leave the rest running. Runs after the digest (never delays the queue-done notice) but
# before strip_pid, so the busy guard still holds while sessions drain.
drain_wait() {
    local agents waited=0 poll fails=0
    poll=$(n1_queue_val pollSeconds)
    while [ "${#DRAIN[@]}" -gt 0 ]; do
        if agents=$(bash -c "$(n1_bg_cmd agents)" 2>/dev/null) && printf '%s' "$agents" | jq -e . >/dev/null 2>&1; then
            fails=0; drain_stop "$agents"
        else
            fails=$((fails + 1))
            [ "$fails" -ge "$BG_POLL_GRACE" ] && { drain_leftover "session list unreadable" "still running after unreadable session list"; break; }
        fi
        [ "${#DRAIN[@]}" -eq 0 ] && break
        [ "$waited" -ge "$TIMEOUT_SECS" ] && { drain_leftover "still finishing up" "still finishing up"; break; }
        nap "$poll"
        waited=$((waited + poll))
    done
}

# timeout_stop <num> <ticket> <repo> <n1h> <model> <sid> — re-reads status first: the tick's OUTCOME is stale if the child reached step: pr since (N1-77).
timeout_stop() {
    local NUM="$1" TICKET="$2" REPO="$3" N1H="$4" MODEL="$5" SID="$6" OUTCOME MERGED_PR
    OUTCOME=$(n1_queue_child_status "$N1H/memory/$TICKET/overview.md" 0 1)
    if [ "$OUTCOME" = "pr" ] || [ "$OUTCOME" = "no-pr" ] || [ "$OUTCOME" = "escalated" ]; then
        [ -n "$SID" ] && DRAIN+=("$SID"$'\t'"$TICKET"$'\t'"$N1H")
        finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "$OUTCOME" ""
        return
    fi
    [ -n "$SID" ] && bash -c "$(n1_bg_cmd stop "$SID")" >/dev/null 2>&1
    # N1-638: a child whose PR already merged (PR state, not ancestry: squash merge) is a pr, not a timeout.
    MERGED_PR=$(n1_queue_child_merged_pr "$TICKET" "$N1H" "$REPO" "${STARTED_AT[NUM]:-$(n1_queue_started_epoch "$QUEUE" "$TICKET")}" "$QUEUE")
    if [ -n "$MERGED_PR" ]; then finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "pr" "" "" "$MERGED_PR"; return; fi
    finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "timeout"
}

# --- fullAuto chain (N1-185) ---------------------------------------------------
# chain_authorized <n1-home> — this row's config authorizes an unattended merge (mergeOnFinish AND
# fullAuto). N1_QUEUE_RUN_ID makes n1_merge_authorized take its unattended branch: the runner exports
# neither it nor N1_HEADLESS, and story-mode rows carry their own N1 Home.
chain_authorized() {
    [ "$(N1_HOME="$1" N1_QUEUE_RUN_ID="$RUN_ID" n1_merge_authorized)" = true ]
}

# chain_note <num> <ticket> <why> — the chain ended without a merge: row stays pr, reason recorded.
chain_note() {
    n1_queue_row_status "$QUEUE" "$1" pr "finish:$3"
    echo "[$1] $2 chain: not merged ($3)"
}

# chain_merged <num> <ticket> <repo> <n1-home> <pr-url> — Runs Outcome merged + event, then fast-forward
# the local default branch so the next child branches from the merge (Plan Status stays pr), then launch the
# merged row's n1-finish for a PR the Orca merged sweep found merged (chain_finish_merged, N1-478), else n1-clean (chain_clean).
chain_merged() {
    # N1-624 SEC-1 (CWE-345): the one choke point for a merge recorded from a child-written or sibling PR URL; fails closed.
    n1_queue_pr_in_repo "$5" "$3" "$QUEUE" && n1_queue_pr_owned "$QUEUE" "$2" "$5" || { chain_note "$1" "$2" pr-not-owned; return 1; }
    n1_queue_runs_outcome "$QUEUE" "$2" merged
    n1_queue_merged_event "$EVENTS" "$QUEUE_ID" "$RUN_ID" "$2" pr="$5" session="$(n1_queue_session_id "$QUEUE" "$2")"
    echo "[$1] $2 -> merged $5"
    chain_sync "$1" "$2" "$3" "$4"
    chain_finish_merged "$1" "$2" "$3" "$4" || chain_clean "$1" "$2" "$3" "$4"   # N1-478: n1-finish for a PR the sweep found merged
}

# chain_clean <num> <ticket> <repo> <n1-home> — N1-339: launch one background `n1-clean --ticket <ticket>` for a merged
# row whose overview does not yet show its branch deleted. Fire and forget: results land in the overview Cleanup
# line and a ticket_cleanup event. .cleaned-<ticket> (line 1 run id, line 2 launched, line 3 the row's overview, read by clean_wait) is written before the launch, so it
# runs once per run, also across a runner restart. The runner removes nothing itself. Runs only when chain_authorized holds (mergeOnFinish and fullAuto).
chain_clean() {
    local marker="$N1_QUEUE_DIR/.cleaned-$2" out sid
    case "$2" in ''|*[!A-Za-z0-9_-]*) return 0 ;; esac
    chain_authorized "$4" || return 0
    n1_queue_cleanup_needed "$4/memory/$2/overview.md" || return 0
    [ "$(head -n1 "$marker" 2>/dev/null)" = "$RUN_ID" ] && return 0
    printf '%s\nlaunched\n%s\n' "$RUN_ID" "$4/memory/$2/overview.md" > "$marker"
    if out=$(bash -c "$(n1_queue_clean_cmd "$3" "$2" sonnet "$RUN_ID" "n1-${QUEUE_ID}-$2-$1-clean")" </dev/null 2>&1) \
        && sid=$(n1_queue_parse_launch "$out") && [ -n "$sid" ]; then
        printf '%s\n' "$sid" >> "$marker"   # line 4: the launched session, read by clean_wait
        echo "[$1] $2 n1-clean launched ($sid)"
    else
        rm -f "$marker"
        ev ticket_cleanup ticket="$2" outcome=failed reason="launch-failed"
        echo "[$1] $2 n1-clean launch-failed (run /n1:n1-clean --ticket $2)"
    fi
}

# clean_wait — N1-753: end of run, before the digest: wait up to CLEAN_WAIT_SECS for each n1-clean this run launched
# (.cleaned-<ticket> with line 1 this run id and line 3 an overview path) until its overview Cleanup line shows
# branch:deleted|none, or its launched session (line 4) is no longer live (done/failed: a kept or skipped result is final).
# Sets CLEAN_LEFT to the tickets still pending at the timeout. No such marker: returns at once.
# A marker from another run or without line 3 (older runner) is not waited on.
clean_wait() {
    local waited=0 m ov pending agents="" csid
    while :; do
        pending=""
        agents=$(bash -c "$(n1_bg_cmd agents)" 2>/dev/null) && printf '%s' "$agents" | jq -e . >/dev/null 2>&1 || agents=""
        for m in "$N1_QUEUE_DIR"/.cleaned-*; do
            [ -f "$m" ] && [ "$(sed -n 1p "$m")" = "$RUN_ID" ] || continue
            ov=$(sed -n 3p "$m"); [ -n "$ov" ] || continue
            csid=$(sed -n 4p "$m")
            if [ -n "$agents" ] && [ -n "$csid" ]; then
                case "$(n1_queue_bg_state "$agents" "$csid")" in done|failed) continue ;; esac
            fi
            n1_queue_cleanup_needed "$ov" && pending="$pending${pending:+, }${m##*/.cleaned-}"
        done
        [ -n "$pending" ] || return 0
        [ "$waited" -ge "$CLEAN_WAIT_SECS" ] && { CLEAN_LEFT="$pending"; return 0; }
        nap "$CLEAN_POLL_SECS"
        waited=$((waited + CLEAN_POLL_SECS))
    done
}

# chain_finish_merged <num> <ticket> <repo> <n1-home> — N1-478 (Orca only): a PR merged outside the worker (the user merged
# it while the worker was owed) still needs n1-finish: ticket close, follow-ups and cleanup. Fire and forget, once per
# run (.finished-<ticket>, line 1 the run id, written before the launch). Acts only inside orca_merged_sweep's settle
# (SWEEPING, dynamic scope): chain_merged is also reached after the runner's own -fin session (chain_finish wait loop,
# chain_reconcile), where a second finish would be a duplicate. Returns 1, so chain_merged falls back to chain_clean,
# outside the sweep (bg backend included), when the worker ran its own finish (## Finish in the overview), when
# chain_authorized does not hold, or when the launch fails. Returns 0 when it launched, already launched this run, or
# cleanup is done.
chain_finish_merged() {
    local marker="$N1_QUEUE_DIR/.finished-$2" ov="$4/memory/$2/overview.md" out sid
    [ -n "${SWEEPING:-}" ] || return 1
    case "$2" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
    grep -q '^## Finish' "$ov" 2>/dev/null && return 1
    chain_authorized "$4" || return 1
    n1_queue_cleanup_needed "$ov" || return 0
    [ "$(head -n1 "$marker" 2>/dev/null)" = "$RUN_ID" ] && return 0
    printf '%s\n' "$RUN_ID" > "$marker" || return 1
    if out=$(bash -c "$(n1_queue_finish_cmd "$3" "$2" sonnet "$RUN_ID" "n1-${QUEUE_ID}-$2-$1-mfin")" </dev/null 2>&1) \
        && sid=$(n1_queue_parse_launch "$out") && [ -n "$sid" ]; then
        echo "[$1] $2 n1-finish launched for the merged PR ($sid)"
        return 0
    fi
    rm -f "$marker"
    echo "[$1] $2 n1-finish launch-failed; falling back to n1-clean"
    return 1
}

# chain_sync <num> <ticket> <repo> <n1-home> — fast-forward the local default branch (one retry). A sync
# still failing is recorded on the row (Status stays pr): the next child may branch from a stale local
# default. chain_reconcile reruns it for an already-merged row, so a runner that died between recording
# merged and syncing does not skip the sync for good (fast-forward is idempotent).
chain_sync() {
    N1_HOME="$4" n1_queue_sync_default "$3" </dev/null || N1_HOME="$4" n1_queue_sync_default "$3" </dev/null || {
        n1_queue_row_status "$QUEUE" "$1" pr "finish:sync-failed"
        echo "[$1] $2 merged; local default-branch sync failed in $3 (next child may branch from a stale base)"
    }
}

# chain_reconcile <num> <ticket> <repo> <n1-home> <pr-url> <fin-name> <poll> <marker-state> — marker-hit path:
# wait (bounded) for a live fin session. A session that cannot be confirmed gone (still live at the timeout
# and not stopped, or the agents list unreadable for BG_POLL_GRACE polls) halts the run rather than letting
# the next ticket start while it may still merge. A merged PR gets Runs Outcome merged (once) and the sync
# retried. Returns 10 when the marker says the launch was only intended (crash before launch was confirmed),
# the PR is still OPEN and no fin session is live: the caller launches the owed finish.
chain_reconcile() {
    local agents waited=0 absent=0 fails=0 fid="" out st
    # N1-791: a done marker with Outcome merged is settled: skip the session poll (the tail below runs sync and clean)
    # so N such rows cost no wait.
    local settled=""
    [ "$8" = done ] && [ "$(_n1_queue_run_outcome "$QUEUE" "$2")" = merged ] && settled=1
    [ -n "$settled" ] || echo "[$1] $2 chain: waiting for fin session $6 (marker=$8, up to ${TIMEOUT_SECS}s)"
    while [ -z "$settled" ]; do
        if agents=$(bash -c "$(n1_bg_cmd agents)" 2>/dev/null) && printf '%s' "$agents" | jq -e . >/dev/null 2>&1; then
            fails=0
            fid=$(n1_queue_live_by_name "$agents" "$6")
            if [ -z "$fid" ]; then
                absent=$((absent + 1)); [ "$absent" -ge "$BG_POLL_GRACE" ] && break
            else
                absent=0
            fi
        else
            fails=$((fails + 1))
            [ "$fails" -ge "$BG_POLL_GRACE" ] && halt_now "chained n1-finish session $6 state unknown for $2 (agents list unreadable)"
        fi
        if [ "$waited" -ge "$TIMEOUT_SECS" ]; then
            echo "[$1] $2 chain: wait for fin session $6 ended by timeout after ${waited}s (${fid:+live, stopping}${fid:-not confirmed gone})"
            if [ -n "$fid" ]; then
                bash -c "$(n1_bg_cmd stop "$fid")" >/dev/null 2>&1
                if agents=$(bash -c "$(n1_bg_cmd agents)" 2>/dev/null) && printf '%s' "$agents" | jq -e . >/dev/null 2>&1 \
                    && [ -z "$(n1_queue_live_by_name "$agents" "$6")" ]; then
                    break
                fi
                halt_now "chained n1-finish session $6 for $2 still live after the timeout; stop it and re-run"
            fi
            break
        fi
        nap "$7"; waited=$((waited + $7))
    done
    out=$(_n1_queue_run_outcome "$QUEUE" "$2")
    if [ "$out" = merged ]; then
        chain_sync "$1" "$2" "$3" "$4"
        chain_clean "$1" "$2" "$3" "$4"
        return 0
    fi
    st=$(n1_queue_pr_state "$5")
    if [ "$st" = MERGED ]; then chain_merged "$1" "$2" "$3" "$4" "$5"; return 0; fi
    [ "$8" = pending ] && [ "$st" = OPEN ] && return 10
    return 0
}

# --- story merge (N1-292) ------------------------------------------------------
# story_merge <num> <ticket> <repo> <n1-home> — the runner merges a story child's PR into SB (set by story_env in
# chain_finish). It needs neither fullAuto nor mergeOnFinish. Neither the merge-deny hook nor n1_merge_authorized sees
# this merge (the runner is a bash process, not an agent); both stay unchanged (N1-289 D1).
# Merge conditions: the attested PR belongs to the row's repo, is OPEN, is based on the literal SB, its head equals the
# review pin, and one gh pr checks read is green or reports zero checks. The merge uses --match-head-commit <pin>, plus
# --admin only when finishWork.mergeAdmin is the JSON true (N1-845; then admin_note comments on the merged PR).
# Retryable refusals remove .chained-<ticket> so a --run resume re-evaluates. They are: unreadable PR or repo,
# red/pending/unreadable CI, and a refused merge. Final refusals leave the marker done.
# --match-head-commit pins the head, not the base, and gh pr merge offers no base pin (N1-415). The PR is re-read directly
# before the merge call (OPEN, base SB, head = pin, else nothing is merged); a retarget between that re-read and the merge
# call cannot be excluded, so the base is read again after the merge and a base other than SB raises an escalation.
# N1-419: the repo identity is the owner/name recorded in ## Story Branches at setup, checked against a fresh read; a
# difference is final (repo-identity-changed) with an escalated event naming both values.
# N1-845: one audit comment after a merge made with finishWork.mergeAdmin (--admin). Best-effort: a failed post changes
# no marker, Outcome, event or exit status. Resumes never re-merge (marker / MERGED read), so there is no dedupe.
admin_note() { # <pr-url>
    timeout -k 30 120 gh pr comment "$1" --body "Merged by N1 with admin bypass (no human approval)" </dev/null >/dev/null 2>&1 || true
}
story_merge() {
    local NUM="$1" TICKET="$2" REPO="$3" N1H="$4" marker="$N1_QUEUE_DIR/.chained-$2"
    local url u nwo view st base head pin ci method adm err why=merged rsn= rc rd admin=()
    sm_retry() { rm -f "$marker"; chain_note "$NUM" "$TICKET" "$1"; }
    sm_final() { printf '%s\ndone\n' "$RUN_ID" > "$marker"; chain_note "$NUM" "$TICKET" "$1"; }
    url=$(n1_queue_attested_pr "$QUEUE" "$TICKET" "$N1H")
    view=$(n1_queue_pr_view "$url")
    [ -n "$view" ] || { sm_retry pr-state-unreadable; return 0; }
    rc=0; nwo=$(n1_queue_repo_nwo "$REPO" "$QUEUE" require 2>&1) || rc=$?
    # N1-419: recorded owner/name differs from the fresh read; N1-854: no recorded owner/name (never a live read): nothing merged, escalated
    if [ "$rc" = 2 ]; then
        echo "[$NUM] $TICKET $nwo"
        ev escalated ticket="$TICKET" reason="$nwo"
        sm_final repo-identity-changed; return 0
    fi
    [ -n "$nwo" ] || { sm_retry pr-state-unreadable; return 0; }
    u=${url#https://github.com/}; u=${u%/pull/*}
    [ "$u" = "$nwo" ] || { sm_final pr-repo-mismatch; return 0; }
    IFS=$'\t' read -r st base head <<< "$view"
    case "$st" in
        MERGED)
            if [ "$base" = "$SB" ]; then
                printf '%s\ndone\n' "$RUN_ID" > "$marker"
                story_merged "$NUM" "$TICKET" "$REPO" "$N1H" "$url" merged
            else
                sm_final wrong-base
            fi
            return 0 ;;
        OPEN) ;;
        *) sm_final pr-not-open; return 0 ;;
    esac
    [ "$base" = "$SB" ] || { sm_final wrong-base; return 0; }
    # N1-828: key the pin on the nwo verified above (:760), never on another live read of the child-editable remote.
    pin=$(cd "$REPO" 2>/dev/null && N1_HOME="$N1H" n1_review_pin get "${url##*/}" "$nwo")
    [ "$pin" = unavailable ] && { sm_retry pin-unavailable; return 0; }   # a failed pin lookup is not "no pin"
    if ! [[ "$pin" =~ ^[0-9a-f]{40}$ ]]; then
        # N1-612: name why the pin is missing. Only the [a-z-]+ token after `pin:refused ` in the child's
        # pr-report.md reaches the Plan cell; no marker (inline route, missing file) keeps the bare no-pin.
        [[ "$(cat "$N1H/memory/$TICKET/pr-report.md" 2>/dev/null)" =~ pin:refused\ ([a-z-]+) ]] && rsn=${BASH_REMATCH[1]}
        [ "$rsn" = review-failed ] && \
            echo "[$NUM] $TICKET review FAILed at the fix cap; open findings are in review.md (not a CI or PR comment issue)"
        sm_final "no-pin${rsn:+ ($rsn)}"; return 0
    fi
    [ "$head" = "$pin" ] || { sm_final head-moved; return 0; }
    ci=$(n1_queue_checks_class "$url")
    case "$ci" in
        green) ;;
        none) why="merged: no CI on story base" ;;
        red|pending) sm_retry "ci-$ci"; return 0 ;;
        *) sm_retry ci-unreadable; return 0 ;;
    esac
    method=$(N1_HOME="$N1H" n1_config_val '.finishWork.mergeMethod' 2>/dev/null)
    case "$method" in squash|merge|rebase) ;; *) method=squash ;; esac
    adm=$(N1_HOME="$N1H" n1_finish_merge_admin_enabled 2>/dev/null)
    if [ "$adm" = true ]; then admin=(--admin); fi
    # N1-415: pre-merge pin. gh pr merge cannot pin the base (--match-head-commit pins only the head), so state, base and
    # head are re-read directly before the merge call. The window between this read and the call remains; the post-merge
    # base check below covers it.
    IFS=$'\t' read -r st base head <<< "$(n1_queue_pr_view "$url")"
    [ -n "$st" ] || { sm_retry pr-state-unreadable; return 0; }
    [ "$st" = OPEN ] || { sm_final pr-not-open; return 0; }
    [ "$base" = "$SB" ] || { sm_final wrong-base; return 0; }
    [ "$head" = "$pin" ] || { sm_final head-moved; return 0; }
    if [ "$adm" = true ]; then   # N1-845: --admin never overrides a changes-requested review; an unreadable decision fails closed
        rd=$(timeout -k 30 120 gh pr view "$url" --json reviewDecision -q '.reviewDecision // ""' </dev/null 2>/dev/null) || { sm_retry pr-state-unreadable; return 0; }
        [ "$rd" = CHANGES_REQUESTED ] && { sm_final changes-requested; return 0; }
    fi
    if ! err=$(timeout -k 30 120 gh pr merge "$url" "--$method" ${admin[@]+"${admin[@]}"} --match-head-commit "$pin" </dev/null 2>&1 >/dev/null); then
        echo "[$NUM] $TICKET gh pr merge refused: $(head -n1 <<< "$err")"
        if grep -q 'not mergeable' <<< "$err"; then sm_retry dirty; else sm_retry merge-failed; fi
        return 0
    fi
    printf '%s\ndone\n' "$RUN_ID" > "$marker"
    IFS=$'\t' read -r st base _ <<< "$(n1_queue_pr_view "$url")"
    # A queued merge can leave the PR OPEN: record nothing and let a --run resume re-evaluate (marker removed).
    if [ "$st" = OPEN ]; then sm_retry merge-pending; return 0; fi
    if [ "$adm" = true ] && [ "$st" = MERGED ]; then admin_note "$url"; fi   # N1-845: audit only a PR that reads MERGED
    if [ -z "$base" ]; then   # SEC-2: an unreadable base is not a clean merge (the re-read already retried 3 times)
        ev escalated ticket="$TICKET" reason="runner merge base unverified"
        chain_note "$NUM" "$TICKET" merge-base-unverified
        return 0
    fi
    if [ "$base" != "$SB" ]; then
        ev escalated ticket="$TICKET" reason="runner merge landed on $base, not $SB"
        chain_note "$NUM" "$TICKET" merged-off-story
        return 0
    fi
    story_merged "$NUM" "$TICKET" "$REPO" "$N1H" "$url" "$why"
}

# story_merged <num> <ticket> <repo> <n1-home> <pr-url> <reason> — N1-292. Records Runs Outcome merged and Reason <reason>.
# The Reason is not a finish:* value, so it overwrites a stale finish:* that would block dependents (an empty Reason
# would keep the old one). Then: ticket_finished event, best-effort local fast-forward of SB, and in story mode one Done
# session. N1-532: in queue mode (integration: queue) the ticket stays open; the Reason gains "; done at final PR" and
# /n1:n1-finish <final PR> moves every landed child to done. There is no default-branch sync and no n1-clean (children
# keep their worktrees).
story_merged() {
    # N1-624 SEC-2 (CWE-345): a sibling's PR merged into the same SB must not be recorded as this ticket's merge.
    n1_queue_pr_in_repo "$5" "$3" "$QUEUE" && n1_queue_pr_owned "$QUEUE" "$2" "$5" || { chain_note "$1" "$2" pr-not-owned; return 1; }
    local why="$6"
    [ "$RUN_MODE" = queue ] && why="$6; done at final PR"
    n1_queue_runs_outcome "$QUEUE" "$2" merged "$5"
    n1_queue_row_status "$QUEUE" "$1" pr "$why"
    n1_queue_merged_event "$EVENTS" "$QUEUE_ID" "$RUN_ID" "$2" pr="$5" session="$(n1_queue_session_id "$QUEUE" "$2")" reason="$why"
    echo "[$1] $2 -> merged $5 ($why)"
    n1_queue_sync_story "$3" "$SB" </dev/null || echo "[$1] $2: local $SB not fast-forwarded in $3 (children branch from origin/$SB)"
    if [ "$RUN_MODE" = queue ]; then echo "[$1] $2 done deferred to the final PR"; else story_done "$1" "$2" "$3" "$4"; fi
}

# story_done <num> <ticket> <repo> <n1-home> — N1-292: one headless n1-run session that moves the ticket to the
# tracker done status and does nothing else. It is launched once per recorded merge; a resume that finds Outcome
# merged never relaunches it. A failed launch is recorded as a ticket_done failed event, never as a row Reason; it is
# never retried and never triggers a re-merge.
story_done() {
    local out sid
    if out=$(bash -c "$(n1_queue_done_cmd "$3" "$2" sonnet "$RUN_ID" "n1-${QUEUE_ID}-$2-$1-done")" </dev/null 2>&1) \
        && sid=$(n1_queue_parse_launch "$out") && [ -n "$sid" ]; then
        echo "[$1] $2 done session launched ($sid)"
    else
        ev ticket_done ticket="$2" outcome=failed reason="launch-failed"
        echo "[$1] $2 done session launch-failed (move $2 to done in the tracker)"
    fi
}

# --- N1-293: final story PR ------------------------------------------------------------
AWAIT_WHY=""
# await_bg <session-id> <ticket> <n1-home> — N1-293: wait for one background session the runner launched (the poll loop
# of chain_finish). Sets AWAIT_WHY: done (done/failed), timeout-unstopped (timed out and stop failed), missing (not listed for BG_POLL_GRACE polls), agents-unreadable
# (BG_POLL_GRACE unreadable lists) or timeout (TIMEOUT_SECS). A blocked session raises one escalated event and a
# needs-you notice. A timed-out session is stopped; any other exit queues it on DRAIN (stopped once idle).
await_bg() {
    local sid="$1" agents="" poll waited=0 fails=0 miss=0 asked=""
    AWAIT_WHY=timeout
    poll=$(n1_queue_val pollSeconds)
    while [ "$waited" -le "$TIMEOUT_SECS" ]; do
        if agents=$(bash -c "$(n1_bg_cmd agents)" 2>/dev/null) && printf '%s' "$agents" | jq -e . >/dev/null 2>&1; then
            fails=0
            case "$(n1_queue_bg_state "$agents" "$sid")" in
                done|failed) AWAIT_WHY=done; break ;;
                missing) miss=$((miss + 1)); [ "$miss" -ge "$BG_POLL_GRACE" ] && { AWAIT_WHY=missing; break; } ;;
                blocked)
                    if [ -z "$asked" ]; then
                        asked=1
                        ev escalated ticket="$2" session="$sid" reason="final PR session needs you"
                    fi ;;
                *) asked=""; miss=0 ;;
            esac
        else
            fails=$((fails + 1))
            [ "$fails" -ge "$BG_POLL_GRACE" ] && { AWAIT_WHY=agents-unreadable; break; }
        fi
        nap "$poll"; waited=$((waited + poll))
    done
    if [ "$AWAIT_WHY" = timeout ]; then
        bash -c "$(n1_bg_cmd stop "$sid")" >/dev/null 2>&1 || AWAIT_WHY=timeout-unstopped   # stop failed: session may still run
    else
        DRAIN+=("$sid"$'\t'"$2"$'\t'"$3")
    fi
    return 0
}

# final_none <repo> <reason> — N1-293: no final PR for <repo>: row "-" with the reason, final_pr_failed event, needs-you
# notice. The integration branch and the merged work are untouched; the run still exits 0.
final_none() {
    n1_queue_final_pr_set "$QUEUE" "$1" - - - "$2" || echo "final PR: $1 not recorded in queue.md"
    ev final_pr_failed ticket="$RUN_STORY_ID" reason="$2"
    echo "final PR: $1 none ($2)"
}

# final_merge <row#> <repo> <n1-home> <pr-url> <draft 0|1> <isDraft> <mergeable> <default-branch> <story-branch> <reused 0|1> —
# N1-424: the gated runner merge of the final PR. Gates, cheapest first, all bound to one head H: chain_authorized
# (fullAuto AND mergeOnFinish), ready (every child landed and the PR is not a draft), MERGEABLE, OPEN into the default
# branch, the runner's own Codex review of H (scripts/codex-pr-review.sh in a detached worktree of H under the queue
# dir, removed afterwards; clean only on ran + findings:none; a disabled/not-installed/no-auth skip passes and is
# noted), checks green or none (read after Codex, which gives a fresh PR's CI time to register; a Codex skip gives none,
# so `none` passes only for a head H already seen with no checks by an earlier read (.final-none-<row#>); the first
# read records checks-unregistered and a --run resume re-reads), a re-read head still H.
# Then a squash/merge/rebase merge with --match-head-commit H: --admin only with finishWork.mergeAdmin (N1-845, then
# admin_note), no retry, no wait. Sets FM_NOTE to
# "merged[; codex: skipped <reason>]" or "waits: <reason>" and emits final_pr_merge. --match-head-commit pins the head,
# not the base, and gh pr merge offers no base pin (N1-415): the last re-read before the merge is the pre-merge pin; a
# retarget between it and the merge call cannot be excluded, so the base is re-read after the merge and an unreadable
# or other base escalates (story_merge SEC-2).
# A --run resume re-runs every gate on the then-current head.
final_merge() {
    local NUM="$1" REPO="$2" N1H="$3" url="$4" draft="$5" isd="$6" mg="$7" def="$8" SB="$9" reused="${10}"
    local rd="" rwt="$N1_QUEUE_DIR/final-$1-review" chg="" st="" base="" H="" h2="" mb="" out="" cx="" skip="" ci="" method="" adm="" err="" sfx="" admin=()
    fm_end() { # <merged|waits> <note>
        FM_NOTE="$2"
        ev final_pr_merge ticket="$RUN_STORY_ID" pr="$url" outcome="$1" reason="$2"
        echo "final PR: $REPO $2"
        # N1-708: the runner never clears this wait, so say what a human does next (same text as --watch and the mail).
        case "$2" in *codex-instructions-changed*) _n1_queue_final_wait_text "$N1_QUEUE_DIR" "$RUN_STORY_ID" "$url" "$2" ;; esac
    }
    chain_authorized "$N1H" || { fm_end waits "waits: not-authorized"; return 0; }
    { [ "$draft" = 0 ] && [ "$isd" != true ]; } || { fm_end waits "waits: draft"; return 0; }
    case "$mg" in
        MERGEABLE) ;;
        CONFLICTING) fm_end waits "waits: conflicting"; return 0 ;;
        *) fm_end waits "waits: mergeable-$(tr '[:upper:]' '[:lower:]' <<< "$mg")"; return 0 ;;
    esac
    IFS=$'\t' read -r st base H <<< "$(n1_queue_pr_view "$url")"
    [ -n "$st" ] || { fm_end waits "waits: pr-state-unreadable"; return 0; }
    [ "$st" = OPEN ] || { fm_end waits "waits: pr-not-open"; return 0; }
    [ "$base" = "$def" ] || { fm_end waits "waits: wrong-base"; return 0; }
    [[ "$H" =~ ^[0-9a-f]{40}$ ]] || { fm_end waits "waits: pr-state-unreadable"; return 0; }
    # Codex at exactly H: a detached worktree of H (the user's checkout is never touched), BASE = merge-base with the default branch.
    git -C "$REPO" worktree remove --force "$rwt" >/dev/null 2>&1 || true
    if ! git -C "$REPO" fetch -q origin "+refs/heads/$SB:refs/remotes/origin/$SB" "+refs/heads/$def:refs/remotes/origin/$def" </dev/null >/dev/null 2>&1 \
            || ! mb=$(git -C "$REPO" merge-base "$H" "refs/remotes/origin/$def" 2>/dev/null) \
            || ! git -C "$REPO" worktree add -q --detach "$rwt" "$H" </dev/null >/dev/null 2>&1; then
        git -C "$REPO" worktree remove --force "$rwt" >/dev/null 2>&1 || true
        fm_end waits "waits: codex-checkout-failed"; return 0
    fi
    # SEC-1: Codex runs inside the reviewed checkout and reads its agent-instruction files as instructions, so a branch that
    # adds, changes or deletes one could dictate "No findings." Such a diff is never auto-merged on a clean review.
    # -z: git quotes odd paths (e.g. non-ASCII) otherwise, which would hide a trailing AGENTS.md from the match.
    if ! chg=$(git -C "$REPO" diff -z --name-only --no-renames "$mb" "$H" 2>/dev/null | tr '\0' '\n'; exit "${PIPESTATUS[0]}"); then
        git -C "$REPO" worktree remove --force "$rwt" >/dev/null 2>&1 || true
        fm_end waits "waits: codex-checkout-failed"; return 0
    fi
    if grep -qE '(^|/)(AGENTS\.md|AGENTS\.override\.md|CLAUDE\.md)$|(^|/)\.(codex|claude)/' <<< "$chg"; then
        git -C "$REPO" worktree remove --force "$rwt" >/dev/null 2>&1 || true
        fm_end waits "waits: codex-instructions-changed"; return 0
    fi
    # Empty ID: raw Codex output stays next to the receipt, never in story memory. The session id only keys the receipt.
    out=$(cd "$rwt" && N1_HOME="$N1H" N1_SESSION_ID="queue-${QUEUE_ID//[!A-Za-z0-9_-]/_}" N1_REVIEW_BRANCH="$SB" \
        bash "$N1_ROOT/scripts/codex-pr-review.sh" "$mb" "" </dev/null 2>/dev/null)
    git -C "$REPO" worktree remove --force "$rwt" >/dev/null 2>&1 || true
    cx=$(sed -n 's/^codex_review_outcome=\([a-z]*\).*/\1/p' <<< "$out" | tail -n1)
    case "$cx" in
        skipped)   # user decision 2026-11-06: only an opt-out or a missing/unauthenticated CLI passes without a review
            skip=$(sed -n 's/^codex_review_outcome=skipped reason=//p' <<< "$out" | tail -n1)
            case "$skip" in
                disabled|not-installed|no-auth) sfx="; codex: skipped $skip" ;;
                *) fm_end waits "waits: codex-failed"; return 0 ;;
            esac ;;
        ran)
            if ! grep -qx 'findings:none' <<< "$out"; then
                if grep -q '^findings:file=' <<< "$out"; then fm_end waits "waits: codex-findings"
                else fm_end waits "waits: codex-findings-unavailable"; fi
                return 0
            fi ;;
        timeout) fm_end waits "waits: codex-timeout"; return 0 ;;
        *) fm_end waits "waits: codex-failed"; return 0 ;;
    esac
    ci=$(n1_queue_checks_class "$url")
    case "$ci" in
        green) ;;
        none)   # CI may not have registered for a new head (fresh or reused PR): pass only when an earlier read saw this same H
            if [ "$(cat "$N1_QUEUE_DIR/.final-none-$NUM" 2>/dev/null)" != "$H" ]; then
                printf '%s\n' "$H" > "$N1_QUEUE_DIR/.final-none-$NUM"
                fm_end waits "waits: checks-unregistered"; return 0
            fi ;;
        *) fm_end waits "waits: checks-$ci"; return 0 ;;
    esac
    # N1-415: pre-merge pin, directly before the merge call (state, base, head). The window up to the call remains.
    IFS=$'\t' read -r st base h2 <<< "$(n1_queue_pr_view "$url")"
    [ -n "$st" ] || { fm_end waits "waits: pr-state-unreadable"; return 0; }
    [ "$st" = OPEN ] || { fm_end waits "waits: pr-not-open"; return 0; }
    [ "$base" = "$def" ] || { fm_end waits "waits: wrong-base"; return 0; }
    [ "$h2" = "$H" ] || { fm_end waits "waits: head-moved"; return 0; }
    method=$(N1_HOME="$N1H" n1_config_val '.finishWork.mergeMethod' 2>/dev/null)
    case "$method" in squash|merge|rebase) ;; *) method=squash ;; esac
    adm=$(N1_HOME="$N1H" n1_finish_merge_admin_enabled 2>/dev/null)
    if [ "$adm" = true ]; then admin=(--admin); fi
    if [ "$adm" = true ]; then   # N1-845: --admin never overrides a changes-requested review; an unreadable decision fails closed
        rd=$(timeout -k 30 120 gh pr view "$url" --json reviewDecision -q '.reviewDecision // ""' </dev/null 2>/dev/null) || { fm_end waits "waits: pr-state-unreadable"; return 0; }
        [ "$rd" = CHANGES_REQUESTED ] && { fm_end waits "waits: changes-requested"; return 0; }
    fi
    if ! err=$(timeout -k 30 120 gh pr merge "$url" "--$method" ${admin[@]+"${admin[@]}"} --match-head-commit "$H" </dev/null 2>&1 >/dev/null); then
        echo "final PR: $REPO gh pr merge refused: $(head -n1 <<< "$err")"
        if grep -q 'not mergeable' <<< "$err"; then fm_end waits "waits: dirty"; else fm_end waits "waits: merge-failed"; fi
        return 0
    fi
    IFS=$'\t' read -r st base _ <<< "$(n1_queue_pr_view "$url")"
    # A queued merge can leave the PR OPEN: a --run resume re-evaluates it.
    if [ "$st" = OPEN ]; then fm_end waits "waits: merge-pending"; return 0; fi
    if [ "$st" != MERGED ]; then fm_end waits "waits: merge-state-${st:-unreadable}"; return 0; fi
    if [ "$adm" = true ]; then admin_note "$url"; fi   # N1-845
    if [ -z "$base" ]; then   # SEC-2 (as story_merge): an unreadable base is not a clean merge
        ev escalated ticket="$RUN_STORY_ID" reason="runner merge base unverified"
        fm_end waits "waits: merge-base-unverified"; return 0
    fi
    if [ "$base" != "$def" ]; then
        ev escalated ticket="$RUN_STORY_ID" reason="runner merge landed on $base, not $def"
        fm_end waits "waits: merged-off-default"; return 0
    fi
    final_finish "$REPO" "$url" "$N1H"
    fm_end merged "merged$sfx${FIN:+; finish: $FIN}"
}

# final_finish <repo> <final-pr-url> <n1-home> — N1-462: after final_merge merged a queue final PR (RUN_MODE queue; a
# story final PR is closed by /n1:n1-finish <STORY_ID>), launch one background `n1-finish <PR#> chained` in <repo> and
# wait for it: deploy watch on the merge commit, delivery gate (headless: recorded pending), landed-children close. No
# marker: a resumed run keeps a recorded MERGED final PR in final_pr and never reaches final_merge again. Sets FIN to
# the Note suffix: "closed <N>/<M>" (n1_queue_final_finish_state), "<AWAIT_WHY> (run /n1:n1-finish <PR#>)" or
# "launch-failed (run /n1:n1-finish <PR#>)". It never changes the merge result.
FIN=""
final_finish() {
    local num="${2##*/}" out sid
    FIN=""
    [ "$RUN_MODE" = queue ] || return 0
    [[ "$num" =~ ^[0-9]+$ ]] || return 0
    if out=$(bash -c "$(n1_queue_finish_cmd "$1" "$num" sonnet "$RUN_ID" "n1-${QUEUE_ID}-final-$num-fin")" </dev/null 2>&1) \
        && sid=$(n1_queue_parse_launch "$out") && [ -n "$sid" ]; then
        echo "final PR: $1 n1-finish launched ($sid)"
        await_bg "$sid" "$RUN_STORY_ID" "$3"
        if [ "$AWAIT_WHY" = done ]; then FIN=$(N1_HOME="$3" n1_queue_final_finish_state "$2")
        else FIN="$AWAIT_WHY (run /n1:n1-finish $num)"; fi
    else
        FIN="launch-failed (run /n1:n1-finish $num)"
    fi
    echo "final PR: $1 finish: $FIN"
}

# final_pr <row#> <repo> <n1-home> — N1-293 (N1-289 D4/D6/D7): the final PR of one repo, from <kind>/<id> (story, or N1-446 queue) into the repo's
# default branch (first row's N1 Home wins, as at the story branch setup). No merged child: row only, no PR.
# An OPEN PR for the head is reused (resume). Marker .final-<row#> (run id, pending|done) keeps one session per run.
# Otherwise the runner writes the body, makes a detached worktree of origin/<kind>/<id> under the queue dir (the user's
# checkout is never touched), launches one session there (conventions commit, push, gh pr create; --draft when a child
# did not land), waits for it and removes the worktree. The PR is then re-derived through gh, never taken from session
# output, and its mergeable state is read (no sync from the default branch, D6).
# The row is then passed to final_merge (N1-424): with autonomy.fullAuto and finishWork.mergeOnFinish on, the runner
# merges the PR once its gates pass; otherwise the Note says why it waits for a human. After a runner merge of a queue
# final PR, final_finish launches n1-finish for it (N1-462); a story final PR gets none.
final_pr() {
    local NUM="$1" REPO="$2" N1H="$3" SB="" SBID="" def="" nwo="" counts="" nl=0 nr=0 draft=0 mst="" found="" url="" isd=""
    local why=not-created mg="" mss="" dcell="" note="" out="" sid="" ended=1 reused=1 old="" odc="" omg="" onote="" ost="" obase="" ohead="" pst="" pnote=""
    local marker="$N1_QUEUE_DIR/.final-$1" body="$N1_QUEUE_DIR/final-$1.body.md" wt="$N1_QUEUE_DIR/final-$1"
    { story_env "$REPO" && [ -n "$SB" ]; } || { final_none "$REPO" story-branch-invalid; return 0; }
    counts=$(n1_queue_final_body "$QUEUE" "$REPO" "$SBID" "$body" "$RUN_MODE") || { final_none "$REPO" body-write-failed; return 0; }
    read -r nl nr <<< "$counts"
    if [ "${nl:-0}" -eq 0 ]; then
        rm -f "$body"
        n1_queue_final_pr_set "$QUEUE" "$REPO" - - - no-merged-children || echo "final PR: $REPO not recorded in queue.md"
        echo "final PR: $REPO not opened (no merged children)"
        return 0
    fi
    [ "${nr:-0}" -eq 0 ] || draft=1
    # N1-447: a queue branch cut from a predecessor queue branch stays a draft (the reuse path never marks it ready, and
    # final_merge refuses drafts) until scripts/n1-queue-chain.sh rebased it after the predecessor merged.
    pst=$(n1_queue_preds "$QUEUE" | awk -F'\t' -v r="$REPO" '$1 == r && $7 != "rebased" { print $2 " (" $7 ")"; exit }')
    [ -z "$pst" ] || { draft=1; pnote="waits: predecessor $pst"; }
    ! n1_queue_preds_invalid "$QUEUE" || { draft=1; pnote="waits: predecessor metadata invalid"; }
    def=$(N1_HOME="$N1H" n1_config_val '.git.defaultBranch' 2>/dev/null); def="${def:-main}"
    _n1_queue_valid_branch "$def" || { final_none "$REPO" default-branch-invalid; return 0; }
    # N1-827 SEC-1: repo identity is the owner/name setup recorded in ## Story Branches, never gh repo view on the
    # child-editable remote. No cell (queue set up before N1-419) or a duplicate heading fails closed; the operator fills
    # the Repo nwo cell in queue.md ## Story Branches, then --run.
    nwo=$(n1_queue_story_nwo_get "$QUEUE" "$REPO" 2>/dev/null) || nwo=""
    [ -n "$nwo" ] || { final_none "$REPO" repo-unrecorded; return 0; }
    # N1-424 resume: a recorded final PR already MERGED into the default branch is kept, never re-opened or re-merged
    # (n1_queue_final_pr_find lists OPEN PRs only, so the flow below would launch a second final session).
    IFS=$'\t' read -r old odc omg onote <<< "$(n1_queue_final_prs "$QUEUE" | awk -F'\t' -v r="$REPO" '$1 == r { print $2 "\t" $3 "\t" $4 "\t" $5 }')"
    # CR-1/SEC-7: only an exact PR URL of this repo whose head branch is the story branch is trusted.
    if [[ "$old" =~ ^https://github\.com/"$nwo"/pull/[0-9]+$ ]]; then
        IFS=$'\t' read -r ost obase _ <<< "$(n1_queue_pr_view "$old")"
        ohead=$(timeout -k 30 30 gh pr view --json headRefName -q .headRefName -- "$old" </dev/null 2>/dev/null)
        if [ "$ost" = MERGED ] && [ "$obase" = "$def" ] && [ "$ohead" = "$SB" ]; then
            # N1-429: keep a runner-written merge note (also after body-not-refreshed); a queued merge (:1001) is a runner merge
            case "$onote" in
                merged*|*"; merged"*) ;;
                *"waits: merge-pending"*) onote="merged (merge queue)" ;;
                *) onote="merged (outside the runner)" ;;
            esac
            n1_queue_final_pr_set "$QUEUE" "$REPO" "$old" "$odc" "$omg" "$onote" || echo "final PR: $REPO not recorded in queue.md"
            ev final_pr_opened ticket="$SBID" pr="$old" reason="$odc mergeable=$omg"
            echo "final PR: $REPO -> $old ($onote)"
            return 0
        fi
    fi
    found=$(n1_queue_final_pr_find "$nwo" "$SB" "$def")
    if [ "$(head -n1 "$marker" 2>/dev/null)" = "$RUN_ID" ]; then mst=$(sed -n 2p "$marker"); fi
    if [ -z "$found" ] && [ -z "$mst" ]; then
        reused=0
        printf '%s\npending\n' "$RUN_ID" > "$marker"
        git -C "$REPO" worktree remove --force "$wt" >/dev/null 2>&1 || true
        if ! { git -C "$REPO" fetch -q origin "+refs/heads/$SB:refs/remotes/origin/$SB" \
                && git -C "$REPO" worktree add -q --detach "$wt" "refs/remotes/origin/$SB"; } </dev/null >/dev/null 2>&1; then
            why=worktree-failed
        elif out=$(bash -c "$(n1_queue_final_cmd "$wt" "$N1H" "$RUN_ID" "n1-${QUEUE_ID}-${SBID}-final-$NUM" "$SBID" "$def" "$body" "$draft" "$RUN_MODE")" </dev/null 2>&1) \
                && sid=$(n1_queue_parse_launch "$out") && [ -n "$sid" ]; then
            echo "final PR: $REPO session launched ($sid)"
            await_bg "$sid" "$SBID" "$N1H"
            [ "$AWAIT_WHY" = done ] || why="$AWAIT_WHY"
            case "$AWAIT_WHY" in agents-unreadable|missing|timeout-unstopped) ended=0 ;; esac   # session may still run in $wt
        else
            why=launch-failed
        fi
        # A session of unknown fate keeps its cwd; the next run's pre-add remove cleans it.
        [ "$ended" = 1 ] && { git -C "$REPO" worktree remove --force "$wt" >/dev/null 2>&1 || true; }
        printf '%s\ndone\n' "$RUN_ID" > "$marker"
        found=$(n1_queue_final_pr_find "$nwo" "$SB" "$def")
    elif [ -z "$found" ] && [ "$mst" = pending ]; then
        why=interrupted
    fi
    [ -n "$found" ] || { final_none "$REPO" "$why"; return 0; }
    IFS=$'\t' read -r url isd <<< "$found"
    IFS=$'\t' read -r mg mss <<< "$(n1_queue_pr_mergeable "$url")"
    mg="${mg:-UNKNOWN}"
    # A reused PR may predate children that landed later: the runner (no session) refreshes its body and, when every
    # child landed, marks it ready; the note stays only when that fails.
    if [ "$reused" = 1 ]; then
        timeout -k 30 30 gh pr edit --body-file "$body" -- "$url" </dev/null >/dev/null 2>&1 || note="body-not-refreshed"
        if [ -z "$note" ] && [ "$draft" = 0 ] && [ "$isd" = true ] && timeout -k 30 30 gh pr ready -- "$url" </dev/null >/dev/null 2>&1; then isd=false; fi
    fi
    dcell=ready; [ "$isd" = true ] && dcell=draft
    if [ "$draft" = 1 ] && [ "$isd" != true ]; then note="draft-mismatch (expected draft)"; fi
    if [ "$draft" = 0 ] && [ "$isd" = true ]; then note="draft-mismatch (expected ready)"; fi
    n1_queue_final_pr_set "$QUEUE" "$REPO" "$url" "$dcell" "$mg${mss:+ ($mss)}" "$note" || echo "final PR: $REPO not recorded in queue.md"
    ev final_pr_opened ticket="$SBID" pr="$url" reason="$dcell mergeable=$mg"
    echo "final PR: $REPO -> $url ($dcell, mergeable $mg${mss:+ ($mss)})"
    FM_NOTE=""
    final_merge "$NUM" "$REPO" "$N1H" "$url" "$draft" "$isd" "$mg" "$def" "$SB" "$reused"
    n1_queue_final_pr_set "$QUEUE" "$REPO" "$url" "$dcell" "$mg${mss:+ ($mss)}" "${note:+$note; }${pnote:+$pnote; }$FM_NOTE" || echo "final PR: $REPO not recorded in queue.md"
}

# final_prs — N1-293: runs with an integration branch only (story, N1-446 queue), once every Plan row is terminal (none pending, held, in-progress or
# awaiting-human; a later --run reaches this tail again). One final_pr per distinct Repo cell in Plan order, with that
# repo's first row number and N1 Home. A halted run never gets here (halt_now exits first).
final_prs() {
    local seen=$'\n' NUM="" REPO="" N1H=""
    if [ -n "$(n1_queue_pending_rows "$QUEUE" 'pending|held|in-progress|awaiting-human')" ]; then
        echo "final PRs: skipped (rows still open)"
        return 0
    fi
    # N1-447: a queue branch whose predecessor final PR merged is rebased first (no-op otherwise), so final_pr sees the row state.
    if [ "$RUN_MODE" = queue ]; then bash "$N1_ROOT/scripts/n1-queue-chain.sh" --own "queue/$RUN_STORY_ID" "$QUEUE" </dev/null; fi
    while IFS=$'\t' read -r NUM _ REPO N1H _ _; do
        case "$seen" in *$'\n'"$REPO"$'\n'*) continue ;; esac
        seen="$seen$REPO"$'\n'
        final_pr "$NUM" "$REPO" "$N1H" </dev/null
    done < <(n1_queue_pending_rows "$QUEUE" '.*')
}

CHAIN_ESC=""   # set by finalize (ticket id) before it removes the question file

# chain_child_escalated <ticket> <n1-home> — exit 0 when the child has a pending escalation: an unanswered
# mirrored question (no relay marker, or the question newer than it), or more "- [headless]" escalation
# entries in its overview than answered ask-mode ledger rows. Stopping such a child would pre-empt the
# human's answer and let the chain merge past a stop-list gate (N1-240 SEC-1). Fails closed.
chain_child_escalated() {
    local qf="$N1_QUEUE_DIR/.question-$1.json" rf="$N1_QUEUE_DIR/.relay-$1" ov="$2/memory/$1/overview.md"
    [ -e "$N1_QUEUE_DIR/.escalated-$1" ] && return 0   # persisted by finalize, reset by its next run
    if [ -e "$qf" ] && { [ ! -e "$rf" ] || [ "$qf" -nt "$rf" ]; }; then return 0; fi
    [ -f "$ov" ] || return 1
    # Per step: an escalation line "- [headless] <step>: ..." needs its own ask-mode answer row
    # "| <step> | headless | ... | headless: ask-mode answer |"; a step with more entries than rows is pending,
    # so extra rows of one step cannot hide another step's escalation.
    awk '/^- \[headless\] /{s=$3; sub(/:$/,"",s); e[s]++}
        /^\|[^|]*\| *headless *\|.*\| *headless: ask-mode answer *\|/{split($0,f,"|"); s=f[2]; gsub(/^ +| +$/,"",s); a[s]++}
        END{for(s in e) if(e[s]>a[s]) exit 0; exit 1}' "$ov" 2>/dev/null
}

# chain_finish <num> <ticket> <repo> <n1-home> <model> <pr-url> — the deterministic fullAuto chain.
# Tag rows: no-op unless chain_authorized. It waits for the child session to go idle (a child blocked for
# BG_POLL_GRACE polls is stopped; it may still run CI watch or its own prose chain), skips when the PR is already
# MERGED or not OPEN, else launches a bg `n1-finish <ticket> chained` session and waits for it. Blocking on purpose:
# the next child must branch from the merged default branch. In tag mode the runner never merges: n1-finish merges
# only at the reviewed pin, and the merge-deny hook still applies.
# Story rows (N1-292, story_env sets SB): no chain_authorized gate. After the same wait and escalation guard, the
# runner merges the PR itself into SB (story_merge).
# .chained-<ticket> (line 1 run id, line 2 pending|launched|done) is written before the gh check, so the chain is
# evaluated once per run, also across a runner restart. A restart finding it pending (launch or merge intended, not
# confirmed) re-evaluates a still-OPEN PR.
# Every exit writes a "[NUM] TICKET chain: ..." line to runner.log (N1-240).
chain_finish() {
    local NUM="$1" TICKET="$2" REPO="$3" N1H="$4" MODEL="$5" URL="$6"
    local marker mstate rc=0 csid fsid st pst="" agents out poll waited=0 fails=0 miss=0 idle=0 blk=0 chk stopped=0 asked="" mg="" why=finish-timeout SB SBID aurl
    # N1-240: every exit writes a runner.log line. The raw id is not echoed (it failed validation).
    case "$TICKET" in ''|*[!A-Za-z0-9_-]*) echo "[$NUM] chain: skipped (invalid-ticket-id)"; return 0 ;; esac
    story_env "$REPO" || { chain_note "$NUM" "$TICKET" story-branch-invalid; return 0; }
    # N1-292: a story row is merged by the runner (story_merge); only tag rows need chain_authorized.
    [ -n "$SB" ] || chain_authorized "$N1H" || { echo "[$NUM] $TICKET chain: skipped (chain_authorized=false)"; return 0; }
    marker="$N1_QUEUE_DIR/.chained-$TICKET"
    poll=$(n1_queue_val pollSeconds)
    mark() { printf '%s\n%s\n' "$RUN_ID" "$1" > "$marker"; }
    mstate=$(sed -n 2p "$marker" 2>/dev/null)
    # SEC-1: a story row never skips the wait and the escalation guard on a pending marker (the marker is writable by
    # the child); the pending marker only means "merge intended", and story_merge only records an already-MERGED PR.
    if [ "$(head -n1 "$marker" 2>/dev/null)" = "$RUN_ID" ] && { [ -z "$SB" ] || [ "$mstate" != pending ]; }; then
        # Chain already evaluated this run (restart): never launch a second finish for a confirmed launch;
        # reconcile an orphaned -fin session. Only a marker still "pending" (crash between the marker and
        # the confirmed launch) with an OPEN PR and no live session falls through to launch the owed finish.
        if [ -n "$SB" ]; then
            # N1-292: a story row has no -fin session to reconcile. A pending marker takes the wait and guard path
            # below, then story_merge (head-pinned; it only records an already-MERGED PR). Any other marker records a PR
            # merged into SB whose Outcome is not merged yet (Done session included), and otherwise does nothing.
            aurl=$(n1_queue_attested_pr "$QUEUE" "$TICKET" "$N1H")
            if [ "$(_n1_queue_run_outcome "$QUEUE" "$TICKET")" != merged ] \
                && [ "$(n1_queue_pr_view "$aurl" | cut -f1,2)" = "MERGED"$'\t'"$SB" ] \
                && n1_queue_pr_in_repo "$aurl" "$REPO" "$QUEUE"; then
                story_merged "$NUM" "$TICKET" "$REPO" "$N1H" "$aurl" merged
            else
                echo "[$NUM] $TICKET chain: already evaluated (marker=${mstate:-unknown})"
            fi
            return 0
        else
            chain_reconcile "$NUM" "$TICKET" "$REPO" "$N1H" "$URL" "n1-${QUEUE_ID}-${TICKET}-${NUM}-fin" "$poll" "$mstate" || rc=$?
            [ "$rc" -eq 10 ] || { echo "[$NUM] $TICKET chain: already evaluated (marker=${mstate:-unknown})"; return 0; }
        fi
    else
    csid=$(n1_queue_session_id "$QUEUE" "$TICKET")
    case "$csid" in orca:*) csid="" ;; esac  # N1-225: an Orca worker has already settled (worker_done/exited) here
    [ -n "$csid" ] && echo "[$NUM] $TICKET chain: waiting for child session $csid (up to ${TIMEOUT_SECS}s)"
    while true; do
        if agents=$(bash -c "$(n1_bg_cmd agents)" 2>/dev/null) && printf '%s' "$agents" | jq -e . >/dev/null 2>&1; then
            drain_stop "$agents"
            [ -n "$csid" ] || break
            case "$(n1_queue_bg_state "$agents" "$csid")" in
                working) idle=0; blk=0 ;;
                blocked)
                    # N1-240: a child parked on a question after its PR never goes idle on its own; waiting
                    # would end in finish-child-busy. Stop it and chain only when the block is benign: a
                    # pending escalation keeps the row awaiting-human, and the stop must be confirmed
                    # (re-read up to BG_POLL_GRACE times, the stop is not instantaneous) before n1-finish launches.
                    idle=0
                    if [ "$CHAIN_ESC" = "$TICKET" ] || chain_child_escalated "$TICKET" "$N1H"; then
                        chain_note "$NUM" "$TICKET" child-escalated; return 0
                    fi
                    blk=$((blk + 1))
                    if [ "$blk" -ge "$BG_POLL_GRACE" ]; then
                        bash -c "$(n1_bg_cmd stop "$csid")" >/dev/null 2>&1
                        for ((chk = 0; chk < BG_POLL_GRACE; chk++)); do
                            if agents=$(bash -c "$(n1_bg_cmd agents)" 2>/dev/null) && printf '%s' "$agents" | jq -e . >/dev/null 2>&1 \
                                && case "$(n1_queue_bg_state "$agents" "$csid")" in working|blocked) false ;; esac; then
                                stopped=1; break
                            fi
                            nap "$poll"
                        done
                        [ "$stopped" = 1 ] || { chain_note "$NUM" "$TICKET" child-stop-failed; return 0; }
                        echo "[$NUM] $TICKET chain: stopped blocked child ($csid)"
                        break
                    fi ;;
                missing) blk=0; idle=$((idle + 1)); [ "$idle" -ge "$BG_POLL_GRACE" ] && break ;;
                *) break ;;
            esac
        fi
        [ "$waited" -ge "$TIMEOUT_SECS" ] && { chain_note "$NUM" "$TICKET" finish-child-busy; return 0; }
        nap "$poll"; waited=$((waited + poll))
    done
    # N1-240 SEC-1: every exit of the wait loop (no session id, missing, done, failed, stopped) and the restart
    # sweep pass here; a child with a pending escalation is never chained, whatever state it reports.
    if [ "$CHAIN_ESC" = "$TICKET" ] || chain_child_escalated "$TICKET" "$N1H"; then
        chain_note "$NUM" "$TICKET" child-escalated; return 0
    fi
    mark pending || { chain_note "$NUM" "$TICKET" marker-write-failed; return 0; }
    fi
    if [ -n "$SB" ]; then story_merge "$NUM" "$TICKET" "$REPO" "$N1H"; return 0; fi
    st=$(n1_queue_pr_state "$URL")
    case "$st" in
        MERGED) mark done; chain_merged "$NUM" "$TICKET" "$REPO" "$N1H" "$URL"; return 0 ;;
        OPEN) ;;
        '') mark done; chain_note "$NUM" "$TICKET" pr-state-unreadable; return 0 ;;
        *) mark done; chain_note "$NUM" "$TICKET" pr-not-open; return 0 ;;
    esac
    out=$(bash -c "$(n1_queue_finish_cmd "$REPO" "$TICKET" "$MODEL" "$RUN_ID" "n1-${QUEUE_ID}-${TICKET}-${NUM}-fin")" 2>&1)
    if ! fsid=$(n1_queue_parse_launch "$out"); then
        mark done; chain_note "$NUM" "$TICKET" finish-launch-failed
        return 0
    fi
    mark launched
    echo "[$NUM] $TICKET n1-finish chained ($fsid)"
    waited=0
    while [ "$waited" -le "$TIMEOUT_SECS" ]; do
        # N1-422 (Orca only): the worker may merge its own PR while this finish waits or sits blocked on the moved head.
        # Read the PR on every poll: MERGED or closed ends the wait at once; an unreadable read never ends it.
        if [ -n "${ORCA_RUN:-}" ]; then
            pst=$(n1_queue_pr_state "$URL")
            case "$pst" in
                MERGED) mg=1 ;;  # CR-2: the wait ends once the finish session is no longer working (it is still cleaning up)
                ''|OPEN) ;;
                *) why=finish-pr-not-open; break ;;
            esac
        fi
        if agents=$(bash -c "$(n1_bg_cmd agents)" 2>/dev/null) && printf '%s' "$agents" | jq -e . >/dev/null 2>&1; then
            fails=0
            st=$(n1_queue_bg_state "$agents" "$fsid")
            [ -n "$mg" ] && [ "$st" != working ] && [ "$st" != missing ] && { why=finish-merged; break; }
            case "$st" in
                done|failed) why=finish-stopped; break ;;
                # a missing session keeps the grace even after MERGED (it may still be cleaning up)
                missing) miss=$((miss + 1)); [ "$miss" -ge "$BG_POLL_GRACE" ] && { why=finish-not-listed; [ -n "$mg" ] && why=finish-merged; break; } ;;
                blocked)
                    # N1-422: on Orca a blocked finish needs a human only while its PR is still OPEN.
                    if [ -z "$asked" ] && { [ -z "${ORCA_RUN:-}" ] || [ "$pst" = OPEN ]; }; then
                        asked=1
                        ev escalated ticket="$TICKET" session="$fsid" reason="chained n1-finish needs you"
                    fi ;;
                *) asked=""; miss=0 ;;
            esac
        else
            fails=$((fails + 1))
            [ "$fails" -ge "$BG_POLL_GRACE" ] && { why=finish-agents-unreadable; break; }
        fi
        nap "$poll"; waited=$((waited + poll))
    done
    # N1-422: a merge after the "needs you" escalation tells the watching session the question no longer applies.
    [ "$why" = finish-merged ] && [ -n "$asked" ] && ev escalation_retracted ticket="$TICKET" session="$fsid" reason="PR merged"
    # CR-1: a merged or closed PR with a blocked finish is stopped here; DRAIN would re-escalate it.
    if [ "$why" = finish-timeout ] || [ "$why" = finish-merged ] || [ "$why" = finish-pr-not-open ]; then
        bash -c "$(n1_bg_cmd stop "$fsid")" >/dev/null 2>&1
    else
        DRAIN+=("$fsid"$'\t'"$TICKET"$'\t'"$N1H")
    fi
    st=$(n1_queue_pr_state "$URL")
    case "$st" in
        MERGED) chain_merged "$NUM" "$TICKET" "$REPO" "$N1H" "$URL" ;;
        '') chain_note "$NUM" "$TICKET" pr-state-unreadable ;;
        *) chain_note "$NUM" "$TICKET" "$why" ;;
    esac
}

# run_bg — background sessions, still sequential: launch the next pending ticket only when
# no launched child is working. blocked -> awaiting-human (no strike) and the queue moves on.
# Working time is capped by subtaskTimeoutMinutes; at end of queue, parked rows are polled
# for up to subtaskTimeoutMinutes after the last park, then left awaiting-human (never relaunched).
# A finished child (pr/escalated) queues into DRAIN and is stopped only once
# drain_stop sees it idle (done/failed) — not immediately on the terminal step.
run_bg() {
    local POLL AGENTS WORKING ROW NUM TICKET REPO N1H MODEL STATUS STATE OUTCOME SID
    # ponytail: WORKED/SINCE_PARK live only in this process's memory. If the runner
    # crashes and restarts (busy guard lets a new run start once the old pid is dead),
    # both budgets reset to 0 even though the background sessions survived the crash —
    # a ticket already 170 of 180 minutes in gets a fresh 180. Add persisted elapsed-time
    # tracking (e.g. derive from the Runs row's Started timestamp) if crash-resume timing
    # accuracy matters; no test or AC currently requires it.
    local SINCE_PARK=0 AGENT_FAILS=0 HELD_WAIT=0 HELD BG_TICKS=0
    local -a WORKED=()
    local -a MISSING=()
    POLL=$(n1_queue_val pollSeconds)
    while true; do
        # Test-only tick cap, as in run_orca: a parked row keeps this loop alive with no time bound (N1-674).
        if [[ "${N1_QUEUE_TEST_MAX_TICKS:-}" =~ ^[0-9]+$ ]] && [ "$((BG_TICKS += 1))" -gt "$N1_QUEUE_TEST_MAX_TICKS" ]; then
            echo "N1_QUEUE_TEST_MAX_TICKS=$N1_QUEUE_TEST_MAX_TICKS reached: stopping (test-only cap)"
            kill -TERM "$$"; exit 143
        fi
        pr_merge_poll   # N1-676 AC2
        n1_queue_mail_retry "$N1_QUEUE_DIR"   # N1-759: re-send failed waking mails
        # An unreadable session list skips the tick: never treat a CLI hiccup as dead children.
        if ! AGENTS=$(bash -c "$(n1_bg_cmd agents)" 2>/dev/null) || ! printf '%s' "$AGENTS" | jq -e . >/dev/null 2>&1; then
            AGENT_FAILS=$((AGENT_FAILS + 1))
            if [ "$AGENT_FAILS" -ge "$BG_POLL_GRACE" ]; then
                halt "HALTED: background session list unreadable for $BG_POLL_GRACE polls in a row"
            fi
            nap "$POLL"
            continue
        fi
        AGENT_FAILS=0
        drain_stop "$AGENTS"
        n1_queue_apply_adds "$QUEUE" || true   # N1-617: rows staged by n1-queue --add join the Plan here
        WORKING=0
        while IFS=$'\t' read -r -u 3 NUM TICKET REPO N1H MODEL STATUS; do
            SID=$(n1_queue_session_id "$QUEUE" "$TICKET")
            # N1-82: in-progress with no Session cell = the runner died between launch and the Runs
            # write. Adopt the live session this run launched instead of failing and relaunching the row.
            if [ -z "$SID" ]; then
                SID=$(live_row_sid "$NUM" "$TICKET" "$AGENTS")
                if [ -n "$SID" ]; then
                    echo "| $TICKET | $(date -u +%Y-%m-%dT%H:%M:%SZ) | | | | $SID |" >> "$QUEUE"
                    echo "[$NUM] $TICKET adopted live session ($SID)"
                fi
            fi
            STATE=$(n1_queue_bg_state "$AGENTS" "$SID")
            # NP-216: overview.md is ground truth, bg state is only a liveness hint — a
            # finished child can report working/blocked/missing on a stale or vanished
            # session. Reconcile before trusting STATE, so a done ticket is never timed
            # out, retried, or parked awaiting-human.
            OUTCOME=$(n1_queue_child_status "$N1H/memory/$TICKET/overview.md" 0 1)
            if [ "$OUTCOME" = "pr" ] || [ "$OUTCOME" = "no-pr" ] || [ "$OUTCOME" = "escalated" ]; then
                [ -n "$SID" ] && DRAIN+=("$SID"$'\t'"$TICKET"$'\t'"$N1H")
                finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "$OUTCOME" ""
                continue
            fi
            # N1-55: n1_queue_answer stops then bg-resumes a parked child. While its fresh relay
            # marker exists, a non-working/blocked reading is that gap, not a dead child: hold it
            # as working (no finalize, no grace burn, no end-of-queue exit). The hold accrues
            # WORKED, so a refreshed marker can't hold a dead child past the subtask timeout.
            case "$STATE" in
                working|blocked) ;;
                *) if n1_queue_relay_active "$N1_QUEUE_DIR" "$TICKET"; then
                       WORKED[NUM]=$(( ${WORKED[NUM]:-0} + POLL ))
                       if [ "${WORKED[NUM]}" -le "$TIMEOUT_SECS" ]; then WORKING=1; continue; fi
                       timeout_stop "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "$SID"
                       continue
                   fi ;;
            esac
            case "$STATE" in
                missing)
                    MISSING[NUM]=$(( ${MISSING[NUM]:-0} + 1 ))
                    if [ "${MISSING[NUM]}" -ge "$BG_POLL_GRACE" ]; then
                        finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "bg-session-not-listed"
                        continue
                    fi
                    WORKED[NUM]=$(( ${WORKED[NUM]:-0} + POLL ))
                    if [ "${WORKED[NUM]}" -le "$TIMEOUT_SECS" ]; then WORKING=1; continue; fi
                    timeout_stop "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "$SID"
                    ;;
                working)
                    MISSING[NUM]=0
                    if [ "$STATUS" = "awaiting-human" ]; then
                        n1_queue_row_status "$QUEUE" "$NUM" "in-progress"
                        rm -f "$N1_QUEUE_DIR/.esc-reason-$TICKET"
                        ev_resumed "$TICKET" "$SID"
                    fi
                    WORKED[NUM]=$(( ${WORKED[NUM]:-0} + POLL ))
                    if [ "${WORKED[NUM]}" -le "$TIMEOUT_SECS" ]; then WORKING=1; continue; fi
                    timeout_stop "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "$SID"
                    ;;
                blocked)
                    if [ "$STATUS" != "awaiting-human" ]; then
                        n1_queue_row_status "$QUEUE" "$NUM" "awaiting-human"
                        SINCE_PARK=0
                        rm -f "$N1_QUEUE_DIR/.relay-$TICKET"
                        echo "[$NUM] $TICKET -> awaiting-human"
                        PARKED[NUM]=1
                        escalate "$TICKET" "$N1H"
                    elif [ -e "$N1_QUEUE_DIR/.relay-$TICKET" ] && [ "$N1_QUEUE_DIR/.question-$TICKET.json" -nt "$N1_QUEUE_DIR/.relay-$TICKET" ]; then
                        # N1-55: an answered child re-blocked on a new question before any poll saw
                        # it working; dropping the marker escalates this question exactly once.
                        rm -f "$N1_QUEUE_DIR/.relay-$TICKET" "$N1_QUEUE_DIR/.esc-reason-$TICKET"
                        SINCE_PARK=0
                        echo "[$NUM] $TICKET -> awaiting-human (new question)"
                        escalate "$TICKET" "$N1H"
                    fi
                    ;;
                done)
                    # OUTCOME is "running" here (pr/escalated already
                    # finalized above): the bg session ended without the overview ever
                    # reaching a terminal step. N1-182: an off-script child may still have
                    # opened a PR without recording pr_url; that is a pr, not a retry.
                    OPEN_PR=$(n1_queue_child_open_pr "$TICKET" "$N1H" "$REPO" "${STARTED_AT[NUM]:-}")
                    # N1-638: or its PR already merged (same pr path; the chain records the merge).
                    [ -n "$OPEN_PR" ] || OPEN_PR=$(n1_queue_child_merged_pr "$TICKET" "$N1H" "$REPO" "${STARTED_AT[NUM]:-$(n1_queue_started_epoch "$QUEUE" "$TICKET")}" "$QUEUE")
                    if [ -n "$OPEN_PR" ]; then
                        finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "pr" "" "" "$OPEN_PR"
                    else
                        finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "child-exited-incomplete"
                    fi
                    ;;
                failed|*) finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "bg-state:$STATE" ;;
            esac
        done 3< <(n1_queue_pending_rows "$QUEUE" 'in-progress|awaiting-human')

        if [ "$WORKING" = 0 ]; then
            ROW=$(n1_queue_pending_rows "$QUEUE" | head -1)
            if [ -n "$ROW" ]; then
                launch_bg "$ROW" "$AGENTS"
                HELD_WAIT=0
            else
                # N1-64/N1-114: held rows (same-plan blocker) are never launched directly; the
                # sweep releases one to pending once the user merges its blocker's PR.
                HELD=$(n1_queue_held_sweep "$QUEUE")
                if [ -n "$(n1_queue_pending_rows "$QUEUE")" ]; then
                    # N1-114: the sweep just released a row; the next tick launches it, whatever the held timeout says.
                    HELD_WAIT=0
                elif [ -n "$(n1_queue_parked_rows "$QUEUE")" ]; then
                    # N1-674 D1: parked rows wait on the human with no time bound, so the runner (and the queue
                    # session watch) stays up. Held rows keep their old bound: subtaskTimeoutMinutes after the last park.
                    # ponytail: SINCE_PARK is not reset after that expiry, so a row held later in the same park episode
                    # expires on its next sweep; give held rows their own timer if --add of held rows during a park matters.
                    HELD_WAIT=0
                    if [ "$SINCE_PARK" -ge "$TIMEOUT_SECS" ] && [ "$HELD" -gt 0 ]; then
                        n1_queue_held_expire "$QUEUE"; echo "held rows expired (blocker not merged)"
                    fi
                elif [ "$HELD" -gt 0 ] && [ "$HELD_WAIT" -lt "$TIMEOUT_SECS" ]; then
                    HELD_WAIT=$((HELD_WAIT + POLL))
                else
                    [ "$HELD" -gt 0 ] && { n1_queue_held_expire "$QUEUE"; echo "held rows expired (blocker not merged)"; }
                    break
                fi
            fi
        fi
        SINCE_PARK=$((SINCE_PARK + POLL))
        nap "$POLL"
    done
}

# --- Orca orchestration backend (N1-225) --------------------------------------
ORCA_RUN=""

# orca_row_of_task <task> — "<ticket>\t<dispatch>" of the Runs row whose Session cell is orca:<task>/<dispatch>.
orca_row_of_task() { n1_orca_row_of_task "$QUEUE" "$1"; }

# orca_n1h_of <ticket> — the ticket's N1 Home cell (last Plan row for it).
orca_n1h_of() {
    awk -F'|' -v tk="$1" '{ n = $2; t = $3; h = $6
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", n); gsub(/^[[:space:]]+|[[:space:]]+$/, "", t); gsub(/^[[:space:]]+|[[:space:]]+$/, "", h) }
        n ~ /^[0-9]+$/ && t == tk { r = h } END { print r }' "$QUEUE"
}

# launch_orca <pending-row> — task, identity sentinel, then worker. The Runs row is written once the dispatch
# exists; .launch-<num> holds "<run-id> <task>" so a runner that dies in between adopts the worker, never relaunches.
launch_orca() {
    local NUM TICKET REPO N1H MODEL STARTED TASK DISP WT="" SB SBID
    IFS=$'\t' read -r NUM TICKET REPO N1H MODEL _ <<< "$1"
    STARTED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    STARTED_AT[NUM]=$(date +%s)
    # N1-813: without config.json at the row's N1 Home the child would fall back to an in-repo .n1/ (n1_home); fail the
    # row before any mark, memory write or launch. Covers saved plans, --add rows and re-validated rows.
    if [ ! -f "$N1H/config.json" ]; then
        echo "| $TICKET | $STARTED | | | | |" >> "$QUEUE"
        finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "no-n1-config" "" nodefer
        return
    fi
    n1_queue_row_status "$QUEUE" "$NUM" "in-progress"
    # Re-queued ticket: forget the previous run's tag release (NP-199).
    n1_write_frontmatter "$N1H/memory/$TICKET/overview.md" queue_tag_removed false || true
    # A leftover worktree named like the ticket: Orca may rename a new one, and the child would then miss its
    # sentinel. N1-271: when overview.md's workspace_path is that worktree (and the only one with the name), the worker
    # resumes in it (branch and memory intact). Anything else fails the row (no retry, fail closed).
    if n1_orca_worktree_taken "$TICKET" \
        && { ! n1_orca_identity_guard "$N1H" "$TICKET" "$ORCA_RUN" >/dev/null \
            || ! WT=$(n1_orca_worktree_resumable "$TICKET" "$N1H/memory/$TICKET/overview.md" "$REPO"); }; then
        echo "| $TICKET | $STARTED | | | | |" >> "$QUEUE"
        finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "orca-worktree-name-taken" "" nodefer
        return
    fi
    if ! story_env "$REPO"; then
        echo "| $TICKET | $STARTED | | | | |" >> "$QUEUE"
        finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "story-branch-invalid" "" nodefer
        return
    fi
    if ! TASK=$(n1_orca_task_create "$ORCA_RUN" "$TICKET"); then
        echo "| $TICKET | $STARTED | | | | |" >> "$QUEUE"
        finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "orca-task-create"
        return
    fi
    rm -f "$N1_QUEUE_DIR/.hb-$TICKET" "$N1_QUEUE_DIR/.stall-$TICKET"   # N1-315: a late beacon after finalize must not be the new baseline
    if ! printf '%s %s\n' "$RUN_ID" "$TASK" > "$N1_QUEUE_DIR/.launch-$NUM" \
        || ! N1_STORY_ID="$SBID" N1_STORY_BRANCH="$SB" n1_orca_sentinel_write "$N1H" "$TICKET" "$REPO" "$RUN_ID" "$ORCA_RUN" "$TASK" \
        || { [ -n "$WT" ] && ! n1_orca_sentinel_set "$N1H" "$TICKET" N1_ORCA_RESUME 1; }; then
        # No child is ever started without its unattended identity.
        echo "| $TICKET | $STARTED | | | | |" >> "$QUEUE"
        finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "sentinel-unwritable"
        return
    fi
    if ! DISP=$(N1_STORY_ID="$SBID" N1_STORY_BRANCH="$SB" n1_orca_worker_start "$ORCA_RUN" "$TASK" "$TICKET" "$REPO" "$MODEL" "$WT"); then
        # A timeout or lost response does not prove the worker never started: drop the identity only when a readable
        # worker list shows no worker for this task (else it stays; the user stops the worker in Orca).
        if L=$(n1_orca_liveness "$ORCA_RUN") && ! awk -F'\t' -v k="$TASK" '$2 == k { f = 1 } END { exit !f }' <<< "$L"; then
            n1_orca_sentinel_rm "$N1H" "$TICKET" "$TASK"
        fi
        echo "| $TICKET | $STARTED | | | | |" >> "$QUEUE"
        echo "[$NUM] $TICKET launch failed: $DISP"
        # Orca forbids a blind relaunch after a failed worker-start (residual resources): no deferred retry.
        finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "$DISP" "" nodefer
        return
    fi
    n1_orca_sentinel_set "$N1H" "$TICKET" N1_ORCA_DISPATCH "$DISP"
    echo "| $TICKET | $STARTED | | | | orca:$TASK/$DISP |" >> "$QUEUE"
    rm -f "$N1_QUEUE_DIR/.esc-reason-$TICKET" "$N1_QUEUE_DIR/.ask-$TICKET"
    ev ticket_started ticket="$TICKET" session="orca:$TASK/$DISP"
    echo "[$NUM] $TICKET launched as Orca worker ($DISP)${WT:+, resumed in its existing worktree}"
}

# orca_settle <task> [defer] — release the worker, drop its sentinel, run the owed fullAuto chain (once). Uses run_orca's
# SETTLED/OWED/DEFERRED (dynamic scope). A task whose row is still in flight waits.
# N1-422: "defer" (a "stopped (finished)" notice: the worker only ended a turn and may resume and merge its own PR)
# releases the worker and frees its slot once, but keeps the task owed: no SETTLED, no chain, sentinel and markers kept,
# so worker_done, the owed expiry or orca_merged_sweep (its PR merged, N1-478) still settle and chain it.
orca_settle() {
    local TASK="$1" T DISP ROW NUM TICKET REPO N1H MODEL URL SB SBID fb=1
    [[ "$SETTLED" == *" $TASK "* ]] && return
    IFS=$'\t' read -r T DISP <<< "$(orca_row_of_task "$TASK")"
    [ -n "$T" ] || return
    [ -z "$(n1_queue_pending_rows "$QUEUE" 'in-progress|awaiting-human' | awk -F'\t' -v t="$T" '$2 == t')" ] || return
    if [ "${2:-}" = defer ]; then
        [[ "$OWED" == *" $TASK "* && "$DEFERRED" != *" $TASK "* ]] || return
        DEFERRED="$DEFERRED$TASK "
        printf '%s\n' "$DISP" > "$N1_QUEUE_DIR/.deferred-${TASK//\//_}"   # survives a runner restart (restored with OWED)
        n1_orca_release "$DISP"
        # N1-478 AC3: once per task (the DEFERRED guard; .deferred- restores it after a restart). A pr row whose worker
        # ended its turn before its own finish (no ## Finish block) gets one watch line with the resume command.
        N1H=$(n1_queue_pending_rows "$QUEUE" pr | awk -F'\t' -v t="$T" '$2 == t { print $4 }' | tail -1)
        # N1-760: the reason (review FAIL/no pin, conflict, other) goes into the event and mail, and the .owed-reason- marker
        # hands the row to a human: after the bounded owed wait the runner no longer stays alive for it (owed_waiting).
        if [ -n "$N1H" ] && ! grep -q '^## Finish' "$N1H/memory/$T/overview.md" 2>/dev/null; then
            local WHY; WHY=$(n1_queue_owed_reason "$N1H" "$T")
            printf '%s\n' "$WHY" > "$N1_QUEUE_DIR/.owed-reason-$T"
            echo "[orca] $T worker ended its turn after the PR without finishing (owed: $WHY)"
            ev worker_owed ticket="$T" reason="$WHY"
        fi
        return
    fi
    SETTLED="$SETTLED$TASK "; OWED="${OWED// $TASK / }"; DEFERRED="${DEFERRED// $TASK / }"
    rm -f "$N1_QUEUE_DIR/.deferred-${TASK//\//_}"
    n1_orca_release "$DISP"
    ROW=$(n1_queue_pending_rows "$QUEUE" pr | awk -F'\t' -v t="$T" '$2 == t' | tail -1)
    if [ -n "$ROW" ]; then
        IFS=$'\t' read -r NUM TICKET REPO N1H MODEL _ <<< "$ROW"
        URL=$(n1_queue_child_pr_url "$N1H/memory/$TICKET/overview.md")
        chain_finish "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "$URL" </dev/null
        URL=$(n1_queue_attested_pr "$QUEUE" "$TICKET" "$N1H")   # N1-268: only a PR attributed to this run is recorded merged
        # N1-268: a worker that merged its own PR (its own fullAuto finish) is recorded merged even when the
        # runner's chain did not run or did not merge.
        # CR-2: a story or queue-integration row is recorded only for a PR merged into its integration branch; story_merge records every valid merge.
        if [ -n "$RUN_MODE" ]; then
            story_env "$REPO" && [ "$(n1_queue_pr_view "$URL" | cut -f1,2)" = "MERGED"$'\t'"$SB" ] || fb=0
        fi
        if [ "$fb" = 1 ] && [ "$(_n1_queue_run_outcome "$QUEUE" "$TICKET")" != merged ] && [ "$(n1_queue_pr_state "$URL")" = MERGED ] \
            && n1_queue_pr_in_repo "$URL" "$REPO" "$QUEUE" \
            && n1_queue_pr_owned "$QUEUE" "$TICKET" "$URL"; then   # N1-619/N1-624: the URL is child-writable (N1-609); repo and ticket bound
            n1_queue_runs_outcome "$QUEUE" "$TICKET" merged "$URL"
            n1_queue_merged_event "$EVENTS" "$QUEUE_ID" "$RUN_ID" "$TICKET" pr="$URL" session="$(n1_queue_session_id "$QUEUE" "$TICKET")"
            echo "[$NUM] $TICKET -> merged $URL"
            chain_clean "$NUM" "$TICKET" "$REPO" "$N1H"
        fi
    fi
    # Last: a restart re-owes a pr row only while its sentinel still names the task, so a crash mid-chain re-runs it.
    n1_orca_sentinel_rm "$(orca_n1h_of "$T")" "$T" "$TASK"
    rm -f "$N1_QUEUE_DIR/.ask-$T" "$N1_QUEUE_DIR/.esc-reason-$T" "$N1_QUEUE_DIR/.owed-reason-$T"   # N1-309: a final row's question marker must not outlive it; N1-760 owed marker too
}

# orca_merged_sweep — N1-478 AC5: an owed pr row whose PR is MERGED (the user merged it while its worker was owed) is
# settled now (orca_settle -> chain_finish -> chain_merged -> n1-finish), not at the owed expiry, so ## Schedule successors
# start. N1-422: a task whose worker-list liveness is live is never touched (it may merge its own PR and run its own
# finish), nor is a deferred task with recent activity (released dispatches read exited/done even when resumed);
# otherwise only a deferred task, a worker exited/done, or one gone from a readable list. Uses run_orca's
# OWED/DEFERRED/LIVE/LIVE_OK/LAST_PRCHK (dynamic scope). ponytail: one sweep with gh reads per 120 s for all owed rows;
# per-row timers if many owed rows ever make that bursty.
orca_merged_sweep() {
    local TASK T DISP L S N1H URL did_read=0 now SWEEPING=""
    [ "$OWED" != " " ] || return 0
    now=$(date +%s); [ $((now - LAST_PRCHK)) -ge 120 ] || return 0
    for TASK in $OWED; do
        IFS=$'\t' read -r T DISP <<< "$(orca_row_of_task "$TASK")"
        [ -n "$T" ] && [ -n "$DISP" ] || continue
        IFS=$'\t' read -r L S <<< "$(awk -F'\t' -v d="$DISP" '$1 == d { print $3 "\t" $4; exit }' <<< "$LIVE")"
        [ "$L" = live ] && continue
        if [[ "$DEFERRED" != *" $TASK "* ]] && [ "$L" != exited ] && [ "$S" != done ] \
            && { [ -n "$L" ] || [ "$LIVE_OK" != 1 ]; }; then continue; fi
        N1H=$(n1_queue_pending_rows "$QUEUE" pr | awk -F'\t' -v t="$T" '$2 == t { print $4 }' | tail -1)
        [ -n "$N1H" ] || continue
        # A deferred task was released, so Orca reports its dispatch exited/done even if the worker resumed (after a
        # "finished" stop notice) and is merging its own PR: settle it only once it shows no activity in the window.
        # N1-725: Step 6 writes ## Finish and step: done together, so both mean the finish already ran and activity cannot be a
        # mid-flight merge (03b writes Delivery lines under ## Finish earlier, so the heading alone is not enough).
        if [[ "$DEFERRED" == *" $TASK "* ]] && ! { grep -q '^## Finish' "$N1H/memory/$T/overview.md" 2>/dev/null \
            && [ "$(n1_read_frontmatter "$N1H/memory/$T/overview.md" step)" = done ]; }; then
            local WIN=$(( STALL_SECS > 0 ? STALL_SECS : 600 )) HB
            HB=$(cut -f1 "$N1_QUEUE_DIR/.hb-$T" 2>/dev/null)
            [[ "$HB" =~ ^[0-9]+$ ]] && [ $((now - HB)) -le "$WIN" ] && continue
            n1_queue_recent_activity "$N1H" "$T" "$WIN" && continue
        fi
        URL=$(n1_queue_child_pr_url "$N1H/memory/$T/overview.md")
        [ -n "$URL" ] || continue
        did_read=1
        [ "$(n1_queue_pr_state "$URL")" = MERGED ] || continue
        echo "[orca] $T PR merged while its worker is owed: settling"
        # chain_finish_merged acts only here, and only unless the runner's own -fin launch is confirmed: a .chained-<ticket>
        # marker in state launched/done means -fin ran (chain_merged falls back to chain_clean); a missing or pending one
        # (restart before the launch was confirmed) proves nothing, so the owed finish is still launched.
        SWEEPING=1
        case "$(sed -n 2p "$N1_QUEUE_DIR/.chained-$T" 2>/dev/null)" in launched|done) SWEEPING="" ;; esac
        orca_settle "$TASK"
        SWEEPING=""
    done
    [ "$did_read" = 0 ] || LAST_PRCHK=$now
}

# orca_idle_settle — N1-674 D3: an owed pr row whose worker Orca still reports live but that shows no beacon, no commit
# and no ticket-memory write for queue.stallMinutes (600 s when 0) is released by defer: its slot is freed, it is never
# chained or stopped (N1-422), and worker_done, the merged sweep or the owed expiry still settle it. Runs every tick
# (no rate limit). No readable beacon: a baseline is written and the window starts then. No readable worker list settles nothing. Uses run_orca's
# OWED/DEFERRED/LIVE/LIVE_OK/STALL_SECS (dynamic scope).
orca_idle_settle() {
    local TASK T DISP L N1H HB now WIN
    [ "$OWED" != " " ] && [ "$LIVE_OK" = 1 ] || return 0
    now=$(date +%s); WIN=$(( STALL_SECS > 0 ? STALL_SECS : 600 ))
    for TASK in $OWED; do
        [[ "$DEFERRED" == *" $TASK "* ]] && continue
        IFS=$'\t' read -r T DISP <<< "$(orca_row_of_task "$TASK")"
        [ -n "$T" ] && [ -n "$DISP" ] || continue
        L=$(awk -F'\t' -v d="$DISP" '$1 == d { print $3; exit }' <<< "$LIVE")
        [ "$L" = live ] || continue   # exited/done/gone workers are settled by reconcile, the merged sweep or the expiry
        [ -f "$N1_QUEUE_DIR/.ask-$T" ] && continue   # N1-727 D4: waiting on its own ask; --answer wakes it, not a settle
        N1H=$(n1_queue_pending_rows "$QUEUE" pr | awk -F'\t' -v t="$T" '$2 == t { print $4 }' | tail -1)
        [ -n "$N1H" ] || continue
        HB=$(cut -f1 "$N1_QUEUE_DIR/.hb-$T" 2>/dev/null)
        if ! [[ "$HB" =~ ^[0-9]+$ ]]; then   # finalize removed .hb: no beacon since the PR; start the window at first sight
            printf '%s\t-\n' "$now" > "$N1_QUEUE_DIR/.hb-$T"; continue
        fi
        [ $((now - HB)) -gt "$WIN" ] || continue
        n1_queue_recent_activity "$N1H" "$T" "$WIN" && continue   # valid only after the beacon-age check (lib comment)
        echo "[orca] $T idle after its PR (no beacon or activity for $((WIN / 60)) min): releasing its slot"
        orca_settle "$TASK" defer
    done
    return 0
}

# owed_waiting — N1-760: the OWED tasks the runner still waits on past the owed expiry. A deferred task (dispatch released)
# whose ticket has an .owed-reason- marker was handed to a human (worker_owed mail), so it is left out. Uses run_orca's
# OWED/DEFERRED (dynamic scope). N1-770: optional filter "pr" / "other" keeps tasks whose row status is / is not pr.
owed_waiting() {
    local TASK T ST
    for TASK in $OWED; do
        IFS=$'\t' read -r T _ <<< "$(orca_row_of_task "$TASK")"
        [[ "$DEFERRED" == *" $TASK "* ]] && [ -n "$T" ] && [ -f "$N1_QUEUE_DIR/.owed-reason-$T" ] && continue
        if [ -n "${1:-}" ]; then
            ST=$(n1_queue_ticket_status "$QUEUE" "$T")
            if [ "$1" = pr ]; then [ "$ST" = pr ] || continue; else [ "$ST" != pr ] || continue; fi
        fi
        printf '%s ' "$TASK"
    done
}

# expire_waiting — N1-768: the bounded wait for held and gated rows ran out. pr_merge_poll only logs a merge, so first
# record PRs merged by hand since the last settle (reconcile: Runs Outcome merged after the owned/in-repo checks; RUN_MODE
# merges go through story_merge and record themselves, as in the Done section), then re-check eligibility. Returns 1 when a
# row became eligible (nothing expired, HELD_WAIT reset; the next tick launches it), else expires held and gated rows and
# returns 0. A gh failure leaves the rows to expire as before. Uses run_orca's QUEUE/MERGE/HELD_WAIT (dynamic scope).
expire_waiting() {
    local rec="" t row
    [ -n "$RUN_MODE" ] || rec=$(n1_queue_reconcile "$QUEUE" force) || true
    [ -z "$rec" ] || printf '%s\n' "$rec"
    # the successor branches from the local default: sync each recorded merge first, as chain_merged does
    for t in $(printf '%s\n' "$rec" | sed -n 's/^reconciled: \(.*\) merged$/\1/p'); do
        row=$(n1_queue_pending_rows "$QUEUE" pr | awk -F'\t' -v t="$t" '$2 == t' | tail -1)
        [ -z "$row" ] || chain_sync "$(cut -f1 <<< "$row")" "$t" "$(cut -f3 <<< "$row")" "$(cut -f4 <<< "$row")"
    done
    if [ -n "$(n1_queue_eligible_rows "$QUEUE" "$MERGE")" ]; then
        HELD_WAIT=0
        echo "held rows not expired: a predecessor merge was recorded at expiry"
        return 1
    fi
    n1_queue_held_expire "$QUEUE"; n1_queue_gated_expire "$QUEUE" "$MERGE"
    echo "held rows expired (blocker not merged)"
}

# pr_merge_poll — N1-676 D3: every MERGE_POLL_SECS, each Plan row at status pr (worker live or not) whose Runs outcome is
# not merged and whose attested PR URL belongs to its repo, reads MERGED and is the ticket's own (N1-624 n1_queue_pr_owned) gets one ticket_finished outcome=merged event.
# Event only: no Runs write, no settle, no chain (chain_merged, the owed sweep and reconcile act on their own guards and
# skip a second event via n1_queue_merged_event). A failed read ends the pass (n1_queue_pr_state can block ~66 s); the
# timer advances once any gh read (repo lookup included, ~96 s worst case) was attempted, so a gh outage is retried
# once per interval, not on every tick. The repo lookup runs once per distinct repo per pass; an empty one ends the pass.
# N1-854: in an integration run (RUN_MODE set) the lookup requires the recorded Repo nwo cell, so a missing cell ends the pass.
pr_merge_poll() {
    local NUM T REPO N1H _M _S URL ST now did=0 NWO
    local -A NWOS=()
    now=$(date +%s); [ $((now - LAST_MERGE_POLL)) -ge "$MERGE_POLL_SECS" ] || return 0
    while IFS=$'\t' read -r NUM T REPO N1H _M _S; do
        [ "$(_n1_queue_run_outcome "$QUEUE" "$T")" = merged ] && continue
        _n1_queue_finished_logged "$EVENTS" "$RUN_ID" "$T" merged && continue
        URL=$(n1_queue_attested_pr "$QUEUE" "$T" "$N1H")   # N1-268: only a PR attributed to this run counts
        [ -n "$URL" ] || continue
        did=1
        if [ -z "${NWOS[$REPO]+x}" ]; then NWOS[$REPO]=$(n1_queue_repo_nwo "$REPO" "$QUEUE" ${RUN_MODE:+require}); fi
        NWO="${NWOS[$REPO]}"
        [ -n "$NWO" ] || break   # gh outage, recorded-identity change or (integration run) missing cell: the pass ends
        [ "$(_n1_queue_pr_repo "$URL")" = "$NWO" ] || continue   # N1-619: the URL is child-writable
        ST=$(n1_queue_pr_state "$URL")
        [ -n "$ST" ] || break
        [ "$ST" = MERGED ] || continue
        n1_queue_pr_owned "$QUEUE" "$T" "$URL" || continue   # N1-624: another ticket's PR in this repo never counts
        echo "[$NUM] $T PR merged (merge poll)"
        n1_queue_merged_event "$EVENTS" "$QUEUE_ID" "$RUN_ID" "$T" pr="$URL" session="$(n1_queue_session_id "$QUEUE" "$T")"
    done < <(n1_queue_pending_rows "$QUEUE" pr)
    [ "$did" = 0 ] || LAST_MERGE_POLL=$now
}

# lowmem_check — N1-868: every LOWMEM_SECS (Orca path), print n1_orca_lowmem_line's warning and emit one lowmem event
# while host memory is below the threshold. The timer advances on every run, low or not, so a healthy host costs one
# diagnostics sweep per interval. Informational only: nothing is released and no row changes.
lowmem_check() {
    local now line
    now=$(date +%s); [ $((now - LAST_LOWMEM)) -ge "$LOWMEM_SECS" ] || return 0
    LAST_LOWMEM=$now
    line=$(n1_orca_lowmem_line 2>/dev/null) || :
    [ -n "$line" ] || return 0
    echo "$line"
    ev lowmem reason="$line"
}

# orca_park_question <ticket> <task> <msg-id> <text> — N1-309/N1-622/N1-674: a worker waits on the human (a question, or
# a "stopped (needs-input)" notice). Writes .ask-<ticket> (line 1 the message id --answer replies to, line 2 the text).
# An in-progress row is parked by the row loop's .ask path (one escalate). A failed row whose worker is not settled is
# re-adopted: parked here, its clock reset, its slot no longer owed and its strike returned if still in the current
# streak (STRUCK). A pr/no-pr/escalated row keeps its status (OWED and orca_settle supervise it; merge detection needs
# pr) and escalates once (.esc-reason dedupe). A settled final row is stale: no marker, no alert (returns 1).
# Uses run_orca's SETTLED/OWED/WORKED/PARKED/STRUCK/SINCE_PARK/CONSECUTIVE_FAIL (dynamic scope).
orca_park_question() {
    local T="$1" TASK="$2" MSG="$3" EXTRA="$4" NUM N1H STATUS
    _n1_orca_id "$MSG" || return 1
    IFS=$'\t' read -r NUM _ _ N1H _ STATUS <<< "$(n1_queue_pending_rows "$QUEUE" 'in-progress|awaiting-human|failed|pr|no-pr|escalated' | awk -F'\t' -v t="$T" '$2 == t' | tail -1)"
    case "$STATUS" in failed|pr|no-pr|escalated) [[ "$SETTLED" != *" $TASK "* ]] || return 1 ;; esac
    printf '%s\n' "$MSG" ${EXTRA:+"$EXTRA"} > "$N1_QUEUE_DIR/.ask-$T"
    case "$STATUS" in
        failed)
            n1_queue_row_status "$QUEUE" "$NUM" awaiting-human
            WORKED[NUM]=0; OWED="${OWED// $TASK / }"; PARKED[NUM]=1; SINCE_PARK=0
            if [ -n "${STRUCK[NUM]:-}" ]; then STRUCK[NUM]=""; CONSECUTIVE_FAIL=$((CONSECUTIVE_FAIL - 1)); fi
            echo "[$NUM] $T -> awaiting-human (worker asked after the row failed)"
            escalate "$T" "$N1H" "" "$EXTRA" ;;
        pr|no-pr|escalated) escalate "$T" "$N1H" "" "$EXTRA" ;;
    esac
    return 0
}

# run_orca — Orca workers, up to queue.maxConcurrent at once (run_bg stays sequential). Each tick waits on the Run
# inbox (check --wait: worker_done, escalation, question), re-reads the worker list (worker-list), then reconciles
# every live row from overview.md, the ground truth, so a lost or lying worker_done is corrected. worker_done (the
# fast path), a durable terminal worker state (n1_orca_liveness field 4) or positive proof of exit settles a worker
# (release + sentinel removal + owed fullAuto chain); running or unverifiable workers are never relaunched, stopped
# or released. Held/parked/end-of-queue handling mirrors run_bg.
run_orca() {
    local STOP_OK POLL MAXC MERGE ELIG BATCH EVS TYPE TASK MSG T DISP L ROW NUM TICKET REPO N1H MODEL STATUS SID OUTCOME OPEN_PR HELD INFLIGHT TICK0 CHARGE OWEDN SKIP GHOST LAUNCH_AT HOLDERS
    ORCA_LOOP=1
    # N1-268: a marker from another run (a dead runner's era) never stops this one; the current run's own marker stays
    [ "$(cat "$N1_QUEUE_DIR/.stop" 2>/dev/null)" = "$RUN_ID" ] || rm -f "$N1_QUEUE_DIR/.stop"
    local LIVE="" LIVE_OK=0 DONE=" " STOPPED=" " SETTLED=" " OWED=" " DEFERRED=" " SEEN=" " OWED_NOTED="" WO="" FAILS=0 HELD_WAIT=0 SINCE_PARK=0 OWED_WAIT=0 ORCA_TICKS=0 HOLD_WAIT=0 HOLD_NOTED="" LAST_PRCHK=0 W=""
    local -a WORKED=() STALLED=()
    POLL=$(n1_queue_val pollSeconds)
    # N1-303: the plan pins max_concurrent; live config is read only for a plan made before it (legacy).
    MAXC=$(n1_read_frontmatter "$QUEUE" max_concurrent 2>/dev/null)
    if [[ ! "$MAXC" =~ ^[1-9][0-9]*$ ]]; then
        MAXC=$(n1_queue_val maxConcurrent); [[ "$MAXC" =~ ^[1-9][0-9]*$ ]] || MAXC=1
        echo "queue.md has no max_concurrent (planned before N1-303); using live queue.maxConcurrent=$MAXC"
    fi
    # N1-303: an overlap successor waits for its predecessor's merge only when the predecessor's own N1 Home merges its PRs
    # (chain_authorized, evaluated per predecessor row by n1_queue_eligible_rows).
    MERGE=chain_authorized
    # N1-292/N1-446: with an integration branch the runner merges every green child itself, so a successor always waits for that merge.
    if [ -n "$RUN_MODE" ]; then MERGE=true; fi
    LIVE_OK=1; LIVE=$(n1_orca_liveness "$ORCA_RUN") || { LIVE=""; LIVE_OK=0; }
    # A runner restart loses OWED: re-owe this run's finished rows that are not settled yet (settle removes the
    # sentinel, so a row whose sentinel still names its task is the unsettled one).
    while IFS=$'\t' read -r NUM TICKET REPO N1H MODEL ST; do
        [ "$(n1_read_frontmatter "$N1H/memory/$TICKET/overview.md" queue_run_id 2>/dev/null)" = "$RUN_ID" ] || continue
        SID=$(n1_queue_session_id "$QUEUE" "$TICKET"); case "$SID" in orca:*/*) TASK="${SID#orca:}"; TASK="${TASK%%/*}" ;; *) continue ;; esac
        if [ "$(_n1_orca_sget "$(n1_orca_sentinel_path "$N1H" "$TICKET")" N1_ORCA_TASK)" = "$TASK" ]; then
            OWED="$OWED$TASK "
            # a released dispatch stays deferred across a restart, so its exited/done row cannot start the finish
            IFS=$'\t' read -r _ DISP <<< "$(orca_row_of_task "$TASK")"
            [ -n "$DISP" ] && [ "$(cat "$N1_QUEUE_DIR/.deferred-${TASK//\//_}" 2>/dev/null)" = "$DISP" ] && DEFERRED="$DEFERRED$TASK "
        elif [ "$ST" = pr ] && [ -n "$RUN_MODE" ] && [ "$(_n1_queue_run_outcome "$QUEUE" "$TICKET")" != merged ]; then
            # CR-1: a settled integration row whose merge was refused or interrupted is re-evaluated on resume, as the bg
            # restart sweep does. An existing marker is interpreted by chain_finish (pending re-merges, done records an
            # already-MERGED PR); the escalation guard and the story_merge gates still apply.
            chain_finish "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "$(n1_queue_child_pr_url "$N1H/memory/$TICKET/overview.md")" </dev/null
        fi
    done < <(n1_queue_pending_rows "$QUEUE" 'pr|no-pr')
    while true; do
        # N1-321: test-only tick cap; unset (production) it is a no-op. Set to a number, the runner stops itself after
        # that many ticks with the SIGTERM the tests' old `timeout` bounds sent, so no test waits on a wall clock.
        if [[ "${N1_QUEUE_TEST_MAX_TICKS:-}" =~ ^[0-9]+$ ]] && [ "$((ORCA_TICKS += 1))" -gt "$N1_QUEUE_TEST_MAX_TICKS" ]; then
            echo "N1_QUEUE_TEST_MAX_TICKS=$N1_QUEUE_TEST_MAX_TICKS reached: stopping (test-only cap)"
            [[ "${N1_QUEUE_TEST_EXIT_RC:-}" =~ ^[1-9][0-9]*$ ]] && exit "$N1_QUEUE_TEST_EXIT_RC"   # test-only: a plain non-zero exit
            kill -TERM "$$"; exit 143
        fi
        TICK0=$(date +%s)
        # An unreadable inbox skips the tick: never treat a CLI hiccup as dead children.
        if ! BATCH=$(n1_orca_check "$ORCA_RUN" "$POLL") || ! jq -e '.ok == true' >/dev/null 2>&1 <<< "$BATCH"; then
            FAILS=$((FAILS + 1))
            [ "$FAILS" -ge "$BG_POLL_GRACE" ] && halt_now "HALTED: Orca run inbox unreadable for $BG_POLL_GRACE polls in a row"
            nap "$POLL"
            continue
        fi
        FAILS=0
        STOPPED=" "   # N1-394: this tick's "finished" stop notices only; never carried over
        EVS=$(n1_orca_events "$BATCH")
        # Time charged to this tick: a full wait only for a truly empty batch, else the real time spent (an early
        # return, a heartbeat, or a replayed batch must not count as a whole poll interval).
        if [ -n "$EVS" ]; then CHARGE=$(( $(date +%s) - TICK0 )); else CHARGE=$POLL; fi
        # N1-265: the row and event loops read fd 3, so a callee that reads fd 0 never consumes the remaining rows or events.
        # N1-359: EXTRA = optional 5th column (stop/escalation/question text, see n1_orca_events); empty when absent.
        while IFS=$'\t' read -r -u 3 TYPE TASK MSG MDISP EXTRA; do
            _n1_orca_id "$TASK" || continue
            [ "$MSG" != "-" ] || MSG=""; [ "$MDISP" != "-" ] || MDISP=""   # "-" = empty field (see n1_orca_events)
            IFS=$'\t' read -r T DISP <<< "$(orca_row_of_task "$TASK")"
            [ -n "$T" ] || continue
            # The message must name the dispatch the Runs row holds: a task id alone must not act on another's row.
            # N1-309 (N1-287): the skip is logged and recorded (--status lists it), never dropped silently. The task id
            # passed _n1_orca_id; the message id is untrusted, so only [A-Za-z0-9_-], 64 chars, reaches log and event.
            # Heartbeats are dropped silently; each skip is recorded once per task+message (replays, repeats).
            if [ -z "$MDISP" ] || [ "$MDISP" != "$DISP" ]; then
                [ "$TYPE" != heartbeat ] || continue
                SKIP="${MSG//[^A-Za-z0-9_-]/}"
                SKIP="dispatch-mismatch task=$TASK msg=${SKIP:0:64}"
                [[ "${SKIPPED:-}" != *" $SKIP "* ]] || continue
                SKIPPED="${SKIPPED:-} $SKIP "
                echo "[orca] skipped message ($SKIP)"
                ev dispatch_mismatch ticket="$T" reason="$SKIP"
                continue
            fi
            # A replayed message (a missed ack) must not redo its effect, e.g. re-park an answered row.
            [ -z "$MSG" ] || [[ "$SEEN" != *" $MSG "* ]] || continue
            SEEN="$SEEN${MSG:+$MSG }"
            case "$TYPE" in
                worker_done) DONE="$DONE$TASK " ;;
                # N1-309: the row loop only visits in-flight rows, so a question on a final row is surfaced here
                # (orca_park_question). A question for a settled final row is stale: no marker, no alert.
                question) orca_park_question "$T" "$TASK" "$MSG" "$EXTRA" || continue ;;
                escalation) escalate "$T" "$(orca_n1h_of "$T")" "" "$EXTRA" ;;
                # N1-359: Orca's "worker stopped without reporting" notice is not a human question (except needs-input, below): record it; except needs-input, the row is
                # never changed here. N1-394/N1-422: a "finished" notice for a final row releases the worker and frees its
                # owed slot after the row loop (orca_settle defer), but never chains: the worker only ended a turn and may
                # resume and merge its own PR. worker_done, reconcile (worker exited/done) and the owed expiry settle it later.
                # N1-674 D4: an exact "stopped (needs-input)" notice waits on the human: it is parked like a question
                # (one escalated event) and, for a final owed row, its slot is freed by the same defer as "finished".
                # Other reasons (exited, background-wait) keep the record-only handling.
                escalation-stop)
                    ev worker_stopped ticket="$T" reason="$EXTRA"
                    if [[ "$EXTRA" == "stopped (needs-input)"* ]]; then
                        echo "[orca] $T worker stopped: needs input"
                        orca_park_question "$T" "$TASK" "$MSG" "$EXTRA" && STOPPED="$STOPPED$TASK "
                    else
                        echo "[orca] $T worker stopped without reporting (row unchanged)"
                        [[ "$EXTRA" == "stopped (finished)"* ]] && STOPPED="$STOPPED$TASK "
                    fi ;;
                # N1-315: a hook-sent progress beacon (bound to the Runs-row dispatch above). Receive time on the runner's
                # clock plus the phase; it settles nothing. A beacon ends a stall episode.
                heartbeat)
                    printf '%s\t%s\n' "$(date +%s)" "${EXTRA:--}" > "$N1_QUEUE_DIR/.hb-$T"
                    rm -f "$N1_QUEUE_DIR/.stall-$T" ;;
            esac
        done 3<<< "$EVS"
        n1_orca_ack "$ORCA_RUN" "$BATCH"
        # N1-281: durable worker state every tick (the inbox is only the fast path). A failed read keeps the last
        # list and disables the absence rule below (LIVE_OK=0).
        if L=$(n1_orca_liveness "$ORCA_RUN"); then LIVE="$L"; LIVE_OK=1; else LIVE_OK=0; fi
        # N1-617: rows staged by n1-queue --add join the Plan here, before the launch loop and the held sweep.
        [ -n "$HALT_DRAIN" ] || n1_queue_apply_adds "$QUEUE" || true
        # N1-268: n1-queue --stop (user-confirmed) left a marker: close each unsettled worker's own terminal and record
        # it stopped (a merged PR is only recorded), then stop launching; the loop ends through the end-of-queue
        # branch and the final halt. A worker whose close failed keeps its row and identity and is supervised on.
        # The marker is the user's confirmation: stop.md writes this queue's run_id into it (queue children are denied
        # the file by the policy hook); any other content is discarded unread.
        if [ -f "$N1_QUEUE_DIR/.stop" ]; then
            STOP_OK=0; [ "$(cat "$N1_QUEUE_DIR/.stop" 2>/dev/null)" = "$RUN_ID" ] && STOP_OK=1
            rm -f "$N1_QUEUE_DIR/.stop"
        else
            STOP_OK=0
        fi
        if [ "$STOP_OK" = 1 ]; then
            [ -n "$HALT_DRAIN" ] || { HALT_DRAIN="stopped by user"; ev halt_draining reason="$HALT_DRAIN"; }
            while IFS=$'\t' read -r -u 3 NUM TICKET N1H TASK DISP; do
                if n1_orca_stop_worker "$QUEUE" "$NUM" "$TICKET" "$N1H" "$TASK" "$DISP" "$ORCA_RUN" </dev/null; then
                    SETTLED="$SETTLED$TASK "; OWED="${OWED// $TASK / }"
                else
                    echo "Stop failed: $TICKET (worker terminal not closed; row and identity kept). Close it in the workspace manager, then run /n1:n1-queue --status $QUEUE_ID"
                fi
            done 3< <(n1_orca_unsettled "$QUEUE")
        fi

        INFLIGHT=0
        while IFS=$'\t' read -r -u 3 NUM TICKET REPO N1H MODEL STATUS; do
            SID=$(n1_queue_session_id "$QUEUE" "$TICKET")
            TASK=""; case "$SID" in orca:*/*) TASK="${SID#orca:}"; TASK="${TASK%%/*}" ;; esac
            if [ -z "$TASK" ]; then
                # Runner died between worker-start and the Runs write: adopt the dispatch Orca lists for this run's
                # task; with none listed (yet), wait. Never relaunch.
                L=""; read -r L TASK 2>/dev/null < "$N1_QUEUE_DIR/.launch-$NUM" || true
                [ "$L" = "$RUN_ID" ] || TASK=""
                DISP=$(awk -F'\t' -v k="$TASK" 'k != "" && $2 == k { print $1; exit }' <<< "$LIVE")
                if [ -n "$DISP" ]; then
                    SID="orca:$TASK/$DISP"
                    echo "| $TICKET | $(date -u +%Y-%m-%dT%H:%M:%SZ) | | | | $SID |" >> "$QUEUE"
                    echo "[$NUM] $TICKET adopted Orca worker ($DISP)"
                else
                    TASK=""
                fi
            fi
            DISP=""; [ -n "$TASK" ] && DISP="${SID#*/}"
            OUTCOME=$(n1_queue_child_status "$N1H/memory/$TICKET/overview.md" 0 1)
            # N1-271: a resumed worktree's overview keeps the previous attempt's terminal step until the new worker
            # rewrites it (launch_orca's last overview write precedes .launch-<num>). Only the terminal-step branch is
            # skipped; an exited worker is still caught below. ponytail: mtime order, not a run stamp in overview.md.
            if [ -n "$(_n1_orca_sget "$(n1_orca_sentinel_path "$N1H" "$TICKET")" N1_ORCA_RESUME)" ] \
                && ! [ "$N1H/memory/$TICKET/overview.md" -nt "$N1_QUEUE_DIR/.launch-$NUM" ]; then
                OUTCOME=running
            fi
            if [ "$OUTCOME" = pr ] || [ "$OUTCOME" = no-pr ] || [ "$OUTCOME" = escalated ]; then
                [ -n "$TASK" ] && OWED="$OWED$TASK "
                finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "$OUTCOME" ""
                continue
            fi
            # N1-333: ghost worker. Orca marks a worker whose terminal is gone projection.stage.detail terminal_missing (column 5).
            # Not live, past GHOST_GRACE_SECS from its .launch-<num> marker: it is released, loses its identity and ends failed
            # below (an unverifiable verdict never reaches settle). An unreadable list, a live verdict or a missing marker
            # never matches. The marker's mtime survives a runner restart.
            GHOST=0
            if [ -n "$TASK" ] && [ "$LIVE_OK" = 1 ] \
                && awk -F'\t' -v d="$DISP" '$1 == d && $3 != "live" && $5 == "terminal_missing" { f = 1 } END { exit !f }' <<< "$LIVE"; then
                LAUNCH_AT=$(stat -c %Y "$N1_QUEUE_DIR/.launch-$NUM" 2>/dev/null || stat -f %m "$N1_QUEUE_DIR/.launch-$NUM" 2>/dev/null)
                [ -n "$LAUNCH_AT" ] && [ $(( $(date +%s) - LAUNCH_AT )) -gt "$GHOST_GRACE_SECS" ] && GHOST=1
            fi
            if [ -n "$TASK" ] && { [ "$GHOST" = 1 ] || [[ "$DONE" == *" $TASK "* ]] \
                || awk -F'\t' -v d="$DISP" '$1 == d && ($3 == "exited" || $4 == "done") { f = 1 } END { exit !f }' <<< "$LIVE"; }; then
                # The worker stopped without a terminal overview step (N1-182: it may still have opened a PR).
                # N1-638: or its PR already merged; a merged PR takes the same pr path (settle records the merge).
                OPEN_PR=$(n1_queue_child_open_pr "$TICKET" "$N1H" "$REPO" "${STARTED_AT[NUM]:-}")
                [ -n "$OPEN_PR" ] || OPEN_PR=$(n1_queue_child_merged_pr "$TICKET" "$N1H" "$REPO" "${STARTED_AT[NUM]:-$(n1_queue_started_epoch "$QUEUE" "$TICKET")}" "$QUEUE")
                if [ -n "$OPEN_PR" ]; then
                    # A ghost with a PR is released and owed so settle runs its chain (an unverifiable ghost never reaches settle otherwise).
                    [ "$GHOST" = 1 ] && { n1_orca_release "$DISP"; OWED="$OWED$TASK "; }
                    finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "pr" "" "" "$OPEN_PR"
                elif [ "$GHOST" = 1 ]; then
                    # Cleanup first: finalize may exit 2 on a third strike. Both calls are idempotent.
                    n1_orca_release "$DISP"
                    n1_orca_sentinel_rm "$N1H" "$TICKET" "$TASK"
                    finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "worker-terminal-missing" "" nodefer
                else
                    finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "child-exited-incomplete" "" nodefer
                fi
                continue
            fi
            if [ -f "$N1_QUEUE_DIR/.ask-$TICKET" ]; then
                if [ "$STATUS" != awaiting-human ]; then
                    n1_queue_row_status "$QUEUE" "$NUM" "awaiting-human"
                    PARKED[NUM]=1; SINCE_PARK=0
                    echo "[$NUM] $TICKET -> awaiting-human"
                    escalate "$TICKET" "$N1H" "" "$(sed -n 2p "$N1_QUEUE_DIR/.ask-$TICKET" 2>/dev/null)"   # N1-622: question text
                    continue
                fi
                # N1-676 D1: no --answer, but the worker shows work after the park: answered in its own session.
                ask_answered_here "$TICKET" "$N1H" || continue
                rm -f "$N1_QUEUE_DIR/.ask-$TICKET" "$N1_QUEUE_DIR/.question-$TICKET.json" "$N1_QUEUE_DIR/.esc-reason-$TICKET"
                n1_queue_row_status "$QUEUE" "$NUM" "in-progress"
                echo "[$NUM] $TICKET answered in its worktree -> in-progress"
                ev answered ticket="$TICKET" session="$SID" reason=worktree
                hb_rebase "$TICKET"
            elif [ "$STATUS" = awaiting-human ]; then
                # n1-queue --answer replied and removed the .ask marker: the child continues.
                n1_queue_row_status "$QUEUE" "$NUM" "in-progress"
                rm -f "$N1_QUEUE_DIR/.esc-reason-$TICKET"
                ev unblocked ticket="$TICKET" session="$SID"
                hb_rebase "$TICKET"
            fi
            # N1-267: a worker waiting on the Claude usage limit is idle, not working: its tick goes to STALLED instead.
            # Rows are checked one by one, so workers that all stall at once all pause. ponytail: the pause is capped at
            # 2x subtaskTimeoutMinutes so a worker hung behind a stale notice still times out.
            if [ "${STALLED[NUM]:-0}" -lt $((2 * TIMEOUT_SECS)) ] && n1_orca_usage_stalled "$TICKET"; then
                STALLED[NUM]=$(( ${STALLED[NUM]:-0} + CHARGE ))
                INFLIGHT=$((INFLIGHT + 1))
                hb_rebase "$TICKET"
                continue
            fi
            # N1-315 (absorbs N1-280): model-free stall flag. A live worker whose last beacon (else its launch marker) is
            # older than queue.stallMinutes gets one info notice per episode (.stall-<ticket>; the next beacon clears it).
            # Usage-limit waits (above) and awaiting-human rows (earlier continue) never reach here, and settled rows
            # were finalized above, so a late beacon's .hb for a finished row is never read. It never stops,
            # releases or relaunches a worker and leaves WORKED and the row status alone.
            # N1-478: skipped while n1_queue_recent_activity sees a commit, fresh ticket memory or a running subagent.
            if [ "$STALL_SECS" -gt 0 ] && [ -n "$TASK" ] && [ "$LIVE_OK" = 1 ] && [ ! -e "$N1_QUEUE_DIR/.stall-$TICKET" ] \
                && awk -F'\t' -v d="$DISP" '$1 == d && $3 == "live" { f = 1 } END { exit !f }' <<< "$LIVE"; then
                HB_AT=""; HB_PHASE=""; NOW=$(date +%s)
                IFS=$'\t' read -r HB_AT HB_PHASE 2>/dev/null < "$N1_QUEUE_DIR/.hb-$TICKET" || true
                case "$HB_AT" in ''|*[!0-9]*) HB_AT=$(stat -c %Y "$N1_QUEUE_DIR/.launch-$NUM" 2>/dev/null \
                    || stat -f %m "$N1_QUEUE_DIR/.launch-$NUM" 2>/dev/null) ;; esac
                # N1-478: beacons can be lost in transit, so a worker that committed, wrote ticket memory or runs a
                # subagent inside the window is not flagged; no marker, so the next tick re-evaluates it.
                if [ -n "$HB_AT" ] && [ $((NOW - HB_AT)) -gt "$STALL_SECS" ] \
                    && ! n1_queue_recent_activity "$N1H" "$TICKET" "$STALL_SECS"; then
                    AGE=$(( (NOW - HB_AT) / 60 ))
                    : > "$N1_QUEUE_DIR/.stall-$TICKET"
                    echo "[$NUM] $TICKET may be stalled (live, no beacon for ${AGE} min, last phase ${HB_PHASE:--})"
                    ev stalled ticket="$TICKET" reason="phase=${HB_PHASE:--} age=${AGE}m"
                fi
            fi
            WORKED[NUM]=$(( ${WORKED[NUM]:-0} + CHARGE ))
            if [ "${WORKED[NUM]}" -gt "$TIMEOUT_SECS" ]; then
                # ponytail: an Orca worker is never stopped without proof of exit, so a timed-out row fails without a
                # deferred retry (a relaunch could duplicate a live worker); the user stops the worker in Orca.
                # N1-267: a worker that already opened its PR (pr step still waiting on CI/review) is a pr, not a
                # timeout. It stays owed: settle releases it and runs the chain once it reports done or exits.
                OPEN_PR=$(n1_queue_child_open_pr "$TICKET" "$N1H" "$REPO" "${STARTED_AT[NUM]:-}")
                # N1-638: a PR that already merged (worker stopped without reporting) is a pr too, never a timeout.
                [ -n "$OPEN_PR" ] || OPEN_PR=$(n1_queue_child_merged_pr "$TICKET" "$N1H" "$REPO" "${STARTED_AT[NUM]:-$(n1_queue_started_epoch "$QUEUE" "$TICKET")}" "$QUEUE")
                if [ -n "$OPEN_PR" ]; then
                    [ -n "$TASK" ] && OWED="$OWED$TASK "
                    finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "pr" "" "" "$OPEN_PR"
                else
                    # N1-770: a live worker with recent activity (commit, ticket memory, subagent) is not timed out; the
                    # row stays in-progress (dependents held) and a later PR takes the normal path. Capped at 2x
                    # subtaskTimeoutMinutes; no liveness proof, an idle worker or a missing task fails as before.
                    if [ "${WORKED[NUM]}" -le $((2 * TIMEOUT_SECS)) ] && [ -n "$TASK" ] && [ "$LIVE_OK" = 1 ] \
                        && awk -F'\t' -v d="$DISP" '$1 == d && $3 == "live" { f = 1 } END { exit !f }' <<< "$LIVE" \
                        && n1_queue_recent_activity "$N1H" "$TICKET" "$(( STALL_SECS > 0 ? STALL_SECS : 600 ))"; then
                        INFLIGHT=$((INFLIGHT + 1))
                        hb_rebase "$TICKET"
                        continue
                    fi
                    [ -n "$TASK" ] && OWED="$OWED$TASK "
                    finalize "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "failed" "" "subtask-timeout" "" nodefer
                fi
                continue
            fi
            INFLIGHT=$((INFLIGHT + 1))
        done 3< <(n1_queue_pending_rows "$QUEUE" 'in-progress|awaiting-human')

        # Settle: a final row's worker that reported done, is durably finished (worker-list) or is proven exited is
        # released and loses its sentinel; a pr row then runs the fullAuto chain (n1-finish stays a bg session, it is
        # not a ticket worker). Re-settling after a restart is guarded by SETTLED, idempotent release and .chained-<ticket>.
        # A worker-list row settles only the dispatch the Runs row holds for its task.
        for TASK in $DONE; do orca_settle "$TASK"; done
        for TASK in $STOPPED; do orca_settle "$TASK" defer; done   # N1-422: slot release only, never a chain
        while IFS=$'\t' read -r -u 3 L TASK; do
            _n1_orca_id "$TASK" || continue
            IFS=$'\t' read -r T DISP <<< "$(orca_row_of_task "$TASK")"
            # N1-422: a deferred task is settled only by worker_done or the owed expiry; a released dispatch reads exited/done here.
            [ -n "$T" ] && [ "$L" = "$DISP" ] && [[ "$DEFERRED" != *" $TASK "* ]] && orca_settle "$TASK"
        done 3< <(awk -F'\t' '$3 == "exited" || $4 == "done" { print $1 "\t" $2 }' <<< "$LIVE")
        orca_merged_sweep   # N1-478 AC5: an owed row whose PR merged meanwhile is settled now, not at the owed expiry
        orca_idle_settle    # N1-674 AC3: an owed live worker idle after its PR frees its slot (defer), within one poll
        pr_merge_poll       # N1-676 AC2: a user merge of any open pr row, live worker included
        lowmem_check        # N1-868: low host memory warning, at most once per LOWMEM_SECS
        n1_queue_mail_retry "$N1_QUEUE_DIR"   # N1-759: re-send failed waking mails

        # Unsettled workers (finished or timed-out rows whose worker is not proven exited or durably finished) still hold a slot.
        # N1-422: a task deferred by a "finished" stop notice stays owed (still settled and chained later) but holds no slot.
        OWEDN=0; for TASK in $OWED; do [[ "$DEFERRED" == *" $TASK "* ]] || OWEDN=$((OWEDN + 1)); done
        while [ -z "$HALT_DRAIN" ] && [ $((INFLIGHT + OWEDN)) -lt "$MAXC" ]; do
            # N1-303 (N1-269 rule): the first ELIGIBLE pending row (every ## Schedule predecessor released).
            ROW=$(n1_queue_eligible_rows "$QUEUE" "$MERGE"); ROW="${ROW%%$'\n'*}"
            [ -n "$ROW" ] || break
            launch_orca "$ROW"
            INFLIGHT=$((INFLIGHT + 1)); HELD_WAIT=0
        done

        # N1-268: while draining a halt, pending rows are never launched, so they read as none here.
        # N1-303: "pending" means ELIGIBLE pending; rows gated on a ## Schedule predecessor are counted into HELD below.
        ELIG=""; [ -n "$HALT_DRAIN" ] || ELIG=$(n1_queue_eligible_rows "$QUEUE" "$MERGE")
        # N1-478 AC4: owed (not deferred) workers alone keep eligible rows from launching (without them a slot would be
        # free). After queue.stallMinutes of that, tell the watch once per episode; 0 disables it, like the stall flag.
        if [ "$STALL_SECS" -gt 0 ] && [ "$OWEDN" -gt 0 ] && [ -n "$ELIG" ] && [ "$INFLIGHT" -lt "$MAXC" ] \
            && [ $((INFLIGHT + OWEDN)) -ge "$MAXC" ]; then
            HOLD_WAIT=$((HOLD_WAIT + CHARGE))
            if [ "$HOLD_WAIT" -ge "$STALL_SECS" ] && [ -z "$HOLD_NOTED" ]; then
                HOLD_NOTED=1; HOLDERS=""
                for TASK in $OWED; do
                    [[ "$DEFERRED" == *" $TASK "* ]] && continue
                    IFS=$'\t' read -r T _ <<< "$(orca_row_of_task "$TASK")"
                    [ -n "$T" ] && HOLDERS="$HOLDERS${HOLDERS:+ }$T"
                done
                echo "[orca] slot held by owed worker(s) $HOLDERS; $(grep -c . <<< "$ELIG") pending row(s) waiting"
                ev slot_held ticket="$HOLDERS" reason="$(grep -c . <<< "$ELIG") pending row(s) waiting"
            fi
        else
            HOLD_WAIT=0; HOLD_NOTED=""
        fi
        # Also entered when unsettled workers alone fill every slot, so their expiry/notice is not starved by pending rows.
        if [ "$INFLIGHT" = 0 ] && { [ -z "$ELIG" ] || [ "$OWEDN" -ge "$MAXC" ]; }; then
            # Done reports that never came: the overview is terminal, so settle (release + chain) anyway.
            if [ "$OWED" != " " ] && [ "$OWED_WAIT" -ge "$TIMEOUT_SECS" ]; then
                # Only a worker proven exited (or gone from a readable worker list) is settled; a live one (a long PR
                # review-fix loop) keeps its identity.
                for TASK in $OWED; do
                    IFS=$'\t' read -r T DISP <<< "$(orca_row_of_task "$TASK")"
                    L=$(awk -F'\t' -v d="$DISP" '$1 == d { print $3; exit }' <<< "$LIVE")
                    if [ "$L" = exited ] || { [ -z "$L" ] && [ "$LIVE_OK" = 1 ]; }; then orca_settle "$TASK"; fi
                done
                if [ "$OWED" != " " ] && [ -z "$OWED_NOTED" ]; then
                    OWED_NOTED=1; W=$(owed_waiting pr); WO=$(owed_waiting other)
                    # N1-760: only live (not handed-off) owed workers are "still running"; the others were mailed with a reason.
                    # N1-770: a non-pr row (subtask-timeout failed) is worded by its status, not "after their PR".
                    if [ -n "$WO" ]; then
                        IFS=$'\t' read -r T _ <<< "$(orca_row_of_task "${WO%% *}")"
                        echo "Queue $QUEUE_ID: worker(s) ${WO% } still running without a PR (row $(n1_queue_ticket_status "$QUEUE" "$T")); not released. The runner keeps waiting; /n1:n1-queue --stop $QUEUE_ID ends it"
                    fi
                    if [ -n "$W" ]; then
                        echo "Queue $QUEUE_ID: worker(s) ${W% } still running after their PR; not released. The runner keeps waiting; /n1:n1-queue --stop $QUEUE_ID ends it"
                    elif [ -z "$WO" ]; then
                        echo "Queue $QUEUE_ID: owed row(s) left for a human after their PR (/n1:n1-queue --status $QUEUE_ID); the runner stops waiting on them"
                    fi
                fi
            fi
            # N1-64/N1-114: held rows start only once their blocker's PR is merged (no Orca --deps).
            # N1-268: no sweep while draining (held and gated rows stay untouched, HELD=0 so nothing expires).
            HELD=0; ELIG=""
            if [ -z "$HALT_DRAIN" ]; then
                HELD=$(n1_queue_held_sweep "$QUEUE")
                ELIG=$(n1_queue_eligible_rows "$QUEUE" "$MERGE")
                # N1-303: pending rows gated on a ## Schedule predecessor wait like held rows, under the same bounded timeout.
                [ -n "$ELIG" ] || HELD=$((HELD + $(n1_queue_pending_rows "$QUEUE" | wc -l)))
            fi
            if [ -n "$ELIG" ]; then
                HELD_WAIT=0
                [ "$OWEDN" -ge "$MAXC" ] && [ "$OWED_WAIT" -lt "$TIMEOUT_SECS" ] && OWED_WAIT=$((OWED_WAIT + CHARGE))
            elif [ "$OWED" != " " ] && [ "$OWED_WAIT" -lt "$TIMEOUT_SECS" ]; then
                # Finished rows whose worker has not reported done yet: wait so it is released (and chained).
                OWED_WAIT=$((OWED_WAIT + CHARGE))
            elif [ -n "$(n1_queue_parked_rows "$QUEUE")" ]; then
                # N1-674 D1: parked rows keep the runner (and the queue session watch) alive with no time bound. Held
                # and gated rows keep their old bound (subtaskTimeoutMinutes after the last park). A stop or halt
                # drain keeps the old bounded exit, so --stop and halt still end the runner.
                HELD_WAIT=0
                if [ "$SINCE_PARK" -ge "$TIMEOUT_SECS" ]; then
                    if [ "$HELD" -gt 0 ]; then expire_waiting || true; fi
                    if [ -n "$HALT_DRAIN" ]; then echo "awaiting-human rows left for the user; queue done"; break; fi
                fi
            elif [ "$HELD" -gt 0 ] && [ "$HELD_WAIT" -lt "$TIMEOUT_SECS" ]; then
                HELD_WAIT=$((HELD_WAIT + CHARGE))
            else
                # N1-768: a merge recorded at expiry released a row: keep running so the next tick launches it.
                if [ "$HELD" -gt 0 ] && ! expire_waiting; then
                    :
                else
                    # N1-674 D1: an owed worker past its expiry (live, so never settled above) keeps the runner alive; it ends
                    # via worker_done, the merged sweep, the idle settle or a proven exit. N1-760: a deferred one handed to a
                    # human (.owed-reason- marker) does not: its bounded wait (OWED_WAIT) is over.
                    [ -n "$(owed_waiting)" ] && [ -z "$HALT_DRAIN" ] || break
                fi
            fi
        fi
        SINCE_PARK=$((SINCE_PARK + CHARGE))
    done
}

# N1-291: only the per-child prefix assignments above may carry the story env; a value inherited by the runner
# process would otherwise leak into chained finish/clean settings.
unset N1_STORY_ID N1_STORY_BRANCH

# N1-446: a list or tag queue decides its integration branch once, at its first start, and persists it (integration:
# queue|none; mode is never overwritten, tag release reads it). queue when the Plan has 2+ rows (all rows, so a resume
# with one open row is still a 2+ queue) and the first row's N1 Home does not authorize an unattended merge
# (chain_authorized: fullAuto AND mergeOnFinish). A plan that already ran before N1-446 (a row past pending/held)
# records none, so it never switches mid-queue. Later starts read the key: a config change never flips the mode.
MODE_NOW=$(n1_read_frontmatter "$QUEUE" mode)
INTEGRATION=$(n1_read_frontmatter "$QUEUE" integration)
if [ "$MODE_NOW" != story ] && [ -z "$INTEGRATION" ]; then
    INTEGRATION=none
    IG_ALL=$(n1_queue_pending_rows "$QUEUE" '.*' | wc -l | tr -d ' ')
    IG_NEW=$(n1_queue_pending_rows "$QUEUE" 'pending|held' | wc -l | tr -d ' ')
    IFS=$'\t' read -r _ _ _ IG_N1H _ _ <<< "$(n1_queue_pending_rows "$QUEUE" '.*' | head -n1)"
    if [ "$IG_ALL" -ge 2 ] && [ "$IG_ALL" = "$IG_NEW" ] && ! chain_authorized "$IG_N1H"; then INTEGRATION=queue; fi
    n1_write_frontmatter "$QUEUE" integration "$INTEGRATION" \
        || halt "HALTED: queue $QUEUE_ID could not record integration: $INTEGRATION in queue.md; fix queue.md, then /n1:n1-queue --run $QUEUE_ID"
    echo "integration: $INTEGRATION (N1-446)"
fi

# N1-292 SEC-3: snapshot the integration mode and id once; story_env and the Orca merge wait use these, never queue.md again.
RUN_MODE=$(integration_mode "$MODE_NOW" "$INTEGRATION")
RUN_STORY_ID=$(n1_read_frontmatter "$QUEUE" story_id)
if [ "$RUN_MODE" = queue ]; then
    # N1-446: one id per queue: the id of a recorded queue/ row (resume, every repo shares it), else a new
    # <QUEUE_ID>-<UTC stamp>, so a rerun of the same QUEUE_ID never reuses stale or merged work.
    RUN_STORY_ID=$(awk -F'|' '/^## Story Branches$/ { f = 1; next } /^## / { f = 0 }
        f && NF >= 4 { b = $3; gsub(/^[[:space:]]+|[[:space:]]+$/, "", b); if (b ~ /^queue\//) { print substr(b, 7); exit } }' "$QUEUE")
    QB_NEWID=0
    if [ -z "$RUN_STORY_ID" ]; then
        QB_NEWID=1
        # Tag mode: QUEUE_ID is the tag (line ~99), free text. Reduce it to the branch-safe grammar the ensure helper and
        # n1_story_base enforce ([A-Za-z0-9-], no leading dash), so an odd tag cannot halt the run on a name check.
        QB_BASE=$(printf '%s' "$QUEUE_ID" | tr -c 'A-Za-z0-9\n' '-' | sed 's/^-*//'); QB_BASE="${QB_BASE:-queue}"
        RUN_STORY_ID="$QB_BASE-$(date -u +%Y%m%dT%H%M%SZ)"
    fi
fi

# N1-290: a run with an integration branch (story, or N1-446 queue) makes sure origin carries <kind>/<id> in every distinct repo of the rows still to run
# (cut from that repo's origin/<default>; an existing branch is reused, never reset) and records repo -> branch in
# ## Story Branches, which N1-291/292 read via n1_queue_story_branch_get. Every entry (fresh, --run, unattended,
# interrupted resume) passes here, before the chain sweep below and the backend dispatch launch anything. A failure
# halts before any launch (ORCA_LOOP is empty here, so halt is halt_now). Runs without an integration branch skip.
if [ -n "$RUN_MODE" ]; then
    STORY_ID="$RUN_STORY_ID"
    [ -n "$STORY_ID" ] || halt "HALTED: story queue $QUEUE_ID has no story_id; re-plan it with /n1:n1-queue --story <ID>"
    SB_SEEN=$'\n'
    while IFS=$'\t' read -r _ _ SB_REPO SB_N1H _ _; do
        # N1-813: a row without config.json at its N1 Home fails no-n1-config at launch; it must not cut or push a branch.
        [ -f "$SB_N1H/config.json" ] || continue
        case "$SB_SEEN" in *$'\n'"$SB_REPO"$'\n'*) continue ;; esac
        SB_SEEN="$SB_SEEN$SB_REPO"$'\n'
        # N1-419: read the repo's GitHub owner/name before any child launches and record it once in ## Story Branches;
        # story_merge compares later reads with it. A recorded value that differs from this read (a remote edited since
        # setup, or a renamed/transferred repo) halts; an unreadable read halts too (nothing is recorded silently).
        SB_RC=0; SB_NWO=$(n1_queue_repo_nwo "$SB_REPO" "$QUEUE" 2>&1) || SB_RC=$?
        [ "$SB_RC" = 2 ] && halt "HALTED: $SB_NWO; nothing launched. If the repo was renamed or transferred, correct its Repo nwo cell in queue.md ## Story Branches, then /n1:n1-queue --run $QUEUE_ID"
        [ -n "$SB_NWO" ] || halt "HALTED: gh repo view failed in $SB_REPO, so its owner/name could not be recorded in queue.md ## Story Branches; check gh access, then /n1:n1-queue --run $QUEUE_ID"
        # First row's N1 Home wins for the repo's default branch (one default per repo).
        SB_DEFAULT=$(N1_HOME="$SB_N1H" n1_config_val '.git.defaultBranch' 2>/dev/null); SB_DEFAULT="${SB_DEFAULT:-main}"
        # N1-446: a brand-new queue id is fresh: a name already on origin halts (no foreign reuse). A resumed id (some repo
        # already recorded) is this queue's own timestamped name, so a branch found for an unrecorded repo is an interrupted
        # push of ours and is reused.
        SB_FRESH=0
        if [ "$RUN_MODE" = queue ] && [ "${QB_NEWID:-0}" = 1 ]; then SB_FRESH=1; fi
        # N1-447: a fresh queue branch whose repo has an earlier queue with an open final PR (registry
        # $N1_HOME/queue, the one n1-queue-chain.sh --all scans; the row's N1 Home only when N1_HOME is unset) is cut from that queue branch's tip, recorded in ## Predecessor before the push so an interrupted start resumes
        # with the same base. A resume passes the recorded Base of a waiting row; ensure ignores it for an existing branch.
        SB_BASE=""
        if [ "$RUN_MODE" = queue ]; then
            if [ "$SB_FRESH" = 1 ]; then
                SB_PRED=$(n1_queue_chain_pred_find "$SB_REPO" "$SB_DEFAULT" "$STORY_ID" "${N1_HOME:-$SB_N1H}/queue" "$SB_NWO")
                if [ -n "$SB_PRED" ]; then
                    IFS=$'\t' read -r SB_PQ SB_PB SB_PU SB_BASE <<< "$SB_PRED"
                    n1_queue_pred_set "$QUEUE" "$SB_REPO" "$SB_PQ" "$SB_PB" "$SB_PU" "$SB_BASE" "$SB_BASE" waiting \
                        || halt "HALTED: predecessor $SB_PB for $SB_REPO could not be recorded in queue.md ## Predecessor (duplicate heading or no ## Runs); fix queue.md, then /n1:n1-queue --run $QUEUE_ID"
                    echo "queue chain: $RUN_MODE/$STORY_ID cut from $SB_PB at $SB_BASE (N1-447)"
                fi
            else
                SB_BASE=$(n1_queue_preds "$QUEUE" | awk -F'\t' -v r="$SB_REPO" '$1 == r && $7 == "waiting" { print $5; exit }')
            fi
        fi
        if ! SB_ERR=$(n1_queue_story_branch_ensure "$SB_REPO" "$STORY_ID" "$SB_DEFAULT" "$RUN_MODE" "$SB_FRESH" "$SB_BASE" 2>&1 >/dev/null </dev/null); then
            halt "HALTED: $RUN_MODE branch $RUN_MODE/$STORY_ID could not be created or pushed in $SB_REPO: ${SB_ERR##*$'\n'}; fix access, then /n1:n1-queue --run $QUEUE_ID"
        fi
        n1_queue_story_branch_set "$QUEUE" "$SB_REPO" "$RUN_MODE/$STORY_ID" "$SB_NWO" \
            || halt "HALTED: $RUN_MODE branch $RUN_MODE/$STORY_ID for $SB_REPO could not be recorded in queue.md ## Story Branches (duplicate heading or no ## Runs); fix queue.md, then /n1:n1-queue --run $QUEUE_ID"
    done < <(n1_queue_pending_rows "$QUEUE" 'pending|held|in-progress|awaiting-human')
fi

# N1-185: a chain owed from before a runner restart (row already pr, no .chained marker for this run).
# Only rows this run finalized (finalize stamps queue_run_id on the overview): a pr row left over from an
# earlier run, or from a run with the flags off, is never merged by a later run's sweep.
if [ -z "$(n1_read_frontmatter "$QUEUE" orca_run_id)" ]; then
while IFS=$'\t' read -r NUM TICKET REPO N1H MODEL _; do
    OV="$N1H/memory/$TICKET/overview.md"
    [ "$(n1_read_frontmatter "$OV" queue_run_id 2>/dev/null)" = "$RUN_ID" ] || continue
    chain_finish "$NUM" "$TICKET" "$REPO" "$N1H" "$MODEL" "$(n1_queue_child_pr_url "$OV")" </dev/null
done < <(n1_queue_pending_rows "$QUEUE" pr)
fi

# N1-225: a queue that already owns an Orca Run resumes it (run-use; rows are adopted, never relaunched). A fresh
# run uses Orca when queue.backend allows and orchestration answers, else claude --bg, saying so once (AC5).
ORCA_RUN=$(n1_read_frontmatter "$QUEUE" orca_run_id)
# The Orca Run belongs to the queue run that created it: a fresh --run picks its backend anew.
[ -z "$ORCA_RUN" ] || [ "$(n1_read_frontmatter "$QUEUE" orca_queue_run)" = "$RUN_ID" ] || ORCA_RUN=""
# N1-270: Orca nudges the Run's coordinator terminal whenever a worker sends (heartbeats included), and a coordinator
# must be a terminal. The runner opens its own (n1_orca_coord_open) and exports its handle, so every coordinator call
# (run-create/run-use, task-create, worker-start, check, worker-list) names it, never the launching session. No
# terminal, or Orca refusing it as coordinator: the launching terminal coordinates (legacy), said once.
LAUNCH_HANDLE="${ORCA_TERMINAL_HANDLE:-}" COORD=""
orca_coord_open() {
    if COORD=$(n1_orca_coord_open "$QUEUE_ID"); then
        export ORCA_TERMINAL_HANDLE="$COORD"
    else
        COORD=""
        echo "Orca coordinator terminal unavailable; the launching session coordinates this run"
    fi
    return 0
}
# orca_coord_drop — back to the launching terminal and close the runner's own; non-zero when none was in use.
orca_coord_drop() {
    [ -n "$COORD" ] || return 1
    if [ -n "$LAUNCH_HANDLE" ]; then export ORCA_TERMINAL_HANDLE="$LAUNCH_HANDLE"; else unset ORCA_TERMINAL_HANDLE; fi
    n1_orca_coord_close "$COORD"; COORD=""
    echo "Orca refused the coordinator terminal; the launching session coordinates this run"
}
if [ -n "$ORCA_RUN" ]; then
    PREV_COORD=$(n1_read_frontmatter "$QUEUE" orca_coord_terminal)
    orca_coord_open
    n1_orca_run_use "$ORCA_RUN" || { orca_coord_drop && n1_orca_run_use "$ORCA_RUN"; } \
        || halt "HALTED: Orca run $ORCA_RUN unreachable; start Orca, then /n1:n1-queue --run $QUEUE_ID"
    n1_write_frontmatter "$QUEUE" orca_coord_terminal "$COORD"
    # run-use rebound the Run to this runner's terminal: the previous runner's one is no longer the coordinator.
    [ -z "$PREV_COORD" ] || [ "$PREV_COORD" = "$COORD" ] || n1_orca_coord_close "$PREV_COORD"
    run_orca
elif [ "$(n1_queue_backend)" = orca ] && orca_coord_open \
        && { ORCA_RUN=$(n1_orca_run_create "$QUEUE_ID") || { orca_coord_drop && ORCA_RUN=$(n1_orca_run_create "$QUEUE_ID"); }; }; then
    n1_write_frontmatter "$QUEUE" orca_run_id "$ORCA_RUN"
    n1_write_frontmatter "$QUEUE" orca_queue_run "$RUN_ID"
    n1_write_frontmatter "$QUEUE" orca_coord_terminal "$COORD"
    echo "Orca run $ORCA_RUN: children launch as Orca workers"
    run_orca
else
    ORCA_RUN=""
    BACKEND=$(n1_queue_val backend)
    if [ "$BACKEND" = orca ] || { [ "$BACKEND" != bg ] && [ -n "${ORCA_CLI_COMMAND:-}" ]; }; then
        echo "Orca orchestration unavailable, using claude --bg"
    fi
    run_bg
fi

# --- Done --------------------------------------------------------------------
# N1-268: a halt deferred while Orca workers were in flight ends here, after they finished or were stopped.
[ -z "$HALT_DRAIN" ] || halt_now "$HALT_DRAIN"
# N1-293/N1-446: runs with an integration branch open the final per-repo PRs before the digest and step: done, so the summary can link them.
if [ -n "$RUN_MODE" ]; then final_prs; fi
# N1-481: record PRs merged by hand while the run was going (Runs Outcome merged, ticket_finished event) before the
# digest and queue_done, so queue_done stays the queue's last event. force: this runner's own pid is still set.
# Not in integration-branch runs: reconcile accepts a PR merged into any base, but those rows are merged only into SB (story_merge).
if [ -z "$RUN_MODE" ]; then n1_queue_reconcile "$QUEUE" force || true; fi
# N1-753: the last clean can launch above; wait (bounded) for the launched ones so a check right after queue_done finds
# no leftover worktree. A timeout names the rows in queue_done's reason (it stays the last event).
clean_wait
[ -z "$CLEAN_LEFT" ] || echo "n1-clean still running after ${CLEAN_WAIT_SECS}s: $CLEAN_LEFT"
count_rows() { n1_queue_pending_rows "$QUEUE" "$1" | wc -l | tr -d ' '; }
NOPR=$(count_rows no-pr)
# N1-616: a pr row whose review FAILed at the fix cap waits for a human: count it as awaiting, not as PR.
RF=$(n1_queue_review_failed_rows "$QUEUE" | wc -l | tr -d ' ')
# N1-708: a final PR whose Note holds `waits: ` waits for a human; it is not a Plan row, so count_rows misses it.
# Read through the fail-closed reader with events + run id, and count Notes, not events: a --run resume never double counts.
FW=$(n1_queue_final_prs "$QUEUE" "$N1_QUEUE_DIR/events.jsonl" "$RUN_ID" | awk -F'\t' '$5 ~ /waits: /' | wc -l | tr -d ' ')
# N1-752: a pr row whose Runs Outcome is merged has landed (Plan Status stays pr): count it as merged, not as PR. RF excludes merged rows.
MG=$(n1_queue_merged_rows "$QUEUE" | wc -l | tr -d ' ')
DIGEST="$(( $(count_rows pr) - MG - RF )) PR / $([ "$MG" = 0 ] || printf '%s merged / ' "$MG")$([ "$NOPR" = 0 ] || printf '%s no-PR / ' "$NOPR")$(( $(count_rows 'awaiting-human|escalated') + RF + FW )) awaiting / $(count_rows failed) failed"
[ -z "$CLEAN_LEFT" ] || DIGEST="$DIGEST; cleanup pending: $CLEAN_LEFT"
# N1-270: close the runner's coordinator terminal unless a row still waits on an answer (--answer replies from it,
# and the waiting worker's next message must still land in a terminal that discards the nudge). A crash or halt
# leaves it open on purpose.
if [ -n "$COORD" ] && [ "$(count_rows awaiting-human)" = 0 ]; then n1_orca_coord_close "$COORD"; fi
release_backstop
n1_write_frontmatter "$QUEUE" step done
n1_queue_add_reject_all "$QUEUE" queue-finished   # N1-617: a late --add is reported, never silently lost
ev queue_done reason="$DIGEST"   # last event: a live watcher returns on it, so the rejections above are relayed first
drain_wait
strip_pid
exit 0
