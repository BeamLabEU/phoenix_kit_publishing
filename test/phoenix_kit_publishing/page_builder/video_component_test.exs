defmodule PhoenixKit.Modules.Publishing.PageBuilder.VideoComponentTest do
  @moduledoc """
  Publishing's `<Video>`: core's YouTube player unchanged, plus Vimeo,
  uploaded files and direct file URLs, which used to render core's
  "Unable to load video" box. `classify/1` is what the editor's Video dialog
  accepts, so the two must agree.
  """
  use ExUnit.Case, async: true

  alias PhoenixKit.Modules.Publishing.PageBuilder.Components.Video
  alias PhoenixKit.Modules.Publishing.Renderer

  describe "classify/1" do
    test "reads every YouTube shape as one normalised link" do
      for url <- [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://youtu.be/dQw4w9WgXcQ",
            "https://m.youtube.com/watch?v=dQw4w9WgXcQ&feature=share",
            "https://www.youtube.com/embed/dQw4w9WgXcQ",
            "https://www.youtube.com/shorts/dQw4w9WgXcQ",
            "  https://youtu.be/dQw4w9WgXcQ?t=42  "
          ] do
        assert Video.classify(url) ==
                 {:youtube, "dQw4w9WgXcQ", "https://www.youtube.com/watch?v=dQw4w9WgXcQ"},
               url
      end
    end

    test "reads Vimeo links, an unlisted one's hash included" do
      assert Video.classify("https://vimeo.com/76979871") ==
               {:vimeo, "76979871", "https://vimeo.com/76979871"}

      assert Video.classify("https://vimeo.com/76979871/abcdef1234") ==
               {:vimeo, "76979871", "https://vimeo.com/76979871/abcdef1234"}

      assert Video.classify("https://player.vimeo.com/video/123456?h=abc123ff") ==
               {:vimeo, "123456", "https://vimeo.com/123456/abc123ff"}

      assert Video.classify("https://vimeo.com/channels/staffpicks/123456") ==
               {:vimeo, "123456", "https://vimeo.com/123456"}
    end

    test "reads direct video files, absolute or root-relative" do
      assert {:file, "https://cdn.example.com/a.mp4", _} =
               Video.classify("https://cdn.example.com/a.mp4")

      assert {:file, "/media/clip.WEBM", _} = Video.classify("/media/clip.WEBM")
    end

    test "refuses what it cannot play" do
      for url <- [
            "",
            "https://example.com/",
            "https://example.com/picture.png",
            "javascript:alert(1)",
            "//evil.example/a.mp4",
            "https://www.youtube.com/channel/abc",
            "https://vimeo.com/about",
            nil
          ] do
        assert Video.classify(url) == :error, inspect(url)
      end
    end

    test "refuses a link a browser would read as another site's" do
      for url <- [
            "/\\evil.example/a.mp4",
            "/\\/evil.example/a.mp4",
            "/\t/evil.example/a.mp4",
            "/\n/evil.example/a.mp4",
            "/ /evil.example/a.mp4",
            "/media/cl ip.mp4",
            "/media/clip.mp4\u0000",
            "https://cdn.example.com\\@evil.example/a.mp4",
            "https://cdn.example.com/a\tb.mp4"
          ] do
        assert Video.classify(url) == :error, inspect(url)
      end

      # An encoded backslash is a path on this site, not a host.
      assert {:file, "/%5Cevil.example/a.mp4", _} = Video.classify("/%5Cevil.example/a.mp4")
    end

    test "a root-relative file is read by its path, a query or fragment after it" do
      assert {:file, "/clip.mp4?x=1", _} = Video.classify("/clip.mp4?x=1")
      assert {:file, "/clip.mp4#t", _} = Video.classify("/clip.mp4#t")
      assert Video.classify("/clip.html?name=clip.mp4") == :error
      assert Video.classify("/clip.html#clip.mp4") == :error
    end

    test "a Vimeo video is the last number in the path, not a channel's or album's" do
      for {url, id} <- [
            {"https://vimeo.com/channels/123/76979871", "76979871"},
            {"https://vimeo.com/groups/shortfilms/videos/76979871", "76979871"},
            {"https://vimeo.com/showcase/123/video/76979871", "76979871"},
            {"https://vimeo.com/album/123/video/76979871", "76979871"},
            {"https://player.vimeo.com/video/76979871", "76979871"}
          ] do
        assert Video.classify(url) == {:vimeo, id, "https://vimeo.com/" <> id}, url
      end

      # A hash rides the path only as `<id>/<hash>`; elsewhere as `h=`.
      assert Video.classify("https://vimeo.com/showcase/123/video/76979871?h=abc123ff") ==
               {:vimeo, "76979871", "https://vimeo.com/76979871/abc123ff"}

      assert Video.classify("https://vimeo.com/76979871/12345678") ==
               {:vimeo, "76979871", "https://vimeo.com/76979871/12345678"}
    end

    test "start_seconds/1 reads YouTube's t= forms" do
      assert Video.start_seconds("https://youtu.be/x?t=90") == 90
      assert Video.start_seconds("https://youtu.be/x?t=1m30s") == 90
      assert Video.start_seconds("https://youtu.be/x?t=1h2m3s") == 3723
      assert Video.start_seconds("https://youtu.be/x") == nil
      assert Video.start_seconds("https://youtu.be/x?t=soon") == nil
      # An unreadable `t` does not hide a readable `start`.
      assert Video.start_seconds("https://youtu.be/x?t=soon&start=42") == 42
    end
  end

  describe "rendering" do
    test "YouTube still goes through core's player" do
      html =
        Renderer.render_markdown(
          ~s|<Video url="https://www.youtube.com/watch?v=dQw4w9WgXcQ" caption="Cap" />|
        )

      assert html =~ ~s|src="https://www.youtube.com/embed/dQw4w9WgXcQ?controls=1"|
      assert html =~ "Cap"
    end

    test "a Vimeo link plays in Vimeo's player" do
      html = Renderer.render_markdown(~s|<Video url="https://vimeo.com/76979871/abcdef1234" />|)

      assert html =~ "https://player.vimeo.com/video/76979871?h=abcdef1234&amp;dnt=1"
      assert html =~ "allowfullscreen"
      refute html =~ "Unable to load video"
    end

    test "a direct file plays in a native video element, caption from the body" do
      html =
        Renderer.render_markdown(
          ~s|<Video url="https://cdn.example.com/clip.mp4">The clip</Video>|
        )

      assert html =~ ~s|<video src="https://cdn.example.com/clip.mp4" controls|
      assert html =~ "The clip"
      refute html =~ "Unable to load video"
    end

    test "autoplay plays muted" do
      html =
        Renderer.render_markdown(~s|<Video url="/media/clip.mp4" autoplay="true" loop="true" />|)

      assert html =~ "autoplay"
      assert html =~ "muted"
      assert html =~ "loop"
    end

    test "start on a file seeks through a media fragment" do
      html = Renderer.render_markdown(~s|<Video url="/media/clip.mp4" start="90" />|)
      assert html =~ ~s|<video src="/media/clip.mp4#t=90"|

      html = Renderer.render_markdown(~s|<Video url="/media/clip.mp4#t=5" start="1m" />|)
      assert html =~ ~s|<video src="/media/clip.mp4#t=60"|

      html = Renderer.render_markdown(~s|<Video url="/media/clip.mp4" start="soon" />|)
      assert html =~ ~s|<video src="/media/clip.mp4" |
    end

    test "start on an uploaded file follows its signed address" do
      uuid = "0198a5f0-0000-7000-8000-000000000001"
      html = Renderer.render_markdown(~s|<Video file_uuid="#{uuid}" start="30" />|)
      assert [_, src] = Regex.run(~r/<video src="([^"]+)"/, html)
      assert src =~ uuid
      assert String.ends_with?(src, "#t=30")
    end

    test "an unplayable link keeps core's message" do
      html = Renderer.render_markdown(~s|<Video url="https://example.com/page" />|)
      assert html =~ "Unable to load video"
    end

    test "a bare & in a block-form URL or caption does not turn the component into an error box" do
      # Saxy is a strict XML parser: a bare `&` (a query string's, most
      # often) raised a parse error and the whole block component rendered
      # "Error rendering component", while the self-closing form of the same
      # tag — read by regex — tolerated it.
      html =
        Renderer.render_markdown(
          ~s|<Video url="https://cdn.example.com/clip.mp4?a=1&b=2">Tom & Jerry</Video>|
        )

      assert html =~ ~s|<video src="https://cdn.example.com/clip.mp4?a=1&amp;b=2" controls|
      assert html =~ "Tom &amp; Jerry"
      refute html =~ "Error rendering component"

      # Real entities pass through untouched, not double-escaped.
      html = Renderer.render_markdown(~s|<Video url="/media/clip.mp4">Fish &amp; Chips</Video>|)
      assert html =~ "Fish &amp; Chips"
      refute html =~ "&amp;amp;"
    end
  end
end
