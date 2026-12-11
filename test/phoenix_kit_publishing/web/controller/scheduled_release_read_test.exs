defmodule PhoenixKit.Modules.Publishing.Web.Controller.ScheduledReleaseReadTest do
  @moduledoc """
  The public post page while a version is scheduled over the live one: the
  live version is served until the scheduled time, and the first read past
  it releases the scheduled version when its job has not run.
  """

  use PhoenixKitPublishing.ConnCase, async: false

  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.PublishingPost
  alias PhoenixKit.Modules.Publishing.ScheduledRelease
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKit.Settings

  setup do
    {:ok, _} = Settings.update_boolean_setting("publishing_enabled", true)
    {:ok, _} = Settings.update_boolean_setting("publishing_public_enabled", true)
    {:ok, _} = Settings.update_boolean_setting("languages_enabled", false)
    {:ok, _} = Settings.update_setting("content_language", "en")

    {:ok, group} =
      Groups.add_group("sched-read-#{System.unique_integer([:positive])}", mode: "timestamp")

    slug = group["slug"]
    date = Date.add(Date.utc_today(), -3)
    {:ok, post} = Posts.create_post(slug, %{title: "Old text", content: "The live words."})
    repo = PhoenixKit.RepoHelper.repo()

    repo.get_by(PublishingPost, uuid: post[:uuid])
    |> Ecto.Changeset.change(post_date: date, post_time: ~T[10:00:00])
    |> repo.update!()

    :ok = Versions.publish_version(slug, post[:uuid], 1)
    {:ok, _} = Versions.create_version_from(slug, post[:uuid], 1)
    {:ok, v2} = Posts.read_post_by_uuid(post[:uuid], "en", 2)

    {:ok, _} =
      Posts.update_post(slug, v2, %{"content" => "The scheduled words."}, publish: false)

    %{slug: slug, uuid: post[:uuid], path: "/#{slug}/#{Date.to_iso8601(date)}"}
  end

  defp stamp(minutes) do
    DateTime.utc_now()
    |> DateTime.add(minutes * 60)
    |> Constants.to_site_wall()
    |> DateTime.to_naive()
    |> NaiveDateTime.to_iso8601()
    |> String.slice(0, 16)
  end

  test "the live version stays public while v2 waits for its time", ctx do
    :ok = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, stamp(60))

    body = build_conn() |> get(ctx.path) |> html_response(200)
    assert body =~ "The live words."
    refute body =~ "The scheduled words."
  end

  test "the first read past the time releases v2", ctx do
    version = DBStorage.get_version(ctx.uuid, 2)

    {:ok, _} =
      DBStorage.update_version(version, %{
        data: Map.put(version.data, "scheduled_at", stamp(-1))
      })

    body = build_conn() |> get(ctx.path) |> html_response(200)
    assert body =~ "The scheduled words."
    assert DBStorage.get_version(ctx.uuid, 1).status == "archived"
  end
end
