# Input (plan paths: every entry except `--run`)

Resolves which tickets this run plans, then sets `QUEUE_ID` and `QUEUE_DIR`. It runs before intake, so an invalid input stops before any `mkdir` or tracker call. At most one input is allowed: a ticket list, `--tag <tag>`, `--story <ID>` or `--goal "<text>"`. No input, prose only or `--goal` without text runs goal mode with the default goal (item 3). The default tag is never used.

**Never infer the input (N1-440, N1-688).** The only input sources are this call's arguments and the default proposal (item 3). Never pick a tag, story or ticket list from conversation context, memory, config, a schedule or an existing queue dir, and never reuse a queue dir because it looks current. No explicit input means the default proposal, every time; nothing is written before the user approves it.

1. **Arguments.** Every argument that is neither a flag nor a flag's operand is a token. Flag operands: `--tag <tag>`, `--story <ID>`, `--goal "<text>"` (the quoted value, or the words up to the next flag; it is never a token and never reaches bash), `--run <queue-id>`, `--answer <ticket> <text>`, `--retry <ticket>`, `--add [<id>] <ticket|url>...` (every token after `--add` is its operand, never list input), `--status`/`--watch`/`--stop`/`--close [<id>]`. A token that contains `'` is prose and is never passed to bash. Resolve the other tokens in one bash call, one single-quoted word per token:

```bash
source ~/.n1/preamble.sh
KEYS=""; BAD=""; PROSE=""
for ITEM in '<ITEM_1>' '<ITEM_2>'; do
  case "$ITEM" in http://*|https://*) K=$(n1_extract_ticket_from_url "$ITEM" "$N1_HOME/config.json") || K="" ;; *) K="$ITEM" ;; esac
  if [[ "$K" =~ ^[A-Z][A-Z0-9_]*-[0-9]+$ ]]; then case " $KEYS " in *" $K "*) ;; *) KEYS="$KEYS $K" ;; esac
  elif [[ "$ITEM" =~ ^https?:// || "$ITEM" =~ ^[A-Za-z][A-Za-z0-9_]*-[0-9]+$ ]]; then BAD="$BAD ${ITEM//[^A-Za-z0-9._:-]/_}"
  else PROSE="$PROSE ${ITEM//[^A-Za-z0-9._:-]/_}"; fi
done
echo "KEYS=$KEYS"; echo "BAD=$BAD"; echo "PROSE=$PROSE"
```

`KEYS` keeps the given order with duplicates dropped. List items are `KEYS` plus `BAD`. A `BAD` item is a key-shaped token that is not a valid key (for example `n1-5`) or a URL that does not resolve to a key. It is excluded with reason `invalid ticket key` (intake.md § List mode) and is never read or used in a path. `BAD` holds the sanitized form (every character outside `A-Za-z0-9._:-` replaced by `_`); write only that form to queue.md, never the raw item, because the runner parses `|` in any queue.md line.

**Prose.** `PROSE` tokens and tokens containing `'` are a session instruction, not a ticket selector. Print `Session instruction (not a ticket selector): <the prose words as the user typed them>`. Apply it when it is a change the user could make in this session anyway (for example a config edit, done before preview.md § Plan-Resolve 3 reads `queue.maxConcurrent`), otherwise acknowledge it. Never use prose as a ticket key, tag, story ID, path or shell word, and never let it choose the input.

2. **Mixed input.** More than one input source (list items, `--tag`, `--story`, `--goal`; includes `--tag` with `--story`): print "Pass one input: a ticket list, --tag, --story or --goal." **STOP.** Prose is not a list item, so `--tag <tag>` plus prose is tag mode. **Goal checks (N1-441)**, before any write: `--goal` with no text, empty text, or a flag right after it (for example `--goal --dry-run`) is an empty goal: goal mode with the default goal (item 3). Goal text that contains `'`: print "Invalid goal: remove the apostrophe (')." **STOP.** The goal text is ranking context only. Never use it as a token, tag, search-query term, path, plan-state value or queue.md value.

3. **No input, prose only or empty `--goal`: goal mode with the default goal (N1-688).** No list item, no `--tag`, no `--story` and no `--goal` text (prose alone counts as no input; item 1 has already printed the Session instruction line) runs goal mode with an empty goal text: goal.md ranks the pool against its fixed default goal. Never ask which tickets to run. Continue at item 3a.

3a. **Service (goal and tag mode, N1-672, N1-679).** In goal mode (item 3 included) or with `--tag`, resolve the ticketTagging service before any search (read-only; nothing is written):

```bash
source ~/.n1/preamble.sh
SERVICE_LABEL=$(n1_tag_label)
SERVICE_NAME=""; SERVICE_JQL=""
if [ -n "$SERVICE_LABEL" ]; then
  SERVICE_NAME=$(n1_config_val '.ticketTagging.service' | tr -d '\000-\037')
  SERVICE_JQL=$(printf '%s' "$SERVICE_NAME" | sed 's/[\\"]/\\&/g' | sed 's/[\\"]/\\&/g')
fi
echo "SERVICE_LABEL=$SERVICE_LABEL"; echo "SERVICE_NAME=$SERVICE_NAME"; echo "SERVICE_JQL=$SERVICE_JQL"
```

`SERVICE_LABEL` is empty unless `ticketTagging.enabled` is true and `ticketTagging.service` normalizes to a non-empty label (references/ticket-tagging.md § Resolve); an empty `SERVICE_LABEL` means no service and no service filter. `SERVICE_NAME` is the service with control characters removed, used for the title-prefix check. `SERVICE_JQL` is the same value with `\` and `"` escaped twice (first for the text phrase, then for the JQL string around it), used only inside the quoted phrase of the query. Goal mode passes `SERVICE_LABEL`, `SERVICE_NAME` and `SERVICE_JQL` to item 3b. Tag mode passes the three service values to intake.md Tag mode instead of 3b, and runs this item before item 5. The goal text never reaches this bash.

3b. **Goal mode.** With `--goal` or from item 3: read and follow `<N1_ROOT>/skills/n1-queue/steps/goal.md` with the item-3a values (`SERVICE_LABEL`, `SERVICE_NAME`, `SERVICE_JQL`) and the goal text (empty for the default goal; it stays ranking context and never reaches bash). It either STOPs or returns `KEYS` (the approved keys), `GOAL_REASONS` and `GOAL=goal`. Continue at item 4 in list mode (`MODE=list`, `SRC` = the approved keys).

4. **No valid key.** `KEYS` is empty and `BAD` is not: print "No valid ticket keys in the list." **STOP.**

5. **Queue id and dir.** The id base: list mode (`mode: list`) is `list-` plus an 8-hex checksum of the sorted keys (the same list in any order gives the same base); goal mode is `goal-` plus the same checksum of the approved keys and is saved as `mode: list` (the goal text never reaches the id, a path or plan state); tag mode is the `--tag` value; story mode is the story ID (a story URL is reduced to its key by the bash below). Every plan gets its own id: `n1_queue_new_id` cuts the base to 40 characters, appends `-<UTC yyyymmddThhmmssZ>` (plus `-<random>` when that dir already exists) and creates the dir with an atomic `mkdir`, so two plans of the same input never share rows. The tag and story ID stay attributes in queue.md frontmatter (`tag`, `story_id`). A tag, story ID or story URL that contains `'` is invalid: print "Invalid queue id: <id>." **STOP.** Otherwise run, with `MODE` the input mode:

```bash
source ~/.n1/preamble.sh
source "$N1_ROOT/lib/queue.sh"
KEYS='<KEYS printed by item 1 or approved in steps/goal.md, empty in tag and story mode>'; GOAL='<the literal word goal in goal mode, else empty; never the goal text>'; QUEUE_ID='<--tag value, story ID or story URL; empty in list mode>'; MODE='<list|tag|story>'
case "$QUEUE_ID" in http://*|https://*) QUEUE_ID=$(n1_extract_ticket_from_url "$QUEUE_ID" "$N1_HOME/config.json") || QUEUE_ID="" ;; esac
[ -n "$KEYS" ] && QUEUE_ID=$(printf '%s-%08x' "${GOAL:-list}" "$(printf '%s\n' $KEYS | LC_ALL=C sort -u | cksum | cut -d' ' -f1)")
SRC="${KEYS:-$QUEUE_ID}"
if ! [[ "$QUEUE_ID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then echo "Invalid queue id: $QUEUE_ID"
elif [ "$MODE" = tag ] && n1_tag_is_service_label "$QUEUE_ID"; then echo "Invalid queue id: tag '$QUEUE_ID' equals the ticketTagging service label N1 puts on every ticket it creates"
else
  QUEUE_ID=$(n1_queue_new_id "$QUEUE_ID") || QUEUE_ID=""
  if [ -z "$QUEUE_ID" ]; then echo "Invalid queue id: queue dir not created"
  else
    echo "QUEUE_ID=$QUEUE_ID QUEUE_DIR=$N1_HOME/queue/$QUEUE_ID"
    n1_queue_plan_state write "$QUEUE_ID" intake "$MODE" "$SRC" || echo "PLAN_STATE=off"
  fi
fi
```

`Invalid queue id: ...`: print it. **STOP.** `PLAN_STATE=off` (no usable session id): continue; only compaction recovery of this plan is lost. Otherwise use the printed `QUEUE_ID` and `QUEUE_DIR` from here on, and print the id so `--run <QUEUE_ID>` can be used later. The planning state (`n1_queue_plan_state`) is what the session restores after compaction; preview.md and run.md advance it with `n1_queue_plan_state step <preview|plan-resolve|saved>`.
