# Procedure: Resume

## Post-Compaction Recovery

After compaction, session-start hook injects ORCHESTRATOR STATE into `additionalContext`.

**Must:**
1. Read ORCHESTRATOR STATE — authoritative over compacted summary.
2. Use those values (tracker type, MCP prefix, worktree, step routing, loop counters, memory dir and files, open escalation, pending question file, running containers), not the compacted summary.
3. If `Task context:` non-empty: print **Gate 1** (resume variant, `procedures/output-gates.md § Gate 1`).
4. If missing: `source ~/.n1/preamble.sh` re-resolves N1_HOME; read config keys via `n1_*_val` helpers.

## Memory Check

Check if `$N1_HOME/memory/<input>/overview.md` exists.

**Exists:** read step from frontmatter.
```bash
source ~/.n1/preamble.sh
TYPE=$(n1_read_type "$N1_HOME/memory/$ID/overview.md")
```
**ID reuse check** — if `<input>` is a tracker ID and `readTicket` is configured, at any `step` (a reused key's old run can stop at `finish`, `investigation-deliverable` or any in-flight step, N1-56): fetch the ticket (error → skip) and write its title to `$N1_HOME/memory/.fresh-title-$ID.txt` and its `created` field to `$N1_HOME/memory/.fresh-created-$ID.txt` (siblings of `$N1_HOME/memory/$ID/`, so an archive can't sweep them in) via the file-write mechanism, never a shell string (untrusted text, NP-203 SEC-1).
```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/memory.sh"
STEP=$(n1_read_frontmatter "$N1_HOME/memory/$ID/overview.md" "step")
ARCHIVED=$(n1_memory_reuse_check "$N1_HOME/memory/$ID" "$(cat "$N1_HOME/memory/.fresh-title-$ID.txt")" "$(cat "$N1_HOME/memory/.fresh-created-$ID.txt" 2>/dev/null)")
rm -f "$N1_HOME/memory/.fresh-title-$ID.txt" "$N1_HOME/memory/.fresh-created-$ID.txt"
LEFTOVER=""
if [ -n "$ARCHIVED" ]; then
  if [ "$(git branch --show-current)" = "<TARGET>" ]; then LEFTOVER=current
  elif ! n1_archive_stale_branch "<TARGET>" "${ARCHIVED##*/$ID}" >/dev/null; then LEFTOVER=failed; fi
fi
[ -z "$LEFTOVER" ] || printf '%s\n' "$LEFTOVER" > "$N1_HOME/memory/.leftover-branch-$ID.txt"
echo "ARCHIVED=$ARCHIVED LEFTOVER=$LEFTOVER"
```
`<TARGET>` is the working branch for `<ID>` (as in `workspace-isolation.md`); renaming it keeps the new ticket off the old commits. Every archived run (any `step`) gets the branch/worktree rename, so the new ticket never starts on the old commits; the old worktree moves to `<path><suffix>`. `LEFTOVER=current` (the session is on `<TARGET>`: a rename would move its own checkout) or `failed` (target name taken, worktree locked, main checkout) leaves the branch and records the marker for the Workspace step. Archiving needs a title mismatch and a different `created` than overview `ticket_created` (N1-733): a retitled live ticket keeps its memory, and in-flight memory without `ticket_created` is kept (backfilled when the title matches); a finished run (`done`, `finish`, `investigation-deliverable`) without it is archived on a title mismatch alone. Non-empty `ARCHIVED`: tell the user old memory moved there, continue as **Not exists**. Empty `ARCHIVED` (including a failed archive move): resume as today. Non-empty `ARCHIVED` and empty `LEFTOVER`: if `git show-ref --verify --quiet refs/remotes/origin/<TARGET>`, add a run note: the old ticket's remote branch remains and the n1-pr push of the new `<TARGET>` is rejected until it is deleted or renamed.

Step `escalated` + non-headless: print `## Escalations`, move to `inProgress` (if `tracker.statuses.blocked` set), reset step per `procedures/autonomy-headless.md`.

Any step + non-headless + `n1_read_frontmatter "$N1_HOME/memory/$ID/overview.md" "blocked_wait"` prints `true` (an attended run stopped at a question, `procedures/attended-block.md`): move to `inProgress` (skip when `tracker.statuses.inProgress` is unset or equals `tracker.statuses.blocked`, or when the `escalated` line above already moved it; Jira: getTransitions first), best-effort (warn on error), then `n1_write_frontmatter "$N1_HOME/memory/$ID/overview.md" "blocked_wait" "false"` whatever the move outcome, then resume as usual.

Any step + headless with `N1_ORCA_RESUME=1` + `n1_read_frontmatter "$N1_HOME/memory/$ID/overview.md" "ask_wait"` prints a non-empty value (the lost session was waiting on its ask, which never sets `step` to `escalated`): if the recorded `step` is `pr`, `ci` or `done` (terminal for the queue runner poll, which would settle the row while the unanswered decision is pending), first write the latest completed step before `pr` as `step` (`ask_wait` still guards that write); then `n1_write_frontmatter "$N1_HOME/memory/$ID/overview.md" ask_wait ""` before any other write, so the Stop hook does not suppress `worker_done` for the resumed run. Then resume at the recorded step as usual; the `escalated` branch below, when it applies, re-asks and writes a new `ask_wait`.

Step `escalated` + headless with `N1_ORCA_RESUME=1` (a queue resumed this ticket in its existing worktree, N1-271; the runner's stale-step guards end with the first overview.md write, so do this before any other write. The step reset is the first overview.md write):
1. Reset `step` to the last completed step (the only reset rule `procedures/autonomy-headless.md` gives, and its text covers `N1_HEADLESS` unset). If that step is `pr`, `ci` or `done` (terminal for the queue runner poll, which would settle the row as `pr` while the child waits), write the latest completed step before `pr` instead. Do not move the tracker status yet: the ask-mode answer branch moves the ticket to `inProgress`.
2. Re-ask only the last `## Escalations` item (`## Escalations` is append-only and keeps questions already answered in ask mode). Do not rerun the escalate steps that append a line, move the ticket to blocked or release the queue tag. Go straight to the `ask` branch of `procedures/autonomy-headless.md` (write the question file, then `n1_orca_ask` when `ORCA_CHILD=yes`: on `asked:<id>` write the new `ask_wait` resume line, which replaces a stale one from the lost session, and end the turn; apply the answer when the coordinator wakes the worker). Take `step` and the question and options from the item. Set `category` from the stop list, or `none` when none matches. Set `recommended` to `""` with the standard no-recommendation rationale (the item stores no recommendation). After the answer, record it as an `[asked]` Decision Ledger row and continue at the item's step applying the answer; do not re-prompt.
3. The queue row then parks `awaiting-human`, and `/n1:n1-queue --answer <ID> <text>` reaches it. Every other headless `escalated` resume is unchanged.

`TYPE=="investigation"`: skip workspace isolation; else run `procedures/workspace-isolation.md § Workspace Decision` (`FRESH=0`). Read loop counters:
```bash
source ~/.n1/preamble.sh
n1_read_frontmatter "$N1_HOME/memory/$ID/overview.md" "qa_fix_cycle"
```
(Repeat for `tq_fix_cycle`, `review_fix_cycle`, `clean_passes`, `local_test_fix_cycle`, `ci_fix_cycle`, `pre_pr_review_cycle`.) Print Gate 1 (resume variant). Read `## Context`:
```bash
CONTEXT_SECTION=$(sed -n '/^## Context$/,/^## /{/^## Context$/d;/^## /d;p}' "$N1_HOME/memory/$ID/overview.md")
```
If empty: skip Gate 1. Else populate template from frontmatter and print.

**Not exists:** fresh start. With empty `ARCHIVED` only (a rename leaves the origin ref, which the probe would report), before creating `$N1_HOME/memory/<ID>/`, check for a leftover working branch from another ticket that used this key (N1-56):
```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/memory.sh"
B="<TARGET>"; [ "$(git branch --show-current)" = "$B" ] && B=""
n1_memory_stale_state "$N1_HOME/memory/$ID" "$B" ""
```
Output `branch`: write `branch` to `$N1_HOME/memory/.leftover-branch-$ID.txt` and tell the user `<TARGET>` already exists (locally or on origin) without memory for `<ID>`, so it may hold another ticket's commits; the Workspace step in `steps/ticket.md` stops or asks before the branch is reused. Never rename it here: a worktree may hold it. The current-branch guard skips a worktree already prepared on `<TARGET>` for this run. Then create `$N1_HOME/memory/<ID>/`.

## Loop-Counter Durability

Loop counters live in overview frontmatter (same keys as above). Increment in file as loop turns; read back on resume.

Overview is source of truth. Step writes output FIRST, then updates `step:`/checkbox LAST. Artifact writes are idempotent.

**Dependency integrity guard:**
```bash
source ~/.n1/preamble.sh
n1_verify_dependencies "$N1_HOME/memory/$ID" ticket.md analysis.md
```
Missing/empty → STOP and report.
