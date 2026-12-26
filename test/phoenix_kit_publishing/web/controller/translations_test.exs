defmodule PhoenixKit.Modules.Publishing.Web.Controller.TranslationsTest do
  use PhoenixKitPublishing.DataCase, async: true

  alias PhoenixKit.Modules.Languages
  alias PhoenixKit.Modules.Publishing.LanguageHelpers
  alias PhoenixKit.Modules.Publishing.Web.Controller.Translations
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
          %{
            "code" => "en-GB",
            "name" => "English (United Kingdom)",
            "is_default" => false,
            "is_enabled" => true,
            "position" => 1
          },
          %{
            "code" => "de-DE",
            "name" => "German (Germany)",
            "is_default" => false,
            "is_enabled" => true,
            "position" => 2
          }
        ]
      })

    :ok
  end

  describe "build_listing_translations/3" do
    test "marks only the exact current display code as active" do
      posts = [
        %{
          available_languages: ["en-US", "en-GB"],
          language_statuses: %{"en-US" => "published", "en-GB" => "published"},
          language_titles: %{"en-US" => "US title", "en-GB" => "UK title"}
        }
      ]

      translations = Translations.build_listing_translations("blog", "en-US", posts)

      assert Enum.find(translations, &(&1.code == "en-US")).current
      refute Enum.find(translations, &(&1.code == "en-GB")).current
    end
  end

  describe "build_translation_links/4" do
    test "marks only the exact post language as current" do
      post = %{
        slug: "hello",
        mode: "slug",
        language: "en-US",
        available_languages: ["en-US", "en"],
        metadata: %{title: "Hello"},
        language_slugs: %{"en-US" => "hello-us", "en" => "hello"},
        version_statuses: %{}
      }

      translations = Translations.build_translation_links("blog", post, "en-US")

      assert Enum.find(translations, &(&1.code == "en-US")).current
      assert Enum.count(translations, & &1.current) == 1
    end

    test "collapses legacy base-language entries when they share a display code" do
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
            %{
              "code" => "de-DE",
              "name" => "German (Germany)",
              "is_default" => false,
              "is_enabled" => true,
              "position" => 1
            }
          ]
        })

      post = %{
        slug: "hello",
        mode: "slug",
        language: "en-US",
        available_languages: ["en-US", "en"],
        metadata: %{title: "Hello"},
        language_slugs: %{"en-US" => "hello-us", "en" => "hello"},
        version_statuses: %{}
      }

      translations = Translations.build_translation_links("blog", post, "en-US")

      assert length(translations) == 1
      assert Enum.at(translations, 0).code == "en"
    end

    test "removes bare base-language entries when dialects of the same base are enabled" do
      {:ok, _} =
        Settings.update_json_setting("languages_config", %{
          "languages" => [
            %{
              "code" => "en",
              "name" => "English",
              "is_default" => false,
              "is_enabled" => true,
              "position" => 0
            },
            %{
              "code" => "en-US",
              "name" => "English (United States)",
              "is_default" => true,
              "is_enabled" => true,
              "position" => 1
            },
            %{
              "code" => "en-GB",
              "name" => "English (United Kingdom)",
              "is_default" => false,
              "is_enabled" => true,
              "position" => 2
            }
          ]
        })

      post = %{
        slug: "hello",
        mode: "slug",
        language: "en-US",
        available_languages: ["en", "en-US", "en-GB"],
        metadata: %{title: "Hello"},
        language_slugs: %{"en" => "hello", "en-US" => "hello-us", "en-GB" => "hello-uk"},
        version_statuses: %{}
      }

      translations = Translations.build_translation_links("blog", post, "en-US")

      refute Enum.any?(translations, &(&1.code == "en"))
      assert Enum.any?(translations, &(&1.code == "en-US"))
      assert Enum.any?(translations, &(&1.code == "en-GB"))
    end
  end

  # The switcher names: a language without its region while it is the only
  # enabled variant of its language (on a core with Languages.display_name/2;
  # an older core keeps the full name), with it beside a sibling.
  describe "switcher names" do
    defp only_us_and_german do
      {:ok, _} =
        Settings.update_json_setting("languages_config", %{
          "languages" => [
            %{"code" => "en-US", "is_default" => true, "is_enabled" => true, "position" => 0},
            %{"code" => "de-DE", "is_default" => false, "is_enabled" => true, "position" => 1}
          ]
        })
    end

    defp short(short, full),
      do: if(LanguageHelpers.core_display_name?(), do: short, else: full)

    # The names come from core's locale data, so they are read from it
    # rather than spelled out here.
    defp native(code), do: Languages.get_available_language_by_code(code).native
    defp native_base(code), do: code |> native() |> String.split(" (") |> hd()
    defp native_short(code), do: short(native_base(code), native(code))

    defp published_post(langs) do
      %{
        available_languages: langs,
        language_statuses: Map.new(langs, &{&1, "published"}),
        language_titles: Map.new(langs, &{&1, "Title " <> &1})
      }
    end

    test "the listing switcher drops the region of a language's only variant" do
      only_us_and_german()

      names =
        "blog"
        |> Translations.build_listing_translations("en", [published_post(["en-US", "de-DE"])])
        |> Map.new(&{&1.code, &1.name})

      assert names == %{"en" => native_short("en-US"), "de" => native_short("de-DE")}
    end

    test "the listing switcher keeps the regions of two enabled variants" do
      names =
        "blog"
        |> Translations.build_listing_translations("en-US", [
          published_post(["en-US", "en-GB", "de-DE"])
        ])
        |> Map.new(&{&1.code, &1.name})

      # A reader's switcher names each language in itself.
      assert names["en-US"] == native("en-US")
      assert names["en-GB"] == native("en-GB")
      refute names["en-US"] == names["en-GB"]
      assert names["de"] == native_short("de-DE")

      # In itself, not in English.
      refute names["de"] =~ "German"
    end

    test "the post switcher names languages, not upcased codes" do
      only_us_and_german()

      post = %{
        slug: "hello",
        mode: "slug",
        language: "en-US",
        available_languages: ["en-US", "de-DE"],
        metadata: %{title: "Hello"},
        language_slugs: %{"en-US" => "hello", "de-DE" => "hallo"},
        version_statuses: %{}
      }

      names =
        "blog"
        |> Translations.build_translation_links(post, "en-US")
        |> Map.new(&{&1.code, &1.name})

      assert names == %{"en" => native_short("en-US"), "de" => native_short("de-DE")}
    end
  end
end
