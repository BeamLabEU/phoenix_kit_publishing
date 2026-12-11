defmodule PhoenixKit.Modules.Publishing.Web.EditorStatusRowTest do
  @moduledoc """
  The editor's status row (`Editor.Status`): the pill above the title in
  the status colours, its menu per state, and the dialogs — Publish now,
  Schedule (the live version stays live until the scheduled time),
  Unpublish, Archive, Cancel (saves nothing), and a collaborator's change
  disabling the confirm. Also the settings drawer and the at-a-glance line.
  """

  use PhoenixKitPublishing.LiveCase, async: false
  use Oban.Testing, repo: PhoenixKitPublishing.Test.Repo

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.PublishingPost
  alias PhoenixKit.Modules.Publishing.ScheduledRelease
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKit.Modules.Publishing.Web.Editor
  alias PhoenixKit.Modules.Publishing.Web.Editor.Status
  alias PhoenixKit.Settings
  alias PhoenixKitPublishing.Test.Repo, as: TestRepo

  @ann "019cce93-0000-7000-8000-0000000e5aa1"
  @ben "019cce93-0000-7000-8000-0000000e5bb2"

  setup do
    start_supervised!({Oban, repo: TestRepo, testing: :manual, queues: false, plugins: false})

    for {uuid, email, name} <- [
          {@ann, "ann-status@example.com", "Ann"},
          {@ben, "ben-status@example.com", "Ben"}
        ] do
      TestRepo.query!(
        """
        INSERT INTO phoenix_kit_users (uuid, email, first_name, hashed_password, inserted_at, updated_at)
        VALUES ($1::uuid, $2, $3, 'x', now(), now())
        ON CONFLICT (email) DO NOTHING
        """,
        [Ecto.UUID.dump!(uuid), email, name]
      )
    end

    {:ok, _} = Settings.update_setting("time_zone", "0")
    :ok
  end

  defp group!(mode) do
    {:ok, group} =
      Groups.add_group("st-#{mode}-#{System.unique_integer([:positive])}", mode: mode)

    group["slug"]
  end

  defp post!(slug, attrs \\ %{}) do
    {:ok, post} =
      Posts.create_post(slug, Map.merge(%{title: "Status row", content: "Body."}, attrs))

    post
  end

  defp date_post!(slug, date, time) do
    post = post!(slug)
    repo = PhoenixKit.RepoHelper.repo()

    repo.get_by(PublishingPost, uuid: post[:uuid])
    |> Ecto.Changeset.change(post_date: date, post_time: time)
    |> repo.update!()

    post
  end

  defp open(slug, post, version \\ 1, user \\ @ann, custom_fields \\ %{}) do
    email = if user == @ann, do: "ann-status@example.com", else: "ben-status@example.com"

    {:ok, view, _} =
      build_conn()
      |> put_test_scope(fake_scope(user_uuid: user, email: email, custom_fields: custom_fields))
      |> live("/admin/publishing/#{slug}/#{post[:uuid]}/edit?v=#{version}")

    _ = render(view)
    view
  end

  defp menu(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#status-menu-items [data-status-action]")
    |> LazyHTML.attribute("data-status-action")
  end

  # Confirm, then answer Leaf's flush (a live document then has the room
  # write the body before the action runs).
  defp confirm(view, params \\ %{}) do
    render_submit(view, "status_dialog_confirm", params)

    case assigns_of(view).pending_after_flush do
      {ref, _} ->
        send(
          view.pid,
          {:leaf_flushed,
           %{editor_id: "content-editor", ref: ref, markdown: "Body.", html: "", dirty: false}}
        )

        wait_until(fn -> assigns_of(view).pending_after_flush == nil end)

      nil ->
        :ok
    end

    render(view)
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("timed out")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  defp assigns_of(view), do: :sys.get_state(view.pid).socket.assigns

  defp active_number(uuid) do
    post = DBStorage.get_post_by_uuid(uuid)

    Enum.find_value(DBStorage.list_versions(uuid), fn v ->
      if v.uuid == post.active_version_uuid, do: v.version_number
    end)
  end

  defp wall(minutes) do
    DateTime.utc_now()
    |> DateTime.add(minutes * 60)
    |> Constants.to_site_wall()
    |> DateTime.to_naive()
    |> NaiveDateTime.to_iso8601()
    |> String.slice(0, 16)
  end

  describe "the row per state" do
    test "a draft: amber pill, Publish… beside it, Schedule only in timestamp mode" do
      slug = group!("timestamp")
      view = open(slug, post!(slug))

      assert has_element?(
               view,
               "#editor-status-row[data-status=draft] #status-pill.btn-warning",
               "Draft"
             )

      assert has_element?(view, "#status-publish-button", "Publish…")
      assert menu(view) == ~w(publish schedule archive)

      slug_group = group!("slug")
      slug_view = open(slug_group, post!(slug_group, %{slug: "a-slug"}))
      assert menu(slug_view) == ~w(publish archive)
    end

    test "the row sits above the title, outside the settings" do
      slug = group!("timestamp")
      view = open(slug, post!(slug))
      html = render(view)

      [row, title] =
        for id <- ["editor-status-row", "title-input"] do
          :binary.match(html, ~s(id="#{id}")) |> elem(0)
        end

      assert row < title
      refute has_element?(view, "#editor-settings #editor-status-row")
      refute has_element?(view, "#post-status-select")
    end

    test "published: green pill with the date it went live, Unpublish and Archive" do
      slug = group!("timestamp")
      post = date_post!(slug, ~D[2026-03-03], ~T[10:00:00])
      :ok = Versions.publish_version(slug, post[:uuid], 1)
      view = open(slug, post)

      assert has_element?(view, "#status-pill.btn-success", "Published · live since")
      refute has_element?(view, "#status-publish-button")
      assert menu(view) == ~w(unpublish archive)
    end

    test "scheduled (dated ahead): blue pill with the time on the site's clock" do
      {:ok, _} = Settings.update_setting("time_zone", "2")
      slug = group!("timestamp")
      date = Date.add(Date.utc_today(), 10)
      post = date_post!(slug, date, ~T[18:00:00])
      :ok = Versions.publish_version(slug, post[:uuid], 1)
      view = open(slug, post)

      # The site's clock, as stored: never shifted by the zone again.
      assert has_element?(view, "#editor-status-row[data-status=scheduled] #status-pill.btn-info")
      pill = view |> element("#status-pill") |> render()
      assert pill =~ "Scheduled for"
      assert pill =~ "18:00"
      refute pill =~ "20:00"
      assert has_element?(view, "#status-publish-button", "Publish now…")
      assert menu(view) == ~w(publish_now reschedule cancel_schedule archive)
    end

    test "archived: grey pill, Publish… and Move to draft" do
      slug = group!("slug")
      post = post!(slug, %{slug: "arch"})
      {:ok, read} = Posts.read_post_by_uuid(post[:uuid], nil, 1)
      {:ok, _} = Posts.update_post(slug, read, %{"status" => "archived"}, publish: false)
      view = open(slug, post)

      assert has_element?(view, "#status-pill.btn-neutral", "Archived")
      assert menu(view) == ~w(publish to_draft)
    end
  end

  describe "the publish dialog" do
    test "Cancel saves nothing, and opening the menu saves nothing" do
      slug = group!("timestamp")
      post = post!(slug)
      view = open(slug, post)

      render_change(view, "update_meta", %{"title" => "Changed", "_target" => ["title"]})
      html = render_click(view, "status_action", %{"action" => "publish"})
      assert html =~ "Publish v1"
      assert has_element?(view, "#status-dialog-confirm", "Publish now")

      render_click(view, "status_dialog_cancel", %{})
      refute has_element?(view, "#status-dialog")
      assert DBStorage.get_version(post[:uuid], 1).status == "draft"
      {:ok, stored} = Posts.read_post_by_uuid(post[:uuid], nil, 1)
      assert stored.metadata.title == "Status row"
    end

    test "Publish now saves the content and publishes: v2 live, v1 archived" do
      slug = group!("timestamp")
      post = date_post!(slug, ~D[2026-03-03], ~T[10:00:00])
      :ok = Versions.publish_version(slug, post[:uuid], 1)
      {:ok, _} = Versions.create_version_from(slug, post[:uuid], 1)
      view = open(slug, post, 2)

      render_change(view, "update_meta", %{"title" => "Second take", "_target" => ["title"]})
      html = render_click(view, "status_action", %{"action" => "publish"})
      assert html =~ "Publishing v2 will archive live v1."
      assert has_element?(view, "[data-check=archives-live] a", "View v1")

      html = confirm(view)

      assert active_number(post[:uuid]) == 2
      assert DBStorage.get_version(post[:uuid], 1).status == "archived"
      {:ok, stored} = Posts.read_post_by_uuid(post[:uuid], nil, 2)
      assert stored.metadata.title == "Second take"
      assert html =~ "v2 is live. v1 archived."
      refute has_element?(view, "#status-dialog")
      assert has_element?(view, "#status-pill.btn-success")
    end

    test "scheduling v2 keeps live v1 public until v2's time" do
      slug = group!("timestamp")
      post = date_post!(slug, ~D[2026-03-03], ~T[10:00:00])
      :ok = Versions.publish_version(slug, post[:uuid], 1)
      {:ok, _} = Versions.create_version_from(slug, post[:uuid], 1)
      view = open(slug, post, 2)

      render_click(view, "status_action", %{"action" => "publish"})
      html = render_change(view, "status_dialog_change", %{"when" => "schedule"})
      assert html =~ "Date and time (UTC)"
      refute html =~ "Publication Date & Time"
      assert html =~ "v1 stays live until then"

      at = wall(180)
      render_change(view, "status_dialog_change", %{"when" => "schedule", "at" => at})
      assert has_element?(view, "#status-dialog-confirm", "Schedule for #{Status.stamp_text(at)}")

      html = confirm(view, %{"when" => "schedule", "at" => at})

      assert active_number(post[:uuid]) == 1
      assert DBStorage.get_version(post[:uuid], 1).status == "published"
      assert ScheduledRelease.scheduled_at(DBStorage.get_version(post[:uuid], 2)) == at
      stored = DBStorage.get_post_by_uuid(post[:uuid])
      assert {stored.post_date, stored.post_time} == {~D[2026-03-03], ~T[10:00:00]}

      assert_enqueued(worker: ScheduledRelease.Worker, args: %{"version" => 2, "stamp" => at})
      assert html =~ "v1 stays live until then."
      assert has_element?(view, "#editor-status-row[data-status=scheduled]")
      assert menu(view) == ~w(publish_now reschedule cancel_schedule archive)

      # Cancel the schedule: back to a draft, v1 untouched.
      render_click(view, "status_action", %{"action" => "cancel_schedule"})
      confirm(view)
      assert ScheduledRelease.scheduled_at(DBStorage.get_version(post[:uuid], 2)) == nil
      assert active_number(post[:uuid]) == 1
      assert has_element?(view, "#editor-status-row[data-status=draft]")
    end

    test "scheduling with nothing live dates the post ahead (the address follows)" do
      slug = group!("timestamp")
      post = post!(slug)
      view = open(slug, post)
      at = wall(24 * 60)

      render_click(view, "status_action", %{"action" => "schedule"})
      confirm(view, %{"when" => "schedule", "at" => at})

      stored = DBStorage.get_post_by_uuid(post[:uuid])

      assert Date.to_iso8601(stored.post_date) <>
               "T" <> String.slice(Time.to_iso8601(stored.post_time), 0, 5) == at

      assert DBStorage.get_version(post[:uuid], 1).status == "published"
      assert has_element?(view, "#editor-status-row[data-status=scheduled]")

      # A later save keeps the schedule.
      render_change(view, "update_meta", %{"title" => "Retitled", "_target" => ["title"]})
      _ = render_click(view, "save", %{})
      stored = DBStorage.get_post_by_uuid(post[:uuid])

      assert Date.to_iso8601(stored.post_date) <>
               "T" <> String.slice(Time.to_iso8601(stored.post_time), 0, 5) == at
    end

    test "the schedule input is the site's clock, labelled with its zone, never shifted" do
      {:ok, _} = Settings.update_setting("time_zone", "Europe/Tallinn")
      slug = group!("timestamp")
      view = open(slug, post!(slug))

      render_click(view, "status_action", %{"action" => "schedule"})

      html =
        render_change(view, "status_dialog_change", %{
          "when" => "schedule",
          "at" => "2030-01-05T18:00"
        })

      assert html =~ "Date and time (Europe/Tallinn)"
      assert has_element?(view, ~s(input[name="at"][value="2030-01-05T18:00"]))
      confirm_button = view |> element("#status-dialog-confirm") |> render()
      assert confirm_button =~ "18:00"
      refute confirm_button =~ "20:00"
    end

    test "a scheduled time in a non-UTC zone: the address is the wall clock, the version the instant" do
      {:ok, _} = Settings.update_setting("time_zone", "Europe/Tallinn")
      slug = group!("timestamp")
      post = post!(slug)
      view = open(slug, post)

      render_click(view, "status_action", %{"action" => "schedule"})
      confirm(view, %{"when" => "schedule", "at" => "2030-01-05T18:00"})

      stored = DBStorage.get_post_by_uuid(post[:uuid])
      assert {stored.post_date, stored.post_time} == {~D[2030-01-05], ~T[18:00:00]}
      # Tallinn is UTC+2 in January.
      assert DBStorage.get_version(post[:uuid], 1).published_at == ~U[2030-01-05 16:00:00Z]
    end

    test "a slug post's displayed date is typed and shown on the site's clock" do
      {:ok, _} = Settings.update_setting("time_zone", "-5")
      slug = group!("slug")
      post = post!(slug, %{slug: "zoned-display"})
      view = open(slug, post)

      render_click(view, "status_action", %{"action" => "publish"})
      confirm(view, %{"display_at" => "2026-02-10T09:30"})

      assert DBStorage.get_version(post[:uuid], 1).published_at == ~U[2026-02-10 14:30:00Z]

      # Reopened, the field shows the wall clock it was typed in.
      view = open(slug, post)
      assert has_element?(view, ~s(input[name="published_at"][value="2026-02-10T09:30"]))
    end

    test "a time in the past is refused in the dialog" do
      slug = group!("timestamp")
      view = open(slug, post!(slug))

      render_click(view, "status_action", %{"action" => "schedule"})
      render_submit(view, "status_dialog_confirm", %{"when" => "schedule", "at" => wall(-60)})
      assert has_element?(view, "#status-dialog-error", "Pick a time later than now.")
      assert DBStorage.get_version(assigns_of(view).post.uuid, 1).status == "draft"
    end

    test "a slug-mode group gets a displayed date, never a schedule" do
      slug = group!("slug")
      view = open(slug, post!(slug, %{slug: "sluggy"}))

      html = render_click(view, "status_action", %{"action" => "publish"})
      assert has_element?(view, "#status-dialog-display-at")
      refute has_element?(view, "input[name=when]")
      assert html =~ "Displayed publication date (UTC)"
    end
  end

  describe "taking a version down" do
    setup do
      slug = group!("timestamp")
      post = date_post!(slug, ~D[2026-03-03], ~T[10:00:00])
      :ok = Versions.publish_version(slug, post[:uuid], 1)
      %{slug: slug, post: post}
    end

    test "Unpublish: a red confirm with the verb; the post leaves the site", ctx do
      view = open(ctx.slug, ctx.post)

      html = render_click(view, "status_action", %{"action" => "unpublish"})
      assert html =~ "leaves the public site"
      assert has_element?(view, "#status-dialog-confirm.btn-error", "Unpublish")

      html = confirm(view)
      assert DBStorage.get_post_by_uuid(ctx.post[:uuid]).active_version_uuid == nil
      assert DBStorage.get_version(ctx.post[:uuid], 1).status == "draft"
      assert html =~ "v1 is no longer public."
      assert has_element?(view, "#editor-status-row[data-status=draft]")
    end

    test "Archive the live version", ctx do
      view = open(ctx.slug, ctx.post)

      render_click(view, "status_action", %{"action" => "archive"})
      assert has_element?(view, "#status-dialog-confirm.btn-error", "Archive")
      confirm(view)

      assert DBStorage.get_post_by_uuid(ctx.post[:uuid]).active_version_uuid == nil
      assert DBStorage.get_version(ctx.post[:uuid], 1).status == "archived"
      assert has_element?(view, "#editor-status-row[data-status=archived]")
    end

    test "a colleague's change while the dialog is open disables the confirm", ctx do
      ann = open(ctx.slug, ctx.post, 1, @ann)
      ben = open(ctx.slug, ctx.post, 1, @ben)

      render_click(ann, "status_action", %{"action" => "archive"})
      render_click(ben, "status_action", %{"action" => "unpublish"})
      confirm(ben)
      assert DBStorage.get_version(ctx.post[:uuid], 1).status == "draft"

      _ = render(ann)
      assert has_element?(ann, "#status-dialog-stale", "changed this post's status")
      assert has_element?(ann, "#status-dialog-confirm[disabled]")

      # Confirming anyway changes nothing: the server's state wins.
      render_submit(ann, "status_dialog_confirm", %{})
      assert DBStorage.get_version(ctx.post[:uuid], 1).status == "draft"
    end

    test "a change nobody announced is caught on confirm", ctx do
      view = open(ctx.slug, ctx.post)
      render_click(view, "status_action", %{"action" => "archive"})

      :ok =
        Publishing.unpublish_post(ctx.slug, ctx.post[:uuid], target_status: "draft")

      render_submit(view, "status_dialog_confirm", %{})
      assert has_element?(view, "#status-dialog-stale")
      assert DBStorage.get_version(ctx.post[:uuid], 1).status == "draft"
    end
  end

  describe "older versions" do
    test "keep the old restriction: publish over the live one, or archive" do
      assert Status.menu_actions(%{state: :draft, timestamp?: true}, true) == [:publish, :archive]
    end
  end

  describe "the settings drawer and the at-a-glance line" do
    test "the gear opens it with every section; Escape and X close it" do
      slug = group!("slug")
      view = open(slug, post!(slug, %{slug: "drawer-post"}))

      assert has_element?(view, "#settings-toggle[aria-expanded=false]")
      assert has_element?(view, "#editor-settings.hidden")

      render_click(view, "toggle_settings", %{})
      refute has_element?(view, "#editor-settings.hidden")
      assert has_element?(view, "#settings-toggle[aria-expanded=true]")

      for id <- ~w(settings-url settings-display settings-version settings-custom-fields
                   settings-audio og-overrides settings-access) do
        assert has_element?(view, "#editor-settings ##{id}")
      end

      assert has_element?(view, "#settings-url #slug-input")
      assert has_element?(view, "#settings-display #post-featured-checkbox")
      assert has_element?(view, "#settings-version #post-version-label")

      render_keydown(view, "close_settings", %{"key" => "Escape"})
      assert has_element?(view, "#editor-settings.hidden")

      render_click(view, "open_settings", %{})
      render_click(view, "close_settings", %{})
      assert has_element?(view, "#editor-settings.hidden")
    end

    test "Escape meant for a dialog leaves the drawer open" do
      slug = group!("slug")
      view = open(slug, post!(slug, %{slug: "esc-post"}))
      render_click(view, "open_settings", %{})
      render_click(view, "status_action", %{"action" => "publish"})

      render_keydown(view, "close_settings", %{"key" => "Escape"})
      refute has_element?(view, "#editor-settings.hidden")
    end

    test "the open state is remembered for the person" do
      slug = group!("slug")
      post = post!(slug, %{slug: "remember-post"})
      view = open(slug, post)
      render_click(view, "open_settings", %{})

      if Code.ensure_loaded?(PhoenixKit.Users.Auth) and
           function_exported?(PhoenixKit.Users.Auth, :merge_user_custom_fields, 3) do
        %{rows: [[fields]]} =
          TestRepo.query!("SELECT custom_fields FROM phoenix_kit_users WHERE uuid = $1::uuid", [
            Ecto.UUID.dump!(@ann)
          ])

        assert fields[Editor.settings_open_key()] == true

        # Reopened (the session loads the stored fields): wide screens get it
        # back, a phone doesn't open covered by the full-screen sheet; the
        # phone gear opens the sheet.
        view = open(slug, post, 1, @ann, fields)
        assert has_element?(view, "#editor-settings.max-xl\\:hidden")
        assert has_element?(view, "#settings-toggle[aria-expanded=true]")
        assert has_element?(view, "#settings-toggle-sheet[aria-expanded=false]")

        render_click(view, "toggle_settings_sheet", %{})
        refute has_element?(view, "#editor-settings.max-xl\\:hidden")
        refute has_element?(view, "#editor-settings.hidden")

        render_click(view, "toggle_settings_sheet", %{})
        assert has_element?(view, "#editor-settings.hidden")
      end
    end

    test "the drawer's buttons show the outcome at the click, not a round trip later" do
      slug = group!("slug")
      view = open(slug, post!(slug, %{slug: "instant-post"}))
      html = render(view)

      # Each control carries the temporary class next to its push; the
      # server's answer then sets the same state for good.
      assert html =~ ~s(id="settings-toggle")
      assert [_ | _] = Regex.scan(~r/id="settings-toggle"[^>]*phx-click="[^"]*!block/, html)

      render_click(view, "toggle_settings", %{})
      html = render(view)
      assert html =~ ~r/id="settings-toggle"[^>]*phx-click="[^"]*!hidden/
    end

    test "the warning dot is explained inside the section it marks" do
      slug = group!("slug")
      view = open(slug, post!(slug, %{slug: "dot-post"}))
      assert has_element?(view, "#settings-attention-dot")

      assert has_element?(
               view,
               "#og-overrides #settings-share-image-missing",
               "No image for link previews"
             )
    end

    test "on a phone the sheet sits above the site header, so Done is reachable" do
      slug = group!("slug")
      view = open(slug, post!(slug, %{slug: "sheet-post"}))
      assert has_element?(view, "#editor-settings.z-\\[60\\]")
    end

    test "the at-a-glance line shows the address and a featured chip" do
      slug = group!("slug")
      post = post!(slug, %{slug: "glance-post"})
      view = open(slug, post)

      assert has_element?(view, "#editor-glance-path[title$='/#{slug}/glance-post']")
      refute has_element?(view, "#editor-glance-featured")

      render_change(view, "update_meta", %{"featured" => "true", "_target" => ["featured"]})
      assert has_element?(view, "#editor-glance-featured", "Featured")

      render_click(view, "open_settings", %{})
      refute has_element?(view, "#editor-settings.hidden")
    end
  end
end
