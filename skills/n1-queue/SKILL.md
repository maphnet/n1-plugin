---
name: n1-queue
description: "Use when a batch of tracker tickets tagged for unattended work should run through the pipeline one after another; children stop after PR + CI and never merge unless autonomy.fullAuto and finishWork.mergeOnFinish are both true; in a story queue, or a list/tag queue of 2+ tickets with merge off, the runner merges green, reviewed children into the integration branch. Usage: /n1:n1-queue [<ticket|url>...] [--tag <tag>] [--story <ID>] [--goal <text>] [--plan] [--run <queue-id>] [--dry-run] [--status [<id>]] [--watch [<id>]] [--answer <ticket> <text>] [--retry <ticket>] [--add [<id>] <ticket|url>...] [--stop [<id>]] [--close [<id>]] [--discard <id>]"
argument-hint: "[<ticket|url>...] [--tag <tag>] [--story <ID>] [--goal <text>] [--plan] [--run <queue-id>] [--dry-run] [--status [<id>]] [--watch [<id>]] [--answer <ticket> <text>] [--retry <ticket>] [--add [<id>] <ticket|url>...] [--stop [<id>]] [--close [<id>]] [--discard <id>]"
---

# N1 Queue

**Host vocabulary:** "ask the user" / "user prompt" means the host's question mechanism from the HOST ROUTING block in session context. "Dispatch persona `<name>`" and "invoke skill `<x>`" likewise follow HOST ROUTING.

Launches a batch of tracker tickets through `n1-start` sequentially via a background bash runner. Each ticket stops after PR + CI unless `autonomy.fullAuto` and `finishWork.mergeOnFinish` are both true, in which case the runner chains `n1-finish` (merge at the reviewed pin); N1 never merges otherwise, and a held ticket starts once the user merges its blocker's PR. In a story queue (`--story`) the runner itself merges each green, reviewed child PR into `story/<STORY_ID>` at the reviewed head (no fullAuto needed) and releases held tickets from it. The skill plans (intake, preview, plan-time decisions) and persists the plan to `queue.md`; the runner (`scripts/n1-queue-run.sh`) handles execution. Bare `n1-queue` plans then runs (one Start prompt between); `--plan` saves the plan, then the preview offers Save plan (stop) or Save and start (launch, same as bare Start); `--run <queue-id>` executes a saved plan or resumes an interrupted run; `--dry-run` prints the plan and persists nothing.

**Announce at start:** "I'm using the n1-queue skill to process queue <QUEUE_ID>."

## Preamble

```bash
source ~/.n1/preamble.sh
[ -n "$N1_HOME" ] && echo "N1_HOME=$N1_HOME" || echo N1_NOT_CONFIGURED
source "$N1_ROOT/lib/queue.sh"
```

If the output shows `N1_NOT_CONFIGURED`: "N1 is not configured for this project. Run `/n1:n1-init` to set it up." **STOP.**

## Input

Parse arguments: bare ticket IDs/URLs (list mode), `--tag <tag>` (tag mode), `--story <ID>` (story mode: a Story's subtasks, or for a Jira Epic each child's Sub-tasks; accept tracker URLs via `n1_extract_ticket_from_url`), `--goal "<text>"` (goal mode: rank To Do tickets, user approves; no input, prose only or no text uses the default goal in steps/goal.md), `--plan` (plan and save; the preview then offers Save plan (stop) or Save and start (launch, same as bare Start)), `--run <queue-id>` (execute a saved plan), `--dry-run` (wins over `--plan`), `--status [<id>]`, `--watch [<id>]`, --add [<id>] <ticket|url>..., --answer <ticket> <text>, --retry <ticket>, --stop [<id>], --close [<id>], --discard <id>.

`QUEUE_ID` = the `--run` argument (under `--stop`/`--close`, its `<id>` argument when given); it must match `^[A-Za-z0-9][A-Za-z0-9._-]*$`; otherwise print "Invalid queue id: <id>." **STOP.** `QUEUE_DIR="$N1_HOME/queue/$QUEUE_ID"`. Plan paths set both in step 2.

## Tracker gate

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/queue.sh"
TRACKER_MCP=$(n1_config_val '.tracker.mcp'); TRACKER_TYPE=$(n1_config_val '.tracker.type')
SEARCH_OP=$(n1_config_val '.tracker.operations.search'); READ_OP=$(n1_config_val '.tracker.operations.readTicket')
COMMENT_OP=$(n1_config_val '.tracker.operations.addComment'); GET_COMMENTS_OP=$(n1_config_val '.tracker.operations.getComments')
LINKS_OP=$(n1_config_val '.tracker.operations.getIssueLinks')
BATCH_OP=$(n1_config_val '.tracker.operations.batchRead'); BATCH_MCP=$(n1_config_val '.tracker.versionMcp'); BATCH_MCP=${BATCH_MCP:-$TRACKER_MCP}
PREFIX=$(n1_config_val '.tracker.prefix'); PROJECT_KEY=$(n1_config_val '.tracker.projectKey')
TODO_STATUS=$(n1_config_val '.tracker.statuses.todo'); CLOUD_ID=$(n1_config_val '.tracker.cloudId')
```
If `TRACKER_MCP` is empty: "No tracker configured. Run `/n1:n1-init`." **STOP.**

## Steps

1. **Status check.** If `--answer`: read and follow only § Answer in `<N1_ROOT>/skills/n1-queue/steps/report.md`. **STOP.** If `--retry`: read and follow `<N1_ROOT>/skills/n1-queue/steps/retry.md`. **STOP.** If `--stop`: read and follow `<N1_ROOT>/skills/n1-queue/steps/stop.md`. **STOP.** If `--close`: read and follow `<N1_ROOT>/skills/n1-queue/steps/close.md`. **STOP.** If `--discard`: read and follow `<N1_ROOT>/skills/n1-queue/steps/discard.md`. **STOP.** If `--add`: read and follow `<N1_ROOT>/skills/n1-queue/steps/add.md`. **STOP.** If `--status` or `--watch`: read and follow `<N1_ROOT>/skills/n1-queue/steps/report.md`. **STOP.**
2. **Saved plan.** If `--run <queue-id>`: read and follow `<N1_ROOT>/skills/n1-queue/steps/run.md` in full (the busy guard at the top always runs first; the saved-plan flow itself begins at § Saved plan). Skip steps 3-5. Otherwise read and follow `<N1_ROOT>/skills/n1-queue/steps/input.md` (sets `QUEUE_ID`/`QUEUE_DIR` or STOPs).
3. **INTAKE** -- read and follow `<N1_ROOT>/skills/n1-queue/steps/intake.md`. Produces the candidate list.
4. **PREVIEW** -- read and follow `<N1_ROOT>/skills/n1-queue/steps/preview.md`. `--dry-run` stops there; otherwise Plan-Resolve records plan-time decisions and the user confirms or cancels.
5. **RUN** -- read and follow `<N1_ROOT>/skills/n1-queue/steps/run.md` in full (the busy guard at the top always runs first; this path's flow begins at § Write plan). Writes queue.md (`step: planned`); `--plan` with Save plan stops there; Save and start and bare continue to § Launch, which launches the runner and ends the turn.

## Error Recovery

Transient tracker failures: retry twice with brief backoff. Anything else: report and **STOP**.
