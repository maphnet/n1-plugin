# Step 5: Apply

Only after the user chose Approve. Process the rows of `table.md` in table order (blockers before their dependents). Keys, reasons and evidence go as structured tool arguments, never through a shell string. Every call carries `cloudId` when `CLOUD_ID` is set. Never edit a description; never write labels, priority or rank. No retry on a failed write, rate limits included.

## Per row

1. **Transition lookup** (Close, Move to To Do, Move to Backlog rows). Call `mcp__<TRACKER_MCP>__<TRANS_OP>` on the key. The transition whose name or target status matches, case-insensitively:
   - Close (done): `DONE_STATUS`, looked up as in `<N1_ROOT>/skills/n1-finish/steps/04-close-ticket.md` item 1 (never the Won't Do order). `DONE_STATUS` empty: no match.
   - Close (obsolete): the first match in the close order of `<N1_ROOT>/skills/n1-refine/steps/00-list.md` Step 7 **Move** (`Won't Do` first).
   - Close (duplicate): a transition named `Duplicate` when one exists, else the obsolete order.
   - Move to To Do: `TODO_STATUS`, or `To Do` when it is empty.
   - Move to Backlog: `Backlog` (D6).
   No matching transition: print "Warning: no <name> transition for <KEY>; skipped", record `skipped: no transition`, no comment, next row.
2. **Link** (Close (duplicate), Link rows; for a duplicate close it runs after the lookup and before the move). `LINK_OP` empty: record `skipped: no link op`, no move, no comment, next row. `<DUP_KEY>` or `<REL_KEY>` empty or not matching `^[A-Z][A-Z0-9_]*-[0-9]+$`: record `failed: no valid link key`, same. Otherwise follow `<N1_ROOT>/references/duplicate-check.md` § Apply Links with `SOURCE_ID=<KEY>` and `<DUP_KEY>:Duplicate` or `<REL_KEY>:Relates`. A `Could not link` warning fails the row (Link rows too): record `failed: could not link`, no move, no comment, next row.
2b. **Move** (Close, Move to To Do, Move to Backlog rows). Run the transition found in item 1 with `mcp__<TRACKER_MCP>__<MOVE_OP>`.
3. **Comment**, only after the change of items 1-2b succeeded (Comment rows have no change). Call `mcp__<TRACKER_MCP>__<COMMENT_OP>` once with exactly two lines:

       N1 groom <date>: <action> - <reason> (<evidence>)
       n1-groom:<date>

   `<date>` = `<GROOM_DATE>`, `<action>` = the row's Action, `<reason>` = the `Why this action:` line of the detail block with the row's number, `<evidence>` = that block's `Evidence:` line (`-` when empty). The first line never starts with Refined by N1 or Briefed by N1 (pipeline intake parses those).
4. **Outcome.** A failed call: print "Could not apply <KEY>: <error>", record `failed: <error>` and continue with the next row. A failed comment after a successful change: print the error and record `ok (comment failed)`. Otherwise record `ok`.

Write `<N1_HOME>/groom/<GROOM_DATE>/applied.md` with the file write tool: one line per table row, `key<TAB>action<TAB>result`.

## Ledger

Re-read `updated` for every pool ticket: search with `mcp__<TRACKER_MCP>__<SEARCH_OP>`, JQL `key in (<keys>)` with at most `PAGE_SIZE` keys per call (in `pool.tsv` order; take `updated` from each result). Write `<N1_HOME>/groom/<GROOM_DATE>/updated.tsv` with the file write tool, `key<TAB>updated` per returned ticket. A failed re-read: print "Warning: could not re-read updated; the ledger keeps the pool values." and write the file empty.

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/groom.sh"
# groom:final
D="$N1_HOME/groom/<GROOM_DATE>"
touch "$D/updated.tsv" "$D/applied.md"
awk -F'\t' -v OFS='\t' '
  FILENAME == ARGV[1] { if ($2 != "") u[$1] = $2; next }
  FILENAME == ARGV[2] { if ($3 ~ /^ok/) ok[$1] = 1; next }
  { if ($1 in u) $2 = u[$1]; if ($1 in ok) $9 = 1; print }
' "$D/updated.tsv" "$D/applied.md" "$D/rows.tsv" > "$D/final.tsv"
n1_groom_ledger_upsert "$D/final.tsv" && echo ledger=ok || echo ledger=failed
printf 'ok=%s failed=%s skipped=%s\n' "$(cut -f3 "$D/applied.md" | grep -c '^ok')" "$(cut -f3 "$D/applied.md" | grep -c '^failed')" "$(cut -f3 "$D/applied.md" | grep -c '^skipped')"
```

Print the summary line: `Applied <ok>, failed <failed>, skipped <skipped>.` A failed or skipped row keeps applied 0. Go to Step 6 (Suggest).
