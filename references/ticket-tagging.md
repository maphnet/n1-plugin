# Procedure: Ticket Tagging

Applies to every tracker create call N1 makes: n1-ticket, n1-refine children, n1-start brain-dump creation and investigation follow-ups, n1-finish telemetry follow-ups, follow-up filing (`followup-filing.md` § File), and n1-run or ad hoc creation (`ticket-scope.md` § Create-call parameters). A ticket whose work lives in another repo gets that repo's tagging or none, never the current project's (§ Resolve `TARGET_REPO`). Creation only: an adopted ticket (n1-refine Adopt) or any existing ticket is never re-tagged or labeled with the service label. The readiness label and the `need-refine` label (both § Readiness label) are the only N1 label writes to an existing ticket.

## § Resolve

Run before building the create call(s), once per distinct `TARGET_REPO`:

```bash
source ~/.n1/preamble.sh
TARGET_REPO='<repo slug, or empty for the current repo>'
TAG_CFG=$(n1_config_file)
if [ -n "$TARGET_REPO" ] && [ "$TARGET_REPO" != "$(basename "$(n1_home)")" ]; then
    case "$TARGET_REPO" in
        *[!a-z0-9._-]*|.|..) TAG_CFG=/dev/null/none; echo "> Warning: Unknown repo '$TARGET_REPO': ticket not tagged" ;;
        *) TAG_CFG="$HOME/.n1/$TARGET_REPO/config.json" ;;
    esac
fi
TAGGING_ENABLED=$(n1_config_val '.ticketTagging.enabled' "$TAG_CFG")
TAGGING_SERVICE=$(n1_config_val '.ticketTagging.service' "$TAG_CFG")
TAGGING_LABEL=$(printf '%s' "$TAGGING_SERVICE" | tr '[:upper:]' '[:lower:]' | tr -s ' \t' '-' | tr -cd 'a-z0-9._-' | sed 's/^[-._]*//; s/[-._]*$//')
[ "$TAGGING_ENABLED" = true ] || TAGGING_LABEL=
printf 'TAGGING_ENABLED=%s\nTAGGING_SERVICE=%s\nTAGGING_LABEL=%s\nEDIT_OP=%s\n' "$TAGGING_ENABLED" "$TAGGING_SERVICE" "$TAGGING_LABEL" "$(n1_config_val '.tracker.operations.editTicket')"
```

`TARGET_REPO` is the `~/.n1/<slug>` directory name of the repo the ticket's work lives in, the same value as `relatedProjects.projects[].slug`. Callers that create tickets for one repo only (n1-ticket, follow-ups, n1-finish, n1-start, ad hoc) leave it empty. Write the value into the single-quoted assignment only when it matches `[a-z0-9._-]+`; otherwise write `invalid`.

- Empty, or equal to the current project's slug: the current project's `ticketTagging`, as before.
- Another repo: that repo's `~/.n1/<slug>/config.json` `ticketTagging`. A missing file, an absent or disabled `ticketTagging`, or an invalid value leaves the ticket untagged: no prefix, no `**Service:**` line, no label. Never fall back to the current project's service for another repo's ticket.
- `EDIT_OP` always comes from the current project: the tracker is the same.

Read every value from the output. Tagging is active only when `TAGGING_ENABLED` is `true` and `TAGGING_SERVICE` is non-empty. When active:

- `summary` = `<TAGGING_SERVICE> | <title>`; skip the prefix if the title already starts with `<TAGGING_SERVICE> |`.
- Prepend a `**Service:** <TAGGING_SERVICE>` line to the description.

Otherwise `summary` = title as-is, no `**Service:**` line, no label.

`TAGGING_LABEL` is the service lowercased, whitespace runs turned into `-`, every character outside `a-z0-9._-` dropped (non-ASCII letters included), leading and trailing `-`, `.`, `_` trimmed: Jira labels cannot contain spaces. An empty result means no label; the prefix and the `**Service:**` line still apply. Labels share the namespace n1-queue tag intake searches (`labels = "<tag>"`): a service named like a queue tag would make every N1-created ticket match it. Nothing refuses this collision today: choose a service name that differs from every queue tag.

## § Label after create

Run after the create call succeeds and the new key is known, before any assign, link or marker step. Use the `TAGGING_LABEL` of the § Resolve run for this ticket's `TARGET_REPO`; skip when it is empty.

- **Jira, create op (`tracker.operations.createIssue`) starts with `jcm_`** (jc-mcp; its create call has no labels parameter): if `EDIT_OP` is empty, emit `> Warning: Could not label <KEY> with <TAGGING_LABEL>: tracker.operations.editTicket is not configured` and continue. Otherwise call `mcp__<TRACKER_MCP>__<EDIT_OP>` with `issueKey: <KEY>` and `update: {"labels":[{"add":"<TAGGING_LABEL>"}]}`. Never pass labels under `fields`: `fields` replaces the whole label list, and `fields` plus `update` on the same field is rejected. A tool error or an `ok:false` response (for example a declined write confirmation) is a failure: emit `> Warning: Could not label <KEY> with <TAGGING_LABEL>: <error or message>` and continue. No retry, no rollback, never block; the label result never changes what later steps do (same as the assign step).
- **YouTrack:** no label operation. Emit `> Warning: Service label skipped: YouTrack has no label operation (prefix and **Service:** line still applied)` once per run, not per ticket, and continue.
- **Jira, any other create op, ticket created through `mcp__<VERSION_MCP>__jcm_createIssue`** (n1-refine children on a Rovo tracker with a jc-mcp version server): the ticket was created by jc-mcp, so label it with `mcp__<VERSION_MCP>__jcm_editIssue` using the same `issueKey` and `update` arguments and the same failure handling.
- **Jira, any other create op, created through the tracker's own op** (Atlassian Rovo `createJiraIssue`): no label; the prefix and the `**Service:**` line still apply.

## § Readiness label

Written by n1-refine (`skills/n1-refine/steps/03-write.md` Step 3) on the refined ticket after its description Write succeeded, and on the simple-ticket exit (`skills/n1-refine/steps/02-loop.md` Step 2b), which writes no description; read by n1-queue goal mode (`skills/n1-queue/steps/goal.md` § Pool) through label searches. The label is the verdict at the last refine: a re-refine replaces it, and nothing clears it when the ticket text changes later.

- **Names:** `n1-ready` for `Executable without questions: yes`; `n1-not-ready` for `Executable without questions: no — N open`. Fixed, not configurable, and reserved: never use either as a queue tag or service name (labels share the queue tag namespace, § Resolve).
- **`need-refine`:** written by n1-groom Apply (`skills/n1-groom/steps/05-apply.md` § Labels) on REFINE-verdict tickets after the user approves, with `update: {"labels":[{"add":"need-refine"}]}` and the routing and failure handling below; listed by a bare `/n1:n1-refine` (`skills/n1-refine/steps/00-pick.md`); removed by every readiness write. Fixed and reserved like the readiness names: never use `need-refine` as a queue tag or service name.
- **Jira, `EDIT_OP` starts with `jcm_`:** one `mcp__<TRACKER_MCP>__<EDIT_OP>` call with `issueKey: <KEY>` and, for `yes`, `update: {"labels":[{"add":"n1-ready"},{"remove":"n1-not-ready"},{"remove":"need-refine"}]}`; for `no`, `update: {"labels":[{"add":"n1-not-ready"},{"remove":"n1-ready"},{"remove":"need-refine"}]}`. Add and remove in one `update` leave exactly one readiness label and clear `need-refine`; removing an absent label is a no-op. Never pass labels under `fields`.
- **Jira, any other `EDIT_OP`, `VERSION_MCP` set** (Atlassian Rovo with a jc-mcp version server): the same `issueKey` and `update` arguments through `mcp__<VERSION_MCP>__jcm_editIssue`; this readiness write never uses the Rovo edit op, whose `update` support is unverified.
- **Jira, any other `EDIT_OP`, `VERSION_MCP` empty:** emit `> Warning: Readiness label skipped: no jc-mcp edit operation` once per run, not per ticket, and continue.
- **YouTrack:** no label operation. Emit `> Warning: Readiness label skipped: YouTrack has no label operation` once per run, not per ticket, and continue.
- **Failure:** a tool error or an `ok:false` response emits `> Warning: Could not label <KEY> with <label>: <error or message>` and continues. No retry, no rollback, never block; the verdict line is still printed.
