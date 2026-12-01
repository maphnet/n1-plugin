#!/usr/bin/env bash
# N1-584: n1-finish files follow-ups for open "For Human Review" findings of a non-PASS review.
set -uo pipefail
cd "$(dirname "$0")/.."
FAIL=0
S=skills/n1-finish/steps/04-close-ticket.md
source lib/config.sh
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

check() { # <label> <extended-regex> <file>
    if grep -qE -- "$2" "$3" 2>/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}
expect() { # <label> <expected> <actual>
    if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (got: $3)"; FAIL=1; fi
}

cat > "$T/fail.md" <<'EOT'
### Verdict: FAIL

## Findings
- [CR-9] High a.sh:1 — not in the human section

## For Human Review
- [CR-1] High a.sh:3 — First finding
- [SEC-2] Medium b.sh:9 — Second finding
- [FIX-CAP] fix cap reached
- [UNREVIEWED-HEAD] head not reviewed
prose line

## Other
- [CR-8] Low c.sh:2 — after the section
EOT
expect "FAIL review prints only finding lines" \
    $'- [CR-1] High a.sh:3 — First finding\n- [SEC-2] Medium b.sh:9 — Second finding' \
    "$(n1_unresolved_review_findings "$T/fail.md")"

{ echo "### Verdict: PASS"; echo "## For Human Review"; echo "- [CR-1] Low x — y"; } > "$T/pass.md"
expect "PASS verdict prints nothing" "" "$(n1_unresolved_review_findings "$T/pass.md")"
printf '### Verdict: FAIL\n## Findings\n- [CR-1] x — y\n' > "$T/nosec.md"
expect "no section prints nothing" "" "$(n1_unresolved_review_findings "$T/nosec.md")"
printf '### Verdict: FAIL\n## For Human Review\n\n## Next\n- [CR-1] x — y\n' > "$T/empty.md"
expect "empty section prints nothing" "" "$(n1_unresolved_review_findings "$T/empty.md")"
printf '### Verdict: FAIL\r\n## For Human Review\r\n- [CR-1] Medium a.sh:3 — t\r\n' > "$T/crlf.md"
expect "CRLF heading and line stripped" "- [CR-1] Medium a.sh:3 — t" "$(n1_unresolved_review_findings "$T/crlf.md")"
printf '### Verdict: PASS\r\n## For Human Review\r\n- [CR-1] Medium a.sh:3 — t\r\n' > "$T/crlfpass.md"
expect "CRLF PASS verdict yields nothing" "" "$(n1_unresolved_review_findings "$T/crlfpass.md")"
printf '### Verdict: FAIL\n## For Human Review  \n- [CR-1] Medium a.sh:3 — t\n' > "$T/sp.md"
expect "trailing-space heading matches" "- [CR-1] Medium a.sh:3 — t" "$(n1_unresolved_review_findings "$T/sp.md")"
expect "missing file prints nothing" "" "$(n1_unresolved_review_findings "$T/none.md")"
n1_unresolved_review_findings "$T/none.md"; expect "missing file rc 0" 0 $?
n1_unresolved_review_findings ""; expect "empty path rc 0" 0 $?

check "04 names the helper" 'n1_unresolved_review_findings' "$S"
check "04 follows Append and File with source review" 'followup-filing\.md` § Append \(source `review`\) and § File' "$S"
check "04 flags security findings" 'Security-relevant:' "$S"
check "04 is warn-only" 'warn and continue; never stop and never prompt' "$S"
check "04 writes no detail file" 'no detail file' "$S"
if awk '/Unresolved review findings/{a=NR} /Hard-skip gate/{h=NR} END{exit !(a&&h&&a<h)}' "$S"; then
    echo "PASS: block precedes the Hard-skip gate"; else echo "FAIL: block precedes the Hard-skip gate"; FAIL=1; fi
check "handoff still names 04-close-ticket" '04-close-ticket\.md' skills/n1-finish/steps/handoff.md

exit $FAIL
