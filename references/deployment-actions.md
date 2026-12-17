# Procedure: Deployment Actions

Runs the deploy-time actions a PR declares in its body. Called from n1-finish (Step 2 before the merge, Step 4 after the deploy) and n1-release (Step 2 collect, Step 3 gate, Step 5 before the tag push, Step 8b after the deploy). Never dispatches a persona. `### Before release` items are walked only by n1-release (Step 5, before the tag push); `### Before deploy` and `### After deploy` items that name prod and no dev environment are walked only by n1-release too (before rows at Step 5, after rows at Step 8b). In n1-release, `### Before deploy` and `### After deploy` items that name dev and no prod are dev leftovers: listed once at the Step 3 gate, never walked (N1-730). n1-finish never offers either kind and reports them as deferred to release.

**Contract** (tech-writer writes it at PR time; the PR body is the source of truth):

```markdown
## Deployment Actions

### Before deploy
- [ ] `<shell command>`
- [ ] Manual: <step — names only, never secret values>

### Before release
- [ ] Manual: <release-time step, e.g. prod-only — walked only by n1-release before the tag push>

### After deploy
- [ ] `<shell command>`
- [ ] Check: <read-only verification and its expected result, e.g. the health endpoint returns 200>
```

One action per `- [ ]` line. An item starting with `Manual:` is always a **manual item**. An item starting with `Check:` is a **check item**: a read-only verification written in prose; § Check composes and runs the read-only commands, and a `Check:` item is never a shell item, even when it contains backticks. Otherwise it is a **shell item** only when it starts with a backtick, contains exactly two backticks, and the extracted command is non-empty; its command is the text between the backticks, extracted by § Command. Everything else is a **manual item**. `- [x]` means done: it is never offered again. Secret values never appear, only names.

The per-run working copy is a TSV file, one row per unticked item: `<PR>\t<orig phase: before|after|release>\t<phase: before|after|drop>\t<item text>`. § Parse sets the orig-phase and phase columns identically, except a `### Before release` item, which gets orig phase `release` and phase `before`. § Edit may later change only the phase column (move/drop); the orig-phase column stays put, so § Tick can still find the item under the heading it actually lives under in the PR body. Rows are addressed by row number `K` (the `cat -n` number), so item text is never pasted into a shell command. Paths: n1-finish uses `$N1_HOME/scratch/deploy-actions-<PR>.tsv`; n1-release uses `$N1_HOME/scratch/release-actions.tsv`. § Parse also writes `"$OUT.deferred"` (same row format; scratch only, rewritten on every Parse): a deferred `### Before release` row has orig phase `release` and phase `before`; a deferred prod-only `before` or `after` row keeps its own phase in both columns. In include mode § Parse also writes `"$OUT.dev"` (same row format, orig phase = phase, `before` or `after` only; scratch, rewritten on every Parse) with the dev-only rows.

**Queue and headless runs** (`N1_QUEUE_RUN_ID` non-empty or `N1_HEADLESS=1`, printed as `mode:runbook`) never run § Walk. The one exception: n1-finish Step 4 and n1-release Step 8b run § Check on `after` check rows once a deploy was watched and succeeded in this run (a resumed pending deploy alone does not count), never otherwise. For everything else, n1-finish uses § Runbook (a headless ssh delivery with no deploy-watch workflow instead merges and lists the rows in the 03b runbook, N1-695) and n1-release reports the rows. N1-826: a queue child's unattended deploy (`delivery.queueAutoApprove`) is gated by `n1_delivery_queue_decide` (`lib/config.sh`), not § Parse: it counts every unticked row in the section under any `###` heading or none, and any such row keeps the runbook. § Parse and its `unticked:` count are unchanged.

## § Parse

```bash
source ~/.n1/preamble.sh
PRS="<PR numbers, space-separated>"
OUT="<TSV path>"
RELEASE_ROWS="defer"
if [ -n "${N1_QUEUE_RUN_ID:-}" ] || [ "${N1_HEADLESS:-}" = "1" ]; then echo "mode:runbook"; else echo "mode:walk"; fi
mkdir -p "$(dirname "$OUT")"; : > "$OUT"; : > "$OUT.deferred"; : > "$OUT.dev"; rm -f "$OUT.cmd"
for n in $PRS; do
  if ! BODY=$(gh pr view "$n" --json body --jq .body 2>/dev/null); then echo "fetch-failed:#$n"; continue; fi
  printf '%s\n' "$BODY" | tr -d '\r' | awk -v pr="$n" -v rel="$RELEASE_ROWS" -v def="$OUT.deferred" -v dv="$OUT.dev" '
    function envs(s,   t) {
      t = tolower(s); gsub(/(non|pre)-prod(uction)?/, " ", t); gsub(/\/dev\/[a-z0-9_]+/, " ", t)
      return ((t ~ /(^|[^a-z0-9_])(dev|development)([^a-z0-9_]|$)/) ? "d" : "") ((t ~ /(^|[^a-z0-9_])(prod|production|next release|release tag)([^a-z0-9_]|$)/) ? "p" : "") }
    function isprod(s) { return envs(s) == "p" }
    function isdevonly(s) { return envs(s) == "d" }
    /^## / { in_da = ($0 ~ /^## Deployment Actions[[:space:]]*$/); phase = ""; next }
    in_da && /^### / { phase = ($0 ~ /^### Before deploy/) ? "before" : (($0 ~ /^### After deploy/) ? "after" : (($0 ~ /^### Before release/) ? "release" : "")); next }
    in_da && phase != "" && /^- \[ \] / {
      sub(/^- \[ \] /, "")
      if (phase != "release") { if (rel != "include" && isprod($0)) print (pr "\t" phase "\t" phase "\t" $0) >> def; else if (rel == "include" && isdevonly($0)) print (pr "\t" phase "\t" phase "\t" $0) >> dv; else print pr "\t" phase "\t" phase "\t" $0 }
      else if (rel == "include") print pr "\trelease\tbefore\t" $0
      else print (pr "\trelease\tbefore\t" $0) >> def }' >> "$OUT"
done
echo "unticked:$(wc -l < "$OUT" | tr -d ' ')"
echo "deferred:$(wc -l < "$OUT.deferred" | tr -d ' ')"
awk -F'\t' '{ s = $4; for (i = 5; i <= NF; i++) s = s "\t" $i; print "deferred #" $1 " " s }' "$OUT.deferred"
if [ "$RELEASE_ROWS" = "include" ]; then
  echo "dev-leftover:$(wc -l < "$OUT.dev" | tr -d ' ')"
  awk -F'\t' '{ s = $4; for (i = 5; i <= NF; i++) s = s "\t" $i; print "dev-leftover #" $1 " " $2 " " s }' "$OUT.dev"
fi
cat -n "$OUT"
```

`fetch-failed:#<n>`: that PR's actions are unknown. The caller decides whether to stop or continue.

`RELEASE_ROWS` selects how `### Before release` items and prod-only rows are handled. `defer` (default; n1-finish) writes every `### Before release` item to `"$OUT.deferred"`, and also the `### Before deploy` and `### After deploy` items that name prod and no dev environment (case-insensitive whole word `prod` or `production`, or the phrase `next release` or `release tag`; a bare `release`, `non-prod` and `pre-prod` do not count; a row that also names the whole word `dev` or `development` stays). It prints `deferred:<M>` plus one `deferred #<PR> <item>` line each; deferred rows never count in `unticked` and never reach § Walk, § Tick or § Runbook. `include` (n1-release sets `RELEASE_ROWS="include"`) writes `### Before release` items to `$OUT` as `before` rows with orig phase `release`, so every `before`-row rule below applies to them, and collects prod-only rows like any other row. In `include` mode, a `### Before deploy` or `### After deploy` item that name dev or development and no prod (same masking and word lists as above; a row naming both stays) goes to `"$OUT.dev"` instead of `$OUT`: it never counts in `unticked` and never reaches § Walk, § Check or § Runbook; § Parse prints `dev-leftover:<M>` plus one `dev-leftover #<PR> <phase> <item>` line each. `defer` mode prints no `dev-leftover` line.

§ Walk, § Command, § Check, § Tick, § Conflicts, § Unwatched Deploy and § Runbook are in `references/deployment-actions-rows.md` (same plugin root). When § Parse printed `unticked:<N>`, `deferred:<M>` or `dev-leftover:<M>` above 0, or a step cites one of those sections, read that file first.
