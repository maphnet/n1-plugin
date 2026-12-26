# N1 Worktree Cleanup: General Mode

Run after the N1_HOME check when no `--ticket` argument is given. Steps run in order.

## Step 1: Discover Worktrees

```bash
source ~/.n1/preamble.sh
n1_clean_worktrees
```

Each line is `<path> <branch> <owner> <present|missing>`; the main checkout is excluded. A `note - - <text>` line (`worktree with an unsafe name skipped; not listed`) means a worktree whose path or branch holds shell metacharacters or control characters was left out; print the text in the summary and never type that worktree's name into a command. `<ID>`: the last path component when it looks like a ticket id (`ABC-123`), else the first ticket id in the branch name; no id → listed as **Unknown** and never removed.

If no linked worktrees are found, note "No linked worktrees." and continue with Step 2b.

## Step 2: Classify Each Worktree

- **Stale:** directory missing. Action: `git worktree prune`.
- **Completed:** `$N1_HOME/memory/<ID>/overview.md` has `step: done` or `step: pr` AND its PR is MERGED:
  ```bash
  URL=$(awk '/^## (Pending|Finish)/{f=1;next} /^## /{f=0} f && /^pr_url:/{sub(/^pr_url:[[:space:]]*/,""); print; exit}' "$N1_HOME/memory/<ID>/overview.md")
  [ -n "$URL" ] && gh pr view "$URL" --json state -q .state
  ```
  A ticket whose PR is still open is **Active (open PR)**, never removable.
- **Abandoned:** overview exists, `step` is not `done` or `pr`, and the branch has no commit for 7+ days:
  ```bash
  source ~/.n1/preamble.sh
  n1_clean_last_commit_days "<branch>"
  ```
  It prints the days since the branch's last commit; `<branch>` is the Step 1 row's second field. No output means the name was refused: classify the worktree **Active**.
- **Active:** everything else (including Unknown). Never removed. A worktree that Step 2b lists as `nopr-worktree` is shown under Leftovers instead.

## Step 2b: Scan for Other Leftovers

```bash
source ~/.n1/preamble.sh
n1_clean_scan
```

Removes nothing (it runs a best-effort `git fetch` to compare against origin). Each line is `<kind> <id> <ref> <detail>` (tab-separated, `-` = empty):
- `nopr-worktree <ID> <path> <branch>`: clean linked worktree whose ticket finished (`step: done`) without a PR, with its HEAD already on origin/<default>.
- `empty-dir - <path> -`: empty directory inside a worktree container (a directory holding only registered worktrees and empty directories) or under the N1 worktree root.
- `stale-marker <ID> <overview> -`: overview with `## Finish` that still carries the awaiting-merge marker.
- `remote-branch - <branch> <pr-url>`: head branch of a merged PR still on origin at the merged commit; ticket-keyed name, not checked out, not the head or base of an open PR, at most 20 per run.
- `orphan-container - <container-id> <name> (project <project>, worktree <path>)`: stopped Docker container whose compose worktree directory under this repository's N1 worktree roots no longer exists. A running one appears only as a `note` and is never removed.
- `note - - <text>`: a kind that could not be scanned, or `<kind> with an unsafe name skipped; not listed` when rows of that kind were dropped because a name held shell metacharacters or control characters (the note names only the kind); print the text in the summary.

## Step 3: Present Summary and Confirm

```
N1 Worktree Status:

  Stale (directory missing):
    - <ID> (branch: <branch>)
  Completed (PR merged):
    - <ID> (branch: <branch>, <owner>)
  Leftovers (merged, safe to remove):
    - <ID> (no-PR worktree: <path>, branch: <branch>)
    - empty directory: <full path>
    - <ID> (stale awaiting-merge marker)
    - container <name> (<container-id>, deleted worktree <path>)
  Remote branches of merged PRs:
    - <branch> (<pr-url>)
  Abandoned (no activity for 7+ days):
    - <ID> (branch: <branch>, step: <step>, last commit: <N> days ago, <owner>)
  Active (in progress or open PR):
    - <ID> (branch: <branch>, step: <step>)

Removable: <N> (stale + completed + leftovers); remote branches: <M>; Abandoned listed only, never removed by n1-clean
```

List the current worktree too, marked `(current)`. If nothing is Stale, Completed, Abandoned, a Leftover or a remote branch: "Nothing to clean up." Continue with Step 6.

Run mode:

```bash
source ~/.n1/preamble.sh
{ [ "${N1_HEADLESS:-}" = 1 ] || [ -n "${N1_QUEUE_RUN_ID:-}" ]; } && echo mode:unattended || echo mode:interactive
```

- `mode:unattended` → **Autonomy gate:** select Stale and Completed without asking; this never removes Abandoned worktrees, and unattended runs never remove Leftovers or remote branches. Write a Decision Ledger row to the relevant overview.md when one exists:
  `| n1-clean | mechanical | C | [auto] | Remove merged worktrees? | Remove Stale and Completed | Select or Cancel | auto | --- |`
  Continue to Step 4 with Stale and Completed.
- `mode:interactive` → nothing has been removed yet. When Stale, Completed or Leftovers exist, ask the user:

  Remove the listed items?

  No recommendation. The options are equivalent given the available evidence; select based on team preference.
  1 — Remove the listed local items: Stale and Completed worktrees and Leftovers; works when every listed path is expected
  2 — Cancel: nothing is removed; works when a listed path is unexpected

  When remote branches are listed, ask the user separately:

  Delete the listed remote branches of merged PRs?

  No recommendation. The options are equivalent given the available evidence; select based on team preference.
  1 — Delete the listed remote branches: one `git push origin --delete` per branch; works when the merged PRs no longer need their branches
  2 — Skip: keep every remote branch; works when a listed branch is still in use

  Abandoned worktrees are never offered. Write one Decision Ledger row per answer to the relevant overview.md when one exists:
  `| n1-clean | mechanical | C | [asked] | Remove listed leftovers? | <answer> | Remove or Cancel | user | --- |`
  `| n1-clean | mechanical | C | [asked] | Delete merged remote branches? | <answer> | Delete or Skip | user | --- |`
  If every answer declines: "Nothing removed." Continue with Step 6. Otherwise continue to Step 4 with the confirmed groups only.

## Step 4: Remove

Only the groups selected in Step 3. Process the worktree that contains the current directory last: a workspace-manager removal there ends this session (its record is written first).

1. **Stale:** `git worktree prune`.
2. **Completed:** one call per entry; record its tokens:
   ```bash
   source ~/.n1/preamble.sh
   n1_clean_ticket "<ID>" general
   ```
3. **No-PR worktrees** (interactive only): one call per entry; record its tokens:
   ```bash
   source ~/.n1/preamble.sh
   n1_clean_ticket "<ID>" merged-nopr "<path>"
   ```
   `<path>` is the row's third field: only that confirmed tree is removed, and a path no longer registered as a linked worktree gives `cleanup:skipped (no-workspace)`. Extra tokens: `cleanup:skipped (<spike|no-workspace|no-base|not-done>)`. Workspace-manager worktrees are removed through the workspace manager inside the helper (`n1_orca_owns`); never remove a worktree with plain git yourself.
4. **Empty directories** (interactive only): `rmdir -- "<path>"` per entry (never `rm -r`); a directory that is no longer empty stays.
5. **Stale markers** (interactive only): one call per entry:
   ```bash
   source ~/.n1/preamble.sh
   n1_pending_clear "<overview>" && echo marker:cleared || echo marker:failed
   ```
6. **Orphan containers** (interactive only): one call per entry; never pass `-v` or `-f`, never prune. `docker rm` without `-f` refuses a container that started since the scan, so it stays:
   ```bash
   docker rm "<container-id>" >/dev/null && echo "container:removed <name>" || echo "container:kept <name>"
   ```
7. **Remote branches** (interactive, only after "Delete the listed remote branches"): one call per branch; report each result and continue after a failure:
   ```bash
   git push origin --delete "refs/heads/<branch>" && echo "remote:deleted <branch>" || echo "remote:failed <branch>"
   ```
8. Final `git worktree prune`.

## Step 5: Report

```
Cleanup complete.

  - <ID>: <tokens, e.g. worktree:removed, branch:deleted | worktree:kept (dirty), branch:kept (checked out in <path>)>
  - empty directory <path>: <removed | kept>
  - <ID> marker: <cleared | failed>
  - container <name>: <removed | kept>
  - remote <branch>: <deleted | failed>

Preserved: memory at $N1_HOME
Active worktrees: <N>
```

Continue with Step 6.

## Step 6: Settled Workspace Manager Workers

Runs after Step 5, and also when Steps 1-3 found or removed nothing. It is independent of worktrees.

```bash
source ~/.n1/preamble.sh
{ [ "${N1_HEADLESS:-}" = 1 ] || [ -n "${N1_QUEUE_RUN_ID:-}" ]; } && echo mode:unattended || echo mode:interactive
```

- `mode:unattended` → print "Workspace manager workers: skipped (unattended runs never release)" and stop. Write no ledger row.
- `mode:interactive` → list the workers. This releases nothing:

  ```bash
  source ~/.n1/preamble.sh; source "$N1_ROOT/lib/ticket-watch.sh"; source "$N1_ROOT/lib/poll.sh"
  n1_orca_workers_report
  ```

  Output lines are tab-separated:
  - `skip <reason>`: print "Workspace manager workers: skipped (<reason>)" and stop. This covers no workspace manager, missing tracker helpers and an unreadable or incomplete worker list, terminal list or memory report.
  - `<dispatch> <workspace> <idle_min> <mem_bytes> <ticket_status> <ask> <preselect>`: one settled worker (succeeded, failed, stopped or abandoned) whose terminal is still open. `workspace` `?` = unsafe name, `idle_min` -1 = unknown, `ticket_status` `unknown` = no ticket key or tracker unreadable. `ask` is `yes` (an unanswered question or escalation from that worker), `no` (at least one message from the worker and every question answered by a later message addressed to that worker) or `unknown`. `preselect` 1 = its ticket is Done, `ask` is `no` and an N1 pipeline run exists for the ticket (an overview file found), else 0.
  - `total <mem_bytes> <rows>`: always the last line.

  With zero rows print "No settled workspace manager workers with open terminals." and stop. Otherwise print, with memory in MB (bytes / 1048576, one decimal) and idle as minutes under 60, else hours (`?` for -1):

  ```
  Workspace manager workers (settled, terminal open):

    # | Dispatch | Workspace | Idle | Memory | Ticket status | Unanswered ask | Pre-selected
    1 | <dispatch> | <workspace> | <idle> | <MB> MB | <ticket_status> | <yes|no|unknown> | <yes|no>

  Total memory: <total MB> MB across <rows> workers
  ```

  When at least one row is pre-selected, ask the user:

  Release the listed workers?

  1 — Release the pre-selected rows (Recommended): each has a Done ticket, no unanswered ask and an N1 pipeline run (`preselect` column of n1_orca_workers_report)
  2 — Release the rows I name: works when a row that is not pre-selected is finished anyway; ask for the table numbers
  3 — Skip: works when a listed worker is still needed

  When no row is pre-selected, ask the user:

  Release the listed workers?

  No recommendation. The options are equivalent given the available evidence; select based on team preference.
  1 — Release the rows I name: works when a listed worker is finished anyway; ask for the table numbers
  2 — Skip: works when every listed worker is still needed

  A row with `ask` `yes` or `unknown` is released only when the user names its number. Write one Decision Ledger row to the relevant overview.md when one exists:
  `| n1-clean | mechanical | C | [asked] | Release listed workspace manager workers? | <answer> | Release pre-selected, Release named, Skip | user | --- |`

  Release: one call per confirmed row, with the dispatch from the report line; continue after a failure:

  ```bash
  source ~/.n1/preamble.sh
  echo "worker:$(n1_orca_release_receipt "<dispatch>") <dispatch>"
  ```

  Report each row as `released` (the release was accepted; the terminal may close later), `release_unknown (not retried)` or `failed`. Releases go only through `n1_orca_release_receipt`, which never retries and never closes a terminal itself.
