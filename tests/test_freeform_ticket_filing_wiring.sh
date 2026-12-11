#!/usr/bin/env bash
# N1-690: free-form ticket filing reference keeps rules F1-F8 and is wired from n1-run and session-start.
set -uo pipefail
cd "$(dirname "$0")/.."
FAIL=0
P=references/freeform-ticket-filing.md

check() { # <label> <fixed-string> <file>
    if grep -qF -- "$2" "$3" 2>/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}

check "Offer heading" '## § Offer' "$P"
check "File heading" '## § File' "$P"
check "headless never asks" 'never ask, never file' "$P"
check "one question with All N" 'All <N> (Recommended)' "$P"
check "one proposal option" 'File it (Recommended)' "$P"
check "F1 one ticket per repo" 'one ticket per repo' "$P"
check "F2 scope and tagging" "ticket-tagging.md\` § Resolve with \`TARGET_REPO\` = that ticket's repo, then § Label after create" "$P"
check "F3 duplicate check create context" 'CONTEXT=create' "$P"
check "F3 skip rule" 'means no create; report `existing: <HIT_ID>`' "$P"
check "F3 Apply Links reuse" 'duplicate-check.md` § Apply Links' "$P"
check "F4 open decisions" '`## Open decisions`; report that ticket as `needs refine`' "$P"
check "F4 plain bullets" 'plain `- ` bullets' "$P"
check "F5 generic summary" 'generic summary, no exploit detail' "$P"
check "F6 Blocks source is blocker" 'source = blocker' "$P"
check "F1 siblings Relates-linked" 'F1 siblings are Relates-linked' "$P"
check "F6 single named ticket Relates" 'Relates each new ticket to it' "$P"
check "F7 cap 10 and unfiled" 'Cap 10 creates' "$P"
check "F7 rest are unfiled" 'the remaining chosen proposals are `unfiled`' "$P"
check "F8 failed line" '`failed: <error>`' "$P"
check "F8 warns and continues" 'warns and continues' "$P"

check "F9 worker offer" '**F9** Workers' "$P"
check "F9 uses spawn-offer" 'spawn-offer.md' "$P"
check "Offer allows the F9 question" 'Ask nothing else before § File' "$P"
check "n1-run sentence" 'freeform-ticket-filing.md` § Offer' skills/n1-run/SKILL.md
TC=$(grep '^TICKET CREATION:' hooks/session-start.sh)
case "$TC" in *freeform-ticket-filing.md*"section File"*) echo "PASS: session-start line"; ;; *) echo "FAIL: session-start line"; FAIL=1;; esac
case "$TC" in *"two or more tickets"*) echo "PASS: session-start two or more"; ;; *) echo "FAIL: session-start two or more"; FAIL=1;; esac

check "scope anchor" '## Free-form creation' references/ticket-scope.md
check "tagging Resolve anchor" '## § Resolve' references/ticket-tagging.md
check "tagging Label anchor" '## § Label after create' references/ticket-tagging.md
check "duplicate Check anchor" '## § Check' references/duplicate-check.md
check "duplicate Apply Links anchor" '## § Apply Links' references/duplicate-check.md
check "followup Append anchor" '§ Append' references/followup-filing.md
check "question-format exists" '# Question Format' references/question-format.md

exit $FAIL
