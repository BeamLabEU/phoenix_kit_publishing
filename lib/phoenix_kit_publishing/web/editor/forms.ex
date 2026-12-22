defmodule PhoenixKit.Modules.Publishing.Web.Editor.Forms do
  @moduledoc """
  Form building and management for the publishing editor.

  Handles form construction, normalization, slug tracking,
  and form state management.
  """

  use Gettext, backend: PhoenixKitPublishing.Gettext

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.PublishingVersion

  # ============================================================================
  # Form Building
  # ============================================================================

  @doc """
  Builds a form map from a post.
  """
  @spec post_form(map()) :: map()
  def post_form(%{stored_form: _} = post), do: post |> Map.delete(:stored_form) |> post_form()

  def post_form(post) do
    base_form(post)
    |> add_slug_field_if_needed(post)
    |> normalize_form()
  end

  @doc """
  Build form for a post, handling new translations appropriately.

  For new translations (no content in DB yet), inherits status from the primary language.
  For existing content, uses the record's own status to avoid confusion between
  what the dropdown shows and what the language switcher shows.
  """
  @spec post_form_with_primary_status(term(), map(), integer() | nil) :: map()
  def post_form_with_primary_status(_group_slug, post, version) do
    form = post_form(post)
    primary_language = LanguageHelpers.get_primary_language()
    original_language = post[:original_language] || post.language
    is_new_translation = Map.get(post, :is_new_translation, false)

    # If primary language OR existing translation (not new), use own status
    if original_language == primary_language or not is_new_translation do
      form
    else
      # For NEW translations only, inherit status from primary language as a default
      case Publishing.read_post_by_uuid(post.uuid, primary_language, version) do
        {:ok, primary_post} ->
          primary_status = Map.get(primary_post.metadata, :status, "draft")
          Map.put(form, "status", primary_status)

        {:error, _} ->
          form
      end
    end
  end

  defp base_form(post) do
    %{
      "title" => get_title_for_form(post),
      "status" => post.metadata.status || "draft",
      "published_at" => get_published_at(post),
      # The version's shared image, and this language's own one in its place
      # (issue #74). `:featured_image_uuid` on the post map is what the
      # language SHOWS (override first), so the shared field reads the shared
      # value, or a translation's save would write its own picture over
      # every language's.
      "featured_image_uuid" => shared_featured_image(post.metadata),
      "featured_image_override_uuid" =>
        Map.get(post.metadata, :featured_image_override_uuid) || "",
      "featured" => Map.get(post.metadata, :featured, false),
      "allow_version_access" => Map.get(post.metadata, :allow_version_access, false),
      "sitemap_exclude" => Map.get(post.metadata, :sitemap_exclude, false),
      "version_label" => Map.get(post.metadata, :version_label) || "",
      # A list, unlike every other field here. It never reaches an <input>:
      # the picker edits it through its own events and the save path reads it
      # straight off the form, which is also what makes it participate in
      # dirty-tracking and collaborative sync for free.
      "category_uuids" => Map.get(post.metadata, :category_uuids, []),
      "url_slug" => get_url_slug_for_form(post),
      "audio_uuid" => Map.get(post.metadata, :audio_uuid) || "",
      "og_title" => og_field(post, "title"),
      "og_description" => og_field(post, "description"),
      "og_image_uuid" => og_field(post, "image_uuid"),
      # Rows, not a map: the form keeps them as typed (a new row starts
      # blank), and `custom_fields_map/1` is what the save writes.
      "custom_fields" =>
        post.metadata
        |> Map.get(:custom_fields, %{})
        |> Enum.sort()
        |> Enum.map(fn {key, value} -> %{"key" => key, "value" => value} end)
    }
  end

  # Reads a per-language OpenGraph override field off post.metadata.og, which the
  # mapper populates from content.data["og"]. `:og` may be nil (no override yet).
  defp og_field(post, key) do
    (Map.get(post.metadata, :og) || %{}) |> Map.get(key) |> Kernel.||("")
  end

  defp get_title_for_form(post) do
    title = Map.get(post.metadata, :title) || Map.get(post.metadata, "title") || ""
    if title == Constants.default_title(), do: "", else: title
  end

  # A post with no published_at used to get a FRESH `now` on every call, so
  # `dirty?/3` compared this call's minute against the last one and flipped the
  # post to "Unsaved changes" the moment the clock ticked over — with nothing
  # typed. Absent means absent; the writer picks a date or publishing stamps one.
  #
  # The form holds the site's wall clock (`"YYYY-MM-DDTHH:MM"`), the time the
  # field is labelled with; the stored value is an instant.
  defp get_published_at(post), do: wall_stamp(post.metadata.published_at)

  @doc """
  A publication date as the form holds it: the `"YYYY-MM-DDTHH:MM"` wall
  clock of the site — an instant (an ISO 8601 stamp with an offset, or a
  `DateTime`) moved into the site's zone, a wall-clock stamp cut to the
  minute. `""` for nothing; text that is neither is returned as it is.
  """
  @spec wall_stamp(term()) :: String.t()
  def wall_stamp(nil), do: ""
  def wall_stamp(%DateTime{} = instant), do: Constants.wall_stamp(instant)

  def wall_stamp(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        ""

      match?({:ok, _, _}, DateTime.from_iso8601(trimmed)) ->
        {:ok, instant, _} = DateTime.from_iso8601(trimmed)
        Constants.wall_stamp(instant)

      Regex.match?(~r/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d+)?)?$/, trimmed) ->
        binary_part(trimmed, 0, 16)

      true ->
        trimmed
    end
  end

  def wall_stamp(_value), do: ""

  defp get_url_slug_for_form(post) do
    url_slug_from_metadata = Map.get(post.metadata, :url_slug)
    url_slug_from_post = Map.get(post, :url_slug)

    cond do
      url_slug_from_metadata not in [nil, ""] ->
        url_slug_from_metadata

      url_slug_from_post not in [nil, ""] and url_slug_from_post != post.slug ->
        url_slug_from_post

      # A saved row without a url_slug is served under the post slug: show
      # that, so an empty field only ever means "generate it from the title"
      # (`restore_default_url_slug` in Persistence) and never moves a URL
      # nobody touched.
      saved_language?(post) ->
        post.slug || ""

      true ->
        ""
    end
  end

  defp saved_language?(post),
    do: Map.get(post, :language) in (Map.get(post, :available_languages) || [])

  defp add_slug_field_if_needed(form, post) do
    case get_post_mode(post) do
      :slug -> Map.put(form, "slug", get_post_slug(post))
      _ -> form
    end
  end

  defp get_post_mode(post) do
    Map.get(post, :mode) || Map.get(post, "mode")
  end

  defp get_post_slug(post) do
    post.slug || post["slug"] || Map.get(post.metadata, :slug) || ""
  end

  # ============================================================================
  # Form Normalization
  # ============================================================================

  @doc """
  Normalizes a form map to ensure consistent values.
  """
  @spec normalize_form(term()) :: map()
  def normalize_form(form) when is_map(form) do
    title = normalize_string(form, "title")
    featured_image_uuid = normalize_string(form, "featured_image_uuid")
    url_slug = normalize_slug(form, "url_slug")

    base =
      %{
        "title" => title,
        "status" => Map.get(form, "status", "draft") || "draft",
        "published_at" => normalize_published_at(Map.get(form, "published_at")),
        "featured_image_uuid" => featured_image_uuid,
        "featured_image_override_uuid" => normalize_string(form, "featured_image_override_uuid"),
        "featured" => normalize_featured_flag(form),
        "allow_version_access" => Map.get(form, "allow_version_access") in [true, "true", "on"],
        "sitemap_exclude" => Map.get(form, "sitemap_exclude") in [true, "true", "on"],
        "version_label" => normalize_string(form, "version_label"),
        # This rebuilds the form from a whitelist, so anything not named here
        # is dropped — and this one runs on every keystroke. Left out, a
        # category selection would survive exactly until the writer typed the
        # next character in the title.
        "category_uuids" => normalize_category_uuids(form),
        "url_slug" => url_slug,
        "audio_uuid" => normalize_string(form, "audio_uuid"),
        "og_title" => normalize_string(form, "og_title"),
        "og_description" => normalize_string(form, "og_description"),
        "og_image_uuid" => normalize_string(form, "og_image_uuid"),
        "custom_fields" => custom_field_rows(Map.get(form, "custom_fields"))
      }

    case Map.fetch(form, "slug") do
      {:ok, slug} ->
        Map.put(base, "slug", slug |> to_string() |> String.trim() |> String.downcase())

      :error ->
        base
    end
  end

  def normalize_form(_),
    do: %{
      "title" => "",
      "status" => "draft",
      "published_at" => "",
      "slug" => "",
      "featured_image_uuid" => "",
      "featured_image_override_uuid" => "",
      "featured" => false,
      "allow_version_access" => false,
      "sitemap_exclude" => false,
      "version_label" => "",
      "category_uuids" => [],
      "url_slug" => "",
      "audio_uuid" => "",
      "og_title" => "",
      "og_description" => "",
      "og_image_uuid" => "",
      "custom_fields" => []
    }

  # Normalizes the editor's featured checkbox (hidden "false" + checkbox "true"
  # idiom, or a boolean from base_form) into a plain boolean.
  defp normalize_featured_flag(form) do
    Map.get(form, "featured") in [true, "true", "on"]
  end

  # Missing key -> [] rather than nil, so the form always answers the same
  # shape and the picker never has to guard. The save path distinguishes
  # "not submitted" from "empty" further down, on the params map.
  defp normalize_category_uuids(form) do
    case Map.get(form, "category_uuids") do
      list when is_list(list) -> list |> Enum.filter(&is_binary/1) |> Enum.uniq()
      _ -> []
    end
  end

  defp normalize_published_at(value), do: wall_stamp(value)

  # ============================================================================
  # Form Tracking
  # ============================================================================

  @doc """
  Assigns form with tracking for slug auto-generation.
  """
  @spec assign_form_with_tracking(Phoenix.LiveView.Socket.t(), map(), keyword()) ::
          Phoenix.LiveView.Socket.t()
  def assign_form_with_tracking(socket, form, opts \\ []) do
    {slug_manually_set, last_auto_slug} = resolve_slug_tracking(socket, form, opts)
    {url_slug_manually_set, last_auto_url_slug} = resolve_url_slug_tracking(socket, form, opts)

    socket
    |> Phoenix.Component.assign(:form, form)
    |> Phoenix.Component.assign(:last_auto_slug, last_auto_slug)
    |> Phoenix.Component.assign(:slug_manually_set, slug_manually_set)
    |> Phoenix.Component.assign(:last_auto_url_slug, last_auto_url_slug)
    |> Phoenix.Component.assign(:url_slug_manually_set, url_slug_manually_set)
  end

  @doc """
  Assigns the form of a post just read from the database.

  A stored slug starts out locked (`slug_manually_set` / `url_slug_manually_set`
  true) unless it still follows the saved title of a post that was never public —
  see `slug_locked?/3`. Without this, opening a published post and fixing a typo
  re-derived its slug from the title and moved its live URL.
  """
  @spec assign_loaded_form(Phoenix.LiveView.Socket.t(), map(), map()) ::
          Phoenix.LiveView.Socket.t()
  def assign_loaded_form(socket, form, post) do
    title = Map.get(form, "title", "")
    url_slug = Map.get(form, "url_slug", "")

    assign_form_with_tracking(socket, form,
      slug_manually_set: slug_locked?(post, Map.get(form, "slug", ""), title),
      url_slug_manually_set: slug_locked?(post, url_slug, title),
      last_auto_url_slug: ""
    )
  end

  @doc """
  Whether a stored slug must stay as it is when the title changes.

  A blank slug is never locked. Otherwise it is locked once the post has had a
  public version (published or archived), or when it no longer follows the
  title (a hand-picked slug). An auto slug with a uniqueness suffix (`title-2`)
  still follows its title.
  """
  @spec slug_locked?(map(), String.t() | nil, String.t() | nil) :: boolean()
  def slug_locked?(_post, slug, _title) when slug in [nil, ""], do: false

  def slug_locked?(post, slug, title),
    do: ever_public?(post) or not follows_title?(slug, title)

  @doc """
  Whether any saved version of the post has been public. Reads the persisted
  `version_statuses`, never the form's status, so a status the form holds
  but has not saved does not count.
  """
  @spec ever_public?(map() | nil) :: boolean()
  def ever_public?(post) when is_map(post) do
    public = [Constants.status_published(), Constants.status_archived()]

    post
    |> Map.get(:version_statuses)
    |> Kernel.||(%{})
    |> Map.values()
    |> Enum.any?(&(&1 in public))
  end

  def ever_public?(_post), do: false

  defp follows_title?(slug, title) do
    base =
      case Publishing.slugify(title || "") do
        "" -> "untitled"
        generated -> generated
      end

    slug == base or Regex.match?(~r/\A#{Regex.escape(base)}-\d+\z/, slug)
  end

  @doc """
  The url_slug a translation gets when it is saved with the field empty: one
  slugified from its own title, so an `et` page is not served under a
  transliteration of the primary language's title. Falls back to the post slug
  when the title gives nothing.
  """
  @spec default_translation_url_slug(String.t() | nil, String.t() | nil) :: String.t()
  def default_translation_url_slug(title, post_slug) do
    case Publishing.slugify(title || "") do
      "" -> post_slug || ""
      slug -> slug
    end
  end

  defp resolve_slug_tracking(socket, form, opts) do
    slug = Map.get(form, "slug", "")

    manually_set =
      case Keyword.fetch(opts, :slug_manually_set) do
        {:ok, value} -> value
        :error -> Map.get(socket.assigns, :slug_manually_set, false)
      end

    last_auto =
      case Keyword.fetch(opts, :last_auto_slug) do
        {:ok, value} -> value
        :error -> slug
      end

    {manually_set, last_auto}
  end

  defp resolve_url_slug_tracking(socket, form, opts) do
    url_slug = Map.get(form, "url_slug", "")
    post_slug = Map.get(socket.assigns.post || %{}, :slug, "")

    manually_set =
      case Keyword.fetch(opts, :url_slug_manually_set) do
        {:ok, value} ->
          value

        :error ->
          existing = Map.get(socket.assigns, :url_slug_manually_set, false)
          existing || (url_slug != "" and url_slug != post_slug)
      end

    last_auto =
      case Keyword.fetch(opts, :last_auto_url_slug) do
        {:ok, value} -> value
        :error -> Map.get(socket.assigns, :last_auto_url_slug, "")
      end

    {manually_set, last_auto}
  end

  # ============================================================================
  # Slug Generation from Title
  # ============================================================================

  @doc """
  Updates slug from title if applicable.
  Returns {socket, new_form, slug_events}.
  """
  @spec maybe_update_slug_from_title(Phoenix.LiveView.Socket.t(), String.t() | nil, keyword()) ::
          {Phoenix.LiveView.Socket.t(), map(), [{String.t(), map()}]}
  def maybe_update_slug_from_title(socket, title, opts \\ []) do
    title = title || ""

    default_language = Map.get(socket.assigns, :default_language)
    current_language = Map.get(socket.assigns, :current_language)

    cond do
      socket.assigns.group_mode != "slug" or String.trim(title) == "" ->
        no_slug_update(socket)

      # When editing the site default language, update the post-level slug
      default_language == nil or current_language == default_language ->
        maybe_update_primary_slug_from_title(socket, title, opts)

      # When editing other languages, update the per-language url_slug
      true ->
        maybe_update_translation_url_slug_from_title(socket, title, opts)
    end
  end

  defp maybe_update_primary_slug_from_title(socket, title, opts) do
    force? = Keyword.get(opts, :force, false)
    slug_manually_set? = Map.get(socket.assigns, :slug_manually_set, false)

    # `ever_public?` covers a post published during this session: the lock
    # computed on load predates it.
    if not force? and (slug_manually_set? or ever_public?(socket.assigns.post)) do
      no_slug_update(socket)
    else
      socket = maybe_warn_slug_truncated(socket, title)
      current_slug = socket.assigns.post.slug || Map.get(socket.assigns.form, "slug", "")

      case Publishing.generate_unique_slug(socket.assigns.group_slug, title, nil,
             current_slug: current_slug
           ) do
        {:ok, ""} -> no_slug_update(socket)
        {:ok, new_slug} -> apply_new_slug(socket, new_slug)
        {:error, _reason} -> no_slug_update(socket)
      end
    end
  end

  defp maybe_update_translation_url_slug_from_title(socket, title, opts) do
    force? = Keyword.get(opts, :force, false)
    url_slug_manually_set? = Map.get(socket.assigns, :url_slug_manually_set, false)

    # No in-session `ever_public?` check here: a translation added to a live
    # post becomes one of its languages on the first autosave, and locking
    # then would freeze its URL at however much title was typed by that
    # point. The lock from `assign_loaded_form/3` covers a reopened one.
    if not force? and url_slug_manually_set? do
      no_slug_update(socket)
    else
      socket = maybe_warn_slug_truncated(socket, title)
      new_url_slug = Publishing.slugify(title)
      current_url_slug = Map.get(socket.assigns.form, "url_slug", "")

      if new_url_slug == "" do
        no_slug_update(socket)
      else
        apply_new_url_slug(socket, new_url_slug, current_url_slug)
      end
    end
  end

  defp no_slug_update(socket), do: {socket, socket.assigns.form, []}

  # Auto-generated slugs never error — they truncate to fit. While the title is
  # over the URL cap, keep the warning present: `update_meta` clear_flash's up
  # front on every keystroke, so we must re-assert it each time the slug is
  # still truncated (a once-only false->true guard let an unrelated keystroke
  # wipe the warning while the slug was still cut). It clears when the title
  # shrinks back under the cap.
  defp maybe_warn_slug_truncated(socket, title) do
    if Publishing.slug_truncated?(title) do
      Phoenix.LiveView.put_flash(
        socket,
        :warning,
        gettext(
          "The title was too long for a URL, so the slug was shortened. Edit it manually if you'd like a different one."
        )
      )
    else
      socket
    end
  end

  defp apply_new_slug(socket, new_slug) do
    current_slug = Map.get(socket.assigns.form, "slug", "")

    if new_slug != current_slug do
      form =
        socket.assigns.form
        |> Map.put("slug", new_slug)
        |> normalize_form()

      socket =
        socket
        |> Phoenix.Component.assign(:last_auto_slug, new_slug)
        |> Phoenix.Component.assign(:slug_manually_set, false)

      {socket, form, [{"update-slug", %{slug: new_slug}}]}
    else
      socket =
        socket
        |> Phoenix.Component.assign(:last_auto_slug, new_slug)
        |> Phoenix.Component.assign(:slug_manually_set, false)

      {socket, socket.assigns.form, []}
    end
  end

  defp apply_new_url_slug(socket, new_url_slug, current_url_slug) do
    if new_url_slug != current_url_slug do
      form =
        socket.assigns.form
        |> Map.put("url_slug", new_url_slug)
        |> normalize_form()

      socket =
        socket
        |> Phoenix.Component.assign(:last_auto_url_slug, new_url_slug)
        |> Phoenix.Component.assign(:url_slug_manually_set, false)

      {socket, form, [{"update-url-slug", %{url_slug: new_url_slug}}]}
    else
      socket =
        socket
        |> Phoenix.Component.assign(:last_auto_url_slug, new_url_slug)
        |> Phoenix.Component.assign(:url_slug_manually_set, false)

      {socket, socket.assigns.form, []}
    end
  end

  @doc """
  Preserve auto-generated url_slug when browser sends empty value.
  """
  @spec preserve_auto_url_slug(map(), Phoenix.LiveView.Socket.t()) :: map()
  def preserve_auto_url_slug(params, socket) do
    browser_url_slug = Map.get(params, "url_slug", "")
    last_auto = Map.get(socket.assigns, :last_auto_url_slug, "")
    manually_set = Map.get(socket.assigns, :url_slug_manually_set, false)

    if browser_url_slug == "" and last_auto != "" and not manually_set do
      Map.put(params, "url_slug", last_auto)
    else
      params
    end
  end

  # ============================================================================
  # Change Detection
  # ============================================================================

  @doc """
  Checks if the form has changes compared to the original post.
  """
  @spec dirty?(map(), map(), String.t() | nil) :: boolean()
  def dirty?(post, form, content) do
    comparable(normalize_form(form)) != comparable(stored_form(post)) || content != post.content
  end

  @doc """
  The form of the post as it was read from the database: `post_form/1` of
  it, or — once the editor has mirrored the form into the post map (status,
  slugs, for the URL preview) — the copy taken before that. What a save
  writes and what reads as unsaved are measured against this.
  """
  @spec stored_form(map()) :: map()
  def stored_form(%{stored_form: form}) when is_map(form), do: form
  def stored_form(post), do: post_form(post)

  @doc """
  The form fields that differ from the post as stored — what a save of an
  existing post writes (`Persistence`), compared the way `dirty?/3` compares.
  """
  @spec changed_fields(map(), map()) :: [String.t()]
  def changed_fields(post, form) do
    current = comparable(normalize_form(form))
    stored = comparable(stored_form(post))

    current
    |> Map.keys()
    |> Enum.filter(&(Map.has_key?(stored, &1) and Map.get(current, &1) != Map.get(stored, &1)))
    |> Enum.sort()
  end

  # Custom fields compare by what a save would write: rows in another order,
  # or a blank row just added, are no change.
  defp comparable(form), do: Map.update(form, "custom_fields", %{}, &custom_fields_map/1)

  @doc """
  The editor's custom-field rows as a list of `%{"key", "value"}` maps, in the
  order typed: from that list, or from the `%{"0" => %{"key", "value"}}` map a
  form submit sends (ordered by its index). Values are kept as typed.
  """
  @spec custom_field_rows(term()) :: [map()]
  def custom_field_rows(rows) when is_list(rows), do: Enum.flat_map(rows, &row/1)

  def custom_field_rows(rows) when is_map(rows) do
    rows
    |> Enum.sort_by(fn {index, _row} -> row_index(index) end)
    |> Enum.flat_map(fn {_index, row} -> row(row) end)
  end

  def custom_field_rows(_rows), do: []

  defp row(%{} = row),
    do: [%{"key" => to_string(row["key"] || ""), "value" => to_string(row["value"] || "")}]

  defp row(_row), do: []

  defp row_index(index) do
    case Integer.parse(to_string(index)) do
      {n, _} -> n
      :error -> 0
    end
  end

  @doc "What a save writes for the editor's custom-field rows (blank ones dropped)."
  @spec custom_fields_map(term()) :: map()
  def custom_fields_map(rows),
    do: rows |> custom_field_rows() |> PublishingVersion.normalize_custom_fields()

  # ============================================================================
  # Helpers
  # ============================================================================

  @doc """
  Floors a DateTime to the minute (sets seconds and microseconds to 0).
  """
  @spec floor_datetime_to_minute(DateTime.t()) :: DateTime.t()
  def floor_datetime_to_minute(%DateTime{} = datetime) do
    %DateTime{datetime | second: 0, microsecond: {0, 0}}
  end

  # The post map of a language carries the shared image under its own key
  # (`Mapper`); an older or hand-built map has only `:featured_image_uuid`,
  # which is then the shared one (no override existed).
  defp shared_featured_image(metadata) do
    case Map.fetch(metadata, :featured_image_shared_uuid) do
      {:ok, uuid} -> uuid || ""
      :error -> Map.get(metadata, :featured_image_uuid) || ""
    end
  end

  @doc """
  Updates form with selected media file. The field defaults to the featured
  image; `og_image_uuid` is the other target the media picker writes to.
  """
  @spec update_form_with_media(map(), String.t(), String.t()) :: map()
  def update_form_with_media(form, file_uuid, field \\ "featured_image_uuid") do
    Map.put(form, field, file_uuid)
  end

  # ============================================================================
  # String Normalization
  # ============================================================================

  defp normalize_string(form, key) do
    form |> Map.get(key, "") |> to_string() |> String.trim()
  end

  defp normalize_slug(form, key) do
    form |> Map.get(key, "") |> to_string() |> String.trim() |> String.downcase()
  end
end
