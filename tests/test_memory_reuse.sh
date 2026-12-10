#!/usr/bin/env bash
# tests/test_memory_reuse.sh — ticket-ID reuse guard (NP-235)
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0; FAIL=0
assert_eq() { if [ "$2" = "$3" ]; then echo "PASS: $1"; PASS=$((PASS+1)); else echo "FAIL: $1"; echo "--- expected"; echo "$2"; echo "--- actual"; echo "$3"; FAIL=$((FAIL+1)); fi; }
source "$REPO_ROOT/lib/memory.sh"
source "$REPO_ROOT/lib/frontmatter.sh"

# TQ-1: fail loudly if the functions under test are missing, rather than
# silently passing every "" assertion below.
type n1_memory_reuse_check >/dev/null 2>&1 || { echo "FAIL: n1_memory_reuse_check is not defined"; exit 1; }
type n1_archive_stale_branch >/dev/null 2>&1 || { echo "FAIL: n1_archive_stale_branch is not defined"; exit 1; }
type n1_memory_stale_state >/dev/null 2>&1 || { echo "FAIL: n1_memory_stale_state is not defined"; exit 1; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
M="$T/memory"; mkdir -p "$M"

# Excerpt of the real NP-235 ticket.md written by product-analyst.
TICKET='## Task: NP-235
**Title:** Archive ticket memory when ticket ID is reused with a different description

### Core Ask
If N1 moves to a different tracker, a new ticket may reuse a ticket ID already used by a previously completed ticket, but with an unrelated/different description. N1 should detect this mismatch and archive the stale memory instead of treating it as the same ticket'"'"'s continuation.'

# mk <id> <step> [created] — memory dir with overview (given step, optional ticket_created) + the NP-235 ticket.md
mk() {
    local d="$M/$1"; mkdir -p "$d"
    { printf -- '---\nstep: %s\n' "$2"; [ -z "${3:-}" ] || printf 'ticket_created: %s\n' "$3"
      printf -- '---\n\n# %s · Archive ticket memory when ticket ID is reused\n' "$1"; } > "$d/overview.md"
    printf '%s\n' "$TICKET" > "$d/ticket.md"
}

# 1. Real NP-235 pair: raw tracker summary (typos, not rewritten) vs its own ticket.md → related (8/9)
mk NP-235 done
assert_eq "raw NP-235 summary is related to its own ticket.md" "" \
    "$(n1_memory_reuse_check "$M/NP-235" "archive tickt memory if the same ticket bu with new ticket description")"
assert_eq "related memory left in place" "yes" "$([ -f "$M/NP-235/ticket.md" ] && echo yes || echo no)"

# 2a. CR-2: new title's words only in the old description, not the old title → archived
assert_eq "words only in old body do not make it related" "$M/NP-235-old" \
    "$(n1_memory_reuse_check "$M/NP-235" "Detect different mismatch stale instead continuation")"
mv "$M/NP-235-old" "$M/NP-235"

# 2. Boundary: 0.6 containment (3/5) → related (threshold is 0.5)
assert_eq "containment 0.6 is related" "" "$(n1_memory_reuse_check "$M/NP-235" "archive memory ticket zebra yak")"

# 3. Unrelated title sharing generic words (3/8 = 0.375) → archived to <ID>-old, contents preserved
assert_eq "unrelated done memory archived to -old" "$M/NP-235-old" \
    "$(n1_memory_reuse_check "$M/NP-235" "Compact ticket memory files after the review step")"
assert_eq "original key freed" "no" "$([ -e "$M/NP-235" ] && echo yes || echo no)"
assert_eq "archived ticket.md content intact" "$TICKET" "$(cat "$M/NP-235-old/ticket.md")"

# 4. Collision: -old taken → -old-2, existing -old untouched
mk NP-300 done
mkdir -p "$M/NP-300-old"; echo keep > "$M/NP-300-old/marker"
assert_eq "second reuse archives to -old-2" "$M/NP-300-old-2" \
    "$(n1_memory_reuse_check "$M/NP-300" "Add CSV export for user reports")"
assert_eq "existing -old never overwritten" "keep" "$(cat "$M/NP-300-old/marker")"

# 5. Any step (N1-56): in-progress memory with an unrelated title is archived; a matching title is left alone
mk NP-301 implementation
assert_eq "non-done unrelated memory archived" "$M/NP-301-old" "$(n1_memory_reuse_check "$M/NP-301" "Add CSV export for user reports")"
assert_eq "non-done unrelated key freed" "no" "$([ -e "$M/NP-301" ] && echo yes || echo no)"
mk NP-307 qa
assert_eq "non-done matching memory not archived" "" "$(n1_memory_reuse_check "$M/NP-307" "Archive ticket memory when ticket ID is reused")"
assert_eq "non-done matching memory left in place" "yes" "$([ -d "$M/NP-307" ] && echo yes || echo no)"

# 6. Fail open: fresh title with no words of length >= 3
mk NP-302 done
assert_eq "empty fresh word set is related" "" "$(n1_memory_reuse_check "$M/NP-302" "a b")"
assert_eq "empty fresh title is related" "" "$(n1_memory_reuse_check "$M/NP-302" "")"

# 7. Legacy dir without ticket.md → overview H1 fallback
mkdir -p "$M/OLD-1"
printf -- '---\nstep: done\n---\n\n# OLD-1 · Export invoices to CSV\n' > "$M/OLD-1/overview.md"
assert_eq "legacy H1 same title related" "" "$(n1_memory_reuse_check "$M/OLD-1" "Export invoices to CSV")"
assert_eq "legacy H1 different title archived" "$M/OLD-1-old" \
    "$(n1_memory_reuse_check "$M/OLD-1" "Archive stale ticket memory")"

# 8. No overview.md → nothing to check
mkdir -p "$M/NP-303"
assert_eq "missing overview is skipped" "" "$(n1_memory_reuse_check "$M/NP-303" "Add CSV export")"

# 9. Cap: -old .. -old-50 all taken → nothing printed, memory untouched, exit 0
mk CAP-1 done
mkdir -p "$M/CAP-1-old"; for i in $(seq 2 50); do mkdir -p "$M/CAP-1-old-$i"; done
set +e
OUT=$(n1_memory_reuse_check "$M/CAP-1" "Add CSV export for user reports" 2>/dev/null); RC=$?
set -e
assert_eq "cap exhausted exits 0 and prints nothing" "0:" "$RC:$OUT"
assert_eq "cap exhausted leaves memory untouched" "yes" "$([ -f "$M/CAP-1/ticket.md" ] && echo yes || echo no)"

# 10. Trailing slash on memory_dir arg: dir is stripped so target is "<id>-old", not "<id>/-old"
mk NP-304 done
assert_eq "trailing-slash arg archives to sibling -old, not nested" "$M/NP-304-old" \
    "$(n1_memory_reuse_check "$M/NP-304/" "Compact ticket memory files after the review step")"
assert_eq "no nested -old dir created under the stripped path" "no" \
    "$([ -e "$M/NP-304/-old" ] && echo yes || echo no)"

# 11. CRLF overview.md ("step: done\r") still parses as done via n1_read_frontmatter's \r strip
mkdir -p "$M/NP-305"
printf -- '---\r\nstep: done\r\n---\r\n\r\n# NP-305 . Export invoices to CSV\r\n' > "$M/NP-305/overview.md"
assert_eq "CRLF step:done archives on unrelated title" "$M/NP-305-old" \
    "$(n1_memory_reuse_check "$M/NP-305" "Compact ticket memory files after the review step")"

# 12. Fresh title with quotes/$(...)/backticks is treated as inert data, never executed
mk NP-306 done
MARKER="$T/pwned"
assert_eq "shell-metacharacter title archives (unrelated words) without executing" "$M/NP-306-old" \
    "$(n1_memory_reuse_check "$M/NP-306" 'archive tickt memory bu $(touch '"$MARKER"') `touch '"$MARKER"'` "quoted"')"
assert_eq "no side-effect file created" "no" "$([ -e "$MARKER" ] && echo yes || echo no)"

# 13. CR-2: n1_write_frontmatter tolerates a CRLF overview (delimiters have \r) and the
# written key round-trips through n1_read_frontmatter (which already strips \r).
printf -- '---\r\nstep: implementation\r\n---\r\n\r\n# CRLF title\r\n' > "$T/crlf.md"
n1_write_frontmatter "$T/crlf.md" step done >/dev/null
assert_eq "CRLF write_frontmatter updates key" "done" "$(n1_read_frontmatter "$T/crlf.md" step)"

# --- CR-1: n1_archive_stale_branch ---
GIT_REPO="$T/repo"; mkdir -p "$GIT_REPO"
git -c user.name=t -c user.email=t@t.t init -q "$GIT_REPO"
(cd "$GIT_REPO" && git -c user.name=t -c user.email=t@t.t commit -q --allow-empty -m init)
git -C "$GIT_REPO" branch -M main >/dev/null 2>&1 || true

# 14. Plain branch, no worktree → renamed to <b>-old
git -C "$GIT_REPO" branch np-235 main
OUT=$(cd "$GIT_REPO" && n1_archive_stale_branch np-235 -old)
assert_eq "plain branch renamed" "np-235-old" "$OUT"
assert_eq "old branch name gone" "no" "$(git -C "$GIT_REPO" branch --list np-235 | grep -q . && echo yes || echo no)"
assert_eq "new branch name exists" "yes" "$(git -C "$GIT_REPO" branch --list np-235-old | grep -q . && echo yes || echo no)"

# 15. Branch with a worktree checked out → worktree moved + branch renamed
git -C "$GIT_REPO" branch np-236 main
WT="$T/wt-np-236"
git -C "$GIT_REPO" worktree add -q "$WT" np-236
OUT=$(cd "$GIT_REPO" && n1_archive_stale_branch np-236 -old)
assert_eq "branch+worktree renamed" "np-236-old" "$OUT"
assert_eq "worktree moved" "yes" "$([ -d "${WT}-old" ] && echo yes || echo no)"
assert_eq "old worktree path gone" "no" "$([ -d "$WT" ] && echo yes || echo no)"

# 16. Target branch name already taken → returns 1, leaves original branch intact
git -C "$GIT_REPO" branch np-237 main
git -C "$GIT_REPO" branch np-237-old main
set +e
OUT=$(cd "$GIT_REPO" && n1_archive_stale_branch np-237 -old 2>/dev/null); RC=$?
set -e
assert_eq "existing target branch fails" "1:" "$RC:$OUT"
assert_eq "original branch untouched" "yes" "$(git -C "$GIT_REPO" branch --list np-237 | grep -q . && echo yes || echo no)"

# 17. No branch, no worktree → no-op, returns 0, prints nothing
OUT=$(cd "$GIT_REPO" && n1_archive_stale_branch np-999-does-not-exist -old)
assert_eq "no-op prints nothing" "" "$OUT"

# --- N1-56: n1_memory_stale_state (read-only probe for queue intake and n1-start) ---
# 18. Mismatching title -> memory; memory dir is not moved
mk NP-400 finish
assert_eq "stale_state: mismatching title flags memory" "memory" \
    "$(cd "$GIT_REPO" && n1_memory_stale_state "$M/NP-400" "" "Add CSV export for user reports")"
assert_eq "stale_state: probe never moves memory" "yes" "$([ -d "$M/NP-400" ] && echo yes || echo no)"

# 19. Matching title -> nothing (real resume)
mk NP-401 investigation-deliverable
assert_eq "stale_state: matching title is a real resume" "" \
    "$(cd "$GIT_REPO" && n1_memory_stale_state "$M/NP-401" "" "Archive ticket memory when ticket ID is reused")"

# 20. No memory + leftover local branch -> branch
git -C "$GIT_REPO" branch NP-402 main
assert_eq "stale_state: branch without memory flagged" "branch" \
    "$(cd "$GIT_REPO" && n1_memory_stale_state "$M/NP-402" NP-402 "Anything")"

# 21. No memory + leftover remote-tracking branch only -> branch
git -C "$GIT_REPO" update-ref refs/remotes/origin/NP-403 main
assert_eq "stale_state: origin branch without memory flagged" "branch" \
    "$(cd "$GIT_REPO" && n1_memory_stale_state "$M/NP-403" NP-403 "Anything")"

# 22. Matching memory + branch -> nothing (branch belongs to this ticket)
mk NP-404 implementation
git -C "$GIT_REPO" branch NP-404 main
assert_eq "stale_state: matching memory keeps its branch" "" \
    "$(cd "$GIT_REPO" && n1_memory_stale_state "$M/NP-404" NP-404 "Archive ticket memory when ticket ID is reused")"

# 23. No memory, no branch, or empty branch arg -> nothing
assert_eq "stale_state: nothing left over" "" \
    "$(cd "$GIT_REPO" && n1_memory_stale_state "$M/NP-405" NP-405 "Anything")"
assert_eq "stale_state: empty branch arg skips branch probe" "" \
    "$(cd "$GIT_REPO" && n1_memory_stale_state "$M/NP-402" "" "Anything")"

# 24. Empty fresh title with memory fails open
mk NP-406 done
assert_eq "stale_state: empty title fails open" "" \
    "$(cd "$GIT_REPO" && n1_memory_stale_state "$M/NP-406" "" "")"

# --- N1-733: second reuse signal (ticket created instant) ---
C1='2026-12-09T03:21:47.259+0300'; C1Z='2026-12-09T00:21:47.259Z'; C2='2026-12-10T11:00:00.000+0300'
UNREL="Add CSV export for user reports"; SAME="Archive ticket memory when ticket ID is reused"

# 25. AC regression: retitled live ticket (same created, other offset form) keeps its resume state
mk N733-1 implementation "$C1"
assert_eq "retitled live ticket is not archived" "" "$(n1_memory_reuse_check "$M/N733-1" "$UNREL" "$C1Z")"
assert_eq "retitled live ticket keeps its memory" "yes" "$([ -f "$M/N733-1/ticket.md" ] && echo yes || echo no)"

# 26. Title differs AND created differs -> archived
mk N733-2 implementation "$C1"
assert_eq "reused key (title+created differ) archived" "$M/N733-2-old" "$(n1_memory_reuse_check "$M/N733-2" "$UNREL" "$C2")"

# 27. Legacy memory without ticket_created: finished step falls back to title-only (archived); in-flight kept, no backfill
mk N733-3 done
assert_eq "legacy done memory archived on title mismatch" "$M/N733-3-old" "$(n1_memory_reuse_check "$M/N733-3" "$UNREL" "$C2")"
mk N733-3b implementation
assert_eq "legacy in-flight memory kept" "" "$(n1_memory_reuse_check "$M/N733-3b" "$UNREL" "$C2")"
assert_eq "no backfill on title mismatch" "" "$(n1_read_frontmatter "$M/N733-3b/overview.md" ticket_created)"

# 28. Matching title, different created -> kept (title predicate says related)
mk N733-4 done "$C1"
assert_eq "matching title with other created kept" "" "$(n1_memory_reuse_check "$M/N733-4" "$SAME" "$C2")"

# 29. Fresh created empty (tracker error) -> kept
mk N733-5 done "$C1"
assert_eq "empty fresh created kept" "" "$(n1_memory_reuse_check "$M/N733-5" "$UNREL" "")"

# 30. Unparsable created on either side -> kept
mk N733-6 done "$C1"
assert_eq "unparsable fresh created kept" "" "$(n1_memory_reuse_check "$M/N733-6" "$UNREL" "not a date")"
mk N733-7 done "garbage"
assert_eq "unparsable stored created kept" "" "$(n1_memory_reuse_check "$M/N733-7" "$UNREL" "$C2")"

# 31. Lazy backfill: matching title + no stored created -> ticket_created written; hostile value never written
mk N733-8 qa
assert_eq "backfill run is not archived" "" "$(n1_memory_reuse_check "$M/N733-8" "$SAME" "$C1")"
assert_eq "backfill writes ticket_created" "$C1" "$(n1_read_frontmatter "$M/N733-8/overview.md" ticket_created)"
mk N733-9 qa
n1_memory_reuse_check "$M/N733-9" "$SAME" '2026-12-09T00:00:00Z$(touch '"$T"'/pwned2)' >/dev/null
assert_eq "hostile created not backfilled" "" "$(n1_read_frontmatter "$M/N733-9/overview.md" ticket_created)"
assert_eq "hostile created not executed" "no" "$([ -e "$T/pwned2" ] && echo yes || echo no)"

# 31b. Empty fresh title is not a confirmed match: no backfill
mk N733-8b qa
n1_memory_reuse_check "$M/N733-8b" "" "$C1" >/dev/null
assert_eq "empty title not backfilled" "" "$(n1_read_frontmatter "$M/N733-8b/overview.md" ticket_created)"

# 32. Arg omitted keeps the title-only contract (intake-style callers)
mk N733-10 implementation "$C1"
assert_eq "2-arg call stays title-only" "$M/N733-10-old" "$(n1_memory_reuse_check "$M/N733-10" "$UNREL")"

# 33. _n1_created_epoch: offset forms agree, garbage yields nothing
assert_eq "epoch: +0300 and Z forms agree" "$(_n1_created_epoch "$C1")" "$(_n1_created_epoch "$C1Z")"
assert_eq "epoch: garbage is empty" "" "$(_n1_created_epoch "tomorrow")"

# 34. Wiring (N1-733): resume.md passes the fresh created file as the 3rd arg and removes it
RESUME="$REPO_ROOT/skills/n1-start/procedures/resume.md"
assert_eq "resume.md passes .fresh-created- to n1_memory_reuse_check" "1" \
    "$(grep -c 'n1_memory_reuse_check "$N1_HOME/memory/$ID" .*\.fresh-created-\$ID\.txt' "$RESUME")"
assert_eq "resume.md removes the fresh created file" "1" "$(grep -c '^rm -f .*\.fresh-created-\$ID\.txt' "$RESUME")"

# 35. In-flight archived key (N1-734): leftover branch renamed for any step, plain and with a worktree
N734="$T/repo734"; mkdir -p "$N734"
git -c user.name=t -c user.email=t@t.t init -q "$N734"
(cd "$N734" && git -c user.name=t -c user.email=t@t.t commit -q --allow-empty -m init)
git -C "$N734" branch -M main >/dev/null 2>&1 || true
mk N734-1 implementation "$C1"
git -C "$N734" branch N734-1 main
ARCH=$(n1_memory_reuse_check "$M/N734-1" "$UNREL" "$C2")
assert_eq "in-flight memory archived" "$M/N734-1-old" "$ARCH"
OUT=$(cd "$N734" && n1_archive_stale_branch N734-1 "${ARCH##*/N734-1}"); RC=$?
assert_eq "in-flight leftover branch renamed" "0:N734-1-old" "$RC:$OUT"
assert_eq "leftover name gone, -old exists" "no:yes" "$(git -C "$N734" show-ref --verify --quiet refs/heads/N734-1 && echo yes || echo no):$(git -C "$N734" show-ref --verify --quiet refs/heads/N734-1-old && echo yes || echo no)"
git -C "$N734" branch N734-2 main
WT734="$T/wt-n734-2"; git -C "$N734" worktree add -q "$WT734" N734-2
OUT=$(cd "$N734" && n1_archive_stale_branch N734-2 -old)
assert_eq "leftover worktree moved" "yes:no" "$([ -d "${WT734}-old" ] && echo yes || echo no):$([ -d "$WT734" ] && echo yes || echo no)"

# 37. Branch checked out in the main checkout: helper fails, branch intact (why resume.md guards the current branch)
git -C "$N734" checkout -q -b N734-4
set +e
OUT=$(cd "$N734" && n1_archive_stale_branch N734-4 -old 2>/dev/null); RC=$?
set -e
assert_eq "checked-out branch not renamed" "1:yes" "$RC:$(git -C "$N734" show-ref --verify --quiet refs/heads/N734-4 && echo yes || echo no)"
git -C "$N734" checkout -q main

# 38. Behavior (N1-734): run the real Archive snippet from leftover-branch.md against a temp repo
LB="$REPO_ROOT/skills/n1-start/procedures/leftover-branch.md"
awk '/^## Archive/{a=1} a&&/^```bash/{f=1;next} f&&/^```/{exit} f' "$LB" | grep -v '^source ' > "$T/archive.sh"
n1_config_val() { :; }   # no config: default branch falls back to main
git -C "$N734" update-ref refs/remotes/origin/main main
# arch <ID> <current-branch> [commit] — run the snippet in $N734 with ARCHIVED set; prints LEFTOVER
arch() {
    git -C "$N734" checkout -q -B "$2" main; [ -z "${3:-}" ] || git -C "$N734" -c user.name=t -c user.email=t@t.t commit -q --allow-empty -m old
    (cd "$N734" && N1_HOME="$T" ID="$1" ARCHIVED="$M/$1-old" bash -c "n1_config_val() { :; }; source '$REPO_ROOT/lib/memory.sh'; sed 's/<TARGET>/$1/g' '$T/archive.sh' > '$T/a.sh'; . '$T/a.sh'" | tail -1)
}
mkdir -p "$T/memory"
git -C "$N734" branch -f N734-5 main; git -C "$N734" branch -f N734-6 main
assert_eq "other branch checked out: renamed, no leftover" "LEFTOVER=:no" "$(arch N734-5 other):$([ -f "$T/memory/.leftover-branch-N734-5.txt" ] && echo yes || echo no)"
git -C "$N734" checkout -q -B on-target main
assert_eq "fresh branch on target: not a leftover" "LEFTOVER=:no" "$(arch N734-6 N734-6):$([ -f "$T/memory/.leftover-branch-N734-6.txt" ] && echo yes || echo no)"
assert_eq "branch with old commits on target: leftover current + marker" "LEFTOVER=current:current" "$(arch N734-6 N734-6 commit):$(cat "$T/memory/.leftover-branch-N734-6.txt")"
printf 'current\n' > "$T/memory/.leftover-branch-N734-7.txt"
assert_eq "stale marker cleared by a clean evaluation" "LEFTOVER=:no" "$(arch N734-7 other):$([ -f "$T/memory/.leftover-branch-N734-7.txt" ] && echo yes || echo no)"
git -C "$N734" checkout -q main

# 39. Wiring (N1-734)
TICKET_STEP="$REPO_ROOT/skills/n1-start/steps/ticket.md"
assert_eq "resume.md has no STEP case guard on the rename" "0" "$(grep -c 'case "\$STEP" in done' "$RESUME" || true)"
assert_eq "resume.md points at the Archive procedure" "yes" "$(grep -q 'leftover-branch.md § Archive' "$RESUME" && echo yes || echo no)"
assert_eq "ticket.md points at the Check procedure" "yes" "$(grep -q 'procedures/leftover-branch.md' "$TICKET_STEP" && echo yes || echo no)"
assert_eq "procedure carries the no-recommendation sentence" "yes" "$(grep -qF 'No recommendation. The options are equivalent given the available evidence; select based on team preference.' "$LB" && echo yes || echo no)"

echo; echo "Passed: $PASS  Failed: $FAIL"; [ "$FAIL" -eq 0 ]
