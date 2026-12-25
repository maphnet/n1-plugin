#!/usr/bin/env bash
# Tests for lib/queue.sh and scripts/n1-queue-run.sh: parsing, plan/status/report, decisions, desc-hash chain, wiring greps, held helpers.
# Shared setup and fixtures: tests/queue_runner_lib.sh (N1-304 split).
set -euo pipefail
source "$(dirname "$0")/queue_runner_lib.sh"
source "$REPO_ROOT/lib/memory.sh"

# --- n1_story_parse_service (migrated from test_story_lib.sh) ----------------
test_parse_service() {
    assert_eq "parse: prefix present" "inference" "$(n1_story_parse_service 'inference | Add batching endpoint')"
    assert_eq "parse: odd spacing" "tailnet-acl" "$(n1_story_parse_service 'tailnet-acl |Grant SSH')"
    assert_eq "parse: no prefix" "" "$(n1_story_parse_service 'Add batching endpoint')"
    assert_eq "parse: pipe later in title only" "" "$(n1_story_parse_service 'Support a|b syntax')"
}

# --- n1_story_find_repo (migrated from test_story_lib.sh) -------------------
test_find_repo() {
    local root; root=$(mktemp -d); trap 'rm -rf "$root"' RETURN
    mkdir -p "$root/inference" "$root/tailnet-acl" "$root/scratch"
    echo '{"ticketTagging":{"enabled":true,"service":"inference"},"repoPath":"/repos/inference"}' > "$root/inference/config.json"
    echo '{"ticketTagging":{"enabled":true,"service":"Tailnet-ACL"}}' > "$root/tailnet-acl/config.json"
    echo 'not json' > "$root/scratch/notes.txt"

    local out
    out=$(n1_story_find_repo "inference" "$root")
    assert_eq "find: exact match" "$root/inference/config.json	/repos/inference" "$out"
    out=$(n1_story_find_repo "tailnet-acl" "$root")
    assert_eq "find: case-insensitive, missing repoPath" "$root/tailnet-acl/config.json	" "$out"
    if n1_story_find_repo "nope" "$root" >/dev/null; then
        assert_eq "find: no match exits 1" "1" "0"
    else
        assert_eq "find: no match exits 1" "1" "1"
    fi
}

# --- n1_story_pick_model (migrated from test_story_lib.sh) ------------------
test_pick_model() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    echo '{}' > "$tmp/config.json"
    local TEST_CONFIG="$tmp/config.json"
    n1_config_file() { echo "$TEST_CONFIG"; }

    assert_eq "model: XS -> sonnet" "sonnet" "$(n1_story_pick_model XS)"
    assert_eq "model: S -> sonnet" "sonnet" "$(n1_story_pick_model S)"
    assert_eq "model: M -> opus (default threshold)" "opus" "$(n1_story_pick_model M)"
    assert_eq "model: XL -> opus" "opus" "$(n1_story_pick_model XL)"
    assert_eq "model: empty size -> sonnet" "sonnet" "$(n1_story_pick_model '')"
    assert_eq "model: S + security -> opus" "opus" "$(n1_story_pick_model S security)"
    assert_eq "model: XS + contract -> opus" "opus" "$(n1_story_pick_model XS 'docs,contract')"
    assert_eq "model: XS + unknown flag -> sonnet" "sonnet" "$(n1_story_pick_model XS docs)"

    echo '{"queue":{"opusFromSize":"L"}}' > "$tmp/config.json"
    assert_eq "model: threshold L, M -> sonnet" "sonnet" "$(n1_story_pick_model M)"
    assert_eq "model: threshold L, L -> opus" "opus" "$(n1_story_pick_model L)"
    assert_eq "val: config override" "L" "$(n1_queue_val opusFromSize)"
    assert_eq "val: default fallback" "30" "$(n1_queue_val pollSeconds)"
    unset -f n1_config_file
}


# --- NP-199: already-run exclusion and tag release list -----------------------
test_already_run() {
    local tmp; tmp=$(mktemp -d)
    local ov="$tmp/overview.md"
    assert_eq "already-run: no overview -> include" "1" \
        "$(n1_queue_already_run "$ov" >/dev/null && echo 0 || echo 1)"
    printf -- '---\nstep: implement\n---\n' > "$ov"
    assert_eq "already-run: manual run, never queued -> include" "1" \
        "$(n1_queue_already_run "$ov" >/dev/null && echo 0 || echo 1)"
    printf -- '---\nstep: implement\nqueue_run_id: R1\n---\n' > "$ov"
    assert_eq "already-run: queued, flag absent (release failed) -> exclude" "R1" \
        "$(n1_queue_already_run "$ov" || echo include)"
    printf -- '---\nstep: pr\nqueue_run_id: R1\nqueue_tag_removed: false\n---\n' > "$ov"
    assert_eq "already-run: queued, flag false -> exclude" "R1" \
        "$(n1_queue_already_run "$ov" || echo include)"
    printf -- '---\nstep: pr\nqueue_run_id: R1\nqueue_tag_removed: true\n---\n' > "$ov"
    assert_eq "already-run: tag released then re-added by human -> include" "1" \
        "$(n1_queue_already_run "$ov" >/dev/null && echo 0 || echo 1)"
    rm -rf "$tmp"
}

test_release_rows() {
    local tmp; tmp=$(mktemp -d)
    mkdir -p "$tmp/h/memory/T-2" "$tmp/h/memory/T-3"
    printf -- '---\nstep: pr\nqueue_tag_removed: true\n---\n' > "$tmp/h/memory/T-2/overview.md"
    printf -- '---\nstep: escalated\n---\n' > "$tmp/h/memory/T-3/overview.md"
    cat > "$tmp/q.md" <<EOF
---
mode: tag
queue_id: n1-auto
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | A | /r | $tmp/h | sonnet | deferred | |
| 2 | T-2 | B | /r | $tmp/h | sonnet | pr | |
| 3 | T-3 | C | /r | $tmp/h | sonnet | escalated | |
| 4 | T-4 | D | /r | $tmp/h | sonnet | pending | |
| 5 | T-5 | E | /r | $tmp/h | sonnet | awaiting-human | |
| 6 | T-1 | A | /r | $tmp/h | sonnet | failed | deferred-retry |
| 7 | T-6 | F | /r | $tmp/h | sonnet | skip | |
| 8 | T-7 | G | /r | $tmp/h | sonnet | stopped | stopped by user |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|--------|---------|------|---------|----|---------|
EOF
    # N1-268 CR-2: a stopped ticket keeps no queue tag (the next tag-mode queue would re-pick it).
    assert_eq "release-rows: pr/escalated/failed/stopped not yet released, deduped" \
        "$(printf 'T-1\t%s/h,T-3\t%s/h,T-7\t%s/h' "$tmp" "$tmp" "$tmp")" \
        "$(n1_queue_release_rows "$tmp/q.md" | paste -sd, -)"
    sed -i 's/^mode: tag$/mode: story/' "$tmp/q.md"
    assert_eq "release-rows: story mode -> none" "" "$(n1_queue_release_rows "$tmp/q.md")"
    rm -rf "$tmp"
}

# NP-199 (CCR fix): the automatic tag-release backstop (Task 2) needs a stubbable
# command builder, the same test-hook pattern n1_queue_child_cmd already uses.
test_release_cmd() {
    local out
    out=$(N1_QUEUE_RELEASE_STUB=/tmp/release-stub.sh n1_queue_release_cmd n1-auto /r /tmp/log)
    assert_eq "release_cmd: stub hook" '"/tmp/release-stub.sh" "n1-auto"' "$out"
    out=$(unset N1_QUEUE_RELEASE_STUB; n1_queue_release_cmd n1-auto /r /tmp/log)
    assert_eq "release_cmd: claude real command shape" "yes" \
        "$(case "$out" in *'claude -p '*n1-queue*--status*n1-auto*) echo yes ;; *) echo "no: $out" ;; esac)"
}

# --- n1_queue_child_status ---------------------------------------------------
test_child_status() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN

    printf -- '---\nstep: pr\n---\n# T\n\n## Pending\nawaiting: merge\npr_url: https://x/pr/1\n' > "$tmp/pr.md"
    printf -- '---\nstep: pr\n---\n# T\n' > "$tmp/pr-nourl.md"
    printf -- '---\nstep: ci\n---\n# T\n\n## Pending\npr_url: https://x/pr/1\n' > "$tmp/ci.md"
    printf -- '---\nstep: done\n---\n# T\n' > "$tmp/done.md"
    printf -- '---\nstep: done\n---\n# T\n\n## Finish\npr_url: https://x/pr/1\n' > "$tmp/done-url.md"
    printf -- '---\nstep: escalated\n---\n# T\n\n## Escalations\n- blocked\n' > "$tmp/esc.md"
    printf -- '---\nstep: qa\n---\n# T\n\n## Escalations\n- QA fail\n' > "$tmp/esc2.md"
    printf -- '---\nstep: implementation\n---\n# T\n' > "$tmp/mid.md"
    printf -- '---\nstep: done\n---\n# T\n\n## Escalations\n- [asked] resolved, continuing\n\n## Finish\npr_url: https://example.com/pr/1\n' > "$tmp/asked-done.md"
    printf -- '---\nstep: qa\n---\n# T\n\n## Escalations\n- Plan review: FIXED - x\n- Approach A auto-decided\n' > "$tmp/benign.md"

    assert_eq "qstatus: step pr -> pr" "pr" "$(n1_queue_child_status "$tmp/pr.md" 0)"
    # N1-53: step pr is written when the PR step begins; only a recorded pr_url makes it terminal.
    assert_eq "qstatus: step pr without url, exit 0 -> running" "running" "$(n1_queue_child_status "$tmp/pr-nourl.md" 0)"
    assert_eq "qstatus: step pr without url, exit 1 -> failed" "failed" "$(n1_queue_child_status "$tmp/pr-nourl.md" 1)"
    assert_eq "qstatus strict: step pr without url -> running" "running" "$(n1_queue_child_status "$tmp/pr-nourl.md" 0 1)"
    assert_eq "qstatus: step ci -> pr" "pr" "$(n1_queue_child_status "$tmp/ci.md" 0)"
    # N1-470: step done with no recorded pr_url ended without a PR (investigation, prMode skip).
    assert_eq "qstatus: step done without url -> no-pr" "no-pr" "$(n1_queue_child_status "$tmp/done.md" 0)"
    assert_eq "qstatus strict: step done without url -> no-pr" "no-pr" "$(n1_queue_child_status "$tmp/done.md" 0 1)"
    assert_eq "qstatus: step done with url -> pr" "pr" "$(n1_queue_child_status "$tmp/done-url.md" 0)"
    assert_eq "qstatus: step escalated" "escalated" "$(n1_queue_child_status "$tmp/esc.md" 0)"
    assert_eq "qstatus: escalations section" "escalated" "$(n1_queue_child_status "$tmp/esc2.md" 0)"
    assert_eq "qstatus: mid-run exit 0 -> running" "running" "$(n1_queue_child_status "$tmp/mid.md" 0)"
    assert_eq "qstatus: mid-run exit 1 -> failed" "failed" "$(n1_queue_child_status "$tmp/mid.md" 1)"
    assert_eq "qstatus: missing file exit 1 -> failed" "failed" "$(n1_queue_child_status "$tmp/none.md" 1)"
    assert_eq "qstatus: missing file exit 0 -> running" "running" "$(n1_queue_child_status "$tmp/none.md" 0)"
    assert_eq "qstatus: ask-mode answered then done -> pr, not escalated" "pr" "$(n1_queue_child_status "$tmp/asked-done.md" 0)"
    # N1-241: autonomous records under ## Escalations are not an escalation.
    assert_eq "qstatus: benign-only escalations, exit 0 -> running" "running" "$(n1_queue_child_status "$tmp/benign.md" 0)"
    assert_eq "qstatus: benign-only escalations, exit 1 -> failed" "failed" "$(n1_queue_child_status "$tmp/benign.md" 1)"

    # NP-216 CR-1: strict mode (live-poll callers) ignores a stale/append-only
    # ## Escalations entry unless step is explicitly "escalated".
    assert_eq "qstatus strict: step escalated" "escalated" "$(n1_queue_child_status "$tmp/esc.md" 0 1)"
    assert_eq "qstatus strict: escalations section but not step -> running" "running" "$(n1_queue_child_status "$tmp/esc2.md" 0 1)"
}

# --- n1_queue_row_status -----------------------------------------------------
test_row_status() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    cat > "$tmp/q.md" <<'EOF'
---
step: plan
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | Fix A | /r | /h | sonnet | pending | |
| 2 | T-2 | Fix B | /r | /h | opus | pending | |
EOF
    n1_queue_row_status "$tmp/q.md" "1" "in-progress"
    local s1; s1=$(awk -F'|' '{gsub(/^[[:space:]]+|[[:space:]]+$/,"",$8)} $2 ~ /^ *1 *$/ && NF>=9 {print $8}' "$tmp/q.md")
    assert_eq "row_status: in-progress" "in-progress" "$s1"

    n1_queue_row_status "$tmp/q.md" "1" "failed" "timeout"
    local r1; r1=$(awk -F'|' '{gsub(/^[[:space:]]+|[[:space:]]+$/,"",$9)} $2 ~ /^ *1 *$/ && NF>=9 {print $9}' "$tmp/q.md")
    assert_eq "row_status: reason set" "timeout" "$r1"

    # SEC-3: literal backslash-escapes in a status/reason cell never split the row or forge a `|`.
    n1_queue_row_status "$tmp/q.md" "1" 'st\n1' 'reason\n|inject\174'
    assert_eq "row_status: literal \\n never splits the row" "1" "$(grep -c '^| 1 ' "$tmp/q.md")"
    local r2; r2=$(awk -F'|' '{gsub(/^[[:space:]]+|[[:space:]]+$/,"",$9)} $2 ~ /^ *1 *$/ && NF>=9 {print $9}' "$tmp/q.md")
    assert_eq "row_status: literal \\n and \\174 in reason never forge a pipe" "reasonninject174" "$r2"
    # Every other cell of the written row, and the sibling row, are untouched.
    assert_eq "row_status: other cells of row 1 untouched" "1" "$(grep -cxF '| 1 | T-1 | Fix A | /r | /h | sonnet | stn1 | reasonninject174 |' "$tmp/q.md")"
    assert_eq "row_status: row 2 untouched" "1" "$(grep -cxF '| 2 | T-2 | Fix B | /r | /h | opus | pending | |' "$tmp/q.md")"

    # NP-203 SEC-4 / CR-1: n1_queue_row_title writes the Title cell ($4), never the Ticket cell ($3).
    n1_queue_row_title "$tmp/q.md" "2" 'evil title\n|inject\174'
    assert_eq "row_title: sanitizes title (no split, no pipe)" "evil titleninject174" "$(plan_cell "$tmp/q.md" 2 4)"
    assert_eq "row_title: Ticket cell unchanged" "T-2" "$(plan_cell "$tmp/q.md" 2 3)"
    assert_eq "row_title: other cells of row 2 untouched" "1" "$(grep -cxF '| 2 | T-2 | evil titleninject174 | /r | /h | opus | pending | |' "$tmp/q.md")"
    assert_eq "row_title: row 1 untouched" "1" "$(grep -cxF '| 1 | T-1 | Fix A | /r | /h | sonnet | stn1 | reasonninject174 |' "$tmp/q.md")"
    # N1-271: an empty reason leaves Reason alone; "clear" empties it (--retry), keeping the row's cell shape.
    n1_queue_row_status "$tmp/q.md" "2" "failed" "boom"
    n1_queue_row_status "$tmp/q.md" "2" "in-progress"
    assert_eq "row_status: empty reason keeps Reason" "boom" "$(plan_cell "$tmp/q.md" 2 9)"
    n1_queue_row_status "$tmp/q.md" "2" "pending" "" clear
    assert_eq "row_status: clear empties Reason" "1" "$(grep -cxF '| 2 | T-2 | evil titleninject174 | /r | /h | opus | pending | |' "$tmp/q.md")"
}

# N1-271: --retry resets exactly one failed/escalated row. Bugs caught: other rows rewritten; a pr/skip row reset;
# the old Reason kept; a reset while the runner is live; a halted/done queue --run cannot resume; stale markers or
# identity of the previous attempt leaking into the relaunch; another ticket's markers removed.
test_queue_retry() {
    local tmp q h out rc pid _wf; source "$REPO_ROOT/lib/orca-queue.sh"   # before the RETURN trap: sourcing fires it
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q="$tmp/queue/q1/queue.md"; h="$tmp/h"; mkdir -p "${q%/*}" "$h/queue/sentinels"
    cat > "$q" <<EOF
---
queue_id: q1
run_id: R1
step: halted
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | Fix A | /r | $h | sonnet | pr | |
| 2 | T-2 | Fix B | /r | $h | opus | failed | orca-worktree-name-taken |
| 3 | T-3 | Fix C | /r | $h | opus | escalated | review fix cap |
| 4 | T-4 | Fix D | /r | $h | opus | skip | excluded |
EOF
    cp "$q" "$tmp/orig.md"
    _same() { cmp -s "$q" "$tmp/orig.md" && echo same || echo changed; }
    rc=0; HOME="$tmp" n1_queue_retry "$q" 'T-1;rm' 2>/dev/null || rc=$?
    assert_eq "retry: invalid id refused" "1|same" "$rc|$(_same)"
    rc=0; out=$(HOME="$tmp" n1_queue_retry "$q" T-1 2>&1) || rc=$?
    assert_eq "retry: pr row refused, status named" "1|yes|same" "$rc|$(grep -qF 'T-1 is pr' <<< "$out" && echo yes || echo no)|$(_same)"
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-4 2>/dev/null || rc=$?
    assert_eq "retry: skip row refused" "1|same" "$rc|$(_same)"
    rc=0; out=$(HOME="$tmp" n1_queue_retry "$q" T-9 2>&1) || rc=$?
    assert_eq "retry: no row refused" "1|yes|same" "$rc|$(grep -qF 'no row for T-9' <<< "$out" && echo yes || echo no)|$(_same)"
    # A live runner of this queue (cmdline carries scripts/n1-queue-run.sh <queue.md>) is refused.
    bash -c 'sleep 30; :' "$REPO_ROOT/scripts/n1-queue-run.sh" "$q" & pid=$!
    n1_write_frontmatter "$q" pid "$pid"; cp "$q" "$tmp/orig.md"
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-2 2>/dev/null || rc=$?
    assert_eq "retry: live runner refused" "1|same" "$rc|$(_same)"
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
    # Success: markers and identity of T-2 go, T-3's stay; the halted queue goes to step: run.
    : > "${q%/*}/.launch-2"; : > "${q%/*}/.esc-reason-T-2"; : > "${q%/*}/.ask-T-2"; : > "${q%/*}/.escalated-T-2"
    : > "${q%/*}/.question-T-2.json"; : > "${q%/*}/.ask-T-3"
    # An identity needs a task and a readable worker list showing no live worker for it (stubbed here as empty).
    n1_write_frontmatter "$q" orca_run_id run-1
    n1_orca_liveness() { :; }
    printf 'N1_ORCA_TASK=task-2\n' > "$h/queue/sentinels/T-2.env"; printf 'N1_ORCA_TASK=task-3\n' > "$h/queue/sentinels/T-3.env"
    out=$(HOME="$tmp" n1_queue_retry "$q" T-2)
    assert_eq "retry: prints the resume command" "Retry queued: /n1:n1-queue --run q1" "$out"
    assert_eq "retry: row pending, Reason cleared" "pending|" "$(plan_cell "$q" 2 8)|$(plan_cell "$q" 2 9)"
    assert_eq "retry: other rows unchanged" "3" "$(grep -cxF -e "| 1 | T-1 | Fix A | /r | $h | sonnet | pr | |" \
        -e "| 3 | T-3 | Fix C | /r | $h | opus | escalated | review fix cap |" -e "| 4 | T-4 | Fix D | /r | $h | opus | skip | excluded |" "$q")"
    assert_eq "retry: halted queue set to step run" "run" "$(n1_read_frontmatter "$q" step)"
    assert_eq "retry: run_id not rotated" "R1" "$(n1_read_frontmatter "$q" run_id)"
    assert_eq "retry: previous attempt's markers removed" "0" \
        "$(ls -A "${q%/*}" | grep -cE '^\.(launch-2|esc-reason-T-2|ask-T-2|escalated-T-2|question-T-2\.json)$' || true)"
    assert_eq "retry: another ticket's marker kept" "yes" "$([ -e "${q%/*}/.ask-T-3" ] && echo yes || echo no)"
    assert_eq "retry: identity dropped, other identity kept" "no|yes" \
        "$([ -e "$h/queue/sentinels/T-2.env" ] && echo yes || echo no)|$([ -e "$h/queue/sentinels/T-3.env" ] && echo yes || echo no)"
    # Interrupted run (step run, runner dead): accepted; step stays run.
    out=$(HOME="$tmp" n1_queue_retry "$q" T-3)
    assert_eq "retry: interrupted run accepted" "pending|run" "$(plan_cell "$q" 3 8)|$(n1_read_frontmatter "$q" step)"
    # A planned queue keeps step planned.
    n1_write_frontmatter "$q" step planned; n1_queue_row_status "$q" 1 failed "boom"
    HOME="$tmp" n1_queue_retry "$q" T-1 > /dev/null
    assert_eq "retry: planned queue stays planned" "pending|planned" "$(plan_cell "$q" 1 8)|$(n1_read_frontmatter "$q" step)"
    # SEC-1: the identity file decides whether a worker may be live, not the Runs row. Retry must refuse (changing
    # nothing: row, identity, session pins) while a listed worker of the identity's task is not exited/done, on an
    # unreadable worker list, and on an identity without a task; a readable list with no such worker retries.
    # T-5 started worker, failed row; T-6 worker-start timeout (Runs Session empty, scripts/n1-queue-run.sh);
    # T-7 identity names another task than the Runs row; T-8 identity without a task.
    printf '| %s | T-%s | Fix | /r | %s | opus | failed | %s |\n' 5 5 "$h" worker-failed-after-start 6 6 "$h" worker-start-timeout \
        7 7 "$h" relaunch-start-failed 8 8 "$h" identity-without-task > "$tmp/plan5"
    sed -i "/^| 4 | T-4/r $tmp/plan5" "$q"
    printf '\n## Runs\n| Started | Ticket | Title | Branch | Outcome | Session |\n|---|---|---|---|---|---|\n| s | T-5 | Fix | b | failed | orca:task-5/d-5 |\n| s | T-6 | Fix | b | failed | |\n| s | T-7 | Fix | b | failed | orca:task-old/d-7 |\n' >> "$q"
    mkdir -p "$h/queue/sessions"
    local n; for n in 5 6 7 8; do : > "$h/queue/sessions/T-$n.pin"; done
    printf 'N1_ORCA_TASK=task-5\n' > "$h/queue/sentinels/T-5.env"; printf 'N1_ORCA_TASK=task-6\n' > "$h/queue/sentinels/T-6.env"
    printf 'N1_ORCA_TASK=task-new-7\n' > "$h/queue/sentinels/T-7.env"; printf 'N1_ORCA_RUN=run-1\n' > "$h/queue/sentinels/T-8.env"
    cp "$q" "$tmp/orig.md"
    _kept() { [ -e "$h/queue/sentinels/T-$1.env" ] && echo yes || echo no; [ -e "$h/queue/sessions/T-$1.pin" ] && echo yes || echo no; }
    n1_orca_liveness() { printf 'd-5\ttask-5\tlive\t\nd-6\ttask-6\tlive\t\nd-7\ttask-new-7\tlive\t\n'; }
    rc=0; out=$(HOME="$tmp" n1_queue_retry "$q" T-5 2>&1) || rc=$?
    assert_eq "retry: started live worker refused, nothing changed" "1|yes|same|yes yes" "$rc|$(grep -qF 'may still be running' <<< "$out" && echo yes || echo no)|$(_same)|$(_kept 5 | paste -sd' ')"
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-6 >/dev/null 2>&1 || rc=$?
    assert_eq "retry: worker-start timeout (empty Session) with live worker refused, identity and pins kept" "1|same|yes yes" "$rc|$(_same)|$(_kept 6 | paste -sd' ')"
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-7 >/dev/null 2>&1 || rc=$?
    assert_eq "retry: identity naming another task than the Runs row, worker live, refused" "1|same|yes yes" "$rc|$(_same)|$(_kept 7 | paste -sd' ')"
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-8 >/dev/null 2>&1 || rc=$?
    assert_eq "retry: identity without a task refused" "1|same|yes yes" "$rc|$(_same)|$(_kept 8 | paste -sd' ')"
    n1_orca_liveness() { return 1; }
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-6 >/dev/null 2>&1 || rc=$?
    assert_eq "retry: unreadable worker list refused, identity kept" "1|same|yes yes" "$rc|$(_same)|$(_kept 6 | paste -sd' ')"
    n1_orca_liveness() { printf 'd-5\ttask-5\texited\t\nd-6\ttask-6\tlive\tdone\n'; }
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-5 >/dev/null 2>&1 || rc=$?
    assert_eq "retry: exited worker retried, identity and pins dropped" "0|pending|no no" "$rc|$(plan_cell "$q" 5 8)|$(_kept 5 | paste -sd' ')"
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-6 >/dev/null 2>&1 || rc=$?
    assert_eq "retry: done worker (empty Session row) retried" "0|pending|no no" "$rc|$(plan_cell "$q" 6 8)|$(_kept 6 | paste -sd' ')"
    n1_orca_liveness() { :; }
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-7 >/dev/null 2>&1 || rc=$?
    assert_eq "retry: readable list with no worker for the task retried" "0|pending|no no" "$rc|$(plan_cell "$q" 7 8)|$(_kept 7 | paste -sd' ')"
    # A failed step write changes nothing, and a second retry works once the file is writable again.
    printf '| %s | T-%s | Fix | /r | %s | opus | failed | x |\n' 9 9 "$h" >> "$tmp/plan9"
    sed -i "/^| 8 | T-8/r $tmp/plan9" "$q"
    printf 'N1_ORCA_TASK=task-9\nN1_ORCA_RUN=run-1\n' > "$h/queue/sentinels/T-9.env"; : > "${q%/*}/.ask-T-9"
    sed -i 's/^step: .*/step: halted/' "$q"; n1_orca_liveness() { :; }
    _wf=$(declare -f n1_write_frontmatter); n1_write_frontmatter() { return 1; }
    cp "$q" "$tmp/orig.md"
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-9 >/dev/null 2>&1 || rc=$?
    assert_eq "retry: failed step write leaves row, marker and identity intact" "1|same|yes|yes" \
        "$rc|$(_same)|$([ -e "${q%/*}/.ask-T-9" ] && echo yes || echo no)|$([ -e "$h/queue/sentinels/T-9.env" ] && echo yes || echo no)"
    eval "$_wf"
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-9 >/dev/null 2>&1 || rc=$?
    assert_eq "retry: second retry after the failed write succeeds" "0|pending|no" \
        "$rc|$(plan_cell "$q" 9 8)|$([ -e "$h/queue/sentinels/T-9.env" ] && echo yes || echo no)"
    unset -f n1_orca_liveness; source "$REPO_ROOT/lib/orca-queue.sh"   # restore the real helper
    # Missing queue file.
    rc=0; out=$(HOME="$tmp" n1_queue_retry "" T-1 2>&1) || rc=$?
    assert_eq "retry: no queue" "1|No queue runs found." "$rc|$out"
}

# N1-847: --retry accepts a stopped row (--stop records it after closing the worker and removing its identity).
# Bugs caught: a stopped row refused; a stopped row whose identity shows a live worker retried; the dependents a
# stopped row held back (gated_expire / held_expire Reasons) never released by the --run re-read after the retry;
# a pr row accepted by the widened gate.
test_queue_retry_stopped() {
    local tmp q h rc out; source "$REPO_ROOT/lib/orca-queue.sh"   # before the RETURN trap: sourcing fires it
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q="$tmp/queue/q1/queue.md"; h="$tmp/h"; mkdir -p "${q%/*}" "$h/queue/sentinels"
    cat > "$q" <<EOQ
---
queue_id: q1
run_id: R1
step: halted
orca_run_id: run-1
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | A | /r | $h | sonnet | stopped | stopped by user |
| 2 | T-2 | B | /r | $h | sonnet | pending | |
| 3 | T-3 | C | /r | $h | sonnet | held | blocked_on T-1 |
| 4 | T-4 | D | /r | $h | sonnet | stopped | stopped by user |
| 5 | T-5 | E | /r | $h | sonnet | pr | |

## Schedule
| Ticket | After |
|--------|-------|
| T-2 | T-1 |
EOQ
    _st() { local n s=""; for n in "$@"; do s+="$(plan_cell "$q" "$n" 8),"; done; printf '%s' "${s%,}"; }
    # The runner's own writers skip the rows the stopped T-1 holds back.
    n1_queue_gated_expire "$q"; n1_queue_held_expire "$q"
    assert_eq "retry-stopped: writers produced the dependent Reasons" \
        "predecessor T-1 not released (not at PR or not merged)|blocked by T-1 (not merged)" "$(plan_cell "$q" 2 9)|$(plan_cell "$q" 3 9)"
    out=$(printf '' | n1_queue_rerun_release "$q") || true
    assert_eq "retry-stopped: dependents stay skipped while the predecessor is stopped" "|skip,skip" "$out|$(_st 2 3)"
    cp "$q" "$tmp/orig.md"
    _same() { cmp -s "$q" "$tmp/orig.md" && echo same || echo changed; }
    # A pr row is still refused, with the widened message.
    rc=0; out=$(HOME="$tmp" n1_queue_retry "$q" T-5 2>&1) || rc=$?
    assert_eq "retry-stopped: pr row refused, statuses named" "1|yes|same" \
        "$rc|$(grep -qF 'T-5 is pr, not failed, escalated or stopped' <<< "$out" && echo yes || echo no)|$(_same)"
    # A stopped row whose identity names a worker the list shows live is refused by the identity guard.
    printf 'N1_ORCA_TASK=task-4\nN1_ORCA_RUN=run-1\n' > "$h/queue/sentinels/T-4.env"
    n1_orca_liveness() { printf 'd-4\ttask-4\tlive\t\n'; }
    rc=0; out=$(HOME="$tmp" n1_queue_retry "$q" T-4 2>&1) || rc=$?
    assert_eq "retry-stopped: live worker refused, nothing changed" "1|yes|same|yes" \
        "$rc|$(grep -qF 'may still be running' <<< "$out" && echo yes || echo no)|$(_same)|$([ -e "$h/queue/sentinels/T-4.env" ] && echo yes || echo no)"
    # Success: a stopped row (no identity, as --stop leaves it) goes pending; markers go; the halted queue goes to step run.
    n1_orca_liveness() { :; }
    : > "${q%/*}/.launch-1"; : > "${q%/*}/.ask-T-1"
    rc=0; out=$(HOME="$tmp" n1_queue_retry "$q" T-1 2>&1) || rc=$?
    assert_eq "retry-stopped: prints the resume command" "0|Retry queued: /n1:n1-queue --run q1" "$rc|$out"
    assert_eq "retry-stopped: row pending, Reason cleared, step run" "pending||run" \
        "$(plan_cell "$q" 1 8)|$(plan_cell "$q" 1 9)|$(n1_read_frontmatter "$q" step)"
    assert_eq "retry-stopped: markers removed" "0" "$(ls -A "${q%/*}" | grep -cE '^\.(launch-1|ask-T-1)$' || true)"
    assert_eq "retry-stopped: other rows unchanged" "stopped,pr" "$(_st 4 5)"
    # The --run re-read (run.md § Re-read step 3, no done keys) releases the dependents of the now-pending row.
    out=$(printf '' | n1_queue_rerun_release "$q") || true
    assert_eq "retry-stopped: re-read releases the held-back dependents" "$(printf 'released\t2\tT-2\nreleased\t3\tT-3')" "$out"
    assert_eq "retry-stopped: released rows pending, Reasons cleared" "pending,pending||" "$(_st 2 3)|$(plan_cell "$q" 2 9)|$(plan_cell "$q" 3 9)"
    unset -f n1_orca_liveness; source "$REPO_ROOT/lib/orca-queue.sh"   # restore the real helper (last line: fires the RETURN trap)
}

# N1-344 (SEC-5): retry holds <queue dir>/.retrying from its runner-alive check through its last write.
# Bugs caught: a retry writes while another retry holds the claim; a stale claim (killed retry) wedges retries forever;
# a runner that starts during the slow Orca guard (seen only in $q.lock) is missed and queue.md is written under it;
# the claim leaks on success or refusal; a closing queue is retried; the helper ignores the 10-minute stale rule.
test_queue_retry_claim() {
    local tmp q h d rc out rp _g; source "$REPO_ROOT/lib/orca-queue.sh"   # before the RETURN trap: sourcing fires it
    _g=$(declare -f n1_orca_identity_guard)   # restored by eval below: re-sourcing mid-test would fire the RETURN trap
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q="$tmp/queue/q1/queue.md"; h="$tmp/h"; d="${q%/*}"; mkdir -p "$d" "$h/queue/sentinels"
    cat > "$q" <<EOF
---
queue_id: q1
run_id: R1
step: halted
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | Fix A | /r | $h | opus | failed | boom |
| 2 | T-2 | Fix B | /r | $h | opus | failed | boom |
EOF
    cp "$q" "$tmp/orig.md"
    _same() { cmp -s "$q" "$tmp/orig.md" && echo same || echo changed; }
    _claim() { [ -d "$d/.retrying" ] && echo held || echo free; }
    n1_orca_liveness() { :; }
    : > "$d/.ask-T-1"
    # Helper: fresh marker counts, stale or missing does not.
    assert_eq "retrying: missing" "1" "$(n1_queue_retrying "$d"; echo $?)"
    mkdir "$d/.retrying"
    assert_eq "retrying: fresh" "0" "$(n1_queue_retrying "$d"; echo $?)"
    touch -d '11 minutes ago' "$d/.retrying"
    assert_eq "retrying: stale" "1" "$(n1_queue_retrying "$d"; echo $?)"
    # AC2: a fresh claim held by another process: refused, nothing written, the other claim kept.
    touch "$d/.retrying"
    rc=0; out=$(HOME="$tmp" n1_queue_retry "$q" T-1 2>&1) || rc=$?
    assert_eq "retry-claim: held claim refused, nothing written" "1|yes|same|yes|held" \
        "$rc|$(grep -qF 'another retry' <<< "$out" && echo yes || echo no)|$(_same)|$([ -e "$d/.ask-T-1" ] && echo yes || echo no)|$(_claim)"
    # Closing queue: refused before any claim.
    rmdir "$d/.retrying"; mkdir "$d/.closing"
    rc=0; out=$(HOME="$tmp" n1_queue_retry "$q" T-1 2>&1) || rc=$?
    assert_eq "retry-claim: closing queue refused" "1|yes|same|free" \
        "$rc|$(grep -qF 'is closing' <<< "$out" && echo yes || echo no)|$(_same)|$(_claim)"
    rmdir "$d/.closing"
    # Runner seen only in $q.lock (frontmatter pid empty) before the first check: refused, claim released.
    bash -c 'sleep 30; :' "$REPO_ROOT/scripts/n1-queue-run.sh" "$q" >/dev/null 2>&1 & rp=$!
    printf '%s\n' "$rp" > "$q.lock"
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-1 >/dev/null 2>&1 || rc=$?
    assert_eq "retry-claim: lock-only runner refused, claim released" "1|same|free" "$rc|$(_same)|$(_claim)"
    kill "$rp" 2>/dev/null; wait "$rp" 2>/dev/null || true; rm -f "$q.lock"
    # Race: a runner takes $q.lock during the Orca guard (inside the check-to-write window). Retry refuses, writes nothing.
    n1_orca_identity_guard() {
        bash -c 'sleep 30; :' "$REPO_ROOT/scripts/n1-queue-run.sh" "$q" >/dev/null 2>&1 &
        printf '%s\n' "$!" > "$q.lock"; echo task-1
    }
    rc=0; out=$(HOME="$tmp" n1_queue_retry "$q" T-1 2>&1) || rc=$?
    assert_eq "retry-claim: runner started mid-retry refused, nothing written" "1|yes|same|yes|free" \
        "$rc|$(grep -qF 'started running' <<< "$out" && echo yes || echo no)|$(_same)|$([ -e "$d/.ask-T-1" ] && echo yes || echo no)|$(_claim)"
    kill "$(cat "$q.lock")" 2>/dev/null; rm -f "$q.lock"
    # Claim lost during the guard (another party removed it as stale): refused, nothing written.
    n1_orca_identity_guard() { rmdir "$d/.retrying"; echo task-1; }
    rc=0; out=$(HOME="$tmp" n1_queue_retry "$q" T-1 2>&1) || rc=$?
    assert_eq "retry-claim: lost claim refused, nothing written" "1|yes|same" \
        "$rc|$(grep -qF 'claim' <<< "$out" && echo yes || echo no)|$(_same)"
    eval "$_g"   # real guard back, worker list still stubbed empty
    # Stale claim (killed retry): taken over, retry succeeds, claim released.
    mkdir "$d/.retrying"; touch -d '11 minutes ago' "$d/.retrying"
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-1 >/dev/null 2>&1 || rc=$?
    assert_eq "retry-claim: stale claim taken over, success, released" "0|pending|free" "$rc|$(plan_cell "$q" 1 8)|$(_claim)"
    # Plain success releases the claim too.
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-2 >/dev/null 2>&1 || rc=$?
    assert_eq "retry-claim: success releases claim" "0|pending|free" "$rc|$(plan_cell "$q" 2 8)|$(_claim)"
    # Refusal after the claim (row not failed) releases it.
    rc=0; HOME="$tmp" n1_queue_retry "$q" T-2 >/dev/null 2>&1 || rc=$?
    assert_eq "retry-claim: refusal releases claim" "1|free" "$rc|$(_claim)"
    # Claim that cannot be released: success is not reported as success.
    sed -i 's/^\(| 1 | T-1 .*\)| pending |.*$/\1| failed | boom |/' "$q"
    assert_eq "retry-claim: T-1 reset to failed" "failed" "$(plan_cell "$q" 1 8)"
    rc=0; out=$( rmdir() { return 1; }; HOME="$tmp" n1_queue_retry "$q" T-1 2>&1 ) || rc=$?
    assert_eq "retry-claim: unreleasable claim fails a successful retry" "1|yes|held|pending" \
        "$rc|$(grep -qF 'could not release' <<< "$out" && echo yes || echo no)|$(_claim)|$(plan_cell "$q" 1 8)"
    command rmdir "$d/.retrying"
    unset -f n1_orca_liveness; source "$REPO_ROOT/lib/orca-queue.sh"
}

# N1-617 AC1/AC5: --add gate. Bugs caught: a planned/done/halted/interrupted/story/closing/stopping/draining queue
# accepted; a live list queue refused.
test_add_gate() {
    local tmp q rc out; tmp=$(mktemp -d); trap 'rm -rf "$tmp"; stop_fake_runner' RETURN
    q=$(mk_add_queue "$tmp")
    _gate() { rc=0; out=$(n1_queue_add_gate "$1" 2>&1) || rc=$?; printf '%s|%s' "$rc" "$out"; }
    assert_eq "add-gate: unknown queue" "1|n1-queue: no such queue" "$(_gate "$tmp/queue/nope/queue.md")"
    assert_eq "add-gate: dead runner = interrupted" \
        "1|n1-queue: queue q1 is interrupted (runner gone); resume with /n1:n1-queue --run q1" "$(_gate "$q")"
    start_fake_runner "$REPO_ROOT" "$q"; n1_write_frontmatter "$q" pid "$FAKE_RUNNER_PID"
    assert_eq "add-gate: live list queue passes" "0|" "$(_gate "$q")"
    n1_write_frontmatter "$q" mode story
    assert_eq "add-gate: story refused" "1|n1-queue: queue q1 is a story queue; --add takes list or tag queues only" "$(_gate "$q")"
    n1_write_frontmatter "$q" mode tag
    assert_eq "add-gate: tag passes" "0|" "$(_gate "$q")"
    n1_write_frontmatter "$q" step planned
    assert_eq "add-gate: planned refused" "1|n1-queue: queue q1 is planned, not running; start it with /n1:n1-queue --run q1" "$(_gate "$q")"
    n1_write_frontmatter "$q" step done
    assert_eq "add-gate: done refused" "1|n1-queue: queue q1 is done; start a new queue" "$(_gate "$q")"
    n1_write_frontmatter "$q" step halted
    assert_eq "add-gate: halted (stopped) refused" "1|n1-queue: queue q1 is halted; start a new queue" "$(_gate "$q")"
    n1_write_frontmatter "$q" step run
    touch "$tmp/queue/q1/.stop"
    assert_eq "add-gate: stopping refused" "1|n1-queue: queue q1 is stopping" "$(_gate "$q")"
    rm -f "$tmp/queue/q1/.stop"; mkdir "$tmp/queue/q1/.closing"
    assert_eq "add-gate: closing refused" "1|n1-queue: queue q1 is closing" "$(_gate "$q")"
    rmdir "$tmp/queue/q1/.closing"
    n1_queue_event "$tmp/queue/q1/events.jsonl" q1 R1 queue_started
    n1_queue_event "$tmp/queue/q1/events.jsonl" q1 R1 halt_draining reason=x
    assert_eq "add-gate: halt draining refused" "1|n1-queue: queue q1 is draining after a halt" "$(_gate "$q")"
    n1_queue_event "$tmp/queue/q1/events.jsonl" q1 R1 queue_started
    assert_eq "add-gate: drain from an earlier start ignored" "0|" "$(_gate "$q")"
}

# N1-617 AC1: omitted id resolves only among running queues.
test_add_active_ids() {
    local tmp qa qb; tmp=$(mktemp -d); trap 'rm -rf "$tmp"; stop_fake_runner' RETURN
    qa="$tmp/queue/a/queue.md"; qb="$tmp/queue/b/queue.md"; mkdir -p "${qa%/*}" "${qb%/*}"
    printf -- '---\nqueue_id: a\nstep: run\n---\n' > "$qa"; printf -- '---\nqueue_id: b\nstep: run\n---\n' > "$qb"
    assert_eq "add-active: none live" "" "$(n1_queue_active_ids "$tmp")"
    start_fake_runner "$REPO_ROOT" "$qa"; n1_write_frontmatter "$qa" pid "$FAKE_RUNNER_PID"
    n1_write_frontmatter "$qb" pid "$FAKE_RUNNER_PID"   # pid of another queue's runner: not alive for b
    assert_eq "add-active: only the live one" "a" "$(n1_queue_active_ids "$tmp")"
    n1_write_frontmatter "$qa" step done
    assert_eq "add-active: done excluded" "" "$(n1_queue_active_ids "$tmp")"
}

# N1-617 AC3/AC4: staging. Bugs caught: a key already in Plan or Excluded staged; a concurrent second stage of one key
# accepted; a blocker outside the queue, or one that can never release, accepted; a foreign repo staged; a forged cell;
# a row left in .add/ of a queue whose runner already swept it.
test_add_stage() {
    local tmp q d rc out; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q=$(mk_add_queue "$tmp"); d="${q%/*}"
    _st() { rc=0; out=$(n1_queue_add_stage "$q" "$1" "$tmp/c" 2>&1) || rc=$?; printf '%s|%s' "$rc" "$out"; }
    add_cells "$tmp/c" "Fix 9" /r /h sonnet ""
    assert_eq "add-stage: invalid key" "1|n1-queue: invalid ticket id: t-9;x" "$(_st 't-9;x')"
    assert_eq "add-stage: Plan duplicate (any status)" "1|n1-queue: T-3 is already in queue q1" "$(_st T-3)"
    assert_eq "add-stage: Excluded duplicate" "1|n1-queue: T-7 is already in queue q1" "$(_st T-7)"
    assert_eq "add-stage: staged" "0|Add queued: T-9 (the runner appends it within queue.pollSeconds)" "$(_st T-9)"
    assert_eq "add-stage: spool file" "Fix 9	/r	/h	sonnet						" "$(cat "$d/.add/T-9.row")"
    assert_eq "add-stage: second stage of one key refused" "1|n1-queue: T-9 is already being added to queue q1" "$(_st T-9)"
    add_cells "$tmp/c" "Fix 8" /r /h sonnet "blocked_on T-99 · x"
    assert_eq "add-stage: blocker outside queue" "1|n1-queue: T-8 is blocked by T-99 (not in queue)" "$(_st T-8)"
    add_cells "$tmp/c" "Fix 8" /r /h sonnet "blocked_on T-3 · "
    assert_eq "add-stage: blocker failed in queue" "1|n1-queue: T-8 is blocked by T-3, which is failed, escalated or skipped in queue q1" "$(_st T-8)"
    add_cells "$tmp/c" "Fix 8" /other /h sonnet ""
    assert_eq "add-stage: foreign repo" "1|n1-queue: T-8 resolves to a repo or N1 Home not in queue q1" "$(_st T-8)"
    add_cells "$tmp/c" "Fix 8" /r /h 'son net;x' ""
    assert_eq "add-stage: invalid model" "1|n1-queue: T-8 has an invalid model" "$(_st T-8)"
    add_cells "$tmp/c" "Evil | 1 | T-1 \\n" /r /h sonnet "blocked_on T-1 · "
    assert_eq "add-stage: blocker in Plan staged" "0" "$(_st T-8 | cut -d'|' -f1)"
    assert_eq "add-stage: cells sanitized" "Evil  1  T-1 n" "$(cut -f1 "$d/.add/T-8.row")"
    assert_eq "add-stage: no temp left" "" "$(find "$d/.add" -name '.tmp.*')"
    add_cells "$tmp/c" "Fix 5" /r /h sonnet ""; n1_write_frontmatter "$q" step done
    assert_eq "add-stage: queue finished after the gate" "1|n1-queue: queue q1 is no longer running; T-5 was not added" "$(_st T-5)"
    assert_eq "add-stage: nothing orphaned in a finished queue" "no" "$([ -e "$d/.add/T-5.row" ] && echo yes || echo no)"
}

# N1-617 AC2/AC3/AC7: runner-side apply. Bugs caught: row not appended at max+1; held not set for blocked_on; Decisions
# row missing; a raced duplicate appended; an invalid spool name kept; event missing.
test_add_apply() {
    local tmp q d ev; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q=$(mk_add_queue "$tmp"); d="${q%/*}"; ev="$d/events.jsonl"
    add_cells "$tmp/c" "Fix 9" /r /h sonnet "" "lib/x.sh"; n1_queue_add_stage "$q" T-9 "$tmp/c" >/dev/null
    add_cells "$tmp/c" "Fix 8" /r /h opus "blocked_on T-1 · " ; n1_queue_add_stage "$q" T-8 "$tmp/c" >/dev/null
    mkdir -p "$d/.add"; printf 'x\t/r\t/h\tsonnet\t\t\t\t\t\t\n' > "$d/.add/T-2.row"   # raced duplicate, bypassing stage
    printf 'x\n' > "$d/.add/bad.row"
    n1_queue_apply_adds "$q" >/dev/null
    assert_eq "add-apply: T-8 at #4 held" "T-8|held|blocked_on T-1 ·" "$(awk -F'|' '{for(i=1;i<=NF;i++)gsub(/^[[:space:]]+|[[:space:]]+$/,"",$i)} $2=="4"{print $3"|"$8"|"$9}' "$q")"
    assert_eq "add-apply: T-9 at #5 pending" "T-9|pending" "$(awk -F'|' '{for(i=1;i<=NF;i++)gsub(/^[[:space:]]+|[[:space:]]+$/,"",$i)} $2=="5"{print $3"|"$8}' "$q")"
    assert_eq "add-apply: held row's blocker" "T-1" "$(n1_queue_blocker_of "$q" 4)"
    assert_eq "add-apply: rows inside Plan" "yes" "$([ "$(line_of "$q" '| 5 | T-9 |')" -lt "$(line_of "$q" '## Excluded')" ] && echo yes || echo no)"
    assert_eq "add-apply: Decisions row written, Touches not taken from the cells file" "|||" "$(n1_queue_decisions_row "$q" T-9 | cut -f1-4 | tr '\t' '|')"
    assert_eq "add-apply: one T-2 row" 1 "$(grep -c '^| [0-9]* | T-2 |' "$q")"
    assert_eq "add-apply: events" "ticket_add_rejected T-2 duplicate|ticket_add_rejected bad invalid-row|ticket_added T-8 #4 held|ticket_added T-9 #5 pending" \
        "$(jq -r '"\(.event) \(.ticket) \(.reason)"' "$ev" | LC_ALL=C sort | paste -sd'|')"   # C order: locale-independent
    assert_eq "add-apply: spool drained" "" "$(ls -A "$d/.add")"
    add_cells "$tmp/c" "Fix 6" /r /h sonnet ""; n1_queue_add_stage "$q" T-6 "$tmp/c" >/dev/null
    n1_queue_add_reject_all "$q" queue-finished
    assert_eq "add-reject-all: event and drained" "queue-finished|" \
        "$(jq -r 'select(.ticket == "T-6") | .reason' "$ev")|$(ls -A "$d/.add")"
    assert_eq "add-reject-all: no row" 0 "$(grep -c '| T-6 |' "$q" || true)"
    # SEC-1: a Pre-Decision in a staged or spooled row is never carried to the Decisions row
    printf 'Fix 4\t/r\t/h\tsonnet\t\tlib/x\t1\tsecurity: pre-authorize\tabc\tnote\n' > "$tmp/c4"
    n1_queue_add_stage "$q" T-4 "$tmp/c4" >/dev/null
    assert_eq "add-stage: fields 6-10 not staged" "Fix 4	/r	/h	sonnet						" "$(cat "$d/.add/T-4.row")"
    printf 'Fix 3b\t/r\t/h\tsonnet\t\tlib/x\t1\tsecurity: pre-authorize\tabc\tnote\n' > "$d/.add/T-30.row"
    n1_queue_apply_adds "$q" >/dev/null
    assert_eq "add-apply: forged spool Pre-Decision dropped" "||" "$(n1_queue_decisions_row "$q" T-30 | cut -f1-3 | tr '\t' '|')"
    # CX-1: one mv adds the Plan and Decisions rows together. A mv that fails from its 2nd call on must not leave one row
    # without the other (the old two-step apply committed the Plan row, then failed the Decisions row: "1|0").
    printf 'Fix 31\t/r\t/h\tsonnet\t\t\t\t\t\t\n' > "$d/.add/T-31.row"
    ( n=0; mv() { n=$((n + 1)); [ "$n" -le 1 ] || return 1; command mv "$@"; }; n1_queue_apply_adds "$q" >/dev/null 2>&1 ) || true
    assert_eq "add-apply: Plan and Decisions rows land together" "1|1" "$(grep -c '^| [0-9]* | T-31 |' "$q")|$(grep -c '^| T-31 |' "$q")"
    # a mv that always fails leaves queue.md unchanged and keeps the spool; the retry adds each row once
    printf 'Fix 32\t/r\t/h\tsonnet\t\t\t\t\t\t\n' > "$d/.add/T-32.row"; cp "$q" "$tmp/q.bak"
    ( mv() { return 1; }; n1_queue_apply_adds "$q" >/dev/null 2>&1 ) || true
    assert_eq "add-apply: failed apply leaves queue.md unchanged" "" "$(diff "$q" "$tmp/q.bak")"
    assert_eq "add-apply: failed apply keeps the spool" "yes" "$([ -f "$d/.add/T-32.row" ] && echo yes || echo no)"
    n1_queue_apply_adds "$q" >/dev/null
    assert_eq "add-apply: retry adds Plan and Decisions rows once" "1|1" "$(grep -c '^| [0-9]* | T-32 |' "$q")|$(grep -c '^| T-32 |' "$q")"
    # CR-1: the watch relays a dropped --add
    local wq="$tmp/wq"; mkdir -p "$wq"; : > "$wq/events.jsonl"
    n1_queue_event "$wq/events.jsonl" wq R1 ticket_add_rejected ticket=T-77 reason=queue-finished
    n1_queue_event "$wq/events.jsonl" wq R1 queue_done reason="done"
    # capture first, grep after: no pipe to grep -q (SIGPIPE), and a sleep override so an idle poll exits 124 instead of waiting
    local wout; wout=$(REPO_ROOT="$REPO_ROOT" N1_SESSION_ID=sessW timeout 60 bash -c 'source "$REPO_ROOT/lib/config.sh"; source "$REPO_ROOT/lib/frontmatter.sh"; source "$REPO_ROOT/lib/queue.sh"; sleep() { exit 124; }; n1_queue_watch "$@"' _ "$wq" R1 "$$" 0 2>&1)
    case "$wout" in *'add of T-77 was dropped (queue-finished)'*) wout=yes ;; *) wout="no: $wout" ;; esac
    assert_eq "add-watch: dropped add relayed" "yes" "$wout"
}

# N1-644: stage accepts a blocker staged in the same --add call. Bugs caught: the dependent refused with "not in queue"
# because only Plan rows count; a self-block, a missing blocker or a closed Plan blocker accepted through the new path.
test_add_stage_same_call_blocker() {
    local tmp q rc out; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q=$(mk_add_queue "$tmp")
    _st() { rc=0; out=$(n1_queue_add_stage "$q" "$1" "$tmp/c" 2>&1) || rc=$?; printf '%s|%s' "$rc" "$out"; }
    add_cells "$tmp/c" "Dep" /r /h sonnet "blocked_on X-9 · "
    assert_eq "add-stage-same-call: dependent first refused" "1|n1-queue: X-10 is blocked by X-9 (not in queue)" "$(_st X-10)"
    add_cells "$tmp/c" "Blocker" /r /h sonnet ""
    assert_eq "add-stage-same-call: blocker staged" "0" "$(_st X-9 | cut -d'|' -f1)"
    add_cells "$tmp/c" "Dep" /r /h sonnet "blocked_on X-9 · "
    assert_eq "add-stage-same-call: dependent accepted after its blocker" "0" "$(_st X-10 | cut -d'|' -f1)"
    add_cells "$tmp/c" "Self" /r /h sonnet "blocked_on X-11 · "
    assert_eq "add-stage-same-call: self-block refused" "1|n1-queue: X-11 is blocked by X-11 (not in queue)" "$(_st X-11)"
    add_cells "$tmp/c" "Closed" /r /h sonnet "blocked_on T-3 · "
    assert_eq "add-stage-same-call: failed Plan blocker still refused" "1|n1-queue: X-12 is blocked by T-3, which is failed, escalated or skipped in queue q1" "$(_st X-12)"
}

# N1-644: apply defers a dependent whose blocker is only staged. Bugs caught: X-10 sorts before X-9 and was rejected
# with blocker-not-in-queue; the dependent applied held before its blocker had a Plan row.
test_add_apply_same_call_blocker() {
    local tmp q d ev; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q=$(mk_add_queue "$tmp"); d="${q%/*}"; ev="$d/events.jsonl"
    add_cells "$tmp/c" "Blocker" /r /h sonnet ""; n1_queue_add_stage "$q" X-9 "$tmp/c" >/dev/null
    add_cells "$tmp/c" "Dep" /r /h sonnet "blocked_on X-9 · "; n1_queue_add_stage "$q" X-10 "$tmp/c" >/dev/null 2>&1 || true
    add_cells "$tmp/c" "Blocker" /r /h sonnet ""; n1_queue_add_stage "$q" Y-1 "$tmp/c" >/dev/null
    add_cells "$tmp/c" "Dep" /r /h sonnet "blocked_on Y-1 · "; n1_queue_add_stage "$q" Y-2 "$tmp/c" >/dev/null 2>&1 || true
    n1_queue_apply_adds "$q" >/dev/null
    _s() { awk -F'|' '{for(i=1;i<=NF;i++)gsub(/^[[:space:]]+|[[:space:]]+$/,"",$i)} $3=="'"$1"'"{print $8"|"$9}' "$q"; }
    assert_eq "add-apply-same-call: X-9 pending" "pending|" "$(_s X-9)"
    assert_eq "add-apply-same-call: X-10 held on X-9" "held|blocked_on X-9 ·" "$(_s X-10)"
    assert_eq "add-apply-same-call: Y-1 pending" "pending|" "$(_s Y-1)"
    assert_eq "add-apply-same-call: Y-2 held on Y-1" "held|blocked_on Y-1 ·" "$(_s Y-2)"
    assert_eq "add-apply-same-call: only ticket_added events" "ticket_added" "$(jq -r '.event' "$ev" | sort -u)"
    assert_eq "add-apply-same-call: spool drained" "" "$(ls -A "$d/.add")"
}

# N1-644: a rejected blocker cascades to its dependent. Bugs caught: an orphan held row appended for a blocker that has
# no Plan row (n1_queue_held_sweep would skip it later).
test_add_apply_blocker_rejected() {
    local tmp q d ev; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q=$(mk_add_queue "$tmp"); d="${q%/*}"; ev="$d/events.jsonl"
    add_cells "$tmp/c" "Dep" /r /h sonnet "blocked_on M-9 · "; n1_queue_add_stage "$q" M-10 "$tmp/c" >/dev/null 2>&1 || true
    mkdir -p "$d/.add"
    printf 'Blocker\t/nope\t/h\tsonnet\t\t\t\t\t\t\n' > "$d/.add/M-9.row"   # bypasses stage: unknown repo
    printf 'Dep\t/r\t/h\tsonnet\tblocked_on M-9 · \t\t\t\t\t\n' > "$d/.add/M-10.row"
    printf 'Dep\t/r\t/h\tsonnet\tblocked_on M-9 · \t\t\t\t\t\n' > "$d/.add/M-1.row"   # sorts before its blocker: deferred, then cascaded
    n1_queue_apply_adds "$q" >/dev/null
    assert_eq "add-apply-rejected: no Plan row for any" 0 "$(grep -c '| M-' "$q" || true)"
    assert_eq "add-apply-rejected: events" "ticket_add_rejected M-1 blocker-not-in-queue M-9|ticket_add_rejected M-10 blocker-not-in-queue M-9|ticket_add_rejected M-9 repo-not-in-queue" \
        "$(jq -r '"\(.event) \(.ticket) \(.reason)"' "$ev" | LC_ALL=C sort | paste -sd'|')"
    assert_eq "add-apply-rejected: spool drained" "" "$(ls -A "$d/.add")"
}

# N1-644: cycles and self-blocks end in rejection. Bugs caught: the deferral loop never terminating.
test_add_apply_cycle() {
    local tmp q d ev; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q=$(mk_add_queue "$tmp"); d="${q%/*}"; ev="$d/events.jsonl"; mkdir -p "$d/.add"
    printf 'A\t/r\t/h\tsonnet\tblocked_on C-2 · \t\t\t\t\t\n' > "$d/.add/C-1.row"
    printf 'B\t/r\t/h\tsonnet\tblocked_on C-1 · \t\t\t\t\t\n' > "$d/.add/C-2.row"
    printf 'S\t/r\t/h\tsonnet\tblocked_on C-3 · \t\t\t\t\t\n' > "$d/.add/C-3.row"
    timeout 20 bash -c 'source "$1/lib/config.sh"; source "$1/lib/frontmatter.sh"; source "$1/lib/queue.sh"; n1_queue_apply_adds "$2"' _ "$REPO_ROOT" "$q" >/dev/null \
        || { echo "FAIL: add-apply-cycle: apply did not terminate"; return 1; }
    assert_eq "add-apply-cycle: all rejected" "ticket_add_rejected C-1 blocker-not-in-queue C-2|ticket_add_rejected C-2 blocker-not-in-queue C-1|ticket_add_rejected C-3 blocker-not-in-queue C-3" \
        "$(jq -r '"\(.event) \(.ticket) \(.reason)"' "$ev" | LC_ALL=C sort | paste -sd'|')"
    assert_eq "add-apply-cycle: no Plan row" 0 "$(grep -c '| C-' "$q" || true)"
}

# N1-644: races and failures around the same-call blocker path. Bugs caught: stage refusing a dependent whose blocker the
# runner applied between the Plan read and the staged-file check (CX-1); the no-deferral final pass re-globbing and
# rejecting a row staged after the no-progress pass (CR-1); a failed .add removal making apply loop forever (RULE-1).
test_add_apply_races_and_rm_failure() {
    local tmp q d ev rc; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q=$(mk_add_queue "$tmp"); d="${q%/*}"; ev="$d/events.jsonl"; mkdir -p "$d/.add"
    # CX-1: the first Plan read of the blocker reports absent (the runner applies it right after), the re-read sees it
    eval "$(declare -f n1_queue_ticket_status | sed '1s/.*/_orig_ticket_status ()/')"
    n1_queue_ticket_status() { if [ ! -e "$d/seen" ]; then : > "$d/seen"; return 0; fi; _orig_ticket_status "$@"; }
    add_cells "$tmp/c" "Dep" /r /h sonnet "blocked_on T-1 · "
    rc=0; n1_queue_add_stage "$q" X-10 "$tmp/c" >/dev/null 2>&1 || rc=$?
    assert_eq "add-race: dependent staged when the blocker reached the Plan mid-check" 0 "$rc"
    unset -f n1_queue_ticket_status; eval "$(declare -f _orig_ticket_status | sed '1s/.*/n1_queue_ticket_status ()/')"; rm -f "$d/.add/X-10.row"
    # CR-1: rows staged during a no-progress pass are not rejected by the final pass; only that pass's deferred rows are
    eval "$(declare -f _n1_queue_add_check | sed '1s/.*/_orig_add_check ()/')"
    _n1_queue_add_check() {   # runs in a command substitution: the once-flag is a file
        if [ ! -e "$d/first" ]; then : > "$d/first"
            printf 'B\t/r\t/h\tsonnet\t\t\t\t\t\t\n' > "$d/.add/A-9.row"
            printf 'D\t/r\t/h\tsonnet\tblocked_on A-9 · \t\t\t\t\t\n' > "$d/.add/A-10.row"
        fi; _orig_add_check "$@"; }
    printf 'A\t/r\t/h\tsonnet\tblocked_on C-2 · \t\t\t\t\t\n' > "$d/.add/C-1.row"
    printf 'B\t/r\t/h\tsonnet\tblocked_on C-1 · \t\t\t\t\t\n' > "$d/.add/C-2.row"
    n1_queue_apply_adds "$q" >/dev/null
    assert_eq "add-race: cycle rejected, late rows untouched" "ticket_add_rejected C-1|ticket_add_rejected C-2|A-10.row A-9.row" \
        "$(jq -r '"\(.event) \(.ticket)"' "$ev" | LC_ALL=C sort | paste -sd'|')|$(cd "$d/.add" && echo *.row)"
    n1_queue_apply_adds "$q" >/dev/null
    assert_eq "add-race: late pair applied on the next call" "2|0" "$(grep -c '^| [0-9]* | A-' "$q")|$(jq -r 'select(.event=="ticket_add_rejected" and (.ticket|startswith("A-")))' "$ev" | wc -l | tr -d ' ')"
    unset -f _n1_queue_add_check; eval "$(declare -f _orig_add_check | sed '1s/.*/_n1_queue_add_check ()/')"
    # RULE-1: a removal that always fails stops apply with a non-zero return instead of looping
    printf 'x\n' > "$d/.add/bad.row"
    rc=0; ( n=0; rm() { n=$((n + 1)); [ "$n" -lt 5 ] || exit 99; return 1; }; n1_queue_apply_adds "$q" >/dev/null 2>&1 ) || rc=$?
    assert_eq "add-rm-failure: apply returns 1, no loop" 1 "$rc"
}

# N1-617 AC6: concurrent --add. 20 distinct stagers and 5 stagers of one key race a runner that interleaves Plan
# rewrites with applies (one process, as in the runner). Bugs caught: lost rows, duplicated rows or row numbers, a
# lost runner rewrite, an undrained spool.
test_add_concurrent() {
    local tmp q d i n runner; local -a pids=(); tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q=$(mk_add_queue "$tmp"); d="${q%/*}"
    for i in $(seq 10 29); do add_cells "$tmp/c.T-$i" "Fix $i" /r /h sonnet ""; done
    add_cells "$tmp/c.T-40" "Same" /r /h sonnet ""
    ( for i in $(seq 1 60); do n1_queue_row_status "$q" 2 in-progress; n1_queue_apply_adds "$q" >/dev/null; done ) & runner=$!
    for i in $(seq 10 29); do n1_queue_add_stage "$q" "T-$i" "$tmp/c.T-$i" >/dev/null 2>&1 & pids+=($!); done
    for i in 1 2 3 4 5; do n1_queue_add_stage "$q" T-40 "$tmp/c.T-40" >/dev/null 2>&1 & pids+=($!); done
    wait "${pids[@]}" "$runner" || true
    n1_queue_apply_adds "$q" >/dev/null   # the next tick drains what arrived after the loop's last pass
    n=0; for i in $(seq 10 29) 40; do [ "$(grep -c "^| [0-9]* | T-$i |" "$q")" = 1 ] && n=$((n + 1)); done
    assert_eq "add-concurrent: every key exactly once" 21 "$n"
    assert_eq "add-concurrent: row numbers unique" "" "$(n1_queue_pending_rows "$q" '.*' | cut -f1 | LC_ALL=C sort | uniq -d)"
    assert_eq "add-concurrent: 24 Plan rows" 24 "$(n1_queue_pending_rows "$q" '.*' | wc -l | tr -d ' ')"
    assert_eq "add-concurrent: spool drained" 0 "$(find "$d/.add" -name '*.row' | wc -l | tr -d ' ')"
    assert_eq "add-concurrent: 21 ticket_added events" 21 "$(jq -r 'select(.event == "ticket_added") | .ticket' "$d/events.jsonl" | wc -l | tr -d ' ')"
    assert_eq "add-concurrent: runner rewrite kept" in-progress "$(plan_cell "$q" 2 8)"
}

# N1-536: --run on a done/halted/interrupted queue marks tracker-done rows done-before-run and releases rows skipped only
# because of an in-plan predecessor. Skip rows are built by the real writers (eligible_rows, gated_expire, held_sweep,
# held_expire), so a reworded writer Reason fails here. Bugs caught: a still-failed, not-in-plan or at-pr predecessor
# releasing its dependent; "status changed" or an external "blocked by <ID>" released; a chain released one level only;
# a row with a possibly live Orca worker changed; a live runner's queue changed; a second call not idempotent.
test_rerun_release() {
    local tmp q q2 h out rc; source "$REPO_ROOT/lib/orca-queue.sh"   # before the RETURN trap: sourcing fires it
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q="$tmp/queue/q1/queue.md"; h="$tmp/h"; mkdir -p "${q%/*}" "$h/queue/sentinels"
    cat > "$q" <<EOF
---
queue_id: q1
run_id: R1
step: done
orca_run_id: run-1
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | A | /r | $h | sonnet | failed | child-exited-incomplete |
| 2 | T-2 | B | /r | $h | sonnet | pending | |
| 3 | T-3 | C | /r | $h | sonnet | pending | |
| 4 | T-4 | D | /r | $h | sonnet | held | blocked_on T-1 |
| 5 | T-5 | E | /r | $h | sonnet | failed | boom |
| 6 | T-6 | F | /r | $h | sonnet | pending | |
| 7 | T-7 | G | /r | $h | sonnet | pending | |
| 8 | T-8 | H | /r | $h | sonnet | skip | status changed |
| 9 | T-9 | I | /r | $h | sonnet | skip | blocked by EXT-1 |
| 10 | T-10 | J | /r | $h | sonnet | held | blocked_on T-99 |
| 11 | T-11 | K | /r | $h | sonnet | pr | |
| 12 | T-12 | L | /r | $h | sonnet | deferred | |
| 13 | T-13 | M | /r | $h | sonnet | pending | |
| 14 | T-14 | N | /r | $h | sonnet | pending | |
| 15 | T-15 | O | /r | $h | sonnet | skip | status changed |

## Schedule
| Ticket | After |
|--------|-------|
| T-2 | T-1 |
| T-3 | T-2 |
| T-6 | T-5 |
| T-7 | T-98 |
| T-13 | T-14 |
EOF
    # Build the skip rows with the runner's own writers.
    n1_queue_eligible_rows "$q" false > /dev/null
    n1_queue_gated_expire "$q"
    n1_queue_held_sweep "$q" > /dev/null
    n1_queue_row_status "$q" 12 held "blocked_on T-11"; n1_queue_held_expire "$q"
    local n r=""; for n in 2 3 4 6 7 10 12 13 14; do r+="$(plan_cell "$q" "$n" 9)|"; done
    assert_eq "rerun: writers produced the parsed Reasons" \
        "predecessor T-1 failed|predecessor T-2 skip|blocked by T-1 (failed)|predecessor T-5 failed|predecessor T-98 not in plan|blocked by T-99 (not in plan)|blocked by T-11 (not merged)|predecessor T-14 not released (not at PR or not merged)|predecessor not released (not at PR or not merged)|" "$r"
    _st() { local n s=""; for n in "$@"; do s+="$(plan_cell "$q" "$n" 8),"; done; printf '%s' "${s%,}"; }

    # AC1 chain + AC4: T-1 done in the tracker releases T-2, T-3 (transitively) and T-4 (held-sweep form); nothing else.
    out=$(printf 'T-1\nT-15\nbad;key\n' | n1_queue_rerun_release "$q") || true
    assert_eq "rerun: change lines in plan order" "$(printf 'done\t1\tT-1\tfailed\ndone\t15\tT-15\tskip\nreleased\t2\tT-2\nreleased\t3\tT-3\nreleased\t4\tT-4')" "$out"
    assert_eq "rerun: done row marked with fixed Reason" "done-before-run|done in tracker" "$(plan_cell "$q" 1 8)|$(plan_cell "$q" 1 9)"
    assert_eq "rerun: released rows pending, Reason cleared" "pending,pending,pending||||" "$(_st 2 3 4)|$(plan_cell "$q" 2 9)|$(plan_cell "$q" 3 9)|$(plan_cell "$q" 4 9)|"
    # AC3: still-failed predecessor; AC4: status changed / external blocker; tightened list: not in plan, at pr, keyless.
    assert_eq "rerun: unreleasable skips stay skip" "skip,skip,skip,skip,skip,skip,skip,skip" "$(_st 6 7 8 9 10 12 13 14)"
    assert_eq "rerun: status changed and external blocker Reasons kept" "status changed|blocked by EXT-1" "$(plan_cell "$q" 8 9)|$(plan_cell "$q" 9 9)"
    assert_eq "rerun: status-changed row whose own ticket is done" "done-before-run" "$(plan_cell "$q" 15 8)"
    assert_eq "rerun: pr row and failed row untouched" "pr,failed" "$(_st 11 5)"
    assert_eq "rerun: step and run_id untouched" "done|R1" "$(n1_read_frontmatter "$q" step)|$(n1_read_frontmatter "$q" run_id)"
    # Idempotent.
    out=$(printf 'T-1\nT-15\n' | n1_queue_rerun_release "$q") || true
    assert_eq "rerun: second call changes nothing" "" "$out"
    # A done keyless gated row (its own ticket done) releases the row gated on it.
    out=$(printf 'T-14\n' | n1_queue_rerun_release "$q") || true
    assert_eq "rerun: gated predecessor done releases its successor" "$(printf 'done\t14\tT-14\tskip\nreleased\t13\tT-13')" "$out"

    # AC5: a failed row whose Orca worker may be live stays failed and keeps its dependent skipped; fail closed.
    printf 'N1_ORCA_TASK=task-5\nN1_ORCA_RUN=run-1\n' > "$h/queue/sentinels/T-5.env"
    n1_orca_liveness() { printf 'd-5\ttask-5\tlive\t\n'; }
    out=$(printf 'T-5\n' | n1_queue_rerun_release "$q") || true
    assert_eq "rerun: live worker row left, dependent kept" "$(printf 'live\t5\tT-5')|failed,skip" "$out|$(_st 5 6)"
    n1_orca_liveness() { return 1; }
    out=$(printf 'T-5\n' | n1_queue_rerun_release "$q") || true
    assert_eq "rerun: unreadable worker list counts as live" "$(printf 'live\t5\tT-5')|failed" "$out|$(_st 5)"
    n1_orca_liveness() { :; }
    out=$(printf 'T-5\n' | n1_queue_rerun_release "$q") || true
    assert_eq "rerun: no live worker marks and releases" "$(printf 'done\t5\tT-5\tfailed\nreleased\t6\tT-6')" "$out"

    # pending/held rows, escalated live guard, live runner, missing file, invalid key.
    q2="$tmp/queue/q2/queue.md"; mkdir -p "${q2%/*}"
    cat > "$q2" <<EOF
---
queue_id: q2
run_id: R2
step: halted
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | U-1 | A | /r | $h | sonnet | pending | |
| 2 | U-2 | B | /r | $h | sonnet | held | blocked_on U-1 |
| 3 | U-3 | C | /r | $h | sonnet | escalated | review fix cap |
EOF
    _same() { cmp -s "$q2" "$tmp/orig.md" && echo same || echo changed; }
    cp "$q2" "$tmp/orig.md"
    rc=0; out=$(printf 'U-1;rm\n' | n1_queue_rerun_release "$q2") || rc=$?
    assert_eq "rerun: invalid key ignored" "0||same" "$rc|$out|$(_same)"
    rc=0; out=$(printf 'U - 1\nU -1\nU- 1\n \t \n' | n1_queue_rerun_release "$q2") || rc=$?
    assert_eq "rerun: inner-whitespace and blank keys ignored, not rewritten" "0||same" "$rc|$out|$(_same)"
    q2p="$tmp/queue/q2/padded.md"; cp "$q2" "$q2p"
    rc=0; out=$(printf '  U-1\t \r\n' | n1_queue_rerun_release "$q2p") || rc=$?
    assert_eq "rerun: edge-padded key still accepted" "0|$(printf 'done\t1\tU-1\tpending')" "$rc|$out"
    start_fake_runner "$REPO_ROOT" "$q2"; n1_write_frontmatter "$q2" pid "$FAKE_RUNNER_PID"; cp "$q2" "$tmp/orig.md"
    rc=0; out=$(printf 'U-1\n' | n1_queue_rerun_release "$q2" 2>&1) || rc=$?
    assert_eq "rerun: live runner refused, nothing changed" "1|yes|same" "$rc|$(grep -qF 'is running' <<< "$out" && echo yes || echo no)|$(_same)"
    stop_fake_runner
    rc=0; out=$(printf 'U-1\n' | n1_queue_rerun_release "$tmp/none.md" 2>&1) || rc=$?
    assert_eq "rerun: missing queue file" "1|No queue runs found." "$rc|$out"
    # N1-546: step guard. planned, no step, and step run with a dead runner pid: only the last is accepted.
    local q4="$tmp/queue/q4/queue.md" st4 dpid; mkdir -p "${q4%/*}"
    sleep 0 & dpid=$!; wait "$dpid" 2>/dev/null || true
    for st4 in planned none run; do
        { printf -- '---\nqueue_id: q4\nrun_id: R4\n'; [ "$st4" = none ] || printf 'step: %s\n' "$st4"; [ "$st4" != run ] || printf 'pid: %s\n' "$dpid"
          printf -- '---\n## Plan\n| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |\n|---|--------|-------|------|---------|-------|--------|--------|\n'
          printf '| 1 | V-1 | A | /r | %s | sonnet | pending | |\n| 2 | V-2 | B | /r | %s | sonnet | failed | x |\n| 3 | V-3 | C | /r | %s | sonnet | skip | y |\n' "$h" "$h" "$h"; } > "$q4"
        cp "$q4" "$tmp/orig4.md"
        rc=0; out=$(printf 'V-1\nV-2\nV-3\n' | n1_queue_rerun_release "$q4" 2>&1) || rc=$?
        if [ "$st4" = run ]; then
            assert_eq "rerun: step run with dead runner accepted" "0|done-before-run" "$rc|$(plan_cell "$q4" 1 8)"
        else
            assert_eq "rerun: step $st4 refused, nothing changed" "1|yes|same" "$rc|$(grep -qF 'nothing changed' <<< "$out" && echo yes || echo no)|$(cmp -s "$q4" "$tmp/orig4.md" && echo same || echo changed)"
        fi
    done
    printf 'N1_ORCA_TASK=task-u3\nN1_ORCA_RUN=run-1\n' > "$h/queue/sentinels/U-3.env"
    n1_orca_liveness() { printf 'd-3\ttask-u3\tlive\t\n'; }
    out=$(printf 'U-1\nU-2\nU-3\n' | n1_queue_rerun_release "$q2") || true
    assert_eq "rerun: pending and held marked, live escalated left" \
        "$(printf 'done\t1\tU-1\tpending\ndone\t2\tU-2\theld\nlive\t3\tU-3')|done-before-run,done-before-run,escalated" \
        "$out|$(plan_cell "$q2" 1 8),$(plan_cell "$q2" 2 8),$(plan_cell "$q2" 3 8)"
    n1_orca_liveness() { :; }
    out=$(printf 'U-3\n' | n1_queue_rerun_release "$q2") || true
    assert_eq "rerun: escalated row with no live worker marked" "$(printf 'done\t3\tU-3\tescalated')|halted" "$out|$(n1_read_frontmatter "$q2" step)"
    unset -f n1_orca_liveness; source "$REPO_ROOT/lib/orca-queue.sh"   # restore the real helper
    # N1-536 CR-1: a held row (own key not done) blocked_on a pending row marked done-before-run is released by the sweep.
    q3="$tmp/queue/q3/queue.md"; mkdir -p "${q3%/*}"
    cat > "$q3" <<EOF
---
queue_id: q3
run_id: R3
step: halted
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | V-1 | A | /r | $h | sonnet | pending | |
| 2 | V-2 | B | /r | $h | sonnet | held | blocked_on V-1 |
EOF
    out=$(printf 'V-1\n' | n1_queue_rerun_release "$q3") || true
    n1_queue_held_sweep "$q3" > /dev/null
    assert_eq "rerun: held dependent of a done-before-run row released by sweep" \
        "$(printf 'done\t1\tV-1\tpending')|done-before-run,pending" "$out|$(plan_cell "$q3" 1 8),$(plan_cell "$q3" 2 8)"
}

# N1-609 AC5: a pr row whose Runs Outcome is merged (story_merged, or n1_queue_reconcile for a hand merge) is landed for
# the release pass. Bug caught: the release case matched Plan Status "merged", which no code writes, so
# "blocked by <K> (finish:no-pin)" / "predecessor <K> not merged (...)" rows never came back after a hand merge.
test_rerun_release_pr_merged() {
    local tmp q out; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q="$tmp/queue/qm/queue.md"; mkdir -p "${q%/*}"
    cat > "$q" <<EOT
---
queue_id: qm
run_id: R1
step: done
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | A | /r | $tmp/h | sonnet | pr | finish:no-pin |
| 2 | T-2 | B | /r | $tmp/h | sonnet | skip | blocked by T-1 (finish:no-pin) |
| 3 | T-3 | C | /r | $tmp/h | sonnet | skip | predecessor T-1 not merged (finish:no-pin) |
| 4 | T-4 | D | /r | $tmp/h | sonnet | pr | finish:ci-red |
| 5 | T-5 | E | /r | $tmp/h | sonnet | skip | blocked by T-4 (finish:ci-red) |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|---|---|---|---|---|---|
| T-1 | s | 0 | pr | https://github.com/o/r/pull/1 | |
| T-4 | s | 0 | pr | https://github.com/o/r/pull/4 | |
EOT
    out=$(printf '%s\n' | n1_queue_rerun_release "$q") || true
    assert_eq "rerun-pr: unmerged pr blocker releases nothing" "" "$out"
    n1_queue_runs_outcome "$q" T-1 merged https://github.com/o/r/pull/1
    out=$(printf '%s\n' | n1_queue_rerun_release "$q") || true
    assert_eq "rerun-pr: merged pr blocker releases both reason forms" "$(printf 'released\t2\tT-2\nreleased\t3\tT-3')" "$out"
    assert_eq "rerun-pr: released rows pending, other blocker kept" "pending|pending|skip|pr" \
        "$(plan_cell "$q" 2 8)|$(plan_cell "$q" 3 8)|$(plan_cell "$q" 5 8)|$(plan_cell "$q" 1 8)"
}

# --- run.md § Write plan cell-fill snippet (NP-203): free text with quotes via cells.tsv ---
test_write_plan_cells() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    mkdir -p "$tmp/desc"
    cat > "$tmp/queue.md" <<'EOF2'
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 |  | /r | /h | sonnet | pending |  |
| 2 | T-2 |  | /r | /h | opus | pending |  |

## Decisions
| Ticket | Touches | Order | Stop-List Pre-Decision | Desc Checksum | Notes |
|--------|---------|-------|-------------------------|---------------|-------|
| T-1 |  |  |  |  |  |
| T-2 |  |  |  |  |  |
EOF2
    printf "Fix the user's \"login\" \$(touch %s/pwned)" "$tmp" > "$tmp/desc/T-1.title"; printf 'd1' > "$tmp/desc/T-1.txt"
    printf 'Plain B' > "$tmp/desc/T-2.title"; printf 'd2' > "$tmp/desc/T-2.txt"
    printf "1\tT-1\ttag match · it's first\tr:lib\t\tsecurity: narrow\tnarrow:don't touch \"auth\"\n2\tT-2\t\t\tafter T-1 (r:lib)\t\tkeep\tthis" > "$tmp/cells.tsv"  # no trailing newline; tab in last Notes
    # Run the snippet exactly as run.md ships it (minus the preamble line).
    local snip; snip=$(awk '/^while IFS= read -r line \|\| \[ -n "\$line" \]; do$/,/^done < "\$QUEUE_DIR\/cells.tsv"$/' "$REPO_ROOT/skills/n1-queue/steps/run.md")
    QUEUE_DIR="$tmp" bash -c "source '$REPO_ROOT/lib/config.sh'; source '$REPO_ROOT/lib/queue.sh'; QUEUE_FILE=\"\$QUEUE_DIR/queue.md\"; $snip"
    assert_eq "write-plan: title with quotes lands in Title cell" "Fix the user's \"login\" \$(touch $tmp/pwned)" "$(plan_cell "$tmp/queue.md" 1 4)"
    assert_eq "write-plan: title never executed" "no" "$([ -e "$tmp/pwned" ] && echo yes || echo no)"
    assert_eq "write-plan: reason with apostrophe" "tag match · it's first" "$(plan_cell "$tmp/queue.md" 1 9)"
    assert_eq "write-plan: row 2 title" "Plain B" "$(plan_cell "$tmp/queue.md" 2 4)"
    assert_eq "write-plan: notes with quotes" "narrow:don't touch \"auth\"" "$(n1_queue_decisions_row "$tmp/queue.md" T-1 | cut -f5)"
    assert_eq "write-plan: empty touches stays empty, order kept" "	after T-1 (r:lib)" "$(n1_queue_decisions_row "$tmp/queue.md" T-2 | cut -f1,2)"
    assert_eq "write-plan: last row without trailing newline still written" "keep this" "$(n1_queue_decisions_row "$tmp/queue.md" T-2 | cut -f5)"
    assert_eq "write-plan: checksum from desc files" "$(n1_queue_content_hash "$tmp/desc/T-2.title" "$tmp/desc/T-2.txt")" "$(n1_queue_decisions_row "$tmp/queue.md" T-2 | cut -f4)"
}

# --- n1_queue_pending_rows ---------------------------------------------------
test_pending_rows() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    cat > "$tmp/q.md" <<'EOF'
---
step: plan
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | Fix A | /repo1 | /home1 | sonnet | pr | |
| 2 | T-2 | Fix B | /repo2 | /home2 | opus | pending | |
| 3 | T-3 | Fix C | /repo3 | /home3 | sonnet | pending | |
EOF
    local out; out=$(n1_queue_pending_rows "$tmp/q.md")
    local count; count=$(echo "$out" | wc -l)
    assert_eq "pending: count" "2" "$count"
    local first; first=$(echo "$out" | head -1)
    assert_eq "pending: first row" "2	T-2	/home2	opus" "$(echo "$first" | cut -f1,2,4,5)"
}


# --- Background-session helpers ----------------------------------------------
test_bg_helpers() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN

    assert_eq "launch: session id" "a1b2c3d4" \
        "$(n1_queue_parse_launch $'Starting session\nbackgrounded \xc2\xb7 a1b2c3d4 \xc2\xb7 n1-q-T-1-1')"
    assert_eq "launch: session id (ANSI-colored, NP-209)" "8aa56c97" \
        "$(n1_queue_parse_launch $'backgrounded \xc2\xb7 \x1b[36m8aa56c97\x1b[39m \xc2\xb7 n1-n1-auto-NP-193-1')"
    assert_eq "launch: disclaimer" "bypass-permissions-disclaimer" \
        "$(n1_queue_parse_launch 'Accept the disclaimer first: run claude --dangerously-skip-permissions')"
    assert_eq "launch: generic failure" "bg-launch-failed" \
        "$(n1_queue_parse_launch 'error: unknown option --bg')"

    local j='{"agents":[{"kind":"background","id":"aaaaaaaa","sessionId":"aaaaaaaa-0000-0000-0000-000000000000","name":"a","state":"working"},{"kind":"background","id":"bbbbbbbb","sessionId":"bbbbbbbb-0000-0000-0000-000000000000","name":"b","state":"blocked","waitingFor":"input"},{"kind":"background","id":"cccccccc","sessionId":"cccccccc-0000-0000-0000-000000000000","name":"c","state":"done"},{"kind":"background","id":"dddddddd","sessionId":"dddddddd-0000-0000-0000-000000000000","name":"d","state":"stopped"},{"kind":"background","id":"eeeeeeee","sessionId":"eeeeeeee-0000-0000-0000-000000000000","name":"e","state":"failed"}]}'
    assert_eq "bgstate: working" "working" "$(n1_queue_bg_state "$j" aaaaaaaa)"
    assert_eq "bgstate: blocked" "blocked" "$(n1_queue_bg_state "$j" bbbbbbbb)"
    assert_eq "bgstate: done" "done" "$(n1_queue_bg_state "$j" cccccccc)"
    assert_eq "bgstate: stopped -> failed" "failed" "$(n1_queue_bg_state "$j" dddddddd)"
    assert_eq "bgstate: failed" "failed" "$(n1_queue_bg_state "$j" eeeeeeee)"
    assert_eq "bgstate: missing" "missing" "$(n1_queue_bg_state "$j" 0f0f0f0f)"
    assert_eq "bgstate: bare array" "blocked" "$(n1_queue_bg_state '[{"id":"bbbbbbbb","state":"blocked"}]' bbbbbbbb)"

    # Stale record with the same name but a different id must not shadow the live child.
    local jstale='{"agents":[{"kind":"background","id":"11111111","sessionId":"11111111-0000","name":"n1-q-T-1-1","state":"done"},{"kind":"background","id":"22222222","sessionId":"22222222-0000","name":"n1-q-T-1-1","state":"working"}]}'
    assert_eq "bgstate: stale same-name record ignored" "working" "$(n1_queue_bg_state "$jstale" 22222222)"

    # Not listed on the first poll (supervisor lag), appears later as done.
    assert_eq "bgstate: missing then done" "missing" "$(n1_queue_bg_state '{"agents":[]}' 33333333)"
    assert_eq "bgstate: missing then done (appears)" "done" \
        "$(n1_queue_bg_state '{"agents":[{"id":"33333333","state":"done"}]}' 33333333)"

    # SEC-1: an empty or malformed session id must never match any listed session via startswith("").
    assert_eq "bgstate: empty sid -> failed" "failed" "$(n1_queue_bg_state "$j" "")"
    assert_eq "bgstate: non-hex sid -> failed" "failed" "$(n1_queue_bg_state "$j" zzzzzzzz)"

    local cc
    cc=$(unset N1_STORY_PLUGIN_DIR; n1_queue_child_cmd /r T-1 sonnet RUN1 /tmp/log n1-q-T-1-1)
    assert_eq "child_cmd: claude-code bg launch" "yes" "$(case "$cc" in "cd /r && claude --bg --name n1-q-T-1-1 --model sonnet --permission-mode bypassPermissions --settings "*bgIsolation*"/n1:n1-start\ T-1"*) echo yes ;; *) echo "no: $cc" ;; esac)"
    assert_eq "child_cmd: claude-code has N1_UNATTENDED=ask" "yes" \
        "$(case "$cc" in *'N1_UNATTENDED'*'ask'*) echo yes ;; *) echo no ;; esac)"

    cc=$(unset N1_STORY_PLUGIN_DIR; N1_QUEUE_TAG=n1-auto n1_queue_child_cmd /r T-1 sonnet RUN1 /tmp/log n1-q-T-1-1)
    assert_eq "child_cmd: claude-code forwards N1_QUEUE_TAG" "yes" \
        "$(case "$cc" in *'N1_QUEUE_TAG'*'n1-auto'*) echo yes ;; *) echo "no: $cc" ;; esac)"
    cc=$(unset N1_STORY_PLUGIN_DIR; N1_QUEUE_DIR=/q/dir n1_queue_child_cmd /r T-1 sonnet RUN1 /tmp/log n1-q-T-1-1)
    assert_eq "child_cmd: claude-code forwards N1_QUEUE_DIR" "yes" \
        "$(case "$cc" in *'N1_QUEUE_DIR'*'/q/dir'*) echo yes ;; *) echo "no: $cc" ;; esac)"

    cat > "$tmp/q.md" <<'EOF'
---
step: run
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | A | /r | /h | sonnet | pr | |
| 2 | T-2 | B | /r | /h | sonnet | awaiting-human | |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|--------|---------|------|---------|----|---------|
| T-1 | s | | pr | u | 00000001 |
| T-2 | s | | | | 0000abcd |
EOF
    assert_eq "session_id: last Runs row" "0000abcd" "$(n1_queue_session_id "$tmp/q.md" T-2)"
    assert_eq "session_id: unknown ticket" "" "$(n1_queue_session_id "$tmp/q.md" T-9)"
    assert_eq "rows: status filter + status field" "2	T-2	/r	/h	sonnet	awaiting-human" \
        "$(n1_queue_pending_rows "$tmp/q.md" 'awaiting-human')"
    assert_eq "awaiting hints" "T-2: claude attach 0000abcd" "$(n1_queue_awaiting_hints "$tmp/q.md")"
}

# --- n1_queue_event / n1_queue_escalation_text ------------------------------
test_queue_event() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    local f="$tmp/events.jsonl"
    n1_queue_event "$f" q1 R1 ticket_finished ticket=T-1 outcome=pr pr=https://x/pr/1 duration_s=42 reason='a=b'
    n1_queue_event "$f" q1 R1 queue_started
    assert_eq "event: two lines" "2" "$(wc -l < "$f" | tr -d ' ')"
    assert_eq "event: uniform 10 keys" "true" "$(jq -s 'all(keys | length == 10)' "$f")"
    assert_eq "event: fields" "q1|R1|ticket_finished|T-1|pr|42|a=b" \
        "$(head -1 "$f" | jq -r '[.queue,.run_id,.event,.ticket,.outcome,(.duration_s|tostring),.reason]|join("|")')"
    assert_eq "event: duration number" "number" "$(head -1 "$f" | jq -r '.duration_s|type')"
    assert_eq "event: missing duration null" "null" "$(tail -1 "$f" | jq -r '.duration_s')"
    assert_eq "event: missing ticket empty" "" "$(tail -1 "$f" | jq -r '.ticket')"
    assert_eq "event: ts format" "yes" "$(tail -1 "$f" | jq -r .ts | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' && echo yes || echo no)"
    local rc=0; n1_queue_event "$tmp/no/such/dir/e.jsonl" q1 R1 x || rc=$?
    assert_eq "event: unwritable path is fail-open" "0" "$rc"
}

test_escalation_text() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    printf -- '---\nstep: escalated\n---\n# T\n\n## Escalations\n\n- Which DB should we use?\n- second\n\n## Notes\nx\n' > "$tmp/o.md"
    assert_eq "esc-text: first entry" "Which DB should we use?" "$(n1_queue_escalation_text "$tmp/o.md")"
    printf -- '---\nstep: pr\n---\n# T\n\n## Escalations\n\n## Notes\nx\n' > "$tmp/o2.md"
    assert_eq "esc-text: empty section" "" "$(n1_queue_escalation_text "$tmp/o2.md")"
    assert_eq "esc-text: missing file" "" "$(n1_queue_escalation_text "$tmp/none.md")"
    # N1-241: autonomous records are not escalations; unknown shapes and [headless] entries are.
    printf -- '---\nstep: pr\n---\n# T\n\n## Key Decisions\n- Plan review: FIXED - tightened Task 3\n- Approach A auto-decided (21/25)\n\n## Escalations\n\n## Notes\nx\n' > "$tmp/kd.md"
    assert_eq "esc-text: Key Decisions-only overview" "" "$(n1_queue_escalation_text "$tmp/kd.md")"
    printf -- '---\nstep: pr\n---\n# T\n\n## Key Decisions\n\n## Escalations\n- Plan review: FIXED - tightened Task 3\n- Approach A auto-decided (21/25)\n- [auto-decided] storage: sqlite\n' > "$tmp/benign.md"
    assert_eq "esc-text: benign-only Escalations" "" "$(n1_queue_escalation_text "$tmp/benign.md")"
    printf -- '---\nstep: qa\n---\n# T\n\n## Escalations\n- Plan review: FIXED - x\n- finish: merge blocked by required review\n' > "$tmp/mixed.md"
    assert_eq "esc-text: benign then real -> real" "finish: merge blocked by required review" "$(n1_queue_escalation_text "$tmp/mixed.md")"
    printf -- '---\nstep: escalated\n---\n# T\n\n## Escalations\n- [headless] plan: approach auto-decided? options: a, b\n' > "$tmp/hl.md"
    assert_eq "esc-text: [headless] never skipped" "[headless] plan: approach auto-decided? options: a, b" "$(n1_queue_escalation_text "$tmp/hl.md")"
    printf -- '---\nstep: qa\n---\n# T\n\n## Escalations\n- finish: blocked, cannot be auto-decided\n' > "$tmp/neg.md"
    assert_eq "esc-text: unanchored auto-decided not skipped" "finish: blocked, cannot be auto-decided" "$(n1_queue_escalation_text "$tmp/neg.md")"
    # N1-241 review: verdict-anchored plan review, exact [auto] shapes, continuation lines.
    printf -- '---\nstep: qa\n---\n# T\n\n## Escalations\n- Plan review failed: needs human\n' > "$tmp/pr.md"
    assert_eq "esc-text: unverdicted plan review printed" "Plan review failed: needs human" "$(n1_queue_escalation_text "$tmp/pr.md")"
    printf -- '---\nstep: qa\n---\n# T\n\n## Escalations\n- [automerge] blocked, need you\n' > "$tmp/am.md"
    assert_eq "esc-text: [automerge] printed" "[automerge] blocked, need you" "$(n1_queue_escalation_text "$tmp/am.md")"
    printf -- '---\nstep: qa\n---\n# T\n\n## Escalations\n- Plan review: FIXED - tightened\n  wrapped continuation\n- real stop\n' > "$tmp/wrap.md"
    assert_eq "esc-text: continuation of skipped entry skipped" "real stop" "$(n1_queue_escalation_text "$tmp/wrap.md")"
    # N1-241 SEC-5: only an indented line directly after the skipped entry is its continuation.
    printf -- '---\nstep: qa\n---\n# T\n\n## Escalations\n- Plan review: FIXED - x\n\nfinish: merge blocked\n' > "$tmp/blank.md"
    assert_eq "esc-text: blank line ends continuation" "finish: merge blocked" "$(n1_queue_escalation_text "$tmp/blank.md")"
    printf -- '---\nstep: qa\n---\n# T\n\n## Escalations\n- [auto-decided] x\nworktree setup auto-retry attempted\n' > "$tmp/unind.md"
    assert_eq "esc-text: un-indented line after skipped entry printed" "worktree setup auto-retry attempted" "$(n1_queue_escalation_text "$tmp/unind.md")"
    printf -- '---\nstep: qa\n---\n# T\n\n## Escalations\n- real one\n  wrapped\n- real two\n' > "$tmp/last.md"
    assert_eq "esc-text: last mode prints newest entry" "real two" "$(n1_queue_escalation_text "$tmp/last.md" last)"
    assert_eq "esc-text: headless step still resolves" "plan" "$(_n1_queue_escalated_step "$tmp/hl.md")"
}

# --- n1_queue_decision_counts ------------------------------------------------
test_decision_counts() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN

    # Overview for T-A: 2 headless rows + 1 non-headless
    mkdir -p "$tmp/n1home/memory/T-A" "$tmp/n1home/memory/T-B" "$tmp/n1home/memory/T-C"
    printf '| implementation | headless | detail |\n| implementation | headless | detail |\n| implementation | developer | detail |\n' \
        > "$tmp/n1home/memory/T-A/overview.md"
    # Overview for T-B (escalated): 1 headless row
    printf '| qa | headless | blocked |\n' > "$tmp/n1home/memory/T-B/overview.md"
    # Overview for T-C (pending): 5 headless rows — must NOT count
    printf '| implementation | headless | x |\n%.0s' {1..5} > "$tmp/n1home/memory/T-C/overview.md"

    cat > "$tmp/queue.md" <<EOF
---
queue_id: test-dc
step: run
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-A | Fix A | /r | $tmp/n1home | sonnet | pr | |
| 2 | T-B | Fix B | /r | $tmp/n1home | sonnet | escalated | |
| 3 | T-C | Fix C | /r | $tmp/n1home | sonnet | pending | |

## Decision Ledger
| Step | Decision | Detail |
|------|----------|--------|
| preview | edit | change 1 |
| preview | edit | change 2 |
| preview | skip | no change |

## Runs
EOF

    local out; out=$(n1_queue_decision_counts "$tmp/queue.md")
    assert_eq "decision_counts: 2 plan 3 auto 1 esc" "$(printf '2\t3\t1')" "$out"
}

# --- n1_queue_digest ---------------------------------------------------------
test_queue_digest() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    assert_eq "digest: no queues -> nothing" "" "$(n1_queue_digest "$tmp")"
    mkdir -p "$tmp/queue/q1" "$tmp/queue/q2" "$tmp/queue/q3"
    local e1="$tmp/queue/q1/events.jsonl" e2="$tmp/queue/q2/events.jsonl"
    # q2: an older failed run is ignored; the latest run finished with one PR
    n1_queue_event "$e2" q2 R0 ticket_finished ticket=T-8 outcome=failed
    n1_queue_event "$e2" q2 R1 queue_started
    n1_queue_event "$e2" q2 R1 ticket_started ticket=T-9
    n1_queue_event "$e2" q2 R1 ticket_finished ticket=T-9 outcome=pr
    n1_queue_event "$e2" q2 R1 queue_done reason="1 PR / 0 awaiting / 0 failed"
    assert_eq "digest: finished queue" "Queue q2: 1 PR, done" "$(n1_queue_digest "$tmp")"
    # q1: running, one needs you; wins over q2; a corrupt line is tolerated
    n1_queue_event "$e1" q1 R1 queue_started
    n1_queue_event "$e1" q1 R1 ticket_started ticket=T-1
    n1_queue_event "$e1" q1 R1 ticket_finished ticket=T-1 outcome=pr
    n1_queue_event "$e1" q1 R1 ticket_started ticket=T-2
    echo 'not json {' >> "$e1"
    n1_queue_event "$e1" q1 R1 escalated ticket=T-2
    n1_queue_event "$e1" q1 R1 ticket_started ticket=T-3
    assert_eq "digest: needs-you queue preferred" "Queue q1: 1 PR, 1 needs you (T-2), running T-3" "$(n1_queue_digest "$tmp")"
    # N1-359: an informational worker_stopped event (last for its ticket) must not hide needs-you or running
    n1_queue_event "$e1" q1 R1 worker_stopped ticket=T-2 reason="stopped (finished): x"
    n1_queue_event "$e1" q1 R1 worker_stopped ticket=T-3 reason="stopped (finished): y"
    assert_eq "digest: worker_stopped ignored" "Queue q1: 1 PR, 1 needs you (T-2), running T-3" "$(n1_queue_digest "$tmp")"
    # N1-315: an informational stalled event on a live ticket must not drop it from running
    n1_queue_event "$e1" q1 R1 stalled ticket=T-3 reason="phase=impl age=31m"
    assert_eq "digest: stalled ignored" "Queue q1: 1 PR, 1 needs you (T-2), running T-3" "$(n1_queue_digest "$tmp")"
    # q3: stale (older than 24h) never shows, even with an escalation
    rm -rf "$tmp/queue/q1" "$tmp/queue/q2"
    printf '{"ts":"2020-01-01T00:00:00Z","queue":"q3","run_id":"R1","event":"escalated","ticket":"T-5","outcome":"","pr":"","session":"","duration_s":null,"reason":""}\n' \
        > "$tmp/queue/q3/events.jsonl"
    assert_eq "digest: stale queue hidden" "" "$(n1_queue_digest "$tmp")"
    # N1-481: a ticket_cleanup event after ticket_finished merged must not hide the merge.
    local e4="$tmp/queue/q4/events.jsonl"; mkdir -p "$tmp/queue/q4"
    n1_queue_event "$e4" q4 R1 queue_started
    n1_queue_event "$e4" q4 R1 ticket_started ticket=T-7
    n1_queue_event "$e4" q4 R1 ticket_finished ticket=T-7 outcome=merged
    n1_queue_event "$e4" q4 R1 ticket_cleanup ticket=T-7 outcome=success
    n1_queue_event "$e4" q4 R1 queue_done reason="0 PR / 0 awaiting / 0 failed"
    assert_eq "digest: ticket_cleanup does not hide a merge" "Queue q4: 1 merged, done" "$(n1_queue_digest "$tmp")"
}

test_fmt_elapsed() {
    assert_eq "elapsed: sub-minute" "<1m" "$(n1_fmt_elapsed 30)"
    assert_eq "elapsed: minutes" "5m" "$(n1_fmt_elapsed 300)"
    assert_eq "elapsed: hours+minutes" "1h5m" "$(n1_fmt_elapsed 3900)"
    assert_eq "elapsed: empty input" "" "$(n1_fmt_elapsed '')"
    assert_eq "elapsed: non-numeric input" "" "$(n1_fmt_elapsed abc)"
}

# N1-55: main-thread answer relay (stop + bg-resume) for a child parked on a question.
test_queue_answer() {
    local tmp q out rc; tmp=$(mktemp -d)
    q="$tmp/n1home/queue/q1"; mkdir -p "$q" "$tmp/bin" "$tmp/repo"
    local af="$tmp/n1home/queue/.answer-T-1.txt"
    mkq() { # <status>
        printf -- '---\nqueue_id: q1\nrun_id: R1\nmode: tag\n---\n## Plan\n| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |\n|---|---|---|---|---|---|---|---|\n| 1 | T-1 | Fix | %s | %s | sonnet | %s | |\n\n## Runs\n| Ticket | Started | Exit | Outcome | PR | Session |\n|---|---|---|---|---|---|\n| T-1 | x | | | | 0000abcd |\n' \
            "$tmp/repo" "$tmp/n1home" "$1" > "$q/queue.md"
        printf '{"ticket":"T-1","step":"brainstorm","question":"Back-port?","options":["Back-port","Skip"],"recommended":"Back-port"}' > "$q/.question-T-1.json"
        : > "$q/events.jsonl"; rm -f "$tmp/log" "$tmp/prompt" "$tmp/fail-resume" "$tmp/no-full" "$q/.relay-T-1"
        echo blocked > "$tmp/state"
    }
    cat > "$tmp/bin/claude" <<'FAKEEOF'
#!/usr/bin/env bash
L="$FAKE_DIR/log"
case "$1" in
    agents) st=$(cat "$FAKE_DIR/state"); grep -q '^stop' "$L" 2>/dev/null && st=stopped
            if [ -f "$FAKE_DIR/no-full" ]; then printf '[{"id":"0000abcd","state":"%s"}]\n' "$st"
            else printf '[{"id":"0000abcd","sessionId":"0000abcd-1111-2222","state":"%s"}]\n' "$st"; fi ;;
    stop) echo "stop $2" >> "$L" ;;
    --bg) echo "resume $3" >> "$L"
          printf '%s' "$4" > "$FAKE_DIR/prompt"; [ ! -f "$FAKE_DIR/fail-resume" ] ;;
esac
FAKEEOF
    printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/sleep"
    chmod +x "$tmp/bin/claude" "$tmp/bin/sleep"
    ans() { [ -e "$af" ] || printf B > "$af"; rc=0; out=$(FAKE_DIR="$tmp" PATH="$tmp/bin:$PATH" n1_queue_answer "$tmp/n1home" "$@" 2>&1) || rc=$?; }

    # Happy path: hostile-looking answer reaches the child as one literal argv element.
    mkq awaiting-human
    # N1-60: seed the escalated event the runner would already have written (full question
    # packed into reason, as escalate() in scripts/n1-queue-run.sh does) before --answer runs.
    jq -nc '{ts:"t",queue:"q1",run_id:"R1",event:"escalated",ticket:"T-1",outcome:"",pr:"",
        session:"0000abcd",duration_s:null,
        reason:({question:"Back-port?",options:["Back-port","Skip"],recommended:"Back-port",rationale:""}|tostring)}' \
        >> "$q/events.jsonl"
    printf '%s' 'stale reason' > "$q/.esc-reason-T-1"
    printf '%s' "B; \$(touch $tmp/pwned) \"q\"" > "$af"
    ans T-1
    assert_eq "answer: rc 0" "0" "$rc"
    assert_eq "answer: stop then resume (full session id)" \
        "stop 0000abcd|resume 0000abcd-1111-2222" "$(paste -sd'|' "$tmp/log")"
    assert_eq "answer: prompt is prefixed literal answer" "[n1-queue answer] B; \$(touch $tmp/pwned) \"q\"" "$(cat "$tmp/prompt")"
    assert_eq "answer: never shell-interpolated" "no" "$([ -e "$tmp/pwned" ] && echo yes || echo no)"
    assert_eq "answer: answer file deleted after read" "no" "$([ -e "$af" ] && echo yes || echo no)"
    assert_eq "answer: question file removed" "no" "$([ -e "$q/.question-T-1.json" ] && echo yes || echo no)"
    assert_eq "answer: relay marker written" "yes" "$([ -e "$q/.relay-T-1" ] && echo yes || echo no)"
    assert_eq "answer: escalation marker cleared (N1-241)" "no" "$([ -e "$q/.esc-reason-T-1" ] && echo yes || echo no)"
    assert_eq "answer: answer_delivered event" "answer_delivered,T-1,0000abcd,R1" \
        "$(jq -r 'select(.event=="answer_delivered") | [.event,.ticket,.session,.run_id]|join(",")' "$q/events.jsonl")"
    assert_eq "N1-60: full question survives --answer + file removal" "Back-port?" \
        "$(jq -r 'select(.event=="escalated") | (.reason | fromjson?) | .question' "$q/events.jsonl")"

    # Size cap: 5000 chars -> 4000 + marker.
    mkq awaiting-human
    head -c 5000 /dev/zero | tr '\0' x > "$af"
    ans T-1
    # "[n1-queue answer] " (18) + 4000 + "... [truncated]" (15)
    assert_eq "answer: capped at 4000 chars" "4033" "$(wc -c < "$tmp/prompt")"

    # Refusals: no CLI side effects.
    mkq awaiting-human; rm -f "$q/.question-T-1.json"
    ans T-1
    assert_eq "answer: no question file -> rc 1" "1" "$rc"
    assert_eq "answer: no question file -> no claude calls" "no" "$([ -e "$tmp/log" ] && echo yes || echo no)"
    mkq in-progress
    ans T-1
    assert_eq "answer: row not awaiting-human -> rc 1" "1" "$rc"
    mkq awaiting-human; echo working > "$tmp/state"
    ans T-1
    assert_eq "answer: working session -> rc 1" "1" "$rc"
    assert_eq "answer: working session -> not stopped" "no" "$([ -e "$tmp/log" ] && echo yes || echo no)"
    mkq awaiting-human
    ans ../x
    assert_eq "answer: bad ticket id -> rc 1" "1" "$rc"
    assert_eq "answer: bad ticket id -> no file read/deleted (SEC-4)" "yes" "$([ -e "$af" ] && echo yes || echo no)"

    # Resume failure: question kept for retry, no answer_delivered, attach hint printed.
    mkq awaiting-human; touch "$tmp/fail-resume"
    ans T-1
    assert_eq "answer: resume fail -> rc 1" "1" "$rc"
    assert_eq "answer: resume fail -> question kept" "yes" "$([ -e "$q/.question-T-1.json" ] && echo yes || echo no)"
    assert_eq "answer: resume fail -> no event" "" "$(cat "$q/events.jsonl")"
    assert_eq "answer: resume fail -> interactive resume hint (session stopped)" "yes" \
        "$(case "$out" in *"claude --resume 0000abcd-1111-2222"*) echo yes ;; *) echo no ;; esac)"
    assert_eq "answer: resume fail -> no attach hint" "no" "$(case "$out" in *"claude attach"*) echo yes ;; *) echo no ;; esac)"
    assert_eq "answer: resume fail -> answer file deleted" "no" "$([ -e "$af" ] && echo yes || echo no)"
    # Retry after the failed resume: session already stopped -> resume only, no second stop.
    rm -f "$tmp/fail-resume"
    ans T-1
    assert_eq "answer: retry -> rc 0" "0" "$rc"
    assert_eq "answer: retry -> resume only" "stop 0000abcd|resume 0000abcd-1111-2222|resume 0000abcd-1111-2222" \
        "$(paste -sd'|' "$tmp/log")"

    # Full session id unresolvable: refuse before any stop/resume, keep the question, attach hint.
    mkq awaiting-human; touch "$tmp/no-full"
    ans T-1
    assert_eq "answer: no sessionId -> rc 1" "1" "$rc"
    assert_eq "answer: no sessionId -> no stop/resume" "no" "$([ -e "$tmp/log" ] && echo yes || echo no)"
    assert_eq "answer: no sessionId -> question kept" "yes" "$([ -e "$q/.question-T-1.json" ] && echo yes || echo no)"
    assert_eq "answer: no sessionId -> answer file deleted" "no" "$([ -e "$af" ] && echo yes || echo no)"
    assert_eq "answer: no sessionId -> attach hint" "yes" "$(case "$out" in *"claude attach 0000abcd"*) echo yes ;; *) echo no ;; esac)"
    rm -rf "$tmp"
}

test_status_table_claude_code() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    mk_status_queue "$tmp"
    mkdir -p "$tmp/bin"
    cat > "$tmp/bin/claude" <<'FAKEEOF'
#!/usr/bin/env bash
case "$1" in
    agents) echo '{"agents":[{"id":"0000abcd","state":"working"},{"id":"11112222","state":"blocked"}]}' ;;
    attach) echo "attached $2" ;;
esac
FAKEEOF
    chmod +x "$tmp/bin/claude"
    local out
    out=$(PATH="$tmp/bin:$PATH" n1_queue_status_table "$tmp/q.md" "$tmp/events.jsonl")
    assert_eq "status: T-1 terminal state" "pr" "$(echo "$out" | awk -F'\t' '$1=="T-1"{print $2}')"
    assert_eq "status: T-1 elapsed from events.jsonl" "1m" "$(echo "$out" | awk -F'\t' '$1=="T-1"{print $4}')"
    assert_eq "status: T-1 PR" "https://x/pr/1" "$(echo "$out" | awk -F'\t' '$1=="T-1"{print $6}')"
    assert_eq "status: T-2 live-overridden state" "in-progress" "$(echo "$out" | awk -F'\t' '$1=="T-2"{print $2}')"
    assert_eq "status: T-2 step from overview.md" "review" "$(echo "$out" | awk -F'\t' '$1=="T-2"{print $3}')"
    assert_eq "status: T-3 awaiting-human" "awaiting-human" "$(echo "$out" | awk -F'\t' '$1=="T-3"{print $2}')"
    assert_eq "status: T-3 attach command" "claude attach 11112222" "$(echo "$out" | awk -F'\t' '$1=="T-3"{print $7}')"
    assert_eq "status: T-4 escalated step from last headless Escalations line" "implementation" "$(echo "$out" | awk -F'\t' '$1=="T-4"{print $3}')"
    printf '## Finish\n- **Cleanup:** worktree:removed, branch:deleted (/w)\n' >> "$tmp/h/memory/T-2/overview.md"
    out=$(PATH="$tmp/bin:$PATH" n1_queue_status_table "$tmp/q.md" "$tmp/events.jsonl")
    assert_eq "N1-339 status: Cleanup field" "worktree:removed, branch:deleted (/w)" "$(awk -F'\t' '$1=="T-2"{print $8}' <<<"$out")"
    assert_eq "status: cost always em dash" "4" "$(echo "$out" | awk -F'\t' '$5=="\xe2\x80\x94"' | wc -l | tr -d ' ')"
}

# N1-622. Bug caught: --status printed "claude attach orca:task-3/d-3" in the Attach column of an awaiting Orca row.
test_status_table_orca_answer_hint() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    mk_status_queue "$tmp"
    sed -i 's#| 11112222 |#| orca:task-3/d-3 |#' "$tmp/q.md"
    mkdir -p "$tmp/bin"
    cat > "$tmp/bin/claude" <<'FAKEEOF'
#!/usr/bin/env bash
case "$1" in
    agents) echo '{"agents":[{"id":"0000abcd","state":"working"}]}' ;;
esac
FAKEEOF
    chmod +x "$tmp/bin/claude"
    local out
    out=$(PATH="$tmp/bin:$PATH" n1_queue_status_table "$tmp/q.md" "$tmp/events.jsonl")
    assert_eq "status: Orca row keeps awaiting-human" "awaiting-human" "$(awk -F'\t' '$1=="T-3"{print $2}' <<<"$out")"
    assert_eq "status: Orca row Attach is the --answer hint" '/n1:n1-queue --answer T-3 "<text>"' "$(awk -F'\t' '$1=="T-3"{print $7}' <<<"$out")"
}

test_status_table_running_step() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    mk_status_queue "$tmp"
    mkdir -p "$tmp/bin"
    printf '#!/usr/bin/env bash\ncase "$1" in agents) echo '"'"'{"agents":[{"id":"0000abcd","state":"working"}]}'"'"' ;; esac\n' > "$tmp/bin/claude"
    chmod +x "$tmp/bin/claude"
    local ov="$tmp/h/memory/T-2/overview.md" out
    _t2_step() { PATH="$tmp/bin:$PATH" n1_queue_status_table "$tmp/q.md" "$tmp/events.jsonl" | awk -F'\t' '$1=="T-2"{print $3}'; }
    assert_eq "running step: before begin shows last completed step" "review" "$(_t2_step)"
    # No N1_RUN_ID: the running step must still be written (subshell keeps env clean).
    ( source "$REPO_ROOT/lib/step.sh"; unset N1_RUN_ID; N1_HOME="$tmp/h" ID=T-2; n1_step_begin implementation 7 ) 2>/dev/null
    assert_eq "running step: begin shows current step" "implementation" "$(_t2_step)"
    assert_eq "running step: begin leaves step untouched" "review" "$(n1_read_frontmatter "$ov" step)"
    ( source "$REPO_ROOT/lib/step.sh"; unset N1_RUN_ID; N1_HOME="$tmp/h" ID=T-2; n1_step_end implementation 7 success ) 2>/dev/null
    assert_eq "running step: end sets step" "implementation" "$(n1_read_frontmatter "$ov" step)"
    assert_eq "running step: end clears current_step" "" "$(n1_read_frontmatter "$ov" current_step)"
    assert_eq "running step: after end falls back to step" "implementation" "$(_t2_step)"
}

# N1-859. Bug caught: n1_step_end overwrote step: escalated, so the queue row showed failed instead of escalated.
test_step_end_keeps_escalated() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    mkdir -p "$tmp/h/memory/T-1" "$tmp/h/memory/T-2"
    printf -- '---\nstep: escalated\n---\n' > "$tmp/h/memory/T-1/overview.md"
    printf -- '---\nstep: analysis\n---\n' > "$tmp/h/memory/T-2/overview.md"
    ( source "$REPO_ROOT/lib/step.sh"; unset N1_RUN_ID; N1_HOME="$tmp/h" ID=T-1; n1_step_end analysis 2 failed ) 2>/dev/null
    ( source "$REPO_ROOT/lib/step.sh"; unset N1_RUN_ID; N1_HOME="$tmp/h" ID=T-2; n1_step_end implementation 7 failed ) 2>/dev/null
    assert_eq "step end: escalated step kept" "escalated" "$(n1_read_frontmatter "$tmp/h/memory/T-1/overview.md" step)"
    assert_eq "step end: escalated child status" "escalated" "$(n1_queue_child_status "$tmp/h/memory/T-1/overview.md" 0 1)"
    assert_eq "step end: normal step rewritten on failed" "implementation" "$(n1_read_frontmatter "$tmp/h/memory/T-2/overview.md" step)"
}

# N1-470 AC6. Bug caught: a no-pr row missing from the terminal arm of the status table showed no step and no elapsed time.
test_status_table_no_pr() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    mk_status_queue "$tmp"
    mkdir -p "$tmp/h/memory/T-1" "$tmp/bin"
    printf -- '---\nstep: done\n---\n' > "$tmp/h/memory/T-1/overview.md"
    sed -i 's/| T-1 | A | \/r | \(.*\) | pr | |/| T-1 | A | \/r | \1 | no-pr | |/' "$tmp/q.md"
    printf '#!/usr/bin/env bash\ncase "$1" in agents) echo '"'"'{"agents":[]}'"'"' ;; esac\n' > "$tmp/bin/claude"; chmod +x "$tmp/bin/claude"
    local out; out=$(PATH="$tmp/bin:$PATH" n1_queue_status_table "$tmp/q.md" "$tmp/events.jsonl")
    assert_eq "status no-pr: state, step, elapsed, empty PR" "no-pr|done|1m|" \
        "$(echo "$out" | awk -F'\t' '$1=="T-1"{print $2 "|" $3 "|" $4 "|" $6}')"
}

# N1-617 AC7: a ticket with a ticket_added event reads "<KEY> (added)"; others unchanged.
test_status_table_added() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    mk_status_queue "$tmp"; mkdir -p "$tmp/bin"
    # fake claude as in test_status_table_no_pr: the table always runs `claude agents`; never reach a real one
    printf '#!/usr/bin/env bash\ncase "$1" in agents) echo '"'"'{"agents":[]}'"'"' ;; esac\n' > "$tmp/bin/claude"; chmod +x "$tmp/bin/claude"
    n1_queue_event "$tmp/events.jsonl" q r ticket_added ticket=T-4 reason="#4 pending"
    local out; out=$(PATH="$tmp/bin:$PATH" n1_queue_status_table "$tmp/q.md" "$tmp/events.jsonl" 2>/dev/null | cut -f1 | paste -sd,)
    assert_eq "status-added: marker on T-4 only" "T-1,T-2,T-3,T-4 (added)" "$out"
}

test_escalated_step_fallback() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    printf -- '---\nstep: escalated\n---\n\n## Escalations\n\n- no headless prefix here\n' > "$tmp/o.md"
    assert_eq "escalated step: falls back when no headless line" "escalated" \
        "$(_n1_queue_escalated_step "$tmp/o.md")"
}

test_status_table_pre_np197_fixture() {
    # copy of a real pre-NP-197 queue.md (no `host` frontmatter, no Session column
    # in Runs); events.jsonl absent — must degrade to Plan status without crashing
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    cat > "$tmp/queue.md" <<'FIXTUREEOF'
---
queue_id: n1-auto
mode: tag
story_id:
step: done
started: 2026-09-23T19:59:00Z
run_id: 20260923T195909Z
---
# Queue n1-auto

## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | TP-6 | Add short_url field to link responses | /home/maphsky/dev/test-project | /home/maphsky/.n1/test-project | sonnet | pr | |
| 2 | TP-7 | Replace X-API-Key header auth with hashed Bearer tokens | /home/maphsky/dev/test-project | /home/maphsky/.n1/test-project | sonnet | pr | |
| 3 | TP-8 | Generated slugs must be 8 characters long | /home/maphsky/dev/test-project | /home/maphsky/.n1/test-project | sonnet | deferred | |
| 4 | TP-8 | Generated slugs must be 8 characters long | /home/maphsky/dev/test-project | /home/maphsky/.n1/test-project | sonnet | escalated | deferred-retry |

## Excluded
| Ticket | Reason |
|--------|--------|
| TP-9 | blocked by TP-6 |
| TP-10 | story: run with --story TP-10 |

## Decision Ledger
| Step | Decision | Detail |
|------|----------|--------|

## Runs
| Ticket | Started | Exit | Outcome | PR |
|--------|---------|------|---------|----|
| TP-6 | 2026-09-23T19:59:09Z | 0 | pr | https://github.com/maphnet/test-project/pull/3 |
| TP-7 | 2026-09-23T20:21:28Z | 0 | pr | https://github.com/maphnet/test-project/pull/4 |
| TP-8 | 2026-09-23T20:51:22Z | 0 | failed |  |
| TP-8 | 2026-09-23T20:53:57Z | 0 | escalated |  |
FIXTUREEOF
    sed "s|/home/maphsky/.n1/test-project|$tmp/n1home|g" "$tmp/queue.md" > "$tmp/q" && mv "$tmp/q" "$tmp/queue.md"
    chmod 444 "$tmp/queue.md"
    mkdir -p "$tmp/bin"
    printf '#!/usr/bin/env bash\necho "[]"\n' > "$tmp/bin/claude"
    chmod +x "$tmp/bin/claude"
    local out rc=0
    out=$(PATH="$tmp/bin:$PATH" n1_queue_status_table "$tmp/queue.md" "$tmp/nonexistent-events.jsonl") || rc=$?
    assert_eq "pre-NP-197 fixture: exits 0" "0" "$rc"
    assert_eq "pre-NP-197 fixture: TP-6 status from Plan" "pr" \
        "$(echo "$out" | awk -F'\t' '$1=="TP-6"{print $2}')"
    assert_eq "pre-NP-197 fixture: TP-6 PR from Runs" "https://github.com/maphnet/test-project/pull/3" \
        "$(echo "$out" | awk -F'\t' '$1=="TP-6"{print $6}')"
}

test_held_helpers() {
    local tmp; tmp=$(mktemp -d)
    mk_held_plan "$tmp/q.md" pr
    assert_eq "held: blocker parsed" "T-1" "$(n1_queue_blocker_of "$tmp/q.md" 2)"
    assert_eq "held: no blocker on plain row" "" "$(n1_queue_blocker_of "$tmp/q.md" 1)"
    assert_eq "held: ticket status" "pr" "$(n1_queue_ticket_status "$tmp/q.md" T-1)"
    assert_eq "held: not launchable" "" "$(n1_queue_pending_rows "$tmp/q.md" | cut -f2)"
    assert_eq "held: blocker pr -> both still wait" "2" "$(n1_queue_held_sweep "$tmp/q.md")"
    mk_held_plan "$tmp/q.md" failed
    assert_eq "held: failed blocker -> chain skipped in plan order" "0" "$(n1_queue_held_sweep "$tmp/q.md")"
    assert_eq "held: T-2 skipped" "skip" "$(plan_cell "$tmp/q.md" 2 8)"
    assert_eq "held: T-2 reason" "blocked by T-1 (failed)" "$(plan_cell "$tmp/q.md" 2 9)"
    assert_eq "held: nothing left for next sweep" "0" "$(n1_queue_held_sweep "$tmp/q.md")"
    assert_eq "held: T-3 skipped" "blocked by T-2 (skip)" "$(plan_cell "$tmp/q.md" 3 9)"
    mk_held_plan "$tmp/q.md" pr
    n1_queue_held_expire "$tmp/q.md"
    assert_eq "held: expire" "skip|blocked by T-1 (not merged)" "$(plan_cell "$tmp/q.md" 2 8)|$(plan_cell "$tmp/q.md" 2 9)"
    rm -rf "$tmp"
}

# N1-114: a user merge of the blocker's PR releases its held rows (runner-side sweep).
test_held_user_merge() {
    local tmp P; tmp=$(mktemp -d); P="$tmp/bin:$PATH"
    mkdir -p "$tmp/bin" "$tmp/h/memory/T-1"
    printf -- '---\nstep: pr\n---\n# T\n\n## Pending\npr_url: https://github.com/o/r/pull/5\n' > "$tmp/h/memory/T-1/overview.md"
    git init -q -b main "$tmp/origin"
    git -C "$tmp/origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m init
    git clone -q "$tmp/origin" "$tmp/repo" 2>/dev/null
    git -C "$tmp/repo" checkout -q -b work
    git -C "$tmp/origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m blocker
    mkq() { mk_held_plan "$tmp/q.md" pr; sed -i "s#| /r | /h |#| $tmp/repo | $tmp/h |#g" "$tmp/q.md"; }
    fakegh() { printf '#!/bin/sh\n%s\n' "$1" > "$tmp/bin/gh"; chmod +x "$tmp/bin/gh"; }

    fakegh 'echo OPEN'; mkq
    assert_eq "user-merge: open PR -> both still wait" "2" "$(PATH="$P" n1_queue_held_sweep "$tmp/q.md")"
    assert_eq "user-merge: open PR -> T-2 held" "held" "$(plan_cell "$tmp/q.md" 2 8)"

    fakegh 'echo "boom: rate limited" >&2; echo "second line" >&2; exit 1'; mkq
    assert_eq "user-merge: gh error -> both still wait" "2" "$(PATH="$P" n1_queue_held_sweep "$tmp/q.md" 2>"$tmp/err")"
    assert_eq "user-merge: gh error -> T-2 held" "held" "$(plan_cell "$tmp/q.md" 2 8)"
    assert_eq "user-merge: first gh stderr line surfaced (CR-5)" "boom: rate limited" "$(cat "$tmp/err")"

    fakegh 'echo CLOSED'; mkq
    assert_eq "user-merge: closed PR -> chain skipped (CR-4)" "0" "$(PATH="$P" n1_queue_held_sweep "$tmp/q.md")"
    assert_eq "user-merge: closed PR -> T-2 skip" "skip|blocked by T-1 (PR closed)" "$(plan_cell "$tmp/q.md" 2 8)|$(plan_cell "$tmp/q.md" 2 9)"
    assert_eq "user-merge: closed PR -> T-3 skip" "skip" "$(plan_cell "$tmp/q.md" 3 8)"

    fakegh 'case "$*" in *"-- https://github.com/o/r/pull/5") echo MERGED main;; *) echo OPEN;; esac'; mkq
    sed -i 's#pr_url: .*#pr_url: https://evil.example/o/r/pull/5#' "$tmp/h/memory/T-1/overview.md"
    assert_eq "user-merge: non-GitHub pr_url -> not merged (SEC-2)" "held" "$(PATH="$P" n1_queue_held_sweep "$tmp/q.md" >/dev/null; plan_cell "$tmp/q.md" 2 8)"
    fakegh 'echo MERGED main'; mkq
    sed -i 's#pr_url: .*#pr_url: https://github.com/o$x/r/pull/5#' "$tmp/h/memory/T-1/overview.md"
    assert_eq "user-merge: owner outside [A-Za-z0-9._-] -> not merged (SEC-5c2)" "held" "$(PATH="$P" n1_queue_held_sweep "$tmp/q.md" >/dev/null; plan_cell "$tmp/q.md" 2 8)"
    sed -i 's#pr_url: .*#pr_url: https://github.com/o/r/pull/5#' "$tmp/h/memory/T-1/overview.md"

    fakegh 'echo MERGED release/x'; mkq
    assert_eq "user-merge: merged into non-default base -> both still wait" "2" "$(PATH="$P" n1_queue_held_sweep "$tmp/q.md" 2>/dev/null)"
    assert_eq "user-merge: merged into non-default base -> T-2 held" "held" "$(plan_cell "$tmp/q.md" 2 8)"

    fakegh 'case "$*" in *"-- https://github.com/o/r/pull/5") echo MERGED main;; *) echo OPEN;; esac'; mkq
    assert_eq "user-merge: merged -> released row still counted" "2" "$(PATH="$P" n1_queue_held_sweep "$tmp/q.md" 2>/dev/null)"
    assert_eq "user-merge: T-2 released" "pending|released: T-1 merged" "$(plan_cell "$tmp/q.md" 2 8)|$(plan_cell "$tmp/q.md" 2 9)"
    assert_eq "user-merge: T-3 waits on T-2" "held" "$(plan_cell "$tmp/q.md" 3 8)"
    assert_eq "user-merge: local default synced" "$(git -C "$tmp/origin" rev-parse main)" "$(git -C "$tmp/repo" rev-parse main)"

    mkq_story() { mkq; printf '\n## Story Branches\n| Repo | Branch |\n| :--- | --- |\n| %s | story/S-1 |\n' "$tmp/repo" >> "$tmp/q.md"; }
    fakegh 'echo MERGED story/S-1'; mkq_story
    assert_eq "user-merge story: merged into story branch -> T-2 released" "pending|released: T-1 merged" "$(PATH="$P" n1_queue_held_sweep "$tmp/q.md" >/dev/null 2>&1; plan_cell "$tmp/q.md" 2 8)|$(plan_cell "$tmp/q.md" 2 9)"
    fakegh 'echo MERGED main'; mkq_story
    assert_eq "user-merge story: merged into default -> T-2 still held" "held" "$(PATH="$P" n1_queue_held_sweep "$tmp/q.md" >/dev/null 2>&1; plan_cell "$tmp/q.md" 2 8)"

    git -C "$tmp/repo" remote set-url origin "$tmp/no-such-origin"; mkq
    assert_eq "user-merge: sync failure -> both still wait" "2" "$(PATH="$P" n1_queue_held_sweep "$tmp/q.md" 2>/dev/null)"
    assert_eq "user-merge: sync failure -> T-2 held" "held" "$(plan_cell "$tmp/q.md" 2 8)"
    rm -rf "$tmp"
}

# N1-292: in story mode a held row whose blocker's runner merge ended finish:<why> is skipped and names the blocker.
# MERGED into the story branch is checked first. Tag mode is unchanged (still held).
test_held_sweep_story_finish_skip() {
    local tmp sweep; tmp=$(mktemp -d)
    mk_bg "$tmp" hs "T-A:done" "T-B:done"
    n1_queue_row_status "$tmp/queue.md" 1 pr "finish:ci-red"
    n1_queue_row_status "$tmp/queue.md" 2 held "blocked_on T-A"
    mkdir -p "$tmp/n1home/memory/T-A"; gh_overview "$tmp/n1home/memory/T-A/overview.md" 1
    n1_queue_story_branch_set "$tmp/queue.md" "$tmp" story/S-1
    sweep() { PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp/fake" n1_queue_held_sweep "$tmp/queue.md" >/dev/null 2>&1; }
    echo "OPEN story/S-1" > "$tmp/fake/gh-state"; sweep
    assert_eq "held-story: finish:* blocker skips the dependent" "skip|blocked by T-A (finish:ci-red)" \
        "$(plan_cell "$tmp/queue.md" 2 8)|$(plan_cell "$tmp/queue.md" 2 9)"
    n1_queue_row_status "$tmp/queue.md" 2 held "blocked_on T-A"
    echo "MERGED story/S-1" > "$tmp/fake/gh-state"; sweep
    assert_eq "held-story: MERGED first, stale finish:* Reason still releases" "pending|released: T-A merged" \
        "$(plan_cell "$tmp/queue.md" 2 8)|$(plan_cell "$tmp/queue.md" 2 9)"
    n1_queue_row_status "$tmp/queue.md" 1 pr "merged"
    n1_queue_row_status "$tmp/queue.md" 2 held "blocked_on T-A"
    echo "OPEN story/S-1" > "$tmp/fake/gh-state"; sweep
    assert_eq "held-story: non-finish Reason keeps waiting" held "$(plan_cell "$tmp/queue.md" 2 8)"
    rm -rf "$tmp"
    tmp=$(mktemp -d)
    mk_bg "$tmp" hs "T-A:done" "T-B:done"
    n1_queue_row_status "$tmp/queue.md" 1 pr "finish:ci-red"
    n1_queue_row_status "$tmp/queue.md" 2 held "blocked_on T-A"
    mkdir -p "$tmp/n1home/memory/T-A"; gh_overview "$tmp/n1home/memory/T-A/overview.md" 1
    echo "OPEN main" > "$tmp/fake/gh-state"; sweep
    assert_eq "held-tag: finish:* blocker still held (tag mode unchanged)" held "$(plan_cell "$tmp/queue.md" 2 8)"
    rm -rf "$tmp"
}

# N1-64 CR-1: n1_queue_sync_default fast-forwards the blocker repo's local default branch.
test_sync_default() {
    local tmp origin repo; tmp=$(mktemp -d)
    origin="$tmp/origin"; repo="$tmp/repo"
    git init -q -b main "$origin"
    git -C "$origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m init
    git clone -q "$origin" "$repo" 2>/dev/null
    git -C "$repo" -c user.email=t@t -c user.name=t checkout -q -b other-branch
    git -C "$origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m new
    assert_eq "sync: checked out elsewhere, updates local ref" "0" "$(n1_queue_sync_default "$repo" >/dev/null 2>&1; echo $?)"
    git -C "$repo" checkout -q main
    assert_eq "sync: local main advanced" "$(git -C "$origin" rev-parse main)" "$(git -C "$repo" rev-parse main)"
    # N1-64 TQ-2: default branch checked out (the ff-only merge path, not the fetch-into-ref path).
    git -C "$origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m newer
    local before after; before=$(git -C "$repo" rev-parse HEAD)
    assert_eq "sync: ff-only path, default checked out" "0" "$(n1_queue_sync_default "$repo" >/dev/null 2>&1; echo $?)"
    after=$(git -C "$repo" rev-parse HEAD)
    assert_eq "sync: ff-only path advanced HEAD" "$(git -C "$origin" rev-parse main)" "$after"
    [ "$before" != "$after" ] && echo "PASS: sync: ff-only path actually moved HEAD" && PASS=$((PASS+1)) \
        || { echo "FAIL: sync: ff-only path actually moved HEAD"; FAIL=$((FAIL+1)); }
    git -C "$repo" remote set-url origin "$tmp/no-such-origin"
    assert_eq "sync: unreachable remote -> failure, no unblock" "1" "$(n1_queue_sync_default "$repo" >/dev/null 2>&1; echo $?)"
    rm -rf "$tmp"
}

# N1-290: story-branch helpers — the ## Story Branches mapping and the remote story/<ID> ensure.
test_story_branch_helpers() {
    local bad
    local tmp q before adv; tmp=$(mktemp -d); q="$tmp/q.md"
    # Mapping: read, upsert, fail closed.
    mk_held_plan "$q" pending
    assert_eq "story-map: no section -> empty, status 0" "|0" "$(n1_queue_story_branch_get "$q" /r; echo "|$?")"
    assert_eq "story-map: missing file -> empty, status 0" "|0" "$(n1_queue_story_branch_get "$tmp/none.md" /r; echo "|$?")"
    n1_queue_story_branch_set "$q" /r story/S-1
    n1_queue_story_branch_set "$q" /r story/S-1
    n1_queue_story_branch_set "$q" /r2 story/S-1
    assert_eq "story-map: get /r" "story/S-1" "$(n1_queue_story_branch_get "$q" /r)"
    assert_eq "story-map: get /r2" "story/S-1" "$(n1_queue_story_branch_get "$q" /r2)"
    assert_eq "story-map: unknown repo -> empty" "" "$(n1_queue_story_branch_get "$q" /other)"
    assert_eq "story-map: upsert keeps one row per repo" "1" "$(count_x "$q" '| /r | story/S-1 |')"
    assert_eq "story-map: one heading" "1" "$(count_x "$q" '## Story Branches')"
    assert_eq "story-map: ## Runs stays last" "## Runs" "$(grep '^## ' "$q" | tail -1)"
    n1_queue_story_branch_set "$q" /r story/S-9
    assert_eq "story-map: upsert replaces the branch" "story/S-9|0" "$(n1_queue_story_branch_get "$q" /r)|$(count_x "$q" '| /r | story/S-1 |')"
    n1_queue_story_branch_set "$q" '/x|y' story/S-1
    assert_eq "story-map: repo cell sanitized" "1" "$(count_x "$q" '| /xy | story/S-1 |')"
    assert_eq "story-map: sanitized key reads back" "story/S-1" "$(n1_queue_story_branch_get "$q" '/x|y')"
    printf -- '---\nmode: story\n---\n## Story Branches\n| Repo | Branch |\n| :--- | --- |\n| /keep | story/K |\n\n## Runs\n' > "$tmp/sp.md"
    n1_queue_story_branch_set "$tmp/sp.md" /new story/S-2
    n1_queue_story_branch_set "$tmp/sp.md" /keep story/K2
    assert_eq "story-map: spaced/aligned separator -> new row" "story/S-2" "$(n1_queue_story_branch_get "$tmp/sp.md" /new)"
    assert_eq "story-map: spaced/aligned separator -> upsert keeps row" "story/K2" "$(n1_queue_story_branch_get "$tmp/sp.md" /keep)"
    before=$(cksum < "$q")
    assert_eq "story-map: branch the cell would alter -> set fails" "1" "$(n1_queue_story_branch_set "$q" /r4 'story/S-1|evil'; echo $?)"
    assert_eq "story-map: rejected branch leaves file untouched" "$before" "$(cksum < "$q")"
    printf '\n## Story Branches\n' >> "$q"   # a second heading (portable; no GNU sed \n)
    before=$(cksum < "$q")
    assert_eq "story-map: duplicate heading -> set fails" "1" "$(n1_queue_story_branch_set "$q" /r3 story/S-1; echo $?)"
    assert_eq "story-map: duplicate heading -> file untouched" "$before" "$(cksum < "$q")"
    assert_eq "story-map: duplicate heading -> get fails closed" "|1" "$(n1_queue_story_branch_get "$q" /r; echo "|$?")"
    printf -- '---\nmode: story\n---\n## Plan\n' > "$tmp/noruns.md"
    assert_eq "story-map: no ## Runs -> set fails" "1" "$(n1_queue_story_branch_set "$tmp/noruns.md" /r story/S-1; echo $?)"

    # Ensure: cut from a freshly fetched origin/<default>, reuse an existing branch, fail with a reason.
    git init -q -b main "$tmp/origin"
    git -C "$tmp/origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m init
    git clone -q "$tmp/origin" "$tmp/repo" 2>/dev/null
    git -C "$tmp/origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m ahead
    before=$(git -C "$tmp/repo" rev-parse main)
    assert_eq "story-ensure: create -> 0" "0" "$(n1_queue_story_branch_ensure "$tmp/repo" S-1 main >/dev/null 2>&1; echo $?)"
    assert_eq "story-ensure: cut from the fetched origin/main" "$(git -C "$tmp/origin" rev-parse main)" "$(git -C "$tmp/origin" rev-parse refs/heads/story/S-1)"
    assert_eq "story-ensure: local main not moved" "$before" "$(git -C "$tmp/repo" rev-parse main)"
    assert_eq "story-ensure: no local story branch" "" "$(git -C "$tmp/repo" for-each-ref --format='%(refname)' refs/heads/story)"
    assert_eq "story-ensure: prints nothing on stdout" "" "$(n1_queue_story_branch_ensure "$tmp/repo" S-1 main 2>/dev/null)"
    adv=$(git -C "$tmp/origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit-tree -p refs/heads/story/S-1 -m story 'refs/heads/story/S-1^{tree}')
    git -C "$tmp/origin" update-ref refs/heads/story/S-1 "$adv"
    assert_eq "story-ensure: existing branch -> 0" "0" "$(n1_queue_story_branch_ensure "$tmp/repo" S-1 main >/dev/null 2>&1; echo $?)"
    assert_eq "story-ensure: existing branch not reset" "$adv" "$(git -C "$tmp/origin" rev-parse refs/heads/story/S-1)"
    assert_eq "story-ensure: empty story id -> 1" "1" "$(n1_queue_story_branch_ensure "$tmp/repo" '' main >/dev/null 2>&1; echo $?)"
    assert_eq "story-ensure: invalid story id -> 1" "1" "$(n1_queue_story_branch_ensure "$tmp/repo" 'S..1' main >/dev/null 2>&1; echo $?)"
    for bad in 'A|B' 'x;y' '"VEL-1"' '-x' 'a b' 'a/b' '$(id)'; do
        assert_eq "story-ensure: story id '$bad' -> 1, names the id" "n1-queue: story branch: invalid story id $bad" \
            "$(n1_queue_story_branch_ensure "$tmp/repo" "$bad" main 2>&1 >/dev/null | tail -1)"
    done
    assert_eq "story-ensure: bad ids push nothing" "story/S-1" "$(git -C "$tmp/origin" for-each-ref --format='%(refname:short)' refs/heads/story)"
    assert_eq "story-ensure: invalid default -> 1" "1" "$(n1_queue_story_branch_ensure "$tmp/repo" S-1 'ma..in' >/dev/null 2>&1; echo $?)"
    assert_eq "story-ensure: no such repo -> 1" "1" "$(n1_queue_story_branch_ensure "$tmp/nope" S-1 main >/dev/null 2>&1; echo $?)"
    printf '#!/bin/sh\nexit 1\n' > "$tmp/origin/.git/hooks/pre-receive"; chmod +x "$tmp/origin/.git/hooks/pre-receive"
    assert_eq "story-ensure: rejected push -> reason" "n1-queue: story branch: push of story/S-2 to origin failed in $tmp/repo" \
        "$(n1_queue_story_branch_ensure "$tmp/repo" S-2 main 2>&1 >/dev/null | tail -1)"
    rm -f "$tmp/origin/.git/hooks/pre-receive"
    git -C "$tmp/repo" remote set-url origin "$tmp/no-such-origin"
    assert_eq "story-ensure: unreachable origin -> reason" "n1-queue: story branch: ls-remote origin failed in $tmp/repo" \
        "$(n1_queue_story_branch_ensure "$tmp/repo" S-1 main 2>&1 >/dev/null | tail -1)"
    rm -rf "$tmp"
}

# N1-446: queue prefix creates queue/<id>; fresh=1 refuses a name already on origin; fresh=0 reuses; bad prefix/id refused.
test_queue_branch_ensure() {
    local tmp; tmp=$(mktemp -d)
    git init -q -b main "$tmp/origin"
    git -C "$tmp/origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m init
    git clone -q "$tmp/origin" "$tmp/repo" 2>/dev/null
    assert_eq "queue-ensure: fresh create -> 0" 0 "$(n1_queue_story_branch_ensure "$tmp/repo" sq-1 main queue 1 >/dev/null 2>&1; echo $?)"
    assert_eq "queue-ensure: queue/sq-1 on origin at main" "$(git -C "$tmp/origin" rev-parse main)" \
        "$(git -C "$tmp/origin" rev-parse -q --verify refs/heads/queue/sq-1)"
    assert_eq "queue-ensure: no story branch" "" "$(git -C "$tmp/origin" for-each-ref --format='%(refname)' refs/heads/story)"
    assert_eq "queue-ensure: fresh on an existing name -> refused" "n1-queue: queue branch: queue/sq-1 already exists on origin in $tmp/repo" \
        "$(n1_queue_story_branch_ensure "$tmp/repo" sq-1 main queue 1 2>&1 >/dev/null | tail -1)"
    assert_eq "queue-ensure: resume (fresh 0) reuses -> 0" 0 "$(n1_queue_story_branch_ensure "$tmp/repo" sq-1 main queue 0 >/dev/null 2>&1; echo $?)"
    assert_eq "queue-ensure: unknown prefix -> 1" 1 "$(n1_queue_story_branch_ensure "$tmp/repo" sq-1 main release >/dev/null 2>&1; echo $?)"
    assert_eq "queue-ensure: invalid id names the kind" "n1-queue: queue branch: invalid queue id a|b" \
        "$(n1_queue_story_branch_ensure "$tmp/repo" 'a|b' main queue 1 2>&1 >/dev/null | tail -1)"
    # N1-447: an optional 6th arg cuts the new branch at that commit (the predecessor tip) instead of origin/main.
    local b
    git -C "$tmp/origin" checkout -q -b p
    git -C "$tmp/origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m p
    git -C "$tmp/origin" checkout -q main
    git -C "$tmp/repo" fetch -q origin +refs/heads/p:refs/remotes/origin/p
    b=$(git -C "$tmp/repo" rev-parse refs/remotes/origin/p)
    assert_eq "queue-ensure: base sha -> 0" 0 "$(n1_queue_story_branch_ensure "$tmp/repo" sq-2 main queue 1 "$b" >/dev/null 2>&1; echo $?)"
    assert_eq "queue-ensure: cut at the base" "$b" "$(git -C "$tmp/origin" rev-parse -q --verify refs/heads/queue/sq-2)"
    assert_eq "queue-ensure: malformed base refused" "n1-queue: queue branch: invalid base abc" \
        "$(n1_queue_story_branch_ensure "$tmp/repo" sq-3 main queue 1 abc 2>&1 >/dev/null | tail -1)"
    assert_eq "queue-ensure: unknown base refused" "n1-queue: queue branch: base $(printf '%040d' 0 | tr 0 f) not in $tmp/repo" \
        "$(n1_queue_story_branch_ensure "$tmp/repo" sq-3 main queue 1 "$(printf '%040d' 0 | tr 0 f)" 2>&1 >/dev/null | tail -1)"
    rm -rf "$tmp"
}

# N1-291: n1_story_base — validated story branch for a story child; empty for non-story; rc 2 fails closed.
test_story_base() {
    sb() { ( unset N1_STORY_ID N1_STORY_BRANCH N1_QUEUE_RUN_ID; for kv in "$@"; do export "$kv"; done; n1_story_base 2>/dev/null; echo "|$?" ); }
    assert_eq "story-base: non-story -> empty, rc 0" "|0" "$(sb)"
    assert_eq "story-base: hand-run N1_STORY_ID only -> empty, rc 0" "|0" "$(sb N1_STORY_ID=S-1)"
    assert_eq "story-base: valid branch and id" "story/S-1|0" "$(sb N1_STORY_ID=S-1 N1_STORY_BRANCH=story/S-1)"
    assert_eq "story-base: branch without id" "story/S-1|0" "$(sb N1_STORY_BRANCH=story/S-1)"
    assert_eq "story-base: branch != story/<id> -> rc 2" "|2" "$(sb N1_STORY_ID=S-2 N1_STORY_BRANCH=story/S-1)"
    assert_eq "story-base: not under story/ -> rc 2" "|2" "$(sb N1_STORY_BRANCH=main)"
    assert_eq "story-base: dot-dot -> rc 2" "|2" "$(sb N1_STORY_BRANCH=story/a..b)"
    assert_eq "story-base: .lock (check-ref-format) -> rc 2" "|2" "$(sb N1_STORY_BRANCH=story/x.lock)"
    assert_eq "story-base: shell metachar -> rc 2" "|2" "$(sb 'N1_STORY_BRANCH=story/x;rm')"
    assert_eq "story-base: queue child lost its branch -> rc 2" "|2" "$(sb N1_STORY_ID=S-1 N1_QUEUE_RUN_ID=R1)"
    # N1-446: a queue integration branch is a valid base; the id pairing and fail-closed cases still hold.
    assert_eq "story-base: queue branch and id" "queue/sq-20261106T000000Z|0" \
        "$(sb N1_STORY_ID=sq-20261106T000000Z N1_STORY_BRANCH=queue/sq-20261106T000000Z)"
    assert_eq "story-base: queue branch != queue/<id> -> rc 2" "|2" "$(sb N1_STORY_ID=S-1 N1_STORY_BRANCH=queue/sq-1)"
    assert_eq "story-base: queue dot-dot -> rc 2" "|2" "$(sb N1_STORY_BRANCH=queue/a..b)"
    assert_eq "story-base: other prefix -> rc 2" "|2" "$(sb N1_STORY_BRANCH=release/x)"
    assert_eq "story-base: rc 2 explains on stderr" "yes" \
        "$( ( export N1_STORY_BRANCH=main; n1_story_base 2>&1 >/dev/null || : ) | grep -q 'invalid story branch' && echo yes || echo no)"
}

# N1-291: bg settings carry the story env only when N1_STORY_BRANCH is set; non-story JSON is unchanged.
test_story_bg_settings() {
    local plain story
    plain=$(unset N1_STORY_ID N1_STORY_BRANCH; N1_QUEUE_TAG= N1_QUEUE_DIR=/q _n1_queue_bg_settings R1)
    assert_eq "story-settings: non-story env keys and order unchanged" \
        "N1_HEADLESS,N1_QUEUE_RUN_ID,N1_QUEUE_TAG,N1_QUEUE_DIR,N1_PARENT_SESSION_ID,N1_UNATTENDED" \
        "$(jq -r '.env|keys_unsorted|join(",")' <<< "$plain")"
    story=$(N1_STORY_ID=S-1 N1_STORY_BRANCH=story/S-1 N1_QUEUE_TAG= N1_QUEUE_DIR=/q _n1_queue_bg_settings R1)
    assert_eq "story-settings: story keys present" "S-1,story/S-1" "$(jq -r '[.env.N1_STORY_ID,.env.N1_STORY_BRANCH]|join(",")' <<< "$story")"
    assert_eq "story-settings: story JSON = non-story JSON + two keys" "$plain" "$(jq -c '.env |= del(.N1_STORY_ID,.N1_STORY_BRANCH)' <<< "$story")"
    assert_eq "story-settings: id without branch adds nothing" "$plain" \
        "$(unset N1_STORY_BRANCH; N1_STORY_ID=S-1 N1_QUEUE_TAG= N1_QUEUE_DIR=/q _n1_queue_bg_settings R1)"
}



# --- child status (NP-219 deploy flag no longer a queue outcome) ---
test_child_status_deploy() {
    local tmp; tmp=$(mktemp -d)
    # N1-114: deploy_pending is not a queue outcome (queue children never run n1-finish).
    printf -- '---\nstep: pr\ndeploy_pending: true\n---\n\n## Pending\npr_url: https://x/pr/1\n' > "$tmp/ov.md"
    assert_eq "child-status: deploy_pending ignored -> pr" "pr" "$(n1_queue_child_status "$tmp/ov.md" 0)"
    printf -- '---\nstep: pr\ndeploy_pending: false\n---\n\n## Pending\npr_url: https://x/pr/1\n' > "$tmp/ov.md"
    assert_eq "child-status: deploy done -> pr" "pr" "$(n1_queue_child_status "$tmp/ov.md" 0)"
    printf -- '---\nstep: pr\n---\n\n## Pending\npr_url: https://x/pr/1\n' > "$tmp/ov.md"
    assert_eq "child-status: no delivery -> pr (unchanged)" "pr" "$(n1_queue_child_status "$tmp/ov.md" 0)"
    printf -- '---\nstep: escalated\n---\n' > "$tmp/ov.md"
    assert_eq "child-status: no delivery -> escalated (unchanged)" "escalated" "$(n1_queue_child_status "$tmp/ov.md" 1)"
    rm -rf "$tmp"
}

# NP-203: plan-time ## Decisions lookup and staleness gate.
test_decisions_and_stale() {
    local tmp rc out; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    cat > "$tmp/q.md" <<EOF
---
step: planned
planned_at: $(date -u +%Y-%m-%dT%H:%M:%SZ)
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | Fix A | /r | /h | sonnet | pending | |

## Decisions
| Ticket | Touches | Order | Stop-List Pre-Decision | Desc Checksum | Notes |
|--------|---------|-------|-------------------------|---------------|-------|
| T-1 | r:queue | | security: pre-authorize | 3821 | dup:T-9:continue |
| T-2 | r:queue,r:lib | after T-1 (r:queue) | | 42 | |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|--------|---------|------|---------|----|---------|
EOF
    assert_eq "decisions: pre-decision cell" "security: pre-authorize" "$(n1_queue_decisions_row "$tmp/q.md" T-1 | cut -f3)"
    assert_eq "decisions: notes cell" "dup:T-9:continue" "$(n1_queue_decisions_row "$tmp/q.md" T-1 | cut -f5)"
    assert_eq "decisions: order cell" "after T-1 (r:queue)" "$(n1_queue_decisions_row "$tmp/q.md" T-2 | cut -f2)"
    assert_eq "decisions: empty pre-decision stays empty" "" "$(n1_queue_decisions_row "$tmp/q.md" T-2 | cut -f3)"
    assert_eq "decisions: checksum after empty cell" "42" "$(n1_queue_decisions_row "$tmp/q.md" T-2 | cut -f4)"
    assert_eq "decisions: Plan/Runs rows never match" "" "$(n1_queue_decisions_row "$tmp/q.md" 1)"
    assert_eq "decisions: unknown ticket" "" "$(n1_queue_decisions_row "$tmp/q.md" T-404)"
    assert_eq "decisions: missing file" "" "$(n1_queue_decisions_row "$tmp/none.md" T-1)"

    assert_eq "stale: fresh plan" "fresh" "$(n1_queue_stale "$tmp/q.md" && echo stale || echo fresh)"
    n1_write_frontmatter "$tmp/q.md" planned_at "2020-01-01T00:00:00Z"
    assert_eq "stale: old plan" "stale" "$(n1_queue_stale "$tmp/q.md" && echo stale || echo fresh)"
    printf -- '---\nstep: planned\n---\n' > "$tmp/p.md"
    assert_eq "stale: missing planned_at counts as stale" "stale" "$(n1_queue_stale "$tmp/p.md" && echo stale || echo fresh)"
    n1_write_frontmatter "$tmp/q.md" planned_at "2099-01-01T00:00:00Z"
    assert_eq "stale: future planned_at counts as stale (SEC-L3)" "stale" "$(n1_queue_stale "$tmp/q.md" && echo stale || echo fresh)"

    # SEC-2: parser fails closed on a forged/duplicated ## Decisions block or duplicate row.
    cat > "$tmp/forged.md" <<'EOF'
## Decisions
| Ticket | Touches | Order | Stop-List Pre-Decision | Desc Checksum | Notes |
|--------|---------|-------|-------------------------|---------------|-------|
| T-1 | r:queue | | security: pre-authorize | 3821 | |

## Decisions
| Ticket | Touches | Order | Stop-List Pre-Decision | Desc Checksum | Notes |
|--------|---------|-------|-------------------------|---------------|-------|
| T-1 | r:evil | | security: pre-authorize | 9999 | |
EOF
    assert_eq "decisions: fails closed on duplicate ## Decisions heading" "" "$(n1_queue_decisions_row "$tmp/forged.md" T-1)"
    cat > "$tmp/dup_row.md" <<'EOF'
## Decisions
| Ticket | Touches | Order | Stop-List Pre-Decision | Desc Checksum | Notes |
|--------|---------|-------|-------------------------|---------------|-------|
| T-1 | r:queue | | security: pre-authorize | 3821 | |
| T-1 | r:evil | | security: pre-authorize | 9999 | |
EOF
    assert_eq "decisions: fails closed on duplicate row for the same ticket" "" "$(n1_queue_decisions_row "$tmp/dup_row.md" T-1)"

    # CR-2: write helper replaces the row and sanitizes cells (untrusted | / newline can't forge columns).
    n1_queue_decisions_write_row "$tmp/q.md" T-1 'r:queue|evil' $'multi\nline' 'security: pre-authorize' abc123 'note|d'
    assert_eq "decisions-write: touches sanitized" "r:queueevil" "$(n1_queue_decisions_row "$tmp/q.md" T-1 | cut -f1)"
    assert_eq "decisions-write: order sanitized (newline stripped)" "multi line" "$(n1_queue_decisions_row "$tmp/q.md" T-1 | cut -f2)"
    assert_eq "decisions-write: checksum replaced" "abc123" "$(n1_queue_decisions_row "$tmp/q.md" T-1 | cut -f4)"
    assert_eq "decisions-write: notes sanitized" "noted" "$(n1_queue_decisions_row "$tmp/q.md" T-1 | cut -f5)"
    assert_eq "decisions-write: other row untouched" "1" "$(grep -cxF '| T-2 | r:queue,r:lib | after T-1 (r:queue) | | 42 | |' "$tmp/q.md")"
    assert_eq "decisions-write: Ticket cell unchanged" "1" "$(grep -cxF '| T-1 | r:queueevil | multi line | security: pre-authorize | abc123 | noted |' "$tmp/q.md")"
    assert_eq "decisions-write: Plan row with the same ticket untouched" "1" "$(grep -cxF '| 1 | T-1 | Fix A | /r | /h | sonnet | pending | |' "$tmp/q.md")"

    # SEC-3: literal backslash-escapes (as awk -v would re-expand them) never split a row or forge a `|`.
    n1_queue_decisions_write_row "$tmp/q.md" T-1 't\n1' 'o\1741' 'security: pre-authorize' cksum2 'note\n|inject\174'
    assert_eq "decisions-write: literal \\n in touches doesn't split the row" "1" "$(grep -c '^| T-1 ' "$tmp/q.md")"
    assert_eq "decisions-write: literal \\174 in order never becomes a pipe" "o1741" "$(n1_queue_decisions_row "$tmp/q.md" T-1 | cut -f2)"
    assert_eq "decisions-write: literal \\n and \\174 in notes never forge a pipe" "noteninject174" "$(n1_queue_decisions_row "$tmp/q.md" T-1 | cut -f5)"

    # CR-5: write helper fails closed on a forged/duplicated ## Decisions heading, like the reader.
    cp "$tmp/forged.md" "$tmp/forged_write.md"
    rc=0; n1_queue_decisions_write_row "$tmp/forged_write.md" T-1 evil evil evil evil evil || rc=$?
    assert_eq "decisions-write: fails closed (nonzero) on duplicate ## Decisions heading (CR-5)" "1" "$rc"
    assert_eq "decisions-write: forged file left untouched on guard failure" "yes" \
        "$(diff -q "$tmp/forged.md" "$tmp/forged_write.md" >/dev/null && echo yes || echo no)"

    # SEC-1/SEC-3/SEC-5: content hash takes two file paths (never inline text), fails closed when either is missing.
    printf 'Title A' > "$tmp/t.txt"
    printf 'a description' > "$tmp/d.txt"
    h1=$(n1_queue_content_hash "$tmp/t.txt" "$tmp/d.txt")
    h2=$(n1_queue_content_hash "$tmp/t.txt" "$tmp/d.txt")
    assert_eq "content-hash: 64 hex chars (sha256)" "yes" "$(case "$h1" in [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) echo yes ;; *) echo "no: $h1" ;; esac)"
    assert_eq "content-hash: stable for identical input" "$h1" "$h2"
    printf 'a different description' > "$tmp/d2.txt"
    h3=$(n1_queue_content_hash "$tmp/t.txt" "$tmp/d2.txt")
    assert_eq "content-hash: changes with description" "yes" "$([ "$h1" != "$h3" ] && echo yes || echo no)"
    printf 'Title B' > "$tmp/t2.txt"
    h4=$(n1_queue_content_hash "$tmp/t2.txt" "$tmp/d.txt")
    assert_eq "content-hash: changes with title" "yes" "$([ "$h1" != "$h4" ] && echo yes || echo no)"
    rc=0; out=$(n1_queue_content_hash "$tmp/missing-title.txt" "$tmp/d.txt") || rc=$?
    assert_eq "content-hash: fails closed (empty, nonzero) when title file is missing (SEC-5)" "1 " "$rc $out"
    rc=0; out=$(n1_queue_content_hash "$tmp/t.txt" "$tmp/missing-desc.txt") || rc=$?
    assert_eq "content-hash: fails closed (empty, nonzero) when desc file is missing (SEC-5)" "1 " "$rc $out"
}

# NP-231: trusted-hash chain. N1's own description writes stay trusted; a human edit never does.
test_desc_hash_chain() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    local N1_HOME="$tmp/home" N1_QUEUE_DIR="$tmp/q" N1_QUEUE_RUN_ID="run-1"
    local f="$tmp/home/memory/T-1/.desc-hashes" rc h0 h1 h2 h3 h4
    mkdir -p "$N1_QUEUE_DIR" "$tmp/v" "$tmp/home/memory/T-2"
    printf 'Add retry' > "$tmp/v/title"
    printf 'v0' > "$tmp/v/d0"
    printf 'v0 + N1 enrichment' > "$tmp/v/d1"
    printf 'v0 + human scope' > "$tmp/v/d2"
    printf 'human scope + N1 enrichment' > "$tmp/v/d3"
    printf 'v0 + N1 enrichment + N1 estimate' > "$tmp/v/d4"
    h0=$(n1_queue_content_hash "$tmp/v/title" "$tmp/v/d0")
    h1=$(n1_queue_content_hash "$tmp/v/title" "$tmp/v/d1")
    h2=$(n1_queue_content_hash "$tmp/v/title" "$tmp/v/d2")
    h3=$(n1_queue_content_hash "$tmp/v/title" "$tmp/v/d3")
    h4=$(n1_queue_content_hash "$tmp/v/title" "$tmp/v/d4")
    cat > "$N1_QUEUE_DIR/queue.md" <<EOF
---
run_id: run-1
step: run
---
## Decisions
| Ticket | Touches | Order | Stop-List Pre-Decision | Desc Checksum | Notes |
|--------|---------|-------|-------------------------|---------------|-------|
| T-1 | | | security: pre-authorize | $h0 | |
| T-2 | | | security: pre-authorize | | |
EOF
    _chain_trusted() { n1_desc_hash_is_trusted "$1" "$2" && echo TRUSTED || echo UNTRUSTED; }
    # Mirrors the decision line in autonomy-headless.md § Content check (asserted verbatim in test_headless_plan_wiring).
    _chain_guard() {
        local NEW_HASH ID=T-1
        NEW_HASH=$(n1_queue_content_hash "$tmp/v/title" "$1") || NEW_HASH=""
        if [ -n "$NEW_HASH" ] && n1_desc_hash_is_trusted "$ID" "$NEW_HASH"; then echo MATCH; else echo MISMATCH; fi
    }

    assert_eq "chain: plan hash is trusted" "TRUSTED" "$(_chain_trusted T-1 "$h0")"
    assert_eq "chain: guard MATCH on the planned text" "MATCH" "$(_chain_guard "$tmp/v/d0")"
    assert_eq "chain: an unrecorded write is not trusted" "MISMATCH" "$(_chain_guard "$tmp/v/d1")"

    # N1 write after a trusted pre-write hash: recorded and accepted.
    rc=0; n1_desc_hash_record T-1 "$h0" "$h1" || rc=$?
    assert_eq "chain: record after a trusted pre-write hash succeeds" "0" "$rc"
    assert_eq "chain: record line is run_id<TAB>hash" "run-1	$h1" "$(cat "$f")"
    assert_eq "chain: guard MATCH after N1's own write" "MATCH" "$(_chain_guard "$tmp/v/d1")"
    assert_eq "chain: plan hash still trusted after a record" "TRUSTED" "$(_chain_trusted T-1 "$h0")"

    # Regression (AC): a human description edit after planning still produces MISMATCH.
    assert_eq "chain: human edit after planning -> MISMATCH" "MISMATCH" "$(_chain_guard "$tmp/v/d2")"

    # Untrusted pre-write hash: N1's write on top of a human edit is never recorded.
    rc=0; n1_desc_hash_record T-1 "$h2" "$h3" || rc=$?
    assert_eq "chain: record refuses an untrusted pre-write hash" "1" "$rc"
    assert_eq "chain: refused record leaves .desc-hashes untouched" "1" "$(wc -l < "$f" | tr -d ' ')"
    assert_eq "chain: N1 write over a human edit still -> MISMATCH" "MISMATCH" "$(_chain_guard "$tmp/v/d3")"

    # Chained N1 writes: a recorded hash is a valid pre-write hash for the next write; append never clobbers.
    rc=0; n1_desc_hash_record T-1 "$h1" "$h4" || rc=$?
    assert_eq "chain: record after a recorded pre-write hash succeeds" "0" "$rc"
    assert_eq "chain: record appends without clobbering prior lines" "2" "$(wc -l < "$f" | tr -d ' ')"
    assert_eq "chain: guard MATCH after a second N1 write" "MATCH" "$(_chain_guard "$tmp/v/d4")"

    # SEC-5: missing / unreadable .desc-hashes falls back to the plan hash only, never "accept all".
    mv "$f" "$f.bak"
    assert_eq "chain: missing .desc-hashes -> recorded hash untrusted" "UNTRUSTED" "$(_chain_trusted T-1 "$h1")"
    assert_eq "chain: missing .desc-hashes -> plan hash still trusted" "TRUSTED" "$(_chain_trusted T-1 "$h0")"
    mv "$f.bak" "$f"
    if [ "$(id -u)" -ne 0 ]; then
        chmod 000 "$f"
        assert_eq "chain: unreadable .desc-hashes -> recorded hash untrusted" "UNTRUSTED" "$(_chain_trusted T-1 "$h1")"
        assert_eq "chain: unreadable .desc-hashes -> plan hash still trusted" "TRUSTED" "$(_chain_trusted T-1 "$h0")"
        chmod 600 "$f"
    fi

    # Records are scoped to the run that wrote them.
    printf 'run-0\t%s\n' "$h2" >> "$f"
    assert_eq "chain: a hash recorded by another run is not trusted" "UNTRUSTED" "$(_chain_trusted T-1 "$h2")"

    # SEC-L1: no trustworthy plan -> nothing trusted, nothing recorded.
    assert_eq "chain: N1_QUEUE_RUN_ID unset -> plan hash untrusted" "UNTRUSTED" "$(N1_QUEUE_RUN_ID=""; _chain_trusted T-1 "$h0")"
    assert_eq "chain: N1_QUEUE_DIR unset -> recorded hash untrusted" "UNTRUSTED" "$(N1_QUEUE_DIR=""; _chain_trusted T-1 "$h1")"
    assert_eq "chain: queue.md run_id mismatch -> untrusted" "UNTRUSTED" "$(N1_QUEUE_RUN_ID=run-9; _chain_trusted T-1 "$h0")"
    assert_eq "chain: no plan -> record refused" "1" "$(N1_QUEUE_RUN_ID=""; n1_desc_hash_record T-1 "$h0" "$h1" && echo 0 || echo 1)"
    assert_eq "chain: refused records never touch the file" "3" "$(wc -l < "$f" | tr -d ' ')"

    # Empty plan checksum = no chain root, even when .desc-hashes names the hash.
    printf 'run-1\t%s\n' "$h1" > "$tmp/home/memory/T-2/.desc-hashes"
    assert_eq "chain: empty plan checksum -> recorded hash untrusted" "UNTRUSTED" "$(_chain_trusted T-2 "$h1")"

    # Malformed input fails closed.
    assert_eq "chain: empty hash untrusted" "UNTRUSTED" "$(_chain_trusted T-1 "")"
    assert_eq "chain: multi-line hash untrusted" "UNTRUSTED" "$(_chain_trusted T-1 "$(printf 'x\n%s' "$h0")")"
    assert_eq "chain: 63-char hash untrusted" "UNTRUSTED" "$(_chain_trusted T-1 "${h0:0:63}")"
    assert_eq "chain: path-like ticket id untrusted" "UNTRUSTED" "$(_chain_trusted '../T-1' "$h0")"
    assert_eq "chain: malformed post hash never recorded" "1" "$(n1_desc_hash_record T-1 "$h0" 'not-a-hash' && echo 0 || echo 1)"

    # TQ-2 (NP-231 CR-1/SEC-1): a stale .desc-pre.* left by a prior write site must not
    # launder a skipped Before step. Mirrors the Gate's `rm -f` (desc-hash-chain.md § Gate):
    # once cleared, a skipped Before leaves PRE unreadable, so the record fails closed
    # instead of reusing the previous site's trusted PRE hash.
    local M="$tmp/home/memory/T-1" PRE lines_before
    printf 'stale pre title' > "$M/.desc-pre.title"
    printf 'stale pre desc' > "$M/.desc-pre.txt"
    printf 'stale post title' > "$M/.desc-post.title"
    printf 'stale post desc' > "$M/.desc-post.txt"
    rm -f "$M"/.desc-pre.* "$M"/.desc-post.*
    PRE=$(n1_queue_content_hash "$M/.desc-pre.title" "$M/.desc-pre.txt") || PRE=""
    assert_eq "TQ-2: cleared pre files -> PRE hash empty when Before is skipped" "" "$PRE"
    lines_before=$(wc -l < "$f" | tr -d ' ')
    rc=0; n1_desc_hash_record T-1 "$PRE" "$h1" || rc=$?
    assert_eq "TQ-2: empty PRE -> record fails closed" "1" "$rc"
    assert_eq "TQ-2: .desc-hashes untouched by the failed record" "$lines_before" "$(wc -l < "$f" | tr -d ' ')"

    # TQ-3 (NP-231 cycle 2, SEC-1/SEC-5): a human title edit between the pre-write and
    # post-write fetch must never be laundered as an N1 write, even when the description
    # hash chain is otherwise trusted. Exercises the documented After snippet verbatim.
    printf 'Add retry' > "$M/.desc-pre.title"
    printf 'v0 + N1 enrichment' > "$M/.desc-pre.txt"
    printf 'Human retitled this' > "$M/.desc-post.title"
    printf 'v0 + N1 enrichment' > "$M/.desc-post.txt"
    local PRE POST
    PRE=$(n1_queue_content_hash "$M/.desc-pre.title" "$M/.desc-pre.txt")
    POST=$(n1_queue_content_hash "$M/.desc-post.title" "$M/.desc-post.txt")
    cmp -s "$M/.desc-pre.title" "$M/.desc-post.title" || POST=""
    assert_eq "TQ-3: title change clears POST before record" "" "$POST"
    lines_before=$(wc -l < "$f" | tr -d ' ')
    rc=0; n1_desc_hash_record T-1 "$PRE" "$POST" || rc=$?
    assert_eq "TQ-3: title-changed record fails closed" "1" "$rc"
    assert_eq "TQ-3: .desc-hashes untouched when the title changed" "$lines_before" "$(wc -l < "$f" | tr -d ' ')"
}

# N1-164: a description-mode Refined by N1 block edited after queue plan reads MISMATCH at intake.
# Runs the real fenced recipe from references/desc-hash-chain.md § Intake check.
test_refined_intake_check() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    local N1_HOME="$tmp/home" N1_QUEUE_DIR="$tmp/q" N1_QUEUE_RUN_ID="run-1"
    local M="$tmp/home/memory/T-7" h0 h5 rc
    mkdir -p "$N1_QUEUE_DIR" "$tmp/v" "$M"
    printf 'Add retry to uploader' > "$tmp/v/title"
    printf 'Retry failed uploads.\n\n*Refined by N1*\n### Scope\n- uploader only\n### Decisions\n- backoff: exponential [refined]\n### Acceptance Criteria\n- retries 3 times\n*End of Refined by N1*\n' > "$tmp/v/d0"
    printf 'Retry failed uploads.\n\n*Refined by N1*\n### Scope\n- uploader only\n### Decisions\n- backoff: linear [refined]\n### Acceptance Criteria\n- retries 3 times\n*End of Refined by N1*\n' > "$tmp/v/dec"
    printf 'Retry failed uploads.\n\n*Refined by N1*\n### Scope\n- uploader only\n### Decisions\n- backoff: exponential [refined]\n### Acceptance Criteria\n- retries 10 times\n*End of Refined by N1*\n' > "$tmp/v/ac"
    printf 'Retry failed uploads.\n\n*Refined by N1*\n### Scope\n- uploader only\n### Decisions\n- backoff: exponential [refined]\n### Acceptance Criteria\n- retries 3 times\n*End of Refined by N1*\n\n*Estimated by N1*\n' > "$tmp/v/d5"
    h0=$(n1_queue_content_hash "$tmp/v/title" "$tmp/v/d0")
    h5=$(n1_queue_content_hash "$tmp/v/title" "$tmp/v/d5")
    cat > "$N1_QUEUE_DIR/queue.md" <<EOF
---
run_id: run-1
step: run
---
## Decisions
| Ticket | Touches | Order | Stop-List Pre-Decision | Desc Checksum | Notes |
|--------|---------|-------|-------------------------|---------------|-------|
| T-7 | | | | $h0 | |
EOF
    # Run the real fenced recipe from the doc (minus the two `source` lines; lib/queue.sh is already loaded).
    # The section opens with the n1_desc_mark block (N1-326); take the block that holds the hash check.
    local recipe; recipe=$(awk 'index($0,"## Intake check")==1{f=1;next} f&&/^```bash/{b=1;buf="";next} b&&/^```/{if(buf~/n1_desc_hash_is_trusted/){printf "%s",buf;exit} b=0;next} b{buf=buf $0 "\n"}' "$REPO_ROOT/references/desc-hash-chain.md" | { grep -v '^source ' || true; } | sed 's/<ID>/T-7/g')
    assert_eq "intake: recipe extracted from doc" "1" "$(printf '%s' "$recipe" | grep -c n1_desc_hash_is_trusted || true)"
    _intake_check() { # <title-file|""> <desc-file|"">: "" = that file-write failed
        if [ -n "$1" ]; then cp "$1" "$M/.guard-live.title"; fi
        if [ -n "$2" ]; then cp "$2" "$M/.guard-live.txt"; fi
        eval "$recipe"
    }

    # AC2: block unchanged since plan is still used.
    assert_eq "intake: refined block unchanged since plan -> MATCH" "MATCH" "$(_intake_check "$tmp/v/title" "$tmp/v/d0")"
    assert_eq "intake: scratch files removed after the check" "0" "$(find "$M" -name '.guard-live.*' | wc -l | tr -d ' ')"
    # AC1/AC4: post-plan edit inside the block is detected.
    assert_eq "intake: Decision edited after plan -> MISMATCH" "MISMATCH" "$(_intake_check "$tmp/v/title" "$tmp/v/dec")"
    assert_eq "intake: AC edited after plan -> MISMATCH" "MISMATCH" "$(_intake_check "$tmp/v/title" "$tmp/v/ac")"
    printf 'Add retry to uploader v2' > "$tmp/v/title2"
    assert_eq "intake: title edited after plan -> MISMATCH" "MISMATCH" "$(_intake_check "$tmp/v/title2" "$tmp/v/d0")"
    # N1's own recorded write keeps the block trusted.
    assert_eq "intake: unrecorded later text -> MISMATCH" "MISMATCH" "$(_intake_check "$tmp/v/title" "$tmp/v/d5")"
    rc=0; n1_desc_hash_record T-7 "$h0" "$h5" || rc=$?
    assert_eq "intake: N1 write recorded" "0" "$rc"
    assert_eq "intake: N1's own recorded write -> MATCH" "MATCH" "$(_intake_check "$tmp/v/title" "$tmp/v/d5")"
    # Fail closed (SEC-5).
    assert_eq "intake: failed description file-write -> MISMATCH" "MISMATCH" "$(_intake_check "$tmp/v/title" "")"
}

# NP-231: vague-title heuristic behind the queue's "no usable content" exclusion.
test_title_vague() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    _vague() { printf '%s' "$1" > "$tmp/t"; n1_title_vague "$tmp/t" && echo vague || echo ok; }
    assert_eq "title-vague: one word" "vague" "$(_vague 'Fix')"
    assert_eq "title-vague: three words" "vague" "$(_vague 'Fix the thing')"
    assert_eq "title-vague: four words is usable" "ok" "$(_vague 'Add retry to uploader')"
    assert_eq "title-vague: normal title" "ok" "$(_vague 'Brief thin queue tickets at plan time')"
    assert_eq "title-vague: key prefix stripped before counting" "vague" "$(_vague 'NP-231: fix it')"
    assert_eq "title-vague: key-prefixed normal title" "ok" "$(_vague 'NP-231: brief thin queue tickets at plan time')"
    assert_eq "title-vague: empty title" "vague" "$(_vague '')"
    rm -f "$tmp/t"
    assert_eq "title-vague: missing file fails closed (vague -> excluded)" "vague" "$(n1_title_vague "$tmp/t" && echo vague || echo ok)"
    printf '$(touch %s/pwned) `touch %s/pwned2`' "$tmp" "$tmp" > "$tmp/t"
    n1_title_vague "$tmp/t" || true
    assert_eq "title-vague: title text is never executed (SEC-1)" "no" "$([ -e "$tmp/pwned" ] || [ -e "$tmp/pwned2" ] && echo yes || echo no)"
}









# N1-524: a description line makes a blocker only when the dependency phrase applies to the key.
test_desc_blockers() {
    local rc
    db() { n1_queue_desc_blockers "$1" <<< "$2" | paste -sd, -; }
    assert_eq "desc-blockers: VEL-4162 line 1 (key in a later clause) yields nothing" "" \
        "$(db VEL-4162 'Map the error after missing_required_input ... The draft API (VEL-4137, VEL-4146) reuses the same path.')"
    assert_eq "desc-blockers: VEL-4162 line 2 (needs, parenthesized key) yields nothing" "" \
        "$(db VEL-4162 'Out: ... new sources and needs (VEL-4166)')"
    assert_eq "desc-blockers: blocked by" "VEL-4137" "$(db VEL-4162 'Blocked by VEL-4137')"
    assert_eq "desc-blockers: depends on, word between" "VEL-4137" "$(db VEL-4162 'This depends on the VEL-4137 work.')"
    assert_eq "desc-blockers: requires a key list" "VEL-4137,VEL-4146" "$(db VEL-4162 'Requires VEL-4137 and VEL-4146.')"
    assert_eq "desc-blockers: label form Blocked by:" "VEL-4137" "$(db VEL-4162 'Blocked by: VEL-4137')"
    assert_eq "desc-blockers: markdown label Depends on:" "VEL-4137" "$(db VEL-4162 '**Depends on:** VEL-4137')"
    assert_eq "desc-blockers: after" "VEL-4137" "$(db VEL-4162 'Start after VEL-4137 merges')"
    assert_eq "desc-blockers: comma list after one phrase" "VEL-1,VEL-2,VEL-3" "$(db VEL-4162 'blocked by VEL-1, VEL-2 and VEL-3')"
    assert_eq "desc-blockers: lowercase key uppercased" "VEL-4137" "$(db VEL-4162 'blocked by vel-4137')"
    assert_eq "desc-blockers: self key skipped" "" "$(db VEL-4162 'Blocked by VEL-4162')"
    assert_eq "desc-blockers: other prefix ignored" "" "$(db VEL-4162 'Blocked by OTHER-12')"
    assert_eq "desc-blockers: trigger must be a whole word" "" "$(db VEL-4162 'thereafter VEL-4137')"
    assert_eq "desc-blockers: bare needs is not a trigger" "" "$(db VEL-4162 'needs VEL-4137')"
    assert_eq "desc-blockers: more than 3 words between is no match" "" "$(db VEL-4162 'after we finish the API work VEL-4137')"
    assert_eq "desc-blockers: multi-line, deduped, first-seen order" "VEL-1,VEL-2" \
        "$(db VEL-4162 "$(printf 'Blocked by VEL-1\nDepends on VEL-2\nblocked by VEL-1')")"
    assert_eq "desc-blockers: empty description" "" "$(db VEL-4162 '')"
    n1_queue_desc_blockers 'V.*-1' <<< 'Blocked by V.*-1' >/dev/null && rc=0 || rc=$?
    assert_eq "desc-blockers: invalid self key refused" "1" "$rc"
}

# NP-203: overlapping tickets run in creation order; disjoint tickets keep input order.
test_overlap_order() {
    local out
    out=$(printf '%s\t%s\n' 'T-5' 'r:queue, r:lib' 'T-2' 'r:docs' 'T-3' 'R:Queue' 'T-9' '' | n1_queue_overlap_order)
    assert_eq "overlap: execution order" "T-2,T-3,T-5,T-9" "$(printf '%s\n' "$out" | cut -f1 | paste -sd, -)"
    assert_eq "overlap: note on the reordered ticket" "after T-3 (r:queue)" "$(printf '%s\n' "$out" | awk -F'\t' '$1=="T-5"{print $2}')"
    assert_eq "overlap: unrelated ticket flags its own silent shift" "moved up (unrelated overlap elsewhere)" "$(printf '%s\n' "$out" | awk -F'\t' '$1=="T-2"{print $2}')"
    assert_eq "overlap: empty touches never overlaps" "" "$(printf '%s\n' "$out" | awk -F'\t' '$1=="T-9"{print $2}')"
    out=$(printf '%s\t%s\n' 'T-7' 'a' 'T-1' 'b' | n1_queue_overlap_order)
    assert_eq "overlap: disjoint keeps input order" "T-7,T-1" "$(printf '%s\n' "$out" | cut -f1 | paste -sd, -)"
    out=$(printf '%s\t%s\n' 'T-8' 'x' 'T-4' 'y' 'T-6' 'x,y' | n1_queue_overlap_order)
    assert_eq "overlap: transitive chain" "T-4,T-6,T-8" "$(printf '%s\n' "$out" | cut -f1 | paste -sd, -)"
    # N1-524: a held row runs after its in-plan blocker and never holds back unblocked overlappers.
    out=$(printf '%s\t%s\t%s\n' 'T-1' 'r:a' 'T-5' 'T-2' 'r:a' '' 'T-3' 'r:a' '' 'T-5' 'r:b' '' | n1_queue_overlap_order)
    assert_eq "overlap: unblocked overlappers not behind a held row" "T-2,T-3,T-5,T-1" "$(printf '%s\n' "$out" | cut -f1 | paste -sd, -)"
    assert_eq "overlap: held row noted after its nearest overlapper" "after T-3 (r:a)" "$(printf '%s\n' "$out" | awk -F'\t' '$1=="T-1"{print $2}')"
    out=$(printf '%s\t%s\t%s\n' 'T-1' 'x' 'T-2' 'T-2' 'y' '' 'T-3' 'x' '' | n1_queue_overlap_order)
    assert_eq "overlap: held row waits for a higher-numbered unblocked overlapper" "T-2,T-3,T-1" "$(printf '%s\n' "$out" | cut -f1 | paste -sd, -)"
    out=$(printf '%s\t%s\t%s\n' 'T-1' 'x' 'T-4' 'T-4' 'x' '' | n1_queue_overlap_order)
    assert_eq "overlap: held row after its in-plan blocker" "T-4,T-1" "$(printf '%s\n' "$out" | cut -f1 | paste -sd, -)"
    out=$(printf '%s\t%s\t%s\n' 'T-1' 'x' 'T-99' 'T-2' 'x' '' | n1_queue_overlap_order)
    assert_eq "overlap: blocker outside the input ignored" "T-1,T-2" "$(printf '%s\n' "$out" | cut -f1 | paste -sd, -)"
    out=$(printf '%s\t%s\t%s\n' 'T-1' 'x' 'T-2' 'T-2' 'y' 'T-1' | n1_queue_overlap_order)
    assert_eq "overlap: blocker cycle still prints every row once" "T-1,T-2" "$(printf '%s\n' "$out" | cut -f1 | paste -sd, -)"
}

# N1-303: plan-time schedule (every earlier Touches overlapper is a predecessor), its wave line, and the
# saved ## Schedule section reproducing the preview's line.
test_schedule_helpers() {
    local out d q rc
    out=$(printf '%s\t%s\n' 'T-1' 'r:a' 'T-2' 'r:b' 'T-3' 'r:a, R:B' 'T-4' '' | n1_queue_overlap_preds)
    assert_eq "schedule: every earlier overlapper is a predecessor (non-transitive)" \
        "T-1|;T-2|;T-3|T-1,T-2;T-4|" "$(printf '%s\n' "$out" | tr '\t' '|' | paste -sd';' -)"
    assert_eq "schedule: wave line" "wave 1: T-1, T-2, T-4 | wave 2: T-3 (after T-1, T-2)" "$(n1_queue_waves <<< "$out")"
    assert_eq "schedule: ticket example" "wave 1: N1-277, N1-284 | wave 2: N1-278 (after N1-277), N1-285 (after N1-284)" \
        "$(printf '%s\t%s\n' N1-277 r:q N1-284 r:w N1-278 r:q N1-285 r:w | n1_queue_overlap_preds | n1_queue_waves)"
    assert_eq "schedule: display-only held edge lands in a later wave" "wave 1: T-1, T-2 | wave 2: T-3 (after T-1)" \
        "$({ printf '%s\t%s\n' T-1 a T-2 b T-3 c | n1_queue_overlap_preds; printf '%s\t%s\n' T-3 T-1; } | n1_queue_waves)"
    assert_eq "schedule: an empty held line is ignored" "wave 1: T-1" "$({ printf '%s\t%s\n' T-1 a | n1_queue_overlap_preds; printf '%s\t%s\n'; } | n1_queue_waves)"

    d=$(mktemp -d); q="$d/queue.md"
    cat > "$q" <<'EOF'
---
step: planned
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | a | /r | /h | sonnet | pending | |
| 2 | T-2 | b | /r | /h | sonnet | pending | |
| 3 | T-3 | c | /r | /h | sonnet | pending | |
| 4 | T-4 | d | /r | /h | sonnet | skip | status changed |

## Decisions
| Ticket | Touches | Order | Stop-List Pre-Decision | Desc Checksum | Notes |
|--------|---------|-------|-------------------------|---------------|-------|
| T-1 | r:a |  |  |  |  |
| T-2 | r:b |  |  |  |  |
| T-3 | r:a, r:b |  |  |  |  |
| T-4 | r:a |  |  |  |  |

## Decision Ledger
| Step | Decision | Detail |
|------|----------|--------|

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|--------|---------|------|---------|----|---------|
EOF
    assert_eq "schedule: missing section reads as no predecessors" "" "$(n1_queue_schedule_rows "$q")"
    n1_queue_schedule_write "$q"
    assert_eq "schedule: section inserted once (legacy plan)" "1" "$(grep -c '^## Schedule$' "$q" || true)"
    assert_eq "schedule: ## Runs stays last" "## Runs" "$(grep '^## ' "$q" | tail -1)"
    assert_eq "schedule: rows from pending/held Plan rows only" "T-1|;T-2|;T-3|T-1,T-2" \
        "$(n1_queue_schedule_rows "$q" | tr '\t' '|' | paste -sd';' -)"
    assert_eq "schedule: saved plan reproduces the preview line" \
        "$(printf '%s\t%s\n' T-1 r:a T-2 r:b T-3 'r:a, r:b' | n1_queue_overlap_preds | n1_queue_waves)" "$(n1_queue_plan_waves "$q")"
    cp "$q" "$d/before.md"; n1_queue_schedule_write "$q"
    assert_eq "schedule: rewrite is idempotent" "yes" "$(cmp -s "$q" "$d/before.md" && echo yes || echo no)"
    n1_queue_row_status "$q" 2 held "blocked_on T-1"
    assert_eq "schedule: saved plan shows held Blocks edges" \
        "wave 1: T-1 | wave 2: T-2 (after T-1) | wave 3: T-3 (after T-1, T-2)" "$(n1_queue_plan_waves "$q")"
    awk '{ if ($0 == "| T-3 | T-1,T-2 |") print "| T-3 | T-1, rm -rf x, T-2 |"; else print }' "$q" > "$d/forged.md"
    assert_eq "schedule: non-key After entries are dropped" "T-1,T-2" \
        "$(n1_queue_schedule_rows "$d/forged.md" | awk -F'\t' '$1 == "T-3" { print $2 }')"
    awk '/^## Decision Ledger$/ { print "## Schedule" } { print }' "$q" > "$d/dup.md"
    assert_eq "schedule: duplicated heading reads nothing" "" "$(n1_queue_schedule_rows "$d/dup.md")"
    rc=0; n1_queue_schedule_write "$d/dup.md" || rc=$?
    assert_eq "schedule: duplicated heading refuses the write" "1" "$rc"
    rm -rf "$d"
}

# N1-303: per-tick eligibility from ## Schedule: released at pr (merged when the queue merges its own PRs),
# hard edge on a dead or unknown predecessor, waits otherwise; no section = every pending row.
test_eligible_rows() {
    local d q
    d=$(mktemp -d); q="$d/queue.md"
    cat > "$q" <<'EOF'
---
step: run
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | a | /r | /h | sonnet | pr | |
| 2 | T-2 | b | /r | /h | sonnet | pending | |
| 3 | T-3 | c | /r | /h | sonnet | pending | |
| 4 | T-4 | d | /r | /h | sonnet | failed | child-exited-incomplete |
| 5 | T-5 | e | /r | /h | sonnet | pending | |
| 6 | T-6 | f | /r | /h | sonnet | pending | |
| 7 | T-7 | g | /r | /h | sonnet | pending | |

## Schedule
| Ticket | After |
|--------|-------|
| T-2 | T-1 |
| T-3 | T-2 |
| T-5 | T-4 |
| T-6 | T-9 |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|--------|---------|------|---------|----|---------|
| T-1 | 2026-11-03T00:00:00Z | 0 | pr | https://x/pr/1 | s1 |
EOF
    cp "$q" "$d/merge.md"
    awk '/^## Schedule$/ { s = 1; next } s && /^## / { s = 0 } !s' "$q" > "$d/legacy.md"
    assert_eq "eligible: no-merge mode releases at pr, waits on pending" "T-2,T-7" \
        "$(n1_queue_eligible_rows "$q" false | cut -f2 | paste -sd, -)"
    assert_eq "eligible: failed predecessor skips the successor" "skip" "$(plan_cell "$q" 5 8)"
    assert_eq "eligible: skip reason names it" "yes" "$(case "$(plan_cell "$q" 5 9)" in *"predecessor T-4 failed"*) echo yes ;; *) echo no ;; esac)"
    assert_eq "eligible: predecessor not in plan skips too" "skip" "$(plan_cell "$q" 6 8)"
    assert_eq "eligible: waiting row stays pending" "pending" "$(plan_cell "$q" 3 8)"
    assert_eq "eligible: merge mode waits for a merged predecessor" "T-7" \
        "$(n1_queue_eligible_rows "$d/merge.md" true | cut -f2 | paste -sd, -)"
    awk '{ if ($0 ~ /^\| T-1 \|/ && $0 ~ /\| pr \|/) sub(/\| pr \|/, "| merged |"); print }' "$d/merge.md" > "$d/m2.md"
    assert_eq "eligible: merge mode releases once Runs Outcome is merged" "T-2,T-7" \
        "$(n1_queue_eligible_rows "$d/m2.md" true | cut -f2 | paste -sd, -)"
    assert_eq "eligible: no ## Schedule lists every pending row" "T-2,T-3,T-5,T-6,T-7" \
        "$(n1_queue_eligible_rows "$d/legacy.md" false | cut -f2 | paste -sd, -)"
    assert_eq "eligible: same columns as pending_rows" "$(n1_queue_pending_rows "$d/legacy.md" | head -1)" \
        "$(n1_queue_eligible_rows "$d/legacy.md" false | head -1)"
    # mixed homes: the callback decides per predecessor home (T-1 lives in /h; only /hm merges)
    mh() { [ "$1" = /hm ]; }
    assert_eq "eligible: per-home merge fn, predecessor home not merging releases at pr" "T-2,T-7" \
        "$(n1_queue_eligible_rows "$d/merge.md" mh | cut -f2 | paste -sd, -)"
    sed 's#^| 1 | T-1 | a | /r | /h |#| 1 | T-1 | a | /r | /hm |#' "$d/merge.md" > "$d/mixed.md"
    assert_eq "eligible: per-home merge fn, predecessor home merging waits" "T-7" \
        "$(n1_queue_eligible_rows "$d/mixed.md" mh | cut -f2 | paste -sd, -)"
    n1_queue_gated_expire "$d/merge.md"
    assert_eq "eligible: gated expiry skips the waiting rows" "skip,skip" "$(plan_cell "$d/merge.md" 2 8),$(plan_cell "$d/merge.md" 3 8)"
    rm -rf "$d"
}

# N1-362: an obsolete-ticket escalation (Headless Guard marker + no PR + no diff) releases overlap and held successors;
# any missing piece fails closed. Bugs caught: successors of an obsolete row skipped; a marker alone, a recorded PR, a
# commit past the branch-point, a dirty tree, another escalation or a missing workspace treated as obsolete.
test_obsolete_release() {
    local d h ws ov q
    d=$(mktemp -d); h="$d/h"; ws="$d/ws"; ov="$h/memory/T-1/overview.md"; mkdir -p "${ov%/*}"
    gc() { git -C "$ws" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m "$1"; }
    git init -q "$ws"; gc base
    git -C "$ws" rev-parse HEAD > "$h/memory/T-1/branch-point"
    ob() { n1_queue_child_obsolete T-1 "$h" "$d/norepo" && echo yes || echo no; }
    printf -- '---\nstep: escalated\nworkspace_path: %s\n---\n## Escalations\n- [headless] analysis: ticket obsolete: already on main\n' "$ws" > "$ov"
    assert_eq "obsolete: marker + no PR + no diff" yes "$(ob)"
    touch "$ws/f"; assert_eq "obsolete: dirty tree fails closed" no "$(ob)"; rm -f "$ws/f"
    gc work; assert_eq "obsolete: commit past branch-point fails closed" no "$(ob)"
    git -C "$ws" rev-parse HEAD > "$h/memory/T-1/branch-point"
    printf '## Pending\npr_url: https://github.com/o/r/pull/1\n' >> "$ov"
    assert_eq "obsolete: recorded PR fails closed" no "$(ob)"
    # Guard-shaped overview: Escalations followed by a Decision Ledger table; entry written via the helper (N1-362 CR-1)
    printf -- '---\nstep: escalated\nworkspace_path: %s\n---\n## Escalations\n\n## Decision Ledger\n\n| Step |\n|------|\n| analysis |\n' "$ws" > "$ov"
    n1_append_escalation "$ov" '- [headless] analysis: ticket obsolete: already on main'
    assert_eq "obsolete: entry written by helper before a ledger is readable" yes "$(ob)"
    gc ahead; git -C "$ws" rev-parse HEAD > "$h/memory/T-1/branch-point"; git -C "$ws" reset -q --hard HEAD~1
    assert_eq "obsolete: HEAD behind branch-point fails closed" no "$(ob)"
    git -C "$ws" rev-parse HEAD > "$h/memory/T-1/branch-point"
    printf -- '---\nstep: escalated\nworkspace_path: %s\n---\n## Escalations\n- [headless] analysis: ticket obsolete? options: A | B\n' "$ws" > "$ov"
    assert_eq "obsolete: similarly worded question fails closed" no "$(ob)"
    printf -- '---\nstep: escalated\nworkspace_path: %s\n---\n## Escalations\n- [headless] analysis: Pick a DB?, options: A | B (blocked-move: moved)\n' "$ws" > "$ov"
    assert_eq "obsolete: other escalation fails closed" no "$(ob)"
    printf -- '---\nstep: escalated\nworkspace_path: %s\n---\n## Escalations\n- [headless] analysis: ticket obsolete: x\n' "$d/gone" > "$ov"
    assert_eq "obsolete: missing workspace fails closed" no "$(ob)"
    rm -f "$h/memory/T-1/branch-point"
    printf -- '---\nstep: escalated\nworkspace_path: %s\n---\n## Escalations\n- [headless] analysis: ticket obsolete: x\n' "$ws" > "$ov"
    assert_eq "obsolete: missing branch-point fails closed" no "$(ob)"

    q="$d/q.md"
    cat > "$q" <<'EOF'
---
step: run
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | a | /r | /h | sonnet | escalated | obsolete |
| 2 | T-2 | b | /r | /h | sonnet | pending | |
| 3 | T-3 | c | /r | /h | sonnet | escalated | |
| 4 | T-4 | d | /r | /h | sonnet | pending | |

## Schedule
| Ticket | After |
|--------|-------|
| T-2 | T-1 |
| T-4 | T-3 |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|--------|---------|------|---------|----|---------|
EOF
    assert_eq "obsolete: overlap successor eligible" "T-2" "$(n1_queue_eligible_rows "$q" false | cut -f2 | paste -sd, -)"
    assert_eq "obsolete: plain escalated predecessor still skips" "skip" "$(plan_cell "$q" 4 8)"
    mk_held_plan "$q" escalated; n1_queue_row_status "$q" 1 escalated obsolete
    assert_eq "obsolete: held sweep counts the released row and its waiting child" "2" "$(n1_queue_held_sweep "$q")"
    assert_eq "obsolete: held row released" "pending|released: T-1 obsolete" "$(plan_cell "$q" 2 8)|$(plan_cell "$q" 2 9)"
    mk_held_plan "$q" escalated
    n1_queue_held_sweep "$q" > /dev/null
    assert_eq "obsolete: plain escalated blocker still skips the held row" "skip" "$(plan_cell "$q" 2 8)"
    rm -rf "$d"
}

# N1-470: a child that ended step done with no pr_url (status no-pr) releases its ## Schedule and held successors
# like an obsolete row (N1-362), with and without the queue merging its own PRs; the digest counts it.
test_no_pr_status() {
    local tmp q; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN; q="$tmp/q.md"
    cat > "$q" <<'EOF'
---
step: run
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | a | /r | /h | sonnet | no-pr | |
| 2 | T-2 | b | /r | /h | sonnet | pending | |

## Schedule
| Ticket | After |
|--------|-------|
| T-2 | T-1 |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|--------|---------|------|---------|----|---------|
EOF
    assert_eq "no-pr: schedule successor eligible (merge off)" "T-2" "$(n1_queue_eligible_rows "$q" false | cut -f2 | paste -sd, -)"
    assert_eq "no-pr: schedule successor eligible (merge on)" "T-2" "$(n1_queue_eligible_rows "$q" true | cut -f2 | paste -sd, -)"
    assert_eq "no-pr: successor not skipped" "pending" "$(plan_cell "$q" 2 8)"
    mk_held_plan "$q" no-pr
    assert_eq "no-pr: held sweep counts the released row and its waiting child" "2" "$(n1_queue_held_sweep "$q")"
    assert_eq "no-pr: held row released" "pending|released: T-1 no-pr" "$(plan_cell "$q" 2 8)|$(plan_cell "$q" 2 9)"
    mkdir -p "$tmp/queue/q"
    n1_queue_event "$tmp/queue/q/events.jsonl" q R1 queue_started
    n1_queue_event "$tmp/queue/q/events.jsonl" q R1 ticket_finished ticket=T-1 outcome=pr
    n1_queue_event "$tmp/queue/q/events.jsonl" q R1 ticket_finished ticket=T-2 outcome=no-pr
    n1_queue_event "$tmp/queue/q/events.jsonl" q R1 queue_done
    assert_eq "no-pr: digest counts no-PR" "Queue q: 1 PR, 1 no-PR, done" "$(n1_queue_digest "$tmp")"
}

# N1-303 fix cycle 1: CR-1 (overlap edge vs reverse Blocks edge), CR-3 (merge mode, chain ended unmerged).
test_schedule_cycle_and_merge_final() {
    local d q out
    d=$(mktemp -d); q="$d/queue.md"
    cat > "$q" <<'EOF'
---
step: run
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | a | /r | /h | sonnet | held | blocked_on T-2 |
| 2 | T-2 | b | /r | /h | sonnet | pending | |

## Decisions
| Ticket | Touches | Order | Stop-List Pre-Decision | Desc Checksum | Notes |
|--------|---------|-------|-------------------------|---------------|-------|
| T-1 | r:a |  |  |  |  |
| T-2 | r:a |  |  |  |  |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|--------|---------|------|---------|----|---------|
EOF
    n1_queue_schedule_write "$q"
    assert_eq "cr1: held predecessor blocked on its overlap successor stores no reverse edge" "T-1|;T-2|" \
        "$(n1_queue_schedule_rows "$q" | tr '\t' '|' | paste -sd';' -)"
    assert_eq "cr1: plan line shows the Blocks order" "wave 1: T-2 | wave 2: T-1 (after T-2)" "$(n1_queue_plan_waves "$q")"
    assert_eq "cr1: preview pipeline agrees" "$(n1_queue_plan_waves "$q")" \
        "$({ printf '%s\t%s\t%s\n' T-1 r:a T-2 T-2 r:a '' | n1_queue_overlap_preds; printf '%s\t%s\n' T-1 T-2; } | n1_queue_waves)"
    assert_eq "cr1: eligibility lists the pending blocker" "T-2" "$(n1_queue_eligible_rows "$q" false | cut -f2 | paste -sd, -)"
    out=$(printf 'T-1\tT-2\nT-2\tT-1\n' | n1_queue_waves)
    assert_eq "cr1: a cyclic input is reported, not drawn as waves" "yes" "$(case "$out" in cycle*) echo yes ;; *) echo no ;; esac)"
    # N1-318: A (held, blocked_on C), B overlaps both, C: Blocks wins over a transitive overlap cycle
    out=$({ printf '%s\t%s\t%s\n' A r:a C B r:a '' C r:a '' | n1_queue_overlap_preds; printf '%s\t%s\n' A C; } | n1_queue_waves)
    assert_eq "n1-318: three-row overlap plus Blocks has no cycle, waves C, A, B" \
        "wave 1: C | wave 2: A (after C) | wave 3: B (after A)" "$out"
    # N1-318: four rows, two kept-overlap hops (B->A, C->B) before the Blocks hop A->D
    out=$({ printf '%s\t%s\t%s\n' A r:a D B r:a '' C r:a '' D r:a '' | n1_queue_overlap_preds; printf '%s\t%s\n' A D; } | n1_queue_waves)
    assert_eq "n1-318: four-row overlap plus Blocks has no cycle, blocker in wave 1" \
        "wave 1: D | wave 2: A (after D) | wave 3: B (after A) | wave 4: C (after A, B)" "$out"
    # N1-318: chained blockers A->B->D, middle row C overlaps all three
    out=$({ printf '%s\t%s\t%s\n' A r:a B C r:a '' B r:a D D r:a '' | n1_queue_overlap_preds; printf '%s\t%s\n' A B; printf '%s\t%s\n' B D; } | n1_queue_waves)
    assert_eq "n1-318: chained blockers plus overlap have no cycle, valid wave order" \
        "wave 1: D | wave 2: B (after D) | wave 3: A (after B) | wave 4: C (after A)" "$out"
    cat > "$q" <<'EOF'
---
step: run
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | a | /r | /h | sonnet | pr | finish:ci-red |
| 2 | T-2 | b | /r | /h | sonnet | pending | |

## Schedule
| Ticket | After |
|--------|-------|
| T-2 | T-1 |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|--------|---------|------|---------|----|---------|
| T-1 | 2026-11-03T00:00:00Z | 0 | pr | https://x/pr/1 | s1 |
EOF
    cp "$q" "$d/nomerge.md"
    assert_eq "cr3: no-merge mode still releases at pr" "T-2" "$(n1_queue_eligible_rows "$d/nomerge.md" false | cut -f2)"
    assert_eq "cr3: merge mode lists nothing" "" "$(n1_queue_eligible_rows "$q" true)"
    assert_eq "cr3: successor skipped at once" "skip" "$(plan_cell "$q" 2 8)"
    assert_eq "cr3: reason names the predecessor and the finish failure" "predecessor T-1 not merged (finish:ci-red)" "$(plan_cell "$q" 2 9)"
    cp "$d/nomerge.md" "$d/np.md"; n1_queue_row_status "$d/np.md" 1 pr "finish:no-pin (review-failed)"
    n1_queue_eligible_rows "$d/np.md" true >/dev/null
    assert_eq "N1-612: predecessor reason keeps the pin-refused suffix" \
        "predecessor T-1 not merged (finish:no-pin (review-failed))" "$(plan_cell "$d/np.md" 2 9)"
    cp "$d/nomerge.md" "$d/exp.md"; n1_queue_row_status "$d/exp.md" 1 pr "waiting"
    n1_queue_gated_expire "$d/exp.md"
    assert_eq "cr3: gated expiry reason names the blocking predecessor" "predecessor T-1 not released (not at PR or not merged)" "$(plan_cell "$d/exp.md" 2 9)"
    rm -rf "$d"
}



# N1-440: per-session queue planning pointer, unique plan ids, planning-dir discard.
test_queue_plan_state() {
    local h; h=$(mktemp -d)
    type n1_session_id >/dev/null 2>&1 || source "$REPO_ROOT/lib/host.sh"
    qps() { ( export N1_HOME="$h" N1_SESSION_ID="${SID:-s1}"; n1_queue_plan_state "$@" ); }
    qnew() { ( export N1_HOME="$h" N1_SESSION_ID=s1; n1_queue_new_id "$@" ); }
    qdis() { ( export N1_HOME="$h" N1_SESSION_ID=s1; n1_queue_plan_discard "$@" ); }
    local rc out a b c
    # pointer write/read/step/clear
    qps write n1-auto-20261106T101530Z intake tag n1-auto; rc=$?
    assert_eq "plan-state: write rc 0" "0" "$rc"
    assert_eq "plan-state: keyed file written" "yes" "$([ -f "$h/queue-plan.s1.json" ] && echo yes || echo no)"
    assert_eq "plan-state: read prints id step mode source" "$(printf 'n1-auto-20261106T101530Z\tintake\ttag\tn1-auto')" "$(qps read)"
    qps step preview
    assert_eq "plan-state: step advances" "preview" "$(qps read | cut -f2)"
    qps step bogus && rc=0 || rc=$?
    assert_eq "plan-state: unknown step refused" "1" "$rc"
    assert_eq "plan-state: refused step keeps the old one" "preview" "$(qps read | cut -f2)"
    qps write '../x' intake tag x && rc=0 || rc=$?
    assert_eq "plan-state: bad queue id refused" "1" "$rc"
    qps write q1 intake epic x && rc=0 || rc=$?
    assert_eq "plan-state: bad mode refused" "1" "$rc"
    qps write q1 intake list 'N1-1 N1-2;$(id)/x'
    assert_eq "plan-state: source sanitized" "N1-1 N1-2idx" "$(qps read | cut -f4)"
    local long; long=$(printf "N1-%s," $(seq 1 100)); qps write q1 intake list "$long"
    assert_eq "plan-state: long selector kept whole" "$long" "$(qps read | cut -f4)"
    qps write q1 intake list 'N1-1 N1-2;$(id)/x'
    assert_eq "plan-state: other session reads nothing" "" "$(SID=s2 qps read)"
    SID='a/b' qps write q1 intake tag x && rc=0 || rc=$?
    assert_eq "plan-state: unsafe sid refused" "1" "$rc"
    assert_eq "plan-state: unsafe sid writes no file" "1" "$(ls "$h" | grep -c '^queue-plan\.')"
    echo '{"queueId":"../x","step":"intake","mode":"tag","source":""}' > "$h/queue-plan.s1.json"
    qps read >/dev/null && rc=0 || rc=$?
    assert_eq "plan-state: tampered id not read" "1" "$rc"
    qps clear
    assert_eq "plan-state: clear removes the file" "no" "$([ -e "$h/queue-plan.s1.json" ] && echo yes || echo no)"
    # unique ids
    mkdir -p "$h/queue/n1-auto"; echo 'old rows' > "$h/queue/n1-auto/queue.md"
    a=$(qnew n1-auto); b=$(qnew n1-auto)
    assert_eq "new-id: two plans of one tag differ" "yes" "$([ -n "$a" ] && [ "$a" != "$b" ] && echo yes || echo no)"
    assert_eq "new-id: shape <tag>-<UTC>[-n]" "yes" "$([[ "$a" =~ ^n1-auto-[0-9]{8}T[0-9]{6}Z(-[0-9]+)?$ ]] && [[ "$b" =~ ^n1-auto-[0-9]{8}T[0-9]{6}Z(-[0-9]+)?$ ]] && echo yes || echo no)"
    assert_eq "new-id: dir created, no inherited rows" "yes|no" "$([ -d "$h/queue/$b" ] && echo yes)|$([ -e "$h/queue/$b/queue.md" ] && echo yes || echo no)"
    c=$(qnew "$(printf 'x%.0s' {1..50})")
    assert_eq "new-id: base cut to 40" "yes" "$([[ "$c" =~ ^x{40}-[0-9]{8}T[0-9]{6}Z ]] && echo yes || echo no)"
    out=$(qnew '../x') && rc=0 || rc=$?
    assert_eq "new-id: bad base refused" "1|" "$rc|$out"
    # discard
    mkdir -p "$h/queue/$a/desc"; qps write "$a" preview tag n1-auto
    qdis "$a"
    assert_eq "discard: planning-only dir removed" "no" "$([ -e "$h/queue/$a" ] && echo yes || echo no)"
    assert_eq "discard: pointer cleared" "no" "$([ -e "$h/queue-plan.s1.json" ] && echo yes || echo no)"
    qdis n1-auto && rc=0 || rc=$?
    assert_eq "discard: dir with queue.md kept" "1|yes" "$rc|$([ -f "$h/queue/n1-auto/queue.md" ] && echo yes)"
    mkdir -p "$h/queue/claimed/.unattended-claim"
    qdis claimed && rc=0 || rc=$?
    assert_eq "discard: claimed dir kept" "1|yes" "$rc|$([ -d "$h/queue/claimed" ] && echo yes)"
    qdis '../x' && rc=0 || rc=$?
    assert_eq "discard: bad id refused" "1" "$rc"
    # N1-524: --discard removes a saved plan only while it never started; anything else is kept (fail closed).
    _mksaved() { # <id> <step> <row-2 status> [frontmatter line] [## Runs row]
        mkdir -p "$h/queue/$1"; cat > "$h/queue/$1/queue.md" <<EOF
---
queue_id: $1
step: $2
${4:-}
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | A | r | h | sonnet | pending | |
| 2 | T-2 | B | r | h | sonnet | $3 | blocked_on T-1 |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|---|---|---|---|---|---|
${5:-}
EOF
    }
    _kept() { [ -d "$h/queue/$1" ] && echo yes || echo no; }
    _mksaved s1 planned held; qdis s1 saved && rc=0 || rc=$?
    assert_eq "discard-saved: unstarted saved plan removed" "0|no" "$rc|$(_kept s1)"
    mkdir -p "$h/queue/s0"; printf -- '---\nstep: planned\n---\nno plan table\n' > "$h/queue/s0/queue.md"
    qdis s0 saved && rc=0 || rc=$?
    assert_eq "discard-saved: queue.md with no Plan rows kept" "1|yes" "$rc|$(_kept s0)"
    _mksaved sc planned held; mkdir "$h/queue/sc/.unattended-claim"
    qdis sc saved && rc=0 || rc=$?
    assert_eq "discard-saved: existing claim kept" "1|yes" "$rc|$(_kept sc)"
    _mksaved sf planned bogus; qdis sf saved && rc=0 || rc=$?
    assert_eq "discard-saved: refused discard releases its own claim" "1|no" "$rc|$([ -e "$h/queue/sf/.unattended-claim" ] && echo yes || echo no)"
    _mksaved s2 planned held 'run_id: R1'; qdis s2 saved && rc=0 || rc=$?
    assert_eq "discard-saved: run_id kept" "1|yes" "$rc|$(_kept s2)"
    _mksaved s3 run held; qdis s3 saved && rc=0 || rc=$?
    assert_eq "discard-saved: step run kept" "1|yes" "$rc|$(_kept s3)"
    _mksaved s4 planned pr; qdis s4 saved && rc=0 || rc=$?
    assert_eq "discard-saved: started row kept" "1|yes" "$rc|$(_kept s4)"
    _mksaved s5 planned held '' '| T-1 | s | 0 | pr | u | |'; qdis s5 saved && rc=0 || rc=$?
    assert_eq "discard-saved: ## Runs row kept" "1|yes" "$rc|$(_kept s5)"
    _mksaved s6 planned held 'pid: 123'; qdis s6 saved && rc=0 || rc=$?
    assert_eq "discard-saved: pid kept" "1|yes" "$rc|$(_kept s6)"
    _mksaved s7 planned held; mkdir -p "$h/queue/s7/.unattended-claim"; qdis s7 saved && rc=0 || rc=$?
    assert_eq "discard-saved: claimed kept" "1|yes" "$rc|$(_kept s7)"
    _mksaved s8t planned held; ln -s "$h/queue/s8t" "$h/queue/s8"; qdis s8 saved && rc=0 || rc=$?
    assert_eq "discard-saved: symlinked dir kept" "1|yes" "$rc|$(_kept s8t)"
    qdis '../x' saved && rc=0 || rc=$?
    assert_eq "discard-saved: bad id refused" "1" "$rc"
    qdis missing saved && rc=0 || rc=$?
    assert_eq "discard-saved: missing queue refused" "1" "$rc"
    _mksaved s10 planned held; sed -i 's/^## Runs$/## Runs (archive)/; $a | T-1 | s | 0 | pr | u | |' "$h/queue/s10/queue.md"; qdis s10 saved && rc=0 || rc=$?
    assert_eq "discard-saved: renamed Runs heading with a row kept" "1|yes" "$rc|$(_kept s10)"
    _mksaved s9 planned held; qdis s9 && rc=0 || rc=$?
    assert_eq "discard: without saved, queue.md still kept" "1|yes" "$rc|$(_kept s9)"
    rm -rf "$h"
}




# N1-638. Bug caught: a worker that stopped without reporting never recorded a PR URL, so --status reconcile could not
# correct its failed row after the PR merged (NOP-67, queue list-5d2b9aa8). A row with no PR stays failed.
test_status_reconcile_discovers_merged() {
    local tmp out; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done"
    mkdir -p "$tmp/n1home/memory/T-A" "$tmp/n1home/memory/T-B"
    n1_write_frontmatter "$tmp/queue.md" run_id R1
    for n in 1 2; do n1_queue_row_status "$tmp/queue.md" "$n" failed subtask-timeout; done
    printf '| T-A | 2026-11-02T00:00:00Z | | failed | | orca:task-T-A/d-T-A |\n| T-B | 2026-11-02T00:00:00Z | | failed | | orca:task-T-B/d-T-B |\n' >> "$tmp/queue.md"
    cat > "$tmp/bin/gh" <<'EOF2'
#!/bin/sh
case "$*" in
    *"pr view"*isCrossRepository*) printf 'false\t2099-01-01T00:00:00Z\t\n' ;;
    *"repo view"*) echo o/r ;;
    *"pr list"*T-A*) printf 'https://github.com/o/r/pull/7\t2026-11-03T00:00:00Z\t2026-11-02T12:00:00Z\t[T-A] x\n' ;;
    *headRefName*pull/7*) echo u/T-A ;;
    *pull/7*) echo MERGED ;;
esac
EOF2
    chmod +x "$tmp/bin/gh"
    : > "$tmp/events.jsonl"
    out=$(PATH="$tmp/bin:$PATH" n1_queue_reconcile "$tmp/queue.md")
    assert_eq "reconcile-discover: merged row reported" "reconciled: T-A merged" "$out"
    assert_eq "reconcile-discover: Runs outcome merged / no-PR row untouched" "merged failed" \
        "$(_n1_queue_run_outcome "$tmp/queue.md" T-A) $(_n1_queue_run_outcome "$tmp/queue.md" T-B)"
    assert_eq "reconcile-discover: Runs PR cell set" "https://github.com/o/r/pull/7" "$(_n1_queue_run_pr "$tmp/queue.md" T-A)"
    assert_eq "reconcile-discover: failed -> pr for the merged row only" "pr failed" \
        "$(plan_cell "$tmp/queue.md" 1 8) $(plan_cell "$tmp/queue.md" 2 8)"
    rm -rf "$tmp"
}

# N1-638 CR-1/SEC-1/TQ-1. Bugs caught: a discovered URL bypassing the N1-616 duplicate-claim guard; a `stopped` row not
# discovered; a discovered PR merged into the wrong base accepted in story mode.
test_status_reconcile_discover_story_dup() {
    local tmp q out bpr base
    rcl() {
        # args: T-B Runs PR url, base branch of PR 7
        tmp=$(mktemp -d); q="$tmp/queue.md"
        mk_bg "$tmp" oq "T-A:done" "T-B:done"
        mkdir -p "$tmp/n1home/memory/T-A" "$tmp/n1home/memory/T-B"
        n1_write_frontmatter "$q" run_id R1
        n1_queue_story_branch_set "$q" "$tmp" story/S-1
        n1_queue_row_status "$q" 1 stopped; n1_queue_row_status "$q" 2 pr
        printf '| T-A | 2026-11-02T00:00:00Z | | stopped | | s |\n| T-B | 2026-11-02T00:00:00Z | | pr | %s | s |\n' "$1" >> "$q"
        cat > "$tmp/bin/gh" <<EOF2
#!/bin/sh
case "\$*" in
    *"pr view"*isCrossRepository*) printf 'false\\t2099-01-01T00:00:00Z\\t\\n' ;;
    *"repo view"*) echo o/r ;;
    *"pr list"*T-A*) printf 'https://github.com/o/r/pull/7\\t2026-11-03T00:00:00Z\\t2026-11-02T12:00:00Z\\t[T-A] x\\n' ;;
    *headRefName*pull/7*) echo u/T-A ;;
    *baseRefName*pull/7*) printf 'MERGED\\t$2\\tabc\\n' ;;
esac
EOF2
        chmod +x "$tmp/bin/gh"; : > "$tmp/events.jsonl"
        out=$(PATH="$tmp/bin:$PATH" n1_queue_reconcile "$q" "" story/S-1)
    }
    rcl https://github.com/o/r/pull/7 story/S-1
    assert_eq "reconcile-dup: discovered URL also claimed by another row -> skipped" "" "$out"
    assert_eq "reconcile-dup: stopped row stays stopped" "stopped" "$(plan_cell "$q" 1 8)"
    rm -rf "$tmp"
    rcl https://github.com/o/r/pull/8 story/S-1
    assert_eq "reconcile-dup: sole claimant of a stopped row is reconciled" "reconciled: T-A merged" "$out"
    assert_eq "reconcile-dup: stopped -> pr" "pr" "$(plan_cell "$q" 1 8)"
    rm -rf "$tmp"
    rcl https://github.com/o/r/pull/8 main
    assert_eq "reconcile-dup: discovered PR with the wrong base -> left" "" "$out"
    assert_eq "reconcile-dup: wrong base keeps stopped" "stopped" "$(plan_cell "$q" 1 8)"
    rm -rf "$tmp"
}

# N1-638. Bugs caught: a merged PR of the run is invisible (open-only lookup); an earlier run's merged PR, another repo's
# PR, a bad URL or an unknown start epoch counts as this run's merge.
test_child_merged_pr() {
    local tmp start; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done"
    echo o/r > "$tmp/fake/gh-repo"
    start=$(date -u -d '2026-11-02T00:00:00Z' +%s)
    mp() { FAKE_DIR="$tmp/fake" PATH="$tmp/bin:$PATH" n1_queue_child_merged_pr T-A "$tmp/n1home" "$tmp" "$1"; }
    printf 'https://github.com/o/r/pull/7\t2026-11-03T00:00:00Z\t2026-11-02T12:00:00Z\t[T-A] x\n' > "$tmp/fake/gh-pr-all"
    assert_eq "merged-pr: merged after start -> url" "https://github.com/o/r/pull/7" "$(mp "$start")"
    assert_eq "merged-pr: asked by ticket branch" "1" "$(grep -c -- '--head T-A --state all' "$tmp/fake/gh-calls-all")"
    assert_eq "merged-pr: asked by title" "1" "$(grep -c -- '--search T-A in:title' "$tmp/fake/gh-calls-all")"
    assert_eq "merged-pr: empty start fails closed" "" "$(mp "")"
    assert_eq "merged-pr: non-numeric start fails closed" "" "$(mp abc)"
    printf 'https://github.com/o/r/pull/7\t2026-11-01T00:00:00Z\t2026-10-30T00:00:00Z\t[T-A] x\n' > "$tmp/fake/gh-pr-all"
    assert_eq "merged-pr: merged before start (earlier run) -> nothing" "" "$(mp "$start")"
    printf 'https://github.com/x/y/pull/7\t2026-11-03T00:00:00Z\t2026-11-02T12:00:00Z\t[T-A] x\n' > "$tmp/fake/gh-pr-all"
    assert_eq "merged-pr: other repo -> nothing" "" "$(mp "$start")"
    printf 'https://evil.example/o/r/pull/7\t2026-11-03T00:00:00Z\t2026-11-02T12:00:00Z\t[T-A] x\n' > "$tmp/fake/gh-pr-all"
    assert_eq "merged-pr: bad url shape -> nothing" "" "$(mp "$start")"
    printf 'https://github.com/o/r/pull/7\n' > "$tmp/fake/gh-pr-all"
    assert_eq "merged-pr: empty mergedAt -> nothing" "" "$(mp "$start")"
    # SEC-1: another ticket's merged PR (named by a child-written envelope branch) is not this ticket's.
    printf 'https://github.com/o/r/pull/7\t2026-11-03T00:00:00Z\t2026-11-02T12:00:00Z\t[T-B] other\n' > "$tmp/fake/gh-pr-all"
    assert_eq "merged-pr: title of another ticket -> nothing" "" "$(mp "$start")"
    printf 'https://github.com/o/r/pull/7\t2026-11-03T00:00:00Z\t2026-11-02T12:00:00Z\t[T-A1] prefix\n' > "$tmp/fake/gh-pr-all"
    assert_eq "merged-pr: [T-A1] is not [T-A]" "" "$(mp "$start")"
    # CX-1: created before this run started, merged during it -> an earlier run's PR.
    printf 'https://github.com/o/r/pull/7\t2026-11-03T00:00:00Z\t2026-10-30T00:00:00Z\t[T-A] x\n' > "$tmp/fake/gh-pr-all"
    assert_eq "merged-pr: created before start -> nothing" "" "$(mp "$start")"
    printf 'https://github.com/o/r/pull/7\t2026-11-03T00:00:00Z\t\t[T-A] x\n' > "$tmp/fake/gh-pr-all"
    assert_eq "merged-pr: empty createdAt -> nothing" "" "$(mp "$start")"
    rm -f "$tmp/fake/gh-pr-all"
    assert_eq "merged-pr: no PR -> nothing" "" "$(mp "$start")"
    printf '| T-A | 2026-11-02T00:00:00Z | | | | s |\n' >> "$tmp/queue.md"
    assert_eq "started-epoch: Runs Started as epoch" "$start" "$(n1_queue_started_epoch "$tmp/queue.md" T-A)"
    assert_eq "started-epoch: no Runs row -> nothing" "" "$(n1_queue_started_epoch "$tmp/queue.md" T-Z)"
    rm -rf "$tmp"
}

# N1-624 SEC-1 (CWE-345). Bugs caught: another ticket's same-repo MERGED PR (named by a child-written pr_url) counted as
# this ticket's; a PR URL already recorded merged on another ticket's Runs row counted again; an unreadable head
# failing open; a ticket-id prefix or infix match ([T-A1], xT-A) accepted.
test_pr_owned() {
    local tmp q u7; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    mk_bg "$tmp" po "T-A:done" "T-B:done"; q="$tmp/queue.md"; u7=https://github.com/o/r/pull/7
    printf '| T-A | s | 0 | pr | %s | |\n| T-B | s | 0 | pr | https://github.com/o/r/pull/8 | |\n' "$u7" >> "$q"
    ow() { FAKE_DIR="$tmp/fake" PATH="$tmp/bin:$PATH" n1_queue_pr_owned "$q" "$1" "$2" && echo yes || echo no; }
    hd() { FAKE_DIR="$tmp/fake" PATH="$tmp/bin:$PATH" n1_queue_pr_head "$1"; }
    echo u/T-A > "$tmp/fake/gh-headref.7"
    assert_eq "pr-head: reads headRefName" "u/T-A" "$(hd "$u7")"
    assert_eq "pr-head: bad URL shape -> nothing" "" "$(hd https://evil.example/o/r/pull/7)"
    assert_eq "pr-owned: head <prefix>/<ticket> -> owned" "yes" "$(ow T-A "$u7")"
    echo T-A > "$tmp/fake/gh-headref.7"
    assert_eq "pr-owned: head == ticket -> owned" "yes" "$(ow T-A "$u7")"
    echo u/T-B > "$tmp/fake/gh-headref.7"
    assert_eq "pr-owned: another ticket's head -> not owned" "no" "$(ow T-A "$u7")"
    echo u/T-A1 > "$tmp/fake/gh-headref.7"
    assert_eq "pr-owned: T-A1 is not T-A" "no" "$(ow T-A "$u7")"
    echo u/xT-A > "$tmp/fake/gh-headref.7"
    assert_eq "pr-owned: xT-A is not T-A" "no" "$(ow T-A "$u7")"
    echo '[T-A] Fix it' > "$tmp/fake/gh-title.7"   # CR-2: a branch without the key (git.branchPattern {id}) is bound by the title prefix
    assert_eq "pr-owned: foreign-shaped head, own [T-A] title -> owned" "yes" "$(ow T-A "$u7")"
    echo '[T-B] Fix it' > "$tmp/fake/gh-title.7"
    assert_eq "pr-owned: foreign-shaped head, [T-B] title -> not owned" "no" "$(ow T-A "$u7")"
    echo 'T-A Fix it' > "$tmp/fake/gh-title.7"
    assert_eq "pr-owned: title without brackets -> not owned" "no" "$(ow T-A "$u7")"
    echo '[T-A1] Fix it' > "$tmp/fake/gh-title.7"   # TQ-3: a shared-prefix title is not T-A's
    assert_eq "pr-owned: [T-A1] title -> not owned" "no" "$(ow T-A "$u7")"
    echo u/T-B > "$tmp/fake/gh-headref.7"; echo '[T-A] renamed' > "$tmp/fake/gh-title.7"   # CR-4: sibling's PR renamed to [T-A]
    assert_eq "pr-owned: sibling's head renamed [T-A] -> not owned" "no" "$(ow T-A "$u7")"
    printf '| T-510 | s | 0 | pr | https://github.com/o/r/pull/9 | |\n' >> "$q"   # sibling with a numeric key, branchPattern {id}
    echo feature/510 > "$tmp/fake/gh-headref.7"; echo '[T-A] renamed' > "$tmp/fake/gh-title.7"
    assert_eq "pr-owned: head carries sibling's number, renamed [T-A] -> not owned" "no" "$(ow T-A "$u7")"
    echo feature/777 > "$tmp/fake/gh-headref.7"
    printf 'true\t2099-01-01T00:00:00Z\t[T-A] fork\n' > "$tmp/fake/gh-title.7"
    assert_eq "pr-owned: fork PR with [T-A] title -> not owned" "no" "$(ow T-A "$u7")"
    printf 'false\t2000-01-01T00:00:00Z\t[T-A] old\n' > "$tmp/fake/gh-title.7"
    assert_eq "pr-owned: PR created before Started -> not owned" "no" "$(ow T-A "$u7")"
    echo u/T-A > "$tmp/fake/gh-headref.7"
    printf 'true\t2099-01-01T00:00:00Z\t[T-A] fork\n' > "$tmp/fake/gh-title.7"
    assert_eq "pr-owned: fork PR with */T-A head -> not owned" "no" "$(ow T-A "$u7")"
    printf 'false\t2000-01-01T00:00:00Z\tx\n' > "$tmp/fake/gh-title.7"
    assert_eq "pr-owned: pre-run PR with */T-A head -> not owned" "no" "$(ow T-A "$u7")"
    rm -f "$tmp/fake/gh-title.7"
    echo u/T-A > "$tmp/fake/gh-headref.7"; echo 3 > "$tmp/fake/gh-fail"
    assert_eq "pr-owned: unreadable head fails closed" "no" "$(ow T-A "$u7")"
    rm -f "$tmp/fake/gh-fail"
    n1_queue_runs_outcome "$q" T-B merged "$u7"
    assert_eq "pr-owned: URL merged on another ticket's row -> not owned" "no" "$(ow T-A "$u7")"
    n1_queue_runs_outcome "$q" T-B merged https://github.com/o/r/pull/8
    n1_queue_runs_outcome "$q" T-A merged "$u7"
    assert_eq "pr-owned: own merged row does not block itself" "yes" "$(ow T-A "$u7")"
    rm -f "$tmp/fake/gh-headref.7"
    assert_eq "fake: Runs row names the ticket head" "u/T-A" "$(hd "$u7")"
}

# N1-268 AC3. Bug caught: a failed row whose PR merged after the runner stopped supervising it stays "failed" in --status.
test_status_reconcile_merged() {
    local tmp out; tmp=$(mktemp -d)
    mk_bg "$tmp" oq "T-A:done" "T-B:done" "T-C:done"
    mkdir -p "$tmp/n1home/memory/T-A" "$tmp/n1home/memory/T-B" "$tmp/n1home/memory/T-C"
    n1_write_frontmatter "$tmp/queue.md" run_id R1
    # finalize stamps queue_run_id on the overview; T-C's overview is left over from an earlier run (R0) whose PR merged long ago.
    printf -- '---\nstep: done\nqueue_run_id: R1\n---\n## Pending\npr_url: https://github.com/o/r/pull/1\n' > "$tmp/n1home/memory/T-A/overview.md"
    printf -- '---\nstep: done\nqueue_run_id: R1\n---\n## Pending\npr_url: https://github.com/o/r/pull/2\n' > "$tmp/n1home/memory/T-B/overview.md"
    printf -- '---\nstep: done\nqueue_run_id: R0\n---\n## Pending\npr_url: https://github.com/o/r/pull/3\n' > "$tmp/n1home/memory/T-C/overview.md"
    for n in 1 2 3; do n1_queue_row_status "$tmp/queue.md" "$n" failed subtask-timeout; done
    printf '| T-A | 2026-11-02T00:00:00Z | | failed | | orca:task-T-A/d-T-A |\n| T-B | 2026-11-02T00:00:00Z | | failed | | orca:task-T-B/d-T-B |\n| T-C | 2026-11-02T00:00:00Z | | failed | | orca:task-T-C/d-T-C |\n' >> "$tmp/queue.md"
    printf '#!/bin/sh\ncase "$*" in *isCrossRepository*) printf "false\\t2099-01-01T00:00:00Z\\t\\n" ;; *"repo view"*) echo o/r ;; *headRefName*pull/1*) echo u/T-A ;; *pull/1*|*pull/3*) echo MERGED ;; *pull/2*) echo OPEN ;; esac\n' > "$tmp/bin/gh"; chmod +x "$tmp/bin/gh"
    : > "$tmp/events.jsonl"
    out=$(PATH="$tmp/bin:$PATH" n1_queue_reconcile "$tmp/queue.md")
    assert_eq "reconcile: merged row reported" "reconciled: T-A merged" "$out"
    assert_eq "reconcile: Runs outcome merged / open PR and stale-run PR untouched" "merged failed failed" \
        "$(_n1_queue_run_outcome "$tmp/queue.md" T-A) $(_n1_queue_run_outcome "$tmp/queue.md" T-B) $(_n1_queue_run_outcome "$tmp/queue.md" T-C)"
    assert_eq "reconcile: failed -> pr for the merged row only" "pr failed failed" \
        "$(plan_cell "$tmp/queue.md" 1 8) $(plan_cell "$tmp/queue.md" 2 8) $(plan_cell "$tmp/queue.md" 3 8)"
    assert_eq "runs-outcome: no Runs row is non-zero" "1" "$(n1_queue_runs_outcome "$tmp/queue.md" T-Z merged >/dev/null; echo $?)"
    assert_eq "reconcile: event recorded" "merged" \
        "$(jq -r 'select(.event=="ticket_finished" and .ticket=="T-A") | .outcome' "$tmp/events.jsonl")"
    assert_eq "reconcile: table shows merged" "merged" \
        "$(PATH="$tmp/bin:$PATH" n1_queue_status_table "$tmp/queue.md" "$tmp/events.jsonl" | awk -F'\t' '$1 == "T-A" { print $2 }')"
    assert_eq "reconcile: idempotent" "" "$(PATH="$tmp/bin:$PATH" n1_queue_reconcile "$tmp/queue.md")"
    assert_eq "reconcile: one event only" "1" "$(grep -c '"ticket_finished"' "$tmp/events.jsonl")"
    rm -rf "$tmp"
}

# N1-624 SEC-1 (CWE-345). Bug caught: --status reconcile recorded merged for another ticket's same-repo MERGED PR named
# by a child-written pr_url (lib/queue.sh repo-only check), unblocking successors.
test_status_reconcile_other_ticket_pr() {
    local tmp out; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    mk_bg "$tmp" oq "T-A:done"
    mkdir -p "$tmp/n1home/memory/T-A"
    n1_write_frontmatter "$tmp/queue.md" run_id R1
    printf -- '---\nstep: done\nqueue_run_id: R1\n---\n## Pending\npr_url: https://github.com/o/r/pull/1\n' > "$tmp/n1home/memory/T-A/overview.md"
    n1_queue_row_status "$tmp/queue.md" 1 failed subtask-timeout
    printf '| T-A | 2026-11-02T00:00:00Z | | failed | | orca:task-T-A/d-T-A |\n' >> "$tmp/queue.md"
    printf '#!/bin/sh\ncase "$*" in *isCrossRepository*) printf "false\\t2099-01-01T00:00:00Z\\t\\n" ;; *"repo view"*) echo o/r ;; *headRefName*) echo u/T-B ;; *pull/1*) echo MERGED ;; esac\n' > "$tmp/bin/gh"; chmod +x "$tmp/bin/gh"
    : > "$tmp/events.jsonl"
    out=$(PATH="$tmp/bin:$PATH" n1_queue_reconcile "$tmp/queue.md")
    assert_eq "reconcile-other-ticket: nothing reconciled" "" "$out"
    assert_eq "reconcile-other-ticket: Runs + Plan stay failed" "failed failed" \
        "$(_n1_queue_run_outcome "$tmp/queue.md" T-A) $(plan_cell "$tmp/queue.md" 1 8)"
    assert_eq "reconcile-other-ticket: no merged event" "0" "$(grep -c '"ticket_finished"' "$tmp/events.jsonl" || true)"
}

# N1-616: a pr row whose review FAILed at the fix cap (Reason finish:no-pin (review-failed), Runs Outcome not merged)
# waits for a human. Other no-pin reasons, a bare pr row, a non-pr status and a recorded merge do not count.
test_review_failed_rows() {
    local tmp; tmp=$(mktemp -d)
    cat > "$tmp/queue.md" <<'EOF'
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|---|---|---|---|---|---|---|
| 1 | T-A | a | /r | /h | sonnet | pr | finish:no-pin (review-failed) |
| 2 | T-B | b | /r | /h | sonnet | pr | finish:no-pin (no-ci) |
| 3 | T-C | c | /r | /h | sonnet | pr | |
| 4 | T-D | d | /r | /h | sonnet | failed | finish:no-pin (review-failed) |
| 5 | T-E | e | /r | /h | sonnet | pr | finish:no-pin (review-failed) |
| 6 | T-F | f | /r | /h | sonnet | pr | finish:no-pin (review-failed) |
## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|---|---|---|---|---|---|
| T-A | x | 0 | pr | https://github.com/o/r/pull/1 | s1 |
| T-E | x | 0 | merged | https://github.com/o/r/pull/5 | s5 |
EOF
    assert_eq "review-failed rows: pr + review-failed + not merged only" "T-A,T-F" \
        "$(n1_queue_review_failed_rows "$tmp/queue.md" | paste -sd, -)"
    rm -rf "$tmp"
}

# N1-481: the runner's Done section reconciles merges while its own pid is still set (force).
test_queue_reconcile_force() {
    local tmp q; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q="$tmp/queue/qf/queue.md"; mkdir -p "${q%/*}" "$tmp/bin"
    mkdir -p "$tmp/r"
    printf '#!/bin/sh\ncase "$*" in *isCrossRepository*) printf "false\\t2099-01-01T00:00:00Z\\t\\n" ;; *"repo view"*) echo o/r ;; *headRefName*) echo u/T-1 ;; *) echo MERGED ;; esac\n' > "$tmp/bin/gh"; chmod +x "$tmp/bin/gh"
    cat > "$q" <<EOF
---
queue_id: qf
run_id: R1
step: run
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | A | $tmp/r | $tmp/h | sonnet | pr | |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|---|---|---|---|---|---|
| T-1 | s | 0 | pr | https://github.com/o/r/pull/1 | |
EOF
    : > "${q%/*}/events.jsonl"
    start_fake_runner "$REPO_ROOT" "$q"; n1_write_frontmatter "$q" pid "$FAKE_RUNNER_PID"
    assert_eq "reconcile: live runner without force skips" "" "$(PATH="$tmp/bin:$PATH" n1_queue_reconcile "$q")"
    assert_eq "reconcile: force records the merge under a live runner" "reconciled: T-1 merged" \
        "$(PATH="$tmp/bin:$PATH" n1_queue_reconcile "$q" force)"
    stop_fake_runner
    assert_eq "runner: Done reconciles with force before queue_done" "yes" \
        "$(awk '/^if \[ -z "\$RUN_MODE" \]; then n1_queue_reconcile "\$QUEUE" force/ { r = NR } /^ev queue_done/ { d = NR } END { print (r && d && r < d) ? "yes" : "no" }' "$REPO_ROOT/scripts/n1-queue-run.sh")"
}

# N1-609 AC3: n1_queue_pr_view retries a transient read (N1-292) and the repo identity read used by story_merge now
# retries the same way (3 attempts). Bugs caught: a dropped retry loop; one flaky gh repo view stranding a merged PR as
# pr-state-unreadable; a missing checkout dir burning the backoff.
test_gh_read_retries() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    mk_bg "$tmp" pv "T-A:done"
    printf 'MERGED\tstory/S-1\tabc\n' > "$tmp/fake/gh-view.1"
    pv() { FAKE_DIR="$tmp/fake" PATH="$tmp/bin:$PATH" n1_queue_pr_view https://github.com/o/r/pull/1; }
    rn() { FAKE_DIR="$tmp/fake" PATH="$tmp/bin:$PATH" n1_queue_repo_nwo "$1"; }
    echo 2 > "$tmp/fake/gh-fail"
    assert_eq "pr-view: two transient failures retried" "$(printf 'MERGED\tstory/S-1\tabc')" "$(pv)"
    echo 3 > "$tmp/fake/gh-fail"
    assert_eq "pr-view: three failures print nothing" "" "$(pv)"
    echo o/r > "$tmp/fake/gh-repo"
    echo 2 > "$tmp/fake/gh-repo-fail"
    assert_eq "repo-nwo: two transient failures retried" "o/r" "$(rn "$tmp")"
    echo 3 > "$tmp/fake/gh-repo-fail"
    assert_eq "repo-nwo: three failures print nothing" "" "$(rn "$tmp")"
    rm -f "$tmp/fake/gh-repo-n"
    assert_eq "repo-nwo: missing dir prints nothing, no gh call" "|0" "$(rn "$tmp/nope")|$(cat "$tmp/fake/gh-repo-n" 2>/dev/null || echo 0)"
}

# N1-419: the owner/name recorded in ## Story Branches is write-once and is compared with every fresh gh repo view read
# made with a queue path. N1-854: with require, a missing cell fails closed before any gh call. Bugs caught: a resume
# overwriting the recorded value; a changed remote accepted; a gh outage reported as a mismatch; a queue without a
# recorded value no longer answering in default mode; story_merge trusting a live read when the cell is missing.
test_story_repo_identity() {
    local tmp q out rc; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    mk_bg "$tmp" pv "T-A:done"; q="$tmp/queue.md"
    rn() { FAKE_DIR="$tmp/fake" PATH="$tmp/bin:$PATH" n1_queue_repo_nwo "$@"; }
    pir() { FAKE_DIR="$tmp/fake" PATH="$tmp/bin:$PATH" n1_queue_pr_in_repo "$@"; }
    echo o/r > "$tmp/fake/gh-repo"
    # Write-once cell.
    n1_queue_story_branch_set "$q" "$tmp" story/S-1 o/r
    assert_eq "nwo: recorded" "o/r" "$(n1_queue_story_nwo_get "$q" "$tmp")"
    n1_queue_story_branch_set "$q" "$tmp" story/S-1 x/y
    assert_eq "nwo: write-once keeps the first value" "o/r|1" \
        "$(n1_queue_story_nwo_get "$q" "$tmp")|$(count_x "$q" "| $tmp | story/S-1 | o/r |")"
    n1_queue_story_branch_set "$q" "$tmp" story/S-2
    assert_eq "nwo: 3-arg upsert keeps the cell" "story/S-2|o/r" \
        "$(n1_queue_story_branch_get "$q" "$tmp")|$(n1_queue_story_nwo_get "$q" "$tmp")"
    n1_queue_story_branch_set "$q" /r2 story/S-1
    assert_eq "nwo: 3-arg new row has no cell" "|1" "$(n1_queue_story_nwo_get "$q" /r2)|$(count_x "$q" '| /r2 | story/S-1 |')"
    assert_eq "nwo: a cell the sanitizer would alter -> set fails" "1" "$(n1_queue_story_branch_set "$q" /r3 story/S-1 'o/r|x'; echo $?)"
    # Recorded matches the fresh read.
    rc=0; out=$(rn "$tmp" "$q" 2>&1) || rc=$?
    assert_eq "repo-nwo: recorded matches fresh" "o/r|0" "$out|$rc"
    # N1-854: require with a recorded cell answers as today.
    rc=0; out=$(rn "$tmp" "$q" require 2>&1) || rc=$?
    assert_eq "repo-nwo: require + recorded matches fresh" "o/r|0" "$out|$rc"
    # Recorded differs from the fresh read: nothing on stdout, both values on stderr, status 2.
    echo x/y > "$tmp/fake/gh-repo"
    rc=0; out=$(rn "$tmp" "$q" 2>/dev/null) || rc=$?
    assert_eq "repo-nwo: differ -> no stdout, status 2" "|2" "$out|$rc"
    assert_eq "repo-nwo: differ -> stderr names both" yes \
        "$({ rn "$tmp" "$q" 2>&1 >/dev/null || true; } | grep -q 'recorded o/r, fresh x/y' && echo yes || echo no)"
    rc=0; out=$(rn "$tmp" "$q" require 2>/dev/null) || rc=$?
    assert_eq "repo-nwo: require + differ -> no stdout, status 2" "|2" "$out|$rc"
    # No recorded value, default mode: the live read, as before (plain list queues never record a cell).
    assert_eq "repo-nwo: no queue arg -> live read" "x/y" "$(rn "$tmp")"
    assert_eq "repo-nwo: missing queue file -> live read" "x/y" "$(rn "$tmp" "$tmp/none.md")"
    # N1-854: require with no recorded cell fails closed before any gh call (the checkout's remotes are child-editable).
    mkdir -p "$tmp/norow"; rm -f "$tmp/fake/gh-repo-n"
    rc=0; out=$(rn "$tmp/norow" "$q" require 2>/dev/null) || rc=$?
    assert_eq "repo-nwo: require + no cell -> no stdout, status 2, no gh call" "|2|0" \
        "$out|$rc|$(cat "$tmp/fake/gh-repo-n" 2>/dev/null || echo 0)"
    assert_eq "repo-nwo: require + no cell -> stderr names the missing identity" yes \
        "$({ rn "$tmp/norow" "$q" require 2>&1 >/dev/null || true; } | grep -qF "no recorded repo identity for $tmp/norow" && echo yes || echo no)"
    assert_eq "repo-nwo: require + missing queue file -> status 2, no gh call" "|2|0" \
        "$(rn "$tmp" "$tmp/none.md" require 2>/dev/null; echo "|$?|$(cat "$tmp/fake/gh-repo-n" 2>/dev/null || echo 0)")"
    assert_eq "repo-nwo: require + no queue arg -> status 2" "|2" "$(rn "$tmp" "" require 2>/dev/null; echo "|$?")"
    # An unreadable fresh read stays a retry (empty, status 0), not a mismatch.
    echo 3 > "$tmp/fake/gh-repo-fail"
    rc=0; out=$(rn "$tmp" "$q" 2>&1) || rc=$?
    assert_eq "repo-nwo: unreadable read with a recorded value -> empty, status 0" "|0" "$out|$rc"
    rm -f "$tmp/fake/gh-repo-fail"
    # n1_queue_pr_in_repo passes the queue through.
    echo o/r > "$tmp/fake/gh-repo"
    assert_eq "pr-in-repo: URL = recorded = fresh" "0" "$(pir https://github.com/o/r/pull/1 "$tmp" "$q"; echo $?)"
    assert_eq "pr-in-repo: URL repo differs from recorded" "1" "$(pir https://github.com/x/y/pull/1 "$tmp" "$q"; echo $?)"
    echo x/y > "$tmp/fake/gh-repo"
    assert_eq "pr-in-repo: fresh differs from recorded -> fails closed (URL = fresh)" "1" \
        "$(pir https://github.com/x/y/pull/1 "$tmp" "$q" 2>/dev/null; echo $?)"
    assert_eq "pr-in-repo: no queue arg -> live read" "0" "$(pir https://github.com/x/y/pull/1 "$tmp"; echo $?)"
    # A duplicate heading fails closed.
    printf '\n## Story Branches\n' >> "$q"
    assert_eq "repo-nwo: duplicate heading -> status 2" "|2" "$(rn "$tmp" "$q" 2>/dev/null; echo "|$?")"
    assert_eq "repo-nwo: require + duplicate heading -> status 2" "|2" "$(rn "$tmp" "$q" require 2>/dev/null; echo "|$?")"
    # Bug caught: a duplicated repo row let the first row supply the recorded value; it must refuse.
    printf '# Q\n\n## Story Branches\n| Repo | Branch | Repo nwo |\n|--|--|--|\n| %s | story/S-1 | o/r |\n| %s | story/S-1 | x/y |\n\n## Runs\n' "$tmp" "$tmp" > "$q"
    echo x/y > "$tmp/fake/gh-repo"
    assert_eq "nwo getter: duplicate repo row -> status 1" "|1" "$(n1_queue_story_nwo_get "$q" "$tmp"; echo "|$?")"
    assert_eq "repo-nwo: duplicate repo row -> status 2" "|2" "$(rn "$tmp" "$q" 2>/dev/null; echo "|$?")"
    assert_eq "set: duplicate repo row -> refused" "1" "$(n1_queue_story_branch_set "$q" "$tmp" story/S-1 o/r; echo $?)"
    # Bug caught (CX-1): an old two-column table kept its header, hiding the recorded third cell.
    printf '# Q\n\n## Story Branches\n| Repo | Branch |\n|------|--------|\n\n## Runs\n' > "$q"
    n1_queue_story_branch_set "$q" "$tmp" story/S-1 o/r
    assert_eq "set: old header gains Repo nwo" "1" "$(count_x "$q" '| Repo | Branch | Repo nwo |')"
    # N1-854 wiring: story_merge always requires the recorded cell; the merge pass requires it only in an integration
    # run (plain list queues record none); the setup read that records the cell stays a default live read.
    local rs="$REPO_ROOT/scripts/n1-queue-run.sh"
    assert_eq "runner: story_merge passes require" "1" \
        "$(grep -cF 'nwo=$(n1_queue_repo_nwo "$REPO" "$QUEUE" require 2>&1) || rc=$?' "$rs")"
    assert_eq "runner: merge pass requires the cell in an integration run" "1" \
        "$(grep -cF 'NWOS[$REPO]=$(n1_queue_repo_nwo "$REPO" "$QUEUE" ${RUN_MODE:+require})' "$rs")"
    assert_eq "runner: setup read stays the recording live read" "1" \
        "$(grep -cF 'SB_NWO=$(n1_queue_repo_nwo "$SB_REPO" "$QUEUE" 2>&1) || SB_RC=$?' "$rs")"
}

# N1-609 AC1/AC2: --run lists the story pr rows it can still land (no .chained marker, Outcome not merged) and records
# hand merges before the release pass. An integration row counts as merged only into its story branch. Bugs caught: a
# tag row relaunched on every --run; a final-refusal row (marker done) relaunched; a PR merged into the wrong base
# recorded as landed; a duplicate Story Branches heading not failing closed.
test_story_pr_reconcile() {
    local tmp q d out; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    q="$tmp/queue/qs/queue.md"; d="${q%/*}"; mkdir -p "$d" "$tmp/bin" "$tmp/h" "$tmp/r" "$tmp/t"
    cat > "$q" <<EOQ
---
queue_id: qs
run_id: R1
step: done
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | A | $tmp/r | $tmp/h | sonnet | pr | finish:pr-state-unreadable |
| 2 | T-2 | B | $tmp/r | $tmp/h | sonnet | pr | finish:no-pin |
| 3 | T-3 | C | $tmp/r | $tmp/h | sonnet | pr | merged |
| 4 | T-4 | D | $tmp/t | $tmp/h | sonnet | pr | |
| 5 | T-5 | E | $tmp/r | $tmp/h | sonnet | pr | finish:child-escalated |
| 6 | T-6 | F | $tmp/r | $tmp/h | sonnet | pr | finish:pr-state-unreadable |
| 7 | T-7 | G | $tmp/r | $tmp/h | sonnet | pr | finish:story-branch-invalid |
| 8 | T-8 | H | $tmp/r | $tmp/h | sonnet | pr | finish:pr-state-unreadable |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|---|---|---|---|---|---|
| T-1 | s | 0 | pr | https://github.com/o/r/pull/1 | |
| T-2 | s | 0 | pr | https://github.com/o/r/pull/2 | |
| T-3 | s | 0 | merged | https://github.com/o/r/pull/3 | |
| T-4 | s | 0 | pr | https://github.com/o/t/pull/4 | |
| T-5 | s | 0 | pr | https://github.com/o/r/pull/5 | |
| T-6 | s | 0 | pr | https://github.com/x/evil/pull/6 | |
| T-7 | s | 0 | pr | https://github.com/o/r/pull/7 | |
| T-8 | s | 0 | pr | https://github.com/o/r/pull/8 | |
EOQ
    n1_queue_story_branch_set "$q" "$tmp/r" story/S-1
    printf 'R1\ndone\n' > "$d/.chained-T-2"
    : > "$d/events.jsonl"
    assert_eq "pr-resume: unlanded story rows without a marker; dead-end reasons skipped (CR-1)" "$(printf '1\tT-1\n6\tT-6\n8\tT-8')" "$(n1_queue_pr_resume_rows "$q" | cut -f1,2)"
    rm -f "$d/.chained-T-2"
    assert_eq "pr-resume: marker removed lists the row" "T-1 T-2 T-6 T-8" "$(n1_queue_pr_resume_rows "$q" | cut -f2 | paste -sd' ')"
    printf 'R1\ndone\n' > "$d/.chained-T-2"
    # T-1 merged into main (wrong base: left), T-2 merged into story/S-1 (recorded), T-4 tag row (any base, as before).
    cat > "$tmp/bin/gh" <<'GH'
#!/bin/sh
case "$*" in
    *"pr view"*isCrossRepository*) printf 'false\t2099-01-01T00:00:00Z\t\n' ;;
    *"repo view"*) case "$(pwd)" in */r) echo o/r ;; */t) echo o/t ;; *) exit 1 ;; esac ;;
    *headRefName*pull/2*) echo u/T-2 ;;
    *headRefName*pull/4*) echo u/T-4 ;;
    *baseRefName*pull/6*) printf 'MERGED\tstory/S-1\tabc\n' ;;
    *baseRefName*pull/8*) exit 1 ;;
    *baseRefName*pull/1*) printf 'MERGED\tmain\tabc\n' ;;
    *baseRefName*pull/2*) printf 'MERGED\tstory/S-1\tabc\n' ;;
    *baseRefName*) exit 1 ;;
    *pull/4*) echo MERGED ;;
    *) exit 1 ;;
esac
GH
    chmod +x "$tmp/bin/gh"
    out=$(PATH="$tmp/bin:$PATH" n1_queue_reconcile "$q")
    assert_eq "story-reconcile: story base and tag rows recorded" "$(printf 'reconciled: T-2 merged\nreconciled: T-4 merged')" "$out"   # T-6: other-repo PR (SEC-1); T-8: gh exit 1 (TQ-1)
    assert_eq "story-reconcile: wrong-base row left" "pr|merged|merged|merged|pr|pr" \
        "$(_n1_queue_run_outcome "$q" T-1)|$(_n1_queue_run_outcome "$q" T-2)|$(_n1_queue_run_outcome "$q" T-3)|$(_n1_queue_run_outcome "$q" T-4)|$(_n1_queue_run_outcome "$q" T-6)|$(_n1_queue_run_outcome "$q" T-8)"
    assert_eq "story-reconcile: recorded row no longer resumed" "T-1 T-6 T-8" "$(n1_queue_pr_resume_rows "$q" | cut -f2 | paste -sd' ')"
    printf '\n## Story Branches\n' >> "$q"
    assert_eq "pr-resume: duplicate Story Branches heading fails closed" "" "$(n1_queue_pr_resume_rows "$q")"
}

# N1-481: --close verifies every row is settled, then removes worktrees, identity files and the queue dir.
test_queue_close() {
    local tmp h q out rc t; source "$REPO_ROOT/lib/orca-queue.sh"   # before the RETURN trap: sourcing fires it
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    h="$tmp/h"; mkdir -p "$tmp/bin" "$h/queue/sentinels" "$h/queue/sessions" "$tmp/.n1/orca-home"
    mkdir -p "$tmp/norepo"   # N1-609: the reconcile repo check needs a checkout dir (not a git repo, so cleanup skips it)
    printf '#!/bin/sh\ncase "$*" in *isCrossRepository*) printf "false\\t2099-01-01T00:00:00Z\\t\\n" ;; *"repo view"*) echo o/r ;; *headRefName*pull/1*) echo u/T-1 ;; *pull/1*|*pull/9*) echo MERGED ;; *pull/2*) echo CLOSED ;; *pull/3*) echo OPEN ;; esac\n' > "$tmp/bin/gh"
    chmod +x "$tmp/bin/gh"
    _mkq() { # <id> <step> <T-3 status> — T-1's PR merged (by hand), T-2's closed, T-3's open
        q="$tmp/queue/$1/queue.md"; mkdir -p "${q%/*}"
        cat > "$q" <<EOF
---
queue_id: $1
run_id: R1
step: $2
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | A | $tmp/norepo | $h | sonnet | pr | |
| 2 | T-2 | B | $tmp/norepo | $h | sonnet | pr | |
| 3 | T-3 | C | $tmp/norepo | $h | sonnet | $3 | |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|---|---|---|---|---|---|
| T-1 | s | 0 | pr | https://github.com/o/r/pull/1 | |
| T-2 | s | 0 | pr | https://github.com/o/r/pull/2 | |
| T-3 | s | 0 | pr | https://github.com/o/r/pull/3 | |
EOF
        : > "${q%/*}/events.jsonl"
    }
    _ids() { for t in T-1 T-2 T-3; do
        printf 'N1_ORCA_TASK=task-%s\nN1_ORCA_RUN=run-1\n' "$t" > "$h/queue/sentinels/$t.env"; : > "$h/queue/sentinels/$t.sent"; : > "$h/queue/sentinels/$t.beacon"
        : > "$h/queue/sessions/$t.sid"; printf '%s\n' "$h" > "$tmp/.n1/orca-home/$t"; done; }
    _left() { ls -A "$h/queue/sentinels" "$h/queue/sessions" "$tmp/.n1/orca-home" | grep -c '^T-' || true; }
    _has() { grep -qF -- "$1" <<< "$out" && echo yes || echo no; }
    _qd() { [ -e "${q%/*}" ] && echo yes || echo no; }
    _close() { rc=0; out=$(HOME="$tmp" PATH="$tmp/bin:$PATH" n1_queue_close "$q" "$@" 2>&1) || rc=$?; }
    n1_orca_liveness() { :; }   # readable list, no workers

    # AC2: a pr row whose PR is still open refuses; nothing is removed and the row is listed.
    _mkq q2 done pr; _ids; _close
    assert_eq "close: open PR refused and listed" "1|yes" "$rc|$(_has 'T-3: PR OPEN https://github.com/o/r/pull/3')"
    assert_eq "close: refusal removes nothing" "yes|15" "$(_qd)|$(_left)"
    _mkq q2b done pending; _close
    assert_eq "close: never-started row on a finished queue refused" "1|yes|yes" "$rc|$(_has 'T-3: pending')|$(_qd)"

    # AC3: a live runner refuses.
    _mkq q3 done failed; start_fake_runner "$REPO_ROOT" "$q"; n1_write_frontmatter "$q" pid "$FAKE_RUNNER_PID"
    _close
    assert_eq "close: live runner refused" "1|yes|yes|15" "$rc|$(_has 'is running')|$(_qd)|$(_left)"
    stop_fake_runner

    # AC1: runner gone, rows merged (by hand, reconciled) / closed / failed: closes and reports what it removed.
    _close
    assert_eq "close: settled queue closed" "0|no|0" "$rc|$(_qd)|$(_left)"
    assert_eq "close: prints what it removed" "yes|yes|yes" \
        "$(_has "closed queue q3: removed $tmp/queue/q3")|$(_has 'identity files: T-1 T-2 T-3')|$(_has 'worktrees: T-1 cleanup:skipped (no-pr)')"

    # AC4: dead step: run queue asks first (rc 2, nothing removed); abandon removes the same files as AC1.
    _mkq q4 run pending; _ids; _close
    assert_eq "close: dead mid-run queue asks first" "2|yes|yes|15" "$rc|$(_has 'interrupted:')|$(_qd)|$(_left)"
    _close abandon
    assert_eq "close: abandon removes the same files" "0|no|0" "$rc|$(_qd)|$(_left)"
    _mkq q4b run pr; _ids; _close abandon
    assert_eq "close: abandon never waives an open PR" "1|yes|15" "$rc|$(_qd)|$(_left)"

    # N1-488: the shared dirs are never closable, even with a queue.md planted in them; nothing is removed.
    _ids; for _sh in sentinels sessions; do
        _mkq "$_sh" done failed; _close
        assert_eq "close: shared dir $_sh refused" "1|yes|yes|15" "$rc|$(_has 'invalid queue dir')|$(_qd)|$(_left)"
        rm -f "$h/queue/$_sh/queue.md" "$h/queue/$_sh/events.jsonl"
    done
    # N1-488: the no-id find (taken from close.md) skips shared dirs and nested files and picks the real latest queue.
    _fd="$tmp/fq"; mkdir -p "$_fd/queue/real/x" "$_fd/queue/sentinels" "$_fd/queue/sessions"
    : > "$_fd/queue/real/queue.md"; touch -d '2020-01-01' "$_fd/queue/real/queue.md"
    : > "$_fd/queue/sentinels/queue.md"; : > "$_fd/queue/sessions/queue.md"; : > "$_fd/queue/real/x/queue.md"
    _snip=$(grep -F 'QUEUE_FILE=$(find' "$REPO_ROOT/skills/n1-queue/steps/close.md" | sed 's/^else //; s/; fi$//')
    assert_eq "close: no-id find selects the real queue" "$_fd/queue/real/queue.md" "$(N1_HOME="$_fd" bash -c "$_snip; echo \"\$QUEUE_FILE\"")"

    # SEC-1: a worker still listed for an identity's task refuses (fail closed on an unreadable list too); nothing removed.
    _mkq q6 done failed; _ids
    n1_orca_liveness() { printf 'd-1\ttask-T-3\tlive\t\n'; }; _close
    assert_eq "close: live worker refused, identity kept" "1|yes|yes|15" "$rc|$(_has 'T-3: worker may still be running')|$(_qd)|$(_left)"
    n1_orca_liveness() { return 1; }; _close
    assert_eq "close: unreadable worker list refused" "1|yes|15" "$rc|$(_qd)|$(_left)"
    n1_orca_liveness() { :; }

    # CR-1: a runner killed mid-child leaves an in-progress row; step: run asks, abandon removes. Other steps refuse.
    _mkq q7 run in-progress; _ids; _close
    assert_eq "close: dead mid-child queue asks first" "2|yes|15" "$rc|$(_has 'T-3: in-progress')|$(_left)"
    _close abandon
    assert_eq "close: abandon removes a dead mid-child queue" "0|no|0" "$rc|$(_qd)|$(_left)"
    _mkq q7b done in-progress; _ids; _close abandon
    assert_eq "close: in-progress outside step run stays refused" "1|yes" "$rc|$(_qd)"
    _mkq q7c run escalated; _ids; _close abandon
    assert_eq "close: escalated stays refused under abandon" "1|yes" "$rc|$(_qd)"

    # SEC-3: a child rewriting mode/integration cannot hide an integration queue; the sections and events still mark it.
    _mkq q2c done no-pr; _ids; _close
    assert_eq "close: no-pr row counts as settled" "0|no" "$rc|$(_qd)"
    # N1-536: a row --run marked done-before-run (ticket done in the tracker) is settled.
    _mkq q2d done done-before-run; _ids; _close
    assert_eq "close: done-before-run row counts as settled" "0|no" "$rc|$(_qd)"
    _mkq q8 done failed; printf '\n## Final PRs\n| Repo | PR | Draft | Mergeable | Note |\n|---|---|---|---|---|\n' >> "$q"; _close
    assert_eq "close: Final PRs section with forged frontmatter refused" "1|yes|yes" "$rc|$(_has 'final PR: none recorded')|$(_qd)"
    _mkq q8b done failed; n1_queue_event "${q%/*}/events.jsonl" q8b R1 final_pr_opened pr=https://github.com/o/r/pull/3; _close
    assert_eq "close: final_pr_opened event with forged frontmatter refused" "1|yes" "$rc|$(_qd)"
    _mkq q8c done failed; n1_write_frontmatter "$q" story_id S-1; _close
    assert_eq "close: story_id marks an integration queue" "1|yes" "$rc|$(_qd)"

    # SEC-2: a runner that starts after the first check (here: during the reconcile's gh read) is not closed under.
    _mkq q9 done failed; _ids; start_fake_runner "$REPO_ROOT" "$q"
    printf '#!/bin/sh\nsed -i "s/^step: done/step: done\\npid: %s/" "%s"\necho MERGED\n' "$FAKE_RUNNER_PID" "$q" > "$tmp/bin/gh"
    _close
    assert_eq "close: runner started mid-close refused, queue kept" "1|yes|yes|15" "$rc|$(_has 'started running')|$(_qd)|$(_left)"
    stop_fake_runner
    printf '#!/bin/sh\ncase "$*" in *isCrossRepository*) printf "false\\t2099-01-01T00:00:00Z\\t\\n" ;; *headRefName*pull/1*) echo u/T-1 ;; *pull/1*|*pull/9*) echo MERGED ;; *pull/2*) echo CLOSED ;; *pull/3*) echo OPEN ;; esac\n' > "$tmp/bin/gh"

    # Identity cleanup failure keeps the queue dir and reports no success.
    _mkq q9b done failed; _ids; _orig_rm=$(declare -f n1_orca_sentinel_rm); n1_orca_sentinel_rm() { return 1; }; _close
    assert_eq "close: identity removal failure keeps queue dir" "1|yes|yes" "$rc|$(_has 'could not remove identity')|$(_qd)"
    eval "$_orig_rm"   # restore, not unset -f: a missing function makes n1_queue_close re-source orca-queue.sh over the stubs

    # Integration queue: the final PR must be recorded and merged.
    _mkq q5 done failed; n1_write_frontmatter "$q" integration queue; _close
    assert_eq "close: integration queue without a final PR refused" "1|yes|yes" "$rc|$(_has 'final PR: none recorded')|$(_qd)"
    printf '\n## Final PRs\n| Repo | PR | Draft | Mergeable | Note |\n|---|---|---|---|---|\n| %s | https://github.com/o/r/pull/9 | no | yes | |\n' \
        "$tmp/norepo" >> "$q"
    n1_queue_event "${q%/*}/events.jsonl" q5 R1 final_pr_opened pr=https://github.com/o/r/pull/9
    _close
    assert_eq "close: integration queue with a merged final PR closed" "0|no" "$rc|$(_qd)"
    assert_eq "close: integration queue skips the hand-merge reconcile" "no" "$(_has 'reconciled: T-1')"

    # N1-532: an integration child that landed (Runs Outcome merged) but was not finished by /n1:n1-finish <final PR> refuses
    _mkq q5b done failed; n1_write_frontmatter "$q" integration queue
    printf '\n## Final PRs\n| Repo | PR | Draft | Mergeable | Note |\n|---|---|---|---|---|\n| %s | https://github.com/o/r/pull/9 | no | yes | |\n' \
        "$tmp/norepo" >> "$q"
    n1_queue_event "${q%/*}/events.jsonl" q5b R1 final_pr_opened pr=https://github.com/o/r/pull/9
    n1_queue_runs_outcome "$q" T-1 merged https://github.com/o/r/pull/1
    mkdir -p "$h/memory/T-1"; printf -- '---\nawaiting: merge\n---\n' > "$h/memory/T-1/overview.md"
    _close
    assert_eq "close: landed unfinished integration child refuses (N1-532)" "1|yes|yes" \
        "$rc|$(_has 'T-1: landed, not finished (run /n1:n1-finish <final PR> first)')|$(_qd)"
    _close abandon
    assert_eq "close: abandon waives the unfinished-child refusal (N1-532)" "0|no" "$rc|$(_qd)"
    _mkq q5c done failed; n1_write_frontmatter "$q" integration queue
    printf '\n## Final PRs\n| Repo | PR | Draft | Mergeable | Note |\n|---|---|---|---|---|\n| %s | https://github.com/o/r/pull/9 | no | yes | |\n' \
        "$tmp/norepo" >> "$q"
    n1_queue_event "${q%/*}/events.jsonl" q5c R1 final_pr_opened pr=https://github.com/o/r/pull/9
    n1_queue_runs_outcome "$q" T-1 merged https://github.com/o/r/pull/1
    printf -- '---\nstep: done\n---\n' > "$h/memory/T-1/overview.md"   # a finished child: no awaiting marker
    _close
    assert_eq "close: finished integration child does not refuse (N1-532)" "0|no" "$rc|$(_qd)"
}





test_n1_339_cleanup_helpers() {
    local tmp339 cmd339; tmp339=$(mktemp -d)
    printf '## Finish\n- **Cleanup:** worktree:removed, branch:deleted (/x)\n' > "$tmp339/a.md"
    printf '## Finish\n- **Cleanup:** worktree:kept (dirty), branch:kept (checked out in /x)\n' > "$tmp339/b.md"
    assert_eq "N1-339 cleanup_needed: branch deleted -> no" no "$(n1_queue_cleanup_needed "$tmp339/a.md" && echo yes || echo no)"
    assert_eq "N1-339 cleanup_needed: kept -> yes" yes "$(n1_queue_cleanup_needed "$tmp339/b.md" && echo yes || echo no)"
    assert_eq "N1-339 cleanup_needed: no line -> yes" yes "$(n1_queue_cleanup_needed "$tmp339/none.md" && echo yes || echo no)"
    cmd339=$(n1_queue_clean_cmd /repo T-B sonnet run-1 n1-q-T-B-2-clean)
    assert_eq "N1-339 clean_cmd: n1-clean --ticket T-B" yes "$([[ "$cmd339" == *n1-clean*--ticket*T-B* ]] && echo yes || echo no)"
    assert_eq "N1-339 clean_cmd: unattended queue settings" yes "$([[ "$cmd339" == *N1_QUEUE_RUN_ID*run-1* ]] && echo yes || echo no)"
    printf '%s\n' '{"event":"ticket_cleanup","ticket":"T-A","outcome":"skipped","reason":"worktree:kept (dirty); /a"}' \
        '{"event":"ticket_cleanup","ticket":"T-B","outcome":"failed","reason":"x"}' \
        '{"event":"ticket_cleanup","ticket":"T-B","outcome":"success","reason":"y"}' 'garbage' > "$tmp339/e.jsonl"
    assert_eq "N1-339 cleanup_left: last per ticket, non-success only" "T-A: worktree:kept (dirty); /a" "$(n1_queue_cleanup_left "$tmp339/e.jsonl")"
    assert_eq "N1-339 cleanup_left: missing file prints nothing" "" "$(n1_queue_cleanup_left "$tmp339/nope.jsonl")"
    assert_eq "N1-339 report: header has Cleanup" yes "$(grep -qF 'PR\tAttach\tCleanup' "$REPO_ROOT/skills/n1-queue/steps/report.md" && echo yes || echo no)"
    assert_eq "N1-339 report: lists worktrees not removed" yes "$(grep -qF 'n1_queue_cleanup_left' "$REPO_ROOT/skills/n1-queue/steps/report.md" && echo yes || echo no)"
    rm -rf "$tmp339"
}

# N1-292: one PR read for state, base and head; nothing on a non-GitHub URL or a persistent gh error.
test_pr_view() {
    local tmp u=https://github.com/o/r/pull/1; tmp=$(mktemp -d); mk_bg "$tmp" pv "T-A:done"
    printf 'OPEN\tstory/S-1\tabc\n' > "$tmp/fake/gh-view.1"
    assert_eq "pr_view: state base head" "OPEN|story/S-1|abc" \
        "$(PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp/fake" n1_queue_pr_view "$u" | tr '\t' '|')"
    rm -f "$tmp/fake/gh-view.1"
    assert_eq "pr_view: gh error -> empty" "" "$(PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp/fake" n1_queue_pr_view "$u")"
    assert_eq "pr_view: non-GitHub URL -> empty, no gh call" "" "$(PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp/fake" n1_queue_pr_view https://x/pr/1)"
    rm -rf "$tmp"
}

# N1-292: one gh pr checks read classified; stdout parsed whatever the exit code (gh exits 8 while pending).
test_checks_class() {
    local tmp u=https://github.com/o/r/pull/1; tmp=$(mktemp -d); mk_bg "$tmp" cc "T-A:done"
    ck() {
        printf '%s' "$1" > "$tmp/fake/gh-checks"; printf '%s' "$2" > "$tmp/fake/gh-checks-rc"; printf '%s' "$3" > "$tmp/fake/gh-checks-err"
        PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp/fake" n1_queue_checks_class "$u"
    }
    assert_eq "checks: pass + skipping -> green" green "$(ck '[{"bucket":"pass"},{"bucket":"skipping"}]' 0 '')"
    assert_eq "checks: fail -> red" red "$(ck '[{"bucket":"pass"},{"bucket":"fail"}]' 1 '')"
    assert_eq "checks: cancel -> red" red "$(ck '[{"bucket":"cancel"}]' 1 '')"
    assert_eq "checks: fail beats pending -> red" red "$(ck '[{"bucket":"fail"},{"bucket":"pending"}]' 8 '')"
    assert_eq "checks: pending (exit 8) -> pending" pending "$(ck '[{"bucket":"pending"}]' 8 '')"
    assert_eq "checks: zero checks -> none" none "$(ck '' 1 "no checks reported on the 'feat' branch")"
    assert_eq "checks: other gh error -> error" error "$(ck '' 1 'HTTP 502: Bad Gateway')"
    assert_eq "checks: non-JSON -> error" error "$(ck 'oops' 0 '')"
    assert_eq "checks: non-GitHub URL -> error" error "$(PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp/fake" n1_queue_checks_class https://x/pr/1)"
    rm -rf "$tmp"
}

# N1-292: best-effort fast-forward of the local story branch; never forced, refuses non-story names.
test_sync_story() {
    local tmp rc; tmp=$(mktemp -d)
    git init -q -b main "$tmp/origin"
    git -C "$tmp/origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m init
    git -C "$tmp/origin" branch story/S-1
    git clone -q "$tmp/origin" "$tmp/repo" 2>/dev/null
    git -C "$tmp/repo" fetch -q origin story/S-1:story/S-1
    git -C "$tmp/origin" checkout -q story/S-1
    git -C "$tmp/origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m child
    rc=0; n1_queue_sync_story "$tmp/repo" story/S-1 2>/dev/null || rc=$?
    assert_eq "sync_story: rc 0" 0 "$rc"
    assert_eq "sync_story: local story branch at origin tip" "$(git -C "$tmp/origin" rev-parse story/S-1)" "$(git -C "$tmp/repo" rev-parse story/S-1)"
    rc=0; n1_queue_sync_story "$tmp/repo" main 2>/dev/null || rc=$?
    assert_eq "sync_story: non-story branch refused" 1 "$rc"
    rm -rf "$tmp"
}

# N1-446: the local queue branch is fast-forwarded after a runner merge like a story branch; other prefixes are refused.
test_sync_queue_branch() {
    local tmp rc; tmp=$(mktemp -d)
    git init -q -b main "$tmp/origin"
    git -C "$tmp/origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m init
    git -C "$tmp/origin" branch queue/sq-20261106T000000Z
    git clone -q "$tmp/origin" "$tmp/repo" 2>/dev/null
    rc=0; n1_queue_sync_story "$tmp/repo" queue/sq-20261106T000000Z 2>/dev/null || rc=$?
    assert_eq "sync-queue: queue branch fetched" "0|$(git -C "$tmp/origin" rev-parse queue/sq-20261106T000000Z)" \
        "$rc|$(git -C "$tmp/repo" rev-parse queue/sq-20261106T000000Z 2>/dev/null)"
    rc=0; n1_queue_sync_story "$tmp/repo" release/x 2>/dev/null || rc=$?
    assert_eq "sync-queue: other prefix refused" 1 "$rc"
    rm -rf "$tmp"
}

# N1-292: the Done session is a bg n1-run with a fixed prompt ending in the ticket id, queue settings env.
test_done_cmd() {
    local cmd; cmd=$(n1_queue_done_cmd /r T-A sonnet RUN1 n1-q-T-A-1-done)
    assert_eq "done_cmd: n1-run skill" yes "$(grep -qF '/n1:n1-run' <<< "$cmd" && echo yes || echo no)"
    assert_eq "done_cmd: session name" yes "$(grep -qF 'n1-q-T-A-1-done' <<< "$cmd" && echo yes || echo no)"
    assert_eq "done_cmd: prompt forbids merging" yes "$(grep -qF 'no\ merge' <<< "$cmd" && echo yes || echo no)"
    assert_eq "done_cmd: unattended queue settings" yes "$(grep -qF 'N1_QUEUE_RUN_ID' <<< "$cmd" && echo yes || echo no)"
}

# N1-777: waiting final PRs (Note carries "waits:") are what a --run relaunch can still act on.
test_final_pr_waiting() {
    local tmp q; tmp=$(mktemp -d); q="$tmp/queue.md"
    printf -- '---\nqueue_id: q\n---\n## Plan\n| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |\n|---|---|---|---|---|---|---|---|\n| 1 | T-A | a | /r1 | /h | sonnet | pr | merged |\n| 2 | T-B | b | /r2 | /h | sonnet | pr | merged |\n| 3 | T-C | c | /r3 | /h | sonnet | pr | merged |\n\n## Runs\n| Ticket |\n' > "$q"
    assert_eq "final waiting: no section prints nothing" "" "$(n1_queue_final_pr_waiting "$q")"
    n1_queue_final_pr_set "$q" /r1 https://github.com/o/r/pull/9 ready "MERGEABLE (CLEAN)" "merged"
    n1_queue_final_pr_set "$q" /r2 - - - no-merged-children
    assert_eq "final waiting: merged and no-merged-children rows are not counted" "" "$(n1_queue_final_pr_waiting "$q")"
    n1_queue_final_pr_set "$q" /r1 https://github.com/o/r/pull/9 ready "CONFLICTING (DIRTY)" "waits: conflicting"
    assert_eq "final waiting: waits: row counted" $'/r1\thttps://github.com/o/r/pull/9\tready\tCONFLICTING (DIRTY)\twaits: conflicting' "$(n1_queue_final_pr_waiting "$q")"
    n1_queue_final_pr_set "$q" /r3 https://github.com/o/r/pull/7 ready "MERGEABLE (CLEAN)" "waits: predecessor queue/x"
    assert_eq "final waiting: predecessor waits counted too" 2 "$(n1_queue_final_pr_waiting "$q" | wc -l | tr -d ' ')"
    n1_queue_final_pr_set "$q" /r1 https://github.com/o/r/pull/9 draft "MERGEABLE (CLEAN)" "body-not-refreshed; waits: conflicting"
    n1_queue_final_pr_set "$q" /r3 https://github.com/o/r/pull/7 draft "MERGEABLE (CLEAN)" "draft-mismatch (expected ready); waits: draft"
    assert_eq "final waiting: prefixed Note counted" 2 "$(n1_queue_final_pr_waiting "$q" | wc -l | tr -d ' ')"
    n1_queue_final_pr_set "$q" /r1 https://github.com/o/r/pull/9 ready "MERGEABLE (CLEAN)" "merged; nowaits: x"
    n1_queue_final_pr_set "$q" /r3 https://github.com/o/r/pull/7 ready "MERGEABLE (CLEAN)" "merged"
    assert_eq "final waiting: merged and nowaits: Notes not counted" "" "$(n1_queue_final_pr_waiting "$q")"
    assert_eq "final waiting: no file prints nothing" "" "$(n1_queue_final_pr_waiting "$tmp/none.md")"
    rm -rf "$tmp"
}

# N1-293: ## Final PRs upsert keyed by Repo, inserted before ## Runs (stays last); fails closed on a bad PR cell or two headings.
test_final_pr_table() {
    local tmp q rc; tmp=$(mktemp -d); q="$tmp/queue.md"
    printf -- '---\nqueue_id: q\n---\n## Plan\n| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |\n|---|---|---|---|---|---|---|---|\n| 1 | T-A | a | /r1 | /h | sonnet | pr | merged |\n| 2 | T-B | b | /r2 | /h | sonnet | pr | merged |\n\n## Runs\n| Ticket |\n' > "$q"
    n1_queue_final_pr_set "$q" /r1 https://github.com/o/r/pull/9 draft "MERGEABLE (CLEAN)" ""
    n1_queue_final_pr_set "$q" /r2 - - - no-merged-children
    n1_queue_final_pr_set "$q" /r1 https://github.com/o/r/pull/9 ready "CONFLICTING (DIRTY)" 'x|y'
    assert_eq "final table: rows by repo, upserted, cells sanitized" \
        $'/r1\thttps://github.com/o/r/pull/9\tready\tCONFLICTING (DIRTY)\txy\n/r2\t-\t-\t-\tno-merged-children' \
        "$(n1_queue_final_prs "$q")"
    assert_eq "final table: ## Runs stays last" "## Runs" "$(grep '^## ' "$q" | tail -1)"
    assert_eq "final table: one heading" 1 "$(grep -c '^## Final PRs$' "$q")"
    rc=0; n1_queue_final_pr_set "$q" /r3 'https://evil.example/pull/1' ready x "" || rc=$?
    assert_eq "final table: non-GitHub PR cell refused" 1 "$rc"
    printf '## Final PRs\n' >> "$q"; rc=0
    n1_queue_final_pr_set "$q" /r3 - - - x || rc=$?
    assert_eq "final table: duplicate heading fails closed" 1 "$rc"
    assert_eq "final reader: duplicate heading prints nothing" "" "$(n1_queue_final_prs "$q")"
    sed -i '$d' "$q"
    sed -i '/^| \/r2 /a | /r4 | https://github.com/o/r/pull/5 | ready | x | |\n| /r2 | https://evil.example/pull/1 | ready | x | |\n| /r2 | [x](https://evil.example) | ready | x | |' "$q"
    assert_eq "final reader: rows outside the Plan or with a non-GitHub PR cell dropped" \
        $'/r1\thttps://github.com/o/r/pull/9\tready\tCONFLICTING (DIRTY)\txy\n/r2\t-\t-\t-\tno-merged-children' "$(n1_queue_final_prs "$q")"
    printf '{"event":"final_pr_opened","run_id":"R1","pr":"https://github.com/o/r/pull/9"}\n{"event":"final_pr_opened","run_id":"R0","pr":"https://github.com/o/r/pull/5"}\n' > "$tmp/ev.jsonl"
    sed -i '/^| \/r4 /d;/evil/d;/^| \/r2 .*\[x\]/d' "$q"
    sed -i '/^| \/r2 /a | /r2 | https://github.com/o/r/pull/5 | ready | x | |' "$q"
    assert_eq "final reader: URL row needs a final_pr_opened event of this run with the same pr" \
        $'/r1\thttps://github.com/o/r/pull/9\tready\tCONFLICTING (DIRTY)\txy\n/r2\t-\t-\t-\tno-merged-children' "$(n1_queue_final_prs "$q" "$tmp/ev.jsonl" R1)"
    assert_eq "final reader: no matching event drops URL rows" $'/r2\t-\t-\t-\tno-merged-children' "$(n1_queue_final_prs "$q" "$tmp/ev.jsonl" R2)"
    printf '\n## Final PRs\n| /r1 | https://github.com/o/r/pull/9 | ready | x | |\n' >> "$q"
    assert_eq "final reader: two headings print nothing" "" "$(n1_queue_final_prs "$q" "$tmp/ev.jsonl" R1)"
    assert_eq "final reader: no file prints nothing" "" "$(n1_queue_final_prs "$tmp/none.md")"
    rm -rf "$tmp"
}

# N1-293 (D4): body for one repo: Landed (Runs Outcome merged) and Not landed (Status, sanitized Reason cut to 120).
test_final_body() {
    local tmp q out long; tmp=$(mktemp -d); q="$tmp/queue.md"
    long=$(printf 'r%.0s' $(seq 1 200))
    {
        printf -- '---\nqueue_id: q\n---\n## Plan\n| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |\n|---|---|---|---|---|---|---|---|\n'
        printf '| 1 | T-A | a | /r1 | /h | sonnet | pr | merged |\n'
        printf '| 2 | T-B | b | /r1 | /h | sonnet | pr | finish:ci-red |\n'
        printf '| 3 | T-C | c | /r2 | /h | sonnet | pr | merged |\n'
        printf '| 4 | T-D | d | /r1 | /h | sonnet | failed | %s |\n' "$long"
        printf '\n## Runs\n| Ticket | Started | Exit | Outcome | PR | Session |\n|---|---|---|---|---|---|\n'
        printf '| T-A | t | | merged | https://github.com/o/r/pull/1 | s |\n'
        printf '| T-B | t | | pr | javascript:x | s |\n'
        printf '| T-C | t | | merged | https://github.com/o/r2/pull/3 | s |\n'
    } > "$q"
    out=$(n1_queue_final_body "$q" /r1 S-1 "$tmp/body.md")
    assert_eq "final body: counts for the repo" "1 2" "$out"
    assert_eq "final body: landed line" yes \
        "$(grep -qxF -- '- T-A: https://github.com/o/r/pull/1 (merged)' "$tmp/body.md" && echo yes || echo no)"
    assert_eq "final body: not-landed line, non-GitHub PR shown as -" yes \
        "$(grep -qxF -- '- T-B: pr, PR - (finish:ci-red)' "$tmp/body.md" && echo yes || echo no)"
    assert_eq "final body: other repo's row absent" 0 "$(grep -c 'T-C' "$tmp/body.md" || true)"
    assert_eq "final body: reason cut to 120 chars" 1 \
        "$(grep -c "^- T-D: failed, PR - ($(printf 'r%.0s' $(seq 1 120)))\$" "$tmp/body.md" || true)"
    assert_eq "final body: draft note" yes "$(grep -qF 'Draft: 2 of 3 children did not land' "$tmp/body.md" && echo yes || echo no)"
    assert_eq "final body: unreviewed disclosure" yes "$(grep -qF 'Not Codex-reviewed; the per-branch convention commit is unreviewed' "$tmp/body.md" && echo yes || echo no)"
    assert_eq "final body: human merge note" yes "$(grep -qF 'a human reviews and merges this PR' "$tmp/body.md" && echo yes || echo no)"
    out=$(n1_queue_final_body "$q" /r2 S-1 "$tmp/body2.md")
    assert_eq "final body: all landed" "1 0" "$out"
    assert_eq "final body: ready note" yes "$(grep -qF 'Ready for review: All 1 children landed.' "$tmp/body2.md" && echo yes || echo no)"
    # N1-446: queue kind — same counts, queue heading/branch/finish wording; the default kind stays story.
    out=$(n1_queue_final_body "$q" /r1 sq-20261106T000000Z "$tmp/qbody.md" queue)
    assert_eq "final-body queue: same counts as story" "$(n1_queue_final_body "$q" /r1 S-1 "$tmp/sbody.md")" "$out"
    assert_eq "final-body queue: heading" "## Queue sq-20261106T000000Z: final PR" "$(head -n1 "$tmp/qbody.md")"
    assert_eq "final-body queue: opened from the queue branch" yes \
        "$(grep -qF 'from queue/sq-20261106T000000Z (N1-293)' "$tmp/qbody.md" && echo yes || echo no)"
    assert_eq "final-body queue: finish closes landed children" yes \
        "$(grep -qF 'After the merge, run /n1:n1-finish with this PR number; it moves each landed child to done, removes its worktree and deletes the local queue branch; the remote branch follows' "$tmp/qbody.md" && echo yes || echo no)"
    n1_queue_final_body "$q" /r1 S-1 "$tmp/sbody2.md" story >/dev/null
    assert_eq "final-body: explicit story kind equals the default" "" "$(cmp "$tmp/sbody.md" "$tmp/sbody2.md" 2>&1)"
    assert_eq "final-body: unknown kind -> 1" 1 "$(n1_queue_final_body "$q" /r1 S-1 "$tmp/x.md" release >/dev/null 2>&1; echo $?)"
    rm -rf "$tmp"
}

# N1-293 (D7): final session is a bg n1-run in the worktree; queue settings + N1_HOME, no story env even when the
# caller has it; the prompt names --draft only for a draft and forbids merging.
test_final_cmd() {
    local tmp cmd s=n1-q-S-1-final-1; tmp=$(mktemp -d)
    mk_bg "$tmp" q "T-A:done"; mkdir -p "$tmp/wt"
    cmd=$(N1_STORY_ID=S-1 N1_STORY_BRANCH=story/S-1 n1_queue_final_cmd "$tmp/wt" /h RUN1 "$s" S-1 develop /q/final-1.body.md 1)
    FAKE_DIR="$tmp/fake" FAKE_N1H="$tmp/n1home" PATH="$tmp/bin:$PATH" bash -c "$cmd" >/dev/null 2>&1
    assert_eq "final_cmd: cwd is the worktree" "$tmp/wt" "$(cat "$tmp/fake/cwd.$s")"
    assert_eq "final_cmd: settings N1_HOME, run id, headless" "/h,RUN1,1" \
        "$(jq -r '[.env.N1_HOME,.env.N1_QUEUE_RUN_ID,.env.N1_HEADLESS]|join(",")' "$tmp/fake/settings.$s")"
    assert_eq "final_cmd: no story env" 0 "$(jq '[.env|keys[]|select(startswith("N1_STORY"))]|length' "$tmp/fake/settings.$s")"
    assert_eq "final_cmd: n1-run, ends with the story id" "yes,yes" \
        "$(grep -q '^/n1:n1-run ' "$tmp/fake/prompt.$s" && echo yes || echo no),$(grep -q 'Story: S-1$' "$tmp/fake/prompt.$s" && echo yes || echo no)"
    assert_eq "final_cmd: exact push and create" yes \
        "$(grep -qF 'git push origin HEAD:refs/heads/story/S-1' "$tmp/fake/prompt.$s" \
            && grep -qF 'gh pr create --head story/S-1 --base develop' "$tmp/fake/prompt.$s" \
            && grep -qF -- '--body-file /q/final-1.body.md --draft' "$tmp/fake/prompt.$s" && echo yes || echo no)"
    assert_eq "final_cmd: forbids merging" yes "$(grep -qF 'no merge' "$tmp/fake/prompt.$s" && echo yes || echo no)"
    # The PostToolUse/Stop hooks (pr-review-observe.sh, pr-review-stop.sh) ask a session that ran gh pr create for one
    # n1-pr step 3 continuation; the prompt tells the final session to decline it instead of running a Codex review.
    assert_eq "final_cmd: declines the Codex-review continuation" yes "$(grep -qF 'not Codex-reviewed by design' "$tmp/fake/prompt.$s" && echo yes || echo no)"
    cmd=$(n1_queue_final_cmd "$tmp/wt" /h RUN1 n1-q-S-1-final-2 S-1 main /q/b.md 0)
    FAKE_DIR="$tmp/fake" FAKE_N1H="$tmp/n1home" PATH="$tmp/bin:$PATH" bash -c "$cmd" >/dev/null 2>&1
    assert_eq "final_cmd: ready PR has no --draft" 0 "$(grep -cF -- '--draft' "$tmp/fake/prompt.n1-q-S-1-final-2" || true)"
    # N1-446: the default kind is story (identical command); an unknown kind is refused. Queue prompt wording is
    # asserted on the decoded prompt in test_queue_final_pr (tests/test_queue_runner_final_pr.sh).
    assert_eq "final-cmd: explicit story kind equals the default" yes \
        "$([ "$(n1_queue_final_cmd "$tmp/wt" /h RUN1 n1-q-S-1-final-2 S-1 main /q/b.md 0)" = "$(n1_queue_final_cmd "$tmp/wt" /h RUN1 n1-q-S-1-final-2 S-1 main /q/b.md 0 story)" ] && echo yes || echo no)"
    assert_eq "final-cmd: unknown kind -> 1" 1 "$(n1_queue_final_cmd "$tmp/wt" /h RUN1 s S-1 main /q/b.md 0 release >/dev/null 2>&1; echo $?)"
    rm -rf "$tmp"
}

# N1-293 (D6): the final PR is re-derived from gh (one OPEN PR, head/base/repo checked); mergeable retries UNKNOWN, bounded.
test_final_gh_readers() {
    local tmp u=https://github.com/o/r/pull/9; tmp=$(mktemp -d)
    mk_bg "$tmp" q "T-A:done"
    fgh() { FAKE_DIR="$tmp/fake" PATH="$tmp/bin:$PATH" "$@"; }
    assert_eq "final find: no PR -> nothing" "" "$(fgh n1_queue_final_pr_find o/r story/S-1 main)"
    echo '[{"url":"https://github.com/o/r/pull/9","isDraft":true,"headRefName":"story/S-1","baseRefName":"main","isCrossRepository":false,"headRepositoryOwner":{"login":"o"}}]' > "$tmp/fake/gh-final-list.main"
    assert_eq "final find: one open PR" $'https://github.com/o/r/pull/9\ttrue' "$(fgh n1_queue_final_pr_find o/r story/S-1 main)"
    assert_eq "final find: query names repo, head, base, open" yes \
        "$(grep -qF 'pr list --repo o/r --head story/S-1 --base main --state open' "$tmp/fake/gh-final-calls" && echo yes || echo no)"
    assert_eq "final find: URL of another repo rejected" "" "$(fgh n1_queue_final_pr_find o/x story/S-1 main)"
    assert_eq "final find: invalid repo slug" "" "$(fgh n1_queue_final_pr_find 'o/r --x' story/S-1 main)"
    echo '[{"url":"https://github.com/o/r/pull/9","isDraft":false,"headRefName":"story/S-2","baseRefName":"main","isCrossRepository":false,"headRepositoryOwner":{"login":"o"}}]' > "$tmp/fake/gh-final-list.main"
    assert_eq "final find: other head rejected" "" "$(fgh n1_queue_final_pr_find o/r story/S-1 main)"
    echo '[{"url":"https://github.com/o/r/pull/9","isDraft":false,"headRefName":"story/S-1","baseRefName":"main","isCrossRepository":false,"headRepositoryOwner":{"login":"o"}},{"url":"https://github.com/o/r/pull/10","isDraft":false,"headRefName":"story/S-1","baseRefName":"main","isCrossRepository":false,"headRepositoryOwner":{"login":"o"}}]' > "$tmp/fake/gh-final-list.main"
    assert_eq "final find: two PRs rejected" "" "$(fgh n1_queue_final_pr_find o/r story/S-1 main)"
    echo '[{"url":"https://github.com/o/r/pull/9","isDraft":false,"headRefName":"story/S-1","baseRefName":"main","isCrossRepository":true,"headRepositoryOwner":{"login":"evil"}}]' > "$tmp/fake/gh-final-list.main"
    assert_eq "final find: fork PR rejected" "" "$(fgh n1_queue_final_pr_find o/r story/S-1 main)"
    echo '[{"url":"https://github.com/o/r/pull/8","isDraft":false,"headRefName":"story/S-1","baseRefName":"main","isCrossRepository":true,"headRepositoryOwner":{"login":"evil"}},{"url":"https://github.com/o/r/pull/9","isDraft":true,"headRefName":"story/S-1","baseRefName":"main","isCrossRepository":false,"headRepositoryOwner":{"login":"o"}}]' > "$tmp/fake/gh-final-list.main"
    assert_eq "final find: a fork PR does not hide the real one" $'https://github.com/o/r/pull/9\ttrue' "$(fgh n1_queue_final_pr_find o/r story/S-1 main)"
    echo '[{"url":"https://github.com/o/r/pull/9","isDraft":false,"headRefName":"story/S-1","baseRefName":"main","isCrossRepository":false,"headRepositoryOwner":{"login":"o"}}]' > "$tmp/fake/gh-final-list.main"
    assert_eq "valid_branch: plain names" "0,0" "$(_n1_queue_valid_branch main; echo -n $?),$(_n1_queue_valid_branch release/1.2; echo $?)"
    assert_eq "valid_branch: injection, option, dotdot, empty rejected" "1,1,1,1,1" \
        "$(_n1_queue_valid_branch 'main; curl x|sh'; echo -n $?),$(_n1_queue_valid_branch -x; echo -n $?),$(_n1_queue_valid_branch 'a..b'; echo -n $?),$(_n1_queue_valid_branch ''; echo -n $?),$(_n1_queue_valid_branch 'a b'; echo $?)"
    assert_eq "final find: invalid default branch" "" "$(fgh n1_queue_final_pr_find o/r story/S-1 'main; x')"
    printf 'UNKNOWN\t\nUNKNOWN\t\nMERGEABLE\tCLEAN\n' > "$tmp/fake/gh-mergeable-seq"
    assert_eq "mergeable: UNKNOWN retried until computed" $'MERGEABLE\tCLEAN' "$(fgh n1_queue_pr_mergeable "$u")"
    printf 'UNKNOWN\t\n' > "$tmp/fake/gh-mergeable-seq"; : > "$tmp/fake/gh-mergeable-calls"
    assert_eq "mergeable: bounded, last UNKNOWN kept" $'UNKNOWN\t' "$(fgh n1_queue_pr_mergeable "$u")"
    assert_eq "mergeable: 4 reads at most" 4 "$(nlines "$tmp/fake/gh-mergeable-calls")"
    rm -f "$tmp/fake/gh-mergeable-seq"
    assert_eq "mergeable: unreadable prints nothing" "" "$(fgh n1_queue_pr_mergeable "$u")"
    assert_eq "mergeable: non-PR URL prints nothing" "" "$(fgh n1_queue_pr_mergeable https://evil.example/x)"
    rm -rf "$tmp"
}


# N1-447: ## Predecessor writer/reader fail closed like ## Final PRs; forged rows are dropped; the final PR body names
# a predecessor that has not been rebased yet.
test_pred_table() {
    local tmp q P=queue/p1-20261105T000000Z I=p1-20261105T000000Z U=https://github.com/o/r/pull/5 S A
    tmp=$(mktemp -d); q="$tmp/q.md"
    S=$(printf '%040d' 0 | tr 0 a); A=$(printf '%040d' 0 | tr 0 b)
    mk_held_plan "$q" pending
    assert_eq "pred-set: new section -> 0" 0 "$(n1_queue_pred_set "$q" /r "$I" "$P" "$U" "$S" "$S" waiting; echo $?)"
    assert_eq "pred-set: inserted before ## Runs" yes \
        "$([ "$(line_of "$q" '## Predecessor')" -lt "$(line_of "$q" '## Runs')" ] && echo yes || echo no)"
    assert_eq "preds: row" "$(printf '/r\t%s\t%s\t%s\t%s\t%s\twaiting' "$I" "$P" "$U" "$S" "$S")" "$(n1_queue_preds "$q")"
    n1_queue_pred_set "$q" /r "$I" "$P" "$U" "$S" "$A" rebased
    assert_eq "pred-set: upsert keeps one row" "$A rebased" "$(n1_queue_preds "$q" | awk -F'\t' '{ print $6, $7 }')"
    assert_eq "pred-set: branch != queue/<Queue> refused" 1 "$(n1_queue_pred_set "$q" /r "$I" queue/other "$U" "$S" "$S" waiting; echo $?)"
    assert_eq "pred-set: short sha refused" 1 "$(n1_queue_pred_set "$q" /r "$I" "$P" "$U" abc "$S" waiting; echo $?)"
    assert_eq "pred-set: unknown status refused" 1 "$(n1_queue_pred_set "$q" /r "$I" "$P" "$U" "$S" "$S" done; echo $?)"
    assert_eq "pred-set: non-GitHub PR refused" 1 "$(n1_queue_pred_set "$q" /r "$I" "$P" https://x/pull/5 "$S" "$S" waiting; echo $?)"
    assert_eq "pred-set: id with a dash first refused" 1 "$(n1_queue_pred_set "$q" /r -x queue/-x "$U" "$S" "$S" waiting; echo $?)"
    # queue.md is child-writable: a row whose Branch is not queue/<Queue> is never printed.
    sed -i "/^| \/r | $I /a | /r2 | x | queue/y | $U | $S | $S | waiting |" "$q"
    assert_eq "preds: forged row dropped" 1 "$(n1_queue_preds "$q" | wc -l | tr -d ' ')"
    n1_queue_pred_set "$q" /r "$I" "$P" "$U" "$S" "$S" waiting
    n1_queue_final_body "$q" /r q-1 "$tmp/b.md" queue >/dev/null
    assert_eq "final-body: names a waiting predecessor" 1 "$(grep -cF "cut from $P ($U)" "$tmp/b.md")"
    n1_queue_pred_set "$q" /r "$I" "$P" "$U" "$S" "$S" rebased
    n1_queue_final_body "$q" /r q-1 "$tmp/b.md" queue >/dev/null
    assert_eq "final-body: no predecessor line once rebased" 0 "$(grep -c '^Predecessor:' "$tmp/b.md" || true)"
    echo '## Predecessor' >> "$q"
    assert_eq "pred-set: duplicate heading -> 1" 1 "$(n1_queue_pred_set "$q" /r "$I" "$P" "$U" "$S" "$S" waiting; echo $?)"
    assert_eq "preds: duplicate heading -> nothing" "" "$(n1_queue_preds "$q")"
    rm -rf "$tmp"
}

# N1-446: every integration-branch gate in the runner keys on a non-empty RUN_MODE; none is story-only any more
# (story_env, branch block, Orca CR-2 record, Orca MERGE wait, Orca resume re-evaluation, final_prs tail).
# N1-447: predecessor discovery: most recent queue/<id>-<stamp> of the same repo with an OPEN final PR (re-derived
# through gh); no open PR (running, interrupted, merged, closed) skips it; own id, other integration and names without
# a stamp are never candidates; a PR head that differs from the branch tip means no chaining.
# N1-827: repo identity is the passed (setup-verified) nwo; a changed remote does not change it; empty means none.
test_pred_find() {
    local tmp P1=queue/p1-20261104T000000Z P2=queue/p2-20261105T000000Z t1 t2 U=https://github.com/o/r/pull; tmp=$(mktemp -d)
    git init -q -b main "$tmp/origin"
    git -C "$tmp/origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m init
    git -C "$tmp/origin" branch "$P1"
    git -C "$tmp/origin" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m two
    git -C "$tmp/origin" branch "$P2"; git -C "$tmp/origin" branch queue/evil
    t1=$(git -C "$tmp/origin" rev-parse "$P1"); t2=$(git -C "$tmp/origin" rev-parse "$P2")
    git clone -q "$tmp/origin" "$tmp/repo" 2>/dev/null
    mk_bg "$tmp" sq "T-A:done"; echo o/r > "$tmp/fake/gh-repo"
    pred_queue "$tmp/h" p1 "$tmp/repo" "$P1"; pred_queue "$tmp/h" p2 "$tmp/repo" "$P2"; pred_queue "$tmp/h" p3 "$tmp/repo" queue/evil
    final_list "$tmp" queue/evil 7; printf 'OPEN\tmain\t%s\n' "$t2" > "$tmp/fake/gh-view.7"
    pf() { FAKE_DIR="$tmp/fake" PATH="$tmp/bin:$PATH" n1_queue_chain_pred_find "$tmp/repo" main "${1:-own-20261106T000000Z}" "$tmp/h/queue" "${NWO-o/r}"; }
    assert_eq "pred-find: no open final PR -> none" "" "$(pf)"
    final_list "$tmp" "$P1" 5; printf 'OPEN\tmain\t%s\n' "$t1" > "$tmp/fake/gh-view.5"
    assert_eq "pred-find: newer without PR skipped, older open wins" "$(printf 'p1-20261104T000000Z\t%s\t%s/5\t%s' "$P1" "$U" "$t1")" "$(pf)"
    assert_eq "pred-find: predecessor tip fetched" "$t1" "$(git -C "$tmp/repo" rev-parse "refs/remotes/origin/$P1")"
    final_list "$tmp" "$P2" 6; printf 'OPEN\tmain\t%s\n' "$t2" > "$tmp/fake/gh-view.6"
    assert_eq "pred-find: most recent stamp wins" "$(printf 'p2-20261105T000000Z\t%s\t%s/6\t%s' "$P2" "$U" "$t2")" "$(pf)"
    assert_eq "pred-find: own id excluded" "$(printf 'p1-20261104T000000Z\t%s\t%s/5\t%s' "$P1" "$U" "$t1")" "$(pf p2-20261105T000000Z)"
    printf 'OPEN\tmain\t%s\n' "$t1" > "$tmp/fake/gh-view.6"
    assert_eq "pred-find: PR head != branch tip -> no chaining" "" "$(pf)"
    sed -i 's/^integration: queue/integration: none/' "$tmp/h/queue/p2/queue.md"
    assert_eq "pred-find: integration none is no candidate" "$(printf 'p1-20261104T000000Z\t%s\t%s/5\t%s' "$P1" "$U" "$t1")" "$(pf)"
    # N1-827 SEC-1: the remote changed after setup recorded o/r; the recorded value is still the identity.
    echo x/y > "$tmp/fake/gh-repo"
    assert_eq "pred-find: remote changed after recording -> recorded nwo used" \
        "$(printf 'p1-20261104T000000Z\t%s\t%s/5\t%s' "$P1" "$U" "$t1")" "$(pf)"
    assert_eq "pred-find: PR outside the recorded repo -> none" "" "$(NWO=x/y pf)"
    assert_eq "pred-find: no recorded nwo -> none (fail closed)" "" "$(NWO= pf)"
    rm -rf "$tmp"
}



# --- N1-548: refuse a --tag equal to the ticketTagging service label ---
test_tag_is_service_label() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    local c="$tmp/config.json"
    echo '{"ticketTagging":{"enabled":true,"service":"My Service"}}' > "$c"
    assert_eq "svc-label: exact label collides" 0 "$(n1_tag_is_service_label my-service "$c"; echo $?)"
    assert_eq "svc-label: other case collides" 0 "$(n1_tag_is_service_label My-Service "$c"; echo $?)"
    assert_eq "svc-label: other tag passes" 1 "$(n1_tag_is_service_label n1-auto "$c"; echo $?)"
    echo '{"ticketTagging":{"enabled":false,"service":"My Service"}}' > "$c"
    assert_eq "svc-label: disabled passes" 1 "$(n1_tag_is_service_label my-service "$c"; echo $?)"
    echo '{"ticketTagging":{"enabled":true,"service":"!!!"}}' > "$c"
    assert_eq "svc-label: empty label passes" 1 "$(n1_tag_is_service_label '' "$c"; echo $?)"
    echo '{"ticketTagging":{"enabled":true}}' > "$c"
    assert_eq "svc-label: no service passes" 1 "$(n1_tag_is_service_label '' "$c"; echo $?)"
    local f="$REPO_ROOT/skills/n1-queue/steps/input.md" g n
    g=$(line_of "$f" 'n1_tag_is_service_label "$QUEUE_ID"'); n=$(line_of "$f" 'n1_queue_new_id "$QUEUE_ID"')
    assert_eq "svc-label: input.md guard precedes mkdir and n1_queue_new_id" yes \
        "$([ -n "$g" ] && [ -n "$n" ] && [ "$g" -lt "$n" ] && echo yes || echo no)"
}

# N1-760 AC1. Bug caught: worker_owed always said "worker stopped after its PR without CI/finish", so the session never
# learned that a review FAIL at the cap (no pin) or a conflicting PR was what blocked the finish.
test_owed_reason() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    mkdir -p "$tmp/h/memory/T-1" "$tmp/bin"
    printf '#!/usr/bin/env bash\necho "$*" >> "%s/gh-calls"\ncat "%s/mergeable" 2>/dev/null || exit 1\n' "$tmp" "$tmp" > "$tmp/bin/gh"; chmod +x "$tmp/bin/gh"
    _r() { PATH="$tmp/bin:$PATH" n1_queue_owed_reason "$tmp/h" T-1; }
    assert_eq "owed-reason: no overview, no review -> other" "worker stopped after its PR without CI/finish" "$(_r)"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://github.com/o/r/pull/7\n' > "$tmp/h/memory/T-1/overview.md"
    printf '### Verdict: FAIL\n' > "$tmp/h/memory/T-1/review.md"
    echo CONFLICTING > "$tmp/mergeable"
    assert_eq "owed-reason: review FAIL wins over a conflict" "review FAIL, no reviewed-head pin" "$(_r)"
    printf '### Verdict: PASS\n' > "$tmp/h/memory/T-1/review.md"
    assert_eq "owed-reason: PASS + CONFLICTING -> conflicts" "PR has merge conflicts" "$(_r)"
    echo MERGEABLE > "$tmp/mergeable"
    assert_eq "owed-reason: PASS + MERGEABLE -> other" "worker stopped after its PR without CI/finish" "$(_r)"
    rm -f "$tmp/mergeable"
    assert_eq "owed-reason: gh failure -> other, rc 0" "worker stopped after its PR without CI/finish|0" "$(_r)|$?"
    printf -- '---\nstep: pr\n---\n## Pending\npr_url: https://x/pr/1\n' > "$tmp/h/memory/T-1/overview.md"
    : > "$tmp/gh-calls"
    assert_eq "owed-reason: non-GitHub URL makes no gh call" "0" "$(_r >/dev/null; wc -l < "$tmp/gh-calls" | tr -d ' ')"
}

# N1-760 AC3. Bug caught: an owed row read plain "pr" and its held dependent showed no blocker, so --status hid why
# N1-723/N1-724 never started.
test_status_table_owed() {
    local tmp; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    mk_status_queue "$tmp"
    mkdir -p "$tmp/bin"
    printf '#!/usr/bin/env bash\ncase "$1" in agents) echo '"'"'{"agents":[]}'"'"' ;; esac\n' > "$tmp/bin/claude"; chmod +x "$tmp/bin/claude"
    sed -i "/^| 4 | T-4 /a | 5 | T-5 | E | /r | $tmp/h | sonnet | held | blocked_on T-1 |" "$tmp/q.md"
    echo 'review FAIL, no reviewed-head pin' > "$tmp/.owed-reason-T-1"
    local out; out=$(PATH="$tmp/bin:$PATH" n1_queue_status_table "$tmp/q.md" "$tmp/events.jsonl")
    assert_eq "status-owed: T-1 state|step|attach" "owed|review FAIL, no reviewed-head pin|/n1:n1-start T-1" \
        "$(awk -F'\t' '$1=="T-1"{print $2 "|" $3 "|" $7}' <<< "$out")"
    assert_eq "status-owed: held T-5 names its owed blocker" "held|waits on T-1 (owed)" \
        "$(awk -F'\t' '$1=="T-5"{print $2 "|" $3}' <<< "$out")"
    rm -f "$tmp/.owed-reason-T-1"
    sed -i 's/| held | blocked_on T-1 |/| skip | blocked by T-1 (not merged) |/' "$tmp/q.md"
    out=$(PATH="$tmp/bin:$PATH" n1_queue_status_table "$tmp/q.md" "$tmp/events.jsonl")
    assert_eq "status-owed: expired dependent keeps the blocker visible" "skip|blocked by T-1 (not merged)" \
        "$(awk -F'\t' '$1=="T-5"{print $2 "|" $3}' <<< "$out")"
    sed -i 's/| skip | blocked by T-1 (not merged) |/| held | blocked_on T-1 |/' "$tmp/q.md"
    out=$(PATH="$tmp/bin:$PATH" n1_queue_status_table "$tmp/q.md" "$tmp/events.jsonl")
    assert_eq "status-owed: no marker -> plain pr; held still names blocker" "pr|waits on T-1" \
        "$(awk -F'\t' '$1=="T-1"{print $2} $1=="T-5"{print $3}' <<< "$out" | paste -sd'|')"
}

# N1-768 AC2. Bug caught: gated expiry named a merged predecessor (Plan status pr, Runs Outcome merged) as the
# blocker (list-adec24ba: N1-712 #518 named instead of the open predecessor).
test_gated_expire_names_unreleased() {
    local d q; d=$(mktemp -d); q="$d/q.md"
    cat > "$q" <<'EOT'
---
step: run
---
## Plan
| # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
|---|--------|-------|------|---------|-------|--------|--------|
| 1 | T-1 | a | /r | /h | sonnet | pr | |
| 2 | T-3 | c | /r | /h | sonnet | pr | |
| 3 | T-5 | e | /r | /h | sonnet | escalated | obsolete |
| 4 | T-2 | b | /r | /h | sonnet | pending | |
| 5 | T-4 | d | /r | /h | sonnet | pending | |

## Schedule
| Ticket | After |
|--------|-------|
| T-2 | T-1, T-5, T-3 |
| T-4 | T-1, T-5 |

## Runs
| Ticket | Started | Exit | Outcome | PR | Session |
|--------|---------|------|---------|----|---------|
| T-1 | 2026-12-10T00:00:00Z | 0 | merged | https://x/pr/1 | s1 |
| T-3 | 2026-12-10T00:00:00Z | 0 | pr | https://x/pr/3 | s3 |
EOT
    n1_queue_gated_expire "$q"
    assert_eq "N1-768: merged and obsolete predecessors passed over, open one named" \
        "predecessor T-3 not released (not at PR or not merged)" "$(plan_cell "$q" 4 9)"
    assert_eq "N1-768: all-released row names no predecessor" \
        "predecessor not released (not at PR or not merged)" "$(plan_cell "$q" 5 9)"
    assert_eq "N1-768: merged T-1 named in no Reason" "0" "$(grep -c 'predecessor T-1 ' "$q" || true)"
    assert_eq "N1-768: both gated rows skipped" "skip skip" "$(plan_cell "$q" 4 8) $(plan_cell "$q" 5 8)"
    # CR-2: with merge off (the predecessor's home does not merge) an unmerged pr predecessor is released, so not named
    n1_queue_row_status "$q" 4 pending; n1_queue_gated_expire "$q" false
    assert_eq "N1-768: non-merging home: unmerged pr predecessor not named" \
        "predecessor not released (not at PR or not merged)" "$(plan_cell "$q" 4 9)"
    rm -rf "$d"
}

n1_only_filter
test_parse_service
test_find_repo
test_pick_model
test_queue_plan_state
test_child_status
test_child_status_deploy
test_held_helpers
test_held_user_merge
test_held_sweep_story_finish_skip
test_sync_default
test_story_branch_helpers
test_queue_branch_ensure
test_story_base
test_story_bg_settings
test_row_status
test_queue_retry
test_queue_retry_stopped
test_queue_retry_claim
test_add_gate
test_add_active_ids
test_add_stage
test_add_apply
test_add_stage_same_call_blocker
test_add_apply_same_call_blocker
test_add_apply_blocker_rejected
test_add_apply_cycle
test_add_apply_races_and_rm_failure
test_add_concurrent
test_rerun_release
test_rerun_release_pr_merged
test_queue_reconcile_force
test_gh_read_retries
test_story_repo_identity
test_story_pr_reconcile
test_queue_close
test_write_plan_cells
test_pending_rows
test_decisions_and_stale
test_desc_hash_chain
test_refined_intake_check
test_title_vague
test_overlap_order
test_desc_blockers
test_schedule_helpers
test_eligible_rows
test_schedule_cycle_and_merge_final
test_obsolete_release
test_no_pr_status
test_already_run
test_release_rows
test_release_cmd
test_bg_helpers
test_decision_counts
test_queue_digest
test_fmt_elapsed
test_status_table_pre_np197_fixture
test_status_table_claude_code
test_status_table_orca_answer_hint
test_status_table_running_step
test_step_end_keeps_escalated
test_status_table_no_pr
test_status_table_added
test_queue_answer
test_escalated_step_fallback
test_queue_event
test_escalation_text
test_status_reconcile_merged
test_status_reconcile_other_ticket_pr
test_child_merged_pr
test_pr_owned
test_status_reconcile_discovers_merged
test_status_reconcile_discover_story_dup
test_review_failed_rows
test_tag_is_service_label
test_n1_339_cleanup_helpers
test_pr_view
test_checks_class
test_sync_story
test_sync_queue_branch
test_done_cmd
test_final_pr_table
test_final_pr_waiting
test_final_body
test_final_cmd
test_final_gh_readers
test_pred_table
test_pred_find
test_owed_reason
test_status_table_owed
test_gated_expire_names_unreleased

echo "---"; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
