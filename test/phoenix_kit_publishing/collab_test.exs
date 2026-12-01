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

      {:ok, _} = Posts.update_post(group, post, %{"content" => "Translated."}, publish: false)
      assert %{document: "Translated."} = Room.snapshot(Collab.room(doc))

      # Somebody types before the room's next write.
      %{applied: true} = edit(doc, 11, " Typed.")

      assert :ok = Collab.flush(doc)
      assert body(post).content == "Translated. Typed."
    end

    test "is saved when the room stops right after", %{group: group, doc: doc, post: post} do
      {:ok, _} = Collab.ensure_room(doc)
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
      assert %{conflict: false, entries: []} = Posts.live_stash(post.uuid, 1, post.language)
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
      assert %{entries: []} = Posts.live_stash(post.uuid, 1, post.language)

      edit(doc, 0, "X")
      write_behind_the_rooms_back(post, "Theirs again.")
      assert {:error, :conflict} = Collab.flush(doc)
      assert :ok = Collab.reload_body(doc)

      assert {:error, :not_found} =
               Posts.discard_live_stash(post.uuid, 1, post.language, 0, "something else")

      assert :ok = Posts.discard_live_stash(post.uuid, 1, post.language, 0, "XHello. Mine.")
      assert %{entries: []} = Posts.live_stash(post.uuid, 1, post.language)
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

  describe "write_live_body/5" do
    test "re-derives the version's tags from the body", %{post: post} do
      assert :ok = Posts.write_live_body(post.uuid, 1, post.language, "Now with #elixir.", nil)

      version = DBStorage.get_version(post.uuid, 1)
      assert version.data["tags"] == ["elixir"]
    end

    test "answers :not_found for a row that is gone", %{post: post} do
      assert {:error, :not_found} = Posts.write_live_body(post.uuid, 9, post.language, "x", nil)
    end
  end
end
