# Commit `a599a01`: Lib upgrades (MDEx 0.15.1 to 0.15.2, Leaf 0.15.0 to 0.16.0)

**Reviewer**: Claude
**Status**: Committed directly to `main` (no pull request), reviewed as one
**Commit**: `a599a01`
**Date**: 2026-12-16

## Scope

The commit changes `mix.lock` only. Packages this module calls directly: `mdex` 0.15.1 to 0.15.2 (with `mdex_native` 0.3.7 to 0.4.0), `leaf` 0.15.0 to 0.16.0, `phoenix_kit_ai` 0.32.0 to 0.33.0, `oban` 2.24.2 to 2.24.3, `phoenix` 1.8.18 to 1.8.19, `phoenix_live_view` 1.2.16 to 1.2.18 and `postgrex` 0.23.0 to 0.23.1. The rest are transitive (`hackney`, `h2`, `quic`, `webtransport`, `certifi`, `mint`, `earmark_parser`, `yaml_elixir`).

The review ran the suite on the commit, read each package's release notes, and compared Leaf 0.15.0 with 0.16.0 and MDEx 0.15.1 with 0.15.2 in source. Nothing was tried in a browser.

## Fixed

| # | Severity | Finding | Resolution |
|---|---|---|---|
| 1 | BUG - HIGH | **Public pages lost the inline styles the renderer's own components write, and the suite failed on the commit (20 of 3,711 tests).** MDEx 0.15.2 gives its HTML cleaner a default list of allowed CSS properties (`filter_style_properties`) and drops every declaration outside it. The list has no `margin`, no `position`, no `aspect-ratio` and no custom properties. `Renderer.Sanitizer` cleans the assembled page with that cleaner, so the `<Gallery>` helix lost every `--pk-hx-*` variable (its cards have no place on the strand), `<Showcase>` lost `--pk-sc-overlap`, `--pk-sc-shade`, `--pk-sc-fade` and `--pk-sc-height`, and the stretch wrapper (`stretch="…"`, `align="wide"`, `align="full"`) was left with `style=""`, so nothing reached past the text column. An author's own `<div style="margin:…">` lost the margin. The cleaner also rewrites what it keeps: a style with one dangerous declaration came out with the rest of the attribute intact, where this module's rule (`style_value_safe?/1`) drops the attribute whole. | The cleaner is called with `filter_style_properties: nil`, which MDEx documents as the way back to the earlier behaviour. `style_value_safe?/1` is again the one rule and a style is kept or dropped as written. The 20 tests pass again. |
| 2 | BUG - MEDIUM | **The fix needs a floor, and the published 0.23.0 has none.** An MDEx before 0.15.2 validates the cleaner's options and refuses `filter_style_properties` as unknown, so with the option passed and `{:mdex, "~> 0.13"}` a host on MDEx 0.15.1 or older would raise on every public post. | The requirement is `>= 0.15.2 and < 1.0.0` (the ceiling as before), with the reason in `mix.exs`, `AGENTS.md` and the README. `test/mdex_pin_conformance_test.exs` pins the requirement and, on the locked MDEx, that custom properties and margins survive both profiles unchanged and that an unsafe declaration still takes the whole attribute. |
| 3 | IMPROVEMENT - MEDIUM | **Nothing said that the editor's own controls are translated again.** 0.23.0 removed this module's translations of Leaf's toolbar, menus and dialogs, and they showed in English. Leaf 0.16 ships its own catalogue and, given neither a backend nor a `locale`, reads it in Gettext's global locale. Core sets that locale on every admin page, and Leaf has a catalogue for each of the nine non-English languages this module ships. The notes still described the English state only. | `AGENTS.md` and the README say what Leaf 0.16 brings. A new test in `gettext_catalogue_test.exs` renders Leaf's component under each of this module's locales and fails if the toolbar is still in English, so a locale added here without a Leaf catalogue is noticed. |

## For the author

- **Hosts on the published 0.23.0 are affected now.** 0.23.0 asks for `mdex ~> 0.13`, so a host that runs `mix deps.update mdex` (or resolves fresh) gets 0.15.2 and the broken galleries, showcases and stretched components of finding 1. Until a release with this fix is out, such a host can hold MDEx at 0.15.1. The CHANGELOG entry of that release needs the new MDEx floor among its requirements.
- **`mix test` was not run on the commit.** The 20 failures are deterministic and name the changed output directly. `mix precommit` does not run tests, so the gate alone would have passed.
- **IMPROVEMENT - MEDIUM, predates the commit: an author's `style` may still place an element over the page.** MDEx's reason for its list is that `position: fixed` and the like can cover the page. This module's rule refuses what can run or fetch something and lets positioning through, for authors and components alike. Writers hold the `publishing` permission, and the machine API asks for a confirmation on any body with HTML, so this is a decision and not a hole. If it should be tightened, the author profile can take MDEx's list plus the properties posts use, while the page profile keeps `nil` for the components; the page pass only sees author HTML that the author pass has already cleaned.
- **`mdex_native` 0.4.0 came out on the day of the commit and is a breaking release** (`MDExNative.Comrak.options/0` removed, invalid options answered with an error tuple, `nil` refused for most options). MDEx 0.15.2 asks for `>= 0.3.8` with no ceiling, which is how it got into the lock. MDEx 0.15.2 does not call the removed function and the options this module and Leaf pass are accepted: every renderer and Leaf test passes on it. A later MDEx may still pin it lower.
- **NITPICK:** the subject "Lib upgrades" does not start with one of the verbs the commit rule lists (`Update …`), as noted for `0b77216`.

## Checked and sound

- **Leaf 0.16.0.** The server-side changes are additive: the `:email` preset with `variables`, `Leaf.Email`, the `locale` attribute and `Leaf.Gettext.Backend`. The default preset's toolbar and the calls this module makes are unchanged, and `leaf_internals_conformance_test.exs` passes. The slash menu's video entries are still tied to the `:video` denial, in every scope of the menu.
- **Leaf's language.** The editor passes Leaf neither `gettext_backend` nor `locale`, so Leaf takes the global Gettext locale. Core's `put_gettext_locale/2` sets it to the base language (`de`, `zh`) for every admin LiveView, which is how Leaf's catalogues are named.
- **MDEx 0.15.2's other changes** (trailing Unicode whitespace kept in output, errors for invalid input, no steps on a halted document) change no output this suite compares: `empty_lines_test.exs`, which compares the renderer with Leaf document by document, passes.
- **Render cache.** The fix returns the output to what `v20` has always meant, and the cache is in memory, so entries rendered without the fix go with the restart that deploys it. No new cache version.
- **`phoenix_kit_ai` 0.33.0** requires core 3.12.0, this module's floor, and removes `Dictate.recorder_available?/0`, which nothing here calls.
- **`postgrex` 0.23.1** carries a security fix (channel binding is enforced when required). `oban` 2.24.3 asks for `ecto_sql ~> 3.12`; the lock has 3.15.0.
- **Gate.** On the commit as it stood the suite had 20 failures (3,711 tests); with the fixes it passes (3,715 tests, 0 failures) and `mix precommit` is clean, the Hex audit included.
