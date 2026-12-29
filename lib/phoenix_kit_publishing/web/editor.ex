defmodule PhoenixKit.Modules.Publishing.Web.Editor do
  @moduledoc """
  Markdown editor for publishing posts.

  This LiveView handles post editing with support for:
  - Simultaneous editing (a live-editing room for the body, field-level saves,
    presence faces)
  - AI translation
  - Version management
  - Multi-language support
  - Autosave
  - Media selection

  The implementation is split into submodules:
  - Editor.Collaborative - Live editing, field-save sync and presence
  - Editor.Translation - AI translation workflow
  - Editor.Versions - Version switching and creation
  - Editor.Forms - Form building and normalization
  - Editor.Persistence - Save operations
  - Editor.Helpers - Shared utilities
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitPublishing.Gettext

  # Suppress dialyzer warnings for pattern matches
  @dialyzer {:nowarn_function, handle_event: 3}

  # `PhoenixKitOG` is an optional plugin. Every call site is guarded
  # with `Code.ensure_loaded?/1`, but the compiler still warns unless
  # we tell it the symbol is expected to be undefined in that case.
  @compile {:no_warn_undefined, PhoenixKitOG}

  alias Phoenix.LiveView.JS
  alias PhoenixKit.Modules.Languages.DialectMapper
  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.BodyImages
  alias PhoenixKit.Modules.Publishing.Collab
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.Errors
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.MediaFolders
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.PublicUrl
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub
  alias PhoenixKit.Modules.Publishing.ScheduledRelease
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.SiteSettings
  alias PhoenixKit.Modules.Publishing.SlugHelpers
  alias PhoenixKit.Modules.Publishing.Web.Controller.Language, as: ControllerLanguage
  alias PhoenixKit.Modules.Publishing.Web.CSP
  alias PhoenixKit.Modules.Storage
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAI, as: AI
  import Leaf, only: [leaf_editor: 1]

  alias PhoenixKit.Modules.Publishing.Hashtags
  alias PhoenixKit.Modules.Publishing.Renderer

  # Submodule aliases
  alias PhoenixKit.Modules.Publishing.Web.Editor.Collaborative
  alias PhoenixKit.Modules.Publishing.Web.Editor.ComponentDialog
  alias PhoenixKit.Modules.Publishing.Web.Editor.Forms
  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers
  alias PhoenixKit.Modules.Publishing.Web.Editor.Persistence
  alias PhoenixKit.Modules.Publishing.Web.Editor.Status
  alias PhoenixKit.Modules.Publishing.Web.Editor.Translation
  alias PhoenixKit.Modules.Publishing.Web.Editor.Versions
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML
  alias PhoenixKit.Modules.Publishing.Web.PostEditors
  alias PhoenixKit.Utils.Date, as: UtilsDate

  # Import publishing-specific components
  import PhoenixKitWeb.Components.LanguageSwitcher
  import PhoenixKit.Modules.Publishing.Web.Components.VersionSwitcher
  import PhoenixKit.Modules.Publishing.Web.Components.EditorFaces, only: [editor_faces: 1]

  import PhoenixKit.Modules.Publishing.Web.Components.SiteDatetimeInput,
    only: [site_datetime_input: 1]

  require Logger

  # Save quickly — DB writes are ~5ms, no reason to delay
  @autosave_debounce_ms 500
  # A switch, a preview or a translation waits for Leaf to hand its buffer
  # over (`after_flush/2`): after this long the editor says it is still
  # collecting the edits, and after the second interval it gives the click
  # up rather than act on what the server holds — acting would drop the
  # keystrokes the late reply carries.
  @flush_slow_ms 1_500
  @flush_abandon_ms 6_000
  # How long a live document's last operations get to reach the room after
  # Leaf's flush reply (Leaf sends them every 40 ms while typing).
  @collab_settle_ms 150

  @leaf_editor_modes [:visual, :hybrid, :markdown, :html]
  # Fallback when the site-wide setting is unavailable (no repo).
  # Markdown, not :hybrid, to match what this editor always opened in before
  # it honored the setting — the PHK component blocks are markdown-first.
  @default_editor_mode :markdown

  # ============================================================================
  # Template Helper Delegations
  # ============================================================================

  defdelegate featured_image_preview_url(value), to: Helpers
  defdelegate audio_preview_url(value), to: Helpers
  defdelegate format_language_list(codes), to: Helpers

  defdelegate build_editor_languages(post, enabled_languages, current_language),
    to: Helpers

  # JS command for language switching. Skeleton visibility is controlled
  # server-side via @editor_loading assign — the switch_language handler sets
  # it to true (showing skeleton, hiding fields), and handle_params sets it
  # back to false when the new language data is ready.
  defp switch_lang_js(lang_code, current_lang) do
    if lang_code == current_lang do
      %JS{}
    else
      JS.push("switch_language", value: %{language: lang_code})
    end
  end

  # True when the PhoenixKitOG plugin is installed AND the admin has
  # flipped its kill switch on. In that case the editor's OG-image
  # override becomes a fallback — the plugin renders a template-driven
  # image whenever an assignment resolves for this post.
  defp og_module_active? do
    Code.ensure_loaded?(PhoenixKitOG) and
      function_exported?(PhoenixKitOG, :enabled?, 0) and
      PhoenixKitOG.enabled?()
  rescue
    _ -> false
  end

  # Asks the OG plugin to render the current post through whatever
  # template resolves for it, returning a URL — or nil if nothing
  # resolves or the plugin isn't installed. Called from the editor
  # template so the preview updates whenever the post assign changes.
  defp og_preview_url(nil, _language), do: nil

  defp og_preview_url(post, language) do
    if og_module_active?() and function_exported?(PhoenixKitOG, :preview_og_image_url, 3) do
      case PhoenixKitOG.preview_og_image_url(post, nil, language) do
        {:ok, url} -> url
        _ -> nil
      end
    end
  rescue
    _ -> nil
  end

  # Site-wide default editor mode (admin-set under Settings → Content Editor).
  # Settings reads can raise when no repo is configured — hence the rescue.
  # Mirrors phoenix_kit_posts, which reads the same setting.
  defp default_editor_mode do
    normalize_editor_mode(Settings.get_editor_mode())
  rescue
    _ -> @default_editor_mode
  end

  # Leaf's mode clauses have no catch-all, so anything unrecognised must be
  # normalised here rather than blowing up inside Leaf. Core already promises
  # one of the four atoms (`Settings.get_editor_mode/0` folds an unknown
  # stored string to `:hybrid` itself), so the catch-all is a contract guard,
  # not a live branch — a string-matching clause here was dead code, and
  # dialyzer said so.
  defp normalize_editor_mode(mode) when mode in @leaf_editor_modes, do: mode

  defp normalize_editor_mode(_mode), do: @default_editor_mode

  # ============================================================================
  # Mount
  # ============================================================================

  @impl true
  def mount(params, _session, socket) do
    group_slug = params["group"] || params["category"] || params["type"]

    # A rename of this group is followed in place (`{:group_updated, _}` below).
    if connected?(socket), do: PublishingPubSub.subscribe_to_groups()

    ai_endpoints = Translation.list_ai_endpoints()

    socket =
      socket
      |> assign(:project_title, SiteSettings.project_title())
      |> assign(:page_title, gettext("Edit"))
      |> assign(:page_section, gettext("Publishing"))
      |> assign(:page_section_path, Routes.path("/admin/publishing"))
      |> assign(:group_slug, group_slug)
      # Every handle_params branch that renders reads the group (mode and
      # name together) and assigns its name; reading it here as well was a
      # query per mount for a value replaced before the first render.
      |> assign(:group_name, group_slug)
      |> assign_page_trail(nil)
      |> assign(:show_media_selector, false)
      |> assign(:body_upload_doc, nil)
      |> assign(:draft_nonce, nil)
      |> assign(:draft_became_uuid, nil)
      |> allow_upload(:body_images,
        accept: BodyImages.accept(),
        max_entries: 20,
        max_file_size: BodyImages.max_upload_bytes(),
        auto_upload: true,
        progress: &handle_body_image_progress/3
      )
      # Read by the media picker as `@…`; core's admin hook may not set it.
      |> assign_new(:phoenix_kit_current_user, fn -> nil end)
      |> assign(:autosave_blocked, nil)
      |> assign(:editor_mode, default_editor_mode())
      |> assign(:media_selector_target, "featured_image_uuid")
      |> assign(:media_selection_mode, :single)
      |> assign(:media_selected_uuids, [])
      |> assign(:is_autosaving, false)
      |> assign(:autosave_timer, nil)
      |> assign(:slug_manually_set, false)
      |> assign(:last_auto_slug, "")
      |> assign(:url_slug_manually_set, false)
      |> assign(:last_auto_url_slug, "")
      |> assign(:form_key, nil)
      |> assign(:awaiting_buffer_ref, nil)
      |> assign(:pending_after_flush, nil)
      |> assign(:pending_flush_generation, nil)
      |> assign(:handover_generation, 0)
      |> assign(:flush_slow?, false)
      |> assign(:leaf_dirty, false)
      |> assign(:handover_retried?, false)
      |> assign(:media_selector_scope, nil)
      # The PHK component form (`ComponentDialog`), nil while closed. A
      # reconnect mounts afresh while the browser's Leaf hook lives on, still
      # holding the ref of a double-click's form: in Leaf 0.14 that ref is
      # only a note of which block to replace (`_tagRefs`) and locks nothing,
      # so leaving it unanswered is harmless (pinned in
      # `leaf_internals_conformance_test.exs`).
      |> assign(:component_dialog, nil)
      # Read-only only for a version deleted under the editor (`Versions`).
      |> assign(:readonly?, false)
      # A refused body whose copy could not be kept (`Persistence`).
      |> assign(:body_unkept, false)
      |> assign(:restoring_body?, false)
      |> assign(:saving_for_switch?, false)
      # Tags this editor's kept copies of refused saves (`Persistence`).
      |> assign(:body_run, 6 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false))
      |> assign(:sent_body, nil)
      |> Collaborative.assign_defaults()
      |> Phoenix.LiveView.attach_hook(:render_assigns, :after_render, &remember_render_assigns/1)
      |> assign(:form, %{})
      |> assign(:post, nil)
      |> assign(:content, "")
      |> assign(:group_mode, nil)
      |> assign(:current_language, nil)
      |> assign(:current_language_enabled, true)
      |> assign(:current_language_known, true)
      |> assign(:is_primary_language, true)
      |> assign(:default_language, nil)
      |> assign(:default_language_name, nil)
      |> assign(:available_languages, [])
      |> assign(:all_enabled_languages, [])
      |> Helpers.mark_clean()
      |> assign(:is_new_post, false)
      |> assign(:is_new_translation, false)
      |> assign(:editor_loading, false)
      |> assign(:public_url, nil)
      |> assign(:current_version, nil)
      |> assign(:available_versions, [])
      |> assign(:version_statuses, %{})
      |> assign(:version_dates, %{})
      |> assign(:editing_published_version, false)
      |> assign(:viewing_older_version, false)
      |> assign(:show_new_version_modal, false)
      |> assign(:new_version_source, nil)
      |> assign(:show_slug_conflict_modal, false)
      |> assign(:slug_conflict_info, nil)
      |> assign(:show_ai_translation, false)
      |> assign(:ai_enabled, Code.ensure_loaded?(PhoenixKitAI) and AI.enabled?())
      |> assign(:og_module_active?, og_module_active?())
      |> assign(:ai_endpoints, ai_endpoints)
      |> assign(:ai_selected_endpoint_uuid, Translation.get_default_ai_endpoint_uuid())
      |> assign(:ai_prompts, Translation.list_ai_prompts())
      |> assign(:ai_selected_prompt_uuid, Translation.get_default_ai_prompt_uuid())
      |> assign(:ai_default_prompt_exists, Translation.default_translation_prompt_exists?())
      |> assign(:ai_default_prompt_stale, Translation.default_translation_prompt_stale?())
      |> assign(:ai_translation_status, nil)
      |> assign(:ai_translation_progress, nil)
      |> assign(:ai_translation_total, nil)
      |> assign(:ai_translation_languages, [])
      |> assign(:ai_translation_failures, 0)
      |> assign(:translation_locked?, false)
      |> assign(:translations_in_flight, MapSet.new())
      |> assign(:show_translation_confirm, false)
      |> assign(:pending_translation_languages, [])
      |> assign(:translation_warnings, [])
      |> assign(:show_cancel_confirm, false)
      # The status menu's open dialog (`Editor.Status`), nil while closed.
      |> assign(:status_dialog, nil)
      |> assign(:settings_goto, nil)
      # The settings drawer, open or closed as this person left it.
      |> assign(:settings_open?, settings_open_pref(socket))
      # A drawer remembered open applies to wide screens only: on a phone it
      # is a full-screen sheet, so it opens only when asked for here.
      |> assign(:settings_sheet?, false)
      |> assign(:current_path, Routes.path("/admin/publishing/#{group_slug}/edit"))

    {:ok, socket}
  end

  # The header trail: `Publishing / <group> / New post` for a draft that is
  # not saved yet; once it has a page of its own, `Publishing / <group> /
  # <post title>` — the header names the post (`page_heading`, linked to its
  # overview) and the browser tab reads "Edit <title>". The title is the
  # SAVED one — a new translation blanks the virtual post's title, so callers
  # pass the source post. Every load re-derives it: a save, a collaborator's
  # saved fields, a version or language switch, a group rename. The post it
  # was built from is kept (`:page_trail_post`) for a refresh with no post at
  # hand (`refresh_page_trail/1`).
  @doc false
  @spec assign_page_trail(Phoenix.LiveView.Socket.t(), map() | nil) :: Phoenix.LiveView.Socket.t()
  def assign_page_trail(socket, post) do
    group_slug = socket.assigns.group_slug

    group_crumb = %{
      label: socket.assigns[:group_name] || group_slug,
      path: Routes.path("/admin/publishing/#{group_slug}")
    }

    socket = assign(socket, :page_crumbs, [group_crumb])

    case post && post[:uuid] do
      nil ->
        socket
        |> assign(:page_title, gettext("New post"))
        |> assign(:page_heading, nil)
        |> assign(:page_heading_path, nil)
        |> assign(:page_trail_post, nil)

      post_uuid ->
        title = trail_title(get_in(post, [:metadata, :title]))

        socket
        |> assign(:page_title, gettext("Edit %{name}", name: title))
        |> assign(:page_heading, title)
        |> assign(:page_heading_path, Routes.path("/admin/publishing/#{group_slug}/#{post_uuid}"))
        |> assign(:page_trail_post, %{uuid: post_uuid, metadata: %{title: title}})
    end
  end

  @doc false
  # Rebuilds the trail from the post it was last built from: after a group
  # rename (new slug and name, same post), or a patch that reloads nothing.
  @spec refresh_page_trail(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_page_trail(socket), do: assign_page_trail(socket, socket.assigns[:page_trail_post])

  defp trail_title(title) when is_binary(title) do
    if String.trim(title) == "", do: gettext("Untitled"), else: title
  end

  defp trail_title(_title), do: gettext("Untitled")

  # ============================================================================
  # Handle Params
  # ============================================================================

  @impl true

  # Match both /admin/publishing/:group/new route AND legacy ?new=true
  def handle_params(_params, _uri, %{assigns: %{live_action: :new}} = socket) do
    handle_new_post(socket)
  end

  def handle_params(%{"new" => "true"}, _uri, socket) do
    handle_new_post(socket)
  end

  # UUID-based route: /admin/publishing/:group/:post_uuid/edit
  def handle_params(%{"post_uuid" => post_uuid} = params, uri, socket) do
    socket =
      socket
      |> assign(:endpoint_url, extract_endpoint_url(socket, uri))
      |> reset_translation_state(params)
      # A refusal's state belongs to the document it happened in.
      |> assign(:body_unkept, false)
      |> assign(:restoring_body?, false)

    handle_uuid_post_params(socket, post_uuid, params)
  end

  def handle_params(%{"path" => path} = params, uri, socket) do
    socket =
      socket
      |> assign(:endpoint_url, extract_endpoint_url(socket, uri))
      |> reset_translation_state(params)
      # A refusal's state belongs to the document it happened in.
      |> assign(:body_unkept, false)
      |> assign(:restoring_body?, false)

    handle_path_post_params(socket, path, params)
  end

  def handle_params(_params, _uri, socket) do
    # Nothing above matched AND no post is loaded (a bare /:group/edit URL,
    # or a stale preview-token link) — the render dereferences @post, so
    # falling through with nil crashed the LV. Bounce to the group listing.
    if socket.assigns[:post] || socket.assigns[:is_new_post] do
      # Core clears `page_heading` on a patch; nothing here reloads it.
      {:noreply, refresh_page_trail(socket)}
    else
      {:noreply,
       socket
       |> put_flash(:error, gettext("Post not found"))
       |> push_navigate(to: Routes.path("/admin/publishing/#{socket.assigns.group_slug}"))}
    end
  end

  # Clear the in-flight translation spinner when (re)loading a post scope. A
  # version or language switch patches through handle_params, but completion
  # events for the PREVIOUS scope are deliberately ignored — so without this
  # the editor would stay locked behind a spinner until a full remount.
  #
  # The lock itself can't be cleared as freely. Switching away from a version
  # the AI is writing and back again used to unlock the editor while the write
  # was still in flight, and whichever save landed last won. So the versions
  # with a translation running are remembered, and returning to one puts its
  # lock back rather than starting fresh.
  defp reset_translation_state(socket, params) do
    running? = translation_running_for?(socket.assigns[:translations_in_flight], params)

    socket =
      socket
      |> assign(:translation_locked?, running?)
      |> assign(:ai_translation_progress, nil)

    # The panel's counters belong to the version they were started on. Left
    # in place, a switch showed a "0 / 2" bar for a version with no jobs, and
    # coming back counted a failure that never happened here.
    if running? do
      socket
    else
      socket
      |> assign(:ai_translation_status, nil)
      |> assign(:ai_translation_total, nil)
      |> assign(:ai_translation_languages, [])
      |> assign(:ai_translation_failures, 0)
    end
  end

  @doc false
  # Whether the version these params are switching TO has a translation
  # running. Public so the rule can be pinned without standing up the AI
  # pipeline.
  @spec translation_running_for?(MapSet.t() | nil, map()) :: boolean()
  def translation_running_for?(in_flight, params) do
    scope = params["v"] |> parse_version_param() |> version_scope()

    MapSet.member?(in_flight || MapSet.new(), scope)
  end

  defp version_scope(nil), do: nil
  defp version_scope(version), do: to_string(version)

  # The public origin (scheme://host[:port]) for the edit page's public-URL
  # copy: the same source the public pages use (`site_url`, else the
  # endpoint), and only then the LiveView's own URI — which says http behind
  # a TLS-terminating proxy.
  defp extract_endpoint_url(socket, uri) when is_binary(uri) do
    PublishingHTML.public_origin() || non_blank(origin_from_uri(uri)) || endpoint_origin(socket)
  end

  defp extract_endpoint_url(socket, _),
    do: PublishingHTML.public_origin() || endpoint_origin(socket)

  defp non_blank(""), do: nil
  defp non_blank(value), do: value

  # A secret link or a public link handed out must be absolute: the
  # endpoint's own URL when the request's could not be read.
  defp endpoint_origin(socket) do
    case socket.endpoint do
      nil -> ""
      endpoint -> endpoint.url()
    end
  rescue
    _ -> ""
  end

  defp origin_from_uri(uri) do
    case URI.parse(uri) do
      %URI{scheme: scheme, host: host, port: port}
      when not is_nil(scheme) and not is_nil(host) ->
        port_string = if port in [80, 443], do: "", else: ":#{port}"
        "#{scheme}://#{host}#{port_string}"

      _ ->
        ""
    end
  end

  # Which language and version the editor's buffer holds.
  defp editor_scope(socket),
    do: {socket.assigns[:current_language], socket.assigns[:current_version]}

  # Hand the buffer's new text to Leaf when a patch changed what it holds.
  #
  # `@content` only reaches the surface on its first render (it is
  # `phx-update="ignore"`); afterwards a document reaches it through
  # `Helpers.set_editor_content/2` alone. The deferred switch to a language
  # that already exists lands here with nothing pre-assigned, so this is
  # where it has to be said — without it the previous language's text stayed
  # on screen until a reload. The first mount (no form key yet) and a patch
  # that keeps the scope (a new post landing on its UUID URL, a save that
  # already assigned the version it moved to) leave the surface alone:
  # replacing the text under a writer would drop the keystrokes typed since
  # the last flush.
  defp refresh_editor_after_switch(socket, nil = _old_form_key, _old_scope), do: socket

  defp refresh_editor_after_switch(socket, _old_form_key, old_scope) do
    if editor_scope(socket) == old_scope do
      socket
    else
      Helpers.set_editor_content(socket, Collaborative.body(socket))
    end
  end

  # Resolve a post by UUID but require it to belong to the group in the URL.
  # read_post_by_uuid/3 resolves purely by UUID, so without this the editor would
  # load a post from another group and then validate slug uniqueness against the
  # wrong group — letting it mint duplicate slugs in the real group (M6).
  defp read_post_by_uuid_in_group(post_uuid, group_slug, language, version) do
    case Publishing.read_post_by_uuid(post_uuid, language, version) do
      {:ok, post} ->
        if post[:group] == group_slug, do: {:ok, post}, else: {:error, :wrong_group}

      other ->
        other
    end
  end

  # A version whose scheduled release time has come (`ScheduledRelease`) is
  # released on load when its job has not run yet, and the post read again.
  defp read_released(post_uuid, group_slug, language, version) do
    case read_post_by_uuid_in_group(post_uuid, group_slug, language, version) do
      {:ok, post} = read ->
        if ScheduledRelease.due?(post) and ScheduledRelease.release_due(post_uuid) != [],
          do: read_post_by_uuid_in_group(post_uuid, group_slug, language, version),
          else: read

      other ->
        other
    end
  end

  defp handle_uuid_post_params(socket, post_uuid, params) do
    group_slug = socket.assigns.group_slug
    {group_mode, socket} = load_group(socket, group_slug)

    version = parse_version_param(params["v"])
    language = params["lang"]

    case read_released(post_uuid, group_slug, language, version) do
      {:ok, post} ->
        all_enabled_languages = Publishing.enabled_language_codes()

        old_form_key = socket.assigns[:form_key]
        old_scope = editor_scope(socket)
        # What is on screen, before the load below replaces `@content`.
        screen = socket.assigns[:content]

        {socket, _form_key} =
          if language && new_translation_request?(language, post) do
            handle_new_translation_params(
              socket,
              post,
              group_slug,
              group_mode,
              language,
              all_enabled_languages
            )
          else
            handle_existing_post_params(
              socket,
              post,
              group_slug,
              group_mode,
              nil,
              all_enabled_languages
            )
          end

        socket =
          socket
          |> Collaborative.sync(
            first_load: is_nil(old_form_key),
            same_scope: editor_scope(socket) == old_scope,
            screen: screen
          )
          |> refresh_editor_after_switch(old_form_key, old_scope)
          |> Translation.maybe_restore_translation_status()
          |> assign(:editor_loading, false)
          |> track_current_edit_url(group_slug, post)

        {:noreply, socket}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:editor_loading, false)
         |> put_flash(:error, gettext("Post not found"))
         |> push_navigate(to: Routes.path("/admin/publishing/#{group_slug}"))}
    end
  end

  # The canonical edit URL of the currently loaded post scope. The post-save
  # path compares its patch target against this and SKIPS the push_patch when
  # nothing changed: a same-URL patch re-runs handle_params, whose DB reload
  # clobbers any keystrokes whose debounced event landed between the save and
  # the reload — form reset, mark_clean, pending autosave defused — leaving
  # the editor silently behind what the writer typed until a full refresh.
  defp track_current_edit_url(socket, group_slug, post) do
    socket
    |> assign(
      :current_edit_url,
      Helpers.build_edit_url(group_slug, post, lang: post.language, version: post[:version])
    )
    # The slug as PERSISTED, unlike @post.slug which update_post_from_form
    # rewrites from the form on every keystroke. The URL preview needs it to
    # tell a default-tracking url_slug (== this) from a customized one.
    |> assign(:db_post_slug, post[:slug])
    |> assign(:editor_mode, __effective_editor_mode__(default_editor_mode(), post[:content]))
  end

  @doc false
  # Honoring the site-wide Content Editor mode must not destroy content the
  # renderer deliberately allows: raw HTML that survives its allow-list
  # sanitiser (`<div class="grid">…</div>`) renders fine, but Leaf's hybrid/visual/html
  # surfaces round-trip the body through a serializer that keeps only the
  # INNER TEXT of tags it doesn't own — the wrapper and its attributes are
  # gone on the next autosave, silently. `preserve_tags` shields PHK
  # components only. So a body carrying raw HTML opens in :markdown — the
  # one surface that edits it losslessly — and everything else follows the
  # admin's chosen mode. Public only so the guard can be pinned by a test.
  @spec __effective_editor_mode__(atom(), term()) :: atom()
  def __effective_editor_mode__(mode, content) when mode in [:hybrid, :visual, :html] do
    if __raw_html_content__?(content), do: :markdown, else: mode
  end

  def __effective_editor_mode__(mode, _content), do: mode

  @doc false
  # Raw HTML outside code regions. Fences and inline code are stripped first
  # so documentation ABOUT HTML doesn't trip the guard; PHK component tags
  # are capitalized and miss the lowercase requirement; autolinks
  # (`<https://…>`) fail the `[\s/>]` terminator after the tag name. `\<` is
  # how Leaf writes a literal `<`: text, which every surface round-trips.
  @spec __raw_html_content__?(term()) :: boolean()
  def __raw_html_content__?(content) when is_binary(content) do
    content
    |> String.replace(~r/```.*?```/s, " ")
    |> String.replace(~r/`[^`\n]*`/, " ")
    |> String.match?(~r/(?<!\\)<[a-z][a-z0-9-]*[\s\/>]/)
  end

  def __raw_html_content__?(_), do: false

  defp handle_path_post_params(socket, path, params) do
    group_slug = socket.assigns.group_slug
    {group_mode, socket} = load_group(socket, group_slug)

    case Publishing.read_post(group_slug, path) do
      {:ok, post} ->
        all_enabled_languages = Publishing.enabled_language_codes()
        requested_lang = Map.get(params, "lang")

        old_form_key = socket.assigns[:form_key]
        old_scope = editor_scope(socket)
        # What is on screen, before the load below replaces `@content`.
        screen = socket.assigns[:content]

        {socket, _form_key} =
          if requested_lang && new_translation_request?(requested_lang, post) do
            handle_new_translation_params(
              socket,
              post,
              group_slug,
              group_mode,
              requested_lang,
              all_enabled_languages
            )
          else
            handle_existing_post_params(
              socket,
              post,
              group_slug,
              group_mode,
              path,
              all_enabled_languages
            )
          end

        socket =
          socket
          |> Collaborative.sync(
            first_load: is_nil(old_form_key),
            same_scope: editor_scope(socket) == old_scope,
            screen: screen
          )
          |> refresh_editor_after_switch(old_form_key, old_scope)
          |> Translation.maybe_restore_translation_status()
          |> assign(:editor_loading, false)
          |> track_current_edit_url(group_slug, post)

        {:noreply, socket}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:editor_loading, false)
         |> put_flash(:error, gettext("Post not found"))
         |> push_navigate(to: Routes.path("/admin/publishing/#{group_slug}"))}
    end
  end

  # The group's mode, with its display name assigned: one read for both.
  defp load_group(socket, group_slug) do
    {group_mode, group_name} = Publishing.group_mode_and_name(group_slug)
    {group_mode, assign(socket, :group_name, group_name || group_slug)}
  end

  defp handle_new_post(socket) do
    group_slug = socket.assigns.group_slug
    {group_mode, socket} = load_group(socket, group_slug)
    all_enabled_languages = Publishing.enabled_language_codes()
    primary_language = Publishing.get_primary_language()

    now = UtilsDate.utc_now() |> DateTime.truncate(:second) |> Forms.floor_datetime_to_minute()
    virtual_post = Helpers.build_virtual_post(group_slug, group_mode, primary_language, now)

    form = Forms.post_form(virtual_post)

    # Socket-scoped: two admins composing NEW posts are two unrelated
    # drafts. A new post has no shared identity until it's saved — nothing
    # to collaborate on.
    form_key =
      PublishingPubSub.generate_form_key(group_slug, virtual_post, :new) <> ":" <> socket.id

    socket =
      socket
      |> assign(:group_mode, group_mode)
      |> assign(:post, virtual_post)
      |> assign_page_trail(nil)
      |> Forms.assign_form_with_tracking(form,
        slug_manually_set: false,
        url_slug_manually_set: false,
        last_auto_url_slug: ""
      )
      |> assign(:content, "")
      |> assign(:available_languages, virtual_post.available_languages)
      |> assign(:all_enabled_languages, all_enabled_languages)
      |> Helpers.assign_current_language(primary_language)
      |> assign(:current_path, Helpers.build_new_post_url(group_slug))
      |> Helpers.mark_clean()
      |> assign(:is_new_post, true)
      |> assign(:public_url, nil)
      |> assign(:current_edit_url, nil)
      |> assign(:db_post_slug, nil)
      |> assign(:form_key, form_key)
      # A fresh identity for this unsaved draft: pictures added here belong
      # to THIS draft, never to another unsaved one or to any post of the
      # same version and language (`same_body_doc?/2`). The first save may
      # land while they are still on their way; `adopt_created_post` then
      # records the uuid this draft became.
      |> assign(:draft_nonce, "draft-#{System.unique_integer([:positive])}")
      |> assign(:draft_became_uuid, nil)
      |> assign(:current_version, 1)
      |> assign(:available_versions, [])
      |> assign(:version_statuses, %{})
      |> assign(:version_dates, %{})
      |> assign(:editing_published_version, false)
      |> assign(:saved_status, "draft")

    {:noreply, Collaborative.sync(socket)}
  end

  defp parse_version_param(nil), do: nil
  defp parse_version_param(v) when is_integer(v), do: v

  defp parse_version_param(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp parse_version_param(_), do: nil

  # Returns true when the requested ?lang= parameter does not resolve to any
  # existing content row on the post — i.e. the editor should open a blank
  # form for adding a new translation. A bare base code that matches one of
  # the post's enabled dialects (e.g. ?lang=en against ["en-GB", "ru"]) is
  # treated as editing the existing dialect, not as a new-translation request.
  defp new_translation_request?(language, %{available_languages: available}) do
    resolved = ControllerLanguage.resolve_language_for_post(language, available)
    down = String.downcase(language)

    cond do
      # Nothing resolvable — definitely new.
      resolved not in available ->
        true

      # Resolved to the exact row (case-insensitively) — existing.
      String.downcase(resolved) == down ->
        false

      # Resolved to the legacy BASE row ("en" for ?lang=en-US) — existing;
      # opening it drives the promote-in-place flow (AGENTS Issue #11).
      resolved == DialectMapper.extract_base(language) ->
        false

      # Resolved to a SIBLING dialect. If the requested code is itself an
      # ENABLED dialect, this is a new-translation request — the old silent
      # bounce made adding the second enabled dialect (en-GB on an
      # en-US-only post) impossible: the blank form self-destructed into
      # the sibling on the very next handle_params pass.
      Enum.any?(LanguageHelpers.enabled_language_codes(), &(String.downcase(&1) == down)) ->
        true

      true ->
        false
    end
  end

  defp handle_new_translation_params(
         socket,
         post,
         group_slug,
         group_mode,
         switch_to_lang,
         all_enabled_languages
       ) do
    current_version = Map.get(post, :version, 1)

    virtual_post =
      post
      |> Map.put(:original_language, post.language)
      |> Map.put(:language, switch_to_lang)
      |> Map.put(:group, group_slug)
      |> Map.put(:content, "")
      # The source language's url_slug is not this translation's: it gets one
      # from its own title (issue #54).
      |> Map.put(
        :metadata,
        Map.merge(post.metadata, Helpers.blank_translation_metadata(post.metadata))
      )
      |> Map.put(:url_slug, nil)
      |> Map.put(:mode, post.mode)
      |> Map.put(:slug, post.slug)

    form = Forms.post_form_with_primary_status(group_slug, virtual_post, current_version)
    fk = PublishingPubSub.generate_form_key(group_slug, virtual_post, :edit)

    available_versions = Map.get(post, :available_versions, [])

    sock =
      socket
      |> assign(:group_mode, group_mode)
      |> assign(:post, virtual_post)
      |> assign_page_trail(post)
      |> Forms.assign_form_with_tracking(form,
        slug_manually_set: false,
        url_slug_manually_set: false,
        last_auto_url_slug: ""
      )
      |> assign(:content, "")
      |> assign(:available_languages, post.available_languages)
      |> assign(:all_enabled_languages, all_enabled_languages)
      |> Helpers.assign_current_language(switch_to_lang)
      |> assign(
        :current_path,
        Helpers.build_edit_url(group_slug, post,
          lang: switch_to_lang,
          version: current_version
        )
      )
      |> assign(:current_version, current_version)
      |> assign(:available_versions, available_versions)
      |> assign(:version_statuses, Map.get(post, :version_statuses, %{}))
      |> assign(:version_dates, Map.get(post, :version_dates, %{}))
      |> assign(
        :viewing_older_version,
        Versions.viewing_older_version?(current_version, available_versions, switch_to_lang)
      )
      |> Helpers.mark_clean()
      |> assign(:is_new_translation, true)
      |> assign(:public_url, nil)
      |> assign(:form_key, fk)
      |> assign(:saved_status, form["status"])

    {sock, fk}
  end

  defp handle_existing_post_params(
         socket,
         post,
         group_slug,
         group_mode,
         _path,
         all_enabled_languages
       ) do
    version = Map.get(post, :version, 1)
    form = Forms.post_form_with_primary_status(group_slug, post, version)
    fk = PublishingPubSub.generate_form_key(group_slug, post, :edit)

    is_published = Constants.published?(form["status"])

    sock =
      socket
      |> assign(:group_mode, group_mode)
      |> assign(:post, %{post | group: group_slug})
      |> assign_page_trail(post)
      |> Forms.assign_loaded_form(form, post)
      |> assign(:content, post.content)
      |> assign(:available_languages, post.available_languages)
      |> assign(:all_enabled_languages, all_enabled_languages)
      |> Helpers.assign_current_language(post.language)
      |> assign(
        :current_path,
        Helpers.build_edit_url(group_slug, post, version: version, lang: post.language)
      )
      |> Helpers.mark_clean()
      |> assign(:public_url, Helpers.build_public_url(post, post.language))
      |> assign(:form_key, fk)
      |> assign(:current_version, Map.get(post, :version, 1))
      |> assign(:available_versions, Map.get(post, :available_versions, []))
      |> assign(:version_statuses, Map.get(post, :version_statuses, %{}))
      |> assign(:version_dates, Map.get(post, :version_dates, %{}))
      |> assign(:editing_published_version, is_published)
      |> assign(
        :viewing_older_version,
        Versions.viewing_older_version?(
          Map.get(post, :version, 1),
          Map.get(post, :available_versions, []),
          post.language
        )
      )
      |> assign(:is_new_translation, false)
      |> assign(:saved_status, Map.get(post.metadata, :status, "draft"))

    {sock, fk}
  end

  # ============================================================================
  # Handle Events - Status and settings drawer
  # ============================================================================

  @impl true
  # The status menu: opens the action's dialog. Saves nothing.
  def handle_event("status_action", %{"action" => action}, socket) do
    case Status.parse_action(action) do
      nil ->
        {:noreply, socket}

      _action when socket.assigns.readonly? or socket.assigns.translation_locked? ->
        {:noreply, socket}

      action ->
        {:noreply, Status.open(socket, action)}
    end
  end

  def handle_event("status_action", _params, socket), do: {:noreply, socket}

  def handle_event("status_dialog_change", params, socket),
    do: {:noreply, Status.change(socket, params)}

  # Cancel saves nothing.
  def handle_event("status_dialog_cancel", _params, socket),
    do: {:noreply, Status.close(socket)}

  # A check of the publish dialog leads to its place: the dialog closes
  # (saving nothing), the drawer opens there, or the language line flashes.
  def handle_event("status_dialog_goto", %{"to" => to}, socket) do
    if to in Status.goto_targets() do
      socket = Status.close(socket)
      socket = if to == "languages", do: socket, else: set_settings_open(socket, true)
      {:noreply, assign(socket, :settings_goto, {to, System.unique_integer([:positive])})}
    else
      {:noreply, socket}
    end
  end

  # Confirm saves at once: Leaf's last keystrokes are collected first (a live
  # document's room writes the body), then the action runs.
  def handle_event("status_dialog_confirm", params, socket) do
    socket = Status.change(socket, params)

    cond do
      is_nil(socket.assigns.status_dialog) ->
        {:noreply, socket}

      socket.assigns.readonly? or socket.assigns.translation_locked? ->
        {:noreply, Status.close(socket)}

      true ->
        case Status.precheck(socket) do
          {:ok, socket} ->
            ref = socket.assigns.status_dialog.confirmation_ref
            after_flush(socket, &status_after_flush(&1, ref))

          {:error, socket} ->
            {:noreply, socket}
        end
    end
  end

  def handle_event("toggle_settings", _params, socket),
    do: {:noreply, set_settings_open(socket, not socket.assigns.settings_open?)}

  def handle_event("toggle_settings_sheet", _params, socket),
    do: {:noreply, set_settings_open(socket, not socket.assigns.settings_sheet?)}

  def handle_event("open_settings", _params, socket),
    do: {:noreply, set_settings_open(socket, true)}

  # Escape closes the drawer, unless it was meant for a dialog on top.
  def handle_event("close_settings", %{"key" => "Escape"}, socket) do
    if dialog_open?(socket.assigns),
      do: {:noreply, socket},
      else: {:noreply, set_settings_open(socket, false)}
  end

  def handle_event("close_settings", _params, socket),
    do: {:noreply, set_settings_open(socket, false)}

  # ============================================================================
  # Handle Events - Form Updates
  # ============================================================================

  # Custom fields: a row is added or removed here; typing in one goes through
  # update_meta like every other field of the form.
  def handle_event("add_custom_field", _params, socket) do
    rows = Forms.custom_field_rows(socket.assigns.form["custom_fields"])

    {:noreply,
     change_form_field(socket, "custom_fields", rows ++ [%{"key" => "", "value" => ""}])}
  end

  def handle_event("remove_custom_field", %{"index" => index}, socket) do
    rows = Forms.custom_field_rows(socket.assigns.form["custom_fields"])

    case Integer.parse(to_string(index)) do
      {i, ""} when i >= 0 and i < length(rows) ->
        {:noreply, change_form_field(socket, "custom_fields", List.delete_at(rows, i))}

      _ ->
        {:noreply, socket}
    end
  end

  # The socket came back: the browser sends the whole form as it stands, with
  # its first input for a target. All of it is taken (`only_target/2` would
  # keep that one field): the rest is what the writer typed while offline.
  def handle_event("recover_meta", params, socket),
    do: handle_event("update_meta", Map.delete(params, "_target"), socket)

  def handle_event("update_meta", params, socket) do
    if socket.assigns.readonly? or socket.assigns.translation_locked? do
      {:noreply, socket}
    else
      # Clear stale flashes up front so a fresh slug-truncation warning set by
      # the slug-update step below survives this render (it used to be wiped by
      # a clear_flash at the END of the handler).
      # Keep :error — an autosave/save failure is the one message the writer
      # must not lose, and this runs on every keystroke.
      socket = clear_flash(socket, :info)
      socket = clear_flash(socket, :warning)
      target = Map.get(params, "_target", [])
      params = params |> only_target(target) |> prepare_meta_params(target, socket)

      new_form =
        socket.assigns.form
        |> Map.merge(params)
        |> Forms.normalize_form()

      {socket_with_slug, new_form, _slug_events} =
        process_slug_updates(socket, params, target, new_form)

      has_changes = Collaborative.pending?(socket_with_slug, new_form)

      # Recompute the blocked reason on every edit, not just when a save runs.
      # Otherwise fixing the cause leaves the warning up forever whenever the
      # fix also makes the form clean (retyping the original title): nothing is
      # pending, so no autosave fires, so nothing clears it.
      socket_with_slug =
        assign(socket_with_slug, :autosave_blocked, blocked_reason(socket_with_slug, new_form))

      language = Helpers.editor_language(socket.assigns)

      {updated_post, public_url} =
        update_post_from_form(
          socket.assigns.post,
          new_form,
          language,
          socket.assigns[:db_post_slug]
        )

      socket =
        assign_meta_updates(
          socket_with_slug,
          new_form,
          updated_post,
          public_url,
          has_changes
        )

      socket = if has_changes, do: schedule_autosave(socket), else: socket

      {:noreply, socket}
    end
  end

  # Which field has focus, so a colleague's save of that field does not
  # rewrite it under the writer (LiveView keeps the focused input as typed,
  # and the value it would show on blur is drawn then — `Collaborative.blur/2`).
  def handle_event("field_focus", %{"field" => field}, socket) when is_binary(field),
    do: {:noreply, Collaborative.focus(socket, field)}

  def handle_event("field_blur", %{"field" => field}, socket) when is_binary(field),
    do: {:noreply, Collaborative.blur(socket, field)}

  def handle_event(event, _params, socket) when event in ["field_focus", "field_blur"],
    do: {:noreply, socket}

  # A live document's body was changed outside the room and the room's
  # write was refused (`@leaf_collab.conflict`): take the stored text…
  def handle_event(event, _params, socket)
      when event in ~w(collab_load_saved collab_keep_mine collab_restore_stash collab_discard_stash
                       body_retry_keep) and
             (socket.assigns.readonly? or socket.assigns.translation_locked?) do
    {:noreply,
     put_flash(socket, :error, gettext("The text can't be changed while the editor is locked."))}
  end

  def handle_event("collab_load_saved", _params, socket) do
    case socket.assigns[:collab_doc] && Collab.reload_body(socket.assigns.collab_doc) do
      :ok -> {:noreply, put_flash(socket, :info, gettext("Loaded the saved text."))}
      _ -> {:noreply, put_flash(socket, :error, gettext("Couldn't load the saved text."))}
    end
  end

  # …or write the room's text over it.
  def handle_event("collab_keep_mine", _params, socket) do
    case socket.assigns[:collab_doc] && Collab.overwrite_body(socket.assigns.collab_doc) do
      :ok -> {:noreply, put_flash(socket, :info, gettext("Saved this text over the other copy."))}
      _ -> {:noreply, put_flash(socket, :error, gettext("Couldn't save this text."))}
    end
  end

  # A kept copy of text the row refused (`Posts.live_stash/3`): put it back
  # in the document, for everyone…
  def handle_event("collab_restore_stash", %{"index" => index, "digest" => digest}, socket) do
    case Collaborative.stash_entry(socket, index, digest) do
      %{content: content} ->
        if socket.assigns[:collab_doc],
          do: {:noreply, restore_kept_text(socket, content)},
          # Not live: Leaf hands over its last keystrokes first, so they are
          # kept with the text this replaces.
          else: after_flush(socket, &{:noreply, restore_kept_text(&1, content)})

      nil ->
        {:noreply, put_flash(socket, :error, gettext("Couldn't put the kept text back."))}
    end
  end

  # …or let it go.
  def handle_event("collab_discard_stash", %{"index" => index, "digest" => digest}, socket) do
    with %{content: content, index: index} <- Collaborative.stash_entry(socket, index, digest),
         {:ok, {post_uuid, version, language}} <-
           Collab.parse_document_id(Collaborative.document(socket)),
         :ok <- Posts.discard_live_stash(post_uuid, version, language, index, content) do
      {:noreply, Collaborative.load_stash(socket)}
    else
      _ -> {:noreply, Collaborative.load_stash(socket)}
    end
  end

  # A refused body whose copy could not be kept: try keeping it again, then
  # load the stored body as the refusal would have.
  def handle_event("body_retry_keep", _params, socket) do
    # Through Leaf's flush, like the refusal: the click's blur may still
    # carry keystrokes.
    after_flush(socket, fn socket ->
      case Persistence.keep_screen_body(socket) do
        :ok ->
          {:noreply, Persistence.take_stored_body(socket)}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Still couldn't keep your text."))}
      end
    end)
  end

  def handle_event("regenerate_slug", _params, socket) do
    if socket.assigns.group_mode == "slug" and not socket.assigns.readonly? and
         not socket.assigns.translation_locked? do
      title = socket.assigns.form["title"] || ""

      {socket, new_form, _slug_events} =
        Forms.maybe_update_slug_from_title(socket, title, force: true)

      has_changes = Collaborative.pending?(socket, new_form)

      # The public link follows the new slug as it does a typed one
      # (`update_meta`).
      {updated_post, public_url} =
        update_post_from_form(
          socket.assigns.post,
          new_form,
          Helpers.editor_language(socket.assigns),
          socket.assigns[:db_post_slug]
        )

      # Marking dirty without arming autosave meant the regenerated slug sat
      # unsaved until the writer happened to type elsewhere — the same hole
      # clear_audio had.
      socket =
        socket
        |> assign(:form, new_form)
        |> assign(:post, updated_post)
        |> assign(:public_url, public_url)
        |> assign(:has_pending_changes, has_changes)

      socket = if has_changes, do: schedule_autosave(socket), else: socket

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  # ============================================================================
  # Handle Events - Save
  # ============================================================================

  # A version deleted under the editor is read-only.
  def handle_event("save", _params, socket) when socket.assigns.readonly? == true,
    do: {:noreply, socket}

  def handle_event("save", _params, socket)
      when socket.assigns.translation_locked? == true do
    {:noreply, put_flash(socket, :error, gettext("Cannot save while translation is in progress"))}
  end

  # A check of the page's Leaf script is under way: the Save runs once it
  # has decided (`Collaborative.defer_save_until_probe/1`).
  def handle_event("save", _params, socket)
      when is_map(socket.assigns.collab_probe) do
    {:noreply, Collaborative.defer_save_until_probe(socket)}
  end

  def handle_event("save", _params, socket) do
    # Save now: a live document's room writes the body at once too. The
    # fields are saved either way; a body the room could not write is said
    # so instead of "Post saved".
    # A pending check of the page's Leaf script is left to run its course
    # (`Collaborative`): a Save just after a blur may come before the
    # script's operation, and deciding now would drop a live script.
    body = Collaborative.flush_body(socket)
    {:noreply, socket} = Persistence.perform_save(socket)

    case body do
      :ok ->
        {:noreply, socket}

      {:error, :copy_pending} ->
        {:noreply, put_flash(socket, :warning, copy_pending_message())}

      {:error, reason} ->
        {:noreply,
         socket
         |> clear_flash(:info)
         |> put_flash(:error, body_not_saved_message(reason))}
    end
  rescue
    e ->
      Logger.error("Editor save failed: #{Exception.message(e)}")

      # The message stays in the log: an Ecto or Postgrex raise names tables
      # and constraints, which is not for the flash.
      {:noreply,
       put_flash(socket, :error, gettext("Something went wrong while saving this post."))}
  end

  def handle_event("noop", _params, socket), do: {:noreply, socket}

  def handle_event("clear_translation", _params, socket) do
    cond do
      # A deleted version is read-only (`Versions`): nothing to clear.
      socket.assigns[:readonly?] ->
        {:noreply,
         put_flash(socket, :error, gettext("You don't have permission to clear translations"))}

      socket.assigns[:translation_locked?] ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("This translation is currently locked by another editor")
         )}

      true ->
        clear_translation_unguarded(socket)
    end
  end

  # ============================================================================
  # Handle Events - Media
  # ============================================================================

  # -- the PHK component form (`ComponentDialog`) ------------------------------

  def handle_event("component_dialog_change", params, socket) do
    case socket.assigns.component_dialog do
      nil ->
        {:noreply, socket}

      dialog ->
        changed = ComponentDialog.change(dialog, Map.get(params, "component", %{}))
        {:noreply, assign(socket, :component_dialog, changed)}
    end
  end

  def handle_event("component_dialog_submit", params, socket) do
    case socket.assigns.component_dialog do
      nil ->
        {:noreply, socket}

      dialog ->
        dialog = ComponentDialog.change(dialog, Map.get(params, "component", %{}))
        {:noreply, submit_component_dialog(assign(socket, :component_dialog, dialog))}
    end
  end

  def handle_event("component_dialog_picture", %{"action" => action, "index" => i}, socket) do
    case socket.assigns.component_dialog do
      nil ->
        {:noreply, socket}

      dialog ->
        {:noreply,
         assign(socket, :component_dialog, ComponentDialog.picture_action(dialog, action, i))}
    end
  end

  # More pictures for a Grid's or a Gallery's form: the picker over the form,
  # several at once, appended in the order picked.
  def handle_event("component_dialog_add_pictures", _params, socket) do
    dialog = socket.assigns.component_dialog

    # Only a form that shows the list: any other body is kept as it is.
    case dialog && ComponentDialog.pictures(dialog) do
      pictures when is_list(pictures) ->
        {:noreply,
         socket
         |> assign(:component_dialog, %{dialog | picking: "pictures"})
         |> assign(:media_selection_mode, :multiple)
         |> assign(:media_selected_uuids, [])
         |> assign(:media_selector_target, "component_dialog_pictures")
         |> assign(:media_selector_scope, editor_scope(socket))
         |> assign(:show_media_selector, true)}

      nil ->
        {:noreply, socket}
    end
  end

  # The drop area's form: an entry the upload refuses (too large, not a
  # picture) is dropped with a message; the others upload on their own
  # (`auto_upload`) and are taken in `handle_body_image_progress/3`.
  def handle_event("body_images_validate", _params, socket) do
    {taken, refused} = Enum.split_with(socket.assigns.uploads.body_images.entries, & &1.valid?)

    # With `auto_upload` LiveView only reports too many files, it uploads them
    # all the same: the ones past the limit are dropped here.
    over = Enum.drop(taken, socket.assigns.uploads.body_images.max_entries)

    socket =
      Enum.reduce(refused ++ over, socket, &cancel_upload(&2, :body_images, &1.ref))

    socket =
      cond do
        refused != [] ->
          put_flash(
            socket,
            :error,
            gettext("Not taken: %{names}. Pictures (PNG, JPEG, GIF, WebP, AVIF) up to 20 MB.",
              names: Enum.map_join(refused, ", ", & &1.client_name)
            )
          )

        over != [] ->
          put_flash(socket, :error, gettext("At most 20 pictures at a time."))

        true ->
          socket
      end

    # The document the pictures are for: they are not put into another one
    # if the writer switches language or version before they arrive.
    socket =
      if socket.assigns.body_upload_doc == nil and
           socket.assigns.uploads.body_images.entries != [],
         do: assign(socket, :body_upload_doc, body_doc(socket)),
         else: socket

    {:noreply, socket}
  end

  # An upload that broke off stays in the list until it is cancelled, and the
  # others wait for it: dropping it lets them be inserted.
  def handle_event("body_images_cancel", %{"ref" => ref}, socket) do
    if Enum.any?(socket.assigns.uploads.body_images.entries, &(&1.ref == ref)),
      do: {:noreply, socket |> cancel_upload(:body_images, ref) |> take_body_images()},
      else: {:noreply, socket}
  end

  def handle_event("component_dialog_cancel", _params, socket) do
    {:noreply, close_component_dialog(socket)}
  end

  def handle_event("component_dialog_pick_media", %{"field" => field}, socket) do
    with %{} = dialog <- socket.assigns.component_dialog,
         kind when not is_nil(kind) <- ComponentDialog.media_kind(dialog, field) do
      {:noreply,
       socket
       |> assign(:component_dialog, %{dialog | picking: field})
       |> assign(:media_selection_mode, :single)
       |> assign(:media_selected_uuids, [])
       |> assign(:media_selector_target, "component_dialog_#{kind}")
       |> assign(:media_selector_scope, editor_scope(socket))
       |> assign(:show_media_selector, true)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("component_dialog_clear_media", %{"field" => field}, socket) do
    case socket.assigns.component_dialog do
      nil ->
        {:noreply, socket}

      dialog ->
        {:noreply, assign(socket, :component_dialog, ComponentDialog.clear_media(dialog, field))}
    end
  end

  def handle_event("open_media_selector", params, socket) do
    target = Map.get(params, "field", "featured_image_uuid")

    {:noreply,
     socket
     |> assign(:media_selector_target, target)
     |> assign(:media_selector_scope, editor_scope(socket))
     |> assign(:show_media_selector, true)}
  end

  # Clearing writes "" — the same signal the text input sends when emptied by
  # hand — which the save path turns into a real removal (Posts.put_audio_uuid).
  # Delegates to the shared clear pipeline so the clear actually PERSISTS: the
  # first cut only marked the form dirty, so clicking X and then waiting left
  # the field looking empty while the audio was still attached (autosave only
  # ever fires from schedule_autosave/1). It also inherits the lock reclaim,
  # the translation-lock guard, and the live broadcast to other editors.
  def handle_event("clear_audio", _params, socket) do
    clear_image_field(socket, "audio_uuid", gettext("Audio version removed"))
  end

  def handle_event("clear_featured_image", _params, socket),
    do: clear_image_field(socket, "featured_image_uuid", gettext("Featured image cleared"))

  # Issue #74: this language goes back to the version's shared image.
  def handle_event("clear_featured_image_override", _params, socket),
    do:
      clear_image_field(
        socket,
        "featured_image_override_uuid",
        gettext("This language now shows the shared image")
      )

  def handle_event("clear_og_image", _params, socket),
    do: clear_image_field(socket, "og_image_uuid", gettext("OG image cleared"))

  # ============================================================================
  # Handle Events - AI Translation
  # ============================================================================

  def handle_event("toggle_ai_translation", _params, socket) do
    {:noreply, assign(socket, :show_ai_translation, !socket.assigns.show_ai_translation)}
  end

  def handle_event("select_ai_endpoint", %{"endpoint_uuid" => endpoint_uuid}, socket) do
    endpoint_uuid = if endpoint_uuid == "", do: nil, else: endpoint_uuid

    {:noreply, assign(socket, :ai_selected_endpoint_uuid, endpoint_uuid)}
  end

  def handle_event("select_ai_prompt", %{"prompt_uuid" => prompt_uuid}, socket) do
    prompt_uuid = if prompt_uuid == "", do: nil, else: prompt_uuid

    {:noreply, assign(socket, :ai_selected_prompt_uuid, prompt_uuid)}
  end

  # These write the shared default prompt, not this post — but they're edit
  # actions offered inside an editor that is telling the user it's read-only,
  # and the buttons are disabled to match.
  def handle_event("generate_default_translation_prompt", _params, socket)
      when socket.assigns.readonly? == true,
      do: {:noreply, socket}

  def handle_event("regenerate_default_translation_prompt", _params, socket)
      when socket.assigns.readonly? == true,
      do: {:noreply, socket}

  def handle_event("generate_default_translation_prompt", _params, socket) do
    case Translation.generate_default_translation_prompt() do
      {:ok, prompt} ->
        {:noreply,
         socket
         |> assign(:ai_prompts, Translation.list_ai_prompts())
         |> assign(:ai_selected_prompt_uuid, prompt.uuid)
         |> assign(:ai_default_prompt_exists, true)
         |> Phoenix.LiveView.put_flash(:info, gettext("Default translation prompt created"))}

      {:error, changeset} ->
        {:noreply,
         Phoenix.LiveView.put_flash(
           socket,
           :error,
           gettext("Couldn't create the default translation prompt.") <>
             " " <> Errors.message(changeset)
         )}
    end
  end

  def handle_event("regenerate_default_translation_prompt", _params, socket) do
    case Translation.regenerate_default_translation_prompt() do
      {:ok, prompt} ->
        {:noreply,
         socket
         |> assign(:ai_prompts, Translation.list_ai_prompts())
         |> assign(:ai_selected_prompt_uuid, prompt.uuid)
         |> assign(:ai_default_prompt_exists, true)
         |> assign(:ai_default_prompt_stale, false)
         |> Phoenix.LiveView.put_flash(:info, gettext("Default translation prompt updated"))}

      {:error, changeset} ->
        {:noreply,
         Phoenix.LiveView.put_flash(
           socket,
           :error,
           gettext("Couldn't update the default translation prompt.") <>
             " " <> Errors.message(changeset)
         )}
    end
  end

  def handle_event("translate_to_all_languages", _params, socket)
      when socket.assigns.readonly? == true,
      do: {:noreply, socket}

  def handle_event("translate_to_all_languages", _params, socket) do
    # The worker reads the source text from the row, so Leaf's last
    # keystrokes have to be in before the save that precedes the enqueue.
    after_flush(socket, fn socket ->
      target_languages = Translation.get_all_target_languages(socket)
      empty_opts = {:warning, gettext("No other languages enabled to translate to")}
      Translation.enqueue_translation(socket, target_languages, empty_opts)
    end)
  end

  def handle_event("translate_missing_languages", _params, socket)
      when socket.assigns.readonly? == true,
      do: {:noreply, socket}

  def handle_event("translate_missing_languages", _params, socket) do
    after_flush(socket, fn socket ->
      target_languages = Translation.get_target_languages_for_translation(socket)
      empty_opts = {:info, gettext("All languages already have translations")}
      Translation.enqueue_translation(socket, target_languages, empty_opts)
    end)
  end

  def handle_event("translate_to_this_language", _params, socket)
      when socket.assigns.readonly? == true,
      do: {:noreply, socket}

  def handle_event("translate_to_this_language", _params, socket) do
    after_flush(socket, &Translation.start_translation_to_current/1)
  end

  def handle_event("confirm_translation", _params, socket)
      when socket.assigns.readonly? == true do
    {:noreply, socket}
  end

  def handle_event("confirm_translation", _params, socket) do
    target_languages = socket.assigns.pending_translation_languages

    current_warnings = Translation.build_translation_warnings(socket, target_languages)

    if current_warnings != socket.assigns.translation_warnings do
      {:noreply, assign(socket, :translation_warnings, current_warnings)}
    else
      socket =
        socket
        |> assign(:show_translation_confirm, false)
        |> assign(:pending_translation_languages, [])
        |> assign(:translation_warnings, [])

      Translation.do_enqueue_translation(socket, target_languages)
    end
  end

  def handle_event("cancel_translation", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_translation_confirm, false)
     |> assign(:pending_translation_languages, [])
     |> assign(:translation_warnings, [])}
  end

  # ============================================================================
  # Handle Events - Version Management
  # ============================================================================

  def handle_event("switch_version", %{"version" => version_str}, socket) do
    # Parse defensively — a hand-crafted `?v=abc` would otherwise crash the LV on
    # String.to_integer/1 (L1). parse_version_param/1 returns nil on junk.
    version = parse_version_param(version_str)

    cond do
      is_nil(version) ->
        {:noreply, put_flash(socket, :error, gettext("Version not found"))}

      version == socket.assigns.current_version ->
        {:noreply, socket}

      version not in (socket.assigns[:available_versions] || []) ->
        {:noreply, put_flash(socket, :error, gettext("Version not found"))}

      true ->
        # Collect Leaf's last keystrokes first (`after_flush/2`), then flush
        # pending edits BEFORE the switch replaces the buffer, the same way
        # "preview" does. Cancelling the timer alone stopped a wrong-context
        # save but still discarded the work; if the flush can't complete
        # (blank title, slug conflict) we stay put and let the writer see why.
        after_flush(socket, &switch_version_after_flush(&1, version))
    end
  end

  def handle_event("open_new_version_modal", _params, socket) do
    if socket.assigns[:readonly?] or socket.assigns[:is_new_post] do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> assign(:show_new_version_modal, true)
       |> assign(:new_version_source, nil)}
    end
  end

  def handle_event("close_new_version_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_new_version_modal, false)
     |> assign(:new_version_source, nil)}
  end

  def handle_event("close_slug_conflict_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_slug_conflict_modal, false)
     |> assign(:slug_conflict_info, nil)}
  end

  def handle_event("set_new_version_source", %{"source" => "blank"}, socket) do
    {:noreply, assign(socket, :new_version_source, nil)}
  end

  def handle_event("set_new_version_source", %{"source" => version_str}, socket)
      when is_binary(version_str) do
    case Integer.parse(version_str) do
      {version, _} -> {:noreply, assign(socket, :new_version_source, version)}
      :error -> {:noreply, socket}
    end
  end

  # Crafted payloads (non-binary source) must not crash the LV.
  def handle_event("set_new_version_source", _params, socket), do: {:noreply, socket}

  def handle_event("create_version_from_source", _params, socket)
      when socket.assigns.readonly? == true do
    {:noreply, socket}
  end

  def handle_event("create_version_from_source", _params, socket) do
    after_flush(socket, &create_version_after_flush/1)
  end

  # ============================================================================
  # Handle Events - Language Switching
  # ============================================================================

  def handle_event("switch_language", %{"language" => new_language}, socket)
      when is_binary(new_language) do
    if socket.assigns[:is_new_post] do
      {:noreply,
       put_flash(socket, :warning, gettext("Save the post to enable language switching"))}
    else
      # Leaf holds up to a debounce of keystrokes, and its blur flush lands
      # AFTER this click, so ask for the buffer first (`after_flush/2`). Then
      # the same policy as the version switch: the language buffer is about
      # to be replaced, so outstanding edits get written first, and a flush
      # that can't complete keeps us here with the reason visible.
      after_flush(socket, &switch_language_after_flush(&1, new_language))
    end
  end

  # ============================================================================
  # Handle Events - Navigation
  # ============================================================================

  # Crafted payloads (non-binary language) must not crash the LV.
  def handle_event("switch_language", _params, socket), do: {:noreply, socket}

  def handle_event("preview", _params, socket) do
    # Collect Leaf's last keystrokes (`after_flush/2`), then save first if
    # there are pending changes (autosave is 500ms but user might click fast).
    after_flush(socket, &preview_after_flush/1)
  end

  # Decided once Leaf's buffer is in (`after_flush/2`): its blur flush, which
  # the very click that got us here triggers, arrives AFTER the click, so a
  # decision on `has_pending_changes` alone left without a prompt while the
  # last keystrokes were still on the client.
  def handle_event("attempt_cancel", _params, socket) do
    after_flush(socket, &leave_after_flush/1)
  end

  def handle_event("dismiss_cancel_confirm", _params, socket) do
    {:noreply, assign(socket, :show_cancel_confirm, false)}
  end

  def handle_event("cancel", _params, socket) do
    {:noreply,
     socket
     |> push_navigate(to: Routes.path("/admin/publishing/#{socket.assigns.group_slug}"))}
  end

  def handle_event("back_to_list", _params, socket) do
    handle_event("attempt_cancel", %{}, socket)
  end

  # Server-rendered confirm (was a JS confirm() via push_event, which broke
  # under CSP / on navigation along with the rest of the inline script).
  defp leave_after_flush(%{assigns: %{has_pending_changes: true}} = socket),
    do: {:noreply, assign(socket, :show_cancel_confirm, true)}

  defp leave_after_flush(socket), do: handle_event("cancel", %{}, socket)

  defp clear_translation_unguarded(socket) do
    group_slug = socket.assigns.group_slug
    post = socket.assigns.post
    language = socket.assigns.current_language
    post_uuid = post[:uuid]
    # Target the version the editor is actually on, not whatever is newest —
    # otherwise clearing a translation while viewing/editing an older version
    # hard-deletes the language row from the wrong (e.g. live) version.
    version = socket.assigns[:current_version]

    result =
      Publishing.clear_translation(group_slug, post_uuid, language, version,
        actor_uuid: Shared.actor_uuid_from_socket(socket)
      )

    case result do
      :ok ->
        primary_lang = LanguageHelpers.get_primary_language()
        # Keep the VERSION pin — clearing a translation while on draft v2
        # used to navigate without ?v= and silently land back on the live
        # version, abandoning the draft context.
        url = Helpers.build_edit_url(group_slug, post, lang: primary_lang, version: version)

        {:noreply,
         socket
         |> put_flash(:info, gettext("Translation cleared"))
         |> push_navigate(to: url)}

      {:error, :last_language} ->
        {:noreply,
         put_flash(socket, :error, gettext("Cannot remove the last language from a post"))}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Couldn't clear this translation.") <> " " <> Errors.message(reason)
         )}
    end
  end

  # Update post struct with current form values for accurate public URL and status display
  defp update_post_from_form(post, form, language, db_post_slug) do
    # The post map follows the form from here on (status, slugs: the public
    # URL preview reads them), so the form it was loaded with is kept beside
    # it first: what a save writes is measured against that
    # (`Forms.stored_form/1`), or a changed status or slug would never read
    # as changed. A post read from the database again carries no copy.
    post = Map.put_new(post, :stored_form, Forms.post_form(post))

    # Status is version-level — all languages share the same status
    new_status = form["status"]
    available_langs = Map.get(post, :available_languages, [language])
    updated_language_statuses = Map.new(available_langs, fn lang -> {lang, new_status} end)

    form_slug = form["slug"]
    form_url_slug = form["url_slug"]

    updated_post =
      post
      |> Map.put(:metadata, Map.merge(post.metadata, %{status: new_status}))
      |> Map.put(:language_statuses, updated_language_statuses)
      |> then(fn p ->
        if form_slug && form_slug != "", do: Map.put(p, :slug, form_slug), else: p
      end)
      |> Map.put(:url_slug, if(form_url_slug in [nil, ""], do: nil, else: form_url_slug))
      |> refresh_language_slug(language, form_slug, form_url_slug, db_post_slug)

    {updated_post, Helpers.build_public_url(updated_post, language)}
  end

  # `build_post_url` resolves the rendered slug through `language_slugs`
  # FIRST, before `url_slug` — so the in-memory post must carry the form's
  # current value there too, or the displayed public URL keeps rendering the
  # slug from the last DB read while the writer edits the title/slug/URL.
  # The effective per-language slug mirrors what the save will persist: a
  # url_slug that is empty OR still equals the PERSISTED post slug is only
  # tracking the default — the save's rename-sync will carry it along — so
  # the slug being typed drives the preview; only a url_slug the writer
  # actually customized (differs from the persisted slug) wins over it.
  # Comparing against @post.slug instead broke deletes: that copy mirrors
  # the form, so the form's stale url_slug looked "customized" the moment
  # the two fields diverged, and the preview froze until a save round-trip
  # refreshed the form — timing the writer read as "sometimes updates".
  defp refresh_language_slug(post, language, form_slug, form_url_slug, db_post_slug) do
    default_tracking? = form_url_slug in [nil, ""] or form_url_slug == db_post_slug
    effective = if default_tracking?, do: form_slug, else: form_url_slug

    if effective in [nil, ""] do
      post
    else
      slugs = Map.get(post, :language_slugs) || %{}

      key =
        Enum.find(Map.keys(slugs), &(String.downcase(&1) == String.downcase(language))) ||
          language

      Map.put(post, :language_slugs, Map.put(slugs, key, effective))
    end
  end

  # ============================================================================
  # Helper functions for update_meta to reduce complexity
  # ============================================================================

  # A change event carries the whole form, and a field a colleague saved a
  # moment ago can still be on screen with its old value (the input has not
  # re-rendered, or has focus). Merging every param put that stale copy back
  # and saved it over theirs, so only the field that changed (`_target`) is
  # taken. A param set without a target (a test's bare submit) is taken whole.
  defp only_target(params, [field | _]) when is_binary(field) do
    case Map.fetch(params, field) do
      {:ok, value} -> %{field => value}
      :error -> Map.drop(params, ["_target"])
    end
  end

  defp only_target(params, _target), do: params

  defp prepare_meta_params(params, target, socket) do
    params = Map.drop(params, ["_target"])
    params = Forms.preserve_auto_url_slug(params, socket)

    # When typing in the title field, the browser sends stale slug/url_slug values.
    # Preserve the server's current slug to avoid overwriting the auto-generated value.
    if target == ["title"] do
      params
      |> Map.put("slug", socket.assigns.form["slug"] || "")
      |> Map.put("url_slug", socket.assigns.form["url_slug"] || "")
    else
      params
    end
  end

  defp process_slug_updates(socket, params, target, new_form) do
    slug_manually_set =
      if target == ["slug"],
        do: detect_slug_manual_set(params, new_form, socket),
        else: socket.assigns.slug_manually_set

    url_slug_manually_set =
      if target == ["url_slug"],
        do: detect_url_slug_manual_set(params, new_form, socket),
        else: socket.assigns.url_slug_manually_set

    maybe_generate_slug_from_title(
      socket,
      params,
      new_form,
      slug_manually_set,
      url_slug_manually_set
    )
  end

  defp assign_meta_updates(socket, new_form, updated_post, public_url, has_changes) do
    # The regenerated slug rides in `new_form` and renders via the input's
    # `value={@form["slug"]}`, so no client-side slug push is needed.
    socket
    |> assign(:form, new_form)
    |> assign(:post, updated_post)
    |> assign(:slug_manually_set, socket.assigns.slug_manually_set)
    |> assign(:url_slug_manually_set, socket.assigns.url_slug_manually_set)
    |> assign(:has_pending_changes, has_changes)
    |> assign(:public_url, public_url)
  end

  # ============================================================================
  # Handle Info - Autosave
  # ============================================================================

  @impl true
  def handle_info({:deferred_language_switch, group_slug, target_language}, socket) do
    post = socket.assigns.post

    url =
      Helpers.build_edit_url(group_slug, post,
        lang: target_language,
        version: socket.assigns[:current_version]
      )

    {:noreply, push_patch(socket, to: url)}
  end

  @impl true
  def handle_info(:autosave, socket) do
    # Never on a deleted (read-only) version or under a running translation.
    #
    # Nor while the slug-conflict modal is open: the changes stay pending, so
    # each keystroke rescheduled autosave, which hit the same conflict and
    # re-opened the dialog the writer had just dismissed. They resolve it and
    # save by hand.
    if socket.assigns.has_pending_changes and not socket.assigns.translation_locked? and
         not socket.assigns[:readonly?] and
         not socket.assigns[:show_slug_conflict_modal] do
      socket =
        socket
        |> assign(:is_autosaving, true)
        |> assign(:autosave_timer, nil)

      {:noreply, updated_socket} = Persistence.perform_save(socket)

      {:noreply,
       updated_socket
       |> assign(:is_autosaving, false)}
    else
      {:noreply, assign(socket, :autosave_timer, nil)}
    end
  rescue
    e ->
      Logger.error("[Publishing.Editor] Autosave failed: #{Exception.message(e)}")

      {:noreply,
       socket
       |> assign(:is_autosaving, false)
       |> assign(:autosave_timer, nil)
       |> put_flash(:error, gettext("Autosave failed — click Save to retry"))}
  end

  # ============================================================================
  # Handle Info - Media
  # ============================================================================

  def handle_info({:media_selected, file_uuids}, socket) do
    cond do
      socket.assigns.readonly? or socket.assigns.translation_locked? ->
        {:noreply, close_media_selector(socket)}

      socket.assigns[:media_selector_scope] != editor_scope(socket) ->
        # The picker was opened for another version or language — a version
        # deleted under us moved the editor meanwhile — so its choice must
        # not land in this one.
        {:noreply, close_media_selector(socket)}

      true ->
        handle_media_selected(socket, file_uuids)
    end
  end

  def handle_info({:media_selector_closed}, socket) do
    {:noreply, close_media_selector(socket)}
  end

  # A change from the document that was just replaced — see
  # `Helpers.set_editor_content/2`. Leaf flushes on blur, and the click that
  # switches language or version blurs the editor first, so the old text
  # reached this mailbox AFTER handle_params had loaded the new one; applied,
  # it read as an edit of the new document, and autosave then wrote the
  # English body into the Russian row. Until the flush ref comes back,
  # nothing the surface says is about the document the editor now holds.
  #
  # Its `dirty` flag is kept either way (`leaf_dirty`): Leaf computes it
  # against the snapshot `mark_saved`/`set_content` baselined, and the
  # `flushed` reply that follows carries no flag of its own.
  def handle_info({:leaf_changed, payload}, %{assigns: %{awaiting_buffer_ref: ref}} = socket)
      when is_binary(ref),
      do: {:noreply, assign(socket, :leaf_dirty, leaf_dirty?(payload))}

  # A change the surface reports as NOT dirty is not an edit: the body
  # equals what Leaf baselined at the last save or hand-over. What arrives is
  # the surface re-serialised — in hybrid mode the normalised markdown
  # ("* item" → "- item", a trailing newline gone), which differs textually
  # from a row nobody has touched — so it is never taken as the body.
  # Instead the server copy settles on the SAVED body: a writer who typed
  # and then typed back to the saved text inside the autosave window is
  # back on the row, and a title-only edit followed by a blur saves the
  # title with the body untouched.
  def handle_info({:leaf_changed, %{markdown: content} = payload}, socket) do
    dirty? = leaf_dirty?(payload)
    socket = assign(socket, :leaf_dirty, dirty?)

    if dirty? do
      apply_leaf_change(socket, content)
    else
      settle_on_saved_body(socket)
    end
  end

  # The flush that `set_editor_content/2` asked for: the surface now holds the
  # new document, and this carries it back, keystrokes typed in the window
  # included. From here on `leaf_changed` speaks for the current document.
  # Not dirty means the surface holds exactly the document it was given, in
  # its own serialisation — nothing to apply.
  def handle_info(
        {:leaf_flushed, %{ref: ref, markdown: content}},
        %{assigns: %{awaiting_buffer_ref: ref}} = socket
      ) do
    socket
    |> assign(:awaiting_buffer_ref, nil)
    |> apply_flushed(content)
  end

  # The flush `after_flush/2` asked for before a switch, a preview or a
  # translation: the surface's last keystrokes, applied first, then the
  # action the click asked for. The reply is only honored while no hand-over
  # has happened SINCE the click armed it (`pending_flush_generation` vs
  # `handover_generation`): a reply that arrives after `set_editor_content/2`
  # replaced the document underneath the click carries the OLD document's
  # text, and applying it — or running the click against the new document —
  # is exactly the cross-document corruption the hand-over protocol exists to
  # prevent. A click made while an earlier hand-over is still unanswered is
  # fine: its generation is the current one, so it runs as before.
  def handle_info(
        {:leaf_flushed, %{ref: ref}},
        %{assigns: %{pending_after_flush: {ref, _action}, collab_doc: doc}} = socket
      )
      when is_binary(doc) do
    if stale_pending_flush?(socket) do
      {:noreply, drop_stale_pending_flush(socket)}
    else
      # A live document: the editor sends its last keystrokes to the room as
      # operations on a short timer of its own, which can land just after this
      # reply. Give them a moment, then have the room write the body, then act.
      Process.send_after(self(), {:collab_settled, ref}, @collab_settle_ms)
      {:noreply, socket}
    end
  end

  def handle_info(
        {:leaf_flushed, %{ref: ref, markdown: content}},
        %{assigns: %{pending_after_flush: {ref, action}}} = socket
      ) do
    if stale_pending_flush?(socket) do
      {:noreply, drop_stale_pending_flush(socket)}
    else
      {:noreply, socket} =
        socket
        |> assign(:pending_after_flush, nil)
        |> assign(:pending_flush_generation, nil)
        |> assign(:flush_slow?, false)
        |> apply_flushed(content)

      action.(socket)
    end
  end

  # A flush answered for a document that has since been replaced again.
  def handle_info({:leaf_flushed, _}, socket), do: {:noreply, socket}

  # Same generation guard as the flush replies above: a hand-over that started
  # during the settle window means the document changed underneath the click.
  def handle_info(
        {:collab_settled, ref},
        %{assigns: %{pending_after_flush: {ref, action}}} = socket
      ) do
    if stale_pending_flush?(socket) do
      {:noreply, drop_stale_pending_flush(socket)}
    else
      socket =
        socket
        |> assign(:pending_after_flush, nil)
        |> assign(:pending_flush_generation, nil)
        |> assign(:flush_slow?, false)
        |> take_unproven_change()

      # The body must be written before the editor moves on: a click that
      # left with the room's write refused would leave the text behind
      # unsaved (kept on the row, but out of sight).
      case Collaborative.flush_body(socket) do
        :ok ->
          action.(socket)

        # The body is written; only a kept copy waits in the room, which
        # keeps retrying it. Nothing to stay for.
        {:error, :copy_pending} ->
          {:noreply, socket} = action.(socket)
          {:noreply, put_flash(socket, :warning, copy_pending_message())}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, body_not_written_message(reason))}
      end
    end
  end

  def handle_info({:collab_settled, _}, socket), do: {:noreply, socket}

  # Leaf has not answered `after_flush/2` yet: say so, keep waiting. A
  # throttled background tab is the usual reason.
  def handle_info(
        {:flush_slow, ref},
        %{assigns: %{pending_after_flush: {ref, _action}}} = socket
      ) do
    Process.send_after(self(), {:flush_abandon, ref}, @flush_abandon_ms - @flush_slow_ms)
    {:noreply, assign(socket, :flush_slow?, true)}
  end

  def handle_info({:flush_slow, _}, socket), do: {:noreply, socket}

  # Still nothing: the click is given up, not acted on. Acting on what the
  # server holds would drop the keystrokes a late reply carries; the writer
  # is told and can click again once the page answers.
  def handle_info(
        {:flush_abandon, ref},
        %{assigns: %{pending_after_flush: {ref, _action}}} = socket
      ) do
    {:noreply,
     socket
     |> assign(:pending_after_flush, nil)
     |> assign(:pending_flush_generation, nil)
     |> assign(:flush_slow?, false)
     |> put_flash(
       :warning,
       gettext(
         "The editor did not answer, so nothing was switched. Your last edits may not be saved yet — please try again."
       )
     )}
  end

  def handle_info({:flush_abandon, _}, socket), do: {:noreply, socket}

  # A hand-over nobody answered in time. Either the commands were pushed
  # before Leaf's script mounted (a switch made while it was still loading:
  # the node still shows the PREVIOUS document, and merely clearing the wait
  # let the next blur save that old text into the new language), or the
  # reply is only late. Hand the document over once more — a mounted hook
  # answers the fresh ref, and a late first reply is dropped by its ref —
  # then give up on the wait, or a page with no script would be handed the
  # document forever. Not driven by `leaf_ready`: a `ready` that merely
  # arrives late, after the hook has already taken the hand-over, would make
  # a re-issue wipe whatever was typed meanwhile.
  def handle_info(
        {:handover_check, ref},
        %{assigns: %{awaiting_buffer_ref: ref}} = socket
      ) do
    if socket.assigns[:handover_retried?] do
      {:noreply, socket |> assign(:awaiting_buffer_ref, nil) |> assign(:handover_retried?, false)}
    else
      {:noreply,
       socket
       |> assign(:handover_retried?, true)
       |> Helpers.set_editor_content(Collaborative.body(socket), retry: true)}
    end
  end

  def handle_info({:handover_check, _}, socket), do: {:noreply, socket}

  # The mounted hook rendered `@content` itself; nothing to do here.
  def handle_info({:leaf_ready, _}, socket), do: {:noreply, socket}

  # `emit_events` is on for pasted pictures (below); these come with it and
  # need nothing. No assign changes, so no render either.
  def handle_info({:leaf_focus, _}, socket), do: {:noreply, socket}
  def handle_info({:leaf_blur, _}, socket), do: {:noreply, socket}
  def handle_info({:leaf_selection_changed, _}, socket), do: {:noreply, socket}

  # A picture pasted, or one dropped onto the text (issue #73): stored in the
  # media library, then inserted where the cursor is as an <Image>. Before,
  # Leaf put it in the body as a data: image the public page removes.
  def handle_info({:leaf_paste_image, %{data_url: data_url} = image}, socket) do
    user_uuid = Shared.actor_uuid_from_socket(socket)

    if is_binary(data_url) do
      # Not refused here when the body cannot be edited right now: the
      # picture is still stored, and the arrival check tells the writer it
      # was not inserted (a silent drop lost the picture with no word).
      doc = body_doc(socket)
      name = image[:name]

      {:noreply,
       socket
       |> put_flash(:info, gettext("Uploading the picture…"))
       |> start_async({:body_image, make_ref()}, fn ->
         {doc, [BodyImages.store_data_url(data_url, name, user_uuid)]}
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:leaf_insert_request, %{type: :image}}, socket)
      when socket.assigns.readonly? == true,
      do: {:noreply, socket}

  def handle_info({:leaf_insert_request, %{type: :image}}, socket) do
    {:noreply,
     socket
     |> assign(:media_selector_scope, editor_scope(socket))
     |> assign(:media_selection_mode, :multiple)
     |> assign(:media_selected_uuids, [])
     |> assign(:show_media_selector, true)
     |> assign(:inserting_image_component, true)}
  end

  def handle_info({:leaf_insert_request, %{type: :video}}, socket)
      when socket.assigns.readonly? == true,
      do: {:noreply, socket}

  def handle_info({:leaf_insert_request, %{type: :video}}, socket) do
    # Leaf's own video button, which the editor no longer shows: its entries
    # are denied (`Collaborative.deny/1`) and the "phk-video" button opens
    # this form. Kept for a Leaf that still sends the request: the form asks
    # for the link (or an uploaded file) and inserts a finished component.
    if socket.assigns.translation_locked?,
      do: {:noreply, socket},
      else:
        {:noreply,
         open_component_dialog(
           socket,
           ComponentDialog.new("Video", %{}, scope: editor_scope(socket))
         )}
  end

  def handle_info({:leaf_insert_request, _}, socket), do: {:noreply, socket}

  # Mode toggles are the component's own business.
  def handle_info({:leaf_mode_changed, _}, socket), do: {:noreply, socket}

  # A PHK component button. The selected text becomes the component's body
  # where that makes sense — select a phrase, press the note button, and the
  # phrase is what carries the note — so the common case is one gesture
  # rather than "insert, then retype what you already had".
  def handle_info({:leaf_toolbar_action, %{id: id, selection: selection}}, socket) do
    if socket.assigns[:readonly?] or socket.assigns[:translation_locked?] do
      {:noreply, socket}
    else
      selection = selection || %{}
      selected = Map.get(selection, :text, "") |> to_string()
      {:noreply, component_button(socket, component_snippet(id, selected), selection)}
    end
  end

  def handle_info({:leaf_toolbar_action, _}, socket), do: {:noreply, socket}

  # A double-click (or Enter) on a component's block (Leaf's `tag_edit`):
  # its form opens on the block's source, and the result goes back on the
  # ref (`:replace_tag`). A component without a form goes back to Leaf's own
  # source editor; nothing opens while the editor may not write, or over a
  # form that is already open.
  def handle_info({:leaf_tag_edit, %{ref: ref} = edit}, socket) when is_binary(ref) do
    {:noreply, edit_tag(socket, ref, edit)}
  end

  def handle_info({:leaf_tag_edit, _}, socket), do: {:noreply, socket}

  # The outcome of a form's write-back on a ref (`:replace_tag`).
  def handle_info({:leaf_tag_replaced, %{status: :applied}}, socket), do: {:noreply, socket}

  def handle_info({:leaf_tag_replaced, %{status: :conflict}}, socket) do
    {:noreply, put_flash(socket, :error, component_conflict_message())}
  end

  def handle_info({:leaf_tag_replaced, _}, socket) do
    {:noreply, put_flash(socket, :error, component_gone_message())}
  end

  # The outcome of an Edit-component write-back (`:apply_bookmark`).
  def handle_info({:leaf_bookmark, %{status: :applied}}, socket), do: {:noreply, socket}

  def handle_info({:leaf_bookmark, %{status: :conflict}}, socket) do
    {:noreply, put_flash(socket, :error, component_conflict_message())}
  end

  def handle_info({:leaf_bookmark, %{status: :unsupported}}, socket) do
    {:noreply,
     put_flash(socket, :error, gettext("Components can't be edited this way in HTML mode."))}
  end

  def handle_info({:leaf_bookmark, _}, socket) do
    {:noreply, put_flash(socket, :error, component_gone_message())}
  end

  # The category picker changed the selection. It's a LiveComponent, so it
  # can't write the parent's form itself — and the form is where this has to
  # land, because that is what makes it dirty-tracked, autosaved, broadcast
  # to watchers and written by the same save as everything else on the
  # version. Same pipeline as `update_meta`, minus the slug/title machinery
  # that doesn't apply.
  def handle_info({:categories_changed, uuids}, socket) do
    if socket.assigns.readonly? or socket.assigns.translation_locked? do
      {:noreply, socket}
    else
      new_form =
        socket.assigns.form
        |> Map.put("category_uuids", uuids)
        |> Forms.normalize_form()

      has_changes = Collaborative.pending?(socket, new_form)

      socket =
        socket
        |> Forms.assign_form_with_tracking(new_form)
        |> assign(:has_pending_changes, has_changes)
        |> assign(:autosave_blocked, blocked_reason(socket, new_form))

      socket = if has_changes, do: schedule_autosave(socket), else: socket

      {:noreply, socket}
    end
  end

  # `#` in the body opens the tag popup. Answering is optional by contract —
  # a host that stays silent just gets a spinner that closes itself — so this
  # degrades rather than blocking the writer.
  def handle_info({:leaf_suggest, %{trigger: "#", query: query, seq: seq}}, socket) do
    results =
      socket.assigns.group_slug
      |> Hashtags.suggest(query, limit: 10)
      |> Enum.map(fn %{tag: tag, count: count} ->
        %{
          value: tag,
          label: "#" <> tag,
          sublabel: ngettext("%{count} post", "%{count} posts", count),
          icon: "hero-hashtag"
        }
      end)

    # trigger/query/seq echo back unchanged: the client drops replies a later
    # keystroke already superseded.
    send_update(Leaf,
      id: "content-editor",
      action: :suggestions,
      trigger: "#",
      query: query,
      seq: seq,
      results: results
    )

    {:noreply, socket}
  end

  # `[[` opens the publication-mention popup: pick a post and the typed
  # `[[query` is replaced (keep_trigger: false) with `[[post:UUID|Title]]` —
  # linked by UUID, so the target's slug and translations can change freely
  # without breaking the mention. Cross-group on purpose: a writer linking
  # a post remembers its title, not which group holds it.
  def handle_info({:leaf_suggest, %{trigger: "[[", query: query, seq: seq}}, socket) do
    results =
      query
      |> Publishing.search_posts_for_mention(8)
      |> Enum.map(fn p ->
        %{
          value: "[[post:#{p.uuid}|#{mention_alias(p.title)}]]",
          label: p.title,
          sublabel: p.group_name || p.group_slug,
          icon: "hero-document-text"
        }
      end)

    send_update(Leaf,
      id: "content-editor",
      action: :suggestions,
      trigger: "[[",
      query: query,
      seq: seq,
      results: results
    )

    {:noreply, socket}
  end

  def handle_info({:leaf_suggest, _}, socket), do: {:noreply, socket}

  # Leaf found `[[…]]` targets it can't resolve itself — decorate `post:UUID`
  # tokens with the target's current title and existence, so a mention of a
  # deleted post reads as broken in the editor.
  def handle_info({:leaf_resolve_links, %{editor_id: id, targets: targets, seq: seq}}, socket) do
    resolved =
      Map.new(targets, fn
        "post:" <> uuid = target -> {target, mention_link_target(uuid)}
        target -> {target, %{href: nil, exists: false, title: nil}}
      end)

    send_update(Leaf, id: id, action: :link_targets, seq: seq, targets: resolved)
    {:noreply, socket}
  end

  # A `[[post:UUID|…]]` mention was clicked in the editor — jump to that
  # post's editor, after the switch's own flush and save: Leaf's
  # protect_navigation listens to `beforeunload` only, so a live navigation
  # dropped the pending autosave and whatever Leaf still held.
  def handle_info({:leaf_link_clicked, %{target: "post:" <> uuid}}, socket) do
    case Publishing.read_post_by_uuid(uuid) do
      {:ok, post} ->
        url = Helpers.build_edit_url(post.group, %{uuid: uuid})
        after_flush(socket, &follow_link_after_flush(&1, url))

      _ ->
        {:noreply, put_flash(socket, :warning, gettext("That publication no longer exists."))}
    end
  end

  def handle_info({:leaf_link_clicked, _}, socket), do: {:noreply, socket}
  # The editor component's own Save button. Publishing hides it today
  # (show_save_button defaults false), so this was a no-op — meaning the day
  # anyone enables that button they'd ship a Save that does nothing. Wire it to
  # the same path the toolbar Save uses.
  def handle_info({:leaf_save_requested, _}, socket) do
    if socket.assigns[:readonly?] or socket.assigns[:translation_locked?] do
      {:noreply, socket}
    else
      Persistence.perform_save(socket)
    end
  end

  # ============================================================================
  # Handle Info - Simultaneous editing
  # ============================================================================

  # Another editor of this post saved fields: take the ones not changed here.
  def handle_info({:post_fields_saved, payload}, socket) when is_map(payload) do
    socket = Collaborative.apply_remote_fields(socket, payload)

    # A status dialog open over a status somebody else just changed: its
    # confirm is disabled, with their name (`Status.mark_stale/2`).
    if payload[:source] != socket.id and
         Enum.any?(payload[:fields] || [], &(&1 in ["status", "published_at"])),
       do: {:noreply, Status.mark_stale(socket, payload[:by])},
       else: {:noreply, socket}
  end

  # The room wrote the body (`Collab.Store`): the Saved indicator follows.
  def handle_info({:publishing_body_saved, document_id, revision}, socket) do
    {:noreply, Collaborative.body_saved(socket, document_id, revision)}
  end

  # The document's kept copies of refused text changed.
  # A save was refused because somebody else saved the body meanwhile, and
  # what was on screen is kept (`Persistence`): Leaf hands over its last
  # keystrokes first, they are kept too, then the stored body is loaded.
  def handle_info(:publishing_body_refused, socket) do
    case socket.assigns[:pending_after_flush] do
      # A click (switch, preview, translation) is already waiting for Leaf:
      # the refusal is handled first, on the same flush, then the click goes
      # on — or, when the text is still on screen only, says it did not.
      {ref, click} ->
        {:noreply,
         assign(socket, :pending_after_flush, {ref, then_click(&take_refused/1, click)})}

      _ ->
        after_flush(socket, &take_refused/1)
    end
  end

  # The last change of a page whose script turned out not to edit live
  # (`Collaborative`): applied to the document it was typed in, or — when
  # the editor has moved on — kept as a copy of that document.
  def handle_info({:publishing_probe_replay, doc, payload}, socket) do
    if Collaborative.document(socket) == doc do
      handle_info({:leaf_changed, payload}, socket)
    else
      with %{markdown: text} when is_binary(text) <- payload,
           {:ok, {post_uuid, version, language}} <- Collab.parse_document_id(doc),
           {:error, reason} <- Persistence.keep_text(post_uuid, version, language, text, []) do
        Logger.warning(
          "[Publishing.Editor] a late change for #{doc} could not be kept: #{inspect(reason)}"
        )

        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("A last change to the text you left could not be kept.")
         )}
      else
        _ -> {:noreply, socket}
      end
    end
  end

  def handle_info(:publishing_deferred_save, socket), do: handle_event("save", %{}, socket)

  def handle_info({:publishing_live_stash, document_id}, socket) do
    if socket.assigns[:collab_doc] == document_id,
      do: {:noreply, Collaborative.load_stash(socket)},
      else: {:noreply, socket}
  end

  # The document was removed under the editor (its translation cleared).
  def handle_info({:publishing_collab_removed, document_id}, socket) do
    if socket.assigns[:collab_doc] == document_id do
      post = socket.assigns.post

      url =
        Helpers.build_edit_url(socket.assigns.group_slug, post,
          lang: LanguageHelpers.get_primary_language(),
          version: socket.assigns[:current_version]
        )

      {:noreply,
       socket
       |> Collaborative.leave()
       |> put_flash(:warning, gettext("This translation was cleared by another editor."))
       |> push_navigate(to: url)}
    else
      {:noreply, socket}
    end
  end

  # Somebody opened, switched or closed an editor of this post.
  def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, socket) do
    {:noreply, Collaborative.refresh_editors(socket)}
  end

  # ============================================================================
  # Handle Info - Translation Events
  # ============================================================================

  def handle_info(
        {:translation_started, group_slug, post_identifier, target_languages, scope},
        socket
      ) do
    if socket.assigns[:group_slug] == group_slug && post_matches?(socket, post_identifier) &&
         scope == current_version_scope(socket) do
      current_lang = socket.assigns[:current_language]
      source_lang = source_language_for_translation(socket)
      should_lock = current_lang == source_lang or current_lang in target_languages

      {:noreply,
       socket
       |> assign(:ai_translation_status, :in_progress)
       |> assign(:ai_translation_progress, 0)
       |> assign(:ai_translation_total, length(target_languages))
       |> assign(:ai_translation_languages, target_languages)
       |> assign(:ai_translation_failures, 0)
       |> assign(:translation_locked?, should_lock)
       |> track_translation_in_flight(should_lock)
       |> then(&if(should_lock, do: close_component_dialog(&1), else: &1))}
    else
      {:noreply, socket}
    end
  end

  # Per-language success from PhoenixKitAI's generic pipeline. Each parallel job
  # broadcasts on this post's translations topic (AITranslatable.pubsub_topics/1),
  # so we count completions toward the progress bar the :translation_started
  # event primed.
  def handle_info(
        {:ai_translation, :translation_completed, %{resource_uuid: resource_uuid} = payload},
        socket
      ) do
    if ai_event_for_this_post?(socket, resource_uuid, Map.get(payload, :resource_scope)) do
      {:noreply, socket |> bump_translation_progress() |> maybe_finalize_translation()}
    else
      {:noreply, socket}
    end
  end

  def handle_info(
        {:ai_translation, :translation_failed, %{resource_uuid: resource_uuid} = payload},
        socket
      ) do
    if ai_event_for_this_post?(socket, resource_uuid, Map.get(payload, :resource_scope)) do
      socket =
        socket
        |> bump_translation_progress()
        |> bump_translation_failures()
        |> maybe_finalize_translation()

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  # Other generic lifecycle events (per-language :translation_started, etc.)
  # need no handling — :translation_started above already primed the UI, and
  # the per-language content row refresh rides publishing's :translation_created.
  def handle_info({:ai_translation, _event, _payload}, socket), do: {:noreply, socket}

  def handle_info({:translation_created, group_slug, post_identifier, language, version}, socket) do
    # Only refresh when the new language landed on the version this editor is
    # viewing — a different version's per-language content is independent.
    if socket.assigns[:group_slug] == group_slug && post_matches?(socket, post_identifier) &&
         version == current_version_scope(socket) do
      {:noreply, handle_translation_created_update(socket, language)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:translation_deleted, group_slug, post_identifier, language, version}, socket) do
    if socket.assigns[:group_slug] == group_slug && post_matches?(socket, post_identifier) &&
         (is_nil(version) or version == current_version_scope(socket)) do
      available = socket.assigns[:available_languages] || []
      updated_available = List.delete(available, language)

      socket =
        socket
        |> assign(:available_languages, updated_available)
        |> assign(:post, Map.put(socket.assigns.post, :available_languages, updated_available))

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  # ============================================================================
  # Handle Info - Version Events
  # ============================================================================

  def handle_info({:post_version_created, group_slug, post_identifier, version_info}, socket) do
    is_our_post =
      socket.assigns[:group_slug] == group_slug && post_matches?(socket, post_identifier)

    we_just_created = socket.assigns[:just_created_version] == true

    cond do
      !is_our_post ->
        {:noreply, socket}

      we_just_created ->
        # Clear the flag and don't show flash for our own action
        {:noreply, assign(socket, :just_created_version, nil)}

      true ->
        available_versions =
          version_info[:available_versions] || socket.assigns[:available_versions]

        socket =
          socket
          |> assign(:available_versions, available_versions)
          |> assign(:post, Map.put(socket.assigns.post, :available_versions, available_versions))
          |> put_flash(:warning, gettext("A new version was created by another editor"))

        {:noreply, socket}
    end
  end

  def handle_info({:post_version_deleted, group_slug, post_identifier, deleted_version}, socket) do
    is_our_post =
      socket.assigns[:group_slug] == group_slug && post_matches?(socket, post_identifier)

    if is_our_post do
      {:noreply, Versions.handle_version_deleted(socket, deleted_version)}
    else
      {:noreply, socket}
    end
  end

  # Handle version published with source_id (user UUID)
  def handle_info(
        {:post_version_published, group_slug, post_identifier, published_version,
         source_user_uuid},
        socket
      ) do
    is_our_post =
      socket.assigns[:group_slug] == group_slug && post_matches?(socket, post_identifier)

    # Ignore if same user published (works across all their tabs)
    our_user_uuid =
      get_in(socket.assigns, [:phoenix_kit_current_scope, Access.key(:user), Access.key(:uuid)])

    from_us = source_user_uuid != nil && source_user_uuid == our_user_uuid

    cond do
      !is_our_post ->
        {:noreply, socket}

      from_us ->
        {:noreply, socket}

      true ->
        socket =
          socket
          |> put_flash(
            :warning,
            gettext("Version %{version} was published by another editor",
              version: published_version
            )
          )
          |> Status.mark_stale(nil)

        {:noreply, socket}
    end
  end

  # Handle version published without source_id (legacy format, treat as from another editor)
  def handle_info({:post_version_published, group_slug, post_slug, published_version}, socket) do
    handle_info({:post_version_published, group_slug, post_slug, published_version, nil}, socket)
  end

  # The group was renamed while this editor is open. Every save looks the post
  # up under `group_slug`, so the old slug turned each autosave into "Not
  # found", and a reload of the old URL lost the buffer. The editor takes the
  # new slug in place (no remount, no reload of the buffer) and says so; the
  # collaborative topics are keyed by the old slug until a reload.
  def handle_info({:group_updated, %{slug: new_slug}}, socket)
      when is_binary(new_slug) and new_slug != socket.assigns.group_slug do
    if post_now_in_group?(socket.assigns[:post], new_slug) do
      {:noreply,
       socket
       |> assign(:group_slug, new_slug)
       |> assign(:group_name, Publishing.group_name(new_slug) || new_slug)
       |> assign(:post, Map.put(socket.assigns.post, :group, new_slug))
       |> refresh_page_trail()
       |> put_flash(
         :warning,
         gettext(
           "This group was renamed to %{slug}. Your edits keep saving; reload the page to see collaborators' changes.",
           slug: new_slug
         )
       )}
    else
      {:noreply, socket}
    end
  end

  # Catch-all — log unknown PubSub messages at :debug instead of crashing
  # the LV. Matches the workspace precedent
  # (`phoenix_kit_sync/lib/phoenix_kit_sync/web/connections_live.ex:1042`).
  def handle_info(msg, socket) do
    require Logger
    Logger.debug("[Publishing.Editor] unhandled handle_info: #{inspect(msg)}")
    {:noreply, socket}
  end

  defp leaf_dirty?(payload), do: Map.get(payload, :dirty, true) != false

  defp post_now_in_group?(%{uuid: uuid}, group_slug) when is_binary(uuid) do
    match?({:ok, %{group: ^group_slug}}, Publishing.read_post_by_uuid(uuid))
  end

  defp post_now_in_group?(_post, _group_slug), do: false

  defp version_status_label("published"), do: gettext("Published")
  defp version_status_label("draft"), do: gettext("Draft")
  defp version_status_label("archived"), do: gettext("Archived")
  defp version_status_label(_), do: gettext("Unknown")

  # Leaf said its body equals the saved one: the server copy is the row's
  # body again, and only the form can be pending.
  defp settle_on_saved_body(socket) do
    case socket.assigns[:post] do
      %{content: saved} when is_binary(saved) ->
        pending? = Collaborative.pending?(assign(socket, :content, saved), socket.assigns.form)

        {:noreply,
         socket
         |> assign(:content, saved)
         |> assign(:has_pending_changes, pending?)}

      _ ->
        {:noreply, socket}
    end
  end

  # A flush reply is applied only when the `leaf_changed` just before it said
  # the surface was dirty; otherwise it is the current document re-serialised.
  defp apply_flushed(socket, content) do
    if socket.assigns[:leaf_dirty] do
      apply_leaf_change(socket, content)
    else
      {:noreply, socket}
    end
  end

  # The body of a `leaf_changed`, shared with the flush that ends a switch.
  # A live document's body belongs to its room (Leaf sends it operations), so
  # a flush reply there is never a body to save with the fields.
  defp apply_leaf_change(socket, content) do
    if socket.assigns[:readonly?] or socket.assigns[:translation_locked?] or
         Collaborative.live?(socket) do
      {:noreply, socket}
    else
      has_changes = Forms.dirty?(socket.assigns.post, socket.assigns.form, content)

      socket =
        socket
        |> assign(:content, content)
        |> assign(:has_pending_changes, has_changes)

      socket = if has_changes, do: schedule_autosave(socket), else: socket

      {:noreply, socket}
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp source_language_for_translation(socket) do
    Translation.source_language_for_translation(socket)
  end

  # Matches a broadcast identifier (UUID) against the current post.
  defp handle_translation_created_update(socket, language) do
    case re_read_post(socket, socket.assigns[:current_language]) do
      {:ok, updated_post} ->
        socket
        |> assign(:available_languages, updated_post.available_languages)
        |> assign(
          :post,
          socket.assigns.post
          |> Map.put(:available_languages, updated_post.available_languages)
          |> Map.put(:language_statuses, updated_post.language_statuses)
        )

      {:error, _} ->
        available = socket.assigns[:available_languages] || []

        if language in available,
          do: socket,
          else: assign(socket, :available_languages, available ++ [language])
    end
  end

  defp post_matches?(socket, broadcast_id) do
    post = socket.assigns[:post]
    post != nil && post[:uuid] == broadcast_id
  end

  # Generic-pipeline events carry the post uuid as resource_uuid and the
  # targeted version as resource_scope. Match BOTH so an editor viewing a
  # different version of the same post ignores events for the other version.
  defp ai_event_for_this_post?(socket, resource_uuid, resource_scope) do
    post = socket.assigns[:post]

    is_binary(resource_uuid) and post != nil and post[:uuid] == resource_uuid and
      resource_scope == current_version_scope(socket)
  end

  # The version the editor is on, as the string the pipeline carries in
  # `resource_scope` (nil → active version). Mirrors
  # `Editor.Translation`'s enqueue scope so events match what was enqueued.
  defp current_version_scope(socket) do
    case socket.assigns[:current_version] do
      nil -> nil
      version -> to_string(version)
    end
  end

  # Which versions have a translation running, so a switch away and back can
  # restore the lock instead of dropping it mid-write.
  defp track_translation_in_flight(socket, false), do: socket

  defp track_translation_in_flight(socket, true) do
    scope = current_version_scope(socket)
    in_flight = socket.assigns[:translations_in_flight] || MapSet.new()

    assign(socket, :translations_in_flight, MapSet.put(in_flight, scope))
  end

  defp release_translation_in_flight(socket) do
    scope = current_version_scope(socket)
    in_flight = socket.assigns[:translations_in_flight] || MapSet.new()

    assign(socket, :translations_in_flight, MapSet.delete(in_flight, scope))
  end

  defp bump_translation_progress(socket) do
    assign(socket, :ai_translation_progress, (socket.assigns[:ai_translation_progress] || 0) + 1)
  end

  defp bump_translation_failures(socket) do
    assign(socket, :ai_translation_failures, (socket.assigns[:ai_translation_failures] || 0) + 1)
  end

  # When every enqueued language has reported back (success or failure), close
  # out: flash a summary, unlock, and reload the current language's content if
  # it was one of the translated targets.
  defp maybe_finalize_translation(socket) do
    total = socket.assigns[:ai_translation_total] || 0
    progress = socket.assigns[:ai_translation_progress] || 0

    if total > 0 and progress >= total do
      failures = socket.assigns[:ai_translation_failures] || 0
      success = max(total - failures, 0)
      translated = socket.assigns[:ai_translation_languages] || []
      current_language = socket.assigns[:current_language]
      {level, msg} = translation_summary(success, failures)

      socket =
        socket
        |> assign(:ai_translation_status, :completed)
        |> assign(:ai_translation_languages, [])
        |> assign(:translation_locked?, false)
        |> release_translation_in_flight()
        # Auto-close the translation modal/confirm on completion (was left open,
        # forcing a manual close).
        |> assign(:show_ai_translation, false)
        |> assign(:show_translation_confirm, false)

      if current_language in translated do
        Persistence.reload_translated_content(socket, msg, level)
      else
        socket
        |> Persistence.refresh_available_languages()
        |> put_flash(level, msg)
      end
    else
      socket
    end
  end

  defp translation_summary(success, 0) do
    {:info,
     ngettext(
       "Translation completed successfully for %{count} language",
       "Translation completed successfully for %{count} languages",
       success
     )}
  end

  defp translation_summary(success, failures) do
    {:warning,
     gettext("Translation completed with %{success} succeeded, %{failed} failed",
       success: success,
       failed: failures
     )}
  end

  defp detect_slug_manual_set(params, form, socket) do
    if Map.has_key?(params, "slug") do
      slug_value = Map.get(form, "slug", "")
      slug_value != "" && slug_value != socket.assigns.last_auto_slug
    else
      socket.assigns.slug_manually_set
    end
  end

  defp detect_url_slug_manual_set(params, form, socket) do
    if Map.has_key?(params, "url_slug") do
      url_slug_value = Map.get(form, "url_slug", "")
      url_slug_value != "" && url_slug_value != socket.assigns.last_auto_url_slug
    else
      socket.assigns.url_slug_manually_set
    end
  end

  defp maybe_generate_slug_from_title(
         socket,
         params,
         form,
         slug_manually_set,
         url_slug_manually_set
       ) do
    # Only an actual title change re-derives a slug. The meta form sends the
    # title with every change, so keying on its presence re-slugged a post
    # whenever any other field in the form was touched.
    if Map.has_key?(params, "title") and form["title"] != socket.assigns.form["title"] do
      socket
      |> assign(:form, form)
      |> assign(:slug_manually_set, slug_manually_set)
      |> assign(:url_slug_manually_set, url_slug_manually_set)
      |> Forms.maybe_update_slug_from_title(form["title"])
    else
      {socket, form, []}
    end
  end

  # The alias half of a `[[post:UUID|Alias]]` token — `|` and `]` would
  # terminate the token early, so they can't survive into it.
  defp mention_alias(title) do
    title
    |> to_string()
    |> String.replace(~r/[\[\]|]/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> case do
      "" -> gettext("Untitled")
      alias_text -> alias_text
    end
  end

  defp mention_link_target(uuid) do
    case Publishing.read_post_by_uuid(uuid) do
      {:ok, post} ->
        %{
          href: Helpers.build_public_url(post, post.language),
          exists: true,
          title: get_in(post, [:metadata, :title])
        }

      _ ->
        %{href: nil, exists: false, title: nil}
    end
  rescue
    _ -> %{href: nil, exists: false, title: nil}
  end

  # Mirrors update_meta's wiring (translation lock guard, autosave) so a
  # cleared image is saved — and reaches the other editors — at once.
  defp clear_image_field(socket, form_key, flash_message) do
    if socket.assigns.readonly? or socket.assigns.translation_locked? do
      {:noreply, socket}
    else
      new_form = Map.put(socket.assigns.form, form_key, "")

      socket =
        socket
        |> assign(:form, new_form)
        |> assign(:has_pending_changes, true)
        |> put_flash(:info, flash_message)
        |> schedule_autosave()

      {:noreply, socket}
    end
  end

  # A queued autosave carries edits that a context switch (version/language) is
  # about to replace, so it must be dropped rather than left to fire into the
  # new context as a no-op.
  # Mirrors Persistence.perform_save/1's own guards — the single source of
  # "why can't this be saved right now".
  defp blocked_reason(socket, form) do
    title = (form["title"] || "") |> to_string() |> String.trim()
    slug = (form["slug"] || "") |> to_string() |> String.trim()

    cond do
      title == "" -> gettext("Title is required to save.")
      socket.assigns.group_mode == "slug" and slug == "" -> gettext("Slug is required to save.")
      true -> nil
    end
  end

  defp do_switch_version(socket, version) do
    socket = cancel_autosave_timer(socket)

    case Versions.read_version_post(socket, version) do
      {:ok, version_post} ->
        {socket, actual_language} =
          Versions.apply_version_switch(
            socket,
            version,
            version_post,
            &Forms.post_form_with_primary_status/3
          )

        socket = Helpers.assign_current_language(socket, actual_language)

        post = socket.assigns.post

        url =
          Helpers.build_edit_url(socket.assigns.group_slug, post,
            version: version,
            lang: actual_language
          )

        {:noreply, push_patch(socket, to: url, replace: true)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("Version not found"))}
    end
  end

  # A click whose flush reply arrived after the document was replaced
  # underneath it (an AI translation landed, a version was deleted, a refused
  # body was reloaded): the reply carries the old document's text, so neither
  # it nor the click may run against the new one. Dropped with a word rather
  # than silently — the writer clicked something and should know it did not
  # happen. The hand-over's own flush answers separately
  # (`awaiting_buffer_ref`).
  defp stale_pending_flush?(socket) do
    (socket.assigns[:pending_flush_generation] || 0) !=
      (socket.assigns[:handover_generation] || 0)
  end

  defp drop_stale_pending_flush(socket) do
    socket
    |> assign(:pending_after_flush, nil)
    |> assign(:pending_flush_generation, nil)
    |> assign(:flush_slow?, false)
    |> put_flash(
      :warning,
      gettext(
        "The text was reloaded while you waited, so that action was not run. Please try again."
      )
    )
  end

  # Ask Leaf for its buffer before acting on it. The saves in
  # `flush_before_switch/1`, the preview and the translation enqueue only see
  # what the server holds, and Leaf keeps up to a debounce of keystrokes —
  # its blur flush, which the very click that got us here triggered, arrives
  # AFTER the click. So: flush with a ref, and run `action` (a fun of the
  # socket) once `{:leaf_flushed, ref}` has come back with the buffer
  # applied. No reply after `@flush_slow_ms` shows a "collecting" state; none
  # after `@flush_abandon_ms` gives the click up with a warning — never an
  # action on stale text. A newer click replaces an older pending action;
  # the older reply is ignored by its ref.
  defp after_flush(socket, action) when is_function(action, 1) do
    ref = "act-#{System.unique_integer([:positive])}"
    send_update(Leaf, id: "content-editor", action: :flush, ref: ref)
    Process.send_after(self(), {:flush_slow, ref}, @flush_slow_ms)

    {:noreply,
     socket
     |> assign(:pending_after_flush, {ref, action})
     |> assign(:pending_flush_generation, socket.assigns[:handover_generation] || 0)
     |> assign(:flush_slow?, false)}
  end

  # The switch proper, once Leaf has handed its buffer over: outstanding
  # edits get written first, and a flush that can't complete keeps us here
  # with the reason visible.
  defp switch_language_after_flush(socket, new_language) do
    case flush_before_switch(socket) do
      {:blocked, socket} -> {:noreply, socket}
      {:ok, socket} -> do_switch_language(socket, new_language)
    end
  end

  defp follow_link_after_flush(socket, url) do
    case flush_before_switch(socket) do
      {:blocked, socket} -> {:noreply, socket}
      {:ok, socket} -> {:noreply, socket |> cancel_autosave_timer() |> push_navigate(to: url)}
    end
  end

  defp switch_version_after_flush(socket, version) do
    case flush_before_switch(socket) do
      {:blocked, socket} -> {:noreply, socket}
      {:ok, socket} -> do_switch_version(socket, version)
    end
  end

  # A deleted (read-only) version has nothing to copy from.
  defp create_version_after_flush(%{assigns: %{readonly?: true}} = socket),
    do: {:noreply, socket}

  defp create_version_after_flush(socket) do
    # Copy only after Leaf's buffer has arrived and the source row is saved.
    case flush_before_switch(socket) do
      {:blocked, socket} ->
        {:noreply, socket}

      {:ok, socket} ->
        {_result, socket} = Versions.create_version_from_source(socket)
        {:noreply, socket}
    end
  end

  defp preview_after_flush(socket) do
    if locked_with_pending_changes?(socket) do
      {:noreply, refuse_locked_save(socket)}
    else
      do_preview_after_flush(socket)
    end
  end

  defp do_preview_after_flush(socket) do
    if socket.assigns.has_pending_changes and not socket.assigns[:readonly?] do
      {:noreply, saved} = Persistence.perform_save(socket)

      # If the save didn't go through (a validation error or the url_slug-conflict
      # modal left changes pending), stay on the editor and show that — don't
      # navigate to a stale preview and silently drop the error/modal (L2).
      if saved.assigns.has_pending_changes do
        {:noreply, saved}
      else
        {:noreply, navigate_to_preview(saved)}
      end
    else
      {:noreply, navigate_to_preview(socket)}
    end
  end

  # Saves outstanding work before a navigation that swaps the editor's buffer
  # (a live document's body was written by `after_flush/2` already).
  defp flush_before_switch(socket) do
    cond do
      locked_with_pending_changes?(socket) ->
        {:blocked, refuse_locked_save(socket)}

      socket.assigns.has_pending_changes and not socket.assigns[:readonly?] ->
        socket = assign(socket, :saving_for_switch?, true)
        {:noreply, saved} = Persistence.perform_save(socket)

        saved = assign(saved, :saving_for_switch?, false)

        cond do
          # A refused body that could not be kept exists on screen only:
          # leaving would lose it.
          saved.assigns[:body_unkept] ->
            {:blocked,
             put_flash(
               saved,
               :warning,
               gettext(
                 "Your text is not saved and could not be kept: copy it out or retry first."
               )
             )}

          saved.assigns.has_pending_changes ->
            {:blocked, saved}

          true ->
            {:ok, saved}
        end

      true ->
        {:ok, socket}
    end
  end

  # Edits made before another session started an AI translation are still
  # pending when the lock arrives. The Save button refuses them while the lock
  # holds; a save on the way to a switch, a preview or an enqueue wrote them
  # over the rows the translation was writing.
  @doc false
  def locked_with_pending_changes?(socket) do
    socket.assigns[:translation_locked?] == true and
      socket.assigns[:has_pending_changes] == true and
      not socket.assigns[:readonly?]
  end

  @doc false
  def refuse_locked_save(socket) do
    put_flash(socket, :error, gettext("Cannot save while translation is in progress"))
  end

  defp cancel_autosave_timer(socket) do
    if timer = socket.assigns[:autosave_timer] do
      Process.cancel_timer(timer)
    end

    assign(socket, :autosave_timer, nil)
  end

  defp schedule_autosave(socket) do
    if socket.assigns.autosave_timer do
      Process.cancel_timer(socket.assigns.autosave_timer)
    end

    timer_ref = Process.send_after(self(), :autosave, @autosave_debounce_ms)
    assign(socket, :autosave_timer, timer_ref)
  end

  defp navigate_to_preview(socket) do
    group_slug = socket.assigns.group_slug
    post_uuid = socket.assigns.post[:uuid]
    language = socket.assigns.current_language
    version = socket.assigns[:current_version]

    query_params = %{"lang" => language}
    query_params = if version, do: Map.put(query_params, "v", version), else: query_params
    query = URI.encode_query(query_params)

    push_navigate(socket,
      to: Routes.path("/admin/publishing/#{group_slug}/#{post_uuid}/preview?#{query}")
    )
  end

  defp re_read_post(socket, language, version \\ nil) do
    case socket.assigns[:post] do
      nil ->
        {:error, :no_post}

      %{uuid: nil} ->
        {:error, :no_uuid}

      post ->
        # Default to the version the editor is pinned to, not the latest — reloads
        # (translation-created updates) run while pinned to an
        # older version, and reading the latest would load the wrong version's
        # content under a URL claiming the pinned one and misdirect the next save.
        version = version || socket.assigns[:current_version]
        Publishing.read_post_by_uuid(post.uuid, language, version)
    end
  end

  defp do_switch_language(socket, new_language) do
    socket = cancel_autosave_timer(socket)
    post = socket.assigns.post
    group_slug = socket.assigns.group_slug
    content_exists = new_language in post.available_languages

    if content_exists do
      switch_to_existing_language(socket, group_slug, new_language)
    else
      switch_to_new_translation(socket, post, group_slug, new_language)
    end
  end

  defp switch_to_existing_language(socket, group_slug, target_language) do
    # Set loading state first, then defer the actual patch so LiveView
    # sends the skeleton-visible diff before starting the patch round-trip.
    send(self(), {:deferred_language_switch, group_slug, target_language})

    {:noreply, assign(socket, :editor_loading, true)}
  end

  defp switch_to_new_translation(socket, post, group_slug, new_language) do
    current_version = socket.assigns.current_version || 1

    virtual_post =
      Helpers.build_virtual_translation(post, group_slug, new_language, socket)

    available_versions = socket.assigns.available_versions || []
    new_form_key = PublishingPubSub.generate_form_key(group_slug, virtual_post, :edit)

    form = Forms.post_form_with_primary_status(group_slug, virtual_post, current_version)

    socket =
      socket
      |> assign(:post, virtual_post)
      |> assign(:is_new_translation, true)
      |> Forms.assign_form_with_tracking(form,
        slug_manually_set: false,
        url_slug_manually_set: false,
        last_auto_url_slug: ""
      )
      |> Helpers.assign_current_language(new_language)
      |> assign(
        :viewing_older_version,
        Versions.viewing_older_version?(current_version, available_versions, new_language)
      )
      |> Helpers.mark_clean()
      |> assign(:form_key, new_form_key)
      # Out of the previous language's room (a new translation is not live
      # until its first save) before the surface is emptied.
      |> Collaborative.sync()
      |> Helpers.set_editor_content("")

    url =
      Helpers.build_edit_url(group_slug, post, lang: new_language, version: current_version)

    {:noreply,
     socket
     |> assign(:editor_loading, true)
     |> push_patch(to: url, replace: true)}
  end

  # Only the audio slot is type-checked: the image slots already point at an
  # image-filtered selector, and a wrong image is visible at a glance whereas a
  # wrong audio file is silent.
  defp media_allowed_for_target?(file_uuid, "component_dialog_video"),
    do: file_of_kind?(file_uuid, "video")

  defp media_allowed_for_target?(file_uuid, "component_dialog_audio"),
    do: file_of_kind?(file_uuid, "audio")

  defp media_allowed_for_target?(file_uuid, target)
       when target in ["audio_uuid", "audio_component"],
       do: file_of_kind?(file_uuid, "audio")

  # The pickers of these take images only (`media_filter_for_target/1`), but
  # an older core ignores `lock_file_type` and a forged `{:media_selected, …}`
  # skips the picker: the server checks too. The toolbar's image button
  # (`:image_component`) is checked where it inserts.
  defp media_allowed_for_target?(file_uuid, target)
       when target in [
              "featured_image_uuid",
              "featured_image_override_uuid",
              "og_image_uuid",
              "component_dialog_image"
            ],
       do: file_of_kind?(file_uuid, "image")

  defp media_allowed_for_target?(_file_uuid, _target), do: true

  defp file_of_kind?(file_uuid, kind) do
    case Storage.get_file(file_uuid) do
      %{file_type: ^kind} -> true
      %{mime_type: mime} when is_binary(mime) -> String.starts_with?(mime, kind <> "/")
      _ -> false
    end
  rescue
    # A lookup that raises (storage unreachable, an id that is not a uuid)
    # proves nothing about the file: refused as a wrong kind would be, since
    # letting it through puts any file into a typed slot.
    _ -> false
  end

  # The PHK block components, as toolbar buttons.
  #
  # Leaf's built-in image button already exists and routes through the media
  # picker (`{:leaf_insert_request, …}`), so it is not repeated here. Video
  # is: Leaf's own video entries are denied (`Collaborative.deny/1`, they
  # write a `<video>` tag the public page drops), so "phk-video" is the way
  # to the `<Video>` form. The others had no affordance at all: the only way
  # to reach a Showcase band or an author note was to know the tag and type
  # it, which means the features may as well not exist for anyone who hasn't
  # read the format doc.
  #
  # `icon` is raw SVG rather than a heroicon class because Leaf renders these
  # in its own toolbar, outside this app's CSS: a `hero-*` class only works
  # where that stylesheet reached, and Leaf's toolbar sits in its own markup.
  # The AI translate buttons share one gate for their `btn-disabled` look; the
  # `disabled` attribute adds the editor's own read-only guard on top.
  defp ai_translate_disabled?(assigns) do
    assigns.ai_selected_endpoint_uuid == nil or assigns.ai_selected_prompt_uuid == nil or
      assigns.ai_translation_status in [:enqueued, :in_progress]
  end

  # `<.select>` takes `{label, value}` pairs; the AI lists arrive as `{id, name}`.
  defp ai_select_options(pairs), do: Enum.map(pairs, fn {id, name} -> {name, id} end)

  @doc false
  # `glyph`: the icon of a button folded into Leaf's "More" menus, one of
  # Leaf's own icon names (it cannot draw the row's text glyphs there);
  # without one every component showed the same generic icon.
  @spec component_toolbar_buttons() :: [map()]
  def component_toolbar_buttons do
    [
      %{
        id: "phk-edit",
        title:
          gettext(
            "Edit the selected component (click a component once, then this; or double-click it)"
          ),
        icon: toolbar_glyph("✎"),
        collapse: false
      },
      %{
        id: "phk-headline",
        glyph: "heading",
        title: gettext("Headline (wide)"),
        icon: toolbar_glyph("H")
      },
      %{
        id: "phk-showcase",
        glyph: "image",
        title: gettext("Showcase band"),
        icon: toolbar_glyph("▤")
      },
      %{
        id: "phk-grid",
        glyph: "image",
        title: gettext("Image grid (pictures side by side)"),
        icon: toolbar_glyph("▦")
      },
      %{
        id: "phk-gallery",
        glyph: "image",
        title: gettext("Gallery (helix)"),
        icon: toolbar_glyph("◍")
      },
      %{
        id: "phk-video",
        glyph: "video",
        title: gettext("Video (link or uploaded file)"),
        icon: toolbar_glyph("▶")
      },
      %{
        id: "phk-audio",
        # Leaf has no audio icon (nor a way to show the row's ♪ there).
        glyph: "squares-plus",
        title: gettext("Audio player"),
        icon: toolbar_glyph("♪")
      },
      %{
        id: "phk-note",
        glyph: "callout",
        title: gettext("Author note"),
        icon: toolbar_glyph("†")
      },
      %{
        id: "phk-cta",
        glyph: "link",
        title: gettext("Call to action"),
        icon: toolbar_glyph("▭")
      },
      %{
        id: "phk-embed",
        glyph: "code-block",
        title: gettext("Live demo (iframe)"),
        icon: toolbar_glyph("▦")
      }
    ]
  end

  defp toolbar_glyph(char) do
    ~s(<span class="text-xs font-semibold leading-none">#{char}</span>)
  end

  # The markup each button inserts. Placeholder text is deliberate: an empty
  # component renders as nothing, which reads as "the button is broken", so
  # each one arrives with something visible to edit over.
  # A headline asks for its text and width first; the selection is the text.
  defp component_snippet("phk-headline", selected) do
    {:dialog, "Headline", %{"body" => String.trim(selected)}}
  end

  # A showcase without a picture renders as bare text, so it asks for the
  # picture first; the selection becomes the text beside it.
  defp component_snippet("phk-showcase", selected) do
    body =
      fallback(selected, "### #{gettext("Heading")}\n\n#{gettext("Words beside the picture.")}")

    {:dialog, "Showcase", %{"body" => body}}
  end

  defp component_snippet("phk-edit", _selected), do: :edit

  # Wraps the selection rather than replacing it: a note is an annotation ON
  # a phrase, so the phrase has to survive.
  defp component_snippet("phk-note", selected) do
    {:dialog, "Note", %{"body" => String.trim(selected)}}
  end

  # The form asks for a link or an uploaded file; it takes nothing from the
  # selection.
  defp component_snippet("phk-video", _selected), do: {:dialog, "Video", %{}}

  defp component_snippet("phk-gallery", _selected), do: :pick_images
  defp component_snippet("phk-grid", _selected), do: :pick_grid_images
  defp component_snippet("phk-audio", _selected), do: :pick_audio

  defp component_snippet("phk-cta", selected) do
    {:dialog, "CTA", %{"body" => String.trim(selected)}}
  end

  # An embed with no page renders as nothing: ask for the address first.
  defp component_snippet("phk-embed", selected) do
    {:dialog, "Embed", %{"title" => fallback(selected, gettext("Try it"))}}
  end

  defp component_snippet(_unknown, _selected), do: nil

  defp component_button(socket, :edit, selection), do: edit_selected_component(socket, selection)

  defp component_button(socket, {:dialog, tag, values}, _selection),
    do:
      open_component_dialog(socket, ComponentDialog.new(tag, values, scope: editor_scope(socket)))

  # A gallery or a player with no file renders as nothing at all, so these
  # pick their files first (a gallery several) and then open their form.
  defp component_button(socket, :pick_audio, _selection),
    do: open_picker(socket, "audio_component", :single, :inserting_audio)

  defp component_button(socket, :pick_images, _selection),
    do: open_picker(socket, "gallery", :multiple, :inserting_gallery)

  defp component_button(socket, :pick_grid_images, _selection),
    do: open_picker(socket, "grid", :multiple, :inserting_grid)

  defp component_button(socket, nil, _selection), do: socket

  defp open_picker(socket, target, mode, armed) do
    socket
    |> assign(:media_selection_mode, mode)
    |> assign(:media_selected_uuids, [])
    |> assign(:media_selector_target, target)
    |> assign(:media_selector_scope, editor_scope(socket))
    |> assign(armed, true)
    |> assign(:show_media_selector, true)
  end

  # One form at a time: one already open (a double-click's, which holds a
  # tag ref in Leaf, or the ✎ button's bookmark) is closed and released
  # first; a form the editor refuses releases what it would have held. It
  # refuses while read-only or locked, and during a switch's hand-over
  # (`awaiting_buffer_ref`): a click queued before the new text reached the
  # browser carries a bookmark on the old document.
  defp open_component_dialog(socket, dialog) do
    if socket.assigns[:readonly?] or socket.assigns[:translation_locked?] or
         socket.assigns[:awaiting_buffer_ref] != nil do
      ComponentDialog.release(dialog)
      socket
    else
      socket |> ComponentDialog.close() |> assign(:component_dialog, dialog)
    end
  end

  # Edit: Leaf hands a toolbar button the selection as markdown with a
  # bookmark on it. A click on a component block selects the whole block, so
  # the markdown is the component's source, and the bookmark is where the
  # edited one goes back (`:apply_bookmark`), wherever the document has
  # moved meanwhile.
  defp edit_selected_component(socket, selection) do
    markdown = Map.get(selection, :markdown)
    bookmark = Map.get(selection, :bookmark)

    case ComponentDialog.from_markup(markdown, bookmark: bookmark, scope: editor_scope(socket)) do
      {:ok, dialog} when is_binary(bookmark) ->
        open_component_dialog(socket, dialog)

      {:error, {:unsupported, tag}} ->
        discard_bookmark(bookmark)

        put_flash(
          socket,
          :warning,
          gettext("<%{tag}> has no form yet. Double-click it to edit its source.", tag: tag)
        )

      # No selection at all: Leaf (0.14.1) loses a clicked block's
      # selection once the mouse moves to the button. The double-click
      # (or Enter on the selected block) opens the form either way.
      {:error, :not_a_component} when is_nil(markdown) ->
        put_flash(
          socket,
          :warning,
          gettext("Double-click the component to edit it (or click it once and press Enter).")
        )

      _ ->
        discard_bookmark(bookmark)

        put_flash(
          socket,
          :warning,
          gettext("Click a component once to select it, then press Edit component.")
        )
    end
  end

  # Refused (released) while read-only or locked, while a form is open, and
  # during a switch's hand-over (`awaiting_buffer_ref`): a double-click sent
  # before the new text reached the browser is on the old document.
  defp edit_tag(socket, ref, edit) do
    if socket.assigns[:readonly?] or socket.assigns[:translation_locked?] or
         socket.assigns[:component_dialog] != nil or socket.assigns[:awaiting_buffer_ref] != nil do
      answer_tag(:release_tag, ref)
      socket
    else
      case ComponentDialog.from_markup(Map.get(edit, :raw),
             tag_ref: ref,
             scope: editor_scope(socket)
           ) do
        {:ok, dialog} ->
          open_component_dialog(socket, dialog)

        # No form for it (`<Subheadline>`, `<EntityForm>`, …), or a source
        # the form cannot read: Leaf's raw source editor, as before.
        {:error, _reason} ->
          answer_tag(:edit_tag_source, ref)
          socket
      end
    end
  end

  defp answer_tag(action, ref, opts \\ []) when is_binary(ref),
    do: send_update(Leaf, [id: "content-editor", action: action, ref: ref] ++ opts)

  # The tooltip of the dimmed faces beside "also editing".
  defp away_label([]), do: nil

  defp away_label(people),
    do:
      gettext("Away from the editor: %{names}",
        names: Enum.map_join(people, ", ", & &1.name)
      )

  defp component_conflict_message,
    do: gettext("The component changed while its form was open, so it was left as it is.")

  defp component_gone_message,
    do: gettext("The text was replaced while the form was open, so nothing was changed.")

  defp discard_bookmark(bookmark) when is_binary(bookmark),
    do: send_update(Leaf, id: "content-editor", action: :discard_bookmark, bookmark: bookmark)

  defp discard_bookmark(_bookmark), do: :ok

  defp submit_component_dialog(socket) do
    dialog = socket.assigns.component_dialog

    cond do
      socket.assigns[:readonly?] or socket.assigns[:translation_locked?] ->
        close_component_dialog(socket)

      # Opened for another version or language: a switch replaced the text
      # (and with it every bookmark) while the form was open.
      dialog.scope != editor_scope(socket) ->
        close_component_dialog(socket)

      true ->
        case ComponentDialog.submit(dialog) do
          {:ok, dialog} ->
            write_component(dialog)
            file_into_group_folder(socket, dialog_files(dialog))
            assign(socket, :component_dialog, nil)

          {:error, dialog} ->
            assign(socket, :component_dialog, dialog)
        end
    end
  end

  defp write_component(%{mode: :edit, tag_ref: ref} = dialog) when is_binary(ref),
    do: answer_tag(:replace_tag, ref, markdown: ComponentDialog.to_markup(dialog))

  defp write_component(%{mode: :edit, bookmark: bookmark} = dialog) when is_binary(bookmark) do
    send_update(Leaf,
      id: "content-editor",
      action: :apply_bookmark,
      bookmark: bookmark,
      markdown: ComponentDialog.to_markup(dialog)
    )
  end

  defp write_component(dialog) do
    send_update(Leaf,
      id: "content-editor",
      action: :insert_markdown,
      text: ComponentDialog.insert_text(dialog)
    )
  end

  # The files an inserted component uses, filed into the post's folder: its
  # own `file_uuid`, and a gallery's pictures.
  defp dialog_files(%{values: values} = dialog) do
    own =
      case values["file_uuid"] do
        uuid when is_binary(uuid) and uuid != "" -> [uuid]
        _ -> []
      end

    inner =
      if dialog.mode == :insert and is_binary(dialog.inner),
        do:
          ~r/file_uuid="([0-9a-fA-F-]{36})"/ |> Regex.scan(dialog.inner) |> Enum.map(&List.last/1),
        else: []

    # Pictures added to a Grid's or a Gallery's list in the form (edit mode too).
    own ++ inner ++ Map.get(dialog, :added_files, [])
  end

  defp close_component_dialog(socket), do: ComponentDialog.close(socket)

  defp picking_for_dialog?(socket) do
    match?(%{picking: field} when is_binary(field), socket.assigns[:component_dialog]) and
      String.starts_with?(socket.assigns[:media_selector_target] || "", "component_dialog_")
  end

  defp file_label(file_uuid) do
    case Storage.get_file(file_uuid) do
      %{original_file_name: name} when is_binary(name) and name != "" -> name
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp wrong_media_message("component_dialog_video"),
    do: gettext("That file isn't a video — pick a video file.")

  defp wrong_media_message(target)
       when target in [
              "featured_image_uuid",
              "featured_image_override_uuid",
              "og_image_uuid",
              "component_dialog_image",
              "image_component"
            ],
       do: gettext("That file isn't an image — pick an image.")

  defp wrong_media_message(_target), do: gettext("That file isn't audio — pick an audio file.")

  defp fallback(selected, default) do
    case String.trim(selected) do
      "" -> default
      text -> text
    end
  end

  # What the picker should contain for a given slot (and locks it to); the
  # server refuses a file of another kind on its own
  # (`media_allowed_for_target?/2`).
  defp media_filter_for_target("audio_uuid"), do: :audio
  defp media_filter_for_target("audio_component"), do: :audio
  defp media_filter_for_target("gallery"), do: :image
  defp media_filter_for_target("grid"), do: :image
  defp media_filter_for_target("component_dialog_video"), do: :video
  defp media_filter_for_target("component_dialog_image"), do: :image
  defp media_filter_for_target("component_dialog_pictures"), do: :image
  defp media_filter_for_target("component_dialog_audio"), do: :audio
  # The featured and OpenGraph images (and an image inserted from the
  # toolbar, which rides the featured target) are pictures: their pickers
  # take images only.
  defp media_filter_for_target("featured_image_uuid"), do: :image
  defp media_filter_for_target("featured_image_override_uuid"), do: :image
  defp media_filter_for_target("og_image_uuid"), do: :image
  defp media_filter_for_target(_target), do: :all

  defp handle_media_selected(socket, file_ids) do
    if socket.assigns.readonly? or socket.assigns.translation_locked? do
      # Every other write path checks this: a pick that lands on a deleted
      # version or under a running translation changes nothing.
      {:noreply, close_media_selector(socket)}
    else
      do_handle_media_selected(socket, file_ids)
    end
  end

  defp do_handle_media_selected(socket, file_ids) do
    kind = media_selection_kind(socket, file_ids)
    {socket, autosave?} = apply_media_selection(socket, kind, file_ids)

    socket = if autosave?, do: schedule_autosave(socket), else: socket

    file_into_group_folder(socket, files_used_by(kind, file_ids))

    {:noreply, socket}
  end

  # The files a selection actually puts into the post: every image of a
  # gallery, the first pick otherwise, nothing for a refused one.

  # A file picked inside the component form is filed when the component is
  # inserted (`submit_component_dialog/1`), not when it is picked.
  defp files_used_by(:component_dialog, _file_ids), do: []
  defp files_used_by(:gallery, _file_ids), do: []
  defp files_used_by(:audio_component, _file_ids), do: []

  defp files_used_by(kind, [file_uuid | _])
       when kind in [:slot, :image_component],
       do: [file_uuid]

  defp files_used_by(_kind, _file_ids), do: []

  # Group (and post) media folders are the host's opt-in (`MediaFolders`);
  # without it this is a config read and nothing else. With it, the filing — a folder
  # lookup and one transaction per file, a gallery's worth — runs in a task
  # so the picker closes at once; a file that can't be filed is logged there
  # and never gets in the way of the edit.
  defp file_into_group_folder(_socket, []), do: :ok

  defp file_into_group_folder(socket, file_uuids) do
    if MediaFolders.filing?(socket.assigns.group_slug) do
      group_slug = socket.assigns.group_slug
      post_uuid = post_uuid(socket.assigns[:post])
      actor_uuid = Shared.actor_uuid_from_socket(socket)
      file = fn -> MediaFolders.file_for_post(group_slug, post_uuid, file_uuids, actor_uuid) end

      start_filing(file)
    end

    :ok
  end

  # A new post has no uuid until its first save; its picks go to the
  # group's folder (adoption moves them down into the post's later).
  defp post_uuid(%{uuid: uuid}) when is_binary(uuid), do: uuid
  defp post_uuid(_post), do: nil

  # Core's task supervisor, as the view counter uses it; a host without one
  # running is an exit (noproc), and the filing then runs in place.
  defp start_filing(file) do
    case Task.Supervisor.start_child(PhoenixKit.TaskSupervisor, file) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.warning("[Publishing] picked media not filed, no task started: #{inspect(reason)}")
    end
  catch
    :exit, _reason -> file.()
  end

  # Which of the five things a Choose click can mean. Named up front so each
  # outcome is its own clause below — the branch order is load-bearing (an
  # in-flight insertion mode wins over the plain slot assignment).
  defp media_selection_kind(socket, file_ids) do
    cond do
      picking_for_dialog?(socket) and file_ids != [] -> :component_dialog
      mode = insertion_mode(socket, file_ids) -> mode
      true -> slot_selection_kind(socket, List.first(file_ids))
    end
  end

  # A body-insertion mode that a toolbar button armed, if one is in flight and
  # the selection can satisfy it. Gallery is the only multi-file one.
  @insertion_modes [
    :inserting_audio,
    :inserting_gallery,
    :inserting_grid,
    :inserting_image_component
  ]

  defp insertion_mode(_socket, []), do: nil

  defp insertion_mode(socket, file_ids) do
    armed = Enum.find(@insertion_modes, &Map.get(socket.assigns, &1, false))
    insertion_mode_for(armed, file_ids)
  end

  defp insertion_mode_for(:inserting_audio, [file | _]) when is_binary(file), do: :audio_component
  defp insertion_mode_for(:inserting_gallery, _file_ids), do: :gallery
  defp insertion_mode_for(:inserting_grid, _file_ids), do: :grid
  # The toolbar's image button: one picture is an <Image>, several a <Grid>.
  defp insertion_mode_for(:inserting_image_component, [_, _ | _]), do: :grid

  defp insertion_mode_for(:inserting_image_component, [file]) when is_binary(file),
    do: :image_component

  defp insertion_mode_for(_armed, _file_ids), do: nil

  defp slot_selection_kind(_socket, nil), do: :nothing

  defp slot_selection_kind(socket, file_uuid) do
    if media_allowed_for_target?(file_uuid, socket.assigns[:media_selector_target]),
      do: :slot,
      else: :wrong_type
  end

  defp apply_media_selection(
         %{assigns: %{component_dialog: %{picking: "pictures"} = dialog}} = socket,
         :component_dialog,
         file_ids
       ) do
    images = Enum.filter(file_ids, &file_of_kind?(&1, "image"))

    socket =
      socket
      |> assign(
        :component_dialog,
        ComponentDialog.append_pictures(
          %{dialog | picking: nil},
          Helpers.gallery_images(images)
        )
      )
      |> close_media_selector()

    if length(images) < length(file_ids),
      do: {put_flash(socket, :error, wrong_media_message("image_component")), false},
      else: {socket, false}
  end

  defp apply_media_selection(socket, :component_dialog, [file_uuid | _]) do
    dialog = socket.assigns.component_dialog
    field = dialog.picking

    if media_allowed_for_target?(file_uuid, socket.assigns[:media_selector_target]) do
      label = file_label(file_uuid)

      {socket
       |> assign(:component_dialog, ComponentDialog.put_media(dialog, field, file_uuid, label))
       |> close_media_selector(), false}
    else
      {socket
       |> assign(:component_dialog, %{dialog | picking: nil})
       |> close_media_selector()
       |> put_flash(:error, wrong_media_message(socket.assigns[:media_selector_target])), false}
    end
  end

  # The audio and gallery buttons pick their files first (a player or a
  # gallery without them is nothing), then open the component's form with
  # the files in it: title and caption, or the helix's size and motion.
  defp apply_media_selection(socket, :audio_component, [file_uuid | _]) do
    dialog =
      "Audio"
      |> ComponentDialog.new(%{"title" => Helpers.media_title(file_uuid)},
        scope: editor_scope(socket)
      )
      |> ComponentDialog.put_media("file_uuid", file_uuid, file_label(file_uuid))

    {socket
     |> close_media_selector()
     |> open_component_dialog(dialog), false}
  end

  defp apply_media_selection(socket, :gallery, file_ids) do
    dialog =
      "Gallery"
      |> ComponentDialog.new(%{}, scope: editor_scope(socket))
      |> ComponentDialog.put_inner("\n" <> Helpers.gallery_images(file_ids) <> "\n")

    {socket
     |> close_media_selector()
     |> open_component_dialog(dialog), false}
  end

  # Several pictures side by side: only the images of the pick, then the
  # grid's form (columns follow the count, up to 4).
  defp apply_media_selection(socket, :grid, file_ids) do
    case Enum.filter(file_ids, &file_of_kind?(&1, "image")) do
      [] ->
        {socket
         |> close_media_selector()
         |> put_flash(:error, wrong_media_message("image_component")), false}

      images ->
        {socket
         |> close_media_selector()
         |> open_component_dialog(grid_dialog(socket, images)), false}
    end
  end

  defp apply_media_selection(socket, :image_component, [file_uuid | _]) do
    if file_of_kind?(file_uuid, "image") do
      # Insert through Leaf's own command (CSP-safe, survives navigation)
      # instead of a bespoke inline-script listener.
      send_update(Leaf,
        id: "content-editor",
        action: :insert_markdown,
        text: Helpers.image_component_markup(file_uuid)
      )

      {socket
       |> close_media_selector()
       |> put_flash(:info, gettext("Image component inserted")), false}
    else
      {socket
       |> close_media_selector()
       |> put_flash(:error, wrong_media_message("image_component")), false}
    end
  end

  # A file of the wrong kind for its slot (`media_allowed_for_target?/2`): a
  # PNG in the audio slot rendered a dead <audio> and an <enclosure
  # type="audio/mpeg"> pointing at an image; a PDF as the featured or social
  # image, a broken picture. Refused, with the kind the slot takes.
  defp apply_media_selection(socket, :wrong_type, _file_ids) do
    message = wrong_media_message(socket.assigns[:media_selector_target])

    {socket
     |> close_media_selector()
     |> put_flash(:error, message), false}
  end

  defp apply_media_selection(socket, :slot, file_ids) do
    target = socket.assigns[:media_selector_target] || "featured_image_uuid"
    new_form = Forms.update_form_with_media(socket.assigns.form, List.first(file_ids), target)

    socket =
      socket
      |> assign(:form, new_form)
      |> assign(:has_pending_changes, true)
      |> close_media_selector()
      |> put_flash(:info, media_slot_flash(target))

    {socket, true}
  end

  defp apply_media_selection(socket, :nothing, _file_ids),
    do: {close_media_selector(socket), false}

  # Closes the picker and forgets what it was opened for. Every insertion
  # mode is reset here: an Audio pick cancelled and followed by a featured
  # image pick used to keep `inserting_audio` armed and insert the image as
  # an `<Audio>` component.
  defp close_media_selector(socket) do
    socket
    |> then(fn socket ->
      case socket.assigns[:component_dialog] do
        %{picking: field} = dialog when not is_nil(field) ->
          assign(socket, :component_dialog, %{dialog | picking: nil})

        _ ->
          socket
      end
    end)
    |> assign(:show_media_selector, false)
    |> assign(:media_selector_target, "featured_image_uuid")
    |> assign(:media_selector_scope, nil)
    |> assign(:inserting_image_component, false)
    |> assign(:inserting_audio, false)
    |> assign(:inserting_gallery, false)
    |> assign(:inserting_grid, false)
    |> assign(:media_selection_mode, :single)
    |> assign(:media_selected_uuids, [])
  end

  defp grid_dialog(socket, images) do
    "Grid"
    |> ComponentDialog.new(%{"columns" => to_string(min(length(images), 4))},
      scope: editor_scope(socket)
    )
    |> ComponentDialog.put_inner("\n" <> Helpers.gallery_images(images) <> "\n")
  end

  # Every dropped picture has arrived: store them all, then insert. Entries
  # still uploading wait for the last one, so a drop of several becomes one
  # grid.
  defp handle_body_image_progress(:body_images, _entry, socket),
    do: {:noreply, take_body_images(socket)}

  defp take_body_images(socket) do
    entries = Enum.reject(socket.assigns.uploads.body_images.entries, & &1.cancelled?)

    if Enum.all?(entries, &(&1.done? or not &1.valid?)) do
      user_uuid = Shared.actor_uuid_from_socket(socket)

      # In the order the files were chosen (an entry's ref counts up), which
      # is the order the grid shows them in.
      results =
        entries
        |> Enum.filter(& &1.done?)
        |> Enum.sort_by(&ref_order/1)
        |> Enum.map(&consume_body_image(socket, &1, user_uuid))

      doc = socket.assigns.body_upload_doc || body_doc(socket)

      socket
      |> assign(:body_upload_doc, nil)
      |> insert_body_images(doc, results)
    else
      socket
    end
  end

  defp consume_body_image(socket, entry, user_uuid) do
    consume_uploaded_entry(socket, entry, fn %{path: path} ->
      {:ok, BodyImages.store_path(path, entry.client_name, user_uuid)}
    end)
  end

  defp ref_order(%{ref: ref}) do
    case Integer.parse(to_string(ref)) do
      {n, ""} -> n
      _ -> 0
    end
  end

  @impl true
  def handle_async({:body_image, _ref}, {:ok, {doc, results}}, socket),
    do: {:noreply, insert_body_images(socket, doc, results)}

  def handle_async({:body_image, _ref}, {:exit, _reason}, socket),
    do: {:noreply, put_flash(socket, :error, gettext("The picture could not be stored."))}

  defp insert_body_images(socket, doc, results) do
    stored = for {:ok, uuid} <- results, do: uuid
    failed = Enum.reject(results, &match?({:ok, _}, &1))

    socket =
      cond do
        stored == [] ->
          socket

        not same_body_doc?(doc, socket) ->
          put_flash(
            socket,
            :warning,
            gettext(
              "The pictures are in the media library, but were not inserted: the text open now is another one."
            )
          )

        not can_insert_into_body?(socket) ->
          put_flash(
            socket,
            :warning,
            gettext(
              "The pictures are in the media library, but were not inserted: this text cannot be edited right now."
            )
          )

        match?([_], stored) ->
          file_into_group_folder(socket, stored)

          send_update(Leaf,
            id: "content-editor",
            action: :insert_markdown,
            text: Helpers.image_component_markup(hd(stored))
          )

          put_flash(socket, :info, gettext("Picture inserted"))

        # The writer is in a form or the picker: opening the grid's form
        # would close it and lose what was typed there.
        socket.assigns.component_dialog != nil or socket.assigns.show_media_selector ->
          dialog = grid_dialog(socket, stored)
          write_component(dialog)
          file_into_group_folder(socket, dialog_files(dialog))
          put_flash(socket, :info, gettext("Picture inserted"))

        true ->
          {socket, _autosave?} = apply_media_selection(socket, :grid, stored)
          socket
      end

    flash_body_image_failures(socket, failed)
  end

  defp flash_body_image_failures(socket, []), do: socket

  defp flash_body_image_failures(socket, [{:error, reason} | _] = failed),
    do: put_flash(socket, :error, body_image_error(reason, length(failed)))

  defp flash_body_image_failures(socket, _failed),
    do: put_flash(socket, :error, gettext("The picture could not be stored."))

  defp body_image_error(:too_large, _n),
    do:
      gettext(
        "The picture is too large to paste (5 MB at most): drop it on the area under the text instead."
      )

  defp body_image_error(:not_an_image, _n),
    do: gettext("That is not a picture the page can show (PNG, JPEG, GIF, WebP or AVIF).")

  defp body_image_error(:no_user, _n), do: gettext("Sign in again to add pictures.")
  defp body_image_error(_reason, _n), do: gettext("The picture could not be stored.")

  # The document a picture belongs to: post, version, language. An unsaved
  # draft has no uuid, so it is identified by its `draft_nonce` instead —
  # two unsaved drafts are never the same document.
  defp body_doc(socket) do
    {post_uuid(socket.assigns[:post]) || socket.assigns[:draft_nonce],
     socket.assigns[:current_version], socket.assigns[:current_language]}
  end

  # A picture is inserted only into the document it was added in. A new post
  # gets its uuid from its first save, which may land while its pictures are
  # still on their way: it is the same document — but only for THE draft that
  # became that uuid (`draft_became_uuid`, set by `adopt_created_post`), never
  # for any other post of the same version and language, and never for another
  # unsaved draft (each new-post mount mints a fresh `draft_nonce`).
  defp same_body_doc?(doc, socket) do
    {current_uuid, current_version, current_language} = body_doc(socket)

    case doc do
      {^current_uuid, ^current_version, ^current_language} ->
        true

      {nonce, ^current_version, ^current_language}
      when is_binary(nonce) and is_binary(current_uuid) ->
        nonce == socket.assigns[:draft_nonce] and
          current_uuid == socket.assigns[:draft_became_uuid]

      _ ->
        false
    end
  end

  defp can_insert_into_body?(socket) do
    not (socket.assigns[:readonly?] == true or socket.assigns[:translation_locked?] == true or
           socket.assigns[:edit_disabled?] == true or
           socket.assigns[:viewing_older_version] == true)
  end

  defp media_slot_flash("og_image_uuid"), do: gettext("OG image selected")

  defp media_slot_flash("featured_image_override_uuid"),
    do: gettext("Featured image selected for this language")

  defp media_slot_flash("audio_uuid"), do: gettext("Audio version selected")
  defp media_slot_flash(_target), do: gettext("Featured image selected")

  # Issue #54: a slug change on a post that has been public moves a live URL,
  # so the writer sees it before saving. The old slug is filed under
  # previous_url_slugs by the save and 301s to the new one.
  # The faces of the other people in one language of this version, on the
  # language line. A click goes to that language; in the language being
  # edited (the same document) they are only shown. With `show_code` the
  # language's code follows the faces (a language the line does not name).
  attr :lang, :string, required: true
  attr :faces, :list, required: true
  attr :current_language, :string, default: nil
  attr :scope, :any, default: nil
  attr :show_code, :boolean, default: false

  defp language_people(assigns) do
    ~H"""
    <span
      :if={@faces != [] and @lang == @current_language}
      id={"language-people-#{@lang}"}
      data-language-editors={@lang}
      class="inline-flex items-center gap-1 py-0.5"
      title={language_people_title(@lang, @faces)}
    >
      <.editor_faces people={@faces} scope={@scope} size="xs" />
      <span :if={@show_code} class="text-xs font-medium text-base-content/60">
        {String.upcase(@lang)}
      </span>
    </span>
    <button
      :if={@faces != [] and @lang != @current_language}
      type="button"
      id={"language-people-#{@lang}"}
      data-language-editors={@lang}
      phx-click={switch_lang_js(@lang, @current_language)}
      class={[
        "inline-flex items-center gap-1 rounded-full py-0.5 hover:bg-base-200 transition-colors",
        if(@show_code, do: "pl-0.5 pr-2", else: "px-0.5")
      ]}
      title={language_people_title(@lang, @faces)}
    >
      <.editor_faces people={@faces} scope={@scope} size="xs" />
      <span :if={@show_code} class="text-xs font-medium text-base-content/60">
        {String.upcase(@lang)}
      </span>
    </button>
    """
  end

  defp language_people_title(lang, faces) do
    gettext("Editing %{language}: %{names}",
      language: String.upcase(lang),
      names: Enum.map_join(faces, ", ", & &1.name)
    )
  end

  attr :post, :map, required: true
  attr :saved, :string, default: nil
  attr :current, :string, default: nil

  defp slug_move_notice(assigns) do
    ~H"""
    <p
      :if={slug_moves?(@post, @saved, @current)}
      id={"slug-move-notice-#{@post[:language]}"}
      class="text-xs text-warning mt-1 flex items-start gap-1"
    >
      <.icon name="hero-exclamation-triangle" class="w-3 h-3 mt-0.5 shrink-0" />
      {gettext(
        "This post has been published: saving moves its URL from %{old} to %{new}. The old URL will redirect to the new one.",
        old: @saved,
        new: @current
      )}
    </p>
    """
  end

  defp slug_moves?(post, saved, current),
    do:
      saved not in [nil, ""] and current not in [nil, ""] and saved != current and
        Forms.ever_public?(post)

  # What a save writes for the translation's url_slug: the typed value, or for
  # an empty field the slug of its own title (`restore_default_url_slug`).
  defp translation_url_slug_after_save(form),
    do:
      if(form["url_slug"] in [nil, ""],
        do: Forms.default_translation_url_slug(form["title"], form["slug"]),
        else: form["url_slug"]
      )

  # The settings drawer's sections (core's accordion), flat, divided by the
  # drawer's rules.
  defp drawer_accordion_class,
    do:
      "!border-0 !bg-transparent !shadow-none !rounded-none [&>.collapse-content]:px-0 " <>
        "[&>.collapse-content]:pb-4"

  defp drawer_accordion_title_class,
    do: "ps-0 pe-8 py-3 min-h-0 after:!end-1 text-sm font-semibold"

  # The one label style of the settings drawer.
  attr :for, :string, default: nil
  attr :class, :string, default: nil
  attr :inline, :boolean, default: false
  slot :inner_block, required: true

  defp side_label(assigns) do
    ~H"""
    <label
      for={@for}
      class={[
        "block text-xs font-semibold uppercase tracking-wide text-base-content/60",
        # A label sharing a row with a control (Custom fields + Add) has no
        # bottom margin, or it would sit above the control's centre: a class
        # can't take it away, since `mb-1.5` comes after `mb-0` in the CSS.
        not @inline && "mb-1.5",
        @class
      ]}
    >
      {render_slot(@inner_block)}
    </label>
    """
  end

  # The one hint style of the settings drawer.
  attr :rest, :global
  slot :inner_block, required: true

  defp side_hint(assigns) do
    ~H"""
    <p class="mt-1 text-xs text-base-content/60" {@rest}>{render_slot(@inner_block)}</p>
    """
  end

  # A version-level switch of the settings drawer: the checkbox with its
  # label beside it and the hint under the label text. The hidden "false"
  # is disabled in lockstep with the checkbox: a disabled checkbox is
  # left out of the form's serialization while an enabled hidden input is
  # not, so a change to any still-enabled field of the drawer's form (while
  # viewing an older version) would submit false and clobber the stored
  # flag.
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :checked, :boolean, required: true
  attr :disabled, :boolean, default: false
  attr :label, :string, required: true
  attr :hint, :string, default: nil

  defp side_check(assigns) do
    ~H"""
    <div>
      <label for={@id} class="flex items-start gap-2 cursor-pointer">
        <input type="hidden" name={@name} value="false" disabled={@disabled} />
        <input
          type="checkbox"
          id={@id}
          name={@name}
          value="true"
          checked={@checked}
          disabled={@disabled}
          class="checkbox checkbox-primary checkbox-sm mt-px shrink-0"
        />
        <span class="text-sm font-medium text-base-content leading-5">{@label}</span>
      </label>
      <p :if={@hint} class="mt-0.5 pl-7 text-xs text-base-content/60">{@hint}</p>
    </div>
    """
  end

  # More than one enabled language (`Publishing.enabled_language_codes/0`
  # answers the content language alone while the Languages module is off).
  defp multilingual?(assigns), do: length(assigns[:all_enabled_languages] || []) > 1

  # "Changed by X": another editor saved this field while it was changed or
  # focused here, so this editor kept its own value (`Collaborative`).
  attr :hints, :map, required: true
  attr :field, :string, required: true

  defp field_hint(assigns) do
    ~H"""
    <p
      :if={Map.has_key?(@hints, @field)}
      class="mt-1 inline-flex items-center gap-1 text-xs text-info"
      data-field-hint={@field}
    >
      <.icon name="hero-arrow-path" class="w-3 h-3" />
      {gettext("%{name} changed this too — your value is kept and will be saved.",
        name: Map.fetch!(@hints, @field)
      )}
    </p>
    """
  end

  # ============================================================================
  # Render-time values
  # ============================================================================

  # Values the template derives from several assigns. They are computed here
  # and read as `@…`, never as template variables or helpers handed
  # `assigns`: either one switches off LiveView's change tracking for
  # everything it touches, and in a live document every keystroke (each one
  # changes `@leaf_collab`) re-rendered and re-sent the whole page — the
  # toolbar, the metadata form, every Leaf attribute — to every editor.
  # `remember_render_assigns/1` (an `:after_render` hook) keeps the values on
  # the socket, so the next render marks only a value that changed.
  defp put_render_assigns(assigns) do
    Enum.reduce(render_assigns(assigns), assigns, fn {key, value}, acc ->
      assign(acc, key, value)
    end)
  end

  defp remember_render_assigns(socket),
    do: assign(socket, render_assigns(socket.assigns))

  @doc false
  @spec render_assigns(map()) :: map()
  def render_assigns(assigns) do
    edit_disabled? = assigns[:readonly?] == true or assigns[:translation_locked?] == true
    leaf_collab = assigns[:leaf_collab]
    {leaf_content, pin} = leaf_content(assigns, leaf_collab)
    caret_focus = Collaborative.caret_focus(assigns)
    others = Collaborative.others(Map.put(assigns, :caret_focus, caret_focus))

    assigns
    |> language_line(others)
    |> Map.merge(%{
      edit_disabled?: edit_disabled?,
      save_disabled?: edit_disabled? or assigns[:is_autosaving] == true,
      collab_others: others,
      # Kept for the next render (`Collaborative.caret_focus/1`).
      caret_focus: caret_focus,
      # One enabled language (or the Languages module off): nothing to
      # translate to, so the language-only controls and texts go.
      multilingual?: multilingual?(assigns),
      body_pending?: Collaborative.body_pending?(assigns),
      leaf_conflict?: is_map(leaf_collab) and leaf_collab.conflict == true,
      leaf_collaboration: leaf_collab && leaf_collab.collaboration,
      leaf_content: leaf_content,
      leaf_content_pin: pin,
      leaf_deny: Collaborative.deny(assigns),
      leaf_mode: Collaborative.editor_mode(assigns[:editor_mode], assigns),
      leaf_protect_navigation?: not Collaborative.live?(assigns),
      ai_translate_disabled?: ai_translate_disabled?(assigns),
      status_view: Status.view(assigns),
      # Escape on the open drawer (`escape_settings_js/1`): it reads which
      # dialogs are open, so it is derived here, not in the template.
      settings_escape_js: escape_settings_js(assigns),
      glance_path: glance_path(assigns),
      # Nothing to show when the post is shared: no featured image and no
      # OpenGraph image (the gear's dot).
      settings_attention?: share_image_missing?(assigns[:form]),
      time_zone_label: Status.time_zone_label(),
      # Clear translation: a language other than the primary that has a row.
      clear_translation?: clear_translation?(assigns),
      full_public_url: PublicUrl.absolute(assigns[:public_url], assigns[:endpoint_url])
    })
  end

  defp share_image_missing?(%{} = form),
    do:
      form["featured_image_uuid"] in [nil, ""] and
        form["featured_image_override_uuid"] in [nil, ""] and
        form["og_image_uuid"] in [nil, ""]

  defp share_image_missing?(_form), do: false

  # The public address shown under the title: the post's link while it is
  # published (`PublicUrl`: none when public pages are off or a host hook
  # answers none), else where it will be — a preview from the public
  # builders, like the translation slug's, no query.
  defp glance_path(%{post: %{} = post} = assigns) do
    cond do
      is_binary(assigns[:public_url]) and assigns[:public_url] != "" -> assigns[:public_url]
      Constants.published?((assigns[:form] || %{})["status"]) -> nil
      true -> future_path(post, assigns)
    end
  end

  defp glance_path(_assigns), do: nil

  defp future_path(post, assigns) do
    language = assigns[:current_language]
    group_slug = assigns[:group_slug]

    if is_binary(language) and is_binary(group_slug),
      do: future_path(assigns[:group_mode], post, assigns, language, group_slug),
      else: nil
  end

  defp future_path("slug", _post, assigns, language, group_slug) do
    form = assigns[:form] || %{}

    slug =
      if assigns[:is_primary_language] != false,
        do: form["slug"],
        else: translation_url_slug_after_save(form)

    if slug in [nil, ""],
      do: nil,
      else: PublishingHTML.group_listing_path(language, group_slug) <> "/" <> slug
  end

  defp future_path(_mode, %{date: %Date{} = date} = post, _assigns, language, group_slug) do
    PublishingHTML.build_public_path_with_time(
      language,
      group_slug,
      Date.to_iso8601(date),
      Calendar.strftime(post[:time] || ~T[00:00:00], "%H:%M")
    )
  end

  defp future_path(_mode, _post, _assigns, _language, _group_slug), do: nil

  defp clear_translation?(%{is_primary_language: false, post: %{} = post} = assigns),
    do: assigns[:current_language] in (post[:available_languages] || [])

  defp clear_translation?(_assigns), do: false

  # The language line above the title: the post's languages and, beside
  # them, the other people in this version. On a core whose language
  # switcher has the `:item_extra` slot each face sits right after the
  # language that person is in (`@language_faces_on_line?`, read in the
  # slot from `@language_faces`, matched case-insensitively); a language
  # the line does not show, and every other language on an older core or
  # on a line of one language (core's switcher hides it), gets a face
  # button after the line (`@languages_elsewhere`, `[{code, faces}]`), or
  # in the toolbar when there is no line.
  defp language_line(assigns, others) do
    enabled = assigns[:all_enabled_languages] || []
    post = assigns[:post]
    current = assigns[:current_language]

    line? =
      is_map(post) and
        (length(enabled) > 1 or assigns[:current_language_enabled] == false or
           assigns[:current_language_known] == false)

    languages = if line?, do: build_editor_languages(post, enabled, current), else: []
    # Core's switcher hides a lone language, and its slot with it.
    on_line? = line? and length(languages) > 1 and PostEditors.language_slot?()
    codes = if on_line?, do: Enum.map(languages, & &1.code), else: []
    shown = [current | codes]

    %{
      language_line?: line?,
      editor_languages: languages,
      language_faces_on_line?: on_line?,
      # The faces beside each language of the line, by the line's own code
      # (a presence's code may differ in case).
      language_faces:
        Map.new(codes, fn code ->
          {code,
           others.languages
           |> Enum.filter(fn {lang, _} -> Collaborative.same_language?(lang, code) end)
           |> Enum.flat_map(fn {_lang, faces} -> faces end)}
        end),
      languages_elsewhere:
        others.languages
        |> Enum.reject(fn {lang, _} ->
          Enum.any?(shown, &Collaborative.same_language?(lang, &1))
        end)
        |> Enum.sort_by(fn {lang, _} -> lang end)
    }
  end

  # The text handed to Leaf's `content`. Leaf reads it once, when the
  # surface mounts; a value that changes afterwards is taken as a new
  # document. In a live document the room's text changes with every
  # keystroke, so it is pinned to the session it was joined with: a new
  # join (a switch, a reconnect) passes the room's text again, and the
  # text is otherwise replaced through `send_update` (`Leaf.Collab`,
  # `Helpers.set_editor_content/2`), never through this attribute.
  defp leaf_content(assigns, %{session_id: session, content: content}) do
    case assigns[:leaf_content_pin] do
      {^session, pinned} -> {pinned, {session, pinned}}
      _ -> {content, {session, content}}
    end
  end

  defp leaf_content(assigns, _leaf_collab), do: {assigns[:content], nil}

  @impl true
  def render(assigns) do
    assigns = put_render_assigns(assigns)

    ~H"""

    <div class="w-full px-4 py-4 space-y-4">
    <%!-- One toolbar row under the page header: versions and their actions on
          the left; who else is here, the save state and the page actions on
          the right. The header breadcrumb already leads back to the group. --%>
    <div class="flex flex-wrap items-center gap-x-3 gap-y-2" id="editor-toolbar">
      <div :if={!@is_new_post && @post} class="flex items-center gap-1 flex-wrap">
        <%= if length(@available_versions) > 1 do %>
          <.publishing_version_switcher
            versions={@available_versions}
            version_statuses={@version_statuses}
            version_dates={@version_dates}
            current_version={@current_version}
            on_click="switch_version"
            size={:sm}
            faces={@collab_others.versions}
            scope={@phoenix_kit_current_scope}
          />
        <% else %>
          <span class="inline-flex items-center gap-1 px-2 text-sm font-semibold text-base-content/70">
            v{@current_version}
          </span>
        <% end %>
        <span class="w-px h-4 bg-base-content/15 mx-1" aria-hidden="true"></span>
        <.button
          type="button"
          variant="ghost"
          size="xs"
          class={["gap-1", @edit_disabled? && "btn-disabled opacity-60"]}
          phx-click="open_new_version_modal"
          disabled={@edit_disabled?}
        >
          <.icon name="hero-plus" class="w-3 h-3" />
          {gettext("New Version")}
        </.button>
        <.button
          :if={@ai_enabled and @multilingual?}
          type="button"
          variant="ghost"
          size="xs"
          class="gap-1"
          phx-click="toggle_ai_translation"
        >
          <.icon name="hero-language" class="w-3 h-3" />
          {gettext("AI Translate")}
        </.button>
      </div>

      <div class="ms-auto flex flex-wrap items-center justify-end gap-2">
        <%!-- The other people in this very document: their carets are in the
              text, their faces here. --%>
        <span
          :if={@collab_others.document != [] or @collab_others.document_away != []}
          class="inline-flex items-center gap-1.5 text-xs text-base-content/60"
          id="editor-document-people"
        >
          <.editor_faces people={@collab_others.document} scope={@phoenix_kit_current_scope} size="xs" />
          <%!-- Away: their editor lost the focus (another tab or field); their
                carets stay in the text, dimmed, for a while. --%>
          <.editor_faces
            people={@collab_others.document_away}
            scope={@phoenix_kit_current_scope}
            size="xs"
            class="opacity-50 grayscale"
            label={away_label(@collab_others.document_away)}
            id="editor-document-people-away"
          />
          <span class="hidden sm:inline">{gettext("also editing")}</span>
        </span>
        <%!-- Without a language line (one language enabled), whoever is in
              another language of this version shows here, with its code. --%>
        <span
          :if={not @language_line? and @languages_elsewhere != []}
          class="inline-flex items-center gap-1"
          id="editor-languages-elsewhere"
        >
          <.language_people
            :for={{lang, faces} <- @languages_elsewhere}
            lang={lang}
            faces={faces}
            current_language={@current_language}
            scope={@phoenix_kit_current_scope}
            show_code
          />
        </span>
        <%!-- Save-state text is deliberately quiet: it flips on every
              keystroke (unsaved) and every debounce settle (saved), so a
              filled badge here flashes constantly while typing. Only the
              blocked state keeps a loud badge — it carries a reason the
              writer must act on. --%>
        <%!-- With the connection lost LiveView marks the page `phx-client-error`:
              the save state below would then still read "Saved" next to text
              the server doesn't have yet, so it gives way to an honest offline
              note (CSS only, no round trip, so it shows while disconnected). Leaf
              sends what was typed once the connection is back. --%>
        <span
          id="editor-offline-status"
          role="status"
          class="hidden in-[.phx-client-error]:inline-flex items-center gap-1.5 text-xs text-warning"
        >
          <.icon name="hero-signal-slash" class="w-3.5 h-3.5 shrink-0" />
          {gettext("Offline – your changes will be sent when you reconnect")}
        </span>
        <span class="contents in-[.phx-client-error]:hidden">
          <%= cond do %>
            <% @flush_slow? -> %>
              <span class="inline-flex items-center gap-1.5 text-xs text-base-content/50">
                <span class="loading loading-spinner loading-xs"></span>
                {gettext("Collecting your edits…")}
              </span>
            <% @leaf_conflict? -> %>
              <span class="badge badge-error badge-sm h-auto gap-1">
                <.icon name="hero-exclamation-triangle" class="w-3 h-3" />
                {gettext("Text not saved")}
              </span>
            <% @is_autosaving -> %>
              <span class="inline-flex items-center gap-1.5 text-xs text-base-content/50">
                <span class="loading loading-spinner loading-xs"></span>
                {gettext("Saving...")}
              </span>
            <% @autosave_blocked -> %>
              <span class="badge badge-error badge-sm h-auto gap-1">
                <.icon name="hero-exclamation-triangle" class="w-3 h-3" />
                {@autosave_blocked}
              </span>
            <% @has_pending_changes -> %>
              <.status_dot
                variant={:warning}
                size={:xs}
                label={gettext("Unsaved changes")}
                class="text-base-content/50"
              />
            <% @body_pending? -> %>
              <span class="inline-flex items-center gap-1.5 text-xs text-base-content/50">
                <span class="loading loading-spinner loading-xs"></span>
                {gettext("Saving...")}
              </span>
            <% @is_new_post -> %>
              <span class="text-xs text-base-content/50">{gettext("New")}</span>
            <% true -> %>
              <span class="inline-flex items-center gap-1.5 text-xs text-base-content/50">
                <.icon name="hero-check" class="w-3 h-3 text-success/70" />
                {gettext("Saved")}
              </span>
          <% end %>
        </span>
        <.button
          type="button"
          phx-click="save"
          phx-disable-with={gettext("Saving…")}
          variant="primary"
          size="xs"
          class={[
            "shadow-none gap-1",
            # Offline a click would go nowhere: LiveView drops pushes while
            # disconnected.
            "in-[.phx-client-error]:pointer-events-none in-[.phx-client-error]:opacity-50",
            @save_disabled? && "btn-disabled pointer-events-none opacity-60"
          ]}
          disabled={@save_disabled?}
        >
          <span class="hidden phx-click-loading:inline-flex items-center gap-1">
            <span class="loading loading-spinner loading-xs"></span>
            {gettext("Saving...")}
          </span>
          <span class="inline-flex items-center gap-1 phx-click-loading:hidden">
            <.icon name="hero-arrow-down-tray" class="w-3.5 h-3.5" /> {gettext("Save now")}
          </span>
        </.button>
        <%= unless @is_new_post do %>
          <%!-- Preview SAVES before it navigates, so the gap between click
                and anything happening is a database write, not a repaint.
                Unmarked, a writer with a slow connection clicks it twice. --%>
          <.button
            type="button"
            variant="outline"
            size="xs"
            class="shadow-none [&.phx-click-loading]:pointer-events-none"
            phx-click="preview"
          >
            <.icon name="hero-eye" class="w-3.5 h-3.5 sm:mr-1 [.phx-click-loading_&]:hidden" />
            <span class="hidden loading loading-spinner loading-xs sm:mr-1 [.phx-click-loading_&]:inline-block">
            </span>
            <span class="hidden sm:inline">{gettext("Preview")}</span>
          </.button>
        <% end %>
        <%= if Constants.published?(@form["status"]) && @public_url do %>
          <.button
            href={if @has_pending_changes, do: "#", else: @public_url}
            target="_blank"
            variant="outline"
            size="xs"
            class={[
              "shadow-none",
              @has_pending_changes && "btn-disabled pointer-events-none opacity-60"
            ]}
            aria-disabled={@has_pending_changes}
            tabindex={if @has_pending_changes, do: "-1", else: "0"}
            title={
              if(@has_pending_changes,
                do: gettext("Save the post before viewing the public page"),
                else: gettext("View this post on the public site")
              )
            }
          >
            <.icon name="hero-globe-alt" class="w-3.5 h-3.5 sm:me-1" />
            <span class="hidden sm:inline">{gettext("View Public")}</span>
          </.button>
        <% end %>
        <%!-- The settings drawer's gear, at the right end of the bar (icon
              only on a phone). A dot when something worth a look is missing. --%>
        <%!-- Two copies, one per screen size: below xl the drawer is a
              full-screen sheet that a remembered "open" doesn't show, so
              the phone gear opens the sheet instead of toggling that. --%>
        <.button
          :for={
            {id, event, shown, open?} <- [
              {"settings-toggle", "toggle_settings", "hidden xl:inline-flex", @settings_open?},
              {"settings-toggle-sheet", "toggle_settings_sheet", "xl:hidden", @settings_sheet?}
            ]
          }
          :if={@post}
          type="button"
          id={id}
          variant={if open?, do: "primary", else: "outline"}
          size="xs"
          class={["shadow-none relative gap-1", shown]}
          phx-click={JS.push(event) |> drawer_js(if open?, do: :close, else: :open)}
          aria-controls="editor-settings"
          aria-expanded={to_string(open?)}
          title={gettext("Settings")}
        >
          <.icon name="hero-cog-6-tooth" class="w-3.5 h-3.5" />
          <span class="hidden sm:inline">{gettext("Settings")}</span>
          <span
            :if={@settings_attention?}
            id={if id == "settings-toggle", do: "settings-attention-dot", else: nil}
            class="absolute -top-1 -end-1 size-2 rounded-full bg-warning ring-2 ring-base-100"
            aria-hidden="true"
          >
          </span>
        </.button>
      </div>
    </div>


    <%!-- The body was changed outside this live document (an import, the
          API, another database client) and the room's write was refused, so
          nothing is overwritten. Somebody decides which text stays. --%>
    <div
      :if={@leaf_conflict?}
      class="alert alert-warning shadow-sm"
      id="collab-conflict"
    >
      <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
      <div class="flex-1">
        <span class="font-medium">{gettext("The text changed somewhere else.")}</span>
        <span>
          {gettext(
            "What is on screen has not been saved over it, and is kept below either way. Load the saved text, or keep this one and save it over the other copy."
          )}
        </span>
      </div>
      <div class="flex gap-2">
        <.button type="button" size="sm" variant="outline" phx-click="collab_load_saved">
          {gettext("Load saved text")}
        </.button>
        <.button type="button" size="sm" variant="warning" phx-click="collab_keep_mine">
          {gettext("Keep this text")}
        </.button>
      </div>
    </div>

    <%!-- Not live: this editor's save was refused (somebody else saved the
          text meanwhile) and its text could not be kept as a copy, so it
          is still on screen only. --%>
    <div :if={@body_unkept} class="alert alert-error shadow-sm" id="body-unkept">
      <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
      <div class="flex-1">
        <span class="font-medium">
          {gettext("Someone else saved this text meanwhile, and your text could not be kept.")}
        </span>
        <span>
          {gettext("It is still on screen: copy it out, or retry keeping it.")}
        </span>
      </div>
      <.button type="button" size="sm" variant="outline" phx-click="body_retry_keep">
        {gettext("Retry")}
      </.button>
    </div>

    <%!-- Text a write could not save (the row had changed elsewhere),
          kept on the row so it is never lost (`Posts.live_stash/3`). --%>
    <%!-- One line until opened: the kept copies would otherwise push the
          editor down the page. The reader's open/closed choice survives
          re-renders (`open` is the browser's, not the server's). --%>
    <details
      :if={@live_stash != []}
      class="group/stash rounded-box border border-info/40 bg-info/10 px-4 py-3"
      id="collab-stash"
      phx-mounted={JS.ignore_attributes(["open"])}
    >
      <summary class="flex items-center gap-2 text-sm cursor-pointer list-none [&::-webkit-details-marker]:hidden">
        <.icon name="hero-archive-box" class="w-5 h-5 text-info shrink-0" />
        <span class="font-medium flex-1">
          {ngettext(
            "Text that could not be saved has been kept.",
            "%{count} texts that could not be saved have been kept.",
            length(@live_stash)
          )}
        </span>
        <span class="text-xs text-base-content/60 group-open/stash:hidden">{gettext("Show")}</span>
        <span class="text-xs text-base-content/60 hidden group-open/stash:inline">{gettext("Hide")}</span>
        <.icon
          name="hero-chevron-down"
          class="w-4 h-4 text-base-content/60 transition-transform group-open/stash:rotate-180"
        />
      </summary>
      <div class="space-y-3 mt-3">
      <%!-- One block per copy, newest first, closed with a preview line
            (opening one stays the reader's choice); a daisyUI `alert`
            would lay these out as columns from sm up. --%>
      <details
        :for={{entry, index} <- Enum.with_index(@live_stash)}
        class="rounded-box bg-base-100 border border-base-300"
        data-kept-copy={index}
      >
        <summary class="cursor-pointer list-item px-3 py-2 text-sm">
          <span class="font-medium">{gettext("Kept text")}</span>
          <span :if={entry.at} class="text-base-content/60">
            ({stash_time(entry.at)})
          </span>
          <span class="block truncate text-xs text-base-content/60 mt-0.5">
            {String.slice(entry.content || "", 0, 140)}
          </span>
        </summary>
        <div class="px-3 pb-3">
          <textarea
            readonly
            class="textarea textarea-bordered w-full font-mono text-xs"
            rows="6"
            aria-label={gettext("Kept text")}
          >{entry.content}</textarea>
          <div class="flex flex-wrap gap-2 mt-2">
            <.button
              type="button"
              size="sm"
              variant="outline"
              phx-click="collab_restore_stash"
              phx-value-index={index}
              phx-value-digest={entry.digest}
              data-confirm={gettext("Replace the document's text with this kept text, for everyone?")}
            >
              {gettext("Use this text")}
            </.button>
            <.button
              type="button"
              size="sm"
              variant="ghost"
              phx-click="collab_discard_stash"
              phx-value-index={index}
              phx-value-digest={entry.digest}
              data-confirm={gettext("Discard this kept text? It can't be recovered afterwards.")}
            >
              {gettext("Discard")}
            </.button>
          </div>
        </div>
      </details>
      </div>
    </details>

    <%!-- A version deleted under the editor: nothing left to save into. --%>
    <div :if={@readonly?} class="alert alert-warning shadow-sm">
      <.icon name="hero-lock-closed" class="w-5 h-5" />
      <span>{gettext("This version no longer exists, so it can't be edited.")}</span>
    </div>

    <%!-- Warning for disabled or unknown language --%>
    <%= if not @current_language_enabled or not @current_language_known do %>
      <div class="alert alert-warning shadow-sm">
        <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
        <div>
          <%= if not @current_language_known do %>
            <span class="font-medium">{gettext("Unknown language:")}</span>
            <span>
              {gettext(
                "This language (%{code}) doesn't match a recognized language code. The publishing status will still be respected.",
                code: @current_language
              )}
            </span>
          <% else %>
            <span class="font-medium">{gettext("Disabled language:")}</span>
            <span>
              {gettext(
                "This language (%{code}) is no longer enabled in the Languages module. The publishing status will still be respected for legacy content.",
                code: @current_language
              )}
            </span>
          <% end %>
        </div>
      </div>
    <% end %>

    <%!-- Translation in progress lock banner --%>
    <%= if @translation_locked? do %>
      <div class="alert shadow-sm border border-primary/30 bg-primary/5">
        <span class="loading loading-spinner loading-sm text-primary"></span>
        <div>
          <span class="font-medium">{gettext("Translation in progress")}</span>
          <span class="text-sm text-base-content/70">
            {gettext(
              "Editing is paused while AI translates this content. It will unlock automatically when finished."
            )}
          </span>
        </div>
      </div>
    <% end %>

    <%!-- AI Translation Modal --%>
    <%= if @ai_enabled and @multilingual? and not @is_new_post do %>
      <.modal
        id="ai-translation-modal"
        show={@show_ai_translation}
        on_close="toggle_ai_translation"
        max_width="lg"
      >
        <:title>
          <.icon name="hero-language" class="w-5 h-5 text-primary" />
          {gettext("AI Translation")}
        </:title>
        <div class="space-y-4">
            <p class="text-sm text-base-content/70">
              <%= if @current_language == @default_language do %>
                {gettext(
                  "Automatically translate this post to other languages using AI. Each translation runs as a background job — you can keep editing while it finishes, or safely leave this page."
                )}
              <% else %>
                {gettext(
                  "Translate the %{source} post to %{target} using AI. It runs as a background job — you can keep editing while it finishes, or safely leave this page.",
                  source: @default_language_name,
                  target: @current_language_name
                )}
              <% end %>
            </p>

            <%!-- Endpoint Selection --%>
            <div class="space-y-1">
              <form id="ai-endpoint-form" phx-change="select_ai_endpoint">
                <.select
                  name="endpoint_uuid"
                  value={@ai_selected_endpoint_uuid}
                  options={ai_select_options(@ai_endpoints)}
                  prompt={gettext("Select an endpoint...")}
                  aria-label={gettext("Select an endpoint...")}
                  class="select-sm"
                />
              </form>
              <.link
                navigate={PhoenixKit.Utils.Routes.path("/admin/ai/endpoints")}
                class="text-xs link link-primary"
              >
                {gettext("Manage Endpoints")}
              </.link>
              <p class="flex items-start gap-1 text-xs text-base-content/60">
                <.icon name="hero-information-circle" class="w-3.5 h-3.5 shrink-0 mt-px" />
                <span>
                  {gettext(
                    "Reasoning (\"thinking\") models are slower and may return unstructured output — a standard model is recommended for translation."
                  )}
                </span>
              </p>
            </div>

            <%!-- Prompt Selection --%>
            <div class="space-y-1">
              <form id="ai-prompt-form" phx-change="select_ai_prompt">
                <.select
                  name="prompt_uuid"
                  value={@ai_selected_prompt_uuid}
                  options={ai_select_options(@ai_prompts)}
                  prompt={gettext("Select a prompt...")}
                  aria-label={gettext("Select a prompt...")}
                  class="select-sm"
                />
              </form>
              <div class="flex items-center gap-2">
                <.link
                  navigate={PhoenixKit.Utils.Routes.path("/admin/ai/prompts")}
                  class="text-xs link link-primary"
                >
                  {gettext("Manage Prompts")}
                </.link>
                <%= unless @ai_default_prompt_exists do %>
                  <.button
                    type="button"
                    variant="outline"
                    size="xs"
                    class="gap-1 [&.phx-click-loading]:pointer-events-none"
                    phx-click="generate_default_translation_prompt"
                    disabled={@edit_disabled?}
                  >
                    <.icon name="hero-sparkles" class="w-3 h-3 [.phx-click-loading_&]:hidden" />
                    <span class="hidden loading loading-spinner loading-xs [.phx-click-loading_&]:inline-block">
                    </span>
                    {gettext("Generate Default Prompt")}
                  </.button>
                <% end %>
                <%= if @ai_default_prompt_exists and @ai_default_prompt_stale do %>
                  <.button
                    type="button"
                    variant="outline"
                    size="xs"
                    class="btn-warning gap-1 [&.phx-click-loading]:pointer-events-none"
                    phx-click="regenerate_default_translation_prompt"
                    disabled={@edit_disabled?}
                    title={gettext("This prompt predates the current format and may mistranslate. Click to update it.")}
                  >
                    <.icon name="hero-arrow-path" class="w-3 h-3 [.phx-click-loading_&]:hidden" />
                    <span class="hidden loading loading-spinner loading-xs [.phx-click-loading_&]:inline-block">
                    </span>
                    {gettext("Regenerate Default Prompt")}
                  </.button>
                <% end %>
              </div>
            </div>

            <%!-- Translation Status --%>
            <%= if @ai_translation_status in [:enqueued, :in_progress, :completed] do %>
              <div class="space-y-2">
                <div class="flex items-center justify-between text-sm">
                  <span class="text-base-content/70 flex items-center gap-2">
                    <%= if @ai_translation_status == :completed do %>
                      <.icon name="hero-check-circle" class="w-4 h-4 text-success" />
                      {gettext("Complete")}
                    <% else %>
                      <span class="loading loading-spinner loading-xs"></span>
                      <%= if @ai_translation_languages != [] do %>
                        {gettext("Translating to %{languages}...",
                          languages: format_language_list(@ai_translation_languages)
                        )}
                      <% else %>
                        {gettext("Translating...")}
                      <% end %>
                    <% end %>
                  </span>
                  <span class="font-medium">
                    <%= if @ai_translation_total && @ai_translation_total > 0 do %>
                      {@ai_translation_progress || 0} / {@ai_translation_total}
                    <% else %>
                      {gettext("Starting...")}
                    <% end %>
                  </span>
                </div>
                <%= if @ai_translation_total && @ai_translation_total > 0 do %>
                  <progress
                    class={[
                      "progress w-full",
                      @ai_translation_status == :completed && "progress-success",
                      @ai_translation_status != :completed && "progress-primary"
                    ]}
                    value={@ai_translation_progress || 0}
                    max={@ai_translation_total}
                  >
                  </progress>
                <% else %>
                  <progress class="progress progress-primary w-full"></progress>
                <% end %>
              </div>
            <% end %>

            <%!-- Action Buttons --%>
            <div class="flex flex-wrap gap-3">
              <%= if @current_language == @default_language do %>
                <.button
                  type="button"
                  variant="primary"
                  size="sm"
                  class={@ai_translate_disabled? && "btn-disabled"}
                  phx-click="translate_to_all_languages"
                  phx-disable-with={gettext("Enqueueing…")}
                  disabled={
                    @edit_disabled? or
                      @ai_selected_endpoint_uuid == nil or
                      @ai_selected_prompt_uuid == nil or
                      @ai_translation_status in [:enqueued, :in_progress]
                  }
                >
                  <.icon name="hero-language" class="w-4 h-4" />
                  {gettext("Translate to All Languages")}
                </.button>

                <.button
                  type="button"
                  variant="outline"
                  size="sm"
                  class={@ai_translate_disabled? && "btn-disabled"}
                  phx-click="translate_missing_languages"
                  phx-disable-with={gettext("Enqueueing…")}
                  disabled={
                    @edit_disabled? or
                      @ai_selected_endpoint_uuid == nil or
                      @ai_selected_prompt_uuid == nil or
                      @ai_translation_status in [:enqueued, :in_progress]
                  }
                >
                  <.icon name="hero-plus" class="w-4 h-4" />
                  {gettext("Translate Missing Only")}
                </.button>
              <% else %>
                <.button
                  type="button"
                  variant="primary"
                  size="sm"
                  class={@ai_translate_disabled? && "btn-disabled"}
                  phx-click="translate_to_this_language"
                  phx-disable-with={gettext("Translating…")}
                  disabled={
                    @edit_disabled? or
                      @ai_selected_endpoint_uuid == nil or
                      @ai_selected_prompt_uuid == nil or
                      @ai_translation_status in [:enqueued, :in_progress]
                  }
                >
                  <.icon name="hero-language" class="w-4 h-4" />
                  {gettext("Translate to This Language")}
                </.button>
              <% end %>
            </div>

            <%!-- Info --%>
            <div class="text-xs text-base-content/50 space-y-1">
              <%= if @current_language == @default_language do %>
                <p>
                  <.icon name="hero-information-circle" class="w-3 h-3 inline" />
                  {gettext(
                    "\"Translate to All\" will create or overwrite translations for all enabled languages."
                  )}
                </p>
                <p>
                  <.icon name="hero-information-circle" class="w-3 h-3 inline" />
                  {gettext(
                    "\"Translate Missing\" will only create translations for languages that don't have one yet."
                  )}
                </p>
              <% else %>
                <p>
                  <.icon name="hero-information-circle" class="w-3 h-3 inline" />
                  {gettext(
                    "This will translate the %{source} content to %{target}, overwriting any existing content.",
                    source: @default_language_name,
                    target: @current_language_name
                  )}
                </p>
              <% end %>
            </div>
        </div>
      </.modal>
    <% end %>

    <%!-- Skeleton placeholders for language switching.
         NOT hidden by default — the fields div hides them on mount via phx-mounted.
         IDs include @current_language so morphdom treats them as new elements,
         ensuring a fresh visible skeleton appears during each language switch.
         Uses bg-base-content/10 instead of DaisyUI skeleton class because
         the skeleton class depends on --color-base-300 which resolves to white
         in some PhoenixKit themes. --%>
    <div
      id={"editor-skeletons-#{@current_language}"}
      data-translatable="skeletons"
      class={["@container", !@editor_loading && "hidden"]}
    >
      <div class="flex flex-col @4xl:flex-row gap-6 animate-pulse">
        <div class="flex-1 space-y-4 p-6">
          <div class="bg-base-200 h-12 w-full rounded-lg"></div>
          <div class="flex items-center justify-between">
            <div class="bg-base-200 h-6 w-32 rounded"></div>
            <div class="bg-base-200 h-6 w-24 rounded"></div>
          </div>
          <div class="bg-base-200 h-[max(24rem,calc(100dvh-24rem))] w-full rounded-lg"></div>
        </div>
        <div class="@4xl:w-80 space-y-4 p-6">
          <div class="space-y-2">
            <div class="bg-base-200 h-4 w-20 rounded"></div>
            <div class="bg-base-200 h-10 w-full rounded-lg"></div>
            <div class="bg-base-200 h-3 w-48 rounded"></div>
          </div>
          <div class="space-y-2">
            <div class="bg-base-200 h-4 w-32 rounded"></div>
            <div class="bg-base-200 h-40 w-full rounded-lg"></div>
          </div>
          <div class="space-y-2">
            <div class="bg-base-200 h-4 w-16 rounded"></div>
            <div class="bg-base-200 h-10 w-full rounded-lg"></div>
          </div>
          <div class="space-y-2">
            <div class="bg-base-200 h-4 w-40 rounded"></div>
            <div class="bg-base-200 h-10 w-full rounded-lg"></div>
          </div>
        </div>
      </div>
    </div>

    <div
      id={"editor-fields-#{@current_language}"}
      data-translatable="fields"
      class={[@editor_loading && "hidden"]}
    >
      <%!-- The editor column and, when it is open, the settings drawer
            beside it. The drawer docks from `xl` (the admin menu takes a
            column of its own from `lg`, so a narrower dock squeezed the
            editor to a strip) and squeezes the editor, which stays visible
            and editable; narrower, it is a full-screen sheet. A viewport
            breakpoint, not a container query: a container is the
            containing block of its fixed descendants, so the sheet could
            not cover the screen from inside one. --%>
      <div
        id="editor-grid"
        data-pk-unsent-guard
        class={[
          "grid grid-cols-1 gap-6",
          @settings_open? && "xl:grid-cols-[minmax(0,1fr)_22rem] 2xl:grid-cols-[minmax(0,1fr)_24rem]"
        ]}
      >
        <%!-- `@container`: the column's own width lays it out. `min-w-0` with
              the `minmax(0,1fr)` track keeps a long word from widening it
              (`editor_layout_test.exs`). --%>
        <div class="@container min-w-0 space-y-3" id="editor-main-column">
          <%!-- Language Switcher (inside content area). Beside it, the faces
                of whoever is editing another language of this version — a
                click goes there. --%>
          <div :if={@language_line?} class="flex items-center gap-2 flex-wrap" id="editor-language-line">
            <%= if @language_faces_on_line? do %>
              <PostEditors.switcher_with_extra
                languages={@editor_languages}
                switcher={
                  %{
                    current_language: @current_language,
                    show_status: true,
                    show_add: true,
                    on_click_js: &switch_lang_js(&1, @current_language),
                    size: :sm
                  }
                }
              >
                <:item_extra :let={lang}>
                  <.language_people
                    lang={lang.code}
                    faces={Map.get(@language_faces, lang.code, [])}
                    current_language={@current_language}
                    scope={@phoenix_kit_current_scope}
                  />
                </:item_extra>
              </PostEditors.switcher_with_extra>
            <% else %>
              <.language_switcher
                languages={@editor_languages}
                current_language={@current_language}
                show_status={true}
                show_add={true}
                on_click_js={&switch_lang_js(&1, @current_language)}
                size={:sm}
              />
            <% end %>
            <span
              :if={@languages_elsewhere != []}
              class="w-px h-4 bg-base-content/15"
              aria-hidden="true"
            >
            </span>
            <.language_people
              :for={{lang, faces} <- @languages_elsewhere}
              lang={lang}
              faces={faces}
              current_language={@current_language}
              scope={@phoenix_kit_current_scope}
              show_code
            />
          </div>

          <%!-- The version's status, where it is seen: above the title, in
                the status colours, with what can be done with it
                (`Editor.Status`). --%>
          <Status.status_row
            :if={@post}
            view={@status_view}
            disabled={@edit_disabled?}
            older_version={@viewing_older_version}
          />

          <.form
            for={@form}
            id="publishing-meta"
            phx-change="update_meta"
            phx-auto-recover="recover_meta"
            phx-submit="noop"
          >
            <%!-- `[overflow-wrap:anywhere]`: a long unbroken word (a URL, a
                  heading typed as one run of letters) wraps instead of
                  scrolling Leaf's surface sideways. Chromium and WebKit give
                  a contenteditable `break-word` themselves; Firefox does
                  not, and the surface (`overflow: auto`) scrolled. Inherited,
                  so it reaches Leaf's surface; `anywhere` also keeps the word
                  out of the column's min-content width. --%>
            <div class="space-y-3 [overflow-wrap:anywhere]" id="editor-main-fields">
              <%!-- Title: set like the page's own title, not a boxed field --%>
              <div>
                <input
                  type="text"
                  name="title"
                  id="title-input"
                  value={@form["title"] || ""}
                  maxlength="500"
                  phx-debounce="300"
                  phx-focus="field_focus"
                  phx-blur="field_blur"
                  phx-value-field="title"
                  data-rev={@field_rev}
                  class={[
                    "w-full bg-transparent border-0 border-b border-transparent px-0 py-1",
                    # `!`: core's touch-screen rule sets admin inputs to
                    # max(16px, 1em) (no iOS zoom on focus) and would
                    # shrink the title to body size on phones; the title
                    # is far above 16px, so it keeps its own size.
                    "text-3xl! sm:text-4xl! font-bold leading-tight tracking-tight",
                    "placeholder:text-base-content/30 focus:outline-none focus:border-base-300",
                    (@edit_disabled? or @viewing_older_version) && "opacity-70 cursor-not-allowed"
                  ]}
                  placeholder={gettext("Post title")}
                  aria-label={gettext("Post title")}
                  readonly={@edit_disabled? or @viewing_older_version}
                />
                <.field_hint hints={@field_hints} field="title" />
              </div>
              <%!-- At a glance: where the post lives, and whether it is
                    featured. The path opens the drawer at its URL section. --%>
              <p
                :if={@glance_path}
                id="editor-at-a-glance"
                class="-mt-2 flex items-center gap-2 min-w-0 text-xs text-base-content/60"
              >
                <button
                  type="button"
                  id="editor-glance-path"
                  class="link link-hover font-mono truncate min-w-0"
                  title={@glance_path}
                  phx-click={
                    JS.push("open_settings")
                    |> drawer_js(:open)
                    |> JS.set_attribute({"open", "open"}, to: "#settings-url")
                  }
                >
                  {@glance_path}
                </button>
                <span
                  :if={@form["featured"] in [true, "true"]}
                  class="badge badge-xs badge-warning shrink-0 gap-0.5"
                  id="editor-glance-featured"
                >
                  ★ {gettext("Featured")}
                </span>
              </p>
              <%!-- Content editor (Leaf), opened in markdown mode, plus the
                    `#` trigger that turns body hashtags into an autocomplete.
                    Tags come from the group's existing ones — see
                    handle_info({:leaf_suggest, …}).

                    `mode` follows the site-wide Content Editor setting
                    (Settings → Content Editor), same as the posts module;
                    when the setting is unavailable it falls back to
                    :markdown, this editor's historical default. One caveat
                    carries over from that default: the hybrid and visual
                    surfaces round-trip the body through HTML, which makes
                    PHK components second-class — `preserve_tags` keeps
                    <Showcase>, <Note>, <Audio> and friends intact, but as
                    opaque blocks that can only be edited by switching to
                    markdown in the toolbar.

                    `protect_navigation` predates the move to Leaf and was
                    dropped in the swap — it warns before leaving with
                    unsaved BODY text, which nothing else here does. Leaf
                    compares only its own buffer: a metadata-only edit made
                    inside the autosave window leaves without a prompt
                    (AGENTS.md TODOs). A live document needs none: its
                    room has every keystroke and writes it on its own,
                    whether or not this tab stays.

                    `collaboration` / `deny` come from `Leaf.Collab.join/2`
                    (`Editor.Collaborative`): set while the document is
                    live, nil while it is a new post or translation. HTML
                    mode is denied while live — Leaf cannot apply a
                    collaborator's edit to its textarea.

                    `save_status` was dropped in the same swap and is NOT
                    coming back. Leaf's badge only knows saved/saving/
                    unsaved, while the badge above says WHY a save is
                    blocked ("Title is required to save."). Restoring it
                    put two status indicators on screen disagreeing with
                    each other.

                    `toolbar_extra` adds the PHK components to the toolbar.
                    Leaf's own image button already routes into the media
                    picker; these are the block components that previously
                    had to be typed out by hand, and Video, whose own Leaf
                    entries are denied (`Collaborative.deny/1`: from 0.15
                    they offer a raw `<video>` tag the public page drops).

                    `script_nonce` / `style_nonce` put the page's CSP nonces
                    on Leaf's own inline <script> and <style> (Web.CSP). --%>
              <%!-- The body grows with its text (the page scrolls, Leaf's toolbar stays
                   pinned) and starts tall enough to fill the screen below the
                   header, never under 24rem: a fixed box left most of a tall
                   screen empty under a short post. --%>
              <.leaf_editor
                id="content-editor"
                script_nonce={CSP.nonce(:script) || ""}
                style_nonce={CSP.nonce(:style)}
                content={@leaf_content}
                collaboration={@leaf_collaboration}
                deny={@leaf_deny}
                html_mode={:html_mode not in @leaf_deny}
                placeholder={gettext("Write your content here...")}
                height="auto"
                min_height="max(24rem, calc(100dvh - 24rem))"
                debounce={400}
                toolbar={[:image]}
                upload_handler={:media_library}
                emit_events={true}
                readonly={@edit_disabled? or @viewing_older_version}
                mode={@leaf_mode}
                preserve_tags={Renderer.component_tags()}
                tag_edit={:host}
                protect_navigation={@leaf_protect_navigation?}
                toolbar_extra={component_toolbar_buttons()}
                media_url={&Helpers.component_media_url/2}
                tag_previews={Helpers.component_tag_previews()}
                wiki_links={%{follow: :click}}
                suggestions={[
                  %{
                    trigger: "#",
                    boundary: :word_start,
                    first_char: ~r/\p{L}/u,
                    token: ~r/[\p{L}\p{N}_-]/u,
                    max_length: 30,
                    # 1, not 0: a lone "#" at the start of a line is a
                    # heading, and popping a tag list open on that keystroke
                    # interrupts someone who is only writing a title.
                    min_chars: 1,
                    debounce: 150,
                    max_results: 10,
                    allow_create: true,
                    exclude: [:code, :link]
                  },
                  # `[[` mentions another publication: the popup lists posts
                  # across groups (bare trigger browses recent ones, typing
                  # filters by title — spaces allowed, titles have them), and
                  # accepting replaces the typed text with the full
                  # `[[post:UUID|Title]]` token (keep_trigger: false), which
                  # the renderer resolves to the target's CURRENT URL at
                  # request time. handle_info({:leaf_suggest, "[[", …}).
                  %{
                    trigger: "[[",
                    boundary: :any,
                    token: ~r/[\p{L}\p{N} _-]/u,
                    max_length: 60,
                    min_chars: 0,
                    debounce: 200,
                    max_results: 8,
                    keep_trigger: false,
                    label: gettext("Link a publication"),
                    exclude: [:code, :link]
                  }
                ]}
              />
            </div>
          </.form>

          <%!-- Pictures dropped here (any number) are stored in the media
               library and inserted where the cursor is: one as an <Image>,
               several as a <Grid> through its form (issue #73). A form of its
               own, outside the editor's: forms do not nest. A paste, or one
               picture dropped onto the text, goes through Leaf instead
               (`{:leaf_paste_image, …}`). --%>
          <form
            :if={not (@edit_disabled? or @viewing_older_version or @readonly? or @translation_locked?)}
            id="body-images-form"
            phx-change="body_images_validate"
            phx-submit="body_images_validate"
            class="mt-2"
          >
            <label
              id="body-images-drop"
              phx-drop-target={@uploads.body_images.ref}
              class="flex cursor-pointer items-center justify-center gap-2 rounded-lg border-2 border-dashed border-base-300 px-3 py-2 text-xs text-base-content/60 transition-colors hover:border-primary hover:text-primary [&.phx-drop-target-active]:border-primary [&.phx-drop-target-active]:bg-primary/5"
            >
              <.icon name="hero-photo" class="size-4" />
              <span>
                {gettext(
                  "Drop pictures here, or click to choose: one is inserted as an image, several as a grid"
                )}
              </span>
              <.live_file_input upload={@uploads.body_images} class="sr-only" />
            </label>
            <ul
              :if={@uploads.body_images.entries != []}
              id="body-images-progress"
              class="mt-1 space-y-1 text-xs text-base-content/70"
            >
              <li :for={entry <- @uploads.body_images.entries} class="flex items-center gap-2">
                <span class="truncate">{entry.client_name}</span>
                <progress class="progress progress-primary w-24" value={entry.progress} max="100">
                  {entry.progress}%
                </progress>
                <button
                  type="button"
                  class="btn btn-ghost btn-xs btn-square"
                  phx-click="body_images_cancel"
                  phx-value-ref={entry.ref}
                  aria-label={gettext("Cancel")}
                >
                  <.icon name="hero-x-mark" class="size-4" />
                </button>
              </li>
            </ul>
          </form>
        </div>

        <%!-- Settings: everything about the version that is not its text or
              its status, as an accordion (several sections may be open).
              Not a modal: on a wide screen it docks beside the editor, which
              stays editable, and it stays open while the writer types. Closed
              by its X, the gear or Escape; the choice is remembered for the
              person (`settings_open_key/0`). Narrower than `xl` it is a
              full-screen sheet with a sticky header and Done. Its inputs are
              a form of their own, with the same change event: update_meta
              takes only the field that changed (`_target`). --%>
        <aside
          id="editor-settings"
          aria-label={gettext("Settings")}
          class={[
            "fixed inset-0 z-[60] overflow-y-auto overscroll-contain bg-base-100",
            "xl:static xl:z-auto xl:sticky xl:top-20 xl:max-h-[calc(100dvh-8rem)] xl:min-w-0",
            "xl:rounded-box xl:border xl:border-base-200",
            not @settings_open? && "hidden",
            @settings_open? and not @settings_sheet? && "max-xl:hidden"
          ]}
          phx-window-keydown={@settings_open? && @settings_escape_js}
          phx-key="Escape"
        >
          <div class="sticky top-0 z-10 flex items-center gap-2 border-b border-base-200 bg-base-100 px-5 py-2.5">
            <.icon name="hero-cog-6-tooth" class="w-4 h-4 text-base-content/60" />
            <h2 class="flex-1 text-sm font-semibold">{gettext("Settings")}</h2>
            <.button
              type="button"
              variant="primary"
              size="sm"
              class="xl:hidden shadow-none"
              phx-click={JS.push("close_settings") |> drawer_js(:close)}
            >
              {gettext("Done")}
            </.button>
            <.button
              type="button"
              variant="ghost"
              size="sm"
              class="hidden xl:inline-flex btn-square"
              phx-click={JS.push("close_settings") |> drawer_js(:close)}
              aria-label={gettext("Close settings")}
              title={gettext("Close settings")}
            >
              <.icon name="hero-x-mark" class="w-4 h-4" />
            </.button>
          </div>

          <div class="px-5 pb-6 [overflow-wrap:anywhere]">
            <.form
              for={@form}
              id="publishing-settings"
              phx-change="update_meta"
              phx-auto-recover="recover_meta"
              phx-submit="noop"
            >
              <div id="editor-side" class="divide-y divide-base-200">
                <.accordion
                  id="settings-url"
                  open
                  class={drawer_accordion_class()}
                  title_class={drawer_accordion_title_class()}
                >
                  <:title>{gettext("URL")}</:title>
                  <:content>
                    <div class="space-y-3">
                      <p :if={@glance_path} class="text-xs text-base-content/60 break-all font-mono">
                        {@glance_path}
                      </p>
                      <p :if={@group_mode != "slug"} class="text-xs text-base-content/60">
                        {gettext("The address follows the post's date and time: change them with Schedule or Reschedule in the status menu.")}
                      </p>
                      <div :if={@group_mode == "slug"}>
                        <%= if @is_primary_language do %>
                          <%!-- Primary language: editable slug used in the post URL --%>
                          <.side_label for="slug-input">{gettext("Slug")}</.side_label>
                          <%!-- "From title" sits beside the field it rewrites. The
                                handler existed with no control, so a slug that
                                drifted from a retitled post could only be fixed by
                                hand. --%>
                          <div class="flex items-center gap-1.5">
                            <.input
                              wrapper_class="flex-1 min-w-0"
                              type="text"
                              name="slug"
                              id="slug-input"
                              value={@form["slug"]}
                              phx-debounce="300"
                              phx-focus="field_focus"
                              phx-blur="field_blur"
                              phx-value-field="slug"
                              data-rev={@field_rev}
                              pattern="[a-z0-9]+(-[a-z0-9]+)*"
                              class={[
                                "input-sm lowercase",
                                (@edit_disabled? or @viewing_older_version) && "bg-base-200"
                              ]}
                              placeholder={gettext("auto-generated from title")}
                              title={
                                gettext(
                                  "Use lowercase letters, numbers, and hyphens only. No spaces or special characters."
                                )
                              }
                              readonly={@edit_disabled? or @viewing_older_version}
                            />
                            <.button
                              :if={not (@edit_disabled? or @viewing_older_version)}
                              type="button"
                              phx-click="regenerate_slug"
                              phx-disable-with={gettext("Working…")}
                              variant="ghost"
                              size="sm"
                              class="shrink-0 gap-1"
                              title={gettext("Re-derive the slug from the current title")}
                            >
                              <.icon name="hero-arrow-path" class="w-3 h-3" />
                              {gettext("From title")}
                            </.button>
                          </div>
                          <.side_hint>
                            {gettext("Use lowercase letters, numbers, and hyphens only.")}
                            <span :if={@multilingual?}>
                              {gettext("Translations keep their own URL slugs.")}
                            </span>
                          </.side_hint>
                          <.field_hint hints={@field_hints} field="slug" />
                          <.slug_move_notice
                            post={@post}
                            saved={@db_post_slug}
                            current={@form["slug"]}
                          />
                        <% else %>
                          <%!-- Translation: per-language URL slug for SEO-friendly localized URLs --%>
                          <.side_label for="url-slug-input">
                            {gettext("URL Slug") <> " (" <> gettext("optional") <> ")"}
                          </.side_label>
                          <.input
                            type="text"
                            name="url_slug"
                            id="url-slug-input"
                            value={@form["url_slug"] || ""}
                            phx-debounce="300"
                            phx-focus="field_focus"
                            phx-blur="field_blur"
                            phx-value-field="url_slug"
                            data-rev={@field_rev}
                            maxlength="200"
                            pattern={SlugHelpers.html_input_pattern()}
                            class={[
                              "input-sm lowercase",
                              (@edit_disabled? or @viewing_older_version) && "bg-base-200"
                            ]}
                            placeholder={
                              Forms.default_translation_url_slug(@form["title"], @form["slug"])
                            }
                            title={gettext("Use lowercase letters, numbers, and hyphens only.")}
                            readonly={@edit_disabled? or @viewing_older_version}
                          />
                          <.side_hint>
                            {gettext(
                              "Leave empty to generate it from this translation's title: %{slug}",
                              slug: Forms.default_translation_url_slug(@form["title"], @form["slug"])
                            )}
                          </.side_hint>
                          <.slug_move_notice
                            post={@post}
                            saved={@post.metadata[:url_slug] || @db_post_slug}
                            current={translation_url_slug_after_save(@form)}
                          />
                          <%!-- Through the public builder: a sibling dialect lives
                                at /en-gb/…, a base owner at /en/…, a prefixless
                                primary has no segment, and url_prefix applies. --%>
                          <p class="text-xs text-base-content/50 mt-1 break-all">
                            {gettext("Preview: %{path}",
                              path:
                                PublishingHTML.group_listing_path(@current_language, @group_slug) <>
                                  "/" <>
                                  translation_url_slug_after_save(@form)
                            )}
                          </p>
                        <% end %>
                      </div>
                    </div>
                  </:content>
                </.accordion>

                <.accordion
                  id="settings-display"
                  open
                  class={drawer_accordion_class()}
                  title_class={drawer_accordion_title_class()}
                >
                  <:title>{gettext("Display")}</:title>
                  <:content>
                    <div class="space-y-5">
                      <section id="settings-featured-image">
                        <%!-- A heading, not a <label>: there is no control to name. --%>
                        <.side_label>{gettext("Featured Image")}</.side_label>
                        <.field_hint hints={@field_hints} field="featured_image_uuid" />
                        <%!-- Issue #74: the picture below is the version's, every
                             language shows it unless it has its own (further down). --%>
                        <p
                          :if={length(@all_enabled_languages || []) > 1}
                          id="featured-image-scope"
                          class="text-xs text-base-content/60 mb-2"
                        >
                          {gettext("Shared by all languages")}
                        </p>

                        <%= if preview_url = featured_image_preview_url(@form["featured_image_uuid"]) do %>
                          <%!-- Image Preview with Actions --%>
                          <div class="space-y-2">
                            <div class="relative group">
                              <img
                                src={preview_url}
                                alt={
                                  Map.get(@post.metadata, :title) ||
                                    Map.get(@post.metadata, "title") ||
                                    gettext("Featured image")
                                }
                                class="w-full rounded-lg border border-base-300 object-cover max-h-56"
                                loading="lazy"
                              />
                              <%!-- Desktop: Hover overlay (hidden when readonly or viewing older version) --%>
                              <%= if not (@edit_disabled? or @viewing_older_version) do %>
                                <div class="hidden md:flex absolute inset-0 bg-base-content/0 group-hover:bg-base-content/60 group-focus-within:bg-base-content/60 transition-all rounded-lg items-center justify-center gap-2 opacity-0 group-hover:opacity-100 group-focus-within:opacity-100">
                                  <.button
                                    type="button"
                                    phx-click="open_media_selector"
                                    disabled={@edit_disabled? or @viewing_older_version}
                                    variant="primary"
                                    size="sm"
                                    class="shadow-lg gap-1"
                                  >
                                    <.icon name="hero-arrow-path" class="w-4 h-4" />
                                    {gettext("Change")}
                                  </.button>
                                  <.button
                                    type="button"
                                    phx-click="clear_featured_image"
                                    disabled={@edit_disabled? or @viewing_older_version}
                                    phx-disable-with={gettext("Removing…")}
                                    variant="error"
                                    size="sm"
                                    class="shadow-lg gap-1"
                                  >
                                    <.icon name="hero-trash" class="w-4 h-4" />
                                    {gettext("Remove")}
                                  </.button>
                                </div>
                              <% end %>
                            </div>
                            <%!-- Mobile: Always visible buttons (hidden when readonly or viewing older version) --%>
                            <%= if not (@edit_disabled? or @viewing_older_version) do %>
                              <div class="flex md:hidden gap-2">
                                <.button
                                  type="button"
                                  phx-click="open_media_selector"
                                  disabled={@edit_disabled? or @viewing_older_version}
                                  variant="outline"
                                  size="sm"
                                  class="flex-1 gap-1"
                                >
                                  <.icon name="hero-arrow-path" class="w-4 h-4" />
                                  {gettext("Change")}
                                </.button>
                                <.button
                                  type="button"
                                  phx-click="clear_featured_image"
                                  disabled={@edit_disabled? or @viewing_older_version}
                                  phx-disable-with={gettext("Removing…")}
                                  variant="outline"
                                  size="sm"
                                  class="btn-error flex-1 gap-1"
                                >
                                  <.icon name="hero-trash" class="w-4 h-4" />
                                  {gettext("Remove")}
                                </.button>
                              </div>
                            <% end %>
                          </div>
                        <% else %>
                          <%!-- No Image Selected - Show Upload Area --%>
                          <button
                            type="button"
                            phx-click="open_media_selector"
                            disabled={@edit_disabled? or @viewing_older_version}
                            class={"w-full border-2 border-dashed border-base-300 rounded-lg px-4 py-6 transition-all group #{if @edit_disabled? or @viewing_older_version, do: "opacity-50 cursor-not-allowed", else: "cursor-pointer hover:border-primary hover:bg-primary/5"}"}
                          >
                            <div class="flex flex-col items-center gap-2 text-base-content/60 group-hover:text-primary transition-colors">
                              <.icon name="hero-photo" class="w-10 h-10" />
                              <div class="text-center">
                                <p class="font-semibold text-sm">
                                  {gettext("Select Featured Image")}
                                </p>
                                <p class="text-xs mt-0.5">
                                  {gettext("Click to choose from media library")}
                                </p>
                              </div>
                            </div>
                          </button>
                        <% end %>

                        <%!-- Hidden field carries the UUID; the picker writes it. A
                             file whose uuid is at hand is picked by ID from the
                             picker's ⋮ menu ("Enter a media ID…"). --%>
                        <input
                          type="hidden"
                          name="featured_image_uuid"
                          value={@form["featured_image_uuid"]}
                        />

                        <%!-- This language's own picture, shown in its place on the
                             post, its card and its social preview (issue #74).
                             Not offered on the primary language: there the
                             shared image IS the language's image, and an override
                             would leave a shared image that no language shows. An
                             override set there before stays visible so it can be
                             cleared. --%>
                        <div
                          :if={
                            length(@all_enabled_languages || []) > 1 and
                              (@is_primary_language == false or
                                 @form["featured_image_override_uuid"] not in [nil, ""])
                          }
                          id="featured-image-override"
                          class="mt-4"
                        >
                          <.field_hint hints={@field_hints} field="featured_image_override_uuid" />
                          <%!-- Set is what counts, not previewable: an image whose
                               file has no preview must still be clearable. --%>
                          <%= if @form["featured_image_override_uuid"] not in [nil, ""] do %>
                            <p class="text-xs text-base-content/60 mb-2">
                              {gettext("Only for %{language}", language: @current_language_name)}
                            </p>
                            <%= if override_url = featured_image_preview_url(@form["featured_image_override_uuid"]) do %>
                              <img
                                src={override_url}
                                alt={gettext("Featured image for %{language}", language: @current_language_name)}
                                class="w-full rounded-lg border border-base-300 object-cover max-h-40"
                                loading="lazy"
                              />
                            <% end %>
                            <div
                              :if={not (@edit_disabled? or @viewing_older_version)}
                              class="flex flex-wrap gap-2 mt-2"
                            >
                              <.button
                                type="button"
                                phx-click="open_media_selector"
                                phx-value-field="featured_image_override_uuid"
                                variant="outline"
                                size="sm"
                                class="gap-1"
                              >
                                <.icon name="hero-arrow-path" class="w-4 h-4" />
                                {gettext("Change")}
                              </.button>
                              <.button
                                id="featured-image-override-clear"
                                type="button"
                                phx-click="clear_featured_image_override"
                                variant="ghost"
                                size="sm"
                                class="gap-1"
                              >
                                <.icon name="hero-arrow-uturn-left" class="w-4 h-4" />
                                {gettext("Use the shared image")}
                              </.button>
                            </div>
                          <% else %>
                            <.button
                              :if={not (@edit_disabled? or @viewing_older_version)}
                              id="featured-image-override-pick"
                              type="button"
                              phx-click="open_media_selector"
                              phx-value-field="featured_image_override_uuid"
                              variant="ghost"
                              size="sm"
                              class="gap-1 px-1"
                            >
                              <.icon name="hero-language" class="w-4 h-4" />
                              {gettext("Use a different image for %{language}",
                                language: @current_language_name
                              )}
                            </.button>
                          <% end %>
                          <input
                            type="hidden"
                            name="featured_image_override_uuid"
                            value={@form["featured_image_override_uuid"]}
                          />
                        </div>
                      </section>
                      <section>
                        <.side_label>{gettext("Options")}</.side_label>
                        <div class="space-y-3">
                          <%!-- Featured post: pins to the top of the public listing and
                               renders larger. Whether featured posts show at all (and how
                               they look) is controlled per-group from the group's settings. --%>
                          <.side_check
                            id="post-featured-checkbox"
                            name="featured"
                            checked={@form["featured"] in [true, "true"]}
                            disabled={@edit_disabled? or @viewing_older_version}
                            label={gettext("Feature this post")}
                            hint={
                              gettext(
                                "Pins this post to the top of its listing and shows it larger. The group's settings control whether featured posts appear and how they're displayed."
                              )
                            }
                          />
                          <%!-- Public version browsing. The public side already honours
                                this (post_rendering gates `?v=N` on it). Rides the form
                                exactly like `featured`: a phx-click toggle inside this
                                form would fire the form's own change event, and
                                update_meta rebuilds :post from the form — clobbering
                                the value the click had just persisted. --%>
                          <.side_check
                            id="post-version-access-checkbox"
                            name="allow_version_access"
                            checked={@form["allow_version_access"] in [true, "true"]}
                            disabled={@edit_disabled? or @viewing_older_version}
                            label={gettext("Let readers browse older versions")}
                            hint={
                              gettext(
                                "Adds ?v=N access to this post's published versions. Off by default — only the live version is public."
                              )
                            }
                          />
                          <%!-- Sitemap exclusion. Core's Sitemap source reads
                                `metadata.sitemap_exclude` off the post map. --%>
                          <.side_check
                            id="post-sitemap-exclude-checkbox"
                            name="sitemap_exclude"
                            checked={@form["sitemap_exclude"] in [true, "true"]}
                            disabled={@edit_disabled? or @viewing_older_version}
                            label={gettext("Exclude from the sitemap")}
                            hint={
                              gettext(
                                "Leaves this post out of the site's sitemap. The post stays public at its URL."
                              )
                            }
                          />
                        </div>
                      </section>
                      <%!-- Categories — version-level, edited through the form and
                           written by the ordinary save (see the component doc). The
                           component hides itself while the group has no categories. --%>
                      <.live_component
                        module={PhoenixKit.Modules.Publishing.Web.Components.CategoriesPicker}
                        id="post-categories-picker"
                        group_slug={@group_slug}
                        selected={@form["category_uuids"] || []}
                        language={@current_language}
                        disabled={@edit_disabled? or @viewing_older_version}
                      />
                      <div :if={@group_mode == "slug"}>
                        <div>
                          <.side_label for="post-published-at-input">
                            {gettext("Displayed publication date (%{zone})", zone: @time_zone_label)}
                          </.side_label>
                          <%!-- Core's date-and-time field when the loaded core has
                                it (the site's formats, and a notice when the
                                browser's zone is not the site's); else a native
                                datetime-local with a "Displays as:" line, since the
                                browser draws it in ITS locale's format. --%>
                          <.site_datetime_input
                            name="published_at"
                            id="post-published-at-input"
                            label={gettext("Displayed publication date")}
                            phx-focus="field_focus"
                            phx-blur="field_blur"
                            phx-value-field="published_at"
                            data-rev={@field_rev}
                            value={@form["published_at"]}
                            class={(@edit_disabled? or @viewing_older_version) && "bg-base-200"}
                            readonly={@edit_disabled? or @viewing_older_version}
                          />
                          <.field_hint hints={@field_hints} field="published_at" />
                        </div>
                      </div>
                    </div>
                  </:content>
                </.accordion>

                <.accordion
                  id="settings-version"
                  class={drawer_accordion_class()}
                  title_class={drawer_accordion_title_class()}
                >
                  <:title>{gettext("Version")}</:title>
                  <:content>
                    <section>
                      <.side_label for="post-version-label">{gettext("Version label")}</.side_label>
                      <input
                        type="text"
                        id="post-version-label"
                        name="version_label"
                        value={@form["version_label"]}
                        phx-debounce="300"
                        phx-focus="field_focus"
                        phx-blur="field_blur"
                        phx-value-field="version_label"
                        data-rev={@field_rev}
                        maxlength="60"
                        placeholder={gettext("e.g. Billing 0.27")}
                        disabled={@edit_disabled? or @viewing_older_version}
                        class="input input-sm w-full"
                      />
                      <.side_hint>
                        {gettext(
                          "Optional. Shown beside the version number in the public version menu, so a reader can find the version for their release."
                        )}
                      </.side_hint>
                      <.field_hint hints={@field_hints} field="version_label" />
                    </section>
                  </:content>
                </.accordion>

                <.accordion
                  id="settings-custom-fields"
                  class={drawer_accordion_class()}
                  title_class={drawer_accordion_title_class()}
                >
                  <:title>{gettext("Custom fields")}</:title>
                  <:content>
                    <section data-custom-fields>
                      <%!-- "Add" right after the heading, not at the far edge. --%>
                      <div class="flex items-center gap-2 mb-1.5">
                        <.side_label inline>{gettext("Custom fields")}</.side_label>
                        <.button
                          type="button"
                          phx-click="add_custom_field"
                          variant="ghost"
                          size="xs"
                          class="gap-1 text-xs"
                          disabled={@edit_disabled? or @viewing_older_version}
                        >
                          <.icon name="hero-plus" class="w-3 h-3" /> {gettext("Add")}
                        </.button>
                      </div>
                      <div :if={Forms.custom_field_rows(@form["custom_fields"]) != []} class="space-y-1.5">
                        <div
                          :for={{row, index} <- Enum.with_index(Forms.custom_field_rows(@form["custom_fields"]))}
                          class="flex items-center gap-1.5"
                        >
                          <input
                            type="text"
                            name={"custom_fields[#{index}][key]"}
                            value={row["key"]}
                            placeholder={gettext("name")}
                            maxlength="40"
                            aria-label={gettext("Field name")}
                            disabled={@edit_disabled? or @viewing_older_version}
                            class="input input-sm w-2/5 min-w-0"
                          />
                          <input
                            type="text"
                            name={"custom_fields[#{index}][value]"}
                            value={row["value"]}
                            placeholder={gettext("value")}
                            maxlength="2000"
                            aria-label={gettext("Field value")}
                            disabled={@edit_disabled? or @viewing_older_version}
                            class="input input-sm flex-1 min-w-0"
                          />
                          <.button
                            type="button"
                            phx-click="remove_custom_field"
                            phx-value-index={index}
                            variant="ghost"
                            size="sm"
                            class="btn-square shrink-0"
                            aria-label={gettext("Remove field")}
                            disabled={@edit_disabled? or @viewing_older_version}
                          >
                            <.icon name="hero-x-mark" class="w-4 h-4" />
                          </.button>
                        </div>
                      </div>
                      <.side_hint>
                        {gettext(
                          "Your site's own values for this post (e.g. package, version), for templates and the API."
                        )}
                      </.side_hint>
                    </section>
                  </:content>
                </.accordion>

                <.accordion
                  id="settings-audio"
                  class={drawer_accordion_class()}
                  title_class={drawer_accordion_title_class()}
                >
                  <:title>{gettext("Audio")}</:title>
                  <:content>
                    <%!-- Audio version — a player renders above the post content
                         when set; the RSS feed carries it as an enclosure. --%>
                    <section>
                      <.side_label>{gettext("Audio version")}</.side_label>
                      <%!-- Hidden field carries the UUID; the picker writes it (a
                           uuid at hand goes in through the picker's ⋮ "Enter a media
                           ID…"). The player shows which file it is. --%>
                      <input type="hidden" name="audio_uuid" value={@form["audio_uuid"]} />
                      <%= if audio_url = audio_preview_url(@form["audio_uuid"]) do %>
                        <audio
                          id="post-audio-preview"
                          controls
                          preload="none"
                          src={audio_url}
                          class="w-full mb-1.5"
                        >
                        </audio>
                      <% end %>
                      <div class="flex items-center gap-1.5">
                        <%!-- Browsing beats hunting a uuid in the media library:
                              the selector is the same one the featured image uses,
                              targeted at this field. --%>
                        <.button
                          :if={not (@edit_disabled? or @viewing_older_version)}
                          type="button"
                          phx-click="open_media_selector"
                          disabled={@edit_disabled? or @viewing_older_version}
                          phx-value-field="audio_uuid"
                          variant="outline"
                          size="sm"
                          class="shrink-0 gap-1"
                        >
                          <.icon name="hero-musical-note" class="w-4 h-4" />
                          {gettext("Choose")}
                        </.button>
                        <.button
                          :if={
                            not (@edit_disabled? or @viewing_older_version) and
                              @form["audio_uuid"] not in [nil, ""]
                          }
                          type="button"
                          phx-click="clear_audio"
                          phx-disable-with={gettext("Removing…")}
                          disabled={@edit_disabled? or @viewing_older_version}
                          variant="ghost"
                          size="sm"
                          class="btn-square shrink-0"
                          title={gettext("Remove the audio version")}
                          aria-label={gettext("Remove the audio version")}
                        >
                          <.icon name="hero-x-mark" class="w-4 h-4" />
                        </.button>
                      </div>
                      <.side_hint>
                        {gettext(
                          "An audio file (e.g. a narration). Shows a player above the post and rides the RSS feed as a podcast enclosure."
                        )}
                      </.side_hint>
                    </section>
                  </:content>
                </.accordion>

                <%!-- Social: the OpenGraph overrides (per-language) and, with
                      the OG plugin on, the image it generates. --%>
                <.accordion
                  id="og-overrides"
                  class={drawer_accordion_class()}
                  title_class={drawer_accordion_title_class()}
                >
                  <:title>
                    <span class="flex items-center gap-1.5">
                      {gettext("Social / OpenGraph")}
                      <span
                        :if={@settings_attention?}
                        class="size-1.5 rounded-full bg-warning"
                        title={gettext("No image for social shares")}
                      >
                      </span>
                    </span>
                  </:title>
                  <:content>
                    <div class="space-y-3">
                      <p class="text-xs text-base-content/60">
                        {gettext(
                          "Override how this post looks when shared on social media. Leave a field blank to use the post's own title, description, or featured image."
                        )}
                      </p>
                      <%!-- What the dot on the gear and on this section is about. --%>
                      <div
                        :if={@settings_attention?}
                        id="settings-share-image-missing"
                        class="rounded-md border border-warning/40 bg-warning/10 px-2.5 py-2 text-xs text-base-content/80 flex items-start gap-2"
                      >
                        <.icon name="hero-photo" class="w-3.5 h-3.5 mt-0.5 shrink-0 text-warning" />
                        <span>
                          {gettext(
                            "No image for link previews: when this post is shared, the preview has no picture. Choose an OG image below, or a featured image under Display."
                          )}
                        </span>
                      </div>
                      <div
                        :if={@og_module_active?}
                        class="rounded-md border border-info/30 bg-info/5 px-2.5 py-2 text-xs text-base-content/80 flex items-start gap-2"
                      >
                        <.icon name="hero-information-circle" class="w-3.5 h-3.5 mt-0.5 shrink-0 text-info" />
                        <span>
                          {gettext(
                            "The OpenGraph plugin is enabled — the final image is generated from a template. Values you set below feed into that template (title, description, image) in place of the post's own; leave a field blank to use the post default."
                          )}
                        </span>
                      </div>

                      <div>
                        <.side_label for="og-title-input">{gettext("OG title")}</.side_label>
                        <.input
                          type="text"
                          name="og_title"
                          id="og-title-input"
                          phx-focus="field_focus"
                          phx-blur="field_blur"
                          phx-value-field="og_title"
                          data-rev={@field_rev}
                          value={@form["og_title"]}
                          class={[
                            "input-sm",
                            (@edit_disabled? or @viewing_older_version) && "bg-base-200"
                          ]}
                          placeholder={
                            Map.get(@post.metadata, :title) || gettext("Defaults to post title")
                          }
                          readonly={@edit_disabled? or @viewing_older_version}
                        />
                      </div>

                      <div>
                        <.side_label for="og-description-input">
                          {gettext("OG description")}
                        </.side_label>
                        <.textarea
                          name="og_description"
                          id="og-description-input"
                          phx-focus="field_focus"
                          phx-blur="field_blur"
                          phx-value-field="og_description"
                          data-rev={@field_rev}
                          value={@form["og_description"]}
                          rows="2"
                          class={[
                            "textarea-sm",
                            (@edit_disabled? or @viewing_older_version) && "bg-base-200"
                          ]}
                          placeholder={
                            Map.get(@post.metadata, :description) ||
                              gettext("Defaults to post description")
                          }
                          readonly={@edit_disabled? or @viewing_older_version}
                        />
                      </div>

                      <div>
                        <.side_label>{gettext("OG image")}</.side_label>
                        <%!-- Hidden field carries the UUID; the picker writes it. --%>
                        <input type="hidden" name="og_image_uuid" value={@form["og_image_uuid"]} />
                        <%= if preview_url = featured_image_preview_url(@form["og_image_uuid"]) do %>
                          <div class="space-y-2">
                            <img
                              src={preview_url}
                              alt={gettext("OG image preview")}
                              class="w-full rounded-lg border border-base-300 object-cover max-h-40"
                              loading="lazy"
                            />
                            <%= if not (@edit_disabled? or @viewing_older_version) do %>
                              <div class="flex gap-2">
                                <.button
                                  type="button"
                                  phx-click="open_media_selector"
                                  disabled={@edit_disabled? or @viewing_older_version}
                                  phx-value-field="og_image_uuid"
                                  variant="outline"
                                  size="sm"
                                  class="flex-1 gap-1"
                                >
                                  <.icon name="hero-arrow-path" class="w-4 h-4" />
                                  {gettext("Change")}
                                </.button>
                                <.button
                                  type="button"
                                  phx-click="clear_og_image"
                                  disabled={@edit_disabled? or @viewing_older_version}
                                  phx-disable-with={gettext("Removing…")}
                                  variant="outline"
                                  size="sm"
                                  class="btn-error flex-1 gap-1"
                                >
                                  <.icon name="hero-trash" class="w-4 h-4" />
                                  {gettext("Remove")}
                                </.button>
                              </div>
                            <% end %>
                          </div>
                        <% else %>
                          <%= if @edit_disabled? or @viewing_older_version do %>
                            <p class="text-xs text-base-content/60">
                              {gettext("No OG image set.")}
                            </p>
                          <% else %>
                            <.button
                              type="button"
                              phx-click="open_media_selector"
                              disabled={@edit_disabled? or @viewing_older_version}
                              phx-value-field="og_image_uuid"
                              variant="outline"
                              size="sm"
                              class="w-full gap-1"
                            >
                              <.icon name="hero-photo" class="w-4 h-4" />
                              {gettext("Choose OG image")}
                            </.button>
                          <% end %>
                        <% end %>
                      </div>
                    </div>
                    <div
                      :if={@og_module_active? and og_preview_url(@post, @current_language)}
                      id="og-generated-preview"
                      class="mt-4 space-y-2"
                    >
                      <.side_label>{gettext("Generated OG image")}</.side_label>
                      <div class="space-y-2">
                        <p class="text-xs text-base-content/60">
                          {gettext(
                            "This is the image the OG plugin will show on social shares for this post — rendered from the assigned template using the values set above."
                          )}
                        </p>
                        <img
                          src={og_preview_url(@post, @current_language)}
                          alt={gettext("Generated OG image preview")}
                          class="w-full rounded-lg border border-base-300"
                          loading="lazy"
                        />
                      </div>
                    </div>
                  </:content>
                </.accordion>
              </div>
            </.form>

            <%!-- Outside the settings form: the Access panel has forms of its
                  own and saves on its own (rules belong to the post, not a
                  version); then the one destructive action. --%>
            <div
              :if={(@post && @post[:uuid]) || @clear_translation?}
              class="border-t border-base-200"
              id="editor-side-after"
            >
              <.accordion
                :if={@post && @post[:uuid]}
                id="settings-access"
                class={drawer_accordion_class()}
                title_class={drawer_accordion_title_class()}
              >
                <:title>{gettext("Access")}</:title>
                <:content>
                  <.live_component
                    module={PhoenixKit.Modules.Publishing.Web.Components.AccessPanel}
                    id="post-access-panel"
                    owner={{:post, @post[:uuid]}}
                    scope={@phoenix_kit_current_scope}
                    public_url={@full_public_url}
                    variant={:bare}
                  />
                </:content>
              </.accordion>

              <%!-- Clear translation: removes this language's row from the
                    version. The primary language can't be cleared (the
                    context refuses it), so the button exists only for
                    another language that has a row. --%>
              <div :if={@clear_translation?} class="border-t border-base-200 pt-4">
                <.button
                  type="button"
                  id="clear-translation-button"
                  phx-click="clear_translation"
                  phx-disable-with={gettext("Clearing…")}
                  disabled={@edit_disabled?}
                  variant="ghost"
                  size="sm"
                  class="w-full gap-2 text-error hover:bg-error/10 hover:border-transparent"
                  data-confirm={
                    gettext(
                      "Clear the %{language} translation content? You can always add a new translation for this language later.",
                      language: @current_language_name
                    )
                  }
                >
                  <.icon name="hero-trash" class="w-4 h-4" />
                  {gettext("Clear translation")}
                </.button>
              </div>
            </div>
          </div>
        </aside>
      </div>
    </div>
    </div>

    <%!-- The status menu's dialogs (`Editor.Status`). --%>
    <Status.status_dialog dialog={@status_dialog} />
    <%!-- A check of the publish dialog led somewhere: once this patch has
          closed the dialog and opened the drawer, the place is scrolled to
          and flashes (`Status.goto_js/1`). A new id per go-to, so it runs
          each time. --%>
    <span
      :if={@settings_goto}
      id={"settings-goto-#{elem(@settings_goto, 1)}"}
      class="hidden"
      phx-mounted={Status.goto_js(elem(@settings_goto, 0))}
    >
    </span>

    <%!-- New Version Modal --%>
    <.modal
      id="new-version-modal"
      show={@show_new_version_modal}
      on_close="close_new_version_modal"
      max_width="md"
    >
      <:title>{gettext("Create New Version")}</:title>

        <p class="text-sm text-base-content/70 mb-4">
          {gettext("Choose how to create the new version:")}
        </p>

        <div class="space-y-2 pr-1">
          <%!-- Blank option --%>
          <label class="flex items-center gap-3 p-3 rounded-lg border border-base-300 hover:bg-base-200 cursor-pointer">
            <input
              type="radio"
              name="version_source"
              class="radio radio-primary"
              checked={@new_version_source == nil}
              phx-click="set_new_version_source"
              phx-value-source="blank"
            />
            <div class="flex-1">
              <div class="font-medium">{gettext("Start blank")}</div>
              <div class="text-xs text-base-content/60">
                {gettext("Create an empty version with no content")}
              </div>
            </div>
          </label>

          <%!-- Existing versions --%>
          <%= for version <- Enum.sort(@available_versions, :desc) do %>
            <label class="flex items-center gap-3 p-3 rounded-lg border border-base-300 hover:bg-base-200 cursor-pointer">
              <input
                type="radio"
                name="version_source"
                class="radio radio-primary"
                checked={@new_version_source == version}
                phx-click="set_new_version_source"
                phx-value-source={version}
              />
              <div class="flex-1">
                <div class="flex items-center gap-1.5">
                  <span class="font-medium">
                    {gettext("Copy from v%{version}", version: version)}
                  </span>
                  <.status_badge
                    status={Map.get(@version_statuses, version, "draft")}
                    label={version_status_label(Map.get(@version_statuses, version, "draft"))}
                    size={:xs}
                    class="h-auto"
                  />
                </div>
                <div class="text-xs text-base-content/60">
                  {gettext("Duplicate all content and translations from version %{version}",
                    version: version
                  )}
                </div>
              </div>
            </label>
          <% end %>
        </div>

        <:actions>
          <.button type="button" variant="ghost" phx-click="close_new_version_modal">
            {gettext("Cancel")}
          </.button>
          <.button
            type="button"
            variant="primary"
            phx-click="create_version_from_source"
            phx-disable-with={gettext("Creating…")}
            disabled={@edit_disabled?}
          >
            <.icon name="hero-plus" class="w-4 h-4" />
            {gettext("Create Version")}
          </.button>
        </:actions>
    </.modal>

    <%!-- URL Slug Conflict Modal --%>
    <.confirm_modal
      show={@show_slug_conflict_modal and not is_nil(@slug_conflict_info)}
      on_cancel="close_slug_conflict_modal"
      show_confirm={false}
      cancel_text={gettext("OK")}
      title={gettext("URL slug already in use")}
      title_icon="hero-exclamation-triangle"
      title_icon_class="w-5 h-5 text-warning"
    >
        <p class="text-sm text-base-content/80 mb-3">
          {gettext("The URL slug %{slug} is already used by another post in this group:",
            slug: "“#{@slug_conflict_info.slug}”"
          )}
        </p>

        <div class="rounded-lg border border-base-300 bg-base-200 p-3 mb-4">
          <p class="font-medium">
            {@slug_conflict_info.title || gettext("Another post")}
          </p>
          <%= if @slug_conflict_info.edit_url do %>
          <.link
            navigate={@slug_conflict_info.edit_url}
            class="link link-primary text-sm inline-flex items-center gap-1 mt-1"
          >
            <.icon name="hero-arrow-top-right-on-square" class="w-4 h-4" />
            {gettext("Open that post")}
          </.link>
          <% end %>
        </div>

        <p class="text-sm text-base-content/70">
          {gettext("Choose a different URL slug for this post, or change the other post's slug.")}
        </p>
    </.confirm_modal>

    <%!-- Translation Confirmation Modal --%>
    <.confirm_modal
    show={@show_translation_confirm}
    on_confirm="confirm_translation"
    on_cancel="cancel_translation"
    title={gettext("Confirm Translation")}
    title_icon="hero-language"
    messages={@translation_warnings}
    prompt={gettext("Do you want to continue with the translation?")}
    confirm_text={gettext("Translate")}
    cancel_text={gettext("Cancel")}
    confirm_icon="hero-language"
    />

    <%!-- Unsaved-changes confirmation (server-rendered; replaces the old JS confirm()) --%>
    <.confirm_modal
    show={@show_cancel_confirm}
    on_confirm="cancel"
    on_cancel="dismiss_cancel_confirm"
    title={gettext("Unsaved changes")}
    title_icon="hero-exclamation-triangle"
    prompt={gettext("You have unsaved changes. Leave without saving?")}
    confirm_text={gettext("Leave")}
    cancel_text={gettext("Keep editing")}
    danger={true}
    />

    <%!-- Media Selector Modal.

         The audio slot gets a picker that only contains audio. It used to
         show the whole library and refuse a wrong pick afterwards, which
         put the mistake after the effort — you browse, choose a file, and
         only then find out that kind isn't allowed. The server-side check
         stays as the backstop for anything that reaches the handler by
         another route. --%>
    <.live_component
    module={PhoenixKitWeb.Live.Components.MediaSelectorModal}
    id="media-selector-modal"
    show={@show_media_selector}
    mode={@media_selection_mode}
    selected_uuids={@media_selected_uuids}
    file_type_filter={media_filter_for_target(@media_selector_target)}
    lock_file_type={media_filter_for_target(@media_selector_target) != :all}
    phoenix_kit_current_user={@phoenix_kit_current_user}
    />

    <%!-- The PHK component form: Video, and every component's Edit. Closed
         (state kept) while the media picker is open over it. --%>
    <ComponentDialog.dialog dialog={@component_dialog} hidden={@show_media_selector} />
    """
  end

  defp status_after_flush(%{assigns: %{status_dialog: %{confirmation_ref: ref}}} = socket, ref) do
    if locked_with_pending_changes?(socket) do
      {:noreply, refuse_locked_save(socket)}
    else
      Status.apply_action(socket)
    end
  end

  # Cancelled, edited or replaced while waiting for Leaf.
  defp status_after_flush(socket, _ref), do: {:noreply, socket}

  # The drawer opens and closes at the click, not a round trip later: a
  # temporary class shows the outcome until the server's answer, which sets
  # the same state for good, arrives. Temporary, not sticky (JS.add_class
  # would be): if the server decides otherwise (Escape meant for a dialog),
  # its state wins once the class lapses. Not blocking: LiveView holds every
  # patch, reply and pushed event back until a blocking transition ends.
  @drawer_pending_ms 2000

  @doc false
  def drawer_js(js \\ %JS{}, open_or_close)

  def drawer_js(js, :open) do
    js
    |> JS.transition("!block", to: "#editor-settings", time: @drawer_pending_ms, blocking: false)
    |> JS.transition(
      "xl:!grid-cols-[minmax(0,1fr)_22rem] 2xl:!grid-cols-[minmax(0,1fr)_24rem]",
      to: "#editor-grid",
      time: @drawer_pending_ms,
      blocking: false
    )
  end

  def drawer_js(js, :close) do
    js
    |> JS.transition("!hidden", to: "#editor-settings", time: @drawer_pending_ms, blocking: false)
    |> JS.transition("xl:!grid-cols-1",
      to: "#editor-grid",
      time: @drawer_pending_ms,
      blocking: false
    )
  end

  # Escape meant for a dialog on top leaves the drawer: only the server's
  # check then, without the instant close.
  defp escape_settings_js(assigns) do
    if dialog_open?(assigns),
      do: "close_settings",
      else: JS.push("close_settings") |> drawer_js(:close)
  end

  defp dialog_open?(assigns) do
    assigns[:status_dialog] != nil or assigns[:component_dialog] != nil or
      assigns[:show_media_selector] == true or assigns[:show_new_version_modal] == true or
      assigns[:show_ai_translation] == true or assigns[:show_translation_confirm] == true or
      assigns[:show_cancel_confirm] == true or assigns[:show_slug_conflict_modal] == true
  end

  # The drawer's open state is remembered for the person in their user
  # record's custom fields (core's atomic merge, no field definition, no
  # broadcast), read back from the scope's user on the next mount — no
  # query of its own. A core without the merge keeps it for the page only.
  @settings_open_key "publishing_editor_settings_open"

  @doc false
  @spec settings_open_key() :: String.t()
  def settings_open_key, do: @settings_open_key

  defp settings_open_pref(socket) do
    case current_user(socket) do
      %{custom_fields: %{@settings_open_key => open}} -> open == true
      _ -> false
    end
  end

  defp set_settings_open(socket, open?) do
    if open? != socket.assigns.settings_open?, do: remember_settings_open(socket, open?)
    assign(socket, settings_open?: open?, settings_sheet?: open?)
  end

  defp remember_settings_open(socket, open?) do
    auth = PhoenixKit.Users.Auth

    with %{uuid: uuid} = user when is_binary(uuid) <- current_user(socket),
         # Loaded first: function_exported?/3 is false for a module the VM
         # hasn't loaded yet, which skipped the save right after a restart.
         true <- Code.ensure_loaded?(auth),
         true <- function_exported?(auth, :merge_user_custom_fields, 3) do
      # apply/3: newer than some cores this module runs against.
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      apply(auth, :merge_user_custom_fields, [
        user,
        %{@settings_open_key => open?},
        [ensure_definitions: false, broadcast: false]
      ])
    end

    :ok
  rescue
    error ->
      Logger.debug(
        "[Publishing.Editor] settings drawer state not kept: #{Exception.message(error)}"
      )

      :ok
  end

  defp current_user(socket) do
    case socket.assigns[:phoenix_kit_current_scope] do
      %{user: %{} = user} -> user
      _ -> socket.assigns[:phoenix_kit_current_user]
    end
  end

  # One form field changed by an event rather than an input: the same path
  # as a categories change (dirty tracking, autosave, field-save sync).
  defp change_form_field(socket, field, value) do
    if socket.assigns.readonly? or socket.assigns.translation_locked? do
      socket
    else
      new_form =
        socket.assigns.form
        |> Map.put(field, value)
        |> Forms.normalize_form()

      has_changes = Collaborative.pending?(socket, new_form)

      socket =
        socket
        |> Forms.assign_form_with_tracking(new_form)
        |> assign(:has_pending_changes, has_changes)
        |> assign(:autosave_blocked, blocked_reason(socket, new_form))

      if has_changes, do: schedule_autosave(socket), else: socket
    end
  end

  defp body_not_saved_message(:conflict),
    do:
      gettext(
        "The fields were saved, but the text was not: it was changed somewhere else. Choose which text to keep."
      )

  defp body_not_saved_message(_reason),
    do: gettext("The fields were saved, but the text was not. It is kept here; try again.")

  # A page whose Leaf script has not shown it edits live by the time it
  # acts does not: the editor edits on its own from here, with the change
  # the script last reported (`Collaborative.settle_client_probe/1`).
  defp take_unproven_change(socket) do
    case Collaborative.settle_client_probe(socket) do
      {socket, %{markdown: markdown}} when is_binary(markdown) ->
        {:noreply, socket} = apply_leaf_change(socket, markdown)
        socket

      {socket, _} ->
        take_queued_replay(socket)
    end
  end

  # A check that decided just before this click left its change queued
  # behind it (`{:publishing_probe_replay, …}`): taken now, while the
  # document it was typed in is still the one open.
  defp take_queued_replay(socket) do
    doc = Collaborative.document(socket)

    receive do
      {:publishing_probe_replay, ^doc, %{markdown: markdown}} when is_binary(markdown) ->
        {:noreply, socket} = apply_leaf_change(socket, markdown)
        socket
    after
      0 -> socket
    end
  end

  defp copy_pending_message,
    do:
      gettext(
        "The text was saved, but a kept copy of earlier text could not be written yet. It is held and retried."
      )

  defp body_not_written_message(:conflict),
    do:
      gettext(
        "The text was changed somewhere else and is not saved, so nothing was switched. Choose which text to keep, then try again."
      )

  defp body_not_written_message(_reason),
    do: gettext("The text could not be saved yet, so nothing was switched. Please try again.")

  defp stash_time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      # On the site's clock, in its date and time format, like every other
      # time the editor shows.
      {:ok, dt, _} -> SiteSettings.format_date_time(dt)
      _ -> at
    end
  end

  defp stash_time(_at), do: ""

  # "Use this text": a live document's room takes it, for everyone; a
  # document that is not live gets it in this editor, saved like typing.
  defp restore_kept_text(socket, content) do
    case socket.assigns[:collab_doc] do
      doc when is_binary(doc) ->
        case Collab.restore_body(doc, content) do
          :ok ->
            socket
            |> Collaborative.load_stash()
            |> put_flash(:info, gettext("The kept text is back in the document."))

          _ ->
            put_flash(socket, :error, gettext("Couldn't put the kept text back."))
        end

      # Not live: what is on screen is kept first; the kept text then goes
      # in and is saved by a restore save, which keeps the stored body it
      # writes over (`Persistence`) and settles the copy once written.
      _ ->
        case Persistence.keep_screen_body(socket) do
          :ok ->
            # Nothing to write over when the copy is the stored body itself.
            restoring? = content != (socket.assigns.post[:content] || "")

            socket =
              socket
              |> Persistence.new_body_run()
              |> assign(:restoring_body?, restoring?)
              |> assign(:content, content)

            socket
            |> assign(:has_pending_changes, Collaborative.pending?(socket, socket.assigns.form))
            |> Helpers.set_editor_content(content)
            |> schedule_autosave()
            |> Collaborative.load_stash()
            |> put_flash(:info, gettext("The kept text is back in the document."))

          {:error, _} ->
            put_flash(socket, :error, gettext("Couldn't put the kept text back."))
        end
    end
  end

  defp take_refused(socket) do
    case Persistence.keep_screen_body(socket) do
      :ok -> {:noreply, Persistence.take_stored_body(socket)}
      {:error, _} -> {:noreply, Persistence.unkept(socket)}
    end
  end

  defp then_click(first, click) do
    fn socket ->
      {:noreply, socket} = first.(socket)

      if socket.assigns[:body_unkept],
        do:
          {:noreply,
           put_flash(
             socket,
             :warning,
             gettext("Your text is not saved and could not be kept: copy it out or retry first.")
           )},
        else: click.(socket)
    end
  end
end
