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
  alias PhoenixKit.Modules.Publishing.DBStorage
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

  defp kept(ctx),
    do: Enum.map(Posts.live_stash(ctx.uuid, 1, stored(ctx).language).entries, & &1.content)

  defp refuse_ben(ctx) do
    ann = open(ctx, @ann, "ann-o@example.com")
    ben = open(ctx, @ben, "ben-o@example.com")
    type_body(ann, "Hello. Ann's paragraph.")
    send(ann.pid, :autosave)
    _ = render(ann)
    type_body(ben, "Hello. Ben's line.")
    send(ben.pid, :autosave)
    assert render(ben) =~ "body-conflict"
    {ann, ben}
  end

  @tag live_editing: false
  test "repeated refused autosaves keep one copy and push out nobody else's", ctx do
    lang = stored(ctx).language
    :ok = Posts.keep_live_text(ctx.uuid, 1, lang, "CARL ONLY COPY")
    {_ann, ben} = refuse_ben(ctx)
    big = String.duplicate("b", 110_000)

    for i <- 1..11 do
      type_body(ben, "Hello. Ben #{i} " <> big)
      send(ben.pid, :autosave)
      _ = render(ben)
    end

    assert "CARL ONLY COPY" in kept(ctx)
    assert Enum.count(kept(ctx), &String.starts_with?(&1, "Hello. Ben")) == 1
    assert stored(ctx).content == "Hello. Ann's paragraph."
  end

  @tag live_editing: false
  test "Load theirs keeps what was typed after the refusal", ctx do
    {_ann, ben} = refuse_ben(ctx)
    type_body(ben, "Hello. Ben's line. And a second paragraph he cares about.")
    _ = render_click(ben, "body_load_theirs", %{})

    assert "Hello. Ben's line. And a second paragraph he cares about." in kept(ctx)
    assert assigns_of(ben).content == "Hello. Ann's paragraph."
  end

  @tag live_editing: false
  test "a refusal whose copy cannot be kept says so", ctx do
    Application.put_env(:phoenix_kit_publishing, :live_keeper, {__MODULE__.Keeper, :fail})
    on_exit(fn -> Application.delete_env(:phoenix_kit_publishing, :live_keeper) end)

    {_ann, ben} = refuse_ben(ctx)
    assert has_element?(ben, "#body-conflict-unkept")

    # Nor does Load theirs replace a text it could not keep.
    _ = render_click(ben, "body_load_theirs", %{})
    assert assigns_of(ben).content == "Hello. Ben's line."
    assert render(ben) =~ "body-conflict"
  end

  @tag live_editing: false
  test "Keep mine that cannot keep the stored text saves nothing and keeps the banner", ctx do
    {_ann, ben} = refuse_ben(ctx)
    Application.put_env(:phoenix_kit_publishing, :live_keeper, {__MODULE__.Keeper, :fail})
    on_exit(fn -> Application.delete_env(:phoenix_kit_publishing, :live_keeper) end)

    _ = render_click(ben, "body_keep_mine", %{})
    assert stored(ctx).content == "Hello. Ann's paragraph."
    assert render(ben) =~ "body-conflict"
  end

  @tag live_editing: false
  test "a save without a body does not take somebody else's newer body as its own", ctx do
    ann = open(ctx, @ann, "ann-o@example.com")

    # Another writer changes the body; Ann then saves only her title.
    {:ok, post} = Publishing.read_post_by_uuid(ctx.uuid, nil, 1)
    {:ok, _} = Publishing.update_post(ctx.slug, post, %{"content" => "Theirs."}, publish: false)
    render_change(ann, "update_meta", %{"title" => "Ann's title", "_target" => ["title"]})
    _ = render_click(ann, "save", %{})

    type_body(ann, "Hello. Mine.")
    send(ann.pid, :autosave)
    html = render(ann)

    assert stored(ctx).content == "Theirs."
    assert html =~ "body-conflict"
  end

  @tag live_editing: false
  test "a save whose publish fails still counts its body as saved", ctx do
    enable_german()

    {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.uuid, "de-DE", 1)
    {:ok, german} = Publishing.read_post_by_uuid(ctx.uuid, "de-DE", 1)

    {:ok, _} =
      Publishing.update_post(ctx.slug, german, %{"title" => "Thema", "content" => "Text."},
        publish: false
      )

    # The primary language has no title: publishing the German save is
    # refused after the save itself went through.
    version = DBStorage.get_version(ctx.uuid, 1)
    row = DBStorage.get_content(version.uuid, stored(ctx).language)
    {:ok, _} = DBStorage.update_content(row, %{title: ""})

    {:ok, ann, _} =
      build_conn()
      |> put_test_scope(fake_scope(user_uuid: @ann, email: "ann-o@example.com"))
      |> live("/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=de-DE&v=1")

    render_change(ann, "update_meta", %{"status" => "published", "_target" => ["status"]})
    type_body(ann, "Text. First.")
    html = render_click(ann, "save", %{})
    assert html =~ "can&#39;t be published" or html =~ "publishing failed"

    {:ok, german} = Publishing.read_post_by_uuid(ctx.uuid, "de-DE", 1)
    assert german.content == "Text. First."

    type_body(ann, "Text. Second.")
    send(ann.pid, :autosave)
    refute render(ann) =~ "body-conflict"
    {:ok, german} = Publishing.read_post_by_uuid(ctx.uuid, "de-DE", 1)
    assert german.content == "Text. Second."
  end

  defp enable_german do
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

  @tag live_editing: false
  test "a second editor of a new translation does not overwrite the first one's body", ctx do
    enable_german()

    editors =
      for {user, email} <- [{@ann, "ann-o@example.com"}, {@ben, "ben-o@example.com"}] do
        {:ok, view, _} =
          build_conn()
          |> put_test_scope(fake_scope(user_uuid: user, email: email))
          |> live("/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=de-DE&v=1")

        _ = render(view)
        assert assigns_of(view).is_new_translation
        view
      end

    [ann, ben] = editors

    # Ann creates the translation first; Ben, who opened it as new too,
    # saves after her.
    for {view, title, text} <- [
          {ann, "Anns Titel", "Ann DE text."},
          {ben, "Bens Titel", "Ben DE text."}
        ] do
      render_change(view, "update_meta", %{"_target" => ["title"], "title" => title})

      send(
        view.pid,
        {:leaf_changed, %{editor_id: "content-editor", markdown: text, html: "", dirty: true}}
      )

      send(view.pid, :autosave)
      _ = render(view)
    end

    html = render(ben)

    {:ok, german} = Publishing.read_post_by_uuid(ctx.uuid, "de-DE", 1)
    assert german.content == "Ann DE text."
    assert html =~ "body-conflict"
    kept = Enum.map(Posts.live_stash(ctx.uuid, 1, "de-DE").entries, & &1.content)
    assert "Ben DE text." in kept
  end

  @tag live_editing: false
  test "text typed after a refusal stays unsaved and kept through a fields-only save", ctx do
    {_ann, ben} = refuse_ben(ctx)

    type_body(ben, "Hello. Ben's line. PLUS LATER TEXT.")
    render_change(ben, "update_meta", %{"title" => "Ben title", "_target" => ["title"]})
    send(ben.pid, :autosave)
    html = render(ben)

    assert stored(ctx).metadata.title == "Ben title"
    assert stored(ctx).content == "Hello. Ann's paragraph."
    assert html =~ "body-conflict"
    assert assigns_of(ben).has_pending_changes
    assert "Hello. Ben's line. PLUS LATER TEXT." in kept(ctx)
  end

  @tag live_editing: false
  test "a switch waits while the choice about a refused text is pending", ctx do
    enable_german()
    {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.uuid, "de-DE", 1)
    {_ann, ben} = refuse_ben(ctx)

    render_click(ben, "switch_language", %{"language" => "de-DE"})
    assert_push_event(ben, "leaf-command:content-editor", %{action: "flush", ref: ref}, 1000)

    send(
      ben.pid,
      {:leaf_flushed,
       %{
         editor_id: "content-editor",
         ref: ref,
         markdown: "Hello. Ben's line.",
         html: "",
         dirty: false
       }}
    )

    html = render(ben)
    assert assigns_of(ben).current_language == "en-US"
    assert html =~ "Keep mine"
    assert html =~ "body-conflict"
  end

  @tag live_editing: false
  test "Keep mine saves the screen's text even when it is the loaded one again", ctx do
    {_ann, ben} = refuse_ben(ctx)
    type_body(ben, "Hello.")
    html = render_click(ben, "body_keep_mine", %{})

    assert stored(ctx).content == "Hello."
    refute html =~ "body-conflict"
    assert "Hello. Ann's paragraph." in kept(ctx)
  end

  defmodule Keeper do
    @moduledoc false
    def fail(_post_uuid, _version, _language, _text, _opts), do: {:error, :boom}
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
