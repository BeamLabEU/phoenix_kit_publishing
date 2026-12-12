defmodule PhoenixKit.Integration.Publishing.ScheduledReleaseTest do
  @moduledoc """
  A version scheduled while another one is live: the live one stays public
  until the scheduled time, then the scheduled one replaces it (the job, or
  the first read that finds it due), and the post's address never moves.
  """

  use PhoenixKit.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitPublishing.Test.Repo

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.ScheduledRelease
  alias PhoenixKit.Modules.Publishing.ScheduledRelease.Worker
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKitPublishing.Test.Repo, as: TestRepo

  setup do
    start_supervised!({Oban, repo: TestRepo, testing: :manual, queues: false, plugins: false})

    {:ok, group} =
      Groups.add_group("sched-#{System.unique_integer([:positive])}", mode: "timestamp")

    slug = group["slug"]
    {:ok, post} = Posts.create_post(slug, %{title: "Live one", content: "Body."})
    :ok = Versions.publish_version(slug, post[:uuid], 1)
    {:ok, _v2} = Versions.create_version_from(slug, post[:uuid], 1)

    %{slug: slug, uuid: post[:uuid]}
  end

  defp ahead(minutes) do
    DateTime.utc_now()
    |> DateTime.add(minutes * 60)
    |> Constants.to_site_wall()
    |> DateTime.to_naive()
    |> NaiveDateTime.to_iso8601()
    |> String.slice(0, 16)
  end

  defp put_stamp(uuid, number, stamp) do
    version = DBStorage.get_version(uuid, number)

    {:ok, _} =
      DBStorage.update_version(version, %{data: Map.put(version.data, "scheduled_at", stamp)})
  end

  defp active_number(uuid) do
    post = DBStorage.get_post_by_uuid(uuid)

    Enum.find_value(DBStorage.list_versions(uuid), fn v ->
      if v.uuid == post.active_version_uuid, do: v.version_number
    end)
  end

  test "scheduling v2 keeps v1 live and queues the release at v2's time", ctx do
    before = DBStorage.get_post_by_uuid(ctx.uuid)
    stamp = ahead(120)

    assert :ok = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, stamp)

    after_post = DBStorage.get_post_by_uuid(ctx.uuid)
    assert active_number(ctx.uuid) == 1
    assert DBStorage.get_version(ctx.uuid, 1).status == "published"
    assert DBStorage.get_version(ctx.uuid, 2).status == "draft"
    assert ScheduledRelease.scheduled_at(DBStorage.get_version(ctx.uuid, 2)) == stamp
    # The address does not move.
    assert {after_post.post_date, after_post.post_time} == {before.post_date, before.post_time}

    assert_enqueued(
      worker: Worker,
      args: %{"post_uuid" => ctx.uuid, "version" => 2, "stamp" => stamp},
      scheduled_at: {ScheduledRelease.instant(stamp), delta: 60}
    )

    # The post map says so, and nothing is due yet.
    {:ok, read} = Publishing.read_post_by_uuid(ctx.uuid, nil, 1)
    assert read.version_schedules == %{2 => stamp}
    refute ScheduledRelease.due?(read)
  end

  test "refuses a time that is not ahead, and the live version", ctx do
    assert {:error, :schedule_in_past} =
             ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, ahead(-5))

    assert {:error, :invalid_published_at} =
             ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, "soon")

    assert {:error, :already_live} = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 1, ahead(60))
  end

  test "the job releases v2 at its time: v2 live, v1 archived, the marker gone", ctx do
    :ok = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, ahead(60))
    # Its time has come.
    stamp = ahead(-1)
    put_stamp(ctx.uuid, 2, stamp)

    assert :ok =
             perform_job(Worker, %{"post_uuid" => ctx.uuid, "version" => 2, "stamp" => stamp})

    assert active_number(ctx.uuid) == 2
    assert DBStorage.get_version(ctx.uuid, 1).status == "archived"
    assert DBStorage.get_version(ctx.uuid, 2).status == "published"
    assert ScheduledRelease.scheduled_at(DBStorage.get_version(ctx.uuid, 2)) == nil

    # A second run (a retry, a read catch-up) finds nothing to do.
    assert :ok =
             perform_job(Worker, %{"post_uuid" => ctx.uuid, "version" => 2, "stamp" => stamp})

    assert ScheduledRelease.release(ctx.uuid, 2, stamp) == :skipped
  end

  test "a job for a schedule since moved or cancelled does nothing", ctx do
    first = ahead(60)
    :ok = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, first)
    :ok = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, ahead(120))

    assert :ok = perform_job(Worker, %{"post_uuid" => ctx.uuid, "version" => 2, "stamp" => first})
    assert active_number(ctx.uuid) == 1

    :ok = ScheduledRelease.cancel(ctx.slug, ctx.uuid, 2)
    assert ScheduledRelease.scheduled_at(DBStorage.get_version(ctx.uuid, 2)) == nil

    assert ScheduledRelease.release_due(ctx.uuid, DateTime.add(DateTime.utc_now(), 3 * 3600)) ==
             []

    assert active_number(ctx.uuid) == 1
  end

  test "a read catches up on a release whose job has not run", ctx do
    put_stamp(ctx.uuid, 2, ahead(-1))
    {:ok, read} = Publishing.read_post_by_uuid(ctx.uuid, nil, 1)
    assert ScheduledRelease.due?(read)

    assert ScheduledRelease.release_due(ctx.uuid) == [2]
    assert active_number(ctx.uuid) == 2
  end

  test "publishing a version by hand drops its schedule; a new version does not inherit it",
       ctx do
    :ok = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, ahead(60))
    {:ok, _v3} = Versions.create_version_from(ctx.slug, ctx.uuid, 2)
    assert ScheduledRelease.scheduled_at(DBStorage.get_version(ctx.uuid, 3)) == nil

    :ok = Versions.publish_version(ctx.slug, ctx.uuid, 2)
    assert ScheduledRelease.scheduled_at(DBStorage.get_version(ctx.uuid, 2)) == nil
  end

  test "a release checks its marker and the draft under the publish lock", ctx do
    put_stamp(ctx.uuid, 2, ahead(-1))

    # A release for a time the version no longer carries publishes nothing.
    assert {:error, :not_scheduled} =
             Versions.publish_version(ctx.slug, ctx.uuid, 2, release_of: ahead(-30))

    assert active_number(ctx.uuid) == 1
    assert ScheduledRelease.release(ctx.uuid, 2, ahead(-30)) == :skipped
    assert active_number(ctx.uuid) == 1

    # The marker it carries still releases it.
    assert ScheduledRelease.release_due(ctx.uuid) == [2]
    assert active_number(ctx.uuid) == 2
  end

  test "a late release never puts an older version over a newer live one", ctx do
    # v2 waits for a time that has passed (a stalled queue); meanwhile v3 went
    # live by hand.
    put_stamp(ctx.uuid, 2, ahead(-1))
    {:ok, _v3} = Versions.create_version_from(ctx.slug, ctx.uuid, 1)
    :ok = Versions.publish_version(ctx.slug, ctx.uuid, 3)
    assert active_number(ctx.uuid) == 3

    assert ScheduledRelease.release_due(ctx.uuid) == []
    assert active_number(ctx.uuid) == 3
    assert DBStorage.get_version(ctx.uuid, 2).status == "draft"
    # Spent: the marker is dropped, so nothing tries again.
    assert ScheduledRelease.scheduled_at(DBStorage.get_version(ctx.uuid, 2)) == nil
  end

  test "an archived version that still carries a schedule is never released", ctx do
    {:ok, _} = DBStorage.update_version(DBStorage.get_version(ctx.uuid, 2), %{status: "archived"})
    # Simulate a marker left by an earlier release of the library.
    put_stamp(ctx.uuid, 2, ahead(-1))

    assert ScheduledRelease.release_due(ctx.uuid) == []
    assert active_number(ctx.uuid) == 1
    assert DBStorage.get_version(ctx.uuid, 2).status == "archived"
    # The marker is dropped, so later reads find nothing due.
    assert ScheduledRelease.scheduled_at(DBStorage.get_version(ctx.uuid, 2)) == nil
  end

  test "a release that cannot publish (no title) drops its schedule and leaves v1 live", ctx do
    put_stamp(ctx.uuid, 2, ahead(-1))
    v2 = DBStorage.get_version(ctx.uuid, 2)

    for content <- DBStorage.list_contents(v2.uuid),
        do: {:ok, _} = DBStorage.update_content(content, %{title: ""})

    assert {:error, :title_required} =
             ScheduledRelease.release(ctx.uuid, 2, ScheduledRelease.scheduled_at(v2))

    assert active_number(ctx.uuid) == 1
    assert ScheduledRelease.scheduled_at(DBStorage.get_version(ctx.uuid, 2)) == nil
    assert ScheduledRelease.release_due(ctx.uuid) == []
  end

  test "a job that runs before its time (the site's zone changed since) waits", ctx do
    stamp = ahead(60)
    put_stamp(ctx.uuid, 2, stamp)

    assert {:snooze, seconds} =
             perform_job(Worker, %{"post_uuid" => ctx.uuid, "version" => 2, "stamp" => stamp})

    assert seconds in 3000..3600
    assert active_number(ctx.uuid) == 1
  end

  test "a post taken down stays down: its pending release is dropped", ctx do
    assert :ok = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, ahead(120))
    assert :ok = Versions.unpublish_post(ctx.slug, ctx.uuid)

    assert ScheduledRelease.scheduled_at(DBStorage.get_version(ctx.uuid, 2)) == nil
    assert ScheduledRelease.release_due(ctx.uuid, ~U[2999-01-01 00:00:00Z]) == []
    assert active_number(ctx.uuid) == nil
  end

  test "trashing and restoring leaves no job that can replace the restored text", ctx do
    stamp = ahead(120)
    :ok = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, stamp)
    assert {:ok, _} = Posts.trash_post(ctx.slug, ctx.uuid)
    assert {:error, :post_trashed} = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, stamp)
    assert {:ok, _} = Posts.restore_post(ctx.slug, ctx.uuid)

    assert ScheduledRelease.job_step(ctx.uuid, 2, stamp) == :gone
    assert ScheduledRelease.release_due(ctx.uuid, ~U[2999-01-01 00:00:00Z]) == []
    assert active_number(ctx.uuid) == 1
  end

  test "a stale schedule request after unpublishing cannot bring the post back", ctx do
    :ok = Versions.unpublish_post(ctx.slug, ctx.uuid)

    assert {:error, :no_active_version} =
             ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, ahead(60))

    refute_enqueued(worker: Worker)
    assert active_number(ctx.uuid) == nil
  end

  test "a pending job left on an unpublished post is spent", ctx do
    :ok = Versions.unpublish_post(ctx.slug, ctx.uuid)
    put_stamp(ctx.uuid, 2, ahead(-1))
    assert ScheduledRelease.release_due(ctx.uuid) == []
    assert ScheduledRelease.scheduled_at(DBStorage.get_version(ctx.uuid, 2)) == nil
    assert active_number(ctx.uuid) == nil
  end

  test "refuses to queue an older draft over a newer live version", ctx do
    {:ok, _} = Versions.create_version_from(ctx.slug, ctx.uuid, 1)
    :ok = Versions.publish_version(ctx.slug, ctx.uuid, 3)
    assert {:error, :version_moved} = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, ahead(60))
    refute_enqueued(worker: Worker)
  end

  test "an archived draft loses its schedule even if later moved back to draft", ctx do
    stamp = ahead(120)
    :ok = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, stamp)
    :ok = Versions.delete_version(ctx.slug, ctx.uuid, 2)
    assert ScheduledRelease.job_step(ctx.uuid, 2, stamp) == :gone
    assert {:error, :invalid_status} = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, stamp)
    {:ok, read} = Posts.read_post_by_uuid(ctx.uuid, nil, 2)
    {:ok, _} = Posts.update_post(ctx.slug, read, %{"status" => "draft"}, publish: false)
    assert ScheduledRelease.release_due(ctx.uuid, ~U[2999-01-01 00:00:00Z]) == []
  end

  test "schedule and cancel respect the post's group", ctx do
    stamp = ahead(60)
    assert {:error, :not_found} = ScheduledRelease.schedule("other", ctx.uuid, 2, stamp)
    :ok = ScheduledRelease.schedule(ctx.slug, ctx.uuid, 2, stamp)
    assert {:error, :not_found} = ScheduledRelease.cancel("other", ctx.uuid, 2)
    assert ScheduledRelease.scheduled_at(DBStorage.get_version(ctx.uuid, 2)) == stamp
  end

  test "a save that says nothing of the description leaves the stored one", ctx do
    save = fn post, params ->
      {:ok, _} = Publishing.update_post(ctx.slug, post, params, publish: false)
    end

    {:ok, v2} = Publishing.read_post_by_uuid(ctx.uuid, nil, 2)
    save.(v2, %{"description" => "OLD"})
    {:ok, stale} = Publishing.read_post_by_uuid(ctx.uuid, nil, 2)
    save.(v2, %{"description" => "NEW"})

    save.(stale, %{"title" => "Other"})
    assert DBStorage.get_version(ctx.uuid, 2).data["description"] == "NEW"
  end
end
