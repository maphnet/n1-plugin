#!/usr/bin/env bash
# N1-18/N1-754: n1-init sets up Jira through jc-mcp only and writes no type, operations, cloudId or versionMcp;
# README and architecture list jc-mcp as the default Jira MCP.
set -uo pipefail
cd "$(dirname "$0")/.."
FAIL=0
check() { # <label> <extended-regex> <file>
    if grep -qE "$2" "$3" 2>/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}
refute() { # <label> <extended-regex> <file>
    if grep -qE "$2" "$3" 2>/dev/null; then echo "FAIL: $1"; FAIL=1; else echo "PASS: $1"; fi
}
before() { # <label> <first-ERE> <second-ERE> <file>: first match of $2 is on an earlier line than first match of $3
    local a b
    a=$(grep -nE "$2" "$4" 2>/dev/null | head -1 | cut -d: -f1)
    b=$(grep -nE "$3" "$4" 2>/dev/null | head -1 | cut -d: -f1)
    if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}
D=skills/n1-init/steps/02-analyze-repo.md
T=skills/n1-init/steps/03-tracker.md

# Step 02: detection
check "02 detects jc-mcp by tool suffix" '__jcm_getIssue.*__jcm_createVersion' "$D"
check "02 skips the project-list probe for jc-mcp" 'jc-mcp has no project-list operation' "$D"

# Step 03: jc-mcp only (N1-754)
refute "03 has no Atlassian MCP branch" '^### If Jira via Atlassian MCP:$' "$T"
refute "03 has no YouTrack branch" 'mcp__youtrack__' "$T"
refute "03 calls no Atlassian MCP tool" 'mcp__plugin_atlassian_atlassian__' "$T"
refute "03 writes no tracker.type" '`tracker\.type`|"type": "(jira|youtrack|none)"' "$T"
refute "03 writes no cloudId" 'tracker\.cloudId|"cloudId"' "$T"
refute "02 detects no Atlassian or YouTrack MCP" 'plugin_atlassian_atlassian|mcp__youtrack__' "$D"
check "03 no-tracker writes mcp null" '`tracker\.mcp` to `null`' "$T"

# Step 03: jc-mcp flow and config
check "03 validates the key with jcm_listVersions" '__jcm_listVersions' "$T"
check "03 detects statuses via jcm_searchIssues" '__jcm_searchIssues' "$T"
check "03 detects transitions via jcm_getTransitions" '__jcm_getTransitions' "$T"
check "03 jc-mcp config sets mcp from the detected server" '"mcp": "<JCM_SERVER>"' "$T"
JCM_BLOCK=$(awk '/^Set config \(jc-mcp\):/{f=1; next} f && /^```$/{exit} f' "$T")
case "$JCM_BLOCK" in *'"mcp": "<JCM_SERVER>"'*) echo "PASS: 03 jc-mcp config block extracted";; *) echo "FAIL: 03 jc-mcp config block extracted"; FAIL=1;; esac
case "$JCM_BLOCK" in *'"operations"'*) echo "FAIL: 03 jc-mcp config writes no operations key (N1-749)"; FAIL=1;; *) echo "PASS: 03 jc-mcp config writes no operations key (N1-749)";; esac
case "$JCM_BLOCK" in *'"type"'*|*'"versionMcp"'*|*'"cloudId"'*) echo "FAIL: 03 jc-mcp config writes no type/versionMcp/cloudId (N1-754)"; FAIL=1;; *) echo "PASS: 03 jc-mcp config writes no type/versionMcp/cloudId (N1-754)";; esac
check "03 jc-mcp config points at the lib/config.sh defaults" 'No `type`, `operations`, `cloudId` or `versionMcp` keys: `lib/config.sh` resolves every jc-mcp operation' "$T"

# Docs: jc-mcp default, Atlassian alternative
R=README.md
A=references/architecture.md
check "README requirements name jc-mcp as the default" 'Jira \(jc-mcp, default, or the Atlassian MCP\)' "$R"
before "README tracker table lists jc-mcp first" '^\| Jira \| jc-mcp .*\| Supported \(default\) \|$' '^\| Jira \| `plugin_atlassian_atlassian` \| Supported \(alternative\) \|$' "$R"
check "README says existing Atlassian configs keep working" 'Existing Atlassian MCP configs keep working' "$R"
before "architecture presets list jc-mcp first" '^\| Jira \(jc-mcp, default\) \|' '^\| Jira \(Atlassian MCP, alternative\) \|' "$A"
refute "architecture drops the stale jira-velosity example" 'jira-velosity' "$A"

P=skills/n1-init/steps/01-prerequisites.md
refute "01 has no Operation Gap Check (N1-754)" '^### Operation Gap Check' "$P"
check "01 keeps the Post-Deploy Verification Gap Check" '^### Post-Deploy Verification Gap Check' "$P"
refute "01 reads no tracker type, operations or versionMcp" 'tracker\.(type|operations|versionMcp|cloudId)' "$P"
check "01 summary prints the server name" 'Tracker: <tracker\.mcp> \(<tracker\.projectKey>\) \| None' "$P"
refute "09 gates on no tracker.type" 'tracker\.type|versionMcp' skills/n1-init/steps/09-finish-release.md
refute "n1-init text names no YouTrack (N1-758)" '[Yy]ou[Tt]rack' skills/n1-init/SKILL.md
refute "15 names no YouTrack (N1-758)" '[Yy]ou[Tt]rack' skills/n1-init/steps/15-confirm.md
refute "02 names no YouTrack or Atlassian MCP (N1-758)" '[Yy]ou[Tt]rack|Atlassian MCP' "$D"

exit "$FAIL"
