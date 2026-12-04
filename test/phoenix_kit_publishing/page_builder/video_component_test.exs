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

    test "start_seconds/1 reads YouTube's t= forms" do
      assert Video.start_seconds("https://youtu.be/x?t=90") == 90
      assert Video.start_seconds("https://youtu.be/x?t=1m30s") == 90
      assert Video.start_seconds("https://youtu.be/x?t=1h2m3s") == 3723
      assert Video.start_seconds("https://youtu.be/x") == nil
      assert Video.start_seconds("https://youtu.be/x?t=soon") == nil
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

    test "an unplayable link keeps core's message" do
      html = Renderer.render_markdown(~s|<Video url="https://example.com/page" />|)
      assert html =~ "Unable to load video"
    end
  end
end
