defmodule PhoenixKitPublishing.EmptyLinesTest do
  # Leaf 0.14 (alexdont/leaf#18) stores an empty line of the editor as one
  # more newline than the blank line between two blocks and draws it as an
  # empty paragraph. The public page must show the same gaps: Leaf's own
  # rendering (`Leaf.Markdown.to_html/2`, the documented way to draw them)
  # is the source of truth here, and the renderer's output is compared with
  # it document by document.
  use ExUnit.Case, async: true

  alias PhoenixKit.Modules.Publishing.EmptyLines
  alias PhoenixKit.Modules.Publishing.Renderer

  @documents [
    "One.\n\nTwo.",
    "One.\n\n\nTwo.",
    "One.\n\n\n\nTwo.",
    "One.\n\n\n\n\n\nTwo.\n\n\nThree.",
    "One.\n\n\n",
    "One.\n\n\n\n\n",
    "One.\n\n",
    "\n\n\n\nOne.\n\n\nTwo.",
    "# Title\n\n\nText under it.\n\n\n\n## Second\n\nMore.",
    "- one\n- two\n\n\n\nAfter the list.",
    "- one\n\n\n- two",
    "1. first\n2. second\n\n\nAfter.",
    "> quoted\n\n\n\nNot quoted.",
    "Before code.\n\n\n```\nline one\n\n\n\nline two\n```\n\n\nAfter code.",
    "Before.\n\n~~~elixir\nx = 1\n\n\n\ny = 2\n~~~\n\n\n\nAfter.",
    "Before.\n\n````\n```\ninner\n\n\n```\nstill code\n````\n\n\nAfter.",
    "Text.\n\n```\nunclosed\n\n\n\nfence runs to the end",
    "Para.\n\n    indented code\n\n\n\n    more code\n\n\nPara after.",
    "| a | b |\n| - | - |\n| 1 | 2 |\n\n\n\nAfter the table.",
    "Some **bold** and *italic*.\n\n\nA [link](https://example.com) here.",
    "Line one\nline two\n\n\n\nThird paragraph.",
    "---\n\n\nAfter a rule.",
    "Ends with three empty lines.\n\n\n\n\n",
    "About ~5 to ~10 minutes, ~~struck~~ and \\~escaped.\n\n\nA `~code~` span."
  ]

  describe "the renderer draws empty lines as Leaf does" do
    for {markdown, i} <- Enum.with_index(@documents) do
      @markdown markdown
      test "document #{i}: #{inspect(String.slice(markdown, 0, 40))}" do
        {:ok, leaf} = Leaf.Markdown.to_html(@markdown, render: [unsafe: true])
        ours = Renderer.render_markdown(@markdown)

        assert skeleton(ours) == skeleton(leaf),
               """
               the renderer and Leaf disagree on #{inspect(@markdown)}
               Leaf: #{leaf}
               ours: #{ours}
               """
      end
    end
  end

  describe "mark/2 and count/2" do
    test "counts Leaf's empty lines" do
      assert EmptyLines.count("A\n\nB") == 0
      assert EmptyLines.count("A\n\n\nB") == 1
      assert EmptyLines.count("A\n\n\n\nB") == 2
      assert EmptyLines.count("A\n\n\n") == 1
      assert EmptyLines.count("\n\n\nA") == 0
      assert EmptyLines.count("```\na\n\n\n\nb\n```") == 0
      assert EmptyLines.count("    a\n\n\n    b") == 0
    end

    test "a body with no empty line is returned as it is" do
      for markdown <- ["A\n\nB", "", "One line", "A\n  \n\nB"] do
        assert EmptyLines.mark(markdown) == markdown
      end
    end

    test "only the empty lines change: removing the markers gives the text back" do
      for markdown <- @documents do
        marked = EmptyLines.mark(markdown)

        assert String.replace(marked, EmptyLines.marker(), "") |> squeeze() ==
                 squeeze(markdown)
      end
    end

    test "a protected tag's body is its own, as in the editor" do
      markdown = "<Gallery>\n![a](/a.png)\n\n\n\n![b](/b.png)\n</Gallery>"
      assert EmptyLines.count(markdown, protect: ["Gallery"]) == 0
      assert EmptyLines.count(markdown) == 2
    end
  end

  describe "to_placeholders/1 and from_placeholders/1" do
    test "every document comes back as it was, empty lines included" do
      for markdown <- @documents, String.trim(markdown) != "" do
        back = markdown |> EmptyLines.to_placeholders() |> EmptyLines.from_placeholders()
        assert EmptyLines.count(back) == EmptyLines.count(markdown), inspect(markdown)

        assert skeleton(Renderer.render_markdown(back)) ==
                 skeleton(Renderer.render_markdown(markdown)),
               inspect(markdown)
      end
    end

    test "placeholders inside a fenced code block are code" do
      markdown = "Text.\n\n```\n&nbsp;\n\n&nbsp;\n```\n\nMore."
      assert EmptyLines.from_placeholders(markdown) == markdown
    end

    test "a body without placeholders is untouched" do
      for markdown <- ["A\n\nB", "\n\nA", "A\n\n\n\nB", ""] do
        assert EmptyLines.from_placeholders(markdown) == markdown
      end
    end

    test "a model's own spellings of the placeholder are read too" do
      assert EmptyLines.from_placeholders("A\n\n&#160;\n\n\u00A0\n\nB") == "A\n\n\n\nB"
      assert EmptyLines.from_placeholders("A\n\n&nbsp;") == "A\n\n\n"
    end
  end

  describe "text taken from a body" do
    alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML

    test "the excerpt is the first paragraph with words, past empty lines" do
      assert PublishingHTML.extract_excerpt("\n\n\nFirst one.\n\n\n\nSecond.") == "First one."

      assert PublishingHTML.extract_excerpt("Intro.\n\n\nMore.\n<!-- more -->\nRest.") ==
               "Intro. More."
    end
  end

  describe "the renderer around components" do
    # The editor hands Leaf the component tags as `preserve_tags`: each is one
    # opaque block, so a gap next to it counts as it does between paragraphs.
    test "an empty line between a component and a paragraph is drawn" do
      html =
        Renderer.render_markdown(
          ~s|<Headline>Big news</Headline>\n\n\nText after.\n\n\n\n<Headline>More</Headline>|
        )

      assert [_one, _two, _three] = Regex.scan(~r{<p[^>]*><br></p>}, html)
      assert html =~ "Big news"
      assert html =~ "Text after."
    end

    test "blank lines inside a component's body make no empty paragraph" do
      html =
        Renderer.render_markdown(~s|Intro.\n\n<Headline>Big\n\n\n\nnews</Headline>\n\nOutro.|)

      refute html =~ "<br>"
    end

    test "a gap of the editor survives on the mixed path's first segment" do
      html = Renderer.render_markdown(~s|One.\n\n\n<Headline>Big</Headline>|)
      assert html =~ ~r{One\.</p>\s*<p[^>]*><br></p>}
    end
  end

  test "legacy `&nbsp;` paragraphs still render as before" do
    html = Renderer.render_markdown("One.\n\n&nbsp;\n\nTwo.")
    assert html =~ ~r"<p[^>]*>\x{00A0}</p>"u
    refute html =~ "<br>"
  end

  # What a reader sees, block by block: each word, and `¶` for an empty
  # paragraph. Classes, attributes and the renderer's styling are left out;
  # the blank lines inside a code block are kept as `⏎`.
  defp skeleton(html) do
    html
    |> String.replace(~r{<p[^>]*><br\s*/?></p>}, " ¶ ")
    |> String.replace(~r{<style\b[^>]*>.*?</style>}s, " ")
    |> String.replace(~r{<[^>]*>}, " ")
    |> String.replace("\n\n", " ⏎ ")
    |> then(&Regex.scan(~r/¶|⏎|[\p{L}\p{N}]+/u, &1))
    |> List.flatten()
  end

  defp squeeze(text), do: String.replace(text, ~r/\n+/, "\n")
end
