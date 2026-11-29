defmodule PhoenixKit.Modules.Publishing.ListingCache.CacheSync do
  @moduledoc """
  Node-local subscriber that erases this node's cached listing terms when
  another node invalidates a group (rename/trash/delete, category changes)
  or rebuilds it after a post, version or translation change.

  `:persistent_term` is process-less: a peer node's warm cache never misses
  on its own, so before this subscriber existed it kept serving pre-mutation
  listings until an unrelated LOCAL mutation happened to regenerate. This
  process is erase-only — the next public read on the node rebuilds lazily
  (with `broadcast: false`), so an invalidation can never start a
  cluster-wide regeneration storm. Not a bottleneck: it holds no hot-path
  state and only reacts to broadcasts.

  Delivery is Phoenix.PubSub at-most-once — a node partitioned when the
  broadcast fires misses the purge until its next local mutation or restart.
  The listing cache is eventually consistent, not strongly.

  It also creates `GroupSlugs`' generation counter and erases that slug set
  on every `publishing:groups` broadcast, so a group created, renamed or
  deleted on a peer reaches this node's public dispatch.
  """

  use GenServer

  alias PhoenixKit.Modules.Publishing.GroupSlugs
  alias PhoenixKit.Modules.Publishing.ListingCache
  alias PhoenixKit.Modules.Publishing.PostAccess.FileGuard
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(:ok) do
    # handle_continue so a slow/absent PubSub manager can't block supervisor
    # startup of the rest of the tree.
    {:ok, %{}, {:continue, :subscribe}}
  end

  @impl true
  def handle_continue(:subscribe, state) do
    GroupSlugs.init()
    PublishingPubSub.subscribe_to_cache_invalidations()
    # a group created, renamed or deleted on any node: RouterDispatch's slug set
    PublishingPubSub.subscribe_to_groups()
    {:noreply, state}
  end

  @impl true
  def handle_info({:cache_invalidated, group_slug}, state) do
    # erase_local, never invalidate/1 — that would re-broadcast in a loop.
    ListingCache.erase_local(group_slug)
    # The origin dropped its file index with the erase (`invalidate/1`).
    FileGuard.invalidate()
    {:noreply, state}
  end

  # A peer rebuilt the listing after a mutation; this node's copy predates it.
  # The origin node keeps the listing it just installed.
  def handle_info({:cache_regenerated, group_slug, origin}, state) do
    if origin != node(), do: ListingCache.erase_local(group_slug)
    {:noreply, state}
  end

  # A peer dropped its index of protected posts' files after a write; this
  # node's copy may miss the post's new rule (`PostAccess.FileGuard`).
  def handle_info({:file_guard_invalidated, origin}, state) do
    if origin != node(), do: FileGuard.invalidate()
    {:noreply, state}
  end

  def handle_info({event, _group}, state)
      when event in [:group_created, :group_updated, :group_deleted] do
    GroupSlugs.erase()
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}
end
