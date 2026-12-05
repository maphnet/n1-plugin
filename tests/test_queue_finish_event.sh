#!/usr/bin/env bash
# N1-676: queue events written outside the runner loop: the single merged-event writer and n1-finish's closed event.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FAIL=0
expect() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (expected=[$2] actual=[$3])"; FAIL=1; fi; }
T=$(mktemp -d)
export N1_HOME="$T/home" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" REPO_ROOT
unset N1_QUEUE_DIR N1_QUEUE_RUN_ID
source "$REPO_ROOT/lib/config.sh"; source "$REPO_ROOT/lib/frontmatter.sh"; source "$REPO_ROOT/lib/queue.sh"
Q="$N1_HOME/queue/q1"; mkdir -p "$Q"; : > "$Q/events.jsonl"
cnt() { jq -cR --arg t "$1" --arg o "$2" 'fromjson? | select(.event == "ticket_finished" and .ticket == $t and .outcome == $o and .run_id == "R1")' "$Q/events.jsonl" | wc -l | tr -d ' '; }

# --- n1_queue_merged_event: one merged event per run and ticket ---
n1_queue_merged_event "$Q/events.jsonl" q1 R1 T-M pr=https://x/pr/1
n1_queue_merged_event "$Q/events.jsonl" q1 R1 T-M pr=https://x/pr/1
expect "merged: second write for the same run+ticket skipped" 1 "$(cnt T-M merged)"
n1_queue_merged_event "$Q/events.jsonl" q1 R2 T-M
expect "merged: another run id still writes" 1 "$(jq -cR 'fromjson? | select(.run_id == "R2")' "$Q/events.jsonl" | wc -l | tr -d ' ')"
expect "merged: pr field kept" "https://x/pr/1" "$(jq -rR 'fromjson? | select(.ticket == "T-M") | .pr' "$Q/events.jsonl" | head -1)"
_n1_queue_finished_logged "$Q/missing.jsonl" R1 T-M merged; expect "logged: missing file is not logged" 1 $?

# --- n1_queue_recent_activity nosub: an open subagent alone is not activity ---
mkdir -p "$N1_HOME/memory/T-S/telemetry/raw/agents"
printf '{"agent_id":"a1","event":"start"}\n' > "$N1_HOME/memory/T-S/telemetry/raw/agents/x.jsonl"
touch -d '-10 minutes' "$N1_HOME/memory/T-S/telemetry/raw/agents/x.jsonl"
n1_queue_recent_activity "$N1_HOME" T-S 60; expect "activity: open subagent counts by default" 0 $?
n1_queue_recent_activity "$N1_HOME" T-S 60 nosub; expect "activity: nosub ignores the open subagent" 1 $?

rm -rf "$T"
exit $FAIL
