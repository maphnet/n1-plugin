#!/usr/bin/env bash
# N1-755: agents/ and references/ name only jc-mcp tools: no YouTrack, cloudId or Atlassian MCP text,
# no tracker.type/operations/cloudId/versionMcp reads, no tracker op placeholders.
set -uo pipefail
cd "$(dirname "$0")/.."
FAIL=0
refute() { # <label> <extended-regex>, case-insensitive, over agents/ and references/
    local hits; hits=$(grep -rnEi -- "$2" agents references 2>/dev/null)
    if [ -z "$hits" ]; then echo "PASS: $1"; else echo "FAIL: $1"; printf '%s\n' "$hits" | head -5; FAIL=1; fi
}
refute "no YouTrack text" 'youtrack'
refute "no cloudId text" 'cloud_?id'
refute "no Atlassian MCP text" 'atlassian|createJiraIssue|\bRovo\b'
refute "no tracker.type/operations/cloudId/versionMcp reads" 'tracker\.(type|operations|cloudId|versionMcp)\b'
refute "no versionMcp text" 'versionMcp|VERSION_MCP'
refute "no tracker op placeholders" '<(SEARCH|LINK|LINKS|COMMENT|CREATE|CREATE_ISSUE|EDIT|READ|MOVE|TRANS)_OP>|__<operations\.(readTicket|editTicket|getIssueLinks|getComments)>'
exit $FAIL
