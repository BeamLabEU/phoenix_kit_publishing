# Comments upgrade and current version review

Reviewed `9246bff` and `52013c6` on 2026-12-20 against Publishing 0.23.0. The API preview findings came from investigating the slow rewrite test mentioned in the earlier review.

## Comments

- **BUG - MEDIUM**. Ecto accepts any 16 bytes as a raw UUID. An invalid person identifier could prevent posting, and a malformed reply target could reach the redirect fragment. The comment path now accepts only textual UUIDs and normalizes their case. Structured content fields follow the existing empty-comment error path.
- **BUG - MEDIUM**. A missing parent made the audit log classify an attempted reply as a new top-level comment. The failed entry now records a reply and retains the session attribution without notifying anyone. Successful replies reuse the parent loaded for validation to select the notification recipient.
- **BUG - MEDIUM**. The fetch handler refreshed the thread after a held comment and discarded the moderation message. The server now marks held submissions with `pending: true`. The form displays the localized message in place and preserves a draft typed while the response was in flight.
- **IMPROVEMENT - MEDIUM**. The test dependency now requires Comments 0.10 because the attribution tests read its two new fields. Comments remains optional in production. Hosts upgrading it to 0.10 need its V2 migration.

## API previews

- **BUG - MEDIUM**. When one changed side exceeded 400 lines, the coarse preview lost lines 11 through 20 of a shorter side with no omission marker. It now includes that side once in full within the byte budget. Clipping a long line sets `truncated`, and exactly 4,096 bytes fit.
- **IMPROVEMENT - MEDIUM**. A complete rewrite with no common lines now emits deletions and insertions directly. On this machine the median of 11 runs of the 400-line test case fell from 54.4 ms to 0.7 ms. The output was identical for that case and 1,000 randomized small edits.

## Verification

PostgreSQL-backed controller and activity tests covered attribution, moderation, invalid input and reply routing. A separate jsdom check exercised the inline script with simulated fetch responses for held, failed and published comments and an edit during submission. Browser and OAuth sign-in flows were outside these checks.
