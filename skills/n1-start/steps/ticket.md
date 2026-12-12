> **After this step completes, IMMEDIATELY continue to the next pipeline step — do NOT write a summary message or yield to the user. (Orchestrator-only: a fork ignores this.)**

**Spawn product-analyst.** Detect mode and params. Ticket: `mode=ticket ticketId trackerMcp ticketMdPath`; add error fields if `ET_CONFIGURED`. File: `mode=file filePath ticketMdPath`. Brain dump: `mode=text content ticketMdPath`. Error tracker: `mode=error-tracker issueId issueUrl`+error fields; provisional `<ID>=sentry-<issueId>`. Always: `enrichmentEnabled` (`ticketEnrichment.enabled != false`).

**Read ownership:** the analyst reads the ticket (`jcm_getIssue`) and its links (`jcm_getIssueLinks`) and records the links in ticket.md and in its own `linked-tickets.md` record (the only blocker-check source); the orchestrator owns `jcm_getTransitions` (Tracker status) and does not repeat the analyst's link read.

Write the product-analyst's full returned text to `$N1_HOME/memory/$ID/ticket-return.md` with the file-write mechanism (never paste it into a shell command or string), then:

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/ticket-step.sh"
n1_step_begin "ticket" 1
n1_ticket_intake '<TYPE_OVERRIDE from input parsing, empty if none>'
```
Output: `TITLE=`, `LINKED_ERROR_URL=` (non-empty: linked error; the type is already `bug`), `RESOLVED_TYPE=`, `TYPE_MATCHED_BY=`, `INVESTIGATION_DETECTED=`, `ISSUE_TYPE=`, `IS_STORY=`, `ORIGINAL_STATUS=`, `VARIANT=` (`spike` for a spike ticket, else empty), `QUEUE_RUN_ID=`, `HEADLESS=`, and a `Hint:` line (relay it) when the title looks like an investigation. No `intake-result:` line: the call uses `{"title":null,"tags":[],"type":"task"}`.
**Brief:** only when QUEUE_RUN_ID is empty and HEADLESS is not 1, print the `brief:` line text from the analyst return (already in context) verbatim; print nothing in queue children, headless runs or without a `brief:` line; continue without pausing.

**Story/epic** (`ISSUE_TYPE=story` or `IS_STORY=true`): read `procedures/ticket-story.md` and follow it (Story children, convert decision, Story handoff); otherwise skip it.

`INVESTIGATION_DETECTED=true` with `VARIANT` empty, `N1_QUEUE_RUN_ID` unset and `N1_HEADLESS=1` not set: say "Interactive investigation moved: run `/n1:n1-refine <ID> --investigate`." (no tracker ID: `/n1:n1-ticket` first) and STOP before overview.md (run `source ~/.n1/preamble.sh; n1_step_end "ticket" 1 skipped '{"skip_reason":"investigation_moved"}'` first).

**ID-Final:** no memory file/branch until `<ID>` final. product-analyst writes ticket.md directly to `ticketMdPath`.

**Tracker ticket creation** (brain-dump/file/error-tracker+`jcm_createIssue`): Create without a prompt + ledger. →`jcm_createIssue` (summary/description per `<N1_ROOT>/references/ticket-tagging.md` § Resolve, then § Label after create), final `<ID>`, **Reconcile Memory ID & Branch**, assign, then the **Ticket URL** block below. Type: `<N1_ROOT>/references/ticket-scope.md` § Free-form creation.

**Ticket URL** (every run that ends with a tracker `<ID>`: `mode=ticket` or a ticket just created): before the next block, call `mcp__<trackerMcp>__jcm_getIssue` for `<ID>` and write its `url` field alone to `$N1_HOME/memory/$ID/instance-url.txt` and its `created` field alone to `$N1_HOME/memory/$ID/created.txt` with the file-write mechanism. On failure or an empty field write nothing for it. `n1_ticket_persist` turns them into `ticket_url` (`<site>/browse/<ID>`) and `ticket_created` (ID-reuse signal, N1-733).

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/ticket-step.sh"
n1_ticket_persist '<TYPE_OVERRIDE from input parsing, empty if none>'
```
Output: `TIER=` (`tier:` from the return, default `standard`), `SESSION_NAME=`, `ASSIGN_TO_CREATOR=` and `ADD_TO_SPRINT=` (used by **Add to sprint** and **Assign to creator** below). The call checks ticket.md, writes the return's signals and the overview.md frontmatter, persists the ticket context and writes `ticket_url`. Missing/empty return: compact fallback. Run `/rename <printed SESSION_NAME>`. **Create overview.md** (keep the frontmatter keys persisted above, e.g. `ticket_url`): frontmatter (ticket, tier, step, fix_cycles), heading, `## Context` (pending), `## Progress`, `## Key Decisions`, `## Escalations`. `INVESTIGATION_DETECTED=true`: investigation variant.

**Owner check** (mode=ticket only, an existing tracker ticket; after overview.md exists, before the duplicate check; also runs in a queue child, as a backstop to the runner's own planning): skip when overview.md `## Progress` has `Owner check: continued in this repo (user)`. Run `source ~/.n1/preamble.sh; n1_ticket_owner_check` and read `OWNER=`. `current`/`unresolved` → continue silently. `other` → the ticket belongs to the repo `OWNER_REPO`:
- Interactive (`N1_HEADLESS` not `1`): ask the user `Ticket <ID> belongs to repo <OWNER_REPO>` with options `Stop and print the command (Recommended)` / `Continue here`. Rationale for the recommendation (Tier 2): the ticket's acceptance criteria require the stop, and the N1-784 spawn offer already prints `/n1:n1-start <KEY>` instead of working in a mismatched repo. Stop → print `/n1:n1-start <ID>` and `OWNER_PATH` (run it from there), run `source ~/.n1/preamble.sh; n1_step_end "ticket" 1 skipped '{"skip_reason":"wrong_repo"}'`, end the run; tracker status untouched. Continue here → add the overview.md `## Progress` line `Owner check: continued in this repo (user)` and an `[asked]` ledger row (tier A, rungs `codebase`).
- Headless (`N1_HEADLESS=1`): do not ask. Follow `<N1_ROOT>/skills/n1-start/procedures/autonomy-headless.md` escalation (stop-list path), `STEP=ticket`, category=`wrong-repo` (never `none`), `QUESTION=Ticket <ID> belongs to repo <OWNER_REPO>` and `OPTIONS=continue here | Stop this ticket`. No option is recommended (an option off the stop list would be auto-taken). Use only an `<ID>` that matches `^[A-Z][A-Z0-9_]*-[0-9]+$`, and never put the title in `QUESTION`. The escalation comment adds `Resume: /n1:n1-start <ID> in <OWNER_REPO>`. Only the answer "Stop this ticket" or an escalation exit ends the run (end the step `skipped` with `wrong_repo` as above); any other answer continues.

**Duplicate check:** follow `<N1_ROOT>/references/duplicate-check.md` § Check with `CONTEXT=start`, `TEXT` = title + description from ticket.md, `SELF_ID=<ID>`, `OVERVIEW=$N1_HOME/memory/<ID>/overview.md` (cached; skipped on resume and in queue children — resolved at plan time). **Stop** → end as above (`duplicate`), then end the run as the procedure says.

**Blocker check** (mode=ticket only, an existing tracker ticket; after the duplicate check, before **Tracker status**): skip in a queue child. Read both with `printf 'QUEUE_RUN_ID=%s\nHEADLESS=%s\n' "${N1_QUEUE_RUN_ID:-}" "${N1_HEADLESS:-}"` after `source ~/.n1/preamble.sh`; the skip needs `N1_QUEUE_RUN_ID` set AND `N1_HEADLESS=1`, both (SEC-L2). Else follow `<N1_ROOT>/references/blocker-check.md` § Check with `ID=<ID>`, `CALLER=start` (its § 2 reuses only the analyst's `linked-tickets.md` record and calls `getIssueLinks` only without a valid one), then its § Report. Interactive (§ Report branch 3) → end as above (`blocked`), start the watch per `<N1_ROOT>/skills/n1-start/procedures/blocker-watch.md` unless § Workers ended the run with every open blocker covered, then end the run; headless answer **Stop this ticket** → end as above (`blocked`), then end the run; status untouched in both.

**Tracker status** (mandatory, before any analysis dispatch; interactive runs and queue children alike): `mcp__<trackerMcp>__jcm_getTransitions` → the transition to In Progress → `mcp__<trackerMcp>__jcm_transitionIssue` (skip without `trackerMcp`; warn and continue).

**Add to sprint** (only here; skip silently unless `n1_ticket_persist` printed `ADD_TO_SPRINT=yes`): call `mcp__<trackerMcp>__jcm_addToActiveSprint` with `<ID>`. `ok:true` → one overview.md `## Progress` line (`skipped` → say skipped); `ok:false` or tool error → warning line there (`reason`/`message`). Never prompt; non-fatal.

**Assign to creator** (if configured; never steal from an existing assignee): skip if `ASSIGN_TO_CREATOR` is `false`, `trackerMcp` is empty, or `mcp__<trackerMcp>__jcm_getIssue` on `<ID>` shows a non-empty assignee. Else call `mcp__<trackerMcp>__jcm_getCurrentUser` then `mcp__<trackerMcp>__jcm_editIssue` (payload per `n1-ticket/steps/02-create.md` Step 8). Failure: log to overview.md `## Progress`, continue — non-fatal.

**Workspace** (`INVESTIGATION_DETECTED=false`; after Assign, so overview.md exists for a handoff or escalation): `procedures/workspace-isolation.md § Workspace Decision` with `FRESH=1`. First `procedures/leftover-branch.md` (before `n1_workspace_decide` reuses the branch; it may stop the run). A successful handoff or Stop closes the ticket step itself and STOPs the run: skip the block below.

**Close the step** (only when the run continues):
```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/ticket-step.sh"
n1_ticket_envelope
n1_step_end "ticket" 1 success
```
