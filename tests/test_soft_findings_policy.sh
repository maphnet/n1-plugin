#!/usr/bin/env bash
# N1-116: hands-off soft-findings policy after review PASS stays wired through review -> fix -> PR body.
# N1-209: Medium routes — (correctness) Medium -> SOFT-ONLY; other Medium -> Deferred Soft Findings, no developer; FAIL fixes every non-TQ Medium.
# N1-257: [SEC-N] Low deferred at every cycle; ` (pre-existing)` [SEC-N] never FAILs (Medium/Low filed, Critical/High escalate).
set -uo pipefail
cd "$(dirname "$0")/.."
FAIL=0
R=skills/n1-start/steps/review.md
RP=skills/n1-start/procedures/review-preexisting.md
F=skills/n1-start/steps/fix.md
S=skills/n1-start/SKILL.md
source "$(dirname "$0")/persona_split_lib.sh"
ST=$(mktemp -d); trap 'rm -rf "$ST"' EXIT
T=$(split_cat "$ST/tw.md" TW)
C=agents/code-reviewer.md
SR=agents/security-reviewer.md

check() { # <label> <extended-regex> <file>
    if grep -qE -- "$2" "$3" 2>/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}
check_absent() { # <label> <fixed-string> <file>
    if grep -qF -- "$2" "$3" 2>/dev/null; then echo "FAIL: $1"; FAIL=1; else echo "PASS: $1"; fi
}

check "PASS records deferred soft findings" '^\*\*PASS\*\* \(hands-off soft policy, N1-116\).*## Deferred Soft Findings' "$R"
check "route 1: PASS + (correctness) Medium routes to Step 8 SOFT-ONLY" 'title ends ` \(correctness\)` → Step 8 SOFT-ONLY' "$R"
check "route 2: PASS + other Medium deferred, no developer" 'every other non-TQ Medium to `## Deferred Soft Findings` \(no developer' "$R"
check "PASS without (correctness) Medium: no soft pass" 'no `\(correctness\)` Medium → no soft pass' "$R"
check "PASS: in-diff non-Low security findings never soft" 'In-diff non-Low `\[SEC-N\]` is never soft: FAIL → Step 8' "$R"
check "hard findings stay explicit and unchanged" 'always FAIL.*\(unchanged\)' "$R"

check "FAIL path paragraph exists" '^\*\*FAIL\*\*: spawn' "$F"
check "SOFT-ONLY paragraph exists" '^\*\*SOFT-ONLY\*\*' "$F"
check "soft pass recorded with (soft) heading" '## Fix Cycle <N> \(soft\)' "$F"
check "soft pass skips counter and re-review" 'no `review_fix_cycle` increment, no re-review' "$F"
check "soft pass deferrals still filed" 'SOFT-ONLY.*Findings deferred' "$F"
check "SOFT-ONLY scope is (correctness) Medium only" 'scope: non-TQ Medium titled `\(correctness\)` only' "$F"

check "pipeline table names the soft pass" 'FIX \(if FAIL or soft pass\)' "$S"
check "PR body lists deferred soft findings" '## Deferred Soft Findings.*## Review Notes' "$T"
check "review FAIL: in-diff non-Low [SEC-N]" 'above\); also any in-diff non-Low .\[SEC-N\].' "$R"
check "fix FAIL spawn passes in-diff non-Low [SEC-N]" 'also every in-diff non-Low `\[SEC-N\]`' "$F"
check "route 3: FAIL scope fixes every non-TQ Medium except pre-existing in the same pass" 'also every in-diff non-Low `\[SEC-N\]` and every non-TQ Medium except ` \(pre-existing\)`, fixed in this same pass' "$F"
check "fix increment block labeled FAIL-only" 'FAIL-only \(the next two blocks; SOFT-ONLY skips' "$F"
check "fix Return to Step 7 labeled FAIL-only" 'FAIL-only: return to Step 7' "$F"
check "tech-writer excludes [SEC-N] from bullets" 'Omit `\[SEC-N\]`' "$T"

check "soft pass adds unfixed Medium to deferred list" 'Medium it left unfixed.*Deferred Soft Findings' "$F"
check "deferred list takes only Low XREPO" 'Low `\[XREPO-N\]`' "$R"
check "code-reviewer marks correctness Mediums" '^- \*\*Correctness marker:\*\*.*` \(correctness\)`' "$C"

# N1-261: no unreviewed soft pass after a FAIL fix cycle
check "review: SOFT-ONLY route only at review_fix_cycle 0, defer at >=1" 'Step 8 SOFT-ONLY \(one developer pass, no re-review\) only when `review_fix_cycle` is 0 or absent.*`review_fix_cycle>=1`.*defer it, no developer' "$R"
check "fix: Cap gate defers SOFT-ONLY at REVIEW_FIX_CYCLE>=1" '^\*\*Cap gate\*\*.*SOFT-ONLY with `FIX_GATE` not `allow` or `REVIEW_FIX_CYCLE>=1`.*Deferred Soft Findings' "$F"

# N1-257
check "review FAIL: SEC Low and pre-existing never FAIL" 'never a `\[SEC-N\]` Low or ` \(pre-existing\)`' "$R"
check "review FAIL: pre-existing Critical/High [SEC-N] exempt under auto-accept" 'except a ` \(pre-existing\)` `\[SEC-N\]`: \*\*Pre-existing\*\* above' "$R"
check_absent "SEC Low deferral no longer gated on fix cycle" 'Low `\[SEC-N\]` only when `review_fix_cycle>=1`' "$R"
check "SEC Low deferred at every cycle incl. 0" '`\[SEC-N\]` Low too, at every cycle incl\. 0' "$R"
check "pre-existing never listed as soft" 'Never list a ` \(pre-existing\)` finding not treated as in-diff \(filed above\); a downgraded one is an ordinary `\[SEC-N\]`' "$R"
check "pre-existing handled before routing on PASS or FAIL" '^\*\*Pre-existing\*\* \(PASS or FAIL, before routing\)' "$RP"
check "pre-existing Medium/Low filed via followup-filing" 'Medium/Low: append to `## Follow-ups` per `<N1_ROOT>/references/followup-filing\.md` § Append \(source `review`\)' "$RP"
check "pre-existing Critical/High escalates" 'Critical/High or any other or unparsed severity: § Autonomy Gate' "$RP"
check "pre-existing prompt: Fix now recommended with external evidence (N1-284)" '1\. Fix now \(Recommended\): treat as in-diff.*NIST SP 800-218 RV\.2.*2\. File as follow-up \(§ Append\) and proceed: works when ' "$RP"
check_absent "pre-existing prompt: no equivalence sentence (N1-284)" 'No recommendation.' "$RP"
check "non-pre-existing hard findings still FAIL" 'Other Critical/High/`\[RULE-N\]` always FAIL' "$R"
check "Exhausted gate: interactive in-diff non-Low SEC blocks auto-resolve" 'interactive with no open in-diff non-Low `\[SEC-N\]` or security-class finding' "$F"

check "security-reviewer marks pre-existing findings" '^- \*\*Pre-existing marker:\*\*.*` \(pre-existing\)`' "$SR"
check "security-reviewer Index title carries the marker" 'when the Pre-existing marker constraint applies, end `<title>` with ` \(pre-existing\)`; never otherwise' "$SR"
check "fix scope: pre-existing SEC filed by user excluded from Critical+High" 'Critical\+High \(except a ` \(pre-existing\)` `\[SEC-N\]` the user filed;' "$F"
check "fingerprints: pre-existing SEC not treated as in-diff excluded" 'never a ` \(pre-existing\)` one not treated as in-diff' "$R"
check "pre-existing marker downgraded when in a changed hunk" 'lies in a changed hunk or in a file the diff adds' "$RP"
check "pre-existing gate skips titles already in Follow-ups" 'Skip a finding whose title is already in `## Follow-ups`' "$RP"
check "pre-existing unknown severity escalates" 'any other or unparsed severity: § Autonomy Gate' "$RP"
check "pre-existing failed diff means no downgrade (N1-275)" 'non-zero exit or empty output: no diff, every marked `\[SEC-N\]` counts as in-diff \(no downgrade\)' "$RP"
check "pre-existing command has no pathspec or finding text" 'no pathspec, never put a finding path or title in a command' "$RP"
check "pre-existing unparsable file:line fails closed" 'missing or unparsable `file:line` counts as in-diff' "$RP"

# N1-703: trigger per finding, same-class merge, coincident conditions
check "code-reviewer: Trigger field in Critical/High/Medium template" '^  - Trigger: <input, state or call path' "$C"
check "code-reviewer: Locations field for merged findings" '^  - Locations: <path>:<line>, <path>:<line>' "$C"
check "code-reviewer: trigger rule drops or downgrades a finding without trigger" '^- \*\*Trigger rule:\*\*.*No trigger: drop the finding, or report it as Low when it is a hardening note' "$C"
check "code-reviewer: trigger judged by reachability, not traffic" 'reachability in the changed code, not traffic' "$C"
check "code-reviewer: same-class rule lists every location" '^- \*\*Same-class rule:\*\* one `\[CR-N\]` per defect class.*`Locations:` lists every location of that class in the diff' "$C"
check "code-reviewer: primary location and title stable across cycles" 'keep the same ID, title and primary location in the Index' "$C"
check "code-reviewer: coincident unlikely conditions are Low" '^- \*\*Coincident-conditions rule:\*\*.*several unlikely conditions.*is Low' "$C"
check "code-reviewer: Index line carries one location" 'Each Index line carries one location: the primary `File:`' "$C"
check "code-reviewer: example finding has a trigger" '^- Trigger: any request with an unknown or expired token' "$C"

check "fix FAIL: a Locations finding is fixed at every location in one line" 'never defer one\. A finding with `Locations:` covers every listed location in its one line\.' "$F"

exit $FAIL
