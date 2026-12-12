#!/usr/bin/env bash
# N1-698/N1-700: deterministic helpers for the n1-groom skill (pool, ledger, carry forward, Suggest commands, PLAN.md).
# No tracker calls: the skill runs the queries and feeds rows back.
# Requires lib/config.sh (n1_config_val, n1_tag_label, _n1_nopr_base). Sourced explicitly by the skill after the preamble.
# Ledger: ${N1_HOME}/groom/ledger.tsv, columns: key updated verdict bucket gated_until files sha date applied reason.

N1_GROOM_PAGE_SIZE=50
# N1-782: deep check for tickets created more than N1_GROOM_OLD_DAYS ago; carried rows whose ledger date is more than
# N1_GROOM_REVERIFY_DAYS old are verified again, at most N1_GROOM_REVERIFY_CAP per session.
N1_GROOM_OLD_DAYS=30
N1_GROOM_REVERIFY_DAYS=30
N1_GROOM_REVERIFY_CAP=30
_N1_GROOM_COLS="key updated verdict bucket gated_until files sha date applied reason"
_N1_GROOM_KEY_RE='^[A-Z][A-Z0-9_]*-[0-9]+$'

n1_groom_page_size() { printf '%s\n' "$N1_GROOM_PAGE_SIZE"; }

# n1_groom_page_done <count> — rc 0 when the page was the last one (fewer rows than the page size).
n1_groom_page_done() { [ "${1:-0}" -lt "$N1_GROOM_PAGE_SIZE" ] 2>/dev/null; }

# n1_groom_pool_jql <project_key> [last_key] [filter_clause] — line 1: main query; line 2 (service only): label-only query.
# N1-771: filter_clause (from n1_groom_filter_clause) is added to every line; the service clause is never replaced.
# rc 2 and no output on an invalid project key, last key or filter clause.
n1_groom_pool_jql() {
    local proj="${1:-}" last="${2:-}" filter="${3:-}" todo status label tail_ clause
    local fre='^(created|updated) >= -[1-9][0-9]{0,4}[hd]$'
    [[ "$proj" =~ ^[A-Z][A-Z0-9_]*$ ]] || return 2
    [ -z "$last" ] || [[ "$last" =~ $_N1_GROOM_KEY_RE ]] || return 2
    [ -z "$filter" ] || [[ "$filter" =~ $fre ]] || return 2
    todo=$(n1_config_val '.tracker.statuses.todo' | tr -d '\000-\037' | sed 's/[\\"]/\\&/g')
    if [ -n "$todo" ]; then status="(statusCategory = \"To Do\" OR status = \"$todo\")"
    else status='statusCategory = "To Do"'; fi
    tail_="${filter:+ AND $filter}"
    [ -z "$last" ] || tail_="$tail_ AND key > \"$last\""
    tail_="$tail_ ORDER BY key ASC"
    label=$(n1_tag_label)
    if [ -z "$label" ]; then
        printf 'project = %s AND %s%s\n' "$proj" "$status" "$tail_"
        return 0
    fi
    clause=$(n1_groom_service_clause)
    printf 'project = %s AND %s AND %s%s\n' "$proj" "$status" "$clause" "$tail_"
    printf 'project = %s AND %s AND labels = "%s"%s\n' "$proj" "$status" "$label" "$tail_"
}

# n1_groom_filter_clause <text> — N1-771: translate "created|updated last <N> hour(s)|day(s)|week(s)" (case-insensitive,
# N 1-9999) into `created|updated >= -<N>h|d`; weeks become N*7 days. Output is built from constants and the validated
# number only, never the input text. rc 2 and no output for anything else (operators, quotes, other words, N=0).
n1_groom_filter_clause() {
    local t n u re='^(created|updated) last ([1-9][0-9]{0,3}) (hour|hours|day|days|week|weeks)$'
    t=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -s '[:blank:]' ' ' | sed 's/^ //; s/ $//')
    [[ "$t" =~ $re ]] || return 2
    n=${BASH_REMATCH[2]}
    case "${BASH_REMATCH[3]}" in
        hour|hours) u=h ;;
        day|days) u=d ;;
        *) u=d; n=$((n * 7)) ;;
    esac
    printf '%s >= -%s%s\n' "${BASH_REMATCH[1]}" "$n" "$u"
}

# n1_groom_service_clause — the service JQL clause `(labels = "<label>" OR summary ~ "\"<service>\"")`, or nothing when
# tagging is off. Used by n1_groom_pool_jql and by the bare n1-refine pick (skills/n1-refine/steps/00-pick.md). Always rc 0.
n1_groom_service_clause() {
    local label name sj
    label=$(n1_tag_label)
    [ -n "$label" ] || return 0
    name=$(n1_config_val '.ticketTagging.service' | tr -d '\000-\037')
    sj=$(printf '%s' "$name" | sed 's/[\\"]/\\&/g' | sed 's/[\\"]/\\&/g')
    printf '%s\n' "(labels = \"$label\" OR summary ~ \"\\\"$sj\\\"\")"
}

n1_groom_ledger_path() { printf '%s/groom/ledger.tsv\n' "${N1_HOME:-$(n1_home)}"; }

# n1_groom_ledger_upsert <rows_file> — rows: tab-separated, 10 columns, reason last. A line that does not start a row
# (key-shaped first field, >= 9 columns) continues the previous row's reason. Tabs/newlines/CR in the reason become spaces;
# control bytes in columns 1-9 become spaces. rc 2 and nothing written on a bad applied value, a sha that is not 7-64
# lowercase hex, a gated_until that is not YYYY-MM-DD, a key-shaped short row (2-8 columns), no valid row, or an
# unreadable rows file.
n1_groom_ledger_upsert() {
    local rows="${1:-}" ledger dir tmp norm today
    [ -f "$rows" ] || return 2
    ledger=$(n1_groom_ledger_path); dir=$(dirname "$ledger")
    mkdir -p "$dir" || return 2
    today=$(date -u +%F)
    norm=$(mktemp "$dir/.norm.XXXXXX") || return 2
    tmp=$(mktemp "$dir/.ledger.XXXXXX") || { rm -f "$norm"; return 2; }
    if ! awk -F'\t' -v OFS='\t' -v today="$today" '
        function flush(   i, r) {
            if (!have) return
            gsub(/[ ]+$/, "", reason)
            print k[1], k[2], k[3], k[4], k[5], k[6], k[7], (k[8] == "" ? today : k[8]), k[9], reason
            n++; have = 0
        }
        { gsub(/\r/, " ") }
        $1 ~ /^[A-Z][A-Z0-9_]*-[0-9]+$/ && NF >= 2 && NF < 9 { bad = 1; exit }
        $1 ~ /^[A-Z][A-Z0-9_]*-[0-9]+$/ && NF >= 9 {
            for (i = 1; i <= 9; i++) gsub(/[\001-\037]/, " ", $i)
            if ($9 != "0" && $9 != "1") { bad = 1; exit }
            if ($7 != "" && $7 !~ /^[0-9a-f]+$/ || length($7) > 64 || ($7 != "" && length($7) < 7)) { bad = 1; exit }
            if ($5 != "" && $5 !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) { bad = 1; exit }
            flush(); have = 1
            for (i = 1; i <= 9; i++) k[i] = $i
            reason = ""
            for (i = 10; i <= NF; i++) reason = reason (i > 10 ? " " : "") $i
            next
        }
        have { gsub(/\t/, " "); reason = reason " " $0 }
        END { if (!bad) flush(); if (bad || n == 0) exit 2 }
    ' "$rows" > "$norm"; then
        rm -f "$norm" "$tmp"; return 2
    fi
    if ! awk -F'\t' -v OFS='\t' '
        NR == FNR { if (!($1 in new)) order[++m] = $1; new[$1] = $0; next }
        { if ($1 in new) { print new[$1]; done[$1] = 1 } else print }
        END { for (i = 1; i <= m; i++) if (!(order[i] in done)) print new[order[i]] }
    ' "$norm" "$( [ -f "$ledger" ] && printf '%s' "$ledger" || printf /dev/null )" > "$tmp"; then
        rm -f "$norm" "$tmp"; return 2
    fi
    rm -f "$norm"
    mv "$tmp" "$ledger"
}

# n1_groom_ledger_read <key> [column] — full row or one field by column name; rc 1 when absent.
n1_groom_ledger_read() {
    local key="${1:-}" col="${2:-}" ledger idx=0 c i=0
    ledger=$(n1_groom_ledger_path)
    [ -f "$ledger" ] || return 1
    if [ -n "$col" ]; then
        for c in $_N1_GROOM_COLS; do i=$((i+1)); [ "$c" = "$col" ] && idx=$i; done
        [ "$idx" -gt 0 ] || return 2
    fi
    awk -F'\t' -v k="$key" -v idx="$idx" '
        $1 == k { print (idx ? $idx : $0); found = 1; exit }
        END { exit found ? 0 : 1 }
    ' "$ledger"
}

# n1_groom_head [--fetch] — default-branch SHA (empty when unresolvable).
n1_groom_head() {
    local out
    out=$(_n1_nopr_base "$@")
    printf '%s\n' "${out#*$'\t'}"
}

# n1_groom_ages <pool_file> — N1-782: "<key><TAB><days>" per pool row whose 5th column (created) starts with a valid
# YYYY-MM-DD; days since that date (UTC). Rows without one (4-column rows, bad dates) print nothing. Always rc 0.
n1_groom_ages() {
    local pool="${1:-}" key c now t
    [ -f "$pool" ] || return 0
    now=$(date -u -d "$(date -u +%F)" +%s)
    while IFS=$'\t' read -r key _ _ _ c _; do
        [[ "$key" =~ $_N1_GROOM_KEY_RE && "$c" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2} ]] || continue
        t=$(date -u -d "${c:0:10}" +%s 2>/dev/null) || continue
        printf '%s\t%s\n' "$key" $(( (now - t) / 86400 ))
    done < "$pool"
    return 0
}

# n1_groom_carry <pool_file> <head_sha> — pool_file: key<TAB>updated[<TAB>...]. Prints "<key> carry <verdict>" or
# "<key> verify <cause>" (new, ticket-updated, files-changed, gated-due, reverify-due); verify-new lines first.
# reverify-due (N1-782): a row that would carry and whose ledger date is older than N1_GROOM_REVERIFY_DAYS; at most
# N1_GROOM_REVERIFY_CAP per call, oldest date first (pool order on ties); the rest stay carry. Always rc 0.
n1_groom_carry() {
    local pool="${1:-}" head="${2:-}" ledger today cutoff key upd cause f d i
    local -A L_UPD L_VER L_GATE L_FILES L_SHA L_DATE DIFF DIFFOK
    local -a first=() rest=() due=() files
    local SEP=$'\x1f'
    ledger=$(n1_groom_ledger_path); today=$(date -u +%F)
    cutoff=$(date -u -d "-$N1_GROOM_REVERIFY_DAYS days" +%F)
    if [ -f "$ledger" ]; then
        while IFS="$SEP" read -r key u v _b g fl s d _a _r; do
            L_UPD[$key]=$u; L_VER[$key]=$v; L_GATE[$key]=$g; L_FILES[$key]=$fl; L_SHA[$key]=$s; L_DATE[$key]=$d
        done < <(awk -F'\t' -v OFS="$SEP" '{ for (i = NF + 1; i <= 10; i++) $i = ""; $1 = $1; print }' "$ledger")
    fi
    [ -f "$pool" ] || return 0
    while IFS=$'\t' read -r key upd _; do
        [[ "$key" =~ $_N1_GROOM_KEY_RE ]] || continue
        if [ -z "${L_UPD[$key]+x}" ]; then first+=("$key verify new"); continue; fi
        cause=""
        if [ "${L_UPD[$key]}" != "$upd" ]; then cause=ticket-updated
        elif [ -n "${L_FILES[$key]}" ] && [ "${L_SHA[$key]}" != "$head" ]; then
            if ! [[ "${L_SHA[$key]}" =~ ^[0-9a-f]{7,64}$ && "$head" =~ ^[0-9a-f]{7,64}$ ]]; then cause=files-changed
            else
                if [ -z "${DIFFOK[${L_SHA[$key]}]+x}" ]; then
                    if DIFF[${L_SHA[$key]}]=$(git -c core.quotePath=false diff --no-renames --name-only --end-of-options "${L_SHA[$key]}" "$head" -- 2>/dev/null); then
                        DIFFOK[${L_SHA[$key]}]=1
                    else DIFFOK[${L_SHA[$key]}]=0; fi
                fi
                if [ "${DIFFOK[${L_SHA[$key]}]}" = 0 ]; then cause=files-changed
                else
                    IFS=, read -ra files <<< "${L_FILES[$key]}"
                    for f in "${files[@]}"; do
                        if [ -n "$f" ] && printf '%s\n' "${DIFF[${L_SHA[$key]}]}" | grep -Fxq -- "$f"; then cause=files-changed; break; fi
                    done
                fi
            fi
        fi
        if [ -z "$cause" ] && [ -n "${L_GATE[$key]}" ] && { ! [[ "${L_GATE[$key]}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || ! [[ "${L_GATE[$key]}" > "$today" ]]; }; then cause=gated-due; fi
        if [ -n "$cause" ]; then rest+=("$key verify $cause"); continue; fi
        d=${L_DATE[$key]}
        if [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && "$d" < "$cutoff" ]]; then due+=("$d$SEP${#rest[@]}$SEP$key"); fi
        rest+=("$key carry ${L_VER[$key]}")
    done < "$pool"
    if [ "${#due[@]}" -gt 0 ]; then
        while IFS="$SEP" read -r d i key; do rest[$i]="$key verify reverify-due"
        done < <(printf '%s\n' "${due[@]}" | sort -t "$SEP" -k1,1 -k2,2n | head -n "$N1_GROOM_REVERIFY_CAP")
    fi
    [ "${#first[@]}" -eq 0 ] || printf '%s\n' "${first[@]}"
    [ "${#rest[@]}" -eq 0 ] || printf '%s\n' "${rest[@]}"
    return 0
}

# n1_groom_suggest <rank.tsv> <rows.tsv> <applied.md> [<labeled.tsv>] — prints the Suggest step's follow-up commands and launches
# nothing. Ready = rank bucket Now or Next, fit yes (from the rows.tsv reason prefix; any class, the n1-queue --plan pre-scan
# handles stop-list classes), and an applied.md result starting "ok" or no applied.md row. Groups, in this order (an empty group prints nothing):
#   /n1:n1-queue <keys> --plan          ready Now tickets in rank order whose parent gets no --story command
#   /n1:n1-queue --story <ID> --plan    per parent with >= 2 ready Now/Next children and no unfit Now/Next child
#   /n1:n1-refine                       once, when a REFINE row (premise-flagged ones included) is not in the optional 4th
#                                       arg labeled.tsv with a non-ok result; the bare call lists the need-refine tickets
#   /n1:n1-refine <KEY>                 per non-premise REFINE row whose labeled.tsv result is not ok (the picker cannot list it)
#   /n1:n1-refine <KEY> --investigate   a REFINE row whose reason (after the class=..; ev=..; sum=..; fitwhy=..; prefix) starts with "premise:"
#   Run attended: /n1:n1-start <KEY>    Now tickets with fit=no; the fit reason (fitwhy=, else "not fit for unattended run") on the next line
#   Not applied (...): <keys>           Now/Next tickets whose applied.md result is not ok (failed, skipped), except a
#                                       `Move to Backlog` row with `skipped: no transition`: the ticket stayed in To Do, unchanged
# Missing files read as empty; rows whose first field is not a ticket key are skipped. Always rc 0.
n1_groom_suggest() {
    local rank="${1:-}" rows="${2:-}" applied="${3:-}" labeled="${4:-}"
    [ -f "$labeled" ] || labeled=/dev/null
    [ -f "$rank" ] || rank=/dev/null
    [ -f "$rows" ] || rows=/dev/null
    [ -f "$applied" ] || applied=/dev/null
    awk -F'\t' -v KRE="$_N1_GROOM_KEY_RE" '
        { sub(/\r$/, "") }
        $1 !~ KRE { next }
        phase == 1 {
            r = $10; f = "yes"
            if (match(r, /fit=[a-z]+/)) f = substr(r, RSTART + 4, RLENGTH - 4)
            fit[$1] = f
            w = ""
            if (match(r, /fitwhy=[^;]*/)) w = substr(r, RSTART + 7, RLENGTH - 7)
            sub(/^ +/, "", w); sub(/ +$/, "", w)
            why[$1] = w
            if ($3 == "REFINE" && !($1 in isref)) {
                isref[$1] = 1
                while (match(r, /^[a-z_]+=[^;]*; ?/)) r = substr(r, RLENGTH + 1)
                if (tolower(r) ~ /^premise:/) inv[++ni] = $1; else ref[++nr] = $1
            }
            next
        }
        phase == 2 { res[$1] = $3; act[$1] = $2; next }
        phase == 4 { if ($2 !~ /^ok/) nolab[$1] = 1; next }
        phase == 3 {
            if (($2 != "Now" && $2 != "Next") || ($1 in seen)) next
            seen[$1] = 1; k = $1; p = ($5 ~ KRE) ? $5 : ""
            if ((k in res) && res[k] !~ /^ok/ && !(res[k] ~ /^skipped: no transition/ && act[k] == "Move to Backlog")) { un = un " " k; if (p != "") bad[p] = 1; next }
            f = (k in fit) ? fit[k] : "yes"
            if (f == "no") {
                if (p != "") bad[p] = 1
                if ($2 == "Now") { ak[++na] = k; ar[na] = (why[k] != "") ? why[k] : "not fit for unattended run" }
                next
            }
            if (p != "") { if (!(p in cnt)) po[++np] = p; cnt[p]++ }
            if ($2 == "Now") { nk[++nn] = k; npar[nn] = p }
        }
        END {
            for (i = 1; i <= np; i++) if (cnt[po[i]] >= 2 && !(po[i] in bad)) story[po[i]] = 1
            l = ""; for (i = 1; i <= nn; i++) if (!(npar[i] in story)) l = l " " nk[i]
            if (l != "") print "/n1:n1-queue" l " --plan"
            for (i = 1; i <= np; i++) if (po[i] in story) {
                print "/n1:n1-queue --story " po[i] " --plan"; print "  (runs every open Sub-task of " po[i] ")"
            }
            nb = 0; for (i = 1; i <= nr; i++) if (!(ref[i] in nolab)) nb++
            for (i = 1; i <= ni; i++) if (!(inv[i] in nolab)) nb++
            if (nb > 0) print "/n1:n1-refine"
            for (i = 1; i <= nr; i++) if (ref[i] in nolab) print "/n1:n1-refine " ref[i]
            for (i = 1; i <= ni; i++) print "/n1:n1-refine " inv[i] " --investigate"
            if (na) { print "Run attended:"; for (i = 1; i <= na; i++) { print "/n1:n1-start " ak[i]; print "  (" ar[i] ")" } }
            if (un != "") print "Not applied (fix and re-run n1-groom):" un
        }
    ' phase=1 "$rows" phase=2 "$applied" phase=3 "$rank" phase=4 "$labeled"
    return 0
}

# n1_groom_label_keys <rows.tsv> <exclude-file> <has-label-file> — keys that get the need-refine label: REFINE rows of
# rows.tsv in file order, deduplicated, minus keys listed (one per line) in the exclude file (Close rows and Edit drops)
# or the has-label file (already labeled). Missing files read as empty. Always rc 0.
n1_groom_label_keys() {
    local rows="${1:-}" ex="${2:-}" has="${3:-}"
    [ -f "$rows" ] || rows=/dev/null
    [ -f "$ex" ] || ex=/dev/null
    [ -f "$has" ] || has=/dev/null
    awk -F'\t' -v KRE="$_N1_GROOM_KEY_RE" '
        { sub(/\r$/, ""); k = $1; gsub(/[ ]/, "", k) }
        FILENAME == ARGV[1] || FILENAME == ARGV[2] { if (k ~ KRE) skip[k] = 1; next }
        k ~ KRE && $3 == "REFINE" && !(k in skip) { skip[k] = 1; print k }
    ' "$ex" "$has" "$rows"
    return 0
}

# n1_groom_pick_rows <keys-file> <desc-dir> — one bare n1-refine row per valid key (one per line): key<TAB>summary<TAB>open point.
# Summary: the ledger sum= value, else <desc-dir>/<KEY>.txt (a plain summary written by the skill); whitespace collapsed,
# path-like tokens dropped, at most 200 characters; empty when both are empty. Open point: the ledger reason after every
# leading key=value; pair (rule of n1_groom_suggest); empty without a ledger row. Always rc 0.
# ponytail: path detection is a token heuristic (contains "/" or name.ext[:line]); widen the extension list if paths slip through.
n1_groom_pick_rows() {
    local keys="${1:-}" dir="${2:-}" key reason desc
    [ -f "$keys" ] || return 0
    while IFS= read -r key || [ -n "$key" ]; do
        key=${key//[[:space:]]/}
        [[ "$key" =~ $_N1_GROOM_KEY_RE ]] || continue
        reason=$(n1_groom_ledger_read "$key" reason 2>/dev/null) || reason=""
        desc=""; [ -f "$dir/$key.txt" ] && desc=$(cat "$dir/$key.txt")
        N1_PR="$reason" N1_PD="$desc" awk -v k="$key" 'BEGIN {
            r = ENVIRON["N1_PR"]; d = ENVIRON["N1_PD"]; s = ""
            if (match(r, /sum=[^;]*/)) s = substr(r, RSTART + 4, RLENGTH - 4)
            if (s ~ /^[ \t\r\n]*$/) s = d
            gsub(/[ \t\r\n]+/, " ", s)
            n = split(s, w, " "); s = ""
            for (i = 1; i <= n; i++) {
                if (w[i] ~ /\// || w[i] ~ /^[A-Za-z0-9_.-]+\.(sh|md|py|ts|tsx|js|json|yml|yaml|go|rs|java|rb|toml|txt)(:[0-9]+)?[,.;:)]*$/) continue
                s = s (s == "" ? "" : " ") w[i]
            }
            if (length(s) > 200) s = substr(s, 1, 200)
            while (match(r, /^[a-z_]+=[^;]*; ?/)) r = substr(r, RLENGTH + 1)
            gsub(/[ \t\r\n]+/, " ", r)
            print k "\t" s "\t" r
        }'
    done < "$keys"
    return 0
}

# n1_groom_plan <run_dir> <head_sha> — writes <run_dir>/PLAN.md from rows.tsv, rank.tsv, table.md, applied.md and
# suggest.txt (missing files read as empty). Line 1 is the summary the session-start hook prints:
# "summary: <date> | groomed <N> | closes <N> | Now: <K1, K2>" (Now: none when empty; date = run_dir basename).
# rc 2 when run_dir is missing or the write fails.
n1_groom_plan() {
    local d="${1:-}" head date groomed closes now tmp
    [ -d "$d" ] || return 2
    head=$(printf '%s' "${2:-}" | tr -d '\000-\037')
    date=$(basename "$d")
    groomed=$(awk -F'\t' -v re="$_N1_GROOM_KEY_RE" '$1 ~ re { n++ } END { print n + 0 }' "$d/rows.tsv" 2>/dev/null)
    closes=$(awk -F'\t' '$2 ~ /^Close/ && $3 ~ /^ok/ { n++ } END { print n + 0 }' "$d/applied.md" 2>/dev/null)
    now=$(awk -F'\t' -v re="$_N1_GROOM_KEY_RE" '$1 ~ re && $2 == "Now" { printf "%s%s", (n++ ? ", " : ""), $1 }' "$d/rank.tsv" 2>/dev/null)
    tmp=$(mktemp "$d/.plan.XXXXXX") || return 2
    {
        printf 'summary: %s | groomed %s | closes %s | Now: %s\n\n' "$date" "${groomed:-0}" "${closes:-0}" "${now:-none}"
        printf '# n1-groom %s\n\n## Verdicts\n\n' "$date"
        awk -F'\t' -v re="$_N1_GROOM_KEY_RE" '$1 ~ re && $3 != "" { if (!($3 in c)) o[++n] = $3; c[$3]++ }
            END { for (i = 1; i <= n; i++) printf "- %s: %d\n", o[i], c[o[i]] }' "$d/rows.tsv" 2>/dev/null
        printf '\n## Approved table\n\n'
        cat "$d/table.md" 2>/dev/null
        printf '\n## Applied log\n\n%s/applied.md: ok %s, failed %s, skipped %s\n' "$d" \
            "$(cut -f3 "$d/applied.md" 2>/dev/null | grep -c '^ok')" \
            "$(cut -f3 "$d/applied.md" 2>/dev/null | grep -c '^failed')" \
            "$(cut -f3 "$d/applied.md" 2>/dev/null | grep -c '^skipped')"
        printf '\n## Commands\n\n```text\n'
        if [ -s "$d/suggest.txt" ]; then cat "$d/suggest.txt"; else echo "No follow-up commands."; fi
        printf '```\n\n## Default branch\n\n%s\n' "${head:-unknown}"
    } > "$tmp" && mv "$tmp" "$d/PLAN.md" || { rm -f "$tmp"; return 2; }
}

# n1_groom_plan_line [n1_home] — the text after "summary: " in the latest <n1_home>/groom/<YYYY-MM-DD>/PLAN.md
# (default n1_home: $N1_HOME), control characters stripped, cut at 300 characters; prints nothing when there is
# none. Always rc 0.
n1_groom_plan_line() {
    local home="${1:-${N1_HOME:-}}" f latest="" line
    [ -n "$home" ] || return 0
    for f in "$home"/groom/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/PLAN.md; do [ -f "$f" ] && latest=$f; done
    [ -n "$latest" ] || return 0
    line=$(grep -m1 '^summary: ' "$latest" 2>/dev/null | tr -d '\000-\037\177')
    line=${line#summary: }
    [ -z "$line" ] || printf '%s\n' "${line:0:300}"
    return 0
}
