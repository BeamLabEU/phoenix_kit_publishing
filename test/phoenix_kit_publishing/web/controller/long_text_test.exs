defmodule PhoenixKit.Modules.Publishing.Web.Controller.LongTextTest do
  @moduledoc """
  User text that cannot widen a public page: a group named with one
  150-character word, a 120-character category name, a 200-character post
  title and excerpt, an echoed search. Every listing layout and band style
  renders its cards as shrinkable grid/flex children (`min-w-0`) with titles
  and excerpts that break anywhere; category chips and filter buttons cut
  their name with an ellipsis (the full name in `title`); breadcrumbs are
  one cut line each. The stress script on pk3 checks the rendered widths.
  """

  # async: false — mutates the global publishing settings rows.
  use PhoenixKitPublishing.ConnCase, async: false

  alias PhoenixKit.Modules.Publishing.Categories
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Settings

  @word150 String.duplicate("Pneumonoultramicroscopic", 7) |> String.slice(0, 150)
  @word120 String.duplicate("Supercalifragilistic", 6)
  @title String.duplicate("Incomprehensibilities", 10)

  setup do
    {:ok, _} = Settings.update_boolean_setting("publishing_enabled", true)
    {:ok, _} = Settings.update_boolean_setting("publishing_public_enabled", true)
    {:ok, _} = Settings.update_boolean_setting("languages_enabled", false)
    {:ok, _} = Settings.update_setting("content_language", "en")

    {:ok, group} =
      Groups.add_group(@word150, mode: "slug", slug: "long-#{System.unique_integer([:positive])}")

    slug = group["slug"]

    {:ok, category} =
      Categories.create_category(slug, %{"name" => @word120, "slug" => "long-cat"})

    {:ok, post} =
      Posts.import_post(slug, %{
        title: @title,
        slug: "long-title",
        content: "Body " <> @title,
        excerpt: @title,
        featured: true,
        category_uuids: [category.uuid]
      })

    {:ok, _} =
      Groups.update_group(slug, %{
        "listing_show_categories" => "true",
        "listing_category_filter" => "true",
        "show_categories" => "true",
        "show_breadcrumbs" => "true",
        "search_enabled" => "true",
        "featured_enabled" => "true"
      })

    %{slug: slug, post: post}
  end

  defp q(html, selector), do: html |> LazyHTML.from_document() |> LazyHTML.query(selector)
  defp count(html, selector), do: html |> q(selector) |> Enum.count()

  test "a group named with one 150-character word: the heading breaks anywhere", %{
    conn: conn,
    slug: slug
  } do
    html = get(conn, "/#{slug}") |> html_response(200)

    assert [h1] =
             html
             |> q(".group-index-container.wrap-anywhere h1[data-group-name]")
             |> Enum.to_list()

    assert LazyHTML.text(h1) =~ @word150
    assert "wrap-anywhere" in classes(h1)
    # its flex child shrinks rather than pushing the row wider
    assert count(html, "header div.min-w-0 > h1[data-group-name]") == 1
  end

  test "every listing layout and band style keeps its cards shrinkable and their text breakable",
       %{conn: conn, slug: slug} do
    for {layout, style} <- [
          {"grid", "classic"},
          {"list", "cover"},
          {"minimal", "cover_panel"},
          {"grid", "minimal"},
          {"list", "top"}
        ] do
      {:ok, _} =
        Groups.update_group(slug, %{"listing_layout" => layout, "featured_style" => style})

      html = get(conn, "/#{slug}") |> html_response(200)
      label = "#{layout}/#{style}"

      # every post title on the page breaks anywhere
      titles = html |> q("h2, h3") |> Enum.filter(&(LazyHTML.text(&1) =~ @title))
      assert titles != [], label
      assert Enum.all?(titles, &("wrap-anywhere" in classes(&1))), label

      # every card / band article is a shrinkable grid/flex child
      articles = html |> q("article[data-post-date]") |> Enum.to_list()
      assert articles != [], label
      assert Enum.all?(articles, &("min-w-0" in classes(&1))), label

      # every category chip cuts its name, with the full name on hover
      chips = html |> q(".badge[data-category='long-cat']") |> Enum.to_list()
      assert chips != [], label

      for chip <- chips do
        assert "max-w-full" in classes(chip), label
        assert LazyHTML.attribute(chip, "title") |> List.first() =~ @word120, label
      end
    end
  end

  test "the excerpt breaks anywhere", %{conn: conn, slug: slug} do
    {:ok, _} =
      Groups.update_group(slug, %{"listing_layout" => "grid", "featured_enabled" => "false"})

    html = get(conn, "/#{slug}") |> html_response(200)

    assert html |> q("article p.wrap-anywhere") |> Enum.any?(&(LazyHTML.text(&1) =~ @title))
  end

  test "the category filter cuts a long name inside its button", %{conn: conn, slug: slug} do
    html = get(conn, "/#{slug}") |> html_response(200)

    assert [button] =
             html |> q("[data-category-filter] a[data-category='long-cat']") |> Enum.to_list()

    assert "max-w-full" in classes(button)

    assert count(
             html,
             "[data-category-filter] a[data-category='long-cat'] span.truncate[title='#{@word120}']"
           ) == 1
  end

  test "an echoed search query breaks anywhere", %{conn: conn, slug: slug} do
    query = String.duplicate("Searchterm", 30)
    html = get(conn, "/#{slug}?q=#{query}") |> html_response(200)

    assert [heading] =
             html |> q("h2[data-search-heading].min-w-0.wrap-anywhere") |> Enum.to_list()

    # the controller keeps the first 100 characters
    assert LazyHTML.text(heading) =~ String.slice(query, 0, 100)
  end

  test "the category archive heading breaks anywhere", %{conn: conn, slug: slug} do
    html = get(conn, "/#{slug}/category/long-cat") |> html_response(200)
    assert [heading] = html |> q("h2[data-term-heading].wrap-anywhere") |> Enum.to_list()
    assert LazyHTML.text(heading) =~ @word120
  end

  test "post page: the title breaks anywhere, breadcrumbs and chips are cut lines", %{
    conn: conn,
    slug: slug
  } do
    html = get(conn, "/#{slug}/long-title") |> html_response(200)

    assert count(html, "article.post-container h1[data-post-title].wrap-anywhere") == 1
    assert count(html, ".breadcrumbs li.min-w-0 .truncate[title='#{@word150}']") == 1

    assert count(
             html,
             "a[data-category='long-cat'].max-w-full[title='#{@word120}'] span.truncate"
           ) >= 1
  end

  defp classes(node) do
    node |> LazyHTML.attribute("class") |> List.first("") |> String.split()
  end
end
