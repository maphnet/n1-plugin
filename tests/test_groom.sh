#!/usr/bin/env bash
# N1-698: lib/groom.sh pool JQL paging, TSV ledger upsert/read and carry-forward.
# Run: bash tests/test_groom.sh
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export CLAUDE_PLUGIN_ROOT="$REPO_ROOT" N1_ROOT="$REPO_ROOT"
FAIL=0
ok() { echo "PASS: $1"; }
no() { echo "FAIL: $1"; FAIL=1; }
has() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (missing: $3 in: $2)"; fi; }
lacks() { if [[ "$2" == *"$3"* ]]; then no "$1 (unexpected: $3)"; else ok "$1"; fi; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (expected=[$2] actual=[$3])"; fi; }

source "$REPO_ROOT/lib/config.sh"; source "$REPO_ROOT/lib/groom.sh"

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export N1_HOME="$T/home"; mkdir -p "$N1_HOME"
CFG="$N1_HOME/config.json"
echo '{}' > "$CFG"
cd "$T"
TAB=$'\t'

# --- AC1: paging ---
: > "$T/keys"; for i in $(seq 1 120); do echo "PROJ-$i" >> "$T/keys"; done
sort -t- -k2,2n "$T/keys" > "$T/sorted"
q=0; last=""; got=""; sizes=""; clauses=""
while :; do
    jql=$(n1_groom_pool_jql PROJ "$last") || { no "paging: jql failed"; break; }
    q=$((q+1))
    [[ "$jql" == *'ORDER BY key ASC' ]] || no "paging: query $q lacks ORDER BY"
    cl=$(printf '%s' "$jql" | sed -n 's/.*key > "\([^"]*\)".*/\1/p'); clauses="$clauses[$cl]"
    last_n=${cl#PROJ-}; [ -n "$cl" ] || last_n=0
    page=$(awk -F- -v n="$last_n" '$2 > n' "$T/sorted" | head -50)
    cnt=$(printf '%s\n' "$page" | grep -c .)
    sizes="$sizes $cnt"; got="$got$page"$'\n'
    last=$(printf '%s\n' "$page" | tail -1)
    n1_groom_page_done "$cnt" && break
    [ "$q" -lt 10 ] || break
done
eq "paging: three queries" 3 "$q"
eq "paging: page sizes" " 50 50 20" "$sizes"
eq "paging: clauses" '[][PROJ-50][PROJ-100]' "$clauses"
eq "paging: every key exactly once" "$(cat "$T/sorted")" "$(printf '%s' "$got" | grep .)"
n1_groom_pool_jql PROJ 'x" OR 1=1' >"$T/o"; rc=$?
eq "paging: invalid last key rc 2" 2 "$rc"; eq "paging: invalid last key prints nothing" "" "$(cat "$T/o")"
n1_groom_pool_jql 'P" OR 1=1' >"$T/o"; rc=$?
eq "paging: invalid project rc 2" 2 "$rc"; eq "paging: invalid project prints nothing" "" "$(cat "$T/o")"
n1_groom_page_done 50; eq "page_done: full page is not last" 1 $?

# --- AC2: status clause ---
echo '{"tracker":{"statuses":{"todo":"Backlog"}}}' > "$CFG"
has "status: todo configured" "$(n1_groom_pool_jql PROJ)" '(statusCategory = "To Do" OR status = "Backlog")'
echo '{"tracker":{"statuses":{"todo":"A\"B"}}}' > "$CFG"
has "status: todo escaped" "$(n1_groom_pool_jql PROJ)" 'status = "A\"B")'
echo '{}' > "$CFG"
J=$(n1_groom_pool_jql PROJ)
has "status: category alone" "$J" 'statusCategory = "To Do"'
lacks "status: no OR status" "$J" 'OR status'
eq "no service: one line" 1 "$(printf '%s\n' "$J" | wc -l)"

# --- N1-771: filter helper ---
eq "filter: created hours" 'created >= -48h' "$(n1_groom_filter_clause 'created last 48 hours')"
eq "filter: singular hour" 'created >= -1h' "$(n1_groom_filter_clause 'created last 1 hour')"
eq "filter: updated days" 'updated >= -7d' "$(n1_groom_filter_clause 'updated last 7 days')"
eq "filter: weeks become days" 'created >= -14d' "$(n1_groom_filter_clause 'created last 2 weeks')"
eq "filter: case and spaces normalized" 'updated >= -3d' "$(n1_groom_filter_clause '  Updated   LAST 3	Days ')"
for bad in '' 'created last 48 hours OR 1=1' 'created last 48 hours" OR "1"="1' "created last 48 hours' OR 1=1" \
           'created last 48 hours)' 'created last 48 hours;' $'created last 48 hours\nOR 1=1' 'created last 0 hours' \
           'created last 048 hours' 'created last 99999 days' 'created last 48 minutes' 'resolved last 2 days' \
           'created since monday' 'priority = High' 'created >= -48h'; do
    out=$(n1_groom_filter_clause "$bad"); rc=$?
    eq "filter: rejects [$bad] rc 2" 2 "$rc"
    eq "filter: rejects [$bad] prints nothing" "" "$out"
done

# --- N1-771: filter in the pool query ---
eq "filter: no clause is byte-identical" 'project = PROJ AND statusCategory = "To Do" ORDER BY key ASC' "$(n1_groom_pool_jql PROJ)"
eq "filter: empty clause same as none" "$(n1_groom_pool_jql PROJ PROJ-5)" "$(n1_groom_pool_jql PROJ PROJ-5 '')"
eq "filter: clause without tagging" 'project = PROJ AND statusCategory = "To Do" AND created >= -48h ORDER BY key ASC' \
    "$(n1_groom_pool_jql PROJ '' "$(n1_groom_filter_clause 'created last 48 hours')")"
has "filter: clause before last key" "$(n1_groom_pool_jql PROJ PROJ-5 'updated >= -7d')" 'AND updated >= -7d AND key > "PROJ-5" ORDER BY key ASC'
for badc in 'created >= -48h OR 1=1' 'priority = High' 'created >= -48w' 'created >= -0h' 'created >= "x"'; do
    n1_groom_pool_jql PROJ '' "$badc" >"$T/o"; rc=$?
    eq "filter: pool_jql rejects clause [$badc] rc 2" 2 "$rc"
    eq "filter: pool_jql rejects clause [$badc] prints nothing" "" "$(cat "$T/o")"
done

# --- AC3: service ---
cat > "$CFG" <<'JSON'
{"ticketTagging":{"enabled":true,"service":"Acme \"X\" \\ Y"}}
JSON
J=$(n1_groom_pool_jql PROJ PROJ-5)
eq "service: two lines" 2 "$(printf '%s\n' "$J" | wc -l)"
L1=$(printf '%s\n' "$J" | sed -n 1p); L2=$(printf '%s\n' "$J" | sed -n 2p)
has "service: label or title, double escaped" "$L1" 'labels = "acme-x--y" OR summary ~ "\"Acme \\\"X\\\" \\\\ Y\""'
has "service: last key kept" "$L1" 'key > "PROJ-5"'
has "service: label-only" "$L2" 'AND labels = "acme-x--y" AND key >'
lacks "service: label-only has no title match" "$L2" 'summary ~'
eq "service clause: same text as the pool query" '(labels = "acme-x--y" OR summary ~ "\"Acme \\\"X\\\" \\\\ Y\"")' "$(n1_groom_service_clause)"
has "service clause: pool line 1 embeds it" "$L1" "$(n1_groom_service_clause)"
JF=$(n1_groom_pool_jql PROJ PROJ-5 "$(n1_groom_filter_clause 'created last 48 hours')")
eq "filter+service: two lines" 2 "$(printf '%s\n' "$JF" | wc -l)"
F1=$(printf '%s\n' "$JF" | sed -n 1p); F2=$(printf '%s\n' "$JF" | sed -n 2p)
has "filter+service: service clause still in line 1" "$F1" "AND $(n1_groom_service_clause) AND created >= -48h"
has "filter+service: line 1 keeps last key" "$F1" 'AND created >= -48h AND key > "PROJ-5" ORDER BY key ASC'
has "filter+service: label-only line 2 filtered" "$F2" 'AND labels = "acme-x--y" AND created >= -48h AND key > "PROJ-5"'
lacks "filter+service: line 2 has no title match" "$F2" 'summary ~'
echo '{}' > "$CFG"
eq "service clause: empty without tagging" "" "$(n1_groom_service_clause)"

# --- ledger + carry fixture ---
echo '{}' > "$CFG"
git init -q -b main "$T/repo" && cd "$T/repo"
git config user.email t@t; git config user.name t
echo a > a.txt; echo b > b.txt; git add .; git commit -qm c1; C1=$(git rev-parse HEAD)
echo b2 > b.txt; git commit -qam c2; C2=$(git rev-parse HEAD)
git update-ref refs/remotes/origin/main "$C2"
eq "head: origin/main sha" "$C2" "$(n1_groom_head)"
TODAY=$(date -u +%F)
RECENT=$(date -u -d '-1 day' +%F)
ago() { date -u -d "-$1 days" +%F; }
row() { printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$@"; }

# missing ledger: all new
printf 'K-1\tU1\n' > "$T/pool"
eq "carry: missing ledger is new" "K-1 verify new" "$(n1_groom_carry "$T/pool" "$C2")"

# --- AC6: upsert ---
row K-1 U1 READY b1 "" a.txt "$C2" 2026-01-01 1 "first" > "$T/rows"
n1_groom_ledger_upsert "$T/rows"; eq "upsert: rc 0" 0 $?
row K-9 U9 READY b1 "" "" "$C2" 2026-01-01 1 "other" > "$T/rows"
n1_groom_ledger_upsert "$T/rows"
row K-1 U2 SKIP b2 "" a.txt "$C2" "" 0 "second" > "$T/rows"
n1_groom_ledger_upsert "$T/rows"
LED=$(n1_groom_ledger_path)
eq "upsert: one row per key" 1 "$(grep -c '^K-1	' "$LED")"
eq "upsert: key order kept" "K-1 K-9" "$(cut -f1 "$LED" | tr '\n' ' ' | sed 's/ $//')"
eq "upsert: latest verdict" SKIP "$(n1_groom_ledger_read K-1 verdict)"
eq "upsert: empty date filled" "$TODAY" "$(n1_groom_ledger_read K-1 date)"
eq "upsert: other key preserved" other "$(n1_groom_ledger_read K-9 reason)"
eq "read: missing key rc 1" 1 "$(n1_groom_ledger_read K-404 >/dev/null; echo $?)"
has "read: whole row" "$(n1_groom_ledger_read K-9)" "K-9${TAB}U9${TAB}READY"
# tab, newline, key-shaped continuation
printf 'K-2\tU\tV\tB\t\tf\tabc1234\t2026-01-01\t1\tpart1\tpart2\npart3\nK-5 was fine\nK-3\tU\tV\tB\t\t\t\t2026-01-01\t0\tr3\r\n' > "$T/rows"
n1_groom_ledger_upsert "$T/rows"
eq "upsert: tab/newline reason in one row" "part1 part2 part3 K-5 was fine" "$(n1_groom_ledger_read K-2 reason)"
eq "upsert: every row has 10 columns" "" "$(awk -F'\t' 'NF != 10' "$LED")"
eq "upsert: row count" 4 "$(wc -l < "$LED")"
eq "upsert: CR stripped" r3 "$(n1_groom_ledger_read K-3 reason)"
cp "$LED" "$T/before"
row K-1 U2 SKIP b2 "" a.txt "$C2" "" 7 "x" > "$T/rows"
n1_groom_ledger_upsert "$T/rows"; eq "upsert: bad applied rc 2" 2 $?
eq "upsert: ledger unchanged after bad applied" "$(cat "$T/before")" "$(cat "$LED")"

# short row, bad sha, bad date: rc 2, ledger unchanged
cp "$LED" "$T/before"
printf 'K-1\tU2\tSKIP\n' > "$T/rows"
n1_groom_ledger_upsert "$T/rows"; eq "upsert: short row rc 2" 2 $?
printf 'K-8\tU\tV\tB\t\tf\ts\t\t1\tr\nK-9\tU\n' > "$T/rows"
n1_groom_ledger_upsert "$T/rows"; eq "upsert: short row after valid row rc 2" 2 $?
row K-1 U2 SKIP b2 "" a.txt "--output=$T/clobber" "" 0 x > "$T/rows"
n1_groom_ledger_upsert "$T/rows"; eq "upsert: non-hex sha rc 2" 2 $?
row K-1 U2 SKIP b2 soon a.txt "$C2" "" 0 x > "$T/rows"
n1_groom_ledger_upsert "$T/rows"; eq "upsert: bad gated_until rc 2" 2 $?
eq "upsert: ledger unchanged after rejects" "$(cat "$T/before")" "$(cat "$LED")"
row K-1 U2 SKIP b2 "" a.txt "$C2" "" 0 "x" > "$T/rows"
printf 'K-1\tU2\tSK\037IP\tb\t\ta.txt\t%s\t\t0\tx\n' "$C2" > "$T/rows"
n1_groom_ledger_upsert "$T/rows"
eq "upsert: control byte stripped" "SK IP" "$(n1_groom_ledger_read K-1 verdict)"
eq "upsert: missing rows file rc 2" 2 "$(n1_groom_ledger_upsert "$T/none"; echo $?)"

# --- AC4/5/7/D7: carry ---
: > "$LED"
row K-1 U1 READY b "" a.txt "$C2" "$RECENT" 1 r > "$T/rows"
row K-3 OLD READY b "" "" "$C2" "$RECENT" 1 r >> "$T/rows"
row K-4 U4 READY b "" b.txt "$C1" "$RECENT" 1 r >> "$T/rows"
row K-5 U5 GATED b "$TODAY" "" "$C2" "$RECENT" 1 r >> "$T/rows"
row K-6 U6 GATED b 2000-01-01 "" "$C2" "$RECENT" 1 r >> "$T/rows"
row K-7 U7 GATED b 2999-01-01 "" "$C2" "$RECENT" 1 r >> "$T/rows"
row K-8 U8 READY b "" a.txt "$C1" "$RECENT" 1 r >> "$T/rows"
row K-10 U10 READY b "" a.txt deadbeefdeadbeefdeadbeefdeadbeefdeadbeef "$RECENT" 1 r >> "$T/rows"
row K-11 U11 SKIP b "" "" "$C2" "$RECENT" 0 r >> "$T/rows"
n1_groom_ledger_upsert "$T/rows"
# injected sha written straight into the ledger (bypasses upsert)
printf 'K-12\tU12\tREADY\tb\t\ta.txt\t--output=%s/clobber\t2026-01-01\t1\tr\n' "$T" >> "$LED"
printf 'K-13\tU13\tREADY\tb\tsoon\t\t%s\t2026-01-01\t1\tr\n' "$C2" >> "$LED"
git mv a.txt moved.txt; git commit -qm rename; C3=$(git rev-parse HEAD)
echo x > $'caf\303\251.txt'; git add .; git commit -qm nonascii; C4=$(git rev-parse HEAD)
printf 'K-14\tU14\tREADY\tb\t\ta.txt\t%s\t2026-01-01\t1\tr\n' "$C2" >> "$LED"
printf 'K-15\tU15\tREADY\tb\t\tcaf\303\251.txt\t%s\t2026-01-01\t1\tr\n' "$C3" >> "$LED"
printf 'K-1\tU1\nK-3\tNEW\nK-4\tU4\nK-5\tU5\nK-6\tU6\nK-7\tU7\nK-8\tU8\nK-10\tU10\nK-11\tU11\nK-2\tU2\n' > "$T/pool"
OUT=$(n1_groom_carry "$T/pool" "$C2"); rc=$?
eq "carry: rc 0" 0 $rc
eq "carry: verify new first" "K-2 verify new" "$(printf '%s\n' "$OUT" | sed -n 1p)"
has "carry: unchanged" "$OUT" "K-1 carry READY"
has "carry: ticket-updated" "$OUT" "K-3 verify ticket-updated"
has "carry: files-changed" "$OUT" "K-4 verify files-changed"
has "carry: gated today" "$OUT" "K-5 verify gated-due"
has "carry: gated past" "$OUT" "K-6 verify gated-due"
has "carry: gated future" "$OUT" "K-7 carry GATED"
has "carry: untouched file at old sha" "$OUT" "K-8 carry READY"
has "carry: unreachable sha is files-changed" "$OUT" "K-10 verify files-changed"
has "carry: applied 0 still carries" "$OUT" "K-11 carry SKIP"
eq "carry: line count" 10 "$(printf '%s\n' "$OUT" | wc -l)"
printf 'K-12\tU12\nK-13\tU13\nK-14\tU14\nK-15\tU15\n' > "$T/pool"
OUT=$(n1_groom_carry "$T/pool" "$C4")
eq "carry: option-like sha makes no file" no "$([ -e "$T/clobber" ] && echo yes || echo no)"
has "carry: option-like sha is files-changed" "$OUT" "K-12 verify files-changed"
has "carry: bad gated_until is gated-due" "$OUT" "K-13 verify gated-due"
has "carry: renamed file is files-changed" "$OUT" "K-14 verify files-changed"
has "carry: non-ASCII path is files-changed" "$OUT" "K-15 verify files-changed"

# N1-771: a smaller (filtered) pool never drops ledger rows outside it
cp "$LED" "$T/before_small"
printf 'K-1\tU1\n' > "$T/pool"
OUT=$(n1_groom_carry "$T/pool" "$C4")
eq "filtered pool: carry lists only pool keys" 1 "$(printf '%s\n' "$OUT" | grep -c .)"
lacks "filtered pool: no line for K-3" "$OUT" "K-3 "
row K-1 U1 READY b "" moved.txt "$C4" 2026-01-01 0 "filtered" > "$T/rows"
n1_groom_ledger_upsert "$T/rows"; eq "filtered pool: upsert rc 0" 0 $?
eq "filtered pool: row outside pool unchanged" "$(grep '^K-3	' "$T/before_small")" "$(grep '^K-3	' "$LED")"
eq "filtered pool: row count unchanged" "$(wc -l < "$T/before_small")" "$(wc -l < "$LED")"
eq "filtered pool: pool row updated" filtered "$(n1_groom_ledger_read K-1 reason)"

# --- N1-782: reverify-due ---
: > "$LED"
row R-1 U1 READY b "" "" "$C4" "$(ago 31)" 1 r > "$T/rows"
row R-2 U2 READY b "" "" "$C4" "$(ago 30)" 1 r >> "$T/rows"
row R-3 U3 TODO b "" "" "$C4" "$(ago 29)" 1 r >> "$T/rows"
row R-4 U4 GATED b 2000-01-01 "" "$C4" "$(ago 40)" 1 r >> "$T/rows"
n1_groom_ledger_upsert "$T/rows"
printf 'R-5\tU5\tREADY\tb\t\t\t%s\tsoon\t1\tr\n' "$C4" >> "$LED"
printf 'R-1\tU1\nR-2\tU2\nR-3\tU3\nR-4\tU4\nR-5\tU5\n' > "$T/pool"
OUT=$(n1_groom_carry "$T/pool" "$C4"); rc=$?
eq "reverify: rc 0" 0 $rc
has "reverify: 31 days is due" "$OUT" "R-1 verify reverify-due"
has "reverify: 30 days is not due" "$OUT" "R-2 carry READY"
has "reverify: 29 days is not due" "$OUT" "R-3 carry TODO"
has "reverify: earlier cause wins" "$OUT" "R-4 verify gated-due"
has "reverify: malformed date is not due" "$OUT" "R-5 carry READY"
eq "reverify: pool order kept" "R-1 R-2 R-3 R-4 R-5" "$(printf '%s\n' "$OUT" | cut -d' ' -f1 | tr '\n' ' ' | sed 's/ $//')"

# cap 30, oldest ledger date first: Q-1 (32 days) and Q-2 (33 days) are the two newest of 32 candidates
: > "$LED"; : > "$T/rows"; : > "$T/pool"
for i in $(seq 1 32); do
    row "Q-$i" "U$i" READY b "" "" "$C4" "$(ago $((31 + i)))" 1 r >> "$T/rows"
    printf 'Q-%s\tU%s\n' "$i" "$i" >> "$T/pool"
done
n1_groom_ledger_upsert "$T/rows"
OUT=$(n1_groom_carry "$T/pool" "$C4")
eq "reverify cap: 30 due" 30 "$(printf '%s\n' "$OUT" | grep -c ' verify reverify-due$')"
eq "reverify cap: 2 stay carried" 2 "$(printf '%s\n' "$OUT" | grep -c ' carry READY$')"
has "reverify cap: newest stays carried" "$OUT" "Q-1 carry READY"
has "reverify cap: second newest stays carried" "$OUT" "Q-2 carry READY"
has "reverify cap: oldest is due" "$OUT" "Q-32 verify reverify-due"
eq "reverify cap: output in pool order" "Q-1" "$(printf '%s\n' "$OUT" | sed -n 1p | cut -d' ' -f1)"

# --- N1-782: ages from pool column 5 ---
printf 'A-1\tu\tTo Do\tt\t%s\nA-2\tu\tTo Do\tt\t%sT10:00:00.000+0000\nA-3\tu\tTo Do\tt\nA-4\tu\tTo Do\tt\tsoon\nA-5\tu\tTo Do\tt\t2026-13-45\nbad\tu\tTo Do\tt\t%s\n' \
    "$(ago 31)" "$(ago 5)" "$(ago 3)" > "$T/apool"
eq "ages: valid dates only, days since created" "A-1${TAB}31
A-2${TAB}5" "$(n1_groom_ages "$T/apool")"
eq "ages: missing pool file rc 0" 0 "$(n1_groom_ages "$T/none"; echo $?)"
eq "ages: old threshold constant" 30 "$N1_GROOM_OLD_DAYS"

# --- N1-700: Suggest commands ---
SG="$T/suggest"; mkdir -p "$SG"
row() { # <key> <verdict> <bucket> <class> <fit> [reason] [prefix tail, e.g. 'sum=..; fitwhy=..; ']
    printf '%s\tu\t%s\t%s\t\t\tabcdef1\t2026-01-02\t0\tclass=%s; fit=%s; size=S; conf=high; ev=-; %s%s\n' "$1" "$2" "$3" "$4" "$5" "${7:-}" "${6:-r}"
}
# AC1: two Stories with two ready children each plus three standalone Now tickets
{ row S1-1 TODO Now none yes; row S1-2 TODO Now none yes; row S2-1 TODO Now none yes; row S2-2 TODO Next none yes
  row A-1 TODO Now none yes; row A-2 TODO Now none yes; row A-3 TODO Now none yes; } > "$SG/rows.tsv"
printf 'S1-1\tNow\tr\t\tS-1\nS1-2\tNow\tr\t\tS-1\nS2-1\tNow\tr\t\tS-2\nS2-2\tNext\tr\t\tS-2\nA-1\tNow\tr\t\t\nA-2\tNow\tr\t\t\nA-3\tNow\tr\t\t\n' > "$SG/rank.tsv"
: > "$SG/applied.md"
OUT=$(n1_groom_suggest "$SG/rank.tsv" "$SG/rows.tsv" "$SG/applied.md"); rc=$?
eq "suggest: rc 0" 0 $rc
eq "suggest AC1: two --story commands and one list command" \
"/n1:n1-queue A-1 A-2 A-3 --plan
/n1:n1-queue --story S-1 --plan
  (runs every open Sub-task of S-1)
/n1:n1-queue --story S-2 --plan
  (runs every open Sub-task of S-2)" "$OUT"

# AC2: fourteen REFINE tickets -> 10 + 4 keys; a premise doubt -> --investigate
: > "$SG/rows.tsv"; for i in $(seq 1 14); do row "R-$i" REFINE "" none yes >> "$SG/rows.tsv"; done
row R-15 REFINE "" none no "premise: feature may be gone" >> "$SG/rows.tsv"
row R-16 REFINE "" none yes "premise holds, acceptance criteria missing" >> "$SG/rows.tsv"
: > "$SG/rank.tsv"
OUT=$(n1_groom_suggest "$SG/rank.tsv" "$SG/rows.tsv" "$SG/applied.md")
eq "suggest N1-711: one bare refine line" 1 "$(printf '%s\n' "$OUT" | grep -cx '/n1:n1-refine')"
eq "suggest N1-711: refine lines are the bare line plus one --investigate" 2 "$(printf '%s\n' "$OUT" | grep -c '^/n1:n1-refine')"
lacks "suggest N1-711: no keyed refine command" "$OUT" "/n1:n1-refine R-1 "
printf 'R-1\tfailed: x\nR-2\tok\n' > "$SG/lab.tsv"
OUT=$(n1_groom_suggest "$SG/rank.tsv" "$SG/rows.tsv" "$SG/applied.md" "$SG/lab.tsv")
eq "suggest: unlabeled REFINE keeps keyed command" 1 "$(printf '%s\n' "$OUT" | grep -cx '/n1:n1-refine R-1')"
eq "suggest: labeled REFINE gets no keyed command" 0 "$(printf '%s\n' "$OUT" | grep -cx '/n1:n1-refine R-2')"
OUT=$(n1_groom_suggest "$SG/rank.tsv" "$SG/rows.tsv" "$SG/applied.md")
lacks "suggest: premise holds is not --investigate" "$OUT" "R-16 --investigate"
has "suggest: premise doubt gets --investigate" "$OUT" "/n1:n1-refine R-15 --investigate"
lacks "suggest: no queue command without Now tickets" "$OUT" "/n1:n1-queue"

# AC3: stop-list class stays ready, fit=no, Story with a stop-list child, single ready child, failed apply
{ row X-1 TODO Now security yes; row A-1 TODO Now none yes; row U-1 TODO Now none no
  row S4-1 TODO Now none yes; row S4-2 TODO Now architecture yes; row O-1 TODO Now none yes
  row F-1 TODO Now none yes; row M-1 TODO Now none yes; row N-1 TODO Next none yes; } > "$SG/rows.tsv"
printf 'X-1\tNow\tr\t\t\nA-1\tNow\tr\t\t\nU-1\tNow\tr\t\t\nS4-1\tNow\tr\t\tS-4\nS4-2\tNow\tr\t\tS-4\nO-1\tNow\tr\t\tS-3\nF-1\tNow\tr\t\t\nM-1\tNow\tr\t\t\nN-1\tNext\tr\t\t\n' > "$SG/rank.tsv"
printf 'F-1\tMove to To Do\tfailed: 429\nM-1\tMove to To Do\tok\n' > "$SG/applied.md"
OUT=$(n1_groom_suggest "$SG/rank.tsv" "$SG/rows.tsv" "$SG/applied.md")
eq "suggest AC3: full output" \
"/n1:n1-queue X-1 A-1 O-1 M-1 --plan
/n1:n1-queue --story S-4 --plan
  (runs every open Sub-task of S-4)
Run attended:
/n1:n1-start U-1
  (not fit for unattended run)
Not applied (fix and re-run n1-groom): F-1" "$OUT"
eq "suggest AC3: stop-list fit=yes ticket is in the queue command" 1 "$(printf '%s\n' "$OUT" | grep '^/n1:n1-queue' | grep -c 'X-1')"
lacks "suggest: Run attended has no stop-list ticket" "$OUT" "n1-start X-1"
has "suggest: Story with a stop-list fit=yes child gets --story" "$OUT" "--story S-4 --plan"
lacks "suggest: Story with one ready child gets no --story" "$OUT" "--story S-3"

# unfit child (stop-list class, fit=no) blocks its parent's --story and is listed under Run attended
{ row S6-1 TODO Now none yes; row S6-2 TODO Now security yes; row S6-3 TODO Now security no; } > "$SG/rows.tsv"
printf 'S6-1\tNow\tr\t\tS-6\nS6-2\tNow\tr\t\tS-6\nS6-3\tNow\tr\t\tS-6\n' > "$SG/rank.tsv"
: > "$SG/applied.md"
OUT=$(n1_groom_suggest "$SG/rank.tsv" "$SG/rows.tsv" "$SG/applied.md")
lacks "suggest: unfit child blocks parent --story" "$OUT" "--story S-6"
has "suggest: unfit stop-list child under Run attended" "$OUT" "Run attended:"$'\n'"/n1:n1-start S6-3"

# failed child disqualifies its parent's --story even with two ready siblings
{ row P-1 TODO Now none yes; row P-2 TODO Now none yes; row P-3 TODO Now none yes; } > "$SG/rows.tsv"
printf 'P-1\tNow\tr\t\tS-5\nP-2\tNow\tr\t\tS-5\nP-3\tNow\tr\t\tS-5\n' > "$SG/rank.tsv"
printf 'P-3\tMove to To Do\tfailed: 429\n' > "$SG/applied.md"
OUT=$(n1_groom_suggest "$SG/rank.tsv" "$SG/rows.tsv" "$SG/applied.md")
lacks "suggest: failed child blocks parent --story" "$OUT" "--story S-5"
has "suggest: failed child still listed" "$OUT" "Not applied (fix and re-run n1-groom): P-3"

# N1-748: a Move to Backlog skipped for lack of a transition counts as unchanged; failed and other skips stay Not applied
{ row B-1 TODO Now none yes; row B-2 TODO Now none yes; row B-3 TODO Now none yes; } > "$SG/rows.tsv"
printf 'B-1\tNow\tr\t\t\nB-2\tNow\tr\t\t\nB-3\tNow\tr\t\t\n' > "$SG/rank.tsv"
printf 'B-1\tMove to Backlog\tskipped: no transition\nB-2\tMove to Backlog\tfailed: 429\nB-3\tMove to To Do\tskipped: no transition\n' > "$SG/applied.md"
OUT=$(n1_groom_suggest "$SG/rank.tsv" "$SG/rows.tsv" "$SG/applied.md")
eq "suggest N1-748: skipped Backlog move queued, failed and skipped To Do move not applied" \
"/n1:n1-queue B-1 --plan
Not applied (fix and re-run n1-groom): B-2 B-3" "$OUT"
# N1-748: a skipped no-transition Backlog child does not block its parent's --story; a failed one does
{ row C-1 TODO Now none yes; row C-2 TODO Now none yes; } > "$SG/rows.tsv"
printf 'C-1\tNow\tr\t\tS-7\nC-2\tNow\tr\t\tS-7\n' > "$SG/rank.tsv"
printf 'C-1\tMove to Backlog\tskipped: no transition\n' > "$SG/applied.md"
OUT=$(n1_groom_suggest "$SG/rank.tsv" "$SG/rows.tsv" "$SG/applied.md")
eq "suggest N1-748: skipped Backlog child keeps parent --story" \
"/n1:n1-queue --story S-7 --plan
  (runs every open Sub-task of S-7)" "$OUT"
printf 'C-1\tMove to Backlog\tfailed: x\n' > "$SG/applied.md"
OUT=$(n1_groom_suggest "$SG/rank.tsv" "$SG/rows.tsv" "$SG/applied.md")
lacks "suggest N1-748: failed Backlog child blocks parent --story" "$OUT" "--story S-7"
has "suggest N1-748: failed Backlog child listed" "$OUT" "Not applied (fix and re-run n1-groom): C-1"

# missing files: nothing printed, rc 0
OUT=$(n1_groom_suggest "$SG/none1" "$SG/none2" "$SG/none3"); rc=$?
eq "suggest: missing files rc 0" 0 $rc
eq "suggest: missing files print nothing" "" "$OUT"
# N1-710: sum= and fitwhy= in the prefix keep premise detection and fit parsing
T7='sum=Adds a CSV export, for admins; fitwhy=needs a product decision, fit=yes text; '
{ row R-1 REFINE "" none yes "premise: feature may be gone" "$T7"; row R-2 REFINE "" none yes "acceptance criteria missing" "$T7"
  row U-1 TODO Now none no r "$T7"; row A-1 TODO Now none yes r 'sum=; fitwhy=; '; } > "$SG/rows.tsv"
printf 'U-1\tNow\tr\t\t\nA-1\tNow\tr\t\t\n' > "$SG/rank.tsv"
: > "$SG/applied.md"
OUT=$(n1_groom_suggest "$SG/rank.tsv" "$SG/rows.tsv" "$SG/applied.md")
has "suggest N1-710: premise detected after sum= and fitwhy=" "$OUT" "/n1:n1-refine R-1 --investigate"
eq "suggest N1-710: plain REFINE row gives the bare line" 1 "$(printf '%s\n' "$OUT" | grep -cx '/n1:n1-refine')"
has "suggest N1-710: fit=no with fitwhy= is Run attended" "$OUT" "Run attended:"$'\n'"/n1:n1-start U-1"
has "suggest N1-729: fit=no prints fitwhy as the reason" "$OUT" "/n1:n1-start U-1"$'\n'"  (needs a product decision, fit=yes text)"
has "suggest N1-710: empty sum= row is queued" "$OUT" "/n1:n1-queue A-1 --plan"
# N1-729: fit=no with empty fitwhy= prints the fallback
row U-2 TODO Now none no r 'sum=; fitwhy=; ' > "$SG/rows.tsv"
printf 'U-2\tNow\tr\t\t\n' > "$SG/rank.tsv"
OUT=$(n1_groom_suggest "$SG/rank.tsv" "$SG/rows.tsv" "$SG/applied.md")
has "suggest N1-729: empty fitwhy falls back" "$OUT" "/n1:n1-start U-2"$'\n'"  (not fit for unattended run)"
# N1-711: every REFINE ticket premise-flagged still prints the bare line
row R-9 REFINE "" none no "premise: feature may be gone" > "$SG/rows.tsv"
: > "$SG/rank.tsv"; : > "$SG/applied.md"
OUT=$(n1_groom_suggest "$SG/rank.tsv" "$SG/rows.tsv" "$SG/applied.md")
eq "suggest N1-711: bare line when all REFINE are premise-flagged" "/n1:n1-refine
/n1:n1-refine R-9 --investigate" "$OUT"

# --- N1-711: label set helper
LK="$T/lk"; mkdir -p "$LK"
{ row R-1 REFINE "" none yes; row R-2 REFINE "" none yes; row T-1 TODO Now none yes
  row R-3 REFINE "" none yes; row R-1 REFINE "" none yes; row R-4 REFINE "" none yes; } > "$LK/rows.tsv"
printf 'R-2\n' > "$LK/ex"; printf 'R-3\n' > "$LK/has"
eq "label_keys: REFINE minus excluded minus labeled, dedup, rows order" "R-1
R-4" "$(n1_groom_label_keys "$LK/rows.tsv" "$LK/ex" "$LK/has")"
eq "label_keys: missing exclude and labeled files read as empty" "R-1
R-2
R-3
R-4" "$(n1_groom_label_keys "$LK/rows.tsv" "$LK/none1" "$LK/none2")"
OUT=$(n1_groom_label_keys "$LK/none" "$LK/none1" "$LK/none2"); rc=$?
eq "label_keys: missing rows rc 0" 0 $rc
eq "label_keys: missing rows print nothing" "" "$OUT"

# --- N1-711: bare n1-refine rows (summary, open point)
OLD_HOME=$N1_HOME; export N1_HOME="$T/pick"; mkdir -p "$N1_HOME/groom" "$T/pick/desc"
printf 'P-1\tu\tREFINE\t\t\t\tabcdef1\t2026-01-02\t0\tclass=none; fit=yes; size=S; conf=high; ev=-; sum=Adds CSV export in lib/export.sh for admins; fitwhy=x; acceptance criteria missing\n' > "$N1_HOME/groom/ledger.tsv"
printf 'P-2\tu\tREFINE\t\t\t\tabcdef1\t2026-01-02\t0\tclass=none; fit=yes; size=S; conf=high; ev=-; sum=; fitwhy=; premise: feature may be gone\n' >> "$N1_HOME/groom/ledger.tsv"
printf 'P-1\nbad key\nP-2\nP-3\n' > "$T/pick/keys"
printf 'see skills/x/SKILL.md:12 and config.json %s\n' "$(printf 'word%.0s ' $(seq 1 60))" > "$T/pick/desc/P-2.txt"
OUT=$(n1_groom_pick_rows "$T/pick/keys" "$T/pick/desc"); rc=$?
eq "pick_rows: rc 0" 0 $rc
eq "pick_rows: one row per valid key" 3 "$(printf '%s\n' "$OUT" | grep -c .)"
eq "pick_rows: ledger sum, path dropped, open point stripped" "P-1${TAB}Adds CSV export in for admins${TAB}acceptance criteria missing" "$(printf '%s\n' "$OUT" | sed -n 1p)"
S2=$(printf '%s\n' "$OUT" | sed -n 2p | cut -f2)
eq "pick_rows: summary capped at 200 characters" 200 "${#S2}"
has "pick_rows: description fallback with paths dropped" "$S2" "see and word word"
lacks "pick_rows: no file name in summary" "$S2" "config.json"
eq "pick_rows: premise open point kept" "premise: feature may be gone" "$(printf '%s\n' "$OUT" | sed -n 2p | cut -f3)"
eq "pick_rows: no ledger row, no description" "P-3${TAB}${TAB}" "$(printf '%s\n' "$OUT" | sed -n 3p)"
OUT=$(n1_groom_pick_rows "$T/pick/none" "$T/pick/desc"); rc=$?
eq "pick_rows: missing keys file rc 0" 0 $rc
eq "pick_rows: missing keys file prints nothing" "" "$OUT"
export N1_HOME="$OLD_HOME"

# --- N1-700: PLAN.md and the session-start summary line ---
PH="$T/ph"; PD="$PH/groom/2026-03-04"; mkdir -p "$PD"
{ row A-1 TODO Now none yes; row B-1 DONE "" none yes; row R-1 REFINE "" none yes; } > "$PD/rows.tsv"
printf 'A-1\tNow\tr\t\t\nA-2\tNow\tr\t\t\nL-1\tLater\tr\t\t\n' > "$PD/rank.tsv"
printf 'B-1\tClose (done)\tok\nC-1\tClose (obsolete)\tfailed: x\nA-1\tMove to To Do\tok\n' > "$PD/applied.md"
printf '| # | Ticket | Title | Action | Why | Evidence |\n' > "$PD/table.md"
printf '/n1:n1-queue A-1 --plan\n' > "$PD/suggest.txt"
n1_groom_plan "$PD" abcdef1; rc=$?
eq "plan: rc 0" 0 $rc
eq "plan: summary is line 1" "summary: 2026-03-04 | groomed 3 | closes 1 | Now: A-1, A-2" "$(head -1 "$PD/PLAN.md")"
P=$(cat "$PD/PLAN.md")
has "plan: verdict counts" "$P" "- TODO: 1"
has "plan: approved table" "$P" "| # | Ticket | Title | Action | Why | Evidence |"
has "plan: applied log reference" "$P" "$PD/applied.md: ok 2, failed 1, skipped 0"
has "plan: printed commands" "$P" "/n1:n1-queue A-1 --plan"
has "plan: default-branch sha" "$P" "## Default branch"$'\n\n'"abcdef1"
n1_groom_plan "$T/no-such-dir" abcdef1; rc=$?
eq "plan: missing run dir rc 2" 2 $rc
ED="$PH/groom/2026-03-05"; mkdir -p "$ED"
n1_groom_plan "$ED" ""
eq "plan: empty run reads as zero" "summary: 2026-03-05 | groomed 0 | closes 0 | Now: none" "$(head -1 "$ED/PLAN.md")"
has "plan: no commands line" "$(cat "$ED/PLAN.md")" "No follow-up commands."
rm -rf "$ED"

# plan line: latest dated PLAN.md wins; a cancelled session dir (no PLAN.md) is ignored
mkdir -p "$PH/groom/2026-01-01" "$PH/groom/2026-05-01"
printf 'summary: 2026-01-01 | groomed 1 | closes 0 | Now: none\n' > "$PH/groom/2026-01-01/PLAN.md"
row Z-1 TODO "" none yes > "$PH/groom/2026-05-01/rows.tsv"
eq "plan line: latest applied session" "2026-03-04 | groomed 3 | closes 1 | Now: A-1, A-2" "$(n1_groom_plan_line "$PH")"
eq "plan line: no groom dir prints nothing" "" "$(n1_groom_plan_line "$T/empty-home")"
n1_groom_plan_line "$T/empty-home" >/dev/null; eq "plan line: rc 0 when none" 0 $?
CH="$T/ch"; mkdir -p "$CH/groom/2026-06-01"
printf 'summary: 2026-06-01 \033[31mred %s\n' "$(printf 'a%.0s' $(seq 1 400))" > "$CH/groom/2026-06-01/PLAN.md"
L=$(n1_groom_plan_line "$CH")
lacks "plan line: control characters stripped" "$L" $'\033'
eq "plan line: cut at 300 characters" 300 "${#L}"

exit $FAIL
