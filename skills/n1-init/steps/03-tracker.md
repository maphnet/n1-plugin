<!-- Purpose: Configure the jc-mcp issue tracker (or none), KB support, and assign-to-creator setting. -->

## Tracker Setup

Prompts in this step follow `<N1_ROOT>/references/question-format.md`. jc-mcp is the only tracker backend N1 supports (N1-750).

### Pre-detection gate

- **jc-mcp detected in step 02:** confirm:
  ```
  Detected Jira via jc-mcp MCP (`<JCM_SERVER>`).
  1 -- Use Jira via jc-mcp (Recommended: jc-mcp is the only tracker backend N1 supports)
  2 -- No tracker: works when N1 should run without tracker sync
  ```
  If 1 -> go to **If Jira via jc-mcp**. If 2 -> go to **If None**.
- **Not detected, or no pre-detection (targeted upgrade):** Ask: **"Set up Jira through jc-mcp? 1 — Yes (Recommended: jc-mcp is the only tracker backend N1 supports) / 2 — No tracker (works when N1 should run without tracker sync)"**. 1 -> **If Jira via jc-mcp**. 2 -> **If None**.

### If Jira via jc-mcp:

Call only `mcp__<JCM_SERVER>__jcm_*` tools on this path.

**Server:** Use the jc-mcp server name recorded by step 02 as `JCM_SERVER` (the segment between `mcp__` and `__jcm_` in the tool name; `jc-mcp` is only an example). If no `__jcm_getIssue` tool is in the tool list (load the tools if deferred, per HOST ROUTING):
1. Tell the user: "The jc-mcp MCP server is not connected or not configured."
2. Ask: **"Would you like me to help set it up? 1 — Yes (Recommended: jc-mcp was chosen above) / 2 — Skip tracker (works when tracker sync can wait)"**
3. If **1:** Guide the user through adding the jc-mcp server to their MCP settings. **CRITICAL: NEVER store, save, log, or transmit API keys, tokens, or credentials anywhere — the user must enter them directly into their own MCP configuration only.** After setup, retry detection once; when a `__jcm_getIssue` tool is now found, set `JCM_SERVER` from its prefix. If it still fails — report the error, go to **If None**.
4. If **2:** go to **If None**.

Requires jc-mcp 0.9.0 or newer (from 0.9.0 `jcm_convertIssueType`, used by n1-start to convert a childless Story to a Task, takes `issueKeys`); tell the user this minimum. The tool list does not show the server version, so this is a stated requirement, not a check.

**Project key:** Ask: **"Which Jira project key should N1 use? (e.g., PROJ; leave blank to skip tracker)"**

- Blank -> go to **If None**.
- Otherwise validate it: call `mcp__<JCM_SERVER>__jcm_listVersions` with `projectKey` set to the key. A not-found result means the key is unknown or malformed: tell the user "Project <KEY> was not found via jc-mcp." and ask again. Any other tool error (authentication, permission, timeout, server error) is not a key problem: report the error and ask **"1 — Retry / 2 — Skip tracker"**; retry repeats the call, skip goes to **If None**. Any successful result is valid, including an empty list (a project with no versions returns `[]`).

Set both `tracker.projectKey` and `tracker.prefix` from the validated key.

**Branch prefix:**

Ask: **"Use {KEY} as branch prefix? (e.g., branch name: {KEY}-123) 1 — Yes (default) / 2 — No"**

- If **1** (or enter/default): set `git.branchPattern` to `{prefix}-{id}`
- If **2**: set `git.branchPattern` to `{id}`

**Auto-detect workflow statuses:**

Detect statuses via MCP — do NOT ask the user to type status names: call `mcp__<JCM_SERVER>__jcm_searchIssues` (`jql`: `project = {KEY} ORDER BY updated DESC`, default page size; each returned issue carries its `status`), pick one issue per distinct status (up to 5), then call `mcp__<JCM_SERVER>__jcm_getTransitions` on each and union every returned issue's current status with all transition target statuses. Statuses no issue has reached yet are missed; the manual entry and **Done Fallback Picker** below cover them, and a project with no issues goes straight to manual entry.

Auto-map detected statuses to N1 workflow slots by matching common names:
- **todo**: "To Do", "Open", "New", "Backlog", "Created"
- **inProgress**: "In Progress", "In Development", "Active", "In Work"
- **codeReview**: "Code Review" — if no exact match found, fall back to the `inProgress` value (N1 uses this after PR creation; the tracker's "Review"/"QA" columns are reserved for human QA outside the orchestrator)
- **done**: "Done", "Closed", "Resolved", "Fixed", "Complete", "Completed" — if no match found, run the **Done Fallback Picker** after the main confirmation (see below)
- **blocked**: "Blocked", "On Hold", "Waiting", "Impeded" — if no match found, fall back to the `inProgress` value
- **released**: "Released", "Deployed", "Live" — if no match found, omit from config (runtime falls back to `done`)
- **deployed** (optional): not auto-detected, set manually in config (for example `QA`); empty = unset. A blocker in this status counts as done for blocker checks, and a queue ticket in it or in `released` is done-class.

Show the detected mapping for confirmation. When `done` was not auto-matched, omit it from the table:
```
Detected workflow statuses:
  todo       → To Do
  inProgress → In Progress
  codeReview → Code Review (or In Progress if no Code Review status)
  done       → Done        ← include only when a match was found
  blocked    → Blocked (or inProgress if no Blocked-equivalent status)
  released   → Released    ← include only when a match was found

Correct? 1 — Yes / 2 — No, let me specify manually
```

- If **1**: use detected values. If `done` was not matched, run the **Done Fallback Picker** below.
- If **2** or auto-detection failed entirely: ask the user for the 4 status names (todo, inProgress, codeReview, blocked) as text prompts — for `blocked`, tell the user "Leave blank to use the same value as inProgress" — then run the **Done Fallback Picker** below.

**Done Fallback Picker:**

Present all raw statuses fetched from the tracker. Sort: names matching any of ("Done", "Closed", "Resolved", "Fixed", "Complete", "Completed") — case-insensitive substring — appear first annotated `← best match`. Remaining statuses follow in their original order.

```
No status matched "done" automatically. Available statuses in your project:
1 — Closed   ← best match
2 — Resolved
3 — Won't Fix
4 — Obsolete
0 — Disable ticket closing (/n1:n1-finish will skip this step)

Which status represents a closed/resolved ticket?
```

- **Numbered pick** → set as `tracker.statuses.done`.
- **Pick 0** → omit `tracker.statuses.done` from config. Warn: "Ticket closing disabled. Re-run `/n1:n1-init` to configure it later."

No `type`, `operations`, `cloudId` or `versionMcp` keys: `lib/config.sh` resolves every jc-mcp operation (N1-749), and a value set in `tracker.operations` overrides it. Sprint add is not defaulted; when the tool list exposes `mcp__<JCM_SERVER>__jcm_addToActiveSprint` and new tickets should join the active sprint, set `tracker.operations.addToSprint` to `jcm_addToActiveSprint` in config.json by hand.

Set config (jc-mcp):
```json
{
  "tracker": {
    "mcp": "<JCM_SERVER>",
    "prefix": "<validated project key>",
    "projectKey": "<validated project key>",
    "assignToCreator": true,
    "statuses": {
      "todo": "<detected or manual>",
      "inProgress": "<detected or manual>",
      "codeReview": "<detected or inProgress fallback>",
      "done": "<detected or manual — omit key entirely when absent>",
      "blocked": "<detected or inProgress fallback>",
      "released": "<detected or omit key entirely when absent>"
    }
  }
}
```

`getChangelog` (defaulted by `lib/config.sh` for jc-mcp, N1-749) turns on the ticket watch (`skills/n1-start/procedures/ticket-watch.md`); `watch.enabled` (default true) turns it off.

`batchRead` (`jcm_getIssues`) is defaulted by `lib/config.sh` for jc-mcp (N1-749), so n1-queue goal mode reads pool descriptions in one call (`skills/n1-queue/steps/goal.md` § Batch read) unless a config value overrides it.

### If None:

Set `tracker.mcp` to `null` and skip remaining tracker setup:

```json
{
  "tracker": {
    "mcp": null
  }
}
```

## Knowledge Base Configuration

Detect KB support based on the configured tracker. Runs immediately after tracker setup.

### If Jira via jc-mcp:

jc-mcp exposes no Confluence space listing, so this step does not pick a Confluence space: set `kb.enabled: false`. Runtime KB operations, when enabled by hand, go through the `jcm_createArticle`, `jcm_getArticle` and `jcm_updateArticle` operations.

```json
{
  "kb": {
    "enabled": false
  }
}
```

### If no tracker:

Omit `kb` block entirely from config.

### On reconfiguration (n1-init re-run):

If `kb` already exists in the current config, show current state and offer:
```
Current KB configuration:
  enabled  → <true/false>
  space    → <spaceKey> (Jira only)

1 — Keep current
2 — Reconfigure
3 — Disable
```

- **1** → leave unchanged.
- **2** → re-run the detection and questions above, overwrite the block.
- **3** → set `enabled: false`. Remove `spaceId`/`spaceKey` if present.

If `kb` is absent from the current config, run the fresh-setup flow above.

## Assign to Creator Configuration

Ask whether N1 should auto-assign tickets it creates to the user running it. **Default is Yes.**

```
Auto-assign tickets N1 creates to you? 1 — Yes (default) / 2 — No
```

- **1 (Yes) or default:**
```json
{ "tracker": { "assignToCreator": true } }
```
- **2 (No):**
```json
{ "tracker": { "assignToCreator": false } }
```

Store the value on the `tracker` block (alongside `mcp`/`operations`). Skip this question entirely when `tracker.mcp` is `null` (no tracker configured).

### On reconfiguration (n1-init re-run):

If `assignToCreator` already exists on the `tracker` block, show it and offer:
```
Auto-assign created tickets to you: <true/false>
1 — Keep current
2 — Toggle
```
- **1** → leave unchanged.
- **2** → flip the boolean.

If `tracker.assignToCreator` is absent from the current config, run the fresh-setup flow above. Skip entirely when `tracker.mcp` is `null`.
