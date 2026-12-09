#!/usr/bin/env bash
# tests/test_orca_precheck.sh
# N1-400: scripts/n1-orca-finish-precheck.sh against fake gh and fake orca (argv recorded, no real Orca/GitHub).
# The AC live check (real precheck env has orca + authenticated gh, card comment appears) is manual.
# Run: bash tests/test_orca_precheck.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/n1-orca-finish-precheck.sh"
FAIL=0
ok() { echo "PASS: $1"; }
no() { echo "FAIL: $1 -- $2"; FAIL=1; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi; }

T=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$T"' EXIT
export FAKE="$T/fake"; mkdir -p "$FAKE/bin"
cat > "$FAKE/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/gh-calls"
# Real gh: flags must precede "--"; exactly one positional after it.
[ $# -eq 8 ] && [ "$1 $2 $3 $5 $7" = "pr view --json --jq --" ] && [[ "$8" == https://* ]] \
  || { echo "fake gh: bad argv: $*" >&2; exit 1; }
[ -n "${FAKE_GH_FAIL:-}" ] && exit 1
echo "${FAKE_GH_STATE:-MERGED} ${FAKE_GH_BASE:-main}"
EOF
cat > "$FAKE/bin/fake-orca" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/calls"
case "$1 $2" in
  "worktree list") cat "$FAKE/worktrees.json" ;;
  "worktree set") ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$FAKE/bin/gh" "$FAKE/bin/fake-orca"
export PATH="$FAKE/bin:$PATH" ORCA_CLI_COMMAND="$FAKE/bin/fake-orca"
export N1_HOME="$T/home"
NOTICE='PR #7 merged — run /n1:n1-finish T-1'

# ov <ID> [extra overview lines...]: pending-merge overview with branch/pr/pr_url.
ov() {
    local id="$1"; shift
    mkdir -p "$N1_HOME/memory/$id"
    { printf '# %s\nstep: pr\nawaiting: merge\npr: 7\npr_url: https://github.com/o/r/pull/7\nbranch: u/%s\n' "$id" "$id"; printf '%s\n' "$@"; } > "$N1_HOME/memory/$id/overview.md"
}
wtlist() {  # wtlist <branch> [comment]
    jq -cn --arg b "$1" --arg c "${2:-}" '{ok:true,result:{worktrees:[
        {path:"/main",branch:"refs/heads/main",isMainWorktree:true,comment:""},
        {path:"/wt/x",branch:("refs/heads/"+$b),isMainWorktree:false,comment:$c}]}}' > "$FAKE/worktrees.json"
}
sums() { find "$N1_HOME" -type f | sort | xargs cksum 2>/dev/null; }
reset() { rm -rf "$N1_HOME"; mkdir -p "$N1_HOME/memory"; : > "$FAKE/calls"; : > "$FAKE/gh-calls"; unset FAKE_GH_FAIL FAKE_GH_STATE FAKE_GH_BASE; wtlist u/T-1; }
sets() { grep -c '^worktree set' "$FAKE/calls"; }

# run [env...]: runs the script, asserts rc 1 and an unchanged memory tree.
run() {
    local before after rc
    before=$(sums); env "${@:-X=1}" bash "$SCRIPT" >"$T/out" 2>&1; rc=$?
    after=$(sums)
    eq "rc 1 ($CASE)" 1 "$rc"
    eq "memory unchanged ($CASE)" "$before" "$after"
    eq "no stdout ($CASE)" "" "$(cat "$T/out")"
}

CASE=merged; reset; ov T-1; run
eq "merged: one set" 1 "$(sets)"
eq "merged: args" "worktree set --worktree path:/wt/x --comment $NOTICE --unread" "$(grep '^worktree set' "$FAKE/calls")"
eq "merged: gh gets pr_url" "pr view --json state,baseRefName --jq .state + \" \" + .baseRefName -- https://github.com/o/r/pull/7" "$(cat "$FAKE/gh-calls")"

CASE=open; reset; ov T-1; run FAKE_GH_STATE=OPEN
eq "open: no set" 0 "$(sets)"
CASE=closed; reset; ov T-1; run FAKE_GH_STATE=CLOSED
eq "closed: no set" 0 "$(sets)"

CASE=gh-fail; reset; ov T-1; run FAKE_GH_FAIL=1
eq "gh failure: no orca call" 0 "$(wc -l < "$FAKE/calls")"

CASE=gh-fail-debug; reset; ov T-1
env FAKE_GH_FAIL=1 N1_PRECHECK_DEBUG=1 bash "$SCRIPT" >"$T/out" 2>"$T/err"; rc=$?
eq "gh failure debug: rc 1" 1 "$rc"; eq "gh failure debug: no stdout" "" "$(cat "$T/out")"
grep -q 'gh failed for T-1' "$T/err" && ok "gh failure debug: stderr diagnostic" || no "gh failure debug: stderr diagnostic" "missing"

CASE=bad-pr_url; reset; ov T-1; sed -i 's|^pr_url:.*|pr_url: --web|' "$N1_HOME/memory/T-1/overview.md"; run
eq "bad pr_url: no gh call" 0 "$(wc -l < "$FAKE/gh-calls")"

CASE=orca-list-fail; reset; ov T-1; wtlist u/T-1; printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKE/bin/bad-orca"; chmod +x "$FAKE/bin/bad-orca"
run ORCA_CLI_COMMAND="$FAKE/bin/bad-orca"
eq "orca list fail: no set" 0 "$(sets)"

CASE=no-pending; reset; ov T-1; sed -i '/^awaiting:/d' "$N1_HOME/memory/T-1/overview.md"; run
eq "no Pending: no gh call" 0 "$(wc -l < "$FAKE/gh-calls")"

CASE=finish; reset; ov T-1 '## Finish'; run
eq "Finish: no gh call" 0 "$(wc -l < "$FAKE/gh-calls")"

CASE=old; reset; ov T-1-old; ov T-1-old-2; run
eq "-old archives: no gh call" 0 "$(wc -l < "$FAKE/gh-calls")"

CASE=no-worktree; reset; ov T-1; wtlist other/branch; run
eq "no worktree: no set" 0 "$(sets)"

CASE=main-only; reset; ov T-1; wtlist u/T-1; jq '.result.worktrees[1].isMainWorktree=true' "$FAKE/worktrees.json" > "$T/w" && mv "$T/w" "$FAKE/worktrees.json"; run
eq "main worktree never matched" 0 "$(sets)"

CASE=same-comment; reset; ov T-1; wtlist u/T-1 "$NOTICE"; run
eq "comment equal: no set" 0 "$(sets)"

CASE=other-comment; reset; ov T-1; wtlist u/T-1 "pr: in-review"; run
eq "other comment: set" 1 "$(sets)"

CASE=queue-base; reset; ov T-1; run FAKE_GH_BASE=queue/x
eq "queue base: no set" 0 "$(sets)"
CASE=story-base; reset; ov T-1; run FAKE_GH_BASE=story/x
eq "story base: no set" 0 "$(sets)"

CASE=no-pr_url; reset; ov T-1; sed -i '/^pr_url:/d' "$N1_HOME/memory/T-1/overview.md"; run
eq "no pr_url: no gh call" 0 "$(wc -l < "$FAKE/gh-calls")"
CASE=no-branch; reset; ov T-1; sed -i '/^branch:/d' "$N1_HOME/memory/T-1/overview.md"; run
eq "no branch: no gh call" 0 "$(wc -l < "$FAKE/gh-calls")"

CASE=pr-from-url; reset; ov T-1; sed -i '/^pr: /d' "$N1_HOME/memory/T-1/overview.md"; run
eq "pr from url tail" "worktree set --worktree path:/wt/x --comment $NOTICE --unread" "$(grep '^worktree set' "$FAKE/calls")"

CASE=no-orca; reset; ov T-1; mkdir -p "$T/emptyhome"
run ORCA_CLI_COMMAND= HOME="$T/emptyhome" PATH="$FAKE/gh-only:/usr/bin:/bin"
eq "orca absent: no gh call" 0 "$(wc -l < "$FAKE/gh-calls")"

CASE=script-dir-home; reset; ov T-1; mkdir -p "$N1_HOME/bin"; cp "$SCRIPT" "$N1_HOME/bin/p.sh"
before=$(sums); env -u N1_HOME bash "$N1_HOME/bin/p.sh" >/dev/null 2>&1; rc=$?
eq "script-dir N1_HOME: rc 1" 1 "$rc"
eq "script-dir N1_HOME: one set" 1 "$(sets)"

CASE=exec-bit; [ -x "$SCRIPT" ] && ok "script executable" || no "script executable" "missing +x"

# Static guard: no forbidden writes in the script.
for pat in '--workspace-status' 'sed -i' 'git ' 'mktemp'; do
    if grep -q -- "$pat" "$SCRIPT"; then no "static: no '$pat'" "found"; else ok "static: no '$pat'"; fi
done
if sed -e 's/#.*//' -e 's|[0-9]*>/dev/null||g' -e 's/2>&1//g' -e 's/>&2//g' "$SCRIPT" | grep -q '>'; then no "static: no file redirection" "found"; else ok "static: no file redirection"; fi

exit $FAIL
