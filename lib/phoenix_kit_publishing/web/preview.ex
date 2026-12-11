defmodule PhoenixKit.Modules.Publishing.Web.Preview do
  @moduledoc """
  Preview rendering for publishing posts.

  Shows the full public-facing interface with a preview banner,
  allowing editors to see exactly what visitors will see.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitPublishing.Gettext

  require Logger

  alias Phoenix.HTML.Safe, as: HTMLSafe
  alias Phoenix.LiveView.JS
  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.Renderer
  alias PhoenixKit.Modules.Publishing.SiteSettings
  alias PhoenixKit.Modules.Publishing.Web.Controller.PostRendering
  alias PhoenixKit.Modules.Publishing.Web.Controller.Translations
  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML
  alias PhoenixKit.Utils.Routes

  import PhoenixKitWeb.Components.LanguageSwitcher

  @impl true
  def mount(params, _session, socket) do
    group_slug = params["group"] || params["category"] || params["type"]
    group_name = Publishing.group_name(group_slug) || group_slug

    socket =
      socket
      |> assign(:project_title, SiteSettings.project_title())
      |> assign(:page_title, gettext("Preview"))
      |> assign(:page_section, gettext("Publishing"))
      |> assign(:page_section_path, Routes.path("/admin/publishing"))
      |> assign(:page_crumbs, [
        %{label: group_name, path: Routes.path("/admin/publishing/#{group_slug}")}
      ])
      |> assign(:group_slug, group_slug)
      |> assign(:group_name, group_name)
      |> assign(
        :current_path,
        Routes.path("/admin/publishing/#{group_slug}/preview")
      )
      |> assign(:post, nil)
      |> assign(:html_content, nil)
      |> assign(:post_notes, [])
      |> assign(:translations, [])
      |> assign(:breadcrumbs, [])
      |> assign(:version_dropdown, nil)
      |> assign(:error, nil)

    {:ok, socket}
  end

  @impl true
  def handle_params(%{"post_uuid" => post_uuid} = params, _uri, socket) do
    group_slug = socket.assigns.group_slug
    language = params["lang"]
    version = params["v"]

    case Publishing.read_post_by_uuid(post_uuid, language, version) do
      {:ok, post} ->
        notes_style = preview_notes_style(post.group)

        case render_markdown_content(post.content, post, notes_style) do
          {:ok, rendered_html} ->
            post = Map.put(post, :uuid, post_uuid)

            # Build the same data as the public controller
            canonical_language = post.language
            group_name = Publishing.group_name(post.group) || post.group

            translations =
              Translations.build_translation_links(group_slug, post, canonical_language)

            breadcrumbs =
              PostRendering.build_breadcrumbs(group_slug, post, canonical_language, group_name)

            version_dropdown =
              PostRendering.build_version_dropdown(group_slug, post, canonical_language)

            {:noreply,
             socket
             |> assign(:post, post)
             |> assign(:group_slug, post.group)
             |> assign(:group_name, group_name)
             |> assign(:html_content, rendered_html)
             |> assign(
               :post_notes,
               if(notes_style == "panel", do: Renderer.list_notes(post.content), else: [])
             )
             |> assign(:current_language, canonical_language)
             |> assign(:translations, translations)
             |> assign(:breadcrumbs, breadcrumbs)
             |> assign(:version_dropdown, version_dropdown)
             |> assign(:page_crumbs, [
               %{label: group_name, path: Routes.path("/admin/publishing/#{post.group}")},
               %{
                 label: post.metadata.title || Constants.default_title(),
                 path: Routes.path("/admin/publishing/#{post.group}/#{post_uuid}")
               }
             ])
             |> assign(:error, nil)}

          {:error, error_message} ->
            {:noreply,
             socket
             |> assign(:post, Map.put(post, :uuid, post_uuid))
             |> assign(:group_slug, post.group)
             |> assign(:group_name, Publishing.group_name(post.group) || post.group)
             |> assign(:html_content, nil)
             |> assign(:error, error_message)}
        end

      {:error, reason} ->
        Logger.warning("[Publishing.Preview] Preview failed for #{post_uuid}: #{inspect(reason)}")

        {:noreply,
         socket
         |> put_flash(:error, gettext("Post not found"))
         |> push_navigate(to: Routes.path("/admin/publishing/#{group_slug}"))}
    end
  end

  def handle_params(_params, _uri, socket) do
    {:noreply,
     socket
     |> put_flash(:error, gettext("No post specified"))
     |> push_navigate(to: Routes.path("/admin/publishing/#{socket.assigns.group_slug}"))}
  end

  @impl true
  def handle_event("back_to_editor", _params, socket) do
    post = socket.assigns[:post]
    group_slug = socket.assigns.group_slug

    destination =
      if post && post[:uuid] do
        Helpers.build_edit_url(group_slug, post,
          lang: post[:language],
          version: post[:version]
        )
      else
        Routes.path("/admin/publishing/#{group_slug}")
      end

    {:noreply, push_navigate(socket, to: destination)}
  end

  @impl true
  def handle_info(msg, socket) do
    Logger.debug("[Publishing.Web.Preview] unhandled message: #{inspect(msg)}")
    {:noreply, socket}
  end

  # Delegate to PublishingHTML helpers used in the template
  defdelegate has_publication_date?(post), to: PublishingHTML
  defdelegate format_post_date(post, group_slug), to: PublishingHTML

  @doc false
  @spec build_preview_translations([map()], map(), String.t()) :: [map()]
  def build_preview_translations(translations, post, group_slug) do
    post_uuid = post[:uuid]
    version = post[:version]

    Enum.map(translations, fn translation ->
      code = translation[:code] || translation.code
      query_params = %{"lang" => code}
      query_params = if version, do: Map.put(query_params, "v", version), else: query_params
      query = URI.encode_query(query_params)

      %{
        code: code,
        display_code: translation[:display_code] || code,
        name: translation[:name] || translation.name,
        flag: translation[:flag] || "",
        url: Routes.path("/admin/publishing/#{group_slug}/#{post_uuid}/preview?#{query}"),
        status: Constants.status_published(),
        exists: true
      }
    end)
  end

  defp render_markdown_content(content, post, notes_style) when is_binary(content) do
    # Same tag-link + notes-style context as the public page — preview must
    # match production output (hashtags link, note refs target panels).
    content
    |> Renderer.render_markdown(
      tag_links: {Map.get(post, :group), Map.get(post, :language)},
      notes_style: notes_style
    )
    |> Renderer.resolve_post_links(Map.get(post, :language))
    |> arm_spoilers()
    |> then(&{:ok, &1})
  rescue
    # Narrow: the renderer can legitimately raise on PHK XML it can't parse
    # (Saxy.ParseError) or a runtime fault in the component path; we surface a
    # friendly preview error there. The MDEx markdown path returns an error tuple
    # instead of raising, so it never reaches here. But programmer errors
    # (ArgumentError on the wrong content type, MatchError, UndefinedFunctionError,
    # …) should still crash so the bug isn't silently hidden behind a
    # "Failed to render preview" toast.
    error in [Saxy.ParseError, RuntimeError] ->
      Logger.error("[Publishing.Preview] Markdown rendering failed: #{inspect(error)}")
      {:error, gettext("Failed to render preview.")}
  end

  # The public page arms its spoilers with an inline script
  # (`PublishingHTML.spoiler_toggle/1`), but LiveView never runs a script it
  # inserts, and the editor reaches this page by live navigation. So each
  # spoiler the renderer made gets its own focus stop and a JS command that
  # opens or closes it on a click, a tap or Enter (`aria-expanded`, which its
  # classes read); focus alone already shows it.
  defp arm_spoilers(html) do
    open = Renderer.spoiler_open_tag()

    if String.contains?(html, open) do
      toggle =
        {"aria-expanded", "true", "false"}
        |> JS.toggle_attribute()
        |> HTMLSafe.to_iodata()
        |> IO.iodata_to_binary()

      armed =
        String.replace(
          open,
          ~s( aria-expanded="false">),
          ~s( aria-expanded="false" tabindex="0" phx-click="#{toggle}" phx-keydown="#{toggle}" phx-key="Enter">)
        )

      String.replace(html, open, armed)
    else
      html
    end
  end

  defp preview_notes_style(group_slug) do
    case Publishing.fetch_group(group_slug) do
      {:ok, group} -> PostRendering.group_notes_style(group)
      _ -> Constants.default_notes_style()
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="min-h-screen bg-base-100">
    <%!-- Preview Banner --%>
    <div class="bg-warning text-warning-content py-2 px-4 sticky top-0 z-50 shadow-lg">
      <div class="container mx-auto flex flex-wrap items-center justify-between gap-x-3 gap-y-1">
        <div class="flex min-w-0 items-center gap-3">
          <.icon name="hero-eye" class="w-5 h-5" />
          <span class="font-semibold text-sm">{gettext("Preview Mode")}</span>
          <span class="hidden sm:inline text-xs opacity-80">
            — {gettext("This is how the post will appear to visitors")}
          </span>
        </div>
        <div class="flex shrink-0 gap-2">
          <.button type="button" variant="ghost" size="sm" phx-click="back_to_editor">
            <.icon name="hero-pencil-square" class="w-4 h-4 mr-1" />
            {gettext("Back to Editor")}
          </.button>
        </div>
      </div>
    </div>

    <%!-- Content. The canvas is the reference width of a stretched or
      full-bleed component (`--pk-bleed-width`, read by the page builder's
      bleed margins): on the public page the column is centred in the
      viewport, here the admin sidebar takes part of it. --%>
    <div id="preview-canvas" class="@container overflow-x-clip [--pk-bleed-width:100cqw]">
    <%= if @error do %>
      <div class="container mx-auto px-4 py-12">
        <div class="alert alert-error">
          <.icon name="hero-exclamation-triangle" class="w-6 h-6" />
          <div>
            <h3 class="font-bold">{gettext("Preview Error")}</h3>
            <p class="text-sm">{@error}</p>
          </div>
        </div>
      </div>
    <% else %>
      <%= if @post && @html_content do %>
        <%!-- Public post interface --%>
        <article class="post-container max-w-4xl mx-auto px-6 py-8 [overflow-wrap:anywhere]">
          <%!-- Breadcrumb Navigation (non-interactive in preview) --%>
          <div class="breadcrumbs text-sm mb-6">
            <ul>
              <%= for breadcrumb <- @breadcrumbs do %>
                <li class="min-w-0">
                  <span class="block max-w-48 truncate sm:max-w-xs" title={breadcrumb.label}>
                    {breadcrumb.label}
                  </span>
                </li>
              <% end %>
            </ul>
          </div>

          <%!-- Post Header --%>
          <header class="mb-8 border-b pb-6">
            <h1 class="text-3xl font-bold wrap-anywhere" data-post-title>
              {@post.metadata.title || Constants.default_title()}
            </h1>
            <%= if has_publication_date?(@post) do %>
              <div class="mt-3 flex items-center gap-2 text-sm text-base-content/70">
                <.icon name="hero-calendar" class="w-4 h-4" />
                <time datetime={@post.metadata.published_at || ""}>
                  {format_post_date(@post, @group_slug)}
                </time>
              </div>
            <% end %>
            <div class="flex flex-wrap items-center gap-4 mt-4">
              <%!-- Language Switcher (links to preview URLs) --%>
              <%= if length(@translations) > 1 do %>
                <.language_switcher
                  languages={build_preview_translations(@translations, @post, @group_slug)}
                  current_language={@current_language}
                  show_status={false}
                  size={:sm}
                />
              <% end %>
              <%!-- Version History Dropdown --%>
              <%= if @version_dropdown do %>
                <div class="dropdown dropdown-end">
                  <div tabindex="0" role="button" class="btn btn-ghost btn-sm gap-1">
                    <.icon name="hero-clock" class="w-4 h-4" />
                    v{@version_dropdown.current_version}
                    <.icon name="hero-chevron-down" class="w-3 h-3" />
                  </div>
                  <ul
                    tabindex="0"
                    class="dropdown-content z-[1] menu p-2 shadow bg-base-100 rounded-box w-40 border border-base-200"
                  >
                    <%= for v <- @version_dropdown.versions do %>
                      <li>
                        <span class={"flex items-center justify-between #{if v.is_current, do: "active"}"}>
                          <span>v{v.version}</span>
                          <%= if v.is_live do %>
                            <span class="badge badge-success badge-xs h-auto">{gettext("live")}</span>
                          <% end %>
                        </span>
                      </li>
                    <% end %>
                  </ul>
                </div>
              <% end %>
            </div>
          </header>

          <%!-- Post Content --%>
          <div class="prose prose-lg max-w-none">
            {raw(@html_content)}
          </div>

          <%!-- Note slide-out panels ("panel" notes style) — same markup as
            the public page, commenting off in preview. --%>
          <PublishingHTML.note_panels
            :if={@post_notes != []}
            post_notes={@post_notes}
            note_comments={%{}}
            comments_enabled={false}
            form_action=""
            post_uuid={@post[:uuid]}
            form_token={nil}
            can_comment={false}
          />

          <%!-- Post Footer — mirrors the public post page's compact back
            link (name-only text, aria-carried action), inert in preview. --%>
          <footer class="mt-6 border-t pt-2">
            <span
              class="inline-flex items-center gap-1 text-xs text-base-content/50 opacity-60 cursor-not-allowed"
              aria-label={gettext("Back to %{group}", group: @group_name)}
            >
              <.icon name="hero-arrow-left" class="w-3 h-3" /> {@group_name}
            </span>
          </footer>
        </article>
      <% else %>
        <div class="container mx-auto px-4 py-12">
          <div class="flex items-center justify-center">
            <span class="loading loading-spinner loading-lg"></span>
          </div>
        </div>
      <% end %>
    <% end %>
    </div>
    </div>
    """
  end
end
