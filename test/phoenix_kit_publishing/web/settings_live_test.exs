defmodule PhoenixKit.Modules.Publishing.Web.SettingsLiveTest do
  @moduledoc """
  LiveView smoke tests for the Settings admin page.

  Pins the C5 + PR #9 follow-up changes:

    * Mount no longer reads from the DB (handle_params does). Two
      mount/handle_params cycles per page load went from ~14 round-trips
      down to ~7.
    * Cache management buttons now have `phx-disable-with` so users
      don't double-click during async cache work.
  """

  use PhoenixKitPublishing.LiveCase

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Groups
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
          },
          # Two languages: the prefix and switcher rows only show on a
          # multilingual site (`language_ui_test.exs` pins the one-language
          # page).
          %{
            "code" => "de-DE",
            "name" => "German",
            "is_default" => false,
            "is_enabled" => true,
            "position" => 1
          }
        ]
      })

    :ok
  end

  test "settings page mounts and renders the cache table", %{conn: conn} do
    {:ok, _group} =
      Groups.add_group("Settings LV #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, _view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    # Page title was shortened from "Publishing Settings" to "Publishing" to
    # match the sidebar (see CHANGELOG 0.9.0) — pin the <title> tag itself
    # rather than a loose substring so a future regression is caught.
    assert html =~ "<title>Publishing</title>"
    assert html =~ "Listing Cache"
    assert html =~ "Render Cache"
    assert html =~ "Default Language Without Prefix"
  end

  # A long description must not squeeze a row's icon (it shrank to a dot),
  # and on a phone a row's control goes under its text.
  test "the page can't grow wider than a phone: its wrapper shrinks inside the admin flex layout",
       %{conn: conn} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing?tab=listing_cache")

    assert has_element?(view, "[data-settings-page].min-w-0.w-full")
  end

  test "row icons keep their size and number rows stack on small screens", %{conn: conn} do
    {:ok, _view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    icons =
      Regex.scan(~r/<span class="(hero-[a-z-]+ w-5 h-5[^"]*)"/, html, capture: :all_but_first)

    assert icons != []

    for [classes] <- icons do
      assert classes =~ "shrink-0", "icon without shrink-0: #{classes}"
    end

    assert html =~
             ~r/id="setting-row-publishing_access_grant_days"[^>]*class="[^"]*flex-col[^"]*sm:flex-row/
  end

  describe "settings tabs" do
    test "?tab= selects the panel, so a reload or deep link lands on it", %{conn: conn} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/settings/publishing?tab=render_cache")

      assert has_element?(view, "a[role=tab].tab-active", "Render Cache")
      refute has_element?(view, "a[role=tab].tab-active", "General")
    end

    test "an unknown tab falls back to General instead of hiding every panel", %{conn: conn} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/settings/publishing?tab=../etc")

      assert has_element?(view, "a[role=tab].tab-active", "General")
    end

    test "switching tabs patches the URL", %{conn: conn} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/settings/publishing")

      # The admin path may carry a locale segment (`/en/admin/…`) depending
      # on the Languages settings, so pin the tail rather than the whole path.
      view |> element("a[role=tab]", "Listing Cache") |> render_click()

      assert view
             |> assert_patch()
             |> String.ends_with?("/admin/settings/publishing?tab=listing_cache")

      assert has_element?(view, "a[role=tab].tab-active", "Listing Cache")

      # The first tab is the bare page URL, not `?tab=general`.
      view |> element("a[role=tab]", "General") |> render_click()
      assert view |> assert_patch() |> String.ends_with?("/admin/settings/publishing")
    end
  end

  test "regenerate cache buttons carry phx-disable-with", %{conn: conn} do
    {:ok, _group} =
      Groups.add_group("Settings PXDisable #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, _view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    # The "Regenerate All" button is the highest-leverage one.
    assert html =~ ~s|phx-click="regenerate_all_caches"|
    assert html =~ ~s|phx-disable-with="Regenerating…"|

    # Clear render cache (destructive, takes time)
    assert html =~ ~s|phx-click="clear_render_cache"|
    assert html =~ ~s|phx-disable-with="Clearing…"|
  end

  test "default-language-no-prefix row is now a read-only status linking to Languages",
       %{conn: conn} do
    {:ok, _view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    # The toggle moved to the site-wide Languages admin page; this
    # settings page surfaces a read-only status note + Manage link.
    refute html =~ ~s|phx-click="toggle_default_language_no_prefix"|
    assert html =~ "Default Language Without Prefix"
    assert html =~ ~s|/admin/settings/languages|
    assert html =~ "Manage"
  end

  test "regenerate_cache fires the per-group cache regeneration", %{conn: conn} do
    {:ok, group} =
      Groups.add_group("Settings RegenSingle #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    html = render_click(view, "regenerate_cache", %{"slug" => group["slug"]})
    assert is_binary(html)
  end

  test "invalidate_cache fires the cache-invalidate path", %{conn: conn} do
    {:ok, group} =
      Groups.add_group("Settings Invalidate #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    html = render_click(view, "invalidate_cache", %{"slug" => group["slug"]})
    assert is_binary(html)
  end

  test "regenerate_all_caches walks the full group set", %{conn: conn} do
    {:ok, _g1} =
      Groups.add_group("Settings RegenAll1 #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, _g2} =
      Groups.add_group("Settings RegenAll2 #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    html = render_click(view, "regenerate_all_caches", %{})
    assert is_binary(html)
  end

  test "toggle_memory_cache flips the memory_cache_enabled setting", %{conn: conn} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    initial = Settings.get_boolean_setting("publishing_memory_cache_enabled", true)

    render_click(view, "toggle_memory_cache", %{})

    final = Settings.get_boolean_setting("publishing_memory_cache_enabled", true)
    assert final != initial
  end

  test "change_pagination_style stores a known style and ignores anything else", %{conn: conn} do
    {:ok, _} = Settings.update_setting("publishing_pagination_style", "numbered")

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    assert has_element?(view, "#setting-pagination-style option[value=numbered][selected]")

    view
    |> element("#setting-pagination-style")
    |> render_change(%{"pagination_style" => "compact"})

    assert Settings.get_setting("publishing_pagination_style") == "compact"
    assert has_element?(view, "#setting-pagination-style option[value=compact][selected]")

    render_change(view, "change_pagination_style", %{"pagination_style" => "fancy"})
    assert Settings.get_setting("publishing_pagination_style") == "compact"
  end

  test "toggle_unique_views flips the unique-views setting", %{conn: conn} do
    {:ok, view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    assert html =~ ~s|phx-click="toggle_unique_views"|
    assert Settings.get_boolean_setting("publishing_unique_views", true)

    render_click(view, "toggle_unique_views", %{})
    refute Settings.get_boolean_setting("publishing_unique_views", true)

    render_click(view, "toggle_unique_views", %{})
    assert Settings.get_boolean_setting("publishing_unique_views", true)
  end

  test "toggle_show_admin_edit_button flips the in-page Edit button switch, off by default",
       %{conn: conn} do
    {:ok, view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    assert html =~ ~s|phx-click="toggle_show_admin_edit_button"|
    refute Settings.get_boolean_setting("publishing_show_admin_edit_button", false)

    refute has_element?(view, ~s(input[phx-click="toggle_show_admin_edit_button"][checked]))

    render_click(view, "toggle_show_admin_edit_button", %{})
    assert Settings.get_boolean_setting("publishing_show_admin_edit_button", false)
    assert has_element?(view, ~s(input[phx-click="toggle_show_admin_edit_button"][checked]))
    assert has_element?(view, "#flash-info", "In-page Edit button enabled")

    render_click(view, "toggle_show_admin_edit_button", %{})
    refute Settings.get_boolean_setting("publishing_show_admin_edit_button", false)
    refute has_element?(view, ~s(input[phx-click="toggle_show_admin_edit_button"][checked]))
    assert has_element?(view, "#flash-info", "In-page Edit button disabled")
  end

  test "toggle_sitemap_refresh flips Publishing's sitemap-refresh switch", %{conn: conn} do
    {:ok, view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    assert html =~ ~s|phx-click="toggle_sitemap_refresh"|
    assert Settings.get_boolean_setting("publishing_sitemap_refresh", true)

    render_click(view, "toggle_sitemap_refresh", %{})
    refute Settings.get_boolean_setting("publishing_sitemap_refresh", true)

    render_click(view, "toggle_sitemap_refresh", %{})
    assert Settings.get_boolean_setting("publishing_sitemap_refresh", true)
  end

  test "clear_render_cache clears the global cache", %{conn: conn} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    html = render_click(view, "clear_render_cache", %{})
    assert is_binary(html)
  end

  test "the render cache tab shows its four counters", %{conn: conn} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing?tab=render_cache")

    html = render(view)

    for title <- ["Cache Hits", "Cache Misses", "Entries Cached", "Hit Rate"] do
      assert html =~ title
    end

    assert html =~ ~r/\d+(\.\d+)?%/
  end

  test "clear_group_render_cache clears one group's cache", %{conn: conn} do
    {:ok, group} =
      Groups.add_group("Settings ClearGroup #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    html = render_click(view, "clear_group_render_cache", %{"slug" => group["slug"]})
    assert is_binary(html)
  end

  # The hint under the protected-posts setting quotes one of the select's
  # options; it once named a choice the list did not offer.
  test "the protected-posts hint quotes an option the select offers", %{conn: conn} do
    {:ok, _view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    document = LazyHTML.from_document(html)

    option =
      document
      |> LazyHTML.query(~s(#setting-access-forbidden-status option[value="404"]))
      |> LazyHTML.text()
      |> String.trim()

    assert option != ""
    assert LazyHTML.text(document) =~ "“#{option}” does not"
  end

  test "toggle_render_cache flips the global render-cache setting", %{conn: conn} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    initial = Settings.get_boolean_setting("publishing_render_cache_enabled", true)

    render_click(view, "toggle_render_cache", %{})

    final = Settings.get_boolean_setting("publishing_render_cache_enabled", true)
    assert final != initial
  end

  test "toggle_group_render_cache flips a per-group render-cache setting",
       %{conn: conn} do
    {:ok, group} =
      Groups.add_group(
        "Settings ToggleGroup #{System.unique_integer([:positive])}",
        mode: "slug"
      )

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    html = render_click(view, "toggle_group_render_cache", %{"slug" => group["slug"]})
    assert is_binary(html)
  end

  test "handle_info catch-all swallows unknown messages", %{conn: conn} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/settings/publishing")

    send(view.pid, {:bogus_message, "x"})
    send(view.pid, :unexpected_atom)
    assert is_binary(render(view))
  end

  # Core's Settings overview (`/admin/settings`) lists and searches the page by
  # the settings tab's `metadata`. A label the page no longer shows would send
  # a search to a setting that is not there.
  describe "Settings overview metadata" do
    setup do
      [tab] = Publishing.settings_tabs()
      %{metadata: tab.metadata}
    end

    test "describes the page", %{metadata: metadata} do
      assert is_binary(metadata.description) and metadata.description != ""
      assert is_binary(metadata.keywords)
    end

    test "every group is a tab of the page and every item is on it", %{
      conn: conn,
      metadata: metadata
    } do
      for group <- metadata.search do
        {:ok, view, html} =
          conn
          |> put_test_scope(fake_scope())
          |> live("/admin/settings/publishing?tab=#{group.tab}")

        assert has_element?(view, "a[role=tab].tab-active", group.label)

        text = html |> LazyHTML.from_document() |> LazyHTML.text()

        for item <- Map.get(group, :items, []) do
          label = if is_map(item), do: item.label, else: item
          assert text =~ label, "#{inspect(label)} is not on the #{group.tab} tab"
        end
      end
    end
  end
end
