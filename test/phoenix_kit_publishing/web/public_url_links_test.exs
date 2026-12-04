defmodule PhoenixKitPublishing.Test.PublicUrlHook do
  @moduledoc false
  @behaviour PhoenixKit.Modules.Publishing.PublicUrl

  # Answers come from the app env so the LiveView process (not the test
  # process) sees them: `:post` / `:group` set to `:slug` (built from the
  # handed-in slug), `nil`, `:raise` or any literal.
  @impl true
  def post_url(post, language, group_slug) do
    send_seen({:post_url, post, language, group_slug})

    case answer(:post) do
      :slug -> "https://choir.example/#{group_slug}/#{post.url_slug}/"
      :raise -> raise "hook failure"
      other -> other
    end
  end

  @impl true
  def group_url(group_slug, language) do
    send_seen({:group_url, group_slug, language})

    case answer(:group) do
      :slug -> "/choir/#{group_slug}/"
      :raise -> raise "hook failure"
      other -> other
    end
  end

  defp answer(key),
    do:
      :phoenix_kit_publishing
      |> Application.get_env(:public_url_test_answers, [])
      |> Keyword.get(key, :slug)

  defp send_seen(message) do
    case Application.get_env(:phoenix_kit_publishing, :public_url_test_pid) do
      pid when is_pid(pid) -> send(pid, message)
      _ -> :ok
    end
  end
end

defmodule PhoenixKit.Modules.Publishing.PublicUrlTest do
  @moduledoc """
  `PublicUrl` without a LiveView: the three modes, the hook's guards and
  `absolute/2`.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.PublicUrl
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML
  alias PhoenixKitPublishing.Test.PublicUrlHook

  setup do
    on_exit(fn ->
      Application.delete_env(:phoenix_kit_publishing, :public_url)
      Application.delete_env(:phoenix_kit_publishing, :public_url_test_answers)
    end)
  end

  defp post,
    do: %{
      mode: "slug",
      slug: "choir-master",
      url_slug: nil,
      language_slugs: %{"en" => "choir-master-en"},
      metadata: %{status: "published"}
    }

  test "absolute/2 prefixes paths only" do
    assert PublicUrl.absolute("/a/b", "https://site.test") == "https://site.test/a/b"
    assert PublicUrl.absolute("/a/b", nil) == "/a/b"
    assert PublicUrl.absolute("https://x.test/a", "https://site.test") == "https://x.test/a"
    assert PublicUrl.absolute("//cdn.test/a", "https://site.test") == "//cdn.test/a"
    assert PublicUrl.absolute(nil, "https://site.test") == nil
  end

  test ":none answers nil, :own answers Publishing's own path" do
    assert PublicUrl.post_url("choir", post(), "en", mode: :none) == nil
    assert PublicUrl.group_url("choir", "en", mode: :none) == nil

    assert Publishing.public_post_url("choir", post(), "en", mode: :own) ==
             PublishingHTML.build_post_url("choir", post(), "en")

    assert Publishing.public_group_url("choir", "en", mode: :own) ==
             PublishingHTML.group_listing_path("en", "choir")
  end

  test "a configured hook wins and gets the stored per-language slug" do
    Application.put_env(:phoenix_kit_publishing, :public_url, PublicUrlHook)

    assert PublicUrl.mode() == {:hook, PublicUrlHook}

    assert Publishing.public_post_url("choir", post(), "en") ==
             "https://choir.example/choir/choir-master-en/"

    assert Publishing.public_group_url("choir", "en") == "/choir/choir/"
  end

  test "the slug handed to the hook falls back to the post slug, never the title" do
    Application.put_env(:phoenix_kit_publishing, :public_url, PublicUrlHook)
    bare = %{mode: "slug", slug: "stored-slug", metadata: %{title: "A Different Title"}}

    assert Publishing.public_post_url("g", bare, nil) == "https://choir.example/g/stored-slug/"
    assert Publishing.public_post_url("g", bare, "en") == "https://choir.example/g/stored-slug/"
  end

  test "a nil, blank, wrong-typed or raising answer is no link" do
    Application.put_env(:phoenix_kit_publishing, :public_url, PublicUrlHook)

    for answer <- [nil, "", 42, :raise] do
      Application.put_env(:phoenix_kit_publishing, :public_url_test_answers,
        post: answer,
        group: answer
      )

      capture_log(fn ->
        assert Publishing.public_post_url("g", post(), "en") == nil
        assert Publishing.public_group_url("g", "en") == nil
      end)
    end
  end

  test "a hook that is not a module with both callbacks is ignored" do
    Application.put_env(:phoenix_kit_publishing, :public_url, String)

    capture_log(fn -> assert PublicUrl.hook() == nil end)
    assert PublicUrl.mode() in [:own, :none]
  end
end

defmodule PhoenixKit.Modules.Publishing.Web.PublicUrlLinksTest do
  @moduledoc """
  The admin's public links (editor, group list header and rows, group
  cards, post overview) follow `PublicUrl`: none while public pages are off
  and no hook is set, the hook's address when one is, today's links when
  public pages are on.
  """

  use PhoenixKitPublishing.LiveCase

  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKit.Settings
  alias PhoenixKitPublishing.Test.PublicUrlHook

  setup do
    {:ok, _} = Settings.update_boolean_setting("languages_enabled", false)
    {:ok, group} = Groups.add_group("Choir #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, post} =
      Posts.create_post(group["slug"], %{title: "Choir master", slug: "choir-master"})

    :ok = Versions.publish_version(group["slug"], post.uuid, 1)

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_publishing, :public_url)
      Application.delete_env(:phoenix_kit_publishing, :public_url_test_answers)
      # The settings cache outlives the sandbox: leave the default behind.
      Settings.update_boolean_setting("publishing_public_enabled", true)
    end)

    %{group: group, post: post}
  end

  defp off(_ctx), do: public_off()

  defp public_off do
    {:ok, _} = Settings.update_boolean_setting("publishing_public_enabled", false)
    :ok
  end

  defp mount(conn, path) do
    {:ok, view, _html} = conn |> put_test_scope(fake_scope()) |> live(path)
    view
  end

  defp listing(conn, group), do: mount(conn, "/admin/publishing/#{group["slug"]}")

  defp editor(conn, group, post),
    do: mount(conn, "/admin/publishing/#{group["slug"]}/#{post.uuid}/edit")

  defp show(conn, group, post), do: mount(conn, "/admin/publishing/#{group["slug"]}/#{post.uuid}")

  defp row(post), do: "tr[data-post-row='#{post.uuid}']"

  describe "public pages on, no hook" do
    test "the links point at Publishing's own pages", %{conn: conn, group: group, post: post} do
      view = listing(conn, group)

      assert has_element?(
               view,
               row(post) <> " a[data-post-public-link][href$='/#{group["slug"]}/choir-master']"
             )

      assert has_element?(
               view,
               "[data-group-actions] a[data-group-public-link][href$='/#{group["slug"]}']"
             )

      html = conn |> editor(group, post) |> render()
      assert html =~ "Public URL"
      assert html =~ "View Public"

      assert conn
             |> mount("/admin/publishing")
             |> has_element?("a[aria-label='View public site']")
    end
  end

  describe "public pages off, no hook" do
    setup :off

    test "the post list shows no public links", %{conn: conn, group: group, post: post} do
      view = listing(conn, group)
      assert has_element?(view, row(post))
      refute has_element?(view, "a[data-post-public-link]")
      refute has_element?(view, "a[data-group-public-link]")
    end

    test "the editor shows no Public URL and no View Public", %{
      conn: conn,
      group: group,
      post: post
    } do
      html = conn |> editor(group, post) |> render()
      refute html =~ "Public URL"
      refute html =~ "View Public"
      refute html =~ "/#{group["slug"]}/choir-master"
    end

    test "the group cards show no Public button", %{conn: conn, group: group} do
      view = mount(conn, "/admin/publishing")
      assert render(view) =~ group["name"]
      refute has_element?(view, "a[aria-label='View public site']")
      refute has_element?(view, "[data-public-disabled]")
    end

    test "the post overview links no public page", %{conn: conn, group: group, post: post} do
      html = conn |> show(group, post) |> render()
      assert html =~ "choir-master"
      refute html =~ ~s(href="/#{group["slug"]}/choir-master")
    end
  end

  describe "a host hook" do
    setup do
      public_off()
      Application.put_env(:phoenix_kit_publishing, :public_url, PublicUrlHook)
      :ok
    end

    test "the post list links the hook's addresses", %{conn: conn, group: group, post: post} do
      view = listing(conn, group)
      url = "https://choir.example/#{group["slug"]}/choir-master/"
      assert has_element?(view, row(post) <> " a[data-post-public-link][href='#{url}']")
      assert render(view) =~ url

      assert has_element?(
               view,
               "[data-group-actions] a[data-group-public-link][href$='/choir/#{group["slug"]}/']"
             )
    end

    test "the editor shows the hook's address", %{conn: conn, group: group, post: post} do
      url = "https://choir.example/#{group["slug"]}/choir-master/"
      view = editor(conn, group, post)
      html = render(view)
      assert html =~ "Public URL"
      assert html =~ url
      assert has_element?(view, "a[href='#{url}']", "View Public")
    end

    test "a nil answer hides the links", %{conn: conn, group: group, post: post} do
      Application.put_env(:phoenix_kit_publishing, :public_url_test_answers,
        post: nil,
        group: nil
      )

      view = listing(conn, group)
      assert has_element?(view, row(post))
      refute has_element?(view, "a[data-post-public-link]")
      refute has_element?(view, "a[data-group-public-link]")

      html = conn |> editor(group, post) |> render()
      refute html =~ "Public URL"
      refute html =~ "View Public"
    end

    test "public pages on still use the hook", %{conn: conn, group: group, post: post} do
      {:ok, _} = Settings.update_boolean_setting("publishing_public_enabled", true)
      view = listing(conn, group)
      url = "https://choir.example/#{group["slug"]}/choir-master/"
      assert has_element?(view, row(post) <> " a[data-post-public-link][href='#{url}']")
    end
  end
end
