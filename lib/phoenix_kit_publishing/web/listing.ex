defmodule PhoenixKit.Modules.Publishing.Web.Listing do
  @moduledoc """
  Lists posts for a publishing group and provides creation actions.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitPublishing.Gettext

  require Logger

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Access
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.Errors
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.ListingCache
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.StaleFixer
  alias PhoenixKit.Modules.Publishing.Views
  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML
  alias PhoenixKit.Modules.Publishing.Web.PostEditors
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKit.Utils.Routes

  import PhoenixKitWeb.Components.Core.EmptyState
  import PhoenixKitWeb.Components.LanguageSwitcher

  @impl true
  def mount(params, _session, socket) do
    group_slug = params["group"] || params["category"] || params["type"]

    if connected?(socket), do: subscribe_to_pubsub(group_slug)

    # Load initial data in mount so the connected render's join reply matches
    # the dead render output, preventing the visual flash caused by morphdom
    # patching empty assigns before handle_params fills them.
    {groups, current_group, filtered_posts, default_mode, status_counts, _all_posts} =
      load_initial_data(group_slug)

    socket =
      socket
      |> assign(:project_title, Settings.get_project_title())
      |> assign(:page_section, gettext("Publishing"))
      |> assign(:page_section_path, Routes.path("/admin/publishing"))
      |> assign(:page_crumbs, [])
      |> assign(:current_path, Routes.path("/admin/publishing/#{group_slug}"))
      |> assign(:groups, groups)
      |> assign(:current_group, current_group)
      |> assign(:group_slug, group_slug)
      |> assign_page_title()
      |> assign(:enabled_languages, Publishing.enabled_language_codes())
      |> assign(:default_language, Publishing.get_primary_language())
      |> assign(:default_url_language, Publishing.get_primary_language_base())
      |> assign(
        :default_language_name,
        Helpers.get_language_name(Publishing.get_primary_language())
      )
      |> assign(:posts, filtered_posts)
      |> assign(:loading, false)
      # Faces of whoever has a post open in the editor (presence).
      |> PostEditors.attach(group_slug)
      |> assign(:endpoint_url, "")
      |> assign(:date_time_settings, load_date_time_settings())
      |> assign(:pending_post_updates, %{})
      |> assign(:visible_count, 20)
      |> assign(:post_search, "")
      |> assign(:only_protected, false)
      |> assign(:post_view_mode, default_mode)
      |> assign(:post_status_counts, status_counts)
      |> assign(:mount_group_slug, group_slug)
      |> assign(:can_manage_groups, Access.can_manage_groups?(Access.scope(socket)))
      |> assign_view_totals()

    {:ok, socket}
  end

  @impl true
  def handle_params(params, uri, socket) do
    new_group_slug = params["group"] || params["category"] || params["type"]
    old_group_slug = socket.assigns[:group_slug]

    socket = handle_subscription_change(socket, old_group_slug, new_group_slug)

    # Run stale fixer ONLY when the group changes (or on the first
    # connected load) — not on every `handle_params/3` invocation.
    # `handle_params` fires for pagination clicks, query-param tweaks,
    # filter changes, etc.; running the fixer over every active +
    # trashed post on each one creates needless DB load and background
    # process churn on large groups. Gated on its own marker: `mount`
    # already assigns `:group_slug`, so comparing it with the new slug
    # never let the first connected load through, and the sweep (which
    # also auto-trashes abandoned empty posts) never ran.
    socket = maybe_sweep_stale_posts(socket, new_group_slug)

    # Skip full reload if mount already loaded data for this group.
    # This prevents the visual flash on hard refresh (dead render → connected render).
    # On live navigation to a different group, mount_group_slug won't match so we reload.
    skip_reload? = socket.assigns[:mount_group_slug] == new_group_slug

    socket =
      if skip_reload? do
        socket
        |> assign(:endpoint_url, extract_endpoint_url(uri))
        |> assign(:mount_group_slug, nil)
      else
        apply_full_reload(socket, new_group_slug, uri)
      end

    {:noreply, redirect_if_missing(socket)}
  end

  @impl true
  def handle_event("create_post", _params, %{assigns: %{group_slug: group_slug}} = socket) do
    {:noreply, push_navigate(socket, to: Helpers.build_new_post_url(group_slug))}
  end

  def handle_event("load_more", _params, socket) do
    {:noreply, assign(socket, :visible_count, socket.assigns.visible_count + 20)}
  end

  def handle_event("search_posts", %{"q" => q}, socket) do
    {:noreply,
     socket
     |> assign(:post_search, String.slice(q, 0, 100))
     |> assign(:visible_count, 20)}
  end

  def handle_event("toggle_only_protected", _params, socket) do
    {:noreply,
     socket
     |> assign(:only_protected, not socket.assigns.only_protected)
     |> assign(:visible_count, 20)}
  end

  def handle_event("refresh", _params, socket) do
    {:noreply, reload_current_view(socket)}
  end

  @status_draft Constants.status_draft()
  @status_published Constants.status_published()
  @status_archived Constants.status_archived()
  @valid_post_views Constants.post_statuses()

  # `<.nav_tabs>` dispatches `phx-value-tab`; the `"mode"` shape stays for
  # existing callers.
  def handle_event("switch_post_view", %{"tab" => mode}, socket) do
    handle_event("switch_post_view", %{"mode" => mode}, socket)
  end

  def handle_event("switch_post_view", %{"mode" => mode}, socket)
      when mode in @valid_post_views do
    send(self(), {:deferred_tab_switch, mode})

    {:noreply,
     socket
     |> assign(:post_view_mode, mode)
     |> assign(:posts, [])
     |> assign(:visible_count, 20)
     |> assign(:loading, true)}
  end

  def handle_event("trash_post", %{"uuid" => post_uuid}, socket) do
    group_slug = socket.assigns.group_slug

    case Publishing.trash_post(group_slug, post_uuid,
           actor_uuid: Shared.actor_uuid_from_socket(socket)
         ) do
      {:ok, _} ->
        {:noreply,
         socket
         |> reload_current_view()
         |> put_flash(:info, gettext("Post moved to trash"))}

      {:error, reason} ->
        Logger.warning("[Publishing.Listing] Trash post failed: #{inspect(reason)}")

        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Couldn't move this post to trash.") <> " " <> Errors.message(reason)
         )}
    end
  end

  def handle_event("restore_post", %{"uuid" => post_uuid}, socket) do
    group_slug = socket.assigns.group_slug
    # Trashing keeps the live version: a restored post that had one is public
    # again at once, so "as draft" was untrue for it.
    live? = live_version_for(socket, post_uuid) != nil

    case Publishing.restore_post(group_slug, post_uuid,
           actor_uuid: Shared.actor_uuid_from_socket(socket)
         ) do
      {:ok, _} ->
        message =
          if live?,
            do: gettext("Post restored and live again"),
            else: gettext("Post restored as draft")

        {:noreply,
         socket
         |> reload_current_view()
         |> put_flash(:info, message)}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, gettext("Post not found"))}

      {:error, reason} ->
        Logger.warning("[Publishing.Listing] Restore post failed: #{inspect(reason)}")

        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Couldn't restore this post.") <> " " <> Errors.message(reason)
         )}
    end
  end

  def handle_event("add_language", params, socket) do
    lang_code = params["language"]
    group_slug = socket.assigns.group_slug

    uuid = params["uuid"]

    url =
      Helpers.build_edit_url(group_slug, %{uuid: uuid},
        lang: lang_code,
        version: live_version_for(socket, uuid)
      )

    {:noreply, push_navigate(socket, to: url)}
  end

  def handle_event("language_action", %{"language" => lang_code} = params, socket) do
    group_slug = socket.assigns.group_slug

    case params["uuid"] do
      uuid when is_binary(uuid) and uuid != "" ->
        url =
          Helpers.build_edit_url(group_slug, %{uuid: uuid},
            lang: lang_code,
            version: version_holding_language(socket, uuid, lang_code)
          )

        {:noreply, push_navigate(socket, to: url)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("change_status", %{"uuid" => post_uuid, "status" => new_status}, socket) do
    do_update_post_status(socket, post_uuid, new_status)
  end

  def handle_event(
        "toggle_status",
        %{"uuid" => post_uuid, "current-status" => current_status},
        socket
      ) do
    new_status =
      case current_status do
        @status_draft -> @status_published
        @status_published -> @status_archived
        "archived" -> "draft"
        _ -> "draft"
      end

    do_update_post_status(socket, post_uuid, new_status)
  end

  # ============================================================================
  # Post View Helpers
  # ============================================================================

  defp reload_current_view(socket), do: load_posts_for_view(socket)

  defp load_posts_for_view(socket) do
    group_slug = socket.assigns.group_slug
    mode = socket.assigns.post_view_mode

    # Always load all non-trashed posts for counting
    all_posts = Publishing.list_posts(group_slug)
    trashed_count = length(Publishing.list_raw_posts(group_slug, "trashed"))

    posts =
      case mode do
        "trashed" ->
          Publishing.list_posts_by_status(group_slug, "trashed")

        status ->
          Enum.filter(all_posts, fn p -> p[:metadata] && p.metadata.status == status end)
      end

    socket
    |> assign(:posts, posts)
    |> assign(:post_status_counts, build_status_counts(all_posts, trashed_count))
    |> assign(:loading, false)
    |> assign_view_totals()
  end

  defp build_status_counts(posts, trashed_count) do
    counts =
      Enum.reduce(posts, %{}, fn post, acc ->
        status = post[:metadata] && post.metadata.status
        if status, do: Map.update(acc, status, 1, &(&1 + 1)), else: acc
      end)

    Map.put(counts, "trashed", trashed_count)
  end

  @impl true
  def handle_info({:deferred_tab_switch, _mode}, socket) do
    {:noreply, load_posts_for_view(socket)}
  end

  # PubSub handlers for live updates
  @impl true
  def handle_info({:post_created, _post}, socket) do
    # Add new post to the list (at beginning since sorted by published_at desc)
    # We do a full refresh since the new post needs to be in the right position
    # based on sorting and the broadcast post may not have all required fields
    {:noreply, refresh_posts(socket)}
  end

  def handle_info({:post_updated, updated_post}, socket) do
    # Debounce post updates to prevent DB hammering on rapid saves
    socket = schedule_debounced_update(socket, updated_post)
    {:noreply, socket}
  end

  def handle_info({:post_status_changed, updated_post}, socket) do
    # Debounce status changes as well
    socket = schedule_debounced_update(socket, updated_post)
    {:noreply, socket}
  end

  def handle_info({:debounced_post_update, post_slug}, socket) do
    # Timer fired - now do the actual update
    socket = do_debounced_update(socket, post_slug)
    {:noreply, socket}
  end

  def handle_info({:post_deleted, _post_identifier}, socket) do
    {:noreply, reload_current_view(socket)}
  end

  def handle_info({:version_created, updated_post}, socket) do
    # Incrementally update the post with new version info
    socket = update_post_in_list(socket, updated_post)
    {:noreply, socket}
  end

  def handle_info({:version_live_changed, post_slug, _version}, socket) do
    # Refresh the specific post since live version change affects displayed content
    socket = refresh_post_by_slug(socket, post_slug)
    {:noreply, socket}
  end

  def handle_info({:version_deleted, post_slug, _version}, socket) do
    # Refresh the specific post since version deletion affects available versions
    socket = refresh_post_by_slug(socket, post_slug)
    {:noreply, socket}
  end

  def handle_info({:cache_changed, group_slug}, socket) do
    # The listing cache is node-local (:persistent_term), so a mutation on another
    # node leaves this node's cache stale. Erase THIS node's copy (cheap) rather
    # than eagerly regenerating: the next public read on this node misses and
    # rebuilds fresh from the DB (silently — see ListingCache read-miss path).
    #
    # `erase_local/1`, never `invalidate/1`: this is a PubSub receiver, and
    # `invalidate/1` also broadcasts `{:cache_invalidated, _}` to the whole
    # cluster — one broadcast per open Listing view per mutation, each erasing
    # every node's freshly regenerated listing (AGENTS.md, Landmines).
    #
    # Why not regenerate here:
    #   * Re-broadcasting `:cache_changed` from this handler — a subscriber of its
    #     own group's cache topic — would echo back and loop forever.
    #   * The lock-deduped regenerate could return `:already_in_progress` and skip,
    #     leaving a stale-but-present term that `read/1` serves as a hit with no
    #     self-heal. Erase has no such window — a missing term always rebuilds.
    #   * This view renders from the DB via `refresh_posts/1`, never from the cache,
    #     so an eager regenerate here would just be a second, redundant DB read.
    ListingCache.erase_local(group_slug)
    {:noreply, refresh_posts(socket)}
  end

  # Group change handlers - keep sidebar in sync
  def handle_info({:group_created, _group}, socket) do
    {:noreply, assign(socket, :groups, load_db_groups())}
  end

  # The payload is `%{uuid, slug}` only; the group itself is reloaded.
  # This group was renamed: its posts, subscriptions and URL all live under
  # the new slug now. Kept on the old one, the list emptied and every action
  # answered "Not found".
  def handle_info({:group_updated, %{uuid: uuid, slug: new_slug} = payload}, socket)
      when is_binary(new_slug) and is_binary(uuid) and new_slug != socket.assigns.group_slug do
    if uuid == get_in(socket.assigns, [:current_group, "uuid"]) do
      {:noreply,
       socket
       |> put_flash(:info, gettext("This group was renamed to %{slug}.", slug: new_slug))
       |> push_navigate(to: Routes.path("/admin/publishing/#{new_slug}"))}
    else
      refresh_groups_after_update(socket, payload)
    end
  end

  def handle_info({:group_updated, payload}, socket),
    do: refresh_groups_after_update(socket, payload)

  def handle_info({:group_deleted, deleted_slug}, socket) do
    if socket.assigns.group_slug == deleted_slug do
      # Current group was trashed/deleted — redirect to publishing index
      {:noreply, push_navigate(socket, to: Routes.path("/admin/publishing"))}
    else
      {:noreply, assign(socket, :groups, load_db_groups())}
    end
  end

  # Catch-all — log unknown PubSub messages at :debug instead of crashing
  # the LV. Matches the workspace precedent
  # (`phoenix_kit_sync/lib/phoenix_kit_sync/web/connections_live.ex:1042`).
  def handle_info(msg, socket) do
    require Logger
    Logger.debug("[Publishing.Listing] unhandled handle_info: #{inspect(msg)}")
    {:noreply, socket}
  end

  defp refresh_posts(socket) do
    case socket.assigns.group_slug do
      nil ->
        socket

      group_slug ->
        all_posts = Publishing.list_posts(group_slug)
        trashed_count = length(Publishing.list_raw_posts(group_slug, "trashed"))

        filtered_posts =
          filter_posts_by_mode(all_posts, group_slug, socket.assigns.post_view_mode)

        socket
        |> assign(:posts, filtered_posts)
        |> assign(:post_status_counts, build_status_counts(all_posts, trashed_count))
        |> assign_view_totals()
    end
  end

  defp filter_posts_by_mode(_all_posts, group_slug, "trashed"),
    do: Publishing.list_posts_by_status(group_slug, "trashed")

  defp filter_posts_by_mode(all_posts, _group_slug, status),
    do: Enum.filter(all_posts, fn p -> p[:metadata] && p.metadata.status == status end)

  # Debounce interval for post updates (500ms)
  @update_debounce_ms 500

  # Schedule a debounced update for a post
  defp schedule_debounced_update(socket, updated_post) do
    # Use slug or uuid as the post identifier (timestamp-mode posts have nil slugs)
    post_slug =
      updated_post[:slug] || updated_post["slug"] ||
        updated_post[:uuid] || updated_post["uuid"]

    if post_slug do
      pending = socket.assigns[:pending_post_updates] || %{}

      # Cancel existing timer for this post if any
      if timer_ref = Map.get(pending, post_slug) do
        Process.cancel_timer(timer_ref)
      end

      # Schedule new debounced update
      timer_ref =
        Process.send_after(self(), {:debounced_post_update, post_slug}, @update_debounce_ms)

      assign(socket, :pending_post_updates, Map.put(pending, post_slug, timer_ref))
    else
      socket
    end
  end

  @impl true
  def terminate(_reason, socket) do
    pending = socket.assigns[:pending_post_updates] || %{}

    for {_slug, timer_ref} <- pending do
      Process.cancel_timer(timer_ref)
    end

    # Phoenix.PubSub auto-cleans subscriptions when the LV process exits,
    # so these explicit `unsubscribe_from_*` calls aren't strictly required
    # to avoid a leak — they're here for symmetry with `editor.ex`'s
    # `Collaborative.unsubscribe_from_old_post_topics/1` pattern, and so
    # the subscribe / unsubscribe sites stay paired in code review.
    PublishingPubSub.unsubscribe_from_groups()

    if group_slug = socket.assigns[:group_slug] do
      PublishingPubSub.unsubscribe_from_posts(group_slug)
      PublishingPubSub.unsubscribe_from_cache(group_slug)
    end

    :ok
  end

  # Execute debounced update when timer fires. A burst of saves across several
  # posts ends in ONE reload: the last timer to fire does it.
  defp do_debounced_update(socket, post_slug) do
    pending = socket.assigns[:pending_post_updates] || %{}
    pending = Map.delete(pending, post_slug)
    socket = assign(socket, :pending_post_updates, pending)

    if map_size(pending) == 0, do: refresh_posts(socket), else: socket
  end

  # A changed post is reloaded the way the list was loaded (`Publishing.list_posts/1`,
  # the live-effective listing map), never through `read_post/4`: that answers with
  # the LIVE version's map — its languages, its number as `:version`, no
  # `:live_version`, the title in the admin's UI language. A card swapped for it
  # sent a draft-only language's pill to the published version, whose first save
  # put that language live; and the status counts and the tab filter went stale.
  defp update_post_in_list(socket, _updated_post), do: refresh_posts(socket)

  defp refresh_post_by_slug(socket, _post_slug), do: refresh_posts(socket)

  defp refresh_groups_after_update(socket, _payload) do
    groups = load_db_groups()
    current_group = Enum.find(groups, fn b -> b["slug"] == socket.assigns.group_slug end)

    socket =
      socket
      |> assign(:groups, groups)
      |> assign(:current_group, current_group || socket.assigns.current_group)
      |> assign_page_title()

    {:noreply, socket}
  end

  defp maybe_sweep_stale_posts(socket, group_slug) do
    if connected?(socket) and not is_nil(group_slug) and
         socket.assigns[:stale_fixed_group] != group_slug do
      Task.Supervisor.start_child(PhoenixKit.TaskSupervisor, fn ->
        sweep_stale_posts(group_slug)
      end)

      assign(socket, :stale_fixed_group, group_slug)
    else
      socket
    end
  end

  defp sweep_stale_posts(group_slug) do
    active = Publishing.list_raw_posts(group_slug)
    trashed = Publishing.list_raw_posts(group_slug, "trashed")
    Enum.each(active ++ trashed, &StaleFixer.fix_stale_post/1)
  rescue
    e ->
      Logger.error(
        "[Publishing] Stale fixer task crashed for #{group_slug}: #{Exception.message(e)}"
      )
  end

  # ============================================================================
  # Shared Mount/HandleParams Helpers
  # ============================================================================

  defp subscribe_to_pubsub(group_slug) do
    PublishingPubSub.subscribe_to_groups()

    if group_slug do
      PublishingPubSub.subscribe_to_posts(group_slug)
      PublishingPubSub.subscribe_to_cache(group_slug)
    end
  end

  defp handle_subscription_change(socket, old_slug, new_slug) do
    if connected?(socket) && new_slug != old_slug do
      if old_slug do
        PublishingPubSub.unsubscribe_from_posts(old_slug)
        PublishingPubSub.unsubscribe_from_cache(old_slug)
      end

      if new_slug do
        PublishingPubSub.subscribe_to_posts(new_slug)
        PublishingPubSub.subscribe_to_cache(new_slug)
      end

      # Cancel any pending debounce timers before switching groups
      pending = socket.assigns[:pending_post_updates] || %{}

      for {_slug, timer_ref} <- pending do
        Process.cancel_timer(timer_ref)
      end

      socket
      |> assign(:group_slug, new_slug)
      |> assign(:pending_post_updates, %{})
    else
      assign(socket, :group_slug, new_slug)
    end
  end

  # The live (published) version number for an admin-card edit link — nil for
  # unpublished posts, which then open the newest revision (build_edit_url
  # drops a nil version param).
  defp live_version_for(socket, uuid) do
    Enum.find_value(socket.assigns[:posts] || [], fn post ->
      if post[:uuid] == uuid, do: post[:live_version]
    end)
  end

  # The version an existing-language pill must open: the pills' state comes
  # from the LATEST version's language maps, while the card's title link
  # deliberately pins the LIVE version. Reusing the live pin for pills sent
  # a draft-only language to a version where it doesn't exist — a blank
  # "new translation" editor whose save would add the language straight onto
  # the PUBLISHED version. Published language → live pin (unchanged); draft
  # language → the latest revision (where it actually lives).
  defp version_holding_language(socket, uuid, lang_code) do
    case Enum.find(socket.assigns[:posts] || [], &(&1[:uuid] == uuid)) do
      nil ->
        nil

      post ->
        if Constants.published?(get_in(post, [:language_statuses, lang_code])) do
          post[:live_version]
        else
          post[:version]
        end
    end
  end

  # Batched all-time view totals for the loaded posts — %{} when the group
  # doesn't count views, so the card meta renders nothing.
  defp assign_view_totals(socket) do
    group = socket.assigns[:current_group]
    posts = socket.assigns[:posts] || []

    totals =
      if group && group["views_enabled"] && posts != [] do
        Views.totals(Enum.map(posts, & &1.uuid))
      else
        %{}
      end

    assign(socket, :view_totals, totals)
  end

  # Case-insensitive substring over the primary title, slug, and every
  # per-language title — an admin searching "Blogi" finds the post whose
  # Estonian translation carries it even while the list shows English.
  defp filter_posts_by_search(posts, query) do
    case String.trim(query) do
      "" ->
        posts

      trimmed ->
        needle = String.downcase(trimmed)

        Enum.filter(posts, fn post ->
          haystack =
            [
              post.metadata.title || "",
              post[:slug] || "",
              post[:language_titles] |> Kernel.||(%{}) |> Map.values() |> Enum.join(" ")
            ]
            |> Enum.join(" ")
            |> String.downcase()

          String.contains?(haystack, needle)
        end)
    end
  end

  # "Protected only" — posts with access rules (`access_protected`, set by
  # `Posts.list_posts/2`).
  defp filter_protected(posts, false), do: posts
  defp filter_protected(posts, true), do: Enum.filter(posts, &(&1[:access_protected] == true))

  defp load_date_time_settings do
    Settings.get_settings_cached(
      ["date_format", "time_format", "time_zone"],
      %{"date_format" => "Y-m-d", "time_format" => "H:i", "time_zone" => "0"}
    )
  end

  defp load_groups_and_current(group_slug) do
    groups = load_db_groups()
    current_group = Enum.find(groups, fn group -> group["slug"] == group_slug end)
    {groups, current_group}
  end

  defp load_initial_data(group_slug) do
    {groups, current_group} = load_groups_and_current(group_slug)

    all_posts =
      case group_slug do
        nil -> []
        slug -> Publishing.list_posts(slug)
      end

    trashed_count =
      case group_slug do
        nil -> 0
        slug -> length(Publishing.list_raw_posts(slug, "trashed"))
      end

    status_counts = build_status_counts(all_posts, trashed_count)
    default_mode = default_tab_mode(status_counts)
    filtered_posts = filter_posts_for_mode(group_slug, default_mode, all_posts)

    {groups, current_group, filtered_posts, default_mode, status_counts, all_posts}
  end

  defp apply_full_reload(socket, group_slug, uri) do
    {groups, current_group, filtered_posts, default_mode, status_counts, _all_posts} =
      load_initial_data(group_slug)

    socket
    |> assign(:groups, groups)
    |> assign(:current_group, current_group)
    |> assign_page_title()
    |> assign(:posts, filtered_posts)
    |> assign(:post_view_mode, default_mode)
    |> assign(:visible_count, 20)
    |> assign(:post_search, "")
    |> assign_view_totals()
    |> assign(:endpoint_url, extract_endpoint_url(uri))
    |> assign(:post_status_counts, status_counts)
    |> assign(:loading, false)
  end

  defp default_tab_mode(status_counts) do
    cond do
      Map.get(status_counts, @status_published, 0) > 0 -> @status_published
      Map.get(status_counts, "draft", 0) > 0 -> "draft"
      Map.get(status_counts, "archived", 0) > 0 -> "archived"
      Map.get(status_counts, "trashed", 0) > 0 -> "trashed"
      true -> @status_published
    end
  end

  defp filter_posts_for_mode(group_slug, mode, all_posts) do
    case mode do
      "trashed" ->
        Publishing.list_posts_by_status(group_slug, "trashed")

      status ->
        Enum.filter(all_posts, fn p -> p[:metadata] && p.metadata.status == status end)
    end
  end

  defp load_db_groups do
    Publishing.list_groups()
  end

  # The header trail's title is the group itself (this page IS the group);
  # the group is data, so its name is not translated. A group renamed while
  # the page is open re-derives it through the same path.
  defp assign_page_title(%{assigns: %{current_group: group, group_slug: slug}} = socket) do
    assign(socket, :page_title, (group && group["name"]) || slug)
  end

  defp redirect_if_missing(%{assigns: %{current_group: nil}} = socket) do
    push_navigate(socket, to: Routes.path("/admin/publishing"))
  end

  defp redirect_if_missing(socket), do: socket

  @spec format_datetime(map(), map() | nil, map()) :: String.t()
  def format_datetime(
        %{date: %Date{} = date, time: %Time{} = time},
        current_user,
        date_time_settings
      ) do
    # Fallback to dummy user if current_user is nil
    user = current_user || %{user_timezone: nil}

    # Dates and times are already in the timezone they were created in
    # Just format them with user preferences
    date_str = UtilsDate.format_date_with_user_timezone_cached(date, user, date_time_settings)
    time_str = UtilsDate.format_time_with_user_timezone_cached(time, user, date_time_settings)
    gettext("%{date} at %{time}", date: date_str, time: time_str)
  end

  def format_datetime(
        %{metadata: %{published_at: published_at}},
        current_user,
        date_time_settings
      )
      when is_binary(published_at) do
    # Fallback to dummy user if current_user is nil
    user = current_user || %{user_timezone: nil}

    case DateTime.from_iso8601(published_at) do
      {:ok, dt, _} ->
        # Convert DateTime to NaiveDateTime (assuming stored as UTC)
        naive_dt = DateTime.to_naive(dt)

        # Format date part with timezone conversion
        date_str =
          UtilsDate.format_date_with_user_timezone_cached(naive_dt, user, date_time_settings)

        # Format time part with timezone conversion
        time_str =
          UtilsDate.format_time_with_user_timezone_cached(naive_dt, user, date_time_settings)

        gettext("%{date} at %{time}", date: date_str, time: time_str)

      _ ->
        gettext("Unsaved draft")
    end
  end

  def format_datetime(_post, _user, _settings), do: gettext("Unsaved draft")

  @doc """
  Gets the display version info for a post based on priority:
  1. Published version (if exists) - what visitors see
  2. Newest draft version (if no published) - work in progress
  3. Latest version (fallback)

  Returns `{version_number, status, label}` where label is :live, :draft, or :latest
  """
  @spec get_display_version(map()) :: {integer(), String.t(), :live | :draft | :latest}
  def get_display_version(post) do
    version_statuses = Map.get(post, :version_statuses, %{})
    available_versions = Map.get(post, :available_versions, [])

    # 1. Check for published version
    published =
      version_statuses
      |> Enum.find(fn {_version, status} -> Constants.published?(status) end)

    case published do
      {version, _status} ->
        {version, @status_published, :live}

      nil ->
        find_draft_or_latest_version(version_statuses, available_versions, post)
    end
  end

  defp find_draft_or_latest_version(version_statuses, available_versions, post) do
    draft_versions =
      version_statuses
      |> Enum.filter(fn {_version, status} -> status == "draft" end)
      |> Enum.map(fn {version, _} -> version end)
      |> Enum.sort(:desc)

    case draft_versions do
      [newest_draft | _] ->
        {newest_draft, "draft", :draft}

      [] ->
        latest = Enum.max(available_versions, fn -> post[:version] || 1 end)
        status = Map.get(version_statuses, latest, "draft")
        {latest, status, :latest}
    end
  end

  # The public origin first (site_url setting, else the endpoint's configured
  # URL): the connect URI's scheme is what the proxy handed the app, http on
  # a TLS-terminated host, so the "public URL" copy said http://.
  defp extract_endpoint_url(uri) do
    PublishingHTML.public_origin() || origin_from_uri(uri)
  end

  defp origin_from_uri(uri) when is_binary(uri) do
    case URI.parse(uri) do
      %URI{scheme: scheme, host: host, port: port} when not is_nil(scheme) and not is_nil(host) ->
        port_string = if port in [80, 443], do: "", else: ":#{port}"
        "#{scheme}://#{host}#{port_string}"

      _ ->
        ""
    end
  end

  defp origin_from_uri(_), do: ""

  defp do_update_post_status(socket, post_uuid, new_status) do
    group_slug = socket.assigns.group_slug

    actor_uuid = Shared.actor_uuid_from_socket(socket)
    result = apply_status_change(group_slug, post_uuid, new_status, actor_uuid)

    case result do
      :ok ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           gettext("Status updated to %{status}", status: status_label(new_status))
         )
         |> reload_current_view()}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Couldn't update the post status.") <> " " <> Errors.message(reason)
         )}
    end
  end

  defp apply_status_change(group_slug, post_uuid, @status_published, actor_uuid) do
    case Publishing.read_post_by_uuid(post_uuid) do
      {:ok, post} ->
        Publishing.publish_version(group_slug, post_uuid, post[:version] || 1,
          actor_uuid: actor_uuid
        )

      error ->
        error
    end
  end

  defp apply_status_change(group_slug, post_uuid, status, actor_uuid)
       when status in ["draft", "archived"] do
    # Pass `:target_status` through so "Archived" UI label actually
    # results in the version row carrying status "archived" — without
    # it the version reverts to "draft" and the listing's status badge
    # silently misrepresents DB state.
    case Publishing.unpublish_post(group_slug, post_uuid,
           actor_uuid: actor_uuid,
           target_status: status
         ) do
      {:error, :not_published} -> set_version_status(group_slug, post_uuid, status, actor_uuid)
      result -> result
    end
  end

  defp apply_status_change(_, _, _, _), do: {:error, :invalid_status}

  # A post with no live version has nothing to unpublish (Draft <-> Archived
  # always answered "Not published"): its newest version changes status, as the
  # editor's status field does it.
  defp set_version_status(group_slug, post_uuid, status, actor_uuid) do
    with {:ok, post} <- Publishing.read_post_by_uuid(post_uuid),
         true <- post[:group] == group_slug || {:error, :not_found},
         {:ok, _} <-
           Publishing.update_post(group_slug, post, %{"status" => status}, %{
             actor_uuid: actor_uuid,
             publish: false
           }) do
      :ok
    end
  end

  # Translates the four valid post statuses for user-facing display.
  # The raw keys (`"draft"`/`"published"`/`"archived"`/`"trashed"`) flow
  # through to the UI from the DB and from URL params; gettext.extract
  # only catches literal arguments, so the keys must be enumerated here
  # rather than passed as variables to gettext/1.
  defp status_label("draft"), do: gettext("Draft")
  defp status_label("published"), do: gettext("Published")
  defp status_label("archived"), do: gettext("Archived")
  defp status_label("trashed"), do: gettext("Trashed")
  defp status_label(other) when is_binary(other), do: other

  @doc """
  Builds language data for the publishing_language_switcher component.
  Returns a list of language maps with status, enabled flag, known flag, and metadata.

  The `enabled` field indicates if the language is currently active in the Languages module.
  The `known` field indicates if the language code is recognized.
  The `is_default` field indicates if this is the site default language (used for ordering only).
  """
  @spec build_post_languages(map(), term(), [String.t()], term(), String.t() | nil) :: [map()]
  def build_post_languages(
        post,
        _group_slug,
        enabled_languages,
        _current_locale,
        primary_language \\ nil
      ) do
    LanguageHelpers.build_post_languages(post, enabled_languages, primary_language)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="container flex-col mx-auto px-4 py-6">
    <%!-- Header Section --%>
    <% group_slug = (@current_group && @current_group["slug"]) || @group_slug || "your-group" %>
    <% public_url =
      @endpoint_url <> PublishingHTML.group_listing_path(@default_url_language, group_slug) %>
    <%!-- The group's name is the page title, which the admin layout's trail
      already shows (with the way back to Publishing); no second heading. --%>
    <.admin_page_header>
      <% has_published = Map.get(@post_status_counts, Constants.status_published(), 0) > 0 %>
      <%= if has_published do %>
        <div class="text-sm text-base-content/60 mt-0.5">
          <p>
            <span class="font-medium text-base-content">{gettext("Public URL")}: </span>
            <a
              href={public_url}
              target="_blank"
              class="link link-hover font-mono break-all text-xs"
            >
              {public_url}
            </a>
          </p>
        </div>
      <% end %>
      <:actions>
        <.button
          type="button"
          variant="outline"
          size="sm"
          class="shadow-none"
          phx-click="refresh"
          phx-disable-with={gettext("Refreshing…")}
        >
          <.icon name="hero-arrow-path" class="w-4 h-4 mr-1" /> {gettext("Refresh")}
        </.button>
        <.button
          navigate={Routes.path("/admin/publishing/categories/#{group_slug}")}
          variant="outline"
          size="sm"
          class="shadow-none"
        >
          <.icon name="hero-tag" class="w-4 h-4 mr-1" /> {gettext("Categories")}
        </.button>
        <.button
          :if={@can_manage_groups}
          navigate={Routes.path("/admin/publishing/edit-group/#{group_slug}")}
          variant="outline"
          size="sm"
          class="shadow-none"
        >
          <.icon name="hero-cog-6-tooth" class="w-4 h-4 mr-1" /> {gettext("Settings")}
        </.button>
        <.button
          type="button"
          size="sm"
          phx-click="create_post"
          phx-disable-with={gettext("Creating…")}
        >
          <.icon name="hero-plus" class="w-4 h-4 mr-1" /> {gettext("Create Post")}
        </.button>
      </:actions>
    </.admin_page_header>

    <div class="space-y-4">
      <div class="flex-1">
        <%!-- Status Tabs — only show tabs that have posts, hide if only 1 tab --%>
        <% all_tabs = [
          {"published", gettext("Published")},
          {"draft", gettext("Draft")},
          {"archived", gettext("Archived")},
          {"trashed", gettext("Trash")}
        ] %>
        <% visible_tabs =
          for {mode, label} <- all_tabs,
              count = Map.get(@post_status_counts, mode, 0),
              count > 0 or @post_view_mode == mode do
            %{id: mode, label: label, badge: if(count > 0, do: count)}
          end %>
        <%= if length(visible_tabs) > 1 do %>
          <.nav_tabs
            variant={:border}
            active_tab={@post_view_mode}
            on_change="switch_post_view"
            tabs={visible_tabs}
            class="mb-3"
          />
        <% end %>

        <%!-- Admin post filter — in-memory over the already-loaded set (all
          posts live in assigns; visible_count only truncates display), so it
          matches across every language title + slug instantly. --%>
        <.search_toolbar
          :if={not @loading}
          value={@post_search}
          on_change="search_posts"
          name="q"
          placeholder={gettext("Filter posts…")}
          debounce={200}
          loading_indicator
          class="mb-3 max-w-xs"
        />
        <label :if={not @loading} class="mb-3 flex items-center gap-2 text-sm" data-protected-filter>
          <input
            type="checkbox"
            checked={@only_protected}
            phx-click="toggle_only_protected"
            class="checkbox checkbox-sm"
          />
          <.icon name="hero-lock-closed" class="w-4 h-4" /> {gettext("Protected posts only")}
        </label>

        <%= if @loading do %>
          <%!-- Skeleton placeholders matching post card layout.
               Uses bg-base-200 instead of DaisyUI skeleton class because
               skeleton depends on --color-base-300 which is white in some themes. --%>
          <div class="grid gap-4 animate-pulse">
            <%= for _i <- 1..3 do %>
              <div class="card bg-base-100 shadow-sm border border-base-200 overflow-hidden">
                <div class="card-body p-4 md:p-5 min-w-0 space-y-3">
                  <div class="flex items-center gap-2">
                    <div class="bg-base-200 h-3 w-32 rounded"></div>
                    <div class="bg-base-200 h-4 w-16 rounded-full"></div>
                  </div>
                  <div class="bg-base-200 h-6 w-3/4 rounded"></div>
                  <div class="border-t border-base-200 pt-3 mt-1">
                    <div class="flex items-center gap-2">
                      <div class="bg-base-200 h-8 w-28 rounded-lg"></div>
                      <div class="bg-base-200 h-8 w-24 rounded-lg"></div>
                    </div>
                  </div>
                  <div class="border-t border-base-200 pt-2 flex justify-end">
                    <div class="bg-base-200 h-6 w-6 rounded"></div>
                  </div>
                </div>
              </div>
            <% end %>
          </div>
        <% else %>
          <% filtered_posts =
            @posts
            |> filter_posts_by_search(@post_search)
            |> filter_protected(@only_protected) %>
          <%= if filtered_posts == [] do %>
            <%= cond do %>
              <% @post_search != "" and @posts != [] -> %>
                <.empty_state
                  icon="hero-magnifying-glass"
                  title={gettext("No posts match your filter")}
                  class="py-8"
                />
              <% @post_view_mode == "trashed" -> %>
                <.empty_state icon="hero-trash" title={gettext("Trash is empty")} class="py-8" />
              <% true -> %>
                <.empty_state
                  icon="hero-document-text"
                  title={gettext("No posts found")}
                  class="py-8"
                />
            <% end %>
          <% else %>
            <% date_counts = PublishingHTML.build_date_counts(@posts) %>
            <% visible_posts = Enum.take(filtered_posts, @visible_count) %>
            <div class="grid gap-4">
              <%= for post <- visible_posts do %>
                <% group_slug =
                  post.group || (@current_group && @current_group["slug"]) || @group_slug ||
                    "group" %>
                <%!-- Use site default primary language base for public URL preview --%>
                <% post_primary_lang = @default_url_language %>
                <%!-- Build the public URL from the site primary URL language. --%>
                <% public_url =
                  PublishingHTML.build_post_url(
                    group_slug,
                    post,
                    post_primary_lang,
                    date_counts
                  ) %>
                <% full_public_url = @endpoint_url <> public_url %>
                <%!-- Version info (only for slug-mode posts) --%>
                <% version_count = length(Map.get(post, :available_versions) || []) %>
                <% is_versioned = PhoenixKit.Modules.Publishing.Constants.slug_mode?(post.mode) %>
                <% post_status = post.metadata.status %>
                <div class="card bg-base-100 shadow-sm border border-base-200 overflow-hidden">
                  <div class="card-body p-4 md:p-5 min-w-0">
                    <%!-- Post info section --%>
                    <div class="flex-1 min-w-0">
                      <div class="flex items-center gap-2 text-xs uppercase tracking-wide text-base-content/60">
                        <span>
                          {format_datetime(post, @phoenix_kit_current_user, @date_time_settings)}
                        </span>
                        <span
                          :if={post[:access_protected]}
                          class="badge badge-xs badge-warning gap-1"
                          title={gettext("Only some readers can open this post")}
                          data-access-lock
                        >
                          <.icon name="hero-lock-closed" class="w-3 h-3" /> {gettext("Protected")}
                        </span>
                        <span :if={@view_totals[post.uuid]} class="inline-flex items-center gap-1">
                          <.icon name="hero-eye" class="w-3 h-3" />
                          {@view_totals[post.uuid]}
                        </span>
                        <%!-- Version info (show published version and count) --%>
                        <%= if is_versioned do %>
                          <% {display_version, display_status, _label} =
                            get_display_version(post) %>
                          <%!-- The colours of core's status_badge (draft warning,
                            archived ghost), as on PostShow and in the editor. --%>
                          <span class={[
                            "badge badge-xs gap-1",
                            Constants.published?(display_status) && "badge-success",
                            display_status == "draft" && "badge-warning",
                            display_status not in ["draft", "published"] && "badge-ghost"
                          ]}>
                            <%= if version_count > 1 do %>
                              {ngettext("%{count} version", "%{count} versions", version_count,
                                count: version_count
                              )}
                              <span class="opacity-50">|</span>
                            <% end %>
                            {gettext("showing")} v{display_version}
                          </span>
                        <% end %>
                      </div>
                      <h3 class="text-xl font-semibold text-base-content mt-1 truncate">
                        <%= if @post_view_mode == "trashed" do %>
                          {post.metadata.title || gettext("Untitled post")}
                        <% else %>
                          <%!-- Published posts open pinned to the LIVE version
                            (what readers see); drafts open the newest revision.
                            All versions stay editable (variant versioning). --%>
                          <.link
                            navigate={
                              Helpers.build_edit_url(group_slug, post,
                                lang: post_primary_lang,
                                version: post[:live_version]
                              )
                            }
                            class="hover:text-primary transition-colors"
                          >
                            {post.metadata.title || gettext("Untitled post")}
                          </.link>
                        <% end %>
                      </h3>
                      <PostEditors.post_faces
                        :if={@post_view_mode != "trashed"}
                        editors={@post_editors}
                        post_uuid={post.uuid}
                        scope={@phoenix_kit_current_scope}
                      />
                      <%= if Constants.published?(post_status) and @post_view_mode != "trashed" do %>
                        <p class="text-xs text-base-content/50">
                          <span class="font-medium text-base-content">
                            {gettext("Public URL")}:
                          </span>
                          <a
                            href={full_public_url}
                            target="_blank"
                            class="link link-hover font-mono break-all text-xs"
                          >
                            {full_public_url}
                          </a>
                        </p>
                      <% end %>
                    </div>
                    <%!-- Languages section --%>
                    <div class="border-t border-base-200 pt-3 mt-3 space-y-2">
                      <%!-- Build all languages for display --%>
                      <% all_languages =
                        build_post_languages(
                          post,
                          @group_slug,
                          @enabled_languages,
                          @current_locale
                        ) %>

                      <%!-- Status control + actions --%>
                      <div class="flex items-center gap-2">
                        <%= if @post_view_mode != "trashed" do %>
                          <form
                            id={"status-#{post[:uuid]}-#{post_status}"}
                            phx-change="change_status"
                          >
                            <input type="hidden" name="uuid" value={post[:uuid]} />
                            <div class={[
                              "inline-flex items-center h-[2.5em] rounded-lg border transition-colors",
                              Constants.published?(post_status) &&
                                "bg-success/10 border-success/20 hover:bg-success/20",
                              post_status == "draft" &&
                                "bg-warning/10 border-warning/20 hover:bg-warning/20",
                              post_status == "archived" &&
                                "bg-base-200/60 border-base-300 hover:bg-base-200"
                            ]}>
                              <label class={[
                                "select text-xs font-medium min-h-0 h-full pl-2.5 pr-7 bg-transparent border-none focus:outline-none cursor-pointer w-auto",
                                Constants.published?(post_status) && "text-success",
                                post_status == "draft" && "text-warning",
                                post_status == "archived" && "text-base-content/60"
                              ]}>
                                <select name="status" aria-label={gettext("Status")}>
                                  <option value="draft" selected={post_status == "draft"}>
                                    {gettext("Draft")}
                                  </option>
                                  <option value="published" selected={Constants.published?(post_status)}>
                                    {gettext("Published")}
                                  </option>
                                  <option value="archived" selected={post_status == "archived"}>
                                    {gettext("Archived")}
                                  </option>
                                </select>
                              </label>
                            </div>
                          </form>
                        <% end %>
                        <%= if @post_view_mode != "trashed" do %>
                          <button
                            type="button"
                            phx-click="trash_post"
                            phx-value-uuid={post[:uuid]}
                            phx-disable-with={gettext("Trashing…")}
                            class="inline-flex items-center gap-1.5 px-2.5 h-[2.5em] rounded-lg border border-error/20 bg-error/5 hover:bg-error/15 text-error/60 hover:text-error transition-colors cursor-pointer"
                            data-confirm={gettext("Move this post to trash?")}
                            title={gettext("Move to trash")}
                          >
                            <.icon name="hero-trash" class="w-3.5 h-3.5" />
                          </button>
                        <% else %>
                          <button
                            type="button"
                            phx-click="restore_post"
                            phx-value-uuid={post[:uuid]}
                            phx-disable-with={gettext("Restoring…")}
                            data-confirm={
                              post[:live_version] &&
                                gettext(
                                  "This post has a live version: restoring it puts it back on the public site. Restore?"
                                )
                            }
                            class="inline-flex items-center gap-1.5 px-2.5 h-[2.5em] rounded-lg border border-success/30 bg-success/10 hover:bg-success/20 text-success font-medium transition-colors cursor-pointer"
                            title={gettext("Restore")}
                          >
                            <.icon name="hero-arrow-uturn-left" class="w-3.5 h-3.5" />
                            <span class="text-xs font-medium">{gettext("Restore")}</span>
                          </button>
                        <% end %>
                      </div>

                      <%!-- All languages shown equally --%>
                      <%= if @post_view_mode == "trashed" do %>
                        <div class="opacity-60 pointer-events-none">
                          <.language_switcher
                            languages={all_languages}
                            show_status={true}
                            show_add={false}
                            size={:sm}
                          />
                        </div>
                      <% else %>
                        <.language_switcher
                          languages={all_languages}
                          show_status={true}
                          show_add={true}
                          on_click="language_action"
                          size={:sm}
                        />
                      <% end %>
                    </div>
                  </div>
                </div>
              <% end %>
            </div>
            <.load_more
              loaded={length(visible_posts)}
              total={length(filtered_posts)}
              on_load_more="load_more"
              noun_plural={gettext("posts")}
            />
          <% end %>
        <% end %>
      </div>
    </div>
    </div>
    """
  end
end
