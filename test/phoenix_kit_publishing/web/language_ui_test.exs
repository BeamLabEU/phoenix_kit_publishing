defmodule PhoenixKit.Modules.Publishing.Web.LanguageUITest do
  @moduledoc """
  The admin's language controls appear only where there is more than one
  language to choose from.

  With one enabled language (or the Languages module off) the editor shows
  no AI Translate entry, no "all languages" / "own URL slugs" texts and no
  Clear translation; the Publishing index shows no "Languages used" per
  group; the post page shows no Languages card nor "Default Language" row;
  and the settings page leaves out the prefix and switcher rows. With two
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
      refute html =~ "Applies to all languages in this version."
      refute html =~ "Translations keep their own URL slugs."

      # What a one-language site needs stays.
      assert has_element?(view, "#post-status-select")
      assert has_element?(view, "#slug-input")
      assert has_element?(view, "#og-overrides")
      assert has_element?(view, "#post-access-panel")
    end

    test "the Languages module off counts as one language", ctx do
      {:ok, _} = Settings.update_boolean_setting("languages_enabled", false)
      view = open_editor(ctx.conn, ctx.slug, ctx.post)

      refute has_element?(view, "button[phx-click=toggle_ai_translation]")
      refute render(view) =~ "Applies to all languages in this version."
    end

    test "content left in a language no longer enabled can still be cleared", ctx do
      languages!(["en-US", "de-DE"])
      {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.post[:uuid], "de-DE", 1)
      languages!(["en-US"])

      view = open_editor(ctx.conn, ctx.slug, ctx.post, "?lang=de-DE")

      assert has_element?(view, "#clear-translation-button")
      refute has_element?(view, "button[phx-click=toggle_ai_translation]")
    end

    test "the index shows no languages per group", ctx do
      {:ok, view, _html} =
        ctx.conn |> put_test_scope(fake_scope()) |> live("/admin/publishing")

      refute has_element?(view, "#languages-#{ctx.slug}")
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
      assert html =~ "Applies to all languages in this version."
      assert html =~ "Translations keep their own URL slugs."
      # The primary language can't be cleared (the context refuses it), so
      # it gets no button.
      refute has_element?(view, "#clear-translation-button")
    end

    test "a translation can be cleared from its own page", ctx do
      {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.post[:uuid], "de-DE", 1)
      view = open_editor(ctx.conn, ctx.slug, ctx.post, "?lang=de-DE")

      assert has_element?(view, "#editor-side-after #clear-translation-button")
    end

    test "the index shows the languages per group", ctx do
      {:ok, view, _html} =
        ctx.conn |> put_test_scope(fake_scope()) |> live("/admin/publishing")

      assert has_element?(view, "#languages-#{ctx.slug}")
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

  describe "editor settings column" do
    setup do
      languages!(["en-US"])
    end

    test "every direct child is a section; cards and buttons sit inside one", ctx do
      view = open_editor(ctx.conn, ctx.slug, ctx.post)

      refute has_element?(view, "#editor-side > details")
      refute has_element?(view, "#editor-side > button")
      assert has_element?(view, "#editor-side > section #og-overrides")
      # Access sits below the column, outside the editor form.
      assert has_element?(view, "#editor-side-after #post-access-panel")
      refute has_element?(view, "#publishing-meta #post-access-panel")
    end

    test "the layout follows the room the editor gets, not the viewport", ctx do
      view = open_editor(ctx.conn, ctx.slug, ctx.post)
      html = render(view)

      # The fields block is the query container; the sidebar starts at @4xl.
      assert has_element?(view, "[data-translatable=fields].\\@container")
      assert html =~ "@4xl:grid-cols-[minmax(0,1fr)_20rem]"
      refute html =~ "lg:grid-cols-[minmax(0,1fr)_20rem]"

      # Stacked below the editor: a two-column grid of narrow sections.
      for id <- ["#editor-side", "#editor-side-after"] do
        assert has_element?(view, "#{id}.grid.\\@2xl\\:grid-cols-2.\\@4xl\\:grid-cols-1")
        assert has_element?(view, "#{id}.\\[\\&\\>\\*\\]\\:max-w-lg")
      end

      # Buttons sit next to what they act on, not at the far edge.
      refute has_element?(view, "[data-custom-fields] .justify-between")

      # The heading shares its row with Add: no bottom margin lifting it
      # above the button's centre.
      refute has_element?(view, "[data-custom-fields] label.mb-1\\.5")
      assert has_element?(view, "[data-custom-fields] label", "Custom fields")
    end
  end
end
