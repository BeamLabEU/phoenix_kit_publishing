defmodule PhoenixKit.Modules.Publishing do
  @moduledoc """
  Publishing module for managing content groups and their posts.

  Database-backed CMS for creating timestamped or slug-based posts
  with multi-language support and versioning.

  This module acts as a facade, delegating to focused submodules:

  - `Publishing.Groups` — Group CRUD
  - `Publishing.Posts` — Post CRUD, reading, and listing
  - `Publishing.Versions` — Version create, publish, delete
  - `Publishing.TranslationManager` — Language/translation management
  - `Publishing.StaleFixer` — Stale value detection and repair
  """

  use PhoenixKit.Module
  use Gettext, backend: PhoenixKitPublishing.Gettext

  # Single-sourced from mix.exs so a release bump cannot leave version/0 behind.
  @version Mix.Project.config()[:version]

  require Logger

  alias PhoenixKit.Dashboard.Tab
  alias PhoenixKit.Modules.Languages
  alias PhoenixKit.Modules.Publishing.ActivityLog
  alias PhoenixKit.Modules.Publishing.API
  alias PhoenixKit.Modules.Publishing.Collab
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.PermissionBackfill
  alias PhoenixKit.Modules.Publishing.PostAccess.FileGuard
  alias PhoenixKit.Modules.Publishing.PublicUrl
  alias PhoenixKit.Modules.Publishing.SlugHelpers
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML
  # ============================================================================
  # Language Utility Delegates
  # ============================================================================

  @doc """
  One page of a group's published posts, for a host that draws its own
  listing (a news page with its own filters, a "latest posts" block):

      {:ok, %{entries: entries, total: 252, page: 3, per_page: 20, total_pages: 13}} =
        Publishing.list_published("news", language: "en", categories: ["billing", "crm"], page: 3)

  Options: `:language` (default the primary), `:categories` (slugs; posts in
  any of them, subcategories included; unknown slugs are ignored, and
  none known means no posts),
  `:search` (a case-insensitive match on title, description and excerpt),
  `:custom` (custom fields that must match: `%{"written" => true}`, a list
  for any of several values; values compare as text, `nil` matches a post
  without the field),
  `:page` (default 1, capped at the last), `:per_page` (default 20, at most
  200), `:sort` (`"newest"` / `"oldest"`, default the group's
  `listing_sort`), `:images` (`true` resolves `featured_image_url`; a
  storage lookup per post, so off by default).

  Each entry: `uuid`, `title`, `description`, `excerpt`, `url` (the public
  path, built from one URL context and the group's date counts, so no query
  per post), `published_at`, `featured_image_uuid`, `featured_image_url`,
  `categories` (`%{slug, name, color, color_css, icon, url}`, in the
  categories' order) and `custom` (the post's custom fields). Reads the
  listing cache. `{:error, :group_not_found}` for an unknown group.
  """
  @spec list_published(String.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  defdelegate list_published(group_slug, opts \\ []),
    to: PhoenixKit.Modules.Publishing.Web.Controller.Listing,
    as: :published_page

  @doc """
  Published posts per category of a group in a language (`:language`,
  default the primary), each counting its subcategories' posts, keyed by
  slug: `{:ok, %{"billing" => 44, "invoices" => 12, ...}}`.
  """
  @spec category_counts(String.t(), keyword()) ::
          {:ok, %{String.t() => non_neg_integer()}} | {:error, atom()}
  defdelegate category_counts(group_slug, opts \\ []),
    to: PhoenixKit.Modules.Publishing.Web.Controller.Listing

  @doc """
  The public address the admin links to for a post, or `nil` when it has
  none: the host's `:public_url` hook when configured, else Publishing's own
  public path while `publishing_public_enabled` is on. See `PublicUrl`.
  """
  defdelegate public_post_url(group_slug, post, language, opts \\ []),
    to: PublicUrl,
    as: :post_url

  @doc "The public address of a group's listing, or `nil`; see `public_post_url/4`."
  defdelegate public_group_url(group_slug, language, opts \\ []), to: PublicUrl, as: :group_url

  defdelegate get_language_info(language_code), to: LanguageHelpers
  defdelegate enabled_language_codes(), to: LanguageHelpers
  defdelegate get_primary_language(), to: LanguageHelpers
  defdelegate get_primary_language_base(), to: LanguageHelpers
  defdelegate default_language_no_prefix?(), to: LanguageHelpers
  defdelegate language_enabled?(language_code, enabled_languages), to: LanguageHelpers
  defdelegate get_display_code(language_code, enabled_languages), to: LanguageHelpers
  defdelegate use_language_prefix?(language_code), to: LanguageHelpers
  defdelegate url_language_code(language_code), to: LanguageHelpers

  defdelegate order_languages_for_display(available_languages, enabled_languages),
    to: LanguageHelpers

  defdelegate order_languages_for_display(available_languages, enabled_languages, primary),
    to: LanguageHelpers

  # ============================================================================
  # Slug Utility Delegates
  # ============================================================================

  defdelegate validate_slug(slug), to: SlugHelpers
  defdelegate slug_exists?(group_slug, post_slug), to: SlugHelpers
  defdelegate generate_unique_slug(group_slug, title), to: SlugHelpers
  defdelegate generate_unique_slug(group_slug, title, preferred_slug), to: SlugHelpers
  defdelegate generate_unique_slug(group_slug, title, preferred_slug, opts), to: SlugHelpers
  defdelegate validate_url_slug(group_slug, url_slug, language, exclude), to: SlugHelpers
  defdelegate clear_url_slug_from_post(group_slug, post_slug, url_slug), to: DBStorage
  defdelegate search_posts_for_mention(query, limit \\ 10), to: DBStorage

  # ============================================================================
  # Cache Delegates
  # ============================================================================

  alias PhoenixKit.Modules.Publishing.ListingCache

  defdelegate regenerate_cache(group_slug), to: ListingCache, as: :regenerate
  defdelegate invalidate_cache(group_slug), to: ListingCache, as: :invalidate
  defdelegate cache_exists?(group_slug), to: ListingCache, as: :exists?
  defdelegate find_cached_post(group_slug, post_slug), to: ListingCache, as: :find_post

  defdelegate find_cached_post_by_path(group_slug, date, time),
    to: ListingCache,
    as: :find_post_by_path

  # ============================================================================
  # Group Delegates
  # ============================================================================

  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.GroupSettings

  # Machine-readable spec of the per-group display settings, for AI/agent/script
  # driven configuration. See PhoenixKit.Modules.Publishing.GroupSettings.
  defdelegate group_settings_schema(), to: GroupSettings, as: :schema
  defdelegate group_settings_keys(), to: GroupSettings, as: :keys
  defdelegate group_settings_defaults(), to: GroupSettings, as: :default_config
  defdelegate validate_group_settings(params), to: GroupSettings, as: :validate_params

  defdelegate list_groups(), to: Groups
  defdelegate list_groups(status), to: Groups
  defdelegate fetch_group(slug), to: Groups
  @deprecated "Use fetch_group/1"
  defdelegate get_group(slug), to: Groups, as: :fetch_group
  defdelegate add_group(name, opts \\ []), to: Groups
  defdelegate remove_group(slug), to: Groups
  defdelegate remove_group(slug, opts), to: Groups
  defdelegate update_group(slug, params), to: Groups
  defdelegate update_group(slug, params, opts), to: Groups
  defdelegate trash_group(slug), to: Groups
  defdelegate trash_group(slug, opts), to: Groups
  defdelegate group_name(slug), to: Groups
  defdelegate translated_group_name(group, lang), to: Groups
  defdelegate get_group_mode(group_slug), to: Groups
  defdelegate group_mode_and_name(group_slug), to: Groups
  defdelegate preset_types(), to: Groups
  defdelegate valid_types(), to: Groups
  defdelegate restore_group(slug), to: Groups
  defdelegate reserved_group_slug?(slug), to: Groups

  @doc """
  Whether a group with this slug is left unserved at the site root because
  PhoenixKit owns that address (a group created before the slug was refused).
  About this module's own public pages only: a host that shows the group
  through its `:public_url` hook is not asked (`PublicUrl.blocked_by_slug?/2`).
  """
  @spec group_slug_unserved?(String.t()) :: boolean()
  def group_slug_unserved?(slug) when is_binary(slug), do: Groups.core_route_segment?(slug)
  def group_slug_unserved?(_), do: false
  defdelegate restore_group(slug, opts), to: Groups
  defdelegate list_trashed_groups(), to: Groups

  # ============================================================================
  # Post Delegates
  # ============================================================================

  alias PhoenixKit.Modules.Publishing.Posts

  defdelegate list_posts(group_slug, preferred_language \\ nil), to: Posts
  defdelegate list_posts_by_status(group_slug, status), to: Posts

  @doc "The admin dashboard's post figures for a group (counts, last publish, languages)."
  defdelegate group_post_stats(group_slug), to: DBStorage

  @doc "`group_post_stats/1` for several groups at once, keyed by slug."
  defdelegate groups_post_stats(group_slugs), to: DBStorage
  defdelegate list_raw_posts(group_slug, status \\ nil), to: Posts
  defdelegate create_post(group_slug, opts \\ %{}), to: Posts

  @doc """
  Creates a post with everything it carries in one call, published unless
  `publish: false`: what an importer, a migration from another CMS or a site
  writing posts from code needs instead of create + read + update + publish
  and a direct update to backdate.

      {:ok, post} =
        Publishing.import_post("news", %{
          title: "PhoenixKit Projects 0.33.0",
          content: "...",
          description: "What changed in Projects 0.33.0.",
          og: %{title: "Projects 0.33.0", description: "..."},
          category_slugs: ["projects"],
          custom_fields: %{"package" => "phoenix_kit_projects", "version" => "0.33.0"},
          published_at: ~U[2026-11-06 01:13:00Z]
        })

  Attrs (string or atom keys): `title`, `content` (primary language), `slug`
  (slug mode), `description`, `seo_title`, `excerpt`, `featured`,
  `featured_image_uuid`, `sitemap_exclude`, `og` (`%{title, description,
  image_uuid}`, or `og_title` / `og_description` / `og_image_uuid`),
  `category_slugs` and/or `category_uuids`, `custom_fields`, `version_label`
  (the version's label in the public version menu, "Projects 0.34.0"; at
  most 60 characters), and `published_at` (a `DateTime` or ISO 8601 string,
  past or future). With
  `published_at` the version is published at that instant and a timestamp
  post's URL minute is that instant on the site's clock, or the nearest free
  minute (earlier first), so posts imported together never collide.

  Options: `publish:` (default `true`), `actor_uuid:` and the other options
  the context functions take. Errors: `:invalid_published_at`,
  `:category_not_found` (checked before anything is written), and those of
  `create_post/2`, `update_post/4` and `Versions.publish_version/4`.
  """
  @spec import_post(String.t(), map(), map() | keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate import_post(group_slug, attrs, opts \\ %{}), to: Posts

  @doc """
  Converts a timestamp-mode group to slug URLs (`/news/2026-11-06/01:13`
  becomes `/news/projects-0-33-0`): every post gets a unique slug from its
  title, and the old date URLs answer with a 301 to the new ones. One way
  only. See `PhoenixKit.Modules.Publishing.ModeConversion`.
  """
  @spec convert_to_slug_mode(String.t(), keyword() | map()) :: {:ok, map()} | {:error, atom()}
  defdelegate convert_to_slug_mode(group_slug, opts \\ []),
    to: PhoenixKit.Modules.Publishing.ModeConversion,
    as: :to_slug_mode

  defdelegate read_post(group_slug, identifier, language \\ nil, version \\ nil), to: Posts
  defdelegate read_post_by_uuid(post_uuid, language \\ nil, version \\ nil), to: Posts

  @doc """
  Saves a post's version and the content of one language. Among the params,
  `"version_label"` sets the version's label for the public version menu
  ("Projects 0.34.0"; blank removes it, absent leaves it). See
  `PhoenixKit.Modules.Publishing.Posts.update_post/4`.
  """
  defdelegate update_post(group_slug, post, params, opts \\ %{}), to: Posts
  defdelegate trash_post(group_slug, post_uuid), to: Posts
  defdelegate trash_post(group_slug, post_uuid, opts), to: Posts
  defdelegate restore_post(group_slug, post_uuid), to: Posts
  defdelegate restore_post(group_slug, post_uuid, opts), to: Posts
  defdelegate count_posts_on_date(group_slug, date), to: Posts
  defdelegate list_times_on_date(group_slug, date), to: Posts
  defdelegate list_public_times_on_date(group_slug, date), to: Posts
  defdelegate list_protected_posts_on_date(group_slug, date), to: Posts
  defdelegate read_post_by_datetime(group_slug, date, time), to: DBStorage
  defdelegate find_by_url_slug(group_slug, language, url_slug), to: Posts
  defdelegate find_by_previous_url_slug(group_slug, language, url_slug), to: Posts
  defdelegate extract_slug_version_and_language(group_slug, identifier), to: Posts

  @doc """
  Stub: always returns `false`. Versioning is opt-in via the editor's
  explicit "create new version" action, not implicit on every save —
  so this predicate is intentionally a no-op kept for API stability
  with older callers that branch on it.
  """
  @spec should_create_new_version?(map(), map(), String.t()) :: false
  def should_create_new_version?(_post, _params, _editing_language), do: false

  @doc "Returns true when the given post is a DB-backed post (has a UUID)."
  @spec db_post?(map()) :: boolean()
  defdelegate db_post?(post), to: Posts

  # ============================================================================
  # Version Delegates
  # ============================================================================

  alias PhoenixKit.Modules.Publishing.Versions

  defdelegate list_versions(group_slug, post_slug), to: Versions
  defdelegate fetch_published_version(group_slug, post_slug), to: Versions
  defdelegate get_version_status(group_slug, post_slug, version_number, language), to: Versions
  defdelegate get_version_metadata(group_slug, post_slug, version_number, language), to: Versions

  defdelegate create_new_version(group_slug, source_post, params \\ %{}, opts \\ %{}),
    to: Versions

  defdelegate publish_version(group_slug, post_uuid, version, opts \\ []), to: Versions

  defdelegate create_version_from(
                group_slug,
                post_uuid,
                source_version,
                params \\ %{},
                opts \\ %{}
              ),
              to: Versions

  defdelegate unpublish_post(group_slug, post_uuid, opts \\ []), to: Versions
  defdelegate delete_version(group_slug, post_uuid, version), to: Versions
  defdelegate delete_version(group_slug, post_uuid, version, opts), to: Versions

  # ============================================================================
  # Translation Delegates
  # ============================================================================

  alias PhoenixKit.Modules.Publishing.TranslationManager

  defdelegate add_language_to_post(group_slug, post_uuid, language_code, version, opts),
    to: TranslationManager

  defdelegate add_language_to_post(group_slug, post_uuid, language_code, version \\ nil),
    to: TranslationManager

  @doc false
  defdelegate add_language_to_db(group_slug, post_uuid, language_code, version_number),
    to: TranslationManager

  defdelegate delete_language(group_slug, post_uuid, language_code, version, opts),
    to: TranslationManager

  defdelegate delete_language(group_slug, post_uuid, language_code, version \\ nil),
    to: TranslationManager

  defdelegate clear_translation(group_slug, post_uuid, language_code, version, opts),
    to: TranslationManager

  defdelegate clear_translation(group_slug, post_uuid, language_code, version \\ nil),
    to: TranslationManager

  defdelegate set_translation_status(group_slug, post_identifier, version, language, status),
    to: TranslationManager

  defdelegate translate_post_to_all_languages(group_slug, post_uuid, opts \\ []),
    to: TranslationManager

  # ============================================================================
  # Stale Value Correction Delegates
  # ============================================================================

  alias PhoenixKit.Modules.Publishing.StaleFixer

  defdelegate fix_stale_group(group), to: StaleFixer
  defdelegate fix_stale_post(post), to: StaleFixer
  defdelegate fix_stale_version(version), to: StaleFixer
  defdelegate fix_stale_content(content), to: StaleFixer
  defdelegate fix_all_stale_values(), to: StaleFixer
  defdelegate reconcile_post_status(post), to: StaleFixer

  # ============================================================================
  # Module Behaviour Callbacks
  # ============================================================================

  @publishing_enabled_key "publishing_enabled"

  @impl PhoenixKit.Module
  @spec enabled?() :: boolean()
  def enabled? do
    settings_call(:get_boolean_setting, [@publishing_enabled_key, false])
  end

  @spec ai_translatables() :: [{String.t(), module()}]
  def ai_translatables do
    [
      {PhoenixKitPublishing.AITranslatable.resource_type(), PhoenixKitPublishing.AITranslatable},
      {PhoenixKitPublishing.GroupAITranslatable.resource_type(),
       PhoenixKitPublishing.GroupAITranslatable}
    ]
  end

  @impl PhoenixKit.Module
  @spec enable_system() :: {:ok, any()} | {:error, any()}
  def enable_system do
    result = settings_call(:update_boolean_setting, [@publishing_enabled_key, true])

    case result do
      {:ok, _} ->
        ActivityLog.log_manual("publishing.module.enabled", nil, "publishing_module", nil, %{})

      {:error, reason} ->
        ActivityLog.log_failed_mutation(
          "publishing.module.enabled",
          nil,
          "publishing_module",
          nil,
          %{
            "reason" => ActivityLog.reason_string(reason)
          }
        )
    end

    result
  end

  @impl PhoenixKit.Module
  @spec disable_system() :: {:ok, any()} | {:error, any()}
  def disable_system do
    result = settings_call(:update_boolean_setting, [@publishing_enabled_key, false])

    case result do
      {:ok, _} ->
        ActivityLog.log_manual("publishing.module.disabled", nil, "publishing_module", nil, %{})

      {:error, reason} ->
        ActivityLog.log_failed_mutation(
          "publishing.module.disabled",
          nil,
          "publishing_module",
          nil,
          %{
            "reason" => ActivityLog.reason_string(reason)
          }
        )
    end

    result
  end

  @impl PhoenixKit.Module
  @spec module_key() :: String.t()
  def module_key, do: "publishing"

  @impl PhoenixKit.Module
  @spec module_name() :: String.t()
  def module_name, do: "Publishing"

  # Project-extension catalog entry for the `phoenix_kit_projects` hub —
  # duck-typed contract (its Extensions.Registry discovers this function on
  # every loaded module; no dependency on that package, no `@impl`). NOTE:
  # unlike most modules this lives in publishing.ex (the module is
  # PhoenixKit.Modules.Publishing, not PhoenixKitPublishing) — the registry
  # scans modules, not file paths, so discovery works the same. The Docs
  # tab config-links ONE publishing group per project (groups are
  # slug-keyed everywhere in this package, so the config stores the SLUG).
  @spec phoenix_kit_project_extensions() :: [map()]
  def phoenix_kit_project_extensions do
    [
      %{
        key: "publishing_docs",
        name: "Docs",
        description: "Link a publishing group and read its published entries in the project",
        icon: "hero-document-text",
        module_key: "publishing",
        default_enabled: false,
        tabs: [
          %{
            key: "docs",
            label: "Docs",
            icon: "hero-document-text",
            lv: PhoenixKit.Modules.Publishing.Web.ProjectDocsLive
          }
        ],
        config_schema: [
          %{key: "group_slug", type: :string, label: "Publishing group slug"}
        ],
        permission_actions: [:view]
      }
    ]
  end

  # ============================================================================
  # OG module integration — exposes per-post variables that the
  # `phoenix_kit_og` plugin can wire to a template's slots at
  # assignment time.
  # ============================================================================

  @doc """
  Variables this module makes available for OG template wiring. Each
  entry declares its `type` (`:text` / `:image`), which lets the OG
  assignment UI show only compatible variables for a given slot.
  """
  @spec og_variables() :: [map()]
  def og_variables do
    [
      %{
        name: "post_title",
        type: :text,
        label: "Post title",
        description: "The post's title"
      },
      %{
        name: "post_description",
        type: :text,
        label: "Post description",
        description: "Short description text"
      },
      %{
        name: "post_url",
        type: :text,
        label: "Post URL",
        description: "Canonical URL of the post"
      },
      %{
        name: "post_featured_image",
        type: :image,
        label: "Featured image",
        description: "The post's featured image (media UUID)"
      },
      %{
        name: "post_group_name",
        type: :text,
        label: "Group name",
        description: "The publishing group this post belongs to"
      },
      %{
        name: "post_group_slug",
        type: :text,
        label: "Group slug",
        description: "URL slug of the publishing group"
      },
      %{
        name: "post_first_words",
        type: :text,
        label: "First words of description",
        description: "First ~20 words of the description — nicer for OG cards than a raw excerpt"
      },
      %{
        name: "post_published_at",
        type: :text,
        label: "Published date",
        description: "When the post was published"
      }
    ]
  end

  @doc """
  Resolves a variable name from `og_variables/0` against the current
  post supplied in `context.resource`. Falls back to `nil` for unknown
  names so unwired slots stay visible rather than blowing up.
  """
  @spec og_resolve(String.t(), map()) :: String.t() | nil
  def og_resolve("post_title", %{resource: post}),
    do: og_override(post, "title") || og_get_meta(post, :title)

  def og_resolve("post_description", %{resource: post}),
    do: og_override(post, "description") || og_get_meta(post, :description)

  # The post map has no `:url` field (URL building needs request-time
  # scheme/host, not just the DB record) — build it from the group slug
  # (`post.group`) the same way `Web.Controller.build_og_data/4` derives
  # its own canonical_url, using the conn the OG module passes in context.
  def og_resolve("post_url", %{resource: post, conn: %Plug.Conn{} = conn} = context) do
    case og_get_meta(post, :group) do
      nil ->
        nil

      group_slug ->
        absolute_post_url(
          conn,
          PublishingHTML.build_post_url(group_slug, post, Map.get(context, :language))
        )
    end
  end

  def og_resolve("post_url", %{resource: _post}), do: nil

  def og_resolve("post_featured_image", %{resource: post}),
    do: og_override(post, "image_uuid") || og_get_meta(post, :featured_image_uuid)

  # The post map stores the group's slug under `:group` (there is no
  # separate `:group_slug` key) and doesn't carry the group's display name
  # at all — look that up via Groups.
  def og_resolve("post_group_name", %{resource: post}) do
    case og_get_meta(post, :group) do
      nil -> nil
      group_slug -> Groups.group_name(group_slug)
    end
  end

  def og_resolve("post_group_slug", %{resource: post}), do: og_get_meta(post, :group)

  def og_resolve("post_first_words", %{resource: post}) do
    text = og_override(post, "description") || og_get_meta(post, :description) || ""

    text
    |> to_string()
    |> String.split(~r/\s+/, trim: true)
    |> Enum.take(20)
    |> Enum.join(" ")
  end

  def og_resolve("post_published_at", %{resource: post}) do
    case og_get_meta(post, :published_at) do
      nil -> nil
      v -> to_string(v)
    end
  end

  def og_resolve(_, _), do: nil

  # Reads a per-post OG override field (`title`, `description`,
  # `image_uuid`) surfaced by the editor. When set, it's the author's
  # explicit preference for what the OG image should show — the plugin
  # uses it instead of the post's own field.
  defp og_override(post, key) when is_map(post) do
    meta = Map.get(post, :metadata) || Map.get(post, "metadata") || %{}
    og = Map.get(meta, :og) || Map.get(meta, "og") || %{}

    case Map.get(og, key) || Map.get(og, String.to_atom(key)) do
      v when is_binary(v) and v != "" -> v
      _ -> nil
    end
  end

  defp og_override(_, _), do: nil

  # Publishing post shapes vary a bit between the DB record path and
  # the rendered-for-display path — try atom then string keys on the
  # metadata sub-map, and fall back to the top-level map for safety.
  defp og_get_meta(post, key) when is_map(post) do
    meta = Map.get(post, :metadata) || Map.get(post, "metadata") || %{}

    Map.get(meta, key) ||
      Map.get(meta, to_string(key)) ||
      Map.get(post, key) ||
      Map.get(post, to_string(key))
  end

  defp og_get_meta(_, _), do: nil

  # The public origin, not the request's scheme — behind a TLS-terminating
  # proxy conn.scheme is http (see PublishingHTML.public_origin/0).
  defp absolute_post_url(%Plug.Conn{} = conn, path) when is_binary(path) do
    PublishingHTML.public_origin(conn) <> path
  end

  @impl PhoenixKit.Module
  @spec version() :: String.t()
  def version, do: @version

  @impl PhoenixKit.Module
  @spec get_config() :: %{enabled: boolean(), groups_count: non_neg_integer()}
  def get_config do
    %{
      enabled: enabled?(),
      groups_count: length(list_groups())
    }
  end

  @doc """
  Notification types this module contributes to the per-user preferences UI.

  Without this the actions below still generate notifications, but a reader
  has no way to turn them off — the preferences screen only lists registered
  types. Publishing had neither: no type here, and no `target_uuid` on any
  activity, so it produced no notifications at all.

  Split into sub-types because the two differ in how personal they are: a
  reply is addressed to you, while a comment on your post is closer to
  ambient traffic and is the one a busy author mutes first.
  """
  @impl PhoenixKit.Module
  @spec notification_types() :: [map()]
  def notification_types do
    [
      %{
        key: "publishing",
        label: gettext_noop("Publishing"),
        description: gettext_noop("Activity on posts you wrote"),
        # The settings pages translate these through the named backend, in the
        # reader's locale (`PhoenixKit.Notifications.Types.translate/2`).
        gettext_backend: PhoenixKitPublishing.Gettext,
        actions: [],
        default: true,
        sub_types: [
          %{
            key: "comments",
            label: gettext_noop("Comments on your posts"),
            description: gettext_noop("Someone commented on a post you wrote"),
            actions: ["publishing.comment.created"],
            default: true
          },
          %{
            key: "replies",
            label: gettext_noop("Replies to your comments"),
            description: gettext_noop("Someone replied to a comment you left"),
            actions: ["publishing.comment.replied"],
            default: true
          }
        ]
      }
    ]
  end

  @impl PhoenixKit.Module
  @spec permission_metadata() :: PhoenixKit.Module.permission_meta()
  def permission_metadata do
    %{
      key: "publishing",
      label: gettext_noop("Publishing"),
      icon: "hero-document-duplicate",
      description: gettext_noop("Database-backed CMS pages and multi-language content"),
      # The permissions matrix translates the labels (sub-permissions inherit
      # it) through this backend; without it they went through core's catalog,
      # which has neither sub-permission label.
      gettext_backend: PhoenixKitPublishing.Gettext,
      # The base key used to let its holder force-delete a whole group with
      # every post in it, and change the module's settings. Those rights are
      # split out here; Admin gets them from core's boot-time auto-grant,
      # Owner through "*", and `migrate_legacy/0` carries every other role
      # that already held `publishing`, so nobody loses access.
      sub_permissions: [
        %{
          key: "manage",
          label: gettext_noop("Manage groups"),
          description:
            gettext_noop(
              "Create, edit, trash, restore and permanently delete publishing groups with all their posts"
            )
        },
        %{
          key: "settings",
          label: gettext_noop("Change the module's settings"),
          description:
            gettext_noop("Open the Publishing settings page and change settings and caches there")
        }
      ]
    }
  end

  # One flag per sub-key, so a later split gets its own pass.
  @sub_key_backfills [
    {"publishing.manage", "publishing_manage_backfilled"},
    {"publishing.settings", "publishing_settings_backfilled"}
  ]

  @doc """
  One-time data repairs, run by core at every boot.

  Grants each sub-permission split out of the base `publishing` key
  (`publishing.manage`, `publishing.settings`) once to every role that
  already holds `publishing`, so the split takes nothing away. Each pass has
  its own flag and is retried on the next boot when it did not finish; see
  `PhoenixKit.Modules.Publishing.PermissionBackfill`.
  """
  @impl PhoenixKit.Module
  @spec migrate_legacy() :: :ok | {:error, term()}
  def migrate_legacy do
    results =
      Enum.map(@sub_key_backfills, fn {key, flag} ->
        PermissionBackfill.run(module_key(), key, flag)
      end)

    Enum.find(results, :ok, &(&1 != :ok))
  end

  @impl PhoenixKit.Module
  @spec admin_tabs() :: [Tab.t()]
  def admin_tabs do
    [
      Tab.new!(
        id: :admin_publishing,
        label: "Publishing",
        icon: "hero-document-text",
        path: "publishing",
        priority: 600,
        level: :admin,
        permission: "publishing",
        match: :prefix,
        group: :admin_modules,
        subtab_display: :when_active,
        highlight_with_subtabs: false,
        dynamic_children: &__MODULE__.publishing_children/1,
        gettext_backend: PhoenixKitPublishing.Gettext
      )
    ]
  end

  @doc "Dynamic children function for Publishing sidebar tabs."
  @spec publishing_children(term()) :: [Tab.t()]
  def publishing_children(_scope) do
    groups = load_publishing_groups_for_tabs()

    groups
    |> Enum.with_index()
    |> Enum.map(fn {group, idx} ->
      slug = group["slug"] || ""
      name = group["name"] || slug
      hash = :erlang.phash2(slug) |> Integer.to_string(16) |> String.downcase()
      sanitized = slug |> String.replace(~r/[^a-zA-Z0-9_]/, "_") |> String.slice(0, 50)

      %Tab{
        id: :"admin_publishing_#{sanitized}_#{hash}",
        label: name,
        icon: "hero-document-text",
        path: "publishing/#{slug}",
        priority: 601 + idx,
        level: :admin,
        permission: "publishing",
        match: :prefix,
        parent: :admin_publishing
      }
    end)
  rescue
    # Narrow: dashboard tabs are rendered at every admin LV mount, so a
    # transient DB blip shouldn't crash the whole admin shell. Genuine
    # programmer errors (UndefinedFunctionError, MatchError, …) should
    # still bubble up so the bug isn't masked.
    e in [Ecto.QueryError, DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("[Publishing] dashboard_tabs DB failure: #{inspect(e)}")
      []
  end

  defp load_publishing_groups_for_tabs do
    alias PhoenixKit.Settings

    publishing_enabled = Settings.get_boolean_setting("publishing_enabled", false)

    if publishing_enabled do
      alias PhoenixKit.Modules.Publishing.DBStorage

      DBStorage.list_groups()
      |> Enum.map(fn g -> %{"name" => g.name, "slug" => g.slug} end)
    else
      []
    end
  rescue
    e in [Ecto.QueryError, DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("[Publishing] load_publishing_groups_for_tabs DB failure: #{inspect(e)}")

      []
  end

  @impl PhoenixKit.Module
  @spec settings_tabs() :: [Tab.t()]
  def settings_tabs do
    [
      Tab.new!(
        id: :admin_settings_publishing,
        label: "Publishing",
        icon: "hero-document-text",
        path: "publishing",
        priority: 921,
        level: :admin,
        parent: :admin_settings,
        permission: "publishing.settings",
        gettext_backend: PhoenixKitPublishing.Gettext,
        # Core's Settings overview (`/admin/settings`, core 3.11) lists and
        # searches the page by this. Every label is a msgid the page shows;
        # `:tab` is its `?tab=` value. Keywords are never translated.
        metadata: %{
          description: gettext_noop("Public pages, feeds, protected posts and caches"),
          keywords: "blog cms posts rss seo opengraph json-ld slug cache",
          search: [
            %{
              label: gettext_noop("General"),
              tab: "general",
              items: [
                gettext_noop("Default Language Without Prefix"),
                gettext_noop("In-Page Language Switcher"),
                %{label: gettext_noop("In-Page OpenGraph Tags"), keywords: "og meta"},
                gettext_noop("In-Page Edit Button"),
                %{label: gettext_noop("RSS Feeds"), keywords: "rss atom feed xml"},
                gettext_noop("Sitemap refresh"),
                %{label: gettext_noop("JSON-LD Structured Data"), keywords: "schema.org seo"},
                %{label: gettext_noop("Unique Views"), keywords: "analytics counter"},
                %{label: gettext_noop("Slug Style"), keywords: "url transliteration"},
                %{label: gettext_noop("Pagination Style"), keywords: "pager"},
                gettext_noop("Posts per page"),
                gettext_noop("Reading speed (words per minute)"),
                %{
                  label: gettext_noop("Simultaneous editing"),
                  keywords: "live collaboration lock"
                },
                gettext_noop("Protected posts: days a password or secret link keeps a reader in"),
                %{
                  label: gettext_noop("Protected posts: a signed-in reader without access sees"),
                  keywords: "403 404 password access"
                }
              ]
            },
            %{
              label: gettext_noop("Listing Cache"),
              tab: "listing_cache",
              items: [gettext_noop("Memory Cache")]
            },
            %{
              label: gettext_noop("Render Cache"),
              tab: "render_cache",
              keywords: "html"
            }
          ]
        }
      )
    ]
  end

  @impl PhoenixKit.Module
  @spec children() :: [Supervisor.child_spec() | module()]
  def children do
    # Live editing: a Registry and the DynamicSupervisor the per-document
    # `Leaf.Collab.Room`s are started under, on demand (`Publishing.Collab`).
    [
      PhoenixKit.Modules.Publishing.Presence
    ] ++
      Collab.children() ++
      [
        # Owns the ListingCache regeneration-lock ETS table so it outlives the
        # transient request processes that would otherwise create (and destroy) it.
        PhoenixKit.Modules.Publishing.ListingCache.LockTableOwner,
        # Erases this node's cached listings when another node invalidates a
        # group — without it, multi-node deploys served stale listings on peer
        # nodes after a rename/trash/delete until an unrelated local mutation.
        PhoenixKit.Modules.Publishing.ListingCache.CacheSync,
        # Owns the per-day visitor table behind publishing_unique_views, swept
        # once a day; without it the counter counts every open.
        PhoenixKit.Modules.Publishing.Views.VisitorTable,
        # The password limiter's fallback counter (PostAccess.LocalLimits): used
        # while core's rate-limit backend is down, so attempts stay limited.
        PhoenixKit.Modules.Publishing.PostAccess.LocalLimits,
        # Per-post render cache (Renderer.render_post_cached/1). Without this the
        # cache GenServer never starts, so every published view re-renders markdown
        # and logs a per-request warning. max_size bounds growth — the cache key
        # folds in a content hash, so each edit mints a new key (FIFO-evicted).
        Supervisor.child_spec(
          {PhoenixKit.Cache, name: :publishing_posts, ttl: :timer.hours(24), max_size: 2000},
          id: :publishing_posts_cache
        )
      ]
  end

  @impl PhoenixKit.Module
  @spec route_module() :: module()
  def route_module, do: PhoenixKitPublishing.Routes

  @impl PhoenixKit.Module
  @spec css_sources() :: [atom()]
  def css_sources, do: [:phoenix_kit_publishing]

  # Decentralized-migrations protocol (see PhoenixKitPublishing.Migrations'
  # moduledoc): this module owns the future shape of its 7 tables even
  # though core's chain still creates them (V135 baseline + V159) on every
  # install.
  @impl PhoenixKit.Module
  @spec migration_module() :: module()
  def migration_module, do: PhoenixKitPublishing.Migrations

  @doc """
  The manifest of this module's tables, for `mix phoenix_kit.repair` and
  `mix phoenix_kit.doctor`: the generated `ExpectedSchema` module.
  """
  @impl PhoenixKit.Module
  def expected_schema, do: PhoenixKit.Modules.Publishing.ExpectedSchema

  @doc """
  The places in this module's tables that point at a stored file; see
  `PhoenixKit.Modules.Publishing.FileReferences`.
  """
  @impl PhoenixKit.Module
  def file_references, do: __MODULE__.FileReferences.pairs()

  # The group media folders' plan source for `mix phoenix_kit.media.reorganize`
  # (see `MediaFolders` for the host config that turns the folders on).
  @impl PhoenixKit.Module
  @spec media_reorganizer() :: module()
  def media_reorganizer, do: PhoenixKit.Modules.Publishing.MediaReorganizer

  # The machine API's admin tools (`PhoenixKit.Modules.Publishing.API`).
  @impl PhoenixKit.Module
  @spec api_tools() :: [PhoenixKit.API.Tool.t()]
  def api_tools, do: API.tools()

  # Core's file access guard (`PhoenixKit.Modules.Storage.AccessGuard`, an
  # optional `PhoenixKit.Module` callback since core 3.10): a file only
  # protected posts use is served to the readers who may open one of them
  # (`PostAccess.FileGuard`).
  @impl PhoenixKit.Module
  @doc false
  @spec file_access_guard(map(), Plug.Conn.t()) :: :allow | :private | :deny
  def file_access_guard(file, conn),
    do: FileGuard.check(file, conn)

  # ============================================================================
  # Shared Helpers (used across submodules)
  # ============================================================================

  alias PhoenixKit.Modules.Publishing.Shared

  @doc """
  Lowercases `name`, replaces non-alphanumeric runs with `-`, and trims
  leading/trailing hyphens. Pairs with `valid_slug?/1` — callers should
  re-validate the result because slug-shape is enforced separately from
  generation (reserved language codes, empty results).

  ## Examples

      iex> PhoenixKit.Modules.Publishing.slugify("My First Post!")
      "my-first-post"

      iex> PhoenixKit.Modules.Publishing.slugify("  spaces & ampersands  ")
      "spaces-ampersands"
  """
  @spec slugify(String.t()) :: String.t()
  def slugify(name) when is_binary(name) do
    SlugHelpers.slugify(name)
  end

  @doc """
  Returns true when slugifying `text` would be shortened to fit the slug cap —
  i.e. the full title didn't fit. Auto-generation never errors (it truncates);
  this lets the editor warn that not all of the title became the slug.
  """
  @spec slug_truncated?(String.t() | nil) :: boolean()
  defdelegate slug_truncated?(text), to: SlugHelpers

  @doc """
  Returns true when the slug matches the allowed lowercase letters, numbers, and hyphen pattern,
  and is neither a reserved language code nor a reserved route word.

  Group slugs cannot be language codes (like 'en', 'es', 'fr') to prevent routing ambiguity,
  and cannot be route words the host serves itself (`admin`, `api`, `assets`, …, see
  `SlugHelpers.reserved_route_word?/1`): a group slugged `admin` would take the host's own
  pages over, because the dispatch rewrites a group's path before the router matches.
  `Groups.add_group/2` also refuses core's other top-level segments (`users`, `dashboard`,
  …, `Groups.reserved_group_slugs/0`); it suffixes a derived slug past a
  reserved word (`Admin` → `admin-2`) and refuses an explicit one (`{:error, :invalid_slug}`).
  """
  @spec valid_slug?(any()) :: boolean()
  def valid_slug?(slug) when is_binary(slug) do
    slug != "" and SlugHelpers.matches_shape?(slug) and
      not SlugHelpers.reserved_route_word?(slug) and not reserved_language_code?(slug)
  end

  def valid_slug?(_), do: false

  defp reserved_language_code?(slug) do
    language_codes =
      try do
        Languages.get_language_codes()
      rescue
        e ->
          Logger.debug(
            "[Publishing] reserved_language_code? check failed, assuming no reserved codes: #{inspect(e)}"
          )

          []
      end

    slug in language_codes
  end

  @doc false
  defdelegate get_option(opts, key), to: Shared

  @doc false
  defdelegate audit_metadata(scope, action), to: Shared

  # ============================================================================
  # Settings Helpers (private)
  # ============================================================================

  defp settings_module do
    case PhoenixKit.Config.get(:publishing_settings_module) do
      :not_found -> PhoenixKit.Settings
      {:ok, module} -> module
    end
  end

  defp settings_call(fun, args) do
    module = settings_module()
    apply(module, fun, args)
  end
end
