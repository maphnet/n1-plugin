# Procedure: Free-form Ticket Filing

Offer and file tickets proposed in a final report outside the pipeline (n1-run, ad hoc). The pipeline counterpart is `<N1_ROOT>/references/followup-filing.md`; it needs `overview.md` and is not reused here.

## § Offer

1. Number the proposals in the report. No proposals: ask nothing.
2. `N1_HEADLESS=1`: never ask, never file; print the numbered proposals only.
3. Otherwise end the report with exactly one question, in the layout of `<N1_ROOT>/references/question-format.md`:

        File tickets?
        1 — All <N> (Recommended): pipeline runs already file follow-ups unasked (`followup-filing.md`, N1-690)
        2 — Choose: works when only some proposals should be filed; the reply is free text with the numbers
        3 — None: works when the proposals are only notes

   One proposal: `File it (Recommended)` (same evidence) / `No` (works when the proposal is only a note).
4. Run § File for the chosen proposals. Ask nothing else before § File; F9 may ask one more question after it.

## § File

Per chosen proposal, in order, no further question.

- **F1** A proposal naming several repositories becomes one ticket per repo; each ticket keeps its repo's `~/.n1/<slug>` directory name (empty for the current repo).
- **F2** Type per `<N1_ROOT>/references/ticket-scope.md` § Free-form creation. Tag per `<N1_ROOT>/references/ticket-tagging.md` § Resolve with `TARGET_REPO` = that ticket's repo, then § Label after create.
- **F3** Run `<N1_ROOT>/references/duplicate-check.md` § Check with `CONTEXT=create`. A `duplicate` hit means no create; report `existing: <HIT_ID>`. `related` hits do not block: after the create, link them per `duplicate-check.md` § Apply Links (reuse `SOURCE_ID` and `DUP_LINKS`).
- **F4** Body sections: Problem (session evidence), Change, Acceptance criteria (plain `- ` bullets), Technical Context (paths read this session). Open decisions go under `## Open decisions`; report that ticket as `needs refine`.
- **F5** Security-relevant proposal: generic summary, no exploit detail (as `followup-filing.md` § Append).
- **F6** Links, after all creates. Blocks only where the report states one ticket cannot start before another (source = blocker, target = blocked): call `jcm_addIssueLink` directly, not through `duplicate-check.md` § Apply Links, whose TYPE allow-list excludes Blocks: `issueKey` = blocker, `targetIssueKey` = blocked, `linkType: "Blocks"`. Otherwise Relates between same-batch tickets touching the same file; F1 siblings are Relates-linked to each other. When the prompt names exactly one tracker ticket, Relates each new ticket to it.
- **F7** Cap 10 creates; the remaining chosen proposals are `unfiled`. The cap counts created tickets, `existing:` hits do not count, and a proposal whose creates would exceed it is `unfiled` as a whole.
- **F8** Report one line per proposal (one per created ticket for an F1 split): `<n>. <KEY> <summary>`, `existing: <HIT_ID>`, `failed: <error>` or `unfiled`; then the links made. A failed create or link warns and continues.
- **F9** Workers (N1-784): after the F8 report, follow `<N1_ROOT>/references/spawn-offer.md` with `KIND=follow-ups`, `MAIL=no`, empty `P`, for the created keys only (not `existing`, `failed`, `unfiled` or `needs refine`). The home of each key is `~/.n1/<F1 slug>` (empty slug = the current home); use it only when the slug matches `[A-Za-z0-9._-]+`, otherwise skip that key.
