#!/usr/bin/env bash
# N1-701/N1-749: Atlassian init writes and the Operation Gap Check backfills tracker.operations.batchRead; jc-mcp configs use lib/config.sh defaults.
set -uo pipefail
cd "$(dirname "$0")/.."

FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }
check() { # <label> <fixed-string> <file>
    if grep -qF -- "$2" "$3" 2>/dev/null; then pass "$1"; else fail "$1"; fi
}

G=skills/n1-init/steps/01-prerequisites.md
T=skills/n1-init/steps/03-tracker.md
A=references/architecture.md
DETECT=$(grep -o "HAS_BATCH_READ=\$(jq -r '[^']*'" "$G" | head -1 | sed "s/^HAS_BATCH_READ=\$(jq -r '//; s/'\$//")
FILTER=$(grep -o "'\.tracker\.operations\.batchRead |= [^']*'" "$G" | head -1 | sed "s/^'//; s/'\$//")

# ---- skill and doc text ----
check "gap check gates on exposed tool" 'exposes `mcp__<server>__jcm_getIssues`' "$G"
check "gap check option 1 is recommended with evidence" '1 — Add batchRead (jcm_getIssues) (Recommended: the tool list exposes jcm_getIssues on <server>)' "$G"
check "gap check names the title-only effect" 'Without it, n1-queue goal mode ranks tickets from titles only.' "$G"
[ "$(grep -cF '"batchRead": "jcm_getIssues"' "$T")" = 1 ] && pass "only the Atlassian operations block maps batchRead (N1-749)" || fail "only the Atlassian operations block maps batchRead (N1-749)"
check "gap check reads tracker.mcp" "TRACKER_MCP=\$(jq -r '.tracker.mcp // empty' \"\$CFG\")" "$G"
check "gap check skips jc-mcp configs (N1-749)" 'Skip the whole check when `TRACKER_MCP` ends in `jc-mcp`' "$G"
check "init notes YouTrack leaves batchRead unmapped" 'YouTrack: `batchRead` is not mapped' "$T"
check "architecture row lists jcm_getIssues" '`jcm_getIssues` (batchRead, optional)' "$A"
check "architecture documents batchRead" 'Optional `tracker.operations.batchRead`' "$A"

if [ -z "$DETECT" ] || [ -z "$FILTER" ]; then
    fail "detection and patch extractable from skill"
    exit 1
fi

# ---- gap detected ----
got=$(printf '%s' '{"tracker":{"type":"jira","operations":{"readTicket":"x"}}}' | jq -r "$DETECT")
[ -z "$got" ] && pass "gap detected when key absent" || fail "gap detected when key absent: $got"
got=$(printf '%s' '{"tracker":{"operations":{"batchRead":"jcm_getIssues"}}}' | jq -r "$DETECT")
[ -n "$got" ] && pass "no gap when key mapped" || fail "no gap when key mapped"

# ---- gap filled / already mapped ----
got=$(printf '%s' '{"tracker":{"other":1,"operations":{"readTicket":"keep"}}}' | jq -c "$FILTER")
[ "$got" = '{"tracker":{"other":1,"operations":{"readTicket":"keep","batchRead":"jcm_getIssues"}}}' ] \
    && pass "patch fills absent key, others untouched" || fail "patch fills absent key: $got"
got=$(printf '%s' '{"tracker":{"operations":{"batchRead":""}}}' | jq -c "$FILTER")
[ "$got" = '{"tracker":{"operations":{"batchRead":"jcm_getIssues"}}}' ] \
    && pass "patch fills empty string" || fail "patch fills empty string: $got"
got=$(printf '%s' '{"tracker":{"operations":{"batchRead":"custom"}}}' | jq -c "$FILTER")
[ "$got" = '{"tracker":{"operations":{"batchRead":"custom"}}}' ] \
    && pass "patch leaves mapped value alone" || fail "patch leaves mapped value alone: $got"

exit "$FAIL"
