#!/usr/bin/env bash
# lib/ticket-step.sh (N1-476): deterministic bodies of skills/n1-start/steps/ticket.md blocks.
# Requires lib/preamble.sh first. Needs $N1_HOME and $ID. Never calls n1_step_begin/n1_step_end (ticket.md keeps them).
# Input: the product-analyst return, written by the model to $N1_HOME/memory/$ID/ticket-return.md with the file-write
# mechanism; tracker text never appears in a shell string.
_n1_ticket_step_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$_n1_ticket_step_dir/context.sh"
source "$_n1_ticket_step_dir/memory.sh"   # N1-733: _n1_created_epoch

_n1_ticket_parse() {
    # Usage: _n1_ticket_parse <type override> — sets the caller's locals (dynamic scope) from ticket-return.md:
    # RET INTAKE_RESULT TITLE TYPE_OVERRIDE RESOLVED_TYPE TYPE_MATCHED_BY LINKED_ERROR_URL ISSUE_TYPE SUBTASK_COUNT ORIGINAL_STATUS VARIANT.
    local rt="$N1_HOME/memory/$ID/.resolved-type" TAGS_CSV TYPE_FIELD tl
    case "$1" in *[!a-z-]*) TYPE_OVERRIDE="" ;; *) TYPE_OVERRIDE="$1" ;; esac  # type names only; a placeholder is ignored
    RET=""; [ -f "$N1_HOME/memory/$ID/ticket-return.md" ] && RET=$(cat "$N1_HOME/memory/$ID/ticket-return.md")
    INTAKE_RESULT=$(grep -m1 '^intake-result: ' <<<"$RET" | sed 's/^intake-result: //')
    [ -n "$INTAKE_RESULT" ] || INTAKE_RESULT='{"title":null,"tags":[],"type":"task"}'
    TITLE=$(jq -r '.title // empty' <<<"$INTAKE_RESULT" 2>/dev/null)
    LINKED_ERROR_URL=$(jq -r '.linked_error.issueUrl // empty' <<<"$INTAKE_RESULT" 2>/dev/null)
    TAGS_CSV=$(echo "$INTAKE_RESULT" | sed 's/.*"tags" *: *\[//;s/\].*//' | tr -d '"' | tr -d ' ')
    TYPE_FIELD=$(echo "$INTAKE_RESULT" | sed 's/.*[,{] *"type": *"\([^"]*\)".*/\1/')
    ISSUE_TYPE=$(echo "$INTAKE_RESULT" | sed -n 's/.*"issue_type": *"\([^"]*\)".*/\1/p' | tr '[:upper:]' '[:lower:]')
    # N1-577: intake `type` never carries spike; the raw Jira issue type "Spike" feeds the investigation type_field rule.
    [ "$ISSUE_TYPE" = spike ] && TYPE_FIELD=spike
    [ -n "$LINKED_ERROR_URL" ] && TYPE_FIELD=bug
    n1_resolve_type "$TITLE" "$TAGS_CSV" "$TYPE_FIELD" "$TYPE_OVERRIDE" > "$rt" 2>/dev/null || true
    RESOLVED_TYPE=$(cat "$rt" 2>/dev/null); rm -f "$rt"; TYPE_MATCHED_BY="${N1_TYPE_MATCHED_BY:-}"
    tl=",$(tr '[:upper:]' '[:lower:]' <<<"$TAGS_CSV"),"
    if [ "$RESOLVED_TYPE" = investigation ] && { [ "$ISSUE_TYPE" = spike ] || [[ "$tl" == *,spike,* ]]; }; then VARIANT=spike; else VARIANT=""; fi
    SUBTASK_COUNT=$(echo "$INTAKE_RESULT" | sed -n 's/.*"subtask_count": *\([0-9]*\).*/\1/p')
    ORIGINAL_STATUS=$(echo "$INTAKE_RESULT" | sed -n 's/.*"original_status": *"\([^"]*\)".*/\1/p')
}

n1_ticket_intake() {
    # Usage: n1_ticket_intake '<type override or empty>' — prints TITLE=, LINKED_ERROR_URL=, RESOLVED_TYPE=,
    # TYPE_MATCHED_BY=, INVESTIGATION_DETECTED=, ISSUE_TYPE=, IS_STORY=, ORIGINAL_STATUS=, VARIANT=, QUEUE_RUN_ID=, HEADLESS=.
    local RET INTAKE_RESULT TITLE TYPE_OVERRIDE RESOLVED_TYPE TYPE_MATCHED_BY LINKED_ERROR_URL ISSUE_TYPE SUBTASK_COUNT ORIGINAL_STATUS VARIANT
    local INVESTIGATION_DETECTED=false IS_STORY=false
    _n1_ticket_parse "${1:-}"
    [ "$RESOLVED_TYPE" = "investigation" ] && INVESTIGATION_DETECTED=true || { [ -z "$TYPE_OVERRIDE" ] && n1_title_hints_investigation "$TITLE" && echo "Hint: title looks like investigation; re-run with --type investigation; continuing as ${RESOLVED_TYPE}."; }
    case "$ISSUE_TYPE" in epic) IS_STORY=true ;; story) ;; *) [ "${SUBTASK_COUNT:-0}" -gt 0 ] && ! grep -q '### Parent Context' "$N1_HOME/memory/$ID/ticket.md" 2>/dev/null && IS_STORY=true ;; esac
    printf 'TITLE=%s\nLINKED_ERROR_URL=%s\n' "$TITLE" "$LINKED_ERROR_URL"
    printf 'RESOLVED_TYPE=%s\nTYPE_MATCHED_BY=%s\nINVESTIGATION_DETECTED=%s\n' "$RESOLVED_TYPE" "$TYPE_MATCHED_BY" "$INVESTIGATION_DETECTED"
    printf 'ISSUE_TYPE=%s\nIS_STORY=%s\nORIGINAL_STATUS=%s\nVARIANT=%s\n' "$ISSUE_TYPE" "$IS_STORY" "$ORIGINAL_STATUS" "$VARIANT"
    printf 'QUEUE_RUN_ID=%s\nHEADLESS=%s\n' "${N1_QUEUE_RUN_ID:-}" "${N1_HEADLESS:-}"
    return 0
}

_n1_ticket_write_url() {
    # Writes overview.md ticket_url (<site>/browse/<ID>) from $N1_HOME/memory/$ID/instance-url.txt (the jcm_getIssue `url` field, site base
    # or issue URL, written by the model with the file-write mechanism) when tracker.mcp is set. Absent file, no tracker or a URL with shell/space characters: write nothing.
    local f="$N1_HOME/memory/$ID/instance-url.txt" base
    [ -f "$f" ] || return 0
    base=$(head -n1 "$f" | tr -d '\r'); base="${base%/}"; base="${base%/browse/$ID}"; rm -f "$f"
    case "$base" in http://*|https://*) ;; *) return 0 ;; esac
    case "$base" in *[[:space:]\'\"\$\`\\]*) return 0 ;; esac
    [ -n "$(n1_config_val ".tracker.mcp")" ] || return 0
    n1_write_frontmatter "$N1_HOME/memory/$ID/overview.md" "ticket_url" "$base/browse/$ID"
}

_n1_ticket_write_created() {
    # N1-733: writes overview.md ticket_created from $N1_HOME/memory/$ID/created.txt (the jcm_getIssue `created` field, written by the
    # model with the file-write mechanism); the second ID-reuse signal read by n1_memory_reuse_check. Absent file or a non-ISO value: write nothing.
    local f="$N1_HOME/memory/$ID/created.txt" v
    [ -f "$f" ] || return 0
    v=$(head -n1 "$f" | tr -d '\r'); rm -f "$f"
    [ -n "$(_n1_created_epoch "$v")" ] || return 0
    n1_write_frontmatter "$N1_HOME/memory/$ID/overview.md" "ticket_created" "$v"
}

n1_ticket_persist() {
    # Usage: n1_ticket_persist '<type override or empty>' — after the final <ID>: ticket.md dependency check, return signals,
    # overview.md frontmatter (tier, type, type_matched_by, variant, story, original_status, story_convert, ticket_url, ticket_created), ticket context.
    # Prints TIER= (return's tier:, default standard), SESSION_NAME=, ASSIGN_TO_CREATOR= and ADD_TO_SPRINT=yes|no (yes only with tracker.mcp and tracker.addToSprint=true).
    local RET INTAKE_RESULT TITLE TYPE_OVERRIDE RESOLVED_TYPE TYPE_MATCHED_BY LINKED_ERROR_URL ISSUE_TYPE SUBTASK_COUNT ORIGINAL_STATUS VARIANT
    local SIGNAL_LINE PAIRS MAX SESSION_NAME SC TIER TYPE ASSIGN_TO_CREATOR ADD_TO_SPRINT
    _n1_ticket_parse "${1:-}"
    n1_verify_dependencies "$N1_HOME/memory/$ID" ticket.md
    SIGNAL_LINE=$(grep -m1 '^n1:signals ' <<<"$RET")
    # shellcheck disable=SC2086 # PAIRS splits into key=value words on purpose
    [ -n "$SIGNAL_LINE" ] && { PAIRS=$(sed 's/^n1:signals //' <<<"$SIGNAL_LINE"); n1_write_signals "$N1_HOME/memory/$ID/ticket.md" $PAIRS; }
    TITLE=$(grep -m1 '^title: ' <<<"$RET" | sed 's/^title: //')
    TIER=$(grep -m1 '^tier: ' <<<"$RET" | sed 's/^tier: *//'); TYPE="$RESOLVED_TYPE"
    case "$TIER" in simple|standard|complex) ;; *) TIER=standard ;; esac # ticket-context.sh is sourced later: enum only
    n1_write_frontmatter "$N1_HOME/memory/$ID/overview.md" "tier" "$TIER"
    MAX=$(( 50 - ${#ID} - 1 )); SESSION_NAME="$ID${TITLE:+ ${TITLE:0:$MAX}}"
    n1_write_frontmatter "$N1_HOME/memory/$ID/overview.md" "type" "$RESOLVED_TYPE"
    n1_write_frontmatter "$N1_HOME/memory/$ID/overview.md" "type_matched_by" "$TYPE_MATCHED_BY"
    if [ -n "$VARIANT" ]; then n1_write_frontmatter "$N1_HOME/memory/$ID/overview.md" "variant" "$VARIANT"
    elif grep -q '^variant: .' "$N1_HOME/memory/$ID/overview.md" 2>/dev/null; then n1_write_frontmatter "$N1_HOME/memory/$ID/overview.md" "variant" "" # clear stale variant on re-run
    fi
    [ -n "${N1_STORY_ID:-}" ] && n1_write_frontmatter "$N1_HOME/memory/$ID/overview.md" "story" "$N1_STORY_ID"
    [ -n "$ORIGINAL_STATUS" ] && [ "$ORIGINAL_STATUS" != "Not specified" ] && n1_write_frontmatter "$N1_HOME/memory/$ID/overview.md" "original_status" "$ORIGINAL_STATUS"
    SC=$(tr -d '\\\r\n' 2>/dev/null < "$N1_HOME/memory/$ID/.story-convert"); rm -f "$N1_HOME/memory/$ID/.story-convert"; [ -n "$SC" ] && n1_write_frontmatter "$N1_HOME/memory/$ID/overview.md" "story_convert" "$SC"
    _n1_ticket_write_url; _n1_ticket_write_created
    n1_write_context
    echo "TIER=$TIER"; echo "SESSION_NAME=$SESSION_NAME"
    ASSIGN_TO_CREATOR=$(n1_config_val ".tracker.assignToCreator"); ADD_TO_SPRINT=no
    [ -n "$(n1_config_val ".tracker.mcp")" ] && [ "$(n1_config_val ".tracker.addToSprint")" = true ] && ADD_TO_SPRINT=yes   # opt-in boolean, off by default (n1-init 03-tracker.md)
    printf 'ASSIGN_TO_CREATOR=%s\nADD_TO_SPRINT=%s\n' "$ASSIGN_TO_CREATOR" "$ADD_TO_SPRINT"
    return 0
}

n1_ticket_owner_check() {
    # N1-814: prints OWNER=current|other|unresolved (n1_key_repo on the key and the ticket-return.md title); for other also
    # OWNER_REPO= (repo basename, "another repo" when unsafe) and OWNER_PATH=. N1-816: n1_key_repo rc 2 (owning home has no
    # usable repoPath) is also other, with OWNER_REPO the home basename and OWNER_PATH empty; rc 1 (incl. a shared key) stays
    # unresolved. Advisory: always rc 0. The title never leaves this function.
    local title out repo base rc
    declare -F n1_key_repo >/dev/null || source "$N1_ROOT/lib/queue.sh"
    title=$(grep -m1 '^title: ' "$N1_HOME/memory/$ID/ticket-return.md" 2>/dev/null | sed 's/^title: //')
    out=$(n1_key_repo "$ID" "$title" 2>/dev/null) && rc=0 || rc=$?
    if [ -z "$out" ] || { [ "$rc" != 0 ] && [ "$rc" != 2 ]; }; then echo "OWNER=unresolved"; return 0; fi
    repo="${out#*$'\t'}"
    if [ "$rc" = 2 ]; then
        base="${out%%$'\t'*}"; base="${base##*/}"; [[ "$base" =~ ^[A-Za-z0-9._-]+$ ]] || base="another repo"
        printf 'OWNER=other\nOWNER_REPO=%s\nOWNER_PATH=\n' "$base"; return 0
    fi
    if [ -z "$repo" ]; then echo "OWNER=current"; return 0; fi
    base="${repo##*/}"; [[ "$base" =~ ^[A-Za-z0-9._-]+$ ]] || base="another repo"
    printf 'OWNER=other\nOWNER_REPO=%s\nOWNER_PATH=%s\n' "$base" "$repo"
    return 0
}

n1_ticket_envelope() {
    # Usage: n1_ticket_envelope — appends the run envelope (config_snapshot) to the step telemetry when N1_RUN_ID is set.
    local LT
    LT=$(n1_config_val '.localTesting.enabled' "${N1_HOME}/config.json")
    [ -n "${N1_RUN_ID:-}" ] && echo '{"layer":"envelope","run_id":"'"$N1_RUN_ID"'","n1_version":"'"${N1_VERSION:-}"'","ticket_id":"'"$ID"'","branch":"'"${BRANCH:-}"'","started_at":"'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'","config_snapshot":{"test_coverage_tier":"maintain","local_testing_enabled":'"${LT:-true}"',"plan_review_enabled":true}}' >> "${N1_HOME}/memory/$ID/telemetry/raw/steps/$N1_RUN_ID.jsonl"
    return 0
}
