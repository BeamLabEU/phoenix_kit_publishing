defmodule PhoenixKitPublishing.LeafInternalsConformanceTest do
  @moduledoc """
  Live editing (`Publishing.Collab`, `Collab.Store`,
  `Web.Editor.Collaborative`) leans on parts of Leaf that are not its
  documented API, which is why `mix.exs` keeps Leaf below its next minor. Each such
  part is pinned here, so a Leaf that changes one fails loudly instead of
  quietly losing text. Raise the Leaf ceiling only together with this test.
  """

  use ExUnit.Case, async: true

  alias Leaf.Collab.Room
  alias PhoenixKit.Modules.Publishing.Collab

  defmodule RecordingStore do
    @moduledoc false
    @behaviour Leaf.Collab.Store

    @impl true
    def load(_document_id), do: {:ok, %{document: "Hello.", revision: 0}}

    @impl true
    def save(document_id, snapshot) do
      send(String.to_existing_atom(document_id), {:saved, snapshot})
      :ok
    end

    @impl true
    def flush(_document_id, _snapshot), do: :ok
  end

  setup do
    name = {:global, {__MODULE__, make_ref()}}
    pubsub = Collab.pubsub()
    # The store tells this test what the room saved, by the document's id.
    me = :"leaf_internals_#{System.unique_integer([:positive])}"
    Process.register(self(), me)

    {:ok, pid} =
      Room.start_link(
        name: name,
        pubsub: pubsub,
        topic: "leaf-internals-#{System.unique_integer([:positive])}",
        document_id: Atom.to_string(me),
        store: RecordingStore
      )

    # Linked to the test process, the room goes with it; stopping one that is
    # already gone is fine.
    on_exit(fn ->
      try do
        GenServer.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    %{room: name, pid: pid}
  end

  test "the room's calls and their answers keep the shapes live editing reads", %{room: room} do
    assert %{document: "Hello.", revision: 0, ops: _} = Room.snapshot(room)
    assert :ok = Room.join(room, "s1", self(), %{name: "T"})

    assert %{applied: true, document: "Hello. A", entry: %{}, revision: 1} =
             Room.apply_operation(room, "s1", %{at: 6, remove: 0, insert: " A", revision: 0})

    assert_receive {:saved, %{document: "Hello. A", revision: 1}}

    assert %{document: "X.", revision: 2, entry: %{adopted: true}, ops: _} =
             Room.adopt(room, "outside", "X.")

    # The store hears an adoption through save/2, synchronously, like an edit.
    assert_receive {:saved, %{document: "X.", revision: 2}}
    assert :ok = Room.flush_now(room)
    assert :ok = Room.leave(room, "s1")
  end

  # The dimmed faces beside "also editing" (`Collaborative.others/1`) read
  # a kept caret's `focused` from the people Leaf hands the editor, matched
  # by name and colour; `Collab.awareness/0` asks for the kept carets.
  test "a caret kept from a blur reaches the people unfocused", %{room: room} do
    assert :ok = Room.join(room, "s1", self(), %{name: "Ann", color: "#f00"})
    assert :ok = Room.join(room, "s2", self(), %{name: "Ben"})
    assert :ok = Room.put_cursor(room, "s1", 3, 3, %{focused: false, revision: 0, seq: 0})

    assert [%{id: "s1", label: "Ann", color: "#f00", focused: false, idle_ms: idle}] =
             Room.cursors(room, "s2")

    assert is_integer(idle)

    source = File.read!(Path.join(Mix.Project.deps_paths()[:leaf], "lib/leaf/collab.ex"))
    assert source =~ "Keyword.get(state.awareness, :keep_on_blur, false)"
    assert source =~ "interval: Keyword.get(opts, :interval)"
  end

  test "the room is a gen_server whose process takes :sys.replace_state", %{pid: pid} do
    test = self()

    :sys.replace_state(pid, fn state ->
      send(test, {:in_room, self()})
      state
    end)

    assert_receive {:in_room, ^pid}
  end

  test "Leaf.strip_denied/2, which the editor's adoption test mirrors, exists" do
    assert Code.ensure_loaded?(Leaf)
    assert function_exported?(Leaf, :strip_denied, 2)
  end

  test "the hook's messages and assigns are the ones the guard handles" do
    source = File.read!(Path.join(Mix.Project.deps_paths()[:leaf], "lib/leaf/collab.ex"))

    for needle <- [
          "handle_message({:leaf_operation, op}",
          "handle_message({:leaf_collab_changed, result}",
          "handle_message({:leaf_collab_adopted, result}",
          "handle_message({:leaf_ready, %{markdown: markdown, revision: revision}}",
          "handle_message({:leaf_changed, %{markdown: markdown}}",
          "handle_message({:leaf_conflict, %{document_id: _}}",
          "if state.reconcile do",
          "conflict: false"
        ] do
      assert source =~ needle, "Leaf.Collab no longer has #{needle}"
    end
  end

  test "the component's send_update actions live editing uses still exist" do
    source = File.read!(Path.join(Mix.Project.deps_paths()[:leaf], "lib/leaf.ex"))

    for action <- ~w(set_content revision apply_operation flush mark_saved) do
      assert source =~ "def update(%{action: :#{action}",
             "Leaf no longer handles send_update action: :#{action}"
    end
  end

  # The component form's Edit button (`Web.Editor.ComponentDialog`): a click
  # selects a preserved-tag block by parking the DOM selection on it, a host
  # toolbar button sends that selection as markdown with a bookmark, the
  # block serialises as its verbatim source, and the edited tag goes back
  # through `:apply_bookmark` (or the bookmark is dropped).
  test "the selection, bookmark and preserved-tag seams the component form uses" do
    deps = Mix.Project.deps_paths()[:leaf]
    ex = File.read!(Path.join(deps, "lib/leaf.ex"))
    js = File.read!(Path.join(deps, "priv/static/assets/leaf.js"))

    for action <- ~w(insert_markdown apply_bookmark discard_bookmark) do
      assert ex =~ "def update(%{action: :#{action}",
             "Leaf no longer handles send_update action: :#{action}"
    end

    for needle <- [
          ~s[markdown: Map.get(params, "markdown")],
          ~s[bookmark: Map.get(params, "bookmark")],
          "{:leaf_bookmark, %{editor_id: socket.assigns.id, bookmark: bookmark, status: status}}"
        ] do
      assert ex =~ needle, "Leaf's toolbar/bookmark messages changed: #{needle}"
    end

    for needle <- [
          "range.selectNode(chip);",
          ~s|return node.getAttribute("data-leaf-raw") \|\| "";|,
          "markdown: mark ? mark.selected : null,"
        ] do
      assert js =~ needle, "Leaf's chip selection / serialisation changed: #{needle}"
    end
  end

  # The component form on a double-click (Leaf's `tag_edit`, 0.14): the
  # message the editor opens it on and the answers it sends back.
  test "the tag_edit seam the component form uses" do
    ex = File.read!(Path.join(Mix.Project.deps_paths()[:leaf], "lib/leaf.ex"))

    for needle <- [
          "when action in [:replace_tag, :release_tag, :edit_tag_source] do",
          "{:leaf_tag_edit,",
          "{:leaf_tag_replaced, %{editor_id: socket.assigns.id, ref: ref, status: status}}",
          "defp tag_edit_attr(:host), do: \"*\""
        ] do
      assert ex =~ needle, "Leaf's tag_edit seam changed: #{needle}"
    end

    for key <- ~w(tag attrs attr_order inner raw ref) do
      assert ex =~ ~r/\{:leaf_tag_edit,\s*%\{.*?\b#{key}:/s, "{:leaf_tag_edit, …} lost #{key}"
    end
  end

  test "the change event carries the dirty flag the guard decides on" do
    source = File.read!(Path.join(Mix.Project.deps_paths()[:leaf], "lib/leaf.ex"))

    assert source =~ ~s(dirty: Map.get(params, "dirty"),
           "Leaf's change events no longer carry :dirty"
  end

  # A reconnect mounts the editor afresh (`component_dialog: nil`) while the
  # browser's hook keeps the ref of a double-click's open form: harmless only
  # as long as a pending ref locks nothing — a double-click asks again
  # whatever is pending, and `:release_tag` does no more than forget it.
  test "a pending tag_edit ref holds no lock on the block" do
    js = File.read!(Path.join(Mix.Project.deps_paths()[:leaf], "priv/static/assets/leaf.js"))

    for needle <- [
          "if (self._hostEditsTag(chip)) self._requestTagEdit(chip);",
          "delete refs[ref];\n\n      if (action === \"release_tag\") return;"
        ] do
      assert js =~ needle, "Leaf's tag_edit refs changed: #{needle}"
    end

    refute js =~ ~r/_tagRefs\[[^\]]*\]\.lock|_tagLocked|tagEditPending/
  end

  test "the client announces itself with a ready on mount" do
    script =
      File.read!(Path.join(Mix.Project.deps_paths()[:leaf], "priv/static/assets/leaf.js"))

    assert script =~ "this._announceState();"
    assert script =~ ~s(pushEventTo(self.el, "ready")
  end
end
