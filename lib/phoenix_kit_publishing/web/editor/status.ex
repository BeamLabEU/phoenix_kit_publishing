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

  The publish dialog names the post (its title in the language being
  edited), never a version number, nor do its flashes. Its one field is
  the publication time: empty means now (core's field shows "Now" with the
  site's clock ticking), and the confirm button follows the value as it
  changes (`intent/1`): Publish now, Schedule for …, Publish dated … (a
  timestamp post's past time, or a slug post's displayed date). Its checks
  say where the post will be (`address/1`, the at-a-glance path, moved to
  the chosen time where a timestamp post's address follows it), which
  enabled languages are not translated yet, and what is missing; a check
  that leads somewhere is a button that closes the dialog (saving nothing)
  and opens its place (`goto_js/1`).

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
  alias PhoenixKit.Modules.Publishing.PublicUrl
  alias PhoenixKit.Modules.Publishing.ScheduledRelease
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.SiteSettings
  alias PhoenixKit.Modules.Publishing.Web.Components.SiteDatetimeInput
  alias PhoenixKit.Modules.Publishing.Web.Editor
  alias PhoenixKit.Modules.Publishing.Web.Editor.Collaborative
  alias PhoenixKit.Modules.Publishing.Web.Editor.Forms
  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers
  alias PhoenixKit.Modules.Publishing.Web.Editor.Persistence
  alias PhoenixKit.Modules.Publishing.Web.HTML, as: PublishingHTML

  @menu_id "status-menu"

  @typedoc "What the status row shows."
  @type view :: %{
          state: :draft | :scheduled | :published | :archived,
          pending?: boolean(),
          at: String.t() | nil,
          at_text: String.t() | nil,
          since_text: String.t() | nil,
          version: pos_integer() | nil,
          timestamp?: boolean()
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
      timestamp?: timestamp?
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
      socket
      |> assign(:status_dialog, new_dialog(socket, action, view))
      |> assign(:settings_goto, nil)
    else
      socket
    end
  end

  defp new_dialog(socket, action, view) do
    assigns = socket.assigns
    timestamp? = view.timestamp?
    live = live_version(assigns)
    display_at = display_at(assigns)
    ahead? = timestamp? and post_ahead?(assigns[:post] || %{})

    %{
      action: action,
      version: view.version,
      state: view.state,
      pending?: view.pending?,
      timestamp?: timestamp?,
      at: initial_at(action, view, timestamp?),
      display_at: display_at,
      # What the field showed when the dialog opened (`publish_extra/1`).
      stored_display_at: display_at,
      intent: nil,
      error: nil,
      stale: nil,
      fingerprint: fingerprint(assigns),
      live_version: live,
      # The live version is public now (not a post dated ahead): a schedule
      # then leaves the address where it is (`ScheduledRelease`).
      other_public?: live != nil and not ahead?,
      post_ahead?: ahead?,
      live_url: live_url(assigns),
      untranslated: untranslated(assigns),
      featured_image?: featured_image?(assigns[:form] || %{}),
      primary_title?: primary_title?(assigns),
      post_title: post_title(assigns),
      time_zone: time_zone_label(),
      core_input?: SiteDatetimeInput.core?(),
      public: public_kind(),
      base_path: assigns[:glance_path],
      language: assigns[:current_language],
      group_slug: assigns[:group_slug]
    }
    |> put_intent()
  end

  # The shared image, or this language's own in its place (issue #74).
  defp featured_image?(form) do
    form["featured_image_uuid"] not in [nil, ""] or
      form["featured_image_override_uuid"] not in [nil, ""]
  end

  # The field of a timestamp post: a schedule starts from the time set (or
  # tomorrow at 09:00), a publish from empty, which means now.
  defp initial_at(action, view, true = _timestamp?) when action in [:schedule, :reschedule],
    do: view.at || default_schedule_stamp()

  defp initial_at(_action, _view, _timestamp?), do: ""

  defp public_kind do
    case PublicUrl.mode() do
      :none -> :none
      :own -> :own
      {:hook, _module} -> :hook
    end
  end

  # The title in the language being edited, as typed.
  defp post_title(assigns) do
    case (assigns[:form] || %{})["title"] do
      title when is_binary(title) -> String.trim(title)
      _ -> ""
    end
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
      value when is_binary(value) and value != "" -> Forms.wall_stamp(value)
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

  # The editor of the live version, for the dialog's "view it".
  defp live_url(assigns) do
    with number when is_integer(number) <- live_version(assigns),
         %{uuid: uuid} = post when is_binary(uuid) <- assigns[:post] do
      Helpers.build_edit_url(assigns[:group_slug], post, version: number)
    else
      _ -> nil
    end
  end

  # The site's enabled languages this version has no translation in yet,
  # by name (core's rules: no region while a language is the only enabled
  # variant). None on a one-language site.
  defp untranslated(assigns) do
    enabled = assigns[:all_enabled_languages] || []

    if length(enabled) > 1 do
      have =
        ((assigns[:post] || %{})[:available_languages] || [])
        |> MapSet.new(&String.downcase/1)

      enabled
      |> Enum.reject(&MapSet.member?(have, String.downcase(&1)))
      |> Enum.map(&LanguageHelpers.display_name(&1, alongside: enabled))
      |> Enum.reject(&is_nil/1)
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

  @doc """
  What confirming the publish dialog does with the value in its field:
  `:now` (empty), `:schedule` (a timestamp post, a time ahead; also any time
  in the Schedule/Reschedule dialogs, which refuse a past one), `:backdate`
  (a timestamp post, a time gone by: published dated then), `:dated` (a slug
  post with a displayed date) or `:invalid`. Nil for the other dialogs.
  """
  @spec intent(map()) :: :now | :schedule | :backdate | :dated | :invalid | nil
  def intent(%{action: action, timestamp?: true} = dialog) when action in @form_actions do
    case dialog.at do
      at when at in [nil, ""] ->
        :now

      at ->
        timed_intent(action, ScheduledRelease.instant(String.slice(at, 0, 16)))
    end
  end

  def intent(%{action: action} = dialog) when action in @form_actions do
    cond do
      dialog.display_at in [nil, ""] -> :now
      Constants.parse_wall_stamp(dialog.display_at) == nil -> :invalid
      true -> :dated
    end
  end

  def intent(_dialog), do: nil

  defp timed_intent(_action, nil), do: :invalid

  defp timed_intent(action, %DateTime{} = instant) do
    if DateTime.compare(instant, DateTime.utc_now()) == :gt or action in [:schedule, :reschedule],
      do: :schedule,
      else: :backdate
  end

  # A changed field or a newly opened dialog needs its own confirmation,
  # even if Leaf still owes the previous confirm a flush reply.
  defp put_intent(dialog),
    do: Map.merge(dialog, %{intent: intent(dialog), confirmation_ref: make_ref()})

  @doc """
  Where the post will be once the dialog's action is done: its public path
  (the at-a-glance line's, moved to the chosen date and time where a
  timestamp post's address follows it), `:off` when public pages are off,
  nil when there is no address to show.
  """
  @spec address(map()) :: String.t() | :off | nil
  def address(%{public: :none}), do: :off

  def address(dialog) do
    case moved_stamp(dialog) do
      stamp when is_binary(stamp) and dialog.public == :own ->
        path_at(dialog, stamp) || dialog.base_path

      _ ->
        dialog.base_path
    end
  end

  # The address a timestamp post moves to: the time chosen, unless a
  # schedule waits beside a live version; now, for a post dated ahead that
  # is published now.
  defp moved_stamp(%{timestamp?: true} = dialog) do
    case dialog.intent do
      :schedule -> if dialog.other_public?, do: nil, else: dialog.at
      :backdate -> dialog.at
      :now -> if dialog.post_ahead?, do: now_stamp()
      _ -> nil
    end
  end

  defp moved_stamp(_dialog), do: nil

  defp path_at(%{language: language, group_slug: group_slug}, stamp)
       when is_binary(language) and is_binary(group_slug) do
    case wall_naive(String.slice(stamp, 0, 16)) do
      %NaiveDateTime{} = naive ->
        PublishingHTML.build_public_path_with_time(
          language,
          group_slug,
          Date.to_iso8601(NaiveDateTime.to_date(naive)),
          Calendar.strftime(naive, "%H:%M")
        )

      nil ->
        nil
    end
  end

  defp path_at(_dialog, _stamp), do: nil

  @doc "The post's stored state the dialog was opened on."
  @spec fingerprint(map()) :: term()
  def fingerprint(assigns) do
    with %{uuid: uuid} when is_binary(uuid) <- assigns[:post],
         %{} = post <- DBStorage.get_post_by_uuid(uuid),
         %{} = version <- DBStorage.get_version(uuid, assigns[:current_version] || 1) do
      # `published_at` belongs here too: a colleague's date save broadcasts
      # `post_fields_saved` with "published_at" and marks the dialog stale,
      # but without it in the fingerprint the comparison no-opped and the
      # confirm wrote the dialog's stale date over the colleague's new one.
      {post.active_version_uuid, post.post_date, post.post_time, version.status,
       version.published_at, ScheduledRelease.scheduled_at(version)}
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
    changed =
      dialog
      |> put_param(params, "at")
      |> put_param(params, "display_at")
      |> Map.put(:error, nil)

    # The intent is what the button showed: re-read when the value changes,
    # kept when it does not (a submit sends the field again), so a confirm
    # can tell a time that went by from one typed in the past.
    changed =
      if {changed.at, changed.display_at} == {dialog.at, dialog.display_at},
        do: changed,
        else: put_intent(changed)

    assign(socket, :status_dialog, changed)
  end

  def change(socket, _params), do: socket

  defp put_param(dialog, params, key) do
    case Map.fetch(params, key) do
      {:ok, value} when is_binary(value) ->
        Map.put(dialog, String.to_existing_atom(key), String.trim(value))

      _ ->
        dialog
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
    # The field's meaning now; the button said `dialog.intent`, read when it
    # was last drawn. A time that passed in between is not published as a
    # backdate the button never offered.
    intent = intent(dialog)

    cond do
      dialog.stale ->
        {:error, socket}

      fingerprint(socket.assigns) != dialog.fingerprint ->
        {:error, assign(socket, :status_dialog, %{dialog | stale: stale_message(nil)})}

      intent == :invalid ->
        {:error, error(socket, :invalid_published_at)}

      intent == :schedule or (dialog.intent == :schedule and intent == :backdate) ->
        check_schedule(socket, dialog)

      true ->
        {:ok, socket}
    end
  end

  def precheck(socket), do: {:error, socket}

  defp check_schedule(socket, dialog) do
    case schedule_stamp(dialog.at) do
      {:ok, _stamp} -> {:ok, socket}
      {:error, reason} -> {:error, error(socket, reason)}
    end
  end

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
    # The post's state is checked again: a colleague's change can land
    # between the confirm's check and now (Leaf's flush).
    cond do
      dialog.stale ->
        {:noreply, socket}

      fingerprint(socket.assigns) != dialog.fingerprint ->
        {:noreply, assign(socket, :status_dialog, %{dialog | stale: stale_message(nil)})}

      true ->
        case ensure_created(socket, dialog.action) do
          {:ok, socket} -> run(socket, dialog)
          {:error, socket} -> {:noreply, socket}
        end
    end
  end

  def apply_action(socket), do: {:noreply, socket}

  # Creation saves the content without publishing. Finish that step
  # first, including on a translation's first save, so the confirmed
  # publish runs through the normal version update.
  defp ensure_created(socket, action) do
    if socket.assigns.is_new_post or
         (socket.assigns.is_new_translation and action in @form_actions) do
      {:noreply, saved} = Persistence.perform_save(socket)

      if saved.assigns.is_new_post or saved.assigns.is_new_translation or
           saved.assigns.has_pending_changes,
         do: {:error, close(saved)},
         else: {:ok, saved}
    else
      {:ok, socket}
    end
  end

  defp run(socket, %{action: action} = dialog) when action in @form_actions do
    # Keep what was confirmed. A time that passed during the flush must
    # fail schedule_stamp/1, never become a request to publish immediately.
    case dialog.intent do
      :schedule -> schedule(socket, dialog)
      :invalid -> {:noreply, error(socket, :invalid_published_at)}
      _ -> publish_now(socket, dialog)
    end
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
      # Archiving clears the release in the same write, only if the save succeeds.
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

  # Publish now. A timestamp post given a past time is published dated then
  # (its address follows); one dated ahead (scheduled) is moved to now so it
  # is public at once; a slug post takes the displayed date from the dialog
  # when one is set.
  defp publish_now(socket, dialog) do
    extra = publish_extra(dialog)

    case slot_free(socket, dialog, extra["published_at"]) do
      :ok -> save_status(socket, dialog, Constants.status_published(), extra)
      {:error, reason} -> {:noreply, error(socket, reason)}
    end
  end

  defp publish_extra(%{timestamp?: true, intent: :backdate} = dialog),
    do: %{"published_at" => String.slice(dialog.at, 0, 16)}

  defp publish_extra(%{timestamp?: true, post_ahead?: true}),
    do: %{"published_at" => now_stamp()}

  defp publish_extra(%{timestamp?: false, display_at: at}) when at not in [nil, ""],
    do: %{"published_at" => String.slice(at, 0, 16)}

  # The field showed the version's stored date and was cleared: the button
  # said Publish now, so the date is now, not the one it carried.
  defp publish_extra(%{timestamp?: false, stored_display_at: stored})
       when stored not in [nil, ""],
       do: %{"published_at" => now_stamp()}

  defp publish_extra(_dialog), do: %{}

  # The time is checked again: it can run out between the confirm's check
  # and now (Leaf's flush, a new post's first save).
  defp schedule(socket, dialog) do
    case schedule_stamp(dialog.at) do
      {:ok, stamp} -> schedule(socket, dialog, stamp)
      {:error, reason} -> {:noreply, error(socket, reason)}
    end
  end

  defp schedule(socket, dialog, stamp) do
    if other_version_public?(socket, dialog) do
      # v3 stays live until v4's time: the version waits in its own data.
      socket = save_pending(socket)

      if socket.assigns.has_pending_changes do
        # The job would release a different draft from the one on screen.
        finish(socket, dialog, {:error, :not_saved})
      else
        result =
          ScheduledRelease.schedule(
            group(socket),
            post_uuid(socket),
            dialog.version,
            stamp,
            opts(socket)
          )

        finish(socket, Map.put(dialog, :stamp, stamp), result)
      end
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

  defp now_stamp, do: Constants.wall_stamp(DateTime.utc_now())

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
      |> assign(:has_pending_changes, true)
      |> assign(:is_autosaving, false)
      |> Persistence.perform_save(
        sync_timestamp: dialog.timestamp? and Map.has_key?(extra, "published_at")
      )

    # Status and date belong to this confirmation only. A blocked save
    # leaves the submitted form on the socket, where an ordinary autosave
    # would otherwise publish it as soon as the writer fixes the error.
    if saved.assigns.has_pending_changes do
      original = Map.take(socket.assigns.form, ["status", "published_at"])

      saved =
        saved
        |> update(:form, &Map.merge(&1, original))
        |> assign(:has_pending_changes, socket.assigns.has_pending_changes)

      finish(saved, dialog, {:error, :not_saved})
    else
      finish(saved, dialog, saved_result(saved, status))
    end
  end

  defp saved_result(socket, status) do
    if socket.assigns.form["status"] == status and
         socket.assigns[:saved_status] == status,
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

  # What happened, in words; never a version number (the versions are the
  # least of what the writer is thinking about here).
  defp done_message(%{action: action} = dialog) when action in @form_actions do
    cond do
      dialog.intent == :schedule ->
        at = stamp_text(dialog[:stamp])

        if dialog.other_public?,
          do:
            gettext("Scheduled for %{time}. The version that is live now stays live until then.",
              time: at
            ),
          else: gettext("Scheduled for %{time}.", time: at)

      dialog.live_version ->
        gettext("Published. The previous version was archived.")

      true ->
        gettext("Published.")
    end
  end

  defp done_message(%{action: :unpublish}),
    do: gettext("No longer public. It is a draft now.")

  defp done_message(%{action: :archive}), do: gettext("Archived.")

  defp done_message(%{action: :cancel_schedule}),
    do: gettext("The schedule is cancelled. This version is a draft again.")

  defp done_message(%{action: :to_draft}), do: gettext("Moved to draft.")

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
    assigns = assign(assigns, :address, address(assigns.dialog))

    ~H"""
    <.modal id="status-dialog" show on_close="status_dialog_cancel" max_width="lg">
      <:title>
        <.icon
          name={if @dialog.intent == :schedule, do: "hero-clock", else: "hero-rocket-launch"}
          class="w-5 h-5 text-primary shrink-0"
        />
        <.dialog_heading dialog={@dialog} />
      </:title>
      <form
        id="status-dialog-form"
        phx-change="status_dialog_change"
        phx-submit="status_dialog_confirm"
        class="space-y-4"
      >
        <div :if={@dialog.timestamp?}>
          <label for="status-dialog-at" class="block text-sm font-medium mb-1">
            {field_label(@dialog)}
          </label>
          <.site_datetime_input
            id="status-dialog-at"
            name="at"
            value={@dialog.at}
            label={gettext("When")}
            empty_text={gettext("Now")}
          />
        </div>

        <div :if={not @dialog.timestamp?}>
          <label for="status-dialog-display-at" class="block text-sm font-medium mb-1">
            {field_label(@dialog)}
          </label>
          <.site_datetime_input
            id="status-dialog-display-at"
            name="display_at"
            value={@dialog.display_at}
            label={gettext("Publication date")}
            empty_text={gettext("Now")}
          />
        </div>

        <ul class="space-y-1.5" id="status-dialog-checks">
          <li :if={@address == :off} class="flex items-start gap-2 text-sm" data-check="public-off">
            <.icon name="hero-eye-slash" class="w-4 h-4 mt-0.5 shrink-0 text-base-content/60" />
            <span>{gettext("Public pages are off, so the post has no public address.")}</span>
          </li>
          <li :if={is_binary(@address)}>
            <.check_button
              target="url"
              check="address"
              icon="hero-link"
              icon_class="text-base-content/60"
            >
              {address_text(@dialog, @address)}
            </.check_button>
          </li>
          <li
            :if={@dialog.intent == :schedule and @dialog.other_public?}
            class="flex items-start gap-2 text-sm"
            data-check="stays-live"
          >
            <.icon name="hero-information-circle" class="w-4 h-4 mt-0.5 shrink-0 text-info" />
            <span>
              {gettext(
                "The version that is live now stays live until then; at that time this one replaces it."
              )}
            </span>
          </li>
          <li
            :if={@dialog.live_version && not (@dialog.intent == :schedule and @dialog.other_public?)}
            class="flex items-start gap-2 text-sm"
            data-check="archives-live"
          >
            <.icon name="hero-exclamation-triangle" class="w-4 h-4 mt-0.5 shrink-0 text-warning" />
            <span>
              {gettext("This replaces the version that is live now, which is then archived.")}
              <a
                :if={@dialog.live_url}
                href={@dialog.live_url}
                target="_blank"
                class="link link-primary whitespace-nowrap"
              >
                {gettext("View it")}
              </a>
            </span>
          </li>
          <li :if={@dialog.untranslated != []}>
            <.check_button
              target="languages"
              check="untranslated"
              icon="hero-language"
              icon_class="text-base-content/60"
            >
              {gettext("Not translated yet: %{languages}",
                languages: Enum.join(@dialog.untranslated, ", ")
              )}
            </.check_button>
          </li>
          <li :if={not @dialog.featured_image?}>
            <.check_button target="image" check="no-image" icon="hero-photo" icon_class="text-warning">
              {gettext("No featured image.")}
            </.check_button>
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
          data-intent={@dialog.intent}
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
          class={
            if(destructive?(@dialog.action),
              do: "w-5 h-5 text-error shrink-0",
              else: "w-5 h-5 text-primary shrink-0"
            )
          }
        />
        <.dialog_heading dialog={@dialog} />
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

  # The field's label. Core's field names the site's zone itself when the
  # browser's differs (its notice), so the label does not say it twice; the
  # browser's own input does not, so the label carries it.
  defp field_label(%{timestamp?: true, core_input?: true}), do: gettext("When")

  defp field_label(%{timestamp?: true} = dialog),
    do: gettext("When (%{zone})", zone: dialog.time_zone)

  defp field_label(%{core_input?: true}), do: gettext("Publication date")

  defp field_label(dialog),
    do: gettext("Publication date (%{zone})", zone: dialog.time_zone)

  defp address_text(%{intent: :schedule} = dialog, path) do
    case stamp_text(dialog.at) do
      nil -> gettext("Will be live at %{path}", path: path)
      at -> gettext("Will go live at %{path} on %{time}", path: path, time: at)
    end
  end

  defp address_text(_dialog, path), do: gettext("Will be live at %{path}", path: path)

  attr :dialog, :map, required: true

  # The post's title, truncated, whole on hover.
  defp dialog_heading(assigns) do
    ~H"""
    <span
      id="status-dialog-heading"
      class="truncate min-w-0"
      title={if @dialog.post_title != "", do: @dialog.post_title}
    >
      {dialog_title(@dialog)}
    </span>
    """
  end

  attr :target, :string, required: true
  attr :check, :string, required: true
  attr :icon, :string, required: true
  attr :icon_class, :string, default: nil
  slot :inner_block, required: true

  # A check that leads somewhere: a quiet link with its icon, a real button.
  defp check_button(assigns) do
    ~H"""
    <button
      type="button"
      data-check={@check}
      data-goto={@target}
      class="group flex items-start gap-2 text-sm text-start w-full min-w-0 cursor-pointer rounded-sm focus-visible:outline-2 focus-visible:outline-primary"
      phx-click={goto_click(@target)}
    >
      <.icon name={@icon} class={"w-4 h-4 mt-0.5 shrink-0 #{@icon_class}"} />
      <span class="[overflow-wrap:anywhere] decoration-base-content/40 underline-offset-2 group-hover:underline group-focus-visible:underline">
        {render_slot(@inner_block)}
      </span>
    </button>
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

  # Titles and texts name the post, never a version number.
  defp dialog_title(dialog) do
    title = if dialog.post_title in [nil, ""], do: gettext("Untitled"), else: dialog.post_title
    title_for(dialog, title)
  end

  defp title_for(%{action: :schedule}, title), do: gettext("Schedule “%{title}”", title: title)

  defp title_for(%{action: :reschedule}, title),
    do: gettext("Reschedule “%{title}”", title: title)

  defp title_for(%{action: action}, title) when action in @form_actions,
    do: gettext("Publish “%{title}”", title: title)

  defp title_for(%{action: :unpublish}, title), do: gettext("Unpublish “%{title}”?", title: title)
  defp title_for(%{action: :archive}, title), do: gettext("Archive “%{title}”?", title: title)
  defp title_for(%{action: :cancel_schedule}, _title), do: gettext("Cancel the schedule?")

  defp title_for(%{action: :to_draft}, title),
    do: gettext("Move “%{title}” to draft?", title: title)

  defp confirm_text(%{action: :unpublish}),
    do:
      gettext(
        "The post leaves the public site: readers get “not found” at its address until a version is published again. Its text stays, as a draft."
      )

  defp confirm_text(%{action: :archive, state: :published}),
    do:
      gettext(
        "The post leaves the public site: readers get “not found” at its address until a version is published again."
      )

  defp confirm_text(%{action: :archive, state: :scheduled, pending?: true}),
    do:
      gettext("This version will not be published at its scheduled time. Nothing public changes.")

  defp confirm_text(%{action: :archive, state: :scheduled}),
    do: gettext("This version will not be published at its scheduled time.")

  defp confirm_text(%{action: :archive}),
    do: gettext("This version is archived. Nothing public changes.")

  defp confirm_text(%{action: :cancel_schedule, pending?: true, live_version: live})
       when is_integer(live),
       do:
         gettext(
           "This version will not replace the one that is live, which stays live. It is a draft again."
         )

  defp confirm_text(%{action: :cancel_schedule}),
    do: gettext("This version will not be published at its scheduled time. It is a draft again.")

  defp confirm_text(%{action: :to_draft}),
    do: gettext("This version becomes a draft. Nothing public changes.")

  defp cancel_label(%{action: :cancel_schedule}), do: gettext("Keep the schedule")
  defp cancel_label(_dialog), do: gettext("Cancel")

  # The button says what confirming does with the field's value, and
  # follows it as it changes (`change/2` on the form's phx-change).
  defp confirm_label(%{action: action} = dialog) when action in @form_actions do
    case dialog.intent do
      :schedule ->
        case stamp_text(dialog.at) do
          nil -> gettext("Schedule")
          at -> gettext("Schedule for %{time}", time: at)
        end

      :backdate ->
        gettext("Publish dated %{date}", date: stamp_text(dialog.at))

      :dated ->
        case wall_naive(dialog.display_at) do
          %NaiveDateTime{} = naive ->
            gettext("Publish dated %{date}",
              date: SiteSettings.format_date(NaiveDateTime.to_date(naive))
            )

          nil ->
            gettext("Publish")
        end

      _now_or_invalid ->
        gettext("Publish now")
    end
  end

  defp confirm_label(%{action: :unpublish}), do: gettext("Unpublish")
  defp confirm_label(%{action: :archive}), do: gettext("Archive")
  defp confirm_label(%{action: :cancel_schedule}), do: gettext("Cancel schedule")
  defp confirm_label(%{action: :to_draft}), do: gettext("Move to draft")

  # ============================================================================
  # A check that leads somewhere
  # ============================================================================

  @goto_targets ~w(url image languages)

  @doc "The places a check of the publish dialog leads to."
  @spec goto_targets() :: [String.t()]
  def goto_targets, do: @goto_targets

  # The click: the dialog closes at once (its hook's ordinary close, which
  # tells the server; nothing is saved), the server is told where to go,
  # and the drawer opens at the click at the section, not a round trip
  # later.
  defp goto_click(target) do
    JS.dispatch("pk:close-ask-leave", to: "#status-dialog")
    |> JS.push("status_dialog_goto", value: %{to: target})
    |> open_section(target)
  end

  defp open_section(js, target) when target in ["url", "image"] do
    js
    |> Editor.drawer_js(:open)
    |> JS.set_attribute({"open", "open"}, to: section_details(target))
  end

  defp open_section(js, _target), do: js

  defp section_details("url"), do: "#settings-url"
  defp section_details("image"), do: "#settings-display"

  @doc """
  Run once the server has closed the dialog and opened the drawer (the
  `phx-mounted` of a marker the editor renders for each go-to): the place
  is scrolled into view by focusing its first control and flashes briefly.
  """
  @spec goto_js(String.t()) :: struct()
  def goto_js("url"),
    do: reveal(JS.set_attribute({"open", "open"}, to: "#settings-url"), "#settings-url")

  def goto_js("image") do
    JS.set_attribute({"open", "open"}, to: "#settings-display")
    |> reveal("#settings-featured-image")
  end

  def goto_js("languages"), do: reveal(%JS{}, "#editor-language-line")
  def goto_js(_target), do: %JS{}

  # Focus scrolls it into view (at once, no smooth scrolling); the ring fades
  # out over a second (a colour change, no movement). No end classes: they
  # would stay on the element after the transition.
  defp reveal(js, selector) do
    js
    |> JS.focus_first(to: selector)
    |> JS.transition(
      {"transition-[box-shadow,background-color] duration-1000 ease-in rounded-md",
       "ring-2 ring-primary bg-primary/10", ""},
      to: selector,
      time: 1200,
      blocking: false
    )
  end
end
