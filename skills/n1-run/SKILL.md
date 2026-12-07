---
name: n1-run
description: "Run a prompt with N1 project context — escape hatch from the full n1-pipeline."
---

# N1 Run

## N1_HOME Resolution

```bash
source ~/.n1/preamble.sh
[ -n "$N1_HOME" ] && echo "N1_HOME=$N1_HOME" || echo N1_NOT_CONFIGURED
```

If the output shows `N1_NOT_CONFIGURED` — N1 is not configured. Tell the user: "N1 is not configured. Run `/n1:n1-init` first." **STOP.**

All config reads use `n1_*_val` helpers (never cat config.json). All memory paths use `$N1_HOME/memory/$ID/`.

## Execute

Apply the user's prompt directly. Choose the appropriate approach based on what the prompt asks for — do not force a specific persona or subagent. When the final report proposes tracker tickets, follow `<N1_ROOT>/references/freeform-ticket-filing.md` § Offer. When the prompt names tracker tickets and asks to investigate, analyze or check them, follow `procedures/ticket-comment.md` before the final report. When the user asks to re-check or wait for tracker tickets, or the final report waits on named open tickets, follow `procedures/ticket-status-watch.md`. A final report of an investigation, analysis, audit or check follows `<N1_ROOT>/references/report-shape.md`.
