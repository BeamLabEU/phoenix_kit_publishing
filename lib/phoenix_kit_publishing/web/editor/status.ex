defmodule PhoenixKit.Modules.Publishing.Web.Editor.Status do
  @moduledoc """
  The editor's status row and its dialogs: what the version is (a filled
  pill above the title, in the module's status colours), what can be done
  with it (the pill's menu, and Publish… beside a draft), and the dialog
  each action opens.

  Nothing is saved by opening the menu or a dialog, nor by Cancel. Confirming
  saves at once: the form's pending changes and the status through the
  editor's own save (`Persistence.perform_save/1`, which publishes through
  `Versions.publish_version/4`), or, for what a plain save may not do (take
  the live version down), `Versions.unpublish_post/3` after that save.

  Scheduling (timestamp-mode groups): a version scheduled while no other
  version of the post is public moves the post's date and time and is
  published, as before — the post is held back until then on every read. A
  version scheduled while another one is public waits in its own data
  (`ScheduledRelease`) and replaces the live one at its time, so the post
  never leaves the public site in between.

  A dialog remembers the post's state when it opened (`fingerprint/2`). A
  colleague's change to it (a status or date saved, a version published)
  disables the confirm button with a note; confirming checks the stored
  state again, so a change nobody announced is caught too. The server's
  state wins.

  The template stays change-tracked (`Web.Editor`): the row reads one
  render assign, `@status_view` (`view/1`), and the dialog `@status_dialog`.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitPublishing.Gettext

  import PhoenixKitWeb.Components.Core.Modal, only: [modal: 1]
  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]
  import PhoenixKitWeb.Components.Core.PopoverPanel

  import PhoenixKit.Modules.Publishing.Web.Components.SiteDatetimeInput,
    only: [site_datetime_input: 1]

  alias Phoenix.LiveView.JS
  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Errors
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.ScheduledRelease
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.SiteSettings
  alias PhoenixKit.Modules.Publishing.Web.Editor.Collaborative
  alias PhoenixKit.Modules.Publishing.Web.Editor.Forms
  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers
  alias PhoenixKit.Modules.Publishing.Web.Editor.Persistence

  @menu_id "status-menu"

  @typedoc "What the status row shows."
  @type view :: %{
          state: :draft | :scheduled | :published | :archived,
          pending?: boolean(),
          at: String.t() | nil,
          at_text: String.t() | nil,
          since_text: String.t() | nil,
          version: pos_integer() | nil,
          timestamp?: boolean(),
          new?: boolean()
        }

  # ============================================================================
  # The row
  # ============================================================================

  @doc """
  The status row's view of the editor's assigns: the version's state, the
  scheduled time (site clock) and the date it went live.
  """
  @spec view(map()) :: view()
  def view(assigns) do
    post = assigns[:post] || %{}
    version = assigns[:current_version]
    status = (assigns[:form] || %{})["status"] || Constants.status_draft()
    timestamp? = assigns[:group_mode] == "timestamp"
    pending = Map.get(post[:version_schedules] || %{}, version)

    {state, pending?, at} = state_of(status, timestamp?, post, pending)

    %{
      state: state,
      pending?: pending?,
      at: at,
      at_text: stamp_text(at),
      since_text: since_text(state, post, timestamp?),
      version: version,
      timestamp?: timestamp?,
      new?: assigns[:is_new_post] == true
    }
  end

  defp state_of(status, timestamp?, post, pending) do
    cond do
      Constants.published?(status) and timestamp? and post_ahead?(post) ->
        {:scheduled, false, post_stamp(post)}

      Constants.published?(status) ->
        {:published, false, nil}

      status == Constants.status_archived() ->
        {:archived, false, nil}

      is_binary(pending) ->
        {:scheduled, true, pending}

      true ->
        {:draft, false, nil}
    end
  end

  defp post_ahead?(%{date: %Date{}} = post),
    do: Constants.scheduled_ahead?(%{mode: :timestamp, date: post.date, time: post[:time]})

  defp post_ahead?(_post), do: false

  defp post_stamp(%{date: %Date{} = date} = post) do
    time = post[:time] || ~T[00:00:00]
    Date.to_iso8601(date) <> "T" <> Calendar.strftime(time, "%H:%M")
  end

  defp post_stamp(_post), do: nil

  # A timestamp post shows its date and time (the site's clock); a slug post
  # the version's publication date as the editor stores it (wall clock).
  defp since_text(:published, %{date: %Date{} = date}, true), do: SiteSettings.format_date(date)
  defp since_text(:published, post, _timestamp?), do: displayed_date(post)
  defp since_text(_state, _post, _timestamp?), do: nil

  defp displayed_date(post) do
    case get_in(post, [:metadata, :published_at]) do
      value when is_binary(value) and value != "" ->
        case wall_naive(value) do
          %NaiveDateTime{} = naive -> SiteSettings.format_date(NaiveDateTime.to_date(naive))
          nil -> nil
        end

      _ ->
        nil
    end
  end

  @doc "A wall-clock stamp (`\"YYYY-MM-DDTHH:MM\"`) in the site's date and time format."
  @spec stamp_text(String.t() | nil) :: String.t() | nil
  def stamp_text(stamp) when is_binary(stamp) do
    # A date and a time apart: core shifts a NaiveDateTime as if it were a
    # UTC instant, and the stamp is the site's clock already.
    case wall_naive(stamp) do
      %NaiveDateTime{} = naive ->
        SiteSettings.format_date(NaiveDateTime.to_date(naive)) <>
          " " <> SiteSettings.format_time(NaiveDateTime.to_time(naive))

      nil ->
        nil
    end
  end

  def stamp_text(_stamp), do: nil

  # A wall-clock stamp as it is; an instant (the stored publication date)
  # on the site's clock.
  defp wall_naive(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} ->
        dt |> Constants.to_site_wall() |> DateTime.to_naive()

      _ ->
        value = if byte_size(value) == 16, do: value <> ":00", else: value

        case NaiveDateTime.from_iso8601(value) do
          {:ok, naive} -> naive
          _ -> nil
        end
    end
  end

  @doc """
  The site's time zone as people read it: the IANA id (`Europe/Tallinn`),
  or `UTC±N` for a legacy offset setting.
  """
  @spec time_zone_label() :: String.t()
  def time_zone_label do
    case Constants.site_tz() do
      tz when tz in ["0", "", "UTC", "Etc/UTC"] ->
        "UTC"

      tz ->
        offset_label(tz, Float.parse(tz))
    end
  end

  defp offset_label(_tz, {offset, ""}),
    do: "UTC" <> if(offset >= 0, do: "+", else: "") <> offset_text(offset)

  defp offset_label(tz, _parsed), do: tz

  defp offset_text(offset) do
    if offset == trunc(offset),
      do: Integer.to_string(trunc(offset)),
      else: :erlang.float_to_binary(offset, decimals: 1)
  end

  @doc """
  The actions the menu offers in a state. An older version keeps the old
  select's restriction: it can only be published over the live one or
  archived.
  """
  @spec menu_actions(view(), boolean()) :: [atom()]
  def menu_actions(_view, true = _older_version), do: [:publish, :archive]

  def menu_actions(%{state: :draft, timestamp?: timestamp?}, _older),
    do: if(timestamp?, do: [:publish, :schedule, :archive], else: [:publish, :archive])

  def menu_actions(%{state: :scheduled}, _older),
    do: [:publish_now, :reschedule, :cancel_schedule, :archive]

  def menu_actions(%{state: :published}, _older), do: [:unpublish, :archive]
  def menu_actions(%{state: :archived}, _older), do: [:publish, :to_draft]

  defp action_label(:publish), do: gettext("Publish…")
  defp action_label(:schedule), do: gettext("Schedule…")
  defp action_label(:archive), do: gettext("Archive…")
  defp action_label(:publish_now), do: gettext("Publish now…")
  defp action_label(:reschedule), do: gettext("Reschedule…")
  defp action_label(:cancel_schedule), do: gettext("Cancel schedule (back to draft)…")
  defp action_label(:unpublish), do: gettext("Unpublish to draft…")
  defp action_label(:to_draft), do: gettext("Move to draft")

  defp action_icon(action) when action in [:publish, :publish_now], do: "hero-rocket-launch"
  defp action_icon(action) when action in [:schedule, :reschedule], do: "hero-clock"
  defp action_icon(:archive), do: "hero-archive-box"
  defp action_icon(:cancel_schedule), do: "hero-x-circle"
  defp action_icon(:unpublish), do: "hero-arrow-uturn-down"
  defp action_icon(:to_draft), do: "hero-pencil-square"

  defp destructive?(action), do: action in [:archive, :unpublish, :cancel_schedule]

  @doc """
  The row above the title: the status pill with its menu and, for a draft
  or a scheduled version, Publish… beside it.
  """
  attr :view, :map, required: true
  attr :disabled, :boolean, default: false
  attr :older_version, :boolean, default: false

  def status_row(assigns) do
    assigns = assign(assigns, :menu_id, @menu_id)

    ~H"""
    <div class="flex items-center gap-2 min-w-0" id="editor-status-row" data-status={@view.state}>
      <div class="relative min-w-0">
        <button
          type="button"
          id="status-pill"
          class={[
            "btn btn-sm rounded-full gap-1.5 max-w-full min-w-0 shadow-none font-semibold",
            pill_class(@view.state)
          ]}
          aria-haspopup="menu"
          aria-controls={@menu_id}
          title={pill_text(@view)}
          disabled={@disabled}
          phx-click={toggle_popover(@menu_id)}
        >
          <span class="size-2 rounded-full bg-current shrink-0" aria-hidden="true"></span>
          <span class="truncate">{pill_text(@view)}</span>
          <.icon name="hero-chevron-down" class="w-3.5 h-3.5 shrink-0" />
        </button>
        <.popover_panel id={@menu_id} align="start" width_class="sm:w-72">
          <ul class="menu w-full p-2" role="menu" id="status-menu-items">
            <li :for={action <- menu_actions(@view, @older_version)} role="none">
              <button
                type="button"
                role="menuitem"
                data-status-action={action}
                class={destructive?(action) && "text-error"}
                phx-click={
                  @menu_id
                  |> hide_popover()
                  |> JS.push("status_action", value: %{action: action})
                }
              >
                <.icon name={action_icon(action)} class="w-4 h-4" />
                {action_label(action)}
              </button>
            </li>
          </ul>
        </.popover_panel>
      </div>
      <button
        :if={@view.state in [:draft, :scheduled]}
        type="button"
        id="status-publish-button"
        class="btn btn-sm btn-primary shadow-none gap-1 ms-auto sm:ms-0 shrink-0"
        disabled={@disabled}
        phx-click="status_action"
        phx-value-action={if @view.state == :scheduled, do: "publish_now", else: "publish"}
      >
        <.icon name="hero-rocket-launch" class="w-4 h-4" />
        {if @view.state == :scheduled, do: gettext("Publish now…"), else: gettext("Publish…")}
      </button>
    </div>
    """
  end

  # The module's status colours (`post_show.ex`): published success, draft
  # warning, archived neutral, scheduled info.
  defp pill_class(:draft), do: "btn-warning"
  defp pill_class(:scheduled), do: "btn-info"
  defp pill_class(:published), do: "btn-success"
  defp pill_class(:archived), do: "btn-neutral"

  @doc false
  @spec pill_text(view()) :: String.t()
  def pill_text(%{state: :draft}), do: gettext("Draft")
  def pill_text(%{state: :archived}), do: gettext("Archived")

  def pill_text(%{state: :scheduled, at_text: at}) when is_binary(at),
    do: gettext("Scheduled for %{time}", time: at)

  def pill_text(%{state: :scheduled}), do: gettext("Scheduled")

  def pill_text(%{state: :published, since_text: since}) when is_binary(since),
    do: gettext("Published · live since %{date}", date: since)

  def pill_text(%{state: :published}), do: gettext("Published")

  # ============================================================================
  # The dialog
  # ============================================================================

  @form_actions [:publish, :publish_now, :schedule, :reschedule]
  @actions [:publish, :publish_now, :schedule, :reschedule, :cancel_schedule, :unpublish] ++
             [:archive, :to_draft]

  @doc "Parses a menu action from an event's value; nil when unknown."
  @spec parse_action(term()) :: atom() | nil
  def parse_action(value) when is_binary(value),
    do: Enum.find(@actions, &(Atom.to_string(&1) == value))

  def parse_action(_value), do: nil

  @doc """
  Opens the dialog of `action`. Reads the post's stored state (two queries)
  to remember it; saves nothing.
  """
  @spec open(Phoenix.LiveView.Socket.t(), atom()) :: Phoenix.LiveView.Socket.t()
  def open(socket, action) do
    view = view(socket.assigns)
    older? = socket.assigns[:viewing_older_version] == true

    if action in menu_actions(view, older?) or (action == :publish_now and view.state == :draft) do
      assign(socket, :status_dialog, new_dialog(socket, action, view))
    else
      socket
    end
  end

  defp new_dialog(socket, action, view) do
    assigns = socket.assigns
    timestamp? = view.timestamp?

    when_value = if action in [:schedule, :reschedule], do: "schedule", else: "now"

    %{
      action: action,
      version: view.version,
      state: view.state,
      pending?: view.pending?,
      timestamp?: timestamp?,
      when: when_value,
      at: view.at || default_schedule_stamp(),
      display_at: display_at(assigns),
      error: nil,
      stale: nil,
      fingerprint: fingerprint(assigns),
      live_version: live_version(assigns),
      live_url: live_url(assigns),
      languages: dialog_languages(assigns),
      featured_image?: (assigns[:form] || %{})["featured_image_uuid"] not in [nil, ""],
      primary_title?: primary_title?(assigns),
      time_zone: time_zone_label()
    }
  end

  # Tomorrow at 09:00 on the site's clock: a time ahead of now, which the
  # writer edits.
  defp default_schedule_stamp do
    today =
      DateTime.utc_now()
      |> Constants.to_site_wall()
      |> DateTime.to_date()

    Date.to_iso8601(Date.add(today, 1)) <> "T09:00"
  end

  defp display_at(assigns) do
    case (assigns[:form] || %{})["published_at"] do
      value when is_binary(value) and value != "" -> Forms.datetime_local_value(value)
      _ -> ""
    end
  end

  # The version that is live now, when it is another one.
  defp live_version(assigns) do
    current = assigns[:current_version]

    Enum.find_value(assigns[:version_statuses] || %{}, fn {number, status} ->
      if Constants.published?(status) and number != current, do: number
    end)
  end

  # The editor of the live version, for the dialog's "View vN".
  defp live_url(assigns) do
    with number when is_integer(number) <- live_version(assigns),
         %{uuid: uuid} = post when is_binary(uuid) <- assigns[:post] do
      Helpers.build_edit_url(assigns[:group_slug], post, version: number)
    else
      _ -> nil
    end
  end

  defp dialog_languages(assigns) do
    if length(assigns[:all_enabled_languages] || []) > 1 do
      ((assigns[:post] || %{})[:available_languages] || [])
      |> Enum.map(&String.upcase/1)
    else
      []
    end
  end

  defp primary_title?(assigns) do
    post = assigns[:post] || %{}
    primary = LanguageHelpers.get_primary_language()

    title =
      if assigns[:current_language] == primary,
        do: (assigns[:form] || %{})["title"],
        else: Map.get(post[:language_titles] || %{}, primary)

    is_binary(title) and String.trim(title) != ""
  end

  @doc "The post's stored state the dialog was opened on."
  @spec fingerprint(map()) :: term()
  def fingerprint(assigns) do
    with %{uuid: uuid} when is_binary(uuid) <- assigns[:post],
         %{} = post <- DBStorage.get_post_by_uuid(uuid),
         %{} = version <- DBStorage.get_version(uuid, assigns[:current_version] || 1) do
      {post.active_version_uuid, post.post_date, post.post_time, version.status,
       ScheduledRelease.scheduled_at(version)}
    else
      _ -> nil
    end
  end

  @doc "Closes the dialog. Saves nothing."
  @spec close(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def close(socket), do: assign(socket, :status_dialog, nil)

  @doc "The dialog's own inputs changed (when, the time)."
  @spec change(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def change(%{assigns: %{status_dialog: %{} = dialog}} = socket, params) do
    dialog =
      dialog
      |> put_param(params, "when", ["now", "schedule"])
      |> put_param(params, "at", :any)
      |> put_param(params, "display_at", :any)
      |> Map.put(:error, nil)

    dialog = if dialog.timestamp?, do: dialog, else: %{dialog | when: "now"}
    assign(socket, :status_dialog, dialog)
  end

  def change(socket, _params), do: socket

  defp put_param(dialog, params, key, allowed) do
    with {:ok, value} when is_binary(value) <- Map.fetch(params, key),
         true <- allowed == :any or value in allowed do
      Map.put(dialog, String.to_existing_atom(key), String.trim(value))
    else
      _ -> dialog
    end
  end

  @doc """
  Somebody else changed the post while a dialog is open: the confirm button
  is disabled with a note naming them when known.
  """
  @spec mark_stale(Phoenix.LiveView.Socket.t(), String.t() | nil) :: Phoenix.LiveView.Socket.t()
  def mark_stale(%{assigns: %{status_dialog: %{} = dialog}} = socket, by) do
    if fingerprint(socket.assigns) == dialog.fingerprint do
      socket
    else
      assign(socket, :status_dialog, %{dialog | stale: stale_message(by)})
    end
  end

  def mark_stale(socket, _by), do: socket

  defp stale_message(by) when is_binary(by) and by != "",
    do:
      gettext("%{name} changed this post's status meanwhile. Close this and review it.",
        name: by
      )

  defp stale_message(_by),
    do: gettext("The status changed meanwhile. Close this and review it.")

  @doc """
  Checks a confirm before the editor flushes Leaf and applies it: the
  stored state is still the one the dialog opened on, and a schedule names
  a time ahead. `{:ok, socket}` or `{:error, socket}` with the reason on the
  dialog.
  """
  @spec precheck(Phoenix.LiveView.Socket.t()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | {:error, Phoenix.LiveView.Socket.t()}
  def precheck(%{assigns: %{status_dialog: %{} = dialog}} = socket) do
    cond do
      dialog.stale ->
        {:error, socket}

      fingerprint(socket.assigns) != dialog.fingerprint ->
        {:error, assign(socket, :status_dialog, %{dialog | stale: stale_message(nil)})}

      schedules?(dialog) ->
        case schedule_stamp(dialog.at) do
          {:ok, _stamp} -> {:ok, socket}
          {:error, reason} -> {:error, error(socket, reason)}
        end

      true ->
        {:ok, socket}
    end
  end

  def precheck(socket), do: {:error, socket}

  defp schedules?(dialog), do: dialog.action in @form_actions and dialog.when == "schedule"

  defp schedule_stamp(value) when is_binary(value) do
    stamp = String.slice(value, 0, 16)

    case ScheduledRelease.instant(stamp) do
      %DateTime{} = at ->
        if DateTime.compare(at, DateTime.utc_now()) == :gt,
          do: {:ok, stamp},
          else: {:error, :schedule_in_past}

      nil ->
        {:error, :invalid_published_at}
    end
  end

  defp schedule_stamp(_value), do: {:error, :invalid_published_at}

  defp error(socket, reason),
    do: update(socket, :status_dialog, &%{&1 | error: Errors.message(reason)})

  @doc """
  Applies the confirmed action (after Leaf's buffer has been flushed):
  saves, changes the status, closes the dialog and says what happened.
  """
  @spec apply_action(Phoenix.LiveView.Socket.t()) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def apply_action(%{assigns: %{status_dialog: %{} = dialog}} = socket) do
    case ensure_created(socket) do
      {:ok, socket} -> run(socket, dialog)
      {:error, socket} -> {:noreply, socket}
    end
  end

  def apply_action(socket), do: {:noreply, socket}

  # A post not saved yet is created first (its first save), then the
  # status follows as a second step.
  defp ensure_created(%{assigns: %{is_new_post: true}} = socket) do
    {:noreply, socket} = Persistence.perform_save(socket)

    if socket.assigns[:is_new_post],
      do: {:error, close(socket)},
      else: {:ok, socket}
  end

  defp ensure_created(socket), do: {:ok, socket}

  defp run(socket, %{action: action} = dialog) when action in @form_actions do
    if dialog.when == "schedule" and dialog.timestamp?,
      do: schedule(socket, dialog),
      else: publish_now(socket, dialog)
  end

  defp run(socket, %{action: :to_draft} = dialog),
    do: save_status(socket, dialog, Constants.status_draft(), %{})

  defp run(socket, %{action: :cancel_schedule} = dialog) do
    if dialog.pending? do
      socket = save_pending(socket)

      result =
        ScheduledRelease.cancel(group(socket), post_uuid(socket), dialog.version, opts(socket))

      finish(socket, dialog, result)
    else
      take_down(socket, dialog, Constants.status_draft())
    end
  end

  defp run(socket, %{action: :unpublish} = dialog),
    do: take_down(socket, dialog, Constants.status_draft())

  defp run(socket, %{action: :archive} = dialog) do
    if live?(socket, dialog) do
      take_down(socket, dialog, Constants.status_archived())
    else
      _ = ScheduledRelease.cancel(group(socket), post_uuid(socket), dialog.version, opts(socket))
      save_status(socket, dialog, Constants.status_archived(), %{})
    end
  end

  defp live?(socket, dialog) do
    case DBStorage.get_post_by_uuid(post_uuid(socket)) do
      %{active_version_uuid: active} when is_binary(active) ->
        match?(%{uuid: ^active}, DBStorage.get_version(post_uuid(socket), dialog.version))

      _ ->
        false
    end
  end

  # Publish now. A timestamp post dated ahead (scheduled) is moved to now so
  # it is public at once; a slug post takes the displayed date from the
  # dialog when one is set.
  defp publish_now(socket, dialog) do
    extra =
      cond do
        dialog.timestamp? and dialog.state == :scheduled and not dialog.pending? ->
          %{"published_at" => now_stamp()}

        not dialog.timestamp? and dialog.display_at not in [nil, ""] ->
          %{"published_at" => String.slice(dialog.display_at, 0, 16)}

        true ->
          %{}
      end

    case slot_free(socket, dialog, extra["published_at"]) do
      :ok -> save_status(socket, dialog, Constants.status_published(), extra)
      {:error, reason} -> {:noreply, error(socket, reason)}
    end
  end

  defp schedule(socket, dialog) do
    {:ok, stamp} = schedule_stamp(dialog.at)

    if other_version_public?(socket, dialog) do
      # v3 stays live until v4's time: the version waits in its own data.
      socket = save_pending(socket)

      result =
        ScheduledRelease.schedule(
          group(socket),
          post_uuid(socket),
          dialog.version,
          stamp,
          opts(socket)
        )

      finish(socket, Map.put(dialog, :stamp, stamp), result)
    else
      published_at = stamp

      case slot_free(socket, dialog, published_at) do
        :ok ->
          save_status(socket, Map.put(dialog, :stamp, stamp), Constants.status_published(), %{
            "published_at" => published_at
          })

        {:error, reason} ->
          {:noreply, error(socket, reason)}
      end
    end
  end

  # Another version is live and readers can see it now.
  defp other_version_public?(socket, dialog) do
    uuid = post_uuid(socket)

    with %{active_version_uuid: active} = post when is_binary(active) <-
           DBStorage.get_post_by_uuid(uuid),
         %{uuid: version_uuid} <- DBStorage.get_version(uuid, dialog.version) do
      active != version_uuid and
        not Constants.scheduled_ahead?(%{
          mode: post.mode,
          date: post.post_date,
          time: post.post_time
        })
    else
      _ -> false
    end
  end

  # A timestamp post's date and time are its address: a minute another post
  # of the group holds is refused before the save would hit the index.
  defp slot_free(_socket, %{timestamp?: false}, _published_at), do: :ok
  defp slot_free(_socket, _dialog, nil), do: :ok

  defp slot_free(socket, _dialog, published_at) do
    # A wall-clock stamp of the site, as the post's address is.
    {:ok, dt} = NaiveDateTime.from_iso8601(String.slice(published_at, 0, 16) <> ":00")
    date = NaiveDateTime.to_date(dt)
    time = %Time{hour: dt.hour, minute: dt.minute, second: 0, microsecond: {0, 0}}

    case DBStorage.get_post_by_uuid(post_uuid(socket)) do
      %{post_date: ^date, post_time: ^time} ->
        :ok

      _ ->
        if DBStorage.timestamp_slot_taken?(group(socket), date, time),
          do: {:error, :slot_taken},
          else: :ok
    end
  end

  defp now_stamp do
    DateTime.utc_now()
    |> Constants.to_site_wall()
    |> DateTime.to_naive()
    |> NaiveDateTime.to_iso8601()
    |> String.slice(0, 16)
  end

  # The status (and date) go through the editor's save, with the form's
  # other pending changes.
  defp save_status(socket, dialog, status, extra) do
    form =
      socket.assigns.form
      |> Map.put("status", status)
      |> Map.merge(extra)
      |> Forms.normalize_form()

    {:noreply, saved} =
      socket
      |> Forms.assign_form_with_tracking(form)
      |> Phoenix.Component.assign(:is_autosaving, false)
      |> Persistence.perform_save()

    finish(saved, dialog, saved_result(saved, status))
  end

  defp saved_result(socket, status) do
    if socket.assigns.form["status"] == status and
         socket.assigns[:saved_status] == status and not socket.assigns.has_pending_changes,
       do: :ok,
       else: {:error, :not_saved}
  end

  # The form's other changes first (the action itself is not a form field).
  defp save_pending(%{assigns: %{has_pending_changes: true}} = socket) do
    {:noreply, socket} =
      socket
      |> Phoenix.Component.assign(:is_autosaving, true)
      |> Persistence.perform_save()

    Phoenix.Component.assign(socket, :is_autosaving, false)
  end

  defp save_pending(socket), do: socket

  defp take_down(socket, dialog, target_status) do
    socket = save_pending(socket)

    result =
      Publishing.unpublish_post(group(socket), post_uuid(socket),
        target_status: target_status,
        actor_uuid: Shared.actor_uuid_from_socket(socket),
        source_id: user_uuid(socket)
      )

    finish(socket, Map.put(dialog, :target, target_status), result)
  end

  defp finish(socket, dialog, :ok) do
    socket =
      socket
      |> Collaborative.refresh_stored()
      |> tap(&Collaborative.broadcast_fields_saved(&1, ["status"]))
      |> close()
      |> Phoenix.LiveView.clear_flash(:info)

    {:noreply, Phoenix.LiveView.put_flash(socket, :info, done_message(dialog))}
  end

  defp finish(socket, _dialog, {:error, :not_saved}) do
    # The save said why (a flash, the slug modal); the dialog steps aside.
    {:noreply, close(socket)}
  end

  defp finish(socket, _dialog, {:error, reason}) do
    {:noreply, error(Collaborative.refresh_stored(socket), reason)}
  end

  defp done_message(%{action: action} = dialog) when action in @form_actions do
    cond do
      dialog.when == "schedule" and dialog.timestamp? ->
        at = stamp_text(dialog[:stamp])

        if dialog.live_version,
          do:
            gettext("v%{version} is scheduled for %{time}. v%{live} stays live until then.",
              version: dialog.version,
              time: at,
              live: dialog.live_version
            ),
          else:
            gettext("v%{version} is scheduled for %{time}.", version: dialog.version, time: at)

      dialog.live_version ->
        gettext("v%{version} is live. v%{live} archived.",
          version: dialog.version,
          live: dialog.live_version
        )

      true ->
        gettext("v%{version} is live.", version: dialog.version)
    end
  end

  defp done_message(%{action: :unpublish} = dialog),
    do: gettext("v%{version} is no longer public. It is a draft now.", version: dialog.version)

  defp done_message(%{action: :archive} = dialog),
    do: gettext("v%{version} is archived.", version: dialog.version)

  defp done_message(%{action: :cancel_schedule} = dialog),
    do: gettext("The schedule is cancelled. v%{version} is a draft.", version: dialog.version)

  defp done_message(%{action: :to_draft} = dialog),
    do: gettext("v%{version} is a draft now.", version: dialog.version)

  defp group(socket), do: socket.assigns.group_slug
  defp post_uuid(socket), do: socket.assigns.post[:uuid]

  defp user_uuid(socket) do
    case socket.assigns[:phoenix_kit_current_user] do
      %{uuid: uuid} -> uuid
      _ -> nil
    end
  end

  defp opts(socket), do: [actor_uuid: Shared.actor_uuid_from_socket(socket)]

  # ============================================================================
  # Dialog markup
  # ============================================================================

  @doc """
  The dialog of the open action (`@status_dialog`), nothing while closed.
  Cancel on the left, the action on the right (core's "Buttons and
  confirmations"); a destructive action's button is red and names it.
  """
  attr :dialog, :map, default: nil

  def status_dialog(%{dialog: nil} = assigns), do: ~H""

  def status_dialog(%{dialog: %{action: action}} = assigns) when action in @form_actions do
    ~H"""
    <.modal id="status-dialog" show on_close="status_dialog_cancel" max_width="lg">
      <:title>
        <.icon name="hero-rocket-launch" class="w-5 h-5 text-primary" />
        {dialog_title(@dialog)}
      </:title>
      <form
        id="status-dialog-form"
        phx-change="status_dialog_change"
        phx-submit="status_dialog_confirm"
        class="space-y-4"
      >
        <fieldset :if={@dialog.action == :publish and @dialog.timestamp?} class="space-y-2">
          <legend class="text-sm font-semibold mb-1">{gettext("When")}</legend>
          <label class="flex items-center gap-2 cursor-pointer">
            <input
              type="radio"
              name="when"
              value="now"
              class="radio radio-primary radio-sm"
              checked={@dialog.when == "now"}
            />
            <span class="text-sm">{gettext("Publish now")}</span>
          </label>
          <label class="flex items-center gap-2 cursor-pointer">
            <input
              type="radio"
              name="when"
              value="schedule"
              class="radio radio-primary radio-sm"
              checked={@dialog.when == "schedule"}
            />
            <span class="text-sm">{gettext("Schedule for…")}</span>
          </label>
        </fieldset>

        <div :if={@dialog.timestamp? and @dialog.when == "schedule"}>
          <label for="status-dialog-at" class="block text-sm font-medium mb-1">
            {gettext("Date and time (%{zone})", zone: @dialog.time_zone)}
          </label>
          <.site_datetime_input
            id="status-dialog-at"
            name="at"
            value={@dialog.at}
            label={gettext("Date and time")}
            required
          />
        </div>

        <div :if={not @dialog.timestamp?}>
          <label for="status-dialog-display-at" class="block text-sm font-medium mb-1">
            {gettext("Displayed publication date (%{zone})", zone: @dialog.time_zone)}
          </label>
          <.site_datetime_input
            id="status-dialog-display-at"
            name="display_at"
            value={@dialog.display_at}
            label={gettext("Displayed publication date")}
          />
          <p class="mt-1 text-xs text-base-content/60">
            {gettext(
              "Shown on the post. Leave empty to use the moment it is published. Posts of this group are not scheduled."
            )}
          </p>
        </div>

        <ul class="space-y-1.5" id="status-dialog-checks">
          <li
            :if={@dialog.live_version && schedules_dialog?(@dialog)}
            class="flex items-start gap-2 text-sm"
          >
            <.icon name="hero-information-circle" class="w-4 h-4 mt-0.5 shrink-0 text-info" />
            <span>
              {gettext(
                "v%{live} stays live until then; at that time v%{version} replaces it and v%{live} is archived.",
                live: @dialog.live_version,
                version: @dialog.version
              )}
            </span>
          </li>
          <li
            :if={@dialog.live_version && not schedules_dialog?(@dialog)}
            class="flex items-start gap-2 text-sm"
            data-check="archives-live"
          >
            <.icon name="hero-exclamation-triangle" class="w-4 h-4 mt-0.5 shrink-0 text-warning" />
            <span>
              {gettext("Publishing v%{version} will archive live v%{live}.",
                version: @dialog.version,
                live: @dialog.live_version
              )}
              <a
                :if={@dialog.live_url}
                href={@dialog.live_url}
                target="_blank"
                class="link link-primary whitespace-nowrap"
              >
                {gettext("View v%{live}", live: @dialog.live_version)}
              </a>
            </span>
          </li>
          <li :if={@dialog.languages != []} class="flex items-start gap-2 text-sm">
            <.icon name="hero-language" class="w-4 h-4 mt-0.5 shrink-0 text-base-content/60" />
            <span class="[overflow-wrap:anywhere]">
              {gettext("Applies to all languages of v%{version} (%{languages}).",
                version: @dialog.version,
                languages: Enum.join(@dialog.languages, ", ")
              )}
            </span>
          </li>
          <li :if={not @dialog.featured_image?} class="flex items-start gap-2 text-sm">
            <.icon name="hero-photo" class="w-4 h-4 mt-0.5 shrink-0 text-warning" />
            <span>{gettext("No featured image.")}</span>
          </li>
          <li :if={not @dialog.primary_title?} class="flex items-start gap-2 text-sm">
            <.icon name="hero-exclamation-triangle" class="w-4 h-4 mt-0.5 shrink-0 text-error" />
            <span>{gettext("The primary language has no title yet, so publishing will fail.")}</span>
          </li>
        </ul>

        <.dialog_notes dialog={@dialog} />
      </form>
      <:actions>
        <button type="button" class="btn btn-ghost shrink-0" phx-click="status_dialog_cancel">
          {gettext("Cancel")}
        </button>
        <button
          type="submit"
          form="status-dialog-form"
          id="status-dialog-confirm"
          class={[
            "btn btn-primary h-auto min-h-10 py-2 whitespace-normal min-w-0 shrink",
            @dialog.stale && "btn-disabled"
          ]}
          disabled={@dialog.stale != nil}
          phx-disable-with={gettext("Saving…")}
        >
          {confirm_label(@dialog)}
        </button>
      </:actions>
    </.modal>
    """
  end

  def status_dialog(assigns) do
    ~H"""
    <.modal id="status-dialog" show on_close="status_dialog_cancel" max_width="md">
      <:title>
        <.icon
          name={action_icon(@dialog.action)}
          class={if(destructive?(@dialog.action), do: "w-5 h-5 text-error", else: "w-5 h-5 text-primary")}
        />
        {dialog_title(@dialog)}
      </:title>
      <form id="status-dialog-form" phx-submit="status_dialog_confirm" class="space-y-3">
        <p class="text-sm">{confirm_text(@dialog)}</p>
        <.dialog_notes dialog={@dialog} />
      </form>
      <:actions>
        <button type="button" class="btn btn-ghost shrink-0" phx-click="status_dialog_cancel">
          {cancel_label(@dialog)}
        </button>
        <button
          type="submit"
          form="status-dialog-form"
          id="status-dialog-confirm"
          class={[
            "btn",
            if(destructive?(@dialog.action), do: "btn-error", else: "btn-primary"),
            @dialog.stale && "btn-disabled"
          ]}
          disabled={@dialog.stale != nil}
          phx-disable-with={gettext("Saving…")}
        >
          {confirm_label(@dialog)}
        </button>
      </:actions>
    </.modal>
    """
  end

  attr :dialog, :map, required: true

  defp dialog_notes(assigns) do
    ~H"""
    <div
      :if={@dialog.stale}
      class="alert alert-warning text-sm py-2"
      id="status-dialog-stale"
      role="alert"
    >
      <.icon name="hero-arrow-path" class="w-4 h-4" />
      <span>{@dialog.stale}</span>
    </div>
    <div
      :if={@dialog.error}
      class="alert alert-error text-sm py-2"
      id="status-dialog-error"
      role="alert"
    >
      <.icon name="hero-exclamation-circle" class="w-4 h-4" />
      <span>{@dialog.error}</span>
    </div>
    """
  end

  defp schedules_dialog?(dialog), do: dialog.timestamp? and dialog.when == "schedule"

  defp dialog_title(%{action: action, version: v}) when action in [:schedule, :reschedule],
    do:
      if(action == :reschedule,
        do: gettext("Reschedule v%{version}", version: v),
        else: gettext("Schedule v%{version}", version: v)
      )

  defp dialog_title(%{action: action, version: v}) when action in @form_actions,
    do: gettext("Publish v%{version}", version: v)

  defp dialog_title(%{action: :unpublish, version: v}),
    do: gettext("Unpublish v%{version}?", version: v)

  defp dialog_title(%{action: :archive, version: v}),
    do: gettext("Archive v%{version}?", version: v)

  defp dialog_title(%{action: :cancel_schedule}), do: gettext("Cancel the schedule?")

  defp dialog_title(%{action: :to_draft, version: v}),
    do: gettext("Move v%{version} to draft?", version: v)

  defp confirm_text(%{action: :unpublish, version: v}),
    do:
      gettext(
        "v%{version} leaves the public site: readers get “not found” at its address until a version is published again. Its text stays, as a draft.",
        version: v
      )

  defp confirm_text(%{action: :archive, state: state, version: v})
       when state in [:published],
       do:
         gettext(
           "v%{version} leaves the public site: readers get “not found” at its address until a version is published again.",
           version: v
         )

  defp confirm_text(%{action: :archive, state: :scheduled, pending?: true, version: v}),
    do:
      gettext("v%{version} will not be published at its scheduled time. Nothing public changes.",
        version: v
      )

  defp confirm_text(%{action: :archive, state: :scheduled, version: v}),
    do:
      gettext("v%{version} will not be published at its scheduled time.",
        version: v
      )

  defp confirm_text(%{action: :archive, version: v}),
    do: gettext("v%{version} is archived. Nothing public changes.", version: v)

  defp confirm_text(%{action: :cancel_schedule, pending?: true, version: v, live_version: live})
       when is_integer(live),
       do:
         gettext(
           "v%{version} will not replace v%{live}, which stays live. v%{version} is a draft again.",
           version: v,
           live: live
         )

  defp confirm_text(%{action: :cancel_schedule, version: v}),
    do:
      gettext("v%{version} will not be published at its scheduled time. It is a draft again.",
        version: v
      )

  defp confirm_text(%{action: :to_draft, version: v}),
    do: gettext("v%{version} becomes a draft. Nothing public changes.", version: v)

  defp cancel_label(%{action: :cancel_schedule}), do: gettext("Keep the schedule")
  defp cancel_label(_dialog), do: gettext("Cancel")

  defp confirm_label(%{action: action} = dialog) when action in @form_actions do
    if dialog.timestamp? and dialog.when == "schedule" do
      case stamp_text(dialog.at) do
        nil -> gettext("Schedule")
        at -> gettext("Schedule for %{time}", time: at)
      end
    else
      gettext("Publish now")
    end
  end

  defp confirm_label(%{action: :unpublish}), do: gettext("Unpublish")
  defp confirm_label(%{action: :archive}), do: gettext("Archive")
  defp confirm_label(%{action: :cancel_schedule}), do: gettext("Cancel schedule")
  defp confirm_label(%{action: :to_draft}), do: gettext("Move to draft")
end
