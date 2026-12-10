defmodule PhoenixKit.Modules.Publishing.LanguageDisplayNameTest do
  @moduledoc """
  `LanguageHelpers.display_name/2`: a language's name without its region while
  it is the only enabled variant of its language, with it beside a sibling or
  with core's `languages_always_show_region` setting on — core's rule
  (`Languages.display_name/2`). A core without that function keeps every full
  name; the expectations below follow `core_display_name?/0`, and the fallback
  path is also forced through the `:core_language_display_name` switch.
  """

  # The fallback test flips an application env value.
  use PhoenixKitPublishing.DataCase, async: false

  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.Web.Controller.Language
  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers
  alias PhoenixKit.Settings

  defp enable(codes) do
    {:ok, _} = Settings.update_boolean_setting("languages_enabled", true)

    languages =
      codes
      |> Enum.with_index()
      |> Enum.map(fn {code, i} ->
        %{"code" => code, "is_default" => i == 0, "is_enabled" => true, "position" => i}
      end)

    {:ok, _} = Settings.update_json_setting("languages_config", %{"languages" => languages})
    :ok
  end

  # What the loaded core answers: the short name where it names languages,
  # else the full one (an older core).
  defp short(short, full), do: if(LanguageHelpers.core_display_name?(), do: short, else: full)

  describe "one enabled variant of a language" do
    setup do: enable(["en-US", "de-DE"])

    test "drops the region" do
      assert LanguageHelpers.display_name("en-US") == short("English", "English (United States)")
      assert LanguageHelpers.display_name("de-DE") == short("German", "German (Germany)")
    end

    test "takes a get_language_info/1 map as well as a code" do
      info = LanguageHelpers.get_language_info("en-US")
      assert LanguageHelpers.display_name(info) == short("English", "English (United States)")
    end

    test "a language shown beside a disabled sibling keeps its region" do
      assert LanguageHelpers.display_name("en-US", alongside: ["en-US", "en-GB"]) ==
               "English (United States)"

      # The disabled sibling itself is a second variant.
      assert LanguageHelpers.display_name("en-GB") == "English (United Kingdom)"
    end

    # The editor's language line lists a translation in a disabled language
    # too: beside it, the enabled sibling keeps its region as well.
    test "the editor's language line keeps both regions beside a disabled sibling" do
      post = %{uuid: nil, available_languages: ["en-US", "en-GB"], language_statuses: %{}}

      names =
        post
        |> Helpers.build_editor_languages(["en-US", "de-DE"], "en-US")
        |> Map.new(&{&1.code, &1.name})

      assert names["en-US"] == "English (United States)"
      assert names["en-GB"] == "English (United Kingdom)"
      assert names["de-DE"] == short("German", "German (Germany)")
    end

    test "an unknown code answers nil; the callers' fallbacks stay" do
      assert LanguageHelpers.display_name("zz-QQ") == nil
      assert LanguageHelpers.display_name(nil) == nil
      assert Helpers.get_language_name("zz") == "ZZ"
      assert Language.get_language_name("zz") == "ZZ"
    end

    test "the editor and controller helpers name the language the same way" do
      assert Helpers.get_language_name("en-US") == short("English", "English (United States)")

      assert Helpers.format_language_list(["en-US", "de-DE"]) ==
               short("English, German", "English (United States), German (Germany)")
    end

    # It matched `%{"name" => _}` against a %Language{} struct, so it always
    # answered the upcased code.
    test "the controller's get_language_name/1 answers a name, not the code" do
      assert Language.get_language_name("en-US") == short("English", "English (United States)")
    end

    test "the always-show-region setting keeps every region" do
      {:ok, _} = Settings.update_boolean_setting("languages_always_show_region", true)

      assert LanguageHelpers.display_name("en-US") == "English (United States)"
      assert Helpers.get_language_name("de-DE") == "German (Germany)"
    end
  end

  describe "two enabled variants of a language" do
    setup do: enable(["en-US", "en-GB", "de-DE"])

    test "keep their regions; another language still drops its own" do
      assert LanguageHelpers.display_name("en-US") == "English (United States)"
      assert LanguageHelpers.display_name("en-GB") == "English (United Kingdom)"
      assert LanguageHelpers.display_name("de-DE") == short("German", "German (Germany)")
    end
  end

  describe "a core without Languages.display_name/2" do
    setup do
      :ok = enable(["en-US"])
      Application.put_env(:phoenix_kit_publishing, :core_language_display_name, false)

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_publishing, :core_language_display_name)
      end)
    end

    test "keeps the full name" do
      refute LanguageHelpers.core_display_name?()
      assert LanguageHelpers.display_name("en-US") == "English (United States)"
      assert Helpers.get_language_name("en-US") == "English (United States)"
      assert LanguageHelpers.display_name("zz-QQ") == nil
    end
  end
end
