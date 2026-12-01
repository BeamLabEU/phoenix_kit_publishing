defmodule PhoenixKit.Modules.Publishing.Collab do
  @moduledoc """
  Live editing of a post body: one `Leaf.Collab.Room` per document.

  A document is one language of one version of one post — the same unit as
  a `publishing_contents` row, and the same scope as the editor's form key.
  Everyone with that document open types into the same room; Leaf rebases
  their operations against each other and the room writes the body back
  through `Collab.Store` (`Posts.write_live_body/5`), which writes the
  `content` column and nothing else.

  ## Rooms

  Started on demand by the editor (`ensure_room/1`) under this module's
  `DynamicSupervisor` (`children/0`, part of `Publishing.children/0`), with
  `restart: :temporary`: a room stops itself, flushing first, once nobody
  has been in it for `:idle_after` milliseconds (a room nobody joins after
  it starts included), and is never restarted — the next editor starts a
  fresh one, loaded from the row.

  ## Several nodes

  A room must be ONE process for everyone editing the document, whichever
  node their LiveView runs on. Rooms are therefore named through `:global`
  by default (`{:global, {Collab, document_id}}`): a second node asking for
  the same document gets `{:already_started, pid}` and joins the existing
  room across the cluster, and the room's topic lives on PhoenixKit's PG2
  PubSub, which spans the cluster too. Caveats, both inherent to `:global`:
  a netsplit can leave a room on each side, and when the cluster heals
  `:global` kills one of the two outright (`exit(pid, :kill)`: no last
  flush). Its unwritten typing is lost — up to `:flush_at_most_every`
  (15 s by default) for someone typing without a pause, at most
  `:flush_after` (2 s) after the last pause otherwise. The survivor's next
  write answers a conflict if the other one wrote meanwhile, which the
  editor surfaces and keeps recoverable. A node that goes down takes its
  rooms with it; the editors on other nodes crash out of the call and
  remount into a fresh room loaded from the database.

  A host that runs one node can skip `:global`'s cluster lock with

      config :phoenix_kit_publishing, :live_editing, rooms: :local

  which names rooms through this module's `Registry` instead.

  ## Options

      config :phoenix_kit_publishing, :live_editing,
        enabled: true,           # false: no rooms, the body saves with the fields
        rooms: :global,          # or :local
        idle_after: 30_000,      # ms an empty room lives on
        flush_after: 2_000,      # ms of quiet before the body is written
        flush_at_most_every: 15_000

  ## Writes from outside the room

  Anything that replaces a body while a room may be open — an AI
  translation, the machine API, an import, the stale fixer — calls
  `replace_body/4` after its write (`Posts.update_post/4` does it for every
  save that carries a body). The room adopts the new text and every editor
  in it is handed the document; typing that lands right after is written
  on top of it (the store accepts any row text the room has held since it
  last agreed with the row). Notifications of one document run one at a
  time and adopt only a text the row still holds, so a late notice of an
  older write never puts that older text back. A writer that does not
  notify (or a write on another database client) is caught by the store's
  check instead: the room's next flush answers `{:error, :conflict}`, the
  body is not overwritten, the room's text is kept on the row as a
  recoverable copy (`Posts.live_stash/3`), and the editor offers to load
  the saved text, keep its own, or later put a kept copy back.
  """

  alias Leaf.Collab.Room
  alias PhoenixKit.Modules.Publishing.Collab.Store
  alias PhoenixKit.Modules.Publishing.Posts

  require Logger

  @pubsub :phoenix_kit_internal_pubsub
  @supervisor __MODULE__.RoomSupervisor
  @registry __MODULE__.Registry
  @session "publishing"

  @defaults [
    enabled: true,
    rooms: :global,
    idle_after: 30_000,
    flush_after: 2_000,
    flush_at_most_every: 15_000
  ]

  @typedoc "`\"<post uuid>:v<version>:<language>\"`"
  @type document_id :: String.t()

  @doc "The processes rooms live under: a `Registry` and a `DynamicSupervisor`."
  @spec children() :: [Supervisor.child_spec() | {module(), keyword()}]
  def children do
    [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, name: @supervisor, strategy: :one_for_one}
    ]
  end

  @doc "The PubSub server rooms broadcast on (PhoenixKit's own, cluster-wide)."
  @spec pubsub() :: atom()
  def pubsub, do: @pubsub

  @doc """
  The document id of one language of one version of a post.

      iex> PhoenixKit.Modules.Publishing.Collab.document_id("0193", 2, "et")
      "0193:v2:et"
  """
  @spec document_id(String.t(), pos_integer(), String.t()) :: document_id()
  def document_id(post_uuid, version, language)
      when is_binary(post_uuid) and is_integer(version) and is_binary(language),
      do: "#{post_uuid}:v#{version}:#{language}"

  @doc """
  The parts of a document id, or `:error`.

      iex> PhoenixKit.Modules.Publishing.Collab.parse_document_id("0193:v2:et")
      {:ok, {"0193", 2, "et"}}
  """
  @spec parse_document_id(term()) :: {:ok, {String.t(), pos_integer(), String.t()}} | :error
  def parse_document_id(document_id) when is_binary(document_id) do
    with [post_uuid, "v" <> version, language] <- String.split(document_id, ":", parts: 3),
         {version, ""} <- Integer.parse(version) do
      {:ok, {post_uuid, version, language}}
    else
      _ -> :error
    end
  end

  def parse_document_id(_), do: :error

  @doc "The topic a document's room broadcasts on."
  @spec topic(document_id()) :: String.t()
  def topic(document_id), do: "publishing_collab:" <> document_id

  @doc "How the room of a document is addressed (see \"Several nodes\")."
  @spec room(document_id()) :: GenServer.name()
  def room(document_id) do
    case option(:rooms) do
      :local -> {:via, Registry, {@registry, document_id}}
      _ -> {:global, {__MODULE__, document_id}}
    end
  end

  @doc "The room's pid, or nil when nobody has the document open."
  @spec whereis(document_id()) :: pid() | nil
  def whereis(document_id) do
    GenServer.whereis(room(document_id))
  rescue
    # A `:via` lookup before the registry exists (a host that did not start
    # `children/0`).
    ArgumentError -> nil
  end

  @doc """
  The room for a document, started if nobody has it open yet.

  `{:error, :unavailable}` when the supervisor is not running — the editor
  then edits the document on its own, saving the body with its fields.
  """
  @spec ensure_room(document_id()) :: {:ok, GenServer.name()} | {:error, term()}
  def ensure_room(document_id) do
    name = room(document_id)

    spec = %{
      id: {Room, document_id},
      start:
        {Room, :start_link,
         [
           [
             name: name,
             pubsub: @pubsub,
             topic: topic(document_id),
             document_id: document_id,
             store: Store,
             idle_after: option(:idle_after),
             flush_after: option(:flush_after),
             flush_at_most_every: option(:flush_at_most_every)
           ]
         ]},
      # Never restarted: a room that stopped (idle, or killed by `:global`
      # after a netsplit) is started again by the next editor that needs it,
      # loaded from the row. Restarted, a killed duplicate would only answer
      # `{:already_started, _}` and count towards the supervisor's restart
      # intensity — enough of them takes every room on the node down.
      restart: :temporary,
      # Long enough for the last flush on a shutdown.
      shutdown: 10_000
    }

    case DynamicSupervisor.start_child(@supervisor, spec) do
      {:ok, _pid} ->
        arm_idle(name)
        {:ok, name}

      {:error, {:already_started, _pid}} ->
        {:ok, name}

      {:error, reason} ->
        {:error, reason}
    end
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  # A room arms its idle timer only when somebody leaves it, so one that
  # nobody ever joins — an editor that crashed between starting it and
  # joining, a writer that only flushed it — would stay up for good. Joining
  # and leaving at once leaves it empty with the timer running; a real join
  # cancels it.
  defp arm_idle(name) do
    session = "#{@session}-start-#{System.unique_integer([:positive])}"
    Room.join(name, session, self(), %{})
    Room.leave(name, session)
  end

  @doc """
  Tells an open room that its body was replaced outside it.

  The room adopts `content` and every editor in the document is handed it.
  Nothing happens when no room is open or the room already holds `content`.
  Never raises: a write that succeeded must not fail over its notification.

  Writers are put in order: one document's notifications run one at a time
  (a cluster-wide lock), and each adopts its text only while the row still
  holds it. A writer whose notification arrives after a later writer's —
  or after the room wrote the row itself — has been overtaken, and the
  room is left alone rather than handed the older text.

  Whatever the room held that it had not written yet is written first; the
  row has moved under it, so that write is refused and the text is kept as
  a recoverable copy on the row (`Posts.live_stash/3`) — never lost.
  """
  @spec replace_body(String.t(), pos_integer(), String.t(), String.t()) :: :ok
  def replace_body(post_uuid, version, language, content)
      when is_binary(post_uuid) and is_integer(version) and is_binary(language) and
             is_binary(content) do
    document_id = document_id(post_uuid, version, language)

    cond do
      is_nil(whereis(document_id)) ->
        :ok

      # The write is not committed yet and may still roll back: the room is
      # not handed it. Committed, it is caught by the room's next write
      # (refused, the room's text kept); rolled back, nothing happened.
      in_transaction?() ->
        Logger.debug("[Publishing.Collab] #{document_id}: body written inside a transaction")

      true ->
        in_order(document_id, fn -> adopt(document_id, {:if_stored, content}) end)
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  def replace_body(_post_uuid, _version, _language, _content), do: :ok

  @doc """
  Puts the stored body back into the room, for everyone — the editor's
  "Load the saved text" after a conflict. The text it replaces is kept as
  a recoverable copy (see `replace_body/4`).
  """
  @spec reload_body(document_id()) :: :ok | {:error, term()}
  def reload_body(document_id) do
    in_order(document_id, fn -> adopt(document_id, :stored) end)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @doc """
  Writes the room's text over the stored body — the editor's "Keep this
  text". Over the body as it is when the click arrives: a body that changes
  between that and the write is not overwritten (the write is refused and
  the room's text kept, as any refused write).
  """
  @spec overwrite_body(document_id()) :: :ok | {:error, term()}
  def overwrite_body(document_id) do
    in_order(document_id, fn ->
      name = room(document_id)

      with {:ok, {post_uuid, version, language}} <- parse_document_id(document_id),
           # Refused again, which puts the latest text in the recoverable
           # copy: the write below then saves exactly it, and the copy goes.
           _ <- Room.flush_now(name),
           {:ok, stored} <- read_stored(document_id),
           %{document: document} <- Room.snapshot(name),
           :ok <-
             Posts.write_live_body(post_uuid, version, language, document, [
               Store.digest(stored)
             ]) do
        # The row now holds the room's text, so the room's own flush succeeds
        # and clears the conflict for everyone.
        flush(document_id)
      end
    end)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @doc """
  Puts a recoverable copy of live text (`Posts.live_stash/3`) into the
  room, for everyone, and writes it — the editor's "Use this text". The
  text it replaces is written or kept first.
  """
  @spec restore_body(document_id(), String.t()) :: :ok | {:error, term()}
  def restore_body(document_id, content) when is_binary(content) do
    in_order(document_id, fn ->
      name = room(document_id)

      with pid when is_pid(pid) <- whereis(document_id),
           {:ok, {post_uuid, version, language}} <- parse_document_id(document_id),
           # The text it replaces is a deliberate choice away from, but
           # still somebody's writing: kept, whatever its state.
           :ok <- settle_before_adopt(name, document_id, content, true),
           {:ok, stored} <- read_stored(document_id),
           :ok <- hand_over(name, document_id, content),
           :ok <-
             Posts.write_live_body(post_uuid, version, language, content, [
               Store.digest(stored)
             ]) do
        flush(document_id)
      else
        nil -> {:error, :unavailable}
        :error -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
      end
    end)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @doc """
  Tells the editors in a document that its recoverable copies of live text
  changed (`Posts.live_stash/3`), so they show them.
  """
  @spec live_stash_changed(document_id()) :: :ok
  def live_stash_changed(document_id) do
    Phoenix.PubSub.broadcast(@pubsub, topic(document_id), {:publishing_live_stash, document_id})
    :ok
  end

  @doc "Writes the room's body now (Save now, a switch, a preview)."
  @spec flush(document_id()) :: :ok | {:error, term()}
  def flush(document_id) do
    if whereis(document_id) do
      Room.flush_now(room(document_id))
    else
      :ok
    end
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @doc """
  Tells the editors in a document that it no longer exists (its translation
  was cleared, its version deleted), and stops its room. They leave it;
  whatever was typed into it and not yet written goes with the row.
  """
  @spec document_removed(String.t(), pos_integer() | nil, String.t()) :: :ok
  def document_removed(post_uuid, version, language)
      when is_binary(post_uuid) and is_integer(version) and is_binary(language) do
    document_id = document_id(post_uuid, version, language)

    Phoenix.PubSub.broadcast(
      @pubsub,
      topic(document_id),
      {:publishing_collab_removed, document_id}
    )

    # Stopped now rather than left to idle out: until then its text could be
    # written into a row re-created for the same language (an empty row
    # matches an empty room's first text). Its last write finds no row.
    stop_room(document_id)
  end

  def document_removed(_post_uuid, _version, _language), do: :ok

  defp stop_room(document_id) do
    if whereis(document_id), do: Room.stop(room(document_id))
    :ok
  catch
    :exit, _reason -> :ok
  end

  @doc false
  # Every room under this node's supervisor, stopped gracefully (each
  # flushes). For tests and for a host shutting live editing down.
  @spec stop_all() :: :ok
  def stop_all do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(@supervisor), is_pid(pid) do
      DynamicSupervisor.terminate_child(@supervisor, pid)
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  @doc false
  # A live-editing option (`config :phoenix_kit_publishing, :live_editing`).
  @spec option(atom()) :: term()
  def option(key) do
    :phoenix_kit_publishing
    |> Application.get_env(:live_editing, [])
    |> Keyword.get(key, Keyword.fetch!(@defaults, key))
  end

  # The room takes a text from outside: `{:if_stored, text}` — an outside
  # write's text, only while the row still holds it (a row that moved on
  # was written by a later writer, which tells the room itself, or by the
  # room) — or `:stored`, whatever the row holds. Run under `in_order/2`.
  #
  # What the room holds and has not written is written first or — the row
  # having moved — kept by the refused write. A write that fails for any
  # other reason (the database) leaves the room alone: its text is not
  # replaced by one it could not save first.
  defp adopt(document_id, wanted) do
    name = room(document_id)

    with :ok <- settle_before_adopt(name, document_id, wanted, false),
         {:ok, content} <- adoptable(document_id, wanted),
         :ok <- hand_over(name, document_id, content) do
      # The room and the row agree again: this ends a conflict at once
      # rather than at the next pause in the typing.
      _ = Room.flush_now(name)
      :ok
    else
      :skip -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp adoptable(document_id, :stored), do: read_stored(document_id)

  defp adoptable(document_id, {:if_stored, content}) do
    case Store.read(document_id) do
      {:ok, ^content} -> {:ok, content}
      _moved_on -> :skip
    end
  end

  defp read_stored(document_id) do
    case Store.read(document_id) do
      {:ok, content} -> {:ok, content}
      :error -> {:error, :not_found}
    end
  end

  # Writes what the room holds before it is replaced. A refused write keeps
  # it on the row; an edit that lands between that write and the
  # replacement is kept too (`Posts.keep_live_text/4`). The window left is
  # the one between the last snapshot and `Room.adopt/3`.
  defp settle_before_adopt(name, document_id, wanted, always_keep?) do
    %{revision: before} = Room.snapshot(name)
    flushed = Room.flush_now(name)
    %{document: held, revision: now} = Room.snapshot(name)

    case flushed do
      result when result == :ok or result == {:error, :conflict} ->
        if (always_keep? or result != :ok or now != before) and held != adopted_text(wanted),
          do: keep(document_id, held, always_keep?)

        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp adopted_text({:if_stored, content}), do: content
  defp adopted_text(content) when is_binary(content), do: content
  defp adopted_text(_stored), do: nil

  defp keep(document_id, text, stored?) do
    with {:ok, {post_uuid, version, language}} <- parse_document_id(document_id) do
      Posts.keep_live_text(post_uuid, version, language, text, stored: stored?)
    end
  end

  # The room adopts `content` and every editor in it is handed it.
  defp hand_over(name, document_id, content) do
    case Room.snapshot(name) do
      %{document: ^content} ->
        :ok

      _ ->
        result = Room.adopt(name, @session, content)
        # The shape `Leaf.Collab` hands every session in the room.
        Phoenix.PubSub.broadcast(@pubsub, topic(document_id), {:leaf_collab_adopted, result})
        :ok
    end
  end

  # Whether the caller is inside a database transaction of its own.
  defp in_transaction? do
    PhoenixKit.RepoHelper.repo().in_transaction?()
  rescue
    _ -> false
  end

  # One document's outside writes reach its room one at a time, across the
  # cluster.
  defp in_order(document_id, fun) do
    :global.trans({{__MODULE__, document_id}, self()}, fun, [node() | Node.list()])
  end
end
