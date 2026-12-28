# PR #76 review: native language names, Access panel, group slugs, schema prefix, publish dates

- **Author:** mdon
- **State when reviewed:** open, 6 commits, merges into `main` (782b67f, core 3.14.1) without conflicts
- **Reviewer:** Claude, 2026-12-28
- **Verdict:** good to merge with the fixes below

## Checked and found right

- **Draft flush without a listing rebuild.** `list_posts_for_listing/1` loads
  contents for the active version only; the other versions give numbers,
  statuses, labels and dates, none of which a body flush writes. The active
  pointer is read inside the write's transaction.
- **Dispatch while the module is off.** The two settings are read only after a
  group matched, so other requests pay nothing.
- **Listing cache switched off.** A write now erases on every node, and
  `list_groups(nil)` in `invalidate_all/0` covers trashed groups too.
- **Schema prefix.** No unqualified publishing table is left in hand-written
  SQL outside the migrations. The fragments are built at compile time, like
  the schemas' own prefix.
- **Note text unmasked before it is printed.** `note_ref_html/5` escapes it, and
  the page still goes through the sanitiser. `list_notes/1` and `take_note/3`
  derive the same id.
- **Native names.** They follow core's region rule; a language only the site
  configured keeps its own `native`.

## Findings

### BUG - MEDIUM: the render cache kept serving the two renderer bugs (fixed)

The PR changes what `Renderer` prints for a note with `<` in inline code and for
an unresolved `{{placeholder}}`, but left `@cache_version` at `v21`. The key
holds the content hash and that token, so an unedited post kept its broken HTML
for up to 24 hours after a deploy. Now `v22`.

### BUG - MEDIUM: an abandoned draft's date could re-date the post (fixed)

`first_published_at/1` took the earliest `published_at` of all versions. The
editor can store a date on a draft, so with v1 live, a draft v2 carrying a typed
2020 date and v3 published next, v3 was dated 2020 and sank in the listing and
feed. It now reads versions that went public (published or archived), and falls
back to drafts only when there are none: unpublishing leaves the first date on
a draft. Both cases have tests.

### IMPROVEMENT - MEDIUM: the admin linked to groups that are no longer served (fixed)

An existing group on one of core's segments (`users`, `people`, `access`, ...)
is no longer dispatched, but `PublicUrl` still built its address, so "View
public" opened core's page or a 404. It now answers `nil`, which hides the link.
A host's `:public_url` hook still decides for itself.

### IMPROVEMENT - MEDIUM: a renamed admin area was not reserved (fixed)

Core's `:admin_path` can move the admin to `/backoffice` or `/console`. Only
`console` was in the list, so a group called "Backoffice" could take the whole
admin area over. `Groups.core_route_segment?/1` now includes the configured
segment, and `valid_group_slug?/1` uses that function instead of a second copy
of the rule.

### Not fixed

- **IMPROVEMENT - MEDIUM: an existing group on a newly reserved slug stops being
  public on upgrade, without a notice.** Plausible names are affected (`people`,
  `access`, `context`, `push`). This is the PR's documented decision (A3), and
  renaming the group brings it back. It belongs in the CHANGELOG as an upgrade
  note. Core's sitemap still lists such a group's URLs until it is renamed.
- **NITPICK: `@core_route_segments` is a hand-kept copy of core's router.** It
  matches core 3.14.1. A new top-level route in core needs a line here; core
  exposes no list to read instead.
- **NITPICK: comments on some notes detach.** A panel comment's anchor is a
  digest of the note text, so a note with `<` in inline code gets a new id. The
  old id was a digest of the internal mask; keeping it would keep the bug.
- **CHANGELOG at release:** the `name` in `:phoenix_kit_publishing_translations`
  is now the native name, which a host layout will show.
