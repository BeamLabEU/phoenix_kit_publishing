defmodule PhoenixKit.Modules.Publishing.SiteSettings do
  @moduledoc """
  Core's site-wide settings as the admin pages and public templates show
  them, read through core's settings cache.

  Core's own conveniences for these (`Settings.get_project_title/0` and the
  `PhoenixKit.Utils.Date.*_with_user_format` formatters) read the database
  on every call. A page calls them once per formatted date — the editor's
  version switcher twice per version on every render — and on a host whose
  database is a network hop away each read is a round trip. The cached reads
  answer from memory; core invalidates the cache on every settings write on
  the node, and its TTL bounds how long a write made elsewhere goes unseen.

  The output is the same as core's: the formatters below are core's
  `*_with_cached_settings` functions, which apply the same viewer date format
  and site time zone to the same three settings.
  """

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Date, as: UtilsDate

  @date_time_defaults %{"date_format" => "Y-m-d", "time_format" => "H:i", "time_zone" => "0"}

  @doc """
  The site's project title: the `project_title` setting, else core's
  configured title — `Settings.get_project_title/0`'s answer. A core that
  has `PhoenixKit.Config.project_title/0` (3.10+) answers the fallback
  without a query; an older one through `Settings.get_project_title/0`,
  which reads the setting once more.
  """
  @spec project_title() :: String.t()
  def project_title do
    case Settings.get_setting_cached("project_title") do
      nil -> configured_project_title()
      title -> title
    end
  end

  defp configured_project_title do
    if Code.ensure_loaded?(PhoenixKit.Config) and
         function_exported?(PhoenixKit.Config, :project_title, 0) do
      # apply/3: the function is newer than this module's core floor.
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      apply(PhoenixKit.Config, :project_title, [])
    else
      Settings.get_project_title()
    end
  end

  @doc """
  `date_format`, `time_format` and `time_zone` in one cached read, with
  core's defaults — the map core's `*_cached` date formatters take.
  """
  @spec date_time_settings() :: %{String.t() => String.t()}
  def date_time_settings,
    do: Settings.get_settings_cached(Map.keys(@date_time_defaults), @date_time_defaults)

  @doc """
  The date of `value` in the site's date format, on the site's clock — as
  `UtilsDate.format_date_with_user_format/1` (and, for an instant,
  `format_datetime_with_user_format/1`) shows it.
  """
  @spec format_date(term(), map()) :: String.t()
  def format_date(value, settings \\ date_time_settings()),
    do: UtilsDate.format_date_with_cached_settings(value, settings)

  @doc "The time of `value` in the site's time format, on the site's clock."
  @spec format_time(term(), map()) :: String.t()
  def format_time(value, settings \\ date_time_settings()),
    do: UtilsDate.format_time_with_cached_settings(value, settings)

  @doc """
  Date and time of an instant, `"<date> <time>"`, as
  `UtilsDate.format_datetime_full_with_user_format/1` shows it.
  """
  @spec format_date_time(term(), map()) :: String.t()
  def format_date_time(value, settings \\ date_time_settings()),
    do: format_date(value, settings) <> " " <> format_time(value, settings)
end
