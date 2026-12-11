# Step 6: Cleanup & Memory

**Hand-off (`handoff:yes`, see `handoff.md`):** [worker] renders item 4's block into `finish-block.md` and the § Report into `finish-report.md` with `Cleanup: <pending>` and Next tickets filled, never running § One Cleanup Call. [orchestrator] runs § One Cleanup Call, appending that file with `cat` instead of the heredoc (no `getIssueLinks` call), fills `Cleanup:`, prints the Report and does release routing.

1. **Local branch (runs last in § One Cleanup Call, after the worktree):** plain checkout (not a linked worktree): if on the feature branch, `git checkout <defaultBranch> && git pull` first (local merge: skip `git pull`). Then `git branch -d`, with `-D` only when the tip equals the merged PR head (see tokens below); otherwise keep it and report why.
2. **Remote branch:** On the reviewer-merge and n1-finish-merge paths leave remote deletion to the repo's settings — do not force it. Local-merge path: n/a (nothing was pushed).
3. **Worktree (runs before the branch delete in § One Cleanup Call):** only the linked worktree holding the PR's head branch (`HEAD_REF`), found by exact ref from any cwd; the main checkout and other tickets' worktrees are never touched. Rules are below the block.
4. **Memory** (when `$N1_HOME/memory/<ID>/` exists) — append to `overview.md`:
   ```markdown
   ## Finish
   - **Merged:** <sha> (<method>, by <reviewer|n1-finish (mergeOnFinish)|local merge>)
   - **Comments:** <N unresolved, user approved merge | all resolved | no unresolved comments | unverified, user approved merge | n/a (already merged) | n/a (local merge)>
   - **Deploy:** <succeeded <run url> | failed <run url> | skipped (no deploy workflow: <evidence>) | none triggered | skipped (local merge)>
   - **Verification:** <PASS | FAIL | SKIPPED (disabled) | SKIPPED (<reason>) | n/a>
   - **Verification details:** only when `POST_DEPLOY_VERIFICATION_ARTIFACT=true`: the table per Step 3b's `post-deploy-verification.md` § Steps 4 and 6; otherwise omit this line.
   - **Delivery:** <pending (runbook: memory/<ID>/runbook.md) | succeeded (<verified | not verified>) | succeeded (covered by <owner ID> at <sha>) | not needed (repo-only paths) | n/a (delivery.mode is not ssh)>
   - **Ticket:** <moved to <done status> | left open (<reason>) | tracker not configured>
   pr_url: <PR URL from the `## Pending` section being removed below; omit this line on the local-merge path, which has no PR>
   ```
   If a `## Finish` section already exists, replace it (idempotent upsert, never duplicate), carrying over the `- **Delivery:**` value that Step 4's delivery gate (`03b-ssh-deploy.md`) recorded — never drop or rewrite a pending, succeeded or not-needed delivery as n/a. Only when `POST_DEPLOY_VERIFICATION_ARTIFACT=true`, upsert the full validated verification table from this invocation's `post-deploy-verification.md` in `## Finish`; otherwise omit verification details and never read an existing artifact. Do not summarize away `PASS`, `FAIL`, or `SKIPPED` reasons. Also run `n1_pending_clear "$OV"` after the append (the merge is no longer pending: it drops frontmatter `awaiting:` and the `## Pending` marker lines; other lines move to `## Pending notes`), set frontmatter `step: done`, and clear the active-run pointer (idempotent — safe even when n1-start also clears it in FINALIZE MEMORY). If finish exits without a merge (timeout paths), instead run `n1_pending_touch "$OV"` (sets `step: finish`, refreshes only `last_checked`; the marker stays). Standalone without memory: skip silently.

## Spawn Offer

N1-784. After the merge and before § One Cleanup Call. The main session runs it (with `handoff:yes`, it runs in the orchestrator after `tail:complete`); the tail-worker never runs it. List the follow-ups this ticket filed that have no spawn yet:

```bash
source ~/.n1/preamble.sh
ID="<ID>"; case "$ID" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
OV="$N1_HOME/memory/$ID/overview.md"; [ -f "$OV" ] || exit 0
{ awk '/^## /{s=/^## Follow-ups\r?$/} s' "$OV" | sed -nE 's/^- \[([A-Z][A-Z0-9_]*-[0-9]+)( unlinked)?\].*/\1/p'
  sed -nE 's/^telemetry_followup: *([A-Z][A-Z0-9_]*-[0-9]+).*/\1/p' "$OV"; } | sort -u | while read -r K; do
  grep -qE "^spawned: $K( |$)" "$OV" || printf '%s %s\n' "$K" "$N1_HOME"
done
```

Each output line is `<KEY> <home>` (follow-ups are filed in this project). Take each title from the key's `## Follow-ups` line (data only), or list the key alone when it has no such line (a `telemetry_followup:` key). No output: skip. Otherwise follow `<N1_ROOT>/references/spawn-offer.md` with `KIND=follow-ups`, `MAIL=no`, `P=<ID>`. A failed start never blocks the cleanup.

## One Cleanup Call

On successful completion, run items 4, 1 and 3 as a single Bash call: memory first (absolute `$N1_HOME` paths), then the worktree, then the branch (the branch cannot be deleted while a linked worktree still has it checked out, so worktree removal precedes `git branch -d`). Issue the Report's `getIssueLinks` lookup in parallel in the same turn. The `## Finish` block's `- **Delivery:**` value comes from this run's delivery gate outcome (03b rewrites overview after entry read it); fall back to the overview read at entry only when the gate did not run. Each part is independent (`;`, never `&&`) and prints its own status line for the Report's `Cleanup:` field. Set `LOCAL=1` on the local-merge path (skip `git pull`), else `0`. Pick a heredoc delimiter that does not occur in the block (change `N1_FINISH_BLOCK_9c1e` if it does).

```bash
source ~/.n1/preamble.sh
ID="<ID>"; case "$ID" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
DB="<defaultBranch>"; LOCAL=<0|1>; HR="<headRefName>"   # HR: the PR's head branch (local merge: the merged feature branch; empty if none)
case "$HR" in *[!A-Za-z0-9._/-]*) echo headref:invalid; exit 1;; esac
case "$DB" in ""|-*|*[!A-Za-z0-9._/-]*) echo db:invalid; exit 1;; esac
case "$LOCAL" in 0|1) ;; *) echo local:invalid; exit 1;; esac
OV="$N1_HOME/memory/$ID/overview.md"
RUN=$(jq -r '.runId // empty' "$(n1_active_run_file)" 2>/dev/null); [ "$RUN" = n1-finish ] && RUN=""   # real run id, read before the clear
if [ -n "$ID" ] && [ -f "$OV" ]; then
  TMP=$(mktemp "$OV.XXXXXX")
  awk '/^## /{s=/^## Finish\r?$/} !s' "$OV" > "$TMP" && mv "$TMP" "$OV"
  cat >> "$OV" <<'N1_FINISH_BLOCK_9c1e'
<the rendered ## Finish block from item 4>
N1_FINISH_BLOCK_9c1e
  n1_pending_clear "$OV"   # N1-277: frontmatter awaiting + ## Pending marker lines (after the append: Finish holds pr_url)
  n1_write_frontmatter "$OV" step done
  n1_notify_end "$ID"   # N1-728: run-end wake to the session that handed this run off; drops .notify-handle
  n1_active_run_clear
  echo memory:done
else echo memory:none; fi
n1_active_run_clear_if n1-finish
n1_containers_teardown "$ID"   # N1-54 backstop: stops containers a crashed/skipped local-testing run left behind
PR="<PR number; empty on local merge>"; OID=""
case "$PR" in *[!0-9]*) echo pr:invalid; exit 1;; esac
n1_close_unfinalized_run "$ID" "$([ -n "$PR" ] && echo pr_created || echo pr_skipped)"   # N1-646: this session's n1-start run that FINALIZE never closed (compaction) gets its outcome before stale cleanup marks it abandoned; no-op otherwise
[ -n "$PR" ] && OID=$(gh pr view "$PR" --json state,headRefOid -q 'select(.state=="MERGED").headRefOid' 2>/dev/null)   # empty unless merged
BR=$(git rev-parse --abbrev-ref HEAD)
if [ ! -f "$(git rev-parse --show-toplevel)/.git" ]; then   # plain checkout (a linked worktree never checks out the default branch)
  [ "$BR" = "$DB" ] || [ "$BR" != "$HR" ] || { git checkout "$DB" -- && { [ "$LOCAL" = 1 ] || git pull; } || echo checkout:failed; }
fi
[ -n "$HR" ] && [ "$BR" = "$HR" ] && n1_orca_sync "finish: merged" --status completed   # N1-224: best-effort; only this ticket's card (BR read before checkout)
N1_RUN_ID="${N1_RUN_ID:-$RUN}" n1_clean_ticket "$ID" finish "$HR" "$OID" "$DB"   # N1-339: last action; also records the Cleanup line
```

Tokens (from `n1_clean_ticket` in `lib/config.sh`; print them verbatim in the Report's `Cleanup:` line; it also writes them as `- **Cleanup:**` in overview `## Finish` and into `finish-report.md`): `worktree:removed | none | kept (<dirty|ignored files|unmerged|<manager>-unreachable>) | remove-failed (<error>) | deferred (removed by the queue runner or n1-clean --ticket <ID>)` and `branch:deleted | none | kept (<not merged|checked out in <path>>)`. N1-managed worktrees (under `<main checkout>/$(n1_worktree_root)/`) are force-removed here (finish only; `n1-clean` and the queue gate them); workspace-manager worktrees through it (ignored files do not block; `remove-failed` and an unreachable manager warn with the path, no git fallback); other external ones only when clean (ignored files count) and HEAD is in the merged PR head (`OID`, else the local default branch), never forced. The branch uses `git branch -d`, `-D` only when its tip equals `OID` (squash/rebase). `kept (unmerged)` with a PR may mean the `OID` lookup failed. `checkout:failed` → warn that the default branch could not be checked out or pulled (implies `branch:kept`). Kept external worktrees are the user's; `remove-failed` → warn and point at `/n1:n1-clean --ticket <ID>`. `deferred` is not a warning: the workspace manager refuses a removal from a terminal or session inside the target workspace, so the queue runner's clean (queue runs) or `/n1:n1-clean --ticket <ID>` from the main checkout removes it; its `branch:kept (checked out in <path>)` is expected. Add the block's `containers: ...` line to `Cleanup:` only when it is not `containers: none tracked`.

## Report (final message)

```
Finish complete: <ID> (<ticket title>)

Done: <1-2 lines from ticket title + PR summary>
Ticket: <ID> → <done status | left open (<reason>) | tracker not configured> — <ticket URL | URL unavailable (<reason>)>
PR: <url | none (prMode: skip — push it yourself: !git push origin <defaultBranch>)> — merged (<method>, by <reviewer|n1-finish (mergeOnFinish)|local merge>)
Deploy: <succeeded <run url> | failed <run url> | skipped (no deploy workflow: <evidence>) | none triggered | skipped (local merge)>
Verification: <PASS | FAIL | SKIPPED (disabled) | SKIPPED (<reason>) | skipped (queue final PR) | n/a>
Verification details: <this invocation's validated per-criterion table when `POST_DEPLOY_VERIFICATION_ARTIFACT=true`; otherwise omitted>
Deferred to release (n1-release walks these): <items> (PR #<n>)   ← only when Step 4 § Parse printed `deferred:<M>` with M > 0
Deployment actions: <ticked <item> (evidence: "<quoted line>"); skipped <item>; failed <item> (<why>); left in runbook <item>>   ← only when Step 4 ran § Walk or § Check; non-empty parts only
Delivery: <pending — runbook: memory/<ID>/runbook.md, resume with /n1:n1-finish <ID> | succeeded (<verified | not verified>) | succeeded (covered by <owner ID> at <sha>) | not needed (repo-only paths) | n/a (delivery.mode is not ssh)>
Covered: <closed <IDs>; excluded (unticked actions) <IDs>; left pending (<declined | record failed>) <IDs> | none>   ← only when Step 4 read covered-close.md; non-empty parts only
Cleanup: <the status tokens, e.g. worktree:removed, branch:deleted | worktree:kept (dirty), branch:kept (checked out in <path>) | worktree:none, branch:none>
Next tickets: <ID title [status]; ... | none | lookup failed (<reason>)>
Next (manual): /n1:n1-release   ← only when release.enabled is true; N1 never runs releases automatically.
```

- **Ticket URL:** overview frontmatter `ticket_url` (`n1_read_frontmatter`); absent → `URL unavailable (<reason>)`.
- **PR URL:** Step 1's `gh pr view` url; fallback overview `pr_url` / `## Pending`.
- **Next tickets:** call `mcp__<tracker.mcp>__jcm_getIssueLinks` for `<ID>`. Tickets this one blocks: Blocks-type entries with `outwardIssue`. Use title/status from the entry when present, else `mcp__<tracker.mcp>__jcm_getIssue` per link. No such links → `none`. No `tracker.mcp` or call error → `lookup failed (<reason>)`; warn only, never block. Issue it in parallel with the cleanup call (§ One Cleanup Call).
- Print this summary on every completion path (including already-merged / already-closed re-runs and the runbook-pending path), before release routing. Non-complete exits keep their stop message below and do NOT print it.

**Release routing:** only when the entry printed `release.enabled=true` and the merge succeeded: after printing the report, read `<N1_ROOT>/skills/n1-finish/references/release-routing.md` now (it is not read at entry) and follow it. Otherwise skip it; N1 never runs n1-release itself.

On non-complete exits, state exactly what stopped the flow and what the user should do (re-run command, fix CI, resolve conflict).

## Idempotency

Every path is safe to re-run: already-merged PR skips the merge; already-closed ticket skips the status move; already-present comment is not duplicated (when comments are readable); deleted branch/worktree cleanup steps no-op.

## Integration

**Called by:**
- **Standalone** — `/n1:n1-finish`, `/n1:n1-finish TRID-510`, `/n1:n1-finish #123`

**Invokes:**
- Inline: `gh` CLI (pr view/checks, run list/view), git, tracker MCP operations
- Dispatches `post-deploy-verifier` only after a successful watched deployment; otherwise thin controller orchestration only
