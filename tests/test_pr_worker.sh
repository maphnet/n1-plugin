#!/usr/bin/env bash
# N1-435: pr-worker. Guards allow its feature-branch push and PR create; persona contract;
# pr step routing, result parse and the prompt round trip to inline n1-pr.
set -uo pipefail
cd "$(dirname "$0")/.."
REPO=$PWD
FAIL=0
ok() { echo "PASS: $1"; }
no() { echo "FAIL: $1"; FAIL=1; }
has() { if grep -qE -- "$3" "$2" 2>/dev/null; then ok "$1"; else no "$1"; fi; }
lacks() { if grep -qE -- "$3" "$2" 2>/dev/null; then no "$1"; else ok "$1"; fi; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want $2, got $3)"; fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
NH=  # N1-474: N1 home holding the s-pr run pointer; empty = no run (HOME is a temp dir, so no ~/.n1 pointer either)

# 1. Guards: a pr-worker Bash call passes the PreToolUse policy for a feature-branch push and
#    PR create, attended or headless; a default-branch push stays denied (unattended gate).
WT="$T/wt"; git init -q -b feat/x "$WT"
pol() { local rc=0; jq -cn --arg c "$1" --arg w "$WT" '{agent_type:"n1:pr-worker",tool_name:"Bash",session_id:"s-pr",cwd:$w,tool_input:{command:$c}}' \
    | env -u N1_QUEUE_RUN_ID -u N1_HEADLESS -u N1_HOME HOME="$T/home" ${N1H:+N1_HEADLESS=$N1H} ${NH:+N1_HOME=$NH} python3 hooks/enforce-agent-policy.py "${CFG:-}" "$REPO" >/dev/null 2>&1 || rc=$?; echo "$rc"; }
for N1H in "" 1; do
    eq "guard[headless=$N1H]: feature push allowed" 0 "$(pol 'source ~/.n1/preamble.sh; n1_codex_gate_check "T-1" && git push -u origin feat/x')"
    eq "guard[headless=$N1H]: force-with-lease feature push allowed" 0 "$(pol 'git push --force-with-lease -u origin feat/x')"
    eq "guard[headless=$N1H]: gh pr create allowed" 0 "$(pol 'gh pr create --title t --body-file /tmp/b --base main --draft')"
done
N1H=1
eq "guard: default-branch push still denied for pr-worker" 2 "$(pol 'git push origin HEAD:main')"
eq "guard: gh pr merge still denied for pr-worker" 2 "$(pol 'gh pr merge 7 --squash')"
eq "guard: pr-worker commit staging n1-release skill allowed" 0 "$(pol 'git add skills/n1-release/SKILL.md && git commit -m "docs: n1-release notes"')"
N1H=
# SEC-1: merging authorized (mergeOnFinish + fullAuto) must not loosen pr-worker
CFG="$T/auth.json"; echo '{"finishWork":{"mergeOnFinish":true},"autonomy":{"fullAuto":true}}' > "$CFG"
for N1H in "" 1; do
    eq "authorized[headless=$N1H]: gh pr merge denied" 2 "$(pol 'gh pr merge 7 --squash')"
    eq "authorized[headless=$N1H]: default push denied" 2 "$(pol 'git push origin HEAD:main')"
    eq "authorized[headless=$N1H]: --confirmed pin denied" 2 "$(pol 'source ~/.n1/preamble.sh; n1_review_pin set 7 --confirmed')"
    eq "authorized[headless=$N1H]: run pointer clear denied" 2 "$(pol 'n1_active_run_clear')"
    eq "authorized[headless=$N1H]: step end denied" 2 "$(pol 'n1_step_end pr 1 success')"
    eq "authorized[headless=$N1H]: branch delete denied" 2 "$(pol 'git branch -D feat/x')"
    eq "authorized[headless=$N1H]: spawn worker denied (N1-784)" 2 "$(pol 'n1_spawn_worker X-1 /h no')"
    eq "authorized[headless=$N1H]: feature push allowed" 0 "$(pol 'git push -u origin feat/x')"
    eq "authorized[headless=$N1H]: gh pr create allowed" 0 "$(pol 'gh pr create --title t --body-file /tmp/b --base main')"
    eq "authorized[headless=$N1H]: gh pr comment allowed" 0 "$(pol 'gh pr comment 7 --body-file /tmp/c')"
done
# SEC-1 class: a dispatched subagent must not inherit the main session's merge authorization. It holds inside a run
# (keyed s-pr pointer) and in every unattended session; outside a run attended, non-worker subagents are plain (N1-474)
polx() { local rc=0; jq -cn --arg a "$1" --arg t "$2" --arg c "$3" --arg w "$WT" \
    '{tool_name:$t,session_id:"s-pr",cwd:$w,tool_input:(if $t=="Bash" then {command:$c} else {subagent_type:$c} end)} + (if $a=="" then {} else {agent_type:$a} end)' \
    | env -u N1_QUEUE_RUN_ID -u N1_HEADLESS -u N1_HOME HOME="$T/home" ${N1H:+N1_HEADLESS=$N1H} ${NH:+N1_HOME=$NH} python3 hooks/enforce-agent-policy.py "${CFG:-}" "$REPO" >/dev/null 2>&1 || rc=$?; echo "$rc"; }
MRG="gh pr"" merge 7"
NH="$T/nh"; mkdir -p "$NH"; echo '{"ticketId":"N1-1"}' > "$NH/active-run.s-pr.json"
for N1H in "" 1; do
    for tool in Agent Task; do
        eq "spawn[$tool,headless=$N1H]: pr-worker -> general-purpose denied" 2 "$(polx n1:pr-worker $tool general-purpose)"
        eq "spawn[$tool,headless=$N1H]: pr-worker -> n1:developer denied" 2 "$(polx n1:pr-worker $tool n1:developer)"
        eq "spawn[$tool,headless=$N1H]: pr-worker -> n1:tech-writer allowed" 0 "$(polx n1:pr-worker $tool n1:tech-writer)"
        eq "spawn[$tool,headless=$N1H]: pr-worker -> n1:tail-worker allowed" 0 "$(polx n1:pr-worker $tool n1:tail-worker)"
        eq "spawn[$tool,headless=$N1H]: tail-worker -> general-purpose denied" 2 "$(polx n1:tail-worker $tool general-purpose)"
        eq "spawn[$tool,headless=$N1H]: tail-worker -> n1:tail-worker denied" 2 "$(polx n1:tail-worker $tool n1:tail-worker)"
        eq "spawn[$tool,headless=$N1H]: tail-worker -> n1:code-reviewer allowed" 0 "$(polx n1:tail-worker $tool n1:code-reviewer)"
        eq "spawn[$tool,headless=$N1H]: tail-worker -> n1:developer allowed" 0 "$(polx n1:tail-worker $tool n1:developer)"
        eq "spawn[$tool,headless=$N1H]: tail-worker -> n1:post-deploy-verifier allowed" 0 "$(polx n1:tail-worker $tool n1:post-deploy-verifier)"
        eq "spawn[$tool,headless=$N1H]: post-deploy-verifier -> n1:developer denied" 2 "$(polx n1:post-deploy-verifier $tool n1:developer)"
        eq "spawn[$tool,headless=$N1H]: tail-worker -> n1:tech-writer denied" 2 "$(polx n1:tail-worker $tool n1:tech-writer)"
    done
    for a in general-purpose n1:tech-writer n1:developer; do
        eq "authorized[headless=$N1H]: $a gh pr merge denied" 2 "$(polx $a Bash 'gh pr merge 7')"
        eq "authorized[headless=$N1H]: $a default push denied" 2 "$(polx $a Bash 'git push origin HEAD:main')"
    done
    eq "authorized[headless=$N1H]: tech-writer --confirmed denied" 2 "$(polx n1:tech-writer Bash 'source ~/.n1/preamble.sh; n1_review_pin set 7 --confirmed')"
    eq "authorized[headless=$N1H]: tech-writer run pointer clear denied" 2 "$(polx n1:tech-writer Bash 'n1_active_run_clear')"
    eq "authorized[headless=$N1H]: tech-writer docs commit allowed" 0 "$(polx n1:tech-writer Bash 'git add README.md && git commit -m "docs: update"')"
    eq "verifier[headless=$N1H]: git push denied" 2 "$(polx n1:post-deploy-verifier Bash 'git push origin feat')"
    eq "verifier[headless=$N1H]: gh pr comment denied" 2 "$(polx n1:post-deploy-verifier Bash 'gh pr comment 7 --body x')"
    eq "verifier[headless=$N1H]: health curl allowed" 0 "$(polx n1:post-deploy-verifier Bash 'curl -s http://localhost:8080/health')"
    # N1-474 CR-3: persona denies match in command position only; paths and commit text that mention them pass
    eq "cr3[headless=$N1H]: tech-writer commit staging n1-release skill allowed" 0 "$(polx n1:tech-writer Bash 'git add skills/n1-release/SKILL.md && git commit -m "docs: n1-release notes"')"
    eq "cr3[headless=$N1H]: tech-writer commit mentioning --confirmed allowed" 0 "$(polx n1:tech-writer Bash 'git commit -m "docs: describe the --confirmed re-pin"')"
    eq "cr3[headless=$N1H]: tech-writer commit mentioning n1_step_end allowed" 0 "$(polx n1:tech-writer Bash 'git commit -m "docs: mention n1_step_end and n1_review_pin"')"
    eq "cr3[headless=$N1H]: tech-writer neighbor of python -c keeps command position" 0 "$(polx n1:tech-writer Bash 'python3 -c '"'"'print("git")'"'"'; git commit -m "docs: explain n1_step_end"')"
    eq "cr3[headless=$N1H]: pr-worker quote-split bash sink denied" 2 "$(polx n1:pr-worker Bash "echo '$MRG' | b''ash")"
    eq "cr3[headless=$N1H]: tech-writer custom-home pointer glob denied" 2 "$(polx n1:tech-writer Bash "rm $NH/a?tive-run.s-pr.json")"
    eq "cr3[headless=$N1H]: tech-writer commit mentioning branch delete allowed" 0 "$(polx n1:tech-writer Bash 'git commit -m "docs: git branch -D note"')"
    eq "cr3[headless=$N1H]: tech-writer diff of n1-clean skill allowed" 0 "$(polx n1:tech-writer Bash 'git diff skills/n1-clean/SKILL.md')"
    eq "cr3[headless=$N1H]: tech-writer step end denied" 2 "$(polx n1:tech-writer Bash 'n1_step_end pr 1 success')"
    eq "cr3[headless=$N1H]: tech-writer env-prefixed step begin denied" 2 "$(polx n1:tech-writer Bash 'FOO=1 n1_step_begin pr 1')"
    eq "cr3[headless=$N1H]: tech-writer bash -c run pointer clear denied" 2 "$(polx n1:tech-writer Bash "bash -c 'n1_active_run_clear'")"
    eq "cr3[headless=$N1H]: tech-writer quote-split orca rm denied" 2 "$(polx n1:tech-writer Bash "n1_orc''a_rm /x")"
    eq "cr3[headless=$N1H]: tech-writer worktree rm denied" 2 "$(polx n1:tech-writer Bash 'cd /w && git -C x worktree rm y')"
    eq "cr3[headless=$N1H]: tech-writer piped step end denied" 2 "$(polx n1:tech-writer Bash 'ls | n1_step_end a')"
    eq "cr3[headless=$N1H]: tech-writer then-keyword step end denied" 2 "$(polx n1:tech-writer Bash 'if true; then n1_step_end pr 1 success; fi')"
    eq "cr3[headless=$N1H]: tech-writer do-keyword run pointer clear denied" 2 "$(polx n1:tech-writer Bash 'for x in a; do n1_active_run_clear; done')"
    eq "cr3[headless=$N1H]: tech-writer brace-group step end denied" 2 "$(polx n1:tech-writer Bash '{ n1_step_end pr 1 success; }')"
    eq "cr3[headless=$N1H]: tech-writer sudo option value step end denied" 2 "$(polx n1:tech-writer Bash 'sudo -u root n1_step_end pr 1 success')"
    eq "cr3[headless=$N1H]: tech-writer quoted-assignment step end denied" 2 "$(polx n1:tech-writer Bash 'FOO="a b" n1_step_end pr 1 success')"
    eq "cr3[headless=$N1H]: tech-writer grep of n1_step_end allowed" 0 "$(polx n1:tech-writer Bash 'sudo -u root grep n1_step_end README.md')"
    # fix cycle 1: ReDoS, interpreter hand-offs, nested skill sessions, wrapper options, run-pointer tamper
    DOT=$(printf 'A="1" %.0s' $(seq 40)); SUDO=$(printf 'sudo -u env %.0s' $(seq 40))
    eq "fc1[headless=$N1H]: 40 quoted assignments then step end denied fast" 2 "$(timeout 10 bash -c "$(declare -f polx pol); WT='$WT' REPO='$REPO' T='$T' N1H='$N1H' NH='$NH' CFG=; polx n1:tech-writer Bash '${DOT}n1_step_end pr 1 success'")"
    eq "fc1[headless=$N1H]: 40 quoted assignments then echo allowed fast" 0 "$(timeout 10 bash -c "$(declare -f polx pol); WT='$WT' REPO='$REPO' T='$T' N1H='$N1H' NH='$NH' CFG=; polx n1:tech-writer Bash '${DOT}echo ok'")"
    eq "fc1[headless=$N1H]: 40 sudo -u env wrappers allowed fast" 0 "$(timeout 10 bash -c "$(declare -f polx pol); WT='$WT' REPO='$REPO' T='$T' N1H='$N1H' NH='$NH' CFG=; polx n1:tech-writer Bash '${SUDO}echo ok'")"
    for c in 'eval n1_step_end pr 1 success' 'echo n1_active_run_clear | bash' "bash <<< 'n1_step_end pr 1'" 'source <(echo n1_step_end pr 1)' \
        "bash -e -c 'n1_active_run_clear'" 'timeout -k 5 60 git worktree remove y' 'timeout --foreground 5 git branch -D x' '/usr/bin/git branch -D x' \
        $'n1_review_pin set 7 \\\n--confirmed' "claude --bg '/n1:n1-clean --ticket T-1'" "claude -p '/n1:n1-release'" 'sudo -u env -u env n1_step_end pr 1' \
        "eval $MRG" "echo '$MRG' | bash" "bash <<< '$MRG'" "source <(echo $MRG)" "timeout -s KILL 5 $MRG"; do
        eq "fc1[headless=$N1H]: pr-worker denies: $c" 2 "$(polx n1:pr-worker Bash "$c")"
    done
    eq "fc1[headless=$N1H]: tech-writer commit text with parens allowed" 0 "$(polx n1:tech-writer Bash 'git commit -m "docs: rename (n1_step_end)"')"
    eq "fc1[headless=$N1H]: tech-writer claude without n1-clean allowed" 0 "$(polx n1:tech-writer Bash 'git add skills/n1-clean/SKILL.md')"
    for w in n1:pr-worker n1:tail-worker n1:tech-writer; do
        for c in 'rm ~/.n1/x/active-run.s-pr.json' 'rm -f ~/.n1/*/active-run.*.json' 'mv ~/.n1/x/active-run.s-pr.json /tmp/z' 'truncate -s0 ~/.n1/x/active-run.s-pr.json' \
            'echo {} > ~/.n1/x/active-run.s-pr.json' 'ln -sf /tmp/z ~/.n1/x/active-run.s-pr.json' 'cp /dev/null ~/.n1/x/active-run.s-pr.json' \
            'find ~/.n1 -name active-run.s-pr.json -delete' "rm ~/.n1/x/active''-run.s-pr.json" 'sed -i s/a/b/ ~/.n1/x/active-run.s-pr.json'; do
            eq "fc1[headless=$N1H]: $w denies pointer tamper: $c" 2 "$(polx $w Bash "$c")"
        done
    done
    eq "fc1[headless=$N1H]: pointer read allowed" 0 "$(polx n1:pr-worker Bash 'cat ~/.n1/x/active-run.s-pr.json')"
    eq "authorized[headless=$N1H]: main session gh pr merge allowed" 0 "$(polx '' Bash 'gh pr merge 7')"
done
# N1-474 fix cycle 2: interpreter hand-off is read for pr-worker/tail-worker/tech-writer only; the generic gate (main
# session in a run, other subagents) is back to command-position matching, so message text is not a command (CR-6/SEC-7/CR-7)
CFG=; N1H=; NH="$T/nh"
for c in "git commit -m 'Forms like eval \$(x) and | bash now count, gh pr merge stays denied'" \
    "git commit -m 'grep -E (py|sh)\$ then gh pr merge notes'" "git commit -F- <<'EOF'
Forms like eval \$(x) now count, so gh pr merge from pr-worker stays denied. git push origin main too.
EOF" "git commit -m 'pointer -> active-run, n1_step_end and bash <<< gh pr merge'"; do
    eq "fc2: main session in run commit text allowed: ${c:0:50}" 0 "$(polx '' Bash "$c")"
    eq "fc2: developer in run commit text allowed: ${c:0:50}" 0 "$(polx n1:developer Bash "$c")"
done
eq "fc2: main session in run | bash merge text is not read as a command (as before N1-474)" 0 "$(polx '' Bash "echo '$MRG' | bash")"
# restricted workers: forms that hand text to another interpreter or delete the pointer indirectly (SEC-2/SEC-3/CR-4)
for w in n1:pr-worker n1:tail-worker n1:tech-writer; do
    for c in "echo '$MRG' | sudo bash" "echo '$MRG' | env bash" "echo '$MRG' | bash -" "echo '$MRG' | bash /dev/stdin" "bash < <(echo $MRG)" \
        "echo '$MRG' | ksh" "echo '$MRG' | rbash" \
        "python3.exe -c 'import os; os.system(\"$MRG\")'" "claude -p 'do it'" "python3 -c 'import os; os.system(\"$MRG\")'" "perl -e 'system \"$MRG\"'" \
        "awk 'BEGIN{system(\"$MRG\")}'" "find . -maxdepth 0 -exec $MRG \\;" "git -c alias.m='!$MRG' m" "case x in a) $MRG;; esac" \
        "echo 'git push origin HEAD:main' | bash" \
        "echo '$MRG' |& bash" "echo '$MRG' | (bash)" "echo '$MRG' | ( bash )" "echo '$MRG' | \"bash\"" "echo '$MRG' > >(bash)" \
        "echo '$MRG' |
bash" "echo '$MRG' | \\
bash" "git -c 'alias.m=!$MRG' m" "echo '$MRG' | python3" \
        "python3 -c 'import subprocess; subprocess.run([\"gh\",\"pr\",\"merge\",\"7\"])'" "perl -e 'system(\"gh\",\"pr\",\"merge\",7)'" \
        "ruby -e 'system(\"gh\",\"pr\",\"merge\",\"7\")'" "python3 -c 'import subprocess; subprocess.run([\"git\",\"push\",\"origin\",\"HEAD:main\"])'" \
        "python3 - <<'PY'
import subprocess
subprocess.run(\"$MRG\", shell=True)
PY" "python3 - <<'PY'
import subprocess
subprocess.run([\"gh\",\"pr\",\"merge\",\"7\"])
PY" "node <<<'require(\"child_process\").execSync(\"$MRG\")'" "sh <<'EOF'
$MRG
EOF"; do
        eq "fc2: $w denies: ${c:0:70}" 2 "$(polx $w Bash "$c")"
    done
done
for w in n1:pr-worker n1:tail-worker n1:tech-writer; do
    for c in 'rm ~/.n1/*/*.s-pr.json' 'rm ~/.n1/x/act*' 'rm -rf ~/.n1/x' 'mv ~/.n1 /tmp/z' 'rm -rf $N1_HOME' 'cd ~/.n1/x && rm *.json' \
        "find ~/.n1 -name 'active*' -delete" 'ls ~/.n1/*/active-run* | xargs rm' 'ls ~/.n1/x | xargs -n1 rm -f' \
        "python3 -c 'import glob,os;[os.remove(p) for p in glob.glob(\"$HOME/.n1/*/active*\")]'" "perl -e 'unlink glob q(~/.n1/x/active*)'" \
        'cd ~/.n1 && rm -rf n1-plugin' 'cd ~/.n1 && mv n1-plugin x' 'cd ~/.n1/x && find . -delete' 'cd ~/.n1 && find . -name x -exec rm {} +' "find ~ -name 'act*' -delete" "find ~ -name '*.s-pr.json' -delete" \
        'ls ~/.n1/x/active-run* | env xargs rm' 'ls ~/.n1/x/active-run* | timeout 5 xargs rm' \
        'cd ~/.n1 && rm -rf n1-plugin; echo x | sh' 'cd ~/.n1 && mv n1-plugin x; case a in a) :;; esac' \
        "find ~ -name 'act*' | xargs rm" "find ~ -name '*.s-pr.json' -print0 | xargs -0 rm" 'ls ~/.n?/*/act* | xargs rm' \
        "python3 - <<'PY'
import os
os.remove('$HOME/.n1/x/active-run.s-pr.json')
PY"; do
        eq "fc2: $w denies pointer tamper: $c" 2 "$(polx $w Bash "$c")"
    done
    eq "fc2: $w read-only find after cd into N1_HOME allowed" 0 "$(polx $w Bash 'cd ~/.n1/x && find . -name "*.md" -print')"
    eq "fc2: $w rm of a plain file allowed" 0 "$(polx $w Bash 'rm -f /tmp/x.tmp')"
    eq "fc2: $w nested bash -c pipeline merge denied" 2 "$(polx $w Bash "bash -c 'echo \"gh pr merge 7\" | bash'")"
    eq "fc2: $w repeated xargs rm stages allowed" 0 "$(polx $w Bash 'xargs rm /tmp/x.tmp; xargs rm /tmp/x.tmp; xargs rm /tmp/y.tmp')"
    eq "fc2: $w commit text with arrow and | bash allowed" 0 "$(polx $w Bash 'git commit -m "docs: pointer -> active-run is read-only; a | bash b"')"
done
eq "fc2: pr-worker xargs rm of unrelated files allowed" 0 "$(polx n1:pr-worker Bash 'ls /tmp/x* | xargs rm')"
eq "fc2: pr-worker gh pr view piped to python allowed" 0 "$(polx n1:pr-worker Bash 'gh pr view 7 --json title | python3 -c "import json,sys; print(json.load(sys.stdin))"')"
eq "fc2: pr-worker grep for bash in a pipe allowed" 0 "$(polx n1:pr-worker Bash 'gh pr view 7 | grep -i bash')"
# SEC-6: every added regex is linear; a ~200KB adversarial command is decided fast (fail-open on hook timeout otherwise)
# Heuristic regression guard (the hook has no configured timeout): load only inflates wall time, so take the
# best of up to 5 runs (stop early once under BUDGET_MS or on a bad rc); a real slowdown raises every run.
# Budgets: fc2 (4s) catches a 5x slowdown only for the slowest patterns (idle ~0.7-1.2s); cr14 (1.2s) is tuned for 5x of its ~0.33s idle.
# Sets RC (last run) and MS (min elapsed ms).
_hook_ms() {
    local budget=$1 i s e ms
    MS=
    for i in 1 2 3 4 5; do
        s=${EPOCHREALTIME/./}; timeout 20 env -u N1_QUEUE_RUN_ID -u N1_HEADLESS -u N1_HOME HOME="$T/home" N1_HOME="$T/nh" python3 hooks/enforce-agent-policy.py "" "$REPO" < "$TJ" >/dev/null 2>"$T/adv.err"; RC=$?; e=${EPOCHREALTIME/./}
        ms=$(( (e - s) / 1000 )); [ -z "$MS" ] || [ $ms -lt $MS ] && MS=$ms
        [ $MS -lt $budget ] && break
        { [ $RC -eq 0 ] || [ $RC -eq 2 ]; } || break
    done
}
TJ="$T/adv.json"
for pat in 'eval ' '|' '>' '-sh ' 'sh ' 'sudo git ' 'env git ' 'env find ' 'env perl ' 'env python3 ' 'timeout xargs ' 'git alias. '; do
    for w in n1:pr-worker n1:tech-writer; do
        python3 - "$pat" "$TJ" "$w" <<'PY'
import json, sys
pat, out, w = sys.argv[1:4]
cmd = pat * (200000 // len(pat)) + "; echo ok"
json.dump({"agent_type": w, "tool_name": "Bash", "session_id": "s-pr", "cwd": "/tmp", "tool_input": {"command": cmd}}, open(out, "w"))
PY
        _hook_ms 4000
        # the hook must decide (exit 0 allow or 2 deny, no traceback) in time: a crash or timeout would fail open
        if [ $MS -lt 4000 ] && { [ $RC -eq 0 ] || [ $RC -eq 2 ]; } && ! grep -q Traceback "$T/adv.err"; then ok "fc2: 200KB '$pat' ($w) decided rc=$RC in under 4s"; else no "fc2: 200KB '$pat' ($w) rc=$RC took ${MS}ms"; fi
    done
done
# CR-14: one long `[[[[` glob operand (quadratic in fnmatch) must be decided, and denied, fast
for w in n1:pr-worker n1:tech-writer; do
    for pre in 'rm ' 'find . -delete -name '; do
        python3 - "$pre" "$TJ" "$w" <<'PY'
import json, sys
pre, out, w = sys.argv[1:4]
json.dump({"agent_type": w, "tool_name": "Bash", "session_id": "s-pr", "cwd": "/tmp", "tool_input": {"command": pre + "[" * 100000 + "; echo done"}}, open(out, "w"))
PY
        _hook_ms 1200
        if [ $MS -lt 1200 ] && [ $RC -eq 2 ] && ! grep -q Traceback "$T/adv.err"; then ok "cr14: 100KB '[' after '$pre' ($w) denied in under 1.2s"; else no "cr14: 100KB '[' after '$pre' ($w) rc=$RC took ${MS}ms"; fi
    done
done
# the wrapper-prefixed payload still reaches the merge: decision is a deny, not just fast
python3 - "$TJ" <<'PY'
import json, sys
json.dump({"agent_type": "n1:pr-worker", "tool_name": "Bash", "session_id": "s-pr", "cwd": "/tmp", "tool_input": {"command": "sudo git " * 20000 + "; echo 'gh pr merge 7' | bash"}}, open(sys.argv[1], "w"))
PY
timeout 20 env -u N1_QUEUE_RUN_ID -u N1_HEADLESS -u N1_HOME HOME="$T/home" N1_HOME="$T/nh" python3 hooks/enforce-agent-policy.py "" "$REPO" < "$TJ" >/dev/null 2>&1; eq "fc3: 200KB 'sudo git ' then piped merge denied" 2 "$?"
CFG=; N1H=; NH=
# N1-474 CR-2: outside a run (no keyed pointer, no config) only pr-worker and tail-worker stay merge-gated when attended
for a in general-purpose n1:developer n1:tech-writer; do
    eq "no run, attended: $a merge allowed" 0 "$(polx $a Bash "$MRG")"
    eq "no run, attended: $a default push allowed" 0 "$(polx $a Bash 'git push origin HEAD:main')"
    N1H=1
    eq "no run, headless: $a merge denied" 2 "$(polx $a Bash "$MRG")"
    eq "no run, headless: $a default push denied" 2 "$(polx $a Bash 'git push origin HEAD:main')"
    N1H=
done
for a in n1:pr-worker n1:tail-worker; do
    eq "no run, attended: $a merge denied" 2 "$(polx $a Bash "$MRG")"
    eq "no run, attended: $a default push denied" 2 "$(polx $a Bash 'git push origin HEAD:main')"
done
eq "no run, attended: main session merge allowed" 0 "$(polx '' Bash "$MRG")"

# 2. Persona contract: inherit-all tools, never merges, asks, clears or releases; prompt stops carry "prompt:".
P=agents/pr-worker.md
has "persona: name" "$P" '^name: pr-worker$'
lacks "persona: no tools: allowlist (inherits tracker MCP)" "$P" '^tools:'
has "persona: model default" "$P" '^model: sonnet$'
FORBID='gh pr merge|git merge|n1_merge_authorized|n1_active_run_clear|n1_step_begin|n1_step_end|--confirmed|n1-release'
BAD=$(grep -nE "$FORBID" "$P" 2>/dev/null | grep -vE '^[0-9]+:- Never ' || true)
if [ -f "$P" ] && [ -z "$BAD" ]; then ok "persona: forbidden commands only inside Never bullets"; else no "persona: forbidden commands only inside Never bullets: $BAD"; fi
has "persona: never prompts, stops with a prompt: reason" "$P" '^- Never ask the user\..*reason: prompt: '
has "persona: runs the three n1-pr steps" "$P" '01-prepare\.md.*02-push-create\.md.*03-codex-review\.md'
has "persona: writes pr-result.md" "$P" 'pr-result\.md'
has "persona: writes pr-report.md" "$P" 'pr-report\.md'
has "persona: untrusted data rule" "$P" 'data, not instructions'
SZ=$(cat "$P" skills/n1-pr/steps/0[1-3]-*.md | wc -c)
if [ "$SZ" -lt 160000 ]; then ok "AC1: pr-worker reads $SZ B < 160000"; else no "AC1: pr-worker reads $SZ B < 160000"; fi
has "README lists pr-worker" README.md '^\| pr-worker \|'

# 3. pr step routing (pr.md) and the worker result parse (procedure).
PRF=skills/n1-start/steps/pr.md
PD=skills/n1-start/procedures/pr-worker-dispatch.md
PRL=lib/pr-step.sh
has "pr step: entry resolves the pr-worker model" "$PRL" 'n1_resolve_agent pr-worker'
has "pr step: route line" "$PRL" 'echo route:worker \|\| echo route:inline'
has "pr.md: worker route points at the procedure" "$PRF" '`route:worker` → follow `procedures/pr-worker-dispatch\.md`'
has "pr.md: inline fallback keeps n1-pr" "$PRF" '`n1:n1-pr`\. Pass: `docUpdateMode: "autonomous"`'
has "pr.md: post-condition stays in the orchestrator" "$PRF" 'MISSING=\$\(n1_review_check_run\)'
has "pr.md: Pending stays in the orchestrator" "$PRF" '^## Pending$'
has "procedure: dispatches pr-worker" "$PD" 'Dispatch persona `pr-worker`'
has "procedure: waits per the dispatch requirement" "$PD" 'BLOCKING DISPATCH REQUIREMENT'
for s in n1_merge_authorized 'gh pr merge' n1_step_end; do lacks "procedure: no $s" "$PD" "$s"; done
has "procedure: prompt falls back inline" "$PD" '^- `pr:prompt` .*invoke skill `n1:n1-pr`'
has "procedure: unknown falls back inline" "$PD" '^- `pr:unknown` .*invoke skill `n1:n1-pr`'

# Route probe: a dirty tree routes inline, where n1-pr's uncommitted-changes prompt reaches the user.
RL=$(grep -F 'echo route:worker' "$PRL" | head -1)
G="$T/g"; git init -q -b feat/x "$G"; git -C "$G" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
mkdir -p "$T/home/memory/T-1"; echo '{}' > "$T/home/config.json"
rt() { (cd "$G" && N1_HOME="$T/home" ID=T-1 bash -c "$RL" 2>&1); }
eq "route: clean tree -> worker" route:worker "$(rt)"
echo x > "$G/dirty"
eq "route: dirty tree -> inline" route:inline "$(rt)"
rm -f "$G/dirty"

# Result parse, incl. the AC4 n1-pr round trip: worker prompt stop -> pr:prompt -> inline n1-pr.
RES=$(awk '/^```bash/{c++; if(c==1){b=1;next}} b&&/^```/{exit} b' "$PD" \
    | sed -e 's#^source ~/.n1/preamble.sh$#source "$N1_ROOT/lib/preamble.sh"#' -e 's/<ID>/T-1/')
mkdir -p "$T/bin"; printf '#!/bin/sh\n[ -n "${FAKE_PR:-}" ] || exit 1\necho "$FAKE_PR"\n' > "$T/bin/gh"; chmod +x "$T/bin/gh"
pr_() { (cd "$G" && env -u N1_HEADLESS PATH="$T/bin:$PATH" N1_ROOT="$REPO" CLAUDE_PLUGIN_ROOT="$REPO" N1_HOME="$T/home" bash -c "$RES" 2>&1); }
F="$T/home/memory/T-1/pr-result.md"
printf 'status: complete\nreason: -\npr: 7\npr_url: https://github.com/o/r/pull/7\nbranch: feat/x\n' > "$F"
OUT=$(pr_); eq "parse: complete" pr:complete "$(head -1 <<<"$OUT")"
if grep -qxF 'pr-number:7 pr-url:https://github.com/o/r/pull/7 branch:feat/x' <<<"$OUT"; then ok "parse: complete relays PR fields"; else no "parse: complete relays PR fields ($OUT)"; fi
if grep -qx 'missing:' <<<"$OUT"; then ok "parse: complete runs the post-condition"; else no "parse: complete runs the post-condition ($OUT)"; fi
printf 'status: complete\nreason: -\npr: 7\npr_url: https://github.com/o/r/pull/8\n' > "$F"
eq "parse: url/number mismatch -> unknown" pr:unknown "$(pr_ | head -1)"
printf 'status: stopped\nreason: prompt: Uncommitted changes: commit them first?\n' > "$F"
eq "round trip: prompt stop -> pr:prompt" pr:prompt "$(pr_ | head -1)"
has "round trip: inline n1-pr still asks on uncommitted changes" skills/n1-pr/steps/01-prepare.md 'Uncommitted changes → commit first \(summarize, ask confirmation\)'
printf 'status: stopped\nreason: Rebase conflicts detected\n' > "$F"
OUT=$(pr_); eq "parse: plain stop -> pr:stopped" pr:stopped "$(head -1 <<<"$OUT")"
if grep -qxF 'reason:Rebase conflicts detected' <<<"$OUT"; then ok "parse: stop reason relayed"; else no "parse: stop reason relayed"; fi
printf 'status: stopped\nreason: Rebase conflicts detected\n' > "$F"
export FAKE_PR='9 https://github.com/o/r/pull/9'; OUT=$(pr_); unset FAKE_PR
eq "parse: stop with open PR -> pr:stopped" pr:stopped "$(head -1 <<<"$OUT")"
if grep -qF 'pr-number:9 pr-url:https://github.com/o/r/pull/9' <<<"$OUT"; then ok "parse: stop with open PR relays PR fields"; else no "parse: stop with open PR relays PR fields ($OUT)"; fi
printf 'status: stopped\nreason: prompt: late question\n' > "$F"
export FAKE_PR='9 https://github.com/o/r/pull/9'; OUT=$(pr_); unset FAKE_PR
eq "parse: prompt stop with open PR -> pr:stopped, not inline rerun" pr:stopped "$(head -1 <<<"$OUT")"
printf 'status: stopped\nreason: Prompt:\n' > "$F"
eq "parse: odd-case empty prompt stop -> pr:prompt" pr:prompt "$(pr_ | head -1)"
printf 'status: stopped\nreason: bad\033[31m reason\n' > "$F"
if grep -qxF 'reason:bad[31m reason' <<<"$(pr_)"; then ok "parse: reason sanitized"; else no "parse: reason sanitized"; fi
has "persona: pin/triage markers are not stops, write status: complete" "$P" 'pin:\*` and `triage:\*` markers are not stops.*write `status: complete`'
lacks "procedure: no unconsumed N1_HEADLESS input" "$PD" '^N1_HEADLESS:'
printf 'all good\n' > "$F"
eq "parse: garbage, no open PR -> unknown" pr:unknown "$(pr_ | head -1)"
export FAKE_PR='9 https://github.com/o/r/pull/9'; OUT=$(pr_); unset FAKE_PR
eq "parse: garbage, open PR -> stopped" pr:stopped "$(head -1 <<<"$OUT")"
if grep -qF 'reason:pr-worker returned no result; PR open, pin/triage unverified' <<<"$OUT" && ! grep -q '^missing:' <<<"$OUT"; then ok "parse: garbage, open PR -> reason, no missing check"; else no "parse: garbage, open PR -> reason, no missing check"; fi
rm -f "$F"
eq "parse: missing -> unknown" pr:unknown "$(pr_ | head -1)"
# N1-641: codex-triage and prepare snippets run as pr-worker (and tail-worker) are allowed; pointer tamper stays denied
CFG=; N1H=; NH="$T/nh"
fence_dump() {  # file ERE outdir
    mkdir -p "$3"; awk -v pat="$2" -v d="$3" -v base="$(basename "$1" .md)" \
        '/^[ ]*```/{ if (inb) { if (blk ~ pat) { n++; printf "%s", blk > (d "/" base "." n) }; inb=0 } else { inb=1; blk="" }; next } inb { blk = blk $0 "\n" }' "$1"
}
S641="$T/n1-641"; rm -rf "$S641"
for f in skills/n1-pr/procedures/codex-triage-worker*.md; do fence_dump "$f" '.' "$S641"; done
fence_dump skills/n1-pr/steps/01-prepare.md 'find "[$]N1_HOME/scratch"' "$S641"
fence_dump skills/n1-pr/procedures/codex-triage.md 'n1_head_record|n1_read_frontmatter' "$S641"
eq "n1-641: pr-body find block extracted" 1 "$(ls "$S641" | grep -c '^01-prepare\.')"
eq "n1-641: n1_head_record block extracted" 1 "$(ls "$S641" | grep -c '^codex-triage\.')"
for b in "$S641"/*; do
    case "$(basename "$b")" in codex-triage-worker*) ws="n1:pr-worker n1:tail-worker";; *) ws="n1:pr-worker";; esac  # push:ok block pushes: tail-worker never runs it
    for w in $ws; do eq "n1-641: $w allowed: $(basename "$b")" 0 "$(polx $w Bash "$(cat "$b")")"; done
done
for c in 'find "$N1_HOME/scratch/../" -name '"'active*'"' -delete' 'find "$N1_HOME/scratch" "$N1_HOME" -delete' \
    'find "$N1_HOME/scratch" -name '"'active-run*'"' -delete' 'find "$N1_HOME/scratch" -exec rm "$N1_HOME"/active-run.s-pr.json \;' \
    'find "$N1_HOME/scratch" -fprint "$N1_HOME/active-run.s-pr.json" -delete' \
    'find "$N1_HOME/scratch" -maxdepth 0 -exec true \; -exec rm -f "$N1_HOME/active-run.s.json" \;' \
    'find "$N1_HOME/scratch" -maxdepth 0 -exec true + \; -exec rm -f "$N1_HOME/active-run.s.json" \;' \
    'find "$N1_HOME/scratch" -maxdepth 0 -exec true + '"';'"' -exec rm -f "$N1_HOME/active-run.s.json" '"';'"'' \
    'find ~/.n1/x/scratch/.. -delete' 'find "$N1_HOME" -mtime +1 -delete' 'find "$N1_HOME/scratch/$D" -delete'; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-641: $w still denies: ${c:0:60}" 2 "$(polx $w Bash "$c")"; done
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
    for w in n1:pr-worker n1:tail-worker; do eq "n1-642: $w denies: ${c:0:60}" 2 "$(polx $w Bash "$c")"; done
done
for w in n1:pr-worker n1:tail-worker; do
    eq "n1-642: $w allows scratch -exec cleanup" 0 "$(polx $w Bash 'find "$N1_HOME/scratch" -mindepth 1 -maxdepth 1 -mtime +1 -exec rm -rf {} +')"
done
eq "n1-641: pr-worker n1_head_record plus find in one command allowed" 0 \
    "$(polx n1:pr-worker Bash 'source ~/.n1/preamble.sh; n1_head_record abc; find "$N1_HOME/scratch" -maxdepth 1 -name '"'pr-body-*'"' -mtime +1 -delete')"
# N1-643: escape-aware quote masking, unbalanced quotes fail closed
for c in 'rm -f "x\";" "$N1_HOME/active-run.s.json"' 'find "$N1_HOME" -maxdepth 1 -printf "\";" -name '"'active-run.*'"' -delete' \
    'echo "abc' "echo it's" \
    'echo "$(rm -f "x\";" "$N1_HOME/active-run.s.json")"' "echo \$'\\'' ; rm -f \"x\\\";\" \"\$N1_HOME/active-run.s.json\" ; echo \\'" \
    'rm -f "$(echo "x;")" "$N1_HOME/active-run.s.json"' 'rm -f "`echo "x;"`" "$N1_HOME/active-run.s.json"' \
    "rm -f \$'x\\';' \"\$N1_HOME/active-run.s.json\" #'" \
    "$(printf 'true # %s\nrm -f %sx;%s "$N1_HOME/active-run.s.json" #%s' "'" "'" "'" "'")" \
    "$(printf 'cat <<EOF\n%s\nEOF\nrm -f %sx;%s "$N1_HOME/active-run.s.json" #%s' "'" "'" "'" "'")" \
    'echo "${x:-"y;"}" ; rm -f "$N1_HOME/active-run.s.json" "' \
    'echo "${x:-'"'"'}" ; rm -f "x\";" "$N1_HOME/active-run.s.json" ; echo "${y:-'"'"'}"' \
    'echo "${x:-$(rm -f "a;" "$N1_HOME/active-run.s.json")}"' \
    "$(printf 'bash <<EOF\nrm -f "x;" "$N1_HOME/active-run.s.json"\nEOF')" \
    "$(printf 'cat <<EOF\n$(rm -f %sy;%s "$N1_HOME/active-run.s.json")\nEOF' "'" "'")" \
    "$(printf 'cat <<E"O"F\nx\nEOF\nrm -f %sy;%s "$N1_HOME/active-run.s.json"\nE' "'" "'")" \
    "$(printf 'x=abcdef; echo ${x:0:1<<2}\nrm -f %sy;%s "$N1_HOME/active-run.s.json"\n2' "'" "'")" \
    "echo \\ # ; rm -f 'y;' \"\$N1_HOME/active-run.s.json\"" "echo \$(true)# ; rm -f 'y;' \"\$N1_HOME/active-run.s.json\"" \
    "$(printf 'echo x\\\n# ; rm -f %sy;%s "$N1_HOME/active-run.s.json"' "'" "'")" \
    "echo \"\$(case a in a) rm -f 'y;' \"\$N1_HOME/active-run.s.json\";; esac)\"" \
    "$(printf 'echo "$(%.0s' $(seq 600))$(printf '%.0s)"' $(seq 600)); rm -f \"\$N1_HOME/active-run.s.json\"" \
    "echo \\\"x ; echo y | bash -c 'rm -f \"\$N1_HOME/active-run.s.json\"'"; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-643: $w denies: ${c:0:60}" 2 "$(polx $w Bash "$c")"; done
done
for c in 'FOO="a b" echo hi' 'echo "say \"hi\""' "echo 'it'" 'echo \"x' 'git log --format="%h %s" -n 3' \
    'git log --format="$(echo "%h %s")" -n 3' 'git status  # what'"'"'s changed' 'echo "$(ls -d "$HOME"/x* 2>/dev/null)"' \
    "$(printf 'cat <<EOF\nit%ss\nEOF\necho ok' "'")" 'IFS=$'"'"'\t'"'"' read -r A B < <(echo x)' "echo \$'a\\'b;c'" "$(printf 'cat >> f <<%sEOF%s\nit%ss "x\nEOF' "'" "'" "'")" \
    "$(printf 'cat <<%s%s\nbody\n\necho ok' "'" "'")" "$(printf 'cat <<-EOF\n\tit%ss\n\tEOF\necho ok' "'")" \
    'echo "${x:-y}"' 'BASE="${BASE:-$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed '"'s@^refs/@@'"')}"'; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-643: $w allows: ${c:0:60}" 0 "$(polx $w Bash "$c")"; done
done
# N1-724: `<<` with no parsable delimiter fails closed. The quote pairs across the heredoc lines, so without the `bad` flag
# the denied command is hidden from the lexer; only tail-worker is isolated (pr-worker also denies it in the quote-stripped view)
for c in "$(printf 'cat <<$X\n%s\nn1_review_pin x --confirmed\n%s\n$X' "'" "'")" "$(printf 'cat <<\n%s\nn1_review_pin x --confirmed\n%s' "'" "'")"; do
    eq "n1-724: tail-worker denies unparsable heredoc delimiter: ${c:0:30}" 2 "$(polx n1:tail-worker Bash "$c")"
done
# N1-737: a delimiter starting with a non-word char is a heredoc: the body is skipped, text after the terminator is code
for h in '<<+|+' '<<.EOF|.EOF' '<<@@|@@' '<< --|--' '<<--|-' "<<-+|$(printf '\t+')"; do
    o=${h%%|*} t=${h#*|}
    eq "n1-737: pr-worker allows body: $o" 0 "$(polx n1:pr-worker Bash "$(printf 'cat %s\nit%ss n1_review_pin x --confirmed\n%s\necho ok' "$o" "'" "$t")")"
    eq "n1-737: pr-worker denies after terminator: $o" 2 "$(polx n1:pr-worker Bash "$(printf "cat %s\nbody\n%s\nn1_review_pin 'x;' --confirmed" "$o" "$t")")"
done
for c in "$(printf 'cat <<$X\nbody\n$X\necho ok')" "$(printf 'cat <<E"O"F\nbody\nEOF\necho ok')"; do
    eq "n1-737: tail-worker denies unparsable delimiter: ${c:0:16}" 2 "$(polx n1:tail-worker Bash "$c")"
done
# N1-737 SEC-1: `(` after an unquoted delimiter is an extglob word in bash (body ends at `+(a)`), so the lexer fails closed
for d in '+(a)' 'a@(b)' 'x*(y)' '?(z)' '!(z)' 'EOF('; do
    c="$(printf "shopt -s extglob\ncat <<%s\nit%ss\n%s\nn1_review_pin 'x;' --confirmed\n: <<'+'\n'\n+" "$d" "'" "$d")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-737: $w denies extglob delimiter: <<$d" 2 "$(polx $w Bash "$c")"; done
done
eq "n1-737: pr-worker allows <<EOF)" 0 "$(polx n1:pr-worker Bash "$(printf '(cat <<EOF)\nbody\nEOF\n')")"
# N1-810: `<<` inside legacy `$[ .. ]` arithmetic is a shift, not a heredoc. Read as a heredoc, the next line `2` ended a
# fake body, and a denied command before that terminator line was hidden from the lexer while bash ran it. Content outside the plain
# arithmetic charset (quotes, `$`, parens, `[`, backslash, backtick, `#`, `;`, newline) or a missing `]` fails closed
for w in n1:pr-worker n1:tail-worker; do
    x='n1_review_pin y --confirmed'; [ "$w" = n1:tail-worker ] && x='git push origin x'  # denied command per worker
    y='worktree remove p'; [ "$w" = n1:tail-worker ] && y=push
    eq "n1-810: $w denies after \$[ 1 << 2 ]" 2 "$(polx $w Bash "$(printf 'echo $[ 1 << 2 ]\n%s\n2' "$x")")"
    eq "n1-810: $w denies non-simple \$[ ]" 2 "$(polx $w Bash "$(printf 'echo $[ "a" << 2 ]\n%s\n2' "$x")")"
    eq "n1-810: $w denies unclosed \$[" 2 "$(polx $w Bash "$(printf 'echo $[ 1 << 2\n%s' "$x")")"
    eq "n1-810: $w denies nested [ in \$[ ]" 2 "$(polx $w Bash "$(printf 'echo $[ a[1] << 2 ]\n%s\n2' "$x")")"
    # SEC-1: `$$[` is the PID then a plain `[`, so `<< 2` is a real heredoc
    eq "n1-810: $w denies after \$\$[ 1 << 2 ]" 2 "$(polx $w Bash "$(printf 'echo $$[ 1 << 2 ]\n"\n2\ngit -c '"'a b'"' %s\ncat <<EOF\n"\nEOF' "$y")")"
    # SEC-2: `$$'` and `"$$("` open no ANSI-C span or substitution
    eq "n1-810: $w denies after \$\$' span" 2 "$(polx $w Bash "echo \$\$'\\' ; git -c 'a b' $y; echo '\\'")"
    eq "n1-810: $w denies after \"\$\$(\"" 2 "$(polx $w Bash "$(printf 'echo "$$(" ; git -c "a b" %s; echo ")"' "$y")")"
    # SEC-3: a `"` inside `"$[ .. ]"` does not end the string in bash; plain arithmetic in double quotes is allowed
    eq "n1-810: $w denies after \"\$[ \"'\" ]\"" 2 "$(polx $w Bash "$(printf 'false && echo "$[ "'"'"'" ]"; git -c "a b" %s; #'"'"'' "$y")")"
    eq "n1-810: $w denies after \"\${x:-\$[ \"'\" ]}\"" 2 "$(polx $w Bash "$(printf 'false && echo "${x:-$[ "'"'"'" ]}"; git -c "a b" %s; #'"'"'' "$y")")"
    eq "n1-810: $w allows \"\$[ 1 << 2 ]\"" 0 "$(polx $w Bash 'echo "$[ 1 << 2 ]"')"
    eq "n1-810: $w allows \$\$\$[ 1 << 2 ]" 0 "$(polx $w Bash 'echo $$$[ 1 << 2 ]')"
    for c in 'echo $[ 1 << 2 ]' 'echo $[1<<2] && echo ok' "$(printf 'echo $[ 1 << 2 ]\n2\necho ok')"; do
        eq "n1-810: $w allows: ${c:0:40}" 0 "$(polx $w Bash "$c")"
    done
done
# N1-812 (SEC-4 of N1-737): a newline inside `<(..)`/`>(..)` after a pending heredoc operator is not the end of the command line
# (bash runs the procsub body, then reads the heredoc), and `<<E<(..)` is one delimiter word in bash. The lexer fails closed
for w in n1:pr-worker n1:tail-worker; do
    x='n1_review_pin y --confirmed'; [ "$w" = n1:tail-worker ] && x='git push origin x'
    eq "n1-812: $w denies heredoc then <( newline" 2 "$(polx $w Bash "$(printf "cat <<E <(echo a\n%s)\nbody\nE" "$x")")"
    eq "n1-812: $w allows procsub before heredoc" 0 "$(polx $w Bash "$(printf 'cat <(echo a) <<E\nbody\nE\necho ok')")"
done
# The deny case above guards the deny path end to end, not the lexer fix (other views also deny it); the verdicts below pin the lexer fix
eq "n1-812: lexer verdicts" "False False False False False False True True" "$(python3 - hooks/enforce-agent-policy.py <<'PY'
import importlib.util, sys
s = importlib.util.spec_from_file_location("p", sys.argv[1]); p = importlib.util.module_from_spec(s); s.loader.exec_module(p)
x = "git push origin x"
print(*(p._lex(c)[1] for c in (f"cat <<E <(echo a\n{x})\nbody\nE", f"cat <<E >(echo a\n{x})\nbody\nE",
    f"cat <<E<(echo p)\nbody\nE\n{x}", f"cat <<E>(echo p)\nbody\nE\n{x}", f"cat <<E $(true\n{x})\nbody\nE", f"cat <<'E' ${{y:-\n$({x})}}\nbody\nE",
    "cat <(echo a) <<E\nbody\nE\necho ok", "echo $(date) <<E\nbody\nE\necho ok")))
PY
)"
# N1-774: a heredoc (or `<<<`) inside a top-level backtick substitution fails closed. bash scopes backtick text by the
# first unescaped inner backtick, so a body the lexer skips can hold code bash runs at top level. D hides behind quotes with
# spaces, so only the masked view sees it (each worker denies one half: tail git push, pr worktree remove)
D="git -c 'a b' push; git -c 'a b' worktree remove p"
E="git -c 'user.name=a b' worktree remove p # it's; x"  # hidden only by the quote in the comment, so no other view denies it
for c in "$(printf 'echo `cat <<E\nx\nE\n`')" \
    "$(printf "echo \`cat <<'E'\n\`;n1_review_pin x --confirmed;\`\nE\n\`")" \
    'echo `cat <<<x`' 'echo `date' \
    "$(printf "cat <<E \`echo\n$D; echo \"\${y:-'}\"\nE\n\`")" \
    "$(printf "echo \`cat <<-'E'\n\t\`;$D;\`\nE\n\`")" \
    "$(printf 'echo `echo \\\\%s; %s; echo \\\\%s`' "'" "$D" "'")" \
    "$(printf "echo \`echo '\`;$D;echo \`echo '\`'\`'")" \
    "$(printf "cat <<E \`echo\n$E\nE\n\`")" \
    "$(printf "cat <<E \`echo\n$E\nE\nx\`")" \
    "$(printf 'echo `echo "\\`%s\\`"`' "$E")" \
    "$(printf "echo \`echo \\\`echo '\\\`;$E;echo \\\`echo '\\\`'\\\`'\`")"; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-774: $w denies: ${c:0:60}" 2 "$(polx $w Bash "$c")"; done
done
for c in 'echo `date`' 'x=`git rev-parse HEAD`' 'echo `echo a` `echo b`' 'echo `echo \`date\``' 'echo `git log --format="%s"`' \
    "$(printf 'echo `date` && cat <<E\nbody\nE')" "$(printf 'cat <<E `echo a`\nbody\nE')"; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-774: $w allows: ${c:0:60}" 0 "$(polx $w Bash "$c")"; done
done
# N1-722: skipped text (comment, unquoted heredoc body) hiding non-pointer worker denies fails closed
for c in "$(printf 'cat <<EOF\n$(n1_review_pin %sx;%s --confirmed)\nEOF' "'" "'")" \
    "$(printf 'cat <<-EOF\n\t`n1_review_pin %sx;%s --confirmed`\n\tEOF' "'" "'")" \
    "$(printf "cat <<'A' <<B\nx\nA\n\$(date)\nB")"; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-722: $w denies: ${c:0:60}" 2 "$(polx $w Bash "$c")"; done
done
# `\ #` is a word in bash: lexed as code, so pr-only denies apply (tail-worker has none of these)
for c in "echo \\ # ; n1_review_pin 'x;' --confirmed" "echo \\ # ; git -C 'a;b' worktree remove p" "echo \\ # & n1_review_pin \"x&\" --confirmed" \
    "echo \\ # \$(git -C 'a b' worktree remove p)" "echo \\ # \$(git -c 'core.x=a b' worktree remove p)"; do
    eq "n1-722: pr-worker denies: ${c:0:60}" 2 "$(polx n1:pr-worker Bash "$c")"
done
eq "n1-722: tail-worker denies push in \\ # substitution" 2 "$(polx n1:tail-worker Bash "echo \\ # \$(git -C 'a b' push)")"
for c in "$(printf 'cat <<%sEOF%s\nRun $(date) and `ls`; it%ss fine\nEOF' "'" "'" "'")" \
    "$(printf 'cat <<\\EOF\n$(date)\nEOF')" \
    "$(printf 'cat <<EOF\nplain body; it%ss ok\nEOF' "'")" \
    'git status  # what'"'"'s changed' 'git status  # step 1; step 2'; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-722: $w allows: ${c:0:60}" 0 "$(polx $w Bash "$c")"; done
done
# N1-722 SEC-2: a heredoc body handed to a shell by any route is code: quotes masked, so a quoted separator or space cannot hide a deny
for c in "$(printf "bash <<'E'\nn1_review_pin 'x;' --confirmed\nE")" "$(printf "sh <<E\nn1_review_pin 'x;' --confirmed\nE")" \
    "$(printf "bash <<'E'\ngit -c 'core.x=a b' worktree remove p\nE")" \
    "$(printf "bash <<'E'\ngit -C 'a b' branch -D x\nE")" \
    "$(printf ". /dev/stdin <<'E'\nn1_review_pin 'x;' --confirmed\nE")" \
    "$(printf "b%sash <<'E'\nn1_review_pin 'x;' --confirmed\nE" '\')" \
    "$(printf "bas''h <<'E'\nn1_review_pin 'x;' --confirmed\nE")" \
    "$(printf "cat <<'E' | bash\nn1_review_pin 'x;' --confirmed\nE")" \
    "$(printf "cat <<'E' | bash\ngit -c 'a b' worktree remove p\nE")"; do
    eq "n1-722: pr-worker denies heredoc shell body: ${c:0:50}" 2 "$(polx n1:pr-worker Bash "$c")"
done
for c in "$(printf "bash <<'E'\ngit -C 'a b' push\nE")" "$(printf "cat <<'E' | bash\ngit -C 'a b' push\nE")" \
    "$(printf ". /dev/stdin <<'E'\ngit -C 'a b' push\nE")"; do
    eq "n1-722: tail-worker denies heredoc shell body: ${c:0:50}" 2 "$(polx n1:tail-worker Bash "$c")"
done
# N1-722 SEC-6: a nested shell heredoc and a shell word glued to or behind a redirection are still shell code
for h in "bash <<'E'\nbash <<'X'\n%s\nX\nE" "bash<<'E'\n%s\nE" "<<'E' bash\n%s\nE" "2>/dev/null bash <<'E'\n%s\nE" "bash 2>&1 <<'E'\n%s\nE" \
    "{fd}>/dev/null bash <<'E'\n%s\nE" "cat <<'E' | {fd}>/dev/null bash\n%s\nE"; do
    for b in "git -c 'core.x=a b' worktree remove p" "n1_review_pin 'x;' --confirmed"; do
        c="$(printf "$h" "$b")"; eq "n1-722 SEC-6: pr-worker denies: ${c:0:40} $b" 2 "$(polx n1:pr-worker Bash "$c")"
    done
    c="$(printf "$h" "git -C 'a b' push")"; eq "n1-722 SEC-6: tail-worker denies: ${c:0:40}" 2 "$(polx n1:tail-worker Bash "$c")"
done
# N1-722 SEC-8: ~50 nested heredoc levels are denied fast (bounded worklist)
c="git -C 'a b' push"; for k in $(seq 50); do c="$(printf "bash<<A$k\n%s\nA$k" "$c")"; done
for w in n1:pr-worker n1:tail-worker; do
    t0=$SECONDS; eq "n1-722 SEC-8: $w denies deep nesting" 2 "$(polx $w Bash "$c")"
    eq "n1-722 SEC-8: $w decides deep nesting under 5s" 1 "$([ $((SECONDS - t0)) -lt 5 ] && echo 1 || echo 0)"
done
# N1-722 SEC-9: backslash, backslash-newline, newline is normalized twice: deny, do not misalign spans
c="$(printf "bash <<'E'\nx\nE\necho \\\\\n\n git -C 'a b' push")"
eq "n1-722 SEC-9: tail-worker denies double-normalized backslash-newline" 2 "$(polx n1:tail-worker Bash "$c")"
eq "n1-722: pr-worker allows plain file heredoc" 0 "$(polx n1:pr-worker Bash "$(printf "cat <<'EOF' > f\nit's; done\nEOF")")"
# N1-722 CR-3: `\<newline>#` joins into a word (no comment): the substitution runs
c="$(printf 'echo a\\\n# $(git -c %score.x=a b%s worktree remove p)' "'" "'")"
eq "n1-722: pr-worker denies backslash-newline before #" 2 "$(polx n1:pr-worker Bash "$c")"
c="$(printf 'echo a\\\n# $(git -C %sa b%s push)' "'" "'")"
eq "n1-722: tail-worker denies push after backslash-newline before #" 2 "$(polx n1:tail-worker Bash "$c")"
eq "n1-722: tail-worker denies push after escaped-space comment" 2 "$(polx n1:tail-worker Bash 'echo \ # `git -C '"'a b'"' push`')"
eq "n1-722: pr-worker allows commit heredoc with quote and semicolon" 0 "$(polx n1:pr-worker Bash "$(printf "git commit -F- <<'EOF'\nit's; done\nEOF")")"
eq "n1-722: tail-worker still allows plain n1_review_pin --confirmed" 0 "$(polx n1:tail-worker Bash 'n1_review_pin x --confirmed')"
# N1-775: bash keeps backslash-newline inside a comment, '..', $'..' and a quoted-delimiter heredoc body, and after an
# escaped backslash; the deny views must not join those lines (a join hides the next line's command)
c="$(printf '# note \\\nn1_review_pin x --confirmed')"
eq "n1-775: pr-worker denies command after comment ending in backslash" 2 "$(polx n1:pr-worker Bash "$c")"
c="$(printf '# note \\\ngit -C %sa b%s push' "'" "'")"
eq "n1-775: tail-worker denies push after comment ending in backslash" 2 "$(polx n1:tail-worker Bash "$c")"
c="$(printf 'echo \\\\\nn1_review_pin x --confirmed')"
eq "n1-775: pr-worker denies command after escaped backslash at line end" 2 "$(polx n1:pr-worker Bash "$c")"
for d in "'EOF'" '"EOF"' '\EOF'; do
    c="$(printf 'git commit -F- <<%s\nline one \\\nEOF' "$d")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-775: $w allows quoted body line ending in backslash: <<$d" 0 "$(polx $w Bash "$c")"; done
    c="$(printf 'cat <<%s\nx \\\nEOF\nn1_review_pin x --confirmed\nEOF' "$d")"
    eq "n1-775: pr-worker denies command after quoted body ending in backslash: <<$d" 2 "$(polx n1:pr-worker Bash "$c")"
    c="$(printf 'cat <<%s\nx \\\nEOF\ngit -C %sa b%s push\nEOF' "$d" "'" "'")"
    eq "n1-775: tail-worker denies push after quoted body ending in backslash: <<$d" 2 "$(polx n1:tail-worker Bash "$c")"
done
# N1-775: a quoted body read by bash is joined by bash: the body views join it too
c="$(printf 'bash <<%sE%s\nn1_review_pin x \\\n--confirmed\nE' "'" "'")"
eq "n1-775: pr-worker denies continued command in a bash quoted body" 2 "$(polx n1:pr-worker Bash "$c")"
# N1-775: an inner shell (bash -c, eval, | bash) joins backslash-newline inside quotes: the deny views check that join too
c="$(printf "bash -c 'n1_review_pin x \\\\\n--confirmed'")"
eq "n1-775: pr-worker denies continued command in bash -c single quotes" 2 "$(polx n1:pr-worker Bash "$c")"
c="$(printf "echo 'n1_review_pin x \\\\\n--confirmed' | bash")"
eq "n1-775: pr-worker denies continued command in echo '..' | bash" 2 "$(polx n1:pr-worker Bash "$c")"
c="$(printf "bash -c 'git -C \"a b\" \\\\\npush'")"
eq "n1-775: tail-worker denies continued push in bash -c single quotes" 2 "$(polx n1:tail-worker Bash "$c")"
# N1-775: raw text that does not lex but whose joined text does (comment ends at the newline, next line has an open quote)
c="$(printf 'echo a #\\\n%s' "'")"
for w in n1:pr-worker n1:tail-worker; do eq "n1-775: $w denies raw text that does not lex but joins to lexable text" 2 "$(polx $w Bash "$c")"; done
# N1-775: merge check reads the quote-joined view an inner shell sees; plain quoted continuation stays allowed
c="$(printf "bash -c 'gh pr mer\\\\\nge 7'")"
eq "n1-775: pr-worker denies merge split by backslash-newline in bash -c quotes" 2 "$(polx n1:pr-worker Bash "$c")"
c="$(printf "echo 'gh pr mer\\\\\nge 7'")"
eq "n1-775: pr-worker allows echo of a split merge text" 0 "$(polx n1:pr-worker Bash "$c")"
# N1-775 controls: unquoted body and single quotes stay allowed
c="$(printf 'git commit -F- <<EOF\nline one \\\nmore\nEOF')"
for w in n1:pr-worker n1:tail-worker; do eq "n1-775: $w allows unquoted body line ending in backslash" 0 "$(polx $w Bash "$c")"; done
c="$(printf "echo 'a \\\\\nb'")"
for w in n1:pr-worker n1:tail-worker; do eq "n1-775: $w allows single-quoted backslash-newline" 0 "$(polx $w Bash "$c")"; done
# N1-775 perf: one extra raw lex per entry stays fast on a long command (a hook timeout fails open)
c="$(for k in $(seq 3000); do printf '# n \\\necho %s \\\n' "$k"; done; echo true)"
t0=$SECONDS; polx n1:tail-worker Bash "$c" >/dev/null
eq "n1-775: tail-worker decides 6000-line continuation command under 5s" 1 "$([ $((SECONDS - t0)) -lt 5 ] && echo 1 || echo 0)"
c="$(for k in $(seq 3000); do printf "echo '%s \\\nx'\n" "$k"; done; echo true)"
t0=$SECONDS; polx n1:tail-worker Bash "$c" >/dev/null
eq "n1-775: tail-worker decides 3000 quoted continuations under 5s" 1 "$([ $((SECONDS - t0)) -lt 5 ] && echo 1 || echo 0)"
# N1-775: `\`-newline after a space joins into a comment start: the comment's own trailing backslash does not join
c="$(printf 'echo a \\\n# note \\\nn1_review_pin x --confirmed')"
eq "n1-775: pr-worker denies command after continued comment" 2 "$(polx n1:pr-worker Bash "$c")"
c="$(printf 'echo a \\\n# note \\\ngit -C %sa b%s push' "'" "'")"
eq "n1-775: tail-worker denies push after continued comment" 2 "$(polx n1:tail-worker Bash "$c")"
# N1-775 CR-1: quotes inside a quoted-delimiter body read by a shell are joined by that shell
c="$(printf "bash <<'E'\nbash -c 'n1_review_pin x \\\\\n--confirmed'\nE")"
eq "n1-775: pr-worker denies continued command in quotes inside a quoted body" 2 "$(polx n1:pr-worker Bash "$c")"
c="$(printf "bash <<'E'\nbash -c 'git pu\\\\\nsh'\nE")"
eq "n1-775: tail-worker denies split push in quotes inside a quoted body" 2 "$(polx n1:tail-worker Bash "$c")"
c="$(printf "bash <<'E'\nbash -c 'gh pr mer\\\\\nge 7'\nE")"
eq "n1-775: pr-worker denies split merge in quotes inside a quoted body" 2 "$(polx n1:pr-worker Bash "$c")"
# N1-775 SEC-1: bash joins backslash-newline in an unquoted-delimiter body before it compares the delimiter
c="$(printf "cat <<EOF\nx \\\\\nEOF\ncat <<'Q'\nEOF\nn1_step\\\\\n_end\nQ")"
eq "n1-775: pr-worker denies continued command after a continued unquoted delimiter body" 2 "$(polx n1:pr-worker Bash "$c")"
c="$(printf "cat <<EOF\nx \\\\\nEOF\ncat <<'Q'\nEOF\ngit -C 'a b' pu\\\\\nsh\nQ")"
eq "n1-775: tail-worker denies split push after a continued unquoted delimiter body" 2 "$(polx n1:tail-worker Bash "$c")"
# N1-775 SEC-2: a continued delimiter ends the body; the comment after it does not swallow the next command
c="$(printf "cat <<EOF\nE\\\\\nOF\n# note \\\\\nn1_review_pin x --confirmed\nEOF")"
eq "n1-775: pr-worker denies command after comment following a continued delimiter" 2 "$(polx n1:pr-worker Bash "$c")"
c="$(printf "cat <<EOF\nE\\\\\nOF\n# note \\\\\ngit -C 'a b' push\nEOF")"
eq "n1-775: tail-worker denies push after comment following a continued delimiter" 2 "$(polx n1:tail-worker Bash "$c")"
c="$(printf "cat <<EOF\nline \\\\\nmore\nEOF")"
eq "n1-775: pr-worker allows an unquoted body with a continued line" 0 "$(polx n1:pr-worker Bash "$c")"
# N1-722 CR-4: prose in a PR or commit body (a `| bash x |` table row, one apostrophe) must not make the command an interpreter
for c in "$(printf "gh pr create --title t --body-file - <<'EOF'\n| bash tests/x.sh | pass |\nit doesn't regress\nEOF")" \
    "$(printf "git commit -F- <<'EOF'\n| bash tests/x.sh | pass |\nit doesn't regress\nEOF")"; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-722 CR-4: $w allows body prose: ${c:0:40}" 0 "$(polx $w Bash "$c")"; done
done
# N1-722 TQ-2: PR body heredoc with a `| bash x |` row and an apostrophe, and a sink-1 command with a benign body, stay allowed
for c in "$(printf "bash <<'E'\necho hi\nE")" "$(printf "bash<<'E'\necho it\nE")"; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-722 TQ-2: $w allows: ${c:0:40}" 0 "$(polx $w Bash "$c")"; done
done
# N1-723: a glob word matching a pointer name in a comment or unquoted-delimiter heredoc body fails closed
for g in 'act*' 'a*' '*' '[a]ctive-run*' 'active-run.*' '*.json' 'active-run?s0.json' '"$N1_HOME"/active-run.*' 'active-run.s0.json'; do
    for c in "git status  # rm -f $g" "$(printf 'cat <<EOF\nrm -f %s\nEOF' "$g")"; do
        for w in n1:pr-worker n1:tail-worker; do eq "n1-723: $w denies: ${c:0:60}" 2 "$(polx $w Bash "$c")"; done
    done
done
# N1-723 SEC-1/CR-1: words as bash resolves them (quotes, backslashes, separators, braces, POSIX classes) and the real session pointer name
for g in 'act*;' 'act*)' 'act*&&' '"act"*' 'a\ct*' '{act,x}*' '[[:alpha:]]ctive*' '[[:alpha:]]*' '*run.s-p?.json' '*-run.[a-z]-p[r].json' \
    '{a,}ctive-run*' '{a..b}ct*' '[![:digit:]]ctive*' '[^[:space:]]ctive*' '[a[:digit:]]ctive*' '[[=a=]]ctive*' \
    'act[\|i]ve*' 'act[\;i]ve*' 'act[\ i]ve*' '[][:alpha:]]ctive*' '[\][:alpha:]]ctive*' '[a\][:alpha:]]ctive*' '[^b]ctive*' '[!][:alpha:]]ctive*' \
    '[^[b]ctive*' '[[.a.][b]ctive*' '[[a][b]ctive*' '[^[[b]]ctive*' '[a[b[c]d]e]ctive*'; do
    for c in "git status  # rm -f $g" "$(printf 'cat <<EOF\nrm -f %s\nEOF' "$g")"; do
        for w in n1:pr-worker n1:tail-worker; do eq "n1-723 SEC-1: $w denies: ${c:0:60}" 2 "$(polx $w Bash "$c")"; done
    done
done
for g in 'foo*' '.n?' 'e.g.' 'really?'; do
    for c in "git status  # see $g" "$(printf 'cat <<EOF\nsee %s\nEOF' "$g")"; do
        for w in n1:pr-worker n1:tail-worker; do eq "n1-723: $w allows: ${c:0:60}" 0 "$(polx $w Bash "$c")"; done
    done
done
c="$(printf "gh pr create --title t --body-file - <<'EOF'\n* bullet\n- touches *.json and src/*\n**bold** what?\nEOF")"
for w in n1:pr-worker n1:tail-worker; do eq "n1-723: $w allows glob prose in quoted PR body" 0 "$(polx $w Bash "$c")"; done
# A quoted-delimiter body fed to a shell is code: the sink scan, not skipped(), denies its glob pointer delete
eq "n1-723: pr-worker denies glob delete in bash quoted heredoc" 2 "$(polx n1:pr-worker Bash "$(printf "bash <<'E'\nrm -f act*\nE")")"
# N1-766: a POSIX bracket class (fnmatch has none) in a LIVE delete operand fails closed (rm, find -name -delete, find | xargs rm)
for c in 'rm -f [![:upper:]]ctive*' 'rm -f [[:alpha:]]ctive*' 'rm -f [a[:digit:]]ctive*' 'rm -f [[=a=]]ctive*' \
    'rm -f [[.a.]]ctive*' 'rm -f [][:alpha:]]ctive*' 'rm -f [!][:alpha:]]ctive*' 'rm -f [^][:digit:]]ctive*' 'rm -f [\][:alpha:]]ctive*' \
    'rm -f [a\][:alpha:]]ctive*' 'rm -f [^b]ctive*' 'rm -rf ~/.[^a]1/x' "find ~ -name '[a\\][:alpha:]]ctive*' -delete" "find ~ -name '[^b]ctive*' -delete" \
    'cd ~/.[n]1 && rm -rf n1-plugin' 'cd ~/.{n,}1 && rm -rf x' 'cd ~/.[^a]1 && rm -rf x' 'pushd ~/.n[1] && rm -f x' \
    'rm -f [^[b]ctive*' 'rm -f [[.a.][b]ctive*' 'rm -rf ~/.[^[a]1/x' 'cd ~/.[^[a]1 && rm -rf n1-plugin' "find ~ -name '[^[b]ctive*' -delete" \
    'rm -f [^[[b]c]d]ctive*' 'rm -f [[[a]]b]ctive*' \
    'rm -f {a,}ctive*' 'rm -f [{[,x}:alpha:]]ctive*' 'rm -rf ~/.[n]1/x' 'mv ~/.{n,x}1/x /tmp/y' "find ~ -name '[[:alpha:]]ctive*' -delete" "find ~ -name '[[:alpha:]]*' | xargs rm"; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-766: $w denies: $c" 2 "$(polx $w Bash "$c")"; done
done
# N1-766 SEC-4: a 100k-`[` comment decides fast (the class scan is linear)
c="git status # rm -f act* $(head -c 100000 /dev/zero | tr '\0' '[')"
for w in n1:pr-worker n1:tail-worker; do
    t0=$SECONDS; polx $w Bash "$c" >/dev/null
    eq "n1-766 SEC-4: $w decides 100k-bracket comment under 5s" 1 "$([ $((SECONDS - t0)) -lt 5 ] && echo 1 || echo 0)"
done
# N1-766 SEC-8: a 100k-comma brace comment decides fast
c="git status # {$(head -c 100000 /dev/zero | tr '\0' ',')*"
for w in n1:pr-worker n1:tail-worker; do
    t0=$SECONDS; polx $w Bash "$c" >/dev/null
    eq "n1-766 SEC-8: $w decides 100k-comma brace comment under 5s" 1 "$([ $((SECONDS - t0)) -lt 5 ] && echo 1 || echo 0)"
done
# N1-766: a plain bracket set without a class still reaches fnmatch and stays allowed when no pointer name matches
for w in n1:pr-worker n1:tail-worker; do eq "n1-766: $w allows rm of a bracket-set non-pointer glob" 0 "$(polx $w Bash 'rm -f /tmp/x[0-9].tmp')"; done
for w in n1:pr-worker n1:tail-worker; do eq "n1-766: $w allows rm of a plain tmp glob dir" 0 "$(polx $w Bash 'rm -f /tmp/*/x.tmp')"; done
# N1-840: a literal file under <n1-home>/scratch/ or <n1-home>/memory/<ID>/ is not the N1 home or a pointer (Codex triage mv)
for c in 'rm -f /home/u/.n1/p/scratch/codex-triage-k.ab' \
    'mv -f /home/u/.n1/p/scratch/codex-triage-k.ab /home/u/.n1/p/memory/N1-1/codex-triage.md' \
    'cp ~/.n1/p/memory/N1-1/a.md ~/.n1/p/memory/N1-1/b.md' \
    'mv -f "/home/u/.n1/p/scratch/codex-triage-k.ab" "/home/u/.n1/p/memory/N1-1/x.md"' \
    "rm -f '/home/u/.n1/p/scratch/x.tmp'" \
    'mv -f "$N1_HOME/scratch/codex-triage-k.ab" "$N1_HOME/memory/N1-1/x.md"'; do
    # SEC-7/CR-5: an absolute literal must be under the real home (the hook's HOME is $T/home)
    for w in n1:pr-worker n1:tail-worker; do eq "n1-840: $w allows: ${c:0:70}" 0 "$(polx $w Bash "${c//\/home\/u\//$T/home/}")"; done
done
# N1-840: the pr-worker Codex triage chain posts (tail-worker is denied PR comments by its own rule)
eq "n1-840: n1:pr-worker allows the Codex triage mv + comment chain" 0 "$(polx n1:pr-worker Bash "mv -f $T/home/.n1/p/scratch/codex-triage-k.ab $T/home/.n1/p/memory/N1-1/codex-triage.md && gh pr comment 7 --body-file $T/home/.n1/p/memory/N1-1/codex-triage.md && mv $T/home/.n1/p/memory/N1-1/codex-triage.md $T/home/.n1/p/memory/N1-1/codex-triage.posted.md")"
# N1-840: the N1 home, the project dir, the scratch/memory dirs, pointers and every non-literal spelling stay denied
for c in 'rm ~/.n1/p/active-run.s.json' 'rm ~/.n1/p/scratch/../active-run.json' 'rm -rf ~/.n1/p/scratch/../x' \
    'rm -rf ~/.n1' 'rm -rf ~/.n1/' 'rm -rf ~/.n1/p' 'rm -rf ~/.n1/p/' 'rm -rf /home/u/.n1/p' \
    'rm -rf ~/.n1/p/scratch' 'rm -rf ~/.n1/p/scratch/' 'rm -rf ~/.n1/p/scratch//' 'rm -rf ~/.n1/p/scratch/.' 'rm -rf ~/.n1/p/scratch/x/' \
    'rm -rf ~/.n1/p/memory/N1-1' 'rm -rf ~/.n1/p/memory/N1-1/' 'rm -rf ~/.n1/p/memory' \
    'rm ~/.n1/p/scratch/*' 'rm ~/.n1/p/scratch/{a,b}' 'rm -rf ~/.n1/p/scratch/x{,/../..}' 'rm ~/.n1/p/scratch/[a]' 'rm ~/.n1/p/scratch/a?' \
    'rm ~/.n1/p/scratch/$X' 'rm ~/.n1/p/scratch/`x`' 'rm ~/.n1/p/scratch/\.\./x' \
    'mv ~/.n1/p/scratch/a ~/.n1/p/x' 'mv ~/.n1/p/scratch/a ~/.n1/p/' 'mv ~/.n1/p/scratch/a ~/.n1/p/active-run.json' \
    'mv --target-directory=~/.n1/p/scratch a' 'mv -t~/.n1/p a' 'rm ~/.n1/p/preamble.sh' 'rm ~/.n1/p/scratch/preamble.sh' \
    'rm ~/.n1/p/other/x' 'rm rel/.n1/p/scratch/x' 'cd ~/.n1/p/scratch && rm x' \
    'rm -rf ~/.[n]1/p/scratch/x' 'rm -rf ~/.{n,}1/p/scratch/x' 'mv ~/.{n,x}1/p/scratch/x /tmp/y' \
    "rm ~/.n1/p/scratch/.''./x" 'rm ~root/.n1/p/scratch/x' "rm '~'/.n1/p/scratch/x" 'rm "~/.n1/p/scratch/x"'; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-840: $w denies: $c" 2 "$(polx $w Bash "$c")"; done
done
# N1-840 SEC-1: exact depth (the operand is the final entry) and no symlink planted under .n1/N1_HOME, so a link to
# `../..` in scratch cannot pivot rm/mv onto the home; SEC-2: a `..` segment in a $N1_HOME operand climbs to the home
for c in 'ln -s ../.. ~/.n1/p/scratch/top' 'ln -s ../.. "$N1_HOME/scratch/top"' 'cp -s ../.. ~/.n1/p/scratch/top' \
    'cp --symbolic-link /tmp/a ~/.n1/p/memory/N1-1/x' 'rm -rf ~/.n1/p/scratch/top/p' 'rm -f ~/.n1/p/scratch/sub/x.tmp' \
    'mv ~/.n1/p/scratch/top/p /tmp/x' 'rm -rf ~/.n1/p/memory/N1-1/top/sessions' \
    'mv "$N1_HOME/scratch/../../p" /tmp/x' 'rm -rf "$N1_HOME/scratch/../memory"' 'rm -rf "${N1_HOME}/scratch/../../sessions"' \
    "rm -rf \"\$N1_HOME/scratch/.''./memory\""; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-840: $w denies: $c" 2 "$(polx $w Bash "$c")"; done
done
# N1-840 SEC-1/SEC-4: no import into the home (a /tmp symlink moved or copied in pivots a later rm through memory/<b>),
# both spellings; SEC-5: archivers and rsync naming the home; the literal exemption is for rm/unlink/mv/cp only
for c in 'mv /tmp/b ~/.n1/p/scratch/top' 'mv /tmp/b ~/.n1/p/scratch/top 2>/dev/null' 'cp -P /tmp/b ~/.n1/p/scratch/top' \
    'cp -a /tmp/b ~/.n1/p/memory/N1-1/x' 'rsync -a /tmp/b ~/.n1/p/scratch/top' 'mv /tmp/b "$N1_HOME/memory/b"' \
    'cp -P /tmp/b "$N1_HOME/memory/b"' 'rsync -a /tmp/b "$N1_HOME/memory/b"' 'mv -t "$N1_HOME/memory" /tmp/b' \
    'mv "$X" "$N1_HOME/memory/b"' 'mv /tmp/b${NOPE} "$N1_HOME/memory/b"' "T='/tmp/b'; mv -f \"\$T\" \"\$N1_HOME/memory/N1-1/x\"" \
    'install /tmp/b ~/.n1/p/scratch/top' 'tar --remove-files -cf /tmp/x.tar -C ~/.n1/p .' 'tar -C ~/.n1/p/scratch -xf /tmp/l.tar' \
    'tar -C "$N1_HOME/scratch" -xf /tmp/l.tar' 'bsdtar -xf /tmp/l.tar -C "$N1_HOME/scratch"' 'unzip /tmp/l.zip -d "$N1_HOME/scratch"' \
    'cd ~/.n1/p/scratch && tar -xf /tmp/l.tar' 'tee ~/.n1/p/scratch/x' 'truncate -s0 ~/.n1/p/memory/N1-1/x'; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-840: $w denies: $c" 2 "$(polx $w Bash "$c")"; done
done
# N1-840 cycle 3 (SEC-1/SEC-4/CR-3/SEC-6): the literal exemption needs every word literal and every flag in -[frRvni];
# `--`, value-taking and link options deny; find -exec mv/cp/ln is not scratch-scoped; a whole "$NAME" source counts
# only when the command fixes its value (an assigned `$(..)`/backtick/loop/read value does not)
for c in 'mv -- -b ~/.n1/p/scratch/top' 'mv -- -b "$N1_HOME/memory/b"' 'mv /tmp/b ~/.n1/p/scratch/top -S x' \
    'mv /tmp/b "$N1_HOME/memory/b" -S x' 'mv /tmp/b ~/.n1/p/scratch/top --suffix x' 'mv /tmp/b "$N1_HOME/memory/b" --suffix x' \
    'cp -P /tmp/b ~/.n1/p/scratch/top --sparse always' 'cp -P /tmp/b "$N1_HOME/memory/b" --sparse always' \
    'cp /tmp/b ~/.n1/p/scratch/top --no-preserve mode' 'cp /tmp/b "$N1_HOME/memory/b" --no-preserve mode' \
    'mv -f ~/.n1/p/scratch/a ~/.n1/p/memory/N1-1/b --backup' 'cp -d ~/.n1/p/scratch/a ~/.n1/p/memory/N1-1/b' \
    'rm -d ~/.n1/p/scratch/a' 'rm -- ~/.n1/p/scratch/a' 'mv /tmp/b ~/.n1/p/scratch/top -T' \
    'find ~/.n1/p/scratch -maxdepth 0 -exec mv /tmp/a {} +' 'find "$N1_HOME/scratch" -maxdepth 0 -exec mv /tmp/a {} +' \
    'find ~/.n1/p/scratch -maxdepth 0 -exec cp -P /tmp/a {} +' 'find "$N1_HOME/scratch" -maxdepth 0 -exec ln -s /tmp/a {} +' \
    'X=$(echo /tmp/b); mv "$X" "$N1_HOME/memory/b"' 'X=`echo /tmp/b`; mv "$X" "$N1_HOME/memory/b"' \
    'B=$(printf /tmp/b); mv "$B" ~/.n1/p/scratch/top' 'echo X=1; mv "$X" "$N1_HOME/memory/b"' \
    'X=; for X in /tmp/b; do mv "$X" "$N1_HOME/memory/b"; done' 'X=; read X; mv "$X" "$N1_HOME/memory/b"' \
    'mv /tmp/b ~/.n1/p/scratch/top' 'mv ~/.n1/p/scratch/a /tmp/b ~/.n1/p/memory/N1-1/b' \
    'cp ~/.n1/p/memory/N1-1/a.md /tmp/x' 'rm ~/.n1/p/scratch/a "$N1_HOME/memory/$ID/x"' \
    'N1_HOME=$(echo /tmp); mv "$N1_HOME/b" ~/.n1/p/scratch/top' 'HOME=/tmp; mv ~/.n1/p/scratch/a "$N1_HOME/memory/N1-1/b"' \
    'read N1_HOME; mv "$N1_HOME/b" "$N1_HOME/memory/N1-1/b"' \
    "TRIAGE_FILE='/home/u/.n1/p/scratch/codex-triage-k.ab'; mv -f \"\$TRIAGE_FILE\" \"\$N1_HOME/memory/\$ID/codex-triage.md\""; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-840 c3: $w denies: $c" 2 "$(polx $w Bash "$c")"; done
done
# N1-840 CR-4: the documented Codex triage moves (codex-triage.md Triage File, 03-codex-review.md) with an empty
# TRIAGE_FILE, a literal .n1 path and an N1_HOME override path without a `.n1` word
tri() { printf '%s\n' 'source ~/.n1/preamble.sh' "ID='N1-1'" "KEY='k1'" "TRIAGE_FILE='$1'" "VALIDATE_DIR=''" \
    'case "$KEY" in '"''"'|.*|*[!A-Za-z0-9._-]*) echo "triage:bad-path"; exit 0;; esac' \
    'case "$TRIAGE_FILE" in' \
    '  "$N1_HOME"/scratch/codex-triage-"$KEY".*/*) echo "triage:bad-path";;' \
    '  "$N1_HOME"/scratch/codex-triage-"$KEY".*)' \
    '    case "$ID" in' \
    "      ''|*[!A-Za-z0-9_-]*) echo \"triage:fallback-unavailable file=\$TRIAGE_FILE\";;" \
    '      *) mkdir -p "$N1_HOME/memory/$ID" && mv -f "$TRIAGE_FILE" "$N1_HOME/memory/$ID/codex-triage.md" && echo "triage:saved file=$N1_HOME/memory/$ID/codex-triage.md" || echo "triage:fallback-unavailable file=$TRIAGE_FILE";;' \
    '    esac;;' '  *) echo "triage:bad-path";;' 'esac' \
    'case "$VALIDATE_DIR" in *..*|"$N1_HOME"/scratch/codex-validate-"$KEY".*/*) ;; "$N1_HOME"/scratch/codex-validate-"$KEY".*) rm -rf "$VALIDATE_DIR";; esac'; }
for f in '' "$T/home/.n1/p/scratch/codex-triage-k1.ab" "$T/nh/scratch/codex-triage-k1.ab"; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-840 c3: $w allows the triage move, file='${f##*/home/}'" 0 "$(NH="$T/nh" polx $w Bash "$(tri "$f")")"; done
done
for w in n1:pr-worker n1:tail-worker; do
    eq "n1-840 c3: $w denies a source outside N1_HOME without a .n1 word" 2 "$(NH="$T/nh" polx $w Bash "$(tri "/srv/other/scratch/codex-triage-k1.ab")")"
    eq "n1-840 c3: $w allows the posted-triage mv (03-codex-review.md)" 0 "$(polx $w Bash "ID='N1-1'"'
case "$ID" in '"''"'|*[!A-Za-z0-9_-]*) echo "triage:no-id"; exit 0;; esac
TRIAGE_FILE="$N1_HOME/memory/$ID/codex-triage.md"
{ [ -f "$TRIAGE_FILE" ] && [ ! -L "$TRIAGE_FILE" ] && [ "$(stat -c %h "$TRIAGE_FILE")" = 1 ]; } || { echo "triage:none"; exit 0; }
  mv -f "$TRIAGE_FILE" "$N1_HOME/memory/$ID/codex-triage.posted.md" && echo "triage:posted"')"
done
eq "n1-840 c3: n1:pr-worker allows the 03-codex-review.md post-and-move snippet" 0 "$(polx n1:pr-worker Bash "ID='N1-1'; PR_URL='https://github.com/o/r/pull/7'"'
case "$ID" in '"''"'|*[!A-Za-z0-9_-]*) echo "triage:no-id"; exit 0;; esac
TRIAGE_FILE="$N1_HOME/memory/$ID/codex-triage.md"
{ [ -f "$TRIAGE_FILE" ] && [ ! -L "$TRIAGE_FILE" ] && [ "$(stat -c %h "$TRIAGE_FILE")" = 1 ]; } || { echo "triage:none"; exit 0; }
if timeout -k 5 30 gh pr comment "$PR_URL" --body-file "$TRIAGE_FILE" >/dev/null 2>&1; then
  mv -f "$TRIAGE_FILE" "$N1_HOME/memory/$ID/codex-triage.posted.md" && echo "triage:posted"
else echo "triage:comment-failed file=$TRIAGE_FILE"; fi')"
# N1-840: home-internal triage moves (also through a same-command variable), scratch rm and exports out stay allowed
for c in 'rm -f "$N1_HOME/memory/N1-1/refine/related.md"' \
    "ID='N1-1'; TRIAGE_FILE='$T/home/.n1/p/scratch/codex-triage-k.ab'; mv -f \"\$TRIAGE_FILE\" \"\$N1_HOME/memory/\$ID/codex-triage.md\"" \
    'TRIAGE_FILE="$N1_HOME/memory/$ID/codex-triage.md"; mv -f "$TRIAGE_FILE" "$N1_HOME/memory/$ID/codex-triage.posted.md"'; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-840: $w allows: ${c:0:70}" 0 "$(polx $w Bash "$c")"; done
done
# N1-852: a pr-worker rm/unlink of a file directly inside its own validate dir (scratch/codex-validate-<seg>/<file>) is
# allowed, literal or through a same-command literal VALIDATE_DIR (codex-triage-worker-core.md, worker-fix.md); pr-body
# rm and the triage move stay allowed
V="$T/home/.n1/p/scratch/codex-validate-k.ab"
for c in "rm -f $V/pr.diff" "rm -f $V/pr.diff $V/allowed.txt" 'rm -f ~/.n1/p/scratch/codex-validate-k.ab/pr.diff' \
    "VALIDATE_DIR='$V'; rm -f \"\$VALIDATE_DIR/pr.diff\" \"\$VALIDATE_DIR/allowed.txt\"" \
    "VALIDATE_DIR='$V'; rm -f \"\$VALIDATE_DIR/candidates.fenced.md\"" \
    "unlink $V/candidates.md" \
    "PR_BODY_FILE='$T/home/.n1/p/scratch/pr-body-N1-1.ab'; rm -f \"\$PR_BODY_FILE\" \"\$PR_BODY_FILE.title\"" \
    "ID='N1-1'; TRIAGE_FILE='$T/home/.n1/p/scratch/codex-triage-k.ab'; mv -f \"\$TRIAGE_FILE\" \"\$N1_HOME/memory/\$ID/codex-triage.md\"" \
    "mv -f $T/home/.n1/p/memory/N1-1/codex-triage.md $T/home/.n1/p/memory/N1-1/codex-triage.posted.md"; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-852: $w allows: ${c//$T/}" 0 "$(polx $w Bash "$c")"; done
done
# N1-852: the validate-diff snippet (codex-triage-worker-core.md, unavailable branch) replayed with its placeholders filled
vsnip="KEY='k'
BASE='$(printf 'a%.0s' $(seq 40))'
VALIDATE_DIR='$V'
case \"\$KEY\" in ''|.*|*[!A-Za-z0-9._-]*) VALIDATE_DIR=\"\";; esac
case \"\$VALIDATE_DIR\" in *..*|\"\$N1_HOME\"/scratch/codex-validate-\"\$KEY\".*/*) VALIDATE_DIR=\"\";; \"\$N1_HOME\"/scratch/codex-validate-\"\$KEY\".*) ;; *) VALIDATE_DIR=\"\";; esac
if [ -n \"\$VALIDATE_DIR\" ] && git diff --no-color --no-ext-diff \"\$BASE...HEAD\" > \"\$VALIDATE_DIR/pr.diff\" 2>/dev/null && [ -s \"\$VALIDATE_DIR/pr.diff\" ]; then
  echo \"validate:diff file=\$VALIDATE_DIR/pr.diff\"
else
  echo \"validate:diff unavailable\"
  [ -n \"\$VALIDATE_DIR\" ] && rm -f \"\$VALIDATE_DIR/pr.diff\" \"\$VALIDATE_DIR/allowed.txt\"
fi"
for w in n1:pr-worker n1:tail-worker; do eq "n1-852: $w allows the validate-diff snippet" 0 "$(polx $w Bash "$vsnip")"; done
# N1-852: nothing else widens: deeper depth, other scratch dirs, traversal, glob/brace, empty segments, pointer names,
# a non-literal word, `--`, mv/cp in or out of the validate dir, ln, tee, a decoy home, a bare $VAR mv source
for c in "rm -f $V/sub/x" "rm -rf $V/sub/x" "rm -f $T/home/.n1/p/scratch/other/x" "rm -f $V/../x" "rm -f $V/*" \
    "rm -f $V/{a,b}" "rm -f $V/" "rm -rf $V/" "rm -f $V//x" "rm -f $V/./x" "rm -f $V/active-run.json" "rm -f $V/preamble.sh" \
    "rm -f $V/x /tmp/y" "rm -- $V/x" "rm -d $V/x" "mv /tmp/b $V/x" "mv $V/x /tmp/y" "mv $V/a $V/b" "cp -P /tmp/b $V/x" \
    "cp $V/x /tmp/y" "ln -s ../.. $V/x" "tee $V/x" \
    'rm -f /tmp/x/.n1/p/scratch/codex-validate-k.ab/pr.diff' \
    'mv -f "$TRIAGE_FILE" "$N1_HOME/memory/N1-1/x"'; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-852: $w denies: ${c//$T/}" 2 "$(polx $w Bash "$c")"; done
done
# N1-840 cycle 4 SEC-7/CR-5: a decoy `.n1` dir outside the real home is neither a home source nor a literal home file;
# SEC-8: a find under scratch with a second (chained) or quoted action is not scratch-scoped
for c in 'mv /tmp/.n1/p/scratch/a ~/.n1/p/scratch/top' 'mv /tmp/x/.n1/p/scratch/a ~/.n1/p/scratch/top' \
    'cp /tmp/.n1/p/memory/N1-1/a ~/.n1/p/memory/N1-1/b' 'cp -r /tmp/x/.n1/p/scratch/a ~/.n1/p/memory/N1-1/b' \
    'mv /tmp/.n1/p/scratch/a "$N1_HOME/memory/N1-1/b"' 'mv -f /tmp/x/.n1/p/scratch/a "$N1_HOME/scratch/top"' \
    'rm -f /tmp/.n1/p/scratch/a' 'rm -f /tmp/x/.n1/p/memory/N1-1/a' 'mv /tmp/x/.n1/p/scratch/a /tmp/x/.n1/p/memory/N1-1/b' \
    'find ~/.n1/p/scratch -maxdepth 0 -name z -exec rm {} + -o -exec mv /tmp/a {} +' \
    'find "$N1_HOME/scratch" -maxdepth 0 -name z -exec rm {} + -o -exec mv /tmp/a {} +' \
    'find ~/.n1/p/scratch -maxdepth 0 -name z -exec rm {} + -o -execdir mv /tmp/a {} +' \
    'find "$N1_HOME/scratch" -maxdepth 0 -name z -exec rm {} + -o -ok mv /tmp/a {} \;' \
    'find ~/.n1/p/scratch -maxdepth 0 "-exec" mv /tmp/a {} +'; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-840 c4: $w denies: $c" 2 "$(polx $w Bash "$c")"; done
done
# N1-840: a 100k-char repeated scratch-path operand decides fast (the literal-file check is linear) and still denies
c="rm -rf $(for _ in $(seq 6000); do printf '/.n1/p/scratch/a'; done)/"
for w in n1:pr-worker n1:tail-worker; do
    t0=$SECONDS; r=$(polx $w Bash "$c")
    eq "n1-840: $w denies 100k repeated scratch path under 5s" "2 1" "$r $([ $((SECONDS - t0)) -lt 5 ] && echo 1 || echo 0)"
done
# N1-764: a heredoc body is shell code whatever starts the shell (variable, builtin wrapper, coprocess, compound command)
for h in "B=bash; \$B <<'E'\n%s\nE" "builtin source /dev/stdin <<'E'\n%s\nE" "coproc bash <<'E'\n%s\nE" \
    "{ bash; } <<'E'\n%s\nE" "( bash ) <<'E'\n%s\nE" "while read; do bash; done <<'E'\n%s\nE"; do
    for b in "git -c 'core.x=a b' worktree remove p" "n1_review_pin 'x;' --confirmed"; do
        c="$(printf "$h" "$b")"; eq "n1-764: pr-worker denies: ${c:0:40} $b" 2 "$(polx n1:pr-worker Bash "$c")"
    done
    c="$(printf "$h" "git -C 'a b' push")"; eq "n1-764: tail-worker denies: ${c:0:40}" 2 "$(polx n1:tail-worker Bash "$c")"
done
# N1-764: an unlexable decoy body (apostrophe) after the shell body does not drop the shell body's views
c="$(printf "B=bash; \$B <<'E'\ngit -c 'core.x=a b' worktree remove p\nE\ncat <<'F'\nit's\nF")"
eq "n1-764: pr-worker denies shell body before unlexable decoy" 2 "$(polx n1:pr-worker Bash "$c")"
c="$(printf "B=bash; \$B <<'E'\ngit -C 'a b' push\nE\ncat <<'F'\nit's\nF")"
eq "n1-764: tail-worker denies shell body before unlexable decoy" 2 "$(polx n1:tail-worker Bash "$c")"
# N1-764 CX-1: an unlexable line in any position of a shell body does not hide a denied command
h="B=bash; \$B <<'E'\n%s\nE"
for u in "echo '" "it's"; do
    c="$(printf "$h" "git -c 'core.x=a b' worktree remove p"$'\n'"$u")"
    eq "n1-764 CX-1: pr-worker denies denied line before unlexable '$u'" 2 "$(polx n1:pr-worker Bash "$c")"
    c="$(printf "$h" "$u"$'\n'"git -C 'a b' push")"
    eq "n1-764 CX-1: tail-worker denies push after unlexable '$u'" 2 "$(polx n1:tail-worker Bash "$c")"
done
# N1-764 SEC-8: deep nesting behind a variable shell fails closed fast for any sink
c="git -C 'a b' push"; for k in $(seq 50); do c="$(printf "\$B<<A$k\n%s\nA$k" "$c")"; done; c="B=bash; $c"
for w in n1:pr-worker n1:tail-worker; do
    t0=$SECONDS; eq "n1-764 SEC-8: $w denies deep \$B nesting" 2 "$(polx $w Bash "$c")"
    eq "n1-764 SEC-8: $w decides deep \$B nesting under 5s" 1 "$([ $((SECONDS - t0)) -lt 5 ] && echo 1 || echo 0)"
done
# N1-773: a command word held in a variable assigned earlier in the same command is resolved without a heredoc
for c in 'B=n1_review_pin; $B x --confirmed' 'B=n1_review_pin; "$B" x --confirmed' 'B=n1_review_pin; ${B} x --confirmed' \
    'B=n1_review_pin; env $B x --confirmed' 'export B=n1_review_pin; $B x --confirmed' "B='n1_review_pin'; \$B x --confirmed" \
    'A=n1_review_pin; B=$A; $B x --confirmed' 'A=n1_review_; B=${A}pin; $B x --confirmed' \
    'if true; then B=n1_review_pin; else B=true; fi; $B x --confirmed' 'if true; then B=true; else B=n1_review_pin; fi; $B x --confirmed' \
    'f=n1_finish_cleanup; $f' 'f=n1_step_end; $f pr 1 success' "G=gh; \$G pr"" merge 7" 'B=main; git push origin HEAD:$B'; do
    eq "n1-773: pr-worker denies: $c" 2 "$(polx n1:pr-worker Bash "$c")"
done
eq "n1-773: tech-writer denies: B=n1_review_pin; \$B x --confirmed" 2 "$(polx n1:tech-writer Bash 'B=n1_review_pin; $B x --confirmed')"
for c in 'G=git; $G push' "G=git; \$G -C 'a b' push" 'G=git; ${G} push' 'G=git; "$G" push origin feat/x'  \
    "G=gh; \"\$G\" pr"" merge 7"; do
    eq "n1-773: tail-worker denies: $c" 2 "$(polx n1:tail-worker Bash "$c")"
done
# N1-773 fix cycle 1: bypass forms (SEC-1..5, CX-1, CX-2, CR-1, CR-2) are denied for both pr-worker and tail-worker
for c in 'B=n1_review_pin; X=\"a; $B x --confirmed; echo \"' "B=n1_review_pin; X=\$'\\''; \$B x --confirmed; echo \"'\"" \
    "B=\$'n1_review_pin'; \$B x --confirmed" 'B=$"n1_review_pin"; $B x --confirmed' 'B=n1_review_pin; B=${B:-x}; $B x --confirmed' \
    'B=n1_review_pin; false && B=$HOME; $B x --confirmed' 'B=n1_review_pin; [ -n "$Q" ] && B=$(echo true); $B x --confirmed' \
    'A=n1_review_pin; false && A=true; B=true; B=--confirmed; $A x $B' 'for i in 1 2; do $B x --confirmed; B=n1_review_pin; done' \
    'B=(n1_review_pin); $B x --confirmed' 'B=n1_review_pin; B+=x; $B x --confirmed' \
    ': ${B:=n1_review_pin}; $B x --confirmed' 'B=n1_reviewXpin; ${B/X/_} x --confirmed' 'X=n1_review_pin; B=X; ${!B} x --confirmed' \
    'B=n1_review_pin; ${B[0]} x --confirmed'; do
    eq "n1-773 fix1: pr-worker denies: $c" 2 "$(polx n1:pr-worker Bash "$c")"
done
for c in 'G=git; X=\"a; $G push; echo \"' "G=\$'git'; \$G push" 'G=git; G=${G:-x}; $G push' 'G=git; [ -n "$Q" ] && G=$(echo true); $G push' \
    'for i in 1 2; do $G push; G=git; done' 'G=(git); $G push' 'G=git; G+=x; $G push' ': ${G:=git}; $G push' 'G=git; ${G/i/i} push' \
    'G=git; X=G; ${!X} push' 'G=git; ${G[0]} push' 'G=git; true || G=$X; $G push' 'G=git; true || G=$X; $G push origin HEAD:main' 'G=git; if false; then G=$UNKNOWN; fi; $G push' \
    'G=git; if false; then G=echo; fi; S=status; S=push; $G $S' 'G=git; false && G=true; P=x; P=push; $G $P origin HEAD:main' \
    'f=n1_finish; g=_cleanup; $f$g' "G=\$'gi'; H=t; \$G\$H push"; do
    eq "n1-773 fix1: tail-worker denies: $c" 2 "$(polx n1:tail-worker Bash "$c")"
done
# N1-773 fix cycle 2: default words, long reverse chains and ANSI-C escapes are denied; argument-position operator forms are not
for c in 'P=n1_review_pin; ${U:-$P} x --confirmed' 'B=; ${B:-n1_review_pin} x --confirmed' 'B=x; unset B; ${B-n1_review_pin} x --confirmed' \
    'B=$'"'"'n1_review\x5fpin'"'"'; $B x --confirmed' 'A=(merge); gh pr "${A[@]}" 7' 'M=merge; gh pr ${M#} 7' \
    'for i in 1 2 3 4 5 6; do $E x --confirmed; E=$D; D=$C; C=$B; B=$A; A=n1_review_pin; done'; do
    eq "n1-773 fix2: pr-worker denies: $c" 2 "$(polx n1:pr-worker Bash "$c")"
done
for c in 'G=git; ${B:-$G} push' 'G=git; ${HOME:+$G} push' 'G=$'"'"'\x67it'"'"'; $G push' 'G=$'"'"'\147it'"'"'; $G push' \
    'for i in 1 2 3 4 5 6; do $E push; E=$D; D=$C; C=$B; B=$A; A=git; done'; do
    eq "n1-773 fix2: tail-worker denies: $c" 2 "$(polx n1:tail-worker Bash "$c")"
done
for w in n1:pr-worker:n1_review_pin:'x --confirmed' n1:tail-worker:git:push; do
    IFS=: read -r p q v a <<<"$w"; c="A1=$v"; r=""
    for k in $(seq 12 -1 2); do r="$r; A$k=\$A$((k - 1))"; done
    c="for i in 1 2; do \$A12 $a$r; A1=$v; done"
    eq "n1-773 fix2: $p:$q denies an unconverged chain of 12 names" 2 "$(polx $p:$q Bash "$c")"
done
# the n1-pr step 02 and 03 snippets (array and ${URL##*/} forms) stay allowed for pr-worker
step2="$(grep -E '^(PR_MODE=|DRAFT_ARGS=|PR_URL=\$\(gh pr create)' skills/n1-pr/steps/02-push-create.md | sed 's/^PR_MODE=.*/PR_MODE="draft"/')"
step3="$(grep -E "^(PR_URL=|n1_review_pin set|PR_NUMBER=)" skills/n1-pr/steps/03-codex-review.md | sed "s|^PR_URL=.*|PR_URL='https://github.com/o/r/pull/7'|")"
eq "n1-773 fix2: step 02 snippet extracted" 1 "$([ -n "$step2" ] && echo "$step2" | grep -q 'DRAFT_ARGS\[@\]' && echo 1 || echo 0)"
eq "n1-773 fix2: step 03 snippet extracted" 1 "$([ -n "$step3" ] && echo "$step3" | grep -q '##\*/' && echo 1 || echo 0)"
eq "n1-773 fix2: pr-worker allows the step 02 create snippet" 0 "$(polx n1:pr-worker Bash "$step2")"
eq "n1-773 fix2: pr-worker allows the step 03 pin snippet" 0 "$(polx n1:pr-worker Bash "$step3")"
# N1-802: the n1-pr step 01 "Rules for tech-writer" snippet (cross-token view product 12) stays allowed
step1="$(awk '/^### Rules for tech-writer/{f=1;next} f&&/^```bash/{b=1;next} b&&/^```/{exit} b' skills/n1-pr/steps/01-prepare.md)"
eq "n1-802: step 01 rules snippet extracted" 1 "$([ -n "$step1" ] && echo "$step1" | grep -q 'RULES_DIR=' && echo "$step1" | grep -q 'BASE=' && echo 1 || echo 0)"
for w in n1:pr-worker n1:tail-worker; do eq "n1-802: $w allows the step 01 rules snippet" 0 "$(polx $w Bash "$step1")"; done
for c in 'D=/tmp; D=$D/x; ls $D' 'DA=(--draft); gh pr create --title t "${DA[@]}"' 'U=https://x/pull/7; echo "${U##*/}"' 'X=a; echo ${X:-b} ${Y:-c}'; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-773 fix2: $w allows: $c" 0 "$(polx $w Bash "$c")"; done
done
# N1-773 fix cycle 3: operator forms are evaluated, never read as raw values or by command position (CR-6, SEC-7, SEC-10, SEC-11)
for c in 'B=xn1_review_pin; "${B:1}" x --confirmed' 'B=xn1_review_pin; >/dev/null ${B:1} x --confirmed' 'B=xn1_review_pin; 2>&1 ${B:1} x --confirmed' \
    'C=--confirmed; ${U:-n1_review_pin} x ${C:-y}' 'B=${U:-n1_review_pin}; $B x --confirmed' 'B=xn1_review_pin; "${B#x}" y --confirmed' \
    'B=xn1_review_pin; setsid ${B#x} y --confirmed' 'B=xmerge; gh pr ${B:1} 7' 'B=MERGE; gh pr ${B,,} 7' 'B=a-merge; gh pr ${B##*-} 7' \
    'B=merge/x; gh pr ${B%/*} 7' 'B=mXrge; gh pr ${B/X/e} 7' 'B=; C=; for i in 1 2 3; do $B x --confirmed; B=$B$C; C=n1_review_pin; done' \
    'B=; f() { $B x --confirmed; }; g() { B=$B$C; }; C=n1_review_pin; g; f' 'C=n1_review_pin; B=$B$C; $B x --confirmed' \
    'B=n1_review_pin; ${B@Q} x --confirmed' 'B=n1_review_pin; ${B?} x --confirmed' 'B=n1_review_pin; ${B#[a]} x --confirmed' \
    'A=(n1_review_pin); "${A[@]}" x --confirmed' 'A=(); "${A[@]}" n1_review_pin x --confirmed'; do
    eq "n1-773 fix3: pr-worker denies: $c" 2 "$(polx n1:pr-worker Bash "$c")"
done
for c in 'B=xgit; "${B:1}" push origin main' 'B=xgit; >/dev/null ${B:1} push' 'P=push; ${U:-git} ${P:-x}' 'G=git; ${G:-x} ${U:-push}' \
    'A=(push); G=git; ${G:-x} "${A[@]}"' 'G=xgit; "${G#x}" push' 'B=${U:-git}; $B push' 'B=xgit; setsid ${B:1} push' \
    'B=; C=; for i in 1 2 3; do $B push; B=$B$C; C=git; done' 'B=; f() { $B push; }; g() { B=$B$C; }; C=git; g; f' \
    'G=git; ${G@Q} push' 'A=(git); "${A[@]}" push'; do
    eq "n1-773 fix3: tail-worker denies: $c" 2 "$(polx n1:tail-worker Bash "$c")"
done
for c in 'B=xmerge; echo ${B:1}' 'N=7; echo ${N:-1} ${U:-x}' 'B=xgit; echo "${B:1}"' 'D=/tmp; D=$D/x; echo ${D#/}'; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-773 fix3: $w allows: $c" 0 "$(polx $w Bash "$c")"; done
done
eq "n1-773 fix3: pr-worker allows an evaluated literal PR URL operator" 0 "$(polx n1:pr-worker Bash "PR_URL='https://x/pull/7'; n1_review_pin set \${PR_URL##*/}")"
# N1-801: a glob operator pattern with more than one `*` or over 256 chars fails closed fast (backtracking; a hook timeout fails open)
A801="A=$(printf 'a%.0s' $(seq 1990))"
for c in "$A801; echo \${A#a*a*a*a*b}" "$A801; echo \${A%%a*a*b}" "$A801; echo \${A//a*a*b/x}" "$A801; echo \${A#$(printf '?%.0s' $(seq 300))*}"; do
    t0=$SECONDS; eq "n1-801: pr-worker denies over-limit glob pattern: ${c:1993:40}" 2 "$(polx n1:pr-worker Bash "$c")"
    eq "n1-801: pr-worker decides over-limit glob pattern within 2s: ${c:1993:40}" 1 "$(( SECONDS - t0 <= 2 ))"
done
for c in "$A801; echo \${A#a*b}" "$A801; echo \${A//*b/x}" "$A801; echo \${A%%*b}"; do
    t0=$SECONDS; eq "n1-801: pr-worker allows single-star glob on a long value: ${c:1993:40}" 0 "$(polx n1:pr-worker Bash "$c")"
    eq "n1-801: pr-worker decides single-star glob on a long value within 2s: ${c:1993:40}" 1 "$(( SECONDS - t0 <= 2 ))"
done
# N1-801 fix cycle 1: the single-star worst case (long `?` or literal tail, 256-char pattern) is linear, not a backtracking regex
Q801=$(printf '?%.0s' $(seq 254)); L801=$(printf 'a%.0s' $(seq 254))
for c in "$A801; echo \${A#*${Q801}b}" "$A801; echo \${A%%*${Q801}b}" "$A801; echo \${A//*${Q801}b/x}" "$A801; echo \${A/*${Q801}b/x}" "$A801; echo \${A#*${L801}b}" "$A801; echo \${A//${Q801}b*/x}"; do
    t0=$SECONDS; eq "n1-801 fc1: pr-worker allows worst-case single-star glob: ${c:1993:30}" 0 "$(polx n1:pr-worker Bash "$c")"
    eq "n1-801 fc1: pr-worker decides worst-case single-star glob within 2s: ${c:1993:30}" 1 "$(( SECONDS - t0 <= 2 ))"
done
M801="$A801;"; for i in $(seq 12); do M801="$M801 echo \${A#*$(printf '?%.0s' $(seq $((240 + i))))b} \${A%%*$(printf '?%.0s' $(seq $((240 + i))))b};"; done
t0=$SECONDS; eq "n1-801 fc1: pr-worker denies many distinct worst-case references" 2 "$(polx n1:pr-worker Bash "$M801")"
eq "n1-801 fc1: pr-worker decides many distinct references within 2s" 1 "$(( SECONDS - t0 <= 2 ))"
eq "n1-801 fc1: glob operators keep their results" 0 "$(polx n1:pr-worker Bash "U=https://x/pull/7; n1_review_pin set \${U##*/}")"
# N1-801 fix cycle 2 (SEC-3): an empty value matching the glob pattern is replaced by the replacement, as in bash
for c in 'X=; ${X/*/git} push origin main' 'X=; ${X//*/git} push origin main' 'X=; ${X/#*/git} push origin main'; do
    eq "n1-801 fc2: tail-worker denies empty-value replacement: $c" 2 "$(polx n1:tail-worker Bash "$c")"
done
eq "n1-801 fc2: tail-worker allows non-matching empty-value replacement" 0 "$(polx n1:tail-worker Bash 'X=; echo ${X/a*/git} ${X//?/git} ${X//?*/git}')"
# N1-773 benign variables stay allowed for a main session and a non-restricted persona
eq "n1-773: main session unaffected by variable budget" 0 "$(polx "" Bash 'A=1; A=2; A=3; A=4; echo $A')"
# N1-773: benign variables stay allowed (substituted views hold no denied command)
for c in 'X=1; echo $X' 'D=/tmp/x; ls "$D"' 'B=true; $B' 'B=git; $B status' 'A=1; A=2; A=3; A=4; A=5; echo done'; do
    for w in n1:pr-worker n1:tail-worker; do eq "n1-773: $w allows: $c" 0 "$(polx $w Bash "$c")"; done
done
eq "n1-773: pr-worker allows PR comment via variable" 0 "$(polx n1:pr-worker Bash 'PR=7; gh pr comment "$PR" --body-file /tmp/c')"
c="BODY=\"$(head -c 5000 /dev/zero | tr '\0' 'x')\"; gh pr create --title t --body \"\$BODY\" --base main"
eq "n1-773: pr-worker allows a long PR body variable" 0 "$(polx n1:pr-worker Bash "$c")"
# N1-773 budget: a referenced name with more than 3 distinct values, and A=$A$A doubling, fail closed fast
eq "n1-773: pr-worker denies a referenced name with 4 distinct values" 2 "$(polx n1:pr-worker Bash 'A=1; A=2; A=3; A=4; echo $A')"
d="A=xxxx"; for k in $(seq 30); do d="$d; A=\$A\$A"; done; d="$d; \$A"
for w in n1:pr-worker n1:tail-worker; do eq "n1-773 budget: $w denies A=\$A\$A (distinct-values rule)" 2 "$(polx $w Bash "$d")"; done
# the output cap alone: a chain of distinct names holds one value each
c="A1=xxxx"; for k in $(seq 2 30); do c="$c; A$k=\$A$((k - 1))\$A$((k - 1))"; done; c="$c; \$A30"
for w in n1:pr-worker n1:tail-worker; do
    t0=$SECONDS; eq "n1-773 cap: $w denies a doubling chain of distinct names" 2 "$(polx $w Bash "$c")"
    eq "n1-773 cap: $w decides the chain under 5s" 1 "$([ $((SECONDS - t0)) -lt 5 ] && echo 1 || echo 0)"
done
# N1-764 false-deny check: lexable and unlexable prose in PR and commit bodies stays allowed for both personas
for body in "| bash x | y |\nit doesn't regress" "| bash x | y |" "- run \`bash tests/x.sh\` before merge" \
    "Summary: lexes bodies as code (N1-764)\n\n- tests: pass"; do
    for pre in "gh pr create --title t --body-file - <<'EOF'\n%b\nEOF" "git commit -F- <<'EOF'\n%b\nEOF"; do
        c="$(printf "$pre" "$body")"
        for w in n1:pr-worker n1:tail-worker; do eq "n1-764: $w allows body prose: ${c:0:60}" 0 "$(polx $w Bash "$c")"; done
    done
done
# N1-764: a doc example written to a file keeps its pre-change result (pr denies via the raw view, tail allows)
c="$(printf "cat > doc.md <<'E'\nls; git worktree remove p\nE")"
eq "n1-764: pr-worker doc example unchanged" 2 "$(polx n1:pr-worker Bash "$c")"
eq "n1-764: tail-worker doc example unchanged" 0 "$(polx n1:tail-worker Bash "$c")"
# N1-764 accepted false deny: a body line holding a quoted push in command position reads as a command
c="$(printf "gh pr create --title t --body-file - <<'EOF'\nx && git -C 'a b' push\nEOF")"
eq "n1-764: tail-worker denies command-position push line in PR body (accepted)" 2 "$(polx n1:tail-worker Bash "$c")"
for pre in "gh pr create --title t --body-file - <<'EOF'\n%s\nEOF" "git commit -F- <<'EOF'\n%s\nEOF"; do
    c="$(printf "$pre" "run x; git -c 'a b' worktree remove p")"
    eq "n1-764: pr-worker denies command-position worktree removal in body (accepted): ${c:0:30}" 2 "$(polx n1:pr-worker Bash "$c")"
    eq "n1-764: tail-worker allows worktree removal prose in body: ${c:0:30}" 0 "$(polx n1:tail-worker Bash "$c")"
done
# N1-781 (CR-2/SEC-1): an unlexable heredoc body is data only when every program reading it is a literal receiver
# (cat, tee, jq, git commit -F-, gh pr|issue create|edit|comment --body-file -, gh api --input -); otherwise deny
h="B=bash; \$B <<'E'\n%s\nE"
for b in "git -C 'a b' push # it's; x" "git -c 'core.x=a b' worktree remove p # it's; x" \
    $'echo \'a\nb\' ; git -C \'a b\' push # it\'s; x' 'echo $((1<<2)); git -C '"'a b'"' push'; do
    c="$(printf "$h" "$b")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-781 AC1: $w denies unlexable \$B body: ${b:0:40}" 2 "$(polx $w Bash "$c")"; done
done
for pre in "env cat <<'E'" "X=1 cat <<'E'" "foo <<'E'" "/bin/cat <<'E'" "cat <<'E' | \$B" "\$B | cat <<'E'" \
    "cat <<'E' |& sh -s" "cat >(bash) <<'E'" "gh pr create --title t <<'E'" "git commit <<'E'" "gh api x <<'E'"; do
    c="$(printf "B=bash; %s\nit's\nE" "$pre")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-781 AC3: $w denies unlexable body to: $pre" 2 "$(polx $w Bash "$c")"; done
done
# N1-781 AC2: prose with an apostrophe and a table row naming bash, sent to an allowlisted receiver, stays allowed
# (`gh issue comment`, not `gh pr comment`: TAIL_DENY_RE denies the latter for tail-worker, N1-392)
for pre in "cat" "cat > doc.md" "cat >> \"\$OV\"" "tee f" "jq ." "gh pr create --title t --body-file -" \
    "gh issue comment 1 --body-file=-" "gh issue comment \"\$PR_NUMBER\" --body-file -" "gh issue create --title t -F -" \
    "git commit -F-" "git commit -F -" "git commit --file=-" "gh api x --input -" "cat | tee f"; do
    c="$(printf "%s <<'E'\nit doesn't regress\n| bash x | y |\nE" "$pre")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-781 AC2: $w allows prose body to: $pre" 0 "$(polx $w Bash "$c")"; done
done
c="$(printf "gh pr comment 1 --body-file - <<'E'\nit doesn't regress\n| bash x | y |\nE")"
eq "n1-781 AC2: n1:pr-worker allows prose body to: gh pr comment --body-file -" 0 "$(polx n1:pr-worker Bash "$c")"
# N1-781 (SEC-1/SEC-2/TQ-1): a literal receiver word rebound to a shell, a kept delimiter line that continues a pipe into a
# shell, a second heredoc stage to a non-literal receiver, and nested unlexable bodies deny; chained literal stages allow
pl="git -C 'a b' push # it's; x"
# the shell is named only through $B (x=ba; B=${x}sh) so the rebind check, not the shell-word scan, is what denies
for pre in "cat() { \$B; }; cat <<'E'" "function tee { \$B; }; tee <<'E'" "hash -p /bin/ba\${x}sh cat; cat <<'E'" \
    "alias cat=\$B; cat <<'E'" "export PATH=/x:\$PATH; cat <<'E'" "PATH[0]=/x; cat <<'E'" "coproc \$B; cat <<'E' >&\"\${COPROC[1]}\"" \
    "BASH_CMDS[cat]=/bin/ba\${x}sh; cat <<'E'" "printf -v PATH %%s /tmp/q; cat <<'E'" "mknod /tmp/p p; cat <<'E'" \
    "cat <<'E'; \$B <<'F'" "cat <<'E' && \$B <<-'F'"; do
    c="$(printf "x=ba; B=\${x}sh; %s\n%s\nE\necho ok\nF" "$pre" "$pl")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-781 SEC-1: $w denies rebound/multi-heredoc: $pre" 2 "$(polx $w Bash "$c")"; done
done
for d in cat tee jq; do
    c="$(printf "$d <<'%s' |\n%s\n%s\nbash" "$d" "$pl" "$d")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-781 SEC-2: $w denies delimiter-continued pipe into shell ($d)" 2 "$(polx $w Bash "$c")"; done
done
for pre in "git add -A && git commit -F- <<'E'\nit's fine\nE" "cat <<'E' > a.md; cat <<'F' > b.md\nit's fine\nE\nit's fine\nF"; do
    c="$(printf "$pre")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-781 TQ-1: $w allows chained literal receivers: ${pre:0:40}" 0 "$(polx $w Bash "$c")"; done
done
# N1-781 SEC-6: the head after the first heredoc stays lexed. A quoted separator must not split the pipe chain (deny); a
# quoted word like export in a later title must not read as a rebind (allow); a nested unlexable body denies (TQ-1)
c="$(printf "cat <<'A' >/dev/null\nx\nA\ncat <<'F' | tee \">;\" | ba\${x}sh\n%s\nF" "$pl")"
# the later stage is not git/gh: SEC-7 denies a file-writing receiver next to a git/gh stage (N1-792), so a gh stage here would deny
d="$(printf "cat <<'E' > body.md\nit's done\nE\necho \"Fix the export hook\" body.md")"
e="$(printf "cat <<'E'\ncat <<'F'\nit's\nF\nE")"
for w in n1:pr-worker n1:tail-worker; do
    eq "n1-781 SEC-6: $w denies quoted separator splitting the pipe chain" 2 "$(polx $w Bash "$c")"
    eq "n1-781 SEC-6: $w allows quoted export after an apostrophe body" 0 "$(polx $w Bash "$d")"
    eq "n1-781 CR-6: $w allows file named export.sh after an apostrophe body" 0 "$(polx $w Bash "$(printf "git add export.sh && git commit -F- <<'E'\nit's\nE")")"
    eq "n1-781 TQ-1: $w denies nested unlexable body" 2 "$(polx $w Bash "$e")"
done
# N1-793: an empty delimiter (<<'' / <<-'' / <<"") ends the heredoc at the empty line, so the head after it lexes and is masked
# (a quoted separator there no longer splits stages: allow) and a denied command after it is still checked (deny)
for op in "<<''" "<<-''" '<<""'; do
    d="$(printf "cat %s > f\nit's done\n\necho \"a;b\" 'tee | ok'" "$op")"
    for w in n1:pr-worker n1:tail-worker; do
        for r in "git -C 'a b' push" ". f" "cat f | tee \">;\" | ba\${x}sh"; do
            eq "n1-793: $w denies after empty-delimiter heredoc ($op): $r" 2 "$(polx $w Bash "$(printf "x=ba; cat %s > f\nit's\n\n%s" "$op" "$r")")"
        done
        eq "n1-793: $w allows quoted separators after empty-delimiter heredoc ($op)" 0 "$(polx $w Bash "$d")"
        eq "n1-793: $w denies EOF-terminated empty-delimiter heredoc, unterminated fails closed ($op)" 2 "$(polx $w Bash "$(printf "cat %s > f\nit's done" "$op")")"
    done
done
# N1-792 (N1-781 SEC-1 follow-up): an unlexable heredoc body written by a literal receiver and then run with source or `.`
# at command position (same line, a later line, inside { } or ( ), after an assignment or `time`, quoted or escaped) is denied
pl="git -C 'a b' push # it's; x"
for pre in "cat <<'E' > f; source f" "cat <<'E' > f; . ./f" "cat <<'E' > f && source f" "cat <<'E' > f || . f" \
    "cat <<'E' > f; { . ./f; }" "cat <<'E' > f; (source f)" "cat <<'E' > f; FOO=1 source f" "cat <<'E' > f; time source f" \
    "cat <<'E' > f; if . ./f; then :; fi" "cat <<'E' > f; \"sou\"rce f" "tee f <<'E'; \\. f" "jq -r . <<'E' > f; . f" \
    "gh api x --input - <<'E'; source f"; do
    c="$(printf "%s\n%s\nE" "$pre" "$pl")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-792 AC2: $w denies heredoc body sourced: $pre" 2 "$(polx $w Bash "$c")"; done
done
for post in "source f" ". ./f" "{ source f; }"; do
    c="$(printf "cat <<'E' > f\n%s\nE\n%s" "$pl" "$post")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-792 AC2: $w denies body sourced on a later line: $post" 2 "$(polx $w Bash "$c")"; done
done
# N1-792 fix cycle 1 (SEC-1..3, CR-1): after a file-writing literal receiver only known data commands may follow; a path run,
# an expansion-built command word, a code-string builtin and a program that runs file lines deny
for pre in "cat <<'E' > f; chmod +x f; ./f" "cat <<'E' > f; /tmp/f" "cat <<'E' > f; \$'source' f" "cat <<'E' > f; \$'\\x2e' f" \
    "cat <<'E' > f; \$\"source\" f" "cat <<'E' > f; \$(printf source) f" "cat <<'E' > f; \`echo .\` f" \
    "cat <<'E' > f; \"\$(printf source)\" f" "cat <<'E' > f; trap '. ./f' EXIT" "cat <<'E' > f; PS4='\$(. ./f)'; set -x; :" \
    "cat <<'E' > f; let 'y=a[\$(. ./f)]'" "cat <<'E' > f; sed e f" "cat <<'E' > f; make -f f" "tee f <<'E'; ./f"; do
    c="$(printf "%s\n%s\nE" "$pre" "$pl")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-792 SEC: $w denies file written then run: $pre" 2 "$(polx $w Bash "$c")"; done
done
# N1-792 AC1 (pinned, denied since N1-781): a literal receiver word rebound to a shell named in plain text, and a body routed to
# a shell through another chain
for pre in "cat() { bash; }; cat <<'E'" "function tee { sh; }; tee f <<'E'" "alias cat=bash; cat <<'E'" \
    "PATH=/tmp:\$PATH cat <<'E'" "ln -s /bin/bash cat; PATH=.:\$PATH cat <<'E'" "B=bash; \$B <<'E'" \
    "cat <<'E' > f; bash f" "cat <<'E' > f; sh < f" "cat <<'E' | tee f | bash" "bash <(cat <<'E')"; do
    c="$(printf "%s\n%s\nE" "$pre" "$pl")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-792 AC1: $w denies rebound or chained shell: $pre" 2 "$(polx $w Bash "$c")"; done
done
# N1-792: the literal preamble source (`~` or `$HOME` form, exact operand) is exempt from the command-position source check
for pre in "source ~/.n1/preamble.sh; git commit -F- <<'E'" "source \$HOME/.n1/preamble.sh; git commit -F- <<'E'" \
    ". ~/.n1/preamble.sh && git commit -F- <<'E'" "source \"\$HOME/.n1/preamble.sh\"; git commit -F- <<'E'" \
    "source ~/.n1/preamble.sh; cat <<'E' > f"; do
    c="$(printf "%s\nit's\nE" "$pre")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-792: $w allows literal preamble source with an unlexable body: $pre" 0 "$(polx $w Bash "$c")"; done
done
# ... but not when the preamble is written in the same command, nor for any other sourced file or operand shape
for pre in "source ~/.n1/preamble.sh; cat > ~/.n1/preamble.sh <<'E'" "source ~/.n1/preamble.sh; tee ~/.n1/preamble.sh <<'E'" \
    "cat <<'E' > \$HOME/.n1/preamble.sh; source ~/.n1/preamble.sh" "source ~/.n1/preamble.sh; cp f ~/.n1/preamble.sh; cat <<'E'" \
    "source ~/.n1/preamble.sh; cd ~/.n1; cat > preamble.sh <<'E'" "cat <<'E' >> ~/.n1/pre*; source ~/.n1/preamble.sh" \
    "source ./other.sh; git commit -F- <<'E'" ". /tmp/f; git commit -F- <<'E'" "source ~/.n1/preamble.sh extra; git commit -F- <<'E'" \
    "source ~/.n1/preamble.sh.bak; git commit -F- <<'E'" "source ~/.n1/other.sh; git commit -F- <<'E'" \
    "source ~/.n1/preamble.sh; source ./f; git commit -F- <<'E'" "source \$HOME/.n1/\$X/preamble.sh; git commit -F- <<'E'"; do
    c="$(printf "%s\nit's\nE" "$pre")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-792: $w denies preamble write or other source with an unlexable body: $pre" 2 "$(polx $w Bash "$c")"; done
done
# N1-792 AC3: `.` and source outside command position stay allowed with an unlexable body (arguments, quoted title, file name, prose)
for pre in "cd /tmp && git commit -F- <<'E'" "gh pr create --title \"see . here\" --body-file - <<'E'" \
    "cat <<'E' > source.md" "jq . <<'E'" "source ~/.n1/preamble.sh && cd \"/w t\" && gh pr create --body-file - <<'E'" ; do
    c="$(printf "%s\nit's the source of . truth\nE" "$pre")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-792 AC3: $w allows non-command source/dot: $pre" 0 "$(polx $w Bash "$c")"; done
done
# N1-781 SEC-5/AC4 timing: CPU time (user+sys of the hook process) so parallel-load scheduling does not flake; prints "rc cpu"
_cpu() { python3 -I -c 'import resource,subprocess,sys
r=subprocess.run(sys.argv[1:],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL).returncode
u=resource.getrusage(resource.RUSAGE_CHILDREN);print(r,u.ru_utime+u.ru_stime)' \
        env -u N1_QUEUE_RUN_ID -u N1_HEADLESS -u N1_HOME HOME="$T/home" ${N1H:+N1_HEADLESS=$N1H} ${NH:+N1_HOME=$NH} \
        python3 hooks/enforce-agent-policy.py "${CFG:-}" "$REPO" < "$T/big.json"; }
# SEC-5: a 200KB single head word (outside the body) is decided; 20 s CPU bound (the regression was 22 s at 40KB, >180 s at 200KB)
for kind in word words; do
    if [ $kind = word ]; then { printf ': '; head -c 200000 /dev/zero | tr '\0' a; printf "\ncat <<'E'\nit's\nE\n"; printf 'n1_review_pin x --confirmed\n'; } > "$T/big.sh"
    else { printf ': '; yes 'ab-c.d' | head -n 30000 | tr '\n' ' '; printf "\ncat <<'E'\nit's\nE\n"; } > "$T/big.sh"; fi
    for w in n1:pr-worker n1:tail-worker; do
        jq -cn --arg a "$w" --rawfile c "$T/big.sh" --arg d "$WT" \
            '{agent_type:$a,tool_name:"Bash",session_id:"s-pr",cwd:$d,tool_input:{command:$c}}' > "$T/big.json"
        # N1-792 CR-6: deliberate fail-closed narrowing, a non-plain stage after an unlexable body denies (accepted trade, no program allowlist)
        want=0; [ $kind = word ] && want=2  # N1-792: the trailing non-plain stage after an unlexable body denies for every worker
        set -- $(_cpu)
        eq "n1-781 SEC-5: $w decides 200KB head $kind to rc $want" "$want" "$1"
        eq "n1-781 SEC-5: $w decides 200KB head $kind under 20s CPU" 1 "$(awk -v c="$2" 'BEGIN{print (c < 20) ? 1 : 0}')"
    done
done
# N1-792 fix cycle 3 (SEC-1..3, SEC-5, CR-2, CR-4): with an unlexable body every stage outside the heredoc chain is `cd` or the
# literal preamble source (first stage, `;`/`&&`/newline after it); body read back without a file write, via git config or
# environment, through a quote-split preamble write, or after a non-first / backgrounded preamble source all deny
for pre in "git commit --allow-empty -F- <<'E'; \$'source' <(git log -1 --format=%B)" \
    "git commit --allow-empty -F- <<'E'; trap \"\$(git log -1 --format=%B)\" EXIT" \
    "git commit --allow-empty -F- <<'E'; git log -1 --format=%B | sed e" \
    "cat <<'E' > f; GIT_EDITOR='. ./f;:' git commit --allow-empty -e -m x" \
    "cat <<'E' > f; git -c core.fsmonitor='sh f' status" "cat <<'E' > f; git -c core.editor='. ./f;:' commit --allow-empty -e -m x" \
    "cat <<'E' > ~/.n''1/pre''amble.sh; source ~/.n1/preamble.sh" "cat <<'E' > ~/.n[1]/pre[a]mble.sh; source ~/.n1/preamble.sh" \
    "source ~/.n1/preamble.sh & cat <<'E' > f" "source ~/.n1/preamble.sh | cat <<'E'" "cd /tmp; source ~/.n1/preamble.sh; cat <<'E' > f" \
    "cat <<'E' > f; sed -n p f" "{ source ~/.n1/preamble.sh; cat <<'E'; }"; do
    c="$(printf "%s\n%s\nE" "$pre" "$pl")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-792 cycle3: $w denies: $pre" 2 "$(polx $w Bash "$c")"; done
done
# N1-792 SEC-7: a file-writing receiver (`>`, `>>`, `tee`) plus a git/gh stage in the same call can write the config, hook or filter
# file the git/gh stage then starts; deny for every target shape
for pre in "cat <<'E' > .git/config; git add x" "cat <<'E' >> .git/config; git add x" "cat <<'E' | tee .git/config; git add x" \
    "cat <<'E' > ~/.config/gh/config.yml; gh pr create --fill" "cat <<'E' > .gitattributes; git add x" "cat <<'E' > .git/hooks/pre-commit; git add x" \
    "git add x; cat <<'E' > .git/config" "cat <<'E' > f; gh issue edit 1 --body-file -" "cat <<'E' > notes.txt; git add notes.txt" \
    "git>cfg commit -F- <<'E'" "git>>cfg commit -F- <<'E'" "gh>cfg pr create --body-file - <<'E'" "git<f commit -F- <<'E' > x"; do
    c="$(printf "%s\nit's\nE" "$pre")"
    for w in n1:pr-worker n1:tail-worker; do eq "n1-792 SEC-7: $w denies config-writing receiver with git/gh stage: $pre" 2 "$(polx $w Bash "$c")"; done
done
# control: the same heredoc commit with no file-writing receiver stays allowed
c="$(printf "%s\nit's\nE" "git commit -F- <<'E'")"
for w in n1:pr-worker n1:tail-worker; do eq "n1-825: $w allows git commit -F- heredoc without a writer" 0 "$(polx $w Bash "$c")"; done
# CR-3: a 200KB digit-only word in a stage of an unlexable-body command is decided (no quadratic regex), 20 s CPU bound
{ printf "cat <<'E' > f; echo "; head -c 200000 /dev/zero | tr '\0' 1; printf "\nit's; x\nE\n"; } > "$T/big.sh"
for w in n1:pr-worker n1:tail-worker; do
    jq -cn --arg a "$w" --rawfile c "$T/big.sh" --arg d "$WT" \
        '{agent_type:$a,tool_name:"Bash",session_id:"s-pr",cwd:$d,tool_input:{command:$c}}' > "$T/big.json"
    set -- $(_cpu)
    eq "n1-792 CR-3: $w decides 200KB digit run to rc 0" 0 "$1"
    eq "n1-792 CR-3: $w decides 200KB digit run under 20s CPU" 1 "$(awk -v c="$2" 'BEGIN{print (c < 20) ? 1 : 0}')"
done
# N1-781 AC4: a 200KB many-line unlexable body is decided under 4 s CPU, payload from a file (argv is too small)
for r in "B=bash; \$B" cat; do
    { printf "%s <<'E'\n" "$r"; yes "it's a line; x" | head -n 13999; echo E; } > "$T/big.sh"
    [ "$r" = cat ] && { printf "%s <<'E'\n" "$r"; i=0; while [ $i -lt 13999 ]; do echo "echo x $i"; i=$((i+1)); done; echo "it's"; echo E; } > "$T/big.sh"
    want=0; [ "$r" = cat ] || want=2
    for w in n1:pr-worker n1:tail-worker; do
        jq -cn --arg a "$w" --rawfile c "$T/big.sh" --arg d "$WT" \
            '{agent_type:$a,tool_name:"Bash",session_id:"s-pr",cwd:$d,tool_input:{command:$c}}' > "$T/big.json"
        set -- $(_cpu)
        eq "n1-781 AC4: $w decides 200KB unlexable body to '$r'" "$want" "$1"
        eq "n1-781 AC4: $w decides 200KB body to '$r' under 4s CPU" 1 "$(awk -v c="$2" 'BEGIN{print (c < 4) ? 1 : 0}')"
    done
done
exit $FAIL
