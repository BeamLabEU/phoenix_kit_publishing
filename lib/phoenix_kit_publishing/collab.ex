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
        enabled: true,           # overrides the Settings page's switch; false: no
                                 # rooms, the body saves with the fields
        rooms: :global,          # or :local
        idle_after: 30_000,      # ms an empty room lives on
        flush_after: 2_000,      # ms of quiet before the body is written
        flush_at_most_every: 15_000,
        keep_blurred_carets: true, # a person who leaves the editor (another
                                 # tab, a field) keeps a dimmed caret…
        caret_idle_after: 120_000, # …for this long (ms; nil: until they leave)
        interval: nil            # ms the editor gathers keystrokes into one
                                 # operation (nil: Leaf's own, 40)

  ## Writes from outside the room

  Anything that replaces a body while a room may be open — an AI
  translation, the machine API, an import — commits it through
  `write_body/5` (`Posts.update_post/4` does it for every save that carries
  a body): under the document's cluster-wide lock, the write commits, the
  room writes or keeps what it held, and then adopts the new text, so no
  other writer lands between those steps. The room then expects exactly
  the adopted text on the row (`Collab.Store`), and every editor is handed
  it; typing that lands right after is written on top of it. A writer that
  commits on its own calls `replace_body/4` afterwards, which adopts only a
  text the row still holds. The lock's wait is bounded: past it, inside a
  caller's own transaction, or for a writer that does not notify at all
  (another database client), the store's check catches the write instead:
  the room's next flush answers `{:error, :conflict}`, the body is not
  overwritten, the room's text is kept on the row as a recoverable copy
  (`Posts.live_stash/3`), and the editor offers to load the saved text,
  keep its own, or later put a kept copy back. Nothing here drops typed
  text: every replacement of the room's text writes or keeps what it
  replaces first, and an edit racing the replacement is kept by the store
  as it lands.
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
    rooms: :global,
    idle_after: 30_000,
    flush_after: 2_000,
    flush_at_most_every: 15_000,
    keep_blurred_carets: true,
    caret_idle_after: 120_000,
    interval: nil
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
    case start_room(document_id) do
      {:ok, name, _started?} -> {:ok, name}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  `ensure_room/1`, also saying whether this call started the room (`true`)
  or found it running (`false`) — a room somebody else may already be in.
  """
  @spec start_room(document_id()) :: {:ok, GenServer.name(), boolean()} | {:error, term()}
  def start_room(document_id) do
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
        Store.clear_stale_conflict(document_id)
        {:ok, name, true}

      {:error, {:already_started, _pid}} ->
        {:ok, name, false}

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
  Runs `write` — a writer's commit of `content` as the body of one
  language of a post — and hands the committed text to the document's open
  room, both under the document's lock (`in_order/2`), so that nothing else
  touches the row or the room between the commit and the hand-over.

  Returns what `write` returns. With no room open, or inside the caller's
  own transaction (the write may still roll back), `write` runs on its own
  and the room is not handed the text: a committed write is then caught by
  the room's next write (refused, the room's text kept), never overwritten.
  When the lock cannot be had in time, `write` runs on its own and the room
  is handed the text afterwards, off the writer's path (`replace_body/4`
  in a supervised task, which adopts it only while the row still holds
  it). `Posts.update_post/4` writes every body through this.
  """
  @spec write_body(String.t() | nil, term(), String.t() | nil, String.t(), (-> result)) ::
          result
        when result: term()
  def write_body(post_uuid, version, language, content, write)
      when is_binary(post_uuid) and is_integer(version) and is_binary(language) and
             is_binary(content) do
    document_id = document_id(post_uuid, version, language)

    if live_room?(document_id) and not in_transaction?(),
      do: locked_write(document_id, content, write),
      else: write.()
  end

  def write_body(_post_uuid, _version, _language, _content, write), do: write.()

  # Past the lock's wait the write goes ahead on its own (the room's check
  # catches it); it never waits forever.
  defp locked_write(document_id, content, write) do
    case locked(document_id, fn -> write_and_adopt(document_id, content, write) end) do
      {:locked, result} ->
        result

      :timeout ->
        result = write.()
        # The room is told once the document is free again, off the
        # writer's path (it adopts only a text the row still holds).
        if match?({:ok, _}, result), do: notify_later(document_id, content)
        result
    end
  end

  defp notify_later(document_id, content) do
    {:ok, {post_uuid, version, language}} = parse_document_id(document_id)
    notify = fn -> replace_body(post_uuid, version, language, content) end

    try do
      Task.Supervisor.start_child(PhoenixKit.TaskSupervisor, notify)
    catch
      # No task supervisor: the room is not told. Nothing is lost — its
      # next write meets the changed row as a conflict and keeps its text.
      :exit, reason ->
        Logger.warning(
          "[Publishing.Collab] could not hand a late write to the room: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp write_and_adopt(document_id, content, write) do
    result = write.()

    if match?({:ok, _}, result), do: adopt_safely(document_id, content)

    result
  end

  @doc """
  Tells an open room that its body was replaced outside it, for a writer
  that committed on its own (`write_body/5` is preferred: it commits under
  the document's lock).

  The room adopts `content` — only while the row still holds it, so a late
  notice of an older write never puts that text back — and every editor
  in the document is handed it. Nothing happens when no room is open, the
  room already holds `content`, or the caller is inside a transaction of
  its own (the write may still roll back; committed, the room's next write
  catches it). Never raises.

  Whatever the room held that it had not written yet is written first; the
  row has moved under it, so that write is refused and the text is kept as
  a recoverable copy on the row (`Posts.live_stash/3`) — never lost.
  """
  @spec replace_body(String.t(), pos_integer(), String.t(), String.t()) :: :ok
  def replace_body(post_uuid, version, language, content)
      when is_binary(post_uuid) and is_integer(version) and is_binary(language) and
             is_binary(content) do
    document_id = document_id(post_uuid, version, language)

    if live_room?(document_id) and not in_transaction?(),
      do: in_order(document_id, fn -> adopt_safely(document_id, content) end)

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
  text". The stored text it replaces is kept as a recoverable copy, and a
  body that changes between reading it and the write is not overwritten
  (the write is refused and the room's text kept, as any refused write).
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
           :ok <- keep_unless(document_id, stored, document),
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
  text it replaces — the room's and the stored one — is written or kept
  first.
  """
  @spec restore_body(document_id(), String.t()) :: :ok | {:error, term()}
  def restore_body(document_id, content) when is_binary(content) do
    in_order(document_id, fn ->
      name = room(document_id)

      with pid when is_pid(pid) <- whereis(document_id),
           {:ok, {post_uuid, version, language}} <- parse_document_id(document_id),
           # The text it replaces is a deliberate choice away from, but
           # still somebody's writing: kept, whatever its state.
           {:ok, held} <- settle_before_adopt(name, document_id, content, true),
           {:ok, stored} <- read_stored(document_id),
           :ok <- keep_unless(document_id, stored, content),
           :ok <- hand_over(name, document_id, content, held),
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

  @doc false
  # Before an editor's session replaces the room's text wholesale (Leaf's
  # reconciliation): keeps the room's text unless the row holds it, and
  # ends the room's run, so a later refusal keeps a new copy rather than
  # replacing the one the run made (`Collab.Store`).
  @spec seal_run(document_id()) :: :ok | {:error, term()}
  def seal_run(document_id) do
    in_room(document_id, fn _deadline -> Store.seal(document_id) end)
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

  @setting "publishing_live_editing"

  @doc """
  Whether documents are edited live. The Publishing setting
  `publishing_live_editing` (Settings page, on by default), unless the host
  decides it in config — `config :phoenix_kit_publishing, :live_editing,
  enabled: false` (or `true`) wins over the setting.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    case Keyword.fetch(Application.get_env(:phoenix_kit_publishing, :live_editing, []), :enabled) do
      {:ok, value} -> value != false
      :error -> PhoenixKit.Settings.get_boolean_setting(@setting, true)
    end
  end

  @doc "Whether the host's config decides live editing (the setting is then ignored)."
  @spec enabled_by_config?() :: boolean()
  def enabled_by_config?,
    do:
      Keyword.has_key?(Application.get_env(:phoenix_kit_publishing, :live_editing, []), :enabled)

  @doc "The Publishing setting that turns live editing on and off."
  @spec setting_key() :: String.t()
  def setting_key, do: @setting

  @doc """
  What `Leaf.Collab.join/2` is given for the carets (`awareness:`): by
  default a person whose editor loses the focus keeps a dimmed caret for
  `caret_idle_after` ms (Leaf 0.14, alexdont/leaf#27); with
  `keep_blurred_carets: false` it goes on the blur, as before.
  """
  @spec awareness() :: true | keyword()
  def awareness do
    if option(:keep_blurred_carets) == false do
      true
    else
      case option(:caret_idle_after) do
        ms when is_integer(ms) and ms > 0 -> [keep_on_blur: true, idle_after: ms]
        _ -> [keep_on_blur: true]
      end
    end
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
  # having moved — kept by the refused write. A write or a keep that fails
  # for any other reason (the database) leaves the room alone: its text is
  # not replaced by one it could not save first.
  defp adopt(document_id, wanted) do
    name = room(document_id)

    with {:ok, held} <- settle_before_adopt(name, document_id, wanted, false),
         {:ok, content} <- adoptable(document_id, wanted),
         :ok <- hand_over(name, document_id, content, held) do
      # The room now expects the adopted text on the row and nothing older
      # (`Collab.Store`): this write goes through only over that text, and
      # ends a conflict at once rather than at the next pause.
      case Room.flush_now(name) do
        {:error, :conflict} -> :ok
        other -> other
      end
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

  # Writes what the room holds before it is replaced; a refused write keeps
  # it on the row. Answers the text the room held then — written or kept —
  # for `hand_over/4`, which keeps anything typed after it.
  defp settle_before_adopt(name, document_id, wanted, always_keep?) do
    %{revision: before} = Room.snapshot(name)
    flushed = Room.flush_now(name)
    %{document: held, revision: now} = Room.snapshot(name)

    keep? =
      (always_keep? or flushed != :ok or now != before) and held != adopted_text(wanted)

    cond do
      flushed not in [:ok, {:error, :conflict}] -> flushed
      not keep? -> {:ok, held}
      true -> with :ok <- keep(document_id, held, always_keep?), do: {:ok, held}
    end
  end

  defp adopted_text({:if_stored, content}), do: content
  defp adopted_text(content) when is_binary(content), do: content
  defp adopted_text(_stored), do: nil

  defp keep(document_id, text, stored?) do
    with {:ok, {post_uuid, version, language}} <- parse_document_id(document_id) do
      {module, function} = Store.keeper()
      apply(module, function, [post_uuid, version, language, text, [stored: stored?]])
    end
  rescue
    e -> {:error, {:keep_raised, Exception.message(e)}}
  end

  # Keeps the stored text a direct write is about to replace, unless it is
  # the text being written.
  defp keep_unless(_document_id, same, same), do: :ok
  defp keep_unless(document_id, stored, _written), do: keep(document_id, stored, true)

  # The room adopts `content` and every editor in it is handed it. The room
  # is told first (`Collab.Store.prepare/4`, inside the room), so the store
  # agrees on `content` the moment the adoption lands, ends the run, and
  # keeps any edit that reached the room after `held` was taken — and when
  # that edit cannot be kept, nothing is adopted.
  defp hand_over(name, document_id, content, held) do
    with :ok <-
           in_room(document_id, &Store.prepare(document_id, content, held, &1)) do
      before = Room.snapshot(name)
      result = adopt_in_room(name, content)

      # The shape `Leaf.Collab` hands every session in the room; not sent
      # when the room held exactly this text already and nothing landed in
      # between (it would only reset the editors' carets).
      unchanged? =
        before.document == content and
          match?(%{revision: r} when r == before.revision + 1, result)

      unless unchanged?,
        do: Phoenix.PubSub.broadcast(@pubsub, topic(document_id), {:leaf_collab_adopted, result})

      :ok
    end
  end

  # A slow room may answer the adoption after the call gave up. It adopted
  # all the same when it holds the text now: the editors are handed it, or
  # one still holding the old text would reconcile it back over the outside
  # write.
  defp adopt_in_room(name, content) do
    Room.adopt(name, @session, content)
  catch
    :exit, _reason ->
      case Room.snapshot(name) do
        %{document: ^content} = snapshot ->
          %{
            document: content,
            ops: snapshot.ops,
            revision: snapshot.revision,
            entry: %{session: @session, at: 0, remove: 0, insert: content, rendered: nil}
          }

        _ ->
          exit(:adopt_failed)
      end
  end

  # Runs `fun` inside the room's process (its store state lives there) and
  # answers what it answers. Touches only the process dictionary, never
  # Leaf's own state. A room too busy to run it within @in_room_ms answers
  # `{:error, :unavailable}`, and `fun` then never runs: a call that arrives
  # after the caller gave up sees its deadline passed and does nothing.
  @in_room_ms 2_000

  defp in_room(document_id, fun) do
    case whereis(document_id) do
      nil ->
        {:error, :unavailable}

      pid ->
        caller = self()
        ref = make_ref()
        deadline = now_ms() + @in_room_ms

        :sys.replace_state(pid, &run_before(&1, deadline, caller, ref, fun), @in_room_ms)

        receive do
          {^ref, result} -> result
        after
          0 -> {:error, :unavailable}
        end
    end
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp run_before(state, deadline, caller, ref, fun) do
    if now_ms() < deadline,
      do: send(caller, {ref, run_in_room(fun, deadline)})

    state
  end

  # The deadline is set on the caller's node and read on the room's, which a
  # `:global` room puts anywhere in the cluster: monotonic clocks of two nodes
  # have nothing in common, the system clocks agree.
  @doc false
  @spec now_ms() :: integer()
  def now_ms, do: System.system_time(:millisecond)

  # `fun` gets the deadline too, to check again before an effect that a
  # caller who gave up must not see (`Store.prepare/4`).
  defp run_in_room(fun, deadline) do
    fun.(deadline)
  rescue
    e -> {:error, {:callback_failed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:callback_failed, {kind, reason}}}
  end

  defp live_room?(document_id), do: not is_nil(whereis(document_id))

  # A writer's notification never fails its committed write.
  defp adopt_safely(document_id, content) do
    adopt(document_id, {:if_stored, content})
  rescue
    e ->
      Logger.warning(
        "[Publishing.Collab] #{document_id}: hand-over failed: #{Exception.message(e)}"
      )

      :ok
  catch
    :exit, _reason -> :ok
  end

  # Whether the caller is inside a database transaction of its own.
  defp in_transaction? do
    PhoenixKit.RepoHelper.repo().in_transaction?()
  rescue
    _ -> false
  end

  # One document's outside writes, and the room's hand-overs, run one at a
  # time across the cluster. Waiting is bounded in time: past
  # @lock_wait_ms the answer is `{:error, :busy}` and the caller falls back
  # to the room's own check (a refused write keeps the room's text), never
  # to dropping text.
  @lock_wait_ms 3_000

  defp in_order(document_id, fun) do
    case locked(document_id, fun) do
      {:locked, result} -> result
      :timeout -> {:error, :busy}
    end
  end

  # `{:locked, result}` once `fun` ran holding the document's lock,
  # `:timeout` when the lock could not be had in time. Re-entrant: a process
  # already holding it (an outside write handing its body over) runs `fun`
  # directly, and only the outermost call releases the lock.
  defp locked(document_id, fun) do
    held = {__MODULE__, :holding, document_id}

    if Process.get(held) do
      {:locked, fun.()}
    else
      lock = {{__MODULE__, document_id}, self()}
      nodes = [node() | Node.list()]
      deadline = System.monotonic_time(:millisecond) + @lock_wait_ms

      if acquire(lock, nodes, deadline) do
        Process.put(held, true)

        try do
          {:locked, fun.()}
        after
          Process.delete(held)
          :global.del_lock(lock, nodes)
        end
      else
        :timeout
      end
    end
  end

  defp acquire(lock, nodes, deadline) do
    cond do
      :global.set_lock(lock, nodes, 0) ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(20 + :rand.uniform(80))
        acquire(lock, nodes, deadline)
    end
  end
end
