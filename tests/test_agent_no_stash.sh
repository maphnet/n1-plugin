#!/usr/bin/env bash
# tests/test_agent_no_stash.sh -- N1-704: personas that can run git write commands must carry the no-`git stash` rule
# (worktrees share one stash stack), and no agent or skill text may tell a persona to run `git stash`.
# Run: bash tests/test_agent_no_stash.sh
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS + 1)); }
no() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

RULE='all worktrees of a repository share one stash stack'
ALT='commit it on the branch or write a patch file under the ticket memory directory'
for p in developer qa-engineer implementer ci-worker local-testing-worker pr-worker tail-worker; do
    f="agents/$p.md"
    if grep -qF 'git stash' "$f" && grep -qF "$RULE" "$f" && grep -qF "$ALT" "$f"; then ok "$f states the no-stash rule, reason and alternative"; else no "$f lacks the no-stash rule"; fi
done

# Other mentions must be prohibitions; flag any line that runs `git stash` without a never/not marker.
bad=$(grep -rniE 'git stash' agents skills | grep -viE 'never|do not|don.t|no `git stash`|not use' || true)
if [ -z "$bad" ]; then ok "no agent or skill text instructs git stash"; else no "text instructs git stash: $bad"; fi

echo "Passed: $PASS Failed: $FAIL"
[ "$FAIL" -eq 0 ]
