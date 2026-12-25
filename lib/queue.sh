#!/usr/bin/env bash
# N1 queue runner helpers (n1-queue). Pure functions; no MCP calls.
# Includes story-mode helpers migrated from lib/story.sh.
# Requires lib/config.sh, lib/host.sh, lib/frontmatter.sh sourced first.

n1_queue_val() {
    # Usage: n1_queue_val <key> — .queue.<key> from config, else defaults/queue.json.
    local key="$1" val
    val=$(n1_config_val ".queue.${key}")
    if [ -z "$val" ]; then
        val=$(n1_config_val ".${key}" "$(n1_plugin_root)/defaults/queue.json")
    fi
    printf '%s' "$val"
}

n1_story_parse_service() {
    # Usage: n1_story_parse_service <title>
    # Prints the service tag from "<service> | <title>" or nothing.
    local title="$1"
    case "$title" in
        *" |"*) printf '%s' "${title%% |*}" | sed 's/[[:space:]]*$//' ;;
        *) printf '' ;;
    esac
}

n1_story_find_repo() {
    # Usage: n1_story_find_repo <service> [n1_root]
    # Prints "<config-path>\t<repoPath>" for the first ~/.n1/*/config.json whose
    # ticketTagging.service matches case-insensitively. Exit 1 when none match.
    local service="$1" root="${2:-$HOME/.n1}"
    local want; want=$(printf '%s' "$service" | tr '[:upper:]' '[:lower:]')
    local cfg svc repo
    for cfg in "$root"/*/config.json; do
        [ -f "$cfg" ] || continue
        svc=$(jq -r '.ticketTagging.service // empty' "$cfg" 2>/dev/null | tr '[:upper:]' '[:lower:]')
        [ -n "$svc" ] && [ "$svc" = "$want" ] || continue
        repo=$(jq -r '.repoPath // empty' "$cfg" 2>/dev/null)
        printf '%s\t%s' "$cfg" "$repo"
        return 0
    done
    return 1
}

n1_key_repo() {
    # Usage: n1_key_repo <KEY> <title> [n1_root] — N1-784 D8, N1-813: prints "<home>\t<repoPath>" of the repo that owns
    # <KEY> (repoPath printed empty for the current home), rc 0. rc 2 prints "<home>\t" when that home is configured but
    # its repoPath is empty or not a directory (caller asks for a path). rc 1 (nothing printed): no config, projectKey
    # mismatch or ambiguous shared key. 1. "<service> | title": n1_story_find_repo's hit whose tracker.projectKey equals
    # the key prefix (SEC-1). 2. No service: configs whose tracker.projectKey equals the key prefix; the current home
    # wins, else exactly one match.
    local key="${1:-}" title="${2:-}" root="${3:-$HOME/.n1}" svc hit cfg h repo pfx cur n=0 one=""
    [[ "$key" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]] || return 1
    cur=$(cd "$(n1_home)" 2>/dev/null && pwd -P)
    svc=$(n1_story_parse_service "$title")
    pfx=$(printf '%s' "${key%-*}" | tr '[:upper:]' '[:lower:]')
    # CR-1: the current home may lie outside the scanned root (N1_HOME override, in-repo .n1/); it wins when it owns the key.
    if [ -n "$cur" ] && [ -f "$cur/config.json" ] \
        && [ "$(jq -r '.tracker.projectKey // empty' "$cur/config.json" 2>/dev/null | tr '[:upper:]' '[:lower:]')" = "$pfx" ] \
        && { [ -z "$svc" ] || [ "$(jq -r '.ticketTagging.service // empty' "$cur/config.json" 2>/dev/null | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$svc" | tr '[:upper:]' '[:lower:]')" ]; }; then
        printf '%s\t' "$(n1_home)"; return 0
    fi
    if [ -n "$svc" ]; then
        hit=$(n1_story_find_repo "$svc" "$root") || return 1
        cfg="${hit%%$'\t'*}"; repo="${hit#*$'\t'}"; h="${cfg%/config.json}"
        # SEC-1: the title is untrusted; the service's home must also own the key prefix.
        [ "$(jq -r '.tracker.projectKey // empty' "$cfg" 2>/dev/null | tr '[:upper:]' '[:lower:]')" = "$pfx" ] || return 1
        if [ "$(cd "$h" && pwd -P)" = "$cur" ]; then printf '%s\t' "$h"; return 0; fi
        [ -n "$repo" ] && [ -d "$repo" ] || { printf '%s\t' "$h"; return 2; }
        printf '%s\t%s' "$h" "$repo"; return 0
    fi
    for cfg in "$root"/*/config.json; do
        [ -f "$cfg" ] || continue
        [ "$(jq -r '.tracker.projectKey // empty' "$cfg" 2>/dev/null | tr '[:upper:]' '[:lower:]')" = "$pfx" ] || continue
        h="${cfg%/config.json}"
        if [ "$(cd "$h" && pwd -P)" = "$cur" ]; then printf '%s\t' "$h"; return 0; fi
        n=$((n + 1)); repo=$(jq -r '.repoPath // empty' "$cfg" 2>/dev/null); one="$h"$'\t'"$repo"
    done
    [ "$n" = 1 ] || return 1
    repo="${one#*$'\t'}"
    [ -n "$repo" ] && [ -d "$repo" ] || { printf '%s\t' "${one%%$'\t'*}"; return 2; }
    printf '%s' "$one"
}

_n1_story_size_rank() {
    case "$1" in
        XS) echo 1 ;; S) echo 2 ;; M) echo 3 ;; L) echo 4 ;; XL) echo 5 ;;
        *) echo 2 ;;  # unknown/empty counts as S
    esac
}

n1_story_pick_model() {
    # Usage: n1_story_pick_model <size> [flags-csv]
    # sonnet by default; opus when size >= queue.opusFromSize or a risk flag is set.
    local size="$1" flags="${2:-}" threshold
    threshold=$(n1_queue_val opusFromSize)
    local f
    local -a _flags
    IFS=',' read -r -a _flags <<< "$flags"
    for f in "${_flags[@]+"${_flags[@]}"}"; do
        case "$f" in
            security|public-api|schema-migration|contract) printf 'opus'; return ;;
        esac
    done
    if [ "$(_n1_story_size_rank "$size")" -ge "$(_n1_story_size_rank "${threshold:-M}")" ]; then
        printf 'opus'
    else
        printf 'sonnet'
    fi
}

n1_story_match_clarification() {
    # Usage: n1_story_match_clarification <question_text> <story_md_path>
    # Searches ## Clarifications in story.md for a Q whose words overlap >= 60% with question_text.
    # Prints the answer text if matched, empty string otherwise. Returns 0 in both cases.
    local question="$1" story_path="$2"
    [ -f "$story_path" ] || return 0

    local in_section=0
    local current_q="" current_a=""
    while IFS= read -r line; do
        case "$line" in
            "## Clarifications"*) in_section=1; continue ;;
            "## "*) [ "$in_section" = "1" ] && break ;;
        esac
        [ "$in_section" = "1" ] || continue

        if [[ "$line" =~ ^[[:space:]]*\*\*Q:\*\*[[:space:]]*(.*) ]]; then
            if [ -n "$current_q" ] && [ -n "$current_a" ]; then
                if _n1_word_overlap "$question" "$current_q" 60; then
                    printf '%s' "$current_a"
                    return 0
                fi
            fi
            current_q="${BASH_REMATCH[1]}"
            current_a=""
        elif [[ "$line" =~ ^[[:space:]]*\*\*A:\*\*[[:space:]]*(.*) ]]; then
            current_a="${BASH_REMATCH[1]}"
        fi
    done < "$story_path"

    if [ -n "$current_q" ] && [ -n "$current_a" ]; then
        if _n1_word_overlap "$question" "$current_q" 60; then
            printf '%s' "$current_a"
            return 0
        fi
    fi
}

_n1_word_overlap() {
    local a="$1" b="$2" threshold="$3"
    awk -v a="$a" -v b="$b" -v threshold="$threshold" '
    BEGIN {
        na = split(tolower(a), wa, /[^a-zA-Z0-9]+/)
        nb = split(tolower(b), wb, /[^a-zA-Z0-9]+/)
        for (i = 1; i <= nb; i++) words_b[wb[i]] = 1
        overlap = 0
        total_a = 0
        for (i = 1; i <= na; i++) {
            if (wa[i] != "") {
                total_a++
                if (wa[i] in words_b) overlap++
            }
        }
        if (total_a == 0) exit 1
        pct = int(overlap * 100 / total_a)
        exit (pct >= threshold) ? 0 : 1
    }'
}

n1_queue_child_status() {
    # Usage: n1_queue_child_status <overview.md> <exit-code> [strict]
    # Prints: pr | no-pr | escalated | failed | running — pr needs pr_url at step pr (N1-53); step done with no
    # recorded pr_url is no-pr (N1-470: the child ended without a PR, e.g. an investigation or git.prMode skip)
    # strict=1 (NP-216 live-poll callers): only step:escalated counts as escalated.
    # ## Escalations is an append-only log (lib/memory.sh) that also gets an entry
    # in ask-mode while the child continues past the question — its mere presence
    # is not proof of a terminal escalation for a still-running child. The bg-poll
    # caller passes strict=1 to require step:escalated, not just the text's presence.
    local overview="$1" exit_code="${2:-0}" strict="${3:-}"
    if [ ! -f "$overview" ]; then
        [ "$exit_code" != "0" ] && printf 'failed' || printf 'running'
        return
    fi
    local step; step=$(n1_read_frontmatter "$overview" "step")
    # ci/done mean stop-at-CI success. skills/n1-pr/steps/02-push-create.md Step 6 sets
    # frontmatter step:pr and records pr_url in the same instruction, but as two separate,
    # non-atomic writes (N1-53): a live/bg-poll read of overview.md landing between them sees
    # step:pr with no pr_url yet. Terminal only once pr_url is actually recorded.
    # N1-470: step done without pr_url is its own terminal status; ci always follows a recorded PR.
    case "$step" in
        ci) printf 'pr'; return ;;
        done) if [ -n "$(n1_queue_child_pr_url "$overview")" ]; then printf 'pr'; else printf 'no-pr'; fi; return ;;
        pr) if [ -n "$(n1_queue_child_pr_url "$overview")" ]; then printf 'pr'; return; fi ;;
    esac
    if [ "$step" = "escalated" ] || { [ "$strict" != "1" ] && [ -n "$(n1_queue_escalation_text "$overview")" ]; }; then
        printf 'escalated'; return
    fi
    [ "$exit_code" != "0" ] && printf 'failed' || printf 'running'
}

n1_queue_child_pr_url() {
    # Usage: n1_queue_child_pr_url <overview.md> — pr_url from Pending/Finish blocks.
    local overview="$1"
    [ -f "$overview" ] || return 0
    awk '/^## (Pending|Finish)/{f=1;next} /^## /{f=0} f && /^pr_url:/{sub(/^pr_url:[[:space:]]*/,""); print; exit}' "$overview"
}

_n1_queue_envelope_branch() {
    # Usage: _n1_queue_envelope_branch <steps.jsonl> — "branch" of the file's last telemetry envelope line, or nothing.
    [ -n "$1" ] && grep -o '"layer":"envelope"[^}]*"branch":"[^"]*"' "$1" 2>/dev/null | sed 's/.*"branch":"//; s/"$//' | tail -1
}

n1_queue_child_open_pr() {
    # Usage: n1_queue_child_open_pr <ticket> <n1-home> <repo-path> [start-epoch] — URL of an open PR for the
    # child's run branch, or nothing (N1-182). Called only when a bg child ended without
    # recording pr_url (off-script child), never on hot polls. Branch: "branch" of the newest
    # telemetry envelope (the child's own run), then the ticket id. Only a same-repo PR (not a
    # fork PR on a guessable branch name) whose headRefOid equals the local tip of that branch
    # counts, so a stale PR from an earlier run does not. With start-epoch, an envelope file older
    # than the child's launch belongs to an earlier run: print nothing. Fail open: errors print nothing.
    local t="$1" h="$2" repo="$3" start="${4:-}" b url oid tip out seen="" newest
    [ -d "$repo" ] || return 0
    newest=$(ls -t "$h/memory/$t/telemetry/raw/steps/"*.jsonl 2>/dev/null | head -1)
    if [ -n "$newest" ] && [[ "$start" =~ ^[0-9]+$ ]] && [ "$(stat -c %Y "$newest" 2>/dev/null || echo 0)" -lt "$start" ]; then
        return 0
    fi
    for b in "$(_n1_queue_envelope_branch "$newest")" "$t"; do
        [[ "$b" =~ ^[A-Za-z0-9._/][A-Za-z0-9._/-]*$ ]] && [ "$b" != "$seen" ] || continue
        seen="$b"
        out=$(cd "$repo" && timeout 10 gh pr list --head "$b" --state open --json url,headRefOid,isCrossRepository -q '[.[] | select(.isCrossRepository | not)][0] | select(.) | [.url, .headRefOid] | @tsv' </dev/null 2>/dev/null)
        IFS=$'\t' read -r url oid <<< "$out"
        tip=$(git -C "$repo" rev-parse --verify -q "refs/heads/$b" 2>/dev/null)
        if [[ "$url" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] && [ -n "$tip" ] && [ "$oid" = "$tip" ]; then
            printf '%s' "$url"; return 0
        fi
    done
    return 0
}

n1_queue_child_merged_pr() {
    # Usage: n1_queue_child_merged_pr <ticket> <n1-home> <repo-path> <start-epoch> [<queue.md>] — N1-419: <queue.md> goes to n1_queue_pr_in_repo; N1-638: URL of a MERGED same-repo PR
    # of the child's run, or nothing. Called where a worker stopped or timed out without a terminal overview step and
    # n1_queue_child_open_pr found nothing (its PR may have merged; a squash merge leaves no ancestry, so PR state decides).
    # Candidates: --head <newest envelope branch>, --head <ticket>, then a title search for "[<ticket>]" (a worker that
    # wrote no envelope). A PR counts only with a "[<ticket>]" title prefix (SEC-1: the envelope branch is child-written,
    # so a head match alone could name another ticket's PR), a github.com PR URL of this checkout's repo
    # (n1_queue_pr_in_repo; the title search matches any author, N1-609), and createdAt and mergedAt both at or after
    # <start-epoch> (CX-1: a PR of an earlier run that merged during this run is not this run's; a retry that resumed an
    # older PR keeps its failed path).
    # Empty or non-numeric start: nothing (fail closed). gh errors: nothing (callers keep their failed path).
    local t="$1" h="$2" repo="$3" start="${4:-}" q="${5:-}" b seen="" out="" url at cr title ep
    local f='.[] | select((.isCrossRepository | not) and .state == "MERGED" and (.mergedAt // "") != "") | [.url, .mergedAt, (.createdAt // ""), .title] | @tsv'
    [ -d "$repo" ] && [[ "$start" =~ ^[0-9]+$ ]] && [[ "$t" =~ ^[A-Za-z0-9_-]+$ ]] || return 0
    for b in "$(_n1_queue_envelope_branch "$(ls -t "$h/memory/$t/telemetry/raw/steps/"*.jsonl 2>/dev/null | head -1)")" "$t"; do
        [[ "$b" =~ ^[A-Za-z0-9._/][A-Za-z0-9._/-]*$ ]] && [ "$b" != "$seen" ] || continue
        seen="$b"
        out+=$(cd "$repo" && timeout 10 gh pr list --head "$b" --state all --json url,title,state,mergedAt,createdAt,isCrossRepository \
            -q "$f" </dev/null 2>/dev/null)$'\n'
    done
    out+=$(cd "$repo" && timeout 10 gh pr list --state all --search "$t in:title" --json url,title,state,mergedAt,createdAt,isCrossRepository \
        -q "$f" </dev/null 2>/dev/null)
    while IFS=$'\t' read -r url at cr title; do
        [[ "$url" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] || continue
        [[ "$title" == "[$t]"* ]] || continue
        [ -n "$at" ] && [ -n "$cr" ] || continue   # GNU `date -d ""` means today 00:00, so an empty date must never reach it
        for ep in "$at" "$cr"; do
            ep=$(date -u -d "$ep" +%s 2>/dev/null || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$ep" +%s 2>/dev/null) || continue 2
            [[ "$ep" =~ ^[0-9]+$ ]] && [ "$ep" -ge "$start" ] || continue 2
        done
        n1_queue_pr_in_repo "$url" "$repo" "$q" || continue
        printf '%s' "$url"; return 0
    done <<< "$out"
    return 0
}

_n1_queue_bg_settings() {
    # Usage: _n1_queue_bg_settings <run-id> — --settings JSON shared by queue children and the runner's
    # chained n1-finish sessions (N1-185), so both run as unattended queue runs (fullAuto required).
    # N1-291: caller env N1_STORY_ID/N1_STORY_BRANCH (story-mode child launch only) are appended when the branch is set.
    jq -cn --arg run "$1" --arg parent "$(n1_session_id)" --arg tag "${N1_QUEUE_TAG:-}" --arg dir "${N1_QUEUE_DIR:-}" \
        --arg sid "${N1_STORY_ID:-}" --arg sb "${N1_STORY_BRANCH:-}" \
        '{env:({N1_HEADLESS:"1",N1_QUEUE_RUN_ID:$run,N1_QUEUE_TAG:$tag,N1_QUEUE_DIR:$dir,N1_PARENT_SESSION_ID:$parent,N1_UNATTENDED:"ask"} + (if $sb == "" then {} else {N1_STORY_ID:$sid,N1_STORY_BRANCH:$sb} end)),worktree:{bgIsolation:"none"}}'
}

n1_queue_child_cmd() {
    # Usage: n1_queue_child_cmd <repoPath> <ticket-id> <model> <run-id> <log-path> [session-name]
    # Background-session launch named <session-name>; stdout carries the session id
    # (see n1_queue_parse_launch). <log-path> is unused but kept for call-shape compatibility.
    # Caller env N1_QUEUE_TAG (tag mode only, else empty) is forwarded so the child can
    # release the queue tag on handoff (NP-199). Caller env N1_QUEUE_DIR (always set by the
    # runner) is forwarded so the child can read its ## Decisions row (NP-203).
    local repo="$1" id="$2" model="$3" run_id="$4" name="${6:-}"
    n1_bg_launch_cmd "$name" n1-start "$id" "$model" "$repo" "$(_n1_queue_bg_settings "$run_id")"
}

n1_queue_finish_cmd() {
    # Usage: n1_queue_finish_cmd <repoPath> <ticket-id> <model> <run-id> <session-name>
    # N1-185: background `n1-finish <ticket> chained` for the runner's fullAuto chain. Same settings env
    # as a child, so n1-finish re-checks n1_merge_authorized as an unattended run and the merge-deny
    # hook still applies. In tag mode the runner itself never merges (story mode: story_merge and the gated final_merge in n1-queue-run.sh, N1-292/N1-424).
    n1_bg_launch_cmd "$5" n1-finish "$2 chained" "$3" "$1" "$(_n1_queue_bg_settings "$4")"
}

n1_queue_clean_cmd() {
    # Usage: n1_queue_clean_cmd <repoPath> <ticket-id> <model> <run-id> <session-name>
    # N1-339: background `n1-clean --ticket <ticket>` for a merged row, same settings env as a chained finish.
    # The runner never removes a worktree itself.
    n1_bg_launch_cmd "$5" n1-clean "--ticket $2" "$3" "$1" "$(_n1_queue_bg_settings "$4")"
}

n1_queue_done_cmd() {
    # Usage: n1_queue_done_cmd <repoPath> <ticket-id> <model> <run-id> <session-name>
    # N1-292: background n1-run session for a story child the runner merged. It moves the ticket to the tracker done
    # status and does nothing else (n1-finish would also watch deploys and clean up). It uses the same settings env as a
    # chained finish, and its cwd is the row repo, so it reads the row's N1 Home tracker config.
    n1_bg_launch_cmd "$5" n1-run "Queue story Done step (N1-292): the queue runner merged this ticket's PR into its story branch. Move the tracker ticket to the done status configured for the tracker in this project's N1 config (the status n1-finish Step 4 uses), through the tracker. Do nothing else: no merge, no git command, no PR edit, no deploy watch, no worktree cleanup. If the transition fails, end with the line done-transition: failed <reason>. Ticket: $2" "$3" "$1" "$(_n1_queue_bg_settings "$4")"
}

n1_queue_final_body() {
    # Usage: n1_queue_final_body <queue.md> <repo> <id> <out-file> [kind=story|queue] — N1-293 (N1-289 D4): writes the final story PR
    # body for <repo>'s Plan rows and prints "<landed> <not-landed>". Landed = Runs Outcome merged; Not landed = every
    # other row, with Status and Reason. queue.md is child-writable: Ticket, Status and Reason are sanitized and bounded,
    # a PR cell that is not a GitHub PR URL prints as "-". N1-446: kind queue words the PR for a list/tag queue (no ticket to close).
    local q="$1" repo="$2" id="$3" out="$4" kind="${5:-story}" num t r st pr rsn tk landed="" rest="" nl=0 nr=0 state head finish pred
    case "$kind" in
        story) head=Story; finish="After the merge, /n1:n1-finish $id closes the story and deletes the local story branch" ;;
        queue) head=Queue; finish="After the merge, run /n1:n1-finish with this PR number; it moves each landed child to done, removes its worktree and deletes the local queue branch" ;;
        *) return 1 ;;
    esac
    while IFS=$'\t' read -r num t r _ _ st; do
        [ "$r" = "$repo" ] || continue
        pr=$(awk -F'|' -v tk="$t" '/^## Runs/ { f = 1; next } /^## / { f = 0 }
            f && index($0, "| " tk " |") == 1 { p = $6 } END { gsub(/^[[:space:]]+|[[:space:]]+$/, "", p); print p }' "$q")
        [[ "$pr" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] || pr=-
        tk=$(_n1_queue_sanitize_cell "$t"); tk=${tk:0:40}
        rsn=$(_n1_queue_sanitize_cell "$(n1_queue_row_reason "$q" "$num")"); rsn=${rsn:0:120}
        if [ "$(_n1_queue_run_outcome "$q" "$t")" = merged ]; then
            landed+="- $tk: $pr (${rsn:-merged})"$'\n'; nl=$((nl + 1))
        else
            st=$(_n1_queue_sanitize_cell "$st"); st=${st:0:40}
            rest+="- $tk: $st, PR $pr (${rsn:-no reason recorded})"$'\n'; nr=$((nr + 1))
        fi
    done < <(n1_queue_pending_rows "$q" '.*')
    [ -n "$landed" ] || landed=$'- none\n'
    [ -n "$rest" ] || rest=$'- none\n'
    if [ "$nr" -gt 0 ]; then state="Draft: $nr of $((nl + nr)) children did not land; this PR carries only the landed ones."
    else state="Ready for review: All $nl children landed."; fi
    printf '## %s %s: final PR\n\nOpened by the N1 queue runner from %s/%s (N1-293). Not Codex-reviewed; the per-branch convention commit is unreviewed, so review the whole diff.\n\n### Landed\n%s\n### Not landed\n%s\n%s\n\nMerge: a human reviews and merges this PR, unless autonomy.fullAuto and finishWork.mergeOnFinish are both on and the queue runner merge gates pass (ready, mergeable, Codex review, checks; N1-424). %s; the remote branch follows the repository delete-branch setting.\n' \
        "$head" "$id" "$kind" "$id" "$landed" "$rest" "$state" "$finish" > "$out" || return 1
    # N1-447: a queue branch cut from a predecessor queue branch names it until the chain rebased it (cells are validated
    # by n1_queue_preds).
    pred=$(n1_queue_preds "$q" | awk -F'\t' -v r="$repo" '$1 == r && $7 != "rebased" { print $3 " (" $4 ")"; exit }')
    [ -z "$pred" ] || printf '\nPredecessor: this queue branch was cut from %s and stays a draft until that PR merges; then the N1 queue runner rebases it onto the default branch (N1-447).\n' "$pred" >> "$out" || return 1
    echo "$nl $nr"
}

n1_queue_final_landed() {
    # Usage: n1_queue_final_landed <final-pr-url> — N1-532 (n1-finish on a queue final PR). Finds the one integration:
    # queue queue.md under $N1_HOME/queue whose "## Final PRs" lists <final-pr-url> with a runner-written final_pr_opened
    # event (n1_queue_final_prs with events), and prints "queue <queue.md>", then one line per Plan row of that row's Repo:
    # "landed\t<ticket>\t<child-pr-url>" (Runs Outcome merged, row N1 Home is this $N1_HOME, child PR re-read MERGED) or
    # "unlanded\t<ticket|->\t<why>". queue.md is child-writable: ids are checked, PR state comes from gh. No match prints
    # queue:none, more than one queue:ambiguous (rc 1 both; nothing is guessed). N1-616: on a match it first runs
    # n1_queue_reconcile on that queue (not while its runner is alive), so a child merged into the queue branch by hand
    # after the runner exited gets Runs Outcome merged and its ticket_finished event (queue.md and events.jsonl writes).
    # SEC-1: that reconcile and the checks below bind the queue branch to the final PR's own headRefName (runner-attested
    # URL; one gh read, none -> every row unlanded) instead of the child-writable Story Branches cell alone.
    local pr="$1" f q="" repo="" r n=0 num t h st url pst pbase br rid evf head dup fmerged=""
    [[ "$pr" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] || { echo queue:none; return 1; }
    for f in "$N1_HOME"/queue/*/queue.md; do
        { [ -f "$f" ] && [ "$(n1_read_frontmatter "$f" integration)" = queue ]; } || continue
        r=$(n1_queue_final_prs "$f" "$(dirname "$f")/events.jsonl" "$(n1_read_frontmatter "$f" run_id)" \
            | awk -F'\t' -v u="$pr" '$2 == u { print $1 }')
        [ -n "$r" ] || continue
        n=$((n + 1)); q="$f"; repo="$r"
        [ "$(wc -l <<< "$r")" = 1 ] || n=2   # one final PR listed for two repos: fail closed
    done
    [ "$n" = 1 ] || { if [ "$n" = 0 ]; then echo queue:none; else echo queue:ambiguous; fi; return 1; }
    echo "queue $q"
    # N1-616: record hand merges first. Reconcile applies the N1-609 checks (MERGED, base == the Story Branches branch,
    # n1_queue_pr_in_repo, Runs row); every check below still applies to what it wrote. Its lines are not our output.
    IFS=$'\t' read -r head fmerged <<< "$(timeout 30 gh pr view --json headRefName,mergedAt -q '[.headRefName,.mergedAt]|@tsv' -- "$pr" </dev/null 2>/dev/null)" || head=""
    [ -z "$head" ] || n1_queue_reconcile "$q" "" "$head" "$fmerged" >/dev/null || true   # best-effort: a failed record leaves the row unlanded (fail closed); never aborts a set -e caller
    # SEC-1: bind children to this queue: base must be the queue branch of the final PR's repo AND the final PR's head
    # branch ($head, not child-writable), and ticket_finished merged must exist for the same ticket and PR. N1-616: that
    # event may have been written by the reconcile above, so it records the reconcile result and is not an independent
    # attestation; the binding is $head. A child PR URL claimed by two rows of the repo lands for neither.
    br=$(n1_queue_story_branch_get "$q" "$repo"); [ "$br" = "$head" ] || br=""
    dup=$(n1_queue_pending_rows "$q" '.*' | while IFS=$'\t' read -r num t r h _; do [ "$r" = "$repo" ] && n1_queue_attested_pr "$q" "$t" "$h"; done | sort | uniq -d)
    rid=$(n1_read_frontmatter "$q" run_id); evf="$(dirname "$q")/events.jsonl"
    while IFS=$'\t' read -r num t r h _ st; do
        [ "$r" = "$repo" ] || continue
        [[ "$t" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { printf 'unlanded\t-\tinvalid ticket id\n'; continue; }
        if [ "$(_n1_queue_run_outcome "$q" "$t")" != merged ]; then
            st=$(_n1_queue_sanitize_cell "$st"); printf 'unlanded\t%s\t%s\n' "$t" "${st:0:40}"
        elif ! [ "$h" -ef "$N1_HOME" ]; then
            printf 'unlanded\t%s\tother N1 Home\n' "$t"
        else
            url=$(n1_queue_attested_pr "$q" "$t" "$h")
            IFS=$'\t' read -r pst pbase _ <<< "$(n1_queue_pr_view "$url")"
            if [ -n "$url" ] && grep -qxF -- "$url" <<< "$dup"; then printf 'unlanded\t%s\tchild PR claimed by more than one row\n' "$t"
            elif [ "$pst" != MERGED ]; then printf 'unlanded\t%s\tchild PR not merged\n' "$t"
            elif ! { [[ "$br" == queue/* ]] && [ "$pbase" = "$br" ] \
                && jq -e --arg r "$rid" --arg t "$t" --arg p "$url" 'select(.event == "ticket_finished" and .outcome == "merged" and .run_id == $r and .ticket == $t and .pr == $p)' "$evf" >/dev/null 2>&1; }; then
                printf 'unlanded\t%s\tchild PR not in queue branch\n' "$t"
            else printf 'landed\t%s\t%s\n' "$t" "$url"; fi
        fi
    done < <(n1_queue_pending_rows "$q" '.*')
}

n1_queue_finish_child() {
    # Usage: n1_queue_finish_child <ticket> <child-pr-url> <final-pr-url> <ticket-line> [<deploy-result>] — N1-532: after n1-finish moved a
    # landed queue child to done, upserts its overview "## Finish" (as n1-finish Step 6 item 4; N1-462: Deploy is the final PR's deploy result), clears the awaiting-merge
    # marker, sets step done, then removes its worktree and branch (n1_clean_ticket <T> queue, queue env unset, as
    # n1_queue_close does). Run it in the row's repo. Safe to re-run.
    local t="$1" ov tmp line dep
    [[ "$t" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "$t: skipped (invalid ticket id)"; return 1; }
    # SEC-2: both URLs are written to overview.md; the Ticket line is one bounded line.
    [[ "$2" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] \
        && [[ "$3" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] || { echo "$t: skipped (invalid PR url)"; return 1; }
    line=$(_n1_queue_sanitize_cell "$4"); line=${line:0:80}
    dep=$(_n1_queue_sanitize_cell "${5:-not watched; delivery not run (queue final PR)}"); dep=${dep:0:160}
    ov="$N1_HOME/memory/$t/overview.md"
    if [ -f "$ov" ]; then
        tmp=$(mktemp "$ov.XXXXXX") || { echo "$t: memory:failed"; return 1; }
        # A failed write returns before cleanup so the worktree and branch survive and a re-run redoes the upsert.
        { awk '/^## /{s=/^## Finish\r?$/} !s' "$ov" > "$tmp" && mv "$tmp" "$ov"; } || { echo "$t: memory:failed"; rm -f "$tmp"; return 1; }
        printf '\n## Finish\n- **Merged:** via queue final PR %s\n- **Deploy:** %s\n- **Ticket:** %s\npr_url: %s\n' \
            "$3" "$dep" "$line" "$2" >> "$ov" || { echo "$t: memory:failed"; return 1; }
        { n1_pending_clear "$ov" && n1_write_frontmatter "$ov" step done; } || { echo "$t: memory:failed"; return 1; }
        echo "$t: memory:done"
    else echo "$t: memory:none"; fi
    ( unset N1_QUEUE_DIR N1_QUEUE_RUN_ID N1_RUN_ID; n1_clean_ticket "$t" queue </dev/null 2>&1 )
}

n1_queue_final_finish_state() {
    # Usage: n1_queue_final_finish_state <final-pr-url> — N1-462: the runner's Note after its n1-finish of a queue final
    # PR. Prints "closed <N>/<M>": M landed children (n1_queue_final_landed), N of them whose overview ## Finish names
    # this final PR (written by n1_queue_finish_child). No matching queue prints "closed 0/0". Writes only what the
    # reconcile in n1_queue_final_landed records (N1-616): queue.md and events.jsonl only.
    local k t n=0 m=0
    while IFS=$'\t' read -r k t _; do
        [ "$k" = landed ] || continue
        m=$((m + 1))
        grep -qxF -- "- **Merged:** via queue final PR $1" "$N1_HOME/memory/$t/overview.md" 2>/dev/null && n=$((n + 1))
    done < <(n1_queue_final_landed "$1")
    echo "closed $n/$m"
}

n1_queue_final_cmd() {
    # Usage: n1_queue_final_cmd <worktree> <n1-home> <run-id> <session-name> <id> <default-branch> <body-file> <draft:0|1> [kind=story|queue]
    # N1-293 (N1-289 D7): background n1-run session, cwd a detached worktree of origin/<kind>/<id>, that applies the
    # per-branch conventions the children skipped, pushes <kind>/<id> and opens the final PR. Settings env: the
    # queue's plus N1_HOME=<n1-home> (the worktree path is not a repo slug). Story env is cleared even when the caller has
    # it: n1_story_base would otherwise retarget the PR at the integration branch. The prompt names --draft only when
    # <draft> is 1 and carries no child-authored text (the body is a runner-written file). N1-446: kind queue has no
    # tracker issue, so its title is fixed.
    local id="$5" def="$6" body="$7" kind="${9:-story}" sb draft="" lead kids title tail
    case "$kind" in
        story) lead="Queue story final PR step (N1-293)"; kids="story children"; tail="Story: $id"
               title="Read the title of tracker issue $id through the tracker and use the PR title '$id: <title>'; if it cannot be read, use '$id: story changes'." ;;
        queue) lead="Queue integration final PR step (N1-446)"; kids="queue children"; tail="Queue: $id"
               title="Use the PR title 'Queue $id: queued tickets'; do not read the tracker." ;;
        *) return 1 ;;
    esac
    sb="$kind/$5"
    [ "$8" = 1 ] && draft=" --draft"
    n1_bg_launch_cmd "$4" n1-run "$lead. This directory is a detached checkout of origin/$sb. 1) Apply the per-branch conventions that $kids skipped, as this repository's CLAUDE.md and N1 config define them (for example the version bump), as one commit that names $id. Change nothing else. 2) Push with exactly: git push origin HEAD:refs/heads/$sb (never force, never another branch). 3) $title 4) Open the PR with exactly: gh pr create --head $sb --base $def --title <that title> --body-file $body$draft. Do nothing else: no merge, no gh pr ready, no PR edit, no other branch, no ticket transition. A hook may ask for a Codex review or n1-pr step 3 once the PR exists: do not run it; this PR is opened by the queue runner and is not Codex-reviewed by design, so end the session. If a step fails, end with the line final-pr: failed <reason>. $tail" \
        sonnet "$1" "$(N1_STORY_ID="" N1_STORY_BRANCH="" _n1_queue_bg_settings "$3" | jq -c --arg h "$2" '.env.N1_HOME = $h')"
}

n1_queue_cleanup_needed() {
    # Usage: n1_queue_cleanup_needed <overview.md> - N1-339: exit 0 (launch a clean) unless the overview's Cleanup
    # line already shows the branch deleted or absent (finish cleaned it).
    ! grep -qE '^- \*\*Cleanup:\*\* .*branch:(deleted|none)' "$1" 2>/dev/null
}

n1_queue_pr_state() {
    # Usage: n1_queue_pr_state <pr-url> — N1-185: OPEN/MERGED/CLOSED for a GitHub PR URL. Prints
    # nothing for any other URL (SEC-2 shape, as in n1_queue_held_sweep) or on a gh error; callers
    # fail open to the plain pr stop.
    [[ "$1" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] || return 0
    # N1-214: a transient gh failure or empty read is retried (3 attempts, 2s/4s backoff) before
    # giving up, so one flaky read does not strand a merged PR as pr-state-unreadable.
    local attempt out
    for attempt in 1 2 3; do
        out=$(timeout 30 gh pr view --json state -q .state -- "$1" </dev/null 2>/dev/null) || out=""
        [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
        [ "$attempt" -lt 3 ] && sleep $((attempt * 2))
    done
    return 0
}

n1_queue_pr_view() {
    # Usage: n1_queue_pr_view <pr-url> — N1-292: "<state>\t<baseRefName>\t<headRefOid>" from one gh read. Retries like
    # n1_queue_pr_state (3 attempts, 2s/4s backoff). Prints nothing for a non-GitHub-PR URL or on a persistent gh error,
    # and the caller (story_merge) then merges nothing.
    [[ "$1" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] || return 0
    local attempt out
    for attempt in 1 2 3; do
        out=$(timeout 30 gh pr view --json state,baseRefName,headRefOid -q '[.state,.baseRefName,.headRefOid]|@tsv' -- "$1" </dev/null 2>/dev/null) || out=""
        [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
        [ "$attempt" -lt 3 ] && sleep $((attempt * 2))
    done
    return 0
}

n1_queue_repo_nwo() {
    # Usage: n1_queue_repo_nwo <repo-dir> [<queue.md>] [require] — N1-609: "<owner>/<name>" of the checkout's GitHub repo. Retries like
    # n1_queue_pr_state (3 attempts, 2s/4s backoff), so one flaky read does not end story_merge as pr-state-unreadable.
    # Prints nothing for a missing dir (no gh call) or on a persistent gh error.
    # N1-419: the checkout's remotes are child-editable. With <queue.md>, the owner/name the runner recorded for <repo-dir>
    # in ## Story Branches before any child launched is compared with the fresh read: a difference (or an unreadable
    # table) prints nothing on stdout, names both values on stderr and returns 2. No recorded value: the fresh read.
    # N1-854: with "require" a missing recorded value (no queue, no file, no cell) never falls back to the fresh read:
    # stderr names it, status 2, no gh call. story_merge and the integration-run merge pass passes require; the setup read
    # (which records the value) and plain list queues (no ## Story Branches) use the default.
    # N1-827: this live read is the setup/compare read only (setup records it, story_merge compares). The final PR stage,
    # n1_queue_chain_pred_find and scripts/n1-queue-chain.sh never call it; they use the recorded cell.
    # N1-828: story_merge passes the value it compared to n1_review_pin get, so the pin key never comes from a second
    # read. n1_queue_pr_in_repo (story_merged) still re-reads, but compares with the cell and only fails closed.
    [ -d "$1" ] || return 0
    local attempt out="" rec=""
    if [ -n "${2:-}" ]; then
        rec=$(n1_queue_story_nwo_get "$2" "$1") \
            || { echo "n1-queue: ## Story Branches unreadable in $2 (duplicate heading)" >&2; return 2; }
    fi
    if [ "${3:-}" = require ] && [ -z "$rec" ]; then
        echo "n1-queue: no recorded repo identity for $1 in ${2:-no queue} (## Story Branches Repo nwo)" >&2; return 2
    fi
    for attempt in 1 2 3; do
        out=$(cd "$1" 2>/dev/null && timeout -k 30 30 gh repo view --json nameWithOwner -q .nameWithOwner </dev/null 2>/dev/null) || out=""
        [ -n "$out" ] && break
        [ "$attempt" -lt 3 ] && sleep $((attempt * 2))
    done
    [ -n "$out" ] || return 0
    if [ -n "$rec" ] && [ "$rec" != "$out" ]; then
        echo "n1-queue: repo identity changed for $1: recorded $rec, fresh $out" >&2; return 2
    fi
    printf '%s\n' "$out"
}

n1_queue_pr_in_repo() {
    # Usage: n1_queue_pr_in_repo <pr-url> <repo-dir> [<queue.md>] — N1-609: 0 only when the PR URL's owner/name equals the checkout's
    # GitHub repo (the story_merge pr-repo-mismatch check). An unreadable repo (empty nwo) fails closed. The URL is
    # child-writable, so a recorded merge must not trust it without this. N1-419: <queue.md> goes to n1_queue_repo_nwo;
    # a changed repo identity (status 2) fails closed.
    local nwo
    nwo=$(n1_queue_repo_nwo "$2" "${3:-}") && [ -n "$nwo" ] || return 1
    [ "$(_n1_queue_pr_repo "$1")" = "$nwo" ]
}

n1_queue_pr_head() {
    # Usage: n1_queue_pr_head <pr-url> — N1-624: the PR's head branch name (gh headRefName). Retries like
    # n1_queue_pr_state (3 attempts, 2s/4s backoff). Prints nothing for a non-GitHub-PR URL or on a persistent gh error.
    [[ "$1" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] || return 0
    local attempt out
    for attempt in 1 2 3; do
        out=$(timeout 30 gh pr view --json headRefName -q .headRefName -- "$1" </dev/null 2>/dev/null) || out=""
        [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
        [ "$attempt" -lt 3 ] && sleep $((attempt * 2))
    done
    return 0
}

n1_queue_pr_owned() {
    # Usage: n1_queue_pr_owned <queue.md> <ticket> <pr-url> — N1-624 SEC-1 (CWE-345): 0 only when the PR is the ticket's
    # own. The URL is child-writable and n1_queue_pr_in_repo binds it to the repo only, so a child could name another
    # ticket's MERGED PR. Refused: a URL already recorded merged on another ticket's Runs row (asymmetric: the owner's
    # record is never blocked by a copier), or a PR that is cross-repository, created before the row's Started, or whose head
    # is neither <ticket> nor */<ticket> and whose title does not start "[<ticket>]" (CR-2; a head naming another queue
    # ticket never takes the title path, CR-4). An unreadable head, meta or Started fails closed. Callers check MERGED state and the repo first, so the gh read runs only for a merge candidate.
    local head
    awk -F'|' -v tk="$2" -v u="$3" '
        /^## Runs/ { r = 1; next } /^## / { r = 0 }
        r { t = $2; o = $5; p = $6
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", t); gsub(/^[[:space:]]+|[[:space:]]+$/, "", o); gsub(/^[[:space:]]+|[[:space:]]+$/, "", p)
            if (t != tk && o == "merged" && p == u) bad = 1 }
        END { exit bad }' "$1" || return 1
    head=$(n1_queue_pr_head "$3")
    [ -n "$head" ] || return 1
    # N1-624 CR-4/SEC-3/SEC-4: the head and the title are mutable by anyone with edit rights (or a fork), so neither binds
    # alone. Both paths also need a same-repo PR created at or after this row's Started (as n1_queue_child_merged_pr, CX-1);
    # an unreadable field or Started fails closed. A branch from git.branchPattern need not end in the ticket key, so the
    # "[<ticket>]" title prefix (n1-pr titles every PR so) is the second binding, under the same same-repo/created gate.
    local cross created title start ep
    start=$(n1_queue_started_epoch "$1" "$2"); [[ "$start" =~ ^[0-9]+$ ]] || return 1
    IFS=$'\t' read -r cross created title < <(n1_queue_pr_meta "$3")
    [ "$cross" = false ] && [ -n "$created" ] || return 1
    ep=$(date -u -d "$created" +%s 2>/dev/null || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$created" +%s 2>/dev/null) || return 1
    [[ "$ep" =~ ^[0-9]+$ ]] && [ "$ep" -ge "$start" ] || return 1
    { [ "$head" = "$2" ] || [[ "$head" == */"$2" ]]; } && return 0
    # Title path: a sibling's PR created during this run can be renamed "[<ticket>]", so a head that names another queue ticket (its key or, for a numeric key, its number as a token, as branchPattern {id}) refuses.
    awk -F'|' -v tk="$2" -v h="${head##*/}" -v fh="$head" '
        /^## Runs/ { r = 1; next } /^## / { r = 0 }
        r { t = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", t); if (t == "" || t == tk) next
            n = t; sub(/^.*-/, "", n)
            if (t == h || (n ~ /^[0-9]+$/ && fh ~ ("(^|[^0-9])" n "([^0-9]|$)"))) bad = 1 }
        END { exit bad }' "$1" || return 1
    [[ "$title" == "[$2]"* ]]
}

n1_queue_pr_meta() {
    # Usage: n1_queue_pr_meta <pr-url> — N1-624: "<isCrossRepository>\t<createdAt>\t<title>" in one gh read (no retry;
    # empty means no binding, fail closed).
    [[ "$1" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] || return 0
    timeout 30 gh pr view --json title,isCrossRepository,createdAt -q '[.isCrossRepository, .createdAt, .title] | @tsv' -- "$1" </dev/null 2>/dev/null | head -n1 || true
}

_n1_queue_pr_repo() {
    # Usage: _n1_queue_pr_repo <pr-url> — the "<owner>/<name>" part of a PR URL (prefix/suffix stripped, no validation).
    local u=${1#https://github.com/}; printf '%s\n' "${u%/pull/*}"
}

_n1_queue_valid_branch() {
    # Usage: _n1_queue_valid_branch <name> — N1-293: 0 for a plain branch name (safe in a prompt command and gh args).
    [[ "$1" =~ ^[A-Za-z0-9._/-]+$ ]] && [[ "$1" != -* ]] && [[ "$1" != *..* ]] && git check-ref-format --branch "$1" >/dev/null 2>&1
}

n1_queue_final_pr_find() {
    # Usage: n1_queue_final_pr_find <owner/repo> <story-branch> <default-branch> — N1-293: "<url>\t<isDraft>" of the one
    # OPEN PR in <owner/repo> from <story-branch> into <default-branch>. Session output is never trusted; the final PR is
    # re-derived here. Prints nothing (status 0) for none, more than one, a head or base other than asked, a URL outside
    # <owner/repo>, a head from another repository (fork PRs are dropped before counting), an invalid default branch, or a
    # gh error on 3 reads (2s/4s backoff).
    local nwo="$1" sb="$2" def="$3" attempt out=""
    [[ "$nwo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 0
    _n1_queue_valid_branch "$def" || return 0
    for attempt in 1 2 3; do
        out=$(timeout 30 gh pr list --repo "$nwo" --head "$sb" --base "$def" --state open \
            --json url,isDraft,headRefName,baseRefName,isCrossRepository,headRepositoryOwner --limit 5 </dev/null 2>/dev/null) && break
        out=""; [ "$attempt" -lt 3 ] && sleep $((attempt * 2))
    done
    [ -n "$out" ] || return 0
    jq -r --arg sb "$sb" --arg def "$def" --arg owner "${nwo%%/*}" --arg pre "https://github.com/$nwo/pull/" '
        if type == "array" then map(select(.isCrossRepository == false and .headRepositoryOwner.login == $owner)) else [] end
        | if length == 1 and .[0].headRefName == $sb and .[0].baseRefName == $def
             and (.[0].url | startswith($pre)) and (.[0].url | ltrimstr($pre) | test("^[0-9]+$"))
          then "\(.[0].url)\t\(.[0].isDraft)" else empty end' <<< "$out" 2>/dev/null
    return 0
}

n1_queue_pr_mergeable() {
    # Usage: n1_queue_pr_mergeable <pr-url> — N1-293 (N1-289 D6): "<mergeable>\t<mergeStateStatus>" of a GitHub PR.
    # GitHub computes mergeable lazily (UNKNOWN right after a PR opens), so an UNKNOWN or failed read is retried: at most
    # 4 reads, 2s/4s/8s apart (bounded: unbounded polling has exhausted API limits). Prints the last UNKNOWN read, or
    # nothing when every read failed or the URL is not a GitHub PR.
    [[ "$1" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] || return 0
    local attempt out last=""
    for attempt in 1 2 3 4; do
        out=$(timeout 30 gh pr view --json mergeable,mergeStateStatus -q '[.mergeable,.mergeStateStatus]|@tsv' -- "$1" </dev/null 2>/dev/null) || out=""
        [ -n "$out" ] && last="$out"
        case "$out" in ''|UNKNOWN*) ;; *) printf '%s\n' "$out"; return 0 ;; esac
        [ "$attempt" -lt 4 ] && sleep $((2 ** attempt))
    done
    [ -z "$last" ] || printf '%s\n' "$last"
    return 0
}

n1_queue_owed_reason() {
    # Usage: n1_queue_owed_reason <n1h> <ticket> — N1-760: why an Orca worker that ended its turn after its PR (worker_owed)
    # left the row for a human. First match wins: review.md's first verdict is not PASS (n1_review_pin refuses, so no
    # fullAuto merge), the PR reads CONFLICTING, else the generic text. Never fails, never sleeps.
    # ponytail: one mergeable read, no UNKNOWN retry (n1_queue_pr_mergeable sleeps up to 14 s); UNKNOWN falls to "other".
    local v url m
    v=$(grep -m1 '^### Verdict:' "$1/memory/$2/review.md" 2>/dev/null | tr -d '\r')
    if [ -n "$v" ] && [ "$v" != '### Verdict: PASS' ]; then echo 'review FAIL, no reviewed-head pin'; return 0; fi
    url=$(n1_queue_child_pr_url "$1/memory/$2/overview.md" 2>/dev/null)
    if [[ "$url" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]]; then
        m=$(timeout 30 gh pr view --json mergeable -q .mergeable -- "$url" </dev/null 2>/dev/null) || m=""
        if [ "$m" = CONFLICTING ]; then echo 'PR has merge conflicts'; return 0; fi
    fi
    echo 'worker stopped after its PR without CI/finish'
    return 0
}

n1_queue_checks_class() {
    # Usage: n1_queue_checks_class <pr-url> — N1-292: one `gh pr checks` read (no poll loop) printed as
    # green (all pass/skipping) | red (any fail/cancel) | pending | none | error.
    # stdout is parsed whatever the exit code (gh exits 8 while checks are pending, 1 when one failed). Zero checks is a gh
    # error whose stderr says "no checks reported" (cli/cli pkg/cmd/pr/checks/checks.go), printed as none. Any other error
    # or non-JSON output is printed as error.
    [[ "$1" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] || { echo error; return 0; }
    local out errf err rc=0
    errf=$(mktemp) || { echo error; return 0; }
    out=$(timeout 30 gh pr checks "$1" --json bucket </dev/null 2>"$errf") || rc=$?
    err=$(cat "$errf"); rm -f "$errf"
    if [ "$rc" -ne 0 ] && grep -q 'no checks reported' <<< "$err"; then echo none; return 0; fi
    jq -e 'type == "array"' >/dev/null 2>&1 <<< "$out" || { echo error; return 0; }
    jq -r 'if length == 0 then "none"
        elif any(.[]; .bucket == "fail" or .bucket == "cancel") then "red"
        elif any(.[]; .bucket == "pending") then "pending"
        elif all(.[]; .bucket == "pass" or .bucket == "skipping") then "green"
        else "error" end' <<< "$out"
}

n1_queue_sync_story() {
    # Usage: n1_queue_sync_story <repo> <story-or-queue-branch> — N1-292: best-effort fast-forward of the local story branch after
    # a runner merge. The refspec has no "+", so the update is never forced. git refuses it while the branch is checked out.
    # Children cut from origin/<sb>, so the caller only logs a failure.
    [[ "$2" =~ ^(story|queue)/[A-Za-z0-9._-]+$ ]] && git check-ref-format --branch "$2" >/dev/null 2>&1 || return 1
    git -C "$1" fetch --quiet origin "refs/heads/$2:refs/heads/$2" >&2
}

_n1_queue_sanitize_cell() {
    # Usage: _n1_queue_sanitize_cell <text>
    # Strips `|` and backslashes, turns newlines/tabs into spaces, so untrusted text (a ticket title, tracker
    # status/reason, or plan-time free text) can never forge a table cell or spill into an
    # adjacent Decisions row (NP-203 SEC-2/CR-2), and can never survive as a `\n`/`\174`-style
    # escape an awk -v assignment would later re-expand into a literal newline or `|` (SEC-3,
    # defense in depth alongside the ENVIRON[]-based awk callers below).
    printf '%s' "$1" | tr '\n\t' '  ' | tr -d '|\\'
}

n1_queue_row_status() {
    # Usage: n1_queue_row_status <queue.md> <row-number> <status> [reason] [clear]
    # Rewrites the Status (and optionally Reason) cell of the Plan table row
    # whose first cell equals <row-number>. Cells are sanitized (NP-203 SEC-2).
    # An empty reason leaves Reason unchanged unless the 5th arg is "clear" (N1-271: --retry empties it).
    # Row shape: | # | Ticket | Title | Repo | N1 Home | Model | Status | Reason |
    # Sanitized values are passed via ENVIRON[], never awk -v (NP-203 SEC-3): -v assignments
    # undergo string-constant escape processing, so a sanitized value containing a literal
    # `\n` or `\174` would still re-expand into a real newline/`|` inside awk.
    local file="$1" row_num="$2" status reason clr=""
    status=$(_n1_queue_sanitize_cell "$3")
    reason=$(_n1_queue_sanitize_cell "${4:-}")
    [ "${5:-}" = clear ] && clr=1
    local tmp; tmp=$(mktemp "${file}.XXXXXX")
    num="$row_num" st="$status" rsn="$reason" clr="$clr" awk 'BEGIN { FS="|"; OFS="|"; num=ENVIRON["num"]; st=ENVIRON["st"]; rsn=ENVIRON["rsn"]; clr=ENVIRON["clr"] } {
        f2 = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", f2)
        if (f2 == num && NF >= 9) {
            $8 = " " st " "
            if (rsn != "") $9 = " " rsn " "
            else if (clr != "") $9 = " "
        }
        print
    }' "$file" > "$tmp" && mv "$tmp" "$file" || { rm -f "$tmp"; false; }
}

n1_queue_row_title() {
    # Usage: n1_queue_row_title <queue.md> <row-number> <title>
    # Rewrites the Title cell of the Plan table row whose first cell equals <row-number>
    # (NP-203 SEC-4: lets run.md build the initial Plan table with sanitized, code-written
    # cells instead of relying on prose-only sanitization of untrusted ticket titles).
    local file="$1" row_num="$2" title
    title=$(_n1_queue_sanitize_cell "$3")
    local tmp; tmp=$(mktemp "${file}.XXXXXX")
    num="$row_num" ti="$title" awk 'BEGIN { FS="|"; OFS="|"; num=ENVIRON["num"]; ti=ENVIRON["ti"] } {
        f2 = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", f2)
        if (f2 == num && NF >= 9) { $4 = " " ti " " }
        print
    }' "$file" > "$tmp" && mv "$tmp" "$file" || { rm -f "$tmp"; false; }
}

n1_queue_pending_rows() {
    # Usage: n1_queue_pending_rows <queue.md> [status-regex]
    # Prints: #<TAB>Ticket<TAB>Repo<TAB>N1 Home<TAB>Model<TAB>Status for Plan rows whose
    # Status matches <status-regex> (anchored; default "pending").
    local file="$1" re="${2:-pending}"
    awk -F'|' -v re="$re" '
    {
        for (i = 1; i <= NF; i++) {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i)
        }
        if ($8 ~ ("^(" re ")$") && $2 ~ /^[0-9]+$/) {
            printf "%s\t%s\t%s\t%s\t%s\t%s\n", $2, $3, $5, $6, $7, $8
        }
    }' "$file"
}

n1_queue_row_reason() {
    # Usage: n1_queue_row_reason <queue.md> <num>
    # Prints the Plan row's Reason cell.
    awk -F'|' -v num="$2" '{
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
        if ($2 == num) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $9); print $9 }
    }' "$1"
}

n1_queue_review_failed_rows() {
    # Usage: n1_queue_review_failed_rows <queue.md> — N1-616: one <ticket> per pr Plan row whose review FAILed at the fix
    # cap (Reason exactly "finish:no-pin (review-failed)", written by the runner's story_merge) and whose Runs Outcome
    # is not merged. Such a row waits for a human: the runner digest and --status count it as awaiting, not as PR. The
    # Reason cell is child-writable; it only moves a row between two counts.
    local num t
    while IFS=$'\t' read -r num t _; do
        [ "$(n1_queue_row_reason "$1" "$num")" = 'finish:no-pin (review-failed)' ] || continue
        [ "$(_n1_queue_run_outcome "$1" "$t")" = merged ] || printf '%s\n' "$t"
    done < <(n1_queue_pending_rows "$1" pr)
}

n1_queue_merged_rows() {
    # Usage: n1_queue_merged_rows <queue.md> — N1-752: one <ticket> per pr Plan row whose Runs Outcome is merged (the
    # same landed rule as --status). Plan Status stays pr; the runner digest counts these as merged, not as PR.
    local num t
    while IFS=$'\t' read -r num t _; do
        [ "$(_n1_queue_run_outcome "$1" "$t")" = merged ] && printf '%s\n' "$t"
    done < <(n1_queue_pending_rows "$1" pr)
    return 0
}

n1_queue_parked_rows() {
    # Usage: n1_queue_parked_rows <queue.md>
    # awaiting-human rows still parked on a live question (same columns as
    # n1_queue_pending_rows).
    n1_queue_pending_rows "$1" 'awaiting-human'
}

n1_queue_blocker_of() {
    # Usage: n1_queue_blocker_of <queue.md> <row#> — N1-64: the ticket a held row waits on, from a
    # Reason that starts "blocked_on <ID>" (intake writes it; later notes are appended after " · ").
    n1_queue_row_reason "$1" "$2" | sed -n 's/^blocked_on \([A-Za-z0-9_-]*\).*/\1/p'
}

n1_queue_desc_blockers() {
    # Usage: n1_queue_desc_blockers <SELF_KEY> < description — N1-524: the keys a description names as blockers, one
    # per line, uppercased, deduped, SELF_KEY excluded. The prefix is SELF_KEY's own (VEL-4162 -> VEL). A key counts
    # only when a dependency phrase (blocked by, depends on, after, requires) precedes it in the same clause: at most
    # 3 words between, and no . ; : ( ) between (so "..." and a parenthesized key break it). The keys listed right after
    # a match ("KEY, KEY", "KEY and KEY") count too: a key is itself a word, so the 3-word window spans the list.
    # rc 1 on an invalid SELF_KEY (it becomes part of a regex). Uses `command grep` and `\b`, not an anchor-or-negated-class alternation: N1-169.
    # ponytail: 3-word window is a heuristic; the tracker-link check stays the primary blocker source.
    local self="${1^^}" prefix re
    [[ "$self" =~ ^[A-Z][A-Z0-9_]*-[0-9]+$ ]] || return 1
    prefix="${self%-*}"
    re="\\b(blocked[[:space:]]+by|depends[[:space:]]+on|after|requires)[*]*:?[*]*([^[:alnum:].;:()]+[[:alnum:]_'-]+){0,3}[^[:alnum:].;:()]+${prefix}-[0-9]+"
    { command grep -oiE -- "$re" || :; } | { command grep -oiE -- "\\b${prefix}-[0-9]+" || :; } \
        | tr '[:lower:]' '[:upper:]' | awk -v s="$self" '$0 != s && !seen[$0]++'
}

n1_queue_ticket_status() {
    # Usage: n1_queue_ticket_status <queue.md> <ticket> — Status of the ticket's LAST Plan row
    # (a defer-once retry appends a new row, so the last one is current).
    awk -F'|' -v t="$2" '{ for (i = 1; i <= NF; i++) gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i) }
        $2 ~ /^[0-9]+$/ && $3 == t && NF >= 9 { s = $8 } END { print s }' "$1"
}

n1_queue_ticket_obsolete() {
    # Usage: n1_queue_ticket_obsolete <queue.md> <ticket> — N1-362: 0 when the ticket's LAST Plan row is escalated with
    # Reason obsolete (finalize wrote it after n1_queue_child_obsolete passed): nothing to wait for or merge.
    [ "$(awk -F'|' -v t="$2" '{ for (i = 1; i <= NF; i++) gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i) }
        $2 ~ /^[0-9]+$/ && $3 == t && NF >= 9 { s = $8 "|" $9 } END { print s }' "$1")" = "escalated|obsolete" ]
}

n1_queue_child_obsolete() {
    # Usage: n1_queue_child_obsolete <ticket> <n1-home> <repo> [start-epoch] — N1-362: 0 only when the child's newest
    # ## Escalations entry is the Headless Guard's "ticket obsolete:" record AND it left no PR (pr_url or open PR) AND no
    # diff (workspace_path HEAD equals memory/<ID>/branch-point, clean tree). The marker alone is child-written and an
    # analysis-stage question also has no diff/PR, so both are required. Fails closed: a missing file, a workspace_path
    # that is not a directory (no fallback to <repo>: its HEAD is not the child's) or any git error returns 1.
    local t="$1" h="$2" repo="$3" start="${4:-}" ov="$2/memory/$1/overview.md" ws bp re='^\[headless\] [^:]+: ticket obsolete:'
    [[ "$(n1_queue_escalation_text "$ov" last)" =~ $re ]] || return 1
    [ -z "$(n1_queue_child_pr_url "$ov")" ] || return 1
    ws=$(n1_read_frontmatter "$ov" workspace_path); [ -n "$ws" ] && [ -d "$ws" ] || return 1
    bp=$(head -n1 "$h/memory/$t/branch-point" 2>/dev/null | tr -d '[:space:]'); [[ "$bp" =~ ^[0-9a-f]{7,40}$ ]] || return 1
    local bpc head
    bpc=$(git -C "$ws" rev-parse --verify -q "$bp^{commit}" 2>/dev/null) && [ -n "$bpc" ] || return 1
    head=$(git -C "$ws" rev-parse --verify -q HEAD 2>/dev/null) && [ "$head" = "$bpc" ] || return 1
    [ -z "$(git -C "$ws" status --porcelain 2>&1)" ] || return 1
    [ -z "$(n1_queue_child_open_pr "$t" "$h" "$repo" "$start")" ]
}

_n1_queue_plan_reason() {
    # Usage: _n1_queue_plan_reason <queue.md> <ticket> — trimmed Reason cell of the ticket's Plan row (last match).
    awk -F'|' -v t="$2" '{ for (i = 1; i <= NF; i++) gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i) }
        $2 ~ /^[0-9]+$/ && $3 == t && NF >= 9 { r = $9 } END { print r }' "$1"
}

n1_queue_held_sweep() {
    # Usage: n1_queue_held_sweep <queue.md>
    # N1-64: a held row whose blocker ended without a PR (failed/escalated/skip) or is not in the
    # plan can never run: mark it skip. N1-114: when the blocker is at pr and the USER has merged
    # its PR (gh state MERGED), fast-forward the blocker repo's local default branch (children
    # branch from it) and release the row to pending. A gh error, a missing pr_url or a sync
    # failure leaves it held for the next tick (bounded by the runner's held timeout).
    # Prints how many held rows still wait or were just released; a released row is counted so
    # the runner does not stop before launching it. Blocker status is re-read per row, so a
    # chain in plan order resolves in one call; the runner sweeps every idle tick.
    # A blocker PR the user CLOSED unmerged skips the row like a failed blocker.
    # Trust: pr_url is child-written; this only reads PR state and never merges, so a forged
    # URL can at worst release a held row early. Non-GitHub-PR URLs count as not merged (SEC-2).
    # Only a merge into the blocker repo's default branch (story mode: its story branch) releases; any other base stays held.
    # The first gh stderr line goes to the runner's stderr (runner.log), not /dev/null.
    local q="$1" num t b st h r url state base d sb why n=0
    while IFS=$'\t' read -r num t _ _ _ _; do
        b=$(n1_queue_blocker_of "$q" "$num"); st=$(n1_queue_ticket_status "$q" "$b")
        [ "$st" = escalated ] && n1_queue_ticket_obsolete "$q" "$b" && st=obsolete
        case "$st" in
            obsolete|no-pr|done-before-run)   # N1-536: a blocker done in the tracker too; N1-362: a verified obsolete blocker left nothing to merge; N1-470: nor did a no-PR one
                n1_queue_row_status "$q" "$num" pending "released: $b $st" ;;
            failed|escalated|skip|'')
                n1_queue_row_status "$q" "$num" skip "blocked by ${b:-?} (${st:-not in plan})"
                continue ;;
            pr)
                IFS=$'\t' read -r h r < <(n1_queue_pending_rows "$q" pr \
                    | awk -F'\t' -v b="$b" '$2 == b { h = $4; r = $3 } END { printf "%s\t%s\n", h, r }')
                url=$(n1_queue_child_pr_url "$h/memory/$b/overview.md"); state=""; base=""
                if [[ "$url" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]]; then
                    # gh stdout -> fd 3 (captured), gh stderr -> first line to our stderr.
                    state=$( { gh pr view --json state,baseRefName -q '.state + " " + .baseRefName' -- "$url" </dev/null 2>&1 >&3 3>&- | head -n1 >&2; } 3>&1 )
                    base=${state#* }; state=${state%% *}
                fi
                if [ "$state" = CLOSED ]; then
                    n1_queue_row_status "$q" "$num" skip "blocked by $b (PR closed)"
                    continue
                fi
                sb=$(n1_queue_story_branch_get "$q" "$r")
                if [ -n "$sb" ]; then   # N1-291: a story child's PR targets its story branch; children are cut from origin/<sb>, no local sync
                    if [ "$state" = MERGED ] && [ "$base" = "$sb" ]; then
                        n1_queue_row_status "$q" "$num" pending "released: $b merged"
                    else
                        # N1-292: the runner merges story children itself. A blocker whose merge ended finish:<why>
                        # (ci-red, dirty, wrong-base, ...) does not merge this run, so its dependent is skipped. MERGED is
                        # tested first: a merged blocker with a stale finish:* Reason still releases.
                        why=$(_n1_queue_plan_reason "$q" "$b")
                        case "$why" in finish:*) n1_queue_row_status "$q" "$num" skip "blocked by $b ($why)"; continue ;; esac
                    fi
                else
                    d=$(N1_HOME="$h" n1_config_val '.git.defaultBranch' 2>/dev/null); d="${d:-main}"
                    if [ "$state" = MERGED ] && [ "$base" = "$d" ] && N1_HOME="$h" n1_queue_sync_default "$r" </dev/null; then
                        n1_queue_row_status "$q" "$num" pending "released: $b merged"
                    fi
                fi ;;
        esac
        n=$((n + 1))
    done < <(n1_queue_pending_rows "$q" held)
    printf '%s' "$n"
}

n1_queue_held_expire() {
    # Usage: n1_queue_held_expire <queue.md> — N1-64: the runner's bounded wait ran out; every
    # remaining held row is skipped (its blocker was never merged). It stays tagged for a later run.
    local q="$1" num t
    while IFS=$'\t' read -r num t _ _ _ _; do
        n1_queue_row_status "$q" "$num" skip "blocked by $(n1_queue_blocker_of "$q" "$num") (not merged)"
    done < <(n1_queue_pending_rows "$q" held)
}

n1_queue_eligible_rows() {
    # Usage: n1_queue_eligible_rows <queue.md> <merge: true|false|function-name>
    # A function name is called with the predecessor row's N1 Home and returns 0 when that home merges its own PRs.
    # N1-303 (the N1-269 eligibility rule): pending Plan rows (n1_queue_pending_rows columns) whose every
    # ## Schedule predecessor is released: at pr (with <merge> true, only once its Runs Outcome is merged, i.e. the
    # queue merged its own PR), done-before-run, no-pr (N1-470: ended with no PR, nothing to merge) or escalated with
    # Reason obsolete (N1-362). A failed/escalated/skip
    # predecessor, or one not in the plan, is a
    # hard edge: the row is marked skip here and not listed (the next call cascades). Any other status
    # (pending, in-progress, awaiting-human, held, deferred) waits. No ## Schedule (a plan made before N1-303)
    # lists every pending row. Reads queue.md only (no gh, no stdin): safe on every runner tick (N1-265).
    local q="$1" merge="$2" sched out="" num t rest p st ok why mrg home
    sched=$(n1_queue_schedule_rows "$q")
    while IFS=$'\t' read -r num t rest; do
        ok=1
        for p in $(awk -F'\t' -v t="$t" '$1 == t { gsub(/,/, " ", $2); print $2 }' <<< "$sched"); do
            st=$(n1_queue_ticket_status "$q" "$p")
            [ "$st" = escalated ] && n1_queue_ticket_obsolete "$q" "$p" && st=done-before-run   # N1-362
            case "$st" in
                done-before-run|no-pr) ;;
                pr)
                    mrg=$merge
                    if [ "$merge" != true ] && [ "$merge" != false ]; then
                        home=$(n1_queue_pending_rows "$q" '.*' | awk -F'\t' -v t="$p" '$2 == t { print $4; exit }')
                        mrg=false; "$merge" "$home" && mrg=true
                    fi
                    if [ "$mrg" = true ] && [ "$(awk -F'|' -v tk="$p" '/^## Runs/ { f = 1; next }
                        f { x = $2; gsub(/ /, "", x); if (x == tk) { o = $5; gsub(/ /, "", o) } } END { print o }' "$q")" != merged ]; then
                        # a chain that ended without merging (Reason finish:<why>) is final unless a merge is still owed
                        why=$(_n1_queue_plan_reason "$q" "$p")
                        case "$why" in
                            finish:*) n1_queue_row_status "$q" "$num" skip "predecessor $p not merged ($why)"
                                      ok=0; break ;;
                        esac
                        ok=0
                    fi ;;
                failed|escalated|skip|'')
                    n1_queue_row_status "$q" "$num" skip "predecessor $p ${st:-not in plan}"
                    ok=0; break ;;
                *) ok=0 ;;
            esac
        done
        if [ "$ok" = 1 ]; then out="$out$num"$'\t'"$t"$'\t'"$rest"$'\n'; fi
    done < <(n1_queue_pending_rows "$q")
    printf '%s' "$out"
}

n1_queue_gated_expire() {
    # Usage: n1_queue_gated_expire <queue.md> [merge] — N1-303: the runner's bounded wait ran out with no pending row
    # eligible; every pending row left (all gated on a ## Schedule predecessor) is skipped. It stays tagged.
    # N1-768: the Reason names the first predecessor that is not released. done-before-run, no-pr, pr with Runs Outcome
    # merged (a merged row keeps Plan status pr) and escalated obsolete (N1-362) count as released, as in
    # n1_queue_eligible_rows (merge: true|false|<home-predicate> as there, default true; a pr predecessor in a home that
    # does not merge counts as released). Reads queue.md only (no gh).
    local q="$1" merge="${2:-true}" num t p st blk mrg home
    while IFS=$'\t' read -r num t _; do
        blk=""
        for p in $(n1_queue_schedule_rows "$q" | awk -F'\t' -v t="$t" '$1 == t { gsub(/,/, " ", $2); print $2 }'); do
            st=$(n1_queue_ticket_status "$q" "$p")
            [ "$st" = escalated ] && n1_queue_ticket_obsolete "$q" "$p" && continue
            if [ "$st" = pr ]; then
                mrg=$merge
                if [ "$merge" != true ] && [ "$merge" != false ]; then
                    home=$(n1_queue_pending_rows "$q" '.*' | awk -F'\t' -v t="$p" '$2 == t { print $4; exit }')
                    mrg=false; "$merge" "$home" && mrg=true
                fi
                [ "$mrg" = true ] || continue
                [ "$(_n1_queue_run_outcome "$q" "$p")" = merged ] && continue
            fi
            case "$st" in done-before-run|no-pr) ;; *) blk="$p"; break ;; esac
        done
        n1_queue_row_status "$q" "$num" skip "predecessor ${blk:+$blk }not released (not at PR or not merged)"
    done < <(n1_queue_pending_rows "$q")
}

n1_queue_sync_default() {
    # Usage: n1_queue_sync_default <repo>
    # N1-64 (CR-1) / N1-114: after the user merges a blocking child's PR, n1_queue_held_sweep
    # fast-forwards the blocker repo's LOCAL default branch before releasing held rows. Children
    # branch from the local default (workspace-isolation.md § Ensure Worktree: `git branch <TARGET> $DEFAULT`),
    # so a stale local default hands a freshly-released ticket a
    # branch-point missing the commit that was just merged. Reads git.defaultBranch from the
    # repo's own N1 Home (caller sets N1_HOME to the blocker's home); falls back to "main".
    # ponytail: single fetch+ff-only, no retry/backoff; add one if flaky CI networks make this noisy.
    local repo="$1" d cur
    [ -d "$repo" ] || { echo "n1-queue: sync: no such repo $repo" >&2; return 1; }
    d=$(n1_config_val '.git.defaultBranch'); d="${d:-main}"
    # SEC-11: d comes from config, not attacker data, but validate before it reaches a refspec.
    git check-ref-format --branch "$d" >/dev/null 2>&1 || { echo "n1-queue: sync: invalid default branch $d" >&2; return 1; }
    git -C "$repo" fetch origin "$d" >&2 || { echo "n1-queue: sync: fetch origin $d failed in $repo" >&2; return 1; }
    cur=$(git -C "$repo" branch --show-current 2>/dev/null)
    if [ "$cur" = "$d" ]; then
        git -C "$repo" merge --ff-only "origin/$d" >&2 || { echo "n1-queue: sync: ff-only merge of $d failed in $repo" >&2; return 1; }
    else
        git -C "$repo" fetch origin "refs/heads/$d:refs/heads/$d" >&2 || { echo "n1-queue: sync: fetch origin $d:$d failed in $repo" >&2; return 1; }
    fi
}

n1_queue_story_branch_ensure() {
    # Usage: n1_queue_story_branch_ensure <repo> <id> <default-branch> [prefix=story|queue] [fresh=0|1] [base-sha]
    # N1-290: makes origin carry <prefix>/<id> before a story queue (N1-446: or a list/tag queue with integration: queue)
    # launches its children. A branch already on origin is reused as is (never reset, never force-pushed: resumes keep
    # merged work), unless fresh=1: a queue branch is new per first start, so a name already on origin is foreign or
    # stale work and is refused. An absent one is cut from origin/<default> after a fetch and pushed with a plain push
    # of the remote-tracking ref, so no local branch or checkout is touched. N1-447: with a 40-hex <base-sha> (the
    # predecessor queue tip, already fetched by n1_queue_chain_pred_find) an absent branch is cut at that commit instead.
    # Non-zero with a last stderr line "n1-queue: <prefix> branch: <reason>" on any failure.
    local repo="$1" p="${4:-story}" fresh="${5:-0}" base="${6:-}" d="$3" b heads
    case "$p" in story|queue) ;; *) echo "n1-queue: story branch: invalid prefix $p" >&2; return 1 ;; esac
    b="$p/$2"
    [ -d "$repo" ] || { echo "n1-queue: $p branch: no such repo $repo" >&2; return 1; }
    # SEC-11: validate both names before they reach a refspec. The id is free-form frontmatter (story) or built from the
    # queue id (queue), so it is held to the tracker id grammar first (check-ref-format alone admits quotes, `;`, `|`,
    # `$`); the branch cell written by n1_queue_story_branch_set must then equal the pushed ref.
    case "$2" in ''|-*|*[!A-Za-z0-9._-]*) echo "n1-queue: $p branch: invalid $p id $2" >&2; return 1 ;; esac
    { [ -n "$2" ] && git check-ref-format --branch "$b" >/dev/null 2>&1; } || { echo "n1-queue: $p branch: invalid branch name $b" >&2; return 1; }
    git check-ref-format --branch "$d" >/dev/null 2>&1 || { echo "n1-queue: $p branch: invalid default branch $d" >&2; return 1; }
    [ -z "$base" ] || [[ "$base" =~ ^[0-9a-f]{40}$ ]] || { echo "n1-queue: $p branch: invalid base $base" >&2; return 1; }
    heads=$(git -C "$repo" ls-remote --heads origin "refs/heads/$b" 2>/dev/null) \
        || { echo "n1-queue: $p branch: ls-remote origin failed in $repo" >&2; return 1; }
    if [ -n "$heads" ]; then
        [ "$fresh" = 1 ] || return 0
        echo "n1-queue: $p branch: $b already exists on origin in $repo" >&2; return 1
    fi
    git -C "$repo" fetch origin "+refs/heads/$d:refs/remotes/origin/$d" >&2 || { echo "n1-queue: $p branch: fetch origin $d failed in $repo" >&2; return 1; }
    [ -z "$base" ] || git -C "$repo" cat-file -e "$base^{commit}" 2>/dev/null || { echo "n1-queue: $p branch: base $base not in $repo" >&2; return 1; }
    git -C "$repo" push origin "${base:-refs/remotes/origin/$d}:refs/heads/$b" >&2 \
        || { echo "n1-queue: $p branch: push of $b to origin failed in $repo" >&2; return 1; }
}

n1_queue_story_branch_set() {
    # Usage: n1_queue_story_branch_set <queue.md> <repo> <branch> [<nwo>]
    # N1-290: upserts <repo>'s row in the "## Story Branches" table ("| Repo | Branch | Repo nwo |"; Repo is the Plan row's
    # Repo cell, so N1-291/292 join on it). A file without the section gets it inserted before ## Runs, which stays
    # last. Repo cell sanitized; a branch the sanitizer would alter is refused. Fails closed (returns 1, file untouched) on more than one "## Story Branches" heading
    # or no "## Runs" line.
    # N1-419: <nwo> is the repo's GitHub owner/name, written once: a recorded value is kept and the passed one ignored, so a
    # --run resume never replaces it with a read from a remote a child may have edited. A <nwo> the sanitizer would alter is
    # refused. Without <nwo> and without a recorded value the row has no third cell (as before).
    local file="$1" n repo branch nwo tmp
    [ -f "$file" ] || return 1
    n=$(grep -c '^## Story Branches$' "$file" || true)
    { [ "$n" -le 1 ] && grep -q '^## Runs$' "$file"; } || return 1
    repo=$(_n1_queue_sanitize_cell "$2"); branch=$(_n1_queue_sanitize_cell "$3")
    [ "$branch" = "$3" ] || return 1   # a cell that would differ from the pushed ref is never recorded
    nwo=$(n1_queue_story_nwo_get "$file" "$2") || return 1
    if [ -z "$nwo" ]; then nwo=$(_n1_queue_sanitize_cell "${4:-}"); [ "$nwo" = "${4:-}" ] || return 1; fi
    tmp=$(mktemp "${file}.XXXXXX")
    has="$n" repo="$repo" branch="$branch" nwo="$nwo" awk '
        BEGIN { FS = "|"; r = ENVIRON["repo"]; row = "| " r " | " ENVIRON["branch"] " |"; if (ENVIRON["nwo"] != "") row = row " " ENVIRON["nwo"] " |" }
        ENVIRON["has"] == 0 && /^## Runs$/ {
            print "## Story Branches"; print "| Repo | Branch | Repo nwo |"; print "|------|--------|----------|"; print row; print ""
        }
        /^## Story Branches$/ { f = 1; print; next }
        f && /^## / { f = 0 }
        f && ENVIRON["nwo"] != "" && /^\|[[:space:]]*Repo[[:space:]]*\|[[:space:]]*Branch[[:space:]]*\|[[:space:]]*$/ { print "| Repo | Branch | Repo nwo |"; next }
        f && /^\|[[:space:]]*:?-/ { if (ENVIRON["nwo"] != "" && NF == 4) print "|------|--------|----------|"; else print; print row; next }
        f && NF >= 4 { c = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", c); if (c == r) next }
        { print }' "$file" > "$tmp" && mv "$tmp" "$file" || { rm -f "$tmp"; false; }
}

_n1_queue_story_cell() {
    # Usage: _n1_queue_story_cell <queue.md> <repo> <field> — the <field> (awk -F'|' index: 3 Branch, 4 Repo nwo) of
    # <repo>'s "## Story Branches" row. No file, section or row prints nothing with status 0. More than one
    # "## Story Branches" heading, or more than one row for <repo>, fails closed (nothing, status 1).
    [ -f "$1" ] || return 0
    local n; n=$(grep -c '^## Story Branches$' "$1" || true)
    [ "$n" -le 1 ] || return 1
    r="$(_n1_queue_sanitize_cell "$2")" awk -F'|' -v c="$3" '
        BEGIN { r = ENVIRON["r"] }
        /^## Story Branches$/ { f = 1; next }
        /^## / { f = 0 }
        f && NF >= 4 {
            a = $2; b = $c
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", a); gsub(/^[[:space:]]+|[[:space:]]+$/, "", b)
            if (a == r) { if (++k == 1) v = b }
        }
        END { if (k > 1) exit 1; if (k == 1) print v }' "$1"
}

n1_queue_story_branch_get() {
    # Usage: n1_queue_story_branch_get <queue.md> <repo>
    # N1-290: prints the "## Story Branches" branch for <repo>. No file, section or row (tag mode, plans made before
    # N1-290) prints nothing with status 0. More than one "## Story Branches" heading fails closed (nothing, status 1).
    _n1_queue_story_cell "$1" "$2" 3
}

n1_queue_story_nwo_get() {
    # Usage: n1_queue_story_nwo_get <queue.md> <repo>
    # N1-419: prints the GitHub owner/name the runner recorded for <repo> at story-branch setup (3rd cell, "Repo nwo").
    # A row without the cell (queues set up before N1-419) prints nothing with status 0. Fails closed like the branch getter.
    _n1_queue_story_cell "$1" "$2" 4
}

n1_queue_final_pr_set() {
    # Usage: n1_queue_final_pr_set <queue.md> <repo> <pr-url|-> <draft> <mergeable> <note>
    # N1-293: upserts <repo>'s row in "## Final PRs" ("| Repo | PR | Draft | Mergeable | Note |"), inserted before
    # ## Runs (which stays last), as n1_queue_story_branch_set does. The PR cell is a GitHub PR URL or "-"; the other
    # cells are sanitized. Fails closed (returns 1, file untouched) on any other PR cell, more than one "## Final PRs"
    # heading or no "## Runs" line.
    # N1-424: the Note carries the runner merge result: "merged..." or "waits: <reason>" (see references/architecture.md).
    local file="$1" n tmp repo row
    [ -f "$file" ] || return 1
    [[ "$3" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] || [ "$3" = - ] || return 1
    n=$(grep -c '^## Final PRs$' "$file" || true)
    { [ "$n" -le 1 ] && grep -q '^## Runs$' "$file"; } || return 1
    repo=$(_n1_queue_sanitize_cell "$2")
    row="| $repo | $3 | $(_n1_queue_sanitize_cell "$4") | $(_n1_queue_sanitize_cell "$5") | $(_n1_queue_sanitize_cell "$6") |"
    tmp=$(mktemp "${file}.XXXXXX") || return 1
    has="$n" repo="$repo" row="$row" awk '
        BEGIN { FS = "|"; r = ENVIRON["repo"]; row = ENVIRON["row"] }
        ENVIRON["has"] == 0 && /^## Runs$/ {
            print "## Final PRs"; print "| Repo | PR | Draft | Mergeable | Note |"; print "|------|----|-------|-----------|------|"; print row; print ""
        }
        /^## Final PRs$/ { f = 1; print; next }
        f && /^## / { f = 0 }
        f && ENVIRON["nwo"] != "" && /^\|[[:space:]]*Repo[[:space:]]*\|[[:space:]]*Branch[[:space:]]*\|[[:space:]]*$/ { print "| Repo | Branch | Repo nwo |"; next }
        f && /^\|[[:space:]]*:?-/ { if (ENVIRON["nwo"] != "" && NF == 4) print "|------|--------|----------|"; else print; print row; next }
        f && NF >= 7 { c = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", c); if (c == r) next }
        { print }' "$file" > "$tmp" && mv "$tmp" "$file" || { rm -f "$tmp"; false; }
}

n1_queue_final_prs() {
    # Usage: n1_queue_final_prs <queue.md> [<events.jsonl> <run_id>] — N1-293: the "## Final PRs" rows as
    # "<repo>\t<pr>\t<draft>\t<mergeable>\t<note>" (header and separator skipped). No file or section prints nothing.
    # Children can write the file, so nothing prints unless there is exactly one heading (the writer's fail-closed
    # rule), and only rows whose Repo is a Plan row repo and whose PR cell is a GitHub PR URL or "-" are printed. With
    # events and run_id, a URL row also needs a final_pr_opened event of that run with the same pr (runner-written).
    [ -f "$1" ] || return 0
    [ "$(grep -c '^## Final PRs$' "$1" || true)" = 1 ] || return 0
    local plan opened=""; plan=$(n1_queue_pending_rows "$1" '.*' | cut -f3)
    if [ -n "${2:-}" ]; then
        opened=$(jq -r --arg r "${3:-}" 'select(.event == "final_pr_opened" and .run_id == $r) | .pr' "$2" 2>/dev/null) || opened=""
    fi
    plan="$plan" opened="$opened" chk="${2:+1}" awk -F'|' '
        BEGIN { n = split(ENVIRON["plan"], a, "\n"); for (i = 1; i <= n; i++) ok[a[i]] = 1
                n = split(ENVIRON["opened"], b, "\n"); for (i = 1; i <= n; i++) ev[b[i]] = 1 }
        /^## Final PRs$/ { f = 1; next } /^## / { f = 0 }
        f && NF >= 7 && !/^\|[[:space:]]*:?-/ {
            for (i = 2; i <= 6; i++) gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i)
            if ($2 != "Repo" && ($2 in ok) && ($3 == "-" || ($3 ~ /^https:\/\/github\.com\/[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+\/pull\/[0-9]+$/ && (ENVIRON["chk"] == "" || ($3 in ev)))))
                printf "%s\t%s\t%s\t%s\t%s\n", $2, $3, $4, $5, $6
        }' "$1"
}

n1_queue_final_pr_waiting() {
    # Usage: n1_queue_final_pr_waiting <queue.md> — N1-777: the n1_queue_final_prs rows (no events) whose Note carries
    # "waits: " at its start or after "; " (the runner prefixes other notes, so not only at the start). A --run relaunch re-runs the final-PR gates for them, so n1-queue run counts them as LEFT.
    n1_queue_final_prs "$1" | awk -F'\t' '$5 ~ /(^|; )waits: /'
}

n1_queue_pred_set() {
    # Usage: n1_queue_pred_set <queue.md> <repo> <queue> <branch> <pr> <base> <head> <status>
    # N1-447: upserts <repo>'s row in "## Predecessor" ("| Repo | Queue | Branch | PR | Base | Head | Status |"): the
    # predecessor queue branch this queue branch was cut from. Base is the predecessor tip at the cut (the --onto
    # upstream, never changed), Head the predecessor PR head expected at its merge. Inserted before ## Runs like
    # n1_queue_final_pr_set. Fails closed (returns 1, file untouched) on a Queue outside the id grammar, a Branch other
    # than queue/<Queue>, a PR that is not a GitHub PR URL, a Base or Head that is not 40-hex, a Status other than
    # waiting|rebased|stopped, more than one "## Predecessor" heading, or no "## Runs" line.
    local file="$1" n tmp repo row
    [ -f "$file" ] || return 1
    case "$3" in ''|-*|*[!A-Za-z0-9._-]*) return 1 ;; esac
    [ "$4" = "queue/$3" ] || return 1
    [[ "$5" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+$ ]] || return 1
    [[ "$6" =~ ^[0-9a-f]{40}$ ]] && [[ "$7" =~ ^[0-9a-f]{40}$ ]] || return 1
    case "$8" in waiting|rebased|stopped) ;; *) return 1 ;; esac
    n=$(grep -c '^## Predecessor$' "$file" || true)
    { [ "$n" -le 1 ] && grep -q '^## Runs$' "$file"; } || return 1
    repo=$(_n1_queue_sanitize_cell "$2")
    row="| $repo | $3 | $4 | $5 | $6 | $7 | $8 |"
    tmp=$(mktemp "${file}.XXXXXX") || return 1
    has="$n" repo="$repo" row="$row" awk '
        BEGIN { FS = "|"; r = ENVIRON["repo"]; row = ENVIRON["row"] }
        ENVIRON["has"] == 0 && /^## Runs$/ {
            print "## Predecessor"; print "| Repo | Queue | Branch | PR | Base | Head | Status |"; print "|------|-------|--------|----|------|------|--------|"; print row; print ""
        }
        /^## Predecessor$/ { f = 1; print; next }
        f && /^## / { f = 0 }
        f && ENVIRON["nwo"] != "" && /^\|[[:space:]]*Repo[[:space:]]*\|[[:space:]]*Branch[[:space:]]*\|[[:space:]]*$/ { print "| Repo | Branch | Repo nwo |"; next }
        f && /^\|[[:space:]]*:?-/ { if (ENVIRON["nwo"] != "" && NF == 4) print "|------|--------|----------|"; else print; print row; next }
        f && NF >= 9 { c = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", c); if (c == r) next }
        { print }' "$file" > "$tmp" && mv "$tmp" "$file" || { rm -f "$tmp"; false; }
}

n1_queue_preds() {
    # Usage: n1_queue_preds <queue.md> — N1-447: "## Predecessor" rows as
    # "<repo>\t<queue>\t<branch>\t<pr>\t<base>\t<head>\t<status>". Nothing unless there is exactly one heading (the
    # writer's fail-closed rule); a row with any cell the writer would refuse is dropped (children can write the file).
    [ -f "$1" ] || return 0
    [ "$(grep -c '^## Predecessor$' "$1" || true)" = 1 ] || return 0
    awk -F'|' '/^## Predecessor$/ { f = 1; next } /^## / { f = 0 }
        f && NF >= 9 && !/^\|[[:space:]]*:?-/ {
            for (i = 2; i <= 8; i++) gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i)
            if ($3 ~ /^[A-Za-z0-9._][A-Za-z0-9._-]*$/ && $4 == "queue/" $3 \
                && $5 ~ /^https:\/\/github\.com\/[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+\/pull\/[0-9]+$/ \
                && $6 ~ /^[0-9a-f]+$/ && length($6) == 40 && $7 ~ /^[0-9a-f]+$/ && length($7) == 40 \
                && $8 ~ /^(waiting|rebased|stopped)$/)
                printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $2, $3, $4, $5, $6, $7, $8
        }' "$1"
}

n1_queue_preds_invalid() {
    # Usage: n1_queue_preds_invalid <queue.md> — N1-447: status 0 when "## Predecessor" metadata is corrupt (more than one
    # heading, or a table row n1_queue_preds drops), so callers can tell it from a queue with no predecessor.
    [ -f "$1" ] || return 1
    local h t v
    h=$(grep -c '^## Predecessor$' "$1" || true)
    [ "$h" -le 1 ] || return 0
    [ "$h" = 1 ] || return 1
    t=$(awk '/^## Predecessor$/ { f = 1; next } /^## / { f = 0 } f && /^\|/ && !/^\|[[:space:]]*:?-/ && !/^\|[[:space:]]*Repo[[:space:]]*\|/' "$1" | wc -l)
    v=$(n1_queue_preds "$1" | wc -l)
    [ "$t" -ne "$v" ]
}

n1_queue_chain_pred_find() {
    # Usage: n1_queue_chain_pred_find <repo> <default-branch> <own-id> <registry-dir> <nwo>
    # N1-447: the predecessor of a new queue branch in <repo>. Candidates: the ## Story Branches branch for <repo> of every
    # <registry-dir>/*/queue.md with integration: queue, named queue/<base>-<YYYYMMDDTHHMMSSZ> (own id excluded), most
    # recent stamp first (user decision). The first whose final PR into <default> is OPEN wins; its PR is re-derived
    # through gh (n1_queue_final_pr_find), never read from the other queue.md. A candidate with no open final PR (still
    # running, interrupted, merged or closed) is skipped: no chaining (user decision, N1-446 behaviour). The branch is
    # fetched to refs/remotes/origin/<branch>; a tip that differs from the PR headRefOid means no chaining.
    # Prints "<queue>\t<branch>\t<pr>\t<tip>" or nothing; always status 0.
    # N1-827 SEC-1: <nwo> is the owner/name setup read and compared with ## Story Branches (SB_NWO), never a read of the
    # child-editable remote here. Empty means no chaining (fail closed).
    local repo="$1" def="$2" own="$3" reg="$4" nwo="${5:-}" b id found url tip st head
    [ -n "$nwo" ] || return 0
    while IFS= read -r b; do
        id=${b#queue/}
        { [ "$id" != "$own" ] && _n1_queue_valid_branch "$b"; } || continue
        found=$(n1_queue_final_pr_find "$nwo" "$b" "$def")
        [ -n "$found" ] || continue
        url=${found%%$'\t'*}
        git -C "$repo" fetch -q origin "+refs/heads/$b:refs/remotes/origin/$b" </dev/null >/dev/null 2>&1 || return 0
        tip=$(git -C "$repo" rev-parse -q --verify "refs/remotes/origin/$b^{commit}" 2>/dev/null)
        IFS=$'\t' read -r st _ head <<< "$(n1_queue_pr_view "$url")"
        { [[ "$tip" =~ ^[0-9a-f]{40}$ ]] && [ "$st" = OPEN ] && [ "$head" = "$tip" ]; } || return 0
        printf '%s\t%s\t%s\t%s\n' "$id" "$b" "$url" "$tip"
        return 0
    done < <(for f in "$reg"/*/queue.md; do
            [ -f "$f" ] && [ "$(n1_read_frontmatter "$f" integration)" = queue ] || continue
            n1_queue_story_branch_get "$f" "$repo" 2>/dev/null
        done | grep -E '^queue/[A-Za-z0-9][A-Za-z0-9._-]*-[0-9]{8}T[0-9]{6}Z$' \
             | awk '{ print substr($0, length($0) - 15) "\t" $0 }' | sort -r | cut -f2 | awk '!seen[$0]++')
    return 0
}

n1_queue_already_run() {
    # Usage: n1_queue_already_run <overview.md>
    # Exit 0 and print the stamped queue_run_id when a previous queue run handled this
    # ticket and did not confirm the tag release (stale tag -> exclude from intake).
    # Exit 1 when never queued, or when the tag was released and a human re-added it.
    local ov="$1" run
    run=$(n1_read_frontmatter "$ov" queue_run_id)
    [ -n "$run" ] || return 1
    [ "$(n1_read_frontmatter "$ov" queue_tag_removed)" = true ] && return 1
    printf '%s' "$run"
}

n1_queue_decisions_row() {
    # Usage: n1_queue_decisions_row <queue.md> <ticket>
    # Prints Touches<TAB>Order<TAB>Pre-Decision<TAB>Desc Checksum<TAB>Notes for <ticket>'s row
    # in the ## Decisions table (NP-203). Fails closed (prints nothing) unless the file has
    # exactly one "## Decisions" heading and exactly one matching row for <ticket> — an
    # untrusted ticket title containing a "## Decisions" line or a forged extra row must
    # never be trusted to authorize a pre-decision (SEC-2). Section-scoped: Plan/Runs rows
    # never match. Fields may be empty: read them with cut -f<N>, not IFS=tab read (collapses).
    [ -f "$1" ] || return 0
    [ "$(grep -c '^## Decisions$' "$1")" = 1 ] || return 0
    awk -F'|' -v t="$2" '
        /^## Decisions$/ { f = 1; next }
        /^## / { f = 0 }
        f {
            for (i = 1; i <= NF; i++) gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i)
            if ($2 == t && NF >= 8) { matches++; row = sprintf("%s\t%s\t%s\t%s\t%s", $3, $4, $5, $6, $7) }
        }
        END { if (matches == 1) print row }' "$1"
}

n1_queue_decisions_write_row() {
    # Usage: n1_queue_decisions_write_row <queue.md> <ticket> <touches> <order> <predecision> <checksum> <notes>
    # Replaces the ## Decisions row for <ticket> in place; every cell is sanitized (NP-203
    # CR-2), the write-side counterpart of n1_queue_decisions_row's fail-closed read. No-op
    # (returns 0) when the file or the row is missing; fails closed (CR-5, mirrors the reader's
    # own guard) unless the file has exactly one `^## Decisions$` heading — an untrusted title
    # containing a forged heading line must never be allowed to redirect this write.
    local file="$1" ticket="$2"
    [ -f "$file" ] || return 0
    [ "$(grep -c '^## Decisions$' "$file")" = 1 ] || return 1
    local touches order predecision checksum notes
    touches=$(_n1_queue_sanitize_cell "$3")
    order=$(_n1_queue_sanitize_cell "$4")
    predecision=$(_n1_queue_sanitize_cell "$5")
    checksum=$(_n1_queue_sanitize_cell "$6")
    notes=$(_n1_queue_sanitize_cell "$7")
    local tmp; tmp=$(mktemp "${file}.XXXXXX")
    # Sanitized values are passed via ENVIRON[], never awk -v (NP-203 SEC-3): see
    # n1_queue_row_status for why -v's escape processing would undo the sanitizer.
    t="$ticket" touches="$touches" order="$order" pd="$predecision" cksum="$checksum" notes="$notes" awk '
        BEGIN {
            FS = "|"
            t=ENVIRON["t"]; touches=ENVIRON["touches"]; order=ENVIRON["order"]
            pd=ENVIRON["pd"]; cksum=ENVIRON["cksum"]; notes=ENVIRON["notes"]
        }
        /^## Decisions$/ { f = 1; print; next }
        /^## / { f = 0 }
        f {
            f2 = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", f2)
            if (f2 == t && NF >= 8) {
                printf "| %s | %s | %s | %s | %s | %s |\n", f2, touches, order, pd, cksum, notes
                next
            }
        }
        { print }
    ' "$file" > "$tmp" && mv "$tmp" "$file" || { rm -f "$tmp"; false; }
}

n1_queue_content_hash() {
    # Usage: n1_queue_content_hash <title-file> <desc-file>
    # Prints sha256(contents of <title-file> + "\n" + contents of <desc-file>): sha256sum,
    # shasum -a 256 fallback (NP-203 SEC-3 — replaces cksum/CRC32, which is trivially
    # forgeable). Both arguments are files, never inline text (NP-203 SEC-1): a ticket title
    # is untrusted tracker text, and interpolating it into a shell string executed by a
    # headless child is command injection (CWE-78) — hooks/desc-capture.sh writes both files
    # from the tracker fetch (N1-326). Fails closed (SEC-5): prints nothing and returns 1
    # when either file is missing, so a fetch failure never silently hashes as "unchanged".
    # Shared by preview.md's Desc Checksum snapshot, run.md's staleness re-check, and the
    # child-side TOCTOU guard in autonomy-headless-predecision.md, so all three agree on one definition
    # of "changed".
    [ -f "$1" ] || return 1
    [ -f "$2" ] || return 1
    { cat "$1"; printf '\n'; cat "$2"; } | { command -v sha256sum >/dev/null 2>&1 && sha256sum || shasum -a 256; } | cut -d' ' -f1
}

n1_desc_mark() {
    # Usage: n1_desc_mark <pre|post|guard|queue> <KEY> [<queue-id>]
    # N1-326: one-shot destination marker for hooks/desc-capture.sh. Run it in its own bash call right
    # before the tracker read of <KEY>; the hook then writes that fetch's title/description to
    # memory/<KEY>/.desc-pre|.desc-post|.guard-live.{title,txt} or queue/<queue-id>/desc/<KEY>.{title,txt}.
    # Writes $N1_HOME/.desc-marker/<session-id>/<KEY> holding validated tokens only (never a path, never
    # tracker text); re-marking a key overwrites. Sweeps markers older than 60 minutes first.
    # Returns 1 and writes nothing on a bad kind, key, queue id or session id.
    local kind="${1:-}" key="${2:-}" qid="${3:-}" sid dir line
    type n1_session_id >/dev/null 2>&1 || return 1
    sid=$(n1_session_id)
    [[ "$sid" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
    [[ "$key" =~ ^[A-Z][A-Z0-9_]*-[0-9]+$ ]] || return 1
    case "$kind" in
        pre|post|guard) [ -z "$qid" ] || return 1; line=$kind ;;
        queue) [[ "$qid" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1; line="queue $qid" ;;
        *) return 1 ;;
    esac
    [ -n "${N1_HOME:-}" ] || return 1
    dir="$N1_HOME/.desc-marker"
    [ ! -L "$dir" ] || return 1
    find "$dir" -type f -mmin +60 -delete 2>/dev/null
    find "$dir" -mindepth 1 -type d -empty -delete 2>/dev/null
    dir="$dir/$sid"
    mkdir -p "$dir" 2>/dev/null && [ ! -L "$dir" ] || return 1
    rm -f "$dir/$key"
    printf '%s\n' "$line" > "$dir/$key"
}

n1_desc_unmark() {
    # Usage: n1_desc_unmark <KEY>: drop this session's pending capture marker for <KEY> (desc-hash-chain Gate).
    local key="${1:-}" sid
    type n1_session_id >/dev/null 2>&1 || return 1
    sid=$(n1_session_id)
    [[ "$sid" =~ ^[a-zA-Z0-9_-]+$ ]] && [[ "$key" =~ ^[A-Z][A-Z0-9_]*-[0-9]+$ ]] && [ -n "${N1_HOME:-}" ] || return 1
    rm -f "$N1_HOME/.desc-marker/$sid/$key"
}

n1_desc_hash_is_trusted() {
    # Usage: n1_desc_hash_is_trusted <ticket-id> <sha256>
    # NP-231 trusted-hash chain. Exit 0 when <sha256> is the ticket's plan-time Desc Checksum or a
    # hash this queue run recorded after one of N1's own description writes (n1_desc_hash_record);
    # exit 1 otherwise. Hashes come only from n1_queue_content_hash over file-written tracker text
    # (SEC-1). Fails closed (SEC-5): a malformed id/hash, no trustworthy plan (N1_QUEUE_DIR or
    # N1_QUEUE_RUN_ID unset, or queue.md run_id mismatch, SEC-L1), or an empty plan checksum
    # trusts nothing; a missing/unreadable .desc-hashes leaves only the plan hash.
    local id="$1" h="$2" plan f
    [[ "$id" =~ ^[A-Z][A-Z0-9_]*-[0-9]+$ ]] || return 1
    [[ "$h" =~ ^[0-9a-f]{64}$ ]] || return 1
    [ -n "${N1_QUEUE_DIR:-}" ] && [ -n "${N1_QUEUE_RUN_ID:-}" ] || return 1
    [ "$(n1_read_frontmatter "$N1_QUEUE_DIR/queue.md" run_id 2>/dev/null)" = "$N1_QUEUE_RUN_ID" ] || return 1
    plan=$(n1_queue_decisions_row "$N1_QUEUE_DIR/queue.md" "$id" 2>/dev/null | cut -f4)
    [ -n "$plan" ] || return 1
    [ "$h" = "$plan" ] && return 0
    f="${N1_HOME:-}/memory/$id/.desc-hashes"
    [ -n "${N1_HOME:-}" ] && [ -r "$f" ] || return 1
    RID="$N1_QUEUE_RUN_ID" H="$h" awk -F'\t' '$1 == ENVIRON["RID"] && $2 == ENVIRON["H"] { ok = 1 } END { exit !ok }' "$f" 2>/dev/null
}

n1_desc_hash_record() {
    # Usage: n1_desc_hash_record <ticket-id> <pre-write-sha256> <post-write-sha256>
    # NP-231: append "<N1_QUEUE_RUN_ID>\t<post>" to $N1_HOME/memory/<id>/.desc-hashes only when
    # <pre> (the live hash snapshotted right before N1's tracker write) is already trusted, so a
    # human edit that landed before the write is never laundered into the trusted set.
    # Exit 1 and record nothing on any failure (SEC-5).
    # ponytail: check-then-write window; a human edit landing between N1's write and its
    # re-fetch is absorbed. Single writer per ticket in queue runs; close with a tracker-side
    # conditional update (version/ETag) if it bites.
    local id="$1" pre="$2" post="$3"
    n1_desc_hash_is_trusted "$id" "$pre" || return 1
    [[ "$post" =~ ^[0-9a-f]{64}$ ]] || return 1
    [ -n "${N1_HOME:-}" ] || return 1
    mkdir -p "$N1_HOME/memory/$id" && printf '%s\t%s\n' "$N1_QUEUE_RUN_ID" "$post" >> "$N1_HOME/memory/$id/.desc-hashes"
}

n1_queue_stale() {
    # Usage: n1_queue_stale <queue.md>
    # Exit 0 when frontmatter planned_at is older than queue.staleAfterHours (default 24),
    # missing/unparseable, or in the future (a future planned_at is clock skew or a forged
    # timestamp, never grounds to treat the plan as fresh — NP-203 SEC-L3). Exit 1 when fresh.
    local at epoch hours diff
    at=$(n1_read_frontmatter "$1" planned_at)
    [ -n "$at" ] || return 0
    epoch=$(date -u -d "$at" +%s 2>/dev/null || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$at" +%s 2>/dev/null) || return 0
    hours=$(n1_queue_val staleAfterHours)
    case "$hours" in ''|*[!0-9]*) hours=24 ;; esac
    diff=$(( $(date -u +%s) - epoch ))
    [ "$diff" -lt 0 ] && return 0
    [ "$diff" -gt $(( hours * 3600 )) ]
}

n1_queue_overlap_order() {
    # Usage: printf '%s\t%s[\t%s]\n' <ticket> <touches> [<blocker>] ... | n1_queue_overlap_order
    # Prints "<ticket>\t<note>" in execution order (NP-203). Tickets whose comma-separated
    # Touches share a token (case-insensitive) run lowest ticket number first; all other
    # ordering keeps input order. Note: "after <ticket> (<token>)" for the nearest earlier
    # overlapping ticket. A ticket with NO overlap relationship at all (it never blocks and
    # is never blocked) can still get bumped ahead of its input position as a side effect of
    # the ready-scan skipping a blocked, unrelated ticket; that case is flagged
    # "moved up (unrelated overlap elsewhere)" so the plan table never shows a silent
    # reorder with no explanation. All other unchanged slots print an empty note.
    # N1-524: optional third field = the ticket a held row waits on (its blocked_on <ID>). A row whose blocker is in
    # the input runs after that blocker and never holds back other rows. A non-held row is gated only by lower-numbered
    # non-held overlappers; a held row also waits for every remaining non-held overlapper, whatever its number. Blockers outside the input are ignored. If no row is ready (a blocker cycle intake
    # should have excluded), the first remaining row is taken, so every row still prints exactly once.
    # ponytail: O(n^3) Kahn sort; fine at queue.maxTickets scale, index tokens if batches grow.
    awk -F'\t' '
    function num(k) { sub(/.*-/, "", k); return k + 0 }
    function shared(a, b,    m, i, c, arr) {
        m = split(list[a], arr, ",")
        for (i = 1; i <= m; i++) { c = arr[i]; if (c != "" && ((b, c) in has)) return c }
        return ""
    }
    {
        n++; key[n] = $1; list[n] = ""; idx[$1] = n
        b = $3; gsub(/^[[:space:]]+|[[:space:]]+$/, "", b); blk[n] = b
        m = split(tolower($2), parts, ",")
        for (i = 1; i <= m; i++) {
            c = parts[i]; gsub(/^[[:space:]]+|[[:space:]]+$/, "", c)
            if (c != "" && !((n, c) in has)) { has[n, c] = 1; list[n] = list[n] "," c }
        }
    }
    END {
        for (i = 1; i <= n; i++) held[i] = (blk[i] != "" && (blk[i] in idx) && idx[blk[i]] != i)
        for (a = 1; a <= n; a++)
            for (b = 1; b <= n; b++)
                if (a != b && shared(a, b) != "") { related[a] = 1; related[b] = 1 }
        for (out = 1; out <= n; out++) {
            pick = 0; first = 0
            for (i = 1; i <= n; i++) {
                if (done[i]) continue
                if (!first) first = i
                ready = !(held[i] && !done[idx[blk[i]]])
                for (j = 1; ready && j <= n; j++)
                    if (!done[j] && j != i && !held[j] && (held[i] || num(key[j]) < num(key[i])) && shared(i, j) != "") ready = 0
                if (ready) { pick = i; break }
            }
            i = pick ? pick : first
            done[i] = 1; seq[out] = i; note = ""
            for (k = out - 1; k >= 1; k--) { c = shared(i, seq[k]); if (c != "") { note = "after " key[seq[k]] " (" c ")"; break } }
            if (note == "" && !related[i] && !held[i] && out != i) note = "moved up (unrelated overlap elsewhere)"
            printf "%s\t%s\n", key[i], note
        }
    }'
}

n1_queue_overlap_preds() {
    # Usage: printf '%s\t%s\t%s\n' <ticket> <touches> <blocker-or-empty> ... | n1_queue_overlap_preds
    # N1-303: prints "<ticket>\t<after>" per input line in input (execution) order. <after> is the comma list of
    # EVERY earlier ticket sharing a Touches token (case-insensitive, trimmed: the tokens n1_queue_overlap_order
    # uses). Overlap is not transitive, so this is not only the nearest overlapper an Order note names.
    # N1-318: Blocks always wins over overlap. An earlier ticket j is not listed when j already depends on this
    # ticket (directly or transitively) through Blocks edges plus overlap edges kept so far: that edge would
    # close a cycle and nothing would start. Blockers outside the input are ignored.
    awk -F'\t' '
    function reach(from, to,    sp, st, v, k, m, p) {   # does `from` depend on `to`?
        delete vis; sp = 1; st[1] = from; vis[from] = 1
        while (sp > 0) {
            v = st[sp--]
            if (v == to) return 1
            if ((blk[v] in idx) && !vis[idx[blk[v]]]) { vis[idx[blk[v]]] = 1; st[++sp] = idx[blk[v]] }
            m = split(kept[v], p, ",")
            for (k = 1; k <= m; k++) if (p[k] != "" && !vis[p[k]]) { vis[p[k]] = 1; st[++sp] = p[k] }
        }
        return 0
    }
    $1 != "" && !seen[$1]++ {
        n++; key[n] = $1; blk[n] = $3; idx[$1] = n; np[n] = split(tolower($2), parts, ",")
        for (i = 1; i <= np[n]; i++) {
            c = parts[i]; gsub(/^[[:space:]]+|[[:space:]]+$/, "", c)
            if (c != "") has[n, c] = 1; tok[n, i] = c
        }
    }
    END {
        for (x = 1; x <= n; x++) {
            after = ""
            for (j = 1; j < x; j++)
                for (i = 1; i <= np[x]; i++)
                    if (tok[x, i] != "" && ((j, tok[x, i]) in has)) {
                        if (!reach(j, x)) { after = after (after == "" ? "" : ",") key[j]; kept[x] = kept[x] "," j }
                        break
                    }
            print key[x] "\t" after
        }
    }'
}

n1_queue_waves() {
    # Usage: <ticket>\t<after> lines | n1_queue_waves
    # N1-303: one display line, "wave 1: A, C | wave 2: B (after A)". wave = 1 + the highest wave among the
    # listed predecessors that are in the input (others are shown but ignored). A repeated ticket unions its
    # lists (held Blocks edges are appended as extra lines). Input order within a wave.
    awk -F'\t' '
    $1 == "" { next }
    !($1 in idx) { n++; key[n] = $1; idx[$1] = n }
    $2 != "" { aft[$1] = aft[$1] (aft[$1] == "" ? "" : ",") $2 }
    END {
        for (i = 1; i <= n; i++) w[i] = 1
        for (pass = 1; pass <= n; pass++) {   # relax to a fixed point; a cycle stops after n passes
            ch = 0
            for (i = 1; i <= n; i++) {
                m = split(aft[key[i]], p, ",")
                for (k = 1; k <= m; k++)
                    if ((p[k] in idx) && w[idx[p[k]]] + 1 > w[i]) { w[i] = w[idx[p[k]]] + 1; ch = 1 }
            }
            if (!ch) break
        }
        if (ch) { print "cycle in schedule (dependencies loop; re-plan)"; exit }
        top = 0; for (i = 1; i <= n; i++) if (w[i] > top) top = w[i]
        out = ""
        for (v = 1; v <= top; v++) {
            s = ""
            for (i = 1; i <= n; i++) if (w[i] == v) {
                s = s (s == "" ? "" : ", ") key[i]
                if (aft[key[i]] != "") { a = aft[key[i]]; gsub(/,/, ", ", a); s = s " (after " a ")" }
            }
            if (s != "") out = out (out == "" ? "" : " | ") "wave " v ": " s
        }
        print out
    }'
}

n1_queue_schedule_rows() {
    # Usage: n1_queue_schedule_rows <queue.md>
    # N1-303: prints "<ticket>\t<after>" per ## Schedule row. Fails closed (prints nothing, i.e. no predecessors:
    # the pre-N1-303 behaviour) unless the file has exactly one "## Schedule" heading. Only ticket keys
    # (^[A-Z][A-Z0-9_]*-[0-9]+$) pass; any other After entry is dropped.
    [ -f "$1" ] || return 0
    [ "$(grep -c '^## Schedule$' "$1" || true)" = 1 ] || return 0
    awk -F'|' '
        function key(s) { return s ~ /^[A-Z][A-Z0-9_]*-[0-9]+$/ }
        /^## Schedule$/ { f = 1; next }
        /^## / { f = 0 }
        f && NF >= 4 {
            for (i = 1; i <= NF; i++) gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i)
            if (!key($2)) next
            m = split($3, p, ","); a = ""
            for (k = 1; k <= m; k++) {
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", p[k])
                if (key(p[k])) a = a (a == "" ? "" : ",") p[k]
            }
            print $2 "\t" a
        }' "$1"
}

n1_queue_schedule_write() {
    # Usage: n1_queue_schedule_write <queue.md>
    # N1-303: (re)writes the whole ## Schedule section ("| Ticket | After |") from the pending/held Plan rows in
    # physical order and their ## Decisions Touches, via n1_queue_overlap_preds. Idempotent. A plan without the
    # section (made before N1-303, being re-planned) gets it inserted before ## Runs, which stays last.
    # Fails closed (returns 1, file untouched) on more than one "## Schedule" heading or no "## Runs" line.
    local file="$1" n rows tmp num
    [ -f "$file" ] || return 1
    n=$(grep -c '^## Schedule$' "$file" || true)
    { [ "$n" -le 1 ] && grep -q '^## Runs$' "$file"; } || return 1
    rows=$(while IFS=$'\t' read -r num t _; do
            printf '%s\t%s\t%s\n' "$t" "$(n1_queue_decisions_row "$file" "$t" | cut -f1)" "$(n1_queue_blocker_of "$file" "$num")"
        done < <(n1_queue_pending_rows "$file" 'pending|held') | n1_queue_overlap_preds \
        | while IFS=$'\t' read -r t a; do
            printf '| %s | %s |\n' "$(_n1_queue_sanitize_cell "$t")" "$(_n1_queue_sanitize_cell "$a")"
        done)
    tmp=$(mktemp "${file}.XXXXXX")
    has="$n" rows="$rows" awk '
        function emit() {
            print "## Schedule"; print "| Ticket | After |"; print "|--------|-------|"
            if (ENVIRON["rows"] != "") print ENVIRON["rows"]
            print ""
        }
        ENVIRON["has"] == 0 && /^## Runs$/ { emit() }
        /^## Schedule$/ { emit(); skip = 1; next }
        skip && /^## / { skip = 0 }
        skip { next }
        { print }' "$file" > "$tmp" && mv "$tmp" "$file" || { rm -f "$tmp"; false; }
}

n1_queue_plan_waves() {
    # Usage: n1_queue_plan_waves <queue.md>
    # N1-303: the saved plan's wave line, built like the preview's: the ## Schedule edges plus each held row's
    # Blocks blocker (display-only; the held sweep gates those at run time, they are never stored).
    local q="$1" num t
    { n1_queue_schedule_rows "$q"
      while IFS=$'\t' read -r num t _; do
          printf '%s\t%s\n' "$t" "$(n1_queue_blocker_of "$q" "$num")"
      done < <(n1_queue_pending_rows "$q" held)
    } | n1_queue_waves
}

n1_queue_release_rows() {
    # Usage: n1_queue_release_rows <queue.md>
    # Prints unique "<ticket>\t<n1-home>" for tag-mode Plan rows with a handoff outcome
    # (pr, no-pr, escalated, failed, stopped) whose overview.md lacks queue_tag_removed: true.
    local q="$1" t h
    [ "$(n1_read_frontmatter "$q" mode)" = tag ] || return 0
    n1_queue_pending_rows "$q" 'pr|no-pr|escalated|failed|stopped' | cut -f2,4 | sort -u |
        while IFS=$'\t' read -r t h; do
            [ "$(n1_read_frontmatter "$h/memory/$t/overview.md" queue_tag_removed)" = true ] ||
                printf '%s\t%s\n' "$t" "$h"
        done
}

n1_queue_release_cmd() {
    # Usage: n1_queue_release_cmd <queue_id> <repo> <log-path>
    # Automatic tag-release backstop (NP-199 CCR fix): report.md's release wiring
    # only runs on --status/--watch, which nothing guarantees a human will trigger
    # after a queue run. The runner (scripts/n1-queue-run.sh) calls this to fire a
    # fresh headless "/n1:n1-queue --status <queue_id>" re-invocation, so the report
    # step's release-tag section runs unattended too.
    # Test hook: when N1_QUEUE_RELEASE_STUB is set, the command is
    # "$N1_QUEUE_RELEASE_STUB" <queue_id>.
    local id="$1" repo="$2" log="$3"
    if [ -n "${N1_QUEUE_RELEASE_STUB:-}" ]; then
        printf '"%s" "%s"' "$N1_QUEUE_RELEASE_STUB" "$id"
        return
    fi
    n1_headless_cmd n1-queue "--status $id" sonnet "$log" "$repo"
}

n1_queue_decision_counts() {
    # Usage: n1_queue_decision_counts <queue.md>
    # Prints: plan_decisions<TAB>autonomous_decisions<TAB>escalations
    # plan_decisions  = Decision Ledger rows matching "^| preview | edit |"
    # autonomous_decisions = sum of "^| [^|]* | headless |" lines in each non-pending/skip/done-before-run ticket's overview.md
    # escalations     = Plan rows with Status "escalated"
    local file="$1"
    local plan_decisions; plan_decisions=$(grep -c '^| preview | edit |' "$file" 2>/dev/null || true)
    local auto_decisions=0 escalations=0
    while IFS=$'\t' read -r ticket n1home status; do
        case "$status" in pending|skip|done-before-run) continue ;; esac
        [ "$status" = "escalated" ] && escalations=$((escalations+1))
        local overview="$n1home/memory/$ticket/overview.md"
        if [ -f "$overview" ]; then
            local cnt; cnt=$(grep -c '^| [^|]* | headless |' "$overview" 2>/dev/null || true)
            auto_decisions=$((auto_decisions+cnt))
        fi
    done < <(awk -F'|' '{for(i=1;i<=NF;i++) gsub(/^[[:space:]]+|[[:space:]]+$/,"",$i); if($2~/^[0-9]+$/ && NF>=9) printf "%s\t%s\t%s\n",$3,$6,$8}' "$file")
    printf '%s\t%s\t%s\n' "$plan_decisions" "$auto_decisions" "$escalations"
}

n1_queue_parse_launch() {
    # Usage: n1_queue_parse_launch <launch-output>
    # Prints the session id from "backgrounded · <id> · <name>" (exit 0). Otherwise prints a
    # failure reason (exit 1): bypass-permissions-disclaimer when the output asks for the
    # one-time interactive consent, bg-launch-failed for anything else.
    local id
    id=$(printf '%s\n' "$1" | sed 's/\x1b\[[0-9;]*m//g' | sed -n 's/.*backgrounded[^0-9a-f]*\([0-9a-f]\{8\}\).*/\1/p' | head -1)
    if [ -n "$id" ]; then printf '%s' "$id"; return 0; fi
    # ponytail: consent detection is a keyword match; tighten once a real refusal message is captured.
    if printf '%s' "$1" | grep -qiE 'dangerously-skip-permissions|disclaimer'; then
        printf 'bypass-permissions-disclaimer'
    else
        printf 'bg-launch-failed'
    fi
    return 1
}

n1_queue_bg_state() {
    # Usage: n1_queue_bg_state <agents-json> <session-id>
    # Prints working | blocked | done | missing | failed for the background session launched
    # with that id (the short 8-hex id from launch, matched against .id or a .sessionId prefix;
    # restricted to objects that carry .state, since interactive sessions have neither). Names
    # are reused across runs (queue.md rows restart numbering each run), so matching by id —
    # not name — is required to avoid picking up a stale session from an earlier run. missing
    # (not listed yet, e.g. supervisor lag right after launch) is reported as-is; callers treat
    # it as working until a grace count of consecutive misses runs out. An empty/malformed
    # session id (never a valid 8-hex launch id) never reaches the jq lookup — it would match
    # any session via startswith("") — and fails immediately. failed, stopped and any other
    # state map to failed.
    local sid="$2" st
    case "$sid" in
        [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) : ;;
        *) printf 'failed'; return ;;
    esac
    st=$(printf '%s' "$1" | jq -r --arg sid "$sid" \
        '[.. | objects | select(has("state")) | select(.id == $sid or ((.sessionId // "") | startswith($sid)))][0].state // "missing"' 2>/dev/null)
    case "$st" in
        working|blocked|done|missing) printf '%s' "$st" ;;
        *) printf 'failed' ;;
    esac
}

n1_queue_session_id() {
    # Usage: n1_queue_session_id <queue.md> <ticket> — Session cell of the ticket's last Runs row.
    awk -F'|' -v tk="$2" '
        /^## Runs/ { f = 1; next }
        f {
            t = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", t)
            if (t == tk) { s = $7; gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); id = s }
        }
        END { print id }' "$1"
}

n1_queue_live_by_name() {
    # Usage: n1_queue_live_by_name <agents-json> <name> — N1-82: 8-hex id of a working/blocked
    # background session with exactly that name, else nothing. Names repeat across runs, so the
    # runner trusts a match only when its per-row launch lock holds the current run id.
    printf '%s' "$1" | jq -r --arg n "$2" '
        [.. | objects | select(has("state") and .name == $n and (.state == "working" or .state == "blocked"))][0] // empty
        | ((.id // ((.sessionId // "")[:8])) | tostring) | select(test("^[0-9a-f]{8}$"))' 2>/dev/null
    return 0
}

n1_queue_answer() {
    # Usage: n1_queue_answer <n1-home> <ticket>
    # N1-55: relays a main-thread answer to a queue child blocked on a question it mirrored to
    # <queue-dir>/.question-<ticket>.json: stop its session, then bg-resume it with
    # "[n1-queue answer] <answer>". The answer is read from <n1-home>/queue/.answer-<ticket>.txt (never
    # shell-interpolated; path derived only after the ticket id is validated, SEC-4) and
    # capped at 4000 chars. Resume requires the FULL sessionId and passes no other flags (spike
    # evidence, N1-55: --resume with --permission-mode/--settings/--model forks a new session id
    # instead of continuing the same one; a flag-less full-id resume restores the child's saved
    # launch options automatically). <queue-dir>/.relay-<ticket> tells the runner the stopped gap
    # is a relay (n1_queue_relay_active); it expires on its own, since the agents list can lag the
    # resume. A retry after a failed resume skips the stop (session already stopped).
    # The answer file is read then deleted first, on every path (never reused for another call);
    # on success the question file is removed.
    local home="$1" t="$2" af qf dir row sid agents st full ans run i
    case "$t" in ''|*[!A-Za-z0-9_-]*) echo "n1-queue: invalid ticket id" >&2; return 1 ;; esac
    af="$home/queue/.answer-$t.txt"
    ans=$(cat "$af" 2>/dev/null); rm -f "$af"
    qf=$(ls -t "$home"/queue/*/.question-"$t".json "$home"/queue/*/.ask-"$t" 2>/dev/null | head -1)
    [ -n "$qf" ] || { echo "n1-queue: no pending question for $t" >&2; return 1; }
    dir="${qf%/*}"
    # N1-225: an Orca child waits on an orchestration ask, not a bg session.
    if [ -f "$dir/.ask-$t" ]; then
        [ -n "$ans" ] || { echo "n1-queue: empty answer" >&2; return 1; }
        [ "${#ans}" -le 4000 ] || ans="${ans:0:4000}... [truncated]"
        n1_orca_reply "$dir" "$t" "$ans"
        return
    fi
    row=$(n1_queue_pending_rows "$dir/queue.md" 'awaiting-human' | awk -F'\t' -v t="$t" '$2 == t')
    sid=$(n1_queue_session_id "$dir/queue.md" "$t")
    case "$sid" in orca:*) echo "n1-queue: $t has no pending Orca question" >&2; return 1 ;; esac
    { [ -n "$row" ] && [ -n "$sid" ]; } || { echo "n1-queue: $t is not waiting in a queue session" >&2; return 1; }
    agents=$(bash -c "$(n1_bg_cmd agents)" 2>/dev/null)
    st=$(n1_queue_bg_state "$agents" "$sid")
    case "$st" in blocked|failed) ;; *) echo "n1-queue: session $sid is $st, not waiting for an answer" >&2; return 1 ;; esac
    full=$(printf '%s' "$agents" | jq -r --arg sid "$sid" \
        '[.. | objects | select(has("state")) | select(.id == $sid or ((.sessionId // "") | startswith($sid)))][0].sessionId // empty' 2>/dev/null)
    [ -n "$full" ] || { echo "n1-queue: could not resolve the full session id for $sid; retry, or: $(n1_bg_cmd attach "$sid")" >&2; return 1; }
    [ -n "$ans" ] || { echo "n1-queue: empty answer" >&2; return 1; }
    [ "${#ans}" -le 4000 ] || ans="${ans:0:4000}... [truncated]"
    : > "$dir/.relay-$t"; rm -f "$dir/.esc-reason-$t"  # N1-241: a re-asked escalation fires again
    if [ "$st" = blocked ]; then
        if ! bash -c "$(n1_bg_cmd stop "$sid")"; then
            rm -f "$dir/.relay-$t"; echo "n1-queue: could not stop session $sid" >&2; return 1
        fi
        for i in 1 2 3 4 5; do  # bounded wait for the stop to land; resume is attempted regardless
            case "$(n1_queue_bg_state "$(bash -c "$(n1_bg_cmd agents)" 2>/dev/null)" "$sid")" in
                working|blocked) sleep 2 ;; *) break ;; esac
        done
    fi
    if ! bash -c "$(n1_bg_cmd resume "$full" "[n1-queue answer] $ans")"; then
        # The session is stopped by now (this call or an earlier one): attach no longer reaches it.
        echo "n1-queue: resume failed for $t; retry --answer within 2 minutes, or: $(n1_bg_cmd reopen "$full")" >&2
        return 1
    fi
    rm -f "$qf"
    run=$(n1_read_frontmatter "$dir/queue.md" run_id)
    n1_queue_event "$dir/events.jsonl" "$(n1_read_frontmatter "$dir/queue.md" queue_id)" "$run" answer_delivered \
        ticket="$t" session="$sid" reason="${ans:0:120}"
    echo "n1-queue: answer delivered to $t (session $sid), resuming."
}

n1_queue_relay_active() {
    # Usage: n1_queue_relay_active <queue-dir> <ticket> — exit 0 while n1_queue_answer's relay
    # marker is under 2 minutes old (N1-55); older markers are ignored.
    [ -n "$(find "$1/.relay-$2" -mmin -2 2>/dev/null)" ]
}

n1_queue_retrying() {
    # Usage: n1_queue_retrying <queue-dir> — N1-344: exit 0 while n1_queue_retry's claim <queue-dir>/.retrying is under
    # 10 minutes old. Older claims belong to a killed retry and are ignored (and taken over by the next retry).
    [ -n "$(find "$1/.retrying" -maxdepth 0 -type d -mmin -10 2>/dev/null)" ]
}

n1_queue_runner_alive() {
    # Usage: n1_queue_runner_alive <pid> [<queue.md>] — N1-183: exit 0 when <pid> is a live queue
    # runner. kill -0 alone trusts a recycled pid; where /proc exists the NUL-split cmdline must carry
    # an argument ending in scripts/n1-queue-run.sh and, when <queue.md> is given, that exact path as
    # the next argument (a runner of another queue, or `less n1-queue-run.sh`, is not this runner).
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$1" 2>/dev/null || return 1
    [ -r "/proc/$1/cmdline" ] || return 0
    local arg hit=""
    while IFS= read -r -d '' arg; do
        if [ -n "$hit" ]; then { [ -z "${2:-}" ] || [ "$arg" = "$2" ]; } && return 0; return 1; fi
        case "$arg" in */scripts/n1-queue-run.sh|scripts/n1-queue-run.sh) hit=1 ;; esac
    done < "/proc/$1/cmdline" 2>/dev/null
    return 1
}

n1_queue_launch_pid() {
    # Usage: n1_queue_launch_pid <queue.md> [tries=10] — N1-478: print the pid the runner wrote to <queue.md> frontmatter
    # (its own $$, written before `step: run`) once n1_queue_runner_alive confirms it. Polls once a second, <tries> times.
    # $! after `setsid ... &` is the exited setsid parent when setsid forks (the job leads its process group under job
    # control), so the launcher must not report it. Prints nothing and returns 1 on timeout.
    local q="$1" n="${2:-10}" i pid
    case "$n" in ''|*[!0-9]*) n=10 ;; esac
    for ((i = 0; i < n; i++)); do
        pid=$(n1_read_frontmatter "$q" pid 2>/dev/null)
        n1_queue_runner_alive "$pid" "$q" && { printf '%s\n' "$pid"; return 0; }
        sleep 1
    done
    return 1
}

n1_queue_recent_activity() {
    # Usage: n1_queue_recent_activity <n1-home> <ticket> <window-secs> [nosub] — N1-478: exit 0 when the ticket's worker shows work
    # inside the window without a beacon: the latest commit in the overview's workspace_path, any file under
    # memory/<ticket>/ modified, or a subagent with a start row and no stop row in the newest telemetry agents file.
    # nosub (N1-676 D1): skip the open-subagent check; only a commit or a ticket-memory write counts.
    # Called only after the beacon age already passed queue.stallMinutes. Any read failure counts as no signal, so the
    # stall flag then fires as before.
    local h="$1" t="$2" win="$3" ws ct ag
    case "$t" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
    case "$win" in ''|*[!0-9]*) return 1 ;; esac
    ws=$(n1_read_frontmatter "$h/memory/$t/overview.md" workspace_path 2>/dev/null)
    if [ -n "$ws" ] && [ -d "$ws" ]; then
        ct=$(git -C "$ws" log -1 --format=%ct 2>/dev/null)
        [[ "$ct" =~ ^[0-9]+$ ]] && [ $(( $(date +%s) - ct )) -le "$win" ] && return 0
    fi
    if [ "${4:-}" = nosub ]; then
        # Second-precise: -mmin rounds the window up to whole minutes, which would eat into the caller's grace.
        local f m now; now=$(date +%s)
        while IFS= read -r f; do
            m=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null)
            [[ "$m" =~ ^[0-9]+$ ]] && [ $(( now - m )) -le "$win" ] && return 0
        done < <(find "$h/memory/$t" -type f -mmin "-$(( (win + 59) / 60 ))" -print 2>/dev/null)
        return 1
    fi
    [ -n "$(find "$h/memory/$t" -type f -mmin "-$(( (win + 59) / 60 ))" -print 2>/dev/null | head -n1)" ] && return 0
    ag=$(ls -t "$h/memory/$t/telemetry/raw/agents/"*.jsonl 2>/dev/null | head -n1)
    # An orphaned start (process died before its stop row) counts only while the agents file itself is under an hour old.
    [ -n "$ag" ] && [ -n "$(find "$ag" -mmin -60 2>/dev/null)" ] && jq -s -e 'group_by(.agent_id) | any(.[]; any(.event == "start") and all(.event != "stop"))' "$ag" >/dev/null 2>&1
}

n1_queue_interrupted() {
    # Usage: n1_queue_interrupted <queue.md> — N1-183: exit 0 when the run says step: run but its
    # runner is gone (killed with the launching session, crashed, or host restart).
    [ -f "$1" ] && [ "$(n1_read_frontmatter "$1" step)" = run ] || return 1
    ! n1_queue_runner_alive "$(n1_read_frontmatter "$1" pid)" "$1"
}

n1_queue_note_interrupt() {
    # Usage: n1_queue_note_interrupt <queue.md> <why> — N1-333: the runner's exit trace. Only while step is run (halt_now
    # and the normal end write halted/done first, so they stay silent): prints one runner.log line and appends one
    # queue_interrupted event. Never changes step or pid, so n1_queue_interrupted still finds the dead runner and --run resumes.
    local q="$1" pid qid run
    [ -f "$q" ] && [ "$(n1_read_frontmatter "$q" step)" = run ] || return 0
    pid=$(n1_read_frontmatter "$q" pid); qid=$(n1_read_frontmatter "$q" queue_id); run=$(n1_read_frontmatter "$q" run_id)
    printf 'runner interrupted: %s (pid %s, step run kept; resume: /n1:n1-queue --run %s)\n' "$2" "${pid:-?}" "${qid:-queue}"
    n1_queue_event "$(dirname "$q")/events.jsonl" "${qid:-queue}" "$run" queue_interrupted reason="runner $2 pid ${pid:-?}"
    return 0
}

n1_queue_retry() {
    # Usage: n1_queue_retry <queue.md> <ticket> — N1-271 (n1-queue --retry): reset the ticket's last Plan row from
    # failed/escalated/stopped (N1-847) to pending (Reason cleared) in a planned, halted, done or interrupted queue; drop the previous
    # attempt's markers and Orca identity (the next launch writes a fresh one); set a halted/done queue to step: run so
    # `--run <id>` resumes it through the interrupted-run path under the same run_id. Never starts the runner.
    # Refuses (stderr, exit 1, nothing changed): invalid ticket id, no queue, closing queue, another retry in progress,
    # live runner, another step, no row, or a row in another status.
    # N1-344 (SEC-5): the liveness checks and all writes run under the claim <queue dir>/.retrying (atomic mkdir). The
    # runner checks the claim right after taking $q.lock (scripts/n1-queue-run.sh), so either it sees the claim and exits,
    # or the re-check before the first write sees its lock/pid and refuses (same Dekker shape as SEC-2 .closing).
    # ponytail: a claim older than 10 minutes counts as stale; a retry stuck that long in the Orca guard can lose it, and
    # the pre-write claim check then refuses only while the claim dir still exists.
    local q="$1" t="$2" dir rc
    [[ "$t" =~ ^[A-Za-z][A-Za-z0-9_]*-[0-9]+$ ]] || { echo "n1-queue: invalid ticket id: $t" >&2; return 1; }
    [ -n "$q" ] && [ -f "$q" ] || { echo "No queue runs found." >&2; return 1; }
    dir=$(dirname -- "$q")
    # Loaded before the claim so nothing sourced later can interfere with it.
    declare -F n1_orca_sentinel_rm >/dev/null || source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/orca-queue.sh" || return 1
    [ ! -d "$dir/.closing" ] || { echo "n1-queue: queue $(n1_read_frontmatter "$q" queue_id) is closing" >&2; return 1; }
    # Stale recovery and the claim mkdir run under one flock, so two retries cannot interleave a stale removal with a
    # fresh claim. ponytail: without flock the removal is a plain rmdir and can race (rare; the claim goes stale in 10 minutes).
    if ! _n1_queue_retry_claim "$dir"; then
        if [ -d "$dir/.retrying" ]; then echo "n1-queue: another retry is in progress for $(n1_read_frontmatter "$q" queue_id)" >&2
        else echo "n1-queue: could not mark $dir retrying" >&2; fi
        return 1
    fi
    rc=0; _n1_queue_retry_claimed "$q" "$t" "$dir" || rc=$?
    # A claim that stays blocks --run for up to 10 minutes: report it (a gone claim is fine) and fail a successful retry.
    if ! rmdir -- "$dir/.retrying" 2>/dev/null && [ -d "$dir/.retrying" ]; then
        echo "n1-queue: could not release $dir/.retrying; --run is blocked until it goes stale (10 minutes) or is removed" >&2
        [ "$rc" -ne 0 ] || rc=1
    fi
    return "$rc"
}

_n1_queue_retry_claim_body() {
    { [ ! -d "$1/.retrying" ] || n1_queue_retrying "$1" || rmdir -- "$1/.retrying" 2>/dev/null; } && mkdir -- "$1/.retrying" 2>/dev/null
}

_n1_queue_retry_claim() {
    # Usage: _n1_queue_retry_claim <queue-dir> — drop a stale .retrying and mkdir a fresh one, atomically w.r.t. other retries.
    if command -v flock >/dev/null 2>&1; then ( flock 9; _n1_queue_retry_claim_body "$1" ) 9>"$1/.retrying.lock"; else _n1_queue_retry_claim_body "$1"; fi
}

_n1_queue_retry_live() {
    # Usage: _n1_queue_retry_live <queue.md> — exit 0 when a runner of this queue is live by frontmatter pid or $q.lock.
    n1_queue_runner_alive "$(n1_read_frontmatter "$1" pid)" "$1" || n1_queue_runner_alive "$(cat "$1.lock" 2>/dev/null)" "$1"
}

_n1_queue_retry_claimed() {
    # Usage: _n1_queue_retry_claimed <queue.md> <ticket> <queue-dir> — n1_queue_retry's body; caller holds .retrying.
    local q="$1" t="$2" dir="$3" step row num st n1h task
    if _n1_queue_retry_live "$q"; then
        echo "n1-queue: queue $(n1_read_frontmatter "$q" queue_id) is running; retry once it ends" >&2; return 1
    fi
    step=$(n1_read_frontmatter "$q" step)
    case "$step" in planned|halted|done|run) ;; *) echo "n1-queue: queue step '${step:-none}' cannot be retried" >&2; return 1 ;; esac
    row=$(n1_queue_pending_rows "$q" '.*' | awk -F'\t' -v t="$t" '$2 == t { r = $0 } END { print r }')
    [ -n "$row" ] || { echo "n1-queue: no row for $t" >&2; return 1; }
    IFS=$'\t' read -r num _ _ n1h _ st <<< "$row"
    # N1-847: stopped (n1_orca_stop_worker, after the worker terminal is closed or proven gone) retries like failed.
    case "$st" in failed|escalated|stopped) ;; *) echo "n1-queue: $t is ${st:-empty}, not failed, escalated or stopped" >&2; return 1 ;; esac
    # SEC-1: the identity file, not the Runs row, says whether a worker may be live (launch keeps it on a worker-start
    # timeout, with an empty Runs Session). Retry drops that identity and its session pins, so refuse unless a readable
    # worker list shows no worker for its task still running (none listed = never started, as the runner decides).
    # An unreadable list, or an identity without task or run, refuses too (fail closed).
    task=$(n1_orca_identity_guard "$n1h" "$t" "$(n1_read_frontmatter "$q" orca_run_id)") || {
        echo "n1-queue: $t's previous worker may still be running; stop it first (/n1:n1-queue --stop)" >&2; return 1
    }
    # N1-344: the guard calls the worker list (slow, external). Re-check here, with no external call before the first write:
    # a runner that took its lock meanwhile is refused; one that takes it after this exits on the claim.
    if _n1_queue_retry_live "$q"; then
        echo "n1-queue: queue $(n1_read_frontmatter "$q" queue_id) started running; nothing changed" >&2; return 1
    fi
    [ -d "$dir/.retrying" ] || { echo "n1-queue: retry claim on $dir was lost (stale); nothing changed" >&2; return 1; }
    # Flip the step first so a failed write changes nothing; restore it if the row reset then fails.
    case "$step" in halted|done) n1_write_frontmatter "$q" step run || { echo "n1-queue: could not set step run on $q" >&2; return 1; } ;; esac
    n1_queue_row_status "$q" "$num" pending "" clear || { n1_write_frontmatter "$q" step "$step" || true; return 1; }
    rm -f "$dir/.launch-$num" "$dir/.esc-reason-$t" "$dir/.owed-reason-$t" "$dir/.ask-$t" "$dir/.escalated-$t" "$dir/.question-$t.json" \
        || { echo "n1-queue: could not clear retry markers in $dir" >&2; return 1; }
    [ -z "$n1h" ] || n1_orca_sentinel_rm "$n1h" "$t" "$task" || { echo "n1-queue: could not remove $t's Orca identity" >&2; return 1; }
    echo "Retry queued: /n1:n1-queue --run $(n1_read_frontmatter "$q" queue_id)"
}

n1_queue_add_gate() {
    # Usage: n1_queue_add_gate <queue.md> — N1-617 (n1-queue --add): exit 0 when tickets may be staged for this queue:
    # a list or tag queue at step run with a live runner, not closing, stopping or draining after a halt. Otherwise one
    # refusal line on stderr, exit 1. "Stopped" queues are step halted (--stop ends there).
    local q="$1" dir id step last
    [ -n "$q" ] && [ -f "$q" ] || { echo "n1-queue: no such queue" >&2; return 1; }
    dir=$(dirname -- "$q"); id=$(n1_read_frontmatter "$q" queue_id); id="${id:-$(basename -- "$dir")}"
    [ "$(n1_read_frontmatter "$q" mode)" = story ] && { echo "n1-queue: queue $id is a story queue; --add takes list or tag queues only" >&2; return 1; }
    step=$(n1_read_frontmatter "$q" step)
    case "$step" in
        run) ;;
        planned) echo "n1-queue: queue $id is planned, not running; start it with /n1:n1-queue --run $id" >&2; return 1 ;;
        done|halted) echo "n1-queue: queue $id is $step; start a new queue" >&2; return 1 ;;
        *) echo "n1-queue: queue $id step '${step:-none}' cannot take --add" >&2; return 1 ;;
    esac
    n1_queue_runner_alive "$(n1_read_frontmatter "$q" pid)" "$q" \
        || { echo "n1-queue: queue $id is interrupted (runner gone); resume with /n1:n1-queue --run $id" >&2; return 1; }
    [ -e "$dir/.closing" ] && { echo "n1-queue: queue $id is closing" >&2; return 1; }
    [ -e "$dir/.stop" ] && { echo "n1-queue: queue $id is stopping" >&2; return 1; }
    last=$(jq -rs '[.[] | select(.event == "queue_started" or .event == "halt_draining")] | last | .event // ""' "$dir/events.jsonl" 2>/dev/null)
    [ "$last" = halt_draining ] && { echo "n1-queue: queue $id is draining after a halt" >&2; return 1; }
    return 0
}

n1_queue_active_ids() {
    # Usage: n1_queue_active_ids <n1-home> — N1-617: one queue id per line for queues at step run whose runner is alive.
    local f
    for f in "$1"/queue/*/queue.md; do
        [ -f "$f" ] && [ "$(n1_read_frontmatter "$f" step)" = run ] || continue
        n1_queue_runner_alive "$(n1_read_frontmatter "$f" pid)" "$f" && basename -- "$(dirname -- "$f")"
    done
    return 0
}

_n1_queue_add_check() {
    # Usage: _n1_queue_add_check <queue.md> <KEY> <reason> <repo> <n1home> <model> [staged_ok] — N1-617: shared by the skill-side
    # stage and the runner-side apply. Prints a refusal token and returns 1, or returns 0. Duplicate = a Plan row
    # (any status) or an ## Excluded row for KEY. A Reason "blocked_on <ID>" needs <ID> to have a Plan row that is not
    # failed/escalated/skip (n1_queue_held_sweep never releases those). Repo and N1 Home must equal an existing row's
    # pair (story branches and release_backstop assume the start-time repos). N1-644: staged_ok=1 (stage only) also
    # accepts a blocker with no Plan row but a staged .add/<ID>.row (another ticket of the same --add call); apply
    # defers such a dependent until the blocker is applied or rejected.
    local q="$1" k="$2" b st
    if awk -F'|' -v k="$k" '/^## /{ s = $0 }
        /^\|/ && s == "## Plan" { c = $3; n = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", c); gsub(/^[[:space:]]+|[[:space:]]+$/, "", n); if (n ~ /^[0-9]+$/ && c == k) f = 1 }
        /^\|/ && s == "## Excluded" { for (i = 2; i < NF; i++) { c = $i; gsub(/^[[:space:]]+|[[:space:]]+$/, "", c); if (c == k) f = 1 } }
        END { exit !f }' "$q"; then echo duplicate; return 1; fi
    b=$(printf '%s' "$3" | sed -n 's/^blocked_on \([A-Za-z0-9_-]*\).*/\1/p')
    if [ -n "$b" ]; then
        st=$(n1_queue_ticket_status "$q" "$b")
        if [ -z "$st" ]; then
            if ! { [ "${7:-}" = 1 ] && [ "$b" != "$k" ] && [ -e "$(dirname -- "$q")/.add/$b.row" ]; }; then
                # The runner may have applied the blocker (Plan row written, then .row removed) since the first read.
                st=$(n1_queue_ticket_status "$q" "$b")
                [ -n "$st" ] || { echo "blocker-not-in-queue $b"; return 1; }
            fi
        fi
        case "$st" in failed|escalated|skip) echo "blocker-closed $b"; return 1 ;; esac
    fi
    R="$4" H="$5" awk -F'\t' '$3 == ENVIRON["R"] && $4 == ENVIRON["H"] { f = 1 } END { exit !f }' \
        < <(n1_queue_pending_rows "$q" '.*') || { echo repo-not-in-queue; return 1; }
    [[ "$6" =~ ^[A-Za-z0-9._-]+$ ]] || { echo invalid-model; return 1; }
    return 0
}

n1_queue_add_stage() {
    # Usage: n1_queue_add_stage <queue.md> <KEY> <cells-file> — N1-617 (skill side of --add): validate one ticket and
    # stage it at <queue-dir>/.add/<KEY>.row for the runner (n1_queue_apply_adds). <cells-file> holds one line of 10
    # tab fields: Title Repo N1Home Model Reason Touches Order Pre-Decision DescChecksum Notes (free text written by the
    # file-write mechanism, never a shell argument). Every field is sanitized. Title and Desc Checksum come from
    # desc/<KEY>.title|txt when present (as run.md § Write plan). The claim is a hard link: a second stage of the same
    # key fails with EEXIST. Never touches queue.md.
    local q="$1" k="$2" src="$3" dir id line i tmp why
    local -a c=()
    [[ "$k" =~ ^[A-Z][A-Z0-9_]*-[0-9]+$ ]] || { echo "n1-queue: invalid ticket id: $k" >&2; return 1; }
    [ -f "$q" ] && [ -f "$src" ] || { echo "n1-queue: $k: queue or cells file missing" >&2; return 1; }
    dir=$(dirname -- "$q"); id=$(n1_read_frontmatter "$q" queue_id); id="${id:-$(basename -- "$dir")}"
    IFS= read -r line < "$src" || [ -n "$line" ] || { echo "n1-queue: $k: empty cells file" >&2; return 1; }
    for i in 1 2 3 4 5 6 7 8 9 10; do c+=("$(_n1_queue_sanitize_cell "$(printf '%s' "$line" | cut -f"$i")")"); done
    c[5]=""; c[6]=""; c[7]=""; c[8]=""; c[9]=""   # SEC-1: never carry Touches/Order/Pre-Decision/Notes from model text
    [ -f "$dir/desc/$k.title" ] && c[0]=$(_n1_queue_sanitize_cell "$(cat "$dir/desc/$k.title")") \
        && c[8]=$(_n1_queue_sanitize_cell "$(n1_queue_content_hash "$dir/desc/$k.title" "$dir/desc/$k.txt" 2>/dev/null)")
    if ! why=$(_n1_queue_add_check "$q" "$k" "${c[4]}" "${c[1]}" "${c[2]}" "${c[3]}" 1); then
        case "$why" in
            duplicate) echo "n1-queue: $k is already in queue $id" >&2 ;;
            blocker-not-in-queue*) echo "n1-queue: $k is blocked by ${why#* } (not in queue)" >&2 ;;
            blocker-closed*) echo "n1-queue: $k is blocked by ${why#* }, which is failed, escalated or skipped in queue $id" >&2 ;;
            repo-not-in-queue) echo "n1-queue: $k resolves to a repo or N1 Home not in queue $id" >&2 ;;
            *) echo "n1-queue: $k has an invalid model" >&2 ;;
        esac
        return 1
    fi
    mkdir -p "$dir/.add" || return 1
    tmp=$(mktemp "$dir/.add/.tmp.XXXXXX") || return 1
    (IFS=$'\t'; printf '%s\n' "${c[*]}") > "$tmp"
    if ! ln "$tmp" "$dir/.add/$k.row" 2>/dev/null; then
        rm -f "$tmp"; echo "n1-queue: $k is already being added to queue $id" >&2; return 1
    fi
    rm -f "$tmp"
    # The runner sweeps .add/ right after it writes step done or halted. A claim made after the gate but before that
    # write is swept; a claim made after it would be orphaned, so re-read the step once the file exists.
    case "$(n1_read_frontmatter "$q" step)" in done|halted)
        # A claim the runner already consumed was accepted or rejected with an event; only an unconsumed one is refused here.
        [ -e "$dir/.add/$k.row" ] || { echo "Add queued: $k (the runner already picked it up)"; return 0; }
        rm -f "$dir/.add/$k.row"; echo "n1-queue: queue $id is no longer running; $k was not added" >&2; return 1 ;;
    esac
    echo "Add queued: $k (the runner appends it within queue.pollSeconds)"
}

n1_queue_apply_adds() {
    # Usage: n1_queue_apply_adds <queue.md> — N1-617, runner only: the runner is the only writer of queue.md while it
    # runs, so appending here (between ticks) cannot race its own mktemp+mv rewrites. For each <queue-dir>/.add/*.row
    # in name order: re-check (_n1_queue_add_check), append the Plan row at max # + 1 (pending, or held for a
    # "blocked_on <ID>" Reason; n1_queue_held_sweep releases it), insert its ## Decisions row when the section exists,
    # emit ticket_added, remove the file. A refused or malformed file emits ticket_add_rejected and is removed.
    # N1-644: a row whose blocker is only staged (no Plan row yet) is deferred to the next pass; a pass that makes no
    # progress is followed by one last pass without deferral over the rows deferred in that pass only (cycles and orphaned
    # dependents); rows staged later stay for the next call. A failed removal returns 1 (never loops).
    local q="$1" dir ev qid run f k line i num st row drow tmp why final=0 progress deferred only
    local -a c
    dir=$(dirname -- "$q"); ev="$dir/events.jsonl"
    [ -d "$dir/.add" ] || return 0
    qid=$(n1_read_frontmatter "$q" queue_id); run=$(n1_read_frontmatter "$q" run_id)
    while :; do
    progress=0; deferred=""
    for f in "$dir"/.add/*.row; do
        [ -f "$f" ] || continue
        k=$(basename -- "$f" .row); line=""
        [ "$final" = 1 ] && [[ " $only " != *" $k "* ]] && continue   # final pass: only rows deferred in the no-progress pass
        if ! [[ "$k" =~ ^[A-Z][A-Z0-9_]*-[0-9]+$ ]] || { ! IFS= read -r line < "$f" && [ -z "$line" ]; }; then
            rm -f -- "$f" || return 1; n1_queue_event "$ev" "$qid" "$run" ticket_add_rejected ticket="$k" reason=invalid-row; progress=1; continue
        fi
        c=(); for i in 1 2 3 4 5 6 7 8 9 10; do c+=("$(_n1_queue_sanitize_cell "$(printf '%s' "$line" | cut -f"$i")")"); done
        if ! why=$(_n1_queue_add_check "$q" "$k" "${c[4]}" "${c[1]}" "${c[2]}" "${c[3]}"); then
            [ "$final" = 0 ] && [ "${why%% *}" = blocker-not-in-queue ] && [ "${why#* }" != "$k" ] \
                && [ -e "$dir/.add/${why#* }.row" ] && { deferred+=" $k"; continue; }
            rm -f -- "$f" || return 1; n1_queue_event "$ev" "$qid" "$run" ticket_add_rejected ticket="$k" reason="$why"; progress=1; continue
        fi
        num=$(awk -F'|' '{ gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2) } $2 ~ /^[0-9]+$/ { if ($2 + 0 > max) max = $2 + 0 } END { print max + 1 }' "$q")
        st=pending; case "${c[4]}" in "blocked_on "*) st=held ;; esac
        row="| $num | $k | ${c[0]} | ${c[1]} | ${c[2]} | ${c[3]} | $st | ${c[4]} |"
        # One rewrite adds the Plan row and the Decisions row together (one mv), so a failure never leaves one without
        # the other. Only the Desc Checksum cell is filled; Touches/Order/Pre-Decision/Notes stay empty (SEC-1).
        drow=""; [ "$(grep -c '^## Decisions$' "$q")" = 1 ] && drow="| $k |  |  |  | ${c[8]} |  |"
        tmp=$(mktemp "${q}.XXXXXX") || return 1
        ROW="$row" DROW="$drow" awk 'BEGIN { row = ENVIRON["ROW"]; drow = ENVIRON["DROW"] }
            /^## Plan/ { in_plan = 1 }
            /^## Decisions$/ { d = 1; print; next }
            in_plan && /^$/ && !added { print row; added = 1 }
            drow != "" && d && !dadded && (/^$/ || /^## /) { print drow; dadded = 1 }
            { print }
            END { if (in_plan && !added) print row; if (drow != "" && d && !dadded) print drow }' "$q" > "$tmp" && mv "$tmp" "$q" || { rm -f "$tmp"; return 1; }
        rm -f -- "$f" || return 1; progress=1
        n1_queue_event "$ev" "$qid" "$run" ticket_added ticket="$k" reason="#$num $st"
        echo "[$num] $k added ($st)"
    done
    [ "$final" = 1 ] && break
    [ "$progress" = 1 ] || { final=1; only="$deferred"; }
    done
    return 0
}

n1_queue_add_reject_all() {
    # Usage: n1_queue_add_reject_all <queue.md> <reason> — N1-617: the runner ends (step done or halted) with rows
    # still staged: drop each with a ticket_add_rejected event so a late --add is reported, never silently lost.
    local q="$1" dir f k
    dir=$(dirname -- "$q")
    for f in "$dir"/.add/*.row; do
        [ -f "$f" ] || continue
        k=$(basename -- "$f" .row); rm -f "$f"
        n1_queue_event "$dir/events.jsonl" "$(n1_read_frontmatter "$q" queue_id)" "$(n1_read_frontmatter "$q" run_id)" \
            ticket_add_rejected ticket="$k" reason="$2"
    done
    return 0
}

n1_queue_rerun_release() {
    # Usage: n1_queue_rerun_release <queue.md> < done-keys — N1-536 (--run on a done, halted or interrupted queue).
    # stdin: ticket keys whose tracker status is done-class (run.md reads the tracker; this helper never does).
    # Mark pass: each failed/escalated/skip/pending/held Plan row of such a key -> done-before-run, Reason "done in tracker".
    # A failed/escalated row changes only when n1_orca_identity_guard passes (no identity, or a readable worker list with
    # no live worker for its task); otherwise it is left as is and printed "live".
    # Release pass, repeated until a pass changes nothing (each change removes a skip row, so it ends): a skip row whose
    # Reason starts "predecessor <KEY>" or "blocked by <KEY> (" goes back to pending (Reason cleared) when <KEY>'s last
    # row is done-before-run, no-pr, merged (N1-609: a pr row whose Runs Outcome is merged; no code writes Status merged),
    # obsolete (escalated + Reason obsolete), pending or held. Those prefixes are
    # written only by n1_queue_held_sweep, n1_queue_held_expire, n1_queue_eligible_rows and n1_queue_gated_expire;
    # "status changed" and the external-blocker "blocked by <ID>" (no parenthesis, run.md) never match. A row skipped on
    # its first failing predecessor may be re-skipped by n1_queue_eligible_rows on a second one (Orca only).
    # Never rewrites ## Schedule (plan-time edges stay), never changes step or run_id.
    # Prints one TAB line per change: done <#> <KEY> <old-status> | live <#> <KEY> | released <#> <KEY>.
    # rc 1 (stderr): no queue file, a live runner, or a step other than done/halted/interrupted (nothing changed); a failed row write (lines so far printed; re-run is idempotent).
    local q="$1" k num t n1h st rows r p pst orun changed
    local kre='^[A-Za-z][A-Za-z0-9_]*-[0-9]+$'
    local pre='^predecessor ([A-Za-z][A-Za-z0-9_]*-[0-9]+)( |$)' bre='^blocked by ([A-Za-z][A-Za-z0-9_]*-[0-9]+) \('
    local -A isdone=()
    [ -n "$q" ] && [ -f "$q" ] || { echo "No queue runs found." >&2; return 1; }
    if n1_queue_runner_alive "$(n1_read_frontmatter "$q" pid)" "$q"; then
        echo "n1-queue: queue $(n1_read_frontmatter "$q" queue_id) is running; nothing changed" >&2; return 1
    fi
    # N1-546: same routing as run.md § Re-read: step done or halted, or a step-run queue whose runner is gone.
    st=$(n1_read_frontmatter "$q" step)
    case "$st" in done|halted) ;; *) n1_queue_interrupted "$q" || { echo "n1-queue: queue $(n1_read_frontmatter "$q" queue_id) is at step ${st:-none}, not done, halted or interrupted; nothing changed" >&2; return 1; } ;; esac
    while IFS= read -r k; do
        k=${k#"${k%%[![:space:]]*}"}; k=${k%"${k##*[![:space:]]}"}
        [[ "$k" =~ $kre ]] && isdone[$k]=1
    done
    if [ "${#isdone[@]}" -gt 0 ]; then
        declare -F n1_orca_identity_guard >/dev/null || source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/orca-queue.sh" || return 1
        orun=$(n1_read_frontmatter "$q" orca_run_id)
        rows=$(n1_queue_pending_rows "$q" 'failed|escalated|skip|pending|held')
        while IFS=$'\t' read -r num t _ n1h _ st; do
            [ -n "$num" ] && [[ "$t" =~ $kre ]] && [ -n "${isdone[$t]:-}" ] || continue
            case "$st" in
                failed|escalated)
                    n1_orca_identity_guard "$n1h" "$t" "$orun" >/dev/null || { printf 'live\t%s\t%s\n' "$num" "$t"; continue; } ;;
            esac
            n1_queue_row_status "$q" "$num" done-before-run "done in tracker" || return 1
            printf 'done\t%s\t%s\t%s\n' "$num" "$t" "$st"
        done <<< "$rows"
    fi
    changed=1
    while [ "$changed" = 1 ]; do
        changed=0
        rows=$(n1_queue_pending_rows "$q" skip)
        while IFS=$'\t' read -r num t _; do
            [ -n "$num" ] || continue
            r=$(n1_queue_row_reason "$q" "$num")
            if [[ "$r" =~ $pre ]] || [[ "$r" =~ $bre ]]; then p=${BASH_REMATCH[1]}; else continue; fi
            pst=$(n1_queue_ticket_status "$q" "$p")
            [ "$pst" = escalated ] && n1_queue_ticket_obsolete "$q" "$p" && pst=obsolete
            [ "$pst" = pr ] && [ "$(_n1_queue_run_outcome "$q" "$p")" = merged ] && pst=merged   # N1-609: landed = pr + Runs Outcome merged
            case "$pst" in
                done-before-run|no-pr|merged|obsolete|pending|held)
                    n1_queue_row_status "$q" "$num" pending "" clear || return 1
                    printf 'released\t%s\t%s\n' "$num" "$t"; changed=1 ;;
            esac
        done <<< "$rows"
    done
}

n1_queue_close() {
    # Usage: n1_queue_close <queue.md> [abandon] — N1-481 (n1-queue --close). Refuses (rc 1, nothing removed) while the
    # runner is alive, a row is in-progress/awaiting-human/escalated, a pr row's PR is neither MERGED nor CLOSED (an
    # unreadable state counts as open), an integration queue's final PR is not merged, or a pending/held/deferred row is
    # left. N1-532: an integration: queue landed row whose overview still says awaiting: merge is a soft refusal (abandon waives it). A dead step: run queue returns rc 2 (nothing removed) unless `abandon` is given; abandon waives only
    # pending/held/deferred rows. Reconciles first (not on integration queues), so a PR merged by hand counts. Then removes, in order: each merged
    # row's worktree (n1_clean_ticket <T> queue in the row's Repo and N1 Home, queue-event env unset; a skip is
    # reported, never fatal), every row's Orca identity and session pointers, the queue dir. No archive. Prints what it removed.
    local q="$1" mode="${2:-}" dir id num t repo n1h model st url ps fp note integ hard="" soft="" ids="" wts="" line task rstep
    local -A tasks=()
    [ -n "$q" ] && [ -f "$q" ] || { echo "No queue runs found."; return 1; }
    dir=$(dirname -- "$q"); id=${dir##*/}
    { [[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && [ "$id" != sentinels ] && [ "$id" != sessions ] && [ ! -L "$dir" ] && [ "$(basename -- "${dir%/*}")" = queue ]; } \
        || { echo "n1-queue: invalid queue dir: $dir"; return 1; }   # the rm -rf below only ever targets <home>/queue/<id>, never the shared sentinels/sessions dirs (N1-488)
    if n1_queue_runner_alive "$(n1_read_frontmatter "$q" pid)" "$q"; then
        echo "close refused: queue $id is running; nothing removed (let it end, or --stop it first)"; return 1
    fi
    declare -F n1_orca_sentinel_rm >/dev/null || source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/orca-queue.sh" || return 1
    # Integration queues skip the hand-merge reconcile: reconcile counts a story row only when its PR merged into the story branch (N1-609), and close keeps the conservative skip.
    # SEC-3: queue.md is child-writable, so fail closed: any integration marker (frontmatter, a Story Branches / Final PRs
    # section, or a runner-written final_pr_opened event) makes this an integration queue.
    integ=0
    if [ "$(n1_read_frontmatter "$q" mode)" = story ] || [ "$(n1_read_frontmatter "$q" integration)" = queue ] \
        || [ -n "$(n1_read_frontmatter "$q" story_id)" ] || grep -qE '^## (Story Branches|Final PRs)$' "$q" \
        || grep -qF '"final_pr_opened"' "$dir/events.jsonl" 2>/dev/null; then integ=1; fi
    [ "$integ" = 1 ] || n1_queue_reconcile "$q"
    rstep=$(n1_read_frontmatter "$q" step)
    while IFS=$'\t' read -r -u 3 num t repo n1h model st; do
        # SEC-1: the identity file says whether a worker may be live (as in n1_queue_retry); removing it drops the child's
        # queue restrictions, so refuse while a listed worker of its task is not exited/done or the list is unreadable.
        if [ -n "$n1h" ] && [[ "$t" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
            if task=$(n1_orca_identity_guard "$n1h" "$t" "$(n1_read_frontmatter "$q" orca_run_id)"); then tasks[$t]="$task"
            else hard+="$t: worker may still be running (stop it first)"$'\n'; fi
        fi
        case "$st" in
            # CR-1: a dead step: run runner never rewrites its in-progress row; that is the abandonable case (rc 2 below)
            in-progress) if [ "$rstep" = run ]; then soft+="$t: $st"$'\n'; else hard+="$t: $st"$'\n'; fi ;;
            awaiting-human|escalated) hard+="$t: $st"$'\n' ;;
            pending|held|deferred) soft+="$t: $st"$'\n' ;;
            pr) if [ "$(_n1_queue_run_outcome "$q" "$t")" = merged ]; then
                    # N1-532: a landed integration: queue child closes at /n1:n1-finish <final PR>, which reads this queue.md
                    [ "$(n1_read_frontmatter "$q" integration)" = queue ] && [ -n "$n1h" ] && [[ "$t" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
                        && grep -q '^awaiting: merge$' "$n1h/memory/$t/overview.md" 2>/dev/null \
                        && soft+="$t: landed, not finished (run /n1:n1-finish <final PR> first)"$'\n'
                    continue
                fi
                url=$(n1_queue_attested_pr "$q" "$t" "$n1h"); ps=$(n1_queue_pr_state "$url")
                case "$ps" in MERGED|CLOSED) ;; *) hard+="$t: PR ${ps:-unreadable} ${url:-(no PR)}"$'\n' ;; esac ;;
            # queue.md is child-writable: only known terminal statuses settle a row; empty or unknown blocks close
            skip|skipped|no-pr|stopped|merged|done|done-before-run|failed|blocked|timeout|obsolete|closed) ;;
            *) hard+="$t: unknown status '${st:-<empty>}'"$'\n' ;;
        esac
    done 3< <(n1_queue_pending_rows "$q" '.*')
    if [ "$integ" = 1 ]; then
        fp=$(n1_queue_final_prs "$q" "$dir/events.jsonl" "$(n1_read_frontmatter "$q" run_id)")
        if [ -z "$fp" ]; then hard+="final PR: none recorded"$'\n'
        else
            while IFS=$'\t' read -r repo url _ _ note; do
                if [ "$url" = - ]; then
                    case "$note" in *no-merged-children*) ;; *) hard+="final PR ($repo): not opened"$'\n' ;; esac
                else
                    ps=$(n1_queue_pr_state "$url"); [ "$ps" = MERGED ] || hard+="final PR ($repo): ${ps:-unreadable} $url"$'\n'
                fi
            done <<< "$fp"
        fi
    fi
    if [ -n "$hard" ]; then printf 'close refused: queue %s is not settled; nothing removed:\n%s' "$id" "$hard$soft"; return 1; fi
    if [ "$mode" != abandon ]; then
        if [ "$(n1_read_frontmatter "$q" step)" = run ]; then
            printf 'interrupted: queue %s stopped mid-run (runner gone); nothing removed. Unfinished rows:\n%s' "$id" "$soft"; return 2
        fi
        [ -z "$soft" ] || { printf 'close refused: queue %s is not settled; nothing removed:\n%s' "$id" "$soft"; return 1; }
    fi
    # SEC-2: closing marker first, then re-check (Dekker): a runner takes its lock then looks for the marker (scripts/n1-queue-run.sh),
    # so either it sees the marker and exits, or this check sees its lock/pid and refuses.
    mkdir -p -- "$dir/.closing" 2>/dev/null || { echo "n1-queue: could not mark $dir closing"; return 1; }
    if n1_queue_runner_alive "$(n1_read_frontmatter "$q" pid)" "$q" || n1_queue_runner_alive "$(cat "$q.lock" 2>/dev/null)" "$q"; then
        rmdir -- "$dir/.closing" 2>/dev/null; echo "close refused: queue $id started running; nothing removed"; return 1
    fi
    while IFS=$'\t' read -r -u 3 num t repo n1h model st; do
        [[ "$t" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || continue   # queue.md is child-writable: no path or glob characters reach the rm calls
        if [ "$(_n1_queue_run_outcome "$q" "$t")" = merged ]; then
            line=$({ [ -n "$repo" ] && cd -- "$repo" 2>/dev/null; } || { echo "cleanup:skipped (no-repo)"; exit 0; }
                unset N1_QUEUE_DIR N1_QUEUE_RUN_ID N1_RUN_ID; [ -z "$n1h" ] || export N1_HOME="$n1h"
                n1_clean_ticket "$t" queue </dev/null 2>&1)
            wts+="${wts:+; }$t ${line//$'\n'/, }"
        fi
        [ -z "$n1h" ] || { n1_orca_sentinel_rm "$n1h" "$t" "${tasks[$t]:-}" || { echo "close refused: could not remove identity for $t; queue dir kept"; return 1; }; ids+="${ids:+ }$t"; }
    done 3< <(n1_queue_pending_rows "$q" '.*')
    rm -rf -- "$dir" || { echo "n1-queue: could not remove $dir"; return 1; }
    printf 'closed queue %s: removed %s\nidentity files: %s\nworktrees: %s\n' "$id" "$dir" "${ids:-none}" "${wts:-none}"
}

n1_queue_orca_scan() {
    # Usage: n1_queue_orca_scan <queue.md> — N1-270: park each Orca row whose worker asked a question the
    # runner never saw (see n1_queue_interrupted_note). No-op without orca_run_id.
    local q="$1" ev run qid d num t msg
    ev="$(dirname "$q")/events.jsonl"
    run=$(n1_read_frontmatter "$q" run_id); qid=$(n1_read_frontmatter "$q" queue_id)
    if [ -n "$(n1_read_frontmatter "$q" orca_run_id)" ] && declare -F n1_orca_pending_questions >/dev/null; then
        d=$(dirname "$q")
        while IFS=$'\t' read -r -u 3 num t msg; do
            # noclobber makes the create the atomic claim: concurrent scans or two questions for one ticket, first wins, one event
            ( set -o noclobber; printf '%s\n' "$msg" > "$d/.ask-$t" ) 2>/dev/null || continue
            # N1-309: a final row (failed/pr/escalated) keeps its status; n1_queue_awaiting_hints lists its .ask marker.
            if [ -n "$(n1_queue_pending_rows "$q" 'in-progress|awaiting-human' | awk -F'\t' -v n="$num" '$1 == n')" ]; then
                n1_queue_row_status "$q" "$num" awaiting-human
            fi
            n1_queue_event "$ev" "$qid" "$run" escalated ticket="$t" session="$(n1_queue_session_id "$q" "$t")" \
                reason="worker question pending, runner down"
        done 3< <(n1_orca_pending_questions "$d")
    fi
}

n1_queue_finished_scan() {
    # Usage: n1_queue_finished_scan <queue.md> — N1-270: a done/halted queue can still own an awaiting-human
    # Orca row (the runner leaves its sink open); scan so a later worker question still surfaces.
    case "$(n1_read_frontmatter "$1" step)" in done|halted) n1_queue_orca_scan "$1" ;; esac
}

n1_queue_interrupted_note() {
    # Usage: n1_queue_interrupted_note <queue.md> — N1-183: for an interrupted run, append one
    # queue_interrupted event per run id (later calls only print) and print the resume line.
    # N1-270: an Orca worker question that reached the Run inbox after the runner died parks its row
    # with the runner's .ask marker (--answer finds it; n1_queue_awaiting_hints prints the command),
    # one escalated event and a needs-you alert. The marker dedupes later calls; a resumed runner
    # sees the parked row and does not re-escalate. Prints nothing for a run that is not interrupted.
    local q="$1" ev run qid pid
    n1_queue_interrupted "$q" || return 0
    ev="$(dirname "$q")/events.jsonl"
    run=$(n1_read_frontmatter "$q" run_id); qid=$(n1_read_frontmatter "$q" queue_id); pid=$(n1_read_frontmatter "$q" pid)
    if [ -z "$(jq -R --arg r "$run" 'fromjson? | select(.event == "queue_interrupted" and .run_id == $r)' "$ev" 2>/dev/null)" ]; then
        n1_queue_event "$ev" "$qid" "$run" queue_interrupted reason="runner pid ${pid:-?} gone"
    fi
    n1_queue_orca_scan "$q"
    printf 'interrupted: runner pid %s is gone; resume: /n1:n1-queue --run %s\n' "${pid:-?}" "$qid"
}

n1_queue_awaiting_hints() {
    # Usage: n1_queue_awaiting_hints <queue.md>
    # Prints "<ticket>: <resume command>" for each Plan row waiting on a human: an attach
    # command for parked sessions, --answer for Orca rows. N1-309: also a final (failed/pr/no-pr/escalated)
    # row whose worker question is still pending (<queue-dir>/.ask-<ticket>), whatever its status.
    local file="$1" t h sid st task
    while IFS=$'\t' read -r _ t _ h _ st; do
        sid=$(n1_queue_session_id "$file" "$t")
        if [ "$st" != awaiting-human ]; then
            # final row: only while its sentinel still names the task (a settled worker's .ask is stale); fail closed
            [ -e "$(dirname "$file")/.ask-$t" ] && declare -F _n1_orca_sget >/dev/null || continue
            task=${sid#orca:}; task=${task%%/*}
            [ -n "$task" ] && [ "$(_n1_orca_sget "$(n1_orca_sentinel_path "$h" "$t")" N1_ORCA_TASK)" = "$task" ] || continue
        fi
        case "$sid" in
            orca:*) printf '%s: /n1:n1-queue --answer %s <answer>\n' "$t" "$t" ;;
            ?*) printf '%s: %s\n' "$t" "$(n1_bg_cmd attach "$sid")" ;;
        esac
    done < <(n1_queue_pending_rows "$file" 'awaiting-human|failed|pr|no-pr|escalated')
}

n1_queue_dispatch_skips() {
    # Usage: n1_queue_dispatch_skips <events.jsonl> <run_id> — N1-309 (N1-287): one line per worker message the
    # runner skipped in this run because its dispatch id did not match the Runs row (dispatch_mismatch events; the
    # runner already sanitized the ids). A missing or unreadable file prints nothing.
    jq -rR --arg r "$2" 'fromjson? | select(.event == "dispatch_mismatch" and .run_id == $r)
        | "\(.ticket): skipped worker message (\(.reason))"' "$1" 2>/dev/null | sort -u
    return 0
}

n1_queue_cleanup_left() {
    # Usage: n1_queue_cleanup_left <events.jsonl> - N1-339: "<ticket>: <reason>" for each ticket whose last
    # ticket_cleanup event was not a success. A missing or unreadable file prints nothing.
    jq -rRn '[inputs | fromjson? | objects | select(.event == "ticket_cleanup")] | group_by(.ticket)[] | last
        | select(.outcome != "success") | "\(.ticket): \(.reason)"' "$1" 2>/dev/null
    return 0
}

n1_queue_event() {
    # Usage: n1_queue_event <events.jsonl> <queue_id> <run_id> <event> [key=value]...
    # Appends one JSON line. Every line carries the same 10 keys (ts, queue, run_id, event,
    # ticket, outcome, pr, session, duration_s, reason); absent ones are "" (duration_s: null).
    # Best-effort: never fails the caller.
    # N1-726: then mails the event to queue.md mail_handle (_n1_queue_mail); events.jsonl content is unchanged.
    local file="$1" q="$2" run="$3" ev="$4" kv; shift 4
    local -a args=()
    for kv in "$@"; do args+=(--arg "${kv%%=*}" "${kv#*=}"); done
    local line
    line=$(jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg queue "$q" --arg run_id "$run" --arg event "$ev" \
        ${args[@]+"${args[@]}"} \
        '$ARGS.named | {ts, queue, run_id, event,
            ticket: (.ticket // ""), outcome: (.outcome // ""), pr: (.pr // ""), session: (.session // ""),
            duration_s: ((.duration_s // "") | (tonumber? // null)), reason: (.reason // "")}' 2>/dev/null) || return 0
    [ -n "$line" ] || return 0
    printf '%s\n' "$line" >> "$file" 2>/dev/null || true
    _n1_queue_mail "$file" "$line" || true   # N1-726: mail the launching session; best-effort, never blocks
    return 0
}

# N1-726: Orca terminal handle check (shared with lib/notify.sh through lib/mail-text.sh). Rejects newlines, so a
# handle can never break queue.md frontmatter.
_n1_queue_mail_ok_handle() { _n1_mail_ok_handle "$@"; }

n1_queue_mail_handle_record() {
    # Usage: n1_queue_mail_handle_record <queue.md> — N1-726: record this session's Orca terminal handle as queue.md
    # mail_handle when it is valid and $ORCA_CLI_COMMAND is executable; otherwise write it empty, so a resume from a
    # non-Orca session clears a stale handle. Resets the escalation dedupe (<queue-dir>/.mail-relayed): a relaunched
    # runner re-escalates still-open questions, as a restarted watch re-prints them. Prints mail:yes or mail:no.
    local q="$1" h="${ORCA_TERMINAL_HANDLE:-}"
    if ! rm -f "${q%/*}/.mail-relayed"; then
        echo "n1-queue: cannot reset ${q%/*}/.mail-relayed" >&2; echo mail:no; return 1
    fi
    if _n1_queue_mail_ok_handle "$h" && [ -n "${ORCA_CLI_COMMAND:-}" ] && [ -x "$ORCA_CLI_COMMAND" ] \
        && n1_write_frontmatter "$q" mail_handle "$h"; then
        echo mail:yes; return 0
    fi
    if ! n1_write_frontmatter "$q" mail_handle "" 2>/dev/null; then
        echo "n1-queue: cannot clear mail_handle in $q" >&2; echo mail:no; return 1
    fi
    echo mail:no
}

n1_queue_mail_status() {
    # Usage: n1_queue_mail_status <queue.md> — N1-726: one --status line when the queue mails a session: the handle
    # and the send failures recorded in <queue-dir>/.mail-failed (ts, event, ticket, rc, reason). Nothing without a handle.
    local q="$1" h f n last
    h=$(n1_read_frontmatter "$q" mail_handle 2>/dev/null)
    _n1_queue_mail_ok_handle "$h" || return 0
    f="${q%/*}/.mail-failed"
    if [ -s "$f" ]; then
        n=$(wc -l < "$f"); n="${n//[[:space:]]/}"
        last=$(tail -1 "$f" | awk -F'\t' '{ print $1 " " $2 " " $3 }')
        printf 'Mail: session %s; %s send failure(s), last %s (events.jsonl keeps every event)\n' "$h" "$n" "$last"
    else
        printf 'Mail: session %s; no send failures\n' "$h"
    fi
}

_n1_queue_final_wait_text() {
    # Usage: _n1_queue_final_wait_text <queue_dir> <ticket> <pr> <reason> — N1-708: the line for a final PR that waits
    # for a human (final_pr_merge outcome waits). Shared by n1_queue_watch, the session mail and the runner notice so
    # the three print the same text. codex-instructions-changed is never cleared by the runner, so it names the next
    # steps: merge by hand, then n1-finish with the story id (story run: queue.md story_id equals the event ticket) or
    # the final PR number (queue-integration run). Not an escalation: only merge-base-unverified/merged-off-default escalate.
    local q="${1##*/}" t="$2" pr="$3" reason="$4" target=""
    case "$reason" in *codex-instructions-changed*)
        if [ -n "$t" ] && [ "$(n1_read_frontmatter "$1/queue.md" story_id 2>/dev/null)" = "$t" ]; then
            target="$t"
        else
            target="${pr##*/}"
        fi
        [[ "$target" =~ ^[A-Za-z0-9_-]+$ ]] || target="" ;;
    esac
    printf 'n1-queue %s: %s final PR %s %s%s\n' "$q" "$t" "${pr:--}" "$reason" \
        "${target:+; review and merge it, then /n1:n1-finish $target}"
}

_n1_queue_mail_class() {
    # Usage: _n1_queue_mail_class <event> <outcome> <reason> — N1-726 D1 / N1-769: waking (sent with --priority high
    # and retried by N1-759), passive, or nothing (no mail). The event set mirrors what n1_queue_watch prints (D5);
    # answer_delivered is written by the main session's own --answer, so it sends nothing. An unknown ticket_finished
    # outcome is passive, so a new outcome never wakes the session by accident.
    case "$1" in
        escalated|worker_owed|stalled|halted|queue_done) echo waking ;;
        worker_stopped) case "$3" in 'stopped (errored)'*) echo waking ;; esac ;;
        ticket_finished) case "$2" in pr|failed|stopped) echo waking ;; *) echo passive ;; esac ;;
        answered|escalation_retracted|ticket_comment|ticket_replan|slot_held|ticket_add_rejected) echo passive ;;
        final_pr_merge) [ "$2" != waits ] || echo passive ;;   # N1-708: a waiting final PR; merged sends nothing
    esac
    return 0
}

_n1_queue_mail_type() {
    # Usage: _n1_queue_mail_type <event> <outcome> <reason> — N1-769: the Orca message type, status for every mailed
    # event (empty = no mail). Orca rejects --type escalation from the runner, which holds no Dispatch
    # (error.code sender_not_assignee, queue list-5593ed82, Orca 1.4.299); waking events add --priority high instead.
    # Live probe (AC1): not run yet; D1 defaults.
    [ -n "$(_n1_queue_mail_class "$@")" ] && echo status
    return 0
}

_n1_queue_mail_render() {
    # Usage: _n1_queue_mail_render <queue_dir> <event> <ticket> <outcome> <pr> <session> <reason> — N1-726: the text
    # n1_queue_watch prints for one event; fields arrive stripped and cut by _N1_QUEUE_FIELDS_JQ.
    # ponytail: copy of the n1_queue_watch printf formats (the watch interleaves them with its hold buffer, dedupe and
    # cursor); a format change there must be mirrored here. tests/test_queue_mail.sh test_text_matches_watch fails on drift.
    local dir="$1" ev="$2" t="$3" out="$4" pr="$5" s="$6" reason="$7" q="${1##*/}" qbody="" hint=""
    case "$ev" in
        escalated)
            case "$t" in ''|*[!A-Za-z0-9_-]*) ;; *) [ -f "$dir/.question-$t.json" ] && \
                qbody=$(jq -r "$_N1_QUEUE_QRENDER" "$dir/.question-$t.json" 2>/dev/null) ;; esac
            if [ "$out" = terminal ]; then
                hint="; resume: n1-start $t"
            elif [ "${s#orca:}" = "$s" ]; then
                hint="${s:+; resume: $(n1_bg_cmd attach "$s")}"
            fi
            if [ -z "$qbody" ]; then
                qbody=$(printf '%s' "$reason" | jq -R "fromjson? | objects | select(has(\"question\")) | ($_N1_QUEUE_QRENDER)" 2>/dev/null)
            fi
            if [ -n "$qbody" ]; then
                printf 'n1-queue %s: %s needs you (answer: /n1:n1-queue --answer %s "<text>"%s):\n%s\n' \
                    "$q" "$t" "$t" "$hint" "$qbody"
            elif [ "$out" != terminal ] && [ "${s#orca:}" != "$s" ] && [[ "$t" =~ ^[A-Za-z0-9_-]+$ ]]; then
                printf 'n1-queue %s: %s needs you: %s (answer: /n1:n1-queue --answer %s "<text>")\n' \
                    "$q" "$t" "${reason:-waiting for an answer}" "$t"
            else
                printf 'n1-queue %s: %s needs you: %s%s\n' "$q" "$t" "${reason:-waiting for an answer}" \
                    "${hint:+ (${hint#; })}"
            fi ;;
        answered) printf 'n1-queue %s: %s answered in its worktree, resuming.\n' "$q" "$t" ;;
        escalation_retracted) printf 'n1-queue %s: %s no longer needs you (%s).\n' "$q" "$t" "${reason:-question no longer applies}" ;;
        ticket_comment) printf 'n1-queue %s: %s has a new external ticket comment: %s\n' "$q" "$t" "$reason" ;;
        ticket_replan) printf 'n1-queue %s: %s re-planned after an external ticket change: %s\n' "$q" "$t" "$reason" ;;
        stalled) printf 'n1-queue %s: %s may be stalled (%s)\n' "$q" "$t" "$reason" ;;
        worker_stopped) printf 'n1-queue %s: %s worker stopped, needs attention (%s)\n' "$q" "$t" "$reason" ;;
        worker_owed) printf 'n1-queue %s: %s worker ended its turn after the PR without finishing%s; resume: n1-start %s\n' "$q" "$t" "${reason:+ ($reason)}" "$t" ;;
        slot_held) printf 'n1-queue %s: %s still hold the slot after their PR; %s\n' "$q" "$t" "$reason" ;;
        ticket_finished) printf 'n1-queue %s: %s finished: %s%s%s\n' "$q" "$t" "$out" "${pr:+ $pr}" "${reason:+ ($reason)}" ;;
        ticket_add_rejected) printf 'n1-queue %s: add of %s was dropped (%s)\n' "$q" "$t" "$reason" ;;
        final_pr_merge) _n1_queue_final_wait_text "$dir" "$t" "$pr" "$reason" ;;
        halted) printf 'n1-queue %s: halted%s. Watch ended.\n' "$q" "${reason:+: $reason}" ;;
        queue_done) printf 'n1-queue %s: finished%s. Watch ended.\n' "$q" "${reason:+: $reason}" ;;
    esac
}

_N1_QUEUE_MAIL_RETRY_CAP=3   # N1-759: send attempts per waking event (first send + 2 tick retries)

_n1_queue_mail_hint() {
    # Usage: _n1_queue_mail_hint <queue_dir> [cap] — N1-759: one line naming the .mail-pending events at or above
    # cap (default the retry cap; 0 = every row, used by the final halted/queue_done mail), or nothing. Appended to
    # the next mail after render (watch parity stays exact). Names are stripped like every mailed field.
    local f="$1/.mail-pending" list
    [ -s "$f" ] || return 0
    list=$(awk -F'\t' -v cap="${2:-$_N1_QUEUE_MAIL_RETRY_CAP}" '$1 >= cap { print $2 }' "$f" \
        | jq -rR "$_N1_MAIL_STRIP"' fromjson? | objects | "\(.event // "" | strip | .[:40]) \(.ticket // "" | strip | .[:40])" | rtrimstr(" ")' 2>/dev/null \
        | paste -sd, - | sed 's/,/, /g')
    [ -n "$list" ] && printf 'undelivered: %s; run /n1:n1-queue --watch %s\n' "$list" "${1##*/}"
    return 0
}

_n1_queue_mail_locked() {
    # Usage: _n1_queue_mail_locked <queue_dir> <cmd...> — run cmd under the queue's .mail-pending lock (flock when present).
    # ponytail: without flock the appends, the drop and the retry rotation stay unlocked (a row can be lost in the race).
    local d="$1"; shift
    if command -v flock >/dev/null 2>&1; then ( flock 9; "$@" ) 9>"$d/.mail-pending.lock"; else "$@"; fi
}

_n1_queue_mail_drop_capped() {
    # Usage: _n1_queue_mail_drop_capped <queue_dir> [cap] — N1-759: after a mail carried the hint, drop the rows it named.
    # ponytail: a row capped between the hint and this drop is dropped unhinted; events.jsonl and --watch still have it.
    local f="$1/.mail-pending" tmp   # $BASHPID, not $$: concurrent background sends share the parent's $$
    [ -f "$f" ] || return 0
    tmp="$f.$BASHPID"
    _n1_queue_mail_locked "$1" _n1_queue_mail_drop_rewrite "$f" "$tmp" "${2:-$_N1_QUEUE_MAIL_RETRY_CAP}"
}

_n1_queue_mail_drop_rewrite() {
    awk -F'\t' -v cap="$3" '$1 < cap' "$1" > "$2" && mv "$2" "$1" || rm -f "$2"
}

_n1_queue_mail_append() { printf '%s\t%s\n' "$2" "$3" >> "$1"; }

_n1_queue_mail_send() {
    # Usage: _n1_queue_mail_send <queue_dir> <event> <ticket> <n1_orca args...> — one Orca send. A failure (non-zero
    # rc, 127 = no CLI, or a receipt with ok:false; receipt shape unverified) prints one stderr line (runner.log for
    # the runner) and appends ts, event, ticket, rc, reason to <queue_dir>/.mail-failed, which --status shows. Always rc 0.
    # N1-759: reason = first stderr line of the send (N1_ORCA_STDERR), else the receipt's error message; tabs and
    # newlines become spaces, cut to 200 chars. N1-769: a sender_not_assignee failure is permanent (no key-drop, no
    # .mail-pending row).
    local dir="$1" ev="$2" t="$3" out rc=0 err reason="" perm=""; shift 3
    err=$(mktemp 2>/dev/null) || err=""
    out=$(N1_ORCA_STDERR="${err:-/dev/null}" n1_orca "$@") || rc=$?
    [ "$rc" = 0 ] && jq -e '.ok == false' <<<"$out" >/dev/null 2>&1 && rc=1
    if [ -n "$err" ]; then reason=$(head -1 "$err" 2>/dev/null); rm -f "$err"; fi
    # N1-806: a waking send rejected because the sender has no active Dispatch is re-sent once without --priority high.
    if [ "$rc" != 0 ]; then
        case "$reason $(jq -r '.error.message? // empty | strings' <<<"$out" 2>/dev/null)" in
            *"No active Dispatch belongs to this message sender"*)
                local -a lo=() a2=("$@"); local i
                for ((i = 0; i < ${#a2[@]}; i++)); do
                    if [ "${a2[i]}" = --priority ] && [ "${a2[i+1]:-}" = high ]; then i=$((i + 1)); else lo+=("${a2[i]}"); fi
                done
                if [ "${#lo[@]}" -lt "$#" ]; then
                    rc=0; err=$(mktemp 2>/dev/null) || err=""; reason=""
                    out=$(N1_ORCA_STDERR="${err:-/dev/null}" n1_orca "${lo[@]}") || rc=$?
                    [ "$rc" = 0 ] && jq -e '.ok == false' <<<"$out" >/dev/null 2>&1 && rc=1
                    if [ -n "$err" ]; then reason=$(head -1 "$err" 2>/dev/null); rm -f "$err" || true; fi   # best-effort temp file
                    [ "$rc" != 0 ] && perm=1
                fi ;;
        esac
    fi
    if [ "$rc" = 0 ]; then
        [ -n "${_N1_MAIL_HINTED:-}" ] && _n1_queue_mail_drop_capped "$dir" "$_N1_MAIL_HINTED"
        return 0
    fi
    echo "n1-queue: mail send failed ($ev $t rc=$rc)" >&2
    [ -n "$reason" ] || reason=$(jq -r '.error.message? // .error? // .message? // empty | strings' <<<"$out" 2>/dev/null | head -1)
    # N1-769 D3: Orca rejects this sender for good (receipt error.code, or the stderr reason when rc != 0 prints no
    # receipt): one .mail-failed row, no retry row, dedupe key kept so an identical event does not re-mail.
    case "$reason $(jq -r '.error.code?, .error.message? // empty | strings' <<<"$out" 2>/dev/null)" in
        *sender_not_assignee*) perm=1
            case "$reason" in *sender_not_assignee*) ;; *) reason="sender_not_assignee: $reason" ;; esac ;;
        *"No active Dispatch belongs to this message sender"*) perm=1 ;;   # N1-806
    esac
    reason=$(printf '%s' "$reason" | tr '\t\r\n' '   '); reason="${reason:0:200}"
    # A failed escalation must retry: drop its dedupe key (best-effort; a leftover key only suppresses one retry).
    if [ -z "$perm" ] && [ "$ev" = escalated ] && [ -f "$dir/.mail-relayed" ]; then
        awk -F'\t' -v t="$t" '$1 != t' "$dir/.mail-relayed" > "$dir/.mail-relayed.$$" \
            && mv "$dir/.mail-relayed.$$" "$dir/.mail-relayed" || rm -f "$dir/.mail-relayed.$$"
    fi
    # N1-759: a waking event is retried by n1_queue_mail_retry on a later runner tick (one append, race-safe enough).
    if [ -z "$perm" ] && [ -n "${_N1_MAIL_RETRY:-}" ] && [ -n "${_N1_MAIL_JSON:-}" ]; then
        _n1_queue_mail_locked "$dir" _n1_queue_mail_append "$dir/.mail-pending" "${_N1_MAIL_ATT:-1}" "$_N1_MAIL_JSON" 2>/dev/null \
            || echo "n1-queue: mail retry row not saved ($ev $t)" >&2
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ev" "$t" "$rc" "$reason" >> "$dir/.mail-failed" 2>/dev/null
    return 0
}

_n1_queue_mail() {
    # Usage: _n1_queue_mail <events.jsonl> <json-line> — N1-726: mail one queue event to the session recorded as
    # queue.md mail_handle (same dir as events.jsonl). No queue.md or no valid handle: returns with no send.
    # The send runs in the background (n1_orca blocks up to N1_ORCA_TIMEOUT s); N1_QUEUE_MAIL_SYNC=1 (tests) waits.
    # ponytail: the runner and the sweep can race on .mail-relayed and background sends can reorder; worst case one
    # duplicate or out-of-order mail. Serialize through a per-queue lock if that is observed.
    local dir="${1%/*}" to ev t out pr s reason full ts cls text key subj rel
    [ -f "$dir/queue.md" ] || return 0
    to=$(n1_read_frontmatter "$dir/queue.md" mail_handle 2>/dev/null)
    _n1_queue_mail_ok_handle "$to" || return 0
    IFS=$'\x1f' read -r ev t out pr s reason full ts < <(printf '%s' "$2" \
        | jq -rR "fromjson? | objects | ($_N1_QUEUE_FIELDS_JQ) | join(\"\u001f\")" 2>/dev/null)
    [ -n "$ev" ] || return 0
    rel="$dir/.mail-relayed"
    case "$ev" in
        answered|answer_delivered|unblocked|escalation_retracted)   # a re-ask after these mails again (watch: relayed)
            if [ -f "$rel" ]; then awk -F'\t' -v t="$t" '$1 != t' "$rel" > "$rel.$$" && mv "$rel.$$" "$rel"; fi ;;
    esac
    cls=$(_n1_queue_mail_class "$ev" "$out" "$reason")
    [ -n "$cls" ] || return 0
    # N1-761: a closed event carrying a pr (n1_queue_finish_event reads it from overview.md) is not mailed: the
    # runner's merged mail is the one finished mail, whatever the arrival order.
    [ "$ev" = ticket_finished ] && [ "$out" = closed ] && [ -n "$pr" ] && return 0
    if [ "$ev" = escalated ]; then
        # N1-241 dedupe, as the watch: one mail per ticket+outcome+untruncated reason.
        key="$t"$'\t'"$out"$'\t'"$full"
        [ -f "$rel" ] && grep -qxF -- "$key" "$rel" && return 0
        { [ -f "$rel" ] && awk -F'\t' -v t="$t" '$1 != t' "$rel"; printf '%s\n' "$key"; } > "$rel.$$" && mv "$rel.$$" "$rel"
    fi
    text=$(_n1_queue_mail_render "$dir" "$ev" "$t" "$out" "$pr" "$s" "$reason")
    [ -n "$text" ] || return 0
    # N1-759: context for _n1_queue_mail_send (dynamic scope, also seen by the background subshell): a failed waking
    # send other than escalated (own key-drop retry) is saved to .mail-pending with its attempt number.
    local _N1_MAIL_JSON="$2" _N1_MAIL_ATT="${_N1_MAIL_ATT:-1}" _N1_MAIL_RETRY="" _N1_MAIL_HINTED="" hint
    [ "$cls" = waking ] && [ "$ev" != escalated ] && _N1_MAIL_RETRY=1   # N1-769 D2: keyed on the event, not the type
    # halted/queue_done end the runner, so no later tick retries: hint (and drop) every pending row (cap 0).
    local hcap="$_N1_QUEUE_MAIL_RETRY_CAP"
    case "$ev" in halted|queue_done) hcap=0 ;; esac
    hint=$(_n1_queue_mail_hint "$dir" "$hcap")
    [ -n "$hint" ] && { text="$text"$'\n'"$hint"; _N1_MAIL_HINTED="$hcap"; }
    subj="n1-queue ${dir##*/}: ${t:+$t }$ev"; subj="${subj:0:100}"
    # N1-769: every queue mail is status (Orca rejects the runner's escalation: sender_not_assignee); waking adds high.
    local -a a=(orchestration send --to "$to" --type status --subject "$subj" --body "$text")
    [ "$cls" = waking ] && a+=(--priority high)
    _n1_queue_mail_ok_handle "${ORCA_TERMINAL_HANDLE:-}" && a+=(--from "$ORCA_TERMINAL_HANDLE")
    if [ "${N1_QUEUE_MAIL_SYNC:-}" = 1 ]; then
        _n1_queue_mail_send "$dir" "$ev" "$t" "${a[@]}"
    else
        _n1_queue_mail_send "$dir" "$ev" "$t" "${a[@]}" </dev/null >/dev/null &
    fi
    return 0
}

_n1_queue_mail_rotate() {
    # Usage: _n1_queue_mail_rotate <pending> <work> — rc 1 when there is nothing to retry or the rotation failed.
    local f="$1" w="$2"
    # A work file left by a tick the runner TERM trap interrupted: put its rows back before this tick.
    if [ -f "$w" ]; then cat "$w" >> "$f" 2>/dev/null && rm -f "$w"; fi
    [ -s "$f" ] || return 1
    mv "$f" "$w" 2>/dev/null || return 1
    # A failed write-back keeps the work file (rows are merged back at the next tick) instead of losing the capped rows.
    awk -F'\t' -v cap="$_N1_QUEUE_MAIL_RETRY_CAP" '$1 >= cap' "$w" >> "$f" 2>/dev/null \
        || { echo "n1-queue: mail retry kept $w (capped rows not written back)" >&2; return 1; }
}

n1_queue_mail_retry() {
    # Usage: n1_queue_mail_retry <queue_dir> — N1-759: one runner tick of mail retries. Re-sends each .mail-pending
    # row below _N1_QUEUE_MAIL_RETRY_CAP through _n1_queue_mail (synchronously, attempt + 1); a send that fails again
    # re-adds its row. Rows at the cap stay as hint-only rows for _n1_queue_mail_hint. Always rc 0.
    # ponytail: a tick killed mid-loop leaves .mail-pending.work, merged back at the next tick (its in-flight row can
    # be mailed twice); a background send failing between the mv and the write-back lands in the fresh pending file; a
    # timed-out send that was delivered can be mailed twice. Both bounded by the cap.
    # Rows of another run (run_id differs from queue.md's; rows without run_id are kept) are not resent or re-added.
    local dir="$1" f="$1/.mail-pending" w n json rid jr
    w="$f.work"
    _n1_queue_mail_locked "$dir" _n1_queue_mail_rotate "$f" "$w" || return 0
    rid=$(n1_read_frontmatter "$dir/queue.md" run_id 2>/dev/null)
    while IFS=$'\t' read -r n json; do
        [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -lt "$_N1_QUEUE_MAIL_RETRY_CAP" ] || continue
        jr=$(jq -r '.run_id // empty' <<<"$json" 2>/dev/null)
        [ -z "$rid" ] || [ -z "$jr" ] || [ "$jr" = "$rid" ] || continue
        _N1_MAIL_ATT=$((n + 1)) N1_QUEUE_MAIL_SYNC=1 _n1_queue_mail "$dir/events.jsonl" "$json" || true
    done < "$w"
    rm -f "$w" || echo "n1-queue: mail retry work file not removed ($w); delivered rows may be re-sent" >&2
    return 0
}

_n1_queue_finished_logged() {
    # Usage: _n1_queue_finished_logged <events.jsonl> <run_id> <ticket> <outcome> — N1-676: exit 0 when <events.jsonl>
    # already holds a ticket_finished line with this run id, ticket and outcome.
    [ -f "$1" ] && jq -R -e --arg r "$2" --arg t "$3" --arg o "$4" \
        'fromjson? | select(.run_id == $r and .event == "ticket_finished" and .ticket == $t and .outcome == $o)' "$1" >/dev/null 2>&1
}

_n1_queue_answer_relayed() {
    # Usage: _n1_queue_answer_relayed <events.jsonl> <run_id> <ticket> — N1-676: exit 0 when this run logged an
    # answer_delivered for <ticket> after its last escalated (an answer relayed through n1_queue_answer).
    [ -f "$1" ] && jq -R -n -e --arg r "$2" --arg t "$3" '[inputs | fromjson? | select(.run_id == $r and .ticket == $t)
        | select(.event == "escalated" or .event == "answer_delivered") | .event]
        | (. | length) as $n | ((map(. == "escalated") | rindex(true)) // -1) as $e
        | [range($e + 1; $n) as $i | .[$i]] | any(. == "answer_delivered")' "$1" >/dev/null 2>&1
}

n1_queue_merged_event() {
    # Usage: n1_queue_merged_event <events.jsonl> <queue_id> <run_id> <ticket> [key=value]... — N1-676: the one writer of
    # ticket_finished outcome=merged. Skips when this run already logged one for <ticket>, so the merge poll and the
    # chain/settle/reconcile recorders together emit exactly one. Best-effort, returns 0.
    _n1_queue_finished_logged "$1" "$3" "$4" merged && return 0
    local f="$1" q="$2" r="$3" t="$4"; shift 4
    n1_queue_event "$f" "$q" "$r" ticket_finished ticket="$t" outcome=merged "$@"
}

n1_queue_finish_event() {
    # Usage: n1_queue_finish_event <ticket> — N1-676 D4/D5: after n1-finish closed <ticket>, append one ticket_finished
    # outcome=closed to the queue run that handled it, so the queue session learns the ticket is done. The queue is
    # N1_QUEUE_DIR + N1_QUEUE_RUN_ID (a runner-launched finish, as n1_clean_ticket), else the queue whose queue.md run_id
    # equals the overview's queue_run_id. Writes only while that run's runner is alive; never when the runner chained the
    # finish (.chained-<ticket>: it reports the merge itself) or a closed line is already logged. Silent, returns 0.
    local t="$1" d="" run="" qmd
    case "$t" in ''|*[!A-Za-z0-9_-]*) return 0 ;; esac
    if [ -n "${N1_QUEUE_DIR:-}" ] && [ -n "${N1_QUEUE_RUN_ID:-}" ] && [ -f "$N1_QUEUE_DIR/queue.md" ]; then
        d="$N1_QUEUE_DIR"; run="$N1_QUEUE_RUN_ID"
    else
        run=$(n1_read_frontmatter "${N1_HOME:-}/memory/$t/overview.md" queue_run_id 2>/dev/null)
        [ -n "$run" ] || return 0
        for qmd in "${N1_HOME:-}"/queue/*/queue.md; do
            [ -f "$qmd" ] && [ "$(n1_read_frontmatter "$qmd" run_id 2>/dev/null)" = "$run" ] || continue
            [ -z "$d" ] || return 0   # two queues share the run id: ambiguous, refuse (fail closed)
            d="${qmd%/queue.md}"
        done
    fi
    [ -n "$d" ] || return 0
    qmd="$d/queue.md"
    [ "$(n1_read_frontmatter "$qmd" run_id 2>/dev/null)" = "$run" ] || return 0
    n1_queue_runner_alive "$(n1_read_frontmatter "$qmd" pid 2>/dev/null)" "$qmd" || return 0
    [ -e "$d/.chained-$t" ] && return 0
    _n1_queue_finished_logged "$d/events.jsonl" "$run" "$t" closed && return 0
    n1_queue_event "$d/events.jsonl" "$(n1_read_frontmatter "$qmd" queue_id 2>/dev/null)" "$run" ticket_finished \
        ticket="$t" outcome=closed pr="$(n1_queue_child_pr_url "${N1_HOME:-}/memory/$t/overview.md")" session="${N1_SESSION_ID:-${CLAUDE_CODE_SESSION_ID:-}}"
    return 0
}

n1_queue_escalation_text() {
    # Usage: n1_queue_escalation_text <overview.md> — first human-needed "## Escalations" entry, or empty.
    # N1-241: skips autonomous records that belong in ## Key Decisions / the Decision Ledger
    # (plan-review verdict, auto-decided). Fails closed: only these anchored shapes are skipped,
    # unknown text stays an escalation, and "[headless] <step>:" entries are never skipped.
    [ -f "$1" ] || return 0
    # An indented line directly after an entry (skipped or kept) is its continuation; a blank line
    # or a new heading ends it. Optional $2=last prints the newest human-needed entry instead.
    awk -v last="${2:-}" '/^## Escalations/{f=1;prev=0;next} /^## /{f=0;prev=0}
        f && !NF { prev = 0; next }
        f {
            if (prev && /^[[:space:]]+[^[:space:]]/) next
            prev = 1
            sub(/^[-*][[:space:]]*/,""); l = tolower($0)
            if (l !~ /^\[headless\] / && (l ~ /^[*]*plan[ -]review[*]*:? *[*]*(clean|fixed)([^a-z]|$)/ || l ~ /^(approach [a-z0-9]+ )?auto-decided([ (]|$)/ || l ~ /^\[auto(-decided)?\]/)) next
            if (last == "") { print; exit }
            out = $0
        }
        END { if (out != "") print out }' "$1"
}


n1_queue_digest() {
    # Usage: n1_queue_digest <n1-home> — one status line for the queue active in the last 24h,
    # preferring one with a ticket that needs you; prints nothing when none qualifies.
    # Reads <n1-home>/queue/*/events.jsonl (latest run per queue, latest event per ticket; non-JSON
    # lines are skipped). N1-333: also reads each queue.md's step and pid (local only: kill -0 and
    # /proc, no network, no writes); a queue whose runner is gone while step is run says "runner gone"
    # instead of "running <ids>", also after SIGKILL, which no trap can record.
    local f q qid gone=""
    for q in "$1"/queue/*/queue.md; do
        n1_queue_interrupted "$q" || continue
        qid=$(n1_read_frontmatter "$q" queue_id); gone="$gone${qid:-queue}"$'\n'
    done
    for f in "$1"/queue/*/events.jsonl; do [ -f "$f" ] && cat "$f"; done 2>/dev/null | jq -nrR --arg gone "$gone" '
        ($gone | split("\n")) as $g
        | [inputs | fromjson? | objects] | group_by(.queue) | map(
            .[-1] as $end
            | any($g[]; . == $end.queue) as $dead
            | ([.[] | select(.run_id == $end.run_id and .ticket != "" and .event != "worker_stopped" and .event != "stalled" and .event != "worker_owed" and .event != "slot_held" and .event != "ticket_cleanup" and .event != "deploy_failed")] | group_by(.ticket) | map(.[-1])) as $t
            | ([$t[] | select(.event == "escalated" or .outcome == "escalated") | .ticket]) as $needs
            | ([$t[] | select(.event == "ticket_finished" and .outcome == "pr")] | length) as $pr
            | ([$t[] | select(.event == "ticket_finished" and .outcome == "no-pr")] | length) as $nopr
            | ([$t[] | select(.event == "ticket_finished" and .outcome == "failed")] | length) as $failed
            | ([$t[] | select(.event == "ticket_finished" and .outcome == "merged")] | length) as $merged
            | ([$t[] | select(.event == "ticket_started" or .event == "unblocked") | .ticket]) as $running
            | {needs: ($needs | length), ts: $end.ts,
               line: ("Queue \($end.queue): " + ([
                   (if $pr > 0 then "\($pr) PR" else empty end),
                   (if $nopr > 0 then "\($nopr) no-PR" else empty end),
                   (if $merged > 0 then "\($merged) merged" else empty end),
                   (if ($needs | length) > 0 then "\($needs | length) needs you (\($needs | join(", ")))" else empty end),
                   (if $failed > 0 then "\($failed) failed" else empty end),
                   (if $dead then "runner gone" elif ($running | length) > 0 then "running \($running | join(", "))" else empty end),
                   (if $end.event == "queue_done" then "done" elif $end.event == "halted" then "halted" elif $end.event == "queue_interrupted" and ($dead | not) then "interrupted" else empty end)
               ] | if length == 0 then ["started"] else . end | join(", ")))})
        | map(select(.ts >= (now - 86400 | todate)))
        | sort_by([(.needs > 0), .ts]) | last | .line // empty' 2>/dev/null
    return 0
}

_n1_queue_watch_hold() {
    # N1-676 D7: hold one ticket_finished merged/closed item. Dynamic scope: n1_queue_watch's H_T/H_M/H_C/H_TS/anchor
    # and the current event's t/out/ts/n. One item per ticket (merged and closed of one ticket merge); anchor = the
    # line count before the first held event, written as cursor line 2.
    local i
    if [ "${#H_T[@]}" -eq 0 ]; then anchor=$((n - 1)); H_TS="$ts"; fi
    for i in "${!H_T[@]}"; do
        if [ "${H_T[i]}" = "$t" ]; then
            if [ "$out" = merged ]; then H_M[i]=1; else H_C[i]=1; fi
            return 0
        fi
    done
    H_T+=("$t")
    if [ "$out" = merged ]; then H_M+=(1); H_C+=(0); else H_M+=(0); H_C+=(1); fi
}

_n1_queue_watch_flush() {
    # N1-676: print the held items as one line, oldest first ("since HH:MM" = local time of the oldest), then clear the
    # hold and its anchor. No-op when nothing is held. Dynamic scope as _n1_queue_watch_hold, plus q.
    [ "${#H_T[@]}" -gt 0 ] || return 0
    local i w items="" hm
    hm=$(date -d "$H_TS" +%H:%M 2>/dev/null) || hm="${H_TS:11:5}"
    for i in "${!H_T[@]}"; do
        if [ "${H_M[i]}" = 1 ] && [ "${H_C[i]}" = 1 ]; then w="merged and closed"
        elif [ "${H_M[i]}" = 1 ]; then w=merged
        else w=closed; fi
        items="${items:+$items, }${H_T[i]} $w"
    done
    printf 'n1-queue %s: since %s: %s\n' "$q" "$hm" "$items"
    H_T=(); H_M=(); H_C=(); H_TS=""; anchor=""
}

# N1-726/N1-728: _N1_QUEUE_QRENDER, _N1_QUEUE_FIELDS_JQ and _n1_mail_ok_handle live in lib/mail-text.sh.
source "${BASH_SOURCE[0]%/*}/mail-text.sh"
n1_queue_watch() {
    # Usage: n1_queue_watch <queue_dir> <run_id> <runner_pid> [from_line]
    # Session-side relay for one queue run. Every queue.pollSeconds, prints new escalated (full
    # mirrored question when present) / answer_delivered / answered (N1-676) / escalation_retracted (N1-422) /
    # ticket_finished / ticket_comment / ticket_replan / stalled / worker_stopped (errored only, N1-393) / worker_owed / slot_held (N1-478) / final_pr_merge (outcome waits only, N1-708) / halted / queue_done
    # events in <queue_dir>/events.jsonl whose run_id is <run_id> (never queue id alone: a
    # relaunch appends to the same file).
    # Consumed-line count persists in <queue_dir>/.watch-<run_id>.<session>, so re-running the
    # identical command after a host timeout resumes with no gap and no replay. Without that
    # cursor it starts at line <from_line> (default: current end of file).
    # Final lines end with "Watch ended.": on halted, queue_done, or runner pid gone; the
    # cursor is removed and it returns 0. Otherwise it polls until killed.
    # ponytail: a watch killed with its session leaves its small cursor file behind; sweep if they pile up.
    # N1-676: ticket_finished merged/closed is held and printed as one "since HH:MM: ..." line right before the next
    # immediate line, when the oldest held item is 4 h old, at halted/queue_done, or when the runner is gone. Cursor
    # line 2 is the line count before the oldest held event: a restart re-reads from there and rebuilds only the hold
    # (every other event in that range was already printed), so held lines are never lost and nothing else replays.
    # ponytail: escalation dedupe (ticket+reason) is in-memory; a crash between a flush and the cursor write re-prints that batch once.
    local dir="$1" run="$2" pid="$3" from="${4:-}" events="$1/events.jsonl" q sid cursor seen total alive poll
    local ev t out pr s reason full ts n qbody qrender hint key relayed="" anchor="" replay_to="" hs H_TS=""
    local -a H_T=() H_M=() H_C=()
    q="${dir##*/}"
    sid=$(n1_session_id); sid="${sid:-nosession}"
    case "$run$sid" in ''|*[!a-zA-Z0-9_-]*) echo "n1-queue: bad run or session id" >&2; return 1 ;; esac
    case "$pid" in ''|*[!0-9]*) echo "n1-queue: bad runner pid" >&2; return 1 ;; esac
    cursor="$dir/.watch-$run.$sid"
    if [ -f "$cursor" ]; then seen=$(sed -n 1p "$cursor"); anchor=$(sed -n 2p "$cursor")
    elif [ -n "$from" ]; then seen="$from"
    elif [ -f "$events" ]; then seen=$(wc -l < "$events")
    else seen=0; fi
    seen="${seen//[[:space:]]/}"; case "$seen" in ''|*[!0-9]*) seen=0 ;; esac
    anchor="${anchor//[[:space:]]/}"; case "$anchor" in ''|*[!0-9]*) anchor="" ;; esac
    if [ -n "$anchor" ] && [ "$anchor" -lt "$seen" ]; then replay_to="$seen"; seen="$anchor"; fi
    anchor=""   # rebuilt by _n1_queue_watch_hold from the re-read range
    poll=$(n1_queue_val pollSeconds)
    while true; do
        # Liveness is sampled before reading, so events written just before the runner exits are relayed first.
        # ponytail: kill -0 can't tell a recycled pid from the runner; compare /proc start time if that bites.
        alive=0; kill -0 "$pid" 2>/dev/null && alive=1
        total=0; [ -f "$events" ] && total=$(wc -l < "$events"); total="${total//[[:space:]]/}"
        if [ "$total" -gt "$seen" ]; then
            while IFS=$'\x1f' read -r ev t out pr s reason full ts n; do
                if [ "$ev" = ticket_finished ] && { [ "$out" = merged ] || [ "$out" = closed ]; }; then
                    _n1_queue_watch_hold; continue
                fi
                [ -n "$replay_to" ] && [ "$n" -le "$replay_to" ] && continue   # printed before the restart
                # N1-676 AC5: a held batch prints right before any immediate line; escalated flushes after its dedupe.
                case "$ev" in
                    unblocked|escalated) ;;
                    worker_stopped) case "$reason" in 'stopped (errored)'*) _n1_queue_watch_flush ;; esac ;;
                    *) _n1_queue_watch_flush ;;
                esac
                case "$ev" in
                    escalated)
                        # N1-241: relay one escalation per ticket+reason (runner park/drain/restart
                        # can emit the same one twice); answer_delivered resets it for a re-ask.
                        key="$t"$'\t'"$out"$'\t'"$full"  # $full: untruncated reason, so the 300-char display cap never merges distinct escalations; $out: a terminal escalation (n1-start hint) is never swallowed by an earlier attach-hint one
                        if [ -n "$relayed" ] && grep -qxF -- "$key" <<<"$relayed"; then continue; fi
                        relayed=$(awk -F'\t' -v t="$t" '$1 != t' <<<"$relayed"; printf '%s' "$key")
                        _n1_queue_watch_flush
                        # N1-55: a child in ask-mode mirrors its full question to .question-<ticket>.json.
                        # qrender is shared with the N1-60 fallback below so a packed-JSON reason
                        # renders identically to the live question file.
                        qrender="$_N1_QUEUE_QRENDER"
                        qbody=""
                        case "$t" in ''|*[!A-Za-z0-9_-]*) ;; *) [ -f "$dir/.question-$t.json" ] && \
                            qbody=$(jq -r "$qrender" "$dir/.question-$t.json" 2>/dev/null) ;; esac
                        # N1-74: outcome=terminal means the session is drained and stopped (finalize's
                        # stopped-path escalate): attach would reach nothing, so hint n1-start instead.
                        if [ "$out" = terminal ]; then
                            hint="; resume: n1-start $t"
                        elif [ "${s#orca:}" != "$s" ]; then
                            hint=""   # N1-622: an Orca worker is answered with --answer; attach takes a Claude session id
                        else
                            hint="${s:+; resume: $(n1_bg_cmd attach "$s")}"
                        fi
                        if [ -z "$qbody" ]; then
                            # N1-60: reason may hold the full mirrored question (packed JSON) once
                            # the question file is already gone; render it the same way, so the
                            # user still sees the full question instead of a generic wait message.
                            # SEC-4/CR-3: a real object-with-"question" check, not a '{' prefix guess.
                            qbody=$(printf '%s' "$reason" | jq -R "fromjson? | objects | select(has(\"question\")) | ($qrender)" 2>/dev/null)
                        fi
                        if [ -n "$qbody" ]; then
                            printf 'n1-queue %s: %s needs you (answer: /n1:n1-queue --answer %s "<text>"%s):\n%s\n' \
                                "$q" "$t" "$t" "$hint" "$qbody"
                        elif [ "$out" != terminal ] && [ "${s#orca:}" != "$s" ] && [[ "$t" =~ ^[A-Za-z0-9_-]+$ ]]; then
                            # N1-622: a raw Orca question (plain reason) still needs the --answer command.
                            printf 'n1-queue %s: %s needs you: %s (answer: /n1:n1-queue --answer %s "<text>")\n' \
                                "$q" "$t" "${reason:-waiting for an answer}" "$t"
                        else
                            printf 'n1-queue %s: %s needs you: %s%s\n' "$q" "$t" "${reason:-waiting for an answer}" \
                                "${hint:+ (${hint#; })}"
                        fi ;;
                    answer_delivered|unblocked)
                        relayed=$(awk -F'\t' -v t="$t" '$1 != t' <<<"$relayed")
                        if [ "$ev" = answer_delivered ]; then printf 'n1-queue %s: %s answer delivered, resuming.\n' "$q" "$t"; fi ;;
                    answered)   # N1-676 D2: answered in the worker's own session (Orca: runner cleared .ask; bg: resume without --answer)
                        relayed=$(awk -F'\t' -v t="$t" '$1 != t' <<<"$relayed")
                        printf 'n1-queue %s: %s answered in its worktree, resuming.\n' "$q" "$t" ;;
                    escalation_retracted)   # N1-422: the PR merged after a "needs you"; the question no longer applies
                        relayed=$(awk -F'\t' -v t="$t" '$1 != t' <<<"$relayed")
                        printf 'n1-queue %s: %s no longer needs you (%s).\n' "$q" "$t" "${reason:-question no longer applies}" ;;
                    ticket_comment)
                        printf 'n1-queue %s: %s has a new external ticket comment: %s\n' "$q" "$t" "$reason" ;;
                    ticket_replan)
                        printf 'n1-queue %s: %s re-planned after an external ticket change: %s\n' "$q" "$t" "$reason" ;;
                    stalled)
                        printf 'n1-queue %s: %s may be stalled (%s)\n' "$q" "$t" "$reason" ;;
                    worker_stopped)
                        # N1-393: only an errored stop needs a human; finished/other stop reasons stay silent.
                        case "$reason" in 'stopped (errored)'*)
                            printf 'n1-queue %s: %s worker stopped, needs attention (%s)\n' "$q" "$t" "$reason" ;; esac ;;
                    worker_owed)   # N1-478: the worker ended its turn after its PR without CI watch or finish; N1-760: with its reason
                        printf 'n1-queue %s: %s worker ended its turn after the PR without finishing%s; resume: n1-start %s\n' "$q" "$t" "${reason:+ ($reason)}" "$t" ;;
                    slot_held)     # N1-478: owed workers alone keep pending rows from starting
                        printf 'n1-queue %s: %s still hold the slot after their PR; %s\n' "$q" "$t" "$reason" ;;
                    ticket_finished)
                        printf 'n1-queue %s: %s finished: %s%s%s\n' "$q" "$t" "$out" "${pr:+ $pr}" "${reason:+ ($reason)}" ;;
                    ticket_add_rejected)   # N1-617: an --add reported as queued was dropped by the runner
                        printf 'n1-queue %s: add of %s was dropped (%s)\n' "$q" "$t" "$reason" ;;
                    final_pr_merge)   # N1-708: the jq filter passes outcome waits only; merged stays silent
                        _n1_queue_final_wait_text "$dir" "$t" "$pr" "$reason" ;;
                    halted|queue_done)
                        [ "$ev" = halted ] && ev=halted || ev=finished
                        printf 'n1-queue %s: %s%s. Watch ended.\n' "$q" "$ev" "${reason:+: $reason}"
                        rm -f "$cursor"; return 0 ;;
                esac
            done < <(awk -v s="$seen" -v e="$total" 'NR > e { exit } NR > s { print NR "\t" $0 }' "$events" | jq -rR --arg run "$run" '
                index("\t") as $i | .[:$i] as $n | .[$i + 1:]
                | fromjson? | objects | select(.run_id == $run)
                | select(.event == "escalated" or .event == "answer_delivered" or .event == "unblocked" or .event == "answered" or .event == "escalation_retracted" or .event == "ticket_comment" or .event == "ticket_replan" or .event == "stalled" or .event == "worker_stopped" or .event == "worker_owed" or .event == "slot_held" or .event == "ticket_finished" or .event == "halted" or .event == "queue_done" or .event == "ticket_add_rejected" or (.event == "final_pr_merge" and .outcome == "waits"))
                | ('"$_N1_QUEUE_FIELDS_JQ"') + [$n]
                | join("\u001f")' 2>/dev/null)
            seen="$total"; replay_to=""
        fi
        if [ "${#H_T[@]}" -gt 0 ] && hs=$(date -d "$H_TS" +%s 2>/dev/null) && [ $(( $(date +%s) - hs )) -ge 14400 ]; then
            _n1_queue_watch_flush
        fi
        if [ "$alive" = 0 ]; then
            _n1_queue_watch_flush
            printf 'n1-queue %s: runner (pid %s) is gone without a finish or halt event. Watch ended.\n' "$q" "$pid"
            rm -f "$cursor"; return 0
        fi
        if [ -n "$anchor" ]; then printf '%s\n%s\n' "$seen" "$anchor"; else printf '%s\n' "$seen"; fi > "$cursor" 2>/dev/null
        sleep "${poll:-30}"
    done
}

n1_fmt_elapsed() {
    # Usage: n1_fmt_elapsed <seconds> — "<1m" | "Nm" | "NhMm". Empty/non-numeric prints nothing.
    local s="$1"
    case "$s" in ''|*[!0-9]*) return 0 ;; esac
    if [ "$s" -lt 60 ]; then
        printf '<1m'
    elif [ "$s" -lt 3600 ]; then
        printf '%dm' "$((s / 60))"
    else
        printf '%dh%dm' "$((s / 3600))" "$(((s % 3600) / 60))"
    fi
}

n1_queue_status_table() {
    # Usage: n1_queue_status_table <queue.md> <events.jsonl>
    # Prints one tab-separated row per Plan row: Ticket State Step Elapsed Cost PR Attach Cleanup.
    # Live-overrides State for in-progress/awaiting-human rows from
    # `claude agents --json --all` via n1_queue_bg_state (same missing/failed degradation
    # it already applies; no second failure path).
    # N1-333: with step run and a dead runner pid (also after SIGKILL) an in-progress row reads runner-gone;
    # awaiting-human rows keep their state (--answer works without a runner).
    local file="$1" events="$2" agents_json now gone="" qd; qd=$(dirname "$1")
    agents_json=$(bash -c "$(n1_bg_cmd agents)" 2>/dev/null)
    now=$(date +%s)
    n1_queue_interrupted "$file" && gone=1
    local added; added=$(jq -r 'select(.event == "ticket_added") | .ticket' "$events" 2>/dev/null)   # N1-617

    while IFS=$'\t' read -r num ticket repo n1h model status; do
        local state="$status" step="" elapsed="" cost="—" pr="" attach="" sid
        case "$status" in
            in-progress|awaiting-human)
                sid=$(n1_queue_session_id "$file" "$ticket")
                if [ -n "$sid" ] && [ "${sid#orca:}" = "$sid" ]; then  # N1-225: Orca rows keep their Plan status
                    local bgs; bgs=$(n1_queue_bg_state "$agents_json" "$sid")
                    case "$bgs" in
                        working) state=in-progress ;;
                        blocked) state=awaiting-human ;;
                        missing|failed) state="$bgs" ;;
                        done) : ;;  # runner hasn't finalized yet; keep the Plan status as-is
                    esac
                fi
                [ -n "$gone" ] && [ "$state" = in-progress ] && state=runner-gone
                step=$(n1_read_frontmatter "$n1h/memory/$ticket/overview.md" current_step)
                [ -n "$step" ] || step=$(n1_read_frontmatter "$n1h/memory/$ticket/overview.md" step)
                local started; started=$(n1_queue_session_started "$file" "$ticket")
                if [ -n "$started" ]; then
                    local started_epoch
                    started_epoch=$(date -u -d "$started" +%s 2>/dev/null || date -j -f "%Y-%m-%dT%H:%M:%SZ" "$started" +%s 2>/dev/null || echo 0)
                    [ "$started_epoch" -gt 0 ] && elapsed=$(n1_fmt_elapsed "$((now - started_epoch))")
                fi
                if [ "$state" = awaiting-human ] && [ -n "$sid" ]; then
                    case "$sid" in
                        orca:*) attach="/n1:n1-queue --answer $ticket \"<text>\"" ;;   # N1-622: not a Claude session
                        *) attach=$(n1_bg_cmd attach "$sid") ;;
                    esac
                fi
                ;;
            pr|no-pr|failed|deferred|escalated|stopped)
                local dur; dur=$(_n1_queue_event_duration "$events" "$ticket")
                [ -n "$dur" ] && elapsed=$(n1_fmt_elapsed "$dur")
                # N1-268: the Runs Outcome is the only place a merge is recorded (Plan status stays pr).
                case "$status" in pr|failed|stopped) [ "$(_n1_queue_run_outcome "$file" "$ticket")" = merged ] && state=merged ;; esac
                if [ "$status" = pr ]; then
                    pr=$(n1_queue_child_pr_url "$n1h/memory/$ticket/overview.md")
                    [ -n "$pr" ] || pr=$(_n1_queue_run_pr "$file" "$ticket")
                    # N1-760: worker ended its turn after the PR and the runner handed the row to a human (worker_owed)
                    if [ "$state" = pr ] && [ -s "$qd/.owed-reason-$ticket" ]; then
                        state=owed; step=$(head -n1 "$qd/.owed-reason-$ticket"); attach="/n1:n1-start $ticket"
                    fi
                else
                    step=$(n1_read_frontmatter "$n1h/memory/$ticket/overview.md" step)
                    [ "$step" = escalated ] && step=$(_n1_queue_escalated_step "$n1h/memory/$ticket/overview.md")
                fi
                ;;
            held)   # N1-760: what a held row waits on; (owed) when that blocker was handed to a human
                local b; b=$(n1_queue_blocker_of "$file" "$num")
                [ -n "$b" ] && step="waits on $b$([ -s "$qd/.owed-reason-$b" ] && echo ' (owed)')"
                ;;
            skip)   # N1-760: after the bounded wait the runner expires held rows to skip "blocked by <ID> (not merged)"; keep that visible
                local sr; sr=$(n1_queue_row_reason "$file" "$num")
                case "$sr" in "blocked by "*) step="$sr" ;; esac
                ;;
        esac
        local cln; cln=$(sed -n 's/^- \*\*Cleanup:\*\* //p' "$n1h/memory/$ticket/overview.md" 2>/dev/null | head -1)
        local tk="$ticket"; grep -qxF -- "$ticket" <<< "$added" && tk="$ticket (added)"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$tk" "$state" "$step" "$elapsed" "$cost" "$pr" "$attach" "$(_n1_queue_sanitize_cell "$cln")"
    done < <(awk -F'|' '{ for (i = 1; i <= NF; i++) gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i) } $2 ~ /^[0-9]+$/ && NF >= 9 { printf "%s\t%s\t%s\t%s\t%s\t%s\n", $2, $3, $5, $6, $7, $8 }' "$file")
}

n1_queue_beacon_lines() {
    # Usage: n1_queue_beacon_lines <queue.md> — N1-315: "<ticket>\t<phase>\t<age>\t<stalled?|>" per in-progress row
    # with a worker progress beacon (<queue-dir>/.hb-<ticket> = "<epoch>\t<phase>", written by the runner;
    # .stall-<ticket> = the runner flagged it). Prints nothing when no row has a beacon.
    local d now num t at ph
    d=$(dirname "$1"); now=$(date +%s)
    while IFS=$'\t' read -r num t _ _ _ _; do
        at=""; ph=""
        IFS=$'\t' read -r at ph 2>/dev/null < "$d/.hb-$t" || true
        case "$at" in ''|*[!0-9]*)
            # Never beaconed: a stall-flagged row still shows, aged from the launch lock like the runner does.
            [ -e "$d/.stall-$t" ] || continue
            at=$(stat -c %Y "$d/.launch-$num" 2>/dev/null || stat -f %m "$d/.launch-$num" 2>/dev/null) || continue
            case "$at" in ''|*[!0-9]*) continue ;; esac
            ph="" ;; esac
        printf '%s\t%s\t%s\t%s\n' "$t" "${ph:-unknown}" "$(n1_fmt_elapsed "$((now - at))")" "$([ -e "$d/.stall-$t" ] && echo 'stalled?')"
    done < <(n1_queue_pending_rows "$1" 'in-progress')
}

_n1_queue_escalated_step() {
    # Usage: _n1_queue_escalated_step <overview.md> — step name from the last
    # "- [headless] <step>: ..." line in the ## Escalations section, falling
    # back to "escalated" when none is found (frontmatter step is overwritten
    # to "escalated" by the headless escalation, losing the original step).
    local file="$1" step
    [ -f "$file" ] || { echo escalated; return 0; }
    step=$(awk '
        /^## Escalations/ { f = 1; next }
        /^## / { f = 0 }
        f && /^- \[headless\] [^:]+:/ {
            line = $0
            sub(/^- \[headless\] /, "", line)
            sub(/:.*/, "", line)
            last = line
        }
        END { print last }' "$file")
    [ -n "$step" ] && echo "$step" || echo escalated
}

_n1_queue_run_pr() {
    # Usage: _n1_queue_run_pr <queue.md> <ticket> — PR cell of the ticket's last Runs row.
    awk -F'|' -v tk="$2" '
        /^## Runs/ { f = 1; next }
        f {
            t = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", t)
            if (t == tk) { p = $6; gsub(/^[[:space:]]+|[[:space:]]+$/, "", p); pr = p }
        }
        END { print pr }' "$1"
}

_n1_queue_run_outcome() {
    # Usage: _n1_queue_run_outcome <queue.md> <ticket> — Outcome cell of the ticket's last Runs row (N1-268).
    awk -F'|' -v tk="$2" '/^## Runs/ { r = 1; next } /^## / { r = 0 }
        r && index($0, "| " tk " |") == 1 { o = $5 }
        END { gsub(/^[[:space:]]+|[[:space:]]+$/, "", o); print o }' "$1"
}

n1_queue_runs_outcome() {
    # Usage: n1_queue_runs_outcome <queue.md> <ticket> <outcome> [pr-url] — N1-268: set the Outcome (and, when given,
    # the PR) cell of the ticket's last Runs row. The one writer for merged/stopped (runner chain, settle, --stop,
    # --status reconcile). Callers pass a PR URL only after n1_queue_pr_state answered MERGED (shape-checked).
    # Non-zero (file untouched) when the ticket has no Runs row: reconcile must not record a merge it could not store.
    local tmp; tmp=$(mktemp "$1.XXXXXX") || return 1
    awk -v tk="$2" -v oc="$3" -v pr="${4:-}" '
    { lines[NR] = $0; n = NR }
    /^## Runs/ { rs = NR }
    END {
        for (i = n; rs && i > rs; i--) if (index(lines[i], "| " tk " |") > 0) {
            split(lines[i], c, "|"); c[5] = " " oc " "; if (pr != "") c[6] = " " pr " "; out = ""
            for (j = 1; j <= 7; j++) out = out c[j] "|"
            lines[i] = out; hit = 1; break
        }
        for (i = 1; i <= n; i++) print lines[i]
        exit hit ? 0 : 1
    }' "$1" > "$tmp" && mv "$tmp" "$1" || { rm -f "$tmp"; return 1; }
}

n1_queue_attested_pr() {
    # Usage: n1_queue_attested_pr <queue.md> <ticket> <n1-home> — N1-268: the PR URL to trust for a merge record.
    # overview.md pr_url only when finalize stamped it for this queue run (queue_run_id == the queue's run_id: ticket
    # memory outlives runs and a child writes its own overview.md), else the Runs PR cell.
    local rid ov="$3/memory/$2/overview.md" url=""
    rid=$(n1_read_frontmatter "$1" run_id)
    [ -n "$rid" ] && [ "$(n1_read_frontmatter "$ov" queue_run_id 2>/dev/null)" = "$rid" ] && url=$(n1_queue_child_pr_url "$ov")
    [ -n "$url" ] || url=$(_n1_queue_run_pr "$1" "$2")
    printf '%s\n' "$url"
}

n1_queue_reconcile() {
    # Usage: n1_queue_reconcile <queue.md> [force] — N1-268, --status: with no live runner (a live one records merges itself
    # on settle), a pr/failed/stopped row whose PR merged since gets Runs Outcome merged, Plan status pr and one
    # ticket_finished outcome=merged event. PR URL: overview.md pr_url only when finalize stamped it for this queue run
    # (queue_run_id == the queue's run_id: ticket memory outlives runs, so an older run's merged PR must not count),
    # else the Runs PR cell (overview.md final_outcome never says merged). Never merges, chains or releases tags; an
    # unreadable PR state, or a ticket without a Runs row, leaves the row.
    # N1-609 (--run § Re-read): a row whose repo has a ## Story Branches branch counts only when its PR is MERGED into
    # that branch (one n1_queue_pr_view read, the story_merge check); a duplicate Story Branches heading skips the row.
    # N1-481: `force` skips the live-runner check; only the runner's own Done section passes it (its pid is still set).
    # N1-616 SEC-1: <expected-branch> (3rd arg, n1_queue_final_landed passes the final PR's headRefName) additionally
    # requires the repo's Story Branches branch to equal it and skips a PR URL claimed by more than one Plan row.
    # Codex: <final-merged-at> (4th arg) is the final PR's mergedAt when it already merged; a child then counts only if
    # its own mergedAt is known and not later (a child merged into the retained queue branch afterwards is not in it).
    # N1-638: a failed/stopped row with no attested URL takes its URL from n1_queue_child_merged_pr (start = Runs Started);
    # SEC-1/CR-1: with <expected-branch> the duplicate-claim guard runs over those resolved URLs too.
    # N1-624 SEC-1: a merged PR counts only when n1_queue_pr_owned binds it to the ticket (head <ticket> or */<ticket>,
    # URL not already recorded merged on another ticket's Runs row).
    local q="$1" want="${3:-}" fm="${4:-}" cm evf qid rid num ticket repo n1h model status url sb pst pbase dup="" u all=""
    local -A res=()
    if [ "${2:-}" != force ] && n1_queue_runner_alive "$(n1_read_frontmatter "$q" pid)" "$q"; then return 0; fi
    evf="$(dirname "$q")/events.jsonl"; qid=$(n1_read_frontmatter "$q" queue_id); rid=$(n1_read_frontmatter "$q" run_id)
    if [ -n "$want" ]; then
        while IFS=$'\t' read -r -u 4 _ ticket repo n1h _ status; do
            u=$(n1_queue_attested_pr "$q" "$ticket" "$n1h")
            case "$u:$status" in :failed|:stopped) u=$(n1_queue_child_merged_pr "$ticket" "$n1h" "$repo" "$(n1_queue_started_epoch "$q" "$ticket")" "$q") ;; esac
            res[$ticket]=$u; all+="$u"$'\n'
        done 4< <(n1_queue_pending_rows "$q" '.*')
        dup=$(sort <<< "$all" | uniq -d)
    fi
    while IFS=$'\t' read -r -u 3 num ticket repo n1h model status; do
        [ "$(_n1_queue_run_outcome "$q" "$ticket")" = merged ] && continue
        sb=$(n1_queue_story_branch_get "$q" "$repo") || continue
        [ -z "$want" ] || [ "$sb" = "$want" ] || continue
        url=$(n1_queue_attested_pr "$q" "$ticket" "$n1h")
        # N1-638: a worker that stopped without reporting recorded no URL; look its merged PR up (same repo, merged after Started).
        case "$url:$status" in
            :failed|:stopped) if [ -n "${res[$ticket]+x}" ]; then url="${res[$ticket]}"; else url=$(n1_queue_child_merged_pr "$ticket" "$n1h" "$repo" "$(n1_queue_started_epoch "$q" "$ticket")" "$q"); fi ;;
        esac
        [ -z "$want" ] || ! grep -qxF -- "$url" <<< "$dup" || continue
        if [ -n "$sb" ]; then
            IFS=$'\t' read -r pst pbase _ <<< "$(n1_queue_pr_view "$url")"
            [ "$pst" = MERGED ] && [ "$pbase" = "$sb" ] || continue
        else
            [ "$(n1_queue_pr_state "$url")" = MERGED ] || continue
        fi
        if [ -n "$fm" ]; then
            cm=$(timeout 30 gh pr view --json mergedAt -q .mergedAt -- "$url" </dev/null 2>/dev/null) || cm=""
            [ -n "$cm" ] && [[ ! "$cm" > "$fm" ]] || continue
        fi
        n1_queue_pr_in_repo "$url" "$repo" "$q" || continue   # SEC-1: a merged PR of another repo never counts
        n1_queue_pr_owned "$q" "$ticket" "$url" || continue   # N1-624: nor another ticket's PR in this repo
        n1_queue_runs_outcome "$q" "$ticket" merged "$url" || continue
        [ "$status" = pr ] || n1_queue_row_status "$q" "$num" pr
        n1_queue_merged_event "$evf" "$qid" "$rid" "$ticket" pr="$url"
        printf 'reconciled: %s merged\n' "$ticket"
    done 3< <(n1_queue_pending_rows "$q" 'pr|failed|stopped')
}

n1_queue_pr_resume_rows() {
    # Usage: n1_queue_pr_resume_rows <queue.md> — N1-609 (--run § Re-read LEFT): pr Plan rows (n1_queue_pending_rows
    # lines) a relaunched runner can still land: the repo has a ## Story Branches branch, the Runs Outcome is not
    # merged, and no .chained-<ticket> marker sits next to queue.md. A retryable story_merge refusal removes the marker;
    # a final refusal or a recorded merge writes it. Rows whose Reason is a runner-side dead end (child-escalated, story-branch-invalid, child-stop-failed, marker-write-failed, finish-child-busy) and a ticket cell that is not a key are skipped. Tag rows (no story branch) never qualify, so --run does not relaunch
    # for them. A duplicate Story Branches heading fails closed (row not listed). Reads queue.md only (no gh).
    local q="$1" d line num t repo sb
    d=$(dirname "$q")
    while IFS= read -r line; do
        IFS=$'\t' read -r num t repo _ <<< "$line"
        [ -n "$num" ] || continue
        sb=$(n1_queue_story_branch_get "$q" "$repo") && [ -n "$sb" ] || continue
        [ "$(_n1_queue_run_outcome "$q" "$t")" = merged ] && continue
        case "$t" in ''|*[!A-Za-z0-9_-]*) continue ;; esac   # SEC-2: same key check as chain_finish
        [ -e "$d/.chained-$t" ] && continue
        # CR-1: reasons the runner cannot act on (it returns without a marker): a relaunch would do nothing.
        case "$(n1_queue_row_reason "$q" "$num")" in
            finish:child-escalated|finish:story-branch-invalid|finish:child-stop-failed|finish:marker-write-failed|finish:finish-child-busy) continue ;;
        esac
        printf '%s\n' "$line"
    done <<< "$(n1_queue_pending_rows "$q" pr)"
}

_n1_queue_event_duration() {
    # Usage: _n1_queue_event_duration <events.jsonl> <ticket> — last ticket_finished duration_s.
    local file="$1" ticket="$2"
    [ -f "$file" ] || return 0
    jq -nr --arg t "$ticket" '[inputs | objects | select(.event == "ticket_finished" and .ticket == $t) | .duration_s // empty] | last // empty' "$file" 2>/dev/null
}

n1_queue_session_started() {
    # Usage: n1_queue_session_started <queue.md> <ticket> — Started cell of the ticket's last Runs row.
    awk -F'|' -v tk="$2" '
        /^## Runs/ { f = 1; next }
        f {
            t = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", t)
            if (t == tk) { s = $3; gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); ts = s }
        }
        END { print ts }' "$1"
}

n1_queue_started_epoch() {
    # Usage: n1_queue_started_epoch <queue.md> <ticket> — N1-638: the ticket's last Runs Started cell as epoch seconds,
    # or nothing (no row, unparseable). The start gate for n1_queue_child_merged_pr when the runner lost STARTED_AT
    # (restart) and in reconcile.
    local s; s=$(n1_queue_session_started "$1" "$2")
    [ -n "$s" ] || return 0
    date -u -d "$s" +%s 2>/dev/null || date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$s" +%s 2>/dev/null || true
}

n1_story_convert_decision() {
    # Usage: n1_story_convert_decision <children: has|none|unknown> <tracker_mcp>
    # N1-119: action for a Story at n1-start intake. Prints story | convert | single:no-jc-mcp.
    # Anything but children=none keeps the Story: a failed child search never converts. N1-754: any configured server is jc-mcp.
    [ "$1" = "none" ] || { printf 'story'; return 0; }
    [ -n "$2" ] && printf 'convert' || printf 'single:no-jc-mcp'
}

# --- N1-440: interactive plan ids and the per-session planning pointer ---------------------------
n1_queue_new_id() {
    # Usage: n1_queue_new_id <base> — unique queue id "<base cut to 40>-<UTC yyyymmddThhmmssZ>" for one
    # interactive plan. Creates $N1_HOME/queue/<id> atomically (mkdir without -p on the leaf; one retry
    # with -$RANDOM on collision) and prints the id. rc 1 on a bad base or a second collision.
    local base="${1:-}" home id
    [[ "$base" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
    home=$(n1_home) && [ -n "$home" ] || return 1
    mkdir -p "$home/queue" || return 1
    id="${base:0:40}-$(date -u +%Y%m%dT%H%M%SZ)"
    if ! mkdir "$home/queue/$id" 2>/dev/null; then
        id="$id-$RANDOM"
        mkdir "$home/queue/$id" 2>/dev/null || return 1
    fi
    printf '%s\n' "$id"
}

_n1_queue_plan_file() {
    # $N1_HOME/queue-plan.<sid>.json; no or unsafe session id -> rc 1 (no unkeyed fallback).
    local home sid
    type n1_session_id >/dev/null 2>&1 || return 1
    sid=$(n1_session_id)
    [[ "$sid" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
    home=$(n1_home) && [ -n "$home" ] || return 1
    printf '%s/queue-plan.%s.json' "$home" "$sid"
}

_n1_queue_plan_valid() { # <queue-id> <step> <mode>
    [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
    case "${2:-}" in intake|preview|plan-resolve|saved) ;; *) return 1 ;; esac
    case "${3:-}" in list|tag|story) ;; *) return 1 ;; esac
}

n1_queue_plan_state() {
    # Usage: n1_queue_plan_state write <queue-id> <step> <mode> <source> | step <step> | read | clear
    # Active n1-queue plan of this session, read by hooks/session-start.sh (compact) and hooks/pre-compact.sh.
    # read prints "<queue-id>\t<step>\t<mode>\t<source>" after validation, else rc 1.
    local f id step mode src
    f=$(_n1_queue_plan_file) || return 1
    case "${1:-}" in
        write)
            id="${2:-}" step="${3:-}" mode="${4:-}"
            _n1_queue_plan_valid "$id" "$step" "$mode" || return 1
            src=$(printf '%s' "${5:-}" | LC_ALL=C tr -cd 'A-Za-z0-9._:, -')
            jq -cn --arg i "$id" --arg s "$step" --arg m "$mode" --arg o "$src" \
                '{queueId:$i,step:$s,mode:$m,source:$o}' > "$f" ;;
        step)
            IFS=$'\t' read -r id step mode src <<<"$(n1_queue_plan_state read)"
            n1_queue_plan_state write "$id" "${2:-}" "$mode" "$src" ;;
        read)
            [ -f "$f" ] || return 1
            id=$(jq -r '.queueId // empty | strings' "$f" 2>/dev/null) || return 1
            step=$(jq -r '.step // empty | strings' "$f" 2>/dev/null) || return 1
            mode=$(jq -r '.mode // empty | strings' "$f" 2>/dev/null) || return 1
            src=$(jq -r '.source // empty | strings' "$f" 2>/dev/null | LC_ALL=C tr -cd 'A-Za-z0-9._:, -')
            _n1_queue_plan_valid "$id" "$step" "$mode" || return 1
            printf '%s\t%s\t%s\t%s\n' "$id" "$step" "$mode" "$src" ;;
        clear) rm -f "$f" ;;
        *) return 1 ;;
    esac
}

n1_queue_plan_unstarted() {
    # Usage: n1_queue_plan_unstarted <queue-dir> — N1-524: rc 0 only for a saved plan that never started: queue.md
    # present (not a symlink), frontmatter step: planned with no run_id/pid, every Plan row pending|held|skip, no
    # ## Runs data row, no .unattended-claim. queue.md is child-writable (SEC-3), so any doubt is rc 1 (fail closed).
    # Optional 2nd arg `claimed`: the caller already holds .unattended-claim (N1-524 discard), so skip the absence test.
    local dir="$1" q="$1/queue.md" num t repo n1h model st rows
    [ -f "$q" ] && [ ! -L "$q" ] || return 1
    [ "${2:-}" = claimed ] || [ ! -e "$dir/.unattended-claim" ] || return 1
    [ "$(n1_read_frontmatter "$q" step)" = planned ] || return 1
    [ -z "$(n1_read_frontmatter "$q" run_id)" ] && [ -z "$(n1_read_frontmatter "$q" pid)" ] || return 1
    # An empty row list (unparseable file, no Plan section) is not "unstarted": fail closed.
    rows=$(n1_queue_pending_rows "$q" '.*') && [ -n "$rows" ] || return 1
    while IFS=$'\t' read -r num t repo n1h model st; do
        case "$st" in pending|held|skip) ;; *) return 1 ;; esac
    done <<<"$rows"
    awk '/^## /{ r = ($0 ~ /^## Runs/) }
        r && /^\|/ && !/^\|[[:space:]]*Ticket[[:space:]]*\|/ && !/^\|[-:| ]+$/ { n++ }
        END { exit n > 0 }' "$q"
}

n1_queue_plan_discard() {
    # Usage: n1_queue_plan_discard <queue-id> [saved] — Cancel / --dry-run: clear this session's planning pointer and
    # remove a planning-only queue dir (no queue.md, no unattended claim). With `saved` (N1-524, --discard) a dir that
    # holds queue.md is removed only when n1_queue_plan_unstarted passes. rc 1 when the dir is kept.
    local id="${1:-}" mode="${2:-}" home dir
    n1_queue_plan_state clear 2>/dev/null || true
    [[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
    home=$(n1_home) && [ -n "$home" ] || return 1
    dir="$home/queue/$id"
    [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
    if [ "$mode" = saved ]; then
        # N1-524: hold the unattended claim (atomic mkdir) from check
        # to removal, so a trigger cannot start the plan in between. A pre-existing claim means refuse (fail closed).
        mkdir "$dir/.unattended-claim" 2>/dev/null || return 1
        n1_queue_plan_unstarted "$dir" claimed || { rmdir "$dir/.unattended-claim" 2>/dev/null; return 1; }
    elif [ -e "$dir/queue.md" ] || [ -e "$dir/.unattended-claim" ]; then return 1; fi
    rm -rf -- "$dir"
}
