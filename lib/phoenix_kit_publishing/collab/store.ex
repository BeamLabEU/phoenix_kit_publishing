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
  know. They are cleared on every successful write and capped while a
  conflict lasts.
  """

  @behaviour Leaf.Collab.Store

  alias PhoenixKit.Modules.Publishing.Collab
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Posts

  # How many texts a room remembers while its writes are refused.
  @seen_limit 500

  @impl true
  def load(document_id) do
    case read(document_id) do
      {:ok, content} ->
        agree(document_id, content)
        {:ok, %{document: content, revision: 0}}

      :error ->
        :error
    end
  end

  @impl true
  def save(document_id, %{document: document}) when is_binary(document) do
    case Process.get(key(document_id)) do
      nil ->
        :ok

      seen ->
        digest = digest(document)

        unless digest in seen do
          Process.put(key(document_id), Enum.take([digest | seen], @seen_limit))
        end
    end

    :ok
  end

  def save(_document_id, _snapshot), do: :ok

  @impl true
  def flush(document_id, %{document: document} = snapshot) do
    with {:ok, {post_uuid, version, language}} <- Collab.parse_document_id(document_id),
         :ok <-
           Posts.write_live_body(post_uuid, version, language, document, seen(document_id)) do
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
    with {:ok, {post_uuid, version, language}} <- Collab.parse_document_id(document_id),
         %{uuid: version_uuid} <- DBStorage.get_version(post_uuid, version),
         %{content: content} <- DBStorage.get_content(version_uuid, language) do
      {:ok, content || ""}
    else
      _ -> :error
    end
  end

  @doc "The digest the check compares texts by."
  @spec digest(String.t()) :: binary()
  def digest(text) when is_binary(text), do: :crypto.hash(:sha256, text)

  # The room and the row hold the same text: the history starts over from it.
  defp agree(document_id, content), do: Process.put(key(document_id), [digest(content)])

  # nil (never loaded: a store swapped in under a running room) skips the
  # check rather than stranding the document in memory.
  defp seen(document_id), do: Process.get(key(document_id))

  defp key(document_id), do: {__MODULE__, document_id}
end
