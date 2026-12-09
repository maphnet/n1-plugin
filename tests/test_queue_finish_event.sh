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

# --- n1_queue_finish_event (D4/D5) ---
mkdir -p "$T/scripts"; printf 'sleep 60\n' > "$T/scripts/n1-queue-run.sh"
bash "$T/scripts/n1-queue-run.sh" "$Q/queue.md" & RP=$!   # fake runner: cmdline carries scripts/n1-queue-run.sh <queue.md>
printf -- '---\nqueue_id: q1\nrun_id: R1\npid: %s\nstep: run\n---\n' "$RP" > "$Q/queue.md"
ov() { mkdir -p "$N1_HOME/memory/$1"; printf -- '---\nqueue_run_id: %s\n---\n' "$2" > "$N1_HOME/memory/$1/overview.md"; }

ov T-1 R1
n1_queue_finish_event T-1; expect "finish: scan path writes closed" 1 "$(cnt T-1 closed)"
n1_queue_finish_event T-1; expect "finish: second finish writes nothing" 1 "$(cnt T-1 closed)"
expect "finish: queue id on the event" q1 "$(jq -rR 'fromjson? | select(.ticket == "T-1" and .outcome == "closed") | .queue' "$Q/events.jsonl")"
expect "finish: no PR in overview gives empty pr" "" "$(jq -rR 'fromjson? | select(.ticket == "T-1" and .outcome == "closed") | .pr // ""' "$Q/events.jsonl")"
ov T-P R1; printf '## Finish\npr_url: https://x/pr/5\n' >> "$N1_HOME/memory/T-P/overview.md"
n1_queue_finish_event T-P
expect "finish: closed event carries the overview pr_url" "https://x/pr/5" "$(jq -rR 'fromjson? | select(.ticket == "T-P" and .outcome == "closed") | .pr' "$Q/events.jsonl")"

N1_QUEUE_DIR="$Q" N1_QUEUE_RUN_ID=R1 n1_queue_finish_event T-2
expect "finish: env path writes closed without overview" 1 "$(cnt T-2 closed)"
N1_QUEUE_DIR="$Q" N1_QUEUE_RUN_ID=R0 n1_queue_finish_event T-6
expect "finish: env run id of an older run writes nothing" 0 "$(jq -cR 'fromjson? | select(.ticket == "T-6")' "$Q/events.jsonl" | wc -l | tr -d ' ')"

n1_queue_finish_event T-3; expect "finish: not a queue ticket writes nothing" 0 "$(cnt T-3 closed)"
n1_queue_finish_event T-3; expect "finish: not a queue ticket rc 0" 0 $?
ov T-7 R0; n1_queue_finish_event T-7; expect "finish: stale queue_run_id writes nothing" 0 "$(cnt T-7 closed)"

ov T-4 R1; printf 'R1\nlaunched\n' > "$Q/.chained-T-4"
n1_queue_finish_event T-4; expect "finish: runner-chained finish writes nothing" 0 "$(cnt T-4 closed)"

# RULE-1: two queues sharing one run id are ambiguous: refuse, write to neither.
Q2="$N1_HOME/queue/q2"; mkdir -p "$Q2"; : > "$Q2/events.jsonl"; cp "$Q/queue.md" "$Q2/queue.md"
ov T-8 R1; n1_queue_finish_event T-8
expect "finish: duplicated run id writes nothing" 0 "$(cat "$Q/events.jsonl" "$Q2/events.jsonl" | jq -cR 'fromjson? | select(.ticket == "T-8")' | wc -l | tr -d ' ')"
rm -rf "$Q2"

# CR-3: answer_delivered after the last escalated means a relayed answer; a re-ask resets it.
E="$T/ans.jsonl"; : > "$E"
ev1() { printf '{"run_id":"R1","event":"%s","ticket":"%s"}\n' "$1" "$2" >> "$E"; }
_n1_queue_answer_relayed "$E" R1 T-A; expect "relayed: empty log is not relayed" 1 $?
ev1 escalated T-A; _n1_queue_answer_relayed "$E" R1 T-A; expect "relayed: escalated only is not relayed" 1 $?
ev1 answer_delivered T-A; _n1_queue_answer_relayed "$E" R1 T-A; expect "relayed: answer after escalation" 0 $?
_n1_queue_answer_relayed "$E" R1 T-B; expect "relayed: other ticket unaffected" 1 $?
_n1_queue_answer_relayed "$E" R2 T-A; expect "relayed: other run unaffected" 1 $?
ev1 escalated T-A; _n1_queue_answer_relayed "$E" R1 T-A; expect "relayed: re-asked question resets" 1 $?

kill "$RP" 2>/dev/null; wait "$RP" 2>/dev/null
ov T-5 R1; n1_queue_finish_event T-5; expect "finish: dead runner writes nothing" 0 "$(cnt T-5 closed)"

# --- skill wiring ---
S="$REPO_ROOT/skills/n1-finish/steps/04-close-ticket.md"
expect "04 calls the helper" yes "$(grep -qF 'n1_queue_finish_event "<ID>"' "$S" && echo yes || echo no)"
expect "04 sources lib/queue.sh for it" yes "$(grep -F 'n1_queue_finish_event' "$S" | grep -qF 'source "$N1_ROOT/lib/queue.sh"' && echo yes || echo no)"
expect "04 calls it after the comment and before covered tickets" yes \
    "$(awk '/\*\*Add comment\*\*/{a=NR} /n1_queue_finish_event/{h=NR} /\*\*Covered tickets/{c=NR} END{print (a && h && c && a < h && h < c) ? "yes" : "no"}' "$S")"

rm -rf "$T"
exit $FAIL
