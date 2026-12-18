# Step 3: Rank

Ranks only rows with verdict TODO (verified this session or carried) into Now, Next and Later. Other verdicts keep their verdict and get no bucket. This step writes nothing to the tracker.

## Inputs

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/cache.sh"
source "$N1_ROOT/lib/related.sh"
echo "SNAPSHOT=$(n1_snapshot_path "$N1_HOME") MAP=$(n1_project_map_path "$N1_HOME") RELATED=$(n1_config_val '.relatedProjects.enabled')"
```

Read, when present: the batch tables `<N1_HOME>/groom/<GROOM_DATE>/batch-*.md`, `rows.tsv` (carried tickets: verdict and reason from the ledger), `<N1_HOME>/groom/<GROOM_DATE>/pool.tsv` (column 5 `created`), the snapshot file, the project map file, the project `CLAUDE.md`, and with `RELATED=true` the related projects listed in the project map.

Importance, applied to every groom run (the `created|updated last <N>` filter only narrows the pool): important is a defect in shipped behavior, a red or flaky test on the default branch, a security gap, data loss, a regression, or a blocker of another ticket. Can wait: a feature request, a test-coverage gap, doc wording, a spike, an investigation or measurement ticket.

## Buckets

1. Order the TODO tickets by importance; within one importance level the newest `created` comes first, and a ticket with no `created` sorts after dated tickets of the same level. The Now cap is soft: `NOW_SIZE` = min(10, `MAX_NOW`), 10 being a constant of this step, not a config key. The first `NOW_SIZE` tickets are core Now. A ticket past `NOW_SIZE` joins Now (overflow) only when tied to a core Now ticket (item 2), in importance and recency order, and Now never holds more than `MAX_NOW` tickets. Next holds the next most important, tied tickets that did not fit first; Later the rest. Overflow candidates are the `NOW_SIZE` tickets after the core (the Next candidates); no other ticket is read for ties.
2. Ties, checked against core Now tickets only (overflow tickets do not chain; a candidate whose link read fails has no tie): an open blocker link either way (item 4; a transitive blocker joins only through item 4); the same Story or Epic parent; file overlap, meaning a shared exact path token in the `files` column of `rows.tsv` (a whole entry, not a directory prefix).
3. Links: read links with `mcp__<TRACKER_MCP>__jcm_getIssueLinks` only for Now and Next candidates, for the overflow candidates (item 1), and for DONE, OBSOLETE and DUPLICATE rows (proposed closes). Note each ticket's open blockers and parent (key and issue type).
4. Blockers: a ticket whose open blocker is in the pool is listed under that blocker: the blocker comes first, the dependent follows it with `after <BLOCKER>`. A Now ticket must have every open in-pool blocker, transitively, in Now ahead of it. Only a core Now dependent pulls: each missing blocker takes a core slot when one is free, otherwise it joins as tied overflow `with <DEPENDENT KEY>:` within `MAX_NOW`; no core Now ticket is displaced. When the whole chain does not fit within `MAX_NOW`, or an overflow dependent has a blocker outside Now, the dependent and its chain go together to the top of Next (`after <BLOCKER>`), and the freed core slot goes to the next ticket in order. Never leave a dependent in Now with a blocker outside Now.
5. Same files: decide Now and Next membership first (items 1 to 4, 6). Then, once for the Now tickets and once for the Next tickets, write `<N1_HOME>/groom/<GROOM_DATE>/overlap.in` with the file write tool, one line per ticket of that bucket in current order, each ticket exactly once: `key<TAB>files<TAB>blocker` (files from the `files` column of `rows.tsv`, blocker empty when none), run the command below, and take the order it prints as the final order within that bucket (`after` holds only the blocker key). Overlap order never moves a ticket between buckets:

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/queue.sh"
n1_queue_overlap_order < "$N1_HOME/groom/<GROOM_DATE>/overlap.in"
```

6. Story children (same parent, from the links read in item 3) stay consecutive and in one bucket, the bucket of the most important child; the soft cap holds: children past `NOW_SIZE` enter Now only when tied (same parent as a core Now ticket) up to `MAX_NOW`; children that do not fit stay together, consecutive, at the top of Next.
7. Reason: one per ticket, one line, saying why this bucket: for Now, what makes it more important than the Next tickets; an overflow ticket's reason starts `with <KEY>:`, KEY being the core Now ticket it is tied to; it never includes the `after` prefix, which comes from the `after` column (Step 4 puts `after <BLOCKER>: ` in front of the reason for a dependent, so an overflow dependent's Why reads `after <BLOCKER>: with <KEY>: ...`); for Next and Later, what keeps it out of Now (lower importance, an open blocker, the soft cap). `|` and newlines replaced by a space; no length cut.

Write `<N1_HOME>/groom/<GROOM_DATE>/rank.tsv` with the file write tool: one line per TODO ticket in final order, `key<TAB>bucket<TAB>reason<TAB>after<TAB>parent` (`parent`: the parent key when the parent is a Story or Epic, else empty; Step 6 uses it for `--story` commands). Then store the buckets:

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/groom.sh"
D="$N1_HOME/groom/<GROOM_DATE>"
awk -F'\t' -v OFS='\t' 'FILENAME == ARGV[1] { if ($2 ~ /^(Now|Next|Later)$/) b[$1] = $2; next } ($1 in b) { $4 = b[$1] } { print }' \
  "$D/rank.tsv" "$D/rows.tsv" > "$D/rows.new" && mv "$D/rows.new" "$D/rows.tsv"
n1_groom_ledger_upsert "$D/rows.tsv" && echo ledger=ok || echo ledger=failed
```
