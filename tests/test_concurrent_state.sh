#!/usr/bin/env bash
# tests/test_concurrent_state.sh — NP-206: per-project $N1_HOME state under concurrent sessions.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0; FAIL=0
assert_eq() { if [ "$2" = "$3" ]; then echo "PASS: $1"; PASS=$((PASS+1)); else echo "FAIL: $1 (expected=[$2] actual=[$3])"; FAIL=$((FAIL+1)); fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
unset N1_SESSION_ID CLAUDE_CODE_SESSION_ID
export N1_HOME="$T/home"; mkdir -p "$N1_HOME"
source "$REPO_ROOT/lib/config.sh"
source "$REPO_ROOT/lib/frontmatter.sh"

# --- static guard: no fixed-name temp files in swept RMW helpers ---
SWEPT=("$REPO_ROOT/lib/frontmatter.sh" "$REPO_ROOT/lib/step.sh" "$REPO_ROOT/lib/signals.sh" \
       "$REPO_ROOT/lib/memory.sh" "$REPO_ROOT/lib/related.sh" "$REPO_ROOT/lib/queue.sh" \
       "$REPO_ROOT/scripts/n1-queue-run.sh")
FIXED=$(grep -nE '\$\{?[A-Za-z_]+\}?(\.step)?\.tmp"' "${SWEPT[@]}" || true)
assert_eq "no fixed .tmp names in swept helpers" "" "$FIXED"

# --- concurrent frontmatter writers never corrupt overview.md ---
OVD="$T/ov"; mkdir -p "$OVD"; OV="$OVD/overview.md"
printf -- '---\nstep: start\n---\n## Body\nkeep me\n' > "$OV"
for i in $(seq 1 30); do n1_write_frontmatter "$OV" step "s$i" 2>/dev/null & done
wait
assert_eq "frontmatter delimiters intact" "2" "$(grep -c '^---$' "$OV")"
assert_eq "exactly one step line" "1" "$(grep -c '^step: s[0-9]*$' "$OV")"
assert_eq "body preserved" "keep me" "$(tail -1 "$OV")"
assert_eq "no temp files left behind" "overview.md" "$(ls -A "$OVD")"

# --- active-run pointer is keyed per session ---
N1_SESSION_ID=sA n1_active_run_write T-1 run-a /wt/a T-1
N1_SESSION_ID=sB n1_active_run_write T-2 run-b /wt/b T-2
assert_eq "session A reads its own ticket" "T-1" "$(jq -r .ticketId "$(N1_SESSION_ID=sA n1_active_run_file)" 2>/dev/null)"
assert_eq "session B reads its own ticket" "T-2" "$(jq -r .ticketId "$(N1_SESSION_ID=sB n1_active_run_file)" 2>/dev/null)"
N1_SESSION_ID=sA n1_active_run_clear
assert_eq "clear removes only this session's pointer" "absent:T-2" \
  "$([ -f "$N1_HOME/active-run.sA.json" ] && echo present || echo absent):$(jq -r .ticketId "$N1_HOME/active-run.sB.json" 2>/dev/null)"
n1_active_run_write T-3 run-c null T-3
assert_eq "no session id writes the unkeyed file" "T-3" "$(jq -r .ticketId "$N1_HOME/active-run.json" 2>/dev/null)"
assert_eq "keyed reader falls back to unkeyed file" "$N1_HOME/active-run.json" "$(N1_SESSION_ID=sC n1_active_run_file 2>/dev/null)"
assert_eq "unsafe session id never becomes a filename" "$N1_HOME/active-run.json" "$(N1_SESSION_ID='../x' n1_active_run_file write 2>/dev/null)"

# --- n1_finish_mark / n1_active_run_clear_if (N1-167) ---
rm -f "$N1_HOME"/active-run*.json
assert_eq "mark without session id is unkeyed, writes nothing" "marker:unkeyed:none" \
  "$(n1_finish_mark T-9):$(ls "$N1_HOME" | grep -c '^active-run' | sed 's/^0$/none/')"
assert_eq "mark with session id is keyed" "marker:keyed:n1-finish" \
  "$(N1_SESSION_ID=sM n1_finish_mark T-9):$(jq -r .runId "$N1_HOME/active-run.sM.json")"
N1_SESSION_ID=sM n1_active_run_clear_if n1-start
assert_eq "clear_if keeps a pointer with another runId" "present" "$([ -f "$N1_HOME/active-run.sM.json" ] && echo present || echo absent)"
N1_SESSION_ID=sM n1_active_run_clear_if n1-finish
assert_eq "clear_if removes the n1-finish pointer" "absent" "$([ -f "$N1_HOME/active-run.sM.json" ] && echo present || echo absent)"
N1_SESSION_ID=sN n1_active_run_write T-8 run-x null T-8
assert_eq "mark keeps the same ticket's pointer" "marker:keyed" "$(N1_SESSION_ID=sN n1_finish_mark T-8)"
N1_SESSION_ID=sN n1_active_run_clear_if n1-finish
assert_eq "clear_if then leaves the same ticket's pointer" "run-x" "$(jq -r .runId "$N1_HOME/active-run.sN.json")"
echo '{"runId":"n1-finish"}' > "$N1_HOME/active-run.json"
N1_SESSION_ID=sO n1_active_run_clear_if n1-finish
assert_eq "clear_if never removes the shared unkeyed file" "present" "$([ -f "$N1_HOME/active-run.json" ] && echo present || echo absent)"
touch "$T/notadir"
assert_eq "mark with unwritable home is marker:failed, rc 1" "marker:failed:1" \
  "$(N1_HOME="$T/notadir/x" N1_SESSION_ID=sF n1_finish_mark T-7 2>/dev/null || true):$(N1_HOME="$T/notadir/x" N1_SESSION_ID=sF n1_finish_mark T-7 >/dev/null 2>&1; echo $?)"

# --- n1_active_run_ensure (N1-762) ---
pt() { jq -r '.ticketId+":"+.runId' "$N1_HOME/active-run.$1.json" 2>/dev/null || echo absent; }
N1_SESSION_ID=sN n1_active_run_write T-8 run-x null T-8
assert_eq "another run's pointer for another ticket is kept" "marker:other-run:T-8:run-x" \
  "$(N1_SESSION_ID=sN n1_finish_mark T-5):$(pt sN)"
N1_SESSION_ID=sS n1_active_run_write T-4 n1-finish null ""
assert_eq "stale n1-finish marker for another ticket is replaced" "marker:keyed:T-5:n1-finish" \
  "$(N1_SESSION_ID=sS n1_finish_mark T-5):$(pt sS)"
assert_eq "n1-review ensure replaces a stale n1-finish marker" "marker:keyed:T-6:n1-review" \
  "$(N1_SESSION_ID=sS n1_active_run_ensure T-6 n1-review):$(pt sS)"
assert_eq "n1-finish ensure replaces a stale n1-review marker" "marker:keyed:T-7:n1-finish" \
  "$(N1_SESSION_ID=sS n1_finish_mark T-7):$(pt sS)"
N1_SESSION_ID=sS n1_active_run_ensure T-6 n1-review >/dev/null
N1_SESSION_ID=sS n1_active_run_clear_if n1-review
assert_eq "clear_if n1-review removes the n1-review marker" "absent" "$([ -f "$N1_HOME/active-run.sS.json" ] && echo present || echo absent)"
assert_eq "no-ID n1-finish mark writes when absent (queue final PR)" "marker:keyed::n1-finish" \
  "$(N1_SESSION_ID=sE n1_finish_mark ""):$(pt sE)"
N1_SESSION_ID=sN n1_active_run_write T-8 run-x null T-8
assert_eq "no-ID n1-finish mark keeps an existing pointer" "marker:keyed:T-8:run-x" \
  "$(N1_SESSION_ID=sN n1_finish_mark ""):$(pt sN)"
assert_eq "invalid ID rejected, rc 1, nothing written" "marker:failed:1:absent" \
  "$(N1_SESSION_ID=sV n1_active_run_ensure 'T-1"x' n1-review || true):$(N1_SESSION_ID=sV n1_active_run_ensure 'T-1"x' n1-review >/dev/null; echo $?):$(pt sV)"
assert_eq "empty ID rejected for n1-review" "marker:failed" "$(N1_SESSION_ID=sV n1_active_run_ensure "" n1-review || true)"
assert_eq "unknown runId rejected" "marker:failed" "$(N1_SESSION_ID=sV n1_active_run_ensure T-1 n1-start || true)"
assert_eq "ensure without session id is unkeyed" "marker:unkeyed" "$(n1_active_run_ensure T-1 n1-review)"

# --- n1_review_mark (N1-767) ---
rm -f "$N1_HOME"/active-run*.json; mkdir -p "$N1_HOME/memory/T-20"
assert_eq "review mark with ID arg and memory dir is keyed" "marker:keyed:T-20:n1-review" \
  "$(N1_SESSION_ID=sR n1_review_mark T-20):$(pt sR)"
assert_eq "review mark ID from \$ID" "marker:keyed:T-20" \
  "$(ID=T-20 N1_SESSION_ID=sR2 n1_review_mark):$(jq -r .ticketId "$N1_HOME/active-run.sR2.json")"
assert_eq "review mark without memory dir is skipped, no pointer" "marker:skipped:absent" \
  "$(N1_SESSION_ID=sR3 n1_review_mark T-21):$([ -f "$N1_HOME/active-run.sR3.json" ] && echo present || echo absent)"
BR_DIR=$(mktemp -d); git -C "$BR_DIR" init -q; git -C "$BR_DIR" checkout -q -b me/T-20
assert_eq "review mark ID from branch name" "marker:keyed" "$(cd "$BR_DIR" && N1_SESSION_ID=sR4 n1_review_mark)"
rm -rf "$BR_DIR"
N1_SESSION_ID=sR5 n1_active_run_write T-20 n1-start null T-20
assert_eq "review mark keeps an n1-start pointer" "marker:keyed:n1-start" \
  "$(N1_SESSION_ID=sR5 n1_review_mark T-20):$(jq -r .runId "$N1_HOME/active-run.sR5.json")"
N1_SESSION_ID=sR5 n1_active_run_clear_if n1-review
assert_eq "clear_if n1-review leaves an n1-start pointer" present "$([ -f "$N1_HOME/active-run.sR5.json" ] && echo present || echo absent)"
N1_SESSION_ID=sR6 n1_active_run_write T-20 n1-finish null T-20
N1_SESSION_ID=sR6 n1_active_run_clear_if n1-review
assert_eq "clear_if n1-review leaves an n1-finish pointer" present "$([ -f "$N1_HOME/active-run.sR6.json" ] && echo present || echo absent)"

# --- N1-767 skill wiring ---
RA="$REPO_ROOT/skills/n1-review/steps/01-analyze.md"; RR="$REPO_ROOT/skills/n1-review/steps/02-report.md"
assert_eq "n1-review entry sets the marker" yes "$(grep -q '^n1_review_mark$' "$RA" && echo yes || echo no)"
assert_eq "n1-review STOPs clear the marker" yes "$(grep -q 'n1_active_run_clear_if n1-review' "$RA" && echo yes || echo no)"
assert_eq "n1-review report clears the marker" yes "$(grep -q 'n1_active_run_clear_if n1-review' "$RR" && echo yes || echo no)"

# --- N1-762 skill wiring ---
FR="$REPO_ROOT/skills/n1-finish/steps/01-resolve-target.md"
assert_eq "n1-finish documents marker:other-run" yes "$(grep -q 'marker:other-run' "$FR" && echo yes || echo no)"
assert_eq "n1-finish no longer keeps any existing pointer" no "$(grep -q 'It keeps an existing pointer' "$FR" && echo yes || echo no)"

echo "---"; echo "PASS: $PASS  FAIL: $FAIL"; [ "$FAIL" -eq 0 ]
