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
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Errors
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.ListingCache
  alias PhoenixKit.Modules.Publishing.PresenceHelpers
  alias PhoenixKit.Modules.Publishing.PublicUrl
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.SiteSettings
  alias PhoenixKit.Modules.Publishing.StaleFixer
  alias PhoenixKit.Modules.Publishing.Views
  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML
  alias PhoenixKit.Modules.Publishing.Web.PostEditors
  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitWeb.Components.LanguageSwitcher

  import PhoenixKitWeb.Components.Core.EmptyState
  import PhoenixKitWeb.Components.LanguageSwitcher

  @impl true
  def mount(params, _session, socket) do
    group_slug = params["group"] || params["category"] || params["type"]

    if connected?(socket), do: subscribe_to_pubsub(group_slug)

    # Load the posts in mount, not handle_params: the connected render then
    # never patches an empty list in before handle_params fills it (the
    # flash it used to show). The dead render shows the rows' skeleton
    # instead of loading the posts too — the connected mount reads every post,
    # version and body of the group right after it, so the first page load
    # read them twice.
    {groups, current_group, filtered_posts, default_mode, status_counts, _all_posts} =
      if connected?(socket),
        do: load_initial_data(group_slug, params["view"]),
        else: load_skeleton_data(group_slug)

    socket =
      socket
      |> assign(:project_title, SiteSettings.project_title())
      |> assign(:page_section, gettext("Publishing"))
      |> assign(:page_section_path, Routes.path("/admin/publishing"))
      |> assign(:page_crumbs, [])
      |> assign(:current_path, Routes.path("/admin/publishing/#{group_slug}"))
      |> assign(:groups, groups)
      |> assign(:current_group, current_group)
      |> assign(:group_slug, group_slug)
      |> assign_page_title()
      |> assign(:enabled_languages, Publishing.enabled_language_codes())
      # One language (or the Languages switch off): the list shows nothing
      # about languages.
      |> assign(:multilingual, not LanguageHelpers.single_language_mode?())
      |> assign(:default_language, Publishing.get_primary_language())
      |> assign(:default_url_language, Publishing.get_primary_language_base())
      |> assign(
        :default_language_name,
        Helpers.get_language_name(Publishing.get_primary_language())
      )
      |> assign(:posts, filtered_posts)
      |> assign(:loading, not connected?(socket))
      # Faces of whoever has a post open in the editor (presence).
      |> PostEditors.attach(group_slug)
      |> assign(:endpoint_url, "")
      # Where the Public button and each row's address point: the host's
      # `:public_url` hook, Publishing's own pages, or nowhere (`PublicUrl`).
      |> assign(:public_url_mode, PublicUrl.mode())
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

    socket =
      socket
      |> handle_subscription_change(old_group_slug, new_group_slug)
      # Who is editing which post follows the group too.
      |> PostEditors.switch_group(new_group_slug)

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
    socket = assign(socket, :listing_path, URI.parse(uri).path)

    # A patch within the group (a tab's `?view=`) only switches the tab.
    socket =
      cond do
        socket.assigns[:mount_group_slug] == new_group_slug ->
          socket
          |> assign(:endpoint_url, extract_endpoint_url(uri))
          |> assign(:mount_group_slug, nil)

        old_group_slug == new_group_slug and socket.assigns[:post_view_mode] != nil ->
          switch_view(socket, params["view"])

        true ->
          apply_full_reload(socket, new_group_slug, uri, params["view"])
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

  # The tab goes into the URL (`?view=`), so it can be linked to and
  # survives a reload; `handle_params/3` switches it.
  def handle_event("switch_post_view", %{"mode" => mode}, socket)
      when mode in @valid_post_views do
    # The page's own path (with or without a locale segment), so the patch
    # stays on the route the page was opened on.
    path =
      socket.assigns[:listing_path] ||
        Routes.path("/admin/publishing/#{socket.assigns.group_slug}")

    {:noreply, push_patch(socket, to: path <> "?" <> URI.encode_query(%{"view" => mode}))}
  end

  def handle_event("switch_post_view", _params, socket), do: {:noreply, socket}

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

  # The row menu's Feature / Unfeature. The value travels with the click
  # (not a toggle of what the server holds), so a double click or a list
  # that is a moment behind never flips it back.
  def handle_event("set_featured", %{"uuid" => post_uuid, "featured" => value}, socket)
      when is_binary(post_uuid) do
    featured? = value in [true, "true"]

    if Access.can_edit_posts?(Access.scope(socket)) do
      case set_featured(socket, post_uuid, featured?) do
        :ok ->
          {:noreply,
           socket
           |> reload_current_view()
           |> put_flash(
             :info,
             featured_flash(featured?, featured_highlighted?(socket.assigns[:current_group]))
           )}

        {:error, reason} ->
          Logger.warning("[Publishing.Listing] Set featured failed: #{inspect(reason)}")

          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("Couldn't change whether this post is featured.") <>
               " " <> Errors.message(reason)
           )}
      end
    else
      {:noreply, put_flash(socket, :error, gettext("You don't have permission to change posts."))}
    end
  end

  def handle_event("set_featured", _params, socket), do: {:noreply, socket}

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

  defp switch_view(socket, mode) when mode in @valid_post_views do
    if mode == socket.assigns[:post_view_mode] do
      socket
    else
      send(self(), {:deferred_tab_switch, mode})

      socket
      |> assign(:post_view_mode, mode)
      |> assign(:posts, [])
      |> assign(:visible_count, 20)
      |> assign(:loading, true)
    end
  end

  # No (or an unknown) `?view=`, as after Back to the bare address: the tab
  # the page opens on.
  defp switch_view(socket, _mode),
    do: switch_view(socket, default_tab_mode(socket.assigns[:post_status_counts] || %{}))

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
       |> put_flash(:warning, gettext("This group was renamed to %{slug}.", slug: new_slug))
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
    StaleFixer.sweep_posts(active ++ trashed)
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

    socket
    |> assign(:view_totals, totals)
    |> assign_post_activity(posts)
  end

  # Last change and last editor per loaded post, for the row's meta line:
  # two queries for the posts plus one for their editors, whatever the count.
  defp assign_post_activity(socket, []), do: assign(socket, :post_activity, %{})

  defp assign_post_activity(socket, posts) do
    activity = posts |> Enum.map(& &1.uuid) |> DBStorage.post_activity()

    editors =
      activity
      |> Map.values()
      |> Enum.map(& &1.editor_uuid)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Auth.get_users_by_uuids()
      |> Map.new(&{&1.uuid, &1})

    assign(
      socket,
      :post_activity,
      Map.new(activity, fn {uuid, entry} ->
        {uuid, %{updated_at: entry.updated_at, editor: Map.get(editors, entry.editor_uuid)}}
      end)
    )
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

  defp load_initial_data(group_slug, requested_view) do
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

    default_mode =
      if requested_view in @valid_post_views,
        do: requested_view,
        else: default_tab_mode(status_counts)

    filtered_posts = filter_posts_for_mode(group_slug, default_mode, all_posts)

    {groups, current_group, filtered_posts, default_mode, status_counts, all_posts}
  end

  # The dead render's share of `load_initial_data/1`: the groups (the page's
  # title and the redirect for a missing group), no posts — and no status
  # tab: which one opens depends on the counts, so a guess (Published) would
  # flip to Drafts on a drafts-only group once the connected mount knows.
  defp load_skeleton_data(group_slug) do
    {groups, current_group} = load_groups_and_current(group_slug)
    {groups, current_group, [], nil, %{}, []}
  end

  defp apply_full_reload(socket, group_slug, uri, requested_view) do
    {groups, current_group, filtered_posts, default_mode, status_counts, _all_posts} =
      load_initial_data(group_slug, requested_view)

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

  # With a message: a link to a group that was trashed or renamed since (the
  # projects hub's Docs tab, a bookmark) otherwise lands on the groups index
  # with no word of why.
  defp redirect_if_missing(%{assigns: %{current_group: nil}} = socket) do
    socket
    |> put_flash(:error, gettext("Group not found"))
    |> push_navigate(to: Routes.path("/admin/publishing"))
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

  # Features or unfeatures the version readers see: the live one, else the
  # newest revision (what the row shows; `read_post_by_uuid/1` resolves the
  # same way, fresh). Through `update_post/4`, as the editor's field save: the
  # post lock, the activity entry, the listing cache and `:post_updated`.
  # The version is chosen before the lock is taken, so under it
  # `readers_version_check/2` makes sure it is still the readers' one; a
  # publish (or a new revision) in between is answered by choosing again.
  # The editors open on that version are told as by a colleague's field
  # save, so each takes the value unless it changed the checkbox itself.
  @featured_attempts 3

  defp set_featured(socket, post_uuid, featured?, attempt \\ 1) do
    group_slug = socket.assigns.group_slug

    with {:ok, post} <- Publishing.read_post_by_uuid(post_uuid),
         true <- post[:group] == group_slug || {:error, :not_found},
         {:ok, _} <-
           Publishing.update_post(group_slug, post, %{"featured" => featured?}, %{
             scope: Access.scope(socket),
             actor_uuid: Shared.actor_uuid_from_socket(socket),
             publish: false,
             locked_check: &readers_version_check/2
           }) do
      user = socket.assigns[:phoenix_kit_current_user]

      PublishingPubSub.broadcast_post_fields_saved(%{
        post_uuid: post_uuid,
        version: post[:version],
        language: nil,
        fields: ["featured"],
        by: user && PresenceHelpers.display_name(user),
        source: socket.id
      })

      :ok
    else
      {:error, :version_moved} when attempt < @featured_attempts ->
        set_featured(socket, post_uuid, featured?, attempt + 1)

      other ->
        other
    end
  end

  @doc false
  # The `locked_check` of a featured toggle, run under the post lock: a
  # trashed post is refused (it has no Feature item; a crafted event), and
  # so is a version that is no longer the one readers see — the live one,
  # else the newest — `{:error, :version_moved}`.
  @spec readers_version_check(struct(), struct()) :: :ok | {:error, atom()}
  def readers_version_check(%{trashed_at: trashed_at}, _version) when not is_nil(trashed_at),
    do: {:error, :post_trashed}

  def readers_version_check(%{active_version_uuid: active}, %{uuid: uuid})
      when is_binary(active) do
    if active == uuid, do: :ok, else: {:error, :version_moved}
  end

  def readers_version_check(locked, version) do
    case DBStorage.get_latest_version(locked.uuid) do
      %{uuid: uuid} when uuid == version.uuid -> :ok
      _ -> {:error, :version_moved}
    end
  end

  # The group's "Highlight featured posts" (`featured_enabled`, on unless
  # turned off). Off, the public listing shows a featured post like any
  # other, so the list says so where it shows or sets the flag.
  defp featured_highlighted?(group) when is_map(group), do: group["featured_enabled"] != false
  defp featured_highlighted?(_group), do: true

  defp featured_flash(true, true), do: gettext("Post featured")
  defp featured_flash(true, false), do: gettext("Post featured") <> " " <> featured_off_note()
  defp featured_flash(false, _highlighted), do: gettext("Post no longer featured")

  defp featured_off_note,
    do:
      gettext(
        "Featured posts are not highlighted on this group's public listing: “Highlight featured posts” is off in the group's settings."
      )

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

  # The post's own date ("12 Mar 2026 at 10:00") when it has one; nil
  # instead of `format_datetime/3`'s "Unsaved draft" stand-in, which read as
  # a state on every saved slug-mode draft.
  defp post_date_text(post, user, settings) do
    text = format_datetime(post, user, settings)
    if text == gettext("Unsaved draft"), do: nil, else: text
  end

  # The edit link of a row: published posts open pinned to the LIVE version
  # (what readers see); drafts open the newest revision.
  defp post_edit_url(group_slug, post, lang) do
    Helpers.build_edit_url(group_slug, post, lang: lang, version: post[:live_version])
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="container flex-col mx-auto px-4 py-6">
      <% group_slug = (@current_group && @current_group["slug"]) || @group_slug || "your-group" %>
      <% has_published = Map.get(@post_status_counts, Constants.status_published(), 0) > 0 %>
      <% group_public_url =
        has_published &&
          PublicUrl.absolute(
            Publishing.public_group_url(group_slug, @default_url_language, mode: @public_url_mode),
            @endpoint_url
          ) %>
      <%!-- The group's name is the page title, which the admin layout's trail
        already shows (with the way back to Publishing); no second heading.
        The group's own pages (public site, categories, settings) sit in the
        list's toolbar row next to Create Post, so the top of the page is one
        row; with no table (loading, empty) they fall back to the header. --%>
      <% show_table? = not @loading and @posts != [] %>
      <.admin_page_header :if={not show_table?} class="mb-3 sm:mb-4">
        <:actions>
          <.group_actions
            group_public_url={group_public_url}
            group_slug={group_slug}
            can_manage_groups={@can_manage_groups}
          />
        </:actions>
      </.admin_page_header>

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
      <.nav_tabs
        :if={length(visible_tabs) > 1}
        variant={:border}
        active_tab={@post_view_mode}
        on_change="switch_post_view"
        tabs={visible_tabs}
        class="mb-3"
      />

      <%= cond do %>
        <% @loading -> %>
          <%!-- Skeleton rows matching the post row layout. bg-base-200 rather
            than daisyUI's skeleton, which depends on --color-base-300 (white
            in some themes). --%>
          <ul class="rounded-lg shadow-md bg-base-100 divide-y divide-base-200 animate-pulse">
            <li :for={_i <- 1..4} class="flex items-center gap-4 px-4 py-3">
              <div class="flex-1 space-y-2">
                <div class="bg-base-200 h-5 w-1/2 rounded"></div>
                <div class="bg-base-200 h-3 w-1/3 rounded"></div>
              </div>
              <div class="bg-base-200 h-6 w-24 rounded-field"></div>
              <div class="bg-base-200 h-6 w-6 rounded-field"></div>
            </li>
          </ul>
        <% @posts == [] and @post_view_mode == "trashed" -> %>
          <.empty_state icon="hero-trash" title={gettext("Trash is empty")} class="py-8" />
        <% @posts == [] -> %>
          <.empty_state icon="hero-document-text" title={gettext("No posts found")} class="py-8">
            <.create_post_button />
          </.empty_state>
        <% true -> %>
          <% filtered_posts =
            @posts
            |> filter_posts_by_search(@post_search)
            |> filter_protected(@only_protected) %>
          <% date_counts = PublishingHTML.build_date_counts(@posts) %>
          <% visible_posts = Enum.take(filtered_posts, @visible_count) %>
          <%!-- The kit's list shape (core's `table_default`, as in projects,
            CRM, staff): the filter at the start of the toolbar, the create
            button in its far-right corner; one row per post with a ⋮ menu
            that a right-click on the row opens too. `fit` drops Status,
            then Languages, when the table is too narrow (phones). --%>
          <.table_default id="post-list" size="sm" fit data-post-list>
            <:toolbar_title>
              <%!-- Admin post filter — in-memory over the already-loaded set
                (all posts live in assigns; visible_count only truncates
                display), so it matches across every language title + slug
                instantly. --%>
              <div class="flex flex-wrap items-center gap-2" data-post-filters>
                <.search_toolbar
                  id="post-search"
                  value={@post_search}
                  on_change="search_posts"
                  name="q"
                  placeholder={gettext("Filter posts…")}
                  debounce={200}
                  loading_indicator
                  class="w-full sm:w-72"
                />
                <%!-- Only when the group has protected posts (per-post access
                  rules: signed-in readers, roles, users, a password or secret
                  links); a chip, its meaning in the tooltip. --%>
                <label
                  :if={@only_protected or Enum.any?(@posts, &(&1[:access_protected] == true))}
                  class={[
                    "inline-flex items-center gap-1.5 h-8 px-2.5 rounded-field border text-xs font-medium cursor-pointer select-none transition-colors",
                    if(@only_protected,
                      do: "border-warning/50 bg-warning/10 text-warning",
                      else: "border-base-300 text-base-content/70 hover:bg-base-200"
                    )
                  ]}
                  title={
                    gettext(
                      "Show only protected posts: posts with access rules (signed-in readers, roles, chosen users, a password or secret links)"
                    )
                  }
                  data-protected-filter
                >
                  <input
                    type="checkbox"
                    checked={@only_protected}
                    phx-click="toggle_only_protected"
                    class="checkbox checkbox-xs"
                    aria-label={gettext("Protected only")}
                  />
                  <.icon name="hero-lock-closed" class="w-3.5 h-3.5" />
                  <span>{gettext("Protected only")}</span>
                </label>
              </div>
            </:toolbar_title>
            <:toolbar_actions>
              <.group_actions
                group_public_url={group_public_url}
                group_slug={group_slug}
                can_manage_groups={@can_manage_groups}
              />
            </:toolbar_actions>
            <:toolbar_primary>
              <.create_post_button />
            </:toolbar_primary>
            <.table_default_header>
              <.table_default_row>
                <.table_default_header_cell lead>{gettext("Post")}</.table_default_header_cell>
                <.table_default_header_cell priority={1}>
                  {gettext("Status")}
                </.table_default_header_cell>
                <.table_default_header_cell class="text-right">
                  <span class="sr-only">{gettext("Actions")}</span>
                </.table_default_header_cell>
              </.table_default_row>
            </.table_default_header>
            <.table_default_body>
              <tr :if={filtered_posts == []}>
                <td colspan="3">
                  <.empty_state
                    icon="hero-magnifying-glass"
                    title={gettext("No posts match your filter")}
                    class="py-8"
                  />
                </td>
              </tr>
              <%= for post <- visible_posts do %>
                <% post_group =
                  post.group || (@current_group && @current_group["slug"]) || @group_slug ||
                    "group" %>
                <%!-- Public URLs and edit links use the site's primary URL language. --%>
                <% public_path =
                  Publishing.public_post_url(post_group, post, @default_url_language,
                    date_counts: date_counts,
                    mode: @public_url_mode
                  ) %>
                <.post_row
                  post={post}
                  trashed={@post_view_mode == "trashed"}
                  edit_url={post_edit_url(post_group, post, @default_url_language)}
                  overview_url={Helpers.build_post_url(post_group, post)}
                  preview_url={Helpers.build_preview_url(post_group, post)}
                  public_path={public_path}
                  public_url={PublicUrl.absolute(public_path, @endpoint_url)}
                  date_text={
                    post_date_text(post, @phoenix_kit_current_user, @date_time_settings)
                  }
                  activity={@post_activity[post.uuid]}
                  views={@view_totals[post.uuid]}
                  scope={@phoenix_kit_current_scope}
                  featured_highlighted={featured_highlighted?(@current_group)}
                  show_languages={@multilingual}
                  languages={
                    if @multilingual,
                      do:
                        build_post_languages(post, @group_slug, @enabled_languages, @current_locale),
                      else: []
                  }
                  editors={
                    if @post_view_mode == "trashed",
                      do: [],
                      else: PostEditors.post_people(@post_editors, post.uuid)
                  }
                />
              <% end %>
            </.table_default_body>
          </.table_default>
          <.load_more
            :if={filtered_posts != []}
            loaded={length(visible_posts)}
            total={length(filtered_posts)}
            on_load_more="load_more"
            noun_plural={gettext("posts")}
          />
      <% end %>
    </div>
    """
  end

  # The list's create button: the toolbar's far-right control, and the
  # empty state's call to action.
  # The group's own pages: public site, refresh (wide screens only — the
  # list is live), categories, settings. Icon-only on phones.
  attr :group_public_url, :string, default: nil
  attr :group_slug, :string, required: true
  attr :can_manage_groups, :boolean, default: false

  defp group_actions(assigns) do
    ~H"""
    <div class="flex items-center gap-1" data-group-actions>
      <.button
        :if={@group_public_url}
        href={@group_public_url}
        target="_blank"
        rel="noopener"
        variant="ghost"
        size="sm"
        aria-label={gettext("View public site")}
        title={gettext("View public site")}
        data-group-public-link
      >
        <.icon name="hero-arrow-top-right-on-square" class="w-4 h-4" />
        <span class="hidden lg:inline">{gettext("Public")}</span>
      </.button>
      <.button
        type="button"
        variant="ghost"
        size="sm"
        class="hidden lg:inline-flex"
        phx-click="refresh"
        phx-disable-with={gettext("Refreshing…")}
        aria-label={gettext("Refresh")}
        title={gettext("Refresh")}
      >
        <.icon name="hero-arrow-path" class="w-4 h-4" />
        <span class="hidden lg:inline">{gettext("Refresh")}</span>
      </.button>
      <.button
        navigate={Routes.path("/admin/publishing/categories/#{@group_slug}")}
        variant="ghost"
        size="sm"
        aria-label={gettext("Categories")}
        title={gettext("Categories")}
      >
        <.icon name="hero-tag" class="w-4 h-4" />
        <span class="hidden sm:inline">{gettext("Categories")}</span>
      </.button>
      <.button
        :if={@can_manage_groups}
        navigate={Routes.path("/admin/publishing/edit-group/#{@group_slug}")}
        variant="ghost"
        size="sm"
        aria-label={gettext("Settings")}
        title={gettext("Settings")}
      >
        <.icon name="hero-cog-6-tooth" class="w-4 h-4" />
        <span class="hidden sm:inline">{gettext("Settings")}</span>
      </.button>
    </div>
    """
  end

  defp create_post_button(assigns) do
    ~H"""
    <.button
      type="button"
      size="sm"
      phx-click="create_post"
      phx-disable-with={gettext("Creating…")}
      data-create-post
      aria-label={gettext("Create Post")}
    >
      <%!-- Icon only on a phone: the label took the width the post filter
        beside it needs. --%>
      <.icon name="hero-plus" class="w-4 h-4" />
      <span class="hidden sm:inline">{gettext("Create Post")}</span>
    </.button>
    """
  end

  @doc """
  One post in the admin list, a `<tr>` of core's `table_default`: the
  title with a meta line (version, date, last change and editor, views,
  public address) and, on a site with more than one language, the post's
  languages under it; its status badge; and the ⋮ row
  menu (`table_row_menu`) that holds every action on the post — open,
  preview, view on the site, the status changes, and trash or restore,
  destructive last after a divider. The row is flagged
  `data-row-menu-context`, so a right-click anywhere on it opens the same
  menu at the pointer.

  Whoever is in the post's editor (`editors`, `PostEditors.post_people/2`)
  shows as faces beside the language they are editing, on the language
  line (through core's `language_switcher` `:item_extra` slot); someone in
  a language the line does not show sits at its end with that language's
  code. With no language line (a one-language site, a post in one
  language) the faces sit beside the title; on a core whose switcher has
  no `:item_extra` slot they do too, followed by "editing now". The
  `:presence` slot, when given, also renders beside the title.
  """
  attr :post, :map, required: true
  attr :trashed, :boolean, default: false
  attr :edit_url, :string, required: true
  attr :overview_url, :string, default: nil, doc: "the post's admin overview page"
  attr :preview_url, :string, default: nil, doc: "the post's admin preview page"
  attr :public_path, :string, default: nil

  attr :public_url, :string,
    default: nil,
    doc: "the post's public address, nil when it has none (`PublicUrl`)"

  attr :date_text, :string, default: nil
  attr :activity, :map, default: nil, doc: "`%{updated_at:, editor:}` or nil"
  attr :views, :integer, default: nil
  attr :languages, :list, default: []

  attr :show_languages, :boolean,
    default: true,
    doc: "false on a one-language site: no language switcher on the row"

  attr :scope, :any, default: nil, doc: "the viewer's scope (Gravatar needs `users` access)"

  attr :featured_highlighted, :boolean,
    default: true,
    doc: "the group's \"Highlight featured posts\" setting (`featured_enabled`)"

  attr :editors, :list,
    default: [],
    doc:
      "who is in the post's editor, one entry per person and language (`PostEditors.post_people/2`)"

  slot :presence

  def post_row(assigns) do
    post = assigns.post

    {display_version, _status, _label} =
      if Constants.slug_mode?(post.mode), do: get_display_version(post), else: {nil, nil, nil}

    status = post.metadata.status

    assigns =
      assigns
      |> assign(:status, status)
      |> assign(:published, Constants.published?(status))
      |> assign(:status_menus, status_menus?())
      |> assign(:title, post.metadata.title || gettext("Untitled post"))
      |> assign(:featured, featured?(post))
      |> assign(:display_version, display_version)
      |> assign(:version_count, length(Map.get(post, :available_versions) || []))
      |> assign(:editor, assigns.activity && assigns.activity[:editor])
      |> assign(:updated_at, assigns.activity && assigns.activity[:updated_at])
      |> assign_editor_places()

    ~H"""
    <.table_default_row data-post-row={@post.uuid} data-row-menu-context>
      <.table_default_cell lead>
        <div class="flex items-center gap-2 min-w-0">
          <%= if @trashed do %>
            <span
              class="text-lg font-semibold leading-snug min-w-0 line-clamp-2 [overflow-wrap:anywhere] sm:line-clamp-none sm:truncate text-base-content/70"
              title={@title}
            >
              {@title}
            </span>
          <% else %>
            <.link
              navigate={@edit_url}
              class="text-lg font-semibold leading-snug min-w-0 line-clamp-2 [overflow-wrap:anywhere] sm:line-clamp-none sm:truncate link link-hover"
              title={@title}
              data-post-title
            >
              {@title}
            </.link>
          <% end %>
          <%!-- Featured: a star, its meaning (and the group's setting, when
            that is off) in the tooltip. --%>
          <span
            :if={@featured}
            class={[
              "inline-flex shrink-0",
              if(@featured_highlighted, do: "text-warning", else: "text-base-content/40")
            ]}
            title={featured_title(@featured_highlighted)}
            data-post-featured
          >
            <.icon name="hero-star-solid" class="w-4 h-4" />
            <span class="sr-only">{gettext("Featured")}</span>
          </span>
          <span
            :if={@post[:access_protected]}
            class="badge badge-xs badge-warning gap-1 shrink-0"
            title={gettext("Only some readers can open this post")}
            data-access-lock
          >
            <.icon name="hero-lock-closed" class="w-3 h-3" /> {gettext("Protected")}
          </span>
          <PostEditors.title_faces
            :if={@title_faces?}
            people={@editors}
            post_uuid={@post.uuid}
            scope={@scope}
            caption={@title_caption?}
            languages={@show_languages}
          />
          {render_slot(@presence)}
        </div>
        <div class="mt-1 flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-base-content/60">
          <%!-- Slug-mode posts are versioned: the version on show (the live
            one when there is one) and how many there are. --%>
          <span :if={@display_version} class="inline-flex items-center gap-1" data-post-version>
            <span class="font-mono">v{@display_version}</span>
            <span :if={@version_count > 1} class="text-base-content/50">
              ({ngettext("%{count} version", "%{count} versions", @version_count,
                count: @version_count
              )})
            </span>
          </span>
          <span :if={@date_text} class="inline-flex items-center gap-1">
            <.icon name="hero-calendar" class="w-3.5 h-3.5" /> {@date_text}
          </span>
          <span :if={@updated_at} class="inline-flex items-center gap-1" data-post-updated>
            <.icon name="hero-clock" class="w-3.5 h-3.5" />
            {gettext("Updated")} <.time_ago datetime={@updated_at} class="" />
          </span>
          <%!-- A div: the avatar is a block. Gravatar is asked only for a
                viewer who may see users, as with the presence faces. --%>
          <div
            :if={@editor}
            class="inline-flex items-center gap-1 min-w-0"
            title={gettext("Last edited by %{name}", name: User.display_name(@editor))}
            data-post-editor
          >
            <.user_avatar
              user={@editor}
              size="xs"
              gravatar={Scope.has_module_access?(@scope, "users")}
            />
            <span class="truncate max-w-40">{User.display_name(@editor)}</span>
          </div>
          <span :if={@views} class="inline-flex items-center gap-1">
            <.icon name="hero-eye" class="w-3.5 h-3.5" /> {@views}
          </span>
          <a
            :if={@published and not @trashed and @public_url}
            href={@public_url}
            target="_blank"
            rel="noopener"
            class="inline-flex items-center gap-1 min-w-0 link link-hover font-mono"
            title={@public_url}
            data-post-public-link
          >
            <.icon name="hero-arrow-top-right-on-square" class="w-3.5 h-3.5 shrink-0" />
            <span class="truncate max-w-[60vw] sm:max-w-md xl:max-w-xl" data-post-public-path>
              {@public_path}
            </span>
          </a>
        </div>
        <%!-- The post's languages, under the meta line across the whole
          cell, wrapping as a line of text does (as before the table
          revamp); dimmed and inert in the trash. None on a one-language
          site. Core's `:xs` switcher (12px, the meta line's size): the
          title (`text-lg`) stays the most prominent line of the row. --%>
        <div
          :if={@show_languages and @languages != []}
          class={[
            "mt-2 flex flex-wrap items-center gap-x-3 gap-y-1",
            @trashed && "opacity-60 pointer-events-none"
          ]}
          data-post-languages
        >
          <%= cond do %>
            <% @trashed -> %>
              <.language_switcher
                languages={@languages}
                show_status={true}
                show_add={false}
                size={:xs}
              />
            <% @language_faces? -> %>
              <%!-- Each editor's face beside the language they are in. --%>
              <PostEditors.switcher_with_extra
                languages={@languages}
                switcher={%{show_status: true, show_add: true, on_click: "language_action", size: :xs}}
              >
                <:item_extra :let={lang}>
                  <PostEditors.language_faces
                    people={PostEditors.in_language(@editors, lang.code)}
                    language={lang.code}
                    scope={@scope}
                  />
                </:item_extra>
              </PostEditors.switcher_with_extra>
              <PostEditors.language_faces
                :for={{language, people} <- @editors_elsewhere}
                people={people}
                language={language}
                scope={@scope}
                show_code
              />
            <% true -> %>
              <.language_switcher
                languages={@languages}
                show_status={true}
                show_add={true}
                on_click="language_action"
                size={:xs}
              />
          <% end %>
        </div>
      </.table_default_cell>

      <.table_default_cell>
        <%!-- A badge, as on the kit's other lists. Core colours "deleted" as
          an error, which a trashed post is. On a core with the row value
          picker the badge opens the statuses (everything on a row
          clickable, the boss 2026-11-02); on an older one it is plain and
          the status changes are items of the row menu. --%>
        <span data-post-status={if @trashed, do: "trashed", else: @status}>
          <.status_badge
            :if={@trashed}
            status="deleted"
            label={status_label("trashed")}
            size={:sm}
          />
          <%= cond do %>
            <% @trashed -> %>
            <% @status_menus -> %>
              <.core_row_menu
                id={"post-status-#{@post.uuid}"}
                label={gettext("Change status")}
                data-post-status-menu
              >
                <:trigger>
                  <.status_badge status={@status} label={status_label(@status)} size={:sm} />
                </:trigger>
                <.status_choices post={@post} status={@status} />
              </.core_row_menu>
            <% true -> %>
              <.status_badge status={@status} label={status_label(@status)} size={:sm} />
          <% end %>
        </span>
      </.table_default_cell>

      <.table_default_cell class="text-right">
        <.table_row_menu id={"post-menu-#{@post.uuid}"} label={gettext("Post actions")}>
          <%= if @trashed do %>
            <.table_row_menu_button
              phx-click="restore_post"
              phx-value-uuid={@post[:uuid]}
              phx-disable-with={gettext("Restoring…")}
              data-confirm={
                @post[:live_version] &&
                  gettext(
                    "This post has a live version: restoring it puts it back on the public site. Restore?"
                  )
              }
              icon="hero-arrow-uturn-left"
              label={gettext("Restore")}
              variant="success"
            />
          <% else %>
            <.table_row_menu_link navigate={@edit_url} icon="hero-pencil-square" label={gettext("Edit")} />
            <.table_row_menu_link
              :if={@overview_url}
              navigate={@overview_url}
              icon="hero-document-text"
              label={gettext("Overview")}
            />
            <.table_row_menu_link
              :if={@preview_url}
              navigate={@preview_url}
              icon="hero-eye"
              label={gettext("Preview")}
            />
            <.table_row_menu_link
              :if={@published and @public_url}
              href={@public_url}
              target="_blank"
              rel="noopener"
              icon="hero-arrow-top-right-on-square"
              label={gettext("View on site")}
              data-post-menu-public
            />
            <.table_row_menu_divider />
            <.table_row_menu_button
              phx-click="set_featured"
              phx-value-uuid={@post[:uuid]}
              phx-value-featured={to_string(not @featured)}
              title={if not @featured_highlighted, do: featured_off_note()}
              icon={if @featured, do: "hero-star-solid", else: "hero-star"}
              label={if @featured, do: gettext("Unfeature"), else: gettext("Feature")}
              data-post-feature-toggle={if @featured, do: "off", else: "on"}
            />
            <.core_submenu
              :if={@status_menus}
              label={gettext("Change status")}
              icon="hero-arrow-path"
            >
              <.status_choices post={@post} status={@status} />
            </.core_submenu>
            <.table_row_menu_button
              :if={not @status_menus and not @published}
              phx-click="change_status"
              phx-value-uuid={@post[:uuid]}
              phx-value-status="published"
              icon="hero-globe-alt"
              label={gettext("Publish")}
              variant="success"
            />
            <.table_row_menu_button
              :if={not @status_menus and @status != "draft"}
              phx-click="change_status"
              phx-value-uuid={@post[:uuid]}
              phx-value-status="draft"
              icon="hero-pencil"
              label={if @published, do: gettext("Unpublish"), else: gettext("Move to drafts")}
            />
            <.table_row_menu_button
              :if={not @status_menus and @status != "archived"}
              phx-click="change_status"
              phx-value-uuid={@post[:uuid]}
              phx-value-status="archived"
              icon="hero-archive-box"
              label={gettext("Archive")}
            />
            <.table_row_menu_divider />
            <.table_row_menu_button
              phx-click="trash_post"
              phx-value-uuid={@post[:uuid]}
              phx-disable-with={gettext("Trashing…")}
              data-confirm={gettext("Move this post to trash?")}
              icon="hero-trash"
              label={gettext("Move to trash")}
              variant="error"
            />
          <% end %>
        </.table_row_menu>
      </.table_default_cell>
    </.table_default_row>
    """
  end

  # The version readers see decides: the live one when the post has one
  # (`:live_featured`, set beside `:live_version` by the admin list), else
  # the newest revision the row maps.
  defp featured?(%{live_featured: featured}) when is_boolean(featured), do: featured
  defp featured?(post), do: get_in(post, [:metadata, :featured]) == true

  defp featured_title(true),
    do: gettext("Featured: pinned to the top of the group's public listing and shown larger")

  defp featured_title(false), do: gettext("Featured") <> ". " <> featured_off_note()

  # ── The row value picker (core's `table_row_menu` `:trigger` slot,
  # `table_row_menu_submenu/1`, `table_row_menu_choice/1`) ───────────────
  #
  # Core 3.7 (this module's floor) has none of them, so they are detected at
  # runtime and called through `apply/3`: a direct call, or a `:trigger`
  # slot on `<.table_row_menu>`, would not compile warning-free against an
  # older core. The three arrived together, so the two functions stand for
  # the slot as well. Without them the badge is plain and the ⋮ menu keeps
  # its flat Publish / Unpublish / Archive items.
  @row_menu PhoenixKitWeb.Components.Core.TableRowMenu
  @status_choices ~w(published draft archived)

  # Where a row shows who is editing it. On the language line, beside each
  # language, when the line shows (two languages or more: core's inline
  # switcher hides a lone one) and core's switcher has the `:item_extra`
  # slot; else beside the title.
  defp assign_editor_places(assigns) do
    line? = assigns.show_languages and length(assigns.languages) > 1
    slot? = language_slot?()
    on_line? = line? and slot?
    # Nobody edits a trashed post.
    anyone? = assigns.editors != [] and not assigns.trashed
    codes = Enum.map(assigns.languages, &LanguageSwitcher.lang_code/1)

    assigns
    |> assign(:language_faces?, on_line? and anyone?)
    |> assign(:title_faces?, not on_line? and anyone?)
    # "editing now" only where it always was: a several-language site on a
    # core without the slot.
    |> assign(:title_caption?, assigns.show_languages and not slot?)
    |> assign(
      :editors_elsewhere,
      if(on_line?, do: PostEditors.outside_languages(assigns.editors, codes), else: [])
    )
  end

  @doc false
  # Kept for callers and tests that asked the list page; the check lives
  # with the faces in `PostEditors`.
  @spec language_slot?() :: boolean()
  defdelegate language_slot?, to: PostEditors

  @doc false
  @spec status_menus?() :: boolean()
  def status_menus? do
    Code.ensure_loaded?(@row_menu) and
      function_exported?(@row_menu, :table_row_menu_submenu, 1) and
      function_exported?(@row_menu, :table_row_menu_choice, 1)
  end

  # Called through `apply/3`, so core's attribute defaults (filled in at a
  # compiled call site) are given here.
  defp core(fun, assigns), do: apply(@row_menu, fun, [assigns])

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :rest, :global
  slot :trigger, required: true
  slot :inner_block, required: true

  defp core_row_menu(assigns) do
    # `data-post-status-menu` and the like go on a wrapper span: core's
    # menu takes no global attributes.
    ~H"""
    <span class="inline-flex" {@rest}>
      {core(:table_row_menu, %{
        __changed__: nil,
        id: @id,
        label: @label,
        mode: "dropdown",
        class: nil,
        trigger_class: nil,
        trigger_size: "xs",
        trigger: @trigger,
        inner_block: @inner_block
      })}
    </span>
    """
  end

  attr :label, :string, required: true
  attr :icon, :string, default: nil
  slot :inner_block, required: true

  defp core_submenu(assigns) do
    ~H"""
    {core(:table_row_menu_submenu, %{
      __changed__: nil,
      label: @label,
      icon: @icon,
      variant: "default",
      class: nil,
      inner_block: @inner_block
    })}
    """
  end

  attr :post, :map, required: true
  attr :status, :string, required: true

  # Published / Draft / Archived, the dot in the badge's colour (core's
  # `status_badge`: success, warning, ghost), the current one ticked.
  defp status_choices(assigns) do
    assigns = assign(assigns, :choices, @status_choices)

    ~H"""
    <%= for choice <- @choices do %>
      {core(:table_row_menu_choice, %{
        __changed__: nil,
        label: status_label(choice),
        dot_class: status_dot_class(choice),
        selected: choice == @status,
        disabled: false,
        rest: %{
          "phx-click": "change_status",
          "phx-value-uuid": @post[:uuid],
          "phx-value-status": choice,
          "data-post-status-choice": choice
        }
      })}
    <% end %>
    """
  end

  defp status_dot_class("published"), do: "bg-success"
  defp status_dot_class("draft"), do: "bg-warning"
  defp status_dot_class(_), do: "bg-base-content/30"
end
