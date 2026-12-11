defmodule PhoenixKit.Modules.Publishing.Web.HTMLHelpersTest do
  @moduledoc """
  Pure-function tests for the formatting / URL / pluralisation helpers
  in `Web.HTML`. These never reach the DB and don't render HEEx — they
  cover the building blocks called by the public LiveView pages.
  """

  use ExUnit.Case, async: true

  alias PhoenixKit.Modules.Publishing.Web.HTML

  describe "format_date/1" do
    # No settings here (no database): core's defaults, `Y-m-d` on UTC. The
    # site's formats and zone: `site_time_test.exs`.
    test "formats a DateTime in the site's date format" do
      dt = ~U[2026-04-27 12:00:00Z]
      assert HTML.format_date(dt) == "2026-04-27"
    end

    test "formats an ISO 8601 string the same way" do
      assert HTML.format_date("2026-04-27T12:00:00Z") == "2026-04-27"
    end

    test "returns the original string when the binary isn't ISO 8601" do
      assert HTML.format_date("not-a-date") == "not-a-date"
    end

    test "returns empty string for nil / unrelated input" do
      assert HTML.format_date(nil) == ""
      assert HTML.format_date(:atom) == ""
      assert HTML.format_date(42) == ""
    end
  end

  describe "format_date_with_time/1" do
    test "formats a DateTime with 'date at HH:MM'" do
      dt = ~U[2026-04-27 14:30:00Z]
      result = HTML.format_date_with_time(dt)
      assert result =~ "2026-04-27"
      assert result =~ "14:30"
    end

    test "parses ISO string and renders date-with-time" do
      result = HTML.format_date_with_time("2026-04-27T14:30:00Z")
      assert result =~ "2026-04-27"
      assert result =~ "14:30"
    end

    test "returns the original string when binary isn't ISO 8601" do
      assert HTML.format_date_with_time("not-iso") == "not-iso"
    end

    test "returns empty string for nil" do
      assert HTML.format_date_with_time(nil) == ""
    end
  end

  describe "format_date_for_url/1" do
    test "formats DateTime to YYYY-MM-DD" do
      assert HTML.format_date_for_url(~U[2026-04-27 12:00:00Z]) == "2026-04-27"
    end

    test "formats ISO string to YYYY-MM-DD" do
      assert HTML.format_date_for_url("2026-04-27T00:00:00Z") == "2026-04-27"
    end

    test "returns fallback for invalid binary" do
      assert HTML.format_date_for_url("nope") == "2025-01-01"
    end

    test "returns fallback for nil" do
      assert HTML.format_date_for_url(nil) == "2025-01-01"
    end
  end

  describe "format_time_for_url/1" do
    test "formats DateTime to HH:MM" do
      assert HTML.format_time_for_url(~U[2026-04-27 14:30:45Z]) == "14:30"
    end

    test "formats ISO string to HH:MM" do
      assert HTML.format_time_for_url("2026-04-27T09:05:00Z") == "09:05"
    end

    test "returns fallback for invalid binary" do
      assert HTML.format_time_for_url("nope") == "00:00"
    end

    test "returns fallback for nil" do
      assert HTML.format_time_for_url(nil) == "00:00"
    end
  end

  describe "pluralize/3" do
    test "uses singular for count 1" do
      assert HTML.pluralize(1, "post", "posts") == "1 post"
    end

    test "uses plural for 0" do
      assert HTML.pluralize(0, "post", "posts") == "0 posts"
    end

    test "uses plural for >1" do
      assert HTML.pluralize(5, "post", "posts") == "5 posts"
    end
  end

  describe "extract_excerpt/1" do
    test "returns content before <!-- more --> when the marker exists" do
      content = "Lead paragraph.\n\n<!-- more -->\nMore content here."
      assert HTML.extract_excerpt(content) =~ "Lead paragraph"
      refute HTML.extract_excerpt(content) =~ "More content"
    end

    test "returns first paragraph when no <!-- more --> marker" do
      content = "First para.\n\nSecond para."
      assert HTML.extract_excerpt(content) =~ "First para"
      refute HTML.extract_excerpt(content) =~ "Second para"
    end

    test "skips a gap left at the top of the body (`&nbsp;` paragraphs)" do
      content = "&nbsp;\n\n&nbsp;\n\nFirst words.\n\nSecond para."
      assert HTML.extract_excerpt(content) == "First words."
    end

    test "a gap between paragraphs does not change the excerpt" do
      assert HTML.extract_excerpt("Lead.\n\n&nbsp;\n\nNext.") == "Lead."
    end

    test "returns empty string for non-binary input" do
      assert HTML.extract_excerpt(nil) == ""
      assert HTML.extract_excerpt(123) == ""
    end
  end

  describe "has_publication_date?/1" do
    test "returns true for a timestamp-mode post with a date" do
      assert HTML.has_publication_date?(%{mode: :timestamp, date: ~D[2026-04-27]})
    end

    test "returns false for a timestamp-mode post without a date" do
      refute HTML.has_publication_date?(%{mode: :timestamp, date: nil})
    end

    test "returns true for a slug-mode post with metadata.published_at" do
      assert HTML.has_publication_date?(%{
               mode: :slug,
               metadata: %{published_at: "2026-04-27T00:00:00Z"}
             })
    end

    test "returns false for a slug-mode post with empty published_at" do
      refute HTML.has_publication_date?(%{mode: :slug, metadata: %{published_at: ""}})
    end

    test "returns false for a slug-mode post with no metadata" do
      refute HTML.has_publication_date?(%{mode: :slug, metadata: %{}})
    end
  end

  describe "build_date_counts/1" do
    test "returns frequency map of timestamp-mode post dates as iso8601 strings" do
      posts = [
        %{mode: :timestamp, date: ~D[2026-04-27], time: ~T[10:00:00]},
        %{mode: :timestamp, date: ~D[2026-04-27], time: ~T[14:00:00]},
        %{mode: :timestamp, date: ~D[2026-04-28], time: ~T[10:00:00]},
        %{
          mode: :slug,
          date: nil,
          time: nil,
          metadata: %{published_at: "2026-05-01T00:00:00Z"}
        }
      ]

      counts = HTML.build_date_counts(posts)
      assert counts["2026-04-27"] == 2
      assert counts["2026-04-28"] == 1
      # slug-mode posts are filtered out, not counted
      assert Map.keys(counts) |> Enum.sort() == ["2026-04-27", "2026-04-28"]
    end

    test "returns empty map for empty input" do
      assert HTML.build_date_counts([]) == %{}
    end
  end

  describe "featured_image_url/2" do
    test "returns nil when post has no featured_image_uuid" do
      post = %{metadata: %{featured_image_uuid: nil}}
      assert HTML.featured_image_url(post) == nil
    end

    test "returns nil when featured_image_uuid is empty string" do
      post = %{metadata: %{featured_image_uuid: ""}}
      assert HTML.featured_image_url(post) == nil
    end
  end

  describe "build_public_translations/2" do
    test "maps translations to language-switcher format" do
      translations = [
        %{
          code: "en",
          display_code: "EN",
          name: "English",
          flag: "🇬🇧",
          url: "/en/blog/x",
          current: true
        },
        %{
          code: "fr",
          display_code: nil,
          name: "French",
          flag: nil,
          url: "/fr/blog/x",
          current: false
        }
      ]

      result = HTML.build_public_translations(translations, "en")

      assert length(result) == 2
      en = Enum.find(result, &(&1.code == "en"))
      fr = Enum.find(result, &(&1.code == "fr"))
      assert en.current == true
      assert en.exists == true
      assert en.status == "published"
      assert fr.display_code == "fr"
      assert fr.flag == ""
      assert fr.current == false
    end

    test "returns empty list for empty input" do
      assert HTML.build_public_translations([], "en") == []
    end
  end

  describe "public_current_language/2" do
    test "returns the code of the current translation" do
      translations = [
        %{code: "en", current: false},
        %{code: "fr", current: true}
      ]

      assert HTML.public_current_language(translations, "en") == "fr"
    end

    test "returns fallback when no translation is current" do
      translations = [%{code: "en", current: false}]
      assert HTML.public_current_language(translations, "default") == "default"
    end

    test "returns fallback for empty list" do
      assert HTML.public_current_language([], "fallback") == "fallback"
    end
  end

  describe "request_origin/1" do
    test "takes the scheme the proxy forwards over the hop's own" do
      conn = %Plug.Conn{scheme: :http, host: "max-dev.example", port: 80}

      assert HTML.request_origin(conn) == "http://max-dev.example"

      forwarded = Plug.Conn.put_req_header(conn, "x-forwarded-proto", "https")
      assert HTML.request_origin(forwarded) == "https://max-dev.example"
    end

    test "keeps a non-standard port and ignores a junk forwarded scheme" do
      conn = %Plug.Conn{scheme: :http, host: "localhost", port: 4000}
      assert HTML.request_origin(conn) == "http://localhost:4000"

      junk = Plug.Conn.put_req_header(conn, "x-forwarded-proto", "gopher")
      assert HTML.request_origin(junk) == "http://localhost:4000"
    end
  end

  describe "public_origin/1" do
    test "an endpoint that only answers the localhost placeholder does not beat the request" do
      # No parent endpoint in the test app and no site_url: the request wins.
      conn = %Plug.Conn{scheme: :https, host: "max-dev.example", port: 443}
      assert HTML.public_origin(conn) == "https://max-dev.example"
    end
  end

  test "an excerpt keeps a component shown in a fence that holds a blank line" do
    body = "```\n<Image src=\"/x.png\"/>\n\n```\n\nReal text"

    assert HTML.extract_excerpt(body) =~
             ~s(<Image src="/x.png"/>)

    for fence <- ["~~~", "````"] do
      body = "#{fence}\n<Image src=\"/y.png\"/>\n\n#{fence}\n\nReal text"
      assert HTML.extract_excerpt(body) =~ ~s(<Image src="/y.png"/>), fence
    end
  end

  describe "pagination_window/2" do
    alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML

    test "few pages: every page" do
      assert PublishingHTML.pagination_window(2, 4) == [1, 2, 3, 4]
    end

    test "many pages: first, last, the current ±2 and the gaps" do
      assert PublishingHTML.pagination_window(1, 250) == [1, 2, 3, :gap, 250]

      assert PublishingHTML.pagination_window(100, 250) == [
               1,
               :gap,
               98,
               99,
               100,
               101,
               102,
               :gap,
               250
             ]

      assert PublishingHTML.pagination_window(250, 250) == [1, :gap, 248, 249, 250]
      assert PublishingHTML.pagination_window(4, 9) == [1, 2, 3, 4, 5, 6, :gap, 9]
    end
  end

  describe "trim_description/2" do
    test "text within the limit is returned whole" do
      text = String.duplicate("a", 160)
      assert HTML.trim_description(text) == text
      assert HTML.trim_description("  Short.  ") == "Short."
    end

    test "a long text is cut at the last sentence end inside 160 graphemes" do
      first = "This first sentence runs for a while so that it is long enough to count."
      second = " And the second one also fits inside the limit, just about, here."
      text = first <> second <> " A third sentence would push it far past the limit."

      result = HTML.trim_description(text)
      assert result == first <> second
      assert String.length(result) <= 160
    end

    test "without a usable sentence end it cuts at a word boundary with an ellipsis" do
      text = "Hi. " <> String.duplicate("word ", 60)
      result = HTML.trim_description(text)

      assert String.ends_with?(result, "word…")
      assert String.length(result) <= 160
      refute result =~ "wor…"
    end

    test "a full stop inside a number is not a sentence end" do
      text = String.duplicate("x", 100) <> " pi is 3.14159 " <> String.duplicate("long ", 20)
      refute HTML.trim_description(text) =~ ~r/3\.$/
    end

    test "lengths are graphemes, so multibyte text is never split" do
      text = String.duplicate("é", 100) <> " " <> String.duplicate("日本語 ", 40)
      result = HTML.trim_description(text)

      assert String.valid?(result)
      assert String.length(result) <= 160
      assert byte_size(result) > 160
      assert String.ends_with?(result, "日本語…")
    end

    test "a single word longer than the limit is cut hard" do
      result = HTML.trim_description(String.duplicate("z", 400))
      assert result == String.duplicate("z", 159) <> "…"
    end
  end
end
