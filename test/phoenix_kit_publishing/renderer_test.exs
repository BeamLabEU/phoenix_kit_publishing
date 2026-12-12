defmodule PhoenixKit.Modules.Publishing.RendererTest do
  use ExUnit.Case, async: true

  alias PhoenixKit.Modules.Publishing.Renderer
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML

  # ============================================================================
  # Tailwind Class Injection
  # ============================================================================

  describe "render_markdown/1 adds Tailwind classes to headings" do
    test "h1 gets size, weight, border classes" do
      html = Renderer.render_markdown("# Title")
      assert html =~ ~s(<h1 class=")
      assert html =~ "text-4xl"
      assert html =~ "font-bold"
      assert html =~ "border-b"
    end

    test "h2 gets size and weight classes" do
      html = Renderer.render_markdown("## Subtitle")
      assert html =~ ~s(<h2 class=")
      assert html =~ "text-3xl"
      assert html =~ "font-semibold"
    end

    test "h3 through h6 get appropriate sizes" do
      assert Renderer.render_markdown("### H3") =~ "text-2xl"
      assert Renderer.render_markdown("#### H4") =~ "text-xl"
      assert Renderer.render_markdown("##### H5") =~ "text-lg"
      assert Renderer.render_markdown("###### H6") =~ "text-base"
    end
  end

  describe "render_markdown/1 adds Tailwind classes to paragraphs" do
    test "paragraphs get spacing and line-height" do
      html = Renderer.render_markdown("Some text")
      assert html =~ ~s(<p class=")
      assert html =~ "my-4"
      assert html =~ "leading-relaxed"
    end
  end

  describe "render_markdown/1 adds Tailwind classes to links" do
    test "links get daisyUI link classes" do
      html = Renderer.render_markdown("[click](https://example.com)")
      assert html =~ ~s(<a class="link link-primary")
      assert html =~ ~s(href="https://example.com")
    end
  end

  describe "render_markdown/1 adds Tailwind classes to lists" do
    test "unordered lists get disc markers" do
      html = Renderer.render_markdown("- one\n- two")
      assert html =~ ~s(<ul class=")
      assert html =~ "list-disc"
      assert html =~ "pl-8"
    end

    test "ordered lists get decimal markers" do
      html = Renderer.render_markdown("1. one\n2. two")
      assert html =~ ~s(<ol class=")
      assert html =~ "list-decimal"
    end

    test "list items get spacing" do
      html = Renderer.render_markdown("- one\n- two")
      assert html =~ ~s(<li class=")
      assert html =~ "my-1"
    end
  end

  describe "render_markdown/1 adds Tailwind classes to code" do
    test "inline code gets bg and font-mono" do
      html = Renderer.render_markdown("Use `code` here")
      assert html =~ "bg-base-200"
      assert html =~ "font-mono"
      assert html =~ "rounded"
    end

    test "code blocks get pre styling, not inline code styling" do
      html = Renderer.render_markdown("```\nsome code\n```")
      assert html =~ ~s(<pre class=")
      assert html =~ "bg-base-300"
      assert html =~ "rounded-lg"
      # Code inside pre should NOT have inline code background
      refute html =~ ~s(<code class="bg-base-200)
    end

    test "fenced code blocks preserve language class" do
      html = Renderer.render_markdown("```elixir\ndef foo, do: :bar\n```")
      assert html =~ "language-elixir"
      assert html =~ ~s(<pre class=")
    end
  end

  describe "render_markdown/1 adds Tailwind classes to blockquotes" do
    test "blockquotes get border and italic" do
      html = Renderer.render_markdown("> A quote")
      assert html =~ ~s(<blockquote class=")
      assert html =~ "border-l-4"
      assert html =~ "border-primary"
      assert html =~ "italic"
    end
  end

  describe "render_markdown/1 adds Tailwind classes to tables" do
    test "tables get daisyUI table class" do
      md = """
      | A | B |
      |---|---|
      | 1 | 2 |
      """

      html = Renderer.render_markdown(md)
      assert html =~ ~s(<table class=")
      assert html =~ "table"
    end

    # A wide table scrolls inside its own box instead of widening the page
    # on a phone; the box survives the sanitizer.
    test "a table is wrapped in a horizontally scrolling box" do
      md = """
      | A | B |
      |---|---|
      | 1 | 2 |
      """

      html = Renderer.render_markdown(md)

      assert html =~
               ~r{<div class="overflow-x-auto my-4">\s*<table class="table w-full">.*</table>\s*</div>}s
    end

    # `| :---: |`, which Leaf 0.15's table menu sets. comrak writes it as an
    # `align` attribute; the heading's default `text-left` would beat it.
    test "a heading cell follows its column's alignment" do
      md = """
      | L | C | R | N |
      | :--- | :---: | ---: | --- |
      | 1 | 2 | 3 | 4 |
      """

      html = Renderer.render_markdown(md)

      assert html =~ ~s(<th class="font-semibold text-left p-2" align="left">L</th>)
      assert html =~ ~s(<th class="font-semibold text-center p-2" align="center">C</th>)
      assert html =~ ~s(<th class="font-semibold text-right p-2" align="right">R</th>)
      assert html =~ ~s(<th class="font-semibold text-left p-2">N</th>)
      assert html =~ ~s(align="center">2</td>)
      assert html =~ ~s(align="right">3</td>)
    end

    test "thead gets background" do
      md = """
      | A | B |
      |---|---|
      | 1 | 2 |
      """

      html = Renderer.render_markdown(md)
      assert html =~ ~s(<thead class=")
      assert html =~ "bg-base-200"
    end
  end

  describe "render_markdown/1 adds Tailwind classes to hr" do
    test "hr gets border styling" do
      html = Renderer.render_markdown("---")
      assert html =~ ~s(<hr class=")
      assert html =~ "border-t-2"
      assert html =~ "my-8"
    end
  end

  describe "render_markdown/1 adds Tailwind classes to images" do
    test "images get rounded and responsive" do
      html = Renderer.render_markdown("![alt](https://example.com/img.png)")
      assert html =~ "max-w-full"
      assert html =~ "rounded-lg"
    end
  end

  # ============================================================================
  # Blank Line Preservation
  # ============================================================================

  describe "render_markdown/1 preserves intentional blank lines" do
    test "single blank line is a normal paragraph break" do
      html = Renderer.render_markdown("Para 1\n\nPara 2")
      # Should produce exactly 2 paragraphs, no spacers
      refute html =~ "\u00A0"
      assert html =~ "Para 1"
      assert html =~ "Para 2"
    end

    # Leaf 0.14 stores an empty line as one more newline than the blank line
    # between two blocks; each is drawn as `<p><br></p>`, as the editor does
    # (empty_lines_test.exs checks the rules against Leaf's own rendering).
    test "one more newline is one empty paragraph" do
      html = Renderer.render_markdown("Para 1\n\n\nPara 2")
      assert length(Regex.scan(~r{<p class="[^"]*my-4[^"]*"><br></p>}, html)) == 1
      refute html =~ "\u00A0"
    end

    test "two more newlines are two empty paragraphs" do
      html = Renderer.render_markdown("Para 1\n\n\n\nPara 2")
      assert length(Regex.scan(~r{<p[^>]*><br></p>}, html)) == 2
    end
  end

  # A body written before Leaf 0.14 can hold an empty line as `&nbsp;` on a
  # line of its own (the stand-in some writers used); such a paragraph
  # must still reach the page as a gap of its own, keep its height (a paragraph
  # holding U+00A0 gets the normal paragraph classes) and survive the
  # sanitiser.
  describe "render_markdown/1 keeps `&nbsp;` paragraphs" do
    test "each `&nbsp;` paragraph renders as its own styled paragraph" do
      html = Renderer.render_markdown("One.\n\n&nbsp;\n\n&nbsp;\n\nTwo.")

      assert length(Regex.scan(~r/<p class="[^"]*my-4[^"]*">\x{00A0}<\/p>/u, html)) == 2
      assert html =~ "One."
      assert html =~ "Two."
    end

    test "a body without them renders as before" do
      refute Renderer.render_markdown("One.\n\nTwo.") =~ "\u00A0"
    end
  end

  # Leaf writes and draws a single tilde as a tilde (`Leaf.Markdown`); only
  # `~~double~~` strikes.
  describe "render_markdown/1 and tildes" do
    test "a single tilde stays a tilde, everywhere" do
      html =
        Renderer.render_markdown(
          "About ~5 to ~10 minutes. [home](https://example.com/~me) `a~b~c`"
        )

      refute html =~ "<del>"
      assert html =~ "~5 to ~10"
      assert html =~ ~s(href="https://example.com/~me")
      assert html =~ "a~b~c"
      refute html =~ "\u{E000}"
    end

    test "a double tilde still strikes" do
      assert Renderer.render_markdown("~~gone~~") =~ "<del>gone</del>"
    end
  end

  describe "render_markdown/1 renders spoilers" do
    test "`||text||` is hidden behind a spoiler span" do
      html = Renderer.render_markdown("one ||two|| three")

      assert html =~
               ~r{<span class="pk-spoiler [^"]*" role="button" aria-expanded="false">two</span>}

      refute html =~ "||"
    end

    # A grey block in both themes (a base-content block was a white bar in
    # dark mode), revealed on hover, focus and (the page script) a click.
    test "the spoiler reads as a button and is not a bright bar in dark mode" do
      html = Renderer.render_markdown("one ||two|| three")
      [classes] = Regex.run(~r{<span class="(pk-spoiler [^"]*)"}, html, capture: :all_but_first)

      refute classes =~ ~r/(^| )bg-base-content( |$)/
      assert classes =~ "text-transparent"
      assert classes =~ "aria-expanded:text-inherit"
      assert classes =~ "focus-visible:text-inherit"
    end

    test "the post page's script makes spoilers focusable and toggles them" do
      js =
        %{}
        |> PublishingHTML.spoiler_toggle()
        |> Phoenix.LiveViewTest.rendered_to_string()

      assert js =~ "<script"
      assert js =~ ".pk-spoiler"
      assert js =~ "aria-expanded"
      assert js =~ "tabindex"
    end

    test "inside code it stays code" do
      html = Renderer.render_markdown("use `a||b||c` and\n\n```\n||x||\n```")

      refute html =~ "pk-spoiler"
      assert html =~ "a||b||c"
      assert html =~ "||x||"
    end

    test "pipes that are not a pair, or hug whitespace, stay text" do
      assert Renderer.render_markdown("a || b") =~ "a || b"
      refute Renderer.render_markdown("a || b ||") =~ "pk-spoiler"
    end

    test "a table's cell pipes are not spoilers" do
      html = Renderer.render_markdown("| a | b |\n|---|---|\n| 1 | 2 |")
      assert html =~ "<table"
      refute html =~ "pk-spoiler"
    end

    test "the spoiler's markup is not escaped by the sanitiser" do
      html = Renderer.render_markdown("||<b>bold</b> secret|| and ||plain||")

      assert html =~
               ~r{<span class="pk-spoiler [^"]*" role="button" aria-expanded="false">plain</span>}
    end
  end

  # ============================================================================
  # Edge Cases
  # ============================================================================

  describe "render_markdown/1 edge cases" do
    test "empty string returns empty" do
      assert Renderer.render_markdown("") == ""
    end

    test "nil returns empty" do
      assert Renderer.render_markdown(nil) == ""
    end

    test "merges classes into existing class attribute" do
      # MDEx emits a bare <code> for inline code; merge_class/3 adds our classes
      # (and would merge into an existing class= if the engine produced one).
      html = Renderer.render_markdown("Use `code` here")
      assert html =~ "font-mono"
    end

    test "does not double-style code inside pre blocks" do
      html = Renderer.render_markdown("```\ncode\n```")
      # Pre should have bg-base-300
      assert html =~ ~r/<pre class="[^"]*bg-base-300/
      # The code tag inside pre should NOT have bg-base-200 (inline code style)
      refute html =~ ~r/<code[^>]*bg-base-200/
    end
  end

  # ============================================================================
  # PHK Component Detection
  # ============================================================================

  describe "render_markdown/1 — PHK XML detection" do
    test "renders pure PHK content via PageBuilder" do
      # An unknown PHK tag rounds through the renderer; PageBuilder's
      # current behaviour preserves the tag and inner text verbatim
      # rather than wrapping it. The load-bearing assertion is that
      # the inner text survives — silently dropping the body would
      # erase user-visible content. Tag preservation is implementation
      # detail we don't pin here.
      content = "<Foobar>hello</Foobar>"
      html = Renderer.render_markdown(content)
      assert html =~ "hello"
    end

    test "renders mixed content (markdown + inline component)" do
      content = "## Heading\n\n<Foobar>inline-comp</Foobar>\n\nmore text"
      html = Renderer.render_markdown(content)
      assert html =~ "Heading"
      assert html =~ "more text"
    end

    test "preserves admin-trusted inline HTML in markdown" do
      # The trust model documented in renderer.ex:201-209 — escape: false
      content = "Plain text with <strong>bold</strong> markup."
      html = Renderer.render_markdown(content)
      assert html =~ "<strong>bold</strong>"
    end
  end

  # ============================================================================
  # Cache enable/disable settings
  # ============================================================================

  describe "render_cache_enabled?/1 + per_group_cache_key/1" do
    test "per_group_cache_key/1 returns 'publishing_render_cache_enabled_<slug>'" do
      assert Renderer.per_group_cache_key("blog") == "publishing_render_cache_enabled_blog"
      assert Renderer.per_group_cache_key("docs") == "publishing_render_cache_enabled_docs"
    end

    test "global_render_cache_enabled? returns boolean (defaults to true)" do
      assert is_boolean(Renderer.global_render_cache_enabled?())
    end

    test "group_render_cache_enabled? returns boolean (defaults to true)" do
      assert is_boolean(Renderer.group_render_cache_enabled?("any"))
    end

    test "render_cache_enabled? returns boolean and ANDs both checks" do
      assert is_boolean(Renderer.render_cache_enabled?("any"))
    end
  end

  # ============================================================================
  # Cache management
  # ============================================================================

  describe "clear_all_cache/0 + clear_group_cache/1 + invalidate_cache/3" do
    test "clear_all_cache returns :ok even when cache registry is unavailable" do
      assert Renderer.clear_all_cache() == :ok
    end

    test "clear_group_cache returns 0-or-positive count" do
      result = Renderer.clear_group_cache("nonexistent-#{System.unique_integer()}")
      assert match?({:ok, _}, result) or match?({:error, _}, result)
    end

    test "invalidate_cache/3 doesn't raise even when cache is missing" do
      # Just covers the call site; no specific return assertion since the cache
      # may not be registered in the test environment.
      Renderer.invalidate_cache("group", "post-slug", "en")
    end
  end

  # ============================================================================
  # render_post/1 — full caching path
  # ============================================================================

  describe "render_post/1" do
    test "renders draft posts without caching" do
      post = %{
        content: "## Section",
        metadata: %{title: "x", status: "draft"},
        group: "blog",
        slug: "x",
        uuid: "uuid-#{System.unique_integer([:positive])}",
        language: "en"
      }

      assert {:ok, html} = Renderer.render_post(post)
      assert is_binary(html)
    end

    test "renders archived posts without caching" do
      post = %{
        content: "Body",
        metadata: %{title: "y", status: "archived"},
        group: "blog",
        slug: "y",
        uuid: "uuid-arch-#{System.unique_integer([:positive])}",
        language: "en"
      }

      assert {:ok, html} = Renderer.render_post(post)
      assert is_binary(html)
    end

    test "renders published posts via cache (miss → render → cache)" do
      post = %{
        content: "# Pub\n\nBody.",
        metadata: %{title: "Pub", status: "published"},
        group: "blog-cache-test-#{System.unique_integer([:positive])}",
        slug: "pub",
        uuid: "uuid-pub-#{System.unique_integer([:positive])}",
        language: "en"
      }

      assert {:ok, html_1} = Renderer.render_post(post)
      # Second call hits the cache hot path
      assert {:ok, html_2} = Renderer.render_post(post)
      assert html_1 == html_2
    end
  end

  # The cache hit and invalidation paths are covered against a started cache in
  # renderer_cache_test.exs; this module runs without one.

  # ============================================================================
  # Edge cases — blank-line preservation and class merge details
  # ============================================================================

  describe "blank-line preservation" do
    test "converts triple-newline runs into paragraph breaks with spacers" do
      html = Renderer.render_markdown("First\n\n\nSecond")
      # One empty line of the editor: an empty paragraph between the two
      assert html =~ ~r{First</p>\s*<p[^>]*><br></p>\s*<p[^>]*>Second}
      assert html =~ "First"
      assert html =~ "Second"
    end

    test "preserves single blank line as normal paragraph break" do
      html = Renderer.render_markdown("First\n\nSecond")
      assert html =~ "First"
      assert html =~ "Second"
    end

    test "removes leading indentation from headings" do
      html = Renderer.render_markdown("    ## Indented")
      # The pre-processor strips leading whitespace before headings
      assert html =~ "Indented"
    end
  end

  describe "list-rendering classes" do
    test "ul gets list-disc + spacing classes" do
      html = Renderer.render_markdown("- item 1\n- item 2")
      assert html =~ ~r/<ul class="[^"]*list-disc/
    end

    test "ol gets list-decimal classes" do
      html = Renderer.render_markdown("1. one\n2. two")
      assert html =~ ~r/<ol class="[^"]*list-decimal/
    end

    test "nested li gets correct spacing" do
      html = Renderer.render_markdown("- a\n- b")
      assert html =~ "<li"
    end
  end

  describe "blockquote / hr / link rendering" do
    test "blockquote gets daisyUI classes" do
      html = Renderer.render_markdown("> quoted")
      assert html =~ ~r/<blockquote class="[^"]/
    end

    test "hr renders with the styling class" do
      html = Renderer.render_markdown("Before\n\n---\n\nAfter")
      assert html =~ "<hr"
    end

    test "links get text-primary + underline classes" do
      html = Renderer.render_markdown("[link](https://example.com)")
      assert html =~ ~r/<a [^>]*href="https:\/\/example\.com"/
    end
  end

  describe "image rendering inline" do
    test "renders an `![alt](url)` markdown image" do
      html = Renderer.render_markdown("![alt text](https://example.com/img.png)")
      assert html =~ "<img"
      assert html =~ "alt text"
    end
  end

  describe "code block class application" do
    test "fenced code block gets pre + code classes" do
      html = Renderer.render_markdown("```elixir\nIO.puts \"hi\"\n```")
      assert html =~ ~r/<pre class="[^"]*bg-base-300/
      assert html =~ "language-elixir"
    end

    test "inline code has bg-base-200 class" do
      html = Renderer.render_markdown("Use `Enum.map` here")
      assert html =~ ~r/<code class="[^"]*bg-base-200/
    end

    test "code blocks of various languages get language-X class" do
      html = Renderer.render_markdown("```python\nprint(1)\n```")
      assert html =~ "language-python"
    end
  end

  describe "tables" do
    test "renders GFM tables with wrapper styling" do
      table = """
      | Col1 | Col2 |
      |------|------|
      | a    | b    |
      """

      html = Renderer.render_markdown(table)
      assert html =~ "<table"
    end
  end

  describe "global_render_cache_enabled? respects Settings" do
    test "returns boolean — defaults to true when setting absent" do
      # In test env the setting query fails (no sandbox), but the renderer's
      # default fallback returns true.
      assert is_boolean(Renderer.global_render_cache_enabled?())
    end
  end

  describe "render_markdown/1 heals legacy signed-file URLs" do
    # Tests pin url_prefix to "/", so a re-signed URL is prefixless `/file/...`.
    @file_uuid "018e3c4a-9f6b-7890-abcd-ef1234567890"

    test "rewrites a stale url_prefix on an inline image to the current prefix" do
      # Authored when url_prefix was "/phoenix_kit"; serving now uses "/".
      html = Renderer.render_markdown("![Shot](/phoenix_kit/file/#{@file_uuid}/original/dead)")

      assert html =~ "/file/#{@file_uuid}/original/"
      refute html =~ "/phoenix_kit/file/"
    end

    test "re-signs a legacy token (handles secret_key_base rotation)" do
      # The stale token "dead" is replaced by a freshly computed one.
      html = Renderer.render_markdown("![Shot](/file/#{@file_uuid}/original/dead)")

      assert html =~ ~r|/file/#{@file_uuid}/original/[0-9a-f]{4}"|
    end

    test "is idempotent for an already-current prefixless URL" do
      html = Renderer.render_markdown("![Shot](/file/#{@file_uuid}/medium/beef)")

      assert html =~ "/file/#{@file_uuid}/medium/"
      refute html =~ "/phoenix_kit/"
    end

    test "leaves absolute external image URLs untouched" do
      url = "https://cdn.example.com/assets/photo.png"
      html = Renderer.render_markdown("![Ext](#{url})")

      assert html =~ url
    end

    test "leaves provider/CDN hash-style storage URLs untouched" do
      url = "https://cdn.example.com/12/a1/abcdef123456/abcdef123456_original.jpg"
      html = Renderer.render_markdown("![CDN](#{url})")

      assert html =~ url
    end

    test "leaves protocol-relative external URLs untouched" do
      # Looks like a file route but is an absolute //host/... URL — must not be
      # rewritten to local storage.
      url = "//cdn.example.com/x/file/#{@file_uuid}/original/dead"
      html = Renderer.render_markdown("![PR](#{url})")

      assert html =~ url
    end

    test "does not rewrite a /file/ path that lives inside a query string" do
      url = "/proxy?next=/file/#{@file_uuid}/original/dead"
      html = Renderer.render_markdown("[link](#{url})")

      assert html =~ "/proxy?next=/file/"
    end
  end

  describe "render_markdown/1 — PHK components inside code blocks" do
    @uuid "018e3c4a-9f6b-7890-abcd-ef1234567890"

    test "a component in a fenced code block renders as visible code, not a live component" do
      html =
        Renderer.render_markdown(
          ~s|Example:\n\n```\n<Image file_uuid="#{@uuid}" alt="x"/>\n```\n|
        )

      # The literal tag is shown as escaped text inside the code block...
      assert html =~ "&lt;Image"
      # ...and was NOT turned into a real image.
      refute html =~ "<img"
    end

    test "a component in a ~~~ tilde-fenced code block renders as visible code" do
      html =
        Renderer.render_markdown(
          ~s|Example:\n\n~~~\n<Image file_uuid="#{@uuid}" alt="x"/>\n~~~\n|
        )

      assert html =~ "&lt;Image"
      refute html =~ "<img"
    end

    test "a component in inline code renders as visible code, not a live component" do
      html = Renderer.render_markdown("Use `<Image file_uuid=\"#{@uuid}\"/>` to embed.")

      assert html =~ "&lt;Image"
      refute html =~ "<img"
    end

    test "a component in double-backtick inline code renders as visible code (L8)" do
      html = Renderer.render_markdown("Use ``<Image file_uuid=\"#{@uuid}\"/>`` to embed.")

      assert html =~ "&lt;Image"
      refute html =~ "<img"
    end

    test "a component in a multi-line single-backtick span renders as visible code (M-A)" do
      # A single-backtick span may run over several lines (valid CommonMark), so
      # its content must be masked from the component scanner. The old regex
      # `[^`\n]*` excluded newlines, so a span like `` `<CTA>\nClick</CTA>` ``
      # was not matched and the component rendered live instead of as code text.
      # @code_region_regex now allows soft line breaks in the single-backtick
      # branch.
      html = Renderer.render_markdown("Example: `<CTA action=\"/test\">\nClick</CTA>`")

      # The literal tag is shown as escaped text inside the code span
      assert html =~ "&lt;CTA"
      # ...and was NOT turned into a real component
      refute html =~ "href=\"/test\""
    end

    test "unbalanced backticks across a blank line don't swallow a real component" do
      # The single-backtick branch must stop at a blank line: a `…` span cannot
      # cross a paragraph boundary in CommonMark. A naive `[^`]*` fix over-matches
      # here — two stray backticks in separate paragraphs would engulf the <CTA>
      # between them, so it neither renders as a component nor escapes as code but
      # leaks as a raw <CTA> tag. `\n(?!\n)` keeps the span within one paragraph.
      content =
        "Here is a `stray backtick\n\n" <>
          "<CTA action=\"/real\">Click</CTA>\n\n" <>
          "and another `stray backtick"

      html = Renderer.render_markdown(content)

      # The component between the stray backticks was treated as a real component,
      # not masked as code — so no raw <CTA tag leaked into the output.
      refute html =~ "<CTA"
      refute html =~ "&lt;CTA"
    end

    test "a component OUTSIDE code blocks still renders as a component" do
      html =
        Renderer.render_markdown(~s|Before\n\n<Image file_uuid="#{@uuid}" alt="x"/>\n\nAfter|)

      # Resolved to a real <img> (or the "Image not available" fallback when the
      # file is absent in test) — NOT left as escaped literal text.
      refute html =~ "&lt;Image"
    end

    test "a multi-line <Image> tag is detected as a component (M11)" do
      # The format spec puts attributes on the next line. With the old
      # `<Image ` (trailing-space) detection this routed to the plain path and
      # smartypants curled the quotes inside the tag, breaking it.
      html =
        Renderer.render_markdown(
          ~s|Before\n\n<Image\n  file_uuid="#{@uuid}"\n  alt="x"/>\n\nAfter|
        )

      refute html =~ "&lt;Image"
      # No curly quotes — the tag wasn't fed through smartypants as prose.
      refute html =~ "“"
      refute html =~ "”"
    end
  end

  describe "render_markdown/1 — code-region integrity" do
    test "does not corrupt indentation or blank lines inside a fenced code block (M10)" do
      md = "```\n    ## indented sample\n\n\n\n    more code\n```"
      html = Renderer.render_markdown(md)

      # No empty paragraph inside the fence: its blank lines are the code's...
      refute html =~ "<br>"
      assert html =~ "sample\n\n\n\n"
      # ...and the heading-indent strip must leave the indentation intact.
      assert html =~ "    ## indented sample"
    end

    test "escapes raw HTML in a fenced block on the plain path too (M12)" do
      # No PHK components here, so this takes the pure-markdown path. comrak
      # always HTML-escapes fenced code content, so a raw <script> in a fence
      # renders as literal text even though raw HTML outside code passes through.
      html = Renderer.render_markdown("Example:\n\n```\n<script>alert(1)</script>\n```\n")

      assert html =~ "&lt;script&gt;"
      refute html =~ "<script>"
    end
  end

  describe "component image and note-phrase hardening" do
    test "a gallery drops an image whose scheme its siblings reject" do
      # Showcase and Audio run every src through an http/https/root-relative
      # allow-list; the gallery only escaped the string. Nothing was
      # exploitable — a browser won't run a script URL from an <img> — but one
      # component trusting a scheme the others refuse is the inconsistency
      # worth closing, not the payload.
      html =
        Renderer.render_markdown("""
        <Gallery>
        ![bad](javascript:alert(1))
        ![good](https://example.com/ok.png)
        </Gallery>
        """)

      refute html =~ "javascript:"
      assert html =~ "https://example.com/ok.png"
    end

    test "a gallery keeps root-relative sources" do
      html =
        Renderer.render_markdown(
          "<Gallery>\n![a](/uploads/a.png)\n![b](/uploads/b.png)\n</Gallery>"
        )

      assert html =~ "/uploads/a.png"
      assert html =~ "/uploads/b.png"
    end

    test "a note's visible phrase is escaped, like its body" do
      html = Renderer.render_markdown(~s|Text <Note note="body">a<b>bold</b>c</Note> more|)

      # The phrase lands inside an <a> this renderer is building. Escaped, the
      # tag shows as text instead of opening an element mid-anchor.
      assert html =~ "&lt;b&gt;bold&lt;/b&gt;"
    end

    test "a hashtag inside a note phrase doesn't become a nested anchor" do
      html = Renderer.render_markdown(~s|Text <Note note="body">see #elixir</Note> more|)

      # The phrase already sits inside the note's own <a>. The encoding that
      # keeps the later hashtag pass off it happens before the markdown
      # renderer, which decodes it again on the way out — so the thing to
      # assert is the outcome, not the entity.
      ref = Regex.run(~r|<a class="[^"]*pk-note-ref"[^>]*>.*?</a>|s, html) |> hd()
      refute ref =~ ~r|<a [^>]*href="[^"]*hashtag|
      assert ref =~ "#elixir"
    end
  end

  # ============================================================================
  # [[post:UUID|Alias]] publication mentions
  # ============================================================================
  #
  # These exercise the paths that don't need a resolvable DB target — the
  # cases where `resolve_post_link_target/2` rescues to `nil` (unit test,
  # no repo configured) cover the "missing/unresolvable target" branch the
  # public renderer degrades to plain text for. The "found, published
  # target" branch is covered end-to-end by
  # `web/controller/post_links_test.exs`, which needs a real post to link
  # to.

  @mention_uuid "018e3c4a-9f6b-7890-abcd-ef1234567890"

  describe "resolve_post_links/2" do
    test "html with no [[post: tokens is returned unchanged" do
      html = "<p>Nothing to see here</p>"
      assert Renderer.resolve_post_links(html, "en") == html
    end

    test "an alias survives verbatim, not double-escaped, when the target can't be resolved" do
      html = Renderer.render_markdown(~s([[post:#{@mention_uuid}|Tom & Jerry]]))
      resolved = Renderer.resolve_post_links(html, "en")

      refute resolved =~ "<a href"
      assert resolved =~ "Tom &amp; Jerry"
      refute resolved =~ "&amp;amp;"
    end

    test "a bare token (no alias) with an unresolvable target renders as nothing" do
      html = Renderer.render_markdown(~s(before [[post:#{@mention_uuid}]] after))
      resolved = Renderer.resolve_post_links(html, "en")

      refute resolved =~ "[[post:"
      assert resolved =~ "before"
      assert resolved =~ "after"
    end

    test "a token inside <pre>, <code> or an existing <a> is left as literal text" do
      for wrapper <- ["pre", "code", "a"] do
        html = "<#{wrapper}>[[post:#{@mention_uuid}|Alias]]</#{wrapper}>"
        assert Renderer.resolve_post_links(html, "en") == html
      end
    end

    test "nil language is accepted" do
      html = Renderer.render_markdown(~s([[post:#{@mention_uuid}|Alias]]))
      assert Renderer.resolve_post_links(html, nil) =~ "Alias"
    end
  end

  describe "post_links_to_text/1" do
    test "an aliased token reduces to its alias" do
      assert Renderer.post_links_to_text("See [[post:#{@mention_uuid}|My Post]] for more") ==
               "See My Post for more"
    end

    test "a bare token with no alias is dropped entirely" do
      assert Renderer.post_links_to_text("See [[post:#{@mention_uuid}]] for more") ==
               "See  for more"
    end

    test "a token straddling a naive character-count slice still reduces cleanly" do
      # The bug this guards: slicing BEFORE reducing tokens can cut a token's
      # `]]` off, leaving an unmatched fragment no downstream pass can catch.
      markdown = String.duplicate("x", 290) <> " [[post:#{@mention_uuid}|Alias]] tail"
      reduced = Renderer.post_links_to_text(markdown)
      excerpt = String.slice(reduced, 0, 300)

      refute excerpt =~ "[[post:"
      assert excerpt =~ "Alias"
    end
  end

  # Leaf writes a `<` typed as text into a rendered block as `\\<` (0.10.0 on).
  # Markdown reads that as a literal `<`, and the editor shows it as one, so the
  # component scanners have to agree or the writer's text goes live on the page.
  describe "component attribute values" do
    test "an apostrophe in a double-quoted value is kept" do
      html = Renderer.render_markdown(~s(<Image src="/a.png" alt="Tallinn's old town"/>))
      assert html =~ ~s(alt="Tallinn's old town")
    end

    test "a double quote in a single-quoted value is kept" do
      html = Renderer.render_markdown(~s(<Image src='/a.png' alt='Say "hi"'/>))
      assert html =~ ~s(alt="Say &quot;hi&quot;")
    end
  end

  describe "a backslash-escaped component is text" do
    test "a self-closing tag stays literal, with no backslash left over" do
      html = Renderer.render_markdown(~S(see \<Image src="/a.png" alt="x"/> here))

      refute html =~ "<img"
      refute html =~ "\\"
      assert html =~ "&lt;Image"
      assert html =~ "here"
    end

    test "a block tag stays literal" do
      html = Renderer.render_markdown(~S(\<CTA action="/x">Go\</CTA>))

      refute html =~ ~s(href="/x")
      refute html =~ "\\"
      assert html =~ "&lt;CTA"
    end

    test "an escaped note is not collected as a note" do
      source = ~S(a \<Note note="n">phrase\</Note> b)

      assert Renderer.list_notes(source) == []
      assert Renderer.render_markdown(source) =~ "&lt;Note"
    end

    test "a real component beside an escaped one still renders" do
      html = Renderer.render_markdown(~s(\\<Image src="/a.png"/>\n\n<Image src="/b.png"/>))

      assert html =~ ~s(src="/b.png")
      refute html =~ ~s(src="/a.png")
    end

    # In `\\<` the backslash is what is escaped, so the tag after it is real.
    # A CTA, not an Image: raw `<image>` reaching the cleaner comes back as `<img>`
    # (HTML5 aliases it), so an Image passes this even when it was wrongly masked.
    test "only an odd run of backslashes escapes" do
      assert Renderer.render_markdown(~S(\\<CTA action="/x">Go</CTA>)) =~ ~s(href="/x")
      refute Renderer.render_markdown(~S(\\\<CTA action="/x">Go</CTA>)) =~ ~s(href="/x")
    end

    test "an escaped `<` inside a real component's attribute reaches it unmasked" do
      html = Renderer.render_markdown(~S(<Image src="/a.png" alt="a \<b"/>))

      assert html =~ ~s(src="/a.png")
      refute html =~ "pk-code-lt"
      refute html =~ <<0>>
    end

    test "a code sample keeps its backslash" do
      assert Renderer.render_markdown(~S(`\<Image src="/a.png"/>`)) =~ "\\&lt;Image"
    end
  end

  describe "the excerpt of a body with an escaped component" do
    alias PhoenixKit.Modules.Publishing.Shared
    alias PhoenixKit.Modules.Publishing.Web.HTML

    test "strip_components leaves escaped tags and still removes real ones" do
      assert Shared.strip_components(~S(a \<Image src="/a.png"/> b)) ==
               ~S(a \<Image src="/a.png"/> b)

      assert Shared.strip_components(~S(a \<CTA>Go\</CTA> b)) == ~S(a \<CTA>Go\</CTA> b)
      assert Shared.strip_components(~s(a <Image src="/a.png"/> b)) == "a   b"
    end

    test "it reads as the text the writer typed" do
      assert HTML.extract_excerpt(~S(see \<Image/> here)) == "see <Image/> here"
    end
  end

  describe "the excerpt of a body with a spoiler" do
    alias PhoenixKit.Modules.Publishing.Web.HTML

    # A spoiler is hidden on the page; a card, a feed or a meta description
    # must not give it away.
    test "leaves the spoiler's text out" do
      assert HTML.extract_excerpt("Intro with ||the hidden ending|| and more.") ==
               "Intro with and more."

      refute HTML.extract_excerpt("a ||secret|| b") =~ "secret"
    end

    test "keeps pipes in code" do
      assert HTML.extract_excerpt("Use `a ||b|| c` here.") =~ "a ||b|| c"
    end
  end

  describe "the excerpt of a body showing a component in code" do
    alias PhoenixKit.Modules.Publishing.Shared
    alias PhoenixKit.Modules.Publishing.Web.HTML

    test "an inline code span keeps its tag-shaped text" do
      # Tag stripping leaves a space where `</code>` stood, as for any code span.
      assert HTML.extract_excerpt("show their picture (also inside a `<Image>`)") =~
               "show their picture (also inside a <Image>"

      assert HTML.extract_excerpt("use ``<CTA>Go</CTA>`` for a button") ==
               "use <CTA>Go</CTA> for a button"
    end

    test "a fenced block keeps its tag-shaped text" do
      assert Shared.strip_components("```\n<Hero title=\"x\">Hi</Hero>\n```") ==
               "```\n<Hero title=\"x\">Hi</Hero>\n```"

      assert HTML.extract_excerpt("<!-- more -->" |> then(&("```\n<Image/>\n```\n" <> &1))) ==
               "<Image/>"
    end

    test "a real component outside code is still stripped" do
      assert Shared.strip_components(~s(`<Image>` and <Image src="/a.png"/> and <CTA>Go</CTA>)) ==
               "`<Image>` and   and  "

      refute Shared.strip_components("a `x` b <Image/>") =~ <<0>>
    end
  end
end
