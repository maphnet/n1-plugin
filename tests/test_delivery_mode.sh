#!/usr/bin/env bash
# Tests for NP-219 delivery mode: lib/config.sh helpers, negative execution,
# and skill wiring.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAIL=0

assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "PASS: $label"; PASS=$((PASS+1))
    else
        echo "FAIL: $label (expected=[$expected] actual=[$actual])"; FAIL=$((FAIL+1))
    fi
}

export CLAUDE_PLUGIN_ROOT="$REPO_ROOT"
: "${N1_HOME:=}"; : "${ID:=}"; export N1_HOME ID
unset N1_QUEUE_RUN_ID N1_HEADLESS
source "${REPO_ROOT}/lib/config.sh"
source "${REPO_ROOT}/lib/frontmatter.sh"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
TEST_CONFIG="$TMP/config.json"
n1_config_file() { echo "$TEST_CONFIG"; }

action() { echo "$1" > "$TEST_CONFIG"; n1_delivery_action; }

SSH_CFG='{"delivery":{"mode":"ssh","command":"true"}}'

# --- n1_delivery_action -------------------------------------------------------
test_action() {
    assert_eq "action: empty config -> none" "none" "$(action '{}')"
    assert_eq "action: PR project (prMode ready) -> none" "none" "$(action '{"git":{"prMode":"ready"}}')"
    assert_eq "action: prMode skip without delivery -> none" "none" \
        "$(action '{"git":{"prMode":"skip"}}')"
    assert_eq "action: empty mode -> none" "none" "$(action '{"delivery":{"mode":"","command":"true"}}')"
    assert_eq "action: unknown mode -> none" "none" "$(action '{"delivery":{"mode":"rsync","command":"true"}}')"
    assert_eq "action: ssh interactive -> execute" "execute" "$(action "$SSH_CFG")"
    assert_eq "action: ssh queue child -> runbook" "runbook" "$(N1_QUEUE_RUN_ID=R1 action "$SSH_CFG")"
    assert_eq "action: ssh headless -> runbook" "runbook" "$(N1_HEADLESS=1 action "$SSH_CFG")"
    assert_eq "action: queue child without delivery -> none" "none" "$(N1_QUEUE_RUN_ID=R1 action '{}')"
}

# --- SEC-3: no jq -> runbook, never execute -----------------------------------
test_action_no_jq() {
    local nopath
    nopath=$(mktemp -d)
    for b in bash sh grep awk sed head tr; do
        local real; real=$(command -v "$b")
        [ -n "$real" ] && ln -s "$real" "$nopath/$b"
    done
    # Pretty-printed (one key per line), matching real config files — the non-jq
    # fallback's awk section scan only balances braces across separate lines.
    printf '{\n  "delivery": {\n    "mode": "ssh",\n    "command": "true"\n  }\n}\n' > "$TEST_CONFIG"
    assert_eq "action: ssh + no jq -> runbook (not execute)" "runbook" \
        "$(PATH="$nopath" n1_delivery_action)"
    # Compact JSON: the non-jq value parser cannot read it; must still fail closed.
    printf '{"delivery":{"mode":"ssh","command":"true"}}\n' > "$TEST_CONFIG"
    assert_eq "action: compact ssh + no jq -> runbook (not none)" "runbook" \
        "$(PATH="$nopath" n1_delivery_action)"
    printf '{"git":{"prMode":"ready"}}\n' > "$TEST_CONFIG"
    assert_eq "action: no delivery block + no jq -> none" "none" \
        "$(PATH="$nopath" n1_delivery_action)"
    rm -rf "$nopath"
}

# --- N1-684: delivery.autoApprove ------------------------------------------------
auto_approve() { echo "$1" > "$TEST_CONFIG"; n1_delivery_auto_approve; }

AA_CFG='{"autonomy":{"fullAuto":true},"delivery":{"mode":"ssh","command":"./deploy.sh","verifyCommand":"curl -fsS http://host/health","autoApprove":true}}'

test_auto_approve() {
    assert_eq "auto-approve: every condition holds -> true" "true" "$(auto_approve "$AA_CFG")"
    # autoApprove must be the JSON boolean true
    assert_eq "auto-approve: autoApprove false -> false" "false" \
        "$(auto_approve '{"autonomy":{"fullAuto":true},"delivery":{"mode":"ssh","command":"./deploy.sh","verifyCommand":"curl -fsS http://host/health","autoApprove":false}}')"
    assert_eq "auto-approve: autoApprove string \"true\" -> false" "false" \
        "$(auto_approve '{"autonomy":{"fullAuto":true},"delivery":{"mode":"ssh","command":"./deploy.sh","verifyCommand":"curl -fsS http://host/health","autoApprove":"true"}}')"
    assert_eq "auto-approve: autoApprove 1 -> false" "false" \
        "$(auto_approve '{"autonomy":{"fullAuto":true},"delivery":{"mode":"ssh","command":"./deploy.sh","verifyCommand":"curl -fsS http://host/health","autoApprove":1}}')"
    assert_eq "auto-approve: autoApprove absent -> false" "false" \
        "$(auto_approve '{"autonomy":{"fullAuto":true},"delivery":{"mode":"ssh","command":"./deploy.sh","verifyCommand":"curl -fsS http://host/health"}}')"
    # fullAuto must be true
    assert_eq "auto-approve: fullAuto false -> false" "false" \
        "$(auto_approve '{"autonomy":{"fullAuto":false},"delivery":{"mode":"ssh","command":"./deploy.sh","verifyCommand":"curl -fsS http://host/health","autoApprove":true}}')"
    assert_eq "auto-approve: fullAuto absent -> false" "false" \
        "$(auto_approve '{"delivery":{"mode":"ssh","command":"./deploy.sh","verifyCommand":"curl -fsS http://host/health","autoApprove":true}}')"
    # single command only, never delivery.steps
    assert_eq "auto-approve: steps instead of command -> false" "false" \
        "$(auto_approve '{"autonomy":{"fullAuto":true},"delivery":{"mode":"ssh","steps":["`./deploy.sh`"],"verifyCommand":"curl -fsS http://host/health","autoApprove":true}}')"
    # verifyCommand must be a non-empty string
    assert_eq "auto-approve: empty verifyCommand -> false" "false" \
        "$(auto_approve '{"autonomy":{"fullAuto":true},"delivery":{"mode":"ssh","command":"./deploy.sh","verifyCommand":"","autoApprove":true}}')"
    assert_eq "auto-approve: verifyCommand absent -> false" "false" \
        "$(auto_approve '{"autonomy":{"fullAuto":true},"delivery":{"mode":"ssh","command":"./deploy.sh","autoApprove":true}}')"
    assert_eq "auto-approve: verifyCommand number -> false" "false" \
        "$(auto_approve '{"autonomy":{"fullAuto":true},"delivery":{"mode":"ssh","command":"./deploy.sh","verifyCommand":1,"autoApprove":true}}')"
    assert_eq "auto-approve: verifyCommand boolean -> false" "false" \
        "$(auto_approve '{"autonomy":{"fullAuto":true},"delivery":{"mode":"ssh","command":"./deploy.sh","verifyCommand":true,"autoApprove":true}}')"
    # action must be execute
    assert_eq "auto-approve: mode not ssh -> false" "false" \
        "$(auto_approve '{"autonomy":{"fullAuto":true},"delivery":{"mode":"rsync","command":"./deploy.sh","verifyCommand":"curl -fsS http://host/health","autoApprove":true}}')"
    assert_eq "auto-approve: queue child -> false" "false" "$(N1_QUEUE_RUN_ID=R1 auto_approve "$AA_CFG")"
    assert_eq "auto-approve: headless -> false" "false" "$(N1_HEADLESS=1 auto_approve "$AA_CFG")"
    assert_eq "auto-approve: queue child action stays runbook" "runbook" "$(N1_QUEUE_RUN_ID=R1 action "$AA_CFG")"
    assert_eq "auto-approve: headless action stays runbook" "runbook" "$(N1_HEADLESS=1 action "$AA_CFG")"
    assert_eq "auto-approve: malformed config -> false" "false" "$(auto_approve '{"delivery":')"
}

test_auto_approve_no_jq() {
    local nopath
    nopath=$(mktemp -d)
    for b in bash sh grep awk sed head tr; do
        local real; real=$(command -v "$b")
        [ -n "$real" ] && ln -s "$real" "$nopath/$b"
    done
    printf '%s\n' "$AA_CFG" > "$TEST_CONFIG"
    assert_eq "auto-approve: no jq -> false" "false" "$(PATH="$nopath" n1_delivery_auto_approve)"
    rm -rf "$nopath"
}

# --- N1-826: delivery.queueAutoApprove --------------------------------------------
QA_CFG='{"autonomy":{"fullAuto":true},"finishWork":{"mergeOnFinish":true},"delivery":{"mode":"ssh","command":"./deploy.sh","verifyCommand":"curl -fsS http://host/health","autoApprove":true,"queueAutoApprove":true}}'
qa() { jq -c "$1" <<<"$QA_CFG" > "$TEST_CONFIG"; N1_QUEUE_RUN_ID=R1 n1_delivery_queue_auto; }

test_queue_auto() {
    assert_eq "queue-auto: every condition holds -> true" "true" "$(qa '.')"
    echo "$QA_CFG" > "$TEST_CONFIG"
    assert_eq "queue-auto: not a queue run -> false" "false" "$(n1_delivery_queue_auto)"
    assert_eq "queue-auto: headless without queue id -> false" "false" "$(N1_HEADLESS=1 n1_delivery_queue_auto)"
    assert_eq "queue-auto: headless without queue id keeps action runbook" "runbook" "$(N1_HEADLESS=1 n1_delivery_action)"
    assert_eq "queue-auto: queue child keeps action runbook" "runbook" "$(N1_QUEUE_RUN_ID=R1 n1_delivery_action)"
    assert_eq "queue-auto: auto-approve true on the queue path" "true" "$(N1_QUEUE_RUN_ID=R1 n1_delivery_auto_approve)"
    assert_eq "queue-auto: auto-approve false headless without queue id" "false" "$(N1_HEADLESS=1 n1_delivery_auto_approve)"
    assert_eq "queue-auto: no fullAuto -> false" "false" "$(qa '.autonomy.fullAuto=false')"
    assert_eq "queue-auto: no mergeOnFinish -> false" "false" "$(qa 'del(.finishWork)')"
    assert_eq "queue-auto: mergeOnFinish string -> false" "false" "$(qa '.finishWork.mergeOnFinish="true"')"
    assert_eq "queue-auto: multi-step -> false" "false" "$(qa 'del(.delivery.command) | .delivery.steps=["`./deploy.sh`"]')"
    assert_eq "queue-auto: no autoApprove -> false" "false" "$(qa 'del(.delivery.autoApprove)')"
    assert_eq "queue-auto: queueAutoApprove absent -> false" "false" "$(qa 'del(.delivery.queueAutoApprove)')"
    assert_eq "queue-auto: queueAutoApprove false -> false" "false" "$(qa '.delivery.queueAutoApprove=false')"
    assert_eq "queue-auto: queueAutoApprove string -> false" "false" "$(qa '.delivery.queueAutoApprove="true"')"
    assert_eq "queue-auto: queueAutoApprove 1 -> false" "false" "$(qa '.delivery.queueAutoApprove=1')"
    assert_eq "queue-auto: empty command -> false" "false" "$(qa '.delivery.command=""')"
    assert_eq "queue-auto: empty verify -> false" "false" "$(qa '.delivery.verifyCommand=""')"
    assert_eq "queue-auto: mode not ssh -> false" "false" "$(qa '.delivery.mode="rsync"')"
    echo '{"delivery":' > "$TEST_CONFIG"
    assert_eq "queue-auto: malformed config -> false" "false" "$(N1_QUEUE_RUN_ID=R1 n1_delivery_queue_auto)"
}

test_queue_auto_no_jq() {
    local nopath; nopath=$(mktemp -d)
    for b in bash sh grep awk sed head tr cat; do
        local real; real=$(command -v "$b")
        [ -n "$real" ] && ln -s "$real" "$nopath/$b"
    done
    printf '%s\n' "$QA_CFG" > "$TEST_CONFIG"
    assert_eq "queue-auto: no jq -> false" "false" "$(N1_QUEUE_RUN_ID=R1 PATH="$nopath" n1_delivery_queue_auto)"
    assert_eq "queue-decide: no jq -> runbook:not-opted-in" "runbook:not-opted-in" \
        "$(N1_QUEUE_RUN_ID=R1 PATH="$nopath" n1_delivery_queue_decide 5)"
    rm -rf "$nopath"
}

test_queue_decide() {
    local sd; sd=$(mktemp -d)
    printf '#!/bin/sh\n[ -n "${GH_FAIL:-}" ] && exit 1\ncat "$BODY_FILE"\n' > "$sd/gh"; chmod +x "$sd/gh"
    echo "$QA_CFG" > "$TEST_CONFIG"
    qd() { printf '%b\n' "$1" > "$TMP/body.md"; BODY_FILE="$TMP/body.md" PATH="$sd:$PATH" N1_QUEUE_RUN_ID=R1 n1_delivery_queue_decide "${2-5}"; }
    # AC1: no unticked row -> execute
    assert_eq "queue-decide: no Deployment Actions -> execute" "execute" "$(qd '## Summary\n- [ ] not a deploy row')"
    assert_eq "queue-decide: only ticked rows, later section ignored -> execute" "execute" \
        "$(qd '## Deployment Actions\n### After deploy\n- [x] Manual: done\n\n## Tests\n- [ ] unrelated')"
    # AC2 / AC5: Manual and prose rows block
    assert_eq "queue-decide: Manual: row -> manual-actions" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n### After deploy\n- [ ] Manual: restart the worker')"
    assert_eq "queue-decide: prose After deploy row -> manual-actions" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n### After deploy\n- [ ] Diff the live manifest against the repo copy')"
    assert_eq "queue-decide: prose Before deploy row -> manual-actions" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n### Before deploy\n- [ ] Back up the database')"
    assert_eq "queue-decide: shell row -> manual-actions" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n### After deploy\n- [ ] `systemctl restart app`')"
    assert_eq "queue-decide: Check: row -> manual-actions" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n### After deploy\n- [ ] Check: health returns 200')"
    assert_eq "queue-decide: Before release row -> manual-actions" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n### Before release\n- [ ] Manual: prod-only step')"
    # AC6: rows under an unrecognized heading or no heading block
    assert_eq "queue-decide: After merge heading -> manual-actions" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n### After merge\n- [ ] Restart the bot')"
    assert_eq "queue-decide: row with no ### heading -> manual-actions" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n- [ ] Restart the bot')"
    assert_eq "queue-decide: nested row -> manual-actions" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n### After deploy\n- [x] parent\n  - [ ] nested step')"
    assert_eq "queue-decide: lowercase heading still gated" "runbook:manual-actions" \
        "$(qd '## deployment actions\n- [ ] Restart the bot')"
    # SEC-1/CX-1: heading, fence and row variants fail closed
    assert_eq "queue-decide: heading closing hashes" "runbook:manual-actions" \
        "$(qd '## Deployment Actions ##\n- [ ] Back up')"
    assert_eq "queue-decide: heading trailing colon" "runbook:manual-actions" \
        "$(qd '## Deployment Actions:\n- [ ] Back up')"
    assert_eq "queue-decide: heading extra spaces" "runbook:manual-actions" \
        "$(qd '##  Deployment Actions\n- [ ] Back up')"
    assert_eq "queue-decide: heading indented" "runbook:manual-actions" \
        "$(qd '   ## Deployment Actions\n- [ ] Back up')"
    assert_eq "queue-decide: heading level 1" "runbook:manual-actions" \
        "$(qd '# Deployment Actions\n- [ ] Back up')"
    assert_eq "queue-decide: heading level 3" "runbook:manual-actions" \
        "$(qd '### Deployment Actions\n- [ ] Back up')"
    assert_eq "queue-decide: heading mixed case" "runbook:manual-actions" \
        "$(qd '## DEPLOYMENT actions\n- [ ] Back up')"
    assert_eq "queue-decide: setext heading =" "runbook:manual-actions" \
        "$(qd 'Deployment Actions\n==================\n- [ ] Back up')"
    assert_eq "queue-decide: setext heading -" "runbook:manual-actions" \
        "$(qd 'Deployment Actions\n------------------\n- [ ] Back up')"
    assert_eq "queue-decide: CRLF line endings" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\r\n- [ ] Back up\r')"
    assert_eq "queue-decide: fenced ## line inside section" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n```\n## not a heading\n```\n- [ ] Back up')"
    assert_eq "queue-decide: star bullet" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n* [ ] Back up')"
    assert_eq "queue-decide: plus bullet" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n+ [ ] Back up')"
    assert_eq "queue-decide: ordered row" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n1. [ ] Back up')"
    assert_eq "queue-decide: ordered paren row" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n1) [ ] Back up')"
    assert_eq "queue-decide: blockquote row" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n> - [ ] Back up')"
    assert_eq "queue-decide: indented row" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n    - [ ] Back up')"
    assert_eq "queue-decide: tab inside box" "runbook:manual-actions" \
        "$(qd '## Deployment Actions\n- [\t] Back up')"
    assert_eq "queue-decide: mention without a section" "runbook:unparsed" \
        "$(qd 'The Deployment Actions are below\n\n- [ ] Back up')"
    assert_eq "queue-decide: ticked rows in a variant heading" "execute" \
        "$(qd '## Deployment Actions ##\n- [x] Done')"
    # unknown PR or body
    assert_eq "queue-decide: empty PR -> no-pr" "runbook:no-pr" "$(qd 'x' '')"
    assert_eq "queue-decide: non-numeric PR -> no-pr" "runbook:no-pr" "$(qd 'x' 'abc')"
    assert_eq "queue-decide: gh failure -> fetch-failed" "runbook:fetch-failed" "$(GH_FAIL=1 qd 'x')"
    # AC3 / non-queue headless
    assert_eq "queue-decide: headless without queue id -> not-opted-in" "runbook:not-opted-in" \
        "$(BODY_FILE="$TMP/body.md" PATH="$sd:$PATH" N1_HEADLESS=1 n1_delivery_queue_decide 5)"
    jq -c 'del(.delivery.queueAutoApprove)' <<<"$QA_CFG" > "$TEST_CONFIG"
    assert_eq "queue-decide: queueAutoApprove absent -> not-opted-in" "runbook:not-opted-in" \
        "$(BODY_FILE="$TMP/body.md" PATH="$sd:$PATH" N1_QUEUE_RUN_ID=R1 n1_delivery_queue_decide 5)"
    rm -rf "$sd"
}

test_delivery_lock() {
    local h="$TMP/lockhome"; mkdir -p "$h"
    assert_eq "lock: free lock is acquired" "lock:acquired" "$(N1_HOME="$h" n1_delivery_lock_acquire)"
    assert_eq "lock: held fresh lock times out" "lock:timeout" "$(N1_HOME="$h" N1_DELIVERY_LOCK_WAIT=0 n1_delivery_lock_acquire || true)"
    echo 1 > "$h/deploy.lock/ts"
    assert_eq "lock: stale lock is reclaimed" "lock:acquired" "$(N1_HOME="$h" N1_DELIVERY_LOCK_WAIT=0 n1_delivery_lock_acquire)"
    N1_HOME="$h" n1_delivery_lock_release
    assert_eq "lock: release removes the lock" "no" "$([ -d "$h/deploy.lock" ] && echo yes || echo no)"
}

test_queue_delivery_event() {
    local q="$TMP/queues/list-x"; mkdir -p "$q"
    ( N1_QUEUE_DIR="$q" N1_QUEUE_RUN_ID=R1 n1_delivery_queue_event N1-9 deploy-failed )
    assert_eq "event: deploy_failed appended" "deploy_failed|N1-9|pending|deploy-failed|R1" \
        "$(jq -r '[.event,.ticket,.outcome,.reason,.run_id]|join("|")' "$q/events.jsonl" 2>/dev/null)"
    ( N1_QUEUE_DIR="$q" N1_QUEUE_RUN_ID=R1 n1_delivery_queue_event N1-9 'bash -c ./deploy.sh' )
    assert_eq "event: command text never reaches the reason" "unknown" "$(tail -1 "$q/events.jsonl" | jq -r .reason)"
    ( n1_delivery_queue_event N1-9 deploy-failed )
    assert_eq "event: no queue env -> nothing written" "2" "$(wc -l < "$q/events.jsonl" | tr -d ' ')"
}

# --- N1-531: delivery.skipPaths --------------------------------------------------
skip() { echo "$1" > "$TEST_CONFIG"; printf '%s' "$2" | n1_delivery_skip; }

test_skip() {
    local c='{"delivery":{"mode":"ssh","command":"true","skipPaths":["docs/","*.md"]}}'
    assert_eq "skip: every path matches -> skip" "skip" "$(skip "$c" $'docs/a.txt\nREADME.md\ndocs/sub/b.png')"
    assert_eq "skip: one non-matching path -> deliver" "deliver" "$(skip "$c" $'docs/a.txt\nsrc/app.sh')"
    assert_eq "skip: trailing / is a directory prefix only" "deliver" "$(skip "$c" 'docsx/a.txt')"
    assert_eq "skip: * crosses / (bash case semantics)" "skip" "$(skip "$c" 'src/templates/x.md')"
    assert_eq "skip: blank lines ignored" "skip" "$(skip "$c" $'\ndocs/a.txt\n\n')"
    assert_eq "skip: empty stdin -> deliver" "deliver" "$(skip "$c" '')"
    assert_eq "skip: no skipPaths key -> deliver" "deliver" "$(skip "$SSH_CFG" 'docs/a.txt')"
    assert_eq "skip: empty list -> deliver" "deliver" \
        "$(skip '{"delivery":{"mode":"ssh","skipPaths":[]}}' 'docs/a.txt')"
    assert_eq "skip: list of empty strings -> deliver" "deliver" \
        "$(skip '{"delivery":{"mode":"ssh","skipPaths":[""]}}' 'docs/a.txt')"
    assert_eq "skip: not an array -> deliver" "deliver" \
        "$(skip '{"delivery":{"mode":"ssh","skipPaths":"docs/"}}' 'docs/a.txt')"
    assert_eq "skip: malformed config -> deliver" "deliver" "$(skip '{not json' 'docs/a.txt')"
    assert_eq "skip: non-object delivery -> deliver" "deliver" "$(skip '{"delivery":"x"}' 'docs/a.txt')"
    assert_eq "skip: leading ./ in a glob is stripped" "skip" \
        "$(skip '{"delivery":{"mode":"ssh","skipPaths":["./docs/"]}}' 'docs/a.txt')"
    # N1-534: glob-only entries are dropped with a stderr warning
    local g
    for g in '*' '**' '**/*' '*/' '/' '?' './**'; do
        assert_eq "skip: glob-only '$g' rejected -> deliver" "deliver" \
            "$(skip "{\"delivery\":{\"mode\":\"ssh\",\"skipPaths\":[\"$g\"]}}" 'docs/a.txt' 2>/dev/null)"
    done
    assert_eq "skip: glob-only entry ignored, valid entry still applies" "skip" \
        "$(skip '{"delivery":{"mode":"ssh","skipPaths":["**","docs/"]}}' 'docs/a.txt' 2>/dev/null)"
    assert_eq "skip: glob-only entry ignored, non-matching path -> deliver" "deliver" \
        "$(skip '{"delivery":{"mode":"ssh","skipPaths":["**","docs/"]}}' 'src/app.sh' 2>/dev/null)"
    assert_eq "skip: docs/** is not glob-only" "skip" \
        "$(skip '{"delivery":{"mode":"ssh","skipPaths":["docs/**"]}}' 'docs/a.txt')"
    local err
    err=$(skip '{"delivery":{"mode":"ssh","skipPaths":["**","docs/"]}}' 'docs/a.txt' 2>&1 >/dev/null)
    assert_eq "skip: glob-only warning on stderr" "yes" \
        "$(case "$err" in *"ignoring glob-only skipPaths entry '**'"*) echo yes ;; *) echo "no: $err" ;; esac)"
    assert_eq "skip: valid entries print no warning" "" \
        "$(skip "$c" 'docs/a.txt' 2>&1 >/dev/null)"
}

test_skip_no_jq() {
    local nopath b real
    nopath=$(mktemp -d)
    for b in bash cat; do real=$(command -v "$b"); ln -s "$real" "$nopath/$b"; done
    echo '{"delivery":{"mode":"ssh","skipPaths":["docs/"]}}' > "$TEST_CONFIG"
    assert_eq "skip: no jq -> deliver" "deliver" "$(printf 'docs/a.txt' | PATH="$nopath" n1_delivery_skip)"
    rm -rf "$nopath"
}

# --- n1_delivery_runbook: writes, never executes ------------------------------
test_runbook_never_executes() {
    export N1_HOME="$TMP/home"
    local id=T-9 ov="$TMP/home/memory/T-9/overview.md" out
    mkdir -p "$TMP/home/memory/$id"
    printf -- '---\nstep: pr\n---\n# T\n' > "$ov"
    printf '{"delivery":{"mode":"ssh","command":"touch %s/DEPLOYED","verifyCommand":"touch %s/VERIFIED"}}\n' "$TMP" "$TMP" > "$TEST_CONFIG"

    out=$(N1_QUEUE_RUN_ID=R1 n1_delivery_runbook "$id" abc123)
    assert_eq "runbook: path printed" "$TMP/home/memory/$id/runbook.md" "$out"
    assert_eq "runbook: deploy command NOT executed" "no" "$([ -e "$TMP/DEPLOYED" ] && echo yes || echo no)"
    assert_eq "runbook: verify command NOT executed" "no" "$([ -e "$TMP/VERIFIED" ] && echo yes || echo no)"
    assert_eq "runbook: contains deploy command" "yes" "$(grep -qF "touch $TMP/DEPLOYED" "$out" && echo yes || echo no)"
    assert_eq "runbook: contains verify command" "yes" "$(grep -qF "touch $TMP/VERIFIED" "$out" && echo yes || echo no)"
    assert_eq "runbook: resume hint" "yes" "$(grep -qF 'n1-finish T-9' "$out" && echo yes || echo no)"
    assert_eq "runbook: merged note" "yes" "$(grep -qF 'abc123' "$out" && echo yes || echo no)"
    assert_eq "runbook: deploy_pending set" "true" "$(n1_read_frontmatter "$ov" deploy_pending)"
    assert_eq "runbook: merge sha recorded" "abc123" "$(n1_read_frontmatter "$ov" deploy_merge_sha)"
    assert_eq "runbook: other frontmatter kept" "pr" "$(n1_read_frontmatter "$ov" step)"

    # No merge yet, no overview yet, no verify command.
    printf '{"delivery":{"mode":"ssh","command":"touch %s/DEPLOYED2"}}\n' "$TMP" > "$TEST_CONFIG"
    out=$(n1_delivery_runbook T-10)
    local ov2="$TMP/home/memory/T-10/overview.md"
    assert_eq "runbook-unmerged: deploy command NOT executed" "no" "$([ -e "$TMP/DEPLOYED2" ] && echo yes || echo no)"
    assert_eq "runbook-unmerged: overview created + flag set" "true" "$(n1_read_frontmatter "$ov2" deploy_pending)"
    assert_eq "runbook-unmerged: no merge sha" "" "$(n1_read_frontmatter "$ov2" deploy_merge_sha)"
    assert_eq "runbook-unmerged: not-merged note" "yes" "$(grep -qF 'Not merged yet' "$out" && echo yes || echo no)"

    # N1-462: a queue final PR key is not a valid n1-finish argument.
    out=$(n1_delivery_runbook queue-r1 abc123)
    assert_eq "runbook-queue: no queue- resume arg" "no" "$(grep -qF 'n1-finish queue-' "$out" && echo yes || echo no)"
    assert_eq "runbook-queue: final PR resume arg" "yes" "$(grep -qF 'n1-finish <final PR number>' "$out" && echo yes || echo no)"
    assert_eq "runbook-unmerged: no verify section" "0" "$(grep -c 'Verify command' "$out" || true)"
}

# --- N1-528: covered deploy_pending tickets ---------------------------------------
test_covered() {
    local repo="$TMP/cov-repo" home="$TMP/cov-home" r0 a b c14 c15 x side out exp before after nf_before nf_after
    export GIT_CEILING_DIRECTORIES="$TMP"
    g() { git -C "$repo" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
    git init -q -b main "$repo"
    g commit -q --allow-empty -m 'R0 root'; r0=$(g rev-parse HEAD)
    g commit -q --allow-empty -m 'A [T-1] [T-8] [T-9] [T-16] [T-7-old] bad.id T-130 [T-6]'; a=$(g rev-parse HEAD)
    g commit -q --allow-empty -m 'B (OWN) T-2 [T-4]'; b=$(g rev-parse HEAD)
    g commit -q --allow-empty -m 'T-14 id at the start of the message'; c14=$(g rev-parse HEAD)
    g commit -q --allow-empty -m 'subject' -m 'T-15 id on a later line'; c15=$(g rev-parse HEAD)
    g commit -q --allow-empty -m 'X [T-10]'; x=$(g rev-parse HEAD)
    g checkout -q -b side "$a"
    g commit -q --allow-empty -m 'S [T-3]'; side=$(g rev-parse HEAD)
    g checkout -q main
    mk() {
        mkdir -p "$home/memory/$1"
        printf -- '---\nstep: done\ndeploy_pending: %s\ndeploy_merge_sha: %s\n---\n# %s\n' "$2" "$3" "$1" > "$home/memory/$1/overview.md"
    }
    mk OWN true "$b"                 # the owner ticket: excluded
    mk T-1 true "$a"                 # ancestor -> ok
    mk T-2 true "${b:0:7}"           # short SHA, ancestor -> ok
    mk T-3 true "$side"              # not an ancestor (side branch / force-push) -> skipped
    mk T-4 true deadbeefdeadbeef     # unknown SHA (another repo in a shared N1_HOME) -> skipped
    mk T-5 true 'abc;rm'             # malformed SHA -> skipped
    mk T-6 false "$a"                # not pending -> skipped
    mk T-7-old true "$a"             # archived dir -> skipped
    mk bad.id true "$a"              # ID outside [A-Za-z0-9_-] -> skipped
    mk T-8 true "$a"                 # unticked Deployment Actions -> actions
    printf '# R\n\n## Deployment Actions\n\n### After deploy\n\n- [ ] #1 restart worker\n' > "$home/memory/T-8/runbook.md"
    mk T-9 true "$a"                 # all actions ticked -> ok
    printf '# R\n\n## Deployment Actions\n\n### After deploy\n\n- [x] #1 restart worker\n\n## Notes\n\n- [ ] unrelated todo\n' > "$home/memory/T-9/runbook.md"
    mk T-16 true "$a"                # N1-695: helper-written ssh runbook, After row after the delivery text -> actions
    printf '5\tafter\tafter\tManual: restart worker\n' > "$TMP/rows-T-16.tsv"
    echo "$SSH_CFG" > "$TEST_CONFIG"
    N1_HOME="$home" n1_delivery_runbook T-16 "$a" 0 "$TMP/rows-T-16.tsv" >/dev/null
    mk T-10 true "$x"                # equal to X -> ok
    mk T-14 true "$c14"              # id at the very start of the message -> ok
    mk T-15 true "$c15"              # id on a later line of the body -> ok
    mk T-12 true "$a"                # commit does not name T-12 -> skipped (identity binding)
    mk T-13 true "$a"                # only T-130 is named -> skipped (boundary)
    mkdir -p "$home/memory/T-11"     # no overview.md -> skipped

    before=$(cat "$home"/memory/*/overview.md "$home"/memory/*/runbook.md | cksum)
    nf_before=$(find "$home" | wc -l)
    out=$(cd "$repo" && N1_HOME="$home" n1_delivery_covered "$x" OWN "$r0" | LC_ALL=C sort)
    exp=$(printf '%s\n' "T-1 $a ok" "T-10 $x ok" "T-14 $c14 ok" "T-15 $c15 ok" "T-16 $a actions" "T-2 ${b:0:7} ok" "T-8 $a actions" "T-9 $a ok" | LC_ALL=C sort)
    assert_eq "covered: exact candidate set" "$exp" "$out"
    after=$(cat "$home"/memory/*/overview.md "$home"/memory/*/runbook.md | cksum)
    nf_after=$(find "$home" | wc -l)
    assert_eq "covered: pure (memory content unchanged)" "$before" "$after"
    assert_eq "covered: pure (no files created)" "$nf_before" "$nf_after"

    assert_eq "covered: own ID is listed when not excluded" "yes" \
        "$(grep -q '^OWN ' <<<"$(cd "$repo" && N1_HOME="$home" n1_delivery_covered "$x" "" "$r0")" && echo yes || echo no)"
    assert_eq "covered: malformed X -> nothing" "" "$(cd "$repo" && N1_HOME="$home" n1_delivery_covered "$x;rm" OWN "$r0")"
    assert_eq "covered: unknown X -> nothing" "" \
        "$(cd "$repo" && N1_HOME="$home" n1_delivery_covered 0123456789abcdef0123 OWN "$r0")"
    assert_eq "covered: empty X -> nothing" "" "$(cd "$repo" && N1_HOME="$home" n1_delivery_covered '' OWN "$r0")"
    assert_eq "covered: outside a git repo -> nothing" "" "$(cd "$home" && N1_HOME="$home" n1_delivery_covered "$x" OWN "$r0")"
    assert_eq "covered: empty N1_HOME -> nothing" "" "$(cd "$repo" && N1_HOME='' n1_delivery_covered "$x" OWN "$r0")"
    assert_eq "covered: earlier X covers fewer tickets" "T-1 $a ok" \
        "$(cd "$repo" && N1_HOME="$home" n1_delivery_covered "$a" OWN "$r0" | grep -v -e '^T-8 ' -e '^T-9 ' -e '^T-16 ')"
    # N1-857: the shipped range is base..X; older pending ancestors are not covered.
    assert_eq "covered: base X~1 lists only the delivered commit (H1-172/H1-173 shape)" "T-10 $x ok" \
        "$(cd "$repo" && N1_HOME="$home" n1_delivery_covered "$x" OWN "$c15")"
    assert_eq "covered: empty base -> nothing" "" "$(cd "$repo" && N1_HOME="$home" n1_delivery_covered "$x" OWN '')"
    assert_eq "covered: missing base -> nothing" "" "$(cd "$repo" && N1_HOME="$home" n1_delivery_covered "$x" OWN)"
    assert_eq "covered: malformed base -> nothing" "" "$(cd "$repo" && N1_HOME="$home" n1_delivery_covered "$x" OWN 'x;rm')"
    assert_eq "covered: unknown base -> nothing" "" \
        "$(cd "$repo" && N1_HOME="$home" n1_delivery_covered "$x" OWN 0123456789abcdef0123)"
    # N1-858: a git error (rc 128) on the base ancestry check is not "not an ancestor"; the row is omitted.
    assert_eq "covered: base ancestry check error (rc 128) -> row omitted" "" \
        "$(cd "$repo" && git() { if [ "${1:-} ${2:-} ${4:-}" = "merge-base --is-ancestor $c15" ]; then return 128; fi; command git "$@"; }; N1_HOME="$home" n1_delivery_covered "$x" OWN "$c15")"
    unset GIT_CEILING_DIRECTORIES
}

test_finish_line_set() {
    local ov="$TMP/fls.md"
    printf -- '---\nstep: done\n---\n# T\n\n## Finish\n- **Merged:** abc\n- **Delivery:** pending (runbook: memory/T/runbook.md)\n- **Ticket:** left open (deploy pending)\n\n## Notes\nkeep\n' > "$ov"
    n1_finish_line_set "$ov" Delivery "succeeded (covered by OWN at 1234567)"
    assert_eq "finish-line: one Delivery line" "1" "$(grep -c '^- \*\*Delivery:\*\*' "$ov" || true)"
    assert_eq "finish-line: new value inside ## Finish" "yes" \
        "$(grep -qF -- '- **Delivery:** succeeded (covered by OWN at 1234567)' <<<"$(section "$ov" '## Finish')" && echo yes || echo no)"
    assert_eq "finish-line: other Finish lines kept" "yes" \
        "$(grep -qF -- '- **Merged:** abc' <<<"$(section "$ov" '## Finish')" && grep -qF -- '- **Ticket:** left open' "$ov" && echo yes || echo no)"
    assert_eq "finish-line: other sections kept" "keep" "$(section "$ov" '## Notes')"
    assert_eq "finish-line: frontmatter kept" "done" "$(n1_read_frontmatter "$ov" step)"
    n1_finish_line_set "$ov" Delivery "succeeded (covered by OWN at 1234567)"
    assert_eq "finish-line: idempotent re-run" "1" "$(grep -c '^- \*\*Delivery:\*\*' "$ov" || true)"
    printf -- '---\n---\n# T\n' > "$ov"
    n1_finish_line_set "$ov" Ticket "moved to Done"
    assert_eq "finish-line: appends ## Finish when absent" "- **Ticket:** moved to Done" "$(section "$ov" '## Finish')"
    assert_eq "finish-line: missing file -> rc 1" "1" \
        "$(n1_finish_line_set "$TMP/nope.md" Ticket x && echo 0 || echo 1)"
}

# --- NP-240: multi-step delivery helpers ---------------------------------------
test_multi_step_helpers() {
    local cf="$TMP/step.cmd" out
    echo '{"delivery":{"mode":"ssh","command":"true"}}' > "$TEST_CONFIG"
    assert_eq "multi-step: command only -> false" "false" "$(n1_delivery_is_multi_step)"
    echo '{"delivery":{"mode":"ssh","steps":["`true`"]}}' > "$TEST_CONFIG"
    assert_eq "multi-step: steps only -> true" "true" "$(n1_delivery_is_multi_step)"
    echo '{"delivery":{"mode":"ssh","command":"true","steps":["`true`"]}}' > "$TEST_CONFIG"
    assert_eq "multi-step: command wins over steps" "false" "$(n1_delivery_is_multi_step)"
    echo '{"delivery":{"mode":"ssh","steps":[]}}' > "$TEST_CONFIG"
    assert_eq "multi-step: empty steps -> true (execute reports it empty)" "true" "$(n1_delivery_is_multi_step)"
    echo '{"delivery":{"mode":"ssh","steps":"`true`"}}' > "$TEST_CONFIG"
    assert_eq "multi-step: steps not an array -> false" "false" "$(n1_delivery_is_multi_step)"
    echo '{}' > "$TEST_CONFIG"
    assert_eq "multi-step: no delivery -> false" "false" "$(n1_delivery_is_multi_step)"

    printf '{"delivery":{"mode":"ssh","steps":["`touch %s/RAN`","Manual: chown on host","`a` and `b`","plain text",""]}}\n' "$TMP" > "$TEST_CONFIG"
    out=$(n1_delivery_step 0 "$cf")
    assert_eq "step 0: shell" "shell" "$(printf '%s\n' "$out" | sed -n 1p)"
    assert_eq "step 0: item text on line 2" "\`touch $TMP/RAN\`" "$(printf '%s\n' "$out" | sed -n 2p)"
    assert_eq "step 0: command file holds the exact command" "touch $TMP/RAN" "$(cat "$cf")"
    assert_eq "step 0: never executed" "no" "$([ -e "$TMP/RAN" ] && echo yes || echo no)"
    out=$(n1_delivery_step 1 "$cf")
    assert_eq "step 1: Manual: prefix -> manual" "manual" "$(printf '%s\n' "$out" | sed -n 1p)"
    assert_eq "step 1: manual text on line 2" "Manual: chown on host" "$(printf '%s\n' "$out" | sed -n 2p)"
    assert_eq "step 1: manual leaves no command file" "no" "$([ -e "$cf" ] && echo yes || echo no)"
    assert_eq "step 2: four backticks -> manual" "manual" "$(n1_delivery_step 2 "$cf" | sed -n 1p)"
    assert_eq "step 3: no backticks -> manual" "manual" "$(n1_delivery_step 3 "$cf" | sed -n 1p)"
    assert_eq "step 4: empty item -> manual, not end" "manual" "$(n1_delivery_step 4 "$cf" | sed -n 1p)"
    assert_eq "step 5: past the end -> end" "end" "$(n1_delivery_step 5 "$cf")"
    # N1-51 CR-2: a leading zero is decimal, not octal (jq --argjson rejects 03).
    out=$(n1_delivery_step 03 "$cf")
    assert_eq "step 03: leading zero reads index 3" "plain text" "$(printf '%s\n' "$out" | sed -n 2p)"
    assert_eq "step: over-long index -> end" "end" "$(n1_delivery_step 0000000001 "$cf")"
    assert_eq "step: non-numeric index -> end" "end" "$(n1_delivery_step 'x;true' "$cf")"
    assert_eq "step: command config -> end" "end" \
        "$(echo '{"delivery":{"mode":"ssh","command":"true"}}' > "$TEST_CONFIG"; n1_delivery_step 0 "$cf")"
}

test_runbook_steps() {
    export N1_HOME="$TMP/home"
    local ov="$TMP/home/memory/T-11/overview.md" out
    printf '{"delivery":{"mode":"ssh","steps":["`touch %s/FIRST`","Manual: approve restart","`touch %s/THIRD`"],"verifyCommand":"touch %s/VERIFY3"}}\n' \
        "$TMP" "$TMP" "$TMP" > "$TEST_CONFIG"
    out=$(N1_QUEUE_RUN_ID=R1 n1_delivery_runbook T-11 abc123)
    assert_eq "runbook-steps: no step or verify executed" "no" \
        "$([ -e "$TMP/FIRST" ] || [ -e "$TMP/THIRD" ] || [ -e "$TMP/VERIFY3" ] && echo yes || echo no)"
    assert_eq "runbook-steps: shell step listed" "yes" "$(grep -qF "1. \`touch $TMP/FIRST\`" "$out" && echo yes || echo no)"
    assert_eq "runbook-steps: manual step listed" "yes" "$(grep -qF '2. Manual: approve restart' "$out" && echo yes || echo no)"
    assert_eq "runbook-steps: verify listed" "yes" "$(grep -qF "touch $TMP/VERIFY3" "$out" && echo yes || echo no)"
    assert_eq "runbook-steps: no empty deploy command block" "0" "$(grep -c 'Deploy command' "$out" || true)"
    assert_eq "runbook-steps: deploy_pending set" "true" "$(n1_read_frontmatter "$ov" deploy_pending)"
    assert_eq "runbook-steps: next step recorded" "0" "$(n1_read_frontmatter "$ov" deploy_next_step)"
    # Abort at step 2 (index 1): only the remaining steps are listed, resume point recorded.
    out=$(n1_delivery_runbook T-11 abc123 1)
    assert_eq "runbook-steps: done step dropped" "0" "$(grep -cF "$TMP/FIRST" "$out" || true)"
    assert_eq "runbook-steps: remaining steps kept" "yes" "$(grep -qF "3. \`touch $TMP/THIRD\`" "$out" && echo yes || echo no)"
    assert_eq "runbook-steps: resume index recorded" "1" "$(n1_read_frontmatter "$ov" deploy_next_step)"
    out=$(n1_delivery_runbook T-11 abc123 'x;y')
    assert_eq "runbook-steps: bad first-step falls back to 0" "0" "$(n1_read_frontmatter "$ov" deploy_next_step)"
    # N1-51 CR-1/SEC-1: an omitted first-step keeps a position bound to the same merge SHA.
    n1_delivery_runbook T-11 abc123 1 >/dev/null
    n1_delivery_skipped T-11 2 >/dev/null
    out=$(n1_delivery_runbook T-11 abc123)
    assert_eq "runbook-keep: omitted first keeps the saved position" "1" "$(n1_read_frontmatter "$ov" deploy_next_step)"
    assert_eq "runbook-keep: SHA key written" "abc123" "$(n1_read_frontmatter "$ov" deploy_next_step_sha)"
    assert_eq "runbook-keep: skipped steps kept" "2" "$(n1_read_frontmatter "$ov" deploy_skipped_steps)"
    assert_eq "runbook-keep: runbook lists from the kept step" "0" "$(grep -cF "$TMP/FIRST" "$out" || true)"
    out=$(n1_delivery_runbook T-11 def4567)
    assert_eq "runbook-keep: another SHA resets to 0" "0" "$(n1_read_frontmatter "$ov" deploy_next_step)"
    assert_eq "runbook-keep: another SHA rebinds the key" "def4567" "$(n1_read_frontmatter "$ov" deploy_next_step_sha)"
    assert_eq "runbook-keep: reset clears skipped steps" "" "$(n1_read_frontmatter "$ov" deploy_skipped_steps)"
    out=$(n1_delivery_runbook T-11 def4567 02)
    assert_eq "runbook-08: leading zero normalized" "2" "$(n1_read_frontmatter "$ov" deploy_next_step)"
    assert_eq "runbook-08: lists from step 3" "yes" "$(grep -qF "3. \`touch $TMP/THIRD\`" "$out" && ! grep -qF '2. Manual' "$out" && echo yes || echo no)"
    n1_delivery_skipped T-11 1 >/dev/null
    n1_delivery_runbook T-11 def4567 0 >/dev/null
    assert_eq "runbook-reset: explicit 0 resets the position" "0" "$(n1_read_frontmatter "$ov" deploy_next_step)"
    assert_eq "runbook-reset: explicit 0 clears skipped steps" "" "$(n1_read_frontmatter "$ov" deploy_skipped_steps)"
    n1_delivery_runbook T-11 def4567 0000000001 >/dev/null
    assert_eq "runbook: over-long first-step falls back to 0" "0" "$(n1_read_frontmatter "$ov" deploy_next_step)"
    n1_delivery_runbook T-12 >/dev/null
    assert_eq "runbook-keep: no SHA and no first-step writes no position" "" \
        "$(n1_read_frontmatter "$TMP/home/memory/T-12/overview.md" deploy_next_step)"
    # Single-command runbooks never gain the key (AC3).
    assert_eq "runbook: single-command has no deploy_next_step" "" \
        "$(n1_read_frontmatter "$TMP/home/memory/T-9/overview.md" deploy_next_step)"
}

# --- N1-695: ssh runbook lists Deployment Actions in deploy order -----------------
test_runbook_actions_order() {
    export N1_HOME="$TMP/home"
    local f="$TMP/home/memory/T-20/runbook.md" rows="$TMP/rows-T-20.tsv" lb ld lv la
    printf '{"delivery":{"mode":"ssh","command":"touch %s/DEPLOYED20","verifyCommand":"touch %s/VERIFIED20"}}\n' "$TMP" "$TMP" > "$TEST_CONFIG"
    printf '5\tbefore\tbefore\tManual: disable writes\n5\tbefore\tbefore\tCheck: queue is empty\n5\tafter\tafter\t`npm run backfill`\n5\tafter\tdrop\tCheck: health returns 200\n' > "$rows"
    n1_delivery_runbook T-20 abc123 0 "$rows" >/dev/null
    lb=$(grep -n '^- \[ \] #5 Manual: disable writes$' "$f" | cut -d: -f1 || true)
    ld=$(grep -n 'Deploy command' "$f" | cut -d: -f1 || true)
    lv=$(grep -n 'Verify command' "$f" | cut -d: -f1 || true)
    la=$(grep -n '^- \[ \] #5 `npm run backfill`$' "$f" | cut -d: -f1 || true)
    assert_eq "runbook-order: Before row listed" "yes" "$([ -n "$lb" ] && echo yes || echo no)"
    assert_eq "runbook-order: Before check row listed, never run" "yes" \
        "$(grep -qF -- '- [ ] #5 Check: queue is empty' "$f" && echo yes || echo no)"
    assert_eq "runbook-order: Before < deploy < verify < After" "yes" \
        "$([ -n "$lb" ] && [ -n "$ld" ] && [ -n "$lv" ] && [ -n "$la" ] && [ "$lb" -lt "$ld" ] && [ "$ld" -lt "$lv" ] && [ "$lv" -lt "$la" ] && echo yes || echo no)"
    assert_eq "runbook-order: dropped (passed) check omitted" "0" "$(grep -c 'health returns 200' "$f" || true)"
    assert_eq "runbook-order: two Deployment Actions sections" "2" "$(grep -c '^## Deployment Actions$' "$f" || true)"
    assert_eq "runbook-order: delivery text under its own heading" "1" "$(grep -c '^## Deploy$' "$f" || true)"
    assert_eq "runbook-order: nothing executed" "no" \
        "$([ -e "$TMP/DEPLOYED20" ] || [ -e "$TMP/VERIFIED20" ] && echo yes || echo no)"
    # No rows: output identical to the 2-argument call (missing file, empty file).
    n1_delivery_runbook T-21 abc123 >/dev/null
    cp "$TMP/home/memory/T-21/runbook.md" "$TMP/rb-T-21.base"
    n1_delivery_runbook T-21 abc123 0 "$TMP/missing.tsv" >/dev/null
    assert_eq "runbook-order: missing rows file -> unchanged output" "" \
        "$(diff "$TMP/rb-T-21.base" "$TMP/home/memory/T-21/runbook.md" || true)"
    : > "$TMP/empty.tsv"
    n1_delivery_runbook T-21 abc123 0 "$TMP/empty.tsv" >/dev/null
    assert_eq "runbook-order: empty rows file -> unchanged output" "" \
        "$(diff "$TMP/rb-T-21.base" "$TMP/home/memory/T-21/runbook.md" || true)"
    # Only After rows: no Before section and no Deploy heading; After section follows the verify command.
    printf '5\tafter\tafter\tManual: warm the cache\n' > "$rows"
    n1_delivery_runbook T-22 abc123 0 "$rows" >/dev/null
    f="$TMP/home/memory/T-22/runbook.md"
    assert_eq "runbook-order: after-only has no Deploy heading" "0" "$(grep -c '^## Deploy$' "$f" || true)"
    assert_eq "runbook-order: after-only lists the row last" "- [ ] #5 Manual: warm the cache" "$(tail -1 "$f")"
}

test_runbook_unknown_rows() {
    export N1_HOME="$TMP/home"
    printf '{"delivery":{"mode":"ssh","command":"true"}}\n' > "$TEST_CONFIG"
    n1_delivery_runbook T-23 abc123 0 unknown >/dev/null
    local f="$TMP/home/memory/T-23/runbook.md"
    assert_eq "runbook-unknown: lists an unticked row" "1" "$(grep -c '^- \[ \] ' "$f" || true)"
    assert_eq "runbook-unknown: pending flag set" "true" "$(n1_read_frontmatter "$TMP/home/memory/T-23/overview.md" deploy_pending)"
    assert_eq "runbook-unknown: Deployment Actions heading present" "1" "$(grep -c '^## Deployment Actions$' "$f" || true)"
}

# --- N1-51: resume position bound to the merge SHA --------------------------------
test_delivery_resume() {
    export N1_HOME="$TMP/home"
    local ov="$TMP/home/memory/T-30/overview.md" out
    printf '{"delivery":{"mode":"ssh","steps":["`true`","Manual: b","`true`"]}}\n' > "$TEST_CONFIG"
    out=$(n1_delivery_resume T-30 abc1234)
    assert_eq "resume: fresh walk starts at 0" $'start:0\nskipped:none' "$out"
    assert_eq "resume: binds the SHA" "abc1234" "$(n1_read_frontmatter "$ov" deploy_next_step_sha)"
    n1_delivery_runbook T-30 abc1234 2 >/dev/null
    n1_delivery_skipped T-30 2 >/dev/null
    out=$(n1_delivery_resume T-30 abc1234)
    assert_eq "resume: matching SHA resumes at K+1" $'start:2\nresume:3\nskipped:2' "$out"
    out=$(n1_delivery_resume T-30 abc1234deadbeef)
    assert_eq "resume: full SHA matches a 7+ char prefix" $'start:2\nresume:3\nskipped:2' "$out"
    n1_delivery_runbook T-30 abc1234 2 >/dev/null
    out=$(n1_delivery_resume T-30 fff9999)
    assert_eq "resume: other SHA resets" $'start:0\nreset:sha-mismatch\nskipped:none' "$out"
    assert_eq "resume: reset rewrites the position" "0" "$(n1_read_frontmatter "$ov" deploy_next_step)"
    assert_eq "resume: reset rebinds the SHA" "fff9999" "$(n1_read_frontmatter "$ov" deploy_next_step_sha)"
    printf -- '---\ndeploy_next_step: 2\n---\n' > "$ov"
    out=$(n1_delivery_resume T-30 abc1234)
    assert_eq "resume: legacy overview without SHA resets" $'start:0\nreset:no-sha\nskipped:none' "$out"
    n1_delivery_runbook T-30 abc1234 2 >/dev/null
    printf '{"delivery":{"mode":"ssh","steps":["`true`","Manual: b"]}}\n' > "$TEST_CONFIG"
    out=$(n1_delivery_resume T-30 abc1234)
    assert_eq "resume: shrunk steps reset, never end" $'start:0\nreset:past-end\nskipped:none' "$out"
    printf -- '---\ndeploy_next_step: 01\ndeploy_next_step_sha: abc1234\n---\n' > "$ov"
    out=$(n1_delivery_resume T-30 abc1234)
    assert_eq "resume: leading-zero K normalized" $'start:1\nresume:2\nskipped:none' "$out"
    out=$(n1_delivery_resume T-30 "")
    assert_eq "resume: empty SHA never honors K" $'start:0\nreset:sha-mismatch\nskipped:none' "$out"
    echo '{"delivery":{"mode":"ssh","command":"true"}}' > "$TEST_CONFIG"
    out=$(n1_delivery_resume T-31 abc1234)
    assert_eq "resume: single-command prints start:0" $'start:0\nskipped:none' "$out"
    assert_eq "resume: single-command writes nothing" "no" \
        "$([ -e "$TMP/home/memory/T-31/overview.md" ] && echo yes || echo no)"
}

test_delivery_skipped() {
    export N1_HOME="$TMP/home"
    local ov="$TMP/home/memory/T-32/overview.md"
    mkdir -p "${ov%/*}"; printf -- '---\n---\n' > "$ov"
    assert_eq "skipped: empty -> none" "none" "$(n1_delivery_skipped T-32)"
    assert_eq "skipped: add 4" "4" "$(n1_delivery_skipped T-32 4)"
    assert_eq "skipped: add 2 sorts" "2,4" "$(n1_delivery_skipped T-32 2)"
    assert_eq "skipped: 04 de-duplicates" "2,4" "$(n1_delivery_skipped T-32 04)"
    assert_eq "skipped: non-digit rejected" "rc1" "$(n1_delivery_skipped T-32 'x;y' || echo rc1)"
    assert_eq "skipped: persisted" "2,4" "$(n1_read_frontmatter "$ov" deploy_skipped_steps)"
    assert_eq "skipped: read-only call" "2,4" "$(n1_delivery_skipped T-32)"
}

# --- Skill wiring ---------------------------------------------------------------
section() { awk -v h="$2" 'index($0, h) == 1 {f=1; next} /^## /{f=0} f' "$1"; }

test_wiring() {
    local s="$REPO_ROOT/skills" step="$REPO_ROOT/skills/n1-finish/steps/03b-ssh-deploy.md"
    local rb xb head4
    rb=$(section "$step" '## Runbook branch')
    xb=$(section "$step" '## Execute branch')
    assert_eq "wiring: delivery step exists" "yes" "$([ -f "$step" ] && echo yes || echo no)"
    assert_eq "wiring: step branches on n1_delivery_action" "yes" "$(grep -q 'n1_delivery_action' "$step" && echo yes || echo no)"
    assert_eq "wiring: runbook branch uses the helper" "yes" \
        "$(grep -q 'n1_delivery_runbook' <<<"$rb" && echo yes || echo no)"
    assert_eq "wiring: runbook branch never runs a command" "0" \
        "$(grep -c 'bash -c' <<<"$rb" || true)"
    assert_eq "wiring: execute branch runs the deploy" "yes" \
        "$(grep -qF 'bash -c "$DEPLOY_CMD"' <<<"$xb" && echo yes || echo no)"
    assert_eq "wiring: execute branch runs the verify" "yes" \
        "$(grep -qF 'bash -c "$VERIFY_CMD"' <<<"$xb" && echo yes || echo no)"
    # Both commands run from a detached checkout of the merge SHA, never the current dir.
    assert_eq "wiring: deploy checks out the merge SHA" "yes" \
        "$(grep -qF 'git worktree add -q --detach "$DEPLOY_DIR" "<SHA>"' <<<"$xb" && echo yes || echo no)"
    assert_eq "wiring: deploy and verify both run in the checkout" "2" \
        "$(grep -c 'OUT=$(cd .*n1-deploy\|OUT=$(cd "$DEPLOY_DIR"' <<<"$xb" || true)"
    assert_eq "wiring: deploy checkout is removed" "yes" \
        "$(grep -qF 'git worktree remove --force "${TMPDIR:-/tmp}/n1-deploy-<ID>"' <<<"$xb" && echo yes || echo no)"
    # Step 6's Finish rewrite and report carry the delivery outcome instead of dropping it.
    assert_eq "wiring: cleanup Finish template has a Delivery line" "yes" \
        "$(grep -qF -- '- **Delivery:** <pending (runbook: memory/<ID>/runbook.md)' "$s/n1-finish/steps/06-cleanup.md" && echo yes || echo no)"
    assert_eq "wiring: cleanup report has a Delivery line" "yes" \
        "$(grep -q '^Delivery: <pending' "$s/n1-finish/steps/06-cleanup.md" && echo yes || echo no)"
    assert_eq "wiring: delivery step writes the Delivery line, not Deploy" "0" \
        "$(grep -c '\*\*Deploy:\*\*' "$step" || true)"
    assert_eq "wiring: execute branch asks first" "yes" \
        "$(grep -q 'Ask the user' <<<"$xb" && echo yes || echo no)"
    assert_eq "wiring: execute step 1 reads the auto-approve helper" "yes" \
        "$(grep -qF 'echo "auto-approve:$(n1_delivery_auto_approve)"' <<<"$xb" && echo yes || echo no)"
    assert_eq "wiring: execute step 2 skips only on auto-approve:true" "yes" \
        "$(grep -F 'Ask the user unless step 1 printed `auto-approve:true`' <<<"$xb" | grep -qF 'unconditional gate' && echo yes || echo no)"
    assert_eq "wiring: auto-approved Finish line shares the success exit line" "1" \
        "$(grep -F -- '- **Delivery:** succeeded (' <<<"$xb" | grep -cF 'succeeded (verified; auto-approved)' || true)"
    assert_eq "wiring: config table documents delivery.autoApprove" "yes" \
        "$(grep -qF '| `.delivery.autoApprove` | `false`' "$step" && echo yes || echo no)"
    assert_eq "wiring: architecture documents delivery.autoApprove" "yes" \
        "$(grep -qF 'n1_delivery_auto_approve' "$REPO_ROOT/references/architecture.md" && grep -qF 'delivery.autoApprove' "$REPO_ROOT/references/architecture.md" && echo yes || echo no)"
    assert_eq "wiring: n1_delivery_action comment names the auto-approve helper" "yes" \
        "$(sed -n '/^n1_delivery_action()/,/^}/p' "$REPO_ROOT/lib/config.sh" | grep -qF 'n1_delivery_auto_approve' && echo yes || echo no)"
    head4=$(sed -n '1,6p' "$s/n1-finish/steps/04-close-ticket.md")
    assert_eq "wiring: Step 4 enters the delivery step first" "yes" \
        "$(grep -qF '03b-ssh-deploy.md' <<<"$head4" && echo yes || echo no)"
    local succ
    succ=$(grep -F -- '- **Delivery:** succeeded (' "$step")
    assert_eq "wiring: delivery step has two success exits" "2" "$(grep -c . <<<"$succ")"
    assert_eq "wiring: each success exit continues through Step 6" "2" \
        "$(grep -F 'continue with its After-deploy actions and ticket close, then Step 5 and Step 6' <<<"$succ" | grep -cF 'incomplete until Step 6 runs' || true)"
    assert_eq "wiring: Step 4 gate says delivery success continues in the same run" "yes" \
        "$(grep -qF 'a successful delivery continues with the rest of Step 4' <<<"$head4" && echo yes || echo no)"
    assert_eq "wiring: resume skips merge on recorded sha" "yes" \
        "$(grep -qF 'deploy_merge_sha' "$s/n1-finish/steps/01-resolve-target.md" && echo yes || echo no)"
    assert_eq "wiring: 03b documents delivery keys" "yes" \
        "$(grep -qF '.delivery.verifyCommand' "$s/n1-finish/steps/03b-ssh-deploy.md" && echo yes || echo no)"
    assert_eq "wiring: SKILL.md points delivery keys at 03b" "yes" \
        "$(grep -F '`.delivery.mode`' "$s/n1-finish/SKILL.md" | grep -qF '`steps/03b-ssh-deploy.md` § Config' && echo yes || echo no)"
    assert_eq "wiring: queue final PR line stays before the delivery gate and keys it on the queue (N1-462)" "yes" \
        "$(H="$(sed -n '1,4p' "$s/n1-finish/steps/04-close-ticket.md")"; grep -qF 'starts with `queue/`' <<<"$H" && grep -qF '`<QK>`' <<<"$H" && echo yes || echo no)"
    local init="$s/n1-init/steps/09-finish-release.md"
    assert_eq "init: asks about delivery" "yes" "$(grep -qF '"mode": "ssh"' "$init" && echo yes || echo no)"
    assert_eq "init: warns there is no ssh deny hook" "yes" "$(grep -qF 'no deny hook' "$init" && echo yes || echo no)"
    assert_eq "init: warns delivery commands must not contain secrets" "yes" \
        "$(grep -qF 'must not contain secrets' "$init" && echo yes || echo no)"
    assert_eq "init: offers multi-step delivery" "yes" "$(grep -qF '"steps": [' "$init" && echo yes || echo no)"
    assert_eq "init: empty command offers steps instead of a plain skip" "yes" \
        "$(grep -qF 'No single deploy command?' "$init" && echo yes || echo no)"
    assert_eq "init: step grammar explained" "yes" "$(grep -qF 'saved as a manual step' "$init" && echo yes || echo no)"
    assert_eq "init: reconfiguration shows steps" "yes" "$(grep -qF 'steps         →' "$init" && echo yes || echo no)"
    assert_eq "init: never writes both shapes" "yes" "$(grep -qF 'Never write both' "$init" && echo yes || echo no)"
    assert_eq "init: asks for repo-only skipPaths" "yes" "$(grep -qF '"skipPaths": [' "$init" && echo yes || echo no)"
    assert_eq "init: reconfiguration shows skipPaths" "yes" "$(grep -qF 'skipPaths     →' "$init" && echo yes || echo no)"
    local f10="$s/n1-init/steps/10-quality-config.md" aq vq st
    aq=$(grep -nF 'Auto-approve the deploy (delivery.autoApprove)?' "$init" | head -1 | cut -d: -f1)
    vq=$(grep -nF '"Verify command?' "$init" | head -1 | cut -d: -f1)
    st=$(grep -nF '**If 3 (Yes, several steps)**' "$init" | head -1 | cut -d: -f1)
    assert_eq "init: asks for autoApprove after verifyCommand, before the steps flow" "yes" \
        "$([ -n "$aq" ] && [ "$aq" -gt "$vq" ] && [ "$aq" -lt "$st" ] && echo yes || echo no)"
    assert_eq "init: single-command template carries autoApprove" "yes" "$(grep -qF '"autoApprove": true' "$init" && echo yes || echo no)"
    assert_eq "init: empty verifyCommand explained" "yes" "$(grep -qF 'Auto-approve needs a verify command' "$init" && echo yes || echo no)"
    assert_eq "init: fullAuto notice" "yes" "$(grep -qF 'takes effect only while autonomy.fullAuto is true' "$init" && echo yes || echo no)"
    assert_eq "init: reconfiguration shows autoApprove" "yes" "$(grep -qF 'autoApprove   →' "$init" && echo yes || echo no)"
    assert_eq "init: reconfiguration warns when autoApprove is inert" "yes" "$(grep -qF 'autoApprove has no effect' "$init" && echo yes || echo no)"
    assert_eq "init: Delivery keywords in 01" "yes" \
        "$(L="$(grep -F '| Delivery |' "$s/n1-init/steps/01-prerequisites.md")"; grep -qF 'autoApprove' <<<"$L" && grep -qF 'auto approve' <<<"$L" && grep -qF 'auto deploy' <<<"$L" && echo yes || echo no)"
    assert_eq "init: Autonomy reconfiguration warns" "yes" \
        "$(grep -qF 'delivery.autoApprove is true but has no effect' <<<"$(section "$f10" '## Autonomy Configuration')" && echo yes || echo no)"
    assert_eq "docs: architecture documents skipPaths" "yes" \
        "$(grep -qF 'delivery.skipPaths' "$REPO_ROOT/references/architecture.md" && echo yes || echo no)"
    # SEC-1/SEC-2: failure/pending tracker comments never carry command text or raw output.
    assert_eq "wiring: deploy-failed comment has no command interpolation" "0" \
        "$(grep -c '<command>' <<<"$xb" || true)"
    assert_eq "wiring: deploy-failed comment says output kept locally" "yes" \
        "$(grep -qF 'kept locally in N1 memory' <<<"$xb" && echo yes || echo no)"
    assert_eq "wiring: pending comment has no command interpolation" "yes" \
        "$(grep -qF 'runbook in N1 memory' <<<"$rb" && echo yes || echo no)"
    assert_eq "wiring: runbook branch never posts runbook content" "yes" \
        "$(grep -qF 'Never post the runbook content' <<<"$rb" && echo yes || echo no)"
    assert_eq "wiring: failed-deploy path also updates overview Finish line" "yes" \
        "$(grep -qF 'Runbook branch steps 1 and 3' <<<"$xb" && echo yes || echo no)"
    # SEC-5: resume trusts deploy_merge_sha only after regex + ancestor validation.
    assert_eq "wiring: resume validates SHA format" "yes" \
        "$(grep -qF '^[0-9a-f]{7,40}$' "$s/n1-finish/steps/01-resolve-target.md" && echo yes || echo no)"
    assert_eq "wiring: resume validates SHA is an ancestor of the default branch" "yes" \
        "$(grep -qF 'merge-base --is-ancestor' "$s/n1-finish/steps/01-resolve-target.md" && echo yes || echo no)"
    # N1-531: repo-only skip gate.
    local sk
    sk=$(section "$step" '## Repo-only skip')
    assert_eq "skip wiring: gate calls n1_delivery_skip" "yes" \
        "$(grep -qF 'n1_delivery_skip' "$step" && echo yes || echo no)"
    assert_eq "skip wiring: file list is the paginated PR files API" "yes" \
        "$(grep -qF 'pulls/$PR/files" --paginate' "$step" && echo yes || echo no)"
    assert_eq "skip wiring: completeness check against changed_files (3000 cap)" "yes" \
        "$(grep -qF '.changed_files' "$step" && grep -qF -- '-ge 3000' "$step" && grep -qF -- '-ne "$TOTAL"' "$step" && echo yes || echo no)"
    assert_eq "skip wiring: renamed files also check the previous path" "yes" \
        "$(grep -qF 'previous_filename' "$step" && echo yes || echo no)"
    assert_eq "skip wiring: section exists" "yes" "$([ -n "$sk" ] && echo yes || echo no)"
    assert_eq "skip wiring: writes the not-needed Delivery line" "yes" \
        "$(grep -qF -- '- **Delivery:** not needed (repo-only paths)' <<<"$sk" && echo yes || echo no)"
    assert_eq "skip wiring: never writes a runbook" "0" \
        "$(grep -c 'n1_delivery_runbook "' <<<"$sk" || true)"
    assert_eq "skip wiring: clears a stale deploy_pending" "yes" \
        "$(grep -qF 'deploy_pending false' <<<"$sk" && echo yes || echo no)"
    assert_eq "skip wiring: returns to Step 4 to close the ticket" "yes" \
        "$(grep -qF 'Return to Step 4 and continue with its After-deploy actions and ticket close' <<<"$sk" && echo yes || echo no)"
    assert_eq "skip wiring: both Step 6 Delivery grammars list not needed" "2" \
        "$(grep -cF 'not needed (repo-only paths)' "$s/n1-finish/steps/06-cleanup.md" || true)"

    # Non-regression: the PR / local-merge / deploy-watch step files and n1-start's finish step are not touched.
    # N1-695: 02-merge reads delivery only for the headless ssh Before-row exemption.
    local m2="$s/n1-finish/steps/02-merge.md"
    assert_eq "02-merge: delivery read once, for the ssh exemption" "1" "$(grep -c 'n1_delivery_action' "$m2" || true)"
    assert_eq "02-merge: ssh headless continues to the merge" "yes" \
        "$(grep -F '`delivery:runbook`' "$m2" | grep -qF 'continue to 3.3 and 3.4' && echo yes || echo no)"
    assert_eq "02-merge: exemption needs an empty deployWatch.workflowName" "yes" \
        "$(grep -F '`delivery:runbook`' "$m2" | grep -F 'workflowName' | grep -qF 'continue to 3.3 and 3.4' && echo yes || echo no)"
    assert_eq "02-merge: non-ssh headless still writes the runbook and stops" "yes" \
        "$(grep -F '`delivery:none`' "$m2" | grep -qF 'Deployment actions pending for <ID>. Resume with `n1-finish <ID>`' && echo yes || echo no)"
    assert_eq "02-merge: attended walk before the merge unchanged" "yes" \
        "$(grep -qF 'Merge blocked: before-deploy actions are not complete' "$m2" && echo yes || echo no)"
    assert_eq "non-regression: 03-deploy has no delivery logic" "0" "$(grep -c 'delivery\.' "$s/n1-finish/steps/03-deploy.md" || true)"
    assert_eq "non-regression: n1-start finish gate has no delivery logic" "0" "$(grep -c 'delivery' "$s/n1-start/steps/finish.md" || true)"
}

# --- N1-528: covered-close wiring ------------------------------------------------
test_wiring_covered() {
    local s="$REPO_ROOT/skills" cc="$REPO_ROOT/skills/n1-finish/references/covered-close.md"
    local c4="$REPO_ROOT/skills/n1-finish/steps/04-close-ticket.md" c6="$REPO_ROOT/skills/n1-finish/steps/06-cleanup.md"
    local lr lt
    assert_eq "covered wiring: reference exists" "yes" "$([ -f "$cc" ] && echo yes || echo no)"
    assert_eq "covered wiring: Step 4 points at covered-close.md" "yes" \
        "$(grep -qF 'skills/n1-finish/references/covered-close.md' "$c4" && echo yes || echo no)"
    assert_eq "covered wiring: Step 4 runs it only after a succeeded delivery" "yes" \
        "$(grep -qF 'recorded `- **Delivery:** succeeded (`' "$c4" && echo yes || echo no)"
    assert_eq "covered wiring: scan uses the helper with own ID excluded" "yes" \
        "$(grep -qF 'n1_delivery_covered "$X" "$ID" "$B"' "$cc" && echo yes || echo no)"
    assert_eq "covered wiring: batch prompt skipped only under fullAuto" "yes" \
        "$(grep -qF 'n1_fullauto_enabled' "$cc" && echo yes || echo no)"
    assert_eq "covered wiring: skipped delivery steps disable the auto close" "yes" \
        "$(grep -qF 'skipped steps' "$cc" && echo yes || echo no)"
    assert_eq "covered wiring: unticked actions are never closed" "yes" \
        "$(grep -qF 'never closed' "$cc" && echo yes || echo no)"
    assert_eq "covered wiring: records the covered Delivery value" "yes" \
        "$(grep -qF 'n1_finish_line_set "$OV" Delivery "succeeded (covered by $ID at $X)"' "$cc" && echo yes || echo no)"
    assert_eq "covered wiring: clears deploy_pending and the pending marker" "yes" \
        "$(grep -qF 'deploy_pending false' "$cc" && grep -qF 'n1_pending_clear "$OV"' "$cc" && echo yes || echo no)"
    lr=$(grep -n -m1 -F 'n1_finish_line_set "$OV" Delivery' "$cc" | cut -d: -f1 || true)
    lt=$(grep -n -m1 -F 'jcm_transitionIssue' "$cc" | cut -d: -f1 || true)
    assert_eq "covered wiring: local record precedes the tracker close" "yes" \
        "$([ -n "$lr" ] && [ -n "$lt" ] && [ "$lr" -lt "$lt" ] && echo yes || echo no)"
    assert_eq "covered wiring: tracker failure never blocks" "yes" \
        "$(grep -qF 'warn, never block' "$cc" && echo yes || echo no)"
    assert_eq "covered wiring: never deploys or runs Step 5/6 for covered tickets" "yes" \
        "$(grep -qF 'Never run a deploy, Step 5 or Step 6 for a covered ticket' "$cc" && echo yes || echo no)"
    assert_eq "covered wiring: both Step 6 Delivery grammars list covered" "2" \
        "$(grep -cF 'succeeded (covered by <owner ID> at <sha>)' "$c6" || true)"
    assert_eq "covered wiring: mode:runbook exit runs the covered close" "yes" \
        "$(grep -qF 'including the `mode:runbook` exit' "$c4" && grep -qF 'covered-tickets paragraph' "$REPO_ROOT/skills/n1-finish/references/after-deploy-actions.md" && echo yes || echo no)"
    assert_eq "covered wiring: Step 6 Report has a Covered line" "yes" \
        "$(grep -q '^Covered: <' "$c6" && echo yes || echo no)"
    assert_eq "covered wiring: 03b untouched (no covered text)" "0" \
        "$(grep -c 'covered by' "$s/n1-finish/steps/03b-ssh-deploy.md" || true)"
    assert_eq "docs: architecture documents the covered close" "yes" \
        "$(grep -qF 'n1_delivery_covered' "$REPO_ROOT/references/architecture.md" && echo yes || echo no)"
}

# --- NP-240: multi-step wiring ---------------------------------------------------
test_wiring_multi_step() {
    local step="$REPO_ROOT/skills/n1-finish/steps/03b-ssh-deploy.md" ms xb rb
    ms=$(section "$step" '## Multi-step execute')
    xb=$(section "$step" '## Execute branch')
    rb=$(section "$step" '## Runbook branch')
    assert_eq "multi-step wiring: execute branch forks on the shape" "yes" \
        "$(grep -qF 'n1_delivery_is_multi_step' <<<"$xb" && echo yes || echo no)"
    assert_eq "multi-step wiring: section exists" "yes" "$([ -n "$ms" ] && echo yes || echo no)"
    assert_eq "multi-step wiring: classifies with the helper" "yes" \
        "$(grep -qF 'n1_delivery_step <K>' <<<"$ms" && echo yes || echo no)"
    assert_eq "multi-step wiring: runs the extracted file, never re-typed text" "yes" \
        "$(grep -qF 'bash "$CMDF"' <<<"$ms" && echo yes || echo no)"
    assert_eq "multi-step wiring: shows the command with cat" "yes" \
        "$(grep -qF 'cat "$N1_HOME/memory/<ID>/deploy-step.cmd"' <<<"$ms" && echo yes || echo no)"
    assert_eq "multi-step wiring: per-step unconditional gate" "yes" \
        "$(grep -qF 'ask the user for every step' <<<"$ms" && echo yes || echo no)"
    assert_eq "multi-step wiring: no auto-approve in the step walk" "0" \
        "$(grep -c 'auto-approve' <<<"$ms" || true)"
    assert_eq "multi-step wiring: runs in the merge-SHA checkout" "yes" \
        "$(grep -qF 'git worktree add -q --detach "$DEPLOY_DIR" "<SHA>"' <<<"$ms" && echo yes || echo no)"
    assert_eq "multi-step wiring: checkout is removed" "yes" \
        "$(grep -qF 'git worktree remove --force "${TMPDIR:-/tmp}/n1-deploy-<ID>"' <<<"$ms" && echo yes || echo no)"
    assert_eq "multi-step wiring: abort writes a remaining-steps runbook" "yes" \
        "$(grep -qF 'n1_delivery_runbook "<ID>" "<SHA>" <K>' <<<"$ms" && echo yes || echo no)"
    assert_eq "multi-step wiring: resume reads deploy_next_step" "yes" \
        "$(grep -qF 'deploy_next_step' <<<"$ms" && echo yes || echo no)"
    assert_eq "multi-step wiring: verify runs once" "yes" \
        "$(grep -qF 'bash -c "$VERIFY_CMD"' <<<"$ms" && echo yes || echo no)"
    assert_eq "multi-step wiring: failure comment keeps output local" "yes" \
        "$(grep -qF 'kept locally in N1 memory' <<<"$ms" && echo yes || echo no)"
    assert_eq "multi-step wiring: no command interpolation in comments" "0" \
        "$(grep -c '<command>' <<<"$ms" || true)"
    assert_eq "multi-step wiring: runbook branch forbids steps too" "yes" \
        "$(grep -qF 'delivery.steps' <<<"$rb" && echo yes || echo no)"
    assert_eq "multi-step wiring: 03b documents delivery.steps" "yes" \
        "$(grep -qF '.delivery.steps' "$REPO_ROOT/skills/n1-finish/steps/03b-ssh-deploy.md" && echo yes || echo no)"
}

# --- N1-51: SHA-bound resume wiring ----------------------------------------------
test_wiring_resume() {
    local step="$REPO_ROOT/skills/n1-finish/steps/03b-ssh-deploy.md" ms
    ms=$(section "$step" '## Multi-step execute')
    assert_eq "N1-51 wiring: walk start binds the position" "yes" \
        "$(grep -qF 'n1_delivery_resume "<ID>" "<SHA>"' <<<"$ms" && echo yes || echo no)"
    assert_eq "N1-51 wiring: walk start appends to the log" "yes" \
        "$(grep -F '== walk start' <<<"$ms" | grep -qF '>> "$N1_HOME/memory/<ID>/deploy-output.log"' && echo yes || echo no)"
    assert_eq "N1-51 wiring: log never truncated" "0" \
        "$(grep -cF ': > "$N1_HOME/memory/<ID>/deploy-output.log"' "$step" || true)"
    assert_eq "N1-51 wiring: no inline deploy_next_step read" "0" \
        "$(grep -cF 'n1_read_frontmatter "$N1_HOME/memory/<ID>/overview.md" deploy_next_step' "$step" || true)"
    assert_eq "N1-51 wiring: resume is announced" "yes" \
        "$(grep -qF 'Resuming at step' <<<"$ms" && echo yes || echo no)"
    assert_eq "N1-51 wiring: discarded position is announced" "yes" \
        "$(grep -qF 'Saved deploy position discarded' <<<"$ms" && echo yes || echo no)"
    assert_eq "N1-51 wiring: verify failure resets explicitly" "yes" \
        "$(grep -qF 'with `<FIRST>` set to `0`' <<<"$ms" && echo yes || echo no)"
    assert_eq "N1-51 wiring: skip is persisted" "yes" \
        "$(grep -qF 'n1_delivery_skipped "<ID>" <K+1>' <<<"$ms" && echo yes || echo no)"
    assert_eq "N1-51 wiring: success reads the persisted skipped list" "yes" \
        "$(grep -qF 'SK=$(n1_delivery_skipped "<ID>"' <<<"$ms" && echo yes || echo no)"
    assert_eq "N1-51 wiring: success clears the SHA and skipped keys" "yes" \
        "$(grep -qF 'deploy_next_step_sha "" || true' <<<"$ms" && grep -qF 'deploy_skipped_steps "" || true' <<<"$ms" && echo yes || echo no)"
    assert_eq "N1-51 wiring: covered close clears the new keys" "yes" \
        "$(grep -qF 'deploy_next_step_sha' "$REPO_ROOT/skills/n1-finish/references/covered-close.md" && grep -qF 'deploy_skipped_steps' "$REPO_ROOT/skills/n1-finish/references/covered-close.md" && echo yes || echo no)"
    assert_eq "N1-51 docs: architecture documents the SHA binding" "yes" \
        "$(grep -qF 'deploy_next_step_sha' "$REPO_ROOT/references/architecture.md" && echo yes || echo no)"
}

# --- N1-695: 03b gates the deploy on Before deploy rows ---------------------------
test_wiring_before_rows() {
    local step="$REPO_ROOT/skills/n1-finish/steps/03b-ssh-deploy.md" bw rb sk ms ad
    bw=$(section "$step" '## Before deploy actions')
    rb=$(section "$step" '## Runbook branch')
    sk=$(section "$step" '## Repo-only skip')
    ms=$(section "$step" '## Multi-step execute')
    ad="$REPO_ROOT/skills/n1-finish/references/after-deploy-actions.md"
    assert_eq "before-rows: routing runs it first for delivery:execute" "yes" \
        "$(grep -F -- '- `delivery:execute` →' "$step" | grep -qF '**Before deploy actions**' && echo yes || echo no)"
    local bl sl xl
    bl=$(grep -n '^## Before deploy actions' "$step" | cut -d: -f1)
    sl=$(grep -n '^## Repo-only skip' "$step" | cut -d: -f1)
    xl=$(grep -n '^## Execute branch' "$step" | cut -d: -f1)
    assert_eq "before-rows: section precedes the Repo-only skip" "yes" \
        "$([ -n "$bl" ] && [ -n "$sl" ] && [ "$bl" -lt "$sl" ] && echo yes || echo no)"
    assert_eq "before-rows: section precedes the Execute branch" "yes" \
        "$([ -n "$bl" ] && [ -n "$xl" ] && [ "$bl" -lt "$xl" ] && echo yes || echo no)"
    assert_eq "before-rows: walks PHASE=before" "yes" "$(grep -qF 'PHASE=before' <<<"$bw" && echo yes || echo no)"
    assert_eq "before-rows: not a LATE walk" "0" "$(grep -c 'LATE=1' <<<"$bw" || true)"
    assert_eq "before-rows: no double walk after Step 2" "yes" \
        "$(grep -qF 'Step 2 found the PR `OPEN`' <<<"$bw" && echo yes || echo no)"
    assert_eq "before-rows: aborted walk blocks the deploy" "yes" \
        "$(grep -F 'WALK=aborted' <<<"$bw" | grep -qF 'Do not deploy' && grep -F 'WALK=aborted' <<<"$bw" | grep -qF '**STOP.**' && echo yes || echo no)"
    local top
    top=$(sed -n '/^A=\$(n1_delivery_action)/,/^```$/p' "$step")
    assert_eq "fail-closed: entry snippet derives <n> from <SHA> and reports a failed lookup" "yes" \
        "$(grep -qF 'commits/$SHA/pulls' <<<"$top" && grep -qF '|| echo pr-lookup:failed' <<<"$top" && echo yes || echo no)"
    local gl ql
    gl=$(grep -n 'commits/\$SHA/pulls' "$step" | head -1 | cut -d: -f1)
    ql=$(grep -n '"\$PM" != skip' "$step" | head -1 | cut -d: -f1)
    assert_eq "N1-696: prMode skip guard precedes the merged-PR lookup" "yes" \
        "$([ -n "$gl" ] && [ -n "$ql" ] && [ "$ql" -le "$gl" ] && echo yes || echo no)"
    # run the extracted snippet with a failing gh stub
    local sd out
    sd=$(mktemp -d); printf '#!/bin/sh\nexit 1\n' > "$sd/gh"; chmod +x "$sd/gh"
    for pm in skip ready; do
        out=$(PATH="$sd:$PATH" bash -c "n1_delivery_action(){ echo execute; }; n1_delivery_skip(){ :; }
$(grep -vF 'source ~/.n1/preamble.sh' <<<"$top" | sed -e '/^```$/d' -e 's/PR=\"<n>\"; SHA=\"<SHA>\"; PM=\"<prMode>\"/PR=\"\"; SHA=\"abc123\"; PM=\"'$pm'\"/')" 2>&1)
        if [ "$pm" = skip ]; then
            assert_eq "N1-696: prMode skip prints no pr-lookup:failed" "no" "$(grep -qF pr-lookup:failed <<<"$out" && echo yes || echo no)"
            assert_eq "N1-696: prMode skip behaves as no PR" "yes" "$(grep -qF 'pr:none' <<<"$out" && grep -qF 'skip-paths:deliver' <<<"$out" && echo yes || echo no)"
        else
            assert_eq "N1-696: PR-based run with a failing lookup still fails closed" "yes" "$(grep -qF pr-lookup:failed <<<"$out" && echo yes || echo no)"
        fi
    done
    rm -rf "$sd"
    # N1-533: exact merge_commit_sha match; gh stub applies --jq via jq over a fixture
    sd=$(mktemp -d)
    cat > "$sd/gh" <<'STUB'
#!/bin/bash
case "$*" in *commits/*) ;; *) exit 1 ;; esac
f=""; while [ $# -gt 0 ]; do [ "$1" = --jq ] && f="$2"; shift; done
jq -r "$f" "$FIXTURE"
STUB
    chmod +x "$sd/gh"
    local fx
    for fx in two nomatch empty; do
        case "$fx" in
            two) echo '[{"number":1,"merged_at":"x","merge_commit_sha":"def456"},{"number":2,"merged_at":"x","merge_commit_sha":"abc123"}]' > "$sd/f.json" ;;
            nomatch) echo '[{"number":1,"merged_at":"x","merge_commit_sha":"def456"}]' > "$sd/f.json" ;;
            empty) echo '[]' > "$sd/f.json" ;;
        esac
        out=$(FIXTURE="$sd/f.json" PATH="$sd:$PATH" bash -c "n1_delivery_action(){ echo execute; }; n1_delivery_skip(){ :; }
$(grep -vF 'source ~/.n1/preamble.sh' <<<"$top" | sed -e '/^```$/d' -e 's/PR=\"<n>\"; SHA=\"<SHA>\"; PM=\"<prMode>\"/PR=\"\"; SHA=\"abc123\"; PM=\"ready\"/')" 2>&1)
        case "$fx" in
            two) assert_eq "N1-533: exact merge commit PR chosen over an earlier merged PR" "yes" "$(grep -qx 'pr:2' <<<"$out" && ! grep -qF 'pr:1' <<<"$out" && echo yes || echo no)" ;;
            nomatch) assert_eq "N1-533: merged PRs without the exact merge commit fail closed" "yes" "$(grep -qF pr-lookup:nomatch <<<"$out" && grep -qF pr-lookup:failed <<<"$out" && grep -qx 'pr:none' <<<"$out" && echo yes || echo no)" ;;
            empty) assert_eq "N1-533: no merged PR stays pr:none without a lookup failure" "yes" "$(grep -qx 'pr:none' <<<"$out" && ! grep -qF pr-lookup: <<<"$out" && echo yes || echo no)" ;;
        esac
    done
    rm -rf "$sd"
    # N1-739: 04 after-deploy resume lookup uses the same exact merge-commit match
    local s4="$REPO_ROOT/skills/n1-finish/steps/04-close-ticket.md" cmd4 jq4
    cmd4=$(grep -o "gh api \"repos/{owner}/{repo}/commits/<SHA>/pulls\" --jq '[^']*'" "$s4" | head -1)
    jq4=$(sed "s/^.*--jq '//; s/'\$//; s/<SHA>/abc123/g" <<<"$cmd4")
    sd=$(mktemp -d)
    echo '[{"number":1,"merged_at":"x","merge_commit_sha":"def456"},{"number":2,"merged_at":"x","merge_commit_sha":"abc123"}]' > "$sd/f.json"
    assert_eq "N1-739: 04 resume lookup selects only the exact merge-commit PR" "2" "$(jq -r "$jq4" "$sd/f.json")"
    echo '[{"number":1,"merged_at":"x","merge_commit_sha":"def456"}]' > "$sd/f.json"
    assert_eq "N1-739: 04 resume lookup fails closed without an exact match" "" "$(jq -r "$jq4" "$sd/f.json")"
    assert_eq "N1-739: 04 text fails closed when the merged PR is unresolved" "yes" "$(grep -qF 'Could not resolve the merged PR; after-deploy actions not checked.' "$s4" && echo yes || echo no)"
    rm -rf "$sd"
    assert_eq "N1-533: step text documents pr-lookup:nomatch" "yes" \
        "$(grep -F -- '`pr-lookup:failed`' "$step" | grep -qF 'pr-lookup:nomatch' && echo yes || echo no)"
    assert_eq "fail-closed: entry snippet prints the PR number" "yes" \
        "$(grep -qF 'echo "pr:${PR:-none}"' <<<"$top" && echo yes || echo no)"
    assert_eq "fail-closed: pr-lookup:failed runs the runbook with ROWS=unknown and stops" "yes" \
        "$(grep -F -- '`pr-lookup:failed`' "$step" | grep -F 'Runbook branch steps 1 and 3 with `ROWS=unknown`' | grep -qF '**STOP.**' && echo yes || echo no)"
    assert_eq "fail-closed: repo-only fetch-failed keeps the ticket open" "yes" \
        "$(grep -F 'fetch-failed' <<<"$sk" | grep -qF 'ROWS=unknown' && echo yes || echo no)"
    assert_eq "fail-closed: runbook branch writes ROWS=unknown on a failed parse" "yes" \
        "$(grep -F 'fetch-failed' <<<"$rb" | grep -qF 'ROWS=unknown' && echo yes || echo no)"
    assert_eq "fail-closed: before walk fetch-failed uses ROWS=unknown" "yes" \
        "$(grep -F 'fetch-failed' <<<"$bw" | grep -qF 'ROWS=unknown' && echo yes || echo no)"
    local pl el
    pl=$(grep -n 'pr-lookup:failed. (N1-695' "$step" | cut -d: -f1)
    el=$(grep -n '^- .delivery:execute. →' "$step" | cut -d: -f1)
    assert_eq "fail-closed: lookup-failed rule precedes the routing lines" "yes" \
        "$([ -n "$pl" ] && [ -n "$el" ] && [ "$pl" -lt "$el" ] && echo yes || echo no)"
    assert_eq "runbook branch: passes the parsed rows and a keep-by-default first step" "yes" \
        "$(grep -qF 'n1_delivery_runbook "<ID>" "<SHA>" "<FIRST>" "$ROWS"' <<<"$rb" && echo yes || echo no)"
    assert_eq "N1-51: runbook branch never hard-codes a 0 reset" "0" \
        "$(grep -cF 'n1_delivery_runbook "<ID>" "<SHA>" 0 ' "$step" || true)"
    assert_eq "multi-step: both resume calls pass the rows" "2" \
        "$(grep -cF 'n1_delivery_runbook "<ID>" "<SHA>" <K> "$ROWS"' <<<"$ms" || true)"
    assert_eq "repo-only: Before rows go to § Runbook" "yes" \
        "$(grep -qF '§ Runbook with `ID=<ID>`' <<<"$sk" && echo yes || echo no)"
    assert_eq "repo-only: ticket stays open with Before rows" "yes" \
        "$(grep -qF 'Before-deploy actions pending for <ID>' <<<"$sk" && echo yes || echo no)"
    assert_eq "after-deploy: LATE walk skipped after the 03b walk" "yes" \
        "$(grep -F 'delivery:execute' "$ad" | grep -qF 'skip the `LATE=1` walk' && echo yes || echo no)"
}

test_wiring_queue_delivery() {
    local step="$REPO_ROOT/skills/n1-finish/steps/03b-ssh-deploy.md" qs xb
    qs=$(section "$step" '## Queue auto-delivery')
    xb=$(section "$step" '## Execute branch')
    assert_eq "queue wiring: entry calls the decision helper" "yes" \
        "$(grep -qF 'echo "queue-delivery:$(n1_delivery_queue_decide "$PR")"' "$step" && echo yes || echo no)"
    assert_eq "queue wiring: entry gate needs the queue id, a ticket ID and runbook" "yes" \
        "$(grep -qF '[ "$A" = runbook ] && [ -n "${N1_QUEUE_RUN_ID:-}" ] && [ -n "$ID" ]' "$step" && echo yes || echo no)"
    assert_eq "queue wiring: queue final PR key never gets the gate" "yes" \
        "$(grep -qF "case \"\$ID\" in ''|queue-*|*[!A-Za-z0-9_-]*) ID=\"\" ;; esac" "$step" && echo yes || echo no)"
    assert_eq "queue wiring: routing sends queue-delivery:execute to the section" "yes" \
        "$(grep -F '`queue-delivery:execute` → **Queue auto-delivery**' "$step" | grep -qF 'skip-paths:deliver' && echo yes || echo no)"
    assert_eq "queue wiring: section takes the lock" "yes" "$(grep -qF 'n1_delivery_lock_acquire' <<<"$qs" && echo yes || echo no)"
    assert_eq "queue wiring: lock timeout falls back to the runbook" "yes" \
        "$(grep -F 'lock:timeout' <<<"$qs" | grep -qF 'Runbook branch' && echo yes || echo no)"
    assert_eq "queue wiring: failure emits the event and goes to Step 6" "yes" \
        "$(grep -F 'verify-failed' <<<"$qs" | grep -qF 'go to Step 6' && echo yes || echo no)"
    assert_eq "queue wiring: event snippet uses the helper" "yes" \
        "$(grep -qF 'n1_delivery_queue_event "<ID>" "<reason>"' <<<"$qs" && echo yes || echo no)"
    assert_eq "queue wiring: section excludes the queue final PR" "yes" "$(grep -qF 'never the queue final PR path' <<<"$qs" && echo yes || echo no)"
    assert_eq "queue wiring: checkout removal releases the lock" "yes" \
        "$(grep -qF '[ -z "${N1_QUEUE_RUN_ID:-}" ] || n1_delivery_lock_release' <<<"$xb" && echo yes || echo no)"
    assert_eq "queue wiring: config table documents queueAutoApprove" "yes" \
        "$(grep -qF '| `.delivery.queueAutoApprove` | `false`' "$step" && echo yes || echo no)"
    assert_eq "queue wiring: architecture documents the decision helper" "yes" \
        "$(grep -qF 'n1_delivery_queue_decide' "$REPO_ROOT/references/architecture.md" && grep -qF 'delivery.queueAutoApprove' "$REPO_ROOT/references/architecture.md" && echo yes || echo no)"
    assert_eq "queue wiring: deployment-actions notes the queue gate" "yes" \
        "$(grep -qF 'n1_delivery_queue_decide' "$REPO_ROOT/references/deployment-actions.md" && echo yes || echo no)"
    local init="$REPO_ROOT/skills/n1-init/steps/09-finish-release.md" qb
    qb=$(sed -n '/Deploy queue children unattended (delivery.queueAutoApprove)?/,/^  ```$/p' "$init")
    assert_eq "init: asks about queueAutoApprove" "yes" "$([ -n "$qb" ] && echo yes || echo no)"
    assert_eq "init: queueAutoApprove options mark one Recommended" "1" "$(grep -c '(Recommended)' <<<"$qb" || true)"
    assert_eq "init: queueAutoApprove written only on Yes" "yes" "$(grep -qF '"queueAutoApprove": true' "$init" && echo yes || echo no)"
    assert_eq "init: reconfiguration shows queueAutoApprove" "yes" "$(grep -qF 'queueAutoApprove →' "$init" && echo yes || echo no)"
}

test_wiring
test_wiring_queue_delivery
test_wiring_multi_step
test_wiring_resume
test_wiring_before_rows
test_runbook_unknown_rows
test_wiring_covered
test_action
test_action_no_jq
test_auto_approve
test_auto_approve_no_jq
test_queue_auto
test_queue_auto_no_jq
test_queue_decide
test_delivery_lock
test_queue_delivery_event
test_skip
test_skip_no_jq
test_runbook_never_executes
test_multi_step_helpers
test_runbook_steps
test_delivery_resume
test_delivery_skipped
test_runbook_actions_order
test_covered
test_finish_line_set

echo "---"; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
