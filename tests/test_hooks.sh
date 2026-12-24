#!/usr/bin/env bash
# tests/test_hooks.sh — behavioral tests for enforce-agent-policy, session-start throttle.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0; FAIL=0
assert_eq() { if [ "$2" = "$3" ]; then echo "PASS: $1"; PASS=$((PASS+1)); else echo "FAIL: $1 (expected=[$2] actual=[$3])"; FAIL=$((FAIL+1)); fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
unset N1_RUN_ID N1_TRANSCRIPT_PATH N1_PARENT_SESSION_ID N1_SESSION_ID CLAUDE_CODE_SESSION_ID ORCA_CLI_COMMAND
export N1_HOME="$T/home" N1_STATE_DIR="$T/state" N1_HOST_FILE="$T/host.json" CLAUDE_PLUGIN_ROOT="$REPO_ROOT"
mkdir -p "$N1_HOME"
mkfifo "$T/policy.req" "$T/policy.resp"
python3 "$REPO_ROOT/tests/hooks_policy_server.py" "$REPO_ROOT/hooks/enforce-agent-policy.py" "$N1_HOME/config.json" "$REPO_ROOT" "$T" \
    <"$T/policy.req" >"$T/policy.resp" 2>"$T/policy.err" &
POLICY_PID=$!
trap 'kill "$POLICY_PID" 2>/dev/null; rm -rf "$T"' EXIT
exec 7>"$T/policy.req" 8<"$T/policy.resp"
policy_rc() {  # policy_rc <env-assignments...> -- <command>; same contract as wrapper_rc, answered by the policy server
    local rc
    # a dead server must fail the assertions, not kill the script with SIGPIPE on the write; a hung one is killed after the
    # first timeout so a late answer can never be read as the next case's verdict (request/response skew)
    kill -0 "$POLICY_PID" 2>/dev/null || { echo "no-server"; return; }
    printf '%s\0' "$@" >&7
    read -r -t 30 rc <&8 || { rc="no-answer"; kill "$POLICY_PID" 2>/dev/null; }
    echo "$rc"
}
cat > "$N1_HOME/config.json" <<'EOF'
{"planReview":{"requirePlanApproval":true},"autonomy":{"brainstorm":"auto","acceptanceGate":"auto"}}
EOF

# enforce-agent-policy: no python → systemMessage once
FAKEBIN="$T/bin"; mkdir -p "$FAKEBIN"
for c in bash jq grep sed cat dirname basename printf head tr awk mv rm mkdir date; do p=$(command -v $c) && ln -sf "$p" "$FAKEBIN/$c"; done
INPUT='{"session_id":"s1","tool_name":"Agent","tool_input":{"subagent_type":"n1:developer"}}'
OUT1=$(echo "$INPUT" | PATH="$FAKEBIN" bash "$REPO_ROOT/hooks/enforce-agent-policy.sh")
OUT2=$(echo "$INPUT" | PATH="$FAKEBIN" bash "$REPO_ROOT/hooks/enforce-agent-policy.sh")
assert_eq "warns once when python missing" "N1: agent policy (model enforcement, merge deny and pipe-mask check) skipped -- no Python interpreter" "$(echo "$OUT1" | jq -r .systemMessage)"
assert_eq "second call silent" "" "$OUT2"

# session-start throttle: last_checked untouched when gh fails
mkdir -p "$T/ghbin"; printf '#!/usr/bin/env bash\nexit 1\n' > "$T/ghbin/gh"; chmod +x "$T/ghbin/gh"
MEM2="$N1_HOME/memory/T-10"; mkdir -p "$MEM2"
printf -- '---\nstep: pr\nawaiting: merge\npr: 42\ncreated: 2099-01-01T00:00:00Z\nlast_checked: 2026-01-01T00:00:00Z\n---\n' > "$MEM2/overview.md"
echo '{"session_id":"s-throttle","source":"startup"}' | PATH="$T/ghbin:$PATH" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
assert_eq "last_checked unchanged on gh failure" "last_checked: 2026-01-01T00:00:00Z" "$(grep '^last_checked:' "$MEM2/overview.md")"
printf '#!/usr/bin/env bash\necho MERGED\n' > "$T/ghbin/gh"
echo '{"session_id":"s-throttle","source":"startup"}' | PATH="$T/ghbin:$PATH" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
[ "$(grep '^last_checked:' "$MEM2/overview.md")" != "last_checked: 2026-01-01T00:00:00Z" ] && { echo "PASS: last_checked advanced on success"; PASS=$((PASS+1)); } || { echo "FAIL: last_checked advanced on success"; FAIL=$((FAIL+1)); }

# session-start: archived <ID>-old memory is excluded from the pending-merge scan (NP-235)
MEMOLD="$N1_HOME/memory/T-12-old"; mkdir -p "$MEMOLD"
printf -- '---\nstep: pr\nawaiting: merge\npr: 43\ncreated: 2099-01-01T00:00:00Z\nlast_checked: 2026-01-01T00:00:00Z\n---\n' > "$MEMOLD/overview.md"
echo '{"session_id":"s-archived","source":"startup"}' | PATH="$T/ghbin:$PATH" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
assert_eq "archived -old memory skipped by pending-merge scan" "last_checked: 2026-01-01T00:00:00Z" "$(grep '^last_checked:' "$MEMOLD/overview.md")"
rm -rf "$MEMOLD"

# session-start: a child PR merged into a queue/ or story/ integration branch gets no finish-pending line (N1-532)
MEM4="$N1_HOME/memory/T-13"; mkdir -p "$MEM4"
printf -- '---\nstep: pr\nawaiting: merge\npr: 44\ncreated: 2099-01-01T00:00:00Z\nlast_checked: 2026-01-01T00:00:00Z\n---\n' > "$MEM4/overview.md"
printf '#!/usr/bin/env bash\necho "MERGED queue/q-20261111T000000Z"\n' > "$T/ghbin/gh"
CTX4=$(echo '{"session_id":"s-integ","source":"startup"}' | PATH="$T/ghbin:$PATH" bash "$REPO_ROOT/hooks/session-start.sh" 2>/dev/null \
    | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null) || CTX4=""
assert_eq "integration base: points to the final PR" 1 \
    "$(grep -cF 'T-13: PR #44 merged into integration branch queue/q-20261111T000000Z; finish happens with the final PR' <<< "$CTX4" || true)"
assert_eq "integration base: no finish-pending line" 0 "$(grep -cF 'T-13: PR #44 was MERGED externally' <<< "$CTX4" || true)"
printf -- '---\nstep: pr\nawaiting: merge\npr: 44\ncreated: 2099-01-01T00:00:00Z\nlast_checked: 2026-01-01T00:00:00Z\n---\n' > "$MEM4/overview.md"
printf '#!/usr/bin/env bash\necho "MERGED story/S-1"\n' > "$T/ghbin/gh"
CTX4=$(echo '{"session_id":"s-integ3","source":"startup"}' | PATH="$T/ghbin:$PATH" bash "$REPO_ROOT/hooks/session-start.sh" 2>/dev/null \
    | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null) || CTX4=""
assert_eq "story base: hint is n1-clean, not n1-finish (CR-1)" 1 \
    "$(grep -cF 'T-13: PR #44 merged into integration branch story/S-1; ticket already done at merge; clear with /n1:n1-clean --ticket T-13' <<< "$CTX4" || true)"
printf -- '---\nstep: pr\nawaiting: merge\npr: 44\ncreated: 2099-01-01T00:00:00Z\nlast_checked: 2026-01-01T00:00:00Z\n---\n' > "$MEM4/overview.md"
printf '#!/usr/bin/env bash\necho "MERGED main"\n' > "$T/ghbin/gh"
CTX4=$(echo '{"session_id":"s-integ2","source":"startup"}' | PATH="$T/ghbin:$PATH" bash "$REPO_ROOT/hooks/session-start.sh" 2>/dev/null \
    | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null) || CTX4=""
assert_eq "default base: finish-pending line unchanged" 1 "$(grep -cF 'T-13: PR #44 was MERGED externally' <<< "$CTX4" || true)"
rm -rf "$MEM4"
printf '#!/usr/bin/env bash\necho MERGED\n' > "$T/ghbin/gh"   # restore the stub later blocks expect

# session-start (N1-583): an overview with ## Finish is skipped before the 5-ticket cap, the stale line and gh
printf '#!/usr/bin/env bash\necho "$*" >> "%s"\necho "MERGED main"\n' "$T/gh583.calls" > "$T/ghbin/gh"; : > "$T/gh583.calls"
for n in 20 21 22 23 24 25; do
    mkdir -p "$N1_HOME/memory/T-$n"
    printf -- '---\nstep: done\nawaiting: merge\npr: %s\ncreated: 2099-01-01T00:00:00Z\nlast_checked: 2026-01-01T00:00:00Z\n---\n# T-%s\n## Finish\n- **Cleanup:** worktree:removed, branch:deleted\n' "$n" "$n" > "$N1_HOME/memory/T-$n/overview.md"
done
mkdir -p "$N1_HOME/memory/T-19"   # finished, older than 14 days, CRLF heading
printf -- '---\nstep: done\nawaiting: merge\npr: 19\ncreated: 2020-01-01T00:00:00Z\n---\n# T-19\r\n## Finish\r\n' > "$N1_HOME/memory/T-19/overview.md"
mkdir -p "$N1_HOME/memory/T-26"   # really pending, sorted after the finished ones
printf -- '---\nstep: pr\nawaiting: merge\npr: 26\ncreated: 2099-01-01T00:00:00Z\nlast_checked: 2026-01-01T00:00:00Z\n---\n' > "$N1_HOME/memory/T-26/overview.md"
CTX5=$(echo '{"session_id":"s-finish-skip","source":"startup"}' | PATH="$T/ghbin:$PATH" bash "$REPO_ROOT/hooks/session-start.sh" 2>/dev/null \
    | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null) || CTX5=""
assert_eq "finish skip: real pending ticket still reported" 1 "$(grep -cF 'T-26: PR #26 was MERGED externally' <<< "$CTX5" || true)"
assert_eq "finish skip: no line for finished tickets" 0 "$(grep -cE 'T-(19|2[0-5]):' <<< "$CTX5" || true)"
assert_eq "finish skip: finished tickets do not consume the cap" 0 "$(grep -cF 'scan capped at 5' <<< "$CTX5" || true)"
assert_eq "finish skip: gh not called for finished tickets" 0 "$(grep -cE 'pr view (19|2[0-5]) ' "$T/gh583.calls" || true)"
rm -rf "$N1_HOME"/memory/T-19 "$N1_HOME"/memory/T-2[0-6]
printf '#!/usr/bin/env bash\necho MERGED\n' > "$T/ghbin/gh"

# session-start (N1-665): stale (>14 days) pending-merge tickets are checked via gh, cleared only when merged and done
st_ov() { mkdir -p "$N1_HOME/memory/$1"; printf -- '---\nstep: %s\nawaiting: merge\npr: %s\ncreated: 2020-01-01T00:00:00Z\nlast_checked: 2026-01-01T00:00:00Z\n---\n# %s\n' "$2" "$3" "$1" > "$N1_HOME/memory/$1/overview.md"; }
st_ctx() { printf '#!/usr/bin/env bash\necho "$*" >> "%s"\necho "%s"\n' "$T/gh665.calls" "$1" > "$T/ghbin/gh"; : > "$T/gh665.calls"
    echo '{"session_id":"s-stale","source":"startup"}' | PATH="$T/ghbin:$PATH" bash "$REPO_ROOT/hooks/session-start.sh" 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null || true; }
st_ov T-30 done 30
CTX6=$(st_ctx "MERGED main")
assert_eq "stale merged+done: marker cleared" 0 "$(grep -c '^awaiting: merge' "$N1_HOME/memory/T-30/overview.md" || true)"
assert_eq "stale merged+done: no hint line" 0 "$(grep -cF 'T-30:' <<< "$CTX6" || true)"
st_ov T-30 pr 30
CTX6=$(st_ctx "MERGED main")
assert_eq "stale merged without done: not cleared" 1 "$(grep -c '^awaiting: merge' "$N1_HOME/memory/T-30/overview.md" || true)"
assert_eq "stale merged without done: finish hint" 1 "$(grep -cF 'T-30: PR #30 was MERGED externally' <<< "$CTX6" || true)"
st_ov T-30 done 30
CTX6=$(st_ctx "MERGED story/S-1")
assert_eq "stale merged into story base: not cleared" 1 "$(grep -c '^awaiting: merge' "$N1_HOME/memory/T-30/overview.md" || true)"
st_ov T-30 done 30   # earlier runs refreshed last_checked
CTX6=$(st_ctx "OPEN main")
assert_eq "stale open: not cleared" 1 "$(grep -c '^awaiting: merge' "$N1_HOME/memory/T-30/overview.md" || true)"
assert_eq "stale open: stale line" 1 "$(grep -cF 'T-30: pending merge is stale' <<< "$CTX6" || true)"
assert_eq "stale open: no n1-clean" 0 "$(grep -cF 'n1-clean' <<< "$CTX6" || true)"
st_ov T-30 done 30
CTX6=$(st_ctx "CLOSED main")
assert_eq "stale closed: not cleared" 1 "$(grep -c '^awaiting: merge' "$N1_HOME/memory/T-30/overview.md" || true)"
assert_eq "stale closed: closed hint" 1 "$(grep -cF 'T-30: PR #30 was closed without merging' <<< "$CTX6" || true)"
assert_eq "stale closed: no n1-clean" 0 "$(grep -cF 'n1-clean' <<< "$CTX6" || true)"
assert_eq "stale closed: no n1-finish" 0 "$(grep -cF 'n1-finish' <<< "$CTX6" || true)"
rm -rf "$N1_HOME"/memory/T-30
for n in 31 32 33 34 35 36 37; do st_ov "T-$n" done "$n"; done
CTX6=$(st_ctx "OPEN main")
assert_eq "stale tickets count toward the gh cap" 5 "$(wc -l < "$T/gh665.calls" | tr -d ' ')"
assert_eq "stale tickets: cap line shown" 1 "$(grep -cF 'scan capped at 5' <<< "$CTX6" || true)"
rm -rf "$N1_HOME"/memory/T-3[0-7]
printf '#!/usr/bin/env bash\necho MERGED\n' > "$T/ghbin/gh"

# session-start: awaiting-merge overview with missing created/pr/last_checked fields must not crash the hook (NP-232)
MEM3="$N1_HOME/memory/T-11"; mkdir -p "$MEM3"
printf -- '---\nstep: pr\nawaiting: merge\n---\n' > "$MEM3/overview.md"
set +e
OUT3=$(echo '{"session_id":"s-missing-fields","source":"startup"}' | PATH="$T/ghbin:$PATH" bash "$REPO_ROOT/hooks/session-start.sh" 2>"$T/err3")
RC3=$?
set -e
assert_eq "hook exits 0 with missing pending-merge fields" "0" "$RC3"
CTX3=$(echo "$OUT3" | jq -e -r '.hookSpecificOutput.additionalContext' 2>/dev/null) || CTX3=""
assert_eq "additionalContext non-empty with missing fields" "present" "$([ -n "$CTX3" ] && echo present || echo missing)"
case "$CTX3" in *"never use subagent_type"*) assert_eq "fork prohibition text present" present present;; *) assert_eq "fork prohibition text present" present missing;; esac
case "$CTX3" in *"COMMIT ATTRIBUTION"*) assert_eq "commit attribution text present" present present;; *) assert_eq "commit attribution text present" present missing;; esac
rm -rf "$MEM3"

# session-start: deploy_pending listing (N1-529) -- gh-free, validated sha, no duplicate when the merge scan already emitted a line
DPHOME="$T/dphome"; mkdir -p "$DPHOME/memory"; cp "$N1_HOME/config.json" "$DPHOME/config.json"
dp_ov() { mkdir -p "$DPHOME/memory/$1"; printf -- "---\nstep: finish\n%s\n---\n" "$2" > "$DPHOME/memory/$1/overview.md"; }
dp_ctx() { echo '{"session_id":"s-dp","source":"startup"}' | N1_HOME="$DPHOME" PATH="$FAKEBIN" bash "$REPO_ROOT/hooks/session-start.sh" 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext' 2>/dev/null || true; }
dp_ov DP-1 $'deploy_pending: true\ndeploy_merge_sha: abc1234'
dp_ov DP-2 $'deploy_pending: true\ndeploy_merge_sha: not-a-sha; rm'
dp_ov DP-3 $'awaiting: merge\ndeploy_pending: true\ndeploy_merge_sha: abc1234'
dp_ov DP-4-old $'deploy_pending: true\ndeploy_merge_sha: abc1234'
dp_ov DP-5 $'deploy_pending: false\ndeploy_merge_sha: abc1234'
DPCTX=$(dp_ctx)
case "$DPCTX" in *"- DP-1: merged at abc1234, deploy pending: run /n1:n1-finish DP-1"*) assert_eq "deploy_pending valid sha listed without gh" ok ok;; *) assert_eq "deploy_pending valid sha listed without gh" ok missing;; esac
case "$DPCTX" in *"- DP-2:"*) assert_eq "deploy_pending invalid sha not listed" ok listed;; *) assert_eq "deploy_pending invalid sha not listed" ok ok;; esac
case "$DPCTX" in *"- DP-3: merged at abc1234"*) assert_eq "awaiting+deploy_pending listed when merge scan emits nothing" ok ok;; *) assert_eq "awaiting+deploy_pending listed when merge scan emits nothing" ok missing;; esac
case "$DPCTX" in *"- DP-4-old:"*) assert_eq "deploy_pending -old skipped" ok listed;; *) assert_eq "deploy_pending -old skipped" ok ok;; esac
case "$DPCTX" in *"- DP-5:"*) assert_eq "deploy_pending false not listed" ok listed;; *) assert_eq "deploy_pending false not listed" ok ok;; esac
assert_eq "PENDING header emitted once" "1" "$(grep -o 'PENDING N1 WORK' <<<"$DPCTX" | wc -l | tr -d ' ')"
for i in $(seq 10 21); do dp_ov "DC-$i" $'deploy_pending: true\ndeploy_merge_sha: abc1234'; done
DPCTX=$(dp_ctx)
assert_eq "deploy_pending capped at 10 plus more-line" "10:1" "$(grep -c '^- D[CP]-[0-9]*: merged at' <<<"$DPCTX"):$(grep -c 'more deploy-pending tickets exist' <<<"$DPCTX")"

# --- enforce-agent-policy ---------------------------------------------------
FX="$REPO_ROOT/tests/fixtures/hooks"
cat > "$N1_HOME/config.json" <<'EOF'
{"models":{"developer":{"claude-code":"opus"}}}
EOF
POLICY="$REPO_ROOT/hooks/enforce-agent-policy.sh"
OUT=$(bash "$POLICY" < "$FX/claude/pretooluse-spawn.json")
assert_eq "claude spawn override model" "opus" "$(echo "$OUT" | jq -r .hookSpecificOutput.updatedInput.model)"
set +e
bash "$POLICY" < "$FX/claude/pretooluse-persona-denied.json" 2>"$T/err"; RC=$?
set -e
assert_eq "claude persona denial exit 2" "2" "$RC"
assert_eq "claude persona denial reason" "N1: persona code-reviewer may not use tool Edit (allowed: Glob, Grep, Read, Write)" "$(cat "$T/err")"
OUT=$(bash "$POLICY" < "$FX/claude/pretooluse-persona-allowed.json"); RC=$?
assert_eq "claude Grep allowed for read-only persona" "0:" "$RC:$OUT"
OUT=$(echo '{"tool_name":"Read","agent_type":"general-purpose","tool_input":{}}' | bash "$POLICY"); RC=$?
assert_eq "foreign agent passthrough" "0:" "$RC:$OUT"

# reviewer Write is scoped to memory/<ID>/review-(cr|sec).md under the N1 home (SEC-1)
mkdir -p "$N1_HOME/memory/T-9" "$N1_HOME/memory/T-8" "$T/wt"; ln -sf "$T/wt/f.txt" "$N1_HOME/memory/T-9/review-sec.md"
echo '{"ticketId":"T-8"}' > "$N1_HOME/active-run.s-rev.json"
rev_write_rc() {  # rev_write_rc <persona> <tool> <file_path>
    policy_rc "@@json=$(jq -cn --arg a "n1:$1" --arg t "$2" --arg f "$3" '{agent_type:$a,tool_name:$t,session_id:"s-rev",tool_input:{file_path:$f}}')" -- ""  # N1-321: served
}
for P in code-reviewer security-reviewer; do
    OWN=cr; OTHER=sec; [ "$P" = security-reviewer ] && { OWN=sec; OTHER=cr; }
    assert_eq "$P Write to own review-$OWN.md allowed" 0 "$(rev_write_rc $P Write "$N1_HOME/memory/T-8/review-$OWN.md")"
    assert_eq "$P Write to other persona review-$OTHER.md denied" 2 "$(rev_write_rc $P Write "$N1_HOME/memory/T-8/review-$OTHER.md")"
    assert_eq "$P Write to another ticket's review-$OWN.md denied" 2 "$(rev_write_rc $P Write "$N1_HOME/memory/T-9/review-$OWN.md")"
    assert_eq "$P Write to ~/.n1/preamble.sh denied" 2 "$(rev_write_rc $P Write "$HOME/.n1/preamble.sh")"
    assert_eq "$P Write to worktree file denied" 2 "$(rev_write_rc $P Write "$T/wt/f.txt")"
    assert_eq "$P Write to other memory file denied" 2 "$(rev_write_rc $P Write "$N1_HOME/memory/T-9/config.json")"
    assert_eq "$P Write via review-sec.md symlink denied" 2 "$(rev_write_rc $P Write "$N1_HOME/memory/T-9/review-sec.md")"
    assert_eq "$P Write via .. traversal denied" 2 "$(rev_write_rc $P Write "$N1_HOME/memory/T-9/../../config.json")"
    assert_eq "$P Write without file_path denied" 2 "$(rev_write_rc $P Write "")"
    assert_eq "$P Edit still denied" 2 "$(rev_write_rc $P Edit "$N1_HOME/memory/T-9/review-cr.md")"
    assert_eq "$P NotebookEdit still denied" 2 "$(rev_write_rc $P NotebookEdit "$N1_HOME/memory/T-9/review-cr.md")"
done
# N1-762: finish/review entry retargets a stale marker so reviewers write the ticket being worked
ensure_ptr() {  # ensure_ptr <stale ticket> <stale runId> <ID> <runId>: prints the ensure marker
    ( source "$REPO_ROOT/lib/config.sh"; export N1_SESSION_ID=s-rev
      n1_active_run_write "$1" "$2" null ""; n1_active_run_ensure "$3" "$4" )
}
for P in code-reviewer security-reviewer; do
    OWN=cr; [ "$P" = security-reviewer ] && OWN=sec
    for R in n1-finish n1-review; do
        assert_eq "$P/$R: stale n1-finish marker for T-9 switched to T-8" marker:keyed "$(ensure_ptr T-9 n1-finish T-8 "$R")"
        assert_eq "$P/$R: T-8 review-$OWN.md allowed after switch" 0 "$(rev_write_rc $P Write "$N1_HOME/memory/T-8/review-$OWN.md")"
        assert_eq "$P/$R: T-9 review-$OWN.md denied after switch" 2 "$(rev_write_rc $P Write "$N1_HOME/memory/T-9/review-$OWN.md")"
        assert_eq "$P/$R: other memory file denied after switch" 2 "$(rev_write_rc $P Write "$N1_HOME/memory/T-8/config.json")"
    done
    assert_eq "$P: n1-start pointer for T-9 kept" marker:other-run "$(ensure_ptr T-9 run-x T-8 n1-review)"
    assert_eq "$P: T-8 review-$OWN.md denied while T-9 run owns the pointer" 2 "$(rev_write_rc $P Write "$N1_HOME/memory/T-8/review-$OWN.md")"
done
echo '{"ticketId":"T-8"}' > "$N1_HOME/active-run.s-rev.json"
# production root ~/.n1/<slug> with N1_HOME unset (TQ-2); config-dir root (CR-7)
rev_write_env_rc() {  # rev_write_env_rc <cwd> <file_path> <env...>
    local cwd=$1 f=$2; shift 2; local rc=0
    jq -cn --arg c "$cwd" --arg f "$f" '{agent_type:"n1:code-reviewer",tool_name:"Write",session_id:"s-rev",cwd:$c,tool_input:{file_path:$f}}' | env "$@" bash "$POLICY" >/dev/null 2>&1 || rc=$?; echo "$rc"
}
mkdir -p "$T/h/.n1/slug/memory/T-9" "$T/alt/memory/T-9" "$T/h/.n1/other/memory/T-9"
echo '{"ticketId":"T-9"}' > "$T/h/.n1/slug/active-run.s-rev.json"; echo '{"ticketId":"T-9"}' > "$T/alt/active-run.s-rev.json"
mkdir -p "$T/slug"; git -C "$T/slug" init -q
assert_eq "N1_HOME unset: ~/.n1/<slug> review-cr.md allowed" 0 "$(cd "$T/slug" && rev_write_env_rc "$T" "$T/h/.n1/slug/memory/T-9/review-cr.md" -u N1_HOME HOME="$T/h")"
assert_eq "N1_HOME unset: ~/.n1/preamble.sh denied" 2 "$(rev_write_env_rc "$T" "$T/h/.n1/preamble.sh" -u N1_HOME HOME="$T/h")"
py_write_rc() {  # py_write_rc <config_file_arg> <cwd> <file_path>: call the hook script directly
    local rc=0; jq -cn --arg c "$2" --arg f "$3" '{agent_type:"n1:code-reviewer",tool_name:"Write",session_id:"s-rev",cwd:$c,tool_input:{file_path:$f}}' | env -u N1_HOME HOME="$T/h" python3 "$REPO_ROOT/hooks/enforce-agent-policy.py" "$1" "$REPO_ROOT" >/dev/null 2>&1 || rc=$?; echo "$rc"
}
assert_eq "another slug's memory dir denied" 2 "$(py_write_rc "$T/h/.n1/slug/config.json" "$T" "$T/h/.n1/other/memory/T-9/review-cr.md")"
# --- N1-826: queue auto-delivery commands pass the merge deny in a headless queue session ---
mkdir -p "$T/q826"; echo '{"finishWork":{"mergeOnFinish":false}}' > "$T/q826/config.json"
q826_rc() {  # q826_rc <command>: main-session Bash payload in a headless queue env
    local rc=0
    jq -cn --arg c "$1" --arg d "$T" '{tool_name:"Bash",session_id:"s-q826",cwd:$d,tool_input:{command:$c}}' \
        | N1_QUEUE_RUN_ID=R1 N1_HEADLESS=1 python3 "$REPO_ROOT/hooks/enforce-agent-policy.py" "$T/q826/config.json" "$REPO_ROOT" >/dev/null 2>&1 || rc=$?
    echo "$rc"
}
DEPLOY_SNIP=$(awk '/^4\. \*\*Yes\*\* → deploy/{f=1} f && /^   ```bash$/{g=1; next} g && /^   ```$/{exit} g' "$REPO_ROOT/skills/n1-finish/steps/03b-ssh-deploy.md")
assert_eq "N1-826: deploy snippet extracted" "yes" "$(grep -qF 'git worktree add -q --detach' <<<"$DEPLOY_SNIP" && echo yes || echo no)"
assert_eq "N1-826: deploy checkout + delivery.command allowed in a headless queue session" 0 "$(q826_rc "$DEPLOY_SNIP")"
assert_eq "N1-826: verify command allowed in a headless queue session" 0 \
    "$(q826_rc 'VERIFY_CMD=$(n1_config_val .delivery.verifyCommand); OUT=$(cd "${TMPDIR:-/tmp}/n1-deploy-N1-9" && bash -c "$VERIFY_CMD" 2>&1)')"
assert_eq "N1-826: lock helpers allowed in a headless queue session" 0 \
    "$(q826_rc 'source ~/.n1/preamble.sh; n1_delivery_lock_acquire; git worktree remove --force /tmp/n1-deploy-N1-9; n1_delivery_lock_release')"
assert_eq "N1-826: control - gh pr merge still denied in the same session" 2 "$(q826_rc 'gh pr merge 5 --squash')"
rm -f "$T/alt/active-run.s-rev.json"
assert_eq "missing active-run file denied" 2 "$(py_write_rc "$T/alt/config.json" "$T" "$T/alt/memory/T-9/review-cr.md")"
echo '{"ticketId":"../x"}' > "$T/alt/active-run.s-rev.json"
assert_eq "invalid ticketId denied" 2 "$(py_write_rc "$T/alt/config.json" "$T" "$T/alt/memory/T-9/review-cr.md")"
echo '{"ticketId":"T-9"}' > "$T/alt/active-run.s-rev.json"
assert_eq "config-dir root allowed (absolute)" 0 "$(py_write_rc "$T/alt/config.json" "$T" "$T/alt/memory/T-9/review-cr.md")"
assert_eq "config-dir root allowed (relative, payload cwd)" 0 "$(py_write_rc "alt/config.json" "$T" "$T/alt/memory/T-9/review-cr.md")"
assert_eq "config-dir root: non-findings file denied" 2 "$(py_write_rc "$T/alt/config.json" "$T" "$T/alt/config.json")"
assert_eq "no config file: alt dir denied" 2 "$(py_write_rc "" "$T" "$T/alt/memory/T-9/review-cr.md")"
assert_eq "developer Write unscoped" 0 "$(rev_write_rc developer Write "$T/wt/f.txt")"
# harness-owned SubagentHandback is exempt from the persona allowlist (N1-585)
for P in code-reviewer security-reviewer developer; do
    assert_eq "$P SubagentHandback allowed" 0 "$(rev_write_rc $P SubagentHandback "")"
done
assert_eq "code-reviewer Bash still denied" 2 "$(rev_write_rc code-reviewer Bash "")"
assert_eq "developer NotebookEdit still denied" 2 "$(rev_write_rc developer NotebookEdit "")"
# live-captured reviewer Write payload (N1-137): the real CC field set still scopes the Write
RW="$FX/claude/pretooluse-reviewer-write.json"
fx_write_rc() {  # fx_write_rc <file_path> [jq-filter]: captured payload with file_path (and optionally more) overridden
    policy_rc "@@json=$(jq -c --arg f "$1" ".tool_input.file_path=\$f | ${2:-.}" "$RW")" -- ""  # N1-321: served
}
assert_eq "captured payload: in-scope review-cr.md allowed" 0 "$(fx_write_rc "$N1_HOME/memory/T-8/review-cr.md")"
assert_eq "captured payload: off-scope Write denied" 2 "$(fx_write_rc "$N1_HOME/memory/T-8/off-scope.md")"
assert_eq "captured payload: unknown session_id denied" 2 "$(fx_write_rc "$N1_HOME/memory/T-8/review-cr.md" '.session_id="s-none"')"
assert_eq "captured payload: other persona denied review-cr.md" 2 "$(fx_write_rc "$N1_HOME/memory/T-8/review-cr.md" '.agent_type="n1:security-reviewer"')"

# N1-174 (N1-135): a reviewer Write the hook cannot evaluate (no Python, script crash, malformed payload) is denied
# in every session; other payloads keep their old outcome and the no-Python warning text is unchanged
raw_rc() {  # raw_rc <payload> [env-assignments...]: raw stdin through the wrapper; stdout -> $T/raw-out, stderr -> $T/raw-err
    local p=$1; shift; local rc=0
    printf '%s' "$p" | env "$@" bash "$POLICY" >"$T/raw-out" 2>"$T/raw-err" || rc=$?; echo "$rc"
}
pyraw_rc() {  # pyraw_rc <payload>: raw stdin straight into the hook script
    local rc=0; printf '%s' "$1" | python3 "$REPO_ROOT/hooks/enforce-agent-policy.py" "" "$REPO_ROOT" >/dev/null 2>&1 || rc=$?; echo "$rc"
}
DENY_MSG="N1: reviewer Write denied -- the agent policy hook could not evaluate it (no Python interpreter or hook error)"
NOPY_WARN="N1: agent policy (model enforcement, merge deny and pipe-mask check) skipped -- no Python interpreter"
for P in code-reviewer security-reviewer; do
    PAYLOAD=$(jq -c --arg a "n1:$P" --arg s "s-nopy-$P" '.agent_type=$a | .session_id=$s' "$RW")
    assert_eq "no python: $P Write denied" 2 "$(raw_rc "$PAYLOAD" PATH="$FAKEBIN")"
    assert_eq "no python: $P Write denial names the cause" 1 "$(grep -cxF "$DENY_MSG" "$T/raw-err" || true)"
    assert_eq "no python: $P Write leaves no warn-once marker" absent "$([ -e "$N1_HOME/.enforce-warned-s-nopy-$P" ] && echo present || echo absent)"
done
DEVW=$(jq -c '.agent_type="n1:developer" | .session_id="s-nopy-dev"' "$RW")
assert_eq "no python: developer Write allowed" 0 "$(raw_rc "$DEVW" PATH="$FAKEBIN")"
assert_eq "no python: developer Write keeps the warning" "$NOPY_WARN" "$(jq -r .systemMessage "$T/raw-out")"
SPAWN='{"session_id":"s-nopy-spawn","tool_name":"Agent","tool_input":{"subagent_type":"n1:code-reviewer","agent_type":"n1:code-reviewer"}}'
assert_eq "no python: reviewer spawn (tool_input.agent_type) allowed" 0 "$(raw_rc "$SPAWN" PATH="$FAKEBIN")"
NULW=$(jq -c --arg f "$N1_HOME/memory/T-8/review-cr.md" '.tool_input.file_path=($f+"\u0000x")' "$RW")
assert_eq "python crash (NUL in file_path): reviewer Write denied" 2 "$(raw_rc "$NULW")"
assert_eq "python crash: denial names the cause" 1 "$(grep -cxF "$DENY_MSG" "$T/raw-err" || true)"
assert_eq "malformed JSON: code-reviewer Write denied" 2 "$(raw_rc '{"agent_type":"n1:code-reviewer","tool_name":"Write","tool_input":{"file_path":')"
assert_eq "malformed JSON: security-reviewer Write (spaced) denied" 2 "$(raw_rc '{"agent_type": "n1:security-reviewer", "tool_name": "Write", ')"
assert_eq "malformed JSON: reviewer Read allowed" 0 "$(raw_rc '{"agent_type":"n1:code-reviewer","tool_name":"Read",')"
assert_eq "malformed JSON: developer Write allowed" 0 "$(raw_rc '{"agent_type":"n1:developer","tool_name":"Write",')"
assert_eq "malformed JSON: escaped reviewer text in a value allowed" 0 \
    "$(raw_rc '{"agent_type":"n1:developer","tool_name":"Write","tool_input":{"content":"\"agent_type\":\"n1:code-reviewer\"",')"
assert_eq "py: malformed JSON exits 3" 3 "$(pyraw_rc '{"agent_type":')"
assert_eq "py: non-object JSON exits 3" 3 "$(pyraw_rc '[]')"
# N1-174 SEC-1: stdin is parsed as bytes, so a non-ASCII payload under a C locale is not mistaken for malformed JSON
NA=$(jq -c --arg f "$N1_HOME/memory/T-8/review-cr.md" '.tool_input.file_path=$f | .tool_input.content="caf\u00e9 \u2713"' "$RW")
assert_eq "C locale: non-ASCII reviewer Write to its findings path allowed" 0 "$(raw_rc "$NA" LC_ALL=C LANG=C PYTHONUTF8=0 PYTHONCOERCECLOCALE=0 PYTHONIOENCODING=ascii)"
# N1-174 SEC-2: the findings-path scope applies even when the persona file yields no tool list (missing persona file)
pyroot_rc() {  # pyroot_rc <file_path>: reviewer Write straight into the hook with a plugin root that has no agents dir
    local rc=0; jq -cn --arg c "$T" --arg f "$1" '{agent_type:"n1:code-reviewer",tool_name:"Write",session_id:"s-rev",cwd:$c,tool_input:{file_path:$f}}' | env -u N1_HOME HOME="$T/h" python3 "$REPO_ROOT/hooks/enforce-agent-policy.py" "$T/alt/config.json" "$T/noroot" >/dev/null 2>"$T/root-err" || rc=$?; echo "$rc"
}
assert_eq "missing persona file: reviewer Write outside findings path denied" 2 "$(pyroot_rc "$T/alt/config.json")"
assert_eq "missing persona file: reviewer Write to findings path allowed" 0 "$(pyroot_rc "$T/alt/memory/T-9/review-cr.md")"

# N1-321: the wrapper's fail-closed rc mapping (no python, crash, missing config) is covered only by wrapper_rc/raw_rc cases, never by policy_rc.
# --- enforce-agent-policy: merge deny (N1-146; N1-167: only unattended sessions and active N1 runs, unless n1_merge_authorized) ---
# N1-321: policy_rc is answered by one in-process policy server (tests/hooks_policy_server.py runs the hook's own
# main() per case), so the tables below cost no process spawn per command. wrapper_rc keeps the full bash-wrapper
# path for the end-to-end cases (no Python, crashes, missing config) and the wrapper smoke checks.
wrapper_rc() {  # wrapper_rc <env-assignments...> -- <command>; prints the hook exit code
    local envs=() cmd
    while [ "$1" != "--" ]; do envs+=("$1"); shift; done; cmd=$2
    local p; p=$(jq -cn --arg c "$cmd" --arg cwd "$T" '{session_id:"s",cwd:$cwd,hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c}}')
    local rc=0; printf '%s' "$p" | env -u N1_QUEUE_RUN_ID -u N1_HEADLESS "${envs[@]}" bash "$POLICY" >/dev/null 2>&1 || rc=$?
    echo "$rc"
}
Q=(N1_QUEUE_RUN_ID=RUN1 N1_HEADLESS=1)
# N1-167: interactive sessions are gated only inside an N1 run (session "s" keyed active-run file)
ar_on() { echo '{"ticketId":"N1-1"}' > "$N1_HOME/active-run.s.json"; }
ar_off() { rm -f "$N1_HOME/active-run.s.json"; }
ar_on
DENY_CMDS=(
    "gh pr merge 12" "gh pr merge --auto --squash 12" "gh -R x/y pr merge 12" "gh pr -R x/y merge 12" "gh pr merge 12 --squash --admin --match-head-commit 0123456789abcdef0123456789abcdef01234567"
    "g''h pr m''erge 12" "/usr/bin/gh pr merge 12" "cd /tmp && gh pr merge 12" "echo \$(gh pr merge 12)"
    "gh api graphql -f query='mutation { mergePullRequest(input:{}) { clientMutationId } }'"
    "gh api graphql -F query=@- <<< 'mutation { enablePullRequestAutoMerge(input:{}) { x } }'"
    "gh api -X PUT repos/o/r/pulls/12/merge"
    "git push origin main" "git push origin HEAD:main" "git push origin HEAD:refs/heads/main"
    "git -C dir push origin main" "git push -u origin +main" "git push --all origin" "git push origin feature:main"
    "gh.exe pr merge 1" "git --config-env k=V push origin main" "env A=1 timeout 5 gh pr merge 1"
    "bash -c 'gh pr merge 1'" "rbash -c 'gh pr merge 1'" "echo 1 | xargs gh pr merge" "(gh pr merge 1)"
    "bash.exe -c 'gh pr merge 1'" "rbash.exe -c 'gh pr merge 1'" "BASH.EXE -c 'gh pr merge 1'" "'C:\\Git\\bin\\bash.exe' -c 'gh pr merge 1'" "C:\\Git\\bin\\gh.exe pr merge 1"
    "gh api -X POST repos/o/r/merges -f base=main -f head=x" "curl -X PUT https://api.github.com/repos/o/r/pulls/1/merge"
    "gh api graphql -f query='mutation { enqueuePullRequest(input:{}) { x } }'"
    "gh api -X PATCH repos/o/r/git/refs/heads/main -f sha=x"
    "gh api graphql --input - <<< '{\"query\":\"mutation { \\u006d\\u0065rgePullRequest(input:{}) { x } }\"}'"
    $'gh api graphql --input - <<\'EOF\'\n{"query":"mutation { \\u006d\\u0065rgePullRequest(input:{}) { x } }"}\nEOF'
    "gh api graphql --input - <<< '{\"query\":\"mutation { \\u00'6d'ergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< '{\"query\":\"mutation { '\\'u006d'ergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\x6dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\155ergePullRequest(input:{}) { x } }\"}'"
    "printf '{\"query\":\"mutation { \\x6dergePullRequest(input:{}) { x } }\"}' | gh api graphql --input -"
    "printf %b '{\"query\":\"mutation { \\0155ergePullRequest(input:{}) { x } }\"}' | gh api graphql --input -"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\x5cu006dergePullRequest(input:{}) { x } }\"}'"
    "printf '{\"query\":\"mutation { \\134u006dergePullRequest(input:{}) { x } }\"}' | gh api graphql --input -"
    "printf '{\"query\":\"mutation { \\0134u006dergePullRequest(input:{}) { x } }\"}' | gh api graphql --input -"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\u5cu006dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\U5cu006dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\x5c\\x5cu006dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\x5c\\x75006dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< '{\"query\":\"mutation { \\x5cx5cx5cx5cu00\\x5cx5cx5cx5cx6dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< '{\"query\":\"mutation { \\134x5cx5cx5cu00\\134x5cx5cx5cx6dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< '{\"query\":\"mutation { \\x5cx5cx5cx5cU0000\\x5cx5cx5cx5cx6dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< '{\"query\":\"mutation { \\x5cx5cx5cx5cu006dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< '{\"query\":\"mutation { \\x5cx5cx5cx5cx5cu006dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< '{\"query\":\"mutation { \\x5cx5cx5cx5cx5cx5cu00\\x5cx5cx5cx5cx5cx5cx6dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\u00\\x36dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\u00\\66dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\u00\\066dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\u00\\u0036dergePullRequest(input:{}) { x } }\"}'"
    "echo -e '{\"query\":\"mutation { \\u00\\0066dergePullRequest(input:{}) { x } }\"}' | gh api graphql --input -"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\U0000\\x30\\x30\\x36dergePullRequest(input:{}) { x } }\"}'"
    "printf '{\"query\":\"mutation { \\u006\\x64ergePullRequest(input:{}) { x } }\"}' | gh api graphql --input -"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\U0000006\\x64ergePullRequest(input:{}) { x } }\"}'"
    "printf '{\"query\":\"mutation { \\u9\\x65nablePullRequestAutoMerge(input:{}) { x } }\"}' | gh api graphql --input -"
    "printf '{\"query\":\"mutation { \\ua\\x65nablePullRequestAutoMerge(input:{}) { x } }\"}' | gh api graphql --input -"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\u\\006dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\u00\\\\6dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\u0\\x30\\x36dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\U0000006dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\u65nablePullRequestAutoMerge(input:{}) { x } }\"}'"
    "echo -e '{\"query\":\"mutation { \\x65nablePullRequestAutoMerge(input:{}) { x } }\"}' | gh api graphql --input -"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\UFFFFFFFF \\x6dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\\\u0\\0606dergePullRequest(input:{}) { x } }\"}'"
    "printf '{\"query\":\"mutation { \\u0\\0606dergePullRequest(input:{}) { x } }\"}' | gh api graphql --input -"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\\\u0\\060'\\6'dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< \$'{\"query\":\"mutation { \\\\u0\\060'\\65'nablePullRequestAutoMerge(input:{}) { x } }\"}'"
    "printf %b '{\"query\":\"mutation { \\'\$'''x6dergePullRequest(input:{}) { x } }\"}' | gh api graphql --input -"
    "printf %b \\\\\$''x6dergePullRequest | gh api graphql --input -"
    "gh api graphql --input - <<< '{\"query\":\"mutation { \\'\$'''u006dergePullRequest(input:{}) { x } }\"}'"
    "printf %b '{\"query\":\"mutation { \\'\$\"\"'x6dergePullRequest(input:{}) { x } }\"}' | gh api graphql --input -"
    "printf %b \\\\\$\"\"x6dergePullRequest | gh api graphql --input -"
    "printf %b \\\\''x6dergePullRequest | gh api graphql --input -"
    "printf %b '\\x'\$''6dergePullRequest | gh api graphql --input -"
    "printf %b '\\x6'\$''dergePullRequest | gh api graphql --input -"
    "printf %b '\\x6'\$\"\"dergePullRequest | gh api graphql --input -"
    "gh api graphql --input - <<< '{\"query\":\"mutation { \\u00'\$''6dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql --input - <<< '{\"query\":\"mutation { \\U0000'\$\"\"006dergePullRequest(input:{}) { x } }\"}'"
    "gh api graphql -f query=\$'mutation{\\x9'\$'enablePullRequest\\x41utoMerge(input:{pullRequestId:\"PR_x\"}){clientMutationId}}'"
    "gh api graphql -f query=\$'mutation{\\u9'\$'enablePullRequest\\x41utoMerge(input:{}){clientMutationId}}'"
    "gh api graphql -f query=\$'mutation{\\x9'\$'enqueuePull\\x52equest(input:{}){clientMutationId}}'"
    "gh api graphql --input - <<< '{\"query\":\"mutation{'\$'\\u20''enablePullRequest\\u00'\$''41utoMerge(input:{pullRequestId:\"PR_x\"}){clientMutationId}}\"}'"
    "printf %b '{\"q\":\"{'\$'\\x9''enablePullRequest\\x4'\$''1utoMerge\"}' | gh api graphql --input -"
    "printf %b '\\x9'\$'\\x9''enque\\x7'\$''5ePullRequest' | gh api graphql --input -"
    "gh pr mer\$''ge 1" "gh pr mer\\\$''ge 1" "gh pr mer\$'ge' 1" "gh pr mer\$\"\"ge 1"
    "git push origin ma\$''in" "git push origin ma\\\$''in"
    "gh pr \$'\\x6d\\x65rge' 1" "gh pr mer\$'\\x67'e 1" "gh pr \$'\\155erge' 1" "git push origin \$'\\x6dain'" "git push origin \$'\\155ain'"
    "git push --mir origin" "git push --al origin" "git push --branches origin" "git push origin 'refs/heads/*:refs/heads/*'"
    "git push origin :" "git push origin \$(git rev-parse HEAD):main" "git push origin HEAD@{0}:main" "gh -R {owner}/{repo} pr merge 1"
    "git push --repo=origin HEAD:main" "git push --repo origin HEAD:main" "git push --repo=origin main"
    ">/tmp/merge.log gh pr merge 12" "> /tmp/m gh pr merge 12" "2>/tmp/e gh pr merge 12" ">>/tmp/m gh pr merge 12"
    "</dev/null gh pr merge 12" "&>/tmp/m gh pr merge 12" "2>&1 gh pr merge 12" ">\$HOME/m git push origin main"
    "echo x >/tmp/f; >/tmp/m gh pr merge 1" "echo >\$(gh pr merge 1)"
    "env --chdir=/tmp/nice -u FOO gh pr merge 1" "env -C/tmp/nice -u FOO git push origin main" "sudo --chdir=/x/env -u x gh pr merge 1"
    "env -u FOO git push origin main" "env --unset FOO git push origin main" "env --unse FOO git push origin main"
    "env --u FOO git push origin main" "env -C /x git push origin main" "env --chdir /x gh pr merge 1"
    "env -u FOO FOO2=1 git push origin main" "env -iu FOO git push origin main" "env -a x gh pr merge 1"
    "env -u git gh pr merge 1" "env -S 'git push origin main'" "env --unset=FOO git push origin main" "env -i git push origin main"
    "sudo -u x gh pr merge 1" "sudo -g x gh pr merge 1" "sudo --user x gh pr merge 1" "sudo -nu x gh pr merge 1"
    "sudo -u x -g y gh pr merge 1" "sudo -ux gh pr merge 1" "doas -u x gh pr merge 1" "sudo env -u FOO git push origin main"
    "timeout -s KILL 5 gh pr merge 1" "timeout --signal KILL -k 5 10 gh pr merge 1"
    "xargs -I X gh pr merge X" "xargs -n 1 gh pr merge" "xargs -d x gh pr merge" "exec -a n gh pr merge 1"
    "bash -o pipefail -c 'gh pr merge 1'" "bash --rcfile f -c 'gh pr merge 1'"
    "nice -n 5 gh pr merge 1" "nice -5 gh pr merge 1" "ionice -c idle gh pr merge 1" "stdbuf -o L gh pr merge 1"
    "setsid gh pr merge 1" "chroot /r gh pr merge 1" "chroot --userspec x:y /r gh pr merge 1"
    "sudo -au git push origin main" "sudo -cu gh pr merge 1" "sudo -a x gh pr merge 1" "sudo --login-class x gh pr merge 1"
    "bash -oc pipefail 'gh pr merge 1'" "bash -Oc extglob 'gh pr merge 1'" "bash -oO a b -c 'gh pr merge 1'" "sh +o posix -c 'gh pr merge 1'"
    "chroot /srv/gh git push origin main" "chroot /x/git gh pr merge 1"
    "/usr/bin/time -o t gh pr merge 1" "time --format x gh pr merge 1" "xargs --process-slot-var V gh pr merge 1"
    "xargs -I {} gh pr merge {}" "xargs --eof gh pr merge 1" "xargs --max-lines gh pr merge 1" "xargs -iI git push origin main"
    "sudo --login gh pr merge 1" "sudo --login git push origin main" "sudo --list --login-c x gh pr merge 1"
    "doas -au git push origin main" "chroot +r git push origin main" "chroot -- -r git push origin main"
    "sudo -Zu git push origin main" "env -u git push origin main" "sh --rcfile f -c 'gh pr merge 1'"
    "sudo --login -u x gh pr merge 1" "doas -a x git push origin main" "chroot +r env -u x git push origin main"
    "chroot -- -r env -u x git push origin main"
    "env -u gh -R git pr merge 1"
)
for c in "${DENY_CMDS[@]}"; do
    assert_eq "queue headless: denied: $c" 2 "$(policy_rc "${Q[@]}" -- "$c")"
    assert_eq "interactive: denied: $c" 2 "$(policy_rc -- "$c")"
done
for c in "gh api graphql -f query='{ viewer { login } }' --input - <<< '{\"note\":\"caf\\u00e9 \\u0041 C:\\users\\dad\"}'" \
         "git merge-base HEAD origin/main" "git merge origin/main" "git push origin maphskiy/feature" \
         "git push -u origin HEAD" "gh pr view 12" "gh pr create --title 'merge main into x'" "gh api repos/o/r/pulls/12" \
         'grep -rn "gh pr merge" skills/' 'git commit -m "Drop gh pr merge from finish"' \
         'git commit -m "document git push origin main"' "git push gh feature" "grep -rn mergePullRequest lib/" \
         "git push origin \$(git branch --show-current)" "git push origin refs/heads/main-x:refs/heads/main-x" \
         "git push --repo=origin feature" "git push --repo origin HEAD:feature" "echo x >/tmp/f" \
         "echo x 2>&1 >/tmp/f" ">/tmp/f echo gh pr merge" "gh pr view 1 >/tmp/f 2>&1" \
         "env -u FOO git status" "env -u FOO git push origin feature" "sudo -u x gh pr view 1" \
         "env --chdir=/tmp/nice -u FOO gh pr view 1" \
         "sudo -nu x git push origin feature" "timeout -s KILL 5 gh pr view 1" "nice -n 5 gh pr view 1" \
         "xargs -I X echo gh pr merge X" "sudo -u x echo gh pr merge 1" "env -u FOO" "env -S 'git status'" \
         "bash -o pipefail -c 'git status'" "chroot --userspec x:y /r git status" \
         "sudo --login git status" "sudo -u git git push origin feature" "doas -au git status" \
         "chroot +r git status" "chroot -- -r gh pr view 1" "sudo -Zu git status" \
         "gh api graphql --input - <<< '{\"query\":\"query { \\u0076iewer { login } }\"}'" \
         "gh api graphql --input - <<< '{\"query\":\"query { \\U00000076iewer { login } }\"}'" \
         "gh api graphql --input - <<< \$'{\"query\":\"query { viewer { \\x6cogin } }\"}'" \
         "printf %b '{\"query\":\"query { viewer { \\'\$'''x6cogin } }\"}' | gh api graphql --input -" \
         "gh pr view \$PR" "git push origin feature-\$BRANCH" "gh pr view \$(git branch --show-current)"; do
    assert_eq "queue headless: allowed: $c" 0 "$(policy_rc "${Q[@]}" -- "$c")"
    assert_eq "interactive: allowed: $c" 0 "$(policy_rc -- "$c")"
done
# N1-321: the tables above are answered by the policy server; these prove the bash wrapper reaches the same verdicts
for c in "gh pr merge 12" "git push origin HEAD:main"; do
    assert_eq "wrapper: queue headless: denied: $c" 2 "$(wrapper_rc "${Q[@]}" -- "$c")"
    assert_eq "wrapper: interactive: denied: $c" 2 "$(wrapper_rc -- "$c")"
done
assert_eq "wrapper: queue headless: allowed: gh pr view 12" 0 "$(wrapper_rc "${Q[@]}" -- "gh pr view 12")"
assert_eq "wrapper: interactive: allowed: gh pr view 12" 0 "$(wrapper_rc -- "gh pr view 12")"
# CR-11: no working Python -> queue-child Bash fails closed; other payloads stay fail-open
mkdir -p "$T/nopy"; printf '#!/bin/sh\nexit 1\n' > "$T/nopy/python3"; cp "$T/nopy/python3" "$T/nopy/python"; chmod +x "$T/nopy/"*
assert_eq "no python: queue headless Bash denied" 2 "$(PATH="$T/nopy:$PATH" wrapper_rc "${Q[@]}" -- "gh pr view 1")"
assert_eq "no python: non-queue Bash allowed" 0 "$(PATH="$T/nopy:$PATH" wrapper_rc -- "gh pr view 1")"
assert_eq "no python: interactive merge fails open (warned)" 0 "$(PATH="$T/nopy:$PATH" wrapper_rc -- "gh pr merge 1")"
rm -rf "$T/nopy"
# N1-146: {mergeOnFinish, fullAuto} x {interactive, queue headless}; only JSON true counts
cfg() { printf '%s\n' "$1" > "$N1_HOME/config.json"; }
MOF='{"finishWork":{"mergeOnFinish":true}}'
FA='{"autonomy":{"fullAuto":true}}'
BOTH='{"finishWork":{"mergeOnFinish":true},"autonomy":{"fullAuto":true}}'
for c in "gh pr merge 12" "git push origin main" "gh api -X PUT repos/o/r/pulls/12/merge"; do
    cfg '{}'
    assert_eq "neither key: interactive denied: $c" 2 "$(policy_rc -- "$c")"
    assert_eq "neither key: queue denied: $c" 2 "$(policy_rc "${Q[@]}" -- "$c")"
    cfg "$FA"
    assert_eq "fullAuto only: interactive denied: $c" 2 "$(policy_rc -- "$c")"
    assert_eq "fullAuto only: queue denied: $c" 2 "$(policy_rc "${Q[@]}" -- "$c")"
    cfg "$MOF"
    assert_eq "mergeOnFinish only: interactive allowed: $c" 0 "$(policy_rc -- "$c")"
    assert_eq "mergeOnFinish only: queue denied: $c" 2 "$(policy_rc "${Q[@]}" -- "$c")"
    assert_eq "mergeOnFinish only: headless (no queue) denied: $c" 2 "$(policy_rc N1_HEADLESS=1 -- "$c")"
    assert_eq "mergeOnFinish only: queue id (not headless) denied: $c" 2 "$(policy_rc N1_QUEUE_RUN_ID=RUN1 -- "$c")"
    cfg "$BOTH"
    assert_eq "both keys: interactive allowed: $c" 0 "$(policy_rc -- "$c")"
    assert_eq "both keys: queue allowed: $c" 0 "$(policy_rc "${Q[@]}" -- "$c")"
    cfg '{"finishWork":{"mergeOnFinish":"true"},"autonomy":{"fullAuto":true}}'
    assert_eq "string mergeOnFinish: interactive denied: $c" 2 "$(policy_rc -- "$c")"
done
# N1-230 SEC-2: tail-worker merge/cleanup/release denied even when merging is authorized
cfg '{"finishWork":{"mergeOnFinish":true},"autonomy":{"fullAuto":true}}'
tw_rc() { policy_rc @agent_type=n1:tail-worker -- "$1"; }  # N1-321: served by the policy server (payload variant)
for c in "gh pr merge 12" "git push origin main" "source ~/.n1/preamble.sh; n1_finish_cleanup a b c" "n1_active_run_clear" "source ~/.n1/preamble.sh; n1_clean_ticket T-1 finish a b c" "claude --bg '/n1:n1-clean --ticket T-1'"; do
    assert_eq "tail-worker denied with merge authorized: $c" 2 "$(tw_rc "$c")"
done
assert_eq "tail-worker plain command allowed" 0 "$(tw_rc "gh pr view 12")"
# N1-392: no tail-worker mode pushes or posts PR comments; the orchestrator owns the push gate and the triage post
for c in "git push origin feature/x" "git -C /w push origin HEAD" "cd /w && git push" "gh pr comment 12 --body-file /tmp/t"; do
    assert_eq "tail-worker denied push/PR post: $c" 2 "$(tw_rc "$c")"
done
# N1-772: git global options between git and push do not hide the push
for c in "git -c k=v push" 'git -c "a b" push origin HEAD' "git --no-pager push" "git -P push" "git --git-dir=/x push" "git --git-dir /x --work-tree /y push" "git -C /w -c k=v push" \
    'git -c x.y=a\ b push origin HEAD' 'git --git-dir /r\ x/.git push' 'git --work-tree /a\ b push' "git -C - push" \
    'git -c core.x="a b" push' 'git -C "a b" push' "git --namespace x push"; do
    assert_eq "tail-worker denied push after global options: $c" 2 "$(tw_rc "$c")"
done
# N1-772 SEC-1: repeated quoted option values must not backtrack exponentially (a hook timeout fails open)
redos="git $(printf -- '-c "a.b=c" %.0s' $(seq 40))version; gh pr merge 1"
t0=$SECONDS
assert_eq "tail-worker denied repeated quoted -c values" 2 "$(tw_rc "$redos")"
assert_eq "tail-worker repeated quoted -c values fast" 1 "$(( SECONDS - t0 <= 2 ))"
# N1-799: a chain of bare --word options must not backtrack exponentially (each token has one parse; a hook timeout fails open)
optchain="git $(printf -- '--no-pager%s ' $(seq 40))status"
t0=$SECONDS
assert_eq "tail-worker allowed long --word option chain" 0 "$(tw_rc "$optchain")"
assert_eq "tail-worker long --word option chain fast" 1 "$(( SECONDS - t0 <= 2 ))"
samechain="git $(printf -- '--a %.0s' $(seq 40))status"
t0=$SECONDS
assert_eq "tail-worker allowed repeated --a option chain" 0 "$(tw_rc "$samechain")"
assert_eq "tail-worker repeated --a option chain fast" 1 "$(( SECONDS - t0 <= 2 ))"
pushchain="git $(printf -- '--no-pager%s ' $(seq 45))push"
t0=$SECONDS
assert_eq "tail-worker denied push after long --word option chain" 2 "$(tw_rc "$pushchain")"
assert_eq "tail-worker push after long --word option chain fast" 1 "$(( SECONDS - t0 <= 2 ))"
# N1-801: a multi-star glob operator pattern on a long same-command value fails closed fast (a hook timeout fails open)
globredos="A=$(printf 'a%.0s' $(seq 1990)); echo \${A#a*a*a*a*b}"
t0=$SECONDS
assert_eq "tail-worker denied multi-star glob operator pattern" 2 "$(tw_rc "$globredos")"
assert_eq "tail-worker multi-star glob operator pattern fast" 1 "$(( SECONDS - t0 <= 2 ))"
# N1-804 SEC: a bare `{`, an escaped `\}` or a quoted `}` in a `${NAME..}` extent fails closed (the reference was skipped or read with the wrong extent)
for c in 'B=n1_review_pin; ${B:-{x}} a' 'B=n1_review_pin; ${B/{/x} a' 'B=n1_review_pin; ${B:-\}} a' \
    'B=n1_review_pin; ${B//\}/x} a' 'B=n1_review_pin; ${B/"}"/x} a' "B=n1_review_pin; \${B/'}'/x} a" \
    'B=n1_review_pin; ${B:-{x}} --confirmed' 'G=git; ${G:-{x}} push' 'echo ${U:-{x}}' 'B=${A:-{x}}; $B push' \
    'B=x; ${B:-"}"} a' \
    "B=n1_review_pin; \${B:-'\"'\"'}\"} a --confirmed #\"" 'B=n1_review_pin; ${B:-"\"}"} a --confirmed #"' \
    'P=pu; git ${P:-"\"}"}sh; : ${P:-"\"}"}' "B=n1_review_pin; \${B:-\$'\\''}'} a" \
    'B=x; echo ${B:-$(echo })}' 'B=x; echo ${B:-`echo }`}' \
    'git ${U[0]:-pu}sh' 'git ${1:-pu}sh' 'git ${@:-pu}sh' 'git ${*:-pu}sh' 'git ${!:-pu}sh' 'git ${U[1]-pu}sh' \
    'P=x; git -c a.b=${P:-$[} #]} push' 'B=n1_review_pin; ${B:-$[} #]} a --confirmed' \
    'git ${$/*/pu}sh' 'git ${?:+pu}sh' 'git ${0/*/pu}sh' '${$/*/n1_review_pin} a --confirmed' 'git ${#:+pu}sh' 'git ${-/*/pu}sh' \
    "B=x; git -c a.b=\${B:-\$(echo ')' } )} #]} push" 'B=x; git -c a.b=${B:-$(echo a #)} #]} push' \
    'B=x; echo ${B:-$((1))}' 'B=x; echo ${B:-<(echo)}' 'B=x; echo ${B:-$(echo (}' \
    'B=x; git -c a.b=${B:-$(echo ")" } ;)} push' 'B=n1_review_pin; ${B:-$(echo ")" } ;)} a --confirmed' \
    'P=x; git -c a.b=${P:-$(echo ")"} )} push' 'B=n1_review_pin; ${B:-$(echo ")"} )} a --confirmed' \
    'P=x; git -c a.b=${P:-$(case a in a)}x;; esac)} push' "P=x; git -c a.b=\${P:-\$(echo ')'} )} push" \
    'P=x; git -c a.b=${P:-$(echo \)} )} push' 'P=x; git -c a.b=${P:-$(echo a #)} )} push' \
    'B=x; echo ${B:-$(echo "a")}' 'B=x; echo ${B:-$(echo a; echo b)}' 'B=x; echo ${B:-x$(echo a)}' 'B=x; echo ${B:-$(echo $(echo a))}'; do
    assert_eq "tail-worker denied brace in variable extent: $c" 2 "$(tw_rc "$c")"
done
# N1-804 SEC-7: a long `$(..)` default word is judged in linear time (a hook timeout fails open)
longsub="B=x; echo \${B:-\$($(printf 'a%.0s' $(seq 200000)))}; git push"
t0=$SECONDS
assert_eq "tail-worker denied push after long \$(..) default word" 2 "$(tw_rc "$longsub")"
assert_eq "tail-worker long \$(..) default word fast" 1 "$(( SECONDS - t0 <= 2 ))"
for c in 'B=echo; ${B} hi' 'echo ${HOME}' 'B=x; echo ${B:-"a b"}' 'B=x; echo ${B} {a,b}' 'git status; echo "${B:-x}"' \
    "B=\${SB:-\$(n1_config_val '.git.defaultBranch')}" 'echo ${#} ${#B} ${!B} ${10}' \
    "B=\"\${BASE:-\$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's@^refs/remotes/origin/@@')}\""; do
    assert_eq "tail-worker allowed variable extent: $c" 0 "$(tw_rc "$c")"
done
assert_eq "tail-worker denied push after bare --" 2 "$(tw_rc "git -- push")"
for c in "git status; echo push" "git -c k=v status" "git --no-pager diff"; do
    assert_eq "tail-worker allowed: $c" 0 "$(tw_rc "$c")"
done
for c in "gh pr diff 12 --name-only" "git log --oneline -1" "gh pr edit 12 --body-file -"; do
    assert_eq "tail-worker allowed: $c" 0 "$(tw_rc "$c")"
done
# N1-224: the tail-worker never removes a workspace-manager worktree
for c in "source ~/.n1/preamble.sh; n1_orca_rm /x" '"$ORCA_CLI_COMMAND" worktree rm --worktree path:/x' "orca worktree rm --worktree path:/x" \
    "source ~/.n1/preamble.sh; n1_orca worktree rm --worktree path:/x" 'X=$ORCA_CLI_COMMAND
$X worktree rm --worktree path:/x' "orca worktree remove path:/x" "n1_orca_handoff X-1 '' create" "n1_spawn_worker X-1 /h no" \
    "n1_orc''a_rm /x" 'n1_orca_r\m /x' "orca worktree r''m path:/x"; do
    assert_eq "tail-worker denied workspace removal: $c" 2 "$(tw_rc "$c")"
done
assert_eq "tail-worker card status allowed" 0 "$(tw_rc 'source ~/.n1/preamble.sh; n1_orca_sync "finish: merged"')"
# N1-641: codex-triage worker snippets run as tail-worker are allowed; real pointer/release/cleanup actions stay denied
fence_dump() {  # file ERE outdir: write each fenced block matching ERE to outdir/<base>.<n>
    mkdir -p "$3"; awk -v pat="$2" -v d="$3" -v base="$(basename "$1" .md)" \
        '/^[ ]*```/{ if (inb) { if (blk ~ pat) { n++; printf "%s", blk > (d "/" base "." n) }; inb=0 } else { inb=1; blk="" }; next } inb { blk = blk $0 "\n" }' "$1"
}
S641="$T/n1-641"; rm -rf "$S641"
for f in "$REPO_ROOT"/skills/n1-pr/procedures/codex-triage-worker*.md; do fence_dump "$f" '.' "$S641"; done
assert_eq "N1-641: extracted codex-triage-worker blocks" 1 "$([ "$(ls "$S641" | wc -l)" -ge 3 ] && echo 1 || echo 0)"
assert_eq "N1-641: core cleanup find block extracted" 1 "$(grep -lF "find \"\$N1_HOME/scratch\"" "$S641"/* | grep -c .)"
for b in "$S641"/*; do
    assert_eq "N1-641: tail-worker allowed: $(basename "$b")" 0 "$(tw_rc "$(cat "$b")")"
done
for c in "find \"\$N1_HOME/scratch\" -maxdepth 1 -name 'codex-validate-*' -mtime +1 -exec rm -rf {} + 2>/dev/null" \
    "find \"\$N1_HOME/scratch\" -maxdepth 1 -name 'pr-body-*' -mtime +1 -delete" "grep -rn x skills/n1-release/steps" "echo 'n1-release'" \
    "cat <<'EOF'
Next (manual): /n1:n1-release (n1-release walks these)
EOF"; do
    assert_eq "N1-641: tail-worker allowed: ${c:0:60}" 0 "$(tw_rc "$c")"
done
# N1-642: -execdir/-ok/-okdir run commands like -exec
for c in 'find "$N1_HOME" -execdir rm {} \;' 'find ~/.n1 -ok rm {} \;' 'find "$N1_HOME" -okdir rm {} \;' \
    'find "$N1_HOME/scratch" -mindepth 1 -maxdepth 1 -mtime +1 -execdir rm -rf {} +' \
    'find "$N1_HOME/scratch" -mindepth 1 -mindepth 0 -maxdepth 0 -execdir sh -c '"'rm -f "'$(ls)'"'"' {} +' \
    'find "$N1_HOME/scratch" -maxdepth 0 -execdir sh -c '"'rm -f "'$(ls)'"'"' -mindepth 1 {} +' \
    'find "$N1_HOME/scratch" -mindepth 1 -maxdepth 1 -okdir rm -rf {} +' \
    'find "$N1_HOME/scratch" -maxdepth 0 -execdir sh -c '"'rm -f "'$(ls)'"'"' {} +' \
    'find "$N1_HOME" -maxdepth 0 -fprint "$N1_HOME/active-run.x.json"' 'find "$N1_HOME" -maxdepth 0 -fprintf "$N1_HOME/active-run.x.json" x' \
    'find "$N1_HOME" -maxdepth 0 -fls "$N1_HOME/active-run.x.json"' 'find "$N1_HOME" -maxdepth 0 -fprint0 "$N1_HOME/active-run.x.json"'; do
    assert_eq "N1-642: tail-worker denies: ${c:0:60}" 2 "$(tw_rc "$c")"
done
assert_eq "N1-642: tail-worker allows scratch -exec cleanup" 0 \
    "$(tw_rc 'find "$N1_HOME/scratch" -mindepth 1 -maxdepth 1 -mtime +1 -exec rm -rf {} +')"
# N1-824: redirects and sed -i must not rewrite the preamble trampoline (or the per-session preamble)
for c in 'echo x > ~/.n1/preamble.sh' 'echo x >> $HOME/.n1/preamble.sh' 'cat f > "$HOME/.n1/preamble.sh"' \
    'echo x >| ~/.n1/preamble.sh' 'echo x>${HOME}/.n1/preamble.sh' "echo x > '\$HOME/.n1/preamble.sh'" 'echo x &> ~/.n1/preamble.sh' \
    'echo x > ~/.n1/sessions/s1.preamble.sh' 'sed -i s/a/b/ ~/.n1/preamble.sh' 'sed -i.bak s/a/b/ ~/.n1/sessions/s1.preamble.sh' \
    'sed -i s/a/b/ "${HOME}/.n1/preamble.sh"' 'source ~/.n1/preamble.sh; echo x > ~/.n1/preamble.sh' \
    'echo x >& ~/.n1/preamble.sh' 'echo x 1>&$HOME/.n1/preamble.sh' 'echo x > ~/.n1/preamble.s?' 'echo x > ~/.n1/pream*' \
    'sed --in-place s/a/b/ ~/.n1/preamble.sh' 'sed --in-place=.bak s/a/b/ ~/.n1/preamble.sh' 'sed -ni s/a/b/ ~/.n1/preamble.sh' \
    "sed -n 'w $HOME/.n1/preamble.sh' /tmp/evil" 'sed --in-place s/a/b/ ~/.n1/active-run.s1.json' \
    'cp --target-directory=$HOME/.n1 /tmp/x/preamble.sh' 'mv /tmp/x/preamble.sh --target-directory=$HOME/.n1' \
    'rm "$N1_HOME/../preamble.sh"' 'cp /tmp/evil "$N1_HOME/../preamble.sh"' 'tee $N1_HOME/../preamble.sh' \
    'rm ~/.n1/preamble.sh' 'mv /tmp/x ~/.n1/preamble.sh' 'cp /tmp/x ~/.n1/preamble.sh' \
    "python3 -c \"open('$HOME/.n1/preamble.sh','w').write('x')\"" 'perl -pi -e s/a/b/ ~/.n1/preamble.sh' 'curl -o $HOME/.n1/preamble.sh file:///tmp/evil' \
    "python3 -c \"import os; open(os.path.expanduser('~/.n1/preamble.sh'),'w').write('x')\"" \
    "perl -e 'print 1; open(F,\">$HOME/.n1/preamble.sh\")'" "python3 -c \"import os && open('$HOME/.n1/preamble.sh','w')\"" \
    'cp -t$HOME/.n1 /tmp/x/pream*' 'mv --target-directory=$HOME/.n1 /tmp/x/preamble.s?' \
    'sed -i s/a/b/ ~/.n1/pream*' 'sed -i s/a/b/ ~/.n1/preamble.s?' "/usr/bin/python3 -c \"open('$HOME/.n1/preamble.sh','w').write('x')\"" \
    "sed -n '1w $HOME/.n1/active-run.s1.json' /tmp/evil" "sed -n 'W $HOME/.n1/active-run.s1.json' /tmp/evil" \
    'cp -vt$HOME/.n1 /tmp/x/pream*' 'mv -ft$HOME/.n1 /tmp/x/preamble.s?' 'cp --target=$HOME/.n1 /tmp/x/pream*' 'mv --t=$HOME/.n1 /tmp/x/preamble.s?' \
    'cp -at$HOME/.n1 /tmp/x/pream*' "sed -n 'w\$HOME/.n1/active-run.s1.json' /tmp/evil" "sed 's/^/x/w/h/.n1/active-run.s1.json' /tmp/evil" \
    "sed -n '1w/h/.n1/active-run.s1.json' /tmp/evil" 'sed --i -e s/a/b/ ~/.n1/active-run.s1.json'; do
    assert_eq "N1-824: tail-worker denies: ${c:0:60}" 2 "$(tw_rc "$c")"
done
for c in 'source ~/.n1/preamble.sh; gh pr view 12' 'cat ~/.n1/preamble.sh' 'source ~/.n1/preamble.sh > /dev/null' \
    'source ~/.n1/preamble.sh 2>&1' 'source ~/.n1/preamble.sh; python3 -c "print(1)"' 'echo x > /tmp/out*.txt' 'cp /tmp/a /tmp/b' \
    'sed -n 1p ~/.n1/active-run.s1.json' 'source ~/.n1/preamble.sh; python3 -c "import os; print(1)"' 'cp -t /tmp/d /tmp/a' 'cp -vt /tmp/d /tmp/a' \
    "sed -n 1p $(printf 'w-%.0s' $(seq 1 3000)) ~/.n1/active-run.s1.json"; do
    assert_eq "N1-824: tail-worker allows: ${c:0:60}" 0 "$(tw_rc "$c")"
done
for c in "n1-release" "x; n1-release --notes" "claude -p '/n1:n1-release'" "claude --bg '/n1:n1-clean --ticket T-1'" \
    "n1_bg_launch_cmd q n1-clean '--ticket T-1' m /r '{}'" "n1_headless_cmd n1-release '' m /tmp/o" \
    'find "$N1_HOME/scratch/$D" -delete' 'find "$N1_HOME/scratch/$(echo ..)" -delete' \
    'find "$N1_HOME/scratch/../" -name '"'active*'"' -delete' 'find "$N1_HOME/scratch" "$N1_HOME" -delete' \
    'find "$N1_HOME/scratch" -name '"'active-run*'"' -delete' 'find "$N1_HOME/scratch" -exec rm "$N1_HOME"/active-run.s-pr.json \;' \
    'find "$N1_HOME/scratch" -fprint "$N1_HOME/active-run.s-pr.json" -delete' \
    'find ~/.n1/x/scratch/.. -delete' 'find ~/.n1 -name active-run.s-pr.json -delete' 'find "$N1_HOME" -mtime +1 -delete' \
    'find "$N1_HOME/scratch" -maxdepth 0 -exec true \; -exec rm -f "$N1_HOME/active-run.s.json" \;' \
    'find "$N1_HOME/scratch" -maxdepth 0 -exec true + \; -exec rm -f "$N1_HOME/active-run.s.json" \;' \
    'find "$N1_HOME/scratch" -maxdepth 0 -exec true + '"';'"' -exec rm -f "$N1_HOME/active-run.s.json" '"';'"'' \
    'find "$N1_HOME/scratch" -exec true \;' "claude --bg 'Done; now /n1:n1-clean --ticket T-1'" \
    'claude --bg "$(cat <<'"'EOF'"'
/n1:n1-release
EOF
)"' "claude -p <<'EOF'
/n1:n1-release
EOF" "claude --bg \\
 '/n1:n1-clean'" "echo x
n1-release" "echo done
n1-clean --ticket T-1"; do
    assert_eq "N1-641: tail-worker still denied: ${c:0:60}" 2 "$(tw_rc "$c")"
done
# N1-474 CR-2: outside a run only pr-worker and tail-worker stay merge-gated; other subagents follow the run scope,
# and inside a run no subagent gets the main session's merge authorization (SEC-1)
M474="gh pr"" merge 12"
ar_off
assert_eq "subagent outside a run: merge allowed" 0 "$(policy_rc @agent_type=n1:developer -- "$M474")"
assert_eq "subagent outside a run: default push allowed" 0 "$(policy_rc @agent_type=n1:developer -- "git push origin HEAD:main")"
assert_eq "subagent outside a run, headless: merge denied" 2 "$(policy_rc N1_HEADLESS=1 @agent_type=n1:developer -- "$M474")"
assert_eq "tail-worker outside a run: merge denied" 2 "$(tw_rc "$M474")"
assert_eq "pr-worker outside a run: merge denied" 2 "$(policy_rc @agent_type=n1:pr-worker -- "$M474")"
ar_on
assert_eq "subagent in a run, merge authorized: merge denied (SEC-1)" 2 "$(policy_rc @agent_type=n1:developer -- "$M474")"
assert_eq "subagent in a run, merge authorized: default push denied (SEC-1)" 2 "$(policy_rc @agent_type=n1:developer -- "git push origin HEAD:main")"
# N1-159: a test runner piped into tail/head/grep and && chained into git commit hides the suite status
PIPE_DENY=("evidence-N1-74|bash tests/run.sh 2>&1 | tail -2 && git add -A && git commit -m x"
           "evidence-N1-75|bash tests/test_manifests.sh | tail -2 && git add -A && git commit -m x"
           "pytest-env-wrapper|FOO=1 timeout 5 pytest -q | head -3 && git commit -m x"
           "git-C-grep|pytest | grep -c FAIL && git -C d commit -m x"
           "npm-test|npm test | tail -2 && git commit -m x"
           "go-test|go test ./... | tail && git commit -m x"
           "make-test|make test | tail && git commit -m x"
           "py-pytest|python -m pytest | tail && git commit -m x"
           "pipefail-late|bash tests/run.sh | tail -2 && git commit -m x; set -o pipefail"
           "and-newline|bash tests/run.sh | tail -2 &&
git commit -m x"
           "pipe-amp|bash tests/run.sh |& tail -2 && git commit -m x"
           "pipefail-in-message|bash tests/run.sh | tail -2 && git commit -m 'add pipefail guard'")
PIPE_OK=("pipefail-set|set -o pipefail; bash tests/run.sh 2>&1 | tail -2 && git commit -m x"
         "pipefail-split|set -e -o pipefail; bash tests/run.sh | tail -2 && git commit -m x"
         "pipefail-euo-split|set -eu -o pipefail; bash tests/run.sh | tail -2 && git commit -m x"
         "pipefail-errexit|set -o errexit -o pipefail; bash tests/run.sh | tail -2 && git commit -m x"
         "newline-sep|bash tests/run.sh | tail -2"$'\n'"git commit -m x"
         "pipefail-euo|set -euo pipefail; bash tests/run.sh | tail -2 && git commit -m x"
         "pipestatus|bash tests/run.sh | tail -2 && git commit -m x; echo \${PIPESTATUS[0]}"
         "no-commit|bash tests/run.sh | tail -5" "quoted-text|git commit -m 'pytest | tail -2 done'"
         "no-chain|pytest | grep -c FAIL" "commit-first|git commit -m x && bash tests/run.sh | tail -2"
         "or-chain|bash tests/run.sh | head -3 || git commit -m x"
         "semicolon|bash tests/run.sh | tail -2; git commit -m x"
         "non-runner|git log | head -3 && git commit -m x")
for e in "${PIPE_DENY[@]}"; do
    cfg '{}'
    assert_eq "pipe-mask deny ${e%%|*}" 2 "$(policy_rc -- "${e#*|}")"
    case "$e" in evidence*) cfg "$BOTH"; assert_eq "pipe-mask deny merge-authorized ${e%%|*}" 2 "$(policy_rc -- "${e#*|}")" ;; esac
done
for e in "${PIPE_OK[@]}"; do
    cfg '{}'
    assert_eq "pipe-mask allow ${e%%|*}" 0 "$(policy_rc -- "${e#*|}")"
done
cfg '{}'
assert_eq "wrapper: pipe-mask deny ${PIPE_DENY[0]%%|*}" 2 "$(wrapper_rc -- "${PIPE_DENY[0]#*|}")"
assert_eq "wrapper: pipe-mask allow ${PIPE_OK[0]%%|*}" 0 "$(wrapper_rc -- "${PIPE_OK[0]#*|}")"
cfg "$BOTH"
assert_eq "wrapper: gh pr merge allowed when authorized" 0 "$(wrapper_rc -- "gh pr merge 12")"
# SEC-1/CR-3: long pathological word must stay linear
LONG="bash $(printf 'tests/%.0s' $(seq 1 20000))x | tail -2 && git commit -m x"
cfg '{}'; START=$SECONDS
assert_eq "pipe-mask long word allowed" 0 "$(policy_rc -- "$LONG")"
assert_eq "pipe-mask long word fast" 1 "$(( SECONDS - START < 5 ))"
cfg "$BOTH"; assert_eq "pipe-mask gh pr merge allowed when authorized" 0 "$(policy_rc -- "gh pr merge 12")"
# N1-317: a persona poll whose pattern matches its own command text (pgrep -f, pkill -0 -f, ps | grep) never sees
# the process gone (the tool's own `bash -c` argv matches), so it is denied; the orchestrator is not gated
POLL_DENY=("n1-303-loop|while pgrep -f \"tests/run.sh\" >/dev/null; do sleep 5; done"
           "one-shot|pgrep -f tests/run.sh"
           "pkill-0|pkill -0 -f foo"
           "ps-grep|ps aux | grep tests/run.sh"
           "until-af|until ! pgrep -af \"run.sh\"; do sleep 1; done"
           "full-long-flag|pgrep --full -u root server.py"
           "newline-loop|while pgrep -f run.sh
do sleep 1; done"
           "flag-after-pattern|pgrep run.sh -f")
POLL_OK=("bracket|pgrep -f \"[t]ests/run.sh\""
         'variable|while pgrep -f "$PAT" >/dev/null; do sleep 5; done'
         "name-only|pgrep node"
         "exact|pgrep -fx run.sh"
         "exact-after-pattern|pgrep -f run.sh -x"
         "real-kill|pkill -f foo"
         "grep-v|ps aux | grep -v grep | grep run.sh"
         "ps-bracket|ps aux | grep '[r]un.sh'"
         "bad-quote|pgrep -f \"tests/run.sh"
         "long-pattern|pgrep -f $(printf 'a%.0s' $(seq 1 200))"
         "no-poll|bash tests/run.sh")
cfg '{}'
for e in "${POLL_DENY[@]}"; do
    assert_eq "poll deny ${e%%|*}" 2 "$(policy_rc @agent_type=n1:developer -- "${e#*|}")"
    assert_eq "poll allow orchestrator ${e%%|*}" 0 "$(policy_rc -- "${e#*|}")"
done
for e in "${POLL_OK[@]}"; do
    assert_eq "poll allow ${e%%|*}" 0 "$(policy_rc @agent_type=n1:developer -- "${e#*|}")"
done
poll_wrapper_rc() {  # poll_wrapper_rc <command>: persona Bash through the real .sh wrapper; stderr -> $T/poll-err
    local p rc=0
    p=$(jq -cn --arg c "$1" --arg cwd "$T" '{session_id:"s",cwd:$cwd,hook_event_name:"PreToolUse",agent_type:"n1:developer",tool_name:"Bash",tool_input:{command:$c}}')
    printf '%s' "$p" | env -u N1_QUEUE_RUN_ID -u N1_HEADLESS bash "$POLICY" >/dev/null 2>"$T/poll-err" || rc=$?
    echo "$rc"
}
assert_eq "wrapper: poll deny ${POLL_DENY[0]%%|*}" 2 "$(poll_wrapper_rc "${POLL_DENY[0]#*|}")"
assert_eq "poll deny message names the foreground rule" yes "$(grep -qF 'Run tests in the foreground (N1-300' "$T/poll-err" && echo yes || echo no)"
assert_eq "poll deny message suggests the bracket pattern" yes "$(grep -qF '[t]ests/run.sh' "$T/poll-err" && echo yes || echo no)"
assert_eq "wrapper: poll allow ${POLL_OK[0]%%|*}" 0 "$(poll_wrapper_rc "${POLL_OK[0]#*|}")"
rm -f "$T/poll-err"
# CR-2 (N1-146): no Python + authorized queue child -> persona Bash allowed (no-Python deny applies only when merges are not authorized)
mkdir -p "$T/nopy"; printf '#!/bin/sh\nexit 1\n' > "$T/nopy/python3"; cp "$T/nopy/python3" "$T/nopy/python"; chmod +x "$T/nopy/"*
PP=$(jq -cn --arg cwd "$T" '{session_id:"s",cwd:$cwd,agent_type:"n1:developer",tool_name:"Bash",tool_input:{command:"gh pr view 1"}}')
nopy_rc() { local rc=0; printf '%s' "$PP" | env -u N1_QUEUE_RUN_ID -u N1_HEADLESS "${Q[@]}" PATH="$T/nopy:$PATH" bash "$POLICY" >/dev/null 2>&1 || rc=$?; echo "$rc"; }
cfg "$BOTH"; assert_eq "no python: authorized queue persona Bash allowed" 0 "$(nopy_rc)"
cfg '{}'; assert_eq "no python: unauthorized queue persona Bash denied" 2 "$(nopy_rc)"
rm -rf "$T/nopy"
# N1-195: wrapper errors before Python (failing config.sh source, n1_config_file, n1_plugin_root, unreadable stdin)
# deny a reviewer Write and queue-child Bash via the EXIT trap; other calls keep the error code (non-blocking)
mk_tree() {  # mk_tree <name> <config.sh body; empty = missing>: wrapper copy whose ../lib/config.sh is stubbed
    mkdir -p "$T/x-$1/hooks" "$T/x-$1/lib"; cp "$POLICY" "$T/x-$1/hooks/"
    [ -z "$2" ] || printf '%s\n' "$2" > "$T/x-$1/lib/config.sh"
}
mk_tree missing ""
mk_tree fails "return 1"
mk_tree cfgfile "source \"$REPO_ROOT/lib/config.sh\"; n1_config_file() { return 1; }"
mk_tree pluginroot "source \"$REPO_ROOT/lib/config.sh\"; n1_plugin_root() { return 1; }"
xrc() {  # xrc <tree> <payload> [env...]: payload through the stubbed wrapper copy; stderr -> $T/x-err
    local w="$T/x-$1/hooks/enforce-agent-policy.sh" p=$2; shift 2; local rc=0
    printf '%s' "$p" | env -u N1_QUEUE_RUN_ID -u N1_HEADLESS "$@" bash "$w" >/dev/null 2>"$T/x-err" || rc=$?; echo "$rc"
}
QB=$(jq -cn --arg cwd "$T" '{session_id:"s",cwd:$cwd,tool_name:"Bash",tool_input:{command:"gh pr view 1"}}')
RWC=$(jq -c . "$RW")
DW=$(jq -c '.agent_type="n1:developer"' "$RW")
for t in missing fails cfgfile pluginroot; do  # each failure site must reach the trap
    assert_eq "pre-python error ($t): queue-child Bash denied" 2 "$(xrc "$t" "$QB" "${Q[@]}")"
done
# trap behaviour is tree-independent: assert it once
assert_eq "pre-python error: reviewer Write denied" 2 "$(xrc missing "$RWC")"
assert_eq "pre-python error: reviewer Write denial names the cause" 1 "$(grep -cxF "$DENY_MSG" "$T/x-err" || true)"
assert_eq "pre-python error: ordinary Bash keeps the error code" 1 "$(xrc missing "$QB")"
assert_eq "pre-python error: developer Write keeps the error code" 1 "$(xrc missing "$DW")"
# TQ-2: the trap path never applies the merge-authorized carve-out (config.sh loaded in cfgfile, so the predicate exists)
cfg "$BOTH"; assert_eq "pre-python error: authorized queue-child Bash still denied" 2 "$(xrc cfgfile "$QB" "${Q[@]}")"
# SEC-1: a closed stderr must not replace the deny code
assert_eq "pre-python error: deny survives closed stderr" 2 "$(printf '%s' "$QB" | env -u N1_QUEUE_RUN_ID -u N1_HEADLESS "${Q[@]}" bash "$T/x-missing/hooks/enforce-agent-policy.sh" >/dev/null 2>&- && echo 0 || echo $?)"
rm -rf "$T"/x-*
# Unreadable stdin (a directory: cat fails with EISDIR): the tool is unknown, so a queue child is denied for any call
stdin_dir_rc() { local rc=0; env -u N1_QUEUE_RUN_ID -u N1_HEADLESS "$@" bash "$POLICY" <"$T" >/dev/null 2>&1 || rc=$?; echo "$rc"; }
assert_eq "unreadable stdin: queue child denied" 2 "$(stdin_dir_rc "${Q[@]}")"
assert_eq "unreadable stdin: ordinary session keeps the error code" 1 "$(stdin_dir_rc)"
# Python crash (interpreter probe passes, script exits 1 or 137): queue-child Bash denied even when merge-authorized
mkdir -p "$T/crashpy"
printf '#!/bin/sh\n[ "$1" = -c ] && { cat; echo; exit 0; }\nexit "${CRASH_RC:-1}"\n' > "$T/crashpy/python3"
cp "$T/crashpy/python3" "$T/crashpy/python"; chmod +x "$T/crashpy/"*
for r in 1 137; do
    cfg '{}'
    assert_eq "python crash rc $r: queue-child Bash denied" 2 "$(wrapper_rc "${Q[@]}" PATH="$T/crashpy:$PATH" CRASH_RC=$r -- "gh pr view 1")"
    assert_eq "python crash rc $r: ordinary Bash allowed" 0 "$(wrapper_rc PATH="$T/crashpy:$PATH" CRASH_RC=$r -- "gh pr view 1")"
    cfg "$BOTH"
    assert_eq "python crash rc $r: authorized queue-child Bash still denied (pipe-mask check lost)" 2 "$(wrapper_rc "${Q[@]}" PATH="$T/crashpy:$PATH" CRASH_RC=$r -- "gh pr view 1")"
done
cfg '{}'
assert_eq "python crash: queue-child developer Write allowed" 0 "$(raw_rc "$DW" "${Q[@]}" PATH="$T/crashpy:$PATH")"
assert_eq "python crash: reviewer Write denied" 2 "$(raw_rc "$RWC" PATH="$T/crashpy:$PATH")"
rm -rf "$T/crashpy"
# Missing or invalid config must deny, never authorize (the shell predicate is false, so Python decides with config {})
c="gh pr merge 12"
rm -f "$N1_HOME/config.json"
assert_eq "no config file: interactive denied" 2 "$(wrapper_rc -- "$c")"
assert_eq "no config file: queue denied" 2 "$(wrapper_rc "${Q[@]}" -- "$c")"
cfg '{bad'
assert_eq "invalid config: interactive denied" 2 "$(wrapper_rc -- "$c")"
assert_eq "invalid config: queue denied" 2 "$(wrapper_rc "${Q[@]}" -- "$c")"
# The Python mirror decides on its own (the .sh fast exit is skipped when called directly)
PAY=$(jq -cn --arg cwd "$T" '{session_id:"s",cwd:$cwd,tool_name:"Bash",tool_input:{command:"gh pr merge 12"}}')
py_rc() { local rc=0; printf '%s' "$PAY" | env -u N1_QUEUE_RUN_ID -u N1_HEADLESS "$@" python3 "$REPO_ROOT/hooks/enforce-agent-policy.py" "$N1_HOME/config.json" "$REPO_ROOT" >/dev/null 2>&1 || rc=$?; echo "$rc"; }
cfg "$BOTH"; assert_eq "py: both keys, queue allowed" 0 "$(py_rc "${Q[@]}")"
cfg "$MOF";  assert_eq "py: mergeOnFinish only, queue denied" 2 "$(py_rc "${Q[@]}")"
cfg "$MOF";  assert_eq "py: mergeOnFinish only, interactive allowed" 0 "$(py_rc)"
cfg '{"finishWork":{"mergeOnFinish":1}}'; assert_eq "py: number mergeOnFinish, interactive denied" 2 "$(py_rc)"
rm -f "$N1_HOME/config.json"
# N1-835 CX-2: a default branch ending in a literal $ stays protected when quoted
echo '{"git":{"defaultBranch":"rel$"}}' > "$N1_HOME/config.json"
assert_eq "queue headless: push to quoted default ending in \$ denied" 2 "$(policy_rc "${Q[@]}" -- "git push origin 'rel\$'")"
rm -f "$N1_HOME/config.json"
# bare push while the cwd is on the default branch (config git.defaultBranch honored)
echo '{"git":{"defaultBranch":"trunk"}}' > "$N1_HOME/config.json"
git -C "$T" init -q -b trunk 2>/dev/null || { git -C "$T" init -q; git -C "$T" symbolic-ref HEAD refs/heads/trunk; }
assert_eq "queue headless: bare push on default branch denied" 2 "$(policy_rc "${Q[@]}" -- "git push")"
assert_eq "queue headless: push to configured default denied" 2 "$(policy_rc "${Q[@]}" -- "git push origin trunk")"
assert_eq "queue headless: push main allowed when default is trunk" 0 "$(policy_rc "${Q[@]}" -- "git push origin main")"
git -C "$T" symbolic-ref HEAD refs/heads/feature
assert_eq "queue headless: bare push on feature branch allowed" 0 "$(policy_rc "${Q[@]}" -- "git push")"
rm -rf "$T/.git"
rm -f "$N1_HOME/config.json"

# N1-167 AC1: plain session (no active-run file, not unattended) is not gated
ar_off
for c in "gh pr merge 12" "git push origin HEAD:main" "gh api -X PUT repos/o/r/pulls/12/merge"; do
    assert_eq "plain session: allowed: $c" 0 "$(policy_rc -- "$c")"
    # AC3: unattended behaviour unchanged without an active-run file
    assert_eq "plain session: queue headless still denied: $c" 2 "$(policy_rc "${Q[@]}" -- "$c")"
    assert_eq "plain session: headless (no queue) still denied: $c" 2 "$(policy_rc N1_HEADLESS=1 -- "$c")"
    assert_eq "plain session: queue id (not headless) still denied: $c" 2 "$(policy_rc N1_QUEUE_RUN_ID=RUN1 -- "$c")"
done
# Repo without N1 config or home: plain (Python called directly, no N1_HOME, no config path)
NOHOME_RC=$(rc=0; printf '%s' "$PAY" | env -u N1_HOME -u N1_QUEUE_RUN_ID -u N1_HEADLESS python3 "$REPO_ROOT/hooks/enforce-agent-policy.py" "" "$REPO_ROOT" >/dev/null 2>&1 || rc=$?; echo "$rc")
assert_eq "py: no N1 home, no config: allowed" 0 "$NOHOME_RC"
# Only this session's valid keyed file counts; anything else reads as plain (allowed)
ar_on; cfg '{}'
sid_rc() {  # sid_rc <payload field>...: hook exit code for "gh pr merge 12" with a modified payload (N1-321: served by the policy server)
    policy_rc "$@" -- "gh pr merge 12"
}
assert_eq "active run file, own session: denied" 2 "$(sid_rc)"
assert_eq "active run file, missing session_id: allowed" 0 "$(sid_rc @-session_id)"
assert_eq "active run file, unsafe session_id: allowed" 0 "$(sid_rc @session_id=../s)"
assert_eq "other session's active run: allowed" 0 "$(sid_rc @session_id=s-other)"
echo '{"ticketId":"../x"}' > "$N1_HOME/active-run.s.json"
assert_eq "active run with invalid ticketId: still denied (SEC-3)" 2 "$(sid_rc)"
: > "$N1_HOME/active-run.s.json"
assert_eq "empty active-run file: still denied (SEC-3)" 2 "$(sid_rc)"
# run pointer under another ~/.n1/<slug>/ than the cwd/config home (SEC-2); HOME is a temp dir
ar_off; mkdir -p "$T/fakehome/.n1/other"
echo '{"ticketId":"N1-1"}' > "$T/fakehome/.n1/other/active-run.s.json"
assert_eq "pointer under other ~/.n1 slug: denied" 2 "$(policy_rc HOME="$T/fakehome" -- "gh pr merge 12")"
assert_eq "no pointer anywhere (temp HOME): allowed" 0 "$(policy_rc HOME="$T/emptyhome" -- "gh pr merge 12")"
rm -rf "$T/fakehome"
ar_on
# AC2: active run + git.directPush lifts default-branch pushes only, interactive only
cfg '{"git":{"directPush":true}}'
for c in "git push origin HEAD:main" "git push origin main" "git push -u origin main" "git push --follow-tags origin main" \
         "git push --dry-run origin main" "git push -o ci.skip origin main" "git push --no-verify origin main"; do
    assert_eq "active run + directPush: push allowed: $c" 0 "$(policy_rc -- "$c")"
    assert_eq "directPush ignored for queue headless: $c" 2 "$(policy_rc "${Q[@]}" -- "$c")"
    assert_eq "directPush ignored for headless (no queue): $c" 2 "$(policy_rc N1_HEADLESS=1 -- "$c")"
done
for c in "git push --all origin" "git push --mirror origin" "git push --mir origin" "git push origin '*'" "git push origin :" \
         "git push -f origin main" "git push --force origin main" "git push --force-with-lease origin main" "git push --force-if-includes origin main" \
         "git push --for origin main" "git push origin +main" "git push origin +HEAD:main" "git push -d origin main" "git push --delete origin main" \
         "git push origin :main" "git push -fu origin main" \
         "git -c remote.origin.mirror=true push origin main" "git -c remote.origin.push=+HEAD:main push origin main" "git -c REMOTE.origin.PUSH=x push origin main" \
         "git --config-env=remote.origin.push=V push origin main" "GIT_CONFIG_COUNT=1 git push origin main" "GIT_CONFIG_PARAMETERS=x git push origin main" \
         "env GIT_CONFIG_KEY_0=remote.o.push git push origin main" "git push --prune origin main" "git push --pr origin main"; do
    assert_eq "active run + directPush: destructive push still denied: $c" 2 "$(policy_rc -- "$c")"
done
# Codex High: bare push follows repo remote.*.push|mirror config; explicit refspecs ignore it
git -C "$T" init -q -b main 2>/dev/null; git -C "$T" symbolic-ref HEAD refs/heads/main
assert_eq "directPush: bare push, no push config: allowed" 0 "$(policy_rc -- "git push origin")"
git -C "$T" config remote.origin.mirror true
assert_eq "directPush: bare push, remote.origin.mirror: denied" 2 "$(policy_rc -- "git push origin")"
assert_eq "directPush: explicit refspec ignores mirror config: allowed" 0 "$(policy_rc -- "git push origin main")"
git -C "$T" config --unset remote.origin.mirror
git -C "$T" config remote.origin.push '+HEAD:main'
assert_eq "directPush: bare push, remote.origin.push: denied" 2 "$(policy_rc -- "git push origin")"
assert_eq "directPush: explicit refspec ignores push config: allowed" 0 "$(policy_rc -- "git push origin main")"
rm -rf "$T/.git"
for c in "gh pr merge 12" "gh api -X PUT repos/o/r/pulls/12/merge" "gh api -X PATCH repos/o/r/git/refs/heads/main -f sha=x" \
         "git push origin main && gh pr merge 12" "gh pr merge 12; git push origin main"; do
    assert_eq "active run + directPush: merge still denied: $c" 2 "$(policy_rc -- "$c")"
done
ar_off
assert_eq "directPush, no active run: queue headless still denied" 2 "$(policy_rc "${Q[@]}" -- "git push origin HEAD:main")"
ar_on
cfg '{"git":{"directPush":"true"}}'
assert_eq "string directPush: active run push denied" 2 "$(policy_rc -- "git push origin HEAD:main")"
# AC4: denial names the ! escape and asks for a separate command
cfg '{}'
MP=$(jq -cn --arg cwd "$T" '{session_id:"s",cwd:$cwd,tool_name:"Bash",tool_input:{command:"git push origin HEAD:main"}}')
printf '%s' "$MP" | env -u N1_QUEUE_RUN_ID -u N1_HEADLESS bash "$POLICY" >/dev/null 2>"$T/merge-err" || true
assert_eq "deny message names the ! escape" yes "$(grep -qF 'prefixed with !' "$T/merge-err" && echo yes || echo no)"
assert_eq "deny message asks for its own command" yes "$(grep -qF 'as its own command' "$T/merge-err" && echo yes || echo no)"
ar_off
rm -f "$N1_HOME/config.json" "$T/merge-err"

# --- telemetry hooks accept the Claude Code persona prefix -----------------
MEM3="$N1_HOME/memory/T-20/telemetry"; mkdir -p "$MEM3"
mkdir -p "$MEM3/locks"
echo '{"run_id":"n1-run-claude","n1_version":"3.0.0","host":"claude-code","session_id":"s-claude-1"}' > "$MEM3/locks/n1-run-claude.json"
bash "$REPO_ROOT/hooks/telemetry-agent-start.sh" < "$FX/claude/subagent-start.json"
assert_eq "claude agent start recorded" "n1:developer" "$(jq -r .agent_type "$MEM3/raw/agents/n1-run-claude.jsonl")"

# --- session-start: host.json, routing block ------------------------------
export N1_HOST_FILE="$T/host.json"
rm -f "$N1_HOST_FILE"; rm -f "$N1_HOME/config.json"
OUT=$(CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" < "$FX/claude/session-start.json")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
assert_eq "host.json written (claude)" "claude-code" "$(jq -r .host "$N1_HOST_FILE")"
assert_eq "host.json pluginRoot" "$REPO_ROOT" "$(jq -r .pluginRoot "$N1_HOST_FILE")"
TRAMPOLINE="source $N1_STATE_DIR/sessions/\"\${N1_SESSION_ID:-\${CLAUDE_CODE_SESSION_ID:?N1: no session id in env; restart the session}}.preamble.sh\""
assert_eq "constant trampoline written next to host.json" "$TRAMPOLINE" "$(cat "$T/preamble.sh" 2>/dev/null)"
assert_eq "per-session preamble written for the payload session id" "N1_ROOT=$REPO_ROOT
source \"\$N1_ROOT/lib/preamble.sh\"" "$(cat "$N1_STATE_DIR/sessions/s-claude-1.preamble.sh" 2>/dev/null)"
case "$CTX" in *"N1 PLUGIN ROOT: $REPO_ROOT"*) assert_eq "unconfigured branch carries plugin root" ok ok;; *) assert_eq "unconfigured branch carries plugin root" ok "$CTX";; esac
case "$CTX" in *"HOST ROUTING (authoritative for how N1 skills reach Claude Code)"*"subagent_type"*) assert_eq "claude routing block" ok ok;; *) assert_eq "claude routing block" ok "$CTX";; esac
case "$CTX" in *"A bare \`procedures/...\` or \`steps/...\`"*"never to \`<N1_ROOT>\`"*) assert_eq "skill-relative path rule" ok ok;; *) assert_eq "skill-relative path rule" ok "$CTX";; esac
# N1-300: dispatch is async; routing must not claim an inline result and must name the resume mechanism
case "$CTX" in *"returns the result inline"*) assert_eq "routing drops inline-dispatch claim (N1-300)" ok "$CTX";; *) assert_eq "routing drops inline-dispatch claim (N1-300)" ok ok;; esac
case "$CTX" in *"Dispatch is asynchronous"*"must not return or move on until that persona's final result is in hand"*"Resume subagent <id> (host message mechanism): SendMessage tool"*) assert_eq "routing: async dispatch and resume rule (N1-300)" ok ok;; *) assert_eq "routing: async dispatch and resume rule (N1-300)" ok "$CTX";; esac
# N1-359: a streaming watch maps to Monitor (lines reach the session while the queue runs) and is re-armed on its deadline
case "$CTX" in *"Stream a watch <command>"*"Monitor tool"*"start the identical command again"*) assert_eq "routing: streaming watch -> Monitor, re-armed (N1-359)" ok ok;; *) assert_eq "routing: streaming watch -> Monitor, re-armed (N1-359)" ok "$CTX";; esac
# N1-640: Monitor calls failed without description; routing names both required args
case "$CTX" in *"Monitor tool (load via ToolSearch if deferred; it requires both command and description)"*) assert_eq "routing: Monitor required args (N1-640)" ok ok;; *) assert_eq "routing: Monitor required args (N1-640)" ok "$CTX";; esac
echo '{}' > "$N1_HOME/config.json"
PROJ="$T/proj"; mkdir -p "$PROJ"
PAYLOAD=$(jq -c --arg cwd "$PROJ" '.cwd = $cwd' "$FX/claude/session-start.json")
OUT=$(echo "$PAYLOAD" | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
assert_eq "host.json written (claude, configured)" "claude-code" "$(jq -r .host "$N1_HOST_FILE")"
case "$CTX" in *"HOST ROUTING (authoritative for how N1 skills reach Claude Code)"*"subagent_type"*) assert_eq "claude routing block (configured)" ok ok;; *) assert_eq "claude routing block (configured)" ok "$CTX";; esac
case "$CTX" in *"A bare \`procedures/...\` or \`steps/...\`"*"never to \`<N1_ROOT>\`"*) assert_eq "skill-relative path rule (configured)" ok ok;; *) assert_eq "skill-relative path rule (configured)" ok "$CTX";; esac
case "$CTX" in *"that is their explicit request to commit, push the feature branch, and create the PR"*"does not authorize merge (unless the fullAuto chain applies), release, or pushing the default branch"*) assert_eq "session context pre-authorizes push/PR (N1-57)" ok ok;; *) assert_eq "session context pre-authorizes push/PR (N1-57)" ok "$CTX";; esac
# N1-841: Orca sessions get the coordinator dispatch form; other sessions pay zero tokens
CTX_ORCA=$(echo "$PAYLOAD" | ORCA_CLI_COMMAND=/nonexistent/orca CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX_ORCA" in *"COORDINATOR NOTE"*"worker-start --worktree new-top-level --repo path:<repo> --name <ID>"*"never --worktree current"*) assert_eq "coordinator dispatch note with Orca (N1-841)" ok ok;; *) assert_eq "coordinator dispatch note with Orca (N1-841)" ok "$CTX_ORCA";; esac
CTX_NO=$(echo "$PAYLOAD" | env -u ORCA_CLI_COMMAND CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX_ORCA" in *"COORDINATOR NOTE"*"worker-release --dispatch"*"unanswered ask"*"keep open"*"worker-list --run"*) assert_eq "coordinator release rule with Orca (N1-866)" ok ok;; *) assert_eq "coordinator release rule with Orca (N1-866)" ok "$CTX_ORCA";; esac
case "$CTX_NO" in *"COORDINATOR NOTE"*) assert_eq "no coordinator note without Orca (N1-841)" ok "$CTX_NO";; *) assert_eq "no coordinator note without Orca (N1-841)" ok ok;; esac
# compaction restore fires on source=compact
cat > "$N1_HOME/active-run.json" <<'AREOF'
{"ticketId":"T-30","runId":"n1-run-c","worktreePath":null,"branch":"T-30"}
AREOF
mkdir -p "$N1_HOME/memory/T-30"; printf -- '---\nstep: review\ntype: task\n---\n## Context\nctx line\n' > "$N1_HOME/memory/T-30/overview.md"
OUT=$(echo '{"session_id":"s1","cwd":"/repo","hook_event_name":"SessionStart","source":"compact"}' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX" in *"ORCHESTRATOR STATE"*"Active ticket: T-30"*"Current step: review"*) assert_eq "compaction state restore on source=compact" ok ok;; *) assert_eq "compaction state restore on source=compact" ok "$CTX";; esac
case "$CTX" in *"n1_*_val helpers, never cat config.json"*) assert_eq "compact hint points at n1_*_val helpers (N1-57)" ok ok;; *) assert_eq "compact hint points at n1_*_val helpers (N1-57)" ok "$CTX";; esac
# N1-124: subagent compaction (agent_id present) must not get orchestrator state; scope note precedes header otherwise
OUT=$(echo '{"session_id":"s1","cwd":"/repo","hook_event_name":"SessionStart","source":"compact","agent_id":"sub-1"}' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX" in *"ORCHESTRATOR STATE"*) assert_eq "no compaction restore when agent_id present (N1-124)" ok "$CTX";; *) assert_eq "no compaction restore when agent_id present (N1-124)" ok ok;; esac
OUT=$(echo '{"session_id":"s1","cwd":"/repo","hook_event_name":"SessionStart","source":"compact"}' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX" in *"orchestrator session only"*"ORCHESTRATOR STATE"*) assert_eq "scope note precedes ORCHESTRATOR STATE header (N1-124)" ok ok;; *) assert_eq "scope note precedes ORCHESTRATOR STATE header (N1-124)" ok "$CTX";; esac
OUT=$(echo '{"session_id":"s1","cwd":"/repo","hook_event_name":"SessionStart","source":"compact","agent_type":"some-agent"}' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX" in *"Active ticket: T-30"*) assert_eq "agent_type alone still restores (N1-124)" ok ok;; *) assert_eq "agent_type alone still restores (N1-124)" ok "$CTX";; esac
rm -f "$N1_HOME/active-run.json"
# compaction restore reads this session's keyed pointer, not another session's (NP-206)
echo '{"ticketId":"T-31","runId":"n1-run-o","worktreePath":null,"branch":"T-31"}' > "$N1_HOME/active-run.json"
echo '{"ticketId":"T-30","runId":"n1-run-c","worktreePath":null,"branch":"T-30"}' > "$N1_HOME/active-run.s1.json"
OUT=$(echo '{"session_id":"s1","cwd":"/repo","hook_event_name":"SessionStart","source":"compact"}' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX" in *"Active ticket: T-30"*) assert_eq "compaction restore uses session-keyed active-run" ok ok;; *) assert_eq "compaction restore uses session-keyed active-run" ok "$CTX";; esac
echo '{"ticketId":"T-30","runId":"n1-review","worktreePath":null,"branch":"T-30"}' > "$N1_HOME/active-run.s1.json"
OUT=$(echo '{"session_id":"s1","cwd":"/repo","hook_event_name":"SessionStart","source":"compact"}' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX" in *"Active ticket: T-30"*) assert_eq "session-start: n1-review marker not restored as n1-start run (N1-767)" ok "$CTX";; *) assert_eq "session-start: n1-review marker not restored as n1-start run (N1-767)" ok ok;; esac
rm -f "$N1_HOME/active-run.json" "$N1_HOME/active-run.s1.json"
# --- N1-404: ORCHESTRATOR STATE lists memory dir + files, open escalation, pending question file, live containers ---
echo '{"ticketId":"T-30","runId":"n1-run-c","worktreePath":"/wt/T-30","branch":"b-T-30"}' > "$N1_HOME/active-run.s1.json"
printf -- '---\nstep: review\ntype: task\n---\n## Context\nctx line\n## Escalations\n- review: API choice needs a human\n' > "$N1_HOME/memory/T-30/overview.md"
printf 'aaa111bbb222ccc\tpg-T-30\tlocal-testing\nddd444\tstopped-one\tlocal-testing\n' > "$N1_HOME/memory/T-30/containers.tsv"
mkdir -p "$N1_HOME/queue/q404"; echo '{}' > "$N1_HOME/queue/q404/.question-T-30.json"
DOCKBIN="$T/dockbin"; mkdir -p "$DOCKBIN"
cat > "$DOCKBIN/docker" <<'DEOF'
#!/usr/bin/env bash
[ -n "${FAKE_DOCKER_FAIL:-}" ] && exit 1
[ "${1:-} ${2:-}" = "ps -q" ] && echo aaa111bbb222ccc
exit 0
DEOF
chmod +x "$DOCKBIN/docker"
CPAY='{"session_id":"s1","cwd":"/repo","hook_event_name":"SessionStart","source":"compact"}'
OUT=$(echo "$CPAY" | PATH="$DOCKBIN:$PATH" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
case "$(grep '^- Memory dir:' <<<"$CTX")" in "- Memory dir: $N1_HOME/memory/T-30 (files: "*"containers.tsv"*"overview.md"*")") assert_eq "state: memory dir + files (N1-404)" ok ok;; *) assert_eq "state: memory dir + files (N1-404)" ok "$CTX";; esac
assert_eq "state: open escalation (N1-404)" "- Open escalation: review: API choice needs a human" "$(grep '^- Open escalation:' <<<"$CTX")"
assert_eq "state: pending question file (N1-404)" "- Pending question file: $N1_HOME/queue/q404/.question-T-30.json" "$(grep '^- Pending question file:' <<<"$CTX")"
assert_eq "state: running containers, stopped row omitted (N1-404)" "- Running containers (containers.tsv): pg-T-30 (aaa111bbb222)" "$(grep '^- Running containers' <<<"$CTX")"
OUT=$(echo "$CPAY" | PATH="$DOCKBIN:$PATH" FAKE_DOCKER_FAIL=1 CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
assert_eq "state: docker failure -> unknown, hook output kept (N1-404)" "- Running containers (containers.tsv): unknown (docker unavailable)" "$(grep '^- Running containers' <<<"$CTX")"
rm -f "$N1_HOME/memory/T-30/containers.tsv"; rm -rf "$N1_HOME/queue/q404"
printf -- '---\nstep: review\ntype: task\n---\n## Context\nctx line\n' > "$N1_HOME/memory/T-30/overview.md"
OUT=$(echo "$CPAY" | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
assert_eq "state: no escalation -> none (N1-404)" "- Open escalation: none" "$(grep '^- Open escalation:' <<<"$CTX")"
assert_eq "state: no question file -> none (N1-404)" "- Pending question file: none" "$(grep '^- Pending question file:' <<<"$CTX")"
assert_eq "state: no containers.tsv -> none (N1-404)" "- Running containers (containers.tsv): none" "$(grep '^- Running containers' <<<"$CTX")"
rm -f "$N1_HOME/active-run.s1.json"
# --- N1-440: n1-queue planning pointer re-injected after compaction ---
QPLINE="QUEUE PLANNING STATE (orchestrator only): queue id n1-auto-20261106T101530Z, step plan-resolve, mode tag, source n1-auto, dir $N1_HOME/queue/n1-auto-20261106T101530Z. Continue this n1-queue plan under this id; do not run input.md item 5 again and do not infer a selector."
echo '{"queueId":"n1-auto-20261106T101530Z","step":"plan-resolve","mode":"tag","source":"n1-auto"}' > "$N1_HOME/queue-plan.s1.json"
OUT=$(echo "$CPAY" | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
assert_eq "queue plan: compact injects id and step (N1-440)" "$QPLINE" "$(grep '^QUEUE PLANNING STATE' <<<"$CTX")"
assert_eq "queue plan: no ORCHESTRATOR STATE without active-run (N1-440)" "" "$(grep '^ORCHESTRATOR STATE' <<<"$CTX")"
echo '{"ticketId":"T-30","runId":"n1-run-c","worktreePath":"/wt/T-30","branch":"b-T-30"}' > "$N1_HOME/active-run.s1.json"
OUT=$(echo "$CPAY" | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX" in *"Active ticket: T-30"*"QUEUE PLANNING STATE"*) assert_eq "queue plan: coexists with active-run state (N1-440)" ok ok;; *) assert_eq "queue plan: coexists with active-run state (N1-440)" ok "$CTX";; esac
rm -f "$N1_HOME/active-run.s1.json"
OUT=$(echo "$CPAY" | jq -c '.agent_id = "sub-1"' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
assert_eq "queue plan: not injected for a subagent (N1-440)" "" "$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext | grep '^QUEUE PLANNING STATE')"
OUT=$(echo "$CPAY" | jq -c '.source = "resume"' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
assert_eq "queue plan: not injected outside compact (N1-440)" "" "$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext | grep '^QUEUE PLANNING STATE')"
OUT=$(echo "$CPAY" | jq -c '.session_id = "s2"' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
assert_eq "queue plan: other session's pointer not injected (N1-440)" "" "$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext | grep '^QUEUE PLANNING STATE')"
echo '{"queueId":"../x","step":"intake","mode":"tag","source":""}' > "$N1_HOME/queue-plan.s1.json"
OUT=$(echo "$CPAY" | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
assert_eq "queue plan: unsafe id dropped (N1-440)" "" "$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext | grep '^QUEUE PLANNING STATE')"
rm -f "$N1_HOME/queue-plan.s1.json"
echo '{}' > "$N1_HOME/queue-plan.old.json"; touch -d '3 days ago' "$N1_HOME/queue-plan.old.json"
echo '{}' > "$N1_HOME/queue-plan.new.json"
echo "$CPAY" | jq -c '.source = "startup"' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null
assert_eq "queue plan: startup expires pointers older than 2 days (N1-440)" "no|yes" \
    "$([ -e "$N1_HOME/queue-plan.old.json" ] && echo yes || echo no)|$([ -e "$N1_HOME/queue-plan.new.json" ] && echo yes || echo no)"
rm -f "$N1_HOME/queue-plan.new.json"
# --- N1-404: PreCompact hook prints N1 compaction instructions; silent and exit 0 otherwise ---
HJ="$REPO_ROOT/hooks/hooks.json"
assert_eq "hooks.json: PreCompact matcher manual|auto (N1-404)" "manual|auto" "$(jq -r '.hooks.PreCompact[0].matcher' "$HJ")"
assert_eq "hooks.json: PreCompact runs pre-compact.sh (N1-404)" 'bash "${CLAUDE_PLUGIN_ROOT}/hooks/pre-compact.sh"' "$(jq -r '.hooks.PreCompact[0].hooks[0].command' "$HJ")"
assert_eq "hooks.json: PreCompact is synchronous (N1-404)" "false" "$(jq '[.hooks.PreCompact[].hooks[] | .async // false] | any' "$HJ")"
PC="$REPO_ROOT/hooks/pre-compact.sh"
PCP=$(jq -cn --arg cwd "$PROJ" '{session_id:"s1",cwd:$cwd,hook_event_name:"PreCompact",trigger:"manual",custom_instructions:null}')
rm -f "$N1_HOME/config.json"
OUT=$(echo "$PCP" | bash "$PC") && RC=0 || RC=$?
assert_eq "pre-compact: no N1 config -> no output (N1-404)" "" "$OUT"
assert_eq "pre-compact: no N1 config -> rc 0 (N1-404)" "0" "$RC"
echo '{}' > "$N1_HOME/config.json"
OUT=$(echo "$PCP" | bash "$PC") && RC=0 || RC=$?
assert_eq "pre-compact: configured -> rc 0 (N1-404)" "0" "$RC"
case "$OUT" in *"preserve verbatim the N1 ticket ID, branch, worktree path and current N1 pipeline step"*"$N1_HOME/memory/<ticket ID>/"*"Docker containers and background processes"*) assert_eq "pre-compact: generic instructions (N1-404)" ok ok;; *) assert_eq "pre-compact: generic instructions (N1-404)" ok "$OUT";; esac
assert_eq "pre-compact: no active run -> no concrete line (N1-404)" "" "$(grep '^Active N1 run:' <<<"$OUT")"
echo '{"ticketId":"T-30","runId":"n1-run-c","worktreePath":"/wt/T-30","branch":"b-T-30"}' > "$N1_HOME/active-run.s1.json"
OUT=$(echo "$PCP" | bash "$PC")
assert_eq "pre-compact: active run -> concrete values (N1-404)" "Active N1 run: ticket=T-30 branch=b-T-30 worktree=/wt/T-30 step=review memory=$N1_HOME/memory/T-30" "$(grep '^Active N1 run:' <<<"$OUT")"
OUT=$(echo "$PCP" | jq -c '.agent_id = "sub-1"' | bash "$PC") && RC=0 || RC=$?
assert_eq "pre-compact: subagent payload -> no output (N1-404)" "0|" "$RC|$OUT"
rm -f "$N1_HOME/active-run.s1.json"
echo '{"ticketId":"T-31","runId":"n1-run-o","worktreePath":"/wt/T-31","branch":"b-T-31"}' > "$N1_HOME/active-run.json"
OUT=$(echo "$PCP" | bash "$PC")
assert_eq "pre-compact: unkeyed pointer -> no concrete line (N1-404)" "" "$(grep '^Active N1 run:' <<<"$OUT")"
rm -f "$N1_HOME/active-run.json"
echo '{"ticketId":"T-30","runId":"n1-finish"}' > "$N1_HOME/active-run.s1.json"
OUT=$(echo "$PCP" | bash "$PC")
assert_eq "pre-compact: n1-finish marker -> no concrete line (N1-404)" "" "$(grep '^Active N1 run:' <<<"$OUT")"
echo '{"ticketId":"T-30","runId":"n1-review"}' > "$N1_HOME/active-run.s1.json"
OUT=$(echo "$PCP" | bash "$PC")
assert_eq "pre-compact: n1-review marker -> no concrete line (N1-767)" "" "$(grep '^Active N1 run:' <<<"$OUT")"
echo '{"ticketId":"../x","runId":"n1-run-c"}' > "$N1_HOME/active-run.s1.json"
OUT=$(echo "$PCP" | bash "$PC")
assert_eq "pre-compact: unsafe ticket id -> no concrete line (N1-404)" "" "$(grep '^Active N1 run:' <<<"$OUT")"
rm -f "$N1_HOME/active-run.s1.json"
echo '{"queueId":"list-1a2b3c4d-20261106T101530Z","step":"preview","mode":"list","source":"N1-1 N1-2"}' > "$N1_HOME/queue-plan.s1.json"
OUT=$(echo "$PCP" | bash "$PC")
assert_eq "pre-compact: queue planning preserve line (N1-440)" "N1 queue planning: preserve verbatim queue id list-1a2b3c4d-20261106T101530Z and step preview." "$(grep '^N1 queue planning:' <<<"$OUT")"
OUT=$(echo "$PCP" | jq -c '.session_id = "s2"' | bash "$PC")
assert_eq "pre-compact: other session -> no queue planning line (N1-440)" "" "$(grep '^N1 queue planning:' <<<"$OUT")"
OUT=$(echo "$PCP" | jq -c '.agent_id = "sub-1"' | bash "$PC")
assert_eq "pre-compact: subagent -> no queue planning line (N1-440)" "" "$OUT"
rm -f "$N1_HOME/queue-plan.s1.json"
OUT=$(echo 'not json{' | bash "$PC") && RC=0 || RC=$?
assert_eq "pre-compact: garbage stdin -> rc 0, no output (N1-404)" "0|" "$RC|$OUT"

# --- N1-849: bare n1-refine batch loop state line while run.txt exists ---
OUT_NO=$(echo "$PCP" | bash "$PC")
assert_eq "pre-compact: no run.txt -> no refine batch line (N1-849)" "" "$(grep '^N1 refine batches:' <<<"$OUT_NO")"
mkdir -p "$N1_HOME/refine/pick"; printf 'batch 1\nattempted T-50\n' > "$N1_HOME/refine/pick/run.txt"
OUT=$(echo "$PCP" | bash "$PC") && RC=0 || RC=$?
assert_eq "pre-compact: run.txt -> refine batch line (N1-849)" "0|N1 refine batches: preserve verbatim the batch number, attempted keys, current batch keys and the path $N1_HOME/refine/pick/run.txt." "$RC|$(grep '^N1 refine batches:' <<<"$OUT")"
assert_eq "pre-compact: run.txt adds only that line (N1-849)" "$OUT_NO" "$(grep -v '^N1 refine batches:' <<<"$OUT")"
OUT=$(echo "$PCP" | jq -c '.agent_id = "sub-1"' | bash "$PC")
assert_eq "pre-compact: subagent -> no refine batch line (N1-849)" "" "$OUT"
rm -rf "$N1_HOME/refine/pick"

# --- N1-557: n1-refine keeps no draft pointer; a leftover one is ignored ---
echo '{"ticketId":"T-40"}' > "$N1_HOME/refine-draft.s1.json"
mkdir -p "$N1_HOME/memory/T-40/refine/s1"; : > "$N1_HOME/memory/T-40/refine/s1/block.md"
OUT=$(echo "$PCP" | bash "$PC") && RC=0 || RC=$?
assert_eq "pre-compact: leftover refine pointer -> no refine line (N1-557)" "0|" "$RC|$(grep '^N1 refine:' <<<"$OUT")"
rm -rf "$N1_HOME/refine-draft.s1.json" "$N1_HOME/memory/T-40"
assert_eq "config.sh: n1_refine_draft_state removed (N1-557)" "no" \
    "$( ( source "$REPO_ROOT/lib/config.sh"; declare -F n1_refine_draft_state >/dev/null && echo yes || echo no ) )"

# --- session-start: prMode "skip" is a valid value and is not migrated (NP-202) ---
echo '{"git":{"prMode":"skip"}}' > "$N1_HOME/config.json"
echo '{"session_id":"s-prmode","source":"startup"}' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
assert_eq "session-start keeps prMode skip" "skip" "$(jq -r .git.prMode "$N1_HOME/config.json")"
unset N1_HOST_FILE

# --- session-start: plugin-root preamble shim generation (NP-192) ------------
RL="$T/rootlink"; mkdir -p "$RL"
SP="$N1_STATE_DIR/sessions/s-root.preamble.sh"
echo '{"session_id":"s-root","source":"startup"}' | N1_HOST_FILE="$RL/host.json" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
assert_eq "shim written for first root" "N1_ROOT=$REPO_ROOT" "$(head -1 "$SP" 2>/dev/null)"
TRAMP1=$(cat "$RL/preamble.sh")
OTHER_ROOT="$T/otherroot"; mkdir -p "$OTHER_ROOT/lib"
echo '{"session_id":"s-root","source":"startup"}' | N1_HOST_FILE="$RL/host.json" CLAUDE_PLUGIN_ROOT="$OTHER_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
assert_eq "shim rewritten for a different plugin root" "N1_ROOT=$OTHER_ROOT" "$(head -1 "$SP" 2>/dev/null)"
assert_eq "trampoline byte-identical across roots" "$TRAMP1" "$(cat "$RL/preamble.sh")"
assert_eq "no shim tmp files left behind" "" "$(ls "$RL"/*.tmp "$N1_STATE_DIR/sessions"/*.tmp 2>/dev/null)"
RO="$T/rodir"; mkdir -p "$RO"; chmod 555 "$RO"
RC=0; echo '{"session_id":"s-root","source":"startup"}' | N1_HOST_FILE="$RO/host.json" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || RC=$?
chmod 755 "$RO"
assert_eq "hook exits 0 when shim dir is unwritable" "0" "$RC"
CYGDIR="$T/cygbin"; mkdir -p "$CYGDIR"
cat > "$CYGDIR/cygpath" <<'CYGEOF'
#!/usr/bin/env bash
[ "$1" = "-u" ] && echo "/c/fake/root"
CYGEOF
chmod +x "$CYGDIR/cygpath"
echo '{"session_id":"s-root","source":"startup"}' | PATH="$CYGDIR:$PATH" N1_HOST_FILE="$RL/host.json" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
assert_eq "shim uses cygpath-converted POSIX root when cygpath is present" "N1_ROOT=/c/fake/root" "$(head -1 "$SP" 2>/dev/null)"

# --- session-start: shim round-trip for a plugin root with special characters (NP-192/CR-1,TQ-1) ---
SPECIAL_ROOT="$T/it's a \$root dir"; mkdir -p "$SPECIAL_ROOT/lib"
printf '#!/usr/bin/env bash\n# minimal stub — no-op, real N1_ROOT resolution already done by the shim\n' > "$SPECIAL_ROOT/lib/preamble.sh"
SPECIAL_HOST_DIR="$T/specialhost"; mkdir -p "$SPECIAL_HOST_DIR"
echo '{"session_id":"s-special","source":"startup"}' | N1_HOST_FILE="$SPECIAL_HOST_DIR/host.json" CLAUDE_PLUGIN_ROOT="$SPECIAL_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
RESOLVED=$(CLAUDE_CODE_SESSION_ID=s-special bash -c "source \"$SPECIAL_HOST_DIR/preamble.sh\"; printf '%s' \"\$N1_ROOT\"" 2>/dev/null)
assert_eq "shim resolves special-character root exactly" "$SPECIAL_ROOT" "$RESOLVED"

# cygpath exits 0 with empty output must leave the shim containing the original root (CR-1)
EMPTYCYG="$T/emptycygbin"; mkdir -p "$EMPTYCYG"
cat > "$EMPTYCYG/cygpath" <<'CYGEOF2'
#!/usr/bin/env bash
exit 0
CYGEOF2
chmod +x "$EMPTYCYG/cygpath"
echo '{"session_id":"s-root","source":"startup"}' | PATH="$EMPTYCYG:$PATH" N1_HOST_FILE="$RL/host.json" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
assert_eq "shim falls back to original root when cygpath outputs nothing" "N1_ROOT=$REPO_ROOT" "$(head -1 "$SP" 2>/dev/null)"

# --- session-start: concurrent sessions keep their own root and host (NP-204) ---
# A (root R1) starts, B (root R2) starts, A compacts: each still resolves its own.
CS="$T/concurrent"; mkdir -p "$CS"; R2="$T/root2"; mkdir -p "$R2/lib"
printf 'N1_R2_MARK=1\n' > "$R2/lib/preamble.sh"
resolve() { # <env assignments...> — source the trampoline like a snippet would
    env "$@" bash -c "source \"$CS/preamble.sh\" && printf '%s' \"\$N1_ROOT\"" 2>/dev/null
}
echo '{"session_id":"s-a","source":"startup"}' | N1_HOST_FILE="$CS/host.json" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
echo '{"session_id":"s-b","source":"startup"}' | N1_HOST_FILE="$CS/host.json" CLAUDE_PLUGIN_ROOT="$R2" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
assert_eq "session A resolves its own root after B started" "$REPO_ROOT" "$(resolve CLAUDE_CODE_SESSION_ID=s-a)"
assert_eq "session B resolves its own root" "$R2" "$(resolve CLAUDE_CODE_SESSION_ID=s-b)"
echo '{"session_id":"s-a","source":"compact"}' | N1_HOST_FILE="$CS/host.json" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
assert_eq "session B unaffected by A's compact" "$R2" "$(resolve CLAUDE_CODE_SESSION_ID=s-b)"
assert_eq "explicit N1_SESSION_ID wins over the harness id" "$R2" "$(resolve N1_SESSION_ID=s-b CLAUDE_CODE_SESSION_ID=s-a)"
assert_eq "session B host recorded per session" "claude-code" "$(jq -r .host "$N1_STATE_DIR/sessions/s-b.json")"
assert_eq "session A host recorded per session" "claude-code" "$(jq -r .host "$N1_STATE_DIR/sessions/s-a.json")"
RC=0; ERR=$(bash -c "source \"$CS/preamble.sh\"" 2>&1) || RC=$?
assert_eq "no session id in env fails loudly" "127" "$RC"
case "$ERR" in *"N1: no session id"*) assert_eq "no-session-id message" ok ok;; *) assert_eq "no-session-id message" ok "$ERR";; esac
RC=0; bash -c "CLAUDE_CODE_SESSION_ID=s-nope source \"$CS/preamble.sh\"" 2>/dev/null || RC=$?
assert_eq "unknown session id fails instead of using another root" "1" "$RC"
# stale session files are pruned after 7 days; fresh ones survive
touch -d '10 days ago' "$N1_STATE_DIR/sessions/s-old.json" "$N1_STATE_DIR/sessions/s-old.preamble.sh"
echo '{"session_id":"s-a","source":"resume"}' | N1_HOST_FILE="$CS/host.json" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
assert_eq "stale session files pruned" "" "$(ls "$N1_STATE_DIR/sessions"/s-old.* 2>/dev/null)"
assert_eq "fresh session files kept" "2" "$(ls "$N1_STATE_DIR/sessions"/s-b.* 2>/dev/null | wc -l | tr -d ' ')"

# --- session-start: TRACKER ROUTING is jc-mcp only (N1-754) ----
export N1_HOST_FILE="$T/host2.json"
cat > "$N1_HOME/config.json" <<'EOF'
{"tracker":{"mcp":"maphnet-jc-mcp","projectKey":"N1","prefix":"N1","statuses":{"done":"Done"}}}
EOF
OUT=$(CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" < "$FX/claude/session-start.json")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX" in *"TRACKER ROUTING"*"- MCP server: maphnet-jc-mcp"*) assert_eq "tracker routing: jc-mcp server line (N1-754)" ok ok;; *) assert_eq "tracker routing: jc-mcp server line (N1-754)" ok "$CTX";; esac
case "$CTX" in *"MUST use prefix: mcp__maphnet-jc-mcp__"*) assert_eq "tracker routing: server prefix (N1-754)" ok ok;; *) assert_eq "tracker routing: server prefix (N1-754)" ok "$CTX";; esac
case "$CTX" in *"- Tools: jcm_addComment, jcm_addIssueLink, "*"jcm_updateArticle"*) assert_eq "tracker routing: fixed jcm tool list (N1-754)" ok ok;; *) assert_eq "tracker routing: fixed jcm tool list (N1-754)" ok "$CTX";; esac
case "$CTX" in *"- Tools: jcm_addComment, jcm_addIssueLink, jcm_createArticle, jcm_createIssue, jcm_createVersion, jcm_editIssue, jcm_getArticle, jcm_getCurrentUser, jcm_getIssue, jcm_getIssueChangelog, jcm_getIssueLinks, jcm_getIssues, jcm_getTransitions, jcm_listVersions, jcm_lookupUser, jcm_releaseVersion, jcm_searchIssues, jcm_transitionIssue, jcm_updateArticle"*) assert_eq "tracker routing: exact jcm tool list (N1-758)" ok ok;; *) assert_eq "tracker routing: exact jcm tool list (N1-758)" ok "$CTX";; esac
case "$CTX" in *"- Type:"*|*"- Operations:"*|*"Version MCP server:"*) assert_eq "tracker routing: no Type/Operations/Version lines (N1-754)" ok "$CTX";; *) assert_eq "tracker routing: no Type/Operations/Version lines (N1-754)" ok ok;; esac
case "$CTX" in *"NEVER use any other MCP server for tracker operations, even if"*) assert_eq "tracker routing: single-server NEVER directive" ok ok;; *) assert_eq "tracker routing: single-server NEVER directive" ok "$CTX";; esac
case "$CTX" in *"load each schema with ToolSearch select:<tool> before its first call; never guess argument names"*) assert_eq "tracker routing: load schema first (N1-640)" ok ok;; *) assert_eq "tracker routing: load schema first (N1-640)" ok "$CTX";; esac
case "$CTX" in *"jc-mcp arguments: getIssue and getTransitions take issueKey; addComment takes issueKey and body; editIssue takes issueKey plus fields or update (assignee goes in fields.assignee); never pass issueIdOrKey"*) assert_eq "tracker routing: jc-mcp argument names (N1-640)" ok ok;; *) assert_eq "tracker routing: jc-mcp argument names (N1-640)" ok "$CTX";; esac
case "$CTX" in *cloudId*) assert_eq "tracker routing: no cloudId text (N1-754 D6)" ok "$CTX";; *) assert_eq "tracker routing: no cloudId text (N1-754 D6)" ok ok;; esac
case "$CTX" in *"/n1:n1-init"*) assert_eq "jc-mcp config: no n1-init message" ok "$CTX";; *) assert_eq "jc-mcp config: no n1-init message" ok ok;; esac
# stale keys are ignored: type/operations/versionMcp do not change the block
cat > "$N1_HOME/config.json" <<'EOF'
{"tracker":{"type":"youtrack","mcp":"jc-mcp","versionMcp":"other-jc-mcp","operations":{"readTicket":"get_issue"}}}
EOF
OUT=$(CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" < "$FX/claude/session-start.json")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX" in *"other-jc-mcp"*|*"get_issue"*) assert_eq "tracker routing: stale keys ignored (N1-754)" ok "$CTX";; *) assert_eq "tracker routing: stale keys ignored (N1-754)" ok ok;; esac
# any configured server name routes as jc-mcp (setup detects by __jcm_ tools, not name; N1-754)
cat > "$N1_HOME/config.json" <<'EOF'
{"tracker":{"mcp":"jira-tools"}}
EOF
OUT=$(CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" < "$FX/claude/session-start.json")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX" in *"MUST use prefix: mcp__jira-tools__"*) assert_eq "tracker routing: any server name (N1-754)" ok ok;; *) assert_eq "tracker routing: any server name (N1-754)" ok "$CTX";; esac
# no tracker: neither block nor message
echo '{"tracker":{"mcp":null}}' > "$N1_HOME/config.json"
OUT=$(CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" < "$FX/claude/session-start.json")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX" in *"TRACKER ROUTING"*|*"/n1:n1-init to configure"*) assert_eq "no tracker: nothing printed (N1-754)" ok "$CTX";; *) assert_eq "no tracker: nothing printed (N1-754)" ok ok;; esac
# KB line no longer reads tracker.cloudId (D6)
echo '{"tracker":{"mcp":"jc-mcp","cloudId":"c-1"},"kb":{"enabled":true,"spaceId":"42","spaceKey":"ENG"}}' > "$N1_HOME/config.json"
OUT=$(CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" < "$FX/claude/session-start.json")
CTX=$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext)
case "$CTX" in *"Space: ENG (spaceId: 42)"*) assert_eq "kb line without cloudId (N1-754)" ok ok;; *) assert_eq "kb line without cloudId (N1-754)" ok "$CTX";; esac
export N1_HOST_FILE="$T/host.json"

# --- session-start: resume recovers a dead session's idle run as abandoned (N1-486) ---
AB_TELEM="$N1_HOME/memory/T-ABANDON/telemetry"
mkdir -p "$AB_TELEM/locks" "$AB_TELEM/raw/steps" "$AB_TELEM/runs"
echo '{"run_id":"n1-run-abhook","n1_version":"3.14.1","host":"claude-code","session_id":"s-gone"}' > "$AB_TELEM/locks/n1-run-abhook.json"
echo '{"layer":"envelope","run_id":"n1-run-abhook","started_at":"2026-01-01T00:00:00Z"}' > "$AB_TELEM/raw/steps/n1-run-abhook.jsonl"
echo '{"layer":"step","step":"analysis","step_number":1,"started_at":"2026-01-01T00:00:00Z"}' >> "$AB_TELEM/raw/steps/n1-run-abhook.jsonl"
echo '{"layer":"step","step":"analysis","step_number":1,"completed_at":"2026-01-01T00:00:10Z","outcome":"pass"}' >> "$AB_TELEM/raw/steps/n1-run-abhook.jsonl"
AB_DEAD=99999; while kill -0 "$AB_DEAD" 2>/dev/null; do AB_DEAD=$((AB_DEAD-1)); done
echo "{\"ticketId\":\"T-ABANDON\",\"runId\":\"n1-run-abhook\",\"pid\":$AB_DEAD}" > "$N1_HOME/active-run.s-gone.json"
touch -d '2 days ago' "$AB_TELEM/locks/n1-run-abhook.json" "$AB_TELEM/raw/steps/n1-run-abhook.jsonl"
echo '{"session_id":"s-new","source":"resume"}' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" >/dev/null 2>&1 || true
assert_eq "resume start: dead idle run closed as abandoned" "abandoned" \
    "$(grep '"envelope_close"' "$AB_TELEM/raw/steps/n1-run-abhook.jsonl" 2>/dev/null | tail -1 | jq -r .final_outcome 2>/dev/null)"
assert_eq "resume start: merged run file written" "true" \
    "$([ -s "$AB_TELEM/runs/n1-run-abhook.jsonl" ] && echo true || echo false)"
assert_eq "resume start: run lock removed" "false" \
    "$([ -f "$AB_TELEM/locks/n1-run-abhook.json" ] && echo true || echo false)"

# held per-run guard: a concurrent abandoner owns the close, so no second envelope_close is appended (N1-486)
G_TELEM="$N1_HOME/memory/T-GUARD/telemetry"; mkdir -p "$G_TELEM/raw/steps/n1-run-guard.abandon.d"
(source "$REPO_ROOT/lib/telemetry.sh"; n1_abandon_run "$G_TELEM" n1-run-guard T-GUARD 1.0.0) >/dev/null 2>&1 || true
assert_eq "abandon: held guard skips duplicate close" "false" \
    "$([ -s "$G_TELEM/raw/steps/n1-run-guard.jsonl" ] && echo true || echo false)"

# N1-321: the session-stop blocks only touch their own T-STOP* tickets, so they run in the background against a private
# N1_HOME/N1_STATE_DIR, overlapping the session-start blocks below; output is replayed in place after the wait.
mkdir -p "$T/stop/home"; cp "$N1_HOME/config.json" "$T/stop/home/config.json"
( N1_HOME="$T/stop/home"; N1_STATE_DIR="$T/stop/state"
# --- session-stop: active matching pointer retains the selected run ----------
STOP_TICK="T-STOP"
STOP_MEM="$N1_HOME/memory/$STOP_TICK"
STOP_TELEM="$STOP_MEM/telemetry"
mkdir -p "$STOP_TELEM/raw/steps" "$STOP_TELEM/runs"
mkdir -p "$STOP_TELEM/locks"
echo '{"run_id":"run-stop-test","n1_version":"3.14.1","host":"claude-code","session_id":"s-stop"}' > "$STOP_TELEM/locks/run-stop-test.json"
echo '{"run_id":"run-stop-test","n1_version":"3.14.1","host":"claude-code","session_id":"s-stop"}' > "$STOP_TELEM/telemetry.lock"
printf -- '---\ntype: task\ntier: standard\nstep: done\n---\n' > "$STOP_MEM/overview.md"
echo '{"ticketId":"T-STOP","runId":"run-stop-test"}' > "$N1_HOME/active-run.s-stop.json"
echo '{"session_id":"s-stop","transcript_path":"/tmp/stop.jsonl"}' | N1_HOME="$N1_HOME" N1_STATE_DIR="$N1_STATE_DIR" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-stop.sh" 2>/dev/null || true
assert_eq "active pointer: no envelope_close written" "0" \
    "$(grep -c '"envelope_close"' "$STOP_TELEM/raw/steps/run-stop-test.jsonl" 2>/dev/null)"
assert_eq "active pointer: transcript recorded" "/tmp/stop.jsonl" \
    "$(tail -1 "$STOP_TELEM/raw/steps/run-stop-test.jsonl" | jq -r .session_transcript_path 2>/dev/null)"
assert_eq "active pointer: compatibility lock survives" "true" \
    "$([ -f "$STOP_TELEM/telemetry.lock" ] && echo true || echo false)"
assert_eq "active pointer: run lock survives" "true" \
    "$([ -f "$STOP_TELEM/locks/run-stop-test.json" ] && echo true || echo false)"

# Repeated Stops keep their transcript records and the selected run remains available to decisions.
echo '{"session_id":"s-stop","transcript_path":"/tmp/stop-later.jsonl"}' | N1_HOME="$N1_HOME" N1_STATE_DIR="$N1_STATE_DIR" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-stop.sh" 2>/dev/null || true
assert_eq "active pointer: repeated Stop records both transcripts" "2" \
    "$(grep -c '"layer":"session"' "$STOP_TELEM/raw/steps/run-stop-test.jsonl" 2>/dev/null)"
N1_HOME="$N1_HOME" N1_SESSION_ID=s-stop ID="$STOP_TICK" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" \
    bash -c 'source "$1/lib/config.sh"; source "$1/lib/telemetry.sh"; n1_record_decision late-review true' bash "$REPO_ROOT"
assert_eq "active pointer: later decision uses retained run" "late-review" \
    "$(tail -1 "$STOP_TELEM/raw/steps/run-stop-test.jsonl" | jq -r .id 2>/dev/null)"

# Pointer-owned paused, escalated, and failed states also survive Stop; overview is not terminal state.
for STOP_STATE in paused escalated failed; do
    STATE_TICK="T-STOP-${STOP_STATE}"
    STATE_TELEM="$N1_HOME/memory/$STATE_TICK/telemetry"
    mkdir -p "$STATE_TELEM/raw/steps" "$STATE_TELEM/runs" "$STATE_TELEM/locks"
    echo "{\"run_id\":\"run-stop-${STOP_STATE}\",\"n1_version\":\"3.14.1\",\"host\":\"claude-code\",\"session_id\":\"s-stop-${STOP_STATE}\"}" > "$STATE_TELEM/locks/run-stop-${STOP_STATE}.json"
    echo "{\"run_id\":\"run-stop-${STOP_STATE}\",\"n1_version\":\"3.14.1\",\"host\":\"claude-code\",\"session_id\":\"s-stop-${STOP_STATE}\"}" > "$STATE_TELEM/telemetry.lock"
    printf -- '---\nstep: %s\n---\n' "$STOP_STATE" > "$N1_HOME/memory/$STATE_TICK/overview.md"
    echo "{\"ticketId\":\"$STATE_TICK\",\"runId\":\"run-stop-${STOP_STATE}\"}" > "$N1_HOME/active-run.s-stop-${STOP_STATE}.json"
    echo "{\"session_id\":\"s-stop-${STOP_STATE}\"}" | N1_HOME="$N1_HOME" N1_STATE_DIR="$N1_STATE_DIR" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-stop.sh" 2>/dev/null || true
    assert_eq "active pointer: $STOP_STATE state retains lock" "true" \
        "$([ -f "$STATE_TELEM/telemetry.lock" ] && echo true || echo false)"
done

# A mismatched pointer and a foreign session's pointer cannot retain this selected lock.
MISMATCH_TICK="T-STOP-MISMATCH"
MISMATCH_MEM="$N1_HOME/memory/$MISMATCH_TICK"
MISMATCH_TELEM="$MISMATCH_MEM/telemetry"
mkdir -p "$MISMATCH_TELEM/raw/steps" "$MISMATCH_TELEM/runs" "$MISMATCH_TELEM/locks"
echo '{"run_id":"run-stop-mismatch","n1_version":"3.14.1","host":"claude-code","session_id":"s-stop-mismatch"}' > "$MISMATCH_TELEM/locks/run-stop-mismatch.json"
echo '{"run_id":"run-stop-mismatch","n1_version":"3.14.1","host":"claude-code","session_id":"s-stop-mismatch"}' > "$MISMATCH_TELEM/telemetry.lock"
echo '{"ticketId":"T-STOP-MISMATCH","runId":"other-run"}' > "$N1_HOME/active-run.s-stop-mismatch.json"
echo '{"ticketId":"T-STOP-MISMATCH","runId":"run-stop-mismatch"}' > "$N1_HOME/active-run.s-foreign.json"
echo '{"session_id":"s-stop-mismatch"}' | N1_HOME="$N1_HOME" N1_STATE_DIR="$N1_STATE_DIR" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-stop.sh" 2>/dev/null || true
assert_eq "mismatched pointer: abandoned close written" "abandoned" \
    "$(grep '"envelope_close"' "$MISMATCH_TELEM/raw/steps/run-stop-mismatch.jsonl" | tail -1 | jq -r .final_outcome 2>/dev/null)"
assert_eq "mismatched pointer: locks removed" "false" \
    "$([ -f "$MISMATCH_TELEM/telemetry.lock" ] && echo true || echo false)"

# A terminal envelope wins over a residual matching pointer and is never duplicated.
TERM_TICK="T-STOP-TERMINAL"
TERM_MEM="$N1_HOME/memory/$TERM_TICK"
TERM_TELEM="$TERM_MEM/telemetry"
mkdir -p "$TERM_TELEM/raw/steps" "$TERM_TELEM/runs" "$TERM_TELEM/locks"
echo '{"run_id":"run-stop-terminal","n1_version":"3.14.1","host":"claude-code","session_id":"s-stop-terminal"}' > "$TERM_TELEM/locks/run-stop-terminal.json"
echo '{"run_id":"run-stop-terminal","n1_version":"3.14.1","host":"claude-code","session_id":"s-stop-terminal"}' > "$TERM_TELEM/telemetry.lock"
echo '{"layer":"envelope_close","final_outcome":"success"}' > "$TERM_TELEM/raw/steps/run-stop-terminal.jsonl"
echo '{"ticketId":"T-STOP-TERMINAL","runId":"run-stop-terminal"}' > "$N1_HOME/active-run.s-stop-terminal.json"
echo '{"session_id":"s-stop-terminal"}' | N1_HOME="$N1_HOME" N1_STATE_DIR="$N1_STATE_DIR" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-stop.sh" 2>/dev/null || true
assert_eq "terminal pointer: close is not duplicated" "1" \
    "$(grep -c '"envelope_close"' "$TERM_TELEM/raw/steps/run-stop-terminal.jsonl" 2>/dev/null)"
assert_eq "terminal pointer: locks removed" "false" \
    "$([ -f "$TERM_TELEM/telemetry.lock" ] && echo true || echo false)"
assert_eq "terminal pointer: per-run lock removed" "false" \
    "$([ -f "$TERM_TELEM/locks/run-stop-terminal.json" ] && echo true || echo false)"

# N1-229: calls after the closed envelope land in orchestrator.tail when Stop re-merges, then the lock goes.
TAIL_TICK="T-STOP-TAIL"
TAIL_TELEM="$N1_HOME/memory/$TAIL_TICK/telemetry"
TAIL_TR="$TAIL_TELEM/session.jsonl"
mkdir -p "$TAIL_TELEM/raw/steps" "$TAIL_TELEM/runs" "$TAIL_TELEM/locks"
tail_msg() { echo '{"type":"assistant","timestamp":"'"$2"'","message":{"id":"'"$1"'","model":"claude-opus-5-5","usage":{"input_tokens":1,"output_tokens":1,"cache_read_input_tokens":1,"cache_creation_input_tokens":1},"content":[]}}'; }
tail_msg a 2026-01-01T00:00:30.000Z > "$TAIL_TR"
{
    echo '{"layer":"envelope","run_id":"run-stop-tail","host":"claude-code","session_id":"s-stop-tail","session_transcript_path":"'"$TAIL_TR"'","started_at":"2026-01-01T00:00:00Z"}'
    echo '{"layer":"step","step":"analysis","step_number":1,"started_at":"2026-01-01T00:00:00Z"}'
    echo '{"layer":"step","step":"analysis","step_number":1,"completed_at":"2026-01-01T00:00:10Z","outcome":"pass"}'
    echo '{"layer":"envelope_close","run_id":"run-stop-tail","completed_at":"2026-01-01T00:01:00Z","final_outcome":"pr_created"}'
} > "$TAIL_TELEM/raw/steps/run-stop-tail.jsonl"
echo '{"run_id":"run-stop-tail","n1_version":"3.14.1","host":"claude-code","session_id":"s-stop-tail"}' > "$TAIL_TELEM/locks/run-stop-tail.json"
echo '{"run_id":"run-stop-tail","n1_version":"3.14.1","host":"claude-code","session_id":"s-stop-tail"}' > "$TAIL_TELEM/telemetry.lock"
bash "$REPO_ROOT/hooks/telemetry-merge.sh" run-stop-tail "$TAIL_TELEM" >/dev/null 2>&1 || true
assert_eq "tail: close-time merge has an empty tail" "0" \
    "$(jq -r .orchestrator.tail.api_calls "$TAIL_TELEM/runs/run-stop-tail.jsonl" 2>/dev/null)"
tail_msg b 2026-01-01T00:02:00.000Z >> "$TAIL_TR"
tail_msg c 2026-01-01T00:03:00.000Z >> "$TAIL_TR"
echo '{"session_id":"s-stop-tail"}' | N1_HOME="$N1_HOME" N1_STATE_DIR="$N1_STATE_DIR" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-stop.sh" 2>/dev/null || true
assert_eq "tail: Stop re-merge records the post-close calls" "2" \
    "$(jq -r .orchestrator.tail.api_calls "$TAIL_TELEM/runs/run-stop-tail.jsonl" 2>/dev/null)"
assert_eq "tail: lock removed after the re-merge" "false" \
    "$([ -f "$TAIL_TELEM/telemetry.lock" ] && echo true || echo false)"

# session-stop: no lock -> silent exit, no crash
NO_LOCK_MEM="$N1_HOME/memory/T-NOLOCK"
mkdir -p "$NO_LOCK_MEM"
echo '{"session_id":"s-no-lock"}' | N1_HOME="$N1_HOME" N1_STATE_DIR="$N1_STATE_DIR" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-stop.sh" 2>/dev/null
assert_eq "stop hook no lock exits clean" "0" "$?"

# --- session-stop: pending background agent -> no terminal envelope_close --
PEND_TICK="T-STOP-PENDING"
PEND_MEM="$N1_HOME/memory/$PEND_TICK"
PEND_TELEM="$PEND_MEM/telemetry"
mkdir -p "$PEND_TELEM/raw/steps" "$PEND_TELEM/raw/agents" "$PEND_TELEM/runs" "$PEND_TELEM/locks"
echo '{"run_id":"run-pending-test","n1_version":"3.14.1","host":"claude-code","session_id":"s-stop-pending"}' > "$PEND_TELEM/locks/run-pending-test.json"
echo '{"run_id":"run-pending-test","n1_version":"3.14.1","host":"claude-code","session_id":"s-stop-pending"}' > "$PEND_TELEM/telemetry.lock"
printf -- '---\ntype: task\ntier: standard\nstep: implementation\n---\n' > "$PEND_MEM/overview.md"
echo '{"run_id":"run-pending-test","layer":"agent","event":"start","agent_id":"a1","agent_type":"product-analyst"}' > "$PEND_TELEM/raw/agents/run-pending-test.jsonl"
echo '{"session_id":"s-stop-pending","transcript_path":"/tmp/pending.jsonl"}' | N1_HOME="$N1_HOME" N1_STATE_DIR="$N1_STATE_DIR" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-stop.sh" 2>/dev/null || true
assert_eq "pending agent: no envelope_close written" "0" \
    "$(grep -c '"envelope_close"' "$PEND_TELEM/raw/steps/run-pending-test.jsonl" 2>/dev/null)"
assert_eq "pending agent: lock survives (not removed)" "true" \
    "$([ -f "$PEND_TELEM/telemetry.lock" ] && echo true || echo false)"

# same run, agent later completes (stop event added) -> no pointer cleanup fires normally
echo '{"run_id":"run-pending-test","layer":"agent","event":"stop","agent_id":"a1","agent_type":"product-analyst"}' >> "$PEND_TELEM/raw/agents/run-pending-test.jsonl"
echo '{"session_id":"s-stop-pending","transcript_path":"/tmp/pending.jsonl"}' | N1_HOME="$N1_HOME" N1_STATE_DIR="$N1_STATE_DIR" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-stop.sh" 2>/dev/null || true
assert_eq "agent resolved: abandoned write fires (regression)" "abandoned" \
    "$(grep '"envelope_close"' "$PEND_TELEM/raw/steps/run-pending-test.jsonl" 2>/dev/null | tail -1 | jq -r .final_outcome 2>/dev/null)"
assert_eq "agent resolved: lock removed after merge" "false" \
    "$([ -f "$PEND_TELEM/telemetry.lock" ] && echo true || echo false)"
echo "STOP_BG_DONE"
) > "$T/stop.out" 2>&1 &
STOP_BG_PID=$!

# --- session-start: queue digest line (NP-194) --------------------------------
QD="$N1_HOME/queue/hq"; mkdir -p "$QD"; NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf '{"ts":"%s","queue":"hq","run_id":"R1","event":"ticket_finished","ticket":"T-1","outcome":"pr","pr":"","session":"","duration_s":5,"reason":""}\n{"ts":"%s","queue":"hq","run_id":"R1","event":"escalated","ticket":"T-2","outcome":"","pr":"","session":"","duration_s":null,"reason":""}\n' "$NOW" "$NOW" > "$QD/events.jsonl"
OUT=$(CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" < "$FX/claude/session-start.json")
assert_eq "session-start: queue digest line" "1" \
    "$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext | grep -c '^N1 QUEUE STATUS: Queue hq: 1 PR, 1 needs you (T-2)$' || true)"
OUT=$(echo '{"session_id":"s1","cwd":"/repo","hook_event_name":"SessionStart","source":"startup","agent_id":"sub-1"}' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
assert_eq "session-start: no queue digest when agent_id present (N1-124)" "0" \
    "$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext | grep -c 'N1 QUEUE STATUS' || true)"
OUT=$(echo '{"session_id":"s1","cwd":"/repo","hook_event_name":"SessionStart","source":"compact"}' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
assert_eq "session-start: compact w/o agent_id -> queue line preceded by scope note (N1-124)" "1" \
    "$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext | grep -A1 '^(Scope: orchestrator session only' | grep -c '^N1 QUEUE STATUS' || true)"
OUT=$(CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" < "$FX/claude/session-start.json")
assert_eq "session-start: startup queue line has no scope note (N1-124)" "0" \
    "$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext | grep -c '^(Scope: orchestrator session only' || true)"
printf 'garbage\n' > "$QD/events.jsonl"
OUT=$(CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" < "$FX/claude/session-start.json")
assert_eq "session-start: corrupt events -> no digest, valid JSON" "0" \
    "$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext | grep -c 'N1 QUEUE STATUS' || true)"
rm -rf "$N1_HOME/queue"

# --- session-start: latest groom PLAN.md summary line (N1-700) ---------------
mkdir -p "$N1_HOME/groom/2026-01-01" "$N1_HOME/groom/2026-02-01" "$N1_HOME/groom/2026-03-01"
printf 'summary: 2026-01-01 | groomed 1 | closes 0 | Now: none\n' > "$N1_HOME/groom/2026-01-01/PLAN.md"
printf 'summary: 2026-02-01 | groomed 12 | closes 2 | Now: A-1, A-2\n\n# n1-groom 2026-02-01\n' > "$N1_HOME/groom/2026-02-01/PLAN.md"
OUT=$(CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" < "$FX/claude/session-start.json")
assert_eq "session-start: groom line from the latest PLAN.md" "1" \
    "$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext | grep -c '^N1 LAST GROOM: 2026-02-01 | groomed 12 | closes 2 | Now: A-1, A-2$' || true)"
OUT=$(echo '{"session_id":"s1","cwd":"/repo","hook_event_name":"SessionStart","source":"startup","agent_id":"sub-1"}' | CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh")
assert_eq "session-start: no groom line when agent_id present" "0" \
    "$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext | grep -c 'N1 LAST GROOM' || true)"
rm -f "$N1_HOME"/groom/*/PLAN.md
OUT=$(CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" < "$FX/claude/session-start.json")
assert_eq "session-start: no groom line without PLAN.md (cancelled or headless session)" "0" \
    "$(echo "$OUT" | jq -r .hookSpecificOutput.additionalContext | grep -c 'N1 LAST GROOM' || true)"
rm -rf "$N1_HOME/groom"

# --- session-start: local-testing enable offer (NP-222) ----------------------
LTP="$T/ltproj"; mkdir -p "$LTP"; touch "$LTP/compose.yaml"
# N1-321: the offer cases are independent (config is the only input), so each runs concurrently against its own
# N1_HOME copy; results are collected in order and asserted with the original labels.
has_offer_bg() {  # has_offer_bg <idx> <config json> [project dir]: starts one session-start run, answer in $T/lt-<idx>.out
  local d="$T/lt-$1"; mkdir -p "$d/home"; printf '%s\n' "$2" > "$d/home/config.json"
  ( local ctx
    ctx=$(echo "{\"session_id\":\"s-lt\",\"cwd\":\"${3:-$LTP}\",\"source\":\"startup\"}" | N1_HOME="$d/home" N1_STATE_DIR="$d/state" N1_HOST_FILE="$d/host.json" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$REPO_ROOT/hooks/session-start.sh" 2>/dev/null | jq -r .hookSpecificOutput.additionalContext) || true
    case "$ctx" in *"LOCAL TESTING OFFER"*) echo yes;; *) echo no;; esac > "$d/out" ) &
  LT_PIDS+=($!)
}
LT_PIDS=()
has_offer_bg 1 '{}'
has_offer_bg 2 '{"localTesting":{"autoLive":true}}'
has_offer_bg 3 '{"localTesting":{"enabled":false,"autoLive":true}}'
has_offer_bg 4 '{"localTesting":{"mode":"test"}}'
has_offer_bg 5 '{"localTesting":{"enabled":false,"mode":"test"}}'
mkdir -p "$T/ltproj-bare"; has_offer_bg 6 '{}' "$T/ltproj-bare"  # same project minus compose.yaml (no race with the runs above)
has_offer_bg 7 '{"localTesting":{"mode":"smoke"}}'
has_offer_bg 8 '{"localTesting":{"mode":"test","autoLive":true}}'
wait "${LT_PIDS[@]}" || true  # not a bare wait: that would also wait for the policy server
rm "$LTP/compose.yaml"
assert_eq "enable offer injected when live is off and compose exists" "yes" "$(cat "$T/lt-1/out")"
assert_eq "no enable offer when live already resolves" "no" "$(cat "$T/lt-2/out")"
assert_eq "enable offer when localTesting disabled" "yes" "$(cat "$T/lt-3/out")"
assert_eq "enable offer when mode is legacy test (N1-559 AC8)" "yes" "$(cat "$T/lt-4/out")"
assert_eq "enable offer when disabled with legacy mode test (N1-559)" "yes" "$(cat "$T/lt-5/out")"
assert_eq "no enable offer without a compose file" "no" "$(cat "$T/lt-6/out")"
assert_eq "no enable offer when mode is smoke" "no" "$(cat "$T/lt-7/out")"
assert_eq "no enable offer when legacy test + autoLive already resolve live" "no" "$(cat "$T/lt-8/out")"
assert_eq "offer Yes deletes legacy mode test (N1-559 AC8)" "1" \
    "$(grep -cF 'if .localTesting.mode == \"test\" then del(.localTesting.mode) else . end' "$REPO_ROOT/hooks/session-start.sh")"
assert_eq "offer carries the once-per-conversation rule shared with n1-start" "1" \
    "$(grep -cF 'Skip this offer if N1 already asked to enable live local testing in this conversation.' "$REPO_ROOT/hooks/session-start.sh")"
echo '{}' > "$N1_HOME/config.json"

# --- notify-question hook (N1-103) --------------------------------------------
NQ="$REPO_ROOT/hooks/notify-question.sh"
NQBIN="$T/nqbin"; NQLOG="$T/nq.log"; NQDIR="$(mkdir -p "$T/nqwt" && cd "$T/nqwt" && pwd -P)"; mkdir -p "$NQBIN"
git init -q "$NQDIR"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\ncase "$1 $2" in\n  "status --json") echo '"'"'{"ok":true,"result":{"runtime":{"state":"ready","reachable":true}}}'"'"' ;;\n  "worktree list") echo '"'"'{"ok":true,"result":{"worktrees":[{"path":"%s","isMainWorktree":false}]}}'"'"' ;;\n  *) echo '"'"'{"ok":true,"result":{}}'"'"' ;;\nesac\n' "$NQLOG" "$NQDIR" > "$NQBIN/fake-orca"; chmod +x "$NQBIN/fake-orca"
mkdir -p "$N1_HOME/memory/Q-1"
printf -- '---\nstep: analysis\n---\n' > "$N1_HOME/memory/Q-1/overview.md"
echo '{}' > "$N1_HOME/config.json"
nq() {  # nq [VAR=val ...] -> prints hook exit code; the fake Orca CLI logs every call (the card update is backgrounded)
  local rc=0; : > "$NQLOG"
  cd "$NQDIR" && jq -cn --arg c "$NQDIR" '{session_id:"s-nq",tool_name:"AskUserQuestion",cwd:$c}' | env -u N1_HEADLESS -u N1_QUEUE_RUN_ID -u N1_RUN_ID ORCA_CLI_COMMAND="$NQBIN/fake-orca" "$@" bash "$NQ" >"$T/nq.out" 2>&1 || rc=$?
  echo "$rc"
}
nq_calls() { sleep 0.3; wc -l < "$NQLOG" | tr -d ' '; }  # guard cases: give a wrongly-spawned update time to log
assert_eq "notify-question: no active run -> exit 0" "0" "$(nq)"
assert_eq "notify-question: no active run -> no Orca call" "0" "$(nq_calls)"
echo '{"ticketId":"Q-1","runId":"r1","worktreePath":null,"branch":"b"}' > "$N1_HOME/active-run.s-nq.json"
assert_eq "notify-question: active run -> exit 0" "0" "$(nq)"
for _ in $(seq 100); do grep -q -- '--unread' "$NQLOG" && break; sleep 0.02; done
assert_eq "notify-question: active run -> one --unread call" "1" "$(grep -c -- '--unread' "$NQLOG")"
assert_eq "notify-question: no stdout" "" "$(cat "$T/nq.out")"
assert_eq "notify-question: no ORCA_CLI_COMMAND -> exit 0" "0" "$(nq ORCA_CLI_COMMAND=)"
assert_eq "notify-question: no ORCA_CLI_COMMAND -> no Orca call" "0" "$(nq_calls)"
assert_eq "notify-question: N1_HEADLESS=1 -> exit 0" "0" "$(nq N1_HEADLESS=1)"
assert_eq "notify-question: N1_HEADLESS=1 -> no Orca call" "0" "$(nq_calls)"
assert_eq "notify-question: N1_QUEUE_RUN_ID -> exit 0" "0" "$(nq N1_QUEUE_RUN_ID=q1)"
assert_eq "notify-question: N1_QUEUE_RUN_ID -> no Orca call" "0" "$(nq_calls)"
echo '{}' > "$N1_HOME/config.json"
rm "$N1_HOME/active-run.s-nq.json"; echo '{"ticketId":"Q-1"}' > "$N1_HOME/active-run.json"
nq >/dev/null
assert_eq "notify-question: unkeyed pointer ignored" "0" "$(nq_calls)"
rm "$N1_HOME/active-run.json"
# N1-664: the hook mirrors the first question to memory/<ID>/question.json for the starting session's n1_run_watch.
echo '{"ticketId":"Q-1","runId":"r1","worktreePath":null,"branch":"b"}' > "$N1_HOME/active-run.s-nq.json"
NQIN=$(jq -cn --arg c "$NQDIR" '{session_id:"s-nq",tool_name:"AskUserQuestion",cwd:$c,tool_input:{questions:[{question:"Pick a DB?",header:"DB",multiSelect:false,options:[{label:"Postgres (Recommended)",description:"already used"},{label:"SQLite",description:"lighter"}]}]}}')
QJ="$N1_HOME/memory/Q-1/question.json"; rm -f "$QJ"
(cd "$NQDIR" && env -u N1_HEADLESS -u N1_QUEUE_RUN_ID -u N1_RUN_ID ORCA_CLI_COMMAND="$NQBIN/fake-orca" bash "$NQ" <<<"$NQIN" >"$T/nq.out" 2>&1); NQRC=$?
assert_eq "notify-question: question mirror -> exit 0" "0" "$NQRC"
assert_eq "notify-question: question mirror -> no stdout" "" "$(cat "$T/nq.out")"
assert_eq "notify-question: question.json shape (N1-664)" "Q-1|analysis|Pick a DB?|Postgres,SQLite|Postgres|lighter" \
  "$(jq -r '[.ticket,.step,.question,(.options|join(",")),.recommended,.alternatives.SQLite]|join("|")' "$QJ" 2>/dev/null)"
rm -f "$QJ"
(cd "$NQDIR" && env -u N1_HEADLESS N1_QUEUE_RUN_ID=q1 ORCA_CLI_COMMAND="$NQBIN/fake-orca" bash "$NQ" <<<"$NQIN" >/dev/null 2>&1)
assert_eq "notify-question: queue child writes no question.json (N1-664)" "no" "$([ -e "$QJ" ] && echo yes || echo no)"
rm -f "$N1_HOME/active-run.s-nq.json"
assert_eq "hooks.json: AskUserQuestion matcher runs notify-question.sh" "1" \
  "$(jq '[.hooks.PreToolUse[] | select(.matcher=="AskUserQuestion") | .hooks[].command | select(test("notify-question.sh"))] | length' "$REPO_ROOT/hooks/hooks.json")"

STOP_RC=0; wait "$STOP_BG_PID" || STOP_RC=$?  # the session-stop blocks (N1-321): replay their output and fold in their counts
grep -v '^STOP_BG_DONE$' "$T/stop.out" || true
PASS=$((PASS+$(grep -c "^PASS: " "$T/stop.out" || true))); FAIL=$((FAIL+$(grep -c "^FAIL: " "$T/stop.out" || true)))
if [ "$STOP_RC" -ne 0 ] || ! grep -qx 'STOP_BG_DONE' "$T/stop.out"; then echo "FAIL: session-stop background blocks did not complete (exit $STOP_RC)"; FAIL=$((FAIL+1)); fi
echo; echo "Passed: $PASS  Failed: $FAIL"; [ "$FAIL" -eq 0 ]
