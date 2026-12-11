defmodule PhoenixKit.Modules.Publishing.PubSub do
  @moduledoc """
  PubSub integration for real-time publishing updates.

  Provides broadcasting and subscription for post changes,
  enabling live updates across all connected admin clients.

  ## Features

  - Post lifecycle events (create, update, delete, status change)
  - Field saves between the editors of one post (`post_fields_topic/1`);
    the body is shared through a live-editing room (`Publishing.Collab`)
  """

  alias PhoenixKit.PubSub.Manager

  @topic_prefix "publishing"
  @topic_groups "publishing:groups"

  @typep broadcast_result :: :ok | {:error, term()}
  @typep subscription_result :: :ok | {:error, term()}

  # ============================================================================
  # Post Identifier Resolution
  # ============================================================================

  @doc """
  Returns the broadcast identifier for a post.

  Always uses uuid — it's present on every post regardless of mode.
  """
  @spec broadcast_id(map()) :: String.t() | nil
  def broadcast_id(post) do
    post[:uuid]
  end

  # ============================================================================
  # Group-Level Updates (group creation/deletion)
  # ============================================================================

  @doc """
  Returns the topic for global group updates (create, delete).
  """
  @spec groups_topic() :: String.t()
  def groups_topic, do: @topic_groups

  @doc """
  Subscribes the current process to group updates (creation/deletion).
  """
  @spec subscribe_to_groups() :: subscription_result
  def subscribe_to_groups do
    Manager.subscribe(groups_topic())
  end

  @doc """
  Unsubscribes the current process from group updates.
  """
  @spec unsubscribe_from_groups() :: :ok
  def unsubscribe_from_groups do
    Manager.unsubscribe(groups_topic())
  end

  @doc """
  Broadcasts a group created event with a minimal payload (uuid + slug).

  Every receiver reloads the groups from the DB; the name, description
  and settings never need to cross PubSub. See `broadcast_post_created/2`.
  """
  @spec broadcast_group_created(map()) :: broadcast_result
  def broadcast_group_created(group) do
    Manager.broadcast(groups_topic(), {:group_created, minimal_payload(group)})
  end

  @doc """
  Broadcasts a group deleted event.
  """
  @spec broadcast_group_deleted(String.t()) :: broadcast_result
  def broadcast_group_deleted(group_slug) do
    Manager.broadcast(groups_topic(), {:group_deleted, group_slug})
  end

  @doc """
  Broadcasts a group updated event with a minimal payload (uuid + slug).
  """
  @spec broadcast_group_updated(map()) :: broadcast_result
  def broadcast_group_updated(group) do
    Manager.broadcast(groups_topic(), {:group_updated, minimal_payload(group)})
  end

  # ============================================================================
  # Category Tree Updates (one topic per group)
  # ============================================================================

  @doc """
  Returns the topic for a group's category tree.
  """
  @spec categories_topic(String.t()) :: String.t()
  def categories_topic(group_slug) do
    "#{@topic_prefix}:#{group_slug}:categories"
  end

  @doc """
  Subscribes the current process to `{:categories_changed, group_slug}`.
  """
  @spec subscribe_to_categories(String.t()) :: subscription_result
  def subscribe_to_categories(group_slug) do
    Manager.subscribe(categories_topic(group_slug))
  end

  @doc """
  Unsubscribes the current process from a group's category tree updates.
  """
  @spec unsubscribe_from_categories(String.t()) :: :ok
  def unsubscribe_from_categories(group_slug) do
    Manager.unsubscribe(categories_topic(group_slug))
  end

  @doc """
  Broadcasts that a group's category tree changed (create, update, delete,
  reorder, move). The payload is only the group slug: receivers reload the
  tree, which is one query, and a per-row payload would have to describe a
  re-parent, a renumbering and a delete-with-lifted-children alike.
  """
  @spec broadcast_categories_changed(String.t()) :: broadcast_result
  def broadcast_categories_changed(group_slug) do
    Manager.broadcast(categories_topic(group_slug), {:categories_changed, group_slug})
  end

  # ============================================================================
  # Post List Updates (simple refresh)
  # ============================================================================

  @doc """
  Returns the topic for a specific group's posts.
  """
  @spec posts_topic(String.t()) :: String.t()
  def posts_topic(group_slug) do
    "#{@topic_prefix}:#{group_slug}:posts"
  end

  @doc """
  Subscribes the current process to post updates for a group.
  """
  @spec subscribe_to_posts(String.t()) :: subscription_result
  def subscribe_to_posts(group_slug) do
    Manager.subscribe(posts_topic(group_slug))
  end

  @doc """
  Unsubscribes the current process from post updates for a group.
  """
  @spec unsubscribe_from_posts(String.t()) :: :ok
  def unsubscribe_from_posts(group_slug) do
    Manager.unsubscribe(posts_topic(group_slug))
  end

  @doc """
  Broadcasts a post created event with a minimal payload (uuid + slug).

  Receivers only need the identifier to refresh their views — sending the
  full post map risks leaking title/body/metadata into pubsub trace logs.
  """
  @spec broadcast_post_created(String.t(), map()) :: broadcast_result
  def broadcast_post_created(group_slug, post) do
    Manager.broadcast(posts_topic(group_slug), {:post_created, minimal_payload(post)})
  end

  @doc """
  Broadcasts a post updated event with a minimal payload (uuid + slug).

  See `broadcast_post_created/2` for rationale on the trimmed payload.
  """
  @spec broadcast_post_updated(String.t(), map()) :: broadcast_result
  def broadcast_post_updated(group_slug, post) do
    Manager.broadcast(posts_topic(group_slug), {:post_updated, minimal_payload(post)})
  end

  # Strips a post or group map to the only fields receivers actually use, so
  # broadcasts don't leak title/body/settings into PubSub traces. Accepts
  # atom or string keys (group maps are string-keyed).
  defp minimal_payload(record) when is_map(record) do
    %{uuid: record[:uuid] || record["uuid"], slug: record[:slug] || record["slug"]}
  end

  defp minimal_payload(other), do: other

  @doc """
  Broadcasts a post deleted event.
  """
  @spec broadcast_post_deleted(String.t(), String.t()) :: broadcast_result
  def broadcast_post_deleted(group_slug, post_identifier) do
    Manager.broadcast(posts_topic(group_slug), {:post_deleted, post_identifier})
  end

  @doc """
  Broadcasts a post status changed event with a minimal payload (uuid + slug).

  Receivers refresh the post by slug/uuid; the full record never crosses
  PubSub. See `broadcast_post_created/2` for the trust rationale.
  """
  @spec broadcast_post_status_changed(String.t(), map()) :: broadcast_result
  def broadcast_post_status_changed(group_slug, post) do
    Manager.broadcast(posts_topic(group_slug), {:post_status_changed, minimal_payload(post)})
  end

  @doc """
  Broadcasts that a new version was created for a post.

  Payload is trimmed to `%{uuid:, slug:}` — receivers re-fetch the post
  to get the new `available_versions`/`version_statuses`/etc.
  """
  @spec broadcast_version_created(String.t(), map()) :: broadcast_result
  def broadcast_version_created(group_slug, post) do
    Manager.broadcast(posts_topic(group_slug), {:version_created, minimal_payload(post)})
  end

  @doc """
  Broadcasts that the live version changed for a post.
  """
  @spec broadcast_version_live_changed(String.t(), String.t(), pos_integer() | nil) ::
          broadcast_result
  def broadcast_version_live_changed(group_slug, post_identifier, version) do
    Manager.broadcast(posts_topic(group_slug), {:version_live_changed, post_identifier, version})
  end

  @doc """
  Broadcasts that a version was deleted from a post.
  """
  @spec broadcast_version_deleted(String.t(), String.t(), pos_integer()) :: broadcast_result
  def broadcast_version_deleted(group_slug, post_identifier, version) do
    Manager.broadcast(posts_topic(group_slug), {:version_deleted, post_identifier, version})
  end

  # ============================================================================
  # Post-Level Updates (version and translation changes)
  # ============================================================================

  @doc """
  Returns the topic for a specific post's version updates.
  This allows editors to receive notifications when versions are created/deleted.
  """
  @spec post_versions_topic(String.t(), String.t()) :: String.t()
  def post_versions_topic(group_slug, post_slug) do
    "#{@topic_prefix}:#{group_slug}:post:#{post_slug}:versions"
  end

  @doc """
  Subscribes to version updates for a specific post.
  """
  @spec subscribe_to_post_versions(String.t(), String.t()) :: subscription_result
  def subscribe_to_post_versions(group_slug, post_slug) do
    Manager.subscribe(post_versions_topic(group_slug, post_slug))
  end

  @doc """
  Unsubscribes from version updates for a specific post.
  """
  @spec unsubscribe_from_post_versions(String.t(), String.t()) :: :ok
  def unsubscribe_from_post_versions(group_slug, post_slug) do
    Manager.unsubscribe(post_versions_topic(group_slug, post_slug))
  end

  @doc """
  Broadcasts that a new version was created for a post (to post-level topic).
  """
  @spec broadcast_post_version_created(String.t(), String.t(), map()) :: broadcast_result
  def broadcast_post_version_created(group_slug, post_slug, version_info) do
    Manager.broadcast(
      post_versions_topic(group_slug, post_slug),
      {:post_version_created, group_slug, post_slug, version_info}
    )
  end

  @doc """
  Broadcasts that a version was deleted from a post (to post-level topic).
  """
  @spec broadcast_post_version_deleted(String.t(), String.t(), pos_integer()) :: broadcast_result
  def broadcast_post_version_deleted(group_slug, post_slug, version) do
    Manager.broadcast(
      post_versions_topic(group_slug, post_slug),
      {:post_version_deleted, group_slug, post_slug, version}
    )
  end

  @doc """
  Broadcasts that the live/published version changed (to post-level topic).
  Includes source_id so receivers can ignore their own broadcasts.
  """
  @spec broadcast_post_version_published(
          String.t(),
          String.t(),
          pos_integer() | nil,
          String.t() | nil
        ) :: broadcast_result
  def broadcast_post_version_published(group_slug, post_slug, version, source_id \\ nil) do
    Manager.broadcast(
      post_versions_topic(group_slug, post_slug),
      {:post_version_published, group_slug, post_slug, version, source_id}
    )
  end

  @doc """
  Returns the topic for a specific post's translation updates.
  This allows all editors of different language versions to receive updates
  when new translations are added.
  """
  @spec post_translations_topic(String.t(), String.t()) :: String.t()
  def post_translations_topic(group_slug, post_slug) do
    "#{@topic_prefix}:#{group_slug}:post:#{post_slug}:translations"
  end

  @doc """
  Subscribes to translation updates for a specific post.
  """
  @spec subscribe_to_post_translations(String.t(), String.t()) :: subscription_result
  def subscribe_to_post_translations(group_slug, post_slug) do
    Manager.subscribe(post_translations_topic(group_slug, post_slug))
  end

  @doc """
  Unsubscribes from translation updates for a specific post.
  """
  @spec unsubscribe_from_post_translations(String.t(), String.t()) :: :ok
  def unsubscribe_from_post_translations(group_slug, post_slug) do
    Manager.unsubscribe(post_translations_topic(group_slug, post_slug))
  end

  @doc """
  Broadcasts that a new translation was created for a post.

  `version` (the version-number string the language row was added to, or nil)
  rides the payload so an editor viewing a different version ignores it —
  versions hold independent per-language content. nil keeps the legacy
  version-agnostic behavior.
  """
  @spec broadcast_translation_created(String.t(), String.t(), String.t(), String.t() | nil) ::
          broadcast_result
  def broadcast_translation_created(group_slug, post_slug, language, version \\ nil) do
    Manager.broadcast(
      post_translations_topic(group_slug, post_slug),
      {:translation_created, group_slug, post_slug, language, version}
    )
  end

  @doc """
  Broadcasts that a translation was deleted from a post.

  `version` is the version number as a STRING, matching
  `:translation_created` and the editor's `current_version` scope — an
  integer here never compares equal and the event is silently dropped.
  """
  @spec broadcast_translation_deleted(String.t(), String.t(), String.t(), String.t() | nil) ::
          broadcast_result
  def broadcast_translation_deleted(group_slug, post_slug, language, version \\ nil) do
    # Version-scoped like :translation_created — versionless, every editor
    # tab of the post dropped the language pill even when it was viewing an
    # untouched version.
    Manager.broadcast(
      post_translations_topic(group_slug, post_slug),
      {:translation_deleted, group_slug, post_slug, language, version}
    )
  end

  # ============================================================================
  # Editor field saves (simultaneous editing)
  # ============================================================================

  @doc """
  The topic every editor of a post hears field saves on.

  Keyed by uuid, so it survives a slug or group rename.
  """
  @spec post_fields_topic(String.t()) :: String.t()
  def post_fields_topic(post_uuid), do: "#{@topic_prefix}:post:#{post_uuid}:fields"

  @doc "Subscribes to a post's field saves."
  @spec subscribe_to_post_fields(String.t()) :: subscription_result
  def subscribe_to_post_fields(post_uuid), do: Manager.subscribe(post_fields_topic(post_uuid))

  @doc "Unsubscribes from a post's field saves."
  @spec unsubscribe_from_post_fields(String.t()) :: :ok
  def unsubscribe_from_post_fields(post_uuid),
    do: Manager.unsubscribe(post_fields_topic(post_uuid))

  @doc """
  Tells the other editors of a post which fields one of them just saved:
  `{:post_fields_saved, %{post_uuid, version, language, fields, by, source}}`.

  `fields` are the form keys written (their values are re-read from the
  database by the receivers, never taken from the message); `by` is the
  saver's display name for the "changed by" hint; `source` is the saving
  socket, which ignores its own message.
  """
  @spec broadcast_post_fields_saved(map()) :: broadcast_result
  def broadcast_post_fields_saved(%{post_uuid: post_uuid} = payload) when is_binary(post_uuid) do
    Manager.broadcast(post_fields_topic(post_uuid), {:post_fields_saved, payload})
  end

  # ============================================================================
  # Cache Updates (for live admin UI updates)
  # ============================================================================

  @doc """
  Returns the topic for cache updates for a specific group.
  """
  @spec cache_topic(String.t()) :: String.t()
  def cache_topic(group_slug) do
    "#{@topic_prefix}:#{group_slug}:cache"
  end

  @doc """
  Subscribes the current process to cache updates for a group.
  """
  @spec subscribe_to_cache(String.t()) :: subscription_result
  def subscribe_to_cache(group_slug) do
    Manager.subscribe(cache_topic(group_slug))
  end

  @doc """
  Unsubscribes the current process from cache updates for a group.
  """
  @spec unsubscribe_from_cache(String.t()) :: :ok
  def unsubscribe_from_cache(group_slug) do
    Manager.unsubscribe(cache_topic(group_slug))
  end

  @doc """
  Broadcasts that the cache state has changed (cache regenerated, memory loaded, etc).
  """
  @spec broadcast_cache_changed(String.t()) :: broadcast_result
  def broadcast_cache_changed(group_slug) do
    Manager.broadcast(cache_topic(group_slug), {:cache_changed, group_slug})
  end

  @doc """
  Global (non-per-group) topic for cache invalidations. Node-level
  subscribers (`ListingCache.CacheSync`) listen here — a per-group topic
  can't work for them because a node subscriber can't enumerate every group
  in advance.
  """
  @spec cache_invalidation_topic() :: String.t()
  def cache_invalidation_topic do
    "#{@topic_prefix}:cache_invalidations"
  end

  @doc """
  Subscribes the current process to `{:cache_invalidated, group_slug}`
  messages — an instruction to ERASE the local cached listing (never to
  regenerate; see `ListingCache.invalidate/1`).
  """
  @spec subscribe_to_cache_invalidations() :: subscription_result
  def subscribe_to_cache_invalidations do
    Manager.subscribe(cache_invalidation_topic())
  end

  @doc """
  Broadcasts that a group's listing cache was invalidated (rename/trash/
  delete, category changes) so every node erases its local copy.
  """
  @spec broadcast_cache_invalidated(String.t()) :: broadcast_result
  def broadcast_cache_invalidated(group_slug) do
    Manager.broadcast(cache_invalidation_topic(), {:cache_invalidated, group_slug})
  end

  @doc """
  Broadcasts, on the same node-level topic, that `origin` rebuilt a group's
  listing after a mutation (`{:cache_regenerated, group_slug, origin}`). Every
  OTHER node's `CacheSync` erases its copy; the origin keeps the one it just
  installed. Without it a post, version or translation change reached only the
  nodes that had an admin Listing open (the only `:cache_changed` receiver).
  """
  @spec broadcast_cache_regenerated(String.t(), node()) :: broadcast_result
  def broadcast_cache_regenerated(group_slug, origin \\ node()) do
    Manager.broadcast(cache_invalidation_topic(), {:cache_regenerated, group_slug, origin})
  end

  @doc """
  Broadcasts, on the same node-level topic, that `origin` dropped its index of
  the files protected posts use (`{:file_guard_invalidated, origin}`): every
  OTHER node's `CacheSync` drops its own (`PostAccess.FileGuard`), so a newly
  protected post's files are guarded on every node at once, not after the
  index's 60 s lifetime.
  """
  @spec broadcast_file_guard_invalidated(node()) :: broadcast_result
  def broadcast_file_guard_invalidated(origin \\ node()) do
    Manager.broadcast(cache_invalidation_topic(), {:file_guard_invalidated, origin})
  end

  # ============================================================================
  # AI Translation Progress
  # ============================================================================

  @doc """
  Broadcasts that AI translation has started, to the post's translations topic.

  `scope` (the version the jobs target) rides the payload so an editor viewing
  a different version ignores this start event — versions translate
  independently. Progress and completion arrive through core's
  `{:ai_translation, …}` events, not through this module.
  """
  @spec broadcast_translation_started(String.t(), String.t(), [String.t()], String.t() | nil) ::
          broadcast_result
  def broadcast_translation_started(group_slug, post_slug, target_languages, scope \\ nil) do
    Manager.broadcast(
      post_translations_topic(group_slug, post_slug),
      {:translation_started, group_slug, post_slug, target_languages, scope}
    )
  end

  # ============================================================================
  # Form Key Helpers
  # ============================================================================

  @doc """
  Generates a form key for a post being edited.

  The form key includes the language to allow concurrent editing of different
  translations of the same post.

  ## Examples

      generate_form_key("blog", %{path: "blog/my-post/v1/en"})
      # => "blog:blog/my-post/v1/en"

      generate_form_key("blog", %{slug: "my-post", language: "en"})
      # => "blog:my-post:en"

      generate_form_key("blog", %{slug: "my-post", language: "en"}, :new)
      # => "blog:new:en"
  """
  @spec generate_form_key(String.t(), map(), :edit | :new) :: String.t()
  def generate_form_key(group_slug, post, mode \\ :edit)

  # UUID-based form key (preferred for DB posts). The VERSION is part of the
  # key: versions are independent branches, and a key shared between v1 and
  # v2 of one language mixed their documents.
  def generate_form_key(group_slug, %{uuid: uuid, language: lang} = post, :edit)
      when is_binary(uuid) and is_binary(lang) do
    case Map.get(post, :version) do
      v when is_integer(v) -> "#{group_slug}:#{uuid}:v#{v}:#{lang}"
      _ -> "#{group_slug}:#{uuid}:#{lang}"
    end
  end

  # Path already includes language (e.g., "blog/my-post/v1/en")
  def generate_form_key(group_slug, %{path: path}, :edit) when is_binary(path) do
    "#{group_slug}:#{path}"
  end

  # Slug mode - include language: each translation is its own document
  def generate_form_key(group_slug, %{slug: slug, language: lang}, :edit)
      when is_binary(slug) and is_binary(lang) do
    "#{group_slug}:#{slug}:#{lang}"
  end

  # Fallback for slug without language (shouldn't happen in practice)
  def generate_form_key(group_slug, %{slug: slug}, :edit) when is_binary(slug) do
    "#{group_slug}:#{slug}"
  end

  def generate_form_key(group_slug, %{language: lang}, :new) do
    "#{group_slug}:new:#{lang}"
  end

  def generate_form_key(group_slug, _post, :new) do
    "#{group_slug}:new"
  end

  def generate_form_key(group_slug, _, _) do
    "#{group_slug}:unknown"
  end
end
