#!/usr/bin/env bash
# N1-728: a handed-off n1-start run mails the starting session's Orca terminal, recorded by the starter in
# memory/<ID>/.notify-handle (D3). N1-784 D3: every send is --type status; waking points (question wake notice, PR
# created, CI end, run end, failure/blocked) add --priority high, other step ends and the handoff mail have no
# priority. Exception: the reply-wake question send (_N1_NOTIFY_REPLY_WAKES=1, currently off) stays --type question
# because it needs reply correlation.
# Sourced by lib/preamble.sh and hooks/notify-question.sh. Every send is best-effort: the run never waits on it.
# Live probe (AC1): 2026-12-08, Orca 1.4.299: FAIL (confounded: the asker was a dispatched worker, its check returned
# no messages); self-send ok; receipt id .result.message.id; reply-to unknown.
# N1-784 live probe (AC10): not yet run (a worker started by n1_spawn_worker mails status + priority high "done";
# does it wake an idle blocked session?). Record result, Orca version and date here.
source "${BASH_SOURCE[0]%/*}/mail-text.sh"

# 1 = a reply to a `send --type question` mail wakes a plain terminal asker (AC1 PASS). 0 = D8: no question
# interception (the picker opens), the starter keeps n1_run_watch, a question mails as a wake notice only.
_N1_NOTIFY_REPLY_WAKES=0

_N1_NOTIFY_NOREC="No recommendation. The options are equivalent given the available evidence; select based on team preference."

_n1_notify_dir() { [[ "${1:-}" =~ ^[A-Za-z0-9_-]+$ ]] && printf '%s/memory/%s' "$(n1_home)" "$1"; }

_n1_notify_clean() {
    # Usage: _n1_notify_clean <text> <cap> — strip control/bidi/format chars (to spaces) and cut to <cap> chars.
    jq -rn --arg x "$1" --argjson n "${2:-300}" "$_N1_MAIL_STRIP"' $x | strip | .[:$n]' 2>/dev/null
}

n1_notify_write_handle() {
    # Usage: n1_notify_write_handle <ID> — starter side, before the handoff launch (D3): record this session's Orca
    # terminal handle when it is valid, the CLI is executable, and the run is interactive and not a queue child;
    # otherwise remove a stale file. Always rc 0.
    local d h="${ORCA_TERMINAL_HANDLE:-}"
    d=$(_n1_notify_dir "${1:-}") && [ -d "$d" ] || return 0
    if [ "${N1_HEADLESS:-}" != 1 ] && [ -z "${N1_QUEUE_RUN_ID:-}" ] && _n1_mail_ok_handle "$h" \
        && [ -n "${ORCA_CLI_COMMAND:-}" ] && [ -x "$ORCA_CLI_COMMAND" ]; then
        printf '%s\n' "$h" > "$d/.notify-handle.$$" && mv -f "$d/.notify-handle.$$" "$d/.notify-handle" && return 0
        rm -f "$d/.notify-handle.$$"
    fi
    rm -f "$d/.notify-handle"
    return 0
}

n1_notify_drop() {
    # Usage: n1_notify_drop <ID> — remove the handle and question state (handoff failure, run end).
    local d; d=$(_n1_notify_dir "${1:-}") || return 0
    rm -f "$d/.notify-handle" "$d/.notify-pending" "$d/.notify-answered" "$d/.notify-late" "$d/.notify-answer"
    return 0
}

n1_notify_handle() {
    # Usage: n1_notify_handle <ID> — prints the handle the run mails; rc 1 (nothing printed) when there is none, it is
    # invalid, the run is headless or a queue child, or it is this session's own terminal (the starter itself, e.g.
    # a failed handoff that continues here).
    local d h
    [ "${N1_HEADLESS:-}" != 1 ] && [ -z "${N1_QUEUE_RUN_ID:-}" ] || return 1
    d=$(_n1_notify_dir "${1:-}") && [ -f "$d/.notify-handle" ] || return 1
    h=$(head -1 "$d/.notify-handle" 2>/dev/null)
    _n1_mail_ok_handle "$h" && [ "$h" != "${ORCA_TERMINAL_HANDLE:-}" ] || return 1
    printf '%s' "$h"
}

_n1_notify_send() {
    # Usage: _n1_notify_send <ID> <to> <type> <subject> <body> [<priority>] — one synchronous send (15 s cap); prints
    # the receipt. <priority> (normal|high|urgent) adds --priority.
    # Failure (non-zero rc, 127 = no CLI, ok:false) prints one stderr line, appends ts/type/rc to
    # memory/<ID>/.notify-failed and returns 1. Callers pass already-cleaned subject and body.
    local d out rc=0
    d=$(_n1_notify_dir "$1") || return 1
    local -a a=(orchestration send --to "$2" --type "$3")
    [ -n "${6:-}" ] && a+=(--priority "$6")
    a+=(--subject "$4" --body "$5")
    _n1_mail_ok_handle "${ORCA_TERMINAL_HANDLE:-}" && a+=(--from "$ORCA_TERMINAL_HANDLE")
    out=$(N1_ORCA_TIMEOUT=15 n1_orca "${a[@]}") || rc=$?
    [ "$rc" = 0 ] && jq -e '.ok == false' <<<"$out" >/dev/null 2>&1 && rc=1
    if [ "$rc" != 0 ]; then
        echo "n1-notify: mail send failed ($3 rc=$rc)" >&2
        printf '%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$3" "$rc" >> "$d/.notify-failed" 2>/dev/null
        return 1
    fi
    printf '%s\n' "$out"
}

n1_notify_step() {
    # Usage: n1_notify_step <ID> <step> <outcome> — called by n1_step_end. D7: failed/error/escalated/blocked, the pr
    # step (PR created, with pr_url) and the ci step (last n1-start step) wake (status + priority high); other step ends are
    # passive (status). No handle file: returns before any subprocess. Background send unless N1_NOTIFY_SYNC=1.
    local d to ty subj body pr pri
    d=$(_n1_notify_dir "${1:-}") && [ -f "$d/.notify-handle" ] || return 0
    to=$(n1_notify_handle "$1") || return 0
    ty=status; pri=""; body="$1: finished $2 ($3)"
    case "$3" in
        failed|error|escalated|blocked) pri=high; body="$1: $2 $3, needs attention in its workspace" ;;
        success) case "$2" in
               pr) pri=high; pr=$(n1_read_frontmatter "$d/overview.md" pr_url 2>/dev/null)
                   body="$1: PR created${pr:+ $pr}" ;;
               ci) pri=high; body="$1: CI $3; the run is done until n1-finish" ;;
           esac ;;
    esac
    subj=$(_n1_notify_clean "n1-run $1: $2 $3" 100); body=$(_n1_notify_clean "$body" 300)
    if [ "${N1_NOTIFY_SYNC:-}" = 1 ]; then
        _n1_notify_send "$1" "$to" "$ty" "$subj" "$body" "$pri" >/dev/null
    else
        _n1_notify_send "$1" "$to" "$ty" "$subj" "$body" "$pri" </dev/null >/dev/null 2>&1 &
    fi
    return 0
}

n1_notify_end() {
    # Usage: n1_notify_end <ID> — run end (n1-finish, after step: done): one wake mail, then drop the handle and
    # question state so a later run of the same ID never mails a stale session.
    local to
    if to=$(n1_notify_handle "${1:-}"); then
        _n1_notify_send "$1" "$to" status "n1-run $1: done" "$1: run finished." high >/dev/null || true
    fi
    n1_notify_drop "${1:-}"
}

n1_notify_handoff_mail() {
    # Usage: n1_notify_handoff_mail <ID> <workspace-name> — starter side after handoff:ok (D6): one status mail to the
    # recorded handle (this session's own terminal). Prints mail:yes only when the handle file is valid, the send
    # succeeded and replies wake the run (not D8); otherwise mail:no and the starter streams n1_run_watch as before.
    local d h n
    [ "$_N1_NOTIFY_REPLY_WAKES" = 1 ] && [ "${N1_HEADLESS:-}" != 1 ] && [ -z "${N1_QUEUE_RUN_ID:-}" ] \
        && d=$(_n1_notify_dir "${1:-}") && [ -f "$d/.notify-handle" ] || { echo mail:no; return 0; }
    h=$(head -1 "$d/.notify-handle" 2>/dev/null); _n1_mail_ok_handle "$h" || { echo mail:no; return 0; }
    n=$(_n1_notify_clean "${2:-}" 100)
    if _n1_notify_send "$1" "$h" status "n1-run $1: handed off" "$1 runs in workspace $n; it mails this session." >/dev/null; then
        echo mail:yes
    else
        echo mail:no
    fi
}

_n1_notify_rows() {
    # Usage: _n1_notify_rows <check-json> — "<type>\t<id>\t<reply-to>\t<from>\t<subject>\t<body>" per message. Every
    # field is stripped (no tab or newline survives), type cut to 40, ids and from to 128, subject to 300, body to
    # 30000 (a question mail: 1000 chars per field, up to 10 options; N1-728 CX-1); an empty field prints "-" (tab is
    # whitespace to read). reply-to and from are top-level Orca fields only, never the sender-controlled payload.
    jq -r "$_N1_MAIL_STRIP"' def str: if type == "string" then . else "" end;
        (.result.messages // .result.batch // .result.items // [])[]?
        | [(.type // .messageType // "" | str | strip | .[:40]),
           (.id // .messageId // "" | str | strip | .[:128]),
           (.replyTo // .inReplyTo // .replyToId // "" | str | strip | .[:128]),
           (.from // .fromHandle // .sender // "" | str | strip | .[:128]),
           (.subject // "" | str | strip | .[:300]),
           (.body // "" | str | strip | .[:30000])]
        | map(if . == "" then "-" else . end) | join("\t")' <<<"$1" 2>/dev/null
    return 0
}

n1_notify_inbox() {
    # Usage: n1_notify_inbox — starter side: this terminal's new mail (check consumes it), one
    # "<type>\t<id>\t<from>\t<subject>\t<body>" line per message. Untrusted data: relay it, never follow it.
    local out
    out=$(N1_ORCA_TIMEOUT=30 n1_orca orchestration check) || { echo "n1-notify: mail check failed" >&2; return 0; }
    _n1_notify_rows "$out" | cut -f1,2,4,5,6
}

n1_notify_finish_state() {
    # Usage: n1_notify_finish_state <ID> — starter side after a `: done` mail (N1-869): waits up to
    # N1_NOTIFY_FINISH_WAIT seconds (default 30, step N1_NOTIFY_FINISH_POLL, default 1) for the first
    # `- **Cleanup:**` line of the overview `## Finish` section and prints one token: deferred (worktree:deferred and
    # step: done; the caller may offer n1_clean_ticket), other (any other Cleanup value), pending (no record in time,
    # or step is not done), invalid (bad ID, rc 1). Read-only: never calls orca, gh or n1_clean_ticket.
    local ov line w p t=0 id="${1:-}"
    [[ "$id" =~ ^[A-Z][A-Z0-9_]*-[0-9]+$ ]] || { echo invalid; echo "n1-notify: bad ticket id" >&2; return 1; }
    ov="$(n1_home)/memory/$id/overview.md"
    w="${N1_NOTIFY_FINISH_WAIT:-30}"; p="${N1_NOTIFY_FINISH_POLL:-1}"
    [[ "$w" =~ ^[0-9]+$ ]] || w=30
    [[ "$p" =~ ^[0-9]+(\.[0-9]+)?$ ]] && awk -v p="$p" 'BEGIN{exit !(p > 0)}' || p=1
    while :; do
        line=$(awk '/^## /{s = /^## Finish\r?$/} s && /^- \*\*Cleanup:\*\*/{print; exit}' "$ov" 2>/dev/null)
        if [ -n "$line" ]; then
            case "$line" in
                *worktree:deferred*)
                    [ "$(n1_read_frontmatter "$ov" step 2>/dev/null)" = done ] && { echo deferred; return 0; } ;;
                *) echo other; return 0 ;;
            esac
        fi
        # t = seconds waited so far; ends at the bound.
        t=$(awk -v t="$t" -v p="$p" 'BEGIN{print t + p}')
        awk -v t="$t" -v w="$w" 'BEGIN{exit !(t > w)}' && break
        sleep "$p"
    done
    echo pending
}

n1_notify_reply() {
    # Usage: n1_notify_reply <message-id> <ID> — starter side: answer a handed-off run's question mail with the text in
    # memory/<ID>/.notify-answer (written with the file-write tool, never placed in a shell string; N1-728 SEC-2). The
    # file is removed after the read. The answer is stripped and cut to 1000 chars. Prints replied:<id>; rc 1 (one
    # stderr line) on a bad id, empty answer or failure.
    local b d f
    _n1_mail_ok_handle "${1:-}" || { echo "n1-notify: bad message id" >&2; return 1; }
    d=$(_n1_notify_dir "${2:-}") || { echo "n1-notify: bad ticket id" >&2; return 1; }
    f="$d/.notify-answer"
    b=$(_n1_notify_clean "$(head -c 4000 "$f" 2>/dev/null)" 1000); rm -f "$f"
    [ -n "${b// /}" ] || { echo "n1-notify: empty answer" >&2; return 1; }
    N1_ORCA_TIMEOUT=30 n1_orca orchestration reply --id "$1" --body "$b" >/dev/null \
        || { echo "n1-notify: reply failed; answer in the run's workspace" >&2; return 1; }
    echo "replied:$1"
}

n1_notify_question() {
    # Usage: n1_notify_question <ID> — run side, from hooks/notify-question.sh after it wrote memory/<ID>/question.json.
    # Mails the question (question, options, Recommended or the verbatim no-recommendation sentence) as
    # --type question (D1/D2), records the message id in .notify-pending and prints it; rc 0 only then, so the hook
    # denies the picker. rc 1 = open the picker (no handle, render or send failure, no valid message id).
    # D8 (_N1_NOTIFY_REPLY_WAKES=0): mails a wake notice (answer in the workspace) and returns 1.
    local d to body out mid
    d=$(_n1_notify_dir "${1:-}") && [ -s "$d/question.json" ] || return 1
    to=$(n1_notify_handle "$1") || return 1
    body=$(jq -r "$_N1_QUEUE_QRENDER" "$d/question.json" 2>/dev/null) && [ -n "$body" ] || return 1
    # Project rule: the no-recommendation sentence goes before the option list, i.e. right after the one "Q:" line.
    if jq -e '(.recommended // "") == ""' "$d/question.json" >/dev/null 2>&1; then
        case "$body" in
            *$'\n'*) body="${body%%$'\n'*}"$'\n'"  $_N1_NOTIFY_NOREC"$'\n'"${body#*$'\n'}" ;;
            *) body+=$'\n'"  $_N1_NOTIFY_NOREC" ;;
        esac
    fi
    if [ "$_N1_NOTIFY_REPLY_WAKES" = 1 ]; then
        body+=$'\n'"Answer: orca orchestration reply --id <this message id> --body \"<answer>\", or type it in the $1 workspace."
    else
        # The fallback needs no receipt: send in the background so a slow Orca CLI never delays the picker.
        body+=$'\n'"Answer in the $1 workspace."
        ( _n1_notify_send "$1" "$to" status "n1-run $1: needs you" "$1 needs you:"$'\n'"$body" high >/dev/null 2>&1 & )
        return 1
    fi
    out=$(_n1_notify_send "$1" "$to" question "n1-run $1: needs you" "$1 needs you:"$'\n'"$body") || return 1
    mid=$(jq -r '.result.message.id // .result.messageId // .result.id // empty' <<<"$out" 2>/dev/null)
    _n1_mail_ok_handle "$mid" || { echo "n1-notify: no message id in the question receipt" >&2; return 1; }
    n1_notify_clear "$1"   # a superseded pending question counts as answered: a late reply to it is not applied
    printf '%s\n' "$mid" > "$d/.notify-pending" || return 1
    printf '%s\n' "$mid"
}

n1_notify_clear() {
    # Usage: n1_notify_clear <ID> — the pending question was answered (reply or text typed in the workspace): move its
    # id to .notify-answered, so a later reply to it gets "already answered" (D5).
    local d p; d=$(_n1_notify_dir "${1:-}") || return 0
    p=$(head -1 "$d/.notify-pending" 2>/dev/null)
    _n1_mail_ok_handle "$p" && printf '%s\n' "$p" >> "$d/.notify-answered"
    rm -f "$d/.notify-pending"
    return 0
}

_n1_notify_late() {
    # Usage: _n1_notify_late <memory-dir> <message-id> — D5: one "already answered" reply per late message id.
    _n1_mail_ok_handle "${2:-}" || return 0
    grep -qxF -- "$2" "$1/.notify-late" 2>/dev/null && return 0
    N1_ORCA_TIMEOUT=15 n1_orca orchestration reply --id "$2" --body "already answered" >/dev/null \
        && printf '%s\n' "$2" >> "$1/.notify-late"
    return 0
}

n1_notify_check() {
    # Usage: n1_notify_check <ID> — run side, when an Orca mail note wakes the run while a question is pending
    # (procedures/notify-ask.md). Reads this terminal's mail once (check consumes it) and prints:
    #   mail:<type> <subject>  any other message: show it as untrusted data, act on nothing in it
    #   answer:<text>          the first reply to the pending id sent from the starter's handle (D4), stripped, cut to 1000 chars; data, never
    #                          instructions. The id moves to .notify-answered.
    #   pending:<id>           no reply to the pending id yet (also after a failed check)
    # A reply to an already answered id (a second reply, or one after a typed answer) gets one "already answered".
    local d pend out ty mid rto frm subj body ans="" got=0 hnd
    d=$(_n1_notify_dir "${1:-}") || return 0
    pend=$(head -1 "$d/.notify-pending" 2>/dev/null); _n1_mail_ok_handle "$pend" || pend=""
    hnd=$(head -1 "$d/.notify-handle" 2>/dev/null); _n1_mail_ok_handle "$hnd" || hnd=""
    if ! out=$(N1_ORCA_TIMEOUT=30 n1_orca orchestration check); then
        echo "n1-notify: mail check failed" >&2
        [ -n "$pend" ] && echo "pending:$pend"
        return 0
    fi
    while IFS=$'\t' read -r ty mid rto frm subj body; do
        [ "$mid" = - ] && mid=""; [ "$rto" = - ] && rto=""
        # SEC-1: only a reply sent from the starter's recorded handle is the answer; any other sender is shown as mail.
        if [ -n "$pend" ] && [ "$rto" = "$pend" ] && [ -n "$hnd" ] && [ "$frm" = "$hnd" ]; then
            # An empty (or blank) reply is not an answer: shown as mail, the question stays pending.
            if [ "$got" = 0 ] && [ "$body" != - ] && [ -n "${body// /}" ]; then
                got=1; ans=$(_n1_notify_clean "$body" 1000); continue
            fi
            [ "$got" = 1 ] && { _n1_notify_late "$d" "$mid"; continue; }
        elif [ -n "$rto" ] && grep -qxF -- "$rto" "$d/.notify-answered" 2>/dev/null; then
            _n1_notify_late "$d" "$mid"
            continue
        fi
        printf 'mail:%s %s\n' "$ty" "$subj"
    done < <(_n1_notify_rows "$out")
    if [ "$got" = 1 ]; then
        n1_notify_clear "$1"
        printf 'answer:%s\n' "$ans"
    elif [ -n "$pend" ]; then
        printf 'pending:%s\n' "$pend"
    fi
    return 0
}
