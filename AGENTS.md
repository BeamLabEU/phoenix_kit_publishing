# AGENTS.md

Guidance for AI agents working on `phoenix_kit_publishing`.

## Overview

Database-backed CMS for PhoenixKit: content groups (blog, docs, faq), posts with
versioning, per-language content, collaborative editing, and dual URL modes
(timestamp-based for blogs/news, slug-based for docs/evergreen). It implements
the `PhoenixKit.Module` behaviour, so a host app gets it by adding the dependency
— no config, no route wiring. Public pages are served by a plain Phoenix
controller (dead views); the admin side is LiveView.

- **Depends on:** `phoenix_kit` `>= 3.15.0 and < 4.0.0` (Hex — floor 3.15.0;
  the compound form keeps the ceiling open through core 3.x), `phoenix_kit_ai` `~> 0.27`
  (hard — it owns the `Translatable` adapter behaviour, the per-language Oban
  fan-out, the LLM call and `ai_multilang_tabs/1`; publishing contributes only
  the adapters and the editor wiring), `phoenix_kit_comments` `~> 0.10`
  (`only: :test`; the production seam is optional and guarded with
  `Code.ensure_loaded?/1`), `phoenix_kit_og` (optional, no dep at all — guarded
  seam), plus `leaf`, `phoenix_live_view`, `mdex` `>= 0.15.2 and < 1.0.0`
  (floor 0.15.2: the cleaner's `filter_style_properties` option, see the first
  point under "What this module does NOT do"), `saxy`, `oban`, `gettext`.
- **Consumed by:** core's Sitemap module, which calls
  `PhoenixKit.Modules.Publishing.{enabled?/0, list_groups/0, list_posts/2}`
  behind `Code.ensure_loaded?/1` (with a language, `list_posts/2` answers a live
  post's URL fields from its LIVE version; without one, the admin's newest
  revision); core's Languages admin page, which calls
  `enabled?/0`, `list_groups/0` and `ListingCache.regenerate/1` (guarded and
  rescued on core's side) when a language is added or removed;
  `phoenix_kit_projects`, whose extension registry duck-types
  `phoenix_kit_project_extensions/0` for its Docs project tab; core's machine
  API registry (`/api/admin/v1`, `/mcp/admin`), which collects the 20
  `publishing.*` admin tools from `Publishing.api_tools/0` while the module is
  enabled (see "Machine API" under Conventions); the three group tools need
  `publishing.manage`, the rest the base key.
- **Admin surface:** one top-level tab `Publishing` at `/admin/publishing`
  (dynamic children, one per group, at `/admin/publishing/<slug>`), plus a
  settings subtab at `/admin/settings/publishing`. Public routes are served
  through `RouterDispatch`, not the router's route table.
- **Module key** `"publishing"`; settings prefix `publishing_`.

The core pin is a hard floor, not a preference (reasons in `mix.exs`): the
machine API is compiled against `PhoenixKit.API`; the
group media folders are built on core's `Storage.ResourceFolders` and the
reorganizer's `ResourceSource`; `PublishingGroup.changeset/2` needs
`PhoenixKit.Utils.Slug.put_slug/3`, and `Constants.to_site_wall/2` /
`from_site_wall/3` need a core that parses an IANA time-zone id rather than
reading it as offset 0 — under an older core every timestamp post is stamped
and syndicated on UTC while the editor shows the site clock (all 3.5). The
module calls `PhoenixKitWeb.CSP` directly and implements the
`file_access_guard/2` callback without a version check (both 3.10), and its
settings tab carries the `metadata` core's Settings overview reads (3.11).
3.12 is the first core that asks for Leaf `~> 0.15` itself, shows a plain
`data-confirm` in its own dialog, and ships what the admin pages are written
for: the two-step `confirm_button/1`, `datetime_input/1`,
`Languages.display_name/2` and the unsent-work guard. The module's checks for
those stay for now (see TODOs). 3.15 ships what the module calls without a
check: `PhoenixKit.Migrations.ModuleChain` (the migration version reader),
`Utils.Date.strftime/3` with month names in the page's language, and
`stat_card`'s `plain` variant. Don't lower it.

The `leaf` requirement is `~> 0.15`. Core 3.15 asks for `>= 0.18.3` itself, so a
host resolves that or later; what this module needs is older. 0.15 is the
floor because the editor passes
`html_mode` to `<.leaf_editor>`: from 0.15 the HTML tab is opt-in, and an
older Leaf does not declare the attribute. Keep the HTML tab enabled only
outside live editing. 0.15 also gave Leaf's video button a "By URL" entry
and the slash menu a "Video from URL" one, which write a raw `<video>` tag
the public renderer drops; the editor denies Leaf's own video entries
(`Collaborative.deny/1`) and offers its own Video button instead. The editor
relies on features from earlier versions too.
It passes `style_nonce` (0.13.5) to `<.leaf_editor>`, whose declared
attributes warn on an older Leaf; it waits for correlated `{:leaf_flushed, …}` replies and needs
`:set_content` to baseline dirty state (both 0.5.1), and passes `tag_previews`
and `media_url` (0.9.0). 0.10.0 began escaping typed text and got it wrong in
ways this editor hits: text from `insert_markdown`, which the component toolbar
uses, could arrive backslash-escaped, and text typed after a `[[…]]` link was
dropped on save. Both are fixed in 0.10.1. 0.13.7 is the floor for live
editing (`Leaf.Collab.join/2` with `deny:`, `leave/1`, the room's `:idle_after`
and `{:leaf_conflict, …}`; see "Live editing" below). 0.14.1 stopped stored
text being lost: `~~strike~~` was rewritten to `\~\~` and tables were read as a
paragraph of pipes (#17); an empty line made with Enter was on the writer's
screen only (#18); live editing's first edit after a page load became the
baseline, so the room adopted that editor's whole document (#20). 0.14.2 fixed
lost inline HTML and images (#31) and escaped inline components (#32).
Keep the ceiling open through
later 0.x minors (a three-segment `~>` held a release behind in hosts resolving
a newer Leaf alongside core). Live editing leans on Leaf internals a minor may
change — `:sys.replace_state` into the room's process, the room's call shapes,
`Leaf.strip_denied/2`, the hook's broadcasts (`{:leaf_collab_adopted, …}`,
`{:leaf_collab_changed, …}`) and the component's `send_update` actions — and
`test/leaf_internals_conformance_test.exs` pins each of them, so a Leaf that
changes one fails the suite. Hosts must update their Leaf JS bundle with the
dependency too (current core loads it on demand from the installed version).

## What this module does NOT do

Deliberate non-features, so nobody adds them assuming they were missed.

- **No unfiltered raw HTML in Markdown output.** `Renderer` still calls MDEx with
  `render: [unsafe: true]` so author HTML (`<div class="grid">`, `<details>`) reaches
  the cleaner, but every Markdown segment, and then the assembled page, goes through
  `Renderer.Sanitizer` (`MDEx.safe_html/2`, an allow-list on ammonia). Scripts, `on*`,
  `phx-*` and `data-*` attributes (only the notes' `data-note` on `a` is kept: a host's
  phoenix_html.js submits a form to any `data-to`, a `javascript:` one included, and
  htmx runs `data-hx-*`), `javascript:` / `data:` URLs and unsafe `style` values are
  removed, and so is everything outside the allow-list: `<style>`, `<iframe>`,
  `<form>` and its controls, `<object>`, `<embed>`, `<audio>`, `<video>`, `<source>`,
  `<picture>`, `<svg>`, `<math>`, `<canvas>`, `<button>`, `<section>`, `<dialog>`,
  `<template>`, `<meta>`, `<link>`, `<base>` and the like, plus attributes such as
  `name`, `value`, `tabindex`, `contenteditable`, `hidden` and the legacy table and
  `align` presentation attributes. Component output (`<Embed>`, `<Audio>`, `<Video>`,
  `<EntityForm>`, notes) is kept by the page profile.
  `<style>` never passes the cleaner in either profile: the renderer's own
  stylesheets are static text appended after it. The cleaner runs before the render
  cache fills and again after `resolve_post_links/2` when it rewrote something; that
  pass sets the appended stylesheet tail aside and puts it back, recognising only the
  sheets listed in `@constant_style_blocks`, keyframes-only sheets of the generated
  shape and the light/dark `<Image>` sheet (`Components.Image.dark_image_css?/1`, which
  recognises it for any theme list, since the dark theme names come from core's
  `ThemeConfig.base_map/0` at render time), so a NEW generated stylesheet must be added
  to `@constant_style_blocks` (or fit one of the generated shapes), or it silently
  disappears on pages with post links.
  A new tag or attribute a component emits must be added to the allow-list in
  `renderer/sanitizer.ex`. A `style` attribute is kept or dropped as a whole
  (`Sanitizer.style_value_safe?/1`). MDEx's own list of allowed CSS properties
  (`filter_style_properties`, on by default from MDEx 0.15.2) is switched off
  with `nil`: it drops `margin` and every custom property, which is how the
  gallery, the showcase and the stretch wrapper carry their geometry, and it
  rewrites the value before this module's rule sees it. An MDEx before 0.15.2
  refuses the option, so 0.15.2 is the floor (`test/mdex_pin_conformance_test.exs`). The machine API's text rule is the
  confirmation gate on top: a write whose body text holds HTML, components, post
  links, link destinations outside http, https, mailto, tel and relative (`//host`
  is not relative) or text the renderer autolinks to another scheme is a confirmed
  write (`API.TextScan`); AI jobs and the editor bypass that rule.
- **No hard delete, stale fixer or media reorganizer in the machine API.** It
  never deletes a group, post, version or language (trashing is the removal it
  offers) and exposes neither `StaleFixer` nor `MediaReorganizer`. No read tool
  runs the stale fixer; a write through a context function can self-heal as an
  editor save does. The one
  permanent delete is `delete_categories` (categories have no trash), which is
  always confirmed and has its own scope.
- **No outbound HTTP from this module.** AI translation dispatches via
  `phoenix_kit_ai`, which owns the `Req` boundary and its SSRF allowlist. A
  future feature that needs direct HTTP should retrofit the
  `Req.Test`-via-app-config pattern.
- **No per-language Mailer or webhook delivery.** Publishing exposes posts via
  the public Controller; subscriptions and notifications are Newsletters /
  Emails territory.
- **No retry layer on AI translation failures.** `TranslationManager` returns
  `{:error, {:ai_translation_failed, reason}}` on the first failure; the user
  retries from the UI. Oban-backed retries would need backoff plus actor
  attribution — out of scope.
- **No editing lock and no merge UI.** Several people edit one post at once
  (see "Live editing"): Leaf rebases concurrent body edits (not a CRDT —
  two people changing the same characters at the same instant: one keystroke
  loses), and the other fields are saved field by field (last saver wins per
  field, with a "changed by" hint for whoever had it changed or focused).
  There is no side-by-side merge of two versions of a body; a body changed
  outside a live room is offered as "load saved / keep mine".
- **No client-side undo stack.** Versions are the undo mechanism — every save
  leaves a row in `phoenix_kit_publishing_versions`.
- **No frontend bundle and no LiveView JS hooks.** Tailwind/daisyUI classes are
  emitted by the renderer; the host's `app.css` gets an `@source` for
  `phoenix_kit_publishing` from `css_sources/0`.
- **No migrations that create or reshape its tables.** This module owns its 8
  tables' *future* shape through its own versioned chain,
  `PhoenixKitPublishing.Migrations` (`migration_module/0`) — but core's chain
  still *creates* 7 of them on every install (V135 baseline for
  groups/posts/versions/contents, V159 for categories/post_categories/
  post_views, V164 rebuilds one index). V1 of this chain is a pure adoption
  of that current shape, V2 only adds two expression indexes, V3 one
  column, `data` on categories, and V4 one table of its own,
  `phoenix_kit_publishing_access_rules` (see "Database & migrations" below
  and the chain's own moduledoc); no core-created table or constraint has
  changed shape through it, and a rollback never drops a column, a table or
  their contents.
- **No all-groups public overview.** If one returns it returns as an opt-in
  reserved route, not as a catch-all sibling.
- **No guest commenting.** The comments seam requires a logged-in user because
  the comments schema `validate_required`s `user_uuid`; guest support is a
  cross-repo change in the comments module first.
- **No file access control of its own.** A protected post's files are
  guarded through core's file access guard (`Publishing.file_access_guard/2`
  → `PostAccess.FileGuard`, the optional `PhoenixKit.Module` callback of
  core 3.10+, below this module's floor). It guards kit routes only: a
  public bucket's own URLs stay public.
- **No media folders unless the host opts in.** Group media folders
  (`MediaFolders`) exist only once the host configures
  `:attachments_parent_folder`; post folders inside them only with
  `:post_media_folders` too. Without them nothing is created, and a file is
  filed only into a group's **default folder**, when one was picked on the
  group's edit page (`data["default_media_folder_uuid"]`, issue #73: a key
  of its own, never the hooks' `media_folder_uuid`, which the media
  reorganizer moves; ignored while the hooks are configured). The
  media picker stays unscoped (the whole library) — a picked file is filed
  into the post's or group's folder after the choice, not browsed from it.

## Commands

```bash
mix deps.get
createdb phoenix_kit_publishing_test          # once; DB-backed tests are tagged :integration and auto-skip without it
mix test
mix precommit                # compile --warnings-as-errors + format + credo --strict + dialyzer; run before every commit
```

`phoenix_kit*` deps resolve from Hex. To run against a local checkout, export
`<APP>_PATH` (the dep's app name upper-cased plus `_PATH`); `pk_dep/3` in
`mix.exs` swaps the Hex pin for a `path:` dep at resolve time. Unset means the
Hex pin, so `mix hex.publish` is unaffected. Run `mix deps.get` with the var
exported before the first `mix test` (a stale lock aborts on the optional
`igniter` dep), and never commit a hand-edited `path:` tuple.

```bash
PHOENIX_KIT_PATH=../phoenix_kit mix deps.get && PHOENIX_KIT_PATH=../phoenix_kit mix test
PHOENIX_KIT_AI_PATH=../phoenix_kit_ai mix test
```

`pk_dep/3` wraps `:phoenix_kit` and `:phoenix_kit_ai` only. `:phoenix_kit_comments`
is a plain `only: :test` tuple, so it always resolves from Hex.

This repo's `precommit` alias also runs `deps.unlock --check-unused` and
`mix hex.audit` (retired-dep scan) before `quality.ci`; both can fail a
`precommit` that compiles and tests cleanly.

The machine API (`lib/phoenix_kit_publishing/api/`) compiles only against a core
that carries `PhoenixKit.API`, and the floor in `mix.exs` is core 3.15.0,
so a host on an older core cannot resolve the package. Raise the floor, and the line
under "Depends on", in the same change that starts using a newer core API. To run the
suite against an unreleased core, point `PHOENIX_KIT_PATH` at a checkout, as above.
Every core API the suite once probed for ships in the floor, so `test_helper.exs`
excludes nothing but `:integration`, and that only when the database cannot be reached.
The test database name is hard-coded in
`config/test.exs` as `phoenix_kit_publishing_test#{MIX_TEST_PARTITION}` (`PGDATABASE`
is ignored), so a second suite or a parallel checkout sets `MIX_TEST_PARTITION`
(for example `_api`), creates that database with `createdb`, and the pool size is
`System.schedulers_online() * 2`.

```bash
MIX_TEST_PARTITION=_api createdb phoenix_kit_publishing_test_api   # once
MIX_TEST_PARTITION=_api PHOENIX_KIT_PATH=../phoenix_kit mix test test/phoenix_kit_publishing/api
```

```bash
mix test.reset                                           # drop + recreate the test database (stale schema)
mix test test/phoenix_kit_publishing/posts_test.exs      # one file
mix test test/phoenix_kit_publishing/posts_test.exs:42   # one line
mix test --only integration                              # DB-backed tests only
mix quality                                              # format + credo --strict + dialyzer
mix docs
for i in $(seq 1 10); do mix test; done                  # stability check for sandbox/activity-log flakes
```

## Conventions

- **Module key** `"publishing"`, identical in every callback, settings key,
  permission and activity `module` field.
- **Tab ids** are prefixed `:admin_publishing`; the per-group children are
  `:admin_publishing_<sanitized_slug>_<phash>` so two groups can never collide on
  a tab id.
- **URL segments use hyphens**, not underscores (`publishing/new-group`).
- **Admin navigation paths go through `PhoenixKit.Utils.Routes.path/1`.** Never
  hardcode, never use a relative path.
- **Public URLs go through the builders in `Web.HTML`** —
  `group_listing_path/3`, `build_post_url/4`, `build_public_path_with_time/4`,
  `feed_path/3`, `term_archive_path/3`. Never hand-roll prefix logic in an admin
  template; the prefix, the locale segment and the per-language slug all vary.
- **An admin "view public" link goes through `PublicUrl`** —
  `Publishing.public_post_url/4` / `public_group_url/3` (`PublicUrl.post_url/4`,
  `group_url/3`), made an href with `PublicUrl.absolute/2`, and is hidden when
  it answers `nil`. The answer is the host's hook
  (`config :phoenix_kit_publishing, :public_url, MyApp.PublishingUrls`, a module
  with `@behaviour PhoenixKit.Modules.Publishing.PublicUrl`:
  `post_url(post, language, group_slug)` and `group_url(group_slug, language)`,
  each a path, an absolute URL or `nil`; the post map carries `:url_slug`
  resolved through `Web.HTML.post_url_slug/2`, never title-derived), else
  `Web.HTML`'s own builders while `publishing_public_enabled` is on, else `nil`
  (no link rather than a 404). A group on one of core's own route segments
  (`Groups.core_route_segment?/1`, the renamed admin area included) is not
  dispatched and answers `nil` too. A raising or malformed hook answer is logged
  and read as `nil`. The index card and the group's edit page warn about such a
  slug through `PublicUrl.blocked_by_slug?/2`, only while Publishing serves its
  own pages: with a hook or with public pages off the slug is not the reason.
  Lists read `PublicUrl.mode/0` once (`:public_url_mode`
  assign) and pass it as `mode:`. Public-page rendering (canonical URLs,
  feeds, redirects, OG) never reads the hook. Admin URL *previews* (the
  translation slug's "Preview:" line, the new-group URL pattern) are not links
  and stay on `Web.HTML`. `web/public_url_links_test.exs`.
- **Routing is the route-module pattern.** `route_module/0` returns
  `PhoenixKitPublishing.Routes`; `admin_routes/0` and `admin_locale_routes/0`
  each declare every admin path (the localized variant adds the `:locale` segment
  and `_localized` `:as` aliases). `admin_tabs/0` carries only the parent
  Publishing entry, because the Listing/Editor/Preview/PostShow tree has dynamic
  `:group` / `:post_uuid` segments a `Tab` struct cannot express. In each list,
  literal paths must precede `:group` param paths.
- **Never hand-register plugin LiveView routes in a host router.** PhoenixKit
  injects them into `live_session :phoenix_kit_admin`; a hand-written route sits
  outside it, loses the admin layout and crashes the socket on navigation
  ("redirecting across live_sessions"). Core's `guides/custom-admin-pages.md` is
  the reference.
- **Never override `def call/2` in a host router.** Publishing's public dispatch
  owns the single `defoverridable call: 2` token that Phoenix.Router grants; a
  host override on either side of `phoenix_kit_routes()` silently bypasses one of
  the two. Put instrumentation in a pipeline plug or the endpoint instead. See
  [dev_docs/guides/router-dispatch.md](dev_docs/guides/router-dispatch.md).
- **`mix phx.routes` will not show the public routes** under their user-facing
  shape — they live under the `__phoenix_kit_publishing_dispatch` prefix. This is
  intentional, not a missing route.
- **`constraints: %{...}` on a Phoenix route is silently ignored** — there is no
  per-segment regex mechanism. Locale-vs-group disambiguation happens in
  `Web.Controller.Language.detect_language_or_group/2`, which rewrites
  `conn.params`.
- **Smart fallback is two rows, and both are load-bearing:**

  | Situation | Behaviour |
  |-----------|-----------|
  | Group exists; post / version / translation / time missing | redirect to the nearest valid parent (other language → other time on that date → group listing) with the `"Showing closest match"` flash |
  | Group does not exist | render 404. Never redirect to "the first group in the DB" |

  Under `url_prefix: "/"` the catch-all sits at the host's absolute root, so a
  first-group fallback would hijack `/about`, `/contact` and every other unclaimed
  host path.
- **LiveView macro:** admin LiveViews use `use PhoenixKitWeb, :live_view`, never
  `use Phoenix.LiveView` directly. The one exception is
  `web/project_docs_live.ex`, embedded in the projects hub and rendered without
  admin chrome. Admin LiveViews never wrap templates in `LayoutWrapper`; the
  public branches in `Web.HTML` do.
- **Public templates must forward `phoenix_kit_current_scope`.** Every
  `<PhoenixKitWeb.Components.LayoutWrapper.app_layout>` call in `Web.HTML` needs
  `phoenix_kit_current_scope={assigns[:phoenix_kit_current_scope]}`, or the host
  header renders the page as logged-out even when the controller knows better.
- **Gettext:** this module owns `PhoenixKitPublishing.Gettext` and
  `priv/gettext` (de, en, es, et, fr, it, pl, ru, uk, zh — core's locales).
  One domain, `default`. Leaf's own UI strings are Leaf's to translate: this
  module ships no `leaf` catalogue and the editor passes Leaf no
  `gettext_backend` (don't copy `deps/leaf/priv/gettext/leaf.pot` here again).
  From Leaf 0.16 Leaf ships them itself, in every language this module has,
  and reads them in Gettext's global locale, which core sets on every admin
  page (the editor passes no `locale` either); on Leaf 0.15 its controls are
  in English.
  `gettext_catalogue_test.exs` fails on a fuzzy entry, an empty msgstr, a stray
  backslash or a placeholder the msgid lacks. Modules opt in with
  `use Gettext, backend: PhoenixKitPublishing.Gettext`; tabs pass
  `gettext_backend: PhoenixKitPublishing.Gettext`. Extract with
  `mix gettext.extract --merge`. Only the macro form `gettext("…")` is visible to
  the extractor — a runtime `Gettext.gettext(Backend, "…")` call enters no
  catalogue — and `gettext.merge` can reword an entry without a `fuzzy` flag, so
  diff new msgids against the pre-merge `.po`.
- **No JavaScript hooks and no `js_sources/0`.** The inline `<script>` / `<style>`
  blocks in `web/html.ex` are page scripts for dead views (reading-progress bar,
  scroll rails, scrollbar restyle, comment thread), not LiveView hooks. If a hook
  is ever needed, prefer a core hook, otherwise ship a prebuilt bundle via
  `js_sources/0` under a namespaced global. Never register a hook from an inline
  `<script>`: morphdom does not execute inserted script tags, so it vanishes on
  LiveView navigation.
- **`enabled?/0` must never raise.** It reads `publishing_enabled` through a
  swappable settings module (`PhoenixKit.Config` key
  `:publishing_settings_module`, default `PhoenixKit.Settings`); core's
  `get_boolean_setting/2` rescues to the default, so an unavailable DB yields
  `false`. Keep any new work off that path.
- **Dashboard tab loading rescues narrowly** — `publishing_children/1` and
  `load_publishing_groups_for_tabs/0` catch only `Ecto.QueryError`,
  `DBConnection.ConnectionError` and `Postgrex.Error`: tabs render on every admin
  mount, but a `MatchError` there is a real bug and must still surface.
- **Lookup shapes: `get_*` returns the record or `nil`; `fetch_*` returns
  `{:ok, record} | {:error, atom}`** (an atom from `Errors`) — two layers
  used to answer "get" with different shapes (`DBStorage.get_group/1` a
  struct or nil, the context's a tuple), so every caller had to read the
  spec. Holds for private helpers too. A `get_` that always answers with a
  computed value (`get_config/0`, `get_primary_language/0`) is not a lookup
  and is outside the rule. `get_group/1` on `Groups` and the facade is the
  one deprecated delegate (`fetch_group/1` under its old name, kept for
  `phoenix_kit_legal`).
- **Soft delete:** posts use `trashed_at` (nil = active), groups use
  `status` (`"active"` / `"trashed"`). There is no post status column — status is
  version-level.
- **Dual URL modes** (`"timestamp"` / `"slug"`) are set at group creation. The
  one change is `Publishing.convert_to_slug_mode/2` (`ModeConversion`, the
  "Readable URLs" button on the group's edit page): timestamp to slug, one way,
  every post given a unique slug from its title in one transaction (refused
  with `:scheduled_posts` while a live post is dated ahead, since only a
  timestamp post is held back until its date); posts keep
  `post_date`/`post_time`, and a date URL in a slug group answers with a 301 to
  the post's slug URL (`converted_group_url/4` in `Web.Controller`).
- **A stored slug never moves on its own** (issue #54). The editor re-derives a
  slug from the title only on a title change, and only while the post has no
  published or archived version and the slug still is its title's (a `-N`
  suffix included): `Forms.assign_loaded_form/3` sets the lock on every load
  (`slug_locked?/3`). Each translation's `url_slug` is its own: an empty field
  saves one slugified from that translation's title (the post slug if that is
  taken), a saved translation shows the slug it serves, and a post-slug rename
  moves only the primary language's row (`rename_default_url_slugs/4`). A
  slug change on a post that has been public shows `slug_move_notice` before the
  save; the old slug becomes a 301 through `previous_url_slugs`.
- **Content format** is Markdown plus inline PHK XML components (`<Image>`,
  `<Hero>`, `<CTA>`, `<Video>`, `<Headline>`, `<Subheadline>`, `<EntityForm>`,
  `<Audio>`, `<Grid>`), parsed by Saxy. `<Grid>` (issue #73) lays its
  `<Image>` lines and Markdown images side by side in pure CSS: `columns`
  1–6, `columns_sm` (phones), `gap` (a capped length), `ratio` (`W/H`) and
  `fit` (`cover` / `contain`) travel as custom properties, one constant
  sheet (`@grid_css`) serves every grid, and each cell is publishing's
  `Image.render` (dark pair, signed URLs, storage alt; the `large`
  rendition unless the tag names one). `<Video>` is publishing's
  `PageBuilder.Components.Video`: YouTube through core's player, plus Vimeo,
  uploaded files (`file_uuid`) and direct video-file URLs; its `classify/1`
  is what the editor's Video form accepts.
- **Hashtags in the body ARE the tag system** — writers type `#elixir` inline and
  tags derive from the prose on save; there is no tags field. `#` must be followed
  immediately by a letter, at line start or after whitespace/`(`, which excludes
  Markdown headings, URL fragments, code spans and link anchors by construction.
- **Version scopes ride PubSub as STRINGS.** `:translation_created` /
  `:translation_deleted` carry `to_string(version_number)` because the editor
  filters them against `to_string(socket.assigns.current_version)`. A raw integer
  compares unequal and the event is dropped silently.
- **Collaborative form keys are version-scoped:** `"<group>:<uuid>:v<N>:<lang>"`
  from `PubSub.generate_form_key/3` when the post map carries an integer
  `:version`; older 2- and 3-segment shapes remain for path/slug posts, and
  new-post keys also carry `socket.id` (two admins composing separate drafts have
  nothing to collaborate on). Anything comparing form keys by string must handle
  every shape. Live editing keys its rooms differently (`Collab.document_id/3`,
  `"<post uuid>:v<N>:<lang>"`, independent of the group slug).
- **The editor's text is replaced only through
  `Web.Editor.Helpers.set_editor_content/2`, and a click that replaces the
  buffer flushes first.** Leaf's surface is `phx-update="ignore"`, so
  assigning `@content` changes nothing on screen; the helper sends Leaf the
  document and asks it straight back with a flush ref, and the editor
  ignores `leaf_changed` until that ref returns — Leaf flushes on blur, so
  the old document's text arrives after a switch. A language or version
  switch, Create Version, Preview and the translation buttons go through `after_flush/2`
  in `Web.Editor`: Leaf keeps up to a debounce of keystrokes, and the
  action runs once its reply is back (a waiting indicator after 1.5 s;
  the action is cancelled after 6 s without a reply). Leaf's `dirty` flag
  decides whether a flush reply is an edit: in hybrid mode the reply is the
  surface re-serialised, which differs from an untouched row. Every event
  pushed with `push_event/3` must have a listener on the page —
  `client_events_test.exs` pins the list; talk to Leaf through
  `send_update` only. In a live document (below) Leaf's `leaf_changed` is
  consumed by `Leaf.Collab`'s hook and the body goes to the room as
  operations; `after_flush/2` then waits `@collab_settle_ms` for the last
  operations and has the room write the body (`Collab.flush/1`) before the
  action runs.
- **PHK components are inserted and edited through a form**
  (`Web.Editor.ComponentDialog`, one spec per component). Every `phk-*`
  toolbar button opens it (audio, gallery and grid pick their files first;
  Leaf's image button picks several, and several become a `<Grid>`),
  `phk-video` included: Leaf's own video entries are denied
  (`Collaborative.deny/1` always carries `:video`), because from Leaf 0.15
  they offer "By URL" / "Video from URL", which write a raw `<video>` tag
  the public page drops. Denying `:video` strips nothing from a stored
  body. The form inserts with `insert_markdown`. A double-click (or
  Enter) on a component opens its form: Leaf renders with `tag_edit={:host}`
  (0.14, alexdont/leaf#28), the editor gets `{:leaf_tag_edit, %{ref, raw,
  …}}` and answers on the ref — `:replace_tag` on submit
  (`{:leaf_tag_replaced, …}` reports a conflict), `:release_tag` on Cancel
  or while a form is already open or the editor may not write, and
  `:edit_tag_source` (Leaf's raw source editor) for a tag without a form
  (`<Subheadline>`, `<EntityForm>`). The `phk-edit` (✎) button stays, for
  touch screens (no double-click) and as the visible way in: a click
  selects a block, the button's `selection.markdown` is its source and the
  result goes back with `:apply_bookmark` (`{:leaf_bookmark, …}` reports a
  conflict). Attributes keep the order they were written in, new ones
  after them; attributes the form does not know are kept.
  `leaf_internals_conformance_test.exs` pins those Leaf seams. The CTA's styles come from `cta_styles/0`, offered
  only where core's CTA lists them (`styles/0`).
- **Pictures into the body (issue #73).** A Grid's and a Gallery's form
  lists their pictures (`ComponentDialog.pictures/1`: order, alt text,
  remove, add) when the body is only `<Image>` lines and Markdown images;
  any other body is kept as it is, with no list. A pasted picture, or one
  dropped onto the text, arrives as Leaf's `{:leaf_paste_image, …}` (the
  editor passes `emit_events`, so Leaf's focus, blur and selection events
  come too and are ignored); several dropped on the area under the text
  (`#body-images-form`, a LiveView upload) become one `<Grid>`. Both store
  through `BodyImages`: bytes sniffed (PNG, JPEG, GIF, WebP, AVIF; never
  SVG), 5 MB for a paste (checked before decoding), 20 MB for a drop,
  core's `store_file_in_buckets/7` (variants queued), a paste off the
  LiveView process. A picture is inserted at the cursor only into the
  document it was added in (post, version, language; a new post's first
  save does not make it another one): after a switch it
  stays in the media library and the writer is told. Several arriving while
  a component form or the picker is open are inserted as a `<Grid>` without
  its form, so what is being filled in is not lost. LiveView only reports
  too many files under `auto_upload`; `body_images_validate` drops the ones
  past 20. The drop's files are stored in the LiveView process, as core's
  picker does. Before this, Leaf
  inserted a pasted picture as a `data:` image the public page drops.
- **The editor's template stays change-tracked.** No template variables
  (`<% x = … %>`) and no helper handed `assigns` in `Web.Editor.render/1`:
  either switches off LiveView's change tracking for everything after it,
  and in a live document `@leaf_collab` changes on every keystroke, so the
  whole page (toolbar, metadata form, Leaf's attributes) was re-rendered and
  re-sent to every editor per keystroke. A value derived from several
  assigns goes into `render_assigns/1` (computed in `render/1`, kept on the
  socket by an `:after_render` hook, read as `@…`).
  `editor_render_tracking_test.exs` pins it; `collab_perf_bench_test.exs`
  (`mix test --only collab_bench`) measures the per-keystroke cost.
- **Live editing** (`Publishing.Collab`, `Collab.Store`,
  `Web.Editor.Collaborative`). A document is one language of one version
  (a content row). While it exists and live editing is on, the editor joins
  a `Leaf.Collab.Room` for it (`Leaf.Collab.join/2`); the room holds the
  body, places concurrent operations and writes the body through
  `Posts.write_live_body/5` — the `content` column (+ tags, listing,
  `:post_updated`) and nothing else, with an optimistic check: the row must
  hold a text the room itself has held since it last agreed with the row
  (`Collab.Store` keeps their digests). A row changed outside answers
  `{:error, :conflict}`, the body is not overwritten, the refused text is
  kept on the row as a recoverable copy (`content.data["_live_stash"]`,
  `Posts.live_stash/3`, kept by field saves, never lost when the room
  stops; tagged with the room's run so a later room or conflict adds an
  entry instead of replacing one; the 10 newest copies always stay, older
  ones only while younger than an hour, at most 50 copies in all and while
  all of them together stay within 1 MB (the newest 10 count towards it but
  are never dropped for it); an evicted copy is logged with its document,
  never its text; a copy that
  cannot be written stops the replacement that needed it; never
  copied to a new version or into the API's revision fingerprint), and the editor shows "Load saved text /
  Keep this text"
  (`Collab.reload_body/1` / `overwrite_body/1`) and lists the kept copies
  to put back or discard. Rooms run under `Collab.children/0`'s
  `DynamicSupervisor`, `restart: :temporary` (never restarted; the next
  editor starts a fresh one), stop themselves `idle_after` ms after the
  last person leaves or after starting with nobody joining (flushing
  first), and are named through `:global` so a cluster has one room per
  document (`rooms: :local` uses the module's `Registry`; netsplit caveats
  in `Collab`'s moduledoc). **A writer that replaces a body** commits it
  through `Collab.write_body/5` — `Posts.update_post/4` does it for every
  save carrying `"content"` (AI translation, the machine API, imports):
  under the document's cluster-wide lock (at most 3 s of waiting; past it
  the write goes ahead and the room is told afterwards, off the writer's
  path) the write commits,
  the room writes or keeps what it held, then adopts the new text and
  expects exactly it on the row (`Collab.Store.prepare/4`, run inside the
  room), so no second writer lands between those steps. A writer that
  commits on its own calls `Collab.replace_body/4` afterwards (adopts only
  a text the row still holds). A write past the lock's wait goes ahead and
  is handed to the room afterwards, off the writer's path (a supervised
  task calling `replace_body/4`); a write inside the caller's own
  transaction is not handed to the room (it may still roll back): the
  room's next write catches it as a conflict and keeps its text. Every
  wholesale replacement of a room's text (an outside write, Load saved,
  Use this text, an editor's reconciliation) ends the store's run, so it
  never replaces an earlier kept copy; a reconciliation also keeps the
  room's text unless the row holds it. A
  cleared translation stops its room through `Collab.document_removed/3`.
  `Web.Editor.Collaborative.guard/2`, a `handle_info` hook attached before
  Leaf's, keeps edits of the document just left (a switch, until the
  hand-over ref returns) out of the new room, refuses edits under
  `translation_locked?`/`readonly?`, and does not adopt a freshly loaded
  page's first `ready` (an untouched body is never rewritten by merely
  opening it). Each editor whose typing a room's write carried records
  itself as the post's editor (`Posts.record_live_body_edit/5`; coalesced:
  the post row at most once a minute per editor, one activity entry per
  person and document per ten minutes). **A save
  without `"content"`, `"title"` or `"slug"` leaves that column alone**
  (the row's, never the caller's possibly stale post map): the editor's
  field saves rely on it. The editor saves an existing post's changed
  fields only (`Forms.changed_fields/2`), never the body of a live
  document, and broadcasts `{:post_fields_saved, …}` on
  `post_fields_topic/1`; every other editor of the post re-reads and takes
  the stored value of each field it has not changed or focused
  (`phx-focus`/`phx-blur` → `field_focus`/`field_blur`), and shows a hint
  on the ones it keeps. An update_meta takes only its `_target` field from
  the params, so a stale value still on screen is never merged back. A new
  post or translation is not live until its first save (it has no row).
  Live editing is the Publishing setting `publishing_live_editing` (the
  Settings page, on by default; `Collab.enabled?/0`); the host's
  `config :phoenix_kit_publishing, :live_editing, enabled: true | false`
  wins over it. Off — or for an editor whose Leaf script does not edit live
  (no `ready` and no operation within a moment of its first change, checked
  per document: it then leaves the room for good) — the body saves with
  the fields, and a save carries the body the editor loaded: when the
  stored one changed since, the save is refused under the post's lock
  (`:body_changed`), the screen's text (with Leaf's last keystrokes,
  flushed first) is kept as this editor's copy, the stored body is loaded
  in its place, and a notice points at the copy, whose "Use this text"
  puts it back through a normal, checked save. No lingering state: only
  when the copy cannot be kept does the editor keep the text on screen,
  unsaved, with an error banner and Retry, and hold switches until then.
  Nothing is silently overwritten. HTML mode is denied while live (Leaf cannot
  apply a peer's edit to its HTML textarea); visual, hybrid and markdown
  collaborate, `preserve_tags` and `wiki_links` included (the server
  renders a peer's edit with the editor's own options). The editor joins
  with `awareness: Collab.awareness/0` — by default a blurred person's
  caret is kept, dimmed, for `caret_idle_after` (120 s; Leaf 0.14,
  alexdont/leaf#27) — and `interval:` from config (nil: Leaf's 40 ms; no
  measurement has asked for another); `Collaborative.others/1` splits the
  document's faces into `document` and `document_away`, drawn dimmed: a
  person every one of whose room sessions last had a blurred caret. Carets
  are matched by the room session each presence meta carries
  (`collab_session`), not by name and colour (two people may share both);
  and the last focus state of each session is remembered
  (`Collaborative.caret_focus/1`) so that a face stays dimmed after Leaf
  drops the kept caret, as long as the person stays in the post. Presence
  (`PresenceHelpers`) tracks each editor on its post's and its group's
  topic: faces beside each language and version in the editor
  (`EditorFaces`, core's `user_avatar_group/1`), and on the group's post list
  (`Web.PostEditors`). On the language line (editor and list) each face
  sits right after its language through core's `language_switcher`
  `:item_extra` slot, feature-detected by `PostEditors.language_slot?/0`
  and passed in an attribute map (`PostEditors.switcher_with_extra/1`), so
  a core without the slot compiles and keeps the faces after the line. Read-only now means only a version deleted under the
  editor; `translation_locked?` still pauses editing while an AI
  translation writes the document.
- **Dates follow core's settings** (`time_zone`, `date_format`,
  `time_format`; `site_time_test.exs`). A version's `published_at` is an
  instant; a post's `post_date`/`post_time` (its address) and every date a
  writer types are the site's wall clock (`Constants.wall_stamp/2`,
  `parse_wall_stamp/2`, `to_site_wall/2`, `from_site_wall/3`, `site_today/1`).
  `Posts.update_post/4` reads a `"published_at"` without an offset
  (`"2026-12-11T19:00"`, what the editor and the API send) on the site's
  clock and one with an offset (`Z` too) as the instant it names; the
  editor's form holds the wall clock (`Forms.wall_stamp/1`). Admin dates
  go through `SiteSettings` (cached), public ones through `Web.HTML`'s
  `format_date/1` / `format_date_with_time/1` (the site's date format, the
  long `F j, Y` with this module's translated month names). Never
  `Date.utc_today/0` or `Calendar.strftime` with a fixed pattern for a date
  a person reads. Date-and-time inputs go through
  `Web.Components.SiteDatetimeInput` (core's `<.datetime_input>`, with its
  browser-zone notice; core 3.12, below the floor, and still feature-detected; off
  with `config :phoenix_kit_publishing, :core_datetime_input, false`), a
  date alone through core's `<.date_input>`.
- **Admin LiveView assigns available on every admin page:**
  `@phoenix_kit_current_scope`, `@current_locale`, `@url_path`.
- **Confirmations follow core's rule** (core guide, "Buttons and
  confirmations"): a reversible destructive action in a dense row is core's
  two-step `confirm_button/1`, an irreversible one a `data-confirm` dialog
  (core's `phoenix_kit.js` shows it in-app). Both arrived in core 3.12, below
  the floor. The Publishing index's group cards still feature-detect the two-step
  button (`Web.Index.two_step_button?/0`, forced off with
  `config :phoenix_kit_publishing, :core_confirm_button, false`) and call it
  without naming it at compile time; with the switch off they get the
  `data-confirm` button. Never put `data-confirm` on a two-step button.

### Language rules

Five rules; the routing mechanism is in
[dev_docs/guides/language-routing.md](dev_docs/guides/language-routing.md).

- **A language's URL segment is not its identity.** Builders resolve the segment
  through `LanguageHelpers.public_url_segment/1` but keep the ORIGINAL code for
  the per-language slug lookup and the `use_language_prefix?/1` decision. When
  dialects share a base, the base's owner (primary-preferred, then
  first-declared) keeps `/en/…` and a sibling gets its full lowercase code
  (`/en-gb/…`), so enabling a sibling never changes an existing URL.
- **Every dialect match site must be case-insensitive.** Lowercase URL segments
  normalize back to stored BCP-47 case (`en-gb` → `en-GB`) in
  `RouterDispatch.enabled_dialect_case_insensitive?/2`,
  `Language.detect_language_or_group/2`, `Posts.resolve_language_to_dialect/1`
  and `Listing.find_matching_language/2`. A new site that compares
  case-sensitively misses every sibling URL.
- **Only the PRIMARY language may go prefixless** under
  `default_language_no_prefix`. `LanguageHelpers.use_language_prefix?/1` and
  `Language.prefixed_default_language_request?/2` compare the resolved FULL code,
  never the base — a base comparison also claims the primary's siblings, and
  `/en-GB/…` would 301 onto the prefixless URL that serves `en-US`.
- **A language's name is shown through `LanguageHelpers.display_name/2`.**
  It wraps core's `Languages.display_name/2` (core 3.12, below the floor; still
  feature-detected, `core_display_name?/0`): no region while a language is
  the only enabled variant of its language ("English", not "English (United
  States)"), the region beside a sibling or with core's
  `languages_always_show_region` setting on. A list passes its own codes as
  `alongside:`, so a translation in a disabled sibling keeps both regions.
  With the check off (`config :phoenix_kit_publishing,
  :core_language_display_name, false`) every language keeps its full name.
  Codes, URLs, `hreflang` and stored values never go through it. A
  reader's language switcher (the public pages' translations, and the
  `:phoenix_kit_publishing_translations` assign) names each language in
  itself through `LanguageHelpers.native_display_name/2` (core's
  `native_display_name/2`, core 3.12, same region rule); so does the
  admin Preview, which shows the public page. The other admin pages keep
  `display_name/2`.
- **Normalize on read, not before it.** `Posts.read_post/4` and the slug finders
  retry through the legacy base language on `:not_found` and repair the row in
  place via `StaleFixer`. Don't pre-check for staleness on the hot path; the
  retry-on-miss shape keeps a healthy read at one query.

### Activity logging

Every mutation logs through `PhoenixKit.Modules.Publishing.ActivityLog`, a thin
wrapper over core's `PhoenixKit.Activity.log/1` that injects
`module: "publishing"`; core never raises, so an audit failure can never crash
the mutation it describes. Three call shapes:

```elixir
# Standard user-driven mutation — every CRUD context fn. The optional sixth
# argument is the call's opts (see below).
ActivityLog.log_manual(action, actor_uuid, resource_type, resource_uuid, metadata, opts)

# Pulls :actor_uuid out of opts (keyword or map); nil when absent.
ActivityLog.actor_uuid(opts)

# Raw map shape, used by the self-healing auto-events.
ActivityLog.log(%{action: …, mode: "auto", resource_type: …, resource_uuid: …, metadata: …})
```

Rules: metadata is PII-safe keys only — `ActivityLog.reason_string/1` collapses
an `%Ecto.Changeset{}` to `"changeset_error"` precisely because a changeset
carries submitted names and free text. LiveView callers thread the actor with
`Shared.actor_uuid_from_socket/1` (core's `PhoenixKitWeb.Actor`: the scope
first, then the bare current user) rather than reading assigns inline. Failures log too, as
`db_pending` rows via `log_failed_mutation/5`, so a vanished admin action stays
auditable. Patterns and the auto-event details are in
[dev_docs/guides/activity-logging.md](dev_docs/guides/activity-logging.md).

`log_manual/6` and `log_failed_mutation/6` take the call's `opts` (keyword or
map) as a sixth argument; the 4- and 5-argument forms keep working. Two keys are
read: `:activity_mode` (the entry's mode, default `"manual"`) and `:log_metadata`
(a map with string keys, merged UNDER the entry's own metadata). Context
functions pass their own `opts` so a caller such as the machine API can mark its
rows `"auto"` with `via: "api"` metadata. The key is `:activity_mode`, never
`:mode`: the same `opts` reach `Groups.add_group/2`, where `:mode` is the group's
URL mode.

User-driven actions (`mode: "manual"`):

| action | resource_type |
|--------|---------------|
| `publishing.post.created` / `.updated` / `.trashed` / `.restored` / `.unpublished` / `.categorized` | `publishing_post` |
| `publishing.group.created` / `.updated` / `.trashed` / `.restored` / `.deleted` | `publishing_group` |
| `publishing.version.created` / `.published` / `.deleted` / `.scheduled` / `.unscheduled` | `publishing_version` (`.scheduled` / `.unscheduled`: `ScheduledRelease`, metadata `version_number`; taking the post down drops a pending release) |
| `publishing.translation.added` / `.cleared` / `.deleted` | `publishing_content` |
| `publishing.category.created` / `.updated` / `.deleted` | `publishing_category` |
| `publishing.category.reordered` | `publishing_group` |
| `publishing.comment.created` / `.replied` | `publishing_post` (metadata `acting_user_uuid` / `impersonated_by_uuid` when the session has them, under core's own keys) |
| `publishing.module.enabled` / `.disabled` | `publishing_module` |
| `publishing.access.changed` | `publishing_post` (a post's rules) / `publishing_group` (a group's defaults) — metadata `change` (`signed_in_added`, `password_rotated`, `link_revoked`, `cleared`, `defaults_applied`, …) and `rule_kind`; never a password, hash, key or digest |
| `publishing.translation.requested` | `publishing_post` — written only by the machine API's `translate_post` (mode `auto`, API metadata plus `group_slug`, `version`, `targets`, `enqueued`, `conflicts`), because the per-language Oban jobs log as the key owner without API attribution |

Self-healing actions (`mode: "auto"`, no actor):
`publishing.content.language_normalized`, `publishing.content.merged`,
`publishing.content.promoted`, `publishing.content.metadata_promoted`,
`publishing.content.url_slug_resolved` (a read renamed a colliding url_slug),
`publishing.post.auto_trashed`, `publishing.post.pointer_cleared` (a stale active
version pointer cleared), `publishing.version.orphan_demoted`,
`publishing.version.duplicate_archived`.

### Machine API

`lib/phoenix_kit_publishing/api/` declares 20 admin tools (`API.Tools`, handed to
core by `Publishing.api_tools/0`, an optional `PhoenixKit.Module` callback). Core owns keys, scopes, validation, rate limits
and the confirmation flow; the module owns the tools and the data rules. Guide:
[dev_docs/guides/machine-api.md](dev_docs/guides/machine-api.md).

- **Never call a `DBStorage` write, an `Ecto.Repo` write, `ListingCache`,
  `PubSub` or the render cache from `api/`.** (`list_posts` reads the per-day
  counts through `Listing.group_date_counts/1`, which may fill the listing cache
  on a miss.) Writes go through `Posts`,
  `Versions`, `Groups`, `Categories` and `TranslationManager` with
  `Common.write_opts/3`, so caches, broadcasts and activity entries behave as for
  an admin click.
- **`update_post` always passes `publish: false`** and never sends `status`,
  `published_at`, `url_slug` or `tags`; `slug` only when the caller sent it. Tags
  are derived from body hashtags, there is no `tags` input.
- **A dry run writes nothing** (no context write, activity row, cache
  regeneration or broadcast) and reads posts WITHOUT the self-heal
  (`Refs.read_post_for_preview/3`). Danger functions, `Refs` and every preview path
  read only through calls that raise (`Common.categories!/1`,
  `published_post_counts!/1`, `DBStorage` reads); the banned reads that rescue to
  an empty result (`Categories.published_post_counts/1`, `list_categories/1`,
  `by_slug/2`, `categories_by_uuids/2`, `list_tree/1`, `Posts.read_post_by_uuid/3`,
  `SlugHelpers.slug_exists?/2`) and the reads that run the stale fixer
  (`Groups.fetch_group/1`, `get_group/1`, `list_groups/0,1`) are pinned out by
  `danger_static_test.exs`.
- **Option names never collide with a keyword option of the function they are
  passed to.** The API-owned names are exactly `:actor_uuid`, `:scope`,
  `:activity_mode` and `:log_metadata`. The activity mode travels in
  `:activity_mode`, NEVER `:mode`: `Groups.add_group/2` reads the group's URL mode
  from `:mode`, and a mode of `"auto"` there would silently build a timestamp
  group that can never be changed. Extra options are only ones the target
  documents (`publish:`, `locked_check:`, `target_status:`, the `add_group`
  options).
- **`Posts.update_post/4` takes `:locked_check`**, `fn locked_post, version ->
  :ok | {:error, term}`, run under the post row lock with the freshly locked row
  and the re-read version; absent means no-op. The API uses it to refuse a write
  that became live-version-dangerous (`went_live`) or hit a trashed post between
  the check and the write. The closure must not raise.
- **Error codes** come from core's set (`not_found`, `validation_failed`,
  `revision_mismatch`, `internal_error`, ...); a `validation_failed` carries
  `context.errors[].reason`, a batch row error carries the reason as its `code`.
  The full lists are in the guide and are pinned by `tools_conformance_test.exs`;
  a new string reason must be added to both. Never log request-derived values.

What needs a confirmation (`danger` of each tool, `API.Danger`; every function is
fail-closed: unprovable or raising means dangerous):

| Tool | Dangerous when |
|---|---|
| `publish_post`, `unpublish_post`, `schedule_post`, `trash_posts`, `translate_post`, `delete_categories`, `trash_groups`, `restore_groups` | always (`danger: :always`) |
| `create_post` | `content` trips the text rule |
| `update_post` | the text rule on `content`; or the post is not trashed, has an active version and the target version is the active one or is `published` / `archived`; or the target version waits for a scheduled release (`data["scheduled_at"]`), which makes it public by itself; or `slug` differs on a post with an active version |
| `set_translation` | the text rule on `content`; or the live-version or scheduled-release clause of `update_post` |
| `restore_posts` | a trashed post to restore has an active version |
| `upsert_categories`, `upsert_groups` | a row updates an existing record and effectively changes it (creating is never dangerous) |

The text rule is `API.TextScan.dangerous?/1`, five rules: `<` followed by a
letter, `/`, `!` or `?` (`html`); the token `[[post:` (`post_link`);
`javascript:` / `vbscript:` / `data:` after removing whitespace (`scheme`); a
markdown link or image destination outside http, https, mailto, tel and relative
(`//host` is not relative) (`link_scheme`); and text the renderer autolinks to
another scheme, read with printable-ASCII entities decoded: a bare `scheme://`
other than http and https, `xmpp:`, and `mailto:` preceded by an email
local-part character (`autolink_scheme`). It scans the submitted string only (no rendering), applies to draft
writes too, and caps a body field at 262,144 bytes. Tools exist only when the
loaded core can enforce the flow (`API.Gate`): otherwise every tool with a
`danger` is withheld, with one warning in the log. `Gate`'s `@markers` are two
internal functions of core, `PhoenixKit.API.Keys.active?/1` and
`PhoenixKit.API.Flow.gate/1`: a later core that renames or moves either one
takes the dangerous tools away on every host (with that one warning) until `@markers` follows.

### Landmines

- **A length cap must count code points.** Ecto 3.15's `validate_length/3`
  counts code points by default, as a `varchar(n)` column does; `String.slice/3`
  and `String.length/1` count graphemes, so a value with combining marks or
  emoji sequences can pass a grapheme cap and still fail the save. Cap a value
  that a `validate_length/3` or a column checks with
  `Shared.truncate_codepoints/2` (and measure with `Shared.codepoint_length/1`).

- **A stored body can hold Markdown backslash escapes.** From Leaf 0.10.0 the
  visual and hybrid surfaces write a typed `*`, `[`, `_`, `` ` `` or `<` as `\*`,
  `\[`, `\_`, `` \` `` and `\<`, and a line-start `# ` as `\# `. So body text
  never goes to a reader raw: run it through `Renderer.render_markdown/1`
  (`Web.HTML.extract_excerpt/1` for plain text). A new regex over the body must
  treat `\<Tag` as text: `mask_scanned_code/1` does it for the renderer's
  scanners, `Shared.strip_components/1` and the editor's raw-HTML guard use a
  lookbehind. `#tag` is safe, the escaper leaves `#` alone unless a space follows.

- **An empty line is a newline, not a paragraph.** Leaf 0.14 (alexdont/leaf#18)
  stores an empty line of the editor as one more newline than the blank line
  between two blocks (`"A\n\n\n\nB"` is two). Markdown ignores the extra
  newlines, so `EmptyLines.mark/2` gives each a marked paragraph before the
  renderer cuts the body into component segments, and `EmptyLines.show/2`
  draws it as `<p><br></p>` — Leaf's rules exactly (`Leaf.Markdown.to_html/2`:
  none above the first line, none inside fenced code or between two indented
  code lines, a component's body is its own); `empty_lines_test.exs` compares
  the renderer with Leaf document by document, odd cases included (a CRLF
  body or whitespace-only blank lines show no gap, a gap splits an ordered
  list: Leaf's behaviour, kept). Two departures, both where Leaf's editor
  would hide text in a chip: an escaped `\<Gallery>` and a tag inside a
  `~~~` fence are text, not a component. The marker (and the preserved
  tags' tokens) carry a nonce made per render (`EmptyLines.new_marker/0`),
  so author text can never pass for one. A new path that renders or
  rewrites a body keeps the newlines: one that squeezes runs of blank lines
  (an AI model) carries them as `<br data-pk-empty-line>` lines
  (`EmptyLines.to_placeholders/2` with the component tags as `protect:` /
  `from_placeholders/1`, as `AITranslatable` does) — not `&nbsp;`, which a
  body of the old editor holds itself and which must travel as it is.
  Bodies from before 0.14 may hold `&nbsp;` paragraphs; they render as
  before. Likewise a single `~` is a tilde, as in the editor: the renderer
  hides lone tildes from comrak's strikethrough, which would strike
  `~like this~` (only `~~…~~` strikes); its stand-in carries a per-render
  nonce too, so a literal U+E000 U+E001 (or `%EE%80%80%EE%80%81` in a link)
  is left alone, and a tilde after an escaped backslash (`\\~`) is a lone
  one.

- **A publishing setting that stopped being a publishing setting.**
  `publishing_default_language_no_prefix` is legacy — core's Languages module
  migrates it to `default_language_no_prefix` and owns it. Reading the
  `publishing_`-prefixed key gets a value nobody writes; go through
  `LanguageHelpers.default_language_no_prefix?/0`.
- **`ListingCache.invalidate/1` from a PubSub receiver storms the cluster.**
  `invalidate/1` erases locally AND broadcasts; the no-broadcast variant is
  `erase_local/1`, which is what `ListingCache.CacheSync` must call on receipt.
- **A peer node's `:persistent_term` listing cache never misses on its own.**
  It is process-less, so without `CacheSync` a peer kept serving pre-mutation
  listings until an unrelated LOCAL mutation. A mutation's `regenerate/2`
  announces `{:cache_regenerated, slug, node()}` on the node-level topic, and
  every OTHER node's `CacheSync` erases its copy (the per-group `:cache_changed`
  reaches only open admin Listings); a rebuild a mutation asked for that fails
  erases the old listing everywhere. Delivery is at-most-once PubSub:
  a partitioned node stays stale until its next local mutation or restart. The
  listing cache is eventually consistent, by design; erase-only, so an
  invalidation can never trigger a cluster-wide regeneration storm.
- **A version number compared as an integer against a PubSub payload always
  loses** — the payloads are strings. Symptom: the editor silently ignores
  `:translation_created` / `:translation_deleted`.
- **Custom `url_slug` uniqueness is application-level only.** There is no partial
  UNIQUE index, so a race or a path that skips
  `SlugHelpers.url_slug_exists?/4` can write a duplicate, after which the public
  read path's auto-renamer has to clean it up.
- **`mix precommit` can fail on a green suite.** `deps.unlock --check-unused` and
  `mix hex.audit` run in the alias; an unused lock entry or a retired transitive
  package fails the run with no test or compile error in sight.

### Content-Security-Policy

The module works under a host's nonce policy (`script-src 'self' 'nonce-…'`;
core's `guides/content-security-policy.md`). Templates read the nonce through
`PhoenixKit.Modules.Publishing.Web.CSP`, a thin layer over core's
`PhoenixKitWeb.CSP` (core 3.10, below the floor):

- **An inline `<script>` / `<style>` rendered per request** (the public
  templates in `web/html.ex`: reading progress, heading rail, timeline rail,
  helix fallback, comment fetch, scrollbar and note-panel styles) takes the
  nonce from `PhoenixKit.Modules.Publishing.Web.CSP` (`nil` / `""` when the
  page has none): `<script nonce={CSP.nonce(:script)}>`
  in HEEx, `"<style#{CSP.attr(:style)}>"` in a string. The
  tag is written in the template and its text comes from a `*_js/0` /
  `*_css/0` function, so the tag is never part of a constant string.
- ⚠️ **A nonce never goes into the rendered post body.** The body is cached
  (render cache) and the same for every reader: the stylesheets `Renderer`
  and `PageBuilder.Components.Image` append to it (`@helix_css`,
  `@showcase_css`, the note sheets, gallery keyframes, the dark-image sheet)
  stay bare `<style>`, and `Renderer` recognises them by exact text. They are
  styles only; a host with a strict `style-src` has to allow them another way.
- **No inline event handlers** (`onclick=` …): no nonce covers an attribute.
  Use a `phx-` binding or a hook. The module ships no JS file of its own, and
  the published core has no `data-pk-*` listeners.
- `ProjectDocsLive` (a nested view on bare `Phoenix.LiveView`) has
  `on_mount(PhoenixKit.Modules.Publishing.Web.CSP)`.
- **Leaf renders an inline `<style>` and `<script>` of its own.** The post
  editor (`web/editor.ex`) is the module's one Leaf render; it passes
  `script_nonce={CSP.nonce(:script) || ""}` and
  `style_nonce={CSP.nonce(:style)}`.
- **Render Leaf through `<.leaf_editor>`**, whose declared attributes catch a
  misspelt assign at compile time. `style_nonce` is Leaf 0.13.5, below the
  0.15 floor.
- With a style nonce Leaf moves its inline `style="…"` attributes to
  `data-leaf-style`, which its hook applies, so the Leaf JS the host serves
  must be as new as the package.
- The editor is part of the first (dead) render, where core's plug has read the
  nonces; after the socket connects core's admin live session and
  `use PhoenixKitWeb, :live_view` restore them. A new embedding of the editor
  outside core's live sessions needs both halves (`session:
  {PhoenixKitWeb.CSP, :live_session, []}`, `on_mount PhoenixKitWeb.CSP`).

`test/phoenix_kit_publishing/web/csp_inline_tags_test.exs` fails on a tag
without the nonce (the two cached-body files and the JSON-LD data block are
its listed exemptions), on a Leaf render without both nonces and on an inline
handler in `lib/`. `web/editor_csp_test.exs` in the same directory renders the
post editor with two different nonces, first and connected render. The module's
own inline `style="…"` attributes are not covered (the host keeps
`style-src-attr 'unsafe-inline'`).

## Architecture

A library, not an application: no endpoint, no repo, no supervision tree of its
own. The host app supplies all three; `children/0` contributes processes into
PhoenixKit's supervisor.

```
lib/phoenix_kit_publishing/
├── publishing.ex          # facade + PhoenixKit.Module callbacks + OG variable resolution
├── {groups,posts,versions,categories}.ex + db_storage.ex (+ mapper)   # contexts + the Ecto layer
├── {translation_manager,ai_translatable,group_ai_translatable,group_ai_translate_binding}.ex
├── {language_helpers,slug_helpers,hashtags,views,metadata,constants,shared,errors}.ex
├── {presence,presence_helpers,pubsub}.ex        # who edits what + broadcasts
├── collab.ex (+ collab/store)                   # live-editing rooms (Leaf.Collab) per document
├── {routes,router_dispatch}.ex                  # admin route tree; host-side public dispatch
├── migrations.ex                                # module-owned versioned migration chain (V1 = adoption)
├── stale_fixer.ex, activity_log.ex, group_settings.ex, comments.ex, gettext.ex
├── scheduled_release.ex                         # a version waiting to replace the live one (+ Oban worker)
├── media_folders.ex, media_adoption.ex, media_reorganizer.ex   # group media folders
├── listing_cache.ex (+ cache_sync, lock_table_owner), group_slugs.ex, renderer.ex
├── post_access.ex (+ post_access/viewer, grants, rate_limit)   # per-post access control
├── page_builder.ex (+ parser, renderer, components/)
├── schemas/               # 7 Ecto schemas (post_views has none)
└── web/                   # admin LiveViews, public Controller (+ 9 submodules), HTML
```

### Key modules

- `PhoenixKit.Modules.Publishing` — facade and behaviour implementation. Also
  carries `og_variables/0` / `og_resolve/2` for the `phoenix_kit_og` seam and
  `phoenix_kit_project_extensions/0` for the projects hub. The latter lives here,
  not in `PhoenixKitPublishing`, because the projects registry scans modules
  rather than file paths.
- `Publishing.DBStorage` — the only Ecto layer. Resolves the repo through
  `PhoenixKit.RepoHelper.repo()`, so multi-tenant hosts work.
- `Publishing.ListingCache` — `:persistent_term` listing metadata, capped at the
  most recent 5,000 posts per group. `invalidate/1` erases locally AND
  broadcasts; `erase_local/1` is the receive-side variant.
  `ListingCache.LockTableOwner` owns the regeneration-lock ETS table so it
  outlives request processes, and is the single writer of the listing terms:
  an install checks the erase tombstone and writes in one step inside it,
  ordered by `next_sequence/0` (strictly increasing, never a tie), so a
  regeneration that started before an invalidation can neither reinstall the
  old listing nor overwrite the tombstone. Reads stay lock-free
  `:persistent_term` lookups. `ListingCache.CacheSync` erases on a peer's
  invalidation or regeneration.
- `Publishing.GroupSlugs` — every group slug in `:persistent_term`, so
  `RouterDispatch` answers a request for no group without a query. A
  negative filter that must never miss a group: `DBStorage`'s group writes
  bump an `:atomics` generation (a set built under an older one is unused),
  `CacheSync` erases on every `publishing:groups` broadcast (sent after the
  commit, on every node) and a set lives five minutes at most. The counter is
  created by `CacheSync`; without it (this suite) every lookup asks the
  database.
- `Publishing.EmptyLines` — the editor's empty lines (Leaf 0.14's extra
  newlines) as the renderer draws them and the AI translation carries them.
- `Publishing.Renderer` — Markdown → HTML via MDEx/comrak, cached in
  `PhoenixKit.Cache` under `:publishing_posts` (24h TTL, max 2000, FIFO). The key
  folds a content hash and a `@cache_version` token, so an edit or a renderer
  change mints a new key instead of needing a purge.
- `Publishing.StaleFixer` — read-path repair; also auto-trashes empty posts past
  a grace period.
- `Publishing.MediaFolders` / `MediaAdoption` / `MediaReorganizer` — one media
  folder per group on core's `Storage.ResourceFolders` convention (pointer
  `groups.data["media_folder_uuid"]`, ready-made hooks `module_folder/3` and
  `folder_name/2`), and with `:post_media_folders` one per post inside it
  (pointer `data["media_folder_uuid"]` on every version of the post — posts
  have no JSONB column, no migration); the editor files every picked file
  into it,
  `MediaAdoption` (`mix phoenix_kit_publishing.media.adopt`) files existing
  post media once, and `MediaReorganizer` (`media_reorganizer/0`, core's
  `ResourceSource`) moves the folders when the host's hooks change. Design:
  `dev_docs/2026-09-25-publishing-media-reorganizer.md`.
- `Publishing.Errors` — every public-API error tuple returns either an atom
  listed in `@type error_atom` or one of six tagged tuples
  (`{:ai_translation_failed, _}`, `{:ai_extract_failed, _}`,
  `{:ai_request_failed, _}`, `{:source_post_read_failed, _}`,
  `{:publish_failed, _}`, `{:has_posts, count}`). `message/1`
  translates through this module's gettext backend, keeping the API layer
  locale-agnostic; `truncate_for_log/2` is the canonical way to put an opaque
  reason in a `Logger` call (500-char budget, appends `(truncated, N bytes)`). A
  new atom needs `@type error_atom`, the doctest example and a
  `def message(:new_atom)` clause — `errors_test.exs` enforces that every atom
  has a string.
- `Publishing.Web.*` — admin LiveViews (Index, New, Edit, Listing, Editor,
  Preview, PostShow, CategoriesLive, Settings) plus the public Controller and its
  submodules (Routing, Language, SlugResolution, PostFetching, PostRendering,
  Listing, Translations, Feed, Fallback) and `Web.HTML`.

### Discovery flow

PhoenixKit scans `.beam` files at startup, so adding the dep is the whole
install. `admin_tabs/0` + `settings_tabs/0` register pages and `route_module/0`
supplies the admin route tree, both compiled into routes at build time; settings
persist through `PhoenixKit.Settings`; `permission_metadata/0` declares the
permission that `Scope.has_module_access?/2` checks; `css_sources/0` returns
`[:phoenix_kit_publishing]` so the installer adds the Tailwind `@source` without
which Tailwind purges this module's classes. The settings tab's `metadata`
(`description`, `keywords`, `search`) is what core's Settings overview lists
and searches (core's `PhoenixKit.Dashboard.SettingsCatalog`); its labels are
`gettext_noop` msgids the settings page shows, and its `:tab` values are the
page's `?tab=` ids. A setting added to or renamed on the page goes into that
list too; `web/settings_live_test.exs` fails on a label the page no longer
shows.

### Data model

```
Group (1) ──→ (many) Post (1) ──→ (many) Version (1) ──→ (many) Content
```

- **`..._groups`** — content containers. `name`, `slug` (unique), `mode`
  (`"timestamp"` / `"slug"`), `status` (`"active"` / `"trashed"`), `position`;
  `data` JSONB holds type, item names, icon, feature flags, the 36 display
  settings (including `sitemap_exclude`, read by core's Sitemap source off
  the `list_groups/0` map) and `name_i18n`; `title_i18n` / `description_i18n`
  are reserved.
- **`..._posts`** — routing shell only: `slug`, `mode`, `post_date`, `post_time`
  (URL identity), `active_version_uuid` FK (null = unpublished), `trashed_at`
  (null = active), `created_by_uuid` / `updated_by_uuid`. No content, status or
  metadata — those live on versions.
- **`..._versions`** — source of truth for published state: `post_uuid`,
  `version_number` (unique per post), `status` (draft/published/archived),
  `published_at`, `data` JSONB (`featured_image_uuid`, tags, seo, description,
  `allow_version_access`, `sitemap_exclude`, `custom_fields` (a host's own
  string fields, normalised by `PublishingVersion.normalize_custom_fields/1`,
  read as `metadata.custom_fields`), `label` (a short name for the version,
  "Billing 0.27", shown in the public version menu; `metadata.version_label`
  and `version_labels` on the post map; not copied to a new version), notes,
  `created_from`). Status is
  version-level: every language in a version shares it.
- **`..._contents`** — per-language title and body: `version_uuid`, `language`
  (unique per version), `title`, `content` (markdown), `url_slug` (per-language
  routing), plus `status` / `data`. `data` holds the language's OG
  override (`og`), its slug history and `featured_image_override_uuid`
  (issue #74): the language's own featured image in place of the version's
  shared `featured_image_uuid`, on the post page, the OG image, the listing
  cards (`language_featured_images` in the listing map) and the API
  (`featured_image_override_id`); blank or absent means the shared image.
  The editor shows the shared image ("Shared by all languages") in every
  language and offers the language's own ("Only for <language>") on the
  others only, not on the primary one, whose image the shared one is; an
  override already stored there stays visible so it can be cleared. Read
  fallback: requested language → site default → first available.
- **`..._categories`** — hierarchical per-group taxonomy; nullable `parent_uuid`
  self-FK, `slug` unique per group, `name_i18n` display names, `data` JSONB
  (module chain V3) with `color` (hex or a daisyUI theme colour), `icon` (a
  heroicon name), `seo_title`, `seo_description` — validated strictly, since
  colour and icon reach a `style` attribute and a class. Deleting a group
  cascades; deleting a parent lifts children to the root. A parent is picked in
  core's `TreePicker` (the category form and the Move dialog), never an
  indented flat select; the tree leaves out the category's own subtree and the
  context still refuses a cycle.
- **`..._post_categories`** — post ↔ category M:N, post-level not per-version.
  Both sides cascade.
- **`..._post_views`** — one `(post_uuid, view_date)` counter row per day, queried
  without a schema module.

### PubSub topics

All broadcast through `PhoenixKit.PubSub.Manager` (the host's PubSub), never a
raw `Phoenix.PubSub` call.

| Topic | Built by | Payloads |
|-------|----------|----------|
| `publishing:groups` | `PubSub.groups_topic/0` | `{:group_created, %{uuid, slug}}`, `{:group_updated, %{uuid, slug}}`, `{:group_deleted, slug}` — receivers reload the group from the DB |
| `publishing:<group>:categories` | `categories_topic/1` | `{:categories_changed, group_slug}` after every committed create/update/delete/reorder/move; `CategoriesLive` reloads its tree |
| `publishing:<group>:posts` | `posts_topic/1` | `:post_created`, `:post_updated`, `:post_deleted`, `:post_status_changed`, `:version_created`, `:version_live_changed`, `:version_deleted` |
| `publishing:<group>:post:<slug>:versions` | `post_versions_topic/2` | version lifecycle for one post |
| `publishing:<group>:post:<slug>:translations` | `post_translations_topic/2` | `:translation_created` / `:translation_deleted`, version scope as a STRING |
| `publishing:post:<uuid>:fields` | `post_fields_topic/1` | `{:post_fields_saved, %{post_uuid, version, language, fields, by, source}}` after an editor's field save; the other editors of the post re-read |
| `publishing_collab:<post uuid>:v<N>:<lang>` | `Collab.topic/1` | a live room's own traffic (`Leaf.Collab`), plus `{:publishing_body_saved, doc, revision}` from `Collab.Store`, `{:publishing_live_stash, doc}` when the kept copies of refused text change, and `{:publishing_collab_removed, doc}` |
| `publishing_post_editors:<uuid>` / `publishing_group_editors:<group>` | `PresenceHelpers.post_topic/1` / `group_topic/1` | Phoenix.Presence diffs: who edits which post, version and language |
| `publishing:<group>:cache` | `cache_topic/1` | `{:cache_changed, slug}` after a mutation's regeneration; the admin Listing erases its node's copy |
| `publishing:cache_invalidations` | `cache_invalidation_topic/0` | `{:cache_invalidated, slug}` (erase everywhere) and `{:cache_regenerated, slug, origin_node}` (erase everywhere but the origin); `CacheSync` subscribes |

### Settings keys

Site-wide keys, all read through `PhoenixKit.Settings`.

| Key | Default | Description |
|-----|---------|-------------|
| `publishing_enabled` | `false` | Master on/off switch (via `enable_system/0`) |
| `publishing_public_enabled` | `true` | Serve public routes. Off and no `:public_url` hook: the admin shows no public links (`PublicUrl`) |
| `publishing_posts_per_page` | `20` | Listing pagination size (clamped 1–200) |
| `publishing_pagination_style` | `"numbered"` | The listing pager (`Web.HTML.pager/1`): `numbered` (first, last, the current page ±2, ±1 on a phone, Previous/Next), `compact` (Previous, "Page 7 of 62", Next and a GET go-to-page box) or `simple` (Previous/Next only); anything else is `numbered`. Read per request, not part of any cache. Every style wraps rather than widening the page |
| `publishing_reading_wpm` | `200` | Words per minute for the reading-time estimate (clamped 50–1000) |
| `publishing_slug_style` | `"transliterate"` | `transliterate` / `unicode` / `ascii`; anything else, or any error, falls back to `:transliterate` |
| `publishing_memory_cache_enabled` | `true` | Toggle the listing cache |
| `publishing_render_cache_enabled` | `true` | Toggle the Markdown render cache (global) |
| `publishing_render_cache_enabled_<slug>` | `true` | Per-group override for the render cache |
| `publishing_show_language_switcher` | `true` | Render the in-page language switcher on listing + post pages. Turn off when the host layout provides one |
| `publishing_show_admin_edit_button` | `false` | Render the in-page Edit button (listing + post pages) for admins who hold the `publishing` module permission. Off by default: the Edit target is handed to the host layout through `app_layout`'s `admin_edit_url` / `admin_edit_label` attrs (see "Admin Edit target"), so a layout that renders it (e.g. in its account menu) already shows the entry. Turn the button on when the host header does not show the Edit entry |
| `publishing_render_og_tags` | `true` | Render og/twitter/`name="description"` meta tags **in-page** (inside the public body), so previews work even when the host root layout ignores the forwarded `:og`. **Some scrapers read only `<head>`**: the recommended host setup is `<PhoenixKit.Modules.Publishing.Web.HTML.og_meta_tags og={assigns[:og]} />` in the root layout's `<head>` with this setting off (README, "OpenGraph tags belong in `<head>`"); core's own root layout already prints `@og` in `<head>`. Off avoids duplicates. The default stays on |
| `publishing_render_jsonld` | `true` | schema.org `Article` JSON-LD in-page on post pages, from the same refined `:og` map; `author` is a `Person` from the post's `author` custom field, else the site as an `Organization`. `escape: :html_safe` on the encode so no value can close the script tag early |
| `publishing_sitemap_refresh` | `true` | Ask core's Sitemap module for a debounced regeneration when a public URL appears, disappears or moves (`SitemapRefresh`). Also needs core's Sitemap module and its automatic regeneration on |
| `publishing_live_editing` | `true` | Simultaneous editing (`Publishing.Collab`): editors share each document's body through a live room. Off: the body saves with the fields; a save over a body somebody else saved meanwhile is refused, the writer's text kept as a copy (to put back) and the newer body loaded. The host's `config :phoenix_kit_publishing, :live_editing, enabled:` wins over it (the switch then shows as set by config) |
| `publishing_feeds_enabled` | `true` | RSS 2.0 per group at `/<group>/feed.xml` (localized variants too; newest 50 published posts for the language). `feed.xml` is a reserved tail segment in `Routing.parse_path/1`. Off → 404, never the smart fallback (a feed URL must not redirect to HTML). Canonical-prefix 301s ARE emitted feed-to-feed, matching `rel="self"` |
| `publishing_unique_views` | `true` | One view per visitor per post per day: a session carrying the dedup marker is the visitor, a cookieless request is a keyed hash of its address (the LAST `x-forwarded-for` hop, the one the site's proxy appended — the first is the client's to forge — else `remote_ip`) held for the day in `Views.VisitorTable`, capped at 500k rows a day, never the raw address; readers behind one address count once until their browser keeps the marker. Off → every page open counts |
| `publishing_access_grant_days` | `30` | How long a typed password or a redeemed secret link stays in the reader's access cookie (1–365) |
| `publishing_access_forbidden_status` | `"404"` | A signed-in reader without the right: `"404"` answers exactly as a missing post (default), `"403"` renders `Web.HTML.access_forbidden/1` |
| `publishing_translation_endpoint_uuid` | unset | Admin override for the AI endpoint used by translation |
| `publishing_translation_prompt_uuid` | unset | Admin override for the AI prompt used by translation |

`default_language_no_prefix` is **core's** Languages setting, not a publishing
key; core migrates the legacy `publishing_default_language_no_prefix` key onto
it. Read it via `LanguageHelpers.default_language_no_prefix?/0`.

Per-group display settings live in each group's `data` JSONB, not in settings
keys — see
[dev_docs/guides/group-display-settings.md](dev_docs/guides/group-display-settings.md).

### Permissions

Base key `"publishing"` (`permission_metadata/0`: label "Publishing", icon
`hero-document-duplicate`) reaches the module and covers writing and managing
posts. Two sub-permissions, checked by the module itself through
`Publishing.Access` (`Scope.can?/2`, never raw key membership):

| Key | Allows | Checked in |
|-----|--------|------------|
| `publishing.manage` | Create, edit, trash, restore and permanently delete groups; a group's default access rules | `Web.New` and `Web.Edit` at mount and on submit; `AccessPanel` on every event for a group owner; `Web.Index` on `trash_group` / `restore_group` / `delete_group`; the `upsert_groups`, `trash_groups` and `restore_groups` API tools (`permission:`) |
| `publishing.settings` | The settings page and every event on it | `Web.Settings` at mount and in its single `handle_event/3` |

Buttons for a right the viewer lacks are hidden (`@can_manage_groups`), but
the server-side check is the guard. The admin tab carries `"publishing"`; the
settings tab carries `"publishing.settings"` so the sidebar hides it, but it
has no `live_view:` (the routes come from `route_module/0`), so core's admin
`on_mount` still gates that page on the base key — the LiveView's own check is
what refuses it. Admin gets the sub-keys from core's boot auto-grant, Owner
through `"*"`; `migrate_legacy/0` grants each once to every role that already
held `"publishing"` (`Publishing.PermissionBackfill`, flags
`publishing_manage_backfilled` / `publishing_settings_backfilled`, set only
after every grant succeeded so a failed pass retries next boot). A role given
`"publishing"` later gets the narrow meaning. `Scope.can?/2` also requires the
module to be enabled, so with Publishing off nobody but the module toggle on
core's Modules page reaches these rights.

`Web.Edit`'s AI-translate modal events (`ai_translate_lang` enqueues jobs) are
handled by `phoenix_kit_ai`'s `AITranslate.Embed` hook, which checks no
permission; the page's own `on_mount({__MODULE__, :gate_ai_translate})`,
declared BEFORE `use ...AITranslate.Embed` (hooks run in attach order),
refuses them when the live scope lacks `publishing.manage`. Another page that
uses the Embed needs the same gate.

### Host-consumable conn assigns

Both are set on `conn.assigns` by `Web.Controller` and forwarded through
`LayoutWrapper.app_layout`'s generic `:module_assigns` map from the public render
branches (`index/1`, `show/1` in `Web.HTML`).

| Assign | Shape | Notes |
|--------|-------|-------|
| `:phoenix_kit_publishing_translations` | list of `%{code, name, flag, url, current, enabled}` (`name` is the language's name in itself, `LanguageHelpers.native_display_name/2`: a reader's switcher shows "Eesti", not "Estonian") | Always set on listing + post conns, regardless of `publishing_show_language_switcher`. Exactly those six fields on both route types — the controller normalises at the boundary, stripping internal-only fields (`display_code`; on post routes also `known`) so external consumers get one uniform shape. `enabled` is `false` only for the current entry when it is a legacy/disabled language (every other disabled entry is dropped, since it is not publicly routable) — hosts use it to keep that entry out of hreflang |
| `:og` | listing: `%{title, url, locale, type: "website"}`; post: `%{title, description, image, url, locale, type: "article"}` plus up to three `og:image:*` hints (`image_width`, `image_height`, `image_type`) | 4 fields on listings, 6–9 on posts. `description` and `image` may be `nil` |

**Function-component layouts only see declared attrs.** Both assigns reach
`root.html.heex` (a plain template) but NOT `<.app_layout>` or the host's
`Layouts.app` unless every wrapper declares and forwards them. The chain is:
controller sets the assign → publishing's public render branches pass it in
`module_assigns={%{…}}` → core's `LayoutWrapper.app_layout` declares the generic
`:module_assigns` map attr and merges its keys into the top-level assigns before
invoking `Layouts.app/1`. The map is generic on purpose — core must not carry a
hard-coded list of every module's host-consumable keys. A host reading from
`root.html.heex` needs none of this; a host reading from `Layouts.app/1` needs
all three steps. `language_switcher_exposure_test.exs` ("host-integration
boundary") pins the chain.

Core's switcher takes the translations assign directly through
`per_translation_urls={assigns[:phoenix_kit_publishing_translations]}` on
`PhoenixKitWeb.Components.Core.LanguageSwitcher.language_switcher_dropdown`. With
it, the switcher uses publishing's per-translation URLs — necessary for groups
with per-language URL slugs, where a simple locale rewrite produces wrong URLs;
without it (and per-language, for languages with no translation) it falls back to
the locale-rewrite default.

### Admin Edit target

Every public branch that has an admin counterpart (group listing, category
archive, post, versioned post, date-only post) calls
`PhoenixKitWeb.AdminEditHelper.assign_admin_edit/3` with `permission:
"publishing"`: the scope needs the Publishing module permission, not only
admin-area access, so an admin scoped to another module gets no link. The
result (`:admin_edit_url` / `:admin_edit_label`) is handed to the layout through
`LayoutWrapper.app_layout`'s declared `admin_edit_url` / `admin_edit_label`
attrs, NOT through `module_assigns` (a `module_assigns` value skips core's
permission gate). Core renders nothing for it on a public page by itself: the
entry appears only if the HOST layout renders `assigns[:admin_edit_url]` (for
example with core's `admin_edit_link` or `user_dropdown`); with no host layout
configured nothing shows it. The in-page Edit button is the fallback and is OFF
by default (`publishing_show_admin_edit_button`): switch it on when the host
header does not show the Edit entry. With it on, the markup is the
historical `btn btn-sm btn-outline` link. The category archive's target is the
categories page; a tag archive has none. `admin_edit_account_menu_test.exs`
pins the hand-off, the permission gate and the switch.

## Per-post access control

`Publishing.PostAccess` (resolver, writes, summary), `PostAccess.Viewer`
(who is asking), `PostAccess.Grants` (the encrypted `pk_pub_access` cookie),
`PostAccess.RateLimit` (password attempts, core's Hammer backend),
`Web.Controller.AccessGate` (the controller side) and
`Web.Components.AccessPanel` (the editor and group-edit panel). Rules live in
`phoenix_kit_publishing_access_rules` (chain V4, schema
`PublishingAccessRule`); a post with no gating rule is public, and a site with
no rules renders every public surface byte-for-byte as before —
`access_baseline_test.exs` compares against snapshots recorded before the
feature existed (re-record only for a deliberate change to a public page:
`PK_RECORD_BASELINE=1 mix test <that file>`).

- **The name `Publishing.Access` was taken** (the admin sub-permissions), so
  the resolver is `PostAccess`. Don't merge them: one answers "may this admin
  manage groups", the other "may this reader open this post".
- **Decision order in `PostRendering`: access FIRST**, right after the read,
  before the draft/stub/fallback-language checks — so a post a reader may not
  open answers the same whatever else is true of it. `:not_found` (secret-link
  posts, all rules expired, and by default `:forbidden`) goes through the
  controller's own `handle_not_found(conn, :not_found)`: byte-for-byte the
  missing-post answer, with no access headers. `access_control_test.exs`
  compares the two responses.
- **A post that is not live answers as missing, rules or not.** A draft, a
  post scheduled ahead or a version nobody may browse never shows the
  password form or the sign-in redirect (`PostRendering`'s `live?/1`): the
  form would confirm a post before it is published, and could not unlock it.
- **Every path that can name a post checks it:** the post, versioned and
  date-only URLs (`AccessGate.check/2` in `PostRendering`), the old date URL
  of a group converted to slug mode (`converted_group_url/5` in
  `Web.Controller`: nil, so an empty-date answer, for a reader who could
  never get in), the old-slug 301
  (`SlugResolution.resolve_url_slug/4`'s `:access` option: only for a reader
  who may open the post or carries a valid secret link, so a link shared
  before a rename still redeems), the smart fallback's
  sibling-language/time targets (`Fallback.openable?/1`, reader kept in the
  process dictionary for the duration of `handle_not_found/2`), the comment
  POST (`comment_target/4`), `[[post:…]]` link targets
  (`DBStorage.list_published_link_targets/1` through `visible_query/1`) and
  core's sitemap (`Posts.list_posts/2` marks a protected post
  `metadata.sitemap_exclude: true`, which core's source honours).
- **The password form posts through `create_comment/2`** (`pk_access=unlock`):
  core declares exactly one POST route for publishing's public pages and it
  names that action. Failure text is generic; attempts are counted before the
  Bcrypt check.
- **Secret links** store only `sha256(key)`; the key is shown once in the
  panel, inside the post's public URL (no link is offered while the post has
  none). A reader already let in whose request carries the key is 302'd to
  the clean URL too (`respond/4`'s `:clean_url`). `?access_token=` is redeemed into the cookie and the reader is 302'd to the
  same URL without it (`Referrer-Policy: no-referrer`). `Viewer` accepts only
  a url-safe base64 key of 40–64 characters, so nothing else reaches the
  digest compare.
- **Editors bypass** (`Scope.can?(scope, "publishing")`); `?pk_preview=anonymous`
  drops scope and cookie for that request.
- **Group defaults** are rule rows with `group_uuid`; `Posts.create_post/2`
  copies them (never tokens) before the listing rebuild.
  `apply_group_defaults/2` refuses (`:no_defaults`) a group with no default
  gate, which would otherwise strip every post's own rules, and takes the
  group and post row locks the other rule writes take. The group panel's
  events need `publishing.manage`; a post panel's need `publishing`. The group's
  `settings` row also carries `list_protected` (list protected posts to the
  readers who may open them, off by default).
- **Every write rebuilds the group's listing cache** (it carries the
  protected flag) and asks for a sitemap refresh.

- **URL shapes count public posts only.** A timestamp post's date-only URL
  is chosen over the date's PUBLIC posts (`build_date_counts/1`,
  `Posts.count_posts_on_date/2`, `list_public_times_on_date/2`), and a
  protected post's own URL always carries its time (`build_post_url/4`,
  from the `:access_protected` flag or, with no counts passed, by uuid). The
  date-only route falls back to the date's protected posts only when it has
  no public one, and only to those the reader may open or could be admitted
  to (`PostRendering.date_only_times/3`). The language-segment check counts
  only posts the reader may open (`Language.has_content_for_language?/3`,
  `PostAccess.openable_entries/2`). `access_url_shapes_test.exs`.

- **No rules table, no rules.** `PostAccess.rules_table?/0` probes for the
  table once (cached per repo in `:persistent_term`; a miss is asked again
  on each read), and `list_rules/1`, `protected_post_uuids/1` and
  `visible_query/1` answer "nothing protected" while it is missing, so code
  deployed before V4 serves every post as public instead of a 500
  (`access_pre_v4_test.exs`). A new read of the rules table goes through
  one of those three.
- **The missing-post answer is equal in everything but timing.** For a
  secret-link post (and, by default, a signed-in reader without the right)
  the status, `Location`, headers, cookies and body are those of a slug that
  never existed (`access_control_test.exs` compares them). The work behind
  them is not: the post is read and its rules queried (about one indexed
  query) before the missing-post handler runs, and an old slug or a
  date-only URL of such a post does its lookup first too. Accepted: a
  timing difference of that size is not a practical oracle over the
  network, and padding every miss would cost every reader.

- **Files of protected posts** (`PostAccess.FileGuard`, answered for core's
  `Storage.AccessGuard` through `Publishing.file_access_guard/2`). An index
  `%{file_uuid => [post_uuid]}` of the files ONLY protected posts use (every
  version and language: version `featured_image_uuid` / `audio_uuid`, content
  `featured_image_uuid` / `featured_image_override_uuid` /
  `featured_image_id` / `og.image_uuid`, body
  `file_uuid="…"` and `/file/<uuid>/` refs; minus those a public post's LIVE
  version shows) lives in `:persistent_term` for 60 s and is dropped by every
  `ListingCache.regenerate/2` after a write (never a cold refill with
  `broadcast: false`, which changed nothing) and by `ListingCache.invalidate/1`
  — on every node (`FileGuard.invalidate_everywhere/0` broadcasts
  `{:file_guard_invalidated, origin}` on the cache-invalidation topic and
  `CacheSync` drops the peers' copies, also on `{:cache_invalidated, _}`),
  the 60 s lifetime being the backstop. A build that raises is not caught,
  so core denies the file (fail-closed); a file outside it is `:allow` after a map
  lookup. Inside it: `:private` for `publishing` / `media` holders and for a
  reader `authorize_view/2` admits to one of the posts, `:deny` otherwise. A
  protected post renders its files as signed kit URLs
  (`Renderer.with_signed_files/2`, the `:sf` render-cache key token,
  `PageBuilder.Components.Image.signed_src/1`, `featured_image_url/2` and the
  OG image on the post's `:access_protected` flag). The guard applies to kit
  routes. A private bucket is required to protect the storage origin. Residual (accepted): a file another module
  shows publicly while a protected post also uses it is guarded too. `post_access/file_guard_test.exs`
  (its end-to-end case runs core's own `AccessGuard`).

## Database & migrations

Core's `V135` squash baseline still **creates** the group/post/version/content
four tables on every existing/fresh install, `V159` creates
categories/post_categories/post_views, and `V164` rebuilds
`idx_publishing_posts_group_slug` as a partial unique index. This module now
owns all 8 tables' **future shape** (core creates 7 of them; V4 creates
the eighth) through its own versioned chain,
`PhoenixKitPublishing.Migrations` (`migration_module/0`), which
`mix phoenix_kit.update` discovers and drives the same way it drives core's
own chain. The installed version is read through core's
`PhoenixKit.Migrations.ModuleChain`: `0` means the table is absent or has no
marker, and a catalog that cannot be read raises, never answers `0`. V1 is a pure **adoption** (Phase 0): it changes nothing except
stamping a `pkpub_schema:1` marker (a `COMMENT ON TABLE`) on the anchor
table, `phoenix_kit_publishing_groups` (the root of this chain's FK tree) —
every `CREATE TABLE`/PK/UNIQUE-constraint/index/FK statement is
`IF NOT EXISTS`/DO-guarded and semantic (matches by shape via
`pg_constraint`/`pg_index`, never by object name alone — a renamed host must
never get a duplicate), so on every existing install it is a no-op against
tables core already built. V2 is the chain's first **shape change** (Phase
1): two non-unique btree expression indexes over the media-folder pointer,
`lower(data->>'media_folder_uuid')` — `idx_publishing_groups_media_folder`
on `phoenix_kit_publishing_groups` and `idx_publishing_versions_media_folder`
on `phoenix_kit_publishing_versions` — which `MediaReorganizer` joins
through and nothing in V1 served. It changes nothing else: no column,
constraint, table or row; both guards match on `pg_get_expr(indexprs)`, so a
renamed host is recognised, not duplicated, and the canonical name is only
the first candidate — a host whose `idx_publishing_*_media_folder` name is
already taken by ANOTHER expression gets the shape under `<name>_v2`,
`_v3`, … (the first free name), never a silent `IF NOT EXISTS` no-op that
stamps V2 over a missing index. `down/1` never drops any of the 8 tables,
for any target — below V2 it removes exactly those two indexes by the same
shape match, whatever name they landed under, leaving a same-named index on
a different expression alone, then re-stamps or clears the marker. V3
adds `data jsonb NOT NULL DEFAULT '{}'` to `phoenix_kit_publishing_categories`
(`ADD COLUMN IF NOT EXISTS`; core's `ModuleOwnedTables` lists the table as
this module's, which sanctions altering it); a rollback below V3 only moves
the marker and leaves the column and its contents. `mix phoenix_kit.repair`
reports it as an info-level extra column. V4 creates
`phoenix_kit_publishing_access_rules` (per-post access control) — a table
core never had, so it comes from this chain on every install — with its
primary key, `post_uuid` / `group_uuid` btree indexes and two cascading
foreign keys, all through V1's semantic guards; down below V4 only moves the
marker. Its objects are in `ExpectedSchema` (generated with core's
`generate_module_manifest.exs`; regenerate it at every chain change). See
`PhoenixKitPublishing.Migrations`' moduledoc for the full ownership
writeup, including why there is no `ADD COLUMN`/`DROP NOT NULL` safety-net
section here.

V2 needs nothing from core's `ExpectedSchema` manifest: `mix
phoenix_kit.repair` reports drift and never drops an object, and no
module's own chain registers its objects there. The one core-side step a
shape change here can need is excluding, from core's baseline generator,
an object that core created and this chain alters — V3's column, which
core's next baseline squash must not drop; under core's plan that squash
leaves module-owned tables out altogether. Phase
2 (a future core baseline
squash that drops these tables from core) is already covered: the chain
alone builds the complete shape of all 8 tables from nothing, so a fresh
install still gets a working schema even without core's chain
(`migrations_catalog_parity_test.exs` proves it, catalog row for row).

All tables use UUIDv7 primary keys, and every table-backed schema declares
`use PhoenixKit.SchemaPrefix`.

## Testing

Test database `phoenix_kit_publishing_test`. Unit tests (schemas, changesets,
pure functions) always run; DB-backed tests are tagged `:integration` and
`test_helper.exs` excludes them when core's `PostgresPreflight` cannot reach the
database. A database that answers but cannot be brought to the current schema
(one below core's migration floor, or a SQL error in this module's chain) fails
the run instead of excluding most of the suite; `mix test.reset` rebuilds it. Integration tests live in
`test/phoenix_kit_publishing/integration/`, controller tests in
`test/phoenix_kit_publishing/web/controller/`.

`test_helper.exs` builds the schema with
`PhoenixKit.Migration.ensure_current(TestRepo, log: false)` — the same call a
host makes in production, and the one that re-applies newly shipped `Vxxx`
migrations on every boot by handing Ecto.Migrator a fresh wall-clock version.
There is no module-side DDL anywhere, so test/prod schema drift is impossible by
construction. It then starts `PhoenixKit.PubSub.Manager`,
`PhoenixKit.ModuleRegistry`, `PhoenixKit.Cache.Registry` (without it the render
cache's rescue clauses swallow every cache path), a `PhoenixKit.TaskSupervisor`
(the Listing LV spawns a stale-fixer task and would otherwise crash `:noproc`), a
supervisor for `Publishing.Presence` (Presence-via-`use` needs a live registry
before any test runs), `Collab.children/0` (live-editing rooms; `config/test.exs`
lengthens `flush_after` (rooms write only when a test asks) and shortens `idle_after`, LiveCase stops every room before the
sandbox owner goes, and `@tag live_editing: false` runs a test with rooms off), and — only when the DB is available — the two test
endpoints. It also pins `{PhoenixKit.Config, :url_prefix}` to `"/"` in
`:persistent_term` so public URL builders match the test router.

Support modules under `test/support/` (compiled via `elixirc_paths(:test)`):

- `Test.Repo`; `Test.Endpoint` / `Test.DispatchEndpoint` (minimal
  `Phoenix.Endpoint`s with a `Phoenix.LiveView.Socket`; the dispatch pair
  exercises `RouterDispatch`); `Test.Router` / `Test.DispatchRouter` (routes
  matching `Web.Controller.show/2` plus admin LV routes wrapped in
  `live_session :admin_publishing` / `:admin_publishing_settings` with the
  `:assign_scope` on_mount hook).
- `Test.Layouts` — minimal root + parent layout stand-in. `Layouts.app/1` renders
  flash divs (`#flash-info`, `#flash-error`, `#flash-warning`) so LV tests can
  assert flash content with `render(view) =~ …`.
- `Test.Hooks` — the `:assign_scope` `on_mount` hook: pulls
  `phoenix_kit_test_scope` from the session (set with `LiveCase.put_test_scope/2`)
  and assigns `:phoenix_kit_current_scope`, `:phoenix_kit_current_user`,
  `:current_locale_base`, `:current_locale`, `:url_path`, mirroring core's
  production auth hook.
- `PhoenixKitPublishing.{ConnCase, LiveCase, DataCase}` plus `PhoenixKit.DataCase`
  (in `phoenix_kit_data_case.ex`) — case templates. ConnCase does sandbox checkout
  plus `with_scope/1`; LiveCase runs the sandbox in shared mode and adds
  `put_test_scope/2` and `fake_scope/1`. `fake_scope/1` holds `publishing`,
  `publishing.manage` and `publishing.settings` unless `permissions:` says
  otherwise, and LiveCase turns `publishing_enabled` on for every test (tag
  `publishing_enabled: false` to opt out) because `Scope.can?/2` refuses a
  disabled module's keys; `test_helper.exs` registers the module with
  `ModuleRegistry` for the same reason.
- `PhoenixKitPublishing.ActivityLogAssertions` — `assert_activity_logged/2`,
  `refute_activity_logged/2`, `list_activities/0`, imported into DataCase and
  LiveCase. Queries `phoenix_kit_activities` with raw SQL and normalises
  Postgres's 16-byte UUIDs against the string UUIDs callers pass.
- `PhoenixKitOG` (in `phoenix_kit_og_stub.ex`) — test-only stand-in taking the
  real plugin's module name so `maybe_refine_og_with_module/4` dispatches to it.
  Its `refine_og/4` raises for exactly one post title so the guarded seam can be
  proven; it must NOT raise unconditionally, or the clause is inferred as
  returning `none()` and the compiler flags the controller's handling of the
  result as unreachable.

`config/test.exs` points `PhoenixKit.Config :layout` at the test layouts so
`LayoutWrapper.app_layout` does not fall back to `PhoenixKitWeb.Layouts.root`,
which needs `PhoenixKitWeb.Endpoint`. `PhoenixKit.Config` key
`:publishing_settings_module` swaps the settings backend, which is how tests
drive `enabled?/0` without a DB.

Reference tests: `web/controller/show_layout_test.exs` (controller through the
layout), `web/settings_live_test.exs` (LV smoke),
`integration/activity_logging_test.exs`, `web/controller/public_routes_test.exs`
(smart-fallback contract), `web/controller/language_switcher_exposure_test.exs`
(host-integration boundary), `errors_test.exs`, `group_settings_test.exs`,
`core_pin_conformance_test.exs`, `schema_prefix_conformance_test.exs`,
`web/editor_switch_content_test.exs` (the Leaf hand-over and flush protocol),
`web/client_events_test.exs` (every pushed event has a listener).

The test router declares the admin LV routes in both the bare and the
`/:locale/admin/…` shape inside one `live_session`, as production does: with
languages enabled `Routes.path/1` emits `/en/admin/…`, and an editor
`push_patch` (a language or version switch) that lands outside the current
root view is refused by the LiveViewTest proxy instead of reaching
`handle_params`. The suite has flaked on sandbox/activity-log timing; the
repeat loop in Commands is the stability check.

## Feature notes

| Feature | The constraint that must hold | Guide |
|---------|-------------------------------|-------|
| Public dispatch (`RouterDispatch`) | The host router's `call/2` override and `restore_path/2` are a pair: without the restore, the canonical-URL redirect emits the internal prefix and loops forever. Never add a second `call/2` override. | [dev_docs/guides/router-dispatch.md](dev_docs/guides/router-dispatch.md) |
| Smart fallback / 404 policy | A missing GROUP renders 404; only a missing child of an existing group redirects. Under `url_prefix: "/"` the alternative hijacks host paths. | [dev_docs/guides/router-dispatch.md](dev_docs/guides/router-dispatch.md) |
| Sitemap exclusion | The sitemap knobs live where core's Sitemap source reads them: `sitemap_exclude` is a top-level key on the `list_groups/0` group map and `metadata.sitemap_exclude` on the `list_posts/2` post map (version `data`, mapped from the latest version like `allow_version_access`). Publishing never filters for the sitemap itself; `integration/sitemap_source_test.exs` runs core's real source against both. | — |
| Scheduled release (`ScheduledRelease`) | A version scheduled while another version of the post is public stays a draft and carries `data["scheduled_at"]` (`"YYYY-MM-DDTHH:MM"`, the site's clock) and `data["scheduled_by"]`; the live version stays public until then, and the post's date (its address) does not move. It is released by an Oban job (`ScheduledRelease.Worker`, queue `:default`, unique per post, version and time), and, when no job ran, by the first public post read or editor load that finds it due (`due?/1` reads the post map's `version_schedules`, no query; `release_due/1`). Every release publishes through `Versions.publish_version/4` with `:release_of`, which checks under the publish lock that the version is still a draft carrying that time and drops the marker in the same transaction, so two paths never publish twice, an older release never lands after a newer one, and a moved, cancelled or archived schedule makes an old job a no-op; a job that runs before its time on the site's clock snoozes. A release that can never publish (no title, trashed post, not a draft) drops the marker and logs it. Any status change of a version drops its marker in the same write (`PublishingVersion.changeset/2`: publishing, archiving, deleting, back to draft), and so do unpublishing and trashing the post (`DBStorage.clear_pending_releases!/2`; `trash_post/1` runs it in its transaction), so a restore revives nothing; a new version never copies one. `schedule/5` refuses under the post lock a post of another group (`:not_found`), a trashed post (`:post_trashed`), a post with no live version (`:no_active_version`), a version that is not a draft (`:invalid_status`) and a draft older than the live version (`:version_moved`); a due release of a post with no live version is spent. With no public version, scheduling dates the post ahead and publishes it, as before (`Constants.scheduled_ahead?/1` hides it on read). The machine API's `schedule_post` still uses the old path. Listings do not trigger the catch-up. `integration/scheduled_release_test.exs`, `web/controller/scheduled_release_read_test.exs`. | `@moduledoc` on `Publishing.ScheduledRelease` |
| Editor status row and settings drawer | The version's status is a pill above the title (`Web.Editor.Status`: draft warning, scheduled info, published success, archived neutral) whose menu opens a dialog; opening it or Cancel saves nothing, Confirm saves through `Persistence.perform_save/2` (after Leaf's flush) or `Versions.unpublish_post/3` for what a save may not do. A confirm belongs to the dialog as it stood (`confirmation_ref`, renewed when the dialog opens or its field changes): a flush reply for a dialog since cancelled, edited or reopened does nothing, the intent the button showed is the one carried out (a time that went by during the flush is refused), and a save that was blocked puts the form's status and date back, so the next autosave cannot publish. A new post or a new translation is saved first, then published. A dialog remembers the post's stored state (`Status.fingerprint/1`, two queries, only when it opens) and is disabled when a colleague changes it. Dialogs and their flashes name the post, never a version number; the publish dialog's button follows its time field live (`Status.intent/1`), and its checks lead to their place (the drawer section or the language line) without saving. Everything else is in `#editor-settings`, a non-modal drawer (`xl`+ docks beside the editor; narrower a full-screen sheet), a form of its own with the same `update_meta` event; its open state is kept in the user's `custom_fields` (`publishing_editor_settings_open`, core's `merge_user_custom_fields/3`, feature-detected). While the socket is down the save indicator gives way to an offline note (`#editor-offline-status`, CSS only, LiveView's `phx-client-error` class), and `#editor-grid` carries core's `data-pk-unsent-guard` (core's offline foundation in `phoenix_kit.js`: the browser's leave prompt for edits made while not online; inert on a core without it). `web/editor_status_row_test.exs`. | `@moduledoc` on `Web.Editor.Status` |
| Sitemap refresh | Publishing, unpublishing, and trashing or restoring a post with a live version, a live post's slug, `url_slug` or `sitemap_exclude` change, a group's slug or `sitemap_exclude` change, a group trash, restore or delete and a mode conversion call `SitemapRefresh.request/0`, which inserts core's `Sitemap.SchedulerWorker` job (the `regenerate_module_now/1` args, `source: "publishing"`) 30 s out and unique over the waiting jobs, because core's job is not unique: a bulk import queues one regeneration, not one per post. Guarded like every optional seam (`Code.ensure_loaded?` + `function_exported?` + rescue/catch, skipped while `sitemap_enabled`, core's `sitemap_schedule_enabled` ("Automatic regeneration"; core's worker does not check it for a manual job, so Publishing does) or `publishing_sitemap_refresh` is off, or Oban is not running); it never fails a publish. `integration/sitemap_refresh_test.exs`. | `@moduledoc` on `Publishing.SitemapRefresh` |
| Per-group display settings | A new setting must be added in all five places (`Constants` → schema accessor → `merge_group_config`/`db_group_to_map` → edit form → `GroupSettings` spec) or the spec test fails; `update_group/3` stays lenient, `validate_group_settings/1` stays strict. | [dev_docs/guides/group-display-settings.md](dev_docs/guides/group-display-settings.md) |
| Translatable group name | Overrides live in an isolated `data["name_i18n"]` map, never in the multilang helper's `data`-owning convention, which would clobber the display settings. The slug is never translated. | [dev_docs/guides/group-display-settings.md](dev_docs/guides/group-display-settings.md) |
| Activity logging | An audit failure never crashes its mutation, and a changeset never reaches metadata. | [dev_docs/guides/activity-logging.md](dev_docs/guides/activity-logging.md) |
| Language routing and dialects | Segment ≠ identity, every dialect match is case-insensitive, only the primary goes prefixless, and the editor resolves base → dialect through `resolve_language_for_post/2` before deciding new-vs-existing translation. | [dev_docs/guides/language-routing.md](dev_docs/guides/language-routing.md) |
| OpenGraph metadata | `build_og_data/4` layers derived defaults → per-post `content.data["og"]` override → the optional `phoenix_kit_og` plugin, highest last; the plugin seam stays fully guarded (`Code.ensure_loaded?` + `function_exported?` + rescue) so a host without it falls back unchanged. The in-page copy is gated per request by `publishing_render_og_tags` and deliberately sits outside the render cache, so toggling takes effect immediately. | `@moduledoc` on `Web.Controller` |
| Language switcher | `:phoenix_kit_publishing_translations` is exposed regardless of `publishing_show_language_switcher`, so a host can render its own switcher either way. | Host-consumable conn assigns, above |
| Per-post access control | One resolver, `PostAccess.authorize_view/2`, and one filter: `PostAccess.visible_query/1` for database listings, the listing cache's `:access_protected` flag (`PostAccess.public?/1`) for cached ones. `PostFetching.list_posts_with_cache/1` returns PUBLIC posts only, so every reader-facing listing (listing, search, feeds, archives, related, prev/next, `list_published/2`, `category_counts/2`) is closed by default; `list_all_posts_with_cache/1` is for URL arithmetic only (`group_date_counts/1`). A NEW public surface reads one of those two, or asks `AccessGate.check/2` for a single post — see "Per-post access control" below. | `@moduledoc` on `Publishing.PostAccess` |
| Comments seam | Optional and guarded: no production dep, every call `Code.ensure_loaded?` + rescued, and rendering needs module installed AND enabled AND the group's `comments_enabled`. `Controller.create_comment/2` checks the module, public and group settings, post visibility, honeypot, signed form age (3s–1 day) and login. Plain forms redirect with a flash. The fetch enhancement reads JSON and refreshes the thread for published comments. A held comment returns `pending: true` so the form can show the moderation message in place. The author is the scope's user; in an organization's session the person behind it (`Actor.acting_user_uuid/1`) and an impersonator go to `Comments.create/4` as `:acting_user_uuid` / `:impersonated_by_uuid`, from the scope and never from the form: comments 0.10+ records the person on the row, an older version ignores the key, and both activity entries carry them. | `@moduledoc` on `Publishing.Comments` |

## Versioning & releases

SemVer. The version is single-sourced in `mix.exs` (`@version`); `version/0`
reads it at compile time and the behaviour test asserts against
`Mix.Project.config()[:version]`, so nothing else needs bumping.

Release procedure (the steps the maintainer runs):

1. Bump `@version` in `mix.exs`; add a `CHANGELOG.md` entry headed `## x.y.z - YYYY-MM-DD`.
2. `mix precommit` clean.
3. Commit (`"Bump version to x.y.z"`) and push; verify the push landed.
4. `mix hex.publish`.
5. Tag, matching the form of the newest existing tag (`git tag --sort=-creatordate | head -1` shows it), and push the tag.
6. GitHub release via `gh release create` if the repo does those (`gh release list` shows whether it does).

Tags are immutable pointers: never tag before the commit is pushed and the
publish has succeeded.

This repo does do GitHub releases. Name the release after the tag, title it
`<version> - <date>` using the CHANGELOG's release date, and take the body from
that version's CHANGELOG section:

```bash
# Extract this version's section (stop at the previous heading), then release from it.
awk '/^## x\.y\.z /{f=1;next} /^## /{f=0} f' CHANGELOG.md > /tmp/notes.md
gh release create vx.y.z --title "x.y.z - <changelog date>" --notes-file /tmp/notes.md
```

Pass `--latest=false` when backfilling an older version, or `gh` marks the
newest-created release as Latest and demotes the current one.

## Pull requests & commits

- Commit messages start with an action verb (`Add`, `Update`, `Fix`, `Remove`, `Merge`).
- Version bumps and CHANGELOG entries land with the release commit on upstream, not in feature PRs.
- **Review files** (same rule as `phoenix_kit` core). Where a review goes depends on what was reviewed:

  | What was reviewed | Where the review goes |
  |---|---|
  | One pull request | `dev_docs/pull_requests/{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
  | A release (everything since the last release, before the next) | `dev_docs/release_reviews/{version}/{AGENT}_REVIEW.md` |
  | Anything else (direct commits, a batch of merges, a topic, a week) | `dev_docs/reviews/{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |

- ⚠️ **`dev_docs/pull_requests/` holds pull requests only.** Every folder in it starts with a real PR number. A review of anything that is not one PR goes to `release_reviews/` or `reviews/`. A review of several PRs at once writes one file per PR there and its summary in `reviews/`.
- **Only `pull_requests/` has a `{year}/` level.** `release_reviews/` is by version (`1.2.0`, no `v`), `reviews/` by the day of the review and a topic (`2026-11-05-direct-commits`).
- **A release review is filed under the version it is for**, not under a date. The folder is made when the first review is written, and is used by every agent reviewing that release.
- **Each agent writes its own file** (`CLAUDE_REVIEW.md`, `CODEX_REVIEW.md`, `GEMINI_REVIEW.md`, …) and never edits another agent's. A second review of the same thing by the same agent is a new section in its own file, or a file with the date in its name (`CODEX_REVIEW_2026-11-21.md`). `FOLLOW_UP.md` beside the reviews records how each finding was resolved.
- **A review is written to its file, not only said in the chat.** A review that fixed things names the commits.
- **Severities:** `BUG - CRITICAL/HIGH/MEDIUM`, `IMPROVEMENT - HIGH/MEDIUM`, `NITPICK`.

`dev_docs/pull_requests/README.md` and `TEMPLATE.md` exist in this repo.

## TODOs

- **Add a partial UNIQUE index for custom `url_slug`s** on
  `phoenix_kit_publishing_contents (version_uuid/group, language, url_slug)` for
  non-trashed rows, so a duplicate becomes impossible at the source instead of
  something the read path's auto-renamer cleans up. This is a shape change, so it
  is V5 of `PhoenixKitPublishing.Migrations` (V4 is the access-rules table); core needs nothing for a new
  index (see Database & migrations).
- **Unify the two base→dialect resolvers.** `new_translation_request?/2` (against
  `post.available_languages`) and `Posts.resolve_language_to_dialect/1` (against
  `enabled_language_codes/0`) answer the same question with different tie-breaks;
  a `Languages.resolve_in/3` with a `:tie_break` opt would close it. Trigger: the
  next refactor touching either layer.
- **Drop the checks for core features the floor now carries**, with the
  fallback markup and tests each one keeps alive. In core since 3.11:
  `language_switcher`'s `:item_extra` slot (`PostEditors.language_slot?/0`;
  its fallback draws the faces of whoever edits another language as a chip
  after the switcher, `#language-people-<code>`, and beside the title in the
  post list), the row menu's submenu and choice (`Listing.status_menus?/0`),
  `Config.project_title/0` (`SiteSettings`), `merge_user_custom_fields/3`
  (the editor's settings drawer) and the CTA's `styles/0`. In core since
  3.12: `confirm_button/1` (`Index.two_step_button?/0`), `datetime_input/1`
  (`SiteDatetimeInput.core?/0`) and `Languages.display_name/2`
  (`LanguageHelpers.core_display_name?/0`); each of these three also has a
  config switch, and whether a host keeps that switch is decided with the
  removal.
- **Centralize the `"published"` status string** (~75 sites across
  `db_storage.ex`, `stale_fixer.ex`, `versions.ex`, controllers and LVs) into
  `Constants.status_published/0`. Use `ast-grep`; missing one of 75 by hand is
  the real risk. Low urgency while the value cannot change without a migration.
- **Preview-tab loading indicator** (`web/preview.ex`): a `phx-update="ignore"`
  skeleton before `render_markdown_content/1` returns would smooth the hang on
  large PHK XML. Trigger: a benchmark showing it matters.
- **A metadata-only edit made inside the autosave window leaves without a
  prompt.** Leaf's `protect_navigation` compares its own buffer only; the
  old hook's beforeunload guard covered the form too. Core's
  `data-pk-unsent-guard` (on `#editor-grid`) covers edits made while
  offline only. Closing it means a guard fed by `has_pending_changes`,
  which is this module's first JS (`js_sources/0`), or a core hook.
- **Core still carries a "publishing pushes changes-status" back-compat
  listener** inside its MarkdownEditor hook (`phoenix_kit.js`); nothing
  produces that event any more. A core follow-up.
- **Drop the deprecated `get_group/1` delegate** (`Groups` and the facade)
  once `phoenix_kit_legal` calls `fetch_group/1`; its tests go with it.
- **Translation button immediate-disable** in the editor. `phx-disable-with`
  covers most cases; on a slow network the button can still be clicked twice
  before the server's `ai_translation_status` assign returns. The second click
  queues nothing — `phoenix_kit_ai`'s enqueue is atomic — so what is left is
  the button's look. Closing it means this module's first JS, so it arrives
  via `js_sources/0`, never an inline script.
