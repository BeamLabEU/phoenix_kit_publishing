# Release review 0.24.0

- **Range:** `v0.23.0..8a53ab2` (PRs #75 and #76, the December dependency upgrades and the direct fixes)
- **Reviewer:** Claude (Opus 5.6), 2026-12-28
- **Scope:** the whole `lib/`, `mix.exs`, config and README diff, checked against
  the locked dependencies (core 3.14.1, comments 0.11.0). Tests and gettext
  catalogues were run, not read line by line.

The earlier reviews of the parts are in `dev_docs/pull_requests/2026/`
(`75-…`, `76-…` and the three `commit-…` folders). This one looks at the sum.

## Fixed

### BUG - MEDIUM: a picture deleted and pasted again was a broken image
Core stores equal bytes of one uploader once and answers the row it has as
`{:ok, file, :duplicate}`, a trashed one included. `BodyImages` used its uuid as
it was, so the post showed a picture that is a 404 for readers and is pruned with
the trash. It now goes through core's `Storage.revive_duplicate/1`. Test in
`web/editor_body_uploads_test.exs`.

### BUG - MEDIUM: an audio file with a "generic" name lost its title
The rule that gives `IMG_1234.jpg` no alt text sat in the function
`media_title/1` shares, so `01.mp3` or `untitled.mp3` opened the Audio form with
an empty title. Titles keep the file's name now.

### NITPICK: `capture.*` matched real names
"Capture the flag.jpg" got no alt text. Only a bare "capture", one with a number
and the French "Capture d'écran" are generic. Both in
`web/editor/media_names_test.exs`.

### NITPICK: the comment on `after_flush/2` stood above another function
Moved back.

### Docs
The README did not mention `<Grid>`, pasting and dropping pictures, a group's
default media folder or the per-language image; `phk-publishing-format.md` had no
`<Grid>` section.

## Not changed

- **IMPROVEMENT - MEDIUM: core's sitemap still lists a group that a reserved slug
  keeps from being served.** Named in the CHANGELOG's upgrade notes; renaming the
  group ends it.
- The open items of the PR #75 and #76 reviews (a drop stored in the LiveView
  process, one document tag for overlapping drops, the hand-kept list of core's
  routes) stand as recorded there.

## Checked, no finding

- Comments: `:acting_user` and `:impersonated_by_uuid` are the keys
  `create_comment/4` reads in 0.10+.
- A group that already has a reserved slug can still be saved with it.
- `core_route_segment?/1` against core 3.14.1's top-level routes.
- The listing cache holds live versions only, so a draft flush may skip the
  rebuild.
- Picture alt texts are written and read without escaping on both sides, so
  repeated form changes do not re-escape them.
- `script_safe_json/1` covers what Jason's `:html_safe` did.

## For the release

`@version` is 0.24.0 and the CHANGELOG entry is written (check its date on the
day of publishing). Not committed, tagged or published.
