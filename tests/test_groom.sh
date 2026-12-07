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

# --- ledger + carry fixture ---
echo '{}' > "$CFG"
git init -q -b main "$T/repo" && cd "$T/repo"
git config user.email t@t; git config user.name t
echo a > a.txt; echo b > b.txt; git add .; git commit -qm c1; C1=$(git rev-parse HEAD)
echo b2 > b.txt; git commit -qam c2; C2=$(git rev-parse HEAD)
git update-ref refs/remotes/origin/main "$C2"
eq "head: origin/main sha" "$C2" "$(n1_groom_head)"
TODAY=$(date -u +%F)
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
printf 'K-2\tU\tV\tB\t\tf\ts\t2026-01-01\t1\tpart1\tpart2\npart3\nK-5 was fine\nK-3\tU\tV\tB\t\t\t\t2026-01-01\t0\tr3\r\n' > "$T/rows"
n1_groom_ledger_upsert "$T/rows"
eq "upsert: tab/newline reason in one row" "part1 part2 part3 K-5 was fine" "$(n1_groom_ledger_read K-2 reason)"
eq "upsert: every row has 10 columns" "" "$(awk -F'\t' 'NF != 10' "$LED")"
eq "upsert: row count" 4 "$(wc -l < "$LED")"
eq "upsert: CR stripped" r3 "$(n1_groom_ledger_read K-3 reason)"
cp "$LED" "$T/before"
row K-1 U2 SKIP b2 "" a.txt "$C2" "" 7 "x" > "$T/rows"
n1_groom_ledger_upsert "$T/rows"; eq "upsert: bad applied rc 2" 2 $?
eq "upsert: ledger unchanged after bad applied" "$(cat "$T/before")" "$(cat "$LED")"

# --- AC4/5/7/D7: carry ---
: > "$LED"
row K-1 U1 READY b "" a.txt "$C2" 2026-01-01 1 r > "$T/rows"
row K-3 OLD READY b "" "" "$C2" 2026-01-01 1 r >> "$T/rows"
row K-4 U4 READY b "" b.txt "$C1" 2026-01-01 1 r >> "$T/rows"
row K-5 U5 GATED b "$TODAY" "" "$C2" 2026-01-01 1 r >> "$T/rows"
row K-6 U6 GATED b 2000-01-01 "" "$C2" 2026-01-01 1 r >> "$T/rows"
row K-7 U7 GATED b 2999-01-01 "" "$C2" 2026-01-01 1 r >> "$T/rows"
row K-8 U8 READY b "" a.txt "$C1" 2026-01-01 1 r >> "$T/rows"
row K-10 U10 READY b "" a.txt deadbeefdeadbeefdeadbeefdeadbeefdeadbeef 2026-01-01 1 r >> "$T/rows"
row K-11 U11 SKIP b "" "" "$C2" 2026-01-01 0 r >> "$T/rows"
n1_groom_ledger_upsert "$T/rows"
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

exit $FAIL
