defmodule PhoenixKit.Modules.Publishing.Web.EditorCollabTest do
  @moduledoc """
  Several people in one post at once. Nobody is locked out: the body is
  shared through the document's live-editing room, the other fields are
  saved field by field, and everyone sees who else is where.

  Leaf's client is not here, so what it would send is sent by hand: an edit
  arrives at the LiveView as `{:leaf_operation, …}` (the Leaf component's
  message), exactly as from the browser.
  """

  use PhoenixKitPublishing.LiveCase, async: false

  alias Leaf.Collab.Room
  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Collab
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Web.Editor.Collaborative
  alias PhoenixKit.Modules.Publishing.Web.Listing
  alias PhoenixKit.Settings
  alias PhoenixKitPublishing.Test.Repo, as: TestRepo

  @ann "019cce93-0000-7000-8000-0000000c0aa1"
  @ben "019cce93-0000-7000-8000-0000000c0bb2"

  setup do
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

    for {uuid, email} <- [{@ann, "ann-live@example.com"}, {@ben, "ben-live@example.com"}] do
      TestRepo.query!(
        """
        INSERT INTO phoenix_kit_users (uuid, email, first_name, hashed_password, inserted_at, updated_at)
        VALUES ($1::uuid, $2, $3, 'x', now(), now())
        ON CONFLICT (email) DO NOTHING
        """,
        [Ecto.UUID.dump!(uuid), email, String.capitalize(hd(String.split(email, "-")))]
      )
    end

    {:ok, group} = Groups.add_group("Live #{System.unique_integer([:positive])}", mode: "slug")
    slug = group["slug"]
    {:ok, post} = Posts.create_post(slug, %{title: "Shared", slug: "shared"})

    {:ok, _} =
      Publishing.update_post(slug, post, %{"content" => "Hello.", "status" => "draft"},
        publish: false
      )

    {:ok, _} = Publishing.add_language_to_post(slug, post[:uuid], "de-DE", 1)
    {:ok, german} = Publishing.read_post_by_uuid(post[:uuid], "de-DE", 1)

    {:ok, _} =
      Publishing.update_post(slug, german, %{"title" => "Geteilt", "content" => "Hallo."},
        publish: false
      )

    %{slug: slug, uuid: post[:uuid]}
  end

  defp open(ctx, user_uuid, email, lang \\ "en-US") do
    {:ok, view, html} =
      build_conn()
      |> put_test_scope(fake_scope(user_uuid: user_uuid, email: email))
      |> live("/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=#{lang}&v=1")

    _ = render(view)
    {view, html}
  end

  defp assigns_of(view), do: :sys.get_state(view.pid).socket.assigns

  # What the editor's own timer sends a moment after a change came with no
  # operation (`Collaborative`), sent now instead of waiting for it.
  defp fire_probe(view) do
    %{ref: ref} = assigns_of(view).collab_probe
    send(view.pid, {:publishing_collab_probe, ref})
    _ = render(view)
  end

  defp digest(text), do: Base.url_encode64(Collab.Store.digest(text), padding: false)

  # What Leaf sends for a keystroke: a splice against the revision it holds.
  defp type(view, at, insert) do
    %{revision: revision, content: content} = assigns_of(view).leaf_collab

    send(
      view.pid,
      {:leaf_operation,
       %{
         editor_id: "content-editor",
         at: at,
         remove: 0,
         insert: insert,
         rendered: nil,
         revision: revision,
         seq: System.unique_integer([:positive]),
         base_length: String.length(content)
       }}
    )

    _ = render(view)
  end

  defp stored(ctx, lang \\ "en-US") do
    {:ok, post} = Publishing.read_post_by_uuid(ctx.uuid, lang, 1)
    post
  end

  test "two people open one document: both edit, nobody is read-only", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    for view <- [ann, ben] do
      assigns = assigns_of(view)
      refute assigns.readonly?
      assert assigns.collab_doc == Collab.document_id(ctx.uuid, 1, "en-US")
      assert assigns.leaf_collab.content == "Hello."
    end

    refute render(ben) =~ "View only"
  end

  test "each sees the other's face beside the document", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")
    _ = render(ann)

    assert has_element?(ann, "#editor-document-people")
    assert has_element?(ben, "#editor-document-people")
    assert Enum.any?(assigns_of(ann).post_editors, &(&1.user_uuid == @ben))
  end

  # Leaf batches caret reports. Wait for the peer to receive this change
  # before sending another one, or a busy run can coalesce focus and blur.
  defp report_caret(sender, peer, info) do
    send(
      sender.pid,
      {:leaf_awareness, Map.merge(%{editor_id: "content-editor", revision: 0, seq: 0}, info)}
    )

    wait_for_focus(peer, info.focused, 100)
  end

  defp wait_for_focus(peer, focused, attempts) do
    case assigns_of(peer).leaf_collab.people do
      [%{focused: ^focused}] ->
        :ok

      people when attempts == 0 ->
        flunk("Expected focused=#{focused}, got #{inspect(people)}")

      _ ->
        Process.sleep(10)
        wait_for_focus(peer, focused, attempts - 1)
    end
  end

  # Leaf 0.14 (alexdont/leaf#27): the editor joins with blurred carets kept,
  # so a person who switches to another tab keeps a dimmed caret, and their
  # face beside "also editing" is dimmed too.
  test "a person who leaves the editor keeps a dimmed caret and face", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    assert assigns_of(ben).leaf_collab.awareness == [keep_on_blur: true, idle_after: 120_000]

    report_caret(ben, ann, %{offset: 3, anchor: 3, focused: true})
    refute has_element?(ann, "#editor-document-people-away")

    report_caret(ben, ann, %{
      offset: nil,
      anchor: nil,
      focused: false,
      last_offset: 3,
      last_anchor: 3
    })

    assert has_element?(ann, "#editor-document-people-away")
    assert [%{focused: false}] = assigns_of(ann).leaf_collab.people

    report_caret(ben, ann, %{offset: 4, anchor: 4, focused: true})
    refute has_element?(ann, "#editor-document-people-away")
  end

  # The remembered focus (`caret_focus`) must live on the socket between
  # renders, not only in one render's assigns: when the blurred caret is no
  # longer among the room's carets, the face stays dimmed.
  test "an away face stays dimmed after the kept caret is gone", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    for info <- [
          %{offset: 3, anchor: 3, focused: true},
          %{offset: nil, anchor: nil, focused: false, last_offset: 3, last_anchor: 3}
        ] do
      report_caret(ben, ann, info)
    end

    assert has_element?(ann, "#editor-document-people-away")
    assert assigns_of(ann).caret_focus |> Map.values() == [false]

    # Leaf no longer reports the caret; Ben is still in the post.
    :sys.replace_state(ann.pid, fn state ->
      update_in(state.socket.assigns.leaf_collab, &Map.put(&1, :people, []))
    end)

    # Any re-render, here a field taking the focus.
    render_hook(ann, "field_focus", %{"field" => "title"})

    assert has_element?(ann, "#editor-document-people-away")
  end

  test "a person in another language shows beside that language", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {_ben, _} = open(ctx, @ben, "ben-live@example.com", "de-DE")

    assert has_element?(ann, "#language-people-de-DE")
    refute has_element?(ann, "#editor-document-people")
  end

  test "both type, and each one's typing reaches the other through the room", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    type(ann, 6, " From Ann.")
    _ = render(ben)
    assert assigns_of(ben).leaf_collab.content == "Hello. From Ann."

    type(ben, 0, "Ben: ")
    _ = render(ann)
    assert assigns_of(ann).leaf_collab.content == "Ben: Hello. From Ann."

    # The room writes the body on its own (a pause in the typing).
    :ok = Collab.flush(Collab.document_id(ctx.uuid, 1, "en-US"))
    assert stored(ctx).content == "Ben: Hello. From Ann."
  end

  test "Save now writes the body at once and the indicator follows", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type(ann, 6, " More.")

    _ = render_click(ann, "save", %{})
    _ = render(ann)

    assert stored(ctx).content == "Hello. More."
    assigns = assigns_of(ann)
    assert assigns.body_saved_revision >= assigns.leaf_collab.revision
  end

  test "a field save writes only that field and never the body", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    # Ben is typing in the body; Ann changes the version label.
    type(ben, 6, " Ben's sentence.")

    render_change(ann, "update_meta", %{
      "version_label" => "Spring",
      "_target" => ["version_label"]
    })

    _ = render_click(ann, "save", %{})

    post = stored(ctx)
    assert post.metadata.version_label == "Spring"
    # Ann's save did not write her (older) copy of the body over Ben's.
    :ok = Collab.flush(Collab.document_id(ctx.uuid, 1, "en-US"))
    assert stored(ctx).content == "Hello. Ben's sentence."
  end

  test "two people saving different fields keep both", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    render_change(ann, "update_meta", %{"title" => "Ann's title", "_target" => ["title"]})

    render_change(ben, "update_meta", %{
      "version_label" => "Ben's label",
      "_target" => ["version_label"]
    })

    _ = render_click(ann, "save", %{})
    _ = render_click(ben, "save", %{})

    post = stored(ctx)
    assert post.metadata.title == "Ann's title"
    assert post.metadata.version_label == "Ben's label"

    # And Ben's form follows Ann's title, which he never touched.
    _ = render(ben)
    assert assigns_of(ben).form["title"] == "Ann's title"
  end

  test "a stale value still on screen is not merged back by another field's change", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    render_change(ann, "update_meta", %{"title" => "New title", "_target" => ["title"]})
    _ = render_click(ann, "save", %{})
    _ = render(ben)

    # Ben's browser still sends the old title with his label change.
    render_change(ben, "update_meta", %{
      "title" => "Shared",
      "version_label" => "Label",
      "_target" => ["version_label"]
    })

    _ = render_click(ben, "save", %{})

    assert stored(ctx).metadata.title == "New title"
  end

  test "a field changed here keeps its value and shows who changed it", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    # Ben is focused in the title when Ann's title save lands.
    render_click(ben, "field_focus", %{"field" => "title"})
    render_change(ann, "update_meta", %{"title" => "Ann's", "_target" => ["title"]})
    _ = render_click(ann, "save", %{})

    html = render(ben)
    assert assigns_of(ben).field_hints["title"] == "Test User"
    assert html =~ ~s(data-field-hint="title")
  end

  test "a field only focused, never typed in, takes a colleague's save on blur", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    render_click(ann, "field_focus", %{"field" => "title"})
    render_change(ben, "update_meta", %{"title" => "Ben's title", "_target" => ["title"]})
    _ = render_click(ben, "save", %{})
    _ = render(ann)
    render_click(ann, "field_blur", %{"field" => "title"})

    assert assigns_of(ann).form["title"] == "Ben's title"
    refute assigns_of(ann).field_hints["title"]

    render_change(ann, "update_meta", %{
      "version_label" => "Ann label",
      "_target" => ["version_label"]
    })

    _ = render_click(ann, "save", %{})

    assert stored(ctx).metadata.title == "Ben's title"
    assert stored(ctx).metadata.version_label == "Ann label"
  end

  test "a field typed in while focused keeps its value after blur", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    render_click(ann, "field_focus", %{"field" => "title"})
    render_change(ben, "update_meta", %{"title" => "Ben's title", "_target" => ["title"]})
    _ = render_click(ben, "save", %{})
    _ = render(ann)
    render_change(ann, "update_meta", %{"title" => "Ann's title", "_target" => ["title"]})
    render_click(ann, "field_blur", %{"field" => "title"})

    assert assigns_of(ann).form["title"] == "Ann's title"
    assert assigns_of(ann).field_hints["title"]
  end

  test "a field changed outside the editor is not written back by an unrelated save", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    # The machine API or an import: no editor broadcast.
    {:ok, fresh} = Publishing.read_post_by_uuid(ctx.uuid, "en-US", 1)

    {:ok, _} =
      Publishing.update_post(
        ctx.slug,
        fresh,
        %{"version_label" => "API label", "og_title" => "API og"},
        publish: false
      )

    # Ben saves the title; Ann re-reads.
    render_change(ben, "update_meta", %{"title" => "Ben T", "_target" => ["title"]})
    _ = render_click(ben, "save", %{})
    _ = render(ann)

    assert %{"version_label" => "API label", "og_title" => "API og"} = assigns_of(ann).form
    refute assigns_of(ann).has_pending_changes

    render_change(ann, "update_meta", %{"og_description" => "D", "_target" => ["og_description"]})
    _ = render_click(ann, "save", %{})

    post = stored(ctx)
    assert post.metadata.version_label == "API label"
    assert post.metadata.title == "Ben T"
  end

  test "a body replaced outside the room reaches every editor in it", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    # What an AI translation or the machine API does.
    {:ok, post} = Publishing.read_post_by_uuid(ctx.uuid, "en-US", 1)
    {:ok, _} = Publishing.update_post(ctx.slug, post, %{"content" => "Replaced."}, publish: false)

    for view <- [ann, ben] do
      _ = render(view)
      assert assigns_of(view).leaf_collab.content == "Replaced."
    end
  end

  test "a body changed behind the room's back is not overwritten; the editor offers a choice",
       ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type(ann, 6, " Mine.")

    # Another database client, which told nobody.
    version = DBStorage.get_version(ctx.uuid, 1)
    row = DBStorage.get_content(version.uuid, "en-US")
    {:ok, _} = DBStorage.update_content(row, %{content: "Theirs."})

    _ = render_click(ann, "save", %{})
    html = render(ann)

    assert stored(ctx).content == "Theirs."
    assert html =~ "collab-conflict"

    _ = render_click(ann, "collab_keep_mine", %{})
    assert stored(ctx).content == "Hello. Mine."
    refute render(ann) =~ "collab-conflict"
  end

  test "opening a document never rewrites its body, even when Leaf serialises it differently",
       ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    doc = Collab.document_id(ctx.uuid, 1, "en-US")

    # What leaf.js announces on mount when its serialisation differs.
    send(
      ann.pid,
      {:leaf_ready,
       %{editor_id: "content-editor", markdown: "Hello.\n\n<!-- normalised -->", revision: 0}}
    )

    _ = render(ann)
    assert :ok = Collab.flush(doc)

    assert stored(ctx).content == "Hello."
    assert %{document: "Hello."} = Room.snapshot(Collab.room(doc))
  end

  test "an edit from the old document arriving after a language switch lands in the old one",
       ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    %{revision: revision} = assigns_of(ann).leaf_collab

    render_patch(ann, "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=de-DE&v=1")
    assert assigns_of(ann).collab_doc == Collab.document_id(ctx.uuid, 1, "de-DE")

    # Typed into the English text just before the switch reached the browser.
    send(
      ann.pid,
      {:leaf_operation,
       %{
         editor_id: "content-editor",
         at: 6,
         remove: 0,
         insert: " Late.",
         rendered: nil,
         revision: revision,
         seq: 1,
         base_length: 6
       }}
    )

    # Leaf's debounced change event, still about the English text.
    send(
      ann.pid,
      {:leaf_changed, %{editor_id: "content-editor", markdown: "Hello. Late.", dirty: true}}
    )

    _ = render(ann)

    assert assigns_of(ann).leaf_collab.content == "Hallo."
    :ok = Collab.flush(Collab.document_id(ctx.uuid, 1, "de-DE"))
    # The English room is empty now and may be idling out (writing first).
    _ = Collab.flush(Collab.document_id(ctx.uuid, 1, "en-US"))
    assert stored(ctx, "de-DE").content == "Hallo."
    assert stored(ctx, "en-US").content == "Hello. Late."

    # Once the browser holds the German text, typing goes to the German room.
    ref = assigns_of(ann).awaiting_buffer_ref

    send(
      ann.pid,
      {:leaf_flushed, %{editor_id: "content-editor", ref: ref, markdown: "Hallo.", dirty: false}}
    )

    type(ann, 6, " Neu.")
    :ok = Collab.flush(Collab.document_id(ctx.uuid, 1, "de-DE"))
    assert stored(ctx, "de-DE").content == "Hallo. Neu."
  end

  test "edits are refused while a translation writes the document", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")

    send(ann.pid, {:translation_started, ctx.slug, ctx.uuid, ["en-US"], "1"})
    _ = render(ann)
    assert assigns_of(ann).translation_locked?

    type(ann, 6, " Under the lock.")
    :ok = Collab.flush(Collab.document_id(ctx.uuid, 1, "en-US"))
    assert stored(ctx).content == "Hello."

    # Nor can the conflict choices write.
    _ = render_click(ann, "collab_keep_mine", %{})
    _ = render_click(ann, "collab_load_saved", %{})
    assert stored(ctx).content == "Hello."
  end

  test "Save with a refused body says the text was not saved", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type(ann, 6, " Mine.")

    version = DBStorage.get_version(ctx.uuid, 1)
    row = DBStorage.get_content(version.uuid, "en-US")
    {:ok, _} = DBStorage.update_content(row, %{content: "Theirs."})

    html = render_click(ann, "save", %{})
    refute html =~ "Post saved"
    assert html =~ "the text was not"
  end

  test "a switch waits while the body cannot be written", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type(ann, 6, " Mine.")

    version = DBStorage.get_version(ctx.uuid, 1)
    row = DBStorage.get_content(version.uuid, "en-US")
    {:ok, _} = DBStorage.update_content(row, %{content: "Theirs."})

    action = fn socket -> {:noreply, Phoenix.Component.assign(socket, :switched?, true)} end
    ref = "test-ref"

    :sys.replace_state(ann.pid, fn state ->
      put_in(state.socket.assigns[:pending_after_flush], {ref, action})
    end)

    send(ann.pid, {:collab_settled, ref})
    html = render(ann)

    refute assigns_of(ann)[:switched?]
    assert html =~ "nothing was switched"
  end

  test "someone who opens a document mid-conflict sees the conflict and the kept text", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type(ann, 6, " Mine.")

    version = DBStorage.get_version(ctx.uuid, 1)
    row = DBStorage.get_content(version.uuid, "en-US")
    {:ok, _} = DBStorage.update_content(row, %{content: "Theirs."})
    {:error, :conflict} = Collab.flush(Collab.document_id(ctx.uuid, 1, "en-US"))

    {ben, _} = open(ctx, @ben, "ben-live@example.com")
    html = render(ben)

    assert assigns_of(ben).leaf_collab.conflict
    assert html =~ "collab-conflict"
    assert html =~ "collab-stash"
    # Ben's screen holds text that is not written: not "Saved".
    assert Collaborative.body_pending?(assigns_of(ben))
  end

  test "a kept text can be put back or discarded from the editor", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type(ann, 6, " Mine.")

    version = DBStorage.get_version(ctx.uuid, 1)
    row = DBStorage.get_content(version.uuid, "en-US")
    {:ok, _} = DBStorage.update_content(row, %{content: "Theirs."})
    _ = render_click(ann, "save", %{})
    _ = render_click(ann, "collab_load_saved", %{})
    assert stored(ctx).content == "Theirs."

    html = render(ann)
    refute html =~ "collab-conflict"
    assert html =~ "collab-stash"

    _ =
      render_click(ann, "collab_restore_stash", %{
        "index" => "0",
        "digest" => digest("Hello. Mine.")
      })

    assert stored(ctx).content == "Hello. Mine."
    # The copy put back goes; the text it replaced is kept instead.
    assert [%{content: "Theirs."}] = assigns_of(ann).live_stash

    _ =
      render_click(ann, "collab_discard_stash", %{"index" => "0", "digest" => digest("Theirs.")})

    refute render(ann) =~ "collab-stash"
  end

  test "a live body write names who typed it", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    render_change(ben, "update_meta", %{"title" => "Ben T", "_target" => ["title"]})
    _ = render_click(ben, "save", %{})

    type(ann, 6, " Ann typed.")
    :ok = Collab.flush(Collab.document_id(ctx.uuid, 1, "en-US"))
    _ = render(ann)

    assert %{editor_uuid: @ann} = DBStorage.post_activity([ctx.uuid])[ctx.uuid]
  end

  test "clearing a translation stops its room, so a re-added one starts empty", ctx do
    previous = Application.get_env(:phoenix_kit_publishing, :live_editing, [])

    Application.put_env(
      :phoenix_kit_publishing,
      :live_editing,
      Keyword.put(previous, :flush_after, 60_000)
    )

    on_exit(fn -> Application.put_env(:phoenix_kit_publishing, :live_editing, previous) end)

    {:ok, german} = Publishing.read_post_by_uuid(ctx.uuid, "de-DE", 1)
    {:ok, _} = Publishing.update_post(ctx.slug, german, %{"content" => ""}, publish: false)

    doc = Collab.document_id(ctx.uuid, 1, "de-DE")
    {:ok, room} = Collab.ensure_room(doc)
    Room.join(room, "s1", self(), %{name: "T"})
    %{revision: revision} = Room.snapshot(room)

    %{applied: true} =
      Room.apply_operation(room, "s1", %{
        at: 0,
        remove: 0,
        insert: "abc",
        revision: revision
      })

    :ok = Publishing.clear_translation(ctx.slug, ctx.uuid, "de-DE", 1)
    {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.uuid, "de-DE", 1)
    _ = Collab.flush(doc)

    assert stored(ctx, "de-DE").content == ""
  end

  defp make_stale_conflict(ctx) do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type(ann, 6, " Mine.")
    version = DBStorage.get_version(ctx.uuid, 1)
    row = DBStorage.get_content(version.uuid, "en-US")
    {:ok, _} = DBStorage.update_content(row, %{content: "Theirs."})
    doc = Collab.document_id(ctx.uuid, 1, "en-US")
    {:error, :conflict} = Collab.flush(doc)
    GenServer.stop(ann.pid)
    if pid = Collab.whereis(doc), do: GenServer.stop(pid)
    assert %{conflict: true} = Posts.live_stash(ctx.uuid, 1, "en-US")
  end

  test "a conflict left by a room that is gone raises no banner nothing can clear", ctx do
    make_stale_conflict(ctx)
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    # The new room holds what the row holds: no conflict, the kept text stays.
    html = render(ben)
    refute html =~ "collab-conflict"
    assert html =~ "collab-stash"
    refute Posts.live_stash(ctx.uuid, 1, "en-US").conflict

    _ = render_click(ben, "collab_load_saved", %{})
    refute render(ben) =~ "collab-conflict"
  end

  test "typing and Keep this text leave no conflict behind", ctx do
    make_stale_conflict(ctx)
    {ben, _} = open(ctx, @ben, "ben-live@example.com")
    type(ben, 7, " B.")
    :ok = Collab.flush(Collab.document_id(ctx.uuid, 1, "en-US"))
    _ = render_click(ben, "collab_keep_mine", %{})

    refute Posts.live_stash(ctx.uuid, 1, "en-US").conflict
    refute assigns_of(ben).leaf_collab.conflict
    refute render(ben) =~ "collab-conflict"
  end

  test "the editor's banner follows the row's conflict flag", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type(ann, 6, " Mine.")
    version = DBStorage.get_version(ctx.uuid, 1)
    row = DBStorage.get_content(version.uuid, "en-US")
    {:ok, _} = DBStorage.update_content(row, %{content: "Theirs."})
    doc = Collab.document_id(ctx.uuid, 1, "en-US")
    {:error, :conflict} = Collab.flush(doc)
    assert render(ann) =~ "collab-conflict"

    # Somebody else resolves it.
    :ok = Collab.reload_body(doc)
    refute render(ann) =~ "collab-conflict"
  end

  test "a new version does not copy the kept text or its conflict", ctx do
    make_stale_conflict(ctx)
    {:ok, _} = Publishing.create_version_from(ctx.slug, ctx.uuid, 1, %{}, %{})

    assert %{entries: [], conflict: false} = Posts.live_stash(ctx.uuid, 2, "en-US")
  end

  test "autosave while an untouched field still has focus keeps a colleague's save", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    render_change(ann, "update_meta", %{
      "version_label" => "Ann label",
      "_target" => ["version_label"]
    })

    render_click(ann, "field_focus", %{"field" => "title"})
    render_change(ben, "update_meta", %{"title" => "Ben's title", "_target" => ["title"]})
    _ = render_click(ben, "save", %{})
    _ = render(ann)
    send(ann.pid, :autosave)
    _ = render(ann)

    assert stored(ctx).metadata.title == "Ben's title"
    assert stored(ctx).metadata.version_label == "Ann label"
  end

  test "an untouched focused field alone is no unsaved change", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    render_click(ann, "field_focus", %{"field" => "title"})
    render_change(ben, "update_meta", %{"title" => "Ben's title", "_target" => ["title"]})
    _ = render_click(ben, "save", %{})
    _ = render(ann)

    refute assigns_of(ann).has_pending_changes
  end

  test "live typing logs one activity entry per person and document, not one per write",
       ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    doc = Collab.document_id(ctx.uuid, 1, "en-US")
    before = length(list_activities())

    for i <- 1..5 do
      type(ann, 6, " #{i}")
      :ok = Collab.flush(doc)
      _ = render(ann)
    end

    assert length(list_activities()) - before == 1
  end

  test "a reconciliation that replaces the room's text does not overwrite kept typing", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    doc = Collab.document_id(ctx.uuid, 1, "en-US")
    type(ann, 6, " MINE.")

    version = DBStorage.get_version(ctx.uuid, 1)
    row = DBStorage.get_content(version.uuid, "en-US")
    {:ok, _} = DBStorage.update_content(row, %{content: "X."})
    {:error, :conflict} = Collab.flush(doc)

    # An edit Leaf cannot place puts the session in reconciliation; its next
    # change event is adopted wholesale.
    send(
      ann.pid,
      {:leaf_operation,
       %{
         editor_id: "content-editor",
         at: 0,
         remove: 0,
         insert: "?",
         rendered: nil,
         revision: 0,
         seq: 1,
         base_length: 999
       }}
    )

    send(
      ann.pid,
      {:leaf_changed, %{editor_id: "content-editor", markdown: "Different text.", dirty: true}}
    )

    _ = render(ann)
    assert %{document: "Different text."} = Room.snapshot(Collab.room(doc))
    {:error, :conflict} = Collab.flush(doc)

    contents = Enum.map(Posts.live_stash(ctx.uuid, 1, "en-US").entries, & &1.content)
    assert "Hello. MINE." in contents
    assert "Different text." in contents
  end

  test "a switch forgets the focused field it was keeping", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    render_click(ann, "field_focus", %{"field" => "title"})
    render_change(ben, "update_meta", %{"title" => "Ben's title", "_target" => ["title"]})
    _ = render_click(ben, "save", %{})
    _ = render(ann)
    assert assigns_of(ann).focus_kept != %{}

    render_patch(ann, "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=de-DE&v=1")
    assert assigns_of(ann).focus_kept == %{}
  end

  test "a ready that Leaf will not adopt leaves the room's run alone", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    doc = Collab.document_id(ctx.uuid, 1, "en-US")
    pid = Collab.whereis(doc)
    run = fn -> room_store(pid, doc).run end
    before = run.()

    # The page's first ready is handled apart; this is a later one, as after
    # a reconnect, holding exactly the room's text.
    :sys.replace_state(ann.pid, fn state ->
      put_in(state.socket.assigns[:collab_ready_seen?], true)
    end)

    %{revision: revision} = Room.snapshot(Collab.room(doc))

    send(
      ann.pid,
      {:leaf_ready, %{editor_id: "content-editor", markdown: "Hello.", revision: revision}}
    )

    _ = render(ann)
    assert run.() == before
  end

  defp room_store(pid, doc) do
    test = self()

    :sys.replace_state(pid, fn state ->
      send(test, {:store, Process.get({Collab.Store, doc})})
      state
    end)

    assert_receive {:store, store}
    store
  end

  test "a Leaf script that does not edit live leaves the room, and its typing is saved", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    assert is_binary(assigns_of(ann).collab_doc)

    # A stale bundle: no ready, no operations, only change events.
    send(
      ann.pid,
      {:leaf_changed, %{editor_id: "content-editor", markdown: "Hello. Typed.", dirty: true}}
    )

    _ = render(ann)
    # Not on the first change: a script that edits live gets a moment to
    # send its operation.
    assert is_binary(assigns_of(ann).collab_doc)
    fire_probe(ann)
    assert assigns_of(ann).collab_doc == nil
    assert assigns_of(ann).content == "Hello. Typed."

    send(ann.pid, :autosave)
    _ = render(ann)
    assert stored(ctx).content == "Hello. Typed."
  end

  test "a Leaf script that edits live stays in the room", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type(ann, 6, " Typed.")

    send(
      ann.pid,
      {:leaf_changed, %{editor_id: "content-editor", markdown: "Hello. Typed.", dirty: true}}
    )

    _ = render(ann)
    assert is_binary(assigns_of(ann).collab_doc)
  end

  test "keystrokes typed while a new document's first save ran reach its room", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    doc = Collab.document_id(ctx.uuid, 1, "en-US")
    %{revision: revision} = Room.snapshot(Collab.room(doc))

    # What a first save leaves behind (`maybe_adopt_local/3`): the document
    # has just become live with the text of the save.
    :sys.replace_state(ann.pid, fn state ->
      put_in(state.socket.assigns[:collab_local_revision], revision)
    end)

    send(
      ann.pid,
      {:leaf_changed,
       %{editor_id: "content-editor", markdown: "Hello. Typed meanwhile.", dirty: true}}
    )

    _ = render(ann)
    assert %{document: "Hello. Typed meanwhile."} = Room.snapshot(Collab.room(doc))
  end

  test "the faces beside the document say who is editing, for screen readers too", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {_ben, _} = open(ctx, @ben, "ben-live@example.com")

    assert render(ann) =~
             ~r/id="editor-document-people"[^>]*role="group"[^>]*aria-label="[^"]*is editing"/s or
             render(ann) =~ ~r/role="group"[^>]*aria-label="[^"]*is editing"/
  end

  defp live_setting(on?) do
    previous = Application.get_env(:phoenix_kit_publishing, :live_editing, [])

    Application.put_env(
      :phoenix_kit_publishing,
      :live_editing,
      Keyword.delete(previous, :enabled)
    )

    on_exit(fn -> Application.put_env(:phoenix_kit_publishing, :live_editing, previous) end)
    {:ok, _} = Settings.update_boolean_setting("publishing_live_editing", on?)
  end

  test "a page turning live mid-session never writes its screen over an occupied room", ctx do
    live_setting(false)
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    assert assigns_of(ann).collab_doc == nil

    {:ok, _} = Settings.update_boolean_setting("publishing_live_editing", true)
    {ben, _} = open(ctx, @ben, "ben-live@example.com")
    type(ben, 6, " Ben typed.")
    doc = Collab.document_id(ctx.uuid, 1, "en-US")

    _ = render_patch(ann, "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=en-US&v=1&x=1")
    assert assigns_of(ann).collab_doc == doc
    assert %{document: "Hello. Ben typed."} = Room.snapshot(Collab.room(doc))
  end

  test "a page that turns live mid-session is not dropped on a change before its operation",
       ctx do
    live_setting(false)
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {:ok, _} = Settings.update_boolean_setting("publishing_live_editing", true)

    # A language switch joins the German room; the page did not mount again,
    # so no ready comes.
    _ = render_patch(ann, "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=de-DE&v=1")
    ref = assigns_of(ann).awaiting_buffer_ref

    send(
      ann.pid,
      {:leaf_flushed, %{editor_id: "content-editor", ref: ref, markdown: "Hallo.", dirty: false}}
    )

    _ = render(ann)
    assert assigns_of(ann).collab_doc == Collab.document_id(ctx.uuid, 1, "de-DE")

    # A blur pushed the change before the 40 ms operation; the operation
    # follows.
    send(
      ann.pid,
      {:leaf_changed, %{editor_id: "content-editor", markdown: "Hallo. X", dirty: true}}
    )

    probe = assigns_of(ann).collab_probe
    type(ann, 6, " X")
    send(ann.pid, {:publishing_collab_probe, probe.ref})
    _ = render(ann)

    refute assigns_of(ann).collab_unsupported?
    assert assigns_of(ann).collab_doc == Collab.document_id(ctx.uuid, 1, "de-DE")
  end

  test "the catch-up after a first save takes nothing once somebody else has edited", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")
    doc = Collab.document_id(ctx.uuid, 1, "en-US")
    %{revision: revision} = Room.snapshot(Collab.room(doc))

    :sys.replace_state(ann.pid, fn state ->
      put_in(state.socket.assigns[:collab_local_revision], revision)
    end)

    type(ben, 0, "Ben: ")
    _ = render(ann)

    send(
      ann.pid,
      {:leaf_changed, %{editor_id: "content-editor", markdown: "Hello. Stale.", dirty: true}}
    )

    _ = render(ann)
    assert %{document: "Ben: Hello."} = Room.snapshot(Collab.room(doc))
  end

  test "Save says the text was saved when only a kept copy is still unwritten", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type(ann, 6, " Mine.")
    doc = Collab.document_id(ctx.uuid, 1, "en-US")
    pid = Collab.whereis(doc)

    Application.put_env(:phoenix_kit_publishing, :live_keeper, {__MODULE__.Keeper, :fail})
    on_exit(fn -> Application.delete_env(:phoenix_kit_publishing, :live_keeper) end)

    :sys.replace_state(pid, fn state ->
      key = {Collab.Store, doc}
      Process.put(key, %{Process.get(key) | unkept: ["An earlier text."]})
      state
    end)

    html = render_click(ann, "save", %{})
    assert stored(ctx).content == "Hello. Mine."
    assert html =~ "a kept copy of earlier text could not be written yet"
    refute html =~ "the text was not"
  end

  defmodule Keeper do
    @moduledoc false
    def fail(_post_uuid, _version, _language, _text, _opts), do: {:error, :boom}
  end

  test "a check armed on one document never applies its change to the next", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")

    send(
      ann.pid,
      {:leaf_changed,
       %{editor_id: "content-editor", markdown: "Hello. ENGLISH TYPED.", dirty: true}}
    )

    _ = render(ann)
    %{ref: ref} = assigns_of(ann).collab_probe

    _ = render_patch(ann, "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=de-DE&v=1")
    flush_ref = assigns_of(ann).awaiting_buffer_ref

    send(
      ann.pid,
      {:leaf_flushed,
       %{editor_id: "content-editor", ref: flush_ref, markdown: "Hallo.", dirty: false}}
    )

    _ = render(ann)
    assert assigns_of(ann).collab_probe == nil

    send(ann.pid, {:publishing_collab_probe, ref})
    _ = render(ann)
    refute assigns_of(ann).content == "Hello. ENGLISH TYPED."
    send(ann.pid, :autosave)
    _ = render(ann)
    assert stored(ctx, "de-DE").content == "Hallo."
  end

  test "a Save right after a change does not decide the check of the page's script", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")

    send(
      ann.pid,
      {:leaf_changed, %{editor_id: "content-editor", markdown: "Hello. Typed.", dirty: true}}
    )

    _ = render(ann)
    _ = render_click(ann, "save", %{})
    assert is_binary(assigns_of(ann).collab_doc)
    assert assigns_of(ann).collab_probe

    # The operation follows: the page is a live one.
    type(ann, 6, " Typed.")
    fire_probe(ann)
    assert is_binary(assigns_of(ann).collab_doc)
  end

  test "a page whose text cannot be kept does not join an occupied room over it", ctx do
    live_setting(false)
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type_plain(ann, "Hello. Ann's own.")

    {:ok, _} = Settings.update_boolean_setting("publishing_live_editing", true)
    {ben, _} = open(ctx, @ben, "ben-live@example.com")
    type(ben, 6, " Ben typed.")

    Application.put_env(:phoenix_kit_publishing, :live_keeper, {__MODULE__.Keeper, :fail})
    on_exit(fn -> Application.delete_env(:phoenix_kit_publishing, :live_keeper) end)

    html = render_patch(ann, "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=en-US&v=1&x=1")
    assert assigns_of(ann).collab_doc == nil
    assert assigns_of(ann).content == "Hello. Ann's own."
    assert assigns_of(ann).has_pending_changes
    assert html =~ "could not be kept as a copy"
  end

  test "a reconciliation that cannot keep the room's text does not replace it", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")
    type(ben, 6, " Ben typed.")
    doc = Collab.document_id(ctx.uuid, 1, "en-US")
    _ = render(ann)

    Application.put_env(:phoenix_kit_publishing, :live_keeper, {__MODULE__.Keeper, :fail})
    on_exit(fn -> Application.delete_env(:phoenix_kit_publishing, :live_keeper) end)

    # An edit Leaf cannot place, then the session's own text for adoption.
    send(
      ann.pid,
      {:leaf_operation,
       %{
         editor_id: "content-editor",
         at: 0,
         remove: 0,
         insert: "?",
         rendered: nil,
         revision: Room.snapshot(Collab.room(doc)).revision,
         seq: 1,
         base_length: 999
       }}
    )

    send(
      ann.pid,
      {:leaf_changed, %{editor_id: "content-editor", markdown: "Ann's stale text.", dirty: true}}
    )

    _ = render(ann)
    assert %{document: "Hello. Ben typed."} = Room.snapshot(Collab.room(doc))
  end

  defp type_plain(view, text) do
    send(
      view.pid,
      {:leaf_changed, %{editor_id: "content-editor", markdown: text, html: "", dirty: true}}
    )

    _ = render(view)
  end

  test "an earlier document's check timer leaves the next document's check alone", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type_plain(ann, "Hello. ENGLISH.")
    %{ref: r1} = assigns_of(ann).collab_probe

    _ = render_patch(ann, "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=de-DE&v=1")
    flush_ref = assigns_of(ann).awaiting_buffer_ref

    send(
      ann.pid,
      {:leaf_flushed,
       %{editor_id: "content-editor", ref: flush_ref, markdown: "Hallo.", dirty: false}}
    )

    _ = render(ann)
    type_plain(ann, "Hallo. DEUTSCH GETIPPT.")
    %{ref: r2} = assigns_of(ann).collab_probe

    send(ann.pid, {:publishing_collab_probe, r1})
    _ = render(ann)
    assert %{ref: ^r2} = assigns_of(ann).collab_probe

    send(ann.pid, {:publishing_collab_probe, r2})
    _ = render(ann)
    send(ann.pid, :autosave)
    _ = render(ann)
    assert stored(ctx, "de-DE").content == "Hallo. DEUTSCH GETIPPT."
  end

  test "a Save during the check of the page's script waits for its answer", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type_plain(ann, "Hello. Typed.")

    html = render_click(ann, "save", %{})
    refute html =~ "Post saved"
    assert assigns_of(ann).collab_probe

    # No operation came: the script does not edit live; the Save runs then.
    fire_probe(ann)
    _ = render(ann)
    assert stored(ctx).content == "Hello. Typed."
  end

  test "a check that decides just before a switch acts leaves its change in the old document",
       ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type_plain(ann, "Hello. Typed before the switch.")
    %{ref: probe_ref} = assigns_of(ann).collab_probe

    render_click(ann, "switch_language", %{"language" => "de-DE"})
    assert_push_event(ann, "leaf-command:content-editor", %{action: "flush", ref: ref}, 1000)

    send(
      ann.pid,
      {:leaf_flushed,
       %{
         editor_id: "content-editor",
         ref: ref,
         markdown: "Hello. Typed before the switch.",
         dirty: true
       }}
    )

    # The check's timer fires, and the switch's settle is already queued
    # behind it.
    send(ann.pid, {:publishing_collab_probe, probe_ref})
    send(ann.pid, {:collab_settled, ref})
    assert_patch(ann, 3000)
    send(ann.pid, :autosave)
    _ = render(ann)

    assert stored(ctx).content == "Hello. Typed before the switch."
    assert stored(ctx, "de-DE").content == "Hallo."
  end

  test "HTML mode is not offered while the document is live", ctx do
    {_ann, html} = open(ctx, @ann, "ann-live@example.com")
    assert html =~ ~s(data-deny-html-mode="true")
  end

  @tag live_editing: false
  test "with live editing off there is no room and HTML mode stays", ctx do
    {ann, html} = open(ctx, @ann, "ann-live@example.com")
    assert assigns_of(ann).collab_doc == nil
    assert html =~ ~s(data-deny-html-mode="false")
  end

  test "a deleted version still leaves the editor read-only", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")

    send(ann.pid, {:post_version_deleted, ctx.slug, ctx.uuid, 1})
    html = render(ann)

    assert assigns_of(ann).readonly?
    assert html =~ "can&#39;t be edited"
  end

  test "a running translation still locks the editor", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")

    send(ann.pid, {:translation_started, ctx.slug, ctx.uuid, ["de-DE"], "1"})
    _ = render(ann)
    assert assigns_of(ann).translation_locked?

    render_change(ann, "update_meta", %{"title" => "Under the lock", "_target" => ["title"]})
    assert assigns_of(ann).form["title"] == "Shared"
  end

  test "the room stops once everybody has left", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    {ben, _} = open(ctx, @ben, "ben-live@example.com")

    room = Collab.whereis(Collab.document_id(ctx.uuid, 1, "en-US"))
    assert is_pid(room)
    ref = Process.monitor(room)

    # Both tabs close. The LiveViews are linked to this test through their
    # proxies, so their exits are trapped here.
    Process.flag(:trap_exit, true)

    for view <- [ann, ben], do: Process.exit(view.pid, :kill)

    assert_receive {:DOWN, ^ref, :process, ^room, :normal}, 3_000
  end

  test "the group's post list shows who is editing each post", ctx do
    {_ann, _} = open(ctx, @ann, "ann-live@example.com")

    {:ok, list, _html} =
      build_conn()
      |> put_test_scope(fake_scope(user_uuid: @ben, email: "ben-live@example.com"))
      |> live("/admin/publishing/#{ctx.slug}")

    # Beside the language Ann edits, on a core whose language switcher has
    # the `:item_extra` slot; beside the title on an older one.
    if Listing.language_slot?() do
      assert has_element?(
               list,
               ~s(tr[data-post-row="#{ctx.uuid}"] [data-language-editors="en-US"])
             )
    else
      assert has_element?(list, ~s([data-post-editors="#{ctx.uuid}"]))
    end
  end

  test "the post list follows a live patch to another group with its faces", ctx do
    {:ok, other} = Groups.add_group("Other #{System.unique_integer([:positive])}", mode: "slug")
    {:ok, post} = Posts.create_post(other["slug"], %{title: "Elsewhere", slug: "elsewhere"})

    {:ok, _} =
      Publishing.update_post(other["slug"], post, %{"content" => "Hi.", "status" => "draft"},
        publish: false
      )

    {:ok, list, _html} =
      build_conn()
      |> put_test_scope(fake_scope(user_uuid: @ben, email: "ben-live@example.com"))
      |> live("/admin/publishing/#{ctx.slug}")

    _ = render_patch(list, "/admin/publishing/#{other["slug"]}")
    assert :sys.get_state(list.pid).socket.assigns.post_editors.group == other["slug"]

    # Ann opens a post of the new group after the switch: the list hears it.
    {_ann, _} =
      open(%{ctx | slug: other["slug"], uuid: post[:uuid]}, @ann, "ann-live@example.com")

    _ = render(list)

    if Listing.language_slot?() do
      assert has_element?(
               list,
               ~s(tr[data-post-row="#{post[:uuid]}"] [data-language-editors="en-US"])
             )
    else
      assert has_element?(list, ~s([data-post-editors="#{post[:uuid]}"]))
    end
  end

  # ── Featured from the post list ──────────────────────────────────────────
  #
  # The list's Feature / Unfeature tells the post's open editors as a
  # colleague's field save does, so each one re-reads the fields it has not
  # changed (`Collaborative.apply_remote_fields/2`).

  defp post_list(ctx) do
    {:ok, list, _html} =
      build_conn()
      |> put_test_scope(fake_scope(user_uuid: @ben, email: "ben-live@example.com"))
      |> live("/admin/publishing/#{ctx.slug}")

    list
  end

  defp list_feature(list, ctx, dir) do
    list
    |> element("#post-menu-#{ctx.uuid}-content button[data-post-feature-toggle=#{dir}]")
    |> render_click()
  end

  test "a post featured from the list ticks an open editor's checkbox, and unfeatured clears it",
       ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    refute has_element?(ann, "#post-featured-checkbox[checked]")
    list = post_list(ctx)

    list_feature(list, ctx, "on")
    _ = render(ann)

    assert assigns_of(ann).form["featured"] == true
    assert has_element?(ann, "#post-featured-checkbox[checked]")
    # Taken as the stored value: nothing for Ann to save.
    refute assigns_of(ann).has_pending_changes

    list_feature(list, ctx, "off")
    _ = render(ann)

    assert assigns_of(ann).form["featured"] == false
    refute has_element?(ann, "#post-featured-checkbox[checked]")
  end

  test "a list toggle leaves an editor's own unsaved changes alone", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    list = post_list(ctx)

    # Ann has typed a title (unsaved) and has the checkbox focused.
    render_change(ann, "update_meta", %{"title" => "Ann's title", "_target" => ["title"]})
    render_click(ann, "field_focus", %{"field" => "featured"})

    list_feature(list, ctx, "on")
    _ = render(ann)

    # Her title stays; the focused checkbox keeps what it showed until blur.
    assert assigns_of(ann).form["title"] == "Ann's title"
    assert assigns_of(ann).form["featured"] == false

    render_click(ann, "field_blur", %{"field" => "featured"})
    assert assigns_of(ann).form["featured"] == true

    _ = render_click(ann, "save", %{})

    post = stored(ctx)
    assert post.metadata.title == "Ann's title"
    assert post.metadata.featured == true
  end

  test "an editor that ticked the checkbox itself keeps it, and its save writes it", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    list = post_list(ctx)

    # Ann ticks it (unsaved); the list, loaded before, features the post too
    # and then a crafted Unfeature arrives while Ann's tick is still hers.
    render_change(ann, "update_meta", %{"featured" => "true", "_target" => ["featured"]})

    render_click(list, "set_featured", %{"uuid" => ctx.uuid, "featured" => "false"})
    _ = render(ann)

    assert assigns_of(ann).form["featured"] in [true, "true"]
    assert assigns_of(ann).has_pending_changes

    _ = render_click(ann, "save", %{})
    assert stored(ctx).metadata.featured == true
  end

  # A new translation's editor hears no field notices (it has no row to
  # re-read), so its copy of the version's fields can be stale by its first
  # save: that save writes the language's own fields and only the version's
  # fields it changed.
  test "a new translation's first save keeps a list toggle made meanwhile", ctx do
    {:ok, _} =
      Settings.update_json_setting("languages_config", %{
        "languages" =>
          for {code, name, pos} <- [
                {"en-US", "English", 0},
                {"de-DE", "German", 1},
                {"fr-FR", "French", 2}
              ] do
            %{
              "code" => code,
              "name" => name,
              "is_default" => code == "en-US",
              "is_enabled" => true,
              "position" => pos
            }
          end
      })

    {ann, _} = open(ctx, @ann, "ann-live@example.com", "fr-FR")
    assert assigns_of(ann).is_new_translation == true

    list = post_list(ctx)
    list_feature(list, ctx, "on")
    _ = render(ann)

    render_change(ann, "update_meta", %{"title" => "Partagé", "_target" => ["title"]})
    _ = render_click(ann, "save", %{})

    assert stored(ctx, "fr-FR").metadata.title == "Partagé"
    assert stored(ctx).metadata.featured == true
  end

  test "a list toggle on the live version does not reach an editor of a newer draft", ctx do
    :ok = Publishing.publish_version(ctx.slug, ctx.uuid, 1)
    {:ok, _} = Publishing.create_version_from(ctx.slug, ctx.uuid, 1)

    {:ok, ann, _html} =
      build_conn()
      |> put_test_scope(fake_scope(user_uuid: @ann, email: "ann-live@example.com"))
      |> live("/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=en-US&v=2")

    _ = render(ann)
    list = post_list(ctx)

    list_feature(list, ctx, "on")
    _ = render(ann)

    {:ok, live} = Publishing.read_post_by_uuid(ctx.uuid, "en-US", 1)
    assert live.metadata.featured == true
    assert assigns_of(ann).form["featured"] == false
  end

  # What a page whose socket came back announces: the text on its screen and
  # the last revision it heard.
  defp come_back(view, markdown, revision) do
    :sys.replace_state(view.pid, fn state ->
      put_in(state.socket.assigns[:collab_fresh_mount?], false)
    end)

    send(
      view.pid,
      {:leaf_ready, %{editor_id: "content-editor", markdown: markdown, revision: revision}}
    )

    _ = render(view)
  end

  test "a page that slept through a room's end does not put its old text over the new room's",
       ctx do
    {ben, _} = open(ctx, @ben, "ben-live@example.com")
    doc = Collab.document_id(ctx.uuid, 1, "en-US")
    type(ben, 6, " Ben wrote.")
    assert :ok = Collab.flush(doc)

    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    # Heard from an earlier room, which had got further than this one.
    come_back(ann, "Hello. Old.", 40)

    assert :ok = Collab.flush(doc)
    assert %{document: "Hello. Ben wrote."} = Room.snapshot(Collab.room(doc))
    assert stored(ctx).content == "Hello. Ben wrote."
    # Typing nobody else has is not lost either.
    assert %{entries: [%{content: "Hello. Old."}]} = Posts.live_stash(ctx.uuid, 1, "en-US")
  end

  test "a page that came back with text typed offline in this room replaces, and keeps, the saved text",
       ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    doc = Collab.document_id(ctx.uuid, 1, "en-US")
    type(ann, 6, " Saved.")
    assert :ok = Collab.flush(doc)
    %{revision: revision} = Room.snapshot(Collab.room(doc))

    come_back(ann, "Hello. Typed offline.", revision)
    assert :ok = Collab.flush(doc)

    assert stored(ctx).content == "Hello. Typed offline."
    contents = Enum.map(Posts.live_stash(ctx.uuid, 1, "en-US").entries, & &1.content)
    assert "Hello. Saved." in contents
  end

  test "an edit is attributed to its writer before the room's write", ctx do
    {ann, _} = open(ctx, @ann, "ann-live@example.com")
    type(ann, 6, " Quick fix.")

    # The page may be gone by the time the room writes.
    assert DBStorage.get_post_by_uuid(ctx.uuid).updated_by_uuid == @ann
  end

  test "a new translation's save keeps what somebody else put in it meanwhile", ctx do
    {:ok, _} =
      Settings.update_json_setting("languages_config", %{
        "languages" =>
          for {code, name, pos} <- [{"en-US", "English", 0}, {"fr-FR", "French", 1}] do
            %{
              "code" => code,
              "name" => name,
              "is_default" => code == "en-US",
              "is_enabled" => true,
              "position" => pos
            }
          end
      })

    {ann, _} = open(ctx, @ann, "ann-live@example.com", "fr-FR")
    assert assigns_of(ann).is_new_translation == true

    {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.uuid, "fr-FR", 1)

    {:ok, _} =
      Publishing.update_post(
        ctx.slug,
        stored(ctx, "fr-FR"),
        %{"title" => "Collègue", "og_title" => "Le leur", "url_slug" => "collegue"},
        publish: false
      )

    render_change(ann, "update_meta", %{"title" => "Le mien", "_target" => ["title"]})
    _ = render_click(ann, "save", %{})

    fresh = stored(ctx, "fr-FR")
    assert fresh.metadata.title == "Le mien"
    assert fresh.metadata.og["title"] == "Le leur"
    assert fresh.url_slug == "collegue"
  end

  test "form recovery after a reconnect takes every field, not the first one", ctx do
    {ann, html} = open(ctx, @ann, "ann-live@example.com")
    assert html =~ ~s(phx-auto-recover="recover_meta")

    # What LiveView sends for a form it recovers.
    render_change(ann, "recover_meta", %{
      "_target" => ["slug"],
      "slug" => "shared",
      "og_title" => "Typed offline",
      "version_label" => "Spring"
    })

    assert %{"og_title" => "Typed offline", "version_label" => "Spring"} = assigns_of(ann).form
  end
end
