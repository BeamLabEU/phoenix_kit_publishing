# PR #71 — Fix the Leaf editor rendering without the page's CSP nonces

**Author:** timujinne (merged by Dmitri Don) · **State:** merged 2026-12-01 (`a4d6810`) · **Reviewed:** 2026-12-01

The post editor is the module's one Leaf render. The PR swaps `<.leaf_editor>` for
`<.live_component module={Leaf}>` and hands Leaf both page nonces
(`script_nonce={CSP.nonce(:script) || ""}`, `style_nonce={CSP.nonce(:style)}`), read
through the feature-detected `Web.CSP` helper, so the editor's own inline `<style>`/`<script>`
survive a host's nonce CSP. On an older Leaf (no `style_nonce` attr) the live-component call
ignores the assign instead of failing a `--warnings-as-errors` build; on an older core the
helper answers `nil` and the editor renders as before.

**Verdict:** merged. No code findings.

## Checked, fine

- **The component swap is behaviour-preserving.** `<.leaf_editor>` renders
  `<.live_component module={Leaf}>`; calling the live component directly keeps the same
  `id="content-editor"` and hook — pinned by `editor_csp_test.exs`, which queries
  `#content-editor[phx-hook='Leaf']` and asserts exactly one style and one script tag under
  it in both the dead first render and the connected view. `editor_component_previews_test.exs`
  still drives the real component, so a `tag_previews`/`media_url` regression would show.
- **The nonce asymmetry is deliberate and safe.** `script_nonce` gets `|| ""` so the attribute
  is always present (Leaf requires it); `style_nonce` passes `nil` through, which old Leaf
  ignores via the live component and new Leaf omits. The "without a nonce" test pins the
  fallback: both tags carry `nonce=""`, no `data-leaf-style`, and the plain `style` attribute
  is present — the old behaviour. An empty nonce never matches a real one under a policy, so
  this changes nothing for hosts with CSP either.
- **Both render paths are exercised with distinct nonces** (script `script-n0nce`, style
  `style-n0nce` when the locked Leaf declares the attr — `@leaf_style_nonce?` reads
  `Leaf.__components__().leaf_editor.attrs` at compile time), so each nonce is seen reaching
  its own tag; on a Leaf without `style_nonce` both tags are expected to carry the script
  nonce. The tests skip cleanly on a core without `PhoenixKitWeb.CSP`.
- **The static guard in `csp_inline_tags_test.exs` is precise.** `@component_tag` reads a
  component opening tag with nested-brace and quoted values (a `>` inside a value does not
  end the tag), and the number of tags found must equal the number of Leaf mentions
  (`@leaf_mention`), so a render the pattern cannot read fails the test instead of passing
  silently. Regression cases pin: inner-block attributes are not borrowed, an unrelated
  component with `id="leaf_editor"` is not a Leaf render, and a nonce expression in a later
  attribute does not satisfy `both_nonces?/1`.
- **The docs match the code.** `Web.CSP`'s moduledoc example shows the `live_component` form
  with the editor id and both nonces, and AGENTS.md's CSP section describes exactly what
  `editor.ex` does, including the older-Leaf fallback (script nonce on both tags) and the
  note that a host serving the Leaf JS bundle must keep it as new as the package when a
  style nonce is in play (`data-leaf-style`).
- **No nonce reaches a cached body.** The inline-tag test still fails on any
  `<script>`/`<style>` in `lib/` without a nonce (the cached-body files and the JSON-LD block
  are the listed exemptions); Leaf's tags live in the dependency, which is why the new static
  check exists. The editor is part of the dead first render, where core's plug has read the
  nonces, and core's admin live session restores them on connect — both halves are covered
  by the two tests.

## Findings

None. One NITPICK, not fixed: with a CSP-capable core but a request the nonce plug did not
process, `script_nonce` renders as `nonce=""` rather than the attribute being omitted — under
a nonce policy that script is blocked either way, so there is no behavioural difference.

## Verification

- `mix test test/phoenix_kit_publishing/web/csp_inline_tags_test.exs
  test/phoenix_kit_publishing/web/editor_csp_test.exs
  test/phoenix_kit_publishing/web/editor_component_previews_test.exs` — 18 tests, 0 failures
  (locked Leaf 0.13.7, core 3.10.0).
- `mix compile --warnings-as-errors --force` — clean; `mix format --check-formatted` — clean;
  `mix credo --strict` — no issues; `mix dialyzer` — clean.
- Full `mix test` — 3161 tests, 1 failure, and the failure is a load flake, not this PR:
  `hashtags_bounds_test.exs:81` asserts a 262 KB body linkifies within 3 s and timed out on a
  box at load average ~200; the file passes alone (15 tests, 0 failures, 6.5 s). Every CSP and
  editor test passed inside the full run.
