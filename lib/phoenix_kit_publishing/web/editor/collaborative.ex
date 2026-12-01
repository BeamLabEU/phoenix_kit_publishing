defmodule PhoenixKit.Modules.Publishing.Web.Editor.Collaborative do
  @moduledoc """
  Simultaneous editing in the post editor.

  Nobody is locked out: everyone with a post open edits it.

    * **The body** is shared through a live-editing room per document (one
      language of one version, `Publishing.Collab`). The editor joins it with
      `Leaf.Collab.join/2`; Leaf sends every keystroke to the room, the room
      places concurrent edits and writes the body back on its own (a pause in
      the typing, or at most every 15 s), so the body never rides the form's
      save. Carets and selections show in each writer's colour.
    * **The other fields** (title, slug, status, featured image, categories,
      …) are saved field by field — only what this editor changed — and every
      other editor of the post re-reads them (`apply_remote_fields/2`). A
      field this editor has changed and not saved yet, or is typing in, keeps
      its value and shows who changed it meanwhile.
    * **Presence** says who is where: the editor tracks itself on the post's
      and the group's presence topics (`PresenceHelpers`), and draws faces
      beside each language and version.

  A document becomes live once it exists: a new post or a new translation is
  saved with its body like before, and joins its room on that first save.
  `config :phoenix_kit_publishing, :live_editing, enabled: false` turns the
  rooms off; the body is then saved with the fields (one writer's save at a
  time, never a lock).

  HTML mode cannot take a collaborator's edit (Leaf applies remote edits to
  the visual surface and the markdown source only), so it is denied while a
  document is live; a site whose editor default is HTML opens live documents
  in markdown.
  """

  use Gettext, backend: PhoenixKitPublishing.Gettext

  import Phoenix.Component, only: [assign: 3]

  alias Leaf.Collab.Room
  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Collab
  alias PhoenixKit.Modules.Publishing.PresenceHelpers
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub
  alias PhoenixKit.Modules.Publishing.Web.Editor.Forms

  require Logger

  @editor_id "content-editor"

  # ============================================================================
  # State
  # ============================================================================

  @doc "The assigns this module owns, before anything is loaded."
  @spec assign_defaults(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_defaults(socket) do
    socket
    |> assign(:leaf_collab, nil)
    |> assign(:collab_doc, nil)
    |> assign(:body_saved_revision, 0)
    |> assign(:presence_place, nil)
    |> assign(:subscribed_post, nil)
    |> assign(:post_editors, [])
    |> assign(:people_users, %{})
    |> assign(:field_hints, %{})
    |> assign(:focused_field, nil)
    |> assign(:focus_kept, %{})
    |> assign(:field_rev, 0)
  end

  @doc "Whether the editor is in a live document right now."
  @spec live?(Phoenix.LiveView.Socket.t() | map()) :: boolean()
  def live?(%Phoenix.LiveView.Socket{assigns: assigns}), do: live?(assigns)
  def live?(assigns) when is_map(assigns), do: is_binary(assigns[:collab_doc])

  @doc "The body as it stands: the room's text in a live document."
  @spec body(Phoenix.LiveView.Socket.t()) :: String.t()
  def body(socket) do
    case socket.assigns[:leaf_collab] do
      %{content: content} when is_binary(content) -> content
      _ -> socket.assigns[:content] || ""
    end
  end

  @doc """
  Whether the form holds changes not saved yet. In a live document the body
  is the room's business, so only the fields count.
  """
  @spec pending?(Phoenix.LiveView.Socket.t(), map()) :: boolean()
  def pending?(socket, form) do
    post = socket.assigns.post

    body =
      if live?(socket), do: post[:content], else: socket.assigns[:content]

    Forms.dirty?(post, form, body)
  end

  @doc """
  Whether the body has edits the room has not written yet. Drives the
  Saved / Saving indicator next to the fields' own state.
  """
  @spec body_pending?(map()) :: boolean()
  def body_pending?(assigns) do
    case assigns[:leaf_collab] do
      %{revision: revision} when is_integer(revision) ->
        revision > (assigns[:body_saved_revision] || 0)

      _ ->
        false
    end
  end

  @doc "The editor's Leaf `deny` list: no HTML mode while the document is live."
  @spec deny(map()) :: [atom()]
  def deny(assigns), do: if(live?(assigns), do: [:html_mode], else: [])

  @doc "The mode the editor opens in: HTML is not available in a live document."
  @spec editor_mode(atom(), map()) :: atom()
  def editor_mode(:html, assigns), do: if(live?(assigns), do: :markdown, else: :html)
  def editor_mode(mode, _assigns), do: mode

  @doc false
  @spec enabled?() :: boolean()
  def enabled?, do: Collab.option(:enabled) != false

  # ============================================================================
  # Sync — presence, subscriptions and the room, from what is loaded
  # ============================================================================

  @doc """
  Brings presence, subscriptions and the room in line with what the editor
  has loaded now. Called after every load, switch and save; idempotent.

  `:first_load` — the page's first load (the template renders the room's
  text itself); otherwise a document joined in the same scope it had (a new
  post or translation just saved) is reconciled with what is on screen.
  """
  @spec sync(Phoenix.LiveView.Socket.t(), keyword()) :: Phoenix.LiveView.Socket.t()
  def sync(socket, opts \\ []) do
    if Phoenix.LiveView.connected?(socket) do
      socket
      |> sync_subscriptions()
      |> sync_presence()
      |> sync_room(opts)
    else
      socket
    end
  end

  defp sync_subscriptions(socket) do
    wanted =
      case {socket.assigns[:group_slug], post_uuid(socket)} do
        {group, uuid} when is_binary(group) and is_binary(uuid) -> {group, uuid}
        _ -> nil
      end

    case socket.assigns[:subscribed_post] do
      ^wanted ->
        socket

      previous ->
        unsubscribe_post(previous)
        subscribe_post(wanted)
        assign(socket, :subscribed_post, wanted)
    end
  end

  defp subscribe_post(nil), do: :ok

  defp subscribe_post({group_slug, post_uuid}) do
    PublishingPubSub.subscribe_to_post_translations(group_slug, post_uuid)
    PublishingPubSub.subscribe_to_post_versions(group_slug, post_uuid)
    PublishingPubSub.subscribe_to_post_fields(post_uuid)
    PresenceHelpers.subscribe(PresenceHelpers.post_topic(post_uuid))
  end

  defp unsubscribe_post(nil), do: :ok

  defp unsubscribe_post({group_slug, post_uuid}) do
    PublishingPubSub.unsubscribe_from_post_translations(group_slug, post_uuid)
    PublishingPubSub.unsubscribe_from_post_versions(group_slug, post_uuid)
    PublishingPubSub.unsubscribe_from_post_fields(post_uuid)
    PresenceHelpers.unsubscribe(PresenceHelpers.post_topic(post_uuid))
  end

  defp sync_presence(socket) do
    user = socket.assigns[:phoenix_kit_current_user]
    previous = socket.assigns[:presence_place]

    place =
      case {user, socket.assigns[:subscribed_post]} do
        {%{uuid: _}, {group_slug, post_uuid}} ->
          %{
            group_slug: group_slug,
            post_uuid: post_uuid,
            version: socket.assigns[:current_version],
            language: socket.assigns[:current_language]
          }

        _ ->
          nil
      end

    cond do
      place == previous ->
        socket

      is_nil(place) ->
        PresenceHelpers.untrack_editor(socket.id, previous)
        socket |> assign(:presence_place, nil) |> assign(:post_editors, [])

      true ->
        PresenceHelpers.track_editor(socket.id, user, place, previous)

        socket
        |> assign(:presence_place, place)
        |> refresh_editors()
    end
  rescue
    # The Presence process is not running (a host without `children/0`).
    ArgumentError -> socket
  end

  @doc "Re-reads who is editing the post (on a presence diff)."
  @spec refresh_editors(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_editors(socket) do
    case post_uuid(socket) do
      uuid when is_binary(uuid) ->
        editors = PresenceHelpers.list_post_editors(uuid)
        known = socket.assigns[:people_users] || %{}

        missing =
          editors
          |> Enum.map(& &1.user_uuid)
          |> Enum.uniq()
          |> Enum.reject(&Map.has_key?(known, &1))

        socket
        |> assign(:post_editors, editors)
        # A uuid with no user row is remembered as nil, so it is asked once.
        |> assign(:people_users, Map.merge(known, lookup(missing)))

      _ ->
        assign(socket, :post_editors, [])
    end
  end

  defp lookup(uuids),
    do: Map.merge(Map.new(uuids, &{&1, nil}), PresenceHelpers.users_by_uuid(uuids))

  @doc """
  The faces of the OTHER people editing this post, by place:
  `%{languages: %{lang => faces}, versions: %{version => faces},
  document: faces}` — languages within the current version, versions any
  language, `document` the one this editor has open.
  """
  @spec others(map()) :: map()
  def others(assigns) do
    me = get_in(assigns, [:phoenix_kit_current_user, Access.key(:uuid)])
    users = assigns[:people_users] || %{}
    version = assigns[:current_version]
    language = assigns[:current_language]

    entries = Enum.reject(assigns[:post_editors] || [], &(&1.user_uuid == me))
    same_version = Enum.filter(entries, &(&1.version == version))

    %{
      languages:
        same_version
        |> Enum.group_by(& &1.language)
        |> Map.new(fn {lang, list} -> {lang, PresenceHelpers.faces(list, users)} end),
      versions:
        entries
        |> Enum.group_by(& &1.version)
        |> Map.new(fn {v, list} -> {v, PresenceHelpers.faces(list, users)} end),
      document:
        same_version
        |> Enum.filter(&(&1.language == language))
        |> PresenceHelpers.faces(users)
    }
  end

  # The document this editor should be in: an existing row of an existing
  # post, while live editing is on.
  defp wanted_document(socket) do
    assigns = socket.assigns
    post = assigns[:post]
    version = assigns[:current_version]
    language = assigns[:current_language]

    with true <- enabled?(),
         false <- assigns[:is_new_post] == true,
         false <- assigns[:is_new_translation] == true,
         uuid when is_binary(uuid) <- post && post[:uuid],
         true <- is_integer(version) and is_binary(language),
         true <- language in (post[:available_languages] || []) do
      Collab.document_id(uuid, version, language)
    else
      _ -> nil
    end
  end

  defp sync_room(socket, opts) do
    wanted = wanted_document(socket)
    current = socket.assigns[:collab_doc]

    cond do
      wanted == current ->
        socket

      is_nil(wanted) ->
        leave(socket)

      true ->
        before = body(socket)
        first_load? = Keyword.get(opts, :first_load, false)
        same_scope? = Keyword.get(opts, :same_scope, false)

        socket
        |> leave()
        |> join(wanted)
        |> maybe_adopt_local(before, not first_load? and same_scope?)
    end
  end

  # A document that was not live a moment ago (a new post or translation
  # just saved): what is on screen may hold a keystroke or two the save did
  # not, and nobody else can be in the room yet. The screen's text wins.
  defp maybe_adopt_local(socket, before, true) do
    case socket.assigns[:leaf_collab] do
      %{content: content, room: room, session_id: session} = state
      when is_binary(before) and before != content ->
        result = Room.adopt(room, session, before)

        Phoenix.PubSub.broadcast_from(
          state.pubsub,
          self(),
          state.topic,
          {:leaf_collab_adopted, result}
        )

        send_revision(result.revision)

        socket
        |> assign(:leaf_collab, %{state | content: before, revision: result.revision})
        |> assign(:content, before)

      _ ->
        socket
    end
  catch
    :exit, _ -> socket
  end

  defp maybe_adopt_local(socket, _before, false), do: socket

  defp join(socket, document_id) do
    case Collab.ensure_room(document_id) do
      {:ok, room} ->
        do_join(socket, document_id, room, 1)

      {:error, reason} ->
        Logger.warning(
          "[Publishing.Editor] live editing unavailable for #{document_id}: #{inspect(reason)}"
        )

        socket
    end
  end

  defp do_join(socket, document_id, room, attempts_left) do
    user = socket.assigns[:phoenix_kit_current_user]

    identity =
      if user,
        do: %{
          name: PresenceHelpers.display_name(user),
          color: PresenceHelpers.color_for(user.uuid)
        },
        else: %{}

    socket =
      Leaf.Collab.join(socket,
        room: room,
        editor_id: @editor_id,
        identity: identity,
        deny: [:html_mode]
      )

    state = socket.assigns.leaf_collab
    send_revision(state.revision)

    socket
    |> assign(:collab_doc, document_id)
    |> assign(:body_saved_revision, state.revision)
    |> assign(:content, state.content)
  catch
    # The room idled out between `ensure_room/1` and the join. `join/2`
    # subscribes before it calls the room, so the subscription is undone
    # before the second attempt.
    :exit, _reason when attempts_left > 0 ->
      Phoenix.PubSub.unsubscribe(Collab.pubsub(), Collab.topic(document_id))

      case Collab.ensure_room(document_id) do
        {:ok, room} -> do_join(socket, document_id, room, attempts_left - 1)
        _ -> socket
      end

    :exit, _reason ->
      Phoenix.PubSub.unsubscribe(Collab.pubsub(), Collab.topic(document_id))
      socket
  end

  @doc "Leaves the room (a switch to a document that is not live)."
  @spec leave(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def leave(socket) do
    socket =
      try do
        Leaf.Collab.leave(socket)
      catch
        # The room is gone already: undo the rest of `join/2` by hand.
        :exit, _reason ->
          case socket.assigns[:leaf_collab] do
            %{pubsub: pubsub, topic: topic} ->
              Phoenix.PubSub.unsubscribe(pubsub, topic)

              socket
              |> Phoenix.LiveView.detach_hook(:leaf_collab, :handle_info)
              |> assign(:leaf_collab, nil)

            _ ->
              socket
          end
      end

    socket
    |> assign(:collab_doc, nil)
    |> assign(:leaf_collab, nil)
  end

  defp send_revision(revision) do
    Phoenix.LiveView.send_update(Leaf, id: @editor_id, action: :revision, revision: revision)
  end

  @doc "Writes the room's body now (Save now, a switch, a preview)."
  @spec flush_body(Phoenix.LiveView.Socket.t()) :: :ok | {:error, term()}
  def flush_body(socket) do
    case socket.assigns[:collab_doc] do
      nil -> :ok
      document_id -> Collab.flush(document_id)
    end
  end

  @doc "Notes the body revision the room just wrote."
  @spec body_saved(Phoenix.LiveView.Socket.t(), String.t(), integer()) ::
          Phoenix.LiveView.Socket.t()
  def body_saved(socket, document_id, revision) do
    if socket.assigns[:collab_doc] == document_id do
      assign(
        socket,
        :body_saved_revision,
        max(revision, socket.assigns[:body_saved_revision] || 0)
      )
    else
      socket
    end
  end

  # ============================================================================
  # Field saves
  # ============================================================================

  @doc """
  Tells the other editors of this post which fields were just saved.
  """
  @spec broadcast_fields_saved(Phoenix.LiveView.Socket.t(), [String.t()]) :: :ok
  def broadcast_fields_saved(_socket, []), do: :ok

  def broadcast_fields_saved(socket, fields) do
    with uuid when is_binary(uuid) <- post_uuid(socket) do
      user = socket.assigns[:phoenix_kit_current_user]

      PublishingPubSub.broadcast_post_fields_saved(%{
        post_uuid: uuid,
        version: socket.assigns[:current_version],
        language: socket.assigns[:current_language],
        fields: fields,
        by: user && PresenceHelpers.display_name(user),
        source: socket.id
      })
    end

    :ok
  end

  # Which fields a save in another place reaches here: the post slug is the
  # post's, these belong to the version (every language), the rest to one
  # language.
  @post_fields ~w(slug)
  @language_fields ~w(title url_slug og_title og_description og_image_uuid)

  @doc """
  Another editor saved fields of this post. Re-reads the post and takes the
  stored value of every field this editor has not changed; a field it has
  changed (or is typing in) keeps its value and gets a "changed by" hint.
  The body is never touched here — it is the room's.
  """
  @spec apply_remote_fields(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def apply_remote_fields(socket, %{source: source} = payload) do
    fields = Enum.filter(payload.fields, &reaches_here?(&1, payload, socket))

    # A new translation has no row to re-read yet (a read would fall back to
    # another language); its first save takes the stored fields anyway.
    if source == socket.id or fields == [] or post_uuid(socket) != payload.post_uuid or
         socket.assigns[:is_new_translation] == true do
      socket
    else
      reload_fields(socket, fields, payload[:by])
    end
  end

  defp reaches_here?(field, payload, socket) do
    same_version? = payload.version == socket.assigns[:current_version]

    cond do
      field in @post_fields ->
        true

      field in @language_fields ->
        same_version? and payload.language == socket.assigns[:current_language]

      true ->
        same_version?
    end
  end

  # Re-reads the post and takes the stored value of EVERY field this editor
  # has not changed and is not typing in — not only the fields the notice
  # names: the baseline moves for all of them, so a field another writer
  # changed without a notice (the machine API, an import, a second save
  # whose notice is still on its way) would otherwise read as this editor's
  # change and be written back by its next save.
  #
  # A field that only has focus (nothing typed) keeps what is on screen —
  # LiveView would not redraw it anyway — and is remembered in
  # `:focus_kept` with the value it showed; on blur it takes the stored
  # value unless the writer typed meanwhile (`blur/2`).
  defp reload_fields(socket, fields, by) do
    assigns = socket.assigns
    post = assigns.post

    case Publishing.read_post_by_uuid(
           post.uuid,
           assigns[:current_language],
           assigns[:current_version]
         ) do
      {:ok, fresh} ->
        fresh = %{fresh | group: assigns.group_slug}
        old_base = Forms.post_form(post)
        new_base = Forms.post_form(fresh)
        form = assigns.form
        focused = assigns[:focused_field]
        changed = Forms.changed_fields(post, form)
        kept = Enum.uniq(if(is_binary(focused), do: [focused | changed], else: changed))

        merged = Map.merge(form, Map.drop(new_base, kept))
        moved = Enum.filter(kept, &(Map.get(new_base, &1) != Map.get(old_base, &1)))

        focus_kept =
          if is_binary(focused) and focused not in changed and focused in moved,
            do: Map.put_new(assigns[:focus_kept] || %{}, focused, Map.get(form, focused)),
            else: assigns[:focus_kept] || %{}

        hints =
          Enum.reduce(moved, assigns[:field_hints] || %{}, fn field, acc ->
            who = if field in fields, do: by, else: nil
            Map.put(acc, field, who || gettext("someone"))
          end)

        socket
        |> assign(:post, keep_body(fresh, post))
        |> assign(:db_post_slug, fresh[:slug])
        |> Forms.assign_form_with_tracking(merged)
        |> assign(:available_languages, fresh.available_languages)
        |> assign(:version_statuses, fresh[:version_statuses] || assigns[:version_statuses])
        |> assign(:saved_status, Map.get(fresh.metadata, :status, assigns[:saved_status]))
        |> assign(:field_hints, hints)
        |> assign(:focus_kept, focus_kept)
        |> then(&assign(&1, :has_pending_changes, pending?(&1, merged)))

      {:error, _} ->
        socket
    end
  end

  # The post map's body is only the baseline for the non-live path; keep
  # the one this editor holds so a re-read never reads as a body edit.
  defp keep_body(fresh, old), do: Map.put(fresh, :content, old[:content])

  @doc "A field gained focus (`phx-focus`)."
  @spec focus(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def focus(socket, field), do: assign(socket, :focused_field, field)

  @doc """
  A field lost focus (`phx-blur`). LiveView never rewrites the input that
  has focus, so a value another editor saved meanwhile is drawn now. A
  field that was only focused — it still shows what it showed when the
  other save landed — takes the stored value; one typed in keeps the
  writer's value and its hint.
  """
  @spec blur(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def blur(socket, field) do
    focus_kept = socket.assigns[:focus_kept] || %{}

    socket =
      case Map.fetch(focus_kept, field) do
        {:ok, shown} ->
          socket
          |> assign(:focus_kept, Map.delete(focus_kept, field))
          |> take_stored_unless_typed(field, shown)

        :error ->
          socket
      end

    socket
    |> assign(:focused_field, nil)
    |> assign(:field_rev, (socket.assigns[:field_rev] || 0) + 1)
    |> then(fn s ->
      if Map.get(s.assigns.form, field) == Map.get(Forms.post_form(s.assigns.post), field),
        do: assign(s, :field_hints, Map.delete(s.assigns[:field_hints] || %{}, field)),
        else: s
    end)
  end

  defp take_stored_unless_typed(socket, field, shown) do
    form = socket.assigns.form

    if Map.get(form, field) == shown do
      merged = Map.put(form, field, Map.get(Forms.post_form(socket.assigns.post), field))

      socket
      |> Forms.assign_form_with_tracking(merged)
      |> then(&assign(&1, :has_pending_changes, pending?(&1, merged)))
    else
      socket
    end
  end

  @doc "Drops the hints of fields this editor just saved."
  @spec clear_hints(Phoenix.LiveView.Socket.t(), [String.t()]) :: Phoenix.LiveView.Socket.t()
  def clear_hints(socket, fields),
    do: assign(socket, :field_hints, Map.drop(socket.assigns[:field_hints] || %{}, fields))

  defp post_uuid(socket) do
    case socket.assigns[:post] do
      %{uuid: uuid} when is_binary(uuid) -> uuid
      _ -> nil
    end
  end
end
