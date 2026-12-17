<!-- Purpose: Configure finish work (merge/deploy/close), release procedure, and deployment pipeline awareness. -->

## Finish Work Configuration

Interactive runs stop at PR + CI; the human merges, then runs n1-finish to watch the deployment and close the tracker ticket. With `mergeOnFinish` on, n1-finish merges the open PR itself first, but only at the head n1-pr pinned as reviewed; a missing pin or newer head stops it and the human merges.

Only ask when a tracker is configured; without one, skip this section and leave `finishWork` as it is (a fresh config gets the 13-write-config default).

Ask:

```
Merge method?
1 — squash (default)
2 — merge
3 — rebase
```

The method applies to the n1-finish merge (`mergeOnFinish`) and the `prMode: "skip"` local merge.

Ask:

```
Let /n1:n1-finish merge the open PR?
When on, n1-finish checks CI and unresolved review threads, merges with the method above,
then watches the deployment and closes the ticket. Queued and headless runs merge only when `autonomy.fullAuto` is also true.
No recommendation. The options are equivalent given the available evidence; select based on team preference.
1 — No (default): you merge, then run /n1:n1-finish
2 — Yes
```

Ask: "Deploy workflow name to watch? (enter = watch all runs on the merge commit)"

Dev-environment access and post-deploy verification are configured with `/n1:n1-config`.

Write the block (omit `deployWatch` when the workflow name is empty). `mergeOnFinish` is a JSON boolean (`true` for **2**, `false` for **1**), never a quoted string: n1-finish treats any non-boolean value as off. `postDeployVerification` is owned by `/n1:n1-config`: keep an existing `postDeployVerification` member unchanged. When the config has none, write `{ "enabled": false }` on a fresh setup only; on reconfiguration omit the member, so the absent key keeps the legacy smoke fallback (AC6). `mergeAdmin` (JSON boolean, default absent = off; N1-845) is not asked: keep an existing member unchanged and never add it. A user who sets it to `true` makes N1's PR merges add `--admin` (bypasses required review and required checks on rulesets that list the user as bypass actor; N1 then posts an audit comment on the PR).
```json
{
  "finishWork": {
    "mergeMethod": "<from merge-method question>",
    "mergeOnFinish": <true|false from merge-on-finish question>,
    "deployWatch": {
      "workflowName": "<name>"
    },
    "postDeployVerification": <existing member, or { "enabled": false } on a fresh setup>
  }
}
```

### On reconfiguration (n1-init re-run):

If `finishWork` already exists in the current config, show current state and offer:
```
Current finish work:
  mergeMethod → <squash/merge/rebase>
  mergeOnFinish → <true/false (absent = false)>
  deployWatch.workflowName → <name/all runs>

1 — Keep current
2 — Change settings (re-ask the questions above)
```
- **1** → leave unchanged.
- **2** → re-run the questions, overwrite the block; keep an existing `postDeployVerification` member unchanged.

If `finishWork` is absent from the current config, run the fresh-setup flow above.

## Delivery (SSH deploy)

Ask whether changes reach a host after the merge, either through one deploy command or through a list of steps. This covers infra or docs repos and services deployed over SSH. **Default is No.**

```
Does this project deploy to a host after merge (SSH or a similar command)?
1 — No (default)
2 — Yes, one command: after each merge, N1 shows the deploy command, asks, runs it, and verifies
3 — Yes, several steps (e.g. per-file scp, a diff check, a manual approval): after each merge, N1 walks the list and asks before every step
```

**If 1 (No) or default:** write nothing. An absent `delivery` block keeps today's behavior.

**If 2 (Yes, one command)**, ask:
- "Deploy command? (the full command, e.g. `ssh myhost 'cd /srv/app && git pull && ./deploy.sh'`)". If the answer is empty, ask:
  ```
  No single deploy command?
  1 — Enter the deploy as a list of steps instead
  2 — Skip delivery (write nothing)
  ```
  **1** → continue with the option 3 questions. **2** → treat it as No.
- "Verify command? Exit code 0 means the deploy worked. Press enter to skip (the deploy's own exit code is then the only check)."
- "Auto-approve the deploy? Applies only to a single command; the deploy then runs without the ask in n1-finish (queued runs execute it only with delivery.queueAutoApprove; headless runs never do). It needs a verify command and takes effect only while autonomy.fullAuto is true."
  ```
  Auto-approve the deploy (delivery.autoApprove)?
  1 — No (Recommended): matches the code default false of n1_delivery_auto_approve (lib/config.sh); n1-finish asks before every deploy.
  2 — Yes: works when the deploy command is safe to run unattended and the verify command reliably detects a failed deploy
  ```
  Ask it only when a deploy command was entered. **1** → no key. **2** → if `verifyCommand` is empty, ask once: "Verify command? Auto-approve needs one (exit code 0 means the deploy worked)." If it is still empty, tell the user: "Auto-approve needs a verify command, so autoApprove was not set. The deploy keeps asking before it runs." and do not write the key. When the current config does not have `autonomy.fullAuto` true, add: "Note: delivery.autoApprove takes effect only while autonomy.fullAuto is true; it is false or unset now."
  When autoApprove was set (the user picked **2** and a verify command exists) and the current config has `autonomy.fullAuto` true, ask:
  - "Also deploy queue children? With autonomy.fullAuto and finishWork.mergeOnFinish true, a queue run (n1-queue) that merges a child then runs the deploy and verify command with nobody watching, one deploy at a time per project. A PR with any unticked Deployment Actions row still gets the runbook and stays open."
  ```
  Deploy queue children unattended (delivery.queueAutoApprove)?
  1 — No (Recommended): matches the code default false of n1_delivery_queue_auto (lib/config.sh) and the off-by-default delivery.autoApprove opt-in (N1-684); queue children keep the runbook.
  2 — Yes: every merged queue child with no unticked Deployment Actions row is deployed and verified unattended
  ```
  **1** → no key. **2** → write `"queueAutoApprove": true` in the `delivery` block.

**If 3 (Yes, several steps)**, ask for the steps one per answer, in deploy order, until the user presses enter on an empty answer:
- "Step <N>? Wrap a shell command in backticks, e.g. `` `scp ./app.conf myhost:/etc/app/app.conf` ``. Start a step done by hand with `Manual:`, e.g. `Manual: chown the files on myhost, then approve the service restart`. Anything that is not a single backtick-wrapped command is saved as a manual step. N1 asks before every step, and manual steps are never run. Press enter when done."
- If the first answer is empty, treat it as No. Store each answer verbatim as one array item, JSON-escaped.
- "Verify command? Exit code 0 means the deploy worked; it runs once, after the last step. Press enter to skip."

Then show this notice verbatim:
```
Note: queued runs (n1-queue) and headless runs never execute the deploy unless
delivery.queueAutoApprove is true (queue children only). Otherwise they write a
runbook to N1 memory (not posted to the tracker) and leave the ticket awaiting you; run
n1-finish <ID> to deploy.
There is no deny hook for ssh/scp/rsync in queued runs. The guard is the delivery step
itself, so an agent in a queued run could still call ssh on its own.
Delivery commands and steps must not contain secrets (passwords, tokens, keys) — the
command text can end up in local logs and self-checks; use SSH keys / agent auth instead.
```

Write one of these two blocks, omitting `verifyCommand` when it is empty and `autoApprove` unless the user picked Yes, and `queueAutoApprove` unless the user picked Yes for it. Never write both `command` and `steps`; if a config has both, `command` wins and `steps` is ignored.

One command:
```json
{
  "delivery": {
    "mode": "ssh",
    "command": "<deploy command>",
    "verifyCommand": "<verify command>",
    "autoApprove": true,
    "queueAutoApprove": true
  }
}
```

Several steps:
```json
{
  "delivery": {
    "mode": "ssh",
    "steps": [
      "`scp ./app.conf myhost:/etc/app/app.conf`",
      "`ssh myhost 'diff /etc/app/app.conf /etc/app/app.conf.bak'`",
      "Manual: chown the files on myhost and approve the service restart"
    ],
    "verifyCommand": "<verify command>"
  }
}
```

**Repo-only paths (only when a `delivery` block is written above)**, ask:
- "Paths that never need a deploy (repo-only, e.g. `docs/`, `.github/`)? Comma-separated globs. When every file of a merged PR matches one, n1-finish skips the deploy, also in queued and headless runs, and closes the ticket with `Delivery: not needed (repo-only paths)`. A glob ending in `/` covers that directory; `*` also matches `/`, so `*.md` covers Markdown files in every directory. Press enter or answer `none` to skip."

Split the answer on commas, trim spaces, drop empty items, and add them as `skipPaths` inside the `delivery` block, JSON-escaped. Write nothing when the list is empty. Example:
```json
{
  "delivery": {
    "mode": "ssh",
    "command": "<deploy command>",
    "skipPaths": ["docs/", ".github/"]
  }
}
```

### On reconfiguration (n1-init re-run):

If `delivery` already exists in the current config, show the current state and offer:
```
Current delivery:
  mode          → <mode>
  command       → <command, or none>
  steps         → <N steps, or none>
  verifyCommand → <verifyCommand or none>
  autoApprove   → <true, or off>
  queueAutoApprove → <true, or off>
  skipPaths     → <globs, or none>

1 — Keep current
2 — Change settings (re-ask the questions above)
3 — Remove (back to no deploy step)
```
When `autoApprove` is true and `n1_delivery_auto_approve` would print false, add a line `Warning: autoApprove has no effect: <reason>` naming every failed condition, joined by `; `: `delivery uses steps (autoApprove is single-command only)`, `verifyCommand is empty`, `autonomy.fullAuto is not true`.

- **1**: leave unchanged.
- **2**: re-run the questions (including the one-command / several-steps choice and the auto-approve question; the old value is shown above, never carried over silently), show the notice, and overwrite the whole block. The new block holds only the chosen shape.
- **3**: delete the `delivery` block.

If `delivery` is absent from the current config, run the fresh-setup flow above.

## Release Configuration

Ask whether N1 should create a release (git tag + GitHub Release) after the pipeline completes. **Default is No.**

```
Enable releases?
/n1:n1-release can guide you through releasing a version after the pipeline completes.
1 — Yes
2 — No (default)
```

**If 2 (No) or default:**
```json
{
  "release": {
    "enabled": false,
    "deploymentCheck": false
  }
}
```

**If 1 (Yes):**

```
Release procedure?
1 — GitHub Release (default) — git tag + gh release create --generate-notes
2 — Custom — paste your multi-step procedure as markdown
```

**If 1 (GitHub Release):**

Write:
```json
{
  "release": {
    "enabled": true,
    "procedure": null,
    "deploymentCheck": "<from deployment pipeline awareness answer>"
  }
}
```

**If 2 (Custom):**

```
Paste your release procedure as markdown.
Use {{RELEASE_TAG}}, {{VERSION}}, {{MERGE_SHA}}, {{TICKET_ID}} as placeholders.

Example:
1. Build: `npm run build`
2. Push tag: `git push origin {{RELEASE_TAG}}`
3. Create GitHub Release: `gh release create "{{RELEASE_TAG}}" --generate-notes --verify-tag`
4. Deploy to prod: `ssh prod@example.com "cd /app && git pull && pm2 restart all"`
5. Wait for the package: `npm view my-pkg@{{VERSION}} version` (poll: 10m)
6. Watch health: `curl -f https://example.com/healthz` (monitor: 10m, every 30s)

(poll: <time>[, every <time>]) re-runs a step's command until it exits 0; (monitor: <time>[, every <time>])
re-runs it for the whole window and fails on the first non-zero exit. Units s, m, h; default every 15s.

A custom procedure must include a release-creation step (like step 3) unless a workflow
creates the Release. Without one, /n1:n1-release checks afterwards and offers to create it.

Waiting for your procedure:
```

Then ask:
```
Run the procedure's shell steps without asking "Run this?" before each one?
The release confirmation gate stays; a failed step still asks Retry / Skip / Abort,
and a missing GitHub Release is created without asking.

No recommendation. The options are equivalent given the available evidence; select based on team preference.

1 — No (default)
2 — Yes
```
No answer means 1.

Write:
```json
{
  "release": {
    "enabled": true,
    "procedure": "<verbatim paste>",
    "deploymentCheck": "<from deployment pipeline awareness answer>"
  }
}
```
On 2, also write `"autoRun": true` in the `release` block. On 1, leave the key out (default `false`).

### Tracker Release Automation

**Only runs when `release.enabled` is `true` AND `tracker.mcp` is set.** Skip this section entirely otherwise.

When conditions are met, write the `trackerRelease` block to the `release` config:
```json
{
  "release": {
    "trackerRelease": {
      "versionName": "{serviceName} {version}"
    }
  }
}
```

No questions asked -- tracker release operations always run for jc-mcp projects.

### Deployment Pipeline Awareness

**Only runs when `release.enabled` is `true`.** Skip this section entirely if the user chose not to enable releases.

After release configuration is set (either fresh or reconfigured), run deployment pipeline detection per `references/ci-detection.md`.

Report current state:
```
Deployment pipelines:
<one of the following based on detection category>
  Category 1: "No GitHub Actions workflows found."
  Category 2: "Workflows found (CI/lint/test) but no deployment pipelines."
  Category 3: "Found: <filename> — deploys to <env> on <trigger>. No release-triggered deployment."
  Category 4: "Found: <filename> — deploys to <env> (prod) on <trigger>. Not triggered by release."
  Category 5: "Found: <filename> — deploys to <env> on <release or tag push>. Release deployment is configured."
```

Ask:
```
Check for deployment pipeline after each release?
1 — Yes (default for deployable services)
2 — No (default for libraries/plugins)
```

Default suggestion: `true` if any deployment workflows were detected (categories 3-5) or project has a Dockerfile / `docker-compose.yml`; `false` if project looks like a library/plugin (has `.claude-plugin/plugin.json` with no Dockerfile, or is an npm package with no deployment indicators).

Set `release.deploymentCheck` to the chosen value.

### On reconfiguration (n1-init re-run):

If `release` already exists in the current config, show current state and offer:
```
Current release:
  enabled         → <true/false>
  procedure       → GitHub Release (built-in) | custom (<N> steps)
  deploymentCheck → <true/false>

1 — Keep current
2 — Change settings
3 — Disable
```
- **1** → leave unchanged.
- **2** → re-run the questions above (including Deployment Pipeline Awareness), overwrite the block.
- **3** → set `enabled: false`, keep other keys.

If `release` is absent from the current config, run the fresh-setup flow above.
