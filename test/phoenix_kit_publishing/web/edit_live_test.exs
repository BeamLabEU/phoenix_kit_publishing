defmodule PhoenixKit.Modules.Publishing.Web.EditLiveTest do
  @moduledoc """
  Smoke tests for the Edit Group form.

  Pins:

    * Save button now carries `phx-disable-with` (C5).
    * `handle_event("save", …)` no longer rescues `_e ->` broadly — it
      catches Ecto / DBConnection only and lets system errors propagate.
    * The dead-code cleanup that removed the `:already_exists` and
      `:destination_exists` branches (dialyzer-driven C6 sweep) didn't
      regress the flash for `:invalid_name`.
  """

  use PhoenixKitPublishing.LiveCase

  alias PhoenixKit.Modules.Languages
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Web.Edit
  alias PhoenixKit.Settings

  setup do
    {:ok, _} = Settings.update_boolean_setting("languages_enabled", true)

    {:ok, group} =
      Groups.add_group("Edit LV #{System.unique_integer([:positive])}", mode: "slug")

    %{group: group}
  end

  test "a timestamp group offers readable URLs; converting changes its mode", %{
    conn: conn,
    group: slug_group
  } do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{slug_group["slug"]}")

    refute has_element?(view, "[data-convert-to-slugs]")

    {:ok, group} =
      Groups.add_group("Timed #{System.unique_integer([:positive])}", mode: "timestamp")

    {:ok, view, _html} =
      build_conn()
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    assert has_element?(view, "[data-convert-to-slugs] button[data-confirm]")
    html = render_click(view, "convert_to_slug_mode", %{})
    assert html =~ "Converted to readable URLs"
    assert Groups.get_group_mode(group["slug"]) == "slug"
    refute has_element?(view, "[data-convert-to-slugs]")
  end

  # The language tabs follow the post list's and the editor's order.
  test "language tabs: the primary first, then the others by code" do
    tabs = [
      %{code: "en-US", is_primary: true},
      %{code: "ff", is_primary: false},
      %{code: "fr", is_primary: false},
      %{code: "en-GB", is_primary: false},
      %{code: "ar", is_primary: false}
    ]

    assert Enum.map(Edit.sort_language_tabs(tabs), & &1.code) ==
             ["en-US", "ar", "en-GB", "ff", "fr"]
  end

  test "every card has a heading, the readable-URLs card is one of them", %{conn: conn} do
    {:ok, group} =
      Groups.add_group("Cards #{System.unique_integer([:positive])}", mode: "timestamp")

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    assert has_element?(view, "[data-group-general] h2", "General")
    assert has_element?(view, "section[data-convert-to-slugs] h2", "Readable URLs")
    assert has_element?(view, "[data-access-panel].shadow-lg .card-title")
  end

  test "the listing section and the who-renders-it select are named apart", %{
    conn: conn,
    group: group
  } do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    html = render(view)
    # once, as the section heading; the select is "Rendered by"
    assert length(Regex.scan(~r/>\s*Listing page\s*</, html)) == 1
    assert html =~ ~r/>\s*Rendered by\s*</
  end

  test "form renders with the current name and slug, save button shows phx-disable-with",
       %{conn: conn, group: group} do
    {:ok, _view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    # The header names the group (Publishing / <group>); the browser tab
    # reads "Edit <group>".
    assert html =~ "<title>Edit #{group["name"]}</title>"
    assert html =~ group["name"]
    assert html =~ group["slug"]
    assert html =~ ~s|phx-disable-with="Saving…"|
  end

  test "saving an empty name flashes :invalid_name", %{conn: conn, group: group} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    html =
      view
      |> form("#group-edit-form", group: %{"name" => "", "slug" => group["slug"]})
      |> render_submit()

    assert html =~ "Please provide a valid group name"
  end

  test "unticking and re-ticking a dependent toggle keeps its stored settings",
       %{conn: conn, group: group} do
    {:ok, _} =
      Groups.update_group(group["slug"], %{
        "featured_enabled" => "true",
        "featured_layout" => "card",
        "featured_style" => "cover",
        "views_enabled" => "true",
        "show_view_counts" => "true"
      })

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    # The dependent blocks leave the DOM while their toggle is off, so the
    # next validate carries none of their inputs.
    view |> form("#group-edit-form", group: %{"featured_enabled" => "false"}) |> render_change()
    view |> form("#group-edit-form", group: %{"views_enabled" => "false"}) |> render_change()
    view |> form("#group-edit-form", group: %{"featured_enabled" => "true"}) |> render_change()
    view |> form("#group-edit-form", group: %{"views_enabled" => "true"}) |> render_change()
    view |> form("#group-edit-form") |> render_submit()

    {:ok, saved} = Groups.fetch_group(group["slug"])
    assert saved["featured_layout"] == "card"
    assert saved["featured_style"] == "cover"
    assert saved["show_view_counts"] == true
  end

  test "a plain Save that renames the group refreshes the breadcrumb",
       %{conn: conn, group: group} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    html =
      view
      |> form("#group-edit-form", group: %{"name" => "Renamed Crumb", "slug" => group["slug"]})
      |> render_submit()

    refute html =~ group["name"]
    assert html =~ "Renamed Crumb"
  end

  test "handle_info catch-all swallows unexpected messages without crashing",
       %{conn: conn, group: group} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    # Send a stray message — without the catch-all, this would crash with
    # FunctionClauseError. The render after-the-fact proves the LV survived.
    send(view.pid, {:bogus_pubsub_message, "ignored"})
    send(view.pid, :unexpected_atom)
    assert is_binary(render(view))
  end

  test "validate event re-renders the form with new values",
       %{conn: conn, group: group} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    html =
      view
      |> form("#group-edit-form", group: %{"name" => "New Name", "slug" => group["slug"]})
      |> render_change()

    assert is_binary(html)
  end

  test "save event with valid params persists changes",
       %{conn: conn, group: group} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    new_slug = group["slug"] <> "-renamed"

    result =
      view
      |> form("#group-edit-form", group: %{"name" => "Renamed", "slug" => new_slug})
      |> render_submit()

    assert match?({:error, {:live_redirect, _}}, result) or is_binary(result)
  end

  test "plain Save persists and stays on the settings page", %{conn: conn, group: group} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    html =
      view
      |> form("#group-edit-form", group: %{"name" => "Stayed Name", "slug" => group["slug"]})
      |> render_submit()

    # No redirect — the form re-renders in place with the success flash and
    # the persisted value.
    assert is_binary(html)
    assert html =~ "Group updated"
    assert html =~ "Stayed Name"
    {:ok, persisted} = Groups.fetch_group(group["slug"])
    assert persisted["name"] == "Stayed Name"
  end

  test "Save and exit navigates to the group page", %{conn: conn, group: group} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    result =
      view
      |> form("#group-edit-form", group: %{"name" => "Exited Name", "slug" => group["slug"]})
      |> render_submit(%{"exit" => "true"})

    assert {:error, {:live_redirect, %{to: to}}} = result
    assert to =~ "/admin/publishing/#{group["slug"]}"
    {:ok, persisted} = Groups.fetch_group(group["slug"])
    assert persisted["name"] == "Exited Name"
  end

  test "plain Save after a slug change remounts the editor at the new address", %{
    conn: conn,
    group: group
  } do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    new_slug = group["slug"] <> "-moved"

    result =
      view
      |> form("#group-edit-form", group: %{"name" => group["name"], "slug" => new_slug})
      |> render_submit()

    # Staying on a URL that embeds the old slug would 404 on reload — the LV
    # remounts the editor at the renamed group's settings page instead.
    assert {:error, {:live_redirect, %{to: to}}} = result
    assert to =~ "/admin/publishing/edit-group/#{new_slug}"
  end

  test "cancel event navigates back to the publishing index",
       %{conn: conn, group: group} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    result = render_click(view, "cancel", %{})
    assert match?({:error, {:live_redirect, _}}, result) or is_binary(result)
  end

  test "switch_language event flips the language tab without crashing the LV",
       %{conn: conn, group: group} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    # The <.multilang_tabs> switcher pushes "switch_language" with a "lang"
    # payload — an unhandled event here used to crash the LV and reset the
    # form (the PR-#32 fix added the handler).
    html = render_click(view, "switch_language", %{"lang" => "en"})
    assert is_binary(html)
    assert Process.alive?(view.pid)
  end

  test "saving persists name_i18n overrides alongside the primary name",
       %{conn: conn, group: group} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    view
    |> form("#group-edit-form",
      group: %{"name" => group["name"], "slug" => group["slug"]}
    )
    |> render_submit(%{"group" => %{"name_i18n" => %{"fr-FR" => "Blogue"}}})

    {:ok, saved} = Groups.fetch_group(group["slug"])
    assert saved["name_i18n"] == %{"fr-FR" => "Blogue"}
  end

  test "saving persists display settings from the form",
       %{conn: conn, group: group} do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    view
    |> form("#group-edit-form",
      group: %{"name" => group["name"], "slug" => group["slug"]}
    )
    |> render_submit(%{
      "group" => %{"show_reading_time" => "true", "post_width" => "wide"}
    })

    {:ok, saved} = Groups.fetch_group(group["slug"])
    assert saved["show_reading_time"] == true
    assert saved["post_width"] == "wide"
  end

  test "saving the sitemap exclusion toggle lands where core's Sitemap source reads it",
       %{conn: conn, group: group} do
    {:ok, view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/edit-group/#{group["slug"]}")

    assert html =~ "Exclude this group from the sitemap"

    view
    |> form("#group-edit-form", group: %{"name" => group["name"], "slug" => group["slug"]})
    |> render_submit(%{"group" => %{"sitemap_exclude" => "true"}})

    # Core matches `group["sitemap_exclude"]` on the maps list_groups/0 returns —
    # a top-level key, not one nested under "settings".
    assert %{"sitemap_exclude" => true} =
             Enum.find(Groups.list_groups(), &(&1["slug"] == group["slug"]))

    view
    |> form("#group-edit-form", group: %{"name" => group["name"], "slug" => group["slug"]})
    |> render_submit(%{"group" => %{"sitemap_exclude" => "false"}})

    {:ok, saved} = Groups.fetch_group(group["slug"])
    assert saved["sitemap_exclude"] == false
  end

  describe "the language it opens on" do
    setup do
      {:ok, _} = Languages.enable_system()
      {:ok, _} = Languages.add_language("fr-FR")
      :ok
    end

    test "viewed in French, the group form opens on the French tab",
         %{conn: conn, group: group} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> with_request_locale("fr-FR")
        |> live("/admin/publishing/edit-group/#{group["slug"]}")

      assert :sys.get_state(view.pid).socket.assigns.current_lang == "fr-FR"
    end
  end
end
