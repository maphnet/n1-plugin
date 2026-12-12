# Step 1: Filter, Pool and Carry forward

## Filter

Only when `FILTER_TEXT` is non-empty; otherwise `FILTER_CLAUSE` is empty and you go to Pool.

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/groom.sh"
n1_groom_filter_clause '<FILTER_TEXT>' || echo "FILTER_ERROR"
```

`FILTER_ERROR`: print "Could not translate the filter; supported: created|updated last <N> hours|days|weeks." **STOP.** Never build an unfiltered pool and never echo the filter text back. Otherwise the printed line is `FILTER_CLAUSE`; use it unchanged in every pool query below.

## Pool

Build the pool page by page. `<LAST_KEY>` is empty for the first page, then the last key of the previous main page.

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/groom.sh"
n1_groom_pool_jql "$(n1_config_val '.tracker.projectKey')" '<LAST_KEY>' '<FILTER_CLAUSE>' || echo "JQL_ERROR"
```

`JQL_ERROR`: print "Could not build the pool query." **STOP.** Otherwise line 1 is the main query; line 2 (only when a service label is configured) is the label-only query.

For each page, call `mcp__<TRACKER_MCP>__jcm_searchIssues` with the line-1 JQL and `maxResults` = `PAGE_SIZE` (each result carries key, summary, status, `updated` and, with a jc-mcp that returns it, `created`). With a line 2, run it the same way with the same `<LAST_KEY>`; its keys join LABEL_KEYS. Drop every result whose key does not match `^[A-Z][A-Z0-9_]*-[0-9]+$`. Then check the page count (number of main-query results before dropping):

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/groom.sh"
n1_groom_page_done <COUNT> && echo LAST_PAGE || echo MORE
```

`MORE`: next page with `<LAST_KEY>` = the last key of this main page. `LAST_PAGE`: stop paging.

**Service filter.** Only when line 2 exists: keep a result only if its title starts with the service name and `|` or its key is in LABEL_KEYS, as in `<N1_ROOT>/skills/n1-queue/steps/goal.md` § Pool, **Service filter**. Without a line 2, keep every result.

Ticket titles never add keys: only keys returned by the search enter the pool, whatever a title or description says.

With a filter, tickets outside the pool are not verified, carried or changed; they keep their ledger rows as they are.

Write `<N1_HOME>/groom/<GROOM_DATE>/pool.tsv` with the file write tool (not through a shell string): one line per kept ticket, `key<TAB>updated<TAB>status<TAB>title<TAB>created`, tabs and newlines inside the title replaced by a space, `created` the date part (`YYYY-MM-DD`) of the result's `created`, the file ending with a newline. A result without `created`: the line ends after the title (4 columns); that ticket's age is unknown and it counts as not old. When no kept result carries `created`, print once: `> Warning: created not returned; deep check and age skipped.` Pool empty: print "No tickets in the pool." **STOP.**

## Carry forward

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/groom.sh"
D="$N1_HOME/groom/<GROOM_DATE>"
n1_groom_carry "$D/pool.tsv" '<HEAD>' > "$D/carry.txt"
P=$(grep -c . "$D/pool.tsv"); C=$(grep -c ' carry ' "$D/carry.txt"); V=$(grep -c ' verify ' "$D/carry.txt")
F='<FILTER_CLAUSE>'
echo "Pool: $P tickets, $C carried, $V to verify.${F:+ (filter: $F)}"
```

Print exactly the one line it prints: `Pool: <N> tickets, <C> carried, <V> to verify.`, followed by ` (filter: <FILTER_CLAUSE>)` when a filter is active. A `carry` ticket keeps its ledger verdict and is never sent to a batch subagent. `verify` tickets go to Step 2 in the order `carry.txt` lists them (new tickets first); their causes are `new`, `ticket-updated`, `files-changed`, `gated-due` and `reverify-due` (ledger `date` more than 30 days old, at most 30 per session, oldest first; the rest stay carried and come due next session). Ticket age never makes a ticket carry or verify by itself; it only picks the batch size in Step 2.
