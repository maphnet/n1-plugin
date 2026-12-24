#!/usr/bin/env bash
# tests/test_orca.sh
# N1-224: Orca workspace helpers (lib/host.sh), ownership/decision (lib/config.sh), start flags,
# step sync, question hook and finish cleanup against a fake Orca CLI (no real Orca).
# AC8 live check on test-project is DEFERRED: Orca 1.4.243 is installed, 1.4.244 is required, so no live run
# (handoff create/launch, card sync, finish removal with .env, create-result handle path, `path` vs
# `git rev-parse --show-toplevel`) has been done; everything here is fake-CLI only. No live evidence exists.
# Every helper call runs inside $( ) or ( ) so the per-process n1_orca_active cache never leaks between cases.
# Run: bash tests/test_orca.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FAIL=0
ok() { echo "PASS: $1"; }
no() { echo "FAIL: $1 -- $2"; FAIL=1; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi; }
has() { case "$3" in *"$2"*) ok "$1";; *) no "$1" "'$2' not in '$3'";; esac; }
hasnt() { case "$3" in *"$2"*) no "$1" "'$2' unexpectedly in '$3'";; *) ok "$1";; esac; }
yn() { "$@" && echo yes || echo no; }

T=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$T"' EXIT
export FAKE="$T/fake"; mkdir -p "$FAKE/bin"
: > "$FAKE/calls"; : > "$FAKE/all"
printf '{"ok":true,"result":{"worktrees":[]}}\n' > "$FAKE/worktrees.json"
printf '{"ok":true,"result":{"worktrees":[]}}\n' > "$FAKE/refs.json"

# Fake Orca CLI: logs argv, answers from $FAKE files; FAKE_ORCA_* env toggles failures.
cat > "$FAKE/bin/fake-orca" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/calls"; printf '%s\n' "$*" >> "$FAKE/all"
ok() { printf '{"id":"1","ok":true,"result":%s}\n' "$1"; }
err() { printf '{"id":"1","ok":false,"error":{"code":"x","message":"%s"}}\n' "$1"; exit 1; }
case "$1 $2" in
  "status --json") [ -n "${FAKE_ORCA_DOWN:-}" ] && err "runtime down"; ok '{"runtime":{"state":"ready","reachable":true}}' ;;
  "worktree list") cat "$FAKE/worktrees.json" ;;
  "worktree set") [ -n "${FAKE_ORCA_SET_FAIL:-}" ] && err "set failed"; ok '{}' ;;
  "jira connection")
      [ -n "${FAKE_ORCA_JIRA_PROBE_FAIL:-}" ] && err "probe failed"
      if [ -n "${FAKE_ORCA_JIRA_OFF:-}" ]; then ok '{"connected":false,"sites":[]}'; else ok '{"connected":true,"sites":[{"id":"s"}]}'; fi ;;
  "worktree create"|"agent launch")
      case " $* " in *" --reference "*) [ -n "${FAKE_ORCA_JIRA_OFF:-}" ] && err "No matching connected Jira site. Check orca jira connection and Orca Jira settings." ;; esac
      [ -n "${FAKE_ORCA_CREATE_FAIL:-}" ] && err "create failed"
      [ -n "${FAKE_ORCA_NO_HANDLE:-}" ] && { ok '{"launch":{"outcome":{"kind":"skipped"}}}'; exit 0; }
      [ "${FAKE_ORCA_OUTCOME:-}" = none ] && { ok '{"worktree":{"path":"/x"},"launch":{"outcome":{"handle":"term-42"}}}'; exit 0; }
      ok '{"worktree":{"path":"/x"},"launch":{"outcome":{"kind":"'"${FAKE_ORCA_OUTCOME:-journaled}"'","handle":"term-42"}}}' ;;
  "reference find") cat "$FAKE/refs.json" ;;
  "reference add") ok '{}' ;;
  "worktree rm")
      [ -n "${FAKE_ORCA_RM_SNAP:-}" ] && cp "$FAKE_ORCA_RM_SNAP" "$FAKE/rm-snap"
      [ -n "${FAKE_ORCA_RM_FAIL:-}" ] && err "rm refused"
      # N1-753: caller refusal from inside the target workspace. terminal: code + live message; session: code only;
      # message: live message under a generic code (the JSON field carrying the code is unverified).
      case "${FAKE_ORCA_RM_CALLER:-}" in
        terminal) printf '{"id":"1","ok":false,"error":{"code":"caller_terminal_in_target_workspace","message":"orca worktree rm would stop the terminal running it (term_1): that terminal belongs to the workspace being removed, /w. Nothing was removed."}}\n'; exit 1 ;;
        session) printf '{"id":"1","ok":false,"error":{"code":"caller_session_in_target_workspace","message":"refused"}}\n'; exit 1 ;;
        message) err "orca worktree rm would stop the terminal running it (term_1): that terminal belongs to the workspace being removed, /w. Nothing was removed." ;;
      esac
      p=""; while [ $# -gt 0 ]; do [ "$1" = --worktree ] && p="${2#path:}"; shift; done
      c=$(cd "$p" && cd "$(git rev-parse --git-common-dir)" && pwd -P) || err "no repo"
      (cd / && git --git-dir="$c" worktree remove --force "$p") || err "git remove failed"
      ok '{}' ;;
  "orchestration worker-list") [ -n "${FAKE_ORCA_WL_FAIL:-}" ] && err "list down"; cat "$FAKE/workers.json" 2>/dev/null || err "no list" ;;
  "orchestration send") [ -n "${FAKE_ORCA_SEND_FAIL:-}" ] && err "send failed"; ok '{}' ;;
  *) err "unknown command" ;;
esac
EOF
# A bare `orca` on PATH records any call: helpers must only ever use $ORCA_CLI_COMMAND.
printf '#!/bin/sh\necho "$*" >> "$FAKE/bare"\nexit 1\n' > "$FAKE/bin/orca"
chmod +x "$FAKE/bin/fake-orca" "$FAKE/bin/orca"
export PATH="$FAKE/bin:$PATH" ORCA_CLI_COMMAND="$FAKE/bin/fake-orca"
export N1_HOME="$T/home"; mkdir -p "$N1_HOME/memory"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
unset N1_HEADLESS N1_QUEUE_RUN_ID N1_UNATTENDED N1_SESSION_ID CLAUDE_CODE_SESSION_ID N1_RUN_ID ORCA_TERMINAL_HANDLE
source "$REPO_ROOT/lib/config.sh"

calls() { cat "$FAKE/calls"; }
reset() { : > "$FAKE/calls"; }

# Git fixture: main checkout M with origin/main.
M="$T/main"; git init -q -b main "$M"; git -C "$M" commit -q --allow-empty -m init
git init -q --bare "$T/origin.git"; git -C "$M" remote add origin "$T/origin.git"; git -C "$M" push -q origin main
mkdir -p "$T/wts"
wt() { git -C "$M" worktree add -q -b "$2" "$1" main; }          # fresh linked worktree, 0 commits ahead
commit() { git -C "$1" commit -q --allow-empty -m "c-$RANDOM"; }   # one more commit
WO="$T/wts/otter"; wt "$WO" maphskiy/otter; commit "$WO"           # Orca-registered (folder otter, display name X-4)
WN="$M/$(n1_worktree_root)/OTHER-1"; wt "$WN" o1; commit "$WN"     # N1-managed, not registered in Orca

# orca_list <path>[=<displayName>]...: Orca worktree list = main checkout (isMainWorktree) + these.
orca_list() {
    local a p d out
    out=$(jq -cn --arg m "$M" '[{path:$m, displayName:"main", branch:"refs/heads/main", isMainWorktree:true}]')
    for a in "$@"; do
        p="${a%%=*}"; d="${a#*=}"; [ "$a" = "$p" ] && d="${p##*/}"
        out=$(jq -c --arg p "$p" --arg d "$d" '. + [{path:$p, displayName:$d, branch:"refs/heads/x", isMainWorktree:false}]' <<<"$out")
    done
    jq -c '{ok:true,result:{worktrees:.}}' <<<"$out" > "$FAKE/worktrees.json"
}
orca_list "$WO=X-4"

# ---- helpers (lib/host.sh) ----
eq "H1: active with a reachable runtime" yes "$(yn n1_orca_active)"
eq "H2: inactive when the runtime is down" no "$(FAKE_ORCA_DOWN=1 yn n1_orca_active)"
reset; R=$(unset ORCA_CLI_COMMAND; yn n1_orca_active)
eq "H3 (AC7): unset -> inactive" no "$R"
eq "H3 (AC7): unset -> zero CLI calls" "" "$(calls)"
eq "H4: listed non-main worktree is owned" yes "$(yn n1_orca_owns "$WO")"
eq "H4b: unregistered N1-managed worktree is not owned" no "$(yn n1_orca_owns "$WN")"
eq "H4c: main checkout is never owned" no "$(yn n1_orca_owns "$M")"
eq "H4d: display name lookup" X-4 "$(n1_orca_display_name "$WO")"

reset; (cd "$WO" && n1_orca_sync "ticket: done")
has "H5: sync targets the worktree by path" "worktree set --worktree path:$WO --comment ticket: done --json" "$(calls)"
reset; (cd "$WN" && n1_orca_sync "ticket: done")
hasnt "H6: unregistered N1-managed worktree is never touched" "worktree set" "$(calls)"
reset; (cd "$M" && n1_orca_sync "ticket: done")
hasnt "H6b: main checkout card is never touched" "worktree set" "$(calls)"
reset; (cd "$WO" && n1_orca_sync "$(printf 'qa: a\nb\tc')$(printf '%0200d' 0 | tr 0 x)")
C=$(sed -n 's/^worktree set --worktree path:[^ ]* --comment \(.*\) --json$/\1/p' "$FAKE/calls")
eq "H7: comment capped at 120 chars on one line" 120 "${#C}"
has "H7: control chars stripped" "qa: abcxx" "$C"
reset; (cd "$WO" && n1_orca_sync "--force")
hasnt "H8: option-like comment is dropped" "worktree set" "$(calls)"
reset; (cd "$WO" && n1_orca_sync "pr: opened" --status in-review --unread)
has "H9: status passed" "--workspace-status in-review" "$(calls)"
has "H9: unread passed" "--unread" "$(calls)"
reset; (cd "$WO" && n1_orca_sync "pr: opened" --status bogus --status)
hasnt "H10: unknown or missing status dropped" "--workspace-status" "$(calls)"
(cd "$WO" && FAKE_ORCA_SET_FAIL=1 n1_orca_sync "x: y"); eq "H11: CLI failure is best-effort (rc 0)" 0 "$?"

reset; (cd "$WO" && n1_orca_link X-4)
has "H12: link added on an owned worktree" "reference add X-4 --worktree path:$WO --json" "$(calls)"
reset; (cd "$M" && n1_orca_link X-4)
hasnt "H13: no link outside an Orca worktree" "reference add" "$(calls)"
reset; (cd "$WO" && n1_orca_link "-x")
hasnt "H13b: option-like reference dropped" "reference add" "$(calls)"

echo '{"tracker":{"mcp":"jc-mcp"}}' > "$N1_HOME/config.json"
reset; OUT=$(n1_orca_handoff X-1 task create)
eq "H14 (AC1): create handoff ok" "handoff:ok X-1 term-42" "$OUT"
has "H14 (AC1): one named workspace with the Jira reference and a resume prompt" \
    "worktree create --name X-1 --no-parent --reference X-1 --agent claude --prompt /n1:n1-start X-1 --type task --no-handoff --json" "$(calls)"
reset; OUT=$(FAKE_ORCA_JIRA_OFF=1 n1_orca_handoff X-1 task create)
eq "H14b (N1-335): Jira not connected -> create still ok" "handoff:ok X-1 term-42" "$OUT"
hasnt "H14b (N1-335): no --reference when Jira is not connected" "--reference" "$(calls)"
reset; OUT=$(FAKE_ORCA_JIRA_PROBE_FAIL=1 n1_orca_handoff X-1 task create)
eq "H14c (N1-335): failing probe -> create still ok" "handoff:ok X-1 term-42" "$OUT"
hasnt "H14c (N1-335): no --reference when the probe fails" "--reference" "$(calls)"
echo '{"tracker":{"type":"jira"}}' > "$N1_HOME/config.json"   # stale type without mcp: no tracker
reset; (n1_orca_handoff X-1 "" create >/dev/null)
hasnt "H15: no --reference without tracker.mcp" "--reference" "$(calls)"
has "H15: prompt without --type always carries --no-handoff" "--prompt /n1:n1-start X-1 --no-handoff --json" "$(calls)"
reset; eq "H16: invalid ID rejected" "handoff:failed (invalid ticket id)" "$(n1_orca_handoff 'X-1; rm -rf /' "" create)"
hasnt "H16: no create call for an invalid ID" "worktree create" "$(calls)"
eq "H17: invalid type rejected" "handoff:failed (invalid type)" "$(n1_orca_handoff X-1 'task --evil' create)"
eq "H18: no agent handle -> failed" "handoff:failed (no agent handle in result)" "$(FAKE_ORCA_NO_HANDLE=1 n1_orca_handoff X-1 "" create)"
for k in terminal chat handed-to-terminal journaled none; do eq "H18c: outcome $k with handle -> ok" "handoff:ok X-1 term-42" "$(FAKE_ORCA_OUTCOME=$k n1_orca_handoff X-1 "" create)"; done
for k in failed skipped error; do eq "H18d: outcome $k with handle -> failed" "handoff:failed (prompt $k)" "$(FAKE_ORCA_OUTCOME=$k n1_orca_handoff X-1 "" create)"; done
eq "H19: CLI error -> failed with its reason" "handoff:failed (create failed)" "$(FAKE_ORCA_CREATE_FAIL=1 n1_orca_handoff X-1 "" create)"
reset; eq "H20 (AC2): launch into an existing workspace" "handoff:ok otter term-42" "$(n1_orca_handoff X-4 "" launch "$WO")"
has "H20 (AC2): launch by path selector" "agent launch --worktree path:$WO --agent claude --prompt /n1:n1-start X-4 --no-handoff --json" "$(calls)"
eq "H21: inactive runtime -> failed" "handoff:failed (workspace manager inactive)" "$(FAKE_ORCA_DOWN=1 n1_orca_handoff X-1 "" create)"
reset; eq "H22 (N1-784): create in another repo ok" "handoff:ok X-1 term-42" "$(n1_orca_handoff X-1 "" create "" /r/other)"
has "H22 (N1-784): --repo by path selector after --no-parent" "worktree create --name X-1 --no-parent --repo path:/r/other" "$(calls)"
reset; eq "H23 (N1-784): relative repo rejected" "handoff:failed (invalid repo)" "$(n1_orca_handoff X-1 "" create "" rel/x)"
hasnt "H23 (N1-784): no create call for a relative repo" "worktree create" "$(calls)"
reset; (n1_orca_handoff X-1 "" create >/dev/null)
hasnt "H24 (N1-784): no --repo without the argument" "--repo" "$(calls)"
rm -f "$N1_HOME/config.json"

# ---- ownership + decision (lib/config.sh) ----
orca_list "$WO=X-4"
dec() { local d="$1"; shift; (cd "$d" && n1_workspace_decide "$@"); }
noorca() { (unset ORCA_CLI_COMMAND; "$@"); }
eq "B1: N1-22 does not match N1-224" no "$(yn _n1_id_in N1-22 n1-224-x)"
eq "B2: branch token match is case-insensitive" yes "$(yn _n1_id_in N1-224 feat/n1-224-thing)"
eq "B3: no match inside a longer token" no "$(yn _n1_id_in N1-224 xn1-224)"
eq "B4: no match when letters follow the ID" no "$(yn _n1_id_in N1-224 feat/N1-224extra)"
eq "B5: - and _ after the ID still match" yes "$(yn _n1_id_in N1-224 feat/N1-224_x)"

eq "D1 (AC7): main, none, no Orca -> create-local" create-local "$(noorca dec "$M" Z-1)"
reset; noorca dec "$M" Z-1 >/dev/null
eq "D1 (AC7): no Orca -> zero CLI calls" "" "$(calls)"
eq "D2 (AC1): main, none, Orca -> handoff-create" handoff-create "$(dec "$M" Z-2)"
eq "D2b: headless never hands off" create-local "$(N1_HEADLESS=1 dec "$M" Z-2)"
eq "D2c: queue child never hands off" create-local "$(N1_QUEUE_RUN_ID=q1 dec "$M" Z-2)"
eq "D2d: --no-handoff never hands off" create-local "$(dec "$M" Z-2 --no-handoff)"
eq "D2e (AC7): runtime down -> create-local" create-local "$(FAKE_ORCA_DOWN=1 dec "$M" Z-2)"
W3="$T/wts/X-3"; wt "$W3" maphskiy/fox; commit "$W3"
eq "D3: main + git worktree named like the ticket -> reuse" "reuse $W3" "$(noorca dec "$M" X-3)"
eq "D3b: found worktree not registered in Orca -> plain reuse" "reuse $W3" "$(dec "$M" X-3)"
eq "D4 (AC2): main + Orca workspace by display name -> handoff-launch" "handoff-launch $WO" "$(dec "$M" X-4)"
eq "D4b (AC2): headless reuses the path" "reuse $WO" "$(N1_HEADLESS=1 dec "$M" X-4)"
eq "D4c: N1-managed worktree found by basename -> reuse" "reuse $WN" "$(dec "$M" OTHER-1)"
printf '{"ok":true,"result":{"path":"%s"}}\n' "$WO" > "$FAKE/refs.json"
eq "D4d (SEC-2): fuzzy reference hit for another ticket's folder is ignored" handoff-create "$(dec "$M" X-9)"
printf '{"ok":true,"result":{"worktrees":[]}}\n' > "$FAKE/refs.json"
eq "D5: inside a worktree named like the ticket -> stay" "stay $W3" "$(noorca dec "$W3" X-3)"
eq "D5b (AC2): inside the Orca workspace (display name) -> stay" "stay $WO" "$(dec "$WO" X-4)"
W6="$T/wts/w6"; wt "$W6" feat/X-6-thing; commit "$W6"
eq "D6: branch contains the ID -> stay" "stay $W6" "$(noorca dec "$W6" X-6)"
eq "D7 (AC3): another ticket's worktree with commits -> ask" "ask $W6 feat/X-6-thing" "$(noorca dec "$W6" Y-7)"
eq "D7b (AC3): N1-managed worktree of another ticket -> ask (Gap 1 everywhere)" "ask $WN o1" "$(noorca dec "$WN" Y-7)"
W8="$T/wts/w8"; wt "$W8" b8
eq "D8 (AC3): fresh empty worktree -> stay silently" "stay $W8" "$(noorca dec "$W8" Y-8)"
W8b="$T/wts/w8b"; wt "$W8b" b8b; echo wip > "$W8b/wip.txt"
eq "D8b: fresh worktree with uncommitted work -> ask, not adopted" "ask $W8b b8b" "$(noorca dec "$W8b" Y-8)"
mkdir -p "$N1_HOME/memory/Y-9"; printf -- '---\nworkspace_path: %s\n---\n' "$W6" > "$N1_HOME/memory/Y-9/overview.md"
eq "D9: overview workspace_path points here -> stay" "stay $W6" "$(noorca dec "$W6" Y-9)"
eq "D9b: overview workspace_path found from main -> reuse" "reuse $W6" "$(noorca dec "$M" Y-9)"
M2="$T/m2"; git init -q -b main "$M2"; git -C "$M2" commit -q --allow-empty -m init; git -C "$M2" worktree add -q -b b10 "$T/w10" main
eq "D10: no origin ref -> local default fallback" "stay $T/w10" "$(noorca dec "$T/w10" Y-10)"
eq "D11: --elsewhere skips the ownership check" create-local "$(noorca dec "$W6" Y-7 --elsewhere)"
# ---- N1-841: a coordinator-dispatched worker never hands off ----
wl() { printf '{"ok":true,"result":{"workers":[%s]}}\n' "$1" > "$FAKE/workers.json"; }
wl '{"dispatchId":"d-1","taskId":"task-1","resource":{"terminalHandle":"term-w"}}'
eq "G1 (N1-841): worker in main, no workspace -> worker-misplaced" worker-misplaced "$(ORCA_TERMINAL_HANDLE=term-w dec "$M" Z-2)"
eq "G2 (N1-841): worker in main, Orca workspace exists -> worker-misplaced" worker-misplaced "$(ORCA_TERMINAL_HANDLE=term-w dec "$M" X-4)"
eq "G3 (N1-841): terminal not in the worker list -> handoff-create" handoff-create "$(ORCA_TERMINAL_HANDLE=term-other dec "$M" Z-2)"
eq "G4 (N1-841): worker list down -> fail open" handoff-create "$(FAKE_ORCA_WL_FAIL=1 ORCA_TERMINAL_HANDLE=term-w dec "$M" Z-2)"
printf 'not json\n' > "$FAKE/workers.json"
eq "G4b (N1-841): unreadable worker list -> fail open" handoff-create "$(ORCA_TERMINAL_HANDLE=term-w dec "$M" Z-2)"
printf '{"ok":false,"error":{"code":"x"}}\n' > "$FAKE/workers.json"
eq "G4c (N1-841): non-ok receipt -> fail open" handoff-create "$(ORCA_TERMINAL_HANDLE=term-w dec "$M" Z-2)"
wl '{"dispatchId":"d-1","taskId":"task-1","resource":{"terminalHandle":"term-w"}}'
eq "G5 (N1-841): worker inside the ticket workspace -> stay" "stay $WO" "$(ORCA_TERMINAL_HANDLE=term-w dec "$WO" X-4)"
eq "G6 (N1-841): non-Orca found workspace -> reuse unchanged" "reuse $W3" "$(ORCA_TERMINAL_HANDLE=term-w dec "$M" X-3)"
reset; eq "G7 (N1-841): headless worker -> create-local" create-local "$(N1_HEADLESS=1 ORCA_TERMINAL_HANDLE=term-w dec "$M" Z-2)"
hasnt "G7 (N1-841): headless never lists workers" "worker-list" "$(calls)"
reset; (cd "$M" && n1_workspace_decide Z-2 >/dev/null)
hasnt "G8 (N1-841): no handle -> no worker-list call" "worker-list" "$(calls)"
eq "G9 (N1-841): worker_of prints task and dispatch ids" "task-1	d-1" "$(ORCA_TERMINAL_HANDLE=term-w n1_orca_worker_of)"
eq "G9b (N1-841): no handle -> rc 1" no "$(yn n1_orca_worker_of)"
source "$REPO_ROOT/lib/orca-queue.sh"
wl '{"dispatchId":"d-1","taskId":"task-1","resource":{"terminalHandle":"term-w"}}'
reset; eq "E1 (N1-841): escalation sent" escalated "$(cd "$M" && ORCA_TERMINAL_HANDLE=term-w n1_orca_misplaced_escalate Z-2)"
has "E1 (N1-841): escalation type and subject" "orchestration send --type escalation --subject Z-2 dispatched in the wrong workspace" "$(calls)"
has "E1 (N1-841): body names the dispatch form" "worker-start --worktree new-top-level --repo path:$M --name Z-2 (or use n1-queue); never into the coordinator checkout" "$(calls)"
has "E1 (N1-841): ids from the worker row and sender handle" "--task-id task-1 --dispatch-id d-1 --from term-w" "$(calls)"
wl '{"resource":{"terminalHandle":"term-w"}}'
reset; eq "E2 (N1-841): row without ids still escalates" escalated "$(cd "$M" && ORCA_TERMINAL_HANDLE=term-w n1_orca_misplaced_escalate Z-2)"
hasnt "E2 (N1-841): no --task-id without a task id" "--task-id" "$(calls)"
hasnt "E2 (N1-841): no --dispatch-id without a dispatch id" "--dispatch-id" "$(calls)"
wl '{"dispatchId":"d-1","taskId":"task-1","resource":{"terminalHandle":"term-w"}}'
eq "E3 (N1-841): send failure reported" "escalation:failed" "$(cd "$M" && FAKE_ORCA_SEND_FAIL=1 ORCA_TERMINAL_HANDLE=term-w n1_orca_misplaced_escalate Z-2)"
reset; eq "E4 (N1-841): not a worker -> failed" "escalation:failed" "$(cd "$M" && ORCA_TERMINAL_HANDLE=term-other n1_orca_misplaced_escalate Z-2)"
hasnt "E4 (N1-841): not a worker -> no send" "orchestration send" "$(calls)"

# ---- start flags (lib/validation.sh) ----
source "$REPO_ROOT/lib/validation.sh"
pf() { n1_parse_start_flags "$1"; printf '%s|%s|%s' "$TYPE_OVERRIDE" "$NO_HANDOFF" "$USER_INPUT"; }
eq "P1: trailing --no-handoff" "|true|N1-1" "$(pf 'N1-1 --no-handoff')"
eq "P2: --type then --no-handoff" "task|true|N1-1" "$(pf 'N1-1 --type task --no-handoff')"
eq "P3: --no-handoff then --type" "task|true|N1-1" "$(pf 'N1-1 --no-handoff --type task')"
eq "P4: --type only" "bug|false|N1-1" "$(pf 'N1-1 --type bug')"
eq "P5: mid-text flag in a brain dump stays text" "|false|fix the --no-handoff flag in docs" "$(pf 'fix the --no-handoff flag in docs')"

# ---- step sync + question hook (AC5) ----
source "$REPO_ROOT/lib/step.sh"
reset; (cd "$WO" && ID=X-4 n1_step_end review 7 escalated) >/dev/null 2>&1
has "S1 (AC5): step end updates the card" "--comment review: escalated" "$(calls)"
has "S1 (AC5): escalation sets unread" "--unread" "$(calls)"
reset; (cd "$WO" && ID=X-4 n1_step_end qa 6 success) >/dev/null 2>&1
has "S2 (AC5): success comment" "--comment qa: success --json" "$(calls)"
hasnt "S2: no unread on success" "--unread" "$(calls)"
reset; (unset ORCA_CLI_COMMAND; cd "$WO" && ID=X-4 n1_step_end qa 6 success) >/dev/null 2>&1
eq "S3 (AC7): no CLI calls when unset" "" "$(calls)"

mkdir -p "$N1_HOME/memory/X-4"; printf -- '---\nstep: plan\n---\n' > "$N1_HOME/memory/X-4/overview.md"
printf '{"ticketId":"X-4","runId":"r","worktreePath":"%s","branch":"maphskiy/otter"}\n' "$WO" > "$N1_HOME/active-run.s1.json"
reset
jq -cn --arg cwd "$WO" '{session_id:"s1",cwd:$cwd,tool_name:"AskUserQuestion"}' | bash "$REPO_ROOT/hooks/notify-question.sh"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do grep -q -- '--unread' "$FAKE/calls" && break; sleep 0.25; done
has "Q1 (AC5): question pause sets unread" "--comment waiting: plan --unread" "$(calls)"
rm -f "$N1_HOME/config.json" "$N1_HOME/active-run.s1.json"

# ---- finish cleanup: Orca-owned worktrees (AC6) ----
fin() {   # fin <path> <branch>: merged worktree with an ignored .env
    git -C "$M" worktree add -q -b "$2" "$1" main
    printf '.env\n' > "$1/.gitignore"; git -C "$1" add .gitignore; git -C "$1" commit -q -m "$2"
    git -C "$M" merge -q --no-ff -m "m-$2" "$2"; echo secret > "$1/.env"
}
run_fc() { (cd "$1" && n1_finish_cleanup "$2" "$(git -C "$M" rev-parse "$2")" main) | paste -sd, -; }
F1="$T/wts/fin1"; fin "$F1" fb1
F2="$T/wts/fin2"; fin "$F2" fb2; echo x > "$F2/untracked"
F3="$T/wts/fin3"; fin "$F3" fb3
orca_list "$WO=X-4" "$F1" "$F2" "$F3"
reset; eq "F1 (AC6): merged Orca worktree with .env removed" "worktree:removed,branch:deleted" "$(run_fc "$F1" fb1)"
has "F1 (AC6): removed through the workspace manager" "worktree rm --worktree path:$F1 --json" "$(calls)"
eq "F1 (AC6): dir gone" no "$([ -d "$F1" ] && echo yes || echo no)"
reset; eq "F2: dirty Orca worktree kept" "worktree:kept (dirty),branch:kept (checked out in $F2)" "$(run_fc "$F2" fb2)"
hasnt "F2: no removal call" "worktree rm" "$(calls)"
eq "F3: Orca rm failure reported, no git fallback" "worktree:remove-failed (rm refused),branch:kept (checked out in $F3)" "$(FAKE_ORCA_RM_FAIL=1 run_fc "$F3" fb3)"
eq "F3: dir kept" yes "$([ -d "$F3" ] && echo yes || echo no)"
F4="$M/$(n1_worktree_root)/fin4"; fin "$F4" fb4; echo x > "$F4/untracked"
F5="$M/$(n1_worktree_root)/fin5"; fin "$F5" fb5
orca_list "$WO=X-4" "$F4" "$F5"
reset; eq "F4: dirty Orca worktree under the N1 root is kept, not forced" "worktree:kept (dirty),branch:kept (checked out in $F4)" "$(run_fc "$F4" fb4)"
eq "F4: dir kept" yes "$([ -d "$F4" ] && echo yes || echo no)"
reset; eq "F5: Orca worktree under the N1 root removed through Orca" "worktree:removed,branch:deleted" "$(run_fc "$F5" fb5)"
has "F5: removal goes through the workspace manager" "worktree rm --worktree path:$F5 --json" "$(calls)"
# N1-339: warning names the path on an Orca rm failure.
orca_list "$WO=X-4" "$F3"
W3=$( (cd "$F3" && FAKE_ORCA_RM_FAIL=1 n1_finish_cleanup fb3 "$(git -C "$M" rev-parse fb3)" main) 2>&1 >/dev/null)
has "F3: failure warning names the path" "n1: worktree not removed: $F3: rm refused" "$W3"
# N1-339: Orca-faked finish from the main checkout removes through Orca, never --force.
run_main() { (cd "$M" && n1_finish_cleanup "$1" "$(git -C "$M" rev-parse "$1")" main) | paste -sd, -; }
F6="$T/wts/fin6"; fin "$F6" fb6
F7="$T/wts/fin7"; fin "$F7" fb7
orca_list "$WO=X-4" "$F6" "$F7"
reset; eq "F6: Orca finish from main removed" "worktree:removed,branch:deleted" "$(run_main fb6)"
has "F6: removal goes through the workspace manager" "worktree rm --worktree path:$F6 --json" "$(calls)"
hasnt "F6: never forced" "--force" "$(calls)"
# N1-339: CLI installed but runtime unreachable -> kept, no rm call, no git removal.
reset; eq "F7: orca-unreachable kept" "worktree:kept (orca-unreachable),branch:kept (checked out in $F7)" "$(_N1_ORCA_ACTIVE= FAKE_ORCA_DOWN=1 run_main fb7)"
hasnt "F7: no removal call" "worktree rm" "$(calls)"
eq "F7: dir kept" yes "$([ -d "$F7" ] && echo yes || echo no)"
# N1-339: unreachable runtime also keeps an N1-managed (force-mode) worktree, finish trigger included.
F7B="$M/$(n1_worktree_root)/fin7b"; fin "$F7B" fb7b
reset; eq "F7b: managed tree kept when unreachable" "worktree:kept (orca-unreachable)" "$(cd "$M" && _N1_ORCA_ACTIVE= FAKE_ORCA_DOWN=1 n1_finish_cleanup fb7b "" main 2>/dev/null | head -n1)"
eq "F7b: managed dir kept" yes "$([ -d "$F7B" ] && echo yes || echo no)"
# N1-753: inside its own Orca workspace the rm is refused (terminal or session caller); the result is deferred:
# no pre-record before the rm, outcome success (no failed/skipped event), worktree kept for the runner's clean.
for v in terminal session message; do
    F8="$T/wts/fin8$v"; fin "$F8" "fb8$v"; orca_list "$WO=X-4" "$F8"
    case $v in terminal) ID8=F-81 ;; session) ID8=F-82 ;; message) ID8=F-83 ;; esac; mkdir -p "$N1_HOME/memory/$ID8"
    printf -- '---\nstep: done\n---\n## Finish\npr_url: x\n' > "$N1_HOME/memory/$ID8/overview.md"
    QD="$T/q-$v"; mkdir -p "$QD"; rm -f "$FAKE/rm-snap"; reset
    OUT8=$( (cd "$F8" && N1_QUEUE_DIR="$QD" N1_QUEUE_RUN_ID=r1 FAKE_ORCA_RM_CALLER=$v FAKE_ORCA_RM_SNAP="$N1_HOME/memory/$ID8/overview.md" \
        n1_clean_ticket "$ID8" finish "fb8$v" "$(git -C "$M" rev-parse "fb8$v")" main 2>/dev/null) | paste -sd, -)
    eq "F8 ($v): deferred tokens" "worktree:deferred (removed by the queue runner or n1-clean --ticket $ID8),branch:kept (checked out in $F8)" "$OUT8"
    eq "F8 ($v): rm ran and snapshot taken" yes "$([ -f "$FAKE/rm-snap" ] && echo yes || echo no)"
    hasnt "F8 ($v): no pre-record before the rm" "Cleanup:" "$(cat "$FAKE/rm-snap" 2>/dev/null)"
    has "F8 ($v): overview Cleanup line deferred" "- **Cleanup:** worktree:deferred (removed by the queue runner or n1-clean --ticket $ID8), branch:kept (checked out in $F8) ($F8)" "$(cat "$N1_HOME/memory/$ID8/overview.md")"
    eq "F8 ($v): one ticket_cleanup event, outcome success" "success" "$(jq -r 'select(.event == "ticket_cleanup") | .outcome' "$QD/events.jsonl" 2>/dev/null | paste -sd, -)"
    eq "F8 ($v): dir kept" yes "$([ -d "$F8" ] && echo yes || echo no)"
    hasnt "F8 ($v): never forced" "--force" "$(calls)"
    hasnt "F8 ($v): never --all" "--all" "$(calls)"
    hasnt "F8 ($v): no terminal close" "terminal close" "$(calls)"
    eq "F8 ($v): runner clean still launches after deferred" yes \
        "$( (source "$REPO_ROOT/lib/queue.sh"; n1_queue_cleanup_needed "$N1_HOME/memory/$ID8/overview.md") && echo yes || echo no)"
done
W8=$( (cd "$F8" && FAKE_ORCA_RM_CALLER=terminal n1_finish_cleanup "fb8message" "" main "" "$F8" F-X) 2>&1 >/dev/null)
has "F8: neutral deferred stderr line" "n1: worktree removal deferred: $F8" "$W8"
hasnt "F8: no failure warning for deferred" "worktree not removed" "$W8"

# N1-583 O1: a detached Orca workspace_path tree is removed through Orca (finish trigger, gated, never forced).
F9="$T/wts/fin9"; fin "$F9" fb9; git -C "$F9" checkout -q --detach
mkdir -p "$N1_HOME/memory/F-9"; printf -- '---\nstep: done\nworkspace_path: %s\n---\n' "$F9" > "$N1_HOME/memory/F-9/overview.md"
orca_list "$WO=X-4" "$F9"
reset; eq "O1: detached Orca workspace_path tree removed" "worktree:removed,branch:deleted" \
    "$( (cd "$M" && n1_clean_ticket F-9 finish fb9 "$(git -C "$M" rev-parse fb9)" main) | paste -sd, -)"
has "O1: removed through the workspace manager" "worktree rm --worktree path:$F9 --json" "$(calls)"
hasnt "O1: never forced" "--force" "$(calls)"

# N1-583 O2/O3: a no-PR Orca tree on origin/main goes through Orca; an unreachable runtime keeps it.
F10="$T/wts/fin10"; git -C "$M" worktree add -q -b fb10 "$F10" main; commit "$F10"; git -C "$M" push -q -f origin fb10:main
mkdir -p "$N1_HOME/memory/F-10"; printf -- '---\nstep: done\nworkspace_path: %s\n---\n' "$F10" > "$N1_HOME/memory/F-10/overview.md"
F11="$T/wts/fin11"; git -C "$M" worktree add -q -b fb11 "$F11" fb10
mkdir -p "$N1_HOME/memory/F-11"; printf -- '---\nstep: done\nworkspace_path: %s\n---\n' "$F11" > "$N1_HOME/memory/F-11/overview.md"
orca_list "$WO=X-4" "$F10" "$F11"
reset; eq "O2: no-PR Orca tree on origin/main removed" "worktree:removed,branch:deleted" "$( (cd "$M" && n1_clean_ticket F-10 merged-nopr) | paste -sd, -)"
has "O2: removed through the workspace manager" "worktree rm --worktree path:$F10 --json" "$(calls)"
hasnt "O2: never forced" "--force" "$(calls)"
reset; eq "O3: orca-unreachable keeps the no-PR tree" "worktree:kept (orca-unreachable),branch:kept (checked out in $F11)" \
    "$( (cd "$M" && _N1_ORCA_ACTIVE= FAKE_ORCA_DOWN=1 n1_clean_ticket F-11 merged-nopr 2>/dev/null) | paste -sd, -)"
hasnt "O3: no removal call" "worktree rm" "$(calls)"
eq "O3: dir kept" yes "$([ -d "$F11" ] && echo yes || echo no)"

# ---- static wiring ----
cd "$REPO_ROOT"
eq "W1b (N1-307): handoff failure rule checks for an existing workspace" "1" "$(grep -c 'handoff:failed.*n1_find_workspace' skills/n1-start/procedures/workspace-ownership.md)"
has "W1c (N1-307): handoff-launch failures other than input validation trigger the guard" "any reason except an input-validation one" "$(cat skills/n1-start/procedures/workspace-ownership.md)"
has "W1d (N1-307): stop path clears the active run and closes the ticket step" "handoff_unconfirmed" "$(cat skills/n1-start/procedures/workspace-ownership.md)"
eq "W1e (N1-307, N1-841): active run cleared on both handoff stop paths and the misplaced-worker stop" "3" "$(grep -c 'n1_active_run_clear' skills/n1-start/procedures/workspace-ownership.md)"
eq "W1 (AC4): only n1-start decides or hands off workspaces" "" "$(grep -rlE 'n1_workspace_decide|n1_orca_handoff' skills agents | grep -v '^skills/n1-start/' || true)"
has "W2 (AC1): ticket step runs the workspace decision" "Workspace Decision" "$(cat skills/n1-start/steps/ticket.md)"
TK=skills/n1-start/steps/ticket.md
ln() { grep -n -m1 -F "$1" "$TK" | cut -d: -f1; }
eq "W2b: no worktree creation before overview.md exists" yes "$(yn test -z "$(grep -F 'Ensure Worktree' "$TK")")"
eq "W2c (CR-2): Assign values are read before the workspace step, which comes before the step close" yes \
    "$(yn test "$(ln 'n1_ticket_persist')" -lt "$(ln '**Workspace**')" -a "$(ln '**Workspace**')" -lt "$(ln 'n1_step_end "ticket" 1 success')")"
has "W2e: Adopt Checkout syncs and links the card from inside the adopted checkout" '(cd "$WORKTREE_PATH" && n1_orca_sync "ticket: in progress"' "$(cat skills/n1-start/procedures/workspace-isolation.md)"
has "W2d (CR-7): handoff snippet sets FRESH itself and gates the step pre-write on it" 'FRESH=<1|0>; [ "$FRESH" = 1 ] && n1_write_frontmatter' "$(cat skills/n1-start/procedures/workspace-ownership.md)"
has "W3 (AC1): input parsing uses n1_parse_start_flags" "n1_parse_start_flags" "$(cat skills/n1-start/procedures/input-parsing.md)"
has "W4 (AC5): n1-pr marks the card in review" 'n1_orca_sync "pr: opened" --status in-review' "$(cat skills/n1-pr/steps/02-push-create.md)"
has "W5 (AC5): n1-finish marks only this ticket's card completed" '[ -n "$HR" ] && [ "$BR" = "$HR" ] && n1_orca_sync "finish: merged" --status completed' "$(cat skills/n1-finish/steps/06-cleanup.md)"
has "W6 (AC3): ownership prompt carries the no-recommendation sentence" \
    "No recommendation. The options are equivalent given the available evidence; select based on team preference." "$(cat skills/n1-start/procedures/workspace-ownership.md 2>/dev/null)"
# N1-869 D2: the ownership procedure asks one question, default Close; the assertion still requires exactly one (Recommended).
eq "W6b (N1-869): ownership procedure has exactly one (Recommended), the finish Close option" 1 "$(grep -o '(Recommended)' skills/n1-start/procedures/workspace-ownership.md | wc -l | tr -d ' ')"
WOWN=$(cat skills/n1-start/procedures/workspace-ownership.md)
has "W7 (N1-841): misplaced-worker section escalates" 'n1_orca_misplaced_escalate "$ID"' "$WOWN"
has "W7b (N1-841): misplaced-worker stop closes the ticket step" '{"skip_reason":"worker_misplaced"}' "$WOWN"
has "W7c (N1-841): handoff-create never means a bare worktree create" "never run a bare workspace-manager worktree create" "$WOWN"
has "W7d (N1-841): decision table routes worker-misplaced" '| `worker-misplaced` | `workspace-ownership.md § Dispatched Worker` |' "$(cat skills/n1-start/procedures/workspace-isolation.md)"
has "W7e (N1-841): ticket step stops on worker-misplaced" 'A successful handoff, `worker-misplaced` or Stop ends the step' "$(cat skills/n1-start/steps/ticket.md)"
cd - >/dev/null

# ---- end ----
if [ -e "$FAKE/bare" ]; then no "never bare orca" "$(cat "$FAKE/bare")"; else ok "never bare orca: no call reached an orca on PATH"; fi
# N1-841 (ticket.md l.30): the escalation body names the form to avoid; only real selector uses count.
hasnt "selector current is never used" "--worktree current" "$(cat "$FAKE/all")"
[ "$FAIL" -eq 0 ] && echo "ALL PASS" || echo "SOME FAILED"
exit $FAIL
