#!/usr/bin/env bash
# N1-540: one shared ticket-tagging rule (prefix, Service line, service label); every create site points at it.
set -uo pipefail
cd "$(dirname "$0")/.."
FAIL=0
R=references/ticket-tagging.md

check() { # <label> <extended-regex> <file>
    if grep -qE -- "$2" "$3" 2>/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}
lacks() { # <label> <extended-regex> <file>
    if grep -qE -- "$2" "$3" 2>/dev/null; then echo "FAIL: $1"; FAIL=1; else echo "PASS: $1"; fi
}

check "reference has § Resolve" '^## § Resolve$' "$R"
check "reference has § Label after create" '^## § Label after create$' "$R"
check "summary prefix rule" '`<TAGGING_SERVICE> [|] <title>`' "$R"
check "no double prefix" 'already starts with `<TAGGING_SERVICE> [|]`' "$R"
check "Service line" '\*\*Service:\*\* <TAGGING_SERVICE>' "$R"
check "no label when tagging disabled" '\[ "\$TAGGING_ENABLED" = true \] [|][|] TAGGING_LABEL=' "$R"
check "label via update add op" '"labels":\[\{"add":"<TAGGING_LABEL>"\}\]' "$R"
check "never fields.labels" 'Never pass labels under `fields`' "$R"
check "jc-mcp only" 'starts with `jcm_`' "$R"
check "ok:false is a failure" '`ok:false`' "$R"
check "label failure warns" 'Warning: Could not label <KEY> with <TAGGING_LABEL>' "$R"
check "label failure never blocks" 'No retry, no rollback, never block' "$R"
check "YouTrack explicit skip" 'Service label skipped: YouTrack has no label operation' "$R"
check "creation only, adopted never labeled" 'adopted ticket.*never re-tagged or labeled' "$R"
check "version-server jc-mcp creates are labeled" 'mcp__<VERSION_MCP>__jcm_editIssue' "$R"
check "Rovo own-op creates get no label" 'created through the tracker.s own op.*no label' "$R"
check "ticket-scope points at the reference" 'ticket-tagging\.md` § Resolve' references/ticket-scope.md
check "ticket-scope points at label step" '§ Label after create' references/ticket-scope.md

# Sanitizer: evaluate the exact TAGGING_LABEL line from the reference.
expr=$(sed -n 's/^TAGGING_LABEL=//p' "$R")
for pair in 'My Service|my-service' '  A  B |a-b' '!!!|' 'Svc_1|svc_1' 'Tailnet-ACL|tailnet-acl'; do
    TAGGING_SERVICE=${pair%%|*}; want=${pair#*|}; got=
    [ -n "$expr" ] && eval "got=$expr"
    if [ -n "$expr" ] && [ "$got" = "$want" ]; then
        echo "PASS: label '$TAGGING_SERVICE' -> '$want'"
    else
        echo "FAIL: label '$TAGGING_SERVICE' -> '$got' (want '$want')"; FAIL=1
    fi
done

# N1-548: n1_tag_is_service_label (lib/config.sh) must use the same pipeline as the reference.
pipe=$(sed -n 's/^TAGGING_LABEL=$(printf .%s. "$TAGGING_SERVICE" \(.*\))$/\1/p' "$R")
if [ -n "$pipe" ] && grep -qF -- "$pipe" lib/config.sh; then echo "PASS: helper label pipeline matches reference"
else echo "FAIL: helper label pipeline differs from reference ('$pipe')"; FAIL=1; fi
(
    source lib/config.sh; c=$(mktemp); trap 'rm -f "$c"' EXIT
    for pair in 'My Service|my-service' '  A  B |a-b' 'Svc_1|svc_1' 'Tailnet-ACL|tailnet-acl'; do
        printf '{"ticketTagging":{"enabled":true,"service":"%s"}}' "${pair%%|*}" > "$c"
        if n1_tag_is_service_label "${pair#*|}" "$c"; then echo "PASS: helper '${pair%%|*}' == '${pair#*|}'"
        else echo "FAIL: helper '${pair%%|*}' != '${pair#*|}'"; exit 1; fi
    done
) || FAIL=1

# N1-639: n1_tag_label prints the sanitized service, empty when tagging is disabled.
(
    source lib/config.sh; c=$(mktemp); trap 'rm -f "$c"' EXIT
    printf '{"ticketTagging":{"enabled":true,"service":"My Service"}}' > "$c"
    [ "$(n1_tag_label "$c")" = my-service ] || { echo "FAIL: n1_tag_label enabled"; exit 1; }
    printf '{"ticketTagging":{"enabled":false,"service":"My Service"}}' > "$c"
    [ -z "$(n1_tag_label "$c")" ] || { echo "FAIL: n1_tag_label disabled"; exit 1; }
    echo "PASS: n1_tag_label sanitizes and honors enabled"
) || FAIL=1

# N1-765: § Resolve TARGET_REPO selects the config of the repo the ticket's work lives in; never the current one for another repo.
check "Resolve has TARGET_REPO input" "^TARGET_REPO='" "$R"
check "Resolve never falls back to the current service" 'Never fall back to the current project' "$R"
check "header names the other-repo exception" 'work lives in another repo' "$R"
block=$(awk '/^## § Resolve$/{r=1} r && /^```bash$/{b=1; next} b && /^```$/{exit} b' "$R" | grep -v 'preamble\.sh' | grep -v "^TARGET_REPO=")
RT=$(mktemp -d)
mkdir -p "$RT/.n1/cur" "$RT/.n1/app-ui" "$RT/.n1/orch"
printf '{"ticketTagging":{"enabled":true,"service":"Assistant"}}' > "$RT/.n1/cur/config.json"
printf '{"ticketTagging":{"enabled":true,"service":"app-ui"}}' > "$RT/.n1/app-ui/config.json"
printf '{"repoPath":"/x"}' > "$RT/.n1/orch/config.json"
mkdir -p "$RT/.n1/off"; printf '{"ticketTagging":{"enabled":false,"service":"Off"}}' > "$RT/.n1/off/config.json"
resolve() { # <target> -> "<service>|<label>"
    (
        export HOME="$RT"; source lib/config.sh
        n1_home() { printf '%s\n' "$RT/.n1/cur"; }
        n1_config_file() { printf '%s\n' "$RT/.n1/cur/config.json"; }
        TARGET_REPO=$1; out=$(eval "$block" 2>/dev/null)
        printf '%s|%s' "$(sed -n 's/^TAGGING_SERVICE=//p' <<< "$out")" "$(sed -n 's/^TAGGING_LABEL=//p' <<< "$out")"
    )
}
for pair in '=Assistant|assistant' 'cur=Assistant|assistant' 'app-ui=app-ui|app-ui' 'orch=|' 'missing=|' '../cur=|' '..=|' '.=|' 'off=Off|'; do
    target=${pair%%=*}; want=${pair#*=}; got=$(resolve "$target")
    if [ -n "$block" ] && [ "$got" = "$want" ]; then echo "PASS: Resolve TARGET_REPO='$target' -> '$want'"
    else echo "FAIL: Resolve TARGET_REPO='$target' -> '$got' (want '$want')"; FAIL=1; fi
done
rm -rf "$RT"

# N1-765: callers that know a per-ticket repo pass it as TARGET_REPO.
W=skills/n1-refine/steps/03-write.md
check "03-write Actions list shows the child repo" '`C<n> <child type>: <summary>`.*\[repo: <slug>\]' "$W"
check "03-write Step 3c resolves with the child repo" 'Resolve with `TARGET_REPO`.*\[repo: <slug>\]' "$W"
check "03-write labels with that child's label" "that child's \`TAGGING_LABEL\`" "$W"
L=skills/n1-refine/steps/02-loop.md
check "02-loop PROPOSED child carries a repo" 'relatedProjects\.projects\[\]\.slug' "$L"
check "02-loop Actions question shows the repo" '\[repo: <slug>\]' "$L"
F=references/freeform-ticket-filing.md
check "freeform F1 records each ticket's repo" '\*\*F1\*\*.*~/\.n1/<slug>' "$F"
check "freeform F2 resolves with the ticket repo" '\*\*F2\*\*.*Resolve with `TARGET_REPO`' "$F"

# Create site: n1-ticket.
f=skills/n1-ticket/steps/02-create.md
check "$f resolves via ticket-tagging" 'ticket-tagging\.md` § Resolve' "$f"
check "$f labels via ticket-tagging" 'ticket-tagging\.md` § Label after create' "$f"
lacks "$f has no inline tagging block" 'TAGGING_ENABLED=' "$f"

# Create sites: n1-start (investigation follow-up, brain-dump), n1-refine children.
for f in skills/n1-start/steps/investigation-deliverable.md skills/n1-start/steps/ticket.md skills/n1-refine/steps/03-write.md; do
    check "$f resolves via ticket-tagging" 'ticket-tagging\.md` § Resolve' "$f"
    check "$f labels via ticket-tagging" '§ Label after create' "$f"
done
lacks "investigation has no vague tagging line" 'Apply ticketTagging rules' skills/n1-start/steps/investigation-deliverable.md

# Create sites run by tail-worker: follow-up filing, n1-finish telemetry follow-up.
F=references/followup-filing.md
for f in "$F" skills/n1-finish/steps/05-telemetry-followup.md; do
    check "$f resolves via ticket-tagging" 'ticket-tagging\.md` § Resolve' "$f"
    check "$f labels via ticket-tagging" 'ticket-tagging\.md` § Label after create' "$f"
done
check "follow-up reconcile accepts plain or tagged summary" 'summary equals the title or the tagged summary' "$F"
check "follow-up markers keep the plain title" 'markers and the duplicate-check `TEXT` keep the plain title' "$F"
check "follow-up label never changes the marker" 'never changes the line.s marker' "$F"
check "follow-up adopted key is never labeled" 'adopted key is never labeled' "$F"
check "follow-up labels before the marker rewrite" 'first apply .*Label after create.* Then rewrite the line as `- \[<KEY> unlinked\]' "$F"
check "missing editTicket warns" 'tracker\.operations\.editTicket is not configured' "$R"
check "collision note makes no guard claim" 'Nothing refuses this collision' "$R"
lacks "no queue-guard claim" 'refuse a tag equal' "$R"
lacks "no silent skip on missing editTicket" 'skip silently' "$R"

# Agent audit: no agent creates tickets directly; tail-worker files through followup-filing.
if grep -qE 'createIssue|create_issue|createJiraIssue|CREATE_ISSUE_OP|CREATE_OP' agents/*.md 2>/dev/null; then
    echo "FAIL: an agent file names a create op directly"; FAIL=1
else
    echo "PASS: no agent file names a create op directly"
fi
check "tail-worker files follow-ups via followup-filing" 'followup-filing\.md` § File' agents/tail-worker.md

# N1-706: readiness label written by n1-refine on an existing ticket.
check "reference has § Readiness label" '^## § Readiness label$' "$R"
check "readiness yes adds n1-ready, removes n1-not-ready and need-refine in one update" '"labels":\[\{"add":"n1-ready"\},\{"remove":"n1-not-ready"\},\{"remove":"need-refine"\}\]' "$R"
check "readiness no adds n1-not-ready, removes n1-ready and need-refine in one update" '"labels":\[\{"add":"n1-not-ready"\},\{"remove":"n1-ready"\},\{"remove":"need-refine"\}\]' "$R"
check "scope names readiness and need-refine as the existing-ticket label writes" 'only N1 label writes to an existing ticket' "$R"
check "groom need-refine add literal" '"labels":\[\{"add":"need-refine"\}\]' "$R"
check "need-refine is reserved" '`need-refine`.*reserved' "$R"
check "architecture names need-refine" 'need-refine' references/architecture.md
check "readiness intro names the simple-exit write" 'simple-ticket exit' "$R"
lacks "readiness intro no longer says only after the description Write" 'only after its description Write succeeded' "$R"
check "readiness label means verdict at last refine" 'verdict at the last refine' "$R"
check "readiness YouTrack skip warns once per run" 'Readiness label skipped: YouTrack has no label operation.*once per run' "$R"
check "readiness no jc-mcp edit op warns once per run" 'Readiness label skipped: no jc-mcp edit operation.*once per run' "$R"
check "readiness routes Rovo via version server" 'Readiness.*mcp__<VERSION_MCP>__jcm_editIssue|mcp__<VERSION_MCP>__jcm_editIssue.*readiness' "$R"
check "readiness label names are reserved" 'reserved: never use either as a queue tag or service name' "$R"
check "architecture names the readiness label" 'n1-ready' references/architecture.md

# Docs describe the label and point at the rule.
for f in README.md references/architecture.md; do
    check "$f points at ticket-tagging.md" 'references/ticket-tagging\.md' "$f"
    check "$f mentions the service label" 'service label' "$f"
    check "$f names the other-repo exception" 'work lives in another repo' "$f"
done

exit $FAIL
