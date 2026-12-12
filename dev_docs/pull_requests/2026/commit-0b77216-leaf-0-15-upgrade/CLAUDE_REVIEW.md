# Commit `0b77216`: Lib upgrades (Leaf 0.14.2 to 0.15.0)

**Reviewer**: Claude
**Status**: Committed directly to `main` (no pull request), reviewed as one
**Commit**: `0b77216`
**Date**: 2026-12-12

## Scope

The commit raises the Leaf requirement from `>= 0.14.2 and < 1.0.0` to `~> 0.15`, locks 0.15.0, passes `html_mode` to the editor, refreshes the `leaf` catalogue (61 new strings in ten locales) and shortens the notes on the requirement in `mix.exs`, `AGENTS.md`, `README.md` and the pin test.

The review compared Leaf 0.14.2 with 0.15.0 (server code and `leaf.js`) and asked of each change what it does to this editor and to the public page. Leaf's interface was read from its template and script; nothing was tried in a browser.

## Fixed

| # | Severity | Finding | Resolution |
|---|---|---|---|
| 1 | BUG - HIGH | **A video added "By URL" was shown in the editor and missing from the public page.** Until 0.14.2 Leaf's video button sent the request to the editor, which opened the `<Video>` form. In 0.15 the button is a menu, "Upload" and "By URL", and the slash menu has "Video from URL". Both new entries open Leaf's own dialog and write `<video src="…" controls playsinline></video>` into the body. The public renderer removes every author `<video>` (a deliberate rule of `Renderer.Sanitizer`), so the reader got an empty paragraph. A writer holding a YouTube link would pick "By URL" first. | Leaf's own video entries are denied in every document (`Collaborative.deny/1` always carries `:video`), and the toolbar has the editor's own Video button (`phk-video`), which opens the same form as before. Leaf has no switch for the URL entry alone. Denying `:video` removes entries and strips nothing from a stored body: `Leaf.strip_denied/2` strips links and images only, and a test pins that. The room is joined with the same list. |
| 2 | BUG - MEDIUM | **A table heading stayed on the left of a centred or right-aligned column.** 0.15's table menu aligns a column with one click (`\| :---: \|`). The renderer gives every `th` the class `text-left`, which beats the `align` attribute comrak writes, so the cells moved and their heading did not. The renderer has always done this; before 0.15 the alignment had to be typed in Markdown mode. | A heading cell with `align="center"` or `align="right"` gets `text-center` or `text-right`. Render cache version `v20`. |
| 3 | IMPROVEMENT - MEDIUM | **The notes gave a wrong reason for the new floor and dropped the real one.** `AGENTS.md` said the requirement is `~> 0.15` "to match core"; core 3.11.0 asks for `~> 0.14`. The reason for 0.15 is the `html_mode` attribute: the HTML tab is opt-in from 0.15 and an older Leaf does not declare the attribute. `mix.exs` and the pin test had lost their explanation altogether. | `AGENTS.md`, `mix.exs` and the pin test say why 0.15 is the floor, and `AGENTS.md` describes the video entries. |
| 4 | IMPROVEMENT - MEDIUM | **`mix precommit` failed on the commit, at `mix hex.audit`.** Two locked transitive packages carry advisories: `hpax` 1.1.0 (three, in HPACK encoding) and `decimal` 3.2.0 (`Decimal.parse/1` on a long run of fraction zeros). The advisories may be newer than the commit; the lock was the place to fix them either way. | `mix.lock` takes `hpax` 1.1.1 and `decimal` 3.2.1, the patched releases, within every requirement. |

The new tests fail on the commit's own code: the denied video entries, the Video button, the stripping check and the heading alignment.

## For the author

- **`/video` is gone from the slash menu.** Leaf ties the slash menu's "Video" entry to the same switch as "Video from URL". If Leaf gains a way to send "By URL" to the host, or to turn that entry off, the denial in `Collaborative.deny/1` can go and Leaf's own button can return.
- **IMPROVEMENT - MEDIUM, predates the commit: a callout is published as a plain quote that starts with `[!NOTE]`.** Leaf's Callout tool writes `> [!NOTE]`, and the renderer does not turn on comrak's alerts. The tool was in the toolbar before 0.15; the slash menu now lists it among its first block entries. Rendering it needs the extension, the allow-list and styles, so it is left as a renderer change of its own.
- **IMPROVEMENT - MEDIUM, predates the commit, not tried in a browser: a post that uses Superscript, Subscript or Details opens in Markdown mode the next time.** Those tools write HTML tags (`<sup>`, `<sub>`, `<details>`), and `Editor.__raw_html_content__?/1` sends any body with a lowercase tag to Markdown mode. The guard was written when Leaf lost such tags; Leaf's 0.14.2 notes say it keeps the ones it writes itself. Whether the guard can let them through needs a look in a browser.
- **NITPICK:** the subject "Lib upgrades" does not start with one of the verbs the commit rule lists (`Update …`).

## Checked and sound

- **`html_mode={:html_mode not in @leaf_deny}`** restores the HTML tab outside live editing, which 0.15 would otherwise remove. `editor_collab_test.exs` ("with live editing off there is no room and HTML mode stays") fails without the line.
- **Catalogue.** `priv/gettext/leaf.pot` is byte-identical to the copy in Leaf 0.15.0, and every string Leaf translates is in it. All 61 new strings are translated in the nine non-English locales, with their placeholders.
- **Leaf internals.** `leaf_internals_conformance_test.exs` passes on 0.15.0. What changed underneath: `Room.leave/2` releases its monitor, the awareness handler was split into functions, and preserved-tag tokens get a prefix the document does not contain. None of it changes a call this module makes.
- **Leaf's sanitizer** no longer lets `data-*` and `contenteditable` through from author HTML in the editor. The public renderer already drops author `data-*`, so nothing a reader sees depends on it.
- **The other new editing features render publicly as in the editor:** a list that starts at another number, heading levels 4 to 6, task lists, details, spoilers and "Image from URL" (a Markdown image).
- **Pin test.** `~> 0.15` refuses 0.14.x and 1.0.0 and admits later 0.x minors.
- The suite passed on the commit as it stood (3,713 tests, 0 failures) and passes with the fixes (3,717 tests, 0 failures); `mix precommit` is clean.
