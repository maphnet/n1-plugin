#!/usr/bin/env bash
# N1-755/N1-758: skills/, agents/, references/, lib/ and hooks/ name only jc-mcp tools: no YouTrack, cloudId,
# Atlassian MCP tool names or Rovo text, no tracker.type/operations/cloudId/versionMcp reads, no tracker op placeholders.
# Bare "Atlassian" and ATLASSIAN_URL stay allowed (jc-mcp is an Atlassian client); tests/, README and CHANGELOG are not scanned.
set -uo pipefail
cd "$(dirname "$0")/.."
FAIL=0
DIRS=(skills agents references lib hooks)
refute() { # <label> <extended-regex>, case-insensitive, over DIRS
    local hits; hits=$(grep -rnEi -- "$2" "${DIRS[@]}" 2>/dev/null)
    if [ -z "$hits" ]; then echo "PASS: $1"; else echo "FAIL: $1"; printf '%s\n' "$hits" | head -5; FAIL=1; fi
}
refute "no YouTrack text" 'youtrack'
refute "no cloudId text" 'cloud_?id'
refute "no Atlassian MCP tool names" 'getAccessibleAtlassianResources|getJiraIssue|createJiraIssue|searchJiraIssuesUsingJql|editJiraIssue|transitionJiraIssue|addCommentToJiraIssue'
refute "no Atlassian MCP or Rovo text" 'Atlassian MCP|\bRovo\b'
refute "no tracker.type/operations/cloudId/versionMcp reads" 'tracker\.(type|operations|cloudId|versionMcp)\b'
refute "no versionMcp text" 'versionMcp|VERSION_MCP'
refute "no tracker op placeholders" '<(SEARCH|LINK|LINKS|COMMENT|CREATE|CREATE_ISSUE|EDIT|READ|MOVE|TRANS)_OP>|__<operations\.(readTicket|editTicket|getIssueLinks|getComments)>'
exit $FAIL
