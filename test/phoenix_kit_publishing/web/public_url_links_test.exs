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

  # `RouterDispatch` does not serve a group on one of core's segments, so a
  # link there would open core's page.
  test "a group on one of core's route segments has no public address of its own" do
    assert PublicUrl.group_url("users", "en", mode: :own) == nil
    assert PublicUrl.post_url("users", post(), "en", mode: :own) == nil
    assert is_binary(PublicUrl.group_url("news", "en", mode: :own))

    assert PublicUrl.group_url("users", "en", mode: {:hook, PublicUrlHook}) == "/choir/users/"
  end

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

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKit.Settings
  alias PhoenixKitPublishing.Test.PublicUrlHook
  alias PhoenixKitPublishing.Test.Repo, as: TestRepo

  @ann "019cce93-0000-7000-8000-0000000c0aa1"
  @ben "019cce93-0000-7000-8000-0000000c0bb2"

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

      view = editor(conn, group, post)
      assert has_element?(view, "#editor-glance-path", "/#{group["slug"]}/choir-master")
      assert render(view) =~ "View Public"

      assert conn
             |> mount("/admin/publishing")
             |> has_element?("a[aria-label='View public site']")
    end
  end

  describe "the editor's Public URL follows the slug" do
    setup do
      for {uuid, email} <- [{@ann, "ann-url@example.com"}, {@ben, "ben-url@example.com"}] do
        TestRepo.query!(
          """
          INSERT INTO phoenix_kit_users (uuid, email, first_name, hashed_password, inserted_at, updated_at)
          VALUES ($1::uuid, $2, 'X', 'x', now(), now())
          ON CONFLICT (email) DO NOTHING
          """,
          [Ecto.UUID.dump!(uuid), email]
        )
      end

      :ok
    end

    defp public_url_of(view), do: :sys.get_state(view.pid).socket.assigns.public_url

    defp editor_as(conn, group, post, user_uuid) do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope(user_uuid: user_uuid))
        |> live("/admin/publishing/#{group["slug"]}/#{post.uuid}/edit")

      view
    end

    test "after a save that settles another slug", %{conn: conn, group: group, post: post} do
      {:ok, _} = Settings.update_boolean_setting("languages_enabled", true)

      {:ok, _} =
        Settings.update_json_setting("languages_config", %{
          "languages" => [
            %{"code" => "en", "name" => "English", "is_default" => true, "is_enabled" => true},
            %{"code" => "de", "name" => "German", "is_default" => false, "is_enabled" => true}
          ]
        })

      {:ok, _} = Publishing.add_language_to_post(group["slug"], post.uuid, "de", 1)
      {:ok, german} = Publishing.read_post_by_uuid(post.uuid, "de", 1)

      {:ok, _} =
        Publishing.update_post(group["slug"], german, %{"title" => "Chor", "url_slug" => "chor"},
          publish: false
        )

      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope(user_uuid: @ann))
        |> live("/admin/publishing/#{group["slug"]}/#{post.uuid}/edit?lang=de&v=1")

      # An emptied url_slug saves as the title's.
      render_change(view, "update_meta", %{"title" => "Chorleiter", "_target" => ["title"]})
      render_change(view, "update_meta", %{"url_slug" => "", "_target" => ["url_slug"]})
      _ = render_click(view, "save", %{})

      assert :sys.get_state(view.pid).socket.assigns.post.url_slug == "chorleiter"
      assert public_url_of(view) =~ "/chorleiter"
    end

    test "after regenerating the slug", %{conn: conn, group: group, post: post} do
      view = editor_as(conn, group, post, @ann)
      render_change(view, "update_meta", %{"title" => "Choir leader", "_target" => ["title"]})
      _ = render_click(view, "regenerate_slug", %{})

      assert :sys.get_state(view.pid).socket.assigns.form["slug"] == "choir-leader"
      assert public_url_of(view) =~ "/#{group["slug"]}/choir-leader"
    end

    test "after a colleague renames the slug", %{conn: conn, group: group, post: post} do
      ann = editor_as(conn, group, post, @ann)
      ben = editor_as(build_conn(), group, post, @ben)

      render_change(ben, "update_meta", %{"slug" => "moved-master", "_target" => ["slug"]})
      _ = render_click(ben, "save", %{})
      assert :sys.get_state(ben.pid).socket.assigns.post.slug == "moved-master"
      _ = render(ann)

      assert :sys.get_state(ann.pid).socket.assigns.post.slug == "moved-master"
      assert public_url_of(ann) =~ "/#{group["slug"]}/moved-master"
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
      view = editor(conn, group, post)
      html = render(view)
      refute has_element?(view, "#editor-glance-path")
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
      assert has_element?(view, "#editor-glance-path", url)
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

      view = editor(conn, group, post)
      refute has_element?(view, "#editor-glance-path")
      refute render(view) =~ "View Public"
    end

    test "public pages on still use the hook", %{conn: conn, group: group, post: post} do
      {:ok, _} = Settings.update_boolean_setting("publishing_public_enabled", true)
      view = listing(conn, group)
      url = "https://choir.example/#{group["slug"]}/choir-master/"
      assert has_element?(view, row(post) <> " a[data-post-public-link][href='#{url}']")
    end
  end
end
