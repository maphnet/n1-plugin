# Step 4: Approve

## Table

A ticket is "in To Do" when its `pool.tsv` status equals `TODO_STATUS` (case-insensitive), or `To Do` when `TODO_STATUS` is empty. One row per ticket, first matching group wins:

1. **Close** — verdict DONE, OBSOLETE or DUPLICATE in `rows.tsv`. Step 2 already turned every close without high confidence and a commit or file:line on the default branch into REFINE, so such a ticket is not shown under Close. Action: `Close (done)`, `Close (obsolete)` or `Close (duplicate of <KEY>)` (the `dup=<KEY>` evidence token).
2. **Now (move to To Do)** — bucket Now and not in To Do. Action: `Move to To Do`. A dependent follows its blocker row, Why starting `after <BLOCKER>:`.
3. **Move to Backlog** — in To Do and not Now, whatever the verdict; the verdict goes in Why (D3). Action: `Move to Backlog`.
4. **Refine first** — verdict REFINE, not in To Do, verdict new or different from `prior.tsv` (a verdict whose comment was never applied counts as new). Action: `Comment`.
5. **Gated or parked** — verdict GATED or PARKED, not in To Do, verdict new or different from `prior.tsv` (as in item 4). Why for GATED includes `until <gated_until>`. Action: `Comment`.
6. **Link** — evidence has `rel=<KEY>` and the ticket has no row above. Action: `Link to <KEY>`.

Every other pool ticket is unchanged.

Write `<N1_HOME>/groom/<GROOM_DATE>/table.md` with the file write tool and print it: a compact table, then one detail block per row.

```
| # | Ticket | Title | Action |
```

Rows are numbered from 1 across groups, in group order, each group introduced by a `**<group>**` line. Escape `|` in every cell as a space.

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
- Fit: the `fit=` value, then ` - ` and the `fitwhy=` value when present. Every Now row states `yes` or `no` with a reason of at most 120 characters: the `fitwhy=` value; when it is empty for a row verified this session, the reason from its batch table; for a carried row, `not re-verified`. Other rows without `fitwhy=` show only `yes` or `no`.
- Evidence: the `ev=` value.

After the blocks print one line: `Unchanged: <n>`. No row at all: print "Nothing to change." and end the session.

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
- **Edit:** the reply removes rows by number (`drop 3, 7`) or changes a row's action (`5 Move to Backlog`, `5 Comment`; valid actions: `Close (done)`, `Close (obsolete)`, `Move to To Do`, `Move to Backlog`, `Comment`, `Link to <KEY>`). Apply the edits to `table.md`: `drop` removes the table row and its detail block; renumber both so every block keeps the same number as its table row. Print it again with the `Unchanged: <n>` line and ask the same question again.
- **Cancel:** print "Cancelled. Nothing was written to the tracker; the ledger keeps the verdict rows with applied 0." **STOP.**
