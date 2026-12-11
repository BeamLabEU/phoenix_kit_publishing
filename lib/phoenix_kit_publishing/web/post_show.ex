defmodule PhoenixKit.Modules.Publishing.Web.PostShow do
  @moduledoc """
  Post overview page showing metadata, versions, languages, and actions.

  Accessible at `/admin/publishing/:group/:post_uuid`.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitPublishing.Gettext

  require Logger

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub
  alias PhoenixKit.Modules.Publishing.SiteSettings
  alias PhoenixKit.Modules.Publishing.Views
  alias PhoenixKit.Utils.Routes

  @status_published Constants.status_published()

  @impl true
  def mount(params, _session, socket) do
    group_slug = params["group"]
    post_uuid = params["post_uuid"]
    # One read for the group's name and whether it counts views.
    group =
      case is_binary(group_slug) && Publishing.fetch_group(group_slug) do
        {:ok, group} -> group
        _ -> %{}
      end

    group_name = group["name"] || group_slug

    if connected?(socket) && group_slug do
      PublishingPubSub.subscribe_to_posts(group_slug)
    end

    date_time_settings = SiteSettings.date_time_settings()

    socket =
      socket
      |> assign(:group_slug, group_slug)
      |> assign(:post_uuid, post_uuid)
      |> assign(:post, nil)
      |> assign(:view_total, nil)
      |> assign(:group_name, group_name)
      |> assign(:views_enabled, group["views_enabled"] == true)
      |> assign(:date_time_settings, date_time_settings)
      |> assign(:enabled_languages, Publishing.enabled_language_codes())
      |> assign(:page_title, gettext("Untitled"))
      |> assign(:page_section, gettext("Publishing"))
      |> assign(:page_section_path, Routes.path("/admin/publishing"))
      |> assign(:page_crumbs, [
        %{label: group_name, path: Routes.path("/admin/publishing/#{group_slug}")}
      ])

    {:ok, socket}
  end

  @impl true
  def handle_params(%{"post_uuid" => post_uuid}, _uri, socket) do
    group_slug = socket.assigns.group_slug

    case Publishing.read_post_by_uuid(post_uuid) do
      # Group-membership check (the editor does the same): without it any
      # group's post rendered under any other group's URL with that group's
      # breadcrumbs.
      {:ok, %{group: ^group_slug} = post} ->
        socket =
          socket
          |> assign(:post, post)
          |> assign(:post_uuid, post_uuid)
          |> assign(:page_title, post.metadata.title || gettext("Untitled"))
          |> assign(:view_total, view_total(socket.assigns.views_enabled, post_uuid))

        {:noreply, socket}

      _other ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("Post not found"))
         |> push_navigate(to: Routes.path("/admin/publishing/#{group_slug}"))}
    end
  end

  def handle_params(_params, _uri, socket) do
    {:noreply, socket}
  end

  # The post's all-time views when its group counts them, nil when it doesn't.
  defp view_total(true = _views_enabled, post_uuid), do: Views.total(post_uuid)
  defp view_total(_views_enabled, _post_uuid), do: nil

  @impl true
  def terminate(_reason, socket) do
    # Phoenix.PubSub auto-cleans on process exit; explicit unsubscribe
    # keeps the subscribe / unsubscribe sites paired in code review.
    if group_slug = socket.assigns[:group_slug] do
      PublishingPubSub.unsubscribe_from_posts(group_slug)
    end

    :ok
  end

  # PubSub handlers for live updates. The broadcast payload is
  # {:post_updated, %{uuid:, slug:}} — the old 3-tuple head never matched,
  # so the page never live-updated.
  @impl true
  def handle_info({:post_updated, payload}, socket) when is_map(payload) do
    if payload[:uuid] == socket.assigns[:post_uuid] do
      case Publishing.read_post_by_uuid(socket.assigns.post_uuid) do
        {:ok, post} -> {:noreply, assign(socket, :post, post)}
        {:error, _} -> {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info(msg, socket) do
    Logger.debug("[Publishing.Web.PostShow] unhandled message: #{inspect(msg)}")
    {:noreply, socket}
  end

  # Helper functions available to template

  # A version's date arrives as an ISO 8601 UTC string (the mapper's
  # `version_dates`); shown raw it read `2026-10-01T09:12:44.123456Z`. The
  # site's date format, on the site's clock.
  @spec format_version_date(term()) :: String.t()
  def format_version_date(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> SiteSettings.format_date(dt)
      _ -> iso
    end
  end

  def format_version_date(_), do: ""

  # More than one enabled language, or a post holding more than one.
  defp multilingual?(enabled_languages, post),
    do: length(enabled_languages) > 1 or length(post[:available_languages] || []) > 1

  # `<.status_dot>` variants — the neutral dot stands in for the old
  # `bg-base-content/20` for archived and unknown alike.
  @spec language_status_variant(term()) :: :success | :warning | :neutral
  def language_status_variant(@status_published), do: :success
  def language_status_variant("draft"), do: :warning
  def language_status_variant("archived"), do: :neutral
  def language_status_variant(_), do: :neutral

  # Translated status labels — literal-arg gettext clauses so the extractor
  # can pick them up. Variable args (e.g. `gettext(status)`) would be invisible
  # to `mix gettext.extract`.
  @spec status_label(term()) :: String.t()
  def status_label("published"), do: gettext("Published")
  def status_label("draft"), do: gettext("Draft")
  def status_label("archived"), do: gettext("Archived")
  def status_label("trashed"), do: gettext("Trashed")
  def status_label(other) when is_binary(other), do: other
  def status_label(_), do: ""

  # The group's URL mode in words, as on the groups page ("slug" read as code).
  @spec mode_label(term()) :: String.t()
  def mode_label(mode) when mode in [:slug, "slug"], do: gettext("Slug-based")
  def mode_label(mode) when mode in [:timestamp, "timestamp"], do: gettext("Timestamp-based")
  def mode_label(mode), do: to_string(mode)

  @impl true
  def render(assigns) do
    ~H"""
    <%= if @post do %>
    <div class="container max-w-4xl mx-auto px-4 py-6">
      <%!-- The trail (Publishing › group › title) is the admin layout's, from
        page_section and page_crumbs; no second one in the page. --%>
      <%!-- Header with title and actions --%>
      <.admin_page_header>
        <div class="flex items-center gap-2">
          <.status_badge
            status={@post.metadata[:status] || "draft"}
            label={status_label(@post.metadata[:status] || "draft")}
            size={:md}
          />
          <%!-- The version this page shows is the live one, else the newest:
            the one the post list's star follows too. --%>
          <span
            :if={@post.metadata[:featured] == true}
            class="badge badge-sm badge-warning gap-1"
            title={gettext("Featured: pinned to the top of the group's public listing and shown larger")}
            data-post-featured
          >
            <.icon name="hero-star-solid" class="w-3 h-3" /> {gettext("Featured")}
          </span>
          <span :if={@post.slug not in [nil, ""]} class="text-sm text-base-content/60 min-w-0 wrap-anywhere" data-post-slug>
            {gettext("Slug")}: <code class="font-mono">{@post.slug}</code>
          </span>
        </div>
        <:actions>
          <.pk_link_button
            variant="primary"
            navigate={"/admin/publishing/#{@group_slug}/#{@post_uuid}/edit"}
            class="btn-sm"
          >
            <.icon name="hero-pencil-square" class="w-4 h-4" />{gettext("Edit")}
          </.pk_link_button>
          <.pk_link_button
            variant="ghost"
            navigate={"/admin/publishing/#{@group_slug}/#{@post_uuid}/preview"}
            class="btn-sm"
          >
            <.icon name="hero-eye" class="w-4 h-4" />{gettext("Preview")}
          </.pk_link_button>
        </:actions>
      </.admin_page_header>

      <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <%!-- Versions card --%>
        <div class="card bg-base-100 border border-base-200 shadow-sm min-w-0">
          <div class="card-body p-4">
            <h2 class="card-title text-base wrap-anywhere">{gettext("Versions")}</h2>
            <div class="space-y-2 mt-2">
              <%= for version <- @post.available_versions do %>
                <% status = Map.get(@post.version_statuses || %{}, version, "draft") %>
                <% date = Map.get(@post.version_dates || %{}, version) %>
                <.pk_link
                  navigate={"/admin/publishing/#{@group_slug}/#{@post_uuid}/edit?v=#{version}"}
                  class="flex items-center justify-between p-2 rounded-lg hover:bg-base-200 transition-colors"
                >
                  <div class="flex items-center gap-2">
                    <span class="font-mono text-sm">v{version}</span>
                    <.status_badge status={status} label={status_label(status)} size={:xs} />
                  </div>
                  <%= if date do %>
                    <span class="text-xs text-base-content/50">{format_version_date(date)}</span>
                  <% end %>
                </.pk_link>
              <% end %>
            </div>
          </div>
        </div>

        <%!-- Languages card — only where there is more than one language
              (a one-language site still lists legacy content in another). --%>
        <div
          :if={multilingual?(@enabled_languages, @post)}
          class="card bg-base-100 border border-base-200 shadow-sm min-w-0"
          id="post-languages"
        >
          <div class="card-body p-4">
            <h2 class="card-title text-base wrap-anywhere">{gettext("Languages")}</h2>
            <div class="flex flex-wrap gap-2 mt-2">
              <%= for lang <- @post.available_languages do %>
                <% status = Map.get(@post.language_statuses || %{}, lang) %>
                <.pk_link
                  navigate={"/admin/publishing/#{@group_slug}/#{@post_uuid}/edit?lang=#{lang}"}
                  class="flex items-center gap-1.5 px-2.5 py-1.5 rounded-lg transition-colors bg-base-200 hover:bg-base-300"
                >
                  <.status_dot variant={language_status_variant(status)} size={:sm} />
                  <span class="text-sm font-medium">{lang}</span>
                </.pk_link>
              <% end %>
            </div>
          </div>
        </div>

        <%!-- Metadata card --%>
        <div class="card bg-base-100 border border-base-200 shadow-sm min-w-0">
          <div class="card-body p-4">
            <h2 class="card-title text-base wrap-anywhere">{gettext("Details")}</h2>
            <dl class="space-y-2 mt-2 text-sm">
              <div class="flex justify-between gap-3">
                <dt class="text-base-content/60">{gettext("Mode")}</dt>
                <dd class="font-medium min-w-0 text-end wrap-anywhere">{mode_label(@post.mode)}</dd>
              </div>
              <%= if @post[:date] do %>
                <div class="flex justify-between gap-3">
                  <dt class="text-base-content/60">{gettext("Date")}</dt>
                  <dd class="font-medium min-w-0 text-end wrap-anywhere">{SiteSettings.format_date(@post.date)}</dd>
                </div>
              <% end %>
              <div :if={length(@enabled_languages) > 1} class="flex justify-between">
                <dt class="text-base-content/60">{gettext("Default Language")}</dt>
                <dd class="font-medium min-w-0 text-end wrap-anywhere">{LanguageHelpers.get_primary_language()}</dd>
              </div>
              <%= if @post.metadata[:description] do %>
                <div>
                  <dt class="text-base-content/60 mb-1">{gettext("Description")}</dt>
                  <dd class="text-base-content/80 wrap-anywhere" data-post-description>{@post.metadata.description}</dd>
                </div>
              <% end %>
            </dl>
          </div>
        </div>

        <%!-- Views, when the group counts them (a "coming soon" card stood here). --%>
        <div :if={@view_total} class="card bg-base-100 border border-base-200 shadow-sm min-w-0">
          <div class="card-body p-4">
            <h2 class="card-title text-base wrap-anywhere">{gettext("Stats")}</h2>
            <p class="text-sm mt-2 flex items-center gap-2">
              <.icon name="hero-eye" class="w-4 h-4 text-base-content/60" />
              {ngettext("%{count} view", "%{count} views", @view_total)}
            </p>
          </div>
        </div>
      </div>
    </div>
    <% end %>
    """
  end
end
