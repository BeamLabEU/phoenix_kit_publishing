# PR #75 — Add image grids, picture uploads into the body and per-language featured images

**Author:** mdon · **State:** merged 2026-12-22 (`dfd2f4d`), review fixes on top in `e3b9c33` · **Reviewed:** 2026-12-22 · **Reviewer:** Vibe (Mistral)

~12k changed lines (much of it gettext catalogues). Another agent reviewed the PR
before the merge and fixed 7 findings on top of it; this review re-examined the
merged state on main (HEAD `e3b9c33`) with parallel deep-review passes over the
grid/renderer/sanitizer, the upload plumbing, and the media/file-guard/API
surfaces. Every finding was verified against the producing and consuming code.

**Verdict:** sound; the prior review caught the upload-flow issues. This pass
found and fixed **1 high / 6 medium** problems it missed, plus smaller
improvements; the rest are documented with reasons. Several fixes are shared
with the PR #72 review (same code paths) and are listed there in full.

## Fixed in this review (PR #75 areas)

### BUG - HIGH: pictures in flight could be inserted into an unrelated post
`same_body_doc?/2`'s nil-uuid clause equated an unsaved draft with ANY post of
the same version and language (details and fix in the PR #72 review doc): drop
pictures on a new draft, navigate to an existing post, and they landed in that
post's body. Fixed with a per-draft nonce plus the uuid the draft became.
Pinned by two new tests in `web/editor_body_uploads_test.exs`.

### BUG - MEDIUM: a bare `&` in a block-form component turned it into an error box
Block-form components go through Saxy; a bare `&` (a query string's, most
often — signed CDN URLs, YouTube `&t=`) raised a parse error and rendered
"Error rendering component", while the self-closing form tolerated it. The
block path now escapes non-entity ampersands. Pinned in
`page_builder/video_component_test.exs` (fails on old code).

### BUG - MEDIUM: scroll-gallery keyframe names collided across galleries
The `gid` hash omitted `strands`, which the per-card keyframes depend on; two
scroll galleries differing only in strands shared keyframe names and CSS
last-wins made the first animate on the second's geometry. Fixed; pinned in
`renderer_gallery_test.exs` (fails on old code).

### BUG - MEDIUM: body-ref regex drift (orphan check / adoption vs file guard)
`FileReferences` and `MediaAdoption` missed `file_uuid = "…"` (whitespace around
`=`) that Saxy accepts, the page renders and `PostAccess.FileGuard` protects —
so core's orphan-deletion job could delete a file a live post shows. Both
scanners now allow the whitespace. Pinned in `media_adoption_test.exs`.

### BUG - MEDIUM: the machine API accepted another library's file as an image id
`API.Common.existing_file/2` never checked the file's library despite the tool
docs; a hidden private library's file could become a public featured image
through a forged id. Fixed to mirror core's convention. Pinned in
`api/update_post_test.exs` (write and dry run, three image fields).

### BUG - MEDIUM: a paste while the body was not editable was silently discarded
The paste handler refused early without storing or telling the writer; the drop
path stores and warns. The early refusal is gone, the arrival warning now
distinguishes "another document" from "cannot be edited right now", and the drop
area is not offered while `readonly?`/ `translation_locked?`.

### BUG - MEDIUM: auto-trash "emptiness" ignored the new and legacy image keys
`content_empty?/1` checked the issue-#74 override but not the legacy V1
`featured_image_uuid`/`featured_image_id` or an OG `image_uuid` (and the version
check ignored `audio_uuid`) — image-only rows were auto-trashed while
`FileReferences` protects those files. Fixed; three tests in
`integration/stale_fixer_test.exs`.

### IMPROVEMENT - MEDIUM: the API reported a stored blank featured image as `""`
Answered `null` at the API boundary now (the mapper's deliberate ""-wins
semantics left untouched). Pinned in `api/get_post_test.exs`.

### NITPICK: the paste temp file was predictable and written non-exclusively
Strong-random name, `[:exclusive]` create. Also: a map-shaped group param no
longer 500s the update (`integration/groups_test.exs`).

## Found, not fixed (with reasons)

- **IMPROVEMENT - MEDIUM: a drop is stored inside the LiveView process** (up to
  20 × 20 MB sequentially in `consume_uploaded_entry`). The pre-merge review
  already declined this (core's picker does the same; moving it off-process
  means copying each temp file first). Agreed — left as is.
- **IMPROVEMENT - MEDIUM: `body_upload_doc` is sticky across drop batches** — a
  second batch dropped after a switch keeps the first batch's document tag and
  is lost with a misleading warning. Safe direction; per-batch tagging needs
  per-entry metadata LiveView uploads do not offer directly.
- **IMPROVEMENT - MEDIUM: pictures arriving mid hand-over are silently not
  inserted** (the grid branch's `open_component_dialog` refuses while
  `awaiting_buffer_ref` is armed, returning the socket unchanged). The writer
  saw the progress bars finish. A warning flash in that branch would close it;
  left for the author alongside the sticky-batch item.
- **IMPROVEMENT - MEDIUM: `featured_image_override_id` validation is untested in
  the API tools** — partially addressed: the new other-library test covers
  `featured_image_override_id` through update_post; set_translation still lacks
  a junk-id case.
- **NITPICKs noted:** the 60 s file-guard fail-open window right after the V4
  migration; a self-closing `<Grid/>` vanishes silently; `render_grid`'s rescue
  shows an error box while `render_gallery`'s returns ""; only the first upload
  failure's reason is flashed; an explicit `alt=""` is dropped when a form is
  re-saved (pre-merge review's list); a promoted legacy excerpt can show under
  the primary language's title (pre-merge review's list).

## Investigated and rejected

- **Quote-aware grid/component scanners (`>` inside a quoted attribute value).**
  Implemented, then reverted: `showcase_test.exs` pins the truncating `[^>]*`
  scan house-wide as a deliberate safety limit (the parse degrades to an empty
  attribute rather than emitting raw values). Recorded here so it is not
  re-reported as new.
- **Normalizing `PublishingVersion.get_featured_image_uuid/1`'s `""`** — the
  mapper deliberately relies on `""` being truthy (explicit clear beats the
  legacy V1 fallback). Fixed at the API boundary instead.
- **The pre-merge review's "drop stored in the LiveView process"** — accepted
  design, matches core's picker.

## Checked, fine

- The override does not leak into the shared image; `featured_image_override_uuid`
  is in the content-data whitelist, the file guard, the orphan check, media
  adoption and the stale fixer's merge; read fallback requested → primary →
  first available; blank/absent override means the shared image.
- `@grid_css` is in `@constant_style_blocks` and survives `resolve_post_links`;
  `filter_style_properties: nil`; grid clamps (columns 1–6, gap, ratio, fit);
  the light/dark `<Image>` pair inside a grid; author vs page sanitizer
  profiles.
- Upload limits and sniffing: 5 MB paste pre-check math, 20-file cap ordering,
  20 MB drop double-check, SVG/renamed files refused by bytes, injection
  sanitizers on uuid/alt/filename, the picture-list bounds checks.
- FileGuard invalidation wiring (regenerate/invalidate on every node, erase-only
  CacheSync, fail-closed on a raising build); `public_refs` pre-filter
  correctness; default-media-folder key discipline (`default_media_folder_uuid`,
  hooks win when configured); listing `language_featured_images` built from the
  ACTIVE version's contents (no draft leak).

## Tests

All fixes carry regression tests verified to FAIL on the pre-fix code (by
stashing the fix and re-running): editor_body_uploads (2), video_component (1,
bare &), renderer_gallery (1), media_adoption (1), api/update_post (1),
api/get_post (1), stale_fixer (3, shared with the #72 doc),
integration/groups (1).
