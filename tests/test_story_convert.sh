#!/usr/bin/env bash
# N1-119: n1_story_convert_decision decision table. Pure function, no MCP.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0; FAIL=0
assert_eq() { if [ "$2" = "$3" ]; then echo "PASS: $1"; PASS=$((PASS+1)); else echo "FAIL: $1 (expected=[$2] actual=[$3])"; FAIL=$((FAIL+1)); fi; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export CLAUDE_PLUGIN_ROOT="$REPO_ROOT" N1_ROOT="$REPO_ROOT" N1_HOME="$T" ID=T-1
source "$REPO_ROOT/lib/preamble.sh"
source "$REPO_ROOT/lib/queue.sh"
d() { n1_story_convert_decision "$@"; }

# children=has / unknown / empty -> keep Story regardless of the server (a failed child search never converts)
assert_eq "has + jc-mcp -> story" "story" "$(d has jc-mcp)"
assert_eq "has + no mcp -> story" "story" "$(d has '')"
assert_eq "unknown + jc-mcp -> story" "story" "$(d unknown jc-mcp)"
assert_eq "empty children -> story" "story" "$(d '' jc-mcp)"
# children=none: convert only through a jc-mcp server (name ends in jc-mcp)
assert_eq "none + jc-mcp -> convert" "convert" "$(d none jc-mcp)"
assert_eq "none + prefixed jc-mcp -> convert" "convert" "$(d none maphnet-jc-mcp)"
assert_eq "none + no mcp -> single:no-jc-mcp" "single:no-jc-mcp" "$(d none '')"
assert_eq "none + non-jc-mcp server -> single:no-jc-mcp" "single:no-jc-mcp" "$(d none plugin_atlassian_atlassian)"
d none jc-mcp >/dev/null; assert_eq "rc 0" "0" "$?"
# caller passes no tracker type (N1-754)
CALL=$(grep -m1 'n1_story_convert_decision' "$REPO_ROOT/skills/n1-start/procedures/ticket-story.md")
assert_eq "caller passes children and tracker.mcp" 'n1_story_convert_decision "<has|none|unknown>" "$(n1_config_val '"'"'.tracker.mcp'"'"')"' "$CALL"

echo "PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ]
