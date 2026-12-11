defmodule PhoenixKit.Modules.Publishing.ExcerptSpoilersTest do
  # A `||spoiler||` is hidden on the page, so no excerpt (a card, the feed,
  # the meta and og:description, the listing cache) may give it away. The
  # excerpt finds spoilers the way the page does: in the rendered HTML, in
  # text outside tags and outside code.
  use ExUnit.Case, async: true

  alias PhoenixKit.Modules.Publishing.DBStorage.Mapper
  alias PhoenixKit.Modules.Publishing.PublishingContent
  alias PhoenixKit.Modules.Publishing.PublishingPost
  alias PhoenixKit.Modules.Publishing.PublishingVersion
  alias PhoenixKit.Modules.Publishing.Renderer
  alias PhoenixKit.Modules.Publishing.Web.HTML

  # The listing cache's excerpt (the Markdown the cards, the feed and
  # `Publishing.list_published/2` read), then the text they show.
  defp listing_excerpt(body) do
    post = %PublishingPost{uuid: UUIDv7.generate(), slug: "p", mode: "slug"}

    version = %PublishingVersion{
      uuid: UUIDv7.generate(),
      post_uuid: post.uuid,
      version_number: 1,
      status: "published",
      data: %{}
    }

    content = %PublishingContent{
      uuid: UUIDv7.generate(),
      version_uuid: version.uuid,
      language: "en",
      title: "T",
      content: body,
      status: "published",
      data: %{}
    }

    Mapper.to_listing_map(post, version, [content], [version]).content
  end

  defp shown(body), do: body |> listing_excerpt() |> HTML.extract_excerpt()

  describe "a spoiler the raw text hides from a code-span guess" do
    test "between escaped backticks" do
      body = ~S(Press \` here and ||the butler did it|| then \` again.)

      assert Renderer.render_markdown(body) =~ "pk-spoiler"
      refute HTML.extract_excerpt(body) =~ "butler"
      refute shown(body) =~ "butler"
      assert HTML.extract_excerpt(body) =~ "Press ` here and then ` again."
    end

    test "between double-backtick code spans that hold a backtick" do
      body = "Use ``a ` b`` to hide ||the butler did it|| and ``c ` d``."

      assert Renderer.render_markdown(body) =~ "pk-spoiler"
      refute HTML.extract_excerpt(body) =~ "butler"
      refute shown(body) =~ "butler"
      assert HTML.extract_excerpt(body) =~ "a ` b"
    end

    test "between mid-line tildes, which are no fence" do
      body = "Wait ~~~ not a fence ||the butler did it|| ~~~ end"

      assert Renderer.render_markdown(body) =~ "pk-spoiler"
      refute HTML.extract_excerpt(body) =~ "butler"
      refute shown(body) =~ "butler"
    end
  end

  describe "a `<!-- more -->` inside a spoiler" do
    test "cuts the excerpt where the spoiler starts" do
      body = "Intro ||secret <!-- more --> ending|| and the rest."

      assert HTML.extract_excerpt(body) == "Intro"
    end

    test "a cut that leaves earlier spoilers and code alone" do
      body = "Intro ||open|| and `a ||b` then ||secret <!-- more --> ending||"

      assert HTML.extract_excerpt(body) == "Intro and a ||b then"
    end

    test "a marker on a line of its own ends the paragraph, so literal pipes before it stay" do
      body = "Run a||b in the shell.\n<!-- more -->\nb|| rest"

      assert HTML.extract_excerpt(body) == "Run a||b in the shell."
    end
  end

  describe "the listing cache's 300-character cut" do
    test "never ends inside a spoiler" do
      body = String.duplicate("word ", 58) <> "||the butler did it all along|| tail"

      excerpt = listing_excerpt(body)
      refute excerpt =~ "butler"
      refute excerpt =~ "||the"
      refute shown(body) =~ "butler"
      assert shown(body) =~ "word word"
    end

    test "keeps a spoiler that ends before the cut out of the text shown" do
      body = "Intro ||secret|| " <> String.duplicate("word ", 80)

      refute shown(body) =~ "secret"
      assert shown(body) =~ "Intro word"
    end
  end

  describe "pipes in a link or an attribute" do
    test "are not a spoiler and keep the text around them" do
      body = "Check [first](https://example.com/a||b) and [second](https://example.com/c||d)."

      # (Tag stripping leaves a space where `</a>` stood.)
      assert HTML.extract_excerpt(body) == "Check first and second ."
      assert shown(body) == "Check first and second ."
    end

    test "in inline HTML attributes" do
      body = ~s(<span title="a||b">keep</span> and <span title="c||d">more</span>)

      assert HTML.extract_excerpt(body) == "keep and more"
      assert shown(body) == "keep and more"
    end
  end

  describe "the page's spoiler scan" do
    # The scan that replaced the lazy regex pairs exactly as it did.
    test "pairs pipes as the regex `\\|\\|(?=\\S)(.+?)(?<=\\S)\\|\\|` does" do
      regex = ~r/\|\|(?=\S)(.+?)(?<=\S)\|\|/s
      open = Renderer.spoiler_open_tag()
      alphabet = ["|", "|", "|", "a", "b", " ", "\n", "\t", "é"]

      for seed <- 1..2_000 do
        :rand.seed(:exsss, {seed, seed, seed})
        text = Enum.map_join(1..:rand.uniform(24), fn _ -> Enum.random(alphabet) end)

        assert Renderer.render_spoilers(text) ==
                 Regex.replace(regex, text, open <> "\\1</span>"),
               inspect(text)
      end
    end
  end

  describe "a long body of unpaired pipes" do
    # The page's scan and the excerpt's are linear: a paragraph of openers
    # that never close took quadratic time in a lazy regex.
    test "is read in bounded time" do
      body = String.duplicate("||a ", 50_000)

      {micros, _} =
        :timer.tc(fn ->
          Renderer.render_markdown(body)
          HTML.extract_excerpt(body)
          listing_excerpt(body)
        end)

      assert micros < 3_000_000, "took #{div(micros, 1000)} ms"
    end
  end
end
