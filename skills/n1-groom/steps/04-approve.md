# Step 4: Approve

## Transitions

Before building the table, read which moves the workflow offers, so the table holds only actions Step 5 can apply. Probe tickets come from `pool.tsv`: one ticket in To Do (as defined under § Table) that is not in Now, and one ticket per distinct `pool.tsv` status among tickets whose `rows.tsv` verdict is DONE, OBSOLETE or DUPLICATE. Call `mcp__<TRACKER_MCP>__jcm_getTransitions` once per probe ticket. Match the returned transitions with the rules of `<N1_ROOT>/skills/n1-groom/steps/05-apply.md` item 1 (Transition lookup), so Step 4 and Step 5 never disagree: Backlog = its Move to Backlog rule, Done = its Close (done) rule, obsolete = its Close (obsolete) rule, duplicate = its Close (duplicate) rule. A failed read or an empty result for a probe: treat every action from that status as supported; Step 5 still checks each row. Workflows can differ per issue type, so a probe can be wrong for some tickets; Step 5 records `skipped: no transition` for those and the Suggest step treats a skipped Backlog move as unchanged.

## Table

A ticket is "in To Do" when its `pool.tsv` status equals `TODO_STATUS` (case-insensitive), or `To Do` when `TODO_STATUS` is empty. One row per ticket, first matching group wins:

1. **Close** — verdict DONE, OBSOLETE or DUPLICATE in `rows.tsv`. Step 2 already turned every close without high confidence and a commit or file:line on the default branch into REFINE, so such a ticket is not shown under Close. Action: `Close (done)`, `Close (obsolete)` or `Close (duplicate of <KEY>)` (the `dup=<KEY>` evidence token). Per § Transitions, from the ticket's status: a `Close (obsolete)` or `Close (duplicate of <KEY>)` with no obsolete or duplicate transition becomes `Close (done)`, its Why starting `obsolete:` or `duplicate of <KEY>:` so the comment keeps the real verdict. When there is no Done transition either (or a `Close (done)` row has none), the row's action is `Decision` and its Why reads `<verdict>: no close transition from <status>; close it by hand`. A Decision row lists no options.
2. **Now (move to To Do)** — bucket Now and not in To Do. Action: `Move to To Do`. A dependent follows its blocker row, Why starting `after <BLOCKER>:`.
3. **Move to Backlog** — in To Do and not Now, whatever the verdict; the verdict goes in Why (D3). Action: `Move to Backlog`. When § Transitions found no Backlog transition from the To Do status, this group is empty: those tickets stay in To Do and count toward `Unchanged: <n>`; the Label line still applies to their REFINE verdicts.
4. **Refine first** — verdict REFINE, not in To Do, verdict new or different from `prior.tsv` (a verdict whose comment was never applied counts as new). Action: `Comment`.
5. **Gated or parked** — verdict GATED or PARKED, not in To Do, verdict new or different from `prior.tsv` (as in item 4). Why for GATED includes `until <gated_until>`. Action: `Comment`.
6. **Link** — evidence has `rel=<KEY>` and the ticket has no row above. Action: `Link to <KEY>`.

Every other pool ticket is unchanged.

Write `<N1_HOME>/groom/<GROOM_DATE>/table.md` with the file write tool: a compact table, then one detail block per row. Then print the whole file content verbatim in reply text before the Approve question: the compact table, every detail block, `Unchanged: <n>` and the `Label need-refine` line. A file write, shell output, a summary or a file pointer does not replace the print. Response-length preferences do not apply.

```
| # | Ticket | Title | Action | Why | Age |
```

Rows are numbered from 1 across groups, in group order, each group introduced by a `**<group>**` line. Under the `**Move to Backlog**` line, when the group has rows, print one line without `|`: "To Do keeps only the Now tickets (at most `MAX_NOW`); these tickets leave To Do." Escape `|` in every cell, Why included, as a space. Why is one line from the same source as `Why this action:` below, shortened at a word boundary to at most 100 characters; it is display-only and the detail blocks keep the full text. An empty Why reads `no reason given`.

Age is the ticket's age in days, read once before writing the table:

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/groom.sh"
n1_groom_ages "$N1_HOME/groom/<GROOM_DATE>/pool.tsv"
```

Each output line is `<KEY><TAB><days>`; a key with no line (no `created` in the pool) shows Age `-`. Age stays the last column, so the `groom:label` fence still reads Action as field 5. Age is display-only: it changes no group, action or verdict.

After the table, one detail block per row, with the same number and in the same order:

```
**<n>. <KEY>**
What: <summary>
Why this action: <why>
Fit: <yes|no> - <fit reason>
Evidence: <evidence>
```

Values come from the row's `rows.tsv` reason prefix `class=..; fit=..; size=..; conf=..; ev=..; sum=..; fitwhy=..;` (values hold no `;`). Newlines in block text become spaces. No text is cut.
- What: the `sum=` value. No `sum=` or an empty one (a carried row from an older session, a 10-column verifier row): `summary: not re-verified`.
- Why this action: the Rank reason (`rank.tsv`) for Now rows; otherwise the verifier reason, the text left after dropping every leading `key=value; ` pair (the rule `n1_groom_suggest` uses). A Refine row's Why names the decision or missing information it waits on. A dependent's Why starts `after <BLOCKER>:`; a carried ticket's Why starts `carried <date>` (its ledger `date` column).
- Fit: the `fit=` value, then ` - ` and the `fitwhy=` value when present. Every Now row states `yes` or `no` with a reason of at most 120 characters: the `fitwhy=` value; when it is empty for a row verified this session, `no reason given`; for a carried row, `not re-verified`. Other rows without `fitwhy=` show only `yes` or `no`.
- Evidence: the `ev=` value.

After the blocks print one line: `Unchanged: <n>`.

## Label line

Every REFINE-verdict ticket in `rows.tsv` gets the `need-refine` label on Apply, carried and To Do tickets included, except tickets whose table row has a Close action and tickets the user dropped with Edit. Write `<N1_HOME>/groom/<GROOM_DATE>/label-drop.txt` empty and `has-label.txt` empty with the file write tool, then run:

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/groom.sh"
# groom:label
D="$N1_HOME/groom/<GROOM_DATE>"
touch "$D/table.md" "$D/label-drop.txt" "$D/has-label.txt"
awk -F'|' 'NF >= 5 { k = $3; a = $5; gsub(/ /, "", k); sub(/^ +/, "", a); if (a ~ /^Close/) print k }' "$D/table.md" > "$D/label-exclude.txt"
cat "$D/label-drop.txt" >> "$D/label-exclude.txt"
n1_groom_label_keys "$D/rows.tsv" "$D/label-exclude.txt" "$D/has-label.txt" > "$D/label.txt"
[ -s "$D/label.txt" ] && echo "Label need-refine: $(paste -sd' ' "$D/label.txt")"
true
```

When it prints a line, check which keys already carry the label: search with `mcp__<TRACKER_MCP>__jcm_searchIssues`, JQL `key in (<keys>) AND labels = "need-refine"`, at most `PAGE_SIZE` keys per call. Write the returned keys to `has-label.txt`, one per line, with the file write tool, and run the `groom:label` fence again. A failed search: print "Warning: could not check existing need-refine labels; all are written." and keep `has-label.txt` empty (adding a present label changes nothing).

Print the fence's last `Label need-refine: <keys>` line after `Unchanged: <n>`. No line: print nothing for it. No table row and no `Label need-refine` line: print "Nothing to change." and end the session.

## Headless

Headless (`N1_HEADLESS=1`, the gate printed `headless=1`): print the table, apply nothing, print "Headless run: nothing was written to the tracker; the ledger keeps the verdict rows with applied 0." **STOP.**

## Question

Ask the user one question, following `<N1_ROOT>/references/question-format.md`:

    Apply this grooming table?
    No recommendation. The options are equivalent given the available evidence; select based on team preference.
    1 — Approve: works when every row is right as shown
    2 — Edit: works when some rows should be dropped or take another action
    3 — Cancel: works when nothing should change in the tracker now

- **Approve:** go to Step 5 with `table.md`.
- **Edit:** the reply removes rows by number (`drop 3, 7`) or changes a row's action (`5 Move to Backlog`, `5 Comment`; valid actions: `Close (done)`, `Close (obsolete)`, `Move to To Do`, `Move to Backlog`, `Comment`, `Link to <KEY>`; an action § Transitions found unsupported from the row's status is rejected with "No <action> transition from <status>; row unchanged." and the row keeps its action). Apply the edits to `table.md`: `drop` removes the table row and its detail block and appends its key to `label-drop.txt` (file write tool, one key per line); renumber both so every block keeps the same number as its table row. Then run the `groom:label` fence again (a dropped row or a row changed to a Close action leaves the Label line). Print the table again verbatim in reply text under the same rule (Why column, Move to Backlog rule line, detail blocks, the `Unchanged: <n>` line and the new `Label need-refine` line; a dropped row drops its Why cell with it), and ask the same question again.
- **Cancel:** print "Cancelled. Nothing was written to the tracker; the ledger keeps the verdict rows with applied 0." **STOP.**
