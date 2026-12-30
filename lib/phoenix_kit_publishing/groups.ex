defmodule PhoenixKit.Modules.Publishing.Groups do
  @moduledoc """
  Group management functions for the Publishing module.

  Handles creating, listing, updating, and removing publishing groups,
  as well as slug generation, type/mode normalization, and item naming.
  """

  require Logger

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.ActivityLog
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.ListingCache
  alias PhoenixKit.Modules.Publishing.PublishingGroup
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub
  alias PhoenixKit.Modules.Publishing.Renderer
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.SitemapRefresh
  alias PhoenixKit.Modules.Publishing.SlugHelpers
  alias PhoenixKit.Modules.Publishing.StaleFixer
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Slug

  alias PhoenixKit.Modules.Publishing.Constants

  @default_group_mode Constants.default_mode()
  @default_group_type Constants.default_type()
  @preset_types Constants.preset_types()
  @valid_types Constants.valid_types()
  @default_featured_layout Constants.default_featured_layout()
  @featured_layouts Constants.featured_layouts()
  @default_newest_layout Constants.default_newest_layout()
  @newest_layouts Constants.newest_layouts()
  @default_band_style Constants.default_band_style()
  @band_styles Constants.band_styles()
  @default_scrollbar_style Constants.default_scrollbar_style()
  @scrollbar_styles Constants.scrollbar_styles()
  @default_listing_sort Constants.default_listing_sort()
  @listing_sorts Constants.listing_sorts()
  @default_category_chips_position Constants.default_category_chips_position()
  @category_chips_positions Constants.category_chips_positions()
  @default_related_posts Constants.default_related_posts()
  @related_posts Constants.related_posts_options()
  @default_public_listing Constants.default_public_listing()
  @public_listings Constants.public_listings()
  @default_listing_layout Constants.default_listing_layout()
  @listing_layouts Constants.listing_layouts()
  @default_timeline_granularity Constants.default_timeline_granularity()
  @timeline_granularities Constants.timeline_granularities()
  @default_post_date_position Constants.default_post_date_position()
  @post_date_positions Constants.post_date_positions()
  @default_post_width Constants.default_post_width()
  @post_widths Constants.post_widths()
  @default_notes_style Constants.default_notes_style()
  @notes_styles Constants.notes_styles()
  @type_regex ~r/^[a-z][a-z0-9-]{0,31}$/

  @type_item_names %{
    "blog" => {"post", "posts"},
    "faq" => {"question", "questions"},
    "legal" => {"document", "documents"}
  }
  @default_item_singular "item"
  @default_item_plural "items"

  @type group :: map()

  @doc """
  Returns all publishing groups from the database.
  """
  @spec list_groups() :: [group()]
  def list_groups, do: list_groups("active")

  @doc "Lists groups filtered by status (e.g. 'active', 'trashed'); `nil` lists every status."
  @spec list_groups(String.t() | nil) :: [group()]
  def list_groups(status) do
    case request_groups() do
      nil -> load_groups(status)
      groups when is_nil(status) -> groups
      groups -> Enum.filter(groups, &(&1["status"] == status))
    end
  end

  defp load_groups(status) do
    DBStorage.list_groups(status)
    |> Enum.map(fn group -> group |> StaleFixer.fix_stale_group() |> db_group_to_map() end)
  end

  @request_groups_key {__MODULE__, :request_groups}

  @doc """
  Runs `fun` with the groups read at most once: inside it, `list_groups/0,1`,
  `fetch_group/1` and `get_group_mode/1` answer from one read of every group
  (the first call makes it). A public page asked for its group two or three
  times per request — the trash check, the listing's group, the post read's
  mode — each a query.

  For a request that only reads groups (the public controller's GET). The
  snapshot lives in the calling process and is dropped when `fun` returns,
  so a process that serves several requests (a keep-alive connection) starts
  each one fresh. A nested call reuses the outer snapshot.
  """
  @spec with_request_snapshot((-> result)) :: result when result: var
  def with_request_snapshot(fun) when is_function(fun, 0) do
    if Process.get(@request_groups_key) do
      fun.()
    else
      Process.put(@request_groups_key, :unloaded)

      try do
        fun.()
      after
        Process.delete(@request_groups_key)
      end
    end
  end

  defp request_groups do
    case Process.get(@request_groups_key) do
      nil ->
        nil

      :unloaded ->
        groups = load_groups(nil)
        Process.put(@request_groups_key, groups)
        groups

      groups ->
        groups
    end
  end

  @doc """
  Fetches a publishing group by slug.

  ## Examples

      iex> Groups.fetch_group("news")
      {:ok, %{"name" => "News", "slug" => "news", ...}}

      iex> Groups.fetch_group("nonexistent")
      {:error, :not_found}
  """
  @spec fetch_group(String.t()) :: {:ok, group()} | {:error, :not_found}
  def fetch_group(slug) when is_binary(slug) do
    case request_groups() do
      nil ->
        case DBStorage.get_group_by_slug(slug) do
          nil -> {:error, :not_found}
          db_group -> {:ok, db_group |> StaleFixer.fix_stale_group() |> db_group_to_map()}
        end

      groups ->
        case Enum.find(groups, &(&1["slug"] == slug)) do
          nil -> {:error, :not_found}
          group -> {:ok, group}
        end
    end
  end

  @doc """
  The old name of `fetch_group/1`, kept for callers outside this module
  (`phoenix_kit_legal` reads its blog group through the facade). Same
  tuple shape; new code calls `fetch_group/1`.
  """
  @deprecated "Use fetch_group/1"
  @spec get_group(String.t()) :: {:ok, group()} | {:error, :not_found}
  def get_group(slug) when is_binary(slug), do: fetch_group(slug)

  @doc """
  Adds a new publishing group.

  ## Parameters

    * `name` - Display name for the group
    * `opts` - Keyword list or map with options:
      * `:mode` - Post mode: "timestamp" or "slug" (default: "timestamp")
      * `:slug` - Optional custom slug, auto-generated from name if nil
      * `:type` - Content type: "blog", "faq", "legal", or custom (default: "blog")
      * `:item_singular` - Singular name for items (default: based on type, e.g., "post")
      * `:item_plural` - Plural name for items (default: based on type, e.g., "posts")

  ## Examples

      iex> Groups.add_group("News")
      {:ok, %{"name" => "News", "slug" => "news", "mode" => "timestamp", "type" => "blog", ...}}

      iex> Groups.add_group("FAQ", type: "faq", mode: "slug")
      {:ok, %{"name" => "FAQ", "slug" => "faq", "mode" => "slug", "type" => "faq", "item_singular" => "question", ...}}

      iex> Groups.add_group("Recipes", type: "custom", item_singular: "recipe", item_plural: "recipes")
      {:ok, %{"name" => "Recipes", ..., "item_singular" => "recipe", "item_plural" => "recipes"}}
  """
  @spec add_group(String.t(), keyword() | map()) :: {:ok, group()} | {:error, atom()}
  def add_group(name, opts \\ [])

  def add_group(name, opts) when is_binary(name) and (is_list(opts) or is_map(opts)) do
    trimmed = String.trim(name)
    mode = opts |> get_option(:mode) |> normalize_mode_with_default()
    normalized_type = opts |> get_option(:type) |> normalize_type()

    cond do
      trimmed == "" ->
        log_failed_group_create(opts, "", "invalid_name")
        {:error, :invalid_name}

      is_nil(mode) ->
        log_failed_group_create(opts, trimmed, "invalid_mode")
        {:error, :invalid_mode}

      is_nil(normalized_type) ->
        log_failed_group_create(opts, trimmed, "invalid_type")
        {:error, :invalid_type}

      true ->
        taken = DBStorage.all_group_slugs()
        preferred_slug = get_option(opts, :slug)

        with {:ok, requested_slug} <- derive_requested_slug(preferred_slug, trimmed),
             :ok <- check_slug_availability(requested_slug, taken, preferred_slug) do
          slug = ensure_unique_slug(requested_slug, taken)

          {default_singular, default_plural} = default_item_names(normalized_type)

          item_singular =
            opts
            |> get_option(:item_singular)
            |> normalize_item_name(default_singular)

          item_plural =
            opts
            |> get_option(:item_plural)
            |> normalize_item_name(default_plural)

          db_attrs = %{
            name: trimmed,
            slug: slug,
            mode: mode,
            data: %{
              "type" => normalized_type,
              "item_singular" => item_singular,
              "item_plural" => item_plural
            }
          }

          create_and_broadcast_group(db_attrs, opts)
        else
          {:error, reason} = err ->
            log_failed_group_create(opts, trimmed, to_string(reason))
            err
        end
    end
  end

  @doc """
  Removes a publishing group by slug.
  """
  @spec remove_group(String.t()) :: {:ok, any()} | {:error, any()}
  def remove_group(slug) when is_binary(slug) do
    remove_group(slug, force: false)
  end

  @doc """
  Removes a publishing group by slug.

  By default, refuses to delete groups that contain posts.
  Pass `force: true` to cascade-delete the group and all its posts.
  """
  @spec remove_group(String.t(), keyword()) :: {:ok, any()} | {:error, any()}
  def remove_group(slug, opts) when is_binary(slug) do
    force = Keyword.get(opts, :force, false)

    case DBStorage.get_group_by_slug(slug) do
      nil ->
        ActivityLog.log_failed_mutation(
          "publishing.group.deleted",
          ActivityLog.actor_uuid(opts),
          "publishing_group",
          nil,
          %{"slug" => slug, "reason" => "not_found"},
          opts
        )

        {:error, :not_found}

      db_group ->
        post_count = DBStorage.count_posts(db_group.slug)

        if post_count > 0 and not force do
          ActivityLog.log_failed_mutation(
            "publishing.group.deleted",
            ActivityLog.actor_uuid(opts),
            "publishing_group",
            db_group.uuid,
            %{"slug" => slug, "reason" => "has_posts", "post_count" => post_count},
            opts
          )

          {:error, {:has_posts, post_count}}
        else
          delete_and_broadcast_group(db_group, slug, opts)
        end
    end
  end

  @doc """
  Updates a publishing group's display name and slug.
  """
  @spec update_group(String.t(), map() | keyword(), keyword() | map()) ::
          {:ok, group()} | {:error, atom() | Ecto.Changeset.t()}
  def update_group(slug, params, opts \\ []) when is_binary(slug) do
    case DBStorage.get_group_by_slug(slug) do
      nil ->
        ActivityLog.log_failed_mutation(
          "publishing.group.updated",
          ActivityLog.actor_uuid(opts),
          "publishing_group",
          nil,
          %{"slug" => slug, "reason" => "not_found"},
          opts
        )

        {:error, :not_found}

      db_group ->
        with {:ok, name} <- extract_and_validate_name(db_group, params),
             {:ok, sanitized_slug} <- extract_and_validate_slug(db_group, params, name),
             {:ok, updated} <- write_group_update_locked(db_group, name, sanitized_slug, params) do
          after_group_update(db_group, updated)
          group = db_group_to_map(updated)
          PublishingPubSub.broadcast_group_updated(group)

          ActivityLog.log_manual(
            "publishing.group.updated",
            ActivityLog.actor_uuid(opts),
            "publishing_group",
            updated.uuid,
            %{"slug" => updated.slug, "previous_slug" => db_group.slug},
            opts
          )

          {:ok, group}
        else
          {:error, reason} = err ->
            ActivityLog.log_failed_mutation(
              "publishing.group.updated",
              ActivityLog.actor_uuid(opts),
              "publishing_group",
              db_group.uuid,
              %{"slug" => slug, "reason" => to_string_reason(reason)},
              opts
            )

            err
        end
    end
  end

  # The per-group render-cache switch is keyed by slug. Left under the old
  # slug, a group that had it off silently got it back on, and a group created
  # later with the old slug inherited the setting.
  defp move_render_cache_setting(old_slug, new_slug) do
    old_key = Renderer.per_group_cache_key(old_slug)

    case Settings.get_setting(old_key, nil) do
      nil ->
        :ok

      value ->
        Settings.update_setting(Renderer.per_group_cache_key(new_slug), value)
        Settings.delete_setting(old_key)
    end
  rescue
    _ -> :ok
  end

  # Converts an error reason from `update_group`'s with-chain into a
  # short grep-able tag for activity-log metadata. Only atoms (from the
  # validation helpers) and changesets (from `DBStorage.update_group`)
  # reach this — keep the matching tight so a future error shape gets
  # noticed via FunctionClauseError instead of a silent "error" tag.
  defp to_string_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp to_string_reason(%Ecto.Changeset{}), do: "changeset_error"

  # The full set of per-group display settings `update_group/3` persists into
  # the group's `data` JSONB. `GroupSettings.schema/0` mirrors this list as a
  # machine-readable spec; the key-parity test in group_settings_test.exs
  # asserts the two can't drift (it compares against `config_setting_keys/0`,
  # not a hand-maintained copy).
  @bool_setting_keys ~w(featured_enabled newest_enabled scroll_progress_enabled
                        scroll_headings_enabled scroll_timeline_enabled show_breadcrumbs
                        show_featured_image show_reading_time show_post_count
                        show_top_back_link listing_image_links listing_animations
                        show_prev_next search_enabled show_categories
                        views_enabled show_view_counts comments_enabled
                        sitemap_exclude listing_show_categories
                        listing_category_filter)
  @enum_settings [
    {"featured_layout", @featured_layouts},
    {"featured_style", @band_styles},
    {"newest_layout", @newest_layouts},
    {"newest_style", @band_styles},
    {"scrollbar_style", @scrollbar_styles},
    {"scroll_timeline_granularity", @timeline_granularities},
    {"listing_sort", @listing_sorts},
    {"listing_layout", @listing_layouts},
    {"category_chips_position", @category_chips_positions},
    {"related_posts", @related_posts},
    {"public_listing", @public_listings},
    {"post_date_position", @post_date_positions},
    {"post_width", @post_widths},
    {"notes_style", @notes_styles}
  ]

  @doc false
  # Source of truth for the settings keys `merge_group_config/2` persists —
  # exposed (undocumented) so the GroupSettings spec test can assert parity
  # against the real write path instead of a hardcoded list.
  @spec config_setting_keys() :: [String.t()]
  def config_setting_keys do
    @bool_setting_keys ++ Enum.map(@enum_settings, &elem(&1, 0))
  end

  # Merges the per-group display settings from the edit form (or a programmatic
  # caller) into the group's existing `data` JSONB. Only keys the caller
  # actually submitted are touched, so a caller that updates just name/slug (or
  # a keyword-list caller) leaves config untouched. An unknown enum value is
  # ignored rather than persisted, keeping the column to the whitelist.
  # `existing_data` is never nil — the schema types `data: map()` (default
  # `%{}`) and every PublishingGroup accessor already relies on that.
  defp merge_group_config(existing_data, params) when is_map(params) do
    data =
      Enum.reduce(@bool_setting_keys, existing_data, fn key, acc ->
        merge_bool_key(acc, params, key)
      end)

    data =
      Enum.reduce(@enum_settings, data, fn {key, allowed}, acc ->
        merge_enum_key(acc, params, key, allowed)
      end)

    merge_name_i18n(data, params)
  end

  defp merge_group_config(existing_data, _params), do: existing_data

  # The config merge is read-modify-write over the whole data JSONB — the
  # same shape the post save locks for (`lock_post_row!`). Without the
  # group-row lock, two concurrent group-edit saves read the same snapshot
  # and the second silently reverted the first's setting keys. The merge
  # re-runs against the FRESH data under the lock.
  defp write_group_update_locked(db_group, name, sanitized_slug, params) do
    repo = PhoenixKit.RepoHelper.repo()

    repo.transaction(fn ->
      fresh = DBStorage.lock_group_row!(repo, db_group.uuid) || db_group
      apply_group_update!(repo, fresh, name, sanitized_slug, params)
    end)
  end

  # Runs inside `write_group_update_locked/4`'s transaction — `rollback/1`
  # throws, so returning the updated struct is the only success path.
  defp apply_group_update!(repo, fresh, name, sanitized_slug, params) do
    case DBStorage.update_group(fresh, %{
           name: name,
           slug: sanitized_slug,
           data: merge_group_config(fresh.data, params)
         }) do
      {:ok, updated} -> updated
      {:error, reason} -> repo.rollback(reason)
    end
  end

  # Per-language display-name overrides arrive as a `%{lang => name}` map (form
  # inputs named `group[name_i18n][<lang>]`). Per-key merge over the stored
  # map: a submitted non-blank value sets its key, a submitted BLANK deletes
  # it, and a key the form didn't submit at all is kept — the edit form only
  # renders tabs for ENABLED languages, so a wholesale replace silently wiped
  # the override of any language disabled after it was translated (re-enable
  # and the name was gone). Only touched when submitted, so callers that
  # don't edit the name (or keyword-list callers) leave it intact. Entries
  # with a non-binary value (e.g. a nested map from crafted params) are
  # ignored rather than raising, and each override is capped to the same max
  # length the primary `name` column enforces.
  defp merge_name_i18n(data, params) do
    case Map.fetch(params, "name_i18n") do
      {:ok, translations} when is_map(translations) ->
        merged = Enum.reduce(translations, data["name_i18n"] || %{}, &apply_name_i18n_entry/2)

        if merged == %{},
          do: Map.delete(data, "name_i18n"),
          else: Map.put(data, "name_i18n", merged)

      _ ->
        data
    end
  end

  defp apply_name_i18n_entry({lang, value}, acc)
       when (is_binary(lang) or is_atom(lang)) and is_binary(value) do
    key = to_string(lang)

    case clean_name_i18n_entry({lang, value}) do
      [{^key, cleaned}] -> Map.put(acc, key, cleaned)
      [] -> Map.delete(acc, key)
    end
  end

  defp apply_name_i18n_entry(_entry, acc), do: acc

  defp clean_name_i18n_entry({lang, value})
       when (is_binary(lang) or is_atom(lang)) and is_binary(value) do
    case value
         |> String.trim()
         |> Shared.truncate_codepoints(Constants.max_group_name_length()) do
      "" -> []
      trimmed -> [{to_string(lang), trimmed}]
    end
  end

  defp clean_name_i18n_entry(_other), do: []

  # Only touch a key the form actually submitted, so a caller that updates just
  # name/slug (or a keyword-list caller) leaves config untouched.
  defp merge_bool_key(data, params, key) do
    case Map.fetch(params, key) do
      {:ok, value} -> Map.put(data, key, config_flag_to_bool(value))
      :error -> data
    end
  end

  # An unknown enum value is ignored rather than persisted, keeping the column
  # to the whitelist.
  defp merge_enum_key(data, params, key, allowed) do
    case Map.fetch(params, key) do
      {:ok, value} -> if value in allowed, do: Map.put(data, key, value), else: data
      :error -> data
    end
  end

  defp config_flag_to_bool(value) when value in [true, "true", "on"], do: true
  defp config_flag_to_bool(_value), do: false

  @doc """
  Moves a publishing group to trash (soft-delete).

  Sets the group status to "trashed". The group and its posts remain in the
  database and can be restored. Trashed groups are hidden from list_groups/0.
  """
  @spec trash_group(String.t(), keyword() | map()) :: {:ok, String.t()} | {:error, any()}
  def trash_group(slug, opts \\ []) when is_binary(slug) do
    case DBStorage.get_group_by_slug(slug) do
      nil ->
        ActivityLog.log_failed_mutation(
          "publishing.group.trashed",
          ActivityLog.actor_uuid(opts),
          "publishing_group",
          nil,
          %{"slug" => slug, "reason" => "not_found"},
          opts
        )

        {:error, :not_found}

      db_group ->
        case DBStorage.trash_group(db_group) do
          {:ok, _} ->
            ListingCache.invalidate(slug)
            PublishingPubSub.broadcast_group_deleted(slug)
            SitemapRefresh.request()

            ActivityLog.log_manual(
              "publishing.group.trashed",
              ActivityLog.actor_uuid(opts),
              "publishing_group",
              db_group.uuid,
              %{"slug" => slug},
              opts
            )

            {:ok, slug}

          {:error, reason} ->
            ActivityLog.log_failed_mutation(
              "publishing.group.trashed",
              ActivityLog.actor_uuid(opts),
              "publishing_group",
              db_group.uuid,
              %{"slug" => slug},
              opts
            )

            {:error, reason}
        end
    end
  end

  @doc """
  Restores a trashed publishing group.
  """
  @spec restore_group(String.t(), keyword() | map()) :: {:ok, String.t()} | {:error, any()}
  def restore_group(slug, opts \\ []) when is_binary(slug) do
    case DBStorage.get_group_by_slug(slug) do
      nil ->
        ActivityLog.log_failed_mutation(
          "publishing.group.restored",
          ActivityLog.actor_uuid(opts),
          "publishing_group",
          nil,
          %{"slug" => slug, "reason" => "not_found"},
          opts
        )

        {:error, :not_found}

      db_group ->
        # Check if an active group already uses this slug (created while this was trashed)
        active_conflict =
          DBStorage.list_groups("active")
          |> Enum.any?(fn g -> g.slug == slug and g.uuid != db_group.uuid end)

        if active_conflict do
          ActivityLog.log_failed_mutation(
            "publishing.group.restored",
            ActivityLog.actor_uuid(opts),
            "publishing_group",
            db_group.uuid,
            %{"slug" => slug, "reason" => "slug_taken"},
            opts
          )

          {:error, :slug_taken}
        else
          restore_and_broadcast_group(db_group, slug, opts)
        end
    end
  end

  @doc """
  Lists trashed publishing groups.
  """
  @spec list_trashed_groups() :: [map()]
  def list_trashed_groups do
    DBStorage.list_groups("trashed")
    |> Enum.map(&db_group_to_map/1)
  end

  @doc """
  Looks up a publishing group name from its slug.
  """
  @spec group_name(String.t()) :: String.t() | nil
  def group_name(slug) do
    case DBStorage.get_group_by_slug(slug) do
      nil -> nil
      db_group -> db_group.name
    end
  end

  @doc """
  `get_group_mode/1` and `group_name/1` from one read: `{mode, name}`, the
  default mode and `nil` for a slug with no group.
  """
  @spec group_mode_and_name(String.t()) :: {String.t(), String.t() | nil}
  def group_mode_and_name(slug) do
    case DBStorage.get_group_by_slug(slug) do
      nil -> {@default_group_mode, nil}
      db_group -> {db_group.mode, db_group.name}
    end
  end

  @doc """
  Returns the configured post mode for a publishing group slug.
  """
  @spec get_group_mode(String.t()) :: String.t()
  def get_group_mode(group_slug) do
    case request_groups() do
      nil ->
        case DBStorage.get_group_by_slug(group_slug) do
          nil -> @default_group_mode
          db_group -> db_group.mode
        end

      groups ->
        case Enum.find(groups, &(&1["slug"] == group_slug)) do
          nil -> @default_group_mode
          group -> group["mode"]
        end
    end
  end

  @doc """
  Returns the preset content types with their default item names.
  """
  @spec preset_types() :: [map()]
  def preset_types do
    [
      %{type: "blog", label: "Blog", item_singular: "post", item_plural: "posts"},
      %{type: "faq", label: "FAQ", item_singular: "question", item_plural: "questions"},
      %{type: "legal", label: "Legal", item_singular: "document", item_plural: "documents"}
    ]
  end

  @doc """
  Returns the list of valid group type values.
  """
  @spec valid_types() :: [String.t()]
  def valid_types, do: @valid_types

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp create_and_broadcast_group(db_attrs, opts) do
    case DBStorage.create_group(db_attrs) do
      {:ok, db_group} ->
        group = db_group_to_map(db_group)
        PublishingPubSub.broadcast_group_created(group)

        ActivityLog.log_manual(
          "publishing.group.created",
          ActivityLog.actor_uuid(opts),
          "publishing_group",
          db_group.uuid,
          %{"slug" => db_group.slug, "name" => db_group.name, "mode" => db_group.mode},
          opts
        )

        {:ok, group}

      {:error, changeset} ->
        reason = create_error_reason(changeset)
        log_failed_group_create(opts, db_attrs[:name] || "", to_string(reason))
        {:error, reason}
    end
  end

  # Only the slug's unique index is "already exists"; a name over the column
  # width, or any other refused field, said the same and sent the admin
  # looking for a group that isn't there.
  defp create_error_reason(%Ecto.Changeset{errors: errors}) do
    cond do
      Enum.any?(errors, fn {_field, {_msg, meta}} -> meta[:constraint] == :unique end) ->
        :already_exists

      Keyword.has_key?(errors, :name) ->
        :invalid_name

      Keyword.has_key?(errors, :slug) ->
        :invalid_slug

      true ->
        :db_update_failed
    end
  end

  defp after_group_update(old, updated) do
    # A slug rename orphans the old slug's listing cache entry — it leaks in
    # :persistent_term and keeps serving stale data under the old key (L6).
    if old.slug != updated.slug do
      ListingCache.invalidate(old.slug)
      move_render_cache_setting(old.slug, updated.slug)
    end

    if sitemap_changed?(old, updated), do: SitemapRefresh.request()
  end

  # Every URL of the group moves with its slug, and `sitemap_exclude` adds or
  # takes them all out of core's sitemap source.
  defp sitemap_changed?(old, saved) do
    old.slug != saved.slug or
      Map.get(old.data, "sitemap_exclude", false) != Map.get(saved.data, "sitemap_exclude", false)
  end

  defp delete_and_broadcast_group(db_group, slug, opts) do
    case DBStorage.delete_group(db_group) do
      {:ok, _} ->
        ListingCache.invalidate(slug)
        PublishingPubSub.broadcast_group_deleted(slug)
        SitemapRefresh.request()

        ActivityLog.log_manual(
          "publishing.group.deleted",
          ActivityLog.actor_uuid(opts),
          "publishing_group",
          db_group.uuid,
          %{"slug" => slug},
          opts
        )

        {:ok, slug}

      error ->
        ActivityLog.log_failed_mutation(
          "publishing.group.deleted",
          ActivityLog.actor_uuid(opts),
          "publishing_group",
          db_group.uuid,
          %{"slug" => slug},
          opts
        )

        error
    end
  end

  defp restore_and_broadcast_group(db_group, slug, opts) do
    case DBStorage.restore_group(db_group) do
      {:ok, _} ->
        ListingCache.regenerate(slug)
        PublishingPubSub.broadcast_group_created(%{"uuid" => db_group.uuid, "slug" => slug})
        SitemapRefresh.request()

        ActivityLog.log_manual(
          "publishing.group.restored",
          ActivityLog.actor_uuid(opts),
          "publishing_group",
          db_group.uuid,
          %{"slug" => slug},
          opts
        )

        {:ok, slug}

      {:error, reason} ->
        ActivityLog.log_failed_mutation(
          "publishing.group.restored",
          ActivityLog.actor_uuid(opts),
          "publishing_group",
          db_group.uuid,
          %{"slug" => slug},
          opts
        )

        {:error, reason}
    end
  end

  # `add_group` validates inputs synchronously before reaching the DB —
  # all four early-return branches log a `db_pending: true` audit row so
  # the audit trail captures the user-initiated action even when the
  # input never made it to a row. The submitted name itself stays out:
  # activity metadata is PII-safe keys only, and a refused name is
  # free text of any length.
  defp log_failed_group_create(opts, name_attempt, reason) do
    ActivityLog.log_failed_mutation(
      "publishing.group.created",
      ActivityLog.actor_uuid(opts),
      "publishing_group",
      nil,
      %{"name_length" => String.length(name_attempt), "reason" => reason},
      opts
    )
  end

  defp extract_and_validate_name(db_group, params) do
    name =
      params
      |> get_option(:name)
      |> case do
        nil -> db_group.name
        value when is_binary(value) -> String.trim(value)
        # A crafted `group[name][x]=1` arrives as a map: `to_string/1` on it
        # raised and 500'd the update. Read as blank, which the validation
        # below refuses.
        _other -> ""
      end

    if name == "", do: {:error, :invalid_name}, else: {:ok, name}
  end

  defp extract_and_validate_slug(db_group, params, name) do
    desired_slug =
      params
      |> get_option(:slug)
      |> case do
        nil -> db_group.slug
        value when is_binary(value) -> String.trim(value)
        # A crafted `group[slug][x]=1` arrives as a map: ignored, not a 500.
        _other -> db_group.slug
      end

    cond do
      desired_slug == "" ->
        auto_slug = Publishing.slugify(name)

        if valid_group_slug?(auto_slug),
          do: {:ok, auto_slug},
          else: {:error, :invalid_slug}

      # A group keeps the slug it has, even one created before the admin route
      # segments were refused.
      desired_slug == db_group.slug ->
        {:ok, desired_slug}

      valid_group_slug?(desired_slug) ->
        {:ok, desired_slug}

      true ->
        {:error, :invalid_slug}
    end
  end

  # The literal segments of the admin routes next to `/admin/publishing/:group`
  # (`Routes`): a group with one of these slugs is shadowed by that page, so
  # "New Group" opened the create form instead of its listing, and a group named
  # `categories` routed every post page to the category manager.
  @admin_route_segments ~w(new-group edit-group categories)

  # The first segments of core's own routes that a slug can spell (the ones with
  # an underscore or a dot can't be slugs). `RouterDispatch` rewrites a request
  # whose first segment is a group slug BEFORE the router matches, so a group
  # named "Users" took over `/users/log-in` and nobody could sign in. The list
  # is a copy of core's router; `SlugHelpers.reserved_route_word?/1` covers
  # `admin`, `api`, `assets`, `auth`, `register` and `settings`.
  @core_route_segments ~w(users dashboard profile oauth access push handoff tiles
                          notifications context sitemap sitemaps people mcp
                          maintenance file console llms confirm)

  @doc "The group slugs refused because core or this module's admin serves that segment."
  @spec reserved_group_slugs() :: [String.t()]
  def reserved_group_slugs, do: @admin_route_segments ++ @core_route_segments

  @doc """
  Whether `slug` is the first segment of one of core's own routes, the
  host's renamed admin area (core's `:admin_path`) included, or a reserved
  route word: a group holding such a slug, created before it was refused, is
  never served at the root (`RouterDispatch`) and has no public address
  (`PublicUrl`).
  """
  @spec core_route_segment?(String.t()) :: boolean()
  def core_route_segment?(slug) when is_binary(slug),
    do:
      slug in @core_route_segments or SlugHelpers.reserved_route_word?(slug) or
        "/" <> slug == PhoenixKit.Config.get_admin_path()

  @doc """
  Whether `slug` is well formed but refused as a group slug because the address
  is already taken (this module's admin, core's own routes, a reserved route
  word or a language code). The forms use it to say "reserved" rather than
  "invalid format" for a slug like `users`.
  """
  @spec reserved_group_slug?(String.t() | nil) :: boolean()
  def reserved_group_slug?(slug) when is_binary(slug) do
    slug = String.trim(slug)
    slug != "" and SlugHelpers.matches_shape?(slug) and not valid_group_slug?(slug)
  end

  def reserved_group_slug?(_), do: false

  defp valid_group_slug?(slug) do
    Publishing.valid_slug?(slug) and slug not in @admin_route_segments and
      not core_route_segment?(slug)
  end

  defp db_group_to_map(%{
         uuid: uuid,
         name: name,
         slug: slug,
         mode: mode,
         status: status,
         data: data
       }) do
    %{
      # Row identity — needed by uuid-keyed consumers (the AI-translation
      # pipeline validates resource_uuid as a real UUID; slugs can be renamed).
      "uuid" => uuid,
      "name" => name,
      "slug" => slug,
      "mode" => mode || @default_group_mode,
      "status" => status || "active",
      "type" => Map.get(data, "type", @default_group_type),
      "item_singular" => Map.get(data, "item_singular", @default_item_singular),
      "item_plural" => Map.get(data, "item_plural", @default_item_plural),
      "featured_enabled" => Map.get(data, "featured_enabled", true),
      "featured_layout" => Map.get(data, "featured_layout", @default_featured_layout),
      "featured_style" => Map.get(data, "featured_style", @default_band_style),
      "newest_enabled" => Map.get(data, "newest_enabled", false),
      "newest_layout" => Map.get(data, "newest_layout", @default_newest_layout),
      "newest_style" => Map.get(data, "newest_style", @default_band_style),
      "scrollbar_style" => Map.get(data, "scrollbar_style", @default_scrollbar_style),
      "scroll_progress_enabled" => Map.get(data, "scroll_progress_enabled", false),
      "scroll_headings_enabled" => Map.get(data, "scroll_headings_enabled", false),
      "scroll_timeline_enabled" => Map.get(data, "scroll_timeline_enabled", false),
      "scroll_timeline_granularity" =>
        Map.get(data, "scroll_timeline_granularity", @default_timeline_granularity),
      "listing_sort" => Map.get(data, "listing_sort", @default_listing_sort),
      "listing_layout" => Map.get(data, "listing_layout", @default_listing_layout),
      "show_breadcrumbs" => Map.get(data, "show_breadcrumbs", false),
      "post_date_position" => Map.get(data, "post_date_position", @default_post_date_position),
      "post_width" => Map.get(data, "post_width", @default_post_width),
      "notes_style" => Map.get(data, "notes_style", @default_notes_style),
      "show_featured_image" => Map.get(data, "show_featured_image", false),
      "show_reading_time" => Map.get(data, "show_reading_time", false),
      "show_post_count" => Map.get(data, "show_post_count", false),
      "show_top_back_link" => Map.get(data, "show_top_back_link", true),
      "listing_image_links" => Map.get(data, "listing_image_links", true),
      "listing_animations" => Map.get(data, "listing_animations", true),
      "show_prev_next" => Map.get(data, "show_prev_next", false),
      "search_enabled" => Map.get(data, "search_enabled", false),
      "show_categories" => Map.get(data, "show_categories", false),
      "category_chips_position" =>
        Map.get(data, "category_chips_position", @default_category_chips_position),
      "related_posts" => Map.get(data, "related_posts", @default_related_posts),
      "listing_show_categories" => Map.get(data, "listing_show_categories", false),
      "listing_category_filter" => Map.get(data, "listing_category_filter", false),
      "public_listing" => Map.get(data, "public_listing", @default_public_listing),
      "views_enabled" => Map.get(data, "views_enabled", false),
      "show_view_counts" => Map.get(data, "show_view_counts", false),
      "comments_enabled" => Map.get(data, "comments_enabled", false),
      # Read by core's Sitemap source (`group["sitemap_exclude"]`) off this
      # very map — keep the key top-level, not nested under "settings".
      "sitemap_exclude" => Map.get(data, "sitemap_exclude", false),
      "name_i18n" => name_i18n_map(data)
    }
  end

  defp name_i18n_map(data) do
    case Map.get(data, "name_i18n") do
      map when is_map(map) -> map
      _ -> %{}
    end
  end

  @doc """
  Resolves a group's display name in `lang` from a group MAP (the public-side
  shape produced by `db_group_to_map/1`), falling back to the primary-language
  `"name"` when there's no translation. Mirrors
  `PublishingGroup.translated_name/2` for the struct.
  """
  @spec translated_group_name(map(), String.t() | nil) :: String.t() | nil
  def translated_group_name(group, lang) when is_map(group) do
    translations = name_i18n_map(group)
    PublishingGroup.resolve_name_translation(translations, lang) || group["name"]
  end

  defp derive_requested_slug(nil, fallback_name) do
    slugified = Publishing.slugify(fallback_name)
    if slugified == "", do: {:error, :invalid_slug}, else: {:ok, slugified}
  end

  defp derive_requested_slug(slug, fallback_name) when is_binary(slug) do
    trimmed = slug |> String.trim()

    cond do
      trimmed == "" ->
        slugified = Publishing.slugify(fallback_name)
        if slugified == "", do: {:error, :invalid_slug}, else: {:ok, slugified}

      valid_group_slug?(trimmed) ->
        {:ok, trimmed}

      true ->
        {:error, :invalid_slug}
    end
  end

  defp derive_requested_slug(_other, fallback_name) do
    slugified = Publishing.slugify(fallback_name)
    if slugified == "", do: {:error, :invalid_slug}, else: {:ok, slugified}
  end

  # Check if explicit slug already exists (only when preferred_slug is provided)
  defp check_slug_availability(slug, taken, preferred_slug) when not is_nil(preferred_slug) do
    if slug in taken, do: {:error, :already_exists}, else: :ok
  end

  defp check_slug_availability(_slug, _taken, nil), do: :ok

  # `taken` is EVERY slug, trashed groups included — see
  # `DBStorage.all_group_slugs/0` for why filtering to active broke creates.
  #
  # A slug DERIVED from the name also clears `valid_slug?/1`: only the explicit
  # branch of `derive_requested_slug/2` ran it, so nothing checked what the
  # generator produced. Rejecting a legitimate group name over its derived slug
  # would be the wrong answer, so a disallowed slug is treated like a taken one
  # and the loop suffixes past it.
  #
  # Core's `ensure_unique/3` rather than a local loop: the previous one recursed
  # on the SUFFIXED slug, so a third "Same Name" got `same-name-2-3` instead of
  # `same-name-3`. It also respects the length ceiling, trimming the base to make
  # room for the suffix instead of overflowing `validate_length(:slug, ...)`.
  defp ensure_unique_slug(slug, taken) do
    Slug.ensure_unique(slug, &(&1 in taken or not valid_group_slug?(&1)),
      max_length: Constants.max_group_slug_length()
    )
  end

  defp normalize_mode(mode) when is_binary(mode) do
    mode
    |> String.downcase()
    |> case do
      "slug" -> "slug"
      "timestamp" -> "timestamp"
      _ -> nil
    end
  end

  defp normalize_mode(mode) when is_atom(mode), do: normalize_mode(Atom.to_string(mode))
  defp normalize_mode(_), do: nil

  # The default only when no mode was given: an unknown one (`"slugs"`) is
  # `:invalid_mode`, not a timestamp group, because the mode can never change.
  defp normalize_mode_with_default(mode) when mode in [nil, ""], do: @default_group_mode
  defp normalize_mode_with_default(mode), do: normalize_mode(mode)

  # Normalize and validate type
  # Preset types are passed through, custom types are validated and normalized
  defp normalize_type(nil), do: @default_group_type

  defp normalize_type(type) when is_binary(type) do
    trimmed = String.trim(type)
    downcased = String.downcase(trimmed)

    cond do
      # Preset type - pass through as-is
      downcased in @preset_types ->
        downcased

      # Empty after trim - use default
      trimmed == "" ->
        @default_group_type

      # Custom type - validate format
      true ->
        # Normalize: downcase, replace spaces/underscores with hyphens
        normalized =
          downcased
          |> String.replace(~r/[\s_]+/, "-")
          |> String.replace(~r/[^a-z0-9-]/, "")
          |> String.slice(0, 32)

        # Validate against type regex
        if Regex.match?(@type_regex, normalized) do
          normalized
        else
          nil
        end
    end
  end

  defp normalize_type(type) when is_atom(type), do: normalize_type(Atom.to_string(type))
  defp normalize_type(_), do: nil

  # Get default item names for a type
  defp default_item_names(type) do
    Map.get(@type_item_names, type, {@default_item_singular, @default_item_plural})
  end

  # Normalize item name, using default if nil/empty
  defp normalize_item_name(nil, default), do: default
  defp normalize_item_name("", default), do: default

  defp normalize_item_name(name, default) when is_binary(name) do
    trimmed = String.trim(name)
    if trimmed == "", do: default, else: trimmed
  end

  defp normalize_item_name(_, default), do: default

  @doc false
  defdelegate get_option(opts, key), to: Shared
end
