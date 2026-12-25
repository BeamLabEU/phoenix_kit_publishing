defmodule PhoenixKit.Modules.Publishing.Web.Settings do
  @moduledoc """
  Admin configuration for publishing groups.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitPublishing.Gettext

  require Logger

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Access
  alias PhoenixKit.Modules.Publishing.Collab
  alias PhoenixKit.Modules.Publishing.Errors
  alias PhoenixKit.Modules.Publishing.ListingCache
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub
  alias PhoenixKit.Modules.Publishing.Renderer
  alias PhoenixKit.Modules.Publishing.SiteSettings
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Routes

  alias PhoenixKit.Modules.Publishing.LanguageHelpers

  # Settings keys
  @memory_cache_key "publishing_memory_cache_enabled"
  @render_cache_key "publishing_render_cache_enabled"
  @show_language_switcher_key "publishing_show_language_switcher"
  @render_og_tags_key "publishing_render_og_tags"
  @admin_edit_button_key "publishing_show_admin_edit_button"
  @feeds_enabled_key "publishing_feeds_enabled"
  @sitemap_refresh_key "publishing_sitemap_refresh"
  @render_jsonld_key "publishing_render_jsonld"
  @unique_views_key "publishing_unique_views"
  @slug_style_key "publishing_slug_style"
  @valid_slug_styles ~w(transliterate unicode ascii)
  @pagination_style_key "publishing_pagination_style"
  @access_forbidden_key "publishing_access_forbidden_status"

  # The settings strip. Tabs are `patch` links carrying `?tab=`, so a reload,
  # the back button and a deep link from the docs all land on the same
  # panel; an unknown or missing value falls back to the first tab rather
  # than hiding every panel.
  @settings_tabs ~w(general listing_cache render_cache)
  @default_settings_tab "general"

  @impl true
  def mount(_params, _session, socket) do
    if Access.can_change_settings?(Access.scope(socket)) do
      {:ok, mount_page(socket)}
    else
      {:ok,
       socket
       |> put_flash(
         :error,
         gettext("You don't have permission to change the Publishing settings")
       )
       |> push_navigate(to: Routes.path("/admin"))}
    end
  end

  defp mount_page(socket) do
    # Subscribe to group changes for live updates. All DB-backed reads
    # live in `handle_params/3` (PR #9 follow-up — Phoenix iron law:
    # mount runs twice per page load, handle_params once).
    if connected?(socket) do
      PublishingPubSub.subscribe_to_groups()
    end

    socket =
      socket
      |> assign(:page_title, gettext("Publishing"))
      |> assign(
        :page_subtitle,
        gettext("Public pages, feeds, protected posts and caches")
      )
      |> assign(:page_section, gettext("Settings"))
      |> assign(:page_section_path, Routes.path("/admin/settings"))
      |> assign(:active_tab, @default_settings_tab)
      |> assign(:current_path, Routes.path("/admin/settings/publishing"))

    socket
  end

  @impl true
  def handle_params(params, _uri, socket) do
    cache_groups = db_groups_to_maps()

    socket =
      socket
      |> assign(:active_tab, settings_tab(params["tab"]))
      |> assign(:project_title, SiteSettings.project_title())
      |> assign(:module_enabled, Publishing.enabled?())
      |> assign(:cache_groups, cache_groups)
      |> assign(:default_language_no_prefix, LanguageHelpers.default_language_no_prefix?())
      # One enabled language: no prefix to drop and no switcher to show, so
      # the two language rows (and their notes) are left out.
      |> assign(:multilingual?, not LanguageHelpers.single_language_mode?())
      |> assign(
        :show_language_switcher,
        Settings.get_boolean_setting(@show_language_switcher_key, true)
      )
      |> assign(
        :render_og_tags,
        Settings.get_boolean_setting(@render_og_tags_key, true)
      )
      |> assign(
        :show_admin_edit_button,
        Settings.get_boolean_setting(@admin_edit_button_key, false)
      )
      |> assign(:feeds_enabled, Settings.get_boolean_setting(@feeds_enabled_key, true))
      |> assign(:live_editing, Collab.enabled?())
      |> assign(:live_editing_by_config, Collab.enabled_by_config?())
      |> assign(
        :access_forbidden_status,
        Settings.get_setting_cached(@access_forbidden_key, "404")
      )
      |> assign(:sitemap_refresh, Settings.get_boolean_setting(@sitemap_refresh_key, true))
      |> assign(:render_jsonld, Settings.get_boolean_setting(@render_jsonld_key, true))
      |> assign(:unique_views, Settings.get_boolean_setting(@unique_views_key, true))
      |> assign(:slug_style, Settings.get_setting_cached(@slug_style_key, "transliterate"))
      |> assign(
        :pagination_style,
        PublishingHTML.pagination_style(
          Settings.get_setting_cached(@pagination_style_key, "numbered")
        )
      )
      |> assign_numbers()
      |> assign(
        :memory_cache_enabled,
        Settings.get_setting_cached(@memory_cache_key, "true") == "true"
      )
      |> assign(
        :render_cache_enabled,
        Settings.get_setting_cached(@render_cache_key, "true") == "true"
      )
      |> assign(:cache_status, build_cache_status(cache_groups))
      |> assign(:render_cache_stats, get_render_cache_stats())
      |> assign(:render_cache_per_group, build_render_cache_per_group(cache_groups))

    {:noreply, socket}
  end

  @impl true
  def terminate(_reason, _socket) do
    # Phoenix.PubSub auto-cleans on process exit; explicit unsubscribe
    # keeps the subscribe / unsubscribe sites paired in code review.
    PublishingPubSub.unsubscribe_from_groups()
    :ok
  end

  # Every event on this page writes a setting or touches a cache, so one
  # check covers them all: `publishing.settings`, re-asked on each event
  # rather than trusted from mount.
  @impl true
  def handle_event(event, params, socket) do
    if Access.can_change_settings?(Access.scope(socket)) do
      settings_event(event, params, socket)
    else
      {:noreply,
       put_flash(
         socket,
         :error,
         gettext("You don't have permission to change the Publishing settings")
       )}
    end
  end

  defp settings_event("regenerate_cache", %{"slug" => slug}, socket) do
    case ListingCache.regenerate(slug) do
      :ok ->
        {:noreply,
         socket
         |> assign(:cache_status, build_cache_status(socket.assigns.cache_groups))
         |> put_flash(:info, gettext("Cache regenerated for %{group}", group: slug))}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Couldn't regenerate the cache for this group.") <>
             " " <> Errors.message(reason)
         )}
    end
  end

  defp settings_event("invalidate_cache", %{"slug" => slug}, socket) do
    ListingCache.invalidate(slug)

    {:noreply,
     socket
     |> assign(:cache_status, build_cache_status(socket.assigns.cache_groups))
     |> put_flash(:info, gettext("Cache cleared for %{group}", group: slug))}
  end

  defp settings_event("regenerate_all_caches", _params, socket) do
    results =
      Enum.map(socket.assigns.cache_groups, fn group ->
        {group["slug"], ListingCache.regenerate(group["slug"])}
      end)

    success_count = Enum.count(results, fn {_, result} -> result == :ok end)
    failed_count = length(results) - success_count

    flash =
      if failed_count == 0,
        do:
          {:info,
           ngettext("Regenerated %{count} cache", "Regenerated %{count} caches", success_count)},
        else:
          {:error,
           ngettext(
             "Regenerated %{count} of %{total} caches; the others failed",
             "Regenerated %{count} of %{total} caches; the others failed",
             success_count,
             total: length(results)
           )}

    {kind, message} = flash

    {:noreply,
     socket
     |> assign(:cache_status, build_cache_status(socket.assigns.cache_groups))
     |> put_flash(kind, message)}
  end

  defp settings_event("toggle_memory_cache", _params, socket) do
    new_value = !socket.assigns.memory_cache_enabled

    case Settings.update_setting(@memory_cache_key, to_string(new_value)) do
      {:ok, _} ->
        # If disabling memory cache, erase ALL listing-cache entries (every group +
        # both persistent_term prefixes) on every node, so a later re-enable can't
        # serve stale pre-disable data. The old loop only cleared the posts key for
        # the groups it happened to have loaded (L7), and a local-only erase left
        # each peer node's listings in place.
        if !new_value, do: ListingCache.invalidate_all()

        {:noreply,
         socket
         |> assign(:memory_cache_enabled, new_value)
         |> assign(:cache_status, build_cache_status(socket.assigns.cache_groups))
         |> put_flash(:info, memory_cache_toggle_message(new_value))}

      {:error, _} ->
        write_failed(socket)
    end
  end

  defp settings_event("toggle_show_language_switcher", _params, socket) do
    new_value = !socket.assigns.show_language_switcher

    case Settings.update_boolean_setting(@show_language_switcher_key, new_value) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:show_language_switcher, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do:
               gettext(
                 "In-page language switcher enabled — publishing pages will render their own switcher"
               ),
             else:
               gettext(
                 "In-page language switcher disabled — host layout / custom switcher should render translations"
               )
           )
         )}

      {:error, _} ->
        write_failed(socket)
    end
  end

  defp settings_event("toggle_render_og_tags", _params, socket) do
    new_value = !socket.assigns.render_og_tags

    case Settings.update_boolean_setting(@render_og_tags_key, new_value) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:render_og_tags, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do:
               gettext(
                 "In-page OpenGraph tags enabled — publishing pages will render their own social meta tags"
               ),
             else:
               gettext(
                 "In-page OpenGraph tags disabled — your host layout should render the forwarded :og assign in <head>"
               )
           )
         )}

      {:error, _} ->
        write_failed(socket)
    end
  end

  defp settings_event("toggle_show_admin_edit_button", _params, socket) do
    new_value = !socket.assigns.show_admin_edit_button

    case Settings.update_boolean_setting(@admin_edit_button_key, new_value) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:show_admin_edit_button, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do:
               gettext(
                 "In-page Edit button enabled — admins will see it on listing and post pages"
               ),
             else:
               gettext(
                 "In-page Edit button disabled — admins reach the editor only if your layout shows the Edit entry (for example in the account menu)"
               )
           )
         )}

      {:error, _} ->
        write_failed(socket)
    end
  end

  defp settings_event("toggle_sitemap_refresh", _params, socket) do
    new_value = !socket.assigns.sitemap_refresh

    case Settings.update_boolean_setting(@sitemap_refresh_key, new_value) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:sitemap_refresh, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("The sitemap regenerates shortly after a post goes live or leaves"),
             else: gettext("Publishing no longer asks for a sitemap regeneration")
           )
         )}

      {:error, _} ->
        write_failed(socket)
    end
  end

  defp settings_event("toggle_live_editing", _params, socket) do
    new_value = !socket.assigns.live_editing

    case Settings.update_boolean_setting(Collab.setting_key(), new_value) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:live_editing, Collab.enabled?())
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("Simultaneous editing on — editors share each document's text live"),
             else:
               gettext(
                 "Simultaneous editing off — a save over text somebody else saved meanwhile is refused and kept"
               )
           )
         )}

      {:error, _} ->
        write_failed(socket)
    end
  end

  defp settings_event("toggle_feeds_enabled", _params, socket) do
    new_value = !socket.assigns.feeds_enabled

    case Settings.update_boolean_setting(@feeds_enabled_key, new_value) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:feeds_enabled, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("RSS feeds enabled — every group serves /<group>/feed.xml"),
             else: gettext("RSS feeds disabled — feed URLs return 404")
           )
         )}

      {:error, _} ->
        write_failed(socket)
    end
  end

  defp settings_event("toggle_render_jsonld", _params, socket) do
    new_value = !socket.assigns.render_jsonld

    case Settings.update_boolean_setting(@render_jsonld_key, new_value) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:render_jsonld, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("JSON-LD structured data enabled on post pages"),
             else: gettext("JSON-LD structured data disabled")
           )
         )}

      {:error, _} ->
        write_failed(socket)
    end
  end

  defp settings_event("toggle_unique_views", _params, socket) do
    new_value = !socket.assigns.unique_views

    case Settings.update_boolean_setting(@unique_views_key, new_value) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:unique_views, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("Unique views enabled — one view per visitor per post per day"),
             else: gettext("Unique views disabled — every page open counts")
           )
         )}

      {:error, _} ->
        write_failed(socket)
    end
  end

  defp settings_event("change_slug_style", %{"slug_style" => style}, socket)
       when style in @valid_slug_styles do
    case Settings.update_setting(@slug_style_key, style) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:slug_style, style)
         |> put_flash(
           :info,
           gettext("Slug style updated to %{style}", style: slug_style_label(style))
         )}

      {:error, _} ->
        write_failed(socket)
    end
  end

  defp settings_event("change_slug_style", _params, socket), do: {:noreply, socket}

  defp settings_event("change_pagination_style", %{"pagination_style" => style}, socket) do
    if style in PublishingHTML.pagination_styles() do
      case Settings.update_setting(@pagination_style_key, style) do
        {:ok, _} ->
          {:noreply,
           socket
           |> assign(:pagination_style, style)
           |> put_flash(:info, gettext("Pagination style updated"))}

        {:error, _} ->
          write_failed(socket)
      end
    else
      {:noreply, socket}
    end
  end

  defp settings_event("change_pagination_style", _params, socket), do: {:noreply, socket}

  defp settings_event("change_access_forbidden_status", %{"status" => status}, socket)
       when status in ["404", "403"] do
    case Settings.update_setting(@access_forbidden_key, status) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:access_forbidden_status, status)
         |> put_flash(:info, gettext("Access setting updated"))}

      {:error, _} ->
        write_failed(socket)
    end
  end

  defp settings_event("change_access_forbidden_status", _params, socket), do: {:noreply, socket}

  # Numbers that were previously not settable at all. `posts_per_page`
  # is the sharpest case: the reader was already there in the code, so the
  # setting existed and simply had no control — changing it meant editing the
  # settings table by hand.
  #
  # One handler for all of them, keyed by field, because they differ only in
  # their bounds. Values are clamped rather than rejected: a number typed into
  # a box is a preference, and refusing it outright over a typo helps nobody.
  @number_settings %{
    "publishing_posts_per_page" => {1, 200, 20},
    "publishing_access_grant_days" => {1, 365, 30},
    "publishing_reading_wpm" => {50, 1000, 200}
  }

  defp settings_event("change_number_setting", %{"field" => field, "value" => value}, socket)
       when is_map_key(@number_settings, field) do
    {min, max, default} = Map.fetch!(@number_settings, field)

    number =
      case Integer.parse(to_string(value)) do
        {n, _} -> n |> max(min) |> min(max)
        :error -> default
      end

    case Settings.update_setting(field, to_string(number)) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign_numbers()
         |> put_flash(:info, gettext("Setting updated"))}

      {:error, _} ->
        write_failed(socket)
    end
  end

  defp settings_event("change_number_setting", _params, socket), do: {:noreply, socket}

  defp settings_event("clear_render_cache", _params, socket) do
    Renderer.clear_all_cache()

    {:noreply,
     socket
     |> assign(:render_cache_stats, get_render_cache_stats())
     |> put_flash(:info, gettext("Render cache cleared"))}
  end

  defp settings_event("clear_group_render_cache", %{"slug" => slug}, socket) do
    case Renderer.clear_group_cache(slug) do
      {:ok, count} ->
        {:noreply,
         socket
         |> assign(:render_cache_stats, get_render_cache_stats())
         |> put_flash(
           :info,
           ngettext(
             "Cleared %{count} cached post for %{group}",
             "Cleared %{count} cached posts for %{group}",
             count,
             group: slug
           )
         )}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Couldn't clear the cache for this group.") <> " " <> Errors.message(reason)
         )}
    end
  end

  defp settings_event("toggle_render_cache", _params, socket) do
    new_value = !socket.assigns.render_cache_enabled

    case Settings.update_setting(@render_cache_key, to_string(new_value)) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:render_cache_enabled, new_value)
         |> put_flash(:info, render_cache_toggle_message(new_value))}

      {:error, _} ->
        write_failed(socket)
    end
  end

  defp settings_event("toggle_group_render_cache", %{"slug" => slug}, socket) do
    # Use Renderer helper to get the new key for writes
    per_group_key = Renderer.per_group_cache_key(slug)
    current_value = Renderer.group_render_cache_enabled?(slug)
    new_value = !current_value

    case Settings.update_setting(per_group_key, to_string(new_value)) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(
           :render_cache_per_group,
           build_render_cache_per_group(socket.assigns.cache_groups)
         )
         |> put_flash(:info, render_cache_group_toggle_message(slug, new_value))}

      {:error, _} ->
        write_failed(socket)
    end
  end

  # A write the settings table refused: the page keeps showing the stored value.
  defp write_failed(socket) do
    {:noreply,
     put_flash(socket, :error, gettext("Couldn't save this setting. Please try again."))}
  end

  # ============================================================================
  # PubSub Handlers - Live updates when groups change elsewhere
  # ============================================================================

  @impl true
  def handle_info({:group_created, _group}, socket) do
    {:noreply, refresh_groups(socket)}
  end

  def handle_info({:group_deleted, _slug}, socket) do
    {:noreply, refresh_groups(socket)}
  end

  def handle_info({:group_updated, _group}, socket) do
    {:noreply, refresh_groups(socket)}
  end

  def handle_info(msg, socket) do
    Logger.debug("Publishing settings ignoring message: #{inspect(msg)}")
    {:noreply, socket}
  end

  defp assign_numbers(socket) do
    Enum.reduce(@number_settings, socket, fn {key, {_min, _max, default}}, acc ->
      assign(acc, String.to_atom(key), number_setting(key, default))
    end)
  end

  defp number_setting(key, default) do
    case Settings.get_setting_cached(key, nil) do
      nil ->
        default

      value when is_integer(value) ->
        value

      value when is_binary(value) ->
        case Integer.parse(value) do
          {n, _} -> n
          :error -> default
        end

      _ ->
        default
    end
  end

  defp refresh_groups(socket) do
    groups = db_groups_to_maps()

    socket
    |> assign(:cache_groups, groups)
    |> assign(:cache_status, build_cache_status(groups))
    |> assign(:render_cache_per_group, build_render_cache_per_group(groups))
  end

  defp slug_style_label("unicode"), do: gettext("Unicode")
  defp slug_style_label("ascii"), do: gettext("ASCII only")
  defp slug_style_label(_), do: gettext("Transliterate")

  defp db_groups_to_maps do
    Publishing.list_groups()
  end

  defp memory_cache_toggle_message(true), do: gettext("Memory cache enabled")
  defp memory_cache_toggle_message(false), do: gettext("Memory cache disabled")

  defp render_cache_toggle_message(true), do: gettext("Render cache enabled")
  defp render_cache_toggle_message(false), do: gettext("Render cache disabled")

  defp render_cache_group_toggle_message(slug, true),
    do: gettext("Render cache for %{group} enabled", group: slug)

  defp render_cache_group_toggle_message(slug, false),
    do: gettext("Render cache for %{group} disabled", group: slug)

  # Build cache status for all groups
  defp build_cache_status(groups) do
    Map.new(groups, fn group ->
      slug = group["slug"]
      {slug, get_cache_info(slug)}
    end)
  end

  defp get_cache_info(group_slug) do
    get_cache_info_db(group_slug)
  end

  defp get_cache_info_db(group_slug) do
    in_memory =
      case :persistent_term.get(ListingCache.persistent_term_key(group_slug), :not_found) do
        :not_found -> false
        _ -> true
      end

    post_count =
      case :persistent_term.get(ListingCache.persistent_term_key(group_slug), :not_found) do
        :not_found -> Publishing.group_post_stats(group_slug).posts
        posts -> length(posts)
      end

    %{
      exists: in_memory,
      content_size: 0,
      modified_at: nil,
      post_count: post_count,
      in_memory: in_memory
    }
  end

  defp get_render_cache_stats do
    PhoenixKit.Cache.stats(:publishing_posts)
  rescue
    # `:publishing_posts` cache may not be registered yet (parent app
    # hasn't started PhoenixKit.Cache.Registry, host-app boot ordering).
    # Catch the registry-missing path only; other exceptions propagate so
    # genuine bugs surface as crash reports.
    ArgumentError -> %{hits: 0, misses: 0, puts: 0, invalidations: 0, hit_rate: 0.0}
  end

  defp build_render_cache_per_group(groups) do
    Map.new(groups, fn group ->
      slug = group["slug"]
      {slug, Renderer.group_render_cache_enabled?(slug)}
    end)
  end

  defp settings_tab(tab) when tab in @settings_tabs, do: tab
  defp settings_tab(_tab), do: @default_settings_tab

  # The first tab is the bare page URL, so the address bar stays clean on
  # the default panel and the existing bookmark/sidebar link keeps working.
  defp settings_tab_path(@default_settings_tab), do: Routes.path("/admin/settings/publishing")
  defp settings_tab_path(tab), do: Routes.path("/admin/settings/publishing") <> "?tab=" <> tab

  @impl true
  def render(assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6">
    <div class="max-w-2xl mx-auto space-y-6 min-w-0 w-full" data-settings-page>
      <.nav_tabs
        active_tab={@active_tab}
        variant={:border}
        tabs={[
          %{
            id: "general",
            label: gettext("General"),
            icon: if(@multilingual?, do: "hero-language", else: "hero-cog-6-tooth"),
            patch: settings_tab_path("general")
          },
          %{
            id: "listing_cache",
            label: gettext("Listing Cache"),
            icon: "hero-bolt",
            patch: settings_tab_path("listing_cache")
          },
          %{
            id: "render_cache",
            label: gettext("Render Cache"),
            icon: "hero-document-text",
            patch: settings_tab_path("render_cache")
          }
        ]}
      />

      <div class={@active_tab != "general" && "hidden"}>
      <div class="card bg-base-100 shadow-sm border border-base-200">
        <div class="card-body p-3 sm:p-6 space-y-4">
          <%!-- The tab names the card; no second heading. --%>

          <div
            :if={@multilingual?}
            class="flex items-center justify-between gap-4 p-3 sm:p-4 bg-base-200 rounded-lg"
            id="setting-default-language-no-prefix"
          >
            <div class="flex items-center gap-3">
              <.icon name="hero-link" class="w-5 h-5 text-base-content/70 shrink-0" />
              <div>
                <p class="font-medium">{gettext("Default Language Without Prefix")}</p>
                <p class="text-xs text-base-content/60">
                  <%= if @default_language_no_prefix do %>
                    {gettext(
                      "ON — primary language URLs are prefixless (e.g. /blog/post). Managed on the Languages page."
                    )}
                  <% else %>
                    {gettext(
                      "OFF — primary language URLs include the locale prefix (e.g. /en/blog/post). Managed on the Languages page."
                    )}
                  <% end %>
                </p>
              </div>
            </div>
            <.button
              navigate={Routes.path("/admin/settings/languages")}
              variant="ghost"
              size="sm"
              class="gap-1"
            >
              {gettext("Manage")}
              <.icon name="hero-arrow-top-right-on-square" class="w-3 h-3" />
            </.button>
          </div>

          <div
            :if={@multilingual?}
            class="flex items-center justify-between gap-4 p-3 sm:p-4 bg-base-200 rounded-lg"
            id="setting-language-switcher"
          >
            <div class="flex items-center gap-3">
              <.icon name="hero-language" class="w-5 h-5 text-base-content/70 shrink-0" />
              <div>
                <p class="font-medium">{gettext("In-Page Language Switcher")}</p>
                <p class="text-xs text-base-content/60">
                  {gettext(
                    "Render the language switcher on listing + post pages. Disable when your host layout already provides one."
                  )}
                </p>
              </div>
            </div>
            <input
              type="checkbox"
              aria-label={gettext("In-Page Language Switcher")}
              class="toggle toggle-primary shrink-0"
              checked={@show_language_switcher}
              phx-click="toggle_show_language_switcher"
            />
          </div>

          <div class="flex items-center justify-between gap-4 p-3 sm:p-4 bg-base-200 rounded-lg">
            <div class="flex items-center gap-3">
              <.icon name="hero-share" class="w-5 h-5 text-base-content/70 shrink-0" />
              <div>
                <p class="font-medium">{gettext("In-Page OpenGraph Tags")}</p>
                <p class="text-xs text-base-content/60">
                  {gettext(
                    "Render OpenGraph + Twitter Card meta tags on listing + post pages so link previews work out of the box. Disable when your host layout renders the forwarded :og assign in <head>."
                  )}
                </p>
              </div>
            </div>
            <input
              type="checkbox"
              aria-label={gettext("In-Page OpenGraph Tags")}
              class="toggle toggle-primary shrink-0"
              checked={@render_og_tags}
              phx-click="toggle_render_og_tags"
            />
          </div>

          <div class="flex items-center justify-between gap-4 p-3 sm:p-4 bg-base-200 rounded-lg">
            <div class="flex items-center gap-3">
              <.icon name="hero-pencil-square" class="w-5 h-5 text-base-content/70 shrink-0" />
              <div>
                <p class="font-medium">{gettext("In-Page Edit Button")}</p>
                <p class="text-xs text-base-content/60">
                  {gettext(
                    "Show an Edit button on listing + post pages for admins with Publishing access. Off by default; turn it on if your layout does not show the Edit entry itself (for example in the account menu)."
                  )}
                </p>
              </div>
            </div>
            <input
              type="checkbox"
              aria-label={gettext("In-Page Edit Button")}
              class="toggle toggle-primary shrink-0"
              checked={@show_admin_edit_button}
              phx-click="toggle_show_admin_edit_button"
            />
          </div>

          <div class="flex items-center justify-between gap-4 p-3 sm:p-4 bg-base-200 rounded-lg">
            <div class="flex items-center gap-3">
              <.icon name="hero-users" class="w-5 h-5 text-base-content/70 shrink-0" />
              <div>
                <p class="font-medium">{gettext("Simultaneous editing")}</p>
                <p class="text-xs text-base-content/60">
                  {gettext(
                    "Several people type into one post at once and see each other's edits as they happen. Off: each editor saves its own copy, and a save over text somebody else saved meanwhile is refused and kept."
                  )}
                </p>
                <p :if={@live_editing_by_config} class="text-xs text-warning mt-1">
                  {gettext("Set in the application's configuration, which wins over this switch.")}
                </p>
              </div>
            </div>
            <input
              type="checkbox"
              aria-label={gettext("Simultaneous editing")}
              class="toggle toggle-primary shrink-0"
              checked={@live_editing}
              disabled={@live_editing_by_config}
              phx-click="toggle_live_editing"
            />
          </div>

          <div class="flex items-center justify-between gap-4 p-3 sm:p-4 bg-base-200 rounded-lg">
            <div class="flex items-center gap-3">
              <.icon name="hero-rss" class="w-5 h-5 text-base-content/70 shrink-0" />
              <div>
                <p class="font-medium">{gettext("RSS Feeds")}</p>
                <p class="text-xs text-base-content/60">
                  {gettext(
                    "Serve an RSS 2.0 feed for every group at /<group>/feed.xml (newest 50 published posts, per language)."
                  )}
                </p>
              </div>
            </div>
            <input
              type="checkbox"
              aria-label={gettext("RSS Feeds")}
              class="toggle toggle-primary shrink-0"
              checked={@feeds_enabled}
              phx-click="toggle_feeds_enabled"
            />
          </div>

          <div class="flex items-center justify-between gap-4 p-3 sm:p-4 bg-base-200 rounded-lg">
            <div class="flex items-center gap-3">
              <.icon name="hero-map" class="w-5 h-5 text-base-content/70 shrink-0" />
              <div>
                <p class="font-medium">{gettext("Sitemap refresh")}</p>
                <p class="text-xs text-base-content/60">
                  {gettext(
                    "Regenerate the sitemap about 30 seconds after a post goes live, leaves, or changes its address. Needs the Sitemap module with automatic regeneration on."
                  )}
                </p>
              </div>
            </div>
            <input
              type="checkbox"
              aria-label={gettext("Sitemap refresh")}
              class="toggle toggle-primary shrink-0"
              checked={@sitemap_refresh}
              phx-click="toggle_sitemap_refresh"
            />
          </div>

          <div class="flex items-center justify-between gap-4 p-3 sm:p-4 bg-base-200 rounded-lg">
            <div class="flex items-center gap-3">
              <.icon name="hero-code-bracket" class="w-5 h-5 text-base-content/70 shrink-0" />
              <div>
                <p class="font-medium">{gettext("JSON-LD Structured Data")}</p>
                <p class="text-xs text-base-content/60">
                  {gettext(
                    "Emit a schema.org Article script on post pages for richer search results. Disable if your host builds its own structured data."
                  )}
                </p>
              </div>
            </div>
            <input
              type="checkbox"
              aria-label={gettext("JSON-LD Structured Data")}
              class="toggle toggle-primary shrink-0"
              checked={@render_jsonld}
              phx-click="toggle_render_jsonld"
            />
          </div>

          <div class="flex items-center justify-between gap-4 p-3 sm:p-4 bg-base-200 rounded-lg">
            <div class="flex items-center gap-3">
              <.icon name="hero-eye" class="w-5 h-5 text-base-content/70 shrink-0" />
              <div>
                <p class="font-medium">{gettext("Unique Views")}</p>
                <p class="text-xs text-base-content/60">
                  {gettext(
                    "On: count each visitor once per post per day — by session, else by a keyed hash of the address, so readers sharing one address count once until their browser keeps the marker. Off: count every time the page is opened."
                  )}
                </p>
              </div>
            </div>
            <input
              type="checkbox"
              aria-label={gettext("Unique Views")}
              class="toggle toggle-primary shrink-0"
              checked={@unique_views}
              phx-click="toggle_unique_views"
            />
          </div>

          <div class="flex flex-col gap-3 sm:flex-row sm:items-center justify-between p-3 sm:p-4 bg-base-200 rounded-lg">
            <div class="flex items-center gap-3">
              <.icon name="hero-link" class="w-5 h-5 text-base-content/70 shrink-0" />
              <div>
                <p class="font-medium">{gettext("Slug Style")}</p>
                <p class="text-xs text-base-content/60">
                  {gettext(
                    "How titles in non-Latin scripts (e.g. Cyrillic) are turned into URL slugs."
                  )}
                </p>
              </div>
            </div>
            <%!-- `.select` is `w-full`; the form caps it at daisyUI's own
                  default select width so the row keeps its shape. --%>
            <form id="setting-slug-style" phx-change="change_slug_style" class="w-full max-w-80">
              <.select
                name="slug_style"
                value={@slug_style}
                class="select-sm"
                aria-label={gettext("Slug Style")}
                options={[
                  {gettext("Transliterate — privet"), "transliterate"},
                  {gettext("Unicode — привет"), "unicode"},
                  {gettext("ASCII only — strip"), "ascii"}
                ]}
              />
            </form>
          </div>

          <div class="flex flex-col gap-3 sm:flex-row sm:items-center justify-between p-3 sm:p-4 bg-base-200 rounded-lg">
            <div class="flex items-center gap-3">
              <.icon name="hero-ellipsis-horizontal" class="w-5 h-5 text-base-content/70 shrink-0" />
              <div>
                <p class="font-medium">{gettext("Pagination Style")}</p>
                <p class="text-xs text-base-content/60">
                  {gettext("How a listing with more posts than fit on a page moves between pages.")}
                </p>
              </div>
            </div>
            <form
              id="setting-pagination-style"
              phx-change="change_pagination_style"
              class="w-full max-w-80"
            >
              <.select
                name="pagination_style"
                value={@pagination_style}
                class="select-sm"
                aria-label={gettext("Pagination Style")}
                options={[
                  {gettext("Page numbers — « 1 … 6 7 8 … 62 »"), "numbered"},
                  {gettext("Compact — Page 7 of 62, with a page box"), "compact"},
                  {gettext("Previous and next only"), "simple"}
                ]}
              />
            </form>
          </div>

          <.number_setting
            field="publishing_access_grant_days"
            icon="hero-key"
            value={@publishing_access_grant_days}
            label={gettext("Protected posts: days a password or secret link keeps a reader in")}
            hint={
              gettext(
                "After this, the reader types the password or opens the link again. Rotating a password or revoking a link ends it at once."
              )
            }
            min="1"
            max="365"
          />

          <div class="flex flex-col gap-3 sm:flex-row sm:items-center justify-between p-3 sm:p-4 bg-base-200 rounded-lg">
            <div class="flex items-center gap-3">
              <.icon name="hero-lock-closed" class="w-5 h-5 text-base-content/70 shrink-0" />
              <div>
                <p class="font-medium">{gettext("Protected posts: a signed-in reader without access sees")}</p>
                <p class="text-xs text-base-content/60">
                  {gettext("“The same answer as a missing post” does not even tell them the post exists.")}
                </p>
              </div>
            </div>
            <form
              id="setting-access-forbidden-status"
              phx-change="change_access_forbidden_status"
              class="w-full max-w-80"
            >
              <.select
                name="status"
                value={@access_forbidden_status}
                class="select-sm"
                aria-label={gettext("Protected posts: a signed-in reader without access sees")}
                options={[
                  {gettext("The same answer as a missing post"), "404"},
                  {gettext("A “you don’t have access” page (403)"), "403"}
                ]}
              />
            </form>
          </div>

          <.number_setting
            field="publishing_posts_per_page"
            icon="hero-queue-list"
            value={@publishing_posts_per_page}
            label={gettext("Posts per page")}
            hint={gettext("How many posts a listing page shows before paginating.")}
            min="1"
            max="200"
          />

          <.number_setting
            field="publishing_reading_wpm"
            icon="hero-book-open"
            value={@publishing_reading_wpm}
            label={gettext("Reading speed (words per minute)")}
            hint={
              gettext(
                "Drives the \"min read\" estimate. 200 suits English prose; lower it for dense or technical writing."
              )
            }
            min="50"
            max="1000"
          />

          <div :if={@multilingual?} class="text-xs text-base-content/50" id="language-settings-notes">
            <p>
              <.icon name="hero-information-circle" class="w-3 h-3 inline" />
              {gettext(
                "When enabled, default-language public URLs become prefixless and prefixed default-language URLs redirect to the canonical prefixless version."
              )}
            </p>
            <p class="mt-1">
              <.icon name="hero-information-circle" class="w-3 h-3 inline" />
              {gettext(
                "Per-translation URLs are always exposed on the conn under :phoenix_kit_publishing_translations — your host layout can read them whether the in-page switcher is enabled or not."
              )}
            </p>
          </div>
        </div>
      </div>
      </div>

      <div class={@active_tab != "listing_cache" && "hidden"}>
      <%!-- Cache Management Section --%>
      <div class="card bg-base-100 shadow-sm border border-base-200">
        <div class="card-body space-y-6">
          <div class="flex flex-col md:flex-row md:items-center md:justify-between gap-4">
            <div>
              <h2 class="text-lg font-semibold text-base-content flex items-center gap-2">
                <.icon name="hero-bolt" class="w-5 h-5 shrink-0" />
                {gettext("Listing Cache")}
              </h2>
              <p class="text-sm text-base-content/70">
                {gettext(
                  "Cached listing data speeds up listing pages. Cache is automatically updated when posts change."
                )}
              </p>
            </div>
            <% any_listing_cache = @memory_cache_enabled %>
            <%= if @cache_groups != [] and any_listing_cache do %>
              <.button
                type="button"
                size="sm"
                phx-click="regenerate_all_caches"
                phx-disable-with={gettext("Regenerating…")}
                class="whitespace-nowrap"
              >
                <.icon name="hero-arrow-path" class="w-4 h-4 mr-1" />
                {gettext("Regenerate All")}
              </.button>
            <% end %>
          </div>

          <%!-- Cache Settings Toggles --%>
          <div class="grid grid-cols-1 gap-4">
            <%!-- Memory Cache Toggle --%>
            <div class="flex items-center justify-between gap-4 p-3 sm:p-4 bg-base-200 rounded-lg">
              <div class="flex items-center gap-3">
                <.icon name="hero-cpu-chip" class="w-5 h-5 text-base-content/70 shrink-0" />
                <div>
                  <p class="font-medium">{gettext("Memory Cache")}</p>
                  <p class="text-xs text-base-content/60">
                    {gettext("Store in :persistent_term for sub-microsecond reads")}
                  </p>
                </div>
              </div>
              <input
                type="checkbox"
                aria-label={gettext("Memory Cache")}
                class="toggle toggle-primary shrink-0"
                checked={@memory_cache_enabled}
                phx-click="toggle_memory_cache"
              />
            </div>
          </div>

          <%= if not @memory_cache_enabled do %>
            <div class="alert alert-warning">
              <.icon name="hero-exclamation-triangle" class="w-5 h-5 shrink-0" />
              <span>
                {gettext(
                  "Memory cache is disabled. Listing pages will query the database on every request."
                )}
              </span>
            </div>
          <% end %>

          <%= if @cache_groups == [] do %>
            <div class="alert">
              <.icon name="hero-information-circle" class="w-5 h-5 shrink-0" />
              <span>{gettext("Create a publishing group to manage its cache.")}</span>
            </div>
          <% else %>
            <% any_cache_enabled = @memory_cache_enabled %>
            <%= if any_cache_enabled do %>
              <.table_default variant="zebra" size="sm" wrapper_class="overflow-x-auto">
                <.table_default_header>
                  <tr>
                    <.table_default_header_cell>{gettext("Group")}</.table_default_header_cell>
                    <.table_default_header_cell class="text-center">
                      {gettext("Posts")}
                    </.table_default_header_cell>
                    <%= if @memory_cache_enabled do %>
                      <.table_default_header_cell class="text-center">
                        <span class="flex items-center justify-center gap-1">
                          <.icon name="hero-cpu-chip" class="w-4 h-4" />
                          {gettext("Memory")}
                        </span>
                      </.table_default_header_cell>
                    <% end %>
                    <.table_default_header_cell class="text-right">
                      {gettext("Actions")}
                    </.table_default_header_cell>
                  </tr>
                </.table_default_header>
                <.table_default_body>
                  <%= for group <- @cache_groups do %>
                    <% cache = @cache_status[group["slug"]] %>
                    <.table_default_row>
                      <.table_default_cell class="font-medium wrap-anywhere" data-group-name>{group["name"]}</.table_default_cell>
                      <.table_default_cell class="text-center">
                        <%= if cache.post_count do %>
                          <span class="font-mono text-sm">{cache.post_count}</span>
                        <% else %>
                          <span class="text-base-content/50">—</span>
                        <% end %>
                      </.table_default_cell>
                      <%= if @memory_cache_enabled do %>
                        <.table_default_cell class="text-center">
                          <%= if cache.in_memory do %>
                            <.icon name="hero-check-circle" class="w-5 h-5 text-success shrink-0" />
                          <% else %>
                            <.icon name="hero-x-circle" class="w-5 h-5 text-base-content/30 shrink-0" />
                          <% end %>
                        </.table_default_cell>
                      <% end %>
                      <.table_default_cell class="text-right">
                        <div class="flex justify-end gap-2">
                          <%= if cache.exists or cache.in_memory do %>
                            <.button
                              type="button"
                              variant="outline"
                              size="xs"
                              phx-click="invalidate_cache"
                              phx-value-slug={group["slug"]}
                              phx-disable-with={gettext("Clearing…")}
                              class="text-error tooltip tooltip-bottom"
                              data-tip={gettext("Clear cache")}
                            >
                              <.icon name="hero-trash" class="w-4 h-4 hidden sm:inline" />
                              <span class="sm:hidden whitespace-nowrap">
                                {gettext("Clear cache")}
                              </span>
                            </.button>
                          <% end %>
                          <.button
                            type="button"
                            variant="outline"
                            size="xs"
                            phx-click="regenerate_cache"
                            phx-value-slug={group["slug"]}
                            phx-disable-with={gettext("Regenerating…")}
                            class="tooltip tooltip-bottom"
                            data-tip={gettext("Regenerate cache")}
                          >
                            <.icon name="hero-arrow-path" class="w-4 h-4 hidden sm:inline" />
                            <span class="sm:hidden whitespace-nowrap">
                              {gettext("Regenerate cache")}
                            </span>
                          </.button>
                        </div>
                      </.table_default_cell>
                    </.table_default_row>
                  <% end %>
                </.table_default_body>
              </.table_default>

              <div class="text-xs text-base-content/50 space-y-1">
                <p>
                  <.icon name="hero-information-circle" class="w-3 h-3 inline" />
                  {gettext(
                    "\"In Memory\" means the cache is loaded into :persistent_term for sub-microsecond reads."
                  )}
                </p>
                <p>
                  <.icon name="hero-arrow-path" class="w-3 h-3 inline" />
                  {gettext("Regenerate scans all posts and rebuilds the cache.")}
                </p>
              </div>
            <% end %>
          <% end %>
        </div>
      </div>
      </div>

      <div class={@active_tab != "render_cache" && "hidden"}>
      <%!-- Render Cache Section --%>
      <div class="card bg-base-100 shadow-sm border border-base-200">
        <div class="card-body p-3 sm:p-6 space-y-4">
          <div class="flex flex-col md:flex-row md:items-center md:justify-between gap-4">
            <div>
              <h2 class="text-lg font-semibold text-base-content flex items-center gap-2">
                <.icon name="hero-document-text" class="w-5 h-5 shrink-0" />
                {gettext("Render Cache")}
              </h2>
              <p class="text-sm text-base-content/70">
                {gettext(
                  "Cached rendered HTML for published posts. Uses content-hash keys so edits auto-invalidate."
                )}
              </p>
            </div>
            <%= if @render_cache_enabled do %>
              <.button
                type="button"
                variant="outline"
                size="sm"
                phx-click="clear_render_cache"
                phx-disable-with={gettext("Clearing…")}
                class="btn-error whitespace-nowrap"
                data-confirm={
                  gettext(
                    "Clear all cached rendered posts? They will be re-rendered on next view."
                  )
                }
              >
                <.icon name="hero-trash" class="w-4 h-4 mr-1" />
                {gettext("Clear All")}
              </.button>
            <% end %>
          </div>

          <%!-- Global Render Cache Toggle --%>
          <div class="flex items-center justify-between gap-4 p-3 sm:p-4 bg-base-200 rounded-lg">
            <div class="flex items-center gap-3">
              <.icon name="hero-bolt" class="w-5 h-5 text-base-content/70 shrink-0" />
              <div>
                <p class="font-medium">{gettext("Render Cache")}</p>
                <p class="text-xs text-base-content/60">
                  {gettext("Cache rendered HTML for published posts (24-hour TTL)")}
                </p>
              </div>
            </div>
            <input
              type="checkbox"
              aria-label={gettext("Render Cache")}
              class="toggle toggle-primary shrink-0"
              checked={@render_cache_enabled}
              phx-click="toggle_render_cache"
            />
          </div>

          <%= if not @render_cache_enabled do %>
            <div class="alert alert-warning">
              <.icon name="hero-exclamation-triangle" class="w-5 h-5 shrink-0" />
              <span>
                {gettext("Render cache is disabled. Posts will be rendered on every request.")}
              </span>
            </div>
          <% else %>
            <%!-- Stats Display --%>
            <div class="grid grid-cols-2 md:grid-cols-4 gap-4">
              <div class="stat bg-base-200 rounded-lg p-4">
                <div class="stat-title text-xs">{gettext("Cache Hits")}</div>
                <div class="stat-value text-lg font-mono">{@render_cache_stats[:hits] || 0}</div>
              </div>
              <div class="stat bg-base-200 rounded-lg p-4">
                <div class="stat-title text-xs">{gettext("Cache Misses")}</div>
                <div class="stat-value text-lg font-mono">
                  {@render_cache_stats[:misses] || 0}
                </div>
              </div>
              <div class="stat bg-base-200 rounded-lg p-4">
                <div class="stat-title text-xs">{gettext("Entries Cached")}</div>
                <div class="stat-value text-lg font-mono">{@render_cache_stats[:puts] || 0}</div>
              </div>
              <div class="stat bg-base-200 rounded-lg p-4">
                <div class="stat-title text-xs">{gettext("Hit Rate")}</div>
                <div class="stat-value text-lg font-mono">
                  <%= if @render_cache_stats[:hit_rate] do %>
                    {Float.round(@render_cache_stats[:hit_rate] * 100, 1)}%
                  <% else %>
                    0%
                  <% end %>
                </div>
              </div>
            </div>

            <%!-- Per-Group Render Cache Table --%>
            <%= if @cache_groups != [] do %>
              <.table_default variant="zebra" size="sm" wrapper_class="overflow-x-auto">
                <.table_default_header>
                  <tr>
                    <.table_default_header_cell>{gettext("Group")}</.table_default_header_cell>
                    <.table_default_header_cell class="text-center">
                      {gettext("Enabled")}
                    </.table_default_header_cell>
                    <.table_default_header_cell class="text-right">
                      {gettext("Actions")}
                    </.table_default_header_cell>
                  </tr>
                </.table_default_header>
                <.table_default_body>
                  <%= for group <- @cache_groups do %>
                    <% slug = group["slug"] %>
                    <% enabled = @render_cache_per_group[slug] %>
                    <.table_default_row>
                      <.table_default_cell class="font-medium wrap-anywhere" data-group-name>{group["name"]}</.table_default_cell>
                      <.table_default_cell class="text-center">
                        <input
                          type="checkbox"
                          class="toggle toggle-primary toggle-sm"
                          checked={enabled}
                          phx-click="toggle_group_render_cache"
                          phx-value-slug={slug}
                          aria-label={gettext("Render cache for %{group}", group: group["name"])}
                        />
                      </.table_default_cell>
                      <.table_default_cell class="text-right">
                        <%= if enabled do %>
                          <.button
                            type="button"
                            variant="outline"
                            size="xs"
                            phx-click="clear_group_render_cache"
                            phx-value-slug={slug}
                            phx-disable-with={gettext("Clearing…")}
                            class="text-error tooltip tooltip-bottom"
                            data-tip={gettext("Clear cache for this group")}
                          >
                            <.icon name="hero-trash" class="w-4 h-4 hidden sm:inline" />
                            <span class="sm:hidden whitespace-nowrap">
                              {gettext("Clear cache for this group")}
                            </span>
                          </.button>
                        <% end %>
                      </.table_default_cell>
                    </.table_default_row>
                  <% end %>
                </.table_default_body>
              </.table_default>
            <% end %>
          <% end %>

          <div class="text-xs text-base-content/50">
            <p>
              <.icon name="hero-information-circle" class="w-3 h-3 inline" />
              {gettext(
                "Render cache stores pre-rendered HTML for published posts. Cache keys include content hashes, so edits automatically use fresh renders. TTL: 24 hours."
              )}
            </p>
          </div>
        </div>
      </div>
      </div>
    </div>
    </div>
    """
  end

  attr :field, :string, required: true
  attr :value, :integer, required: true
  attr :label, :string, required: true
  attr :hint, :string, required: true
  attr :min, :string, required: true
  attr :max, :string, required: true
  attr :icon, :string, default: "hero-adjustments-horizontal"

  # `phx-change` on the form rather than the input, and the field name travels
  # as a hidden value so one handler serves every number here.
  defp number_setting(assigns) do
    ~H"""
    <%!-- The same row as the toggles and selects around it: on a phone the
          input goes under the text, as the selects' rows do. --%>
    <div
      id={"setting-row-#{@field}"}
      class="flex flex-col gap-3 sm:flex-row sm:items-center justify-between p-3 sm:p-4 bg-base-200 rounded-lg"
    >
      <div class="flex items-center gap-3">
        <.icon name={@icon} class="w-5 h-5 text-base-content/70 shrink-0" />
        <div>
        <p class="font-medium">{@label}</p>
        <p class="text-xs text-base-content/60">{@hint}</p>
        </div>
      </div>
      <%!-- The id is required, not decorative: without one LiveView silently
            disables form recovery, so a reconnect mid-edit loses the value. --%>
      <form id={"setting-#{@field}"} phx-change="change_number_setting" class="shrink-0">
        <input type="hidden" name="field" value={@field} />
        <.input
          type="number"
          name="value"
          value={@value}
          min={@min}
          max={@max}
          phx-debounce="600"
          class="input-sm"
          wrapper_class="w-24"
          aria-label={@label}
        />
      </form>
    </div>
    """
  end
end
