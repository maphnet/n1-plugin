#!/usr/bin/env bash
# N1-405: pre-push scope gate for Codex fix commits (allowlist, N1-161 siblings, DENY, reset+patch). It never pushes.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
G="$ROOT/scripts/codex-push-gate.sh"
FAIL=0
eq() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (got '$3', want '$2')"; FAIL=1; fi; }
git init -q --bare "$TMP/remote.git"
git init -q -b feat "$TMP/w"; cd "$TMP/w"
git config user.email t@t; git config user.name t
git remote add origin "$TMP/remote.git"
echo a > a.txt; mkdir -p .github; echo y > .github/ci.yml; echo b > b.txt
git add -A; git commit -qm base; git push -q origin feat
git rev-parse HEAD > "$TMP/start"
REMOTE0=$(git -C "$TMP/remote.git" rev-parse feat)
printf 'a.txt\n.github/ci.yml\n' > "$TMP/allowed"
: > "$TMP/empty"
eq "empty diff" "push:none" "$(bash "$G" "$TMP/start" "$TMP/allowed")"
echo a2 >> a.txt; git commit -qam fix
eq "empty start fails closed" "push:blocked paths=gate-unavailable" "$(bash "$G" "$TMP/empty" "$TMP/allowed")"
eq "missing start fails closed" "push:blocked paths=gate-unavailable" "$(bash "$G" "$TMP/nope" "$TMP/allowed")"
eq "missing allowed fails closed" "push:blocked paths=gate-unavailable" "$(bash "$G" "$TMP/start" "$TMP/nope")"
eq "empty allowed fails closed" "push:blocked paths=gate-unavailable" "$(bash "$G" "$TMP/start" "$TMP/empty")"
eq "bad start sha fails closed" "push:blocked paths=gate-unavailable" "$(echo deadbeef > "$TMP/bad"; bash "$G" "$TMP/bad" "$TMP/allowed")"
eq "start not ancestor" "push:blocked paths=gate-unavailable" "$(git checkout -q -b tmp HEAD~1; echo n > n.txt; git add n.txt; git commit -qm n; git rev-parse HEAD > "$TMP/s3"; git checkout -q feat; bash "$G" "$TMP/s3" "$TMP/allowed")"
# AC3: the gate decides before any push, and a Codex edit outside the branch diff is blocked; the gate never pushes.
eq "in-scope fix passes" "push:ok" "$(bash "$G" "$TMP/start" "$TMP/allowed")"
echo b2 >> b.txt; git commit -qam outside
eq "Codex edit outside the branch diff is blocked" "push:blocked paths=b.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed")"
eq "gate never pushes" "$REMOTE0" "$(git -C "$TMP/remote.git" rev-parse feat)"
eq "gate script has no push or gh call" "0" "$(grep -cE 'git push|gh (pr|api|repo)' "$G")"
git reset -q --hard HEAD~1
# N1-668: a CI file already in the branch diff may be fixed; one outside it stays blocked and its patch is kept.
echo z >> .github/ci.yml; git commit -qam ci
eq "in-diff CI file fix passes with ci-exact" "push:ok" "$(bash "$G" "$TMP/start" "$TMP/allowed" "" ci-exact)"
# N1-668 SEC-1: callers without a re-review (n1-pr triage) omit ci-exact, so the same fix is blocked there.
CITIP=$(git rev-parse HEAD)
eq "in-diff CI file fix blocked without ci-exact" "push:blocked paths=.github/ci.yml reset=$CITIP patch=$TMP/ci.patch" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/ci.patch")"
git reset -q --hard "$CITIP"
git reset -q --hard HEAD~1
echo o > .github/other.yml; git add .github/other.yml; git commit -qm ci-out; CTIP=$(git rev-parse HEAD)
rm -f "$TMP/fix.patch"
eq "CI file outside the branch diff: reset with patch" "push:blocked paths=.github/other.yml reset=$CTIP patch=$TMP/fix.patch" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch")"
eq "CI block: patch saved with mode 600" "600" "$(stat -c %a "$TMP/fix.patch" 2>/dev/null || stat -f %Lp "$TMP/fix.patch")"
eq "CI block: HEAD back at START" "$(cat "$TMP/start")" "$(git rev-parse HEAD)"
git reset -q --hard "$CTIP"; git reset -q --hard HEAD~1; rm -f "$TMP/fix.patch"
# Secret paths stay blocked even when listed in allowed.txt; .env.example behaves like a CI path.
printf 'a.txt\n.env\nconf/credentials.json\nk.pem\n.env.example\n.env.example.bak\n' > "$TMP/allowed-sec"
mkdir -p conf; echo s > .env; echo s > conf/credentials.json; echo s > k.pem; git add -A; git commit -qm secrets
eq "secret paths blocked even if allowed" "push:blocked paths=.env conf/credentials.json k.pem" "$(bash "$G" "$TMP/start" "$TMP/allowed-sec")"
git reset -q --hard HEAD~1
echo e > .env.example; git add .env.example; git commit -qm envex
eq "in-diff .env.example passes" "push:ok" "$(bash "$G" "$TMP/start" "$TMP/allowed-sec" "" ci-exact)"
eq "out-of-diff .env.example blocked" "push:blocked paths=.env.example" "$(bash "$G" "$TMP/start" "$TMP/allowed")"
git reset -q --hard HEAD~1
echo e > .env.example.bak; git add .env.example.bak; git commit -qm envbak
eq ".env.example variant stays secret" "push:blocked paths=.env.example.bak" "$(bash "$G" "$TMP/start" "$TMP/allowed-sec")"
git reset -q --hard HEAD~1
mkdir -p credentials; echo e > credentials/.env.example; git add credentials; git commit -qm credex
printf 'a.txt\ncredentials/.env.example\n' > "$TMP/allowed-cx"
eq "credentials/.env.example is secret even if allowed" "push:blocked paths=credentials/.env.example" "$(bash "$G" "$TMP/start" "$TMP/allowed-cx")"
git reset -q --hard HEAD~1
# Mixed secret + CI blocked set: no patch (it would copy the secret), reset reported without patch=.
echo s > .env; echo o > .github/other.yml; git add -A; git commit -qm mixed; MTIP=$(git rev-parse HEAD); rm -f "$TMP/fix.patch"
eq "secret+CI block: reset, no patch token" "push:blocked paths=.env .github/other.yml reset=$MTIP" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch")"
eq "secret+CI block: patch not written" "none" "$([ -e "$TMP/fix.patch" ] && echo exists || echo none)"
git reset -q --hard "$MTIP"; git reset -q --hard HEAD~1
# N1-669: git C-quotes a name with ", \ or a control char ("q\"x.pem"), which defeats SECDENY; quoted names fail closed as secret.
echo s > 'q"x.pem'; git add -A; git commit -qm quoted; QTIP=$(git rev-parse HEAD); rm -f "$TMP/fix.patch"
# N1-671: a quoted name cannot be mapped to a file, so the guard keeps the tip instead of risking an ignored file at that path.
eq "quoted secret path: kept, no patch token" "push:blocked paths=\"q\\\"x.pem\" kept=$QTIP" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch")"
eq "quoted secret path: patch not written" "none" "$([ -e "$TMP/fix.patch" ] && echo exists || echo none)"
git reset -q --hard "$QTIP"; git reset -q --hard HEAD~1
# N1-670: a blocked name with a space cannot add a status token; paths= is percent-encoded (space %20, % %25, = %3D).
mkdir -p 'x patch=/tmp'; echo s > 'x patch=/tmp/p'; echo s > 'y reset=abc'; echo s > 'z kept=abc'; git add -A; git commit -qm spaced; SPTIP=$(git rev-parse HEAD); rm -f "$TMP/fix.patch"
SPP='paths=x%20patch%3D/tmp/p y%20reset%3Dabc z%20kept%3Dabc'
eq "spaced blocked names encoded" "push:blocked $SPP" "$(bash "$G" "$TMP/start" "$TMP/allowed")"
SPOUT=$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch")
eq "spaced blocked names: real tokens kept" "push:blocked $SPP reset=$SPTIP patch=$TMP/fix.patch" "$SPOUT"
eq "spaced blocked names: one patch= token" "1" "$(grep -o ' patch=' <<<"$SPOUT" | wc -l | tr -d ' ')"
eq "spaced blocked names: one reset= token" "1" "$(grep -o ' reset=' <<<"$SPOUT" | wc -l | tr -d ' ')"
eq "spaced blocked names: no kept= token" "0" "$(grep -o ' kept=' <<<"$SPOUT" | wc -l | tr -d ' ')"
git reset -q --hard "$SPTIP"; git reset -q --hard HEAD~1; rm -f "$TMP/fix.patch"
# N1-670: space-free names that start with a token ("kept=abc") sit after the join separator; "=" is encoded so they cannot forge a token.
echo s > a2.txt; echo s > 'kept=abc'; echo s > 'reset=abc'; git add -A; git commit -qm bare; BRTIP=$(git rev-parse HEAD); rm -f "$TMP/fix.patch"
BROUT=$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch")
eq "bare token-named blocked files encoded" "push:blocked paths=a2.txt kept%3Dabc reset%3Dabc reset=$BRTIP patch=$TMP/fix.patch" "$BROUT"
eq "bare token names: one reset= token" "1" "$(grep -o ' reset=' <<<"$BROUT" | wc -l | tr -d ' ')"
eq "bare token names: no kept= token" "0" "$(grep -o ' kept=' <<<"$BROUT" | wc -l | tr -d ' ')"
git reset -q --hard "$BRTIP"; git reset -q --hard HEAD~1; rm -f "$TMP/fix.patch"
echo s > 'a%20b.txt'; git add -A; git commit -qm pct
eq "percent in blocked name encoded first" "push:blocked paths=a%2520b.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed")"
git reset -q --hard HEAD~1
echo s > 'a b.txt'; echo s > c.txt; git add -A; git commit -qm two
eq "spaced and plain blocked names keep separator" "push:blocked paths=a%20b.txt c.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed")"
git reset -q --hard HEAD~1
git mv b.txt c.txt; git commit -qm rename; printf 'a.txt\nc.txt\n' > "$TMP/allowed-c"
eq "rename source not hidden" "push:blocked paths=b.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed-c")"
git reset -q --hard HEAD~2
echo q > tmpf.txt; git add tmpf.txt; git commit -qm addf; git rm -q tmpf.txt; git commit -qm rmf
eq "add-then-remove forbidden file" "push:blocked paths=tmpf.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed")"
git reset -q --hard HEAD~2
BASE=$(git rev-parse HEAD)
git checkout -q -b side; echo s > s.txt; git add s.txt; git commit -qm side
git checkout -q feat; echo a3 >> a.txt; git commit -qam mainline
git merge -q --no-ff --no-commit side; echo evil > b.txt; git add -A; git commit -qm merge
eq "merge commit out-of-scope path" "push:blocked paths=b.txt s.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed")"
git reset -q --hard "$BASE"; git branch -q -D side
# N1-161: sibling new files. allowed-d adds a branch path in subdir d/ (the file need not exist locally).
printf 'a.txt\n.github/ci.yml\nd/x.txt\n' > "$TMP/allowed-d"
mkdir -p e; echo n > e/new.txt; git add e/new.txt; git commit -qm e
eq "new file in a dir with no allowed path" "push:blocked paths=e/new.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
git reset -q --hard "$BASE"
echo n > .github/new.yml; git add .github/new.yml; git commit -qm ci2
eq "new CI file next to allowed CI file" "push:blocked paths=.github/new.yml" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
git reset -q --hard "$BASE"
echo n > r.txt; git add r.txt; git commit -qm root
eq "new root file" "push:blocked paths=r.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
git reset -q --hard "$BASE"
mkdir -p d; echo n > d/.hidden; git add d/.hidden; git commit -qm hidden
eq "new dot file in allowed dir" "push:blocked paths=d/.hidden" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
git reset -q --hard "$BASE"
mkdir -p d/sub; echo n > d/sub/f.txt; git add d/sub/f.txt; git commit -qm sub
eq "new file in a subdir of an allowed dir" "push:blocked paths=d/sub/f.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
git reset -q --hard "$BASE"
mkdir -p d; printf '#!/bin/sh\n' > d/run.sh; chmod +x d/run.sh; ln -s ../a.txt d/ln; git add d/run.sh d/ln; git commit -qm modes
eq "new exec file and symlink in allowed dir" "push:blocked paths=d/ln d/run.sh" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
git reset -q --hard "$BASE"
mkdir -p d; echo n > d/tmp.txt; git add d/tmp.txt; git commit -qm addt; git rm -q d/tmp.txt; git commit -qm rmt
eq "add-then-remove sibling stays blocked" "push:blocked paths=d/tmp.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
git reset -q --hard "$BASE"
mkdir -p d; echo n > d/conftest.py; git add d/conftest.py; git commit -qm conftest
eq "new file with an extension not listed in that dir" "push:blocked paths=d/conftest.py" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
git reset -q --hard "$BASE"
mkdir -p d; echo n > d/Makefile; git add d/Makefile; git commit -qm mk
eq "new extensionless file in allowed dir" "push:blocked paths=d/Makefile" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
git reset -q --hard "$BASE"
mkdir -p d; echo n > d/credentials.txt; git add d/credentials.txt; git commit -qm cred
eq "deny regex beats sibling rule" "push:blocked paths=d/credentials.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
rm -f "$TMP/fix.patch"
DTIP=$(git rev-parse HEAD)
eq "denylisted block with patch arg: reset, no patch" "push:blocked paths=d/credentials.txt reset=$DTIP" "$(bash "$G" "$TMP/start" "$TMP/allowed-d" "$TMP/fix.patch")"
eq "denylisted block: patch not written" "none" "$([ -e "$TMP/fix.patch" ] && echo exists || echo none)"
eq "denylisted block: HEAD back at START" "$(cat "$TMP/start")" "$(git rev-parse HEAD)"
git reset -q --hard "$BASE"
mkdir -p d; echo n > d/CLAUDE.md; git add d/CLAUDE.md; git commit -qm claudemd
printf 'd/x.md\n' > "$TMP/allowed-md"
eq "loader basename not admitted as sibling" "push:blocked paths=d/CLAUDE.md" "$(bash "$G" "$TMP/start" "$TMP/allowed-md")"
git reset -q --hard "$BASE"
printf 'd/package.json\nd/source.js\n' > "$TMP/allowed-cfg"
mkdir -p d; echo '{}' > d/npm-shrinkwrap.json; git add d/npm-shrinkwrap.json; git commit -qm shrink
eq "lockfile not admitted as sibling" "push:blocked paths=d/npm-shrinkwrap.json" "$(bash "$G" "$TMP/start" "$TMP/allowed-cfg")"
git reset -q --hard "$BASE"
mkdir -p d; echo n > d/eslint.config.js; git add d/eslint.config.js; git commit -qm eslint
eq "tool config not admitted as sibling" "push:blocked paths=d/eslint.config.js" "$(bash "$G" "$TMP/start" "$TMP/allowed-cfg")"
git reset -q --hard "$BASE"
mkdir -p d; echo n > d/AGENTS.override.md; git add d/AGENTS.override.md; git commit -qm agentsdot
eq "dotted loader basename not admitted as sibling" "push:blocked paths=d/AGENTS.override.md" "$(bash "$G" "$TMP/start" "$TMP/allowed-md")"
git reset -q --hard "$BASE"
git checkout -q -b side; mkdir -p d; echo 1 > d/m.txt; git add d/m.txt; git commit -qm s1; git checkout -q feat
mkdir -p d; echo 2 > d/m.txt; git add d/m.txt; git commit -qm s2; git merge -q side >/dev/null 2>&1
rm -f d/m.txt; ln -s ../a.txt d/m.txt; git add d/m.txt; git commit -qm mergesym
rm d/m.txt; echo n > d/m.txt; git add d/m.txt; git commit -qm mergereg
eq "symlink recorded only by a merge stays blocked" "push:blocked paths=d/m.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
git reset -q --hard "$BASE"; git branch -q -D side
mkdir -p d; ln -s ../a.txt d/sl.txt; git add d/sl.txt; git commit -qm sym1
rm d/sl.txt; echo n > d/sl.txt; git add d/sl.txt; git commit -qm sym2
eq "symlink in an intermediate commit stays blocked" "push:blocked paths=d/sl.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
git reset -q --hard "$BASE"
# N1-161: with PATCH_FILE, blocked fixes are saved and the branch reset to START
START=$(cat "$TMP/start")
echo b3 >> b.txt; git commit -qam outside2; TIP=$(git rev-parse HEAD)
eq "no patch arg: blocked line unchanged" "push:blocked paths=b.txt" "$(bash "$G" "$TMP/start" "$TMP/allowed")"
eq "no patch arg: HEAD untouched" "$TIP" "$(git rev-parse HEAD)"
eq "blocked fix saved and reset" "push:blocked paths=b.txt reset=$TIP patch=$TMP/fix.patch" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch")"
eq "blocked reset lands on START" "$START" "$(git rev-parse HEAD)"
eq "saved patch applies on START" "ok" "$([ -s "$TMP/fix.patch" ] && git apply --check "$TMP/fix.patch" && echo ok)"
eq "saved patch is mode 600" "600" "$(stat -c %a "$TMP/fix.patch" 2>/dev/null || stat -f %Lp "$TMP/fix.patch")"
git reset -q --hard "$TIP"; rm -f "$TMP/fix.patch"
echo dirty >> b.txt
eq "reset refused with overlapping local edit" "push:blocked paths=b.txt kept=$TIP" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch")"
eq "kept leaves HEAD at tip" "$TIP" "$(git rev-parse HEAD)"
git checkout -q -- b.txt; rm -f "$TMP/fix.patch"
git reset -q --hard "$BASE"
echo a4 >> a.txt; git commit -qam infix; TIP=$(git rev-parse HEAD)
eq "in-scope change with patch arg passes" "push:ok" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch")"
eq "push:ok keeps HEAD and writes no patch" "$TIP none" "$(git rev-parse HEAD) $([ -e "$TMP/fix.patch" ] && echo exists || echo none)"
mkdir -p d; echo n > d/new.txt; git add d/new.txt; git commit -qm sibling
eq "new regular file next to an allowed path passes" "push:ok" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
echo n > "d/with space.txt"; git add "d/with space.txt"; git commit -qm spaced
eq "new file with a space in its name passes" "push:ok" "$(bash "$G" "$TMP/start" "$TMP/allowed-d")"
# N1-605: trim (5th arg) keeps in-scope changes and removes only the blocked paths from the unpushed history.
git reset -q --hard "$BASE"; rm -f "$TMP/fix.patch"
echo a5 >> a.txt; echo b5 >> b.txt; git commit -qam mixed; MTIP=$(git rev-parse HEAD)
eq "trim: mixed commit status" "push:blocked paths=b.txt trimmed=$MTIP patch=$TMP/fix.patch" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch" "" trim)"
eq "trim: only the in-scope file differs from START" "a.txt" "$(git diff --name-only "$START" HEAD)"
eq "trim: in-scope fix kept" "a5" "$(tail -n 1 a.txt)"
eq "trim: range collapsed into one commit" "1" "$(git rev-list --count "$START"..HEAD)"
eq "trim: tip commit message reused" "mixed" "$(git log -1 --format=%s)"
eq "trim: patch holds only the blocked path" "diff --git a/b.txt b/b.txt" "$(grep '^diff --git' "$TMP/fix.patch")"
eq "trim: patch is mode 600" "600" "$(stat -c %a "$TMP/fix.patch" 2>/dev/null || stat -f %Lp "$TMP/fix.patch")"
eq "trim: clean tree after trim" "" "$(git status --porcelain --untracked-files=no)"
eq "trim: result passes the gate" "push:ok" "$(bash "$G" "$TMP/start" "$TMP/allowed")"
git reset -q --hard "$BASE"; rm -f "$TMP/fix.patch"
# Without trim (triage) the same mixed commit is still reset as a whole.
echo a5 >> a.txt; echo b5 >> b.txt; git commit -qam mixed; MTIP=$(git rev-parse HEAD)
eq "no trim: mixed commit reset as a whole" "push:blocked paths=b.txt reset=$MTIP patch=$TMP/fix.patch" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch")"
eq "no trim: HEAD back at START" "$START" "$(git rev-parse HEAD)"
git reset -q --hard "$BASE"; rm -f "$TMP/fix.patch"
# Deleted file, SIBDENY new file and add-then-delete path across two commits: all trimmed, gone from history.
mkdir -p d; echo n > d/conftest.py; echo q > tmpf.txt; echo a6 >> a.txt; git rm -q b.txt; git add -A; git commit -qm m1
git rm -q tmpf.txt; git commit -qm m2; MTIP=$(git rev-parse HEAD)
eq "trim: delete, loader file, add-then-delete" "push:blocked paths=b.txt d/conftest.py tmpf.txt trimmed=$MTIP patch=$TMP/fix.patch" "$(bash "$G" "$TMP/start" "$TMP/allowed-d" "$TMP/fix.patch" "" trim)"
eq "trim: history lists only the in-scope file" "a.txt" "$(git log --no-renames --name-only --format= "$START"..HEAD | sed '/^$/d' | sort -u)"
eq "trim: deleted file restored from START" "b" "$(git show HEAD:b.txt)"
git reset -q --hard "$BASE"; rm -f "$TMP/fix.patch"
# Secret path mixed with an in-scope file: whole reset, no patch.
echo s > .env; echo a7 >> a.txt; git add -A; git commit -qm sec; MTIP=$(git rev-parse HEAD)
eq "trim: secret path still resets the whole range" "push:blocked paths=.env reset=$MTIP" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch" "" trim)"
eq "trim: secret -> no patch written" "none" "$([ -e "$TMP/fix.patch" ] && echo exists || echo none)"
eq "trim: secret -> HEAD back at START" "$START" "$(git rev-parse HEAD)"
git reset -q --hard "$BASE"; rm -f "$TMP/fix.patch"
# Every path blocked: reset= and HEAD back at the range start.
git rev-parse HEAD > "$TMP/s4"; echo b6 >> b.txt; git commit -qam allbad; MTIP=$(git rev-parse HEAD)
eq "trim: all paths blocked -> reset" "push:blocked paths=b.txt reset=$MTIP patch=$TMP/fix.patch" "$(bash "$G" "$TMP/s4" "$TMP/allowed" "$TMP/fix.patch" "" trim)"
eq "trim: all blocked -> HEAD at range start" "$(cat "$TMP/s4")" "$(git rev-parse HEAD)"
git reset -q --hard "$BASE"; rm -f "$TMP/fix.patch"
# Untracked file recreated at a path the fix deleted: trim must not overwrite it (N1-605 CX-1/SEC-2).
git reset -q --hard "$BASE"; rm -f "$TMP/fix.patch"
echo a6 >> a.txt; git rm -q b.txt; git commit -qam delb; UTIP=$(git rev-parse HEAD)
echo mine > b.txt
eq "trim: untracked file at deleted path -> no trim, kept" "push:blocked paths=b.txt kept=$UTIP" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch" "" trim)"
eq "trim: untracked file content preserved" "mine" "$(cat b.txt)"
eq "trim: HEAD untouched with untracked clash" "$UTIP" "$(git rev-parse HEAD)"
rm -f b.txt "$TMP/fix.patch"; git reset -q --hard "$BASE"
# N1-671: an ignored file at a blocked path is overwritten by reset --keep, so the gate must keep the tip (trim, non-trim, secret, subdir cwd).
echo a6 >> a.txt; git rm -q b.txt; git commit -qam delb; UTIP=$(git rev-parse HEAD)
printf 'b.txt\n' >> "$(git rev-parse --git-dir)/info/exclude"; echo mine > b.txt
eq "ignored file at deleted path, trim -> kept" "push:blocked paths=b.txt kept=$UTIP" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch" "" trim)"
eq "ignored file at deleted path, no trim -> kept" "push:blocked paths=b.txt kept=$UTIP" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch")"
eq "ignored file at deleted path, subdir cwd -> kept" "push:blocked paths=b.txt kept=$UTIP" "$(mkdir -p sub; cd sub; bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch")"
eq "ignored file content preserved" "mine" "$(cat b.txt)"
eq "ignored file: HEAD untouched" "$UTIP" "$(git rev-parse HEAD)"
rm -rf b.txt sub "$TMP/fix.patch"; : > "$(git rev-parse --git-dir)/info/exclude"; git reset -q --hard "$BASE"
# Secret branch: tracked .env deleted by the tip, ignored local .env present.
echo s > .env; git add .env; git commit -qm addenv; git rev-parse HEAD > "$TMP/s5"
git rm -q .env; git commit -qm delenv; UTIP=$(git rev-parse HEAD)
printf '.env\n' >> "$(git rev-parse --git-dir)/info/exclude"; echo mine > .env
eq "secret: ignored .env at deleted path -> kept" "push:blocked paths=.env kept=$UTIP" "$(bash "$G" "$TMP/s5" "$TMP/allowed" "$TMP/fix.patch")"
eq "secret trim: ignored .env at deleted path -> kept" "push:blocked paths=.env kept=$UTIP" "$(bash "$G" "$TMP/s5" "$TMP/allowed" "$TMP/fix.patch" "" trim)"
eq "secret: ignored .env content preserved" "mine" "$(cat .env)"
eq "secret: HEAD untouched" "$UTIP" "$(git rev-parse HEAD)"
rm -f .env "$TMP/fix.patch"; : > "$(git rev-parse --git-dir)/info/exclude"; git reset -q --hard "$BASE"
# N1-671 CX-1/SEC-2/CR-2: quoted blocked name with an ignored file at that path -> kept, content preserved, stale patch removed (CR-3).
echo s > 'q"y.pem'; git add -A; git commit -qm qy; git rev-parse HEAD > "$TMP/s6"; git rm -q 'q"y.pem'; git commit -qm qydel; UTIP=$(git rev-parse HEAD)
printf 'q"y.pem\n' >> "$(git rev-parse --git-dir)/info/exclude"; echo mine > 'q"y.pem'; echo stale > "$TMP/fix.patch"
eq "quoted name with ignored file -> kept" "push:blocked paths=\"q\\\"y.pem\" kept=$UTIP" "$(bash "$G" "$TMP/s6" "$TMP/allowed" "$TMP/fix.patch")"
eq "quoted name: ignored content preserved" "mine" "$(cat 'q"y.pem')"
eq "kept guard removes stale patch" "none" "$([ -e "$TMP/fix.patch" ] && echo exists || echo none)"
rm -f 'q"y.pem'; : > "$(git rev-parse --git-dir)/info/exclude"; git reset -q --hard "$BASE"
# N1-671 CX-2/SEC-3: ignored file where a directory component of the blocked path lives.
mkdir private; echo s > private/config; git add -A; git commit -qm priv; git rev-parse HEAD > "$TMP/s7"; git rm -q -r private; git commit -qm privdel; UTIP=$(git rev-parse HEAD)
printf 'private\n' >> "$(git rev-parse --git-dir)/info/exclude"; echo mine > private
eq "ignored file at ancestor of blocked path -> kept" "push:blocked paths=private/config kept=$UTIP" "$(bash "$G" "$TMP/s7" "$TMP/allowed" "$TMP/fix.patch")"
eq "ancestor: ignored content preserved" "mine" "$(cat private)"
rm -f private; : > "$(git rev-parse --git-dir)/info/exclude"; git reset -q --hard "$BASE"
# N1-671 SEC-3: fix replaced file d with directory d/x; ignored file inside d must survive.
echo s > d; git add -A; git commit -qm dfile; git rev-parse HEAD > "$TMP/s8"; git rm -q d; mkdir d; echo n > d/x; git add -A; git commit -qm ddir; UTIP=$(git rev-parse HEAD)
printf 'd/ign.log\n' >> "$(git rev-parse --git-dir)/info/exclude"; echo mine > d/ign.log
eq "ignored file under blocked directory path -> kept" "push:blocked paths=d d/x kept=$UTIP" "$(bash "$G" "$TMP/s8" "$TMP/allowed" "$TMP/fix.patch")"
eq "under-dir: ignored content preserved" "mine" "$(cat d/ign.log)"
rm -rf d "$TMP/fix.patch"; : > "$(git rev-parse --git-dir)/info/exclude"; git reset -q --hard "$BASE"
# N1-718: the whole-range reset --keep also overwrites an ignored file at an ALLOWED changed path, so the guard probes every changed path.
git rm -q a.txt; echo b11 >> b.txt; git commit -qam dela; UTIP=$(git rev-parse HEAD)
printf 'a.txt\n' >> "$(git rev-parse --git-dir)/info/exclude"; echo mine > a.txt; echo stale > "$TMP/fix.patch"
eq "N1-718: ignored file at allowed deleted path, no trim -> kept" "push:blocked paths=b.txt kept=$UTIP" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch")"
eq "N1-718: ignored file at allowed deleted path, trim -> kept" "push:blocked paths=b.txt kept=$UTIP" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch" "" trim)"
eq "N1-718: allowed-path ignored content preserved" "mine" "$(cat a.txt)"
eq "N1-718: HEAD untouched" "$UTIP" "$(git rev-parse HEAD)"
eq "N1-718: kept guard removes stale patch" "none" "$([ -e "$TMP/fix.patch" ] && echo exists || echo none)"
rm -f a.txt "$TMP/fix.patch"; : > "$(git rev-parse --git-dir)/info/exclude"
# N1-718 AC3 control: the same range with no ignored file behaves as before.
eq "N1-718 control: no ignored file, no trim -> reset with patch" "push:blocked paths=b.txt reset=$UTIP patch=$TMP/fix.patch" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch")"
git reset -q --hard "$UTIP"; rm -f "$TMP/fix.patch"
eq "N1-718 control: no ignored file, trim -> trimmed" "push:blocked paths=b.txt trimmed=$UTIP patch=$TMP/fix.patch" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch" "" trim)"
git reset -q --hard "$BASE"; rm -f "$TMP/fix.patch"
# N1-718: ignored file where a directory component of an allowed changed path lives.
mkdir src; echo m > src/m.txt; git add -A; git commit -qm srcm; git rev-parse HEAD > "$TMP/s9"; printf 'src/m.txt\n' > "$TMP/allowed-src"
git rm -q src/m.txt; echo b12 >> b.txt; git commit -qam delsrc; UTIP=$(git rev-parse HEAD)
printf 'src\n' >> "$(git rev-parse --git-dir)/info/exclude"; echo mine > src
eq "N1-718: ignored file at ancestor of allowed path -> kept" "push:blocked paths=b.txt kept=$UTIP" "$(bash "$G" "$TMP/s9" "$TMP/allowed-src" "$TMP/fix.patch")"
eq "N1-718: ancestor of allowed path: ignored content preserved" "mine" "$(cat src)"
rm -f src "$TMP/fix.patch"; : > "$(git rev-parse --git-dir)/info/exclude"; git reset -q --hard "$BASE"
# Dirty tracked tree: no trim, fall back to the whole-range reset (the local edit is kept by reset --keep).
echo a8 >> a.txt; echo b8 >> b.txt; git commit -qam dirty; MTIP=$(git rev-parse HEAD); echo local >> .github/ci.yml
eq "trim: dirty tree falls back to whole reset" "push:blocked paths=b.txt reset=$MTIP patch=$TMP/fix.patch" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch" "" trim)"
git checkout -q -- .github/ci.yml; git reset -q --hard "$BASE"; rm -f "$TMP/fix.patch"
# Trim with ci-exact: the in-diff CI path is kept and only b.txt is trimmed; the recursive re-check must receive ci-exact too.
echo z >> .github/ci.yml; echo b9 >> b.txt; git commit -qam cimix; MTIP=$(git rev-parse HEAD)
eq "trim+ci-exact: CI path kept, other path trimmed" "push:blocked paths=b.txt trimmed=$MTIP patch=$TMP/fix.patch" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch" ci-exact trim)"
eq "trim+ci-exact: only the CI path differs from START" ".github/ci.yml" "$(git diff --name-only "$START" HEAD)"
git reset -q --hard "$MTIP"; rm -f "$TMP/fix.patch"
eq "trim without ci-exact: CI path blocked too, whole range empties" "push:blocked paths=.github/ci.yml b.txt reset=$MTIP patch=$TMP/fix.patch" "$(bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch" "" trim)"
git reset -q --hard "$BASE"; rm -f "$TMP/fix.patch"
# Fail-closed: when the re-check after trim is not push:ok/none, the old tip is restored and the whole range is reset with a full patch.
# The re-check is the script's own `bash` call; a PATH shim reports it as blocked (the outer call uses /bin/bash directly).
mkdir "$TMP/shim"; cat > "$TMP/shim/bash" <<'EOF'
#!/bin/sh
[ -z "$4" ] && { echo "push:blocked paths=shim"; exit 0; }
exec /bin/bash "$@"
EOF
chmod +x "$TMP/shim/bash"
echo a10 >> a.txt; echo b10 >> b.txt; git commit -qam recheck; MTIP=$(git rev-parse HEAD)
eq "trim: failed re-check -> whole-range reset" "push:blocked paths=b.txt reset=$MTIP patch=$TMP/fix.patch" "$(PATH="$TMP/shim:$PATH" /bin/bash "$G" "$TMP/start" "$TMP/allowed" "$TMP/fix.patch" "" trim)"
eq "trim: failed re-check -> HEAD back at START" "$START" "$(git rev-parse HEAD)"
eq "trim: failed re-check -> patch holds the whole range" "diff --git a/a.txt b/a.txt
diff --git a/b.txt b/b.txt" "$(grep '^diff --git' "$TMP/fix.patch")"
git reset -q --hard "$BASE"; rm -f "$TMP/fix.patch"
eq "remote still untouched after every case" "$REMOTE0" "$(git -C "$TMP/remote.git" rev-parse feat)"
exit $FAIL
