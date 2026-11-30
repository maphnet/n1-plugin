#!/usr/bin/env bash
# tests/test_containers.sh
# N1-54: lib/containers.sh snapshot/track/teardown against a fake `docker` on PATH (no real Docker).
# Run: bash tests/test_containers.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$SCRIPT_DIR/.."
FAIL=0
ok() { echo "PASS: $1"; }
no() { echo "FAIL: $1 -- $2"; FAIL=1; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi; }
has() { case "$3" in *"$2"*) ok "$1";; *) no "$1" "'$2' not in '$3'";; esac; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export FAKE="$T/fake"
mkdir -p "$FAKE/bin" "$T/home/memory/T-1" "$T/home/memory/T-3" "$T/empty"
: > "$FAKE/containers"; : > "$FAKE/labels"; : > "$FAKE/calls"; : > "$FAKE/updated"; : > "$FAKE/stopped"; : > "$FAKE/removed"

# Fake docker: state in $FAKE. Supports ps -aq [--no-trunc] (all, $FAKE/containers), ps -q --no-trunc (running, $FAKE/running),
# inspect -f ... <id>, update --restart=no <id>, stop <id>, rm -f -v <id>.
cat > "$FAKE/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/calls"
last="${@: -1}"
case "$1" in
  ps) [ -n "${FAKE_PS_FAIL:-}" ] && exit 1; [ -n "${FAKE_PS_TRUNC_FAIL:-}" ] && case "$*" in *--no-trunc*) exit 1;; esac
      case "$*" in *--format*) cat "$FAKE/psfmt" 2>/dev/null; exit 0;; esac   # N1-658: id|name|state|project|working_dir rows
      if [ "${2:-}" = -q ]; then cat "$FAKE/running" 2>/dev/null; else cat "$FAKE/containers"; fi ;;
  inspect) [ -n "${FAKE_INSPECT_FAIL:-}" ] && exit 1
           if [ "${2:-}" = --type ]; then   # N1-658: inspect --type container -f <fmt> <name>; rows "<lookup>|<payload>" in $FAKE/inspect
               o=$(grep "^$last|" "$FAKE/inspect" 2>/dev/null | cut -d'|' -f2-); [ -n "$o" ] || exit 1; echo "$o"; exit 0
           fi
           case "$3" in
             *Labels*) grep "^$last|" "$FAKE/labels" | cut -d'|' -f2- ;;
             *) echo "/name-$last" ;;
           esac ;;
  context) [ -n "${FAKE_CTX_FAIL:-}" ] && exit 1; printf '%s\n' "${FAKE_CTX_HOST-unix:///var/run/docker.sock}" ;;
  update) [ "${FAKE_UPDATE_FAIL:-}" = "$last" ] && exit 1; echo "$last" >> "$FAKE/updated" ;;
  stop) echo "$2" >> "$FAKE/stopped" ;;
  rm) [ "${FAKE_RM_FAIL:-}" = "$last" ] && exit 1
      grep -vxF -- "$last" "$FAKE/containers" > "$FAKE/c.tmp"; mv "$FAKE/c.tmp" "$FAKE/containers"
      echo "$last" >> "$FAKE/removed" ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$FAKE/bin/docker"
export PATH="$FAKE/bin:$PATH"
export N1_HOME="$T/home"
unset DOCKER_HOST   # N1-658: the orphan sweep skips remote daemons
source "$REPO_ROOT/lib/containers.sh"

add() { printf '%s\n' "$@" >> "$FAKE/containers"; }
own() { for c in "$@"; do add "$c"; echo "$c|${OWN_T:-T-1}|" >> "$FAKE/labels"; done; }   # container labeled n1.ticket
mkdir -p "$T/wt/sub" "$T/wt/.claude/worktrees/OTHER/app" "$T/wt-2/app" "$T/wt0/x"; cd "$T/wt"
git init -q "$T/wt"; git init -q "$T/wt/.claude/worktrees/OTHER"                       # this worktree + a nested other worktree
ROOT=$(git rev-parse --show-toplevel)
D="$N1_HOME/memory/T-1"
lines() { paste -sd' ' "$1"; }

# ---- snapshot ----
add aaa111 bbb222
n1_containers_snapshot T-1 >/dev/null
eq "S1: snapshot lists pre-existing containers" "aaa111 bbb222" "$(lines "$D/containers.before")"

# ---- track: only containers new since the snapshot (AC1, AC4) ----
own ccc333; add ggg777; echo "ggg777|T-9|" >> "$FAKE/labels"   # ggg777: another run's container, appears in the same window
add hhh888; echo "hhh888||/elsewhere/stack" >> "$FAKE/labels"   # compose project outside the worktree
add ddd444; echo "ddd444||$ROOT/sub" >> "$FAKE/labels"           # compose project inside the worktree
add iii999; echo "iii999||$ROOT/.claude/worktrees/OTHER/app" >> "$FAKE/labels"   # SEC-3: another worktree nested under this root
mkdir -p "${ROOT}0/x"; add mmm999; echo "mmm999||${ROOT}0/x" >> "$FAKE/labels"      # SEC-4: prefix boundary
OUT=$(n1_containers_track T-1 local-testing)
has "T15: unowned new containers are surfaced" "ignored 4 new" "$OUT"
eq "T1: ledger has only the new containers" "ccc333 ddd444" "$(cut -f1 "$D/containers.tsv" | paste -sd' ')"
eq "T2: ledger records names" "name-ccc333 name-ddd444" "$(cut -f2 "$D/containers.tsv" | paste -sd' ')"
eq "T3: ledger records origin" "local-testing" "$(cut -f3 "$D/containers.tsv" | sort -u)"
eq "T4: restart policy set to no on new containers only (AC3)" "ccc333 ddd444" "$(lines "$FAKE/updated")"
has "T5: docker update uses --restart=no" "update --restart=no ccc333" "$(cat "$FAKE/calls")"
has "T6: track prints a summary" "tracked 2" "$OUT"

eq "T13: other run's / out-of-worktree containers not recorded (AC4)" "no" "$(grep -qE 'ggg777|hhh888|iii999|mmm999' "$D/containers.tsv" && echo yes || echo no)"
eq "T14: other run's / out-of-worktree containers not updated" "0" "$(grep -cE 'ggg777|hhh888|iii999|mmm999' "$FAKE/updated" || true)"

# ---- track is idempotent ----
n1_containers_track T-1 >/dev/null
eq "T7: re-track adds no ledger rows" "2" "$(wc -l < "$D/containers.tsv" | tr -d ' ')"
eq "T8: re-track does not re-update" "2" "$(wc -l < "$FAKE/updated" | tr -d ' ')"

# ---- track without a snapshot records nothing (fail safe toward AC4) ----
OUT=$(n1_containers_track T-2)
eq "T9: no snapshot -> no ledger" "no" "$([ -e "$N1_HOME/memory/T-2/containers.tsv" ] && echo yes || echo no)"
has "T10: no snapshot -> warns" "no snapshot" "$OUT"

# ---- docker update failure: still recorded, surfaced ----
own eee555
OUT=$(FAKE_UPDATE_FAIL=eee555 n1_containers_track T-1)
has "T11: update failure is surfaced" "could not set restart=no" "$OUT"
eq "T12: update-failed container is still recorded" "3" "$(wc -l < "$D/containers.tsv" | tr -d ' ')"

# ---- failed restart=no is retried on the next track call ----
: > "$FAKE/updated"
n1_containers_track T-1 >/dev/null
eq "R1: failed restart=no retried later" "eee555" "$(lines "$FAKE/updated")"
n1_containers_track T-1 >/dev/null
eq "R2: retried once it succeeded" "eee555" "$(lines "$FAKE/updated")"

# ---- explicit label of another ticket wins over compose working_dir ----
add xxx123; echo "xxx123|T-9|$ROOT/sub" >> "$FAKE/labels"
n1_containers_track T-1 >/dev/null
eq "O1: other ticket's label not recorded despite working_dir in worktree" "no" "$(grep -q xxx123 "$D/containers.tsv" && echo yes || echo no)"

# ---- teardown: enumeration failure is incomplete, not success ----
OUT=$(FAKE_PS_TRUNC_FAIL=1 n1_containers_teardown T-1); RC=$?
eq "E1: enumeration failure -> rc 1" "1" "$RC"
has "E2: enumeration failure reported" "teardown incomplete" "$OUT"
eq "E3: nothing removed on enumeration failure" "0" "$(wc -l < "$FAKE/removed" | tr -d ' ')"

# ---- teardown: only tracked containers; unrelated survive (AC2, AC4) ----
printf '%s\n' aaa111 bbb222 ccc333 eee555 ggg777 hhh888 iii999 mmm999 > "$FAKE/containers"   # ddd444 vanished before teardown
OUT=$(n1_containers_teardown T-1); RC=$?
eq "D1: teardown rc 0" "0" "$RC"
eq "D2: stopped only live tracked containers" "ccc333 eee555" "$(lines "$FAKE/stopped")"
eq "D3: removed only live tracked containers" "ccc333 eee555" "$(lines "$FAKE/removed")"
eq "D4: unrelated containers untouched" "aaa111 bbb222 ggg777 hhh888 iii999 mmm999" "$(lines "$FAKE/containers")"
eq "D5: no prune / compose-down ever issued" "0" "$(grep -cE 'prune|^compose ' "$FAKE/calls" || true)"
has "D6: rm uses -f -v" "rm -f -v ccc333" "$(cat "$FAKE/calls")"
has "D7: teardown prints a summary" "removed 2" "$OUT"
n1_containers_teardown T-1 >/dev/null
eq "D8: second teardown is a no-op" "2" "$(wc -l < "$FAKE/stopped" | tr -d ' ')"

# ---- rm failure on an existing container: reported, rc 1 ----
n1_containers_snapshot T-3 >/dev/null
OWN_T=T-3 own fff666
n1_containers_track T-3 >/dev/null
OUT=$(FAKE_RM_FAIL=fff666 n1_containers_teardown T-3); RC=$?
eq "F1: rm failure returns 1" "1" "$RC"
has "F2: rm failure is reported" "failed to remove" "$OUT"

# ---- nothing tracked ----
OUT=$(n1_containers_teardown T-2); RC=$?
eq "N1: no ledger -> rc 0" "0" "$RC"
has "N2: no ledger -> says none tracked" "none tracked" "$OUT"

# ---- fail closed: failed docker ps -> no baseline, nothing tracked (SEC-2) ----
OUT=$(FAKE_PS_FAIL=1 n1_containers_snapshot T-5)
has "P1: failed snapshot says not tracking" "not tracking" "$OUT"
eq "P2: failed snapshot leaves no baseline" "no" "$([ -e "$N1_HOME/memory/T-5/containers.before" ] && echo yes || echo no)"
n1_containers_snapshot T-5 >/dev/null; own jjj000 >/dev/null; OWN_T=T-5 own kkk111
SUM=$(cksum < "$N1_HOME/memory/T-5/containers.before")
FAKE_PS_FAIL=1 n1_containers_track T-5 >/dev/null
eq "P3: failed ps at track records nothing" "no" "$([ -s "$N1_HOME/memory/T-5/containers.tsv" ] && echo yes || echo no)"
eq "P4: failed ps at track leaves the baseline untouched" "$SUM" "$(cksum < "$N1_HOME/memory/T-5/containers.before")"
n1_containers_track T-5 >/dev/null
eq "P5: next track still records the owned container" "kkk111" "$(cut -f1 "$N1_HOME/memory/T-5/containers.tsv")"
# ---- no git root: label only (SEC-3) ----
n1_containers_snapshot T-6 >/dev/null; OWN_T=T-6 own nnn1; add ooo2; echo "ooo2||$ROOT/sub" >> "$FAKE/labels"
(cd "$T/empty" && n1_containers_track T-6 >/dev/null)
eq "G1: no git root records only labeled containers" "nnn1" "$(cut -f1 "$N1_HOME/memory/T-6/containers.tsv")"
grep -vE 'nnn1|ooo2' "$FAKE/containers" > "$FAKE/c.tmp"; mv "$FAKE/c.tmp" "$FAKE/containers"   # drop G1 fixtures
# ---- transient inspect failure is retried (CR-4) ----
n1_containers_snapshot T-7 >/dev/null; OWN_T=T-7 own ppp3
FAKE_INSPECT_FAIL=1 n1_containers_track T-7 >/dev/null
n1_containers_track T-7 >/dev/null
eq "R1: inspect failure retried on next track" "ppp3" "$(cut -f1 "$N1_HOME/memory/T-7/containers.tsv")"
# ---- later starts: track again picks up only newer owned containers, no stale baseline (CR-2, SEC-2) ----
OWN_T=T-5 own lll222
n1_containers_track T-5 >/dev/null
eq "L1: second track records the later-started container (after kkk111)" "kkk111 lll222" "$(cut -f1 "$N1_HOME/memory/T-5/containers.tsv" | paste -sd' ')"
eq "L2: baseline advanced after track" "1" "$(grep -c lll222 "$N1_HOME/memory/T-5/containers.before")"

# ---- docker missing: every helper is a no-op returning 0 ----
OUT=$( (PATH="$T/empty"; n1_containers_snapshot T-4; echo "rc=$?") 2>&1)
has "X1: docker missing -> note" "docker unavailable" "$OUT"
has "X2: docker missing -> rc 0" "rc=0" "$OUT"
OUT=$( (PATH="$T/empty"; n1_containers_teardown T-1; echo "rc=$?") 2>&1)
has "X3: teardown with docker missing -> rc 0" "rc=0" "$OUT"

# ---- invalid ticket id never builds a path ----
OUT=$(n1_containers_snapshot '../x'); RC=$?
has "I1: invalid id -> note" "invalid id" "$OUT"
eq "I2: invalid id -> rc 0" "0" "$RC"
eq "I3: invalid id wrote nothing" "no" "$([ -e "$N1_HOME/x" ] && echo yes || echo no)"

# ---- N1-404: n1_containers_live lists recorded containers that are still running ----
mkdir -p "$N1_HOME/memory/T-L"
printf 'live1\tpg-live\tlocal-testing\nstop2\tgone-one\tlocal-testing\n' > "$N1_HOME/memory/T-L/containers.tsv"
printf '%s\n' live1 other9 > "$FAKE/running"
OUT=$(n1_containers_live T-L); RC=$?
eq "LV1: lists only recorded containers that are running" "pg-live (live1)" "$OUT"
eq "LV2: running rows -> rc 0" "0" "$RC"
OUT=$(n1_containers_live T-NONE); RC=$?
eq "LV3: no ledger -> empty" "" "$OUT"
eq "LV4: no ledger -> rc 0" "0" "$RC"
OUT=$(FAKE_PS_FAIL=1 n1_containers_live T-L); RC=$?
eq "LV5: docker ps failure -> rc 1" "1" "$RC"
eq "LV6: docker ps failure -> no output" "" "$OUT"
printf 'live1\tbad\033[31mname\tlocal-testing\n' > "$N1_HOME/memory/T-L/containers.tsv"
eq "LV7: control chars stripped from names" "bad[31mname (live1)" "$(n1_containers_live T-L)"
OUT=$(n1_containers_live '../x'); RC=$?
eq "LV8: invalid id -> rc 0, empty" "0|" "$RC|$OUT"
: > "$N1_HOME/memory/T-L/containers.tsv"; : > "$FAKE/running"
for i in 01 02 03 04 05 06 07 08 09 10 11 12; do printf 'c%s\tn%s\tx\n' "$i" "$i" >> "$N1_HOME/memory/T-L/containers.tsv"; echo "c$i" >> "$FAKE/running"; done
eq "LV9: at most 10 rows" "10" "$(n1_containers_live T-L | wc -l | tr -d ' ')"
# PATH dirs holding only the tools the function needs: one without docker, one with the fake docker but no timeout
mkdir -p "$T/tools-nodocker" "$T/tools-notimeout"
for b in grep tr timeout; do p=$(command -v "$b") && ln -sf "$p" "$T/tools-nodocker/$b"; done
for b in grep tr cat env; do ln -sf "$(command -v "$b")" "$T/tools-notimeout/$b"; done
ln -sf "$FAKE/bin/docker" "$T/tools-notimeout/docker"
# the fake docker is a bash script with an env shebang; keep bash reachable via absolute path
BASH_BIN=$(command -v bash); ln -sf "$BASH_BIN" "$T/tools-notimeout/bash"; ln -sf "$BASH_BIN" "$T/tools-nodocker/bash"
OUT=$( (PATH="$T/tools-nodocker"; n1_containers_live T-L; echo "rc=$?") 2>&1)
has "LV10: docker missing (timeout present) -> rc 1" "rc=1" "$OUT"
OUT=$( (PATH="$T/tools-notimeout"; n1_containers_live T-L; echo "rc=$?") 2>&1)
has "LV11: timeout absent, docker present -> rc 1 (unknown, docker not run)" "rc=1" "$OUT"
case "$OUT" in *"n01 (c01)"*) no "LV12" "listed containers without timeout";; *) ok "LV12: timeout absent -> no containers listed";; esac

# ---- wiring (TQ-1): instruction text still calls the helpers ----
grep -q 'containers.sh' "$REPO_ROOT/lib/preamble.sh" && ok "W1: preamble sources containers.sh" || no "W1" "missing"
for f in n1_containers_snapshot n1_containers_track n1_containers_teardown n1_containers_orphans n1_containers_conflict n1_containers_release; do
    grep -q "$f" "$REPO_ROOT/skills/n1-start/procedures/local-testing-run.md" && ok "W2: local-testing.md calls $f" || no "W2" "$f missing"
done
LT="$REPO_ROOT/skills/n1-start/procedures/local-testing-run.md"
grep -q 'Recommended: `n1_containers_release`' "$LT" && no "W4" "name-conflict option still labelled Recommended" || ok "W4: stopped name-conflict option carries no Recommended label"
grep -q '`paused`, `restarting` or any other state' "$LT" && ok "W5: paused/restarting routed to the active-container prompt" || no "W5" "missing"
grep -q 'n1_containers_teardown' "$REPO_ROOT/skills/n1-finish/steps/06-cleanup.md" && ok "W3: finish backstop" || no "W3" "missing"

# ---- N1-170: inherited GIT_DIR/GIT_WORK_TREE must not make a non-repo compose dir look owned ----
n1_containers_snapshot T-N170 >/dev/null
add ppp111; echo "ppp111||$T/empty" >> "$FAKE/labels"
OUT=$(GIT_DIR="$ROOT/.git" GIT_WORK_TREE="$ROOT" n1_containers_track T-N170)
has "T16: tracking ran and surfaced the unowned container" "ignored 1 new" "$OUT"
eq "T16: GIT_DIR/GIT_WORK_TREE leak does not claim a non-repo compose dir" "no" "$(grep -q ppp111 "$N1_HOME/memory/T-N170/containers.tsv" && echo yes || echo no)"

# ---- N1-659: dependency worktree roots ----
git -C "$ROOT" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m init
git -C "$ROOT" worktree add -q "$T/dep-wt" >/dev/null 2>&1
mkdir -p "$T/dep-wt/svc"; git init -q "$T/foreign"
DEP=$(git -C "$T/dep-wt" rev-parse --show-toplevel)
eq "DW1: worktree of this repo accepted, toplevel printed" "$DEP" "$(n1_containers_dep_root "$T/dep-wt/svc")"
n1_containers_dep_root "$T/foreign" >/dev/null && R=yes || R=no
eq "DW2: worktree of another repo rejected" "no" "$R"
n1_containers_dep_root "$T/wt-2" >/dev/null && R=yes || R=no
eq "DW2b: non-git directory rejected" "no" "$R"
(cd "$ROOT" && n1_containers_dep_root "$(realpath --relative-to="$ROOT" "$T/dep-wt")") >/dev/null && R=yes || R=no   # resolves to a real worktree from here: only the absolute-path guard rejects it
eq "DW2c: relative path rejected" "no" "$R"
n1_containers_dep_root "$T/dep-wt/it's" >/dev/null && R=yes || R=no
eq "DW2d: path with a single quote rejected" "no" "$R"
add dw0; echo "dw0||$DEP/svc" >> "$FAKE/labels"            # dependency already running before this run
n1_containers_dep_busy "$DEP" && R=yes || R=no
eq "DW10: dependency stack already running -> busy (reuse)" "yes" "$R"
n1_containers_snapshot T-DWA >/dev/null; n1_containers_snapshot T-DWB >/dev/null; n1_containers_snapshot T-DWC >/dev/null; n1_containers_snapshot T-DWD >/dev/null
add dw1; echo "dw1||$DEP/svc" >> "$FAKE/labels"            # dependency stack started by this run
add dw2; echo "dw2|T-9|$DEP/svc" >> "$FAKE/labels"         # another ticket's labeled container in the dependency dir
add dw3; echo "dw3||$T/foreign" >> "$FAKE/labels"          # compose project in an unrelated repository
n1_containers_track T-DWA local-testing >/dev/null
eq "DW3: without a dependency root the dependency container is ignored" "" "$(cut -f1 "$N1_HOME/memory/T-DWA/containers.tsv")"
OUT=$(n1_containers_track T-DWB local-testing "$T/dep-wt")
eq "DW4: dependency container tracked with a validated root" "dw1" "$(cut -f1 "$N1_HOME/memory/T-DWB/containers.tsv" | paste -sd' ')"
has "DW5: other ticket's label and unrelated repo still ignored" "ignored 2 new" "$OUT"
eq "DW6: container running before the snapshot not recorded" "no" "$(grep -q dw0 "$N1_HOME/memory/T-DWB/containers.tsv" && echo yes || echo no)"
OUT=$(n1_containers_track T-DWC local-testing "$T/foreign")
has "DW7: unvalidated root rejected with a message" "dependency root rejected" "$OUT"
eq "DW8: rejected root widens nothing" "" "$(cut -f1 "$N1_HOME/memory/T-DWC/containers.tsv")"
: > "$FAKE/removed"
OUT=$(n1_containers_track T-DWD local-testing "$T/dep-wt")   # T-DWD baseline predates dw1, which T-DWB already claimed
eq "DW11: container already in another run's ledger is not claimed again" "" "$(cut -f1 "$N1_HOME/memory/T-DWD/containers.tsv")"
n1_containers_teardown T-DWB >/dev/null
eq "DW9: teardown removes the tracked dependency container only" "dw1" "$(lines "$FAKE/removed")"
grep -q 'n1_containers_dep_root' "$LT" && ok "W6: run procedure validates the dependency worktree" || no "W6" "missing"
grep -qF "local-testing '<DEP_ROOT>'" "$LT" && ok "W7: run procedure passes the dependency root to track" || no "W7" "missing"
grep -qF '**Dependency:**' "$LT" && ok "W8: report has a Dependency line" || no "W8" "missing"
PL="$REPO_ROOT/agents/local-test-planner.md"
grep -qF '**Dependency worktree:**' "$PL" && grep -qF '**Dependency start command:**' "$PL" && ok "W9: plan format names a dependency worktree" || no "W9" "missing"
grep -qF 'COMPOSE_PROJECT_NAME' "$PL" && ok "W10: planner forbids project-name overrides" || no "W10" "missing"

# ---- N1-658/N1-660: orphan sweep (deleted compose working_dir, only under an N1 worktree root) ----
mkdir -p "$T/live-wt/VEL-2" "$T/gone/.claude/worktrees"   # still used by the CF block below
OR=$(cd "$T" && pwd -P)/or                                  # physical path: git worktree list prints resolved paths
MAIN="$OR/main"; ORCA="$OR/orca/main"                       # roots: $MAIN/.claude/worktrees and $ORCA (parent of a linked worktree)
mkdir -p "$MAIN/.claude/worktrees" "$MAIN/.claude/escape" "$ORCA" "${ORCA}-evil" "$OR/otherdistro" "$OR/norepo"
git init -q "$MAIN"
git -C "$MAIN" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m init
git -C "$MAIN" worktree add -q -b live "$ORCA/LIVE" >/dev/null 2>&1
PREV_PWD=$PWD; cd "$MAIN"
NOMNT=""; for x in q r s t u v w x y z; do [ -e "/mnt/$x" ] || { NOMNT="/mnt/$x"; break; }; done
cat > "$FAKE/psfmt" <<EOF
aa01|assistant-postgres|exited|vel-1775|$MAIN/.claude/worktrees/VEL-1775
bb02|api-run|running|vel-1776|$ORCA/VEL-1776
cc03|live-db|exited|vel-2|$ORCA/LIVE
dd04|plain|exited||
ee05|winpath|exited|p5|C:\\Dev\\x
ff06|nomount|exited|p6|${NOMNT:-/mnt/q}/gone/VEL-6
ab07|created-one|created|vel-7|$ORCA/VEL-7
zz!!|bad-id|exited|p8|$ORCA/VEL-8
fa11|other-distro|exited|vel-50|$OR/otherdistro/VEL-50
fb12|dotdot|exited|vel-51|$MAIN/.claude/worktrees/../escape/VEL-51
fc13|sibling|exited|vel-52|${ORCA}-evil/VEL-52
EOF
: > "$FAKE/calls"; : > "$FAKE/removed"; : > "$FAKE/stopped"
OUT=$(n1_containers_orphans)
eq "OR0: listing without --rm removes nothing" "" "$(lines "$FAKE/removed")"
has "OR0b: stopped orphan listed with its state" "$(printf 'exited\taa01\tassistant-postgres\tvel-1775\t%s' "$MAIN/.claude/worktrees/VEL-1775")" "$OUT"
eq "OR0c (N1-660): listing omits a deleted path outside every root" "0" "$(grep -c fa11 <<<"$OUT")"
OUT=$(n1_containers_orphans --rm); RC=$?
eq "OR1 (AC1): stopped and created orphans under a root removed by id" "aa01 ab07" "$(lines "$FAKE/removed")"
has "OR2: removal recorded in output" "$(printf 'removed\taa01\tassistant-postgres\tvel-1775')" "$OUT"
has "OR3 (AC2): running orphan under a linked-worktree parent reported" "$(printf 'running\tbb02\tapi-run\tvel-1776\t%s' "$ORCA/VEL-1776")" "$OUT"
eq "OR3b (AC2): running orphan never stopped" "" "$(lines "$FAKE/stopped")"
eq "OR4: live worktree, plain run, Windows path and bad id skipped" "0" "$(grep -cE 'cc03|dd04|ee05|bad-id' <<<"$OUT")"
[ -n "$NOMNT" ] && eq "OR4b: path under an unmounted /mnt drive is not an orphan" "0" "$(grep -c ff06 <<<"$OUT")"
eq "OR5 (AC5): no prune, no rm -v, no rm -f in the sweep" "0" "$(grep -cE 'prune|^rm .*-[vf]' "$FAKE/calls")"
eq "OR6: sweep rc 0" "0" "$RC"
eq "OR11 (N1-660 AC3): stopped container, absent working_dir outside every root -> not reported" "0" "$(grep -c fa11 <<<"$OUT")"
eq "OR11b (N1-660 AC3): ... and never removed" "0" "$(grep -cxF fa11 "$FAKE/removed")"
eq "OR12 (N1-660): '..' segment escaping a root -> skipped" "0" "$(grep -c fb12 <<<"$OUT")"
eq "OR13 (N1-660): sibling prefix <root>-evil -> skipped" "0" "$(grep -c fc13 <<<"$OUT")"
OUT=$(FAKE_RM_FAIL=aa01 n1_containers_orphans --rm)
has "OR7: rm failure marked, sweep continues" "$(printf 'rm-failed\taa01')" "$OUT"
OUT=$(DOCKER_HOST=tcp://10.0.0.1:2376 n1_containers_orphans --rm)
eq "OR8: remote DOCKER_HOST -> nothing swept" "" "$OUT"
OUT=$(FAKE_CTX_HOST=ssh://user@remote n1_containers_orphans --rm)
eq "OR8b: remote docker context -> nothing swept" "" "$OUT"
OUT=$(FAKE_CTX_FAIL=1 n1_containers_orphans --rm)
eq "OR8c: context endpoint unknown -> nothing swept" "" "$OUT"
mkdir -p "$ORCA/priv/sub"; printf 'ac09|locked|exited|p9|%s\n' "$ORCA/priv/sub/VEL-9" > "$FAKE/psfmt"; chmod 000 "$ORCA/priv/sub"
OUT=$(n1_containers_orphans --rm); chmod 755 "$ORCA/priv/sub"
eq "OR8e: unsearchable parent -> not an orphan, not removed" "" "$OUT"
printf 'ad10|noparent|exited|p10|%s\n' "$ORCA/nonexistent-parent/VEL-10" > "$FAKE/psfmt"
OUT=$(n1_containers_orphans --rm)
eq "OR8f: missing parent (foreign namespace) -> not an orphan" "" "$OUT"
OUT=$(FAKE_PS_FAIL=1 n1_containers_orphans --rm); RC=$?
eq "OR9: docker ps failure -> empty, rc 0" "|0" "$OUT|$RC"
OUT=$( (PATH="$T/empty"; n1_containers_orphans --rm; echo "rc=$?") 2>&1)
eq "OR10: docker missing -> rc 0" "rc=0" "$OUT"
printf 'aa01|assistant-postgres|exited|vel-1775|%s\n' "$MAIN/.claude/worktrees/VEL-1775" > "$FAKE/psfmt"; : > "$FAKE/removed"
OUT=$(cd "$OR/norepo" && GIT_CEILING_DIRECTORIES="$OR" n1_containers_orphans --rm); RC=$?
eq "OR14 (N1-660): outside a git repo -> no roots, nothing reported or removed, rc 0" "|0|" "$OUT|$RC|$(lines "$FAKE/removed")"
cd "$PREV_PWD"

# ---- N1-658: name-conflict owner lookup ----
printf 'live-db|cc03|/live-db|exited|vel-2|%s\napi-run|bb02|/api-run|running|vel-1776|%s\n' "$T/live-wt/VEL-2" "$T/gone/VEL-1776" > "$FAKE/inspect"
eq "CF1: stopped conflict in a live worktree names ticket" "$(printf 'exited\tcc03\tlive-db\tvel-2\t%s\tyes\tVEL-2' "$T/live-wt/VEL-2")" "$(n1_containers_conflict live-db)"
eq "CF2: running conflict from a deleted worktree" "$(printf 'running\tbb02\tapi-run\tvel-1776\t%s\tno\tVEL-1776' "$T/gone/VEL-1776")" "$(n1_containers_conflict api-run)"
OUT=$(FAKE_CTX_HOST=ssh://user@remote n1_containers_conflict api-run | cut -f6)
eq "CF2b: remote context -> conflict worktree-exists is unknown, not no" "-" "$OUT"
OUT=$(n1_containers_conflict nope); RC=$?
eq "CF3: unknown container -> empty, rc 0" "|0" "$OUT|$RC"
eq "CF4: conflict lookup is read-only" "" "$(lines "$FAKE/stopped")"

# ---- N1-658: user-confirmed release ----
: > "$FAKE/calls"; : > "$FAKE/removed"; : > "$FAKE/stopped"
OUT=$(n1_containers_release cc03); RC=$?
eq "RL1: release stops then removes by id" "stop cc03|rm cc03" "$(paste -sd'|' "$FAKE/calls")"
eq "RL2: release rc 0" "0" "$RC"
has "RL3: release reports removal" "removed cc03" "$OUT"
: > "$FAKE/calls"
OUT=$(n1_containers_release -f); RC=$?
eq "RL4: option-like id rejected without a docker call" "1|0" "$RC|$(wc -l < "$FAKE/calls" | tr -d ' ')"
OUT=$(FAKE_RM_FAIL=cc03 n1_containers_release cc03); RC=$?
eq "RL5: rm failure -> rc 1" "1" "$RC"

grep -qF 'never run `docker compose down|stop|rm` in `<DEP_ROOT>`' "$LT" && grep -qF 'no `docker compose down|stop|rm`' "$PL" && ok "W11: cleanup barred from tearing down the dependency stack" || no "W11" "missing"

[ "$FAIL" -eq 0 ] && echo "ALL PASSED" || echo "SOME FAILED"
exit $FAIL
