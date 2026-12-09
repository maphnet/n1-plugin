#!/usr/bin/env bash
# Tests for n1_queue_watch (lib/queue.sh): run_id filtering, cursor resume, terminal exit.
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
source "${REPO_ROOT}/lib/frontmatter.sh"
source "${REPO_ROOT}/lib/queue.sh"

# watch <secs> <n1_queue_watch args...> — runs the watch; prints its output then "rc=<code>".
# rc=124 means it was still watching (no terminal state): N1-321 makes the first idle poll exit 124 instead of
# sleeping, so no case waits on the clock; timeout <secs> stays as the safety net.
watch() {
    local secs="$1"; shift
    timeout "$secs" bash -c 'source "$REPO_ROOT/lib/config.sh"; source "$REPO_ROOT/lib/frontmatter.sh"; source "$REPO_ROOT/lib/queue.sh"; sleep() { [ "$1" = "${poll:-30}" ] && exit 124; command sleep "$@"; }; n1_queue_watch "$@"' _ "$@"
    echo "rc=$?"
}

newq() { local q="$HOME_DIR/queue/$1"; mkdir -p "$q"; : > "$q/events.jsonl"; printf '%s' "$q"; }
ev()   { local q="$1"; shift; n1_queue_event "$q/events.jsonl" "$(basename "$q")" "$@"; }

test_run_id_filter_and_finish() {
    local q; q=$(newq q1)
    ev "$q" R0 escalated ticket=T-OLD reason="old question"
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="Pick A or B"
    ev "$q" R0 halted reason="old halt"
    ev "$q" R1 ticket_started ticket=T-2
    ev "$q" R1 queue_done reason="1 PR"
    local out; out=$(watch 10 "$q" R1 "$$" 0)
    has   "filter: own escalation relayed" "n1-queue q1: T-1 needs you: Pick A or B" "$out"
    has   "filter: attach hint" "(resume: claude attach 0000abcd)" "$out"
    lacks "filter: other run's escalation not relayed" "T-OLD" "$out"
    lacks "filter: other run's halt ignored" "old halt" "$out"
    lacks "filter: non-relayed event ignored" "T-2" "$out"
    has   "finish: final line" "n1-queue q1: finished: 1 PR. Watch ended." "$out"
    has   "finish: exits 0" "rc=0" "$out"
    assert_eq "finish: cursor removed" "no" "$([ -e "$q/.watch-R1.sessA" ] && echo yes || echo no)"
}

# N1-268. Bug caught: the session watch ending at the halt while the runner still supervises live workers.
test_halt_draining_keeps_watch() {
    local q out; q=$(newq q-drain)
    ev "$q" R1 halt_draining reason="HALTED after 3 consecutive non-success"
    ev "$q" R1 halted reason="final halt after workers"
    out=$(watch 10 "$q" R1 "$$" 0)
    has "drain: watch runs on to the final halt" "final halt after workers" "$out"
}

test_escalated_terminal_outcome_hints_n1_start() {
    # N1-74: outcome=terminal (finalize's stopped-path escalate) means the bg session is
    # drained and stopped — attach would reach nothing, so the hint is n1-start, not attach.
    local q; q=$(newq q7)
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="done" outcome=terminal
    ev "$q" R1 escalated ticket=T-2 session=0000beef reason="still working"
    ev "$q" R1 queue_done reason="0 PR"
    local out; out=$(watch 10 "$q" R1 "$$" 0)
    has   "terminal: n1-start hint" "n1-queue q7: T-1 needs you: done (resume: n1-start T-1)" "$out"
    lacks "terminal: no attach hint for terminal escalation" "0000abcd" "$out"
    has   "non-terminal: attach hint kept" "n1-queue q7: T-2 needs you: still working (resume: claude attach 0000beef)" "$out"
}

# N1-622 AC2. Bug caught: an Orca row's needs-you line said "resume: claude attach orca:task-1/d-1" (not a Claude
# session) and the plain-reason line had no --answer command at all.
test_escalated_orca_session_answer_hint() {
    local q out; q=$(newq q-orca)
    ev "$q" R1 escalated ticket=T-1 session=orca:task-1/d-1 reason="Which DB?"
    ev "$q" R1 escalated ticket=T-2 session=orca:task-2/d-2 reason='{"question":"Pick one","options":["A","B"]}'
    ev "$q" R1 escalated ticket=T-3 session=0000beef reason="bg question"
    ev "$q" R1 queue_done reason="done"
    out=$(watch 10 "$q" R1 "$$" 0)
    has   "orca: plain reason carries the --answer hint" 'n1-queue q-orca: T-1 needs you: Which DB? (answer: /n1:n1-queue --answer T-1 "<text>")' "$out"
    has   "orca: packed question keeps the --answer hint without attach" 'n1-queue q-orca: T-2 needs you (answer: /n1:n1-queue --answer T-2 "<text>"):' "$out"
    lacks "orca: no attach hint for an Orca session" "attach orca:" "$out"
    has   "bg: attach hint unchanged" "n1-queue q-orca: T-3 needs you: bg question (resume: claude attach 0000beef)" "$out"
}

test_escalated_dedupe() {
    # N1-241: the same ticket+reason relays once; a different reason, another ticket, or the
    # same reason after answer_delivered (a re-asked question, N1-55) relays again.
    local q out; q=$(newq q9)
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="Plan review: FIXED"
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="Plan review: FIXED"
    ev "$q" R1 escalated ticket=T-2 session=0000beef reason="Plan review: FIXED"
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="Pick A or B"
    ev "$q" R1 answer_delivered ticket=T-1 session=0000abcd
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="Pick A or B"
    ev "$q" R1 unblocked ticket=T-3 session=0000abcd
    ev "$q" R1 escalated ticket=T-3 session=0000abcd reason="stale"
    ev "$q" R1 unblocked ticket=T-3 session=0000abcd
    ev "$q" R1 escalated ticket=T-3 session=0000abcd reason="stale"
    ev "$q" R1 queue_done reason="0 PR"
    out=$(watch 10 "$q" R1 "$$" 0)
    assert_eq "dedupe: unblocked resets, identical re-block relays" "2" "$(grep -cF 'T-3 needs you: stale' <<<"$out")"
    assert_eq "dedupe: same ticket+reason relayed once" "1" "$(grep -cF 'T-1 needs you: Plan review: FIXED' <<<"$out")"
    assert_eq "dedupe: other ticket, same reason relayed" "1" "$(grep -cF 'T-2 needs you: Plan review: FIXED' <<<"$out")"
    assert_eq "dedupe: re-asked after answer relays again" "2" "$(grep -cF 'T-1 needs you: Pick A or B' <<<"$out")"
}

test_escalated_dedupe_full_reason() {
    # N1-241: reasons identical for the first 300 chars (the display cap) are distinct escalations.
    local q out pre; q=$(newq q9b); pre=$(printf 'x%.0s' $(seq 1 300))
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="${pre}AAA"
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="${pre}BBB"
    ev "$q" R1 queue_done reason="0 PR"
    out=$(watch 10 "$q" R1 "$$" 0)
    assert_eq "dedupe: reasons differing past the display cap both relay" "2" "$(grep -cF 'T-1 needs you:' <<<"$out")"
}

test_adopt_from_eof_and_resume() {
    local q out; q=$(newq q2)
    ev "$q" R1 escalated ticket=T-1 reason="seen in status table"
    out=$(watch 2 "$q" R1 "$$")
    assert_eq "adopt: no history replay, still watching" "rc=124" "$out"
    assert_eq "adopt: cursor at end of file" "1" "$(cat "$q/.watch-R1.sessA" 2>/dev/null)"

    ev "$q" R1 ticket_finished ticket=T-2 outcome=pr pr=https://example.test/pr/2
    out=$(watch 2 "$q" R1 "$$")
    has   "resume: new event relayed" "n1-queue q2: T-2 finished: pr https://example.test/pr/2" "$out"
    lacks "resume: consumed event not replayed" "T-1" "$out"
    has   "resume: still watching" "rc=124" "$out"

    ev "$q" R1 halted reason=boom
    out=$(watch 10 "$q" R1 "$$")
    lacks "resume: T-2 not replayed" "T-2" "$out"
    has   "halt: final line" "n1-queue q2: halted: boom. Watch ended." "$out"
    has   "halt: exits 0" "rc=0" "$out"
    assert_eq "halt: cursor removed" "no" "$([ -e "$q/.watch-R1.sessA" ] && echo yes || echo no)"
}

test_runner_dead() {
    local q p out; q=$(newq q3)
    p=$(bash -c 'echo $$')  # already-exited pid: bash's own EXIT trap fires early (and wipes
                            # $HOME_DIR) if a backgrounded `cmd &` job is killed while this
                            # script has a `trap ... EXIT` set; a synchronous dead pid avoids it
    ev "$q" R1 ticket_finished ticket=T-1 outcome=failed reason=timeout
    out=$(watch 10 "$q" R1 "$p" 0)
    has "dead: pending events relayed first" "n1-queue q3: T-1 finished: failed (timeout)" "$out"
    has "dead: runner gone line" "n1-queue q3: runner (pid $p) is gone without a finish or halt event. Watch ended." "$out"
    has "dead: exits 0" "rc=0" "$out"
    assert_eq "dead: cursor removed" "no" "$([ -e "$q/.watch-R1.sessA" ] && echo yes || echo no)"
}

test_sessions_independent() {
    local q a b; q=$(newq q4)
    ev "$q" R1 escalated ticket=T-1 reason=q
    a=$(watch 2 "$q" R1 "$$" 0)
    b=$(N1_SESSION_ID=sessB watch 2 "$q" R1 "$$" 0)
    has "sessions: A relays" "T-1 needs you" "$a"
    has "sessions: B relays independently" "T-1 needs you" "$b"
    assert_eq "sessions: separate cursors" "1 1" "$(cat "$q/.watch-R1.sessA" 2>/dev/null) $(cat "$q/.watch-R1.sessB" 2>/dev/null)"
}

# N1-55: an escalation with a mirrored question file prints the full question; answer_delivered relays.
test_question_mirror_and_answer_delivered() {
    local q out; q=$(newq q6)
    printf '{"ticket":"T-1","step":"brainstorm","question":"Back-port the cron prompts?","options":["Back-port","Skip\\u001b[2J"],"recommended":"Back-port","rationale":"cron drift seen in 3 repos\\u202e"}' \
        > "$q/.question-T-1.json"
    printf '{"ticket":"T-3","question":"Pick","options":["A","B","o3","o4","o5","o6","o7","o8","o9","o10","o11"],"recommended":"","rationale":"No recommendation. The options are equivalent given the available evidence; select based on team preference."}' \
        > "$q/.question-T-3.json"
    ev "$q" R1 escalated ticket=T-3 session=0000cafe reason="r"
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="truncated reason"
    ev "$q" R1 escalated ticket=T-2 session=0000beef reason="no file here"
    ev "$q" R1 answer_delivered ticket=T-1 session=0000abcd reason="Back-port"
    ev "$q" R1 queue_done reason="done"
    out=$(watch 10 "$q" R1 "$$" 0)
    has   "mirror: header with answer + attach" \
        'n1-queue q6: T-1 needs you (answer: /n1:n1-queue --answer T-1 "<text>"; resume: claude attach 0000abcd):' "$out"
    has   "mirror: question" "  Q: Back-port the cron prompts?" "$out"
    has   "mirror: option" "  - Back-port" "$out"
    has   "mirror: recommended" "  Recommended: Back-port" "$out"
    has   "mirror: recommended with rationale" "  Recommended: Back-port — cron drift seen in 3 repos" "$out"
    lacks "mirror: bidi/C1 stripped" $'\u202e' "$out"
    lacks "mirror: options capped at 10" "  - o11" "$out"
    has   "mirror: no-recommendation rationale" \
        $'  No recommendation. The options are equivalent given the available evidence; select based on team preference.\n  - A' "$out"
    lacks "mirror: control chars stripped" $'\e' "$out"
    lacks "mirror: truncated reason replaced" "needs you: truncated reason" "$out"
    has   "mirror: no file keeps one-liner" "n1-queue q6: T-2 needs you: no file here (resume: claude attach 0000beef)" "$out"
    has   "relay: answer delivered line" "n1-queue q6: T-1 answer delivered, resuming." "$out"
}

test_escalated_json_reason_fallback_rendered() {
    # N1-60 [CR-1]: once .question-<ticket>.json is gone, the escalated event's reason may
    # still hold the packed JSON (durable-storage form). The fallback must render it the same
    # way the live question-file branch does, never print the raw JSON.
    local q out; q=$(newq q8)
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason='{"question":"Pick a DB?","options":["A","B"]}'
    out=$(watch 2 "$q" R1 "$$" 0)
    has   "json-reason fallback: header with answer + attach" \
        'n1-queue q8: T-1 needs you (answer: /n1:n1-queue --answer T-1 "<text>"; resume: claude attach 0000abcd):' "$out"
    has   "json-reason fallback: question rendered" "  Q: Pick a DB?" "$out"
    has   "json-reason fallback: option rendered" "  - A" "$out"
    lacks "json-reason fallback: raw JSON never printed" '{"question"' "$out"
}

test_escalated_json_reason_fallback_over_300_chars_rendered() {
    # N1-60 [CR-4]: the reader's 300-char cap must not truncate a packed-question reason
    # before the fallback parses it — escalate() already caps at write time (2000/field,
    # <=10 options), so a realistic packed question well over 300 chars must still parse
    # and render in full, not print truncated raw JSON.
    local q out question rationale reason
    q=$(newq q10)
    question="Which database engine should we standardize on for the new reporting service, given our existing Postgres footprint and the team's familiarity with it versus the operational wins of a managed columnar store?"
    rationale="Postgres keeps operational overhead low and reuses existing expertise across the team, while a columnar store would need new tooling, new on-call runbooks, and a migration plan for existing reports."
    reason=$(jq -nc --arg q "$question" --arg rat "$rationale" \
        '{question: $q, options: ["Postgres","ClickHouse","BigQuery","Snowflake"], recommended: "Postgres", rationale: $rat}')
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="$reason"
    out=$(watch 2 "$q" R1 "$$" 0)
    has   "long json-reason fallback: question rendered in full" "  Q: $question" "$out"
    has   "long json-reason fallback: option rendered" "  - ClickHouse" "$out"
    has   "long json-reason fallback: recommended with rationale" "  Recommended: Postgres — $rationale" "$out"
    lacks "long json-reason fallback: raw JSON never printed" '{"question"' "$out"
}

# N1-216: optional alternatives render under their option; absent or non-object renders as before.
test_question_alternatives_rendered() {
    local q out; q=$(newq qalt)
    printf '{"ticket":"T-1","step":"plan","question":"Pick a DB?","options":["A","B","C"],"recommended":"A","rationale":"repo uses A","alternatives":{"B":"works when the team runs B\\u001b[2J","Z":"never shown"}}' \
        > "$q/.question-T-1.json"
    printf '{"ticket":"T-2","step":"plan","question":"Pick one?","options":["A","B"],"recommended":"A","rationale":"x","alternatives":"not an object"}' \
        > "$q/.question-T-2.json"
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="r1"
    ev "$q" R1 escalated ticket=T-2 session=0000beef reason="r2"
    ev "$q" R1 escalated ticket=T-3 session=0000cafe reason='{"question":"Packed?","options":["A","B"],"recommended":"A","rationale":"x","alternatives":{"B":"works when packed"}}'
    ev "$q" R1 queue_done reason="done"
    out=$(watch 10 "$q" R1 "$$" 0)
    has   "alternatives: note printed under its option" $'  - B\n      works when the team runs B' "$out"
    has   "alternatives: option without a note unchanged" $'  - A\n  - B' "$out"
    lacks "alternatives: control chars stripped in notes" $'\e' "$out"
    lacks "alternatives: key matching no option not printed" "never shown" "$out"
    has   "alternatives: non-object field renders as before" $'  - A\n  - B\n  Recommended: A — x' "$out"
    lacks "alternatives: non-object value never printed" "not an object" "$out"
    # the packed-reason fallback prints jq -R output (JSON-quoted lines, pre-existing), so match the indented note itself
    has   "alternatives: packed-reason fallback renders notes" '      works when packed' "$out"
}

test_escalated_plaintext_brace_reason_unchanged() {
    # N1-60 [SEC-4]/[CR-3]: a plain-text reason that happens to start with "{" but is not a
    # JSON question object must print unchanged, exactly as before N1-60.
    local q out; q=$(newq q9)
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason='{not json, just text that starts with a brace'
    out=$(watch 2 "$q" R1 "$$" 0)
    has "plain-text brace reason: printed unchanged" \
        'n1-queue q9: T-1 needs you: {not json, just text that starts with a brace (resume: claude attach 0000abcd)' "$out"
}

test_escalated_plaintext_long_reason_capped_at_300() {
    # N1-60 [CR-4]: a plain-text reason (not a packed question) must still be capped at
    # 300 chars by the reader — only packed-question reasons are exempt from the cap.
    local q out long; q=$(newq q11)
    long=$(printf 'x%.0s' $(seq 1 400))
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="$long"
    out=$(watch 2 "$q" R1 "$$" 0)
    has   "long plain-text reason: capped prefix present" "needs you: ${long:0:300}" "$out"
    lacks "long plain-text reason: not printed in full" "${long:0:301}" "$out"
}

test_rejects_bad_input_and_sanitizes() {
    local q out; q=$(newq q5)
    out=$(watch 2 "$q" "../R1" "$$" 0 2>&1)
    has "input: path-like run_id rejected" "bad run or session id" "$out"
    out=$(watch 2 "$q" R1 "-1" 0 2>&1)
    has "input: non-numeric pid rejected" "bad runner pid" "$out"
    ev "$q" R1 halted reason="$(printf 'a\033[31mb')"
    out=$(watch 5 "$q" R1 "$$" 0)
    has "sanitize: control chars replaced" "halted: a [31mb. Watch ended." "$out"
}

# N1-89: ticket-watch events written by a child are relayed.
test_ticket_watch_events_relayed() {
    local q out; q=$(newq q_tw)
    ev "$q" R1 ticket_comment ticket=T-1 reason="Alice: please also cover CSV"
    ev "$q" R1 ticket_replan ticket=T-1 reason="description edited by Alice"
    ev "$q" R1 stalled ticket=T-1 reason="phase=review age=31m"
    ev "$q" R1 queue_done reason="done"
    out=$(watch 10 "$q" R1 "$$" 0)
    has "N1-89: ticket_comment relayed" "T-1 has a new external ticket comment: Alice: please also cover CSV" "$out"
    has "N1-89: ticket_replan relayed" "T-1 re-planned after an external ticket change: description edited by Alice" "$out"
    has "N1-315: stalled relayed" "T-1 may be stalled (phase=review age=31m)" "$out"
}

# N1-393. Bug caught: an errored Orca worker stop was invisible to the watch, so the user saw no sign of it.
test_escalation_retracted_relayed() {
    # N1-422 AC3: a merge after "needs you" prints a retraction and resets the ticket's dedupe, so an identical
    # later escalation relays again.
    local q out; q=$(newq q42)
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="chained n1-finish needs you"
    ev "$q" R1 escalation_retracted ticket=T-1 session=0000abcd reason="PR merged"
    ev "$q" R1 escalated ticket=T-1 session=0000abcd reason="chained n1-finish needs you"
    ev "$q" R1 queue_done reason="0 PR"
    out=$(watch 10 "$q" R1 "$$" 0)
    has   "retracted: line" "n1-queue q42: T-1 no longer needs you (PR merged)." "$out"
    assert_eq "retracted: dedupe reset, identical re-ask relays" "2" "$(grep -cF 'T-1 needs you: chained n1-finish needs you' <<<"$out")"
}

test_worker_stopped_errored_relayed() {
    local q out; q=$(newq q-ws)
    ev "$q" R1 worker_stopped ticket=T-1 reason=$'stopped (errored): boom\e[2J'
    ev "$q" R1 ticket_finished ticket=T-2 outcome=pr pr=https://example.test/pr/2
    ev "$q" R1 worker_stopped ticket=T-2 reason="stopped (finished): done"
    ev "$q" R1 queue_done reason="done"
    out=$(watch 10 "$q" R1 "$$" 0)
    assert_eq "N1-393: errored stop gives one line" "1" "$(grep -cF 'T-1 worker stopped, needs attention (stopped (errored): boom' <<<"$out")"
    lacks "N1-393: control chars stripped" $'\e' "$out"
    assert_eq "N1-393: finished stop after ticket_finished adds no line" "1" "$(grep -c 'T-2' <<<"$out")"
}

# N1-478 AC3/AC4. Bug caught: a worker that ended its turn after its PR, and owed workers holding the only slot, gave
# the watching session no line at all.
test_owed_and_slot_held_relayed() {
    local q out; q=$(newq q-ow)
    ev "$q" R1 worker_owed ticket=T-1 reason="worker stopped after its PR without CI/finish"
    ev "$q" R1 slot_held ticket="T-1 T-2" reason="1 pending row(s) waiting"
    ev "$q" R1 queue_done reason="done"
    out=$(watch 10 "$q" R1 "$$" 0)
    has "N1-478: worker_owed relayed with the resume hint" \
        "n1-queue q-ow: T-1 worker ended its turn after the PR without finishing (worker stopped after its PR without CI/finish); resume: n1-start T-1" "$out"
    has "N1-478: slot_held relayed" "n1-queue q-ow: T-1 T-2 still hold the slot after their PR; 1 pending row(s) waiting" "$out"
}

# N1-708 AC2/AC3/AC4. Bug caught: a story final PR held as waits:<reason> gave the watching session no line, and the
# codex-instructions-changed wait (never cleared by the runner) did not say what to do next.
test_final_pr_waits_relayed() {
    local q out; q=$(newq q-fw)
    printf -- '---\nstory_id: S-1\n---\n' > "$q/queue.md"
    ev "$q" R1 final_pr_merge ticket=S-1 pr=https://github.com/o/r/pull/9 outcome=waits reason="waits: codex-instructions-changed"
    ev "$q" R1 final_pr_merge ticket=S-1 pr=https://github.com/o/r/pull/8 outcome=waits reason="waits: not-authorized"
    ev "$q" R1 final_pr_merge ticket=S-1 pr=https://github.com/o/r/pull/7 outcome=merged reason="merged"
    ev "$q" R1 queue_done reason="0 PR / 2 awaiting / 0 failed"
    out=$(watch 10 "$q" R1 "$$" 0)
    has "N1-708: codex-instructions-changed names PR, reason and next steps" \
        "n1-queue q-fw: S-1 final PR https://github.com/o/r/pull/9 waits: codex-instructions-changed; review and merge it, then /n1:n1-finish S-1" "$out"
    has "N1-708: other wait relayed with PR and reason" "n1-queue q-fw: S-1 final PR https://github.com/o/r/pull/8 waits: not-authorized" "$out"
    lacks "N1-708: other wait has no finish hint" "pull/8 waits: not-authorized; review" "$out"
    lacks "N1-708: merged final PR stays silent" "pull/7" "$out"
    # queue-integration run: the event ticket is the queue id, not story_id, so the hint names the PR number
    q=$(newq q-fwq)
    ev "$q" R1 final_pr_merge ticket=q-fwq-20261208T000000Z pr=https://github.com/o/r/pull/9 outcome=waits reason="waits: codex-instructions-changed"
    ev "$q" R1 queue_done reason=done
    out=$(watch 10 "$q" R1 "$$" 0)
    has "N1-708: queue run hint uses the PR number" \
        "final PR https://github.com/o/r/pull/9 waits: codex-instructions-changed; review and merge it, then /n1:n1-finish 9" "$out"
}

# N1-676 AC1/AC5: answered prints at once, resets the escalation dedupe, and flushes a held batch first.
test_answered_relayed() {
    local q out; q=$(newq q-ans)
    ev "$q" R1 escalated ticket=T-1 session=orca:task-1/d-1 reason="Which DB?"
    ev "$q" R1 ticket_finished ticket=T-2 outcome=merged
    ev "$q" R1 answered ticket=T-1 session=orca:task-1/d-1 reason=worktree
    ev "$q" R1 escalated ticket=T-1 session=orca:task-1/d-1 reason="Which DB?"
    ev "$q" R1 queue_done reason=done
    out=$(watch 10 "$q" R1 "$$" 0)
    has "answered: line" "n1-queue q-ans: T-1 answered in its worktree, resuming." "$out"
    assert_eq "answered: dedupe reset, re-ask relays" 2 "$(grep -cF 'T-1 needs you' <<<"$out")"
    assert_eq "answered: batch printed before the answered line" "since|answered" \
        "$(grep -oE 'since|answered in' <<<"$out" | sed 's/ in$//' | head -2 | paste -sd'|')"
}

# N1-676 AC4/AC5. Bug caught: every merged/closed line woke the queue session on its own.
test_batch_flush_on_immediate_line() {
    local q out hm; q=$(newq q-batch)
    ev "$q" R1 ticket_finished ticket=T-1 outcome=merged pr=https://x/pr/1
    ev "$q" R1 ticket_finished ticket=T-2 outcome=merged
    ev "$q" R1 ticket_finished ticket=T-1 outcome=closed
    ev "$q" R1 escalated ticket=T-3 session=0000abcd reason="Pick"
    ev "$q" R1 queue_done reason=done
    out=$(watch 10 "$q" R1 "$$" 0)
    hm=$(date -d "$(jq -r 'select(.ticket == "T-1") | .ts' "$q/events.jsonl" | head -1)" +%H:%M)
    has   "batch: one line, merged+closed of one ticket is one item" "n1-queue q-batch: since $hm: T-1 merged and closed, T-2 merged" "$out"
    assert_eq "batch: printed once" 1 "$(grep -c ': since ' <<<"$out")"
    assert_eq "batch: precedes the needs-you line" "since|needs" \
        "$(grep -oE 'since|needs you' <<<"$out" | sed 's/ you$//' | head -2 | paste -sd'|')"
    lacks "batch: no per-ticket finished line" "T-2 finished:" "$out"
}

test_batch_flush_at_queue_end_and_other_outcomes_immediate() {
    local q out; q=$(newq q-end)
    ev "$q" R1 ticket_finished ticket=T-1 outcome=merged
    ev "$q" R1 queue_done reason=done
    out=$(watch 10 "$q" R1 "$$" 0)
    assert_eq "end: batch then finished" "since|finished: done" \
        "$(grep -oE 'since|finished: done' <<<"$out" | paste -sd'|')"
    q=$(newq q-imm)
    ev "$q" R1 ticket_finished ticket=T-1 outcome=pr pr=https://x/pr/1
    ev "$q" R1 ticket_finished ticket=T-2 outcome=failed reason=timeout
    out=$(watch 2 "$q" R1 "$$" 0)
    has "imm: pr prints at once" "T-1 finished: pr https://x/pr/1" "$out"
    has "imm: failed prints at once" "T-2 finished: failed (timeout)" "$out"
}

test_batch_flush_runner_gone() {
    local q p out; q=$(newq q-gone); p=$(bash -c 'echo $$')
    ev "$q" R1 ticket_finished ticket=T-1 outcome=closed
    out=$(watch 10 "$q" R1 "$p" 0)
    assert_eq "gone: batch before the runner-gone line" "since|runner" \
        "$(grep -oE ': since|runner \(pid' <<<"$out" | sed 's/^: //; s/ (pid$//' | paste -sd'|')"
}

test_batch_flush_after_4h() {
    local q out; q=$(newq q-age)
    printf '{"ts":"%s","queue":"q-age","run_id":"R1","event":"ticket_finished","ticket":"T-1","outcome":"merged","pr":"","session":"","duration_s":null,"reason":""}\n' \
        "$(date -u -d '-5 hours' +%Y-%m-%dT%H:%M:%SZ)" >> "$q/events.jsonl"
    ev "$q" R1 ticket_finished ticket=T-2 outcome=closed
    out=$(watch 2 "$q" R1 "$$" 0)
    has "age: oldest held item past 4 h flushes the batch" ": T-1 merged, T-2 closed" "$out"
    has "age: still watching" "rc=124" "$out"
    assert_eq "age: anchor cleared after the flush" "2" "$(paste -sd' ' "$q/.watch-R1.sessA")"
}

# N1-676 AC6 / D6: a watch restart re-prints held lines once; none is lost.
test_batch_restart_replays_hold() {
    local q out; q=$(newq q-hold)
    ev "$q" R1 ticket_finished ticket=T-1 outcome=merged
    ev "$q" R1 unblocked ticket=T-9 session=0000abcd
    ev "$q" R1 ticket_finished ticket=T-2 outcome=merged
    out=$(watch 2 "$q" R1 "$$" 0)
    assert_eq "hold: nothing printed while held" "rc=124" "$out"
    assert_eq "hold: cursor keeps the anchor" "3 0" "$(paste -sd' ' "$q/.watch-R1.sessA")"
    out=$(watch 2 "$q" R1 "$$")
    assert_eq "restart: hold rebuilt silently" "rc=124" "$out"
    assert_eq "restart: anchor unchanged" "3 0" "$(paste -sd' ' "$q/.watch-R1.sessA")"
    ev "$q" R1 queue_done reason=done
    out=$(watch 10 "$q" R1 "$$")
    assert_eq "restart: held line printed once" 1 "$(grep -cE ': since [0-9]{2}:[0-9]{2}: T-1 merged, T-2 merged$' <<<"$out")"
    has "restart: then finished" "finished: done. Watch ended." "$out"
}

test_run_id_filter_and_finish
test_halt_draining_keeps_watch
test_escalated_terminal_outcome_hints_n1_start
test_escalated_orca_session_answer_hint
test_escalated_dedupe
test_escalated_dedupe_full_reason
test_adopt_from_eof_and_resume
test_runner_dead
test_sessions_independent
test_question_mirror_and_answer_delivered
test_ticket_watch_events_relayed
test_escalated_json_reason_fallback_rendered
test_escalated_json_reason_fallback_over_300_chars_rendered
test_question_alternatives_rendered
test_escalated_plaintext_brace_reason_unchanged
test_escalated_plaintext_long_reason_capped_at_300
test_rejects_bad_input_and_sanitizes
test_worker_stopped_errored_relayed
test_escalation_retracted_relayed
test_owed_and_slot_held_relayed
test_final_pr_waits_relayed
test_answered_relayed
test_batch_flush_on_immediate_line
test_batch_flush_at_queue_end_and_other_outcomes_immediate
test_batch_flush_runner_gone
test_batch_flush_after_4h
test_batch_restart_replays_hold

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
