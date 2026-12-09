#!/usr/bin/env bash
# N1-400: opt-in Orca automation precheck. Posts "PR #<n> merged — run /n1:n1-finish <ID>" on the card of every
# ticket that is pending merge in memory (awaiting: merge, no ## Finish) whose PR is MERGED. Read-only except the
# card comment + unread flag. Always exits 1 so Orca starts no agent run. Standalone: sources no plugin lib.
# Install: copy to "$N1_HOME/bin/" (N1_HOME is then derived from the script location). See references/architecture.md.
set -u
trap 'exit 1' EXIT

home="${N1_HOME:-}"
[ -n "$home" ] || home="$(cd "$(dirname "$0")/.." 2>/dev/null && pwd -P)"
[ -d "$home/memory" ] || exit 1

orca="${ORCA_CLI_COMMAND:-}"
[ -n "$orca" ] && [ -x "$orca" ] || orca="$(command -v orca 2>/dev/null)"
[ -n "$orca" ] && [ -x "$orca" ] || orca="$HOME/.orca/cli/bin/orca"
[ -x "$orca" ] || exit 1
command -v gh >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || exit 1

list=""   # one worktree list per run, fetched lazily
budget="${N1_PRECHECK_BUDGET:-50}"

for ov in "$home"/memory/*/overview.md; do
    [ -f "$ov" ] || continue
    [ "$SECONDS" -lt "$budget" ] || break
    tid=$(basename "$(dirname "$ov")")
    [[ "$tid" =~ ^[A-Z][A-Z0-9_]*-[0-9]+$ ]] || continue   # also skips <ID>-old[-N] archives
    grep -q '^awaiting: merge$' "$ov" 2>/dev/null || continue
    grep -Eq '^## Finish[[:space:]]*$' "$ov" 2>/dev/null && continue
    field() { grep -m1 "^$1: " "$ov" | sed "s/^$1: //" | tr -d '[:space:]'; }
    pr_url=$(field pr_url); pr=$(field pr); branch=$(field branch)
    [ -n "$pr_url" ] && [ -n "$branch" ] || continue
    [ -n "$pr" ] || pr="${pr_url##*/pull/}"
    [[ "$pr" =~ ^[0-9]+$ ]] || continue
    [[ "$pr_url" =~ ^https://[^/]+/[^/]+/[^/]+/pull/[0-9]+$ ]] || continue
    # Flags first, then the end-of-options marker and the single positional (gh rejects flags after "--").
    out=$(timeout 8 gh pr view --json state,baseRefName --jq '.state + " " + .baseRefName' -- "$pr_url" 2>&1) || {
        [ -z "${N1_PRECHECK_DEBUG:-}" ] || echo "n1-orca-finish-precheck: gh failed for $tid: $out" >&2   # opt-in diagnostic; default stays silent
        continue
    }
    read -r state base <<< "$out"
    [ "$state" = MERGED ] || continue
    [[ "$base" =~ ^(queue|story)/[A-Za-z0-9._-]+$ ]] && continue   # session-start owns the integration-branch message
    if [ -z "$list" ]; then
        list=$(timeout 5 "$orca" worktree list --json 2>/dev/null) || exit 1
        [ -n "$list" ] || exit 1
    fi
    row=$(jq -r --arg b "$branch" '[.result.worktrees[]? | select(.isMainWorktree != true)
        | select(.branch == "refs/heads/" + $b or .branch == $b)][0] // empty | [.path, (.comment // "")] | @tsv' <<< "$list" 2>/dev/null)
    [ -n "$row" ] || continue
    path="${row%%$'\t'*}"; comment="${row#*$'\t'}"
    [ -n "$path" ] || continue
    notice=$(printf 'PR #%s merged — run /n1:n1-finish %s' "$pr" "$tid" | tr -d '\000-\037\177'); notice="${notice:0:120}"
    [ "$comment" = "$notice" ] && continue
    timeout 5 "$orca" worktree set --worktree "path:$path" --comment "$notice" --unread >/dev/null 2>&1
done
exit 1
