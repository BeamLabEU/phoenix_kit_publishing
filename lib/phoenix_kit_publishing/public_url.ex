defmodule PhoenixKit.Modules.Publishing.PublicUrl do
  @moduledoc """
  The public address the admin links to for a post or a group listing: the
  editor's "Public URL" line and View Public button, the access panel's
  links, the group list's Public buttons and each post row's address.

  Every admin "view public" link goes through `post_url/4` and `group_url/2`
  (`Publishing.public_post_url/4`, `Publishing.public_group_url/2`). Which
  address they answer:

    1. The host's hook, when `config :phoenix_kit_publishing, :public_url,
       MyApp.PublishingUrls` names a module implementing this behaviour. Its
       answer is used as is: an absolute URL (`"https://example.com/a/b"`)
       or a path (`"/a/b"`, which the admin prefixes with the site's own
       scheme and host). `nil` means "no public page": the admin shows no
       link. The hook wins over `publishing_public_enabled`, so a host that
       turned Publishing's public pages off and renders posts itself at its
       own URLs points the admin at those.
    2. Otherwise Publishing's own public path (`Web.HTML.build_post_url/4`,
       `Web.HTML.group_listing_path/2`) while `publishing_public_enabled` is
       on, the default. A group whose slug is one of core's own route
       segments (`Groups.core_route_segment?/1`) is not served there, so it
       and its posts answer `nil`.
    3. Otherwise `nil`: public pages are off and nothing else serves the
       post, so the admin shows no link rather than one that 404s.

  The public pages themselves (canonical links, feeds, sitemaps, redirects)
  never read the hook: it only steers the admin's links.

      defmodule MyApp.PublishingUrls do
        @behaviour PhoenixKit.Modules.Publishing.PublicUrl

        @impl true
        def post_url(%{url_slug: slug}, _language, "choirmasters"), do: "/choirmasters/\#{slug}/"
        def post_url(_post, _language, _group_slug), do: nil

        @impl true
        def group_url("choirmasters", _language), do: "/choirmasters/"
        def group_url(_group_slug, _language), do: nil
      end

  The post map is the admin's post (`:uuid`, `:slug`, `:mode`, `:group`,
  `:metadata`, `:language_slugs`, …) with `:url_slug` set to the slug its
  public address uses in that language (`Web.HTML.post_url_slug/2`): the
  stored per-language URL slug, else the post's slug, never one made from
  the title. `language` is the language the admin shows the link for (the
  editor's language, the site's primary in the lists); it may be `nil`.

  A hook that raises or answers something other than a string or `nil` is
  logged and treated as `nil`. Secret links and "preview as anonymous" in
  the access panel append their query parameter to the post's address, so a
  host page that does not honour them should answer `nil` for protected
  posts or leave them unused.
  """

  require Logger

  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML
  alias PhoenixKit.Settings

  @app :phoenix_kit_publishing

  @doc "The public address of `post` in `language`, in `group_slug`; `nil` for none."
  @callback post_url(post :: map(), language :: String.t() | nil, group_slug :: String.t()) ::
              String.t() | nil

  @doc "The public address of the group's listing in `language`; `nil` for none."
  @callback group_url(group_slug :: String.t(), language :: String.t() | nil) ::
              String.t() | nil

  @typedoc """
  Where admin links point: the host's hook module, Publishing's own public
  pages, or nowhere. `mode/0` reads it once, so a list can pass it to every
  row (`mode:` option).
  """
  @type mode :: {:hook, module()} | :own | :none

  @doc """
  The current source of admin public links. A configured hook that is not a
  loaded module exporting both callbacks is ignored with a warning.
  """
  @spec mode() :: mode()
  def mode do
    case hook() do
      nil -> if public_enabled?(), do: :own, else: :none
      module -> {:hook, module}
    end
  end

  @doc "The configured hook module, or `nil`."
  @spec hook() :: module() | nil
  def hook do
    case Application.get_env(@app, :public_url) do
      nil ->
        nil

      module when is_atom(module) ->
        if hook_module?(module), do: module, else: bad_hook(module)

      other ->
        warn_once({:bad_hook, other}, fn ->
          "[Publishing] :public_url must be a module, got #{inspect(other)}; ignored"
        end)

        nil
    end
  end

  defp hook_module?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :post_url, 3) and
      function_exported?(module, :group_url, 2)
  end

  defp bad_hook(module) do
    warn_once({:bad_hook, module}, fn ->
      "[Publishing] :public_url #{inspect(module)} does not implement " <>
        "post_url/3 and group_url/2; ignored"
    end)

    nil
  end

  @doc "Whether Publishing serves its own public pages (`publishing_public_enabled`)."
  @spec public_enabled?() :: boolean()
  def public_enabled?, do: Settings.get_boolean_setting("publishing_public_enabled", true)

  @doc """
  The public address of a post, or `nil` when it has none (see the module
  doc). Options: `:date_counts` (timestamp-mode disambiguation, as for
  `Web.HTML.build_post_url/4`) and `:mode` (a `mode/0` read once by the
  caller).
  """
  @spec post_url(String.t(), map(), String.t() | nil, keyword()) :: String.t() | nil
  def post_url(group_slug, post, language, opts \\ []) do
    case Keyword.get_lazy(opts, :mode, &mode/0) do
      :none ->
        nil

      :own ->
        if served?(group_slug),
          do: PublishingHTML.build_post_url(group_slug, post, language, opts[:date_counts])

      {:hook, module} ->
        post = Map.put(post, :url_slug, PublishingHTML.post_url_slug(post, language))
        call_hook(module, :post_url, [post, language, group_slug])
    end
  end

  @doc "The public address of a group's listing, or `nil` (see the module doc). Option `:mode`."
  @spec group_url(String.t(), String.t() | nil, keyword()) :: String.t() | nil
  def group_url(group_slug, language, opts \\ []) do
    case Keyword.get_lazy(opts, :mode, &mode/0) do
      :none ->
        nil

      :own ->
        if served?(group_slug), do: PublishingHTML.group_listing_path(language, group_slug)

      {:hook, module} ->
        call_hook(module, :group_url, [group_slug, language])
    end
  end

  @doc """
  Whether the group's slug is what keeps it off the site: Publishing serves
  its own public pages and the slug is one of core's route segments. The admin
  then says to change the slug. `false` with a host hook (the host shows the
  group at its own address) and while public pages are off (another slug would
  publish nothing). Option `:mode`, as for `group_url/3`.
  """
  @spec blocked_by_slug?(String.t(), keyword()) :: boolean()
  def blocked_by_slug?(group_slug, opts \\ []),
    do: not served?(group_slug) and Keyword.get_lazy(opts, :mode, &mode/0) == :own

  # `RouterDispatch` leaves core's own segments to core, so a link there
  # would open core's page (or a 404), not the group.
  defp served?(group_slug), do: not Groups.core_route_segment?(group_slug)

  @doc """
  `url` ready for an `href` on the admin page: a path (`/…`) gets the site's
  `endpoint_url` in front, an absolute URL (or a protocol-relative `//…`)
  stays as it is, `nil` stays `nil`.
  """
  @spec absolute(String.t() | nil, String.t() | nil) :: String.t() | nil
  def absolute(nil, _endpoint_url), do: nil
  def absolute("//" <> _ = url, _endpoint_url), do: url
  def absolute("/" <> _ = path, endpoint_url), do: (endpoint_url || "") <> path
  def absolute(url, _endpoint_url), do: url

  defp call_hook(module, fun, args) do
    case apply(module, fun, args) do
      url when is_binary(url) and url != "" ->
        url

      nil ->
        nil

      "" ->
        nil

      other ->
        Logger.warning(
          "[Publishing] #{inspect(module)}.#{fun} answered #{inspect(other)}; " <>
            "expected a URL string or nil"
        )

        nil
    end
  rescue
    error ->
      Logger.warning(
        "[Publishing] #{inspect(module)}.#{fun} raised: " <> Exception.message(error)
      )

      nil
  catch
    kind, _reason ->
      Logger.warning("[Publishing] #{inspect(module)}.#{fun} failed (#{kind})")
      nil
  end

  defp warn_once(key, message_fun) do
    key = {__MODULE__, key}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)
      Logger.warning(message_fun.())
    end
  end
end
