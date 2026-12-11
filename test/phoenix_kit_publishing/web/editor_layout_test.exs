defmodule PhoenixKit.Modules.Publishing.Web.EditorLayoutTest do
  @moduledoc """
  The editor never grows past its column, whatever the body holds: a long
  unbroken word (a heading typed as one run of letters, a pasted URL) used
  to scroll the editor sideways. Pins the chain from the page down to
  Leaf: the `@container` block, the grid whose tracks are
  `minmax(0,…)`, the `min-w-0` column and the `[overflow-wrap:anywhere]`
  wrapper Leaf's surface inherits its wrapping from.
  """

  use PhoenixKitPublishing.LiveCase, async: false

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts

  setup do
    {:ok, group} = Groups.add_group("Layout #{System.unique_integer([:positive])}", mode: "slug")
    {:ok, post} = Posts.create_post(group["slug"], %{title: "Layout", slug: "layout"})
    word = "hrasdf" <> String.duplicate("qwertyuiop", 15)

    {:ok, _} =
      Publishing.update_post(
        group["slug"],
        post,
        %{"content" => "# " <> word <> "\n\nText.", "status" => "draft"},
        publish: false
      )

    {:ok, view, _html} =
      build_conn()
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit?lang=en-US&v=1")

    %{html: render(view)}
  end

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

  defp class_of(html, selector) do
    html |> query(selector) |> LazyHTML.attribute("class") |> List.first() || ""
  end

  @fields ~s(div[id^="editor-fields-"][data-translatable="fields"])
  @grid @fields <> " > div#editor-grid"
  @column @grid <> " > div#editor-main-column"

  test "Leaf sits in a min-w-0 column of a minmax(0,…) grid inside a container", %{html: html} do
    grid = class_of(html, @grid)
    assert grid =~ "grid-cols-1"

    # Every explicit track list starts with a minmax(0,…) column, never a
    # bare `1fr` / `auto` that takes the content's min width.
    for tracks <- Regex.scan(~r/grid-cols-\[([^\]]+)\]/, grid, capture: :all_but_first) do
      assert hd(tracks) =~ ~r/^minmax\(0,1fr\)_/, "track list #{hd(tracks)}"
    end

    # The editor column is a container (inline-size containment): nothing
    # inside it widens the page.
    column = class_of(html, @column)
    assert column =~ "@container"
    assert column =~ "min-w-0"

    # Leaf is inside the wrapper that makes a long word wrap.
    wrapper = @column <> " > form#publishing-meta > div#editor-main-fields"
    assert class_of(html, wrapper) =~ "[overflow-wrap:anywhere]"
    assert [_] = html |> query(wrapper <> " #content-editor") |> Enum.to_list()
  end

  test "the body grows with its text from a screen-filling minimum", %{html: html} do
    [height] = html |> query("#content-editor[data-height]") |> LazyHTML.attribute("data-height")
    assert height == "auto"

    [min] =
      html |> query("#content-editor[data-min-height]") |> LazyHTML.attribute("data-min-height")

    assert min =~ "100dvh"
    assert min =~ "24rem"
  end
end
