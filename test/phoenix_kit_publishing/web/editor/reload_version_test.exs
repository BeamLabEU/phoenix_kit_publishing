defmodule PhoenixKit.Modules.Publishing.Web.Editor.ReloadVersionTest do
  @moduledoc """
  Regression test for H9 — editor reload paths must stay pinned to the version
  the editor is on, not jump to the latest. A colleague's field save re-reads
  the post (`Collaborative.apply_remote_fields/2`); without the pin, reloading
  a post with newer versions loaded the wrong version's fields under a URL
  claiming the pinned one and misdirected the next save.
  """

  use PhoenixKit.DataCase, async: true

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Web.Editor.Collaborative
  alias PhoenixKit.Modules.Publishing.Web.Editor.Forms

  defp socket_on(post, group_slug, extra \\ %{}) do
    %Phoenix.LiveView.Socket{
      id: "reload-#{System.unique_integer([:positive])}",
      assigns:
        Map.merge(
          %{
            __changed__: %{},
            flash: %{},
            group_slug: group_slug,
            current_language: post.language,
            current_version: post.version,
            post: post,
            form: Forms.post_form(post),
            content: post.content,
            field_hints: %{},
            focused_field: nil
          },
          extra
        )
    }
  end

  defp saved_elsewhere(post, fields),
    do: %{
      post_uuid: post.uuid,
      version: post.version,
      language: post.language,
      fields: fields,
      by: "Ann",
      source: "another-socket"
    }

  test "a colleague's field save re-reads the version the editor is on (H9)" do
    {:ok, group} =
      Groups.add_group("Reload #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, post} = Posts.create_post(group["slug"], %{title: "Reload Me", content: "v1 body"})

    # A second (latest) version — left unpublished, so a version-less read
    # resolves to the LATEST (v2): the condition under which an un-pinned
    # reload loaded the wrong version.
    {:ok, _v2} = DBStorage.create_version_from(post[:uuid], 1)

    {:ok, v1_post} = Publishing.read_post_by_uuid(post[:uuid], post[:language], 1)
    socket = socket_on(v1_post, group["slug"])

    result = Collaborative.apply_remote_fields(socket, saved_elsewhere(v1_post, ["status"]))

    assert result.assigns.post.version == 1
  end

  test "a field changed here keeps its value and says who changed it meanwhile" do
    {:ok, group} =
      Groups.add_group("Reload #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, post} = Posts.create_post(group["slug"], %{title: "Mine", content: "saved body"})
    {:ok, read} = Publishing.read_post_by_uuid(post[:uuid], post[:language], 1)

    # Somebody else saves a new title and a version label…
    {:ok, _} =
      Posts.update_post(group["slug"], read, %{"title" => "Theirs", "version_label" => "Spring"},
        publish: false
      )

    # …while this editor is half-way through its own title.
    socket =
      socket_on(read, group["slug"], %{form: Map.put(Forms.post_form(read), "title", "Half-typ")})

    result =
      Collaborative.apply_remote_fields(socket, saved_elsewhere(read, ["title", "version_label"]))

    assert result.assigns.form["title"] == "Half-typ"
    assert result.assigns.field_hints["title"] == "Ann"
    assert result.assigns.form["version_label"] == "Spring"
    refute Map.has_key?(result.assigns.field_hints, "version_label")
    assert result.assigns.has_pending_changes
    # The body is never touched by a field save.
    assert result.assigns.content == "saved body"
  end

  test "its own broadcast is ignored" do
    {:ok, group} =
      Groups.add_group("Reload #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, post} = Posts.create_post(group["slug"], %{title: "Mine"})
    {:ok, read} = Publishing.read_post_by_uuid(post[:uuid], post[:language], 1)
    socket = socket_on(read, group["slug"])

    payload = %{saved_elsewhere(read, ["title"]) | source: socket.id}
    assert Collaborative.apply_remote_fields(socket, payload) == socket
  end
end
