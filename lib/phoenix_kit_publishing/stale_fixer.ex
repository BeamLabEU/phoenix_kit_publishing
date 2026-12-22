defmodule PhoenixKit.Modules.Publishing.StaleFixer do
  @moduledoc """
  Fixes stale or invalid values on publishing records.

  Validates and corrects fields like mode, type, language, and
  timestamps across groups, posts, versions, and content. Also reconciles
  active_version_uuid consistency between posts and versions.
  """

  require Logger

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.Modules.Publishing.ActivityLog
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.ListingCache
  alias PhoenixKit.Modules.Publishing.PublishingContent
  alias PhoenixKit.Modules.Publishing.PublishingGroup
  alias PhoenixKit.Modules.Publishing.PublishingPost
  alias PhoenixKit.RepoHelper

  # Posts younger than this are skipped by the stale fixer's empty-post deletion
  @grace_period_seconds 300

  @valid_types Constants.valid_types()
  @valid_group_modes Constants.valid_modes()
  @valid_group_statuses Constants.group_statuses()
  @valid_version_statuses Constants.content_statuses()
  @default_group_mode Constants.default_mode()
  @default_group_type Constants.default_type()

  @type_item_names %{
    "blog" => {"post", "posts"},
    "faq" => {"question", "questions"},
    "legal" => {"document", "documents"}
  }
  @default_item_singular "item"
  @default_item_plural "items"

  @doc """
  Fixes stale or invalid values on a publishing group record.

  Checks and corrects:
  - `mode` — must be "timestamp" or "slug" (defaults to "timestamp")
  - `data.type` — must be in valid_types (defaults to "custom")
  - `data.item_singular` — must be a non-empty string (defaults based on type)
  - `data.item_plural` — must be a non-empty string (defaults based on type)

  Can be called explicitly or runs lazily when groups are loaded in the admin.
  Returns the group unchanged if no fixes are needed.
  """
  @spec fix_stale_group(PublishingGroup.t()) :: PublishingGroup.t()
  def fix_stale_group(%PublishingGroup{} = group) do
    attrs = build_group_fixes(group)
    apply_stale_fix(group, attrs, &update_group_fixes/2)
  end

  # The fixes were computed from a struct that may be older than the row (a
  # listing loaded before an edit). Writing them — a whole `data` map among
  # them — from that struct wiped every key written since, the group's
  # `media_folder_uuid` pointer included. So the row is locked, the fixes
  # are recomputed from it, and only those are written.
  defp update_group_fixes(group, _stale_attrs) do
    repo = RepoHelper.repo()

    repo.transaction(fn ->
      fresh = DBStorage.lock_group_row!(repo, group.uuid) || group

      case write_group_fixes(fresh, build_group_fixes(fresh)) do
        {:ok, updated} -> updated
        {:error, reason} -> repo.rollback(reason)
      end
    end)
  end

  defp write_group_fixes(fresh, attrs) when attrs == %{}, do: {:ok, fresh}
  defp write_group_fixes(fresh, attrs), do: DBStorage.update_group(fresh, attrs)

  defp build_group_fixes(group) do
    data = group.data || %{}
    type = Map.get(data, "type", @default_group_type)
    fixed_type = if type in @valid_types, do: type, else: "custom"
    fixed_mode = if group.mode in @valid_group_modes, do: group.mode, else: @default_group_mode
    fixed_status = if group.status in @valid_group_statuses, do: group.status, else: "active"

    {default_singular, default_plural} = default_item_names(fixed_type)
    item_singular = Map.get(data, "item_singular")
    item_plural = Map.get(data, "item_plural")

    fixed_singular = valid_string_or_default(item_singular, default_singular)
    fixed_plural = valid_string_or_default(item_plural, default_plural)

    data_changes =
      data
      |> maybe_update("type", type, fixed_type)
      |> maybe_update("item_singular", item_singular, fixed_singular)
      |> maybe_update("item_plural", item_plural, fixed_plural)

    attrs = if data_changes != data, do: %{data: data_changes}, else: %{}
    attrs = if fixed_mode != group.mode, do: Map.put(attrs, :mode, fixed_mode), else: attrs
    if fixed_status != group.status, do: Map.put(attrs, :status, fixed_status), else: attrs
  end

  defp valid_string_or_default(val, default) do
    if is_binary(val) and val != "", do: val, else: default
  end

  @doc """
  Fixes stale or invalid values on a publishing post record.

  Checks and corrects:
  - `mode` — must be "timestamp" or "slug" (defaults to "timestamp")
  - `post_date`/`post_time` — must be present for timestamp mode posts
  - `active_version_uuid` — must point to a valid, published version

  Deletes empty posts (no content in any version) that are past the grace period.
  """
  @spec fix_stale_post(PublishingPost.t()) :: PublishingPost.t()
  # Tracks whether any fixer wrote during this fix_stale_post call, so the
  # group's listing cache is invalidated exactly when a self-heal changed
  # something. The fixers run on the public READ path: without this, a
  # relabelled/merged language row kept serving the cached pre-heal
  # language_titles/slugs/available_languages indefinitely on a quiet site —
  # and invalidating unconditionally would nuke the cache on EVERY post read
  # (read_post_by_uuid runs the fixer each time). Process-local: the whole
  # fix runs synchronously in the calling process, and mark_listing_dirty/0
  # no-ops when the flag isn't armed (standalone fix_stale_content/version
  # calls behave as before).
  @dirty_flag {__MODULE__, :listing_cache_dirty}

  def fix_stale_post(%PublishingPost{} = post) do
    # Pre-fetch all versions and contents once to avoid redundant queries
    fix_with_context(post, build_post_context(post), true)
  end

  @doc """
  `fix_stale_post/1` over many posts — the admin listing's sweep of a whole
  group. The versions and contents are read for a chunk of posts at a time
  (two queries per 100 posts instead of two per post), and nothing is
  read back afterwards: the sweep wants the repairs, not the posts.
  """
  @sweep_chunk 100

  @spec sweep_posts([PublishingPost.t()]) :: :ok
  def sweep_posts(posts) when is_list(posts) do
    posts
    |> Enum.chunk_every(@sweep_chunk)
    |> Enum.each(fn chunk ->
      versions_by_post = chunk |> Enum.map(& &1.uuid) |> DBStorage.batch_load_versions()

      contents_by_version =
        versions_by_post
        |> Map.values()
        |> List.flatten()
        |> Enum.map(& &1.uuid)
        |> DBStorage.batch_load_contents()

      Enum.each(chunk, fn post ->
        versions = Map.get(versions_by_post, post.uuid, [])

        ctx = %{
          versions: versions,
          contents_by_version: Map.take(contents_by_version, Enum.map(versions, & &1.uuid))
        }

        fix_with_context(post, ctx, false)
      end)
    end)
  end

  defp fix_with_context(post, ctx, read_back?) do
    Process.put(@dirty_flag, false)

    try do
      result = do_fix_stale_post(post, ctx, read_back?)

      if Process.get(@dirty_flag) == true, do: invalidate_group_listing(result)

      result
    after
      Process.delete(@dirty_flag)
    end
  end

  defp mark_listing_dirty do
    if Process.get(@dirty_flag) == false, do: Process.put(@dirty_flag, true)
    :ok
  end

  defp cas_clear_pointer(post, active_uuid, version) do
    case DBStorage.clear_active_version_if(post.uuid, active_uuid) do
      1 ->
        Logger.info(
          "[Publishing] Clearing stale active_version_uuid for post #{post.uuid}: " <>
            "version #{inspect(active_uuid)} is #{if version, do: version.status, else: "missing"}"
        )

        mark_listing_dirty()

        # The post just went offline on a read: say so in the audit trail.
        ActivityLog.log(%{
          action: "publishing.post.pointer_cleared",
          mode: "auto",
          resource_type: "publishing_post",
          resource_uuid: post.uuid,
          metadata: %{
            "version_uuid" => active_uuid,
            "reason" => if(version, do: "version_#{version.status}", else: "version_missing")
          }
        })

      _ ->
        Logger.debug(
          "[Publishing] Skipped stale-pointer clear for #{post.uuid} — " <>
            "the pointer moved (concurrent publish)"
        )
    end
  end

  defp invalidate_group_listing(%PublishingPost{} = post) do
    case post.group do
      %PublishingGroup{slug: slug} when is_binary(slug) ->
        ListingCache.invalidate(slug)

      _ ->
        case DBStorage.get_post_by_uuid(post.uuid, [:group]) do
          %PublishingPost{group: %PublishingGroup{slug: slug}} when is_binary(slug) ->
            ListingCache.invalidate(slug)

          _ ->
            :ok
        end
    end
  rescue
    _ -> :ok
  end

  defp invalidate_group_listing(_), do: :ok

  defp build_post_context(post) do
    versions = DBStorage.list_versions(post.uuid)
    version_uuids = Enum.map(versions, & &1.uuid)
    contents_by_version = DBStorage.batch_load_contents(version_uuids)
    %{versions: versions, contents_by_version: contents_by_version}
  end

  defp do_fix_stale_post(post, ctx, read_back?) do
    # Trash (soft-delete) empty posts (no content + no featured image in any
    # version) — abandoned drafts. Skip recently created posts so the editor has
    # time to autosave, and skip already-trashed posts so a restore isn't fought
    # in a tight loop. Trash (not hard-delete) keeps it recoverable and logged.
    if empty_post?(ctx) and past_grace_period?(post) and is_nil(post.trashed_at) do
      trash_empty_post(post)
    else
      post = apply_stale_fix(post, build_post_fixes(post, ctx), &DBStorage.update_post/2)

      # Pointer heal is a discrete CAS step (not part of build_post_fixes):
      # it re-reads the post afterwards so the orphan demotion below never
      # runs off a stale pointer — the exact combination that could revert a
      # concurrent publish (clear the fresh pointer, then draft the freshly
      # published version).
      post = fix_active_pointer_cas(post, ctx)

      # Fix version/content-level issues
      demote_orphaned_published_versions(post, ctx)
      fix_multiple_published_versions(post, ctx)

      for version <- ctx.versions do
        fix_stale_version(version)
        contents = Map.get(ctx.contents_by_version, version.uuid, [])
        Enum.each(contents, &fix_stale_content/1)
      end

      if read_back?, do: DBStorage.get_post_by_uuid(post.uuid, [:group]) || post, else: post
    end
  end

  # `fix_stale_post/1` runs on the read path, so two concurrent requests can both
  # decide to trash the same empty post — the loser hits Ecto.StaleEntryError.
  # A read must never 500 over that benign race; the post is trashed either way.
  #
  # Answers the post as it now stands — trashed when the write went through —
  # so a reader of the result (`Posts.read_post_by_uuid/3`) sees it trashed.
  defp trash_empty_post(post) do
    case trash_if_still_empty(post) do
      {:ok, %DateTime{} = trashed_at} ->
        Logger.info("[Publishing] Trashed empty post #{post.uuid} (no content in any version)")
        mark_listing_dirty()

        # Self-healing, not a person's action: AGENTS.md lists it as `auto`.
        ActivityLog.log(%{
          action: "publishing.post.auto_trashed",
          mode: "auto",
          resource_type: "publishing_post",
          resource_uuid: post.uuid,
          metadata: %{"reason" => "empty_post", "group_uuid" => post.group_uuid}
        })

        %{post | trashed_at: trashed_at}

      _kept ->
        post
    end
  rescue
    Ecto.StaleEntryError ->
      Logger.debug("[Publishing] Empty post #{post.uuid} already removed by a concurrent request")

      post
  end

  # The emptiness the caller decided on may be stale: the listing's sweep
  # reads a hundred posts' versions and contents before fixing any of them,
  # and an autosave can land in between. So the decision is taken again on
  # the post row locked (`lock_post_row!/2`, the lock every content save
  # takes) with its versions and contents read under it; a post that has
  # gained content, or was trashed meanwhile, is left alone.
  defp trash_if_still_empty(post) do
    repo = RepoHelper.repo()

    repo.transaction(fn ->
      with %PublishingPost{trashed_at: nil} = locked <- DBStorage.lock_post_row!(repo, post.uuid),
           true <- empty_post?(build_post_context(locked)),
           {:ok, trashed} <- DBStorage.update_post(locked, %{trashed_at: DateTime.utc_now()}) do
        # The same transaction `DBStorage.trash_post/1` runs: a restore must
        # never revive a scheduled release the auto-trash discarded.
        DBStorage.clear_pending_releases!(repo, post.uuid)
        trashed.trashed_at
      else
        {:error, reason} -> repo.rollback(reason)
        _still_in_use -> :kept
      end
    end)
  end

  defp empty_post?(ctx) do
    ctx.versions == [] or Enum.all?(ctx.versions, &version_empty?(ctx, &1))
  end

  defp version_empty?(ctx, version) do
    not version_holds_media?(version) and version_contents_empty?(ctx, version)
  end

  # A version whose only payload is media (no title/body) still holds user
  # content — it must NOT count as empty, or the auto-trash would discard the
  # image or the audio file. Blank normalizes to absent here, as every
  # reader agrees.
  defp version_holds_media?(version) do
    data = version.data || %{}
    present?(data["featured_image_uuid"]) or present?(data["audio_uuid"])
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp version_contents_empty?(ctx, version) do
    contents = Map.get(ctx.contents_by_version, version.uuid, [])
    contents == [] or Enum.all?(contents, &content_empty?/1)
  end

  # A language row whose only payload is an image is content too: its own
  # featured image (issue #74), the legacy V1 per-language image the mapper
  # still serves, and the OG image override — FileReferences protects all
  # three from orphan deletion, so the auto-trash must not discard them.
  defp content_empty?(c) do
    (c.content || "") == "" and (c.title || "") in ["", Constants.default_title()] and
      PublishingContent.get_featured_image_override(c) == nil and
      not content_holds_media?(c)
  end

  defp content_holds_media?(c) do
    data = c.data || %{}

    og =
      case Map.get(data, "og") do
        %{} = og -> og
        _ -> %{}
      end

    present?(data["featured_image_uuid"]) or present?(data["featured_image_id"]) or
      present?(og["image_uuid"])
  end

  defp past_grace_period?(post) do
    case post.inserted_at do
      nil -> true
      inserted_at -> DateTime.diff(DateTime.utc_now(), inserted_at) >= @grace_period_seconds
    end
  end

  defp build_post_fixes(post, ctx) do
    %{}
    |> maybe_fix_post_mode(post)
    |> maybe_fix_post_slug(post, ctx)
    |> maybe_fix_post_timestamp(post)
  end

  defp maybe_fix_post_mode(attrs, post) do
    fixed_mode = resolve_post_mode(post)
    if fixed_mode != post.mode, do: Map.put(attrs, :mode, fixed_mode), else: attrs
  end

  defp resolve_post_mode(post) do
    group = if post.group, do: post.group, else: DBStorage.get_group(post.group_uuid)
    fallback_mode = if post.mode in @valid_group_modes, do: post.mode, else: @default_group_mode

    if group && group.mode in @valid_group_modes do
      group.mode
    else
      fallback_mode
    end
  end

  defp maybe_fix_post_slug(attrs, post, ctx) do
    effective_mode = attrs[:mode] || post.mode

    needs_slug =
      effective_mode == "slug" and (is_nil(post.slug) or post.slug == "")

    if needs_slug do
      generate_and_assign_slug(attrs, post, ctx)
    else
      attrs
    end
  end

  # Builds a candidate slug for the post. The probe is a happy-path
  # optimisation — most stale-fixer runs land on a free slug. The
  # `(group_uuid, slug)` UNIQUE INDEX backs the operation: a concurrent
  # fixer that wins the race causes the eventual `update_post` call to
  # return `{:error, %Ecto.Changeset{}}` with a `:slug` unique error,
  # and `apply_stale_fix/3` retries once with the deterministic
  # `post_uuid` suffix appended (PR #9 follow-up — Pincer review).
  defp ensure_unique_slug(group_uuid, slug, post_uuid) do
    conflict =
      from(p in PublishingPost,
        where: p.group_uuid == ^group_uuid and p.slug == ^slug and p.uuid != ^post_uuid,
        select: p.uuid,
        limit: 1
      )
      |> PhoenixKit.RepoHelper.repo().one()

    if conflict do
      slug_with_post_suffix(slug, post_uuid)
    else
      slug
    end
  end

  defp slug_with_post_suffix(slug, post_uuid) do
    suffix = String.slice(post_uuid || "", 0, 8)
    "#{slug}-#{suffix}"
  end

  defp generate_and_assign_slug(attrs, post, ctx) do
    base_slug = generate_slug_for_post(post, ctx)

    if base_slug != "" do
      slug = ensure_unique_slug(post.group_uuid, base_slug, post.uuid)

      Logger.info(
        "[Publishing] Generating slug for post #{post.uuid}: #{inspect(slug)} (mode changed to slug)"
      )

      Map.put(attrs, :slug, slug)
    else
      Logger.warning(
        "[Publishing] Failed to generate slug for post #{post.uuid} — post will be unreachable in slug mode"
      )

      attrs
    end
  end

  defp generate_slug_for_post(post, ctx) do
    title = extract_primary_title(ctx)
    base = pick_slug_base(title, post)

    base
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, "-")
    |> String.trim("-")
  end

  defp extract_primary_title(ctx) do
    primary_lang = LanguageHelpers.get_primary_language()

    with [_ | _] <- ctx.versions,
         latest <- List.last(ctx.versions),
         contents <- Map.get(ctx.contents_by_version, latest.uuid, []),
         %{title: title} <- Enum.find(contents, &(&1.language == primary_lang)) do
      title
    else
      _ -> nil
    end
  end

  defp pick_slug_base(title, post)
       when is_binary(title) and title != "" do
    if title == Constants.default_title(), do: slug_fallback(post), else: title
  end

  defp pick_slug_base(_title, post), do: slug_fallback(post)

  defp slug_fallback(%{post_date: post_date}) when not is_nil(post_date) do
    Date.to_iso8601(post_date)
  end

  defp slug_fallback(post) do
    "post-#{String.slice(post.uuid || "", 0, 8)}"
  end

  defp maybe_fix_post_timestamp(attrs, post) do
    if (attrs[:mode] || post.mode) == "timestamp" do
      fill_missing_timestamp(attrs, post)
    else
      attrs
    end
  end

  # On the site's wall clock, as creation stamps a timestamp post
  # (`Constants.to_site_wall/2`): on UTC the post's URL date and release time
  # were off by the site's offset.
  defp fill_missing_timestamp(attrs, post) do
    now = Constants.to_site_wall(DateTime.utc_now())
    attrs = maybe_set_date(attrs, post.post_date, now)
    maybe_set_time(attrs, post.post_time, now)
  end

  defp maybe_set_date(attrs, nil, now), do: Map.put(attrs, :post_date, DateTime.to_date(now))
  defp maybe_set_date(attrs, _date, _now), do: attrs

  defp maybe_set_time(attrs, nil, now),
    do: Map.put(attrs, :post_time, Time.new!(now.hour, now.minute, 0))

  defp maybe_set_time(attrs, _time, _now), do: attrs

  # If active_version_uuid points to a non-existent or non-published version, clear it
  defp fix_active_pointer_cas(%{active_version_uuid: nil} = post, _ctx), do: post

  defp fix_active_pointer_cas(post, ctx) do
    active_uuid = post.active_version_uuid
    version = Enum.find(ctx.versions, &(&1.uuid == active_uuid))

    if is_nil(version) or not Constants.published?(version.status) do
      # Compare-and-swap: clear only while the row STILL points at the
      # version this snapshot judged stale. The fixer runs lockless on the
      # read path — a publish committing between our post read and here
      # moved the pointer to a fresh version, and an unconditional write
      # reverted that publish.
      cas_clear_pointer(post, active_uuid, version)

      # Fresh re-read so downstream fixers (orphan demotion) never decide
      # off the stale pointer.
      DBStorage.get_post_by_uuid(post.uuid, [:group]) || post
    else
      post
    end
  end

  @doc false
  # Exposed (with @doc false) for the slug-conflict-retry test. Production
  # callers always go through `fix_stale_post/1` / `fix_stale_group/1`.
  @spec apply_stale_fix(struct(), map(), (struct(), map() -> {:ok, struct()} | {:error, term()})) ::
          struct()
  def apply_stale_fix(record, attrs, update_fn \\ &DBStorage.update_post/2)

  def apply_stale_fix(record, attrs, _update_fn) when attrs == %{}, do: record

  def apply_stale_fix(record, attrs, update_fn) do
    identifier = Map.get(record, :uuid) || Map.get(record, :slug) || "unknown"

    Logger.info(
      "[Publishing] Fixing stale values for #{record.__struct__} #{identifier}: #{inspect(attrs)}"
    )

    case update_fn.(record, attrs) do
      {:ok, updated} ->
        mark_listing_dirty()
        updated

      {:error, %Ecto.Changeset{} = cs} ->
        case retry_on_slug_conflict(record, attrs, cs, update_fn) do
          {:ok, updated} ->
            mark_listing_dirty()
            updated

          {:error, reason} ->
            warn_stale_fix_failed(identifier, reason)
            record
        end

      {:error, reason} ->
        warn_stale_fix_failed(identifier, reason)
        record
    end
  end

  defp warn_stale_fix_failed(identifier, reason) do
    Logger.warning(
      "[Publishing] Failed to fix stale values for #{identifier}: #{inspect(reason)}"
    )
  end

  # Recovery for the rare race where a concurrent stale-fixer pass committed
  # the same slug between our `ensure_unique_slug/3` probe and the eventual
  # `update_post`. The DB unique index (`idx_publishing_posts_group_slug`)
  # rejects the second writer; we suffix with the deterministic
  # `post_uuid[0..8]` and retry once. Any other constraint failure (or a
  # second slug collision after the suffix — practically impossible with a
  # UUIDv7 prefix) propagates the error so the stale fixer logs and skips.
  defp retry_on_slug_conflict(record, attrs, cs, update_fn) do
    cond do
      not slug_conflict?(cs) ->
        {:error, cs}

      not Map.has_key?(attrs, :slug) ->
        {:error, cs}

      not is_binary(Map.get(record, :uuid)) ->
        {:error, cs}

      true ->
        retry_attrs = Map.put(attrs, :slug, slug_with_post_suffix(attrs.slug, record.uuid))
        update_fn.(record, retry_attrs)
    end
  end

  # PublishingPost's unique_constraint is declared on [:group_uuid, :slug]
  # which puts the error on the FIRST key (`:group_uuid`). Look at both
  # plus match the constraint name so we don't confuse a real
  # foreign-key error on group_uuid with the slug-uniqueness path.
  defp slug_conflict?(%Ecto.Changeset{errors: errors}) do
    Enum.any?([:slug, :group_uuid], fn key ->
      case Keyword.get(errors, key) do
        {_msg, opts} ->
          Keyword.get(opts, :constraint) == :unique and
            Keyword.get(opts, :constraint_name) == "idx_publishing_posts_group_slug"

        _ ->
          false
      end
    end)
  end

  defp maybe_update(data, key, old_val, new_val) do
    if old_val != new_val, do: Map.put(data, key, new_val), else: data
  end

  @doc """
  Fixes stale values across all groups, posts, versions, and content.
  Also reconciles active_version_uuid consistency and ensures single published version.
  Callable via internal API or IEx.

  Reads each group's posts in keyset pages of 200 so the BEAM doesn't have
  to hold every post in memory at once for large catalogues. Group fix-up still loads the group
  list eagerly because the count is bounded by the number of CMS sections
  (typically <100), and `fix_stale_group/1` mutates rows that the post
  pass also reads.
  """
  @spec fix_all_stale_values() :: :ok
  def fix_all_stale_values do
    # Scan ALL groups (including trashed) — pass nil to skip status filter
    groups = DBStorage.list_groups(nil)
    Enum.each(groups, &fix_stale_group/1)

    Enum.each(groups, &fix_group_posts(&1.slug, nil))

    :ok
  end

  @fix_batch_size 200

  # Keyset pages of the group's posts, each post fixed on its own. A `Repo.stream/2` would
  # need a transaction around the whole pass (Ecto refuses to reduce one outside), which
  # would hold every fixed row's lock until the last post of the last group.
  defp fix_group_posts(group_slug, after_uuid) do
    case DBStorage.list_posts_batch(group_slug, after_uuid, @fix_batch_size) do
      [] ->
        :ok

      posts ->
        Enum.each(posts, &fix_stale_post/1)

        if length(posts) == @fix_batch_size,
          do: fix_group_posts(group_slug, List.last(posts).uuid),
          else: :ok
    end
  end

  @spec fix_stale_version(PhoenixKit.Modules.Publishing.PublishingVersion.t()) ::
          {:ok, PhoenixKit.Modules.Publishing.PublishingVersion.t()}
          | {:error, Ecto.Changeset.t()}
          | nil
  def fix_stale_version(version) do
    if version.status not in @valid_version_statuses do
      Logger.info(
        "[Publishing] Fixing stale version #{version.uuid}: status #{inspect(version.status)} → \"draft\""
      )

      case DBStorage.update_version(version, %{status: "draft"}) do
        {:ok, _} = ok ->
          mark_listing_dirty()
          ok

        other ->
          other
      end
    end
  end

  @spec fix_stale_content(PublishingContent.t()) ::
          :ok | nil | {:ok, PublishingContent.t()} | {:error, Ecto.Changeset.t()}
  def fix_stale_content(content) do
    case normalize_content_language(content) do
      {:deleted, _target_language} ->
        :ok

      {:ok, normalized_content} ->
        apply_content_fixes(normalized_content)

      :unchanged ->
        apply_content_fixes(content)
    end
  end

  defp apply_content_fixes(content) do
    attrs =
      %{}
      |> maybe_fix_content_status(content)
      |> maybe_fix_blank_content_language(content)

    if attrs != %{} do
      Logger.info(
        "[Publishing] Fixing stale content #{content.uuid} (#{content.language}): #{inspect(attrs)}"
      )

      case DBStorage.update_content(content, attrs) do
        {:ok, _} = ok ->
          mark_listing_dirty()
          ok

        other ->
          other
      end
    end
  end

  defp maybe_fix_content_status(attrs, content) do
    if content.status in @valid_version_statuses,
      do: attrs,
      else: Map.put(attrs, :status, "draft")
  end

  defp maybe_fix_blank_content_language(attrs, content) do
    if is_binary(content.language) and content.language != "" do
      attrs
    else
      Map.put(attrs, :language, LanguageHelpers.get_primary_language())
    end
  end

  defp normalize_content_language(%PublishingContent{} = content) do
    target_language = normalized_content_language(content.language)

    if target_language in [nil, "", content.language] do
      :unchanged
    else
      content.version_uuid
      |> DBStorage.get_content(target_language)
      |> heal_content_language(content, target_language)
    end
  end

  defp heal_content_language(nil, content, target_language),
    do: rename_content_language(content, target_language)

  # A concurrent heal already renamed THIS row: the lookup finds the row itself,
  # and merging it into itself would delete it.
  defp heal_content_language(%PublishingContent{uuid: uuid}, %{uuid: uuid}, _target_language),
    do: :unchanged

  defp heal_content_language(target, content, target_language) do
    case merge_duplicate_language_content(target, content) do
      {:ok, _} -> {:deleted, target_language}
      {:error, _reason} -> :unchanged
    end
  end

  defp rename_content_language(content, target_language) do
    Logger.info(
      "[Publishing] Normalizing legacy content language #{content.uuid}: " <>
        "#{inspect(content.language)} → #{inspect(target_language)}"
    )

    case DBStorage.update_content(content, %{language: target_language}) do
      {:ok, updated} ->
        mark_listing_dirty()

        ActivityLog.log(%{
          action: "publishing.content.language_normalized",
          mode: "auto",
          resource_type: "publishing_content",
          resource_uuid: updated.uuid,
          metadata: %{
            "from_language" => content.language,
            "to_language" => target_language,
            "version_uuid" => content.version_uuid
          }
        })

        {:ok, updated}

      {:error, reason} ->
        Logger.warning(
          "[Publishing] Failed to normalize content language for #{content.uuid}: #{inspect(reason)}"
        )

        :unchanged
    end
  end

  defp normalized_content_language(language) when is_binary(language) and language != "" do
    enabled_languages = LanguageHelpers.enabled_language_codes()

    cond do
      not base_language_code?(language) ->
        language

      language in enabled_languages ->
        language

      target =
          LanguageHelpers.resolve_dialect_for_base(language, enabled_languages,
            prefer: LanguageHelpers.get_primary_language(),
            exclude: language
          ) ->
        target

      true ->
        language
    end
  end

  defp normalized_content_language(_), do: nil

  defp base_language_code?(language), do: LanguageHelpers.base_language_code?(language)

  defp merge_duplicate_language_content(target, legacy) do
    attrs = build_duplicate_content_merge_attrs(target, legacy)
    repo = RepoHelper.repo()

    result =
      repo.transaction(fn ->
        with :ok <- apply_merge_attrs(target, attrs),
             :ok <- delete_legacy_content(repo, legacy) do
          :ok
        else
          {:error, reason} -> repo.rollback(reason)
        end
      end)

    case result do
      {:ok, :ok} ->
        mark_listing_dirty()

        Logger.info(
          "[Publishing] Merged duplicate legacy content #{legacy.uuid} into #{target.uuid}"
        )

        ActivityLog.log(%{
          action: "publishing.content.merged",
          mode: "auto",
          resource_type: "publishing_content",
          resource_uuid: target.uuid,
          metadata: %{
            "merged_from_uuid" => legacy.uuid,
            "from_language" => legacy.language,
            "to_language" => target.language,
            "version_uuid" => target.version_uuid,
            # True when a divergent non-blank legacy body lost to the target's
            # — its text is stashed in the merged row's data["_stale_fixer"].
            "discarded_body" =>
              not blank_string?(target.content) and not blank_string?(legacy.content) and
                target.content != legacy.content
          }
        })

        {:ok, target}

      {:error, reason} = error ->
        Logger.warning(
          "[Publishing] Failed to merge duplicate legacy content #{legacy.uuid} into #{target.uuid}: #{inspect(reason)}"
        )

        error
    end
  end

  defp apply_merge_attrs(_target, attrs) when map_size(attrs) == 0, do: :ok

  defp apply_merge_attrs(target, attrs) do
    case DBStorage.update_content(target, attrs) do
      {:ok, _} -> :ok
      {:error, _reason} = error -> error
    end
  end

  # Deletes the legacy row only while it still holds the legacy language: a parallel heal
  # that already renamed, merged or deleted it leaves nothing to delete, and the merge rolls
  # back instead of removing a row it no longer describes (or raising on a vanished one).
  defp delete_legacy_content(repo, legacy) do
    query =
      from(c in PublishingContent,
        where: c.uuid == ^legacy.uuid and c.language == ^legacy.language
      )

    case repo.delete_all(query) do
      {1, _} -> :ok
      {_count, _} -> {:error, :not_found}
    end
  end

  # A discarded body is capped so a huge markdown blob doesn't bloat every
  # merged row's JSONB — the stash is recovery insurance, not a mirror.
  @discarded_body_cap 100_000

  defp build_duplicate_content_merge_attrs(target, legacy) do
    target_data = row_data(target)

    merged_data =
      target_data
      |> merge_content_data(row_data(legacy), target.url_slug, legacy.url_slug)
      |> maybe_stash_discarded_body(target, legacy)

    %{}
    |> maybe_take_legacy_title(target, legacy)
    |> maybe_take_legacy_body(target, legacy)
    |> maybe_take_legacy_url_slug(target, legacy)
    |> maybe_take_legacy_status(target, legacy)
    |> maybe_put_merged_data(target_data, merged_data)
  end

  # The schema types `data` as a map, but a NULL JSONB column loads as nil.
  defp row_data(row), do: Map.get(row, :data) || %{}

  # Target-wins is the right convergence rule (the target is the canonical
  # dialect row), but silently DELETING a divergent non-blank legacy body is
  # unrecoverable — there is no UI path back and the activity row carries
  # uuids, not text. Stash it under a reserved key the mappers never read,
  # so support can recover it. Public rendering is unaffected. The key is in
  # Posts' @content_only_data_keys whitelist so an edit can't wipe it, and
  # the stash is a LIST so a second heal can't overwrite the first.
  defp maybe_stash_discarded_body(merged_data, target, legacy) do
    # Union BOTH rows' prior stash lists — merge_content_data lets the
    # target's data win wholesale, which silently dropped a previously
    # healed legacy row's own discarded-body list with the deleted row.
    target_prior = get_in(merged_data, ["_stale_fixer", "discarded"]) || []
    legacy_prior = get_in(legacy.data || %{}, ["_stale_fixer", "discarded"]) || []
    prior = target_prior ++ (legacy_prior -- target_prior)

    entries =
      if not blank_string?(target.content) and not blank_string?(legacy.content) and
           target.content != legacy.content do
        entry = %{
          "discarded_content" => String.slice(legacy.content, 0, @discarded_body_cap),
          "from_uuid" => legacy.uuid,
          "from_language" => legacy.language
        }

        [entry | prior]
      else
        prior
      end

    if entries == [] do
      merged_data
    else
      Map.put(merged_data, "_stale_fixer", %{"discarded" => entries})
    end
  end

  defp maybe_take_legacy_title(attrs, target, legacy) do
    if weak_title?(target.title) and strong_title?(legacy.title) do
      Map.put(attrs, :title, legacy.title)
    else
      attrs
    end
  end

  defp maybe_take_legacy_body(attrs, target, legacy) do
    if blank_string?(target.content) and not blank_string?(legacy.content) do
      Map.put(attrs, :content, legacy.content)
    else
      attrs
    end
  end

  defp maybe_take_legacy_url_slug(attrs, target, legacy) do
    if blank_string?(target.url_slug) and not blank_string?(legacy.url_slug) do
      Map.put(attrs, :url_slug, legacy.url_slug)
    else
      attrs
    end
  end

  defp maybe_take_legacy_status(attrs, target, legacy) do
    if target.status not in @valid_version_statuses and legacy.status in @valid_version_statuses do
      Map.put(attrs, :status, legacy.status)
    else
      attrs
    end
  end

  defp maybe_put_merged_data(attrs, current_data, merged_data) do
    if merged_data != current_data do
      Map.put(attrs, :data, merged_data)
    else
      attrs
    end
  end

  defp merge_content_data(target_data, legacy_data, target_url_slug, legacy_url_slug) do
    merged_previous_slugs =
      [
        Map.get(target_data, "previous_url_slugs", []),
        Map.get(legacy_data, "previous_url_slugs", [])
      ]
      |> List.flatten()
      |> then(fn slugs ->
        if blank_string?(target_url_slug) or blank_string?(legacy_url_slug) or
             target_url_slug == legacy_url_slug do
          slugs
        else
          [legacy_url_slug | slugs]
        end
      end)
      |> Enum.reject(&blank_string?/1)
      |> Enum.uniq()

    Map.merge(legacy_data, target_data)
    |> Map.put("previous_url_slugs", merged_previous_slugs)
  end

  defp weak_title?(title), do: blank_string?(title) or title == Constants.default_title()

  defp strong_title?(title),
    do: is_binary(title) and title != "" and title != Constants.default_title()

  defp blank_string?(value), do: value in [nil, ""]

  @doc """
  Ensures only one version is published per post.

  If multiple versions have status "published", keeps the one the post points
  at (`active_version_uuid`, the one readers are served), else the highest
  version number, and archives the rest.
  """
  @spec fix_multiple_published_versions(PublishingPost.t()) ::
          {:ok, term()} | {:error, term()} | nil
  def fix_multiple_published_versions(%PublishingPost{} = post) do
    ctx = build_post_context(post)
    fix_multiple_published_versions(post, ctx)
  end

  # M4 heal: a save can no longer mark a version "published" without
  # publish_version atomically activating it, but a legacy or interrupted publish
  # can leave a version with status "published" while the post has NO active
  # version — the admin list shows it published while the public page 404s.
  # Demote those orphans back to draft so the two views agree.
  defp demote_orphaned_published_versions(%{active_version_uuid: nil} = post, ctx) do
    orphans = Enum.filter(ctx.versions, &Constants.published?(&1.status))

    for v <- orphans do
      # Compare-and-set: the demotion only lands while the post STILL has no
      # active version and the row is STILL published — a publish that
      # committed between the read above and this write keeps its version.
      case DBStorage.demote_version_if_orphaned(v.uuid, post.uuid) do
        1 ->
          Logger.info(
            "[Publishing] Demoting orphaned published v#{v.version_number} of post " <>
              "#{post.uuid} to draft (post has no active version)"
          )

          DBStorage.update_content_status(v.uuid, "draft")
          mark_listing_dirty()

          ActivityLog.log(%{
            action: "publishing.version.orphan_demoted",
            mode: "auto",
            resource_type: "publishing_version",
            resource_uuid: v.uuid,
            metadata: %{"post_uuid" => post.uuid, "version_number" => v.version_number}
          })

        _ ->
          :ok
      end
    end
  end

  defp demote_orphaned_published_versions(_post, _ctx), do: :ok

  # Runs under the post row lock on versions read inside it, with the locked
  # row's pointer. Keeps the version the post points at — the one the public
  # serves — and archives the rest; the highest number only when the pointer
  # names none of them. Keeping the highest regardless archived the live v2
  # beside a stray published v3, and the next read cleared the now-stale
  # pointer and demoted v3: two reads took the post down.
  defp archive_extra_published(post, versions, active_uuid) do
    case Enum.filter(versions, &Constants.published?(&1.status)) do
      [_, _ | _] = fresh ->
        by_number = Enum.sort_by(fresh, & &1.version_number, :desc)
        keep = Enum.find(by_number, &(&1.uuid == active_uuid)) || hd(by_number)
        demote = Enum.reject(by_number, &(&1.uuid == keep.uuid))

        Logger.info(
          "[Publishing] Post #{post.uuid} has #{length(fresh)} published versions, " <>
            "keeping v#{keep.version_number}, archiving #{length(demote)} others"
        )

        for v <- demote do
          DBStorage.update_version(v, %{status: "archived"})
          DBStorage.update_content_status(v.uuid, "archived")
          mark_listing_dirty()

          ActivityLog.log(%{
            action: "publishing.version.duplicate_archived",
            mode: "auto",
            resource_type: "publishing_version",
            resource_uuid: v.uuid,
            metadata: %{
              "post_uuid" => post.uuid,
              "version_number" => v.version_number,
              "kept_version_number" => keep.version_number
            }
          })
        end

      _ ->
        :ok
    end
  end

  defp fix_multiple_published_versions(post, ctx) do
    published = Enum.filter(ctx.versions, &Constants.published?(&1.status))

    if length(published) > 1 do
      # Decide and write under the post's row lock — the one the publish
      # machinery takes — on versions re-read inside it, so a publish landing
      # between the snapshot above and this write is not archived by it.
      repo = RepoHelper.repo()

      repo.transaction(fn ->
        locked = DBStorage.lock_post_row!(repo, post.uuid) || post

        archive_extra_published(
          post,
          DBStorage.list_versions(post.uuid),
          locked.active_version_uuid
        )
      end)
    end
  end

  # Reconciles active_version_uuid consistency for a post.
  #
  # If active_version_uuid points to a non-existent or non-published version,
  # clears it. Also ensures non-published versions don't have "published" content.
  @spec reconcile_post_status(PublishingPost.t()) :: [any()]
  def reconcile_post_status(%PublishingPost{} = post) do
    # Re-read to get current state after individual fixes
    post = DBStorage.get_post_by_uuid(post.uuid) || post
    versions = DBStorage.list_versions(post.uuid)

    reconcile_active_version(post, versions)
    reconcile_trashed_post(post, versions)
    demote_non_published_version_content(versions)
  end

  defp reconcile_active_version(%{active_version_uuid: nil}, _versions), do: :ok

  defp reconcile_active_version(post, versions) do
    active_version = Enum.find(versions, &(&1.uuid == post.active_version_uuid))

    if is_nil(active_version) or not Constants.published?(active_version.status) do
      # Compare-and-swap, as `fix_active_pointer_cas` does: an unconditional
      # clear read from this possibly-stale snapshot could wipe a pointer a
      # concurrent publish just set.
      cas_clear_pointer(post, post.active_version_uuid, active_version)
    end
  end

  defp reconcile_trashed_post(%{trashed_at: nil}, _versions), do: :ok

  defp reconcile_trashed_post(post, versions) do
    published_versions = Enum.filter(versions, &Constants.published?(&1.status))

    if published_versions != [] do
      Logger.info(
        "[Publishing] Reconcile: post #{post.uuid} is trashed but has #{length(published_versions)} published versions, archiving"
      )

      for v <- published_versions do
        DBStorage.update_version(v, %{status: "archived"})
        demote_published_content(v.uuid)
        mark_listing_dirty()
      end
    end
  end

  defp demote_non_published_version_content(versions) do
    non_published_versions = Enum.reject(versions, &Constants.published?(&1.status))

    for v <- non_published_versions do
      demote_published_content(v.uuid)
    end
  end

  # Demotes any "published" content rows to "draft" within a version.
  # Leaves "draft" and "archived" content untouched.
  defp demote_published_content(version_uuid) do
    contents = DBStorage.list_contents(version_uuid)
    published = Enum.filter(contents, &Constants.published?(&1.status))

    if published != [] do
      Logger.info(
        "[Publishing] Demoting #{length(published)} published content row(s) to \"draft\" in version #{version_uuid}"
      )

      for content <- published do
        DBStorage.update_content(content, %{status: "draft"})
        mark_listing_dirty()
      end
    end
  end

  # Returns the default item names for a given type.
  defp default_item_names(type) do
    Map.get(@type_item_names, type, {@default_item_singular, @default_item_plural})
  end
end
