defmodule PhoenixKit.Modules.Publishing.Web.Edit do
  @moduledoc """
  LiveView for editing publishing group metadata such as display name and slug.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitPublishing.Gettext
  # The Embed's hooks enqueue translations without a permission check, so
  # this gate attaches first (hooks run in attach order) and refuses the
  # modal's events once `publishing.manage` is gone from the live scope.
  on_mount({__MODULE__, :gate_ai_translate})
  # Injects the six ai_* handle_event delegates + the {:ai_translation, …}
  # handle_info as composing lifecycle hooks (see the Embed moduledoc).
  use PhoenixKitAI.Components.AITranslate.Embed

  import PhoenixKitAI.Components.AITranslate,
    only: [
      ai_multilang_tabs: 1,
      ai_translate_modal: 1
    ]

  import PhoenixKitWeb.Components.MultilangForm,
    only: [
      multilang_fields_wrapper: 1,
      mount_multilang: 2,
      handle_switch_language: 2
    ]

  require Logger

  alias Phoenix.Component
  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Access
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Errors
  alias PhoenixKit.Modules.Publishing.MediaFolders
  alias PhoenixKit.Modules.Publishing.PublicUrl
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.SiteSettings
  alias PhoenixKit.Modules.Publishing.Web.Components.SiteDatetimeInput
  alias PhoenixKit.Modules.Storage
  alias PhoenixKit.Modules.Storage.Libraries
  alias PhoenixKit.Utils.Routes
  alias PhoenixKit.Utils.Tree
  alias PhoenixKitAI.Components.AITranslate.FormGlue
  alias PhoenixKitWeb.Components.TreePicker

  @ai_translate_events ~w(ai_translate_lang ai_toggle_modal ai_select_endpoint
                          ai_select_prompt ai_select_scope ai_generate_prompt)

  @doc false
  def on_mount(:gate_ai_translate, _params, _session, socket) do
    {:cont, attach_hook(socket, :publishing_ai_translate_gate, :handle_event, &gate_ai_event/3)}
  end

  # The same right the save checks, asked of the scope the socket holds now.
  defp gate_ai_event(event, _params, socket) when event in @ai_translate_events do
    if Access.can_manage_groups?(Access.scope(socket)) do
      {:cont, socket}
    else
      {:halt,
       put_flash(socket, :error, gettext("You don't have permission to manage publishing groups"))}
    end
  end

  defp gate_ai_event(_event, _params, socket), do: {:cont, socket}

  # Editing a group (name, slug, display settings) needs `publishing.manage`,
  # at mount and again on save.
  @impl true
  def mount(%{"group" => group_slug} = _params, _session, socket) do
    case Access.can_manage_groups?(Access.scope(socket)) && find_group(group_slug) do
      false ->
        {:ok,
         socket
         |> put_flash(:error, gettext("You don't have permission to manage publishing groups"))
         |> push_navigate(to: Routes.path("/admin/publishing"))}

      nil ->
        {:ok,
         socket
         |> put_flash(:error, gettext("The requested group could not be found."))
         |> push_navigate(to: Routes.path("/admin/publishing"))}

      group ->
        form = Component.to_form(group_form_params(group), as: :group)

        {:ok,
         socket
         |> assign(:project_title, SiteSettings.project_title())
         |> assign(:page_section, gettext("Publishing"))
         |> assign(:page_section_path, Routes.path("/admin/publishing"))
         |> assign_group_titles(group, group_slug)
         |> assign(
           :current_path,
           Routes.path("/admin/publishing/edit-group/#{group_slug}")
         )
         |> assign(:group, group)
         |> assign_media_folder(group_slug)
         |> assign(:form, form)
         # Always an edit: open on the language the admin is viewing.
         |> mount_multilang(open_on: :viewing_language)
         |> update(:language_tabs, &sort_language_tabs/1)
         |> FormGlue.assign_ai_translation(
           "publishing_group",
           # The glue only reads .uuid; a minimal struct satisfies its
           # struct-typed contract without a second group fetch.
           %Publishing.PublishingGroup{uuid: group["uuid"]},
           PhoenixKitPublishing.GroupAITranslateBinding
         )}
    end
  end

  # The AITranslate.Embed hook re-syncs the form after a translation merges.
  # This form is a plain params map behind `to_form(as: :group)` (no Ecto
  # changeset), so override the default changeset-shaped re-assign.
  @spec ai_translate_assign_form(Phoenix.LiveView.Socket.t(), map()) ::
          Phoenix.LiveView.Socket.t()
  def ai_translate_assign_form(socket, params) when is_map(params) do
    Component.assign(socket, :form, Component.to_form(params, as: :group))
  end

  @impl true
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  @impl true
  def handle_event("validate", %{"group" => params}, socket) do
    # A dependent block (featured/newest/timeline/views) leaves the DOM while
    # its toggle is off, so the incoming params lack its inputs. Keep the last
    # known values underneath: re-ticking the toggle must show what is stored,
    # not the first option of each select, or the next Save would persist that.
    merged = merge_form_params(socket.assigns.form.source, params)
    {:noreply, assign(socket, :form, Component.to_form(merged, as: :group))}
  end

  # Language tab switch from the tabs component. handle_switch_language/2 debounces
  # and, via the hook mount_multilang/1 attached, flips :current_lang — which
  # re-renders the name inputs so the active language's field is shown.
  def handle_event("switch_language", %{"lang" => lang_code}, socket) do
    {:noreply, handle_switch_language(socket, lang_code)}
  end

  # One way and site-wide (every post URL of the group changes), so it sits
  # outside the form behind a confirmation; the old URLs keep working (301).
  def handle_event("convert_to_slug_mode", _params, socket) do
    if Access.can_manage_groups?(Access.scope(socket)) do
      slug = socket.assigns.group["slug"]

      case Publishing.convert_to_slug_mode(slug,
             actor_uuid: Shared.actor_uuid_from_socket(socket)
           ) do
        {:ok, %{converted: count}} ->
          {:noreply,
           socket
           |> assign(:group, find_group(slug) || socket.assigns.group)
           |> put_flash(
             :info,
             ngettext(
               "Converted to readable URLs: %{count} post has a new address; its old one redirects.",
               "Converted to readable URLs: %{count} posts have new addresses; the old ones redirect.",
               count
             )
           )}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, Errors.message(reason))}
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("You don't have permission to manage publishing groups"))}
    end
  end

  def handle_event("save", %{"group" => params} = all_params, socket) do
    if Access.can_manage_groups?(Access.scope(socket)) do
      save_group(params, all_params, socket)
    else
      {:noreply,
       put_flash(socket, :error, gettext("You don't have permission to manage publishing groups"))}
    end
  end

  def handle_event("cancel", _params, socket) do
    {:noreply, push_navigate(socket, to: Routes.path("/admin/publishing"))}
  end

  # The group's default media folder (issue #73): saved on pick, re-checked
  # against the right and against live folders (the tree may be old).
  @impl true
  def handle_info({TreePicker, "media-folder-picker", pick}, socket) do
    slug = socket.assigns.group["slug"]

    with true <- Access.can_manage_groups?(Access.scope(socket)),
         %{} = group <- DBStorage.get_group_by_slug(slug),
         folder = if(pick in [nil, Tree.root_id()], do: nil, else: pick),
         {:ok, _} <- MediaFolders.set_default_folder(group, folder) do
      {:noreply,
       socket
       |> assign_media_folder(slug)
       |> put_flash(
         :info,
         if(folder,
           do: gettext("New pictures of this group go to the folder you picked."),
           else: gettext("New pictures of this group stay where they are uploaded.")
         )
       )}
    else
      false ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("You don't have permission to manage publishing groups")
         )}

      _ ->
        {:noreply,
         socket
         |> assign_media_folder(slug)
         |> put_flash(:error, gettext("That folder is no longer in the media library."))}
    end
  end

  def handle_info(msg, socket) do
    Logger.debug("[Publishing.Web.Edit] unhandled message: #{inspect(msg)}")
    {:noreply, socket}
  end

  # With the host's hooks configured the group's folder is theirs, made and
  # moved by them: no picker then (`MediaFolders`).
  defp assign_media_folder(socket, slug) do
    hooks? = MediaFolders.enabled?()
    group = if hooks?, do: nil, else: DBStorage.get_group_by_slug(slug)

    socket
    |> Component.assign(:media_hooks?, hooks?)
    |> Component.assign(
      :media_default_folder,
      case MediaFolders.default_folder(group) do
        %{uuid: uuid} -> uuid
        nil -> nil
      end
    )
    |> Component.assign(:media_folder_tree, if(hooks?, do: [], else: media_folder_tree()))
  end

  defp media_folder_tree do
    nodes =
      Storage.list_all_folders()
      |> Enum.filter(&Libraries.media?(&1.library_uuid))
      |> Tree.from_flat(node: &%{name: &1.name, icon: "hero-folder"})

    [Tree.root(gettext("None: leave pictures where they are uploaded"), nodes)]
  rescue
    _ -> [Tree.root(gettext("None: leave pictures where they are uploaded"), [])]
  end

  defp find_group(slug) do
    Publishing.list_groups()
    |> Enum.find(&(&1["slug"] == slug))
  end

  defp group_changeset_message(changeset) do
    if Keyword.has_key?(changeset.errors, :slug) do
      gettext("That slug is already used by another group.")
    else
      gettext("Couldn't save the group — please check the values and try again.")
    end
  end

  defp group_form_params(group) do
    %{
      "name" => group["name"],
      "name_i18n" => group["name_i18n"] || %{},
      "slug" => group["slug"],
      "listing_sort" => group["listing_sort"],
      "listing_layout" => group["listing_layout"],
      "show_post_count" => group["show_post_count"],
      "show_breadcrumbs" => group["show_breadcrumbs"],
      "post_date_position" => group["post_date_position"],
      "post_width" => group["post_width"],
      "notes_style" => group["notes_style"],
      "show_featured_image" => group["show_featured_image"],
      "show_reading_time" => group["show_reading_time"],
      "featured_enabled" => group["featured_enabled"],
      "featured_layout" => group["featured_layout"],
      "featured_style" => group["featured_style"],
      "newest_enabled" => group["newest_enabled"],
      "newest_layout" => group["newest_layout"],
      "newest_style" => group["newest_style"],
      "show_top_back_link" => group["show_top_back_link"],
      "listing_image_links" => group["listing_image_links"],
      "listing_animations" => group["listing_animations"],
      "show_prev_next" => group["show_prev_next"],
      "search_enabled" => group["search_enabled"],
      "sitemap_exclude" => group["sitemap_exclude"],
      "show_categories" => group["show_categories"],
      "category_chips_position" => group["category_chips_position"],
      "related_posts" => group["related_posts"],
      "listing_show_categories" => group["listing_show_categories"],
      "listing_category_filter" => group["listing_category_filter"],
      "public_listing" => group["public_listing"],
      "views_enabled" => group["views_enabled"],
      "comments_enabled" => group["comments_enabled"],
      "show_view_counts" => group["show_view_counts"],
      "scrollbar_style" => group["scrollbar_style"],
      "scroll_progress_enabled" => group["scroll_progress_enabled"],
      "scroll_headings_enabled" => group["scroll_headings_enabled"],
      "scroll_timeline_enabled" => group["scroll_timeline_enabled"],
      "scroll_timeline_granularity" => group["scroll_timeline_granularity"]
    }
  end

  # A form value is "on" whether it arrives as a boolean (initial mount, from the
  # group map) or a string (a "validate" round-trip serializes checkboxes to
  # "true"/"false"). Used to reveal a dependent field only when its toggle is on.
  defp checked?(value), do: value in [true, "true"]

  # The non-primary language tabs — one translatable name input each.
  defp secondary_language_tabs(tabs), do: Enum.reject(tabs, & &1.is_primary)

  @doc false
  # The order of the post list and the editor's language line: the primary
  # language first, then the others by code (core builds the tabs in the
  # order the languages were enabled).
  @spec sort_language_tabs([map()]) :: [map()]
  def sort_language_tabs(tabs) when is_list(tabs) do
    {primary, others} = Enum.split_with(tabs, &(&1[:is_primary] == true))
    primary ++ Enum.sort_by(others, &String.downcase(to_string(&1[:code])))
  end

  def sort_language_tabs(other), do: other

  # The header names the group (`page_heading`, linked to its posts) and the
  # browser tab reads "Edit <name>"; the trail stops at Publishing. A save
  # that stays on the page re-derives both, a rename included.
  defp assign_group_titles(socket, group, slug) do
    name =
      Enum.find([group["name"], slug], &(is_binary(&1) and String.trim(&1) != "")) ||
        gettext("Untitled")

    socket
    |> assign(:page_title, gettext("Edit %{name}", name: name))
    |> assign(:page_heading, name)
    |> assign(:page_heading_path, Routes.path("/admin/publishing/#{slug}"))
    |> assign(:page_crumbs, group_crumbs(name, slug))
  end

  # A core without `page_heading` (it came with `<.datetime_input>`, after this
  # module's floor) draws no heading link, so the trail carries the group.
  defp group_crumbs(name, slug) do
    if SiteDatetimeInput.core?(),
      do: [],
      else: [%{label: name, path: Routes.path("/admin/publishing/#{slug}")}]
  end

  # Incoming params win key by key; `name_i18n` merges per language so a
  # validate that carries one tab's value cannot drop the others.
  defp merge_form_params(current, incoming) when is_map(current) do
    Map.merge(current, incoming, fn
      "name_i18n", %{} = old, %{} = new -> Map.merge(old, new)
      _key, _old, new -> new
    end)
  end

  defp merge_form_params(_current, incoming), do: incoming

  # Current value of a per-language name override out of the form params. The
  # form carries `name_i18n` as a `%{lang => name}` map (seeded on mount, echoed
  # back on every "validate"), so a tab switch never loses a typed translation.
  defp name_i18n_value(form, code) do
    case form[:name_i18n].value do
      %{} = map -> Map.get(map, code, "")
      _ -> ""
    end
  end

  # Label/value pairs for the timeline-granularity <select>. Values must match
  # Publishing.Constants.timeline_granularities/0.
  defp timeline_granularity_options do
    [
      {gettext("Automatic (fit to the posts)"), "auto"},
      {gettext("By year"), "year"},
      {gettext("By month"), "month"},
      {gettext("By day"), "day"}
    ]
  end

  # Label/value pairs for the featured-layout <select>. Values must match
  # Publishing.Constants.featured_layouts/0.
  defp featured_layout_options do
    [
      {gettext("Hero band — a large banner above the list"), "hero"},
      {gettext("Highlighted card — a larger card within the grid"), "card"}
    ]
  end

  # Same vocabulary for the latest-post <select> — values must match
  # Publishing.Constants.newest_layouts/0, which mirrors featured_layouts/0.
  defp newest_layout_options, do: featured_layout_options()

  # Label/value pairs for the band-style <select>s (Featured + Latest share
  # the vocabulary). Values must match Publishing.Constants.band_styles/0.
  defp band_style_options do
    [
      {gettext("Classic — image beside or above the text"), "classic"},
      {gettext("Cover — the image is the background, text overlaid"), "cover"},
      {gettext("Cover panel — background image with a solid text panel"), "cover_panel"},
      {gettext("Minimal — text only, no image"), "minimal"},
      {gettext("Top image — a wide image banner above the text"), "top"}
    ]
  end

  # Values must match Publishing.Constants.public_listings/0.
  defp public_listing_options do
    [
      {gettext("Publishing renders it"), "publishing"},
      {gettext("The site renders it (posts stay here)"), "host"},
      {gettext("The site renders it and the category and tag pages"), "host_with_archives"}
    ]
  end

  # Values must match Publishing.Constants.category_chips_positions/0.
  defp category_chips_position_options do
    [
      {gettext("Above the title"), "top"},
      {gettext("Beside the date"), "date"},
      {gettext("After the content"), "bottom"}
    ]
  end

  # Values must match Publishing.Constants.related_posts_options/0.
  defp related_posts_options do
    [
      {gettext("Off"), "off"},
      {gettext("3 posts"), "3"},
      {gettext("6 posts"), "6"}
    ]
  end

  # Label/value pairs for the listing-sort <select>. Values must match
  # Publishing.Constants.listing_sorts/0.
  defp listing_sort_options do
    [
      {gettext("Newest first (by publish date)"), "newest"},
      {gettext("Oldest first (by publish date)"), "oldest"}
    ]
  end

  # Label/value pairs for the listing-layout <select>. Values must match
  # Publishing.Constants.listing_layouts/0.
  defp listing_layout_options do
    [
      {gettext("Grid — cards with images"), "grid"},
      {gettext("List — horizontal rows with a thumbnail"), "list"},
      {gettext("Minimal — date and title only, no images"), "minimal"}
    ]
  end

  # Label/value pairs for the post-date-position <select>. Values must match
  # Publishing.Constants.post_date_positions/0.
  defp post_date_position_options do
    [
      {gettext("Below the title"), "below"},
      {gettext("Above the title"), "above"},
      {gettext("Hidden"), "hidden"}
    ]
  end

  # Label/value pairs for the post-width <select>. Values must match
  # Publishing.Constants.post_widths/0.
  defp post_width_options do
    [
      {gettext("Narrow"), "narrow"},
      {gettext("Normal"), "normal"},
      {gettext("Wide"), "wide"}
    ]
  end

  # Label/value pairs for the author-notes-style <select>. Values must match
  # Publishing.Constants.notes_styles/0. These ARE the two styles' proper
  # names — keep the labels descriptive so writers know what each one does.
  defp notes_style_options do
    [
      {gettext("Footnotes — numbered refs, notes collected at the bottom"), "footnotes"},
      {gettext("Slide-out panel — click the phrase, note opens on the right"), "panel"}
    ]
  end

  # Label/value pairs for the scrollbar-style <select>. Values must match
  # Publishing.Constants.scrollbar_styles/0.
  defp scrollbar_style_options do
    [
      {gettext("Default — the browser's native scrollbar"), "default"},
      {gettext("Branded — recolored to match the theme"), "branded"},
      {gettext("Thin — branded and slimmer"), "thin"}
    ]
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6">
      <div class="w-full max-w-2xl mx-auto space-y-6">
        <.form
          for={@form}
          id="group-edit-form"
          phx-change="validate"
          phx-submit="save"
          class="space-y-6"
        >
          <%!-- One card per group of settings (core's form_section), the
            Save row under the last one. --%>
          <.form_section title={gettext("General")} body_class="space-y-5" data-group-general>
            <%!-- Group Name — translatable per language. The primary-language
                  name is the required `name` column; other languages are
                  optional overrides stored in data["name_i18n"], falling back
                  to the primary name when blank. All inputs stay in the DOM
                  (only the active language's is visible) so switching tabs
                  never drops a typed translation. --%>
            <%!-- When multiple languages are active, the group name is
                  translatable — set it apart in a tinted, bordered region (like
                  the reference multilang forms) so it's clear which field is
                  language-scoped and which (slug, settings) are not. --%>
            <div class={
              # The negative margin keeps the name's input as wide as the
              # slug's below it: the region's padding sits in the card's.
              @show_multilang_tabs &&
                "-mx-3 sm:-mx-4 rounded-lg border border-base-200 bg-base-200/40 p-3 sm:p-4"
            }>
              <%!-- Bundled tabs + AI-translate row (canonical placement:
                a compact row tucked under the tabs). --%>
              <.ai_multilang_tabs
                :if={@show_multilang_tabs}
                multilang_enabled={@multilang_enabled}
                language_tabs={@language_tabs}
                current_lang={@current_lang}
                class=""
                ai_translate={FormGlue.ai_translate_config(assigns)}
              />

              <.multilang_fields_wrapper
                multilang_enabled={@multilang_enabled}
                current_lang={@current_lang}
              >
                <:skeleton>
                  <div class="space-y-2">
                    <div class="bg-base-content/15 rounded h-4 w-24 animate-pulse"></div>
                    <div class="bg-base-content/15 rounded h-12 w-full animate-pulse"></div>
                  </div>
                </:skeleton>

                <%!-- The primary-language name is the required `name` column;
                      other languages are optional overrides in data["name_i18n"].
                      All inputs stay in the DOM (only the active language's is
                      visible) so switching tabs never drops a typed value. --%>
                <div class={@multilang_enabled && @current_lang != @primary_language && "hidden"}>
                  <.input
                    field={@form[:name]}
                    type="text"
                    label={gettext("Group Name")}
                    placeholder={gettext("e.g. Product Updates")}
                  />
                </div>

                <div
                  :for={tab <- secondary_language_tabs(@language_tabs)}
                  class={@current_lang != tab.code && "hidden"}
                >
                  <.input
                    id={"group_name_i18n_#{tab.code}"}
                    name={"group[name_i18n][#{tab.code}]"}
                    value={name_i18n_value(@form, tab.code)}
                    type="text"
                    label={gettext("Group Name (%{lang})", lang: tab.name)}
                    placeholder={@form[:name].value}
                  />
                  <p class="text-xs text-base-content/60 mt-1">
                    {gettext("Leave blank to use the primary-language name.")}
                  </p>
                </div>
              </.multilang_fields_wrapper>
            </div>

            <div class="space-y-2">
              <.input
                field={@form[:slug]}
                type="text"
                label={gettext("Slug")}
                placeholder={gettext("e.g. product-updates")}
                required
              />
              <div
                :if={PublicUrl.blocked_by_slug?(@group["slug"])}
                role="alert"
                class="alert alert-warning text-sm"
                data-group-unserved
              >
                <.icon name="hero-exclamation-triangle" class="w-5 h-5 shrink-0" />
                <span>
                  {gettext(
                    "This group's pages are not shown on the site: PhoenixKit uses the address /%{slug} for its own pages. Choose a different slug to publish them.",
                    slug: @group["slug"]
                  )}
                </span>
              </div>
              <%!-- One compact hint: what the slug is for and its format; the
                field's own error says what is wrong with a typed one. --%>
              <p class="text-xs text-base-content/60">
                {gettext("The slug is used in URLs for this group's public pages.")}
                {gettext(
                  "Only lowercase letters (a-z), numbers (0-9), and hyphens (-) are allowed. Must not start or end with a hyphen."
                )}
                <span class="whitespace-nowrap">
                  {gettext("Valid examples")}: <code class="font-mono">blog</code>,
                  <code class="font-mono">product-updates</code>
                </span>
              </p>
            </div>

            <div class="rounded-box bg-base-200/60 px-4 py-3 text-sm text-base-content/70">
              <p>
                <span class="font-semibold">{gettext("URL mode")}:</span>
                <%= case @group["mode"] do %>
                  <% "slug" -> %>
                    {gettext("Slug-based")} · {gettext("Semantic URLs ideal for evergreen content.")}
                  <% _ -> %>
                    {gettext("Timestamp-based")} · {gettext(
                      "Chronological URLs ideal for news and updates."
                    )}
                <% end %>
              </p>
            </div>
          </.form_section>

          <%!-- Listing page: the public index that lists this group's posts --%>
          <.form_section title={gettext("Listing page")} body_class="space-y-4">
            <:subtitle>{gettext("The public page that lists this group's posts (e.g. /blog).")}</:subtitle>

            <.select
              field={@form[:listing_sort]}
              label={gettext("Post order")}
              options={listing_sort_options()}
            />

            <.select
              field={@form[:listing_layout]}
              label={gettext("Listing layout")}
              options={listing_layout_options()}
            />

            <.select
              field={@form[:public_listing]}
              label={gettext("Rendered by")}
              options={public_listing_options()}
            />
            <p class="-mt-2 text-xs text-base-content/60">
              {gettext(
                "For a site that draws its own listing at this group's address: its router answers there, and post pages and feeds stay with Publishing."
              )}
            </p>

            <.checkbox field={@form[:listing_show_categories]}>
              {gettext("Show categories on the cards")}
              <:description>
                {gettext("Each post's categories on its card, in the category's colour and icon.")}
              </:description>
            </.checkbox>

            <.checkbox field={@form[:listing_category_filter]}>
              {gettext("Show a category filter")}
              <:description>
                {gettext(
                  "The group's categories above the listing; readers can pick one or several."
                )}
              </:description>
            </.checkbox>

            <.checkbox field={@form[:search_enabled]}>
              {gettext("Show a search box")}
              <:description>
                {gettext("Readers can search this group's published posts by title and text.")}
              </:description>
            </.checkbox>

            <.checkbox field={@form[:show_post_count]}>
              {gettext("Show the post count")}
              <:description>
                {gettext("The total number of posts, shown under the listing title.")}
              </:description>
            </.checkbox>

            <.checkbox field={@form[:featured_enabled]}>
              {gettext("Highlight featured posts")}
              <:description>
                {gettext(
                  "Posts marked featured in the editor are pinned to the top and shown larger."
                )}
              </:description>
            </.checkbox>

            <div :if={checked?(@form[:featured_enabled].value)} class="pl-8 space-y-4">
              <.select
                field={@form[:featured_layout]}
                label={gettext("Featured layout")}
                options={featured_layout_options()}
              />
              <.select
                field={@form[:featured_style]}
                label={gettext("Featured style")}
                options={band_style_options()}
              />
            </div>

            <.checkbox field={@form[:newest_enabled]}>
              {gettext("Highlight the latest post")}
              <:description>
                {gettext(
                  "The most recent post is pinned into its own 'Latest' band under any featured posts and shown larger."
                )}
              </:description>
            </.checkbox>

            <div :if={checked?(@form[:newest_enabled].value)} class="pl-8 space-y-4">
              <.select
                field={@form[:newest_layout]}
                label={gettext("Latest layout")}
                options={newest_layout_options()}
              />
              <.select
                field={@form[:newest_style]}
                label={gettext("Latest style")}
                options={band_style_options()}
              />
            </div>

            <.checkbox field={@form[:listing_image_links]}>
              {gettext("Clickable card images")}
              <:description>
                {gettext("A post card's image clicks through to the post, same as the title.")}
              </:description>
            </.checkbox>

            <.checkbox field={@form[:listing_animations]}>
              {gettext("Card hover animations")}
              <:description>
                {gettext("Cards lift slightly on hover as a click cue.")}
              </:description>
            </.checkbox>

            <.checkbox field={@form[:scroll_timeline_enabled]}>
              {gettext("Show a date-timeline rail")}
              <:description>
                {gettext("A clickable date rail down the side to jump through the archive.")}
              </:description>
            </.checkbox>

            <div :if={checked?(@form[:scroll_timeline_enabled].value)} class="pl-8">
              <.select
                field={@form[:scroll_timeline_granularity]}
                label={gettext("Timeline markers")}
                options={timeline_granularity_options()}
              />
            </div>

            <.checkbox field={@form[:sitemap_exclude]}>
              {gettext("Exclude this group from the sitemap")}
              <:description>
                {gettext("Neither the listing nor any post in this group is listed in the sitemap.")}
              </:description>
            </.checkbox>
          </.form_section>

          <%!-- Post page: an individual article --%>
          <.form_section title={gettext("Post page")} body_class="space-y-4">
            <:subtitle>{gettext("What shows on an individual post and how it's laid out.")}</:subtitle>

            <.select
              field={@form[:post_width]}
              label={gettext("Content width")}
              options={post_width_options()}
            />

            <.select
              field={@form[:post_date_position]}
              label={gettext("Post date position")}
              options={post_date_position_options()}
            />

            <.select
              field={@form[:notes_style]}
              label={gettext("Author notes style")}
              options={notes_style_options()}
            />

            <.checkbox field={@form[:show_breadcrumbs]}>
              {gettext("Show the breadcrumb trail")}
              <:description>
                {gettext("The 'Home / Blog / …' navigation trail above the title.")}
              </:description>
            </.checkbox>

            <.checkbox field={@form[:show_featured_image]}>
              {gettext("Show the featured image")}
              <:description>
                {gettext("A large hero image above the title.")}
              </:description>
            </.checkbox>

            <.checkbox field={@form[:show_top_back_link]}>
              {gettext("Show the top back link")}
              <:description>
                <%!-- The group's name is user text: a long word breaks. --%>
                <span class="wrap-anywhere" data-back-link-hint>
                  {gettext(
                    "A subtle 'Back to %{group}' link above the post, mirroring the footer button.",
                    group: @group["name"]
                  )}
                </span>
              </:description>
            </.checkbox>

            <.checkbox field={@form[:show_categories]}>
              {gettext("Show category chips")}
              <:description>
                {gettext("Linked category badges, each leading to its archive page.")}
              </:description>
            </.checkbox>

            <.select
              field={@form[:category_chips_position]}
              label={gettext("Category chip position")}
              options={category_chips_position_options()}
            />

            <.select
              field={@form[:related_posts]}
              label={gettext("More from this category")}
              options={related_posts_options()}
            />

            <.checkbox field={@form[:comments_enabled]}>
              {gettext("Enable comments")}
              <:description>
                {gettext(
                  "A comment thread under each post. Requires the Comments module; logged-in readers can post."
                )}
              </:description>
            </.checkbox>

            <.checkbox field={@form[:views_enabled]}>
              {gettext("Count views")}
              <:description>
                {gettext(
                  "Per-day view counts; bot-filtered and session-deduped, no reader data stored."
                )}
              </:description>
            </.checkbox>

            <div :if={checked?(@form[:views_enabled].value)} class="pl-8">
              <.checkbox field={@form[:show_view_counts]}>
                {gettext("Show view counts")}
                <:description>
                  {gettext("A subtle 'N views' line on the post page.")}
                </:description>
              </.checkbox>
            </div>

            <.checkbox field={@form[:show_prev_next]}>
              {gettext("Show previous/next navigation")}
              <:description>
                {gettext(
                  "Chronological newer/older post links at the bottom of the post page."
                )}
              </:description>
            </.checkbox>

            <.checkbox field={@form[:show_reading_time]}>
              {gettext("Show the reading time")}
              <:description>
                {gettext("An estimated 'N min read' under the title.")}
              </:description>
            </.checkbox>

            <.checkbox field={@form[:scroll_progress_enabled]}>
              {gettext("Show a reading-progress bar")}
              <:description>
                {gettext("A thin bar at the top that fills as the reader scrolls.")}
              </:description>
            </.checkbox>

            <.checkbox field={@form[:scroll_headings_enabled]}>
              {gettext("Show a heading navigation rail")}
              <:description>
                {gettext("A side rail of the post's headings; hidden on short posts.")}
              </:description>
            </.checkbox>
          </.form_section>

          <%!-- Appearance: applies to every public page in this group --%>
          <.form_section title={gettext("Appearance")} body_class="space-y-4">
            <:subtitle>{gettext("Applies to every public page in this group.")}</:subtitle>

            <.select
              field={@form[:scrollbar_style]}
              label={gettext("Scrollbar style")}
              options={scrollbar_style_options()}
            />
            <p class="text-xs text-base-content/60 -mt-2">
              {gettext(
                "Only recolors the real scrollbar — keyboard and touch scrolling stay normal."
              )}
            </p>
          </.form_section>

          <%!-- Two submits, entities-form pattern: the exit button rides a
            name/value pair into the params; plain Save stays on the page.
            Core's footer order, as on New: extras, Cancel, Submit. --%>
          <.form_actions
            cancel_to={Routes.path("/admin/publishing")}
            submit_label={gettext("Save")}
            submit_icon="hero-check"
            class="flex-wrap"
          >
            <.button
              type="submit"
              name="exit"
              value="true"
              variant="outline"
              class="btn-primary"
              phx-disable-with={gettext("Saving…")}
            >
              <.icon name="hero-check" class="w-4 h-4 mr-1" /> {gettext("Save and exit")}
            </.button>
          </.form_actions>
        </.form>
        <%!-- Readable URLs for a timestamp group (ModeConversion): outside
          the form, one way, behind a confirmation. --%>
        <.form_section
          :if={@group["mode"] == "timestamp"}
          title={gettext("Readable URLs")}
          icon="hero-link"
          body_class="space-y-3"
          data-convert-to-slugs
        >
          <p class="text-sm text-base-content/70">
            {gettext(
              "Give every post an address from its title (/news/release-notes instead of /news/2026-11-06/01:13). The old addresses keep working: they redirect. This cannot be undone."
            )}
          </p>
          <.button
            type="button"
            phx-click="convert_to_slug_mode"
            data-confirm={
              gettext("Change every post's address in this group to one made from its title?")
            }
            class="btn-warning btn-sm self-start"
          >
            {gettext("Convert to readable URLs")}
          </.button>
        </.form_section>
        <%!-- Where the group's pictures are filed (issue #73). Outside the
          group form: it saves on pick. --%>
        <.form_section
          title={gettext("Media folder")}
          icon="hero-folder"
          body_class="space-y-3"
          data-group-media-folder
        >
          <p :if={@media_hooks?} class="text-sm text-base-content/70">
            {gettext(
              "This site files each group's pictures in a folder of its own, set up in its configuration."
            )}
          </p>
          <div :if={not @media_hooks?} class="space-y-2">
            <p class="text-sm text-base-content/70">
              {gettext(
                "Pictures added in this group's posts (picked, pasted or dropped) are filed in this folder of the media library."
              )}
            </p>
            <.live_component
              module={TreePicker}
              id="media-folder-picker"
              tree={@media_folder_tree}
              value={@media_default_folder || Tree.root_id()}
              field
              placeholder={gettext("None")}
            />
          </div>
        </.form_section>
        <%!-- Default access for the group's new posts (PostAccess). Outside
          the group form: the panel saves on its own. --%>
        <div :if={@group["uuid"]}>
          <.live_component
            module={PhoenixKit.Modules.Publishing.Web.Components.AccessPanel}
            id="group-access-panel"
            owner={{:group, @group["uuid"]}}
            scope={@phoenix_kit_current_scope}
            variant={:page}
          />
        </div>
        <%!-- Outside the group form — the modal carries its own selector
          <form>s and HTML forbids nesting them. --%>
        <.ai_translate_modal ai_translate={FormGlue.ai_translate_config(assigns)} />
      </div>
    </div>
    """
  end

  # After a refused save the form keeps what was there under the submitted
  # params, as "validate" does: a dependent block hidden while its toggle is off
  # submits no inputs, and a form rebuilt from the raw params alone showed the
  # first option of each select on re-ticking it, which the next Save stored.
  defp failed_save_form(socket, params) do
    socket.assigns.form.source
    |> merge_form_params(params)
    |> Component.to_form(as: :group)
  end

  defp save_group(params, all_params, socket) do
    # The "Save and exit" submit button rides `name="exit" value="true"` into
    # the params (entities-form pattern); the plain Save button omits it.
    exit? = all_params["exit"] == "true"
    previous_slug = socket.assigns.group["slug"]

    case Publishing.update_group(previous_slug, params,
           actor_uuid: Shared.actor_uuid_from_socket(socket)
         ) do
      {:ok, updated_group} ->
        # No broadcast here — Groups.update_group/3 already broadcasts
        # {:group_updated, group} after the DB write; a second one from the LV
        # made every subscriber refresh twice per save.
        updated_form = Component.to_form(group_form_params(updated_group), as: :group)

        socket =
          socket
          |> assign(:group, updated_group)
          |> assign(:form, updated_form)
          |> assign_group_titles(updated_group, updated_group["slug"])
          |> put_flash(:info, gettext("Group updated"))

        cond do
          exit? ->
            {:noreply,
             push_navigate(socket, to: Routes.path("/admin/publishing/#{updated_group["slug"]}"))}

          updated_group["slug"] != previous_slug ->
            # Staying, but this page's URL embeds the (now old) slug — remount
            # the editor at its new address so a reload doesn't 404.
            {:noreply,
             push_navigate(socket,
               to: Routes.path("/admin/publishing/edit-group/#{updated_group["slug"]}")
             )}

          true ->
            {:noreply, socket}
        end

      {:error, :invalid_name} ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("Please provide a valid group name."))
         |> assign(:form, failed_save_form(socket, params))}

      {:error, :invalid_slug} ->
        {:noreply,
         socket
         |> put_flash(:error, Errors.group_slug_message(params["slug"]))
         |> assign(:form, failed_save_form(socket, params))}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("Group not found"))
         |> push_navigate(to: Routes.path("/admin/publishing"))}

      # DBStorage changeset errors pass through Groups.update_group — the
      # reachable ones are the slug unique-constraint (renaming onto another
      # group's slug) and the 255-char name length. Without this clause the
      # save crashed with CaseClauseError and the whole form was lost.
      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> put_flash(:error, group_changeset_message(changeset))
         |> assign(:form, failed_save_form(socket, params))}
    end
  rescue
    # Narrow to the realistic failure classes (DB errors, optimistic-lock
    # races, query construction). Leaves system errors / programmer mistakes
    # / ArithmeticError etc. to crash the LV with a useful stacktrace.
    e in [
      Ecto.QueryError,
      Ecto.ConstraintError,
      Ecto.StaleEntryError,
      DBConnection.ConnectionError
    ] ->
      Logger.error(
        "[Publishing.Edit] Group save failed: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      {:noreply,
       put_flash(
         socket,
         :error,
         gettext("Something went wrong while saving this group.") <>
           " " <> Errors.truncate_for_log(Exception.message(e), 200)
       )}
  end
end
