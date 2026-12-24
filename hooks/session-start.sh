#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/config.sh"
source "${SCRIPT_DIR}/../lib/frontmatter.sh"

INPUT=$(cat)
# The SessionStart reason is sent as `source` (startup|resume|clear|compact).
TRIGGER=$(printf '%s' "$INPUT" | n1_hook_field source)
HOOK_CWD=$(printf '%s' "$INPUT" | n1_hook_field cwd)
N1_SESSION_ID=$(printf '%s' "$INPUT" | n1_hook_field session_id)
export N1_SESSION_ID
N1_TRANSCRIPT_PATH=$(printf '%s' "$INPUT" | n1_hook_field transcript_path)
export N1_TRANSCRIPT_PATH
AGENT_ID=$(printf '%s' "$INPUT" | n1_hook_field agent_id)   # CC 2.1.280 omits it on SessionStart; guard is forward-compatible
# N1-225: an Orca queue child carries its unattended identity in a runner-written sentinel (Orca cannot inject
# env). Persist it for this session's later Bash commands; hooks load the sentinel themselves (they do not see
# CLAUDE_ENV_FILE).
if [ -n "${CLAUDE_ENV_FILE:-}" ] && source "${SCRIPT_DIR}/../lib/orca-queue.sh" && n1_orca_child_env "${CLAUDE_PROJECT_DIR:-${HOOK_CWD:-$PWD}}" "$N1_SESSION_ID"; then
    n1_orca_child_env_exports >> "$CLAUDE_ENV_FILE" 2>/dev/null || true
    n1_orca_session_pin "$N1_SESSION_ID" 2>/dev/null || true
fi

# --- Host facts: recorded for skill preambles and injected as routing context ---
N1_HOST_NAME=$(n1_host)
N1_ROOT_DIR=$(n1_plugin_root)
N1_VERSION_STR=$(n1_plugin_version)
# Per-session facts survive separate shell calls without consulting mutable
# global host identity. The shared file below is plugin discovery only.
SESSION_FILE=$(n1_session_file 2>/dev/null || true)
if [ -n "$SESSION_FILE" ]; then
    mkdir -p "$(dirname "$SESSION_FILE")"
    printf '{"host":"%s","session_id":"%s","transcript_path":"%s","pluginRoot":"%s"}\n' \
        "$(escape_json_val "$N1_HOST_NAME")" "$(escape_json_val "$N1_SESSION_ID")" \
        "$(escape_json_val "$N1_TRANSCRIPT_PATH")" "$(escape_json_val "$N1_ROOT_DIR")" > "$SESSION_FILE"
fi
HOST_FILE=$(n1_host_file)
mkdir -p "$(dirname "$HOST_FILE")" 2>/dev/null || true
printf '{"host":"%s","pluginRoot":"%s","version":"%s"}\n' \
    "$(escape_json_val "$N1_HOST_NAME")" "$(escape_json_val "$N1_ROOT_DIR")" "$(escape_json_val "$N1_VERSION_STR")" > "$HOST_FILE" 2>/dev/null || true

# Plugin-root preamble for skill snippets: `source ~/.n1/preamble.sh` (NP-192, NP-204).
# Two generated files (not symlinked — Git Bash/MSYS `ln -s` silently deep-copies):
#   sessions/<sid>.preamble.sh — this session's own root; concurrent sessions never share it.
#   preamble.sh (next to host.json, so N1_HOST_FILE redirects keep tests isolated) — a
#     one-line trampoline whose content never varies between sessions or versions: it
#     dispatches on the session id in the shell env, so rewrites by other sessions are
#     byte-identical. No id or no file fails loudly instead of running another version.
# Never fails the hook.
ROOT_POSIX="$N1_ROOT_DIR"
if command -v cygpath >/dev/null 2>&1; then
    ROOT_POSIX=$(cygpath -u "$N1_ROOT_DIR" 2>/dev/null) || true
    [ -n "$ROOT_POSIX" ] || ROOT_POSIX=$N1_ROOT_DIR
fi
SESSIONS_DIR="${N1_STATE_DIR:-$HOME/.n1}/sessions"
if [ -n "$SESSION_FILE" ]; then
    PRE="${SESSION_FILE%.json}.preamble.sh"; PRE_TMP="${PRE}.$$.tmp"
    {
        printf 'N1_ROOT=%q\n' "$ROOT_POSIX"
        printf 'source "$N1_ROOT/lib/preamble.sh"\n'
    } > "$PRE_TMP" 2>/dev/null && mv -f "$PRE_TMP" "$PRE" 2>/dev/null || rm -f "$PRE_TMP" 2>/dev/null || true
    # Stale session facts: a live session re-touches its files on every SessionStart.
    find "$SESSIONS_DIR" -maxdepth 1 -type f \( -name '*.json' -o -name '*.preamble.sh' \) -mtime +7 -delete 2>/dev/null || true
fi
SHIM="$(dirname "$HOST_FILE")/preamble.sh"
SHIM_TMP="${SHIM}.$$.tmp"
printf 'source %q/"${N1_SESSION_ID:-${CLAUDE_CODE_SESSION_ID:?N1: no session id in env; restart the session}}.preamble.sh"\n' "$SESSIONS_DIR" \
    > "$SHIM_TMP" 2>/dev/null && mv -f "$SHIM_TMP" "$SHIM" 2>/dev/null || rm -f "$SHIM_TMP" 2>/dev/null || true

HOST_BLOCK="N1 PLUGIN ROOT: ${N1_ROOT_DIR}

HOST ROUTING (authoritative for how N1 skills reach Claude Code):
- Dispatch persona <name>: Agent tool with subagent_type \"n1:<name>\", prompt, model from n1_resolve_agent (first tab-separated field). Dispatch is asynchronous: the call returns 'launched' and the result arrives later as a task notification. Orchestrator: follow Wait Contract. A subagent that dispatches a persona must not return or move on until that persona's final result is in hand: end a turn only while that persona is still running, and after an interim notice (it is waiting on its own background work) resume it before ending the turn. Fix loops: dispatch a fresh persona per cycle.
- Resume subagent <id> (host message mechanism): SendMessage tool (load via ToolSearch if deferred); it also resumes a finished subagent in the background.
- Stream a watch <command> (each output line reaches this session as it is printed): Monitor tool (load via ToolSearch if deferred; it requires both command and description) with that command. Monitor ends at its deadline (5 min default, 30 min max): on the deadline notice, start the identical command again.
- Run in the background <command> (nothing is shown until it exits; its exit and output then reach this session as a notice; it ends with the session): Bash tool with run_in_background true and that command.
- Dispatch a general-purpose subagent: Agent tool with subagent_type \"general-purpose\".
- never use subagent_type \"fork\". All dispatches use typed personas or general-purpose subagents with fresh context.
- Ask the user: AskUserQuestion tool (max 4 questions per call).
- Load the tool if deferred: ToolSearch with select:<tool>.
- Invoke skill <x>: Skill tool with n1:<x>.
- Write a file with the file-write mechanism: Write tool, never a shell redirect, heredoc, cp, cat, printf or tee for model, reviewer or untrusted text. Definition and its one exception: ${N1_ROOT_DIR}/references/file-write-mechanism.md.
- <N1_ROOT> in skill text means the N1 PLUGIN ROOT above.
- A bare \`procedures/...\` or \`steps/...\` path in skill text is relative to that skill's directory \`<N1_ROOT>/skills/<skill>/\`, never to \`<N1_ROOT>\`.
- Shell variables do not persist across Bash calls: run \`source ~/.n1/preamble.sh\` and any check of its variables in ONE call; never pipe the preamble.
N1 RUN IDENTITY: export N1_SESSION_ID=${N1_SESSION_ID}. Carry it into each helper shell. Session facts: ${SESSION_FILE:-unavailable}.
COMMIT ATTRIBUTION: The harness attribution reminder (e.g. a Co-Authored-By trailer) yields to user instructions (any CLAUDE.md, global or project, or memory rule). If they forbid or change it, never pass it into a persona prompt and never apply it to your own commits.
PR BODY RECONCILE: after you push to an already-open PR outside an N1 skill run, follow ${N1_ROOT_DIR}/references/reconcile-pr-body.md with ADHOC=1 so the PR description matches the new diff.
TICKET CREATION: when you create a tracker ticket outside n1-ticket (free-form request, n1-run, ad hoc), pick the type per ${N1_ROOT_DIR}/references/ticket-scope.md section Free-form creation (Task for atomic single-repo work, Bug for defects, Story or Epic only when the user names or confirms it); a user-named type wins; apply the TICKET TAGGING line of this context, if present, to the same create call; when filing two or more tickets, follow ${N1_ROOT_DIR}/references/freeform-ticket-filing.md section File."

CONFIG_FILE=$(n1_config_file)

if [ ! -f "$CONFIG_FILE" ]; then
    context="N1 plugin is available but not configured for this project. Run /n1:n1-init to set up.

${HOST_BLOCK}"
    escaped_context=$(escape_json_val "$context")
    cat <<EOF
{
  "hookSpecificOutput": {
    "hookEventName": "SessionStart",
    "additionalContext": "${escaped_context}"
  }
}
EOF
    exit 0
fi

# N1-486: close runs whose session ended without finalize. resume/clear too: a live owner's
# lock is skipped by its pointer pid, and resume is where the previous claude process is gone.
source "${SCRIPT_DIR}/../lib/telemetry.sh"
n1_memory_dir=$(n1_home)
case "${TRIGGER:-}" in startup|resume|clear)
    [ -z "$n1_memory_dir" ] || n1_merge_pending "${n1_memory_dir}/memory" 2>/dev/null || true ;;
esac
if [ "${TRIGGER:-}" = startup ] && [ -n "$n1_memory_dir" ]; then
    find "$n1_memory_dir" -maxdepth 1 -type f -name 'queue-plan.*.json' -mtime +2 -delete 2>/dev/null || true   # N1-440: plans abandoned mid-way
fi

# --- Orchestrator state recovery on compaction ---
N1_COMPACT_STATE=""
if [ "${TRIGGER:-}" = "compact" ] && [ -z "$AGENT_ID" ]; then
    n1_root=$(n1_home)
    ar_file=$(n1_active_run_file 2>/dev/null || true)   # this session's pointer (NP-206)
    if [ -n "$ar_file" ] && [ -f "$ar_file" ]; then
        ar_ticket=""
        ar_run_id=""
        ar_worktree=""
        ar_branch=""
        if command -v jq >/dev/null 2>&1; then
            ar_ticket=$(jq -r '.ticketId // empty' "$ar_file" 2>/dev/null || true)
            ar_run_id=$(jq -r '.runId // empty' "$ar_file" 2>/dev/null || true)
            ar_worktree=$(jq -r '.worktreePath // empty' "$ar_file" 2>/dev/null || true)
            ar_branch=$(jq -r '.branch // empty' "$ar_file" 2>/dev/null || true)
        else
            ar_ticket=$(grep -o '"ticketId"[[:space:]]*:[[:space:]]*"[^"]*"' "$ar_file" | sed 's/.*:[[:space:]]*"//' | sed 's/"$//' || true)
            ar_run_id=$(grep -o '"runId"[[:space:]]*:[[:space:]]*"[^"]*"' "$ar_file" | sed 's/.*:[[:space:]]*"//' | sed 's/"$//' || true)
            ar_worktree=$(grep -o '"worktreePath"[[:space:]]*:[[:space:]]*"[^"]*"' "$ar_file" | sed 's/.*:[[:space:]]*"//' | sed 's/"$//' || true)
            ar_branch=$(grep -o '"branch"[[:space:]]*:[[:space:]]*"[^"]*"' "$ar_file" | sed 's/.*:[[:space:]]*"//' | sed 's/"$//' || true)
        fi

        if [ -n "$ar_ticket" ] && [ "$ar_run_id" != n1-finish ] && [ "$ar_run_id" != n1-review ]; then   # n1-finish/n1-review marker, not an n1-start run
            ov_file="${n1_root}/memory/${ar_ticket}/overview.md"
            ov_step=""
            ov_type=""
            ov_qa_fix=""
            ov_review_fix=""
            ov_clean_passes=""
            ov_lt_fix=""
            ov_ci_fix=""
            if [ -f "$ov_file" ]; then
                ov_step=$(n1_read_frontmatter "$ov_file" "step")
                ov_type=$(n1_read_frontmatter "$ov_file" "type")
                ov_qa_fix=$(n1_read_frontmatter "$ov_file" "qa_fix_cycle")
                ov_review_fix=$(n1_read_frontmatter "$ov_file" "review_fix_cycle")
                ov_clean_passes=$(n1_read_frontmatter "$ov_file" "clean_passes")
                ov_lt_fix=$(n1_read_frontmatter "$ov_file" "local_test_fix_cycle")
                ov_ci_fix=$(n1_read_frontmatter "$ov_file" "ci_fix_cycle")
            fi
            ov_context=""
            if [ -f "$ov_file" ]; then
                ov_context=$(sed -n '/^## Context$/,/^## /{/^## Context$/d;/^## /d;p}' "$ov_file" | head -10 | tr '\n' ' ' | sed 's/  */ /g')
            fi
            ov_ticket_url=""
            if [ -f "$ov_file" ]; then
                ov_ticket_url=$(n1_read_frontmatter "$ov_file" "ticket_url")
            fi

            gate_local=$(n1_config_val '.localTesting.enabled' "$CONFIG_FILE")

            # N1-404: memory dir + files, newest open escalation, pending queue question file, recorded containers still
            # running. File-derived text: control chars stripped, length capped. Each value is guarded (pipefail, NP-232).
            ov_mem="${n1_root}/memory/${ar_ticket}"
            ov_files="" ov_escal="" ov_qfile="" ov_live="" ov_live_rc=0
            case "$ar_ticket" in
                *[!A-Za-z0-9_-]*) ;;   # unsafe id: no globbing/listing with it
                *)
                    ov_files=$( set +o pipefail; ls -1 "$ov_mem" 2>/dev/null | head -20 | LC_ALL=C tr -d '\000-\011\013-\037\177' | paste -sd, - ) || ov_files=""
                    ov_escal=$( source "${SCRIPT_DIR}/../lib/queue.sh" && n1_queue_escalation_text "$ov_file" last ) 2>/dev/null || ov_escal=""
                    ov_escal=$(printf '%s' "$ov_escal" | LC_ALL=C tr -d '[:cntrl:]') || ov_escal=""
                    ov_escal="${ov_escal:0:300}"
                    ov_qfile=$( set +o pipefail; ls -t "$n1_root"/queue/*/.question-"$ar_ticket".json 2>/dev/null | head -1 ) || ov_qfile=""
                    ov_live=$( source "${SCRIPT_DIR}/../lib/containers.sh" && N1_HOME="$n1_root" n1_containers_live "$ar_ticket" | paste -sd, - | sed 's/,/, /g' ) 2>/dev/null || ov_live_rc=$?
                    ;;
            esac
            [ "$ov_live_rc" -eq 0 ] || ov_live="unknown (docker unavailable)"

            N1_COMPACT_STATE="
(Scope: orchestrator session only. If you are a dispatched subagent/persona, ignore the ORCHESTRATOR STATE block below and continue your own task.)
ORCHESTRATOR STATE (orchestrator session only — restored after compaction; authoritative for the orchestrator, overrides its compacted summary):
- N1_HOME: ${n1_root}
- Active ticket: ${ar_ticket}
- Run ID: ${ar_run_id}
- Current step: ${ov_step:-unknown}
- Pipeline type: ${ov_type:-standard}
- Worktree: ${ar_worktree:-none}
- Branch: ${ar_branch:-unknown}
- Loop counters: qa_fix_cycle=${ov_qa_fix:-0}, review_fix_cycle=${ov_review_fix:-0}, clean_passes=${ov_clean_passes:-0}, local_test_fix_cycle=${ov_lt_fix:-0}, ci_fix_cycle=${ov_ci_fix:-0}
- Config gates: localTesting.enabled=${gate_local:-true}
- Task context: ${ov_context}
- Ticket URL: ${ov_ticket_url}
- Memory dir: ${ov_mem} (files: ${ov_files:-none})
- Open escalation: ${ov_escal:-none}
- Pending question file: ${ov_qfile:-none}
- Running containers (containers.tsv): ${ov_live:-none}
- IMPORTANT: Orchestrator only — use these values, not anything from the compacted conversation summary; a dispatched subagent keeps following its own task. For values not listed here, re-read overview.md and read config keys via n1_*_val helpers, never cat config.json."
        fi
    fi
fi

# N1-440: an n1-queue plan has no active-run pointer; re-inject its queue id and step (values validated by the helper).
if [ "${TRIGGER:-}" = "compact" ] && [ -z "$AGENT_ID" ] && [ -n "$n1_memory_dir" ]; then
    qp=$( source "${SCRIPT_DIR}/../lib/queue.sh" && n1_queue_plan_state read ) 2>/dev/null || qp=""
    if [ -n "$qp" ]; then
        IFS=$'\t' read -r qp_id qp_step qp_mode qp_src <<<"$qp"
        N1_COMPACT_STATE="${N1_COMPACT_STATE}
(Scope: orchestrator session only. A dispatched subagent ignores the QUEUE PLANNING STATE line below.)
QUEUE PLANNING STATE (orchestrator only): queue id ${qp_id}, step ${qp_step}, mode ${qp_mode}, source ${qp_src:-none}, dir ${n1_memory_dir}/queue/${qp_id}. Continue this n1-queue plan under this id; do not run input.md item 5 again and do not infer a selector."
    fi
fi

context="N1 is configured for this project. For task work, PR creation, and code review — always prefer N1 skills (/n1:n1-start, /n1:n1-pr, /n1:n1-review, /n1:n1-ci) over alternatives. When the user starts or requests an N1 run (/n1:n1-start, /n1:n1-pr, n1-queue), that is their explicit request to commit, push the feature branch, and create the PR — do not ask to confirm; this does not authorize merge (unless the fullAuto chain applies), release, or pushing the default branch, and all escalation, release, headless, and error gates still apply.

${HOST_BLOCK}"

# N1-841: a coordinator that dispatches n1-start with --worktree current runs it outside the ticket workspace; the
# worker then stops with worker-misplaced. Only sessions with the Orca CLI get this line.
if [ -n "${ORCA_CLI_COMMAND:-}" ]; then
    context="${context}

COORDINATOR NOTE: to run /n1:n1-start <ID> in an orchestration worker, start it with orca orchestration worker-start --worktree new-top-level --repo path:<repo> --name <ID> (or use n1-queue), never --worktree current. The worker then runs in the ticket's own workspace; a worker started elsewhere stops and escalates instead of handing off. After you have read a worker's worker_done and recorded its result (ticket Done, PR merged, or the result in your report), release it: orca orchestration worker-release --dispatch <dispatch_id>. Never release a worker that has an unanswered ask, or one the user asked to keep open (worker-release also clears worker-keep-open, so check this yourself). The dispatch id is in the worker-start receipt, or in orca orchestration worker-list --run <run_id> --json (run-show and task-list do not show it)."
fi

# N1-868: low host memory warning with releasable Orca workers. Only startup, resume, clear (compact runs synchronously,
# hooks/hooks.json). lib/orca-queue.sh is sourced at line 20 only for CLAUDE_ENV_FILE sessions, so load it here.
case "${TRIGGER:-}" in startup|resume|clear) lowmem_ok=1 ;; *) lowmem_ok="" ;; esac
if [ -n "$lowmem_ok" ] && [ -n "${ORCA_CLI_COMMAND:-}" ] \
    && { declare -F n1_orca_lowmem_line >/dev/null || source "${SCRIPT_DIR}/../lib/orca-queue.sh"; }; then
    lowmem_line=$(n1_orca_lowmem_line 2>/dev/null || true)
    if [ -n "$lowmem_line" ]; then
        context="${context}

N1 LOW MEMORY: ${lowmem_line} Tell the user in your next reply."
    fi
fi

tracker_mcp=$(n1_config_val '.tracker.mcp' "$CONFIG_FILE")
case "$tracker_mcp" in
    "") ;;
    *)
        # N1-754/N1-758: a configured server is jc-mcp; fixed jc-mcp tool list (keep in sync with references/architecture.md § Tracker Routing); no other tracker config keys are read
        tracker_tools="jcm_addComment, jcm_addIssueLink, jcm_createArticle, jcm_createIssue, jcm_createVersion, jcm_editIssue, jcm_getArticle, jcm_getCurrentUser, jcm_getIssue, jcm_getIssueChangelog, jcm_getIssueLinks, jcm_getIssues, jcm_getTransitions, jcm_listVersions, jcm_lookupUser, jcm_releaseVersion, jcm_searchIssues, jcm_transitionIssue, jcm_updateArticle"
        context="${context}

TRACKER ROUTING (from N1 config — authoritative, do not override):
- MCP server: ${tracker_mcp}
- All tracker MCP tool calls MUST use prefix: mcp__${tracker_mcp}__
- NEVER use any other MCP server for tracker operations, even if other tracker-like servers are visible in the tool list${tracker_tools:+
- Tools: ${tracker_tools}}
- Tracker tools are deferred: load each schema with ToolSearch select:<tool> before its first call; never guess argument names.
- jc-mcp arguments: getIssue and getTransitions take issueKey; addComment takes issueKey and body; editIssue takes issueKey plus fields or update (assignee goes in fields.assignee); never pass issueIdOrKey" ;;
esac

tag_service=$(n1_config_val '.ticketTagging.service' "$CONFIG_FILE" | tr '\n\r' '  ' | sed 's/^ *//; s/ *$//')
if [ "$(n1_config_val '.ticketTagging.enabled' "$CONFIG_FILE")" = true ] && [ -n "$tag_service" ]; then
    tag_label=$(n1_tag_label "$CONFIG_FILE")
    tag_label_clause=""
    [ -z "$tag_label" ] || tag_label_clause=", and adds label ${tag_label} after create (${N1_ROOT_DIR}/references/ticket-tagging.md section Label after create)"
    context="${context}

TICKET TAGGING: every tracker create call for work in this repo titles the ticket \"${tag_service} | <title>\" (skip when the title already starts with \"${tag_service} |\"), prepends \"**Service:** ${tag_service}\" to the description${tag_label_clause}. A ticket whose work lives in another repo never gets this prefix, line or label: resolve it with TARGET_REPO. Rule: ${N1_ROOT_DIR}/references/ticket-tagging.md section Resolve."
fi

if command -v jq >/dev/null 2>&1; then
    obs_has_providers=$(jq -r '.observability.providers // {} | length' "$CONFIG_FILE" 2>/dev/null || echo "0")
    if [ "$obs_has_providers" -gt 0 ] 2>/dev/null; then
        obs_default=$(jq -r '.observability.default // empty' "$CONFIG_FILE" 2>/dev/null)
        obs_providers=$(jq -r '
            .observability.providers // {} | to_entries[] |
            "  - \(.key) [\(.value.env // "global")]: " +
            if .value.mcp then
                "mcp__\(.value.mcp)__ (operations: \(
                    .value.operations // {} | to_entries | map("\(.key)=\(.value)") | join(", ")
                ))"
            else
                (.value.instructions // "")
            end
        ' "$CONFIG_FILE" 2>/dev/null || true)

        if [ -n "$obs_providers" ]; then
            context="${context}

OBSERVABILITY ROUTING (from N1 config):
- Default environment: ${obs_default:-none}
- Providers:
${obs_providers}"
        fi
    fi
fi

kb_enabled=$(n1_config_val '.kb.enabled' "$CONFIG_FILE")
if [ "$kb_enabled" = "true" ]; then
    kb_space_id=$(n1_config_val '.kb.spaceId' "$CONFIG_FILE")
    kb_space_key=$(n1_config_val '.kb.spaceKey' "$CONFIG_FILE")

    if [ -n "$kb_space_id" ]; then
        kb_detail="Space: ${kb_space_key} (spaceId: ${kb_space_id})"
    else
        kb_project=$(n1_config_val '.tracker.projectKey' "$CONFIG_FILE")
        kb_detail="Project: ${kb_project}"
    fi

    context="${context}

KB ROUTING (from N1 config):
- Enabled: true
- ${kb_detail}
- Use the createArticle operation from tracker routing to publish to KB
- Investigation results are auto-published to KB when the pipeline completes
- Use createArticle for on-demand publishing when the user explicitly asks"
fi

# Related projects routing
related_enabled=$(n1_config_val '.relatedProjects.enabled' "$CONFIG_FILE")
if [ "$related_enabled" = "true" ] && command -v jq >/dev/null 2>&1; then
    source "${SCRIPT_DIR}/../lib/related.sh"
    related_list=""
    while IFS=$'\t' read -r rp_slug rp_reason rp_repo; do
        [ -z "$rp_slug" ] && continue
        related_list="${related_list}
  - ${rp_slug}: ${rp_reason} (repo: ${rp_repo})"
    done < <(n1_related_projects "$CONFIG_FILE")

    if [ -n "$related_list" ]; then
        context="${context}

RELATED PROJECTS ROUTING (from N1 config — explore these repos when tasks involve cross-service work):${related_list}"
    fi
fi

# Local-testing enable offer (NP-222, N1-559): only when live testing would not run -- enabled=false, or
# mode is not explicitly "live", autoLive != true and no startCommand is set. An explicit mode "smoke" is a deliberate choice:
# never offer, never touch it. A legacy mode "test" is ignored by n1_resolve_local_testing_mode, so it
# qualifies, and accepting deletes it. Decline memory is this instruction's own lifetime (one
# conversation) -- no state file; the n1-start live-testing offer honours the same rule.
lt_dir=$(git -C "${HOOK_CWD:-$PWD}" rev-parse --show-toplevel 2>/dev/null || printf '%s' "${HOOK_CWD:-$PWD}")
lt_mode_val=$(n1_config_val '.localTesting.mode' "$CONFIG_FILE")
if [ "$lt_mode_val" = "smoke" ]; then
    : # explicit smoke mode -- deliberate user choice, never offer
elif [ "$(n1_config_val '.localTesting.enabled' "$CONFIG_FILE")" = "false" ] || { [ "$lt_mode_val" != "live" ] && [ "$(n1_config_val '.localTesting.autoLive' "$CONFIG_FILE")" != "true" ] && [ -z "$(n1_config_val '.localTesting.startCommand' "$CONFIG_FILE")" ]; }; then
    lt_f=$(n1_compose_file "$lt_dir") || lt_f=""
    if [ -n "$lt_f" ]; then
        context="${context}

LOCAL TESTING OFFER (live Docker e2e is off for this project; ${lt_f} found in the repo root):
If the user asks for local, docker, or e2e testing (any phrasing), first perform the test they asked for. Then ask once whether to enable live local testing so N1 runs it automatically after review. Skip this offer if N1 already asked to enable live local testing in this conversation.
- Yes: run \`source ~/.n1/preamble.sh; f=\$(n1_config_file); cp -p \"\$f\" \"\$f.tmp\" && jq '.localTesting.enabled = true | .localTesting.autoLive = true | if .localTesting.mode == \"test\" then del(.localTesting.mode) else . end' \"\$f\" > \"\$f.tmp\" && mv -f \"\$f.tmp\" \"\$f\"\`
- No: do not offer again in this conversation.
- Only if an N1 ticket is active, append an audit row to the Decision Ledger in its overview.md: | local-testing | scope | C | [asked] | Enable live local testing? | <yes/no> | - | user answer to enable offer | --- |
Never offer when the user did not ask for local/docker/e2e testing."
    fi
fi

context="${context}

RESPONSE FORMATTING:
For complex multi-part responses: lead with a one-line summary, chunk into
labeled sections, bold the decision or action in each. Short answers stay plain.
PR references: whenever you mention a pull request by number (in chat, reports,
questions, tracker comments), give its full URL (https://github.com/<owner>/<repo>/pull/<N>),
never a bare #N; the reader may work across several repos."

# Append orchestrator state (populated only on compact trigger with active run)
if [ -n "${N1_COMPACT_STATE:-}" ]; then
    context="${context}${N1_COMPACT_STATE}"
fi

# --- Pending-merge resume scan (fail-open: any error injects nothing) ---
pending_context=""
n1_root=$(n1_home)
# On compact, subagent SessionStart events may lack agent_id: mark these blocks orchestrator-only
scope_note=""
[ "$TRIGGER" = "compact" ] && scope_note="(Scope: orchestrator session only. If you are a dispatched subagent/persona, ignore this and continue your own task.)
"
if [ -z "$AGENT_ID" ] && [ -n "$n1_root" ] && [ -d "${n1_root}/memory" ] && command -v gh >/dev/null 2>&1; then
    now_epoch=$(date +%s)
    checked=0
    for ov in "${n1_root}"/memory/*/overview.md; do
        [ -f "$ov" ] || continue
        tid=$(basename "$(dirname "$ov")")
        # archived by n1_memory_reuse_check (NP-235) — never a live ticket
        [[ "$tid" =~ ^[A-Z][A-Z0-9_]*-[0-9]+-old(-[0-9]+)?$ ]] && continue
        grep -q '^awaiting: merge$' "$ov" 2>/dev/null || continue
        # N1-583: a finished ticket (## Finish) is not pending: skip it before the cap, the stale line and gh
        grep -Eq '^## Finish[[:space:]]*$' "$ov" 2>/dev/null && continue
        [ "$checked" -ge 5 ] && { pending_context="${pending_context}
- (more pending tickets exist — scan capped at 5)"; break; }
        pr_num=$(grep -m1 '^pr: ' "$ov" | sed 's/^pr: //' | tr -d '[:space:]') || true
        created=$(grep -m1 '^created: ' "$ov" | sed 's/^created: //' | tr -d '[:space:]') || true
        last=$(grep -m1 '^last_checked: ' "$ov" | sed 's/^last_checked: //' | tr -d '[:space:]') || true
        # N1-665: >14 days is a flag, not a skip: stale tickets still go through the cap, throttle and gh
        stale=0
        created_epoch=$(date -d "$created" +%s 2>/dev/null || echo 0)
        [ "$created_epoch" -gt 0 ] && [ $(( now_epoch - created_epoch )) -gt 1209600 ] && stale=1
        # 30-min throttle
        last_epoch=$(date -d "$last" +%s 2>/dev/null || echo 0)
        [ "$last_epoch" -gt 0 ] && [ $(( now_epoch - last_epoch )) -lt 1800 ] && continue
        if [ -z "$pr_num" ]; then
            [ "$stale" = 1 ] && pending_context="${pending_context}
- ${tid}: pending merge is stale (>14 days), no PR recorded; inspect memory/${tid}/overview.md"
            continue
        fi
        checked=$(( checked + 1 ))
        out=$(timeout 5 gh pr view "$pr_num" --json state,baseRefName \
            --jq '.state + " " + .baseRefName' 2>/dev/null) || out=""
        read -r state base <<< "$out"
        # refresh last_checked only when gh answered; a failed call must not consume the throttle window
        if [ -n "$state" ]; then
            ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
            sed -i "s/^last_checked: .*/last_checked: ${ts}/" "$ov" 2>/dev/null || true
        fi
        case "$state" in
            MERGED)
                # N1-532: a child merged into a queue/story integration branch is finished with the final PR
                if [[ "$base" =~ ^(queue|story)/[A-Za-z0-9._-]+$ ]]; then
                    if [ "${base%%/*}" = story ]; then   # story children are already Done at merge; n1-finish <story id> does not clear the marker
                        pending_context="${pending_context}
- ${tid}: PR #${pr_num} merged into integration branch ${base}; ticket already done at merge; clear with /n1:n1-clean --ticket ${tid} after the story final PR merges"
                    else
                        pending_context="${pending_context}
- ${tid}: PR #${pr_num} merged into integration branch ${base}; finish happens with the final PR (/n1:n1-finish <final PR>)"
                    fi
                elif [ "$stale" = 1 ] && grep -q '^step: done$' "$ov" 2>/dev/null && n1_pending_clear "$ov" 2>/dev/null; then
                    : # N1-665: stale marker of a finished, merged ticket is cleared silently
                else
                    pending_context="${pending_context}
- ${tid}: PR #${pr_num} was MERGED externally — finish is pending. Suggested next action: run /n1:n1-finish ${tid}"
                fi
                ;;
            CLOSED)
                pending_context="${pending_context}
- ${tid}: PR #${pr_num} was closed without merging; the pending marker stays until you remove it by hand or reopen the PR"
                ;;
            *)
                [ "$stale" = 1 ] && pending_context="${pending_context}
- ${tid}: pending merge is stale (>14 days); PR #${pr_num} is ${state:-unreadable (gh failed)}"
                ;;
        esac
    done
fi
# deploy_pending listing: local frontmatter only (no gh, no git); runs after the gh scan so a
# ticket is skipped only when that scan already emitted a line for it
deploy_context=""
if [ -z "$AGENT_ID" ] && [ -n "$n1_root" ] && [ -d "${n1_root}/memory" ]; then
    deploy_n=0
    for ov in "${n1_root}"/memory/*/overview.md; do
        [ -f "$ov" ] || continue
        tid=$(basename "$(dirname "$ov")")
        [[ "$tid" =~ ^[A-Za-z0-9_-]+$ ]] || continue
        [[ "$tid" =~ ^[A-Z][A-Z0-9_]*-[0-9]+-old(-[0-9]+)?$ ]] && continue
        [[ "$tid" == queue-* ]] && continue   # N1-462: queue final PR delivery state resumes via /n1:n1-finish <PR#>, not <tid>
        case "$pending_context" in *"
- ${tid}: "*) continue;; esac
        [ "$(n1_read_frontmatter "$ov" deploy_pending 2>/dev/null)" = "true" ] || continue
        dsha=$(n1_read_frontmatter "$ov" deploy_merge_sha 2>/dev/null) || dsha=""
        [[ "$dsha" =~ ^[0-9a-f]{7,40}$ ]] || continue
        [ "$deploy_n" -ge 10 ] && { deploy_context="${deploy_context}
- (more deploy-pending tickets exist)"; break; }
        deploy_n=$(( deploy_n + 1 ))
        deploy_context="${deploy_context}
- ${tid}: merged at ${dsha}, deploy pending: run /n1:n1-finish ${tid}"
    done
fi
if [ -n "$pending_context" ] || [ -n "$deploy_context" ]; then
    pending_src="overview.md Pending blocks"
    [ -n "$deploy_context" ] && pending_src="overview.md Pending blocks and deploy_pending markers"
    directive="Surface these to the user as suggested next actions. Do not act without being asked."
    context="${context}

${scope_note}PENDING N1 WORK (from ${pending_src}):${pending_context}${deploy_context}
${directive}"
fi

# --- Queue digest (fail-open; local events.jsonl only — no network, no LLM) ---
if [ -z "$AGENT_ID" ] && [ -n "$n1_root" ] && [ -d "${n1_root}/queue" ]; then
    queue_line=$( source "${SCRIPT_DIR}/../lib/queue.sh" && n1_queue_digest "$n1_root" ) 2>/dev/null || queue_line=""
    if [ -n "$queue_line" ]; then
        context="${context}

${scope_note}N1 QUEUE STATUS: ${queue_line}
Mention this to the user when relevant (details: /n1:n1-queue --status). Do not act without being asked."
    fi
fi

# --- Last groom session (fail-open; one line of the latest groom/<date>/PLAN.md — no network, no LLM) ---
if [ -z "$AGENT_ID" ] && [ -n "$n1_root" ] && [ -d "${n1_root}/groom" ]; then
    groom_line=$( source "${SCRIPT_DIR}/../lib/groom.sh" && n1_groom_plan_line "$n1_root" ) 2>/dev/null || groom_line=""
    if [ -n "$groom_line" ]; then
        context="${context}

${scope_note}N1 LAST GROOM: ${groom_line}
Mention this to the user when relevant (details: groom/<date>/PLAN.md under N1_HOME). Do not act without being asked."
    fi
fi

escaped_context=$(escape_json_val "$context")

cat <<EOF
{
  "hookSpecificOutput": {
    "hookEventName": "SessionStart",
    "additionalContext": "${escaped_context}"
  }
}
EOF

exit 0
