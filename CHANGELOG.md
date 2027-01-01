# Changelog

## 0.25.0 - 2027-01-01

No migration.

### Changed

- **Requires `phoenix_kit >= 3.15.0 and < 4.0.0`** (was `>= 3.14.1`). Update core together with this release (`mix deps.update phoenix_kit`); a host on an older core stays on the previous version.
- Dates with a full month name come from core's translations; the module's own month names are gone (#79).

### Fixed

- **A reserved group address is refused as reserved** (#77). "users" was called an invalid format, though its format is right.
- **A group that is not served at the site root says so** on its card and its settings page, and points to changing the address (#77). These are groups created before their address became reserved.
- **A featured image of its own is offered on the other languages only** (#77). On the primary language it left a shared image that no language shows. One set there earlier stays visible so it can be cleared.
- **`mix phoenix_kit.update` no longer takes an unreadable database for a missing installation.** The migration version is read through core's `ModuleChain`, which raises when it cannot read it. A failed read used to count as "not installed", which could produce a migration whose rollback drops the module's tables. (#79)

## 0.24.0 - 2026-12-28

PRs #75 and #76. **Requires phoenix_kit 3.14.1 or later** (`>= 3.14.1 and < 4.0.0`) and MDEx 0.15.2 or later (`>= 0.15.2 and < 1.0.0`). Leaf stays at `~> 0.15`. Update them together: `mix deps.update phoenix_kit leaf mdex`, then run `mix phoenix_kit.update`. This module adds no migration.

Upgrade notes:

- **A group whose slug is one of core's own top-level routes is no longer served publicly.** The slugs are `users`, `dashboard`, `profile`, `oauth`, `access`, `push`, `handoff`, `tiles`, `notifications`, `context`, `sitemap`, `sitemaps`, `people`, `mcp`, `maintenance`, `file`, `console`, `llms` and `confirm`, the reserved words (`admin`, `api`, `assets`, `phoenix_kit`, `auth`, `login`, `logout`, `register`, `settings`) and the site's own admin path. Such a group used to take core's page over, the log-in page included. It keeps its posts and admin pages; rename it to serve it again. Until then core's sitemap still lists its addresses.
- **Language switchers name each language in itself** ("Eesti", not "Estonian"). `name` in the `:phoenix_kit_publishing_translations` assign changes with it, so a host layout that prints it does too.
- **Comments:** a host with `phoenix_kit_comments` 0.10 or later needs that module's V2 migration (`mix phoenix_kit.update`). Until it runs, existing threads can appear empty.
- With Leaf 0.16 or later the editor's own toolbar, menus and dialogs are translated again; on Leaf 0.15 they are in English.

### Added

- **Image grids.** `<Grid>` lays pictures side by side, with columns, columns on a phone, gap, shape and fit. The toolbar has a button for it, and picking several images with the image button makes one.
- **Pictures go straight into the text.** A picture pasted or dropped onto the text, or any number up to 20 dropped on the area under it, is stored in the media library and inserted: one as an `<Image>`, several as a `<Grid>`. PNG, JPEG, GIF, WebP and AVIF are taken, checked by content; at most 5 MB for a paste and 20 MB for a file dropped under the text. A pasted picture used to be saved inside the text, where public pages remove it.
- **The Grid and Gallery forms list their pictures:** order, alt text, remove and add.
- **A featured image per language.** A translation can have its own image in place of the shared one, on the post page, the listing card and the link preview. The machine API reads and writes it as `featured_image_override_id`.
- **A default media folder per group,** picked on the group's edit page, for sites without the media-folder hooks.
- **Comments written in an organization's session record the person behind them** in the activity log and, with Comments 0.10 or later, on the comment itself. The activity log also names an admin who was signed in as somebody else.

### Changed

- The `phoenix_kit` floor moves from 3.12.0 to 3.14.1 and MDEx's from 0.13 to 0.15.2.
- **Publishing a new version no longer re-dates the post.** A version without a date takes the post's first publication date, so publishing v2 does not move an old post to the top of the listing and the feed. A date set in the editor is kept.
- With the module or its public pages off, a host route on a group's path works again.
- Listing cards show the excerpt stored on a post (the machine API writes it) for the site's primary language.
- A comment held for review says so beside the form and leaves the form open.
- Live editing of a draft no longer rebuilds the group's listing on every save of the text.
- A picture whose file name says nothing ("image.png", "IMG_1234") gets no alt text from it; the page uses the media library's text for the file.
- JSON is encoded with Elixir's built-in `JSON` instead of Jason.
- Render cache version v22: every post is rendered again once after the upgrade.

### Fixed

- **With MDEx 0.15.2, galleries, showcases and stretched blocks lost their layout** on public pages, because MDEx began removing the CSS they use.
- **Editing one link-preview field erased the other two.** Saving only the social title dropped the stored description and image.
- A primary title could be cleared on a version a colleague had just published.
- A preview, language switch or translation clicked just before the text was replaced could apply the old text to the new document. The click is now dropped, with a message.
- Automatic clean-up of empty posts trashed posts that held only an audio file, a language's own image or a link-preview image, and left their scheduled releases pending.
- Deleting orphaned media could take a file a post still shows, when its tag had spaces around `=`.
- A post read only through its `/v/N` address missed a scheduled release that was due.
- The publish dialog could overwrite a date a colleague had just changed.
- Installs with a database schema prefix: view counts, the machine API's category and post filters and the orphaned-media check failed or counted nothing.
- **Access panel:** an address without an account refuses the rule and is named; a group without default rules says its new posts are public; the panel says why there is no secret-link button yet.
- Turning the listing cache off, or writing while it is off, clears the old listing on every node.
- **Machine API:** an image id from another storage library is refused, a cleared featured image reads as `null`, and a previewed change says when a line was cut.
- A component with a bare `&` in it showed an error box. Two scrolling galleries that differ only in strands no longer share an animation.
- An author note shows a `<` in inline code, and an unknown `{{placeholder}}` in a block stays on the page.
- The project's Docs tab says when its group is in the trash, and a link to a missing group says "Group not found".

## 0.23.0 - 2026-12-12

PR #72. **Requires phoenix_kit 3.12.0 or later** (`>= 3.12.0 and < 4.0.0`) and Leaf 0.15.0 or later (`~> 0.15`, which core 3.12 requires as well). Update them together: `mix deps.update phoenix_kit leaf`, run `mix phoenix_kit.update` (core's V239; this module adds no migration), and update the Leaf JS bundle the host serves along with the package. A layout that still hard-codes `/assets/vendor/leaf.js` keeps a stale Leaf and must drop that tag: current core loads Leaf's JS from the installed version.

Upgrade notes:

- **Public dates follow the site's date and time format.** With core's default `Y-m-d` a public date reads "2026-12-11" where it read "December 11, 2026". A site that wants the old look sets the long format (`F j, Y`) in core's settings.
- **Scheduled releases run on Oban's `:default` queue.** A host without that queue still releases a due version on the next visit to the post or its editor.
- **Leaf's own controls are no longer translated by this module** (see Removed).
- The `publishing_editor_lock_minutes` setting is gone with the editing lock; a stored value is ignored.

### Added

- **Live editing.** Several people edit one post at the same time; nobody is locked out. The body is shared through a Leaf collaboration room per document (one language of one version), with each writer's caret in their colour. The other fields save field by field: a save writes only the fields that editor changed, and the other editors take each field they have not changed or focused, with a hint on the ones they keep. A body changed outside the room is never overwritten: the refused text is kept as a copy, the editor offers "Load saved text / Keep this text", and kept copies are listed with "Use this text" and "Discard". Writers that replace a body (AI translation, the machine API, imports) hand the new text to the open room. The setting is `publishing_live_editing` on the Settings page, on by default; `config :phoenix_kit_publishing, :live_editing, enabled:` wins over it. With it off, a save over a body somebody else saved meanwhile is refused, the writer's text is kept as a copy and the newer body is loaded. The HTML tab is available only outside a live document.
- **Who is editing.** Each editor's face sits beside the language they are editing, on the group's post list and on the editor's language line. A co-editor who leaves the text keeps a dimmed caret for two minutes and shows as away.
- **A status control and a publish dialog.** The version's status is a coloured pill above the title, with a menu of what that status allows. The dialog offers **Publish now** or **Schedule for…** on the site's clock, says where the post will be live and which enabled languages are not translated yet, and warns about a missing featured image. Unpublish and Archive ask first; Cancel saves nothing.
- **Scheduled releases.** A version scheduled while another one is public stays a draft until its time: the live version stays on the site, then the new one goes live and the old one is archived. The release is checked under the post's lock, so a rescheduled, published or trashed version is never released and an older version never replaces a newer live one. Only a draft newer than the live version can be scheduled. Unpublishing or trashing a post drops its pending releases, and restoring it does not bring them back; archiving or deleting a scheduled draft drops its own. The README's "Scheduling a publication" describes it for hosts.
- **A settings drawer.** Everything from the editor's old side column sits behind a ⚙ button, in sections (URL, Display, Version, Custom fields, Audio, Social, Access). On wide screens it docks beside the text; on phones it is a full-screen sheet. A dot on ⚙ and on a section marks something missing, such as a featured or link-preview image.
- **Component forms.** Every component button in the toolbar (Headline, Showcase, Gallery, Video, Audio, Note, Call to action, Embed) opens a form with labelled fields instead of inserting an empty tag. A double-click or Enter on a component, or the ✎ button, opens the same form and writes the result back as one undo step, keeping the attribute order and attributes the form does not know. Call to action offers core's styles and sizes.
- **`<Video>` plays more than YouTube:** Vimeo (unlisted links included), uploaded files and direct `.mp4`, `.webm`, `.ogv`, `.ogg`, `.mov` and `.m4v` links, with `start` on all of them. The Video form accepts exactly what the page can play.
- **Featured posts on the post list:** a star after the title, and Feature / Unfeature in the row's ⋮ menu.
- **A `:public_url` host hook** (`PhoenixKit.Modules.Publishing.PublicUrl`: `post_url/3`, `group_url/2`) for sites that render posts themselves. Every admin "View public" link goes through it. With public pages off and no hook the admin shows no public links, where they used to lead to a 404.
- **Spoilers:** `||text||` renders as a spoiler that opens on click, tap, Enter or Space, and its text is kept out of excerpts and meta descriptions.
- **Offline note.** While the connection is down the editor says "Offline – your changes will be sent when you reconnect" in place of "Saved", and closing the tab after typing offline asks first.
- From Leaf 0.15, the editor has Leaf's slash menu and table controls.

### Changed

- The `phoenix_kit` floor moves from 3.11.0 to 3.12.0 and Leaf's from 0.14 to 0.15. Core 3.12 ships the date-and-time field, the two-step confirm button, the shorter language names and the unsent-work guard the admin pages use.
- **The site's time zone and formats are followed everywhere:** publish dates, schedules, archives, RSS, the sitemap and link previews. A version's `published_at` is stored as an instant; a date typed without an offset is read on the site's clock. Date-and-time fields are core's, with a notice when the browser's time zone is not the site's.
- **The admin pages use core's patterns.** The group's post list is core's list with a toolbar filter, status badges and a ⋮ menu per row (also on right-click), and keeps its tab in the URL (`?view=trashed`). Group cards put the slug under the title, show "5 days ago" for the last publication and trash through core's two-step button. Group create and edit pages are one card per section.
- **The editor fills the window** and grows with the text, with the toolbar pinned and a larger title. Its main image button opens the media library.
- A language that is the only enabled variant of its language is named "English", not "English (United States)".
- The hand-typed media ID boxes are gone from the featured image and audio fields; the pickers are locked to the right kind of file and the audio field shows a player.
- **Fewer queries:** admin index 10 → 1 on first paint, editor 29 → 12, public post page 16 → 6, public listing 5 → 1, feed 6 → 1. `query_budget_test.exs` pins them.
- Empty lines made in the editor show as gaps on public pages, and AI translation keeps them. A single `~` no longer strikes text; only `~~text~~` does.
- Render cache version v20: every post is rendered again once after the upgrade.

### Removed

- **The editing lock:** the owner/spectator lock-out, its timer and the `publishing_editor_lock_minutes` setting.
- **This module's translations of Leaf's controls** (`priv/gettext/leaf.pot` and the `leaf.po` catalogues), and the `gettext_backend` the editor passed to Leaf. Leaf's toolbar, menus and dialogs show in English until Leaf ships its own translations, unless the host sets `config :leaf, :gettext_backend`.
- Leaf's own video entries in the editor (its toolbar video menu and the slash menu's "Video" and "Video from URL"). Leaf 0.15's "By URL" writes a raw `<video>` tag, which public pages remove; the editor's Video button opens the `<Video>` form instead.

### Fixed

- **A tab waking from sleep, or reconnecting after a short drop, could overwrite a colleague's saved text** with its old copy. The page's text is now adopted only when the room has not moved on.
- Live editing compared clocks from two nodes, so after a rolling deploy "Use this text" failed and API or AI writes were not handed to the open room.
- **Machine API:** a write to a version waiting for a scheduled release needs a confirmation, as a write to a live version does.
- A post taken down came back by itself when another of its versions had a pending release.
- A reconnect lost every settings field of the editor except one.
- The component form wrote headlines and calls to action that did not render when their text held `&` or `<`.
- A blank new-translation page no longer erases a translation somebody else added meanwhile, and a save no longer writes back an old description.
- View counting and the repeat-visitor check use the same day (the site's), so readers around midnight are counted once.
- A group card no longer says "Published 0s ago" for a post dated ahead.
- A table's heading cell follows its column's alignment on public pages.
- Long unbroken text (a 150-letter word, long titles, categories, custom fields and URLs) no longer widens any admin or public page. Public tables scroll inside their own box on phones.
- A `:public_url` hook that raises, exits or throws no longer crashes the page; it is logged and read as no link.

## 0.22.0 - 2026-12-06

PR #71. **Requires phoenix_kit 3.11.0 or later** (`>= 3.11.0 and < 4.0.0`) and Leaf 0.14.0 or later (`>= 0.14.0 and < 1.0.0`, which core 3.11 requires as well). Update them together: `mix deps.update phoenix_kit leaf`, and update the Leaf JS bundle the host serves along with the package. No migration.

### Added

- **The Publishing settings page appears in core's Settings overview** (`/admin/settings`, core 3.11) with a description, and its search finds the page's settings, such as "RSS Feeds", "Slug Style", "Unique Views" or "Render Cache", and opens the tab that holds them.

### Changed

- The `phoenix_kit` floor moves from 3.5.0 to 3.11.0. The module now calls core's `PhoenixKitWeb.CSP` directly and always implements `file_access_guard/2`, so protected posts' files are guarded on every supported core. Before this release the guard needed core 3.10.
- The Publishing settings page's subtitle says what the page covers: "Public pages, feeds, protected posts and caches".

### Fixed

- **The post editor works under a nonce Content-Security-Policy** (#71). Leaf's own inline `<style>` and `<script>` carry the page's style and script nonces, in the first render and after the socket connects. Before, a strict policy blocked them. With a style nonce Leaf moves its inline `style` attributes to `data-leaf-style`, which its JavaScript applies, so the Leaf bundle the host serves must be as new as the package.
- Length caps count code points, as Ecto 3.15's `validate_length/3` and the database columns do. Previously a value with combining marks or emoji sequences could pass the cap and still be refused on save. This covers generated slugs, translated group names and the notes of access rules.

## 0.21.0 - 2026-11-29

PRs #67 and #70. Requires phoenix_kit 3.5.0 or later (unchanged floor), and adds V4 of the module's migration chain: run `mix phoenix_kit.update`. Protected posts' files are guarded only with phoenix_kit 3.10 or later, which ships the file access guard.

### Added

- **Per-post access control** (#70). A post can be limited to signed-in readers, chosen roles, chosen users, a password, or secret links (one per recipient, each with a note, an end date and a Revoke button). By default any one rule is enough; "Every kind of rule must pass" asks for all of them. Every rule can end on a date. Editors always get in, and "Preview as anonymous" shows the public page as a stranger sees it. Rules are set in the editor's **Access** panel and saved on their own, outside the post's versions. They live in `phoenix_kit_publishing_access_rules` (module chain V4; a rollback leaves the table). From code: `PostAccess.add_rule/3`, `set_password/4`, `create_link/3`, `authorize_view/2`.
- What a reader without access sees: a secret-link post gives exactly the missing-post answer; a password post shows a plain password form with nothing of the post on it; a role, user or sign-in post sends the reader to the sign-in page. A signed-in reader without the right gets the missing-post answer, or a 403 page with `publishing_access_forbidden_status` set to `"403"`. Protected responses are sent `Cache-Control: private, no-store`, `X-Robots-Tag: noindex, nofollow` and `Referrer-Policy: no-referrer`. Typed passwords and redeemed links are kept in one encrypted cookie for `publishing_access_grant_days` (30 by default). Password attempts are rate-limited.
- A protected post is left out of every public surface: listings and their pages, search and counts, feeds, tag and category archives, prev/next and related posts, the sitemap, `list_published/2`, `category_counts/2` and `[[post:…]]` links. A group can instead list protected posts to the readers who may open them.
- **Group defaults.** A group's edit page holds the rules every new post of the group starts with. "Apply to existing posts…" pushes them onto existing posts, after showing how many it would change; it needs at least one default rule. Group defaults need `publishing.manage`.
- **Files of protected posts** are served only to readers who may open one of those posts, and to editors and media managers, through core's file access guard (`Publishing.file_access_guard/2`, phoenix_kit 3.10 or later). Protected posts render signed kit URLs. A public bucket's own URLs stay public, so use private bucket storage for confidential files.
- The admin listing marks protected posts with a lock and can show only protected posts.

### Changed

- **Public pages work under a nonce Content-Security-Policy** (#67; core's `guides/content-security-policy.md`). The inline scripts of the public templates (reading progress, heading rail, timeline rail, the helix scroll fallback, the comment form's fetch) and their styles (plus the scrollbar and note-panel styles) carry the host's nonce, read through `PhoenixKit.Modules.Publishing.Web.CSP`, which feature-detects core's `PhoenixKitWeb.CSP`: on a core without it the pages render as before. The stylesheets inside a rendered post body (galleries, showcase, notes, dark images) carry no nonce on purpose: the body is cached and the same for every reader. They are styles only, so a strict `script-src` is not affected; under a strict `style-src` they, and inline `style="…"` attributes, still need `'unsafe-inline'`.

### Fixed

- In a group converted to readable URLs, an old date URL no longer 301s to a protected post for a reader who could never open it.
- A draft or scheduled post with an access rule answers as a missing post instead of showing a password form or a sign-in redirect.
- A secret link shared before a slug rename still opens the post at its new URL.
- `file_access_guard/2` compiles without a warning on phoenix_kit 3.5 and 3.10 alike.

## 0.20.0 - 2026-11-24

PR #66. Requires phoenix_kit 3.5.0 or later (unchanged floor; the `AdminEditHelper.assign_admin_edit/3` keyword form exists since 3.5.0).

### Added

- **The admin Edit target of public pages is handed to the host layout** through `LayoutWrapper.app_layout`'s `admin_edit_url` / `admin_edit_label` attrs — on the group listing, category archive, post, versioned-post and date-only post pages — so a host account menu (e.g. core's `UserDashboardNav.user_dropdown/1`) can show it.

### Changed

- The Edit target now also requires the `publishing` module permission, not just admin-area access: an admin scoped to another module gets no Edit target anywhere.
- **The in-page Edit button is opt-in** via `publishing_show_admin_edit_button` (default off; toggle on Settings → Publishing). With it on, the markup is unchanged. Upgrade note: a host whose header does not render `admin_edit_url` shows no Edit link on public pages until the toggle is switched on.

## 0.19.0 - 2026-11-15

PRs #64 and #65, and the fix for issue #54. **Requires phoenix_kit 3.5.0 or later** (`>= 3.5.0 and < 4.0.0`, the ecosystem-wide floor), and adds V3 of the module's migration chain: run `mix phoenix_kit.update`.

### Added

- **Categories carry a colour, an icon and an SEO title and description** (module chain V3 adds a `data` column to `phoenix_kit_publishing_categories`; a rollback keeps the column). The category form, `upsert_categories` and `list_categories` take and return them; the archive page uses the SEO texts.
- **Category chips, a category filter and related posts on the public pages**, all off by default per group: `listing_show_categories`, `listing_category_filter` (`?category=a,b`), `category_chips_position` and `related_posts`.
- **A listing pager in three styles** (`publishing_pagination_style`: `numbered`, `compact`, `simple`), which never widens a phone screen. A timestamp group's pager says "Newer posts" / "Older posts".
- **`Publishing.list_published/2` and `category_counts/2`**: a page of a group's published posts as data, with URLs, categories and custom fields, filtered by category, search and `custom:` fields. `Web.HTML.url_context/1` makes building many post URLs cheap.
- **Custom fields on posts** (version data `custom_fields`): edited in the editor's sidebar, written by `update_post/4`, read as `metadata.custom_fields` and exposed through the machine API.
- **Version labels** ("Billing 0.27"), edited in the editor and shown in the public version menu; `import_post/3` takes one too.
- **`Publishing.import_post/3`**: creates a post with content, SEO and OpenGraph fields, categories, custom fields and a past or future `published_at` in one call, checking every attribute before anything is written.
- **Converting a timestamp group to readable URLs** (`convert_to_slug_mode/2`, a "Readable URLs" button on the group's edit page): one way, every post gets a slug from its title, and the old date URLs 301 to the slug URLs. Refused while a live post is scheduled ahead.
- **`public_url_prefix`**: the public pages can live under their own prefix (for example `/`) when PhoenixKit is mounted elsewhere; kit-prefixed URLs 301 to it.
- **`public_listing`** per group: a host can serve a group's listing page (and optionally its archives) itself.
- **Light/dark image pairs**: `<Image dark_src="…">` / `dark_file_uuid` shows the copy that matches the reader's theme, without JavaScript.
- **`<Image>` gets width and height** (the author's, else the stored dimensions of the served copy), so pages do not shift while images load.
- **A debounced sitemap refresh** when a post goes live or leaves, its URL or `sitemap_exclude` changes, or a group changes, through core's Sitemap scheduler. It is skipped while core's automatic regeneration is off, and can be switched off with `publishing_sitemap_refresh`.
- The Article JSON-LD has an author: the post's `author` custom field, else the site.
- `<meta name="description">` next to the og and twitter descriptions; a derived description is cut to 160 characters at a sentence or word boundary.

### Changed

- **The `:phoenix_kit` requirement is `>= 3.5.0 and < 4.0.0`.** The runtime probes for older cores are gone; the core APIs they guarded are called directly.
- **A stored slug never moves on its own** (issue #54). The editor re-derives a slug from the title only when the title changes, and only while the post has never been published and its slug still follows its title. A slug change on a post that has been public shows a notice that the URL moves and the old one redirects.
- **Each translation's URL slug is its own.** A translation saved with an empty URL slug gets one from its own title (the post slug when that is taken), a new translation no longer starts with the source language's slug, and a post-slug rename moves only the primary language's slug (`DBStorage.rename_default_url_slugs/4`).
- The public dispatch keeps every group slug in `:persistent_term` (`GroupSlugs`), so a host request outside Publishing costs no query.
- The render cache moves to `v13`, so every post re-renders once after deploy.
- The README shows how to render OpenGraph tags in the host's `<head>`.

### Fixed

- Fixing a typo in a published post rewrote its slug from the title and carried every translation along, so the live URL and the redirects pointing at it returned 404 (issue #54).
- Listing excerpts dropped component-shaped text shown in code, and could come out empty when the body opened with a fence holding a blank line.
- Related-post cards in one row differed in height.
- The category form showed a bad colour, icon or SEO text as a generic error instead of under its input; the `upsert_categories` dry run reported their old values as nil.
- The new-group form said the URL mode can never change; a group with nothing published had no Public button; the group settings showed "Listing page" twice.
- A version label with invalid UTF-8 raised.
- grpc and grpc_core updated to 1.1.0 (EEF-CVE-2026-121808).

## 0.18.0 - 2026-11-08

The open items of the 2026-11-08 audit (`dev_docs/2026-11-08-full-module-audit.md`, "Open items, second pass"). Requires no new core: everything here is in phoenix_kit 2.65.0, the floor.

### Changed

- **`list_posts/2` with a language answers a live post's URL fields from its live version** (`available_languages`, `language_slugs`, `language_previous_slugs`, `url_slug`). Core's Sitemap passes one, so it no longer advertises a draft's renamed URL (a 404) or drops the live one. Without a language, as the admin calls it, nothing changes.
- **A post slug derived from the title is validated like a typed one:** a title that slugifies to a language code or a reserved route word gets a suffix.
- **A refused group create says why** (`:invalid_name`, `:invalid_slug`, …) instead of always `:already_exists`, and the activity row records the name's length instead of the submitted text.
- **New translations:** es, pl, uk and zh, so every locale core ships is covered, and a `leaf` domain that translates Leaf's editor strings in all ten languages.
- Self-healing writes log activity rows (`mode: "auto"`): `publishing.content.url_slug_resolved`, `publishing.post.pointer_cleared`, `publishing.version.orphan_demoted`, `publishing.version.duplicate_archived`.
- Every mutation passes its options to its activity rows, and a failed category reorder is logged against the group like a successful one.
- Machine API: `set_translation`, `create_version` and `schedule_post` validation errors carry a reason (`primary_language`, `exclusive_fields`, `invalid_datetime`); upper-case category ids are accepted.
- Admin UI: core's `status_badge` and `form_actions`; duplicate headings and breadcrumbs removed; version dates in the site's format and clock; accessible names on the remaining controls; PostShow shows the post's view count.
- Public listings: the pager shows the first, last and nearby pages with previous/next, instead of one button per page.
- Removed internal functions nothing called (`DBStorage.delete_post/1`, `list_languages/1`, `list_posts_slug_mode/2`, `update_content_status_except/3`, `upsert_group/1`, `Categories.categories_for_posts/1`, `categories_of_post/1`, `MediaFolders.post_folder_prefix/0`, `Web.Editor.Preview`). The `Publishing` facade is unchanged.

### Fixed

- A date-only URL with several embargoed posts redirected to, and so revealed, the first one's time.
- A replayed session cookie counted a view on every request; the session marker now carries an id that is deduplicated for the day.
- Public search matched text inside HTML comments, which the page never shows.
- The duplicate-published repair could take a published post offline over two reads.
- The view-dedup cap counted the previous day's visitors, so a busy day switched deduplication off for most of the next.
- A category edit could be rolled back by a failed audit write, and `replace_post_categories` could overwrite a concurrent save of the version.
- A group rename left its render-cache setting behind (a disabled cache came back on), and open editors and listings on the old slug (every autosave answered "Not found").
- Back and a post-mention click left the editor without collecting Leaf's last keystrokes.
- An unpublished post's language fallback cost about two queries per version per language.
- The admin dashboard loaded every post body of every group on each refresh; it reads aggregates now.
- `if_revision` never matched on a post whose primary content still had a legacy base-language code.
- The missing-timestamp repair stamped UTC instead of the site clock.

## 0.17.0 - 2026-11-08

A full audit of the module; the report is `dev_docs/2026-11-08-full-module-audit.md`.

### Changed

- **`add_group/2` refuses an unknown mode** with `{:error, :invalid_mode}`. It used to create a timestamp group, and the mode can never change.
- **Group slugs `new-group`, `edit-group` and `categories` are refused** for new and renamed groups (a name that slugifies to one gets a suffix): they are the literal admin segments beside `/admin/publishing/:group`, so such a group could never be opened. An existing group keeps its slug.
- **Author `data-*` attributes are dropped by the sanitiser**; only the notes' `data-note` on links is kept. The render cache moves to `v11`, so every post re-renders once after deploy.
- Permission and notification labels are translated through this module's catalogue (`gettext_backend`), and comment notifications are written in the recipient's language.
- `mix test.reset` rebuilds the test database, and the test suite fails when the database answers but its schema can't be built (it excluded the integration tier and passed).

### Fixed

- **Stored XSS through `data-*` attributes:** a host's phoenix_html.js turned `data-method` + `data-to="javascript:…"` in a post body into a script-running submit on a reader's click.
- **Pages with an `<EntityForm>` were cached with the first visitor's CSRF token,** so every other visitor's submit was refused.
- **Non-ASCII URLs (hashtag archives, unicode slugs) redirected to themselves forever.**
- **The machine API's post-link confirmation was bypassed** by `\[\[post:` and `&#91;&#91;post:` spellings, which render as a live link.
- **Peer nodes kept serving a stale listing after a post, version or translation change.**
- **Core's orphan-file check missed body `<Image>` references, audio and OG images,** so "Delete all orphaned" could remove a picture from a live post.
- A concurrent language repair could delete the row it meant to keep.
- The editor created one orphan draft per autosave for a new post whose typed slug was taken; after a version switch an AI translation's progress counted double; a background save could swap a listing card for the live version's, whose language pills then put a draft-only language live.
- Embargoed posts were readable through `/v/N`; `?page[]=1` and non-UTF-8 path segments gave a 500; query params could override the route's language, group and path; `/date/time/v/N` version URLs never routed; RSS descriptions could carry markup; component attributes were cut at an apostrophe.
- Trashed posts' slugs were handed out again and refused by the unique index; a publish could leave the pointer on an archived version; `fix_all_stale_values/0` always raised.
- A crafted event could permanently delete an active group; Draft ↔ Archived always failed in the listing; "restored as draft" was untrue for a post with a live version; Settings reported success for failed writes; flush saves ignored the translation lock; a sibling language's save replaced the editor's text; the listing's stale-fixer sweep never ran.
- Nine error atoms rendered as "Unexpected error"; changeset messages are translated.
- Translations: literal backslashes in et/it/ru, Russian and Italian month names, plurals hard-coding "1", hard-coded English labels, the render-cache TTL (24 hours, not 6).
- UI: full-size save spinners, an unreadable notice in dark themes, raw ISO dates on the post page, unnamed icon buttons, keyboard-invisible image controls, a full page reload on listing titles, a hand-built URL preview.

## 0.16.0 - 2026-11-06

### Changed

- **Leaf requirement is now `>= 0.10.1 and < 1.0.0`** (was `>= 0.5.1`). The editor passes Leaf `tag_previews` and `media_url`, added in 0.9.0, and 0.10.1 fixes two 0.10.0 bugs this editor hits: text inserted by the component toolbar could arrive backslash-escaped, and text typed after a `[[…]]` link was lost on save. Hosts must update their Leaf JS bundle along with the dependency. No migration.
- The render cache moves to `v10`, so every post re-renders once after deploy.
- Dependencies refreshed to PhoenixKit 3.4.0 and phoenix_kit_ai 0.28.0.

### Added

- **Components are drawn as previews in the editor** (#63). `<Image>` and `<Showcase>` show their picture, also inside a `<Gallery>`, and `<Headline>`, `<CTA>`, `<Embed>` and `<Audio>` read as what they are instead of a box of attributes. The signed picture URL stays out of the saved body. A `<CTA>` preview does not show its destination yet, because Leaf's button preview does not read `action`; it stays in the block's hover title.

### Fixed

- **Text written as a literal `<Tag` no longer renders as a live component.** Leaf 0.10 stores a typed `<` as `\<`, and the renderer's component and note scanners ignored the backslash, so `\<CTA action="/x">` became a real button with a stray backslash on the page. They now treat it as text, and so do excerpts.
- **RSS descriptions are plain text.** They carried the body's Markdown as written, including `**bold**` and Leaf's backslash escapes.
- The editor no longer opens a post in markdown mode because its text holds an escaped `\<b`.

## 0.15.0 - 2026-10-27

### Changed

- **Core pin widened to `>= 2.65.0 and < 4.0.0`:** works with core 3.x (core 3.0 stops creating the module tables; this module's own chain builds its tables). The floor is the first core with the `file_references/0` and `expected_schema/0` callbacks, which now carry `@impl PhoenixKit.Module`.

### Added

- **The module supplies the manifest of its 7 tables** (`expected_schema/0`, `PhoenixKit.Modules.Publishing.ExpectedSchema`), so `mix phoenix_kit.repair` and `mix phoenix_kit.doctor` check and repair them again, now from the module's own chain instead of core's manifest. Generated from `PhoenixKitPublishing.Migrations` by core's `dev_docs/squash/generate_module_manifest.exs`, never edited by hand. Core uses it from the first release after 2.64.1; before that nothing reads it. Repair is additive (it creates what is missing and reports the rest) and checks the tables only while the database is at the chain's current version. No migration.
- **The module now tells core's orphan-file check which of its rows point at a stored file** (`file_references/0`, in `FileReferences`): `phoenix_kit_publishing_contents`, `phoenix_kit_publishing_versions`. The SQL moved here verbatim from core's `PhoenixKit.Modules.Storage`; a test compares it with core's own copy. Core reads the callback from the first release after 2.64.1; before that, core's own list stays in force. No migration, no change in what counts as an orphan.

## 0.14.0 - 2026-10-24

### Changed

- **Core requirement is now `>= 2.63.0 and < 3.0.0`** (was `>= 2.38.0`). 2.63.0 is
  the first core release with the machine API (`PhoenixKit.API` and its `Tool`,
  `Executor`, `Keys`, `Flow` and `ToolLint`), which the new `publishing.*` tools are
  compiled against; an older core does not build the package. No migrations.
- **Rendered post HTML is sanitised with an allow-list.** Markdown still renders
  with inline HTML allowed, but the output now goes through `Renderer.Sanitizer`
  (`MDEx.safe_html/2`, ammonia) per Markdown segment and again over the assembled
  page, before it is cached or served. Scripts, `on*` / `phx-*` attributes,
  `javascript:` / `data:` URLs, `srcdoc`, forms, iframes and hostile `style`
  values are removed, including inside component bodies. The render cache moves
  to `v9`, so nothing rendered before the sanitiser is served. Hosts that relied
  on raw `<iframe>`, `<form>` or `<script>` in post bodies lose them. Thanks to
  Tymofii Shapovalov (#61, closes #60).
- The Gettext backend is split by locale and domain, so its catalogues compile in
  parallel instead of in one long serial compile (#58). Lookups are unchanged.
- `ActivityLog.log_manual/6` and `log_failed_mutation/6` take `:activity_mode` and
  `:log_metadata` options; the context functions pass them through, so API writes
  are logged with mode `"auto"` and their key and request metadata.
- Hashtag linking is linear on large bodies: link texts and destinations are
  masked up to 1,000 / 2,000 characters, and each tag's archive URL is built once
  per render instead of once per occurrence.
- Dependencies refreshed to PhoenixKit 2.64.1 and phoenix_kit_ai 0.26.1.

### Added

- Machine API: 20 `publishing.*` admin tools served by core's API layer
  (REST at `/api/admin/v1/<tool>`, MCP at `/mcp/admin`) behind its keys, scopes
  and rate limits, available while Publishing is enabled and the key's owner has
  the `publishing` permission. Reads of groups, group settings schema, posts and
  categories; post create / update / version / translation edits; AI
  `translate_post`; publish, unpublish and schedule; trash and restore of posts
  and groups; batch upserts of categories and groups and category deletes.
  Anything that changes what a visitor sees needs core's confirmation round trip,
  and a confirmed write is rechecked against the fresh rows under the post lock;
  on a core that cannot enforce confirmations only the reads and
  `create_version` are offered. Guide: `dev_docs/guides/machine-api.md`. Thanks
  to Tymofii Shapovalov (#59).
- `Posts.update_post/4` and the translation add path take a `:locked_check`
  hook that runs inside the transaction after the post row lock;
  `DBStorage.list_posts_page/3` pages posts by keyset.

### Fixed

- API revisions and confirmation fingerprints include language metadata and URL
  slugs, so a concurrent change to them is caught before a confirmed write
  applies.
- Literal post-link tokens inside nested `pre` / `code` / link regions are kept
  through the outer region's closing tag instead of being resolved.
- A sibling dialect's group-name override no longer answers for another dialect.
- The Edit Group form keeps dependent display settings when their toggle is
  unticked and ticked again, and refreshes the breadcrumb after a rename.
- Blank AI translations of a group name are trimmed in the form binding.
- Listing sorts break ties on uuid, and a `cache_changed` broadcast erases only
  the local listing cache instead of regenerating and broadcasting again.

## 0.13.2 - 2026-10-05

### Changed

- **Leaf requirement is now `>= 0.5.1 and < 1.0.0`** (was `~> 0.4.1 or ~> 0.5`).
  The editor waits for correlated `{:leaf_flushed, …}` replies and relies on
  `:set_content` baselining the dirty state; both first shipped in Leaf 0.5.1, so
  with 0.4.1 Preview, translation, Create Version and language/version switches
  timed out. Hosts must also update their Leaf JS bundle.

### Fixed

- `update_post/4` given a UUID from a different group than the group slug no longer
  saves content and then reports `:not_found`; the post is looked up within its group.
- Version history works with the listing cache disabled (or for posts outside the
  capped cache): the fallback resolves the group-scoped post and takes
  `allow_version_access` and the live version from the same active version.
- The public version dropdown no longer lists archived versions that were never
  published, which linked to a URL that fell back.
- A blank new version keeps the post's media-folder pointer; version creation takes
  the post lock first.

## 0.13.1 - 2026-10-05

### Fixed

- `update_post/4` with `"status" => "published"` now publishes the saved version
  through `publish_version/4` (status and live pointer move together under the
  post's lock). It used to save the content, drop the status and answer `{:ok, post}`
  with a draft. A publish refused after the content saved returns
  `{:error, {:publish_failed, reason}}` with a translated message in every locale;
  the save stands. Pass `publish: false` to save only — the editor does.
- Clamped excerpts on listing cards no longer stretch past their line clamp inside
  equal-height cards (daisyUI's `.card-body p { flex-grow: 1 }`).

## 0.13.0 - 2026-09-27

### Added

- Per-day, address-based deduplication for cookieless post views, controlled by
  `publishing_unique_views` (default on). Visitor identifiers are keyed hashes
  held in a bounded ETS table; raw addresses are not stored. At capacity, views
  continue counting without retaining additional identifiers.
- Group and post `sitemap_exclude` settings exposed to core's Sitemap source.
- Migration V2 adds expression indexes for group and version media-folder
  pointers. Run `mix phoenix_kit.update` in the host app to apply them. No tables,
  columns, or content rows change; rollback removes the matching indexes only.
- Category changes broadcast to other open category administration pages.

### Changed

- Admin forms, dialogs, tabs, and empty states use core components.
- Lookup APIs returning result tuples use `fetch_*` names. Callers must replace
  `Publishing.get_published_version/2` and `Versions.get_published_version/2`
  with `fetch_published_version/2`, and `Categories.get_category/1` with
  `fetch_category/1`. `Groups.get_group/1` and the facade delegate remain as
  deprecated aliases for `fetch_group/1`. The option helper `fetch_option/2`
  is now `get_option/2` in Shared, Groups, and the facade.
- Removed the facade's `broadcast_version_created/3` delegate and unused PubSub
  helpers `broadcast_translation_progress/5`, `broadcast_translation_completed/3`,
  `subscribe_to_group_editors/1`, and `unsubscribe_from_group_editors/1`.
  AI translation progress is delivered through the AI module's events.
- Public URL origins prefer the configured site URL or endpoint URL.
- Dependencies refreshed; the core dependency floor remains 2.38.0.

### Fixed

- Language and version switches replace Leaf's visible document and collect
  pending client keystrokes before saving. Preview, translation, and version
  creation also wait for the client buffer. An unanswered action shows a waiting
  indicator after 1.5 seconds and is cancelled after 6 seconds.
- Creating a version saves the latest client text before copying the source.
- Clean Leaf echoes no longer overwrite stored Markdown with normalized text;
  saved-state tracking and collaborative buffer updates follow Leaf's protocol.
- Public canonical redirects preserve query parameters without looping, and
  segment-owning dialects redirect their full-code URLs to the canonical segment.
  Missing translations use temporary fallback redirects, including version URLs.
- Listing-cache installs and invalidations are serialized so stale regeneration
  cannot overwrite a newer snapshot or an invalidation.
- Read-time version repair rechecks state under the relevant database guards.
- Failed image lookups are not retained in the render cache when core 2.41.1 or
  newer supplies `RenderCache`; post cache invalidation clears UUID and slug keys.
  This includes the previously unpublished 0.12.1 fixes.
- Cold test builds wait for the publishing dispatch module before expanding
  core's router macro, preventing intermittent missing routes.

## 0.12.1 - 2026-09-27

### Fixed

- A published page whose image lookup raised is no longer stored in the
  render cache. That request still shows the placeholder; the next request
  renders again, so a few minutes of schema drift cannot leave "Image not
  available" in place after the migration has run. A missing file is still
  cached. This needs core 2.41.1 (`RenderCache`); on an older core every
  render is stored, as before.
- `Renderer.invalidate_cache/3` deletes that post's cached renders by the
  prefix it builds (`Cache.clear_by_prefix/2`). Saving a post clears both
  the uuid key the renderer writes and the slug key.

## 0.12.0 - 2026-09-26

### Added

- Group media folders (`MediaFolders`), opt-in per host. With
  `config :phoenix_kit_publishing, attachments_parent_folder: …` set, each
  group gets a folder in the site's Media library (ready-made hooks:
  `Publishing/<group name>`). The group keeps the folder's uuid in
  `data["media_folder_uuid"]`, so renaming or moving the folder later keeps
  it attached. With `:post_media_folders` also set, each post gets its own
  folder inside its group's (`Publishing/<group>/<post slug or date>`), with
  the pointer stored on every version. No migration. Nothing happens on a
  host that has not opted in.
- The editor files every media pick (slot, `<Image>`, `<Audio>`, each image
  of a gallery) into the post's or group's folder, in a supervised task. A
  failure is logged and never interrupts the edit.
- `MediaAdoption` and `mix phoenix_kit_publishing.media.adopt [--apply]`
  file the media that posts already use into their folders. It is a dry run
  by default, safe to repeat, and never changes a file URL.
- `MediaReorganizer`, registered through `media_reorganizer/0`, lets core's
  `mix phoenix_kit.media.reorganize` move group folders when the host's hooks
  change. It also reports orphan folders of trashed groups and posts, and
  groups whose files are still outside their folder.

### Changed

- The category form's parent and the "Move to…" dialog use core's
  `TreePicker` instead of indented flat selects. Both trees are built from
  the category list the page already holds, so opening a dialog no longer
  queries the database.
- Every admin page follows core's header trail
  (`Publishing / <group> / <post> / <page>`). The editor's post crumb follows
  the saved title.
- The actor is read through `PhoenixKitWeb.Actor`, and activity-log errors
  are handled by core's `Activity.log/1`.
- Edit Group opens on the language being viewed.
- The `phoenix_kit` floor is now 2.38.0, written as `>= 2.38.0 and < 3.0.0`.
  It is required for `Storage.ResourceFolders`, `TreePicker`,
  `PhoenixKitWeb.Actor` and `mount_multilang(open_on:)`. Dependencies are
  refreshed (`phoenix_kit` 2.40.1, `phoenix_kit_ai` 0.24.1, `mdex` 0.14.0,
  `phoenix` 1.8.15).

### Fixed

- A category move to a non-uuid parent, or a crafted category id, returns
  `:not_found` or `:parent_not_found` instead of raising a cast error.
- Two category moves under one parent at the same moment could take the
  same position. The position is now resolved under the group lock.
- A category rename submitted on a stale form no longer moves the category
  back to its old parent.
- The translation editor crashed on a signed-out scope.
- `StaleFixer.fix_stale_group/1` overwrote group `data` keys written after
  the group was loaded, including the media folder pointer.

## 0.11.0 - 2026-09-17

### Added

- `PhoenixKitPublishing.Migrations`, a versioned migration chain owned by this
  module and exposed through `migration_module/0`, so `mix phoenix_kit.update`
  and `mix phoenix_kit.status` now track this module's schema. V1 only adopts
  the existing tables. Core's chain still creates all 7 tables; V1 creates
  anything missing, using guards that match on shape so a host with renamed
  constraints or indexes never gets duplicates, and stamps a `pkpub_schema:1`
  marker on `phoenix_kit_publishing_groups`. On an existing install that marker
  is the only change. `down/1` never drops a table or a row.
- A test that builds V1 into an empty schema and requires its catalog (columns,
  constraints, indexes) to match what core's chain built, row for row.
- Each schema's `column_widths/0`, the one source for the varchar widths in the
  V1 DDL.
- README: the 3 category/view tables are documented, plus a manual "Removing
  this module" recipe.

### Changed

- Dependencies refreshed (`phoenix_kit` 2.28.1, `phoenix_kit_ai` 0.23.0,
  `phoenix_kit_comments` 0.4.8, `phoenix` 1.8.14, `phoenix_live_view` 1.2.12,
  and transitive packages). The `phoenix_kit ~> 2.14` floor is unchanged.

## 0.10.3 - 2026-09-13

### Security

- A `[[post:UUID|…]]` mention of a **scheduled** timestamp post no longer renders
  as a link. The resolver checked only the version status, which is already
  `"published"` for an embargoed post, so the public page carried an `href` to a
  URL whose date segment is the release date — handing every reader the
  not-yet-live URL. Mentions now apply the same gate as the public read path:
  published AND not scheduled ahead. A scheduled target degrades to the alias in
  plain text, like a draft or a trashed post.
- A mention with no alias of an **unpublished** target rendered the draft's
  current title into the public page. It now renders nothing — a draft's title is
  not public information. An aliased mention still shows its alias.

### Changed

- Mention resolution is batched. It runs after the render cache on every public
  request (so a renamed target never leaves a stale link), and it used a full
  `read_post_by_uuid/2` per unique target — six queries each, plus a stale-post
  repair pass a link lookup has no business running. `Posts.resolve_link_targets/2`
  now loads every target on the page in two queries, with the language and
  time-zone settings read once rather than per target. A test pins that four
  mentions cost the same number of queries as one.
- `DBStorage.resolve_content/3` takes the site default language as an argument for
  batch callers; `resolve_content/2` is unchanged.
- The Publishing settings tabs are `?tab=` patch links instead of a click event,
  so a reload, the back button and a deep link all land on the same panel. An
  unknown `tab` value falls back to General instead of hiding every panel. The
  first tab keeps the bare page URL, so existing links are unaffected.
- The editor no longer reads the post row from the DB on every save that carries
  a `url_slug`: the persisted post slug the uniqueness check excludes is already
  held in the `@db_post_slug` assign since 0.10.0. The DB read remains as the
  fallback for a socket that predates the assign.
- A mention token's UUID may be written in either hex case; lookups are
  normalised so an upper-cased token resolves like a lower-cased one.

## 0.10.2 - 2026-09-11

### Fixed

- Trashing the last group (or opening the dashboard when every group is already
  in Trash) no longer replaces the page with the "No publishing groups yet"
  empty state. That card hid the Trash tab, so the groups were unreachable from
  the UI. The empty state now only appears when Trash is empty too; otherwise
  the tabs stay and the ghost create-card remains.

### Changed

- The empty-state "Create Publishing Group" button uses LiveView `navigate`
  instead of a full-page `href`, matching the ghost card on a populated
  dashboard.

## 0.10.1 - 2026-09-11

### Fixed

- Publication mentions on a public post now read as links at rest. The resolved
  `[[post:UUID|Alias]]` anchor carried daisyUI's `link link-hover`, whose underline
  appears only on hover, so a mention looked like plain prose until the pointer
  happened to cross it. It now carries `link link-primary` — the same classes an
  ordinary in-body anchor gets. No render-cache bump is needed: mentions are
  resolved after the cache, on every request.
- `mix precommit` is green again. `credo --strict` had been failing on `main` since
  the mention/`<Embed>` work landed (three refactoring findings in `renderer.ex`),
  which aborted the alias before `dialyzer` ever ran. `resolve_post_links/2`,
  `render_post_link/2` and `has_embedded_components?/1` are refactored — same
  behaviour, clause for clause. With credo no longer aborting the run, `dialyzer`
  executed for the first time since that work landed and caught a genuine dead
  branch it had been masking: `normalize_editor_mode/1`'s `is_binary` clause was
  unreachable, because core's `Settings.get_editor_mode/0` always returns one of
  four atoms. Removed.

### Changed

- The Create Group action moved out of the admin navbar and into the groups grid as
  a ghost card closing the row — where the eye already is when scanning groups.
  Shown in the active view only; the empty state keeps its own call to action.
- Translations: the six admin strings introduced with cross-post mentions and
  `<Embed>` ("Link a publication", "That publication no longer exists.",
  "Displays as:", "Interactive demo", "Live demo (iframe)", "Try it") had never been
  extracted, and leaked English into the German, Estonian, French, Italian and
  Russian admin UIs. All six are now translated in all five languages, and the
  orphaned "Create Group" msgid was dropped from the catalogs.

## 0.10.0 - 2026-09-10

### Added

- Cross-post mentions: typing `[[` in the body editor opens a publication picker
  (browses recently updated posts, or filters by title as you type) and inserts a
  `[[post:UUID|Title]]` token linked by UUID, so the target's slug, custom URL slug
  and translation slugs can all change freely without ever breaking the mention.
  Resolved to the target's current public URL on every request, after the render
  cache — so a renamed target never leaves a stale link inside a cached page. A
  missing, trashed or unpublished target degrades to plain text, never a dead link.
- The `<Embed>` PHK component: a sandboxed, lazy-loaded iframe for dropping a live,
  interactive demo directly into a post body (`<Embed src="/demos/leaf" height="520"
  title="Try the editor" />`).
- The publishing editor now honors the site-wide Content Editor mode (Settings →
  Content Editor: visual/hybrid/markdown/html) instead of always opening in
  markdown. A post body carrying raw HTML still opens in markdown regardless of the
  setting, since the other editing surfaces flatten hand-authored HTML wrappers.
- The Publication Date field now echoes its value underneath the picker in the
  site's configured Date/Time Format, since the native browser picker always
  renders in the browser's own locale.

### Fixed

- A burst of post-slug renames in the editor could leave the public URL frozen one
  save behind the typed slug, occasionally causing "URL slug already in use"
  conflicts against unrelated new posts. The save now carries default-tracking
  `url_slug`s along with a post-slug rename inside the same transaction, filing the
  displaced slug as a 301.
- Fast typing in the editor could lose keystrokes: every autosave rebuilt the form
  from a fresh DB read and re-rendered the text inputs with that echo, overwriting
  whatever the writer had typed in the debounce window since the save started. The
  save's own live form values are now preserved through the rebuild instead.
- Every autosave `push_patch`ed to the edit URL even when the URL hadn't changed,
  which re-ran `handle_params` and clobbered any keystroke that landed between the
  save completing and the reload. The editor now only patches when the save
  actually moves the URL (a new post, a new translation, a new version).
- The slug and URL-slug inputs could reject a legitimate in-progress edit (a save
  firing mid-word, e.g. on a trailing hyphen) with a hard validation error instead
  of just normalizing it on the next pause.
- A mid-rename save could die on a self-collision ("that slug is already in use")
  naming the post's own current URL, because the uniqueness check excluded the
  post by its in-memory (already-renamed) slug instead of its persisted one.
- A primary-language save whose URL-slug mirror happened to collide with another
  post's custom URL slug no longer skipped the "URL slug already in use" conflict
  check — the mirror is validated before being dropped, not after.
- The autosave status indicator no longer flashes a filled badge on every
  keystroke and debounce settle; saved/unsaved/new states are now quiet muted
  text, while the autosave-blocked state keeps its loud badge since it carries a
  reason the writer must act on.
- A `[[post:…]]` mention token straddling a listing excerpt's 300-character cut
  used to leave a dangling, unmatched fragment (including in the RSS feed's item
  description); excerpts now reduce a mention to its visible text before slicing.

## 0.9.1 - 2026-09-07

### Added

- The category/tag archive and the versioned-post (`/v/N`) public views now assign an
  admin edit link, matching the group listing and the slug/date post views. The category
  archive links to the group's admin categories page ("Edit Categories"); the versioned
  post links to the post editor ("Edit Post"), same as the live post view. Tag archives
  intentionally get no edit link — tags are derived from body `#hashtags` and have no
  admin page of their own, so the category-management link would have been a dead end.

### Fixed

- `Publishing.version/0` had drifted to `"0.7.0"` while `mix.exs` was already at
  `0.9.0` — nothing pins the two together (`facade_callbacks_test.exs` only asserts
  `is_binary`), so the mismatch went unnoticed across two releases. Both now read
  `0.9.1`.
- `settings_live_test.exs` still asserted the old `"Publishing Settings"` `<title>`
  text, which 0.9.0's page-title shortening (to `"Publishing"`) had already made
  stale — `mix test` was failing on `main` before this release.

## 0.9.0 - 2026-09-07

### Added

- German (`de`) storefront translations: the public post, listing, category and feed
  pages now render in German, alongside the existing locales. Typographic quotes follow
  German convention („ ") and month abbreviations keep their trailing period.

- Tabs on the Publishing settings page — General / Listing Cache /
  Render Cache — matching the tabbed treatment core applies to its own
  Settings pages.

### Fixed

- Publishing settings page had no `page_section` assign at all, so its
  breadcrumb showed bare "Publishing Settings" instead of "Settings /
  Publishing". Page title also shortened from "Publishing Settings" to
  "Publishing" to match the sidebar.

## 0.8.1 - 2026-09-07

### Fixed

- Removed duplicate page headings across Publishing admin pages (index, Settings, Edit Group, Categories, post show, preview) — each repeated the page title already shown in the top breadcrumb bar.

## 0.8.0 - 2026-09-06

### Changed

- **⚠️ Requires `phoenix_kit ~> 2.14`** (was `~> 2.4`). `Constants.to_site_wall/2` and
  `from_site_wall/3` resolve the site `time_zone` through core's
  `Utils.Date.shift_to_offset/2` and `parse_datetime_local/2`, and both of those only
  became IANA-aware in core 2.13.9 — before that they parsed the setting with
  `offset_to_seconds/1`, a `Float.parse/1` that reads `Europe/Tallinn` as `0`. On an
  older core the timezone fix below is a silent no-op: every timestamp post is stamped,
  released and syndicated on UTC while the editor shows the site's clock, with a green
  build and no warning. The true floor is 2.13.9, rounded up to the nearest minor to
  keep the ecosystem's `~> X.Y` shape.

- **`Publishing.Constants` timezone API** (post-merge review of PR #45).
  `site_offset_seconds/0` is gone, replaced by `site_tz/0` (the setting as core keeps
  it) plus the conversion pair `to_site_wall/2` and `from_site_wall/3`.
  `scheduled_ahead?/2` is replaced by `scheduled_ahead?/3`, which takes true UTC `now`
  **and** the zone so a whole-listing pass reads settings once. No caller exists outside
  this package in the `phoenix_kit*` ecosystem.

### Fixed

- **Timestamp posts ran on UTC on every site that had touched the timezone picker
  (PR #45).** `Constants.site_offset_seconds/0` read the `time_zone` setting with
  `Integer.parse/1` and required an empty remainder, so an IANA id — what the setting
  holds since core 2.13.9 — and a fractional `"5.5"` both became `0`. Post stamping,
  scheduled release and the feed's `pubDate` all ran on UTC while the editor showed the
  site's clock: a post created at 01:00 local was filed under yesterday, one scheduled
  for 06:00 on a UTC+3 site went live at 09:00 local, and every feed item was off by the
  site offset. The three consumers now share `to_site_wall/2` and `from_site_wall/3`,
  both resolving the zone on the date being converted.

- **A scheduled post flickered back to "scheduled" for most of an hour, once a year
  (PR #45).** Release compared the post's site wall clock against a wall-clock "now",
  and a wall clock is not monotonic across a fall-back hour: a post set for 02:45 in
  Warsaw on 2026-10-25 went out at its first 02:45 (00:45Z) and reverted at 01:00Z when
  the clock read 02:00 again, on every public path. The post's date and time are now
  read back as the instant they name in the site's zone and compared with true UTC now.

- **The RSS feed issued one settings query per item, twice over** (post-merge review of
  PR #45). `effective_datetime/1` called `from_site_wall/2`, whose default argument is
  an **uncached** `Settings.get_setting/2` — and it runs once per `<item>` and again for
  every post in `lastBuildDate`, so a 50-item feed went 100 database round-trips deep to
  answer a question whose answer cannot change mid-document. The zone is now read once
  per feed document and threaded through.

- **The public listing paid ~30x more per post to decide whether it was scheduled**
  (post-merge review of PR #45). `scheduled_ahead?/3` runs over the listing cache (up to
  5,000 entries) on every public request, and resolving a zone costs ~25 ms per 5,000
  where the `DateTime` comparison it replaced cost ~0.8 ms. A wall clock runs at most 14
  hours ahead of UTC and 12 behind, so a post two whole days clear of now's UTC date is
  now decided by `Date.diff/2` alone and only near-boundary posts resolve the zone. A
  test cross-checks the shortcut against the full resolution over 126 zone/day/hour
  combinations rather than asserting its own arithmetic.

- Dependency updates: `phoenix_kit` 2.13.5 → 2.15.1 and the transitive set it pulls
  (`phoenix` 1.8.13, `phoenix_live_view` 1.2.11, `phoenix_pubsub` 2.3.0, `oban` 2.24.1,
  `leaf` 0.6.1, `req` 0.7.4, `mint` 1.10.0, `hammer` 7.5.0, `phoenix_kit_comments`
  0.4.5, and others).

## 0.7.0 - 2026-08-17

### Added

- **Canonical host resolver for multi-domain `og:url`/canonical (PR #42).**
  Host apps can point a page's canonical/og:url at the language's home domain via
  `config :phoenix_kit, :canonical_host_resolver, {mod, fun}` (called with the page
  language; nil/absent/raising keeps the legacy request-host behavior). On the home
  host, the language's own locale prefix is stripped — it is that domain's default.
  A resolver crash logs a warning instead of degrading silently.

  The normalized `:phoenix_kit_publishing_translations` assign now keeps the
  `enabled` flag so host layouts can exclude legacy/disabled languages from
  hreflang.

### Fixed

- **The stripped prefix was the base language code, not the actual URL segment
  (post-merge review of PR #42).** `strip_language_prefix/2` computed the prefix
  to remove via `DialectMapper.extract_base/1`, which is always the base code
  (`"en"`). For two enabled dialects sharing a base — an owner (e.g. `en-US`) and a
  non-owner sibling (e.g. `en-GB`) — the sibling's actual public URL segment is its
  full lowercase code (`en-gb`), per `LanguageHelpers.public_url_segment/1`. A
  sibling page landing on its own resolved home host therefore kept its `/en-gb/`
  prefix in `og:url` instead of having it stripped. Now resolves the segment to
  strip via `public_url_segment/1`, the same function every other public URL
  builder in this module uses for the owner/sibling distinction.

- Dependency updates: `phoenix_kit` 2.9.0 and the transitive set it pulls
  (`beamlab_countries` 1.2.0, and others). No source changes in this package.

## 0.6.0 - 2026-08-14

### Changed

- **⚠️ Requires `phoenix_kit ~> 2.4`.** `PublishingGroup.changeset/2` calls
  `PhoenixKit.Utils.Slug.put_slug/3`, which core added in 2.4.0. The previous
  `~> 2.0` let a host resolve a core without that function: the build succeeded
  and then raised `UndefinedFunctionError` on every group create and update, in
  the host's application. Nothing else about the requirement changed — it stays
  two-segment, so every later 2.x core still resolves.

### Fixed

- **Creating a group whose name matched a TRASHED group failed with
  "already exists" (PR #41 follow-up).** `idx_publishing_groups_slug` is a plain
  UNIQUE index with no status predicate, so a trashed group still owns its slug,
  but `add_group/2` built its uniqueness probe from the ACTIVE groups only. It
  reported the slug free, the insert died on the constraint, and the admin saw
  "already exists" for a group no longer visible anywhere. The probe now covers
  every group regardless of status: the name yields `news-2`, and an explicitly
  typed slug that a trashed group holds is refused at the context layer instead
  of crashing into the index.

- **The group slug suffix nested instead of counting.** A third group named alike
  got `same-name-2-3` (and a fourth `same-name-2-3-4`) because the loop recursed
  on the already-suffixed slug. It also appended the suffix without regard for
  the length cap `validate_length(:slug, max: ...)` enforces. Now uses core's
  `Slug.ensure_unique/3`, which counts from the base and trims it to make room —
  the third is `same-name-3`.

- **A slug DERIVED from the group name skipped `valid_slug?/1`.** Only the
  explicitly-typed branch ran the check, so nothing validated what the generator
  itself produced. A disallowed derived slug is now suffixed past rather than
  rejecting an otherwise legitimate group name.

### Changed (internal)

- The group-create uniqueness probe is a single `select slug` query
  (`DBStorage.all_group_slugs/0`) instead of `list_groups/0`, which ran
  `StaleFixer.fix_stale_group/1` — a potential write — over every group.

- Retired the `:needs_unreleased_core` test exclusion. The two tests behind it
  (sibling-dialect locale acceptance, media-selector `lock_file_type`) pass
  against the released core, so the tag was silently skipping working coverage.
  1570 tests → 1575, none excluded.

## 0.5.1 - 2026-08-11

### Changed

- Dependency updates: `phoenix_kit` 2.2.0 and the transitive set it pulls
  (`phoenix` 1.8.10, `hackney` 4.7.3). No source changes in this package.

## 0.5.0 - 2026-08-10

### Changed

- **⚠️ Requires `phoenix_kit ~> 2.0`.** The core pin moved to `~> 2.0`, so this
  release no longer resolves against core 1.7.

  Core 2.0.0 squashes the migration chain into a single `V135` baseline and makes
  V135 the chain's floor: `mix ecto.migrate` now *refuses* on a database below it
  rather than migrating. Check `mix phoenix_kit.status` **before** upgrading. A
  host below V135 must install `phoenix_kit 1.7.236` — the migration bridge, the
  last release carrying the full pre-squash chain — migrate until the reported
  version is at least V135, and only then move to 2.0.

  This package does not call migration internals, so the change is the pin
  itself.

- Sibling pins raised in step, for the same resolution reason as the core pin:
  `phoenix_kit_ai` → `~> 0.18`, `phoenix_kit_comments` (test-only) → `~> 0.3`.
  Each of those is the first release of its package requiring core 2.0, so the
  old pins could only have resolved versions still requiring core 1.7.

### Added

- **Docs tab for the `phoenix_kit_projects` hub (PR #39).** Contributed through
  `phoenix_kit_project_extensions/0`, the duck-typed one-way discovery contract —
  no dependency on the projects package. Config-links one publishing group per
  project by slug (groups are slug-keyed throughout this package).

### Fixed

- **Cyrillic group names produced an empty slug (PR #39).** `PublishingGroup`
  built its slug with a local pipeline that deleted every non-ASCII character.
  Now calls core's `Slug.slugify/2` with `transliterate: true`, which romanizes.

## 0.4.7 - 2026-08-04

PR #38 — the public + admin language surfaces, sibling-dialect URLs, and a
concurrency-hardening pass — plus the post-merge review fixes. 0.4.6 was
tagged before this merge landed, so the whole wave ships here.

### Added
- **Sibling dialects of one base now have their own public URLs.**
  `LanguageHelpers.public_url_segment/1` gives a non-owner dialect its full
  lowercase code (`/en-gb/…`) while the base's owner dialect keeps the
  historical base segment (`/en/…`), so no existing URL changes. Routing,
  canonical redirects, the language switcher, feeds, and term archives all
  pin the segment through the same helper.
- **Cluster-wide listing-cache invalidation.** `ListingCache.CacheSync`, a
  supervised node-local subscriber, erases this node's `:persistent_term`
  listing entries when another node invalidates a group. `:persistent_term`
  is process-less, so a peer node's warm cache previously kept serving
  pre-mutation listings (rename/trash/delete, category changes) until an
  unrelated local mutation. Erase-only — the next read rebuilds lazily, so an
  invalidation can never start a cluster-wide regeneration storm.
- **Canonical-prefix 301s for feeds, search results, and term archives**,
  matching the plain listing. Feed redirects are strictly feed-to-feed.
- **Failure-side activity rows** for category create/update/delete/reorder,
  translation add/clear/delete, version create, and public comment create —
  every user-driven mutation now leaves a `db_pending` audit row when it
  fails. `ActivityLog.reason_string/1` keeps changesets (user free text) out
  of metadata.

### Changed
- **`delete_language/5` hard-deletes the content row** instead of setting
  `status: "archived"`. No read path ever filtered archived rows, so a
  "deleted" translation kept serving publicly, kept its `url_slug` claimed,
  stayed in `available_languages`, and `create_version_from` resurrected it
  as a draft in every new version. Versions remain the undo mechanism.
- **The primary language's content row can no longer be deleted** by
  `clear_translation/5` or `delete_language/5` — new
  `:cannot_delete_primary_language` error. It anchors publish validation, the
  post's `url_slug` identity, and the public primary URL. A legacy base-code
  row (`"en"` while primary is `"en-US"`) counts as primary; an enabled
  sibling (`"en-GB"`) does not.
- **Collaborative form keys are version-scoped** (`<group>:<uuid>:v<N>:<lang>`)
  and new-post keys are socket-scoped. Editors on v1 and v2 of the same
  language shared one lock/sync channel, and two admins composing new posts
  shared one lock.
- **Listing previews and feed item descriptions derive per-language.** The
  version-level `data["description"]` carries no language, so it showed one
  language's text under every language's title; it is now only the
  last-resort `og:description` default.
- **Presence metas carry `%{uuid, email}`, not the full `%User{}` struct**
  (`hashed_password` included — `redact:` only affects `Inspect`).
- Removed the unrouted all-groups overview template and the dead
  `dashboard_summary` assign, `build_summary/2`, and
  `PubSub.editor_presence_topic/1`.

### Fixed
- **StaleFixer could revert a concurrent publish.** The active-version
  pointer heal is now a compare-and-swap (`clear_active_version_if/2`) and
  the orphan demotion is conditional on the pointer still being NULL
  (`demote_version_if_orphaned/2`), with a fresh re-read between them.
- **Post saves take the post row lock** with an in-transaction version
  re-read, closing the save-vs-publish status TOCTOU and the lost updates
  parallel AI-translation jobs inflicted on `version.data` (tags and legacy
  promotions clobbering each other).
- **Group-settings saves take the group row lock** and re-merge against the
  fresh `data` — two concurrent saves used to read the same snapshot and the
  second silently reverted the first's setting keys.
- **Concurrent deletes could empty a version or a post.** Translation
  clear/delete and version delete now re-check "is this the last one" under
  the lock.
- **`name_i18n` merges per key.** The edit form only renders tabs for enabled
  languages, so a wholesale replace wiped the override of any language
  disabled after it was translated.
- **`:translation_deleted` now carries the version as a string**, matching
  `:translation_created` and the editor's `current_version` scope. An integer
  never compared equal, so the editor silently kept showing a language pill
  for a translation that no longer existed.
- **Sibling-language editors reload on shared version-field saves**, via a
  mirrored `:sibling_editor_saved` broadcast on the post's translations
  topic. Without it, a stale tab's next autosave reverted the sibling's
  categories and `published_at` (and so a timestamp post's public URL).
- **A never-edited V1 post no longer loses its featured image and
  description** on public surfaces — the mapper falls back to the legacy
  per-language `content.data` values until promotion-on-first-edit runs.
- **Untranslated stubs stop rendering as empty published pages.** "Add
  language" writes `{title: "Untitled", content: ""}` onto the active
  version, instantly public; those now read as a missing translation and go
  through the smart fallback, and they no longer produce Untitled listing
  cards.
- **A slug displaced by the collision self-healer joins
  `previous_url_slugs`**, so the established public URL 301s to the renamed
  one instead of being silently handed to the colliding post.
- **Date-count URL disambiguation is computed across all languages**
  (`Listing.group_date_counts/1`) — URL resolution is language-agnostic, so a
  language-filtered count emitted a date-only URL whose same-day sibling
  merely lacked the viewer's translation, resolving to a different post.
- **Public strings render in the right locale.** `Gettext.put_locale/2` is
  given the base code — catalogue directories are base-coded and gettext has
  no dialect fallback, so `"fr-FR"` matched nothing and every public string
  silently fell back to English. Comment-submission flashes set the locale
  too, and the notes section, `live` badge, and two admin page titles are now
  translatable.
- **Card excerpts are plain prose again**: PHK component markup is stripped
  before derivation (a truncated tag used to survive as escaped junk),
  `<style>`/`<script>` bodies are dropped rather than inlined as a wall of
  CSS, and HTML entities are decoded so `Fish & chips` stops reading
  `Fish &amp; chips`.
- **A malformed post UUID no longer crashes the LiveView** —
  `read_post_by_uuid/3` casts first and returns `{:error, :not_found}`.
  Crafted `switch_language` / `set_new_version_source` payloads and bare
  `/:group/edit` URLs are handled too.
- **PostShow live-updates again** (its `handle_info` head never matched the
  broadcast payload) and checks group membership, so one group's post can no
  longer render under another group's URL.
- **The admin dashboard stops multiplying its PubSub subscriptions.**
  `Phoenix.PubSub.subscribe/2` is not idempotent; every debounced refresh
  re-subscribed, delivering each post event N times.
- **AI source reads fail closed on a language mismatch** — the read falls
  back to another language when the requested row is missing, and translating
  that text labelled as the source language fanned wrong output out to every
  target.
- **The category `parent_uuid` FK is constrained in the changeset**, so a
  raced parent delete surfaces as a validation error rather than a 500.
- Editor and admin fixes: typing in the create-group custom-type box no
  longer wipes name/slug and flips the mode radio; a group-slug collision
  flashes instead of raising `CaseClauseError`; erasing a custom `url_slug`
  restores the default as the UI promises; publish failures name the real
  reason and unblock language/version switching; remote version deletion does
  a full editor transition (form, client content, URL); stuck translation
  locks self-release when Oban reports no active jobs; language pills open
  the version that actually holds the language; branching a version keeps the
  language pin and clearing a translation keeps the version pin.

## 0.4.6 - 2026-08-04

### Fixed
- **The `leaf` requirement no longer locks hosts out of the release.** 0.4.5
  declared `{:leaf, "~> 0.4.1"}`, which was written meaning "0.4.1 or later" but
  reads as `>= 0.4.1 and < 0.5.0`. phoenix_kit core declares `~> 0.3`, so a host
  resolving both got leaf 0.5.1 — and with 0.5.x excluded here, the resolver
  quietly settled on publishing **0.4.4**, silently withholding the entire 0.4.5
  wave. `mix deps.update` could not break the tie; the only escape was pinning
  leaf back to 0.4.x in the host's `mix.exs`, i.e. downgrading the editor.

  The requirement is now `~> 0.4.1 or ~> 0.5`. The 0.4.1 floor still stands (it
  is where inline suggestions and `:flush` arrived); only the accidental ceiling
  is gone. leaf 0.5 removed nothing this package calls — its attr set is a strict
  superset of 0.4.1's, and the message contract only gained `{:leaf_flushed, …}`.

  Hosts loading leaf's JS the documented way
  (`import "../../../deps/leaf/priv/static/assets/leaf.js"`) move to the 0.5
  bundle automatically. A **CDN pin or a vendored copy of `leaf.js` must be
  updated by hand** — 0.5 is a server↔client contract change, and a bundle left
  behind fails silently. leaf 0.5.1 logs a console warning when it detects this.

## 0.4.5 - 2026-08-01

PR #37 — the publishing wave (Leaf editor, per-version categories,
gallery/notes/audio/comments, RSS feeds, search, view counts and a security
pass), plus the post-merge review fixes. 0.4.4 shipped before any of this
landed, so this release carries the whole wave.

### Added
- **Categories** — hierarchical, per-group taxonomy (`Publishing.Categories`,
  `PublishingCategory`), filed **per version** in `version.data["category_uuids"]`
  so a reader on `?v=2` sees how v2 was filed. Admin tree at
  `/admin/publishing/categories/:group` with drag reorder, "Move to…"
  re-parenting (cycle-checked under a row lock) and a typeahead picker in the post
  editor. Public archives at `/<group>/category/<slug>`, parent archives including
  their children. Legacy post-level rows are drained on first cache regeneration.
- **Body hashtags as the tag system** — writers type `#elixir` inline and the
  version's tags derive from the prose on save; the separate tags field is gone.
  Code regions, headings, URL fragments and Markdown links are excluded by
  construction. Public tag archives at `/<group>/tag/<tag>`.
- **RSS 2.0 feeds** per group and per category/tag archive
  (`/<group>/feed.xml`), gated by `publishing_feeds_enabled`, with podcast-style
  `<enclosure>` when a post carries an audio version.
- **Public listing search** (`?q=`, plain GET, no JS) behind the group's
  `search_enabled` setting.
- **View counts** (`Publishing.Views`) — per-day rollups, bot-filtered and
  session-deduped, no reader PII. `views_enabled` / `show_view_counts`.
- **Comments** — guarded seam to the optional `phoenix_kit_comments` package:
  dead-view thread, honeypot + signed time-trap form, per-note threads.
- **`<Showcase>`, `<Gallery>`, `<Audio>` and `<Note>` components** — an
  edge-bled image band, a CSS-only image helix (no JS; degrades to a plain grid),
  inline audio, and author notes in footnote or slide-out-panel style.
- **Leaf visual editor** replaces the old Markdown editor, with `preserve_tags`
  wired to `Renderer.component_tags/0` so a WYSIWYG round trip can't flatten a
  component.
- **New group settings** — `listing_layout`, `notes_style`, `show_prev_next`,
  `show_categories`, `search_enabled`, `views_enabled`, `show_view_counts`,
  `comments_enabled`.

### Fixed
- **Scheduled posts went public at the wrong hour.** `post_date`/`post_time` are
  stamped and displayed on the site's `time_zone` wall clock, but the new
  release check compared them against UTC — so on a site west of UTC an embargoed
  post appeared *early* by the offset (and late on a site east of it). The offset
  now has one owner (`Constants.site_offset_seconds/0`), shared by the stamping
  path so the two clocks cannot drift, and the release check runs on the site
  clock. Only sites left at the `"0"` default were unaffected.
- **RSS `pubDate` / `lastBuildDate` were off by the site's UTC offset** — same
  root cause; the site-local instant is now converted back to UTC before it is
  stamped `+0000`.
- **A category-tree query fired on every keystroke in the post editor** — the
  picker is a stateful LiveComponent, whose `update/2` runs on every parent
  render. It now reuses the tree it holds and re-reads on search (where
  freshness is load-bearing) or a group change.
- **`Hashtags.suggest/3` returned lowercase tags** while documenting that it
  keeps the group's own spelling; it now does, and folds both sides before
  matching so the change can't cost a match.
- **`mix test` failed without a database** — the new `dispatch_e2e_test.exs`
  missed the `:integration` tag every other DB-backed test inherits from its
  case template.
- Removed two unreachable branches (`Hashtags.tag_counts/1`'s `%{posts: …}`
  clause, `Categories.update_category/3`'s bare `:error`).

### Changed
- `show_tags` (per-group setting and `PublishingGroup.show_tags?/1`) is
  **removed** — tags live in the prose now and the post-page chip row is gone.
  Existing groups keep the key in their `data` JSONB, unread.
- New error atoms registered with `Publishing.Errors` (`:params_not_applied`,
  `:category_cycle`, `:parent_not_found`, `:parent_wrong_group`,
  `:invalid_order`) so they render as sentences rather than
  "Unexpected error: …".
- `mix credo --strict` and `mix dialyzer` are green again (29 findings across
  the wave: aliasing, nesting depth, four complexity hotspots, the
  `PhoenixKitComments` optional-seam dialyzer ignore, and a `MapSet` opacity
  violation in the category tree walk). Behaviour-preserving throughout.

Full review: `dev_docs/pull_requests/2026/37-publishing-wave-leaf-categories-comments/CLAUDE_REVIEW.md`.

## 0.4.4 - 2026-07-25

Documentation-only release. No code changes — published so the new README
sections reach HexDocs.

### Added
- **README: "How Dispatch Works"** — documents that public routes are served by
  overriding the host router's `call/2` and rewriting `path_info` to an internal
  prefix, with the two consequences that surprise people: a host route whose first
  segment equals a group slug will never match (the rewrite precedes route
  matching, so declaration order in `router.ex` doesn't help; only `GET`/`HEAD` are
  rewritten), and `mix phx.routes` lists these under
  `__phoenix_kit_publishing_dispatch` rather than their public paths.
- **README: "Reserved Route Prefixes"** — documents
  `PhoenixKit.Module.reserved_route_prefixes/0` (`phoenix_kit` >= 1.7.170), how
  `RouterDispatch.known_group?/1` honours it even when a same-named group exists in
  publishing's own data, and the behaviour on older `phoenix_kit`. Includes a
  warning that reserving a prefix without shipping a renderer yields a 404, citing
  the `phoenix_kit_legal` 0.1.6 incident where reserving `"legal"` 404'd public
  legal pages on every host app until it was reverted in 0.1.7.

Both mechanisms previously existed only in source comments and moduledocs, which is
why that regression was diagnosed from a user bug report rather than from docs.

## 0.4.3 - 2026-07-22

PR #36 — sixteen-commit boss-directed batch: a public "Latest" post band,
four band styles (`classic`/`cover`/`cover_panel`/`minimal`/`top`) for both
Featured and Latest, hover-lift listing animations, an admin group-page
header/save overhaul, an admin post-status classification fix, a
per-language URL slug fix for listing links, and group-name AI translation.
Two review rounds ran pre-merge (a 4-agent quality sweep, then a 5-AI
adversarial panel); all confirmed findings were fixed and pinned with tests
before merge — see
`dev_docs/pull_requests/2026/36-public-side-batch-and-sweep/FOLLOW_UP.md`
for the full findings/outcomes table. This release re-verified the key
fixes against current code and re-ran the full gate before publishing; no
further changes were needed. Also bumps the `phoenix_kit` dependency pin to
1.7.208.

### Added
- **Latest post band** (`newest_enabled`/`newest_layout` group settings) —
  the chronologically newest post is pulled out of the grid into its own
  "Latest" band under any Featured band; a post that is both featured and
  newest stays in Featured, Latest takes the next-newest. Ties on the same
  effective date break on post UUID for deterministic ordering.
- **Band styles** (`featured_style`/`newest_style`, default `classic`,
  orthogonal to layout): `cover` (featured image as the card background
  under a gradient scrim, branded gradient fallback when no image),
  `cover_panel` (image with an opaque text panel), `minimal` (text-only
  accent-border), `top` (16:9 banner above the text).
- **Listing hover-lift animations** (`listing_animations` group setting,
  default on, motion-safe).
- **Group-name AI translation** — a second AI-translatable adapter
  (`publishing_group`) merges translated names into `data["name_i18n"]`
  under a row lock, with its own `publishing.group.updated` audit trail.
- **Admin group page** — header actions moved into the shared
  `admin_page_header` actions slot with a Settings link to the group
  editor; Save / Save-and-exit split on the group editor.

### Fixed
- **Admin post-status classification** — the admin group page now classifies
  each post by its live (active-version) state, the same rule the public
  listing uses, instead of the latest version's status; a published post
  with a newer draft revision no longer misfiles under Drafts. The visible
  publish date and per-language pills now read the same version-accurate
  data as the status badge.
- **Per-language listing links** — group listing links now use the
  requested language's own custom URL slug instead of the primary
  language's; the language switcher pins the exact-language slug so
  base-code resolution can no longer leak a sibling dialect's slug.
- Public post page: compact name-only back links (`show_top_back_link`,
  top and bottom), an empty toolbar row no longer renders when there are no
  tools, and group-wide `date_counts` now disambiguate timestamp URLs
  correctly on page 2+.

## 0.4.2 - 2026-07-21

PR #34 — public-side listing polish: a "Latest" post band, a top back-link
on post pages, and clickable post-card images, plus a group-wide date-count
fix and card-image a11y guard from the post-merge quorum-review follow-up.
Reviewed post-merge with no further fixes needed — see
`dev_docs/pull_requests/2026/34-newest-band-back-link-image-links/` for the
review.

### Added
- **Latest post band** — new `newest_enabled`/`newest_layout` group settings
  pull the chronologically newest post out of the grid into its own "Latest"
  band under any featured posts (`hero` or `card` layout, same vocabulary as
  `featured_layout`). A post that is both featured and newest stays in the
  Featured band; Latest takes the next-newest.
- **Top back link** — new `show_top_back_link` group setting (default on)
  renders a subtle "Back to <group>" link at the top of post pages, mirroring
  the existing footer button, for readers who land mid-archive.
- **Clickable card images** — new `listing_image_links` group setting
  (default on) makes a post card's image click through to the post, same as
  the title; the image link is `aria-hidden`/`tabindex="-1"` since the title
  link is the accessible route to the same destination.

### Fixed
- Group listing `date_counts` (used to decide whether a post's URL needs a
  time segment to disambiguate same-day posts) are now computed over the
  full group, not just the visible page — a page-2 render could previously
  undercount a date shared with a post pinned into the Featured/Latest band
  or sitting on a different page, producing an ambiguous URL.
- `assign_group_display_config/2` no longer flips a stored `false` back to
  a default-`true` setting (was using `||`, which can't represent an
  explicit `false`); affects `show_top_back_link` and any future
  default-on post-display setting.

## 0.4.1 - 2026-07-20

PR #33 — guard the `phoenix_kit_og` refine seam against crashes and document
Phase 2 (the OG-image plugin extension point), plus a post-merge review fix.
See `dev_docs/pull_requests/2026/33-og-seam-rescue-and-docs/` for the review.

### Fixed
- `maybe_refine_og_with_module/4` now rescues around the optional
  `phoenix_kit_og` plugin's `refine_og/4` call — a raising plugin previously
  crashed every public post-page render; it now falls back to the per-post
  override/default OG map.
- Removed a stale, unused `mix.lock` entry (`beamlab_ex_aws_sqs`, orphaned by
  an earlier rename to `ex_aws_sqs`) that was failing `mix deps.unlock
  --check-unused` in the release gate.

### Added
- Regression test (`test/phoenix_kit_publishing/web/controller/og_refine_crash_test.exs`)
  covering the crash-guard end-to-end, plus a `PhoenixKitOG` test stub.
- `AGENTS.md` now documents the three-layer OG precedence (derived default →
  per-post override → `phoenix_kit_og` plugin) and how `build_og_data/4`
  resolves it.

## 0.4.0 - 2026-07-17

PR #32 — public-side publishing: featured posts, timeline/headings scroll
rails, per-group display settings, and a translatable group name. Written
without access to the quality-sweep playbook or a runnable test environment;
this release also folds in a full post-merge multi-AI quorum review (Codex,
Kimi, Grok, ZAI, Vibe) plus a 4-agent playbook triage pass, with every
confirmed finding fixed before publishing. See
`dev_docs/pull_requests/2026/32-public-side-display-settings/` for the full
review and fix log.

### Added
- **Featured posts** — an editor checkbox flags a post as featured; the
  public listing renders a hero + secondary featured band ahead of the
  regular grid, each card carrying `data-post-date` (mirrors
  `Listing.listing_sort_key/1`) so the timeline rail stays in sync.
- **Per-group display settings** (`GroupSettings`) — post count visibility
  (off by default), timeline/headings scroll rails, scrollbar styling,
  breadcrumbs, sort order, reading time, card width, date position, and a
  reading-progress bar, all configurable per group with governed string-keyed
  persistence.
- **Translatable group name** (`name_i18n`) — an override per language,
  capped at the primary-name length limit, resolved via
  `translated_group_name/2` everywhere the name surfaces: listing
  h1/title/breadcrumb, `og:title`, the post-page breadcrumb and "Back to …"
  footer, and the all-groups overview cards.
- 33 new tests covering every setting's public-render toggle, settings/
  `name_i18n` persistence (including crash-guard, truncation, invalid-enum,
  atom-key round-trip), and the edit/editor LiveView save paths.

### Fixed (post-merge quorum review)
- `GroupSettings.validate_params/1` normalized atom-keyed settings but kept
  the atom key, so `update_group/3` (string-keyed) silently persisted
  nothing on the documented AI/script path — settings now normalize to their
  canonical string key.
- `merge_name_i18n/2` called `to_string/1` on override values — a nested map
  (crafted params or a programmatic caller) raised `Protocol.UndefinedError`
  and crashed the edit LiveView; non-binary overrides are now dropped
  instead of raising.
- Grid cards preferred `metadata.published_at` over the effective post date
  used for sorting, so the timeline rail could disagree with the visible
  order — both now read a shared `effective_post_date/1` helper.
- The editor's hidden `featured=false` input stayed enabled while its
  checkbox was disabled, so a still-enabled sibling control could clobber
  the flag — now disabled in lockstep (defense-in-depth; pinned by test).
- `name_i18n` overrides bypassed the 255-char primary-name limit.
- `reading_time_label/1` used `gettext` with `%{count}`, which isn't
  pluralizable — switched to `ngettext`.
- Timeline-rail month labels and both rails' aria-labels were hardcoded
  English inside static JS on otherwise fully-localized public pages — now
  localized via `data-months`/`data-label` on the config elements.
- `assign_scroll_config/2` (renamed `assign_group_display_config/2`)
  re-fetched the group a second time per request and redeclared setting
  defaults as literals instead of reading `Constants`.
- Spec-parity and `default_config/0` tests compared against a hardcoded key
  list instead of the real write path (`Groups.config_setting_keys/0`),
  which had gone drift-blind and was missing `show_post_count`.
- Featured vs. grid card markup was near-duplicated in `html.ex` — unified
  into one `listing_post_card/1` component.
- `Groups.update_group/3` and the edit LiveView both broadcast
  `{:group_updated, …}` on save — the LiveView's duplicate removed.
- `translated_group_name/2` was missing a `@spec`.
- 57 admin/public strings per locale were never extracted (written on a
  server without a gettext-capable environment) — all five catalogs
  re-extracted, merged, and translated (en identity, et/fr/it/ru filled).

## 0.3.0 - 2026-07-04

Publishing's admin/editor UI strings now translate — previously every
`gettext()` call here routed through core's `PhoenixKitWeb.Gettext`, but
`mix gettext.extract` only walks a project's own `lib/`, so none of this
module's ~390 strings were ever extracted into any catalog, in any locale.
The whole admin UI silently rendered in English regardless of locale. Also
picks up the `phoenix_kit_og` `PhoenixKitOg` → `PhoenixKitOG` rename.

### Added
- **Own `PhoenixKitPublishing.Gettext` backend** (`priv/gettext/`), following
  the per-module i18n pattern `phoenix_kit_ecommerce` already uses. All 456
  msgids extracted and translated into English, Russian, Italian, French,
  and Estonian, plurals included with correct per-locale plural-category
  counts (Russian's 3 forms vs. everyone else's 2). Sidebar tab labels
  (`admin_tabs/0`, `settings_tabs/0`) now carry `gettext_backend:`; the
  public-content locale setter syncs both this module's backend and core's,
  so post pages translate too, not just the admin panel.

### Fixed
- Updated the guarded `phoenix_kit_og` integration seam
  (`controller.ex`/`editor.ex`/`.dialyzer_ignore.exs`) for the sibling
  plugin's `PhoenixKitOg` → `PhoenixKitOG` module rename.

## 0.2.3 - 2026-07-03

PRs #27–#29 — a `phoenix_kit_og` integration seam (per-post OG-image template
wiring, editor OG-override panel), a lower SEO-friendly auto-slug cap, a
missing `:url_path` assign that broke canonical URLs on public controller
pages, and route-prefix collisions with other modules' reserved routes. Plus
a post-merge review pass. Built against `phoenix_kit ~> 1.7.170`.

### Added
- **`phoenix_kit_og` template-wiring seam** — `Publishing.og_variables/0` +
  `og_resolve/2` expose post title/description/URL/featured image/group
  name/group slug/first-words/published-date for a future OG-image plugin
  to bind to template slots. A per-language OG override
  (title/description/image) is editable from the editor's new "Social /
  OpenGraph" panel and layered into the existing `og:*` meta tags
  (module override → per-post override → derived default). No-op until
  `phoenix_kit_og` is installed.
- `og:image:width` / `og:image:height` / `og:image:type` meta tags when the
  featured (or overridden) image's dimensions are available.

### Changed
- **Auto-generated slug cap lowered 200 → 60 chars** (SEO guidance —
  Ahrefs/Moz/Yoast/Semrush converge on 50–75). Applies only to slugs derived
  from titles / AI translation / transliteration; a human-typed slug is
  still bounded by the 500-char save limit.

### Fixed
- **Public controller pages now assign `:url_path`** so host root layouts
  building canonical/`og:url`/hreflang tags from it don't fall back to `"/"`
  on every publishing-served page (this dropped `/legal/*`-style pages from
  Google's index as canonical duplicates on at least one production site).
- **A group slug that collides with another module's reserved top-level
  route is no longer claimed by the group-dispatch catch-all**, even when a
  same-named group genuinely exists in publishing's own data — closes a hole
  where e.g. a `phoenix_kit_legal`-reserved `"legal"` path could be hijacked
  by publishing's generic post view instead of the owning module's page.
- **Three `og_resolve/2` variables that were silently dead** (`post_url`,
  `post_group_name`, `post_group_slug` always resolved to `nil` — the
  metadata keys they read don't exist on the post map) — found and fixed in
  post-merge review, before anything depended on them.
- `credo --strict` violation in the new OG-image-metadata code
  (unaliased nested module reference).
- `mix dialyzer` was failing outright on this branch (the optional
  `PhoenixKitOg` calls plus two dead-code branches in the new OG-image
  logic). Added `.dialyzer_ignore.exs` for the optional-module warnings
  (matching the pattern already used by sibling `phoenix_kit_*` repos) and
  removed the unreachable branches.

## 0.2.2 - 2026-06-19

Migrates markdown rendering from **Earmark → MDEx (comrak)**. Earmark is retired/unmaintained on Hex, so `mix hex.audit` (part of `precommit`) now reports **no retired packages**. MDEx is already pulled in by `phoenix_kit` core, so this adds no new native footprint. No public API change — `Renderer.render_markdown/1` keeps the same contract; rendered HTML is equivalent (the markdown→HTML output differs only cosmetically: whitespace, `<img />` self-closing, entity normalization).

### Changed
- **`Renderer` now renders markdown with MDEx** (`render: [unsafe: true]`, smart punctuation, GFM tables/strikethrough/autolinks/task lists). The GFM `tagfilter` extension is intentionally left off to preserve the documented admin trust boundary (a pasted `<script>` still renders live).
- **Code-fence handling is simpler and safer.** comrak always HTML-escapes fenced/inline code content, so the plain path no longer pre-escapes; a raw `<script>` inside a ```fence``` still renders as literal text. The mixed (component) path masks only the `<` of components shown literally inside code so the component scanner skips them, then restores it before MDEx (which escapes it) — replacing the old entity pre-escaping that MDEx would double-escape.
- **Render cache version bumped `v4 → v5`** so Earmark-rendered entries are dropped and re-rendered with MDEx instead of served stale.
- Dependency: dropped `{:earmark, "~> 1.4"}`, added `{:mdex, "~> 0.13"}`.

### Fixed
- Test harness no longer crashes when `psql` is absent — it now degrades to "integration tests excluded" so the Level 1 (pure) suite still runs.

## 0.2.1 - 2026-06-18

PR #26 — rewires the post editor onto the core `MarkdownEditor` hook so it renders **zero inline `<script>` and zero `onclick`** (CSP-safe and navigation-safe), plus a post-merge review pass. No public API breaks. Built against `phoenix_kit ~> 1.7.162` / `phoenix_kit_ai ~> 0.9` (existing constraints unchanged; the editor-hook and smart-default behaviors light up on those releases and degrade gracefully on older ones).

### Changed
- **Editor media insertion flows through the core `MarkdownEditor`** — images via `:insert_at_cursor` and video via the `:prompt_insert` action — so insertion no longer needs a module-owned inline `<script>` and survives LiveView navigation (image insert previously required a manual page refresh).
- **Unsaved-changes confirmation is a server-rendered modal** instead of a JS `confirm()` (which broke under CSP / on navigation).
- **The AI-translation modal pre-selects the endpoint** from core's smart default (last-used from history, else a non-reasoning chat endpoint) and **auto-closes on a successful translation**, so you no longer re-pick the endpoint or close the modal by hand.
- The auto-generated slug renders straight from the form assign, dropping the dead `update-slug` push and `Forms.push_slug_events/2`.

### Fixed
- **Video toolbar inserts the renderer-supported `<Video url="…">` component** instead of `![Video](url)` markdown, which the renderer turned into a broken `<img>`. Now matches the image-insert path and the `insert_component`/`insert_video_component` handlers.
- Reformatted `editor_forms_test.exs` (stray trailing blank line left by the `push_slug_events/2` test removal).

## 0.2.0 - 2026-06-11

PR #25 — a full-module adversarial audit: **9 High / 16 Medium / 12 Low** findings fixed across public routing, the listing cache, publishing atomicity, the editor, and markdown rendering, each pinned by a regression test. Plus a post-audit fix to listing-cache invalidation. No public API breaks; the minor bump reflects the breadth of behavioral hardening (redirects, slug-collision precedence, cache/clustering semantics). Built against `phoenix_kit ~> 1.7.144`.

### Fixed

**High**
- **301 redirects from renamed posts now fire** — `previous_url_slugs` are actually persisted, so an old URL redirects to the current one instead of 404ing.
- **Router host-route hijack closed** — segment-0 is only treated as a locale when it's an enabled/resolvable language, and a `GET`/`HEAD` method gate stops the publishing router from shadowing a host app's `POST`/form/webhook routes on the same path.
- **Two infinite-redirect loops closed** (canonical-language ping-pong and a future-dated-timestamp fallback loop).
- **Render cache is supervised** — started in the supervision tree instead of being born in a transient request process.
- **Spectator/read-only write guards** on every mutating editor event; editor reloads are pinned to the version being edited.
- **Public version dropdown restored.**

**Medium**
- **Publishing is atomic** and `StaleFixer` heals orphaned published versions — closes the "admin shows published / public 404s" split.
- **Transactional post updates and blank-version creation** (content-wipe + version promotion can no longer half-apply).
- **Timestamp-collision retry** matches by constraint name (won't swallow a slug-uniqueness violation); **trashed timestamp slots** are counted for availability so the retry converges.
- **Cross-group UUID access rejected** — a post UUID from another group returns not-found.
- **Clustering**: cross-node cache invalidation and remote-pid-safe presence checks.
- **Supervised lock table** + crash-proof regeneration guard (a vanished ETS table can't 500 a read).
- **Empty / featured-image-only posts are trashed, not hard-deleted**, with ActivityLog entries.
- **Markdown safety**: code-region integrity, multi-line `<Image>` detection, and consistent HTML escaping across paths.
- **url_slug collisions**: the incumbent post wins and the loser is auto-renamed; claiming another post's previous slug is blocked; the editor shows an explain-and-link conflict modal instead of silently clearing.
- **Admin-insight cache consistency** and **stale translation-lock** clearing.

**Low**
- `switch_version` crash on a junk param; preview save-failure handling; unpublish pre-lock re-read; transactional blank version; timestamp posts stamped in the **site time zone**; group-rename cache invalidation; whole-cache erase on memory-cache disable; double-backtick code spans masked; unresolved `{{placeholder}}` preserved; token-scoped lock release; narrowed update-error rescue; folded the listing-cache timestamps into one term to cut `:persistent_term` churn; title `phx-debounce`; canonical/302 redirects preserve the query string; reserved route words rejected as post/group slugs.

**Post-audit (listing-cache invalidation storm)**
- The `:cache_changed` LiveView handler no longer calls `regenerate/1`, which re-broadcast `:cache_changed` and — because the view subscribes to its own group's cache topic — looped into a self-sustaining, cluster-wide regeneration storm. The handler now **invalidates** the node-local term; the next public read rebuilds it fresh and **silently**. Mutation sites are the only `:cache_changed` announcers; read-miss repopulation is silent. This also removes a stale-hit window and a redundant per-event DB read, and erases stale terms on every node regardless of whether an admin view is mounted.

### Removed
- Dead per-post SEO/OpenGraph override scaffolding, and the `<Hero>` / `<Page>` components (resolved to core modules that were deleted with the Pages module).

### Changed
- Built against `phoenix_kit ~> 1.7.144` (`leaf` 0.2.23 transitively); the declared floor stays `~> 1.7.132`.
- `humanize_field/1` keeps acronyms uppercased ("URL slug", "SEO title"); the slug-truncation warning persists while the title stays over the URL cap.

## 0.1.16 - 2026-06-10

PR #24 — editor & public-rendering sweep: stable inline images, legacy image-URL healing at render, automatic in-page OpenGraph, descriptive error flashes, and slug-cap safety. Plus a post-merge crash fix. Built against `phoenix_kit ~> 1.7.138` and `phoenix_live_view 1.2`.

### Added
- **Automatic in-page OpenGraph + Twitter Card tags** on public listing + post pages (`publishing_render_og_tags`, default on) so social previews work with zero host `<head>` setup; a Settings toggle disables the in-page copy when the host renders the forwarded `:og` assign itself. The `:og` builder is hardened — relative SEO images normalize to absolute (no more `https://hostimages/...`), and `og:locale` is emitted in OpenGraph's `language_TERRITORY` form.
- **Auto-slug truncation warning** — a non-blocking flash when an automatic slug is shortened to fit the cap (e.g. a long Cyrillic title that transliteration expands, `щ → shch`), transition-gated so live typing past the cap doesn't spam it.

### Changed
- **Inline post images insert as `<Image file_uuid="…"/>` components**, not a frozen signed URL — resolved to a URL at render time, so they survive `url_prefix` changes and `secret_key_base` rotation (the same late resolution the featured image already used). Alt text derives from the file's original name. Drops the client-side `eval()` used for image insertion in favour of a typed `phx:insert-media` event.
- **Editor & admin error flashes are descriptive** — generic catch-alls now route through `Publishing.Errors` (e.g. "Couldn't save this post. Database update failed.") instead of flat "Failed to …" strings, including an `%Ecto.Changeset{}` clause that renders a humanized, capped field summary.
- **The auto-generated slug cap is derived from the save limit** — `min(SEO 200, Constants.max_slug_length)`, so a generated slug provably can't exceed what save accepts.
- Bumped dependencies: `phoenix_kit` 1.7.138, `phoenix_live_view` 1.2, `phoenix_kit_ai` 0.8, `phoenix` 1.8.8, `leaf` 0.2.23. Added `hex.audit` to `mix precommit`.

### Fixed
- **Legacy signed-file image URLs heal at render time** — posts authored before the `<Image>` change stored a fully-resolved `/<old-prefix>/file/…` URL that 404s after a prefix change or secret rotation. The renderer recovers the UUID + variant and re-signs against the current prefix/secret — no data migration, idempotent for current output, external/protocol-relative URLs untouched. The render cache key is now prefix- and secret-aware (bumped to `v3`).
- **`Errors.message/1` no longer crashes the flash** on a changeset whose error opt carries a list value (e.g. an inclusion/subset `enum`): `to_string/1` raises `ArgumentError` there, which is now caught alongside the existing tuple/`Protocol.UndefinedError` case.

## 0.1.15 - 2026-06-08

PR #23 — AI translation moves onto the shared `phoenix_kit_ai` pipeline, version-scoped translation, and editor fixes. Requires `phoenix_kit_ai ~> 0.4`.

### Changed
- **AI translation now runs on the `phoenix_kit_ai` plugin** (bumped to `~> 0.4`). The adapter, translation manager, and editor translation flow are rewired from core's `PhoenixKit.Modules.AI.*` to `PhoenixKitAI.*`. The adapter is duck-typed via `ai_translatables/0` and discovered by `PhoenixKitAI.Translatables`.
- **Translation targets the version the editor is on** (e.g. a draft), not always the active one — `resource_scope` threads through dedup, broadcasts, and `fetch/3` (F1). Default endpoint/prompt resolution is unified (F3), with a regenerate affordance for stale default prompts (F2).
- Standardized on the lowercase `"title"`/`"content"` field convention (matching catalogue/projects).

### Added
- Env-gated `pk_dep/3` path override in `mix.exs`: build/test against a local `phoenix_kit*` checkout via `<APP>_PATH` (e.g. `PHOENIX_KIT_PATH=../phoenix_kit mix test`). Unset = the published pin, so `mix deps.get` / `mix hex.publish` / CI resolve exactly as before.

### Fixed
- **Field-case regression**: capitalized `{{Title}}` placeholders rendered literally and the model hallucinated; now resolved by the lowercase field convention.
- **Duplicate-slug error** names the offending slug and notes uniqueness is within the group, across the create / in-place-update / version paths.
- **AI-translation source warning** distinguishes *nothing* / *only-title* / *only-content* instead of a blanket "source content is empty".
- **Translation modal** gained a reasoning-model hint under the endpoint selector and a clearer "runs in the background, you can keep editing or leave" line (parity with catalogue/projects).

## 0.1.14 - 2026-06-07

PR #21 + PR #22 — editor UX, configurable slug style, and parallel AI translation (one Oban job per language via the shared translation pipeline), plus a post-merge review sweep. Requires `phoenix_kit ~> 1.7.132`.

### Added
- **Configurable slug style** (`publishing_slug_style` setting + Settings dropdown). One style-aware `SlugHelpers.slugify/2` that every slug engine routes through: `transliterate` (default — Cyrillic → Latin, `Привет мир` → `privet-mir`), `unicode` (keep letters/numbers from any script, `привет-мир`), and `ascii` (legacy strip). Non-Latin titles no longer collapse to "untitled". Slugs are capped at 200 chars on a hyphen boundary.
- **`PhoenixKitPublishing.AITranslatable`** — adapter onto PhoenixKitAI's generic AI-translation pipeline (`PhoenixKitAI.{Translations,TranslateWorker}`), registered via `ai_translatables/0`. The per-language `url_slug` is generated locally from the translated title (honoring the slug style, never trusting an AI-returned slug) with a group+language uniqueness guard that omits the slug on conflict.
- Editor UX: full-width layout matching the catalogue, aligned header rows, the public URL shown under the action buttons on published posts, and the re-enabled per-language URL Slug field with live preview.

### Changed
- **AI translation now runs one Oban job per target language** (`PhoenixKitAI.Translations.enqueue_all_missing/2`) instead of translating every language sequentially in a single job — wall-clock drops from the sum of all languages to roughly the slowest one. The programmatic `translate_post_to_all_languages/3` routes through the same pipeline.
- `ai_translation_available?/0`, `list_ai_endpoints/0`, and `list_ai_prompts/0` delegate to `PhoenixKitAI.Translations` instead of re-deriving the `{uuid, name}` shape a third time (PR #21). Publishing keeps its own default endpoint/prompt resolution and its `translate-publishing-posts` prompt.
- The `url_slug` uniqueness check now excludes the current post **in SQL**.
- Added/updated the `phoenix_kit_ai` dependency for the generic AI-translation pipeline this module plugs into.

### Fixed
- **Translation source is always the primary language**, never the language the editor happens to be viewing — "translate this language" on a non-primary page no longer enqueues a language into itself, and "translate all/missing" no longer sources from a translation. Covers the `source_content_blank?/1` blank-source confirmation warning.
- **Read/write version pinning** in the translation adapter — a published-v1 + draft-v2 post no longer reads one version and writes the new language row onto another.
- The `url_slug` input gained `maxlength="200"` and a style-aware HTML5 `pattern`, so a valid Unicode slug isn't rejected client-side under the `unicode` style.
- The in-flight translation query references the core worker module instead of a hardcoded string, and a dead `|| %{}` guard on the always-a-map `post.metadata` was removed (Dialyzer).

### Removed
- The legacy `Workers.TranslatePostWorker` and its tests — superseded by the `AITranslatable` adapter + PhoenixKitAI pipeline (net −1.3k LOC).

## 0.1.13 - 2026-05-22

PR #20 — restore a defensive non-binary fallback in `TranslatePostWorker.parse_translated_response/1`, plus a follow-up that tightens the log-safe type descriptor.

### Fixed
- `TranslatePostWorker.parse_translated_response/1` no longer raises `FunctionClauseError` on non-binary input. After PR #19 delegated parsing to core's `Translation.parse_response/2` (guarded by `is_binary/1`), the `def`-public function could crash when handed `nil` / atom / number / map by a test or external caller — and `AI.extract_content/1` can itself surface `{:ok, nil}` when a provider returns a null `content`. A guarded `when is_binary(response)` clause now owns the parse path; a catch-all clause fails closed with the empty-tuple shape `{"", nil, ""}` and emits a `Logger.warning` so a production occurrence (which would persist a blank translation row) is operator-visible.
- The `describe_type/1` log helper reports only a value's type/shape — never its contents — to avoid leaking PII / API keys from pathological inputs, and uses a `proper_list?/1` guard so it doesn't itself crash on improper lists (`length/1` raises `ArgumentError` on `[:a | :b]`).

### Changed
- `describe_type/1` now uses a literal `nil` head instead of an `is_nil/1` guard, and gained an `is_bitstring/1` clause so a non-byte-aligned bitstring (e.g. `<<1::3>>`, which is not an `is_binary/1` match) logs as `bitstring` rather than `unknown`.
- Locked transitive dependencies: `etcher 0.4.8`, `fresco 0.5.5`, `ex_doc 0.40.3`.

## 0.1.12 - 2026-05-21

PR #19 — unify the translation-response parser with core (paired with `phoenix_kit 1.7.117`).

### Changed
- `TranslatePostWorker.parse_translated_response/1` now delegates to the shared `Translation.parse_response/2` helper (the canonical `---FIELD---` parser shared with `phoenix_kit_projects`) instead of a hand-rolled chained-regex matcher. It tries `["title", "slug", "content"]` first, retries with `["title", "content"]` on missing fields, and falls back to the publishing-specific `parse_markdown_response/1` salvage when no markers are present. The AI call sites, `extract_content/1`, and `sanitize_slug/1` are untouched.
- Bumped the `phoenix_kit` dependency floor to `~> 1.7.117`, which is where the shared translation parser became available; the lock also picks up `etcher 0.4.6`, `fresco 0.5.4`, and `req 0.5.18`.

### Fixed
- Translation responses with `---FIELD---` markers in any order, or with lower/mixed-case marker names, now parse correctly instead of falling through to the bare-markdown salvage path. Covered by new regression tests for marker order-independence, case-insensitive markers, and the TITLE-only fallback.

## 0.1.11 - 2026-05-19

PR #18 — delegate the `default_language_no_prefix` toggle to the site-wide core setting (paired with `phoenix_kit 1.7.115`).

### Changed
- `LanguageHelpers.default_language_no_prefix?/0` now delegates to `PhoenixKit.Modules.Languages.default_language_no_prefix?/0` instead of reading the legacy `publishing_default_language_no_prefix` setting key directly. All consumers (the six `Web.HTML` URL builders, the canonical-redirect controller, and the `Publishing.default_language_no_prefix?/0` / `use_language_prefix?/1` facade) keep the same signature and behavior.
- `/admin/settings/publishing` — the "Default Language Without Prefix" toggle is replaced with a read-only status row and a "Manage" link to `/admin/settings/languages`, which now owns the setting. Removes the dual-write risk where the publishing-side write could desync from the core-side read mid-deploy.
- Bumped `phoenix_kit` to `1.7.115`, which ships `Modules.Languages.default_language_no_prefix?/0` and the `Languages.migrate_legacy/0` backfill (run by `ModuleRegistry` at boot) that copies the legacy `publishing_default_language_no_prefix` value into the new core key, so existing sites keep their explicit choice without admin action.

### Removed
- `@default_language_no_prefix_key` constant and the `toggle_default_language_no_prefix` LiveView event on `Web.Settings` — the setting is no longer publishing-owned.

## 0.1.10 - 2026-05-19

Maintenance release — LiveView callback annotations and dependency bumps.

### Changed
- Added `@impl true` annotations to the `Web.Settings` LiveView callbacks (`mount/3`, `handle_params/3`, `terminate/2`, `handle_event/3`, `handle_info/2`, `render/1`) so the compiler verifies them against the `Phoenix.LiveView` behaviour.
- Bumped dependencies: `ecto` `3.13.6` → `3.14.0`, `ecto_sql` `3.13.5` → `3.14.0`, `fresco` `0.5.0` → `0.5.2`.

## 0.1.9 - 2026-05-19

PR #16 — Phase 2 quality sweep (URL-slug correctness, DoS guards, race fixes, archive semantics, host boundaries) + post-merge review fixes + the `phoenix_kit 1.7.114` upgrade.

### Fixed
- **`Ecto.MultipleResultsError` on URL-slug post lookups.** Posts that accumulated several versions sharing identical content fields crashed `repo().one()`. URL-slug resolution is now scoped to the post's active version (public path) with a deterministic tie-break.
- **Two DoS vectors closed.** (1) The PHK page-builder XML parser used `String.to_atom/1` on admin-supplied tag names — arbitrary tags could exhaust the finite BEAM atom table and crash the VM. It now uses `String.to_existing_atom/1`, routing unknown tags to `:unknown`. (2) `ListingCache` minted a never-GC'd `:persistent_term` entry for every unknown URL segment treated as a group slug; it now verifies the group exists before writing (each write also triggers a global GC pass — a flood of bad requests was a DoS on top of the leak).
- **Language-switch redirect loop on a trailing `?`.** `build_public_path/2` encoded an empty query map to `"foo?"`, which never equals the canonical `"foo"`, so the 301 looped to itself. Empty params now produce no `?`.
- **Public URLs broke under a non-root workspace prefix.** `RouterDispatch` gained `maybe_rewrite/2`, which strips/re-prepends the host's `url_prefix` so dispatch works when PhoenixKit is mounted under e.g. `/phoenix_kit`.
- **Publish/unpublish races.** Both `do_publish_version/4` and `do_unpublish_post/3` now take a `SELECT … FOR UPDATE` lock on the post row (shared `lock_post!/2` helper) so concurrent publishes/unpublishes can't interleave into a stale `active_version_uuid`. Timestamp-mode `create_post` retries the whole transaction on a `(group_uuid, post_date, post_time)` unique-constraint violation instead of failing.
- **`find_by_previous_url_slug/3` surfaced unpublished posts** — a public 301 redirect could resolve onto a never-published post that then 404s. Now scoped to the active version only.
- **`clear_translation` editor event was unguarded** — a spectator/locked-out viewer could hard-delete a translation row by sending the event directly over the socket. Now gated like every other destructive editor event.

### Added
- **`find_by_url_slug_any_version/3`** (`Posts` / `DBStorage`) — internal lookup that surfaces unpublished drafts, for the stale-language self-healing flow and slug-uniqueness checks. The public `find_by_url_slug/3` stays published-only.
- **`unpublish_post` `:target_status` option** — the "Archived" UI action now persists `status: "archived"` on the version row instead of silently reverting to `"draft"`.
- `terminate/2` on the `Index`, `PostShow`, and `Settings` LiveViews for subscribe/unsubscribe symmetry.
- i18n sweep — previously-hardcoded UI strings on the public listing/post pages and editor now flow through `gettext`/`ngettext`.

### Changed
- **URL-slug lookup split** into a public, published-only path and an internal any-version path; collisions on the public path self-heal by auto-suffixing the loser's `url_slug`.
- **base→dialect resolution consolidated** — three near-identical helpers in `Posts`, `Web.Controller.Language`, and `StaleFixer` collapse into `LanguageHelpers.resolve_dialect_for_base/3` with explicit `:prefer` / `:exclude` options.
- The admin "Edit Post" link now carries the current public-side language via `?lang=` so the editor opens in the language the reader was viewing.
- Narrowed `rescue` clauses in `Publishing.dashboard_tabs`, `load_publishing_groups_for_tabs`, and `Web.Preview` to catch only expected DB/render exceptions — genuine programmer errors bubble up again instead of being masked.
- `clear_translation/4` writes an `ActivityLog` audit entry, matching `delete_language`.
- Bumped `phoenix_kit` to `~> 1.7.114`, which adds the generic `:module_assigns` attr on `LayoutWrapper.app_layout/1`; `Web.HTML` forwards `phoenix_kit_publishing_translations` and `og` to the host layout through it.
- `create_post_with_timestamp_retry` takes a single context map instead of nine positional arguments.

### Docs
- `dev_docs/pull_requests/2026/16-phase-2-quality-sweep/` — `CLAUDE_REVIEW.md` (post-merge review) and `FOLLOW_UP.md` (findings triage + `mix precommit` restoration after the upgrade).

## 0.1.8 - 2026-05-09

PR #15 — host-integration hooks for the language switcher + post-merge boundary normalisation.

### Added
- **`:phoenix_kit_publishing_translations` conn assign** — the public API contract for host-app switchers. Set on listing and post responses (regardless of the in-page-switcher toggle) as a list of maps with exactly five fields: `%{code, name, flag, url, current}`. Lets host root layouts and custom switchers render publishing's per-translation URLs directly — important for groups with per-language URL slugs where a generic locale-rewrite produces wrong hrefs.
- **`publishing_show_language_switcher` setting** (default `true`) — gates the in-page switcher on listing + post pages. Hosts that already render a switcher in their header flip it to `false` in `/admin/settings/publishing` to suppress duplicate UI. Per-translation URLs stay exposed regardless.
- Settings UI gains an "In-Page Language Switcher" toggle mirroring the existing `publishing_default_language_no_prefix` shape.

### Changed
- `Web.Controller.assign_publishing_translations/2` normalises the public assign at the boundary, stripping internal-only fields (`display_code`, and on post routes `enabled`/`known`) so external consumers get a uniform 5-field shape on both listing and post routes. Internal `:translations` assign is unchanged.
- `Web.HTML` listing and post templates gate the in-page switcher on `assigns[:show_language_switcher] != false` — defaults to rendering when the assign is absent, preserving historical behaviour for hosts that haven't threaded the assign through.
- Bumped transitive deps in `mix.lock`: db_connection 2.10.0 → 2.10.1, decimal 2.3.0 → 3.1.0, ex_doc 0.40.1 → 0.40.2, leaf 0.2.12 → 0.2.13, makeup_erlang 1.0.3 → 1.1.0, mint 1.7.1 → 1.8.0.

### Docs
- AGENTS.md gains a "Language switcher integration" section documenting the three integration points (the toggle, the conn assign, and core's matching `<.language_switcher_dropdown>` `:per_translation_urls` attr) + a row in the Settings Keys table.
- `dev_docs/pull_requests/2026/15-language-switcher-host-integration/CLAUDE_REVIEW.md` — post-merge review.

## 0.1.7 - 2026-05-05

PR #13 — fix issue #11 (editor opens blank for `?lang=<base>` when only a non-default dialect is enabled) + PR-12 close-out + precommit nits.

### Fixed
- **Editor opened blank when `?lang=<base>` mapped to a non-default dialect (Issue #11).** Two-layer bug: `Posts.resolve_language_to_dialect/1` mapped `"en"` to the hard-coded `DialectMapper` default (`"en-US"`) instead of an enabled dialect like `"en-GB"`, and `Editor.handle_uuid_post_params/3` then ran a raw `language not in post.available_languages` check which routed `"en"` against `["en-GB", "ru"]` into `handle_new_translation_params/6` (empties the form). Fix at both layers — neither alone is sufficient.
- `post_rendering_helpers_test.exs:74` — stale `build_breadcrumbs/3` call site missed by the `7f547b5` (PR #12 cleanup) arity bump to `/4`. Now passes the `group_name` arg explicitly and asserts on the resulting label.

### Changed
- `Posts.resolve_language_to_dialect/1` — prefers an enabled dialect for the given base before falling back to `DialectMapper.base_to_dialect/1`. When several dialects share the base, prefers `LanguageHelpers.get_primary_language/0`, otherwise the first enabled dialect in declaration order. New private helper `enabled_dialect_for_base/2`.
- `Editor.handle_uuid_post_params/3` and `Editor.handle_path_post_params/3` — route through new `new_translation_request?/2` helper that resolves the requested language against `post.available_languages` via `Web.Controller.Language.resolve_language_for_post/2` before deciding new-vs-existing translation.
- `test_helper.exs` — swapped `Ecto.Migrator.run(TestRepo, [{0, PhoenixKit.Migration}], :up, ...)` for `PhoenixKit.Migration.ensure_current(TestRepo, log: false)` (core 1.7.105+ / phoenix_kit#515). The version-`0` pattern silently stopped re-applying once `0` was recorded in `schema_migrations`; `ensure_current/2` re-applies via fresh wall-clock versions on every boot.
- `StaleFixerTest` switched from `async: true` → `async: false`. Every test in the file mutates the shared `content_language` setting (ETS-cached singleton); two parallel runs in the same VM clobbered each other and produced a 1-in-15 flake on `:96 url slug lookup repairs legacy base-language slugs`.
- Bumped to `phoenix_kit ~> 1.7.105` (required by `Migration.ensure_current/2`) and `phoenix_kit_ai ~> 0.2.0`. The latter tightened return types of `AI.list_endpoints/1` and `AI.list_prompts/1`; `Editor.Translation.list_ai_endpoints/0` and `list_ai_prompts/0` dropped now-dead `_ -> []` fallbacks.

### Docs
- AGENTS.md gains a "Base→enabled-dialect resolution" Critical Conventions bullet documenting the resolver behavior, the editor-side contract, and the issue #11 reference.
- `dev_docs/pull_requests/2026/12-smart-fallback-fix/FOLLOW_UP.md` records resolution of the four `CLAUDE_REVIEW.md` findings from PR #12 (3 fixed in `7f547b5`, 1 here) and closes the folder.
- `dev_docs/pull_requests/2026/13-issue-11-resolver/CLAUDE_REVIEW.md` — post-merge review.

## 0.1.6 - 2026-05-02

PR #12 — fix smart-fallback URL hijack + drop hand-rolled migrations + Phase 2 cleanup.

### Fixed
- **Smart-fallback URL hijacking** — when `url_prefix` is `""`/`"/"`, publishing's catch-all sits at the host's absolute root. Unknown first segments now 404 instead of silently redirecting to the first group in the DB (which hijacked host-app paths like `/about`, `/contact`).
- `conn.params` rewrite after `Language.detect_*` reinterpretation — downstream code (including the fallback) now sees corrected `group`/`path` instead of the raw (wrong) bindings from the localized route.

### Removed
- `PhoenixKit.Modules.Publishing.Migrations.PublishingTables` — 311-line consolidated migration was dead code; every consumer pulls in `phoenix_kit` core whose V59 creates the same tables. Use `mix phoenix_kit.install` (has been the correct path since extraction).
- `constraints: %{...}` maps on public routes — Phoenix.Router has no per-segment regex constraint mechanism; these were always no-ops. Route declaration order + controller-layer disambiguation are the actual mechanisms.
- `created_by_email`/`updated_by_email` from `Shared.audit_metadata/2` — the publishing schema has no email columns; these keys were silently stripped by mass-assignment guard (dead plumbing from core's pre-extraction blogging module).

### Changed
- Test suite uses `Ecto.Migrator.run(TestRepo, [{0, PhoenixKit.Migration}], :up, ...)` instead of 178 lines of inline DDL — test/prod schema drift is now impossible by construction.
- `Listing.default_group_listing/1` removed — no longer a meaningful concept after the fallback-policy fix.
- `build_breadcrumbs/3` → `/4` — accepts `group_name` directly, eliminating a redundant group lookup per public page render. `render_published_post` and `build_versioned_post_response` now include `group_name` in their assigns maps; the controller consumes it instead of calling `Publishing.group_name/1` separately.
- `String.capitalize(@group_slug)` in `html.ex` and `preview.ex` replaced with `@group_name` assign — slugs like `"date12"` no longer render as `"Date12"` in the "Back to" link.

### Docs
- AGENTS.md and README.md updated: removed `migrations/` from lib-tree, documented smart-fallback semantics, noted that `constraints:` on public routes is a no-op.

## 0.1.5 - 2026-04-28

PR #10 — quality sweep + 4 coverage-push batches (33.34% → 63.79% line coverage).

### Added
- `PhoenixKit.Modules.Publishing.Errors` — central atom-to-gettext mapping (36 atoms + 4 tagged-tuple shapes) plus `truncate_for_log/2` to cap unbounded log payloads (AI responses, HTTP errors).
- `PhoenixKit.Modules.Publishing.ActivityLog.log_failed_mutation/5` — writes a `db_pending: true` audit row when a user-driven mutation fails, so the audit trail still captures intent on DB constraint failures.
- Activity logging on every Posts / Groups / Versions / TranslationManager mutation (success and failure paths).
- `phx-disable-with` on every async / destructive admin button.

### Changed
- **PubSub payload contract** — `broadcast_post_created/2`, `broadcast_post_updated/2`, `broadcast_post_status_changed/2`, and `broadcast_version_created/2` now emit a minimal `%{uuid:, slug:}` payload instead of the full post map. Receivers should refetch the post via `Publishing.read_post/4` (or any of the read helpers) rather than destructuring the broadcast. Internal consumers were already doing this; **host apps that subscribe to `PubSub.posts_topic/1` must update their pattern matches.**
- `DBStorage.upsert_group/1` rewritten as atomic `INSERT ... ON CONFLICT DO UPDATE` — closes a TOCTOU race where two concurrent callers with the same slug could both observe `nil` and then crash on the unique index.
- `Web.Settings.mount/3` moved DB reads into `handle_params/3` (Phoenix iron law: `mount/3` runs twice per page load).
- `StaleFixer.apply_stale_fix/3` retries once on `(group_uuid, slug)` unique-index conflict using a deterministic `post_uuid[0..8]` suffix.
- `StaleFixer.fix_all_stale_values/0` now streams posts under `Repo.checkout/1` so large catalogues don't hold every post in memory.
- Posts save path: `maybe_sync_datetime_and_audit/3` consolidates timestamp-mode date sync + audit field updates into a single `update_post/2` (halves round-trips per save).
- Three `rescue _` clauses narrowed to `UndefinedFunctionError | ArgumentError`: `LanguageHelpers.reserved_language_code?/1`, `LanguageHelpers.single_language_mode?/0`, `Web.Controller.Language.valid_language?/1`.
- `Web.Controller.Translations.language_enabled_for_public?/2` renamed to `exact_enabled_for_public?/2` to distinguish from `LanguageHelpers.language_enabled?/2` (the looser variant).
- `Workers.TranslatePostWorker.translate_content/4` → `/3` and `skip_already_translated/5` → `/4` — dropped unused `group_slug` parameter (internal callers only).

### Fixed
- `Errors.truncate_for_log/2` UTF-8 boundary handling — multibyte input could previously return an invalid binary if `max` landed mid-codepoint; clip now walks back to the previous codepoint boundary.

### Docs
- Earmark `escape: false` trust model documented inline in `renderer.ex` (admin-authored Markdown only; rewire `html_sanitize_ex` if untrusted input ever reaches `render_markdown/1`).

## 0.1.4 - 2026-04-24

PR #9 — closes issues #6, #7, #8 plus related content-normalization and admin URL consistency work.

### Added
- `publishing_default_language_no_prefix` setting (Issue #7) — opt-in URL convention where the default language is served prefixless (`/blog` instead of `/en/blog`); prefixed URLs 301-redirect to the canonical. `Language.request_matches_canonical_url?/2` prevents redirect loops.
- `LanguageHelpers.get_primary_language_base/0`, `url_language_code/1`, `use_language_prefix?/1` — normalize dialect codes (`"en-GB"`) to URL base codes (`"en"`) for public routing. (Issue #6)
- `StaleFixer.normalize_content_language/1` — self-healing for legacy base-only content rows (`"en"`) when a dialect (`"en-GB"`) becomes the default. Paired with `TranslationManager` legacy-base promotion and `Posts.read_post` lazy retry-on-miss.
- Activity-log events for self-healing mutations: `publishing.content.language_normalized`, `.merged`, `.promoted`.
- `PhoenixKit.Modules.Publishing.ActivityLog` wrapper — guarded with `Code.ensure_loaded?/1` + `try/rescue` so audit failures never crash the primary mutation.
- Controller test-endpoint infrastructure (`Test.Endpoint`, `Test.Router`, `Test.Layouts`, `PhoenixKitPublishing.ConnCase`).

### Changed
- Public URL builders (`group_listing_path/3`, `build_post_url/4`, `build_public_path_with_time/4`) normalize dialect codes via `url_language_code/1`.
- Admin preview URLs (`Web.Index`, `Web.Listing`, `Web.New`) now route through `PublishingHTML` builders instead of hand-rolling prefix logic. (Follow-up to #6)
- Public language switcher deduplicates base + dialect entries and highlights the active language exactly.

### Fixed
- Forward `phoenix_kit_current_scope` from `Web.HTML.all_groups/1` and `Web.HTML.index/1` into `LayoutWrapper.app_layout` so the parent app header sees authenticated users on public Publishing pages. (Issue #8)
- Translation bug in cache-toggle flashes.
- Dialyzer warning on a statically-true `is_binary/1` guard introduced in PR #3.

### Docs
- `AGENTS.md` and `README.md` updated with the new setting, scope-forwarding convention for public templates, controller-test infrastructure pointer, and activity-log event table.

## 0.1.3 - 2026-04-11

### Fixed
- Add routing anti-pattern warning to AGENTS.md
2026-04-02

### Changed
- Migrate select elements to daisyUI 5 label wrapper pattern
- Remove deprecated `select-bordered` class for daisyUI 5 compatibility
- Rename routes module to `PhoenixKitPublishing.Routes`

### Fixed
- Add `language_titles` to `to_post_map` so `list_posts` includes translated titles

### Maintenance
- Upgrade dependencies

## 0.1.1 - 2026-03-26

### Fixed
- Remove `Code.ensure_loaded?` guards on `LanguageHelpers` in `db_storage.ex` and `mapper.ex` — call directly via alias instead of silently falling back to `"en"`
- Add deprecation warning to `set_translation_status/5` no-op (was returning `:ok` silently)
- Remove duplicate `site_default_language/0` private functions from `db_storage.ex` and `mapper.ex` — use `LanguageHelpers.get_primary_language()` directly
- Fix unused `all_posts` variable warnings in `listing.ex` (leftover from primary language removal)
- Remove unused `Helpers` alias in `collaborative.ex`
- Remove unused `@content_statuses` and `LanguageHelpers` alias in `translation_manager.ex`
- Fix alias ordering (credo) in `editor.ex`, `translation.ex`, `translate_post_worker.ex`, `renderer.ex`
- Reduce nesting depth in `do_publish_version`, `translate_single_language`, `skip_already_translated`, `render_versioned_post`, `build_post_url`, `toggle_version_access`, `translate_content`, `translate_now`
- Alias nested module in `test_helper.exs`

## 0.1.0 - 2026-03-25

### Added
- Extract Publishing module from PhoenixKit into standalone `phoenix_kit_publishing` package
- Implement `PhoenixKit.Module` behaviour with all required callbacks
- Add 4 Ecto schemas: PublishingGroup, PublishingPost, PublishingVersion, PublishingContent
- Add dual URL modes: timestamp-based (blog/news) and slug-based (docs/FAQ)
- Add multi-language support with per-language content per version
- Add version management (create, publish, archive, clone)
- Add collaborative editing with Phoenix.Presence (owner/spectator locking)
- Add two-layer caching: ListingCache (`:persistent_term`) and Renderer (ETS, 6hr TTL)
- Add Markdown + PHK component rendering (Image, Hero, CTA, Video, Headline, Subheadline, EntityForm)
- Add PageBuilder XML parser (Saxy) for inline PHK components
- Add admin LiveViews: Index, Listing, Editor, Preview, PostShow, Settings
- Add public Controller with language detection, slug resolution, pagination, and smart fallbacks
- Add Oban workers for AI translation and primary language migration
- Add PubSub broadcasting for real-time admin updates
- Add route module with `admin_routes/0`, `admin_locale_routes/0`, and `public_routes/0`
- Add `css_sources/0` for Tailwind CSS scanning support
- Add migration module (run by parent app) with `IF NOT EXISTS` guards for all 4 tables
- Add unit and integration test suites
