# Step 5b: Tracker Release Operations

**Runs after Step 5 completes successfully.** First, resolve Sources C and D of the ticket discovery (sub-step 6 in Step 2) — these require the tag/release to exist.

Only runs when ALL hold:
- `tracker.mcp` is configured (not null)
- `RELEASE_TICKET_IDS` is non-empty

When any condition fails, skip to `03b-release-notes.md` (it always runs).

Per-call failures are best-effort: they warn but never block the release report. A missing tracker server is not a call failure: it is recorded as SKIPPED (see Tracker server check) and listed in the Step 9 report.

```
Warning format: "Could not <operation> for <target>: <error> -- continuing."
```

**Tracker server check:** search the tool list (load if deferred, per HOST ROUTING) for a tool whose name starts with `mcp__<tracker.mcp>__`, matching the whole prefix including both double underscores. Found: `TRACKER_UP=yes`. None found: `TRACKER_UP=no`; the server is not loaded, so make no `mcp__<tracker.mcp>__` call and record the operation as SKIPPED with the reason `tracker server <tracker.mcp> not available`. If the search itself fails or is ambiguous, use `TRACKER_UP=yes`. With `TRACKER_UP=yes`, per-call errors stay best-effort warnings. Run the check once, at whichever of 5b-1, 5b-2 or 5b-3 runs first, and reuse the result.

Record each SKIPPED line in the conversation state, echo it inline, and let Step 9 print it. `<N>` is the number of IDs in `RELEASE_TICKET_IDS`.

## 5b-0. Service name and version name

Resolve the service name and version name. A service name chosen here is persisted to `$N1_HOME/config.json` so later releases skip the prompt.

**Service name resolution:**
```bash
SERVICE=$(n1_config_val '.ticketTagging.service')
[ -z "$SERVICE" ] && SERVICE=$(basename "$(git rev-parse --show-toplevel)")
```

If `ticketTagging.service` was empty (fell back to directory name), present:
```
Service name for Jira version: "<SERVICE>"
1 — Use this
2 — Enter a different name
```

If 2: read user input and use it as `SERVICE`.

Persist to config when `ticketTagging.service` was absent:
```bash
source ~/.n1/preamble.sh
jq --arg s "$SERVICE" '.ticketTagging.service = $s' "$N1_HOME/config.json" > "$N1_HOME/config.json.tmp" && mv "$N1_HOME/config.json.tmp" "$N1_HOME/config.json"
```

Report: `"Service name saved: \"<SERVICE>\""`

**Resolve `VERSION_NAME`** (used by 5b-1 and 5b-2):
```bash
TRACKER_RELEASE_VERSION_NAME=$(n1_config_val '.release.trackerRelease.versionName')
[ -z "$TRACKER_RELEASE_VERSION_NAME" ] && TRACKER_RELEASE_VERSION_NAME="{serviceName} {version}"
VERSION_NAME=$(echo "$TRACKER_RELEASE_VERSION_NAME" | sed "s/{serviceName}/$SERVICE/g; s/{version}/$VERSION/g")
```

## 5b-1. Create & release version

Gate: run the Tracker server check. If `TRACKER_UP=no`, make no call and record `SKIPPED version <VERSION_NAME>: tracker server <tracker.mcp> not available`.

1. `mcp__<tracker.mcp>__jcm_listVersions` with `projectKey` -- check if `VERSION_NAME` already exists.
2. If not found: `mcp__<tracker.mcp>__jcm_createVersion` with `projectKey`, `name=VERSION_NAME`, `releaseDate=<today's date>`.
3. `mcp__<tracker.mcp>__jcm_releaseVersion` with `versionId` from step 1 or 2, `releaseDate=<today's date>` -- mark as released. Idempotent if already released.

Report: `"Version \"<VERSION_NAME>\" -- created and released"` or `"Version \"<VERSION_NAME>\" -- already existed, marked released"`.

## 5b-2. Set fix version on tickets

Gate: run the Tracker server check. If `TRACKER_UP=no`, make no call and record `SKIPPED fixVersion on <N> ticket(s): tracker server <tracker.mcp> not available`.

For each ticket in `RELEASE_TICKET_IDS`:

`mcp__<tracker.mcp>__jcm_editIssue` with `issueKey=<ticket>`, `update: {"fixVersions": [{"add": {"name": VERSION_NAME}}]}`.

Never pass fixVersions under `fields`: Jira ignores the add op there, and a plain `fields` list replaces the versions already on multi-service tickets. A `{ok:true}` response is not proof the version was set. If the call errors, warn `Could not set fix version for <ID>: <error> -- continuing.` and put the ID in the NOT verified set.

Idempotent: adding an already-set fix version is a no-op in Jira.

**Read-back** (runs only when the gate above passed; all calls on `tracker.mcp`): every ID in `RELEASE_TICKET_IDS` ends in exactly one of three sets: verified, NOT verified, unchecked. IDs whose jcm_editIssue call errored are already NOT verified: leave them out of the read-back. Split the remaining IDs into chunks of at most 50. For each chunk call `mcp__<tracker.mcp>__jcm_searchIssues` with JQL `key in (<chunk IDs>) AND fixVersion = "<ESCAPED_NAME>"` and `maxResults=50`, where `<ESCAPED_NAME>` is `VERSION_NAME` with each `\` replaced by `\\` and then each `"` by `\"` (escape before interpolating; the tool serializes the query).
- Intersect the returned keys with the chunk (ignore any other key). Keys in the intersection are verified. Chunk IDs not in it are missing.
- Re-run the same query once for the missing IDs only (single retry, no sleep) to allow for search index lag; again intersect the returned keys with the missing IDs, and add those to verified. IDs still missing: warn per ticket `Fix version "<VERSION_NAME>" not set on <ID>: absent after read-back -- continuing.` and put them in the NOT verified set. Do not retry further.
- If a search call (first query or retry) errors: warn once `Could not verify fix version for <IDs>: <error> -- continuing.` and put the IDs that call covered, and are not yet verified, in the unchecked set (neither verified nor failed). Do not retry.
- Never block, roll back, or set a non-zero exit.

Report: `Fix version "<VERSION_NAME>": verified on <IDs>; NOT verified on <IDs>; unchecked <IDs>` (omit an empty bucket). Only verified IDs count as set.

## 5b-3. Move tickets to released status

Gate: run the Tracker server check (reuse the result from 5b-2 when it ran). If `TRACKER_UP=no`, skip this whole sub-step, including the released-status recovery: make no call, do not ask for a status, and record `SKIPPED transition to released on <N> ticket(s): tracker server <tracker.mcp> not available`.

Resolve target status: `tracker.statuses.released`.

**Released-status recovery** — when `tracker.statuses.released` is absent:

1. Pick **one ticket** from `RELEASE_TICKET_IDS` that is currently in the `done` status (or the first ticket if none are in `done`).
2. Call `mcp__<tracker.mcp>__jcm_getTransitions` on it to get available transitions.
3. Match transition target names against: "Released", "Deployed", "Live" (case-insensitive).
4. If a match is found — present it for confirmation:
   ```
   No "released" status configured. Detected "<match>" as a post-done status.
   Use "<match>" for this release? 1 — Yes (also save to config) / 2 — No, use "<done>" instead
   ```
   - **1**: use the matched status, persist it to `tracker.statuses.released` in config.
   - **2**: fall back to `tracker.statuses.done`.
5. If no match and no `tracker.statuses.done` — skip with: `"Ticket transition skipped: no released or done status configured."`.
6. If no match but `tracker.statuses.done` exists — warn: `"No released status found — falling back to done status \"<done>\"."` and use `done`.

For each ticket in `RELEASE_TICKET_IDS`:

1. `mcp__<tracker.mcp>__jcm_getTransitions` on the ticket -- find the transition whose target status matches the resolved target.
2. If a matching transition is found: `mcp__<tracker.mcp>__jcm_transitionIssue` with that transition ID.
3. If the ticket is already in the target status -- skip silently (idempotent).
4. If no matching transition exists -- warn: `"Could not transition <ID>: no transition to '<target>' available -- continuing."`.

Report: `"<N> ticket(s) moved to \"<target>\""`.

Then continue with `03b-release-notes.md`, then `04-report.md`.
