defmodule PhoenixKit.Modules.Publishing.Web.QueryBudgetTest do
  @moduledoc """
  Pins how many database queries the main pages run, so a slow page cannot
  creep back unnoticed. On a host whose database sits a network hop away
  every query is a round trip, so the count is what the page costs.

  Each page is loaded once to warm the caches (the settings cache, the
  listing cache, the render cache), then measured: a production node serves
  almost every request warm. The settings cache is started for this module,
  as core's supervisor starts it in production; the rest of the suite runs
  without it.

  An admin page is measured in its two halves, the dead render (the first
  HTTP response) and the connected mount (the LiveView after the socket
  joins). The budgets leave a little headroom over the measured counts;
  a failure prints the queries grouped by table (`PK_QUERY_TRACE=1` adds
  the module's frames each came from). `PK_QUERY_REPORT=1` prints every
  count.

  The fixture has two groups and a post with two versions and two
  languages, so a query run per group, per version or per language shows
  up as a count over budget. Measured when the budgets were set (dead /
  connected): index 1 / 3, group post list 1 / 12 (the connected mount's
  share includes the stale-post sweep, which runs in a task), editor 12 /
  15 and 12 per language or version switch, settings 1 / 1, post overview
  7 / 7; public listing 1, post 6, feed 1.
  """

  use PhoenixKitPublishing.LiveCase, async: false

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKit.Settings
  alias PhoenixKitPublishing.QueryCounter

  setup do
    start_supervised!(
      Supervisor.child_spec({PhoenixKit.Cache, name: :settings}, id: :query_budget_settings)
    )

    # The render cache, as `Publishing.children/0` starts it in production.
    start_supervised!(
      Supervisor.child_spec({PhoenixKit.Cache, name: :publishing_posts},
        id: :query_budget_render_cache
      )
    )

    {:ok, _} = Settings.update_boolean_setting("languages_enabled", true)
    {:ok, _} = Settings.update_boolean_setting("publishing_public_enabled", true)
    {:ok, _} = Settings.update_boolean_setting("publishing_feeds_enabled", true)

    {:ok, _} =
      Settings.update_json_setting("languages_config", %{
        "languages" => [
          %{
            "code" => "en-US",
            "name" => "English",
            "is_default" => true,
            "is_enabled" => true,
            "position" => 0
          },
          %{
            "code" => "de-DE",
            "name" => "German",
            "is_default" => false,
            "is_enabled" => true,
            "position" => 1
          }
        ]
      })

    {:ok, group} = Groups.add_group("Budget Blog", mode: "slug")
    slug = group["slug"]

    posts =
      for n <- 1..3 do
        {:ok, post} =
          Posts.create_post(slug, %{
            title: "Budget Post #{n}",
            slug: "budget-post-#{n}",
            content: "Body #{n} about #elixir.\n\n## Heading\n\nMore text."
          })

        :ok = Versions.publish_version(slug, post.uuid, 1)
        post
      end

    first = hd(posts)
    {:ok, _} = Publishing.add_language_to_post(slug, first.uuid, "de-DE", 1)
    {:ok, german} = Publishing.read_post_by_uuid(first.uuid, "de-DE", 1)

    {:ok, _} =
      Publishing.update_post(slug, german, %{"title" => "Budget Beitrag", "content" => "Text."})

    {:ok, current} = Publishing.read_post_by_uuid(first.uuid, "en-US", 1)
    {:ok, _} = Publishing.create_new_version(slug, current)

    {:ok, ts_group} = Groups.add_group("Budget News", mode: "timestamp")
    {:ok, news} = Posts.create_post(ts_group["slug"], %{title: "News", content: "News body."})
    :ok = Versions.publish_version(ts_group["slug"], news.uuid, 1)

    %{slug: slug, uuid: first.uuid}
  end

  defp admin_conn, do: build_conn() |> put_test_scope(fake_scope())

  # Warm, then measure the dead render and the connected mount separately.
  defp measure_live(path) do
    {:ok, _view, _html} = live(admin_conn(), path)

    {conn, dead} = QueryCounter.collect(fn -> get(admin_conn(), path) end)
    {{:ok, view, _html}, connected} = QueryCounter.collect(fn -> live(conn) end)
    {view, dead, connected}
  end

  # Follows the canonical redirect first (the primary language's prefix), so
  # the page itself is measured.
  defp measure_public(path) do
    first = get(build_conn(), path)

    {path, first} =
      if first.status in [301, 302] do
        [location] = get_resp_header(first, "location")
        {location, get(build_conn(), location)}
      else
        {path, first}
      end

    {conn, queries} = QueryCounter.collect(fn -> get(build_conn(), path) end)
    assert conn.status == first.status
    {conn, queries}
  end

  defp report(name, queries) do
    if System.get_env("PK_QUERY_REPORT") == "1" do
      IO.puts("\n#{name}: #{length(queries)}\n#{QueryCounter.summary(queries)}")
    end

    length(queries)
  end

  defp within!(name, queries, budget) do
    count = report(name, queries)

    assert count <= budget,
           "#{name} ran #{count} queries, budget #{budget}:\n#{QueryCounter.summary(queries)}"
  end

  test "admin index", _ctx do
    {_view, dead, connected} = measure_live("/admin/publishing")
    within!("index dead render", dead, 2)
    within!("index connected mount", connected, 4)
  end

  test "group post list", %{slug: slug} do
    {_view, dead, connected} = measure_live("/admin/publishing/#{slug}")
    within!("listing dead render", dead, 2)
    within!("listing connected mount", connected, 15)
  end

  test "editor on an existing post, then a language and a version switch", ctx do
    path = "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=en-US&v=1"
    {view, dead, connected} = measure_live(path)
    within!("editor dead render", dead, 14)
    within!("editor connected mount", connected, 18)

    {_, lang_switch} =
      QueryCounter.collect(fn ->
        render_patch(view, "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=de-DE&v=1")
      end)

    within!("editor language switch", lang_switch, 14)

    {_, version_switch} =
      QueryCounter.collect(fn ->
        render_patch(view, "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=de-DE&v=2")
      end)

    within!("editor version switch", version_switch, 14)
  end

  test "settings page", _ctx do
    {_view, dead, connected} = measure_live("/admin/settings/publishing")
    within!("settings dead render", dead, 2)
    within!("settings connected mount", connected, 2)
  end

  test "post overview", ctx do
    {_view, dead, connected} = measure_live("/admin/publishing/#{ctx.slug}/#{ctx.uuid}")
    within!("post_show dead render", dead, 8)
    within!("post_show connected mount", connected, 8)
  end

  test "public group listing, post page and feed", %{slug: slug} do
    {conn, listing} = measure_public("/#{slug}")
    assert conn.status == 200
    within!("public listing", listing, 2)

    {conn, post} = measure_public("/#{slug}/budget-post-2")
    assert conn.status == 200
    within!("public post", post, 8)

    {conn, feed} = measure_public("/#{slug}/feed.xml")
    assert conn.status == 200
    within!("public feed", feed, 2)
  end
end
