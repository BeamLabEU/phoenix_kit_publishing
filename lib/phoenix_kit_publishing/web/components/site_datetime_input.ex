defmodule PhoenixKit.Modules.Publishing.Web.Components.SiteDatetimeInput do
  @moduledoc """
  The date-and-time fields of the editor (the schedule in the status dialog,
  a slug post's displayed publication date): a wall clock on the **site's**
  clock (Settings → `time_zone`), as the post's address and the scheduled
  release are.

  Core's `<.datetime_input>` (`PhoenixKitWeb.Components.Core.DatetimeInput`)
  is used: typed and shown in the site's date and time formats, with a notice
  under the field when the browser's time zone is not the site's ("Site time
  (Europe/Tallinn). Your time: …"). It arrived in core 3.12, below this
  module's floor, and is still feature-detected (`core?/0`, forced off with
  `config :phoenix_kit_publishing, :core_datetime_input, false`) and called
  without naming it at compile time. With the switch off the field is the
  browser's `datetime-local` input under the same label, with a "Displays
  as:" line in the site's formats.

  Both submit the same value under `name`: `"YYYY-MM-DDTHH:MM"` on the site's
  clock, `""` for none, which `Constants.parse_wall_stamp/2` reads back. The
  value given is that stamp too (or an instant, shown on the site's clock).

  No JavaScript of this module's own: core's field runs on core's
  `PkDateTimeInput` hook, which the host already loads with core's bundle;
  the fallback is a plain input.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitPublishing.Gettext

  alias PhoenixKit.Modules.Publishing.SiteSettings
  alias PhoenixKit.Modules.Publishing.Web.Editor.Forms

  @core PhoenixKitWeb.Components.Core.DatetimeInput

  @doc """
  Whether core's `datetime_input/1` is used: the host has not turned it off
  (`config :phoenix_kit_publishing, :core_datetime_input, false`). Every core
  from the floor up has the component.
  """
  @spec core?() :: boolean()
  def core? do
    Application.get_env(:phoenix_kit_publishing, :core_datetime_input, true) and
      Code.ensure_loaded?(@core) and function_exported?(@core, :datetime_input, 1)
  end

  @doc """
  A date and a time on the site's clock. `label` is drawn by the caller
  (`<label for={id}>`): both variants put the focusable date (or the native
  input) under `id`.
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, default: nil, doc: "a `\"YYYY-MM-DDTHH:MM\"` site wall clock, or an instant"

  attr :label, :string,
    default: nil,
    doc: "the accessible name (the visible label is the caller's)"

  attr :class, :any, default: nil
  attr :hint, :boolean, default: true, doc: "the fallback's \"Displays as:\" line"

  attr :empty_text, :string,
    default: nil,
    doc:
      "what the empty field means (\"Now\"): core's field shows it with the site's " <>
        "current time ticking beside it; the fallback says it under the input"

  attr :default_time, :string, default: "09:00", doc: "the time a picked day takes"
  attr :rest, :global, include: ~w(required readonly disabled form)

  def site_datetime_input(assigns) do
    assigns =
      assigns
      |> assign(:stamp, Forms.wall_stamp(assigns.value))
      |> assign(:core?, core?())

    ~H"""
    <%= if @core? do %>
      <%!-- Core merges its own defaults for every attribute not given. --%>
      {core_datetime_input(%{
        __changed__: nil,
        id: @id,
        name: @name,
        label: @label,
        value: @stamp,
        class: @class,
        size: "sm",
        bare: true,
        default_time: @default_time,
        notice: true,
        zone_label: false,
        empty_text: @empty_text,
        live_clock: @empty_text != nil,
        rest: @rest
      })}
    <% else %>
      <input
        type="datetime-local"
        id={@id}
        name={@name}
        value={@stamp}
        aria-label={@label}
        class={["input input-sm w-full max-w-xs", @class]}
        {@rest}
      />
      <p :if={@hint && preview(@stamp)} class="mt-1 text-xs text-base-content/60">
        {gettext("Displays as:")} {preview(@stamp)}
      </p>
      <p
        :if={@empty_text && @stamp in [nil, ""]}
        class="mt-1 text-xs text-base-content/60"
        data-empty-text
      >
        {gettext("Empty: %{meaning}", meaning: @empty_text)}
      </p>
    <% end %>
    """
  end

  # credo:disable-for-next-line Credo.Check.Refactor.Apply
  defp core_datetime_input(assigns), do: apply(@core, :datetime_input, [assigns])

  @doc """
  A `"YYYY-MM-DDTHH:MM"` stamp in the site's date and time formats; nil for
  anything else. A native `datetime-local` draws the BROWSER's format, so
  the fallback echoes the value as the site shows it.
  """
  @spec preview(term()) :: String.t() | nil
  def preview(stamp) when is_binary(stamp) do
    case NaiveDateTime.from_iso8601(stamp <> ":00") do
      # Date and time apart: core shifts a NaiveDateTime into the site's
      # zone as if it were UTC, and the stamp is the site's clock already.
      {:ok, naive} ->
        settings = SiteSettings.date_time_settings()

        SiteSettings.format_date(NaiveDateTime.to_date(naive), settings) <>
          " " <> SiteSettings.format_time(NaiveDateTime.to_time(naive), settings)

      _ ->
        nil
    end
  end

  def preview(_stamp), do: nil
end
