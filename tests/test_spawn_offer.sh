#!/usr/bin/env bash
# N1-784: key-to-repo resolver, fullAuto spawn gate, n1_spawn_worker and the spawn-offer wiring. Orca is a stub.
# Run: bash tests/test_spawn_offer.sh
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FAIL=0
ok() { echo "PASS: $1"; }
no() { echo "FAIL: $1 -- $2"; FAIL=1; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi; }
has() { case "$3" in *"$2"*) ok "$1";; *) no "$1" "'$2' not in '$3'";; esac; }
hasnt() { case "$3" in *"$2"*) no "$1" "'$2' unexpectedly in '$3'";; *) ok "$1";; esac; }

T=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$T"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
unset N1_HEADLESS N1_QUEUE_RUN_ID N1_UNATTENDED N1_RUN_ID
ROOT="$T/n1"; mkdir -p "$ROOT"
export N1_HOME="$ROOT/cur" CLAUDE_PLUGIN_ROOT="$REPO_ROOT"; mkdir -p "$N1_HOME/memory"
source "$REPO_ROOT/lib/config.sh"
declare -F n1_orca >/dev/null || source "$REPO_ROOT/lib/host.sh"
source "$REPO_ROOT/lib/frontmatter.sh"
source "$REPO_ROOT/lib/notify.sh"
source "$REPO_ROOT/lib/queue.sh"

cfg() { mkdir -p "$ROOT/$1"; printf '%s\n' "$2" > "$ROOT/$1/config.json"; }
mkdir -p "$T/repos/inf" "$T/repos/jc" "$T/repos/v1" "$T/repos/v2"
cfg cur   '{"tracker":{"projectKey":"N1"},"ticketTagging":{"service":"plugin"}}'
cfg n1    '{"tracker":{"projectKey":"N1"}}'
cfg inf   '{"tracker":{"projectKey":"VEL"},"ticketTagging":{"service":"inference"},"repoPath":"'"$T/repos/inf"'"}'
cfg acl   '{"tracker":{"projectKey":"VEL"},"ticketTagging":{"service":"tailnet-acl"}}'
cfg jc    '{"tracker":{"projectKey":"JC"},"repoPath":"'"$T/repos/jc"'"}'
cfg tp    '{"tracker":{"projectKey":"TP"}}'
cfg v1    '{"tracker":{"projectKey":"LC"},"repoPath":"'"$T/repos/v1"'"}'
cfg v2    '{"tracker":{"projectKey":"LC"},"repoPath":"'"$T/repos/v2"'"}'
cfg gone  '{"tracker":{"projectKey":"GN"},"ticketTagging":{"service":"gone"},"repoPath":"'"$T/repos/missing"'"}'
kr() { local o rc=0; o=$(n1_key_repo "$1" "$2" "$ROOT") || rc=$?; case "$rc" in 0) printf '%s' "$o" ;; 1) echo rc1 ;; *) printf 'rc%s:%s' "$rc" "$o" ;; esac; }
TAB=$'\t'

# ---- n1_key_repo (D8) ----
eq "R1: service prefix resolves to its repo" "$ROOT/inf${TAB}$T/repos/inf" "$(kr VEL-1 'inference | Add batching')"
eq "R1b (CR-1): the § 3 sanitized title (extra pipes removed, service prefix kept) resolves" "$ROOT/inf${TAB}$T/repos/inf" "$(kr VEL-1 'inference | Add batching v2 x')"
eq "R1c (SEC-1): service whose home owns another projectKey -> unresolved" "rc1" "$(kr N1-4 'inference | Add batching')"
eq "R1d (SEC-1): service tag of another repo cannot move the key into it" "rc1" "$(kr JC-4 'plugin | x')"
eq "R2 (N1-813): service without repoPath -> rc 2 with its home" "rc2:$ROOT/acl${TAB}" "$(kr VEL-2 'tailnet-acl | Grant SSH')"
eq "R3: unknown service -> unresolved" "rc1" "$(kr VEL-3 'nope | x')"
eq "R4: service of the current repo resolves to the current home" "$ROOT/cur${TAB}" "$(kr N1-5 'plugin | x')"
eq "R5: shared key, current repo among matches -> current home" "$ROOT/cur${TAB}" "$(kr N1-6 'Plain title')"
eq "R6: unique key with repoPath" "$ROOT/jc${TAB}$T/repos/jc" "$(kr JC-7 'Plain title')"
eq "R7 (N1-813): unique key without repoPath -> rc 2 with its home" "rc2:$ROOT/tp${TAB}" "$(kr TP-8 'Plain title')"
eq "R8: shared key, current repo not among matches -> unresolved" "rc1" "$(kr LC-9 'Plain title')"
eq "R9: no config for the key -> unresolved" "rc1" "$(kr ZZ-1 'Plain title')"
eq "R10: invalid key -> unresolved" "rc1" "$(kr 'X-1;rm' 'Plain title')"
eq "R11: lowercase key prefix matches" "$ROOT/jc${TAB}$T/repos/jc" "$(kr jc-7 'Plain title')"
eq "R14 (N1-813): service whose repoPath dir is missing -> rc 2" "rc2:$ROOT/gone${TAB}" "$(kr GN-14 'gone | x')"
eq "R15 (N1-813): unique key whose repoPath dir is missing -> rc 2" "rc2:$ROOT/gone${TAB}" "$(kr GN-15 'Plain title')"

mkdir -p "$T/outside"; printf '%s\n' '{"tracker":{"projectKey":"OQ"},"ticketTagging":{"service":"outsvc"}}' > "$T/outside/config.json"
eq "R16 (CR-1): current home outside the scanned root resolves without a service" "$T/outside${TAB}" "$(N1_HOME="$T/outside" kr OQ-1 'Plain title')"
eq "R17 (CR-1): current home outside the scanned root resolves by its service" "$T/outside${TAB}" "$(N1_HOME="$T/outside" kr OQ-1 'outsvc | x')"
eq "R18 (CR-1): outside current home does not own another key" "rc1" "$(N1_HOME="$T/outside" kr OQ-1 'inference | x')"

# ---- intake.md § Repo resolution snippets, executed (N1-813 AC5, AC7) ----
cfg bf '{"tracker":{"projectKey":"BF"}}'
mkdir -p "$T/h" && ln -s "$ROOT" "$T/h/.n1"
snip() { awk -v m="$1" '/^```bash$/ { b = ""; on = 1; next } /^```$/ { if (on && index(b, m)) printf "%s", b; on = 0; next } on { b = b $0 "\n" }' "$REPO_ROOT/skills/n1-queue/steps/intake.md" | grep -v 'preamble.sh'; }
resolve() { # <KEY> <title>
    local c; c=$(snip N1_TITLE_813); c="${c//<KEY>/$1}"; c="${c//<title>/$2}"
    (HOME="$T/h" N1_ROOT="$REPO_ROOT"; export HOME N1_ROOT; eval "$c") 2>&1
}
enter() { # <home> <path>
    local c; c=$(snip N1_PATH_813); c="${c//<HOME>/$1}"; c="${c//<entered path>/$2}"
    (HOME="$T/h"; export HOME; eval "$c") 2>&1
}
eq "S1 (AC7): service ticket resolves to its repo, no spans flag" "RC=0${TAB}HOME=$T/h/.n1/inf${TAB}REPO=$T/repos/inf${TAB}SPANS=no" "$(resolve VEL-1 'inference | Add batching')"
eq "S2 (AC7): title naming a second configured service sets SPANS=yes" "RC=0${TAB}HOME=$T/h/.n1/inf${TAB}REPO=$T/repos/inf${TAB}SPANS=yes" "$(resolve VEL-1 'inference | plugin | Add batching')"
eq "S3 (AC5): home without repoPath maps to RC=2 with its home" "RC=2${TAB}HOME=$T/h/.n1/bf${TAB}REPO=${TAB}SPANS=no" "$(resolve BF-8 'Plain title')"
mkdir -p "$T/repos/bf/sub" && git -C "$T/repos/bf" init -q
eq "S4 (AC5): path below the git toplevel is rejected, repoPath unchanged" "NOT_TOPLEVEL|null" "$(enter "$ROOT/bf" "$T/repos/bf/sub")|$(jq -r '.repoPath' "$ROOT/bf/config.json")"
eq "S5 (AC5): non-directory path is rejected" "NOT_TOPLEVEL" "$(enter "$ROOT/bf" "$T/repos/nope")"
eq "S6 (AC5): git toplevel is accepted and backfilled as repoPath" "REPO=$T/repos/bf|$T/repos/bf" "$(enter "$ROOT/bf" "$T/repos/bf")|$(jq -r '.repoPath' "$ROOT/bf/config.json")"
eq "S7 (AC5): after the backfill the home resolves without asking" "RC=0${TAB}HOME=$T/h/.n1/bf${TAB}REPO=$T/repos/bf${TAB}SPANS=no" "$(resolve BF-8 'Plain title')"
git init -q "$T/repos/other"; cfg oth '{"tracker":{"projectKey":"OT"}}'
eq "S6b (SEC-1): a repo that maps to another home is refused, repoPath unchanged" "HOME_MISMATCH|null" "$(enter "$ROOT/oth" "$T/repos/bf")|$(jq -r '.repoPath' "$ROOT/oth/config.json")"

# ---- n1_spawn_gate (D4) ----
mkdir -p "$T/ga" "$T/gb"
ON='{"autonomy":{"fullAuto":true},"finishWork":{"mergeOnFinish":true}}'
OFF='{"autonomy":{"fullAuto":true},"finishWork":{"mergeOnFinish":false}}'
for a in on off; do for b in on off; do
    [ $a = on ] && echo "$ON" > "$T/ga/config.json" || echo "$OFF" > "$T/ga/config.json"
    [ $b = on ] && echo "$ON" > "$T/gb/config.json" || echo "$OFF" > "$T/gb/config.json"
    want=ask; [ $a = on ] && [ $b = on ] && want=auto
    eq "G: blocked=$a blocker=$b -> $want" "$want" "$(n1_spawn_gate "$T/ga" "$T/gb")"
done; done
echo '{"autonomy":{"fullAuto":"true"},"finishWork":{"mergeOnFinish":true}}' > "$T/gb/config.json"; echo "$ON" > "$T/ga/config.json"
eq "G: string true is not true" ask "$(n1_spawn_gate "$T/ga" "$T/gb")"
eq "G: caller N1_HOME unchanged" "$ROOT/cur" "$N1_HOME"

# ---- n1_spawn_worker ----
STUB="$T/orca"; LOG="$T/orca.log"
cat > "$STUB" <<'EOF'
#!/usr/bin/env bash
printf '<%s>' "$@" >> "$STUB_LOG"; echo >> "$STUB_LOG"
case "$1 $2" in
  "status --json") echo '{"ok":true,"result":{"runtime":{"reachable":true}}}' ;;
  "jira connection") echo '{"ok":true,"result":{"connected":true}}' ;;
  "worktree create") [ -n "${STUB_CREATE_FAIL:-}" ] && { echo '{"ok":false,"error":{"message":"create failed"}}'; exit 1; }
                     echo '{"ok":true,"result":{"worktree":{"path":"/x"},"handle":"term_new"}}' ;;
  *) echo '{"ok":true,"result":{}}' ;;
esac
EOF
chmod +x "$STUB"
export STUB_LOG="$LOG" ORCA_CLI_COMMAND="$STUB" ORCA_TERMINAL_HANDLE=term_blocked
rs() { : > "$LOG"; }
# scratch repo for the current home: n1_find_workspace reads `git worktree list` of the cwd, so the tests must not run inside the plugin repo
git init -q -b main "$T/repos/cur"; git -C "$T/repos/cur" commit -q --allow-empty -m init; cd "$T/repos/cur"
# target repo with a home: git repo $T/repos/jc, home $ROOT/jc (key JC); current home $ROOT/cur, parent P-1
git init -q -b main "$T/repos/jc"; git -C "$T/repos/jc" commit -q --allow-empty -m init
echo '{"tracker":{"projectKey":"JC","mcp":"jc-mcp"},"repoPath":"'"$T/repos/jc"'"}' > "$ROOT/jc/config.json"
mkdir -p "$N1_HOME/memory/P-1"; printf -- '---\nstep: ticket\n---\n' > "$N1_HOME/memory/P-1/overview.md"
HF="$ROOT/jc/memory/JC-7/.notify-handle"

rs; OUT=$(n1_spawn_worker JC-7 "$ROOT/jc" yes P-1)
eq "S1: other repo, mail yes -> ok" "spawn:ok JC-7 term_new mail:yes" "$OUT"
has "S1: created in the target repo" "<--no-parent><--repo><path:$T/repos/jc>" "$(cat "$LOG")"
has "S1: --reference from the target home's tracker.mcp" "<--reference><JC-7>" "$(cat "$LOG")"
has "S1: resume prompt" "</n1:n1-start JC-7 --no-handoff>" "$(cat "$LOG")"
eq "S1: cross-home handle written" term_blocked "$(cat "$HF" 2>/dev/null)"
has "S1: parent records the spawn" "spawned: JC-7 JC-7" "$(cat "$N1_HOME/memory/P-1/overview.md")"
eq "S1: caller N1_HOME unchanged" "$ROOT/cur" "$N1_HOME"

git -C "$T/repos/jc" worktree add -q -b jc-7 "$T/wts/JC-7" main
rs; eq "S2: running blocker with our handle -> covered" "spawn:skip (covered)" "$(n1_spawn_worker JC-7 "$ROOT/jc" yes P-1)"
hasnt "S2: never started twice" "worktree create" "$(cat "$LOG")"
eq "S2: handle recorded in the spawned line" "spawned: JC-7 JC-7 term_new" "$(grep '^spawned: JC-7' "$N1_HOME/memory/P-1/overview.md")"
mkdir -p "$N1_HOME/memory/P-2"; printf -- '---\nstep: ticket\n---\n' > "$N1_HOME/memory/P-2/overview.md"
n1_spawn_worker JC-7 "$ROOT/jc" yes P-2 >/dev/null
eq "S2b (CX-1/CR-5): covered blocker is recorded for a second parent with the worker handle" "spawned: JC-7 JC-7 term_new" "$(grep '^spawned: JC-7' "$N1_HOME/memory/P-2/overview.md")"
rm -f "$HF"
eq "S3: existing workspace without our handle -> workspace" "spawn:skip (workspace)" "$(n1_spawn_worker JC-7 "$ROOT/jc" no)"
eq "S3: parent has one spawned line" 1 "$(grep -c '^spawned: JC-7' "$N1_HOME/memory/P-1/overview.md")"

rs; OUT=$(n1_spawn_worker N1-9 "$ROOT/cur" no P-1)
eq "S4: current repo, mail no -> ok" "spawn:ok N1-9 term_new mail:no" "$OUT"
hasnt "S4: no --repo for the current repo" "<--repo>" "$(cat "$LOG")"
eq "S4: no handle for mail no" no "$([ -e "$N1_HOME/memory/N1-9/.notify-handle" ] && echo yes || echo no)"

mkdir -p "$N1_HOME/memory/N1-10"
rs; n1_spawn_worker N1-10 "$ROOT/cur" no >/dev/null
eq "S5: mail no removes the handle the handoff wrote into an existing memory dir" no \
    "$([ -e "$N1_HOME/memory/N1-10/.notify-handle" ] && echo yes || echo no)"

rs; eq "S6: headless -> no handle, mail:no" "spawn:ok JC-8 term_new mail:no" "$(N1_HEADLESS=1 n1_spawn_worker JC-8 "$ROOT/jc" yes)"
rs; eq "S7: create failure -> failed" "spawn:failed (create failed)" "$(STUB_CREATE_FAIL=1 n1_spawn_worker JC-11 "$ROOT/jc" yes)"
eq "S7: no handle left after a failure" no "$([ -e "$ROOT/jc/memory/JC-11/.notify-handle" ] && echo yes || echo no)"
eq "S8: invalid key" "spawn:failed (invalid ticket id)" "$(n1_spawn_worker 'JC-1;x' "$ROOT/jc" yes)"
eq "S9: home without config" "spawn:failed (no config)" "$(n1_spawn_worker JC-1 "$T/none" yes)"
eq "S10: other home without repoPath" "spawn:failed (no repoPath)" "$(n1_spawn_worker TP-1 "$ROOT/tp" yes)"
eq "S11: invalid mail flag" "spawn:failed (invalid mail)" "$(n1_spawn_worker JC-1 "$ROOT/jc" maybe)"
eq "S12: workspace manager inactive" "spawn:failed (workspace manager inactive)" \
    "$( (unset ORCA_CLI_COMMAND _N1_ORCA_ACTIVE; n1_spawn_worker JC-12 "$ROOT/jc" yes) )"

# ---- wiring ----
cd "$REPO_ROOT"
SO=references/spawn-offer.md
has "W: offer precondition skips headless, queue, no Orca" 'N1_QUEUE_RUN_ID' "$(cat $SO)"
has "W: offer starts through n1_spawn_worker" 'n1_spawn_worker "$K" "$H" "$MAIL" "$P"' "$(cat $SO)"
has "W: fallback prints the manual command" 'Start it yourself: /n1:n1-start <KEY>' "$(cat $SO)"
eq "W: follow-up option list has one Recommended" 1 "$(sed -n '/^### Follow-ups/,/^### Blockers/p' $SO | grep -c '(Recommended)')"
eq "W: blocker option list has one Recommended" 1 "$(sed -n '/^### Blockers/,/^## § Start/p' $SO | grep -c '(Recommended)')"
has "W: follow-ups recommend None" 'None (Recommended)' "$(cat $SO)"
has "W: blockers recommend All" 'All <N> (Recommended)' "$(cat $SO)"
FC=skills/n1-finish/steps/06-cleanup.md
has "W: n1-finish has the spawn offer" '## Spawn Offer' "$(cat $FC)"
eq "W: spawn offer precedes the cleanup call" yes "$([ "$(grep -n '^## Spawn Offer' $FC | cut -d: -f1)" -lt "$(grep -n '^## One Cleanup Call' $FC | cut -d: -f1)" ] && echo yes || echo no)"
has "W: n1-finish follows spawn-offer.md" 'references/spawn-offer.md' "$(cat $FC)"
has "W: tail-worker never asks" 'tail-worker never runs it' "$(cat $FC)"
eq "W1 (N1-784): skills outside n1-start never name n1_orca_handoff" "" "$(grep -rlE 'n1_orca_handoff' skills agents | grep -v '^skills/n1-start/' || true)"
has "W: handoff tail:complete runs the spawn offer" 'run 06 § Spawn Offer first' "$(grep '^- `tail:complete`' skills/n1-finish/steps/handoff.md)"
has "W: tail-worker skips the spawn offer" 'do not run § One Cleanup Call or § Spawn Offer' "$(cat agents/tail-worker.md)"
has "W: spawn-offer validates the home slug" '[A-Za-z0-9._-]+' "$(cat $SO)"
has "W: n1-run F9 validates the home slug" '[A-Za-z0-9._-]+' "$(cat references/freeform-ticket-filing.md)"
hasnt "W: Gate 3 stays report-only" 'spawn-offer' "$(cat skills/n1-start/procedures/output-gates.md)"

BC=references/blocker-check.md; BR=skills/n1-start/procedures/blocker-resume.md
has "W: § Workers section" '## § Workers' "$(cat $BC)"
has "W: resolver per blocker" 'n1_key_repo "$K" "$TITLE"' "$(cat $BC)"
has "W: gate per blocker" 'n1_spawn_gate "$CUR" "$H"' "$(cat $BC)"
has "W: titles reach shell only through a quoted heredoc" "<<'N1_BLOCKERS_5d2e'" "$(cat $BC)"
has "W: only blockers without a PR get a worker (D7)" 'PR column `-`' "$(cat $BC)"
has "W: auto path loads blocker-resume" 'procedures/blocker-resume.md' "$(cat $BC)"
has "W: uncovered blocker keeps the watch" 'not covered' "$(cat $BC)"
has "W: headless branch unchanged" 'claude -p` run and can resume it is unverified (N1-634)' "$(cat $BC)"
has "W: resume matches the done subject" 'n1-run <KEY>: done' "$(cat $BR 2>/dev/null)"
has "W (CR-1): § 3 keeps the service prefix for the resolver" 'except the ` | ` after a leading `<service>` tag' "$(cat $BC)"
has "W (CR-2): blocker-check skips the watch when § Workers covered every blocker" 'unless § Workers ended the run with every open blocker covered' "$(cat $BC)"
TK=skills/n1-start/steps/ticket.md; BW=skills/n1-start/procedures/blocker-watch.md
has "W (N1-789): ticket step carries the Workers exception" 'unless § Workers ended the run with every open blocker covered' "$(cat $TK)"
has "W (N1-789): ticket step points at § Report branch 3" '§ Report branch 3' "$(cat $TK)"
has "W (N1-789): blocker-watch points at § Report branch 3" '§ Report branch 3' "$(cat $BW)"
hasnt "W (N1-789): ticket step has no branch 4" 'branch 4' "$(cat $TK)"
hasnt "W (N1-789): blocker-watch has no branch 4" 'branch 4' "$(cat $BW)"
has "W (CR-6): resume compares the sender with the recorded handle" '`<from>` equal to it' "$(cat $BR 2>/dev/null)"
has "W: resume re-runs n1-start" '/n1:n1-start <ID>' "$(cat $BR 2>/dev/null)"
has "W: mail is untrusted data" 'untrusted data' "$(cat $BR 2>/dev/null)"

exit $FAIL
