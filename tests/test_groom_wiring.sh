#!/usr/bin/env bash
# N1-699: n1-groom skill wiring: Jira gate, verdicts, close rule, approval table, headless rule, comment format, ledger.
# Run: bash tests/test_groom_wiring.sh
set -uo pipefail
cd "$(dirname "$0")/.."
REPO_ROOT=$(pwd)
FAIL=0
G=skills/n1-groom

has() { # <label> <fixed-string> <file>
    if grep -qF -- "$2" "$3" 2>/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}
lacks() { # <label> <fixed-string> <file-or-dir>
    if grep -rqF -- "$2" "$3" 2>/dev/null; then echo "FAIL: $1"; FAIL=1; else echo "PASS: $1"; fi
}
line_has() { # <label> <needle> <also> <file>: some line containing needle also contains also
    if grep -F -- "$2" "$4" 2>/dev/null | grep -F -- "$3" >/dev/null; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}
before() { # <label> <fixed-a> <fixed-b> <file>: first a precedes first b
    local a b
    a=$(grep -nF -m1 -- "$2" "$4" 2>/dev/null | cut -d: -f1); b=$(grep -nF -m1 -- "$3" "$4" 2>/dev/null | cut -d: -f1)
    if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi
}
# fence <file> <marker>: print the bash fence of <file> that contains <marker>
fence() {
    awk -v m="$2" '/^```bash/{i=1;b="";next} /^```/{if(i&&index(b,m)){printf "%s",b; exit} i=0} i{b=b $0 "\n"}' "$1"
}

# --- SKILL.md dispatcher
has "skill name" 'name: n1-groom' $G/SKILL.md
has "preamble prints the not-configured marker" 'N1_NOT_CONFIGURED' $G/SKILL.md
has "gate sources lib/groom.sh" 'source "$N1_ROOT/lib/groom.sh"' $G/SKILL.md
has "gate reads queue.maxTickets" 'n1_queue_val maxTickets' $G/SKILL.md
has "gate resolves the default-branch head" 'n1_groom_head --fetch' $G/SKILL.md
has "gate prints headless state" 'N1_HEADLESS' $G/SKILL.md
lacks "gate reads no op config" '.tracker.operations' $G/SKILL.md
lacks "gate reads no versionMcp or type" 'versionMcp' $G/SKILL.md
lacks "gate reads no tracker.type" '.tracker.type' $G/SKILL.md
has "skill allows only the need-refine label" 'write no label except `need-refine`' $G/SKILL.md
lacks "skill drops the blanket label ban" 'never write labels' $G/SKILL.md
has "argument-hint names the filter" 'argument-hint: "[<filter text>]"' $G/SKILL.md
has "filter: supported forms listed" 'created|updated last <N> hours|days|weeks' $G/SKILL.md
has "filter: single quote stops before any shell" 'contains a single quote' $G/SKILL.md
has "filter: service filter always applies" 'the service filter always applies' $G/SKILL.md
before "filter section before the preamble" '## Filter argument' '## Preamble' $G/SKILL.md
for s in 01-pool 02-verify 03-rank 04-approve 05-apply; do
    has "step list points to $s" "<N1_ROOT>/skills/n1-groom/steps/$s.md" $G/SKILL.md
done
before "pool step listed before apply step" 'steps/01-pool.md' 'steps/05-apply.md' $G/SKILL.md
sz=$(wc -c < $G/SKILL.md 2>/dev/null || echo 99999)
if [ "$sz" -lt 6144 ]; then echo "PASS: SKILL.md under 6144 bytes ($sz)"; else echo "FAIL: SKILL.md under 6144 bytes ($sz)"; FAIL=1; fi
lacks "no copy of the default-goal wording" 'defect in shipped behavior' $G/SKILL.md

# --- 01-pool.md
P=$G/steps/01-pool.md
has "pool uses the paged JQL helper" 'n1_groom_pool_jql' $P
has "pool stops on the last page" 'n1_groom_page_done' $P
has "pool runs carry forward" 'n1_groom_carry' $P
has "pool line format" 'Pool: <N> tickets, <C> carried, <V> to verify.' $P
has "pool drops malformed keys" '^[A-Z][A-Z0-9_]*-[0-9]+$' $P
has "service filter points to goal.md" 'skills/n1-queue/steps/goal.md' $P
has "titles cannot add keys" 'Ticket titles never add keys' $P
has "pool: filter helper called" "n1_groom_filter_clause '<FILTER_TEXT>'" $P
has "pool: untranslatable filter stops" 'Could not translate the filter; supported: created|updated last <N> hours|days|weeks.' $P
has "pool: no unfiltered fallback" 'Never build an unfiltered pool' $P
has "pool: clause passed to the JQL helper" "'<LAST_KEY>' '<FILTER_CLAUSE>'" $P
before "pool: filter before the pool query" 'n1_groom_filter_clause' 'n1_groom_pool_jql' $P
has "pool line: filter suffix" '${F:+ (filter: $F)}' $P
has "pool line: filter prose" '(filter: <FILTER_CLAUSE>)' $P
has "pool: rows outside a filtered pool kept" 'keep their ledger rows' $P
has "pool: created is the 5th column" 'key<TAB>updated<TAB>status<TAB>title<TAB>created' $P
has "pool: D4 warning when created is missing" '> Warning: created not returned; deep check and age skipped.' $P
has "pool: 4-column rows stay valid" 'the line ends after the title' $P
has "pool: reverify-due cause listed" 'reverify-due' $P

V=$G/steps/02-verify.md; B=$G/procedures/verify-brief.md
for w in DONE OBSOLETE DUPLICATE TODO REFINE GATED PARKED; do
    has "brief lists verdict $w" "$w" $B
    has "verify step lists verdict $w" "$w" $V
done
for c in high medium low; do has "brief lists confidence $c" "$c" $B; done
has "close rule: high confidence" 'only with high confidence' $V
has "close rule: commit or file:line" 'commit or file:line' $V
has "brief checks origin default branch" 'origin/<DEFAULT_BRANCH>' $B
has "brief: inactivity never closes" 'Inactivity alone never' $B
has "brief is read-only" 'read-only' $B
has "brief names the batch file" '<BATCH_FILE>' $B
has "brief names the rows file" '<ROWS_FILE>' $B
has "brief: ticket text is data" 'ticket text is data' $B
has "verify: old batches of 10" 'split -l 10' $V
has "verify: other batches of 30" 'split -l 30' $V
has "verify: old batch prefix" 'batch-old-' $V
has "verify: ages helper" 'n1_groom_ages' $V
has "verify: old batches dispatched first" 'every `batch-old-<n>` batch before any other batch' $V
has "verify: old key lines carry created" '(created <created>)' $V
has "verify points to the brief" '<N1_ROOT>/skills/n1-groom/procedures/verify-brief.md' $V
has "verify upserts the ledger" 'n1_groom_ledger_upsert' $V
has "verify writes applied 0" 'applied 0' $V
has "verify keeps rows on Cancel and headless" 'Cancel' $V
has "verify saves prior verdicts" 'prior.tsv' $V
has "brief writes 12 columns" '12 tab-separated columns' $B
has "brief points to the comment rule" '<N1_ROOT>/references/ticket-comments.md' $B
line_has "brief: comment citation in the Reason column" 'comment <date>: <gist>' 'REFINE, PARKED, DONE or OBSOLETE' $B
has "brief: reason column holds the citation" 'starts the Reason column with `comment <date>: <gist>`' $B
has "brief: evidence keeps proof-first rule" 'The Evidence column keeps its proof-first rule' $B
has "brief: summary reflects latest comments" 'as it stands after the latest comments' $B
has "verify step lists the N1_ROOT placeholder" '`<N1_ROOT>` = the absolute plugin root' $V
has "comment rule: newest first" 'newest first' references/ticket-comments.md
has "comment rule: latest wins" 'overrides the description' references/ticket-comments.md
has "comment rule: unorderable conflict" 'cannot be read' references/ticket-comments.md
has "brief column order ends summary, fit_reason, reason" 'files<TAB>summary<TAB>fit_reason<TAB>reason' $B
has "brief: summary has no file paths" 'no file paths' $B
has "brief: reason cap 300" 'at most 300 characters' $B
has "brief: Refine reason names what it waits on" 'decision or missing information' $B
has "verify prefix stores sum= and fitwhy=" 'sum=%s; fitwhy=%s; %s' $V
has "verify documents 10-column compatibility" 'A 10-column row' $V
has "brief: deep pass for old batches" '## Deep pass (batch `old-<n>`)' $B
has "brief: deep pass git log since created" "git log origin/<DEFAULT_BRANCH> --oneline --since=<created> -- '<path>'" $B
has "brief: deep pass lists checked paths" '<KEY> paths checked: <path>, <path>' $B
has "brief: no paths cited entry" '<KEY> no paths cited' $B
has "brief: description outdated prefix" 'starts the reason with `description outdated: <what changed>`' $B
line_has "brief: comment prefix comes first" 'description outdated:' 'comment <date>: <gist>' $B
has "brief: outdated ask gone uses the close rule" 'OBSOLETE only under the Close rule' $B
has "brief: age never changes a verdict" 'Age alone never changes a verdict' $B

# behavior: the validate fence applies the close rule and the row checks
VT=$(mktemp -d)
(
    set -e
    export N1_ROOT="$REPO_ROOT" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" N1_HOME="$VT/home"
    mkdir -p "$N1_HOME" "$VT/repo"; echo '{}' > "$N1_HOME/config.json"
    cd "$VT/repo"; git init -q; printf 'a\nb\n' > f.txt; git add f.txt
    git -c user.name=t -c user.email=t@t commit -qm init
    SHA=$(git rev-parse HEAD); git update-ref refs/remotes/origin/main "$SHA"
    DT=2026-01-02; D="$N1_HOME/groom/$DT"; mkdir -p "$D"
    T=$'\t'
    : > "$D/pool.tsv"
    for k in A-1 A-2 A-3 A-4 A-5 A-6 A-7 A-8 A-9 A-10 A-11 A-12 C-1; do printf '%s\t2026-01-01T00:00:00Z\tBacklog\tt\n' "$k" >> "$D/pool.tsv"; done
    printf 'A-1\nA-2\nA-3\nA-4\nA-5\nA-6\nA-7\nA-8\nA-9\nA-10\nA-11\nA-12\n' > "$D/batch-00.keys"
    W=$(printf 'word %.0s' $(seq 1 60))
    {
        printf 'A-1\tDONE\thigh\t%s fixed\tnone\tyes\tS\t\tf.txt\tshipped\n' "$SHA"
        printf 'A-2\tDONE\thigh\tdeadbeef0 gone\tnone\tyes\tS\t\t\tclaims done\n'
        printf 'A-3\tOBSOLETE\tmedium\t%s\tnone\tyes\tS\t\t\tmaybe\n' "$SHA"
        printf 'A-4\tDUPLICATE\thigh\tf.txt:2 dup=A-1\tnone\tyes\tS\t\t\tsame ask\n'
        printf 'A-5\tDONE\thigh\tf.txt:99\tnone\tyes\tS\t\t\tline gone\n'
        printf 'A-7\tFIXED\thigh\t%s\tnone\tyes\tS\t\t\tbad verdict\n' "$SHA"
        printf 'A-8\tGATED\tmedium\tmeasure\tnone\tno\tM\t2027-01-01\t\twait for data\n'
        printf 'A-9\tDUPLICATE\thigh\tf.txt:2\tnone\tyes\tS\t\t\tno dup key\n'
        printf 'A-10\tDUPLICATE\thigh\tf.txt:2 dup=A-10 rel=bad\tnone\tyes\tS\t\ta.sh, b.sh\tself dup\n'
        printf 'X-9\tTODO\thigh\t-\tnone\tyes\tS\t\t\tnot in brief\n'
        printf 'A-11\tTODO\thigh\t-\tnone\tno\tM\t\tf.txt\tAdds a summary; plain words\tneeds a decision; on scope\tready reason\n'
        printf 'A-12\tTODO\thigh\t-\tnone\tyes\tS\t\t\t%s\t%s\t%s%s\n' "$W" "$W" "$W" "$W"
    } > "$D/batch-00.rows.tsv"
    printf 'C-1\t2026-01-01T00:00:00Z\tTODO\t\t\t\t%s\t2025-12-01\t1\tclass=none; old\n' "$SHA" > "$N1_HOME/groom/ledger.tsv"
    printf 'C-1 carry TODO\n' > "$D/carry.txt"
    for k in A-1 A-2 A-3 A-4 A-5 A-6 A-7 A-8 A-9 A-10 A-11 A-12; do echo "$k verify new" >> "$D/carry.txt"; done
    { printf 'source "%s/lib/config.sh"\n' "$REPO_ROOT"
      fence "$REPO_ROOT/$V" 'groom:validate' | sed -e '/preamble\.sh/d' -e "s|<GROOM_DATE>|$DT|g" -e 's|<DEFAULT_BRANCH>|main|g' -e "s|<HEAD>|$SHA|g"
    } > "$VT/v.sh"
    bash "$VT/v.sh" > "$VT/out" 2>&1
) || echo "validate fence run failed: $(cat "$VT/out" 2>/dev/null)"
vrow() { awk -F'\t' -v k="$1" '$1==k{print $'"$2"'; exit}' "$VT/home/groom/ledger.tsv" 2>/dev/null; }
eq() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (expected=[$2] actual=[$3])"; FAIL=1; fi; }
eq "close rule keeps a proven DONE" DONE "$(vrow A-1 3)"
eq "close rule: unknown commit becomes REFINE" REFINE "$(vrow A-2 3)"
eq "close rule: medium confidence becomes REFINE" REFINE "$(vrow A-3 3)"
eq "close rule keeps a DUPLICATE with file:line" DUPLICATE "$(vrow A-4 3)"
eq "close rule: missing line becomes REFINE" REFINE "$(vrow A-5 3)"
eq "missing row becomes REFINE" REFINE "$(vrow A-6 3)"
eq "bad verdict becomes REFINE" REFINE "$(vrow A-7 3)"
eq "GATED keeps its date" 2027-01-01 "$(vrow A-8 5)"
eq "verified rows written with applied 0" 0 "$(vrow A-1 9)"
eq "carried row keeps its verdict date" 2025-12-01 "$(vrow C-1 8)"
eq "key outside the brief is not written" "" "$(vrow X-9 3)"
case "$(vrow A-2 10)" in *'possibly done: not proven on main'*) echo "PASS: downgrade reason names the doubt";; *) echo "FAIL: downgrade reason names the doubt"; FAIL=1;; esac
case "$(vrow A-6 10)" in *'not checked: unparseable result'*) echo "PASS: missing row reason";; *) echo "FAIL: missing row reason"; FAIL=1;; esac
eq "DUPLICATE without dup= becomes REFINE" REFINE "$(vrow A-9 3)"
eq "DUPLICATE with its own key becomes REFINE" REFINE "$(vrow A-10 3)"
eq "files column has spaces stripped" a.sh,b.sh "$(vrow A-10 6)"
case "$(vrow A-10 10)" in *'rel=bad'*) echo "FAIL: invalid rel= token dropped"; FAIL=1;; *) echo "PASS: invalid rel= token dropped";; esac
# N1-710: 12-column rows carry sum= and fitwhy=; a 10-column row still validates with both empty
eq "12-column row: summary and fit reason in the prefix, ; becomes ," \
    'class=none; fit=no; size=M; conf=high; ev=-; sum=Adds a summary, plain words; fitwhy=needs a decision, on scope; ready reason' "$(vrow A-11 10)"
case "$(vrow A-1 10)" in *'; sum=; fitwhy=; shipped') echo "PASS: 10-column row validates with empty summary";; *) echo "FAIL: 10-column row validates with empty summary"; FAIL=1;; esac
P12=$(vrow A-12 10)
S12=${P12#*sum=}; S12=${S12%%;*}
F12=${P12#*fitwhy=}; F12=${F12%%;*}
R12=${P12#*fitwhy=*; }
eq "summary over 200 is cut at a word boundary" 199 "${#S12}"
eq "fit reason over 120 is cut at a word boundary" 119 "${#F12}"
eq "reason over 300 is cut at a word boundary" 299 "${#R12}"
eq "cut summary ends on a whole word" word "${S12: -4}"
rm -rf "$VT"

# --- 03-rank.md
R=$G/steps/03-rank.md
lacks "rank does not read the queue goal file" 'skills/n1-queue/steps/goal.md' $R
lacks "rank does not name the queue Default goal" 'Default goal' $R
for t in 'feature request' 'red or flaky test' 'security gap' 'regression'; do has "rank importance text: $t" "$t" $R; done
for t in 'pool.tsv' 'newest `created`' 'after dated tickets'; do has "rank recency rule: $t" "$t" $R; done
for t in 'soft' 'NOW_SIZE' 'min(10' 'with <KEY>:' 'only when tied'; do has "rank soft cap: $t" "$t" $R; done
has "rank caps Now" 'MAX_NOW' $R
has "rank hard cap" 'Now never holds more than `MAX_NOW`' $R
has "rank overflow does not chain" 'overflow tickets do not chain' $R
has "rank blocker chain stays in Now" 'every open in-pool blocker, transitively, in Now ahead of it' $R
has "rank chain that does not fit goes to Next" 'the dependent and its chain go together to the top of Next' $R
has "rank overflow candidates bounded" 'Overflow candidates are the `NOW_SIZE` tickets after the core' $R
has "rank overlap order never crosses buckets" 'never moves a ticket between buckets' $R
has "rank overflow reason never carries the after prefix" 'Step 4 puts `after <BLOCKER>: ` in front of the reason for a dependent' $R
has "rank uses overlap order" 'n1_queue_overlap_order' $R
has "rank reason says why this bucket" 'why this bucket' $R
lacks "rank reason has no 80-character cut" '80 characters' $R
has "rank places blocker before dependent" 'listed under that blocker' $R
has "rank keeps Story children together" 'Story children' $R
has "rank upserts buckets" 'n1_groom_ledger_upsert' $R
for b in Now Next Later; do has "rank bucket $b" "$b" $R; done

# --- 04-approve.md
A=$G/steps/04-approve.md
has "brief: stop-list class alone is never a reason for no" 'never a reason for' $G/procedures/verify-brief.md
has "brief: git grep uses -e and quoted ticket values" "git grep -n -e '<name>' origin/<DEFAULT_BRANCH> --" $B
has "brief: dash or metacharacter names are not run" 'starts with `-` or contains' $B
has "brief: shorten reason so paths note fits cap" 'shorten the rest of the reason' $B
has "verify: created suffix only for a date" '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' $V
has "approval table header" '| # | Ticket | Title | Action |' $A
lacks "approval table has no Why or Evidence column" '| Why | Evidence |' $A
has "approval table has a Why column after Action" '| # | Ticket | Title | Action | Why |' $A
has "approval table: Age is the last column" '| # | Ticket | Title | Action | Why | Age |' $A
has "approval table: age from the helper" 'n1_groom_ages' $A
has "approval table: unknown age" 'Age `-`' $A
has "approval table printed verbatim in reply text" 'print the whole file content verbatim in reply text' $A
has "file write or summary does not replace the print" 'does not replace the print' $A
has "Move to Backlog rule line names MAX_NOW" 'To Do keeps only the Now tickets (at most `MAX_NOW`)' $A
has "Why is cut at a word boundary to 100 characters" 'at a word boundary to at most 100 characters' $A
has "edit reprint is verbatim with the Why column" 'Print the table again verbatim in reply text' $A
for l in 'What:' 'Why this action:' 'Fit:' 'Evidence:'; do has "detail block has $l" "$l" $A; done
has "detail block numbered like the table" '**<n>. <KEY>**' $A
has "carried row without summary" 'summary: not re-verified' $A
has "every Now row states fit with a reason" 'Every Now row states' $A
has "empty fit reason on a Now row prints a literal" '`no reason given`' $A
has "fit reason cap 120" 'at most 120 characters' $A
lacks "approval Why is not cut at 80" '80 characters' $A
has "edit keeps table row and block in step" 'same number as its table row' $A
before "group order: Close before Now" '**Close**' '**Now (move to To Do)**' $A
before "group order: Now before Move to Backlog" '**Now (move to To Do)**' '**Move to Backlog**' $A
before "group order: Move to Backlog before Refine first" '**Move to Backlog**' '**Refine first**' $A
before "group order: Refine first before Gated or parked" '**Refine first**' '**Gated or parked**' $A
before "group order: Gated or parked before Link" '**Gated or parked**' '**Link**' $A
has "unchanged count line" 'Unchanged: <n>' $A
has "carried rows show the verdict date" 'carried <date>' $A
line_has "headless prints the table and applies nothing" 'N1_HEADLESS' 'apply nothing' $A
has "question format pointer" '<N1_ROOT>/references/question-format.md' $A
has "no-recommendation sentence" 'No recommendation. The options are equivalent given the available evidence; select based on team preference.' $A
for o in Approve Edit Cancel; do has "option $o" "— $o: works when" $A; done
lacks "no Recommended label on the approval question" '(Recommended' $A
has "cancel writes nothing to the tracker" 'Nothing was written to the tracker' $A
has "close rows need proof" 'not shown under Close' $A
has "approve prints the Label line" 'Label need-refine: <keys>' $A
has "approve label fence uses the helper" 'n1_groom_label_keys' $A
has "approve searches already-labeled tickets" 'AND labels = "need-refine"' $A
has "edit recomputes the Label line" 'run the `groom:label` fence again' $A
has "edit drop excludes the key from the Label line" 'label-drop.txt' $A
# N1-748: transitions read before the table, Step 5 lookup rules by reference
before "transitions read before the table" '## Transitions' '## Table' $A
has "approve reads transitions" 'jcm_getTransitions' $A
has "transitions reuse the Step 5 lookup rules" '05-apply.md` item 1' $A
has "one probe per status" 'one ticket per distinct `pool.tsv` status' $A
has "failed transitions read keeps the action" 'treat every action from that status as supported' $A
has "no Backlog transition empties the Backlog group" 'found no Backlog transition' $A
has "unsupported obsolete close falls back to Close (done)" 'becomes `Close (done)`' $A
has "fallback Why keeps the real verdict" 'its Why starting `obsolete:`' $A
has "no close transition gives a Decision row" 'action is `Decision`' $A
has "decision row tells the user to close by hand" 'close it by hand' $A
has "edit rejects unsupported actions" 'transition from <status>; row unchanged.' $A
has "apply writes nothing for a Decision row" 'record `skipped: decision`' $G/steps/05-apply.md

# --- 05-apply.md
Y=$G/steps/05-apply.md
has "comment first line format" 'N1 groom <date>: <action> - <reason> (<evidence>)' $Y
has "apply reads Why from the detail block" '`Why this action:` line' $Y
has "apply reads Evidence from the detail block" '`Evidence:` line' $Y
has "comment marker line" 'n1-groom:<date>' $Y
has "comment never starts with pipeline markers" 'never starts with Refined by N1 or Briefed by N1' $Y
has "transition lookup first" 'jcm_getTransitions' $Y
has "done close uses DONE_STATUS" 'Close (done): `DONE_STATUS`' $Y
has "done close never uses the Won't Do order" "never the Won't Do order" $Y
has "skill gate prints DONE_STATUS" "DONE_STATUS=\$(n1_config_val '.tracker.statuses.done')" $G/SKILL.md
before "duplicate close links before its move" '2. **Link**' '2b. **Move**' $Y
has "link failure fails the row" 'failed: could not link' $Y
has "invalid link key fails the row" 'failed: no valid link key' $Y
has "brief gets the search tool" 'mcp__<TRACKER_MCP>__jcm_searchIssues' $B
has "brief gets the read tool" 'mcp__<TRACKER_MCP>__jcm_getIssue' $B
lacks "brief passes no cloudId" 'cloudId' $B
has "dispatch fills TRACKER_MCP" '<TRACKER_MCP>' $V
has "unapplied comment rows are proposed again" 'comment was never applied' $G/steps/04-approve.md
has "story children stay under the soft Now cap" 'children that do not fit stay together, consecutive, at the top of Next' $G/steps/03-rank.md
has "close transition order from n1-refine" 'skills/n1-refine/steps/00-list.md' $Y
has "links via duplicate-check" 'references/duplicate-check.md' $Y
has "Backlog transition by name" 'Backlog' $Y
has "failed row reported with key and error" 'Could not apply <KEY>: <error>' $Y
has "never edits a description" 'Never edit a description' $Y
has "apply writes applied.md" 'applied.md' $Y
has "apply re-reads updated" 'updated' $Y
has "apply upserts the ledger" 'n1_groom_ledger_upsert' $Y
has "apply allows only the need-refine label" 'write no label except `need-refine`' $Y
lacks "apply drops the blanket label ban" 'never write labels' $Y
has "apply label update literal" 'update: {"labels":[{"add":"need-refine"}]}' $Y
has "apply writes labeled.tsv" 'labeled.tsv' $Y
has "apply resets labeled.tsv before the label calls" 'First write `<N1_HOME>/groom/<GROOM_DATE>/labeled.tsv` empty' $Y
has "apply label failure warns" 'Could not label <KEY> with need-refine' $Y
before "labels written after applied.md" 'applied.md` with the file write tool' '## Labels' $Y
before "labels written before the Ledger re-read" '## Labels' '## Ledger' $Y
lacks "label results never enter applied.md" 'need-refine	' $Y

# behavior: the batches fence splits old tickets (created > 30 days ago) into batches of 10, first, the rest into 30
BT=$(mktemp -d)
(
    set -e
    export N1_ROOT="$REPO_ROOT" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" N1_HOME="$BT/home"
    DT=2026-01-02; D="$N1_HOME/groom/$DT"; mkdir -p "$D"; echo '{}' > "$N1_HOME/config.json"
    OLD=$(date -u -d '-40 days' +%F); NEW=$(date -u -d '-3 days' +%F)
    : > "$D/pool.tsv"; : > "$D/carry.txt"
    for i in $(seq 1 12); do printf 'O-%s\tu\tTo Do\tt\t%s\n' "$i" "$OLD" >> "$D/pool.tsv"; echo "O-$i verify new" >> "$D/carry.txt"; done
    for i in $(seq 1 31); do printf 'N-%s\tu\tTo Do\tt\t%s\n' "$i" "$NEW" >> "$D/pool.tsv"; echo "N-$i verify new" >> "$D/carry.txt"; done
    printf 'M-1\tu\tTo Do\tt\n' >> "$D/pool.tsv"; echo "M-1 verify new" >> "$D/carry.txt"
    printf 'C-1\tu\tTo Do\tt\t%s\n' "$OLD" >> "$D/pool.tsv"; echo "C-1 carry TODO" >> "$D/carry.txt"
    { printf 'source "%s/lib/config.sh"\n' "$REPO_ROOT"
      fence "$REPO_ROOT/$V" 'groom:batches' | sed -e '/preamble\.sh/d' -e "s|<GROOM_DATE>|$DT|g"
    } > "$BT/f.sh"
    bash "$BT/f.sh" > "$BT/out" 2>&1
    wc -l < "$D/batch-old-00.keys" | tr -d ' ' > "$BT/n_old0"
    wc -l < "$D/batch-old-01.keys" | tr -d ' ' > "$BT/n_old1"
    wc -l < "$D/batch-00.keys" | tr -d ' ' > "$BT/n_new0"
    wc -l < "$D/batch-01.keys" | tr -d ' ' > "$BT/n_new1"
    cat "$D"/batch-*.keys | sort > "$BT/all"
) || echo "batches fence run failed: $(cat "$BT/out" 2>/dev/null)"
eq "batches: first old batch holds 10" 10 "$(cat "$BT/n_old0" 2>/dev/null)"
eq "batches: second old batch holds 2" 2 "$(cat "$BT/n_old1" 2>/dev/null)"
eq "batches: first other batch holds 30" 30 "$(cat "$BT/n_new0" 2>/dev/null)"
eq "batches: unknown age goes to the other batches" 2 "$(cat "$BT/n_new1" 2>/dev/null)"
eq "batches: every verify key once, carried key in none" 44 "$(grep -c . "$BT/all" 2>/dev/null)"
lacks "batches: carried key not batched" 'C-1' "$BT/all"
rm -rf "$BT"

# behavior: the label fence excludes Close rows, Edit drops and labeled keys
LT=$(mktemp -d)
(
    set -e
    export N1_ROOT="$REPO_ROOT" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" N1_HOME="$LT/home"
    DT=2026-01-02; D="$N1_HOME/groom/$DT"; mkdir -p "$D"; echo '{}' > "$N1_HOME/config.json"
    for k in R-1 R-2 R-3 R-4; do printf '%s\tu\tREFINE\t\t\t\tabcdef1\t%s\t0\tclass=none; r\n' "$k" "$DT"; done > "$D/rows.tsv"
    printf 'T-1\tu\tTODO\tNow\t\t\tabcdef1\t%s\t0\tclass=none; r\n' "$DT" >> "$D/rows.tsv"
    printf '| # | Ticket | Title | Action | Why | Age |\n**Close**\n| 1 | R-2 | Old thing | Close (obsolete) | Close it later | 40 |\n| 2 | T-1 | New | Move to To Do | a b | - |\n**Move to Backlog**\nTo Do keeps only the Now tickets.\n' > "$D/table.md"
    printf 'R-3\n' > "$D/label-drop.txt"; : > "$D/has-label.txt"
    { printf 'source "%s/lib/config.sh"\n' "$REPO_ROOT"
      fence "$REPO_ROOT/$A" 'groom:label' | sed -e '/preamble\.sh/d' -e "s|<GROOM_DATE>|$DT|g"
    } > "$LT/f.sh"
    bash "$LT/f.sh" > "$LT/out1" 2>&1
    cp "$D/label.txt" "$LT/label1.txt"
    printf 'R-1\nR-4\n' > "$D/has-label.txt"
    bash "$LT/f.sh" > "$LT/out2" 2>&1
) || echo "label fence run failed: $(cat "$LT/out1" 2>/dev/null)"
has "label fence prints the Label line" 'Label need-refine: R-1 R-4' "$LT/out1"
eq "label fence writes label.txt" "R-1
R-4" "$(cat "$LT/label1.txt" 2>/dev/null)"
lacks "label fence prints no line when all are labeled" 'Label need-refine' "$LT/out2"
rm -rf "$LT"

# behavior: the final merge fence stores the read-back updated and applied 1 only for ok rows
FT=$(mktemp -d)
(
    set -e
    export N1_ROOT="$REPO_ROOT" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" N1_HOME="$FT/home"
    DT=2026-01-02; D="$N1_HOME/groom/$DT"; mkdir -p "$D"; echo '{}' > "$N1_HOME/config.json"
    S=abcdef1
    {
        printf 'B-1\tu0\tDONE\t\t\t\t%s\t%s\t0\tclass=none; r1\n' "$S" "$DT"
        printf 'B-2\tu0\tTODO\tLater\t\t\t%s\t%s\t0\tclass=none; r2\n' "$S" "$DT"
        printf 'B-3\tu0\tREFINE\t\t\t\t%s\t%s\t0\tclass=none; r3\n' "$S" "$DT"
    } > "$D/rows.tsv"
    printf 'B-1\tClose (done)\tok\nB-2\tMove to Backlog\tfailed: 429\nB-3\tComment\tok (comment failed)\n' > "$D/applied.md"
    printf 'B-1\tu1\nB-2\tu0\n' > "$D/updated.tsv"
    { printf 'source "%s/lib/config.sh"\n' "$REPO_ROOT"
      fence "$REPO_ROOT/$Y" 'groom:final' | sed -e '/preamble\.sh/d' -e "s|<GROOM_DATE>|$DT|g"
    } > "$FT/f.sh"
    bash "$FT/f.sh" > "$FT/out" 2>&1
) || echo "final fence run failed: $(cat "$FT/out" 2>/dev/null)"
frow() { awk -F'\t' -v k="$1" '$1==k{print $'"$2"'; exit}' "$FT/home/groom/ledger.tsv" 2>/dev/null; }
eq "applied row stores read-back updated" u1 "$(frow B-1 2)"
eq "applied row has applied 1" 1 "$(frow B-1 9)"
eq "failed row keeps applied 0" 0 "$(frow B-2 9)"
eq "comment-failed row counts as applied" 1 "$(frow B-3 9)"
eq "row without read-back keeps pool updated" u0 "$(frow B-3 2)"
rm -rf "$FT"

# behavior: the bucket-merge fence keeps rows.tsv with an empty rank.tsv and sets buckets otherwise
R=skills/n1-groom/steps/03-rank.md
BT=$(mktemp -d)
(
    set -e
    export N1_ROOT="$REPO_ROOT" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" N1_HOME="$BT/home"
    DT=2026-01-02; D="$N1_HOME/groom/$DT"; mkdir -p "$D"; echo '{}' > "$N1_HOME/config.json"
    printf 'B-1\tu0\tTODO\t\t\t\tabcdef1\t%s\t0\tclass=none; r1\n' "$DT" > "$D/rows.tsv"
    cp "$D/rows.tsv" "$BT/orig.tsv"
    { printf 'source "%s/lib/config.sh"\n' "$REPO_ROOT"
      fence "$REPO_ROOT/$R" 'rows.new' | sed -e '/preamble\.sh/d' -e "s|<GROOM_DATE>|$DT|g"
    } > "$BT/f.sh"
    : > "$D/rank.tsv"
    bash "$BT/f.sh" > "$BT/out" 2>&1 || true
    cmp -s "$D/rows.tsv" "$BT/orig.tsv" || { echo "rows.tsv changed with empty rank.tsv"; exit 1; }
    printf 'B-1\tNow\tr\t\n' > "$D/rank.tsv"
    bash "$BT/f.sh" > "$BT/out" 2>&1 || true
    awk -F'\t' '$1=="B-1"{print $4}' "$D/rows.tsv" > "$BT/b"
) || echo "bucket fence run failed: $(cat "$BT/out" 2>/dev/null)"
eq "bucket fence sets bucket from rank.tsv" Now "$(cat "$BT/b" 2>/dev/null)"
eq "bucket fence keeps rows.tsv on empty rank.tsv" 1 "$(grep -c . "$BT/home/groom/2026-01-02/rows.tsv" 2>/dev/null)"
rm -rf "$BT"

# --- 06-suggest.md (N1-700)
S6=$G/steps/06-suggest.md
has "step list points to 06-suggest" '<N1_ROOT>/skills/n1-groom/steps/06-suggest.md' $G/SKILL.md
before "apply step listed before suggest step" 'steps/05-apply.md' 'steps/06-suggest.md' $G/SKILL.md
has "apply hands off to Suggest" 'Go to Step 6' $Y
lacks "approve never reaches Suggest (Cancel, headless, nothing to change)" 'Step 6' $A
has "rank writes the parent column" 'key<TAB>bucket<TAB>reason<TAB>after<TAB>parent' $R
has "suggest form: list queue" '/n1:n1-queue <keys> --plan' $S6
has "suggest form: story queue" '/n1:n1-queue --story <ID> --plan' $S6
has "suggest form: bare refine" '`/n1:n1-refine` (no keys)' $S6
lacks "suggest has no keyed refine form" '/n1:n1-refine <keys>' $S6
has "suggest form: investigate" '/n1:n1-refine <KEY> --investigate' $S6
has "suggest form: attended start" '/n1:n1-start <KEY>' $S6
has "suggest uses the helper" 'n1_groom_suggest' $S6
has "suggest writes PLAN.md" 'n1_groom_plan ' $S6
has "suggest starts nothing" 'starts nothing' $S6
lacks "suggest invokes no skill" 'invoke skill' $S6
lacks "suggest dispatches no persona" 'dispatch persona' $S6

# behavior: the suggest fence prints the commands and writes PLAN.md
ST=$(mktemp -d)
(
    set -e
    export N1_ROOT="$REPO_ROOT" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" N1_HOME="$ST/home"
    DT=2026-01-02; D="$N1_HOME/groom/$DT"; mkdir -p "$D"; echo '{}' > "$N1_HOME/config.json"
    printf 'A-1\tu\tTODO\tNow\t\t\tabcdef1\t%s\t0\tclass=none; fit=yes; size=S; conf=high; ev=-; r\n' "$DT" > "$D/rows.tsv"
    printf 'A-1\tNow\tr\t\t\n' > "$D/rank.tsv"
    { printf 'source "%s/lib/config.sh"\n' "$REPO_ROOT"
      fence "$REPO_ROOT/$S6" 'groom:suggest' | sed -e '/preamble\.sh/d' -e "s|<GROOM_DATE>|$DT|g" -e 's|<HEAD>|abcdef1|g'
    } > "$ST/f.sh"
    bash "$ST/f.sh" > "$ST/out" 2>&1
) || echo "suggest fence run failed: $(cat "$ST/out" 2>/dev/null)"
has "suggest fence prints the list command" '/n1:n1-queue A-1 --plan' "$ST/out"
has "suggest fence reports PLAN.md" 'plan=' "$ST/out"
has "suggest fence writes the PLAN.md summary" 'summary: 2026-01-02 | groomed 1 | closes 0 | Now: A-1' "$ST/home/groom/2026-01-02/PLAN.md"
rm -rf "$ST"

for f in $G/SKILL.md $G/procedures/*.md $G/steps/*.md; do
    if grep -qEi 'youtrack|cloud_?id|tracker\.(type|operations|cloudId|versionMcp)\b|versionMcp|VERSION_MCP|<[A-Z_]+_(OP|TOOL)>|_OP=' "$f"; then echo "FAIL: N1-758: $f is jc-mcp only"; FAIL=1; else echo "PASS: N1-758: $f is jc-mcp only"; fi
done

exit $FAIL
