#!/usr/bin/env bash
# Fail-closed pre-push scope gate for Codex fix commits (N1-405). Prints one status line, exits 0; never pushes.
# Usage: bash scripts/codex-push-gate.sh START_FILE ALLOWED_FILE [PATCH_FILE [ci-exact|"" [trim]]]
# CI paths and .env.example pass as exact allowed.txt paths only with 4th arg ci-exact, set by callers that re-review the fix (n1_review_fix_scope); otherwise they are blocked.
# push:none = no change since START; push:ok = every changed path is allowed (safe to push); push:blocked paths=<space-separated, percent-encoded list>.
# With PATCH_FILE, a blocked fix is saved there (git diff --binary START HEAD, mode 600; not saved when a SECDENY path matched) and the
# branch is reset --keep to START: the status line gains " reset=<old tip>" plus " patch=<PATCH_FILE>" when saved, or " kept=<tip>" if not safe, including when any file (ignored or not), directory or symlink sits untracked at any changed path, allowed or blocked (reset --keep would overwrite ignored files; N1-671, N1-718).
# 5th arg trim (n1_review_fix_scope only, N1-605): with no secret path, a clean tree and no untracked file at a changed path, START..HEAD is rewritten into one commit
# without the blocked paths (-C <tip>), the patch holds only those paths, and the status gains " trimmed=<old tip>"; a re-run of
# this gate must then pass, otherwise the whole-range reset above applies.
# Bare gate-unavailable (printed above with no patch or reset): the callers reset via n1_codex_unavail_reset (lib/codex-review.sh), which saves the patch first (N1-522).
set -uo pipefail
START_FILE=${1:-}; ALLOWED_FILE=${2:-}; PATCH_FILE=${3:-}; CI_MODE=${4:-}; TRIM=${5:-}
blocked() { echo "push:blocked paths=$1"; exit 0; }
START=$(cat "$START_FILE" 2>/dev/null) || START=""
[[ $START =~ ^[0-9a-f]{40,64}$ ]] || blocked gate-unavailable
[ -s "$ALLOWED_FILE" ] || blocked gate-unavailable
git merge-base --is-ancestor "$START" HEAD 2>/dev/null || blocked gate-unavailable
LOGP=$(git -c core.quotePath=false log --no-renames --name-only --format= "$START"..HEAD 2>/dev/null) || blocked gate-unavailable
DIFFP=$(git -c core.quotePath=false diff --no-renames --name-only "$START" HEAD 2>/dev/null) || blocked gate-unavailable
# Net-added regular (100644) files only: symlinks and executables never qualify as siblings.
ADDED=$(git -c core.quotePath=false diff --no-renames --diff-filter=A --raw "$START" HEAD 2>/dev/null | awk -F'\t' '$1 ~ /^:000000 100644 / {print $2}') || blocked gate-unavailable
# Fix commits that ever record a non-100644 mode (symlink/exec/gitlink/delete) for a path disqualify it as a sibling.
NONREG=$(git -c core.quotePath=false log -m --no-renames --raw --format= "$START"..HEAD 2>/dev/null | awk -F'\t' 'NF>1 {split($1,a," "); if (a[2]!="100644") print $2}') || blocked gate-unavailable
# dir/ext of allowed paths: a sibling needs a dotted name whose extension matches an allowed path in the same dir.
ALLOWED_DIR_EXTS=$(grep -E '/[^/]+\.[^/.]+$' "$ALLOWED_FILE" | sed -E 's|^(.*)/[^/]*\.([^/.]+)$|\1/\2|' | sort -u)
# Sibling-only: basenames that a loader/tool auto-reads (agent instructions, compose, package manifests, test/import hooks).
SIBDENY='(^|/)((CLAUDE|AGENTS|GEMINI)[^/]*\.md|(docker-)?compose[^/]*\.ya?ml|action\.ya?ml|(package|composer|deno)\.json|(pyproject|Cargo)\.toml|setup\.(py|cfg)|(conftest|__init__|sitecustomize|usercustomize)\.py|(tox|pytest)\.ini|[^/]*\.pth|[^/]*-lock\.(json|ya?ml)|npm-shrinkwrap\.json|[^/]*\.lock|[^/]*\.config\.[^/]+|[^/]*rc\.[^/]+|(ts|js)config[^/]*\.json)$'
# ponytail: denylists are best-effort; if they keep growing, switch to an allowlist of safe sibling names.
# Secret-bearing paths: always blocked, never copied into a patch. A trailing .env.example is stripped first (it is a template).
# A name git C-quotes (leading ", for ", \ or a control char even with core.quotePath=false) cannot be matched reliably: it fails closed as secret.
# Copied into n1_codex_unavail_reset (lib/codex-review.sh); tests/test_review_codex_step7.sh asserts both match.
SECDENY='(^|/)\.env|credentials|\.pem$'
secret() { [[ $1 == \"* ]] || grep -qE "$SECDENY" <<<"${1%.env.example}"; }
# CI paths and .env.example: pass only as an exact allowed.txt path (already in the branch diff) and only with ci-exact (re-reviewed caller), never as a sibling.
CIDENY='^\.github/|\.gitlab-ci|Jenkinsfile|\.circleci/|azure-pipelines|(^|/)\.env\.example$'
CHANGED=$(printf '%s\n%s\n' "$LOGP" "$DIFFP" | sed '/^$/d' | sort -u)
[ -n "$CHANGED" ] || { echo "push:none"; exit 0; }
# Secrets first; then allowed.txt; then CI paths (exact match only); then a new file in the exact dir of an allowed path (never root, never a dot component).
BAD=$(while IFS= read -r p; do
  secret "$p" && { printf '%s\n' "$p"; continue; }
  grep -qxF -- "$p" "$ALLOWED_FILE" && { [ "$CI_MODE" = ci-exact ] || ! grep -qE "$CIDENY" <<<"$p"; } && continue
  grep -qE "$CIDENY" <<<"$p" && { printf '%s\n' "$p"; continue; }
  [[ $p == */* && /$p != */.* ]] && grep -qxF -- "$p" <<<"$ADDED" && ! grep -qxF -- "$p" <<<"$NONREG" && [[ ${p##*/} == *.?* ]] && ! grep -qiE "$SIBDENY" <<<"$p" && grep -qxF -- "${p%/*}/${p##*.}" <<<"$ALLOWED_DIR_EXTS" && continue
  printf '%s\n' "$p"
done <<<"$CHANGED")
[ -n "$BAD" ] || { echo "push:ok"; exit 0; }
# paths= is percent-encoded (% as %25 first, then space as %20 and = as %3D, so no entry can start with a token= after the join space) so a blocked name cannot add a status token (N1-670); matching above uses raw names.
S="push:blocked paths=$(sort -u <<<"$BAD" | sed 's/%/%25/g; s/ /%20/g; s/=/%3D/g' | tr '\n' ' ' | sed 's/ $//')"
[ -n "$PATCH_FILE" ] || { echo "$S"; exit 0; }
tip=$(git rev-parse HEAD 2>/dev/null)
# N1-671/N1-718: reset --keep (and the trim restore) overwrites an untracked file at any changed path, ignored files included, so the tip is kept instead.
# Every changed path is probed, not only blocked ones: the whole-range reset rewrites allowed paths too (same set as _n1_codex_untracked_at, N1-522).
# Paths are repo-relative and cwd may be a subdirectory, so test them under the repo root; no root fails closed.
# A git-quoted name cannot be mapped to a filesystem path, so it fails closed too. A path is unsafe when an untracked entry (ignored included) is at it, under it
# (the fix replaced a file with a directory), or at one of its ancestors (a file or symlink where a directory component lives).
R=$(git rev-parse --show-toplevel 2>/dev/null)
untracked_at_changed() { local p a; [ -n "$R" ] || return 0; while IFS= read -r p; do
  [ -n "$p" ] || continue
  [[ $p == \"* ]] && return 0
  { [ -e "$R/$p" ] || [ -L "$R/$p" ]; } && ! git -C "$R" --literal-pathspecs ls-files --error-unmatch -- "$p" >/dev/null 2>&1 && return 0
  [ -n "$(git -C "$R" --literal-pathspecs ls-files --others -- "$p" 2>/dev/null | head -c1)" ] && return 0
  a=$p; while [[ $a == */* ]]; do a=${a%/*}
    { [ -L "$R/$a" ] || [ -f "$R/$a" ]; } && ! git -C "$R" --literal-pathspecs ls-files --error-unmatch -- "$a" >/dev/null 2>&1 && return 0
  done
done <<<"$CHANGED"; return 1; }
untracked_at_changed && { rm -f "$PATCH_FILE"; echo "$S kept=$tip"; exit 0; }
# Secret-bearing content is never copied into the saved patch, but the commits still leave the branch (recover from reset=<tip>).
if [ -n "$(while IFS= read -r p; do secret "$p" && echo x; done <<<"$BAD")" ]; then
  rm -f "$PATCH_FILE"
  if git reset -q --keep "$START" 2>/dev/null; then echo "$S reset=$tip"; else echo "$S kept=$tip"; fi
  exit 0
fi
# N1-605 trim: keep in-scope changes, drop only the blocked paths from the unpushed history. Any failure restores <tip>
# and falls through to the whole-range reset below. The early guard above already kept the tip when a file, dir or symlink sits at a changed path,
# because reset --keep overwrites ignored files (it only refuses non-ignored ones).
if [ "$TRIM" = trim ] && git diff --quiet HEAD -- 2>/dev/null && git diff --cached --quiet HEAD -- 2>/dev/null; then
  BADP=(); while IFS= read -r p; do BADP+=("$p"); done <<<"$(sort -u <<<"$BAD")"
  trim_bad() {
    local p
    (umask 077; rm -f "$PATCH_FILE"; git --literal-pathspecs -c diff.noprefix=false -c diff.mnemonicPrefix=false diff --binary --no-color --no-ext-diff --no-textconv "$START" "$tip" -- "${BADP[@]}" > "$PATCH_FILE") || return 1
    git reset -q --soft "$START" || return 1
    for p in "${BADP[@]}"; do
      if git cat-file -e "$START:$p" 2>/dev/null; then git --literal-pathspecs checkout -q "$START" -- "$p" || return 1
      else git --literal-pathspecs rm -q -f --ignore-unmatch -- "$p" >/dev/null || return 1; fi
    done
    git diff --cached --quiet "$START" || git commit -q --no-verify -C "$tip" >/dev/null || return 1
    case "$(bash "$0" "$START_FILE" "$ALLOWED_FILE" "" "$CI_MODE")" in push:ok|push:none) ;; *) return 1;; esac
  }
  if trim_bad 2>/dev/null; then
    if [ "$(git rev-parse HEAD)" = "$START" ]; then echo "$S reset=$tip patch=$PATCH_FILE"; else echo "$S trimmed=$tip patch=$PATCH_FILE"; fi
    exit 0
  fi
  git reset -q --hard "$tip" 2>/dev/null || { echo "$S kept=$tip"; exit 0; }
fi
if { (umask 077; rm -f "$PATCH_FILE"; git -c diff.noprefix=false -c diff.mnemonicPrefix=false diff --binary --no-color --no-ext-diff --no-textconv "$START" HEAD > "$PATCH_FILE"); } 2>/dev/null && [ -s "$PATCH_FILE" ] && git reset -q --keep "$START" 2>/dev/null; then
  echo "$S reset=$tip patch=$PATCH_FILE"
else
  echo "$S kept=$tip"
fi
