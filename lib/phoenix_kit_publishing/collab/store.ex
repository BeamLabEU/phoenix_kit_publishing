defmodule PhoenixKit.Modules.Publishing.Collab.Store do
  @moduledoc """
  Where a live document comes from and goes to: its `publishing_contents`
  row. A `Leaf.Collab.Store` (see `PhoenixKit.Modules.Publishing.Collab`).

    * `load/1` reads the row's body.
    * `save/2` writes nothing: the row is the canonical copy, and writing it
      on every keystroke would be wasteful. It notes the text the room now
      holds (as a digest, see below). A crash costs at most `flush_after` of
      typing.
    * `flush/2` writes the body only (`Posts.write_live_body/5`) with an
      optimistic check. A row changed outside the room answers
      `{:error, :conflict}`; the room keeps its text, the text is kept on the
      row as a recoverable copy (`Posts.live_stash/3`) and the editors are
      told. On success every editor in the document hears
      `{:publishing_body_saved, document_id, revision}`, which is what the
      editor's Saved indicator follows.

  ## The check

  The room may write over the row only when the row holds a text the room
  has itself held since it last agreed with the row: the body it loaded or
  last wrote, or one a writer outside the room handed it (`Collab.replace_body/4`
  adopts the outside text into the room, which passes through `save/2` like
  any edit). Whatever the room holds now was typed on top of that text, so
  nothing the room has not seen is overwritten — and an outside write the
  room was told about never reads as a conflict, however soon somebody types
  after it.

  The digests (SHA-256 of each text) live in the room's process
  dictionary: these callbacks run in the room, one room per document, and
  the set describes the room's own history, which nothing outside it can
  know. They are cleared on every successful write; while a conflict lasts
  the history is capped, but the text last agreed with the row is kept
  apart and never dropped. A room loaded before its row existed agrees on
  nothing, so it never writes over a row created later.

  Each agreement starts a new *run*: the kept copies of refused text are
  tagged with it, so within one run a refused write replaces the copy the
  same run made (the room's text only grew from it), and anything else —
  another room, a later conflict — gets an entry of its own.
  """

  @behaviour Leaf.Collab.Store

  alias PhoenixKit.Modules.Publishing.Collab
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Posts

  require Logger

  # How many texts a room remembers while its writes are refused. The text
  # it last agreed on with the row is kept apart and never dropped.
  @seen_limit 500

  @impl true
  def load(document_id) do
    case read_row(document_id) do
      {:ok, content, _conflict?} ->
        # A conflict flag an earlier room left on the row is cleared by
        # `Collab.ensure_room/1` once this room has started, not here: this
        # runs inside the room's init, which `start_child` waits on.
        agree(document_id, content)
        {:ok, %{document: content, revision: 0}}

      :error ->
        # No row yet: nothing the room holds may be written over a row that
        # appears later (`agreed: nil` matches no text).
        Process.put(key(document_id), fresh(nil))
        :error
    end
  end

  @impl true
  def save(document_id, %{document: document}) when is_binary(document) do
    case Process.get(key(document_id)) do
      %{pending: %{adopt: adopt} = pending} = state ->
        if digest(document) == adopt,
          do: adopted(document_id, document, pending),
          else: note(document_id, %{state | pending: %{pending | last: document}}, document)

      %{} = state ->
        note(document_id, state, document)

      nil ->
        :ok
    end

    :ok
  end

  def save(_document_id, _snapshot), do: :ok

  defp note(document_id, state, document) do
    digest = digest(document)

    seen =
      if digest == state.agreed or digest in state.seen,
        do: state.seen,
        else: Enum.take([digest | state.seen], @seen_limit)

    Process.put(key(document_id), %{state | seen: seen, text: document})
  end

  # The room has just taken a text from outside (`prepare/4`): that text is
  # what the room now agrees on — the writer checked the row holds it — so
  # its next write expects it and nothing older (a writer that puts the old
  # text back meanwhile is not overwritten). The run ends: whatever the room
  # held before is not the text it holds now. An edit that reached the room
  # after the text being replaced was kept or written is kept now.
  defp adopted(document_id, document, %{adopt: adopt, held: held, last: last}) do
    # A copy that cannot be written now is held here and written before the
    # room's next write (`retry_unkept/1`) — never dropped.
    unkept =
      if is_binary(last) and digest(last) != held and keep(document_id, last) != :ok,
        do: [last],
        else: []

    Process.put(key(document_id), %{
      fresh(adopt)
      | text: document,
        unkept: unkept ++ unkept(document_id)
    })
  end

  @doc false
  # Run inside the room (`Collab`, through `:sys.replace_state/2`) right
  # before it adopts `text` from outside: `held_text` is the text being
  # replaced that the caller has already written or kept. Ends the current
  # run too. `{:error, _}` when an edit it had to keep could not be kept:
  # the caller must not adopt then.
  @spec prepare(Collab.document_id(), String.t(), String.t(), integer() | nil) ::
          :ok | {:error, term()}
  def prepare(document_id, text, held_text, deadline \\ nil) do
    state = Process.get(key(document_id)) || fresh(nil)

    # An edit that reached the room after the caller took `held_text`: kept
    # now, or the adoption does not happen (the caller is told).
    result =
      if is_binary(state.text) and state.text != held_text and state.text != text,
        do: keep(document_id, state.text),
        else: :ok

    cond do
      result != :ok ->
        result

      # The keep took so long that the caller has given up: no adoption
      # follows, so none is prepared (a copy kept is harmless).
      is_integer(deadline) and Collab.now_ms() >= deadline ->
        {:error, :late}

      true ->
        Process.put(key(document_id), %{
          state
          | run: new_run(),
            pending: %{adopt: digest(text), held: digest(held_text), last: nil}
        })

        :ok
    end
  end

  @doc false
  # Run inside the room before something replaces its text wholesale (an
  # editor's reconciliation): keeps the room's text, also when the row holds
  # it (the room writes the replacement over the row next), and a later
  # refusal starts a new kept copy instead of replacing the one this run made.
  @spec seal(Collab.document_id()) :: :ok | {:error, term()}
  def seal(document_id) do
    case Process.get(key(document_id)) do
      %{} = state ->
        # The text about to be replaced: an editor's reconciliation drops
        # whatever the others typed that it lacks.
        result =
          if is_binary(state.text) and String.trim(state.text) != "",
            do: keep(document_id, state.text, stored: true),
            else: :ok

        Process.put(key(document_id), %{state | run: new_run()})
        result

      nil ->
        :ok
    end
  end

  @impl true
  def flush(document_id, %{document: document} = snapshot) do
    retry_unkept(document_id)
    state = Process.get(key(document_id))

    case write(document_id, document, snapshot, state) do
      :ok -> unkept_answer(document_id)
      other -> other
    end
  end

  # A copy that still could not be kept keeps the room "unwritten": the
  # room stays dirty, its next write (and its last, when it stops) tries
  # again, and a room stopping with it says so in the log.
  defp unkept_answer(document_id) do
    case Process.get(key(document_id)) do
      %{unkept: [_ | _] = unkept} ->
        Logger.warning(
          "[Publishing.Collab] #{document_id}: #{length(unkept)} kept cop(ies) of live text " <>
            "could not be written yet; retrying"
        )

        {:error, :store}

      _ ->
        :ok
    end
  end

  defp write(document_id, document, snapshot, state) do
    with {:ok, {post_uuid, version, language}} <- Collab.parse_document_id(document_id),
         :ok <-
           Posts.write_live_body(post_uuid, version, language, document, expected(state),
             run: state && state.run
           ) do
      agree(document_id, document)

      Phoenix.PubSub.broadcast(
        Collab.pubsub(),
        Collab.topic(document_id),
        {:publishing_body_saved, document_id, Map.get(snapshot, :revision, 0)}
      )

      :ok
    else
      :error -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The stored body of a document, or `:error` when its row does not exist."
  @spec read(Collab.document_id()) :: {:ok, String.t()} | :error
  def read(document_id) do
    case read_row(document_id) do
      {:ok, content, _conflict?} -> {:ok, content}
      :error -> :error
    end
  end

  defp read_row(document_id) do
    with {:ok, {post_uuid, version, language}} <- Collab.parse_document_id(document_id),
         %{content: content} = row <-
           DBStorage.get_content_by_version_number(post_uuid, version, language) do
      {:ok, content || "", live_conflict?(row)}
    else
      _ -> :error
    end
  end

  @doc "The digest the check compares texts by."
  @spec digest(String.t()) :: binary()
  def digest(text) when is_binary(text), do: :crypto.hash(:sha256, text)

  # The room and the row hold the same text: the history starts over from
  # it, and so does the run that tags this room's kept text — a later
  # refusal is a new episode and gets an entry of its own.
  defp agree(document_id, content),
    do:
      Process.put(key(document_id), %{
        fresh(digest(content))
        | text: content,
          unkept: unkept(document_id)
      })

  defp unkept(document_id) do
    case Process.get(key(document_id)) do
      %{unkept: unkept} -> unkept
      _ -> []
    end
  end

  defp fresh(agreed),
    do: %{agreed: agreed, seen: [], run: new_run(), pending: nil, text: nil, unkept: []}

  defp retry_unkept(document_id) do
    case Process.get(key(document_id)) do
      %{unkept: [_ | _] = unkept} = state ->
        left = Enum.reject(unkept, &(keep(document_id, &1) == :ok))
        Process.put(key(document_id), %{state | unkept: left})

      _ ->
        :ok
    end
  end

  defp keep(document_id, text, opts \\ []) do
    with {:ok, {post_uuid, version, language}} <- Collab.parse_document_id(document_id) do
      {module, function} = keeper()
      apply(module, function, [post_uuid, version, language, text, opts])
    end
  rescue
    e -> {:error, {:keep_raised, Exception.message(e)}}
  end

  @doc false
  # Who writes a kept copy (`Posts.keep_live_text/5`). Swappable for tests
  # that need a keep to fail: `config :phoenix_kit_publishing, :live_keeper,
  # {Module, :function}`.
  @spec keeper() :: {module(), atom()}
  def keeper,
    do: Application.get_env(:phoenix_kit_publishing, :live_keeper, {Posts, :keep_live_text})

  # nil (never loaded: a store swapped in under a running room) skips the
  # check rather than stranding the document in memory.
  defp expected(nil), do: nil
  defp expected(%{agreed: nil, seen: seen}), do: seen

  defp expected(%{agreed: agreed, seen: seen}), do: [agreed | seen]

  @doc false
  # A room that has just loaded the row holds what the row holds: a conflict
  # an earlier room left on it is over (its kept text stays). Read without a
  # lock; the row is locked only to clear a flag that is set.
  @spec clear_stale_conflict(Collab.document_id()) :: :ok | {:error, term()}
  def clear_stale_conflict(document_id) do
    with {:ok, _content, true} <- read_row(document_id),
         {:ok, {post_uuid, version, language}} <- Collab.parse_document_id(document_id) do
      Posts.clear_live_conflict(post_uuid, version, language)
    else
      _ -> :ok
    end
  end

  defp new_run, do: 6 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  defp key(document_id), do: {__MODULE__, document_id}

  # `data` can be NULL on a row written before the schema's `%{}` default.
  defp live_conflict?(%{data: %{"_live_stash" => %{"conflict" => true}}}), do: true
  defp live_conflict?(_row), do: false
end
