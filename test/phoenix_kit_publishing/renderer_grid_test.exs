defmodule PhoenixKit.Modules.Publishing.RendererGridTest do
  @moduledoc """
  `<Grid>` — several images side by side (issue #73). Pure CSS: the layout
  travels as custom properties on the element and one constant stylesheet
  serves every grid, so the cached body never needs a nonce and the post-link
  pass keeps the sheet (`@constant_style_blocks`).
  """

  use ExUnit.Case, async: true

  alias PhoenixKit.Modules.Publishing.Renderer
  alias PhoenixKit.Modules.Publishing.Web.Editor.ComponentDialog

  defp render(body), do: Renderer.render_markdown(body, cache: false)

  defp grid(inner, attrs \\ ~s(columns="4")) do
    render("""
    Before.

    <Grid #{attrs}>
    #{inner}
    </Grid>

    After.
    """)
  end

  defp images(n) do
    Enum.map_join(1..n, "\n", fn i -> "![Picture #{i}](https://example.test/#{i}.jpg)" end)
  end

  defp cells(html), do: length(Regex.scan(~r/class="pk-grid__cell"/, html))

  defp style(html) do
    [_, style] = Regex.run(~r/<div class="pk-grid[^"]*" style="([^"]*)"/, html)
    style
  end

  test "each picture becomes one cell, in order, with the prose around it kept" do
    html = grid(images(3))

    assert cells(html) == 3
    assert html =~ "Before."
    assert html =~ "After."

    [first, second, third] =
      Enum.map(1..3, fn i -> :binary.match(html, "https://example.test/#{i}.jpg") end)

    assert first < second and second < third
  end

  test "cells are plain images, so a host lightbox sees ordinary <img> tags" do
    html = grid(images(2))

    assert html =~ ~r/<img src="https:\/\/example.test\/1.jpg" alt="Picture 1"/
  end

  test "the layout travels as custom properties, clamped" do
    assert style(grid(images(2), ~s(columns="4"))) =~ "--pk-grid-cols:4"
    assert style(grid(images(2), ~s(columns="99"))) =~ "--pk-grid-cols:6"
    assert style(grid(images(2), ~s(columns="0"))) =~ "--pk-grid-cols:1"
    assert style(grid(images(2), ~s(columns="junk"))) =~ "--pk-grid-cols:3"
  end

  test "phone columns default to at most two and never exceed the columns" do
    assert style(grid(images(2), ~s(columns="5"))) =~ "--pk-grid-cols-sm:2"
    assert style(grid(images(2), ~s(columns="1"))) =~ "--pk-grid-cols-sm:1"
    assert style(grid(images(2), ~s(columns="3" columns_sm="6"))) =~ "--pk-grid-cols-sm:3"
  end

  test "gap takes a length up to 4rem / 64px; anything else is 1rem" do
    assert style(grid(images(2), ~s(gap="1.0001rem"))) =~ "--pk-grid-gap:1rem"
    assert style(grid(images(2), ~s(gap="0.5rem"))) =~ "--pk-grid-gap:0.5rem"
    assert style(grid(images(2), ~s(gap="12px"))) =~ "--pk-grid-gap:12px"
    assert style(grid(images(2), ~s(gap="500px"))) =~ "--pk-grid-gap:64px"
    assert style(grid(images(2), ~s{gap="1rem;background:url(x)"})) =~ "--pk-grid-gap:1rem"
    refute grid(images(2), ~s{gap="1rem;background:url(x)"}) =~ "url(x)"
  end

  test "a ratio fixes the shape; fit chooses crop or whole picture" do
    html = grid(images(2), ~s(ratio="4/3" fit="contain"))

    assert style(html) =~ "--pk-grid-ratio:4/3"
    assert html =~ ~s(class="pk-grid pk-grid--contain pk-grid--ratio")

    plain = grid(images(2), ~s(ratio="auto"))
    refute style(plain) =~ "--pk-grid-ratio"
    assert plain =~ ~s(class="pk-grid pk-grid--cover")

    refute style(grid(images(2), ~s(ratio="99/1"))) =~ "--pk-grid-ratio"
  end

  test "the stylesheet comes once per document, only when a grid rendered" do
    html = grid(images(2)) <> ""
    assert length(Regex.scan(~r/\.pk-grid__cell\{min-width/, html)) == 1

    refute render("No grid here.") =~ ".pk-grid__cell{"
    two = render("<Grid>\n#{images(2)}\n</Grid>\n\n<Grid>\n#{images(2)}\n</Grid>\n")
    assert length(Regex.scan(~r/\.pk-grid__cell\{min-width/, two)) == 1
  end

  test "a grid without a usable picture renders nothing" do
    html = grid("![x](javascript:alert(1))\nJust text.")

    refute html =~ "pk-grid"
    refute html =~ "javascript:"
  end

  test "a grid inside a code fence is text" do
    html = render("```\n<Grid>\n#{images(1)}\n</Grid>\n```\n")

    refute html =~ ~s(class="pk-grid)
  end

  test "Grid is a preserved tag, so Leaf keeps it intact" do
    assert "Grid" in Renderer.component_tags()
  end

  test "the editor's form edits the layout and keeps the pictures as its body" do
    inner = ~s(\n<Image file_uuid="0198d3e2-0000-7000-8000-000000000001" alt="A"/>\n)

    markup =
      "Grid"
      |> ComponentDialog.new(%{"columns" => "2", "ratio" => "1/1"})
      |> ComponentDialog.put_inner(inner)
      |> ComponentDialog.to_markup()

    assert markup =~ ~s(<Grid)
    assert markup =~ ~s(columns="2")
    assert markup =~ ~s(ratio="1/1")
    assert markup =~ ~s(file_uuid="0198d3e2-0000-7000-8000-000000000001")
    assert markup =~ ~s(</Grid>)
  end

  describe "the form's picture list" do
    @a "0198d3e2-0000-7000-8000-00000000000a"
    @b "0198d3e2-0000-7000-8000-00000000000b"

    defp grid_dialog(inner) do
      "Grid" |> ComponentDialog.new(%{}) |> ComponentDialog.put_inner(inner)
    end

    defp two do
      grid_dialog(~s|\n<Image file_uuid="#{@a}" alt="A"/>\n![B](https://example.test/b.jpg)\n|)
    end

    test "reads Image lines and Markdown images, in order" do
      assert [%{kind: :image, file_uuid: @a, alt: "A"}, %{kind: :markdown, alt: "B"}] =
               ComponentDialog.pictures(two())
    end

    test "a body with anything else is kept as it is, with no list" do
      assert ComponentDialog.pictures(grid_dialog("\nSome prose.\n")) == nil
      assert ComponentDialog.pictures(ComponentDialog.new("Note", %{})) == nil
    end

    test "moves, removes and edits alt text, keeping other attributes" do
      dialog =
        grid_dialog(
          ~s(\n<Image file_uuid="#{@a}" alt="A" file_variant="large"/>\n<Image file_uuid="#{@b}"/>\n)
        )

      moved = ComponentDialog.picture_action(dialog, "down", "0")
      assert [%{file_uuid: @b}, %{file_uuid: @a}] = ComponentDialog.pictures(moved)

      edited = ComponentDialog.change(moved, %{"picture_alt" => %{"1" => "A \"cat\""}})
      markup = ComponentDialog.to_markup(edited)
      assert markup =~ ~s(file_variant="large")
      assert markup =~ ~s(alt="A ”cat”")
      assert :binary.match(markup, @b) < :binary.match(markup, @a)

      removed = ComponentDialog.picture_action(edited, "remove", "0")
      assert [%{file_uuid: @a}] = ComponentDialog.pictures(removed)
    end

    test "an index outside the list, or a junk one, changes nothing" do
      assert ComponentDialog.picture_action(two(), "up", "0") == two()
      assert ComponentDialog.picture_action(two(), "remove", "9") == two()
      assert ComponentDialog.picture_action(two(), "remove", "x") == two()
    end

    test "removing the last picture is an error, not an empty grid" do
      one = grid_dialog(~s(\n<Image file_uuid="#{@a}"/>\n))
      assert ComponentDialog.picture_action(one, "remove", "0").errors["pictures"]
    end

    test "added pictures go after the others and are remembered for filing" do
      added = ComponentDialog.append_pictures(two(), ~s(<Image file_uuid="#{@b}" alt="B2"/>))

      assert [_, _, %{file_uuid: @b}] = ComponentDialog.pictures(added)
      assert added.added_files == [@b]
    end
  end
end
