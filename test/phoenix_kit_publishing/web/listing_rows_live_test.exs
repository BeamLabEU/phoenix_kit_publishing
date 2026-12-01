defmodule PhoenixKit.Modules.Publishing.Web.ListingRowsLiveTest do
  @moduledoc """
  The group's post list: the filter in the page header row, one compact row
  per post (`Listing.post_row/1`) and the row's meta line (last change and
  last editor, from `DBStorage.post_activity/1`).
  """

  use PhoenixKitPublishing.LiveCase

  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKit.Settings
  alias PhoenixKitPublishing.Test.Repo

  @editor "019cce93-0000-7000-8000-0000000000e1"

  # The author columns carry foreign keys, so the fixture needs a real row.
  defp insert_user(uuid, email) do
    Repo.query!(
      """
      INSERT INTO phoenix_kit_users (uuid, email, hashed_password, first_name, inserted_at, updated_at)
      VALUES ($1::uuid, $2, 'x', 'Mari', now(), now())
      ON CONFLICT (email) DO NOTHING
      """,
      [Ecto.UUID.dump!(uuid), email]
    )
  end

  defp set_post_author(post_uuid, user_uuid) do
    Repo.query!(
      "UPDATE phoenix_kit_publishing_posts SET created_by_uuid = $1::uuid WHERE uuid = $2::uuid",
      [Ecto.UUID.dump!(user_uuid), Ecto.UUID.dump!(post_uuid)]
    )
  end

  setup do
    {:ok, _} = Settings.update_boolean_setting("languages_enabled", false)
    {:ok, group} = Groups.add_group("List #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, post} =
      Posts.create_post(group["slug"], %{title: "Getting started", slug: "getting-started"})

    %{group: group, post: post}
  end

  defp listing(conn, group) do
    {:ok, view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{group["slug"]}")

    {view, html}
  end

  test "the filter sits in the page header, with the protected toggle", %{
    conn: conn,
    group: group
  } do
    {view, _html} = listing(conn, group)

    assert has_element?(view, "header [data-post-filters] form#post-search input[name=q]")
    assert has_element?(view, "header [data-post-filters] [data-protected-filter] input")
    # One filter, not a second copy under the header.
    assert view |> render() |> String.split("Filter posts…") |> length() == 2
  end

  test "each post is one row with its controls", %{conn: conn, group: group, post: post} do
    {view, _html} = listing(conn, group)

    row = "#post-list li[data-post-row='#{post.uuid}']"
    assert has_element?(view, row <> " a", "Getting started")
    assert has_element?(view, row <> " form#status-#{post.uuid}-draft select[name=status]")
    assert has_element?(view, row <> " button[phx-click=trash_post]")
    assert has_element?(view, row <> " [data-post-version]", "v1")
  end

  test "a saved slug-mode draft says when it changed, not 'Unsaved draft'", %{
    conn: conn,
    group: group,
    post: post
  } do
    {view, html} = listing(conn, group)

    refute html =~ "Unsaved draft"
    assert has_element?(view, "li[data-post-row='#{post.uuid}'] [data-post-updated] time")
  end

  test "the row names the post's last editor", %{conn: conn, group: group, post: post} do
    insert_user(@editor, "list-editor@example.com")
    set_post_author(post.uuid, @editor)

    {view, _html} = listing(conn, group)

    assert has_element?(view, "li[data-post-row='#{post.uuid}'] [data-post-editor]", "Mari")
  end

  test "the editor's face asks Gravatar only for a viewer who may see users", %{
    conn: conn,
    group: group,
    post: post
  } do
    insert_user(@editor, "list-editor@example.com")
    set_post_author(post.uuid, @editor)
    editor = "li[data-post-row='#{post.uuid}'] [data-post-editor]"

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope(permissions: ["publishing"]))
      |> live("/admin/publishing/#{group["slug"]}")

    refute view |> element(editor) |> render() =~ "gravatar"
    # A block avatar inside an inline wrapper is invalid HTML.
    assert has_element?(view, "li[data-post-row='#{post.uuid}'] div[data-post-editor]")

    {:ok, view, _html} =
      build_conn()
      |> put_test_scope(fake_scope(permissions: ["publishing", "users"]))
      |> live("/admin/publishing/#{group["slug"]}")

    assert view |> element(editor) |> render() =~ "gravatar"
  end

  test "a published post links its public address", %{conn: conn, group: group, post: post} do
    :ok = Versions.publish_version(group["slug"], post.uuid, 1)

    {view, _html} = listing(conn, group)

    assert has_element?(view, "li[data-post-row='#{post.uuid}'] a[data-post-public-link]")
    assert has_element?(view, "header a[data-group-public-link]")
  end

  test "an empty filter result says so", %{conn: conn, group: group} do
    {view, _html} = listing(conn, group)

    html =
      view |> element("form#post-search input[name=q]") |> render_change(%{"q" => "no such post"})

    assert html =~ "No posts match your filter"
  end

  describe "DBStorage.post_activity/1" do
    test "answers the latest change and the editor, else the creator", %{post: post} do
      assert %{updated_at: %DateTime{}, editor_uuid: nil} =
               DBStorage.post_activity([post.uuid])[post.uuid]

      insert_user(@editor, "list-editor@example.com")
      set_post_author(post.uuid, @editor)

      assert %{editor_uuid: @editor} = DBStorage.post_activity([post.uuid])[post.uuid]
    end

    test "takes a language row's later save as the post's last change", %{post: post} do
      later = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

      Repo.query!(
        """
        UPDATE phoenix_kit_publishing_contents c SET updated_at = $1
        FROM phoenix_kit_publishing_versions v
        WHERE c.version_uuid = v.uuid AND v.post_uuid = $2::uuid
        """,
        [later, Ecto.UUID.dump!(post.uuid)]
      )

      assert DBStorage.post_activity([post.uuid])[post.uuid].updated_at == later
    end

    test "answers an empty map for no posts" do
      assert DBStorage.post_activity([]) == %{}
    end
  end
end
