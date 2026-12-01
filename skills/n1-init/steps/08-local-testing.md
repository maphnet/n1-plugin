<!-- Purpose: Configure local end-to-end testing mode, startup detection, and teardown. -->

## Local Testing Configuration

Ask whether N1 should run local end-to-end tests after implementation and review, before creating a PR. **Default is Yes.**

```
Enable local testing?
After implementation + review, N1 can start your app locally and exercise the changed flows before creating a PR.
Requires the app to be startable from the command line.
1 — Yes (default)
2 — No
```

**If 2 (No):**
```json
{
  "localTesting": {
    "enabled": false
  }
}
```

**If 1 (Yes) or default:**

**Auto live (only when the project root has a compose file** — `compose.yaml`, `compose.yml`, `docker-compose.yaml`, or `docker-compose.yml`; reuse step 02's Consolidated Detection when available, else run `n1_compose_file "$(git rev-parse --show-toplevel)"` — `lib/config.sh`, the same helper `n1_resolve_local_testing_mode` and the session-start enable offer use — as a direct root check). If no compose file exists, do not ask and leave `autoLive` absent (defaults to `false`). Otherwise ask the user:
```
Run live Docker e2e automatically?
A compose file was detected. With auto live on, N1 starts the stack and tests live endpoints after review (an explicit live or smoke mode overrides this).
1 — Yes
2 — No (default)
```
- **1 (Yes):** write the block below — no `mode` key, since an explicit mode overrides autoLive. Skip the mode selection prompt and continue with **Startup Detection** below.
  ```json
  {
    "localTesting": {
      "enabled": true,
      "autoLive": true,
      "maxFixAttempts": 3
    }
  }
  ```
- **2 (No) or default:** write `localTesting.autoLive: false` and continue with mode selection.

Select the testing mode:
```
How should N1 test this project locally?
1 -- Live: start infrastructure + app, run tests against live endpoints (services with Docker Compose, local dev servers)
2 -- None: no live verification; the local-testing step is skipped and the PR states it was not run (libraries, CLIs, SDKs)
3 -- Smoke: skip pre-merge testing; configure post-deploy verification separately in n1-finish (cloud-native services that cannot run locally)
```

**Mode suggestion heuristic:** Before presenting, check the project:
- If Startup Detection (below) would find a match (docker-compose, Makefile with run targets, package.json with dev/start, manage.py, Procfile) -> suggest `1 -- Live (Recommended)` with reason: "Detected `<file>` -- this project appears locally runnable."
- If .github/workflows/ exists AND no startup mechanism detected -> suggest `3 -- Smoke (Recommended)` with reason: "No local startup detected but the repo has CI workflows (deploy watch is always on) -- smoke testing after deploy may be appropriate."
- Otherwise -> suggest `2 -- None (Recommended)` with reason: "No local startup mechanism detected."
- Present the suggested mode as its `(Recommended)` line with the reason above, and give each of the two other modes one line from this list: Live: works when the app and its services start locally; None: works when the QA test suite alone covers the change; Smoke: works when the service runs only after deploy. Format: `<N1_ROOT>/references/question-format.md`.

Write the selected mode. Live and Smoke write `mode`; None writes no `mode` key and `localTesting.autoLive: false` (an explicit decline, so the n1-start live-testing offer never re-asks a user who just chose None; the resolver then yields `none` unless `startCommand` makes it live):
```json
{
  "localTesting": {
    "enabled": true,
    "mode": "<live|smoke>",
    "maxFixAttempts": 3
  }
}
```

**If mode is `"live"`:** run the **Startup Detection** flow below. **If None:** skip Startup Detection (a `startCommand` would turn local testing live).
**If mode is `"smoke"`:** skip Startup Detection. Optionally ask for smoke config:
```
Optional: configure smoke verification for post-deploy testing.
1 -- Skip (configure later)
2 -- Enter smoke endpoint URL
```
- **1:** leave `smokeEndpoint` absent.
- **2:** prompt for URL, write to `localTesting.smokeEndpoint`.

### Startup Detection Heuristics

**Pre-detection gate:** If startup files were detected in step 02's Consolidated Detection, use those results instead of re-scanning the file system. Skip directly to the "If at least one file is detected" presentation block below, using the pre-detected file and suggested command.

If no pre-detection is available (targeted upgrade or reconfiguration flow), run the full heuristic scan below.

Check the project root for the following files in priority order:
`n1_detect_start_command` in `lib/config.sh` implements this table (the n1-start live-testing offer uses it); keep both in sync.

| Priority | File Pattern | Suggested startCommand | Notes |
|----------|-------------|----------------------|-------|
| 1 | `docker-compose.yml`, `docker-compose.yaml`, `compose.yml`, or `compose.yaml` | `docker compose up -d` | Most deterministic |
| 2 | `Makefile` with targets matching `^(up\|run\|serve\|start\|dev):` | `make <first matching target>` | Simple target grep |
| 3 | `package.json` with `dev` or `start` in `scripts` | `npm run dev` (prefer `dev` over `start`) | Check `dev` first |
| 4 | `manage.py` in project root | `python manage.py runserver` | Django convention |
| 5 | `Procfile` | Command from `web:` line, or `heroku local` | Extract after `web:` prefix |

Use the **highest-priority match only**. When multiple files are detected, mention the others for user awareness.

**If at least one file is detected**, present:
```
Detected <file> in project root.
Suggested start command: <command>
(Also detected: <other files>, if any)

1 — Accept
2 — Customize (enter your own command)
3 — Skip
```

- **1 (Accept):** Write suggested command to `localTesting.startCommand` in config.
- **2 (Customize):** Prompt: "Enter your start command:". Write user's input to `localTesting.startCommand`.
- **3 (Skip):** Leave `startCommand` absent.

**If no files are detected:**
```
No startup mechanism detected. You can configure `localTesting.startCommand` manually later.
```
Leave `startCommand` absent.

**After startCommand is accepted or customized (not skipped)**, offer teardown:
```
Optional: enter a teardown command for cleanup (e.g., docker compose down -v):
1 — Enter teardown command
2 — Skip
```
- **1 (Enter):** Prompt: "Enter your teardown command:". Write to `localTesting.teardownCommand`.
- **2 (Skip):** Leave `teardownCommand` absent.

### On reconfiguration (n1-init re-run):

If `localTesting` already exists in the current config, show current state and offer the menu below. Show option 6 only when `n1_compose_file "$(git rev-parse --show-toplevel)"` prints a path (a root `compose.yaml`, `compose.yml`, `docker-compose.yaml` or `docker-compose.yml`); without one, omit option 6, and when the user asked for Auto live, say: "Auto live needs a compose file in the project root." Label option 6 "Turn Auto live off" when `autoLive` is `true` and `mode` is absent; otherwise label it "Turn Auto live on". An explicit mode overrides Auto live; turning Auto live on removes `mode`.

No recommendation. The options are equivalent given the available evidence; select based on team preference.
```
Current local testing configuration:
  Enabled: <true/false>
  Mode: <current mode (live or smoke), or "(not set -- will infer from autoLive + compose file, then startCommand, else none)">
  Auto live: <current autoLive or "false">
  Start command: <current value or "(not set)">
  Teardown command: <current value or "(not set)">
  maxFixAttempts: <value>

1 — Keep current
2 — Enable
3 — Disable
4 — Change mode
5 — Reconfigure start/teardown commands
6 — Turn Auto live on
```
(With Auto live already on and no `mode`, the last line reads `6 — Turn Auto live off`.)

- **1** → leave unchanged.
- **2** → set `enabled: true`, `maxFixAttempts: 3`. If `mode` is absent and `autoLive` is not `true`, run the Auto live question and then the mode selection prompt from the fresh-setup flow. Then run the Startup Detection flow above.
- **3** → set `enabled: false`. Remove `maxFixAttempts`, `startCommand`, `teardownCommand`, `mode`, and `autoLive` keys.
- **4** → run the mode selection prompt from the fresh-setup flow. Live/Smoke: set `localTesting.mode`; None: delete `localTesting.mode`, `startCommand` and `teardownCommand` and set `localTesting.autoLive: false`. If switching to/from `"smoke"`, adjust related keys accordingly.
- **5** → run the Startup Detection flow above (regardless of enabled state).
- **6 (Turn Auto live on)** → set `enabled: true`, `autoLive: true`, keep `maxFixAttempts` (3 when absent), delete `mode`; leave `startCommand` and `teardownCommand` as they are. `n1_resolve_local_testing_mode` then returns `live` because the root compose file exists. **6 (Turn Auto live off)** → set `autoLive: false` only (no other key changes; the resolver falls back to `startCommand`, else none). Apply with the block below:

```bash
source ~/.n1/preamble.sh
CFG="$N1_HOME/config.json"
AUTO_LIVE_ON='.localTesting |= (del(.mode) + {enabled: true, autoLive: true, maxFixAttempts: (.maxFixAttempts // 3)})'
AUTO_LIVE_OFF='.localTesting.autoLive = false'
F="$AUTO_LIVE_ON"   # use "$AUTO_LIVE_OFF" for Turn Auto live off
jq "$F" "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
```

If `localTesting` is absent from the current config, run the fresh-setup flow above.
