<!-- Purpose: Detect existing configuration, handle migration, and determine setup mode (fresh/upgrade/skip). -->

## Prerequisites

Prompts in this step follow `<N1_ROOT>/references/question-format.md`.

Check if CLAUDE.md exists in the project root:
- **If missing:** Create a minimal `CLAUDE.md` with `# <project-name>` (derived from the directory name or `package.json`/`Cargo.toml`/etc. if available). Log: "Created a minimal CLAUDE.md — I'll enrich it after analyzing the repo." Continue.
- **If exists:** Continue.

### Detect Existing Configuration

Check for N1 configuration in priority order:

1. **New-format config:** Resolve N1_HOME by running `source ~/.n1/preamble.sh` followed by `source "$N1_ROOT/lib/config.sh" && n1_home`. If it returns a path, check if `$N1_HOME/config.json` exists.
   - **If exists:** First prune dead keys that no code reads (idempotent, all hosts; prints only when something was removed):
     ```bash
     source ~/.n1/preamble.sh
     CFG="$N1_HOME/config.json"
     DEAD='del(.escalation.checkpoints, .escalation.channel, .escalation.alwaysAskOn, .memory.ticketContext, .memory.decisions, .story.designStorage, .story.designPath, .story.taskSizing, .story.enabled, .story.opusFromSize, .loop.complexityTiers, .tracker.projectName, .tracker.site, .tracker.currentUser, .tracker.statuses.backlog, .codex.enabled, .codexReview.enabled, .rules.enabled, .rules.location, .estimation, .telemetry.enabled, .testCoverage.tier, .review.minCleanPasses, .ciChecks.enabled, .ciChecks.maxFixAttempts, .ciChecks.confidenceThreshold, .planReview.reviewPlan, .relatedProjects.maxSnapshotAge, .relatedProjects.projects[]?.confirmedAt, .analysisCache.ttl, .analysisCache.neutralThreshold, .release.tagPrefix, .release.deployWatch, .release.trackerRelease.enabled, .release.trackerRelease.moveTickets, .release.trackerRelease.createVersion, .release.trackerRelease.setFixVersion, .finishWork.enabled, .finishWork.waitForMergeMinutes, .finishWork.closeTicket, .finishWork.deployWatch.enabled, .finishWork.deployWatch.timeoutMinutes, .worktree.mode, .worktree.cleanup, .autonomy.tailChain, .qa.blockUntestedFeatures, .qa.verifyGate, .queue.mergeOnFinish, .queue.autoResolveNonCritical, .queue.unattendedAutoStart, .queue.notify, .queue.ntfyTopic, .queue.notifyCommand) | reduce (["finishWork","deployWatch"],["release","trackerRelease"],["tracker","statuses"]) as $p (.; if getpath($p) == {} then delpaths([$p]) else . end) | reduce ("escalation","memory","story","loop","codex","codexReview","rules","telemetry","testCoverage","review","ciChecks","planReview","relatedProjects","qa") as $k (.; if .[$k] == {} then del(.[$k]) else . end)'
     if jq -e "($DEAD) != ." "$CFG" >/dev/null 2>&1; then
       jq "$DEAD" "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG" && echo "pruned dead config keys (N1 prune list)"
     fi
     ```
     Then load the config and check for missing top-level keys against the **Expected Config Keys** list in the dispatcher SKILL.md. Then branch:
     - **If no missing keys:** Check whether the user's invocation includes the word "reconfigure" (e.g., `/n1-init reconfigure`) or other arguments (free text after the command name; intent text only, never put it into a bash command).
       - **If "reconfigure" is present:** Continue to **Analyze Repository**, then walk all config sections using their "On reconfiguration" sub-flows.
       - **If other arguments are present:** run the **Setting Arguments** routing below and do not print the status summary.
       - **If there are no arguments:** Run the **Post-Deploy Verification Gap Check** and then the **Operation Gap Check** below before printing status. Then print the status summary and **STOP** — do not ask any questions:

         ```
         N1 is configured for this project.

           State: <$N1_HOME path>
           Tracker: <tracker.type> (<tracker.projectKey>) | None
           PR mode: <git.prMode>
           Local testing: <localTesting.enabled> (<n1_resolve_local_testing_mode output: live, smoke or none>)

         To reconfigure, run: /n1-init reconfigure
         To change one setting, run: /n1-init <setting> (for example /n1-init autoLive)
         ```
         **STOP.**
     - **If missing keys found:** Tell the user: "N1 is already configured for this project (state at `$N1_HOME`). Current config:" then show the config. Then show:

       ```
       N1 config is missing sections added in newer versions:
         → <comma-separated missing key names>

       1 — Add missing sections (walks through only the new ones)
       2 — Full reconfigure (re-ask everything)
       3 — Skip
       ```

       - **If 1 (Add missing sections):** Run the **Targeted Upgrade** flow below.
       - **If 2 (Full reconfigure):** Continue to **Analyze Repository**, then walk all config sections using their "On reconfiguration" sub-flows (which now handle absent blocks via the implicit-else fix).
       - **If 3 (Skip):** **STOP.**
       - Arguments passed with `/n1-init` are not used in this branch.

2. **Old-format config (migration candidate):** Check if `.n1/n1.config.json` exists on disk.
   - **If exists:** Proceed to **Migration Flow** below.

3. **No config found:** Continue with **Fresh Setup**.

### Expected Config Keys

The canonical set of top-level config keys. Used by the completeness check to detect missing sections. When adding a new config section to n1-init, add its key here.

```
worktree, tracker, git, ticketTagging, observability,
localTesting, finishWork, release, analysisCache, autonomy, models
```

### Setting Arguments

Used when the config has no missing keys and `/n1-init` received arguments other than "reconfigure" (for example `/n1-init enable autoLive` or `/n1-init auto live`). Match the arguments case-insensitively against the keywords below as whole words or exact key names. The words "enable", "disable", "on", "off", "turn" and "set" are not keywords; they only state the user's intent inside the matched flow.

| Setting | Keywords | Flow to run |
|---|---|---|
| Local testing | `localTesting`, `autoLive`, auto live, local testing, `startCommand`, `teardownCommand`, smoke | **Local Testing Configuration** "On reconfiguration" (the menu includes the Auto live option) |
| PR mode and branches | `git`, `prMode`, pr mode, `defaultBranch`, `branchPattern` | **Git Configuration** and **PR Mode Configuration** "On reconfiguration" |
| Tracker | `tracker`, jira, youtrack, knowledge base | **Tracker Setup** (whole step; it has no reconfigure variant), then **Knowledge Base Configuration** "On reconfiguration" only when the arguments mention knowledge base |
| Assign to creator | `assignToCreator` | **Assign to Creator Configuration** "On reconfiguration" |
| Ticket tagging | `ticketTagging`, tagging | **Ticket Tagging Configuration** "On reconfiguration" |
| Observability | `observability`, logs, sentry | **Observability Configuration** "On reconfiguration" |
| Finish work | `finishWork`, `mergeOnFinish`, `postDeployVerification`, finish, merge | **Finish Work Configuration** "On reconfiguration" |
| Delivery | `delivery`, `autoApprove`, auto approve, auto deploy, ssh deploy | **Delivery (SSH deploy)** "On reconfiguration" |
| Release | `release` | **Release Configuration** "On reconfiguration" |
| Autonomy | `autonomy`, `fullAuto`, full auto | **Autonomy Configuration** "On reconfiguration" |
| Analysis cache | `analysisCache`, analysis cache | **Analysis Cache Configuration** "On reconfiguration" |
| Rules | `rules` | **Rules Configuration** "On reconfiguration" |
| Agent models | `models`, model | **Agent Model Configuration** "On reconfiguration" |
| Related projects | `relatedProjects`, related projects | **Related Projects Configuration** (whole step; it has no reconfigure variant) |

- **One or more matches:** run only the matched flows, in table order, then merge the changed keys into the existing `config.json` (preserve every other key) and show the changed settings. Do not run Analyze Repository or the other sections.
- **No match:** reply "No n1-init setting matches `<arguments>`. Settings n1-init can change:" followed by the Setting column with its key names (one line per row of the table), then **STOP** without writing config. Never say that a real config key is not an n1-init option, and never map a key to a different section than the table names (`fullAuto` is Autonomy, not Finish work).

### Targeted Upgrade

For each missing key, run that key's **fresh-setup** flow (the primary section, not the "On reconfiguration" variant). Process missing keys in the same order as the full n1-init flow:

1. `tracker` → **Tracker Setup**
2. `git` → **Git Configuration**
3. `ticketTagging` → **Ticket Tagging Configuration** (fresh-setup portion)
4. `observability` → **Observability Configuration** (fresh-setup portion)
5. `localTesting` → **Local Testing Configuration** (fresh-setup portion)
6. `finishWork` → **Finish Work Configuration** (fresh-setup portion)
7. `release` → **Release Configuration** (fresh-setup portion)
8. `analysisCache` → **Analysis Cache Configuration** (fresh-setup portion)
9. `worktree` → **Worktree Setup Detection** (silent detection, no prompt)
10. `autonomy` → **Autonomy Configuration** (fresh-setup: ask `autonomy.fullAuto`)
11. `models` → write defaults silently (see **Write Configuration and Structure** for default values)

Skip keys that are already present in the config. Preserve all existing keys and their values untouched.

After all missing sections are processed, merge results into the existing `config.json` at the top level and show the summary (same format as **Confirm**, but listing only the added sections).

### Operation Gap Check

Runs when the config has all expected top-level keys but may be missing operations added in newer versions. Only applies when `tracker.type` is `"jira"` or `"youtrack"` (skip for `"none"` or absent tracker). Skip the whole check when `TRACKER_MCP` ends in `jc-mcp`: `lib/config.sh` supplies every jc-mcp operation name (N1-749), so a jc-mcp config needs no `operations` map and nothing is backfilled. `addToSprint` stays a manual setting there.

Detect the following gaps using `jq`:

```bash
CFG="$N1_HOME/config.json"
TRACKER_TYPE=$(jq -r '.tracker.type // empty' "$CFG")
TRACKER_MCP=$(jq -r '.tracker.mcp // empty' "$CFG")
HAS_GET_ISSUE_LINKS=$(jq -r '.tracker.operations.getIssueLinks // empty' "$CFG")
HAS_VERSION_MCP=$(jq -r '.tracker.versionMcp // empty' "$CFG")
ASSIGN_TO_CREATOR=$(jq -r '.tracker.assignToCreator | if . == null then "true" else tostring end' "$CFG")
HAS_GET_USER=$(jq -r '.tracker.operations.getCurrentUser // empty' "$CFG")
HAS_ASSIGN=$(jq -r '.tracker.operations.assign // empty' "$CFG")
READ_OP=$(jq -r '.tracker.operations.readTicket // empty' "$CFG")
HAS_ADD_TO_SPRINT=$(jq -r '.tracker.operations.addToSprint // empty' "$CFG")
HAS_GET_CHANGELOG=$(jq -r '.tracker.operations.getChangelog // empty' "$CFG")
HAS_BATCH_READ=$(jq -r '.tracker.operations.batchRead // empty' "$CFG")
```

**Gap: `tracker.operations.getIssueLinks` missing**

Applies when `HAS_GET_ISSUE_LINKS` is empty and `TRACKER_TYPE` is `"jira"` or `"youtrack"`.

- **If Jira and `tracker.versionMcp` is also missing:** Inform the user:
  ```
  Config is missing tracker.operations.getIssueLinks (added in N1 3.x).
  This operation also requires tracker.versionMcp (the jc-mcp server name).
  Without it, linked-issue data will be silently omitted from story analysis.

  1 — Add getIssueLinks (I will provide my versionMcp server name)
  2 — Skip
  ```
  - **If 1:** Ask: **"What is your jc-mcp MCP server name? (e.g. jc-mcp)"**. Set `tracker.versionMcp` and `tracker.operations.getIssueLinks`:
    ```bash
    jq --arg vmcp "$VERSION_MCP" \
       '.tracker.versionMcp = $vmcp | .tracker.operations.getIssueLinks = "jcm_getIssueLinks"' \
       "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
    ```
    Log: "Added tracker.versionMcp and tracker.operations.getIssueLinks."
  - **If 2:** Continue.

- **If Jira and `tracker.versionMcp` is already present:** Inform the user:
  ```
  Config is missing tracker.operations.getIssueLinks (added in N1 3.x).
  Without it, linked-issue data will be silently omitted from story analysis.

  1 — Add getIssueLinks
  2 — Skip
  ```
  - **If 1:** Patch:
    ```bash
    jq '.tracker.operations.getIssueLinks = "jcm_getIssueLinks"' \
       "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
    ```
    Log: "Added tracker.operations.getIssueLinks."
  - **If 2:** Continue.

- **If YouTrack:** Inform the user:
  ```
  Config is missing tracker.operations.getIssueLinks (added in N1 3.x).
  Without it, linked-issue data will be silently omitted from story analysis.

  1 — Add getIssueLinks
  2 — Skip
  ```
  - **If 1:** Patch:
    ```bash
    jq '.tracker.operations.getIssueLinks = "get_issue_links"' \
       "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
    ```
    Log: "Added tracker.operations.getIssueLinks."
  - **If 2:** Continue.

**Gap: `getCurrentUser` and/or `assign` missing**

Applies when `ASSIGN_TO_CREATOR` is not `false`, `TRACKER_TYPE` is `"jira"` or `"youtrack"`, and `HAS_GET_USER` or `HAS_ASSIGN` is empty. (Without them, n1-start and n1-ticket cannot assign tickets and now print a warning.)

Infer the operation names deterministically (never guess):

| Condition | getCurrentUser | assign |
|---|---|---|
| `TRACKER_TYPE` is `youtrack` | `get_current_user` | `change_issue_assignee` |
| `TRACKER_TYPE` is `jira` and `READ_OP` starts with `jcm_` (jc-mcp) | `jcm_getCurrentUser` | `jcm_editIssue` |
| `TRACKER_TYPE` is `jira` and `READ_OP` is `getJiraIssue` (Atlassian) | `atlassianUserInfo` | `editJiraIssue` |
| anything else | cannot infer | cannot infer |

- **If a row matched:** set `G` and `A` to that row's names, list only the missing ones in `<missing>`, and inform the user:
  ```
  tracker.assignToCreator is on but the config is missing tracker.operations.<missing>.
  Without it, new and entered tickets are not assigned to you.

  1 — Add <missing> (<G> / <A>) (Recommended: assignToCreator is on, so without it tickets are not assigned to you)
  2 — Skip: works when you assign tickets by hand
  ```
  - **If 1:** Patch. Only empty or absent keys are filled; every other key and any present value is left untouched:
    ```bash
    jq --arg g "$G" --arg a "$A" \
       '.tracker.operations.getCurrentUser |= (if . == null or . == "" then $g else . end) | .tracker.operations.assign |= (if . == null or . == "" then $a else . end)' \
       "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
    ```
    Log: "Added tracker.operations.<missing>."
  - **If 2:** Continue.
- **If no row matched:** print "Config is missing tracker.operations.<missing> and cannot infer operation names; set them manually in config.json (or set tracker.assignToCreator to false)." and continue without writing.

**Gap: `tracker.operations.addToSprint` missing**

Applies when `TRACKER_TYPE` is `"jira"`, `HAS_ADD_TO_SPRINT` is empty, and the tool list (load the tool if deferred, per HOST ROUTING) exposes `mcp__<server>__jcm_addToActiveSprint`, where `<server>` is `tracker.versionMcp` else `tracker.mcp`. Not exposed → skip silently. Otherwise inform the user:
```
Config is missing tracker.operations.addToSprint.
Without it, tickets moved to In Progress are not added to the active sprint.
Kanban boards are skipped safely.

1 — Add addToSprint (jcm_addToActiveSprint) (Recommended: the tool list exposes jcm_addToActiveSprint on <server>)
2 — Skip: works when the board is Kanban or sprint membership is managed by hand
```
- **If 1:** Patch (only when empty):
  ```bash
  jq '.tracker.operations.addToSprint |= (if . == null or . == "" then "jcm_addToActiveSprint" else . end)' \
     "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
  ```
  Log: "Added tracker.operations.addToSprint."
- **If 2:** Continue.

**Gap: `tracker.operations.getChangelog` missing**

Applies when `HAS_GET_CHANGELOG` is empty. When `TRACKER_TYPE` is `"jira"` and the tool list (load the tool if deferred, per HOST ROUTING) exposes `mcp__<server>__jcm_getIssueChangelog`, where `<server>` is `tracker.versionMcp` else `tracker.mcp`, inform the user:
```
Config is missing tracker.operations.getChangelog.
Without it, the ticket watch stays off.

1 — Add getChangelog (jcm_getIssueChangelog) (Recommended: the tool list exposes jcm_getIssueChangelog on <server>)
2 — Skip: works when you do not want the ticket watch
```
- **If 1:** Patch (only when empty):
  ```bash
  jq '.tracker.operations.getChangelog |= (if . == null or . == "" then "jcm_getIssueChangelog" else . end)' \
     "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
  ```
  Log: "Added tracker.operations.getChangelog."
- **If 2:** Continue.

Otherwise print one line, no prompt, no write: `getChangelog not mapped: <reason>; ticket watch stays off.` where `<reason>` is `tool jcm_getIssueChangelog not exposed on <server>` (Jira) or `no known changelog operation for <TRACKER_TYPE>` (other trackers).

**Gap: `tracker.operations.batchRead` missing**

Applies when `TRACKER_TYPE` is `"jira"`, `HAS_BATCH_READ` is empty, and the tool list (load the tool if deferred, per HOST ROUTING) exposes `mcp__<server>__jcm_getIssues`, where `<server>` is `tracker.versionMcp` else `tracker.mcp`. Not exposed → skip silently. Otherwise inform the user:
```
Config is missing tracker.operations.batchRead.
Without it, n1-queue goal mode ranks tickets from titles only.

1 — Add batchRead (jcm_getIssues) (Recommended: the tool list exposes jcm_getIssues on <server>)
2 — Skip: works when goal mode may rank from titles only
```
- **If 1:** Patch (only when empty):
  ```bash
  jq '.tracker.operations.batchRead |= (if . == null or . == "" then "jcm_getIssues" else . end)' \
     "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
  ```
  Log: "Added tracker.operations.batchRead."
- **If 2:** Continue.

If no gaps are found, proceed silently.

### Post-Deploy Verification Gap Check

This check explicitly detects `finishWork.postDeployVerification.enabled`: `finishWork` may exist while the nested key added later is absent.

```bash
CFG="$N1_HOME/config.json"
HAS_POST_DEPLOY_VERIFICATION=$(jq -r 'if (.finishWork.postDeployVerification | type) == "object" and (.finishWork.postDeployVerification | has("enabled")) then "true" else "false" end' "$CFG")
```

When `HAS_POST_DEPLOY_VERIFICATION` is `false`, print one line, no prompt, no write: `Post-deploy verification is not configured; run /n1:n1-config to set it up. Until then the legacy fallback applies: an explicit localTesting.mode "smoke" still enables verification.`

### Migration Flow (existing `.n1/n1.config.json`)

When an old `.n1/n1.config.json` is detected:

1. Compute project name (remote URL preferred, directory name fallback — must match `n1_home()` resolution):
   ```bash
   _raw=$(basename "$(git remote get-url origin 2>/dev/null)" .git 2>/dev/null || true)
   [ -z "$_raw" ] && _raw=$(basename "$(git rev-parse --show-toplevel 2>/dev/null)" 2>/dev/null || true)
   PROJECT_NAME=$(printf '%s' "$_raw" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9._-]/-/g; s/--*/-/g; s/^-//; s/-$//')
   ```

2. Prompt:
   ```
   Found existing N1 state at .n1/ in the project root.
   N1 2.0 stores state externally at ~/.n1/<project-name>/.

   Migrate to ~/.n1/<project-name>/?
   1 — Yes, migrate
   2 — No, keep current setup (state stays in project root)
   ```

3. **If 1 (Yes — migrate):**
   a. Create the external state directory:
      ```bash
      mkdir -p "$HOME/.n1/$PROJECT_NAME/memory"
      ```
   b. Read `.n1/n1.config.json`, update it:
      - Add `"version": "2.0.0"` field
      - Remove `worktree.enabled` if present (always on in v2.0.0)
   c. Write the updated config to `$HOME/.n1/$PROJECT_NAME/config.json`
   d. Move existing memory if present:
      ```bash
      if [ -d ".n1/memory" ] && [ "$(ls -A .n1/memory 2>/dev/null)" ]; then
          cp -r .n1/memory/* "$HOME/.n1/$PROJECT_NAME/memory/" 2>/dev/null || true
      fi
      ```
   e. Remove legacy git config if present:
      ```bash
      git config --unset n1.home 2>/dev/null || true
      ```
   f. Auto-detect `worktree.setup` (see **Worktree Setup Detection** in step 02) and add to config
   g. Add `${WT_ROOT}/` to gitignore (see **`.gitignore` configuration** in step 13)
   h. Clean up the old location (the copy in step d preserved the originals):
      ```bash
      rm -rf .n1/memory .n1/n1.config.json 2>/dev/null || true
      ```
      Then optionally remove the `.n1/` directory (ask user or leave it — the `.gitignore` entry was already addressed in step 3g above)
   i. Prune any `models.<agent>` entries in the migrated config that equal the agent's frontmatter default (removes stale hardcoded values from old configs). Legacy host-keyed objects (`{"claude-code":"opus"}`) are first collapsed to their `claude-code` string (read the same way `_n1_model_override` in `lib/config.sh` reads them); any entry still not a plain string after that is dropped.
      ```bash
      source ~/.n1/preamble.sh
      CFG="$HOME/.n1/$PROJECT_NAME/config.json"
      jq '.models |= with_entries(.value |= (if type=="object" then (.["claude-code"] // empty) else . end)) | .models |= with_entries(select(.value|type=="string"))' "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
      for f in "$N1_ROOT"/agents/*.md; do a=$(basename "$f" .md)
        def=$(awk 'NR==1&&/^---$/{x=1;next} x&&/^---$/{exit} x&&/^model:/{sub(/^model:[ \t]*/,"");gsub(/\r/,"");print;exit}' "$f")
        cur=$(jq -r ".models[\"$a\"] // empty" "$CFG")
        if [ -n "$cur" ] && [ "$cur" = "$def" ]; then
          jq "del(.models[\"$a\"])" "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
          echo "pruned models.$a=$cur (equals frontmatter default)"
        fi
      done
      ```
   j. Prune dead config keys carried over from the old format (host-neutral, unlike step i's model-default comparison — runs unconditionally):
      ```bash
      source ~/.n1/preamble.sh
      CFG="$HOME/.n1/$PROJECT_NAME/config.json"
      DEAD='del(.escalation.checkpoints, .escalation.channel, .escalation.alwaysAskOn, .memory.ticketContext, .memory.decisions, .story.designStorage, .story.designPath, .story.taskSizing, .story.enabled, .story.opusFromSize, .loop.complexityTiers, .tracker.projectName, .tracker.site, .tracker.currentUser, .tracker.statuses.backlog, .codex.enabled, .codexReview.enabled, .rules.enabled, .rules.location, .estimation, .telemetry.enabled, .testCoverage.tier, .review.minCleanPasses, .ciChecks.enabled, .ciChecks.maxFixAttempts, .ciChecks.confidenceThreshold, .planReview.reviewPlan, .relatedProjects.maxSnapshotAge, .relatedProjects.projects[]?.confirmedAt, .analysisCache.ttl, .analysisCache.neutralThreshold, .release.tagPrefix, .release.deployWatch, .release.trackerRelease.enabled, .release.trackerRelease.moveTickets, .release.trackerRelease.createVersion, .release.trackerRelease.setFixVersion, .finishWork.enabled, .finishWork.waitForMergeMinutes, .finishWork.closeTicket, .finishWork.deployWatch.enabled, .finishWork.deployWatch.timeoutMinutes, .worktree.mode, .worktree.cleanup, .autonomy.tailChain, .qa.blockUntestedFeatures, .qa.verifyGate, .queue.mergeOnFinish, .queue.autoResolveNonCritical, .queue.unattendedAutoStart, .queue.notify, .queue.ntfyTopic, .queue.notifyCommand) | reduce (["finishWork","deployWatch"],["release","trackerRelease"],["tracker","statuses"]) as $p (.; if getpath($p) == {} then delpaths([$p]) else . end) | reduce ("escalation","memory","story","loop","codex","codexReview","rules","telemetry","testCoverage","review","ciChecks","planReview","relatedProjects","qa") as $k (.; if .[$k] == {} then del(.[$k]) else . end)'
      if jq -e "($DEAD) != ." "$CFG" >/dev/null 2>&1; then
        jq "$DEAD" "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG" && echo "pruned dead config keys (N1 prune list)"
      fi
      ```
   k. Report: "Migrated N1 state to `~/.n1/$PROJECT_NAME/`. Config, memory, and telemetry moved."
   l. Continue to **Analyze Repository** (skip the fresh setup sections that the migration already handled)

4. **If 2 (No — decline migration):**
   a. Rename config file in place:
      ```bash
      mv .n1/n1.config.json .n1/config.json
      ```
   b. Update the config content: add `"version": "2.0.0"` field
   c. Warn: "State will remain in the project root. Worktree isolation requires externalized state (absolute N1_HOME) — run n1-init again to migrate later."
   d. Continue to **Analyze Repository** (for CLAUDE.md enrichment and any new config fields)
