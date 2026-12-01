defmodule PhoenixKit.Modules.Publishing.Web.EditorCSPTest do
  # The post editor on a host with a nonce Content-Security-Policy: the inline
  # <style> and <script> Leaf renders carry the page's nonces, in the first
  # (dead) render and after the socket connects. Two different nonces, so each
  # is seen to reach its own tag. Not async: `csp_nonce_assign_key` is the
  # application environment.
  use PhoenixKitPublishing.LiveCase, async: false

  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts

  # Older Leaf versions use the script nonce on both tags.
  @compile {:no_warn_undefined, PhoenixKitWeb.CSP}
  @leaf_style_nonce? Enum.any?(
                       Leaf.__components__().leaf_editor.attrs,
                       &(&1.name == :style_nonce)
                     )

  setup do
    previous = Application.fetch_env(:phoenix_kit, :csp_nonce_assign_key)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:phoenix_kit, :csp_nonce_assign_key, value)
        :error -> Application.delete_env(:phoenix_kit, :csp_nonce_assign_key)
      end
    end)

    {:ok, group} =
      Groups.add_group("Editor CSP #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, post} = Posts.create_post(group["slug"], %{title: "CSP subject"})

    %{path: "/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit"}
  end

  # The nonces of Leaf's own inline tags, one tag of each.
  defp leaf_nonces(html) do
    for tag <- ["style", "script"], into: %{} do
      tags = html |> leaf() |> LazyHTML.query(tag)
      assert Enum.count(tags) == 1
      {tag, LazyHTML.attribute(tags, "nonce")}
    end
  end

  defp leaf(html) do
    html |> LazyHTML.from_document() |> LazyHTML.query("#content-editor[phx-hook='Leaf']")
  end

  describe "with the host's nonces" do
    if !Code.ensure_loaded?(PhoenixKitWeb.CSP) do
      @describetag skip: "the installed core has no PhoenixKitWeb.CSP"
    end

    @nonces %{
      "script" => ["script-n0nce"],
      "style" => [if(@leaf_style_nonce?, do: "style-n0nce", else: "script-n0nce")]
    }

    setup do
      Application.put_env(:phoenix_kit, :csp_nonce_assign_key, %{
        script: :script_nonce,
        style: :style_nonce
      })
    end

    # What the host's own plug does.
    defp with_nonces(conn) do
      conn
      |> Plug.Conn.assign(:script_nonce, "script-n0nce")
      |> Plug.Conn.assign(:style_nonce, "style-n0nce")
    end

    # The first render, which the browser gets as the document: core's plug
    # (`put_nonces/1`) has read the nonces for the request process.
    test "the editor in the first render carries them", %{conn: conn, path: path} do
      html =
        conn
        |> put_test_scope(fake_scope())
        |> with_nonces()
        |> PhoenixKitWeb.CSP.put_nonces()
        |> get(path)
        |> html_response(200)

      assert leaf_nonces(html) == @nonces
    end

    # The connected view is a process of its own: it has the nonces of the
    # session of core's live session, restored by the editor's `on_mount`
    # (`use PhoenixKitWeb, :live_view`). The test router adds neither.
    test "the editor of the connected view carries them", %{conn: conn, path: path} do
      session =
        conn
        |> with_nonces()
        |> PhoenixKitWeb.CSP.live_session()
        |> Map.put("phoenix_kit_test_scope", fake_scope())

      {:ok, view, _html} = conn |> Plug.Test.init_test_session(session) |> live(path)
      html = render(view)

      assert leaf_nonces(html) == @nonces
      editor = leaf(html)
      assert Enum.any?(LazyHTML.attribute(editor, "data-leaf-style")) == @leaf_style_nonce?
      assert Enum.empty?(LazyHTML.attribute(editor, "style")) == @leaf_style_nonce?
    end
  end

  test "without a nonce the editor renders as before", %{conn: conn, path: path} do
    Application.delete_env(:phoenix_kit, :csp_nonce_assign_key)

    {:ok, view, _html} = conn |> put_test_scope(fake_scope()) |> live(path)
    html = render(view)

    assert leaf_nonces(html) == %{"style" => [""], "script" => [""]}
    assert html |> leaf() |> LazyHTML.attribute("data-leaf-style") == []
    assert html |> leaf() |> LazyHTML.attribute("style") != []
  end
end
