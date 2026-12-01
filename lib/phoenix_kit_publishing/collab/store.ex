defmodule PhoenixKit.Modules.Publishing.Collab.Store do
  @moduledoc """
  Where a live document comes from and goes to: its `publishing_contents`
  row. A `Leaf.Collab.Store` (see `PhoenixKit.Modules.Publishing.Collab`).

    * `load/1` reads the row's body and remembers it.
    * `save/2` does nothing: the row is the canonical copy, and writing it on
      every keystroke would be wasteful. A crash costs at most `flush_after`
      of typing.
    * `flush/2` writes the body only (`Posts.write_live_body/5`) with an
      optimistic check against the body it last read or wrote. A row
      changed outside the room answers `{:error, :conflict}`; the room keeps
      its text and the editors are told. On success every editor in the
      document hears `{:publishing_body_saved, document_id, revision}`, which
      is what the editor's Saved indicator follows.

  The remembered body lives in the room's process dictionary: the callbacks
  run in the room, one room per document, and nothing else needs it.
  """

  @behaviour Leaf.Collab.Store

  alias PhoenixKit.Modules.Publishing.Collab
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Posts

  @impl true
  def load(document_id) do
    case read(document_id) do
      {:ok, content} ->
        remember(document_id, content)
        {:ok, %{document: content, revision: 0}}

      :error ->
        :error
    end
  end

  @impl true
  def save(_document_id, _snapshot), do: :ok

  @impl true
  def flush(document_id, %{document: document} = snapshot) do
    with {:ok, {post_uuid, version, language}} <- Collab.parse_document_id(document_id),
         :ok <-
           Posts.write_live_body(post_uuid, version, language, document, known(document_id)) do
      remember(document_id, document)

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

  defp remember(document_id, content), do: Process.put({__MODULE__, document_id}, content)

  # nil (never read: a store swapped in under a running room) skips the check
  # rather than stranding the document in memory.
  defp known(document_id), do: Process.get({__MODULE__, document_id})
end
