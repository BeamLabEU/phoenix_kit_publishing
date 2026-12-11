defmodule PhoenixKit.Modules.Publishing.PresenceHelpers do
  @moduledoc """
  Who is editing what, through `Publishing.Presence`.

  Every open editor is tracked on two topics, under its socket id, with the
  same small meta:

    * the **post** topic (`post_topic/1`), which the editor itself
      subscribes to: faces beside each language and version, and the people
      in the document the editor has open;
    * the **group** topic (`group_topic/1`), which the group's post list
      subscribes to: a face stack on each post being edited.

  The meta is deliberately small (presence metas replicate cluster-wide and
  land in every subscriber): the user's uuid, email and display name, the
  caret colour, and where the editor is (`post_uuid`, `version`,
  `language`). Pictures are looked up by uuid where faces are drawn
  (`users_by_uuid/1`), never carried in the meta.

  Presence keys on the socket, not the user: one person in two tabs is two
  entries, and the lists here fold them into one face per person and place.
  """

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.Modules.Publishing.Presence
  alias PhoenixKit.Users.Auth.User

  # Caret colours, picked per user so a person keeps theirs across tabs
  # and documents. Readable on light and dark themes.
  @palette ~w(#e11d48 #2563eb #16a34a #d97706 #9333ea #0891b2 #db2777 #4f46e5)

  @typedoc "Where an editor is."
  @type place :: %{
          required(:group_slug) => String.t(),
          required(:post_uuid) => String.t(),
          required(:version) => pos_integer() | nil,
          required(:language) => String.t() | nil,
          optional(:collab_session) => String.t() | nil
        }

  @doc "The topic every editor of one post is tracked on."
  @spec post_topic(String.t()) :: String.t()
  def post_topic(post_uuid), do: "publishing_post_editors:#{post_uuid}"

  @doc "The topic every editor in one group is tracked on (the post list)."
  @spec group_topic(String.t()) :: String.t()
  def group_topic(group_slug), do: "publishing_group_editors:#{group_slug}"

  @doc """
  Tracks the calling LiveView as editing `place`, on the post and group
  topics. Moving within the post (another language or version) updates the
  meta in place; moving to another post leaves the old one.
  """
  @spec track_editor(String.t(), map(), place(), place() | nil) :: :ok
  def track_editor(socket_id, user, place, previous \\ nil) do
    meta = meta(user, place)

    if previous && previous.post_uuid == place.post_uuid &&
         previous.group_slug == place.group_slug do
      update_or_track(post_topic(place.post_uuid), socket_id, meta)
      update_or_track(group_topic(place.group_slug), socket_id, meta)
    else
      if previous, do: untrack_editor(socket_id, previous)
      update_or_track(post_topic(place.post_uuid), socket_id, meta)
      update_or_track(group_topic(place.group_slug), socket_id, meta)
    end

    :ok
  end

  @doc "Stops tracking the calling LiveView at `place`."
  @spec untrack_editor(String.t(), place() | nil) :: :ok
  def untrack_editor(_socket_id, nil), do: :ok

  def untrack_editor(socket_id, place) do
    Presence.untrack(self(), post_topic(place.post_uuid), socket_id)
    Presence.untrack(self(), group_topic(place.group_slug), socket_id)
    :ok
  end

  defp update_or_track(topic, key, meta) do
    case Presence.update(self(), topic, key, meta) do
      {:ok, _ref} ->
        :ok

      {:error, _} ->
        case Presence.track(self(), topic, key, meta) do
          {:ok, _ref} -> :ok
          {:error, {:already_tracked, _, _, _}} -> :ok
          {:error, _} -> :ok
        end
    end
  end

  defp meta(user, place) do
    %{
      user_uuid: user.uuid,
      user_email: user.email,
      user_name: display_name(user),
      color: color_for(user.uuid),
      post_uuid: place.post_uuid,
      version: place.version,
      language: place.language,
      # The live-editing room's session of this editor (`Leaf.Collab`), so
      # a caret in the room is matched to its person, not to a name.
      collab_session: Map.get(place, :collab_session),
      joined_at: System.system_time(:millisecond)
    }
  end

  @doc "Subscribes the calling process to a topic's presence diffs."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(topic), do: Phoenix.PubSub.subscribe(:phoenix_kit_internal_pubsub, topic)

  @doc "Unsubscribes the calling process from a topic."
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(topic), do: Phoenix.PubSub.unsubscribe(:phoenix_kit_internal_pubsub, topic)

  @doc """
  Everyone editing a post: one entry per person and place (version and
  language), oldest first, as `%{user_uuid, user_email, user_name, color,
  version, language, socket_ids, collab_sessions}` (`collab_sessions`: the
  live-editing room sessions of those sockets that are in one).
  """
  @spec list_post_editors(String.t()) :: [map()]
  def list_post_editors(post_uuid) do
    post_uuid
    |> post_topic()
    |> metas()
    |> fold(&{&1.user_uuid, &1.version, &1.language})
  end

  @doc """
  Everyone editing in a group, by post uuid: `%{post_uuid => [entry]}`, one
  entry per person and language, shaped as in `list_post_editors/1`.
  """
  @spec list_group_editors(String.t()) :: %{String.t() => [map()]}
  def list_group_editors(group_slug) do
    group_slug
    |> group_topic()
    |> metas()
    |> Enum.group_by(& &1.post_uuid)
    |> Map.new(fn {post_uuid, metas} ->
      {post_uuid, fold(metas, &{&1.user_uuid, &1.language})}
    end)
  end

  defp metas(topic) do
    topic
    |> Presence.list()
    |> Enum.flat_map(fn {socket_id, %{metas: metas}} ->
      Enum.map(metas, &Map.put(&1, :socket_id, socket_id))
    end)
  rescue
    # The Presence process is not running (a host without `children/0`).
    ArgumentError -> []
  end

  defp fold(metas, key_fun) do
    metas
    |> Enum.sort_by(&Map.get(&1, :joined_at, 0))
    |> Enum.group_by(key_fun)
    |> Enum.map(fn {_key, [first | _] = same} ->
      first
      |> Map.take([:user_uuid, :user_email, :user_name, :color, :post_uuid, :version, :language])
      |> Map.put(:joined_at, Map.get(first, :joined_at, 0))
      |> Map.put(:socket_ids, Enum.map(same, & &1.socket_id))
      |> Map.put(
        :collab_sessions,
        same |> Enum.map(&Map.get(&1, :collab_session)) |> Enum.filter(&is_binary/1)
      )
    end)
    |> Enum.sort_by(& &1.joined_at)
  end

  @doc """
  The people behind `entries` (from the lists above) as faces for core's
  avatar components: `%{user, name, uuid}`, one per person, in order.
  `users` maps uuids to user structs (`users_by_uuid/1`); a person missing
  from it still gets a face, with their initials.
  """
  @spec faces([map()], %{String.t() => struct()}) :: [map()]
  def faces(entries, users) do
    entries
    |> Enum.uniq_by(& &1.user_uuid)
    |> Enum.map(fn entry ->
      %{
        user:
          Map.get(users, entry.user_uuid) || %{uuid: entry.user_uuid, email: entry.user_email},
        name: entry.user_name,
        uuid: entry.user_uuid
      }
    end)
  end

  @doc """
  The user structs for a list of uuids, for drawing faces. One query; the
  caller keeps the map and asks only for uuids it has not seen yet.
  """
  @spec users_by_uuid([String.t()]) :: %{String.t() => struct()}
  def users_by_uuid([]), do: %{}

  def users_by_uuid(uuids) do
    uuids = uuids |> Enum.filter(&is_binary/1) |> Enum.uniq()

    from(u in User, where: u.uuid in ^uuids)
    |> PhoenixKit.RepoHelper.repo().all()
    |> Map.new(&{&1.uuid, &1})
  rescue
    _ -> %{}
  end

  @doc "A stable caret colour for a user."
  @spec color_for(String.t() | nil) :: String.t()
  def color_for(uuid) when is_binary(uuid),
    do: Enum.at(@palette, :erlang.phash2(uuid, length(@palette)))

  def color_for(_), do: hd(@palette)

  @doc "The name shown for a user on faces and carets."
  @spec display_name(map()) :: String.t()
  def display_name(%User{} = user), do: User.display_name(user)

  def display_name(%{email: email}) when is_binary(email),
    do: email |> String.split("@") |> hd()

  def display_name(_), do: "?"
end
