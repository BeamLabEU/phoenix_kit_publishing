# PR #72 — Publishing revamp: live editing, publish flow, scheduled releases, settings drawer, component forms, site time zones

**Author:** mdon · **State:** merged 2026-12-11 (`458b3b2`, "with the review's fixes") · **Reviewed:** 2026-12-22 · **Reviewer:** Vibe (Mistral)

The revamp is ~14k changed lines under `lib/`. Another agent reviewed it before the
merge and fixed 17 findings; this review re-examined the merged state on main
(HEAD `e3b9c33`) with seven parallel deep-review passes (live editing, scheduled
releases, the editor core, rendering, presence, uploads, media/API), every finding
verified against the producing and consuming code before being reported or fixed.

**Verdict:** sound overall — the prior review caught the severe issues. This pass
found and fixed **4 high / 9 medium** problems the earlier review missed, plus
smaller improvements; the rest are documented below with reasons.

## Fixed in this review

### BUG - HIGH: a field save carrying only `og_title` erased the stored OG description and image
`Posts.put_og_overrides/2` rebuilt the whole `content.data["og"]` map from the
save's params whenever ANY `og_*` key was present. An existing post's save
carries only the fields this editor changed
(`Web.Editor.Persistence.fields_to_save/1` → `Map.take(form, changed)`), so
editing only the OG title silently deleted the stored description and image
override. Fixed key-by-key: an absent key keeps its stored value, a present
blank clears only that key, an empty map drops `og`. The machine API is
unaffected — `API.Common.og_params/2` already sends all three keys whenever it
sends any. Pinned by two new tests in `integration/og_override_test.exs`.

### BUG - HIGH: the blank-title guard read the caller's form-mirrored status, not the row
`do_update_post_in_db` computed `new_status` from `post.metadata[:status]` — a
mirror of the editor's form. An editor whose form still said "draft" while a
colleague had published through a path that broadcasts no field save (machine
API `publish_post`, the listing page) could save a blank primary title straight
onto the live version. The validation now runs inside the save transaction,
under the post row lock, against the status the save leaves in effect
(`effective_status/2`: the params' status, a demotion the live version refuses,
else the row's own status) and against the title actually written. Pinned by
`update_post_publish_test.exs` ("a blank title is refused on a version the
caller's map still mirrors as draft") — fails on the old code, passes now.

### BUG - HIGH: a click waiting on a Leaf flush could write the old document's text into the new one
The `pending_after_flush` clause matched a flush reply without checking whether
the document had been replaced since the click armed it. If
`set_editor_content/2` ran in between (an AI-translation hand-over, a version
deletion, a refused-body reload), the reply carried the OLD document's markdown
and `apply_flushed` wrote it into the new document's assigns — autosave then
wrote it into the new row. Fixed with a hand-over generation counter:
`set_editor_content/2` bumps `handover_generation`, `after_flush/2` records the
generation the click armed at, and the pending clauses (flush replies and
`collab_settled`) honor the reply only while the generations match — a stale
reply drops the click with a warning flash. A click made while an earlier
hand-over is still unanswered keeps working (its generation is current), which
the house tests pin (`editor_switch_content_test.exs`,
`editor_body_conflict_test.exs`).

### BUG - HIGH: pictures in flight could be inserted into an unrelated post
`same_body_doc?/2`'s nil-uuid clause equated an unsaved draft `{nil, v, lang}`
with ANY post of the same version and language: drop pictures on a new draft,
navigate to an existing post (same LiveView, uploads survive `handle_params`),
and they were inserted into that post's body. Two unsaved drafts collided the
same way. Fixed with a per-draft identity: each new-post mount mints a
`draft_nonce` (used in `body_doc/1` while the post has no uuid), and the first
save records the uuid the draft became (`draft_became_uuid`, set in
`handle_post_update_result` and `adopt_created_post`). The clause now matches
only THE draft that became that uuid. Pinned by two new tests in
`web/editor_body_uploads_test.exs` (cross-post and cross-draft) — both fail on
the old code; the pre-existing first-save test still passes.

### BUG - MEDIUM: auto-trash bypassed the pending-release clearing
`StaleFixer.trash_if_still_empty/1` trashed through a plain
`DBStorage.update_post`, while `DBStorage.trash_post/1` runs
`clear_pending_releases!/2` in the same transaction. An auto-trashed post kept
its `scheduled_at` marker, so a restore before the release time let the worker
(or the read catch-up) publish the discarded draft. Fixed: the auto-trash clears
the markers in its own transaction. Pinned in `integration/stale_fixer_test.exs`.

### BUG - MEDIUM: auto-trash "emptiness" ignored audio, OG images and legacy per-language images
`version_empty?/2` checked only `featured_image_uuid`; `content_empty?/1` only
the issue-#74 override. A version whose only payload was `audio_uuid`, or a
language row holding only a legacy V1 `featured_image_uuid` / `featured_image_id`
or an OG `image_uuid`, was judged empty and auto-trashed after the grace period —
while `FileReferences` protects exactly those files from orphan deletion. Both
checks now mirror the protected reference set. Three new tests in
`integration/stale_fixer_test.exs`, all failing on the old code.

### BUG - MEDIUM: the public `/v/N` route bypassed the scheduled-release catch-up
`render_browsable_version` read its version directly and never ran the
`ScheduledRelease` catch-up that the main post path runs in `fetch_released/3`.
With Oban not running, a post reached only through `/v/N` stayed unreleased
indefinitely. Fixed with a `read_released/4` mirroring `fetch_released/3`.
Pinned in `web/controller/version_access_gate_test.exs` (fails on old code).

### BUG - MEDIUM: the status dialog fingerprint omitted `published_at`
`Status.fingerprint/1` remembered `{active_version_uuid, post_date, post_time,
status, scheduled_at}` — no `published_at`. A colleague's date save broadcasts
`post_fields_saved` with `"published_at"` and marks the dialog stale, but the
fingerprint comparison no-opped, so Confirm wrote the dialog's stale date over
the colleague's new one. `version.published_at` is now in the fingerprint.

### BUG - MEDIUM: a paste while the body was not editable was silently discarded
The `{:leaf_paste_image, …}` handler refused early
(`not can_insert_into_body?(socket) -> {:noreply, socket}`) — the picture was
never stored and the writer heard nothing, unlike the drop path which stores
and warns. The early refusal is gone; the arrival check now splits its warning
into "the text open now is another one" (document mismatch) and "this text
cannot be edited right now" (locked), and the drop area's `:if` now includes
`readonly?`/`translation_locked?` so it is not offered while locked.

### BUG - MEDIUM: body-ref regex drift between the orphan check, the adoption and the file guard
`FileReferences` and `MediaAdoption` matched `file_uuid="…"` only, while
`PostAccess.FileGuard` allows `file_uuid\s*=\s*"…"`. Saxy accepts the spaced
form, so such a body renders and the guard protects the file — but the orphan
check and the adoption did not see the reference, and core's orphan-deletion job
could delete a file a live post shows. Both scanners now allow the whitespace.
Pinned in `media_adoption_test.exs` (fails on old code).

### BUG - MEDIUM: the machine API accepted another library's file as an image id
`API.Common.existing_file/2` read `Storage.get_file/1` — a plain `repo.get` with
no library check — despite the tool docs promising media-library files. A hidden
private library's file could become a post's public featured image through a
forged id. Fixed to mirror core's own convention (`is_nil(library_uuid) or
Libraries.media?(library_uuid)`). Pinned in `api/update_post_test.exs` for
`featured_image_id`, `og_image_id` and `featured_image_override_id`, write and
dry run (fails on old code).

### BUG - MEDIUM: scroll-gallery keyframe names collided across galleries
The `gid` hash omitted `strands`, but the per-card keyframes depend on it
(phase = strand/strands). Two `motion="scroll"` galleries on one page differing
only in strands shared a gid; their same-named `@keyframes` collided and CSS
last-wins made the first gallery animate on the second's geometry. `strands` is
now in the hash. Pinned in `renderer_gallery_test.exs` (fails on old code).

### BUG - MEDIUM: a bare `&` in a block-form component turned it into an error box
Block-form components go through Saxy, a strict XML parser: a bare `&` (a query
string's, most often) raised a parse error and the whole component rendered
"Error rendering component", while the self-closing form of the same tag — read
by regex — tolerated it. `render_page_builder_block` now escapes ampersands that
do not already begin an entity (real entities pass through untouched). Pinned in
`page_builder/video_component_test.exs` (fails on old code).

### IMPROVEMENT - MEDIUM: `reconcile_post_status/1` reintroduced the non-CAS pointer clear
The dead-ish public export cleared `active_version_uuid` unconditionally from a
possibly-stale snapshot — the exact race `fix_active_pointer_cas` was built to
prevent. It now uses the same `cas_clear_pointer/3` (compare-and-swap plus the
audit entry).

### IMPROVEMENT - MEDIUM: the API reported a stored blank featured image as `""`
The clear path can store `""` (an explicit clear that deliberately wins over the
legacy fallback on the module's own surfaces — the mapper reads it truthy on
purpose, so the accessor was left alone); the API boundary now answers `null`.
Pinned in `api/get_post_test.exs`.

### NITPICK: a map-shaped group param 500'd the update
`String.trim(to_string(value))` raised `Protocol.UndefinedError` on a crafted
`group[name][x]=1`. Non-binary names are refused (`:invalid_name`), non-binary
slugs ignored. Pinned in `integration/groups_test.exs`.

### NITPICK: the paste temp file was predictable and written non-exclusively
`System.unique_integer` in a shared `TMPDIR`, written with `File.write!/2`
(which follows symlinks). Now a strong-random name created with `[:exclusive]`.

### NITPICK: `VisitorTable.first_view_today?/3`'s default day was UTC
Every production caller passes the site's day; the default now does too, so a
future caller that omits it cannot count on UTC days. (The sweep keeps its UTC
default — it runs on the UTC clock.)

## Found, not fixed (with reasons)

- **BUG - MEDIUM: `record_live_body_edit/5`'s row coalescing is defeated by a
  second editor.** The WHERE clause coalesces against the row's single
  `updated_by_uuid`, so two alternating editors flip it and every contributing
  keystroke issues an UPDATE. True per-editor coalescing needs per-{post, editor}
  state (an ETS table on the `VisitorTable` pattern); not done here to avoid new
  shared state in a review pass. Documented for the author.
- **IMPROVEMENT - MEDIUM: an in-transaction live-stash keep is never announced.**
  `LiveStash` skips the `{:publishing_live_stash, doc}` broadcast inside a
  caller's transaction ("the editors are told once that commits, by the caller"),
  but no caller broadcasts after commit — other editors' kept-copy panels can
  stay stale. Fixing it means threading a "stash changed" signal out of
  `Posts.update_post/4` to an after-commit broadcast; left for the author.
- **IMPROVEMENT - MEDIUM: the render-cache key omits the dark-theme list.** The
  dark-image sheet is generated at render time from core's theme config and
  appended into the cached HTML, but no token folds that input into the key; a
  host theme change serves the old sheet until a content edit or the 24 h TTL.
  Same token pattern as `:sf`/`:np` would close it.
- **IMPROVEMENT - MEDIUM: two raw `Process.send_after(self(), :autosave, 500)`
  sites bypass the tracked `:autosave_timer`** (`Collaborative.keep_local/2`,
  `Persistence.take_stored_body/1`), so a switch cannot cancel them. Routing
  them through the tracked timer means moving the timer helpers to a shared
  module (a compile-cycle risk between `Web.Editor` and its submodules); left
  for the author.
- **IMPROVEMENT - MEDIUM: `body_upload_doc` is sticky across drop batches.** A
  second batch dropped after a switch keeps the first batch's document tag and is
  lost with a misleading warning. Safe direction; per-batch tagging needs
  per-entry document metadata LiveView uploads do not offer directly.
- **IMPROVEMENT - MEDIUM: last-XFF-hop trust is unconditional** (`Views`): with
  the app directly reachable, a forged header mints a new visitor per request.
  This is the documented design in AGENTS.md (the setting exists to turn dedup
  off); noted, not changed.
- **From the pre-merge review's "for the author" list, still open:** a spoiler
  containing a hashtag or URL is published in plain text (spoilers are paired
  after linkify); the component form refuses link shapes that render today;
  only Feature re-checks the permission among the post-list events (predates the
  PR); the stale sweep merges a legacy row from a up-to-100-post snapshot.
- **NITPICKs noted:** `Collab.document_removed/3` no-ops on a nil version its
  `@spec` allows; `Collab.Store`'s `expected(nil)` fails open silently; the
  process-dictionary eviction flags can survive an exception path;
  `discard_live_stash` reads `room_open?` before the locks; a self-closing
  `<Grid/>` vanishes silently; the file-guard index has a 60 s fail-open window
  right after the V4 migration; `flash_body_image_failures` shows only the first
  failure's reason.

## Investigated and rejected

- **Quote-aware component scanners (`>` inside a quoted attribute value).** One
  review pass flagged that `[^>]*` attribute reads truncate a tag at a `>` inside
  quotes (`<Image alt="5 > 3" file_uuid="u"/>` loses its `file_uuid`). A
  quote-aware pattern was implemented and then REVERTED:
  `showcase_test.exs` pins the truncating behavior house-wide as a deliberate
  safety limit ("an attribute value containing '>' closes the tag early
  (house-wide limit) … the parse degrades to an empty attribute — it must never
  emit the raw value into markup"). The house decision stands; the finding is
  recorded here so it is not re-reported as new.
- **Normalizing `PublishingVersion.get_featured_image_uuid/1`'s `""` to nil** —
  one review pass suggested it, but the mapper deliberately relies on `""` being
  truthy ("a stored `\"\"` is an explicit cleared value that wins" over the
  legacy V1 fallback). Changed at the API boundary instead; the accessor and the
  mapper semantics are untouched.

## Checked, fine

- The digest check in `Collab.Store` cannot silently overwrite unseen text; lock
  ordering (document lock → post row lock) has no cycle; the 3 s lock-timeout
  hand-off converges; stash eviction arithmetic matches the AGENTS.md spec.
- Scheduled releases: marker drop on every status change, `:release_of` re-check
  under the publish lock, Oban uniqueness/snooze semantics, oldest-first release.
- The editor's field-save discipline ("a save without content/title/slug leaves
  that column alone"), `update_meta`'s `_target`-only rule, slug lock, PubSub
  string version scopes, render change-tracking, presence feature detection.
- Stylesheet-tail recognition (`@constant_style_blocks`) covers every generated
  sheet including `@grid_css`; the sanitizer profiles; grid clamps; `Video`'s
  scheme checks; the file-guard invalidation wiring; the default-media-folder key
  discipline; the read fallback chain.
- Upload limits: the 5 MB paste pre-check math, the 20-file cap ordering, the
  20 MB drop double-check, byte sniffing (SVG refused), injection sanitizers.

## Tests

All fixes carry regression tests that were verified to FAIL on the pre-fix code
(by stashing the fix and re-running): og_override (2), update_post_publish (1),
stale_fixer (3), media_adoption (1), api/update_post (1), api/get_post (1),
video_component (1, bare &), renderer_gallery (1), version_access_gate (1),
editor_body_uploads (2), integration/groups (1). The flush-guard and fingerprint
fixes are covered by the existing editor/status suites (a browser and a second
node would be needed to reproduce the original races directly); the generation
guard was validated against the house's pinned hand-over flows
(`editor_switch_content_test.exs`, `editor_body_conflict_test.exs`).
