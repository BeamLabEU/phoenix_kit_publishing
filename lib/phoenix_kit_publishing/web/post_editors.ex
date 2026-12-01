defmodule PhoenixKit.Modules.Publishing.Web.PostEditors do
  @moduledoc """
  Who is editing which post, for the group's post list: a small face stack
  on every post row somebody has open in the editor.

  Self-contained so the list page needs two lines: `attach/2` in `mount/3`
  (subscribes to the group's presence topic and handles its diffs through a
  `handle_info` hook of its own) and `post_faces/1` in the row.

      socket |> PostEditors.attach(group_slug)

      <PostEditors.post_faces editors={@post_editors} post_uuid={post.uuid}
        scope={@phoenix_kit_current_scope} />

  The presence entries come from the editor (`PresenceHelpers`); pictures
  are looked up once per person and kept on the socket.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitPublishing.Gettext

  import PhoenixKit.Modules.Publishing.Web.Components.EditorFaces, only: [editor_faces: 1]

  alias PhoenixKit.Modules.Publishing.PresenceHelpers

  @doc """
  Assigns `@post_editors` (`%{faces_by_post, users}`) and keeps it current.
  Without a connected socket or a group it assigns an empty map and nothing
  else.
  """
  @spec attach(Phoenix.LiveView.Socket.t(), String.t() | nil) :: Phoenix.LiveView.Socket.t()
  def attach(socket, group_slug) do
    socket = assign(socket, :post_editors, %{by_post: %{}, users: %{}, group: group_slug})

    if Phoenix.LiveView.connected?(socket) and is_binary(group_slug) do
      PresenceHelpers.subscribe(PresenceHelpers.group_topic(group_slug))

      socket
      |> refresh()
      |> Phoenix.LiveView.attach_hook(:publishing_post_editors, :handle_info, &on_info/2)
    else
      socket
    end
  end

  defp on_info(%Phoenix.Socket.Broadcast{event: "presence_diff", topic: topic}, socket) do
    if topic == PresenceHelpers.group_topic(socket.assigns.post_editors.group || ""),
      do: {:halt, refresh(socket)},
      else: {:cont, socket}
  end

  defp on_info(_message, socket), do: {:cont, socket}

  defp refresh(socket) do
    %{users: users, group: group} = state = socket.assigns.post_editors
    by_post = PresenceHelpers.list_group_editors(group)

    missing =
      by_post
      |> Map.values()
      |> List.flatten()
      |> Enum.map(& &1.user_uuid)
      |> Enum.uniq()
      |> Enum.reject(&Map.has_key?(users, &1))

    assign(socket, :post_editors, %{
      state
      | by_post: by_post,
        # A uuid with no user row is remembered as nil, so it is asked once.
        users:
          Map.merge(
            users,
            Map.merge(Map.new(missing, &{&1, nil}), PresenceHelpers.users_by_uuid(missing))
          )
    })
  end

  @doc """
  The faces of whoever is editing `post_uuid`, with the languages they are
  in. Renders nothing when nobody is.
  """
  attr :editors, :map, required: true
  attr :post_uuid, :string, required: true
  attr :scope, :any, default: nil

  def post_faces(assigns) do
    entries = Map.get(assigns.editors[:by_post] || %{}, assigns.post_uuid, [])

    people =
      entries
      |> Enum.group_by(& &1.user_uuid)
      |> Enum.map(fn {_uuid, [first | _] = list} ->
        languages = list |> Enum.map(& &1.language) |> Enum.uniq() |> Enum.reject(&is_nil/1)

        %{
          user:
            Map.get(assigns.editors[:users] || %{}, first.user_uuid) || %{email: first.user_email},
          name: name_with_languages(first.user_name, languages),
          uuid: first.user_uuid
        }
      end)

    assigns = assign(assigns, :people, people)

    ~H"""
    <span
      :if={@people != []}
      class="inline-flex items-center gap-1.5 text-xs text-base-content/60"
      data-post-editors={@post_uuid}
    >
      <.editor_faces people={@people} scope={@scope} size="xs" />
      <span>{gettext("editing now")}</span>
    </span>
    """
  end

  defp name_with_languages(name, []), do: name

  defp name_with_languages(name, languages),
    do: "#{name} (#{Enum.map_join(languages, ", ", &String.upcase/1)})"
end
