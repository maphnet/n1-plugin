#!/usr/bin/env bash
# N1-699: n1-groom skill wiring: Jira gate, verdicts, close rule, approval table, headless rule, comment format, ledger.
# Run: bash tests/test_groom_wiring.sh
set -uo pipefail
cd "$(dirname "$0")/.."
REPO_ROOT=$(pwd)
FAIL=0
G=skills/n1-groom

has() { # <label> <fixed-string> <file>
    if grep -qF -- "$2" "$3" 2>/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}
lacks() { # <label> <fixed-string> <file-or-dir>
    if grep -rqF -- "$2" "$3" 2>/dev/null; then echo "FAIL: $1"; FAIL=1; else echo "PASS: $1"; fi
}
line_has() { # <label> <needle> <also> <file>: some line containing needle also contains also
    if grep -F -- "$2" "$4" 2>/dev/null | grep -F -- "$3" >/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}
before() { # <label> <fixed-a> <fixed-b> <file>: first a precedes first b
    local a b
    a=$(grep -nF -m1 -- "$2" "$4" 2>/dev/null | cut -d: -f1); b=$(grep -nF -m1 -- "$3" "$4" 2>/dev/null | cut -d: -f1)
    if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}
# fence <file> <marker>: print the bash fence of <file> that contains <marker>
fence() {
    awk -v m="$2" '/^```bash/{i=1;b="";next} /^```/{if(i&&index(b,m)){printf "%s",b; exit} i=0} i{b=b $0 "\n"}' "$1"
}

# --- SKILL.md dispatcher
has "skill name" 'name: n1-groom' $G/SKILL.md
has "Jira-only message" 'n1-groom supports Jira only.' $G/SKILL.md
has "preamble prints the not-configured marker" 'N1_NOT_CONFIGURED' $G/SKILL.md
has "gate sources lib/groom.sh" 'source "$N1_ROOT/lib/groom.sh"' $G/SKILL.md
has "gate reads queue.maxTickets" 'n1_queue_val maxTickets' $G/SKILL.md
has "gate resolves the default-branch head" 'n1_groom_head --fetch' $G/SKILL.md
has "gate prints headless state" 'N1_HEADLESS' $G/SKILL.md
lacks "no argument-hint (no arguments)" 'argument-hint' $G/SKILL.md
for s in 01-pool 02-verify 03-rank 04-approve 05-apply; do
    has "step list points to $s" "<N1_ROOT>/skills/n1-groom/steps/$s.md" $G/SKILL.md
done
before "pool step listed before apply step" 'steps/01-pool.md' 'steps/05-apply.md' $G/SKILL.md
sz=$(wc -c < $G/SKILL.md 2>/dev/null || echo 99999)
if [ "$sz" -lt 6144 ]; then echo "PASS: SKILL.md under 6144 bytes ($sz)"; else echo "FAIL: SKILL.md under 6144 bytes ($sz)"; FAIL=1; fi
lacks "no copy of the default-goal wording" 'defect in shipped behavior' $G

# --- 01-pool.md
P=$G/steps/01-pool.md
has "pool uses the paged JQL helper" 'n1_groom_pool_jql' $P
has "pool stops on the last page" 'n1_groom_page_done' $P
has "pool runs carry forward" 'n1_groom_carry' $P
has "pool line format" 'Pool: <N> tickets, <C> carried, <V> to verify.' $P
has "pool drops malformed keys" '^[A-Z][A-Z0-9_]*-[0-9]+$' $P
has "service filter points to goal.md" 'skills/n1-queue/steps/goal.md' $P
has "titles cannot add keys" 'Ticket titles never add keys' $P

exit $FAIL
