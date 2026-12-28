# Release review 0.24.0 — second pass

- **Range:** `v0.23.0..8a53ab2` plus the uncommitted release prep (the `@version`
  bump, the CHANGELOG entry, the README and format-doc additions, and the first
  reviewer's fixes)
- **Reviewer:** Mistral Vibe, 2026-12-28
- **Scope:** verification of every fix in `CLAUDE_REVIEW.md`, the prepared diff
  line by line, and each user-facing claim in the CHANGELOG / README /
  `phk-publishing-format.md` against the code it describes. The committed range
  itself was reviewed per part in `dev_docs/pull_requests/2026/`; this pass
  re-checks the sum and the release prep, not every line of the 20k-line diff.

## Verified — the first reviewer's fixes

- **Trashed duplicate revived (`body_images.ex`).** The fix sits in `store/4`,
  the one function both the paste (`store_data_url/3`) and the drop
  (`store_path/3`) paths funnel through, and it is the only `:duplicate`
  handler in `lib/`. Core 3.14.1's `Storage.revive_duplicate/1` matches the use
  case exactly (its own doc names "bytes someone trashed and is now uploading
  again"; core's media selector calls it the same way), restores into no folder
  so the caller's filing gives it one — and the editor does file afterwards, by
  uuid (`file_into_group_folder` after `insert_body_images`), so a revived
  picture lands in the group's default folder like a fresh upload. A restore
  that cannot happen (a managed library's row) still returns the trashed uuid,
  but that is core's documented contract, and a raise inside the call is caught
  by `store/4`'s rescue and answers `:storage_failed` — never a silently broken
  image. The new test in `editor_body_uploads_test.exs` passes.
- **`media_title/1` keeps generic names.** Exactly two call sites exist — the
  Audio dialog's title (`editor.ex`) and `audio_component_markup/1` — and image
  alt text goes through `alt_from_file/1`, so keeping "01" as a track title
  cannot put "IMG_1234" back into a picture's alt. The missing-file and
  empty-after-cleaning fallbacks still answer `"Image"`, byte-for-byte the old
  behaviour. `media_names_test.exs` passes and does not contradict
  `helpers_test.exs` (whose no-DB fallback `alt="Image"` is unchanged).
- **The `capture` regex.** Traced by hand against `clean_filename/1`'s pipeline
  (apostrophes are stripped before the regex sees the name): "Capture the flag"
  is kept, while "capture", "capture 12", "capture2026" and "Capture d'écran
  2026" (→ "Capture décran 2026", matched by `d.?[ée]cran`) are generic. No
  false positive found for names that merely start like a generic one.
- **The comment move in `editor.ex`** is comment-only; the docs additions were
  checked claim by claim (below).

## Checked against the code, no finding

- **Dependency claims.** v0.23.0's `mix.exs` had `phoenix_kit >= 3.12.0` and
  `mdex ~> 0.13`; the prepared one has `>= 3.14.1 and < 4.0.0` and
  `>= 0.15.2 and < 1.0.0`, Leaf still `~> 0.15` — the CHANGELOG's "from 3.12.0
  to 3.14.1" / "from 0.13 to 0.15.2" / "Leaf stays at ~> 0.15" are all exact.
- **Upload claims.** 5 MiB paste / 20 MiB drop (`@max_bytes` /
  `@max_upload_bytes`), 20 files (`max_entries: 20`), PNG/JPEG/GIF/WebP/AVIF by
  content (`@formats`, `Sniff`) — all as the CHANGELOG and README say.
- **Grid claims.** `columns` 1–6 default 3, `columns_sm` default `min(2,
  columns)` clamped to `1..columns`, `gap` rem/em/px capped at 4rem/4em/64px
  default 1rem, `ratio` `W/H` whole numbers 1–32, `fit` cover unless "contain",
  the `large` rendition by default (`Map.put_new("file_variant", "large")`),
  unresolvable pictures left out and an empty grid rendering nothing — every
  line of the new `phk-publishing-format.md` section matches `render_grid/2`,
  `grid_gap/1`, `grid_ratio/1` and `grid_cells/1`.
- **Reserved slugs.** The upgrade note's list is `@core_route_segments` plus
  `@reserved_route_words` verbatim, and the admin path clause matches
  `core_route_segment?/1`.
- **"This module adds no migration."** `migrations.ex` is untouched in
  `v0.23.0..HEAD` and in the working tree.
- **Render cache v22** matches `@cache_version`.
- **Gettext catalogues are complete:** every `gettext("…")` msgid in `lib/`
  has an entry in `priv/gettext/en/LC_MESSAGES/default.po` (the one apparent
  miss, "month abbreviation", is a `pgettext` with a msgctxt, present).
- **A bare `&` in a file name** (e.g. "Tom & Jerry.mp3" → an Audio title)
  round-trips safely: self-closing components are attribute-parsed by regex
  (`parse_xml_attributes/1`), block components go through
  `escape_bare_ampersands/1` before Saxy, and the editor's `ComponentDialog`
  parses tags by regex too. `clean_filename/1` already strips the characters
  that could break out of the attribute (`"'<>`, CR/LF).
- **The grapheme-cap landmine does not apply:** `clean_filename/1`'s
  `String.slice(0, 100)` counts graphemes, but no codepoint-counting
  `validate_length/3` consumes its output — it lands in component attributes
  inside the body text and in the Audio dialog's title, neither schema-
  validated.
- **Test conventions.** The new `media_names_test.exs` uses `DataCase`, which
  self-tags `:integration` (so it skips without a database), lives in the
  existing `web/editor/` directory, and its fixtures insert through the sandbox.

## Findings

None new. The first reviewer's "Not changed" items stand as recorded there
(core's sitemap listing a reserved-slug group's addresses is named in the
CHANGELOG's upgrade notes).

## Gate

- `mix test`: 2 doctests, 3840 tests, 0 failures (4 excluded) on the re-run.
  The first full run had exactly one failure, which passed in isolation
  (`mix test --failed`) and in the re-run — the sandbox/activity-log timing
  flake pattern AGENTS.md documents, not a regression from the prepared
  changes. The two new/changed test files also pass on their own
  (`media_names_test.exs` 3 tests, `editor_body_uploads_test.exs` 7 tests).
- `mix precommit`: clean (EXIT=0) — compile with warnings as errors, format
  (no file changed), credo --strict (6525 mods/funs, no issues), dialyzer
  (17 errors, all in `.dialyzer_ignore.exs`), `deps.unlock --check-unused`
  and `mix hex.audit` ("No retired or security advisory packages found").

## For the release

`@version` is 0.24.0 and the CHANGELOG entry is dated 2026-12-28 (today). Per
the maintainer's instruction this pass commits only the review work; the
version bump and CHANGELOG entry stay uncommitted for the release commit. Not
tagged, not published.
