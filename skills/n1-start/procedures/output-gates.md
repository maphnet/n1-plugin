# Procedure: Output Gates

Between gates: emit nothing. No step announcements, no routing echoes. Only: 1) Blocking prompts. 2) Warnings/escalations. 3) Fix-loop iterations (one line: `<ID> · <loop-name> fix cycle <N>/<MAX>`). 4) The three gates. 5) The intake brief.

Cut 30% of what's left before emitting a gate.

| Surface | Budget |
|---|---|
| Gate 1 | 12 lines, ~700 characters |
| Gate 2 | 15 lines, ~800 characters |
| Gate 3 | 20 lines, ~1 200 characters |
| Any inter-gate line (except the intake brief) | 1 line, 20 words |

### Gate 1 — Task Orientation

Emitted: after analysis, on resume, post-compaction.

```
=== <ID> ===
<TITLE>

<CONTEXT_BLOCK>

Tier: <TIER> · Files: ~<FILES_CHANGED> · Blast radius: <BLAST_RADIUS>
Pipeline: <resolved step list, comma-separated> — if `SIMPLE_PATH=true`: `analysis → developer → qa → review → pr (simple-path)`
Workspace: <WORKTREE_PATH> (<BRANCH>)
<TICKET_URL — omit if empty>
===
```

Resume/post-compaction: replace metadata with `Tier: <TIER> · Step: <CURRENT_STEP> · Files: ~<FILES_CHANGED>`. Absorbs: routing echoes, investigation-mode announcement, worktree-path lines, ticket URL.

Headless (`N1_HEADLESS=1`): Gate 1 is not a stopping point — print it, then continue the run into the next pipeline step. Do not end the turn.

### Gate 2 — Pre-Implementation Brief

Emitted: after plan, before implementation (plan path and `planning_need: direct`).

```
=== <ID> — plan ===
<intent paragraph — 2-3 sentences, product language, no symbol or path names>

Files:
  <path> — add|modify|delete|test

Risk: <one line>
===
```

`planning_need: direct`: source intent from brainstorm.md; emit `Files: (direct path — determined during implementation)`.

### Gate 3 — Done/Tested Summary

Emitted: at end of FINALIZE MEMORY after `n1_active_run_clear`.

```
=== <ID> — done ===
Implemented:
  <what user can now do or what stopped being broken — product language>

Tested:
  $ <verbatim command>
  <verbatim result line>

  <STEP>: SKIPPED — <reason>

Follow-ups: <KEY>, <KEY> (existing: <HIT_ID>) (+N unfiled) — omit if § File skipped; flag `Security-relevant` ones
Ticket: <TICKET_URL — omit if empty>
PR: <url>
===
```

Never close Gate 3 with an offer or question to fix Codex findings or file follow-ups (filed by `followup-filing.md`); unfixed Codex items are informational only, whether or not triage ran.

Rules: 1) Verbatim commands/results from qa.md/local-testing.md. 2) Skipped steps printed; for local testing skipped with `no_live_verification`, print the stub's line `Local testing: not run — no live verification configured for this project`. 3) `Ticket:` omitted when `ticket_url` is empty. 4) `PR:` is Gate 3's final field.

**Investigation-mode:** use `=== <ID> — done ===`; print In short (the Summary) and Next Steps per `<N1_ROOT>/references/report-shape.md` (`Next steps: none` when empty), Recommendations, Findings (capped), Metrics, the Validation summary line, Background last, from `investigation.md`. Append `Ticket: <TICKET_URL>` (omit if empty). Add the `Follow-ups:` line as in Gate 3 (omit if § File skipped). Full text pointer if Findings exceed budget.

### Wait Contract

After dispatching any agent persona, the orchestrator MUST idle until the agent tool call returns its result. During the wait:
- Do NOT read ahead to subsequent pipeline steps
- Do NOT re-read the plan, analysis, or skill text
- Do NOT poll for status, check files, or run bash commands
- Do NOT emit progress messages or summaries
- If the dispatch returns before the result, end the turn with no text and no tool call: that empty end-of-turn is the wait, never a status turn
- A notification for a persona you did not dispatch (a nested one), or a subagent "finished" notice whose text only says it is waiting (e.g. "wait for its next notification", "waiting on its own background work"), or that lacks that persona's documented final status (implementer: a DONE or BLOCKED status line), is not a result: resume the owning subagent (the one you dispatched in this step) by its id via the host message mechanism, asking it to continue and report when its dispatched persona is done, then idle again. If that subagent already returned its final result, ignore the stray notice. Never let such a notice end the step or the run while plan tasks remain.

The host runtime dispatch mechanism handles completion notification.
