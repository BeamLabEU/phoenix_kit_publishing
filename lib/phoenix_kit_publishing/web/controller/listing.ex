defmodule PhoenixKit.Modules.Publishing.Web.Controller.Listing do
  @moduledoc """
  Group listing functionality for the publishing controller.

  Handles rendering post listings with:
  - Language filtering and fallback
  - Pagination
  - Translation link building for listings
  """

  use Gettext, backend: PhoenixKitPublishing.Gettext

  alias PhoenixKit.Modules.Languages.DialectMapper
  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Categories
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.PublishingCategory
  alias PhoenixKit.Modules.Publishing.PublishingVersion

  alias PhoenixKit.Modules.Publishing.Web.Controller.Language
  alias PhoenixKit.Modules.Publishing.Web.Controller.PostFetching
  alias PhoenixKit.Modules.Publishing.Web.Controller.Translations
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML
  alias PhoenixKit.Settings

  @typedoc "A term archive scope: a category (and its subtree) or a tag."
  @type term_scope :: {:category, String.t()} | {:tag, String.t()}

  @typedoc "What a listing render hands the controller to respond with."
  @type listing_result ::
          {:ok, map()}
          | {:redirect_301, String.t()}
          | {:redirect_with_flash, String.t(), String.t()}
          | {:error, :group_not_found}

  # ============================================================================
  # Group Listing Rendering
  # ============================================================================

  @doc """
  Renders a group listing page.
  """
  @spec render_group_listing(Plug.Conn.t(), String.t(), String.t(), map()) :: listing_result()
  def render_group_listing(conn, group_slug, language, params) do
    case fetch_group(group_slug) do
      {:ok, group} ->
        # Only preserve pagination params for redirects. A string only: `?page[]=1`
        # or `?page[x]=1` arrives as a list or map, which `URI.encode_query/1`
        # refuses (a 500 on every group listing).
        pagination_params =
          case params do
            %{"page" => page} when is_binary(page) -> %{"page" => page}
            _ -> %{}
          end

        # `?category=a,b` (the group's category filter) is part of the URL's
        # identity when the group offers the filter; otherwise it is dropped
        # like any other unknown parameter.
        category_filter =
          if Map.get(group, "listing_category_filter", false) == true,
            do: category_filter_param(params),
            else: []

        pagination_params =
          if category_filter == [],
            do: pagination_params,
            else: Map.put(pagination_params, "category", Enum.join(category_filter, ","))

        # Check if we need to redirect to canonical URL
        canonical_language = Language.get_canonical_url_language(language)

        canonical_url =
          PublishingHTML.group_listing_path(canonical_language, group_slug, pagination_params)

        if Language.canonical_redirect?(conn, language, canonical_language, canonical_url) do
          {:redirect_301, canonical_url}
        else
          page = get_page_param(params)
          per_page = get_per_page_setting()

          # Try cache first, fall back to DB query
          all_posts_unfiltered = PostFetching.visible_posts_with_cache(group_slug, conn, group)
          published_posts = filter_published(all_posts_unfiltered)

          # Resolve posts for the requested language, with fallback handling
          listing_context = %{
            group: group,
            group_slug: group_slug,
            language: language,
            canonical_language: canonical_language,
            published_posts: published_posts,
            all_posts_unfiltered: all_posts_unfiltered,
            page: page,
            per_page: per_page,
            pagination_params: pagination_params,
            category_filter: category_filter
          }

          resolve_listing_posts_for_language(conn, listing_context)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ============================================================================
  # Language Resolution for Listings
  # ============================================================================

  @doc """
  Resolves posts for the requested language, handling exact match vs fallback.
  """
  @spec resolve_listing_posts_for_language(Plug.Conn.t(), map()) ::
          {:ok, map()} | {:redirect_with_flash, String.t(), String.t()}
  def resolve_listing_posts_for_language(conn, ctx) do
    exact_language_posts =
      filter_by_exact_language(ctx.published_posts, ctx.group_slug, ctx.language)

    case resolve_language_posts(
           exact_language_posts,
           ctx.published_posts,
           ctx.group_slug,
           ctx.language
         ) do
      {:exact, posts} ->
        render_group_index(conn, ctx, posts)

      {:fallback, fallback_language} ->
        fallback_url =
          PublishingHTML.group_listing_path(
            fallback_language,
            ctx.group_slug,
            ctx.pagination_params
          )

        # 302 + flash, mirroring the post page's smart fallback — NOT a 301:
        # "this language has no posts" is a content state, and a cached 301
        # would keep bouncing readers after the first translation is added.
        {:redirect_with_flash, fallback_url,
         gettext("No posts in this language yet. Showing closest match.")}

      :not_found ->
        # Group exists but no published posts — render empty listing instead of 404
        render_group_index(conn, ctx, [])
    end
  end

  # Returns {:exact, posts}, {:fallback, language}, or :not_found
  defp resolve_language_posts(exact_posts, _published_posts, _group_slug, _language)
       when exact_posts != [] do
    {:exact, exact_posts}
  end

  defp resolve_language_posts([], published_posts, _group_slug, language) do
    # Nothing in the requested language (exact or base-dialect). If OTHER
    # languages have published posts, redirect to one of those listings
    # instead of rendering an empty page — the listing twin of the post
    # page's smart fallback. (This branch was dead for a long time: the
    # second filter used to re-run the caller's identical filter, so it
    # always came back empty and every miss rendered the empty listing.)
    case fallback_language_with_content(published_posts, language) do
      nil -> :not_found
      fallback_language -> {:fallback, fallback_language}
    end
  end

  # Picks the language whose listing the fallback redirect targets: the
  # primary language when it has content, else the alphabetically first
  # available language (deterministic — the old first-post rule flipped with
  # sort order). Returns nil when the target's LISTING URL would equal the
  # requested one (`group_listing_path` strips dialects to base codes, so a
  # same-base sibling would 301 to the URL being served — a redirect loop);
  # rendering the empty listing is the safe degenerate answer there.
  defp fallback_language_with_content(published_posts, requested_language) do
    available =
      published_posts
      |> Enum.flat_map(&(&1[:available_languages] || []))
      |> Enum.uniq()

    primary = LanguageHelpers.get_primary_language()

    preferred =
      if primary in available do
        primary
      else
        available |> Enum.sort() |> List.first()
      end

    requested_base = LanguageHelpers.url_language_code(requested_language)

    if preferred && LanguageHelpers.url_language_code(preferred) != requested_base do
      preferred
    end
  end

  # ============================================================================
  # Group Index Rendering
  # ============================================================================

  @doc """
  Renders the group index page with resolved posts.
  """
  @spec render_group_index(Plug.Conn.t(), map(), [map()]) :: {:ok, map()}
  def render_group_index(_conn, ctx, all_posts) do
    all_posts = sort_listing(all_posts, Map.get(ctx.group, "listing_sort", "newest"))
    categories = listing_categories(ctx.group, ctx.group_slug)
    filter = resolve_category_filter(categories, Map.get(ctx, :category_filter, []))
    filter_counts = category_post_counts(categories, all_posts)
    all_posts = filter_by_categories(all_posts, filter.uuids)

    # A filtered listing is one plain list: the featured and latest bands
    # belong to the unfiltered front page.
    filtered? = filter.slugs != []
    featured_enabled = Map.get(ctx.group, "featured_enabled", true) and not filtered?
    {featured_posts, grid_posts} = partition_featured(all_posts, featured_enabled)
    newest_enabled = Map.get(ctx.group, "newest_enabled", false) and not filtered?
    {newest_posts, grid_posts} = split_newest(grid_posts, newest_enabled)

    # Pagination runs over the grid (non-featured, non-latest) posts only. Featured
    # and latest posts are pinned into their own sections shown on page 1 and
    # excluded from the grid, so they never appear twice. `total_count` stays the
    # full published count for the header; `total_pages` is derived from the grid
    # so the pager matches the grid.
    total_count = length(all_posts)
    grid_count = length(grid_posts)
    per_page = max(ctx.per_page, 1)
    total_pages = if grid_count > 0, do: ceil(grid_count / per_page), else: 0
    page = min(ctx.page, max(total_pages, 1))

    posts =
      grid_posts
      |> paginate(page, per_page)
      |> resolve_posts_for_language(ctx.canonical_language)

    featured =
      if page <= 1,
        do: resolve_posts_for_language(featured_posts, ctx.canonical_language),
        else: []

    newest =
      if page <= 1,
        do: resolve_posts_for_language(newest_posts, ctx.canonical_language),
        else: []

    display_name =
      Publishing.translated_group_name(ctx.group, ctx.canonical_language) || ctx.group_slug

    breadcrumbs = [%{label: display_name, url: nil}]

    translations =
      Translations.build_listing_translations(
        ctx.group_slug,
        ctx.canonical_language,
        ctx.all_posts_unfiltered
      )

    {:ok,
     %{
       page_title: display_name,
       group: ctx.group,
       posts: posts,
       featured_posts: featured,
       featured_layout: Map.get(ctx.group, "featured_layout", "hero"),
       featured_style: Map.get(ctx.group, "featured_style", "classic"),
       newest_posts: newest,
       newest_layout: Map.get(ctx.group, "newest_layout", "hero"),
       newest_style: Map.get(ctx.group, "newest_style", "classic"),
       # Group-wide, not page-visible: URL disambiguation (date-only vs
       # date+time) must count same-day posts across every page, the pinned
       # featured/newest bands, AND every language — URL resolution
       # (Posts.list_times_on_date/2) is language-agnostic, so a
       # language-filtered count emits a date-only URL for a date whose
       # same-day sibling merely lacks this translation, and that URL then
       # 302s to the FIRST time on the date: a different post, possibly in a
       # different language.
       date_counts: PublishingHTML.build_date_counts(ctx.published_posts),
       current_language: ctx.canonical_language,
       translations: translations,
       page: page,
       per_page: per_page,
       total_count: total_count,
       total_pages: total_pages,
       breadcrumbs: breadcrumbs,
       category_index: category_index(ctx.group, categories),
       category_filter: filter.slugs,
       filter_categories: filter_choices(ctx.group, categories, filter_counts, filter.slugs)
     }}
  end

  # ============================================================================
  # Categories on the listing: chips on the cards, the category filter
  # ============================================================================

  @max_filter_categories 20

  # ============================================================================
  # The listing as data, for hosts that draw their own (Publishing.list_published/2)
  # ============================================================================

  @default_page_size 20
  @max_page_size 200

  @doc """
  One page of a group's published posts in a language, as data — see
  `PhoenixKit.Modules.Publishing.list_published/2` for the options and the
  entry shape.
  """
  @spec published_page(String.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  def published_page(group_slug, opts \\ []) do
    with {:ok, group} <- fetch_group(group_slug) do
      language = Keyword.get(opts, :language) || LanguageHelpers.get_primary_language()
      categories = Categories.list_categories(group_slug)
      asked = slug_list(Keyword.get(opts, :categories))
      filter = resolve_category_filter(categories, asked)

      posts =
        group_slug
        |> chronological_posts(language)
        # categories asked for, none of them the group's: no post is in them
        |> then(&if(asked != [] and filter.slugs == [], do: [], else: &1))
        |> filter_by_categories(filter.uuids)
        |> filter_by_custom(Keyword.get(opts, :custom))
        |> filter_by_search(Keyword.get(opts, :search))
        |> sort_published(Keyword.get(opts, :sort) || Map.get(group, "listing_sort", "newest"))

      per_page = page_size(Keyword.get(opts, :per_page))
      total = length(posts)
      # 0 pages for no posts, as the public listing counts them
      total_pages = ceil(total / per_page)
      page = opts |> Keyword.get(:page, 1) |> page_number() |> min(max(total_pages, 1))

      ctx = PublishingHTML.url_context(language)
      date_counts = group_date_counts(group_slug)
      index = Map.new(categories, &{&1.uuid, &1})

      entries =
        posts
        |> paginate(page, per_page)
        |> Enum.map(&published_entry(&1, group_slug, ctx, date_counts, index, opts))

      {:ok,
       %{
         entries: entries,
         total: total,
         page: page,
         per_page: per_page,
         total_pages: total_pages,
         language: language
       }}
    end
  end

  @doc """
  Published posts per category in a language, a category's subcategories
  included, keyed by slug — see `PhoenixKit.Modules.Publishing.category_counts/2`.
  """
  @spec category_counts(String.t(), keyword()) ::
          {:ok, %{String.t() => non_neg_integer()}} | {:error, atom()}
  def category_counts(group_slug, opts \\ []) do
    with {:ok, _group} <- fetch_group(group_slug) do
      language = Keyword.get(opts, :language) || LanguageHelpers.get_primary_language()
      categories = Categories.list_categories(group_slug)
      counts = category_post_counts(categories, chronological_posts(group_slug, language))
      {:ok, Map.new(categories, &{&1.slug, Map.get(counts, &1.uuid, 0)})}
    end
  end

  defp slug_list(nil), do: []

  defp slug_list(slugs),
    do: category_filter_param(%{"category" => slugs |> List.wrap() |> Enum.map(&to_string/1)})

  # `custom: %{"written" => true, "package" => ["billing", "crm"]}`: every
  # key must match, as the post's custom field (a string) equals the value
  # written as text, or one of a list of them.
  defp filter_by_custom(posts, custom) when is_map(custom) and map_size(custom) > 0 do
    # keys as the editor stores them ("Author" is stored as "author")
    # a list, not a map: two keys that normalise alike are both checked
    wanted = Enum.map(custom, fn {key, value} -> {wanted_key(key), wanted_values(value)} end)

    Enum.filter(posts, fn post ->
      fields = get_in(post, [:metadata, :custom_fields]) || %{}
      Enum.all?(wanted, &field_matches?(fields, &1))
    end)
  end

  defp filter_by_custom(posts, _custom), do: posts

  # Stored custom fields are strings. A requested value is compared as text;
  # nil matches a post without the field; a value that cannot be text (a map,
  # a tuple) matches nothing rather than raising.
  # A key that cannot be a custom field's matches no post, nil or not.
  defp wanted_key(key) when is_binary(key) or is_atom(key),
    do: PublishingVersion.custom_field_key(key) || :no_field

  defp wanted_key(_key), do: :no_field

  defp field_matches?(_fields, {:no_field, _values}), do: false
  defp field_matches?(fields, {key, values}), do: Map.get(fields, key) in values

  defp wanted_values(nil), do: [nil]

  defp wanted_values(value) do
    value
    |> List.wrap()
    |> Enum.flat_map(fn
      nil -> [nil]
      v when is_binary(v) -> [v]
      v when is_atom(v) or is_number(v) -> [to_string(v)]
      _ -> []
    end)
  end

  defp page_size(n) when is_integer(n) and n > 0, do: min(n, @max_page_size)
  defp page_size(_n), do: @default_page_size

  defp page_number(n) when is_integer(n) and n > 0, do: n
  defp page_number(_n), do: 1

  defp sort_published(posts, sort) when sort in [:oldest, "oldest"], do: Enum.reverse(posts)
  defp sort_published(posts, _sort), do: posts

  # A plain, case-insensitive match on the title, the description and the
  # excerpt of the language (no query: the posts are already in memory).
  defp filter_by_search(posts, search) when is_binary(search) do
    case search |> String.trim() |> String.downcase() do
      "" ->
        posts

      needle ->
        Enum.filter(posts, fn post ->
          [post.metadata[:title], post.metadata[:description], post[:content]]
          |> Enum.filter(&is_binary/1)
          |> Enum.any?(&String.contains?(String.downcase(&1), needle))
        end)
    end
  end

  defp filter_by_search(posts, _search), do: posts

  defp present(text) when is_binary(text), do: if(String.trim(text) == "", do: nil, else: text)
  defp present(_other), do: nil

  defp published_entry(post, group_slug, ctx, date_counts, index, opts) do
    metadata = post.metadata || %{}

    %{
      uuid: post.uuid,
      title: metadata[:title] || Constants.default_title(),
      description: metadata[:description],
      excerpt:
        present(metadata[:description]) || PublishingHTML.extract_excerpt(post[:content] || ""),
      url: PublishingHTML.build_post_url(group_slug, post, ctx, date_counts),
      published_at: metadata[:published_at],
      featured_image_uuid: metadata[:featured_image_uuid],
      featured_image_url:
        if(Keyword.get(opts, :images, false),
          do: PublishingHTML.featured_image_url(post, "medium")
        ),
      categories:
        post
        |> PublishingHTML.post_card_categories(index)
        |> Enum.map(&category_entry(&1, group_slug, ctx.language)),
      custom: metadata[:custom_fields] || %{}
    }
  end

  defp category_entry(category, group_slug, language) do
    %{
      slug: category.slug,
      name: PublishingCategory.translated_name(category, language),
      color: PublishingCategory.color(category),
      color_css: PublishingCategory.color_css(category),
      icon: PublishingCategory.icon(category),
      url: PublishingHTML.term_archive_path(language, group_slug, {:category, category.slug})
    }
  end

  @doc """
  The category slugs a listing request filters by: `?category=a,b` (or a
  list), trimmed, lowercased, deduplicated, in the order given, at most #{@max_filter_categories};
  anything that cannot be a slug is dropped.
  """
  @spec category_filter_param(map()) :: [String.t()]
  def category_filter_param(params) do
    params
    |> Map.get("category")
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.filter(&Regex.match?(~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/, &1))
    |> Enum.uniq()
    |> Enum.take(@max_filter_categories)
  end

  # The group's categories, read once per page, only when the cards or the
  # filter use them.
  defp listing_categories(group, group_slug) do
    if Map.get(group, "listing_show_categories", false) == true or
         Map.get(group, "listing_category_filter", false) == true,
       do: Categories.list_categories(group_slug),
       else: []
  end

  defp category_index(group, categories) do
    if Map.get(group, "listing_show_categories", false) == true,
      do: Map.new(categories, &{&1.uuid, &1}),
      else: nil
  end

  # The slugs that name a category of the group, in request order, and every
  # uuid they cover (each with its subcategories).
  # `uuids` is a plain map (uuid => true): carried inside a map, a MapSet
  # loses its opaque type for dialyzer.
  defp resolve_category_filter(_categories, []), do: %{slugs: [], uuids: %{}}

  defp resolve_category_filter(categories, slugs) do
    by_slug = Map.new(categories, &{&1.slug, &1})
    known = Enum.filter(slugs, &Map.has_key?(by_slug, &1))
    children = Enum.group_by(categories, & &1.parent_uuid)

    uuids =
      known
      |> Enum.flat_map(&subtree(Map.fetch!(by_slug, &1), children))
      |> Map.new(&{&1, true})

    %{slugs: known, uuids: uuids}
  end

  defp subtree(category, children) do
    [category.uuid | Enum.flat_map(Map.get(children, category.uuid, []), &subtree(&1, children))]
  end

  defp filter_by_categories(posts, uuids) when map_size(uuids) == 0, do: posts

  defp filter_by_categories(posts, uuids),
    do:
      Enum.filter(
        posts,
        &(post_category_uuids(&1) |> Enum.any?(fn uuid -> Map.has_key?(uuids, uuid) end))
      )

  defp post_category_uuids(post),
    do: post[:category_uuids] || get_in(post, [:metadata, :category_uuids]) || []

  # Posts of the listing's language per category, its subcategories
  # included (what selecting it would show).
  defp category_post_counts([], _posts), do: %{}

  defp category_post_counts(categories, posts) do
    children = Enum.group_by(categories, & &1.parent_uuid)
    post_sets = Enum.map(posts, &MapSet.new(post_category_uuids(&1)))

    Map.new(categories, fn category ->
      tree = MapSet.new(subtree(category, children))
      {category.uuid, Enum.count(post_sets, &(not MapSet.disjoint?(&1, tree)))}
    end)
  end

  # The filter row: every category with posts in this language, plus any
  # selected one, in tree order, each with its count and whether it is on.
  defp filter_choices(group, categories, counts, selected) do
    if Map.get(group, "listing_category_filter", false) == true do
      categories
      |> tree_order()
      |> Enum.map(fn {category, depth} ->
        %{
          category: category,
          depth: depth,
          count: Map.get(counts, category.uuid, 0),
          selected?: category.slug in selected
        }
      end)
      |> Enum.filter(&(&1.count > 0 or &1.selected?))
    else
      []
    end
  end

  defp tree_order(categories) do
    children = Enum.group_by(categories, & &1.parent_uuid)
    known = MapSet.new(categories, & &1.uuid)

    # Roots, and orphans whose parent is not in the list.
    roots =
      Enum.filter(
        categories,
        &(is_nil(&1.parent_uuid) or not MapSet.member?(known, &1.parent_uuid))
      )

    Enum.flat_map(sort_siblings(roots), &walk_tree(&1, 0, children))
  end

  defp walk_tree(category, depth, children) do
    kids = children |> Map.get(category.uuid, []) |> sort_siblings()
    [{category, depth} | Enum.flat_map(kids, &walk_tree(&1, depth + 1, children))]
  end

  defp sort_siblings(categories), do: Enum.sort_by(categories, &{&1.position, &1.name})

  @search_limit 50

  @doc """
  Renders the group listing as SEARCH RESULTS for `query`. Falls back to the
  normal listing when the group's `search_enabled` setting is off — a `?q=`
  on a search-disabled group is ignored, not an error. The `:ok` shape
  matches `render_group_index/3` plus `:search_query`, with the
  Featured/Latest bands suppressed and a single results page (capped at 50
  matches, newest first).
  """
  @spec render_search_results(Plug.Conn.t(), String.t(), String.t(), String.t(), map()) ::
          listing_result()
  def render_search_results(conn, group_slug, language, query, params) do
    case fetch_group(group_slug) do
      {:ok, group} ->
        if Map.get(group, "search_enabled", false) do
          search_with_canonical_check(conn, group, group_slug, language, query)
        else
          render_group_listing(conn, group_slug, language, params)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Same canonical-prefix 301 the plain listing enforces — search results
  # are indexable HTML with their own og:url, so serving them 200 at a
  # non-canonical prefix is a duplicate-content hole. The consumer's
  # redirect_301 preserves ?q= via with_query_string.
  defp search_with_canonical_check(conn, group, group_slug, language, query) do
    canonical_language = Language.get_canonical_url_language(language)
    canonical_url = PublishingHTML.group_listing_path(canonical_language, group_slug)

    if Language.canonical_redirect?(conn, language, canonical_language, canonical_url) do
      {:redirect_301, canonical_url}
    else
      do_render_search(group, group_slug, language, query)
    end
  end

  defp do_render_search(group, group_slug, language, query) do
    canonical_language = Language.get_canonical_url_language(language)
    {posts, date_counts} = search_posts(group_slug, canonical_language, query)
    display_name = Publishing.translated_group_name(group, canonical_language) || group_slug

    translations =
      Translations.build_listing_translations(
        group_slug,
        canonical_language,
        PostFetching.list_posts_with_cache(group_slug)
      )

    {:ok,
     %{
       page_title: display_name,
       group: group,
       posts: posts,
       featured_posts: [],
       featured_layout: Map.get(group, "featured_layout", "hero"),
       featured_style: Map.get(group, "featured_style", "classic"),
       newest_posts: [],
       newest_layout: Map.get(group, "newest_layout", "hero"),
       newest_style: Map.get(group, "newest_style", "classic"),
       date_counts: date_counts,
       current_language: canonical_language,
       translations: translations,
       page: 1,
       per_page: @search_limit,
       total_count: length(posts),
       total_pages: if(posts == [], do: 0, else: 1),
       breadcrumbs: [%{label: display_name, url: nil}],
       search_query: query
     }}
  end

  @doc """
  Search matches for a group's public listing: a DB substring pass (title +
  body of active PUBLISHED versions, candidate languages, ILIKE-escaped)
  intersected with the chronological cache maps — so results carry the same
  resolved titles/URLs/order as the listing. Returns `{posts, date_counts}`,
  the counts computed over the WHOLE published set so a matched timestamp
  post's URL keeps its time segment when non-matched same-day siblings exist.
  """
  # The DB uuid pass is capped far above the visible result count, NOT at it:
  # LIMIT without ORDER BY returns an arbitrary subset, so truncating to 50 in
  # SQL would drop newest matches for high-frequency substrings. The wide cap
  # only bounds abuse; the newest-50 selection happens after the chronological
  # intersect. Known limit: the intersect runs over the listing cache (most
  # recent ~5,000 posts), so matches older than the cache horizon don't
  # surface — same horizon the listing itself has.
  @db_match_cap 2000

  @spec search_posts(String.t(), String.t(), String.t()) :: {[map()], map()}
  def search_posts(group_slug, language, query) do
    uuids =
      group_slug
      |> DBStorage.search_published_post_uuids(
        language_candidates(language),
        query,
        @db_match_cap
      )
      |> MapSet.new()

    all = chronological_posts(group_slug, language)

    matches =
      all
      |> Enum.filter(&MapSet.member?(uuids, &1[:uuid]))
      |> Enum.take(@search_limit)

    {matches, group_date_counts(group_slug)}
  end

  @doc """
  The date→count map that decides the date-only vs date+time URL form for
  timestamp posts, computed over the group's published set across ALL
  languages — the same basis URL resolution (`Posts.list_times_on_date/2`)
  uses. Never build these counts from a language-filtered list: the card
  would emit a date-only URL whenever the same-day sibling merely lacks the
  viewer's translation, and that URL resolves to a different post.
  """
  @spec group_date_counts(String.t()) :: map()
  def group_date_counts(group_slug) do
    # Every post, protected ones included: the counts decide URL shapes,
    # which must agree with routing (`Posts.list_times_on_date/2`).
    group_slug
    |> PostFetching.list_all_posts_with_cache()
    |> filter_published()
    |> PublishingHTML.build_date_counts()
  end

  # Content-language candidates for the DB search. A full-dialect request
  # ("en-GB") matches that dialect plus a legacy base-code row ONLY — widening
  # to sibling dialects would surface en-US-only matches on the en-GB listing.
  # A base-code request ("en") is the ambiguous form: any enabled dialect of
  # the base can be what the listing resolves to, so all of them qualify.
  defp language_candidates(language) do
    base = LanguageHelpers.url_language_code(language) || language

    if language == base do
      dialects =
        Enum.filter(Publishing.enabled_language_codes(), fn code ->
          LanguageHelpers.url_language_code(code) == base
        end)

      Enum.uniq([base | dialects])
    else
      [language, base]
    end
  rescue
    _ -> [language]
  end

  @doc """
  `chronological_posts/3` narrowed to a term scope: `nil` (whole group),
  `{:category, slug}` (the category AND its descendants — WordPress archive
  rule), or `{:tag, tag}` (case-insensitive tag match). Returns
  `{:ok, posts, label}` where label is the category's translated name (nil
  for the whole group, the raw tag for tags), or `{:error, :not_found}` for
  an unknown category / a tag no published post carries.
  """
  @spec scoped_chronological_posts(String.t(), String.t(), term_scope() | nil) ::
          {:ok, [map()], String.t() | nil} | {:error, :not_found}
  def scoped_chronological_posts(group_slug, language, nil) do
    {:ok, chronological_posts(group_slug, language), nil}
  end

  def scoped_chronological_posts(group_slug, language, {:category, category_slug}) do
    with {:ok, category} <- Categories.by_slug(group_slug, category_slug) do
      subtree = Categories.subtree_uuids(group_slug, category.uuid)

      posts =
        group_slug
        |> chronological_posts(language)
        |> Enum.filter(fn post ->
          Enum.any?(post[:category_uuids] || [], &MapSet.member?(subtree, &1))
        end)

      {:ok, posts, PublishingCategory.translated_name(category, language)}
    end
  end

  def scoped_chronological_posts(group_slug, language, {:tag, tag}) do
    needle = String.downcase(tag)

    posts =
      group_slug
      |> chronological_posts(language)
      |> Enum.filter(fn post ->
        (get_in(post, [:metadata, :tags]) || [])
        |> Enum.any?(&(String.downcase(to_string(&1)) == needle))
      end)

    # A tag exists only through use — an unmatched tag is a 404, not an
    # empty archive (mirrors WordPress).
    if posts == [], do: {:error, :not_found}, else: {:ok, posts, tag}
  end

  @doc """
  Renders a category/tag archive: the listing shape (`render_group_index/3`
  fields) with the term's posts, the bands suppressed, and a `:term_filter`
  map (`%{type:, label:, count:}`) for the heading. Single results page,
  newest first, capped like search.
  """
  @spec render_term_archive(Plug.Conn.t(), String.t(), String.t(), term_scope()) ::
          listing_result() | {:error, :not_found}
  def render_term_archive(conn, group_slug, language, term) do
    case fetch_group(group_slug) do
      {:ok, group} ->
        # Canonical-prefix parity with the plain listing (archives are
        # indexable HTML); the consumer preserves the query string. Group
        # existence is checked FIRST so a garbage group 404s without a hop.
        canonical_language = Language.get_canonical_url_language(language)
        canonical_url = PublishingHTML.term_archive_path(canonical_language, group_slug, term)

        if Language.canonical_redirect?(conn, language, canonical_language, canonical_url) do
          {:redirect_301, canonical_url}
        else
          do_render_term_archive(group, group_slug, canonical_language, term)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_render_term_archive(group, group_slug, canonical_language, term) do
    with {:ok, posts, label} <- scoped_chronological_posts(group_slug, canonical_language, term) do
      display_name = Publishing.translated_group_name(group, canonical_language) || group_slug
      {type, raw} = term
      term_label = label || raw

      translations =
        Translations.build_listing_translations(
          group_slug,
          canonical_language,
          PostFetching.list_posts_with_cache(group_slug)
        )

      category = term_category(group_slug, term)
      categories = listing_categories(group, group_slug)

      {:ok,
       %{
         page_title:
           (category && PublishingCategory.seo_title(category)) ||
             "#{display_name} · #{term_label}",
         meta_description: category && PublishingCategory.seo_description(category),
         category_index: category_index(group, categories),
         group: group,
         posts: Enum.take(posts, @search_limit),
         featured_posts: [],
         featured_layout: Map.get(group, "featured_layout", "hero"),
         featured_style: Map.get(group, "featured_style", "classic"),
         newest_posts: [],
         newest_layout: Map.get(group, "newest_layout", "hero"),
         newest_style: Map.get(group, "newest_style", "classic"),
         # Full-group, all-language counts — a same-day sibling outside this
         # archive (or without this translation) must still force the
         # time-segment URL form for timestamp posts.
         date_counts: group_date_counts(group_slug),
         current_language: canonical_language,
         translations: translations,
         page: 1,
         per_page: @search_limit,
         total_count: length(posts),
         total_pages: if(posts == [], do: 0, else: 1),
         breadcrumbs: [%{label: display_name, url: nil}],
         # `value` is the raw slug/tag (URL identity — feeds, autodiscovery);
         # `label` is the translated display name.
         term_filter: %{type: type, value: raw, label: term_label, count: length(posts)}
       }}
    end
  end

  defp term_category(group_slug, {:category, slug}) do
    case Categories.by_slug(group_slug, slug) do
      {:ok, category} -> category
      _ -> nil
    end
  end

  defp term_category(_group_slug, _term), do: nil

  @doc """
  The group's published posts for the requested language, title/excerpt-resolved
  and sorted newest-first — the shared source for the RSS feed and the post
  page's prev/next navigation. Deliberately independent of the group's
  `listing_sort`: feeds and chronological neighbors always mean "newest first".
  """
  @spec chronological_posts(String.t(), String.t(), pos_integer() | nil, keyword()) :: [map()]
  def chronological_posts(group_slug, language, limit \\ nil, opts \\ []) do
    # Public posts only, unless the caller authorizes each protected one
    # itself (`include_protected: true` — the comment POST does).
    source =
      if Keyword.get(opts, :include_protected, false),
        do: PostFetching.list_all_posts_with_cache(group_slug),
        else: PostFetching.list_posts_with_cache(group_slug)

    posts =
      source
      |> filter_published()
      |> filter_by_exact_language(group_slug, language)
      |> resolve_posts_for_language(language)
      # uuid tie-break (same rationale as split_newest/2): published_at has
      # second precision, so same-second publishes would otherwise order
      # non-deterministically across cache rebuilds — flipping feed order
      # and swapping prev/next neighbors.
      |> Enum.sort_by(&listing_sort_pair/1, :desc)

    if limit, do: Enum.take(posts, limit), else: posts
  end

  @doc """
  The chronological neighbors of a post within its group + language, as
  `%{newer:, older:, date_counts:}` — either neighbor `nil` at the chronology's
  edge (or when the post isn't in the published set, e.g. a draft preview).
  `date_counts` covers the WHOLE published set, so a timestamp neighbor's URL
  correctly includes its time segment when the date has same-day siblings.
  """
  @spec neighbor_posts(String.t(), String.t(), String.t()) ::
          %{newer: map() | nil, older: map() | nil, date_counts: map()}
  def neighbor_posts(group_slug, language, post_uuid) do
    posts = chronological_posts(group_slug, language)
    date_counts = group_date_counts(group_slug)

    {newer, older} =
      case Enum.find_index(posts, &(&1[:uuid] == post_uuid)) do
        # Sorted newest-first: the entry before is newer, the one after is older.
        nil -> {nil, nil}
        idx -> {if(idx > 0, do: Enum.at(posts, idx - 1)), Enum.at(posts, idx + 1)}
      end

    %{newer: newer, older: older, date_counts: date_counts}
  end

  # Orders the published posts by effective publish date, newest or oldest first
  # per the group's `listing_sort`. The effective date is post_date/post_time for
  # timestamp-mode posts and the version's published_at for slug-mode posts (which
  # have no post_date) — so a slug-mode blog sorts by when readers saw the post,
  # not by row-creation time. Keys are ISO-8601 strings, which sort chronologically.
  # The uuid tie-break (same rationale as split_newest/2) keeps same-second
  # posts from reordering between cache rebuilds and swapping across pages.
  defp sort_listing(posts, "oldest"), do: Enum.sort_by(posts, &listing_sort_pair/1, :asc)
  defp sort_listing(posts, _newest), do: Enum.sort_by(posts, &listing_sort_pair/1, :desc)

  defp listing_sort_pair(post), do: {listing_sort_key(post), post[:uuid] || ""}

  defp listing_sort_key(post) do
    cond do
      match?(%Date{}, post[:date]) ->
        time =
          case post[:time] do
            %Time{} = t -> Time.to_iso8601(t)
            _ -> "00:00:00"
          end

        Date.to_iso8601(post.date) <> "T" <> time

      is_binary(get_in(post, [:metadata, :published_at])) and post.metadata.published_at != "" ->
        post.metadata.published_at

      true ->
        "0000-01-01T00:00:00"
    end
  end

  # Splits published posts into {featured, regular}, preserving the incoming
  # order within each side (Enum.split_with is stable). When the group has
  # featured display turned off, everything is treated as regular.
  defp partition_featured(posts, false), do: {[], posts}

  defp partition_featured(posts, true) do
    Enum.split_with(posts, &featured_post?/1)
  end

  defp featured_post?(post) do
    case post[:metadata] do
      %{featured: true} -> true
      _ -> false
    end
  end

  # Pulls the chronologically newest post out of the grid for the "Latest"
  # band. Picked by the same effective-date key the listing sorts by, so it is
  # the newest post regardless of the group's listing_sort direction. Runs
  # after partition_featured/2 — a featured newest post stays in the Featured
  # band (more important) and Latest takes the next-newest.
  defp split_newest(posts, false), do: {[], posts}
  defp split_newest([], true), do: {[], []}

  defp split_newest(posts, true) do
    # uuid tie-break: same-second effective dates would otherwise pin
    # whichever post enumerates first in the current sort order, so a sort
    # toggle or cache regen could swap the Latest band between ties.
    newest = Enum.max_by(posts, &listing_sort_pair/1)
    # List.delete removes by structural equality — safe because post maps
    # carry distinct uuids, so two entries can never be structurally equal.
    {[newest], List.delete(posts, newest)}
  end

  # ============================================================================
  # Per-Language Resolution
  # ============================================================================

  # Resolves listing post metadata (title, excerpt) for the requested language.
  # DB-mode listing maps carry `language_titles` and `language_excerpts` maps
  # so the template shows the correct translation, not just the primary language.
  defp resolve_posts_for_language(posts, language) do
    Enum.map(posts, fn post ->
      resolve_post_for_language(post, language)
    end)
  end

  defp resolve_post_for_language(post, language) do
    lang_titles = post[:language_titles] || %{}
    lang_excerpts = post[:language_excerpts] || %{}
    metadata = post[:metadata] || %{}

    resolved_key = LanguageHelpers.resolve_language_key(language, Map.keys(lang_titles))

    title = Map.get(lang_titles, resolved_key, metadata[:title] || Constants.default_title())
    excerpt = Map.get(lang_excerpts, resolved_key)

    # A language's own featured image (issue #74) in place of the shared one.
    image =
      Map.get(post[:language_featured_images] || %{}, resolved_key) ||
        metadata[:featured_image_uuid]

    post
    |> Map.update(:metadata, %{title: title}, &Map.put(&1, :title, title))
    |> Map.update!(:metadata, &Map.put(&1, :featured_image_uuid, image))
    |> then(fn p ->
      if excerpt, do: Map.put(p, :content, excerpt), else: p
    end)
  end

  # ============================================================================
  # Filtering Functions
  # ============================================================================

  @doc """
  Filters posts to only include published ones.
  Excludes timestamp-mode posts with a future post_date.
  """
  @spec filter_published([map()]) :: [map()]
  def filter_published(posts) do
    # One settings read for the whole pass — this runs over the listing cache
    # (up to 5,000 entries) on every public request.
    now = DateTime.utc_now()
    tz = Constants.site_tz()

    Enum.filter(posts, fn post ->
      post[:metadata] && Constants.published?(post.metadata.status) &&
        not Constants.scheduled_ahead?(post, now, tz)
    end)
  end

  @doc """
  Filter posts to only include those that have matching language content.
  Handles both exact matches and base code matches (e.g., "en" matches "en-US").
  Status comes from the post level; the matched language's CONTENT must also
  be real — the editor's "Add language" creates `{title: "Untitled",
  content: ""}` on the post's active version, which is public the instant it
  commits, so existence-only visibility rendered an Untitled card with an
  empty preview on that language's listing. Real = a non-default title OR a
  non-empty excerpt (a title-only translation still lists).
  """
  @spec filter_by_exact_language([map()], term(), String.t()) :: [map()]
  def filter_by_exact_language(posts, _group_slug, language) do
    Enum.filter(posts, fn post ->
      available = post[:available_languages] || []

      case find_matching_language(language, available) do
        nil -> false
        matched_key -> matched_content_real?(post, matched_key)
      end
    end)
  end

  defp matched_content_real?(post, key) do
    case post[:language_titles] do
      %{} = titles when is_map_key(titles, key) ->
        title = Map.get(titles, key)
        excerpt = get_in(post, [:language_excerpts, key])

        (title not in [nil, ""] and title != Constants.default_title()) or
          (is_binary(excerpt) and excerpt != "")

      # Maps without per-language titles (minimal fixtures, legacy shapes)
      # keep existence-only semantics.
      _ ->
        true
    end
  end

  @doc """
  Strict version - only matches exact language, no fallback to base code.
  """
  @spec filter_by_exact_language_strict([map()], String.t()) :: [map()]
  def filter_by_exact_language_strict(posts, language) do
    Enum.filter(posts, fn post ->
      available = post[:available_languages] || []
      language in available
    end)
  end

  @doc """
  Find a matching language in available languages.
  Handles exact matches and base code matching.

  A full dialect that is itself ENABLED (a real sibling URL like `/en-gb/`)
  never falls back onto a sibling dialect — only onto a literal legacy base
  row (`"en"`). Base-code requests and non-enabled dialect requests keep the
  historical tolerant matching.
  """
  @spec find_matching_language(String.t(), [String.t()]) :: String.t() | nil
  def find_matching_language(language, available_languages) do
    cond do
      # Direct match
      language in available_languages ->
        language

      # Base code - find a dialect that matches
      Language.base_code?(language) ->
        Language.find_dialect_for_base_in_languages(language, available_languages)

      # Full dialect not directly present
      true ->
        match_full_dialect(language, available_languages)
    end
  end

  defp match_full_dialect(language, available_languages) do
    down = String.downcase(language)
    base = DialectMapper.extract_base(language)

    ci_exact = Enum.find(available_languages, &(String.downcase(&1) == down))

    cond do
      ci_exact != nil ->
        ci_exact

      # An enabled sibling URL matches its own row or the legacy base row —
      # never the OTHER sibling (that would list en-US content on /en-gb/).
      Enum.any?(LanguageHelpers.enabled_language_codes(), &(String.downcase(&1) == down)) ->
        if base in available_languages, do: base

      true ->
        Language.find_dialect_for_base_in_languages(base, available_languages)
    end
  end

  # ============================================================================
  # Pagination
  # ============================================================================

  @doc """
  Paginates a list of posts.
  """
  @spec paginate(list(), pos_integer(), pos_integer()) :: list()
  def paginate(posts, page, per_page) do
    posts
    |> Enum.drop((page - 1) * per_page)
    |> Enum.take(per_page)
  end

  @doc """
  Gets the page number from params.
  """
  @spec get_page_param(map()) :: pos_integer()
  def get_page_param(params) do
    case Map.get(params, "page", "1") do
      page when is_binary(page) ->
        case Integer.parse(page) do
          {num, _} when num > 0 -> num
          _ -> 1
        end

      page when is_integer(page) and page > 0 ->
        page

      _ ->
        1
    end
  end

  @doc """
  Gets the posts per page setting.
  """
  @spec get_per_page_setting() :: pos_integer()
  def get_per_page_setting do
    value = Settings.get_setting_cached("publishing_posts_per_page")

    case value do
      nil ->
        20

      v when is_binary(v) ->
        case Integer.parse(v) do
          {num, _} when num > 0 -> num
          _ -> 20
        end

      v when is_integer(v) and v > 0 ->
        v

      _ ->
        20
    end
  end

  # ============================================================================
  # Helper Functions
  # ============================================================================

  @doc """
  Fetches group configuration by slug.
  """
  @spec fetch_group(term()) :: {:ok, map()} | {:error, :group_not_found}
  def fetch_group(group_slug) do
    group_slug = group_slug |> to_string() |> String.trim()

    case Enum.find(Publishing.list_groups(), &group_slug_matches?(&1, group_slug)) do
      nil -> {:error, :group_not_found}
      group -> {:ok, group}
    end
  end

  defp group_slug_matches?(%{"slug" => slug}, target) when is_binary(slug) do
    String.downcase(slug) == String.downcase(target)
  end

  defp group_slug_matches?(_, _), do: false
end
