# Design decisions, 2026-12-26 (PR #76)

Open questions from the PR's general review, settled with the external panel
(codex, agy, grok, vibe, kimi; one brief for four repos). Decided on the
arguments, not the vote; the smallest change that settles each, the safer one
when close.

## A1. Publishing a new version re-dated the post — built

A version published for the first time took `published_at = now`, so a
slug-mode post sorted by its live version's date jumped to the top of the
listing and the feed when v2 went live a month after v1.

**Decision:** a version without a date takes the post's first publication date
(the earliest `published_at` of its versions); a post never published before
is dated now; a date already on the version (set in the editor) stays. All
seats agreed. Not a per-group option (nobody asked for one). README's
`published_at` row and `publish_version/4`'s doc say so.

## A2. Every live-editing flush rebuilt the whole group listing — built

**Decision (a):** a flush of a version that is not the post's live one skips
`ListingCache.regenerate/1`. The listing reads only the live version's
contents (`DBStorage.list_posts_for_listing/1` loads contents for the active
version alone; the other versions contribute numbers, statuses and dates,
which a body flush does not change), and admin pages read the database, not
the cache. Because `regenerate/1` also dropped the file guard's index, and the
guard indexes files of every version of a protected post, a draft flush that
changes the body's file references still drops it
(`FileGuard.invalidate_everywhere/0`; `FileGuard.body_file_refs/1`). The
post-updated broadcast stays. codex and agy agreed and asked for exactly that
guard; grok preferred debouncing (b) on the premise that the cache carries
every version's body — it does not (checked in `to_listing_map/5`). A flush of
the live version still rebuilds per flush; coalescing that is left for when
it shows up in a profile.

## A3. Groups created before the reserved-slug check shadowed core routes — built

**Decision (a):** `RouterDispatch.known_group/1` passes on a slug that is one
of core's first route segments or a reserved route word
(`Groups.core_route_segment?/1`); the admin-only segments are not included.
Such a group keeps its data and admin pages; it is simply not served at the
root (renaming it serves it again). A migration renaming groups (b) would
change data and was not needed. All seats agreed.

## Panel

codex, agy, grok, vibe and kimi each answered every item (one at a time, each
in its own copy of the four repos). A1 and A3: all agreed. A2: four for (a),
with codex and agy asking for the file-guard safeguard that was built; grok
for (b), on a premise the code does not bear out (above).

## Escalated to Max

Nothing from this repo.
