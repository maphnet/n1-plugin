#!/usr/bin/env bash
# PreToolUse hook (AskUserQuestion): set the unread dot on the run's Orca workspace card while an
# interactive N1 run waits for an answer (N1-224). No desktop toast.
# N1-728: in a handed-off run whose starter recorded memory/<ID>/.notify-handle, a single question is mailed to the
# starter and the picker is denied (the run ends its turn; procedures/notify-ask.md). Every other path, and any
# failure of that path, exits 0 with no stdout, so the picker opens as before (fail-open).
set -u
INPUT=$(cat)
[ "${N1_HEADLESS:-}" = "1" ] && exit 0
[ -n "${N1_QUEUE_RUN_ID:-}" ] && exit 0
[ -n "${ORCA_CLI_COMMAND:-}" ] || exit 0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/config.sh" 2>/dev/null || exit 0
source "${SCRIPT_DIR}/../lib/host.sh" 2>/dev/null || exit 0
source "${SCRIPT_DIR}/../lib/frontmatter.sh" 2>/dev/null || exit 0
# N1-225: an Orca queue child is unattended; its questions reach the queue through Orca ask.
command -v jq >/dev/null 2>&1 || exit 0
sid=$(jq -r '.session_id // empty' <<<"$INPUT" 2>/dev/null) || true
source "${SCRIPT_DIR}/../lib/orca-queue.sh" 2>/dev/null && n1_orca_child_env "${CLAUDE_PROJECT_DIR:-$PWD}" "$sid" && exit 0
[ -n "$sid" ] && export N1_SESSION_ID="$sid"
run=$(n1_active_run_file) && [ -f "$run" ] || exit 0
# Only this session's keyed pointer; the unkeyed fallback may belong to a crashed run.
case "$run" in */active-run.json) exit 0 ;; esac
id=$(jq -r '.ticketId // empty' "$run" 2>/dev/null)
case "$id" in ""|*[!A-Za-z0-9_-]*) exit 0 ;; esac
step=$(n1_read_frontmatter "$(n1_home)/memory/$id/overview.md" step)
# N1-664: mirror the first question for the starting session's n1_run_watch, in the shape of the
# queue's .question-<ticket>.json. Queue children and headless runs exited above. Fail-open.
qdir="$(n1_home)/memory/$id"
[ -d "$qdir" ] && jq -c --arg t "$id" --arg s "${step:-}" '.tool_input.questions[0] | select(.question)
    | def bare: sub(" ?\\(Recommended\\)$"; "");
    {ticket: $t, step: $s, question,
     options: [.options[]?.label | bare],
     recommended: ([.options[]?.label | select(endswith("(Recommended)")) | bare][0] // ""),
     alternatives: ([.options[]? | {key: (.label | bare), value: (.description // "")}] | from_entries)}' \
    <<<"$INPUT" > "$qdir/.question.json.$$" 2>/dev/null && [ -s "$qdir/.question.json.$$" ] \
    && mv -f "$qdir/.question.json.$$" "$qdir/question.json" 2>/dev/null
rm -f "$qdir/.question.json.$$" 2>/dev/null
# N1-728 D1: mail the question to the starting session and deny the picker. Only for one question whose text matches
# the question.json just written (never a stale file); a failed send or missing message id falls through to the picker.
qtext=$(jq -r '.tool_input.questions[0].question // empty' <<<"$INPUT" 2>/dev/null) || qtext=""
if [ -n "$qtext" ] && [ "$(jq -r '.tool_input.questions | length' <<<"$INPUT" 2>/dev/null)" = 1 ] \
    && [ "$(jq -r '.question // empty' "$qdir/question.json" 2>/dev/null)" = "$qtext" ] \
    && source "${SCRIPT_DIR}/../lib/notify.sh" 2>/dev/null && mid=$(n1_notify_question "$id" 2>/dev/null); then
    jq -cn --arg r "Question mailed to the starting session as Orca message $mid. Do not ask it again as a picker. Print the question, its options and the Recommended option (or the no-recommendation sentence) in this terminal, then end your turn. The next input is the answer: text typed here, or an Orca mail note (then follow ${SCRIPT_DIR%/hooks}/skills/n1-start/procedures/notify-ask.md)." \
        '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
fi
if [ -n "${ORCA_CLI_COMMAND:-}" ]; then
    cwd=$(jq -r '.cwd // empty' <<<"$INPUT" 2>/dev/null) || cwd=""
    ( cd "${cwd:-.}" 2>/dev/null && n1_orca_sync "waiting: ${step:-answer}" --unread ) >/dev/null 2>&1 &
fi
exit 0
