defmodule PhoenixKit.Modules.Publishing.Web.LanguageUITest do
  @moduledoc """
  The admin's language controls appear only where there is more than one
  language to choose from.

  With one enabled language (or the Languages module off) the editor shows
  no AI Translate entry, no "not translated yet" / "own URL slugs" texts and no
  Clear translation; the post page shows no Languages card nor "Default
  Language" row; and the settings page leaves out the prefix and switcher
  rows. With two
  languages every one of them is back. Content in a language that is no
  longer enabled stays reachable either way.

  Also pins the editor's settings column shape: every direct child is a
  section (the hairline rule draws its divider and padding on each child
  after the first, which inside a card or a button made the band above the
  Social card and the boxed Clear translation button).
  """

  use PhoenixKitPublishing.LiveCase, async: false

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Settings

  defp languages!(codes) do
    {:ok, _} = Settings.update_boolean_setting("languages_enabled", true)

    languages =
      codes
      |> Enum.with_index()
      |> Enum.map(fn {code, i} ->
        %{
          "code" => code,
          "name" => code,
          "is_default" => i == 0,
          "is_enabled" => true,
          "position" => i
        }
      end)

    {:ok, _} = Settings.update_json_setting("languages_config", %{"languages" => languages})
    :ok
  end

  setup do
    {:ok, _} = Settings.update_boolean_setting("ai_enabled", true)
    slug = "lang-ui-#{System.unique_integer([:positive])}"
    {:ok, group} = Groups.add_group(slug, mode: "slug")

    {:ok, post} =
      Posts.create_post(group["slug"], %{title: "Language UI", slug: "language-ui"})

    %{slug: group["slug"], post: post}
  end

  defp open_editor(conn, slug, post, query \\ "") do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{slug}/#{post[:uuid]}/edit#{query}")

    view
  end

  describe "one enabled language" do
    setup do
      languages!(["en-US"])
    end

    test "the editor leaves out the translation controls and texts", ctx do
      view = open_editor(ctx.conn, ctx.slug, ctx.post)
      html = render(view)

      refute has_element?(view, "button[phx-click=toggle_ai_translation]")
      refute has_element?(view, "#ai-translation-modal")
      refute has_element?(view, "#clear-translation-button")
      refute html =~ "Translations keep their own URL slugs."
      render_click(view, "status_action", %{"action" => "publish"})
      refute has_element?(view, "[data-check=untranslated]")
      render_click(view, "status_dialog_cancel", %{})

      # What a one-language site needs stays.
      assert has_element?(view, "#status-pill")
      assert has_element?(view, "#slug-input")
      assert has_element?(view, "#og-overrides")
      assert has_element?(view, "#post-access-panel")
    end

    test "the Languages module off counts as one language", ctx do
      {:ok, _} = Settings.update_boolean_setting("languages_enabled", false)
      view = open_editor(ctx.conn, ctx.slug, ctx.post)

      refute has_element?(view, "button[phx-click=toggle_ai_translation]")
      render_click(view, "status_action", %{"action" => "publish"})
      refute has_element?(view, "[data-check=untranslated]")
    end

    test "content left in a language no longer enabled can still be cleared", ctx do
      languages!(["en-US", "de-DE"])
      {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.post[:uuid], "de-DE", 1)
      languages!(["en-US"])

      view = open_editor(ctx.conn, ctx.slug, ctx.post, "?lang=de-DE")

      assert has_element?(view, "#clear-translation-button")
      refute has_element?(view, "button[phx-click=toggle_ai_translation]")
    end

    test "the post page shows no Languages card nor default language", ctx do
      {:ok, view, html} =
        ctx.conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{ctx.slug}/#{ctx.post[:uuid]}")

      refute has_element?(view, "#post-languages")
      refute html =~ "Default Language"
    end

    test "settings leave out the prefix and switcher rows", %{conn: conn} do
      {:ok, view, html} =
        conn |> put_test_scope(fake_scope()) |> live("/admin/settings/publishing")

      refute has_element?(view, "#setting-default-language-no-prefix")
      refute has_element?(view, "#setting-language-switcher")
      refute has_element?(view, "#language-settings-notes")
      # The settings that still apply stay.
      assert html =~ "In-Page OpenGraph Tags"
    end
  end

  describe "several enabled languages" do
    setup do
      languages!(["en-US", "de-DE"])
    end

    test "the editor offers the translation controls", ctx do
      view = open_editor(ctx.conn, ctx.slug, ctx.post)
      html = render(view)

      assert has_element?(view, "button[phx-click=toggle_ai_translation]")
      assert html =~ "Translations keep their own URL slugs."

      # The publish dialog names what is not translated yet.
      render_click(view, "status_action", %{"action" => "publish"})
      assert has_element?(view, "[data-check=untranslated]", "Not translated yet:")

      # The primary language can't be cleared (the context refuses it), so
      # it gets no button.
      refute has_element?(view, "#clear-translation-button")
    end

    test "a translation can be cleared from its own page", ctx do
      {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.post[:uuid], "de-DE", 1)
      view = open_editor(ctx.conn, ctx.slug, ctx.post, "?lang=de-DE")

      assert has_element?(view, "#editor-side-after #clear-translation-button")
    end

    test "the post page shows the Languages card and default language", ctx do
      {:ok, view, html} =
        ctx.conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{ctx.slug}/#{ctx.post[:uuid]}")

      assert has_element?(view, "#post-languages")
      assert html =~ "Default Language"
    end

    test "settings show the prefix and switcher rows", %{conn: conn} do
      {:ok, view, _html} =
        conn |> put_test_scope(fake_scope()) |> live("/admin/settings/publishing")

      assert has_element?(view, "#setting-default-language-no-prefix")
      assert has_element?(view, "#setting-language-switcher")
    end
  end

  describe "editor settings drawer" do
    setup do
      languages!(["en-US"])
    end

    test "every section is an accordion; Access sits outside the settings form", ctx do
      view = open_editor(ctx.conn, ctx.slug, ctx.post)

      for id <- ~w(settings-url settings-display settings-version settings-custom-fields
                   settings-audio og-overrides) do
        assert has_element?(
                 view,
                 "#editor-settings #publishing-settings #editor-side > details##{id}"
               )
      end

      refute has_element?(view, "#editor-side > button")
      # Access sits below the sections, outside the settings form.
      assert has_element?(view, "#editor-side-after #settings-access #post-access-panel")
      refute has_element?(view, "#publishing-settings #post-access-panel")
      refute has_element?(view, "#publishing-meta #post-access-panel")
    end

    test "it docks beside the editor on a wide screen and is a sheet on a narrow one", ctx do
      view = open_editor(ctx.conn, ctx.slug, ctx.post)

      # Closed: the editor has the whole width.
      assert has_element?(view, "#editor-settings.hidden")
      refute render(view) =~ "xl:grid-cols-[minmax(0,1fr)_22rem]"

      render_click(view, "toggle_settings", %{})

      refute has_element?(view, "#editor-settings.hidden")
      assert render(view) =~ "xl:grid-cols-[minmax(0,1fr)_22rem]"
      # Narrow: a full-screen sheet; wide: docked in the grid's second column.
      assert has_element?(view, "#editor-settings.fixed.inset-0.xl\\:sticky")

      # Buttons sit next to what they act on, not at the far edge.
      refute has_element?(view, "[data-custom-fields] .justify-between")

      # The heading shares its row with Add: no bottom margin lifting it
      # above the button's centre.
      refute has_element?(view, "[data-custom-fields] label.mb-1\\.5")
      assert has_element?(view, "[data-custom-fields] label", "Custom fields")
    end
  end
end
