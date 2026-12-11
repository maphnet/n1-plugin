# Step 4: Close Ticket

**Queue final PR (N1-446, N1-462):** head branch (`headRefName`) starts with `queue/` → no ticket, even when the name holds a ticket-like id. Run only the delivery gate below with `<ID>` read as `<QK>` (`03b-ssh-deploy.md` § Queue final PR), the after-deploy actions for the final PR number, and covered-close with `<QK>` as `<ID>`; skip the Hard-skip gate, runtime recovery, Move status, Add comment and Step 5. An exit that skips the ticket close (delivery pending, declined or failed) goes to Step 6 with the children open; an exit that would continue to the ticket close or Step 5 returns to `steps/07-queue-chain.md` § Close landed children instead. Step 7's cleanup deletes the local queue branch.

**Delivery gate (before anything else in this step):** follow `<N1_ROOT>/skills/n1-finish/steps/03b-ssh-deploy.md` (read at entry when `delivery.mode` is `"ssh"`). Continue below only when it says to return to Step 4; a successful delivery continues with the rest of Step 4, then Step 5 and Step 6, in this same run. It is a no-op unless `delivery.mode` is `"ssh"`.

**After-deploy actions (after the delivery gate returns; PR path only, skipped on the local-merge path):** follow `<N1_ROOT>/references/deployment-actions.md` (already read at entry; do not re-read) for the merged PR `<n>`. After a Step 1 pending-deploy resume, `<n>` is unknown; find it with `gh api "repos/{owner}/{repo}/commits/<SHA>/pulls" --jq '[.[] | select(.merged_at and .merge_commit_sha == "<SHA>")] | .[0].number // empty'` (N1-739: only the PR whose merge commit is `<SHA>`, as in `03b-ssh-deploy.md`). A failed lookup or an empty result fails closed: skip the after-deploy actions with the warning "Could not resolve the merged PR; after-deploy actions not checked." and continue below.
§ Parse with `PRS=<n>` and `OUT=$N1_HOME/scratch/deploy-actions-<n>.tsv` (`RELEASE_ROWS` stays `defer`). `deferred:0` with `unticked:0` → continue below. `fetch-failed` → warn "Could not read PR #<n>; after-deploy actions not checked." and continue below. Otherwise (`deferred:<M>` or `unticked:<N>` above 0): read `<N1_ROOT>/skills/n1-finish/references/after-deploy-actions.md` now (it is not read at entry) and follow it.

**Unresolved review findings (after the after-deploy actions, before the Hard-skip gate; both merge paths, never for a queue final PR; warn-only):** run `n1_unresolved_review_findings "$N1_HOME/memory/<ID>/review.md"` after `source ~/.n1/preamble.sh`. No output → continue. Otherwise follow `<N1_ROOT>/references/followup-filing.md` § Append (source `review`) and § File: one candidate per output line (cap 10), title = the text after the ` — `, reason = the line's `[ID] severity file:line`, no detail file and no 4th field. Findings beyond the § File budget stay unfiled in overview.md; warn with their count. A `[SEC-N]` or security-class line gets the `Security-relevant:` prefix, summary only. Any failure → warn and continue; never stop and never prompt.

**Hard-skip gate** — when it holds, skip immediately with the stated reason and go to Step 5:
- `tracker.mcp` is null → "Ticket close skipped: no tracker configured."

**Runtime recovery** — when the hard-skip gate passes but `tracker.statuses.done` is absent from config: follow `<N1_ROOT>/skills/n1-finish/references/done-status-recovery.md` (listed in `read-also:` at entry in this case) for the full detection and prompt procedure.

**When `tracker.statuses.done` was already present in config, or after successful recovery above, proceed:**

**Call batching:** make the tracker calls below in two turns, each issued in parallel. Turn 1 (read-only): `mcp__<tracker.mcp>__jcm_getTransitions`, plus `mcp__<tracker.mcp>__jcm_getIssue` (for its comments). Turn 2: the status move and `addComment` together, after rendering the comment and running its idempotency check against the Turn 1 comments. Judge each result on its own (item 3): a failed move never cancels the comment.

1. **Move status**: `mcp__<tracker.mcp>__jcm_getTransitions` → the transition whose target status equals `tracker.statuses.done` → `mcp__<tracker.mcp>__jcm_transitionIssue` with that transition ID.
   - If the ticket is already in the `done` status → skip the move silently (idempotent re-run).
2. **Add comment** via `mcp__<tracker.mcp>__jcm_addComment`, one of:
   - `"PR merged: <PR URL>"` (deploy not watched)
   - `"PR merged: <PR URL>. Deployment succeeded: <run URL>"` (deploy watched)
   - `"Merged locally into <defaultBranch>, push pending."` (local merge path)
   When the delivery step deployed, append ` Deployed via delivery.<command | steps> (<verified | not verified>).` to the chosen comment.
   Only when `POST_DEPLOY_VERIFICATION_ARTIFACT=true`, append the verification table per `<N1_ROOT>/skills/n1-finish/references/post-deploy-verification.md` § Steps 4 and 6 (read in Step 3b); otherwise omit verification details.
   Render the complete comment, including the verification table, before idempotency. Check the comments from the Turn 1 `jcm_getIssue` response and skip only when an identical full rendered comment is already present (idempotent re-run); otherwise add best-effort once.
3. Tracker failures: **warn, never block** — the merge already happened. Record the failure in the report.
4. **Queue event (N1-676):** after Turn 2, when the move succeeded or the ticket was already done, run `source ~/.n1/preamble.sh; source "$N1_ROOT/lib/queue.sh"; n1_queue_finish_event "<ID>"`. Silent and best-effort: it tells the owning queue session the ticket closed, only while that queue's runner is alive; nothing to report.

**Covered tickets (N1-528; last action of this step, before Step 5):** only when this run's delivery gate recorded `- **Delivery:** succeeded (`, read `<N1_ROOT>/skills/n1-finish/references/covered-close.md` now (it is not read at entry) and follow it with `<SHA>` (the delivered merge SHA) and this `<ID>`. Every exit of this step runs it first, including the `mode:runbook` exit (which goes to Step 6), the Hard-skip gate and the `Go to Step 5` exits of `done-status-recovery.md`.
