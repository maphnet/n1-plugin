#!/usr/bin/env bash
# N1-693: n1-run ticket-status-watch procedure keeps its launch, notice and Never rules and is wired from SKILL.md.
set -uo pipefail
cd "$(dirname "$0")/.."
FAIL=0
P=skills/n1-run/procedures/ticket-status-watch.md

check() { # <label> <fixed-string> <file>
    if grep -qF -- "$2" "$3" 2>/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}

check "SKILL.md sentence" 'When the user asks to re-check or wait for tracker tickets, or the final report waits on named open tickets, follow `procedures/ticket-status-watch.md`.' skills/n1-run/SKILL.md
check "N1-690 sentence intact" 'freeform-ticket-filing.md` § Offer' skills/n1-run/SKILL.md
check "N1-691 sentence intact" 'follow `procedures/ticket-comment.md` before the final report' skills/n1-run/SKILL.md
check "status print" '`<KEY> <status>`' "$P"
check "headless no watch" '`N1_HEADLESS=1`: print the status lines and start no watch' "$P"
check "pr-only notice" 'Status watch: no tracker HTTP endpoint, checking PR state only.' "$P"
check "launch function argv" 'n1_ticket_status_watch "$@"' "$P"
check "launch print" 'Watching <KEYS> every 30 min for up to 3h; I will report when all are resolved.' "$P"
check "no offer" 'No offer, no question.' "$P"
check "supersede lists all open keys" 'list every key that is still open' "$P"
check "notice RESOLVED" '`RESOLVED <KEYS>`' "$P"
check "resolved only user-named action" 'an action the user named in this session' "$P"
check "notice TIMEOUT" '`TIMEOUT resolved: <A>; open: <B>`' "$P"
check "keep watching text" 'Say "keep watching" to start another 3h watch.' "$P"
check "Never heading" '## Never' "$P"
check "Never pipeline run" 'start `/n1:n1-start`, `/n1:n1-queue` or any other pipeline run' "$P"
check "Never status change" 'change a ticket status' "$P"
check "Never tracker comment" 'post a tracker comment' "$P"
check "not ticket-comment" '`procedures/ticket-comment.md` does not apply' "$P"
check "preamble first" 'source ~/.n1/preamble.sh' "$P"

exit $FAIL
