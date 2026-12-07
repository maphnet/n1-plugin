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

check "n1-run sentence" 'A final report of an investigation, analysis, audit or check follows `<N1_ROOT>/references/report-shape.md`.' skills/n1-run/SKILL.md
ORDER='In short.*Next Steps.*Recommendations.*Findings.*Metrics.*Validation.*Background'
checke "deliverable print order" "$ORDER" "$D"
checke "output-gates print order" "$ORDER" "$G"
# The persona contract sits on the same line as the first order sentence; match it alone.
CONTRACT=$(grep -o 'Return Gate 3 block as your compact return.*' "$D")
if printf '%s' "$CONTRACT" | grep -qE "print order $ORDER"; then echo "PASS: compact-return contract order"; else echo "FAIL: compact-return contract order"; FAIL=1; fi
if printf '%s' "$CONTRACT" | grep -qF 'Next steps: none'; then echo "PASS: contract Next steps: none"; else echo "FAIL: contract Next steps: none"; FAIL=1; fi
check "deliverable fallback rewrites Next Steps" 'rewrite In short and Next Steps to `<N1_ROOT>/references/report-shape.md`' "$D"
check "output-gates Next Steps rule" 'Next Steps per `<N1_ROOT>/references/report-shape.md` (`Next steps: none` when empty)' "$G"

# Guard: investigation.md template (file order) is untouched.
ln() { grep -n "^### $1" "$D" | head -1 | cut -d: -f1; }
B=$(ln Background); S=$(ln Summary); M=$(ln Metrics); N=$(ln 'Next Steps')
if [ -n "$B" ] && [ -n "$S" ] && [ -n "$M" ] && [ -n "$N" ] && [ "$B" -lt "$S" ] && [ "$S" -lt "$M" ] && [ "$M" -lt "$N" ]; then echo "PASS: template Background < Summary < Metrics < Next Steps"; else echo "FAIL: template Background < Summary < Metrics < Next Steps"; FAIL=1; fi

exit $FAIL
