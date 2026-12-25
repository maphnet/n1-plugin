#!/usr/bin/env bash
# tests/test_breakcheck.sh
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0; FAIL=0
assert_eq() { if [ "$2" = "$3" ]; then echo "PASS: $1"; PASS=$((PASS+1)); else echo "FAIL: $1 (expected=[$2] actual=[$3])"; FAIL=$((FAIL+1)); fi; }
source "$REPO_ROOT/lib/breakcheck.sh"
command -v python3 >/dev/null || { echo "SKIP: python3 missing"; exit 0; }

make_repo() {  # $1 = dir
    git -C "$1" init -q; git -C "$1" config user.email t@t; git -C "$1" config user.name t
    mkdir -p "$1/tests"
    cat > "$1/app.py" <<'EOF'
def add(a, b):
    return a + b if a >= 0 else 0   # bug: negatives collapse to 0
EOF
    cat > "$1/run_tests.py" <<'EOF'
import importlib, sys, traceback
mod = importlib.import_module("tests.test_app")
names = [n for n in dir(mod) if n.startswith("test_")]
failed = []
for n in names:
    try:
        getattr(mod, n)()
    except Exception:
        failed.append(n)
print("collected %d items" % len(names))
for n in failed:
    print("FAILED tests/test_app.py::%s - assertion" % n)
print("%d failed, %d passed in 0.01s" % (len(failed), len(names) - len(failed)))
sys.exit(1 if failed else 0)
EOF
    : > "$1/tests/__init__.py"
    cat > "$1/tests/test_app.py" <<'EOF'
from app import add
def test_add_positive():
    assert add(1, 2) == 3
EOF
    git -C "$1" add -A; git -C "$1" commit -qm base
    git -C "$1" branch -q base
}

fix_repo() {  # $1 = dir, $2 = test body for regression
    cat > "$1/app.py" <<'EOF'
def add(a, b):
    return a + b
EOF
    cat >> "$1/tests/test_app.py" <<EOF
$2
EOF
    git -C "$1" add -A; git -C "$1" commit -qm fix
}

CMD='python3 run_tests.py'

# Case 1: real regression test → red-then-green
T1=$(mktemp -d); make_repo "$T1"
fix_repo "$T1" 'def test_add_negative():
    assert add(-1, 2) == 1'
OUT=$(n1_break_check base "$CMD" test_add_negative "$T1/bc.log" "$T1")
assert_eq "regression verdict" "red-then-green" "$(echo "$OUT" | jq -r .verdict)"
assert_eq "regression success" "true" "$(echo "$OUT" | jq -r .success)"
assert_eq "tree restored (HEAD content)" "    return a + b" "$(sed -n 2p "$T1/app.py")"
assert_eq "tree clean after check" "" "$(git -C "$T1" status --porcelain)"

# Case 2: hollow test independent of the fix → never-red
T2=$(mktemp -d); make_repo "$T2"
fix_repo "$T2" 'def test_add_hollow():
    assert add(1, 1) == 2'
OUT=$(n1_break_check base "$CMD" test_add_hollow "$T2/bc.log" "$T2")
assert_eq "hollow verdict" "never-red" "$(echo "$OUT" | jq -r .verdict)"

# Case 3: named test missing → never-red (revert run is green or shows other names only)
T3=$(mktemp -d); make_repo "$T3"
fix_repo "$T3" 'def test_add_negative():
    assert add(-1, 2) == 1'
OUT=$(n1_break_check base "$CMD" test_does_not_exist "$T3/bc.log" "$T3")
assert_eq "missing test verdict" "never-red" "$(echo "$OUT" | jq -r .verdict)"

# Case 3b: empty command or name → inconclusive
set +e; OUT=$(n1_break_check base "" test_x "$T3/bc.log" "$T3"); set -e
assert_eq "empty cmd verdict" "inconclusive" "$(echo "$OUT" | jq -r .verdict)"
set +e; OUT=$(n1_break_check base "$CMD" "" "$T3/bc.log" "$T3"); set -e
assert_eq "empty name verdict" "inconclusive" "$(echo "$OUT" | jq -r .verdict)"

# Case 4: syntax error on revert → inconclusive
T4=$(mktemp -d); make_repo "$T4"
cat > "$T4/app.py" <<'EOF'
def add(a, b):
    return a + b
def helper():
    return 1
EOF
cat >> "$T4/tests/test_app.py" <<'EOF'
from app import helper
def test_helper():
    assert helper() == 1
EOF
git -C "$T4" add -A; git -C "$T4" commit -qm fix
OUT=$(n1_break_check base "$CMD" test_helper "$T4/bc.log" "$T4")
assert_eq "import error verdict" "inconclusive" "$(echo "$OUT" | jq -r .verdict)"
assert_eq "import error kind" "inconclusive" "$(echo "$OUT" | jq -r .error.kind)"

# Case 5: dirty tree → exit 2, kind dirty-tree
T5=$(mktemp -d); make_repo "$T5"; echo x >> "$T5/app.py"
set +e; OUT=$(n1_break_check base "$CMD" test_add_positive "$T5/bc.log" "$T5"); RC=$?; set -e
assert_eq "dirty exit" "2" "$RC"
assert_eq "dirty kind" "dirty-tree" "$(echo "$OUT" | jq -r .error.kind)"

# Case 6: no non-test diff → exit 2, kind no-diff
T6=$(mktemp -d); make_repo "$T6"
cat >> "$T6/tests/test_app.py" <<'EOF'
def test_extra():
    assert True
EOF
git -C "$T6" add -A; git -C "$T6" commit -qm tests-only
set +e; OUT=$(n1_break_check base "$CMD" test_extra "$T6/bc.log" "$T6"); RC=$?; set -e
assert_eq "no-diff exit" "2" "$RC"
assert_eq "no-diff kind" "no-diff" "$(echo "$OUT" | jq -r .error.kind)"
assert_eq "no-diff verdict" "no-diff" "$(echo "$OUT" | jq -r .verdict)"

make_shell_repo() {  # $1 = dir — shell-harness style runner ("check <description> <expr>")
    git -C "$1" init -q; git -C "$1" config user.email t@t; git -C "$1" config user.name t
    mkdir -p "$1/tests"
    cat > "$1/app.sh" <<'EOF'
add() { if [ "$1" -ge 0 ]; then echo $(( $1 + $2 )); else echo 0; fi; }  # bug: negatives collapse to 0
EOF
    cat > "$1/run_tests.sh" <<'EOF'
#!/usr/bin/env bash
FAIL=0
check() { if eval "$2"; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi; }
source ./app.sh
source ./tests/test_wiring.sh
exit $FAIL
EOF
    cat > "$1/tests/test_wiring.sh" <<'EOF'
check "add positive" '[ "$(add 1 2)" = "3" ]'
EOF
    git -C "$1" add -A; git -C "$1" commit -qm base
    git -C "$1" branch -q base
}

fix_shell_repo() {  # $1 = dir, $2 = check line to append (description differs from the file-level name)
    cat > "$1/app.sh" <<'EOF'
add() { echo $(( $1 + $2 )); }
EOF
    printf '%s\n' "$2" >> "$1/tests/test_wiring.sh"
    git -C "$1" add -A; git -C "$1" commit -qm fix
}

SHELL_CMD='bash run_tests.sh'

# Case 7: file-level shell-harness runner, check description differs from the file name,
# genuinely red on base (bug clamps negatives) → red-then-green
T7=$(mktemp -d); make_shell_repo "$T7"
LINE7=$(cat <<'RAWEOF'
check "add handles negatives" '[ "$(add -1 2)" = "1" ]'
RAWEOF
)
fix_shell_repo "$T7" "$LINE7"
OUT=$(n1_break_check base "$SHELL_CMD" tests/test_wiring.sh "$T7/bc.log" "$T7")
assert_eq "shell-harness file-level verdict" "red-then-green" "$(echo "$OUT" | jq -r .verdict)"

# Case 8: same shape but hollow — would pass on base too → never-red
T8=$(mktemp -d); make_shell_repo "$T8"
LINE8=$(cat <<'RAWEOF'
check "add handles two ones" '[ "$(add 1 1)" = "2" ]'
RAWEOF
)
fix_shell_repo "$T8" "$LINE8"
OUT=$(n1_break_check base "$SHELL_CMD" tests/test_wiring.sh "$T8/bc.log" "$T8")
assert_eq "shell-harness hollow verdict" "never-red" "$(echo "$OUT" | jq -r .verdict)"

# Case 8b: hollow test named by its PASS description → still never-red (PASS on both runs)
OUT=$(n1_break_check base "$SHELL_CMD" "add handles two ones" "$T8/bc.log" "$T8")
assert_eq "shell-harness hollow by name verdict" "never-red" "$(echo "$OUT" | jq -r .verdict)"

# Case 8c (N1-860): function-named test selected via N1_TEST_ONLY=<name>; assertion descriptions differ
# from the function name. Real regression fails on the reverted run → red-then-green.
T8C=$(mktemp -d); make_shell_repo "$T8C"
fix_shell_repo "$T8C" 'test_add_neg() { check "negatives sum" '"'"'[ "$(add -1 2)" = "1" ]'"'"'; }; test_add_neg'
OUT=$(n1_break_check base "N1_TEST_ONLY=test_add_neg bash run_tests.sh" test_add_neg "$T8C/bc.log" "$T8C")
assert_eq "N1_TEST_ONLY function-named verdict" "red-then-green" "$(echo "$OUT" | jq -r .verdict)"

# Case 8d (N1-860): hollow function-named test → never-red
T8D=$(mktemp -d); make_shell_repo "$T8D"
fix_shell_repo "$T8D" 'test_add_two() { check "two ones" '"'"'[ "$(add 1 1)" = "2" ]'"'"'; }; test_add_two'
OUT=$(n1_break_check base "N1_TEST_ONLY=test_add_two bash run_tests.sh" test_add_two "$T8D/bc.log" "$T8D")
assert_eq "N1_TEST_ONLY hollow function-named verdict" "never-red" "$(echo "$OUT" | jq -r .verdict)"

# Case 9: FAIL text embeds a temp path and differs from the PASS name (N1-138) → red-then-green via PASS-set
T9=$(mktemp -d); make_shell_repo "$T9"
LINE9=$(cat <<'RAWEOF'
if [ "$(add -1 2)" = "1" ]; then echo "PASS: add handles negatives"; else echo "FAIL: check used START_FILE $(mktemp -u)/decoy-start"; FAIL=1; fi
RAWEOF
)
fix_shell_repo "$T9" "$LINE9"
OUT=$(n1_break_check base "$SHELL_CMD" "add handles negatives" "$T9/bc.log" "$T9")
assert_eq "FAIL text differs from PASS name verdict" "red-then-green" "$(echo "$OUT" | jq -r .verdict)"

# Case 10: reverted suite aborts after an unrelated FAIL, before the named test → inconclusive (not red)
T10=$(mktemp -d); make_shell_repo "$T10"
LINE10=$(cat <<'RAWEOF'
check "add handles negatives" '[ "$(add -1 2)" = "1" ]'
[ "$(add -1 0)" = "-1" ] || exit 3
check "add negative identity" '[ "$(add -1 0)" = "-1" ]'
RAWEOF
)
fix_shell_repo "$T10" "$LINE10"
OUT=$(n1_break_check base "$SHELL_CMD" "add negative identity" "$T10/bc.log" "$T10")
assert_eq "aborted reverted suite verdict" "inconclusive" "$(echo "$OUT" | jq -r .verdict)"

# Case 11: a leaked N1_RUN_ID must not reach the test command
T11=$(mktemp -d); make_repo "$T11"
fix_repo "$T11" 'def test_add_negative():
    assert add(-1, 2) == 1'
OUT=$(export N1_RUN_ID=leak; n1_break_check base '[ -z "${N1_RUN_ID:-}" ] && python3 run_tests.py' test_add_negative "$T11/bc.log" "$T11")
assert_eq "N1_RUN_ID unset for break-check runs" "red-then-green" "$(echo "$OUT" | jq -r .verdict)"

# Case 12: two unrelated FAIL diagnostics + abort hide that the named test never ran; counts match → inconclusive
T12B=$(mktemp -d); make_shell_repo "$T12B"
LINE12=$(cat <<'RAWEOF'
if [ "$(add -1 0)" = "-1" ]; then echo "PASS: setup"; else echo "FAIL: diag one"; echo "FAIL: diag two"; exit 3; fi
check "target" '[ "$(add -1 2)" = "1" ]'
RAWEOF
)
fix_shell_repo "$T12B" "$LINE12"
OUT=$(n1_break_check base "$SHELL_CMD" target "$T12B/bc.log" "$T12B")
assert_eq "count-matching abort without target evidence verdict" "inconclusive" "$(echo "$OUT" | jq -r .verdict)"

# Case 13 (N1-336): eq-style helper prints "FAIL: <name> -- <detail>"; two tests break on revert.
# Before the fix the suffixed FAIL names never matched PASS names → inconclusive.
T13=$(mktemp -d); make_shell_repo "$T13"
LINE13=$(cat <<'RAWEOF'
eq() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 -- expected '$3', got '$2'"; FAIL=1; fi; }
eq "add handles negatives" "$(add -1 2)" "1"
eq "add negative sum" "$(add -2 1)" "-1"
RAWEOF
)
fix_shell_repo "$T13" "$LINE13"
OUT=$(n1_break_check base "$SHELL_CMD" "add handles negatives" "$T13/bc.log" "$T13")
assert_eq "suffixed FAIL named-test verdict" "red-then-green" "$(echo "$OUT" | jq -r .verdict)"

# Case 14 (N1-336): unittest-style runner reports the new test as ERROR on reverted code → red-then-green.
T14=$(mktemp -d); make_repo "$T14"
cat > "$T14/run_unit.py" <<'EOF'
import importlib, sys
mod = importlib.import_module("tests.test_app")
names = sorted(n for n in dir(mod) if n.startswith("test_"))
errors = []
for n in names:
    try:
        getattr(mod, n)()
    except Exception:
        errors.append(n)
for n in errors:
    print("=" * 70)
    print("ERROR: %s (tests.test_app.AppTest)" % n)
print("Ran %d tests in 0.001s" % len(names))
print("FAILED (errors=%d)" % len(errors) if errors else "OK")
sys.exit(1 if errors else 0)
EOF
git -C "$T14" add -A; git -C "$T14" commit -qm runner; git -C "$T14" branch -qf base
fix_repo "$T14" 'def test_add_negative():
    if add(-1, 2) != 1:
        raise ValueError("negatives collapse")'
OUT=$(n1_break_check base 'python3 run_unit.py' test_add_negative "$T14/bc.log" "$T14")
assert_eq "unittest ERROR named-test verdict" "red-then-green" "$(echo "$OUT" | jq -r .verdict)"
OUT=$(n1_break_check base 'python3 run_unit.py' tests/test_app.py "$T14/bc.log" "$T14")
assert_eq "unittest ERROR file-level verdict" "red-then-green" "$(echo "$OUT" | jq -r .verdict)"

rm -rf "$T13" "$T14"

# Case 15 (N1-336): the branch deletes a non-test file the tests do not use. The revert re-creates it
# (staged); restore must remove it again so the tree is clean and the verdict is not inconclusive.
T15=$(mktemp -d); make_repo "$T15"
printf 'def unused():\n    return 1\n' > "$T15/legacy.py"
git -C "$T15" add -A; git -C "$T15" commit -qm legacy; git -C "$T15" branch -qf base
git -C "$T15" rm -q legacy.py
fix_repo "$T15" 'def test_add_negative():
    assert add(-1, 2) == 1'
OUT=$(n1_break_check base "$CMD" test_add_negative "$T15/bc.log" "$T15")
assert_eq "deleted-file branch verdict" "red-then-green" "$(echo "$OUT" | jq -r .verdict)"
assert_eq "deleted-file tree clean after check" "" "$(git -C "$T15" status --porcelain)"
[ -e "$T15/legacy.py" ] && r=present || r=absent
assert_eq "deleted file absent after restore" "absent" "$r"
grep -qF "=== post-restore run ===" "$T15/bc.log" && r=kept || r=lost
assert_eq "log file survives restore" "kept" "$r"
rm -rf "$T15"

rm -rf "$T9" "$T10" "$T11" "$T12B"

rm -rf "$T7" "$T8"

# Test path classifier
n1_break_check_is_test_path "tests/test_app.py" && echo "PASS: tests/ path" && PASS=$((PASS+1)) || { echo "FAIL: tests/ path"; FAIL=$((FAIL+1)); }
n1_break_check_is_test_path "src/calc.spec.ts" && echo "PASS: spec path" && PASS=$((PASS+1)) || { echo "FAIL: spec path"; FAIL=$((FAIL+1)); }
n1_break_check_is_test_path "src/calc.ts" && { echo "FAIL: src path"; FAIL=$((FAIL+1)); } || { echo "PASS: src path"; PASS=$((PASS+1)); }
n1_break_check_is_test_path "test_wiring.sh" && echo "PASS: bare .sh test path" && PASS=$((PASS+1)) || { echo "FAIL: bare .sh test path"; FAIL=$((FAIL+1)); }

# Parse-line: qa.md Regression/New test line contract
BT='`'
L63="Regression test: ${BT}host: constant in an empty env${BT} | ${BT}bash tests/test_host_lib.sh${BT} (no isolated single-test invocation exists)"
assert_eq "parse: N1-63 name" "host: constant in an empty env" "$(n1_break_check_parse_line "$L63" name)"
assert_eq "parse: N1-63 cmd drops trailing prose" "bash tests/test_host_lib.sh" "$(n1_break_check_parse_line "$L63" cmd 2>/dev/null)"
W=$(n1_break_check_parse_line "$L63" cmd 2>&1 >/dev/null || true)
assert_eq "parse: trailing prose warns once" "1" "$(grep -c 'ignoring text after the command' <<< "$W")"
L106="Regression test: N1-106: in-run counts total|auto|manual (hook event ignored) | ${BT}env -u N1_RUN_ID bash tests/test_telemetry_merge.sh${BT}"
assert_eq "parse: pipe in name" "N1-106: in-run counts total|auto|manual (hook event ignored)" "$(n1_break_check_parse_line "$L106" name)"
assert_eq "parse: pipe-name cmd" "env -u N1_RUN_ID bash tests/test_telemetry_merge.sh" "$(n1_break_check_parse_line "$L106" cmd)"
LPIPE="New test: test_x | ${BT}pytest -q tests/test_x.py | tail -5${BT}"
assert_eq "parse: pipe in cmd kept" "pytest -q tests/test_x.py | tail -5" "$(n1_break_check_parse_line "$LPIPE" cmd)"
assert_eq "parse: no warning without trailing text" "" "$(n1_break_check_parse_line "$LPIPE" cmd 2>&1 >/dev/null)"
LBARE="New test: tests/test_x.sh | bash tests/test_x.sh"
assert_eq "parse: legacy bare name" "tests/test_x.sh" "$(n1_break_check_parse_line "$LBARE" name)"
assert_eq "parse: legacy bare cmd" "bash tests/test_x.sh" "$(n1_break_check_parse_line "$LBARE" cmd)"
assert_eq "parse: empty line → empty cmd" "" "$(n1_break_check_parse_line "" cmd)"
LMULTI="New test: x | a | b"
assert_eq "parse: legacy multi-pipe → empty cmd" "" "$(n1_break_check_parse_line "$LMULTI" cmd 2>/dev/null)"
assert_eq "parse: legacy multi-pipe warns" "1" "$(n1_break_check_parse_line "$LMULTI" cmd 2>&1 >/dev/null | grep -c ambiguous)"
assert_eq "parse: legacy multi-pipe name kept" "x" "$(n1_break_check_parse_line "$LMULTI" name)"
# _n1_bc_has: empty name never matches; names match exactly (a parenthetical is part of the identity)
_n1_bc_has $'a\n\nb' "" && r=match || r=none
assert_eq "bc_has: empty name vs list with blank line" "none" "$r"
_n1_bc_has "" "" && r=match || r=none
assert_eq "bc_has: empty name vs empty list" "none" "$r"
_n1_bc_has $'test_a\nb' "test_a (extra)" && r=match || r=none
assert_eq "bc_has: parenthesized name does not match its stripped sibling" "none" "$r"
_n1_bc_has $'renders (mobile)\nb' "renders (mobile)" && r=match || r=none
assert_eq "bc_has: parenthesized name matches itself" "match" "$r"
_n1_bc_has $'test_a\nb' " (extra)" && r=match || r=none
assert_eq "bc_has: name stripping to empty does not match all" "none" "$r"

# Base resolver: branch-point must be an ancestor of HEAD, else merge-base with the default branch
T12=$(mktemp -d); make_repo "$T12"; B0=$(git -C "$T12" rev-parse HEAD)
git -C "$T12" checkout -q -b side; git -C "$T12" commit -q --allow-empty -m side; SIDE=$(git -C "$T12" rev-parse HEAD)
git -C "$T12" checkout -q -b feat base
git -C "$T12" commit -q --allow-empty -m f1; F1=$(git -C "$T12" rev-parse HEAD)
git -C "$T12" commit -q --allow-empty -m f2
BP=$(mktemp)
echo "$F1" > "$BP"
assert_eq "base: ancestor branch-point kept" "$F1" "$(n1_break_check_base "$BP" base "$T12")"
echo "$SIDE" > "$BP"
assert_eq "base: non-ancestor falls back to merge-base" "$B0" "$(n1_break_check_base "$BP" base "$T12")"
rm -f "$BP"
assert_eq "base: missing file falls back to merge-base" "$B0" "$(n1_break_check_base "$BP" base "$T12")"
# N1-291: a story child passes story/<ID> as <default>; the fallback resolves against origin/story/<ID>.
git -C "$T12" update-ref refs/remotes/origin/story/X "$F1"
assert_eq "base: story default falls back to the story tip" "$F1" "$(n1_break_check_base "$BP" story/X "$T12")"
assert_eq "base: default arg unchanged with a story ref present" "$B0" "$(n1_break_check_base "$BP" base "$T12")"
rm -rf "$T12"

rm -rf "$T1" "$T2" "$T3" "$T4" "$T5" "$T6"
echo; echo "Passed: $PASS  Failed: $FAIL"; [ "$FAIL" -eq 0 ]
