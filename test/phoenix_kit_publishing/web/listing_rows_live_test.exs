defmodule PhoenixKit.Modules.Publishing.Web.ListingRowsLiveTest do
  @moduledoc """
  The group's post list: the filter in the page header row, one compact row
  per post (`Listing.post_row/1`) and the row's meta line (last change and
  last editor, from `DBStorage.post_activity/1`).
  """

  use PhoenixKitPublishing.LiveCase

  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.PresenceHelpers
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKit.Modules.Publishing.Web.Listing
  alias PhoenixKit.Settings
  alias PhoenixKitPublishing.Test.Repo

  @editor "019cce93-0000-7000-8000-0000000000e1"

  # The author columns carry foreign keys, so the fixture needs a real row.
  defp insert_user(uuid, email) do
    Repo.query!(
      """
      INSERT INTO phoenix_kit_users (uuid, email, hashed_password, first_name, inserted_at, updated_at)
      VALUES ($1::uuid, $2, 'x', 'Mari', now(), now())
      ON CONFLICT (email) DO NOTHING
      """,
      [Ecto.UUID.dump!(uuid), email]
    )
  end

  defp set_post_author(post_uuid, user_uuid) do
    Repo.query!(
      "UPDATE phoenix_kit_publishing_posts SET created_by_uuid = $1::uuid WHERE uuid = $2::uuid",
      [Ecto.UUID.dump!(user_uuid), Ecto.UUID.dump!(post_uuid)]
    )
  end

  setup do
    {:ok, _} = Settings.update_boolean_setting("languages_enabled", false)
    {:ok, group} = Groups.add_group("List #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, post} =
      Posts.create_post(group["slug"], %{title: "Getting started", slug: "getting-started"})

    %{group: group, post: post}
  end

  defp listing(conn, group) do
    {:ok, view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{group["slug"]}")

    {view, html}
  end

  test "the filter and the create button sit in the list's toolbar", %{
    conn: conn,
    group: group
  } do
    {view, _html} = listing(conn, group)

    assert has_element?(view, "[data-post-filters] form#post-search input[name=q]")
    # The protected filter shows only when the group has protected posts.
    refute has_element?(view, "[data-protected-filter]")
    refute has_element?(view, "header [data-post-filters]")
    # One row: the group's own pages sit in the toolbar, not a header above it.
    assert has_element?(view, "[data-group-actions]")
    refute has_element?(view, "header [data-group-actions]")
    # The list is live, so Refresh is a wide-screen extra only.
    assert has_element?(
             view,
             "[data-group-actions] button.hidden.lg\\:inline-flex[phx-click=refresh]"
           )

    assert has_element?(view, "button[data-create-post][phx-click=create_post]")
    refute has_element?(view, "header button[phx-click=create_post]")
    # One filter, not a second copy elsewhere.
    # (Counted by its placeholder: a newer core labels the field with the
    # same text.)
    assert view |> render() |> String.split(~s(placeholder="Filter posts…")) |> length() == 2
  end

  test "each post is one table row with a status badge and a row menu", %{
    conn: conn,
    group: group,
    post: post
  } do
    {view, _html} = listing(conn, group)

    row = "table[data-post-list] tr[data-post-row='#{post.uuid}']"
    assert has_element?(view, row <> "[data-row-menu-context]")
    assert has_element?(view, row <> " a", "Getting started")
    assert has_element?(view, row <> " [data-post-status=draft] .badge", "Draft")
    assert has_element?(view, row <> " [data-post-version]", "v1")
    # The status is no longer a select: its changes are menu items.
    refute has_element?(view, row <> " select")
    assert has_element?(view, row <> " #post-menu-#{post.uuid} [data-row-menu-trigger]")
  end

  describe "the post's languages" do
    defp enable_two_languages do
      {:ok, _} = Settings.update_boolean_setting("languages_enabled", true)

      {:ok, _} =
        Settings.update_json_setting("languages_config", %{
          "languages" => [
            %{
              "code" => "en-US",
              "name" => "English",
              "is_default" => true,
              "is_enabled" => true,
              "position" => 0
            },
            %{
              "code" => "de-DE",
              "name" => "German",
              "is_default" => false,
              "is_enabled" => true,
              "position" => 1
            }
          ]
        })
    end

    test "a one-language site shows nothing about languages", %{
      conn: conn,
      group: group,
      post: post
    } do
      {view, html} = listing(conn, group)
      row = "tr[data-post-row='#{post.uuid}']"

      refute has_element?(view, row <> " [data-post-languages]")
      refute html =~ ">Languages<"
      # Post, Status and the actions: no Languages column.
      assert view
             |> render()
             |> LazyHTML.from_document()
             |> LazyHTML.query("thead th")
             |> Enum.count() == 3
    end

    test "with several languages they sit under the title in the Post cell, not in a column", %{
      conn: conn,
      group: group,
      post: post
    } do
      enable_two_languages()
      {view, html} = listing(conn, group)
      row = "tr[data-post-row='#{post.uuid}']"

      assert has_element?(view, row <> " td:first-child [data-post-languages]")
      refute has_element?(view, row <> " [data-post-languages].opacity-60")
      refute html =~ ">Languages<"

      assert view
             |> render()
             |> LazyHTML.from_document()
             |> LazyHTML.query("thead th")
             |> Enum.count() == 3
    end

    test "the title is the row's largest text; the languages are the meta line's size", %{
      conn: conn,
      group: group,
      post: post
    } do
      enable_two_languages()
      {view, _html} = listing(conn, group)
      row = "tr[data-post-row='#{post.uuid}']"

      assert has_element?(view, row <> " a[data-post-title].text-lg.font-semibold.sm\\:truncate")
      refute has_element?(view, row <> " a[data-post-title].text-base")
      # Core's `:xs` switcher: 12px labels, never the 14px `:sm` ones.
      assert has_element?(view, row <> " [data-post-languages] .text-xs")
      refute has_element?(view, row <> " [data-post-languages] .text-sm")
      refute has_element?(view, row <> " [data-post-languages] .text-base")

      {:ok, _} = Posts.trash_post(group["slug"], post.uuid)
      render_click(view, "switch_post_view", %{"tab" => "trashed"})
      render(view)

      assert has_element?(view, row <> " td:first-child span.text-lg.font-semibold.sm\\:truncate")
      assert has_element?(view, row <> " [data-post-languages] .text-xs")
      refute has_element?(view, row <> " [data-post-languages] .text-sm")
    end

    test "whoever is in the editor shows beside the language they edit", %{
      conn: conn,
      group: group,
      post: post
    } do
      enable_two_languages()
      parent = self()

      for {uuid, name, language} <- [
            {"019cce93-0000-7000-8000-0000000000a1", "Anna", "en-US"},
            {"019cce93-0000-7000-8000-0000000000b2", "Boris", "de-DE"}
          ] do
        pid =
          spawn(fn ->
            PresenceHelpers.track_editor(
              "socket-#{name}",
              %{uuid: uuid, email: "#{name}@example.com", first_name: name},
              %{group_slug: group["slug"], post_uuid: post.uuid, version: 1, language: language}
            )

            send(parent, :tracked)
            Process.sleep(:infinity)
          end)

        on_exit(fn -> Process.exit(pid, :kill) end)
        assert_receive :tracked
      end

      {view, _html} = listing(conn, group)
      row = "tr[data-post-row='#{post.uuid}']"

      if Listing.language_slot?() do
        assert has_element?(
                 view,
                 row <> ~s( [data-post-languages] [data-language-editors="en-US"])
               )

        assert has_element?(
                 view,
                 row <> ~s( [data-post-languages] [data-language-editors="de-DE"])
               )

        refute has_element?(view, row <> " [data-post-editors]")
      else
        assert has_element?(view, row <> " [data-post-editors]", "editing now")
      end
    end

    test "in the trash they are dimmed and inert", %{conn: conn, group: group, post: post} do
      enable_two_languages()
      {:ok, _} = Posts.trash_post(group["slug"], post.uuid)
      {view, _html} = listing(conn, group)
      render_click(view, "switch_post_view", %{"tab" => "trashed"})
      render(view)

      assert has_element?(
               view,
               "tr[data-post-row='#{post.uuid}'] [data-post-languages].opacity-60.pointer-events-none"
             )
    end
  end

  describe "the row menu" do
    defp menu(post), do: "tr[data-post-row='#{post.uuid}'] #post-menu-#{post.uuid}-content"

    test "a draft offers open, preview, publish, archive and trash, trash last and confirmed",
         %{conn: conn, group: group, post: post} do
      {view, _html} = listing(conn, group)
      menu = menu(post)

      assert has_element?(view, menu <> " a[href*='/#{post.uuid}/edit']", "Edit")
      assert has_element?(view, menu <> " a[href$='/#{group["slug"]}/#{post.uuid}']", "Overview")
      assert has_element?(view, menu <> " a[href$='/#{post.uuid}/preview']", "Preview")

      if Listing.status_menus?() do
        # "Change status ›": the three statuses, the current one ticked.
        assert has_element?(view, menu <> " [data-pk-submenu-toggle]", "Change status")
        assert_choices(view, menu <> " [data-pk-submenu-list]", "draft")
      else
        assert has_element?(
                 view,
                 menu <> " button[phx-click=change_status][phx-value-status=published]",
                 "Publish"
               )

        assert has_element?(
                 view,
                 menu <> " button[phx-click=change_status][phx-value-status=archived]",
                 "Archive"
               )

        refute has_element?(view, menu <> " button[phx-value-status=draft]")
      end

      # Not published: nothing to view on the site.
      refute has_element?(view, menu <> " a[data-post-menu-public]")

      assert has_element?(
               view,
               menu <> " li:last-child button[phx-click=trash_post][data-confirm]",
               "Move to trash"
             )

      assert has_element?(view, menu <> " li[role=separator] + li button[phx-click=trash_post]")
    end

    test "a published post offers unpublish and its public address", %{
      conn: conn,
      group: group,
      post: post
    } do
      :ok = Versions.publish_version(group["slug"], post.uuid, 1)
      {view, _html} = listing(conn, group)
      menu = menu(post)

      assert has_element?(
               view,
               menu <> " a[data-post-menu-public][target=_blank]",
               "View on site"
             )

      if Listing.status_menus?() do
        assert_choices(view, menu <> " [data-pk-submenu-list]", "published")
      else
        assert has_element?(
                 view,
                 menu <> " button[phx-click=change_status][phx-value-status=draft]",
                 "Unpublish"
               )

        refute has_element?(view, menu <> " button[phx-value-status=published]")
      end
    end

    test "the status badge opens the statuses on a core that has the picker", %{
      conn: conn,
      group: group,
      post: post
    } do
      {view, _html} = listing(conn, group)
      cell = "tr[data-post-row='#{post.uuid}'] [data-post-status=draft]"

      if Listing.status_menus?() do
        status_menu = "#post-status-#{post.uuid}"
        assert has_element?(view, cell <> " [data-post-status-menu] " <> status_menu)
        # The badge is the trigger; this menu is not the row's right-click one.
        assert has_element?(view, status_menu <> " [data-row-menu-trigger] .badge", "Draft")
        assert has_element?(view, status_menu <> "[data-row-menu-no-context]")
        refute has_element?(view, "#post-menu-#{post.uuid}[data-row-menu-no-context]")
        assert_choices(view, status_menu <> "-content", "draft")

        view
        |> element(status_menu <> "-content button[phx-value-status=published]")
        |> render_click()

        assert {:ok, published} = Posts.read_post(group["slug"], post.uuid)
        assert published.metadata.status == "published"
      else
        # Older core: a plain badge, no menu of its own.
        assert has_element?(view, cell <> " .badge", "Draft")
        refute has_element?(view, cell <> " [data-row-menu-trigger]")
      end
    end

    test "a menu item changes the status", %{conn: conn, group: group, post: post} do
      {view, _html} = listing(conn, group)

      view
      |> element(menu(post) <> " button[phx-value-status=archived]")
      |> render_click()

      assert {:ok, archived} = Posts.read_post(group["slug"], post.uuid)
      assert archived.metadata.status == "archived"
    end

    test "a trashed post offers only restore", %{conn: conn, group: group, post: post} do
      {:ok, _} = Posts.trash_post(group["slug"], post.uuid)

      {view, _html} = listing(conn, group)
      render_click(view, "switch_post_view", %{"tab" => "trashed"})
      # The tab switch reloads off a deferred message.
      render(view)
      menu = menu(post)

      assert has_element?(view, menu <> " button[phx-click=restore_post]", "Restore")
      refute has_element?(view, menu <> " button[phx-click=trash_post]")
      refute has_element?(view, menu <> " button[phx-click=change_status]")
      refute has_element?(view, menu <> " [data-pk-submenu]")
      assert has_element?(view, "tr[data-post-row='#{post.uuid}'] [data-post-status=trashed]")
      # A trashed post's badge opens nothing.
      refute has_element?(view, "#post-status-#{post.uuid}")
    end

    # The three statuses as choices inside `scope`: dot, label, the current
    # one ticked, aria-checked and inert; the others send `change_status`.
    # Inert is `disabled` on released core and `aria-disabled` (still
    # focusable, no `phx-click`) on core with the focusable current choice.
    defp assert_choices(view, scope, current) do
      for {status, label} <- [
            {"published", "Published"},
            {"draft", "Draft"},
            {"archived", "Archived"}
          ] do
        if status == current do
          checked = scope <> " button[role=menuitemradio][aria-checked=true]"

          assert has_element?(view, checked, label)
          assert has_element?(view, checked <> " span.rounded-full")
          assert has_element?(view, checked <> " .hero-check")

          assert has_element?(view, checked <> "[disabled]") or
                   has_element?(view, checked <> "[aria-disabled=true]")
        else
          choice =
            scope <>
              " button[role=menuitemradio][phx-click=change_status][phx-value-status=#{status}]"

          assert has_element?(view, choice, label)
          assert has_element?(view, choice <> " span.rounded-full")
          assert has_element?(view, choice <> "[aria-checked=false]:not([disabled])")
          refute has_element?(view, choice <> " .hero-check")
        end
      end
    end
  end

  test "a saved slug-mode draft says when it changed, not 'Unsaved draft'", %{
    conn: conn,
    group: group,
    post: post
  } do
    {view, html} = listing(conn, group)

    refute html =~ "Unsaved draft"
    assert has_element?(view, "tr[data-post-row='#{post.uuid}'] [data-post-updated] time")
  end

  test "the row names the post's last editor", %{conn: conn, group: group, post: post} do
    insert_user(@editor, "list-editor@example.com")
    set_post_author(post.uuid, @editor)

    {view, _html} = listing(conn, group)

    assert has_element?(view, "tr[data-post-row='#{post.uuid}'] [data-post-editor]", "Mari")
  end

  test "the editor's face asks Gravatar only for a viewer who may see users", %{
    conn: conn,
    group: group,
    post: post
  } do
    insert_user(@editor, "list-editor@example.com")
    set_post_author(post.uuid, @editor)
    editor = "tr[data-post-row='#{post.uuid}'] [data-post-editor]"

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope(permissions: ["publishing"]))
      |> live("/admin/publishing/#{group["slug"]}")

    refute view |> element(editor) |> render() =~ "gravatar"
    # A block avatar inside an inline wrapper is invalid HTML.
    assert has_element?(view, "tr[data-post-row='#{post.uuid}'] div[data-post-editor]")

    {:ok, view, _html} =
      build_conn()
      |> put_test_scope(fake_scope(permissions: ["publishing", "users"]))
      |> live("/admin/publishing/#{group["slug"]}")

    assert view |> element(editor) |> render() =~ "gravatar"
  end

  test "a published post links its public address", %{conn: conn, group: group, post: post} do
    :ok = Versions.publish_version(group["slug"], post.uuid, 1)

    {view, _html} = listing(conn, group)

    assert has_element?(view, "tr[data-post-row='#{post.uuid}'] a[data-post-public-link]")
    assert has_element?(view, "[data-group-actions] a[data-group-public-link]")
  end

  # On a phone a long title wraps instead of being cut after a few letters,
  # and the public address gets the room the row has.
  test "titles wrap on a phone and the public address is not cut short", %{
    conn: conn,
    group: group,
    post: post
  } do
    :ok = Versions.publish_version(group["slug"], post.uuid, 1)
    {view, _html} = listing(conn, group)

    assert has_element?(view, "[data-post-title].line-clamp-2.sm\\:truncate")
    refute has_element?(view, "[data-post-public-path].max-w-60")
    assert has_element?(view, "[data-post-public-path].sm\\:max-w-md")
    assert has_element?(view, "[data-create-post][aria-label] span.hidden.sm\\:inline")
  end

  test "an empty filter result says so", %{conn: conn, group: group} do
    {view, _html} = listing(conn, group)

    html =
      view |> element("form#post-search input[name=q]") |> render_change(%{"q" => "no such post"})

    assert html =~ "No posts match your filter"
  end

  describe "DBStorage.post_activity/1" do
    test "answers the latest change and the editor, else the creator", %{post: post} do
      assert %{updated_at: %DateTime{}, editor_uuid: nil} =
               DBStorage.post_activity([post.uuid])[post.uuid]

      insert_user(@editor, "list-editor@example.com")
      set_post_author(post.uuid, @editor)

      assert %{editor_uuid: @editor} = DBStorage.post_activity([post.uuid])[post.uuid]
    end

    test "takes a language row's later save as the post's last change", %{post: post} do
      later = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

      Repo.query!(
        """
        UPDATE phoenix_kit_publishing_contents c SET updated_at = $1
        FROM phoenix_kit_publishing_versions v
        WHERE c.version_uuid = v.uuid AND v.post_uuid = $2::uuid
        """,
        [later, Ecto.UUID.dump!(post.uuid)]
      )

      assert DBStorage.post_activity([post.uuid])[post.uuid].updated_at == later
    end

    test "answers an empty map for no posts" do
      assert DBStorage.post_activity([]) == %{}
    end
  end
end
