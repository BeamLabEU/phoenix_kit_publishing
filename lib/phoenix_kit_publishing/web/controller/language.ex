defmodule PhoenixKit.Modules.Publishing.Web.Controller.Language do
  @moduledoc """
  Language detection and resolution for the publishing controller.

  Handles detecting whether URL parameters represent language codes,
  resolving language codes to content languages, and determining
  canonical URL language codes.
  """

  alias PhoenixKit.Modules.Languages
  alias PhoenixKit.Modules.Languages.DialectMapper
  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.ListingCache
  alias PhoenixKit.Modules.Publishing.PostAccess
  alias PhoenixKit.Modules.Publishing.PostAccess.Viewer

  # ============================================================================
  # Language Detection
  # ============================================================================

  @doc """
  Detects whether the 'language' parameter is actually a language code or a group slug.

  This allows the same route pattern (/:language/:group/*path) to work for both:
  - Multi-language: /en/my-group/my-post (language=en, group=my-group)
  - Single-language: /my-group/my-post (language=my-group, needs adjustment)

  Returns {detected_language, adjusted_params}
  """
  @spec detect_language_or_group(String.t() | nil, map(), Viewer.t() | nil) :: {String.t(), map()}
  def detect_language_or_group(language_param, params, viewer \\ nil) do
    # First check if it's a known/predefined language
    # Then check if content exists for this language in the group (handles unknown languages like "af")
    group_slug = params["group"]

    cond do
      # A dialect URL segment matching an ENABLED code — normalized to the
      # stored BCP-47 case ("en-gb" → "en-GB") so every downstream match
      # (content rows, canonical comparisons, switcher identity) sees the
      # exact enabled code. Must run before valid_language?, which doesn't
      # recognize lowercase dialect forms and would shift them into the
      # group position.
      normalized = normalize_enabled_dialect(language_param) ->
        {normalized, params}

      # Known/predefined language - use as-is
      valid_language?(language_param) ->
        {language_param, params}

      # Unknown language code but content exists for it in this group
      # This handles content in unknown language codes like "af", "test", etc.
      group_slug && has_content_for_language?(group_slug, language_param, viewer) ->
        {language_param, params}

      # Not a language - shift parameters (group slug in language position)
      true ->
        {get_default_language(), shift_language_to_group(language_param, params)}
    end
  end

  defp normalize_enabled_dialect(param) when is_binary(param) do
    if String.contains?(param, "-") do
      down = String.downcase(param)
      Enum.find(get_enabled_languages(), &(String.downcase(&1) == down))
    end
  end

  defp normalize_enabled_dialect(_), do: nil

  defp shift_language_to_group(language_param, %{"group" => first_segment, "path" => rest})
       when is_list(rest) do
    %{"group" => language_param, "path" => [first_segment | rest]}
  end

  defp shift_language_to_group(language_param, %{"group" => first_segment}) do
    %{"group" => language_param, "path" => [first_segment]}
  end

  defp shift_language_to_group(language_param, _params) do
    %{"group" => language_param}
  end

  @doc """
  Detects if the :group route param is actually a language code by checking if content exists.

  Returns {:language_detected, language, adjusted_params} or :not_a_language
  """
  @spec detect_language_in_group_param(map(), Viewer.t() | nil) ::
          {:language_detected, String.t(), map()} | :not_a_language
  def detect_language_in_group_param(params, viewer \\ nil)

  def detect_language_in_group_param(
        %{"group" => potential_lang, "path" => [_ | _] = path} = _params,
        viewer
      )
      when is_binary(potential_lang) do
    [actual_group | rest_path] = path

    group_exists = group_exists?(actual_group)
    has_content = has_content_for_language?(actual_group, potential_lang, viewer)

    # Check if there's a group with slug matching actual_group
    # AND if there's content for potential_lang in that group
    if group_exists and has_content do
      adjusted_params = %{"group" => actual_group, "path" => rest_path}
      {:language_detected, potential_lang, adjusted_params}
    else
      :not_a_language
    end
  end

  def detect_language_in_group_param(_params, _viewer), do: :not_a_language

  # ============================================================================
  # Language Validation
  # ============================================================================

  @doc """
  Validates if a code represents a valid language.
  """
  @spec valid_language?(term()) :: boolean()
  def valid_language?(code) when is_binary(code) do
    # Check if it's a language code pattern (enabled, disabled, or even unknown)
    # This allows access to legacy content in disabled languages
    cond do
      # Enabled language - definitely valid
      Languages.language_enabled?(code) ->
        true

      # Base code that maps to an enabled dialect
      base_code?(code) ->
        dialect = DialectMapper.base_to_dialect(code)

        if Languages.language_enabled?(dialect) do
          true
        else
          # Even if disabled, it's still a valid language code pattern
          # Check if it's a known language
          Languages.get_predefined_language(dialect) != nil
        end

      # Known but disabled language (full dialect like "fr-FR")
      Languages.get_predefined_language(code) != nil ->
        true

      # Check if it looks like a language code pattern (XX or XX-XX format)
      # This allows access to unknown language codes like legacy imports
      looks_like_language_code?(code) ->
        true

      true ->
        false
    end
  rescue
    # Languages may not be loaded / configured in this host — return
    # `false` (not a valid language) rather than crashing the request.
    # Other exception classes propagate so genuine bugs aren't masked.
    UndefinedFunctionError -> false
    ArgumentError -> false
  end

  def valid_language?(_), do: false

  @doc """
  Checks if a string looks like a language code pattern.
  Matches: 2-letter codes (en, fr), or dialect codes (en-US, pt-BR)
  """
  @spec looks_like_language_code?(String.t()) :: boolean()
  def looks_like_language_code?(code) when is_binary(code) do
    # 2-3 letter base code or dialect code pattern (xx-XX, xxx-XXXX)
    String.match?(code, ~r/^[a-z]{2,3}(-[A-Za-z]{2,4})?$/i)
  end

  # ============================================================================
  # Language Resolution
  # ============================================================================

  @doc """
  Resolves a language code to an actual content language.
  Handles base codes by finding a matching dialect in available languages.
  """
  @spec resolve_language_for_post(String.t(), [String.t()]) :: String.t()
  def resolve_language_for_post(language, available_languages) do
    ci_exact =
      Enum.find(available_languages, fn code ->
        String.downcase(code) == String.downcase(language)
      end)

    cond do
      # Direct match - language exactly matches an available language
      language in available_languages ->
        language

      # Case-insensitive exact — lowercase sibling-dialect URL codes
      # ("en-gb") must resolve to the stored row ("en-GB"), never fall
      # through to a base match that picks the OTHER sibling.
      ci_exact != nil ->
        ci_exact

      # Base code - try to find a dialect that matches
      base_code?(language) ->
        find_dialect_for_base_in_languages(language, available_languages) ||
          DialectMapper.base_to_dialect(language)

      # Full dialect code not found - try base code match as fallback
      true ->
        base = DialectMapper.extract_base(language)
        find_dialect_for_base_in_languages(base, available_languages) || language
    end
  end

  @doc """
  Find a dialect in a list of languages that matches the given base code.
  """
  @spec find_dialect_for_base_in_languages(String.t(), [String.t()]) :: String.t() | nil
  def find_dialect_for_base_in_languages(base_code, languages),
    do: find_dialect_for_base(base_code, languages)

  # ============================================================================
  # Canonical URL Language
  # ============================================================================

  @doc """
  Gets the canonical URL language code for a given language.
  If multiple dialects of the same base language are enabled, returns the full dialect.
  Otherwise returns the base code for cleaner URLs.
  """
  @spec get_canonical_url_language(String.t()) :: String.t()
  def get_canonical_url_language(language) do
    enabled_languages = get_enabled_languages()

    # Resolve base code to a specific dialect if needed
    resolved_language =
      if base_code?(language) do
        # Find the matching dialect in enabled languages
        find_dialect_for_base(language, enabled_languages) || language
      else
        language
      end

    # Now determine if we should use base or full dialect code
    Publishing.get_display_code(resolved_language, enabled_languages)
  end

  @doc """
  Gets the canonical URL language code for a post's language.
  This uses the actual content language (e.g., "en-US") to determine the canonical URL code.
  """
  @spec get_canonical_url_language_for_post(String.t()) :: String.t()
  def get_canonical_url_language_for_post(post_language) do
    enabled_languages = get_enabled_languages()
    Publishing.get_display_code(post_language, enabled_languages)
  end

  @doc """
  Returns true when the canonical 301 would land on the request itself.

  The redirect merges the request's query string onto the canonical URL
  (`Controller.with_query_string/2`: the target's keys win, the request's
  extra keys ride along), so the request already IS the target when the
  paths agree and every key the canonical names is present with the
  canonical's value. Comparing the raw strings sent every `?utm_source=`
  request on a prefixless dialect primary back to itself, forever: the
  request carried a query, the canonical none, and the 301 re-added it.
  """
  @spec request_matches_canonical_url?(Plug.Conn.t(), String.t()) :: boolean()
  def request_matches_canonical_url?(conn, canonical_url) do
    %URI{path: canonical_path, query: canonical_query} = URI.parse(canonical_url)
    request_query = decode_query(conn.query_string)

    # Compared decoded: the browser sends `/blog/tag/%C3%A4ri` for the canonical
    # `/blog/tag/äri` the builders produce, and a raw comparison 301'd it onto
    # itself forever.
    decode_path(conn.request_path) == decode_path(canonical_path) and
      Enum.all?(decode_query(canonical_query), fn {key, value} ->
        Map.get(request_query, key) == value
      end)
  end

  defp decode_path(path) when is_binary(path) do
    URI.decode(path)
  rescue
    ArgumentError -> path
  end

  defp decode_path(_), do: nil

  defp decode_query(query) when is_binary(query) and query != "", do: URI.decode_query(query)
  defp decode_query(_), do: %{}

  @doc """
  Whether a request must 301 onto `canonical_url` — the one rule for post,
  listing, term-archive and feed URLs.

  Four shapes are non-canonical: the request came in under the kit prefix
  while the public pages live under `:public_url_prefix` (`RouterDispatch`
  marks it), the language resolved to another code
  (`/en-US/…` when one English dialect is enabled and the display code is
  `en`), the prefix is redundant for a prefixless default, or the URL's
  language SEGMENT is not the display segment while the language itself is
  already canonical (`/en-US/…` when `en-US` owns `/en/` beside `en-GB`).
  None of them redirects when the request already IS the canonical URL
  (`request_matches_canonical_url?/2`), which is what keeps `?utm=` requests
  and the canonical URLs themselves from looping.
  """
  @spec canonical_redirect?(Plug.Conn.t(), String.t(), String.t(), String.t()) :: boolean()
  def canonical_redirect?(conn, language, canonical_language, canonical_url) do
    (conn.private[:phoenix_kit_publishing_non_public_prefix] == true or
       canonical_language != language or
       prefixed_default_language_request?(conn, canonical_language) or
       non_canonical_language_segment?(conn, language, canonical_language)) and
      not request_matches_canonical_url?(conn, canonical_url)
  end

  # The URL's language segment, only when it IS one: after a language→group
  # shift `conn.params["language"]` still holds the group slug, so the
  # segment counts only when it names the language the request resolved to.
  # Case-insensitive on both sides — `/en-GB/…` is the sibling's own URL.
  defp non_canonical_language_segment?(conn, language, canonical_language)
       when is_binary(language) and is_binary(canonical_language) do
    case conn.params["language"] do
      segment when is_binary(segment) ->
        down = String.downcase(segment)

        down == String.downcase(language) and
          down != String.downcase(LanguageHelpers.public_url_segment(canonical_language))

      _ ->
        false
    end
  end

  defp non_canonical_language_segment?(_conn, _language, _canonical_language), do: false

  @doc """
  Returns true when the request is using an explicit prefix for the default language
  even though the default language should be prefixless.
  """
  @spec prefixed_default_language_request?(Plug.Conn.t(), String.t()) :: boolean()
  def prefixed_default_language_request?(conn, language) do
    Map.has_key?(conn.params, "language") and
      LanguageHelpers.default_language_no_prefix?() and
      denotes_default_language?(language)
  end

  # The prefix is redundant only when it denotes the DEFAULT language itself.
  # This used to compare BASE codes, which also claimed sibling dialects:
  # with en-US default and en-GB enabled too, /en-GB/... read as "redundantly
  # prefixed default", 301'd to the unprefixed URL, and the unprefixed route
  # then served en-US — a silent language switch. Resolve the prefix to a
  # dialect and compare the FULL code instead.
  defp denotes_default_language?(language) do
    resolved =
      if base_code?(language) do
        find_dialect_for_base(language, get_enabled_languages()) || language
      else
        language
      end

    resolved == LanguageHelpers.get_primary_language()
  end

  # ============================================================================
  # Helper Functions
  # ============================================================================

  @doc """
  Gets the list of enabled language codes.
  """
  @spec get_enabled_languages() :: [String.t()]
  def get_enabled_languages do
    Publishing.enabled_language_codes()
  rescue
    _ -> ["en"]
  end

  @doc """
  Checks if a code is a base language code (2-3 letters, no dialect suffix).
  """
  @spec base_code?(term()) :: boolean()
  def base_code?(code) when is_binary(code) do
    LanguageHelpers.base_language_code?(code)
  end

  def base_code?(_), do: false

  @doc """
  Find a dialect in enabled languages that matches the given base code.

  Primary-then-declaration tie-break: when multiple candidates match the
  base, prefers `LanguageHelpers.get_primary_language/0`, then the first in
  `enabled_languages` declaration order — the SAME rule the post read path
  (`Posts.resolve_language_to_dialect/1`) applies. The two layers used to
  disagree (this one was first-match only), so `/en/blog` could list one
  dialect's titles while clicking a card served the other dialect's body
  whenever the primary wasn't first in declaration order.
  """
  @spec find_dialect_for_base(String.t(), [String.t()]) :: String.t() | nil
  def find_dialect_for_base(base_code, enabled_languages) do
    LanguageHelpers.resolve_dialect_for_base(base_code, enabled_languages,
      prefer: LanguageHelpers.get_primary_language()
    )
  end

  @doc """
  Gets the default language.
  """
  @spec get_default_language() :: String.t()
  def get_default_language do
    case Publishing.get_primary_language() do
      code when is_binary(code) and code != "" ->
        code

      _ ->
        case Languages.get_default_language() do
          %{"code" => code} -> code
          _ -> "en"
        end
    end
  end

  @doc """
  The name to show for a language (`LanguageHelpers.display_name/2`; options
  as there), or the code upcased when no language has it.
  """
  @spec get_language_name(String.t(), keyword()) :: String.t()
  def get_language_name(code, opts \\ []) do
    LanguageHelpers.display_name(code, opts) || String.upcase(code)
  end

  @doc """
  The name a language calls itself, for a reader's language switcher
  (`LanguageHelpers.native_display_name/2`; options as there), or the code
  upcased when no language has it.
  """
  @spec get_native_language_name(String.t(), keyword()) :: String.t()
  def get_native_language_name(code, opts \\ []) do
    LanguageHelpers.native_display_name(code, opts) || String.upcase(code)
  end

  @doc """
  Gets a language's flag emoji.
  """
  @spec get_language_flag(String.t()) :: String.t()
  def get_language_flag(code) do
    case Languages.get_predefined_language(code) do
      %{flag: flag} -> flag
      _ -> "🌐"
    end
  end

  # ============================================================================
  # Content Checks
  # ============================================================================

  @doc """
  Check if any post in the group has content for the given language.
  Uses listing cache when available for fast lookups.
  """
  @spec has_content_for_language?(String.t(), String.t(), Viewer.t() | nil) :: boolean()
  def has_content_for_language?(group_slug, language, viewer \\ nil) do
    # Try cache first for fast lookup
    posts =
      case ListingCache.read(group_slug) do
        {:ok, posts} ->
          posts

        {:error, _} ->
          # Cache miss — fall back to the SAME source the cache is built from
          # (active/published version), not list_posts/2 (latest, incl. drafts).
          # This keeps "does this public group serve content for <language>?"
          # answering on published content whether the cache is warm or not.
          DBStorage.list_posts_for_listing(group_slug)
      end

    # Only posts this reader may open count: a language only a protected
    # post has must not turn the URL segment into a language for everyone
    # (the answer would differ from an unknown segment's, and so name it).
    posts
    |> PostAccess.openable_entries(viewer)
    |> Enum.any?(fn post -> language in (post.available_languages || []) end)
  rescue
    _ -> false
  end

  defp group_exists?(group_slug) do
    target = to_string(group_slug)
    Enum.any?(Publishing.list_groups(), &group_slug_matches?(&1, target))
  end

  defp group_slug_matches?(%{"slug" => slug}, target) when is_binary(slug) do
    String.downcase(slug) == String.downcase(target)
  end

  defp group_slug_matches?(_, _), do: false
end
