# N1 (No-One)

AI-driven development orchestrator for Claude Code. No one writes the code.

N1 is a Claude Code plugin that orchestrates the full development cycle using 14 specialized agent personas and native skills. Agents handle autonomous work (analysis, QA, review, fixes, PR content); native skills handle interactive steps (brainstorming, planning, implementation dispatch). Adds tracker integration, per-ticket memory, adaptive workflow routing, confidence-based escalation, parallel security review, and a mandatory review loop.

## Requirements

- [Claude Code](https://claude.ai/code) 2.1+
- `git`, `gh` (GitHub CLI), `jq`, and `python3` on PATH
- Optional: Jira via the jc-mcp MCP for tracker integration
- Optional: Sentry MCP for error-tracking integration

## Installation

### Claude Code

```
/plugin marketplace add maphnet/n1-plugin
/plugin install n1@n1
```

Then enable auto-update: `/plugin` → Marketplaces → n1 → Auto-update.

For local development:

```bash
claude --plugin-dir ~/dev/n1-plugin          # loads the working tree live; /reload-plugins to pick up edits
```

## Quick Start

```
# 1. Set up N1 for your project
/n1:n1-init

# 2. Start working on a task
/n1:n1-start TRID-510              # from a tracker ticket
/n1:n1-start add CSV export users  # from a brain dump
/n1:n1-start https://myorg.sentry.io/issues/12345  # from a Sentry error

# 3. Or use skills standalone
/n1:n1-review                      # review current branch (fix loop)
/n1:n1-review #340                 # advisory review of a PR
/n1:n1-pr                          # finalize branch: docs, push, create PR
/n1:n1-finish                      # verify PR is merged, watch deploy, close ticket
/n1:n1-queue N1-12 N1-15            # run exactly these tickets (IDs or tracker URLs, no label search); a run with no input proposes important To Do tickets (built-in default goal) for you to approve
/n1:n1-queue --goal "speed up the test suite"   # rank this service's To Do tickets (Backlog included, newest first on Jira; tickets in the To Do status are always in the pool and rank first) against a goal and propose at most queue.maxTickets, listing the rest as left out; empty text uses the built-in default goal (important tickets first); you approve the list before anything is written
/n1:n1-queue --story STORY-12       # run a story's subtasks (for a Jira Epic, each child's Sub-tasks) through the pipeline one by one (each ticket stops after PR + CI; the runner merges it into story/STORY-12 once review passes and CI is green or absent, and held tickets start from the updated story branch). Also: --tag <tag> (To Do tickets with the tag, limited to this service when ticketTagging sets one), --goal "<text>" (rank this service's To Do tickets against a goal; text optional; you approve the list), --plan, --run <queue-id>, --dry-run, --status, --watch, --answer <ticket> <text>, --retry <ticket>, --add [<queue-id>] <ticket>, --discard <id>, --close [<id>].
/n1:n1-queue --add N1-20            # append a ticket to the one running list or tag queue (or name it: --add <queue-id> N1-20); picked up within queue.pollSeconds, no restart
/n1:n1-groom                        # groom the Jira backlog: verify, rank Now/Next/Later, apply what you approve, then print queue/refine/start commands (starts none)
/n1:n1-groom created last 48 hours  # same, pool narrowed by created|updated last <N> hours|days|weeks; service filter still applies
```

## Skills

| Skill | Description |
|-------|-------------|
| /n1:n1-benchmark | Benchmark orchestrator autonomy across versions (interventions per run, quality metrics, baseline deltas) |
| /n1:n1-clean | Remove git worktree for a ticket after work is done or abandoned |
| /n1:n1-config | Set up dev-environment access (`dev-access.md`: dev URL, non-secret setup, allowed commands, dev observability selectors) and turn post-deploy verification on or off |
| /n1:n1-finish | Verify the PR is merged (the human merges, or n1-finish with `finishWork.mergeOnFinish`; prMode: skip merges locally), watch deploy, close ticket |
| /n1:n1-init | Set up N1 for your project (tracker, models, flags) |
| /n1:n1-pr | Finalize branch: docs, push, create PR |
| /n1:n1-review | Code review loop or advisory review of a PR |
| /n1:n1-start | Full pipeline orchestrator — ticket to merged PR |
| /n1:n1-queue | Run a batch of tracker tickets (an explicit ticket list, a tag, story subtasks or a goal; at most one of the four, and none proposes important tickets with the built-in default goal) through the pipeline one after another. Children never merge into the default branch unless autonomy.fullAuto and finishWork.mergeOnFinish are both true. In a story queue, and in a list or tag queue of 2+ tickets with merge off, the runner merges green, reviewed children into an integration branch (`story/<ID>` or `queue/<QUEUE_ID>`) and opens one final PR per repo; otherwise held tickets start once you merge their blocker's PR. `--tag <tag>` (To Do status category or `tracker.statuses.todo` on Jira; only this service's tickets when ticketTagging sets one), `--story`, `--goal "<text>"` (rank this service's To Do tickets, Backlog included, newest first on Jira, with To Do-status tickets always pooled and ranked ahead of the rest, against the text and propose at most `queue.maxTickets`, listing the rest as left out; empty text uses the built-in default goal; you approve the list before anything is written), `--plan` (persist a reviewable plan; the preview then offers Save plan (stop) or Save and start (launch, same as bare Start)), `--run <queue-id>` (execute a saved plan; for a done, halted or interrupted queue, first re-read tracker status: tickets done in the tracker become `done-before-run` and their skipped dependents are released), `--dry-run`, `--status`, `--watch` (the watch also shows an escalated child's full pending question), `--answer <ticket> <text>` (relays your reply back to the waiting child), `--retry <ticket>` (reset a failed or escalated row to pending; `--run` then relaunches it, in its existing Orca worktree), `--discard <id>` (remove a saved plan that never started), `--close [<id>]` (check that every row is merged, closed, failed or excluded and that an integration queue's final PR is merged, then remove merged rows' worktrees, the queue's identity and session files and its directory; an interrupted run asks before abandoning) |
| /n1:n1-groom | Groom the Jira backlog in one attended session: verify open tickets against the code, rank To Do tickets into Now, Next and Later, then apply the closes, moves, links and comments you approve in one table, and labels REFINE-verdict tickets `need-refine` (a bare `/n1:n1-refine` lists them; Jira only; a headless run stops before any tracker write). An optional `created|updated last <N> hours|days|weeks` argument narrows the pool. After Apply it prints ready-to-paste `/n1:n1-queue`, `/n1:n1-refine` and `/n1:n1-start` commands and starts none, and writes `$N1_HOME/groom/<date>/PLAN.md`, whose one-line summary the next session start shows. Helpers: `lib/groom.sh` |

### `/n1:n1-start` — Core Orchestrator

Single entry point for all task work. Full pipeline:

```
Input (ticket or brain dump)
  → Ticket read (product-analyst agent)
  → Codebase analysis (solution-architect agent)
  → Brainstorm (n1-brainstorm / brainstormer agent, with architect's analysis)
  → Plan (planner agent → n1-plan) — if complex
  → Implement (n1-implement + developer persona)
  → QA (qa-engineer agent)
  → Review (code-reviewer + security-reviewer agents, parallel)
  → Fix loop (developer agent, if needed)
  → PR (n1:n1-pr → tech-writer agent)
  → Tracker update
  → Stop after PR + CI: merge the PR, then run /n1:n1-finish
```

- **Agent personas:** 14 specialized agents with scoped tools and configurable models
- **Parallel security review:** code-reviewer and security-reviewer run simultaneously
- **Adaptive routing:** tasks that don't need a formal plan skip straight to implementation
- **Resume support:** interrupt anytime, `/n1:n1-start TRID-510` picks up where you left off
- **Confidence-based escalation:** low confidence + high blast radius = stop and ask

### `/n1:n1-review` — Code Review

Modes:

| Mode | Trigger | Behavior |
|------|---------|----------|
| Review Loop | No args, on feature branch | code-reviewer + security-reviewer (parallel) → developer fixes → repeat until clean |
| Advisory | `/n1:n1-review #340` | code-reviewer report only, no fixes |
| Full | `/n1:n1-review --full --base <PR base>` | review loop forced to FULL tier over the whole branch diff, no incremental scoping (used by n1-finish re-pin) |

### `/n1:n1-pr` — Pull Request Creation

Spawns tech-writer agent for doc updates and PR content, pushes, creates PR via `gh`, and updates the tracker.

### `/n1:n1-finish` — Finish Work

Completes the cycle after PR/CI: verifies the PR is merged (it merges an open PR itself only when `finishWork.mergeOnFinish` is `true` in an interactive run, after CI and review-thread checks, and only at the PR head n1-pr recorded as reviewed; it merges locally for `git.prMode: skip`), always watches the deployment workflow on the merge commit when a push-triggered workflow exists, moves the tracker ticket to Done, and cleans up the branch/worktree. The ticket is closed only when the code is actually merged — never on green-CI-but-open.

- Standalone and idempotent
- Configure via `/n1:n1-init` or the `finishWork` block in `~/.n1/<project>/config.json`
- `finishWork.mergeAdmin: true` (opt-in, JSON boolean) adds `--admin` to N1's PR merges (n1-finish and the queue runner) for repos whose ruleset requires review and lists you as bypass actor. It also skips required status checks. After each such merge N1 posts the PR comment "Merged by N1 with admin bypass (no human approval)".

```
/n1:n1-finish            # verify current branch's PR is merged, close ticket
/n1:n1-finish TRID-510   # target a specific ticket
/n1:n1-finish #123       # target a specific PR number
```

### `/n1:n1-init` — Project Setup

Interactive wizard:

1. Analyzes your repo (stack, docker, test runner, linter)
2. Enriches CLAUDE.md with detected conventions
3. Configures tracker (Jira via jc-mcp / None)
4. Sets up git defaults and review policy
5. Detects and configures error tracking (Sentry)
6. Configures agent models (defaults or custom per-agent)
7. Creates `~/.n1/<project>/` state directory (v1 projects: offers migration from `.n1/`)
8. Adds `.claude/worktrees/` to `.gitignore`

On an already configured project, `/n1:n1-init reconfigure` re-walks every section, and `/n1:n1-init <setting>` (for example `/n1:n1-init autoLive`) changes only that setting.

### `/n1:n1-clean` — Worktree Cleanup

Removes the git worktree for a ticket after work is done or abandoned. Use when a worktree was not automatically cleaned up by `n1-finish` (e.g., when the finish step was skipped or the session was interrupted).

```
/n1:n1-clean TRID-510   # remove worktree for TRID-510
/n1:n1-clean            # list worktrees and finished-ticket leftovers, remove after confirmation
```

With Orca active, general mode also lists finished workers kept open (idle time, memory, ticket status, unanswered ask) and releases the ones you confirm.

## Tracker Support

| Tracker | MCP Server | Status |
|---------|------------|--------|
| Jira | jc-mcp (server name detected from the tool prefix) | Supported |
| None | — | Works without tracker |

Atlassian MCP and YouTrack are no longer supported; `/n1:n1-init tracker` switches a project to jc-mcp.

Tracker routing is config-driven via `~/.n1/<project>/config.json` (auto-derived from repo name at runtime); skills call the fixed `jcm_*` tools, so `n1-init` writes no operations map.

Created tickets can optionally be tagged with a service name. When `ticketTagging.enabled` is set (off by default; configured by `n1-init`), tickets N1 creates (n1-ticket, n1-refine children, n1-start brain-dump and investigation follow-ups, filed follow-ups, and free-form creates in an N1 session, via a session-start `TICKET TAGGING` line) get a `{service} | <title>` summary prefix, a `**Service:** <service>` line in the description, and a lowercase service label (for example `my-service`) for JQL and board filters. A ticket whose work lives in another repo gets that repo's tagging when it is a configured N1 project with `ticketTagging`, otherwise none; never the current service. Existing and adopted tickets are never re-tagged. The rule lives in `references/ticket-tagging.md`.

Tickets N1 creates are auto-assigned to you (the authenticated tracker user) by default; `n1-start` also assigns unassigned tickets to you on pickup (e.g. via `n1-queue`). Set `tracker.assignToCreator` to `false` (or answer No during `n1-init`) to disable. Never steals an existing assignee from a ticket.

## Error Tracking Support

| Provider | MCP Server | Status |
|----------|------------|--------|
| Sentry | `sentry` (official MCP) | Supported |

Error tracking is optional and independent of tracker integration. When configured via `n1-init`, N1 accepts error-tracker issue URLs as input to `n1-start`. The product-analyst fetches structured error data (stack trace, breadcrumbs, event frequency, AI root-cause analysis) and the solution-architect searches for related issues during codebase analysis.

Sentry issues can optionally be promoted to Jira tickets during the pipeline, or worked standalone with `sentry-<issueId>` as the working identifier.

## How It Works

N1 is a **lightweight controller** (~5-10K tokens) that uses a hybrid delegation model: 14 specialized agent personas handle autonomous work (analysis, QA, review, fixes, PR content), while native skills handle interactive steps (brainstorming, planning, implementation dispatch). Each agent gets fresh context with scoped tools, enforced at runtime by Claude Code's own agent allowlist.

### Agent Personas

| Agent | Default Model | Effort | Role |
|-------|---------------|--------|------|
| brainstormer | sonnet | medium | Autonomous design brainstorming and approach scoring |
| product-analyst | sonnet | medium | Ticket distillation and requirements extraction |
| solution-architect | sonnet | medium | Codebase analysis and architecture assessment |
| planner | opus | medium | Isolated implementation-plan writing |
| implementer | sonnet | medium | n1-implement execution wrapper |
| developer | sonnet | medium | Implementation and review fix cycles |
| code-reviewer | sonnet | high | Adversarial code quality review |
| security-reviewer | opus | high | Security vulnerability review (OWASP, CWE) |
| qa-engineer | sonnet | medium | Test design and implementation |
| local-test-planner | sonnet | medium | Local test plan creation |
| post-deploy-verifier | sonnet | medium | Acceptance-criterion verification after a successful deployment |
| tail-worker | sonnet | medium | Finalize memory, Gate 3 composition and post-merge finish steps in a fresh context |
| pr-worker | sonnet | medium | n1-pr steps 01-03 (pre-push Codex review, docs, push, PR create, pin) in a fresh context |
| ci-worker | sonnet | medium | n1-ci check watch and developer fix loop in a fresh context |
| local-testing-worker | sonnet | medium | Live local testing (planner, execution, fix loop) in a fresh context |
| tech-writer | sonnet | medium | PR content generation |

Defaults come from agent frontmatter; `models.*` in config is an explicit override that also disables signal-based tier adjustments for that agent.

### Per-Ticket Memory

Per-ticket memory lives in `~/.n1/<project>/memory/<ticket-id>/` (externalized, never inside the project tree) with semantic-named files and an explicit dependency map:

| Step | Reads | Writes |
|------|-------|--------|
| ticket | — | `ticket.md` |
| analysis | `ticket.md` | `analysis.md` |
| brainstorm | `ticket.md`, `analysis.md` | `brainstorm.md` |
| plan | `ticket.md`, `brainstorm.md`, `analysis.md` | `plan.md` |
| implementation | `brainstorm.md`, `plan.md` | `implementation.md` |
| qa | `ticket.md`, `implementation.md`, `plan.md` | `qa.md` |
| review | `ticket.md`, `brainstorm.md`, `implementation.md`, `qa.md` | `review.md` |
| pr | `overview.md`, `review.md`, `qa.md` | — |

The `~/.n1/<project>/` directory lives outside your project tree — tool state never gets committed to your repo. N1 uses git worktrees (`<project>/.claude/worktrees/<ID>/`) for isolation; only `.claude/worktrees/` needs to be gitignored (handled by `n1-init`).

Throwaway investigative tests and benchmarks (one-off probes that answer a question rather than verify shipped code) are written under `~/.n1/<project>/` too — they never land in your repo's test suite. Real unit/integration/e2e tests that cover the implemented feature are committed to the repo as usual.

## Escalation Model

**Fixed checkpoints (always):**
- After PR creation — Tech Lead reviews
- Before the push — Codex Review runs automatically in n1-pr, or earlier in the n1-start review step alongside the other reviewers, in which case n1-pr skips it (opt-out: `crossHostReview.enabled: false` in config), and one PR comment posts the validated triage summary after the PR is created (raw output stays in ticket memory). When the review ran, a read-only reviewer validates each Critical/High/Medium finding (also unclassified and security-looking Low findings; other Low findings are listed as informational (P3), and it never ends with an offer to fix), the developer fixes confirmed ones before the push, and the triage comment lists fixed, dismissed and human-review findings (opt-out: `crossHostReview.autoTriage: false`). Session receipts record skipped reviews too; a Stop check requests continuation when the review step was missed. The benchmark reports review coverage per PR.

**Confidence-based (during implementation):**
- Low confidence + High blast radius → stop and ask
- Low confidence + Low blast radius → proceed, note decision
- High confidence → full autonomy

**Always escalates for:** security changes, new architecture patterns, public API changes.

## Troubleshooting

**"API Error: Usage credits required for 1M context" when invoking an N1 skill.** N1 skills pin
a session model via frontmatter (`model: sonnet` on most skills) to keep orchestration cheap. If
your saved `sonnet` preference resolves to the Sonnet 4.6 **1M-context** variant, that variant
requires usage credits on every plan (including Max) and the session blocks immediately. Fix:
set `CLAUDE_CODE_DISABLE_1M_CONTEXT=1` in your environment (removes 1M variants entirely), or
run `/model` and select standard-context Sonnet so the alias stops resolving to the 1M variant.

## License

MIT
