defmodule PhoenixKit.Modules.Publishing.Web.EditorBodyConflictTest do
  @moduledoc """
  Without a live room (live editing off, or a document that cannot be live)
  two editors of one post save whole bodies. A save carries the body the
  editor loaded and is refused when the stored one has changed since: the
  writer's text is kept and they choose — nothing is silently overwritten.
  Live editing itself is a Publishing setting (on by default), which the
  host's config can override.
  """

  use PhoenixKitPublishing.LiveCase, async: false

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Settings
  alias PhoenixKitPublishing.Test.Repo, as: TestRepo

  @ann "019cce93-0000-7000-8000-0000000d0aa1"
  @ben "019cce93-0000-7000-8000-0000000d0bb2"

  setup do
    for {uuid, email} <- [{@ann, "ann-o@example.com"}, {@ben, "ben-o@example.com"}] do
      TestRepo.query!(
        """
        INSERT INTO phoenix_kit_users (uuid, email, first_name, hashed_password, inserted_at, updated_at)
        VALUES ($1::uuid, $2, 'X', 'x', now(), now())
        ON CONFLICT (email) DO NOTHING
        """,
        [Ecto.UUID.dump!(uuid), email]
      )
    end

    {:ok, group} = Groups.add_group("OptOut #{System.unique_integer([:positive])}", mode: "slug")
    slug = group["slug"]
    {:ok, post} = Posts.create_post(slug, %{title: "Shared", slug: "shared-opt"})

    {:ok, _} =
      Publishing.update_post(slug, post, %{"content" => "Hello.", "status" => "draft"},
        publish: false
      )

    %{slug: slug, uuid: post[:uuid]}
  end

  defp open(ctx, user, email) do
    {:ok, view, _} =
      build_conn()
      |> put_test_scope(fake_scope(user_uuid: user, email: email))
      |> live("/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?v=1")

    _ = render(view)
    view
  end

  defp assigns_of(view), do: :sys.get_state(view.pid).socket.assigns

  defp type_body(view, text) do
    send(
      view.pid,
      {:leaf_changed, %{editor_id: "content-editor", markdown: text, html: "", dirty: true}}
    )

    _ = render(view)
  end

  defp stored(ctx) do
    {:ok, post} = Publishing.read_post_by_uuid(ctx.uuid, nil, 1)
    post
  end

  @tag live_editing: false
  test "a stale body save is refused, the writer's text kept, nothing overwritten", ctx do
    ann = open(ctx, @ann, "ann-o@example.com")
    ben = open(ctx, @ben, "ben-o@example.com")

    type_body(ann, "Hello. Ann's paragraph.")
    send(ann.pid, :autosave)
    _ = render(ann)
    assert stored(ctx).content == "Hello. Ann's paragraph."

    # Ben loaded "Hello." and saves his version over it.
    type_body(ben, "Hello. Ben's line.")
    send(ben.pid, :autosave)
    html = render(ben)

    assert stored(ctx).content == "Hello. Ann's paragraph."
    assert html =~ "body-conflict"
    contents = Enum.map(Posts.live_stash(ctx.uuid, 1, stored(ctx).language).entries, & &1.content)
    assert "Hello. Ben's line." in contents

    # Ben keeps his: written on purpose, Ann's text kept in turn.
    _ = render_click(ben, "body_keep_mine", %{})
    assert stored(ctx).content == "Hello. Ben's line."
    contents = Enum.map(Posts.live_stash(ctx.uuid, 1, stored(ctx).language).entries, & &1.content)
    assert "Hello. Ann's paragraph." in contents
    refute render(ben) =~ "body-conflict"
  end

  @tag live_editing: false
  test "Load theirs puts the stored body in the editor", ctx do
    ann = open(ctx, @ann, "ann-o@example.com")
    ben = open(ctx, @ben, "ben-o@example.com")

    type_body(ann, "Hello. Ann's paragraph.")
    send(ann.pid, :autosave)
    _ = render(ann)

    type_body(ben, "Hello. Ben's line.")
    send(ben.pid, :autosave)
    _ = render(ben)

    _ = render_click(ben, "body_load_theirs", %{})
    assert assigns_of(ben).content == "Hello. Ann's paragraph."
    refute assigns_of(ben).has_pending_changes
    refute render(ben) =~ "body-conflict"
    assert stored(ctx).content == "Hello. Ann's paragraph."
  end

  test "live editing is a Publishing setting, on by default", ctx do
    previous = Application.get_env(:phoenix_kit_publishing, :live_editing, [])

    Application.put_env(
      :phoenix_kit_publishing,
      :live_editing,
      Keyword.delete(previous, :enabled)
    )

    on_exit(fn -> Application.put_env(:phoenix_kit_publishing, :live_editing, previous) end)

    assert is_binary(assigns_of(open(ctx, @ann, "ann-o@example.com")).collab_doc)

    {:ok, _} = Settings.update_boolean_setting("publishing_live_editing", false)
    assert assigns_of(open(ctx, @ben, "ben-o@example.com")).collab_doc == nil
  end

  test "the host's config overrides the setting", ctx do
    previous = Application.get_env(:phoenix_kit_publishing, :live_editing, [])
    {:ok, _} = Settings.update_boolean_setting("publishing_live_editing", true)

    Application.put_env(
      :phoenix_kit_publishing,
      :live_editing,
      Keyword.put(previous, :enabled, false)
    )

    on_exit(fn -> Application.put_env(:phoenix_kit_publishing, :live_editing, previous) end)

    assert assigns_of(open(ctx, @ann, "ann-o@example.com")).collab_doc == nil
  end

  test "the settings page turns live editing off and on", %{conn: conn} do
    {:ok, view, _} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    assert has_element?(view, "input[phx-click=toggle_live_editing]")
    render_click(view, "toggle_live_editing", %{})
    refute Settings.get_boolean_setting("publishing_live_editing", true)
    render_click(view, "toggle_live_editing", %{})
    assert Settings.get_boolean_setting("publishing_live_editing", false)
  end
end
