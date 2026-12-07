# Ticket Status Watch (n1-run)

Loaded from `SKILL.md` § Execute when the user asks to re-check or wait for tracker tickets, or the final report waits on named open tickets. Read-only: one background shell checks the open tickets every 30 minutes for at most 3 hours with no model turn between checks, then reports once. It ends with the session. A status re-check is not an investigation: `procedures/ticket-comment.md` does not apply to it.

## 1. Now

Keep only keys that match `^[A-Z][A-Z0-9_]*-[0-9]+$`; never write any other key, a title or a status into a command.

```bash
source ~/.n1/preamble.sh
printf 'TRACKER_MCP=%s\nREAD_OP=%s\nCLOUD_ID=%s\nDEPLOYED_STATUS=%s\nHEADLESS=%s\n' "$(n1_config_val '.tracker.mcp')" "$(n1_config_val '.tracker.operations.readTicket')" "$(n1_config_val '.tracker.cloudId')" "$(n1_config_val '.tracker.statuses.deployed')" "${N1_HEADLESS:-}"
```

Read each kept ticket once via `mcp__<TRACKER_MCP>__<READ_OP>` (Jira: include `cloudId`) and print one line `<KEY> <status>` per ticket. A failed read, or an empty `TRACKER_MCP` or `READ_OP`, prints `<KEY> unknown`. A ticket is resolved when its status category is Done or its status equals `DEPLOYED_STATUS`; every other ticket is open.
- All resolved: print `All named tickets are resolved.` and continue with the user's request. Start no watch.
- `N1_HEADLESS=1`: print the status lines and start no watch.
- Otherwise continue with § 2 for the open keys.

## 2. Mode

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/memory.sh"; source "$N1_ROOT/lib/ticket-watch.sh"; source "$N1_ROOT/lib/poll.sh"
n1_blocker_watch_mode | cut -d' ' -f1
```

Output `pr-only`: print once `Status watch: no tracker HTTP endpoint, checking PR state only.`

## 3. Launch

A new watch supersedes any earlier watch of this session, so list every key that is still open, including keys of an earlier watch. Run in the background this one command, with the open keys as separate trailing arguments (they arrive as argv, never inside the quoted script):

```bash
source ~/.n1/preamble.sh
bash -c 'source ~/.n1/preamble.sh; source "$N1_ROOT/lib/memory.sh"; source "$N1_ROOT/lib/ticket-watch.sh"; source "$N1_ROOT/lib/poll.sh"; n1_ticket_status_watch "$@"' _ <KEY> [<KEY>...]
```

Then print `Watching <KEYS> every 30 min for up to 3h; I will report when all are resolved.` No offer, no question. Do not wait for the watch; finish the rest of the request.

## 4. Notice

When the background command exits, read its one output line. Ask nothing.
- `RESOLVED <KEYS>`: print `Resolved: <KEYS>.` If the user named an action for this moment in this session, carry out that action, and only an action the user named in this session. Otherwise print the next step and stop.
- `TIMEOUT resolved: <A>; open: <B>`: print `Resolved: <A>. Still open: <B>.` and `Say "keep watching" to start another 3h watch.` Stop.
- The user says "keep watching": run § 1-3 again with the open keys.
- Empty output: a newer watch of this session superseded this one. Do nothing.
- `ERROR bad-key` or any other output: print `Status watch stopped: <line>.` Stop.

## Never

On a notice, never:
- start `/n1:n1-start`, `/n1:n1-queue` or any other pipeline run the user did not request in this session;
- change a ticket status;
- post a tracker comment.
