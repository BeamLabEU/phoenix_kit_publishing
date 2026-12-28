# PhoenixKit Publishing

A standalone PhoenixKit plugin module that provides a database-backed content management system with multi-language support, collaborative editing, and dual URL modes.

## Installation

Add to your parent app's `mix.exs`:

```elixir
{:phoenix_kit_publishing, "~> 0.23"}
```

Or for local development:

```elixir
{:phoenix_kit_publishing, path: "../phoenix_kit_publishing"}
```

Then run `mix deps.get` and `mix phoenix_kit.install`. The module is auto-discovered by PhoenixKit at startup — no additional config needed. The installer also adds the necessary Tailwind CSS `@source` directive so all styles render correctly.

Publishing needs `phoenix_kit` 3.14.1 or later (`>= 3.14.1 and < 4.0.0`),
Leaf `~> 0.15` (0.15.0 through later 0.x releases; from 0.16 Leaf's own
toolbar, menus and dialogs are translated) and `mdex` 0.15.2 or later
(`>= 0.15.2 and < 1.0.0`). PhoenixKit loads the
installed Leaf bundle on demand. Remove any hard-coded
`/assets/vendor/leaf.js` script tag from the host layout so a stale bundle
cannot interfere with collaborative editing, component previews or saving
pending edits before a language or version switch.

When upgrading an existing host, run `mix phoenix_kit.update`. Check that
`:phoenix_kit_js_sources` runs before `:phoenix_live_view` in the host's
`mix.exs` and that the root layout loads `phoenix_kit.js` and
`phoenix_kit_modules.js` before `app.js`. The admin interface and modules
such as PhoenixKit AI rely on those hooks.

Public comments are optional. Install and enable `phoenix_kit_comments` in the
host and turn on comments for the group. Readers must sign in to post. When
upgrading to Comments 0.10, apply its V2 migration through `mix phoenix_kit.update`.
The new columns record who wrote a comment for an organization. Until the
migration runs, existing threads can appear empty.

### Database Setup

The 7 publishing tables — `phoenix_kit_publishing_groups`, `_posts`,
`_versions`, `_contents` (core `V135` baseline) and `_categories`,
`_post_categories`, `_post_views` (core `V159`) — are created by PhoenixKit's
core versioned migrations. Run `mix phoenix_kit.install` in the host app and
they're set up automatically. This module also owns their *future* shape
through its own versioned chain, `PhoenixKitPublishing.Migrations`
(`migration_module/0`), which `mix phoenix_kit.update` discovers and drives
alongside core's own chain — no separate command to run. V1 adopts the shape
core already creates, stamping a version marker. V2 adds two expression
indexes for media-folder pointers. V3 adds the categories' `data` column, and
V4 creates the eighth table, `phoenix_kit_publishing_access_rules`.
Run `mix phoenix_kit.update` in existing hosts to apply the current chain.

### Enable the Module

Via admin UI: navigate to Admin > Modules > Publishing > toggle on.

Or via code:

```elixir
PhoenixKit.Modules.Publishing.enable_system()
```

## Features

- **Dual URL Modes** — Timestamp-based (blog/news) or slug-based (docs/FAQ). A timestamp group can switch to readable URLs once
- **Multi-Language Support** — Separate content per language with language switcher and smart fallbacks
- **Versioning** — Independent version history per post with publish/archive controls
- **Simultaneous editing** — several people edit one post at once: the body live through Leaf's collaboration rooms (carets in each writer's colour), the other fields saved field by field, and faces beside each language, version and post row showing who is editing what
- **AI Translation** — Background translation through `phoenix_kit_ai` (one Oban job per target language)
- **Two-Layer Caching** — Listing cache (`:persistent_term`, ~0.1us reads) + render cache (ETS, 24h TTL)
- **Rich Content** — Markdown + inline PHK components (Image, Hero, CTA, Video, Audio, Embed, Headline, Subheadline, EntityForm, Showcase, Gallery, Grid, Note)
- **Admin Interface** — Full CRUD with inline status controls, skeleton loading, trash management
- **Public Routes** — SEO-friendly URLs with smart language/date fallbacks, pagination, breadcrumbs
- **Featured Images** — Media library integration through core's media picker
- **Per-post access control** — only signed-in readers, chosen roles or users, a password, or secret links may open a post (see "Access control")

## URL Modes

### Timestamp Mode (default)

Posts addressed by publication date and time. Ideal for news, announcements, changelogs.

```
/{language}/{group-slug}/{YYYY-MM-DD}/{HH:MM}
```

### Slug Mode

Posts addressed by semantic slug. Ideal for documentation, guides, evergreen content.

```
/{language}/{group-slug}/{post-slug}
```

Single-language mode omits the language segment automatically.

## Architecture

### Database Schema (8 tables)

```
Group (1) ──→ (many) Post (1) ──→ (many) Version (1) ──→ (many) Content
Group (1) ──→ (many) Category (self-referencing tree)
Post  (many) ──→ (many) Category   via PostCategory
Post  (1) ──→ (many) PostView (one row per day)
```

#### `phoenix_kit_publishing_groups` — Content containers

| Column | Type | Purpose |
|--------|------|---------|
| uuid | UUIDv7 | PK |
| name | string | Display name |
| slug | string | URL identifier (unique) |
| mode | string | `"timestamp"` or `"slug"` — timestamp groups can convert to slug mode |
| status | string | `"active"` or `"trashed"` |
| position | integer | Display ordering |
| data | JSONB | type, item_singular/plural, icon, comments/likes/views_enabled, `media_folder_uuid` (see [Media folders](#media-folders)) |
| title_i18n | JSONB | Translatable group title (keyed by language code) |
| description_i18n | JSONB | Translatable group description (keyed by language code) |

#### `phoenix_kit_publishing_posts` — Routing shell

Posts hold URL identity and point to their live version. No content or metadata — that lives on versions.

| Column | Type | Purpose |
|--------|------|---------|
| uuid | UUIDv7 | PK |
| group_uuid | UUIDv7 | FK → groups |
| slug | string | URL path segment (slug mode, unique per group) |
| mode | string | `"timestamp"` or `"slug"` |
| post_date | date | URL date segment (timestamp mode) |
| post_time | time | URL time segment (timestamp mode, unique per group+date) |
| active_version_uuid | UUIDv7 | FK → versions — the live version (null = unpublished) |
| trashed_at | utc_datetime | Soft delete timestamp (null = active) |
| created_by_uuid | UUIDv7 | FK → users (audit) |
| updated_by_uuid | UUIDv7 | FK → users (audit) |

Publishing = setting `active_version_uuid`. Trashing = setting `trashed_at`.

#### `phoenix_kit_publishing_versions` — Source of truth

Each post has one or more versions. The version holds all metadata that applies across languages.

| Column | Type | Purpose |
|--------|------|---------|
| uuid | UUIDv7 | PK |
| post_uuid | UUIDv7 | FK → posts |
| version_number | integer | Sequential (v1, v2, ...), unique per post |
| status | string | `"draft"` / `"published"` / `"archived"` |
| published_at | utc_datetime | The version's publication date: set on its first publish to the post's first publication date (now, for a post never published before), so a new revision does not re-date the post; a date set in the editor is kept |
| created_by_uuid | UUIDv7 | FK → users (audit) |
| data | JSONB | featured_image_uuid, tags, seo, description, allow_version_access, notes, created_from, `media_folder_uuid` (the post's folder, on every version — see [Media folders](#media-folders)) |

#### `phoenix_kit_publishing_contents` — Per-language title + body

One row per language per version. All languages share the version's status and metadata.

| Column | Type | Purpose |
|--------|------|---------|
| uuid | UUIDv7 | PK |
| version_uuid | UUIDv7 | FK → versions |
| language | string | Language code (unique per version) |
| title | string | Post title in this language |
| content | text | Markdown/PHK body in this language |
| url_slug | string | Per-language URL slug (for localized URLs) |
| status | string | Reserved for future per-language overrides (unused by UI) |
| data | JSONB | The language's OpenGraph override (`og`), its previous URL slugs and `featured_image_override_uuid` (its own featured image in place of the version's shared one) |

#### `phoenix_kit_publishing_categories` — Hierarchical per-group taxonomy

WordPress-parity categories. `slug` is unique per group (not globally).

| Column | Type | Purpose |
|--------|------|---------|
| uuid | UUIDv7 | PK |
| group_uuid | UUIDv7 | FK → groups (`ON DELETE CASCADE`) |
| parent_uuid | UUIDv7 | FK → categories, self-referencing (`ON DELETE SET NULL` — deleting a parent lifts children to the root) |
| name | string | Display name |
| slug | string | URL segment, unique per group |
| name_i18n | JSONB | Per-language display-name overrides |
| description | string | Optional description |
| position | integer | Display ordering |

#### `phoenix_kit_publishing_post_categories` — Post ↔ category assignment

Many-to-many, post-level (not per-version) — WordPress semantics. Composite
primary key `(post_uuid, category_uuid)`; both FKs cascade.

#### `phoenix_kit_publishing_post_views` — Per-day view counters

One `(post_uuid, view_date)` row incremented in place; no per-request rows,
no reader PII. Composite primary key `(post_uuid, view_date)`; `post_uuid`
FK cascades. Queried schemaless (no Ecto schema module) via `Publishing.Views`.

#### `phoenix_kit_publishing_access_rules` — Who may open a post (module chain V4)

One row per rule: `post_uuid` (a post's rule) or `group_uuid` (a group's
default for new posts), `kind` (`signed_in`, `role`, `user`, `password`,
`token`, or the non-gating `settings`), `config` (role uuids, user uuids, a
Bcrypt hash and revision, a SHA-256 key digest, the match mode), `note`,
`expires_at`, `revoked_at` (links), `created_by_uuid`. Both FKs cascade. The
only table this chain creates that core never had.

All tables use UUIDv7 primary keys. Language fallback chain: requested language → site default → first available.

### Module Structure

```
lib/phoenix_kit_publishing/
  publishing.ex              # Main facade (PhoenixKit.Module behaviour)
  groups.ex                  # Group CRUD
  posts.ex                   # Post operations
  versions.ex                # Version management
  translation_manager.ex     # Language/translation ops
  db_storage.ex              # Database CRUD layer
  listing_cache.ex           # In-memory listing cache
  renderer.ex                # Markdown + component rendering
  page_builder.ex            # PHK XML component system
  stale_fixer.ex             # Data consistency repair
  media_folders.ex           # Group media folders + ready-made host hooks
  media_adoption.ex          # One-time filing of existing post media
  media_reorganizer.ex       # Plan source for core's media reorganizer
  presence.ex                # Collaborative editing presence
  pubsub.ex                  # Real-time broadcasting
  routes.ex                  # Admin route definitions
  schemas/                   # Ecto schemas (6 files)
  api/                       # Machine API tools (20)
  web/                       # LiveViews, controller, templates
```

### Core Modules

| Module | Role |
|--------|------|
| `PhoenixKit.Modules.Publishing` | Main context/facade — delegates to all submodules |
| `Publishing.DBStorage` | Direct Ecto queries for all CRUD operations |
| `Publishing.ListingCache` | `:persistent_term` cache with sub-microsecond reads |
| `Publishing.Renderer` | MDEx markdown + PHK component rendering with ETS cache |
| `Publishing.PageBuilder` | XML parser (Saxy) for `<Image>`, `<Hero>`, etc. components |
| `Publishing.StaleFixer` | Reconciles DB/cache state, auto-cleans empty posts |
| `Publishing.Presence` | Phoenix.Presence tracks who is editing each post |
| `Publishing.MediaFolders` | One media folder per group; files picked in the editor go there |
| `Publishing.MediaAdoption` | Files the media posts already use into their group's folder |
| `Publishing.MediaReorganizer` | Group folders for `mix phoenix_kit.media.reorganize` |

## IEx / CLI Usage

```elixir
alias PhoenixKit.Modules.Publishing

# Groups
{:ok, _} = Publishing.add_group("Documentation", mode: "slug")
{:ok, _} = Publishing.add_group("Company News", mode: "timestamp")
Publishing.list_groups()

# Posts
{:ok, post} = Publishing.create_post("docs", %{title: "Getting Started"})
{:ok, post} = Publishing.read_post("docs", "getting-started")
{:ok, _} = Publishing.update_post("docs", post, %{"content" => "# Updated"})

# Translations
{:ok, _} = Publishing.add_language_to_post("docs", post_uuid, "es")
:ok = Publishing.delete_language("docs", post_uuid, "fr")

# Versions
{:ok, v2} = Publishing.create_version_from("docs", post_uuid, 1)
:ok = Publishing.publish_version("docs", post_uuid, 2)

# Cache
Publishing.regenerate_cache("docs")
Publishing.invalidate_cache("docs")
```

## Listing posts from a host

A host that draws its own listing (a news page with its own filters, a "latest
posts" block) reads the published posts as data instead of rendering
Publishing's page:

```elixir
{:ok, %{entries: entries, total: total, total_pages: pages}} =
  PhoenixKit.Modules.Publishing.list_published("news",
    language: "en",
    categories: ["billing", "crm"],   # any of them, subcategories included
    custom: %{"product" => ["crm", "erp"]},  # custom fields: every key, any listed value
    page: 3,
    per_page: 20
  )

{:ok, counts} = PhoenixKit.Modules.Publishing.category_counts("news", language: "en")
# %{"billing" => 44, "crm" => 12, ...}
```

Each entry has `uuid`, `title`, `description`, `excerpt`, `url`, `published_at`,
`featured_image_uuid` (`featured_image_url` with `images: true`), `categories`
(`slug`, `name`, `color`, `color_css`, `icon`, `url`) and `custom` (the post's
custom fields, edited in the post editor's settings drawer). Category slugs that match no
category give no posts (`total: 0`, `total_pages: 0`) rather than every post.
Building many post URLs
yourself, pass `Web.HTML.url_context(language)` in place of the language to
`build_post_url/4`, with `build_date_counts/1` for a timestamp group: the
settings are then read once, and no URL costs a query.

## Access control

A post can be closed to everyone but some readers — the typical case is a
weekly report for one client. Open the post in the editor and use the
**Access** section of its settings drawer (it saves on its own; rules belong
to the post, not to a version):

| Rule | Who gets in |
|------|-------------|
| Signed-in readers | anyone with an account |
| Roles | readers holding one of the chosen core roles |
| Users | the chosen accounts (typed as e-mail addresses) |
| Password | anyone who types it (set again to rotate: every earlier reader is locked out) |
| Secret link | whoever opens the link; one link per recipient, each with a note, an end date and a Revoke button. The link is shown once, when it is made, and can be made once the post has a public URL (it is published). A link keeps working after the post's slug changes |

Any one rule is enough by default; "Every kind of rule must pass" asks for
all of them (a role *and* the password). Every rule can end on a date. Editors
(the `publishing` permission) always get in; the panel's **Preview as
anonymous** link opens the public page as a stranger would see it. A post
with rules shows a lock in the admin listing, and "Protected posts only"
filters the list.

What a reader without access sees:

- **secret-link post** — exactly what a missing post shows (the group
  listing with "Showing closest match"), so nobody can tell it exists;
- **password** — a plain password form, without the post's title,
  description, image or meta tags;
- **role / user / signed-in** — the sign-in page, then back to the post;
  a signed-in reader without the right gets the missing-post answer, or a
  403 page with `publishing_access_forbidden_status` set to `"403"`.

A protected page is served with `Cache-Control: private, no-store`,
`X-Robots-Tag: noindex, nofollow`, `Referrer-Policy: no-referrer` and a
robots meta tag. Typed passwords and redeemed links live in one encrypted
cookie (`pk_pub_access`), for `publishing_access_grant_days` days; a secret
link's `?access_token=` is swapped for the cookie on the first request and the reader
is redirected to the clean URL. Password attempts are limited to 5 a minute
per address and post (30 per ten minutes per address).

A protected post is left out of everything public: the group listing and its
pages, search results and counts, RSS feeds, tag and category archives and
their counts, prev/next and related posts, the sitemap, `list_published/2`
and `category_counts/2`, and `[[post:…]]` links from other posts (they render
as plain text). A group can instead **list protected posts to the readers
who may open them** (group edit page, "Default access for new posts"); such a
listing is then sent with `Cache-Control: private, no-store`.

**Group defaults.** The same panel on a group's edit page holds the rules
every NEW post of the group starts with (no secret links — those are per
recipient). "Apply to existing posts…" shows how many posts it would change,
optionally keeping posts that have rules of their own, before it changes them;
it is offered (and accepted) only once the group has a default rule, since
applying none would make every post public. Group defaults need the
`publishing.manage` permission, as the rest of the group's page does.

**From code** (`PhoenixKit.Modules.Publishing.PostAccess`):

```elixir
alias PhoenixKit.Modules.Publishing.PostAccess

{:ok, _} = PostAccess.add_rule({:post, post_uuid}, %{"kind" => "role", "role_uuids" => [role_uuid]})
{:ok, _} = PostAccess.set_password({:post, post_uuid}, "s3cret", %{"expires_at" => "2026-06-30"})
{:ok, _rule, key} = PostAccess.create_link({:post, post_uuid}, %{"note" => "ACME Ltd"})
# the link: PublishingHTML.build_post_url(...) <> "?access_token=" <> key — the key is not stored

PostAccess.authorize_view(PostAccess.access_for_post(post_uuid), scope, %{})
#=> :ok | {:redeem, rule} | {:error, :not_found | :login | :password | :forbidden}
```

The parameter is named `access_token` so Phoenix's default
`:filter_parameters` (and core's) redact it from the application log. A
reverse proxy or CDN that logs full URLs still records it on the one
redeeming request; keep such logs private or strip the query there.

**Before the migration runs.** Access rules live in a table the module's
own migration chain creates (V4, `mix phoenix_kit.update`). Code deployed
ahead of it finds no table and treats every post as public on every surface,
as before the feature. Subsequent reads see rules created after migration.

**Files.** With a core that ships the file access guard
(`PhoenixKit.Modules.Storage.AccessGuard`), a file only protected posts use
(featured, OG and inline images, audio, `/file/…` links in the body) is served
only to readers who may open one of those posts, and to editors and media
managers. Other readers get core's missing-file response. Protected posts
render signed kit URLs. For confidential files, use private bucket storage
as well. Anyone with a direct public bucket URL can still fetch the object.
A live public publishing post that uses the same file keeps it public.
The guard cannot see usage in other modules, so use separate copies when
sharing a file with a public page outside Publishing.

## Public pages at the site root

With PhoenixKit mounted under a prefix (`/phoenix_kit`), the public pages
follow it by default. To serve them at the root while the admin stays under the
prefix:

```elixir
config :phoenix_kit_publishing, public_url_prefix: "/"
```

Old URLs under the kit prefix 301 to the new ones. Core's sitemap still lists
the kit-prefixed URLs until its Publishing source reads this setting.

## Public links in the admin when the host renders posts itself

The editor (the address under the title, View Public, the access panel's links), the group's
post list (the Public button, each row's address) and the group cards link to
a post's public page. By default that is Publishing's own page while
`publishing_public_enabled` is on; with it off they show no public link at
all, rather than one that 404s.

A host that turns Publishing's public pages off and shows posts at its own URLs
points those links there with a hook module:

```elixir
config :phoenix_kit_publishing, :public_url, MyApp.PublishingUrls
```

```elixir
defmodule MyApp.PublishingUrls do
  @behaviour PhoenixKit.Modules.Publishing.PublicUrl

  # post: the admin's post map; :url_slug is the slug its address uses in
  # `language` (the stored per-language slug, else the post slug).
  @impl true
  def post_url(%{url_slug: slug}, _language, "pages"), do: "/choirmasters/#{slug}/"
  def post_url(_post, _language, _group_slug), do: nil

  @impl true
  def group_url("pages", _language), do: "/choirmasters/"
  def group_url(_group_slug, _language), do: nil
end
```

Both callbacks answer a path (prefixed with the admin's own scheme and host),
an absolute URL, or `nil` for no public page (no link shown). The hook wins over
`publishing_public_enabled` and is read only by the admin: the public pages,
feeds and sitemap are unaffected. `Publishing.public_post_url/4` and
`Publishing.public_group_url/3` answer the same addresses from code. Secret
links and "preview as anonymous" append their query parameter to the post's
address, so answer `nil` for a protected post if your page does not honour them.

## Importing posts from code

`PhoenixKit.Modules.Publishing.import_post/3` creates a post with everything it
carries and publishes it, in one call: title and body, description, SEO title,
OpenGraph fields, categories (by slug or uuid), custom fields, and a
`published_at` in the past or the future. In a timestamp group that instant is
the post's URL minute on the site's clock; posts imported into the same minute
take the nearest earlier free minutes, so none of them ends up in the future
(where a timestamp post is not live yet). An unknown category or an unreadable
date refuses the import before anything is written; `publish: false` leaves a
draft.

## Admin Routes

| Route | LiveView | Purpose |
|-------|----------|---------|
| `/admin/publishing` | Index | Groups overview |
| `/admin/publishing/new-group` | New | Create group |
| `/admin/publishing/edit-group/:group` | Edit | Group settings |
| `/admin/publishing/categories/:group` | CategoriesLive | Category tree |
| `/admin/publishing/:group` | Listing | Posts list with status tabs |
| `/admin/publishing/:group/new` | Editor | Create post |
| `/admin/publishing/:group/:post_uuid` | PostShow | Post overview |
| `/admin/publishing/:group/:post_uuid/edit` | Editor | Edit post |
| `/admin/publishing/:group/:post_uuid/preview` | Preview | Preview |
| `/admin/settings/publishing` | Settings | Module settings and caches |

A group can't be named `new-group`, `edit-group` or `categories`: those are
the literal admin segments beside `/admin/publishing/:group`.

## Public Routes

Multi-language mode:
```
/{language}/{group-slug}                           # Group listing
/{language}/{group-slug}/{post-slug}               # Slug-mode post
/{language}/{group-slug}/{post-slug}/v/{version}   # Versioned post
/{language}/{group-slug}/{date}/{time}             # Timestamp-mode post
```

Single-language mode omits the `/{language}` segment.

When core's `default_language_no_prefix` setting is enabled (Languages module; it replaced the legacy `publishing_default_language_no_prefix`), the primary language's URL also drops its prefix (e.g. `/blog` instead of `/en/blog`), and requests to the prefixed form 301-redirect to the canonical prefixless URL.

### Fallback Behavior

- Missing language → tries default language, then other available languages
- Missing timestamp post → tries other times on same date, then group listing
- All fallbacks include a flash message explaining the redirect
- A group that does not exist is a 404, never a redirect: under `url_prefix: "/"`
  a fallback would claim every unclaimed path of the host

### How Dispatch Works (and how it interacts with host routes)

Public URLs are dynamic — the group slug is a database row, not a compile-time
literal — so these routes can't be declared normally. Publishing registers its
catch-all under an internal prefix and overrides the host router's `call/2`
(`RouterDispatch`): on each `GET`, `HEAD` or `POST`, if the first non-locale path
segment matches a known group slug, the path is rewritten to the internal prefix
and Phoenix matches it there. Otherwise the request passes through untouched.

Three consequences worth knowing:

- **A host route whose first segment equals a group slug will never match.** The
  rewrite happens in `call/2`, before route matching — declaration order in
  `router.ex` doesn't help. `POST` is rewritten too (the public comment form), so
  a host `POST /blog/...` is shadowed as well; `PUT`, `PATCH` and `DELETE` still
  reach the host.
- **With the module off, or its public pages off, nothing is rewritten**, so a
  host route on a group's path works again. A trashed group still claims its
  path (and answers 404) until it is deleted or renamed.
- **A group cannot take the slug of one of core's own top-level routes**
  (`users`, `dashboard`, `profile`, …): it would take those pages over, the
  log-in page included.
- **`mix phx.routes` shows these routes under `__phoenix_kit_publishing_dispatch`**,
  not at their public paths.

### Reserved Route Prefixes

Another PhoenixKit module can claim a top-level segment by implementing
`PhoenixKit.Module.reserved_route_prefixes/0`:

```elixir
@impl PhoenixKit.Module
def reserved_route_prefixes, do: ["shop"]
```

`RouterDispatch.known_group/1` consults
`PhoenixKit.ModuleRegistry.all_reserved_route_prefixes/0` and refuses to claim a
reserved segment **even when a group with that exact slug exists in publishing's
own data**.

Reserve a prefix only if your module actually renders that route — a reservation
removes the path from publishing's dispatch, and if nothing takes over, the result
is a 404. `phoenix_kit_legal` reserved `"legal"` in its 0.1.6 without shipping a
renderer and 404'd public legal pages on every host app; it was reverted in 0.1.7,
and legal pages are once again served here as an ordinary group. If your module
stores its content as publishing posts, letting publishing render them is usually
the right call — you inherit languages, translations, canonical/`og:*`/hreflang,
and the editor for free.

## Caching

### Listing Cache

Uses `:persistent_term` for near-zero-cost reads. Invalidated on post create/update, status change, translation add, or version create.

```elixir
Publishing.regenerate_cache("my-blog")
Publishing.find_cached_post("my-blog", "post-slug")
```

### Render Cache

ETS-based with a 24-hour TTL and content-hash keys. A page holding a form that
carries the visitor's CSRF token (`<EntityForm>`) is never cached. Toggled
globally or per-group:

```elixir
# Global toggle
PhoenixKit.Settings.update_setting("publishing_render_cache_enabled", "true")

# Per-group toggle
PhoenixKit.Settings.update_setting("publishing_render_cache_enabled_docs", "false")

# Manual clear
PhoenixKit.Modules.Publishing.Renderer.clear_group_cache("docs")
PhoenixKit.Modules.Publishing.Renderer.clear_all_cache()
```

## Content Format

Posts use Markdown with optional PHK components:

```markdown
# My Post Title

Regular **Markdown** content with all GitHub-flavored features.

<Image file_id="019a6f96-..." alt="Description" />

<!-- width/height reserve the image's box while it loads; left out, a Storage
     file's stored dimensions are used -->
<Image src="/images/chart.png" width="1200" height="800" alt="Description" />

<!-- A light/dark pair: the reader sees the one matching the site theme -->
<Image file_uuid="019a6f96-..." dark_file_uuid="019a6f97-..." alt="Description" />

<Hero variant="centered">
  <Headline>Welcome</Headline>
  <CTA primary="true" action="/signup">Get Started</CTA>
</Hero>

<EntityForm entity="contact" />
```

`<Grid>` puts pictures side by side, one `<Image>` (or Markdown image) per line:

```markdown
<Grid columns="3" columns_sm="1" gap="1rem" ratio="4/3" fit="cover">
<Image file_uuid="019a6f96-..." alt="First" caption="Optional caption" />
<Image file_uuid="019a6f97-..." alt="Second" />
</Grid>
```

`columns` is 1–6 (3 by default), `columns_sm` the columns on a phone, `gap` at
most `4rem` / `64px`, `ratio` a `W/H` shape (left out: each picture's own) and
`fit` `cover` or `contain`.

In the editor a picture can be pasted, dropped or picked: it is stored in the
media library (PNG, JPEG, GIF, WebP or AVIF; 5 MB for a paste, 20 MB for a file
dropped under the text) and inserted as an `<Image>`, several at once as a
`<Grid>`.

Supported components: `Image`, `Hero`, `CTA`, `Headline`, `Subheadline`, `Video`, `Audio`, `Embed`, `EntityForm`, `Showcase`, `Gallery`, `Grid`, `Note`. The full format is in `phk-publishing-format.md`.

## Settings

| Key | Default | Description |
|-----|---------|-------------|
| `publishing_enabled` | `false` | Enable/disable module |
| `publishing_public_enabled` | `true` | Show public routes. Off: the admin shows no public links unless a `:public_url` hook gives them (see above) |
| `publishing_posts_per_page` | `20` | Listing pagination (1–200) |
| `publishing_pagination_style` | `"numbered"` | The listing pager: `numbered` (windowed page numbers), `compact` ("Page 7 of 62" with a go-to-page box) or `simple` (Previous / Next) |
| `publishing_reading_wpm` | `200` | Words per minute for the reading time (50–1000) |
| `publishing_slug_style` | `transliterate` | `transliterate`, `unicode` or `ascii` |
| `publishing_show_language_switcher` | `true` | In-page language switcher on public pages |
| `publishing_show_admin_edit_button` | `false` | In-page Edit button for admins on public pages; off by default because the Edit link is handed to the host layout (render `assigns[:admin_edit_url]`, e.g. in the account menu); turn it on if your header does not show the Edit entry |
| `publishing_render_og_tags` | `true` | In-page OpenGraph/Twitter meta tags; turn off once your root layout renders them in `<head>` (see below) |
| `publishing_render_jsonld` | `true` | schema.org `Article` JSON-LD on post pages; the author is the post's `author` custom field, else the site |
| `publishing_sitemap_refresh` | `true` | Regenerate core's sitemap shortly after a public URL appears, disappears or moves (needs the Sitemap module with automatic regeneration on) |
| `publishing_live_editing` | `true` | Simultaneous editing: several people type into one post at once. Off: a save over text somebody else saved meanwhile is refused; your text is kept as a copy you can put back, and theirs is loaded. `config :phoenix_kit_publishing, :live_editing, enabled:` overrides it |
| `publishing_feeds_enabled` | `true` | RSS 2.0 per group at `/<group>/feed.xml` |
| `publishing_unique_views` | `true` | One view per visitor per post per day |
| `publishing_memory_cache_enabled` | `true` | Listing cache toggle |
| `publishing_render_cache_enabled` | `true` | Render cache global toggle |
| `publishing_render_cache_enabled_<slug>` | `true` | Per-group render cache |
| `publishing_access_grant_days` | `30` | How long a typed password or a redeemed secret link keeps a browser in (1–365 days) |
| `publishing_access_forbidden_status` | `"404"` | What a signed-in reader without the right role sees: `"404"` (the same answer as a missing post, the default) or `"403"` (a "you don't have access" page) |
| `publishing_media_folder_uuid` | — | The module's media folder, written by the ready-made media hook (see below) |

### OpenGraph tags belong in `<head>`

Out of the box the post and listing pages print their `og:*`, `twitter:*` and
`<meta name="description">` tags **in the page body**
(`publishing_render_og_tags`, on by default), so link previews work with any
root layout. Some scrapers only read `<head>`, so a host that owns its root
layout should render the tags there and turn the in-page copy off.

The controller puts the page's OpenGraph map on `conn.assigns.og` (`nil` on
pages without one). Render it in the `<head>` of your root layout with the
module's own component, which prints nothing when there is no map:

```heex
<%!-- lib/my_app_web/components/layouts/root.html.heex --%>
<head>
  <meta charset="utf-8" />
  <%!-- … --%>
  <PhoenixKit.Modules.Publishing.Web.HTML.og_meta_tags og={assigns[:og]} />
</head>
```

Then turn **In-Page OpenGraph Tags** off at `/admin/settings/publishing`
(or set `publishing_render_og_tags` to `false`), otherwise every tag appears
twice. Core's own root layout (`PhoenixKitWeb.Layouts.root`) already prints
`@og` in `<head>`, so a host on it only needs the setting turned off. Read the
assign in `root.html.heex`, not in a function-component layout such as
`Layouts.app/1`, which sees only the attrs it declares.

A description derived from the post body is cut to about 160 characters at a
sentence end; one the author wrote (the post's OG override or its
description) is used whole.

## Scheduling a publication

In a timestamp group, choose **Schedule** in the editor or pick a future
time in **Publish**. Times use the site's time zone.

- For a first publication, the chosen date and time become the post's address.
  Readers can open the post once that time arrives.
- If a version is already public, scheduling a newer draft keeps the current
  version and its address live until the replacement goes out. Unpublishing
  or trashing the post cancels pending replacements. Archiving a draft
  cancels its own release. Restoring it does not restart the job.

Enable Oban's `:default` queue for timely replacements. If the job hasn't
run, opening the public post or its editor catches up on due releases.
Listing pages alone do not trigger them.

The machine API's `publishing.schedule_post` always moves the post's date
and time. Calling it on a live post takes that post off the site until the
chosen time.

## Simultaneous editing

Several people can have one post open in the editor at once; nobody is locked
out. Each language of each version is a live document: the body is shared
through a [Leaf](https://hex.pm/packages/leaf) collaboration room (everyone's
caret and selection in their own colour), which writes the body back to the
database on a pause in the typing. The other fields (title, slug,
featured image, categories, …) are saved field by field, and every other
editor of the post picks them up at once — unless they have that field changed
or focused, in which case they keep their value and see who changed it. Faces
show who is editing which language and version, and who has which post open on
the group's post list.

Rooms are started on demand under `Publishing.children/0` and stop a while
after the last person leaves. With several nodes, a room is one process for the
cluster (named through `:global`). Options:

```elixir
config :phoenix_kit_publishing, :live_editing,
  enabled: true,           # false: no rooms; the body is saved with the fields
  rooms: :global,          # :local on a single-node host (a Registry name)
  idle_after: 30_000,      # ms an empty room lives on
  flush_after: 2_000,      # ms of quiet before the body is written
  flush_at_most_every: 15_000,
  keep_blurred_carets: true,  # someone who switches tabs keeps a dimmed caret…
  caret_idle_after: 120_000,  # …for this long (ms; nil: until they leave)
  interval: nil            # ms Leaf gathers keystrokes into one operation (nil: 40)
```

Someone whose editor loses the focus (another tab, the title field) keeps a
dimmed caret in the text for two minutes, and their face beside "also
editing" is dimmed.

HTML mode is not offered while a document is live (Leaf cannot apply a
collaborator's edit to the HTML source); visual, hybrid and markdown are. A
body replaced outside the editor (an AI translation, the machine API, an
import) is handed to the open room; a body changed by anything else is never
overwritten — the editor asks whether to load the saved text or keep its own.
Hosts must ship the JavaScript bundle matching the installed Leaf package.

## Media folders

Off by default: a host that configures nothing keeps today's behaviour and no
folder is created. Without any configuration an admin can still pick one existing
folder for a group on its edit page ("Media folder"): pictures picked, pasted or
dropped in that group's posts are then filed there. The hooks below replace that
choice.

To keep each group's media in its own folder —
`Publishing/News`, `Publishing/Legal` — add the ready-made hooks:

```elixir
config :phoenix_kit_publishing,
  attachments_parent_folder: {PhoenixKit.Modules.Publishing.MediaFolders, :module_folder},
  attachments_folder_name: {PhoenixKit.Modules.Publishing.MediaFolders, :folder_name}
```

For a folder per post inside its group's — `Publishing/News/spring-fair`, a
timestamp post's named by its date and time — add:

```elixir
config :phoenix_kit_publishing, :post_media_folders, true
```

Or point either hook key at your own function (core's `Storage.ResourceFolders`
convention): `parent_for(:group, actor_uuid, group)` answers
`{:ok, folder_uuid}` or `nil` for the media root; `name_for(subject, actor_uuid)`
— a group, or a post with post folders on — answers `{:ok, name}` or `nil` for
`publishing-group-<uuid>` / `publishing-post-<uuid>`. A group or post keeps its
folder when it is renamed later.

Then, once:

```bash
mix phoenix_kit_publishing.media.adopt           # dry run: what would be filed
mix phoenix_kit_publishing.media.adopt --apply   # file it
```

(In a release: `PhoenixKit.Modules.Publishing.MediaAdoption.run(actor_uuid, apply?: true)`.)

This files every file a group's posts use — featured, OG and audio slots,
`<Image>`/`<Audio>`/`<Showcase>` components, baked `/file/<uuid>/…` URLs — into
the group's folder, or each post's. A file with no folder is moved in; a file
that already lives in another folder stays there and is linked in (with post
folders, one in the group's own folder moves down into the post's). A file
several posts use lives in the first post's folder and is linked into the
others'. File URLs do not change.

From then on every file picked in the post editor lands in the post's (or
group's) folder by itself, and `mix phoenix_kit.media.reorganize` moves the group folders when
you change the hooks later — post folders travel with their group's (it also
reports a group or post whose files are outside its folder, the folder of a
trashed group or post, and a name hook that can't be called).
With the ready-made hooks, even its dry run may create the `Publishing` folder
if it is missing: the parent hook creates it on first use.

Folders are only ever looked up and created in the site's media library
(Media), never in a person's own library. If a configured hook cannot be
called, the adoption step refuses to plan; if one fails while applying, that
group is left unfiled rather than filed at the media root.

> #### Trashing a group's folder trashes the posts' pictures {: .warning}
>
> After adoption, a file that used to have no folder lives in its group's (or
> post's) folder. Moving `Publishing/<group>`, a post's folder, or `Publishing`
> itself to the trash in
> the media browser trashes every file whose home is inside it — including one
> that is also shown somewhere else by URL (a page, another module) — and those
> pictures stop showing until the folder is restored from the trash. A file
> that is only *linked* into the folder keeps its own home and is not affected.
> Rename or move these folders freely; trash them only together with their
> group or post.

## Machine API

The module declares 20 admin tools for core's machine API (`/api/admin/v1` over
REST, `/mcp/admin` over MCP): an AI agent, a script or an integration can read
and edit groups, posts, versions, translations and categories the way an admin
does in the editor. Core owns keys, scopes, rate limits, validation and the
confirmation flow; this module declares the tools and the data rules. It needs
`phoenix_kit` 3.14.1 or later, the floor the module as a whole requires. The tools appear only while
Publishing is enabled.

**Enable it.** Switch on `api_admin_enabled` and create a key in
`/admin/settings/api`. A key has scopes, and its owner must hold the role
permission `publishing`, checked on every request; `upsert_groups`,
`trash_groups` and `restore_groups` also need `publishing.manage`. The scopes:

| Scope | Tools |
|---|---|
| `publishing.posts:read` | `list_posts`, `get_post` |
| `publishing.posts:write` | `create_post`, `update_post`, `create_version`, `set_translation` |
| `publishing.posts:publish` | `publish_post`, `unpublish_post`, `schedule_post` |
| `publishing.posts:delete` | `trash_posts`, `restore_posts` |
| `publishing.categories:read` | `list_categories` |
| `publishing.categories:write` | `upsert_categories` |
| `publishing.categories:delete` | `delete_categories` |
| `publishing.groups:read` | `list_groups`, `get_group_settings_schema` |
| `publishing.groups:write` | `upsert_groups` |
| `publishing.groups:delete` | `trash_groups`, `restore_groups` |
| `publishing.translations:ai` | `translate_post` |

**The confirmation rule.** Anything that changes what a visitor sees needs a
confirmation: publishing, unpublishing, scheduling, trashing, restoring a post
that has a live version, editing a live or archived version or a draft awaiting
a scheduled release, a slug change on a live post, changing an existing
category or group, a body that holds HTML or a
component, text the renderer turns into a link of another scheme (`ftp://`, `xmpp:`), every AI translation (it costs money) and the permanent
`delete_categories`. The call answers `confirmation_required` with a preview
and a `confirm_token`; the agent repeats the same call with the token (and
should ask its user first), or, when the key requires approval, a person
approves it in `/admin/settings/api/approvals`. Everything else (reading,
drafting, creating a version, editing an unscheduled draft in plain Markdown,
creating a category or a group) runs at once. `dry_run: true` shows the preview of any
write without writing.

**The tools.**
`publishing.list_groups`, `publishing.get_group_settings_schema`,
`publishing.list_posts`, `publishing.get_post`, `publishing.list_categories`,
`publishing.create_post`, `publishing.update_post`, `publishing.create_version`,
`publishing.set_translation`, `publishing.translate_post`,
`publishing.publish_post`, `publishing.unpublish_post`,
`publishing.schedule_post`, `publishing.trash_posts`,
`publishing.restore_posts`, `publishing.upsert_categories`,
`publishing.delete_categories`, `publishing.upsert_groups`,
`publishing.trash_groups`, `publishing.restore_groups`.

```bash
curl -s -X POST https://example.com/api/admin/v1/publishing.list_groups \
  -H "Authorization: Bearer pk_0123abcd_..." \
  -H "Content-Type: application/json" -d '{}'
```

The API never hard-deletes a group, post, version or language; the one
permanent delete is `delete_categories`. See
[dev_docs/guides/machine-api.md](dev_docs/guides/machine-api.md) for references,
output shapes, previews, the confirmation round trip, error codes and limits.

**Public URLs.** A published post's `public_paths` hold one URL per language,
absolute unless the site has no origin configured (then a language without a
domain gets the bare root-relative path). On a multi-domain site (host app
config `:canonical_host_resolver`) a language served from its own domain gets
that domain and no base-language segment (`/de` goes); a sibling dialect keeps
its own segment (`/en-gb`), so it is `https://<domain>/en-gb/...`. Any other
language gets the site origin and the prefixed path.

## Removing this module

There is deliberately **no automated uninstall**.
`PhoenixKitPublishing.Migrations.down/1` never drops any of its 8 tables or a
row in them, for any target version — a host that merely removes this
dependency from `mix.exs` has not consented to deleting every content group,
post, version, per-language content row, category, category assignment, and
view counter, and a migration whose result depended on which packages happen
to be compiled in would be nondeterministic. Removing the data is therefore
a deliberate, manual operator step:

```sql
-- Only after removing :phoenix_kit_publishing from mix.exs, and only if you
-- actually want every group, post, version, content row, category,
-- assignment, and view counter gone for good.
--
-- One statement, on purpose: posts <-> versions is a genuine FK cycle
-- (posts.active_version_uuid points forward to the live version,
-- versions.post_uuid points back to the owning post), so dropping the tables
-- one at a time fails with "other objects depend on it". A single DROP TABLE
-- listing all of them resolves the cycle itself, without naming any constraint —
-- which matters on a host whose constraints were renamed.
DROP TABLE
  phoenix_kit_publishing_access_rules,
  phoenix_kit_publishing_post_views,
  phoenix_kit_publishing_post_categories,
  phoenix_kit_publishing_categories,
  phoenix_kit_publishing_contents,
  phoenix_kit_publishing_versions,
  phoenix_kit_publishing_posts,
  phoenix_kit_publishing_groups;
```

Dropping `phoenix_kit_publishing_groups` last also removes the
`pkpub_schema:<N>` version marker, which is a `COMMENT` on that table — no
separate step is needed.

If you want to keep the tables (e.g. you plan to reinstall the module
later) but stop this chain from tracking them, clear the version marker
instead:

```sql
COMMENT ON TABLE phoenix_kit_publishing_groups IS NULL;
```

## Testing

Unit tests run without a database. Integration and controller tests require PostgreSQL:

```bash
createdb phoenix_kit_publishing_test
mix test
```

Integration tests are automatically excluded when the database cannot be reached. A
database that is reachable but cannot be brought to the current schema (one left
behind by an older core, say) fails the run instead; rebuild it with `mix test.reset`.
Controller tests run through a minimal `Phoenix.Endpoint` + `Router` + `Layouts` shipped under `test/support/` — see `AGENTS.md` for details.

## Dependencies

| Package | Purpose |
|---------|---------|
| `phoenix_kit` | Module behaviour, Settings, Auth, Cache, shared components, machine API |
| `phoenix_kit_ai` | AI translation pipeline (adapters live here, the jobs and LLM call there) |
| `leaf` | The post editor |
| `phoenix_live_view` | Admin LiveView pages |
| `mdex` | Markdown rendering (comrak) and the HTML sanitiser (ammonia) |
| `saxy` | XML parsing for PHK components |
| `oban` | Background jobs for AI translation and scheduled releases |
| `gettext` | This module's own translations (de, en, es, et, fr, it, pl, ru, uk, zh) |

## License

MIT
