<!-- Purpose: Prerequisites, resolve PR, read CI config, poll for CI checks, evaluate results (Steps 1-4). -->

## Prerequisites

```bash
gh auth status
```

Not authenticated → "Run `gh auth login` first." **STOP.**

## Step 1: Resolve PR Number

- **Argument** (`#123` or `123`): strip `#`; it must match `^[0-9]+$`, else print "Invalid PR number" **STOP.** Otherwise use directly.
- **No argument:** `gh pr view --json number,url,headRefName --jq '.number'`. No PR found → "No open PR found. Create one first or specify: `/n1:n1-ci #123`" **STOP.**

Capture PR number and URL. Record the PR head at run start for the PR body reconcile — the run-start contract in `<N1_ROOT>/references/reconcile-pr-body.md`:

```bash
source ~/.n1/preamble.sh
PR_NUMBER="<PR number>"
mkdir -p "$N1_HOME/scratch"
find "$N1_HOME/scratch" -maxdepth 1 -name 'reconcile-start-*' -mtime +1 -delete 2>/dev/null
RECONCILE_START_FILE=$(mktemp "$N1_HOME/scratch/reconcile-start-$PR_NUMBER.XXXXXX")
gh pr view "$PR_NUMBER" --json headRefOid --jq .headRefOid > "$RECONCILE_START_FILE" 2>/dev/null || true
echo "reconcile:start file=$RECONCILE_START_FILE"
ROOT=$(git rev-parse --show-toplevel 2>/dev/null)
if [ -n "$ROOT" ] && [ -z "$(ls -d "$ROOT"/.github/workflows/*.y*ml "$ROOT"/.circleci "$ROOT"/.gitlab-ci.yml "$ROOT"/Jenkinsfile "$ROOT"/.buildkite "$ROOT"/azure-pipelines.yml "$ROOT"/.travis.yml 2>/dev/null)" ]; then
  CK=$(gh pr checks "$PR_NUMBER" --json name --jq length 2>&1)
  { [ "$CK" = 0 ] || [[ "$CK" == *"no checks reported"* ]]; } && echo "ci:none"
fi
```

`ci:none` means no CI: the worktree has no `.github/workflows/*.y*ml` file and no other CI config (`.circleci`, `.gitlab-ci.yml`, `Jenkinsfile`, `.buildkite`, `azure-pipelines.yml`, `.travis.yml`) and the PR has no registered checks. Any other result (a workflow file or other CI config, a positive check count, a gh error) prints nothing and Step 3 polls as before. Carry `$RECONCILE_START_FILE` forward into Step 4 / Step 7a (in 02-fix.md), the same way `<D>` is carried from `reconcile:run dir=`.

## Step 2: Read CI Check Config

From config:
- `MAX_FIX` — fixed start value `3` (raised only by Step 6b at the cap, ceiling `6`); `ci_fix_cycle` counter lives in overview.md
- `confidenceThreshold` — fixed: `0.7`
- `categories` — default: built-in map below

**Default categories** (when config has no `ciChecks.categories`):

| Category | Patterns | Behavior |
|----------|----------|----------|
| lint | lint, eslint, prettier, format, style, biome | auto-fix |
| typecheck | typecheck, tsc, mypy, type-check, pyright | auto-fix |
| test | test, jest, pytest, spec, vitest, mocha | auto-fix |
| build | build, compile, webpack, vite, esbuild | auto-fix |
| security | security, snyk, dependabot, codeql, sast | auto-fix |
| infra | timeout, runner, infrastructure | auto-fix |

## Step 3: Poll for CI Checks

**The poll command** (never print raw check JSON): `gh pr checks <PR#> --json name,bucket,link --jq '"total=\(length) pending=\([.[]|select(.bucket=="pending")]|length)", (.[]|select(.bucket=="fail" or .bucket=="cancel")|"FAIL\t\(.name|gsub("[\t\n\r]";" "))\t\(.link|gsub("[\t\n\r]";" "))")'` prints `total=<n> pending=<n>` plus one `FAIL<TAB>name<TAB>link` line per failed or cancelled check. No `total=` line (gh reports no checks) or `total=0` → none registered yet; `pending>0` → still running.

> **Polling discipline:** Each poll is a **separate shell command**. NEVER combine into a bash loop. `sleep 30` between polls as a standalone command. Every poll result must be visible in reasoning context.

### Conflict check

GitHub starts no `pull_request` checks on a PR that conflicts with its base, so run this check now (before the `ci:none` skip and the Phase 1 wait) and again where the steps below say so:

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/memory.sh"
source "$N1_ROOT/lib/poll.sh"
n1_ci_conflict_gate "<PR#>" "<ticket ID when known, else empty>"
```

- `ci:conflict <message>` → print the message verbatim and **STOP**: no Step 7a, no wait, no fix loop. The message names the conflict and the base branch. In headless runs, the helper records the escalation itself.
- `ci:merge-state <state>` → continue, and keep `<state>` for the "Last mergeable state" messages below. UNKNOWN never stops: the helper re-reads it a bounded number of times, then reports it as the state.

**If Step 1 printed `ci:none`**: print "No CI: no CI config and no checks registered." and end n1-ci as no checks configured (a skipped CI step): no sleep, no poll, no Step 7a, no fix loop.

### Phase 1 — Wait for registration (up to 15 min; 2 min on a non-default base)

Read the PR base once: `gh pr view <PR#> --json baseRefName --jq .baseRefName`. A base other than `git.defaultBranch` (default `main`), such as a story branch, gets a 2-minute window: CI that runs only for PRs into the default branch never registers there.

1. `sleep 15` (initial delay).
2. The poll command — separate command.
3. No checks or `total=0` → `sleep 30`, re-poll (step 2).
4. Default base, nothing after 15 min → run the **Conflict check** (a `ci:conflict` line ends n1-ci there), else run **Step 7a** (Reconcile PR Body, in 02-fix.md) before stopping — a prior fix cycle may already have pushed, then "No CI checks appeared after 15 minutes. Last mergeable state: <state from ci:merge-state>." **STOP.**
5. Non-default base, nothing after 2 min → run the **Conflict check** (a `ci:conflict` line ends n1-ci there), else print "No CI on story base: no checks registered on <base> within 2 minutes. Last mergeable state: <state from ci:merge-state>." and end n1-ci as no checks configured (a skipped CI step): no Step 7a, no fix loop.
6. Checks appear → Phase 2.

### Phase 2 — Poll until resolution (up to 30 min)

Poll via `lib/poll.sh` (internal 30s loop, 8-minute chunks):

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/poll.sh"
n1_wait_ci_checks <PR#> <remaining-minutes>
```

Re-invoke while `pending` and budget remains:
- `green` → **Step 4** (all green)
- `red` → run the poll command to enumerate failures, apply Phase 3 grace (`sleep 30` + the poll command, up to 2 times, reading `pending=`), then **Step 4**
- `pending` at budget exhaustion → run the **Conflict check** (a `ci:conflict` line ends n1-ci there), else run **Step 7a** (Reconcile PR Body, in 02-fix.md) before stopping — a prior fix cycle may already have pushed, then report pending checks with "Last mergeable state: <state from ci:merge-state>.", ask "Wait longer or skip?" **STOP.**

### Phase 3 — Failure grace (max 60s)

Once failure detected but other checks still pending:
1. Log: `"Failure detected. Waiting up to 60s for remaining checks."`
2. Up to 2 more polls (`sleep 30` + the poll command each — individual commands).
3. After 2 grace polls OR all completed → **Step 4** with current results.

## Step 4: Evaluate Results

`total>0`, `pending=0` and no `FAIL` lines:
- Run the **Conflict check** first: a `ci:conflict` line ends n1-ci there, never green (push-triggered checks can pass on a conflicting head).
- Report "All CI checks passed."
- Run **Step 7a** (in 02-fix.md) now. n1-finish reads the PR body's Deployment Actions, so the body must match the pushed diff first. The later pass through Step 7 prints `reconcile:skip`.
- **Finish chaining:** none here. n1-ci never merges a PR and never chains into n1-finish or release; n1-start's finish step chains n1-finish when `autonomy.fullAuto` is on (N1-146).
- Go to **Step 7** (in 02-fix.md).

Any `FAIL` line → collect failures, go to **Step 5** (in 02-fix.md).
