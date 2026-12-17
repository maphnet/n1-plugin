# Delivery Deploy (SSH)

Entered from the top of Step 4 (`04-close-ticket.md`) only, after the merge (Step 2 / 2b) and the deploy watch (Step 3). This step deploys the merged change to the project's host with the project-owned `delivery.command` (or, step by step, the ordered `delivery.steps` list), then checks the result with `delivery.verifyCommand`.

`<SHA>` below is the merge SHA from Step 2 / 2b, or `deploy_merge_sha` on a resume (Step 1). It is empty when nothing has been merged yet.

**Queue final PR (N1-462):** on the queue final PR path (`queue-key:<QK>` at entry, `<ID>` empty) read every `<ID>` in this file as `<QK>`: the pending flag, runbook and `## Finish` lines go to `memory/<QK>/`, never to `memory//`. Resume wording names `/n1:n1-finish <final PR number>` (for a `queue-` ID the runbook prints `n1-finish <final PR number>`; the entry refuses a `queue-` ID). Before the first frontmatter write, create the state:
```bash
source ~/.n1/preamble.sh
QK="<QK>"; case "$QK" in queue-*) ;; *) echo qk:invalid; exit 1;; esac
case "$QK" in *[!A-Za-z0-9_-]*) echo qk:invalid; exit 1;; esac
F="$N1_HOME/memory/$QK/overview.md"; mkdir -p "${F%/*}"; [ -f "$F" ] || printf -- '---\n---\n' > "$F"
```
Tracker comments never target `<QK>`: `steps/07-queue-chain.md` § Queue deploy sends them to each landed child. A pending, declined or failed delivery leaves the children open and goes to Step 6.

```bash
source ~/.n1/preamble.sh
A=$(n1_delivery_action); echo "delivery:$A"
PR="<n>"; SHA="<SHA>"; PM="<prMode>"   # <n>: the merged PR number; empty after a Step 1 pending-deploy resume and on the local-merge path; <prMode>: the `prMode=` value printed at entry
case "$PR" in *[!0-9]*) PR="" ;; esac
case "$SHA" in *[!0-9a-f]*) SHA="" ;; esac
if [ "$A" != none ]; then   # N1-531: repo-only check; every failure means deliver
  if [ -z "$PR" ] && [ -n "$SHA" ] && [ "$PM" != skip ]; then   # N1-695: a failed lookup is not "no PR"; N1-696: prMode skip merged locally, nothing to look up
    PR=$(gh api "repos/{owner}/{repo}/commits/$SHA/pulls" --jq '[.[] | select(.merged_at)] as $m | ([$m[] | select(.merge_commit_sha == "'"$SHA"'")] | .[0].number) // (if ($m|length) > 0 then "nomatch" else empty end)' 2>/dev/null) || echo pr-lookup:failed   # N1-533: only the PR whose merge commit is <SHA>
    case "$PR" in nomatch) echo pr-lookup:nomatch; echo pr-lookup:failed; PR="" ;; esac
  fi
  case "$PR" in *[!0-9]*) PR="" ;; esac
  echo "pr:${PR:-none}"
  case "$PR" in
    ''|*[!0-9]*) echo skip-paths:deliver ;;
    *) RAW=$(gh api "repos/{owner}/{repo}/pulls/$PR/files" --paginate --jq '.[] | [.filename, (.previous_filename // "")] | @tsv' 2>/dev/null) || RAW=""
       FILES=$(printf '%s\n' "$RAW" | tr '\t' '\n' | sed '/^$/d')
       NF=$(printf '%s\n' "$RAW" | sed '/^$/d' | wc -l | tr -d ' ')
       TOTAL=$(gh api "repos/{owner}/{repo}/pulls/$PR" --jq .changed_files 2>/dev/null)
       # the files API caps at 3000 entries: a list not proven complete delivers
       case "$TOTAL" in ''|*[!0-9]*) FILES="" ;; *) { [ "$TOTAL" -ge 3000 ] || [ "$NF" -ne "$TOTAL" ]; } && FILES="" ;; esac
       echo "skip-paths:$(printf '%s\n' "$FILES" | n1_delivery_skip)" ;;
  esac
  ID="<ID>"   # N1-826: per-child only; the queue final PR key (<QK>, queue-*) never gets the queue gate
  case "$ID" in ''|queue-*|*[!A-Za-z0-9_-]*) ID="" ;; esac
  if [ "$A" = runbook ] && [ -n "${N1_QUEUE_RUN_ID:-}" ] && [ -n "$ID" ]; then echo "queue-delivery:$(n1_delivery_queue_decide "$PR")"; fi
fi
```

- `delivery:none` means `delivery.mode` is not `"ssh"`. There is nothing to do: return to Step 4 and continue exactly as before.
- `pr-lookup:failed` (N1-695, fail closed; takes precedence over every line below, in headless, queue and attended runs, for the runbook, execute and repo-only paths alike): the merged PR for `<SHA>` could not be looked up (never printed when `prMode` is `skip`: a local merge skips the lookup), so its before-deploy actions are unknown. It may be preceded by `pr-lookup:nomatch` (N1-533): merged PRs contain `<SHA>` but none has it as its merge commit, so no PR is chosen. Run Runbook branch steps 1 and 3 with `ROWS=unknown`, then report "Could not look up the merged PR for <SHA>, so its before-deploy actions are unknown. Re-run `/n1:n1-finish <ID>`." (after `pr-lookup:nomatch`: "No merged PR has <SHA> as its merge commit, so its before-deploy actions are unknown. Re-run `/n1:n1-finish <ID>`.") Do not deploy, do not close the ticket, `deploy_pending` stays true. Skip the rest of Step 4 and Step 5 and go to Step 6. **STOP.**
- `pr:<n>` is the merged PR number: read `<n>` below as that value when it was unknown. `pr:none` with no failure means there is no merged PR: either `prMode` is `skip` (local merge, the lookup is skipped) or the lookup succeeded and no merged PR contains `<SHA>`, so there are no rows to gate.
- `delivery:execute` → run **Before deploy actions** below first, then the routing that follows (N1-695: Before deploy rows gate the deploy, not the merge).
- `skip-paths:skip` → **Repo-only skip** below. It takes precedence over both branches, in runbook and execute runs alike (queue and headless runs included).
- Otherwise (`skip-paths:deliver`): `queue-delivery:execute` → **Queue auto-delivery** below (N1-826); `delivery:runbook` → Runbook branch, but after a `queue-delivery:runbook:<reason>` line other than `runbook:not-opted-in` first run § Queue delivery event with that `<reason>` (for example `manual-actions`); `delivery:execute` → Execute branch.

## Before deploy actions (attended runs)

`delivery:execute` only. A headless run never walks: its Runbook branch lists the rows. Skip this section when Step 2 found the PR `OPEN` in this run (3.2 already walked the before rows before the merge, so a skipped row is not offered twice) or when the entry snippet printed `pr:none`. `<n>` is the `pr:` value, also after a Step 1 resume; a failed lookup never reaches this section (`pr-lookup:failed` stops above).

1. Follow `<N1_ROOT>/references/deployment-actions.md` § Parse (already read at entry; do not re-read) with `PRS=<n>` and `OUT=$N1_HOME/scratch/deploy-actions-<n>.tsv`.
   - `fetch-failed:#<n>` → run Runbook branch steps 1 and 3 (`ROWS=unknown`), then report "Could not read the PR #<n> body, so its before-deploy actions are unknown. Re-run `/n1:n1-finish <ID>`." Do not deploy. **STOP.**
   - No row with phase `before` → continue with the routing above.
2. Read `<N1_ROOT>/references/deployment-actions-rows.md` and run § Walk with `PHASE=before` and no `LATE` (the deploy has not run; `check` rows run without a prompt).
   - `WALK=aborted` → run Runbook branch steps 1 and 3 (`ROWS` = the § Parse `OUT`), then report "Deploy blocked: before-deploy actions are not complete. Re-run `/n1:n1-finish <ID>` when ready; ticked actions are not repeated." Do not deploy: the PR stays merged and `deploy_pending` stays true. **STOP.**
   - Otherwise continue with the routing above (Repo-only skip or Execute branch).

## Repo-only skip

Every file of the merged PR matches `delivery.skipPaths` (`n1_delivery_skip`, `lib/config.sh`), so nothing needs to reach the host. A gh failure, an unknown PR (the local-merge path usually has none) or any non-matching file printed `skip-paths:deliver` instead.

1. Never call the runbook helper (except in step 2's `fetch-failed` case), never run `delivery.command`, any `delivery.steps` item or `delivery.verifyCommand`, and post no deploy-pending tracker comment.
2. **Before deploy rows (N1-695):** when the merged PR `<n>` is known (the `pr:` value), follow § Parse with `PRS=<n>` and `OUT=$N1_HOME/scratch/deploy-actions-<n>.tsv` (after the attended walk above, re-run it: rows ticked there drop out). When a row with phase `before` is left (headless: any; attended: one the walk skipped or that failed), never run it:
   - Read `<N1_ROOT>/references/deployment-actions-rows.md` and run § Runbook with `ID=<ID>`, that `OUT` and `SHA=<SHA>`. It lists the rows with no delivery text and sets `deploy_pending: true`.
   - Add this line to the `## Finish` section of overview.md: `- **Delivery:** pending (runbook: memory/<ID>/runbook.md)`.
   - Report "Before-deploy actions pending for <ID>. Resume with `n1-finish <ID>` (runbook in N1 memory)." Do not close the ticket. Skip the rest of Step 4 and Step 5 and go to Step 6.

   - `fetch-failed:#<n>` (N1-695, fail closed): the rows are unknown, so do not close the ticket. Run Runbook branch steps 1 and 3 with `ROWS=unknown`, report "Could not read the PR #<n> body, so its before-deploy actions are unknown. Re-run `/n1:n1-finish <ID>`." Skip the rest of Step 4 and Step 5 and go to Step 6.

   No `before` row, or `pr:none` → step 3.
3. Clear a pending flag an earlier run may have left:
   ```bash
   source ~/.n1/preamble.sh
   case "<ID>" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
   n1_write_frontmatter "$N1_HOME/memory/<ID>/overview.md" deploy_pending false || true
   ```
4. Add this line to the `## Finish` section of overview.md: `- **Delivery:** not needed (repo-only paths)`.
5. Return to Step 4 and continue with its After-deploy actions and ticket close, then Step 5 and Step 6, in this same run.

## Runbook branch (headless runs, never executes)

Headless runs **never** run `delivery.command`, any `delivery.steps` item, or `delivery.verifyCommand`, not even to check something, and never run `ssh`, `scp` or `rsync` against the project host. The human deploys later with `n1-finish <ID>`.

1. Write the runbook and mark the ticket as deploy-pending. When the merged PR `<n>` is known (the `pr:` value), first follow `<N1_ROOT>/references/deployment-actions.md` § Parse with `PRS=<n>` and `OUT=$N1_HOME/scratch/deploy-actions-<n>.tsv` (re-run it here even after an earlier Parse: rows ticked since drop out) and set `ROWS` to that `OUT`; on `fetch-failed:#<n>` or `pr-lookup:failed`, set `ROWS=unknown` (N1-695: the runbook then carries an unticked "actions unknown" row, so `n1_delivery_covered` never reports the ticket `ok` and a covering deploy cannot close it); with `pr:none` (no merged PR), set `ROWS=""`. The runbook lists the unticked rows in deploy order: Before deploy rows, then the delivery steps and verify command, then After deploy rows (N1-695). It never runs a row: `Check:`, `Manual:` and shell rows are only listed.
   ```bash
   source ~/.n1/preamble.sh
   case "<ID>" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
   ROWS="<OUT path, unknown, or empty>"
   n1_delivery_runbook "<ID>" "<SHA>" "<FIRST>" "$ROWS"
   ```
   `<FIRST>` is empty unless the calling path names a value (N1-51). Empty keeps the saved multi-step position when it was saved for `<SHA>` (headless runs, `pr-lookup:failed`, `fetch-failed`, `WALK=aborted`); only the multi-step verify failure passes `0`, and the checkout-failed and Abort paths pass `<K>`.
2. When `tracker.mcp` is set, post a short comment via `mcp__<tracker.mcp>__jcm_addComment`: `N1: Deploy pending — resume with /n1:n1-finish <ID> (runbook in N1 memory).` Never post the runbook content or the `delivery.command`/`delivery.steps`/`delivery.verifyCommand` text itself — it may contain hosts, paths, or secrets, and the runbook is local-only. Skip the comment if an identical one is already present in the `jcm_getIssue` comments. If the tracker call fails, warn and continue; never block.
3. Add this line to the `## Finish` section of overview.md: `- **Delivery:** pending (runbook: memory/<ID>/runbook.md)`.
4. Do **not** close the ticket. Skip the rest of Step 4 and Step 5 and go to Step 6 (the runbook already lists the After deploy rows).

## Queue auto-delivery (N1-826, queue children only)

Entered only from the routing above on `queue-delivery:execute`: a queue child's chained n1-finish (`N1_QUEUE_RUN_ID` set) for a ticket `<ID>`, never the queue final PR path (`<QK>`, which keeps the headless pending rule in `steps/07-queue-chain.md`). `n1_delivery_queue_decide` (`lib/config.sh`) printed `execute`: the project opted in (`n1_delivery_queue_auto`: `delivery.queueAutoApprove` and `delivery.autoApprove` are JSON `true`, `autonomy.fullAuto` and `finishWork.mergeOnFinish` are true, delivery is a single `delivery.command`, `delivery.verifyCommand` is non-empty) and PR `<n>` has no unticked row anywhere under `## Deployment Actions`. So there is no Before deploy walk, and nobody is asked anything.

1. Run Execute branch step 1. Anything other than `multi-step:false`, a non-empty `command:` and `auto-approve:true` → run § Queue delivery event with reason `not-auto-approved`, then the Runbook branch.
2. Take the per-project deploy lock (one delivery at a time per project):
   ```bash
   source ~/.n1/preamble.sh
   n1_delivery_lock_acquire
   ```
   Anything other than a `lock:acquired` line (`lock:timeout`, no output, an error or a killed call) counts as `lock-timeout` → run § Queue delivery event with reason `lock-timeout`, then the Runbook branch. Never release a lock this run did not acquire.
3. `lock:acquired` → run Execute branch step 2 (it prints `Auto-approved: deploying <ID> (delivery.autoApprove)` with the `Command:` and `Verify:` lines and asks nothing), then steps 4 to 7; step 3 does not apply. The checkout removal snippet in step 4 releases the lock on every outcome.
4. A failed checkout or deploy (step 5) or verify (step 6): after that step's runbook, overview line and tracker comment, run § Queue delivery event with reason `deploy-failed` or `verify-failed`, then do not **STOP**: skip the rest of Step 4 and Step 5 and go to Step 6, as the Runbook branch does. The ticket stays open with `deploy_pending: true`; the queue runner merges the next rows.
5. Success (step 7) records step 7's `succeeded (verified; auto-approved)` Delivery line and continues with Step 4's ticket close.

### Queue delivery event

Best effort. The reason is a short token (`manual-actions`, `lock-timeout`, `deploy-failed`, ...), never command text:
```bash
source ~/.n1/preamble.sh
n1_delivery_queue_event "<ID>" "<reason>"
```

## Execute branch (interactive runs; queue children only via § Queue auto-delivery)

1. Read the delivery shape and the commands. Execution requires `jq` — `n1_delivery_action` already returns `runbook` (not `execute`) when `jq` is unavailable, so reaching this branch means `jq` is present and the values below are parsed safely.
   ```bash
   source ~/.n1/preamble.sh
   echo "multi-step:$(n1_delivery_is_multi_step)"
   echo "command:$(n1_config_val '.delivery.command')"
   echo "verify:$(n1_config_val '.delivery.verifyCommand')"
   echo "auto-approve:$(n1_delivery_auto_approve)"
   ```
   `multi-step:true` → go to the **Multi-step execute** section below; steps 2–7 here do not apply. Otherwise, if the command is empty, report "`delivery.mode` is \"ssh\" but `delivery.command` is empty. Set it in `$N1_HOME/config.json`." Do not close the ticket. **STOP.**
2. Ask the user unless step 1 printed `auto-approve:true`. Without `auto-approve:true` this is an unconditional gate: never auto-resolve it and never pick an option on the user's behalf. `auto-approve:true` (`n1_delivery_auto_approve`, `lib/config.sh`) means the project opted in with `delivery.autoApprove: true`, `autonomy.fullAuto` is true, delivery is a single `delivery.command` and `delivery.verifyCommand` is non-empty, in an attended run, or in a queue child entered from § Queue auto-delivery (`n1_delivery_auto_approve` also accepts `n1_delivery_queue_auto`); other queue and headless runs never reach this branch. Then do not ask: print `Auto-approved: deploying <ID> (delivery.autoApprove)` followed by the `Command:` and `Verify:` lines below, and go to step 4. Steps 4-7 run unchanged; a failed deploy or verify still writes the runbook, leaves the ticket open and stops.
   ```
   Deploy <ID> now?
   Command: <delivery.command>
   Verify:  <delivery.verifyCommand, or "none (the deploy exit code is the only check)">
   1 — Yes, deploy now
   2 — No, leave the ticket open
   ```
3. **No** → run Runbook branch steps 1–3. This records the pending deploy so that `n1-finish <ID>` resumes here without merging again. Report "Deploy skipped. Run `n1-finish <ID>` when ready." **STOP.**
4. **Yes** → deploy. Both commands run from a temporary detached checkout of `<SHA>` (never the current directory, which may be the feature worktree), so `./deploy.sh` or `rsync ./ …` ship exactly the merged revision. A checkout failure counts as a failed deploy.
   ```bash
   source ~/.n1/preamble.sh
   case "<ID>" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
   DEPLOY_DIR="${TMPDIR:-/tmp}/n1-deploy-<ID>"
   git worktree remove --force "$DEPLOY_DIR" 2>/dev/null || true
   git fetch -q origin 2>/dev/null || true
   if [ -n "<SHA>" ] && git worktree add -q --detach "$DEPLOY_DIR" "<SHA>"; then
     DEPLOY_CMD=$(n1_config_val '.delivery.command')
     OUT=$(cd "$DEPLOY_DIR" && bash -c "$DEPLOY_CMD" 2>&1); DEPLOY_EXIT=$?
   else
     OUT="Cannot check out merge SHA '<SHA>' for the deploy."; DEPLOY_EXIT=1
   fi
   mkdir -p "$N1_HOME/memory/<ID>"
   printf '%s\n' "$OUT" > "$N1_HOME/memory/<ID>/deploy-output.log"
   printf '%s\n' "$OUT" | tail -100
   echo "deploy-exit:$DEPLOY_EXIT"
   ```
   Once the deploy (and the verify, when configured) has run — on every outcome of steps 5–7, before any **STOP** — remove the checkout:
   ```bash
   source ~/.n1/preamble.sh
   case "<ID>" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
   git worktree remove --force "${TMPDIR:-/tmp}/n1-deploy-<ID>" 2>/dev/null || true
   [ -z "${N1_QUEUE_RUN_ID:-}" ] || n1_delivery_lock_release   # N1-826: only § Queue auto-delivery reaches here in a queue run
   ```
5. **Non-zero `deploy-exit`** → run Runbook branch steps 1 and 3 (writes the runbook, marks the ticket deploy-pending, and adds the `- **Delivery:** pending (runbook: memory/<ID>/runbook.md)` line to overview.md). The deploy output stays local — it is not posted to the tracker; it was written to `memory/<ID>/deploy-output.log` above (may contain host/path/secret details). If a tracker is configured, add a comment: "Deploy failed (exit <N>) for <ID>; output kept locally in N1 memory." Report the output and "Fix the cause, then re-run `n1-finish <ID>`." Do not close the ticket. **STOP.**
6. **Verify:** when `verify:` printed an empty value, record verify as `not configured` and go to step 7. Otherwise run:
   ```bash
   source ~/.n1/preamble.sh
   case "<ID>" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
   VERIFY_CMD=$(n1_config_val '.delivery.verifyCommand')
   OUT=$(cd "${TMPDIR:-/tmp}/n1-deploy-<ID>" && bash -c "$VERIFY_CMD" 2>&1); VERIFY_EXIT=$?
   mkdir -p "$N1_HOME/memory/<ID>"
   printf '%s\n' "$OUT" > "$N1_HOME/memory/<ID>/deploy-output.log"
   printf '%s\n' "$OUT" | tail -100
   echo "verify-exit:$VERIFY_EXIT"
   ```
   A non-zero `verify-exit` is handled like step 5 (same runbook + local-log + finish-line + tracker comment), with "Deploy verification failed (exit <N>) for <ID>; output kept locally in N1 memory." **STOP.**
7. **Success:** clear the pending flag and record the result:
   ```bash
   source ~/.n1/preamble.sh
   case "<ID>" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
   n1_write_frontmatter "$N1_HOME/memory/<ID>/overview.md" deploy_pending false || true
   ```
   Add this line to the `## Finish` section of overview.md: `- **Delivery:** succeeded (<verified | not verified>)`, or `- **Delivery:** succeeded (verified; auto-approved)` when step 2 skipped the question. Return to Step 4 and continue with its After-deploy actions and ticket close, then Step 5 and Step 6 (One Cleanup Call) in this same run; the finish is incomplete until Step 6 runs. Step 4's close comment gets the delivery suffix.

## Multi-step execute (interactive runs only, `delivery.steps`)

Entered from Execute branch step 1 when `multi-step:true`. The `verify:` value printed there still applies. `delivery.steps` is an ordered list. Each item follows the `references/deployment-actions.md` grammar:
- An item starting with `Manual:` is a manual step.
- An item that starts with a backtick and has exactly two backticks is a shell step.
- Anything else is a manual step.

`n1_delivery_step` classifies the item and writes a shell step's command to `deploy-step.cmd`, so the bytes shown and the bytes run are identical. Never re-type a command.

This is an unconditional gate: ask the user for every step, never auto-resolve, never pick an option on the user's behalf, and never run a step the user has not confirmed in this run.

**Cleanup:** once the walk has started, run this on every outcome before any **STOP** or return:
```bash
source ~/.n1/preamble.sh
case "<ID>" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
git worktree remove --force "${TMPDIR:-/tmp}/n1-deploy-<ID>" 2>/dev/null || true
rm -f "$N1_HOME/memory/<ID>/deploy-step.cmd"
```

1. Check out the merge SHA and find the first step. Steps run from a temporary detached checkout of `<SHA>`, as the single command does. A resumed deploy starts at `deploy_next_step`, which was recorded when an earlier walk stopped; `n1_delivery_resume` honors it only when `deploy_next_step_sha` matches `<SHA>` and the position is still inside `delivery.steps`, otherwise it resets to step 1 (N1-51).
   ```bash
   source ~/.n1/preamble.sh
   case "<ID>" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
   DEPLOY_DIR="${TMPDIR:-/tmp}/n1-deploy-<ID>"
   git worktree remove --force "$DEPLOY_DIR" 2>/dev/null || true
   git fetch -q origin 2>/dev/null || true
   mkdir -p "$N1_HOME/memory/<ID>"
   printf '== walk start at %s ==\n' "<SHA>" >> "$N1_HOME/memory/<ID>/deploy-output.log"
   n1_delivery_resume "<ID>" "<SHA>"
   if [ -n "<SHA>" ] && git worktree add -q --detach "$DEPLOY_DIR" "<SHA>"; then echo "checkout:ok"; else echo "checkout:failed"; fi
   ```
   The log is appended, never truncated, so an earlier failed step's output stays. Tell the user before the walk:
   - `resume:<N>` → "Resuming at step <N> for <ID>; steps 1 to <N-1> were offered in an earlier run."
   - `reset:<reason>` → "Saved deploy position discarded (<reason>); starting at step 1."
   - `skipped:<list>` other than `none` → "Steps skipped in an earlier run: <list>."

   On `checkout:failed`:
   - Run Cleanup.
   - Run Runbook branch steps 1 and 3, calling `n1_delivery_runbook "<ID>" "<SHA>" <K> "$ROWS"` in step 1 (use the `start:` value for `<K>`).
   - If a tracker is configured, add a comment: "Deploy failed for <ID>: cannot check out the merge SHA; nothing ran. Details kept locally in N1 memory."
   - Do not close the ticket. **STOP.**
2. Walk the steps, starting at `<K>` = the `start:` value. For each `<K>`:
   ```bash
   source ~/.n1/preamble.sh
   case "<ID>" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
   n1_delivery_step <K> "$N1_HOME/memory/<ID>/deploy-step.cmd"
   ```
   Line 1 is the kind; the remaining lines are the item text.
   - `end` with `<K>` = 0: report "`delivery.mode` is \"ssh\" but `delivery.steps` is empty. Set it in `$N1_HOME/config.json`." Run Cleanup. Do not close the ticket. **STOP.**
   - `end` with `<K>` > 0: every step has been offered. Go to step 3.
   - `shell`: show the command with `cat "$N1_HOME/memory/<ID>/deploy-step.cmd"` and never re-type it. Then ask:
     ```
     Deploy step <K+1> for <ID>: <item text>
     Command: <output of cat>
     Run this?
     1 — Yes
     2 — Skip
     3 — Abort
     ```
     On **Yes**, run:
     ```bash
     source ~/.n1/preamble.sh
     case "<ID>" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
     CMDF="$N1_HOME/memory/<ID>/deploy-step.cmd"
     OUT=$(cd "${TMPDIR:-/tmp}/n1-deploy-<ID>" && bash "$CMDF" 2>&1); STEP_EXIT=$?
     printf '== step <K+1> (exit %s) ==\n%s\n' "$STEP_EXIT" "$OUT" >> "$N1_HOME/memory/<ID>/deploy-output.log"
     printf '%s\n' "$OUT" | tail -100
     echo "step-exit:$STEP_EXIT"
     ```
     `step-exit:0` → next step (`<K+1>`). A non-zero exit → report the failure and ask `1 — Retry / 2 — Skip / 3 — Abort`. Retry runs the same snippet again (the same file, never re-typed).
   - `manual`: ask:
     ```
     Deploy step <K+1> for <ID> (manual): <item text>
     Done?
     1 — Yes, done
     2 — Skip (not done)
     3 — Abort
     ```
     **Yes, done** → next step.
   - **Skip** (including skipping a failed command) → record the step number, then go to the next step:
     ```bash
     source ~/.n1/preamble.sh
     case "<ID>" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
     n1_delivery_skipped "<ID>" <K+1>
     ```
   - **Abort** → step 5.
3. **Verify** once, after the walk. When `verify:` printed an empty value, record verify as `not configured` and go to step 4. Otherwise run:
   ```bash
   source ~/.n1/preamble.sh
   case "<ID>" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
   VERIFY_CMD=$(n1_config_val '.delivery.verifyCommand')
   OUT=$(cd "${TMPDIR:-/tmp}/n1-deploy-<ID>" && bash -c "$VERIFY_CMD" 2>&1); VERIFY_EXIT=$?
   printf '== verify (exit %s) ==\n%s\n' "$VERIFY_EXIT" "$OUT" >> "$N1_HOME/memory/<ID>/deploy-output.log"
   printf '%s\n' "$OUT" | tail -100
   echo "verify-exit:$VERIFY_EXIT"
   ```
   On a non-zero `verify-exit`:
   - Run Cleanup.
   - Run Runbook branch steps 1 and 3 with `<FIRST>` set to `0`. This resets `deploy_next_step` to 0 and clears `deploy_skipped_steps`, so a resume offers every step again.
   - If a tracker is configured, add a comment: "Deploy verification failed (exit <N>) for <ID>; output kept locally in N1 memory."
   - Report the output and "Fix the cause, then re-run `n1-finish <ID>`." Do not close the ticket. **STOP.**
4. **Success:** run Cleanup, then clear the pending state:
   ```bash
   source ~/.n1/preamble.sh
   case "<ID>" in *[!A-Za-z0-9_-]*) echo id:invalid; exit 1;; esac
   SK=$(n1_delivery_skipped "<ID>" 2>/dev/null || echo none); echo "skipped:$SK"
   n1_write_frontmatter "$N1_HOME/memory/<ID>/overview.md" deploy_pending false || true
   n1_write_frontmatter "$N1_HOME/memory/<ID>/overview.md" deploy_next_step 0 || true
   n1_write_frontmatter "$N1_HOME/memory/<ID>/overview.md" deploy_next_step_sha "" || true
   n1_write_frontmatter "$N1_HOME/memory/<ID>/overview.md" deploy_skipped_steps "" || true
   ```
   Add this line to the `## Finish` section of overview.md: `- **Delivery:** succeeded (<verified | not verified>; skipped steps: <the skipped: value>)`. The list includes steps skipped in earlier runs of this deploy. Return to Step 4 and continue with its After-deploy actions and ticket close, then Step 5 and Step 6 (One Cleanup Call) in this same run; the finish is incomplete until Step 6 runs. Step 4's close comment gets the delivery suffix.
5. **Abort at step `<K+1>`:**
   - Run Cleanup.
   - Run Runbook branch steps 1–3, calling `n1_delivery_runbook "<ID>" "<SHA>" <K> "$ROWS"` in step 1. This lists step `<K+1>` onward and records `deploy_next_step`. Step 2's comment carries no step text, and any failed step's output stays in `memory/<ID>/deploy-output.log`, kept locally in N1 memory.
   - Report which steps ran, which were skipped (the list printed by `n1_delivery_skipped "<ID>"`, which includes earlier runs; they are not offered again on resume, so do them by hand if needed), and which remain.
   - Report "Run `n1-finish <ID>` to continue from step <K+1>." Do not close the ticket. **STOP.**

## Config

| Key | Default |
|-----|---------|
| `.delivery.command` | `null` |
| `.delivery.steps` | `null` (ordered; used only when `.delivery.command` is empty) |
| `.delivery.verifyCommand` | `null` (optional post-deploy check) |
| `.delivery.autoApprove` | `false` (JSON `true` only; skips the Execute branch question when `autonomy.fullAuto` is true, delivery is a single `.delivery.command` and `.delivery.verifyCommand` is non-empty; attended runs only, never `.delivery.steps`) |
| `.delivery.queueAutoApprove` | `false` (JSON `true` only; N1-826: a queue child's chained n1-finish deploys and verifies unattended when `.delivery.autoApprove` also holds, `finishWork.mergeOnFinish` is true and the merged PR has no unticked Deployment Actions row; per child only, never the queue final PR) |
