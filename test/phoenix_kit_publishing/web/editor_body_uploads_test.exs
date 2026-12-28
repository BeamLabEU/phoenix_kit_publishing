defmodule PhoenixKit.Modules.Publishing.Web.EditorBodyUploadsTest do
  @moduledoc """
  The drop area under the text (issue #73), with real files stored in a
  local bucket: a new post's first save while its pictures are on their way,
  a form open when they arrive, the limit of 20, and an upload that broke off.
  """

  use PhoenixKitPublishing.LiveCase, async: false

  import PhoenixKitPublishing.Test.MediaFixtures

  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Storage
  alias PhoenixKitPublishing.Test.Repo

  @leaf "leaf-command:content-editor"

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
       )

  setup %{conn: conn} do
    dir = Path.join(System.tmp_dir!(), "pk-body-uploads-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    # The bucket core's migrations seed writes to `priv/media`: every bucket of
    # this test writes to its own directory.
    {:ok, _} = Storage.create_bucket(%{name: "Test", provider: "local", endpoint: dir})
    Repo.update_all(Storage.Bucket, set: [endpoint: dir])

    slug = "body-uploads-#{System.unique_integer([:positive])}"
    {:ok, _} = Groups.add_group(slug, mode: "slug")
    user = user!()
    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))
    %{conn: conn, slug: slug}
  end

  # Trailing bytes keep the pictures apart: equal ones are one stored file.
  defp pictures(view, n) do
    entries =
      for i <- 1..n, do: %{name: "p#{i}.png", content: @png <> <<i>>, type: "image/png"}

    file_input(view, "#body-images-form", :body_images, entries)
  end

  defp edit(conn, slug) do
    {:ok, post} = Posts.create_post(slug, %{title: "P", slug: "p", content: "Body"})
    {:ok, view, _html} = live(conn, "/admin/publishing/#{slug}/#{post[:uuid]}/edit")
    view
  end

  defp assigns_of(view), do: :sys.get_state(view.pid).socket.assigns

  test "a new post saved while its picture uploads still gets the picture", %{
    conn: conn,
    slug: slug
  } do
    {:ok, view, _html} = live(conn, "/admin/publishing/#{slug}/new")
    upload = pictures(view, 1)
    view |> form("#body-images-form") |> render_change(upload)
    render_upload(upload, "p1.png", 50)

    render_change(view, "update_meta", %{"title" => "Fresh", "_target" => ["title"]})
    send(view.pid, :autosave)
    render(view)
    assert assigns_of(view).post[:uuid]

    render_upload(upload, "p1.png", 50)

    assert_push_event(view, @leaf, %{action: "insert_markdown", text: text})
    assert text =~ "<Image file_uuid="
  end

  test "a picture that lies in the trash is restored when it is added again", %{
    conn: conn,
    slug: slug
  } do
    view = edit(conn, slug)
    # One at a time: the first upload, trashed, then the same bytes again.
    [first, again] =
      for round <- 1..2 do
        upload = pictures(view, 1)
        view |> form("#body-images-form") |> render_change(upload)
        render_upload(upload, "p1.png")
        assert_push_event(view, @leaf, %{action: "insert_markdown", text: text})
        [_, uuid] = Regex.run(~r/file_uuid="([^"]+)"/, text)

        if round == 1, do: {:ok, _} = Storage.trash_file(uuid)
        uuid
      end

    assert again == first
    assert %{status: "active", trashed_at: nil} = Storage.get_file(first)
  end

  test "pictures in flight are not inserted into another post of the same version and language",
       %{
         conn: conn,
         slug: slug
       } do
    # The nil-uuid clause of `same_body_doc?/2` used to equate an unsaved
    # draft with ANY post of the same version and language: drop pictures on
    # a new draft, navigate to an existing post (same LiveView, so the
    # upload survives), and they were inserted into that post's body.
    {:ok, other} =
      Posts.create_post(slug, %{title: "Other", slug: "other", content: "Other body"})

    {:ok, view, _html} = live(conn, "/admin/publishing/#{slug}/new")
    upload = pictures(view, 1)
    view |> form("#body-images-form") |> render_change(upload)
    render_upload(upload, "p1.png", 50)

    render_patch(view, "/admin/publishing/#{slug}/#{other[:uuid]}/edit")

    render_upload(upload, "p1.png", 50)

    refute_push_event(view, @leaf, %{action: "insert_markdown"}, 100)
    assert render(view) =~ "were not inserted"

    {:ok, reread} = Posts.read_post(slug, other[:uuid], nil, nil)
    assert reread[:content] == "Other body"
  end

  test "pictures in flight are not inserted into another unsaved draft", %{
    conn: conn,
    slug: slug
  } do
    # Two unsaved drafts are two documents: each new-post mount mints a
    # fresh draft nonce.
    {:ok, view, _html} = live(conn, "/admin/publishing/#{slug}/new")
    upload = pictures(view, 1)
    view |> form("#body-images-form") |> render_change(upload)
    render_upload(upload, "p1.png", 50)

    render_patch(view, "/admin/publishing/#{slug}/new")

    render_upload(upload, "p1.png", 50)

    refute_push_event(view, @leaf, %{action: "insert_markdown"}, 100)
    assert render(view) =~ "were not inserted"
    assert assigns_of(view).is_new_post
  end

  test "pictures arriving while a form is open leave the form as it is", %{
    conn: conn,
    slug: slug
  } do
    view = edit(conn, slug)

    send(
      view.pid,
      {:leaf_toolbar_action,
       %{editor_id: "content-editor", id: "phk-video", selection: %{text: "", range: nil}}}
    )

    render(view)
    assert assigns_of(view).component_dialog.tag == "Video"

    upload = pictures(view, 2)
    view |> form("#body-images-form") |> render_change(upload)
    render_upload(upload, "p1.png")
    render_upload(upload, "p2.png")

    assert_push_event(view, @leaf, %{action: "insert_markdown", text: text})
    assert text =~ ~s(<Grid columns="2")
    assert length(Regex.scan(~r/<Image file_uuid=/, text)) == 2
    assert assigns_of(view).component_dialog.tag == "Video"
  end

  test "the files past the first 20 are dropped", %{conn: conn, slug: slug} do
    view = edit(conn, slug)
    html = view |> form("#body-images-form") |> render_change(pictures(view, 22))

    assert html =~ "At most 20 pictures at a time."

    names = Enum.map(assigns_of(view).uploads.body_images.entries, & &1.client_name)
    assert names == for(i <- 1..20, do: "p#{i}.png")
  end

  test "cancelling an upload that broke off lets the others in", %{conn: conn, slug: slug} do
    view = edit(conn, slug)
    upload = pictures(view, 2)
    view |> form("#body-images-form") |> render_change(upload)
    render_upload(upload, "p1.png")
    refute_push_event(view, @leaf, %{action: "insert_markdown"})

    [_, stuck] = assigns_of(view).uploads.body_images.entries

    view
    |> element("#body-images-progress button[phx-value-ref='#{stuck.ref}']")
    |> render_click()

    assert_push_event(view, @leaf, %{action: "insert_markdown", text: text})
    assert text =~ "<Image file_uuid="
    assert assigns_of(view).uploads.body_images.entries == []
  end
end
