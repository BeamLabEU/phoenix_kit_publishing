defmodule PhoenixKit.Modules.Publishing.Web.PostEditors do
  @moduledoc """
  Who is editing which post, for the group's post list: the faces of the
  people who have a post open in the editor, beside the language each of
  them is editing (`language_faces/1`, on the row's language line), or
  beside the title (`post_faces/1`: a one-language site, or a core whose
  language switcher has no `:item_extra` slot).

  Self-contained so the list page needs little: `attach/2` in `mount/3`
  (subscribes to the group's presence topic and handles its diffs through a
  `handle_info` hook of its own) and `post_people/2` for a row.

      socket |> PostEditors.attach(group_slug)

      <.post_row editors={PostEditors.post_people(@post_editors, post.uuid)} … />

  The presence entries come from the editor (`PresenceHelpers`); pictures
  are looked up once per person and kept on the socket.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitPublishing.Gettext

  import PhoenixKit.Modules.Publishing.Web.Components.EditorFaces, only: [editor_faces: 1]

  alias PhoenixKit.Modules.Publishing.PresenceHelpers
  alias PhoenixKitWeb.Components.LanguageSwitcher

  import PhoenixKitWeb.Components.LanguageSwitcher, only: [language_switcher: 1]

  @language_switcher LanguageSwitcher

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

  @doc """
  Follows the list to another group (a live patch): leaves the old group's
  presence topic, joins the new one's and re-reads who is editing there.
  The same group, or a socket `attach/2` never saw, is left as it is.
  """
  @spec switch_group(Phoenix.LiveView.Socket.t(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def switch_group(socket, group_slug) do
    case socket.assigns[:post_editors] do
      %{group: ^group_slug} ->
        socket

      %{group: old} = state ->
        if Phoenix.LiveView.connected?(socket) do
          if is_binary(old), do: PresenceHelpers.unsubscribe(PresenceHelpers.group_topic(old))
          socket = assign(socket, :post_editors, %{state | group: group_slug, by_post: %{}})

          if is_binary(group_slug) do
            PresenceHelpers.subscribe(PresenceHelpers.group_topic(group_slug))
            socket |> ensure_hook(old) |> refresh()
          else
            socket
          end
        else
          assign(socket, :post_editors, %{state | group: group_slug, by_post: %{}})
        end

      _ ->
        attach(socket, group_slug)
    end
  end

  # `attach/2` hooks in only when it had a group.
  defp ensure_hook(socket, old) when is_binary(old), do: socket

  defp ensure_hook(socket, _old),
    do: Phoenix.LiveView.attach_hook(socket, :publishing_post_editors, :handle_info, &on_info/2)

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
  Who is in `post_uuid`'s editor: one entry per person and language,
  `%{user, name, uuid, language}`, in the order they joined.
  """
  @spec post_people(map(), String.t()) :: [map()]
  def post_people(editors, post_uuid) do
    users = editors[:users] || %{}

    (editors[:by_post] || %{})
    |> Map.get(post_uuid, [])
    |> Enum.map(fn entry ->
      %{
        user: Map.get(users, entry.user_uuid) || %{email: entry[:user_email]},
        name: entry.user_name,
        uuid: entry.user_uuid,
        language: entry[:language]
      }
    end)
  end

  @doc """
  The people of `post_people/2` in the language `code` (case-insensitive),
  each once.
  """
  @spec in_language([map()], String.t() | nil) :: [map()]
  def in_language(people, code) do
    people
    |> Enum.filter(&same_language?(&1.language, code))
    |> Enum.uniq_by(& &1.uuid)
  end

  @doc """
  The people of `post_people/2` in a language not among `codes` (one the
  row's language line does not show), grouped by that language:
  `[{language | nil, people}]`.
  """
  @spec outside_languages([map()], [String.t()]) :: [{String.t() | nil, [map()]}]
  def outside_languages(people, codes) do
    people
    |> Enum.reject(fn person -> Enum.any?(codes, &same_language?(person.language, &1)) end)
    |> Enum.group_by(&normalize(&1.language))
    |> Enum.map(fn {_key, [first | _] = list} ->
      {first.language, Enum.uniq_by(list, & &1.uuid)}
    end)
    |> Enum.sort_by(fn {language, _} -> language || "" end)
  end

  defp same_language?(a, b) when is_binary(a) and is_binary(b), do: normalize(a) == normalize(b)
  defp same_language?(_a, _b), do: false

  defp normalize(code) when is_binary(code), do: String.downcase(code)
  defp normalize(_code), do: nil

  @doc """
  The faces of whoever is editing `post_uuid`, with the languages they are
  in, followed by "editing now". Renders nothing when nobody is. The list
  page's row uses `title_faces/1` on the same people.
  """
  attr :editors, :map, required: true
  attr :post_uuid, :string, required: true
  attr :scope, :any, default: nil

  def post_faces(assigns) do
    assigns = assign(assigns, :people, post_people(assigns.editors, assigns.post_uuid))

    ~H"""
    <.title_faces people={@people} post_uuid={@post_uuid} scope={@scope} />
    """
  end

  @doc """
  The faces of the people of `post_people/2`, each once, for beside the
  post's title: followed by "editing now" (`caption`), each person's
  languages in the tooltip (`languages`). Renders nothing when nobody is.
  """
  attr :people, :list, required: true
  attr :post_uuid, :string, default: nil
  attr :scope, :any, default: nil
  attr :caption, :boolean, default: true, doc: "shows \"editing now\" after the faces"
  attr :languages, :boolean, default: true, doc: "names each person's languages in the tooltip"

  def title_faces(assigns) do
    by_person = Enum.group_by(assigns.people, & &1.uuid)

    people =
      assigns.people
      |> Enum.uniq_by(& &1.uuid)
      |> Enum.map(fn first ->
        languages =
          by_person[first.uuid]
          |> Enum.map(& &1.language)
          |> Enum.filter(&is_binary/1)
          |> Enum.uniq_by(&String.downcase/1)

        detail = if assigns.languages, do: Enum.map_join(languages, ", ", &String.upcase/1)

        first |> Map.delete(:language) |> Map.put(:detail, detail)
      end)

    assigns = assign(assigns, :faces, people)

    ~H"""
    <span
      :if={@faces != []}
      class="inline-flex items-center gap-1.5 text-xs text-base-content/60 shrink-0"
      data-post-editors={@post_uuid}
    >
      <.editor_faces people={@faces} scope={@scope} size="xs" />
      <span :if={@caption}>{gettext("editing now")}</span>
    </span>
    """
  end

  @doc """
  The faces of the people editing one language of a post, for its place on
  the row's language line; nothing when nobody is. With `show_code` the
  language's code follows the faces (a language the line does not show).
  """
  attr :people, :list, required: true
  attr :language, :string, default: nil
  attr :scope, :any, default: nil
  attr :show_code, :boolean, default: false

  def language_faces(assigns) do
    assigns =
      if assigns.show_code and is_binary(assigns.language),
        do:
          update(assigns, :people, fn people ->
            Enum.map(people, &Map.put(&1, :detail, String.upcase(assigns.language)))
          end),
        else: assigns

    ~H"""
    <span
      :if={@people != []}
      class="inline-flex items-center gap-1 text-xs text-base-content/60"
      data-language-editors={@language || ""}
    >
      <.editor_faces people={@people} scope={@scope} size="xs" />
      <span :if={@show_code and @language} class="font-mono">{String.upcase(@language)}</span>
    </span>
    """
  end

  @doc """
  Whether core's `language_switcher` takes the `:item_extra` slot (core
  after 3.10), so faces can sit beside each language. The slot is handed
  on in a dynamic attribute map by `switcher_with_extra/1`, so an older
  core never sees it named.
  """
  @spec language_slot?() :: boolean()
  def language_slot? do
    Code.ensure_loaded?(@language_switcher) and
      function_exported?(@language_switcher, :language_switcher_slots, 0) and
      :item_extra in core_switcher_slots()
  end

  # Never named at compile time: an older core has no such function.
  # credo:disable-for-next-line Credo.Check.Refactor.Apply
  defp core_switcher_slots, do: apply(@language_switcher, :language_switcher_slots, [])

  @doc """
  Core's `language_switcher/1` with an `:item_extra` slot, passed in the
  attribute map so the call compiles on a core without the slot. Only
  for when `language_slot?/0` holds.
  """
  attr :languages, :list, required: true
  attr :switcher, :map, default: %{}, doc: "the switcher's other attributes"
  slot :item_extra, required: true

  def switcher_with_extra(assigns) do
    ~H"""
    <.language_switcher languages={@languages} {Map.put(@switcher, :item_extra, @item_extra)} />
    """
  end
end
