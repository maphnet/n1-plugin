#!/usr/bin/env bash
# N1-698: deterministic helpers for the n1-groom skill. No tracker calls: the skill runs the queries and feeds rows back.
# Requires lib/config.sh (n1_config_val, n1_tag_label, _n1_nopr_base). Sourced explicitly by the skill after the preamble.
# Ledger: ${N1_HOME}/groom/ledger.tsv, columns: key updated verdict bucket gated_until files sha date applied reason.

N1_GROOM_PAGE_SIZE=50
_N1_GROOM_COLS="key updated verdict bucket gated_until files sha date applied reason"
_N1_GROOM_KEY_RE='^[A-Z][A-Z0-9_]*-[0-9]+$'

n1_groom_page_size() { printf '%s\n' "$N1_GROOM_PAGE_SIZE"; }

# n1_groom_page_done <count> — rc 0 when the page was the last one (fewer rows than the page size).
n1_groom_page_done() { [ "${1:-0}" -lt "$N1_GROOM_PAGE_SIZE" ] 2>/dev/null; }

# n1_groom_pool_jql <project_key> [last_key] — line 1: main query; line 2 (service only): label-only query.
# rc 2 and no output on an invalid project or last key.
n1_groom_pool_jql() {
    local proj="${1:-}" last="${2:-}" todo status label name sj tail_ clause
    [[ "$proj" =~ ^[A-Z][A-Z0-9_]*$ ]] || return 2
    [ -z "$last" ] || [[ "$last" =~ $_N1_GROOM_KEY_RE ]] || return 2
    todo=$(n1_config_val '.tracker.statuses.todo' | tr -d '\000-\037' | sed 's/[\\"]/\\&/g')
    if [ -n "$todo" ]; then status="(statusCategory = \"To Do\" OR status = \"$todo\")"
    else status='statusCategory = "To Do"'; fi
    tail_=""
    [ -z "$last" ] || tail_=" AND key > \"$last\""
    tail_="$tail_ ORDER BY key ASC"
    label=$(n1_tag_label)
    if [ -z "$label" ]; then
        printf 'project = %s AND %s%s\n' "$proj" "$status" "$tail_"
        return 0
    fi
    name=$(n1_config_val '.ticketTagging.service' | tr -d '\000-\037')
    sj=$(printf '%s' "$name" | sed 's/[\\"]/\\&/g' | sed 's/[\\"]/\\&/g')
    clause="(labels = \"$label\" OR summary ~ \"\\\"$sj\\\"\")"
    printf 'project = %s AND %s AND %s%s\n' "$proj" "$status" "$clause" "$tail_"
    printf 'project = %s AND %s AND labels = "%s"%s\n' "$proj" "$status" "$label" "$tail_"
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

# n1_groom_carry <pool_file> <head_sha> — pool_file: key<TAB>updated. Prints "<key> carry <verdict>" or
# "<key> verify <cause>" (new, ticket-updated, files-changed, gated-due); verify-new lines first. Always rc 0.
n1_groom_carry() {
    local pool="${1:-}" head="${2:-}" ledger today key upd cause f
    local -A L_UPD L_VER L_GATE L_FILES L_SHA DIFF DIFFOK
    local -a first=() rest=() files
    local SEP=$'\x1f'
    ledger=$(n1_groom_ledger_path); today=$(date -u +%F)
    if [ -f "$ledger" ]; then
        while IFS="$SEP" read -r key u v _b g fl s _d _a _r; do
            L_UPD[$key]=$u; L_VER[$key]=$v; L_GATE[$key]=$g; L_FILES[$key]=$fl; L_SHA[$key]=$s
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
        if [ -n "$cause" ]; then rest+=("$key verify $cause"); else rest+=("$key carry ${L_VER[$key]}"); fi
    done < "$pool"
    [ "${#first[@]}" -eq 0 ] || printf '%s\n' "${first[@]}"
    [ "${#rest[@]}" -eq 0 ] || printf '%s\n' "${rest[@]}"
    return 0
}
