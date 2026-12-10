#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/frontmatter.sh"
# n1_append_key_decision <overview_path> <decision_text>
# Appends a bullet entry to the ## Key Decisions section of an overview file.
#
# Behavior:
#   - If ## Key Decisions is found and contains "(none yet)", replaces that line
#     with "- <decision_text>"
#   - If ## Key Decisions is found without "(none yet)", appends "- <decision_text>"
#     after the last content line of the section (before the next ## heading or EOF)
#   - If ## Key Decisions is absent, creates the section before ## Escalations
#     (or at EOF if ## Escalations is also absent)
# No deduplication — entries are event-style.
n1_append_key_decision() {
    local file="$1" text="$2"

    [ -f "$file" ] || return 1
    [ -n "$text" ] || return 1
    n1_has_nul "$file" && { echo "ERROR: NUL bytes in $file" >&2; return 1; }

    local tmp; tmp=$(mktemp "${file}.XXXXXX")
    N1_KD_ENTRY="- ${text}" awk '
    BEGIN {
        entry = ENVIRON["N1_KD_ENTRY"]
        found_section = 0
        in_section    = 0
        replaced_none = 0
        section_end   = -1
        n              = 0
    }

    {
        lines[n] = $0
        n++
    }

    END {
        # Locate the ## Key Decisions section
        sec_start = -1
        sec_end   = -1
        for (i = 0; i < n; i++) {
            if (lines[i] ~ /^## Key Decisions[[:space:]]*$/) {
                sec_start = i
                continue
            }
            if (sec_start >= 0 && sec_end < 0 && i > sec_start && lines[i] ~ /^## /) {
                sec_end = i
                break
            }
        }
        if (sec_start >= 0 && sec_end < 0) sec_end = n  # section runs to EOF

        if (sec_start >= 0) {
            # Check for "(none yet)" placeholder
            none_idx = -1
            for (i = sec_start + 1; i < sec_end; i++) {
                if (index(lines[i], "(none yet)") > 0) {
                    none_idx = i
                    break
                }
            }
            if (none_idx >= 0) {
                # Replace placeholder line
                for (i = 0; i < n; i++) {
                    if (i == none_idx) print entry
                    else print lines[i]
                }
            } else {
                # Append after last non-blank line in section (before sec_end)
                last_content = sec_start  # fallback: right after heading
                for (i = sec_start + 1; i < sec_end; i++) {
                    if (lines[i] !~ /^[[:space:]]*$/) last_content = i
                }
                insert_after = (last_content > sec_start) ? last_content : sec_start
                for (i = 0; i < n; i++) {
                    print lines[i]
                    if (i == insert_after) print entry
                }
            }
        } else {
            # Section absent — find ## Escalations or use EOF
            esc_idx = -1
            for (i = 0; i < n; i++) {
                if (lines[i] ~ /^## Escalations[[:space:]]*$/) {
                    esc_idx = i
                    break
                }
            }
            if (esc_idx >= 0) {
                # Insert new section before ## Escalations
                for (i = 0; i < esc_idx; i++) print lines[i]
                print ""
                print "## Key Decisions"
                print entry
                print ""
                for (i = esc_idx; i < n; i++) print lines[i]
            } else {
                # Append at EOF
                for (i = 0; i < n; i++) print lines[i]
                print ""
                print "## Key Decisions"
                print entry
            }
        }
    }
    ' "$file" > "$tmp" && mv "$tmp" "$file" || { rm -f "$tmp"; false; }
}

# n1_append_escalation <overview_path> <line>
# Inserts <line> (written verbatim) after the last content line of the ## Escalations
# section, before the next ## heading; creates the section at EOF when absent.
# A plain `>>` lands after a later ## Decision Ledger, where the queue runner never reads it.
n1_append_escalation() {
    local file="$1" line="$2"

    [ -f "$file" ] || return 1
    [ -n "$line" ] || return 1
    n1_has_nul "$file" && { echo "ERROR: NUL bytes in $file" >&2; return 1; }

    local tmp; tmp=$(mktemp "${file}.XXXXXX")
    N1_ESC_ENTRY="$line" awk '
    { lines[n++] = $0 }
    END {
        entry = ENVIRON["N1_ESC_ENTRY"]
        sec = -1; last = -1
        for (i = 0; i < n; i++) {
            if (sec < 0) { if (lines[i] ~ /^## Escalations[[:space:]]*$/) { sec = i; last = i } continue }
            if (lines[i] ~ /^## /) break
            if (lines[i] !~ /^[[:space:]]*$/) last = i
        }
        if (sec < 0) {
            for (i = 0; i < n; i++) print lines[i]
            print ""; print "## Escalations"; print entry
        } else {
            for (i = 0; i < n; i++) { print lines[i]; if (i == last) print entry }
        }
    }
    ' "$file" > "$tmp" && mv "$tmp" "$file" || { rm -f "$tmp"; false; }
}

# n1_extract_sections <file> <heading_regex>...
# Prints each ## or ### section whose heading text matches one of the regexes (case-insensitive ERE),
# including nested lower-level headings, up to the next heading of the same or higher level.
n1_extract_sections() {
    local file="$1"; shift
    [ -f "$file" ] || return 0
    local pattern
    pattern=$(printf '%s|' "$@"); pattern="${pattern%|}"
    awk -v pat="$pattern" '
        function level(line) { match(line, /^#+/); return RLENGTH }
        /^#{2,3} / {
            text=$0; sub(/^#+[[:space:]]*/, "", text)
            if (printing && level($0) <= plevel) { printing=0; if (last != "") print ""; last="" }
            if (!printing && tolower(text) ~ tolower(pat)) { printing=1; plevel=level($0); print; last=$0; next }
        }
        printing { print; last=$0 }
        END { if (printing && last != "") print "" }
    ' "$file"
}

# _n1_title_words — stdin → unique lowercase [a-z0-9] words of length >= 3, one per line (C-sorted).
_n1_title_words() {
    { LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C grep -oE '[a-z0-9]{3,}' || true; } | LC_ALL=C sort -u
}

# n1_memory_stored_words <memory_dir> — title words of the stored ticket (empty when none).
n1_memory_stored_words() {
    local dir="${1%/}" stored
    if [ -s "$dir/ticket.md" ]; then
        # CR-2: compare against the stored **Title:** line only; the body inflates the hit rate.
        stored=$({ grep -m1 '^\*\*Title:\*\*' "$dir/ticket.md" || true; } | _n1_title_words)
        [ -n "$stored" ] || stored=$(_n1_title_words < "$dir/ticket.md")
    else
        stored=$({ grep -m1 '^# ' "$dir/overview.md" || true; } | _n1_title_words)
    fi
    printf '%s' "$stored"
}

# n1_memory_title_mismatch <memory_dir> <fresh_title>
# Ticket-ID reuse predicate (NP-235, N1-56). rc 0 (stale) when <memory_dir>/overview.md exists and
# fewer than 50% of <fresh_title>'s words (3+ chars) appear in the stored ticket.md **Title:** line (fallback: whole ticket.md,
# overview H1). rc 1 otherwise, including any empty/missing input (fail open to "related").
# Read-only; the title is data only (printf into the word extractor, never evaluated).
n1_memory_title_mismatch() {
    local dir="${1%/}" fresh="${2:-}" ov fwords stored total hits
    ov="$dir/overview.md"
    [ -f "$ov" ] || return 1
    fwords=$(printf '%s\n' "$fresh" | _n1_title_words)
    [ -n "$fwords" ] || return 1
    stored=$(n1_memory_stored_words "$dir")
    [ -n "$stored" ] || return 1
    total=$(printf '%s\n' "$fwords" | wc -l)
    hits=$(LC_ALL=C comm -12 <(printf '%s\n' "$fwords") <(printf '%s\n' "$stored") | wc -l)
    # ponytail: containment >= 0.5 against the title line (was 0.6 against the whole ticket.md; calibrated on 16 N1 tickets) (0 self false-archives, some unrelated
    # pairs kept as related = safe direction); tune this ratio if reuse detection misfires.
    [ $(( hits * 10 )) -ge $(( total * 5 )) ] && return 1
    return 0
}

# _n1_created_epoch <value> — epoch seconds of an ISO-8601 instant (tracker `created`, N1-733); prints nothing for
# any other value. Regex first (untrusted text; date -d alone accepts words like "tomorrow"), then GNU date -d.
# Epochs absorb offset/precision differences between calls (+0300 vs Z), so a retitle never reads as "differs".
_n1_created_epoch() {
    local v="${1:-}" re='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+(Z|[+-][0-9]{2}:?[0-9]{2})?$'
    [[ "$v" =~ $re ]] || return 0
    date -d "$v" +%s 2>/dev/null || true
}

# n1_memory_reuse_check <memory_dir> <fresh_title> [<fresh_created>]
# Ticket-ID reuse guard (NP-235). At any overview.md `step` (N1-56: a reused key's old run may stop at
# finish or investigation-deliverable), when n1_memory_title_mismatch says the stored memory belongs to
# a different ticket, moves the dir to <dir>-old (then -old-2 .. -old-50, never overwriting) and prints
# the new path. N1-733: when <fresh_created> is passed (even empty), archiving also needs overview.md
# ticket_created and <fresh_created> to both parse and differ as epochs; a missing or unparsable side keeps
# the memory (a retitled live ticket keeps its created), except legacy memory (no stored ticket_created) at a
# finished step, which falls back to the title-only decision. With a matching title and no stored ticket_created,
# a valid <fresh_created> is backfilled. Omitting the arg keeps the title-only check. Prints nothing and leaves
# memory untouched otherwise, including any empty/missing input (fail open to "related"). Returns non-zero only if mv fails.
n1_memory_reuse_check() {
    local dir="${1%/}" fresh="${2:-}" gate=0 stored="" fe="" se="" n target
    if [ $# -ge 3 ]; then
        gate=1; fe=$(_n1_created_epoch "${3:-}")
        stored=$(n1_read_frontmatter "$dir/overview.md" ticket_created 2>/dev/null || true)
        se=$(_n1_created_epoch "$stored")
    fi
    if ! n1_memory_title_mismatch "$dir" "$fresh"; then
        if [ "$gate" = 1 ] && [ -f "$dir/overview.md" ] && [ -z "$stored" ] && [ -n "$fe" ] \
            && [ -n "$(printf '%s\n' "$fresh" | _n1_title_words)" ] \
            && [ -n "$(n1_memory_stored_words "$dir")" ]; then
            n1_write_frontmatter "$dir/overview.md" ticket_created "$3" >/dev/null 2>&1 || true
        fi
        return 0
    fi
    if [ "$gate" = 1 ]; then
        # Legacy memory (no ticket_created) of a finished run: title-only decision (N1-56 reused key)
        local st; st=$(n1_read_frontmatter "$dir/overview.md" step 2>/dev/null || true)
        if [ -z "$stored" ] && case "$st" in done|finish|investigation-deliverable) true;; *) false;; esac; then :
        else { [ -n "$fe" ] && [ -n "$se" ] && [ "$fe" != "$se" ]; } || return 0; fi
    fi
    for n in $(seq 1 50); do
        target="${dir}-old"; [ "$n" -gt 1 ] && target="${target}-${n}"
        [ -e "$target" ] && continue
        mv "$dir" "$target" || return 1
        printf '%s\n' "$target"
        return 0
    done
    echo "n1_memory_reuse_check: ${dir}-old .. -old-50 all taken; leaving $dir untouched" >&2
    return 0
}

# n1_memory_stale_state <memory_dir> <branch> <fresh_title>
# Read-only stale-key probe (N1-56) for queue intake and n1-start resume. Prints:
#   memory  - <memory_dir>/overview.md exists and n1_memory_title_mismatch says it is another ticket's
#   branch  - no overview.md, <branch> non-empty, and refs/heads/<branch> or refs/remotes/origin/<branch>
#             exists in the current directory's repo (no fetch)
#   nothing - otherwise; matching memory is a real resume, so its branch is never flagged
# Always returns 0. Never moves, renames or writes anything.
n1_memory_stale_state() {
    local dir="${1%/}" branch="${2:-}" fresh="${3:-}"
    if [ -f "$dir/overview.md" ]; then
        if n1_memory_title_mismatch "$dir" "$fresh"; then echo memory; fi
        return 0
    fi
    [ -n "$branch" ] || return 0
    if git show-ref --verify --quiet "refs/heads/$branch" 2>/dev/null \
        || git show-ref --verify --quiet "refs/remotes/origin/$branch" 2>/dev/null; then
        echo branch
    fi
    return 0
}

# n1_archive_stale_branch <branch> <suffix>
# NP-235 CR-1: after n1_memory_reuse_check archives memory for a reused ticket ID, the stale
# working branch/worktree left over from the finished run must not be reused by the new ticket.
# Mirrors the memory archive: rename only, never delete.
#   - Worktree with <branch> checked out (per `git worktree list --porcelain`): moved to
#     <path><suffix>. Move failure -> warn to stderr, return 1 (branch is left untouched).
#   - Branch <branch> exists: renamed to <branch><suffix> (`git branch -m`, never -M).
#     Target name already taken -> warn to stderr, return 1.
#   - Neither exists -> no-op, return 0.
# Prints the new branch name on success.
n1_archive_stale_branch() {
    local branch="$1" suffix="$2"
    [ -n "$branch" ] && [ -n "$suffix" ] || return 0

    local wt_path="" cur_path=""
    while IFS= read -r line; do
        case "$line" in
            "worktree "*) cur_path="${line#worktree }" ;;
            "branch refs/heads/$branch") wt_path="$cur_path" ;;
        esac
    done < <(git worktree list --porcelain 2>/dev/null || true)

    if git show-ref --verify --quiet "refs/heads/${branch}${suffix}"; then
        echo "n1_archive_stale_branch: target branch ${branch}${suffix} already exists; leaving $branch intact" >&2
        return 1
    fi
    if [ -n "$wt_path" ] && ! git worktree move "$wt_path" "${wt_path}${suffix}" 2>/dev/null; then
        echo "n1_archive_stale_branch: failed to move worktree $wt_path to ${wt_path}${suffix}" >&2
        return 1
    fi

    git show-ref --verify --quiet "refs/heads/$branch" || return 0

    if ! git branch -m "$branch" "${branch}${suffix}" 2>/dev/null; then
        [ -n "$wt_path" ] && git worktree move "${wt_path}${suffix}" "$wt_path" 2>/dev/null
        echo "n1_archive_stale_branch: failed to rename branch $branch to ${branch}${suffix}" >&2
        return 1
    fi
    printf '%s\n' "${branch}${suffix}"
}
