defmodule PhoenixKit.Modules.Publishing.Web.ListingEditorFacesTest do
  @moduledoc """
  Who is editing a post, on its row of the post list (`Listing.post_row/1`):
  each person's face beside the language they are in, on a core whose
  language switcher has the `:item_extra` slot; beside the title, followed
  by "editing now", on an older core; beside the title, without the words,
  on a one-language site.

  Which core path runs depends on the loaded core: the Hex core runs the
  fallback, `PHOENIX_KIT_PATH=<a core with the slot>` the language line.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias PhoenixKit.Modules.Publishing.Web.Listing
  alias PhoenixKit.Modules.Publishing.Web.PostEditors

  @post_uuid "019cce93-0000-7000-8000-00000000f001"

  defp post do
    %{
      uuid: @post_uuid,
      mode: "timestamp",
      metadata: %{status: "draft", title: "Getting started"}
    }
  end

  defp languages do
    [
      %{code: "en-US", name: "English", status: "published", exists: true, is_primary: true},
      %{code: "it", name: "Italian", status: "draft", exists: true},
      %{code: "de", name: "German", status: nil, exists: false}
    ]
  end

  defp person(uuid, name, language),
    do: %{user: nil, name: name, uuid: uuid, language: language}

  defp row(editors, opts \\ []) do
    render_component(
      &Listing.post_row/1,
      Keyword.merge(
        [
          post: post(),
          edit_url: "/admin/publishing/blog/#{@post_uuid}/edit",
          languages: languages(),
          show_languages: true,
          editors: editors
        ],
        opts
      )
    )
  end

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

  defp count(html, selector), do: html |> query(selector) |> Enum.count()

  defp title_of(html, selector) do
    html |> query(selector) |> LazyHTML.attribute("title") |> List.first()
  end

  # The faces span that follows the language's button on the line.
  defp beside_language?(html, code) do
    html =~
      ~r{phx-value-language="#{Regex.escape(code)}"[^>]*>(?:(?!</button>).)*</button>\s*<span[^>]*data-language-editors="#{Regex.escape(code)}"}s
  end

  test "the title is bigger and bolder than the meta line" do
    html = row([])

    assert count(html, "a[data-post-title].text-base.font-semibold") == 1
  end

  describe "on a site with several languages" do
    test "two editors on two languages each sit beside their own language" do
      html =
        row([person("u-anna", "Anna Tamm", "en-US"), person("u-boris", "Boris Ivanov", "it")])

      if Listing.language_slot?() do
        assert beside_language?(html, "en-US")
        assert beside_language?(html, "it")
        assert title_of(html, ~s([data-language-editors="en-US"] [title])) =~ "Anna Tamm"
        refute title_of(html, ~s([data-language-editors="en-US"] [title])) =~ "Boris"
        assert title_of(html, ~s([data-language-editors="it"] [title])) =~ "Boris Ivanov"
        assert count(html, ~s([data-language-editors="de"])) == 0
        # No generic chip after the title any more.
        assert count(html, "[data-post-editors]") == 0
        refute html =~ "editing now"
      else
        assert_fallback(html)
      end
    end

    test "two editors on one language share one stacked group there" do
      html = row([person("u-anna", "Anna Tamm", "it"), person("u-boris", "Boris Ivanov", "it")])

      if Listing.language_slot?() do
        assert count(html, "[data-language-editors]") == 1
        assert beside_language?(html, "it")
        label = title_of(html, ~s([data-language-editors="it"] [title]))
        assert label =~ "Anna Tamm"
        assert label =~ "Boris Ivanov"
      else
        assert_fallback(html)
      end
    end

    test "matches the language code whatever its case" do
      html = row([person("u-anna", "Anna Tamm", "EN-us")])

      if Listing.language_slot?() do
        assert beside_language?(html, "en-US")
        assert count(html, "[data-language-editors]") == 1
      end
    end

    test "someone in a language the line does not show sits at its end with the code" do
      html = row([person("u-anna", "Anna Tamm", "en-US"), person("u-cleo", "Cleo Rossi", "fr")])

      if Listing.language_slot?() do
        assert beside_language?(html, "en-US")

        [outside] =
          html
          |> query(~s([data-post-languages] > [data-language-editors="fr"]))
          |> Enum.to_list()

        assert LazyHTML.text(outside) =~ "FR"
        assert title_of(html, ~s([data-language-editors="fr"] [title])) =~ "Cleo Rossi (FR)"
      else
        assert_fallback(html)
      end
    end

    test "a trashed post shows nobody" do
      html = row([person("u-anna", "Anna Tamm", "en-US")], trashed: true)

      assert count(html, "[data-language-editors]") == 0
      assert count(html, "[data-post-editors]") == 0
    end

    test "a post in one language (no line) has the faces beside the title" do
      html = row([person("u-anna", "Anna Tamm", "en-US")], languages: Enum.take(languages(), 1))

      assert count(html, "[data-language-editors]") == 0
      assert count(html, "[data-post-editors]") == 1
      assert title_of(html, "[data-post-editors] [title]") =~ "Anna Tamm (EN-US)"
    end
  end

  # An older core: today's faces after the title, with "editing now" and
  # each person's languages in the tooltip.
  defp assert_fallback(html) do
    assert count(html, "[data-language-editors]") == 0
    assert count(html, "[data-post-editors]") == 1
    assert html =~ "editing now"
    assert title_of(html, "[data-post-editors] [title]") =~ ~r/\(([A-Z-]+)\)/
  end

  test "on a one-language site the faces sit beside the title, without words" do
    html =
      row([person("u-anna", "Anna Tamm", "en-US")], show_languages: false, languages: [])

    assert count(html, "[data-post-languages]") == 0
    assert count(html, "[data-post-editors]") == 1
    refute html =~ "editing now"
    assert title_of(html, "[data-post-editors] [title]") == "Anna Tamm is editing"
  end

  describe "PostEditors" do
    test "post_people/2 gives one entry per person and language, with the user row" do
      editors = %{
        by_post: %{
          "p1" => [
            %{user_uuid: "u1", user_name: "Anna", user_email: "a@x.test", language: "en"},
            %{user_uuid: "u1", user_name: "Anna", user_email: "a@x.test", language: "it"}
          ]
        },
        users: %{"u1" => %{email: "anna@x.test"}}
      }

      assert [
               %{uuid: "u1", name: "Anna", language: "en", user: %{email: "anna@x.test"}},
               %{language: "it"}
             ] = PostEditors.post_people(editors, "p1")

      assert PostEditors.post_people(editors, "other") == []
    end

    test "outside_languages/2 groups who is in a language not on the line" do
      people = [
        person("u1", "Anna", "fr"),
        person("u2", "Boris", "FR"),
        person("u3", "Cleo", "en"),
        person("u4", "Dan", nil)
      ]

      assert [{nil, [%{uuid: "u4"}]}, {"fr", [%{uuid: "u1"}, %{uuid: "u2"}]}] =
               PostEditors.outside_languages(people, ["en", "it"])
    end
  end
end
