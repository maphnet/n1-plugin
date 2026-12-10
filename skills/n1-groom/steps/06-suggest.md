# Step 6: Suggest

Only after Step 5 ran (the user chose Approve). Cancel, headless and "Nothing to change." end in Step 4: no commands and no PLAN.md. This step prints commands and starts nothing: it never invokes a skill, never starts a queue, refine or start run, and saves no queue plan.

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/groom.sh"
# groom:suggest
D="$N1_HOME/groom/<GROOM_DATE>"
n1_groom_suggest "$D/rank.tsv" "$D/rows.tsv" "$D/applied.md" "$D/labeled.tsv" > "$D/suggest.txt"
if [ -s "$D/suggest.txt" ]; then cat "$D/suggest.txt"; else echo "No follow-up commands."; fi
n1_groom_plan "$D" "<HEAD>" && echo "plan=$D/PLAN.md" || echo plan=failed
```

Print the command lines in one code block, as printed, so each line can be pasted. The helper builds these forms; an empty group prints nothing:

- `/n1:n1-queue <keys> --plan`: one command for ready Now tickets in ranked order whose parent gets no `--story` command (no parent, or a Story with one ready child). Ready = `fit=yes`, whatever its class, and Apply succeeded or the ticket needed no change (a `Move to Backlog` row skipped with no transition counts as no change: the ticket stayed in To Do). Stop-list classes (security, architecture, public-api) are handled by the n1-queue `--plan` pre-scan, which asks per ticket.
- `/n1:n1-queue --story <ID> --plan`: one per Story or Epic parent (the `parent` column of `rank.tsv`) with two or more ready children in Now or Next and no unfit child in Now or Next. The next line notes that it runs every open Sub-task of that parent; n1-queue `--plan` shows the plan before anything runs.
- `/n1:n1-refine` (no keys): printed once when any ticket got the REFINE verdict, premise-flagged ones included. The bare call lists the open `need-refine` tickets that Apply labeled and asks which to refine (`<N1_ROOT>/skills/n1-refine/steps/00-pick.md`).
- `/n1:n1-refine <KEY>`: a REFINE ticket whose need-refine label write failed or was skipped (`labeled.tsv` result not `ok`); the bare call cannot list it.
- `/n1:n1-refine <KEY> --investigate`: a REFINE ticket whose reason questions its premise (the reason starts with `premise:`).
- `Run attended:` then `/n1:n1-start <KEY>` for each Now ticket with `fit=no`, its fit reason (`fitwhy=`, else `not fit for unattended run`) on the next line. A ticket that only needs a live probe is listed here only when Verify set `fit=no`.
- `Not applied (fix and re-run n1-groom): <keys>`: Now or Next tickets whose Apply row failed, or was skipped for any reason other than a `Move to Backlog` with no transition; they are in no queue command and block their parent's `--story` command.

`plan=failed`: print "Warning: could not write PLAN.md." Otherwise print `Session summary: <path>` with the `plan=` path. End of session.
