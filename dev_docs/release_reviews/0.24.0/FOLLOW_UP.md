# Release 0.24.0 — follow-up

- **CLAUDE_REVIEW.md (first pass):** every finding in its "Fixed" section is in
  the working tree and was re-verified by the second pass (VIBE_REVIEW.md) —
  the trashed-duplicate revive in `BodyImages.store/4`, the `media_title/1` /
  `alt_from_file/1` split, the narrowed `capture` regex, the comment move and
  the README / `phk-publishing-format.md` additions. Its "Not changed" items
  stand: core's sitemap still lists a reserved-slug group's addresses (named in
  the CHANGELOG's upgrade notes), and the open items of the PR #75 / #76
  reviews are unchanged.
- **VIBE_REVIEW.md (second pass):** no new findings; every user-facing claim in
  the CHANGELOG, README and format doc was checked against the code it
  describes. One flaky test failure in the first full-suite run passed in
  isolation and in the re-run (the sandbox/activity-log timing flake pattern
  AGENTS.md documents).
- **Release state:** the review work is committed; the `@version` bump and the
  CHANGELOG entry remain uncommitted in the working tree for the release
  commit, per the maintainer's instruction. Not tagged, not published.
