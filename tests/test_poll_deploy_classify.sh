#!/usr/bin/env bash
# N1-732: n1_classify_deploy_runs labels still-running deploy runs waiting, queued, stuck or progressing
# from gh run view --json status,jobs fixtures; worst verdict wins; capped once the extensions are spent.
set -uo pipefail
cd "$(dirname "$0")/.."
FAIL=0

expect() { # <label> <want> <got>
    if [ "$3" = "$2" ]; then echo "PASS: $1"; else echo "FAIL: $1 (want '$2', got '$3')"; FAIL=1; fi
}
has_line() { # <label> <exact-line> <text>
    if grep -qxF -- "$2" <<<"$3"; then echo "PASS: $1"; else echo "FAIL: $1 (no line '$2' in '$3')"; FAIL=1; fi
}
has_text() { # <label> <fixed-string> <file>
    if grep -qF -- "$2" "$3"; then echo "PASS: $1"; else echo "FAIL: $1 (no '$2' in $3)"; FAIL=1; fi
}
first() { printf '%s' "${1%%$'\n'*}"; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/view"
NOW=$(/bin/date -u -d 2026-12-10T10:00:00Z +%s)
iso() { /bin/date -u -d "@$(( NOW - $1 ))" +%Y-%m-%dT%H:%M:%SZ; } # <seconds-ago>
# Fake gh: "run view <id> --json ..." answers with $GH_VIEW/<id>.json; no fixture = gh failure.
cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
[ "$1 $2" = "run view" ] && [ -f "$GH_VIEW/$3.json" ] || { echo "HTTP 404: Not Found" >&2; exit 1; }
cat "$GH_VIEW/$3.json"
EOF
# Fake clock: date +%s prints the fixed $FAKE_NOW.
printf '#!/usr/bin/env bash\necho "$FAKE_NOW"\n' > "$T/bin/date"
chmod +x "$T/bin/gh" "$T/bin/date"

classify() { # <extensions-done|max> <run line>... -> helper stdout
    FAKE_NOW="$NOW" GH_VIEW="$T/view" PATH="$T/bin:$PATH" \
        bash -c 'source lib/poll.sh; n1_classify_deploy_runs "$@"' _ "$@"
}

R='https://github.com/o/r/actions/runs'
DONE_OK='{"name":"build","status":"completed","conclusion":"success","databaseId":10,"steps":[]}'
cat > "$T/view/1.json" <<EOF
{"status":"queued","jobs":[]}
EOF
cat > "$T/view/2.json" <<EOF
{"status":"in_progress","jobs":[$DONE_OK,{"name":"deploy","status":"waiting","conclusion":"","databaseId":11,"steps":[]}]}
EOF
cat > "$T/view/3.json" <<EOF
{"status":"in_progress","jobs":[$DONE_OK,{"name":"deploy","status":"in_progress","conclusion":"","databaseId":11,
 "steps":[{"name":"Checkout","status":"completed","conclusion":"success","startedAt":"$(iso 300)"},
          {"name":"Apply","status":"in_progress","conclusion":"","startedAt":"$(iso 120)"}]}]}
EOF
cat > "$T/view/4.json" <<EOF
{"status":"in_progress","jobs":[$DONE_OK,{"name":"deploy","status":"in_progress","conclusion":"","databaseId":11,
 "steps":[{"name":"Apply","status":"in_progress","conclusion":"","startedAt":"$(iso 660)"}]}]}
EOF
cat > "$T/view/5.json" <<EOF
{"status":"in_progress","jobs":[{"name":"smoke","status":"completed","conclusion":"failure","databaseId":12,
 "steps":[{"name":"Setup","status":"completed","conclusion":"success","startedAt":"$(iso 400)"},
          {"name":"Run smoke","status":"completed","conclusion":"failure","startedAt":"$(iso 300)"}]},
 {"name":"notify","status":"in_progress","conclusion":"","databaseId":13,"steps":[]}]}
EOF
printf 'not json' > "$T/view/6.json"
cat > "$T/view/21.json" <<EOF
{"status":"in_progress","jobs":[$DONE_OK,{"name":"deploy","status":"queued","conclusion":"","databaseId":11,"steps":[]}]}
EOF
cat > "$T/view/22.json" <<EOF
{"status":"in_progress","jobs":[{"name":"deploy","status":"in_progress","conclusion":"","databaseId":11,
 "steps":[{"name":"Apply","status":"in_progress","conclusion":"","startedAt":"$(iso 660 | sed 's/Z$/.123Z/')"}]}]}
EOF
cat > "$T/view/23.json" <<EOF
{"status":"in_progress","jobs":[{"name":"smoke\u001b[31m","status":"completed","conclusion":"failure","databaseId":"12;id",
 "steps":[{"name":"Run","status":"completed","conclusion":"failure","startedAt":"$(iso 300)"}]}]}
EOF

out=$(classify 0 "queued $R/1")
expect "queued run -> queued" "queued" "$(first "$out")"
has_line "queued row names the run" "queued	$R/1		" "$out"

out=$(classify 0 "in_progress $R/2")
expect "job waiting (environment approval) -> waiting" "waiting" "$(first "$out")"
has_line "waiting row names the run" "waiting	$R/2		" "$out"

out=$(classify 0 "in_progress $R/3")
expect "step running 2 minutes -> progressing" "progressing" "$(first "$out")"
has_line "progressing row names the run" "progressing	$R/3		" "$out"

out=$(classify 0 "in_progress $R/4")
expect "same step running 11 minutes -> stuck" "stuck" "$(first "$out")"
has_line "step stall names job/step and the last completed job" "stuck	$R/4	deploy/Apply	10" "$out"

out=$(classify 0 "in_progress $R/5")
expect "failed completed job in a running run -> stuck" "stuck" "$(first "$out")"
has_line "failed job names job/failed step and its own job id" "stuck	$R/5	smoke/Run smoke	12" "$out"

out=$(classify 0 "in_progress $R/3" "queued $R/1" "in_progress $R/4")
expect "mixed runs: worst verdict wins (queued over stuck and progressing)" "queued" "$(first "$out")"
expect "mixed runs: one row per running run" "3" "$(( $(wc -l <<<"$out") - 1 ))"
out=$(classify 0 "in_progress $R/2" "queued $R/1")
expect "mixed runs: waiting wins over queued" "waiting" "$(first "$out")"
out=$(classify 0 "in_progress $R/3" "in_progress $R/4")
expect "mixed runs: stuck wins over progressing" "stuck" "$(first "$out")"

out=$(classify 0 "in_progress $R/99")
expect "gh failure -> progressing, never a verdict" "progressing" "$(first "$out")"
has_line "gh failure row" "progressing	$R/99		" "$out"
out=$(classify 0 "in_progress $R/6")
expect "unparseable gh answer -> progressing" "progressing" "$(first "$out")"
out=$(classify 0 "in_progress not-a-url")
expect "line without a numeric run id -> progressing" "progressing" "$(first "$out")"

out=$(classify 0 "success $R/7" "skipped $R/8")
expect "completed lines are skipped: no rows" "progressing" "$out"

out=$(classify 1 "in_progress $R/3")
expect "1 extension done of 2 -> still progressing" "progressing" "$(first "$out")"
out=$(classify 2 "in_progress $R/3")
expect "2 extensions done -> capped" "capped" "$(first "$out")"
has_line "capped keeps the progressing row" "progressing	$R/3		" "$out"
out=$(classify max "in_progress $R/3")
expect "max -> capped (no extension)" "capped" "$(first "$out")"
out=$(classify max "queued $R/1")
expect "max does not hide a queued verdict" "queued" "$(first "$out")"

out=$(export N1_DEPLOY_STUCK_SECONDS=60; classify 0 "in_progress $R/3")
expect "env threshold 60s: 2-minute step -> stuck" "stuck" "$(first "$out")"
out=$(export N1_DEPLOY_EXTEND_MAX=3; classify 2 "in_progress $R/3")
expect "env cap 3: 2 extensions done -> progressing" "progressing" "$(first "$out")"
out=$(export N1_DEPLOY_STUCK_SECONDS=abc; classify 0 "in_progress $R/4")
expect "bad env threshold falls back to 600" "stuck" "$(first "$out")"

out=$(classify 0 "in_progress $R/21")
expect "run between jobs (no job in_progress, a later job queued) -> queued" "queued" "$(first "$out")"
out=$(classify 0 "in_progress $R/22")
expect "startedAt with fractional seconds is parsed -> stuck" "stuck" "$(first "$out")"
out=$(classify 0 "in_progress $R/23")
has_line "control chars in names become spaces; non-numeric job id is dropped" "stuck	$R/23	smoke [31m/Run	" "$out"

# Wiring: n1-release Step 8/9 (AC1, AC2, AC5, AC6)
R4=skills/n1-release/steps/04-report.md
has_text "release Step 8 classifies pending runs" "n1_classify_deploy_runs <extensions-done>" "$R4"
has_text "release Step 8 extends with grace 0 and 8 minutes" "<grace>\` = \`0\` and \`<remaining-minutes>\` = \`8\`" "$R4"
has_text "release Step 9 lists the waiting value" "\`waiting for approval — <run URL>\`" "$R4"
has_text "release Step 9 lists the queued value" "\`queued — <run URL>\`" "$R4"
has_text "release Step 9 lists the stalled value" "\`stalled at <job>/<step> — <run URL>\`" "$R4"
has_text "release fences the stuck log excerpt" "n1_fence_untrusted 'CI LOG'" "$R4"
has_text "finish fences the log excerpts" "n1_fence_untrusted 'CI LOG'" "$D3"
has_text "release Step 8b skips on the new outcomes" "a deploy failure, timeout, queued, waiting, stalled or unverified watch skips this step" "$R4"

# Wiring: n1-finish Step 3 and queue chain (AC1, AC5, AC6)
D3=skills/n1-finish/steps/03-deploy.md
has_text "finish has the still-running section" "## Still running at budget end (N1-732)" "$D3"
has_text "finish classifies pending runs" "n1_classify_deploy_runs <extensions-done>" "$D3"
has_text "finish extends with grace 0 and 8 minutes" "<grace>\` = \`0\` and \`<remaining-minutes>\` = \`8\`" "$D3"
has_text "finish non-success runs classify without extension" "with \`<extensions-done>\` = \`max\`" "$D3"
has_text "finish lists the stalled status" "\`stalled at <job>/<step> <run URL>\`" "$D3"
has_text "finish lists the waiting status" "\`waiting for approval <run URL>\`" "$D3"
has_text "queue chain names the new statuses" "\`waiting for approval\`, \`queued\`, \`stalled at <job>/<step>\`, \`timed out (still running)\`" skills/n1-finish/steps/07-queue-chain.md

exit $FAIL
