# N1 Plugin — Developer Guide

## Repository Structure

```
github.com/maphnet/n1-plugin/
  skills/     N1 skills (auto-discovered by Claude Code)
  agents/     Agent persona definitions
  hooks/      Event hooks and scripts
  lib/        Shared shell library
  defaults/   Default config files
  .claude-plugin/plugin.json   Plugin manifest
  .claude-plugin/marketplace.json  Marketplace manifest
```

See [README.md](../README.md) for user-facing documentation: installation, quick start, skill usage examples, and full feature overview.

## What This Is

N1 is a plugin for Claude Code that orchestrates the full development cycle (ticket read, analysis, brainstorm, plan, implement, QA, review, [local testing], PR). It uses a **hybrid delegation model**: specialized agent personas handle autonomous work (analysis, QA, review, fixes, PR content), while native N1 skills handle interactive steps (brainstorming, planning, implementation dispatch). It is a **thin controller** (~5-10K tokens per skill): skills load only the memory files they need, spawn agents, and write results back to per-ticket memory.

**n1-start skill layout:** `skills/n1-start/SKILL.md` is a thin dispatcher (<6 KB); each of the 15 pipeline step bodies lives in `skills/n1-start/steps/<step>.md`. Shared orchestrator logic (workspace isolation, telemetry, output gates, resume) lives in `skills/n1-start/procedures/<name>.md`, referenced by steps on demand. Shared review logic lives in `skills/n1-start/review-core.md`.

## Skill Sub-File Architecture

Skills exceeding 6 KB are split into a thin dispatcher + on-demand sub-files:

```
skills/<name>/
  SKILL.md              # Dispatcher (<6 KB)
  steps/
    01-<step-name>.md   # Step file (<15 KB each)
    02-<step-name>.md
  procedures/           # Optional: shared content referenced by >=2 steps
    <procedure-name>.md
  templates/            # Optional: template content
  references/           # Optional: reference docs (e.g., n1-finish)
```

Skills under 6 KB remain in their existing `skills/<name>/SKILL.md` form without sub-files.

**Dispatcher contract (SKILL.md):** Frontmatter + trigger/purpose, numbered step index with one-line descriptions, execution instructions (`Read steps/01-<name>.md and execute`), and minimal global context that every step needs. Hard budget: 6 KB (6,144 bytes). Target: 4-5 KB.

**Step file contract:** Self-contained for its phase — purpose header, full instructions, bash preamble when containing `$N1_ROOT` blocks. Hard budget: 15 KB per file.

**Procedures:** Shared content referenced by 2+ steps within one skill. Loaded by the step that needs it, never by the dispatcher. Content used by only one step stays inline.

**Reference implementations:** `n1-init` (14 step files, dispatcher-only architecture) and `n1-start` (15 step files + 22 procedures for shared and on-demand orchestrator logic).

**Size enforcement:** `tests/test_skill_size.sh` asserts all SKILL.md files are under 6 KB in CI.

## Stack

- **Runtime:** Bash (hooks), Markdown (skills, agents) — no npm, no Node.js
- **Plugin manifests:** `.claude-plugin/plugin.json` + `.claude-plugin/marketplace.json`; bump both with `scripts/bump-version.sh`
- **Shared shell helpers:** `lib/preamble.sh` (canonical bash preamble — sources `lib/config.sh` and helpers, resolves `N1_ROOT`/`N1_HOME`; sourced at the top of every bash snippet in skills), `lib/host.sh` (plugin root, session id, headless/background commands), `lib/config.sh` (model resolution), `lib/signals.sh` (signal read/write/gate evaluation), `lib/step.sh` (per-step begin/end helpers: telemetry, frontmatter, signal persistence, decision records; `n1_run_watch` streams a handed-off Orca run's progress), `lib/context.sh` (context-persistence: write/read TIER/TYPE/DESC_QUALITY/LITE_MODE to `ticket-context.sh` so downstream bash snippets can source it instead of re-deriving from frontmatter), `lib/memory.sh` (key-decision append, section extraction, memory reuse/archive), `lib/cache.sh` (analysis snapshot I/O and freshness check), `lib/rules.sh` (rules directory resolution, file parsing, agent filtering, injection rendering, deny hook generation), `lib/queue.sh` (queue runner + story-mode helpers: service→repo lookup, model pick, child status/launch), `lib/notify.sh` (N1-728 handed-off run mail to the starting session: handle file, sends, question mail, reply matching), `lib/mail-text.sh` (shared Orca mail strip/render jq defs and handle check), `lib/release.sh` (previous-tag lookup, git-log ticket scan, Confluence Result parser, readiness signal), `lib/groom.sh` (n1-groom skill helpers: pool JQL paging, ledger, carry forward, Suggest commands, PLAN.md and its session-start summary line)

## Plugin Development

**Always develop via `--plugin-dir`** — it loads the **working tree live** (uncommitted edits included). No install, no commit, no version bump, no reinstall.

```
claude --plugin-dir ~/dev/n1-plugin   # from a test project
# edit files → /reload-plugins → changes are live
```

Do NOT install N1 as a user-scope plugin for local development. A `file://` marketplace install copies from committed git HEAD into a cache, so local edits never show up without commit + version bump + reinstall.

### Notes for any future install/publish

- A `file://` marketplace install copies from committed git **HEAD** into a cache, not the working tree. Refreshing it requires a `version` bump (both manifests via `scripts/bump-version.sh`) followed by `claude plugin marketplace update n1-plugin` + `claude plugin update n1-plugin@n1-plugin`.
- **Version bumps are mandatory for releases.** Any change that consumers should pick up requires a semver bump in **both** files. Without a bump, `plugin marketplace update` sees no change and consumers stay on the old version.
- Cross-marketplace dependencies require `"marketplace"` in the dependency entry and `"allowCrossMarketplaceDependenciesOn"` in `marketplace.json`.
- `marketplace.json` lives at the repo root (`.claude-plugin/marketplace.json`) so `/plugin marketplace add maphnet/n1-plugin` can find it.
- The `git-subdir` source URL must be the full HTTPS URL (`https://github.com/maphnet/n1-plugin`), not the short `owner/repo` form — the short form resolves to SSH (`git@github.com:`) which fails without configured keys.

## Testing

- **Plugin:** `claude --plugin-dir ~/dev/n1-plugin` from any test project; `/reload-plugins` to pick up edits
- **Always test on a separate repo before committing plugin changes**
- **Dogfooding:** use N1 skills on the N1 repo itself
- Run `bash tests/run.sh` before committing. It runs every `tests/test_*.sh` in parallel (`N1_TEST_JOBS` workers, default nproc/2), buffers each file's output and prints it only on failure (`!! <file> FAILED`). `bash tests/run.sh tests/test_a.sh tests/test_b.sh` runs only the named files (paths relative to the repo root) the same way; a named file that does not exist is reported as FAILED. Tests must therefore be safe to run concurrently: every lib helper has a test file under `tests/` that builds throwaway git repos in its own `mktemp -d`, and a test that touches N1 state points `N1_HOME`, `N1_STATE_DIR` and `HOME` into that temp dir instead of the real `$HOME/.n1`.
- Static: `tests/test_host_neutral_skills.sh` fails on any host tool name or host path literal in `skills/` or `agents/`; `tests/test_manifests.sh` checks the manifest versions match.
- Static: `tests/test_skill_no_positional_args.sh` fails on `$<digit>`, `${<digit>}` or `$ARGUMENTS` in any `skills/*/SKILL.md`. Claude Code substitutes `$ARGUMENTS`, `$ARGUMENTS[N]` and `$N` (`$0` is the first argument) in SKILL.md text before the model sees it, so a shell helper's `$1` silently becomes a skill argument (N1-347: `n1-finish <ID> chained` read every config key as `.chained`). Files loaded via Read (`steps/`, `references/`, agents) are not substituted. In SKILL.md shell snippets use `$*` or `"$@"` in helpers, and parse in bash rather than with awk `$0`/`$N`.

`python3 scripts/benchmark.py` is the orchestrator benchmark behind `/n1:n1-benchmark`. `collect` scans all run records under `~/.n1/*/memory/*/telemetry/runs/`, links each completed run to its Claude Code session transcript (via the raw agents file, falling back to project slug plus time window plus ticket ID), extracts human turns, and classifies them heuristically; ambiguous turns are labeled by a Haiku judge in the skill and passed back via `finalize --labels`, which computes metrics (including orchestrator API call counts, bash call counts, and input tokens) and writes a snapshot. `report` renders per-version tables with bootstrap confidence intervals and deltas against the previous snapshot and the pinned baseline (`baseline set <host/version|version>`, validated against the latest snapshot's non-legacy partitions), plus a gate activation rates table (registered decision ids only, see `references/telemetry.md`; headline partition only, shown as `rate% (true/total)`, or `counts unavailable` when run caches are incomplete; gates with <5% activation across collected runs are flagged as removal candidates). State lives in `~/.n1/benchmark/`. Tests: `bash tests/test_benchmark.sh` (integration) and `python3 -m pytest tests/test_benchmark.py` (unit — covers metric classes; not run by `run.sh`).

`python3 scripts/telemetry_analyzer.py` is the run-performance analyzer behind `/n1:n1-telemetry-analyzer`. Subcommands: `collect` (per-run metrics and anomalies), `compare <run-id-a> <run-id-b>` (differential report showing metric deltas between two runs), `refine [--n1-root DIR] [--since] [--until]` (aggregates n1-refine question events from `telemetry/refine.jsonl`; schema in `references/telemetry.md` § Refine question events). `collect` loads merged run records (reusing benchmark.py's `load_runs`/`read_jsonl`), extracts per-run metrics (step durations, agent counts, token totals, tool call counts), detects anomalies (slow steps, token-heavy agents, low cache efficiency, excessive fix cycles), and computes cross-run aggregations (avg/median/P90/min/max) by tier and step. Flags: `--last N` (analyze the N most recent runs, default 20), `--since YYYY-MM-DD` / `--until YYYY-MM-DD` (UTC date window on run start, `--until` inclusive; applied before `--last`), `--projects p1,p2` (filter by project slug), `--deep` (enrich with transcript data), `--attribution` (break down token usage by step category with unattributed overhead; since 5.96.9 step-begin and post-last-step calls count in their step, so earlier-merged records report a higher unattributed share until re-merged), `--out <file>` (write JSON to file instead of stdout). The skill drives the script, formats its JSON output as Markdown summary tables, aggregation tables, anomaly list, and per-run detail breakdowns.

**Backfilling empty `final_outcome` / `estimated_tier`:** run records closed before the version that carries this fix can carry empty values (N1-434). `estimated_tier` is recoverable from `~/.n1/<slug>/memory/<ID>/overview.md` frontmatter `tier`; `final_outcome` from overview `final_outcome:`, else `pr_created` when the `## Pending` section has `pr:`. A done run with no PR is ambiguous (`pr_skipped` vs `escalated`) and needs tracker or PR state. To backfill, append a later `envelope_close` line to `telemetry/raw/steps/<run>.jsonl` (the last one wins in `hooks/telemetry-merge.py`) and re-run `hooks/telemetry-merge.sh`. No script is provided.

`python3 scripts/persona_ab.py --persona <developer|qa-engineer|code-reviewer> --baseline <old.md> --candidate <new.md> [--runs 3] [--seed N]` is the offline paired A/B eval for persona prompt changes. It runs both arms (persona body appended via `--append-system-prompt-file`, isolated with `--setting-sources "" --strict-mcp-config`) on the fixtures in `tests/fixtures/persona-ab/`, shuffled together, and writes `raw.jsonl` (one row per run with its session id; a row without one is rejected and the exit code is 2) and `summary.json` (pass rate per arm, medians over passed runs only, paired comparison on tasks every arm passed on every run) in a per-invocation `persona-ab-<persona>-<UTC stamp>/` subdirectory under `$N1_HOME/scratch/benchmarks/` (the path is printed; summary.json is written even if the run aborts, and the paired section includes a `candidate - baseline` delta). Baseline and candidate must share frontmatter `tools`/`effort`. Claude and checks run with a denylist-scrubbed env (no cloud/GitHub/`*_TOKEN`/`N1_*` vars) and the whole process group is killed on timeout. It makes real, paid `claude -p` calls capped by `--max-budget-usd` per run. Tests: `bash tests/test_persona_ab.sh` (no claude calls).

`python3 scripts/reviewer_recall.py <build|replay|grade|report>` measures code-reviewer recall against pre-push Codex `### Auto-Fixed` findings (N1-629). `build` writes a case file: one row per Auto-Fixed finding (class, one-sentence answer key, severity, replay SHA and its source, diff size from `branch-point`), size-matched control tickets and a seeded tune/test split by ticket; it refuses to overwrite an existing file without `--force`, so the test set stays fixed across persona changes. `replay` runs the current `agents/code-reviewer.md` body with `claude -p` per ticket in a detached worktree at the replay SHA (`--repo` names the clone that holds squash-merged heads), hands the reviewer a pre-computed diff file and read-only tools (`Read,Grep,Glob`), records the persona commit and sha256 in every row, and removes the worktree afterwards; `--split tune|test|all` loops with `--budget-total-usd` and resumes into `--run-dir`. `--rules-dir <dir>` injects the gate rules for code-reviewer (selected and rendered by `lib/rules.sh`, as `review-core.md` does in a live review) into the reviewer prompt; each row records `rules_files` and `rules_sha256`, a helper failure gives an error row instead of a rule-less run, and resuming into a run dir with a different rules digest is refused. `grade` asks a tool-less `claude -p` judge whether each missed finding's answer key was caught and writes `grade-sample.md` for the manual check (confirm by writing the disagreement count to `grade-sample.confirmed`). `report` (no claude calls) writes final-verdict and raw recall with Wilson intervals, the control over-flag rate, exclusions and recurring-miss candidates; it refuses replay rows from mixed persona commits. Env scrub and process-group kill are reused from persona_ab; outputs go to `$N1_HOME/scratch/benchmarks/reviewer-recall-<UTC stamp>/`. `replay` and `grade` make real, paid calls capped by `--max-budget-usd`. Tests: `bash tests/test_reviewer_recall.sh` (fake claude, no paid calls).

## Conventions

- **Skill authoring:** Always use `/writing-skills` skill when creating or modifying skills
- Skills: `skills/<name>/SKILL.md` — auto-discovered, invoked as `/n1:<skill-name>`
- Agents: `agents/<name>.md` — frontmatter requires `name`, `description`, `model`; optional `tools` (comma-separated allowlist of tool identifiers). Agents are dispatched as file-based subagents (by name), so Claude Code **enforces** this allowlist at runtime — it is a real capability boundary, not advisory. MCP tools must be named `mcp__<server>__<tool>`; a human label like "Tracker MCP" grants nothing. Omit `tools` entirely to inherit the orchestrator's full tool set — required when an agent needs config-dynamic tracker MCP tools whose names vary by tracker (e.g. product-analyst). Every agent prompt must include a `## Tool Budget` section (placed immediately before `## Constraints` or `## Hard Stops`) specifying per-tool call caps and a 150-line Read excerpt limit. Developer gets a tier-based table keyed on `{{TIER}}`; all other agents get flat caps calibrated from p80 spawn data.
- Hooks: `hooks/hooks.json` — event declarations, scripts in `hooks/`
- One concern per file
- Skills invoke each other via `**REQUIRED SUB-SKILL:** Use plugin:skill-name` directives
- No Co-Authored-By trailers in commits
- **Timestamps:** Never let the model invent a timestamp — it has no clock and will hallucinate. Date-only needs (spec/plan filenames `YYYY-MM-DD`) use the harness-injected `currentDate`. Precise time (time-of-day, durations) must come from the `date` command, e.g. `date -u +%Y-%m-%dT%H:%M:%SZ`. Don't add timestamp fields unless something actually reads them — file mtime already records "last modified".
- **Test & benchmark artifacts:** Tests/benchmarks that verify committed implementation (unit, integration, e2e tied to acceptance criteria) go in the repo and run in CI. Throwaway probes that only answer a current question (approach micro-benchmarks, repro scripts, viability spikes) go under `$N1_HOME/` (external, never committed) — per-ticket `$N1_HOME/memory/<ID>/{benchmarks,tests}/`, or `$N1_HOME/scratch/{benchmarks,tests}/` when there is no ticket memory. When unsure, default to scratch. Bound into the `solution-architect`, `developer`, and `qa-engineer` personas; concrete paths are passed by the skills at spawn time.
- **Design specs:** Design specs produced by brainstorming are written to per-ticket memory (`$N1_HOME/memory/<ID>/brainstorm.md`) — they are working documents, not committed artifacts.
- **Agent spawns pass memory-file paths:** Skills pass the absolute path to each memory file (e.g. `$MEMORY_DIR/ticket.md`) so agents Read them directly. Exception: the `## Key Decisions`/`## Escalations` slices of overview.md stay inlined. code-reviewer and security-reviewer never modify code and write only their findings file (`review-cr.md`/`review-sec.md`) when given an output path, and the review step builds `review.md` from a verdict/index header plus those files; solution-architect writes `analysis.md` itself; qa-engineer writes `qa.md` itself; developer fix cycles write/replace `## Fix Cycle <N>` sections in `implementation.md` — idempotent upsert, never duplicate.
