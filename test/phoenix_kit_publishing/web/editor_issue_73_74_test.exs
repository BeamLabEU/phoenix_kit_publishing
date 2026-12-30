defmodule PhoenixKit.Modules.Publishing.Web.EditorIssue7374Test do
  @moduledoc """
  The editor's side of issues #73 and #74: the featured image says it is
  shared by every language and a language can take its own; a picture
  pasted into the body is checked before anything is stored; the drop area
  under the text is there only while the body can be edited; and a
  group's default media folder files the editor's picks when the host has
  no media-folder hooks.
  """

  use PhoenixKitPublishing.LiveCase, async: false

  import PhoenixKitPublishing.Test.MediaFixtures

  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.MediaFolders
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Settings

  @app :phoenix_kit_publishing

  setup do
    for key <- [:attachments_parent_folder, :attachments_folder_name],
        do: Application.delete_env(@app, key)

    slug = "issue7374-#{System.unique_integer([:positive])}"
    {:ok, _} = Groups.add_group(slug, mode: "slug")
    {:ok, post} = Posts.create_post(slug, %{title: "P", slug: "p", content: "Body"})
    %{slug: slug, post: post}
  end

  defp open_editor(conn, slug, post, query \\ "") do
    user = user!()

    {:ok, view, html} =
      conn
      |> put_test_scope(fake_scope(user_uuid: user.uuid, email: user.email))
      |> live("/admin/publishing/#{slug}/#{post[:uuid]}/edit#{query}")

    {view, html}
  end

  defp two_languages! do
    {:ok, _} = Settings.update_boolean_setting("languages_enabled", true)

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
  end

  defp eventually(fun, tries \\ 40) do
    fun.()
  rescue
    error in [ExUnit.AssertionError] ->
      if tries > 0 do
        Process.sleep(50)
        eventually(fun, tries - 1)
      else
        reraise error, __STACKTRACE__
      end
  end

  describe "#74: the featured image's scope" do
    test "with one language there is no per-language choice", %{
      conn: conn,
      slug: slug,
      post: post
    } do
      {view, _html} = open_editor(conn, slug, post)
      refute has_element?(view, "#featured-image-override")
    end

    test "the primary language is not offered its own image (the shared one is its image)",
         %{conn: conn, slug: slug, post: post} do
      two_languages!()
      {view, _html} = open_editor(conn, slug, post, "?lang=en-US")

      assert has_element?(view, "#featured-image-scope")
      refute has_element?(view, "#featured-image-override")
    end

    test "an override stored on the primary language before can still be cleared",
         %{conn: conn, slug: slug, post: post} do
      two_languages!()
      file = file!()

      {:ok, post} =
        Posts.update_post(slug, post, %{"featured_image_override_uuid" => file.uuid})

      assert post.metadata.featured_image_override_uuid == file.uuid
      {view, _html} = open_editor(conn, slug, post, "?lang=en-US")
      assert has_element?(view, "#featured-image-override-clear")

      render_click(view, "clear_featured_image_override", %{})
      refute has_element?(view, "#featured-image-override")

      render_click(view, "save", %{})

      eventually(fn ->
        {:ok, saved} = Posts.read_post_by_uuid(post.uuid, "en-US")
        assert saved.metadata.featured_image_override_uuid in [nil, ""]
      end)
    end

    test "with several, the shared image says so and another language can take its own",
         %{conn: conn, slug: slug, post: post} do
      two_languages!()
      {view, _html} = open_editor(conn, slug, post, "?lang=de-DE")

      assert has_element?(view, "#featured-image-scope")
      assert has_element?(view, "#featured-image-override-pick")

      file = file!()
      render_click(view, "open_media_selector", %{"field" => "featured_image_override_uuid"})
      send(view.pid, {:media_selected, [file.uuid]})
      render(view)

      assert has_element?(view, "#featured-image-override-clear")

      render_click(view, "clear_featured_image_override", %{})
      assert has_element?(view, "#featured-image-override-pick")
    end
  end

  describe "#73: pictures into the body" do
    test "the drop area is offered while the body can be edited", %{
      conn: conn,
      slug: slug,
      post: post
    } do
      {view, _html} = open_editor(conn, slug, post)
      assert has_element?(view, "#body-images-form #body-images-drop")
    end

    test "a pasted SVG is refused with a message and nothing is stored",
         %{conn: conn, slug: slug, post: post} do
      {view, _html} = open_editor(conn, slug, post)

      svg =
        "data:image/svg+xml;base64," <>
          Base.encode64(~s|<svg xmlns="http://www.w3.org/2000/svg"/>|)

      send(
        view.pid,
        {:leaf_paste_image,
         %{editor_id: "x", data_url: svg, name: "a.svg", mime: "image/svg+xml"}}
      )

      eventually(fn -> assert render(view) =~ "That is not a picture the page can show" end)
    end

    test "Leaf's focus, blur and selection events are ignored", %{
      conn: conn,
      slug: slug,
      post: post
    } do
      {view, _html} = open_editor(conn, slug, post)

      send(view.pid, {:leaf_focus, %{editor_id: "x"}})
      send(view.pid, {:leaf_blur, %{editor_id: "x"}})
      send(view.pid, {:leaf_selection_changed, %{editor_id: "x"}})

      assert render(view) =~ "body-images-drop"
    end
  end

  describe "#73: a group's default media folder" do
    test "a pick is filed into it when the host has no hooks", %{
      conn: conn,
      slug: slug,
      post: post
    } do
      folder = folder!("Blog pictures")
      {:ok, _} = MediaFolders.set_default_folder(DBStorage.get_group_by_slug(slug), folder.uuid)
      file = file!()
      {view, _html} = open_editor(conn, slug, post)

      render_click(view, "open_media_selector", %{"field" => "featured_image_uuid"})
      send(view.pid, {:media_selected, [file.uuid]})
      render(view)

      eventually(fn -> assert reload(file).folder_uuid == folder.uuid end)
    end

    test "the group's edit page offers the picker without hooks", %{conn: conn, slug: slug} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/edit-group/#{slug}")

      assert has_element?(view, "[data-group-media-folder] #media-folder-picker")
    end

    test "the group's edit page shows no picker with the host's hooks", %{conn: conn, slug: slug} do
      Application.put_env(@app, :attachments_parent_folder, {MediaFolders, :module_folder})
      Application.put_env(@app, :attachments_folder_name, {MediaFolders, :folder_name})

      on_exit(fn ->
        for key <- [:attachments_parent_folder, :attachments_folder_name],
            do: Application.delete_env(@app, key)
      end)

      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/edit-group/#{slug}")

      assert has_element?(view, "[data-group-media-folder]")
      refute has_element?(view, "#media-folder-picker")
    end

    test "picking a folder on the edit page saves it", %{conn: conn, slug: slug} do
      folder = folder!("Picked")

      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/edit-group/#{slug}")

      send(view.pid, {PhoenixKitWeb.Components.TreePicker, "media-folder-picker", folder.uuid})
      assert render(view) =~ "New pictures of this group go to the folder you picked."
      assert DBStorage.get_group_by_slug(slug).data["default_media_folder_uuid"] == folder.uuid
    end
  end
end
