# Leftover Branch (N1-734)

## Archive
`resume.md` runs this when `ARCHIVED` is non-empty (the old run's memory moved). It renames the old branch/worktree to `<TARGET><suffix>` so the new ticket never starts on old commits. `LEFTOVER=current` (session is on `<TARGET>` with commits past the default branch: a rename would move its own checkout) or `failed` (name taken, worktree locked, main checkout) leaves the branch and writes the marker. A fresh branch prepared for this run is not a leftover. With empty `LEFTOVER`, if `git show-ref --verify --quiet refs/remotes/origin/<TARGET>`, add a run note: the old remote branch remains and the n1-pr push is rejected until it is deleted or renamed.
```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/memory.sh"
rm -f "$N1_HOME/memory/.leftover-branch-$ID.txt"
LEFTOVER=""
if [ -n "$ARCHIVED" ]; then
  if [ "$(git branch --show-current)" = "<TARGET>" ]; then
    # a fresh branch (no commits past the default branch) is not a leftover; a failed count counts as one
    DEF=$(n1_config_val '.git.defaultBranch'); N=$(git rev-list --count "origin/${DEF:-main}..HEAD" 2>/dev/null) || N=1
    [ "$N" -eq 0 ] || LEFTOVER=current
  elif ! n1_archive_stale_branch "<TARGET>" "${ARCHIVED##*/$ID}" >/dev/null; then LEFTOVER=failed; fi
fi
[ -z "$LEFTOVER" ] || printf '%s\n' "$LEFTOVER" > "$N1_HOME/memory/.leftover-branch-$ID.txt"
echo "LEFTOVER=$LEFTOVER"
```

## Check
Ticket step, Workspace, before `n1_workspace_decide` reuses `<TARGET>`. The marker `$N1_HOME/memory/.leftover-branch-<ID>.txt` (`current`, `failed` or `branch`; `resume.md` Not exists writes `branch` when `<TARGET>` exists without memory) is cleared at the start of Archive, so only the latest evaluation sets it.

```bash
source ~/.n1/preamble.sh
MK="$N1_HOME/memory/.leftover-branch-<ID>.txt"; LEFT=$(cat "$MK" 2>/dev/null)
if [ -n "$LEFT" ] && ! git show-ref --verify --quiet refs/heads/<TARGET> && ! git show-ref --verify --quiet refs/remotes/origin/<TARGET>; then rm -f "$MK"; LEFT=""; fi
echo "LEFT=$LEFT"
```
Empty `LEFT` (a marker with no branch behind it is removed): continue. Skip also when the Decision Ledger has a `Leftover branch` row answered `Continue on it`.

Else headless escalates per `procedures/autonomy-headless.md` (category none, step `ticket`, question `<TARGET> may hold another ticket's commits (<LEFT>)`, options: rename or delete it then re-run; continue on it), keeping the marker, no silent continue. Attended asks the same with options 1. Rename or delete it yourself, then continue; 2. Continue on it, it is this ticket's branch; 3. Stop. Text: "No recommendation. The options are equivalent given the available evidence; select based on team preference."
- 1: rerun the snippet; if `LEFT` is still set, ask again, else continue.
- 2: record an `[asked]` ledger row (Question `Leftover branch`, answer `Continue on it`), `rm -f "$MK"`, continue.
- 3: keep the marker (a later run resumes the fresh memory and must still hit this check), `n1_step_end "ticket" 1 skipped '{"skip_reason":"leftover_branch"}'`, STOP.

Never rename here.
