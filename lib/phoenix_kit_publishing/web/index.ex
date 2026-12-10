defmodule PhoenixKit.Modules.Publishing.Web.Index do
  @moduledoc """
  Publishing module overview dashboard.
  Provides high-level stats, quick actions, and guidance for administrators.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitPublishing.Gettext

  require Logger

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Access
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.Errors
  alias PhoenixKit.Modules.Publishing.SiteSettings
  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers

  @group_statuses Constants.group_statuses()
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.PublicUrl
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKit.Utils.Routes

  import PhoenixKitWeb.Components.Core.EmptyState
  import PhoenixKitWeb.Components.LanguageSwitcher

  @impl true
  def mount(_params, _session, socket) do
    # Load date/time format settings once for performance
    date_time_settings =
      Settings.get_settings_cached(
        ["date_format", "time_format", "time_zone"],
        %{
          "date_format" => "Y-m-d",
          "time_format" => "H:i",
          "time_zone" => "0"
        }
      )

    # Subscribe BEFORE the first read — the global groups topic, then every
    # existing group's posts topic — so a group or post event landing between
    # the snapshot and the subscription still reaches this LV. A group
    # created later arrives on the global topic and gets its posts topic in
    # refresh_dashboard/1.
    #
    # One read for both tabs: the active groups and the trashed count.
    by_status = Enum.group_by(Publishing.list_groups(nil), & &1["status"])
    groups = Map.get(by_status, "active", [])

    subscribed_slugs =
      if connected?(socket) do
        PublishingPubSub.subscribe_to_groups()
        Enum.each(groups, &PublishingPubSub.subscribe_to_posts(&1["slug"]))
        MapSet.new(groups, & &1["slug"])
      else
        MapSet.new()
      end

    # The cards' figures are aggregates over every post of every group, and
    # the connected mount reads them again right after the first render, so
    # the first render shows the cards' skeleton instead of reading them twice.
    insights =
      if connected?(socket) do
        dashboard_insights(
          groups,
          socket.assigns[:phoenix_kit_current_user],
          date_time_settings
        )
      else
        []
      end

    socket = assign(socket, :subscribed_group_slugs, subscribed_slugs)

    # Count trash before deciding empty-state: 0 active groups with items in
    # Trash is not empty — hiding the tabs behind the empty-state card made
    # those groups unreachable from the dashboard.
    trashed_count = length(Map.get(by_status, "trashed", []))

    socket =
      socket
      |> assign(:project_title, SiteSettings.project_title())
      |> assign(:page_title, gettext("Publishing"))
      |> assign(
        :current_path,
        Routes.path("/admin/publishing")
      )
      |> assign(:groups, groups)
      |> assign(:dashboard_insights, insights)
      |> assign(:empty_state?, empty_dashboard?(groups, "active", trashed_count))
      |> assign(:enabled_languages, Publishing.enabled_language_codes())
      |> assign(:default_url_language, Publishing.get_primary_language_base())
      |> assign(:endpoint_url, "")
      |> assign(:public_url_mode, PublicUrl.mode())
      |> assign(:date_time_settings, date_time_settings)
      |> assign(
        :default_language_name,
        Helpers.get_language_name(Publishing.get_primary_language())
      )
      |> assign(:dashboard_refresh_timer, nil)
      |> assign(:view_mode, "active")
      |> assign(:loading, not connected?(socket))
      |> assign(:trashed_count, trashed_count)
      |> assign(:can_manage_groups, Access.can_manage_groups?(Access.scope(socket)))

    {:ok, socket}
  end

  @impl true
  def handle_params(_params, uri, socket) do
    {:noreply, assign(socket, :endpoint_url, extract_endpoint_url(uri))}
  end

  @impl true
  def terminate(_reason, socket) do
    # Phoenix.PubSub auto-cleans on process exit, but explicit
    # unsubscribe keeps subscribe / unsubscribe paired in code review
    # and matches `editor.ex` / `listing.ex`'s pattern.
    PublishingPubSub.unsubscribe_from_groups()

    for group <- socket.assigns[:groups] || [] do
      PublishingPubSub.unsubscribe_from_posts(group["slug"])
    end

    :ok
  end

  # PubSub handlers for live updates — debounced to prevent rapid re-renders
  @dashboard_debounce_ms 500

  @impl true
  def handle_info({:deferred_view_switch, _mode}, socket) do
    {:noreply,
     socket
     |> refresh_dashboard()
     |> assign(:loading, false)}
  end

  def handle_info({:post_created, _post}, socket),
    do: {:noreply, schedule_dashboard_refresh(socket)}

  def handle_info({:post_updated, _post}, socket),
    do: {:noreply, schedule_dashboard_refresh(socket)}

  def handle_info({:post_status_changed, _post}, socket),
    do: {:noreply, schedule_dashboard_refresh(socket)}

  def handle_info({:post_deleted, _post_identifier}, socket),
    do: {:noreply, schedule_dashboard_refresh(socket)}

  def handle_info({:group_created, _group}, socket),
    do: {:noreply, schedule_dashboard_refresh(socket)}

  def handle_info({:group_deleted, _group_slug}, socket),
    do: {:noreply, schedule_dashboard_refresh(socket)}

  def handle_info({:group_updated, _group}, socket),
    do: {:noreply, schedule_dashboard_refresh(socket)}

  def handle_info({:version_created, _post}, socket),
    do: {:noreply, schedule_dashboard_refresh(socket)}

  def handle_info({:version_live_changed, _uuid, _version}, socket),
    do: {:noreply, schedule_dashboard_refresh(socket)}

  def handle_info({:version_deleted, _slug, _version}, socket),
    do: {:noreply, schedule_dashboard_refresh(socket)}

  def handle_info(:debounced_dashboard_refresh, socket),
    do: {:noreply, socket |> assign(:dashboard_refresh_timer, nil) |> refresh_dashboard()}

  # Catch-all for other PubSub messages (translation progress, cache changes, etc.)
  def handle_info(msg, socket) do
    Logger.debug("Publishing dashboard ignoring message: #{inspect(msg)}")
    {:noreply, socket}
  end

  @impl true
  # `<.nav_tabs>` dispatches `phx-value-tab`; the `"mode"` shape stays for
  # existing callers.
  def handle_event("switch_view", %{"tab" => mode}, socket) do
    handle_event("switch_view", %{"mode" => mode}, socket)
  end

  def handle_event("switch_view", %{"mode" => mode}, socket) when mode in @group_statuses do
    send(self(), {:deferred_view_switch, mode})

    {:noreply,
     socket
     |> assign(:view_mode, mode)
     |> assign(:dashboard_insights, [])
     |> assign(:empty_state?, false)
     |> assign(:loading, true)}
  end

  # Trashing, restoring and deleting a group need `publishing.manage`; the
  # buttons are hidden without it, and a crafted event is refused here.
  def handle_event(event, params, socket)
      when event in ["trash_group", "restore_group", "delete_group"] do
    if Access.can_manage_groups?(Access.scope(socket)) do
      group_event(event, params, socket)
    else
      {:noreply,
       put_flash(socket, :error, gettext("You don't have permission to manage publishing groups"))}
    end
  end

  defp group_event("trash_group", %{"slug" => slug}, socket) do
    case Publishing.trash_group(slug, actor_uuid: Shared.actor_uuid_from_socket(socket)) do
      {:ok, _} ->
        {:noreply,
         socket
         |> refresh_dashboard()
         |> put_flash(:info, gettext("Group moved to trash"))}

      {:error, reason} ->
        Logger.warning("[Publishing.Index] Trash group failed for #{slug}: #{inspect(reason)}")

        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Couldn't move this group to trash.") <> " " <> Errors.message(reason)
         )}
    end
  end

  defp group_event("restore_group", %{"slug" => slug}, socket) do
    case Publishing.restore_group(slug, actor_uuid: Shared.actor_uuid_from_socket(socket)) do
      {:ok, _} ->
        {:noreply,
         socket
         |> refresh_dashboard()
         |> put_flash(:info, gettext("Group restored"))}

      {:error, reason} ->
        Logger.warning("[Publishing.Index] Restore group failed for #{slug}: #{inspect(reason)}")

        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Couldn't restore this group.") <> " " <> Errors.message(reason)
         )}
    end
  end

  # Forever is offered only from the trash; the server checks it too. A crafted
  # event for an ACTIVE group wiped it, with every post in it, without the
  # trash step in between.
  defp group_event("delete_group", %{"slug" => slug}, socket) do
    case Publishing.fetch_group(slug) do
      {:ok, %{"status" => "trashed"}} ->
        delete_group_forever(slug, socket)

      {:ok, _active} ->
        {:noreply,
         put_flash(socket, :error, gettext("Move the group to the trash before deleting it."))}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Couldn't delete this group.") <> " " <> Errors.message(reason)
         )}
    end
  end

  defp delete_group_forever(slug, socket) do
    case Publishing.remove_group(slug,
           force: true,
           actor_uuid: Shared.actor_uuid_from_socket(socket)
         ) do
      {:ok, _} ->
        {:noreply,
         socket
         |> refresh_dashboard()
         |> put_flash(:info, gettext("Group permanently deleted"))}

      {:error, reason} ->
        Logger.warning("[Publishing.Index] Delete group failed for #{slug}: #{inspect(reason)}")

        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Couldn't delete this group.") <> " " <> Errors.message(reason)
         )}
    end
  end

  defp schedule_dashboard_refresh(socket) do
    if timer = socket.assigns[:dashboard_refresh_timer] do
      Process.cancel_timer(timer)
    end

    timer = Process.send_after(self(), :debounced_dashboard_refresh, @dashboard_debounce_ms)
    assign(socket, :dashboard_refresh_timer, timer)
  end

  defp refresh_dashboard(socket) do
    view_mode = socket.assigns[:view_mode] || "active"

    # Admin side reads from database only; one read for the shown tab's
    # groups and the trashed count.
    by_status = Enum.group_by(Publishing.list_groups(nil), & &1["status"])
    groups = Map.get(by_status, view_mode, [])

    insights =
      dashboard_insights(
        groups,
        socket.assigns[:phoenix_kit_current_user],
        socket.assigns.date_time_settings
      )

    trashed_count = length(Map.get(by_status, "trashed", []))

    # Subscribe to groups we haven't seen yet. Phoenix.PubSub.subscribe is
    # not idempotent — re-subscribing on every debounced refresh delivered
    # each post event N times and grew the subscription list without bound
    # on a long-lived dashboard.
    subscribed = socket.assigns[:subscribed_group_slugs] || MapSet.new()

    new_slugs =
      groups
      |> Enum.map(& &1["slug"])
      |> Enum.reject(&MapSet.member?(subscribed, &1))

    Enum.each(new_slugs, &PublishingPubSub.subscribe_to_posts/1)

    socket =
      assign(
        socket,
        :subscribed_group_slugs,
        Enum.reduce(new_slugs, subscribed, &MapSet.put(&2, &1))
      )

    assign(socket,
      groups: groups,
      dashboard_insights: insights,
      empty_state?: empty_dashboard?(groups, view_mode, trashed_count),
      trashed_count: trashed_count
    )
  end

  # The empty-state card replaces the whole dashboard, including the Active /
  # Trash tabs. Only show it when there is truly nothing to recover.
  defp empty_dashboard?([], "active", 0), do: true
  defp empty_dashboard?(_groups, _view_mode, _trashed_count), do: false

  # Always read from the DB (all non-trashed posts, including drafts). The
  # ListingCache is built from active/published versions only, so a warm-cache
  # read would silently zero out the draft/scheduled counts this admin insight
  # exists to show — making the same widget report different numbers depending
  # on cache warmth. Aggregates, not the posts, and every group's in the same
  # two queries: this runs on every mount and after every post event anywhere.
  defp dashboard_insights(groups, current_user, date_time_settings) do
    stats = Publishing.groups_post_stats(Enum.map(groups, & &1["slug"]))

    Enum.map(groups, fn group ->
      build_group_insight(
        group,
        Map.fetch!(stats, group["slug"]),
        current_user,
        date_time_settings
      )
    end)
  end

  defp build_group_insight(db_group, stats, current_user, date_time_settings) do
    group_slug = db_group["slug"]

    %{
      name: db_group["name"],
      slug: group_slug,
      mode: db_group["mode"],
      posts_count: stats.posts,
      published_count: stats.published,
      languages: stats.languages,
      last_published_at_text:
        format_datetime(stats.last_published_at, current_user, date_time_settings)
    }
  end

  defp format_datetime(nil, _user, _settings), do: nil

  defp format_datetime(%DateTime{} = datetime, current_user, date_time_settings) do
    # Fallback to dummy user if current_user is nil
    user = current_user || %{user_timezone: nil}

    # Convert DateTime to NaiveDateTime (assuming stored as UTC)
    naive_dt = DateTime.to_naive(datetime)

    # Format date part with timezone conversion
    date_str = UtilsDate.format_date_with_user_timezone_cached(naive_dt, user, date_time_settings)

    # Format time part with timezone conversion
    time_str = UtilsDate.format_time_with_user_timezone_cached(naive_dt, user, date_time_settings)

    "#{date_str} #{time_str}"
  rescue
    _ -> nil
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

  defp build_language_pills(language_codes) when is_list(language_codes) do
    Enum.map(language_codes, fn lang ->
      info = LanguageHelpers.get_language_info(lang)

      %{
        code: lang,
        short_code: String.upcase(lang),
        name: LanguageHelpers.display_name(info, alongside: language_codes) || lang,
        exists: true
      }
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="container flex-col mx-auto px-4 py-6">
    <div class="space-y-2 sm:space-y-3">
      <%= if @empty_state? do %>
        <.empty_state
          variant="featured"
          icon="hero-document-text"
          title={gettext("No publishing groups yet")}
          description={gettext("Create your first publishing group to start drafting posts.")}
        >
          <.button
            :if={@can_manage_groups}
            navigate={Routes.path("/admin/publishing/new-group")}
            size="sm"
          >
            <.icon name="hero-plus" class="w-4 h-4 mr-1" /> {gettext("Create Publishing Group")}
          </.button>
        </.empty_state>
      <% else %>
        <%!-- Active / Trashed Tabs — only show if there are trashed groups --%>
        <%= if @trashed_count > 0 or @view_mode == "trashed" do %>
          <.nav_tabs
            variant={:border}
            active_tab={@view_mode}
            on_change="switch_view"
            tabs={[
              %{id: "active", label: gettext("Active")},
              %{id: "trashed", label: gettext("Trash")}
            ]}
          />
        <% end %>

        <%= if @loading do %>
          <div class="grid gap-3 sm:gap-4 md:grid-cols-2 xl:grid-cols-3 animate-pulse">
            <%= for _i <- 1..3 do %>
              <div class="card bg-base-100 shadow-sm border border-base-200 h-full">
                <div class="card-body p-3 sm:p-6 space-y-3 sm:space-y-4">
                  <div class="flex items-center justify-between">
                    <div class="bg-base-200 h-6 w-40 rounded"></div>
                    <div class="bg-base-200 h-5 w-20 rounded-full"></div>
                  </div>
                  <div class="bg-base-200 h-3 w-32 rounded"></div>
                  <div class="grid grid-cols-2 gap-3">
                    <div class="bg-base-200 h-14 rounded-lg"></div>
                    <div class="bg-base-200 h-14 rounded-lg"></div>
                  </div>
                  <div class="flex gap-2">
                    <div class="bg-base-200 h-8 w-20 rounded-lg"></div>
                    <div class="bg-base-200 h-8 w-20 rounded-lg"></div>
                  </div>
                </div>
              </div>
            <% end %>
          </div>
        <% else %>
          <%!-- auto-rows-fr: every row as tall as the tallest, so the ghost
                "Create" card is a card's size even alone on its row. --%>
          <div class="grid gap-3 sm:gap-4 md:grid-cols-2 xl:grid-cols-3 md:auto-rows-fr">
            <%= for insight <- @dashboard_insights do %>
              <div class={"card bg-base-100 shadow-sm border transition h-full #{if @view_mode == "trashed", do: "border-dashed border-base-300 bg-base-200/40", else: "border-base-200 hover:border-primary/60"}"}>
                <div class="card-body p-3 sm:p-6 space-y-1.5 sm:space-y-4 h-full flex flex-col">
                  <div class="flex flex-wrap items-center sm:items-start justify-between gap-1 sm:gap-3">
                    <div class="sm:space-y-2 min-w-0 flex-1">
                      <h3 class="text-lg sm:text-xl font-semibold text-base-content">
                        <%= if @view_mode == "active" do %>
                          <.link
                            navigate={Routes.path("/admin/publishing/#{insight.slug}")}
                            class="hover:text-primary transition-colors"
                          >
                            {insight.name}
                          </.link>
                        <% else %>
                          {insight.name}
                        <% end %>
                      </h3>
                      <p class="hidden sm:block text-xs text-base-content/60 truncate">
                        {gettext("Slug")}: <code class="font-mono">{insight.slug}</code>
                      </p>
                      <p class="hidden sm:block text-xs text-base-content/60">
                        <span class="whitespace-nowrap">{gettext("Last published")}: </span>
                        <%= if insight.last_published_at_text do %>
                          <span class="whitespace-nowrap">{insight.last_published_at_text}</span>
                        <% else %>
                          {gettext("No published posts yet")}
                        <% end %>
                      </p>
                    </div>
                    <span class="badge badge-ghost badge-sm text-[10px] px-2 py-1 whitespace-nowrap">
                      <%= if insight.mode == "slug" do %>
                        {gettext("Slug-based")}
                      <% else %>
                        {gettext("Timestamp-based")}
                      <% end %>
                    </span>
                  </div>

                  <div class="grid grid-cols-2 gap-1.5 sm:gap-3">
                    <div class="rounded-lg bg-base-200/60 px-1.5 py-1 sm:px-3 sm:py-2 text-center">
                      <p class="text-[10px] sm:text-xs uppercase tracking-wide text-base-content/60">
                        {gettext("Posts")}
                      </p>
                      <p class="text-sm sm:text-base font-semibold text-base-content">
                        {insight.posts_count}
                      </p>
                    </div>
                    <div class="rounded-lg bg-success/10 px-1.5 py-1 sm:px-3 sm:py-2 text-center">
                      <p class="text-[10px] sm:text-xs uppercase tracking-wide text-success">
                        {gettext("Published")}
                      </p>
                      <p class="text-sm sm:text-base font-semibold text-success">
                        {insight.published_count}
                      </p>
                    </div>
                  </div>

                  <%!-- Only where there is more than one language to tell
                        apart: a one-language site shows it for a group
                        that still holds legacy content in another. --%>
                  <div
                    :if={length(@enabled_languages) > 1 or length(insight.languages) > 1}
                    class="hidden sm:block"
                  >
                    <.accordion
                      id={"languages-#{insight.slug}"}
                      title_class="text-xs font-medium uppercase text-base-content/60"
                    >
                      <:title>
                        {gettext("Languages used")}:
                        <span class="font-semibold text-base-content/80">
                          {length(insight.languages)}
                        </span>
                      </:title>
                      <:content>
                        <%= if insight.languages != [] do %>
                          <.language_switcher
                            languages={build_language_pills(insight.languages)}
                            show_status={false}
                            variant={:pills}
                            size={:xs}
                          />
                        <% else %>
                          <p class="text-xs text-base-content/50">{gettext("None")}</p>
                        <% end %>
                      </:content>
                    </.accordion>
                  </div>

                  <%!-- Extra-small buttons at every width: four of them fit a
                        card of the three-column grid on one row. --%>
                  <div class="flex flex-wrap gap-1.5 sm:gap-2 mt-auto" data-card-actions>
                    <%= if @view_mode == "active" do %>
                      <.button
                        navigate={Routes.path("/admin/publishing/#{insight.slug}")}
                        aria-label={gettext("Open")}
                        variant="outline"
                        size="xs"
                        class="flex-1 sm:flex-none min-w-0"
                      >
                        <.icon name="hero-arrow-right" class="w-4 h-4 sm:mr-1" />
                        <span class="hidden sm:inline">{gettext("Open")}</span>
                      </.button>
                      <.button
                        :if={@can_manage_groups}
                        navigate={Routes.path("/admin/publishing/edit-group/#{insight.slug}")}
                        aria-label={gettext("Settings")}
                        variant="outline"
                        size="xs"
                        class="flex-1 sm:flex-none min-w-0"
                      >
                        <.icon name="hero-cog-6-tooth" class="w-4 h-4 sm:mr-1" />
                        <span class="hidden sm:inline">{gettext("Settings")}</span>
                      </.button>
                      <% public_url =
                        PublicUrl.absolute(
                          Publishing.public_group_url(insight.slug, @default_url_language,
                            mode: @public_url_mode
                          ),
                          @endpoint_url
                        ) %>
                      <%!-- No public page for the group (public pages off and
                            no host hook): no Public button at all, rather
                            than one that 404s. --%>
                      <%= if public_url && insight.published_count > 0 do %>
                        <.button
                          href={public_url}
                          target="_blank"
                          rel="noopener"
                          variant="outline"
                          size="xs"
                          class="flex-1 sm:flex-none min-w-0"
                          aria-label={gettext("View public site")}
                        >
                          <.icon name="hero-eye" class="w-4 h-4 sm:mr-1" />
                          <span class="hidden sm:inline">{gettext("Public")}</span>
                        </.button>
                      <% end %>
                      <%= if public_url && insight.published_count == 0 do %>
                        <%!-- Same place in every card's row: disabled until a
                              post is published, with the reason as its hint --%>
                        <span
                          class="tooltip inline-flex flex-1 sm:flex-none min-w-0"
                          data-tip={gettext("Nothing published yet")}
                          title={gettext("Nothing published yet")}
                          tabindex="0"
                          data-public-disabled
                        >
                          <%!-- Not `disabled`: daisyUI's disabled button drops the
                                outline border and fills it, so it read smaller
                                than its row. Same outline button, faded and
                                inert, the reason in the tooltip. --%>
                          <.button
                            type="button"
                            variant="outline"
                            size="xs"
                            class="w-full min-w-0 opacity-40 cursor-not-allowed pointer-events-none"
                            aria-disabled="true"
                            tabindex="-1"
                            aria-label={gettext("View public site (nothing published yet)")}
                          >
                            <.icon name="hero-eye" class="w-4 h-4 sm:mr-1" />
                            <span class="hidden sm:inline">{gettext("Public")}</span>
                          </.button>
                        </span>
                      <% end %>
                      <.button
                        :if={@can_manage_groups}
                        type="button"
                        phx-click="trash_group"
                        phx-value-slug={insight.slug}
                        phx-disable-with={gettext("Trashing…")}
                        variant="outline"
                        size="xs"
                        class="min-w-0 text-error hover:bg-error hover:text-error-content"
                        data-confirm={gettext("Move this group to trash?")}
                        aria-label={gettext("Move to trash")}
                        title={gettext("Move to trash")}
                      >
                        <.icon name="hero-trash" class="w-4 h-4" />
                      </.button>
                    <% else %>
                      <.button
                        :if={@can_manage_groups}
                        type="button"
                        phx-click="restore_group"
                        phx-value-slug={insight.slug}
                        phx-disable-with={gettext("Restoring…")}
                        aria-label={gettext("Restore")}
                        variant="outline"
                        size="xs"
                        class="flex-1 sm:flex-none min-w-0 text-success"
                      >
                        <.icon name="hero-arrow-uturn-left" class="w-4 h-4 sm:mr-1" />
                        <span class="hidden sm:inline">{gettext("Restore")}</span>
                      </.button>
                      <.button
                        :if={@can_manage_groups}
                        type="button"
                        phx-click="delete_group"
                        phx-value-slug={insight.slug}
                        phx-disable-with={gettext("Deleting…")}
                        aria-label={gettext("Delete Forever")}
                        variant="outline"
                        size="xs"
                        class="flex-1 sm:flex-none min-w-0 text-error hover:bg-error hover:text-error-content"
                        data-confirm={
                          gettext(
                            "Permanently delete this group and all its posts? This cannot be undone."
                          )
                        }
                      >
                        <.icon name="hero-trash" class="w-4 h-4 sm:mr-1" />
                        <span class="hidden sm:inline">{gettext("Delete Forever")}</span>
                      </.button>
                    <% end %>
                  </div>
                </div>
              </div>
            <% end %>
            <%!-- The create action lives IN the grid, a ghost card closing
                  the row of groups — where the eye already is — instead of
                  a small navbar button beside the page title that nobody
                  found. Active view only: nothing gets created in Trash. --%>
            <%= if @view_mode == "active" and @can_manage_groups do %>
              <.link
                navigate={Routes.path("/admin/publishing/new-group")}
                aria-label={gettext("Create Publishing Group")}
                class="card h-full min-h-40 border-2 border-dashed border-base-content/25 bg-base-200/40 shadow-none transition hover:border-primary/70 hover:bg-base-100 group"
              >
                <div class="card-body h-full items-center justify-center gap-2 text-base-content/70 transition-colors group-hover:text-primary">
                  <.icon name="hero-plus" class="w-10 h-10" />
                  <span class="text-sm font-medium">
                    {gettext("Create Publishing Group")}
                  </span>
                </div>
              </.link>
            <% end %>
          </div>
        <% end %>

        <%= if not @loading and @dashboard_insights == [] and @view_mode == "trashed" do %>
          <.empty_state icon="hero-trash" title={gettext("Trash is empty")} class="py-8" />
        <% end %>
      <% end %>
    </div>
    </div>
    """
  end
end
