#!/usr/bin/env bash
# N1-476: lib/pr-step.sh runs the pr step's pre-PR gate, entry and outcome blocks; pr.md's fences call them.
# Also guards the hook text-scan: no step lib wraps a push, PR-create, merge or gh api command.
# Run: bash tests/test_pr_step_lib.sh
set -o pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export CLAUDE_PLUGIN_ROOT="$REPO_ROOT" N1_ROOT="$REPO_ROOT"
FAIL=0
ok() { echo "PASS: $1"; }
no() { echo "FAIL: $1"; FAIL=1; }
has() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (missing: $3)"; fi; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (expected=[$2] actual=[$3])"; fi; }

source "$REPO_ROOT/lib/config.sh"; source "$REPO_ROOT/lib/step.sh"; source "$REPO_ROOT/lib/validation.sh"
source "$REPO_ROOT/lib/pr-step.sh"

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
unset N1_RUN_ID
export N1_HOME="$T/home" ID="PR-1" N1_SESSION_ID=test-session
MEM="$N1_HOME/memory/$ID"; mkdir -p "$MEM/telemetry"; echo '{}' > "$N1_HOME/config.json"
G="$T/g"; git init -q -b feat/x "$G"; git -C "$G" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
cd "$G" || exit 1

# --- hook text-scan guard (hooks/enforce-agent-policy.py merge_deny sees only visible Bash text) ---
# Comment lines are skipped: lib headers name n1_step_begin/n1_step_end to say they are never called.
LIBS=("$REPO_ROOT"/lib/*-step.sh "$REPO_ROOT/lib/analysis.sh")
eq "guard: no step lib wraps push/PR-create/merge/gh api" "" "$(grep -nE 'gh pr (create|merge)|git push|gh api' "${LIBS[@]}" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#')"
eq "guard: no step lib calls n1_step_begin/n1_step_end" "" "$(grep -nE 'n1_step_(begin|end)' "${LIBS[@]}" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#')"

# --- n1_pr_gate ---
printf -- '---\n---\n' > "$MEM/overview.md"
n1_review_artifacts_ok() { echo R1; return 0; }
eq "gate: artifacts ok -> rc 0" "PRE_PR_GATE=0 R1 PRE_PR_REVIEW_CYCLE=0/3" "$(n1_pr_gate)"
n1_review_artifacts_ok() { echo R1; return 1; }
echo stale > "$MEM/fix.diff"
eq "gate: no review -> rc 1" "PRE_PR_GATE=1 R1 PRE_PR_REVIEW_CYCLE=0/3" "$(n1_pr_gate)"
eq "gate: rc 1 bumps pre_pr_review_cycle" "1" "$(n1_read_frontmatter "$MEM/overview.md" pre_pr_review_cycle)"
eq "gate: rc 1 empties fix.diff (full-scope review)" "0" "$(wc -c < "$MEM/fix.diff" | tr -d ' ')"
printf '### Verdict: FAIL\n' > "$MEM/review.md"
eq "gate: non-PASS verdict -> rc 2" "PRE_PR_GATE=2 R1 PRE_PR_REVIEW_CYCLE=1/3" "$(n1_pr_gate)"
rm -f "$MEM/review.md"
# N1-573: the gate marks full scope (rc 1, rc 3 without a reviewed head), clears the dispute-only marker, never touches review_fix_cycle
yn() { [ -e "$1" ] && echo yes || echo no; }
printf -- '---\nreview_fix_cycle: 1\n---\n' > "$MEM/overview.md"
echo stale > "$MEM/fix.diff"; echo stale.txt > "$MEM/fix-changed-files"; : > "$MEM/fix-no-commit"
n1_pr_gate >/dev/null
eq "gate: rc 1 writes review-full-scope" "yes" "$(yn "$MEM/review-full-scope")"
eq "gate: rc 1 removes fix-no-commit" "no" "$(yn "$MEM/fix-no-commit")"
eq "gate: rc 1 removes stale fix-changed-files" "no" "$(yn "$MEM/fix-changed-files")"
eq "gate: rc 1 after a fix cycle empties fix.diff" "0" "$(wc -c < "$MEM/fix.diff" | tr -d ' ')"
eq "gate: rc 1 leaves review_fix_cycle unchanged" "1" "$(n1_read_frontmatter "$MEM/overview.md" review_fix_cycle)"
n1_review_artifacts_ok() { echo R1; return 3; }
n1_review_reviewed_head() { :; }
rm -f "$MEM/review-full-scope"; : > "$MEM/fix-no-commit"
eq "gate: rc 3 prints rc 3" "PRE_PR_GATE=3" "$(n1_pr_gate | cut -d' ' -f1)"
eq "gate: rc 3 with an unknown head writes review-full-scope" "yes" "$(yn "$MEM/review-full-scope")"
eq "gate: rc 3 with an unknown head removes fix-no-commit" "no" "$(yn "$MEM/fix-no-commit")"
REV=$(git rev-parse HEAD); echo x > "$G/f.txt"; git add f.txt; git -c user.email=t@t -c user.name=t commit -q -m f
n1_review_reviewed_head() { echo "$REV"; }
: > "$MEM/fix-no-commit"
n1_pr_gate >/dev/null
eq "gate: rc 3 with a known head removes review-full-scope" "no" "$(yn "$MEM/review-full-scope")"
eq "gate: rc 3 with a known head removes fix-no-commit" "no" "$(yn "$MEM/fix-no-commit")"
has "gate: rc 3 with a known head writes fix.diff since that head" "$(cat "$MEM/fix.diff")" "+x"
eq "gate: rc 3 with a known head writes fix-changed-files" "f.txt" "$(cat "$MEM/fix-changed-files")"
eq "gate: rc 3 leaves review_fix_cycle unchanged" "1" "$(n1_read_frontmatter "$MEM/overview.md" review_fix_cycle)"
n1_review_artifacts_ok() { echo R1; return 1; }
rm -f "$MEM/fix.diff" "$MEM/fix-changed-files" "$MEM/review-full-scope"

# --- n1_pr_entry ---
: > "$MEM/pr-result.md"; : > "$MEM/pr-report.md"
OUT=$(n1_pr_entry 2>&1)
has "entry: prints FIX_AUDIT" "$OUT" "FIX_AUDIT="
has "entry: clean tree routes to the worker" "$OUT" "route:worker"
has "entry: model line names the memory dir" "$OUT" "memory:$MEM n1_root:$N1_ROOT worktree:$G"
eq "entry: stale pr-result/pr-report removed" "no" "$([ -e "$MEM/pr-result.md" ] || [ -e "$MEM/pr-report.md" ] && echo yes || echo no)"
echo x > "$G/dirty"; has "entry: dirty tree routes inline" "$(n1_pr_entry 2>&1)" "route:inline"; rm -f "$G/dirty"

# --- n1_pr_outcome ---
OUT=$(n1_pr_outcome 2>&1); RC=$?
eq "outcome: missing implementation.md -> rc 1" "1" "$RC"
has "outcome: missing implementation.md message" "$OUT" "ERROR: implementation.md missing — cannot create PR"
printf '# impl\n' > "$MEM/implementation.md"
eq "outcome: implementation.md present -> rc 0" "0" "$(n1_pr_outcome >/dev/null 2>&1; echo $?)"

# --- n1_pr_mode / prMode line / gate skip (N1-567) ---
cfg() { echo "$1" > "$N1_HOME/config.json"; }
cfg '{"git":{"prMode":"ready"}}'; eq "prMode: git.prMode ready" "ready" "$(n1_pr_mode)"
cfg '{}'; eq "prMode: absent -> draft" "draft" "$(n1_pr_mode)"
cfg '{"git":{"draftPR":true}}'; eq "prMode: draftPR true -> draft" "draft" "$(n1_pr_mode)"
cfg '{"git":{"draftPR":false}}'; eq "prMode: draftPR false -> ready" "ready" "$(n1_pr_mode)"
cfg '{"git":{"prMode":"skip"}}'; eq "prMode: skip passthrough" "skip" "$(n1_pr_mode)"
cfg '{"git":{"prMode":"draft","draftPR":false}}'; eq "prMode: prMode wins over draftPR" "draft" "$(n1_pr_mode)"
cfg '{"git":{"prMode":"ready"}}'; OUT=$(n1_pr_entry 2>&1)
has "entry: prints prMode line" $'\n'"$OUT"$'\n' $'\nprMode=ready\n'
[[ "$OUT" == *prMode=*route:* ]] && ok "entry: prMode before route" || no "entry: prMode before route"
cfg '{"git":{"prMode":"skip"}}'; eq "gate: skip returns early" "PRE_PR_GATE=0" "$(n1_pr_gate 2>&1)"
cfg '{}'
has "wiring: pr.md points at the printed prMode= line" "$(cat "$REPO_ROOT/skills/n1-start/steps/pr.md")" 'the `prMode=` line printed by `n1_pr_entry`'

# --- n1_pr_rebump (N1-566) ---
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
R="$T/r"; git init -q -b main "$R"; mkdir -p "$R/.claude-plugin" "$R/scripts"; cp "$REPO_ROOT/scripts/bump-version.sh" "$R/scripts/"
echo '{"version":"1.2.3"}' > "$R/.claude-plugin/plugin.json"; echo '{"plugins":[{"version":"1.2.3"}]}' > "$R/.claude-plugin/marketplace.json"
rgit() { git -C "$R" -c user.email=t@t -c user.name=t "$@"; }
rgit add -A; rgit commit -q -m base; rgit update-ref refs/remotes/origin/main HEAD
rgit checkout -q -b feat
cd "$R" || exit 1
# main equals branch (bump dropped): re-bump to main patch+1
BEFORE=$(git rev-parse HEAD)
eq "rebump: equal version -> REBUMPED" "REBUMPED 1.2.3 1.2.4" "$(n1_pr_rebump main)"
eq "rebump: both manifests bumped" "1.2.4 1.2.4" "$(jq -r .version .claude-plugin/plugin.json) $(jq -r '.plugins[0].version' .claude-plugin/marketplace.json)"
eq "rebump: commit on top, subject names the ID" "chore: bump version to 1.2.4 (PR-1)" "$(git log -1 --format=%s)"
[ "$(git rev-parse HEAD~1)" = "$BEFORE" ] && ok "rebump: one new commit" || no "rebump: one new commit"
# branch already above main: no-op
HEADB=$(git rev-parse HEAD)
eq "rebump: branch above main -> silent" "" "$(n1_pr_rebump main)"
eq "rebump: branch above main -> no commit" "$HEADB" "$(git rev-parse HEAD)"
# two-digit patch part (lexical sort would get both wrong)
setv() { jq --arg v "$1" '.version=$v' .claude-plugin/plugin.json > p.tmp && mv p.tmp .claude-plugin/plugin.json; git commit -qam "v$1"; }
setv 1.2.9; git update-ref refs/remotes/origin/main HEAD; setv 1.2.10
eq "rebump: branch 1.2.10 above main 1.2.9 -> silent" "" "$(n1_pr_rebump main)"
setv 1.2.10; git update-ref refs/remotes/origin/main HEAD; setv 1.2.3
eq "rebump: branch 1.2.3 below main 1.2.10 -> 1.2.11" "REBUMPED 1.2.3 1.2.11" "$(n1_pr_rebump main)"
# no bump script: no-op
rm -rf scripts; git update-ref refs/remotes/origin/main "$BEFORE"; jq '.version="1.2.3"' .claude-plugin/plugin.json > p.tmp && mv p.tmp .claude-plugin/plugin.json
eq "rebump: no bump script -> silent no-op" "0:" "$(n1_pr_rebump main; echo "$?:")"
git checkout -q -- .
# failed commit restores the manifests (CR-1): re-run bumps again
mkdir -p scripts; cp "$REPO_ROOT/scripts/bump-version.sh" scripts/; git update-ref refs/remotes/origin/main HEAD
printf '#!/bin/sh\nexit 1\n' > .git/hooks/pre-commit; chmod +x .git/hooks/pre-commit
eq "rebump: commit failure -> REBUMP_FAILED rc 1" "REBUMP_FAILED commit:1" "$(n1_pr_rebump main 2>&1 | tr -d "\n"; echo ":${PIPESTATUS[0]}")"
eq "rebump: commit failure leaves manifests clean" "" "$(git status --porcelain --untracked-files=no)"
rm .git/hooks/pre-commit
eq "rebump: re-run after failure bumps" "REBUMPED 1.2.11 1.2.12" "$(n1_pr_rebump main)"
# --- n1_pr_rebump_record (N1-663): a failed head record is retried from the saved pre-bump head ---
git reset -q --hard HEAD~1; H0=$(git rev-parse HEAD); RF="$MEM/rebump-from-sha"; LOG="$T/rec.log"; : > "$LOG"; : > "$T/rec-fail"
n1_head_record() { echo "record $1" >> "$LOG"; [ -e "$T/rec-fail" ] && { echo "HEAD_RECORD_FAILED emit"; return 1; }; return 0; }
n1_review_reanchor() { echo "reanchor $1" >> "$LOG"; }
OUT=$(n1_pr_rebump_record main); RC=$?
has "rebump_record: failing record prints REBUMPED" "$OUT" "REBUMPED 1.2.11 1.2.12"
has "rebump_record: failing record prints HEAD_RECORD_FAILED" "$OUT" "HEAD_RECORD_FAILED emit"
eq "rebump_record: failing record -> rc 1" "1" "$RC"
H1=$(git rev-parse HEAD)
eq "rebump_record: marker holds the pre-bump head and the bump commit" "$H0 $H1" "$(cat "$RF" 2>/dev/null)"
eq "rebump_record: reanchor not called on failure" "record $H0" "$(cat "$LOG")"
# SEC-1: a commit made after the bump must not be spanned by the retried record
: > "$LOG"; git commit -q --allow-empty -m later
OUT=$(n1_pr_rebump_record main); RC=$?
has "rebump_record: HEAD moved past the bump -> stale-marker" "$OUT" "HEAD_RECORD_FAILED stale-marker"
eq "rebump_record: HEAD moved -> rc 1, marker deleted, no record" "1:no:" "$RC:$(yn "$RF"):$(cat "$LOG")"
git reset -q --hard "$H1"; echo "$H0 $H1" > "$RF"
# CX-1/CR-1: marker cannot be saved (empty ID) -> failure prints the pre-bump head
ID_SAVE=$ID; ID=""; git reset -q --hard "$H0"; : > "$LOG"
OUT=$(n1_pr_rebump_record main); RC=$?
has "rebump_record: unsaved marker prints from=<pre-bump head>" "$OUT" "HEAD_RECORD_FAILED marker-unsaved from=$H0"
eq "rebump_record: unsaved marker -> rc 1" "1" "$RC"
ID=$ID_SAVE; git reset -q --hard "$H1"; : > "$LOG"; rm -f "$T/rec-fail"
OUT=$(n1_pr_rebump_record main); RC=$?
eq "rebump_record: re-run rc 0" "0" "$RC"
eq "rebump_record: re-run records the pre-bump head, then reanchors" "record $H0|reanchor $H0" "$(paste -sd'|' "$LOG")"
eq "rebump_record: re-run makes no second bump" "$H1" "$(git rev-parse HEAD)"
eq "rebump_record: marker removed after success" "no" "$(yn "$RF")"
: > "$LOG"
eq "rebump_record: third run is silent" "" "$(n1_pr_rebump_record main)"
eq "rebump_record: third run records nothing" "" "$(cat "$LOG")"
echo "$H0 $H1" > "$RF"; git commit -q --allow-empty -m moved
n1_pr_rebump_record main >/dev/null
git reset -q --hard "$H1"; echo "$H1" > "$RF"
n1_pr_rebump_record main >/dev/null
eq "rebump_record: marker equal to HEAD is stale (deleted, no record)" "no:" "$(yn "$RF"):$(cat "$LOG")"
echo "$(git rev-parse HEAD~1)x $H1" > "$RF"
n1_pr_rebump_record main >/dev/null
eq "rebump_record: garbage marker is deleted, no record" "no:" "$(yn "$RF"):$(cat "$LOG")"
git commit -q --allow-empty -m side; echo "$(git rev-parse HEAD) $H1" > "$RF"; git reset -q --hard HEAD~1
n1_pr_rebump_record main >/dev/null
eq "rebump_record: non-ancestor marker is deleted, no record" "no:" "$(yn "$RF"):$(cat "$LOG")"
git reset -q --hard "$H0"; printf '#!/bin/sh\nexit 1\n' > .git/hooks/pre-commit; chmod +x .git/hooks/pre-commit
OUT=$(n1_pr_rebump_record main); RC=$?
has "rebump_record: REBUMP_FAILED is printed" "$OUT" "REBUMP_FAILED commit"
eq "rebump_record: REBUMP_FAILED -> rc 1, no marker, no record" "1:no:" "$RC:$(yn "$RF"):$(cat "$LOG")"
rm .git/hooks/pre-commit
unset -f n1_head_record n1_review_reanchor; source "$REPO_ROOT/lib/step.sh"
# TQ-1: real n1_head_record accepts the saved marker: unbound first run fails, bound re-run emits from=<pre-bump head>
n1_review_reanchor() { :; }
git reset -q --hard "$H0"; rm -f "$RF"; RUN=rb-run; EV="$MEM/telemetry/raw/steps/$RUN.jsonl"; mkdir -p "${EV%/*}" "$MEM/telemetry/locks"; : > "$MEM/telemetry/locks/$RUN.json"
printf '{"ticketId":"%s","runId":"","worktreePath":null,"branch":"tb"}\n' "$ID" > "$N1_HOME/active-run.json"
OUT=$(unset N1_RUN_ID; n1_pr_rebump_record main); RC=$?
has "rebump_record real head_record: unbound run fails visibly" "$OUT" "HEAD_RECORD_FAILED unbound"
eq "rebump_record real head_record: unbound -> rc 1, marker kept" "1:yes" "$RC:$(yn "$RF")"
OUT=$(N1_RUN_ID=$RUN n1_pr_rebump_record main); RC=$?
eq "rebump_record real head_record: bound re-run rc 0, marker removed" "0:no" "$RC:$(yn "$RF")"
eq "rebump_record real head_record: head event from=<pre-bump head>" "$H0 $H1" "$(tail -1 "$EV" | jq -r '"\(.metadata.from) \(.metadata.head)"')"
rm -f "$N1_HOME/active-run.json"; unset -f n1_review_reanchor
cd "$G" || exit 1
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL

# n1-pr step 02 re-bumps before the first push (CR-2)
P2="$(cat "$REPO_ROOT/skills/n1-pr/steps/02-push-create.md")"
has "wiring: n1-pr step 02 calls n1_pr_rebump" "$P2" 'n1_pr_rebump'
has "wiring: n1-pr step 02 calls n1_pr_rebump_record" "$P2" 'n1_pr_rebump_record "$DEFAULT_BRANCH"'
[[ "$P2" != *'REBUMPED*) n1_head_record'* ]] && ok "wiring: no inline REBUMPED head-record arm" || no "wiring: no inline REBUMPED head-record arm"
RB=${P2%%n1_pr_rebump*}; PU=${P2%%git push --force-with-lease*}
[ "${#RB}" -lt "${#PU}" ] && ok "wiring: rebump precedes the force push" || no "wiring: rebump precedes the force push"

# --- step wiring ---
STEP="$REPO_ROOT/skills/n1-start/steps/pr.md"
fence() { awk -v n="$2" '/^```bash$/{c++; if (c==n) {f=1; next}} /^```$/{f=0} f' "$1" | sed '/^source /d'; }
rawfence() { awk -v n="$2" '/^```bash$/{c++; if (c==n) {f=1; next}} /^```$/{f=0} f' "$1"; }
for N in 1 2 4; do has "wiring: pr fence $N sources the lib" "$(rawfence "$STEP" $N)" 'source "$N1_ROOT/lib/pr-step.sh"'; done
eq "wiring: pr.md has 4 bash fences" "4" "$(grep -c '^```bash$' "$STEP")"
eq "wiring: fence 1 is the gate call" "n1_pr_gate" "$(fence "$STEP" 1)"
has "wiring: fence 2 begins the step" "$(fence "$STEP" 2)" $'n1_step_begin "pr" 12\nn1_pr_entry'
has "wiring: fence 3 post-condition stays inline" "$(fence "$STEP" 3)" 'MISSING=$(n1_review_check_run)'
has "wiring: fence 4 maps a failed outcome to a failed step" "$(fence "$STEP" 4)" 'n1_pr_outcome || { n1_step_end "pr" 12 failed; exit 1; }'
STEPS_END=""; n1_step_begin() { :; }; n1_step_end() { STEPS_END="$3"; echo "END=$3"; }
rm -f "$MEM/implementation.md"
OUT=$( eval "$(fence "$STEP" 4)" 2>&1 )
has "wiring: outcome fence ends failed without implementation.md" "$OUT" "END=failed"

exit $FAIL
