#!/usr/bin/env bash
# lib/pr-step.sh (N1-476): deterministic bodies of skills/n1-start/steps/pr.md gate, entry and outcome blocks.
# Requires lib/preamble.sh first. Needs $N1_HOME and $ID. Never calls n1_step_begin/n1_step_end (pr.md keeps them; the
# pr-worker denies them). Holds no remote-write commands (branch push, PR create, merge, tracker API calls): the hook text-scan must see those in skill text.
# (Do not spell those commands out in this comment: tests/test_pr_step_lib.sh greps lib/*-step.sh for them.)
_n1_pr_step_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$_n1_pr_step_dir/fingerprints.sh"

n1_pr_mode() {
    # Usage: n1_pr_mode — prints git.prMode if present (incl. skip); else ready when git.draftPR is false; else draft.
    local P; P=$(n1_config_val '.git.prMode')
    [ -n "$P" ] || { [ "$(n1_config_val '.git.draftPR')" = false ] && P=ready || P=draft; }
    echo "$P"
}

n1_pr_gate() {
    # Usage: n1_pr_gate — pre-PR review gate (N1-439). Prints PRE_PR_GATE=<rc> <id> PRE_PR_REVIEW_CYCLE=<n>/3; on rc 1 or 3
    # bumps pre_pr_review_cycle and removes fix.md's `fix-no-commit` marker. rc 3 with a known reviewed head writes
    # fix.diff/fix-changed-files since that head (incremental); otherwise (rc 1, unknown head) it writes the `review-full-scope`
    # marker, empties fix.diff and removes fix-changed-files so the next review runs at full scope (N1-573). Never writes review_fix_cycle.
    local MEM="$N1_HOME/memory/$ID" GATE_ID GATE_RC PRE_PR V REVIEWED
    [ "$(n1_pr_mode)" = skip ] && { echo "PRE_PR_GATE=0"; return 0; }
    GATE_ID=$(n1_review_artifacts_ok "$N1_HOME" "$(git rev-parse HEAD)"); GATE_RC=$?
    PRE_PR=$(n1_read_frontmatter "$MEM/overview.md" "pre_pr_review_cycle"); [[ "$PRE_PR" =~ ^[0-9]+$ ]] || PRE_PR=0
    V=$(grep -m1 '^### Verdict:' "$MEM/review.md" 2>/dev/null); [ -n "$V" ] && [ "$V" != '### Verdict: PASS' ] && GATE_RC=2
    if [ "$GATE_RC" = 1 ] || [ "$GATE_RC" = 3 ]; then
        n1_increment_counter "$MEM/overview.md" "pre_pr_review_cycle" >/dev/null
        rm -f "$MEM/fix-no-commit"
        REVIEWED=""; [ "$GATE_RC" = 3 ] && REVIEWED=$(n1_review_reviewed_head "$N1_HOME")
        if [ -n "$REVIEWED" ] && git diff "$REVIEWED" HEAD > "$MEM/fix.diff" && git diff --name-only "$REVIEWED" HEAD > "$MEM/fix-changed-files"; then
            rm -f "$MEM/review-full-scope"
        else
            : > "$MEM/review-full-scope"; : > "$MEM/fix.diff"; rm -f "$MEM/fix-changed-files"
        fi
    fi
    echo "PRE_PR_GATE=$GATE_RC $GATE_ID PRE_PR_REVIEW_CYCLE=$PRE_PR/3"
}

n1_pr_entry() {
    # Usage: n1_pr_entry — prints FIX_AUDIT=, prMode=, route:worker (clean tree) or route:inline, and the pr-worker model line;
    # removes stale pr-result.md and pr-report.md.
    local FIX_AUDIT PM
    FIX_AUDIT=$(n1_review_fix_audit "$N1_HOME/memory/$ID/overview.md") || true; echo "FIX_AUDIT=$FIX_AUDIT"
    echo "prMode=$(n1_pr_mode)"
    rm -f "$N1_HOME/memory/$ID/pr-result.md" "$N1_HOME/memory/$ID/pr-report.md"; [ -z "$(git status --porcelain)" ] && echo route:worker || echo route:inline
    IFS=$'\t' read -r PM _ < <(n1_resolve_agent pr-worker); echo "model:$PM memory:$N1_HOME/memory/$ID n1_root:$N1_ROOT worktree:$(git rev-parse --show-toplevel)"
}

n1_pr_rebump() {
    # Usage: n1_pr_rebump <default-branch> — after a rebase (N1-566): when the branch plugin version is <= origin/<branch>'s
    # (the rebase dropped the bump), re-bump to main patch+1 and commit both manifests. No-op without the convention.
    # Prints REBUMPED <old> <new>, or REBUMP_FAILED <reason> with rc 1. Needs $ID for the commit message; never pushes.
    local B="$1" M=.claude-plugin/plugin.json OLD MAIN NEW
    [ -f scripts/bump-version.sh ] && [ -f "$M" ] || return 0
    MAIN=$(git show "origin/$B:$M" 2>/dev/null | jq -r '.version // empty' 2>/dev/null) || return 0
    OLD=$(jq -r '.version // empty' "$M" 2>/dev/null)
    [[ "$MAIN" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ "$OLD" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
    [ "$(printf '%s\n%s\n' "$OLD" "$MAIN" | sort -V | tail -n1)" = "$MAIN" ] || return 0
    NEW="${MAIN%.*}.$(( ${MAIN##*.} + 1 ))"
    local R="git reset -q; git checkout -q -- .claude-plugin/plugin.json .claude-plugin/marketplace.json"  # failure restores the manifests so a re-run re-bumps
    bash scripts/bump-version.sh "$NEW" >/dev/null 2>&1 || { eval "$R" 2>/dev/null; echo "REBUMP_FAILED bump-version"; return 1; }
    git add .claude-plugin/plugin.json .claude-plugin/marketplace.json \
        && git commit -q -m "chore: bump version to $NEW (${ID:-unknown})" || { eval "$R" 2>/dev/null; echo "REBUMP_FAILED commit"; return 1; }
    echo "REBUMPED $OLD $NEW"
}

n1_pr_rebump_record() {
    # Usage: n1_pr_rebump_record <default-branch> — n1_pr_rebump plus the head record/re-anchor (N1-663). The pre-bump head is kept in
    # memory/$ID/rebump-from-sha until the record succeeds, so a re-run after HEAD_RECORD_FAILED retries it from that head.
    # Prints n1_pr_rebump output and any HEAD_RECORD_FAILED marker; rc 1 on REBUMP_FAILED or a failed record.
    local F="$N1_HOME/memory/${ID:-}/rebump-from-sha" FROM="" BUMP="" SAVED=0 OUT RC
    if [ -f "$F" ]; then
        read -r FROM BUMP < "$F" 2>/dev/null
        # marker is "<pre-bump head> <bump commit>" (SHA-format, N1-663); usable only while HEAD is still that bump commit on top of that head
        if ! [[ "$FROM" =~ ^[0-9a-f]{40}$ && "$BUMP" =~ ^[0-9a-f]{40}$ ]] || [ "$BUMP" != "$(git rev-parse HEAD)" ] \
            || [ "$(git rev-parse -q --verify "$BUMP^" 2>/dev/null)" != "$FROM" ]; then
            rm -f "$F"; echo "HEAD_RECORD_FAILED stale-marker (HEAD moved since the re-bump; re-run the step-01 pre-PR gate)"; return 1
        fi
    fi
    if [ -z "$FROM" ]; then
        FROM=$(git rev-parse HEAD)
        OUT=$(n1_pr_rebump "$1"); RC=$?
        [ -n "$OUT" ] && echo "$OUT"
        [ "$RC" = 0 ] || return "$RC"
        case "$OUT" in REBUMPED*) ;; *) return 0;; esac
        [ -n "${ID:-}" ] && [ -d "${F%/*}" ] && echo "$FROM $(git rev-parse HEAD)" > "$F" && SAVED=1
    else SAVED=1; fi
    if n1_head_record "$FROM" && n1_review_reanchor "$FROM"; then rm -f "$F"; return 0; fi
    # marker could not be saved: print the pre-bump head so the record can be retried by hand with n1_head_record
    [ "$SAVED" = 1 ] || echo "HEAD_RECORD_FAILED marker-unsaved from=$FROM"
    return 1
}

n1_pr_outcome() {
    # Usage: n1_pr_outcome — emits the run outcome record (n1_emit_outcome); rc 1 with an error when implementation.md is missing.
    local QA_FIX REVIEW_FIX QA_FIRST REVIEW_FIRST FIX_TOTAL FP_FILE C0 HARD_FIRST="" BLOCKING_C1 BC_VERDICT DISCARDED
    n1_verify_dependencies "$N1_HOME/memory/$ID" implementation.md || { echo "ERROR: implementation.md missing — cannot create PR" >&2; return 1; }
    QA_FIX=$(n1_read_frontmatter "$N1_HOME/memory/$ID/overview.md" "qa_fix_cycle")
    REVIEW_FIX=$(n1_read_frontmatter "$N1_HOME/memory/$ID/overview.md" "review_fix_cycle")
    QA_FIRST=$( [ "${QA_FIX:-0}" = "0" ] && echo "true" || echo "false" )
    REVIEW_FIRST=$( [ "${REVIEW_FIX:-0}" = "0" ] && echo "true" || echo "false" )
    FIX_TOTAL=$(( ${QA_FIX:-0} + ${REVIEW_FIX:-0} ))
    FP_FILE="$N1_HOME/memory/$ID/fingerprints.jsonl"
    C0=$(n1_read_frontmatter "$N1_HOME/memory/$ID/overview.md" "review_c0_blocking")
    if [[ $C0 =~ ^[0-9]+$ ]]; then BLOCKING_C1=$C0; HARD_FIRST=$([ "$C0" = 0 ] && echo true || echo false); else BLOCKING_C1=$(n1_fingerprint_blocking_count_for_cycle "$FP_FILE" 0 2>/dev/null || echo 0); fi
    BC_VERDICT=$(n1_read_frontmatter "$N1_HOME/memory/$ID/overview.md" "break_check_verdict"); BC_VERDICT=${BC_VERDICT:-skipped}
    DISCARDED=$(n1_read_frontmatter "$N1_HOME/memory/$ID/overview.md" "review_discarded_count"); DISCARDED=${DISCARDED:-0}
    n1_emit_outcome "${N1_RUN_ID:-}" "${N1_VERSION:-}" "$ID" "${N1_HOME}/memory/$ID/telemetry" \
        "review_pass_first_try=$REVIEW_FIRST" \
        "review_pass_first_try_hard=$HARD_FIRST" \
        "qa_pass_first_try=$QA_FIRST" \
        "fix_cycles_count=$FIX_TOTAL" \
        "review_blocking_count=$BLOCKING_C1" \
        "review_fix_cycles=${REVIEW_FIX:-0}" \
        "qa_fix_cycles=${QA_FIX:-0}" \
        "break_check_verdict=$BC_VERDICT" \
        "review_discarded_count=$DISCARDED" \
        "review_unresolved_at_pr=$(grep -qs '^## For Human Review' "$N1_HOME/memory/$ID/review.md" && echo true || echo false)"
    return 0
}
