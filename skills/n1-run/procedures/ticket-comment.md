# Ticket Comment (n1-run)

Runs after the investigation and before the final report, once per ticket key. Order when the run also proposes tickets: close questions are asked first, before the final report; `File tickets?` (`<N1_ROOT>/references/freeform-ticket-filing.md` § Offer) stays the single question that ends the report.

1. **Trigger.** The prompt names a key matching `^[A-Z][A-Z0-9_]*-[0-9]+$` and asks to investigate, analyze or check it. Otherwise do nothing.
2. **Gate** (skip all writes and report the reason if any holds): `tracker.operations.addComment` empty; `ticketEnrichment.enabled` is `false`; `N1_HEADLESS=1`; the prompt forbids writing to the tracker.

```bash
source ~/.n1/preamble.sh
HAS_COMMENT=$(n1_config_val ".tracker.operations.addComment" "$N1_HOME/config.json")
ENRICHMENT_ENABLED=$(n1_config_val ".ticketEnrichment.enabled" "$N1_HOME/config.json")
echo "HAS_COMMENT=$HAS_COMMENT ENRICHMENT_ENABLED=$ENRICHMENT_ENABLED N1_HEADLESS=${N1_HEADLESS:-0}"
```

3. **Verdict.** One of `still relevant`, `already done`, `obsolete`, `needs decision`, with one evidence sentence. No evidence means `needs decision`.
4. **Comment.** One addComment per ticket: `**Investigation Results (N1)**\n**Question:** ...\n**Verdict:** <verdict>: <evidence sentence>\n**Summary:** ...(max 3 sentences)\n**Findings:** ...(max 10 bullets)\n**Recommendations:** ...\n**Next Steps:** ...`. No secrets, raw logs or personal data. On failure: warn, continue, report `Comment failed: <KEY>`.
5. **Close gate** (before any close question): `tracker.mcp` configured AND `tracker.statuses.done` present AND `tracker.operations.moveStatus` exists. If any is missing, ask nothing and report `Left open: <KEY> (no done transition configured)`.

```bash
source ~/.n1/preamble.sh
TRACKER_MCP=$(n1_config_val ".tracker.mcp" "$N1_HOME/config.json")
DONE_STATUS=$(n1_config_val ".tracker.statuses.done" "$N1_HOME/config.json")
HAS_MOVE=$(n1_config_val ".tracker.operations.moveStatus" "$N1_HOME/config.json")
echo "TRACKER_MCP=$TRACKER_MCP DONE_STATUS=$DONE_STATUS HAS_MOVE=$HAS_MOVE"
```

6. **Close question.** Only for verdicts `already done` and `obsolete`, asked after the comment and only when the step 5 gate passed; a failed comment post does not block it, because the verdict and evidence are known and shown in the question, in the layout of `<N1_ROOT>/references/question-format.md`. Ask the user (groups of 4 when more tickets qualify):

       Close <KEY>? <verdict>: <evidence sentence>
       1 — Close (Recommended): <evidence>
       2 — Keep open: works when the ticket still needs a human check

7. **Close.** Only after the user answers `1 — Close` for that ticket; `Keep open`, no answer or any other reply leaves it open. Jira: getTransitions, find the done transition, moveStatus. YouTrack: moveStatus with the done state. Post no second comment. On failure: print the error and leave the ticket open.
8. **Report.** Per ticket: `Comment posted: <KEY>`, `Comment failed: <KEY>` or the skip reason; `Closed: <KEY>` or `Left open: <KEY>`.
