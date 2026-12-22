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
  Live editing is the Publishing setting `publishing_live_editing` (on by
  default; the host's `config :phoenix_kit_publishing, :live_editing,
  enabled:` overrides it). Off — or for a Leaf script that does not edit
  live — the body is saved with the fields, one writer's save at a time,
  never a lock, and a save over a body somebody else saved meanwhile is
  refused and kept (`Persistence`).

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
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.PresenceHelpers
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.Web.Editor
  alias PhoenixKit.Modules.Publishing.Web.Editor.Forms
  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers

  require Logger

  @editor_id "content-editor"

  # One activity entry per person and document at most this often for live
  # typing (a room writes after every pause).
  @log_every_ms 10 * 60 * 1000

  # How long a page that typed without an operation gets to send one before
  # it counts as a Leaf script that does not edit live.
  @client_probe_ms 1_000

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
    |> assign(:collab_left, nil)
    |> assign(:collab_fresh_mount?, fresh_mount?(socket))
    |> assign(:collab_ready_seen?, false)
    |> assign(:collab_joined?, false)
    |> assign(:collab_revision_held?, false)
    # Whether the page's Leaf script edits live: it says so with its first
    # `ready` or operation (`guard/2`).
    |> assign(:collab_client?, false)
    |> assign(:collab_unsupported?, false)
    |> assign(:collab_probe, nil)
    |> assign(:body_contributed, MapSet.new())
    |> assign(:body_logged, %{})
    |> assign(:live_stash, [])
    |> assign(:stash_doc, nil)
    # Before `Leaf.Collab.join/2`'s own hook, which every join attaches
    # after it: hooks run in the order attached.
    |> Phoenix.LiveView.attach_hook(:publishing_collab_guard, :handle_info, &guard/2)
  end

  # A page the browser has just loaded, as opposed to a socket that came
  # back (LiveView counts the mounts of a view in `_mounts`).
  defp fresh_mount?(socket) do
    if Phoenix.LiveView.connected?(socket) do
      (Phoenix.LiveView.get_connect_params(socket) || %{})["_mounts"] in [nil, 0]
    else
      true
    end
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

    Forms.dirty?(post, unfocus_kept(socket, form), body)
  end

  @doc """
  The fields a save of an existing post writes: those this editor changed
  (`Forms.changed_fields/2`), less a field that only has focus and still
  shows what it showed when a colleague's save landed (`blur/2` takes the
  stored value for it): writing it would put the old value back.
  """
  @spec changed_fields(Phoenix.LiveView.Socket.t()) :: [String.t()]
  def changed_fields(socket),
    do: Forms.changed_fields(socket.assigns.post, unfocus_kept(socket, socket.assigns.form))

  # The form with every focus-kept field that was not typed in set back to
  # the stored value.
  defp unfocus_kept(socket, form) do
    stored = Forms.stored_form(socket.assigns.post)

    Enum.reduce(socket.assigns[:focus_kept] || %{}, form, fn {field, shown}, acc ->
      if Map.get(acc, field) == shown, do: Map.put(acc, field, Map.get(stored, field)), else: acc
    end)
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

  # Leaf's own video entries, in every document. From Leaf 0.15 the video
  # button is a menu with "By URL", and the slash menu has "Video from URL":
  # both write a raw `<video src="…">` tag, which the public renderer removes
  # with every other author `<video>` (`Renderer.Sanitizer`), so the writer
  # saw a player and the reader nothing. Leaf has no switch for that entry
  # alone; denying `:video` takes its video button and slash entries away
  # and strips nothing from a stored body (`Leaf.strip_denied/2` strips
  # links and images only). The editor's own "phk-video" button opens the
  # `<Video>` form instead.
  @always_denied [:video]

  @doc """
  The editor's Leaf `deny` list: Leaf's own video entries always (the
  editor's Video button opens the `<Video>` form instead), and no HTML
  mode while the document is live.
  """
  @spec deny(map()) :: [atom()]
  def deny(assigns),
    do: if(live?(assigns), do: [:html_mode | @always_denied], else: @always_denied)

  @doc "The mode the editor opens in: HTML is not available in a live document."
  @spec editor_mode(atom(), map()) :: atom()
  def editor_mode(:html, assigns), do: if(live?(assigns), do: :markdown, else: :html)
  def editor_mode(mode, _assigns), do: mode

  @doc false
  @spec enabled?() :: boolean()
  def enabled?, do: Collab.enabled?()

  # ============================================================================
  # The guard in front of Leaf.Collab's hook
  # ============================================================================

  @doc false
  # What reaches `Leaf.Collab`'s hook from the browser is checked here first.
  #
  #   * After a switch, until the browser confirms it holds the new document
  #     (`awaiting_buffer_ref`, see `Helpers.set_editor_content/2`), what the
  #     surface sends is about the document it is leaving: an edit typed
  #     just before the switch goes to the room it was typed for, a change
  #     or ready event is dropped. Handed to the new room they would be
  #     refused, reconciled, and the old text adopted over the new one.
  #   * While the editor may not write (a running AI translation, a deleted
  #     version) edits are refused and the surface is put back.
  #   * A page that has just loaded holds nothing the room has not seen, so
  #     its first `ready` never rewrites the document: Leaf's own serialisation
  #     of an untouched body (list markers, spacing) is not an edit. The
  #     body takes that form with the first real edit. A socket that comes
  #     back is left to Leaf, which adopts what the surface holds — possibly
  #     the only copy of what was typed while it was away.
  #   * Edits that go through are remembered, so the body's save can name
  #     who typed it (`body_saved/3`).
  @spec guard(term(), Phoenix.LiveView.Socket.t()) ::
          {:cont | :halt, Phoenix.LiveView.Socket.t()}
  def guard(message, socket) do
    socket = forget_left_room(socket)
    if live?(socket), do: guard_live(message, socket), else: {:cont, socket}
  end

  # The room just left matters only until the hand-over that followed the
  # switch is done; a later hand-over (a reload of the same document) must
  # not send edits back to it.
  defp forget_left_room(socket) do
    if socket.assigns[:collab_left] && not handing_over?(socket),
      do: assign(socket, :collab_left, nil),
      else: socket
  end

  defp guard_live({:leaf_operation, op}, socket) do
    socket =
      socket
      |> assign(:collab_client?, true)
      |> assign(:collab_local_revision, nil)

    cond do
      handing_over?(socket) ->
        {:halt, to_previous_room(socket, op)}

      may_not_write?(socket) ->
        {:halt, put_back(socket, op)}

      true ->
        {:cont, contributed(socket, socket.assigns.collab_doc)}
    end
  end

  defp guard_live({:leaf_changed, payload} = message, socket) do
    cond do
      handing_over?(socket) or may_not_write?(socket) ->
        {:halt, socket}

      is_integer(socket.assigns[:collab_local_revision]) ->
        {:halt, catch_up_local(socket, payload)}

      # Typing reported by a surface that has sent neither an operation nor
      # a ready yet. A Leaf script that edits live sends its operation
      # within a moment (a blur can push the change first, and a document
      # that turns live mid-page gets no ready); one that does not (a stale
      # bundle) never will, its typing would never reach the room, and the
      # indicator would say Saved. So the editor waits a moment
      # (`@client_probe_ms`) before deciding (`{:publishing_collab_probe, _}`).
      not socket.assigns[:collab_client?] and Map.get(payload, :dirty) == true ->
        {:cont, arm_client_probe(socket, message)}

      socket.assigns.leaf_collab.reconcile ->
        before_reconcile(socket)

      true ->
        {:cont, socket}
    end
  end

  defp guard_live({:leaf_ready, %{markdown: markdown} = ready}, socket) do
    first_on_fresh_page? =
      socket.assigns[:collab_fresh_mount?] and not socket.assigns[:collab_ready_seen?]

    # Only a Leaf script that edits live sends `ready`.
    socket =
      socket
      |> assign(:collab_ready_seen?, true)
      |> assign(:collab_client?, true)

    cond do
      handing_over?(socket) ->
        {:halt, socket}

      first_on_fresh_page? or may_not_write?(socket) ->
        keep_rooms_text(socket, markdown, ready[:revision])

      true ->
        returned_surface(socket, markdown, ready[:revision])
    end
  end

  # No operation came within the moment: the script does not edit live. The
  # editor leaves the room and edits on its own for good; the last change it
  # reported is handled again as a plain one.
  defp guard_live({:publishing_collab_probe, ref}, socket) do
    doc = socket.assigns.collab_doc
    save? = socket.assigns[:save_after_probe] == true

    case socket.assigns[:collab_probe] do
      # Only for the document it was armed on: a change typed into another
      # document is never applied to this one.
      %{ref: ^ref, doc: ^doc, message: {:leaf_changed, payload}}
      when not socket.assigns.collab_client? ->
        # Handled again as a plain change — tagged with its document, so it
        # never lands in another one (`Web.Editor`).
        send(self(), {:publishing_probe_replay, doc, payload})
        {:halt, socket |> drop_unsupported() |> after_probe(save?)}

      # The script proved itself meanwhile: the check is over.
      %{ref: ^ref, doc: ^doc} ->
        {:halt, socket |> assign(:collab_probe, nil) |> after_probe(save?)}

      # A timer of a check that has since ended or moved to another
      # document: the current check, if any, is left alone.
      _ ->
        {:halt, socket}
    end
  end

  defp guard_live(_message, socket), do: {:cont, socket}

  # Leaf adopts this session's text wholesale next: the room's text is kept
  # and its run ends first (`Collab.Store`). When that cannot be done,
  # nothing is adopted over it; the session stays reconciling.
  defp before_reconcile(socket) do
    case Collab.seal_run(socket.assigns.collab_doc) do
      :ok -> {:cont, contributed(socket, socket.assigns.collab_doc)}
      {:error, _} -> {:halt, Phoenix.LiveView.put_flash(socket, :error, unkept_room_message())}
    end
  end

  @doc "Runs the Save the editor was asked for once the check has decided."
  @spec defer_save_until_probe(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def defer_save_until_probe(socket), do: assign(socket, :save_after_probe, true)

  defp after_probe(socket, save?) do
    # After the replayed change, which was sent first.
    if save?, do: send(self(), :publishing_deferred_save)
    assign(socket, :save_after_probe, false)
  end

  defp cancel_probe(socket) do
    case socket.assigns[:collab_probe] do
      %{timer: timer} -> Process.cancel_timer(timer)
      _ -> :ok
    end

    socket
    |> assign(:collab_probe, nil)
    |> assign(:save_after_probe, false)
  end

  defp drop_unsupported(socket) do
    Logger.warning(
      "[Publishing.Editor] the editor's Leaf script does not edit live; editing on its own"
    )

    socket
    |> assign(:collab_probe, nil)
    |> leave()
    |> assign(:collab_unsupported?, true)
  end

  @doc """
  Settles a pending check of the page's Leaf script now (a switch, a Save):
  by then a script that edits live has sent its operation, so one that has
  not does not edit live. Answers the socket — out of the room then — and
  the change it last reported, for the caller to take before acting.
  """
  @spec settle_client_probe(Phoenix.LiveView.Socket.t()) ::
          {Phoenix.LiveView.Socket.t(), map() | nil}
  def settle_client_probe(socket) do
    doc = socket.assigns[:collab_doc]

    case socket.assigns[:collab_probe] do
      %{doc: ^doc, message: {:leaf_changed, payload}} when not socket.assigns.collab_client? ->
        {drop_unsupported(socket), payload}

      _ ->
        {socket, nil}
    end
  end

  defp arm_client_probe(socket, message) do
    case socket.assigns[:collab_probe] do
      %{doc: doc} = probe when doc == socket.assigns.collab_doc ->
        assign(socket, :collab_probe, %{probe | message: message})

      _ ->
        ref = make_ref()
        timer = Process.send_after(self(), {:publishing_collab_probe, ref}, @client_probe_ms)

        assign(socket, :collab_probe, %{
          ref: ref,
          timer: timer,
          doc: socket.assigns.collab_doc,
          message: message
        })
    end
  end

  # A socket that came back says what its surface holds and the last revision
  # it heard. Leaf adopts that text over the room's whenever the room has not
  # moved past the revision, which is right for what was typed offline in THIS
  # room. But a room that idled out starts again at revision 0, so a tab that
  # slept through it always looks ahead: its old text went over everything the
  # others wrote since. So:
  #
  #   * the same text: nothing to settle;
  #   * exactly the room's revision: Leaf adopts it, the room's text kept first;
  #   * any other: the room's text stands (Leaf's resync), and the surface's,
  #     which may hold typing nobody else has, is kept as a copy first.
  defp returned_surface(socket, markdown, revision) do
    %{room: room, deny: deny} = socket.assigns.leaf_collab
    snapshot = Room.snapshot(room)
    heard = (is_integer(revision) && revision) || 0

    cond do
      markdown == snapshot.document or markdown == Leaf.strip_denied(snapshot.document, deny) ->
        {:cont, announce_held_revision(socket, snapshot.revision)}

      heard == snapshot.revision ->
        if Collab.seal_run(socket.assigns.collab_doc) == :ok,
          do: {:cont, assign(socket, :collab_revision_held?, false)},
          else: {:halt, Phoenix.LiveView.put_flash(socket, :error, unkept_room_message())}

      keep_surface(socket, markdown) == :ok ->
        send(self(), {:leaf_resync, %{editor_id: @editor_id}})
        {:halt, socket |> assign(:collab_revision_held?, false) |> load_stash()}

      true ->
        {:halt, Phoenix.LiveView.put_flash(socket, :error, unkept_room_message())}
    end
  catch
    :exit, _reason -> {:cont, socket}
  end

  defp announce_held_revision(socket, revision) do
    if socket.assigns[:collab_revision_held?], do: send_revision(revision)
    assign(socket, :collab_revision_held?, false)
  end

  defp keep_surface(socket, markdown) do
    case Collab.parse_document_id(socket.assigns.collab_doc) do
      {:ok, {post_uuid, version, language}} when is_binary(markdown) ->
        {module, function} = Collab.Store.keeper()
        apply(module, function, [post_uuid, version, language, markdown, []])

      _ ->
        {:error, :not_found}
    end
  end

  defp handing_over?(socket), do: is_binary(socket.assigns[:awaiting_buffer_ref])

  # A new post or translation has just become live with what was on screen
  # at its first save (`maybe_adopt_local/3`). Keystrokes typed while that
  # save ran were not in it, and the surface — which only starts sending
  # operations now — reports them in its next change. Nobody else can have
  # edited the brand-new document while its revision has not moved, so that
  # text is the document: the room takes it. Once anything else happens the
  # window is closed.
  defp catch_up_local(socket, payload) do
    %{room: room, session_id: session} = state = socket.assigns.leaf_collab
    markdown = Map.get(payload, :markdown)
    local_revision = socket.assigns.collab_local_revision
    snapshot = Room.snapshot(room)
    socket = assign(socket, :collab_local_revision, nil)

    if is_binary(markdown) and Map.get(payload, :dirty) == true and
         snapshot.revision == local_revision and markdown != snapshot.document do
      result = Room.adopt(room, session, markdown)

      Phoenix.PubSub.broadcast_from(
        state.pubsub,
        self(),
        state.topic,
        {:leaf_collab_adopted, result}
      )

      send_revision(result.revision)

      socket
      |> assign(:leaf_collab, %{state | content: markdown, revision: result.revision})
      |> assign(:content, markdown)
      |> contributed(socket.assigns.collab_doc)
    else
      socket
    end
  catch
    :exit, _reason -> socket
  end

  defp may_not_write?(socket),
    do: socket.assigns[:readonly?] == true or socket.assigns[:translation_locked?] == true

  # A `ready` that would be adopted is dropped; a room that moved on since
  # the page was drawn is still handed to it (Leaf's resync).
  defp keep_rooms_text(socket, markdown, revision) do
    %{room: room} = socket.assigns.leaf_collab
    snapshot = Room.snapshot(room)

    if markdown != snapshot.document and
         snapshot.revision <= ((is_integer(revision) && revision) || 0) do
      {:halt, socket}
    else
      {:cont, socket}
    end
  catch
    :exit, _reason -> {:cont, socket}
  end

  # An edit typed into the document this editor has just left.
  defp to_previous_room(socket, op) do
    case socket.assigns[:collab_left] do
      %{room: room, session_id: session, pubsub: pubsub, topic: topic, document_id: doc} ->
        case Room.apply_operation(room, session, op) do
          %{applied: true} = result ->
            Phoenix.PubSub.broadcast(pubsub, topic, {:leaf_collab_changed, result})
            contributed(socket, doc)

          _refused ->
            Logger.warning(
              "[Publishing.Editor] an edit typed before a switch could not be placed"
            )

            socket
        end

      _ ->
        socket
    end
  catch
    :exit, _reason -> socket
  end

  # Settles the refused edit for the surface and hands it the room's text.
  defp put_back(socket, op) do
    %{room: room, editor_id: editor_id} = socket.assigns.leaf_collab
    snapshot = Room.snapshot(room)

    Phoenix.LiveView.send_update(Leaf,
      id: editor_id,
      action: :revision,
      revision: snapshot.revision,
      seq: Map.get(op, :seq)
    )

    Phoenix.LiveView.send_update(Leaf,
      id: editor_id,
      action: :apply_operation,
      content: snapshot.document,
      op: %{
        at: 0,
        remove: 0,
        insert: "",
        rendered: nil,
        resync: true,
        revision: snapshot.revision
      }
    )

    socket
  catch
    :exit, _reason -> socket
  end

  # The first edit since the room's last write records who made it, not the
  # write: a page closed within the write's delay is gone by then.
  defp contributed(socket, document_id) when is_binary(document_id) do
    contributed = socket.assigns[:body_contributed] || MapSet.new()

    if MapSet.member?(contributed, document_id),
      do: socket,
      else:
        socket
        |> assign(:body_contributed, MapSet.put(contributed, document_id))
        |> attribute(document_id)
  end

  defp contributed(socket, _document_id), do: socket

  # ============================================================================
  # Text the row refused — recoverable copies (`Posts.live_stash/3`)
  # ============================================================================

  @doc "Re-reads the document's recoverable copies of refused live text."
  @spec load_stash(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load_stash(socket) do
    case Collab.parse_document_id(document(socket)) do
      {:ok, {post_uuid, version, language}} ->
        stash = Posts.live_stash(post_uuid, version, language)

        entries =
          Enum.map(stash.entries, fn entry ->
            Map.put(entry, :digest, stash_digest(entry.content))
          end)

        # The row's flag is the refusal as it stands: set by the refused
        # write, cleared by the next one that goes through and by a room
        # that loads the row. Leaf's own assign only hears the room it is
        # in, so a flag left by an earlier room would otherwise never clear.
        socket
        |> assign(:live_stash, entries)
        |> put_conflict(stash.conflict)

      _ ->
        assign(socket, :live_stash, [])
    end
  end

  @doc """
  The document the editor has open: its live room's, or — not live — the
  one its post, version and language name (nil for a post or translation
  not saved yet).
  """
  @spec document(Phoenix.LiveView.Socket.t()) :: String.t() | nil
  def document(socket) do
    assigns = socket.assigns

    case assigns[:collab_doc] do
      doc when is_binary(doc) ->
        doc

      _ ->
        with false <- assigns[:is_new_post] == true or assigns[:is_new_translation] == true,
             %{uuid: uuid} when is_binary(uuid) <- assigns[:post],
             version when is_integer(version) <- assigns[:current_version],
             language when is_binary(language) <- assigns[:current_language] do
          Collab.document_id(uuid, version, language)
        else
          _ -> nil
        end
    end
  end

  defp put_conflict(socket, conflict) do
    case socket.assigns[:leaf_collab] do
      %{} = state -> assign(socket, :leaf_collab, %{state | conflict: conflict})
      _ -> socket
    end
  end

  @doc "A copy's id in the page: a digest of its text."
  @spec stash_digest(String.t()) :: String.t()
  def stash_digest(content),
    do: Base.url_encode64(Collab.Store.digest(content), padding: false)

  @doc """
  The recoverable copy at `index` when it still carries `digest` (the list
  may have moved since the page was drawn), else nil.
  """
  @spec stash_entry(Phoenix.LiveView.Socket.t(), term(), term()) :: map() | nil
  def stash_entry(socket, index, digest) do
    with index when is_binary(index) <- index,
         {index, ""} <- Integer.parse(index),
         %{digest: ^digest} = entry <- Enum.at(socket.assigns[:live_stash] || [], index) do
      Map.put(entry, :index, index)
    else
      _ -> nil
    end
  end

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
      # Again: the room's session (joined or left just now) is in the meta.
      |> sync_presence()
      |> sync_stash()
    else
      socket
    end
  end

  # The kept copies of the document on screen. A room loads them when it is
  # joined; without one they are read here whenever the document changes,
  # so an editor lists them without waiting for a refusal or a save.
  defp sync_stash(socket) do
    doc = document(socket)

    cond do
      socket.assigns[:stash_doc] == doc and not is_nil(doc) ->
        socket

      live?(socket) ->
        assign(socket, :stash_doc, doc)

      is_nil(doc) ->
        socket |> assign(:stash_doc, nil) |> assign(:live_stash, [])

      true ->
        socket |> assign(:stash_doc, doc) |> load_stash()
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
            language: socket.assigns[:current_language],
            collab_session: get_in(socket.assigns, [:leaf_collab, :session_id])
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
  document: faces, document_away: faces}` — languages within the current
  version, versions any language, `document` the one this editor has open,
  less `document_away`: those away from the editor (`caret_focus/1`), drawn
  dimmed.
  """
  @spec others(map()) :: map()
  def others(assigns) do
    me = get_in(assigns, [:phoenix_kit_current_user, Access.key(:uuid)])
    users = assigns[:people_users] || %{}
    version = assigns[:current_version]
    language = assigns[:current_language]

    entries = Enum.reject(assigns[:post_editors] || [], &(&1.user_uuid == me))
    same_version = Enum.filter(entries, &(&1.version == version))
    here_entries = Enum.filter(same_version, &same_language?(&1.language, language))
    here = PresenceHelpers.faces(here_entries, users)
    away = away_faces(here, here_entries, caret_focus(assigns))

    %{
      # By language, case-insensitively (a presence may carry `de-de` for
      # `de-DE`), under the first spelling seen; a presence without a
      # language is in none.
      languages:
        same_version
        |> Enum.filter(&is_binary(&1.language))
        |> Enum.group_by(&String.downcase(&1.language))
        |> Map.new(fn {_key, [first | _] = list} ->
          {first.language, PresenceHelpers.faces(list, users)}
        end),
      versions:
        entries
        |> Enum.group_by(& &1.version)
        |> Map.new(fn {v, list} -> {v, PresenceHelpers.faces(list, users)} end),
      document: here -- away,
      document_away: away
    }
  end

  @doc """
  Whether each live-editing session in the room last had the focus,
  `%{session_id => boolean}`: from the carets the room hands out
  (`leaf_collab.people`), and remembered (in `:caret_focus`, kept by the
  editor's render) for a session still editing the post whose caret is
  gone. Leaf drops a kept caret `idle_after` a blur (`Collab.awareness/0`)
  while its person may still be away; without the memory their face came
  back undimmed at that moment. A session that leaves the post is
  forgotten.
  """
  @spec caret_focus(map()) :: %{String.t() => boolean()}
  def caret_focus(assigns) do
    now =
      for %{id: id} = caret <- get_in(assigns, [:leaf_collab, :people]) || [],
          is_binary(id),
          into: %{},
          do: {id, Map.get(caret, :focused, true) != false}

    present = Enum.flat_map(assigns[:post_editors] || [], &Map.get(&1, :collab_sessions, []))

    (assigns[:caret_focus] || %{})
    |> Map.take(present)
    |> Map.merge(now)
  end

  # A face is away when every live-editing session of theirs in this
  # document is known (`caret_focus/1`) and none has the focus. Matched by
  # the room session their presence carries, so two people with one name
  # and colour, or this person's own other tab, are not taken for each
  # other; a session with no caret yet (not clicked into the text, or a
  # tab reading only) counts as here.
  defp away_faces([], _entries, _focus), do: []

  defp away_faces(faces, entries, focus) do
    sessions =
      Enum.group_by(entries, & &1.user_uuid, &Map.get(&1, :collab_sessions, []))

    Enum.filter(faces, fn face ->
      case sessions |> Map.get(face.uuid, []) |> List.flatten() do
        [] -> false
        mine -> Enum.all?(mine, &(Map.get(focus, &1) == false))
      end
    end)
  end

  @doc "Whether two language codes name the same language (case-insensitive)."
  @spec same_language?(term(), term()) :: boolean()
  def same_language?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  def same_language?(_a, _b), do: false

  # The document this editor should be in: an existing row of an existing
  # post, while live editing is on.
  defp wanted_document(socket) do
    assigns = socket.assigns
    post = assigns[:post]
    version = assigns[:current_version]
    language = assigns[:current_language]

    with true <- enabled?(),
         false <- assigns[:collab_unsupported?] == true,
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
        before = screen_text(socket, opts)
        first_load? = Keyword.get(opts, :first_load, false)
        same_scope? = Keyword.get(opts, :same_scope, false)

        socket
        |> leave()
        |> join(wanted)
        |> maybe_adopt_local(before, not first_load? and same_scope?)
    end
  end

  # What the surface shows: the room's text while live; otherwise the
  # editor's buffer as it was before this load replaced it (`:screen`).
  defp screen_text(socket, opts) do
    case socket.assigns[:leaf_collab] do
      %{content: content} when is_binary(content) -> content
      _ -> Keyword.get(opts, :screen) || body(socket)
    end
  end

  # A document that was not live a moment ago (a new post or translation
  # just saved): what is on screen may hold a keystroke or two the save did
  # not. The screen's text wins — but only in a room this join started and
  # nobody has edited (revision 0). A room others are already in (a page
  # that turns live mid-session, somebody faster) is never written over:
  # the screen's text is kept as a copy instead.
  defp maybe_adopt_local(socket, before, true) do
    case socket.assigns[:leaf_collab] do
      %{content: content, revision: revision} when not is_binary(before) or before == content ->
        if socket.assigns[:collab_started_room?] == true,
          do: assign(socket, :collab_local_revision, revision),
          else: socket

      %{room: room} = state ->
        if socket.assigns[:collab_started_room?] == true and Room.snapshot(room).revision == 0,
          do: adopt_local(socket, state, before),
          else: keep_local(socket, before)

      _ ->
        socket
    end
  catch
    :exit, _ -> socket
  end

  defp maybe_adopt_local(socket, _before, false), do: socket

  defp adopt_local(socket, %{room: room, session_id: session} = state, before) do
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
    |> assign(:collab_local_revision, result.revision)
  end

  # When the screen's text cannot be kept, the page does not stay in the
  # room (its text would be replaced there): it edits on its own, with the
  # non-live check, and says so.
  defp keep_local(socket, before) do
    kept =
      with {:ok, {post_uuid, version, language}} <-
             Collab.parse_document_id(socket.assigns.collab_doc) do
        {module, function} = Collab.Store.keeper()
        apply(module, function, [post_uuid, version, language, before, []])
      end

    if kept == :ok do
      load_stash(socket)
    else
      # The surface still shows `before` (a join in the same scope hands it
      # nothing); the editor holds it again too.
      # Unsaved now, and saved (with the non-live check) shortly.
      Process.send_after(self(), :autosave, 500)

      socket
      |> leave()
      |> assign(:collab_unsupported?, true)
      |> assign(:content, before)
      |> assign(:has_pending_changes, true)
      |> Phoenix.LiveView.put_flash(:error, unkept_message())
    end
  end

  defp unkept_room_message,
    do:
      gettext(
        "The shared text could not be kept as a copy, so this page's text was not put over it. Try again in a moment."
      )

  defp unkept_message,
    do:
      gettext(
        "Your text could not be kept as a copy, so it was not replaced by the shared text: this page edits on its own for now."
      )

  defp join(socket, document_id) do
    case Collab.start_room(document_id) do
      {:ok, room, started?} ->
        socket
        |> assign(:collab_started_room?, started?)
        |> do_join(document_id, room, Collab.whereis(document_id))

      {:error, reason} ->
        Logger.warning(
          "[Publishing.Editor] live editing unavailable for #{document_id}: #{inspect(reason)}"
        )

        socket
    end
  end

  defp do_join(socket, document_id, room, pid, retry? \\ true) do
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
        deny: [:html_mode | @always_denied],
        awareness: Collab.awareness(),
        interval: Collab.option(:interval)
      )

    state = socket.assigns.leaf_collab

    # A page that came back joins its first room before it has said what it
    # holds (`leaf_ready`). Told the room's revision now, it would claim that
    # revision for the old text on its screen, and Leaf would adopt the text;
    # it is told once its `ready` is settled (`returned_surface/3`).
    hold? = socket.assigns[:collab_fresh_mount?] == false and not socket.assigns[:collab_joined?]
    unless hold?, do: send_revision(state.revision)

    socket
    |> assign(:collab_joined?, true)
    |> assign(:collab_revision_held?, hold?)
    |> assign(:collab_doc, document_id)
    |> assign(:collab_ready_seen?, false)
    |> assign(:content, state.content)
    |> catch_up(document_id)
  catch
    # The room idled out between `ensure_room/1` and the join: one more try
    # in a fresh room. `join/2` subscribes before it calls the room, so the
    # subscription is undone first. A room that is still there (a slow
    # call) is not joined again under a second session: that would leave
    # the first one behind as a ghost pinning the room open.
    :exit, _reason ->
      Phoenix.PubSub.unsubscribe(Collab.pubsub(), Collab.topic(document_id))

      with true <- retry?,
           false <- is_pid(pid) and Collab.whereis(document_id) == pid,
           {:ok, room} <- Collab.ensure_room(document_id) do
        do_join(socket, document_id, room, Collab.whereis(document_id), false)
      else
        _ -> socket
      end
  end

  # Somebody may have been in the room before this editor: Leaf announces a
  # refused write once, and the room does not say whether its text is
  # written. Both are read from the row — the refusal is recorded there with
  # the recoverable copy, and the text is written when the row holds it.
  defp catch_up(socket, document_id) do
    state = socket.assigns.leaf_collab
    stored = Collab.Store.read(document_id)

    saved_revision =
      case stored do
        {:ok, text} when text == state.content -> state.revision
        _ -> state.revision - 1
      end

    socket
    |> assign(:body_saved_revision, saved_revision)
    |> load_stash()
  end

  @doc "Leaves the room (a switch to a document that is not live)."
  @spec leave(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def leave(socket) do
    left =
      case {socket.assigns[:leaf_collab], socket.assigns[:collab_doc]} do
        {%{} = state, doc} when is_binary(doc) ->
          state
          |> Map.take([:room, :session_id, :pubsub, :topic])
          |> Map.put(:document_id, doc)

        _ ->
          nil
      end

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
    |> assign(:collab_left, left)
    |> assign(:live_stash, [])
    |> assign(:focus_kept, %{})
    |> assign(:collab_local_revision, nil)
    # A check armed on the document left is over with it.
    |> cancel_probe()
  end

  defp send_revision(revision) do
    Phoenix.LiveView.send_update(Leaf, id: @editor_id, action: :revision, revision: revision)
  end

  @doc "Writes the room's body now (Save now, a switch, a preview)."
  @spec flush_body(Phoenix.LiveView.Socket.t()) :: :ok | {:error, term()}
  def flush_body(socket) do
    case socket.assigns[:collab_doc] do
      nil ->
        :ok

      document_id ->
        document_id |> Collab.flush() |> tell_store_apart(document_id)
    end
  end

  # The room answers `{:error, :store}` both for a body it could not write
  # and for one it wrote while a kept copy is still unwritten: told apart by
  # whether the row now holds the room's text.
  defp tell_store_apart({:error, :store}, document_id) do
    if body_written?(document_id), do: {:error, :copy_pending}, else: {:error, :store}
  end

  defp tell_store_apart(result, _document_id), do: result

  defp body_written?(document_id) do
    Collab.Store.read(document_id) == {:ok, Room.snapshot(Collab.room(document_id)).document}
  catch
    :exit, _reason -> false
  end

  @doc """
  Notes the body revision the room just wrote. This editor's next edit is
  the first of a new write, and records who edited the post again
  (`Posts.record_live_body_edit/4`).
  """
  @spec body_saved(Phoenix.LiveView.Socket.t(), String.t(), integer()) ::
          Phoenix.LiveView.Socket.t()
  def body_saved(socket, document_id, revision) do
    contributed = socket.assigns[:body_contributed] || MapSet.new()
    socket = assign(socket, :body_contributed, MapSet.delete(contributed, document_id))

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

  defp attribute(socket, document_id) do
    case Collab.parse_document_id(document_id) do
      {:ok, {post_uuid, version, language}} ->
        logged = socket.assigns[:body_logged] || %{}
        now = System.monotonic_time(:millisecond)
        log? = now - Map.get(logged, document_id, now - @log_every_ms) >= @log_every_ms

        Posts.record_live_body_edit(
          post_uuid,
          version,
          language,
          Shared.actor_uuid_from_socket(socket),
          log_activity: log?
        )

        assign(
          socket,
          :body_logged,
          if(log?, do: Map.put(logged, document_id, now), else: logged)
        )

      _ ->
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
  @language_fields ~w(title url_slug og_title og_description og_image_uuid
                      featured_image_override_uuid)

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

  @doc """
  Re-reads the post after a change made outside the form (a status change
  through `Editor.Status`): every field this editor has not changed takes
  its stored value, as for a colleague's save.
  """
  @spec refresh_stored(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_stored(socket) do
    if post_uuid(socket), do: reload_fields(socket, [], nil), else: socket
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
        take_fresh_fields(socket, %{fresh | group: assigns.group_slug}, fields, by)

      {:error, _} ->
        socket
    end
  end

  defp take_fresh_fields(socket, fresh, fields, by) do
    assigns = socket.assigns
    post = assigns.post
    old_base = Forms.stored_form(post)
    new_base = Forms.post_form(fresh)
    form = assigns.form
    focused = assigns[:focused_field]
    changed = Forms.changed_fields(post, form)
    kept = Enum.uniq(if(is_binary(focused), do: [focused | changed], else: changed))

    merged = Map.merge(form, Map.drop(new_base, kept))
    moved = Enum.filter(kept, &(Map.get(new_base, &1) != Map.get(old_base, &1)))

    socket
    |> assign(:post, keep_body(fresh, post))
    # A colleague's saved title renames the header and the tab.
    |> Editor.assign_page_trail(fresh)
    |> assign(:db_post_slug, fresh[:slug])
    # A colleague's slug rename moves the public link too.
    |> assign(
      :public_url,
      Helpers.build_public_url(fresh, fresh[:language] || assigns[:current_language])
    )
    |> Forms.assign_form_with_tracking(merged)
    |> assign(:available_languages, fresh.available_languages)
    |> assign(:version_statuses, fresh[:version_statuses] || assigns[:version_statuses])
    |> assign(:saved_status, Map.get(fresh.metadata, :status, assigns[:saved_status]))
    |> assign(:field_hints, moved_hints(assigns[:field_hints] || %{}, moved, fields, by))
    |> assign(:focus_kept, focus_kept(assigns, focused, changed, moved))
    |> then(&assign(&1, :has_pending_changes, pending?(&1, merged)))
  end

  # A field only focused (nothing typed) that somebody else changed: the
  # value it shows is remembered for `blur/2`.
  defp focus_kept(assigns, focused, changed, moved) do
    kept = assigns[:focus_kept] || %{}

    if is_binary(focused) and focused not in changed and focused in moved,
      do: Map.put_new(kept, focused, Map.get(assigns.form, focused)),
      else: kept
  end

  # A hint on every kept field whose stored value moved: named after the
  # saver when the notice announced it, else "someone".
  defp moved_hints(hints, moved, fields, by) do
    Enum.reduce(moved, hints, fn field, acc ->
      who = if field in fields, do: by, else: nil
      Map.put(acc, field, who || gettext("someone"))
    end)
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
      if Map.get(s.assigns.form, field) == Map.get(Forms.stored_form(s.assigns.post), field),
        do: assign(s, :field_hints, Map.delete(s.assigns[:field_hints] || %{}, field)),
        else: s
    end)
  end

  defp take_stored_unless_typed(socket, field, shown) do
    form = socket.assigns.form

    if Map.get(form, field) == shown do
      merged = Map.put(form, field, Map.get(Forms.stored_form(socket.assigns.post), field))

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
