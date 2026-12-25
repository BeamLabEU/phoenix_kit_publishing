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

  alias PhoenixKit.Modules.Languages
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.PresenceHelpers
  alias PhoenixKit.Modules.Publishing.Web.Controller.Language
  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers
  alias PhoenixKit.Modules.Publishing.Web.Editor.Translation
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

  # Two names on one screen are named alongside each other: an en-GB post on
  # a site with only en-US enabled must not read "English" against
  # "English" (the post's language vs the default, or a target vs the AI
  # translation's source). An older core keeps full names anyway.
  describe "two names shown together, only en-US enabled" do
    setup do: enable(["en-US"])

    test "the editor's current and default language keep their regions" do
      socket = %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, all_enabled_languages: ["en-US"]}
      }

      assigns = Helpers.assign_current_language(socket, "en-GB").assigns

      assert assigns.current_language_name == "English (United Kingdom)"
      assert assigns.default_language_name == "English (United States)"

      # On the default language itself it is the only English named.
      assigns = Helpers.assign_current_language(socket, "en-US").assigns
      assert assigns.current_language_name == short("English", "English (United States)")
      assert assigns.default_language_name == short("English", "English (United States)")
    end

    test "the translation warnings name the source beside its target" do
      post_uuid = Ecto.UUID.generate()
      parent = self()

      # Someone else is editing the source (en-US) of this post.
      pid =
        spawn(fn ->
          PresenceHelpers.track_editor(
            "phx-source",
            %{uuid: "user-src", email: "src@example.com"},
            %{group_slug: "blog", post_uuid: post_uuid, version: nil, language: "en-US"}
          )

          send(parent, :tracked)
          Process.sleep(:infinity)
        end)

      assert_receive :tracked
      on_exit(fn -> Process.exit(pid, :kill) end)

      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          post: %{uuid: post_uuid, available_languages: ["en-US", "en-GB"]},
          current_language: "en-GB",
          current_version: nil
        }
      }

      messages =
        socket
        |> Translation.build_translation_warnings(["en-GB"])
        |> Enum.map(fn {:warning, text} -> text end)

      assert Enum.any?(messages, &(&1 =~ "English (United States) (source) is being edited"))

      assert Enum.any?(
               messages,
               &(&1 =~ "overwrite existing content in: English (United Kingdom)")
             )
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

    # A reader's switcher still names a language in itself, without the
    # region rule.
    test "names a language in itself, with its region" do
      native = Languages.get_available_language_by_code("de-DE").native
      assert is_binary(native)
      refute native == "German (Germany)"

      assert LanguageHelpers.native_display_name("de-DE") == native
      assert Language.get_native_language_name("de-DE") == native

      info = LanguageHelpers.get_language_info("de-DE")
      assert LanguageHelpers.native_display_name(info) == native

      # A bare base code loses the default dialect's region in both names.
      [base | _] = String.split(native, " (")
      assert LanguageHelpers.native_display_name("de") == base

      assert LanguageHelpers.native_display_name("zz-QQ") == nil
      assert LanguageHelpers.native_display_name(nil) == nil
      assert Language.get_native_language_name("zz-QQ") == "ZZ-QQ"
    end
  end

  # A language only the site's own list knows (core's predefined list has no
  # such code) keeps the native name the list gives it.
  describe "a language only the site's list knows" do
    setup do
      {:ok, _} = Settings.update_boolean_setting("languages_enabled", true)

      {:ok, _} =
        Settings.update_json_setting("languages_config", %{
          "languages" => [
            %{"code" => "en-US", "is_default" => true, "is_enabled" => true, "position" => 0},
            %{
              "code" => "tlh",
              "name" => "Klingon",
              "native" => "tlhIngan Hol",
              "is_default" => false,
              "is_enabled" => true,
              "position" => 1
            }
          ]
        })

      :ok
    end

    test "is named in itself for readers, in English for the admin" do
      assert Languages.get_available_language_by_code("tlh") == nil
      assert LanguageHelpers.display_name("tlh") == "Klingon"
      assert LanguageHelpers.native_display_name("tlh") == "tlhIngan Hol"
    end
  end
end
