defmodule PhoenixKit.Modules.Publishing.Web.ListingFeaturedLiveTest do
  @moduledoc """
  Featured posts on the group's post list: the row's star (`data-post-featured`)
  and the row menu's Feature / Unfeature (`set_featured`), both following the
  version readers see — the live one, else the newest revision — and the
  post's overview page.
  """

  use PhoenixKitPublishing.LiveCase

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.PublishingVersion
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKit.Settings
  alias PhoenixKitPublishing.Test.Repo

  setup do
    # The saves stamp `updated_by_uuid`, a foreign key: the scope's user
    # must exist.
    Repo.query!(
      """
      INSERT INTO phoenix_kit_users (uuid, email, hashed_password, first_name, inserted_at, updated_at)
      VALUES ($1::uuid, 'test@example.com', 'x', 'Test', now(), now())
      ON CONFLICT DO NOTHING
      """,
      [Ecto.UUID.dump!("019cce93-0000-7000-8000-000000000001")]
    )

    {:ok, _} = Settings.update_boolean_setting("languages_enabled", false)
    {:ok, group} = Groups.add_group("Feat #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, post} =
      Posts.create_post(group["slug"], %{title: "Getting started", slug: "getting-started"})

    %{group: group, slug: group["slug"], post: post}
  end

  defp listing(conn, slug, scope \\ fake_scope()) do
    {:ok, view, _html} =
      conn
      |> put_test_scope(scope)
      |> live("/admin/publishing/#{slug}")

    view
  end

  defp row(post), do: "tr[data-post-row='#{post.uuid}']"
  defp menu(post), do: "#post-menu-#{post.uuid}-content"

  defp toggle(post, dir),
    do: menu(post) <> " button[phx-click=set_featured][data-post-feature-toggle=#{dir}]"

  defp featured?(post, version) do
    post.uuid |> DBStorage.get_version(version) |> PublishingVersion.get_featured()
  end

  defp set_version_featured(slug, post, version, value) do
    {:ok, fresh} = Publishing.read_post_by_uuid(post.uuid, nil, version)
    {:ok, _} = Publishing.update_post(slug, fresh, %{"featured" => value}, publish: false)
  end

  test "a post that is not featured has no star, and its menu offers Feature", ctx do
    view = listing(ctx.conn, ctx.slug)

    refute has_element?(view, row(ctx.post) <> " [data-post-featured]")
    assert has_element?(view, toggle(ctx.post, "on") <> "[phx-value-featured=true]", "Feature")
    # The action's icon is what the post will look like afterwards: Feature
    # an outline star (filled once featured), Unfeature the filled one.
    assert has_element?(view, toggle(ctx.post, "on") <> " .hero-star")
    refute has_element?(view, toggle(ctx.post, "on") <> " .hero-star-solid")
    refute has_element?(view, toggle(ctx.post, "off"))
  end

  test "a draft-only post is featured and unfeatured from the menu, on its newest version",
       ctx do
    view = listing(ctx.conn, ctx.slug)

    view |> element(toggle(ctx.post, "on")) |> render_click()

    assert featured?(ctx.post, 1)
    assert render(view) =~ "Post featured"

    assert has_element?(
             view,
             row(ctx.post) <> " [data-post-featured].text-warning .hero-star-solid"
           )

    assert has_element?(
             view,
             toggle(ctx.post, "off") <> "[phx-value-featured=false]",
             "Unfeature"
           )

    assert has_element?(view, toggle(ctx.post, "off") <> " .hero-star-solid")

    assert_activity_logged("publishing.post.updated", resource_uuid: ctx.post.uuid)

    view |> element(toggle(ctx.post, "off")) |> render_click()

    refute featured?(ctx.post, 1)
    assert render(view) =~ "Post no longer featured"
    refute has_element?(view, row(ctx.post) <> " [data-post-featured]")
    assert has_element?(view, toggle(ctx.post, "on"))
  end

  test "a published post with a newer draft follows its live version", ctx do
    :ok = Versions.publish_version(ctx.slug, ctx.post.uuid, 1)
    {:ok, _} = Versions.create_version_from(ctx.slug, ctx.post.uuid, 1)

    # The newest revision is featured, the live one is not: no star.
    set_version_featured(ctx.slug, ctx.post, 2, true)
    view = listing(ctx.conn, ctx.slug)
    refute has_element?(view, row(ctx.post) <> " [data-post-featured]")

    view |> element(toggle(ctx.post, "on")) |> render_click()

    assert featured?(ctx.post, 1)
    # The draft revision keeps its own value.
    assert featured?(ctx.post, 2)
    assert has_element?(view, row(ctx.post) <> " [data-post-featured]")

    # The live version featured, the draft not: the star still shows.
    set_version_featured(ctx.slug, ctx.post, 2, false)
    render_click(view, "refresh", %{})
    assert has_element?(view, row(ctx.post) <> " [data-post-featured]")

    view |> element(toggle(ctx.post, "off")) |> render_click()
    refute featured?(ctx.post, 1)
    refute featured?(ctx.post, 2)
  end

  test "a trashed post has no Feature item, and a crafted event changes nothing", ctx do
    {:ok, _} = Posts.trash_post(ctx.slug, ctx.post.uuid)
    view = listing(ctx.conn, ctx.slug)
    render_click(view, "switch_post_view", %{"tab" => "trashed"})
    render(view)

    assert has_element?(view, menu(ctx.post) <> " button[phx-click=restore_post]")
    refute has_element?(view, menu(ctx.post) <> " [phx-click=set_featured]")

    html = render_click(view, "set_featured", %{"uuid" => ctx.post.uuid, "featured" => "true"})

    assert html =~ "Couldn&#39;t change whether this post is featured."
    refute featured?(ctx.post, 1)
  end

  test "a malformed set_featured event is ignored", ctx do
    view = listing(ctx.conn, ctx.slug)

    for params <- [
          %{},
          %{"uuid" => ctx.post.uuid},
          %{"featured" => "true"},
          %{"uuid" => 1, "featured" => "true"}
        ] do
      render_click(view, "set_featured", params)
    end

    assert Process.alive?(view.pid)
    refute featured?(ctx.post, 1)
  end

  # The version is chosen before the post lock is taken: one published in
  # between is the one readers see by the time the flag is written.
  describe "the version readers see, checked under the post lock" do
    alias PhoenixKit.Modules.Publishing.Web.Listing

    test "a version published since it was chosen is refused", ctx do
      {:ok, _} = Versions.create_version_from(ctx.slug, ctx.post.uuid, 1)
      # Chosen: v2, the newest (nothing is live).
      {:ok, chosen} = Publishing.read_post_by_uuid(ctx.post.uuid)
      assert chosen.version == 2
      # Then v1 is published.
      :ok = Versions.publish_version(ctx.slug, ctx.post.uuid, 1)

      assert {:error, :version_moved} =
               Publishing.update_post(ctx.slug, chosen, %{"featured" => true}, %{
                 publish: false,
                 locked_check: &Listing.readers_version_check/2
               })

      refute featured?(ctx.post, 2)

      # Re-chosen, the live one passes.
      {:ok, chosen} = Publishing.read_post_by_uuid(ctx.post.uuid)
      assert chosen.version == 1

      assert {:ok, _} =
               Publishing.update_post(ctx.slug, chosen, %{"featured" => true}, %{
                 publish: false,
                 locked_check: &Listing.readers_version_check/2
               })

      assert featured?(ctx.post, 1)
    end

    test "with nothing live, a newer version made since is refused", ctx do
      {:ok, chosen} = Publishing.read_post_by_uuid(ctx.post.uuid)
      assert chosen.version == 1
      {:ok, _} = Versions.create_version_from(ctx.slug, ctx.post.uuid, 1)

      assert {:error, :version_moved} =
               Publishing.update_post(ctx.slug, chosen, %{"featured" => true}, %{
                 publish: false,
                 locked_check: &Listing.readers_version_check/2
               })
    end

    test "a trashed post is still refused", ctx do
      {:ok, chosen} = Publishing.read_post_by_uuid(ctx.post.uuid)
      {:ok, _} = Posts.trash_post(ctx.slug, ctx.post.uuid)

      assert {:error, :post_trashed} =
               Publishing.update_post(ctx.slug, chosen, %{"featured" => true}, %{
                 publish: false,
                 locked_check: &Listing.readers_version_check/2
               })
    end
  end

  test "a viewer without the publishing key is refused", ctx do
    view = listing(ctx.conn, ctx.slug, fake_scope(permissions: []))

    html = render_click(view, "set_featured", %{"uuid" => ctx.post.uuid, "featured" => "true"})

    assert html =~ "You don&#39;t have permission to change posts."
    refute featured?(ctx.post, 1)
  end

  test "a post of another group is not changed", ctx do
    {:ok, other} = Groups.add_group("Other #{System.unique_integer([:positive])}", mode: "slug")
    {:ok, stranger} = Posts.create_post(other["slug"], %{title: "Elsewhere", slug: "elsewhere"})
    view = listing(ctx.conn, ctx.slug)

    render_click(view, "set_featured", %{"uuid" => stranger.uuid, "featured" => "true"})

    refute featured?(stranger, 1)
  end

  test "with Highlight featured posts off, the star, the menu and the flash say so", ctx do
    {:ok, _} = Groups.update_group(ctx.slug, %{"featured_enabled" => false})
    view = listing(ctx.conn, ctx.slug)
    note = "is off in the group&#39;s settings"

    assert view |> element(toggle(ctx.post, "on")) |> render() =~ note

    html = view |> element(toggle(ctx.post, "on")) |> render_click()

    assert featured?(ctx.post, 1)
    assert html =~ "Post featured"
    assert html =~ note
    # Dimmed: readers see nothing different.
    assert has_element?(view, row(ctx.post) <> " [data-post-featured].text-base-content\\/40")
    assert view |> element(row(ctx.post) <> " [data-post-featured]") |> render() =~ note
  end

  test "the overview page marks a featured post", ctx do
    {:ok, view, _html} =
      ctx.conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{ctx.slug}/#{ctx.post.uuid}")

    refute has_element?(view, "[data-post-featured]")

    set_version_featured(ctx.slug, ctx.post, 1, true)

    {:ok, view, _html} =
      build_conn()
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{ctx.slug}/#{ctx.post.uuid}")

    assert has_element?(view, "[data-post-featured]", "Featured")
  end
end
