#!/usr/bin/env bash
# Tests for lib/queue.sh and scripts/n1-queue-run.sh: Orca slot counting and fd-3 row/event loops.
# Shared setup and fixtures: tests/queue_runner_lib.sh (N1-304 split).
set -euo pipefail
source "$(dirname "$0")/queue_runner_lib.sh"

test_orca_owed_holds_slot() {   # an unsettled finished worker still counts toward maxConcurrent
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"; cfg_set "$tmp" '.queue.maxConcurrent = 1'
    wl_set "$tmp" "$(wl_row T-A running)"
    touch "$tmp/fake/nodone.T-A"
    # T-A's worker is still running after its PR (AC3: never settled); the runner waits on it by design; the tick cap ends the run.
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10 > /dev/null
    assert_eq "orca-owed-slot: T-B does not start while T-A's worker is unsettled" "0" "$(grep -c -- "--task task-T-B" "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
}

# N1-478 AC4. Bug caught: an owed worker (pr row, no worker_done, no stop notice; N1-440) held the only slot and the
# session was never told why pending rows did not start.
test_orca_slot_held_told() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.stallMinutes = 1 | .queue.subtaskTimeoutMinutes = 600'
    wl_set "$tmp" "$(wl_row T-A running)"
    touch "$tmp/fake/nodone.T-A"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10 > /dev/null
    assert_eq "slot-held: one event naming T-A and the waiting row" "T-A|1 pending row(s) waiting" \
        "$(jq -r 'select(.event == "slot_held") | "\(.ticket)|\(.reason)"' "$tmp/events.jsonl")"
    assert_eq "slot-held: T-B still waits" "0" "$(grep -c -- "--task task-T-B" "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
    # stallMinutes 0 disables the notice.
    tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.stallMinutes = 0 | .queue.subtaskTimeoutMinutes = 600'
    wl_set "$tmp" "$(wl_row T-A running)"; touch "$tmp/fake/nodone.T-A"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10 > /dev/null
    assert_eq "slot-held: stallMinutes 0 disables" "0" "$(grep -c '"slot_held"' "$tmp/events.jsonl" || true)"
    rm -rf "$tmp"
}

test_orca_failed_row_keeps_slots() {   # N1-265: a failed row must not hide in-flight rows from the slot count
    local tmp t; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done" "T-C:done" "T-D:done" "T-E:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 3 | .queue.subtaskTimeoutMinutes = 600'   # N1-267: no timeouts, so rows stay in flight; the tick cap ends the run
    for t in T-A T-B T-C T-D; do echo implement > "$tmp/fake/step.$t"; done
    : > "$tmp/fake/nodone.T-B"; : > "$tmp/fake/nodone.T-C"; : > "$tmp/fake/nodone.T-D"
    # Tick 2: T-A's worker reports done without a terminal step -> failed while T-B and T-C are in flight.
    # T-B/T-C/T-D never finish; the run ends on the tick cap.
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10 > /dev/null
    assert_eq "orca-drain: T-A failed" "failed|child-exited-incomplete" "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    assert_eq "orca-drain: freed slot refilled once" "1" "$(grep -c -- "--task task-T-D" "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-drain: never past maxConcurrent (T-E not started)" "0" "$(grep -c -- "--task task-T-E" "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
}

test_orca_event_drain_keeps_events() {   # N1-265: an escalation must not swallow the rest of the event batch
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"; cfg_set "$tmp" '.queue.maxConcurrent = 3'
    echo implement > "$tmp/fake/step.T-A"; echo implement > "$tmp/fake/step.T-B"
    : > "$tmp/fake/nodone.T-A"; : > "$tmp/fake/nodone.T-B"
    # One batch (emitted once both workers started): T-A escalates, then T-B's worker reports done.
    printf '%s,%s' "$(orca_msg escalation task-T-A m-e1)" "$(orca_msg worker_done task-T-B m-d1)" > "$tmp/fake/question"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10 > /dev/null
    # A lost worker_done leaves T-B to time out instead (subtask-timeout).
    assert_eq "orca-event-drain: worker_done after the escalation still processed" "failed|child-exited-incomplete" \
        "$(plan_cell "$tmp/queue.md" 2 8)|$(plan_cell "$tmp/queue.md" 2 9)"
    rm -rf "$tmp"
}

test_bg_failed_row_keeps_rows() {   # N1-265: a failed row must not hide a working row
    local tmp b_done c_launch; tmp=$(mktemp -d)
    mk_bg "$tmp" bgq "T-A:failed" "T-B:working done" "T-C:done"
    # Resume state: T-A (already a deferred retry, so it fails instead of deferring) and T-B in flight.
    n1_queue_row_status "$tmp/queue.md" 1 in-progress deferred-retry
    n1_queue_row_status "$tmp/queue.md" 2 in-progress
    printf '/n1:n1-start T-A\n' > "$tmp/fake/prompt.n1-bgq-T-A-1"; echo 00000001 > "$tmp/fake/id.n1-bgq-T-A-1"
    printf '/n1:n1-start T-B\n' > "$tmp/fake/prompt.n1-bgq-T-B-2"; echo 00000002 > "$tmp/fake/id.n1-bgq-T-B-2"
    echo 2 > "$tmp/fake/seq"   # new launches get ids after the seeded ones
    printf '| T-A | 2026-01-01T00:00:00Z | | | | 00000001 |\n| T-B | 2026-01-01T00:00:00Z | | | | 00000002 |\n' >> "$tmp/queue.md"
    run_bg_queue "$tmp" > /dev/null
    assert_eq "bg-drain: T-A failed" "failed" "$(plan_cell "$tmp/queue.md" 1 8)"
    b_done=$(line_of "$tmp/fake/events" "state n1-bgq-T-B-2 done"); c_launch=$(line_of "$tmp/fake/events" "launch n1-bgq-T-C-3")
    assert_eq "bg-drain: T-C launched only after T-B finished" "yes" \
        "$([ -n "$b_done" ] && [ -n "$c_launch" ] && [ "$c_launch" -gt "$b_done" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

test_runner_loops_fd3() {   # N1-265: row loops read a dedicated fd, so no child reading fd 0 can drain them
    local s="$REPO_ROOT/scripts/n1-queue-run.sh"
    assert_eq "loops-fd3: both row loops read fd 3" "2" \
        "$(grep -cF "done 3< <(n1_queue_pending_rows \"\$QUEUE\" 'in-progress|awaiting-human')" "$s" || true)"
    assert_eq "loops-fd3: both row loop reads use -u 3" "2" \
        "$(grep -cF "while IFS=\$'\\t' read -r -u 3 NUM TICKET REPO N1H MODEL STATUS; do" "$s" || true)"
    assert_eq "loops-fd3: event loop reads fd 3" "2" \
        "$(grep -cF -e 'done 3<<< "$EVS"' -e "while IFS=\$'\\t' read -r -u 3 TYPE TASK MSG MDISP EXTRA; do" "$s" || true)"
    assert_eq "loops-fd3: no row loop left on fd 0" "0" \
        "$(grep -cF "done < <(n1_queue_pending_rows \"\$QUEUE\" 'in-progress|awaiting-human')" "$s" || true)"
}

# N1-394. Bug caught: a "finished" stop notice for a worker whose row is already final (pr) left its owed slot held for
# the 180-minute expiry, so the next pending row never launched. The same notice for an in-progress row must change nothing.
stop_notice_slot_run() {   # <tmp> <step>: T-A (maxConcurrent 1, nodone, unverifiable worker) gets a finished stop notice on tick 3
    local tmp="$1"
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"; cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 600'
    wl_set "$tmp" "$(wl_row T-A running unverifiable)"
    # $2 = step; with "samepoll" T-A starts at implement and reaches pr on the same poll (tick 3) the notice arrives
    if [ "${2:-}" = samepoll ]; then echo implement > "$tmp/fake/step.T-A"; elif [ -n "${2:-}" ]; then echo "$2" > "$tmp/fake/step.T-A"; fi
    touch "$tmp/fake/nodone.T-A"
    orca_msg escalation task-T-A m-stop1 finished "Worker stopped without reporting" "Worker ended its turn" > "$tmp/fake/q.stop"
    printf 'cp "%s" "%s"\n' "$tmp/fake/q.stop" "$tmp/fake/question" > "$tmp/fake/at.3"
    if [ "${2:-}" = samepoll ]; then
        printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://x/pr/1\n' > "$tmp/fake/ov.pr"
        printf 'cp "%s" "%s/n1home/memory/T-A/overview.md"\n' "$tmp/fake/ov.pr" "$tmp" >> "$tmp/fake/at.3"
    fi
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > /dev/null
}

test_orca_stop_finished_releases_pr_slot() {
    local tmp; tmp=$(mktemp -d)
    stop_notice_slot_run "$tmp"
    assert_eq "orca-stop-slot: T-A is pr" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "orca-stop-slot: worker released" "1" "$(grep -c 'worker-release --dispatch d-T-A' "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-stop-slot: T-B launched" "1" "$(grep -c -- "--task task-T-B" "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-stop-slot: one worker_owed event for T-A with its reason (N1-478 AC3, N1-760)" \
        "T-A|worker stopped after its PR without CI/finish" \
        "$(jq -r 'select(.event == "worker_owed") | "\(.ticket)|\(.reason)"' "$tmp/events.jsonl")"
    assert_eq "orca-stop-slot: owed reason marker written" "worker stopped after its PR without CI/finish" "$(cat "$tmp/.owed-reason-T-A" 2>/dev/null)"
    rm -rf "$tmp"
}

# N1-760 AC2. Bug caught: a worker that ended its turn after its PR (review FAIL at the cap, no pin; list-adec24ba N1-722)
# was released by defer, but the runner kept waiting on it forever ("still running after their PR; not released").
test_orca_owed_released_to_human() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 1'
    wl_set "$tmp" "$(wl_row T-A running)"   # live: never settled by the expiry or the merged sweep, as in the incident
    touch "$tmp/fake/nodone.T-A"
    mkdir -p "$tmp/n1home/memory/T-A"; printf '### Verdict: FAIL\n' > "$tmp/n1home/memory/T-A/review.md"
    orca_msg escalation task-T-A m-stop1 finished "Worker stopped without reporting" "Worker ended its turn" > "$tmp/fake/q.stop"
    printf 'cp "%s" "%s"\n' "$tmp/fake/q.stop" "$tmp/fake/question" > "$tmp/fake/at.3"
    assert_eq "owed-human: runner exits after the bounded wait (was 143)" "0" "$(run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=16)"
    assert_eq "owed-human: event names the no-pin reason" "T-A|review FAIL, no reviewed-head pin" \
        "$(jq -r 'select(.event == "worker_owed") | "\(.ticket)|\(.reason)"' "$tmp/events.jsonl")"
    assert_eq "owed-human: notice says left for a human" "1" "$(grep -c 'owed row(s) left for a human' "$tmp/output.txt" || true)"
    assert_eq "owed-human: no 'still running' notice" "0" "$(grep -c 'still running after their PR' "$tmp/output.txt" || true)"
    assert_eq "owed-human: row stays pr" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    rm -rf "$tmp"
}

# N1-770 AC5. Bug caught: a subtask-timeout failed row (no PR) was reported "still running after their PR".
test_orca_owed_failed_notice_wording() {
    local tmp; tmp=$(mktemp -d)
    orca_resumed_row "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 1'
    wl_set "$tmp" "$(wl_row T-A running)"
    find "$tmp/n1home/memory/T-A" -type f -exec touch -d '2 hours ago' {} +   # idle: the timeout gate does not hold it
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=16 > /dev/null
    assert_eq "owed-failed: row failed" "failed|subtask-timeout" "$(plan_cell "$tmp/queue.md" 1 8)|$(plan_cell "$tmp/queue.md" 1 9)"
    assert_eq "owed-failed: notice says without a PR with the row status" "1" "$(grep -c 'still running without a PR (row failed)' "$tmp/output.txt" || true)"
    assert_eq "owed-failed: no 'after their PR' wording" "0" "$(grep -c 'after their PR' "$tmp/output.txt" || true)"
    rm -rf "$tmp"
}

# Same-tick race: the notice and the first pr observation land on one poll, so the row is still in-progress in the event loop.
test_orca_stop_finished_same_tick_releases() {
    local tmp; tmp=$(mktemp -d)
    stop_notice_slot_run "$tmp" samepoll
    assert_eq "orca-stop-same-tick: T-A is pr" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "orca-stop-same-tick: worker released" "1" "$(grep -c 'worker-release --dispatch d-T-A' "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-stop-same-tick: T-B launched" "1" "$(grep -c -- "--task task-T-B" "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
}

test_orca_stop_finished_keeps_in_progress() {
    local tmp; tmp=$(mktemp -d)
    stop_notice_slot_run "$tmp" implement
    assert_eq "orca-stop-slot: in-progress row unchanged" "in-progress" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "orca-stop-slot: no release" "0" "$(grep -c worker-release "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-stop-slot: T-B not launched" "0" "$(grep -c -- "--task task-T-B" "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-stop-slot: no worker_owed for an in-progress row" "0" "$(grep -c '"worker_owed"' "$tmp/events.jsonl" || true)"
    rm -rf "$tmp"
}

# N1-478 AC5. Bug caught: a PR the user merged while its worker was owed (after a "finished" stop notice) was recorded
# only at the ~180-minute owed expiry, so its Schedule successors waited and n1-finish (ticket close, follow-ups) never ran.
merged_sweep_run() {   # <tmp> <worker-list liveness verdict>: T-A pr (GitHub URL), stop notice and user merge on tick 3
    local tmp="$1"
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 600 | .autonomy.fullAuto = true | .finishWork.mergeOnFinish = true'
    wl_set "$tmp" "$(wl_row T-A running "$2")"
    touch "$tmp/fake/nodone.T-A"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    echo OPEN > "$tmp/fake/gh-state"
    echo o/r > "$tmp/fake/gh-repo"   # N1-609: reconcile checks the PR belongs to the row's repo, so fake gh must answer repo view
    orca_msg escalation task-T-A m-stop1 finished "Worker stopped without reporting" "Worker ended its turn" > "$tmp/fake/q.stop"
    printf 'cp "%s" "%s"; echo MERGED > "%s"\n' "$tmp/fake/q.stop" "$tmp/fake/question" "$tmp/fake/gh-state" > "$tmp/fake/at.3"
    # $3 = idle (ticket memory old) or active (a resumed worker keeps writing it, so it is fresh)
    mkdir -p "$tmp/n1home/memory/T-A"; echo x >> "$tmp/n1home/memory/T-A/notes.md"
    # (aged on tick 3: worker-start writes the overview at launch)
    [ "${3:-}" = active ] || [ "${3:-}" = finished ] || [ "${3:-}" = midfinish ] || printf "find '%s' -type f -exec touch -d '2 hours ago' {} +\n" "$tmp/n1home/memory/T-A" >> "$tmp/fake/at.3"
    # beacon: memory aged, only a fresh progress beacon (re-written by the at.* hooks) shows activity
    # N1-725: finished = finish ran outside the runner (Step 6 wrote ## Finish and step: done); midfinish = 03b Delivery lines only
    [ "${3:-}" != finished ] || printf -- '---\nstep: done\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n## Finish\n' > "$tmp/fake/overview.T-A"
    [ "${3:-}" != midfinish ] || printf '## Finish\n- **Delivery:** x\n' >> "$tmp/fake/overview.T-A"
    [ "${3:-}" != beacon ] || for i in 3 4 5 6 7 8; do printf "printf '%%s\\tci\\n' \"\$(date +%%s)\" > '%s/.hb-T-A'\n" "$tmp" >> "$tmp/fake/at.$i"; done
    [ -z "${4:-}" ] || printf 'old-run\n%s\n' "$4" > "$tmp/.chained-T-A"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > "$tmp/rc"   # runner exit code
}

# Codex: a marker still pending (crash before the runner's -fin launch was confirmed) must not suppress the owed finish;
# a launched one means -fin ran, so the sweep falls back to n1-clean.
test_orca_merged_sweep_marker_state() {
    local tmp st; for st in pending launched; do
        tmp=$(mktemp -d); merged_sweep_run "$tmp" unverifiable idle "$st"
        assert_eq "merged-sweep marker $st: mfin|clean" "$([ "$st" = pending ] && echo '1|0' || echo '0|1')" \
            "$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-mfin')|$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-clean')"
        rm -rf "$tmp"
    done
}

test_orca_merged_sweep_settles() {
    local tmp; tmp=$(mktemp -d)
    merged_sweep_run "$tmp" unverifiable idle
    assert_eq "merged-sweep: recorded merged" "merged" \
        "$(jq -r 'select(.event == "ticket_finished" and .ticket == "T-A") | .outcome' "$tmp/events.jsonl" | tail -1)"
    assert_eq "merged-sweep: n1-finish launched once, no n1-clean" "1|0" \
        "$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-mfin')|$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-clean')"
    assert_eq "merged-sweep: finish marker carries the run id" "yes" "$([ -s "$tmp/.finished-T-A" ] && echo yes || echo no)"
    rm -rf "$tmp"
}

test_orca_merged_sweep_skips_active_deferred() {   # N1-478 CR-1: released dispatch reads exited, worker still writes memory
    local tmp; tmp=$(mktemp -d)
    merged_sweep_run "$tmp" exited active
    # N1-481: the Done section's hand-merge reconcile (not the sweep) records the merge once the rest of the queue is done
    # and no chain launches, so only the Runs record changes; the resumed worker still runs its own finish.
    assert_eq "merged-sweep: resumed deferred worker not chained" "0|1" \
        "$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-mfin')|$(grep -c '"ticket_finished".*"merged"' "$tmp/events.jsonl" || true)"
    local out; out=$(cat "$tmp/output.txt")
    assert_eq "merged-sweep: Done reconcile recorded the merge" "yes" "$(grep -qF 'reconciled: T-A merged' <<< "$out" && echo yes || echo no)"
    assert_eq "merged-sweep: sweep did not settle the owed worker" "no" "$(grep -qF 'PR merged while its worker is owed: settling' <<< "$out" && echo yes || echo no)"
    rm -rf "$tmp"
}

test_orca_merged_sweep_skips_beaconing_deferred() {   # N1-478 CR-1: a fresh beacon alone protects a deferred worker
    local tmp; tmp=$(mktemp -d)
    merged_sweep_run "$tmp" unverifiable beacon
    assert_eq "merged-sweep: beaconing deferred worker not settled" "0|0" \
        "$(grep -c '"ticket_finished".*"merged"' "$tmp/events.jsonl" || true)|$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-mfin')"
    rm -rf "$tmp"
}

# N1-725. Bug caught: a deferred row whose finish ran outside the runner (## Finish in the overview) waited out the
# activity window, so the runner never exited. Fresh memory + ## Finish must settle it as merged, without a second finish.
test_orca_merged_sweep_settles_finished_deferred() {
    local tmp; tmp=$(mktemp -d)
    # unverifiable liveness keeps the owed row off the expiry path; row T-B stays pending so the runner cannot exit early (TQ-1)
    merged_sweep_run "$tmp" unverifiable finished
    assert_eq "merged-sweep finished: recorded merged" "merged" \
        "$(jq -r 'select(.event == "ticket_finished" and .ticket == "T-A") | .outcome' "$tmp/events.jsonl" | tail -1)"
    assert_eq "merged-sweep finished: no mfin launch, no finish marker" "0|no" \
        "$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-mfin')|$([ -e "$tmp/.finished-T-A" ] && echo yes || echo no)"
    assert_eq "merged-sweep finished: settled by the sweep" "yes" \
        "$(grep -qF 'PR merged while its worker is owed: settling' "$tmp/output.txt" && echo yes || echo no)"
    assert_eq "merged-sweep finished: runner exited 0" "0" "$(cat "$tmp/rc")"
    rm -rf "$tmp"
}

# N1-725 CR-1. Bug caught: 03b writes ## Finish Delivery lines mid-finish; without step: done the sweep must still wait out the window.
test_orca_merged_sweep_skips_midfinish_deferred() {
    local tmp; tmp=$(mktemp -d)
    merged_sweep_run "$tmp" unverifiable midfinish
    assert_eq "merged-sweep midfinish: not settled by the sweep" "no" \
        "$(grep -qF 'PR merged while its worker is owed: settling' "$tmp/output.txt" && echo yes || echo no)"
    assert_eq "merged-sweep midfinish: no mfin launch" "0" "$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-mfin')"
    rm -rf "$tmp"
}

# N1-674 AC3. Bug caught: an owed pr row whose worker idled after its PR with no stop notice (VEL-3834, queue
# list-3544d7a8: PR at 23:57, slot held until 08:52) kept its slot, because orca_merged_sweep skips live workers.
idle_owed_run() {   # <tmp> <idle|beacon|active|nohb|ask>: T-A pr, worker live, no worker_done; T-B pending; maxConcurrent 1
    local tmp="$1"
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.stallMinutes = 1 | .queue.subtaskTimeoutMinutes = 600'
    wl_set "$tmp" "$(wl_row T-A running)"
    touch "$tmp/fake/nodone.T-A"
    mkdir -p "$tmp/n1home/memory/T-A"
    printf '%s\tpr\n' "$(( $(date +%s) - 7200 ))" > "$tmp/fake/hb.old"
    case "$2" in
        idle|active|ask) printf 'cp "%s" "%s/.hb-T-A"\n' "$tmp/fake/hb.old" "$tmp" >> "$tmp/fake/at.3" ;;
        nobeacon) printf 'cp "%s" "%s/.hb-T-A"\n' "$tmp/fake/hb.old" "$tmp" >> "$tmp/fake/at.6" ;;
        beacon) local i; for i in 3 4 5 6 7 8; do printf "printf '%%s\\tci\\n' \"\$(date +%%s)\" > '%s/.hb-T-A'\n" "$tmp" >> "$tmp/fake/at.$i"; done ;;
    esac
    # N1-727 D4: ask: the worker asked a question after its PR (runner parked .ask-T-A); it waits idle for the answer.
    [ "$2" != ask ] || printf 'touch "%s/.ask-T-A"\n' "$tmp" >> "$tmp/fake/at.3"
    # active: ticket memory stays fresh (worker-start wrote the overview at launch); every other case ages it.
    [ "$2" = active ] || printf "find '%s' -type f -exec touch -d '2 hours ago' {} +\n" "$tmp/n1home/memory/T-A" >> "$tmp/fake/at.3"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > /dev/null
}

test_orca_idle_owed_releases_slot() {
    local tmp c
    tmp=$(mktemp -d); idle_owed_run "$tmp" idle
    assert_eq "idle-owed: T-A stays pr" "pr" "$(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "idle-owed: worker released once (deferred, not re-settled)" "1" "$(grep -c 'worker-release --dispatch d-T-A' "$tmp/fake/orca-calls" || true)"
    assert_eq "idle-owed: T-B launched" "1" "$(grep -c -- "--task task-T-B" "$tmp/fake/orca-calls" || true)"
    assert_eq "idle-owed: settled by defer (task kept owed)" "yes" "$([ -e "$tmp/.deferred-task-T-A" ] && echo yes || echo no)"
    assert_eq "idle-owed: logged" "1" "$(grep -c 'T-A idle after its PR' "$tmp/output.txt" || true)"
    rm -rf "$tmp"
    # CR-1: no beacon after finalize: a baseline starts the window at first sight; once it elapses the slot is released.
    tmp=$(mktemp -d); idle_owed_run "$tmp" nobeacon
    assert_eq "idle-owed nobeacon: released after the window" "1" "$(grep -c 'worker-release --dispatch d-T-A' "$tmp/fake/orca-calls" || true)"
    rm -rf "$tmp"
    for c in beacon active nohb ask; do
        tmp=$(mktemp -d); idle_owed_run "$tmp" "$c"
        assert_eq "idle-owed $c: worker not released" "0" "$(grep -c 'worker-release --dispatch d-T-A' "$tmp/fake/orca-calls" || true)"
        assert_eq "idle-owed $c: T-B waits" "0" "$(grep -c -- "--task task-T-B" "$tmp/fake/orca-calls" || true)"
        [ "$c" != nohb ] || assert_eq "idle-owed nohb: baseline written at first sight" "yes" "$([ -s "$tmp/.hb-T-A" ] && echo yes || echo no)"
        rm -rf "$tmp"
    done
}

# N1-422 AC1/AC5. Bug caught: a "finished" stop notice (the worker only ended a turn) chained n1-finish against the
# live worker; the finish hit the moved head and raised a false "needs you". The notice now only frees the slot; the
# worker's later worker_done (after it merged its own PR) settles the row, with no chained finish, even when the
# released dispatch reads exited/done in the worker list on the next tick.
test_orca_stop_notice_then_resume_no_chain() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true | .queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 600'
    wl_set "$tmp" "$(wl_row T-A running unverifiable)"
    echo OPEN > "$tmp/fake/gh-state"; touch "$tmp/fake/nodone.T-A"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    orca_msg escalation task-T-A m-stop1 finished "Worker stopped without reporting" "Worker ended its turn" > "$tmp/fake/q.stop"
    printf 'cp "%s" "%s"\n' "$tmp/fake/q.stop" "$tmp/fake/question" > "$tmp/fake/at.3"
    # Tick 4: the released dispatch now reads exited/done in the worker list (as real Orca rows do); a resuming worker must not be chained.
    wl_set "$tmp" "$(wl_row T-A released)"; cp "$tmp/fake/workers.json" "$tmp/fake/workers.released"
    wl_set "$tmp" "$(wl_row T-A running unverifiable)"
    printf 'cp "%s" "%s"\n' "$tmp/fake/workers.released" "$tmp/fake/workers.json" > "$tmp/fake/at.4"
    # Tick 5: the worker resumed, merged its own PR and now reports done.
    printf 'echo MERGED > "%s"; rm -f "%s"\n' "$tmp/fake/gh-state" "$tmp/fake/nodone.T-A" > "$tmp/fake/at.5"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=10 > /dev/null
    assert_eq "orca-stop-resume: no chained n1-finish" "0" "$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-fin')"
    assert_eq "orca-stop-resume: released by the notice and by worker_done" "2" \
        "$(grep -c 'worker-release --dispatch d-T-A' "$tmp/fake/orca-calls" || true)"
    assert_eq "orca-stop-resume: Runs outcome merged" "merged" "$(runs_outcome "$tmp/queue.md" T-A)"
    assert_eq "orca-stop-resume: merged recorded once" "1" \
        "$(jq -r 'select(.event == "ticket_finished" and .outcome == "merged" and .ticket == "T-A") | .ticket' "$tmp/events.jsonl" | wc -l | tr -d ' ')"
    rm -rf "$tmp"
}

# N1-422 review. Bug caught: DEFERRED lived only in memory, so after a runner restart a released dispatch reading
# exited/done passed the settlement guard and chained n1-finish while the worker could still resume.
test_orca_stop_notice_deferral_survives_restart() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true | .queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 600'
    wl_set "$tmp" "$(wl_row T-A running unverifiable)"
    echo OPEN > "$tmp/fake/gh-state"; touch "$tmp/fake/nodone.T-A"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    orca_msg escalation task-T-A m-stop1 finished "Worker stopped without reporting" "Worker ended its turn" > "$tmp/fake/q.stop"
    printf 'cp "%s" "%s"\n' "$tmp/fake/q.stop" "$tmp/fake/question" > "$tmp/fake/at.3"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=4 > /dev/null
    assert_eq "orca-defer-restart: marker persisted" "1" "$(ls "$tmp"/.deferred-* 2>/dev/null | wc -l | tr -d ' ')"
    rm -f "$tmp/fake/at.3"
    wl_set "$tmp" "$(wl_row T-A released)"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=4 > /dev/null
    assert_eq "orca-defer-restart: no chained n1-finish" "0" "$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-fin')"
    rm -rf "$tmp"
}


# N1-617 AC2: Orca backend; the row is staged mid-run (on the 2nd inbox check) while T-A is in flight.
# Bugs caught: the Orca loop never applies the spool mid-run; the added row is never launched.
test_add_orca_pickup() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"; cfg_set "$tmp" '.queue.maxConcurrent = 2 | .queue.subtaskTimeoutMinutes = 600'
    wl_set "$tmp" "$(wl_row T-A running)"; touch "$tmp/fake/nodone.T-A"
    printf 'mkdir -p "%s/.add"; printf "Fix T-2\\t%s\\t%s\\tsonnet\\t\\t\\t\\t\\t\\t\\n" > "%s/.add/T-2.row"\n' \
        "$tmp" "$tmp" "$tmp/n1home" "$tmp" > "$tmp/fake/at.2"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 > /dev/null
    assert_eq "add-orca: T-2 appended as #2" "T-2" "$(plan_cell "$tmp/queue.md" 2 3)"
    assert_eq "add-orca: T-2 worker started" "yes" "$([ "$(grep -c -- '--task task-T-2' "$tmp/fake/orca-calls" || true)" -ge 1 ] && echo yes || echo no)"
    assert_eq "add-orca: ticket_added recorded" "T-2" "$(jq -r 'select(.event == "ticket_added") | .ticket' "$tmp/events.jsonl")"
    rm -rf "$tmp"
}

# N1-676 AC2. Bug caught: a user merge of a pr row whose worker Orca still reported live was never reported: the owed
# sweep skips live workers, so the queue session learned of it only at settle or the owed expiry.
test_merge_poll_live_worker() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 2 | .queue.subtaskTimeoutMinutes = 600'
    wl_set "$tmp" "$(wl_row T-A running)"   # wl_row running = live worker
    touch "$tmp/fake/nodone.T-A"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    echo MERGED > "$tmp/fake/gh-state"; echo o/r > "$tmp/fake/gh-repo"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=6 N1_QUEUE_TEST_MERGE_POLL_SECS=0 > /dev/null
    assert_eq "merge-poll: exactly one merged event across polls" "1" \
        "$(jq -cR 'fromjson? | select(.event == "ticket_finished" and .ticket == "T-A" and .outcome == "merged")' "$tmp/events.jsonl" | wc -l | tr -d ' ')"
    assert_eq "merge-poll: event only, Runs outcome untouched" "pr" "$(_n1_queue_run_outcome "$tmp/queue.md" T-A)"
    assert_eq "merge-poll: live worker not chained" "0" "$(count_x "$tmp/fake/events" 'launch n1-oq-T-A-1-mfin')"
    assert_eq "merge-poll: runner log line" "1" "$(grep -c 'T-A PR merged (merge poll)' "$tmp/output.txt" || true)"
    rm -rf "$tmp"
}

# N1-624 SEC-1 (CWE-345). Bug caught: the merge poll reported merged for another ticket's MERGED PR in the same repo.
test_merge_poll_other_ticket_pr() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 2 | .queue.subtaskTimeoutMinutes = 600'
    wl_set "$tmp" "$(wl_row T-A running)"
    touch "$tmp/fake/nodone.T-A"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    echo MERGED > "$tmp/fake/gh-state"; echo o/r > "$tmp/fake/gh-repo"; echo u/T-B > "$tmp/fake/gh-headref.7"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=6 N1_QUEUE_TEST_MERGE_POLL_SECS=0 > /dev/null
    assert_eq "merge-poll other-ticket: no merged event" "0" \
        "$(jq -cR 'fromjson? | select(.event == "ticket_finished" and .ticket == "T-A" and .outcome == "merged")' "$tmp/events.jsonl" | wc -l | tr -d ' ')"
    assert_eq "merge-poll other-ticket: no runner log line" "0" "$(grep -c 'T-A PR merged (merge poll)' "$tmp/output.txt" || true)"
    rm -rf "$tmp"
}

# N1-676 review. Bug caught: a failing repo lookup (gh outage) left the merge poll timer unadvanced, so every tick
# re-ran the ~96 s lookup for every pr row and starved the runner loop.
test_merge_poll_repo_fail_advances_timer() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"; mk_orca "$tmp"   # one pr row: one pass is exactly 3 repo-view attempts
    cfg_set "$tmp" '.queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 600'
    wl_set "$tmp" "$(wl_row T-A running)"; touch "$tmp/fake/nodone.T-A"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    echo MERGED > "$tmp/fake/gh-state"; echo 99 > "$tmp/fake/gh-repo-fail"   # every repo view fails
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=4 > /dev/null
    assert_eq "merge-poll repo-fail: one lookup (3 attempts) across ticks" "3" "$(cat "$tmp/fake/gh-repo-n" 2>/dev/null || echo 0)"
    rm -rf "$tmp"
}

# N1-676 review CR-1. Bug caught: the poll took the overview pr_url without the run attestation, so a PR stamped by an
# older run was recorded merged (and the later attested event was then dropped by the run+ticket dedupe).
test_merge_poll_unattested_url() {
    local body; body=$(sed -n '/^pr_merge_poll() {/,/^}/p' "$REPO_ROOT/scripts/n1-queue-run.sh")
    # The attestation needs a run-stamped overview that finalize overwrites in the fake, so the wiring is asserted.
    assert_eq "merge-poll unattested: URL from n1_queue_attested_pr" "1" "$(grep -c 'n1_queue_attested_pr "\$QUEUE" "\$T" "\$N1H"' <<< "$body" || true)"
    assert_eq "merge-poll unattested: not the raw overview pr_url" "0" "$(grep -c 'n1_queue_child_pr_url' <<< "$body" || true)"
}

# N1-676 review CR-2/CX-1. Bug caught: the repo lookup was repeated for every pr row, so a gh outage blocked the pass
# for rows x 96 s.
test_merge_poll_repo_fail_two_rows() {
    local tmp; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.queue.maxConcurrent = 2 | .queue.subtaskTimeoutMinutes = 600'
    wl_set "$tmp" "$(wl_row T-A running)" "$(wl_row T-B running)"; touch "$tmp/fake/nodone.T-A" "$tmp/fake/nodone.T-B"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/fake/overview.T-A"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/8\n' > "$tmp/fake/overview.T-B"
    echo MERGED > "$tmp/fake/gh-state"; echo 99 > "$tmp/fake/gh-repo-fail"
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=4 > /dev/null
    assert_eq "merge-poll repo-fail two rows: one lookup (3 attempts)" "3" "$(cat "$tmp/fake/gh-repo-n" 2>/dev/null || echo 0)"
    rm -rf "$tmp"
}

# N1-768 fixture <tmp> <gh-state>: T-1 at pr with its PR on the Runs row, not owed (no overview, no sentinel); T-2 after
# T-1; merge mode on (fullAuto + mergeOnFinish), so T-2 waits for T-1's Runs Outcome merged. The merge poll only logs,
# so nothing records T-1's merge before the 60 s bounded wait (subtaskTimeoutMinutes = 1) runs out; N1_QUEUE_TEST_MAX_TICKS=8 leaves ticks to launch T-2 after the recorded merge.
gated_expiry_fixture() {
    local tmp="$1"
    mk_bg "$tmp" oq "T-1:done" "T-2:done"; mk_orca "$tmp"
    cfg_set "$tmp" '.autonomy.fullAuto = true | .finishWork.mergeOnFinish = true | .queue.maxConcurrent = 1 | .queue.subtaskTimeoutMinutes = 1'
    sed -i 's/^## Runs$/## Schedule\n| Ticket | After |\n|--------|-------|\n| T-2 | T-1 |\n\n## Runs/' "$tmp/queue.md"
    n1_queue_row_status "$tmp/queue.md" 1 pr
    echo "| T-1 | 2026-12-10T00:00:00Z | 0 | pr | https://github.com/o/r/pull/7 | orca:task-T-1/d-T-1 |" >> "$tmp/queue.md"
    echo "$2" > "$tmp/fake/gh-state"; echo o/r > "$tmp/fake/gh-repo"
}

# N1-768 AC1. Bug caught: the bounded wait ran out and the gated successor was skipped "blocker not merged" although its
# predecessor's PR was merged by hand (list-adec24ba N1-723/N1-724): the merge was only logged, never recorded.
test_gated_expiry_merged_predecessor_launches() {
    local tmp; tmp=$(mktemp -d)
    gated_expiry_fixture "$tmp" MERGED
    run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 N1_QUEUE_TEST_MERGE_POLL_SECS=0 > /dev/null
    assert_eq "gated-expiry merged: predecessor merge recorded" "merged" "$(_n1_queue_run_outcome "$tmp/queue.md" T-1)"
    assert_eq "gated-expiry merged: default-branch sync ran (fails in the non-git fixture, recorded on the row)" "finish:sync-failed" "$(plan_cell "$tmp/queue.md" 1 9)"
    assert_eq "gated-expiry merged: successor launched" "1" "$(grep -cx 'task-T-2' "$tmp/fake/started" 2>/dev/null || echo 0)"
    assert_eq "gated-expiry merged: successor not skipped" "no" "$([ "$(plan_cell "$tmp/queue.md" 2 8)" = skip ] && echo yes || echo no)"
    assert_eq "gated-expiry merged: nothing expired" "0" "$(grep -c 'held rows expired' "$tmp/output.txt" || true)"
    rm -rf "$tmp"
}

# N1-768 AC3. Bug caught (regression guard): a predecessor whose PR is really open must still expire its successor.
test_gated_expiry_open_predecessor_skips() {
    local tmp; tmp=$(mktemp -d)
    gated_expiry_fixture "$tmp" OPEN
    assert_eq "gated-expiry open: runner exits after the bounded wait" "0" \
        "$(run_orca_queue "$tmp" N1_QUEUE_TEST_MAX_TICKS=8 N1_QUEUE_TEST_MERGE_POLL_SECS=0)"
    assert_eq "gated-expiry open: successor skipped" "skip" "$(plan_cell "$tmp/queue.md" 2 8)"
    assert_eq "gated-expiry open: reason names the open predecessor" \
        "predecessor T-1 not released (not at PR or not merged)" "$(plan_cell "$tmp/queue.md" 2 9)"
    assert_eq "gated-expiry open: successor never launched" "0" "$(grep -cx 'task-T-2' "$tmp/fake/started" 2>/dev/null || echo 0)"
    assert_eq "gated-expiry open: Runs outcome unchanged" "pr" "$(_n1_queue_run_outcome "$tmp/queue.md" T-1)"
    rm -rf "$tmp"
}

n1_only_filter
test_orca_owed_holds_slot
test_orca_failed_row_keeps_slots
test_orca_event_drain_keeps_events
test_bg_failed_row_keeps_rows
test_runner_loops_fd3
test_orca_stop_finished_releases_pr_slot
test_orca_stop_finished_same_tick_releases
test_orca_stop_finished_keeps_in_progress
test_orca_owed_released_to_human
test_orca_owed_failed_notice_wording
test_orca_stop_notice_then_resume_no_chain
test_orca_stop_notice_deferral_survives_restart
test_orca_slot_held_told
test_orca_merged_sweep_settles
test_orca_merged_sweep_marker_state
test_orca_merged_sweep_skips_active_deferred
test_orca_merged_sweep_skips_beaconing_deferred
test_orca_merged_sweep_settles_finished_deferred
test_orca_merged_sweep_skips_midfinish_deferred
test_orca_idle_owed_releases_slot
test_add_orca_pickup
test_merge_poll_live_worker
test_merge_poll_other_ticket_pr
test_merge_poll_repo_fail_advances_timer
test_merge_poll_unattested_url
test_merge_poll_repo_fail_two_rows
test_gated_expiry_merged_predecessor_launches
test_gated_expiry_open_predecessor_skips

echo "---"; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
