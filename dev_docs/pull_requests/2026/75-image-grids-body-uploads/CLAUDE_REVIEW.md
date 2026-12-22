# PR #75 review: image grids, picture uploads into the body, per-language featured images

- **Author:** mdon
- **Reviewed:** 2026-12-22, head `c946f31` merged onto `main` at `2974879` (no conflicts)
- **Reviewer:** Claude (Opus 5.6)
- **Verdict:** sound; the problems below are fixed on top of the merge.

## Fixed

### BUG - HIGH: a new post's first save discards pictures still uploading
`Web.Editor.body_doc/1` identifies the document by post uuid, version and
language. A new post has no uuid until its first (auto)save. A picture pasted
or dropped before that save and stored after it compared `{nil, 1, lang}` with
`{uuid, 1, lang}`: it was not inserted, and the writer was told "the text open
now is another one". `same_body_doc?/2` treats the two as one document.

### BUG - MEDIUM: pictures arriving close the form the writer is filling in
Two or more finished uploads opened the Grid form, and `open_component_dialog/2`
closes whichever form is open first (`apply_media_selection/3` also closed the
media picker). A half-filled Video or CTA form was lost. With a form or the
picker open, the `<Grid>` is now inserted without its form.

### BUG - MEDIUM: the limit of 20 files was announced, not applied
With `auto_upload: true` LiveView's `UploadConfig.put_entries/2` returns `:ok`
with a `:too_many_files` error and keeps the entries (up to 100), all valid. The
editor showed "At most 20 pictures at a time" and stored all of them. The
entries past the limit are now cancelled.

### BUG - MEDIUM: one broken upload blocks the drop area
Pictures are inserted once every entry is done. An entry whose transfer broke
off stays in the list, valid and unfinished, and there was no way to remove it:
nothing dropped afterwards was inserted until a reload. Each entry has a cancel
button (`body_images_cancel`), and cancelling lets the finished ones in.

### BUG - MEDIUM: the publish dialog ignored a language's own image
`Status` checked only the shared `featured_image_uuid`, so a post with its own
image for the language still got "No featured image." The editor's share-image
check already read both.

### NITPICK: a Grid gap could become invalid CSS
`gap="1.0001rem"` rendered `--pk-grid-gap:1.rem` (`format_number/1` trimmed the
zeros and left the point).

### NITPICK: "Add pictures" from a form without a picture list
A crafted `component_dialog_add_pictures` event replaced the body of a form that
shows no list (a Gallery holding prose, a Note). The event now needs the list.

## Not changed

- **IMPROVEMENT - MEDIUM: a drop is stored in the LiveView process.** Up to 20
  files of 20 MB go to the buckets one after another inside
  `consume_uploaded_entry/3`, and the writer's editor does not answer meanwhile
  (a remote bucket makes this noticeable). Core's media picker does the same;
  moving it off the process means copying each temporary file first.
- **NITPICK: a promoted legacy excerpt.** The version's `excerpt` shows for the
  primary language. A V1 row in another language promotes its own excerpt to the
  version on its next save, which would then show under the primary language's
  title. Only unsaved V1 rows are affected.
- **NITPICK: an explicit `alt=""`** in a Grid's or a Gallery's `<Image>` is
  dropped when its form is changed, and the page then uses the media library's
  text for the file.

## Checked, no finding

- The override does not leak into the shared image: `Forms` reads
  `featured_image_shared_uuid`, version saves take only what the params carry,
  and new translations start on the shared one.
- `featured_image_override_uuid` is in the content-data whitelist, the file
  guard, the orphan check, media adoption and the stale fixer's merge.
- The light/dark `<Image>` pair inside a Grid: its sheet uses `!important`, so
  the grid's `display:block` does not show both.
- SVG and renamed files are refused by their bytes, before anything is stored.

## Tests

`web/editor_body_uploads_test.exs` (real files in a local bucket), plus cases in
`web/editor_status_row_test.exs` and `renderer_grid_test.exs`. The test endpoint
got a `pubsub_server`, which LiveView's upload channel needs. `/tmp/` (ExUnit's
`:tmp_dir`, used by `body_images_test.exs`) is ignored by git.
