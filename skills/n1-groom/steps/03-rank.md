# Step 3: Rank

Ranks only rows with verdict TODO (verified this session or carried) into Now, Next and Later. Other verdicts keep their verdict and get no bucket. This step writes nothing to the tracker.

## Inputs

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/cache.sh"
source "$N1_ROOT/lib/related.sh"
echo "SNAPSHOT=$(n1_snapshot_path "$N1_HOME") MAP=$(n1_project_map_path "$N1_HOME") RELATED=$(n1_config_val '.relatedProjects.enabled')"
```

Read, when present: the batch tables `<N1_HOME>/groom/<GROOM_DATE>/batch-*.md`, `rows.tsv` (carried tickets: verdict and reason from the ledger), the snapshot file, the project map file, the project `CLAUDE.md`, and with `RELATED=true` the related projects listed in the project map. Importance: read the **Default goal** bullet in `<N1_ROOT>/skills/n1-queue/steps/goal.md` § Rank now and rank against that text; do not restate it.

## Buckets

1. Order the TODO tickets by importance. Now holds at most `MAX_NOW` tickets; Next holds the next most important; Later the rest.
2. Links: read links with `mcp__<TRACKER_MCP>__<LINKS_OP>` (or `<READ_OP>` when `LINKS_OP` is empty) only for Now and Next candidates and for DONE, OBSOLETE and DUPLICATE rows (proposed closes). Note each ticket's open blockers and parent (key and issue type).
3. Blockers: a ticket whose open blocker is in the pool is listed under that blocker: the blocker comes first, the dependent follows it with `after <BLOCKER>`. A Now dependent pulls its blocker into Now ahead of it; the cap still holds, and the ticket that no longer fits moves to the top of Next.
4. Same files: write `<N1_HOME>/groom/<GROOM_DATE>/overlap.in` with the file write tool, one line per Now and Next ticket in current order: `key<TAB>files<TAB>blocker` (files from the `files` column of `rows.tsv`, blocker empty when none), then take the order this prints as the final order within Now and Next (`after` holds only the blocker key):

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/queue.sh"
n1_queue_overlap_order < "$N1_HOME/groom/<GROOM_DATE>/overlap.in"
```

5. Story children (same parent, from the links read in item 2) stay consecutive and in one bucket, the bucket of the most important child; the cap still holds: children that no longer fit in Now stay together, consecutive, at the top of Next.
6. Reason: one per ticket, one line, saying why this bucket: for Now, what makes it more important than the Next tickets; for Next and Later, what keeps it out of Now (lower importance, an open blocker, the cap). `|` and newlines replaced by a space; no length cut.

Write `<N1_HOME>/groom/<GROOM_DATE>/rank.tsv` with the file write tool: one line per TODO ticket in final order, `key<TAB>bucket<TAB>reason<TAB>after<TAB>parent` (`parent`: the parent key when the parent is a Story or Epic, else empty; Step 6 uses it for `--story` commands). Then store the buckets:

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/groom.sh"
D="$N1_HOME/groom/<GROOM_DATE>"
awk -F'\t' -v OFS='\t' 'FILENAME == ARGV[1] { if ($2 ~ /^(Now|Next|Later)$/) b[$1] = $2; next } ($1 in b) { $4 = b[$1] } { print }' \
  "$D/rank.tsv" "$D/rows.tsv" > "$D/rows.new" && mv "$D/rows.new" "$D/rows.tsv"
n1_groom_ledger_upsert "$D/rows.tsv" && echo ledger=ok || echo ledger=failed
```
