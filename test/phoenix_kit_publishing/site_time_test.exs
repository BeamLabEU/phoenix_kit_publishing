defmodule PhoenixKit.Modules.Publishing.SiteTimeTest do
  @moduledoc """
  Core's site-wide date and time settings (`time_zone`, `date_format`,
  `time_format`) in Publishing: a publication date is an instant, typed and
  shown on the site's clock, in the site's formats — for a named zone and
  for a legacy offset (`"0"`, `"2"`, `"-5"`).
  """

  use PhoenixKitPublishing.DataCase, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.PostAccess
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Web.Components.SiteDatetimeInput
  alias PhoenixKit.Modules.Publishing.Web.Editor.Forms
  alias PhoenixKit.Modules.Publishing.Web.HTML
  alias PhoenixKit.Settings

  defp put(key, value), do: {:ok, _} = Settings.update_setting(key, value)

  describe "Constants wall stamps" do
    test "an instant on the site's clock and back, for a named zone across DST" do
      # Tallinn is UTC+2 in winter, UTC+3 in summer.
      assert Constants.wall_stamp(~U[2026-01-15 17:00:00Z], "Europe/Tallinn") ==
               "2026-01-15T19:00"

      assert Constants.wall_stamp(~U[2026-07-15 16:00:00Z], "Europe/Tallinn") ==
               "2026-07-15T19:00"

      assert Constants.parse_wall_stamp("2026-01-15T19:00", "Europe/Tallinn") ==
               ~U[2026-01-15 17:00:00Z]

      assert Constants.parse_wall_stamp("2026-07-15T19:00:00", "Europe/Tallinn") ==
               ~U[2026-07-15 16:00:00Z]
    end

    test "legacy offsets, both signs, and UTC" do
      assert Constants.wall_stamp(~U[2026-01-15 23:30:00Z], "2") == "2026-01-16T01:30"
      assert Constants.wall_stamp(~U[2026-01-15 02:00:00Z], "-5") == "2026-01-14T21:00"
      assert Constants.wall_stamp(~U[2026-01-15 02:00:00Z], "0") == "2026-01-15T02:00"
      assert Constants.parse_wall_stamp("2026-01-16T01:30", "2") == ~U[2026-01-15 23:30:00Z]
      assert Constants.parse_wall_stamp("2026-01-14T21:00", "-5") == ~U[2026-01-15 02:00:00Z]
    end

    test "a stamp with an offset is the instant it names, whatever the zone" do
      assert Constants.parse_wall_stamp("2026-01-15T19:00:00Z", "Europe/Tallinn") ==
               ~U[2026-01-15 19:00:00Z]

      assert Constants.parse_wall_stamp("2026-01-15T19:00:00+02:00", "-5") ==
               ~U[2026-01-15 17:00:00Z]

      # To the minute, as a hand-written stamp often is.
      assert Constants.parse_wall_stamp("2026-01-15T19:00Z", "Europe/Tallinn") ==
               ~U[2026-01-15 19:00:00Z]

      assert Constants.parse_wall_stamp("2026-01-15T19:00+02:00", "-5") ==
               ~U[2026-01-15 17:00:00Z]

      assert Constants.parse_wall_stamp("nonsense", "0") == nil
      assert Constants.parse_wall_stamp(nil, "0") == nil
    end

    test "today is the site's day" do
      # +14 and -12 are never on the same date.
      refute Constants.site_today("14") == Constants.site_today("-12")
      assert Constants.site_today("0") == Date.utc_today()
    end
  end

  describe "the stored publication date is an instant" do
    test "a slug post's wall-clock date is stored as the instant on the site's clock" do
      put("time_zone", "Europe/Tallinn")
      {:ok, group} = Groups.add_group("Zone Docs", mode: "slug")
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Zoned"})

      {:ok, _} = Posts.update_post(group["slug"], post, %{"published_at" => "2026-01-15T19:00"})

      assert DBStorage.get_version(post[:uuid], 1).published_at == ~U[2026-01-15 17:00:00Z]
    end

    test "a timestamp post's address is the wall clock, its version the instant" do
      put("time_zone", "-5")
      {:ok, group} = Groups.add_group("Zone News", mode: "timestamp")
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Zoned news"})

      {:ok, _} = Posts.update_post(group["slug"], post, %{"published_at" => "2025-12-25T18:30"})

      db_post = DBStorage.get_post_by_uuid(post[:uuid])
      assert db_post.post_date == ~D[2025-12-25]
      assert db_post.post_time == ~T[18:30:00]
      assert DBStorage.get_version(post[:uuid], 1).published_at == ~U[2025-12-25 23:30:00Z]
    end

    test "the editor's form holds the stored instant as the site's wall clock" do
      put("time_zone", "2")
      assert Forms.wall_stamp("2026-01-15T23:30:00Z") == "2026-01-16T01:30"
      assert Forms.wall_stamp(~U[2026-01-15 23:30:00Z]) == "2026-01-16T01:30"
      # What the input submits is kept as typed (cut to the minute).
      assert Forms.wall_stamp("2026-01-16T01:30") == "2026-01-16T01:30"
      assert Forms.wall_stamp("2026-01-16T01:30:00") == "2026-01-16T01:30"
      assert Forms.wall_stamp("") == ""
      assert Forms.wall_stamp(nil) == ""
    end
  end

  describe "public dates follow the site's formats and zone" do
    test "date_format, a non-UTC zone and the date line" do
      put("time_zone", "Europe/Tallinn")
      put("date_format", "d.m.Y")
      put("time_format", "h:i A")

      # 22:30 UTC on Jan 15 is Jan 16 00:30 in Tallinn.
      assert HTML.format_date(~U[2026-01-15 22:30:00Z]) == "16.01.2026"
      assert HTML.format_date("2026-01-15T22:30:00Z") == "16.01.2026"
      # A calendar date is not moved.
      assert HTML.format_date(~D[2026-01-15]) == "15.01.2026"

      assert HTML.format_date_with_time(~U[2026-01-15 22:30:00Z]) =~ "16.01.2026"
      assert HTML.format_date_with_time(~U[2026-01-15 22:30:00Z]) =~ "12:30 AM"

      # A URL date is the site's date too.
      assert HTML.format_date_for_url(~U[2026-01-15 22:30:00Z]) == "2026-01-16"
      assert HTML.format_time_for_url(~U[2026-01-15 22:30:00Z]) == "00:30"
    end

    # The order comes from this module's catalogue, the month names from core's
    # (`Utils.Date.strftime/3`), so both backends carry the page's language, as
    # `Web.Controller` sets them.
    test "the long format is written in the page's language" do
      put("date_format", "F j, Y")
      assert HTML.format_date(~D[2026-03-05]) == "March 5, 2026"

      for {locale, expected} <- [
            {"de", "5. März 2026"},
            {"es", "5 de marzo de 2026"},
            {"et", "5. märts 2026"},
            {"pl", "5 marca 2026"},
            {"ru", "5 марта 2026 г."},
            {"uk", "5 березня 2026 р."},
            {"zh", "2026年3月5日"}
          ] do
        text =
          Gettext.with_locale(PhoenixKitWeb.Gettext, locale, fn ->
            Gettext.with_locale(PhoenixKitPublishing.Gettext, locale, fn ->
              HTML.format_date(~D[2026-03-05])
            end)
          end)

        assert text == expected
      end
    end

    test "the default format is the site's default, ISO" do
      assert HTML.format_date(~D[2026-04-27]) == "2026-04-27"
    end
  end

  describe "access rule end dates" do
    test "a date ends at its last second on the site's clock, shown in the site's format" do
      put("time_zone", "2")
      put("date_format", "d/m/Y")
      {:ok, group} = Groups.add_group("Zone Access", mode: "slug")
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Locked"})

      {:ok, rule} =
        PostAccess.add_rule({:post, post[:uuid]}, %{
          "kind" => "signed_in",
          "expires_at" => "2099-03-10"
        })

      assert rule.expires_at == ~U[2099-03-10 21:59:59Z]
      assert PostAccess.summary(PostAccess.list_rules({:post, post[:uuid]})) =~ "10/03/2099"
    end
  end

  describe "the date-and-time field" do
    test "on a core without the field: a native input with the site's wall clock and preview" do
      put("time_zone", "Europe/Tallinn")
      put("date_format", "d.m.Y")

      Application.put_env(:phoenix_kit_publishing, :core_datetime_input, false)
      on_exit(fn -> Application.delete_env(:phoenix_kit_publishing, :core_datetime_input) end)

      refute SiteDatetimeInput.core?()

      html =
        render_component(&SiteDatetimeInput.site_datetime_input/1,
          id: "f",
          name: "at",
          value: "2026-01-15T17:00:00Z",
          label: "When"
        )

      assert html =~ ~s(type="datetime-local")
      assert html =~ ~s(value="2026-01-15T19:00")
      assert html =~ "15.01.2026 19:00"
    end
  end
end
