# Procedure: Spawn Offer (N1-784)

Start Orca workers for ticket keys: each runs `/n1:n1-start <KEY> --no-handoff` in a new workspace of the repo that owns the key. Callers: n1-finish § Spawn Offer (follow-ups), `references/blocker-check.md` § Workers (blockers), `references/freeform-ticket-filing.md` F9 (n1-run).

Inputs from the caller: `KIND` (`follow-ups` | `blockers`), a list of `<KEY> <home> <title>` (home = absolute `~/.n1/<slug>` dir; `-` = unresolved), `MAIL` (`yes` only on the blocker auto path), `P` (parent ID or empty).

## § Preconditions

Only the main session runs this procedure; the tail-worker never reaches it (D10). Run:

```bash
source ~/.n1/preamble.sh
if [ "${N1_HEADLESS:-}" = 1 ] || [ -n "${N1_QUEUE_RUN_ID:-}" ] || ! n1_orca_active; then echo offer:skip; else echo offer:go; fi
```

`offer:skip` or an empty list: print nothing, ask nothing, return.

## § Offer

One question in the layout of `<N1_ROOT>/references/question-format.md`. Above the options, list one line per key: `<KEY> <title>`. Do not list unresolved keys as options. Print them after § Start instead.

### Follow-ups

    Start Orca workers for the filed follow-ups?
    1 — None (Recommended): follow-ups are filed to be picked up later; n1-start Gate 3 only reports them (`skills/n1-start/procedures/output-gates.md:73`)
    2 — All <N>: works when every follow-up should start now, each in its own workspace
    3 — Pick: works when only some should start; the reply is free text with the keys

### Blockers

    Start Orca workers for the open blockers?
    1 — All <N> (Recommended): <ID> cannot proceed until they finish (`references/blocker-check.md:82` ends the run blocked)
    2 — Pick: works when only some should start; the reply is free text with the keys
    3 — None: works when the blockers are worked on elsewhere

For a Pick reply, keep only the keys in the listed set and ignore any other text. For None, return.

## § Start

Run once per chosen key, in order, with no further question. Use a home only when its slug (the basename) matches `[A-Za-z0-9._-]+`; otherwise treat it as unresolved `-` and do not run the call for that key:

```bash
source ~/.n1/preamble.sh
K="<KEY>"; H="<home>"; MAIL=<yes|no>; P="<parent ID or empty>"
n1_spawn_worker "$K" "$H" "$MAIL" "$P"
```

Print one line per key (D6: no progress feed):
- `spawn:ok <name> ...`: `<KEY>: workspace <name> in <basename of home>`
- `spawn:skip (<reason>)`: `<KEY>: already running (<reason>)`
- `spawn:failed (<reason>)` or unresolved home `-`: `<KEY>: Start it yourself: /n1:n1-start <KEY>`, plus ` in <repoPath>` when the home's config has one.

A failure never stops the caller.
