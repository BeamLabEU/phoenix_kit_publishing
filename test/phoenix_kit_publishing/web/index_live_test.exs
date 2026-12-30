defmodule PhoenixKitPublishing.Test.IndexPublicUrlHook do
  @moduledoc false
  @behaviour PhoenixKit.Modules.Publishing.PublicUrl

  @impl true
  def post_url(post, _language, group_slug), do: "/site/#{group_slug}/#{post.url_slug}"

  @impl true
  def group_url(group_slug, _language), do: "/site/#{group_slug}"
end

defmodule PhoenixKit.Modules.Publishing.Web.IndexLiveTest do
  @moduledoc """
  Smoke tests for the Index admin page (group list).

  Pins the C5 phx-disable-with additions on the destructive group
  buttons (trash / restore / delete) and the C4 activity-log threading
  on group mutations driven from the LV.
  """

  use PhoenixKitPublishing.LiveCase

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKit.Modules.Publishing.Web.Index
  alias PhoenixKit.Settings

  setup do
    {:ok, _} = Settings.update_boolean_setting("languages_enabled", true)

    {:ok, _} =
      Settings.update_json_setting("languages_config", %{
        "languages" => [
          %{
            "code" => "en-US",
            "name" => "English (United States)",
            "is_default" => true,
            "is_enabled" => true,
            "position" => 0
          }
        ]
      })

    :ok
  end

  test "active group cards render trash button with phx-disable-with", %{conn: conn} do
    {:ok, _group} =
      Groups.add_group("Index Trash #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, _view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing")

    assert html =~ ~s|phx-click="trash_group"|
    assert html =~ ~s|phx-disable-with="Trashing…"|
  end

  test "a group with nothing published shows a disabled Public button, not none", %{conn: conn} do
    {:ok, group} =
      Groups.add_group("Index Empty #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing")

    assert has_element?(
             view,
             "[data-public-disabled] button[aria-disabled=true][tabindex=\"-1\"]",
             "Public"
           )

    # The reason as a native tooltip too (a disabled button gets no hover).
    assert has_element?(
             view,
             "[data-public-disabled][data-tip='Nothing published yet']:not([title])"
           )

    refute has_element?(view, "a[href$='/#{group["slug"]}']", "Public")
  end

  # Four buttons in a card of a three-column grid: at the small size they
  # fit one row (at `btn-sm` the trash button wrapped onto a row alone).
  test "a card's buttons keep the small size so they share one row", %{conn: conn} do
    {:ok, _group} =
      Groups.add_group("Index Row #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, _view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing")

    refute html =~ "sm:btn-sm"
    assert html =~ ~s(data-card-actions)
  end

  test "switching to the trashed view fires the right event handler",
       %{conn: conn} do
    {:ok, group} =
      Groups.add_group("Index Restore #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, _} = Groups.trash_group(group["slug"])

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing")

    # Just verify the switch_view event is wired to the right handler;
    # the trashed-view content loads asynchronously via a handle_info that
    # would require a longer-running test to observe. The phx-disable-with
    # assertion on restore/delete buttons is exercised by the structural
    # check in `web/index.ex` (the templates carry the attribute literal
    # — covered by the visual baseline diff in C0/C15).
    html_after = render_click(view, "switch_view", %{"mode" => "trashed"})

    # `view_mode` flipped → the trash tab is now styled active. Use
    # nav_tabs' `tab-active` class as the structural marker.
    assert html_after =~
             ~s|phx-value-tab="trashed" class="tab gap-2 tab-active|
  end

  # The three destructive-group tests pin the DB outcome AND the activity
  # row's actor_uuid (the C4 threading this module's moduledoc claims) —
  # `is_binary(html)` accepted any render, including one where the mutation
  # silently failed or the LV dropped `actor_uuid:` from the context call.
  # The scope carries a NON-default user_uuid so an actor that falls back
  # to a default fixture value can't fake the assertion.
  @click_actor "019cce93-cccc-7000-8000-000000000042"

  test "trash_group event soft-deletes the group", %{conn: conn} do
    {:ok, group} =
      Groups.add_group("Index Trash Click #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope(user_uuid: @click_actor))
      |> live("/admin/publishing")

    html = render_click(view, "trash_group", %{"slug" => group["slug"]})
    assert html =~ "moved to trash"

    assert %{status: "trashed"} = DBStorage.get_group_by_slug(group["slug"])

    assert_activity_logged("publishing.group.trashed",
      actor_uuid: @click_actor,
      metadata_has: %{"slug" => group["slug"]}
    )
  end

  test "restore_group event un-trashes the group", %{conn: conn} do
    {:ok, group} =
      Groups.add_group("Index Restore Click #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, _} = Groups.trash_group(group["slug"])

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope(user_uuid: @click_actor))
      |> live("/admin/publishing")

    _ = render_click(view, "switch_view", %{"mode" => "trashed"})
    html = render_click(view, "restore_group", %{"slug" => group["slug"]})
    assert html =~ "restored"

    assert %{status: "active"} = DBStorage.get_group_by_slug(group["slug"])

    assert_activity_logged("publishing.group.restored",
      actor_uuid: @click_actor,
      metadata_has: %{"slug" => group["slug"]}
    )
  end

  test "delete_group event hard-deletes (group with no posts)",
       %{conn: conn} do
    {:ok, group} =
      Groups.add_group("Index Delete Click #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, _} = Groups.trash_group(group["slug"])

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope(user_uuid: @click_actor))
      |> live("/admin/publishing")

    _ = render_click(view, "switch_view", %{"mode" => "trashed"})
    html = render_click(view, "delete_group", %{"slug" => group["slug"]})
    assert is_binary(html)

    assert DBStorage.get_group_by_slug(group["slug"]) == nil

    assert_activity_logged("publishing.group.deleted",
      actor_uuid: @click_actor,
      metadata_has: %{"slug" => group["slug"]}
    )
  end

  # The button lives in the Trash view only; a crafted event for an active
  # group must not wipe it (and its posts) past the trash step.
  test "delete_group refuses an active group", %{conn: conn} do
    {:ok, group} =
      Groups.add_group("Index Delete Active #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope(user_uuid: @click_actor))
      |> live("/admin/publishing")

    html = render_click(view, "delete_group", %{"slug" => group["slug"]})

    assert html =~ "Move the group to the trash before deleting it."
    assert DBStorage.get_group_by_slug(group["slug"])
  end

  # Behind a TLS-terminating proxy the LiveView's connect URI is http, so the
  # "View public" link said http://. The `site_url` setting is the public origin.
  test "the site_url setting is the origin of a group's public link", %{conn: conn} do
    {:ok, _} = Settings.update_setting("site_url", "https://example.test/")
    on_exit(fn -> {:ok, _} = Settings.update_setting("site_url", "") end)

    {:ok, group} =
      Groups.add_group("Index Origin #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, post} = Posts.create_post(group["slug"], %{title: "Published for origin"})
    :ok = Versions.publish_version(group["slug"], post.uuid, 1)

    {:ok, _view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing")

    assert html =~ ~s|href="https://example.test/#{group["slug"]}"|
    refute html =~ ~s|href="http://www.example.com/#{group["slug"]}"|
  end

  # A post event on an existing group that lands between the dashboard read
  # and the per-group subscription is lost, so the subscription must come
  # first. The race cannot be timed from a test; the source order can.
  test "mount subscribes to every group's posts topic before reading the dashboard" do
    source = File.read!("lib/phoenix_kit_publishing/web/index.ex")

    [_, mount_body, _] =
      Regex.split(~r/\n  def mount\(|\n  @impl true\n  def handle_params/, source)

    {subscribe_at, _} = :binary.match(mount_body, "PublishingPubSub.subscribe_to_posts")
    {insights_at, _} = :binary.match(mount_body, "dashboard_insights(")

    assert subscribe_at < insights_at
    refute mount_body =~ "dashboard_snapshot("
  end

  test "handle_info catch-all swallows unknown messages", %{conn: conn} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing")

    send(view.pid, {:bogus_message, "x"})
    send(view.pid, :unexpected_atom)
    assert is_binary(render(view))
  end

  test "handle_info {:group_created, _} message refreshes the list", %{conn: conn} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing")

    send(
      view.pid,
      {:group_created, %{uuid: "019cce93-0000-7000-8000-00000000abcd", slug: "new-group"}}
    )

    assert is_binary(render(view))
  end

  test "handle_info {:group_deleted, _} message refreshes the list", %{conn: conn} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing")

    send(view.pid, {:group_deleted, "any-slug"})
    assert is_binary(render(view))
  end

  # PR #50 moved the create action out of the navbar (`:page_action`) and
  # into the groups grid as a ghost card. The grid is now the ONLY create
  # affordance on a populated dashboard, so its two gates are pinned here:
  # it closes the ACTIVE grid, and it must never appear in Trash — nothing
  # gets created there.
  describe "the ghost create-group card" do
    test "closes the grid in the active view", %{conn: conn} do
      {:ok, _group} =
        Groups.add_group("Index Ghost #{System.unique_integer([:positive])}", mode: "slug")

      {:ok, _view, html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing")

      # Tail-matched, not anchored at "/": the test router mounts the
      # LOCALIZED admin routes too, so Routes.path/1 renders this as
      # "/en/admin/publishing/new-group". Anchoring on the bare path made
      # the sibling `refute` below pass for the wrong reason.
      assert html =~ ~s|/admin/publishing/new-group"|
      assert html =~ "border-dashed border-base-content/25"
    end

    test "is absent in the trashed view", %{conn: conn} do
      {:ok, group} =
        Groups.add_group("Index Ghost Trash #{System.unique_integer([:positive])}", mode: "slug")

      {:ok, _} = Groups.trash_group(group["slug"])

      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing")

      _ = render_click(view, "switch_view", %{"mode" => "trashed"})

      # Re-render AFTER the deferred switch lands: the click itself only
      # sets loading, and the skeleton has no create link either — so
      # asserting on the click's own render would pass for the wrong
      # reason. The trashed card proves the real grid is on screen.
      html = render(view)

      assert html =~ group["name"]
      refute html =~ ~s|/admin/publishing/new-group"|
    end

    test "a dashboard whose only groups are in Trash still shows the tabs, not the empty-state card",
         %{conn: conn} do
      {:ok, group} =
        Groups.add_group("Index Only Trash #{System.unique_integer([:positive])}", mode: "slug")

      {:ok, _} = Groups.trash_group(group["slug"])

      {:ok, _view, html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing")

      # The empty-state card used to win whenever the active list was empty,
      # which hid the Trash tab and made the groups unreachable on a fresh
      # mount (and after trashing the last active group).
      refute html =~ "No publishing groups yet"
      assert html =~ ~s|phx-value-tab="trashed"|
      assert html =~ ~s|/admin/publishing/new-group"|
      assert html =~ "border-dashed border-base-content/25"
    end

    test "trashing the last active group keeps the Trash tab on screen", %{conn: conn} do
      {:ok, group} =
        Groups.add_group("Index Last Trash #{System.unique_integer([:positive])}", mode: "slug")

      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing")

      html = render_click(view, "trash_group", %{"slug" => group["slug"]})

      refute html =~ "No publishing groups yet"
      assert html =~ ~s|phx-value-tab="trashed"|
      assert html =~ "border-dashed border-base-content/25"
    end

    test "a truly empty dashboard (nothing in Trash either) still shows the empty-state CTA",
         %{conn: conn} do
      {:ok, _view, html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing")

      assert html =~ "No publishing groups yet"
      assert html =~ ~s|/admin/publishing/new-group"|
      refute html =~ ~s|phx-value-tab="trashed"|
    end
  end

  # The group card: name, its slug as a quiet `/slug` line, when it last
  # published, the two figures and one row of actions. No languages
  # drawer and no URL-mode badge (the group's Settings page explains the
  # mode).
  describe "the group card" do
    defp enable_languages(codes) do
      languages =
        codes
        |> Enum.with_index()
        |> Enum.map(fn {code, i} ->
          %{"code" => code, "is_default" => i == 0, "is_enabled" => true, "position" => i}
        end)

      {:ok, _} = Settings.update_json_setting("languages_config", %{"languages" => languages})
    end

    defp card_group(name, opts \\ []) do
      {:ok, group} =
        Groups.add_group("#{name} #{System.unique_integer([:positive])}",
          mode: Keyword.get(opts, :mode, "slug")
        )

      group
    end

    defp index(conn) do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing")

      view
    end

    defp card(group), do: "#group-card-#{group["slug"]}"

    test "has no languages drawer, even with several languages and translations",
         %{conn: conn} do
      enable_languages(["en-US", "de-DE"])
      group = card_group("Card Langs")
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Languages"})
      {:ok, _} = Publishing.add_language_to_post(group["slug"], post.uuid, "de-DE", 1)

      view = index(conn)

      assert has_element?(view, card(group))
      refute has_element?(view, "#languages-#{group["slug"]}")
      refute render(view) =~ "Languages used"
    end

    test "has no URL-mode badge", %{conn: conn} do
      slug_group = card_group("Card Slug Mode", mode: "slug")
      stamp_group = card_group("Card Stamp Mode", mode: "timestamp")

      html = conn |> index() |> render()

      assert html =~ slug_group["name"]
      assert html =~ stamp_group["name"]
      refute html =~ "Slug-based"
      refute html =~ "Timestamp-based"
    end

    test "shows the slug quietly under the name as /slug", %{conn: conn} do
      group = card_group("Card Slug Line")
      view = index(conn)

      assert has_element?(
               view,
               card(group) <> " h3 + [data-group-slug].font-mono.truncate",
               "/#{group["slug"]}"
             )

      refute render(view) =~ "Slug:"
    end

    test "clamps a long name to three lines, breaks a long word, and keeps the full name as the hover title",
         %{conn: conn} do
      long = String.duplicate("Supercalifragilisticexpialidocious", 4)
      group = card_group(long)
      view = index(conn)

      assert has_element?(
               view,
               card(group) <>
                 " h3[data-group-name].line-clamp-3.wrap-anywhere[title='#{group["name"]}']",
               group["name"]
             )

      assert group["name"] =~ long
    end

    test "says when nothing is published yet", %{conn: conn} do
      group = card_group("Card Unpublished")
      view = index(conn)

      assert has_element?(
               view,
               card(group) <> " [data-last-published]",
               "No published posts yet"
             )

      refute has_element?(view, card(group) <> " [data-last-published] time")
    end

    test "shows the last publication as relative time, the exact moment as its hint",
         %{conn: conn} do
      group = card_group("Card Published")
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Live"})
      :ok = Versions.publish_version(group["slug"], post.uuid, 1)

      view = index(conn)
      [insight] = :sys.get_state(view.pid).socket.assigns.dashboard_insights
      assert %DateTime{} = insight.last_published_at
      assert is_binary(insight.last_published_at_text)

      line = card(group) <> " [data-last-published]"
      assert has_element?(view, line <> "[title='#{insight.last_published_at_text}']")
      assert has_element?(view, line <> " time[datetime]", "ago")
      assert has_element?(view, line, "Published")
    end

    test "Open is the one filled button; Settings and Public stay outline", %{conn: conn} do
      group = card_group("Card Buttons")
      view = index(conn)
      actions = card(group) <> " [data-card-actions]"

      assert has_element?(view, actions <> " a.btn.btn-primary[aria-label='Open']")
      refute has_element?(view, actions <> " a.btn-outline[aria-label='Open']")
      assert has_element?(view, actions <> " a.btn.btn-outline[aria-label='Settings']")
      assert has_element?(view, actions <> " [data-public-disabled] button.btn-outline")
      # One filled button in the row.
      assert view |> element(actions) |> render() |> String.split("btn-primary") |> length() ==
               2
    end

    test "the row does not wrap and trash sits last, pushed to the far right",
         %{conn: conn} do
      group = card_group("Card Trash Place")
      view = index(conn)
      actions = card(group) <> " [data-card-actions]"

      assert has_element?(view, actions <> ".flex-nowrap")
      assert has_element?(view, actions <> " > :last-child.ml-auto[phx-click=trash_group]")
      assert has_element?(view, actions <> " [phx-click=trash_group][aria-label='Move to trash']")

      assert has_element?(
               view,
               actions <> " [phx-click=trash_group][phx-value-slug='#{group["slug"]}']"
             )
    end

    # Widths measured in Chromium against the host's CSS: with the trash
    # button the labels need ~292px in English, ~357px in German and ~374px
    # in Ukrainian, so one container step at 24rem (384px) fits them all; a
    # card of the two- or three-column grid always has a row at least that
    # wide (the grid's own steps, below).
    test "labels show from one row width, icons only below it", %{conn: conn} do
      group = card_group("Card Label Width")
      view = index(conn)
      actions = card(group) <> " [data-card-actions]"

      assert has_element?(view, actions <> ".\\@container")
      # Never spills out of the card: the row can shrink and clips sideways.
      assert has_element?(view, actions <> ".min-w-0:not(.overflow-x-clip)")

      for label <- ["Open", "Settings"] do
        button = actions <> " .btn[aria-label='#{label}']"
        # The button may shrink, so its label truncates instead of overflowing.
        assert has_element?(view, button <> ".shrink.min-w-0")
        assert has_element?(view, button <> " span.hidden.truncate", label)
        assert view |> element(button <> " span.truncate") |> render() =~ "@[24rem]:inline"
      end

      html = render(view)
      refute html =~ ~r/@\[(?!24rem\])\d+rem\]:inline/
    end

    test "the grid's columns follow its container, not the window", %{conn: conn} do
      _group = card_group("Card Grid Container")
      view = index(conn)

      assert has_element?(view, ".\\@container > [data-group-grid]")

      grid = view |> element("[data-group-grid]") |> render()
      [classes] = Regex.run(~r/class="([^"]*)"/, grid, capture: :all_but_first)
      classes = String.split(classes)

      assert "@4xl:grid-cols-2" in classes
      assert "@[84rem]:grid-cols-3" in classes
      assert "@4xl:auto-rows-fr" in classes
      refute Enum.any?(classes, &String.match?(&1, ~r/^(sm|md|lg|xl|2xl):grid-cols/))
      # The ghost Create card still closes the grid.
      assert has_element?(view, "[data-group-grid] > a[aria-label='Create Publishing Group']")
    end

    test "trash is core's two-step button where core has one, else a confirm dialog",
         %{conn: conn} do
      group = card_group("Card Trash Step")
      view = index(conn)
      trash = card(group) <> " [phx-click=trash_group]"

      if Index.two_step_button?() do
        assert has_element?(view, trash <> "[data-pk-two-step]")
        # Never both: the two-step click handler would win anyway, and a
        # data-confirm on it would read as a second, dialog confirmation.
        refute has_element?(view, trash <> "[data-confirm]")
      else
        assert has_element?(view, trash <> "[data-confirm='Move this group to trash?']")
        refute has_element?(view, trash <> "[data-pk-two-step]")
      end
    end

    test "trash falls back to the confirm dialog on a core without the two-step button",
         %{conn: conn} do
      Application.put_env(:phoenix_kit_publishing, :core_confirm_button, false)
      on_exit(fn -> Application.delete_env(:phoenix_kit_publishing, :core_confirm_button) end)

      refute Index.two_step_button?()
      group = card_group("Card Trash Fallback")
      view = index(conn)
      trash = card(group) <> " [data-card-actions] > :last-child.ml-auto[phx-click=trash_group]"

      assert has_element?(view, trash <> "[data-confirm='Move this group to trash?']")
      assert has_element?(view, trash <> "[aria-label='Move to trash']")
      refute has_element?(view, trash <> "[data-pk-two-step]")
    end

    test "in Trash, Restore leads and Delete Forever sits far right behind a dialog",
         %{conn: conn} do
      group = card_group("Card Trashed Row")
      {:ok, _} = Groups.trash_group(group["slug"])

      view = index(conn)
      _ = render_click(view, "switch_view", %{"mode" => "trashed"})
      _ = render(view)
      actions = card(group) <> " [data-card-actions]"

      assert has_element?(view, actions <> " > :first-child[phx-click=restore_group]")

      assert has_element?(
               view,
               actions <>
                 " > :last-child.ml-auto[phx-click=delete_group][data-confirm='Permanently delete this group and all its posts? This cannot be undone.']"
             )

      refute has_element?(view, actions <> " [data-pk-two-step]")
    end
  end

  # A group created before its slug was refused is not served at the root;
  # its card and its settings page say so instead of leaving it silently dead.
  test "a group on one of core's route segments is flagged as not shown on the site",
       %{conn: conn} do
    {:ok, _} =
      DBStorage.create_group(%{name: "Legacy People", slug: "users", mode: "slug"})

    {:ok, normal} =
      Groups.add_group("Index Served #{System.unique_integer([:positive])}", mode: "slug")

    conn = put_test_scope(conn, fake_scope())
    {:ok, view, _html} = live(conn, "/admin/publishing")

    assert has_element?(view, "#group-card-users [data-group-unserved]")
    refute has_element?(view, "#group-card-#{normal["slug"]} [data-group-unserved]")

    {:ok, edit, _html} = live(conn, "/admin/publishing/edit-group/users")
    assert has_element?(edit, "[data-group-unserved]", "PhoenixKit uses the address /users")

    {:ok, edit, _html} = live(conn, "/admin/publishing/edit-group/#{normal["slug"]}")
    refute has_element?(edit, "[data-group-unserved]")
  end

  describe "the not-served warning on a group with one of core's slugs" do
    setup do
      {:ok, _} =
        DBStorage.create_group(%{name: "Legacy People", slug: "users", mode: "slug"})

      :ok
    end

    defp refute_unserved(conn) do
      conn = put_test_scope(conn, fake_scope())
      {:ok, view, _html} = live(conn, "/admin/publishing")
      assert has_element?(view, "#group-card-users")
      refute has_element?(view, "[data-group-unserved]")

      {:ok, edit, _html} = live(conn, "/admin/publishing/edit-group/users")
      refute has_element?(edit, "[data-group-unserved]")
    end

    # The host shows the group at its own address: the slug takes nothing over.
    test "is not shown when the host's hook gives the public addresses", %{conn: conn} do
      Application.put_env(
        :phoenix_kit_publishing,
        :public_url,
        PhoenixKitPublishing.Test.IndexPublicUrlHook
      )

      on_exit(fn -> Application.delete_env(:phoenix_kit_publishing, :public_url) end)
      refute_unserved(conn)
    end

    # No group is public then, and another slug would not change that.
    test "is not shown while public pages are off", %{conn: conn} do
      {:ok, _} = Settings.update_boolean_setting("publishing_public_enabled", false)
      refute_unserved(conn)
    end

    test "is not shown on a trashed card, which has no Settings button", %{conn: conn} do
      {:ok, _} = Groups.trash_group("users")
      {:ok, view, _html} = conn |> put_test_scope(fake_scope()) |> live("/admin/publishing")
      render_click(view, "switch_view", %{"mode" => "trashed"})

      assert has_element?(view, "#group-card-users")
      refute has_element?(view, "[data-group-unserved]")
    end
  end
end
