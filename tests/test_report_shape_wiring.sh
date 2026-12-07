#!/usr/bin/env bash
# N1-694: report-shape reference keeps the two-block rule and is wired from n1-run and investigation Gate 3.
set -uo pipefail
cd "$(dirname "$0")/.."
FAIL=0
P=references/report-shape.md
D=skills/n1-start/steps/investigation-deliverable.md
G=skills/n1-start/procedures/output-gates.md

check() { # <label> <fixed-string> <file>
    if grep -qF -- "$2" "$3" 2>/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}
checke() { # <label> <regex> <file>
    if grep -qE -- "$2" "$3" 2>/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}

check "In short block" '**In short**' "$P"
check "three sentence cap" 'at most 3 sentences' "$P"
check "Next steps block" '**Next steps**' "$P"
check "recommended marker" '(recommended)' "$P"
check "empty next steps" 'Next steps: none' "$P"
check "no contradiction rule" 'The two blocks hold nothing the details contradict or lack' "$P"

check "n1-run pointer" 'references/report-shape.md' skills/n1-run/SKILL.md
ORDER='In short.*Next Steps.*Recommendations.*Findings.*Metrics.*Validation.*Background'
checke "deliverable print order" "$ORDER" "$D"
checke "output-gates print order" "$ORDER" "$G"
check "deliverable cites reference" 'report-shape.md' "$D"
check "output-gates cites reference" 'report-shape.md' "$G"

# Guard: investigation.md template (file order) is untouched.
S=$(grep -n '^### Summary' "$D" | head -1 | cut -d: -f1)
M=$(grep -n '^### Metrics' "$D" | head -1 | cut -d: -f1)
if [ -n "$S" ] && [ -n "$M" ] && [ "$S" -lt "$M" ]; then echo "PASS: template Summary before Metrics"; else echo "FAIL: template Summary before Metrics"; FAIL=1; fi

exit $FAIL
