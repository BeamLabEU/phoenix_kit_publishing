# PR #70 — Per-post access control (roles, users, passwords, secret links) on every public surface (V4)

**Author:** Dmitri Don / timujinne · **State:** merged 2026-11-28 (`18132b4`) · **Reviewed:** 2026-12-01

Adds `PostAccess` (resolver + writes), the `phoenix_kit_publishing_access_rules` table
(module chain V4), the controller-side `AccessGate`, the encrypted grants cookie, the
password rate limiter with a per-node ETS fallback, the file guard for protected posts'
files, group default rules, and the Access panel in the editor and on the group edit page.
Every public surface (listings, search, feeds, archives, prev/next, related, sitemap,
`[[post:…]]` links, old-slug 301s, date-only URLs, the comment POST) is closed to protected
posts unless the reader is admitted.

**Verdict:** merged. No blocking findings; the points below were verified in code and against
the locked core 3.10.0, not just the PR description.

## Checked, fine

- **Decision order is right.** `PostRendering` runs `AccessGate.check/2` first, but denials
  are only answered through `gated/5`, which consults `live?/1` first: a draft, scheduled or
  non-browsable post answers as missing even with rules (the password form would otherwise
  confirm an unpublished post). Public posts (`:public`) take the pre-PR path unchanged. A
  reader admitted to a protected post gets `:protected` → render with `access_protected:
  true` plus `Cache-Control: private, no-store`, `X-Robots-Tag: noindex, nofollow`,
  `Referrer-Policy: no-referrer` and a `noindex` meta; even the old-slug 301 of a protected
  post is sent uncacheable (`{:protected, url}`).
- **`match: "all"` cannot be widened by an expiry.** `dead_kind?/2` closes the post
  (`:not_found`) when a kind's rules have all expired or been revoked, instead of dropping
  the requirement; under `"any"` an expiry only narrows. Pinned by tests on both sides.
- **Grants are unforgeable and revocable.** The `pk_pub_access` cookie is encrypted+signed
  with the endpoint's `secret_key_base`, holds `%{rule_uuid => %{"r" => rev, "e" => expiry}}`,
  caps at 32 grants reserving room for the newest (55 consecutive unlocks round-trip through
  Plug's encoder in `access_control_test.exs`), and a rotation bumps `rev` so every older
  grant dies. Secret-link keys are 40–64 char url-safe base64 only, compared with
  `secure_compare` against the stored SHA-256 digest; the key itself is never stored or
  logged (`access_token` is covered by Phoenix's default `:filter_parameters`).
- **Password attempts are counted before the check** (no parallel-guess race), keyed on
  core's trusted-proxy-aware `IpAddress.extract_from_conn/1`, limited 5/min/post and
  30/10min/address; when core's Hammer backend cannot answer, the same limits fall back to
  the supervised per-node ETS counter, and with neither running the attempt is refused
  (fail-closed). The unlock POST only targets a live, published, not-scheduled, untrashed
  post of the URL's group with an active password rule — anything else answers 404, so the
  form is not an "is this post protected?" oracle. Failure text is generic; a bcrypt
  no-user-verify keeps timing flat when no password exists.
- **Every reader-facing list is public-only by default**: `list_posts_with_cache/1` filters
  on the cache's `:access_protected` flag, `visible_query/1` for DB reads; the only
  all-posts reader is `list_all_posts_with_cache/1`, used for URL arithmetic
  (`group_date_counts/1`, whose `build_date_counts/1` then counts public posts only —
  matching `count_posts_on_date/2` and the date-only route), so a protected post never gives
  a public sibling's date-only URL a time segment, and its own URL always carries the time.
  Listing protected posts is an explicit per-group opt-in (`list_protected` →
  `visible_entries/3`).
- **The fallback never leaks.** `Fallback.handle_not_found/2` keeps the request's viewer in
  the process dictionary and every redirect target (`find_post_by_slug`,
  `browsable_version_url`, `published_timestamp_url`) must pass `openable?/1`; the old-slug
  301 takes the `:access` option and passes `:passthrough` for a denied reader, so no
  Location names a protected post. The language-segment check counts only openable posts
  (`openable_entries/2` in `has_content_for_language?/3`).
- **The file guard fails closed and races safely.** The index lives in `:persistent_term`
  under a generation that invalidation bumps in a separate slot, so a late writer cannot be
  accepted under a newer generation (pinned by a stale-install test); the 60 s TTL is only a
  backstop, and a raising build is not caught (core then denies the file).
  `invalidate_everywhere/0` rides the cache-invalidation topic so peers drop their copy on
  every write. Only files no public live version shows are guarded; the LIKE patterns are
  safe because UUIDs contain no `%`/`_`. Residual (documented in the moduledoc): a file
  shared with another module's public page is guarded too.
- **Pre-V4 and mid-migration behaviour is safe.** `rules_table?/0` probes once per node but
  re-asks while the table is missing, so a migration takes effect immediately; the listing
  builders rescue only `undefined_table` and re-raise anything else, so a transient DB error
  can never cache protected posts as public. The `:needs_unreleased_core` tag the merge
  briefly carried in `test_helper.exs` was removed once the lock moved to core 3.10.0, which
  ships `Storage.AccessGuard` — verified the locked core exports the `file_access_guard: 2`
  callback and the end-to-end test now runs untagged.
- **Writes are transactional and locked.** `create_post` copies group defaults inside the
  same transaction (a failed copy rolls the draft back); `set_password`/`put_settings`/
  `apply_group_defaults` take `FOR UPDATE` on the owner row (and on the target posts, in uuid
  order, to avoid deadlocks), `apply_group_defaults` refuses `:no_defaults`, and every change
  rebuilds the listing cache and asks for a sitemap refresh. Activity logging goes through
  `publishing.access.changed` with `change`/`rule_kind` metadata only — never a password, hash
  or key (`reason_string/1` collapses changesets).
- **The panel re-checks permissions per event** (`publishing.manage` for group defaults and
  apply-to-existing, `publishing` for a post's rules), a rule uuid must belong to the panel's
  owner, and e-mail-typed user rules resolve to existing accounts or fail as `:empty_rule`.
  Secret links are per-post only and refused without a public URL.

## Findings

None requiring a fix. Two accepted trade-offs on record (not bugs): a concurrent unlock from
two tabs of one browser can lose the other's grant (last cookie write wins — the reader just
re-enters the password), and the per-node ETS rate-limit fallback means the 30/10 min bucket
is per node while core's Hammer backend is down (documented in `RateLimit`'s moduledoc).

## Verification

- Focused: `post_access_test.exs`, `post_access/`, the seven access controller tests and
  `access_panel_live_test.exs` — 119 tests, 0 failures.
- `mix compile --warnings-as-errors --force` — clean; `mix format --check-formatted` — clean;
  `mix credo --strict` — no issues; `mix dialyzer` — clean.
- Full `mix test` — 3161 tests, 1 failure, and the failure is a load flake unrelated to this PR:
  `hashtags_bounds_test.exs:81` (a 3 s bound on linkifying a 262 KB body) timed out on a box at
  load average ~200 and passes alone (15 tests, 0 failures, 6.5 s). All 119 access-focused
  tests passed inside the full run.
