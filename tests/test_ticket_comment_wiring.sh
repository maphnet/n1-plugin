#!/usr/bin/env bash
# N1-691: n1-run ticket-comment procedure keeps its gate, verdicts, close rules and is wired from SKILL.md.
set -uo pipefail
cd "$(dirname "$0")/.."
FAIL=0
P=skills/n1-run/procedures/ticket-comment.md

check() { # <label> <fixed-string> <file>
    if grep -qF -- "$2" "$3" 2>/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}

check "SKILL.md sentence" 'When the prompt names tracker tickets and asks to investigate, analyze or check them, follow `procedures/ticket-comment.md` before the final report.' skills/n1-run/SKILL.md
check "N1-690 sentence intact" 'freeform-ticket-filing.md` § Offer' skills/n1-run/SKILL.md
check "gate tracker.mcp empty" '`tracker.mcp` empty' "$P"
check "gate enrichment false" '`ticketEnrichment.enabled` is `false`' "$P"
check "gate headless" '`N1_HEADLESS=1`' "$P"
check "gate prompt forbids" 'the prompt forbids writing to the tracker' "$P"
check "verdict still relevant" '`still relevant`' "$P"
check "verdict already done" '`already done`' "$P"
check "verdict obsolete" '`obsolete`' "$P"
check "verdict needs decision" '`needs decision`' "$P"
check "comment header" '**Investigation Results (N1)**' "$P"
check "close question only for two verdicts" 'Only for verdicts `already done` and `obsolete`' "$P"
check "close option recommended" '1 — Close (Recommended): <evidence>' "$P"
check "close option keep open" '2 — Keep open' "$P"
check "close gate done status" 'tracker.statuses.done' "$P"
if grep -qE 'tracker\.operations|YouTrack' "$P"; then echo "FAIL: close gate reads no op config (N1-758)"; FAIL=1; else echo "PASS: close gate reads no op config (N1-758)"; fi
check "close uses jcm_transitionIssue" 'jcm_transitionIssue' "$P"
check "order sentence" 'close questions are asked first, before the final report' "$P"
check "File tickets last" '`File tickets?`' "$P"
check "report comment posted" 'Comment posted:' "$P"
check "report closed" 'Closed:' "$P"
check "report left open" 'Left open:' "$P"
check "preamble first" 'source ~/.n1/preamble.sh' "$P"

exit $FAIL
