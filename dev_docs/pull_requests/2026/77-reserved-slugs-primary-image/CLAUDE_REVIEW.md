# PR #77 review: reserved group slugs, unserved groups, primary-language image override

- **Author:** mdon
- **State when reviewed:** open, 3 commits, merges into `main` (95daf6b, 0.24.0) without conflicts
- **Reviewer:** Claude, 2026-12-30
- **Verdict:** good to merge with the fixes below

## Checked and found right

- **"Reserved" against "invalid format".** `Groups.reserved_group_slug?/1` is the
  shape rule and not `valid_group_slug?/1`, the function the create and the
  rename refuse with, so the message cannot drift from the refusal. The API's
  `:invalid_slug` atom is unchanged.
- **A legacy group can still be saved.** `extract_and_validate_slug/3` accepts the
  slug a group already has, so the warning on the edit page does not come with
  a form that refuses every other change.
- **`legal` gets no warning.** A group on another module's reserved prefix is not
  dispatched either, but that is deliberate (Legal stores its pages there), and
  `core_route_segment?/1` does not include it.
- **The override on the primary language.** Hiding the block takes its hidden
  input out of the form; the save reads the form assign, so clearing a stored
  override is still saved. The PR had no test for this; one was added.
- **mint 1.12.2** clears the advisory; only that line of the lock changed.
- **Translations** of the three new strings are present in all locales.

## Findings

### BUG - MEDIUM: the "not shown on the site" warning ignored how the host serves posts (fixed)

The card and the edit page asked only `Groups.core_route_segment?/1`. Two setups
made the warning false:

- **A host `:public_url` hook.** The host shows the group at its own address, so a
  group called `people` is public and its slug takes nothing over. The admin was
  told it was not shown and to change the slug, which would have broken working
  URLs.
- **`publishing_public_enabled` off.** No group is public then, and another slug
  publishes nothing.

`PublicUrl` already knows the three modes. `PublicUrl.blocked_by_slug?/2` is true
only while Publishing serves its own pages, and both places use it.
`Publishing.group_slug_unserved?/1` keeps its meaning (this module's own pages do
not serve the slug), which is what a sitemap source needs; its doc says so.

### IMPROVEMENT - MEDIUM: trashed cards told the admin to use a button they do not have (fixed)

The warning also showed in the Trash view: "Change the slug in Settings", on a
card with no Settings button, about a group that is not public anyway. It is now
on active cards only.

### NITPICK: AGENTS.md still said the override is offered in every language (fixed)

### Not fixed

- **NITPICK: the reserved message is loose for a language code.** `fr` is refused
  because it would be read as a language segment, not because "PhoenixKit or
  another module already uses that address". The advice (choose another slug)
  is right, and a second message means ten more translations.
- **NITPICK: a blank slug on the edit form with a reserved name** (`Users`) still
  says "Invalid slug format": the message reads the submitted slug, and the slug
  was derived from the name. The field is `required`, so a browser does not
  submit it empty.
- **Another module's reserved prefix is not refused at creation** (existed before
  this PR). `valid_group_slug?/1` does not read
  `ModuleRegistry.all_reserved_route_prefixes/0`, so a group on `shop` can be
  created and is not dispatched, with no message. Refusing it outright would
  break Legal, which creates its `legal` group through the same function.
- **Sitemap** (outside this repo, noted by the author): core's source lists a
  group on a reserved slug until it checks `group_slug_unserved?/1`.

## Tests added

- `web/index_live_test.exs`: no warning with a host hook, with public pages off,
  or on a trashed card (all three failed before the fix).
- `web/editor_issue_73_74_test.exs`: a stored override on the primary language is
  shown, cleared and saved.

`mix precommit` passes. The full suite ran in four partitions: one failure,
`excerpt_spoilers_test.exs` "is read in bounded time" (3.1 s against its 3 s
limit, on a loaded machine). This PR does not touch that code, and the file
passed three times out of three when run alone.
