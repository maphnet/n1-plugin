#!/usr/bin/env bash
# Shared Orca mail text (N1-726, N1-728): the handle/id check and the strip/render jq defs used by the queue
# session mail (lib/queue.sh) and the handed-off run mail (lib/notify.sh). Sourced, never executed.

# Orca terminal handle / message id check; same pattern as _n1_orca_id (lib/orca-queue.sh). Rejects newlines,
# so a value can never break frontmatter or a tab-separated row.
_n1_mail_ok_handle() { [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$ ]]; }

# jq def: control, bidi and format characters become spaces (same class as _N1_QUEUE_QRENDER).
_N1_MAIL_STRIP='def strip: tostring | gsub("[\u0000-\u001f\u007f-\u009f‎‏  ‪-‮⁦-⁩؜­​-‍⁠-⁤﻿\\x{E0000}-\\x{E007F}]"; " ");'

# N1-726: shared by n1_queue_watch and the session mail (_n1_queue_mail) so both print the same text.
# _N1_QUEUE_QRENDER renders a mirrored question object (N1-55 question file, N1-60 packed reason).
_N1_QUEUE_QRENDER='def s: tostring | gsub("[\u0000-\u001f\u007f-\u009f\u200e\u200f\u2028\u2029\u202a-\u202e\u2066-\u2069\u061c\u00ad\u200b-\u200d\u2060-\u2064\ufeff\\x{E0000}-\\x{E007F}]"; " ") | .[:1000];
                (.rationale // "" | s) as $r | (.recommended // "" | s) as $rec
                | "  Q: \(.question | s)",
                  (select($rec == "" and $r != "") | "  \($r)"),
                  (((.alternatives | objects) // {}) as $alt | .options | arrays | .[:10] | .[] | "  - \(s)", ($alt[.]? // empty | s | select(. != "") | "      \(.)")),
                  (select($rec != "") | "  Recommended: \($rec)\(if $r != "" then " — \($r)" else "" end)")'
# _N1_QUEUE_FIELDS_JQ: one event object -> [event, ticket, outcome, pr, session, reason, full reason, ts], every field
# stripped of control and format characters. N1-60 [CR-4]: a packed-question reason is already capped at write time
# (escalate(): 2000 chars/field, <=10 options); the 300-cap is only for plain-text reasons and the other fields.
_N1_QUEUE_FIELDS_JQ='[.event, .ticket, .outcome, .pr, .session, .reason, .ts]
    | map(tostring | gsub("[\u0000-\u001f\u007f-\u009f\u200e\u200f\u2028\u2029\u202a-\u202e\u2066-\u2069\u061c\u00ad\u200b-\u200d\u2060-\u2064\ufeff\\x{E0000}-\\x{E007F}]"; " ")) as $arr
    | (($arr[5] | fromjson? | objects | has("question")) // false) as $packed
    | ($arr[0:5] | map(.[:300])) + [if $packed then $arr[5] else $arr[5][:300] end, $arr[5], $arr[6][:40]]'
