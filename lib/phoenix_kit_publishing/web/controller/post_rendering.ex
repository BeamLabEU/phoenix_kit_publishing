defmodule PhoenixKit.Modules.Publishing.Web.Controller.PostRendering do
  @moduledoc """
  Post rendering functionality for the publishing controller.

  Handles rendering individual posts including:
  - Content rendering with caching
  - Versioned post display
  - Date-only URL handling
  - Version dropdown building
  """

  require Logger

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.ListingCache
  alias PhoenixKit.Modules.Publishing.Renderer
  alias PhoenixKit.Modules.Publishing.ScheduledRelease
  alias PhoenixKit.Modules.Publishing.Web.Controller.AccessGate
  alias PhoenixKit.Modules.Publishing.Web.Controller.Language
  alias PhoenixKit.Modules.Publishing.Web.Controller.Listing
  alias PhoenixKit.Modules.Publishing.Web.Controller.PostFetching
  alias PhoenixKit.Modules.Publishing.Web.Controller.SlugResolution
  alias PhoenixKit.Modules.Publishing.Web.Controller.Translations
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML

  @status_published Constants.status_published()

  # Suppress dialyzer false positive for defensive fallback pattern
  @dialyzer {:nowarn_function, do_render_post_content: 2}

  @typedoc "A post identifier as `Routing.parse_path/1` resolves it."
  @type post_identifier ::
          {:slug, String.t()} | {:timestamp, String.t() | Date.t(), String.t() | Time.t()}

  @typedoc "What a post render hands the controller to respond with."
  @type render_result ::
          {:ok, map()}
          | {:redirect_301, String.t() | {:protected, String.t()}}
          | {:error, term()}
          | {:access, term(), map()}

  # ============================================================================
  # Main Rendering Functions
  # ============================================================================

  @doc """
  Renders a post after resolving URL slugs.
  """
  @spec render_post(Plug.Conn.t(), String.t(), post_identifier(), String.t()) :: render_result()
  def render_post(conn, group_slug, identifier, language) do
    # For slug mode, resolve URL slug to internal slug first
    # This enables per-language URL slugs and 301 redirects for old slugs
    access = &AccessGate.check(conn, &1)

    case SlugResolution.resolve_url_slug(group_slug, identifier, language, access: access) do
      {:redirect, redirect_url} ->
        # Old URL slug - 301 redirect to current URL
        {:redirect_301, redirect_url}

      {:ok, resolved_identifier} ->
        render_resolved_post(conn, group_slug, resolved_identifier, language)

      :passthrough ->
        render_resolved_post(conn, group_slug, identifier, language)
    end
  end

  @doc """
  Renders a post after identifier has been resolved.
  """
  @spec render_resolved_post(Plug.Conn.t(), String.t(), post_identifier(), String.t()) ::
          render_result()
  def render_resolved_post(conn, group_slug, identifier, language) do
    case fetch_released(group_slug, identifier, language) do
      {:ok, post} ->
        # Access first: a post the reader may not open answers the same way
        # whatever else is true of it (stub, fallback language), so the
        # answer tells nothing about the post. A post without rules is
        # `:public` and takes the path below unchanged.
        gated(
          conn,
          post,
          &live?/1,
          &render_live_post(conn, group_slug, identifier, language, &1),
          fn -> not_live(conn, group_slug, identifier, language) end
        )

      {:error, reason} ->
        log_404(conn, group_slug, identifier, language, reason)
        {:error, reason}
    end
  end

  # A version scheduled to replace the live one whose time has come
  # (`ScheduledRelease`) is released here when its job has not run yet, and
  # the post read again, so the page already serves it. The post map carries
  # the pending times (`version_schedules`): no query while none is due.
  defp fetch_released(group_slug, identifier, language) do
    case PostFetching.fetch_post(group_slug, identifier, language) do
      {:ok, %{uuid: uuid} = post} when is_binary(uuid) ->
        if ScheduledRelease.due?(post) and ScheduledRelease.release_due(uuid) != [],
          do: PostFetching.fetch_post(group_slug, identifier, language),
          else: {:ok, post}

      other ->
        other
    end
  end

  # The versioned route (/v/N) reads a specific version, so it does not go
  # through `fetch_released/3` — but the catch-up must still fire there: with
  # Oban not running, a post reached only through /v/N would stay unreleased
  # indefinitely. Same shape as `fetch_released/3`, re-reading the same
  # version after the release.
  defp read_released(group_slug, internal_slug, language, version) do
    case Publishing.read_post(group_slug, internal_slug, language, version) do
      {:ok, %{uuid: uuid} = post} when is_binary(uuid) ->
        if ScheduledRelease.due?(post) and ScheduledRelease.release_due(uuid) != [],
          do: Publishing.read_post(group_slug, internal_slug, language, version),
          else: {:ok, post}

      other ->
        other
    end
  end

  @doc false
  # Tags a render of a protected post, so the controller adds the protected
  # response headers and the robots meta.
  # A redirect (the canonical-URL 301) becomes `{:protected, url}`: the
  # controller sends it with the protected headers, so no shared cache
  # replays a protected post's Location to another reader.
  @spec mark_protected(render_result()) :: render_result()
  def mark_protected({:ok, assigns}), do: {:ok, Map.put(assigns, :access_protected, true)}

  def mark_protected({:redirect_301, url}) when is_binary(url),
    do: {:redirect_301, {:protected, url}}

  def mark_protected(other), do: other

  # The access decision around a render. `render` gets the post (flagged
  # `:access_protected` when it has rules: its own URLs keep their time
  # segment, its files render as kit URLs the file guard sees). A denial on
  # a post `live?` rejects (a draft, a post scheduled ahead, a version
  # nobody may browse) answers `missing`: a password form or a sign-in
  # redirect would confirm it before it is published, and the form could
  # never unlock it.
  defp gated(conn, post, live?, render, missing) do
    case AccessGate.check(conn, post) do
      :public ->
        render.(post)

      :protected ->
        conn |> key_in_url?() |> render_protected(Map.put(post, :access_protected, true), render)

      {:error, _denial} = denial ->
        if live?.(post), do: {:access, denial, post}, else: missing.()

      denial ->
        {:access, denial, post}
    end
  end

  defp render_protected(true = _key_in_url, post, _render), do: {:access, :clean_url, post}
  defp render_protected(false, post, render), do: post |> render.() |> mark_protected()

  # A reader already let in (a grant, an editor) who opens a secret link
  # again: the key leaves the address bar the same way a first redemption
  # does, instead of staying in history and in a copied link.
  defp key_in_url?(conn), do: is_binary(AccessGate.viewer(conn).key)

  defp live?(post),
    do: Constants.published?(post.metadata.status) and not Constants.scheduled_ahead?(post)

  defp not_live(conn, group_slug, identifier, language) do
    log_404(conn, group_slug, identifier, language, :unpublished)
    {:error, :unpublished}
  end

  defp render_live_post(conn, group_slug, identifier, language, post) do
    cond do
      not live?(post) ->
        not_live(conn, group_slug, identifier, language)

      # The editor's "Add language" writes {title: "Untitled", content: ""}
      # onto the ACTIVE version — instantly public. An untranslated stub
      # must read as a MISSING translation, not an empty published page:
      # :not_found sends it straight to the group listing with the
      # closest-match flash (Fallback treats :not_found as a missing
      # post, so it never tries the other languages). The primary
      # language can't hit this — publishing requires a real primary
      # title.
      stub_translation?(post) ->
        log_404(conn, group_slug, identifier, language, :not_found)
        {:error, :not_found}

      true ->
        render_published_post(conn, group_slug, post, language)
    end
  end

  # The same two checks the live path runs, in the same order. Without them
  # /de/.../v/1 for a version with no German content silently served the
  # fallback language's body at 200 under the German URL; with only the
  # canonical check it issued a cacheable 301 for what is a CONTENT state —
  # Fallback answers :post_not_found with the 302 + "closest match" flash
  # onto the same version in a language that has it.
  defp respond_with_browsable_version(conn, group_slug, post, version, language) do
    canonical_language = Language.get_canonical_url_language_for_post(post.language)
    canonical_url = build_version_url(group_slug, post, canonical_language, version)

    cond do
      served_by_fallback_language?(post, language) ->
        log_404(conn, group_slug, {:slug, post[:slug], version}, language, :post_not_found)
        {:error, :post_not_found}

      Language.canonical_redirect?(conn, language, canonical_language, canonical_url) ->
        {:redirect_301, canonical_url}

      true ->
        build_versioned_post_response(group_slug, post, version)
    end
  end

  # An untranslated stub row: default/blank title AND a blank body.
  defp stub_translation?(post) do
    title = get_in(post, [:metadata, :title])
    body = post[:content]

    (title in [nil, ""] or title == Constants.default_title()) and
      (not is_binary(body) or String.trim(body) == "")
  end

  defp render_published_post(conn, group_slug, post, language) do
    canonical_language = Language.get_canonical_url_language_for_post(post.language)
    canonical_url = PublishingHTML.build_post_url(group_slug, post, canonical_language)

    cond do
      # `read_post` resolves a missing translation to fallback content
      # silently, so `post.language` is the SERVED row's language. A
      # translation this post does not have is a content state: the same
      # 302 + "closest match" the listing sends (Fallback picks the target
      # language), never the cacheable 301 the canonical check below issues
      # for prefix/display-code parity — that one kept bouncing readers
      # after the translation was added.
      served_by_fallback_language?(post, language) ->
        log_404(conn, group_slug, post[:slug], language, :post_not_found)
        {:error, :post_not_found}

      Language.canonical_redirect?(conn, language, canonical_language, canonical_url) ->
        {:redirect_301, canonical_url}

      true ->
        build_post_page(group_slug, post, canonical_language)
    end
  end

  @doc false
  # The requested language names the served row when the codes match, or
  # when a base-code request ("en") matches the row's base ("en-US") — that
  # shape belongs to the display-code canonicalisation, not the fallback.
  # Public for Fallback, which must pick a version that serves in ITS
  # language (a fallback-resolved read would 302 straight back).
  @spec served_by_fallback_language?(map(), term()) :: boolean()
  def served_by_fallback_language?(%{language: served}, requested)
      when is_binary(served) and is_binary(requested) do
    served_down = String.downcase(served)
    requested_down = String.downcase(requested)

    served_down != requested_down and
      not (Language.base_code?(requested) and
             String.downcase(LanguageHelpers.url_language_code(served)) == requested_down)
  end

  def served_by_fallback_language?(_post, _requested), do: false

  defp build_post_page(group_slug, post, canonical_language) do
    group = group_map(group_slug)
    html_content = render_post_content(post, notes_style: group_notes_style(group))
    group_name = resolve_group_name(group, group_slug, canonical_language)
    translations = Translations.build_translation_links(group_slug, post, canonical_language)
    breadcrumbs = build_breadcrumbs(group_slug, post, canonical_language, group_name)
    version_dropdown = build_version_dropdown(group_slug, post, canonical_language)

    {:ok,
     %{
       page_title: post.metadata.title || Constants.default_title(),
       group_slug: group_slug,
       group: group,
       group_name: group_name,
       post: post,
       html_content: html_content,
       current_language: canonical_language,
       translations: translations,
       breadcrumbs: breadcrumbs,
       version_dropdown: version_dropdown
     }}
  end

  @doc """
  Renders a specific version of a post (for version browsing feature).
  """
  @spec render_versioned_post(Plug.Conn.t(), String.t(), String.t(), pos_integer(), String.t()) ::
          render_result()
  def render_versioned_post(conn, group_slug, url_slug, version, language) do
    internal_slug = SlugResolution.resolve_url_slug_to_internal(group_slug, url_slug, language)

    if post_allows_version_access?(group_slug, internal_slug, language) do
      render_browsable_version(conn, group_slug, internal_slug, version, language)
    else
      {:error, :version_access_disabled}
    end
  end

  defp render_browsable_version(conn, group_slug, internal_slug, version, language) do
    case read_released(group_slug, internal_slug, language, version) do
      {:ok, post} ->
        gated(
          conn,
          post,
          &publicly_browsable_version?(group_slug, &1, version),
          &render_version_if_browsable(conn, group_slug, internal_slug, version, language, &1),
          fn -> not_live(conn, group_slug, {:slug, internal_slug, version}, language) end
        )

      {:error, reason} ->
        log_404(conn, group_slug, {:slug, internal_slug, version}, language, reason)
        {:error, reason}
    end
  end

  defp render_version_if_browsable(conn, group_slug, internal_slug, version, language, post) do
    # "Browse older versions" has to mean PREVIOUSLY published, not
    # currently published: publishing a new version archives the one it
    # replaces, so a live-status-only check made every historical URL 404
    # and left the dropdown unable to hold more than the active version.
    # A version that never shipped (plain draft, no published_at) stays
    # private.
    if publicly_browsable_version?(group_slug, post, version) do
      respond_with_browsable_version(conn, group_slug, post, version, language)
    else
      log_404(conn, group_slug, {:slug, internal_slug, version}, language, :unpublished)
      {:error, :unpublished}
    end
  end

  # Version history is a window onto a LIVE post's past, and both halves of
  # that sentence have to be checked.
  #
  # `historically_published?/1` alone answered only "did this version ever
  # ship", from the version's own row — which let two kinds of withdrawn
  # content stay readable:
  #
  #   * Take a published post down (unpublish/archive). Its `/v/N` URLs kept
  #     serving the full body: the post has no active version any more, but
  #     the archived row still carries the `published_at` that the check read
  #     as "was public once". Deliberately withdrawing a post has to close
  #     every door, not just the canonical one.
  #   * Give a never-published draft a publish date and set it to Archived —
  #     both writable from an ordinary save, since only `"published"` is
  #     reserved to `publish_version/4`. That forged the same "shipped once"
  #     shape on a version that never shipped at all.
  #
  # So: the post must currently BE published (there is a live version to have
  # history behind), and the requested version must be at or before it. A
  # genuinely superseded version is always older than the one that replaced
  # it; a draft waiting to go out is always newer.
  #
  # And the post must allow version browsing at all — the same live-version
  # switch `render_versioned_post/5` gates on. Fallback asks this question
  # about OTHER languages of a post whose own request just failed that gate;
  # ignoring the switch here accepted a sibling that fails it identically,
  # and the two URLs 302'd to each other forever.
  @doc false
  @spec publicly_browsable_version?(String.t(), map(), term()) :: boolean()
  def publicly_browsable_version?(group_slug, post, version) do
    {allow_access, live_version} = get_cached_version_info(group_slug, post)

    # An embargoed (scheduled-ahead) post is not live yet, so it has no public
    # history either: `/v/N` must not show today what the post URL withholds.
    allow_access == true and is_integer(live_version) and is_integer(version) and
      version <= live_version and historically_published?(post) and
      not Constants.scheduled_ahead?(post)
  end

  # Published now, or archived after having been published at some point.
  defp historically_published?(%{metadata: metadata}) do
    case Map.get(metadata, :status) do
      @status_published -> true
      "archived" -> Map.get(metadata, :published_at) not in [nil, ""]
      _ -> false
    end
  end

  defp historically_published?(_), do: false

  defp build_versioned_post_response(group_slug, post, version) do
    canonical_language = Language.get_canonical_url_language_for_post(post.language)
    group = group_map(group_slug)
    html_content = render_post_content(post, notes_style: group_notes_style(group))
    group_name = resolve_group_name(group, group_slug, canonical_language)

    translations =
      Translations.build_translation_links(group_slug, post, canonical_language, version: version)

    breadcrumbs = build_breadcrumbs(group_slug, post, canonical_language, group_name)
    canonical_url = PublishingHTML.build_post_url(group_slug, post, canonical_language)
    version_dropdown = build_version_dropdown(group_slug, post, canonical_language)

    {_allow_access, live_version} = get_cached_version_info(group_slug, post)

    {:ok,
     %{
       page_title: post.metadata.title || Constants.default_title(),
       group_slug: group_slug,
       group: group,
       group_name: group_name,
       post: post,
       html_content: html_content,
       current_language: canonical_language,
       translations: translations,
       breadcrumbs: breadcrumbs,
       canonical_url: canonical_url,
       is_versioned_view: true,
       is_live_version: version == live_version,
       version: version,
       version_dropdown: version_dropdown
     }}
  end

  @doc """
  Handles date-only URLs (e.g., /group/2025-12-09).
  If only one post exists on that date, render it directly.
  If multiple posts exist, redirect to the first one with time in URL.
  """
  @spec handle_date_only_url(Plug.Conn.t(), String.t(), String.t(), String.t()) ::
          render_result() | {:redirect, String.t() | {:protected, String.t()}}
  def handle_date_only_url(conn, group_slug, date, language) do
    case Listing.fetch_group(group_slug) do
      {:ok, _group} ->
        handle_date_posts(conn, group_slug, date, language)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp handle_date_posts(conn, group_slug, date, language) do
    case date_only_times(conn, group_slug, date) do
      {_kind, []} ->
        render_post(conn, group_slug, {:slug, date}, language)

      {_kind, [single_time]} ->
        render_post(conn, group_slug, {:timestamp, date, single_time}, language)

      {kind, [first_time | _rest]} ->
        canonical_language = Language.get_canonical_url_language(language)
        redirect_url = build_timestamp_url(group_slug, date, first_time, canonical_language)

        # A redirect naming a protected post goes out uncacheable, like
        # every other response about one.
        if kind == :protected,
          do: {:redirect, {:protected, redirect_url}},
          else: {:redirect, redirect_url}
    end
  end

  # The times a date-only URL chooses from: the date's public posts. Only
  # when it has none are its protected posts considered, each one the
  # reader may open or could be admitted to (a password form, a sign-in);
  # a secret-link post, or one a signed-in reader may not open, stays out,
  # so the date answers exactly as an empty one. Protected posts' own URLs
  # always carry the time, so this only serves links made before a post
  # was protected.
  defp date_only_times(conn, group_slug, date) do
    case Publishing.list_public_times_on_date(group_slug, date) do
      [] ->
        times =
          group_slug
          |> Publishing.list_protected_posts_on_date(date)
          |> Enum.filter(
            &(AccessGate.check(conn, &1) not in [{:error, :not_found}, {:error, :forbidden}])
          )
          |> Enum.map(&(Time.to_string(&1.post_time) |> String.slice(0, 5)))
          |> Enum.uniq()
          |> Enum.sort()

        {:protected, times}

      times ->
        {:public, times}
    end
  end

  # ============================================================================
  # Content Rendering
  # ============================================================================

  @doc """
  Renders post content with caching for published posts.
  Uses Renderer.render_post/2 which caches based on content hash.
  """
  @spec render_post_content(map(), keyword()) :: String.t()
  def render_post_content(post, opts \\ []) do
    # A protected post's files render as signed kit URLs, never a public
    # bucket's own: only the kit's file route asks the file guard.
    signed? = Map.get(post, :access_protected) == true
    opts = if signed?, do: Keyword.put(opts, :signed_files, true), else: opts

    Renderer.with_signed_files(signed?, fn -> do_render_post_content(post, opts) end)
  end

  defp do_render_post_content(post, opts) do
    html =
      case Renderer.render_post(post, opts) do
        {:ok, html} ->
          html

        # Fallback to uncached rendering if render_post returns unexpected
        # format. Map.get: bare maps without :group/:language must not raise —
        # render_markdown treats a non-binary tuple element as "no tag links".
        _ ->
          Renderer.render_markdown(post.content,
            tag_links: {Map.get(post, :group), Map.get(post, :language)},
            notes_style: Keyword.get(opts, :notes_style)
          )
      end

    # AFTER the cache: publication links resolve to the target's current URL
    # on every request, so a renamed target never leaves a stale href in a
    # cached page.
    Renderer.resolve_post_links(html, Map.get(post, :language))
  end

  @doc ~S(The group's author-notes display style: "footnotes" or "panel".)
  @spec group_notes_style(term()) :: String.t()
  def group_notes_style(group) when is_map(group),
    do: Map.get(group, "notes_style", Constants.default_notes_style())

  def group_notes_style(_), do: Constants.default_notes_style()

  # ============================================================================
  # Version Dropdown
  # ============================================================================

  @doc """
  Builds version dropdown data for the public post template.
  Returns nil if version access is disabled or only one published version exists.
  Uses listing cache for fast lookups.
  """
  @spec build_version_dropdown(String.t(), map(), String.t()) :: map() | nil
  def build_version_dropdown(group_slug, post, language) do
    # Try to get cached data first (sub-microsecond from :persistent_term)
    # The cache stores the live version with all version metadata
    {allow_access, live_version} = get_cached_version_info(group_slug, post)

    version_statuses = Map.get(post, :version_statuses) || %{}
    current_version = Map.get(post, :version, 1)

    if allow_access and version_statuses != %{} do
      # Published now, or archived (i.e. superseded by a later publish) — the
      # same "previously published" rule the versioned route uses. Filtering on
      # the live status alone left the dropdown unable to list anything but the
      # active version, which is the one you're already reading.
      published_versions =
        version_statuses
        |> Enum.filter(fn {number, status} ->
          publication_date = Map.get(post[:version_publication_dates] || %{}, number)

          is_integer(live_version) and number <= live_version and
            historically_published?(%{
              metadata: %{status: status, published_at: publication_date}
            })
        end)
        |> Enum.map(fn {v, _status} -> v end)
        |> Enum.sort(:desc)

      build_version_dropdown_data(
        published_versions,
        group_slug,
        post,
        language,
        current_version,
        live_version
      )
    else
      nil
    end
  end

  defp build_version_dropdown_data(published_versions, _group_slug, _post, _lang, _current, _live)
       when length(published_versions) <= 1,
       do: nil

  defp build_version_dropdown_data(
         published_versions,
         group_slug,
         post,
         language,
         current_version,
         live_version
       ) do
    labels = Map.get(post, :version_labels) || %{}

    versions_with_urls =
      Enum.map(published_versions, fn version ->
        %{
          version: version,
          label: Map.get(labels, version),
          url: build_version_url(group_slug, post, language, version),
          is_current: version == current_version,
          is_live: version == live_version
        }
      end)

    %{
      versions: versions_with_urls,
      current_version: current_version,
      current_label: Map.get(labels, current_version)
    }
  end

  @doc """
  Gets version info from cache (allow_version_access and live_version).
  Falls back to DB reads if cache miss.
  """
  @spec get_cached_version_info(String.t(), map()) :: {boolean(), integer() | nil}
  def get_cached_version_info(group_slug, current_post) do
    # Use appropriate cache lookup based on post mode
    cache_result = ListingCache.find_post_by_mode(group_slug, current_post)

    case cache_result do
      {:ok, cached_post} ->
        # Cache stores the live version's metadata
        allow_access = Map.get(cached_post.metadata, :allow_version_access, false)
        live_version = cached_post.version
        {allow_access, live_version}

      {:error, _} ->
        live_version_info_from_db(group_slug, current_post)
    end
  end

  defp live_version_info_from_db(group_slug, post) do
    db_post =
      if post[:uuid],
        do: DBStorage.get_group_post_by_uuid(group_slug, post.uuid, [:active_version]),
        else: DBStorage.get_post(group_slug, post.slug)

    case db_post do
      %{trashed_at: nil, active_version: %{status: @status_published} = version} ->
        {Map.get(version.data || %{}, "allow_version_access", false), version.version_number}

      _ ->
        {false, nil}
    end
  end

  @doc """
  Checks if a specific post allows public access to older versions.
  Always reads from the primary language's live version to ensure consistency.
  """
  @spec post_allows_version_access?(String.t(), String.t(), term()) :: boolean()
  def post_allows_version_access?(group_slug, post_slug, _language) do
    primary_language = LanguageHelpers.get_primary_language()

    # Read the live version (version: nil means get latest/live)
    case Publishing.read_post(group_slug, post_slug, primary_language, nil) do
      {:ok, post} ->
        Map.get(post.metadata, :allow_version_access, false)

      {:error, _} ->
        # If we can't read the live version, deny access
        false
    end
  end

  # ============================================================================
  # URL Building
  # ============================================================================

  @doc """
  Builds URL for a specific version of a post.
  """
  @spec build_version_url(String.t(), map(), String.t() | nil, integer()) :: String.t()
  def build_version_url(group_slug, post, language, version) do
    base_url = PublishingHTML.build_post_url(group_slug, post, language)
    "#{base_url}/v/#{version}"
  end

  @doc """
  Builds a timestamp URL with date and time.
  """
  @spec build_timestamp_url(
          String.t(),
          String.t() | Date.t(),
          String.t() | Time.t(),
          String.t()
        ) :: String.t()
  def build_timestamp_url(group_slug, date, time, language) do
    PublishingHTML.build_public_path_with_time(language, group_slug, date, time)
  end

  # ============================================================================
  # Breadcrumbs
  # ============================================================================

  @doc """
  Builds breadcrumbs for a post page.
  """
  @spec build_breadcrumbs(String.t(), map(), String.t(), String.t()) :: [map()]
  def build_breadcrumbs(group_slug, post, language, group_name) do
    [
      %{label: group_name, url: PublishingHTML.group_listing_path(language, group_slug)},
      %{label: post.metadata.title, url: nil}
    ]
  end

  # Fetches the group's public map once per request — the same map feeds the
  # language-resolved display name here and the controller's per-group display
  # config (assign_group_display_config/2), so post pages don't fetch twice.
  defp group_map(group_slug) do
    case Listing.fetch_group(group_slug) do
      {:ok, group} -> group
      {:error, _} -> %{}
    end
  end

  # Post pages show the group name in the breadcrumb and the "Back to …"
  # footer — resolve it in the viewer's language (data["name_i18n"]) the same
  # way the listing does, falling back to the primary name, then the slug.
  defp resolve_group_name(group, group_slug, language) do
    Publishing.translated_group_name(group, language) || group_slug
  end

  # ============================================================================
  # Logging
  # ============================================================================

  # credo:disable-for-lines:10 Credo.Check.Warning.MissingMetadataKeyInLoggerConfig
  defp log_404(conn, group_slug, identifier, language, reason) do
    Logger.info("Publishing 404",
      group_slug: group_slug,
      identifier: inspect(identifier),
      reason: reason,
      language: language,
      user_agent: Plug.Conn.get_req_header(conn, "user-agent") |> List.first(),
      path: conn.request_path
    )
  end
end
