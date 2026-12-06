defmodule PhoenixKit.Modules.Publishing.Web.CSP do
  @moduledoc """
  The host's Content-Security-Policy nonce for the inline `<script>` and `<style>` tags this
  module renders, and for the ones Leaf renders in the post editor, read from
  core's `PhoenixKitWeb.CSP`.

  A thin layer over core's module, kept so every template reads the nonce the
  same way: without a nonce on the page `nonce/1` is `nil` (HEEx renders no
  attribute) and `attr/1` is `""`, an empty nonce included.

      <style nonce={PhoenixKit.Modules.Publishing.Web.CSP.nonce(:style)}>
      "<style\#{PhoenixKit.Modules.Publishing.Web.CSP.attr(:style)}>…</style>"
      <.leaf_editor
        id="content-editor"
        script_nonce={PhoenixKit.Modules.Publishing.Web.CSP.nonce(:script) || ""}
        style_nonce={PhoenixKit.Modules.Publishing.Web.CSP.nonce(:style)}
      />

  A nested LiveView (`live_render/3`) is a process of its own: its parent
  passes the session through `nested_session/1`, and the child restores the
  nonce with core's `on_mount` (`use PhoenixKitWeb, :live_view` has it) or,
  for a view on bare `Phoenix.LiveView`, `on_mount(PhoenixKit.Modules.Publishing.Web.CSP)`.

  Inline event handlers (`onclick="…"`) cannot take a nonce: the module
  renders none. `test/phoenix_kit_publishing/web/csp_inline_tags_test.exs`
  enforces both rules.
  """

  alias PhoenixKitWeb.CSP, as: Core

  @type kind :: :script | :style

  @doc "The page's nonce for `kind`, or `nil` when the page has none."
  @spec nonce(kind) :: String.t() | nil
  def nonce(kind) when kind in [:script, :style], do: Core.nonce(kind)

  @doc ~S' nonce="…" (with the leading space) for a tag written as a string, or "".'
  @spec attr(kind) :: String.t()
  def attr(kind) when kind in [:script, :style] do
    case nonce(kind) do
      value when is_binary(value) and value != "" -> ~s( nonce="#{Plug.HTML.html_escape(value)}")
      _ -> ""
    end
  end

  @doc "The session of a nested LiveView with the page's nonces added."
  @spec nested_session(map) :: map
  def nested_session(session) when is_map(session), do: Core.nested_session(session)

  @doc "The `session:` of a live session of this module: the page's nonces."
  @spec live_session(Plug.Conn.t()) :: map
  def live_session(%Plug.Conn{} = conn), do: Core.live_session(conn)

  @doc false
  def on_mount(arg, params, session, socket), do: Core.on_mount(arg, params, session, socket)
end
