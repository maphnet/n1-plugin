# CLAUDE.md

This file provides guidance to Claude Code when working with the n1-plugin repository.

## Language Policy

ALL code, documentation, skills, agents, hooks, comments, and commit messages MUST be in English.
Russian is prohibited in any committed file.

## What This Is

N1 is a plugin for Claude Code 2.1+ that orchestrates the full development cycle using a **hybrid delegation model**: specialized agent personas handle autonomous work, while native N1 skills handle interactive steps. It is a **thin controller** (~5-10K tokens per skill).

See [references/architecture.md](references/architecture.md) for pipeline internals, signal-driven gating, type registry, and all subsystem details.
See [references/developer-guide.md](references/developer-guide.md) for project structure, plugin development workflow, and authoring conventions.

When you need tracker MCP operation names or routing → `references/architecture.md § Tracker Routing`
When you need observability provider config → `references/architecture.md § Observability`
When you need cross-repo project setup → `references/architecture.md § Cross-Repo Awareness`
When you need the Telemetry Analyzer CLI → `references/developer-guide.md § Telemetry Analyzer`

## Stack

- **Runtime:** Bash (hooks), Markdown (skills, agents) — no npm, no Node.js
- **Shared shell helpers:** `lib/host.sh` (plugin root, session id, headless/background commands), `lib/config.sh`, `lib/signals.sh`, `lib/step.sh` (per-step begin/end helpers, `n1_run_watch` handoff progress feed), `lib/context.sh` (context-persistence: write/read TIER/TYPE/DESC_QUALITY/LITE_MODE/SIMPLE_PATH across bash snippets), `lib/memory.sh`, `lib/cache.sh`, `lib/rules.sh`, `lib/fingerprints.sh`, `lib/queue.sh`, `lib/related.sh`, `lib/containers.sh` (run-owned Docker container tracking/teardown), `lib/ticket-watch.sh` (ticket-watch gate/comparator/delta), `lib/stall.sh` (same-failure signature/compare for QA, local-testing and CI fix loops), `lib/notify.sh` (N1-728 handed-off run mail to the starting session: handle file, sends, question mail, reply matching), `lib/mail-text.sh` (shared Orca mail strip/render jq defs and handle check), `lib/ci_rerun.sh` (n1-ci flaky/infra rerun gate, cap 3 per head SHA), `lib/release.sh` (previous-tag lookup, git-log ticket scan, Confluence Result parser, readiness signal, dev observability window/provider/grouping helpers), `lib/groom.sh` (n1-groom skill helpers: pool JQL, paged reads, ledger, carry forward, Suggest commands, PLAN.md summary), `lib/analysis.sh`, `lib/review-step.sh`, `lib/qa-step.sh`, `lib/ticket-step.sh`, `lib/pr-step.sh` (deterministic bodies of the n1-start analysis, review, qa, ticket and pr steps; model text arrives through memory files) and `lib/worker-step.sh` (ci and local-testing worker entry/result/question helpers, the local-testing auto-skip check and the ci no-checks check, which never skips a conflicting PR)
- **Host layer:** skill text uses host-neutral verbs; the Claude Code mapping is the fixed HOST ROUTING block injected by hooks/session-start.sh. tests/test_host_neutral_skills.sh rejects hard-coded plugin/worktree roots and headless transports in skills/ and agents/.

## Plugin Development

**Always develop via `--plugin-dir`** — loads the working tree live (uncommitted edits included):

```
claude --plugin-dir ~/dev/n1-plugin   # from a test project; /reload-plugins to pick up edits
```

Do NOT install N1 as a user-scope plugin for local development.

## Testing

- Test on a separate repo before committing; `/reload-plugins` to pick up edits
- Dogfooding: use N1 skills on the N1 repo itself
- Targeted runs: run only the test files covering touched code (`bash tests/<file>.sh`); `bash tests/run.sh` runs every file in parallel (`N1_TEST_JOBS` workers, default nproc/2) and `bash tests/run.sh <files>` only the named files (paths from the repo root); both print logs only for failing files. `N1_TEST_ONLY=<fn>[,<fn>] bash tests/test_queue_runner<area>.sh` runs only the named test functions of one queue runner file (an unknown name exits 2). Queue runner tests are split by area: `tests/test_queue_runner.sh` (parse/plan/status/report/decisions/notices, held-row helpers), `_wiring.sh` (fast skill-text wiring: plan, brief, answer, desc-chain, form-repair, lifecycle/merge wording), `_bg.sh` (bg runner core), `_bg_chain.sh` (fullAuto finish chain, bg held rows, story/queue merge and chain), `_final_pr.sh` (story/queue final PR), `_orca.sh` (Orca backend, held rows), `_orca_liveness.sh` (heartbeat, worker-list binding), `_orca_slots.sh` (slot counting); shared fixtures in `tests/queue_runner_lib.sh`. For `skills/n1-queue` text changes run `bash tests/run.sh tests/test_queue_runner_wiring.sh tests/test_queue_preview_reason.sh` (under 30s together). Also run `N1_TEST_ONLY=<fn> bash <file>` for test_write_plan_cells, test_n1_339_cleanup_helpers and test_tag_is_service_label (all in `tests/test_queue_runner.sh`, under 1s each) and test_launch_pid (`tests/test_queue_runner_bg_chain.sh`, ~4s) when changing skills/n1-queue text.

## Conventions

- **Skill authoring:** Always use `/writing-skills` skill when creating or modifying skills. Never name a host tool (Agent, AskUserQuestion, ToolSearch, Skill, spawn_agent) in skill text; write "dispatch persona", "ask the user", "invoke skill" and let HOST ROUTING resolve it.
- **Timestamps:** Never invent a timestamp. Date-only: use harness-injected `currentDate`. Time: `date -u +%Y-%m-%dT%H:%M:%SZ`. Don't add timestamp fields unless something reads them.
- **Test/benchmark artifacts:** committed tests go in repo; throwaway probes go under `$N1_HOME/` (per-ticket `memory/<ID>/{benchmarks,tests}/` or `scratch/{benchmarks,tests}/`)
- **Design specs:** Design specs produced by brainstorming are written to per-ticket memory (`$N1_HOME/memory/<ID>/brainstorm.md`) — working documents, not committed artifacts
- **Agent spawns pass memory-file paths:** Skills pass absolute paths so agents `Read` files directly. code-reviewer and security-reviewer never modify code; given an output path they write only their findings file (`review-cr.md`/`review-sec.md`); solution-architect writes `analysis.md` + snapshot (via Bash, ref #44657); qa-engineer writes `qa.md`; developer writes `## Fix Cycle <N>` sections in `implementation.md` (idempotent upsert)

## N1_HOME Resolution

Resolution priority (all paths go through `n1_home()` in `lib/config.sh`):

1. `$N1_HOME` env var — if set, used as-is (platform-local override)
2. Auto-derive from repo name: `$HOME/.n1/<slug>/` (if directory exists). Tries remote-URL slug (`git remote get-url origin` basename) first, then directory-name slug (`git rev-parse --show-toplevel` basename); both lowercased and sanitized; returns whichever matches an existing directory.
3. `git config n1.home` — legacy backward compat; expand `~`; WSL `wslpath` conversion
4. In-repo `.n1/` fallback

**Skills:** start every bash snippet with `source ~/.n1/preamble.sh`. `~/.n1/preamble.sh` is a one-line constant trampoline generated by `hooks/session-start.sh` on every session start (not a symlink — Git Bash/MSYS has no reliable `ln -s`); it sources `~/.n1/sessions/<sid>.preamble.sh` (sid from the harness env), which sets that session's `N1_ROOT` and sources `lib/preamble.sh`, which sources `lib/config.sh` and other helpers and sets `N1_HOME`. See `hooks/session-start.sh` (preamble generation).

Config: read keys via `n1_*_val` helpers; never cat config.json.

## Escalation Safety

Always escalate: security, architecture, public API changes.
Release is never automatic — n1-release confirmation gate is unconditional.
Headless runs (`N1_HEADLESS=1`) never auto-resolve unconditional gates — they pause with a recorded escalation and a tracker comment.

## Git

- Default branch: `main`
- Commit style: imperative mood, English
- No Co-Authored-By trailers
- **Version bump mandatory on every task branch:** run `scripts/bump-version.sh <new>` (updates the two manifests: `.claude-plugin/plugin.json`, `.claude-plugin/marketplace.json`; `tests/test_manifests.sh` asserts they match). Commit as `chore: bump version to <new> (<ID>)`.
- **Workspace isolation:** worktree at `<main-checkout>/.claude/worktrees/<ID>/` (default). `n1-pr` performs `git push -u origin <branch>`; `n1-finish` removes the worktree (external ones only when clean and merged), then the local branch, after a successful finish.
- **Spike push exception:** the investigation spike variant pushes `spike/<ID>` (`git push -u origin spike/<ID>:spike/<ID>`) from `investigation-deliverable` in interactive, headless and queue runs; no PR is created and the branch is never merged.
