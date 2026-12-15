#!/usr/bin/env bash
# N1 host helpers. Claude Code is the only host (N1-63).
# Sourced by lib/config.sh and by every hook. Pure bash; jq optional.
# Facts recorded by hooks/session-start.sh land in ~/.n1/host.json so skill snippets
# (Bash subprocesses do not receive ${CLAUDE_PLUGIN_ROOT}) can find the plugin root.

n1_host_file() { printf '%s' "${N1_HOST_FILE:-$HOME/.n1/host.json}"; }

_n1_host_json_get() {
    # Usage: _n1_host_json_get <key> — string field from host.json, or empty
    local f; f=$(n1_host_file)
    [ -f "$f" ] || return 0
    if command -v jq >/dev/null 2>&1; then
        jq -r --arg k "$1" '.[$k] // empty' "$f" 2>/dev/null || true
    else
        grep -o "\"$1\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" "$f" | head -1 | sed 's/.*:[[:space:]]*"\([^"]*\)"$/\1/' || true
    fi
}

n1_host() { printf 'claude-code'; }

n1_session_id() { printf '%s' "${N1_SESSION_ID:-${CLAUDE_CODE_SESSION_ID:-}}"; }

n1_session_file() {
    local id; id=$(n1_session_id)
    case "$id" in ''|*[!a-zA-Z0-9_-]*) return 1;; esac
    printf '%s/sessions/%s.json' "${N1_STATE_DIR:-$HOME/.n1}" "$id"
}

n1_plugin_root() {
    if [ -n "${CLAUDE_PLUGIN_ROOT:-}" ]; then printf '%s' "$CLAUDE_PLUGIN_ROOT"; return; fi
    if [ -n "${PLUGIN_ROOT:-}" ]; then printf '%s' "$PLUGIN_ROOT"; return; fi
    local r; r=$(_n1_host_json_get pluginRoot)
    if [ -n "$r" ] && [ -d "$r" ]; then printf '%s' "$r"; return; fi
    printf '%s' "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
}

n1_plugin_version() {
    local root manifest; root=$(n1_plugin_root)
    manifest="$root/.claude-plugin/plugin.json"
    [ -f "$manifest" ] || return 0
    if command -v jq >/dev/null 2>&1; then
        jq -r '.version // empty' "$manifest" 2>/dev/null || true
    else
        grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' "$manifest" | head -1 | sed 's/.*"\([^"]*\)"$/\1/' || true
    fi
}

n1_worktree_root() {
    # Relative directory under the main checkout holding N1 worktrees.
    local v=""
    if type n1_config_val >/dev/null 2>&1; then v=$(n1_config_val '.worktree.root' 2>/dev/null || true); fi
    if [ -n "$v" ]; then printf '%s' "${v%/}"; return; fi
    printf '.claude/worktrees'
}

n1_headless_cmd() {
    # Usage: n1_headless_cmd <skill> <args> <model> <outfile> [repo] [effort] [brief-file]
    # A transport only: the caller supplies the already-selected workflow/brief.
    local skill="$1" args="$2" model="$3" out="$4" repo="${5:-}" effort="${6:-}" brief="${7:-}"
    local prompt="/n1:$skill $args"
    local cmd=(claude -p)
    if [ -n "$brief" ]; then
        [ -r "$brief" ] || { echo 'N1: dispatch brief is unreadable' >&2; return 1; }
        prompt+=$'\n'; prompt+="$(< "$brief")"
    fi
    cmd+=("$prompt")
    [ -z "$model" ] || cmd+=(--model "$model")
    [ -z "$effort" ] || cmd+=(--effort "$effort")
    cmd+=(--permission-mode bypassPermissions --output-format stream-json --verbose)
    [ -z "${N1_STORY_PLUGIN_DIR:-}" ] || cmd+=(--plugin-dir "$N1_STORY_PLUGIN_DIR")
    [ -z "$repo" ] || printf 'cd %q && ' "$repo"
    # A headless child is a new session. Retain parent linkage, never inherit its
    # run/session identity.
    printf 'env -u N1_SESSION_ID -u N1_RUN_ID -u N1_TRANSCRIPT_PATH -u CLAUDE_CODE_SESSION_ID N1_PARENT_SESSION_ID=%q ' "$(n1_session_id)"
    printf '%q ' "${cmd[@]}"
    # Closed stdin: a headless child must never wait on an inherited pipe (NP-224).
    printf '< /dev/null > %q 2>&1' "$out"
}

n1_bg_launch_cmd() {
    # Usage: n1_bg_launch_cmd <name> <skill> <args> <model> <repo> <settings-json>
    # Claude Code background session (queue children). The session supervisor, not
    # this shell, owns the session env, so N1 vars travel inside <settings-json>.
    # The command's stdout carries "backgrounded · <id> · <name>".
    local name="$1" skill="$2" args="$3" model="$4" repo="$5" settings="$6"
    local cmd=(claude --bg --name "$name")
    [ -z "$model" ] || cmd+=(--model "$model")
    cmd+=(--permission-mode bypassPermissions --settings "$settings")
    [ -z "${N1_STORY_PLUGIN_DIR:-}" ] || cmd+=(--plugin-dir "$N1_STORY_PLUGIN_DIR")
    cmd+=("/n1:$skill $args")
    printf 'cd %q && ' "$repo"
    printf '%q ' "${cmd[@]}"
}

n1_bg_cmd() {
    # Usage: n1_bg_cmd agents | stop <id> | attach <id> | reopen <full-session-id> | resume <full-session-id> <prompt>
    # Background-session control (Claude Code). resume (N1-55) continues a stopped session in the
    # background under the same id: full id + no other flags — passing --permission-mode/--settings/
    # --model here forks a new session id instead (verified live, N1-55 spike); the child's saved
    # launch options are restored automatically. reopen <full-session-id> resumes a stopped
    # session interactively (attach only reaches a running one).
    case "$1" in
        agents) printf 'claude agents --json --all' ;;
        stop|attach) printf 'claude %s %q' "$1" "$2" ;;
        reopen) printf 'claude --resume %q' "$2" ;;
        resume) printf 'claude --bg --resume %q %q' "$2" "$3" ;;
        *) return 1 ;;
    esac
}

n1_hook_field() {
    # Usage: printf '%s' "$PAYLOAD" | n1_hook_field <name> — top-level string field or empty.
    local name="$1" input; input=$(cat)
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$input" | jq -r --arg k "$name" '.[$k] // empty' 2>/dev/null || true
    else
        printf '%s' "$input" | grep -o "^{[^{]*\"$name\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" | grep -o "\"$name\"[[:space:]]*:[[:space:]]*\"[^\"]*\"$" | sed 's/.*:[[:space:]]*"\([^"]*\)"$/\1/' || true
    fi
}

n1_agent_type() { printf 'n1:%s' "$1"; }  # Usage: n1_agent_type <persona>

n1_persona_name() {
    # Usage: n1_persona_name <agent_type> — persona name, or empty when not an N1 persona
    case "$1" in
        n1:*) printf '%s' "${1#n1:}" ;;
        *) printf '' ;;
    esac
}

# ---- Orca workspace manager (N1-224) ----
# Every call goes through "$ORCA_CLI_COMMAND" (never a bare `orca`) with --json appended (and --full for `orchestration` calls). When
# ORCA_CLI_COMMAND is unset every helper returns at once with zero subprocesses (AC7). Targets are
# always `path:<abs toplevel>`: `current` from an unregistered nested worktree resolves to the parent checkout.
_N1_ORCA_ACTIVE=""   # per-process cache: "" unknown, 1 active, 0 inactive

n1_orca() {
    # Usage: n1_orca <args...> — prints the CLI's JSON stdout and returns its exit code (127: no CLI).
    # N1-759: stderr goes to $N1_ORCA_STDERR when set (a file path), else /dev/null.
    [ -n "${ORCA_CLI_COMMAND:-}" ] && [ -x "$ORCA_CLI_COMMAND" ] || return 127
    # Orca 1.4.247 made concise receipts the default for orchestration; --full restores the full shape. Other commands reject --full.
    local full=(); [ "${1:-}" = orchestration ] && full=(--full)
    if command -v timeout >/dev/null 2>&1; then
        timeout "${N1_ORCA_TIMEOUT:-5}" "$ORCA_CLI_COMMAND" "$@" ${full[@]+"${full[@]}"} --json 2>"${N1_ORCA_STDERR:-/dev/null}" </dev/null
    else
        "$ORCA_CLI_COMMAND" "$@" ${full[@]+"${full[@]}"} --json 2>"${N1_ORCA_STDERR:-/dev/null}" </dev/null
    fi
}

n1_orca_active() {
    # Usage: n1_orca_active — true when the Orca runtime is reachable (jq required; no jq = inactive).
    [ -n "${ORCA_CLI_COMMAND:-}" ] || return 1
    if [ -z "$_N1_ORCA_ACTIVE" ]; then
        _N1_ORCA_ACTIVE=0
        command -v jq >/dev/null 2>&1 \
            && n1_orca status | jq -e '.result.runtime.reachable == true' >/dev/null 2>&1 \
            && _N1_ORCA_ACTIVE=1
    fi
    [ "$_N1_ORCA_ACTIVE" = 1 ]
}

n1_orca_owns() {
    # Usage: n1_orca_owns [abs-path] — true when the path (default: this checkout) is a non-main Orca worktree.
    # The single "Orca-owned" predicate for status, links and removal.
    n1_orca_active || return 1
    local p="${1:-}"
    [ -n "$p" ] || p=$(git rev-parse --show-toplevel 2>/dev/null) || return 1
    n1_orca worktree list | jq -e --arg p "$p" 'any(.result.worktrees[]?; .path == $p and .isMainWorktree != true)' >/dev/null 2>&1
}

n1_orca_worker_of() {
    # Usage: n1_orca_worker_of — N1-841: when this terminal ($ORCA_TERMINAL_HANDLE) is a coordinator-dispatched
    # orchestration worker, print "<taskId>\t<dispatchId>" (either may be empty) and return 0. Fail open (rc 1 =
    # not a worker): no handle, Orca unreachable, an unreadable or non-ok list, or no row with this handle. A paginated
    # list may omit the row; then the normal handoff runs (plain sessions must never lose it).
    [ -n "${ORCA_TERMINAL_HANDLE:-}" ] || return 1
    n1_orca_active || return 1
    local out r
    out=$(N1_ORCA_TIMEOUT=30 n1_orca orchestration worker-list) || return 1
    r=$(jq -r --arg h "$ORCA_TERMINAL_HANDLE" '(.result.workers // .result.dispatches // .result.items) as $w
        | select(.ok == true and ($w | type) == "array")
        | first($w[] | select((.resource.terminalHandle // "") == $h))
        | "\(.taskId // .task.id // "")\t\(.dispatchId // .dispatch.id // .id // "")"' <<<"$out" 2>/dev/null)
    [ -n "$r" ] || return 1
    printf '%s\n' "$r"
}

n1_orca_display_name() {
    # Usage: n1_orca_display_name <abs-path> — displayName of that Orca worktree, or empty.
    n1_orca_active || return 0
    n1_orca worktree list | jq -r --arg p "$1" 'first(.result.worktrees[]? | select(.path == $p) | .displayName // empty) // empty' 2>/dev/null
    return 0
}

n1_orca_sync() {
    # Usage: n1_orca_sync "<step>: <state>" [--status in-progress|in-review|completed] [--unread]
    # Best-effort card update for this checkout when Orca owns it. Always returns 0.
    [ -n "${ORCA_CLI_COMMAND:-}" ] || return 0
    local c top s args
    c=$(printf '%s' "${1:-}" | tr -d '\000-\037\177'); c="${c:0:120}"
    [ $# -gt 0 ] && shift
    case "$c" in [A-Za-z0-9]*) ;; *) return 0 ;; esac   # never looks like an option
    top=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
    n1_orca_owns "$top" || return 0
    args=(worktree set --worktree "path:$top" --comment "$c")
    while [ $# -gt 0 ]; do
        case "$1" in
            --status) s="${2:-}"
                      case "$s" in in-progress|in-review|completed) args+=(--workspace-status "$s") ;; esac
                      [ $# -gt 1 ] && shift ;;
            --unread) args+=(--unread) ;;
        esac
        shift
    done
    n1_orca "${args[@]}" >/dev/null 2>&1 || true
    return 0
}

n1_main_checkout() {
    # Usage: n1_main_checkout [dir] — N1-226: absolute path of the main checkout of the repo at dir (default .),
    # also from a linked worktree. Non-zero outside git.
    local c
    c=$(git -C "${1:-.}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && [ -n "$c" ] || return 1
    dirname "$c"
}

n1_mcp_http_url() {
    # Usage: n1_mcp_http_url <server-name> — N1-314: Streamable HTTP url of a Claude Code MCP server, or rc 1.
    # Claude Code precedence, first entry by that name decides: ~/.claude.json projects[<main checkout>] (local scope;
    # worktrees have no entry of their own), then repo .mcp.json only if the user approved the server there
    # (enabledMcpjsonServers / enableAllProjectMcpServers, not disabledMcpjsonServers), then user scope.
    # The repo file is attacker-controllable, so only a loopback http(s) url is ever returned.
    local name="${1:-}" top main e="" cj="$HOME/.claude.json"
    [ -n "$name" ] && command -v jq >/dev/null 2>&1 || return 1
    main=$(n1_main_checkout 2>/dev/null) || main=""
    e=$(jq -c --arg n "$name" --arg p "$main" '.projects[$p].mcpServers[$n]? // empty' "$cj" 2>/dev/null)
    if [ -z "$e" ] && top=$(git rev-parse --show-toplevel 2>/dev/null) && [ -r "$top/.mcp.json" ] \
        && jq -e --arg n "$name" --arg p "$main" '(.projects[$p]? // {}) as $x
            | (($x.enabledMcpjsonServers // []) | index($n)) != null or $x.enableAllProjectMcpServers == true
            | . and ((($x.disabledMcpjsonServers // []) | index($n)) == null)' "$cj" >/dev/null 2>&1; then
        e=$(jq -c --arg n "$name" '.mcpServers[$n]? // empty' "$top/.mcp.json" 2>/dev/null)
    fi
    [ -n "$e" ] || e=$(jq -c --arg n "$name" '.mcpServers[$n]? // empty' "$cj" 2>/dev/null)
    jq -re 'select(.type == "http") | .url | strings | select(test("\\Ahttps?://(127\\.0\\.0\\.1|localhost|\\[::1\\])(:[0-9]+)?(/[^[:space:][:cntrl:]]*)?\\z"))' <<<"$e" 2>/dev/null || return 1
}

n1_orca_link() {
    # Usage: n1_orca_link <tracker-key|url> — best-effort `reference add` on this checkout's Orca worktree. Always returns 0.
    [ -n "${ORCA_CLI_COMMAND:-}" ] || return 0
    local r="${1:-}" top
    case "$r" in ""|-*|*[[:space:][:cntrl:]]*) return 0 ;; esac
    top=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
    n1_orca_owns "$top" || return 0
    n1_orca reference add "$r" --worktree "path:$top" >/dev/null 2>&1 || true
    return 0
}

n1_orca_rm() {
    # Usage: n1_orca_rm <abs-path> — remove an Orca-owned worktree through Orca (never --force).
    # Prints a one-line reason on failure: rc 2 when Orca refuses because the caller's terminal or session belongs to the
    # target workspace (N1-753; the removal is deferred to a caller outside it), else rc 1. Only n1_finish_cleanup (via
    # n1_clean_ticket) calls this; the tail-worker is denied it (hooks/enforce-agent-policy.py TAIL_DENY_RE).
    local p="${1:-}" out
    case "$p" in /*) ;; *) echo "invalid path"; return 1 ;; esac
    n1_orca_owns "$p" || { echo "not a workspace-manager worktree"; return 1; }
    out=$(N1_ORCA_TIMEOUT=60 n1_orca worktree rm --worktree "path:$p") && return 0
    jq -r '.error.message // empty' <<<"$out" 2>/dev/null | head -1
    # The JSON field carrying the refusal code is unverified, so the whole raw reply is matched (code in any field, or
    # the live terminal-variant message).
    grep -qE 'caller_(terminal|session)_in_target_workspace|belongs to the workspace being removed' <<<"$out" && return 2
    return 1
}

n1_orca_handoff() {
    # Usage: n1_orca_handoff <ID> <type|""> create|launch [abs-path] [abs-repo]
    # abs-repo (create only, N1-784): the workspace is created in that repo (--repo path:<dir>); the caller sets N1_HOME to that repo's home.
    # Hands the run to a fresh agent in an Orca workspace. Prints exactly one line:
    #   handoff:ok <workspace-name> <agent-handle> | handoff:failed (<reason>). Always returns 0.
    # Delivered = zero exit AND an agent handle AND (when reported) a prompt outcome kind that is not a known failure (failed|skipped|error); Orca documents terminal|chat; field paths pinned by the live check.
    local id="${1:-}" ty="${2:-}" mode="${3:-}" path="${4:-}" repo="${5:-}" prompt out msg handle kind name a=()
    [[ "$id" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]] || { echo "handoff:failed (invalid ticket id)"; return 0; }
    [ -z "$ty" ] || [[ "$ty" =~ ^[a-z][a-z0-9_-]*$ ]] || { echo "handoff:failed (invalid type)"; return 0; }
    n1_orca_active || { echo "handoff:failed (workspace manager inactive)"; return 0; }
    prompt="/n1:n1-start $id${ty:+ --type $ty} --no-handoff"
    case "$mode" in
        create) name="$id"; a=(worktree create --name "$id" --no-parent)
                if [ -n "$repo" ]; then
                    case "$repo" in /*) a+=(--repo "path:$repo") ;; *) echo "handoff:failed (invalid repo)"; return 0 ;; esac
                fi
                if type n1_config_val >/dev/null 2>&1 && [ -n "$(n1_config_val '.tracker.mcp' 2>/dev/null)" ] \
                    && n1_orca jira connection | jq -e '.result.connected == true' >/dev/null 2>&1; then a+=(--reference "$id"); fi   # N1-335: unconnected Jira fails create
                a+=(--agent claude --prompt "$prompt") ;;
        launch) case "$path" in /*) ;; *) echo "handoff:failed (invalid path)"; return 0 ;; esac
                name="${path##*/}"; a=(agent launch --worktree "path:$path" --agent claude --prompt "$prompt") ;;
        *) echo "handoff:failed (invalid mode)"; return 0 ;;
    esac
    # N1-728 D3: the run mails this session through memory/<ID>/.notify-handle; dropped again on any failure below.
    type n1_notify_write_handle >/dev/null 2>&1 && n1_notify_write_handle "$id"
    if ! out=$(N1_ORCA_TIMEOUT=120 n1_orca "${a[@]}"); then
        msg=$(jq -r '.error.message // empty' <<<"$out" 2>/dev/null | head -1 | tr -d '\r')
        type n1_notify_drop >/dev/null 2>&1 && n1_notify_drop "$id"
        echo "handoff:failed (${msg:-cli error})"; return 0
    fi
    handle=$(jq -r 'first(.. | objects | (.handle?, .agentTerminalHandle?) | strings) // empty' <<<"$out" 2>/dev/null)
    [ -n "$handle" ] || { type n1_notify_drop >/dev/null 2>&1 && n1_notify_drop "$id"; echo "handoff:failed (no agent handle in result)"; return 0; }
    # The handle proves the agent started: only a known failure kind means not delivered (absent or any other kind, e.g. terminal|chat = accepted).
    kind=$(jq -r '(.result.launch.outcome.kind? // .result.prompt.outcome.kind? // empty)' <<<"$out" 2>/dev/null)
    case "$kind" in failed|skipped|error) type n1_notify_drop >/dev/null 2>&1 && n1_notify_drop "$id"; echo "handoff:failed (prompt $kind)"; return 0 ;; esac
    echo "handoff:ok $name $handle"
}

n1_spawn_worker() {
    # Usage: n1_spawn_worker <KEY> <home> <yes|no> [<parent-ID>] — N1-784: start /n1:n1-start <KEY> --no-handoff in a
    # new workspace-manager worktree of the repo owning <home> (another home: its repoPath via --repo). Runs in a
    # subshell with N1_HOME=<home> and cwd = that repo, so n1_find_workspace and the --reference check use the
    # target. yes = after handoff:ok, write this session's handle to <home>/memory/<KEY>/.notify-handle (the run
    # mails it); no = remove a handle the handoff wrote. Prints one line, rc 0:
    #   spawn:ok <workspace> <handle> mail:yes|mail:no | spawn:skip (covered|workspace) | spawn:failed (<reason>)
    # covered = a workspace exists and its handle is this session's. ok + parent: "spawned: <KEY> <workspace> <handle>" (covered: the
    # existing record) is appended to the caller's memory/<parent>/overview.md (D12). Skills call this, never n1_orca_handoff (W1).
    local key="${1:-}" home="${2:-}" mail="${3:-}" parent="${4:-}" cur repo="" out name
    [[ "$key" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]] || { echo "spawn:failed (invalid ticket id)"; return 0; }
    case "$mail" in yes|no) ;; *) echo "spawn:failed (invalid mail)"; return 0 ;; esac
    [ -z "$parent" ] || [[ "$parent" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]] || { echo "spawn:failed (invalid parent id)"; return 0; }
    case "$home" in /*) ;; *) echo "spawn:failed (invalid home)"; return 0 ;; esac
    [ -f "$home/config.json" ] || { echo "spawn:failed (no config)"; return 0; }
    cur=$(n1_home)
    if [ "$(cd "$home" && pwd -P)" != "$(cd "$cur" 2>/dev/null && pwd -P)" ]; then
        repo=$(jq -r '.repoPath // empty' "$home/config.json" 2>/dev/null)
        case "$repo" in /*) [ -d "$repo" ] || repo="" ;; *) repo="" ;; esac
        [ -n "$repo" ] || { echo "spawn:failed (no repoPath)"; return 0; }
    fi
    out=$(
        export N1_HOME="$home"
        [ -z "$repo" ] || cd "$repo" || { echo "spawn:failed (repo unreachable)"; exit 0; }
        hf="$home/memory/$key/.notify-handle"
        ours() { [ -n "${ORCA_TERMINAL_HANDLE:-}" ] && [ "$(head -1 "$hf" 2>/dev/null)" = "$ORCA_TERMINAL_HANDLE" ]; }
        if [ -n "$(n1_find_workspace "$key")" ]; then
            if ours; then echo "spawn:skip (covered)"; else echo "spawn:skip (workspace)"; fi
            exit 0
        fi
        r=$(n1_orca_handoff "$key" "" create "" "$repo")
        case "$r" in "handoff:ok "*) ;; *) echo "spawn:failed ${r#handoff:failed }"; exit 0 ;; esac
        m=no
        if [ "$mail" = yes ]; then
            mkdir -p "$home/memory/$key" && n1_notify_write_handle "$key"
            ours && m=yes
        else
            ours && rm -f "$hf"
        fi
        echo "spawn:${r#handoff:} mail:$m"
    )
    printf '%s\n' "$out"
    [ -n "$parent" ] && [ -f "$cur/memory/$parent/overview.md" ] || return 0
    local ov="$cur/memory/$parent/overview.md" hdl="" line=""
    case "$out" in
        "spawn:ok "*) read -r _ name hdl _ <<<"$out"
            [[ "$hdl" =~ ^[A-Za-z0-9._:-]+$ ]] || hdl=""
            line="spawned: $key $name${hdl:+ $hdl}" ;;
        "spawn:skip (covered)")
            # N1-784 CR-5: a worker another ticket of this session started also resumes this parent; reuse its record.
            grep -qE "^spawned: $key( |$)" "$ov" && return 0
            line=$(grep -hm1 -E "^spawned: $key " "$cur"/memory/*/overview.md 2>/dev/null)
            [ -n "$line" ] || line="spawned: $key covered" ;;
    esac
    [ -z "$line" ] || printf '%s\n' "$line" >> "$ov"
    return 0
}
