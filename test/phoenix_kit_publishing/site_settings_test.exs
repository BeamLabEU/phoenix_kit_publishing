defmodule PhoenixKit.Modules.Publishing.SiteSettingsTest do
  @moduledoc """
  `SiteSettings` answers what core's uncached conveniences answer: the
  project title of `Settings.get_project_title/0` and the dates of the
  `PhoenixKit.Utils.Date.*_with_user_format` formatters, for the same
  settings.
  """

  use PhoenixKitPublishing.DataCase, async: false

  alias PhoenixKit.Modules.Publishing.SiteSettings
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Date, as: UtilsDate

  @instant ~U[2026-03-14 23:30:00Z]

  test "the dates match core's formatters for each format and zone" do
    for date_format <- ["Y-m-d", "F j, Y", "d.m.Y"],
        time_format <- ["H:i", "h:i A"],
        zone <- ["0", "2", "-5"] do
      {:ok, _} = Settings.update_setting("date_format", date_format)
      {:ok, _} = Settings.update_setting("time_format", time_format)
      {:ok, _} = Settings.update_setting("time_zone", zone)

      naive = DateTime.to_naive(@instant)

      assert SiteSettings.format_date(@instant) ==
               UtilsDate.format_datetime_with_user_format(@instant)

      assert SiteSettings.format_date(~D[2026-03-14]) ==
               UtilsDate.format_date_with_user_format(~D[2026-03-14])

      assert SiteSettings.format_date_time(@instant) ==
               UtilsDate.format_datetime_with_user_format(@instant) <>
                 " " <> UtilsDate.format_time_with_user_format(@instant)

      assert SiteSettings.format_date_time(naive) ==
               UtilsDate.format_datetime_full_with_user_format(naive)
    end
  end

  test "the project title is core's, set or not" do
    assert SiteSettings.project_title() == Settings.get_project_title()

    {:ok, _} = Settings.update_setting("project_title", "Budget Site")
    assert SiteSettings.project_title() == "Budget Site"
    assert SiteSettings.project_title() == Settings.get_project_title()
  end
end
