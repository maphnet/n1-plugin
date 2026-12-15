#!/usr/bin/env bash
# N1-809: .exe shell names (bash.exe, rbash.exe, BASH.EXE) are shells in the worker sink and in receiver rebinding.
# The single home of the N1-809 cases, including Windows drive paths. HOOK overrides the hook path (break-check against an older copy).
set -uo pipefail
cd "$(dirname "$0")/.."
REPO=$PWD
HOOK=${HOOK:-hooks/enforce-agent-policy.py}
FAIL=0
ok() { echo "PASS: $1"; }
no() { echo "FAIL: $1"; FAIL=1; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want $2, got $3)"; fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
WT="$T/wt"; git init -q -b feat/x "$WT"
NH="$T/nh"; mkdir -p "$NH"; echo '{"ticketId":"N1-1"}' > "$NH/active-run.s-pr.json"
polx() { local rc=0; jq -cn --arg a "$1" --arg c "$2" --arg w "$WT" \
    '{tool_name:"Bash",session_id:"s-pr",cwd:$w,agent_type:$a,tool_input:{command:$c}}' \
    | env -u N1_QUEUE_RUN_ID -u N1_HEADLESS -u N1_HOME HOME="$T/home" N1_HOME="$NH" python3 "$HOOK" "" "$REPO" >/dev/null 2>&1 || rc=$?; echo "$rc"; }
MRG="gh pr"" merge 7"
for w in n1:pr-worker n1:tail-worker n1:tech-writer; do
    for sh in bash.exe rbash.exe BASH.EXE; do
        eq "worker sink $sh: $w denies piped merge" 2 "$(polx $w "echo '$MRG' | $sh")"
    done
    for sh in '"C:\Windows\System32\bash.exe"' '"C:\Program Files\Git\bin\bash.exe"' 'C:\Git\bin\BASH.EXE' '"C:\Git\bin/bash.exe"'; do
        eq "worker sink drive path $sh: $w denies piped merge" 2 "$(polx $w "echo '$MRG' | $sh")"
    done
done
eq "mixed-separator drive path gh.exe denied" 2 "$(polx n1:pr-worker '"C:\Git\bin/gh.exe" pr merge 7')"
pl="git -C 'a b' push # it's; x"
for pre in "cat() { bash.exe; }; cat <<'E'" "alias cat=rbash.exe; cat <<'E'" "cat <<'E' > f; BASH.EXE f" "tee rbash.exe <<'E'" "cat BASH.EXE <<'E'"; do
    c="$(printf "%s\n%s\nE" "$pre" "$pl")"
    for w in n1:pr-worker n1:tail-worker; do eq "rebind .exe: $w denies: $pre" 2 "$(polx $w "$c")"; done
done
exit $FAIL
