defmodule PhoenixKit.Modules.Publishing.Posts.LiveStash do
  @moduledoc """
  The recoverable copies of live text a content row refused or a writer
  replaced: `data["_live_stash"]` on the content row (`Posts.live_stash/3`
  and friends delegate here). See the notes below on what is kept, for how
  long, and when a copy goes.
  """

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.Modules.Publishing.Collab
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.PublishingContent
  alias PhoenixKit.Utils.Date, as: UtilsDate

  require Logger

  # ── The recoverable copy of live text the row refused ──────────────────
  #
  # `data["_live_stash"]` on the content row: `%{"conflict" => bool,
  # "entries" => [%{"content", "at", "run"}]}`, newest first, at most
  # @live_stash_limit. Within one run of a room (`Collab.Store`) every
  # refused write replaces the entry that run made (the room's text only
  # grows from it); another room, a later conflict or a text the room is
  # about to replace (`keep_live_text/4`) starts a new entry. An entry
  # leaves when exactly its text is saved, or when an editor discards it.
  # Written without moving `updated_at`: it is not an edit of the post. Not
  # copied to a new version (`DBStorage`).

  @live_stash_key "_live_stash"
  @live_stash_limit 10
  @live_stash_young_minutes 60
  @live_stash_hard_limit 50
  @live_stash_byte_budget 1_000_000
  @evicted_key {__MODULE__, :live_stash_evicted}

  @doc """
  The recoverable copies of live text the row refused (newest first) and
  whether the refusal still stands: `%{conflict: boolean, entries: [%{content:
  String.t(), at: String.t()}]}`. Empty when there is none.
  """
  @spec live_stash(String.t(), pos_integer(), String.t()) :: %{
          conflict: boolean(),
          entries: [%{content: String.t(), at: String.t() | nil}]
        }
  def live_stash(post_uuid, version_number, language) do
    with %{uuid: version_uuid} <- DBStorage.get_version(post_uuid, version_number),
         %{} = row <- DBStorage.get_content(version_uuid, language) do
      stash = data_of(row)[@live_stash_key] || %{}

      %{
        conflict: stash["conflict"] == true,
        entries: stash_entries(stash)
      }
    else
      _ -> %{conflict: false, entries: []}
    end
  end

  defp stash_entries(stash) do
    for %{"content" => content} = entry <- stash["entries"] || [], is_binary(content) do
      %{content: content, at: entry["at"]}
    end
  end

  @doc """
  Drops one recoverable copy (by its position in `live_stash/3`'s entries,
  checked against its text so a list that moved meanwhile drops nothing).
  """
  @spec discard_live_stash(String.t(), pos_integer(), String.t(), non_neg_integer(), String.t()) ::
          :ok | {:error, :not_found}
  def discard_live_stash(post_uuid, version_number, language, index, content)
      when is_integer(index) and is_binary(content) do
    repo = PhoenixKit.RepoHelper.repo()

    room_open? =
      not is_nil(Collab.whereis(Collab.document_id(post_uuid, version_number, language)))

    result =
      repo.transaction(fn ->
        case lock_live_row(repo, post_uuid, version_number, language) do
          nil -> repo.rollback(:not_found)
          row -> drop_stash_entry(repo, row, index, content, room_open?)
        end
      end)

    case result do
      {:ok, _} ->
        Collab.live_stash_changed(Collab.document_id(post_uuid, version_number, language))
        :ok

      {:error, _} ->
        {:error, :not_found}
    end
  end

  defp lock_live_row(repo, post_uuid, version_number, language) do
    with %{} <- DBStorage.lock_post_row!(repo, post_uuid),
         %{uuid: version_uuid} <- DBStorage.get_version(post_uuid, version_number) do
      DBStorage.lock_content_row!(repo, version_uuid, language)
    else
      _ -> nil
    end
  end

  defp drop_stash_entry(repo, row, index, content, room_open?) do
    stash = data_of(row)[@live_stash_key] || %{}
    entries = stash["entries"] || []

    case Enum.at(entries, index) do
      %{"content" => ^content} ->
        entries = List.delete_at(entries, index)

        # The last copy gone with no room left to be refused: no conflict to
        # show. An open room in conflict marks it again at its next write.
        conflict = stash["conflict"] == true and (entries != [] or room_open?)
        put_live_stash(repo, row, %{"conflict" => conflict, "entries" => entries})

      _ ->
        repo.rollback(:not_found)
    end
  end

  # Keeps `document` as a copy. `run` set: the newest entry is replaced when
  # the same run made it (the text only grew from it). An entry holding the
  # same text is never kept twice. `conflict?` true marks the refusal; false
  # leaves the flag as it is.
  @doc false
  def stash_live_body(repo, row, document, run, conflict?) do
    stash = data_of(row)[@live_stash_key] || %{}

    new_stash = %{
      "conflict" => conflict? or stash["conflict"] == true,
      "entries" => stash_with(stash["entries"] || [], document, run)
    }

    if new_stash == stash do
      false
    else
      put_live_stash(repo, row, new_stash)
      true
    end
  end

  defp stash_with([%{"content" => document} | _] = entries, document, _run), do: entries

  defp stash_with(entries, document, run) do
    entry = %{
      "content" => document,
      "at" => DateTime.to_iso8601(UtilsDate.utc_now()),
      "run" => run
    }

    kept =
      case entries do
        [%{"run" => ^run} | older] when is_binary(run) -> older
        _ -> entries
      end

    cap_entries([entry | Enum.reject(kept, &(&1["content"] == document))])
  end

  # At most @live_stash_limit copies — except that a copy younger than
  # @live_stash_young_minutes is never pushed out by newer ones (repeated
  # automated writes while somebody types must not evict their only copy),
  # up to @live_stash_hard_limit copies and @live_stash_byte_budget bytes
  # (beyond the @live_stash_limit newest, the oldest go first). Evicted
  # copies are noted for `log_evicted/1`, which logs them after the commit.
  defp cap_entries(entries) do
    {kept, over} = Enum.split(entries, @live_stash_limit)
    young_since = DateTime.add(UtilsDate.utc_now(), -@live_stash_young_minutes * 60, :second)
    {young, old} = Enum.split_with(over, &younger_than?(&1, young_since))
    {kept_young, too_many} = Enum.split(young, @live_stash_hard_limit - length(kept))
    {kept_young, over_budget} = within_budget(kept, kept_young)

    note_evicted(old ++ too_many ++ over_budget)
    kept ++ kept_young
  end

  # Drops the oldest of the extra copies until the whole list fits the
  # byte budget; the newest @live_stash_limit are never dropped for it.
  defp within_budget(kept, extra) do
    budget = @live_stash_byte_budget - Enum.sum(Enum.map(kept, &entry_bytes/1))

    {fits, _left} =
      Enum.reduce(extra, {[], budget}, fn entry, {acc, left} ->
        size = entry_bytes(entry)
        if size <= left, do: {[entry | acc], left - size}, else: {acc, -1}
      end)

    fits = Enum.reverse(fits)
    {fits, extra -- fits}
  end

  defp entry_bytes(entry), do: byte_size(entry["content"] || "")

  defp note_evicted([]), do: :ok

  defp note_evicted(evicted),
    do: Process.put(@evicted_key, (Process.get(@evicted_key) || []) ++ evicted)

  # Logs the copies a stash update pushed out (length and time, never the
  # text), outside the transaction that dropped them.
  @doc false
  def log_evicted(document_id, committed?) do
    evicted = Process.delete(@evicted_key) || []

    if committed? do
      for entry <- evicted do
        Logger.warning(
          "[Publishing] #{document_id}: a kept copy of live text " <>
            "(#{String.length(entry["content"] || "")} characters, from #{entry["at"]}) " <>
            "was dropped: too many or too large kept copies"
        )
      end
    end

    :ok
  end

  defp younger_than?(%{"at" => at}, since) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> DateTime.compare(dt, since) == :gt
      _ -> false
    end
  end

  defp younger_than?(_entry, _since), do: false

  @doc """
  Keeps `text` as a recoverable copy of a document's live text — a text the
  room is about to replace (a kept copy put back, an outside write) and
  that the row does not hold (or, with `stored: true`, is about to stop
  holding). A no-op for a text already kept.
  """
  @spec keep_live_text(String.t(), pos_integer(), String.t(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def keep_live_text(post_uuid, version_number, language, text, opts \\ [])
      when is_binary(text) do
    # `stored: true` keeps it even when the row holds it now: the caller is
    # about to write something else over the row.
    stored? = Keyword.get(opts, :stored, false)
    # `run:` tags the copy: a later copy with the same run replaces it while
    # it is the newest, instead of piling up.
    run = Keyword.get(opts, :run)

    update_live_stash(post_uuid, version_number, language, fn repo, row ->
      if not stored? and (row.content || "") == text,
        do: false,
        else: stash_live_body(repo, row, text, run, false)
    end)
  end

  @doc """
  Drops the copies whose text is `text`: it has just been saved as the
  body (a save outside a live room; a room's write does this itself).
  Checked under the row's lock: when the row no longer holds `text` (a
  write replaced it since), nothing is dropped and the answer is
  `{:moved, _}`.
  """
  @spec settle_live_copy(String.t(), pos_integer(), String.t(), String.t()) ::
          :ok | {:error, term()} | {:moved, :ok | {:error, term()}}
  def settle_live_copy(post_uuid, version_number, language, text) when is_binary(text) do
    update_live_stash(post_uuid, version_number, language, fn repo, row ->
      stash = data_of(row)[@live_stash_key] || %{}
      entries = stash["entries"] || []
      left = Enum.reject(entries, &(&1["content"] == text))

      cond do
        # Under the lock: another write has replaced the text since (its
        # copy of this text may be the only one left), so nothing goes.
        (row.content || "") != text ->
          Process.put({__MODULE__, :moved}, true)
          false

        left == entries ->
          false

        true ->
          put_live_stash(repo, row, %{
            "conflict" => stash["conflict"] == true,
            "entries" => left
          })

          true
      end
    end)
    |> then(fn result ->
      if Process.delete({__MODULE__, :moved}), do: {:moved, result}, else: result
    end)
  end

  @doc """
  Ends a refusal recorded on the row (the conflict flag), keeping the
  copies: a room that has just loaded the row holds what the row holds.
  """
  @spec clear_live_conflict(String.t(), pos_integer(), String.t()) :: :ok | {:error, term()}
  def clear_live_conflict(post_uuid, version_number, language) do
    update_live_stash(post_uuid, version_number, language, fn repo, row ->
      case data_of(row)[@live_stash_key] do
        %{"conflict" => true} = stash ->
          put_live_stash(repo, row, %{stash | "conflict" => false})
          true

        _ ->
          false
      end
    end)
  end

  defp update_live_stash(post_uuid, version_number, language, fun) do
    repo = PhoenixKit.RepoHelper.repo()

    result =
      repo.transaction(fn ->
        case lock_live_row(repo, post_uuid, version_number, language) do
          nil -> false
          row -> fun.(repo, row)
        end
      end)

    log_evicted(Collab.document_id(post_uuid, version_number, language), match?({:ok, _}, result))

    case result do
      # Inside a caller's own transaction (a save keeping the body it writes
      # over) the editors are told once that commits, by the caller.
      {:ok, true} ->
        unless repo.in_transaction?(),
          do: Collab.live_stash_changed(Collab.document_id(post_uuid, version_number, language))

        :ok

      {:ok, false} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e ->
      Process.delete(@evicted_key)
      Logger.warning("[Publishing] live stash update failed: #{Exception.message(e)}")
      {:error, :stash_failed}
  end

  # A write went through (or the row already held the text): the conflict
  # is over, and a copy whose text is now the body is not needed any more.
  @doc false
  def settle_live_stash(repo, row, document) do
    case data_of(row)[@live_stash_key] do
      %{} = stash ->
        entries = Enum.reject(stash["entries"] || [], &(&1["content"] == document))
        new_stash = %{"conflict" => false, "entries" => entries}

        if new_stash == stash do
          false
        else
          put_live_stash(repo, row, new_stash)
          true
        end

      _ ->
        false
    end
  end

  defp put_live_stash(repo, row, %{"entries" => [], "conflict" => false}),
    do: write_content_data(repo, row, Map.delete(data_of(row), @live_stash_key))

  defp put_live_stash(repo, row, stash),
    do: write_content_data(repo, row, Map.put(data_of(row), @live_stash_key, stash))

  defp write_content_data(repo, row, data) do
    {1, _} =
      from(c in PublishingContent, where: c.uuid == ^row.uuid)
      |> repo.update_all(set: [data: data])

    :ok
  end

  # `data` can be NULL on a row written before the schema's `%{}` default.
  defp data_of(%{data: %{} = data}), do: data
  defp data_of(_row), do: %{}
end
