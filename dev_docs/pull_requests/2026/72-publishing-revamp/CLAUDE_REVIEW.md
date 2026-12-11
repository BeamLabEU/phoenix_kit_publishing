# PR #72: Publishing revamp (live editing, publish flow, scheduled releases, settings drawer, component forms)

**Reviewer**: Claude
**Status**: Open at the time of review
**Commit range**: `5058077..03f9b48` (`mdon:main`), reviewed merged onto `075b960`
**Date**: 2026-12-11

## Scope

About 14,000 changed lines under `lib/`, reviewed in five parts: live editing, the post editor, rendering and public pages, the other admin pages with the query layer, and scheduled releases with the post data layer. Merged onto main it has no conflicts, and its own suite passes (3,699 tests, 0 failures).

## Fixed

| # | Severity | Finding | Resolution |
|---|---|---|---|
| 1 | BUG - CRITICAL | **A tab waking from sleep overwrote a colleague's saved text, and no copy was kept.** Leaf adopts a returning page's text unless the room's revision is past the one the page last heard. A room that idled out restarts at revision 0, so a page that slept through it always looked ahead. Its old text replaced everything written since, in the room and then in the row. `Store.seal/1` was meant to keep the replaced text, but skips a text the row already holds, which is exactly this case. | `Collaborative.returned_surface/3` lets Leaf adopt the page's text only at the room's own revision. Otherwise the room's text stands and the page's is kept as a copy. `seal/1` keeps the replaced text even when the row holds it. |
| 2 | BUG - HIGH | **A short disconnect had the same effect in a room that stayed open.** Every join pushed the room's revision to the page. After a reconnect that could arrive before the page said what it held, so the page claimed the new revision for its old text. | On a reconnect the revision is pushed only after the page's `ready` is settled. This is an ordering race in the browser, so the tests cover the server side only. |
| 3 | BUG - HIGH | **Live editing compared monotonic clocks from two nodes.** The deadline in `Collab.in_room/2` is set on the caller's node and read on the room's. After a rolling deploy it had always passed for the younger node: "Use this text" failed and API or AI writes were never handed to the room. | `Collab.now_ms/0` uses the system clock. |
| 4 | BUG - HIGH | **An API key could change text that goes public by itself, without confirmation.** `Danger.live_condition/3` treated a draft scheduled to go live as an ordinary draft. | A version with a pending release is dangerous, with or without a live version. The guides say so. |
| 5 | BUG - HIGH | **A post taken down came back by itself.** Unpublishing left another version's pending release in place, and at its time that version was published. | Unpublishing drops the post's pending releases under the same lock. |
| 6 | BUG - HIGH | **A reconnect lost every settings field except one.** LiveView's form recovery names the form's first input as the target, and `only_target/2` drops the rest. | Both forms recover through `recover_meta`, which takes every field. A colleague's save of a field during the outage can be overwritten by what the returning page shows. |
| 7 | BUG - HIGH | **The component form wrote headlines and calls to action that do not render.** Those two go through the XML parser, and the form left `&` and `<` as typed. "Tom & Jerry", or a link with two query parameters, showed "Error rendering component" on the public page. | The form escapes them for those two tags and reads them back. |
| 8 | BUG - MEDIUM | **A blank new-translation page erased a translation somebody else added meanwhile.** Its first save wrote every language field, blanks included, and moved `url_slug`. | When the row turns out to exist, blank fields and a slug the writer did not type are taken from it. |
| 9 | BUG - MEDIUM | **The editor stopped updating for 2 s after the drawer opened or closed.** `JS.transition` blocks patches by default. | `blocking: false` on the drawer's and the dialog's transitions. |
| 10 | BUG - MEDIUM | **A save wrote back an old description.** The partial saves fixed this for title and body and missed the description. | An absent description leaves the stored one. |
| 11 | BUG - MEDIUM | **A body edit had no author when the page closed within 2 s.** It was recorded when the room wrote, which the page may not live to see. | It is recorded at the first edit after a write. |
| 12 | BUG - MEDIUM | **View counting and repeat-visitor checks used different days** (the site's and UTC), so readers were counted twice or not at all around the difference. | Both use the site's day, and the sweep keeps one day more. |
| 13 | BUG - MEDIUM | **A group card said "Published 0s ago" for a post dated ahead.** | Only posts whose time has come count. |
| 14 | IMPROVEMENT - MEDIUM | **The group edit page lost its link back to the group on core 3.11**, which does not draw `page_heading`. | The trail keeps the group there. |
| 15 | IMPROVEMENT - MEDIUM | **Marking empty lines was quadratic in the number of component tags** (10,000 tags took 2 s). | One pass each way. |
| 16 | NITPICK | A `:public_url` hook that exits or throws crashed the page. | It is caught and logged. |
| 17 | NITPICK | `mix precommit` failed on four Dialyzer warnings. | Corrected: three type declarations and a clause that could never match. |

The new tests were run against the PR's own code and fail there. Findings 2, 3, 12 and 16 have no test that reproduces them: 2 and 3 need a browser and a second node.

## For the author

- **BUG - MEDIUM: a spoiler with a hashtag or a URL in it is published in plain text.** Spoilers are matched after hashtags and URLs have become links, so the pair is split. The URL case also reaches card excerpts, RSS and `og:description`. The fix is to pair spoilers on the Markdown, as the lone tildes are handled.
- **IMPROVEMENT - MEDIUM: public dates change on upgrade** for a site that never set `date_format` ("11. Dezember 2026" becomes `2026-12-11`). It is deliberate, and needs an upgrade note in the CHANGELOG.
- **IMPROVEMENT - MEDIUM: the component form refuses links that render today** (`#contact`, `mailto:`, relative paths), so such a component cannot be edited.
- **IMPROVEMENT - MEDIUM: only Feature re-checks the permission** among the post list's events. Trash, restore and status changes do not. This predates the PR.
- **IMPROVEMENT - MEDIUM: the stale sweep merges a legacy language row from a snapshot** now taken for up to 100 posts, so an edit to that row in between can be lost.
- **NITPICK:** YouTube Shorts and Live links typed by hand show the error box. A `:public_url` answer containing `?` breaks the access panel's links. A raw `<pre>` gains blank lines. Editing a component drops `<`, `>` and line breaks from parts the form says it keeps. Editors' faces are not ordered oldest first. The `listing.ex` comment calls core 3.7 the floor.

## Checked and sound

- No script injection, sanitizer bypass or protected-post leak found in rendering, spoilers, empty lines or `<Video>`.
- Scheduled releases: the release is checked under the post's lock, a rescheduled, published or archived version is left alone, an older version cannot replace a newer live one, and a new version does not inherit a schedule.
- Locks: live writes, field saves and publishing take the post row first; no deadlock found.
- Legacy publication dates (wall clock stored as UTC) do not move a timestamp post's address, because a save sends only the fields that changed.
