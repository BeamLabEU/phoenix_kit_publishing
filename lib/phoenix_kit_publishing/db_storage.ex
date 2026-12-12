defmodule PhoenixKit.Modules.Publishing.DBStorage do
  @moduledoc """
  Database storage layer for the Publishing module.

  Provides CRUD operations for publishing groups, posts, versions, and contents
  via PostgreSQL with Ecto.
  """

  import Ecto.Query

  alias PhoenixKit.Modules.Publishing.ActivityLog
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.DBStorage.Mapper
  alias PhoenixKit.Modules.Publishing.GroupSlugs
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.ListingCache
  alias PhoenixKit.Modules.Publishing.PostAccess
  alias PhoenixKit.Modules.Publishing.PublishingContent
  alias PhoenixKit.Modules.Publishing.PublishingGroup
  alias PhoenixKit.Modules.Publishing.PublishingPost
  alias PhoenixKit.Modules.Publishing.PublishingVersion

  require Logger

  # Literals here rather than calls: these appear in function heads and Ecto
  # query fragments, where only a compile-time value is allowed.
  @status_published Constants.status_published()
  @status_draft Constants.status_draft()

  @typep changeset_or_struct(struct) ::
           {:ok, struct} | {:error, Ecto.Changeset.t()}

  defp repo, do: PhoenixKit.RepoHelper.repo()

  # ===========================================================================
  # Groups
  # ===========================================================================

  @doc "Creates a publishing group."
  @spec create_group(map()) :: changeset_or_struct(PublishingGroup.t())
  def create_group(attrs) do
    %PublishingGroup{}
    |> PublishingGroup.changeset(attrs)
    |> repo().insert()
    |> group_slugs_changed()
  end

  @doc "Updates a publishing group."
  @spec update_group(PublishingGroup.t(), map()) :: changeset_or_struct(PublishingGroup.t())
  def update_group(%PublishingGroup{} = group, attrs) do
    group
    |> PublishingGroup.changeset(attrs)
    |> repo().update()
    |> group_slugs_changed()
  end

  # RouterDispatch's slug set (`GroupSlugs`) must never miss a group.
  defp group_slugs_changed({:ok, _} = result) do
    GroupSlugs.erase()
    result
  end

  defp group_slugs_changed(result), do: result

  @doc "Gets a group by slug."
  @spec get_group_by_slug(String.t()) :: PublishingGroup.t() | nil
  def get_group_by_slug(slug) do
    repo().get_by(PublishingGroup, slug: slug)
  end

  @doc "Gets a group by UUID."
  @spec get_group(String.t()) :: PublishingGroup.t() | nil
  def get_group(uuid) do
    repo().get(PublishingGroup, uuid)
  end

  @doc "Lists groups ordered by position. Filters by status (default: active only)."
  @spec list_groups(String.t() | nil) :: [PublishingGroup.t()]
  def list_groups(status \\ "active") do
    query = from(g in PublishingGroup, order_by: [asc: g.position, asc: g.name])

    if status do
      where(query, [g], g.status == ^status)
    else
      query
    end
    |> repo().all()
  end

  @doc """
  Every group slug, regardless of status — the set a new slug has to avoid.

  `idx_publishing_groups_slug` is a plain UNIQUE index with no status predicate,
  so a TRASHED group still owns its slug. A uniqueness probe built from
  `list_groups/1` (active only) therefore handed `create_group/1` a slug the
  insert could not write, and the constraint error surfaced as a bare
  "already exists" against a group the admin can no longer see.
  """
  @spec all_group_slugs() :: [String.t()]
  def all_group_slugs do
    repo().all(from(g in PublishingGroup, select: g.slug))
  end

  @doc "Trashes a group by setting status to 'trashed'."
  @spec trash_group(PublishingGroup.t()) :: changeset_or_struct(PublishingGroup.t())
  def trash_group(%PublishingGroup{} = group) do
    update_group(group, %{status: "trashed"})
  end

  @doc "Restores a trashed group by setting status to 'active'."
  @spec restore_group(PublishingGroup.t()) :: changeset_or_struct(PublishingGroup.t())
  def restore_group(%PublishingGroup{} = group) do
    update_group(group, %{status: "active"})
  end

  @doc "Deletes a group and all its posts (cascade)."
  @spec delete_group(PublishingGroup.t()) :: changeset_or_struct(PublishingGroup.t())
  def delete_group(%PublishingGroup{} = group) do
    group |> repo().delete() |> group_slugs_changed()
  end

  # ===========================================================================
  # Posts
  # ===========================================================================

  @doc "Creates a post within a group."
  @spec create_post(map()) :: changeset_or_struct(PublishingPost.t())
  def create_post(attrs) do
    %PublishingPost{}
    |> PublishingPost.changeset(attrs)
    |> repo().insert()
  end

  @doc "Updates a post."
  @spec update_post(PublishingPost.t(), map()) :: changeset_or_struct(PublishingPost.t())
  def update_post(%PublishingPost{} = post, attrs) do
    post
    |> PublishingPost.changeset(attrs)
    |> repo().update()
  end

  @doc """
  Gets a post by group slug and post slug. Excludes trashed posts.

  Preloads `:active_version` so that downstream `get_active_version/1` calls
  read from the in-memory association instead of issuing a second query — the
  read-then-resolve hot path becomes a single round trip. The group, the
  active version and the version's `:post` (this same row) come from joins in
  that one query; preloaded separately they were two more round trips.
  """
  @spec get_post(String.t(), String.t()) :: PublishingPost.t() | nil
  def get_post(group_slug, post_slug) do
    from(p in PublishingPost,
      join: g in assoc(p, :group),
      left_join: av in assoc(p, :active_version),
      where: g.slug == ^group_slug and p.slug == ^post_slug and is_nil(p.trashed_at),
      preload: [group: g, active_version: {av, post: p}]
    )
    |> repo().one()
  end

  @doc """
  Gets a timestamp-mode post by date and time.

  Truncates seconds from the input time since URLs use HH:MM format only,
  and new posts are stored with seconds zeroed. For older posts with non-zero
  seconds, falls back to hour:minute matching.
  """
  @spec get_post_by_datetime(String.t(), Date.t(), Time.t() | nil) :: PublishingPost.t() | nil
  def get_post_by_datetime(group_slug, %Date{} = date, nil) do
    # Date-only lookup — return the first post on this date (by time asc)
    # Preload :active_version (see get_post/2 docstring).
    from(p in PublishingPost,
      join: g in assoc(p, :group),
      left_join: av in assoc(p, :active_version),
      where: g.slug == ^group_slug and p.post_date == ^date and is_nil(p.trashed_at),
      order_by: [asc: p.post_time],
      limit: 1,
      preload: [group: g, active_version: {av, post: p}]
    )
    |> repo().one()
  end

  def get_post_by_datetime(group_slug, %Date{} = date, %Time{} = time) do
    # Normalize to zero seconds (URLs only carry HH:MM)
    normalized_time = %Time{hour: time.hour, minute: time.minute, second: 0, microsecond: {0, 0}}

    # Try exact match first (fast, uses index, works for all properly-stored posts)
    # Preload :active_version (see get_post/2 docstring).
    result =
      from(p in PublishingPost,
        join: g in assoc(p, :group),
        left_join: av in assoc(p, :active_version),
        where:
          g.slug == ^group_slug and p.post_date == ^date and p.post_time == ^normalized_time and
            is_nil(p.trashed_at),
        preload: [group: g, active_version: {av, post: p}]
      )
      |> repo().one()

    if result do
      result
    else
      # Fallback for older posts stored with non-zero seconds
      hour = time.hour
      minute = time.minute

      from(p in PublishingPost,
        join: g in assoc(p, :group),
        left_join: av in assoc(p, :active_version),
        where:
          g.slug == ^group_slug and p.post_date == ^date and is_nil(p.trashed_at) and
            fragment(
              "EXTRACT(HOUR FROM ?)::integer = ? AND EXTRACT(MINUTE FROM ?)::integer = ?",
              p.post_time,
              ^hour,
              p.post_time,
              ^minute
            ),
        order_by: [asc: p.post_time],
        limit: 1,
        preload: [group: g, active_version: {av, post: p}]
      )
      |> repo().one()
    end
  end

  @doc """
  Returns true if the `(group, date, minute)` timestamp slot is occupied by ANY
  post — including trashed ones.

  `get_post_by_datetime/3` filters out trashed posts (correct for serving), but
  the unique index on `(group_uuid, post_date, post_time)` includes them (to
  protect restore). So availability probes must see trashed rows too, otherwise a
  trashed post's slot looks free, the insert hits the index, and the collision
  retry can never resolve it.
  """
  @spec timestamp_slot_taken?(String.t(), Date.t(), Time.t()) :: boolean()
  def timestamp_slot_taken?(group_slug, date, time) do
    normalized_time = %Time{hour: time.hour, minute: time.minute, second: 0, microsecond: {0, 0}}

    from(p in PublishingPost,
      join: g in assoc(p, :group),
      where: g.slug == ^group_slug and p.post_date == ^date and p.post_time == ^normalized_time
    )
    |> repo().exists?()
  end

  @doc """
  The uuid of the post holding a timestamp slot in the group, trashed or not
  (the unique index covers both), or nil when the slot is free.
  """
  @spec timestamp_slot_holder(String.t(), Date.t(), Time.t()) :: String.t() | nil
  def timestamp_slot_holder(group_slug, date, time) do
    normalized_time = %Time{hour: time.hour, minute: time.minute, second: 0, microsecond: {0, 0}}

    from(p in PublishingPost,
      join: g in assoc(p, :group),
      where: g.slug == ^group_slug and p.post_date == ^date and p.post_time == ^normalized_time,
      select: p.uuid,
      limit: 1
    )
    |> repo().one()
  end

  @doc """
  Whether a post in the group, trashed or not, holds `slug`. The unique index
  `idx_publishing_posts_group_slug` covers trashed posts too (a trashed post
  can be restored under its slug), so a probe that skips them hands out a slug
  the insert then refuses.
  """
  @spec post_slug_taken?(String.t(), String.t()) :: boolean()
  def post_slug_taken?(group_slug, slug) do
    from(p in PublishingPost,
      join: g in assoc(p, :group),
      where: g.slug == ^group_slug and p.slug == ^slug
    )
    |> repo().exists?()
  end

  @doc "Gets a post by UUID with preloads."
  @spec get_post_by_uuid(String.t(), list(atom() | tuple())) :: PublishingPost.t() | nil
  # The group in the same query: every read by uuid wants it (the post's
  # group decides its URL, its cache and its topic), and a separate preload
  # was a second round trip on each of them.
  def get_post_by_uuid(uuid, [:group]) do
    from(p in PublishingPost,
      left_join: g in assoc(p, :group),
      where: p.uuid == ^uuid,
      preload: [group: g]
    )
    |> repo().one()
  end

  def get_post_by_uuid(uuid, preloads) do
    PublishingPost
    |> repo().get(uuid)
    |> maybe_preload(preloads)
  end

  def get_post_by_uuid(uuid), do: get_post_by_uuid(uuid, [])

  @doc """
  The same fetch, but only if the post really belongs to `group_slug`.

  Every group-scoped mutation takes a group from the page the caller is on
  and a uuid from the event they sent, and those two are not checked against
  each other by `get_post_by_uuid/2` — it looks up the uuid alone. A post
  uuid is not a secret (the public comment form renders one), so the pairing
  has to be verified rather than assumed: the group decides which cache to
  rebuild, which topic to broadcast on, and what the audit row says the
  actor touched. Answering for a post in another group gets all three wrong,
  and would be a straightforward hole the moment permissions become
  per-group rather than per-module.
  """
  @spec get_group_post_by_uuid(String.t(), String.t(), list()) :: PublishingPost.t() | nil
  def get_group_post_by_uuid(group_slug, uuid, preloads \\ []) do
    case Ecto.UUID.cast(uuid) do
      {:ok, uuid} ->
        from(p in PublishingPost,
          join: g in assoc(p, :group),
          where: p.uuid == ^uuid and g.slug == ^group_slug
        )
        |> repo().one()
        |> maybe_preload(preloads)

      :error ->
        nil
    end
  end

  # The first two keys of the listing order, shared with the keyset of `list_posts_page/3`.
  defmacrop sort_date(p) do
    quote do
      coalesce(unquote(p).post_date, fragment("CAST(? AS DATE)", unquote(p).inserted_at))
    end
  end

  defmacrop sort_time(p) do
    quote do
      coalesce(unquote(p).post_time, fragment("CAST(? AS TIME)", unquote(p).inserted_at))
    end
  end

  @doc "Lists posts in a group, optionally filtered by status. Excludes trashed by default."
  @spec list_posts(String.t(), String.t() | nil) :: [PublishingPost.t()]
  def list_posts(group_slug, status \\ nil) do
    group_slug |> posts_query(status) |> repo().all()
  end

  defp posts_query(group_slug, status) do
    # Base query has no trashed_at filter — each status branch adds its own.
    # Composing additively means future base-query refinements (e.g. extra
    # joins / preloads) can't be silently dropped by a status branch that
    # rebuilds from scratch.
    base =
      from(p in PublishingPost,
        join: g in assoc(p, :group),
        where: g.slug == ^group_slug,
        preload: [group: g]
      )

    base
    |> filter_by_status(status)
    |> order_by_mode()
  end

  @doc """
  One page of `list_posts/2`, cut in the query: `{:ok, %{rows, total, more?}}` with at most `limit`
  rows after the post `:after` (a uuid; `:error` when it is not in the list), in
  the order of `list_posts/2` with the uuid as the last tie-break. `:allow` limits the list to
  those post uuids. `total` is the size of the whole filtered list.
  """
  @spec list_posts_page(String.t(), String.t() | nil, keyword()) ::
          {:ok, %{rows: [PublishingPost.t()], total: non_neg_integer(), more?: boolean()}}
          | :error
  def list_posts_page(group_slug, status, opts) do
    limit = Keyword.fetch!(opts, :limit)

    query =
      group_slug
      |> posts_query(status)
      |> allow_posts(Keyword.get(opts, :allow))

    unordered = query |> exclude(:order_by) |> exclude(:preload)
    total = unordered |> select([p], count(p.uuid)) |> repo().one()

    with {:ok, page_query} <- after_post(query, unordered, Keyword.get(opts, :after)) do
      rows = page_query |> order_by([p], desc: p.uuid) |> limit(^(limit + 1)) |> repo().all()
      {page, rest} = Enum.split(rows, limit)
      {:ok, %{rows: page, total: total, more?: rest != []}}
    end
  end

  defp allow_posts(query, nil), do: query
  defp allow_posts(query, uuids), do: where(query, [p], p.uuid in ^uuids)

  defp after_post(query, _unordered, nil), do: {:ok, query}

  defp after_post(query, unordered, uuid) do
    key =
      unordered
      |> where([p], p.uuid == ^uuid)
      |> select([p], {sort_date(p), sort_time(p), p.inserted_at})
      |> repo().one()

    case key do
      nil ->
        :error

      {date, time, inserted_at} ->
        {:ok,
         where(
           query,
           [p],
           fragment(
             "(?, ?, ?, ?) < (?, ?, ?, ?)",
             sort_date(p),
             sort_time(p),
             p.inserted_at,
             p.uuid,
             type(^date, :date),
             type(^time, :time),
             type(^inserted_at, :utc_datetime),
             type(^uuid, Ecto.UUID)
           )
         )}
    end
  end

  # A post is published when it points at a live version — the same sentence
  # the timestamp and slug listing queries each used to spell out for
  # themselves, one of them nested a level deeper than the other.
  defp by_publish_state(query, @status_published),
    do: where(query, [p], not is_nil(p.active_version_uuid))

  defp by_publish_state(query, @status_draft),
    do: where(query, [p], is_nil(p.active_version_uuid))

  defp by_publish_state(query, _status), do: query

  defp filter_by_status(query, @status_published),
    do: where(query, [p], is_nil(p.trashed_at) and not is_nil(p.active_version_uuid))

  defp filter_by_status(query, "draft"),
    do: where(query, [p], is_nil(p.trashed_at) and is_nil(p.active_version_uuid))

  defp filter_by_status(query, "trashed"),
    do: where(query, [p], not is_nil(p.trashed_at))

  defp filter_by_status(query, _), do: where(query, [p], is_nil(p.trashed_at))

  @doc """
  Post uuids in a group whose ACTIVE PUBLISHED version has content matching
  `query` — a case-insensitive substring over per-language title + body — in
  any of the candidate languages. ILIKE wildcards in the user's input are
  escaped, so a search for "50%" matches the literal text. Capped at `limit`.

  Returns bare uuids (not post maps) by design: the public search path
  filters the listing-cache's chronological maps by this set, reusing all the
  title/URL/language resolution the listing already does.
  """
  @spec search_published_post_uuids(String.t(), [String.t()], String.t(), pos_integer()) ::
          [String.t()]
  def search_published_post_uuids(group_slug, language_candidates, query, limit) do
    pattern = "%" <> escape_like(query) <> "%"

    from(p in PublishingPost,
      join: g in assoc(p, :group),
      join: v in PublishingVersion,
      on: v.uuid == p.active_version_uuid,
      join: c in PublishingContent,
      on: c.version_uuid == v.uuid,
      where: g.slug == ^group_slug and is_nil(p.trashed_at),
      where: v.status == @status_published,
      where: c.language in ^language_candidates,
      # HTML comments are matched out: the page strips them (an author's
      # `<!-- note -->` never reaches a reader), and a body search over the raw
      # markdown answered `?q=` probes for their text. An unclosed comment
      # runs to the end, as the sanitiser reads it.
      where:
        ilike(c.title, ^pattern) or
          fragment("regexp_replace(?, '<!--.*\\?(-->|$)', '', 'g') ILIKE ?", c.content, ^pattern),
      distinct: true,
      select: p.uuid,
      limit: ^limit
    )
    |> repo().all()
  end

  # Prefix every LIKE metacharacter (backslash first, then % and _) so user
  # input is always a literal substring match.
  defp escape_like(query) do
    String.replace(query, ~r/[\\%_]/, fn match -> "\\" <> match end)
  end

  @doc "Counts non-trashed posts in a group."
  @spec count_posts(String.t()) :: non_neg_integer()
  def count_posts(group_slug) do
    from(p in PublishingPost,
      join: g in assoc(p, :group),
      where: g.slug == ^group_slug and is_nil(p.trashed_at),
      select: count(p.uuid)
    )
    |> repo().one() || 0
  end

  @doc """
  The admin dashboard's figures for a group:

    * `:posts` — non-trashed posts;
    * `:published` — those whose active version is published;
    * `:last_published_at` — the latest `published_at` among those live versions;
    * `:languages` — the languages of each post's newest version, sorted.

  The same numbers `list_posts_with_metadata/1` gave the dashboard, which
  loaded every body of every group on each refresh only to count them.
  `groups_post_stats/1` answers several groups with the same two queries.
  """
  @spec group_post_stats(String.t()) :: group_post_stats()
  def group_post_stats(group_slug) do
    group_slug |> List.wrap() |> groups_post_stats() |> Map.fetch!(group_slug)
  end

  @typedoc "One group's dashboard figures (`group_post_stats/1`)."
  @type group_post_stats :: %{
          posts: non_neg_integer(),
          published: non_neg_integer(),
          last_published_at: DateTime.t() | nil,
          languages: [String.t()]
        }

  @doc """
  `group_post_stats/1` for every slug in `group_slugs`, keyed by slug, from
  two aggregate queries whatever the number of groups: the dashboard used to
  run three per group, on every mount and every refresh. A slug with no
  posts (or no group) answers zeros.
  """
  @spec groups_post_stats([String.t()]) :: %{String.t() => group_post_stats()}
  def groups_post_stats([]), do: %{}

  def groups_post_stats(group_slugs) when is_list(group_slugs) do
    published = Constants.status_published()
    now = DateTime.utc_now()

    counts =
      from(p in PublishingPost,
        join: g in assoc(p, :group),
        left_join: v in PublishingVersion,
        on: v.uuid == p.active_version_uuid,
        where: g.slug in ^group_slugs and is_nil(p.trashed_at),
        group_by: g.slug,
        select: {
          g.slug,
          count(p.uuid),
          filter(count(p.uuid), v.status == ^published),
          # A post dated ahead is not published yet: the card would say "0s ago".
          filter(max(v.published_at), v.status == ^published and v.published_at <= ^now)
        }
      )
      |> repo().all()
      |> Map.new(fn {slug, posts, live, last} -> {slug, {posts, live, last}} end)

    # Each post's newest version, among the posts of these groups only — the
    # subquery used to group every version of the whole table.
    newest =
      from(v in PublishingVersion,
        join: p in PublishingPost,
        on: p.uuid == v.post_uuid,
        join: g in assoc(p, :group),
        where: g.slug in ^group_slugs and is_nil(p.trashed_at),
        group_by: v.post_uuid,
        select: %{post_uuid: v.post_uuid, number: max(v.version_number), slug: max(g.slug)}
      )

    languages =
      from(c in PublishingContent,
        join: v in PublishingVersion,
        on: v.uuid == c.version_uuid,
        join: n in subquery(newest),
        on: n.post_uuid == v.post_uuid and n.number == v.version_number,
        distinct: true,
        order_by: [n.slug, c.language],
        select: {n.slug, c.language}
      )
      |> repo().all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Map.new(group_slugs, fn slug ->
      {posts, live, last} = Map.get(counts, slug, {0, 0, nil})

      {slug,
       %{
         posts: posts,
         published: live,
         last_published_at: last,
         languages: Map.get(languages, slug, [])
       }}
    end)
  end

  @doc """
  One page of every post in a group (including trashed), in uuid order, for
  batch operations that shouldn't materialise the whole listing in memory.

  Keyset-paginated: pass the uuid of the last post of the previous page as
  `after_uuid` (`nil` for the first page). Needs no checked-out connection or
  transaction, unlike a `Repo.stream/2`, so each post can be fixed in its own
  transaction. Yields raw `%PublishingPost{}` structs with `:group` preloaded;
  no version/content metadata (callers re-read what they need).
  """
  @spec list_posts_batch(String.t(), String.t() | nil, pos_integer()) :: [PublishingPost.t()]
  def list_posts_batch(group_slug, after_uuid, limit) when is_integer(limit) and limit > 0 do
    query =
      from(p in PublishingPost,
        join: g in assoc(p, :group),
        where: g.slug == ^group_slug,
        order_by: [asc: p.uuid],
        limit: ^limit,
        preload: [group: g]
      )

    query =
      if after_uuid, do: from(p in query, where: p.uuid > ^after_uuid), else: query

    repo().all(query)
  end

  @doc """
  Lists posts in timestamp mode (ordered by date/time desc).

  Options:
    * `:date` - Filter to a specific date (Date struct or ISO 8601 string)
  """
  @spec list_posts_timestamp_mode(String.t(), String.t() | nil, keyword()) :: [PublishingPost.t()]
  def list_posts_timestamp_mode(group_slug, status \\ nil, opts \\ []) do
    query =
      from(p in PublishingPost,
        join: g in assoc(p, :group),
        where: g.slug == ^group_slug and is_nil(p.trashed_at),
        order_by: [desc: p.post_date, desc: p.post_time],
        preload: [group: g]
      )

    query =
      by_publish_state(query, status)

    query =
      case Keyword.get(opts, :date) do
        nil ->
          query

        %Date{} = date ->
          where(query, [p], p.post_date == ^date)

        date_string when is_binary(date_string) ->
          where(query, [p], p.post_date == ^Date.from_iso8601!(date_string))
      end

    repo().all(query)
  end

  @doc "Finds a post by date and time (timestamp mode, matches hour:minute only)."
  @spec find_post_by_date_time(String.t(), Date.t(), Time.t() | nil) :: PublishingPost.t() | nil
  def find_post_by_date_time(group_slug, date, time) do
    get_post_by_datetime(group_slug, date, time)
  end

  @doc "Trashes a post and cancels pending releases in the same transaction."
  @spec trash_post(PublishingPost.t()) :: changeset_or_struct(PublishingPost.t())
  def trash_post(%PublishingPost{} = post) do
    repo = repo()

    repo.transaction(fn ->
      # The update takes the same row lock as schedule and publish. A
      # restore must never revive a job for a discarded draft.
      changeset =
        Ecto.Changeset.change(post, trashed_at: DateTime.truncate(DateTime.utc_now(), :second))

      case repo.update(changeset) do
        {:ok, trashed} ->
          clear_pending_releases!(repo, post.uuid)
          trashed

        {:error, reason} ->
          repo.rollback(reason)
      end
    end)
  end

  # A post taken down stays down: a version scheduled to replace the live one
  # (`ScheduledRelease`) would bring it back at its time. Runs under the post
  # lock, like every other write of the marker.
  @doc false
  @spec clear_pending_releases!(module(), String.t()) :: :ok
  def clear_pending_releases!(repo, post_uuid) do
    for %{data: %{"scheduled_at" => _} = data} = version <- list_versions(post_uuid) do
      case update_version(version, %{
             data: Map.drop(data, ["scheduled_at", "scheduled_by"])
           }) do
        {:ok, _} -> :ok
        {:error, reason} -> repo.rollback(reason)
      end
    end

    :ok
  end

  @doc "Restores a trashed post by clearing trashed_at."
  @spec restore_post(PublishingPost.t()) :: changeset_or_struct(PublishingPost.t())
  def restore_post(%PublishingPost{} = post) do
    post
    |> Ecto.Changeset.change(trashed_at: nil)
    |> repo().update()
  end

  # ===========================================================================
  # Versions
  # ===========================================================================

  @doc "Creates a new version for a post."
  @spec create_version(map()) :: changeset_or_struct(PublishingVersion.t())
  def create_version(attrs) do
    %PublishingVersion{}
    |> PublishingVersion.changeset(attrs)
    |> repo().insert()
  end

  @doc "Updates a version."
  @spec update_version(PublishingVersion.t(), map()) :: changeset_or_struct(PublishingVersion.t())
  def update_version(%PublishingVersion{} = version, attrs) do
    version
    |> PublishingVersion.changeset(attrs)
    |> repo().update()
  end

  @doc "Gets the latest version for a post."
  @spec get_latest_version(String.t()) :: PublishingVersion.t() | nil
  def get_latest_version(post_uuid) do
    from(v in PublishingVersion,
      where: v.post_uuid == ^post_uuid,
      order_by: [desc: v.version_number],
      limit: 1
    )
    |> repo().one()
  end

  @doc """
  Gets the active (published) version for a post via active_version_uuid.

  Reads from the preloaded `:active_version` association if present (see
  `get_post/2`), otherwise falls back to a direct lookup. This keeps callers
  that received a hand-built struct working while letting the read paths
  short-circuit the second round trip.
  """
  @spec get_active_version(PublishingPost.t()) :: PublishingVersion.t() | nil
  def get_active_version(%PublishingPost{} = post) do
    case post do
      %PublishingPost{active_version_uuid: nil} ->
        nil

      %PublishingPost{active_version: %PublishingVersion{} = version} ->
        version

      %PublishingPost{active_version_uuid: uuid} when is_binary(uuid) ->
        repo().get(PublishingVersion, uuid)
    end
  end

  @doc "Gets a specific version by post and version number."
  @spec get_version(String.t(), pos_integer()) :: PublishingVersion.t() | nil
  def get_version(post_uuid, version_number) do
    repo().get_by(PublishingVersion,
      post_uuid: post_uuid,
      version_number: version_number
    )
  end

  @doc "Lists all versions for a post, ordered by version number."
  @spec list_versions(String.t()) :: [PublishingVersion.t()]
  def list_versions(post_uuid) do
    from(v in PublishingVersion,
      where: v.post_uuid == ^post_uuid,
      order_by: [asc: v.version_number]
    )
    |> repo().all()
  end

  @doc """
  Gets the next version number for a post.

  Uses SELECT ... FOR UPDATE to lock the row and prevent concurrent reads
  from getting the same number.
  """
  @spec next_version_number(String.t()) :: pos_integer()
  def next_version_number(post_uuid) do
    versions =
      from(v in PublishingVersion,
        where: v.post_uuid == ^post_uuid,
        select: v.version_number,
        lock: "FOR UPDATE"
      )
      |> repo().all()

    Enum.max(versions, fn -> 0 end) + 1
  end

  @doc """
  Creates a new version by cloning content from a source version.

  Creates a new version row and copies all content rows from the source.
  Also copies version-level data (featured_image, tags, seo, etc.).
  Wrapped in a transaction for atomicity.

  Returns `{:ok, %PublishingVersion{}}` or `{:error, reason}`.
  """
  @spec create_version_from(String.t(), pos_integer(), map() | keyword()) ::
          {:ok, PublishingVersion.t()} | {:error, term()}
  def create_version_from(post_uuid, source_version_number, opts \\ %{}) do
    repo().transaction(fn ->
      # Folder filing and saves also take this lock before changing version data.
      lock_post_row!(repo(), post_uuid)
      source_version = get_version(post_uuid, source_version_number)
      unless source_version, do: repo().rollback(:source_not_found)

      new_version = do_create_cloned_version(post_uuid, source_version, opts)
      copy_contents_to_version(source_version.uuid, new_version.uuid)
      new_version
    end)
  end

  defp do_create_cloned_version(post_uuid, source_version, opts) do
    new_number = next_version_number(post_uuid)

    # Carry forward version-level data (featured_image, tags, seo, etc.), but
    # not the label: it names the version it was given to ("Billing 0.27"),
    # and a copy is the next one.
    # Nor a pending release time (`ScheduledRelease`): it schedules the
    # version it was set on, never its copy.
    source_data = Map.drop(source_version.data || %{}, ["label", "scheduled_at", "scheduled_by"])

    version_data =
      Map.merge(source_data, %{"created_from" => source_version.version_number})

    case create_version(%{
           post_uuid: post_uuid,
           version_number: new_number,
           status: "draft",
           created_by_uuid: opts[:created_by_uuid],
           data: version_data
         }) do
      {:ok, new_version} -> new_version
      {:error, reason} -> repo().rollback(reason)
    end
  end

  defp copy_contents_to_version(source_version_uuid, target_version_uuid) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    rows =
      list_contents(source_version_uuid)
      |> Enum.map(fn content ->
        %{
          uuid: UUIDv7.generate(),
          version_uuid: target_version_uuid,
          language: content.language,
          title: content.title || "",
          content: content.content || "",
          status: "draft",
          url_slug: content.url_slug,
          # Not the kept copies of refused live text (`Posts.live_stash/3`):
          # they belong to the version they were typed in.
          data: Map.delete(content.data || %{}, "_live_stash"),
          inserted_at: now,
          updated_at: now
        }
      end)

    if rows != [] do
      case repo().insert_all(PublishingContent, rows, on_conflict: :nothing) do
        {count, _} when count >= 0 -> :ok
        _ -> repo().rollback(:content_copy_failed)
      end
    end
  end

  # ===========================================================================
  # Contents
  # ===========================================================================

  @doc "Creates content for a version/language."
  @spec create_content(map()) :: changeset_or_struct(PublishingContent.t())
  def create_content(attrs) do
    %PublishingContent{}
    |> PublishingContent.changeset(attrs)
    |> repo().insert()
  end

  @doc "Updates content."
  @spec update_content(PublishingContent.t(), map()) :: changeset_or_struct(PublishingContent.t())
  def update_content(%PublishingContent{} = content, attrs) do
    content
    |> PublishingContent.changeset(attrs)
    |> repo().update()
  end

  @doc "Deletes content."
  @spec delete_content(PublishingContent.t()) :: changeset_or_struct(PublishingContent.t())
  def delete_content(%PublishingContent{} = content) do
    repo().delete(content)
  end

  @doc "Bulk-updates the status of all content rows for a version."
  @spec update_content_status(String.t(), String.t()) :: {non_neg_integer(), nil}
  def update_content_status(version_uuid, new_status) do
    from(c in PublishingContent, where: c.version_uuid == ^version_uuid)
    |> repo().update_all(set: [status: new_status, updated_at: DateTime.utc_now()])
  end

  @doc "Gets content for a specific version and language."
  @spec get_content(String.t(), String.t()) :: PublishingContent.t() | nil
  def get_content(version_uuid, language) do
    repo().get_by(PublishingContent,
      version_uuid: version_uuid,
      language: language
    )
  end

  @doc """
  The content row of `language` in version `version_number` of a post, in one
  query — `get_version/2` then `get_content/2` without the second round trip.
  """
  @spec get_content_by_version_number(String.t(), pos_integer(), String.t()) ::
          PublishingContent.t() | nil
  def get_content_by_version_number(post_uuid, version_number, language) do
    from(c in PublishingContent,
      join: v in PublishingVersion,
      on: v.uuid == c.version_uuid,
      where:
        v.post_uuid == ^post_uuid and v.version_number == ^version_number and
          c.language == ^language
    )
    |> repo().one()
  end

  @doc "Lists all content rows for a version."
  @spec list_contents(String.t()) :: [PublishingContent.t()]
  def list_contents(version_uuid) do
    from(c in PublishingContent,
      where: c.version_uuid == ^version_uuid,
      order_by: [asc: c.language]
    )
    |> repo().all()
  end

  @doc """
  Public URL-slug lookup. Returns at most one published content row for the
  given group + language + slug, or `nil`. Excludes trashed posts and
  unpublished drafts (drafts are never reachable from a public URL — use
  `find_by_url_slug_any_version/3` for the admin/self-healing path).

  Tie-break: when two DIFFERENT published posts in the same group happen to
  share the same custom `url_slug` (the DB has no unique index on content
  url_slug across posts; the per-post `(group_uuid, slug)` index only
  prevents post-slug collisions), the query is allowed to return multiple
  rows. The OLDEST (incumbent) post wins (`order_by [asc: p.uuid]`, exploiting
  UUIDv7's monotonic timestamp encoding — see schema docs for
  `PublishingPost`) so the post that owned the slug first keeps its URL; every
  newer loser's `url_slug` is auto-renamed with a `-2`, `-3`, … suffix so the
  next request resolves cleanly without crashing on
  `Ecto.MultipleResultsError`. This is a **best-effort**
  self-healing safety net for collisions that get past the
  application-level uniqueness check in
  `PhoenixKit.Modules.Publishing.SlugHelpers`, not a transactional
  correctness mechanism — concurrent requests racing on the same
  collision could each see the un-renamed state; one will eventually
  win the rename, the rest log warnings. If you see this fire in
  production it's a signal the upstream uniqueness check was
  skipped or raced; investigate the create-time path.
  """
  @spec find_by_url_slug(String.t(), String.t(), String.t()) :: PublishingContent.t() | nil
  def find_by_url_slug(group_slug, language, url_slug) do
    case all_published_by_custom_url_slug(group_slug, language, url_slug) do
      [] ->
        # Post-slug fallback is collision-free via `(group_uuid, slug)`
        # UNIQUE index on posts → at most one row, no tie-break needed.
        published_by_post_slug_fallback(group_slug, language, url_slug)

      [single] ->
        single

      [winner | losers] ->
        Enum.each(Enum.with_index(losers, 2), fn {loser, n} ->
          auto_resolve_url_slug_collision(loser, n)
        end)

        winner
    end
  end

  @doc """
  Internal URL-slug lookup that DOES surface unpublished drafts. Used by
  the stale-language self-healing flow (`StaleFixer`) and slug-uniqueness
  checks (`SlugHelpers.url_slug_exists?`) that need to see every existing
  slug, including those on posts that haven't been published yet.

  Returns at most one content row. When the slug matches multiple
  versions of the SAME post (the common case for posts that accumulated
  drafts), picks the active version when one exists, otherwise the
  latest draft by `version_number`. Does NOT auto-rename collisions —
  drafts may legitimately share slugs while still being authored.
  """
  @spec find_by_url_slug_any_version(String.t(), String.t(), String.t()) ::
          PublishingContent.t() | nil
  def find_by_url_slug_any_version(group_slug, language, url_slug) do
    any_version_by_custom_url_slug(group_slug, language, url_slug) ||
      any_version_by_post_slug_fallback(group_slug, language, url_slug)
  end

  @doc """
  Returns true when a custom `url_slug` is already taken in this group+language
  by a post OTHER than `exclude_post_slug` (any version, incl. drafts).

  Used by uniqueness checks: unlike fetching a single row and inspecting it,
  the exclusion happens in SQL, so a collision can't be masked when the
  arbitrarily-ordered match happens to be the post being edited.
  """
  @spec url_slug_taken_by_other_post?(String.t(), String.t(), String.t(), String.t() | nil) ::
          boolean()
  def url_slug_taken_by_other_post?(group_slug, language, url_slug, exclude_post_slug) do
    base =
      from(c in PublishingContent,
        join: v in assoc(c, :version),
        join: p in assoc(v, :post),
        join: g in assoc(p, :group),
        where:
          g.slug == ^group_slug and c.language == ^language and c.url_slug == ^url_slug and
            is_nil(p.trashed_at)
      )

    query =
      if is_binary(exclude_post_slug) and exclude_post_slug != "" do
        from([c, v, p, g] in base, where: p.slug != ^exclude_post_slug)
      else
        base
      end

    repo().exists?(query)
  end

  @doc """
  Returns true if `url_slug` is a PREVIOUS slug of another published post in the
  group+language (i.e. a slug that post's 301 redirect still owns). A new post
  claiming it would shadow that redirect — current-slug lookup wins over
  previous-slug lookup — so old URLs would land on the new post instead. M13.
  """
  @spec previous_url_slug_taken_by_other_post?(
          String.t(),
          String.t(),
          String.t(),
          String.t() | nil
        ) ::
          boolean()
  def previous_url_slug_taken_by_other_post?(group_slug, language, url_slug, exclude_post_slug) do
    base =
      from(c in PublishingContent,
        join: v in assoc(c, :version),
        join: p in assoc(v, :post),
        join: g in assoc(p, :group),
        where:
          g.slug == ^group_slug and c.language == ^language and
            is_nil(p.trashed_at) and v.uuid == p.active_version_uuid and
            fragment("? @> ?", c.data, ^%{"previous_url_slugs" => [url_slug]})
      )

    query =
      if is_binary(exclude_post_slug) and exclude_post_slug != "" do
        from([c, v, p, g] in base, where: p.slug != ^exclude_post_slug)
      else
        base
      end

    repo().exists?(query)
  end

  # Published-only custom-slug match — returns ALL matches so the caller
  # can apply the tie-breaker. Ordering by `p.uuid DESC` exploits UUIDv7's
  # monotonic timestamp encoding: the newest post sorts first without
  # depending on `inserted_at` precision (clock-clustered creates within
  # the same microsecond would otherwise have undefined order).
  defp all_published_by_custom_url_slug(group_slug, language, url_slug) do
    from(c in PublishingContent,
      join: v in assoc(c, :version),
      join: p in assoc(v, :post),
      join: g in assoc(p, :group),
      where:
        g.slug == ^group_slug and c.language == ^language and c.url_slug == ^url_slug and
          is_nil(p.trashed_at) and v.uuid == p.active_version_uuid,
      # asc: the OLDEST (incumbent) post wins and keeps its established URL; any
      # newer post that collided is the loser and gets auto-renamed. Never silently
      # change the URL of the post that owned the slug first.
      order_by: [asc: p.uuid],
      preload: [version: {v, post: {p, group: g}}]
    )
    |> repo().all()
  end

  # Published-only post-slug fallback (content has no url_slug, lookup
  # falls back to the post's own slug). Posts have a `(group_uuid, slug)`
  # UNIQUE index → at most one row.
  defp published_by_post_slug_fallback(group_slug, language, url_slug) do
    from(c in PublishingContent,
      join: v in assoc(c, :version),
      join: p in assoc(v, :post),
      join: g in assoc(p, :group),
      where:
        g.slug == ^group_slug and c.language == ^language and p.slug == ^url_slug and
          is_nil(p.trashed_at) and v.uuid == p.active_version_uuid and
          (is_nil(c.url_slug) or c.url_slug == ""),
      preload: [version: {v, post: {p, group: g}}]
    )
    |> repo().one()
  end

  # Any-version custom-slug match. Truly any version — includes draft
  # versions on published posts too (e.g. v2 being authored while v1 is
  # live). Without this, `SlugHelpers.url_slug_exists?/4` would miss
  # in-progress drafts on published posts, letting two authors take the
  # same `url_slug` simultaneously.
  #
  # `order_by` chain: version DESC picks the most-recent version within
  # one post; `p.uuid DESC` (UUIDv7 monotonic) is the secondary key for
  # when two DIFFERENT posts share the same slug + language +
  # version_number — without it, Postgres' chosen post is undefined.
  defp any_version_by_custom_url_slug(group_slug, language, url_slug) do
    from(c in PublishingContent,
      join: v in assoc(c, :version),
      join: p in assoc(v, :post),
      join: g in assoc(p, :group),
      where:
        g.slug == ^group_slug and c.language == ^language and c.url_slug == ^url_slug and
          is_nil(p.trashed_at),
      order_by: [desc: v.version_number, desc: p.uuid],
      limit: 1,
      preload: [version: {v, post: {p, group: g}}]
    )
    |> repo().one()
  end

  defp any_version_by_post_slug_fallback(group_slug, language, url_slug) do
    from(c in PublishingContent,
      join: v in assoc(c, :version),
      join: p in assoc(v, :post),
      join: g in assoc(p, :group),
      where:
        g.slug == ^group_slug and c.language == ^language and p.slug == ^url_slug and
          is_nil(p.trashed_at) and (is_nil(c.url_slug) or c.url_slug == ""),
      order_by: [desc: v.version_number, desc: p.uuid],
      limit: 1,
      preload: [version: {v, post: {p, group: g}}]
    )
    |> repo().one()
  end

  # Tie-break: when public lookup hits multiple posts with the same custom
  # url_slug, rename the loser's content `url_slug` to add a `-N` suffix.
  # Probes upward (`-2`, `-3`, …) until a slug is found that isn't already
  # taken by another post's content in the same group + language — without
  # the probe, blindly writing `<slug>-2` could collide AGAIN with an
  # existing post that happens to own `<slug>-2`, just moving the problem.
  #
  # This is BEST-EFFORT self-healing, not a transactional correctness
  # mechanism: two concurrent public requests racing on the same colliding
  # slug could both attempt the rename and one will fail to find a free
  # suffix in time. The collision is a data anomaly (the application-level
  # uniqueness check in `SlugHelpers.url_slug_exists?` should normally
  # prevent it); if seen in practice it's a signal something upstream let
  # a duplicate through, not a workflow to design around. Failures are
  # logged so they show up in production telemetry and can be repaired
  # manually if the auto-rename never wins the race.
  defp auto_resolve_url_slug_collision(content, start_n) do
    base_slug = content.url_slug
    group_slug = content.version.post.group.slug

    case find_free_suffix(base_slug, group_slug, content.language, content.uuid, start_n) do
      {:ok, new_slug} ->
        # The displaced slug joins previous_url_slugs so the established
        # public URL 301s to the renamed one instead of dying — the editor's
        # normal slug-change flow records history; this self-heal must too.
        data = record_displaced_slug(content.data || %{}, base_slug, new_slug)

        case update_content(content, %{url_slug: new_slug, data: data}) do
          {:ok, _updated} ->
            Logger.warning(
              "[Publishing] Auto-resolved url_slug collision: content #{content.uuid} renamed " <>
                "from #{inspect(base_slug)} to #{inspect(new_slug)} (language=#{content.language})"
            )

            # The row is renamed, but the listing cache still carries the
            # displaced slug in the loser's `language_slugs`, and warm reads
            # never regenerate — the URL builders kept emitting the old slug
            # until the next mutation.
            ListingCache.invalidate(group_slug)

            # A GET just moved a public URL: the audit trail has to say so.
            ActivityLog.log(%{
              action: "publishing.content.url_slug_resolved",
              mode: "auto",
              resource_type: "publishing_content",
              resource_uuid: content.uuid,
              metadata: %{
                "group_slug" => group_slug,
                "language" => content.language,
                "from_url_slug" => base_slug,
                "to_url_slug" => new_slug
              }
            })

            :ok

          {:error, changeset} ->
            Logger.warning(
              "[Publishing] Auto-resolved url_slug collision FAILED for content #{content.uuid}: " <>
                "#{inspect(changeset.errors)} (target=#{inspect(new_slug)})"
            )

            :error
        end

      :error ->
        Logger.warning(
          "[Publishing] Auto-resolved url_slug collision FAILED for content #{content.uuid}: " <>
            "exhausted suffix probe (base=#{inspect(base_slug)}, language=#{content.language})"
        )

        :error
    end
  end

  # Cap the probe so a runaway lookup doesn't iterate forever on a
  # pathological dataset; in practice the first or second suffix wins.
  @suffix_probe_limit 50

  defp find_free_suffix(_base, _group, _lang, _exclude_uuid, n) when n > @suffix_probe_limit,
    do: :error

  defp find_free_suffix(base, group, lang, exclude_uuid, n) do
    candidate = "#{base}-#{n}"

    if slug_taken_by_other_content?(group, lang, candidate, exclude_uuid) do
      find_free_suffix(base, group, lang, exclude_uuid, n + 1)
    else
      {:ok, candidate}
    end
  end

  defp slug_taken_by_other_content?(group_slug, language, url_slug, exclude_uuid) do
    from(c in PublishingContent,
      join: v in assoc(c, :version),
      join: p in assoc(v, :post),
      join: g in assoc(p, :group),
      where:
        g.slug == ^group_slug and c.language == ^language and c.url_slug == ^url_slug and
          is_nil(p.trashed_at) and c.uuid != ^exclude_uuid,
      select: 1,
      limit: 1
    )
    |> repo().one()
    |> case do
      nil -> false
      _ -> true
    end
  end

  @doc """
  Finds content by a previous URL slug (stored in the
  `data.previous_url_slugs` JSONB array). Used to issue public 301
  redirects from a post's old URL to its current one.

  Published-only: matches the post's ACTIVE version exclusively. An
  unpublished post (no `active_version_uuid`, or a draft version) is not
  reachable from a public URL, so redirecting to it would just land the
  visitor on a 404 — the lookup must not surface those rows. Excludes
  trashed posts.
  """
  @spec find_by_previous_url_slug(String.t(), String.t(), String.t()) ::
          PublishingContent.t() | nil
  def find_by_previous_url_slug(group_slug, language, url_slug) do
    from(c in PublishingContent,
      join: v in assoc(c, :version),
      join: p in assoc(v, :post),
      join: g in assoc(p, :group),
      where:
        g.slug == ^group_slug and
          c.language == ^language and
          is_nil(p.trashed_at) and
          v.uuid == p.active_version_uuid and
          fragment("? @> ?", c.data, ^%{"previous_url_slugs" => [url_slug]}),
      order_by: [desc: v.version_number],
      limit: 1,
      preload: [version: {v, post: {p, group: g}}]
    )
    |> repo().one()
  end

  @doc "Clears a specific url_slug from all content rows of a post. Returns cleared language codes."
  @spec clear_url_slug_from_post(String.t(), String.t(), String.t()) :: [String.t()]
  def clear_url_slug_from_post(group_slug, post_slug, url_slug_to_clear) do
    case get_post(group_slug, post_slug) do
      nil ->
        []

      db_post ->
        contents =
          from(c in PublishingContent,
            join: v in assoc(c, :version),
            where: v.post_uuid == ^db_post.uuid and c.url_slug == ^url_slug_to_clear
          )
          |> repo().all()

        # Per-row (not update_all): the cleared slug must join each row's
        # previous_url_slugs so the established public URL keeps 301ing to
        # this post — clearing without history silently handed the URL to
        # whichever post triggered the collision.
        Enum.each(contents, fn content ->
          data = record_displaced_slug(content.data || %{}, url_slug_to_clear, nil)
          update_content(content, %{url_slug: nil, data: data})
        end)

        Enum.map(contents, & &1.language) |> Enum.uniq()
    end
  end

  @doc """
  Who touched each post last and when, for the admin post list: one query
  over the posts and one over their language rows, whatever the count.

  `:updated_at` is the latest of the post row's and its language rows'
  (a text save touches only its language row); `:editor_uuid` is the post's
  last editor, else its creator, else nil. Posts not found are absent.
  """
  @spec post_activity([String.t()]) :: %{
          String.t() => %{updated_at: DateTime.t() | nil, editor_uuid: String.t() | nil}
        }
  def post_activity([]), do: %{}

  def post_activity(post_uuids) when is_list(post_uuids) do
    content_times =
      from(c in PublishingContent,
        join: v in assoc(c, :version),
        where: v.post_uuid in ^post_uuids,
        group_by: v.post_uuid,
        select: {v.post_uuid, max(c.updated_at)}
      )
      |> repo().all()
      |> Map.new()

    from(p in PublishingPost,
      where: p.uuid in ^post_uuids,
      select: {p.uuid, p.updated_at, p.updated_by_uuid, p.created_by_uuid}
    )
    |> repo().all()
    |> Map.new(fn {uuid, post_updated_at, updated_by, created_by} ->
      {uuid,
       %{
         updated_at: latest_time(post_updated_at, Map.get(content_times, uuid)),
         editor_uuid: updated_by || created_by
       }}
    end)
  end

  defp latest_time(nil, other), do: other
  defp latest_time(one, nil), do: one

  defp latest_time(one, other),
    do: if(DateTime.compare(other, one) == :gt, do: other, else: one)

  @doc """
  Searches posts across all active groups for the editor's `[[` mention
  popup. Matches content titles case-insensitively in ANY language (a writer
  linking a post remembers its title, not which language row carries it),
  skipping trashed posts and trashed groups. An empty query returns the most
  recently updated posts, so the bare trigger browses instead of showing
  nothing. One row per post — the highest version's matching title wins.

  Returns maps with `:uuid`, `:title`, `:group_slug`, `:group_name`.
  """
  @spec search_posts_for_mention(String.t(), pos_integer()) :: [map()]
  def search_posts_for_mention(query, limit \\ 10) do
    base =
      from(c in PublishingContent,
        join: v in assoc(c, :version),
        join: p in assoc(v, :post),
        join: g in assoc(p, :group),
        where: is_nil(p.trashed_at) and g.status == "active",
        where: not is_nil(c.title) and c.title != "",
        distinct: p.uuid,
        order_by: [asc: p.uuid, desc: v.version_number],
        select: %{
          uuid: p.uuid,
          title: c.title,
          group_slug: g.slug,
          group_name: g.name,
          updated_at: p.updated_at
        }
      )

    base =
      case String.trim(query || "") do
        "" -> base
        q -> from([c, v, p, g] in base, where: ilike(c.title, ^"%#{escape_like(q)}%"))
      end

    # distinct + order_by can't also sort globally by recency in one query;
    # rank the deduped rows in memory (the row count is tiny).
    from(sub in subquery(base), order_by: [desc: sub.updated_at], limit: ^limit)
    |> repo().all()
  end

  @doc """
  Carries the primary language's url_slug along with a post-slug rename.

  The primary content row is stamped with the post slug at creation, so a
  `language` row whose `url_slug` still equals the OLD post slug is tracking
  it — repoint it at the new slug, filing the old one as a previous slug so
  established URLs keep 301ing. A customized `url_slug` is left alone, and so
  is every other language: a translation's URL is its own and does not move
  with the post slug (issue #54). Returns the languages updated.
  """
  @spec rename_default_url_slugs(String.t(), String.t(), String.t(), String.t()) :: [String.t()]
  def rename_default_url_slugs(post_uuid, old_slug, new_slug, language) do
    contents =
      from(c in PublishingContent,
        join: v in assoc(c, :version),
        where:
          v.post_uuid == ^post_uuid and c.url_slug == ^old_slug and
            c.language == ^language
      )
      |> repo().all()

    # Per-row (not update_all): the old slug must join each row's
    # previous_url_slugs — see clear_url_slug_from_post/3.
    Enum.each(contents, fn content ->
      data = record_displaced_slug(content.data || %{}, old_slug, new_slug)
      update_content(content, %{url_slug: new_slug, data: data})
    end)

    Enum.map(contents, & &1.language) |> Enum.uniq()
  end

  @doc """
  Loads the PUBLIC-facing state of the posts a page mentions, in two
  queries for the whole page instead of ~six per mention.

  Only targets a public reader could actually open come back: the post is
  not trashed, its group is active, and it has an ACTIVE version with status
  `"published"`. Everything else is absent from the result, which the
  renderer reads as "degrade to plain text" — the same outcome
  `read_post_by_uuid/2` gave, minus the per-target repair pass a link
  resolution has no business running.

  Each entry is `{post, active_version, contents}` with the group preloaded,
  the shape `Mapper.to_post_map/6` takes. Malformed UUIDs are dropped before
  the query so a hand-typed token can't raise `Ecto.Query.CastError`.
  """
  @spec list_published_link_targets([String.t()]) ::
          [{PublishingPost.t(), PublishingVersion.t(), [PublishingContent.t()]}]
  def list_published_link_targets(uuids) do
    uuids = Enum.filter(uuids, &match?({:ok, _}, Ecto.UUID.cast(&1)))

    rows =
      if uuids == [] do
        []
      else
        from(p in PublishingPost,
          join: g in assoc(p, :group),
          join: v in PublishingVersion,
          on: v.uuid == p.active_version_uuid,
          where: p.uuid in ^uuids and is_nil(p.trashed_at) and g.status == "active",
          where: v.status == ^Constants.status_published(),
          preload: [group: g],
          select: {p, v}
        )
        # A link from one post to a protected one must not print the
        # protected post's title (or reveal its URL) to every reader of the
        # linking post: it renders as an unresolved link instead.
        |> PostAccess.visible_query()
        |> repo().all()
      end

    contents_by_version =
      case Enum.map(rows, fn {_post, version} -> version.uuid end) do
        [] ->
          %{}

        version_uuids ->
          from(c in PublishingContent,
            where: c.version_uuid in ^version_uuids,
            order_by: [asc: c.language]
          )
          |> repo().all()
          |> Enum.group_by(& &1.version_uuid)
      end

    Enum.map(rows, fn {post, version} ->
      {post, version, Map.get(contents_by_version, version.uuid, [])}
    end)
  end

  @doc """
  Row-locks a post (`FOR UPDATE`) inside the caller's transaction — the
  same lock `Versions.publish_version/unpublish/delete` take, so any writer
  that acquires it serializes with the publish machinery. Returns the fresh
  post row (or nil).
  """
  @spec lock_post_row!(module(), String.t()) :: PublishingPost.t() | nil
  def lock_post_row!(repo, post_uuid) do
    from(p in PublishingPost, where: p.uuid == ^post_uuid, lock: "FOR UPDATE")
    |> repo.one()
  end

  @doc """
  Row-locks one language row of a version (`FOR UPDATE`) inside the caller's
  transaction and returns it fresh (or nil). The live-editing store takes it
  so its optimistic check and its write see the same row.
  """
  @spec lock_content_row!(module(), String.t(), String.t()) :: PublishingContent.t() | nil
  def lock_content_row!(repo, version_uuid, language) do
    from(c in PublishingContent,
      where: c.version_uuid == ^version_uuid and c.language == ^language,
      lock: "FOR UPDATE"
    )
    |> repo.one()
  end

  @doc "Gets a version by its uuid."
  @spec get_version_by_uuid(String.t()) :: PublishingVersion.t() | nil
  def get_version_by_uuid(version_uuid) do
    repo().get(PublishingVersion, version_uuid)
  end

  @doc """
  Row-locks a group (`FOR UPDATE`) inside the caller's transaction and
  returns the fresh row — the group-save equivalent of `lock_post_row!/2`.
  """
  @spec lock_group_row!(module(), String.t()) :: PublishingGroup.t() | nil
  def lock_group_row!(repo, group_uuid) do
    from(g in PublishingGroup, where: g.uuid == ^group_uuid, lock: "FOR UPDATE")
    |> repo.one()
  end

  @doc """
  Clears a post's `active_version_uuid` ONLY when it still equals
  `expected_uuid` — the compare-and-swap StaleFixer's pointer heal needs.
  A plain write raced concurrent publishes: the fixer judged the pointer
  stale from an earlier read, a publish moved it to a fresh version in
  between, and the unconditional clear reverted the publish. Returns the
  number of rows updated (0 = the pointer moved; do nothing).
  """
  @spec clear_active_version_if(String.t(), String.t()) :: non_neg_integer()
  def clear_active_version_if(post_uuid, expected_uuid) do
    {count, _} =
      from(p in PublishingPost,
        where: p.uuid == ^post_uuid and p.active_version_uuid == ^expected_uuid
      )
      |> repo().update_all(set: [active_version_uuid: nil, updated_at: DateTime.utc_now()])

    count
  end

  @doc """
  Demotes a published version to draft ONLY while its post's
  `active_version_uuid` is still NULL — the orphan-demotion StaleFixer runs
  from a possibly-stale snapshot, and an unconditional demote could draft a
  version a concurrent publish just made live. One atomic statement; returns
  the number of rows updated.
  """
  @spec demote_version_if_orphaned(String.t(), String.t()) :: non_neg_integer()
  def demote_version_if_orphaned(version_uuid, post_uuid) do
    orphaned_post =
      from(p in PublishingPost, where: p.uuid == ^post_uuid and is_nil(p.active_version_uuid))

    {count, _} =
      from(v in PublishingVersion,
        where:
          v.uuid == ^version_uuid and v.status == ^Constants.status_published() and
            exists(orphaned_post)
      )
      |> repo().update_all(set: [status: "draft", updated_at: DateTime.utc_now()])

    count
  end

  # Mirrors the editor flow's Posts.record_previous_url_slug/3: displaced
  # slug prepended to data["previous_url_slugs"], deduped, never containing
  # the row's own new slug (a history entry equal to the current slug would
  # 301-loop).
  defp record_displaced_slug(data, old_slug, new_slug) do
    previous = data["previous_url_slugs"] || []

    updated =
      [old_slug | previous]
      |> Enum.reject(&(&1 in [nil, "", new_slug]))
      |> Enum.uniq()

    Map.put(data, "previous_url_slugs", updated)
  end

  @doc "Upserts content by version_id + language using ON CONFLICT."
  @spec upsert_content(map()) :: changeset_or_struct(PublishingContent.t())
  def upsert_content(attrs) do
    changeset = PublishingContent.changeset(%PublishingContent{}, attrs)

    repo().insert(changeset,
      on_conflict: {:replace, [:title, :content, :url_slug, :data, :updated_at]},
      conflict_target: [:version_uuid, :language],
      returning: true
    )
  end

  # ===========================================================================
  # Compound Operations
  # ===========================================================================

  @doc """
  Reads a full post with its latest version and content for a specific language.

  Returns a post map or nil if not found.
  """
  @spec read_post(String.t(), String.t(), String.t() | nil, pos_integer() | nil) ::
          {:ok, map()} | {:error, :not_found}
  def read_post(group_slug, post_slug, language \\ nil, version_number \\ nil) do
    with post when not is_nil(post) <- get_post(group_slug, post_slug),
         version when not is_nil(version) <- resolve_version(post, version_number),
         contents <- list_contents(version.uuid),
         content when not is_nil(content) <- resolve_content(contents, language) do
      all_versions = list_versions(post.uuid)

      {:ok, Mapper.to_post_map(post, version, content, contents, all_versions)}
    else
      nil -> {:error, :not_found}
    end
  end

  @doc """
  `read_post/4` for a post already in hand — the record `get_post_by_uuid/2`
  answered (group preloaded), after the stale fixer. Looking it up again by
  slug, or by date and time, found the same row with three more queries; the
  versions are read once and the version picked from them. A trashed post
  is `:not_found`, as for the slug and date lookups.
  """
  @spec read_loaded_post(PublishingPost.t(), String.t() | nil, pos_integer() | nil) ::
          {:ok, map()} | {:error, :not_found}
  def read_loaded_post(%PublishingPost{trashed_at: nil} = post, language, version_number) do
    all_versions = list_versions(post.uuid)

    with version when not is_nil(version) <- pick_version(post, all_versions, version_number),
         contents <- list_contents(version.uuid),
         content when not is_nil(content) <- resolve_content(contents, language) do
      {:ok, Mapper.to_post_map(post, version, content, contents, all_versions)}
    else
      nil -> {:error, :not_found}
    end
  end

  def read_loaded_post(%PublishingPost{}, _language, _version_number), do: {:error, :not_found}

  # `resolve_version/2` over versions already read (ascending by number): the
  # active version, else the newest; or exactly the version asked for.
  defp pick_version(post, versions, nil) do
    Enum.find(versions, &(&1.uuid == post.active_version_uuid)) || List.last(versions)
  end

  defp pick_version(_post, versions, version_number),
    do: Enum.find(versions, &(&1.version_number == version_number))

  @doc """
  Reads a timestamp-mode post by date and time instead of slug.
  """
  @spec read_post_by_datetime(
          String.t(),
          Date.t(),
          Time.t() | nil,
          String.t() | nil,
          pos_integer() | nil
        ) :: {:ok, map()} | {:error, :not_found}
  def read_post_by_datetime(group_slug, date, time, language \\ nil, version_number \\ nil) do
    with post when not is_nil(post) <- get_post_by_datetime(group_slug, date, time),
         version when not is_nil(version) <- resolve_version(post, version_number),
         contents <- list_contents(version.uuid),
         content when not is_nil(content) <- resolve_content(contents, language) do
      all_versions = list_versions(post.uuid)

      {:ok, Mapper.to_post_map(post, version, content, contents, all_versions)}
    else
      nil -> {:error, :not_found}
    end
  end

  @doc """
  Lists all posts in a group with their latest version metadata.

  Returns a list of post maps suitable for listing pages.

  Options:

    * `:public_urls` — a live post's URL fields (`available_languages`,
      `language_slugs`, `language_previous_slugs`, `url_slug`) come from its
      LIVE version instead of the newest revision, so a public consumer (core's
      Sitemap) advertises the addresses readers can open, not a draft's.
  """
  @spec list_posts_with_metadata(String.t(), String.t() | nil, keyword()) :: [map()]
  def list_posts_with_metadata(group_slug, status \\ nil, opts \\ []) do
    public_urls? = Keyword.get(opts, :public_urls, false)
    posts = if status, do: list_posts(group_slug, status), else: list_posts(group_slug)
    post_uuids = Enum.map(posts, & &1.uuid)

    # Batch-load ALL versions for all posts in one query
    all_versions_by_post = batch_load_versions(post_uuids)

    # Find latest version per post
    latest_by_post =
      Map.new(all_versions_by_post, fn {post_uuid, versions} ->
        {post_uuid, List.last(versions)}
      end)

    # Also find published versions that differ from latest (for status overlay)
    published_by_post =
      Map.new(all_versions_by_post, fn {post_uuid, versions} ->
        {post_uuid, Enum.find(versions, &Constants.published?(&1.status))}
      end)

    # The post-level status must reflect what's LIVE, not the newest revision:
    # a published post with newer draft edits maps its latest (draft) version
    # for editing context, but it is still a published post — the same
    # active-version rule the public listing applies (list_posts_for_listing).
    # Without this the admin files a live post under the Draft tab while the
    # public keeps rendering it.
    live_by_post =
      Map.new(posts, fn post ->
        versions = Map.get(all_versions_by_post, post.uuid, [])
        active = find_active_version(versions, Map.get(post, :active_version_uuid))
        {post.uuid, if(active != nil and Constants.published?(active.status), do: active)}
      end)

    # Collect all version UUIDs we need contents for (latest + published if different)
    version_uuids_needed =
      Enum.flat_map(posts, fn post ->
        latest = latest_by_post[post.uuid]
        published = published_by_post[post.uuid]

        [latest, published, live_by_post[post.uuid]]
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq_by(& &1.uuid)
        |> Enum.map(& &1.uuid)
      end)

    # Batch-load ALL contents for all needed versions in one query
    all_contents_by_version = batch_load_contents(version_uuids_needed)

    Enum.map(posts, fn post ->
      all_versions = Map.get(all_versions_by_post, post.uuid, [])
      version = latest_by_post[post.uuid]
      live = live_by_post[post.uuid]

      build_post_or_listing_map(
        post,
        all_versions,
        version,
        all_contents_by_version,
        published_by_post,
        # The live (active, published) version drives the post-level status,
        # the visible publish date, AND the card title — the mapped latest
        # revision of a live post is a draft whose title/date may differ
        # from what readers see. (Maintainer call 2026-07-27: the admin card
        # must read like the public post; the per-language/per-version maps
        # stay latest-version for editing context.)
        live_effective_opts(live, all_contents_by_version) ++
          admin_featured_opts(public_urls?, live)
      )
      |> maybe_public_url_fields(public_urls? && live, post, all_contents_by_version)
    end)
  end

  # The admin list's Featured star and its Feature/Unfeature act on the
  # version readers see, and the mapped latest revision may differ: the
  # live version's flag rides as `:live_featured`. Only on the admin shape
  # (no `:public_urls`): the facade's language listing, which core's
  # sitemap reads, keeps its exact shape.
  defp admin_featured_opts(false, %PublishingVersion{} = live),
    do: [effective_featured: PublishingVersion.get_featured(live)]

  defp admin_featured_opts(_public_urls?, _live), do: []

  defp maybe_public_url_fields(map, falsy, _post, _contents) when falsy in [nil, false], do: map

  defp maybe_public_url_fields(map, live, post, all_contents_by_version) do
    case Map.get(all_contents_by_version, live.uuid, []) do
      [] -> map
      live_contents -> Mapper.put_public_url_fields(map, post, live_contents)
    end
  end

  # Effective-override opts for a post whose ACTIVE version is published:
  # status, publish date, and title all follow the live version. The title
  # picks the live version's primary-language content (the same rule the
  # mapper's primary_content uses), falling back to its first content row.
  defp live_effective_opts(nil, _all_contents_by_version), do: []

  defp live_effective_opts(live, all_contents_by_version) do
    base = [
      effective_status: @status_published,
      effective_published_at: live.published_at,
      effective_live_version: live.version_number
    ]

    live_contents = Map.get(all_contents_by_version, live.uuid, [])

    primary =
      Enum.find(live_contents, &(&1.language == LanguageHelpers.get_primary_language())) ||
        List.first(live_contents)

    case primary do
      %{title: title} when is_binary(title) and title != "" ->
        [effective_title: title] ++ base

      _ ->
        base
    end
  end

  @doc """
  Lists all posts in a group in listing format (excerpt only, no full content).

  Always uses `Mapper.to_listing_map/4` which strips content bodies and includes
  only excerpts. Designed for caching in `:persistent_term` where data is copied
  to the reading process heap — keeping entries small matters.
  """
  @spec list_posts_for_listing(String.t()) :: [map()]
  def list_posts_for_listing(group_slug) do
    posts = list_posts(group_slug)
    post_uuids = Enum.map(posts, & &1.uuid)

    all_versions_by_post = batch_load_versions(post_uuids)

    # For the public listing, use the ACTIVE (published) version, not the latest draft.
    # This ensures the public site shows the content that's actually live.
    active_by_post =
      Map.new(posts, fn post ->
        active_uuid = Map.get(post, :active_version_uuid)
        versions = Map.get(all_versions_by_post, post.uuid, [])
        active_version = find_active_version(versions, active_uuid)
        {post.uuid, active_version}
      end)

    # Only load contents for posts that have an active version
    version_uuids_needed =
      active_by_post
      |> Map.values()
      |> Enum.reject(&is_nil/1)
      |> Enum.map(& &1.uuid)

    all_contents_by_version = batch_load_contents(version_uuids_needed)
    protected = listing_protected_uuids(post_uuids)

    posts
    |> Enum.filter(fn post -> active_by_post[post.uuid] != nil end)
    |> Enum.map(fn post ->
      all_versions = Map.get(all_versions_by_post, post.uuid, [])
      version = active_by_post[post.uuid]
      contents = Map.get(all_contents_by_version, version.uuid, [])

      # Categories live on the version, so the listing shows the filing of the
      # version it is actually displaying — the active one. No join needed;
      # the version is already loaded, which is one fewer query per rebuild
      # than the post-level table cost.
      post
      |> Mapper.to_listing_map(version, contents, all_versions)
      |> Map.put(:category_uuids, PublishingVersion.get_category_uuids(version))
      |> mark_protected(protected)
    end)
  end

  # Every public reader of the listing cache filters on this flag
  # (`PostAccess.public?/1`); a public post's map carries no new key, so a
  # site without rules caches exactly what it cached before.
  defp mark_protected(entry, protected) do
    if Map.has_key?(protected, entry.uuid),
      do: Map.put(entry, :access_protected, true),
      else: entry
  end

  # Before the module chain's V4 has run (code deployed ahead of the
  # migration) the rules table is missing, and no post can be protected yet.
  # Only a MISSING table reads as "nothing protected": any other error
  # raises, so a transient failure can never fill the listing cache with
  # every protected post marked public.
  defp listing_protected_uuids(post_uuids) do
    PostAccess.protected_post_uuids(post_uuids)
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] == :undefined_table do
        Logger.warning("[DBStorage] access rules table missing (module chain V4 not run)")
        %{}
      else
        reraise error, __STACKTRACE__
      end
  end

  # ===========================================================================
  # Private Helpers
  # ===========================================================================

  defp build_post_or_listing_map(
         post,
         all_versions,
         nil,
         _all_contents,
         _published_by_post,
         _opts
       ) do
    Mapper.to_listing_map(post, nil, [], all_versions)
  end

  defp build_post_or_listing_map(
         post,
         all_versions,
         version,
         all_contents,
         published_by_post,
         effective_opts
       ) do
    contents = Map.get(all_contents, version.uuid, [])
    published_version = published_by_post[post.uuid]
    published_statuses = build_published_statuses(published_version, version, all_contents)
    primary_content = resolve_content(contents, nil)
    opts = [published_language_statuses: published_statuses] ++ effective_opts

    if primary_content do
      Mapper.to_post_map(post, version, primary_content, contents, all_versions, opts)
    else
      Mapper.to_listing_map(post, version, contents, all_versions, opts)
    end
  end

  defp find_active_version(_versions, nil), do: nil

  defp find_active_version(versions, active_uuid) do
    Enum.find(versions, fn v -> v.uuid == active_uuid end)
  end

  defp resolve_version(post, nil) do
    # Prefer the active (published) version; fall back to latest for unpublished posts
    get_active_version(post) || get_latest_version(post.uuid)
  end

  defp resolve_version(post, version_number), do: get_version(post.uuid, version_number)

  defp build_published_statuses(published_version, latest_version, all_contents_by_version) do
    if published_version && published_version.uuid != latest_version.uuid do
      # Status is version-level — all languages in the published version share its status
      Map.get(all_contents_by_version, published_version.uuid, [])
      |> Map.new(fn c -> {c.language, published_version.status} end)
    else
      %{}
    end
  end

  @doc """
  Resolves content for a language from a list of content rows.

  Fallback chain: exact language match → site default language → first available.
  """
  @spec resolve_content([PublishingContent.t()], String.t() | nil) :: PublishingContent.t() | nil
  def resolve_content(contents, language),
    do: resolve_content(contents, language, LanguageHelpers.get_primary_language())

  @doc """
  `resolve_content/2` with the site default language hoisted — for callers
  resolving many posts in one pass (`Posts.resolve_link_targets/2`), where
  reading the setting per post turned a batched lookup back into N reads.
  """
  @spec resolve_content([PublishingContent.t()], String.t() | nil, String.t() | nil) ::
          PublishingContent.t() | nil
  def resolve_content(contents, nil, default) do
    Enum.find(contents, fn c -> c.language == default end) ||
      List.first(contents)
  end

  def resolve_content(contents, language, default) do
    Enum.find(contents, fn c -> c.language == language end) ||
      resolve_content(contents, nil, default)
  end

  defp order_by_mode(query) do
    # Timestamp-mode posts sort by post_date/post_time (the user-visible
    # publication date in the URL). Slug-mode posts have nil post_date and
    # post_time, so coalesce them to inserted_at — without the fallback,
    # a multi-post slug-mode listing would collapse onto a single inserted_at
    # tiebreaker (the previous behaviour) and slug-mode posts would all
    # cluster at the top of a mixed listing under PostgreSQL's default
    # NULLS FIRST DESC ordering.
    order_by(query, [p],
      desc: sort_date(p),
      desc: sort_time(p),
      desc: p.inserted_at
    )
  end

  @doc false
  @spec batch_load_versions([String.t()]) :: %{optional(String.t()) => [PublishingVersion.t()]}
  def batch_load_versions([]), do: %{}

  def batch_load_versions(post_uuids) do
    from(v in PublishingVersion,
      where: v.post_uuid in ^post_uuids,
      order_by: [asc: v.version_number]
    )
    |> repo().all()
    |> Enum.group_by(& &1.post_uuid)
  end

  @doc false
  @spec batch_load_contents([String.t()]) :: %{optional(String.t()) => [PublishingContent.t()]}
  def batch_load_contents([]), do: %{}

  def batch_load_contents(version_uuids) do
    from(c in PublishingContent,
      where: c.version_uuid in ^version_uuids,
      order_by: [asc: c.language]
    )
    |> repo().all()
    |> Enum.group_by(& &1.version_uuid)
  end

  defp maybe_preload(nil, _preloads), do: nil
  defp maybe_preload(record, []), do: record
  defp maybe_preload(record, preloads), do: repo().preload(record, preloads)
end
