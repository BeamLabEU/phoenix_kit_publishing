defmodule PhoenixKit.Modules.Publishing.Posts do
  @moduledoc """
  Post CRUD operations for the Publishing module.

  Handles creating, reading, updating, and trashing posts,
  as well as slug/version/language extraction and timestamp management.

  Posts are routing shells — versions are the source of truth for status,
  published_at, and metadata (featured_image, tags, seo, description).
  Content rows hold per-language title + body + url_slug.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias PhoenixKit.Modules.Languages.DialectMapper
  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.ActivityLog
  alias PhoenixKit.Modules.Publishing.Categories
  alias PhoenixKit.Modules.Publishing.Collab
  alias PhoenixKit.Modules.Publishing.Constants

  @status_published Constants.status_published()

  @timestamp_modes Constants.timestamp_modes()
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.DBStorage.Mapper
  alias PhoenixKit.Modules.Publishing.Errors
  alias PhoenixKit.Modules.Publishing.Hashtags
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.ListingCache
  alias PhoenixKit.Modules.Publishing.PostAccess
  alias PhoenixKit.Modules.Publishing.PublishingContent
  alias PhoenixKit.Modules.Publishing.PublishingPost
  alias PhoenixKit.Modules.Publishing.PublishingVersion
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.SitemapRefresh
  alias PhoenixKit.Modules.Publishing.SlugHelpers
  alias PhoenixKit.Modules.Publishing.StaleFixer
  alias PhoenixKit.Utils.Date, as: UtilsDate

  # Suppress dialyzer false positives for pattern matches
  @dialyzer {:nowarn_function, create_post: 2}

  @doc """
  Returns true when the given post is a DB-backed post (has a UUID).
  """
  @spec db_post?(map()) :: boolean()
  def db_post?(post), do: not is_nil(post[:uuid])

  @doc """
  Counts the PUBLIC posts on a date (no access rule) — the count that decides
  whether a timestamp post's URL needs its time segment. A protected post is
  left out: counted, it would give a public sibling's URL a time segment and
  so tell every reader a hidden post shares the date (a protected post's own
  URL always carries its time, `PublishingHTML.build_post_url/4`).
  """
  @spec count_posts_on_date(String.t(), Date.t() | String.t()) :: non_neg_integer()
  def count_posts_on_date(group_slug, date) do
    date = if is_binary(date), do: Date.from_iso8601!(date), else: date

    group_slug
    |> DBStorage.list_posts_timestamp_mode(Constants.status_published(), date: date)
    |> reject_protected()
    |> Enum.map(&(Time.to_string(&1.post_time) |> String.slice(0, 5)))
    |> Enum.uniq()
    |> length()
  rescue
    e ->
      Logger.warning(
        "[Publishing] count_posts_on_date failed for #{group_slug}/#{date}: #{inspect(e)}"
      )

      0
  end

  @doc "Lists time values for posts on a specific date."
  @spec list_times_on_date(String.t(), Date.t() | String.t()) :: [String.t()]
  def list_times_on_date(group_slug, date) do
    date = if is_binary(date), do: Date.from_iso8601!(date), else: date

    group_slug
    |> DBStorage.list_posts_timestamp_mode(Constants.status_published(), date: date)
    |> Enum.map(&(Time.to_string(&1.post_time) |> String.slice(0, 5)))
    |> Enum.uniq()
    |> Enum.sort()
  rescue
    e ->
      Logger.warning(
        "[Publishing] list_times_on_date failed for #{group_slug}/#{date}: #{inspect(e)}"
      )

      []
  end

  @doc """
  The times on `date` ANY reader can open: `list_times_on_date/2` without the
  posts still scheduled ahead and without protected posts (access rules). A
  date-only URL resolves through this, so with two embargoed or protected
  posts on a date it does not redirect to (and so reveal) the first one's
  time. `list_protected_posts_on_date/2` lists the others, for a caller that
  authorizes each one itself.
  """
  @spec list_public_times_on_date(String.t(), Date.t() | String.t()) :: [String.t()]
  def list_public_times_on_date(group_slug, date) do
    group_slug
    |> live_timestamp_posts_on_date(date)
    |> reject_protected()
    |> Enum.map(&(Time.to_string(&1.post_time) |> String.slice(0, 5)))
    |> Enum.uniq()
    |> Enum.sort()
  rescue
    e ->
      Logger.warning(
        "[Publishing] list_public_times_on_date failed for #{group_slug}: #{inspect(e)}"
      )

      []
  end

  @doc """
  The live (published, not scheduled ahead) posts on `date` that have access
  rules, as `PublishingPost` rows — what the date-only route may still
  resolve to for a reader it authorizes post by post, when the date has no
  public post at all.
  """
  @spec list_protected_posts_on_date(String.t(), Date.t() | String.t()) :: [map()]
  def list_protected_posts_on_date(group_slug, date) do
    posts = live_timestamp_posts_on_date(group_slug, date)
    protected = protected_uuids(posts)
    Enum.filter(posts, &Map.has_key?(protected, &1.uuid))
  rescue
    e ->
      Logger.warning(
        "[Publishing] list_protected_posts_on_date failed for #{group_slug}: #{inspect(e)}"
      )

      []
  end

  defp live_timestamp_posts_on_date(group_slug, date) do
    date = if is_binary(date), do: Date.from_iso8601!(date), else: date

    group_slug
    |> DBStorage.list_posts_timestamp_mode(Constants.status_published(), date: date)
    |> Enum.reject(
      &Constants.scheduled_ahead?(%{mode: "timestamp", date: &1.post_date, time: &1.post_time})
    )
  end

  defp reject_protected(posts) do
    protected = protected_uuids(posts)
    Enum.reject(posts, &Map.has_key?(protected, &1.uuid))
  end

  defp protected_uuids(posts) do
    posts |> Enum.map(& &1.uuid) |> PostAccess.protected_post_uuids()
  end

  @doc """
  Finds a published post by URL slug — the public routing path. Drafts
  do NOT resolve through this lookup; use `find_by_url_slug_any_version/3`
  for admin/self-healing flows that need to see drafts.
  """
  @spec find_by_url_slug(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :cache_miss}
  def find_by_url_slug(group_slug, language, url_slug) do
    case find_content_with_stale_retry(
           group_slug,
           language,
           url_slug,
           &DBStorage.find_by_url_slug/3
         ) do
      nil -> {:error, :not_found}
      content -> {:ok, db_content_to_post_map(content)}
    end
  end

  @doc """
  Finds a post by URL slug, INCLUDING unpublished drafts. Internal use only —
  the stale-language self-healing flow (`StaleFixer`) and slug-uniqueness
  collision checks (`SlugHelpers.url_slug_exists?`) need to surface drafts
  so they can normalize / reject duplicates before publish. Never call this
  from a public route handler.
  """
  @spec find_by_url_slug_any_version(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :cache_miss}
  def find_by_url_slug_any_version(group_slug, language, url_slug) do
    case find_content_with_stale_retry(
           group_slug,
           language,
           url_slug,
           &DBStorage.find_by_url_slug_any_version/3
         ) do
      nil -> {:error, :not_found}
      content -> {:ok, db_content_to_post_map(content)}
    end
  end

  @doc """
  Finds a post by a previous URL slug (for 301 redirects).
  """
  @spec find_by_previous_url_slug(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :cache_miss}
  def find_by_previous_url_slug(group_slug, language, url_slug) do
    case find_content_with_stale_retry(
           group_slug,
           language,
           url_slug,
           &DBStorage.find_by_previous_url_slug/3
         ) do
      nil -> {:error, :not_found}
      content -> {:ok, db_content_to_post_map(content)}
    end
  end

  defp find_content_with_stale_retry(group_slug, language, url_slug, finder)
       when is_function(finder, 3) do
    case finder.(group_slug, language, url_slug) do
      nil ->
        retry_stale_slug_lookup(group_slug, language, url_slug, finder)

      content ->
        content
    end
  end

  defp retry_stale_slug_lookup(group_slug, language, url_slug, finder) do
    legacy_language = legacy_base_language(language)

    with legacy when is_binary(legacy) <- legacy_language,
         legacy_content when not is_nil(legacy_content) <- finder.(group_slug, legacy, url_slug),
         %_{version: %{post: db_post}} <- legacy_content do
      StaleFixer.fix_stale_post(db_post)
      finder.(group_slug, language, url_slug)
    else
      _ -> nil
    end
  end

  defp legacy_base_language(language) when is_binary(language) do
    base_language = DialectMapper.extract_base(language)
    if base_language != language, do: base_language, else: nil
  end

  defp legacy_base_language(_), do: nil

  @doc """
  Lists posts for a given publishing group slug.

  Queries the database directly via DBStorage. Without a language (the admin)
  each map describes the newest revision, for editing. With one — core's
  Sitemap passes the language it is building — a live post's URL fields
  (`available_languages`, `language_slugs`, `url_slug`) are its LIVE version's:
  a draft that renamed a slug or added a language used to put a URL in the
  sitemap that 404s, and drop the live one.
  """
  @spec list_posts(String.t(), String.t() | nil) :: [map()]
  def list_posts(group_slug, preferred_language \\ nil)

  def list_posts(group_slug, language) when is_binary(language),
    do:
      group_slug |> DBStorage.list_posts_with_metadata(nil, public_urls: true) |> mark_protected()

  def list_posts(group_slug, _language),
    do: group_slug |> DBStorage.list_posts_with_metadata() |> mark_protected()

  # A post with access rules carries `access_protected: true` and
  # `metadata.sitemap_exclude: true`: core's Sitemap source reads this list
  # and leaves an excluded post out, so a protected URL never reaches the
  # sitemap; the admin listing shows the lock from the same flag. A public
  # post's map is untouched.
  defp mark_protected(posts) do
    protected =
      try do
        posts
        |> Enum.map(& &1[:uuid])
        |> Enum.filter(&is_binary/1)
        |> PostAccess.protected_post_uuids()
      rescue
        # Only a missing table (V4 not run yet) means nothing is protected;
        # any other error raises rather than hand core's sitemap every
        # protected post as public.
        error in Postgrex.Error ->
          if error.postgres[:code] == :undefined_table,
            do: %{},
            else: reraise(error, __STACKTRACE__)
      end

    if map_size(protected) == 0,
      do: posts,
      else: Enum.map(posts, &mark_if_protected(&1, protected))
  end

  defp mark_if_protected(post, protected) do
    if Map.has_key?(protected, post[:uuid]) do
      post
      |> Map.put(:access_protected, true)
      |> Map.update(:metadata, %{sitemap_exclude: true}, &Map.put(&1, :sitemap_exclude, true))
    else
      post
    end
  end

  @doc "Lists posts filtered by status (e.g. 'trashed', 'published')."
  @spec list_posts_by_status(String.t(), String.t()) :: [map()]
  def list_posts_by_status(group_slug, status) do
    DBStorage.list_posts_with_metadata(group_slug, status)
  end

  @doc "Lists raw DB post records for a group, optionally filtered by status."
  @spec list_raw_posts(String.t(), String.t() | nil) :: [struct()]
  def list_raw_posts(group_slug, status \\ nil) do
    if status,
      do: DBStorage.list_posts(group_slug, status),
      else: DBStorage.list_posts(group_slug)
  end

  @doc """
  Creates a new post for the given publishing group using the current timestamp.
  """
  @spec create_post(String.t(), map() | keyword()) :: {:ok, map()} | {:error, any()}
  def create_post(group_slug, opts \\ %{}) do
    case create_post_in_db(group_slug, opts) do
      {:ok, post} = result ->
        ActivityLog.log_manual(
          "publishing.post.created",
          ActivityLog.actor_uuid(opts),
          "publishing_post",
          post[:uuid] || post[:db_uuid],
          %{
            "group_slug" => group_slug,
            "slug" => post[:slug],
            "mode" => to_string(post[:mode] || "")
          },
          opts
        )

        result

      other ->
        ActivityLog.log_failed_mutation(
          "publishing.post.created",
          ActivityLog.actor_uuid(opts),
          "publishing_post",
          nil,
          %{"group_slug" => group_slug},
          opts
        )

        other
    end
  end

  @import_version_keys ~w(description seo_title excerpt featured featured_image_uuid
                           og_title og_description og_image_uuid sitemap_exclude version_label)

  @doc """
  Creates a post with everything it carries, in one call: for an importer, a
  migration from another CMS, or a site that writes posts from code. See
  `PhoenixKit.Modules.Publishing.import_post/3` for the attrs and options.
  """
  @spec import_post(String.t(), map(), map() | keyword()) :: {:ok, map()} | {:error, term()}
  def import_post(group_slug, attrs, opts \\ %{}) when is_map(attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
    opts = Map.new(opts)

    with :ok <- check_import_shapes(attrs),
         :ok <- check_import_title(attrs, opts),
         {:ok, published_at} <- import_published_at(attrs["published_at"]),
         {:ok, category_uuids} <- import_category_uuids(group_slug, attrs),
         {:ok, post} <-
           create_post(
             group_slug,
             Map.merge(opts, Map.take(attrs, ~w(title content slug)) |> atomize_create())
           ),
         :ok <- backdate(group_slug, post, published_at),
         {:ok, post} <- read_post_by_uuid(post[:uuid]),
         {:ok, _} <-
           update_post(
             group_slug,
             post,
             import_version_params(attrs, category_uuids),
             Map.put(opts, :publish, false)
           ),
         :ok <- maybe_publish_import(group_slug, post, Map.get(opts, :publish, true), opts) do
      read_post_by_uuid(post[:uuid])
    end
  end

  # Every attr's shape is checked before anything is written, so a bad one
  # never leaves a half-made post behind. Text must be storable too: Postgres
  # refuses a NUL byte and JSON invalid UTF-8, and either one used to fail
  # the import after its post was created (a retrying importer then made a
  # duplicate per attempt).
  @import_text_keys ~w(title content slug description seo_title excerpt featured_image_uuid
                       og_title og_description og_image_uuid version_label)

  defp check_import_shapes(attrs) do
    checks = [
      Enum.all?(@import_text_keys, &storable_text?(attrs[&1])),
      is_nil(attrs["og"]) or
        (is_map(attrs["og"]) and Enum.all?(Map.values(attrs["og"]), &storable_text?/1)),
      Enum.all?(~w(category_slugs category_uuids), &string_list?(attrs[&1])),
      is_nil(attrs["custom_fields"]) or is_map(attrs["custom_fields"]) or
        is_list(attrs["custom_fields"])
    ]

    if Enum.all?(checks), do: :ok, else: {:error, :invalid_format}
  end

  defp storable_text?(nil), do: true

  defp storable_text?(text) when is_binary(text),
    do: String.valid?(text) and not String.contains?(text, <<0>>)

  defp storable_text?(_other), do: false

  # Publishing needs a title (`:title_required`); known before the post exists.
  defp check_import_title(attrs, opts) do
    title = attrs["title"]

    if Map.get(opts, :publish, true) != false and (is_nil(title) or String.trim(title) == ""),
      do: {:error, :title_required},
      else: :ok
  end

  defp string_list?(nil), do: true
  defp string_list?(list) when is_list(list), do: Enum.all?(list, &is_binary/1)
  defp string_list?(_other), do: false

  defp atomize_create(attrs),
    do: Map.new(attrs, fn {key, value} -> {String.to_existing_atom(key), value} end)

  defp import_published_at(nil), do: {:ok, nil}
  defp import_published_at(%DateTime{} = at), do: {:ok, DateTime.truncate(at, :second)}

  defp import_published_at(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _offset} -> {:ok, DateTime.truncate(dt, :second)}
      _ -> {:error, :invalid_published_at}
    end
  end

  defp import_published_at(_at), do: {:error, :invalid_published_at}

  # Categories by uuid ("category_uuids") or by slug ("category_slugs"); a slug
  # the group does not have refuses the import before anything is written.
  defp import_category_uuids(group_slug, attrs) do
    slugs = List.wrap(attrs["category_slugs"])
    uuids = List.wrap(attrs["category_uuids"])

    if slugs == [] do
      {:ok, uuids}
    else
      by_slug = Map.new(Categories.list_categories(group_slug), &{&1.slug, &1.uuid})

      case Enum.reject(slugs, &Map.has_key?(by_slug, &1)) do
        [] -> {:ok, Enum.uniq(uuids ++ Enum.map(slugs, &Map.fetch!(by_slug, &1)))}
        _missing -> {:error, :category_not_found}
      end
    end
  end

  defp import_version_params(attrs, category_uuids) do
    attrs
    |> Map.take(@import_version_keys)
    |> Map.merge(import_og(attrs))
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> put_unless_empty("category_uuids", category_uuids)
    |> put_present(attrs, "custom_fields")
  end

  # `og: %{title, description, image_uuid}`, or the flat og_* keys (which win).
  defp import_og(attrs) do
    og = Map.new(attrs["og"] || %{}, fn {key, value} -> {to_string(key), value} end)

    %{
      "og_title" => attrs["og_title"] || og["title"],
      "og_description" => attrs["og_description"] || og["description"],
      "og_image_uuid" => attrs["og_image_uuid"] || og["image_uuid"]
    }
  end

  defp put_unless_empty(params, _key, []), do: params
  defp put_unless_empty(params, key, value), do: Map.put(params, key, value)

  defp put_present(params, attrs, key) do
    if Map.has_key?(attrs, key), do: Map.put(params, key, attrs[key]), else: params
  end

  # A past (or future) publish time: the version's published_at is the
  # instant given; a timestamp post's URL minute is that instant on the
  # site's wall clock, or the nearest free minute around it (earlier first,
  # see find_available_timestamp/4).
  defp backdate(_group_slug, _post, nil), do: :ok

  defp backdate(group_slug, post, %DateTime{} = published_at) do
    db_post = DBStorage.get_post_by_uuid(post[:uuid])
    version = DBStorage.get_version(post[:uuid], 1)

    with {:ok, _} <- DBStorage.update_version(version, %{published_at: published_at}),
         {:ok, _} <- backdate_slot(group_slug, db_post, published_at) do
      :ok
    end
  end

  # Another post can take the chosen minute between the search and the
  # update (two imports at once): the unique index refuses it, and the search
  # runs again, a few times.
  defp backdate_slot(group_slug, db_post, published_at, attempt \\ 1)

  defp backdate_slot(group_slug, %{mode: "timestamp"} = db_post, published_at, attempt) do
    wall = shift_to_site_timezone(published_at)
    time = %Time{hour: wall.hour, minute: wall.minute, second: 0, microsecond: {0, 0}}

    {date, time} =
      find_available_timestamp(group_slug, DateTime.to_date(wall), time, db_post.uuid)

    case DBStorage.update_post(db_post, %{post_date: date, post_time: time}) do
      {:error, %Ecto.Changeset{} = changeset} when attempt < 5 ->
        if slot_taken_error?(changeset),
          do: backdate_slot(group_slug, db_post, published_at, attempt + 1),
          else: {:error, changeset}

      result ->
        result
    end
  end

  defp backdate_slot(_group_slug, db_post, _published_at, _attempt), do: {:ok, db_post}

  # Only the slot's own index: a backdate writes nothing else that is unique.
  defp slot_taken_error?(changeset) do
    Enum.any?(changeset.errors, fn {_field, {_message, meta}} ->
      meta[:constraint] == :unique and
        meta[:constraint_name] == "idx_publishing_posts_group_date_time_unique"
    end)
  end

  defp maybe_publish_import(_group_slug, _post, false, _opts), do: :ok

  defp maybe_publish_import(group_slug, post, _publish, opts) do
    publish_opts = Enum.reject([actor_uuid: ActivityLog.actor_uuid(opts)], &is_nil(elem(&1, 1)))
    Publishing.Versions.publish_version(group_slug, post[:uuid], 1, publish_opts)
  end

  @doc """
  Reads a post by its database UUID.

  Resolves the UUID to a group slug and post slug, then delegates to `read_post/4`.
  Invalid version/language params gracefully fall back to latest/primary.
  """
  @spec read_post_by_uuid(String.t(), String.t() | nil, integer() | nil) ::
          {:ok, map()} | {:error, any()}
  def read_post_by_uuid(post_uuid, language \\ nil, version \\ nil) do
    # A malformed uuid raises Ecto.Query.CastError out of repo.get — the
    # admin PostShow/Preview LVs and public version paths reach here with
    # user-controlled identifiers, and the crash took the whole LV down
    # instead of flashing "Post not found". (The trash/restore path casts
    # first; the update path already whitelists CastError.)
    case Ecto.UUID.cast(post_uuid) do
      {:ok, _} -> do_read_post_by_uuid(post_uuid, language, version)
      :error -> {:error, :not_found}
    end
  end

  @doc """
  Resolves the posts a rendered page mentions (`[[post:UUID|…]]`) to their
  public post maps, keyed by uuid — only the targets a public reader could
  open right now (not trashed, group active, active version published, not
  scheduled ahead). A target missing from the map degrades to plain text.

  Batched: two queries for the whole page, however many mentions it has.
  `read_post_by_uuid/2` per target cost ~six each, on every public request
  (mentions resolve AFTER the render cache so a renamed target can never
  leave a stale href). Language fallback matches the read path: requested
  dialect → site default → first available, via `DBStorage.resolve_content/2`.
  """
  @spec resolve_link_targets([String.t()], String.t() | nil) :: %{String.t() => map()}
  def resolve_link_targets(uuids, language) do
    # Every settings read is hoisted out of the per-target loop — the batch
    # is only a batch if nothing inside it scales with the target count.
    resolved_language = resolve_language_to_dialect(language)
    default_language = LanguageHelpers.get_primary_language()
    now = DateTime.utc_now()
    tz = Constants.site_tz()

    uuids
    |> Enum.uniq()
    |> DBStorage.list_published_link_targets()
    |> Enum.flat_map(&public_link_target(&1, resolved_language, default_language, now, tz))
    |> Map.new()
  end

  # `[{uuid, post}]` for a target a public reader can open right now, `[]`
  # otherwise — the row is already published and un-trashed (the query saw
  # to that); what's left is a content row to render and the schedule gate.
  defp public_link_target({db_post, version, contents}, language, default_language, now, tz) do
    with %{} = content <- DBStorage.resolve_content(contents, language, default_language),
         post = Mapper.to_post_map(db_post, version, content, contents, [version]),
         false <- Constants.scheduled_ahead?(post, now, tz) do
      [{db_post.uuid, post}]
    else
      _ -> []
    end
  end

  defp do_read_post_by_uuid(post_uuid, language, version) do
    case DBStorage.get_post_by_uuid(post_uuid, [:group]) do
      nil ->
        {:error, :not_found}

      db_post ->
        db_post = StaleFixer.fix_stale_post(db_post)
        group_slug = db_post.group.slug
        resolved_language = resolve_language_to_dialect(language)
        version_number = if version, do: normalize_version_number(version), else: nil

        if db_post.post_date && db_post.post_time do
          DBStorage.read_post_by_datetime(
            group_slug,
            db_post.post_date,
            db_post.post_time,
            resolved_language,
            version_number
          )
        else
          DBStorage.read_post(group_slug, db_post.slug, resolved_language, version_number)
        end
    end
  rescue
    e in [Ecto.QueryError, DBConnection.ConnectionError] ->
      Logger.warning("[Publishing] read_post_by_uuid failed for #{post_uuid}: #{inspect(e)}")
      {:error, :not_found}
  end

  @doc """
  Reads an existing post.

  For slug-mode groups, accepts an optional version parameter.
  If version is nil, reads the latest version.

  Reads from the database.
  """
  @spec read_post(String.t(), String.t(), String.t() | nil, integer() | nil) ::
          {:ok, map()} | {:error, any()}
  def read_post(group_slug, identifier, language \\ nil, version \\ nil) do
    read_post_from_db(group_slug, identifier, language, version)
  end

  @doc """
  Updates a post in the database.

  ## Publishing through a save

  `"status" => "published"` in `params` publishes the saved version: the
  content is saved first, then `Versions.publish_version/4` makes it the
  live one (archiving any other published version, under the post's lock).
  The post that comes back carries the published status.

  It used to be dropped without a word — the status is never *written* by
  a save, because which version is live is decided in one place — so a
  caller that built a post through this function and asked for it
  published got `{:ok, post}` and a draft. An AI agent writing a post
  through the API did exactly that.

  A post that cannot go live is usually refused by the save itself, before
  anything is written — a blank title on the primary language is
  `{:error, :title_required}`. When the content does save and the publish
  is then refused (saving a translation while the primary language still
  has no title, for one), the answer is
  `{:error, {:publish_failed, reason}}`: the save stands, the post is
  still a draft, and the caller is told so rather than told `:ok`.

  ## Options

    * `:publish` — pass `false` to save only, even when the params ask for
      `"published"`. The editor does: it saves a whole form (a snapshot of
      what the page knew when it loaded, which may say "published" about a
      version unpublished since) and publishes as its own, deliberate step.
    * `:scope`, `:actor_uuid` — who is doing it, for the audit fields and
      the activity log.
    * `:source_id` — passed to the publish broadcast, so the sender can
      ignore its own message.
    * `:skip_broadcast` — do not broadcast the update.
    * `:locked_check` — `fn locked_post, version -> :ok | {:error, term}`. Runs
      inside the transaction, after the post row lock and the fresh version
      read, before the slug is resolved. `{:error, reason}` rolls the save back
      and is returned as `{:error, reason}`; if the post row is gone the answer
      is `{:error, :not_found}` and the hook does not run. It must not raise.
  """
  @spec update_post(String.t(), map(), map(), map() | keyword()) ::
          {:ok, map()} | {:error, any()}
  def update_post(group_slug, post, params, opts \\ %{}) do
    # Normalize opts to map (callers may pass keyword list or map)
    opts_map = if Keyword.keyword?(opts), do: Map.new(opts), else: opts

    audit_meta =
      opts_map
      |> Shared.get_option(:scope)
      |> Shared.audit_metadata(:update)

    locked_check = Shared.get_option(opts_map, :locked_check)

    result =
      write_through_live_room(post, params, fn ->
        update_post_in_db(group_slug, post, params, audit_meta, locked_check)
      end)

    case result do
      {:ok, updated_post} ->
        ListingCache.regenerate(group_slug)
        if sitemap_changed?(post, updated_post), do: SitemapRefresh.request()
        notify_moved_live_room(updated_post, post, params)

        unless Map.get(opts_map, :skip_broadcast, false) do
          PublishingPubSub.broadcast_post_updated(group_slug, updated_post)
        end

        ActivityLog.log_manual(
          "publishing.post.updated",
          actor_uuid_for_log(opts_map, audit_meta),
          "publishing_post",
          updated_post[:uuid] || post[:uuid],
          %{
            "group_slug" => group_slug,
            "slug" => updated_post[:slug] || post[:slug],
            "language" => updated_post[:language] || post[:language]
          },
          opts_map
        )

      _ ->
        ActivityLog.log_failed_mutation(
          "publishing.post.updated",
          actor_uuid_for_log(opts_map, audit_meta),
          "publishing_post",
          post[:uuid],
          %{
            "group_slug" => group_slug,
            "slug" => post[:slug],
            "language" => post[:language]
          },
          opts_map
        )
    end

    maybe_publish_after_save(result, group_slug, post, params, opts_map, audit_meta)
  end

  @doc """
  Writes the body of one language of one version, and nothing else — the
  live-editing store's flush (`Publishing.Collab.Store`).

  Only the `content` column moves (with `updated_at`), plus what is derived
  from the body: the version's tags, the group listing and the
  `:post_updated` broadcast. Title, slug and every other field stay as the row
  has them; they are saved field by field by the editor.

  `expected` is what the writer saw: `nil` skips the check, a string is the
  body it last read, and a list holds the digests (`Collab.Store.digest/1`)
  of every text the room has held since it last agreed with the row. When
  the row holds something else — an AI translation, the machine API or an
  import replaced it without the room seeing it — the answer is
  `{:error, :conflict}` and the body is not written, so live editing never
  overwrites a body it did not see. The refused text is kept on the row as
  a recoverable copy instead (`live_stash/3`), so it is never lost, even
  when the room stops right after. A row that already holds `document`
  answers `:ok`.

  Options: `:run` — the writer's run (`Collab.Store`): a refused write
  replaces the kept copy the same run made, and starts a new one otherwise.
  """
  @spec write_live_body(
          String.t(),
          pos_integer(),
          String.t(),
          String.t(),
          String.t() | [binary()] | nil,
          keyword()
        ) ::
          :ok | {:error, :conflict | :not_found | term()}
  def write_live_body(post_uuid, version_number, language, document, expected, opts \\ [])
      when is_binary(post_uuid) and is_binary(language) and is_binary(document) do
    repo = PhoenixKit.RepoHelper.repo()
    run = Keyword.get(opts, :run)

    repo
    |> write_live_body_tx(post_uuid, version_number, language, document, {expected, run})
    |> after_live_body_write(post_uuid, version_number, language)
  rescue
    e ->
      if db_exception?(e) do
        Logger.warning("[Publishing] write_live_body DB error: #{inspect(e)}")
        {:error, :db_update_failed}
      else
        reraise(e, __STACKTRACE__)
      end
  end

  defp write_live_body_tx(repo, post_uuid, version_number, language, document, {expected, run}) do
    repo.transaction(fn ->
      # The same lock every save and publish takes, so the tags merge below
      # cannot race a field save's version.data write.
      locked = DBStorage.lock_post_row!(repo, post_uuid)
      version = locked && DBStorage.get_version(post_uuid, version_number)
      row = version && DBStorage.lock_content_row!(repo, version.uuid, language)

      cond do
        is_nil(row) ->
          repo.rollback(:not_found)

        row.content == document ->
          {:unchanged, settle_live_stash(repo, row, document)}

        not seen_by_writer?(row.content || "", expected) ->
          {:conflict, stash_live_body(repo, row, document, run, true)}

        true ->
          {:written, group_slug} = write_live_body_row(repo, row, version, document)
          {{:written, group_slug}, settle_live_stash(repo, row, document)}
      end
    end)
  end

  defp seen_by_writer?(_stored, nil), do: true
  defp seen_by_writer?(stored, expected) when is_binary(expected), do: stored == expected

  defp seen_by_writer?(stored, digests) when is_list(digests),
    do: Collab.Store.digest(stored) in digests

  defp after_live_body_write(result, post_uuid, version_number, language) do
    log_evicted(Collab.document_id(post_uuid, version_number, language), match?({:ok, _}, result))

    case result do
      {:ok, {outcome, stash_changed?}} ->
        if stash_changed?,
          do: Collab.live_stash_changed(Collab.document_id(post_uuid, version_number, language))

        live_body_outcome(outcome, post_uuid)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp live_body_outcome(:unchanged, _post_uuid), do: :ok
  defp live_body_outcome(:conflict, _post_uuid), do: {:error, :conflict}

  defp live_body_outcome({:written, group_slug}, post_uuid) when is_binary(group_slug) do
    ListingCache.regenerate(group_slug)
    PublishingPubSub.broadcast_post_updated(group_slug, %{uuid: post_uuid})
    :ok
  end

  defp live_body_outcome({:written, _no_group}, _post_uuid), do: :ok

  defp write_live_body_row(repo, row, version, document) do
    with {:ok, _} <- DBStorage.update_content(row, %{content: document}),
         :ok <- refresh_version_tags(version) do
      group_slug =
        case DBStorage.get_post_by_uuid(version.post_uuid, [:group]) do
          %{group: %{slug: slug}} -> slug
          _ -> nil
        end

      {:written, group_slug}
    else
      {:error, reason} -> repo.rollback(reason)
    end
  end

  @doc """
  Records that `actor_uuid` edited the body of one language of a post live:
  the post's `updated_by_uuid` (what the post list's "last edited by"
  reads) and, unless `log_activity: false`, a `publishing.post.updated`
  activity entry (`via: "live_editing"`). Called by the editor of each
  person whose typing a room's write carried; the write itself
  (`write_live_body/5`) runs in the room, which does not know who typed
  what.

  Coalesced, since a room writes after every pause in the typing: the post
  row is touched only when the editor changes or its last touch is a
  minute old, and the editor logs at most one entry per person and
  document every ten minutes (`Web.Editor.Collaborative`).
  """
  @spec record_live_body_edit(
          String.t(),
          pos_integer(),
          String.t(),
          String.t() | nil,
          keyword() | map()
        ) :: :ok
  def record_live_body_edit(post_uuid, version_number, language, actor_uuid, opts \\ [])
      when is_binary(post_uuid) do
    if is_binary(actor_uuid) do
      repo = PhoenixKit.RepoHelper.repo()
      now = UtilsDate.utc_now()
      stale = DateTime.add(now, -60, :second)

      from(p in PublishingPost,
        where: p.uuid == ^post_uuid,
        where:
          is_nil(p.updated_by_uuid) or p.updated_by_uuid != ^actor_uuid or
            p.updated_at < ^stale
      )
      |> repo.update_all(set: [updated_by_uuid: actor_uuid, updated_at: now])
    end

    if Map.get(Map.new(opts), :log_activity, true) != false do
      ActivityLog.log_manual(
        "publishing.post.updated",
        actor_uuid,
        "publishing_post",
        post_uuid,
        %{"language" => language, "version" => version_number, "via" => "live_editing"},
        opts
      )
    end

    :ok
  rescue
    e ->
      Logger.warning("[Publishing] record_live_body_edit failed: #{Exception.message(e)}")
      :ok
  end

  # ── The recoverable copy of live text the row refused ──────────────────
  #
  # `data["_live_stash"]` on the content row: `%{"conflict" => bool,
  # "entries" => [%{"content", "at", "run"}]}`, newest first, at most
  # @live_stash_limit. Within one run of a room (`Collab.Store`) every
  # refused write replaces the entry that run made (the room's text only
  # grows from it); another room, a later conflict or a text the room is
  # about to replace (`keep_live_text/4`) starts a new entry. An entry
  # leaves when exactly its text is saved, or when an editor discards it.
  # Written without moving `updated_at`: it is not an edit of the post. Not
  # copied to a new version (`DBStorage`).

  @live_stash_key "_live_stash"
  @live_stash_limit 10
  @live_stash_young_minutes 60
  @live_stash_hard_limit 50
  @live_stash_byte_budget 1_000_000
  @evicted_key {__MODULE__, :live_stash_evicted}

  @doc """
  The recoverable copies of live text the row refused (newest first) and
  whether the refusal still stands: `%{conflict: boolean, entries: [%{content:
  String.t(), at: String.t()}]}`. Empty when there is none.
  """
  @spec live_stash(String.t(), pos_integer(), String.t()) :: %{
          conflict: boolean(),
          entries: [%{content: String.t(), at: String.t() | nil}]
        }
  def live_stash(post_uuid, version_number, language) do
    with %{uuid: version_uuid} <- DBStorage.get_version(post_uuid, version_number),
         %{} = row <- DBStorage.get_content(version_uuid, language) do
      stash = data_of(row)[@live_stash_key] || %{}

      %{
        conflict: stash["conflict"] == true,
        entries: stash_entries(stash)
      }
    else
      _ -> %{conflict: false, entries: []}
    end
  end

  defp stash_entries(stash) do
    for %{"content" => content} = entry <- stash["entries"] || [], is_binary(content) do
      %{content: content, at: entry["at"]}
    end
  end

  @doc """
  Drops one recoverable copy (by its position in `live_stash/3`'s entries,
  checked against its text so a list that moved meanwhile drops nothing).
  """
  @spec discard_live_stash(String.t(), pos_integer(), String.t(), non_neg_integer(), String.t()) ::
          :ok | {:error, :not_found}
  def discard_live_stash(post_uuid, version_number, language, index, content)
      when is_integer(index) and is_binary(content) do
    repo = PhoenixKit.RepoHelper.repo()

    room_open? =
      not is_nil(Collab.whereis(Collab.document_id(post_uuid, version_number, language)))

    result =
      repo.transaction(fn ->
        case lock_live_row(repo, post_uuid, version_number, language) do
          nil -> repo.rollback(:not_found)
          row -> drop_stash_entry(repo, row, index, content, room_open?)
        end
      end)

    case result do
      {:ok, _} ->
        Collab.live_stash_changed(Collab.document_id(post_uuid, version_number, language))
        :ok

      {:error, _} ->
        {:error, :not_found}
    end
  end

  defp lock_live_row(repo, post_uuid, version_number, language) do
    with %{} <- DBStorage.lock_post_row!(repo, post_uuid),
         %{uuid: version_uuid} <- DBStorage.get_version(post_uuid, version_number) do
      DBStorage.lock_content_row!(repo, version_uuid, language)
    else
      _ -> nil
    end
  end

  defp drop_stash_entry(repo, row, index, content, room_open?) do
    stash = data_of(row)[@live_stash_key] || %{}
    entries = stash["entries"] || []

    case Enum.at(entries, index) do
      %{"content" => ^content} ->
        entries = List.delete_at(entries, index)

        # The last copy gone with no room left to be refused: no conflict to
        # show. An open room in conflict marks it again at its next write.
        conflict = stash["conflict"] == true and (entries != [] or room_open?)
        put_live_stash(repo, row, %{"conflict" => conflict, "entries" => entries})

      _ ->
        repo.rollback(:not_found)
    end
  end

  # Keeps `document` as a copy. `run` set: the newest entry is replaced when
  # the same run made it (the text only grew from it). An entry holding the
  # same text is never kept twice. `conflict?` true marks the refusal; false
  # leaves the flag as it is.
  defp stash_live_body(repo, row, document, run, conflict?) do
    stash = data_of(row)[@live_stash_key] || %{}

    new_stash = %{
      "conflict" => conflict? or stash["conflict"] == true,
      "entries" => stash_with(stash["entries"] || [], document, run)
    }

    if new_stash == stash do
      false
    else
      put_live_stash(repo, row, new_stash)
      true
    end
  end

  defp stash_with([%{"content" => document} | _] = entries, document, _run), do: entries

  defp stash_with(entries, document, run) do
    entry = %{
      "content" => document,
      "at" => DateTime.to_iso8601(UtilsDate.utc_now()),
      "run" => run
    }

    kept =
      case entries do
        [%{"run" => ^run} | older] when is_binary(run) -> older
        _ -> entries
      end

    cap_entries([entry | Enum.reject(kept, &(&1["content"] == document))])
  end

  # At most @live_stash_limit copies — except that a copy younger than
  # @live_stash_young_minutes is never pushed out by newer ones (repeated
  # automated writes while somebody types must not evict their only copy),
  # up to @live_stash_hard_limit copies and @live_stash_byte_budget bytes
  # (beyond the @live_stash_limit newest, the oldest go first). Evicted
  # copies are noted for `log_evicted/1`, which logs them after the commit.
  defp cap_entries(entries) do
    {kept, over} = Enum.split(entries, @live_stash_limit)
    young_since = DateTime.add(UtilsDate.utc_now(), -@live_stash_young_minutes * 60, :second)
    {young, old} = Enum.split_with(over, &younger_than?(&1, young_since))
    {kept_young, too_many} = Enum.split(young, @live_stash_hard_limit - length(kept))
    {kept_young, over_budget} = within_budget(kept, kept_young)

    note_evicted(old ++ too_many ++ over_budget)
    kept ++ kept_young
  end

  # Drops the oldest of the extra copies until the whole list fits the
  # byte budget; the newest @live_stash_limit are never dropped for it.
  defp within_budget(kept, extra) do
    budget = @live_stash_byte_budget - Enum.sum(Enum.map(kept, &entry_bytes/1))

    {fits, _left} =
      Enum.reduce(extra, {[], budget}, fn entry, {acc, left} ->
        size = entry_bytes(entry)
        if size <= left, do: {[entry | acc], left - size}, else: {acc, -1}
      end)

    fits = Enum.reverse(fits)
    {fits, extra -- fits}
  end

  defp entry_bytes(entry), do: byte_size(entry["content"] || "")

  defp note_evicted([]), do: :ok

  defp note_evicted(evicted),
    do: Process.put(@evicted_key, (Process.get(@evicted_key) || []) ++ evicted)

  # Logs the copies a stash update pushed out (length and time, never the
  # text), outside the transaction that dropped them.
  defp log_evicted(document_id, committed?) do
    evicted = Process.delete(@evicted_key) || []

    if committed? do
      for entry <- evicted do
        Logger.warning(
          "[Publishing] #{document_id}: a kept copy of live text " <>
            "(#{String.length(entry["content"] || "")} characters, from #{entry["at"]}) " <>
            "was dropped: too many or too large kept copies"
        )
      end
    end

    :ok
  end

  defp younger_than?(%{"at" => at}, since) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> DateTime.compare(dt, since) == :gt
      _ -> false
    end
  end

  defp younger_than?(_entry, _since), do: false

  @doc """
  Keeps `text` as a recoverable copy of a document's live text — a text the
  room is about to replace (a kept copy put back, an outside write) and
  that the row does not hold (or, with `stored: true`, is about to stop
  holding). A no-op for a text already kept.
  """
  @spec keep_live_text(String.t(), pos_integer(), String.t(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def keep_live_text(post_uuid, version_number, language, text, opts \\ [])
      when is_binary(text) do
    # `stored: true` keeps it even when the row holds it now: the caller is
    # about to write something else over the row.
    stored? = Keyword.get(opts, :stored, false)
    # `run:` tags the copy: a later copy with the same run replaces it while
    # it is the newest, instead of piling up.
    run = Keyword.get(opts, :run)

    update_live_stash(post_uuid, version_number, language, fn repo, row ->
      if not stored? and (row.content || "") == text,
        do: false,
        else: stash_live_body(repo, row, text, run, false)
    end)
  end

  @doc """
  Ends a refusal recorded on the row (the conflict flag), keeping the
  copies: a room that has just loaded the row holds what the row holds.
  """
  @spec clear_live_conflict(String.t(), pos_integer(), String.t()) :: :ok | {:error, term()}
  def clear_live_conflict(post_uuid, version_number, language) do
    update_live_stash(post_uuid, version_number, language, fn repo, row ->
      case data_of(row)[@live_stash_key] do
        %{"conflict" => true} = stash ->
          put_live_stash(repo, row, %{stash | "conflict" => false})
          true

        _ ->
          false
      end
    end)
  end

  defp update_live_stash(post_uuid, version_number, language, fun) do
    repo = PhoenixKit.RepoHelper.repo()

    result =
      repo.transaction(fn ->
        case lock_live_row(repo, post_uuid, version_number, language) do
          nil -> false
          row -> fun.(repo, row)
        end
      end)

    log_evicted(Collab.document_id(post_uuid, version_number, language), match?({:ok, _}, result))

    case result do
      # Inside a caller's own transaction (a save keeping the body it writes
      # over) the editors are told once that commits, by the caller.
      {:ok, true} ->
        unless repo.in_transaction?(),
          do: Collab.live_stash_changed(Collab.document_id(post_uuid, version_number, language))

        :ok

      {:ok, false} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e ->
      Process.delete(@evicted_key)
      Logger.warning("[Publishing] live stash update failed: #{Exception.message(e)}")
      {:error, :stash_failed}
  end

  # A write went through (or the row already held the text): the conflict
  # is over, and a copy whose text is now the body is not needed any more.
  defp settle_live_stash(repo, row, document) do
    case data_of(row)[@live_stash_key] do
      %{} = stash ->
        entries = Enum.reject(stash["entries"] || [], &(&1["content"] == document))
        new_stash = %{"conflict" => false, "entries" => entries}

        if new_stash == stash do
          false
        else
          put_live_stash(repo, row, new_stash)
          true
        end

      _ ->
        false
    end
  end

  defp put_live_stash(repo, row, %{"entries" => [], "conflict" => false}),
    do: write_content_data(repo, row, Map.delete(data_of(row), @live_stash_key))

  defp put_live_stash(repo, row, stash),
    do: write_content_data(repo, row, Map.put(data_of(row), @live_stash_key, stash))

  defp write_content_data(repo, row, data) do
    {1, _} =
      from(c in PublishingContent, where: c.uuid == ^row.uuid)
      |> repo.update_all(set: [data: data])

    :ok
  end

  # Tags are the body's hashtags (see `resolve_tags/2`): a body write
  # re-derives them across every language of the version.
  defp refresh_version_tags(version) do
    version = DBStorage.get_version_by_uuid(version.uuid) || version
    tags = resolve_tags(version, %{"content" => ""})

    if tags == data_of(version)["tags"] do
      :ok
    else
      case DBStorage.update_version(version, %{data: Map.put(data_of(version), "tags", tags)}) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # A body is committed and handed to the document's open live room under
  # the document's lock (`Collab.write_body/5`).
  defp write_through_live_room(post, %{"content" => content}, write) when is_binary(content),
    do: Collab.write_body(post[:uuid], post[:version] || 1, post[:language], content, write)

  defp write_through_live_room(_post, _params, write), do: write.()

  # A save whose body landed in another document than the post map named
  # (the write resolved another version or language) was not handed to that
  # document's room under the lock; it is told now (`Collab.replace_body/4`).
  defp notify_moved_live_room(updated_post, post, %{"content" => content})
       when is_binary(content) do
    case live_document(updated_post, post) do
      {uuid, version, language} = target when is_binary(uuid) and is_binary(language) ->
        if target != live_document(%{}, post),
          do: Collab.replace_body(uuid, version, language, content)

      _ ->
        :ok
    end

    :ok
  end

  defp notify_moved_live_room(_updated_post, _post, _params), do: :ok

  defp live_document(updated_post, post) do
    {updated_post[:uuid] || post[:uuid], updated_post[:version] || post[:version] || 1,
     updated_post[:language] || post[:language]}
  end

  # A save that moved or hid a public URL: the post's slug (shared by every
  # version, so it moves the live URL from any version's editor) on a post
  # with a live version, or the live version's own url_slug or
  # sitemap_exclude. A publish in the same save requests one itself.
  defp sitemap_changed?(old, saved) do
    live_version? = Constants.published?(get_in(saved, [:metadata, :status]))

    has_live? =
      live_version? or
        Enum.any?(Map.values(saved[:version_statuses] || %{}), &Constants.published?/1)

    (has_live? and old[:slug] != saved[:slug]) or
      (live_version? and
         (old[:url_slug] != saved[:url_slug] or
            sitemap_exclude(old) != sitemap_exclude(saved)))
  end

  defp sitemap_exclude(post), do: get_in(post, [:metadata, :sitemap_exclude]) == true

  # The save asked for "published" and the saved version is not the live
  # one: publish it. See `update_post/4`'s doc for why this is a second step
  # and not a status write.
  defp maybe_publish_after_save(
         {:ok, saved} = result,
         group_slug,
         post,
         params,
         opts_map,
         audit_meta
       ) do
    wanted? = Constants.published?(Map.get(params, "status"))
    live? = Constants.published?(get_in(saved, [:metadata, :status]))

    if wanted? and not live? and Map.get(opts_map, :publish, true) != false do
      post_uuid = saved[:uuid] || post[:uuid]
      version = saved[:version] || post[:version] || 1

      publish_opts =
        [
          actor_uuid: actor_uuid_for_log(opts_map, audit_meta),
          source_id: Map.get(opts_map, :source_id)
        ]
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)

      case Publishing.Versions.publish_version(group_slug, post_uuid, version, publish_opts) do
        :ok ->
          reread_published(saved, post_uuid, version)

        {:error, reason} ->
          Logger.warning(
            "[Publishing] update_post saved #{inspect(post_uuid)} but could not publish " <>
              "version #{version}: #{Errors.truncate_for_log(reason)}"
          )

          {:error, {:publish_failed, reason}}
      end
    else
      result
    end
  end

  defp maybe_publish_after_save(result, _group_slug, _post, _params, _opts_map, _audit_meta),
    do: result

  # The post as it is now that it is live. Should the read fail, the publish
  # still happened — answer with the saved post rather than an error about a
  # write that succeeded.
  defp reread_published(saved, post_uuid, version) do
    case read_post_by_uuid(post_uuid, saved[:language], version) do
      {:ok, published} -> {:ok, published}
      _ -> {:ok, saved}
    end
  end

  # Activity-log actor preference: explicit opts > scope-derived audit
  # metadata. The audit_meta path keeps backwards compatibility with LV
  # callers that only pass scope today (C10 will switch them to opts).
  defp actor_uuid_for_log(opts_map, audit_meta) do
    ActivityLog.actor_uuid(opts_map) || audit_meta[:updated_by_uuid]
  end

  @doc """
  Restores a trashed post by UUID, clearing its trashed_at timestamp.

  Regenerates the group cache and broadcasts the update.
  Returns {:ok, post_uuid} on success or {:error, reason} on failure.
  """
  @spec restore_post(String.t(), String.t(), keyword() | map()) ::
          {:ok, String.t()} | {:error, term()}
  def restore_post(group_slug, post_uuid, opts \\ []) do
    case DBStorage.get_group_post_by_uuid(group_slug, post_uuid) do
      nil ->
        ActivityLog.log_failed_mutation(
          "publishing.post.restored",
          ActivityLog.actor_uuid(opts),
          "publishing_post",
          post_uuid,
          %{"group_slug" => group_slug, "reason" => "not_found"},
          opts
        )

        {:error, :not_found}

      db_post ->
        case DBStorage.update_post(db_post, %{trashed_at: nil}) do
          {:ok, _} ->
            ListingCache.regenerate(group_slug)
            # A restored post with a live version is back on the public site.
            if db_post.active_version_uuid, do: SitemapRefresh.request()
            PublishingPubSub.broadcast_post_updated(group_slug, %{uuid: db_post.uuid})

            ActivityLog.log_manual(
              "publishing.post.restored",
              ActivityLog.actor_uuid(opts),
              "publishing_post",
              db_post.uuid,
              %{"group_slug" => group_slug, "slug" => db_post.slug},
              opts
            )

            {:ok, post_uuid}

          {:error, reason} ->
            ActivityLog.log_failed_mutation(
              "publishing.post.restored",
              ActivityLog.actor_uuid(opts),
              "publishing_post",
              db_post.uuid,
              %{"group_slug" => group_slug, "slug" => db_post.slug},
              opts
            )

            {:error, reason}
        end
    end
  end

  @doc """
  Soft-deletes a post by UUID (sets trashed_at timestamp).

  Returns {:ok, post_uuid} on success or {:error, reason} on failure.
  """
  @spec trash_post(String.t(), String.t(), keyword() | map()) ::
          {:ok, String.t()} | {:error, term()}
  def trash_post(group_slug, post_uuid, opts \\ []) do
    case DBStorage.get_group_post_by_uuid(group_slug, post_uuid, [:group]) do
      nil ->
        ActivityLog.log_failed_mutation(
          "publishing.post.trashed",
          ActivityLog.actor_uuid(opts),
          "publishing_post",
          post_uuid,
          %{"group_slug" => group_slug, "reason" => "not_found"},
          opts
        )

        {:error, :not_found}

      db_post ->
        case DBStorage.trash_post(db_post) do
          {:ok, _} ->
            broadcast_id = db_post.uuid
            ListingCache.regenerate(group_slug)
            # Only a post that was live leaves the public site.
            if db_post.active_version_uuid, do: SitemapRefresh.request()
            PublishingPubSub.broadcast_post_deleted(group_slug, broadcast_id)

            ActivityLog.log_manual(
              "publishing.post.trashed",
              ActivityLog.actor_uuid(opts),
              "publishing_post",
              db_post.uuid,
              %{"group_slug" => group_slug, "slug" => db_post.slug},
              opts
            )

            {:ok, post_uuid}

          {:error, reason} ->
            ActivityLog.log_failed_mutation(
              "publishing.post.trashed",
              ActivityLog.actor_uuid(opts),
              "publishing_post",
              db_post.uuid,
              %{"group_slug" => group_slug, "slug" => db_post.slug},
              opts
            )

            {:error, reason}
        end
    end
  end

  # Extract slug, version, and language from a path identifier
  # Handles paths like:
  #   - "post-slug" → {"post-slug", nil, nil}
  #   - "post-slug/en" → {"post-slug", nil, "en"}
  #   - "post-slug/v1/en" → {"post-slug", 1, "en"}
  #   - "group/post-slug/v2/am" → {"post-slug", 2, "am"}
  @spec extract_slug_version_and_language(String.t(), String.t() | nil) ::
          {String.t(), integer() | nil, String.t() | nil}
  def extract_slug_version_and_language(_group_slug, nil), do: {"", nil, nil}

  def extract_slug_version_and_language(group_slug, identifier) do
    parts =
      identifier
      |> to_string()
      |> String.trim()
      |> String.trim_leading("/")
      |> String.split("/", trim: true)
      |> drop_group_prefix(group_slug)

    case parts do
      [] ->
        {"", nil, nil}

      [slug] ->
        {slug, nil, nil}

      [slug | rest] ->
        # Extract version if present (v1, v2, v3, etc.)
        {version, rest_after_version} = Shared.extract_version_from_parts(rest)

        # Extract language from remaining parts
        language =
          rest_after_version
          |> List.first()
          |> case do
            nil -> nil
            <<>> -> nil
            lang_code -> lang_code
          end

        {slug, version, language}
    end
  end

  @doc false
  @spec read_back_post(String.t(), String.t(), map() | nil, String.t() | nil, integer() | nil) ::
          {:ok, map()} | {:error, any()}
  def read_back_post(group_slug, identifier, db_post, language, version_number) do
    Shared.read_back_post(group_slug, identifier, db_post, language, version_number)
  end

  # ===========================================================================
  # Private helpers
  # ===========================================================================

  # Converts a DBStorage content record (with preloaded version/post/group) to a post map
  defp db_content_to_post_map(content) do
    version = content.version
    post = version.post
    version_data = data_of(version)

    %{
      # The post's identity, so the old-slug 301 can be refused for a
      # protected post the reader may not open (`SlugResolution`).
      uuid: post.uuid,
      slug: post.slug,
      url_slug: content.url_slug,
      language: content.language,
      # Routing fields, mirroring the cache shape (Mapper.to_listing_map/4) so a
      # 301 redirect built from this map resolves to the right canonical URL for
      # both slug- and timestamp-mode posts instead of guessing the mode.
      mode: post.mode,
      date: post.post_date,
      time: post.post_time,
      metadata: %{
        title: content.title,
        status: version.status,
        description: version_data["description"]
      }
    }
  end

  defp create_post_in_db(group_slug, opts) do
    case DBStorage.get_group_by_slug(group_slug) do
      nil ->
        {:error, :group_not_found}

      group ->
        do_create_post_in_db(group_slug, group, opts)
    end
  end

  defp do_create_post_in_db(group_slug, group, opts) do
    scope = Shared.get_option(opts, :scope)
    mode = Publishing.get_group_mode(group_slug)
    primary_language = LanguageHelpers.get_primary_language()
    now = UtilsDate.utc_now()

    # Resolve user UUID for audit
    created_by_uuid = Shared.resolve_scope_user_uuids(scope)

    # Generate slug for slug-mode groups
    slug_result =
      case mode do
        "slug" ->
          title = Shared.get_option(opts, :title)
          preferred_slug = Shared.get_option(opts, :slug)
          SlugHelpers.generate_unique_slug(group_slug, title || "", preferred_slug)

        _ ->
          {:ok, nil}
      end

    with {:ok, post_slug} <- slug_result do
      # Build post attributes — posts are routing shells only
      post_attrs = %{
        group_uuid: group.uuid,
        slug: post_slug,
        mode: mode,
        created_by_uuid: created_by_uuid
      }

      post_attrs = maybe_add_initial_timestamp(post_attrs, mode, now)

      repo = PhoenixKit.RepoHelper.repo()

      tx_result =
        create_post_with_timestamp_retry(%{
          repo: repo,
          post_attrs: post_attrs,
          mode: mode,
          group_slug: group_slug,
          opts: opts,
          primary_language: primary_language,
          created_by_uuid: created_by_uuid,
          post_slug: post_slug
        })

      with {:ok, db_post} <- tx_result,
           {:ok, post} <- read_back_created_post(group_slug, db_post, mode, primary_language) do
        ListingCache.regenerate(group_slug)
        PublishingPubSub.broadcast_post_created(group_slug, post)
        {:ok, post}
      end
    end
  end

  # Timestamp-mode posts have a UNIQUE INDEX on `(group_uuid, post_date,
  # post_time)`. `resolve_timestamp_in_transaction/3` searches for the
  # first free minute by reading `get_post_by_datetime/3` then inserting
  # — but the read-then-insert is not atomic. Two concurrent
  # `create_post` calls in the same minute both see "free", both try to
  # insert, one fails with a unique-constraint violation.
  #
  # We retry the WHOLE transaction (not just the insert) on a
  # constraint violation so the new attempt re-runs the timestamp
  # scan and picks the next free minute. `@max_timestamp_retries`
  # bounds the loop; slug-mode posts never hit this path because
  # their unique key is `(group_uuid, slug)` which is enforced by the
  # `SlugHelpers.generate_unique_slug/3` upstream check.
  @max_timestamp_retries 5

  # `args` bundles the eight invariant inputs (repo, post_attrs, mode,
  # group_slug, opts, primary_language, created_by_uuid, post_slug) —
  # only `attempt` changes across the recursion, so they travel as one
  # context map rather than nine positional params.
  defp create_post_with_timestamp_retry(args, attempt \\ 0)

  defp create_post_with_timestamp_retry(_args, attempt)
       when attempt >= @max_timestamp_retries do
    {:error, :timestamp_collision_unresolvable}
  end

  defp create_post_with_timestamp_retry(args, attempt) do
    %{
      repo: repo,
      post_attrs: post_attrs,
      mode: mode,
      group_slug: group_slug,
      opts: opts,
      primary_language: pl,
      created_by_uuid: cbu,
      post_slug: ps
    } = args

    result =
      repo.transaction(fn ->
        create_post_in_transaction(repo, post_attrs, mode, group_slug, opts, pl, cbu, ps)
      end)

    if mode == "timestamp" and timestamp_collision?(result) do
      Logger.warning(
        "[Publishing] Timestamp collision detected, retrying " <>
          "(attempt #{attempt + 1}/#{@max_timestamp_retries})"
      )

      create_post_with_timestamp_retry(args, attempt + 1)
    else
      result
    end
  end

  # The `(group_uuid, post_date, post_time)` unique-constraint violation lands
  # here as a changeset error after `repo.rollback`. Ecto puts the error under
  # the FIRST field of the `unique_constraint/3` list — `:group_uuid`, NOT
  # `:post_time` — so matching only the date/time keys meant this never fired and
  # concurrent same-minute creates surfaced "Group has already been taken". Match
  # the constraint NAME (like StaleFixer.slug_conflict?/1) so a real FK error or
  # the slug-uniqueness violation on the same `:group_uuid` key isn't mistaken
  # for a timestamp collision.
  defp timestamp_collision?({:error, %Ecto.Changeset{errors: errors}}) do
    Enum.any?([:group_uuid, :post_date, :post_time], fn key ->
      case Keyword.get(errors, key) do
        {_msg, opts} ->
          Keyword.get(opts, :constraint) == :unique and
            Keyword.get(opts, :constraint_name) ==
              "idx_publishing_posts_group_date_time_unique"

        _ ->
          false
      end
    end)
  end

  defp timestamp_collision?(_other), do: false

  defp create_post_in_transaction(
         repo,
         post_attrs,
         mode,
         group_slug,
         opts,
         primary_language,
         created_by_uuid,
         post_slug
       ) do
    final_attrs = resolve_timestamp_in_transaction(post_attrs, mode, group_slug)
    content = Shared.get_option(opts, :content) || ""

    with {:ok, db_post} <- DBStorage.create_post(final_attrs),
         {:ok, db_version} <-
           DBStorage.create_version(%{
             post_uuid: db_post.uuid,
             version_number: 1,
             status: "draft",
             created_by_uuid: created_by_uuid,
             data: initial_version_data(content)
           }),
         {:ok, _content} <-
           DBStorage.create_content(%{
             version_uuid: db_version.uuid,
             language: primary_language,
             title: Shared.get_option(opts, :title) || "",
             content: content,
             url_slug: post_slug
           }),
         :ok <- PostAccess.copy_group_defaults(db_post.group_uuid, db_post.uuid, opts) do
      db_post
    else
      {:error, reason} -> repo.rollback(reason)
    end
  end

  # The body is the only source of tags, so a create that carries content has
  # to derive them too — the editor's first save would otherwise be what
  # "registers" the tags, and a post created with content in one shot (import,
  # API, fixtures) rendered its #hashtags as archive links while being missing
  # from those very archives.
  defp initial_version_data(content) do
    case Hashtags.extract(content) do
      [] -> %{}
      tags -> %{"tags" => tags}
    end
  end

  defp maybe_add_initial_timestamp(post_attrs, "timestamp", now) do
    # Stamp the post's date/time in the configured site time zone, NOT raw UTC.
    # Timestamp-mode post_date/post_time are pure Date/Time values shown as-is
    # (no display conversion), and an edit stores the editor's naive wall clock —
    # so stamping creation in UTC made a freshly-created post disagree with an
    # edited one about which day it lives under (L5). No-op when time_zone is "0".
    local_now = shift_to_site_timezone(now)
    date = DateTime.to_date(local_now)
    time = %Time{hour: local_now.hour, minute: local_now.minute, second: 0, microsecond: {0, 0}}
    Map.merge(post_attrs, %{post_date: date, post_time: time})
  end

  defp maybe_add_initial_timestamp(post_attrs, _mode, _now), do: post_attrs

  # A UTC instant on the site's wall clock (the configured `time_zone`, an
  # IANA id or a legacy offset). Mirrors the clock the display/edit layers
  # use, so create/edit/display all agree on a timestamp post's wall clock.
  # Bad/missing setting → UTC.
  #
  # The conversion lives in Constants, which is also what decides when a
  # scheduled post goes live — a second copy of the reading here is how the
  # clock a post is STAMPED on drifts from the clock it is RELEASED on.
  defp shift_to_site_timezone(datetime), do: Constants.to_site_wall(datetime)

  defp resolve_timestamp_in_transaction(post_attrs, "timestamp", group_slug) do
    {date, time} =
      find_available_timestamp(group_slug, post_attrs.post_date, post_attrs.post_time)

    %{post_attrs | post_date: date, post_time: time}
  end

  defp resolve_timestamp_in_transaction(post_attrs, _mode, _group_slug), do: post_attrs

  defp read_back_created_post(group_slug, db_post, "timestamp", language) do
    DBStorage.read_post_by_datetime(group_slug, db_post.post_date, db_post.post_time, language, 1)
  end

  defp read_back_created_post(group_slug, db_post, _mode, language) do
    DBStorage.read_post(group_slug, db_post.slug, language, 1)
  end

  defp read_post_from_db(group_slug, identifier, language, version) do
    # If identifier is a UUID, resolve via UUID lookup (handles both modes)
    if Shared.uuid_format?(identifier) do
      read_uuid_post_in_group(group_slug, identifier, language, version)
    else
      case Publishing.get_group_mode(group_slug) do
        "timestamp" ->
          read_post_from_db_timestamp(group_slug, identifier, language, version)

        _ ->
          read_post_from_db_slug(group_slug, identifier, language, version)
      end
    end
  end

  # Pin a UUID lookup to the requested group. read_post_by_uuid/3 resolves purely
  # by UUID, so without this `GET /<any-group>/<uuid>` would serve a post from a
  # DIFFERENT group under the wrong group's name + canonical URL (M6).
  defp read_uuid_post_in_group(group_slug, identifier, language, version) do
    case read_post_by_uuid(identifier, language, version) do
      {:ok, post} ->
        if post[:group] == group_slug, do: {:ok, post}, else: {:error, :not_found}

      other ->
        other
    end
  end

  defp read_post_from_db_timestamp(group_slug, identifier, language, version) do
    case Shared.parse_timestamp_path(identifier) do
      {:ok, date, time, inferred_version, inferred_language} ->
        final_language = resolve_language_to_dialect(language || inferred_language)
        final_version = version || inferred_version
        version_number = normalize_version_number(final_version)

        case DBStorage.read_post_by_datetime(
               group_slug,
               date,
               time,
               final_language,
               version_number
             ) do
          {:ok, _} = ok ->
            ok

          {:error, :not_found} ->
            retry_stale_timestamp_post_read(
              group_slug,
              date,
              time,
              final_language,
              version_number
            )
        end

      _ ->
        # Fallback: try as slug-based lookup
        read_post_from_db_slug(group_slug, identifier, language, version)
    end
  end

  defp read_post_from_db_slug(group_slug, identifier, language, version) do
    {post_slug, inferred_version, inferred_language} =
      extract_slug_version_and_language(group_slug, identifier)

    final_language = resolve_language_to_dialect(language || inferred_language)
    final_version = version || inferred_version
    version_number = normalize_version_number(final_version)

    case DBStorage.read_post(group_slug, post_slug, final_language, version_number) do
      {:ok, _} = ok ->
        ok

      {:error, :not_found} ->
        retry_stale_slug_post_read(group_slug, post_slug, final_language, version_number)
    end
  end

  defp retry_stale_slug_post_read(group_slug, post_slug, language, version_number) do
    with legacy_language when is_binary(legacy_language) <- legacy_base_language(language),
         {:ok, _legacy_post} <-
           DBStorage.read_post(group_slug, post_slug, legacy_language, version_number),
         db_post when not is_nil(db_post) <- DBStorage.get_post(group_slug, post_slug) do
      StaleFixer.fix_stale_post(db_post)
      DBStorage.read_post(group_slug, post_slug, language, version_number)
    else
      _ -> {:error, :not_found}
    end
  rescue
    e in [Ecto.QueryError, DBConnection.ConnectionError] ->
      Logger.warning(
        "[Publishing] retry_stale_slug_post_read failed for #{group_slug}/#{post_slug}: #{inspect(e)}"
      )

      {:error, :not_found}
  end

  defp retry_stale_timestamp_post_read(group_slug, date, time, language, version_number) do
    with legacy_language when is_binary(legacy_language) <- legacy_base_language(language),
         {:ok, _legacy_post} <-
           DBStorage.read_post_by_datetime(
             group_slug,
             date,
             time,
             legacy_language,
             version_number
           ),
         db_post when not is_nil(db_post) <-
           DBStorage.get_post_by_datetime(group_slug, date, time) do
      StaleFixer.fix_stale_post(db_post)
      DBStorage.read_post_by_datetime(group_slug, date, time, language, version_number)
    else
      _ -> {:error, :not_found}
    end
  rescue
    e in [Ecto.QueryError, DBConnection.ConnectionError] ->
      Logger.warning(
        "[Publishing] retry_stale_timestamp_post_read failed for #{group_slug}/#{date}/#{time}: #{inspect(e)}"
      )

      {:error, :not_found}
  end

  defp normalize_version_number(nil), do: nil

  defp normalize_version_number(v) when is_integer(v) and v > 0, do: v
  defp normalize_version_number(v) when is_integer(v), do: nil

  defp normalize_version_number(v) do
    case Integer.parse("#{v}") do
      {n, _} when n > 0 -> n
      _ -> nil
    end
  end

  # Resolves base language codes (de, en) to stored BCP-47 dialect codes (de-DE, en-US).
  # Content rows store full dialect codes, but URL paths use base codes.
  defp resolve_language_to_dialect(nil), do: nil

  # Resolution order:
  #   1. The code is itself an enabled language → use as-is.
  #   2. The code is a base ("en") and an enabled dialect shares that base
  #      ("en-GB") → use that dialect, preferring `get_primary_language/0`
  #      when several dialects share the base.
  #   3. The code is a base with no matching enabled dialect → fall back to
  #      `DialectMapper.base_to_dialect/1` (hard-coded default like en→en-US).
  #   4. The code is a full dialect not enabled → return as-is and let the
  #      caller's `resolve_content/2` fallback chain handle the miss.
  defp resolve_language_to_dialect(language) do
    enabled = LanguageHelpers.enabled_language_codes()

    ci_exact =
      Enum.find(enabled, fn code -> String.downcase(code) == String.downcase(language) end)

    cond do
      language in enabled ->
        language

      # Lowercase sibling-dialect URL codes ("en-gb") resolve to the stored
      # enabled code ("en-GB") — without this, the read fell through to the
      # as-is branch, missed the content row, and the fallback chain served
      # (or let the editor EDIT) the primary language under the en-gb name.
      ci_exact != nil ->
        ci_exact

      DialectMapper.extract_base(language) == language ->
        LanguageHelpers.resolve_dialect_for_base(language, enabled,
          prefer: LanguageHelpers.get_primary_language()
        ) || DialectMapper.base_to_dialect(language)

      true ->
        language
    end
  end

  # The free minute nearest the wanted one for a timestamp-mode post: the
  # wanted minute, else the earlier ones (up to an hour back, never across
  # midnight: the date is the post's URL and must stay the wanted one), else
  # the later ones. Earlier first, so a post created in a taken minute stays visible: a
  # later minute is in the future, where a timestamp post is not published yet
  # (two posts made in the same minute used to push each other a minute ahead,
  # hidden until then). Gives back the wanted minute when the whole window is
  # taken; the insert then hits the unique index and the retry reports it.
  @timestamp_search_minutes 60

  defp find_available_timestamp(group_slug, date, %Time{} = time, except_post_uuid \\ nil) do
    wanted = NaiveDateTime.new!(date, %{time | second: 0, microsecond: {0, 0}})

    offsets =
      [0] ++
        Enum.map(1..@timestamp_search_minutes, &(-&1)) ++
        Enum.to_list(1..@timestamp_search_minutes)

    Enum.find_value(offsets, {date, time}, fn offset ->
      candidate = NaiveDateTime.add(wanted, offset * 60)
      {c_date, c_time} = {NaiveDateTime.to_date(candidate), NaiveDateTime.to_time(candidate)}
      same_day? = offset >= 0 or c_date == date

      # Trashed-INCLUSIVE check: the unique index includes trashed rows, so a
      # version that only looked at live posts would keep handing back a slot
      # the DB rejects, and the collision retry could never converge (M2/M1).
      if same_day? and slot_free?(group_slug, c_date, c_time, except_post_uuid),
        do: {c_date, c_time}
    end)
  end

  defp slot_free?(group_slug, date, time, nil),
    do: not DBStorage.timestamp_slot_taken?(group_slug, date, time)

  defp slot_free?(group_slug, date, time, post_uuid) do
    DBStorage.timestamp_slot_holder(group_slug, date, time) in [nil, post_uuid]
  end

  # Updates a post in the database.
  # Writes title + content to the content row, version-level metadata to version.data.
  defp update_post_in_db(group_slug, post, params, audit_meta, locked_check) do
    db_post = find_db_post_for_update(group_slug, post)

    cond do
      is_nil(db_post) ->
        {:error, :not_found}

      # The stored row decides, not the caller's map: an editor opened before
      # the group was converted to slug URLs still holds a timestamp post, and
      # saving it down this branch wrote the content and then raised reading
      # the post back by a slug of nil.
      db_post.mode == "timestamp" ->
        do_update_post_in_db(db_post, post, params, group_slug, nil, audit_meta, locked_check)

      true ->
        # The slug used to be written here, before the transaction below — so a
        # save that failed on its content (an over-long title, say) still moved
        # the post to its new address. The UI reported a failed save while the
        # old URL had already stopped working, and the redirect that would have
        # covered it is recorded by the part that rolled back.
        # Absent means "leave it": the stored slug, never the caller's copy of
        # the post. An editor's map can predate a colleague's rename, and
        # falling back to it renamed the post back on a save that never
        # touched the slug.
        desired_slug = Map.get(params, "slug") || db_post.slug

        do_update_post_in_db(
          db_post,
          post,
          params,
          group_slug,
          desired_slug,
          audit_meta,
          locked_check
        )
    end
  rescue
    e ->
      if db_exception?(e) do
        Logger.warning("[Publishing] update_post_in_db DB error: #{inspect(e)}")
        {:error, :db_update_failed}
      else
        # Don't swallow programmer errors as a generic DB failure — surface them
        # (with a stacktrace) so real bugs aren't masked as "save failed" (L11).
        Logger.error(
          "[Publishing] update_post_in_db bug: " <> Exception.format(:error, e, __STACKTRACE__)
        )

        reraise(e, __STACKTRACE__)
      end
  end

  # True for the database-level exceptions an update can legitimately raise (so
  # they degrade to {:error, :db_update_failed}); everything else is a code bug.
  defp db_exception?(%Postgrex.Error{}), do: true
  defp db_exception?(%DBConnection.ConnectionError{}), do: true
  defp db_exception?(%Ecto.StaleEntryError{}), do: true
  defp db_exception?(%Ecto.ConstraintError{}), do: true
  defp db_exception?(%Ecto.Query.CastError{}), do: true
  defp db_exception?(_), do: false

  # Find the DB post record for update, using UUID, date/time, or slug as available
  defp find_db_post_for_update(group_slug, post) do
    cond do
      # If we have a UUID, use it directly (most reliable)
      post[:uuid] ->
        DBStorage.get_group_post_by_uuid(group_slug, post[:uuid], [:group])

      # Timestamp-mode: use date/time
      post[:mode] in @timestamp_modes && post[:date] && post[:time] ->
        DBStorage.get_post_by_datetime(group_slug, post[:date], post[:time])

      # Slug-mode: use slug
      post[:slug] ->
        DBStorage.get_post(group_slug, post[:slug])

      true ->
        nil
    end
  end

  defp maybe_update_db_slug(db_post, desired_slug, _group_slug)
       when desired_slug == db_post.slug do
    {:ok, db_post.slug}
  end

  defp maybe_update_db_slug(db_post, desired_slug, group_slug) do
    with {:ok, valid_slug} <- SlugHelpers.validate_slug(desired_slug),
         false <- SlugHelpers.slug_exists?(group_slug, valid_slug),
         {:ok, _} <- DBStorage.update_post(db_post, %{slug: valid_slug}) do
      {:ok, valid_slug}
    else
      true ->
        {:error, :slug_already_exists}

      {:error, %Ecto.Changeset{} = changeset} ->
        Logger.warning("[Publishing] slug update changeset error: #{inspect(changeset.errors)}")

        if slug_unique_violation?(changeset),
          do: {:error, :slug_already_exists},
          else: {:error, :db_update_failed}

      {:error, reason} ->
        Logger.warning("[Publishing] slug update failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # `unique_constraint([:group_uuid, :slug])` files its error under the FIRST
  # field, `:group_uuid`, so a check for a `:slug` key never saw a lost race:
  # the save answered `:db_update_failed` and rolled the content back with it.
  defp slug_unique_violation?(%Ecto.Changeset{errors: errors}) do
    Enum.any?(errors, fn {_field, {_message, meta}} ->
      meta[:constraint] == :unique and
        to_string(meta[:constraint_name]) == "idx_publishing_posts_group_slug"
    end)
  end

  defp do_update_post_in_db(
         db_post,
         post,
         params,
         group_slug,
         desired_slug,
         audit_meta,
         locked_check
       ) do
    version_number = post[:version] || 1
    version = DBStorage.get_version(db_post.uuid, version_number)

    if version do
      language = post[:language] || LanguageHelpers.get_primary_language()
      post_metadata = post[:metadata] || %{}
      # nil = the save carries no body: the row keeps the one it has
      # (`upsert_post_content/6`). Live editing writes the body through its
      # room, so a field save must not write the editor's copy over it.
      content = Map.get(params, "content")
      new_title = resolve_post_title(params, post, content)
      new_status = Map.get(params, "status", post_metadata[:status] || "draft")

      # Promote any legacy content.data keys that V2 stores at the version
      # level (description / featured_image_uuid / seo_title / excerpt). The
      # whitelist in `preserve_content_data` would otherwise wipe them on this
      # save; promotion runs once per legacy row and is logged via Activity.
      legacy_promotions = collect_legacy_content_promotions(version, language)

      write_ctx = %{
        language: language,
        new_title: new_title,
        content: content,
        params: params,
        post: post,
        db_post: db_post,
        audit_meta: audit_meta,
        legacy_promotions: legacy_promotions,
        desired_slug: desired_slug,
        group_slug: group_slug,
        locked_check: locked_check
      }

      with :ok <- validate_title_for_publish(language, new_status, new_title),
           {:ok, {db_post, final_slug}} <- persist_post_update(version, write_ctx) do
        log_legacy_metadata_promoted(legacy_promotions, version, language)
        read_updated_post(db_post, group_slug, final_slug, language, version_number)
      end
    else
      {:error, :not_found}
    end
  end

  # Persist the three coupled writes of a post update in ONE transaction.
  # `upsert_post_content/6` strips the legacy V1 keys (description,
  # featured_image_uuid, seo_title, excerpt) from the content row that
  # `update_version_defaults/4` then re-persists at the version level. Without the
  # transaction, a failure in between committed the wipe but not the promotion —
  # destroying those values permanently (M3).
  defp persist_post_update(version, ctx) do
    repo = PhoenixKit.RepoHelper.repo()

    repo.transaction(fn ->
      # Serialize with publish/unpublish/delete (they take this same FOR
      # UPDATE lock). Without it, save_writable_status's check raced a
      # concurrent publish (archiving the version it had just made live),
      # and the version.data merge below read-modify-wrote a
      # pre-transaction snapshot — parallel AI translation jobs lost each
      # other's tags and legacy promotions.
      locked = DBStorage.lock_post_row!(repo, ctx.db_post.uuid)

      # Fresh read under the lock — the caller's struct predates it.
      version = DBStorage.get_version_by_uuid(version.uuid) || version

      case run_locked_check(ctx.locked_check, locked, version) do
        :ok -> :ok
        {:error, reason} -> repo.rollback(reason)
      end

      with {:ok, final_slug} <- resolve_slug_in_tx(ctx),
           :ok <-
             upsert_post_content(
               version,
               ctx.language,
               ctx.new_title,
               ctx.content,
               ctx.params,
               ctx.post
             ),
           :ok <- sync_default_url_slugs(ctx.db_post, final_slug),
           :ok <- update_version_defaults(version, ctx.params, ctx.post, ctx.legacy_promotions),
           {:ok, synced} <- maybe_sync_datetime_and_audit(ctx.db_post, ctx.params, ctx.audit_meta) do
        {synced, final_slug}
      else
        {:error, reason} -> repo.rollback(reason)
      end
    end)
  end

  # `fun` is the optional :locked_check hook (see update_post/4). A nil lock with a hook
  # means the post row is gone; the hook never runs on a missing row.
  defp run_locked_check(nil, _locked, _version), do: :ok
  defp run_locked_check(_fun, nil, _version), do: {:error, :not_found}
  defp run_locked_check(fun, locked, version) when is_function(fun, 2), do: fun.(locked, version)

  # Timestamp-mode posts have no slug to move; slug-mode ones rename here so
  # the rename shares the fate of everything else in the save.
  defp resolve_slug_in_tx(%{desired_slug: nil}), do: {:ok, nil}

  defp resolve_slug_in_tx(ctx),
    do: maybe_update_db_slug(ctx.db_post, ctx.desired_slug, ctx.group_slug)

  # A post-slug rename must carry the primary language's url_slug with it.
  # That row is stamped with the post slug at creation (create_content), so on
  # a fresh post the very first autosave freezes the public URL at however
  # much title was typed in that window — every later rename moved the post
  # row while the content row (which is what public routing resolves) kept the
  # frozen slug. Runs AFTER upsert_post_content so it also catches the row that
  # upsert just re-wrote with the pre-rename slug via its "empty means leave
  # alone" rule. Translations never follow: their URL is their own, and
  # carrying them along gave an `et` page a transliteration of the Russian
  # title (issue #54). A customized primary url_slug is left alone too.
  defp sync_default_url_slugs(_db_post, nil), do: :ok

  defp sync_default_url_slugs(%{slug: old_slug}, final_slug) when final_slug == old_slug, do: :ok

  defp sync_default_url_slugs(db_post, final_slug) do
    DBStorage.rename_default_url_slugs(
      db_post.uuid,
      db_post.slug,
      final_slug,
      LanguageHelpers.get_primary_language()
    )

    :ok
  end

  @default_title Constants.default_title()

  defp validate_title_for_publish(language, @status_published, title)
       when title in ["", @default_title] do
    primary_language = LanguageHelpers.get_primary_language()

    if language == primary_language,
      do: {:error, :title_required},
      else: :ok
  end

  defp validate_title_for_publish(_language, _status, _title), do: :ok

  defp read_updated_post(db_post, group_slug, final_slug, language, version_number) do
    if db_post.mode == "timestamp" do
      DBStorage.read_post_by_datetime(
        group_slug,
        db_post.post_date,
        db_post.post_time,
        language,
        version_number
      )
    else
      DBStorage.read_post(group_slug, final_slug || db_post.slug, language, version_number)
    end
  end

  defp resolve_post_title(params, post, _content) do
    post_metadata = post[:metadata] || %{}

    Map.get(params, "title") ||
      post_metadata[:title] ||
      Constants.default_title()
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Writes title + content + language + url_slug to the content row.
  # Content rows no longer carry status or featured_image_uuid — those live on the version.
  # A save without "content" or "title" leaves that column as the row has it:
  # partial saves (a status change from the listing, a field save from the
  # editor, the machine API's metadata tools) must not write a stale copy of
  # the body or title back over a newer one. A row that does not exist yet
  # takes the caller's post as before.
  defp upsert_post_content(version, language, new_title, content, params, post) do
    existing_content = DBStorage.get_content(version.uuid, language)
    existing_url_slug = if existing_content, do: existing_content.url_slug
    existing_data = if existing_content, do: existing_content.data || %{}, else: %{}

    content = kept_body(content, existing_content, post)
    new_title = kept_title(new_title, existing_content, params)

    resolved_url_slug =
      case Map.fetch(params, "url_slug") do
        # A key that's present but empty means "leave it alone", not "clear
        # it". Taking it literally blanked the content row's slug AND filed
        # the old one as a previous slug, so the post lost its URL and gained
        # a redirect pointing at nothing. The editor always sends a string, so
        # this is about programmatic callers passing a partial map.
        {:ok, val} when val in [nil, ""] -> existing_url_slug
        {:ok, val} -> val
        :error -> existing_url_slug
      end

    # Content data only holds content-row-specific metadata (previous_url_slugs, etc.)
    content_data =
      existing_data
      |> preserve_content_data(params, post)
      |> record_previous_url_slug(existing_url_slug, resolved_url_slug)
      |> put_og_overrides(params)

    case DBStorage.upsert_content(%{
           version_uuid: version.uuid,
           language: language,
           title: new_title,
           content: content,
           url_slug: resolved_url_slug,
           data: content_data
         }) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp kept_body(content, _existing, _post) when is_binary(content), do: content
  defp kept_body(nil, %{content: content}, _post), do: content || ""
  defp kept_body(nil, nil, post), do: post[:content] || ""

  defp kept_title(new_title, nil, _params), do: new_title

  defp kept_title(new_title, existing, params) do
    if Map.has_key?(params, "title"), do: new_title, else: existing.title || new_title
  end

  # `_stale_fixer` is the merge-conflict recovery stash (StaleFixer's
  # discarded-body snapshots) — without it in the whitelist, the first edit
  # after a heal wiped the only copy of the discarded text.
  @content_only_data_keys ~w(previous_url_slugs updated_by_uuid custom_css og _stale_fixer _live_stash)
  @og_override_form_keys ~w(og_title og_description og_image_uuid)
  @legacy_promotable_keys ~w(description featured_image_uuid seo_title excerpt)

  # Preserve content-row-specific data on save.
  #
  # Three keys are genuinely per-language and stay on the content row:
  #   * `previous_url_slugs` — old slugs for 301 redirects
  #   * `updated_by_uuid`    — last-editor audit per language
  #   * `custom_css`         — per-language custom CSS
  #
  # Four V1 keys (`description`, `featured_image_uuid`, `seo_title`,
  # `excerpt`) are now version-level in V2; they're promoted up to
  # `version.data` by `collect_legacy_content_promotions/2` BEFORE this
  # function runs and then dropped here. The promotion happens once per
  # legacy row and is logged via `ActivityLog.log/1`.
  defp preserve_content_data(existing_data, _params, _post) do
    Map.take(existing_data, @content_only_data_keys)
  end

  # When a content row's custom url_slug changes, record the OLD slug so the
  # 301-redirect machinery (find_by_previous_url_slug/3) can forward its stale
  # URLs to the new one. Without this writer the whole previous-slug system
  # consumed data nothing produced — renaming a url_slug 404'd every old URL.
  #
  # The new slug is dropped from the history (so reverting A->B->A can't leave a
  # previous-slug pointing at the current URL, which would 301-loop), and the
  # list is deduped, newest-first.
  defp record_previous_url_slug(data, old_slug, new_slug)
       when old_slug in [nil, ""] or old_slug == new_slug,
       do: data

  defp record_previous_url_slug(data, old_slug, new_slug) do
    previous = data["previous_url_slugs"] || []

    updated =
      [old_slug | previous]
      |> Enum.reject(&(&1 in [nil, "", new_slug]))
      |> Enum.uniq()

    Map.put(data, "previous_url_slugs", updated)
  end

  # Write the per-language OpenGraph override into content.data["og"] from the
  # flat editor form fields (og_title / og_description / og_image_uuid).
  #
  # Authoritative only when the save actually carries og_* fields (the editor's
  # meta form does). A blank field clears that override key; clearing all three
  # drops the "og" map entirely. Saves that don't include og_* fields at all
  # (AI translation, programmatic update_post callers) leave the existing
  # override untouched — it survives via @content_only_data_keys above.
  defp put_og_overrides(data, params) do
    if Enum.any?(@og_override_form_keys, &Map.has_key?(params, &1)) do
      og =
        %{}
        |> maybe_put_og("title", Map.get(params, "og_title"))
        |> maybe_put_og("description", Map.get(params, "og_description"))
        |> maybe_put_og("image_uuid", Map.get(params, "og_image_uuid"))

      if map_size(og) == 0, do: Map.delete(data, "og"), else: Map.put(data, "og", og)
    else
      data
    end
  end

  defp maybe_put_og(map, key, value) when is_binary(value) do
    case String.trim(value) do
      "" -> map
      trimmed -> Map.put(map, key, trimmed)
    end
  end

  defp maybe_put_og(map, _key, _value), do: map

  # Reads the current content row and returns a map of legacy V1 keys that
  # are present on `content.data` but absent from `version.data`. The caller
  # merges this into the version update so the values land at the version
  # level on the same save the content row gets wiped clean. Returns `%{}`
  # when there's nothing to promote (the steady-state path).
  defp collect_legacy_content_promotions(version, language) do
    existing_content = DBStorage.get_content(version.uuid, language)
    content_data = (existing_content && existing_content.data) || %{}
    version_data = data_of(version)

    Enum.reduce(@legacy_promotable_keys, %{}, fn key, acc ->
      maybe_promote_key(acc, key, content_data, version_data)
    end)
  end

  defp maybe_promote_key(acc, key, content_data, version_data) do
    with {:ok, value} <- Map.fetch(content_data, key),
         false <- Map.has_key?(version_data, key) do
      Map.put(acc, key, value)
    else
      _ -> acc
    end
  end

  defp log_legacy_metadata_promoted(promotions, _version, _language) when promotions == %{},
    do: :ok

  defp log_legacy_metadata_promoted(promotions, version, language) do
    ActivityLog.log(%{
      action: "publishing.content.metadata_promoted",
      mode: "auto",
      resource_type: "publishing_content",
      resource_uuid: version.uuid,
      metadata: %{
        "language" => language,
        "version_uuid" => version.uuid,
        "promoted_keys" => Map.keys(promotions)
      }
    })

    :ok
  end

  @doc """
  Updates version.data with metadata like featured_image_uuid, description, seo_title, tags, etc.

  Version is the source of truth for all post metadata beyond title and body.
  Merges new values into existing version.data, preserving keys not present in
  the update. The optional `legacy_promotions` map is merged in BEFORE the
  user updates so legacy content.data values fall through unchanged when the
  user didn't touch them — the promotion path that pairs with
  `preserve_content_data`'s whitelist (see posts.ex `do_update_post_in_db`).
  """
  @spec update_version_defaults(struct(), map(), map(), map()) :: :ok | {:error, term()}
  def update_version_defaults(version, params, post, legacy_promotions \\ %{}) do
    existing_data = data_of(version)
    post_metadata = post[:metadata] || %{}

    new_data =
      existing_data
      |> Map.merge(legacy_promotions)
      |> maybe_put_version_field("featured_image_uuid", Map.get(params, "featured_image_uuid"))
      |> maybe_put_version_field(
        "description",
        Map.get(params, "description", post_metadata[:description])
      )
      |> maybe_put_version_field("seo_title", Map.get(params, "seo_title"))
      |> maybe_put_version_field("tags", resolve_tags(version, params))
      |> maybe_put_version_field("category_uuids", resolve_category_uuids(params, post[:group]))
      |> maybe_put_version_field("excerpt", Map.get(params, "excerpt"))
      |> maybe_put_version_field("featured", normalize_featured(Map.get(params, "featured")))
      # Public `?v=N` browsing is gated on this and the mapper reads it, but no
      # write path existed — so the setting could never actually be turned on.
      |> maybe_put_version_field(
        "allow_version_access",
        normalize_featured(Map.get(params, "allow_version_access"))
      )
      # Core's Sitemap source reads `metadata.sitemap_exclude` off the post map.
      |> maybe_put_version_field(
        "sitemap_exclude",
        normalize_featured(Map.get(params, "sitemap_exclude"))
      )
      |> put_audio_uuid(Map.get(params, "audio_uuid"))
      |> put_custom_fields(params)
      |> put_version_label(params)

    # Also update version-level status and published_at if provided.
    # "published" is NEVER written here — it is set atomically with
    # active_version_uuid by Versions.publish_version/4. Writing it here (a
    # separate transaction) let a save commit status=published while the paired
    # publish rolled back (e.g. empty primary title), leaving a post that reads
    # "published" with no active version — admin shows published, public 404s (M4).
    version_attrs =
      %{data: new_data}
      |> maybe_put(:status, save_writable_status(version, Map.get(params, "status")))
      |> maybe_put(:published_at, parse_published_at_from_params(params))

    case DBStorage.update_version(version, version_attrs) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Absent: left alone. Present: the whole map is replaced (a field left out
  # is removed), and an empty map drops the key.
  defp put_custom_fields(data, params) do
    case Map.fetch(params, "custom_fields") do
      :error ->
        data

      {:ok, fields} ->
        case PublishingVersion.normalize_custom_fields(fields) do
          empty when map_size(empty) == 0 -> Map.delete(data, "custom_fields")
          normalized -> Map.put(data, "custom_fields", normalized)
        end
    end
  end

  # Absent: left alone; blank: removed.
  defp put_version_label(data, params) do
    case Map.fetch(params, "version_label") do
      :error ->
        data

      {:ok, label} ->
        case PublishingVersion.normalize_label(label) do
          nil -> Map.delete(data, "label")
          label -> Map.put(data, "label", label)
        end
    end
  end

  defp maybe_put_version_field(data, _key, nil), do: data
  defp maybe_put_version_field(data, key, value), do: Map.put(data, key, value)

  # nil = the field wasn't submitted, leave it alone. "" = the picker was
  # cleared, so DROP the key instead of storing a blank every reader has to
  # special-case. Dropping is safe for this key specifically because
  # "audio_uuid" is not in @legacy_promotable_keys — for a promotable key
  # (e.g. featured_image_uuid) an absent key is the signal to re-promote the
  # legacy content-level value, so deleting would resurrect what the user
  # just cleared.
  defp put_audio_uuid(data, nil), do: data

  defp put_audio_uuid(data, value) when is_binary(value) do
    if String.trim(value) == "",
      do: Map.delete(data, "audio_uuid"),
      else: Map.put(data, "audio_uuid", value)
  end

  defp put_audio_uuid(data, _value), do: data

  # Tags ARE body hashtags (boss call 2026-07-28), and the body is their ONLY
  # source: a save carrying content re-derives the version's tags as the union
  # of hashtags across all of its language bodies (the just-saved row is
  # already upserted in this transaction, so a fresh read sees it); a save
  # without content leaves tags alone. A caller-supplied "tags" list is
  # deliberately ignored — a second way to set tags would let a post carry a
  # tag that appears nowhere in its prose, which is exactly the state the
  # post page can no longer display now that the chip row is gone.
  defp resolve_tags(version, params) do
    if is_binary(Map.get(params, "content")) do
      DBStorage.batch_load_contents([version.uuid])
      |> Map.get(version.uuid, [])
      |> Hashtags.extract_all()
    end
  end

  # Categories filed against this version. `nil` (key absent) leaves the
  # existing filing alone, so a save that doesn't carry the field — an
  # autosave from a context that never loaded the picker, a translation
  # write — can't quietly unfile a post. An empty list is a real answer:
  # somebody removed the last chip, and that has to stick.
  #
  # Only categories of the post's own group are filed: the picker's event
  # carries client-sent uuids, and anything else was stored as it came.
  defp resolve_category_uuids(params, group_slug) do
    case Map.get(params, "category_uuids") do
      list when is_list(list) ->
        list |> Enum.filter(&is_binary/1) |> Enum.uniq() |> only_group_categories(group_slug)

      _ ->
        nil
    end
  end

  defp only_group_categories([], _group_slug), do: []

  defp only_group_categories(uuids, group_slug) when is_binary(group_slug) do
    known = group_slug |> Categories.categories_by_uuids(uuids) |> MapSet.new(& &1.uuid)
    Enum.filter(uuids, &MapSet.member?(known, &1))
  end

  defp only_group_categories(uuids, _group_slug),
    do: Enum.filter(uuids, &match?({:ok, _}, Ecto.UUID.cast(&1)))

  # Normalizes the editor's "featured" checkbox into a boolean for version.data.
  # `nil` (key absent) is preserved so a save that doesn't carry the field leaves
  # the existing flag untouched; the editor always submits "true"/"false", so an
  # explicit uncheck writes `false` (maybe_put_version_field only skips nil).
  defp normalize_featured(nil), do: nil
  defp normalize_featured(value) when value in [true, "true", "on"], do: true
  defp normalize_featured(value) when value in [false, "false", "off", ""], do: false
  defp normalize_featured(_value), do: nil

  # Drop a "published" status so it is never written outside publish_version/4's
  # atomic transaction (see update_version_defaults/4). draft/archived/nil pass
  # through unchanged.
  defp deferred_publish_status(@status_published), do: nil
  defp deferred_publish_status(status), do: status

  # The same reservation, in the other direction.
  #
  # A save carries the whole form, and a form is a snapshot of what the page
  # knew when it loaded. Open a draft in two languages, publish from one, and
  # the other still holds `status => "draft"`; its next autosave writes that
  # back over the version the publish just made live. The post is then live by
  # its pointer and a draft by its status — the public page still serves it,
  # because the join follows the pointer, while the admin list says draft and
  # `stale_fixer` won't repair it (it only heals a missing pointer).
  #
  # Taking a version down is `unpublish_post/3`'s job, where it happens under
  # the post lock together with the pointer. So a plain save may set any status
  # on a version that isn't live, and none at all on the one that is.
  defp save_writable_status(version, status) do
    status = deferred_publish_status(status)

    if status && demotes_live_version?(version, status) do
      nil
    else
      status
    end
  end

  defp demotes_live_version?(%{uuid: version_uuid, post_uuid: post_uuid}, status)
       when status in ["draft", "archived"] do
    case DBStorage.get_post_by_uuid(post_uuid) do
      %{active_version_uuid: ^version_uuid} -> true
      _ -> false
    end
  end

  defp demotes_live_version?(_version, _status), do: false

  defp parse_published_at_from_params(params) do
    case Map.get(params, "published_at") do
      nil ->
        nil

      "" ->
        nil

      dt_string when is_binary(dt_string) ->
        case DateTime.from_iso8601(dt_string) do
          {:ok, dt, _} -> dt
          _ -> nil
        end

      dt ->
        dt
    end
  end

  # Combined post-row update: timestamp-mode date/time sync (when
  # `published_at` changed) + audit metadata (`updated_by_uuid`).
  # Issuing both as a single `update_post/2` halves the number of
  # round-trips per save (PR #2 review #6) and keeps the post row's
  # `updated_at` consistent across the two concerns.
  defp maybe_sync_datetime_and_audit(db_post, params, audit_meta) do
    attrs =
      %{}
      |> add_datetime_sync_attrs(db_post, params)
      |> maybe_put(:updated_by_uuid, audit_meta[:updated_by_uuid])

    if map_size(attrs) == 0 do
      {:ok, db_post}
    else
      case DBStorage.update_post(db_post, attrs) do
        {:ok, updated} -> {:ok, updated}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp add_datetime_sync_attrs(attrs, %{mode: "timestamp"} = db_post, params) do
    case parse_published_at_from_params(params) do
      nil ->
        attrs

      %DateTime{} = dt ->
        new_date = DateTime.to_date(dt)
        new_time = %Time{hour: dt.hour, minute: dt.minute, second: 0, microsecond: {0, 0}}

        if new_date != db_post.post_date or new_time != db_post.post_time do
          attrs
          |> Map.put(:post_date, new_date)
          |> Map.put(:post_time, new_time)
        else
          attrs
        end
    end
  end

  defp add_datetime_sync_attrs(attrs, _db_post, _params), do: attrs

  # Only drop group prefix if there are more elements after it
  # This prevents dropping the post slug when it matches the group slug
  defp drop_group_prefix([group_slug | rest], group_slug) when rest != [], do: rest
  defp drop_group_prefix(list, _), do: list

  # A content or version row's `data` map. The schema defaults it to `%{}`,
  # but a row written before that default (or by hand) can hold NULL.
  defp data_of(%{data: %{} = data}), do: data
  defp data_of(_row), do: %{}
end
