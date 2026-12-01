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
  `restart: :transient`: a room stops itself, flushing first, once nobody
  has been in it for `:idle_after` milliseconds, and is not restarted.

  ## Several nodes

  A room must be ONE process for everyone editing the document, whichever
  node their LiveView runs on. Rooms are therefore named through `:global`
  by default (`{:global, {Collab, document_id}}`): a second node asking for
  the same document gets `{:already_started, pid}` and joins the existing
  room across the cluster, and the room's topic lives on PhoenixKit's PG2
  PubSub, which spans the cluster too. Caveats, both inherent to `:global`:
  a netsplit can leave a room on each side, and when the cluster heals
  `:global` kills one of the two (its last couple of seconds of unflushed
  typing are lost; the next flush on the survivor answers a conflict if the
  other one wrote meanwhile, which the editor surfaces). A node that goes
  down takes its rooms with it; the editors on other nodes crash out of the
  call and remount into a fresh room loaded from the database.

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
  in it is handed the document. A writer that does not (or a write on
  another database client) is caught by the store's optimistic check
  instead: the room's next flush answers `{:error, :conflict}`, nothing is
  overwritten, and the editor offers to load the saved text or keep its own.
  """

  alias Leaf.Collab.Room
  alias PhoenixKit.Modules.Publishing.Collab.Store
  alias PhoenixKit.Modules.Publishing.Posts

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
      restart: :transient,
      # Long enough for the last flush on a shutdown.
      shutdown: 10_000
    }

    case DynamicSupervisor.start_child(@supervisor, spec) do
      {:ok, _pid} -> {:ok, name}
      {:error, {:already_started, _pid}} -> {:ok, name}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @doc """
  Tells an open room that its body was replaced outside it.

  The room adopts `content` and every editor in the document is handed it.
  Nothing happens when no room is open or the room already holds `content`.
  Never raises: a write that succeeded must not fail over its notification.
  """
  @spec replace_body(String.t(), pos_integer(), String.t(), String.t()) :: :ok
  def replace_body(post_uuid, version, language, content)
      when is_binary(post_uuid) and is_integer(version) and is_binary(language) and
             is_binary(content) do
    document_id = document_id(post_uuid, version, language)

    if whereis(document_id) do
      adopt(document_id, content)
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  def replace_body(_post_uuid, _version, _language, _content), do: :ok

  @doc """
  Puts the stored body back into the room, for everyone — the editor's
  "Load the saved text" after a conflict.
  """
  @spec reload_body(document_id()) :: :ok | {:error, term()}
  def reload_body(document_id) do
    case Store.read(document_id) do
      {:ok, content} ->
        adopt(document_id, content)
        :ok

      :error ->
        {:error, :not_found}
    end
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @doc """
  Writes the room's text over the stored body regardless of the conflict —
  the editor's "Keep this text".
  """
  @spec overwrite_body(document_id()) :: :ok | {:error, term()}
  def overwrite_body(document_id) do
    with {:ok, {post_uuid, version, language}} <- parse_document_id(document_id),
         %{document: document} <- Room.snapshot(room(document_id)),
         :ok <- Posts.write_live_body(post_uuid, version, language, document, nil) do
      # The row now holds the room's text, so the room's own flush succeeds
      # and clears the conflict for everyone.
      flush(document_id)
    else
      :error -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, _reason -> {:error, :unavailable}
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
  was cleared, its version deleted). They leave it; the room idles out.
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

    :ok
  end

  def document_removed(_post_uuid, _version, _language), do: :ok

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

  defp adopt(document_id, content) do
    name = room(document_id)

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
end
