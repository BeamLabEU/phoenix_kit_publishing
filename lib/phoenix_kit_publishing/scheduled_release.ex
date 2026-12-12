defmodule PhoenixKit.Modules.Publishing.ScheduledRelease do
  @moduledoc """
  A version that replaces the live one at a set time.

  A timestamp-mode post is scheduled by its date and time (`post_date` /
  `post_time`, the site's wall clock): the post is held back on every read
  while that moment is ahead (`Constants.scheduled_ahead?/1`). That works for
  a post nobody can read yet, and it is the whole post: moving the date of a
  post whose v3 is live hid v3 too, and publishing v4 archived v3 at once, so
  a post that had been public vanished until v4's time.

  So while another version of the post is public, scheduling a version does
  not touch the post. The version keeps its status (a draft) and carries its
  release time in its own `data`:

    * `"scheduled_at"` — `"YYYY-MM-DDTHH:MM"`, the site's wall clock, like
      the post's date and time;
    * `"scheduled_by"` — the uuid of whoever scheduled it, the actor of the
      release.

  The live version stays public at its URL. At the release time the version
  is published (`Versions.publish_version/4`, which archives the live one in
  the same transaction and drops the two keys): the post keeps its date, so
  its URL does not move. No migration: `data` is the version's JSONB.

  The swap is a write, so something has to run it. Three paths, each of them
  enough on its own, all through `release_due/2`:

    * an Oban job (`ScheduledRelease.Worker`, queue `:default`) inserted
      for the release time — the punctual path;
    * the public post page: a read of a post whose map carries a due release
      (`version_schedules`, from the versions the read loads anyway) releases
      it before the page is built — no query when nothing is due;
    * the editor, on loading the post.

  A release publishes the version only if it is still a draft carrying the
  time being released, checked inside the publish's own transaction under
  the post's row lock (`Versions.publish_version/4`'s `:release_of`), and
  the publish drops the marker in that same transaction. So two paths that
  run at once publish it once, an older release can never land after a
  newer one, and a version published, archived or rescheduled in the
  meantime is left alone. A job carries the time it was inserted for, does
  nothing when the version no longer carries it, and waits (snoozes) when
  that time is still ahead on the site's clock (the zone changed since).

  A release that cannot publish for good (no primary title, the post in the
  trash, the version archived) drops the marker and logs it, so it is not
  retried on every read; one that failed otherwise keeps it and is retried.

  A version scheduled while no other version is public still goes the old
  way (date and time moved, version published): nothing is taken away from
  readers then, and the post's URL is its scheduled moment.
  """

  alias PhoenixKit.Modules.Publishing.ActivityLog
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.PublishingVersion
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub
  alias PhoenixKit.Modules.Publishing.Versions

  require Logger

  @worker PhoenixKit.Modules.Publishing.ScheduledRelease.Worker
  # Reasons a release can never succeed: retrying them on every read is noise.
  @spent [:title_required, :post_trashed, :no_active_version, :not_a_draft, :superseded]
  @stamp ~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}\z/

  @doc """
  Sets `version` of the post to replace the live version at `stamp`
  (`"YYYY-MM-DDTHH:MM"` on the site's clock) and queues the release job.
  Refuses a stamp that is not ahead of now (`:schedule_in_past`) or not of
  that shape (`:invalid_published_at`). Only a newer draft of a post
  with a live version can be scheduled this way.
  """
  @spec schedule(String.t(), String.t(), pos_integer(), String.t(), keyword()) ::
          :ok | {:error, atom()}
  def schedule(group_slug, post_uuid, version_number, stamp, opts \\ []) do
    with :ok <- valid_stamp(stamp),
         :ok <- ahead(stamp) do
      repo = PhoenixKit.RepoHelper.repo()

      result =
        repo.transaction(fn ->
          post = lock_post!(repo, group_slug, post_uuid)
          mark(repo, post, version_number, stamp, opts)
        end)

      case result do
        {:ok, :ok} ->
          enqueue(post_uuid, version_number, stamp)
          changed(group_slug, post_uuid, version_number, "publishing.version.scheduled", opts)
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp lock_post!(repo, group_slug, post_uuid) do
    post = DBStorage.lock_post_row!(repo, post_uuid) || repo.rollback(:not_found)

    unless match?(%{slug: ^group_slug}, DBStorage.get_group(post.group_uuid)),
      do: repo.rollback(:not_found)

    post
  end

  # A take-down or publish can win the lock after the dialog checked
  # the post. Never re-arm a release it just cancelled.
  defp draft_to_schedule!(repo, post, version_number) do
    if post.trashed_at, do: repo.rollback(:post_trashed)
    live = DBStorage.get_active_version(post) || repo.rollback(:no_active_version)
    version = DBStorage.get_version(post.uuid, version_number) || repo.rollback(:not_found)

    if live.uuid == version.uuid, do: repo.rollback(:already_live)
    if version.status != Constants.status_draft(), do: repo.rollback(:invalid_status)
    if live.version_number > version.version_number, do: repo.rollback(:version_moved)
    version
  end

  defp mark(repo, post, version_number, stamp, opts) do
    version = draft_to_schedule!(repo, post, version_number)

    data =
      (version.data || %{})
      |> Map.put("scheduled_at", stamp)
      |> put_by(ActivityLog.actor_uuid(opts))

    case DBStorage.update_version(version, %{data: data}) do
      {:ok, _} -> :ok
      {:error, reason} -> repo.rollback(reason)
    end
  end

  @doc """
  Drops a pending release of `version`. `:ok` when it had none either.
  """
  @spec cancel(String.t(), String.t(), pos_integer(), keyword()) :: :ok | {:error, atom()}
  def cancel(group_slug, post_uuid, version_number, opts \\ []) do
    repo = PhoenixKit.RepoHelper.repo()

    result =
      repo.transaction(fn ->
        lock_post!(repo, group_slug, post_uuid)
        claim(DBStorage.get_version(post_uuid, version_number), nil)
      end)

    case result do
      {:ok, {:claimed, _by}} ->
        changed(group_slug, post_uuid, version_number, "publishing.version.unscheduled", opts)
        :ok

      {:ok, :none} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Whether a post map (`Mapper.to_post_map/6`) carries a release whose time
  has come. Reads no database.
  """
  @spec due?(map(), DateTime.t()) :: boolean()
  def due?(post, now \\ DateTime.utc_now())

  def due?(%{version_schedules: schedules}, now) when map_size(schedules) > 0 do
    tz = Constants.site_tz()
    Enum.any?(schedules, fn {_n, stamp} -> stamp_due?(stamp, now, tz) end)
  end

  def due?(_post, _now), do: false

  @doc """
  Publishes every version of the post whose release time has come, oldest
  time first (the newest ends up live). Answers the version numbers it
  published.
  """
  @spec release_due(String.t(), DateTime.t()) :: [pos_integer()]
  def release_due(post_uuid, now \\ DateTime.utc_now()) do
    tz = Constants.site_tz()

    post_uuid
    |> DBStorage.list_versions()
    |> Enum.map(&{scheduled_at(&1), &1.version_number})
    |> Enum.filter(fn {stamp, _number} -> is_binary(stamp) and stamp_due?(stamp, now, tz) end)
    |> Enum.sort()
    |> Enum.flat_map(fn {stamp, number} ->
      if release(post_uuid, number, stamp) == :ok, do: [number], else: []
    end)
  end

  @doc """
  Releases `version` if it is still a draft carrying `stamp`: publishes it,
  attributed to whoever scheduled it. `:skipped` when the version no longer
  waits for that time (or cannot be released for good — the marker is then
  dropped).
  """
  @spec release(String.t(), pos_integer(), String.t()) :: :ok | :skipped | {:error, term()}
  def release(post_uuid, version_number, stamp) do
    with %{group: %{slug: group_slug}} <- DBStorage.get_post_by_uuid(post_uuid, [:group]),
         %{} = version <- DBStorage.get_version(post_uuid, version_number),
         ^stamp <- scheduled_at(version) do
      by = version.data["scheduled_by"]
      opts = [actor_uuid: by, release_of: stamp]

      group_slug
      |> Versions.publish_version(post_uuid, version_number, opts)
      |> released(post_uuid, version_number, stamp)
    else
      _ -> :skipped
    end
  end

  defp released(:ok, _post_uuid, _version_number, _stamp), do: :ok

  defp released({:error, reason}, _post_uuid, _version_number, _stamp)
       when reason in [:not_scheduled, :not_found, :version_not_found],
       do: :skipped

  defp released({:error, reason}, post_uuid, version_number, stamp) when reason in @spent do
    drop(post_uuid, version_number, stamp)

    Logger.warning(
      "[Publishing] scheduled release of v#{version_number} dropped: #{inspect(reason)}"
    )

    if reason == :title_required, do: {:error, reason}, else: :skipped
  end

  defp released({:error, reason} = error, _post_uuid, version_number, _stamp) do
    Logger.warning(
      "[Publishing] scheduled release of v#{version_number} failed: #{inspect(reason)}"
    )

    error
  end

  @doc """
  What a release job for `stamp` does now: `:gone` when the version no
  longer carries it, `{:wait, seconds}` while its time is still ahead,
  `:due` once it has come.
  """
  @spec job_step(String.t(), pos_integer(), String.t(), DateTime.t()) ::
          :gone | :due | {:wait, pos_integer()}
  def job_step(post_uuid, version_number, stamp, now \\ DateTime.utc_now()) do
    with %{} = version <- DBStorage.get_version(post_uuid, version_number),
         ^stamp <- scheduled_at(version),
         %DateTime{} = at <- instant(stamp) do
      if DateTime.compare(at, now) == :gt,
        do: {:wait, max(DateTime.diff(at, now), 1)},
        else: :due
    else
      _ -> :gone
    end
  end

  @doc "The pending release time of a version row (`\"YYYY-MM-DDTHH:MM\"`), or nil."
  @spec scheduled_at(PublishingVersion.t() | map()) :: String.t() | nil
  def scheduled_at(%{data: %{"scheduled_at" => stamp}}) when is_binary(stamp), do: stamp
  def scheduled_at(_version), do: nil

  @doc "A stamp read back as the true UTC instant it names on the site's clock."
  @spec instant(String.t(), String.t()) :: DateTime.t() | nil
  def instant(stamp, tz \\ Constants.site_tz()) do
    case NaiveDateTime.from_iso8601(stamp <> ":00") do
      {:ok, naive} ->
        Constants.from_site_wall(NaiveDateTime.to_date(naive), NaiveDateTime.to_time(naive), tz)

      _ ->
        nil
    end
  end

  # --- internals ---------------------------------------------------------------------

  defp claim(nil, _stamp), do: :none

  defp claim(version, stamp) do
    current = scheduled_at(version)

    if is_binary(current) and (is_nil(stamp) or current == stamp) do
      data = Map.drop(version.data, ["scheduled_at", "scheduled_by"])

      case DBStorage.update_version(version, %{data: data}) do
        {:ok, _} -> {:claimed, version.data["scheduled_by"]}
        {:error, reason} -> PhoenixKit.RepoHelper.repo().rollback(reason)
      end
    else
      :none
    end
  end

  # A release that can never publish: the marker goes, under the post lock,
  # if it is still the one being released.
  defp drop(post_uuid, version_number, stamp) do
    repo = PhoenixKit.RepoHelper.repo()

    repo.transaction(fn ->
      DBStorage.lock_post_row!(repo, post_uuid) || repo.rollback(:not_found)
      claim(DBStorage.get_version(post_uuid, version_number), stamp)
    end)
  end

  defp stamp_due?(stamp, now, tz) do
    case instant(stamp, tz) do
      %DateTime{} = at -> DateTime.compare(at, now) != :gt
      nil -> false
    end
  end

  defp valid_stamp(stamp) when is_binary(stamp) do
    if Regex.match?(@stamp, stamp) and instant(stamp) != nil,
      do: :ok,
      else: {:error, :invalid_published_at}
  end

  defp valid_stamp(_stamp), do: {:error, :invalid_published_at}

  defp ahead(stamp) do
    if DateTime.compare(instant(stamp), DateTime.utc_now()) == :gt,
      do: :ok,
      else: {:error, :schedule_in_past}
  end

  defp put_by(data, by) when is_binary(by), do: Map.put(data, "scheduled_by", by)
  defp put_by(data, _by), do: Map.delete(data, "scheduled_by")

  defp changed(group_slug, post_uuid, version_number, action, opts) do
    PublishingPubSub.broadcast_post_status_changed(group_slug, %{uuid: post_uuid})

    ActivityLog.log_manual(
      action,
      ActivityLog.actor_uuid(opts),
      "publishing_version",
      post_uuid,
      %{
        "group_slug" => group_slug,
        "post_uuid" => post_uuid,
        "version_number" => version_number
      },
      opts
    )
  end

  # Best effort, like every optional seam: without Oban the release still
  # happens on the post's next public read or editor load.
  defp enqueue(post_uuid, version_number, stamp) do
    if Code.ensure_loaded?(Oban) and function_exported?(Oban, :insert, 1) do
      args = %{"post_uuid" => post_uuid, "version" => version_number, "stamp" => stamp}

      changeset =
        @worker.new(args,
          scheduled_at: instant(stamp),
          # One pending job per release; a finished one does not block the
          # same time being set again.
          unique: [
            period: :infinity,
            keys: [:post_uuid, :version, :stamp],
            states: [:available, :scheduled, :executing, :retryable]
          ]
        )

      case Oban.insert(changeset) do
        {:ok, _job} ->
          :ok

        {:error, reason} ->
          Logger.debug("[Publishing] scheduled release not queued: #{inspect(reason)}")
      end
    end

    :ok
  rescue
    error ->
      Logger.debug("[Publishing] scheduled release not queued: #{Exception.message(error)}")
      :ok
  catch
    kind, _reason ->
      Logger.debug("[Publishing] scheduled release not queued (#{kind})")
      :ok
  end
end

defmodule PhoenixKit.Modules.Publishing.ScheduledRelease.Worker do
  @moduledoc """
  Releases a scheduled version at its time (`ScheduledRelease.release/3`).
  A job whose version no longer carries the time it was queued for (it was
  published, rescheduled or cancelled since) does nothing; one that runs
  before that time on the site's clock (the zone changed since it was
  queued) waits until then.
  """

  use Oban.Worker, queue: :default, max_attempts: 3

  alias PhoenixKit.Modules.Publishing.ScheduledRelease

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"post_uuid" => uuid, "version" => version, "stamp" => stamp}})
      when is_binary(uuid) and is_integer(version) and is_binary(stamp) do
    case ScheduledRelease.job_step(uuid, version, stamp) do
      :gone -> :ok
      {:wait, seconds} -> {:snooze, seconds}
      :due -> run(uuid, version, stamp)
    end
  end

  def perform(_job), do: :ok

  defp run(uuid, version, stamp) do
    case ScheduledRelease.release(uuid, version, stamp) do
      {:error, :title_required} -> :ok
      {:error, reason} -> {:error, reason}
      _ -> :ok
    end
  end
end
