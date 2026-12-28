defmodule PhoenixKit.Modules.Publishing.ListingCache do
  @moduledoc """
  Caches publishing group listing metadata in :persistent_term for sub-millisecond reads.

  Instead of querying the database on every request, the listing page reads from
  an in-memory cache populated from the database.

  ## How It Works

  1. When a post is created/updated/published, `regenerate/2` is called
  2. This queries the database and stores post metadata in :persistent_term
  3. `render_group_listing` reads from the in-memory cache
  4. Cache includes: title, slug, date, status, languages, versions (no content)

  ## Performance

  - Cache miss: ~20ms (DB query + store in :persistent_term)
  - Cache hit: ~0.1μs (direct memory access, no variance)

  ## Cache Invalidation

  Cache is regenerated when:
  - Post is created
  - Post is updated (metadata or content)
  - Post status changes (draft/published/archived)
  - Translation is added
  - Version is created

  ## In-Memory Caching with :persistent_term

  For sub-millisecond performance, parsed cache data is stored in `:persistent_term`.

  - First read after restart: queries DB, stores in :persistent_term (~20ms)
  - Subsequent reads: direct memory access (~0.1μs, no variance)
  - On regenerate: updates :persistent_term from DB
  - On invalidate: clears :persistent_term entry (next read triggers regeneration)
  """

  alias PhoenixKit.Modules.Publishing.Categories
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.ListingCache.LockTableOwner
  alias PhoenixKit.Modules.Publishing.PostAccess.FileGuard

  @timestamp_modes Constants.timestamp_modes()
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Date, as: UtilsDate

  require Logger

  @persistent_term_prefix :phoenix_kit_group_listing_cache
  @persistent_term_cache_generated_at_prefix :phoenix_kit_group_listing_cache_generated_at

  # ETS table for regeneration locks (provides atomic test-and-set via insert_new)
  @lock_table :phoenix_kit_listing_cache_locks

  # Settings key for memory cache toggle
  @memory_cache_key "publishing_memory_cache_enabled"

  @doc """
  Reads the cached listing for a publishing group.

  Returns `{:ok, posts}` if cache exists and is valid.
  Returns `{:error, :cache_miss}` if cache doesn't exist or caching is disabled.

  Respects the `publishing_memory_cache_enabled` setting.
  """
  @spec read(String.t()) :: {:ok, [map()]} | {:error, :cache_miss}
  def read(group_slug) do
    if memory_cache_enabled?() do
      read_from_cache(group_slug)
    else
      {:error, :cache_miss}
    end
  end

  defp read_from_cache(group_slug) do
    term_key = persistent_term_key(group_slug)

    case safe_persistent_term_get(term_key) do
      {:ok, _} = hit ->
        hit

      :not_found ->
        # Go through the in-progress guard, not `regenerate/2` directly, so a
        # burst of concurrent misses (e.g. right after a restart) doesn't fire
        # N synchronous regenerations + N global `:persistent_term.put` GCs.
        # A loser sees `:already_in_progress`, reads an as-yet-empty term, and
        # returns `:cache_miss` — which every caller already handles with a
        # direct DB read (see PostFetching.handle_cache_miss/2).
        #
        # `broadcast: false`: a cold-cache repopulation means "my local copy was
        # empty," not "the data changed," so it must NOT announce `:cache_changed`.
        # Announcing would make every subscribed listing view invalidate the term
        # this read just rebuilt, and the next read would repopulate-and-announce
        # again — cache thrashing. Only mutation sites announce.
        regenerate_if_not_in_progress(group_slug, broadcast: false)
        read_after_regenerate(term_key)
    end
  end

  defp read_after_regenerate(term_key) do
    case safe_persistent_term_get(term_key) do
      {:ok, _} = hit -> hit
      :not_found -> {:error, :cache_miss}
    end
  end

  # Safely get from :persistent_term (returns :not_found instead of raising)
  defp safe_persistent_term_get(key) do
    {:ok, :persistent_term.get(key)}
  rescue
    ArgumentError -> :not_found
  end

  @doc """
  Regenerates the listing cache for a group.

  Queries the database for all posts and stores the metadata in :persistent_term.

  This should be called after any post operation that changes the listing:
  - create_post
  - update_post
  - add_language_to_post
  - create_new_version

  Returns `:ok` on success or `{:error, reason}` on failure.

  ## Options

    * `:broadcast` (default `true`) — whether to emit `:cache_changed` after a
      successful regeneration. Mutation sites leave this on so other nodes
      refresh their node-local `:persistent_term`. Callers that are *reacting*
      to a `:cache_changed` (e.g. the listing LiveView handler) MUST pass
      `broadcast: false`: re-broadcasting from the handler that consumes the
      message creates a self-sustaining, cluster-wide regeneration storm.
  """
  @spec regenerate(String.t(), keyword()) :: :ok | {:error, any()}
  def regenerate(group_slug, opts \\ []) do
    broadcast? = Keyword.get(opts, :broadcast, true)
    # Every post and access-rule write lands here: the files guarded for
    # protected posts may have changed too (`PostAccess.FileGuard`), so a
    # write's rebuild drops the index on every node. A cold-cache refill
    # (`broadcast: false`) changed nothing and keeps it: with the listing
    # cache off every page view is one, and each drop costs a global
    # `:persistent_term` GC plus a rebuild on the next file request.
    if broadcast?, do: FileGuard.invalidate_everywhere()
    # A sequence number, not a clock: it is taken BEFORE the DB read, and the
    # install step compares it against the sequence of the latest erase or
    # install (see `install_snapshot/4`). `:started_seq` is a test seam only:
    # it stages a regeneration whose DB snapshot predates an invalidation,
    # which no sandboxed test can otherwise time. Production callers never
    # pass it.
    started_seq = Keyword.get(opts, :started_seq) || next_sequence()
    started_ms = System.monotonic_time(:millisecond)

    # Categories moved from a post-level join table onto the versions. This is
    # where the one-time move happens, because it is the one path every group
    # goes through — public archives, admin listings, cache warmups — and a
    # site whose archives are the only thing reading categories would never
    # reach an admin-only hook. It drains the legacy rows, so the steady state
    # is a single query that finds nothing.
    Categories.backfill_version_categories(group_slug)

    if memory_cache_enabled?() do
      group_slug
      |> do_regenerate(broadcast?, started_seq, started_ms)
      |> erase_after_failed_rebuild(group_slug, broadcast?)
    else
      # The cache is off HERE, but a peer may still hold a listing from before
      # it was turned off (or not have seen the setting change yet), and
      # `read/1` serves whatever term exists the moment the cache is back on.
      # A write therefore still erases the group on every node.
      if broadcast?, do: invalidate(group_slug)
      :ok
    end
  rescue
    error ->
      Logger.error(
        "[ListingCache] Failed to regenerate cache for #{group_slug}: #{inspect(error)}"
      )

      erase_after_failed_rebuild(
        {:error, {:regenerate_failed, error}},
        group_slug,
        Keyword.get(opts, :broadcast, true)
      )
  end

  # A rebuild a mutation asked for (`broadcast: true`) that failed leaves the
  # pre-mutation listing installed, and a warm `:persistent_term` never misses on
  # its own: erase it everywhere so the next read rebuilds. An unknown group has
  # nothing to erase.
  defp erase_after_failed_rebuild({:error, :group_not_found} = error, _slug, _), do: error

  defp erase_after_failed_rebuild({:error, _} = error, group_slug, true) do
    invalidate(group_slug)
    error
  catch
    _kind, _reason -> error
  end

  defp erase_after_failed_rebuild(result, _group_slug, _broadcast?), do: result

  # Maximum number of posts to cache in :persistent_term per group.
  # Groups exceeding this will still work but only cache the most recent posts.
  @max_cached_posts 5000

  @doc false
  # The ordering every install and erase is compared by. Strictly increasing
  # across the node, so two events never compare equal — a clock reading can
  # (`System.monotonic_time(:microsecond)` returns equal adjacent readings),
  # and an erase followed by a valid regeneration in the same tick was refused.
  @spec next_sequence() :: pos_integer()
  def next_sequence, do: :erlang.unique_integer([:monotonic, :positive])

  defp do_regenerate(group_slug, broadcast?, started_seq, started_ms) do
    # Verify the group actually exists BEFORE writing anything to
    # `:persistent_term`. `Language.has_content_for_language?/2` (and
    # other callers reachable from public URL parsing) treats any URL
    # segment as a potential group slug, so without this guard a
    # request for `/<random-slug>/anything` would mint a fresh
    # `:persistent_term` entry that's never garbage collected.
    # `:persistent_term` writes are also expensive (full GC pass on
    # every existing term), so a flood of bad requests is a DoS vector
    # on top of the memory leak.
    case DBStorage.get_group_by_slug(group_slug) do
      nil ->
        Logger.debug("[ListingCache] Refusing to cache unknown group #{inspect(group_slug)}")

        {:error, :group_not_found}

      _group ->
        do_regenerate_existing_group(group_slug, started_seq, started_ms, broadcast?)
    end
  rescue
    error ->
      Logger.error(
        "[ListingCache] Failed to regenerate cache for #{group_slug}: #{inspect(error)}"
      )

      {:error, {:regenerate_failed, error}}
  end

  defp do_regenerate_existing_group(group_slug, started_seq, started_ms, broadcast?) do
    # Posts from to_listing_map are already atom-key maps with excerpts
    all_posts = DBStorage.list_posts_for_listing(group_slug)

    posts =
      if length(all_posts) > @max_cached_posts do
        Logger.warning(
          "[ListingCache] Group #{group_slug} has #{length(all_posts)} posts, caching most recent #{@max_cached_posts}"
        )

        Enum.take(all_posts, @max_cached_posts)
      else
        all_posts
      end

    generated_at = UtilsDate.utc_now() |> DateTime.to_iso8601()

    # Only install this snapshot if nothing fresher landed while we were
    # reading it. The query takes a database snapshot when it starts, so a
    # slow read that began before a trash/unpublish committed carries the post
    # as it was; writing that on top of the newer snapshot re-listed a post
    # that had just been taken down, and warm reads never regenerate, so it
    # stayed listed until the next mutation. `started_seq` was taken before
    # the query, which is exactly the ordering to compare.
    case install_snapshot(group_slug, posts, generated_at, started_seq) do
      :installed ->
        :ok

      :refused ->
        Logger.debug("[ListingCache] Discarded a slower regeneration for #{group_slug}")

      :unavailable ->
        Logger.warning(
          "[ListingCache] Not installing the listing for #{group_slug}: the cache owner is down"
        )
    end

    elapsed = System.monotonic_time(:millisecond) - started_ms

    Logger.debug(
      "[ListingCache] Regenerated cache from DB for #{group_slug} (#{length(posts)} posts) in #{elapsed}ms"
    )

    # Only announce when this regeneration represents a fresh data change. A
    # regeneration triggered by *receiving* `:cache_changed` must stay silent,
    # otherwise the consumer that rebuilt its node-local cache re-broadcasts to
    # every subscriber (itself included), which loops forever.
    if broadcast? do
      PublishingPubSub.broadcast_cache_changed(group_slug)
      PublishingPubSub.broadcast_cache_regenerated(group_slug)
    end

    :ok
  end

  # Lock timeout in milliseconds (30 seconds)
  # If a lock is older than this, it's considered stale (process likely died)
  @lock_timeout_ms 30_000

  @doc """
  Regenerates the cache if no other process is already regenerating it.

  This prevents the "thundering herd" problem where multiple concurrent requests
  all trigger cache regeneration simultaneously after a server restart.

  Uses ETS with `insert_new/2` for atomic lock acquisition - only one process
  can acquire the lock at a time. The lock includes a timestamp and will be
  considered stale after #{@lock_timeout_ms}ms to prevent permanent lockout
  if a process dies mid-regeneration.

  Returns:
  - `:ok` if regeneration was performed successfully
  - `:already_in_progress` if another process is currently regenerating
  - `{:error, reason}` if regeneration failed

  ## Usage

  On cache miss in read paths, use this instead of `regenerate/2`:

      case ListingCache.regenerate_if_not_in_progress(group_slug) do
        :ok -> # Cache is ready, read from it
        :already_in_progress -> # Another process is regenerating, try again later
        {:error, _} -> # Regeneration failed, query DB directly
      end

  Accepts the same options as `regenerate/2` (notably `broadcast: false` for
  callers reacting to a `:cache_changed`).
  """
  @spec regenerate_if_not_in_progress(String.t(), keyword()) ::
          :ok | :already_in_progress | {:error, any()}
  def regenerate_if_not_in_progress(group_slug, opts \\ []) do
    ensure_lock_table_exists()
    now = System.monotonic_time(:millisecond)
    # Unique per-acquisition token so release only removes OUR lock, never a
    # takeover holder's that replaced it (L10). The value is {timestamp, token}:
    # timestamp drives staleness, token drives ownership.
    token = make_ref()

    # Try to atomically acquire the lock using ETS insert_new
    # Returns true if inserted (lock acquired), false if key already exists
    case :ets.insert_new(@lock_table, {group_slug, {now, token}}) do
      true ->
        # We acquired the lock - perform regeneration
        do_regenerate_with_lock(group_slug, token, opts)

      false ->
        # Lock exists - check if it's stale
        handle_existing_lock(group_slug, now, opts)
    end
  rescue
    ArgumentError ->
      # The lock table vanished mid-operation — e.g. a transient process recreated
      # it during a LockTableOwner restart gap and then died. A public read must
      # never 500 over this; recreate the table and report "in progress" so the
      # caller falls back to a direct DB read (a harmless extra regeneration at
      # worst). Backstop for the supervised-owner fix (M8).
      ensure_lock_table_exists()
      :already_in_progress
  end

  # Handle case where lock already exists - check staleness
  defp handle_existing_lock(group_slug, now, opts) do
    case :ets.lookup(@lock_table, group_slug) do
      [{^group_slug, {lock_timestamp, _token} = lock_value}] ->
        lock_age = now - lock_timestamp

        if lock_age < @lock_timeout_ms do
          # Lock is valid and recent - another process is regenerating
          Logger.debug(
            "[ListingCache] Regeneration already in progress for #{group_slug} (#{lock_age}ms ago), skipping"
          )

          :already_in_progress
        else
          # Lock is stale - previous process likely died
          # Try to take over by deleting and re-acquiring atomically
          take_over_stale_lock(group_slug, lock_value, lock_age, now, opts)
        end

      [] ->
        # Lock was released between insert_new and lookup - try again
        regenerate_if_not_in_progress(group_slug, opts)
    end
  end

  # Attempt to take over a stale lock using compare-and-delete
  defp take_over_stale_lock(group_slug, stale_value, lock_age, now, opts) do
    # Atomic compare-and-delete: only deletes if the exact {timestamp, token}
    # is still present (no one else already took over).
    case :ets.select_delete(@lock_table, [{{group_slug, stale_value}, [], [true]}]) do
      1 ->
        # Successfully deleted stale lock - now try to acquire with a fresh token
        Logger.warning(
          "[ListingCache] Found stale lock for #{group_slug} (#{lock_age}ms old), taking over regeneration"
        )

        token = make_ref()

        case :ets.insert_new(@lock_table, {group_slug, {now, token}}) do
          true ->
            do_regenerate_with_lock(group_slug, token, opts)

          false ->
            # Another process beat us to it
            :already_in_progress
        end

      0 ->
        # Lock was already taken over by another process or timestamp changed
        :already_in_progress
    end
  end

  # Perform regeneration while holding the lock
  defp do_regenerate_with_lock(group_slug, token, opts) do
    result = regenerate(group_slug, opts)

    case result do
      :ok -> :ok
      {:error, _} = error -> error
    end
  after
    # Release ONLY our own lock. Deleting by key alone would wipe a takeover
    # holder's lock if our regeneration ran long and another process replaced us
    # (with a new token) — letting a duplicate regeneration start (L10). The
    # token match makes the release a no-op once we've been superseded.
    :ets.select_delete(@lock_table, [{{group_slug, {:_, token}}, [], [true]}])
  end

  # Ensure the ETS table for locks exists (lazy initialization).
  #
  # Public so a supervised owner (LockTableOwner) can create it at startup. The
  # table is otherwise born in whichever transient request process first misses
  # the cache, and dies with that process — after which the lock ops here raise
  # ArgumentError on the vanished table and 500 a public read (M8). The lazy path
  # stays as a fallback for the brief window before/around an owner restart.
  @doc false
  @spec ensure_lock_table_exists() :: :ok | :ets.table()
  def ensure_lock_table_exists do
    case :ets.whereis(@lock_table) do
      :undefined ->
        # Table doesn't exist - create it
        # Use :public so any process can read/write
        # Use :named_table so we can reference by atom
        # Use :set for key-value storage
        try do
          :ets.new(@lock_table, [:set, :public, :named_table])
        rescue
          ArgumentError ->
            # Table was created by another process between whereis and new
            :ok
        end

      _tid ->
        :ok
    end
  end

  @doc false
  # The install step of a regeneration, as ONE step: compare `started_seq`
  # against the sequence of whatever holds the generated-at term (a newer
  # install, or an erase tombstone), and write the snapshot only if nothing
  # newer is there. Serialised through `LockTableOwner` with `erase_local/1`,
  # so an erase can never slip between the check and the write — that gap is
  # where a paused regeneration used to resume, write its pre-mutation listing
  # AND overwrite the tombstone with its own marker. Reads stay lock-free
  # `:persistent_term` lookups; only the writers take turns.
  #
  # `:unavailable` when the owner is not running (a host boot before the
  # module's children are up, or the gap around an owner restart): the
  # snapshot is dropped rather than installed unchecked, and the next read
  # costs one regeneration.
  @spec install_snapshot(String.t(), [map()], String.t(), pos_integer()) ::
          :installed | :refused | :unavailable
  def install_snapshot(group_slug, posts, generated_at, started_seq) do
    LockTableOwner.run_exclusive(fn ->
      if stale_snapshot?(group_slug, started_seq) do
        :refused
      else
        # Two puts, not three: the loaded-at and generated-at timestamps were
        # always written with the SAME value, and each :persistent_term.put
        # triggers a global GC pass — wasteful under autosave traffic. Store the
        # timestamp once (L12).
        safe_persistent_term_put(persistent_term_key(group_slug), posts)
        safe_persistent_term_put(cache_generated_at_key(group_slug), {generated_at, started_seq})
        :installed
      end
    end)
  catch
    :exit, _ -> :unavailable
  end

  # Safely put to :persistent_term (logs warning on failure instead of crashing)
  defp safe_persistent_term_put(key, value) do
    :persistent_term.put(key, value)
  rescue
    error ->
      Logger.warning("[ListingCache] Failed to write to :persistent_term: #{inspect(error)}")
      :error
  end

  @doc """
  Loads the cache from the database into :persistent_term.

  Thin alias for `regenerate/2` — kept for call-site readability. Going through
  `regenerate/2` (rather than a private copy) means this path also gets the
  unknown-group guard, the `@max_cached_posts` cap, and the `:broadcast` option,
  so it can never re-open the unbounded-term leak or the broadcast storm.

  Returns `:ok` if successful or `{:error, reason}` on failure.
  """
  @spec load_into_memory(String.t(), keyword()) :: :ok | {:error, any()}
  def load_into_memory(group_slug, opts \\ []) do
    regenerate(group_slug, opts)
  end

  @doc """
  Invalidates (clears) the cache for a group.

  Clears the :persistent_term entries locally AND broadcasts
  `{:cache_invalidated, slug}` so every node's `CacheSync` erases its own
  copy — `:persistent_term` is process-less, so a peer node's warm cache
  never misses on its own and kept serving pre-mutation listings (rename/
  trash/delete, category changes) until an unrelated local mutation. The
  broadcast means ERASE, not regenerate (`:cache_changed`'s meaning): a
  renamed-away slug can't be regenerated at all — its group lookup fails —
  only erased. The next read on each node rebuilds lazily. PubSub is
  at-most-once: a partitioned node misses the purge until its next local
  mutation or restart — the listing cache is eventually consistent.
  """
  @spec invalidate(String.t()) :: :ok
  def invalidate(group_slug) do
    erase_local(group_slug)
    # The mutations that erase rather than rebuild (a group trashed, a post
    # auto-trashed, a mode conversion) can change which files are guarded
    # too; peers drop theirs on `{:cache_invalidated, _}` (`CacheSync`).
    FileGuard.invalidate()
    PublishingPubSub.broadcast_cache_invalidated(group_slug)
    Logger.debug("[ListingCache] Invalidated cache for #{group_slug}")
    :ok
  end

  @doc """
  Erases this node's :persistent_term entries for a group — no broadcast.

  `CacheSync` calls this on `{:cache_invalidated, _}` receipt; calling
  `invalidate/1` there would re-broadcast and storm the cluster.
  """
  @spec erase_local(String.t()) :: :ok
  def erase_local(group_slug) do
    # Through the owner, so it takes its turn with `install_snapshot/4`. If
    # the owner is down the erase runs directly: the tombstone is written
    # first, so a serialised install that reads it afterwards is still refused.
    LockTableOwner.run_exclusive(fn -> erase_now(group_slug) end)
  catch
    :exit, _ -> erase_now(group_slug)
  end

  defp erase_now(group_slug) do
    # A tombstone, not an erase: a regeneration whose DB snapshot predates
    # this mutation (StaleFixer trashing a post mid-regeneration, say) compares
    # its sequence against this one and refuses to reinstall the pre-mutation
    # listing — with the marker gone it had nothing to compare against, and
    # warm reads never regenerate, so the stale listing stayed until the next
    # mutation. One small term per erased slug outlives a renamed-away group.
    safe_persistent_term_put(cache_generated_at_key(group_slug), {nil, next_sequence()})

    try do
      :persistent_term.erase(persistent_term_key(group_slug))
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  @doc """
  Erases EVERY listing-cache `:persistent_term` entry (all groups) on THIS node
  only, with no broadcast. `invalidate_all/0` is the cluster-wide form and what
  the settings toggle calls; on its own this leaves every peer's terms in place.

  `:persistent_term` has no prefix-scan, so this filters the full term
  snapshot — fine for a rare admin toggle, never call it on a hot path.
  """
  @spec erase_all() :: :ok
  def erase_all do
    Enum.each(:persistent_term.get(), fn
      {{prefix, _slug} = key, _value}
      when prefix in [@persistent_term_prefix, @persistent_term_cache_generated_at_prefix] ->
        try do
          :persistent_term.erase(key)
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end)

    :ok
  end

  @doc """
  Erases every group's listing on every node: `erase_all/0` here, then one
  `{:cache_invalidated, slug}` per group so each peer's `CacheSync` erases its
  own copy.

  Used when memory caching is toggled off, so a later re-enable can't serve
  pre-disable data: `read/1` returns `:cache_miss` while disabled, but the
  terms would otherwise still be present on every node the moment it is back
  on. Delivery is PubSub's at-most-once; the writes made while the cache is
  off erase their group everywhere too (`regenerate/2`).
  """
  @spec invalidate_all() :: :ok
  def invalidate_all do
    erase_all()
    FileGuard.invalidate()

    nil
    |> DBStorage.list_groups()
    |> Enum.each(&PublishingPubSub.broadcast_cache_invalidated(&1.slug))

    :ok
  rescue
    error ->
      Logger.warning("[ListingCache] invalidate_all could not reach the peers: #{inspect(error)}")
      :ok
  end

  @doc """
  Checks if a cache exists for a group in :persistent_term.
  """
  @spec exists?(String.t()) :: boolean()
  def exists?(group_slug) do
    case safe_persistent_term_get(persistent_term_key(group_slug)) do
      {:ok, _} -> true
      :not_found -> false
    end
  end

  @doc """
  Finds a post by slug in the cache.

  This is useful for single post views where we need metadata (language_statuses,
  version_statuses, allow_version_access) without a separate DB query.

  Returns `{:ok, cached_post}` if found, `{:error, :not_found}` otherwise.
  """
  @spec find_post(String.t(), String.t()) :: {:ok, map()} | {:error, :not_found | :cache_miss}
  def find_post(group_slug, post_slug) do
    with {:ok, posts} <- read(group_slug) do
      find_in_posts_by_slug(posts, post_slug)
    end
  end

  defp find_in_posts_by_slug(posts, post_slug) do
    case Enum.find(posts, fn p -> p.slug == post_slug end) do
      nil -> {:error, :not_found}
      post -> {:ok, post}
    end
  end

  @doc """
  Finds a post by path pattern in the cache (for timestamp mode).

  Matches posts where the path contains the date/time pattern.
  Returns `{:ok, cached_post}` if found, `{:error, :not_found}` otherwise.
  """
  @spec find_post_by_path(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :cache_miss}
  def find_post_by_path(group_slug, date, time) do
    with {:ok, posts} <- read(group_slug) do
      find_post_by_date_time(posts, date, time)
    end
  end

  defp find_post_by_date_time(posts, date, time) do
    target_date = parse_date_for_lookup(date)
    target_time = normalize_time_for_lookup(time)

    case Enum.find(posts, fn p ->
           dates_match?(p.date, target_date) && times_match?(p.time, target_time)
         end) do
      nil -> {:error, :not_found}
      post -> {:ok, post}
    end
  end

  # Parse date string for lookup comparison
  defp parse_date_for_lookup(date_str) when is_binary(date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} -> date
      _ -> date_str
    end
  end

  defp parse_date_for_lookup(date), do: date

  # Normalize time to "HH:MM" format for comparison
  defp normalize_time_for_lookup(time_str) when is_binary(time_str) do
    # Take just HH:MM portion
    String.slice(time_str, 0, 5)
  end

  defp normalize_time_for_lookup(time), do: time

  # Compare dates - handles both Date structs and strings
  defp dates_match?(nil, _), do: false
  defp dates_match?(_, nil), do: false

  defp dates_match?(%Date{} = cached, %Date{} = target) do
    Date.compare(cached, target) == :eq
  end

  defp dates_match?(%Date{} = cached, target_str) when is_binary(target_str) do
    Date.to_iso8601(cached) == target_str
  end

  defp dates_match?(_, _), do: false

  # Compare times - handles Time structs and "HH:MM" strings
  defp times_match?(nil, _), do: false
  defp times_match?(_, nil), do: false

  defp times_match?(%Time{} = cached, target_str) when is_binary(target_str) do
    # Format cached time as HH:MM and compare
    cached_str = cached |> Time.to_string() |> String.slice(0, 5)
    cached_str == target_str
  end

  defp times_match?(cached_str, target_str)
       when is_binary(cached_str) and is_binary(target_str) do
    String.slice(cached_str, 0, 5) == String.slice(target_str, 0, 5)
  end

  defp times_match?(_, _), do: false

  @doc """
  Finds a post by URL slug for a specific language.

  This enables O(1) lookup from URL slug to internal identifier, supporting
  per-language URL slugs for SEO-friendly localized URLs.

  ## Parameters
  - `group_slug` - The publishing group
  - `language` - The language code to search in
  - `url_slug` - The URL slug to find

  ## Returns
  - `{:ok, cached_post}` - Found post (includes internal `slug` for DB lookup)
  - `{:error, :not_found}` - No post with this URL slug for this language
  - `{:error, :cache_miss}` - Cache not available
  """
  @spec find_by_url_slug(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :cache_miss}
  def find_by_url_slug(group_slug, language, url_slug) do
    case read(group_slug) do
      {:ok, posts} -> find_post_by_url_slug(posts, language, url_slug)
      {:error, _} -> {:error, :cache_miss}
    end
  end

  defp find_post_by_url_slug(posts, language, url_slug) do
    case Enum.find(posts, &(Map.get(&1.language_slugs || %{}, language) == url_slug)) do
      nil -> {:error, :not_found}
      post -> {:ok, post}
    end
  end

  @doc """
  Finds a post by a previous URL slug for 301 redirects.

  When a URL slug changes, the old slug is stored in `previous_url_slugs`.
  This function finds posts that previously used the given URL slug.

  ## Returns
  - `{:ok, cached_post}` - Found post that previously used this slug
  - `{:error, :not_found}` - No post with this previous slug
  - `{:error, :cache_miss}` - Cache not available
  """
  @spec find_by_previous_url_slug(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :cache_miss}
  def find_by_previous_url_slug(group_slug, language, url_slug) do
    case read(group_slug) do
      {:ok, posts} -> find_post_by_previous_slug(posts, language, url_slug)
      {:error, _} -> {:error, :cache_miss}
    end
  end

  defp find_post_by_previous_slug(posts, language, url_slug) do
    case Enum.find(posts, &post_has_previous_slug?(&1, language, url_slug)) do
      nil -> {:error, :not_found}
      post -> {:ok, post}
    end
  end

  defp post_has_previous_slug?(post, language, url_slug) do
    lang_previous_slugs = Map.get(post, :language_previous_slugs) || %{}
    previous_for_lang = Map.get(lang_previous_slugs, language) || []

    url_slug in previous_for_lang
  end

  @doc """
  Finds a cached post by mode — uses date/time lookup for timestamp mode, slug for others.
  """
  @spec find_post_by_mode(String.t(), map()) ::
          {:ok, map()} | {:error, :cache_miss | :not_found}
  def find_post_by_mode(group_slug, post) do
    mode = Map.get(post, :mode)

    if mode in @timestamp_modes do
      find_post_by_timestamp_mode(group_slug, post)
    else
      find_post(group_slug, post.slug)
    end
  end

  defp find_post_by_timestamp_mode(group_slug, post) do
    date = post[:date]
    time = post[:time]

    if date && time do
      date_str = if is_struct(date, Date), do: Date.to_iso8601(date), else: to_string(date)
      time_str = format_time_for_cache(time)
      find_post_by_path(group_slug, date_str, time_str)
    else
      {:error, :not_found}
    end
  end

  defp format_time_for_cache(%Time{} = time) do
    time |> Time.to_string() |> String.slice(0, 5)
  end

  defp format_time_for_cache(time) when is_binary(time), do: String.slice(time, 0, 5)
  defp format_time_for_cache(_), do: ""

  @doc """
  Returns the :persistent_term key for a publishing group's cache.
  """
  @spec persistent_term_key(String.t()) :: tuple()
  def persistent_term_key(group_slug) do
    {@persistent_term_prefix, group_slug}
  end

  @doc """
  Returns when the memory cache was loaded (ISO 8601 string), or nil if not loaded.

  Backed by the same `:persistent_term` entry as `cache_generated_at/1` — on this
  node the cache is loaded exactly when it's generated, so the two are identical
  and share one entry (L12).
  """
  @spec memory_loaded_at(String.t()) :: String.t() | nil
  def memory_loaded_at(group_slug) do
    cache_generated_at(group_slug)
  end

  @doc """
  Returns the :persistent_term key for tracking when the cache was last generated.
  """
  @spec cache_generated_at_key(String.t()) :: tuple()
  def cache_generated_at_key(group_slug) do
    {@persistent_term_cache_generated_at_prefix, group_slug}
  end

  @doc """
  Returns the timestamp of when the cache was last generated from the database.
  """
  @spec cache_generated_at(String.t()) :: String.t() | nil
  def cache_generated_at(group_slug) do
    case safe_persistent_term_get(cache_generated_at_key(group_slug)) do
      # The entry carries the sequence the regeneration started at alongside
      # the timestamp, so a slower one can tell it has been overtaken. A bare
      # string is what older entries hold.
      {:ok, {generated_at, _started_seq}} -> generated_at
      {:ok, generated_at} -> generated_at
      :not_found -> nil
    end
  end

  # True when a regeneration that started later has already installed its
  # snapshot, or an invalidation (the `{nil, erased_seq}` tombstone) landed
  # after this one began. Sequences never tie, so both compare strictly. The
  # ordering is by sequence, not by DB snapshot: a regeneration that took its
  # sequence before a mutation's erase but read the DB after it carries fresh
  # data and is still refused — it costs one cold read, where the opposite
  # mistake costs a stale listing until the next mutation. An entry with no
  # sequence (or none at all) can't be compared, so the write goes ahead —
  # the pre-existing behaviour.
  defp stale_snapshot?(group_slug, started_seq) do
    case safe_persistent_term_get(cache_generated_at_key(group_slug)) do
      {:ok, {nil, erased_seq}} when is_integer(erased_seq) -> erased_seq > started_seq
      {:ok, {_generated_at, seq}} when is_integer(seq) -> seq > started_seq
      _ -> false
    end
  end

  @doc """
  Returns whether memory caching (:persistent_term) is enabled.
  Uses cached settings to avoid database queries on every call.
  """
  @spec memory_cache_enabled?() :: boolean()
  def memory_cache_enabled? do
    Settings.get_setting_cached(@memory_cache_key, "true") == "true"
  end
end
