defmodule PhoenixKit.Modules.Publishing.CollabTest do
  @moduledoc """
  Live editing's server side: a room per document, a store that writes the
  body and nothing else, and refuses to write over a body changed outside
  the room; writers outside the room hand their body to it.
  """

  # Rooms are processes of their own: they reach the database through the
  # shared sandbox, so this module is not async.
  use PhoenixKitPublishing.DataCase, async: false

  alias Leaf.Collab.Room
  alias PhoenixKit.Modules.Publishing.Collab
  alias PhoenixKit.Modules.Publishing.Collab.Store
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts

  setup do
    on_exit(fn -> Collab.stop_all() end)

    {:ok, group} = Groups.add_group("Live #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, post} =
      Posts.create_post(group["slug"], %{title: "Shared", slug: "shared", content: "Hello."})

    {:ok, post} = Posts.read_post_by_uuid(post[:uuid])
    doc = Collab.document_id(post.uuid, 1, post.language)

    %{group: group["slug"], post: post, doc: doc}
  end

  defp body(post), do: Posts.read_post_by_uuid(post.uuid, post.language, 1) |> elem(1)

  # Another database client, which does not tell the room.
  defp write_behind_the_rooms_back(post, text) do
    version = DBStorage.get_version(post.uuid, 1)
    content = DBStorage.get_content(version.uuid, post.language)
    {:ok, _} = DBStorage.update_content(content, %{content: text})
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(100) && eventually(fun, tries - 1)
    end
  end

  defp failing_keeper(mode) do
    Application.put_env(:phoenix_kit_publishing, :live_keeper, {__MODULE__.Keeper, mode})
  end

  defmodule Keeper do
    @moduledoc false
    def fail(_post_uuid, _version, _language, _text, _opts), do: {:error, :boom}
    def raise(_post_uuid, _version, _language, _text, _opts), do: Kernel.raise("boom")
  end

  defp stash_contents(post),
    do: Enum.map(Posts.live_stash(post.uuid, 1, post.language).entries, & &1.content)

  defp stop_room(doc) do
    pid = Collab.whereis(doc)
    ref = Process.monitor(pid)
    Collab.stop_all()
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
  end

  defp edit(doc, at, insert) do
    room = Collab.room(doc)
    Room.join(room, "s-#{System.unique_integer([:positive])}", self(), %{name: "T"})
    %{revision: revision} = Room.snapshot(room)
    Room.apply_operation(room, "tester", %{at: at, remove: 0, insert: insert, revision: revision})
  end

  describe "document ids" do
    test "round-trip post, version and language" do
      assert Collab.document_id("abc", 3, "en-GB") == "abc:v3:en-GB"
      assert Collab.parse_document_id("abc:v3:en-GB") == {:ok, {"abc", 3, "en-GB"}}
      assert Collab.parse_document_id("nonsense") == :error
      assert Collab.parse_document_id(nil) == :error
    end

    test "rooms are named through :global unless the host asks for :local" do
      assert {:global, {Collab, "x:v1:en"}} = Collab.room("x:v1:en")

      previous = Application.get_env(:phoenix_kit_publishing, :live_editing, [])

      try do
        Application.put_env(:phoenix_kit_publishing, :live_editing, rooms: :local)
        assert {:via, Registry, {Collab.Registry, "x:v1:en"}} = Collab.room("x:v1:en")
      after
        Application.put_env(:phoenix_kit_publishing, :live_editing, previous)
      end
    end
  end

  describe "carets" do
    test "a blurred person's caret is kept, dimmed, two minutes by default; the host decides" do
      previous = Application.get_env(:phoenix_kit_publishing, :live_editing, [])

      put = fn opts ->
        Application.put_env(:phoenix_kit_publishing, :live_editing, Keyword.merge(previous, opts))
      end

      try do
        put.([])
        assert Collab.awareness() == [keep_on_blur: true, idle_after: 120_000]
        assert Collab.option(:interval) == nil

        put.(caret_idle_after: 5_000)
        assert Collab.awareness() == [keep_on_blur: true, idle_after: 5_000]

        put.(caret_idle_after: nil)
        assert Collab.awareness() == [keep_on_blur: true]

        put.(keep_blurred_carets: false)
        assert Collab.awareness() == true
      after
        Application.put_env(:phoenix_kit_publishing, :live_editing, previous)
      end
    end
  end

  describe "a room" do
    test "starts once per document and loads the stored body", %{doc: doc} do
      assert {:ok, name} = Collab.ensure_room(doc)
      assert {:ok, ^name} = Collab.ensure_room(doc)
      assert %{document: "Hello."} = Room.snapshot(name)
      assert is_pid(Collab.whereis(doc))
    end

    test "writes an edit back to the row, body only", %{doc: doc, post: post} do
      {:ok, _} = Collab.ensure_room(doc)
      Phoenix.PubSub.subscribe(Collab.pubsub(), Collab.topic(doc))

      %{applied: true, revision: revision} = edit(doc, 6, " World.")
      assert :ok = Collab.flush(doc)

      assert_receive {:publishing_body_saved, ^doc, ^revision}
      saved = body(post)
      assert saved.content == "Hello. World."
      assert saved.metadata.title == "Shared"
    end

    test "stops on its own once nobody has been in it a while, flushing first", %{
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      pid = Collab.whereis(doc)
      ref = Process.monitor(pid)

      # This test process is the one session; it leaves and the idle timer
      # (300 ms in the test config) takes the room down.
      task =
        Task.async(fn ->
          edit(doc, 0, "Hi. ")
          :ok
        end)

      Task.await(task)

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
      assert body(post).content == "Hi. Hello."
      assert Collab.whereis(doc) == nil
    end
  end

  describe "a room's lifetime" do
    test "a room nobody joins stops on its own", %{doc: doc} do
      {:ok, _} = Collab.ensure_room(doc)
      pid = Collab.whereis(doc)
      ref = Process.monitor(pid)

      # idle_after is 300 ms in the test config.
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    end

    test "a killed room is not restarted; the next editor starts a fresh one", %{doc: doc} do
      {:ok, _} = Collab.ensure_room(doc)
      pid = Collab.whereis(doc)
      ref = Process.monitor(pid)

      # What `:global` does to one of two rooms after a netsplit heals.
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      Process.sleep(50)
      assert Collab.whereis(doc) == nil

      assert {:ok, _} = Collab.ensure_room(doc)
      assert Collab.whereis(doc) != pid
    end
  end

  describe "the store" do
    test "refuses to write over a body changed outside the room", %{doc: doc, post: post} do
      {:ok, _} = Collab.ensure_room(doc)
      Phoenix.PubSub.subscribe(Collab.pubsub(), Collab.topic(doc))
      edit(doc, 6, " Mine.")

      # Another database client, which did not tell the room.
      version = DBStorage.get_version(post.uuid, 1)

      content = DBStorage.get_content(version.uuid, post.language)

      {:ok, _} =
        DBStorage.update_content(content, %{content: "Theirs."})

      assert {:error, :conflict} = Collab.flush(doc)
      assert_receive {:leaf_conflict, %{document_id: ^doc}}
      assert body(post).content == "Theirs."

      # "Load the saved text": the room takes theirs and the conflict ends.
      assert :ok = Collab.reload_body(doc)
      assert %{document: "Theirs."} = Room.snapshot(Collab.room(doc))
      assert :ok = Collab.flush(doc)
    end

    test "keep mine writes the room's text over the other copy", %{doc: doc, post: post} do
      {:ok, _} = Collab.ensure_room(doc)
      edit(doc, 6, " Mine.")

      version = DBStorage.get_version(post.uuid, 1)
      content = DBStorage.get_content(version.uuid, post.language)

      {:ok, _} =
        DBStorage.update_content(content, %{content: "Theirs."})

      assert {:error, :conflict} = Collab.flush(doc)
      assert :ok = Collab.overwrite_body(doc)
      assert body(post).content == "Hello. Mine."
    end

    test "reads nothing for a row that does not exist" do
      assert Store.read("00000000-0000-7000-8000-000000000000:v1:en") == :error
      assert Store.load("garbage") == :error
    end
  end

  describe "writers outside the room" do
    test "a save that carries a body hands it to the open room", %{
      group: group,
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      Phoenix.PubSub.subscribe(Collab.pubsub(), Collab.topic(doc))

      # What an AI translation, the machine API or an import does.
      {:ok, _} = Posts.update_post(group, post, %{"content" => "Translated."}, publish: false)

      assert_receive {:leaf_collab_adopted, %{document: "Translated."}}
      assert %{document: "Translated."} = Room.snapshot(Collab.room(doc))
      # The room's own write then agrees with the row: no conflict.
      assert :ok = Collab.flush(doc)
    end

    test "a save without a body leaves the stored body and title alone", %{
      group: group,
      post: post
    } do
      # The post map is stale: somebody's live typing already moved the row.
      version = DBStorage.get_version(post.uuid, 1)
      content = DBStorage.get_content(version.uuid, post.language)

      {:ok, _} =
        DBStorage.update_content(content, %{
          content: "Typed live.",
          title: "Retitled live"
        })

      {:ok, _} = Posts.update_post(group, post, %{"status" => "archived"}, publish: false)

      saved = body(post)
      assert saved.content == "Typed live."
      assert saved.metadata.title == "Retitled live"
    end

    test "a save without a slug keeps the stored one, not the caller's copy", %{
      group: group,
      post: post
    } do
      {:ok, _} = Posts.update_post(group, post, %{"slug" => "renamed"}, publish: false)
      # `post` still says "shared".
      {:ok, _} = Posts.update_post(group, post, %{"version_label" => "v1"}, publish: false)

      assert {:ok, %{slug: "renamed"}} = Posts.read_post_by_uuid(post.uuid)
    end

    test "nothing happens when no room is open", %{post: post} do
      assert Collab.replace_body(post.uuid, 1, post.language, "x") == :ok
    end
  end

  describe "a body written outside the room, then typing" do
    test "is no conflict: the typing is written on top of the outside text", %{
      group: group,
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      # Somebody is in the document, so the room does not idle out.
      Room.join(Collab.room(doc), "s-in", self(), %{name: "T"})

      {:ok, _} = Posts.update_post(group, post, %{"content" => "Translated."}, publish: false)
      assert %{document: "Translated."} = Room.snapshot(Collab.room(doc))

      # Somebody types before the room's next write.
      %{applied: true} = edit(doc, 11, " Typed.")

      assert :ok = Collab.flush(doc)
      assert body(post).content == "Translated. Typed."
    end

    test "is saved when the room stops right after", %{group: group, doc: doc, post: post} do
      {:ok, _} = Collab.ensure_room(doc)
      # Somebody is in the document, so the room does not idle out.
      Room.join(Collab.room(doc), "s-in", self(), %{name: "T"})
      {:ok, _} = Posts.update_post(group, post, %{"content" => "Translated."}, publish: false)
      %{applied: true} = edit(doc, 11, " Typed.")

      pid = Collab.whereis(doc)
      ref = Process.monitor(pid)
      Collab.stop_all()
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000

      assert body(post).content == "Translated. Typed."
    end

    test "after Load saved, more typing is written without a new conflict", %{
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      # Somebody is in the document, so the room does not idle out.
      Room.join(Collab.room(doc), "s-in", self(), %{name: "T"})
      edit(doc, 6, " Mine.")
      write_behind_the_rooms_back(post, "Theirs.")
      assert {:error, :conflict} = Collab.flush(doc)

      assert :ok = Collab.reload_body(doc)
      %{applied: true} = edit(doc, 7, " More.")

      assert :ok = Collab.flush(doc)
      assert body(post).content == "Theirs. More."
    end

    test "after Keep this text, more typing is written without a new conflict", %{
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      # Somebody is in the document, so the room does not idle out.
      Room.join(Collab.room(doc), "s-in", self(), %{name: "T"})
      edit(doc, 6, " Mine.")
      write_behind_the_rooms_back(post, "Theirs.")
      assert {:error, :conflict} = Collab.flush(doc)

      assert :ok = Collab.overwrite_body(doc)
      %{applied: true} = edit(doc, 12, " More.")

      assert :ok = Collab.flush(doc)
      assert body(post).content == "Hello. Mine. More."
    end
  end

  describe "text the row refuses" do
    test "is kept on the row when the room stops, and the editors are told", %{
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      Phoenix.PubSub.subscribe(Collab.pubsub(), Collab.topic(doc))
      edit(doc, 6, " Mine.")
      write_behind_the_rooms_back(post, "Theirs.")

      pid = Collab.whereis(doc)
      ref = Process.monitor(pid)
      Collab.stop_all()
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000

      assert body(post).content == "Theirs."
      assert_receive {:publishing_live_stash, ^doc}

      assert %{conflict: true, entries: [%{content: "Hello. Mine."}]} =
               Posts.live_stash(post.uuid, 1, post.language)
    end

    test "is replaced while the conflict lasts and goes once its text is saved", %{
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      edit(doc, 6, " Mine.")
      write_behind_the_rooms_back(post, "Theirs.")
      assert {:error, :conflict} = Collab.flush(doc)
      edit(doc, 12, " More.")
      assert {:error, :conflict} = Collab.flush(doc)

      assert %{conflict: true, entries: [%{content: "Hello. Mine. More."}]} =
               Posts.live_stash(post.uuid, 1, post.language)

      assert :ok = Collab.overwrite_body(doc)
      assert body(post).content == "Hello. Mine. More."
      # The room's copy goes (its text is saved); the text it overwrote is kept.
      assert %{conflict: false, entries: [%{content: "Theirs."}]} =
               Posts.live_stash(post.uuid, 1, post.language)
    end

    test "survives Load saved, and can be put back or discarded", %{doc: doc, post: post} do
      {:ok, _} = Collab.ensure_room(doc)
      edit(doc, 6, " Mine.")
      write_behind_the_rooms_back(post, "Theirs.")
      assert {:error, :conflict} = Collab.flush(doc)

      assert :ok = Collab.reload_body(doc)
      assert body(post).content == "Theirs."

      assert %{conflict: false, entries: [%{content: "Hello. Mine."}]} =
               Posts.live_stash(post.uuid, 1, post.language)

      assert :ok = Collab.restore_body(doc, "Hello. Mine.")
      assert body(post).content == "Hello. Mine."
      # The copy put back goes; the text it replaced is kept in its place.
      assert %{entries: [%{content: "Theirs."}]} = Posts.live_stash(post.uuid, 1, post.language)

      edit(doc, 0, "X")
      write_behind_the_rooms_back(post, "Theirs again.")
      assert {:error, :conflict} = Collab.flush(doc)
      assert :ok = Collab.reload_body(doc)

      assert {:error, :not_found} =
               Posts.discard_live_stash(post.uuid, 1, post.language, 0, "something else")

      assert :ok = Posts.discard_live_stash(post.uuid, 1, post.language, 0, "XHello. Mine.")
      assert %{entries: [%{content: "Theirs."}]} = Posts.live_stash(post.uuid, 1, post.language)
    end

    test "a field save keeps the copy", %{group: group, doc: doc, post: post} do
      {:ok, _} = Collab.ensure_room(doc)
      edit(doc, 6, " Mine.")
      write_behind_the_rooms_back(post, "Theirs.")
      assert {:error, :conflict} = Collab.flush(doc)

      {:ok, fresh} = Posts.read_post_by_uuid(post.uuid, post.language, 1)
      {:ok, _} = Posts.update_post(group, fresh, %{"title" => "Retitled"}, publish: false)

      assert %{entries: [%{content: "Hello. Mine."}]} =
               Posts.live_stash(post.uuid, 1, post.language)
    end
  end

  describe "writers outside the room, out of order" do
    test "a late notice of an older write does not put the older text back", %{
      group: group,
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      Room.join(Collab.room(doc), "s-in", self(), %{name: "T"})

      # Writer A commits "X" and stalls before telling the room…
      write_behind_the_rooms_back(post, "X")
      # …writer B commits "Y" and tells it; the room writes, nothing to do.
      {:ok, fresh} = Posts.read_post_by_uuid(post.uuid, post.language, 1)
      {:ok, _} = Posts.update_post(group, fresh, %{"content" => "Y"}, publish: false)
      assert :ok = Collab.flush(doc)

      # A's notice finally arrives.
      :ok = Collab.replace_body(post.uuid, 1, post.language, "X")

      assert %{document: "Y"} = Room.snapshot(Collab.room(doc))
      assert :ok = Collab.flush(doc)
      assert body(post).content == "Y"
    end
  end

  describe "re-review: kept text and the conflict flag" do
    test "a new room's refusal does not overwrite the kept text of an earlier room", %{
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      edit(doc, 6, " First room.")
      write_behind_the_rooms_back(post, "Theirs.")
      stop_room(doc)

      assert %{entries: [%{content: "Hello. First room."}]} =
               Posts.live_stash(post.uuid, 1, post.language)

      {:ok, _} = Collab.ensure_room(doc)
      edit(doc, 7, " Second room.")
      write_behind_the_rooms_back(post, "Other.")
      assert {:error, :conflict} = Collab.flush(doc)

      contents = Enum.map(Posts.live_stash(post.uuid, 1, post.language).entries, & &1.content)
      assert "Hello. First room." in contents
      assert "Theirs. Second room." in contents
    end

    test "Use this text during a conflict keeps the conflicting text", %{doc: doc, post: post} do
      {:ok, _} = Collab.ensure_room(doc)
      edit(doc, 6, " R.")
      write_behind_the_rooms_back(post, "X.")
      {:error, :conflict} = Collab.flush(doc)
      :ok = Collab.reload_body(doc)
      edit(doc, 2, " U.")
      write_behind_the_rooms_back(post, "Y.")
      {:error, :conflict} = Collab.flush(doc)

      assert :ok = Collab.restore_body(doc, "Hello. R.")
      assert body(post).content == "Hello. R."

      contents = Enum.map(Posts.live_stash(post.uuid, 1, post.language).entries, & &1.content)
      assert "X. U." in contents
      refute "Hello. R." in contents
      assert %{conflict: false} = Posts.live_stash(post.uuid, 1, post.language)
    end

    test "Use this text keeps the text it replaces", %{doc: doc, post: post} do
      {:ok, _} = Collab.ensure_room(doc)
      edit(doc, 6, " R.")
      write_behind_the_rooms_back(post, "X.")
      {:error, :conflict} = Collab.flush(doc)
      :ok = Collab.reload_body(doc)

      # Unflushed typing, no conflict.
      edit(doc, 2, " typed")
      assert :ok = Collab.restore_body(doc, "Hello. R.")

      contents = Enum.map(Posts.live_stash(post.uuid, 1, post.language).entries, & &1.content)
      assert body(post).content == "Hello. R."
      assert "X. typed" in contents
    end

    test "a stale conflict flag is cleared once a room agrees with the row", %{
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      edit(doc, 6, " Mine.")
      write_behind_the_rooms_back(post, "Theirs.")
      stop_room(doc)
      assert %{conflict: true} = Posts.live_stash(post.uuid, 1, post.language)

      {:ok, _} = Collab.ensure_room(doc)

      assert %{conflict: false, entries: [%{content: "Hello. Mine."}]} =
               Posts.live_stash(post.uuid, 1, post.language)

      assert :ok = Collab.reload_body(doc)
      assert :ok = Collab.flush(doc)
      refute Posts.live_stash(post.uuid, 1, post.language).conflict
    end

    test "the agreed text is never forgotten, however long a conflict lasts", %{doc: doc} do
      {:ok, _} = Store.load(doc)

      for i <- 1..600, do: :ok = Store.save(doc, %{document: "Hello. #{i}", revision: i})

      # Nobody else wrote: the row still holds the agreed "Hello.".
      assert :ok = Store.flush(doc, %{document: "Hello. done", revision: 601})
    end

    test "a room loaded before its row existed does not write over the row that appears", %{
      post: post
    } do
      doc = Collab.document_id(post.uuid, 1, "fr")
      assert Store.load(doc) == :error

      version = DBStorage.get_version(post.uuid, 1)

      {:ok, _} =
        DBStorage.create_content(%{
          version_uuid: version.uuid,
          language: "fr",
          title: "",
          content: "Fresh."
        })

      assert {:error, :conflict} = Store.flush(doc, %{document: "Typed.", revision: 1})
      assert DBStorage.get_content(version.uuid, "fr").content == "Fresh."
      assert %{entries: [%{content: "Typed."}]} = Posts.live_stash(post.uuid, 1, "fr")
    end
  end

  describe "re-review: outside writes" do
    test "a write that re-sends the stored body keeps the room's unwritten typing", %{
      group: group,
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      %{applied: true} = edit(doc, 6, " Mine.")

      {:ok, _} = Posts.update_post(group, post, %{"content" => "Hello."}, publish: false)

      assert %{document: "Hello. Mine."} = Room.snapshot(Collab.room(doc))
      :ok = Collab.flush(doc)
      assert body(post).content == "Hello. Mine."
    end

    test "a write inside a transaction that rolls back is not handed to the room", %{
      group: group,
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      edit(doc, 6, " Mine.")
      repo = PhoenixKit.RepoHelper.repo()

      {:error, :undo} =
        repo.transaction(fn ->
          {:ok, _} =
            Posts.update_post(group, post, %{"content" => "Rolled back."}, publish: false)

          repo.rollback(:undo)
        end)

      assert %{document: "Hello. Mine."} = Room.snapshot(Collab.room(doc))
      assert :ok = Collab.flush(doc)
      assert body(post).content == "Hello. Mine."
    end
  end

  describe "round 3: outside writers between a hand-over's steps" do
    test "two outside writers back to back keep the room's only copy of the typing", %{
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      %{applied: true} = edit(doc, 6, " MINE-ONLY-COPY.")
      pid = Collab.whereis(doc)
      test_pid = self()

      # A second writer that does not take the lock commits between the
      # room's adoption of T1 and the write that follows it.
      hook = fn
        :armed, {:in, {:"$gen_call", _, {:adopt, _, "T1."}}}, _ ->
          :adopted

        :adopted, {:in, {:"$gen_call", _, :flush_now}}, _ ->
          write_behind_the_rooms_back(post, "T2.")
          send(test_pid, :t2_committed)
          :done

        st, _, _ ->
          st
      end

      :ok = :sys.install(pid, {hook, :armed})

      write_behind_the_rooms_back(post, "T1.")
      :ok = Collab.replace_body(post.uuid, 1, post.language, "T1.")
      assert_received :t2_committed
      :ok = Collab.replace_body(post.uuid, 1, post.language, "T2.")

      assert Enum.any?(stash_contents(post), &String.contains?(&1, "MINE-ONLY-COPY"))
      assert "T1." in stash_contents(post)
      assert body(post).content == "T2."
    end

    test "a writer that puts the old text back after a hand-over is not overwritten", %{
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      Room.join(Collab.room(doc), "s-in", self(), %{name: "T"})
      pid = Collab.whereis(doc)

      hook = fn
        :armed, {:in, {:"$gen_call", _, {:adopt, _, "T1."}}}, _ ->
          :adopted

        :adopted, {:in, {:"$gen_call", _, :flush_now}}, _ ->
          write_behind_the_rooms_back(post, "Hello.")
          :done

        st, _, _ ->
          st
      end

      :ok = :sys.install(pid, {hook, :armed})
      write_behind_the_rooms_back(post, "T1.")
      :ok = Collab.replace_body(post.uuid, 1, post.language, "T1.")
      :ok = Collab.replace_body(post.uuid, 1, post.language, "Hello.")

      assert body(post).content == "Hello."
      assert %{document: "Hello."} = Room.snapshot(Collab.room(doc))
    end

    test "typing that lands between the last look at the room and the hand-over is kept", %{
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      %{applied: true} = edit(doc, 6, " A.")
      pid = Collab.whereis(doc)
      dummy = spawn(fn -> Process.sleep(:infinity) end)

      hook = fn
        0, {:in, {:"$gen_call", _, :flush_now}}, _ ->
          1

        1, {:in, {:"$gen_call", _, :snapshot}}, _ ->
          send(
            pid,
            {:"$gen_call", {dummy, make_ref()},
             {:apply, "typist", %{at: 0, remove: 0, insert: "TYPED-IN-WINDOW ", revision: nil}}}
          )

          :done

        st, _, _ ->
          st
      end

      write_behind_the_rooms_back(post, "T.")
      :ok = :sys.install(pid, {hook, 0})
      :ok = Collab.replace_body(post.uuid, 1, post.language, "T.")

      assert Enum.any?(stash_contents(post), &String.contains?(&1, "TYPED-IN-WINDOW"))
    end

    test "an outside writer commits under the document's lock", %{
      group: group,
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      edit(doc, 6, " Mine.")
      test_pid = self()

      holder =
        spawn(fn ->
          true = :global.set_lock({{Collab, doc}, self()}, [node()])
          send(test_pid, :locked)

          receive do
            :release -> :global.del_lock({{Collab, doc}, self()}, [node()])
          end
        end)

      assert_receive :locked

      writer =
        Task.async(fn ->
          Posts.update_post(group, post, %{"content" => "Outside."}, publish: false)
        end)

      Process.sleep(300)
      # Nothing committed while somebody else holds the document.
      refute body(post).content == "Outside."

      send(holder, :release)
      assert {:ok, _} = Task.await(writer, 15_000)
      assert body(post).content == "Outside."
      assert %{document: "Outside."} = Room.snapshot(Collab.room(doc))
    end

    test "Keep this text keeps the stored text it overwrites", %{doc: doc, post: post} do
      {:ok, _} = Collab.ensure_room(doc)
      edit(doc, 6, " Mine.")
      write_behind_the_rooms_back(post, "Theirs.")
      {:error, :conflict} = Collab.flush(doc)

      assert :ok = Collab.overwrite_body(doc)
      assert body(post).content == "Hello. Mine."
      assert "Theirs." in stash_contents(post)
    end

    test "young kept copies are not pushed out by more than ten newer ones", %{post: post} do
      for i <- 1..12, do: :ok = Posts.keep_live_text(post.uuid, 1, post.language, "Copy #{i}")

      assert length(stash_contents(post)) == 12
    end

    test "discarding the last copy with no room open ends the conflict", %{doc: doc, post: post} do
      {:ok, _} = Collab.ensure_room(doc)
      edit(doc, 6, " Mine.")
      write_behind_the_rooms_back(post, "Theirs.")
      stop_room(doc)

      assert %{conflict: true, entries: [%{content: text}]} =
               Posts.live_stash(post.uuid, 1, post.language)

      :ok = Posts.discard_live_stash(post.uuid, 1, post.language, 0, text)
      assert %{conflict: false, entries: []} = Posts.live_stash(post.uuid, 1, post.language)
    end
  end

  describe "round 4: keeps that fail, slow rooms, the lock's wait" do
    setup do
      on_exit(fn -> Application.delete_env(:phoenix_kit_publishing, :live_keeper) end)
      :ok
    end

    test "a hand-over the caller has given up on prepares nothing", %{doc: doc} do
      {:ok, _} = Store.load(doc)
      past = Collab.now_ms() - 1

      assert {:error, :late} = Store.prepare(doc, "New.", "Hello.", past)
      assert %{pending: nil} = Process.get({Store, doc})
    end

    test "an edit the hand-over cannot keep stops the adoption", %{doc: doc} do
      {:ok, _} = Store.load(doc)
      :ok = Store.save(doc, %{document: "Hello. typed", revision: 1})

      failing_keeper(:fail)
      assert {:error, _} = Store.prepare(doc, "New.", "Hello.")
    end

    test "an edit that could not be kept as the adoption landed is kept at the next write", %{
      doc: doc,
      post: post
    } do
      {:ok, _} = Store.load(doc)
      :ok = Store.prepare(doc, "New.", "Hello.")
      :ok = Store.save(doc, %{document: "Hello. typed", revision: 1})

      failing_keeper(:fail)
      :ok = Store.save(doc, %{document: "New.", revision: 2})
      assert stash_contents(post) == []

      Application.delete_env(:phoenix_kit_publishing, :live_keeper)
      _ = Store.flush(doc, %{document: "New.", revision: 2})
      assert "Hello. typed" in stash_contents(post)
    end

    test "a room does not count as written while a kept copy is still unwritten", %{
      doc: doc,
      post: post
    } do
      {:ok, _} = Store.load(doc)
      :ok = Store.prepare(doc, "New.", "Hello.")
      :ok = Store.save(doc, %{document: "Hello. typed", revision: 1})
      failing_keeper(:fail)
      :ok = Store.save(doc, %{document: "New.", revision: 2})
      # The outside write the room adopted.
      write_behind_the_rooms_back(post, "New.")

      # The body is written, but the room stays unwritten while the copy is.
      assert {:error, :store} = Store.flush(doc, %{document: "New.", revision: 2})
      assert body(post).content == "New."

      Application.delete_env(:phoenix_kit_publishing, :live_keeper)
      assert :ok = Store.flush(doc, %{document: "New.", revision: 2})
      assert "Hello. typed" in stash_contents(post)
    end

    test "a keep that raises during an outside write fails neither the write nor the text", %{
      group: group,
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      %{applied: true} = edit(doc, 6, " Mine.")
      failing_keeper(:raise)

      assert {:ok, _} = Posts.update_post(group, post, %{"content" => "Outside."}, publish: false)
      assert body(post).content == "Outside."

      # The room's text could not be kept, so it was not replaced.
      assert %{document: "Hello. Mine."} = Room.snapshot(Collab.room(doc))
    end

    @tag timeout: 60_000
    test "an adoption the room answers too late still reaches the editors", %{
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      pid = Collab.whereis(doc)
      # Somebody is in the document, so the room does not idle out.
      Room.join(Collab.room(doc), "s-in", self(), %{name: "T"})
      Phoenix.PubSub.subscribe(Collab.pubsub(), Collab.topic(doc))

      hook = fn
        # Busy past the caller's 5 s call timeout, then adopts all the same.
        :armed, {:in, {:"$gen_call", _, {:adopt, _, "Outside."}}}, _ ->
          Process.sleep(5_500)
          :done

        st, _, _ ->
          st
      end

      :ok = :sys.install(pid, {hook, :armed})
      write_behind_the_rooms_back(post, "Outside.")
      :ok = Collab.replace_body(post.uuid, 1, post.language, "Outside.")

      assert_receive {:leaf_collab_adopted, %{document: "Outside."}}, 2_000
    end

    test "ending the run keeps the room's text the row holds too", %{doc: doc, post: post} do
      {:ok, _} = Collab.ensure_room(doc)
      %{applied: true} = edit(doc, 6, " Written.")
      assert :ok = Collab.flush(doc)

      # What replaces the room's text is written over the row next.
      assert :ok = Collab.seal_run(doc)
      assert "Hello. Written." in stash_contents(post)
    end

    test "ending the run keeps the room's unwritten text", %{doc: doc, post: post} do
      {:ok, _} = Collab.ensure_room(doc)
      %{applied: true} = edit(doc, 6, " Unwritten.")

      assert :ok = Collab.seal_run(doc)
      assert "Hello. Unwritten." in stash_contents(post)
    end

    @tag timeout: 60_000
    test "a busy lock delays a writer a few seconds at most, and the room catches up", %{
      group: group,
      doc: doc,
      post: post
    } do
      {:ok, _} = Collab.ensure_room(doc)
      %{applied: true} = edit(doc, 6, " Typed.")
      test_pid = self()

      holder =
        spawn(fn ->
          true = :global.set_lock({{Collab, doc}, self()}, [node()])
          send(test_pid, :locked)

          receive do
            :release -> :global.del_lock({{Collab, doc}, self()}, [node()])
          end
        end)

      assert_receive :locked
      started = System.monotonic_time(:millisecond)
      assert {:ok, _} = Posts.update_post(group, post, %{"content" => "Outside."}, publish: false)
      assert System.monotonic_time(:millisecond) - started < 4_000
      send(holder, :release)

      assert eventually(fn -> Room.snapshot(Collab.room(doc)).document == "Outside." end)
      assert body(post).content == "Outside."
    end

    test "kept copies stay within a byte budget, logged with the document", %{post: post} do
      big = String.duplicate("x", 150_000)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for i <- 1..12,
              do: :ok = Posts.keep_live_text(post.uuid, 1, post.language, "#{i} " <> big)
        end)

      entries = stash_contents(post)
      assert length(entries) == 10
      assert hd(entries) =~ ~r/^12 /
      assert log =~ Collab.document_id(post.uuid, 1, post.language)
      refute log =~ big
    end
  end

  describe "write_live_body/5" do
    test "re-derives the version's tags from the body", %{post: post} do
      assert :ok = Posts.write_live_body(post.uuid, 1, post.language, "Now with #elixir.", nil)

      version = DBStorage.get_version(post.uuid, 1)
      assert version.data["tags"] == ["elixir"]
    end

    test "answers :not_found for a row that is gone", %{post: post} do
      assert {:error, :not_found} = Posts.write_live_body(post.uuid, 9, post.language, "x", nil)
    end

    # A listing rebuild drops the file guard's index (`FileGuard.current_generation/0`
    # moves), so the generation tells whether a flush rebuilt the group's listing.
    test "a draft's flush leaves the listing alone; the live version's rebuilds it",
         %{group: group, post: post} do
      alias PhoenixKit.Modules.Publishing.PostAccess.FileGuard
      alias PhoenixKit.Modules.Publishing.Versions

      :ok = Versions.publish_version(group, post.uuid, 1)
      {:ok, _} = Versions.create_version_from(group, post.uuid, 1)

      FileGuard.invalidate()
      before = FileGuard.current_generation()
      assert :ok = Posts.write_live_body(post.uuid, 2, post.language, "Draft words.", nil)
      assert FileGuard.current_generation() == before, "a draft's flush rebuilt the listing"

      assert :ok = Posts.write_live_body(post.uuid, 1, post.language, "Live words.", nil)
      refute FileGuard.current_generation() == before
    end

    test "a draft's flush that starts using a file drops the file guard's index",
         %{group: group, post: post} do
      alias PhoenixKit.Modules.Publishing.PostAccess.FileGuard
      alias PhoenixKit.Modules.Publishing.Versions

      :ok = Versions.publish_version(group, post.uuid, 1)
      {:ok, _} = Versions.create_version_from(group, post.uuid, 1)

      FileGuard.invalidate()
      before = FileGuard.current_generation()
      file = "/file/019b0000-0000-7000-8000-000000000001/original"
      assert :ok = Posts.write_live_body(post.uuid, 2, post.language, "![x](#{file})", nil)
      refute FileGuard.current_generation() == before
    end
  end
end
