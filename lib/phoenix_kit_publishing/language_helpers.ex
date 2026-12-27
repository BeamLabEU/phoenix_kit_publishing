defmodule PhoenixKit.Modules.Publishing.LanguageHelpers do
  @moduledoc """
  Pure language utility functions for the Publishing module.

  Provides language detection, display ordering, language info lookup,
  and primary language management.
  """

  alias PhoenixKit.Modules.Languages
  alias PhoenixKit.Modules.Languages.DialectMapper
  alias PhoenixKit.Settings

  @doc """
  Returns all enabled language codes for multi-language support.
  Falls back to content language if Languages module is disabled.
  """
  @spec enabled_language_codes() :: [String.t()]
  def enabled_language_codes do
    if Languages.enabled?() do
      Languages.get_enabled_language_codes()
      |> normalize_enabled_language_codes()
    else
      [Settings.get_content_language()]
    end
  end

  @doc """
  Returns the primary/canonical language for versioning.
  Uses Settings.get_content_language().
  """
  @spec get_primary_language() :: String.t()
  def get_primary_language do
    Settings.get_content_language()
  end

  @doc """
  Returns the primary language code as it should appear in public URLs.

  Content rows keep using the full configured language code (for example
  `"en-GB"`), but public routes use the base code (`"en"`).
  """
  @spec get_primary_language_base() :: String.t()
  def get_primary_language_base do
    get_primary_language()
    |> url_language_code()
  end

  @doc """
  Normalizes a content language code for use in public URLs.
  """
  @spec url_language_code(String.t() | nil) :: String.t() | nil
  def url_language_code(nil), do: nil

  def url_language_code(language_code) when is_binary(language_code) do
    DialectMapper.extract_base(language_code)
  end

  @doc """
  Returns true when public URLs should omit the prefix for the default
  language. Delegates to the site-wide
  `PhoenixKit.Modules.Languages.default_language_no_prefix?/0` setting,
  which lives on the core Languages admin page
  (`/admin/settings/languages`) and is honored by every URL generator
  in the workspace (core `Routes.path/1`/`admin_path/2`, the sitemap,
  publishing's HTML builders, and the publishing canonical-redirect
  controller).
  """
  @spec default_language_no_prefix?() :: boolean()
  def default_language_no_prefix? do
    Languages.default_language_no_prefix?()
  end

  @doc """
  Returns true when public URLs should include a language prefix.

  Prefixes are omitted when:
  - the site is effectively single-language, or
  - the caller requested the default language and the site-wide
    `default_language_no_prefix` setting (on the Languages admin
    page) is enabled.
  """
  @spec use_language_prefix?(String.t() | nil) :: boolean()
  def use_language_prefix?(language_code) do
    not single_language_mode?() and
      not (default_language_no_prefix?() and denotes_primary_language?(language_code))
  end

  # Only the PRIMARY language itself may go prefixless. The old base-code
  # comparison also matched the primary's sibling dialects (en-GB when the
  # default is en-US), which would emit the sibling's URLs at the primary's
  # prefixless path and serve the primary's content there instead.
  defp denotes_primary_language?(nil), do: true

  defp denotes_primary_language?(code) when is_binary(code) do
    primary = get_primary_language()
    down = String.downcase(code)

    String.downcase(primary) == down or
      (base_language_code?(code) and DialectMapper.extract_base(primary) == down)
  end

  @doc """
  The path segment a language uses in public URLs.

  Single-dialect bases keep the historical base-code segment (`"en"`), and
  so does the base's OWNER dialect when several are enabled — the owner is
  the primary-preferred, then first-declared dialect (the same tie-break
  every resolver uses), so existing primary URLs never change when a
  sibling dialect is enabled. A NON-owner sibling gets its full code,
  lowercased (`"en-gb"`): the only URL shape that can address it at all.
  Accepts base codes, stored-case full codes, or lowercase URL codes;
  unknown/disabled codes degrade to the base segment.
  """
  @spec public_url_segment(String.t() | nil) :: String.t()
  def public_url_segment(nil), do: get_primary_language_base()

  def public_url_segment(language) when is_binary(language) do
    base = DialectMapper.extract_base(language)
    enabled = enabled_language_codes()
    siblings = Enum.filter(enabled, &(DialectMapper.extract_base(&1) == base))

    case siblings do
      [_, _ | _] ->
        owner = resolve_dialect_for_base(base, enabled, prefer: get_primary_language())
        down = String.downcase(language)
        resolved = Enum.find(siblings, owner, &(String.downcase(&1) == down))

        if resolved == owner, do: base, else: String.downcase(resolved)

      _ ->
        base
    end
  end

  @doc """
  Gets language details (name, flag) for a given language code.

  Searches in order:
  1. Predefined languages (BeamLabCountries) - for full locale details
  2. User-configured languages - for custom/less common languages
  """
  @spec get_language_info(String.t()) ::
          %{code: String.t(), name: String.t(), flag: String.t()} | nil
  def get_language_info(language_code) do
    find_in_predefined_languages(language_code) ||
      find_in_configured_languages(language_code)
  end

  @doc """
  The name to show a person for a language, by core's rule
  (`PhoenixKit.Modules.Languages.display_name/2`): `"English"` while `en-US`
  is the only enabled English, `"English (United States)"` once `en-GB` is
  enabled too, or always with core's `languages_always_show_region` setting on.
  Every place Publishing shows a language's name goes through this; codes,
  URLs, `hreflang` and stored values never do.

  `lang_or_code` is a code (looked up with `get_language_info/1`) or a map
  that function returns. A code nothing knows returns `nil`, so each caller
  keeps its own fallback (the code, upcased or not).

  Options are core's: `:alongside` (the other languages of the same list; a
  language not enabled, such as a translation in a disabled language, counts
  its own variant, so `en-GB` beside an enabled `en-US` keeps both regions),
  `:native` and `:always_show_region`.

  With core's naming switched off (`core_display_name?/0`) every language
  keeps its full name.
  """
  @spec display_name(String.t() | map() | nil, keyword()) :: String.t() | nil
  def display_name(lang_or_code, opts \\ [])

  def display_name(nil, _opts), do: nil

  def display_name(code, opts) when is_binary(code) do
    case get_language_info(code) do
      nil -> nil
      info -> display_name(info, opts)
    end
  end

  def display_name(%{} = info, opts) do
    full = Map.get(info, :name) || Map.get(info, :code)

    if core_display_name?() do
      core_display_name(info, opts) || full
    else
      full
    end
  end

  @doc """
  The name a language calls itself (`"Eesti"`, `"Русский"`), by the same
  rule as `display_name/2` (core's
  `PhoenixKit.Modules.Languages.native_display_name/2`, core 3.12+, below
  this module's floor): what a reader's language switcher shows, on the public
  pages, in the translations handed to the host layout and in the admin
  Preview, which shows the public page. Other admin pages keep
  `display_name/2`. A language with no known native name gets its English
  one; with core's naming switched off, the native name without the region
  rule.
  """
  @spec native_display_name(String.t() | map() | nil, keyword()) :: String.t() | nil
  def native_display_name(lang_or_code, opts \\ []) do
    if core_display_name?() do
      display_name(lang_or_code, Keyword.put(opts, :native, true))
    else
      case lang_or_code do
        code when is_binary(code) -> code |> get_language_info() |> native_or_full()
        info -> native_or_full(info)
      end
    end
  end

  defp native_or_full(nil), do: nil

  defp native_or_full(%{} = info),
    do: Map.get(info, :native) || Map.get(info, :name) || Map.get(info, :code)

  @doc """
  Whether core names the languages
  (`PhoenixKit.Modules.Languages.display_name/2`, core 3.12+, below this
  module's floor). `config :phoenix_kit_publishing, :core_language_display_name, false`
  turns it off, and `display_name/2` then keeps every language's full name.
  """
  @spec core_display_name?() :: boolean()
  def core_display_name? do
    Application.get_env(:phoenix_kit_publishing, :core_language_display_name, true) and
      Code.ensure_loaded?(Languages) and function_exported?(Languages, :display_name, 2)
  end

  # Never named at compile time: an older core has no such function.
  # credo:disable-for-next-line Credo.Check.Refactor.Apply
  defp core_display_name(info, opts), do: apply(Languages, :display_name, [info, opts])

  @doc """
  Checks if a language code is enabled, considering base code matching.

  Handles cases where:
  - The code is `en` and enabled languages has `"en-US"` -> matches
  - The code is `en-US` and enabled languages has `"en"` -> matches
  """
  @spec language_enabled?(String.t(), [String.t()]) :: boolean()
  def language_enabled?(language_code, enabled_languages) do
    if language_code in enabled_languages do
      true
    else
      base_code = DialectMapper.extract_base(language_code)

      Enum.any?(enabled_languages, fn enabled_lang ->
        enabled_lang == language_code or
          DialectMapper.extract_base(enabled_lang) == base_code
      end)
    end
  end

  @doc """
  Determines the display code for a language based on whether multiple dialects
  of the same base language are enabled.

  If only one dialect of a base language is enabled (e.g., just "en-US"),
  returns the base code ("en") for cleaner display.

  If multiple dialects are enabled (e.g., "en-US" and "en-GB"),
  returns the full dialect code ("en-US") to distinguish them.
  """
  @spec get_display_code(String.t(), [String.t()]) :: String.t()
  def get_display_code(language_code, enabled_languages) do
    base_code = DialectMapper.extract_base(language_code)

    dialects_count =
      Enum.count(enabled_languages, fn lang ->
        DialectMapper.extract_base(lang) == base_code
      end)

    if dialects_count > 1 do
      language_code
    else
      base_code
    end
  end

  @doc """
  Orders languages for display in the language switcher.

  Order: primary language first, then languages with translations (sorted),
  then languages without translations (sorted).
  """
  @spec order_languages_for_display([String.t()], [String.t()], String.t() | nil) :: [String.t()]
  def order_languages_for_display(available_languages, enabled_languages, primary_language \\ nil) do
    primary_lang = primary_language || get_primary_language()

    langs_with_content =
      available_languages
      |> Enum.reject(&(&1 == primary_lang))
      |> Enum.sort()

    langs_without_content =
      enabled_languages
      |> Enum.reject(&(&1 in available_languages or &1 == primary_lang))
      |> Enum.sort()

    [primary_lang] ++ langs_with_content ++ langs_without_content
  end

  @doc """
  Checks if a language code is reserved (cannot be used as a slug).
  """
  @spec reserved_language_code?(String.t()) :: boolean()
  def reserved_language_code?(slug) do
    # Languages context may not be loaded / configured in this host. Catch
    # only the dispatch failures we expect from that case; let any other
    # exception (DB, programmer error) propagate so it isn't silenced.
    language_codes =
      try do
        Languages.get_language_codes()
      rescue
        UndefinedFunctionError -> []
        ArgumentError -> []
      end

    slug in language_codes
  end

  @doc """
  Returns true when the site should behave as single-language for public URLs.
  """
  @spec single_language_mode?() :: boolean()
  def single_language_mode? do
    not Languages.enabled?() or length(enabled_language_codes()) <= 1
  rescue
    # Same as `reserved_language_code?/1` — Languages may not be wired
    # up; any other exception class is a genuine failure and shouldn't
    # be silently coerced to `true`.
    UndefinedFunctionError -> true
    ArgumentError -> true
  end

  @doc """
  Removes base-only language codes when a dialect of the same base is also enabled.

  Publishing stores and routes against dialects when they exist. If both `"en"`
  and `"en-US"` are enabled in the broader Languages config, Publishing should
  treat the bare base code as legacy compatibility data, not as a separate
  translation target.
  """
  @spec normalize_enabled_language_codes([String.t()]) :: [String.t()]
  def normalize_enabled_language_codes(language_codes) when is_list(language_codes) do
    language_codes
    |> Enum.reject(fn language_code ->
      base_language_code?(language_code) and
        Enum.any?(language_codes, fn other_language ->
          other_language != language_code and
            DialectMapper.extract_base(other_language) == language_code
        end)
    end)
  end

  def normalize_enabled_language_codes(_), do: []

  @doc """
  Returns true for bare base language codes like `"en"` or `"de"`.
  """
  @spec base_language_code?(String.t() | any()) :: boolean()
  def base_language_code?(language_code) when is_binary(language_code) do
    String.length(language_code) in [2, 3] and not String.contains?(language_code, "-")
  end

  def base_language_code?(_), do: false

  # ===========================================================================
  # Private Helpers
  # ===========================================================================

  defp find_in_predefined_languages(language_code) do
    case Languages.get_available_language_by_code(language_code) do
      nil ->
        base_code = DialectMapper.extract_base(language_code)
        is_base_code = language_code == base_code and not String.contains?(language_code, "-")
        default_dialect = DialectMapper.base_to_dialect(base_code)

        resolve_predefined_by_base(base_code, default_dialect, is_base_code)

      exact_match ->
        exact_match
    end
  end

  defp resolve_predefined_by_base(base_code, default_dialect, is_base_code) do
    case Languages.get_available_language_by_code(default_dialect) do
      nil ->
        all_languages = Languages.get_available_languages()

        Enum.find(all_languages, fn lang -> DialectMapper.extract_base(lang.code) == base_code end)

      # A bare base code ("en") is named without the default dialect's
      # region, in English and in itself alike.
      default_match when is_base_code ->
        default_match
        |> Map.put(:name, extract_base_language_name(default_match.name))
        |> Map.put(:native, extract_base_language_name(Map.get(default_match, :native)))

      default_match ->
        default_match
    end
  end

  defp extract_base_language_name(name) when is_binary(name) do
    case String.split(name, " (", parts: 2) do
      [base_name, _region] -> base_name
      [base_name] -> base_name
    end
  end

  defp extract_base_language_name(name), do: name

  defp find_in_configured_languages(language_code) do
    configured_languages = Languages.get_languages()

    exact_match =
      Enum.find(configured_languages, fn lang -> lang.code == language_code end)

    result = exact_match || find_configured_by_base(configured_languages, language_code)

    if result do
      # `:native` is the configured name of the language in itself, for a
      # language core's predefined list does not know.
      %{
        code: result.code,
        name: result.name || result.code,
        native: Map.get(result, :native),
        flag: result.flag || ""
      }
    else
      nil
    end
  end

  defp find_configured_by_base(configured_languages, language_code) do
    base_code = DialectMapper.extract_base(language_code)
    default_dialect = DialectMapper.base_to_dialect(base_code)

    Enum.find(configured_languages, fn lang -> lang.code == default_dialect end) ||
      Enum.find(configured_languages, fn lang ->
        DialectMapper.extract_base(lang.code) == base_code
      end)
  end

  # ===========================================================================
  # Language Map Key Resolution
  # ===========================================================================

  @doc """
  Resolves a display language code to a key in a language map.

  Language maps (e.g., `language_titles`, `language_slugs`) use full dialect
  codes as keys (e.g., `"en-US"`), but the display/canonical language may be
  a base code (e.g., `"en"`) when only one dialect is enabled.

  Tries exact match first, then base-code matching with the same tie-break
  the read path uses: the primary language, then enabled dialects in
  declaration order, then any remaining key sorted. The map may carry
  legacy/disabled dialect rows (`"en-GB"` alongside enabled `"en-US"`), and
  the old first-base-match rule picked whichever key the map happened to
  enumerate first — so a listing card could show a disabled dialect's title
  and link its slug, which slug resolution (enabled-aware) then failed to
  find.
  """
  @spec resolve_language_key(String.t(), [String.t()]) :: String.t()
  def resolve_language_key(language, available_keys) do
    exact_ci =
      Enum.find(available_keys, fn key ->
        key == language or String.downcase(key) == String.downcase(language)
      end)

    if exact_ci do
      exact_ci
    else
      base = DialectMapper.extract_base(language)
      base_matches = Enum.filter(available_keys, &(DialectMapper.extract_base(&1) == base))

      primary = get_primary_language()
      enabled_match = Enum.find(enabled_language_codes(), &(&1 in base_matches))

      cond do
        base_matches == [] -> language
        primary in base_matches -> primary
        enabled_match != nil -> enabled_match
        true -> base_matches |> Enum.sort() |> List.first()
      end
    end
  end

  # ===========================================================================
  # Post Language Building
  # ===========================================================================

  @doc """
  Builds language data for a post's language switcher.
  Returns a list of language maps with status, enabled flag, known flag, and metadata.
  """
  @spec build_post_languages(map(), [String.t()], String.t() | nil) :: [map()]
  def build_post_languages(post, enabled_languages, primary_language \\ nil) do
    primary_lang =
      primary_language || get_primary_language()

    all_languages =
      order_languages_for_display(
        post.available_languages || [],
        enabled_languages,
        primary_lang
      )

    all_languages
    |> Enum.map(&build_language_entry(&1, post, enabled_languages, primary_lang, all_languages))
    |> Enum.filter(fn lang -> lang.exists || lang.enabled end)
  end

  @doc """
  Finds a language in `candidates` whose dialect base matches `base_code`.

  Consolidates three near-identical helpers that used to live in
  `Posts`, `Web.Controller.Language`, and `StaleFixer` — each
  reimplementing the same "find a dialect for this base code" logic
  with slightly different tie-breaks and exclusion rules.

  ## Options

    * `:prefer` — when multiple candidates match the base, prefer this
      specific code if it's among the matches. Useful for primary-language
      preference; pass `LanguageHelpers.get_primary_language()` to get
      the historical "primary wins" tie-break. **Note**: this option is
      explicit (not an implicit DB call inside the function) so callers
      decide when to incur the cached lookup.

    * `:exclude` — code or list of codes to drop from the candidate set
      before matching. Used by stale-language self-healing to require
      a TRUE dialect (e.g. exclude `"en"` when searching for base `"en"`
      so the result is always something like `"en-US"`).

  Returns the chosen language code, or `nil` when no candidate matches.

  ## Examples

      iex> LanguageHelpers.resolve_dialect_for_base("en", ["en-US", "fr-FR"])
      "en-US"

      iex> LanguageHelpers.resolve_dialect_for_base("en", ["en", "en-US"], prefer: "en-US")
      "en-US"

      iex> LanguageHelpers.resolve_dialect_for_base("en", ["en", "en-US"], exclude: "en")
      "en-US"

      iex> LanguageHelpers.resolve_dialect_for_base("xx", ["en", "fr"])
      nil
  """
  @spec resolve_dialect_for_base(String.t(), [String.t()], keyword()) :: String.t() | nil
  def resolve_dialect_for_base(base_code, candidates, opts \\ []) when is_binary(base_code) do
    prefer = Keyword.get(opts, :prefer)
    exclude = opts |> Keyword.get(:exclude, []) |> List.wrap()
    base_lower = String.downcase(base_code)

    matches =
      candidates
      |> Enum.filter(&(DialectMapper.extract_base(&1) == base_lower))
      |> Enum.reject(&(&1 in exclude))

    cond do
      matches == [] -> nil
      prefer != nil and prefer in matches -> prefer
      true -> List.first(matches)
    end
  end

  @doc """
  Builds a single language entry map for a post. `alongside` is the rest of
  the line the entry is shown in, for its name (`display_name/2`).
  """
  @spec build_language_entry(String.t(), map(), [String.t()], String.t() | nil, [String.t()]) ::
          map()
  def build_language_entry(lang_code, post, enabled_languages, primary_lang, alongside \\ []) do
    lang_info = get_language_info(lang_code)
    available = post.available_languages || []
    content_exists = lang_code in available
    post_status = post[:metadata] && post.metadata.status

    # Per-language accuracy beats the post-level status: a live post with a
    # newer draft revision classifies "published" post-level (the effective
    # rule), but a language that exists ONLY in the draft is not public yet —
    # its pill must say draft, not inherit the post's published. The
    # language_statuses map already carries the version-accurate value with
    # the published overlay merged; post_status is the fallback for DB-shaped
    # maps that lack it.
    lang_status = get_in(post, [:language_statuses, lang_code]) || post_status

    %{
      code: lang_code,
      display_code: get_display_code(lang_code, enabled_languages),
      name: display_name(lang_info, alongside: alongside) || lang_code,
      flag: if(lang_info, do: lang_info.flag, else: ""),
      status: if(content_exists, do: lang_status, else: nil),
      exists: content_exists,
      enabled: language_enabled?(lang_code, enabled_languages),
      known: lang_info != nil,
      # is_default is used for ordering only, not for special UI treatment
      is_default: lang_code == primary_lang,
      uuid: post[:uuid]
    }
  end
end
