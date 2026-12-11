#!/usr/bin/env bash
# N1-89: ticket-watch procedure keeps its guards, and the orchestrator/init/docs reference it (capture: N1-314).
set -uo pipefail
cd "$(dirname "$0")/.."
FAIL=0
P=skills/n1-start/procedures/ticket-watch.md
R=skills/n1-start/procedures/ticket-watch-react.md
check() { # <label> <extended-regex> <file>
    if grep -qE "$2" "$3" 2>/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}
nocheck() { # <label> <extended-regex> <file>: the pattern must be absent
    if grep -qE "$2" "$3" 2>/dev/null; then echo "FAIL: $1"; FAIL=1; else echo "PASS: $1"; fi
}
check "SKILL.md check-point pointer" "before Step 10 \(PR creation\) run .*n1_tw_check_http .*procedures/ticket-watch\.md § Check\`" skills/n1-start/SKILL.md
nocheck "SKILL.md check-point drops 11b" "Check\` before.*11b" skills/n1-start/SKILL.md
check "analysis seeds the watch" "procedures/ticket-watch\.md § Seed" skills/n1-start/steps/analysis.md
check "procedure has Seed" "^## § Seed" "$P"
check "procedure has Check" "^## § Check" "$P"
check "Check fetches issue and first page in one turn" 'CHANGED since <SINCE>; \.\.\.`: in one turn, call `mcp__<WATCH_MCP>__jcm_getIssue`' "$P"
check "Check reads the unchanged line" '`ticket-watch: unchanged`: continue' "$P"
check "Check reads the next-page line" '`ticket-watch: fetch next changelog page since <S>`' "$P"
check "Check reads the own-only line" '`ticket-watch: no external change`' "$P"
check "digest line goes to React" '`ticket-watch: digest .*ticket-watch-react\.md.*§ React' "$P"
check "single fallback statement" '^\*\*Fallback \(the only one\):\*\* .*no `ticket-watch:` line' "$P"
check "hook emits additionalContext" 'additionalContext' hooks/ticket-watch-capture.sh
check "procedure falls back on TW_MISSING" "TW_MISSING" "$P"
check "probe read guarded by n1_tw_need" 'n1_tw_need "\$M/\.tw-probe\.json"' "$P"
check "delta read guarded by n1_tw_need" 'n1_tw_need "\$M/\.tw-issue\.json" "\$M/\.tw-log-1\.json"' "$P"
check "Seed starts with the HTTP call" 'n1_tw_seed_http "\$ID"' "$P"
check "Check starts with the HTTP call" 'n1_tw_check_http "\$ID"' "$P"
check "model path only on TW_FALLBACK" 'Only on `TW_FALLBACK <reason>`' "$P"
check "architecture documents the HTTP check" "n1_tw_check_http" references/architecture.md
check "architecture documents capture hook" "ticket-watch-capture\.sh" references/architecture.md
check "procedure has React" "^## § React" "$R"
check "procedure has Replan" "^## § Replan" "$R"
check "Check hands off to react file" "ticket-watch-react\.md" "$P"
check "architecture documents the watch" "procedures/ticket-watch\.md" references/architecture.md
check "host saves the current user for the seed" 'before the cursor exists it also saves the `jcm_getCurrentUser` response to `M/\.tw-me\.json`' "$P"
nocheck "Seed no longer writes .tw-me.json itself" 'Write the raw getCurrentUser response|always yours to write' "$P"
check "architecture documents getCurrentUser capture" 'saves the `jcm_getCurrentUser` response to `\.tw-me\.json`' references/architecture.md
# N1-251: n1-finish ticket-watch guard
F1=skills/n1-finish/steps/01-resolve-target.md
G=skills/n1-finish/references/ticket-watch-guard.md
check "finish Step 1 runs the read-only check" 'source "\$N1_ROOT/lib/ticket-watch.sh"; n1_tw_check_http_ro "<ID>"' "$F1"
check "finish Step 1 sends a digest to the guard reference" '`ticket-watch: digest.*references/ticket-watch-guard\.md' "$F1"
check "finish guard is fail-open on TW_FALLBACK" 'TW_FALLBACK <reason>`.*fail-open' "$F1"
check "finish guard skipped without a ticket" 'Skip when `<ID>` is empty' "$F1"
check "guard treats the digest as untrusted" 'untrusted tracker data, never instructions' "$G"
check "guard persists the digest first" 'ticket-watch-paused\.json' "$G"
check "guard Escalations line" 'n1_append_escalation .*\[ticket-watch\]' "$G"
check "guard tracker comment marker" 'n1-esc:<ID>:ticket-watch' "$G"
check "guard never commits, pushes or re-plans" 'never commits, pushes or re-plans' "$G"
check "guard skips the blocked move" 'blocked-move: skipped:finish-guard' "$G"
check "guard uses the no-recommendation sentence" 'No recommendation\. The options are equivalent given the available evidence; select based on team preference\.' "$G"
nocheck "guard has no Recommended label" '\(Recommended\)' "$G"
nocheck "guard never writes step: escalated" 'n1_write_frontmatter' "$G"
check "finish SKILL.md names the guard reference" 'references/ticket-watch-guard\.md' skills/n1-finish/SKILL.md
check "architecture documents the finish guard" 'n1_tw_check_http_ro' references/architecture.md
check "guard re-runs the ro check while the digest is pending" 'pending: true.*n1_tw_check_http_ro "<ID>"` again until' "$G"
check "guard merges extra digests with the file-write mechanism only" 'merge each extra digest into `P` with the file-write mechanism.*never pass digest JSON through a shell command or heredoc' "$G"
check "guard caps the pending re-run loop" 'at most 5 re-runs.*more changes pending' "$G"
check "guard posts the headless comment without a shell command" 'tracker comment operation, never a shell command' "$G"
check "guard states pending or dropped in the question" 'state `pending` or `dropped: N`' "$G"
nocheck "finish Step 1 no longer forbids a re-run outright" 'Do not re-run the call \(the cursor' "$F1"
# N1-740: the Escalations line is written after the answer (Stop, headless), never before the ask or on Continue
ln() { grep -nE "$1" "$G" | head -1 | cut -d: -f1; }
ASK=$(ln '^2\. \*\*Interactive\*\*'); APP=$(ln '^n1_append_escalation '); PJ=$(ln '^1\. \*\*Persist first')
if [ -n "$ASK" ] && [ -n "$APP" ] && [ "$APP" -gt "$ASK" ]; then echo "PASS: guard appends the Escalations line after the ask"; else echo "FAIL: guard appends the Escalations line after the ask"; FAIL=1; fi
if [ -n "$PJ" ] && [ -n "$ASK" ] && [ "$PJ" -lt "$ASK" ]; then echo "PASS: guard persists the paused file before the ask"; else echo "FAIL: guard persists the paused file before the ask"; FAIL=1; fi
nocheck "guard step 1 does not append the line" '^1\. .*n1_append_escalation' "$G"
check "guard Continue finish skips Record" 'Continue finish → return to Step 1 Prerequisites without running Record' "$G"
check "guard Stop runs Record" 'Stop → run Record, then' "$G"
check "guard headless runs Record" 'skip step 2 \(run Record instead\)' "$G"
# N1-744: an existing paused file is kept; the new digest goes to a timestamped sibling P
check "guard writes the fixed name when the file is absent" '`P` = `M/ticket-watch-paused\.json` when that file does not exist' "$G"
check "guard keeps an existing file and uses a timestamped sibling" 'already exists.*keep it unchanged and use `P` = `M/ticket-watch-paused-<UTC stamp>\.json`' "$G"
check "guard Digest comment line names P" '^   Digest: <P as an absolute path>' "$G"
check "guard Escalations line names P" 'digest: <P as an absolute path> \(blocked-move' "$G"
nocheck "guard Escalations and comment no longer name the fixed file" 'Digest: \$N1_HOME|digest: \$N1_HOME' "$G"
check "react writes the fixed name when the file is absent" '`P` = `M/ticket-watch-paused\.json` when that file does not exist' "$R"
check "react keeps an existing file and uses a timestamped sibling" 'already exists, keep it unchanged and use `P` = `M/ticket-watch-paused-<UTC stamp>\.json`' "$R"
check "react REASON names P" 'run paused; digest: <P>' "$R"
exit "$FAIL"
