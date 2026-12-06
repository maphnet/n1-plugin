#!/usr/bin/env bash
# N1-54: track Docker containers N1 starts for development / local testing, force --restart=no, stop them when done.
#
# Ledger:   $N1_HOME/memory/<ID>/containers.tsv   (container-id <TAB> name <TAB> origin), kept after teardown as the run record
# Snapshot: $N1_HOME/memory/<ID>/containers.before (sorted ids present before the start command)
#
#   n1_containers_snapshot <ID>            run BEFORE the start command
#   n1_containers_track    <ID> [origin] [dep-root...]   run right AFTER it: records new containers, sets restart=no
#   n1_containers_dep_root <path>          N1-659: git toplevel of <path> when it is a worktree of THIS repository (same git common dir), else rc 1
#   n1_containers_dep_busy <dep-root>      N1-659: rc 0 when containers already belong to that root (reuse it: no start, no root passed to track)
#   n1_containers_teardown <ID>            stop + remove exactly the recorded containers (never prune, never project-wide down)
#   n1_containers_live     <ID>            recorded containers still running: "name (short-id)" per line, max 10 (N1-404)
#   n1_containers_orphans  [--rm]          N1-658: containers whose compose working_dir was deleted; --rm removes the stopped ones.
#                                          N1-660: only working_dirs under an N1 worktree root of the current repo (<main>/<worktree_root>
#                                          or the parent of a linked worktree); no git repo -> nothing (a shared socket may serve other distros)
#   n1_containers_conflict <name-or-id>    N1-658: owner of a container that blocked a start (read-only)
#   n1_containers_release  <id>            N1-658: user-confirmed stop + rm of one container (no -v, no -f)
# The N1-658 helpers never read or write the ledger, never prune, never pass -v or -f, and remove by id only.
#
# Every function except n1_containers_live returns 0 when Docker is missing/unreachable (the feature must never fail a run that does not use Docker);
# n1_containers_live returns 1 then, so a caller can say "unknown" instead of "none".
# Ownership: track records only containers new since the snapshot AND owned by this run: label n1.ticket=<ID>, or compose working_dir whose git toplevel is this worktree
# or a dep-root passed to track that n1_containers_dep_root accepts (N1-659: a dependency stack started from another worktree of this repository; rejected roots are dropped).
# (no git root -> label only). Containers of other sessions/stacks are never recorded, changed or removed. Plain `docker run` must pass --label n1.ticket=<ID>.
# track may be called again after later starts (idempotent); each call advances the baseline, so it never diffs against a stale snapshot.
# Snapshot/track fail closed: if docker ps fails, no baseline is kept and nothing is tracked.

_n1_ct_dir() { # <ID> -> memory dir; fails on an unsafe id
    case "${1:-}" in ""|*[!A-Za-z0-9_-]*) return 1;; esac
    printf '%s/memory/%s' "${N1_HOME:-}" "$1"
}
_n1_ct_up() { docker ps -aq >/dev/null 2>&1; }

_n1_ct_list() { # sorted full ids; non-zero when docker ps fails
    local out; out=$(docker ps -aq --no-trunc 2>/dev/null) || return 1
    printf '%s\n' "$out" | LC_ALL=C sort
}
_n1_ct_owned() { # <cid> <ticket> [root...]: rc 0 owned, 1 not owned, 2 inspect failed
    local l wd top r
    l=$(docker inspect -f '{{index .Config.Labels "n1.ticket"}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$1" 2>/dev/null) || return 2   # 2 = inspect failed, retry later
    wd="${l#*|}"
    [ -n "${l%%|*}" ] && { [ "${l%%|*}" = "$2" ]; return; }   # explicit label: exact match only, another ticket's container is never ours
    [ -n "$wd" ] || return 1
    # compose working_dir must belong to an allowed root (its own git toplevel), not merely sit under it (other worktrees nest in the main checkout)
    top=$(env -u GIT_DIR -u GIT_WORK_TREE git -C "$wd" rev-parse --show-toplevel 2>/dev/null) && [ -n "$top" ] || return 1
    shift 2
    for r in "$@"; do [ -n "$r" ] && [ "$top" = "$r" ] && return 0; done
    return 1
}

_n1_ct_common() { # <dir> -> physical path of its git common dir; rc 1 outside a repository
    ( cd -P "$1" 2>/dev/null || exit 1
      g=$(env -u GIT_DIR -u GIT_WORK_TREE git rev-parse --git-common-dir 2>/dev/null) && [ -n "$g" ] || exit 1
      cd -P "$g" 2>/dev/null && pwd -P )
}

n1_containers_dep_root() { # <path> -> git toplevel when <path> is in a worktree of THIS repository; rc 1 otherwise
    local p="${1:-}" top mine theirs
    case "$p" in /*) ;; *) return 1;; esac
    case "$p" in *"'"*|*$'\n'*) return 1;; esac   # SEC-3: a quote or newline can never be a dependency path
    top=$(env -u GIT_DIR -u GIT_WORK_TREE git -C "$p" rev-parse --show-toplevel 2>/dev/null) && [ -n "$top" ] || return 1
    mine=$(_n1_ct_common .) && theirs=$(_n1_ct_common "$top") && [ "$mine" = "$theirs" ] || return 1
    printf '%s\n' "$top"
}

n1_containers_dep_busy() { # <dep-root> N1-659: rc 0 when any container (any state) already belongs to that root, or when that cannot be determined (fail closed: reuse, never start or claim)
    local cid rc
    while IFS= read -r cid; do
        [ -n "$cid" ] || continue
        _n1_ct_owned "$cid" "" "$1"; rc=$?
        [ "$rc" -eq 1 ] || return 0
    done < <(_n1_ct_list || echo busy-unknown)
    return 1
}

n1_containers_snapshot() {
    local d list
    d=$(_n1_ct_dir "${1:-}") || { echo "containers: invalid id, not tracking"; return 0; }
    rm -f "$d/containers.before" 2>/dev/null
    _n1_ct_up || { echo "containers: docker unavailable, not tracking"; return 0; }
    list=$(_n1_ct_list) && mkdir -p "$d" && printf '%s\n' "$list" > "$d/containers.before" \
        || { rm -f "$d/containers.before"; echo "containers: snapshot failed, not tracking"; return 0; }
    echo "containers: snapshot taken"
    return 0
}

n1_containers_track() {
    local id="${1:-}" origin="${2:-local-testing}" d f p cid name root now keep n=0 skipped=0 rc r v deps=()
    d=$(_n1_ct_dir "$id") || { echo "containers: invalid id, not tracking"; return 0; }
    [ -f "$d/containers.before" ] || { echo "containers: no snapshot, nothing tracked"; return 0; }
    now=$(_n1_ct_list) || { echo "containers: docker unavailable, not tracking"; return 0; }
    root=$(env -u GIT_DIR -u GIT_WORK_TREE git rev-parse --show-toplevel 2>/dev/null) || root=""
    for r in "${@:3}"; do   # N1-659: dependency worktree roots; a root that fails validation is dropped and never widens ownership
        if v=$(n1_containers_dep_root "$r"); then deps+=("$v"); else echo "containers: dependency root rejected (not a worktree of this repository): $r"; fi
    done
    keep="$now"
    f="$d/containers.tsv"; touch "$f"
    p="$d/containers.pending"   # ids whose restart=no failed; retried on every track call
    if [ -s "$p" ]; then
        while IFS= read -r cid; do
            [ -n "$cid" ] || continue
            grep -qxF -- "$cid" <<<"$now" || continue   # gone, drop
            docker update --restart=no "$cid" >/dev/null 2>&1 && continue
            printf '%s\n' "$cid" >> "$p.new"
        done < "$p"
        if [ -f "$p.new" ]; then mv -f "$p.new" "$p"; else rm -f "$p"; fi
    fi
    while IFS= read -r cid; do
        [ -n "$cid" ] || continue
        awk -F'\t' -v c="$cid" '$1==c{hit=1} END{exit !hit}' "$f" && continue
        # N1-659: a container already in another run's ledger (own ledger was checked above) is never claimed again (shared dependency stack)
        if grep -qsF -- "$cid" "${N1_HOME:-}"/memory/*/containers.tsv; then skipped=$((skipped + 1)); continue; fi
        _n1_ct_owned "$cid" "$id" "$root" ${deps[@]+"${deps[@]}"}; rc=$?
        if [ "$rc" -ne 0 ]; then
            if [ "$rc" -eq 2 ]; then keep=$(grep -vxF -- "$cid" <<<"$keep"); else skipped=$((skipped + 1)); fi
            continue
        fi
        name=$(docker inspect -f '{{.Name}}' "$cid" 2>/dev/null); name="${name#/}"
        docker update --restart=no "$cid" >/dev/null 2>&1 || { echo "containers: could not set restart=no on ${name:-$cid}, will retry"; printf '%s\n' "$cid" >> "$p"; }
        printf '%s\t%s\t%s\n' "$cid" "${name:-?}" "$origin" >> "$f"
        n=$((n + 1))
    done < <(LC_ALL=C comm -13 "$d/containers.before" <(printf '%s\n' "$now"))
    printf '%s\n' "$keep" > "$d/containers.before"
    [ "$skipped" -eq 0 ] || echo "containers: ignored $skipped new container(s) not owned by this run (missing --label n1.ticket=$id?)"
    echo "containers: tracked $n new"
    return 0
}

n1_containers_teardown() {
    local d f live cid name n=0 rc=0
    d=$(_n1_ct_dir "${1:-}") || { echo "containers: invalid id, teardown skipped"; return 0; }
    f="$d/containers.tsv"
    [ -s "$f" ] || { echo "containers: none tracked"; return 0; }
    _n1_ct_up || { echo "containers: docker unavailable, teardown skipped"; return 0; }
    live=$(docker ps -aq --no-trunc 2>/dev/null) || { echo "containers: could not list containers, teardown incomplete"; return 1; }
    while IFS=$'\t' read -r cid name _; do
        [ -n "$cid" ] || continue
        grep -qxF -- "$cid" <<<"$live" || continue   # already gone
        docker stop "$cid" >/dev/null 2>&1
        if docker rm -f -v "$cid" >/dev/null 2>&1; then n=$((n + 1)); else echo "containers: failed to remove $name ($cid)"; rc=1; fi
    done < "$f"
    echo "containers: removed $n tracked"
    return $rc
}

n1_containers_live() {
    local d f run cid name n=0
    d=$(_n1_ct_dir "${1:-}") || return 0
    f="$d/containers.tsv"
    [ -s "$f" ] || return 0                                   # nothing recorded: no Docker probe
    command -v timeout >/dev/null 2>&1 || return 1   # no way to bound a hung Docker (sync SessionStart hook): report unknown
    run=$(timeout 5 docker ps -q --no-trunc 2>/dev/null) || return 1   # missing, failing or hung Docker
    while IFS=$'\t' read -r cid name _; do
        [ -n "$cid" ] || continue
        grep -qxF -- "$cid" <<<"$run" || continue             # recorded but stopped/removed
        name=$(printf '%s' "$name" | LC_ALL=C tr -d '[:cntrl:]')
        printf '%s (%s)\n' "${name:0:80}" "${cid:0:12}"
        n=$((n + 1)); [ "$n" -ge 10 ] && break
    done < "$f"
    return 0
}

# N1-658: true only when <working_dir> is provably deleted on this host; any doubt -> false (never an orphan).
_n1_ct_wd_missing() {
    local wd="${1:-}"
    case "${DOCKER_HOST:-}" in ""|unix://*) ;; *) return 1;; esac   # remote daemon: label paths belong to another machine
    case "$(docker context inspect -f '{{.Endpoints.docker.Host}}' 2>/dev/null)" in unix://*) ;; *) return 1;; esac   # active context (also DOCKER_CONTEXT) must be a local socket; unknown -> skip
    case "$wd" in /*) ;; *) return 1;; esac                           # empty (plain docker run) or C:\ / \\wsl$ forms
    if [[ "$wd" =~ ^/mnt/([A-Za-z])(/|$) ]]; then                     # unmounted drive is not a deleted worktree
        [ -n "$(ls -A "/mnt/${BASH_REMATCH[1]}" 2>/dev/null | head -1)" ] || return 1
    fi
    local p="${wd%/*}"
    [ -d "${p:-/}" ] && [ -r "${p:-/}" ] && [ -x "${p:-/}" ] || return 1   # parent absent (foreign namespace) or unsearchable (EACCES): cannot prove deletion
    [ ! -e "$wd" ]
}

# N1-660: N1 worktree roots of the current repository, one per line: <main>/<worktree_root> plus the parent of every linked
# worktree (Orca's external layout). Not a git repo or git fails -> nothing. ponytail: a linked worktree placed directly in a
# broad dir (e.g. $HOME) makes that dir a root; accepted, _n1_ct_wd_missing still has to prove deletion.
_n1_ct_roots() {
    local main="" p wr
    wr=$(n1_worktree_root 2>/dev/null) || wr=""
    while IFS= read -r p; do
        case "$p" in "worktree "?*) p="${p#worktree }";; *) continue;; esac
        if [ -z "$main" ]; then main="$p"; printf '%s\n' "$main/${wr:-.claude/worktrees}"
        else printf '%s\n' "${p%/*}"; fi
    done < <(env -u GIT_DIR -u GIT_WORK_TREE git worktree list --porcelain 2>/dev/null)
    return 0
}

# N1-660: true only when <wd> is absolute, has no "." or ".." segment, and starts with "<root>/" for a root in <roots>
# (newline-separated). "/" or empty roots never match; the "/" boundary keeps "<root>-evil" out.
_n1_ct_under_roots() {
    local wd="${1:-}" r
    case "$wd" in /*) ;; *) return 1;; esac
    case "$wd/" in */./*|*/../*) return 1;; esac
    while IFS= read -r r; do
        r="${r%/}"; [ -n "$r" ] || continue
        case "$wd" in "$r"/?*) return 0;; esac
    done <<<"${2:-}"
    return 1
}

n1_containers_orphans() { # [--rm] -> "<state|removed|rm-failed>\t<id>\t<name>\t<project>\t<working_dir>" per orphan
    local rm="" out cid name st proj wd tag roots
    [ "${1:-}" = --rm ] && rm=1
    roots=$(_n1_ct_roots); [ -n "$roots" ] || return 0   # N1-660: no N1 worktree root known -> report nothing (fail closed)
    out=$(docker ps -a --no-trunc --format '{{.ID}}|{{.Names}}|{{.State}}|{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null) || return 0
    while IFS='|' read -r cid name st proj wd; do
        [[ "$cid" =~ ^[0-9a-f]+$ ]] || continue
        _n1_ct_under_roots "$wd" "$roots" || continue   # N1-660: outside every N1 root (e.g. another distro on a shared socket)
        _n1_ct_wd_missing "$wd" || continue
        tag="$st"
        if [ -n "$rm" ]; then
            case "$st" in
                exited|created|dead) if docker rm "$cid" >/dev/null 2>&1; then tag=removed; else tag=rm-failed; fi ;;
            esac   # running/paused/restarting: reported only, never touched
        fi
        printf '%s\t%s\t%s\t%s\t%s\n' "$tag" "$cid" "${name//[[:cntrl:]]/}" "${proj//[[:cntrl:]]/}" "${wd//[[:cntrl:]]/}" | sed 's/\t\t/\t-\t/'
    done <<<"$out"
    return 0
}

n1_containers_conflict() { # <name-or-id> -> "<state>\t<id>\t<name>\t<project>\t<working_dir>\t<yes|no|->\t<TICKET|->"
    local l cid name st proj wd ex=- tk=""
    l=$(docker inspect --type container -f '{{.Id}}|{{.Name}}|{{.State.Status}}|{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "${1:-}" 2>/dev/null) || return 0
    IFS='|' read -r cid name st proj wd <<<"$l"
    if [ -n "$wd" ]; then
        if _n1_ct_wd_missing "$wd"; then ex=no; elif [ -e "$wd" ]; then ex=yes; fi
        tk=$(tr '/' '\n' <<<"$wd" | grep -E '^[A-Za-z][A-Za-z0-9]*-[0-9]+$' | tail -1 | tr '[:lower:]' '[:upper:]')
    fi
    name="${name#/}"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$st" "$cid" "${name//[[:cntrl:]]/}" "${proj:--}" "${wd:--}" "$ex" "${tk:--}"
    return 0
}

n1_containers_release() { # <id>: only after remove/stop was chosen in the name-conflict question (by the user, or the Recommended remove taken by the Headless Guard or fullAuto Take)
    case "${1:-}" in ""|-*|*[!A-Za-z0-9_.-]*) echo "containers: invalid id"; return 1;; esac
    docker stop "$1" >/dev/null 2>&1   # no-op on a stopped container
    if docker rm "$1" >/dev/null 2>&1; then echo "containers: removed $1"; return 0; fi
    # N1-681: mark the failure for this run so n1_sw_question stops recommending the removal (the re-ask escalates)
    if [[ "${ID:-}" =~ ^[A-Za-z0-9._-]+$ && -d "${N1_HOME:-}/memory/${ID:-}" ]]; then printf '%s\n' "${N1_RUN_ID:-}" > "$N1_HOME/memory/$ID/lt-release-failed" 2>/dev/null; fi
    echo "containers: remove failed $1"; return 1
}
