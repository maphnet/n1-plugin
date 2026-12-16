#!/usr/bin/env bash
# N1-517: Step 7 Codex pass (background start, collect, index, receipt coverage), Step 8 scope gate,
# n1-pr skip wiring, n1-implement run mode n1-start, telemetry implementation tag.
# Run: bash tests/test_review_codex_step7.sh
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export CLAUDE_PLUGIN_ROOT="$REPO_ROOT" N1_ROOT="$REPO_ROOT"
FAIL=0
ok() { echo "PASS: $1"; }
no() { echo "FAIL: $1"; FAIL=1; }
has() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (missing: $3)"; fi; }
lacks() { if [[ "$2" == *"$3"* ]]; then no "$1 (unexpected: $3)"; else ok "$1"; fi; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (expected=[$2] actual=[$3])"; fi; }
line_of() { grep -nF -- "$1" "$2" | head -n 1 | cut -d: -f1; }   # first line number of a fixed string, empty if absent

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
unset N1_STORY_ID N1_STORY_BRANCH N1_QUEUE_RUN_ID N1_RUN_ID N1_REVIEW_BRANCH N1_REVIEW_DIR BREAK_CHECK_TQ
export N1_HOME="$T/home" N1_STATE_DIR="$T/state" N1_SESSION_ID=cx-test ID="CX-1"
MEM="$N1_HOME/memory/$ID"; mkdir -p "$MEM" "$T/bin"; printf '{}\n' > "$N1_HOME/config.json"
source "$REPO_ROOT/lib/config.sh"; source "$REPO_ROOT/lib/step.sh"; source "$REPO_ROOT/lib/validation.sh"
source "$REPO_ROOT/lib/codex-review.sh"
gc() { git -c user.name=t -c user.email=t@t -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -q "$@"; }
REPO="$T/repo"; git init -q -b user/CX-1 "$REPO"; cd "$REPO" || exit 1
gc --allow-empty -m base; BASE_SHA=$(git rev-parse HEAD); git update-ref refs/remotes/origin/main "$BASE_SHA"
echo a > a.txt; git add a.txt; gc -m change
BR=$(git branch --show-current)

# --- n1_review_codex_covered (lib/codex-review.sh) ---
if n1_review_codex_covered; then no "covered: false without marker"; else ok "covered: false without marker"; fi
git rev-parse HEAD > "$MEM/codex-step7"
if n1_review_codex_covered; then no "covered: false without a receipt"; else ok "covered: false without a receipt"; fi
n1_review_record "$BR" ran "" true none
if n1_review_codex_covered; then ok "covered: marker + ran receipt"; else no "covered: marker + ran receipt"; fi
printf '%040d\n' 0 | tr 0 a > "$MEM/codex-step7"
if n1_review_codex_covered; then no "covered: false when marker head is not an ancestor"; else ok "covered: false when marker head is not an ancestor"; fi
git rev-parse HEAD > "$MEM/codex-step7"
( ID=""; if n1_review_codex_covered; then echo bad; fi ) | grep -q bad && no "covered: false with empty ID" || ok "covered: false with empty ID"
n1_review_record "$BR" skipped no-auth true none
if n1_review_codex_covered; then no "covered: false for a skipped receipt"; else ok "covered: false for a skipped receipt"; fi
n1_review_record "$BR" failed codex-exit-1 true none
if n1_review_codex_covered; then no "covered: false for a failed receipt"; else ok "covered: false for a failed receipt"; fi
n1_review_record "$BR" ran "" true none
echo b > b0.txt; git add b0.txt; gc -m later
if n1_review_codex_covered; then no "covered: false when later commits are not the reviewed head"; else ok "covered: false when later commits are not the reviewed head"; fi
git reset -q --hard HEAD~1
rm -f "$MEM/codex-step7"; rm -rf "$N1_STATE_DIR/review-receipts"

# --- Step 7 start / collect / index (lib/review-step.sh) ---
source "$REPO_ROOT/lib/review-step.sh"
cat > "$T/bin/codex" <<'SH'
#!/usr/bin/env bash
[ "$1" = login ] && exit 0
[ "${REVIEW_MODE:-ok}" != fail ] || exit 1
while [ "$#" -gt 0 ]; do
  if [ "$1" = -o ]; then printf '%s\n' "${CODEX_OUT:-No findings.}" > "$2"; break; fi
  shift
done
SH
chmod +x "$T/bin/codex"; export PATH="$T/bin:$PATH" N1_CODEX_COLLECT_WAIT=20 N1_CODEX_AUTH_TIMEOUT=5
rm -f "$MEM/overview.md"
OUT=$(n1_review_codex_start origin/main)
eq "start: cycle 0 starts codex on the merge-base" "codex:started base=$BASE_SHA" "$OUT"
OUT=$(n1_review_codex_collect)
has "collect: prints base" "$OUT" "codex:base=$BASE_SHA"
has "collect: one-line No findings. -> findings:none" "$OUT" "codex:ran findings:none"
eq "collect: marker holds HEAD" "$(git rev-parse HEAD)" "$(cat "$MEM/codex-step7" 2>/dev/null)"
if n1_review_codex_covered; then ok "collect: ran run covers the branch"; else no "collect: ran run covers the branch"; fi
eq "start: skip when already covered" "codex:skip reason=covered" "$(n1_review_codex_start origin/main)"

rm -f "$MEM/codex-step7"; export CODEX_OUT=$'**High** - x\n[P2] y'
n1_review_codex_start origin/main >/dev/null; OUT=$(n1_review_codex_collect)
has "collect: findings -> fenced findings file" "$OUT" "codex:ran findings:file=$N1_HOME/scratch/codex-findings-"
[ -f "$MEM/codex-step7.pending" ] && [ ! -f "$MEM/codex-step7" ] && ok "collect: findings run writes only a pending marker" || no "collect: findings run writes only a pending marker"
n1_review_codex_commit
[ -f "$MEM/codex-step7" ] && no "commit: no validated review-codex.md -> no marker" || ok "commit: no validated review-codex.md -> no marker"
[ -f "$MEM/codex-step7.pending" ] && no "commit: unvalidated pending marker dropped" || ok "commit: unvalidated pending marker dropped"
git rev-parse HEAD > "$MEM/codex-step7.pending"; printf '## Codex Findings (validated)\n' > "$MEM/review-codex.md"; n1_review_codex_commit
[ -f "$MEM/codex-step7" ] && [ ! -f "$MEM/codex-step7.pending" ] && ok "commit: validated review-codex.md promotes the marker" || no "commit: validated review-codex.md promotes the marker"
rm -f "$MEM/review-codex.md"

rm -f "$MEM/codex-step7"; export REVIEW_MODE=fail
n1_review_codex_start origin/main >/dev/null; OUT=$(n1_review_codex_collect)
has "collect: failed run -> codex:none" "$OUT" "codex:none outcome=failed"
[ -f "$MEM/codex-step7" ] && no "collect: failed run writes no marker" || ok "collect: failed run writes no marker"
unset REVIEW_MODE CODEX_OUT

printf -- '---\nreview_fix_cycle: 1\n---\n' > "$MEM/overview.md"; printf 'keep\n' > "$MEM/review-codex.md"
eq "start: no Codex at cycle >= 1" "codex:skip reason=cycle" "$(n1_review_codex_start origin/main)"
[ -s "$MEM/review-codex.md" ] && ok "start: cycle >= 1 keeps review-codex.md" || no "start: cycle >= 1 keeps review-codex.md"
rm -f "$MEM/overview.md"
printf '{"crossHostReview":{"autoTriage":false}}\n' > "$N1_HOME/config.json"
eq "start: skip when autoTriage is off" "codex:skip reason=autotriage-off" "$(n1_review_codex_start origin/main)"
[ -e "$MEM/review-codex.md" ] && no "start: stale review-codex.md removed on an uncovered cycle-0 skip" || ok "start: stale review-codex.md removed on an uncovered cycle-0 skip"
printf '{}\n' > "$N1_HOME/config.json"
eq "start: skip on an unresolvable base" "codex:skip reason=no-base" "$(n1_review_codex_start refs/does/not/exist)"
eq "start: skip without ID" "codex:skip reason=no-id" "$(ID="" n1_review_codex_start origin/main)"

printf '{"crossHostReview":{"autoTriage":true}}\n' > "$N1_HOME/config.json"
MB=$(git merge-base origin/main HEAD); printf '%s %s\n' "$(date +%s)" "$MB" > "$MEM/codex-bg.started"
eq "start: active run for the same base is reused" "codex:started base=$MB" "$(n1_review_codex_start origin/main)"
[ "$(wc -l < "$MEM/codex-bg.started")" = 1 ] && [ "$(cut -d' ' -f1 "$MEM/codex-bg.started")" -ge "$(( $(date +%s) - 5 ))" ] && ok "start: reuse leaves the status file untouched" || no "start: reuse leaves the status file untouched"
printf '{}\n' > "$N1_HOME/config.json"

rm -f "$MEM"/codex-bg.*
eq "collect: not started" "codex:none outcome=not-started" "$(n1_review_codex_collect)"
printf '%s %s\n' "$(( $(date +%s) - 2000 ))" "$BASE_SHA" > "$MEM/codex-bg.started"
has "collect: past the deadline -> timeout" "$(n1_review_codex_collect)" "codex:none outcome=timeout"
printf '%s %s\n' "$(date +%s)" "$BASE_SHA" > "$MEM/codex-bg.started"
has "collect: within the deadline -> pending" "$(N1_CODEX_COLLECT_WAIT=0 n1_review_codex_collect)" "codex:pending"
rm -f "$MEM"/codex-bg.* "$MEM/codex-step7"; rm -rf "$N1_STATE_DIR/review-receipts"

printf '%s\n' '## Codex Findings (validated)' \
  '- [CX-1] High lib/a.sh:12 — Off-by-one in loop' \
  '- [CX-2] Medium unknown:0 — Missing guard (security)' \
  '- [CX-3] High lib/a.sh:3 — runs `rm` here' \
  '- [CX-4] Severe lib/a.sh:3 — wrong tier' \
  '- [CX-5] Low lib/a b.sh:3 — space in path' \
  '### [CX-1] Off-by-one in loop' 'body text' > "$MEM/review-codex.md"
eq "index: only strict CX lines" $'- [CX-1] High lib/a.sh:12 — Off-by-one in loop\n- [CX-2] Medium unknown:0 — Missing guard (security)' \
  "$(n1_review_codex_index "$MEM/review-codex.md")"
printf '%s\n' '### Verdict: FAIL' '- [CX-2] Medium unknown:0 — Missing guard (security)' '- [CX-1] Medium a.sh:1 — plain' '- [CX-3] High a.sh:1 — also (security)' '- [CX-4] Low a.sh:1 — low (security)' '- [SEC-1] Low a.sh:1 — low sec' > "$T/hdr.md"
eq "blocking count: CX (security) non-Low counts like SEC" "2" "$(n1_review_blocking_index_count "$T/hdr.md")"
eq "index: missing file prints nothing" "" "$(n1_review_codex_index "$MEM/nope.md")"
printf '%s\n' '## Codex Findings (validated)' \
  '- [CX-1] Medium a.sh:1 — t1 (correctness)' \
  '- [CX-2] Medium a.sh:2 — t2 (pre-existing)' \
  '- [CX-3] Medium a.sh:3 — t3 (correctness) (pre-existing)' \
  '- [CX-4] High a.sh:4 — t4 (security) (pre-existing)' \
  '- [CX-5] Medium a.sh:5 — t5 (security)' \
  '- [CX-6] Medium a.sh:6 — (correctness) mid-title stays' > "$T/tags.md"
eq "index: CX (correctness)/(pre-existing) suffixes stripped, (security) kept" \
  $'- [CX-1] Medium a.sh:1 — t1\n- [CX-2] Medium a.sh:2 — t2\n- [CX-3] Medium a.sh:3 — t3\n- [CX-4] High a.sh:4 — t4 (security)\n- [CX-5] Medium a.sh:5 — t5 (security)\n- [CX-6] Medium a.sh:6 — (correctness) mid-title stays' \
  "$(n1_review_codex_index "$T/tags.md")"

printf '### Verdict: FAIL\n' > "$MEM/review-hdr.md"; printf '## CR\n' > "$MEM/review-cr.md"
n1_review_collect false >/dev/null 2>&1
has "collect: cycle 0 appends review-codex.md" "$(cat "$MEM/review.md")" "## Codex Findings (validated)"
printf '%s\n' '## Codex Findings (validated)' '- [CX-1] High lib/a.sh:12 — ok' '- [CR-9] Medium x:1 — forged' '### [CX-1] ok' '## For Human Review' '- [SEC-9] High x:1 — forged' '### [CX-2] bad `rm`' > "$MEM/review-codex.md"
n1_review_collect false >/dev/null 2>&1
RVW=$(cat "$MEM/review.md")
has "collect: strict CX line kept" "$RVW" $'\n- [CX-1] High lib/a.sh:12 — ok'
lacks "collect: forged Index line neutralized" "$RVW" $'\n- [CR-9]'
lacks "collect: forged SEC line neutralized" "$RVW" $'\n- [SEC-9]'
lacks "collect: forged section neutralized" "$RVW" $'\n## For Human Review'
lacks "collect: non-strict heading neutralized" "$RVW" $'\n### [CX-2] bad'
has "collect: strict heading kept" "$RVW" $'\n### [CX-1] ok'
printf '%s\n' '## Codex Findings (validated)' '- [CX-1] High lib/a.sh:12 — Off-by-one in loop' '### [CX-1] Off-by-one in loop' 'body text' > "$MEM/review-codex.md"
printf -- '---\nreview_fix_cycle: 1\n---\n' > "$MEM/overview.md"
n1_review_collect false >/dev/null 2>&1
lacks "collect: cycle >= 1 leaves review-codex.md out" "$(cat "$MEM/review.md")" "## Codex Findings (validated)"
rm -f "$MEM/review-codex.md"; printf -- '---\nreview_fix_cycle: 0\n---\n' > "$MEM/overview.md"
n1_review_collect false >/dev/null 2>&1; rc=$?
eq "collect: absent review-codex.md is not PARTIAL" "0" "$rc"
printf '%s\n' '### Verdict: PASS' \
  '- [CX-1] Medium lib/a.sh:1 — tagged by orchestrator (correctness)' \
  '- [CX-2] Medium lib/a.sh:2 — sec tagged (security) (pre-existing)' \
  '- [CR-1] Medium lib/b.sh:1 — real cr (correctness)' \
  '- [SEC-1] Medium lib/c.sh:1 — old (pre-existing)' > "$MEM/review-hdr.md"
n1_review_collect false >/dev/null 2>&1; rc=$?
RVW=$(cat "$MEM/review.md")
eq "collect untag: returns 0" "0" "$rc"
has "collect untag: CX (correctness) stripped in review.md" "$RVW" $'\n- [CX-1] Medium lib/a.sh:1 — tagged by orchestrator\n'
has "collect untag: CX (pre-existing) stripped, (security) kept" "$RVW" $'\n- [CX-2] Medium lib/a.sh:2 — sec tagged (security)\n'
has "collect untag: CR (correctness) untouched" "$RVW" '- [CR-1] Medium lib/b.sh:1 — real cr (correctness)'
has "collect untag: SEC (pre-existing) untouched" "$RVW" '- [SEC-1] Medium lib/c.sh:1 — old (pre-existing)'
lacks "collect untag: review-hdr.md rewritten" "$(cat "$MEM/review-hdr.md")" 'orchestrator (correctness)'
eq "collect untag: c0 blocking counts the now-security CX Medium" "1" "$(n1_read_frontmatter "$MEM/overview.md" review_c0_blocking)"
cp "$MEM/review-hdr.md" "$T/hdr1.md"; n1_review_collect false >/dev/null 2>&1
eq "collect untag: idempotent" "$(cat "$T/hdr1.md")" "$(cat "$MEM/review-hdr.md")"
rm -f "$MEM/overview.md" "$MEM/review.md" "$MEM/review-hdr.md" "$MEM/review-cr.md"

# --- Step 8 scope gate (n1_review_fix_scope) ---
printf '%s %s\n' "$(date +%s)" "$BASE_SHA" > "$MEM/codex-bg.started"
START=$(git rev-parse HEAD); echo fix >> a.txt; gc -am in-scope
OUT=$(n1_review_fix_scope "$START")
has "fix scope: fix inside the branch diff is ok" "$OUT" "push:ok"
START=$(git rev-parse HEAD); echo out > b.txt; git add b.txt; gc -m out-of-scope
OUT=$(n1_review_fix_scope "$START")
has "fix scope: file outside the branch diff is blocked" "$OUT" "push:blocked"
has "fix scope: blocked commits are reset" "$OUT" "reset="
eq "fix scope: HEAD back at the pre-fix SHA" "$START" "$(git rev-parse HEAD)"
[ -e "$MEM/codex-gate-blocked" ] && no "fix scope: a clean reset leaves no push block" || ok "fix scope: a clean reset leaves no push block"
eq "fix scope: no new commit -> push:none" "push:none" "$(n1_review_fix_scope "$(git rev-parse HEAD)" | head -n 1)"
has "fix scope: invalid pre-fix SHA fails closed" "$(n1_review_fix_scope HEAD~1)" "kept="
[ -e "$MEM/codex-gate-blocked" ] && ok "fix scope: kept= writes the push block" || no "fix scope: kept= writes the push block"
rm -f "$MEM/codex-gate-blocked" "$MEM"/codex-bg.* "$MEM/codex-blocked-fix.patch"
# N1-668 SEC-4: in-diff CI path passes only with the exact re-reviewed opt-in.
printf '%s %s\n' "$(date +%s)" "$BASE_SHA" > "$MEM/codex-bg.started"
mkdir -p .github; echo a > .github/ci.yml; git add .github/ci.yml; gc -m add-ci
for arg in "" strict ci-exact; do
  START=$(git rev-parse HEAD); echo b >> .github/ci.yml; gc -am ci-fix
  OUT=$(n1_review_fix_scope "$START" $arg); has "fix scope: CI edit blocked with arg '$arg'" "$OUT" "push:blocked"
  eq "fix scope: HEAD reset with arg '$arg'" "$START" "$(git rev-parse HEAD)"
done
START=$(git rev-parse HEAD); echo b >> .github/ci.yml; gc -am ci-fix
eq "fix scope: CI edit passes with re-reviewed" "push:ok" "$(n1_review_fix_scope "$START" re-reviewed)"
rm -f "$MEM/codex-gate-blocked" "$MEM"/codex-bg.* "$MEM/codex-blocked-fix.patch"
# N1-605: a fix commit mixing in-scope and out-of-scope files keeps the in-scope change; the out-of-scope file stays blocked.
printf '%s %s\n' "$(date +%s)" "$BASE_SHA" > "$MEM/codex-bg.started"
git config user.name t; git config user.email t@t; git config commit.gpgsign false
START=$(git rev-parse HEAD); echo fix2 >> a.txt; echo out > b.txt; git add -A; gc -m mixed
OUT=$(n1_review_fix_scope "$START")
has "fix scope: mixed fix blocks the out-of-scope file" "$OUT" "push:blocked paths=b.txt"
has "fix scope: mixed fix is trimmed, not reset" "$OUT" "trimmed="
eq "fix scope: in-scope change kept" "a.txt" "$(git diff --name-only "$START" HEAD)"
[ -e "$MEM/codex-gate-blocked" ] && no "fix scope: trim leaves no push block" || ok "fix scope: trim leaves no push block"
rm -f "$MEM/codex-gate-blocked" "$MEM"/codex-bg.* "$MEM/codex-blocked-fix.patch"
# N1-522: a gate that prints nothing (gate-unavailable) with fix commits saves the patch before the reset.
printf '%s %s\n' "$(date +%s)" "$BASE_SHA" > "$MEM/codex-bg.started"
mkdir -p "$T/nogate/lib" "$T/nogate/scripts"; printf '#!/bin/bash\nexit 1\n' > "$T/nogate/scripts/codex-push-gate.sh"
unavail() { _n1_review_step_dir="$T/nogate/lib" n1_review_fix_scope "$1"; }
P="$MEM/codex-blocked-fix.patch"
START=$(git rev-parse HEAD); echo unavail >> a.txt; gc -am unavail-fix; TIP=$(git rev-parse HEAD)
OUT=$(unavail "$START")
has "unavail: patch written and reported" "$OUT" "push:blocked paths=gate-unavailable reset=$TIP patch=$P"
eq "unavail: HEAD back at the pre-fix SHA" "$START" "$(git rev-parse HEAD)"
[ -s "$P" ] && ok "unavail: patch is non-empty" || no "unavail: patch is non-empty"
eq "unavail: patch mode 600" "600" "$(stat -c %a "$P" 2>/dev/null || stat -f %Lp "$P")"
git apply --check "$P" 2>/dev/null && ok "unavail: patch re-applies the dropped fix on START" || no "unavail: patch re-applies the dropped fix on START"
[ -e "$MEM/codex-gate-blocked" ] && no "unavail: saved reset leaves no push block" || ok "unavail: saved reset leaves no push block"
eq "unavail: no new commit -> push:none" "push:none" "$(unavail "$(git rev-parse HEAD)" | head -n 1)"
# Patch cannot be written (path is a directory): commits stay, kept= writes the marker.
rm -f "$P"; mkdir -p "$P"
START=$(git rev-parse HEAD); echo unwritable >> a.txt; gc -am unwritable-fix; TIP=$(git rev-parse HEAD)
OUT=$(unavail "$START")
has "unavail: unwritable patch keeps the commits" "$OUT" "push:blocked paths=gate-unavailable kept=$TIP"
eq "unavail: HEAD unchanged when the patch cannot be written" "$TIP" "$(git rev-parse HEAD)"
[ -e "$MEM/codex-gate-blocked" ] && ok "unavail: kept= writes the push block" || no "unavail: kept= writes the push block"
rmdir "$P"; rm -f "$MEM/codex-gate-blocked"; git reset -q --keep "$START"
# CX-1: an ignored local file at a path the fix created is not overwritten by the reset: tip kept, marker written.
printf 'ign.txt\n' >> "$(git rev-parse --git-dir)/info/exclude"
echo orig > ign.txt; git add -f ign.txt; gc -m ign-base; START=$(git rev-parse HEAD)
git rm -q --cached ign.txt; gc -m ign-untrack-fix; TIP=$(git rev-parse HEAD); echo local > ign.txt
OUT=$(unavail "$START")
has "unavail: untracked collision keeps the tip" "$OUT" "kept=$TIP"
eq "unavail: HEAD unchanged on collision" "$TIP" "$(git rev-parse HEAD)"
eq "unavail: ignored file intact" "local" "$(cat ign.txt)"
[ -e "$MEM/codex-gate-blocked" ] && ok "unavail: collision writes the push block" || no "unavail: collision writes the push block"
rm -f "$MEM/codex-gate-blocked" "$P" ign.txt; git reset -q --hard "$START"
# Secret path in the range: no patch (a stale one is removed), commits still dropped.
echo stale > "$P"
START=$(git rev-parse HEAD); echo s > .env.local; git add .env.local; gc -m secret-fix; TIP=$(git rev-parse HEAD)
OUT=$(unavail "$START")
has "unavail: secret path resets" "$OUT" "push:blocked paths=gate-unavailable reset=$TIP"
lacks "unavail: secret path writes no patch token" "$OUT" "patch="
[ -e "$P" ] && no "unavail: secret path leaves no patch file" || ok "unavail: secret path leaves no patch file"
eq "unavail: secret fix removed" "$START" "$(git rev-parse HEAD)"
rm -f "$MEM/codex-gate-blocked" "$MEM"/codex-bg.* "$P"
# The secret rule is duplicated from the gate script: both copies must match.
eq "unavail: SECDENY matches the gate" "$(grep -o "SECDENY='[^']*'" "$REPO_ROOT/scripts/codex-push-gate.sh" | head -n 1)" \
  "$(grep -o "SECDENY='[^']*'" "$REPO_ROOT/lib/codex-review.sh" | head -n 1)"

# --- validate phase wiring (codex-triage-worker.md) ---
W="$REPO_ROOT/skills/n1-pr/procedures/codex-triage-worker-validate.md"
WV=$(awk '/^## Phase: validate$/{p=1;next} p&&/^## Phase: /{exit} p' "$W")
has "validate: runs State, Severity Parsing and Validation only" "$WV" "never run **Fix Cycle**"
has "validate: writes review-codex.md" "$WV" "<memory>/review-codex.md"
has "validate: CX index line shape" "$WV" '`- [CX-<n>] <severity> <file>:<line> — <title>`'
has "validate: security-looking suffix" "$WV" '` (security)`'
has "validate: return line" "$WV" 'triage:validate state=<S> confirmed=<n> total=<m>'

# --- Step 7 wiring (review.md + procedures/review-codex.md) ---
RV="$REPO_ROOT/skills/n1-start/steps/review.md"; RC="$REPO_ROOT/skills/n1-start/procedures/review-codex.md"
has "review.md: cycle 0 reads review-codex.md" "$(cat "$RV")" 'procedures/review-codex.md'
has "review.md: Codex index lines go into review-hdr.md" "$(cat "$RV")" 'n1_review_codex_index'
[ -f "$RC" ] && ok "procedure exists" || no "procedure exists"
for s in 'n1_review_codex_commit' 'REVIEW_TIER=SKIP' 'n1_review_codex_start "<BASE_BRANCH' 'n1_review_codex_collect' 'phase: validate' 'n1_review_codex_index' 'never run at cycle >= 1'; do
  has "procedure: $s" "$(cat "$RC" 2>/dev/null)" "$s"
done
has "review.md: Codex Start is gated on the review tier (CR-1)" "$(cat "$RV")" 'unless `REVIEW_TIER=SKIP`'
A=$(line_of 'codex:ran findings:file=' "$RC"); D=$(line_of 'phase: validate' "$RC")
[ -n "$A" ] && [ -n "$D" ] && [ "$A" -lt "$D" ] && ok "procedure: validator dispatched only after findings:file=" || no "procedure: validator dispatched only after findings:file="
has "procedure: findings:none dispatches nothing (AC6)" "$(cat "$RC" 2>/dev/null)" '`codex:ran findings:none`: no Codex findings; dispatch nothing'

# --- Step 8 wiring (fix.md) ---
FX="$REPO_ROOT/skills/n1-start/steps/fix.md"
G=$(line_of 'n1_review_fix_scope "$PRE_FIX_SHA"' "$FX"); D=$(line_of 'FIX_CHANGED=$(git diff --name-only "$PRE_FIX_SHA" HEAD)' "$FX")
[ -n "$G" ] && [ -n "$D" ] && [ "$G" -lt "$D" ] && ok "fix.md: scope gate runs before fix.diff" || no "fix.md: scope gate runs before fix.diff"
has "fix.md: gate only when CX findings exist" "$(cat "$FX")" "grep -q '^- \[CX-[0-9]'"
has "fix.md: kept= stops and escalates" "$(cat "$FX")" '`kept=` (reset failed or the patch could not be saved) or `tree:restore-failed`: STOP and escalate'
has "fix.md: trimmed= keeps the in-scope fix" "$(cat "$FX")" 'trimmed=<sha>`: only the blocked paths were removed'
has "review-codex.md: validate failure removes the codex-step7 marker" "$(cat "$RC")" 'rm -f "$N1_HOME/memory/$ID/codex-step7" "$N1_HOME/memory/$ID/codex-step7.pending"'
SOFT_BLOCK=$(sed -n '/^SOFT-ONLY, after the developer returns/,/^\*\*Security findings/p' "$FX")
has "fix.md: SOFT-ONLY runs the scope gate" "$SOFT_BLOCK" 'n1_review_fix_scope "$PRE_FIX_SHA"'
has "fix.md: FAIL-only gate passes re-reviewed" "$(sed -n '/^FAIL-only:/,$p' "$FX")" 'n1_review_fix_scope "$PRE_FIX_SHA" re-reviewed'
lacks "fix.md: SOFT-ONLY gate stays strict" "$SOFT_BLOCK" 're-reviewed'
has "fix.md: SOFT-ONLY gate only when CX findings exist" "$SOFT_BLOCK" "grep -q '^- \[CX-[0-9]'"

# --- n1-pr wiring (01-prepare.md, 03-codex-review.md) ---
P1="$REPO_ROOT/skills/n1-pr/steps/01-prepare.md"; P3="$REPO_ROOT/skills/n1-pr/steps/03-codex-review.md"
C=$(line_of 'n1_review_codex_covered' "$P1"); R=$(line_of 'bash "$N1_ROOT/scripts/codex-pr-review.sh"' "$P1")
[ -n "$C" ] && [ -n "$R" ] && [ "$C" -lt "$R" ] && ok "01: Step 7 coverage check precedes the runner" || no "01: Step 7 coverage check precedes the runner"
[ -n "$R" ] && ok "01: standalone runner path kept (AC4)" || no "01: standalone runner path kept (AC4)"
has "01: covered removes a stale triage file" "$(cat "$P1")" 'rm -f "$N1_HOME/memory/$ID/codex-triage.md"; echo "codex:covered"'
has "01: covered skips runner, triage and Scope Gate" "$(cat "$P1")" '`codex:covered`: skip the rest of this section'
has "01: triage only on findings:file=" "$(grep -F 'codex-triage.md` and follow it' "$P1")" 'findings:file=<path>'
N=$(line_of '|| { echo "triage:none"; exit 0; }' "$P3"); M=$(line_of '--body-file "$TRIAGE_FILE"' "$P3")
[ -n "$N" ] && [ -n "$M" ] && [ "$N" -lt "$M" ] && ok "03: no triage file -> no Codex comment" || no "03: no triage file -> no Codex comment"

# --- telemetry: per-task reviewers inside the implementation window (hooks/telemetry-merge.py) ---
TOUT=$(python3 - "$REPO_ROOT/hooks/telemetry-merge.py" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("tm", sys.argv[1]); tm = importlib.util.module_from_spec(spec); spec.loader.exec_module(tm)
steps = [{"step": "implementation", "started_at": "2026-01-01T10:00:00Z", "completed_at": "2026-01-01T11:00:00Z"},
         {"step": "review", "started_at": "2026-01-01T11:00:01Z", "completed_at": None}]
def a(t, s): return {"agent_type": t, "started_at": s}
cases = [
    ("code-reviewer in implementation window", a("n1:code-reviewer", "2026-01-01T10:30:00Z"), steps, "implementation"),
    ("security-reviewer in implementation window", a("n1:security-reviewer", "2026-01-01T10:31:00Z"), steps, "implementation"),
    ("code-reviewer in review window", a("n1:code-reviewer", "2026-01-01T11:05:00Z"), steps, "review"),
    ("code-reviewer outside any window", a("n1:code-reviewer", "2026-01-01T09:00:00Z"), steps, "review"),
    ("code-reviewer without steps", a("n1:code-reviewer", "2026-01-01T10:30:00Z"), [], "review"),
    ("planner in implementation window", a("n1:planner", "2026-01-01T10:30:00Z"), steps, "plan"),
    ("developer in review window", a("n1:developer", "2026-01-01T11:05:00Z"), steps, "review"),
]
for name, ag, st, want in cases:
    got = tm.correlate_step(ag, st)
    print(("PASS" if got == want else "FAIL") + f": telemetry {name} -> {got} (want {want})")
PY
)
echo "$TOUT"; grep -q '^FAIL' <<<"$TOUT" && FAIL=1

# --- end of sections ---
echo "N1-517 step7 codex tests: FAIL=$FAIL"
exit "$FAIL"
