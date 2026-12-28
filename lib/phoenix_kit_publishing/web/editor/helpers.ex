defmodule PhoenixKit.Modules.Publishing.Web.Editor.Helpers do
  @moduledoc """
  Shared helper functions for the publishing editor.

  Contains utilities for URL building, language handling,
  virtual post creation, and other common operations.
  """

  require Logger

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.Web.Editor.ComponentDialog
  alias PhoenixKit.Modules.Publishing.Web.Editor.Translation
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML
  alias PhoenixKit.Modules.Storage
  alias PhoenixKit.Utils.Routes

  @handover_timeout_ms 1_500

  # ============================================================================
  # Language Helpers
  # ============================================================================

  @doc """
  Assigns current language with enabled/known status.
  """
  @spec assign_current_language(Phoenix.LiveView.Socket.t(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def assign_current_language(socket, language_code) do
    enabled_languages = socket.assigns[:all_enabled_languages] || []
    lang_info = Publishing.get_language_info(language_code)
    default_language = LanguageHelpers.get_primary_language()

    # The two names can show side by side ("Translate from <default> to
    # <current>"), so each is named alongside the other: an en-GB post on a
    # site with only en-US enabled reads "English (United Kingdom)" against
    # "English (United States)", not "English" twice.
    pair = [language_code, default_language]

    current_language_name =
      LanguageHelpers.display_name(lang_info, alongside: pair) ||
        String.upcase(language_code)

    default_language_name = get_language_name(default_language, alongside: pair)

    socket
    |> Phoenix.Component.assign(:current_language, language_code)
    |> Phoenix.Component.assign(:current_language_name, current_language_name)
    |> Phoenix.Component.assign(:default_language, default_language)
    |> Phoenix.Component.assign(:default_language_name, default_language_name)
    |> Phoenix.Component.assign(:is_primary_language, language_code == default_language)
    |> Phoenix.Component.assign(
      :current_language_enabled,
      Publishing.language_enabled?(language_code, enabled_languages)
    )
    |> Phoenix.Component.assign(:current_language_known, lang_info != nil)
    |> Translation.maybe_clear_completed_translation_status()
  end

  @doc """
  The name to show for a language code (`LanguageHelpers.display_name/2`;
  options as there), or the code upcased when no language has it.
  """
  @spec get_language_name(String.t(), keyword()) :: String.t()
  def get_language_name(language_code, opts \\ []) do
    LanguageHelpers.display_name(language_code, opts) || String.upcase(language_code)
  end

  @doc """
  Formats a list of language codes for display.
  """
  @spec format_language_list(term()) :: String.t()
  def format_language_list(language_codes) when is_list(language_codes) do
    count = length(language_codes)

    cond do
      count == 0 ->
        ""

      count <= 3 ->
        Enum.map_join(language_codes, ", ", &get_language_name(&1, alongside: language_codes))

      true ->
        "#{count} languages"
    end
  end

  def format_language_list(_), do: ""

  @doc """
  Gets the editor language from assigns.
  """
  @spec editor_language(map()) :: String.t()
  def editor_language(assigns) do
    assigns[:current_language] ||
      assigns |> Map.get(:post, %{}) |> Map.get(:language) ||
      hd(Publishing.enabled_language_codes())
  end

  @doc """
  Builds language data for the publishing_language_switcher component.
  """
  @spec build_editor_languages(map(), [String.t()], String.t()) :: [map()]
  def build_editor_languages(post, enabled_languages, current_language) do
    post_primary = LanguageHelpers.get_primary_language()

    all_languages =
      Publishing.order_languages_for_display(
        post.available_languages || [],
        enabled_languages,
        post_primary
      )

    language_statuses = Map.get(post, :language_statuses) || %{}

    Enum.map(all_languages, fn lang_code ->
      lang_info = Publishing.get_language_info(lang_code)
      content_exists = lang_code in (post.available_languages || [])
      is_current = lang_code == current_language
      is_enabled = Publishing.language_enabled?(lang_code, enabled_languages)
      is_known = lang_info != nil
      status = Map.get(language_statuses, lang_code)
      display_code = Publishing.get_display_code(lang_code, enabled_languages)

      %{
        code: lang_code,
        display_code: display_code,
        name: LanguageHelpers.display_name(lang_info, alongside: all_languages) || lang_code,
        flag: if(lang_info, do: lang_info.flag, else: ""),
        status: status,
        exists: content_exists,
        is_current: is_current,
        enabled: is_enabled,
        known: is_known,
        # is_default is used for ordering only, not for special UI treatment
        is_default: lang_code == post_primary,
        uuid: post[:uuid]
      }
    end)
  end

  # ============================================================================
  # URL Helpers
  # ============================================================================

  @doc """
  The public address the editor shows for a post (`Publishing.public_post_url/4`:
  the host's `:public_url` hook, else Publishing's own page while public pages
  are on), or `nil`: not published, no slug or date yet, or no public page.
  A path (`/…`) or an absolute URL; `PublicUrl.absolute/2` makes it an href.
  """
  @spec build_public_url(map(), String.t() | nil) :: String.t() | nil
  def build_public_url(post, language) do
    if Constants.published?(Map.get(post.metadata, :status)) do
      build_url_for_mode(post, language)
    else
      nil
    end
  end

  defp build_url_for_mode(post, language) do
    group_slug = post.group || "group"

    mode = Map.get(post, :mode)

    cond do
      Constants.slug_mode?(mode) -> build_slug_mode_url(group_slug, post, language)
      Constants.timestamp_mode?(mode) -> build_timestamp_mode_url(group_slug, post, language)
      true -> nil
    end
  end

  defp build_slug_mode_url(group_slug, post, language) do
    if post.slug do
      Publishing.public_post_url(group_slug, post, language)
    else
      nil
    end
  end

  defp build_timestamp_mode_url(group_slug, post, language) do
    if post.metadata.published_at do
      case DateTime.from_iso8601(post.metadata.published_at) do
        {:ok, _datetime, _} -> Publishing.public_post_url(group_slug, post, language)
        _ -> nil
      end
    else
      nil
    end
  end

  @doc """
  Builds the inline `<Image>` PHK component markup for a storage file.

  The component carries the **file UUID**, not a resolved URL — the renderer
  (`PhoenixKit.Modules.Shared.Components.Image`) resolves it to a URL at render
  time via `Storage.get_public_url_by_uuid/2`. Storing the UUID instead of a
  signed URL keeps the reference stable across `url_prefix` changes,
  `secret_key_base` rotation, and content moved between environments — the same
  late-resolution the featured image already uses.

  Alt text is derived from the file's original name (falling back to `"Image"`),
  sanitised so it can't break out of the XML attribute.
  """
  @spec image_component_markup(String.t()) :: String.t()
  def image_component_markup(file_uuid) when is_binary(file_uuid) do
    # The uuid comes from the server-side media picker, so it's a real UUID in
    # practice — but strip anything outside the UUID charset before interpolating
    # into markup that flows through the `escape: false` renderer, so the insert
    # path stays safe even if it ever accepts a less-trusted id. (alt text is
    # already sanitised in alt_from_filename/1.)
    safe_uuid = String.replace(file_uuid, ~r/[^0-9a-fA-F-]/, "")
    ~s(\n<Image file_uuid="#{safe_uuid}"#{alt_attr(file_uuid)}/>\n)
  end

  # No alt from a name that says nothing ("image.png" from a clipboard,
  # "Screenshot 2026-…", "IMG_1234"): the writer adds one in the form, and
  # meanwhile the page takes the media library's own text for the file.
  defp alt_attr(file_uuid) do
    case alt_from_file(file_uuid) do
      "" -> ""
      alt -> ~s( alt="#{alt}")
    end
  end

  @doc """
  Marks the editor clean — to us AND to Leaf.

  "The content is saved now" has to be said twice, because two things track
  it independently: `has_pending_changes`, which drives the badge and arms
  autosave, and Leaf's own snapshot, which drives its navigation guard. Only
  the first was ever set, so the guard believed every saved post still had
  unsaved work and challenged the reader on every refresh and every attempt
  to leave.

  One function rather than a line at each of the dozen places that go clean,
  because that is exactly the shape that drifted the first time.

  `send_update` messages are processed after the current handler returns,
  in order, so a `set_editor_content/2` in the same pipeline — which carries
  its own `mark_saved` — never races this one.
  """
  @spec mark_clean(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def mark_clean(socket) do
    Phoenix.LiveView.send_update(Leaf, id: "content-editor", action: :mark_saved)
    Phoenix.Component.assign(socket, :has_pending_changes, false)
  end

  @doc """
  Replaces the text in the editor — ours AND Leaf's.

  `@content` reaches Leaf once, on its first render: the surface is
  `phx-update="ignore"`, so assigning a new value afterwards changes nothing
  on screen. A new document reaches the client through `action: :set_content`
  alone: a language or version switch, a reload after someone else saved, a
  kept text put back. (These once pushed a `"set-content"` event, which only
  core's old MarkdownEditor hook listened for, and left the previous text on
  screen.)

  `mark_saved` follows `has_pending_changes` as it stands when this is
  called, so the two clean-state trackers (`mark_clean/1`) keep agreeing:
  a buffer adopted with pending work stays dirty, a reload reads clean.

  The document is also asked straight back, through a flush with a
  correlation ref. Leaf runs its commands in order, so the `{:leaf_flushed,
  ref}` reply can only arrive once the surface holds `content`; anything
  the surface says before it — Leaf flushes on blur, and the click that
  switches language or version blurs the editor first — was typed into or
  flushed out of the document just replaced. The editor drops those until
  the ref is back (`awaiting_buffer_ref`), which is what stopped a switch
  from autosaving the English body into the Russian row.
  """
  @spec set_editor_content(Phoenix.LiveView.Socket.t(), String.t() | nil, keyword()) ::
          Phoenix.LiveView.Socket.t()
  def set_editor_content(socket, content, opts \\ []) do
    content = content || ""
    ref = "buffer-#{System.unique_integer([:positive])}"

    Phoenix.LiveView.send_update(Leaf,
      id: "content-editor",
      action: :set_content,
      content: content,
      mark_saved: !socket.assigns[:has_pending_changes]
    )

    Phoenix.LiveView.send_update(Leaf, id: "content-editor", action: :flush, ref: ref)
    # An unanswered hand-over is retried once, then abandoned (`Web.Editor`).
    Process.send_after(self(), {:handover_check, ref}, @handover_timeout_ms)

    socket
    # A component form open on the text being replaced holds a ref (or a
    # bookmark) into it: closed and released.
    |> ComponentDialog.close()
    |> Phoenix.Component.assign(:content, content)
    |> Phoenix.Component.assign(:awaiting_buffer_ref, ref)
    # Every hand-over bumps the generation: a click that was waiting on a
    # flush from BEFORE this one holds a reply carrying the replaced
    # document's text, and must not apply it (`Web.Editor`'s pending-flush
    # clauses compare the generation the click armed at).
    |> Phoenix.Component.assign(
      :handover_generation,
      (socket.assigns[:handover_generation] || 0) + 1
    )
    |> then(fn socket ->
      if Keyword.get(opts, :retry, false),
        do: socket,
        else: Phoenix.Component.assign(socket, :handover_retried?, false)
    end)
  end

  @doc """
  A `<Gallery>` block wrapping one `<Image>` line per chosen file.

  Uuids rather than signed URLs: the URL is then resolved at render time, so
  the post survives a change of storage prefix or signing secret instead of
  carrying a frozen link that quietly rots.
  """
  @spec gallery_markup(list()) :: String.t()
  def gallery_markup(file_uuids) when is_list(file_uuids) do
    ~s(\n<Gallery height="520" radius="420" turns="2">\n#{gallery_images(file_uuids)}\n</Gallery>\n)
  end

  @doc "One `<Image>` line per chosen file: a gallery's body."
  @spec gallery_images(list()) :: String.t()
  def gallery_images(file_uuids) when is_list(file_uuids) do
    file_uuids
    |> Enum.filter(&is_binary/1)
    |> Enum.map_join("\n", fn uuid ->
      safe = String.replace(uuid, ~r/[^0-9a-fA-F-]/, "")
      ~s(<Image file_uuid="#{safe}"#{alt_attr(uuid)}/>)
    end)
  end

  @doc """
  What a new translation does not take from the language it is made from:
  its title, its URL slug and that language's own featured image (issue #74),
  so it starts on the version's shared image.
  """
  @spec blank_translation_metadata(map()) :: map()
  def blank_translation_metadata(metadata) when is_map(metadata) do
    shared =
      case Map.fetch(metadata, :featured_image_shared_uuid) do
        {:ok, uuid} ->
          uuid

        :error ->
          if metadata[:featured_image_override_uuid],
            do: nil,
            else: metadata[:featured_image_uuid]
      end

    %{
      title: "",
      url_slug: nil,
      featured_image_uuid: shared,
      featured_image_override_uuid: nil
    }
  end

  @doc """
  A title for a picked file, from its original name (`"Image"` when it has
  none), safe inside an attribute.
  """
  @spec media_title(String.t()) :: String.t()
  def media_title(file_uuid) when is_binary(file_uuid), do: name_from_file(file_uuid) || "Image"

  @doc """
  An inline `<Audio>` player for a chosen file. Distinct from the settings
  drawer's "Audio version", which is the whole post read aloud — this one drops a
  player at the cursor.
  """
  @spec audio_component_markup(String.t()) :: String.t()
  def audio_component_markup(file_uuid) when is_binary(file_uuid) do
    safe = String.replace(file_uuid, ~r/[^0-9a-fA-F-]/, "")
    ~s(\n<Audio file_uuid="#{safe}" title="#{media_title(file_uuid)}"/>\n)
  end

  # The tags whose `file_uuid` is a picture. Audio carries a file too, but drawn
  # as an image it would be a broken icon.
  @picture_components ~w(Image Showcase)

  @doc """
  Which picture a PHK component stands for: Leaf's `media_url`.

  Leaf draws a block for every component but cannot tell that a `file_uuid` is
  an image, nor sign a URL for it. The gate is the public renderer's
  (`Shared.uuid_format?/1`), so the editor never shows a picture the published
  page would not. The uuid is lowercased because the file route checks the
  token against the stored one.
  """
  @spec component_media_url(String.t(), map()) :: String.t() | nil
  def component_media_url(tag, %{"file_uuid" => file_uuid}) when tag in @picture_components do
    if Shared.uuid_format?(file_uuid) do
      Storage.URLSigner.signed_url(String.downcase(file_uuid), "medium")
    end
  end

  def component_media_url(_tag, _attrs), do: nil

  @doc """
  How each PHK component is drawn in the editor (Leaf's `tag_previews` kinds):
  the ones whose look is part of what they mean. The rest keep Leaf's generic
  block.
  """
  @spec component_tag_previews() :: %{String.t() => atom()}
  def component_tag_previews do
    %{
      "Headline" => :headline,
      "Showcase" => :split,
      "CTA" => :button,
      "Embed" => :frame,
      "Audio" => :audio
    }
  end

  # A picture's alt text: the file's name, or "" when it says nothing about
  # the picture. A title (`media_title/1`) keeps such a name: "01" is a track.
  defp alt_from_file(file_uuid) do
    case name_from_file(file_uuid) do
      nil -> "Image"
      name -> if generic_name?(name), do: "", else: name
    end
  end

  defp name_from_file(file_uuid) do
    case safe_get_file(file_uuid) do
      %{original_file_name: name} when is_binary(name) and name != "" ->
        clean_filename(name)

      _ ->
        nil
    end
  end

  # Turn a stored filename into human-ish text, stripped of any characters
  # that would terminate the `alt="..."` attribute or the component tag.
  defp clean_filename(name) do
    name
    |> Path.rootname()
    |> String.replace(~r/[_-]+/u, " ")
    |> String.replace(~r/["'<>\r\n]/u, "")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.slice(0, 100)
    |> case do
      "" -> nil
      text -> text
    end
  end

  @generic_names ~r/^(?:image|pasted image|clipboard|photo|picture|untitled|screenshot.*|screen shot.*|bildschirmfoto.*|capture(?: ?\d.*| d.?[ée]cran.*)?|img ?\d*|dsc ?\d*|dscn ?\d*|pxl ?\d.*|\d+)$/iu

  defp generic_name?(alt), do: Regex.match?(@generic_names, alt)

  # Best-effort: a storage/repo hiccup must never block inserting an image —
  # we just fall back to a generic alt. Logged at debug so a persistent failure
  # (every image degrading to alt="Image") is still diagnosable.
  defp safe_get_file(file_uuid) do
    Storage.get_file(file_uuid)
  rescue
    error ->
      Logger.debug(
        "Publishing: failed to resolve file #{file_uuid} for alt text: #{inspect(error)}"
      )

      nil
  end

  # ============================================================================
  # Virtual Post Building
  # ============================================================================

  @doc """
  Builds a virtual post for new post creation.
  """
  @spec build_virtual_post(String.t(), term(), String.t(), DateTime.t()) :: map()
  def build_virtual_post(group_slug, "slug", primary_language, now) do
    %{
      group: group_slug,
      date: nil,
      time: nil,
      metadata: %{
        title: "",
        status: "draft",
        published_at: DateTime.to_iso8601(now),
        slug: "",
        featured_image_uuid: nil
      },
      content: "",
      language: primary_language,
      available_languages: [],
      mode: :slug,
      slug: nil
    }
  end

  def build_virtual_post(group_slug, _mode, primary_language, now) do
    # The post's address is on the site's clock, as `Posts.create_post/2`
    # stamps it.
    wall = Constants.to_site_wall(now)
    date = DateTime.to_date(wall)
    time = DateTime.to_time(wall)

    %{
      group: group_slug,
      date: date,
      time: time,
      metadata: %{
        title: "",
        status: "draft",
        published_at: DateTime.to_iso8601(now),
        featured_image_uuid: nil
      },
      content: "",
      language: primary_language,
      available_languages: [],
      mode: :timestamp
    }
  end

  @doc """
  Builds a virtual translation for a new language.
  """
  @spec build_virtual_translation(
          map(),
          String.t() | nil,
          String.t(),
          Phoenix.LiveView.Socket.t()
        ) :: map()
  def build_virtual_translation(post, group_slug, new_language, socket) do
    post
    |> Map.put(:language, new_language)
    |> Map.put(:group, group_slug || "group")
    |> Map.put(:content, "")
    # The url_slug is the source language's: a new translation gets one from
    # its own title instead (issue #54), so it must not start with this one.
    |> Map.put(:metadata, Map.merge(post.metadata, blank_translation_metadata(post.metadata)))
    |> Map.put(:url_slug, nil)
    |> Map.put(:mode, post.mode)
    |> Map.put(:slug, post.slug || Map.get(socket.assigns.form, "slug"))
  end

  # ============================================================================
  # Featured Image Helpers
  # ============================================================================

  @doc """
  Gets the preview URL for a featured image.
  """
  @spec featured_image_preview_url(term()) :: String.t() | nil
  def featured_image_preview_url(value) do
    case sanitize_featured_image_uuid(value) do
      nil ->
        nil

      file_uuid ->
        PublishingHTML.featured_image_url(
          %{metadata: %{featured_image_uuid: file_uuid}},
          "medium"
        )
    end
  end

  @doc """
  The URL the editor's audio preview plays: the post's audio file as the
  public page serves it (`Web.HTML`'s player), or `nil` while the field holds
  no file uuid.
  """
  @spec audio_preview_url(term()) :: String.t() | nil
  def audio_preview_url(value) do
    with uuid when is_binary(uuid) <- sanitize_featured_image_uuid(value),
         {:ok, uuid} <- Ecto.UUID.cast(uuid) do
      PhoenixKit.Modules.Storage.URLSigner.signed_url(uuid, "original")
    else
      _ -> nil
    end
  end

  @doc """
  Sanitizes a featured image ID value.
  """
  @spec sanitize_featured_image_uuid(term()) :: String.t() | nil
  def sanitize_featured_image_uuid(value) when is_binary(value) do
    value
    |> String.trim()
    |> case do
      "" -> nil
      trimmed -> trimmed
    end
  end

  def sanitize_featured_image_uuid(_), do: nil

  # ============================================================================
  # URL Construction Helpers
  # ============================================================================

  @doc """
  Builds the URL for a post overview page.
  """
  @spec build_post_url(String.t(), map()) :: String.t()
  def build_post_url(group_slug, post) do
    Routes.path("/admin/publishing/#{group_slug}/#{require_uuid!(post)}")
  end

  @doc """
  Builds the URL for the post editor.

  Options: `:version`, `:lang`
  """
  @spec build_edit_url(String.t(), map(), keyword()) :: String.t()
  def build_edit_url(group_slug, post, opts \\ []) do
    uuid = require_uuid!(post)
    base = "/admin/publishing/#{group_slug}/#{uuid}/edit"
    params = build_query_params(opts)

    if params == "" do
      Routes.path(base)
    else
      Routes.path("#{base}?#{params}")
    end
  end

  @doc """
  Builds the URL for the post preview.
  """
  @spec build_preview_url(String.t(), map()) :: String.t()
  def build_preview_url(group_slug, post) do
    Routes.path("/admin/publishing/#{group_slug}/#{require_uuid!(post)}/preview")
  end

  @doc """
  Builds the URL for creating a new post.
  """
  @spec build_new_post_url(String.t()) :: String.t()
  def build_new_post_url(group_slug) do
    Routes.path("/admin/publishing/#{group_slug}/new")
  end

  defp build_query_params(opts) do
    params =
      []
      |> maybe_add_param("v", opts[:version])
      |> maybe_add_param("lang", opts[:lang])

    URI.encode_query(params)
  end

  defp maybe_add_param(params, _key, nil), do: params
  defp maybe_add_param(params, key, value), do: [{key, value} | params]

  defp require_uuid!(post) do
    case post[:uuid] do
      nil -> raise ArgumentError, "post UUID is required for URL construction, got nil"
      uuid -> uuid
    end
  end
end
