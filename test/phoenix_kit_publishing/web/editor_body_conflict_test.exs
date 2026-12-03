defmodule PhoenixKit.Modules.Publishing.Web.EditorBodyConflictTest do
  @moduledoc """
  Without a live room (live editing off, or a document that cannot be live)
  two editors of one post save whole bodies. A save carries the body the
  editor loaded and is refused when the stored one has changed since: the
  writer's text is kept as a copy, the stored body is loaded in its place,
  and the copy can be put back — nothing is silently overwritten or lost,
  and nothing reads Saved that is not.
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

  defp kept(ctx, lang \\ nil),
    do:
      Enum.map(
        Posts.live_stash(ctx.uuid, 1, lang || stored(ctx).language).entries,
        & &1.content
      )

  # Leaf hands over its buffer when asked (`after_flush`): answered here
  # with what the surface holds.
  defp answer_flush(view, markdown) do
    assert_push_event(view, "leaf-command:content-editor", %{action: "flush", ref: ref}, 1000)

    send(
      view.pid,
      {:leaf_flushed,
       %{editor_id: "content-editor", ref: ref, markdown: markdown, html: "", dirty: true}}
    )

    _ = render(view)
  end

  defp refuse_ben(ctx, flushed \\ "Hello. Ben's line.") do
    ann = open(ctx, @ann, "ann-o@example.com")
    ben = open(ctx, @ben, "ben-o@example.com")
    type_body(ann, "Hello. Ann's paragraph.")
    send(ann.pid, :autosave)
    _ = render(ann)
    type_body(ben, "Hello. Ben's line.")
    send(ben.pid, :autosave)
    _ = render(ben)
    answer_flush(ben, flushed)
    {ann, ben}
  end

  @tag live_editing: false
  test "a stale body save is refused: the writer's text is kept and theirs loaded", ctx do
    {_ann, ben} = refuse_ben(ctx)
    html = render(ben)

    assert stored(ctx).content == "Hello. Ann's paragraph."
    assert "Hello. Ben's line." in kept(ctx)
    assert assigns_of(ben).content == "Hello. Ann's paragraph."
    refute assigns_of(ben).has_pending_changes
    assert html =~ "Yours was kept as a copy below"
    assert html =~ "collab-stash"
    refute html =~ "Post saved"
  end

  @tag live_editing: false
  test "keystrokes Leaf still held at the refusal are kept too", ctx do
    {_ann, _ben} = refuse_ben(ctx, "Hello. Ben's line. And one more sentence.")

    assert "Hello. Ben's line. And one more sentence." in kept(ctx)
    refute "Hello. Ben's line." in kept(ctx)
  end

  @tag live_editing: false
  test "Use this text puts the kept version back through a normal save", ctx do
    {_ann, ben} = refuse_ben(ctx)
    [entry] = assigns_of(ben).live_stash

    _ =
      render_click(ben, "collab_restore_stash", %{"index" => "0", "digest" => entry.digest})

    settle(ben)
    send(ben.pid, :autosave)
    _ = render(ben)
    assert stored(ctx).content == "Hello. Ben's line."
  end

  @tag live_editing: false
  test "every refused version is kept once, and nobody else's copy is pushed out", ctx do
    lang = stored(ctx).language
    :ok = Posts.keep_live_text(ctx.uuid, 1, lang, "CARL ONLY COPY")
    ann = open(ctx, @ann, "ann-o@example.com")
    ben = open(ctx, @ben, "ben-o@example.com")

    for i <- 1..6 do
      for {view, who} <- [{ann, "A"}, {ben, "B"}] do
        type_body(view, "Hello. #{who}#{i}")
        send(view.pid, :autosave)
        _ = render(view)
        settle(view)
      end
    end

    contents = kept(ctx)
    assert "CARL ONLY COPY" in contents
    # Ben was refused each time (Ann saved in between): each version once.
    for i <- 1..6, do: assert(Enum.count(contents, &(&1 == "Hello. B#{i}")) == 1)
  end

  @tag live_editing: false
  test "a second refusal of the same editor keeps the first refused text too", ctx do
    {ann, ben} = refuse_ben(ctx)
    settle(ben)
    assert "Hello. Ben's line." in kept(ctx)

    type_body(ann, "Hello. Ann's paragraph. Ann again.")
    send(ann.pid, :autosave)
    _ = render(ann)

    type_body(ben, "Hello. Ann's paragraph. Ben typed on theirs.")
    send(ben.pid, :autosave)
    _ = render(ben)
    settle(ben)

    assert "Hello. Ben's line." in kept(ctx)
    assert "Hello. Ann's paragraph. Ben typed on theirs." in kept(ctx)
  end

  @tag live_editing: false
  test "Use this text keeps the stored body it writes over and settles its own copy", ctx do
    {_ann, ben} = refuse_ben(ctx)
    settle(ben)
    [entry] = assigns_of(ben).live_stash

    _ =
      render_click(ben, "collab_restore_stash", %{"index" => "0", "digest" => entry.digest})

    settle(ben)
    send(ben.pid, :autosave)
    _ = render(ben)

    assert stored(ctx).content == "Hello. Ben's line."
    assert "Hello. Ann's paragraph." in kept(ctx)
    refute "Hello. Ben's line." in kept(ctx)
  end

  @tag live_editing: false
  test "Use this text takes the keystrokes Leaf hands over after the click", ctx do
    {_ann, ben} = refuse_ben(ctx)
    settle(ben)
    [entry] = assigns_of(ben).live_stash

    _ =
      render_click(ben, "collab_restore_stash", %{"index" => "0", "digest" => entry.digest})

    {ref, _} = assigns_of(ben).pending_after_flush

    send(
      ben.pid,
      {:leaf_flushed,
       %{
         editor_id: "content-editor",
         ref: ref,
         markdown: "Hello. Ann's paragraph. Ben's late words.",
         html: "",
         dirty: true
       }}
    )

    _ = render(ben)

    assert "Hello. Ann's paragraph. Ben's late words." in kept(ctx)
    assert assigns_of(ben).content == "Hello. Ben's line."
  end

  @tag live_editing: false
  test "a copy equal to the stored body leaves later saves checked", ctx do
    {ann, ben} = refuse_ben(ctx)
    # A copy of the body the row holds now (Ann's), seen with Ben's own.
    :ok =
      Posts.keep_live_text(ctx.uuid, 1, stored(ctx).language, "Hello. Ann's paragraph.",
        stored: true
      )

    settle(ben)
    # Kept after Ben opened, and without a room nothing tells him: a
    # discard that matches no copy re-reads the list.
    _ = render_click(ben, "collab_discard_stash", %{"index" => "0", "digest" => "x"})
    stash = assigns_of(ben).live_stash
    at = Enum.find_index(stash, &(&1.content == "Hello. Ann's paragraph."))

    _ =
      render_click(ben, "collab_restore_stash", %{
        "index" => "#{at}",
        "digest" => Enum.at(stash, at).digest
      })

    settle(ben)
    send(ben.pid, :autosave)
    _ = render(ben)
    refute assigns_of(ben).restoring_body?

    type_body(ann, "Hello. Ann's second.")
    send(ann.pid, :autosave)
    _ = render(ann)
    type_body(ben, "Hello. Ben's second.")
    send(ben.pid, :autosave)
    _ = render(ben)
    settle(ben)

    assert stored(ctx).content == "Hello. Ann's second."
    assert "Hello. Ben's second." in kept(ctx)
  end

  test "a saved body's copies stay when the row has moved on since", ctx do
    lang = stored(ctx).language
    :ok = Posts.keep_live_text(ctx.uuid, 1, lang, "Hello.", stored: true)
    assert {:moved, _} = Posts.settle_live_copy(ctx.uuid, 1, lang, "OLD BODY")
    :ok = Posts.keep_live_text(ctx.uuid, 1, lang, "OLD BODY")
    assert {:moved, _} = Posts.settle_live_copy(ctx.uuid, 1, lang, "OLD BODY")
    assert "OLD BODY" in kept(ctx)
    assert :ok = Posts.settle_live_copy(ctx.uuid, 1, lang, "Hello.")
    refute "Hello." in kept(ctx)
  end

  @tag live_editing: false
  test "an editor lists the document's kept copies as it opens and switches", ctx do
    enable_german()
    {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.uuid, "de-DE", 1)
    :ok = Posts.keep_live_text(ctx.uuid, 1, stored(ctx).language, "ENGLISH COPY")
    :ok = Posts.keep_live_text(ctx.uuid, 1, "de-DE", "GERMAN COPY")

    ann = open(ctx, @ann, "ann-o@example.com")
    assert Enum.map(assigns_of(ann).live_stash, & &1.content) == ["ENGLISH COPY"]
    assert render(ann) =~ "ENGLISH COPY"

    render_click(ann, "switch_language", %{"language" => "de-DE"})
    settle(ann)
    assert_patch(ann, 3000)
    assert assigns_of(ann).current_language == "de-DE"
    assert Enum.map(assigns_of(ann).live_stash, & &1.content) == ["GERMAN COPY"]
  end

  @tag live_editing: false
  test "Retry takes the keystrokes Leaf hands over after the click", ctx do
    Application.put_env(:phoenix_kit_publishing, :live_keeper, {__MODULE__.Keeper, :fail})
    on_exit(fn -> Application.delete_env(:phoenix_kit_publishing, :live_keeper) end)
    ann = open(ctx, @ann, "ann-o@example.com")
    ben = open(ctx, @ben, "ben-o@example.com")
    type_body(ann, "Hello. Ann's paragraph.")
    send(ann.pid, :autosave)
    _ = render(ann)
    type_body(ben, "Hello. Ben's line.")
    send(ben.pid, :autosave)
    assert render(ben) =~ "body-unkept"

    Application.delete_env(:phoenix_kit_publishing, :live_keeper)
    _ = render_click(ben, "body_retry_keep", %{})
    answer_flush(ben, "Hello. Ben's line. More.")

    assert "Hello. Ben's line. More." in kept(ctx)
    assert assigns_of(ben).content == "Hello. Ann's paragraph."
  end

  @tag live_editing: false
  test "a refusal while a switch waits for Leaf still lets the switch happen", ctx do
    enable_german()
    {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.uuid, "de-DE", 1)
    ann = open(ctx, @ann, "ann-o@example.com")
    ben = open(ctx, @ben, "ben-o@example.com")
    type_body(ann, "Hello. Ann's paragraph.")
    send(ann.pid, :autosave)
    _ = render(ann)

    type_body(ben, "Hello. Ben's line.")
    render_click(ben, "switch_language", %{"language" => "de-DE"})
    send(ben.pid, :autosave)
    _ = render(ben)
    {ref, _} = assigns_of(ben).pending_after_flush

    send(
      ben.pid,
      {:leaf_flushed,
       %{
         editor_id: "content-editor",
         ref: ref,
         markdown: "Hello. Ben's line.",
         html: "",
         dirty: true
       }}
    )

    assert_patch(ben, 3000)
    assert assigns_of(ben).current_language == "de-DE"
    assert "Hello. Ben's line." in kept(ctx, "en-US")
  end

  @tag live_editing: false
  test "the stored body reaches Leaf as saved, so its re-serialisation is no edit", ctx do
    {_ann, ben} = refuse_ben(ctx)
    assert_push_event(ben, "leaf-command:content-editor", %{action: "set_content"} = cmd, 1000)
    assert cmd[:mark_saved] == true or cmd["mark_saved"] == true

    ref = assigns_of(ben).awaiting_buffer_ref

    send(
      ben.pid,
      {:leaf_changed,
       %{
         editor_id: "content-editor",
         markdown: "Hello. Ann's paragraph.\n",
         html: "",
         dirty: false
       }}
    )

    send(
      ben.pid,
      {:leaf_flushed,
       %{editor_id: "content-editor", ref: ref, markdown: "Hello. Ann's paragraph.\n", html: ""}}
    )

    _ = render(ben)
    refute assigns_of(ben).has_pending_changes
  end

  # Answers what the editor waits on from Leaf: a click's or a refusal's
  # flush (with what is on screen), then the hand-over of a loaded body.
  defp settle(view) do
    case assigns_of(view).pending_after_flush do
      {ref, _} ->
        send(
          view.pid,
          {:leaf_flushed,
           %{
             editor_id: "content-editor",
             ref: ref,
             markdown: assigns_of(view).content,
             html: "",
             dirty: true
           }}
        )

        _ = render(view)

      _ ->
        :ok
    end

    case assigns_of(view).awaiting_buffer_ref do
      ref when is_binary(ref) ->
        send(
          view.pid,
          {:leaf_flushed,
           %{
             editor_id: "content-editor",
             ref: ref,
             markdown: assigns_of(view).content,
             html: "",
             dirty: false
           }}
        )

        _ = render(view)

      _ ->
        :ok
    end
  end

  @tag live_editing: false
  test "a refusal whose copy cannot be kept replaces nothing and says so", ctx do
    enable_german()
    {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.uuid, "de-DE", 1)
    Application.put_env(:phoenix_kit_publishing, :live_keeper, {__MODULE__.Keeper, :fail})
    on_exit(fn -> Application.delete_env(:phoenix_kit_publishing, :live_keeper) end)

    ann = open(ctx, @ann, "ann-o@example.com")
    ben = open(ctx, @ben, "ben-o@example.com")
    type_body(ann, "Hello. Ann's paragraph.")
    send(ann.pid, :autosave)
    _ = render(ann)
    type_body(ben, "Hello. Ben's line.")
    send(ben.pid, :autosave)
    html = render(ben)

    assert html =~ "body-unkept"
    assert assigns_of(ben).content == "Hello. Ben's line."
    assert assigns_of(ben).has_pending_changes
    assert stored(ctx).content == "Hello. Ann's paragraph."

    # Leaving would lose it: a switch waits.
    render_click(ben, "switch_language", %{"language" => "de-DE"})
    answer_flush(ben, "Hello. Ben's line.")
    assert assigns_of(ben).current_language == "en-US"

    # Once a copy can be kept, Retry goes on as a refusal would.
    Application.delete_env(:phoenix_kit_publishing, :live_keeper)
    _ = render_click(ben, "body_retry_keep", %{})
    answer_flush(ben, "Hello. Ben's line.")
    refute render(ben) =~ "body-unkept"
    assert "Hello. Ben's line." in kept(ctx)
    assert assigns_of(ben).content == "Hello. Ann's paragraph."
  end

  @tag live_editing: false
  test "a refusal on the way to a switch keeps the text and switches", ctx do
    enable_german()
    {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.uuid, "de-DE", 1)
    ann = open(ctx, @ann, "ann-o@example.com")
    ben = open(ctx, @ben, "ben-o@example.com")
    type_body(ann, "Hello. Ann's paragraph.")
    send(ann.pid, :autosave)
    _ = render(ann)

    type_body(ben, "Hello. Ben's line.")
    render_click(ben, "switch_language", %{"language" => "de-DE"})
    answer_flush(ben, "Hello. Ben's line.")
    assert_patch(ben, 3000)

    assert "Hello. Ben's line." in kept(ctx, "en-US")
    assert stored(ctx).content == "Hello. Ann's paragraph."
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
    _ = render(ann)
    answer_flush(ann, "Hello. Mine.")

    assert stored(ctx).content == "Theirs."
    assert "Hello. Mine." in kept(ctx)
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
    refute render(ann) =~ "Yours was kept as a copy"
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

    {:ok, german} = Publishing.read_post_by_uuid(ctx.uuid, "de-DE", 1)
    assert german.content == "Ann DE text."
    assert "Ben DE text." in kept(ctx, "de-DE")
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
