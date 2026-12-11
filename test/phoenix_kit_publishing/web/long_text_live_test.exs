defmodule PhoenixKit.Modules.Publishing.Web.LongTextLiveTest do
  @moduledoc """
  User text that cannot widen an admin page: a single very long word in a
  group, category or post name, a slug, an access note. Each element holding
  such text carries its protection — `wrap-anywhere` where it may wrap,
  `truncate` (with the full value as its `title`) where it must stay on one
  line, `min-w-0` on the flex or grid child around it. The classes are what
  a browser needs; the stress script on pk3 checks the rendered widths.
  """

  use PhoenixKitPublishing.LiveCase, async: false

  alias PhoenixKit.Modules.Publishing.Categories
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.PostAccess
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKit.Modules.Publishing.Web.ProjectDocsLive
  alias PhoenixKit.Settings

  @word String.duplicate("Supercalifragilistic", 7)

  setup %{conn: conn} do
    {:ok, _} = Settings.update_boolean_setting("languages_enabled", false)

    {:ok, group} =
      Groups.add_group("Long #{System.unique_integer([:positive])} " <> @word, mode: "slug")

    slug = group["slug"]

    {:ok, category} =
      Categories.create_category(slug, %{
        "name" => @word,
        "slug" => "c-" <> String.downcase(String.slice(@word, 0, 120))
      })

    {:ok, post} = Posts.create_post(slug, %{title: @word, slug: "long-post", content: "Body"})
    {:ok, _} = Categories.replace_post_categories(post.uuid, [category.uuid])

    %{
      conn: put_test_scope(conn, fake_scope()),
      group: group,
      slug: slug,
      category: category,
      post: post
    }
  end

  test "categories page: the name wraps anywhere, the slug is one cut line with a hover title",
       %{conn: conn, slug: slug, category: category} do
    {:ok, view, _html} = live(conn, "/admin/publishing/categories/#{slug}")

    assert has_element?(view, "div.min-w-0 > [data-category-name].min-w-0.wrap-anywhere", @word)

    assert has_element?(
             view,
             "[data-category-slug].truncate[title='#{category.slug}']",
             category.slug
           )
  end

  test "editor: a filed category's chip stays in the column, its name cut with the full one on hover",
       %{conn: conn, slug: slug, post: post} do
    {:ok, view, _html} = live(conn, "/admin/publishing/#{slug}/#{post.uuid}/edit")

    assert has_element?(
             view,
             "[data-category-chip].max-w-full.min-w-0[title='#{@word}'] span.min-w-0.truncate",
             @word
           )
  end

  test "access panel: a long note wraps beside the rule's buttons", %{
    conn: conn,
    slug: slug,
    post: post
  } do
    {:ok, _} = PostAccess.add_rule({:post, post.uuid}, %{"kind" => "signed_in", "note" => @word})
    {:ok, view, _html} = live(conn, "/admin/publishing/#{slug}/#{post.uuid}/edit")

    assert has_element?(
             view,
             "#post-access-panel [data-access-rule-text].min-w-0.wrap-anywhere",
             @word
           )

    assert has_element?(view, "#post-access-panel [data-access-summary].wrap-anywhere")
  end

  test "group settings: the back-link hint naming the group wraps anywhere", %{
    conn: conn,
    group: group
  } do
    {:ok, view, _html} = live(conn, "/admin/publishing/edit-group/#{group["slug"]}")
    assert has_element?(view, "[data-back-link-hint].wrap-anywhere", @word)
  end

  test "settings: the cache tables' group names wrap anywhere", %{conn: conn} do
    for tab <- ["listing_cache", "render_cache"] do
      {:ok, view, _html} = live(conn, "/admin/settings/publishing?tab=#{tab}")
      assert has_element?(view, "td[data-group-name].wrap-anywhere", @word)
    end
  end

  test "preview: the title wraps anywhere and each breadcrumb is one cut line", %{
    conn: conn,
    slug: slug,
    post: post
  } do
    {:ok, view, _html} = live(conn, "/admin/publishing/#{slug}/#{post.uuid}/preview")

    assert has_element?(view, "article.post-container h1[data-post-title].wrap-anywhere", @word)
    assert has_element?(view, ".breadcrumbs li.min-w-0 span.truncate[title]")
  end

  test "post list: a truncated title keeps the full title on hover", %{
    conn: conn,
    slug: slug,
    post: post
  } do
    {:ok, view, _html} = live(conn, "/admin/publishing/#{slug}")

    assert has_element?(
             view,
             "[data-post-row='#{post.uuid}'] [data-post-title].min-w-0[title='#{@word}']"
           )
  end

  test "projects Docs tab: the group and entry names are cut lines with hover titles", %{
    conn: conn,
    slug: slug,
    post: post
  } do
    :ok = Versions.publish_version(slug, post.uuid, 1)

    {:ok, _view, html} =
      live_isolated(conn, ProjectDocsLive,
        session: %{"project_uuid" => nil, "config" => %{"group_slug" => slug}}
      )

    doc = LazyHTML.from_fragment(html)
    assert [_] = doc |> LazyHTML.query("h3.truncate[title*='#{@word}']") |> Enum.to_list()
    assert [_] = doc |> LazyHTML.query("a.truncate.min-w-0[title='#{@word}']") |> Enum.to_list()
  end
end
