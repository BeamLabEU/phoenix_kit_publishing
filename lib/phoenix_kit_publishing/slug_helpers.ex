defmodule PhoenixKit.Modules.Publishing.SlugHelpers do
  @moduledoc """
  Slug validation and generation for the Publishing module.

  Handles slug format validation, uniqueness checking (DB-only),
  URL slug validation for per-language slugs, and slug generation.
  """

  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.ListingCache
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Slug

  require Logger

  @slug_style_key "publishing_slug_style"
  @default_slug_style "transliterate"

  # Auto-generation cap. Applies to slugs derived from titles / AI
  # translation / transliteration — the caller's typed input is bounded
  # by `Constants.max_slug_length/0` (500) instead, so a human can
  # override with something longer when they need to.
  #
  # 60 characters matches the widely-cited SEO guidance derived from
  # Google's title-tag length recommendation (Ahrefs, Moz, Yoast, and
  # Semrush all converge on 50–75 for URL slugs; 60 is the median).
  # Short slugs read better, rank slightly better in Google's own
  # tests, and fit inside SERP and social-share cards without truncation.
  #
  # Uniqueness suffixes (`-2`, `-3`, …) are appended AFTER the cap, so
  # the final saved slug can be marginally longer than 60 — still well
  # inside the 500-char column and well inside SEO tolerance.
  @seo_slug_length 60

  # ASCII slug shape — produced by the :transliterate and :ascii styles.
  @ascii_slug_pattern ~r/^[a-z0-9]+(?:-[a-z0-9]+)*$/
  # Unicode slug shape — produced by the :unicode style (letters/numbers from
  # any script, separated by hyphens).
  @unicode_slug_pattern ~r/^[\p{L}\p{N}]+(?:-[\p{L}\p{N}]+)*$/u

  # Reserved route words that cannot be used as URL slugs
  @reserved_route_words ~w(admin api assets phoenix_kit auth login logout register settings)

  # Lowercase Cyrillic -> Latin transliteration table (Russian). Applied before
  # the ASCII strip so non-Latin titles produce real slugs instead of
  # collapsing to "untitled".
  @cyrillic_map %{
    "а" => "a",
    "б" => "b",
    "в" => "v",
    "г" => "g",
    "д" => "d",
    "е" => "e",
    "ё" => "e",
    "ж" => "zh",
    "з" => "z",
    "и" => "i",
    "й" => "i",
    "к" => "k",
    "л" => "l",
    "м" => "m",
    "н" => "n",
    "о" => "o",
    "п" => "p",
    "р" => "r",
    "с" => "s",
    "т" => "t",
    "у" => "u",
    "ф" => "f",
    "х" => "h",
    "ц" => "ts",
    "ч" => "ch",
    "ш" => "sh",
    "щ" => "shch",
    "ъ" => "",
    "ы" => "y",
    "ь" => "",
    "э" => "e",
    "ю" => "yu",
    "я" => "ya"
  }

  @doc """
  Returns the configured slug style as an atom.

  `:transliterate` (default) | `:unicode` | `:ascii`. Controlled by the
  `publishing_slug_style` setting; falls back to `:transliterate` on any error.
  """
  @spec slug_style() :: :transliterate | :unicode | :ascii
  def slug_style do
    case Settings.get_setting_cached(@slug_style_key, @default_slug_style) do
      "unicode" -> :unicode
      "ascii" -> :ascii
      _ -> :transliterate
    end
  rescue
    _ -> :transliterate
  end

  @doc """
  Converts text into a slug honoring the configured (or given) style.

    * `:transliterate` — map Cyrillic + strip Latin diacritics to ASCII, then
      `[a-z0-9-]`. Default; keeps URLs ASCII and validation simple.
    * `:unicode` — keep letters/numbers from any script (e.g. `привет-мир`).
    * `:ascii` — legacy behavior: strip everything non-ASCII.

  Pass `style: :unicode` to override the setting (used by tests).
  """
  @spec slugify(String.t() | nil, keyword()) :: String.t()
  def slugify(text, opts \\ [])
  def slugify(nil, _opts), do: ""

  def slugify(text, opts) when is_binary(text) do
    slug = do_slugify(text, Keyword.get(opts, :style) || slug_style())
    if Keyword.get(opts, :cap, true), do: cap_length(slug), else: slug
  end

  def slugify(_text, _opts), do: ""

  @doc """
  Returns true when slugifying `text` would be truncated to fit the cap — i.e.
  the full title did NOT fully fit into the generated slug.

  Lets interactive callers warn the user that not all of the title became the
  slug (automatic generation never errors — it just shortens).
  """
  @spec slug_truncated?(String.t() | nil, keyword()) :: boolean()
  def slug_truncated?(text, opts \\ [])
  def slug_truncated?(nil, _opts), do: false

  def slug_truncated?(text, opts) when is_binary(text) do
    uncapped = slugify(text, Keyword.put(opts, :cap, false))
    Shared.codepoint_length(uncapped) > effective_max_slug_length()
  end

  def slug_truncated?(_text, _opts), do: false

  # The effective slug cap: never larger than the save limit, so a generated
  # slug can't fail `validate_length(:slug/:url_slug, max: max_slug_length)`.
  defp effective_max_slug_length, do: min(@seo_slug_length, Constants.max_slug_length())

  # Truncate to the effective cap at a hyphen boundary so we never cut a word in
  # half and never overflow what save accepts.
  defp cap_length(slug) do
    max = effective_max_slug_length()

    if Shared.codepoint_length(slug) <= max do
      slug
    else
      slug
      |> Shared.truncate_codepoints(max)
      |> String.replace(~r/-[^-]*$/, "")
      |> String.trim("-")
    end
  end

  defp do_slugify(text, :unicode) do
    text
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\p{N}]+/u, "-")
    |> String.replace(~r/-+/, "-")
    |> String.trim("-")
  end

  defp do_slugify(text, :ascii) do
    text
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, "-")
    |> String.replace(~r/-+/, "-")
    |> String.trim("-")
  end

  # :transliterate (default)
  defp do_slugify(text, _style) do
    text
    |> String.downcase()
    |> transliterate()
    |> String.normalize(:nfd)
    |> String.replace(~r/[\x{0300}-\x{036f}]/u, "")
    |> String.replace(~r/[^a-z0-9]+/u, "-")
    |> String.replace(~r/-+/, "-")
    |> String.trim("-")
  end

  defp transliterate(text) do
    text
    |> String.graphemes()
    |> Enum.map_join("", fn ch -> Map.get(@cyrillic_map, ch, ch) end)
  end

  # Slug-shape regex for the active style.
  defp slug_pattern do
    case slug_style() do
      :unicode -> @unicode_slug_pattern
      _ -> @ascii_slug_pattern
    end
  end

  @doc """
  Returns true when the slug matches the active style's shape pattern.

  Style-aware companion for group-slug validation in the facade.
  """
  @spec matches_shape?(any()) :: boolean()
  def matches_shape?(slug) when is_binary(slug), do: Regex.match?(slug_pattern(), slug)
  def matches_shape?(_), do: false

  # HTML5 `pattern` attribute sources — mirror the shape regexes above but as
  # plain strings (the attribute is compiled Unicode-aware by the browser, so
  # `\p{L}`/`\p{N}` resolve under :unicode).
  @ascii_html_pattern "[a-z0-9]+(-[a-z0-9]+)*"
  @unicode_html_pattern "[\\p{L}\\p{N}]+(-[\\p{L}\\p{N}]+)*"

  @doc """
  Returns the HTML5 `pattern` attribute source matching the active slug style.

  Keeps the editor's `url_slug` input client-side validation in sync with the
  server-side `validate_url_slug/4` — ASCII for `:transliterate`/`:ascii`,
  Unicode letters/numbers for `:unicode`. Without this the input would reject a
  valid Unicode slug the server accepts.
  """
  @spec html_input_pattern() :: String.t()
  def html_input_pattern do
    case slug_style() do
      :unicode -> @unicode_html_pattern
      _ -> @ascii_html_pattern
    end
  end

  @doc """
  Validates whether the given string is a valid slug format and not a reserved language code.
  """
  @spec validate_slug(String.t()) ::
          {:ok, String.t()} | {:error, :invalid_format | :reserved_language_code}
  def validate_slug(slug) when is_binary(slug) do
    cond do
      not Regex.match?(slug_pattern(), slug) ->
        {:error, :invalid_format}

      LanguageHelpers.reserved_language_code?(slug) ->
        {:error, :reserved_language_code}

      # Post/group slugs become URL segments too, so reject route words like
      # "admin"/"api" the same way url_slugs do: a group slugged "admin" would
      # take the host's own pages over (see `reserved_route_word?/1`).
      reserved_route_word?(slug) ->
        {:error, :reserved_route_word}

      true ->
        {:ok, slug}
    end
  end

  @doc """
  Whether `slug` is a route word the host serves itself (`admin`, `api`,
  `assets`, `phoenix_kit`, `auth`, `login`, `logout`, `register`,
  `settings`). A group slugged with one would take those pages over:
  `RouterDispatch` rewrites a request whose first segment is a group slug
  before the router matches, so the group wins, not the host.
  `validate_slug/1`, `validate_url_slug/4` and
  `PhoenixKit.Modules.Publishing.valid_slug?/1` all refuse it here; groups
  refuse core's other top-level segments too (`Groups.reserved_group_slugs/0`).
  """
  @spec reserved_route_word?(String.t()) :: boolean()
  def reserved_route_word?(slug) when is_binary(slug), do: slug in @reserved_route_words

  @doc "The reserved route words, in full — so a caller can enumerate what `reserved_route_word?/1` refuses."
  @spec reserved_route_words() :: [String.t()]
  def reserved_route_words, do: @reserved_route_words

  @doc """
  Validates whether the given string is a slug and not a reserved language code.
  """
  @spec valid_slug?(String.t()) :: boolean()
  def valid_slug?(slug) when is_binary(slug) do
    case validate_slug(slug) do
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  @doc """
  Validates a per-language URL slug for uniqueness within a group+language combination.
  """
  @spec validate_url_slug(String.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, atom()}
  def validate_url_slug(group_slug, url_slug, language, exclude_post_slug \\ nil) do
    cond do
      not Regex.match?(slug_pattern(), url_slug) ->
        {:error, :invalid_format}

      LanguageHelpers.reserved_language_code?(url_slug) ->
        {:error, :reserved_language_code}

      reserved_route_word?(url_slug) ->
        {:error, :reserved_route_word}

      conflicts_with_post_slug?(group_slug, url_slug, exclude_post_slug) ->
        {:error, :conflicts_with_post_slug}

      url_slug_exists?(group_slug, url_slug, language, exclude_post_slug) ->
        {:error, :slug_already_exists}

      claims_other_posts_previous_slug?(group_slug, url_slug, language, exclude_post_slug) ->
        {:error, :conflicts_with_previous_slug}

      true ->
        {:ok, url_slug}
    end
  end

  # Reject claiming a slug that is another post's PREVIOUS slug — taking it would
  # hijack that post's 301 redirect (current-slug lookup wins over previous-slug),
  # silently stealing its old-URL traffic. Advisory: fail OPEN on a DB hiccup so a
  # transient error doesn't block saves (unlike url_slug_exists?/4, the hard
  # uniqueness gate, which fails closed).
  defp claims_other_posts_previous_slug?(group_slug, url_slug, language, exclude_post_slug) do
    DBStorage.previous_url_slug_taken_by_other_post?(
      group_slug,
      language,
      url_slug,
      exclude_post_slug
    )
  rescue
    error ->
      Logger.warning("[Slugs] previous-slug containment check failed: #{inspect(error)}")
      false
  end

  @doc """
  Checks if a slug already exists within the given publishing group (DB-only).

  A trashed post's slug counts: the unique index covers it, so the post can be
  restored under it.
  """
  @spec slug_exists?(String.t(), String.t()) :: boolean()
  def slug_exists?(group_slug, post_slug) do
    DBStorage.post_slug_taken?(group_slug, post_slug)
  rescue
    error ->
      # Fails OPEN, unlike url_slug_exists?/4 below, on purpose: the post
      # slug has a unique index (`idx_publishing_posts_group_slug`), so a
      # duplicate that slips past a DB hiccup here is rejected at the write
      # and mapped to `:slug_already_exists`; treating the hiccup as "taken"
      # would silently suffix a slug that was free. Logged so a persistent
      # failure is diagnosable.
      Logger.warning(
        "[Slugs] slug uniqueness check failed for #{inspect(post_slug)}, " <>
          "leaving it to the unique index: #{inspect(error)}"
      )

      false
  end

  @doc """
  Clears custom url_slugs that conflict with a given post slug.
  """
  @spec clear_conflicting_url_slugs(String.t(), String.t()) :: [{String.t(), String.t()}]
  def clear_conflicting_url_slugs(group_slug, post_slug) do
    # On a cache miss, fall back to the SAME source the cache is built from
    # (`list_posts_for_listing/1`), so the conflict scan sees identical
    # `:language_slugs`-bearing maps either way. This is a mutation path:
    # silently returning [] on a miss (memory cache disabled, or a loser of a
    # concurrent regeneration) would skip conflict cleanup and leave a stale
    # custom url_slug pointing at the wrong post.
    posts =
      case ListingCache.read(group_slug) do
        {:ok, posts} -> posts
        {:error, _} -> DBStorage.list_posts_for_listing(group_slug)
      end

    conflicts = find_conflicting_url_slugs(posts, post_slug)
    clear_url_slugs_for_conflicts(group_slug, post_slug, conflicts)
    log_cleared_conflicts(conflicts, post_slug)
    conflicts
  end

  @doc """
  Clears a specific url_slug from all translations of a single post (DB-only).
  """
  @spec clear_url_slug_from_post(String.t(), String.t(), String.t()) :: [String.t()]
  def clear_url_slug_from_post(group_slug, post_slug, url_slug_to_clear) do
    DBStorage.clear_url_slug_from_post(group_slug, post_slug, url_slug_to_clear)
  end

  @doc """
  Generates a unique slug based on title and optional preferred slug.
  """
  @spec generate_unique_slug(String.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, String.t()} | {:error, :invalid_format | :reserved_language_code}
  def generate_unique_slug(group_slug, title, preferred_slug \\ nil, opts \\ []) do
    current_slug = Keyword.get(opts, :current_slug)

    base_slug_result =
      case preferred_slug do
        nil ->
          {:ok, slugify(title)}

        slug when is_binary(slug) ->
          sanitized = slugify(slug)
          if sanitized == "", do: {:ok, slugify(title)}, else: validate_slug(sanitized)
      end

    case base_slug_result do
      {:ok, base_slug} when base_slug != "" ->
        {:ok,
         Slug.ensure_unique(base_slug, fn candidate ->
           slug_exists_for_generation?(group_slug, candidate, current_slug)
         end)}

      {:ok, ""} ->
        {:ok,
         Slug.ensure_unique("untitled", fn candidate ->
           slug_exists_for_generation?(group_slug, candidate, current_slug)
         end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ===========================================================================
  # Private Helpers
  # ===========================================================================

  defp conflicts_with_post_slug?(group_slug, url_slug, exclude_post_slug) do
    if url_slug == exclude_post_slug do
      false
    else
      slug_exists?(group_slug, url_slug)
    end
  end

  defp url_slug_exists?(group_slug, url_slug, language, exclude_post_slug) do
    # Always go to the DB (any-version variant) for uniqueness checks —
    # `ListingCache` is built from active versions only, so a cache-hit
    # path would silently miss draft-to-draft collisions and let two
    # authors take the same `url_slug` simultaneously before either
    # publishes. Uniqueness checks fire on create / save, which is
    # infrequent enough that bypassing the cache is fine.
    #
    # The exclusion of the current post happens in SQL (not by inspecting a
    # single fetched row) so a real collision can't be masked when the
    # arbitrarily-ordered match is the post being edited.
    DBStorage.url_slug_taken_by_other_post?(group_slug, language, url_slug, exclude_post_slug)
  rescue
    error ->
      # Fail CLOSED on a uniqueness gate: a DB hiccup must reject the save, not
      # silently approve a possibly-duplicate url_slug (there's no DB unique index
      # backing this, so this check is the only guard). Logged so a persistent
      # failure is diagnosable rather than silently blocking every save.
      Logger.warning(
        "[Slugs] url_slug uniqueness check failed for #{inspect(url_slug)}, " <>
          "treating as taken: #{inspect(error)}"
      )

      true
  end

  defp slug_exists_for_generation?(_group_slug, candidate, current_slug)
       when not is_nil(current_slug) and candidate == current_slug,
       do: false

  # A slug derived from the title skipped `validate_slug/1`, which only the
  # preferred slug went through: a post titled "EN" or "Admin" got the language
  # code or route word as its slug. Such a candidate counts as taken, so the
  # generator moves on to `en-2` / `admin-2`.
  defp slug_exists_for_generation?(group_slug, candidate, _current_slug) do
    not match?({:ok, _}, validate_slug(candidate)) or slug_exists?(group_slug, candidate)
  end

  defp find_conflicting_url_slugs(posts, post_slug) do
    posts
    |> Enum.reject(fn post -> post.slug == post_slug end)
    |> Enum.flat_map(fn post ->
      (post.language_slugs || %{})
      |> Enum.filter(fn {_lang, url_slug} -> url_slug == post_slug end)
      |> Enum.map(fn {lang, _} -> {post.slug, lang} end)
    end)
  end

  defp clear_url_slugs_for_conflicts(group_slug, slug_to_clear, conflicts) do
    Enum.each(conflicts, fn {conflicting_post_slug, _language} ->
      DBStorage.clear_url_slug_from_post(group_slug, conflicting_post_slug, slug_to_clear)
    end)
  end

  defp log_cleared_conflicts([], _post_slug), do: :ok

  defp log_cleared_conflicts(conflicts, post_slug) do
    Logger.warning(
      "[Slugs] Cleared conflicting url_slugs for post slug '#{post_slug}': #{inspect(conflicts)}"
    )
  end
end
