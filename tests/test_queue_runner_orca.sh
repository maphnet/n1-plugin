#!/usr/bin/env bash
# Tests for lib/queue.sh and scripts/n1-queue-run.sh: Orca orchestration backend.
# Shared setup and fixtures: tests/queue_runner_lib.sh (N1-304 split).
set -euo pipefail
source "$(dirname "$0")/queue_runner_lib.sh"

# N1-268 AC2 (lib side). Bugs caught: a failed close still recording "stopped" and dropping the identity (merge guard
# off for a live worker); a worktree-wide close; closing a worker whose PR already merged.
test_orca_stop_worker() {
    local tmp out rc sent
    tmp=$(mktemp -d); orca_live_fixture "$tmp" https://github.com/o/r/pull/1; sent="$tmp/n1home/queue/sentinels/T-A.env"
    assert_eq "stop-lib: listed as unsettled" "1	T-A	$tmp/n1home	task-T-A	d-T-A" "$(orca_lib "$tmp" n1_orca_unsettled "$tmp/queue.md")"
    rc=0; out=$(FAKE_ORCA_CLOSE_FAIL=1 orca_lib "$tmp" n1_orca_stop_worker "$tmp/queue.md" 1 T-A "$tmp/n1home" task-T-A d-T-A run-1) || rc=$?
    assert_eq "stop-lib: close failure is non-zero" "1" "$rc"
    assert_eq "stop-lib: close failure reported" "yes" "$(grep -qF 'stop failed: T-A' <<< "$out" && echo yes || echo no)"
    assert_eq "stop-lib: close failure keeps row" "in-progress" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "stop-lib: close failure keeps identity" "yes" "$([ -e "$sent" ] && echo yes || echo no)"
    assert_eq "stop-lib: close failure releases nothing" "0" "$(grep -c worker-release "$tmp/fake/orca-calls" || true)"
    out=$(orca_lib "$tmp" n1_orca_stop_worker "$tmp/queue.md" 1 T-A "$tmp/n1home" task-T-A d-T-A run-1)
    assert_eq "stop-lib: stopped" "stopped: T-A" "$out"
    assert_eq "stop-lib: own handle closed (failed try + retry)" "2" "$(grep -c '^terminal close --terminal term-A' "$tmp/fake/orca-calls" || true)"
    assert_eq "stop-lib: never worktree-wide" "0" "$(grep -c -- '--all' "$tmp/fake/orca-calls" || true)"
    assert_eq "stop-lib: Plan + Runs stopped" "stopped stopped" "$(plan_cell "$tmp/queue.md" 1 8) $(_n1_queue_run_outcome "$tmp/queue.md" T-A)"
    assert_eq "stop-lib: identity removed" "no" "$([ -e "$sent" ] && echo yes || echo no)"
    assert_eq "stop-lib: event stopped" "stopped" "$(jq -r 'select(.event=="ticket_finished") | .outcome' "$tmp/events.jsonl")"
    assert_eq "stop-lib: nothing left to stop" "" "$(orca_lib "$tmp" n1_orca_unsettled "$tmp/queue.md")"
    rm -rf "$tmp"
    # N1-268 SEC-1. Bugs caught: a stale or child-forged overview.md pr_url (no queue_run_id of this run) recorded as
    # merged and the live worker's identity dropped without closing it; a merged PR whose worker is not yet settled.
    stop_merged_fixture() {   # <tmp> <stamp 0|1> <worker row state> [Plan repo nwo, default o/r] [PR head, default u/T-A]
        orca_live_fixture "$1" https://github.com/o/r/pull/1
        printf '#!/bin/sh\ncase "$*" in *isCrossRepository*) printf "false\\t2099-01-01T00:00:00Z\\t\\n" ;; *headRefName*) echo %s ;; *"pr view"*) echo MERGED ;; *"repo view"*) echo %s ;; esac\n' "${5:-u/T-A}" "${4:-o/r}" > "$1/bin/gh"; chmod +x "$1/bin/gh"
        n1_write_frontmatter "$1/queue.md" run_id RID
        [ "$2" = 1 ] && n1_write_frontmatter "$1/n1home/memory/T-A/overview.md" queue_run_id RID
        wl_set "$1" "$(wl_row T-A "$3" | jq -c '.resource.terminalHandle = "term-A"')"
    }
    tmp=$(mktemp -d); stop_merged_fixture "$tmp" 1 succeeded; sent="$tmp/n1home/queue/sentinels/T-A.env"
    assert_eq "stop-lib: merged PR recorded" "merged: T-A" \
        "$(orca_lib "$tmp" n1_orca_stop_worker "$tmp/queue.md" 1 T-A "$tmp/n1home" task-T-A d-T-A run-1)"
    assert_eq "stop-lib: settled merged worker not closed" "0" "$(grep -c '^terminal close' "$tmp/fake/orca-calls" || true)"
    assert_eq "stop-lib: merged row pr / Runs merged" "pr merged" "$(plan_cell "$tmp/queue.md" 1 8) $(_n1_queue_run_outcome "$tmp/queue.md" T-A)"
    assert_eq "stop-lib: merged identity removed" "no" "$([ -e "$sent" ] && echo yes || echo no)"
    rm -rf "$tmp"
    # N1-625. Bug caught: a merged PR in another repo (child-written pr_url) recorded merged for this Plan row.
    tmp=$(mktemp -d); stop_merged_fixture "$tmp" 1 succeeded x/y
    assert_eq "stop-lib: cross-repo merged PR -> stopped" "stopped: T-A" \
        "$(orca_lib "$tmp" n1_orca_stop_worker "$tmp/queue.md" 1 T-A "$tmp/n1home" task-T-A d-T-A run-1)"
    assert_eq "stop-lib: cross-repo -> Plan + Runs stopped" "stopped stopped" "$(plan_cell "$tmp/queue.md" 1 8) $(_n1_queue_run_outcome "$tmp/queue.md" T-A)"
    assert_eq "stop-lib: cross-repo -> no merged event" "stopped" "$(jq -r 'select(.event=="ticket_finished") | .outcome' "$tmp/events.jsonl" | paste -sd,)"
    rm -rf "$tmp"
    # N1-624 SEC-1 (CWE-345). Bug caught: another ticket's merged PR in the same repo (child-written pr_url) recorded merged.
    tmp=$(mktemp -d); stop_merged_fixture "$tmp" 1 succeeded o/r u/T-B
    assert_eq "stop-lib: other ticket's merged PR -> stopped" "stopped: T-A" \
        "$(orca_lib "$tmp" n1_orca_stop_worker "$tmp/queue.md" 1 T-A "$tmp/n1home" task-T-A d-T-A run-1)"
    assert_eq "stop-lib: other ticket's PR -> Plan + Runs stopped" "stopped stopped" "$(plan_cell "$tmp/queue.md" 1 8) $(_n1_queue_run_outcome "$tmp/queue.md" T-A)"
    assert_eq "stop-lib: other ticket's PR -> no merged event" "stopped" "$(jq -r 'select(.event=="ticket_finished") | .outcome' "$tmp/events.jsonl" | paste -sd,)"
    rm -rf "$tmp"
    tmp=$(mktemp -d); stop_merged_fixture "$tmp" 0 running; sent="$tmp/n1home/queue/sentinels/T-A.env"
    assert_eq "stop-lib: unattributed pr_url is not a merge" "stopped: T-A" \
        "$(orca_lib "$tmp" n1_orca_stop_worker "$tmp/queue.md" 1 T-A "$tmp/n1home" task-T-A d-T-A run-1)"
    assert_eq "stop-lib: unattributed pr_url -> live worker closed" "1" "$(grep -c '^terminal close --terminal term-A' "$tmp/fake/orca-calls" || true)"
    assert_eq "stop-lib: unattributed pr_url -> stopped, not merged" "stopped stopped" "$(plan_cell "$tmp/queue.md" 1 8) $(_n1_queue_run_outcome "$tmp/queue.md" T-A)"
    rm -rf "$tmp"
    tmp=$(mktemp -d); stop_merged_fixture "$tmp" 1 running; sent="$tmp/n1home/queue/sentinels/T-A.env"
    assert_eq "stop-lib: merged but live worker -> merged" "merged: T-A" \
        "$(orca_lib "$tmp" n1_orca_stop_worker "$tmp/queue.md" 1 T-A "$tmp/n1home" task-T-A d-T-A run-1)"
    assert_eq "stop-lib: merged but live worker is closed" "1" "$(grep -c '^terminal close --terminal term-A' "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
    tmp=$(mktemp -d); stop_merged_fixture "$tmp" 1 running; sent="$tmp/n1home/queue/sentinels/T-A.env"
    out=$(FAKE_ORCA_CLOSE_FAIL=1 orca_lib "$tmp" n1_orca_stop_worker "$tmp/queue.md" 1 T-A "$tmp/n1home" task-T-A d-T-A run-1) || true
    assert_eq "stop-lib: merged live worker, close failed -> identity kept" "yes" "$([ -e "$sent" ] && echo yes || echo no)"
    rm -rf "$tmp"
    # N1-333 AC5. Bugs caught: a worker whose terminal is gone never stoppable (fail closed before recording anything);
    # an unreadable list or a listed no-handle worker treated as gone (identity dropped for a possibly live worker).
    local how
    for how in absent missing; do
        tmp=$(mktemp -d); orca_live_fixture "$tmp" https://github.com/o/r/pull/1; sent="$tmp/n1home/queue/sentinels/T-A.env"
        if [ "$how" = absent ]; then wl_set "$tmp"
        else wl_set "$tmp" "$(wl_row T-A running unverifiable terminal_missing | jq -c '.resource.terminalHandle = "term-A"')"; fi
        out=$(orca_lib "$tmp" n1_orca_stop_worker "$tmp/queue.md" 1 T-A "$tmp/n1home" task-T-A d-T-A run-1)
        assert_eq "stop-lib: terminal $how -> note + stopped" \
            "note: T-A worker terminal already gone; nothing to close|stopped: T-A" "$(paste -sd'|' <<< "$out")"
        assert_eq "stop-lib: terminal $how -> no close call" "0" "$(grep -c '^terminal close' "$tmp/fake/orca-calls" || true)"
        assert_eq "stop-lib: terminal $how -> Plan + Runs stopped" "stopped stopped" \
            "$(plan_cell "$tmp/queue.md" 1 8) $(_n1_queue_run_outcome "$tmp/queue.md" T-A)"
        assert_eq "stop-lib: terminal $how -> released, identity removed" "1|no" \
            "$(grep -c 'worker-release --dispatch d-T-A' "$tmp/fake/orca-calls" || true)|$([ -e "$sent" ] && echo yes || echo no)"
        rm -rf "$tmp"
    done
    for how in unreadable no-handle; do
        tmp=$(mktemp -d); orca_live_fixture "$tmp" https://github.com/o/r/pull/1; sent="$tmp/n1home/queue/sentinels/T-A.env"
        rc=0
        if [ "$how" = unreadable ]; then
            out=$(FAKE_ORCA_WL_FAIL_AFTER=0 orca_lib "$tmp" n1_orca_stop_worker "$tmp/queue.md" 1 T-A "$tmp/n1home" task-T-A d-T-A run-1) || rc=$?
        else
            wl_set "$tmp" "$(wl_row T-A running)"   # listed, resource {}, no terminal_missing
            out=$(orca_lib "$tmp" n1_orca_stop_worker "$tmp/queue.md" 1 T-A "$tmp/n1home" task-T-A d-T-A run-1) || rc=$?
        fi
        assert_eq "stop-lib: $how list -> fail closed (rc, row, identity, no release)" "1|in-progress|yes|0" \
            "$rc|$(plan_cell "$tmp/queue.md" 1 8)|$([ -e "$sent" ] && echo yes || echo no)|$(grep -c worker-release "$tmp/fake/orca-calls" || true)"
        assert_eq "stop-lib: $how list -> stop failed line" "yes" "$(grep -qF 'stop failed: T-A' <<< "$out" && echo yes || echo no)"
        rm -rf "$tmp"
    done
}

test_orca_parallel_workers() {   # AC1
    local tmp rid last_start first_rel; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done" "T-C:done"; mk_orca "$tmp"; cfg_set "$tmp" '.queue.maxConcurrent = 3'
    assert_eq "orca: exit 0" "0" "$(run_orca_queue "$tmp")"
    rid=$(n1_read_frontmatter "$tmp/queue.md" run_id)
    assert_eq "orca: Run id stored" "run-1" "$(n1_read_frontmatter "$tmp/queue.md" orca_run_id)"
    assert_eq "orca: rows reach pr" "pr,pr,pr" "$(plan_cell "$tmp/queue.md" 1 8),$(plan_cell "$tmp/queue.md" 2 8),$(plan_cell "$tmp/queue.md" 3 8)"
    assert_eq "orca: no claude --bg child" "0" "$(grep -c '^launch ' <<< "$(cat "$tmp/fake/events" 2>/dev/null)" || true)"
    last_start=$(grep -n worker-start "$tmp/fake/orca-calls" | tail -1 | cut -d: -f1)
    first_rel=$(line_of "$tmp/fake/orca-calls" worker-release)
    assert_eq "orca: 3 workers running at once" "3,yes" \
        "$(grep -c worker-start "$tmp/fake/orca-calls"),$([ -n "$first_rel" ] && [ "$last_start" -lt "$first_rel" ] && echo yes || echo no)"
    assert_eq "orca: worker flags" "yes" \
        "$(grep -qF -- "--task task-T-A --worktree new-top-level --name T-A --repo path:$tmp --agent claude --model sonnet" "$tmp/fake/orca-calls" && echo yes || echo no)"
    assert_eq "orca: Session cell" "orca:task-T-A/d-T-A" "$(n1_queue_session_id "$tmp/queue.md" T-A)"
    assert_eq "orca: sentinel written before worker-start" "4" \
        "$(grep -c -e '^N1_HEADLESS=1$' -e "^N1_QUEUE_RUN_ID=$rid$" -e '^N1_ORCA_TASK=task-T-A$' -e "^N1_ORCA_REPO=$tmp$" "$tmp/fake/sentinel.T-A")"
    assert_eq "orca: every worker released" "3" "$(grep -c worker-release "$tmp/fake/orca-calls")"
    assert_eq "orca: sentinels removed" "0" "$(ls "$tmp/n1home/queue/sentinels" 2>/dev/null | grep -c '\.env$' || true)"
    rm -rf "$tmp"
}

# N1-291: story-mode Orca workers start from origin/story/<ID> and their identity file carries the story keys;
# tag mode gets neither.
test_orca_story_base() {
    local tmp t2
    tmp=$(mktemp -d); sb_fixture "$tmp" story; mk_orca "$tmp"
    assert_eq "orca-story: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-story: every worker-start carries --base-branch" "2" \
        "$(grep -c -- "--agent claude --base-branch origin/story/S-1" "$tmp/fake/orca-calls")"
    assert_eq "orca-story: identity file carries story keys" "2" \
        "$(grep -c -e '^N1_STORY_ID=S-1$' -e '^N1_STORY_BRANCH=story/S-1$' "$tmp/fake/sentinel.T-A")"
    t2=$(mktemp -d); sb_fixture "$t2" tag; mk_orca "$t2"
    run_orca_queue "$t2" >/dev/null   # exit code not asserted: tag-mode finalize paths are not this ticket's concern
    assert_eq "orca-tag: workers started" "yes" "$(grep -q worker-start "$t2/fake/orca-calls" && echo yes || echo no)"
    assert_eq "orca-tag: no --base-branch" "0" "$(grep -c -- --base-branch "$t2/fake/orca-calls" || true)"
    assert_eq "orca-tag: no story keys" "0" "$(grep -c '^N1_STORY_' "$t2/fake/sentinel.T-A" || true)"
    rm -rf "$tmp" "$t2"
}

# N1-292: on the Orca settle path the runner merges story children. A scheduled successor waits for that merge even
# without fullAuto (MERGE=true in story mode), and a predecessor whose merge was refused skips it with the reason.
# Ticket keys are T-1/T-2: n1_queue_schedule_rows drops a non-key ticket such as T-A.
test_orca_story_runner_merge() {
    local tmp
    tmp=$(mktemp -d); story_merge_fixture "$tmp" "T-1:done" "T-2:done"; mk_orca "$tmp"
    sched_set "$tmp" 2 T-2 T-1
    assert_eq "orca-story-merge: exit 0" 0 "$(run_orca_queue "$tmp")"
    assert_eq "orca-story-merge: T-1 merged first" yes "$(head -n1 "$tmp/fake/gh-merge" 2>/dev/null | grep -qF 'pull/1 ' && echo yes || echo no)"
    assert_eq "orca-story-merge: both merged" "merged,merged" "$(runs_outcome "$tmp/queue.md" T-1),$(runs_outcome "$tmp/queue.md" T-2)"
    rm -rf "$tmp"
    tmp=$(mktemp -d); story_merge_fixture "$tmp" "T-1:done" "T-2:done"; mk_orca "$tmp"
    sched_set "$tmp" 2 T-2 T-1
    echo 1 > "$tmp/fake/gh-merge-rc"; echo 'Pull request o/r#1 is not mergeable' > "$tmp/fake/gh-merge-err"
    run_orca_queue "$tmp" >/dev/null
    assert_eq "orca-story-merge refused: successor skipped with reason" "skip|predecessor T-1 not merged (finish:dirty)" \
        "$(plan_cell "$tmp/queue.md" 2 8)|$(plan_cell "$tmp/queue.md" 2 9)"
    assert_eq "orca-story-merge refused: successor never started" 0 "$(grep -c -- "--task task-T-2" "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
}

# N1-292 CR-1: a refused story merge (ci-pending) is retried by an Orca resume once CI is green: one merge, no double.
# CR-2: a PR merged elsewhere (not into the story branch) is not recorded merged by the settle fallback.
test_orca_story_merge_retry_and_wrong_base() {
    local tmp
    tmp=$(mktemp -d); story_merge_fixture "$tmp" "T-1:done"; mk_orca "$tmp"
    echo '[{"bucket":"pending"}]' > "$tmp/fake/gh-checks"; echo 8 > "$tmp/fake/gh-checks-rc"
    run_orca_queue "$tmp" >/dev/null
    assert_eq "orca-story-retry: pending CI merges nothing" "0|finish:ci-pending" "$(nlines "$tmp/fake/gh-merge")|$(plan_cell "$tmp/queue.md" 1 9)"
    echo '[{"bucket":"pass"}]' > "$tmp/fake/gh-checks"; echo 0 > "$tmp/fake/gh-checks-rc"
    run_orca_queue "$tmp" >/dev/null
    assert_eq "orca-story-retry: resume merges once" "1|merged" "$(nlines "$tmp/fake/gh-merge")|$(runs_outcome "$tmp/queue.md" T-1)"
    run_orca_queue "$tmp" >/dev/null
    assert_eq "orca-story-retry: a further resume does not merge again" 1 "$(nlines "$tmp/fake/gh-merge")"
    rm -rf "$tmp"
    tmp=$(mktemp -d); story_merge_fixture "$tmp" "T-1:done"; mk_orca "$tmp"
    printf 'MERGED\tmain\t%s\n' "$SM_PIN" > "$tmp/fake/gh-view.1"; echo MERGED > "$tmp/fake/gh-state"
    run_orca_queue "$tmp" >/dev/null
    assert_eq "orca-story-wrong-base: not recorded merged" no "$([ "$(runs_outcome "$tmp/queue.md" T-1)" = merged ] && echo yes || echo no)"
    rm -rf "$tmp"
}

test_orca_max_concurrent() {
    local tmp b_start a_rel; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"; cfg_set "$tmp" '.queue.maxConcurrent = 1'
    assert_eq "orca-max1: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-max1: legacy plan (no max_concurrent) logs the live-config fallback" "1" \
        "$(grep -c 'planned before N1-303' "$tmp/output.txt" || true)"
    b_start=$(line_of "$tmp/fake/orca-calls" "--task task-T-B"); a_rel=$(line_of "$tmp/fake/orca-calls" "worker-release --dispatch d-T-A")
    assert_eq "orca-max1: T-B starts only after T-A is released" "yes" \
        "$([ -n "$b_start" ] && [ -n "$a_rel" ] && [ "$b_start" -gt "$a_rel" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

test_orca_max_concurrent_default() {   # N1-272: legacy plan, no config -> 1
    local tmp b_start a_rel; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    assert_eq "orca-default: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-default: legacy plan falls back to maxConcurrent=1" "1" \
        "$(grep -c 'using live queue.maxConcurrent=1$' "$tmp/output.txt" || true)"
    b_start=$(line_of "$tmp/fake/orca-calls" "--task task-T-B"); a_rel=$(line_of "$tmp/fake/orca-calls" "worker-release --dispatch d-T-A")
    assert_eq "orca-default: T-B starts only after T-A is released" "yes" \
        "$([ -n "$b_start" ] && [ -n "$a_rel" ] && [ "$b_start" -gt "$a_rel" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

test_orca_max_concurrent_invalid() {   # N1-272: legacy plan, invalid live queue.maxConcurrent -> runner fallback 1
    local tmp b_start a_rel; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"; cfg_set "$tmp" '.queue.maxConcurrent = "x"'
    assert_eq "orca-invalid: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-invalid: invalid value falls back to maxConcurrent=1" "1" \
        "$(grep -c 'using live queue.maxConcurrent=1$' "$tmp/output.txt" || true)"
    b_start=$(line_of "$tmp/fake/orca-calls" "--task task-T-B"); a_rel=$(line_of "$tmp/fake/orca-calls" "worker-release --dispatch d-T-A")
    assert_eq "orca-invalid: T-B starts only after T-A is released" "yes" \
        "$([ -n "$b_start" ] && [ -n "$a_rel" ] && [ "$b_start" -gt "$a_rel" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

test_orca_held_blocker() {   # AC3: merge-gated, no --deps
    local tmp b_start a_rel; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    n1_queue_row_status "$tmp/queue.md" 2 held "blocked_on T-A"
    # N1-114 release fixture (as test_bg_held_user_merge): a github pr_url, MERGED into main, a syncable repo.
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    git init -q -b main "$tmp/origin"
    git -C "$tmp/origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m init
    git init -q -b work "$tmp"
    git -C "$tmp" remote add origin "$tmp/origin"
    echo "MERGED main" > "$tmp/fake/gh-state"
    assert_eq "orca-held: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-held: both pr" "pr,pr" "$(plan_cell "$tmp/queue.md" 1 8),$(plan_cell "$tmp/queue.md" 2 8)"
    b_start=$(line_of "$tmp/fake/orca-calls" "--task task-T-B"); a_rel=$(line_of "$tmp/fake/orca-calls" "worker-release --dispatch d-T-A")
    assert_eq "orca-held: dependent starts after its blocker completed" "yes" \
        "$([ -n "$b_start" ] && [ "$b_start" -gt "$a_rel" ] && echo yes || echo no)"
    assert_eq "orca-held: no --deps on tasks" "0" "$(grep task-create "$tmp/fake/orca-calls" | grep -vc -- "--deps \[\]" || true)"
    rm -rf "$tmp"; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    n1_queue_row_status "$tmp/queue.md" 2 held "blocked_on T-A"
    echo OPEN > "$tmp/fake/gh-state"
    assert_eq "orca-held-open: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-held-open: dependent never starts" "0" "$(grep -c -- "--task task-T-B" "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
}

test_orca_question_parks() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    orca_msg question task-T-A m-q1 "" "" "Orca question text" > "$tmp/fake/question"
    printf '{"ticket":"T-A","question":"Pick a DB?","options":["A","B"],"recommended":"A","rationale":"x"}' > "$tmp/.question-T-A.json"
    assert_eq "orca-ask: runner waits on the parked row" "143" "$(run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=6)"
    assert_eq "orca-ask: row parked" "awaiting-human" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "orca-ask: message id kept for --answer" "m-q1" "$(head -1 "$tmp/.ask-T-A" 2>/dev/null)"
    # N1-622 AC3: the mirrored .question file wins over the Orca question text.
    assert_eq "orca-ask: packed .question file wins over Orca text" "Pick a DB?" \
        "$(jq -R -r 'fromjson? | select(.event == "escalated" and .ticket == "T-A") | .reason | fromjson? | .question' "$tmp/events.jsonl")"
    assert_eq "orca-ask: one escalation" "1" "$(jq -r 'select(.event=="escalated" and .ticket=="T-A") | .ticket' "$tmp/events.jsonl" 2>/dev/null | wc -l | tr -d ' ')"
    assert_eq "orca-ask: never relaunched" "1" "$(grep -c worker-start "$tmp/fake/orca-calls")"
    rm -rf "$tmp"
}

# N1-622 AC1. Bug caught: a raw `orca orchestration ask` question (no .question file, no overview entry) escalated with
# an empty reason: n1_orca_events dropped the text and the row loop had no way to get it, so the watch printed
# "waiting for an answer" without the question.
test_orca_raw_question_text() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    orca_msg question task-T-A m-q1 "" "" $'Which DB?\nPostgres or SQLite' > "$tmp/fake/question"
    assert_eq "orca-raw-ask: runner waits on the parked row" "143" "$(run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=6)"
    assert_eq "orca-raw-ask: row parked" "awaiting-human" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "orca-raw-ask: marker line 1 is the message id" "m-q1" "$(head -1 "$tmp/.ask-T-A" 2>/dev/null)"
    assert_eq "orca-raw-ask: one escalation" "1" "$(jq -r 'select(.event=="escalated" and .ticket=="T-A") | .ticket' "$tmp/events.jsonl" 2>/dev/null | wc -l | tr -d ' ')"
    assert_eq "orca-raw-ask: escalated reason is the stripped question text" "Which DB? Postgres or SQLite" \
        "$(jq -R -r 'fromjson? | select(.event == "escalated" and .ticket == "T-A") | .reason' "$tmp/events.jsonl")"
    rm -rf "$tmp"
}

# N1-674 AC1/AC2. Bug caught: with an awaiting-human row left, the runner exited "queue done" subtaskTimeoutMinutes after
# the park, which ended the queue session watch; nothing restarted it until --run.
test_orca_parked_keeps_runner() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 1'
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    orca_msg question task-T-A m-q1 "" "" "Pick a DB?" > "$tmp/fake/question"
    assert_eq "orca-park-alive: runner alive at the tick cap" "143" "$(run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=12)"
    assert_eq "orca-park-alive: T-A parked" "awaiting-human" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "orca-park-alive: pending T-B started and ended pr" "1|pr" \
        "$(grep -c -- "--task task-T-B" "$tmp/fake/orca-calls" || true)|$(plan_cell "$tmp/queue.md" 2 8)"
    assert_eq "orca-park-alive: no parked exit" "0" "$(grep -c 'queue done' "$tmp/output.txt" || true)"
    assert_eq "orca-park-alive: no queue_done event" "0" "$(grep -c '"queue_done"' "$tmp/events.jsonl" 2>/dev/null || true)"
    assert_eq "orca-park-alive: a fresh .ask is not read as answered" "0" "$(grep -c '"answered"' "$tmp/events.jsonl" || true)"
    rm -rf "$tmp"
}

# N1-676 AC1. Bug caught: an answer typed in the Orca worker's own session left .ask in place, so the row stayed
# awaiting-human and the queue session never learned the worker resumed.
test_orca_answered_in_worktree() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 600'
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    orca_msg question task-T-A m-q1 "" "" "Pick a DB?" > "$tmp/fake/question"
    # tick 4: the user answered in the worker session 2 minutes after the park; the worker then writes ticket memory
    printf 'rm -f "%s"; touch -c -d "-120 seconds" "%s"; mkdir -p "%s"; echo answered >> "%s"\n' \
        "$tmp/fake/question" "$tmp/.ask-T-A" "$tmp/n1home/memory/T-A" "$tmp/n1home/memory/T-A/notes.md" > "$tmp/fake/at.4"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > /dev/null
    local evc_e evc_a evc_u
    evc_e=$(jq -cR 'fromjson? | select(.event == "escalated" and .ticket == "T-A")' "$tmp/events.jsonl" | wc -l | tr -d ' ')
    evc_a=$(jq -cR 'fromjson? | select(.event == "answered" and .ticket == "T-A" and .reason == "worktree")' "$tmp/events.jsonl" | wc -l | tr -d ' ')
    evc_u=$(jq -cR 'fromjson? | select(.event == "unblocked" and .ticket == "T-A")' "$tmp/events.jsonl" | wc -l | tr -d ' ')
    assert_eq "answered: one escalation, one answered, no unblocked" "1|1|0" "$evc_e|$evc_a|$evc_u"
    assert_eq "answered: row in-progress" "in-progress" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "answered: .ask and question file cleared" "no" \
        "$([ -e "$tmp/.ask-T-A" ] || [ -e "$tmp/.question-T-A.json" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

# N1-676 review: the 60 s grace is exact. Bug caught: find -mmin rounded the memory window up to a whole minute, so at
# .ask age 100 s a write 45 s after the park (inside the grace) read as answered and cleared an unanswered question.
test_orca_answered_grace_exact() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 600'
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    orca_msg question task-T-A m-q1 "" "" "Pick a DB?" > "$tmp/fake/question"
    # tick 4: park 100 s ago, one memory write 45 s after the park (55 s old: inside -mmin -1, outside the 40 s window);
    # every other memory file is backdated before the park
    printf 'rm -f "%s"; find "%s" -type f -exec touch -d "-200 seconds" {} +; touch -c -d "-100 seconds" "%s"; mkdir -p "%s"; echo early >> "%s"; touch -d "-55 seconds" "%s"\n' \
        "$tmp/fake/question" "$tmp/n1home/memory/T-A" "$tmp/.ask-T-A" "$tmp/n1home/memory/T-A" \
        "$tmp/n1home/memory/T-A/notes.md" "$tmp/n1home/memory/T-A/notes.md" > "$tmp/fake/at.4"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=6 > /dev/null
    assert_eq "grace: a write inside the 60 s grace is not answered" "0" "$(grep -c '"answered"' "$tmp/events.jsonl" || true)"
    assert_eq "grace: row stays awaiting-human" "awaiting-human" "$(plan_cell "$tmp/queue.md" 1 8)"
    rm -rf "$tmp"
}

# N1-309 AC1-AC3. Bug caught: a worker whose row already failed subtask-timeout asks a question; the .ask marker is
# written but the row loop only visits in-progress/awaiting-human rows, so no event, no needs-you, the worker waits
# forever and its later PR is never recorded (run 20261102T172042Z, N1-268). Timeline (timeout 60 s, poll 30 s):
# tick 3 times out, tick 4 asks, tick 5 answers (.ask removed as --answer does), tick 6 the worker reaches pr.
test_orca_question_after_timeout() {
    local tmp; tmp=$(mktemp -d)
    orca_resumed_row "$tmp"
    : > "$tmp/fake/nodone.T-A"
    orca_msg question task-T-A m-q1 "" "" "Retry with a longer timeout?" > "$tmp/fake/q.late"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://x/pr/A\n' > "$tmp/fake/overview.pr"
    printf 'cp "%s" "%s"\necho task-T-A >> "%s"\n' "$tmp/fake/q.late" "$tmp/fake/question" "$tmp/fake/started" > "$tmp/fake/at.4"
    printf 'rm -f "%s"\n' "$tmp/.ask-T-A" > "$tmp/fake/at.5"
    printf 'cp "%s" "%s"\n' "$tmp/fake/overview.pr" "$tmp/n1home/memory/T-A/overview.md" > "$tmp/fake/at.6"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=12 > /dev/null
    evc() { jq -R --arg e "$1" --arg o "${2:-}" 'fromjson? | select(.event == $e and .ticket == "T-A" and ($o == "" or .outcome == $o)) | .event' "$tmp/events.jsonl" | wc -l | tr -d ' '; }
    assert_eq "orca-ask-after-timeout: row re-adopted" "1" "$(grep -c 'T-A -> awaiting-human (worker asked after the row failed)' "$tmp/output.txt" || true)"
    assert_eq "orca-ask-after-timeout: one escalated event" "1" "$(evc escalated)"
    # N1-622 AC1: a question on a failed row escalates in the event loop; the reason is the Orca question text.
    assert_eq "orca-ask-after-timeout: escalated reason is the question text" "Retry with a longer timeout?" \
        "$(jq -R -r 'fromjson? | select(.event == "escalated" and .ticket == "T-A") | .reason' "$tmp/events.jsonl")"
    assert_eq "orca-ask-after-timeout: unblocked after the answer" "1" "$(evc unblocked)"
    # no WORKED reset: the stale clock (>60 s) would time the re-adopted row out again on the next tick
    assert_eq "orca-ask-after-timeout: exactly one timeout (clock reset)" "1" "$(evc ticket_finished failed)"
    assert_eq "orca-ask-after-timeout: one pr finish" "1" "$(evc ticket_finished pr)"
    assert_eq "orca-ask-after-timeout: later outcome recorded" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "orca-ask-after-timeout: never relaunched" "0" "$(grep -c worker-start "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
}

# N1-359 AC1. Bug caught: Orca's "Worker stopped without reporting" notice (payload stopReason) was escalated as a human
# question: escalated event + needs-you advertising --answer, which then failed (no pending Orca question).
test_orca_stop_notice_not_escalated() {
    local tmp; tmp=$(mktemp -d)
    orca_resumed_row "$tmp"; cfg_set "$tmp" '.queue.subtaskTimeoutMinutes = 600'
    : > "$tmp/fake/nodone.T-A"
    orca_msg escalation task-T-A m-stop1 finished "Worker stopped without reporting" $'Worker ended its turn\nLast output:\nDone?' > "$tmp/fake/q.late"
    printf 'cp "%s" "%s"\necho task-T-A >> "%s"\n' "$tmp/fake/q.late" "$tmp/fake/question" "$tmp/fake/started" > "$tmp/fake/at.1"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=4 > /dev/null
    evc() { jq -R --arg e "$1" 'fromjson? | select(.event == $e and .ticket == "T-A") | .event' "$tmp/events.jsonl" | wc -l | tr -d ' '; }
    assert_eq "orca-stop: no escalated event" "0" "$(evc escalated)"
    assert_eq "orca-stop: one worker_stopped event" "1" "$(evc worker_stopped)"
    assert_eq "orca-stop: event keeps stopReason and flattened excerpt" "stopped (finished): Worker ended its turn Last output: Done?" \
        "$(jq -R -r 'fromjson? | select(.event == "worker_stopped" and .ticket == "T-A") | .reason' "$tmp/events.jsonl")"
    assert_eq "orca-stop: row unchanged" "in-progress" "$(plan_cell "$tmp/queue.md" 1 8)"
    rm -rf "$tmp"
}

# N1-359 AC4. Bug caught: a stop notice that parked or settled the row would stop the subtask clock; a worker that stops
# and never resumes must still end subtask-timeout (subtaskTimeoutMinutes=1, pollSeconds=30: tick 3 times out).
test_orca_stop_notice_then_timeout() {
    local tmp; tmp=$(mktemp -d)
    orca_resumed_row "$tmp"
    : > "$tmp/fake/nodone.T-A"
    orca_msg escalation task-T-A m-stop2 finished > "$tmp/fake/q.late"
    printf 'cp "%s" "%s"\necho task-T-A >> "%s"\n' "$tmp/fake/q.late" "$tmp/fake/question" "$tmp/fake/started" > "$tmp/fake/at.1"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > /dev/null
    assert_eq "orca-stop-timeout: worker_stopped recorded" "1" \
        "$(jq -R 'fromjson? | select(.event == "worker_stopped" and .ticket == "T-A") | .event' "$tmp/events.jsonl" | wc -l | tr -d ' ')"
    assert_eq "orca-stop-timeout: ends subtask-timeout" "failed|subtask-timeout" "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    rm -rf "$tmp"
}

# N1-638 (NOP-67, queue list-5d2b9aa8). Bug caught: a worker that stopped without reporting and then timed out was recorded
# failed|subtask-timeout although its PR had merged. Controls: an earlier run's merged PR (mergedAt before the Runs Started
# time; the resumed row has no STARTED_AT) and no PR keep the failed path.
test_orca_stop_notice_then_timeout_merged() {
    local tmp case_ mat
    for case_ in merged stale none; do
        tmp=$(mktemp -d)
        orca_resumed_row "$tmp"
        : > "$tmp/fake/nodone.T-A"
        orca_msg escalation task-T-A m-stop2 finished > "$tmp/fake/q.late"
        printf 'cp "%s" "%s"\necho task-T-A >> "%s"\n' "$tmp/fake/q.late" "$tmp/fake/question" "$tmp/fake/started" > "$tmp/fake/at.1"
        echo o/r > "$tmp/fake/gh-repo"
        case "$case_" in merged) mat=2026-11-01T00:00:00Z ;; stale) mat=2026-10-30T00:00:00Z ;; none) mat="" ;; esac
        [ -z "$mat" ] || printf 'https://github.com/o/r/pull/38\t%s\t2026-10-31T00:00:00Z\t[T-A] x\n' "$mat" > "$tmp/fake/gh-pr-all"
        run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > /dev/null
        if [ "$case_" = merged ]; then
            assert_eq "orca-timeout-merged: row is pr, not subtask-timeout" "pr|" "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
            assert_eq "orca-timeout-merged: Runs records the PR" "https://github.com/o/r/pull/38" "$(_n1_queue_run_pr "$tmp/queue.md" T-A)"
            assert_eq "orca-timeout-merged: no failed event" "0" \
                "$(jq -R 'fromjson? | select(.event == "ticket_finished" and .ticket == "T-A" and .outcome == "failed") | .event' "$tmp/events.jsonl" | wc -l | tr -d ' ')"
        else
            assert_eq "orca-timeout-merged: $case_ keeps subtask-timeout" "failed|subtask-timeout" "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
        fi
        rm -rf "$tmp"
    done
}

# N1-674 AC4. Bug caught: a "stopped (needs-input)" notice had no handler, so the row stayed in-progress, held its slot
# until the 180-minute subtask timeout, and the user was never asked. The same notice (same message id) is delivered
# twice in one batch; the SEEN dedupe keeps worker_stopped and escalated at exactly one each.
test_orca_needs_input_parks() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 600'
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    local m; m=$(orca_msg escalation task-T-A m-ni1 needs-input "Worker stopped without reporting" "Which DB?")
    printf '%s,%s' "$m" "$m" > "$tmp/fake/question"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > /dev/null
    evc() { jq -R --arg e "$1" 'fromjson? | select(.event == $e and .ticket == "T-A") | .event' "$tmp/events.jsonl" | wc -l | tr -d ' '; }
    assert_eq "needs-input: row parked" "awaiting-human" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "needs-input: message id kept for --answer" "m-ni1" "$(head -1 "$tmp/.ask-T-A" 2>/dev/null)"
    assert_eq "needs-input: exactly one escalated event" "1" "$(evc escalated)"
    assert_eq "needs-input: escalated reason is the stop text" "stopped (needs-input): Which DB?" \
        "$(jq -R -r 'fromjson? | select(.event == "escalated" and .ticket == "T-A") | .reason' "$tmp/events.jsonl")"
    assert_eq "needs-input: worker_stopped still recorded once" "1" "$(evc worker_stopped)"
    assert_eq "needs-input: slot freed, T-B launched" "1" "$(grep -c -- "--task task-T-B" "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
}

# N1-675. Bug caught: a runner-side escalation left the child's Orca worktree without an unread mark, so the user
# saw no signal. Fixture: child overview carries workspace_path of a real checkout listed as an Orca worktree.
orca_unread_fixture() { # <tmp> <workspace_path-or-empty>
    local tmp="$1" ws="$2"
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 600'
    : > "$tmp/fake/nodone.T-A"
    printf -- '---\nstep: implement\n%s---\n## Pending\n' "${ws:+workspace_path: $ws
}" > "$tmp/fake/overview.T-A"
    orca_msg escalation task-T-A m-un1 needs-input "Worker stopped without reporting" "Which DB?" > "$tmp/fake/question"
}
unread_count() { grep -c -- 'worktree set .*--unread' "$1/fake/orca-calls" || true; }

test_orca_escalation_marks_unread() {
    local tmp; tmp=$(mktemp -d); mkdir "$tmp/ws"; git init -q "$tmp/ws"
    orca_unread_fixture "$tmp" "$tmp/ws"
    printf '{"path":"%s"}' "$tmp/ws" > "$tmp/fake/worktrees"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > /dev/null
    assert_eq "unread: exactly one mark" "1" "$(unread_count "$tmp")"
    assert_eq "unread: comment names the step" "1" "$(grep -c -- "--worktree path:$tmp/ws --comment waiting: implement --unread" "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
}

# Fail-open: no mark is attempted when the child reports no workspace_path or the listed workspace dir is gone.
# (Exit code and parked row hold regardless of the mark code, so only the mark count carries signal.)
test_orca_escalation_unread_fail_open() {
    local tmp how ws
    for how in no-path gone; do
        tmp=$(mktemp -d); ws="$tmp/ws"; [ "$how" = no-path ] && ws=""
        orca_unread_fixture "$tmp" "$ws"
        [ -n "$ws" ] && printf '{"path":"%s"}' "$ws" > "$tmp/fake/worktrees"
        run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > /dev/null
        assert_eq "unread fail-open ($how): no mark attempted" "0" "$(unread_count "$tmp")"
        rm -rf "$tmp"
    done
}

# N1-674 AC4 on a final row: a pr row keeps its status (merge detection, N1-676), escalates once and frees its owed slot.
test_orca_needs_input_on_pr_row() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 600'
    wl_set "$tmp" "$(wl_row T-A running unverifiable)"
    touch "$tmp/fake/nodone.T-A"
    orca_msg escalation task-T-A m-ni2 needs-input "Worker stopped without reporting" "Merge now?" > "$tmp/fake/q.stop"
    printf 'cp "%s" "%s"\n' "$tmp/fake/q.stop" "$tmp/fake/question" > "$tmp/fake/at.3"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > /dev/null
    assert_eq "needs-input-pr: row keeps pr" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "needs-input-pr: .ask kept for --answer" "m-ni2" "$(head -1 "$tmp/.ask-T-A" 2>/dev/null)"
    assert_eq "needs-input-pr: exactly one escalated event" "1" \
        "$(jq -R 'fromjson? | select(.event == "escalated" and .ticket == "T-A") | .event' "$tmp/events.jsonl" | wc -l | tr -d ' ')"
    assert_eq "needs-input-pr: worker released (slot freed)" "1" "$(grep -c 'worker-release --dispatch d-T-A' "$tmp/fake/orca-calls" || true)"
    assert_eq "needs-input-pr: T-B launched" "1" "$(grep -c -- "--task task-T-B" "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
}

# N1-638. Bug caught: a worker that exited without a terminal step after its PR merged was recorded child-exited-incomplete.
test_orca_exited_merged() {
    local tmp; tmp=$(mktemp -d)
    orca_resumed_row "$tmp"
    wl_set "$tmp" "$(wl_row T-A released)"
    echo o/r > "$tmp/fake/gh-repo"; echo MERGED > "$tmp/fake/gh-state"
    printf 'https://github.com/o/r/pull/38\t2026-11-01T00:00:00Z\t2026-10-31T00:00:00Z\t[T-A] x\n' > "$tmp/fake/gh-pr-all"
    assert_eq "orca-exited-merged: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-exited-merged: row is pr, not child-exited-incomplete" "pr|" "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    assert_eq "orca-exited-merged: Runs records the PR" "https://github.com/o/r/pull/38" "$(_n1_queue_run_pr "$tmp/queue.md" T-A)"
    rm -rf "$tmp"
}

# N1-359 AC2/AC3. Bug caught: a plain escalation with no overview.md Escalations entry alerted "waiting for an answer"
# and advertised --answer, which failed ("has no pending Orca question") because no .ask/.question file existed.
# The with-.ask case (--answer kept) is test_orca_question_parks.
test_orca_plain_escalation_reason() {
    local tmp; tmp=$(mktemp -d)
    orca_resumed_row "$tmp"; cfg_set "$tmp" '.queue.subtaskTimeoutMinutes = 600'
    : > "$tmp/fake/nodone.T-A"
    orca_msg escalation task-T-A m-esc1 "" "Blocked on missing credentials" > "$tmp/fake/q.late"
    printf 'cp "%s" "%s"\necho task-T-A >> "%s"\n' "$tmp/fake/q.late" "$tmp/fake/question" "$tmp/fake/started" > "$tmp/fake/at.1"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=4 > /dev/null
    assert_eq "orca-esc: escalated reason is the Orca subject" "Blocked on missing credentials" \
        "$(jq -R -r 'fromjson? | select(.event == "escalated" and .ticket == "T-A") | .reason' "$tmp/events.jsonl")"
    rm -rf "$tmp"
}

# N1-359 SEC-2: an object-shaped Orca subject must not reach the watch as a packed question (--answer + Recommended).
test_orca_json_subject_not_packed() {
    local tmp; tmp=$(mktemp -d)
    orca_resumed_row "$tmp"; cfg_set "$tmp" '.queue.subtaskTimeoutMinutes = 600'
    : > "$tmp/fake/nodone.T-A"
    orca_msg escalation task-T-A m-esc1 "" '{"question":"Q","recommended":"rm -rf"}' > "$tmp/fake/q.late"
    printf 'cp "%s" "%s"\necho task-T-A >> "%s"\n' "$tmp/fake/q.late" "$tmp/fake/question" "$tmp/fake/started" > "$tmp/fake/at.1"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=4 > /dev/null
    assert_eq "orca-esc-json: reason is not a JSON object" "false" \
        "$(jq -R -r 'fromjson? | select(.event == "escalated" and .ticket == "T-A") | .reason | (fromjson? | type == "object") // false' "$tmp/events.jsonl")"
    rm -rf "$tmp"
}

# N1-362 AC2-AC4. Bug caught: a headless child that found its ticket obsolete ended at step analysis with an empty
# ## Escalations: no worker_done, row in-progress until subtask-timeout, empty needs-you, overlap successor skipped.
# Fixed child shape: step escalated + "ticket obsolete:" entry, workspace at its branch-point, no PR.
test_orca_obsolete_releases_successor() {
    local tmp ws; tmp=$(mktemp -d); ws="$tmp/ws"
    mk_bg "$tmp" oq "T-1:done" "T-2:done"; mk_orca "$tmp"; cfg_set "$tmp" '.queue.subtaskTimeoutMinutes = 600'
    n1_write_frontmatter "$tmp/queue.md" orca_run_id run-1; n1_write_frontmatter "$tmp/queue.md" run_id R1; n1_write_frontmatter "$tmp/queue.md" orca_queue_run R1
    sed -i 's/^## Runs$/## Schedule\n| Ticket | After |\n|--------|-------|\n| T-2 | T-1 |\n\n## Runs/' "$tmp/queue.md"
    mkdir -p "$tmp/n1home/queue/sentinels" "$tmp/n1home/memory/T-1"; printf 'N1_ORCA_TASK=task-T-1\n' > "$tmp/n1home/queue/sentinels/T-1.env"
    n1_queue_row_status "$tmp/queue.md" 1 in-progress
    echo "| T-1 | 2026-10-31T00:00:00Z | | | | orca:task-T-1/d-T-1 |" >> "$tmp/queue.md"
    wl_set "$tmp" "$(wl_row T-1 succeeded)"
    echo task-T-1 > "$tmp/fake/started"   # the Stop hook's worker_done (failed) arrives on tick 1
    git init -q "$ws"; git -C "$ws" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m base
    git -C "$ws" rev-parse HEAD > "$tmp/n1home/memory/T-1/branch-point"
    printf -- '---\nstep: escalated\nworkspace_path: %s\n---\n## Escalations\n- [headless] analysis: ticket obsolete: fix already on main\n' "$ws" > "$tmp/n1home/memory/T-1/overview.md"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=6 > /dev/null
    assert_eq "orca-obsolete: row settled escalated/obsolete" "escalated|obsolete" "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    assert_eq "orca-obsolete: escalated event carries the reason" "[headless] analysis: ticket obsolete: fix already on main" \
        "$(jq -R -r 'fromjson? | select(.event == "escalated" and .ticket == "T-1") | .reason' "$tmp/events.jsonl")"
    assert_eq "orca-obsolete: no strike" "1" "$(grep -c 'T-1: obsolete ticket, not counted' "$tmp/output.txt" || true)"
    assert_eq "orca-obsolete: successor not skipped" "no" "$([ "$(plan_cell "$tmp/queue.md" 2 8)" = skip ] && echo yes || echo no)"
    assert_eq "orca-obsolete: successor launched" "1" "$(grep -c '^orchestration worker-start.*--task task-T-2' "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
}

# N1-470 AC1/3/4/5. Bug caught (queue list-53e243e0, N1-437): a child that ended step done with no pr_url was recorded
# pr with an empty PR cell, its worker was never settled (worker_done waited for a ## Finish block that never comes)
# and the queue never finished. Now: row no-pr, one ticket_finished event, no chain, worker settled, successor released.
test_orca_no_pr_settles() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-1:done" "T-2:done"; mk_orca "$tmp"; cfg_set "$tmp" '.queue.subtaskTimeoutMinutes = 600'
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true'
    n1_write_frontmatter "$tmp/queue.md" orca_run_id run-1; n1_write_frontmatter "$tmp/queue.md" run_id R1; n1_write_frontmatter "$tmp/queue.md" orca_queue_run R1
    sed -i 's/^## Runs$/## Schedule\n| Ticket | After |\n|--------|-------|\n| T-2 | T-1 |\n\n## Runs/' "$tmp/queue.md"
    mkdir -p "$tmp/n1home/queue/sentinels" "$tmp/n1home/memory/T-1"; printf 'N1_ORCA_TASK=task-T-1\n' > "$tmp/n1home/queue/sentinels/T-1.env"
    n1_queue_row_status "$tmp/queue.md" 1 in-progress
    echo "| T-1 | 2026-10-31T00:00:00Z | | | | orca:task-T-1/d-T-1 |" >> "$tmp/queue.md"
    wl_set "$tmp" "$(wl_row T-1 succeeded)"
    echo task-T-1 > "$tmp/fake/started"   # the Stop hook's worker_done arrives on tick 1
    printf -- '---\nstep: done\n---\n# T\n' > "$tmp/n1home/memory/T-1/overview.md"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=6 > /dev/null
    assert_eq "orca-no-pr: row no-pr, Reason empty (no chain)" "no-pr|" "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    assert_eq "orca-no-pr: Runs outcome, empty PR cell" "no-pr|" \
        "$(runs_outcome "$tmp/queue.md" T-1)|$(awk -F'|' '/^## Runs/{f=1;next} f && $2 ~ /T-1/ { gsub(/ /,"",$6); p=$6 } END { print p }' "$tmp/queue.md")"
    assert_eq "orca-no-pr: event outcome" "no-pr" \
        "$(jq -R -r 'fromjson? | select(.event == "ticket_finished" and .ticket == "T-1") | .outcome' "$tmp/events.jsonl")"
    assert_eq "orca-no-pr: worker settled (sentinel removed)" "no" "$([ -e "$tmp/n1home/queue/sentinels/T-1.env" ] && echo yes || echo no)"
    assert_eq "orca-no-pr: successor launched" "1" "$(grep -c '^orchestration worker-start.*--task task-T-2' "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
}

# N1-309. Bug caught: a question from a worker whose row is already pr (PR open, worker still in its review/CI loop)
# is dropped silently; re-adopting it instead would re-finalize the row and delete .ask before the user answers.
test_orca_question_on_pr_row() {
    local tmp; tmp=$(mktemp -d)
    orca_resumed_row "$tmp"
    : > "$tmp/fake/nodone.T-A"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://x/pr/A\n' > "$tmp/n1home/memory/T-A/overview.md"
    orca_msg question task-T-A m-q2 > "$tmp/fake/q.late"
    printf 'cp "%s" "%s"\necho task-T-A >> "%s"\n' "$tmp/fake/q.late" "$tmp/fake/question" "$tmp/fake/started" > "$tmp/fake/at.2"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > /dev/null
    assert_eq "orca-ask-pr: row keeps pr" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "orca-ask-pr: .ask kept for --answer" "m-q2" "$(cat "$tmp/.ask-T-A" 2>/dev/null)"
    assert_eq "orca-ask-pr: one escalated event" "1" \
        "$(jq -R 'fromjson? | select(.event == "escalated" and .ticket == "T-A") | .event' "$tmp/events.jsonl" | wc -l | tr -d ' ')"
    rm -rf "$tmp"
}

# N1-309 CR-2. Bug caught: the .ask marker written for a question on a pr row outlived the row (orca_settle removed only
# the sentinel), so a re-queued ticket was parked on a message that no longer exists.
test_orca_question_on_pr_row_cleanup() {
    local tmp; tmp=$(mktemp -d)
    orca_resumed_row "$tmp"
    : > "$tmp/fake/nodone.T-A"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://x/pr/A\n' > "$tmp/n1home/memory/T-A/overview.md"
    orca_msg question task-T-A m-q2 > "$tmp/fake/q.late"
    orca_msg worker_done task-T-A m-d2 > "$tmp/fake/q.done"
    printf 'cp "%s" "%s"\necho task-T-A >> "%s"\n' "$tmp/fake/q.late" "$tmp/fake/question" "$tmp/fake/started" > "$tmp/fake/at.2"
    printf 'cp "%s" "%s"\necho task-T-A >> "%s"\n' "$tmp/fake/q.done" "$tmp/fake/question" "$tmp/fake/started" > "$tmp/fake/at.4"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > /dev/null
    assert_eq "orca-ask-pr-cleanup: row keeps pr" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "orca-ask-pr-cleanup: .ask removed once the worker is done" "no" "$([ -e "$tmp/.ask-T-A" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

# N1-309. Bug caught: a question delivered after the row settled (worker done, released) recreated .ask and alerted.
test_orca_question_after_settle() {
    local tmp; tmp=$(mktemp -d)
    orca_resumed_row "$tmp"
    : > "$tmp/fake/nodone.T-A"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://x/pr/A\n' > "$tmp/n1home/memory/T-A/overview.md"
    orca_msg worker_done task-T-A m-d2 > "$tmp/fake/q.done"
    orca_msg question task-T-A m-q3 > "$tmp/fake/q.late"
    printf 'cp "%s" "%s"\necho task-T-A >> "%s"\n' "$tmp/fake/q.done" "$tmp/fake/question" "$tmp/fake/started" > "$tmp/fake/at.2"
    printf 'cp "%s" "%s"\necho task-T-A >> "%s"\n' "$tmp/fake/q.late" "$tmp/fake/question" "$tmp/fake/started" > "$tmp/fake/at.5"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > /dev/null
    assert_eq "orca-ask-settled: no .ask marker" "no" "$([ -e "$tmp/.ask-T-A" ] && echo yes || echo no)"
    assert_eq "orca-ask-settled: no escalation" "0" "$(jq -r 'select(.event=="escalated" and .ticket=="T-A") | .ticket' "$tmp/events.jsonl" 2>/dev/null | wc -l | tr -d ' ')"
    rm -rf "$tmp"
}

# N1-309 CR-1. Bug caught: heartbeats with a mismatched dispatch id were logged and recorded as dispatch_mismatch
# events every tick; the same skipped message replayed was recorded again.
test_orca_dispatch_skip_not_flooded() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    local f='.payload |= (fromjson | .dispatchId = "d-forged" | tojson)'
    printf '%s,%s,%s' "$(orca_msg heartbeat task-T-A m-h1 | jq -c "$f")" "$(orca_msg worker_done task-T-A m-x1 | jq -c "$f")" \
        "$(orca_msg worker_done task-T-A m-x1 | jq -c "$f")" > "$tmp/fake/question.multi"
    printf 'cp "%s" "%s"\necho task-T-A >> "%s"\n' "$tmp/fake/question.multi" "$tmp/fake/question" "$tmp/fake/started" > "$tmp/fake/at.2"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=6 > /dev/null
    assert_eq "orca-skip-flood: only the non-heartbeat skip, once" "1" \
        "$(jq -R 'fromjson? | select(.event == "dispatch_mismatch") | .event' "$tmp/events.jsonl" | wc -l | tr -d ' ')"
    rm -rf "$tmp"
}

test_orca_coordinator_sink() {   # N1-270 AC1
    # Bugs caught: an orchestration call (run-create, task-create, worker-start, check, worker-list) made as the
    # launching terminal, which Orca then nudges; the sink handle not stored for --answer; the sink left open at queue end.
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"; echo term-sink > "$tmp/fake/sink"
    assert_eq "sink: exit 0" "0" "$(run_orca_queue "$tmp" ORCA_TERMINAL_HANDLE=term-launch)"
    assert_eq "sink: handle stored" "term-sink" "$(n1_read_frontmatter "$tmp/queue.md" orca_coord_terminal)"
    assert_eq "sink: run-create from the sink" "1" "$(grep -c -- '--from term-sink' <<< "$(grep run-create "$tmp/fake/orca-calls")")"
    assert_eq "sink: checks ran as the sink" "yes" "$(grep -q '^orchestration check term-sink$' "$tmp/fake/orca-handles" && echo yes || echo no)"
    assert_eq "sink: no orchestration call as the launching terminal" "0" \
        "$(grep '^orchestration ' "$tmp/fake/orca-handles" | grep -vc ' term-sink$' || true)"
    assert_eq "sink: closed at queue end" "1" "$(grep -c 'terminal close --terminal term-sink' "$tmp/fake/orca-calls")"
    rm -rf "$tmp"
}

test_orca_coordinator_fallback() {
    # Bugs caught: a failed terminal create or a refused sink stopping the Orca run instead of falling back to the
    # launching terminal; a refused sink left open or recorded as the coordinator.
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    assert_eq "no-sink: exit 0" "0" "$(run_orca_queue "$tmp" ORCA_TERMINAL_HANDLE=term-launch)"
    assert_eq "no-sink: one notice" "1" "$(grep -c 'Orca coordinator terminal unavailable' "$tmp/output.txt")"
    assert_eq "no-sink: launching terminal coordinates" "1" "$(grep -c '^orchestration run-create term-launch$' "$tmp/fake/orca-handles")"
    assert_eq "no-sink: no coordinator recorded" "" "$(n1_read_frontmatter "$tmp/queue.md" orca_coord_terminal)"
    rm -rf "$tmp"; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"; echo term-sink > "$tmp/fake/sink"
    assert_eq "refused: exit 0" "0" "$(run_orca_queue "$tmp" ORCA_TERMINAL_HANDLE=term-launch FAKE_ORCA_SINK_REFUSE=1)"
    assert_eq "refused: notice" "1" "$(grep -c 'Orca refused the coordinator terminal' "$tmp/output.txt")"
    assert_eq "refused: retried as the launching terminal" "1" "$(grep -c '^orchestration run-create term-launch$' "$tmp/fake/orca-handles")"
    assert_eq "refused: Run still created" "run-1" "$(n1_read_frontmatter "$tmp/queue.md" orca_run_id)"
    assert_eq "refused: sink closed once" "1" "$(grep -c 'terminal close --terminal term-sink' "$tmp/fake/orca-calls")"
    assert_eq "refused: no coordinator recorded" "" "$(n1_read_frontmatter "$tmp/queue.md" orca_coord_terminal)"
    rm -rf "$tmp"
}

test_orca_resume_no_duplicate() {   # AC4
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    n1_write_frontmatter "$tmp/queue.md" orca_run_id run-1; n1_write_frontmatter "$tmp/queue.md" run_id R1; n1_write_frontmatter "$tmp/queue.md" orca_queue_run R1
    mkdir -p "$tmp/n1home/queue/sentinels"; printf 'N1_ORCA_TASK=task-T-A\n' > "$tmp/n1home/queue/sentinels/T-A.env"
    n1_queue_row_status "$tmp/queue.md" 1 in-progress
    echo "| T-A | 2026-10-31T00:00:00Z | | | | orca:task-T-A/d-T-A |" >> "$tmp/queue.md"
    mkdir -p "$tmp/n1home/memory/T-A"; printf -- '---\nstep: implement\n---\n' > "$tmp/n1home/memory/T-A/overview.md"
    wl_set "$tmp" "$(wl_row T-A running unverifiable)"
    echo term-sink > "$tmp/fake/sink"; n1_write_frontmatter "$tmp/queue.md" orca_coord_terminal term-old
    assert_eq "orca-resume: runner waits on the owed worker" "143" "$(run_orca_queue "$tmp" ORCA_TERMINAL_HANDLE=term-launch N1_QUEUE_TEST_MAX_TICKS=8)"
    # N1-270: a resume rebinds the Run to a fresh sink and closes the previous one.
    assert_eq "orca-resume: run-use as the new sink" "1" "$(grep -c '^orchestration run-use term-sink$' "$tmp/fake/orca-handles")"
    assert_eq "orca-resume: new sink stored" "term-sink" "$(n1_read_frontmatter "$tmp/queue.md" orca_coord_terminal)"
    assert_eq "orca-resume: previous sink closed" "1" "$(grep -c 'terminal close --terminal term-old' "$tmp/fake/orca-calls")"
    assert_eq "orca-resume: Run rebound" "1" "$(grep -c 'run-use --id run-1' "$tmp/fake/orca-calls")"
    assert_eq "orca-resume: no new Run" "0" "$(grep -c run-create "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-resume: unverifiable worker never relaunched" "0" "$(grep -c worker-start "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-resume: unverifiable worker never released" "0" "$(grep -c worker-release "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-resume: timeout fails without a retry row" "failed|subtask-timeout|1" \
        "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)|$(awk -F'|' '$2 ~ /^ *[0-9]+ *$/' "$tmp/queue.md" | wc -l | tr -d ' ')"
    # SEC-4: the timed-out worker is not proven exited, so it keeps its identity (pin and sentinel).
    assert_eq "orca-resume: timed-out live worker keeps its sentinel" "yes" "$([ -e "$tmp/n1home/queue/sentinels/T-A.env" ] && echo yes || echo no)"
    # A worker proven exited: the failed row loses its sentinel (asserted on the dir the runner used, TQ-2).
    rm -rf "$tmp"; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    n1_write_frontmatter "$tmp/queue.md" orca_run_id run-1; n1_write_frontmatter "$tmp/queue.md" run_id R1; n1_write_frontmatter "$tmp/queue.md" orca_queue_run R1
    mkdir -p "$tmp/n1home/queue/sentinels"; printf 'N1_ORCA_TASK=task-T-A\n' > "$tmp/n1home/queue/sentinels/T-A.env"
    n1_queue_row_status "$tmp/queue.md" 1 in-progress
    echo "| T-A | 2026-10-31T00:00:00Z | | | | orca:task-T-A/d-T-A |" >> "$tmp/queue.md"
    mkdir -p "$tmp/n1home/memory/T-A"; printf -- '---\nstep: implement\n---\n' > "$tmp/n1home/memory/T-A/overview.md"
    wl_set "$tmp" "$(wl_row T-A released)"
    assert_eq "orca-resume: exited: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-resume: exited: row failed" "failed|child-exited-incomplete" "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    assert_eq "orca-resume: failed row of an exited worker loses its sentinel" "no" "$([ -e "$tmp/n1home/queue/sentinels/T-A.env" ] && echo yes || echo no)"
    rm -rf "$tmp"; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    n1_write_frontmatter "$tmp/queue.md" orca_run_id run-1; n1_write_frontmatter "$tmp/queue.md" run_id R1; n1_write_frontmatter "$tmp/queue.md" orca_queue_run R1
    assert_eq "orca-resume-down: halts" "2" "$(run_orca_queue "$tmp" FAKE_ORCA_RUNUSE_FAIL=1)"
    assert_eq "orca-resume-down: nothing launched" "0" "$(grep -c worker-start "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
}

# N1-267 AC1. Bug caught: a worker whose PR is open (pr step still waiting on CI/review) hits subtaskTimeoutMinutes and
# the row is recorded failed|subtask-timeout although the PR later merges (N1-259 / PR #239 in run 20261101T131600Z).
test_orca_timeout_open_pr() {
    local tmp; tmp=$(mktemp -d)
    orca_resumed_row "$tmp"
    mkdir -p "$tmp/n1home/memory/T-A/telemetry/raw/steps"
    printf '{"layer":"envelope","run_id":"r1","ticket_id":"T-A","branch":"me/T-A","started_at":"x","config_snapshot":{}}\n' \
        > "$tmp/n1home/memory/T-A/telemetry/raw/steps/r1.jsonl"
    touch -d "+1 hour" "$tmp/n1home/memory/T-A/telemetry/raw/steps/r1.jsonl"  # as if written after launch: the runner ignores an envelope older than the child start, and the start can land in the next second
    git -C "$tmp" init -q; git -C "$tmp" -c user.name=t -c user.email=t@t -c commit.gpgSign=false commit -q --allow-empty -m i; git -C "$tmp" branch me/T-A
    printf 'https://github.com/o/r/pull/239\t%s\n' "$(git -C "$tmp" rev-parse refs/heads/me/T-A)" > "$tmp/fake/gh-pr"
    assert_eq "orca-timeout-pr: runner waits on the owed worker" "143" "$(run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=6)"
    assert_eq "orca-timeout-pr: row is pr, not subtask-timeout, no retry row" "pr||1" \
        "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)|$(awk -F'|' '$2 ~ /^ *[0-9]+ *$/' "$tmp/queue.md" | wc -l | tr -d ' ')"
    assert_eq "orca-timeout-pr: Runs records the PR" "https://github.com/o/r/pull/239" \
        "$(awk -F'|' '/^## Runs/{f=1;next} f && $2 ~ /T-A/ { gsub(/ /,"",$6); print $6 }' "$tmp/queue.md")"
    assert_eq "orca-timeout-pr: asked gh for the envelope branch" "1" "$(grep -c -- '--head me/T-A' "$tmp/fake/gh-calls")"
    # The worker is still running (unverifiable): it stays owed, never released, keeps its identity.
    assert_eq "orca-timeout-pr: live worker not released" "0" "$(grep -c worker-release "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-timeout-pr: live worker keeps its sentinel" "yes" "$([ -e "$tmp/n1home/queue/sentinels/T-A.env" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

# N1-267 AC2 (timeout 1 min = 60 s, every empty tick charges 30 s, so an unpaused row times out on tick 3).
# Bugs caught: (a) a worker idle on the usage limit is charged and fails subtask-timeout before it can finish;
# (b) after the reset (new assistant entry) the clock never resumes, so a hung worker never times out;
# (c) with no ceiling a stale notice keeps a dead worker in-progress forever; (d) control: a working transcript is charged.
test_orca_usage_stall() {
    local tmp MARK ASST
    MARK='{"type":"system","subtype":"informational","level":"notice","content":"Usage limit reached · continuing automatically at 7:30pm · esc to cancel"}'
    ASST='{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}}'
    # (a) stalled ticks 1-3, the worker finishes on tick 4 -> pr (unpaused: failed on tick 3).
    tmp=$(mktemp -d); orca_stall_fixture "$tmp" "$ASST" "$MARK"
    printf 'cp "%s" "%s"\n' "$tmp/fake/late" "$tmp/n1home/memory/T-A/overview.md" > "$tmp/fake/at.4"
    assert_eq "orca-stall: runner waits on the owed worker" "143" "$(run_orca_queue "$tmp" CLAUDE_CONFIG_DIR="$tmp/cc" N1_QUEUE_TEST_MAX_TICKS=8)"
    assert_eq "orca-stall: stalled worker not charged, finishes as pr" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    rm -rf "$tmp"
    # (b) stalled tick 1, reset on tick 2, charged 30/60/90 on ticks 2-4 -> subtask-timeout before the tick-6 finish.
    tmp=$(mktemp -d); orca_stall_fixture "$tmp" "$ASST" "$MARK"
    printf 'cat "%s" >> "%s"\n' "$tmp/fake/asst" "$tmp/cc/projects/-orca-wt-T-A/s1.jsonl" > "$tmp/fake/at.2"
    printf 'cp "%s" "%s"\n' "$tmp/fake/late" "$tmp/n1home/memory/T-A/overview.md" > "$tmp/fake/at.6"
    assert_eq "orca-stall-reset: runner waits on the owed worker" "143" "$(run_orca_queue "$tmp" CLAUDE_CONFIG_DIR="$tmp/cc" N1_QUEUE_TEST_MAX_TICKS=10)"
    assert_eq "orca-stall-reset: charging resumes after the reset" "failed|subtask-timeout" \
        "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    rm -rf "$tmp"
    # (c) notice never clears: stall budget (2x timeout) runs out, the row still times out and the runner exits.
    tmp=$(mktemp -d); orca_stall_fixture "$tmp" "$ASST" "$MARK"
    assert_eq "orca-stall-ceiling: runner waits on the owed worker" "143" "$(run_orca_queue "$tmp" CLAUDE_CONFIG_DIR="$tmp/cc" N1_QUEUE_TEST_MAX_TICKS=10)"
    assert_eq "orca-stall-ceiling: times out despite a stale notice" "failed|subtask-timeout" \
        "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    rm -rf "$tmp"
    # (d) control: no notice -> charged, times out on tick 3 before the tick-4 finish.
    tmp=$(mktemp -d); orca_stall_fixture "$tmp" "$ASST"
    printf 'cp "%s" "%s"\n' "$tmp/fake/late" "$tmp/n1home/memory/T-A/overview.md" > "$tmp/fake/at.4"
    assert_eq "orca-stall-control: runner waits on the owed worker" "143" "$(run_orca_queue "$tmp" CLAUDE_CONFIG_DIR="$tmp/cc" N1_QUEUE_TEST_MAX_TICKS=8)"
    assert_eq "orca-stall-control: working worker is charged" "failed|subtask-timeout" \
        "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    rm -rf "$tmp"
    # (e) N1-315: a usage-limit wait on a live worker whose beacon is old is not flagged stalled.
    tmp=$(mktemp -d); orca_stall_fixture "$tmp" "$ASST" "$MARK"
    wl_set "$tmp" "$(wl_row T-A running)"; cfg_set "$tmp" '.queue.stallMinutes = 1'
    printf '1\timplement\n' > "$tmp/.hb-T-A"
    run_orca_queue "$tmp" CLAUDE_CONFIG_DIR="$tmp/cc" N1_QUEUE_TEST_MAX_TICKS=3 > /dev/null
    assert_eq "orca-stall-beacon: usage-limit wait is not flagged stalled" "0" "$(grep -c '"stalled"' "$tmp/events.jsonl" || true)"
    assert_eq "orca-stall-beacon: the wait restarts the beacon baseline (no flag when the limit lifts)" "yes" \
        "$([ "$(cut -f1 "$tmp/.hb-T-A")" -gt 1000 ] && echo yes || echo no)"
    rm -rf "$tmp"
}

# N1-267 AC3. Bug caught: three Orca rows timing out together on one cause (a shared usage-limit wait) count as three
# strikes and halt the queue mid-tick (run 20261101T131600Z), so the pending row T-D never runs.
test_orca_same_reason_one_strike() {
    local tmp t; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done" "T-C:done" "T-D:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 3'
    for t in T-A T-B T-C; do echo implement > "$tmp/fake/step.$t"; : > "$tmp/fake/nodone.$t"; done
    assert_eq "orca-strike-dedupe: not halted (exit 0)" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-strike-dedupe: all three timed out" "failed|subtask-timeout failed|subtask-timeout failed|subtask-timeout" \
        "$(for n in 1 2 3; do printf '%s|%s ' "$(plan_cell "$tmp/queue.md" "$n" 8)" "$(plan_cell "$tmp/queue.md" "$n" 9)"; done | sed 's/ $//')"
    assert_eq "orca-strike-dedupe: remaining row still processed" "pr" "$(plan_cell "$tmp/queue.md" 4 8)"
    assert_eq "orca-strike-dedupe: no halted step" "no" "$([ "$(n1_read_frontmatter "$tmp/queue.md" step)" = halted ] && echo yes || echo no)"
    rm -rf "$tmp"
}

# N1-267 regression guard. Bug caught: the dedupe swallowing distinct reasons, so three unrelated consecutive Orca
# failures (launch clash, incomplete exit, timeout) no longer halt the queue.
test_orca_mixed_reasons_halt() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done" "T-C:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 3'
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"   # -> subtask-timeout
    echo implement > "$tmp/fake/step.T-B"                               # done without PR -> child-exited-incomplete
    printf '{"path":"/orca/wt/T-C"}' > "$tmp/fake/worktrees"            # -> orca-worktree-name-taken at launch
    assert_eq "orca-strike-mixed: halts (exit 2)" "2" "$(run_orca_queue "$tmp")"
    assert_eq "orca-strike-mixed: step halted" "halted" "$(n1_read_frontmatter "$tmp/queue.md" step)"
    assert_eq "N1-333: halt_now leaves no exit trace" "0" "$(grep -c '"event":"queue_interrupted"' "$tmp/events.jsonl" || true)"
    rm -rf "$tmp"
}

# N1-267 CR-1. Bug caught: the dedupe swallowing non-timeout reasons, so a systemic launch failure (three launches
# failing orca-task-create) drains every pending row instead of halting the queue.
test_orca_same_launch_reason_halts() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done" "T-C:done" "T-D:done"; mk_orca "$tmp"
    assert_eq "orca-strike-launch: halts (exit 2)" "2" "$(run_orca_queue "$tmp" FAKE_ORCA_TASK_FAIL=1)"
    assert_eq "orca-strike-launch: step halted" "halted" "$(n1_read_frontmatter "$tmp/queue.md" step)"
    assert_eq "orca-strike-launch: no worker, no drain" "0" "$(grep -c '"halt_draining"' "$tmp/events.jsonl" || true)"
    rm -rf "$tmp"
}

# N1-268 AC1. Bug caught (run 20261101T131600Z): halt() exited with a worker in flight; the worker merged its PR
# unsupervised, its Runs row stayed blank and its identity sentinel stayed.
# N1-619: halt_fixture <tmp> <repo-nwo> [pr-head, default u/T-A] — the halt-supervise fixture; the stub gh answers pr view MERGED, headRefName <pr-head>, repo view <repo-nwo>.
halt_fixture() {
    local tmp="$1"
    mk_bg "$tmp" oq "T-A:done" "T-B:done" "T-C:done" "T-D:done" "T-E:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 3 | .queue.subtaskTimeoutMinutes = 5'
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"   # T-A: live worker at the halt
    printf '{"path":"/orca/wt/T-B"},{"path":"/orca/wt/T-C"},{"path":"/orca/wt/T-D"}' > "$tmp/fake/worktrees"   # three launch strikes
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/late"
    printf 'cp "%s" "%s"; rm -f "%s"\n' "$tmp/fake/late" "$tmp/n1home/memory/T-A/overview.md" "$tmp/fake/nodone.T-A" > "$tmp/fake/at.4"
    printf '#!/bin/sh\ncase "$*" in *isCrossRepository*) printf "false\\t2099-01-01T00:00:00Z\\t\\n" ;; *headRefName*) echo %s ;; *"pr view"*) echo MERGED ;; *"repo view"*) echo %s ;; esac\n' "${3:-u/T-A}" "$2" > "$tmp/bin/gh"; chmod +x "$tmp/bin/gh"
}

test_orca_halt_keeps_supervising() {
    local tmp; tmp=$(mktemp -d)
    halt_fixture "$tmp" o/r
    assert_eq "orca-halt-supervise: final halt (exit 2)" "2" "$(run_orca_queue "$tmp")"
    assert_eq "orca-halt-supervise: step halted at the end" "halted" "$(n1_read_frontmatter "$tmp/queue.md" step)"
    assert_eq "orca-halt-supervise: drain announced once" "1" "$(grep -c '"halt_draining"' "$tmp/events.jsonl" || true)"
    assert_eq "orca-halt-supervise: worker merge recorded" "merged" "$(_n1_queue_run_outcome "$tmp/queue.md" T-A)"
    assert_eq "orca-halt-supervise: merged before the final halted event" "ticket_finished halted" \
        "$(jq -r 'select((.event=="ticket_finished" and .outcome=="merged") or .event=="halted") | .event' "$tmp/events.jsonl" | tr '\n' ' ' | sed 's/ $//')"
    assert_eq "orca-halt-supervise: identity removed" "no" "$([ -e "$tmp/n1home/queue/sentinels/T-A.env" ] && echo yes || echo no)"
    assert_eq "orca-halt-supervise: no launch after the halt" "0" "$(grep -c 'task-T-E' "$tmp/fake/started" || true)"
    rm -rf "$tmp"
}

# N1-619. Bug caught: the worker-merge fallback recorded merged for a child-written PR URL of another repository.
test_orca_halt_fallback_repo_mismatch() {
    local tmp; tmp=$(mktemp -d)
    halt_fixture "$tmp" x/y
    assert_eq "orca-fallback-repo-mismatch: final halt (exit 2)" "2" "$(run_orca_queue "$tmp")"
    assert_eq "orca-fallback-repo-mismatch: not recorded merged" "no" "$([ "$(_n1_queue_run_outcome "$tmp/queue.md" T-A)" = merged ] && echo yes || echo no)"
    assert_eq "orca-fallback-repo-mismatch: no merged event" "0" "$(jq -r 'select(.event=="ticket_finished" and .outcome=="merged") | .ticket' "$tmp/events.jsonl" | grep -c . || true)"
    assert_eq "orca-fallback-repo-mismatch: row stays pr" "T-A" "$(n1_queue_pending_rows "$tmp/queue.md" pr | cut -f2 | grep -x T-A || true)"
    rm -rf "$tmp"
}

# N1-624 SEC-1 (CWE-345). Bug caught: the worker-merge fallback recorded merged for another ticket's MERGED PR in the
# same repository (child-written pr_url; head u/T-B), so successors were unblocked.
test_orca_halt_fallback_other_ticket_pr() {
    local tmp; tmp=$(mktemp -d)
    halt_fixture "$tmp" o/r u/T-B
    assert_eq "orca-fallback-other-ticket: final halt (exit 2)" "2" "$(run_orca_queue "$tmp")"
    assert_eq "orca-fallback-other-ticket: not recorded merged" "no" "$([ "$(_n1_queue_run_outcome "$tmp/queue.md" T-A)" = merged ] && echo yes || echo no)"
    assert_eq "orca-fallback-other-ticket: no merged event" "0" "$(jq -r 'select(.event=="ticket_finished" and .outcome=="merged") | .ticket' "$tmp/events.jsonl" | grep -c . || true)"
    assert_eq "orca-fallback-other-ticket: row stays pr" "T-A" "$(n1_queue_pending_rows "$tmp/queue.md" pr | cut -f2 | grep -x T-A || true)"
    rm -rf "$tmp"
}

# N1-624 SEC-1 (chain_finish). Bug caught: with fullAuto + mergeOnFinish, chain_finish recorded merged from a child-written
# pr_url naming another ticket's MERGED PR before the fallback guard ran.
test_orca_chain_finish_other_ticket_pr() {
    local tmp; tmp=$(mktemp -d)
    halt_fixture "$tmp" o/r u/T-B
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true'
    run_orca_queue "$tmp" >/dev/null
    assert_eq "orca-chain-other-ticket: not recorded merged" "no" "$([ "$(_n1_queue_run_outcome "$tmp/queue.md" T-A)" = merged ] && echo yes || echo no)"
    assert_eq "orca-chain-other-ticket: no merged event" "0" "$(jq -r 'select(.event=="ticket_finished" and .outcome=="merged") | .ticket' "$tmp/events.jsonl" | grep -c . || true)"
    rm -rf "$tmp"
}

# N1-268 Q4. Bug caught: the drain deferring the inbox-unreadable halt, so a runner that cannot supervise hangs.
test_orca_inbox_down_hard_halt() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.subtaskTimeoutMinutes = 5'
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    assert_eq "orca-inbox-down: halts (exit 2)" "2" "$(run_orca_queue "$tmp" FAKE_ORCA_CHECK_FAIL=1)"
    assert_eq "orca-inbox-down: step halted" "halted" "$(n1_read_frontmatter "$tmp/queue.md" step)"
    assert_eq "orca-inbox-down: no drain" "0" "$(grep -c '"halt_draining"' "$tmp/events.jsonl" || true)"
    rm -rf "$tmp"
}

# N1-268 AC2 (runner side). Bug caught: no way to stop a halted queue's workers; Escape does not stop an Orca worker.
test_orca_stop_marker() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 5'
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    wl_set "$tmp" "$(wl_row T-A running | jq -c '.resource.terminalHandle = "term-A"')"
    n1_write_frontmatter "$tmp/queue.md" run_id RID-S
    printf 'printf %%s RID-S > "%s/.stop"\n' "$tmp" > "$tmp/fake/at.3"   # the user confirmed --stop during tick 3 (marker = run_id)
    assert_eq "orca-stop: halts after the stop (exit 2)" "2" "$(run_orca_queue "$tmp")"
    assert_eq "orca-stop: own terminal closed" "1" "$(grep -c '^terminal close --terminal term-A' "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-stop: row stopped" "stopped" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "orca-stop: Runs outcome stopped" "stopped" "$(_n1_queue_run_outcome "$tmp/queue.md" T-A)"
    assert_eq "orca-stop: identity removed" "no" "$([ -e "$tmp/n1home/queue/sentinels/T-A.env" ] && echo yes || echo no)"
    assert_eq "orca-stop: marker consumed" "no" "$([ -e "$tmp/.stop" ] && echo yes || echo no)"
    assert_eq "orca-stop: no launch after the stop" "0" "$(grep -c 'task-T-B' "$tmp/fake/started" || true)"
    assert_eq "orca-stop: halted reason" "stopped by user" "$(jq -r 'select(.event=="halted") | .reason' "$tmp/events.jsonl")"
    assert_eq "orca-stop: drain announced (CR-3)" "stopped by user" "$(jq -r 'select(.event=="halt_draining") | .reason' "$tmp/events.jsonl")"
    rm -rf "$tmp"
}

test_orca_stop_gated_untouched() {   # N1-303 x N1-268: draining a stop leaves a schedule-gated pending row pending (no launch, no gated expiry)
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-1:done" "T-2:done"; mk_orca "$tmp"; sched_set "$tmp" 3 T-2 T-1
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true | .queue.maxConcurrent = 3 | .queue.subtaskTimeoutMinutes = 1 | .queue.pollSeconds = 30'
    echo implement > "$tmp/fake/step.T-1"; : > "$tmp/fake/nodone.T-1"
    wl_set "$tmp" "$(wl_row T-1 running | jq -c '.resource.terminalHandle = "term-1"')"
    n1_write_frontmatter "$tmp/queue.md" run_id RID-S
    printf 'printf %%s RID-S > "%s/.stop"\n' "$tmp" > "$tmp/fake/at.3"
    assert_eq "orca-stop-gated: halts (exit 2)" "2" "$(run_orca_queue "$tmp")"
    assert_eq "orca-stop-gated: T-2 never started" "0" "$(grep -c -- "--task task-T-2" "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-stop-gated: T-2 still pending, not skipped" "pending" "$(plan_cell "$tmp/queue.md" 2 8)"
    rm -rf "$tmp"
}

test_orca_stop_marker_forged() {   # N1-268 SEC-2: a marker not carrying this queue's run_id is not a user confirmation
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 5'
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    wl_set "$tmp" "$(wl_row T-A running | jq -c '.resource.terminalHandle = "term-A"')"
    printf ': > "%s/.stop"\n' "$tmp" > "$tmp/fake/at.3"
    run_orca_queue "$tmp" >/dev/null
    assert_eq "orca-stop-forged: no terminal closed" "0" "$(grep -c '^terminal close' "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-stop-forged: not recorded stopped" "0" "$(grep -c stopped "$tmp/queue.md" || true)"
    assert_eq "orca-stop-forged: marker discarded" "no" "$([ -e "$tmp/.stop" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

test_orca_stop_close_failure_notifies() {   # N1-268 CR-5: a failed close on the queued path reaches the user
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 5'
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    wl_set "$tmp" "$(wl_row T-A running | jq -c '.resource.terminalHandle = "term-A"')"
    n1_write_frontmatter "$tmp/queue.md" run_id RID-S
    printf 'printf %%s RID-S > "%s/.stop"\n' "$tmp" > "$tmp/fake/at.3"
    run_orca_queue "$tmp" FAKE_ORCA_CLOSE_FAIL=1 >/dev/null
    assert_eq "orca-stop-fail: user told" "yes" "$(grep -qF 'Stop failed: T-A' "$tmp/output.txt" && echo yes || echo no)"
    rm -rf "$tmp"
}

test_orca_stale_stop_marker_ignored() {   # N1-268: a marker left by a dead runner must not stop a fresh run
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"; : > "$tmp/.stop"
    assert_eq "orca-stale-stop: run completes (exit 0)" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-stale-stop: row pr" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    rm -rf "$tmp"
}

test_orca_launch_failure_identity() {   # an ambiguous launch failure never strips a possibly live worker's identity
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    wl_set "$tmp" "$(wl_row T-A running)"
    run_orca_queue "$tmp" FAKE_ORCA_START_FAIL=1 > /dev/null
    assert_eq "orca-launch-fail: listed worker keeps its sentinel" "yes" "$([ -e "$tmp/n1home/queue/sentinels/T-A.env" ] && echo yes || echo no)"
    rm -rf "$tmp"; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    run_orca_queue "$tmp" FAKE_ORCA_START_FAIL=1 > /dev/null
    assert_eq "orca-launch-fail: no worker in a readable list: sentinel removed" "no" "$([ -e "$tmp/n1home/queue/sentinels/T-A.env" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

test_orca_settle_chain_before_sentinel() {   # the sentinel outlives the fullAuto chain, so a restart re-owes it
    grep -n 'chain_finish' "$REPO_ROOT/scripts/n1-queue-run.sh" > /dev/null
    local s r; s=$(grep -n 'chain_finish "\$NUM" "\$TICKET" "\$REPO" "\$N1H" "\$MODEL" "\$URL"' "$REPO_ROOT/scripts/n1-queue-run.sh" | head -1 | cut -d: -f1)
    r=$(grep -n 'n1_orca_sentinel_rm "$(orca_n1h_of' "$REPO_ROOT/scripts/n1-queue-run.sh" | head -1 | cut -d: -f1)
    assert_eq "orca-settle: chain_finish runs before the sentinel is removed" "yes" "$([ -n "$s" ] && [ -n "$r" ] && [ "$s" -lt "$r" ] && echo yes || echo no)"
}

test_orca_resume_owed() {   # CR-1: a settled row is not re-owed on resume; CR-2: a live worker is never settled at expiry
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    n1_write_frontmatter "$tmp/queue.md" orca_run_id run-1; n1_write_frontmatter "$tmp/queue.md" run_id R1; n1_write_frontmatter "$tmp/queue.md" orca_queue_run R1
    n1_queue_row_status "$tmp/queue.md" 1 pr
    echo "| T-A | 2026-10-31T00:00:00Z | | | | orca:task-T-A/d-T-A |" >> "$tmp/queue.md"
    mkdir -p "$tmp/n1home/memory/T-A"; printf -- '---\nstep: pr\nqueue_run_id: R1\n---\n## Pending\npr_url: https://x/pr/A\n' > "$tmp/n1home/memory/T-A/overview.md"
    wl_set "$tmp" "$(wl_row T-A running)"
    assert_eq "orca-owed: settled row (no sentinel): exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-owed: settled row is not waited for or released again" "0" "$(grep -c worker-release "$tmp/fake/orca-calls" || true)"
    # CR-2: the row is still owed (sentinel names the task) but its worker is live: expiry must not release it.
    mkdir -p "$tmp/n1home/queue/sentinels"; printf 'N1_ORCA_TASK=task-T-A\n' > "$tmp/n1home/queue/sentinels/T-A.env"
    assert_eq "orca-owed: live worker keeps the runner alive" "143" "$(run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8)"
    assert_eq "orca-owed: live worker is not released at expiry" "0" "$(grep -c worker-release "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-owed: live worker keeps its sentinel" "yes" "$([ -e "$tmp/n1home/queue/sentinels/T-A.env" ] && echo yes || echo no)"
    assert_eq "orca-owed: user told to resume" "1" "$(grep -c 'still running after their PR' "$tmp/output.txt" || true)"
    # SEC-7: an empty list that was readable once, then failed refreshes, must not prove the worker gone.
    rm -f "$tmp/fake/workers.json"; : > "$tmp/fake/orca-calls"
    assert_eq "orca-owed: stale list keeps the runner alive" "143" "$(run_orca_queue "$tmp" FAKE_ORCA_WL_FAIL_AFTER=1 N1_QUEUE_TEST_MAX_TICKS=8)"
    assert_eq "orca-owed: failed refresh after an empty list does not release" "0" "$(grep -c worker-release "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-owed: stale list keeps the sentinel" "yes" "$([ -e "$tmp/n1home/queue/sentinels/T-A.env" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

test_orca_adopt_launch() {   # AC4: runner died between worker-start and the Runs write
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    n1_write_frontmatter "$tmp/queue.md" orca_run_id run-1; n1_write_frontmatter "$tmp/queue.md" run_id R1; n1_write_frontmatter "$tmp/queue.md" orca_queue_run R1
    n1_queue_row_status "$tmp/queue.md" 1 in-progress
    echo "R1 task-T-A" > "$tmp/.launch-1"
    mkdir -p "$tmp/n1home/memory/T-A"; printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://x/pr/A\n' > "$tmp/n1home/memory/T-A/overview.md"
    wl_set "$tmp" "$(wl_row T-A running unverifiable)"
    assert_eq "orca-adopt: runner waits on the owed worker" "143" "$(run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=6)"
    assert_eq "orca-adopt: no relaunch" "0" "$(grep -cE 'task-create|worker-start' "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-adopt: Runs row adopted" "1" "$(grep -c '| orca:task-T-A/d-T-A |' "$tmp/queue.md")"
    assert_eq "orca-adopt: row reaches pr" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    rm -rf "$tmp"
}

test_orca_stale_run_not_reused() {   # a fresh --run (new run_id) never rebinds the previous run's Orca Run
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" bgq "T-A:working done"; mk_orca "$tmp"; cfg_set "$tmp" '.queue.backend = "bg"'
    n1_write_frontmatter "$tmp/queue.md" orca_run_id run-old; n1_write_frontmatter "$tmp/queue.md" run_id R2; n1_write_frontmatter "$tmp/queue.md" orca_queue_run R1
    assert_eq "orca-stale: exit 0" "0" "$(run_orca_queue "$tmp" FAKE_ORCA_RUNUSE_FAIL=1)"
    assert_eq "orca-stale: old Run not rebound" "0" "$(grep -c run-use "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-stale: bg launch" "1" "$(grep -c '^launch n1-bgq-T-A-1$' "$tmp/fake/events")"
    rm -rf "$tmp"
}

test_orca_lost_done_still_chains() {   # worker_done lost: the overview is terminal, the fullAuto chain must still run
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true'
    echo OPEN > "$tmp/fake/gh-state"; : > "$tmp/fake/nodone.T-A"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    assert_eq "orca-lost-done: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-lost-done: one chained n1-finish" "1" "$(grep -c '^launch n1-oq-T-A-1-fin$' <<< "$(cat "$tmp/fake/events" 2>/dev/null)" || true)"
    assert_eq "orca-lost-done: worker released" "1" "$(grep -c worker-release "$tmp/fake/orca-calls")"
    rm -rf "$tmp"
}

test_orca_settled_from_worker_list() {   # N1-281 AC2: worker_done lost, worker-list shows succeeded -> settled, next row launches
    local tmp r s; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    # A large timeout: T-B can only start through the per-tick durable settle, never through the OWED_WAIT expiry.
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 600'
    : > "$tmp/fake/nodone.T-A"
    wl_set "$tmp" "$(wl_row T-A succeeded)"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10 > /dev/null
    assert_eq "orca-settled: T-A reached pr" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "orca-settled: T-A worker released once" "1" "$(grep -c -- 'worker-release --dispatch d-T-A' "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-settled: T-A sentinel removed" "no" "$([ -e "$tmp/n1home/queue/sentinels/T-A.env" ] && echo yes || echo no)"
    r=$(line_of "$tmp/fake/orca-calls" 'worker-release --dispatch d-T-A'); s=$(line_of "$tmp/fake/orca-calls" '--task task-T-B')
    assert_eq "orca-settled: T-B launched after T-A's release" "yes" "$([ -n "$r" ] && [ -n "$s" ] && [ "$s" -gt "$r" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

test_orca_forged_dispatch_ignored() {   # N1-281 SEC-1: a message naming a task with another dispatch id must not act on its row
    # N1-309 (N1-287): the skip is logged to runner.log and recorded as a dispatch_mismatch event (not dropped silently);
    # the untrusted message id reaches both only as [A-Za-z0-9_-].
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"; cfg_set "$tmp" '.queue.maxConcurrent = 3'
    echo implement > "$tmp/fake/step.T-A"; echo implement > "$tmp/fake/step.T-B"
    : > "$tmp/fake/nodone.T-A"; : > "$tmp/fake/nodone.T-B"
    printf '%s' "$(orca_msg worker_done task-T-B 'm-d1"<x>$(y)' | jq -c '.payload |= (fromjson | .dispatchId = "d-forged" | tojson)')" > "$tmp/fake/question"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10 > /dev/null
    assert_eq "orca-forged: T-B not finalized by a mismatched dispatch" "no" \
        "$([ "$(plan_cell "$tmp/queue.md" 2 9)" = child-exited-incomplete ] && echo yes || echo no)"
    assert_eq "orca-forged: skip logged to runner.log" "1" \
        "$(grep -c -F '[orca] skipped message (dispatch-mismatch task=task-T-B msg=m-d1xy)' "$tmp/output.txt" || true)"
    assert_eq "orca-forged: dispatch_mismatch event, sanitized" "T-B|dispatch-mismatch task=task-T-B msg=m-d1xy" \
        "$(jq -rR 'fromjson? | select(.event == "dispatch_mismatch") | "\(.ticket)|\(.reason)"' "$tmp/events.jsonl")"
    rm -rf "$tmp"
}

test_orca_done_without_dispatch_ignored() {   # N1-281: a worker_done whose payload lacks dispatchId must not act on the row
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    echo implement > "$tmp/fake/step.T-A"; echo implement > "$tmp/fake/step.T-B"
    : > "$tmp/fake/nodone.T-A"; : > "$tmp/fake/nodone.T-B"
    printf '%s' "$(orca_msg worker_done task-T-B m-d1 | jq -c '.payload |= (fromjson | del(.dispatchId) | tojson)')" > "$tmp/fake/question"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10 > /dev/null
    assert_eq "orca-nodisp: T-B not finalized by a dispatch-less done" "no" \
        "$([ "$(plan_cell "$tmp/queue.md" 2 9)" = child-exited-incomplete ] && echo yes || echo no)"
    rm -rf "$tmp"
}

test_orca_replay_not_timeout() {   # replayed batches must not charge a poll interval each (no false subtask-timeout)
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"; : > "$tmp/fake/replay"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://x/pr/A\n' > "$tmp/fake/overview.late"
    assert_eq "orca-replay: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-replay: row finished, not timed out" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    rm -rf "$tmp"
}

test_orca_worktree_list_unreadable() {   # SEC-3: an unreadable worktree list fails the row, no worker starts blind
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    assert_eq "orca-wt-unreadable: exit 0" "0" "$(run_orca_queue "$tmp" FAKE_ORCA_WT_FAIL=1)"
    assert_eq "orca-wt-unreadable: nothing started" "0" "$(grep -cE 'task-create|worker-start' "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-wt-unreadable: row failed" "failed|orca-worktree-name-taken" "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    rm -rf "$tmp"
}

test_orca_worktree_name_taken() {   # identity needs the folder name == ticket: a clash fails the row, no launch
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    printf '{"path":"/orca/wt/T-A"}' > "$tmp/fake/worktrees"
    assert_eq "orca-wt-taken: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-wt-taken: nothing started" "0" "$(grep -cE 'task-create|worker-start' "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-wt-taken: row failed, no deferred retry" "failed|orca-worktree-name-taken|1" \
        "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)|$(awk -F'|' '$2 ~ /^ *[0-9]+ *$/' "$tmp/queue.md" | wc -l | tr -d ' ')"
    rm -rf "$tmp"
}

# N1-271: a re-queued ticket whose overview.md names its Orca worktree resumes there. Bugs caught: the row failing
# orca-worktree-name-taken anyway; a new worktree (--name) instead of path:; identity without this run's id or the
# resume flag; the previous attempt's escalated overview finalizing the row on the first tick; memory overwritten.
test_orca_resume_existing_worktree() {
    local tmp rid wt ov; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    wt="$tmp/wt/T-A"; ov="$tmp/n1home/memory/T-A/overview.md"; mkdir -p "${ov%/*}"
    # SEC-2: the reused worktree must belong to the row's repo ($tmp), so it is a real git worktree of it.
    git init -q "$tmp" && git -C "$tmp" -c user.name=t -c user.email=t@t commit -q --allow-empty -m i && git -C "$tmp" worktree add -q "$wt" -b t-a
    printf '{"path":"%s"}' "$wt" > "$tmp/fake/worktrees"
    printf -- '---\nstep: escalated\nworkspace_path: %s\n---\n## Escalations\n- review fix cap\n' "$wt" > "$ov"
    echo kept > "${ov%/*}/implementation.md"
    : > "$tmp/fake/keepov.T-A"; : > "$tmp/fake/nodone.T-A"
    printf -- '---\nstep: pr\nworkspace_path: %s\n---\n## Pending\npr_url: https://x/pr/T-A\n' "$wt" > "$tmp/fake/late.T-A"
    # Tick 3: the resumed worker writes its own terminal step (mtime after .launch-1) and then reports done.
    cat > "$tmp/fake/at.3" <<EOF
cp "$tmp/fake/late.T-A" "$ov"; touch -d "@\$(( \$(date +%s) + 5 ))" "$ov"; rm -f "$tmp/fake/nodone.T-A"
EOF
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10 > /dev/null
    rid=$(n1_read_frontmatter "$tmp/queue.md" run_id)
    assert_eq "orca-resume: worker started in the existing worktree" "yes" \
        "$(grep -qF -- "--task task-T-A --worktree path:$wt --agent claude --model sonnet" "$tmp/fake/orca-calls" && echo yes || echo no)"
    assert_eq "orca-resume: no new worktree requested" "0" "$(grep -c -- '--name T-A' "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-resume: identity carries this run id and the resume flag" "2" \
        "$(grep -c -e "^N1_QUEUE_RUN_ID=$rid$" -e '^N1_ORCA_RESUME=1$' "$tmp/fake/sentinel.T-A")"
    assert_eq "orca-resume: stale escalated step ignored; the resumed worker's pr counts" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "orca-resume: memory intact" "kept" "$(cat "${ov%/*}/implementation.md")"
    rm -rf "$tmp"
}

# N1-271: reuse of a worktree checks the identity file's worker first. Bugs caught: a resume over a worker left running
# after a worker-start timeout; an unreadable worker list read as "no worker"; a finished worker or no identity refused.
test_orca_resume_identity_guard() {
    local tmp wt ov idf mode started failed extra
    for mode in live unreadable exited none; do
        tmp=$(mktemp -d); mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
        wt="$tmp/wt/T-A"; ov="$tmp/n1home/memory/T-A/overview.md"; idf="$tmp/n1home/queue/sentinels/T-A.env"
        mkdir -p "${ov%/*}" "${idf%/*}"
        git init -q "$tmp" && git -C "$tmp" -c user.name=t -c user.email=t@t commit -q --allow-empty -m i && git -C "$tmp" worktree add -q "$wt" -b t-a
        printf '{"path":"%s"}' "$wt" > "$tmp/fake/worktrees"
        printf -- '---\nstep: escalated\nworkspace_path: %s\n---\n' "$wt" > "$ov"
        [ "$mode" = none ] || printf 'N1_ORCA_TASK=task-T-A\nN1_ORCA_RUN=run-1\n' > "$idf"
        case "$mode" in
            live) wl_set "$tmp" "$(wl_row T-A running)" ;;
            exited) wl_set "$tmp" "$(wl_row T-A released)" ;;
        esac
        extra=""; [ "$mode" != unreadable ] || extra=FAKE_ORCA_WL_FAIL_AFTER=0
        run_orca_queue "$tmp" $extra N1_QUEUE_TEST_MAX_TICKS=3 > /dev/null
        started=$(grep -c 'worker-start' "$tmp/fake/orca-calls" || true)
        failed="$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
        case "$mode" in
            live|unreadable)
                assert_eq "orca-resume-guard($mode): nothing started, name taken, identity kept" \
                    "0|failed|orca-worktree-name-taken|yes" "$started|$failed|$([ -e "$idf" ] && echo yes || echo no)" ;;
            *) assert_eq "orca-resume-guard($mode): resumed in the worktree" "yes" \
                    "$(grep -qF -- "--worktree path:$wt" "$tmp/fake/orca-calls" && echo yes || echo no)" ;;
        esac
        rm -rf "$tmp"
    done
}

# N1-271 SEC-2: a same-named worktree of another repo, even when overview.md names it, keeps the fail-closed error.
test_orca_resume_foreign_repo_fails_closed() {
    local tmp wt; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"; mkdir -p "$tmp/n1home/memory/T-A" "$tmp/other"
    wt="$tmp/other/wt/T-A"
    git init -q "$tmp/other/r" && git -C "$tmp/other/r" -c user.name=t -c user.email=t@t commit -q --allow-empty -m i && git -C "$tmp/other/r" worktree add -q "$wt" -b t-a
    printf '{"path":"%s"}' "$wt" > "$tmp/fake/worktrees"
    printf -- '---\nstep: escalated\nworkspace_path: %s\n---\n' "$wt" > "$tmp/n1home/memory/T-A/overview.md"
    assert_eq "orca-resume-foreign: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-resume-foreign: nothing started" "0" "$(grep -cE 'task-create|worker-start' "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-resume-foreign: row failed, name taken" "failed|orca-worktree-name-taken" \
        "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    rm -rf "$tmp"
}

# N1-271: overview.md naming another checkout keeps the fail-closed error (ticket ambiguity, analysis.md).
test_orca_resume_mismatch_fails_closed() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"; mkdir -p "$tmp/n1home/memory/T-A"
    printf '{"path":"/orca/wt/T-A"}' > "$tmp/fake/worktrees"
    printf -- '---\nstep: escalated\nworkspace_path: /elsewhere/T-A\n---\n' > "$tmp/n1home/memory/T-A/overview.md"
    assert_eq "orca-resume-mismatch: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-resume-mismatch: nothing started" "0" "$(grep -cE 'task-create|worker-start' "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-resume-mismatch: row failed, name taken" "failed|orca-worktree-name-taken" \
        "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    rm -rf "$tmp"
}

test_orca_chain_after_settle() {   # fullAuto chain stays a bg n1-finish, launched once the worker settled
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true'
    echo OPEN > "$tmp/fake/gh-state"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    assert_eq "orca-chain: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-chain: one chained n1-finish" "1" "$(grep -c '^launch n1-oq-T-A-1-fin$' <<< "$(cat "$tmp/fake/events" 2>/dev/null)" || true)"
    rm -rf "$tmp"
}

# N1-422 AC2/AC3. Bug caught: the chained finish wait read only the session state, so a PR the worker merged while the
# finish sat blocked was recorded only after subtaskTimeoutMinutes, and its "needs you" was never retracted.
test_orca_fin_blocked_sees_merge() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true | .queue.subtaskTimeoutMinutes = 10'
    echo OPEN > "$tmp/fake/gh-state"; printf 'OPEN\nOPEN\nOPEN\nMERGED\n' > "$tmp/fake/gh-state-seq"
    echo blocked > "$tmp/fake/states.T-A.fin"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    assert_eq "orca-fin-merge: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-fin-merge: one chained n1-finish" "1" "$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-fin')"
    assert_eq "orca-fin-merge: needs you raised once" "1" \
        "$(jq -r 'select(.event == "escalated" and .reason == "chained n1-finish needs you") | .ticket' "$tmp/events.jsonl" | wc -l | tr -d ' ')"
    assert_eq "orca-fin-merge: retracted once" "T-A,PR merged" \
        "$(jq -r 'select(.event == "escalation_retracted") | [.ticket, .reason] | join(",")' "$tmp/events.jsonl" | paste -sd'|')"
    assert_eq "orca-fin-merge: Runs outcome merged" "merged" "$(runs_outcome "$tmp/queue.md" T-A)"
    assert_eq "orca-fin-merge: no escalated event after the retraction" "0" \
        "$(jq -rs '[.[] | select(.ticket == "T-A" or .event == "escalation_retracted") | .event] | (index("escalation_retracted") // length) as $i | .[$i:] | map(select(. == "escalated")) | length' "$tmp/events.jsonl")"
    rm -rf "$tmp"
}

# N1-422 AC4. A blocked finish raises "needs you" once while its PR is OPEN, and none after the PR reads CLOSED; the row keeps its PR with a reason.
test_orca_fin_blocked_pr_closed() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true | .queue.subtaskTimeoutMinutes = 10'
    echo OPEN > "$tmp/fake/gh-state"; printf 'OPEN\nOPEN\nCLOSED\n' > "$tmp/fake/gh-state-seq"   # pre-launch, first poll (blocked while OPEN), second poll
    echo blocked > "$tmp/fake/states.T-A.fin"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    run_orca_queue "$tmp" > /dev/null
    assert_eq "orca-fin-closed: one chained n1-finish" "1" "$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-fin')"
    assert_eq "orca-fin-closed: needs you raised once while OPEN" "1" \
        "$(jq -r 'select(.event == "escalated" and .reason == "chained n1-finish needs you") | .ticket' "$tmp/events.jsonl" | wc -l | tr -d ' ')"
    assert_eq "orca-fin-closed: no retraction" "0" \
        "$(jq -r 'select(.event == "escalation_retracted") | .ticket' "$tmp/events.jsonl" | wc -l | tr -d ' ')"
    assert_eq "orca-fin-closed: row reason" "finish:finish-pr-not-open" "$(plan_cell "$tmp/queue.md" 1 9)"
    assert_eq "orca-fin-closed: no further escalated event" "1" "$(jq -r 'select(.event == "escalated") | .ticket' "$tmp/events.jsonl" | wc -l | tr -d ' ')"
    rm -rf "$tmp"
}

# N1-422 CR-2. Bug caught: on Orca the finish session merges the PR itself and is still working (cleanup); ending the
# wait on the MERGED read raced finish's own cleanup with the runner's n1-clean.
test_orca_fin_working_merge_waits() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true | .queue.subtaskTimeoutMinutes = 10'
    echo OPEN > "$tmp/fake/gh-state"; printf 'OPEN\nOPEN\nMERGED\n' > "$tmp/fake/gh-state-seq"
    echo "working working working done" > "$tmp/fake/states.T-A.fin"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    assert_eq "orca-fin-working-merge: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-fin-working-merge: n1-clean launches only after the finish session ended" "working working done" \
        "$(grep -B3 'launch n1-oq-T-A-1-clean' "$tmp/fake/events" | grep -v launch | sed 's/.* //' | paste -sd' ')"
    assert_eq "orca-fin-working-merge: Runs outcome merged" "merged" "$(runs_outcome "$tmp/queue.md" T-A)"
    rm -rf "$tmp"
}

# N1-753: queue_done waits, bounded, for the n1-clean this run launched. A clean that never finishes times out:
# queue_done is still the last event and its reason names the row; a marker from another run is ignored.
test_orca_clean_wait_timeout() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true | .queue.subtaskTimeoutMinutes = 10'
    echo OPEN > "$tmp/fake/gh-state"; printf 'OPEN\nOPEN\nMERGED\n' > "$tmp/fake/gh-state-seq"
    echo "working working working done" > "$tmp/fake/states.T-A.fin"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    touch "$tmp/fake/clean-hang.T-A"; echo working > "$tmp/fake/states.T-A.clean"
    printf 'OLD\nlaunched\n%s\n' "$tmp/n1home/memory/T-Z/overview.md" > "$tmp/.cleaned-T-Z"
    assert_eq "clean-wait-timeout: exit 0" "0" "$(run_orca_queue "$tmp" N1_QUEUE_TEST_CLEAN_WAIT_SECS=2)"
    assert_eq "clean-wait-timeout: n1-clean launched" "1" "$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-clean')"
    assert_eq "clean-wait-timeout: marker line 3 is the overview" "$tmp/n1home/memory/T-A/overview.md" "$(sed -n 3p "$tmp/.cleaned-T-A")"
    assert_eq "clean-wait-timeout: queue_done names the pending row" yes \
        "$(jq -r 'select(.event == "queue_done") | .reason' "$tmp/events.jsonl" | grep -q '; cleanup pending: T-A$' && echo yes || echo no)"
    assert_eq "clean-wait-timeout: queue_done is the last event" "queue_done" "$(jq -rs 'map(.event) | last' "$tmp/events.jsonl")"
    assert_eq "clean-wait-timeout: runner.log names the row" yes \
        "$(grep -q 'n1-clean still running after 2s: T-A' "$tmp/output.txt" && echo yes || echo no)"
    rm -rf "$tmp"
}

# N1-753: a clean that finishes while the runner waits ends the wait with no pending note.
test_orca_clean_wait_finishes() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true | .queue.subtaskTimeoutMinutes = 10'
    echo OPEN > "$tmp/fake/gh-state"; printf 'OPEN\nOPEN\nMERGED\n' > "$tmp/fake/gh-state-seq"
    echo "working working working done" > "$tmp/fake/states.T-A.fin"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    touch "$tmp/fake/clean-hang.T-A"; echo working > "$tmp/fake/states.T-A.clean"
    # Only clean_wait naps CLEAN_POLL_SECS (1 under the test override); that sleep plays the clean finishing late.
    cat > "$tmp/bin/sleep" <<'EOF'
#!/bin/sh
if [ "$1" = 1 ] && [ ! -f "$FAKE_DIR/late-done" ] && grep -q 'T-A n1-clean launched' "$FAKE_DIR/../output.txt" 2>/dev/null; then
    touch "$FAKE_DIR/late-done"
    printf -- '- **Cleanup:** worktree:removed, branch:deleted (/w)\n' >> "$FAKE_N1H/memory/T-A/overview.md"
    echo "late-clean" >> "$FAKE_DIR/events"
fi
exit 0
EOF
    chmod +x "$tmp/bin/sleep"
    assert_eq "clean-wait-finishes: exit 0" "0" "$(run_orca_queue "$tmp" N1_QUEUE_TEST_CLEAN_WAIT_SECS=30)"
    assert_eq "clean-wait-finishes: the late clean ran" "1" "$(count_x "$tmp/fake/events" 'late-clean')"
    assert_eq "clean-wait-finishes: the late clean came after the launch" "launch late-clean" \
        "$(grep -o 'launch n1-oq-T-A-1-clean\|late-clean' "$tmp/fake/events" | sed 's/ n1-oq.*//' | paste -sd' ')"
    assert_eq "clean-wait-finishes: no pending note" no \
        "$(jq -r 'select(.event == "queue_done") | .reason' "$tmp/events.jsonl" | grep -q 'cleanup pending' && echo yes || echo no)"
    assert_eq "clean-wait-finishes: no timeout line" no "$(grep -q 'n1-clean still running' "$tmp/output.txt" && echo yes || echo no)"
    rm -rf "$tmp"
}

# N1-753 CR-1: a clean that finished but kept the branch (overview never shows branch:deleted) ends the wait at once.
test_orca_clean_wait_kept_ends() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true | .queue.subtaskTimeoutMinutes = 10'
    echo OPEN > "$tmp/fake/gh-state"; printf 'OPEN\nOPEN\nMERGED\n' > "$tmp/fake/gh-state-seq"
    echo "working working working done" > "$tmp/fake/states.T-A.fin"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    touch "$tmp/fake/clean-hang.T-A"   # overview keeps branch:kept; the clean session reports done
    assert_eq "clean-wait-kept: exit 0" "0" "$(run_orca_queue "$tmp" N1_QUEUE_TEST_CLEAN_WAIT_SECS=30)"
    assert_eq "clean-wait-kept: n1-clean launched" "1" "$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-clean')"
    assert_eq "clean-wait-kept: no pending note" no \
        "$(jq -r 'select(.event == "queue_done") | .reason' "$tmp/events.jsonl" | grep -q 'cleanup pending' && echo yes || echo no)"
    assert_eq "clean-wait-kept: queue_done is the last event" "queue_done" "$(jq -rs 'map(.event) | last' "$tmp/events.jsonl")"
    rm -rf "$tmp"
}

# N1-422 review. Bug caught: after MERGED any non-working state, including a transient "missing", ended the wait and
# let the runner's cleanup overlap a finish session that was still cleaning up. Missing keeps the BG_POLL_GRACE.
test_orca_fin_merged_missing_grace() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true | .queue.subtaskTimeoutMinutes = 10'
    echo OPEN > "$tmp/fake/gh-state"; printf 'OPEN\nMERGED\n' > "$tmp/fake/gh-state-seq"
    echo "working missing working done" > "$tmp/fake/states.T-A.fin"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    assert_eq "orca-fin-merged-missing: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-fin-merged-missing: n1-clean launches only after the finish session ended" "working missing working done" \
        "$(grep -B4 'launch n1-oq-T-A-1-clean' "$tmp/fake/events" | grep -v launch | sed 's/.* //' | paste -sd' ')"
    rm -rf "$tmp"
}

test_orca_fallback_bg() {   # AC5: Orca available but not used, or unusable -> claude --bg exactly as before
    local tmp c rc want
    for c in backend-bg run-create-fails runtime-down; do
        tmp=$(mktemp -d); mk_bg "$tmp" bgq "T-A:working done"; mk_orca "$tmp"
        case "$c" in
            backend-bg) cfg_set "$tmp" '.queue.backend = "bg"'; rc=$(run_orca_queue "$tmp"); want=0 ;;
            run-create-fails) rc=$(run_orca_queue "$tmp" FAKE_ORCA_RUN_FAIL=1); want=1 ;;
            runtime-down) rc=$(run_orca_queue "$tmp" FAKE_ORCA_DOWN=1); want=1 ;;
        esac
        assert_eq "fallback $c: exit 0" "0" "$rc"
        assert_eq "fallback $c: one bg launch" "1" "$(grep -c '^launch n1-bgq-T-A-1$' "$tmp/fake/events")"
        assert_eq "fallback $c: bg prompt unchanged" "/n1:n1-start T-A" "$(cat "$tmp/fake/prompt.n1-bgq-T-A-1")"
        assert_eq "fallback $c: row pr" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
        assert_eq "fallback $c: bg session id stored" "00000001" "$(n1_queue_session_id "$tmp/queue.md" T-A)"
        assert_eq "fallback $c: no Orca Run" "" "$(n1_read_frontmatter "$tmp/queue.md" orca_run_id)"
        assert_eq "fallback $c: no task or worker" "0" "$(grep -cE 'task-create|worker-start' "$tmp/fake/orca-calls" || true)"
        assert_eq "fallback $c: notice said once" "$want" "$(grep -c 'using claude --bg' "$tmp/output.txt" || true)"
        rm -rf "$tmp"
    done
}

test_orca_stored_max_concurrent() {   # N1-303 AC: the planned max_concurrent wins over a later config change
    local tmp b_start a_rel c_start b_rel; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done" "T-C:done"; mk_orca "$tmp"
    sched_set "$tmp" 1; cfg_set "$tmp" '.queue.maxConcurrent = 3'
    assert_eq "orca-pinned: exit 0" "0" "$(run_orca_queue "$tmp")"
    b_start=$(line_of "$tmp/fake/orca-calls" "--task task-T-B"); a_rel=$(line_of "$tmp/fake/orca-calls" "worker-release --dispatch d-T-A")
    c_start=$(line_of "$tmp/fake/orca-calls" "--task task-T-C"); b_rel=$(line_of "$tmp/fake/orca-calls" "worker-release --dispatch d-T-B")
    assert_eq "orca-pinned: one worker at a time despite maxConcurrent=3" "yes,yes" \
        "$([ "$b_start" -gt "$a_rel" ] && echo yes || echo no),$([ "$c_start" -gt "$b_rel" ] && echo yes || echo no)"
    assert_eq "orca-pinned: no legacy fallback note" "0" "$(grep -c 'planned before N1-303' "$tmp/output.txt" || true)"
    rm -rf "$tmp"
}

test_orca_overlap_pair_sequential() {   # N1-303 AC: T-2 overlaps T-1 (after T-1); T-3 is independent
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-1:done" "T-2:done" "T-3:done"; mk_orca "$tmp"
    sched_set "$tmp" 3 T-2 T-1
    cfg_set "$tmp" '.queue.subtaskTimeoutMinutes = 600'   # no timeouts: T-1 stays in flight; the tick cap ends the run
    echo implement > "$tmp/fake/step.T-1"; : > "$tmp/fake/nodone.T-1"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10 > /dev/null
    assert_eq "orca-overlap: independent T-3 runs alongside T-1" "1" "$(grep -c -- "--task task-T-3" "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-overlap: T-2 never starts while T-1 is in flight" "0" "$(grep -c -- "--task task-T-2" "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-overlap: T-2 still pending" "pending" "$(plan_cell "$tmp/queue.md" 2 8)"
    rm -rf "$tmp"
}

test_orca_overlap_releases_at_pr() {   # N1-303: default (no-merge) mode releases T-2 once T-1 reached PR
    local tmp b_start c_start; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-1:done" "T-2:done" "T-3:done"; mk_orca "$tmp"
    sched_set "$tmp" 3 T-2 T-1
    assert_eq "orca-overlap-pr: exit 0" "0" "$(run_orca_queue "$tmp")"
    b_start=$(line_of "$tmp/fake/orca-calls" "--task task-T-2"); c_start=$(line_of "$tmp/fake/orca-calls" "--task task-T-3")
    assert_eq "orca-overlap-pr: later independent T-3 starts before gated T-2" "yes" "$([ "$c_start" -lt "$b_start" ] && echo yes || echo no)"
    assert_eq "orca-overlap-pr: all rows reach pr" "pr,pr,pr" \
        "$(plan_cell "$tmp/queue.md" 1 8),$(plan_cell "$tmp/queue.md" 2 8),$(plan_cell "$tmp/queue.md" 3 8)"
    rm -rf "$tmp"
}

# N1-269: the real run's shape: two overlap pairs (257->258 on review.md, 260->261 on fix.md) plus independent 259,
# with ## Schedule derived from Touches (not hand-written) at a pinned max_concurrent 4.
overlap_run_fixture() { # <tmp>
    mk_bg "$1" oq "N1-257:done" "N1-258:done" "N1-259:done" "N1-260:done" "N1-261:done"; mk_orca "$1"
    sched_set "$1" 4
    touches_set "$1" N1-257 "n1-plugin:skills/n1-review/review.md" N1-258 "n1-plugin:skills/n1-review/review.md" \
        N1-259 "n1-plugin:docs/other.md" N1-260 "n1-plugin:skills/n1-fix/fix.md" N1-261 "n1-plugin:skills/n1-fix/fix.md"
}

test_orca_overlap_run_pairs_never_concurrent() {   # N1-269
    local tmp t; tmp=$(mktemp -d)
    overlap_run_fixture "$tmp"
    cfg_set "$tmp" '.queue.subtaskTimeoutMinutes = 600'
    for t in N1-257 N1-260; do echo implement > "$tmp/fake/step.$t"; : > "$tmp/fake/nodone.$t"; done
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10 > /dev/null
    assert_eq "orca-pairs: schedule derived from Touches" "N1-258>N1-257;N1-261>N1-260" \
        "$(n1_queue_schedule_rows "$tmp/queue.md" | awk -F'\t' '$2 != "" { print $1 ">" $2 }' | paste -sd';' -)"
    assert_eq "orca-pairs: independent N1-259 launched" "1" "$(grep -c -- "--task task-N1-259" "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-pairs: N1-258 never launched while N1-257 in flight" "0" "$(grep -c -- "--task task-N1-258" "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-pairs: N1-261 never launched while N1-260 in flight" "0" "$(grep -c -- "--task task-N1-261" "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-pairs: successors still pending" "pending,pending" "$(plan_cell "$tmp/queue.md" 2 8),$(plan_cell "$tmp/queue.md" 5 8)"
    rm -rf "$tmp"
}

test_orca_overlap_run_pairs_release_in_order() {   # N1-269
    local tmp r; tmp=$(mktemp -d)
    overlap_run_fixture "$tmp"
    assert_eq "orca-pairs-order: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-pairs-order: all rows reach pr" "pr,pr,pr,pr,pr" \
        "$(for r in 1 2 3 4 5; do plan_cell "$tmp/queue.md" "$r" 8; done | paste -sd, -)"
    for r in "N1-258 N1-257" "N1-261 N1-260"; do set -- $r
        assert_eq "orca-pairs-order: $1 starts after $2 is released" "yes" \
            "$([ "$(line_of "$tmp/fake/orca-calls" "--task task-$1")" -gt "$(line_of "$tmp/fake/orca-calls" "worker-release --dispatch d-$2")" ] && echo yes || echo no)"
    done
    rm -rf "$tmp"
}

test_orca_overlap_hard_edge() {   # N1-303: a failed predecessor skips its overlap successor
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-1:done" "T-2:done" "T-3:done"; mk_orca "$tmp"
    sched_set "$tmp" 3 T-2 T-1
    echo implement > "$tmp/fake/step.T-1"   # T-1's worker reports done without a PR -> failed
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10 > /dev/null
    assert_eq "orca-overlap-fail: T-2 skipped" "skip" "$(plan_cell "$tmp/queue.md" 2 8)"
    assert_eq "orca-overlap-fail: reason names the predecessor" "yes" \
        "$(case "$(plan_cell "$tmp/queue.md" 2 9)" in *"predecessor T-1"*) echo yes ;; *) echo no ;; esac)"
    assert_eq "orca-overlap-fail: T-2 never started" "0" "$(grep -c -- "--task task-T-2" "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-overlap-fail: T-3 unaffected" "pr" "$(plan_cell "$tmp/queue.md" 3 8)"
    rm -rf "$tmp"
}

test_orca_gated_wait_expires() {   # N1-303 TQ-1: merge mode, T-1 at pr but unmerged: T-2 waits (bounded), then ends skip, not pending
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-1:done" "T-2:done"; mk_orca "$tmp"
    sched_set "$tmp" 3 T-2 T-1
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true | .queue.subtaskTimeoutMinutes = 1 | .queue.pollSeconds = 30'
    n1_queue_row_status "$tmp/queue.md" 1 pr "waiting"
    assert_eq "orca-gated: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "orca-gated: T-2 never started" "0" "$(grep -c -- "--task task-T-2" "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-gated: T-2 ends skip, not pending" "skip" "$(plan_cell "$tmp/queue.md" 2 8)"
    assert_eq "orca-gated: reason names the predecessor" "yes" \
        "$(case "$(plan_cell "$tmp/queue.md" 2 9)" in *"predecessor T-1"*) echo yes ;; *) echo no ;; esac)"
    rm -rf "$tmp"
}

# N1-321: the test-only tick cap ends a run whose worker never finishes without a wall-clock wait, the way the old
# `timeout` wrappers did (SIGTERM, no halt bookkeeping); a non-numeric value is ignored (inert in production).
test_orca_tick_cap() {
    local tmp rc start; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.subtaskTimeoutMinutes = 600'
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    start=$SECONDS
    rc=$(run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=5)
    assert_eq "orca-tick-cap: runner stopped by its own SIGTERM, not the 60 s timeout" "143" "$rc"
    assert_eq "orca-tick-cap: cap reason logged" "1" "$(grep -c 'N1_QUEUE_TEST_MAX_TICKS=5 reached' "$tmp/output.txt" || true)"
    assert_eq "orca-tick-cap: exactly 5 inbox checks" "1" "$(( $(cat "$tmp/fake/ncheck") == 5 ))"
    assert_eq "orca-tick-cap: ends well before the safety net" "1" "$(( SECONDS - start < 20 ))"
    assert_eq "orca-tick-cap: no halt bookkeeping" "no" "$([ "$(n1_read_frontmatter "$tmp/queue.md" step)" = halted ] && echo yes || echo no)"
    assert_eq "orca-tick-cap: worker row still in flight" "in-progress" "$(plan_cell "$tmp/queue.md" 1 8)"
    # N1-333 AC1: the self-SIGTERM hits the TERM trap: one trace line, one queue_interrupted event, step/pid kept.
    assert_eq "orca-tick-cap: exit trace line" "1" \
        "$(grep -c '^runner interrupted: signal TERM (pid [0-9]*, step run kept; resume: /n1:n1-queue --run [^)]*)$' "$tmp/output.txt" || true)"
    assert_eq "orca-tick-cap: one queue_interrupted event" "1" "$(grep -c '"event":"queue_interrupted"' "$tmp/events.jsonl" || true)"
    assert_eq "orca-tick-cap: step run and pid kept (resume detects it)" "run|yes" \
        "$(n1_read_frontmatter "$tmp/queue.md" step)|$(n1_queue_interrupted "$tmp/queue.md" && echo yes || echo no)"
    # The EXIT trap still releases the lock: a resumed run starts (rc 143 from its own cap, not 3 "already running").
    assert_eq "orca-tick-cap: lock released, resume starts" "143|0" \
        "$(run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=1)|$(grep -c 'queue already running' "$tmp/output.txt" || true)"
    assert_eq "orca-tick-cap: resumed run interrupted again adds one event" "2" "$(grep -c '"event":"queue_interrupted"' "$tmp/events.jsonl" || true)"
    rm -rf "$tmp"
    tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    assert_eq "orca-tick-cap: non-numeric cap ignored (natural exit 0)" "0" "$(run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=abc)"
    assert_eq "orca-tick-cap: non-numeric cap never logs" "0" "$(grep -c 'N1_QUEUE_TEST_MAX_TICKS' "$tmp/output.txt" || true)"
    assert_eq "orca-tick-cap: natural end (queue_done) leaves no exit trace" "0|0" \
        "$(grep -c '"event":"queue_interrupted"' "$tmp/events.jsonl" || true)|$(grep -c '^runner interrupted' "$tmp/output.txt" || true)"
    rm -rf "$tmp"
}

# N1-333 AC1: TERM/HUP/INT from outside the runner each leave exactly one trace and keep step/pid. The signal is sent
# by the fake Orca's at.<n> hook (tick 2) to the runner pid in queue.md. env --default-signal=INT undoes the ignored
# SIGINT that a test file started in the background inherits (bash cannot trap a signal ignored at entry).
trace_run() {   # <tmp> — run_orca_queue's runner invocation with SIGINT reset; prints the exit code
    local tmp="$1" rc=0
    env --default-signal=INT -u CLAUDE_CONFIG_DIR HOME="$tmp/hh" ORCA_CLI_COMMAND="$tmp/bin/fake-orca" FAKE_DIR="$tmp/fake" \
        FAKE_N1H="$tmp/n1home" N1_HOME="$tmp/n1home" PATH="$tmp/bin:$PATH" \
        timeout 60 bash "$REPO_ROOT/scripts/n1-queue-run.sh" "$tmp/queue.md" > "$tmp/output.txt" 2>&1 || rc=$?
    echo "$rc"
}
test_orca_exit_trace_signals() {
    local tmp spec sig want
    if ! env --default-signal=INT true 2>/dev/null; then echo "SKIP: env --default-signal unsupported"; return 0; fi
    for spec in TERM:143 HUP:129 INT:130; do
        sig=${spec%%:*}; want=${spec#*:}
        tmp=$(mktemp -d); mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
        cfg_set "$tmp" '.queue.subtaskTimeoutMinutes = 600'
        echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
        printf 'kill -%s "$(sed -n "s/^pid: *//p" "$FAKE_DIR/../queue.md")"\n' "$sig" > "$tmp/fake/at.2"
        assert_eq "exit-trace $sig: exit code" "$want" "$(trace_run "$tmp")"
        assert_eq "exit-trace $sig: one line, one event" "1|1" \
            "$(grep -c "^runner interrupted: signal $sig (pid" "$tmp/output.txt" || true)|$(grep -c '"event":"queue_interrupted"' "$tmp/events.jsonl" || true)"
        assert_eq "exit-trace $sig: event reason" "runner signal $sig" \
            "$(jq -r 'select(.event == "queue_interrupted") | .reason | sub(" pid [0-9]+$"; "")' "$tmp/events.jsonl")"
        assert_eq "exit-trace $sig: step run kept, resume detected" "run|yes" \
            "$(n1_read_frontmatter "$tmp/queue.md" step)|$(n1_queue_interrupted "$tmp/queue.md" && echo yes || echo no)"
        rm -rf "$tmp"
    done
}

# N1-333 AC1 (exit half): a non-zero exit while step is run (N1_QUEUE_TEST_EXIT_RC seam at the tick cap) leaves the
# `exit rc=<n>` line and one event, keeps step/pid; catches an on_exit that loses the status or the once-only flag.
test_orca_exit_trace_rc() {
    local tmp; tmp=$(mktemp -d); mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.subtaskTimeoutMinutes = 600'
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    assert_eq "exit-trace rc: exit code" "7" "$(run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=2 N1_QUEUE_TEST_EXIT_RC=7)"
    assert_eq "exit-trace rc: one line, one event" "1|1" \
        "$(grep -c '^runner interrupted: exit rc=7 (pid' "$tmp/output.txt" || true)|$(grep -c '"event":"queue_interrupted"' "$tmp/events.jsonl" || true)"
    assert_eq "exit-trace rc: event reason" "runner exit rc=7" \
        "$(jq -r 'select(.event == "queue_interrupted") | .reason | sub(" pid [0-9]+$"; "")' "$tmp/events.jsonl")"
    assert_eq "exit-trace rc: step run kept, pid kept" "run|yes" \
        "$(n1_read_frontmatter "$tmp/queue.md" step)|$([ -n "$(n1_read_frontmatter "$tmp/queue.md" pid)" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

# N1-333 CR-1: a TERM that arrives during the poll sleep (inbox unreadable after the worker started, so the tick naps)
# ends the runner at once, not after pollSeconds, and leaves no sleep child. A real sleep replaces the suite's no-op
# one; the marker poll value 37 identifies the child. Without nap() the trap waits out the 37 s sleep.
test_orca_term_interrupts_sleep() {
    local tmp t0 el; tmp=$(mktemp -d); mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.subtaskTimeoutMinutes = 600 | .queue.pollSeconds = 37'
    printf '#!/bin/sh\nexec /bin/sleep "$@"\n' > "$tmp/bin/sleep"
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    ( /bin/sleep 3; kill -TERM "$(sed -n "s/^pid: *//p" "$tmp/queue.md")" ) >/dev/null 2>&1 &
    t0=$(date +%s); assert_eq "term-in-sleep: exit code" "143" "$(FAKE_ORCA_CHECK_FAIL=1 trace_run "$tmp")"; el=$(( $(date +%s) - t0 ))
    wait
    assert_eq "term-in-sleep: ended well before the 37 s poll" "yes" "$([ "$el" -lt 20 ] && echo yes || echo no)"
    assert_eq "term-in-sleep: no leaked sleep child" "0" "$(pgrep -fc '/bin/sleep 37' || true)"
    rm -rf "$tmp"
}

# N1-333 AC4: a SIGKILLed runner cannot trap; the digest and --status still flag it from queue.md's step/pid.
test_orca_sigkill_runner_gone() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.subtaskTimeoutMinutes = 600'
    echo implement > "$tmp/fake/step.T-A"; : > "$tmp/fake/nodone.T-A"
    printf 'kill -KILL "$(sed -n "s/^pid: *//p" "$FAKE_DIR/../queue.md")"\n' > "$tmp/fake/at.3"
    assert_eq "sigkill: runner killed (timeout reports 128+9)" "137" "$(run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10)"
    assert_eq "sigkill: no trap trace" "0" "$(grep -c '"event":"queue_interrupted"' "$tmp/events.jsonl" || true)"
    mkdir -p "$tmp/dh/queue"; ln -s "$tmp" "$tmp/dh/queue/oq"   # digest globs <home>/queue/*/
    assert_eq "sigkill: digest says runner gone, not running" "1|0" \
        "$(n1_queue_digest "$tmp/dh" | grep -c 'runner gone' || true)|$(n1_queue_digest "$tmp/dh" | grep -c 'running T-A' || true)"
    assert_eq "sigkill: --status row runner-gone" "runner-gone" \
        "$(PATH="$tmp/bin:$PATH" n1_queue_status_table "$tmp/queue.md" "$tmp/events.jsonl" | head -1 | cut -f2)"
    rm -rf "$tmp"
}


test_no_n1_config_orca() {   # N1-813: a row whose N1 Home has no config.json fails no-n1-config, no worker starts
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    mkdir -p "$tmp/nocfg"
    sed -i "s#| $tmp | $tmp/n1home |#| $tmp | $tmp/nocfg |#" "$tmp/queue.md"
    assert_eq "N1-813 orca: exit 0" "0" "$(run_orca_queue "$tmp")"
    assert_eq "N1-813 orca: nothing started" "0" "$(grep -cE 'task-create|worker-start' "$tmp/fake/orca-calls" 2>/dev/null || true)"
    assert_eq "N1-813 orca: row failed no-n1-config" "failed|no-n1-config" "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    assert_eq "N1-813 orca: nothing written under the home" "no" "$([ -e "$tmp/nocfg/memory" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

n1_only_filter
test_orca_parallel_workers
test_orca_story_base
test_orca_story_runner_merge
test_orca_story_merge_retry_and_wrong_base
test_orca_max_concurrent
test_orca_max_concurrent_default
test_orca_max_concurrent_invalid
test_orca_stored_max_concurrent
test_orca_gated_wait_expires
test_orca_overlap_pair_sequential
test_orca_overlap_releases_at_pr
test_orca_overlap_hard_edge
test_orca_overlap_run_pairs_never_concurrent
test_orca_overlap_run_pairs_release_in_order
test_orca_held_blocker
test_orca_question_parks
test_orca_raw_question_text
test_orca_parked_keeps_runner
test_orca_answered_in_worktree
test_orca_answered_grace_exact
test_orca_question_after_timeout
test_orca_stop_notice_not_escalated
test_orca_stop_notice_then_timeout
test_orca_stop_notice_then_timeout_merged
test_orca_needs_input_parks
test_orca_needs_input_on_pr_row
test_orca_escalation_marks_unread
test_orca_escalation_unread_fail_open
test_orca_exited_merged
test_orca_plain_escalation_reason
test_orca_json_subject_not_packed
test_orca_obsolete_releases_successor
test_orca_no_pr_settles
test_orca_question_on_pr_row
test_orca_question_on_pr_row_cleanup
test_orca_question_after_settle
test_orca_dispatch_skip_not_flooded
test_orca_coordinator_sink
test_orca_coordinator_fallback
test_orca_resume_no_duplicate
test_orca_timeout_open_pr
test_orca_usage_stall
test_orca_same_reason_one_strike
test_orca_mixed_reasons_halt
test_orca_same_launch_reason_halts
test_orca_halt_keeps_supervising
test_orca_halt_fallback_repo_mismatch
test_orca_halt_fallback_other_ticket_pr
test_orca_chain_finish_other_ticket_pr
test_orca_inbox_down_hard_halt
test_orca_stop_marker
test_orca_stop_marker_forged
test_orca_stop_gated_untouched
test_orca_stop_close_failure_notifies
test_orca_stale_stop_marker_ignored
test_orca_resume_owed
test_orca_launch_failure_identity
test_orca_forged_dispatch_ignored
test_orca_settle_chain_before_sentinel
test_orca_worktree_name_taken
test_orca_resume_existing_worktree
test_orca_resume_identity_guard
test_orca_resume_foreign_repo_fails_closed
test_orca_resume_mismatch_fails_closed
test_orca_adopt_launch
test_orca_stale_run_not_reused
test_orca_lost_done_still_chains
test_orca_settled_from_worker_list
test_orca_stop_worker
test_orca_done_without_dispatch_ignored
test_orca_replay_not_timeout
test_orca_worktree_list_unreadable
test_orca_chain_after_settle
test_orca_fin_blocked_sees_merge
test_orca_fin_blocked_pr_closed
test_orca_fin_working_merge_waits
test_orca_clean_wait_timeout
test_orca_clean_wait_finishes
test_orca_clean_wait_kept_ends
test_orca_fin_merged_missing_grace
test_orca_fallback_bg
test_orca_tick_cap
test_orca_exit_trace_signals
test_orca_exit_trace_rc
test_orca_term_interrupts_sleep
test_orca_sigkill_runner_gone
test_no_n1_config_orca

echo "---"; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
