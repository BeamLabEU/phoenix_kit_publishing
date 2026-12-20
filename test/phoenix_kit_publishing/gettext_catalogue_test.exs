defmodule PhoenixKitPublishing.GettextCatalogueTest do
  @moduledoc """
  Every string the code translates exists in the catalogue.

  Comparing `.po` files to each other, or counting empty `msgstr`s, cannot
  see a string that never reached any catalogue: it renders raw English in
  every locale while every count says "complete". This diffs the literal
  msgids in `lib/` against `priv/gettext/default.pot`, so a new string that
  was not followed by `mix gettext.extract --merge` fails here.

  Only literal calls are visible to the extractor AND to this scan; a
  `gettext(variable)` is invisible to both and must become a literal-call
  helper (AGENTS.md, Gettext).
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  @call ~r/\b(?:d|dn|n|dp|p|dpn|pn)?gettext(?:_noop)?\(\s*(?:"[^"]+"\s*,\s*)?"((?:[^"\\]|\\.)*)"/

  test "every literal msgid in lib/ is in the .pot" do
    known = pot_msgids("priv/gettext/default.pot")
    assert MapSet.size(known) > 100, "the .pot did not parse"

    missing =
      "lib/**/*.ex"
      |> Path.wildcard()
      |> Enum.flat_map(fn file ->
        file
        |> File.read!()
        |> then(&Regex.scan(@call, &1))
        |> Enum.map(fn [_, id] -> {unescape(id), file} end)
      end)
      |> Enum.reject(fn {id, _} -> MapSet.member?(known, id) end)
      |> Enum.uniq()

    assert missing == [],
           "msgids used in code but absent from default.pot (run `mix gettext.extract --merge`, " <>
             "then diff the new msgids against the pre-merge .po files):\n" <>
             Enum.map_join(missing, "\n", fn {id, file} -> "  #{file}: #{inspect(id)}" end)
  end

  describe "split backend (split_module_by: [:locale, :domain])" do
    # The backend compiles one module per locale and domain, in parallel. If
    # the option were dropped, lookups would still pass, so pin the layout:
    # one split module per shipped catalogue.
    test "has one compiled module per shipped locale catalogue" do
      for locale <- ~w(de en es et fr it pl ru uk zh) do
        module = Module.concat(PhoenixKitPublishing.Gettext, "T_#{locale}_default")

        assert Code.ensure_loaded?(module),
               "#{inspect(module)} is missing — is split_module_by still set?"
      end
    end

    test "looks up a translated msgid in each shipped locale" do
      # "Publishing" is the admin tab label; en keeps it, the rest translate it.
      expected = %{
        "de" => "Veröffentlichung",
        "en" => "Publishing",
        "et" => "Avaldamine",
        "fr" => "Publication",
        "it" => "Pubblicazione",
        "ru" => "Публикация",
        "es" => "Publicación",
        "pl" => "Publikowanie",
        "uk" => "Публікації",
        "zh" => "发布"
      }

      for {locale, translated} <- expected do
        assert lookup(locale) == translated
      end
    end

    test "an unshipped locale falls back to the msgid" do
      assert lookup("pt") == "Publishing"
    end
  end

  defp lookup(locale) do
    Gettext.with_locale(PhoenixKitPublishing.Gettext, locale, fn ->
      Gettext.dgettext(PhoenixKitPublishing.Gettext, "default", "Publishing")
    end)
  end

  defp pot_msgids(path) do
    path
    |> File.read!()
    |> then(&Regex.scan(~r/^msgid(?:_plural)? "((?:[^"\\]|\\.)*)"$/m, &1))
    |> Enum.map(fn [_, id] -> unescape(id) end)
    |> MapSet.new()
  end

  defp unescape(id), do: id |> String.replace("\\\"", "\"") |> String.replace("\\n", "\n")

  # Lint of the shipped translations themselves. Each of these reached users:
  # `\\"` in et/it/ru showed a backslash before every quote, and gettext
  # serves `fuzzy` entries (a merge's guess) as if they were reviewed.
  describe "shipped catalogues" do
    for locale <- ~w(de es et fr it pl ru uk zh) do
      @locale locale

      test "#{locale}: no fuzzy entry, no empty msgstr, no stray backslash" do
        {:ok, po} = Expo.PO.parse_file("priv/gettext/#{@locale}/LC_MESSAGES/default.po")

        for message <- po.messages do
          id = Expo.Message.key(message) |> inspect()
          refute "fuzzy" in List.flatten(message.flags), "#{@locale}: fuzzy entry #{id}"

          for string <- msgstrs(message) do
            assert string != "", "#{@locale}: untranslated #{id}"
            refute string =~ "\\", "#{@locale}: backslash in #{id}: #{inspect(string)}"
          end
        end
      end

      test "#{locale}: every placeholder in a msgstr exists in its msgid" do
        {:ok, po} = Expo.PO.parse_file("priv/gettext/#{@locale}/LC_MESSAGES/default.po")

        for message <- po.messages do
          allowed = placeholders(msgids(message))

          for string <- msgstrs(message) do
            extra = MapSet.difference(placeholders([string]), allowed)

            assert MapSet.size(extra) == 0,
                   "#{@locale}: #{inspect(MapSet.to_list(extra))} in #{inspect(string)}"
          end
        end
      end
    end
  end

  # Leaf's own UI strings are Leaf's to translate. This module ships no
  # catalogue for them and hands Leaf no backend: with one, Leaf would look
  # its strings up here and find only those that happen to match a msgid of
  # this module, so the editor's own controls came out half translated.
  describe "Leaf's strings" do
    test "no leaf catalogue is shipped" do
      assert Path.wildcard("priv/gettext/**/leaf.po*") == []
    end

    test "the editor hands Leaf no gettext backend" do
      source = File.read!("lib/phoenix_kit_publishing/web/editor.ex")
      [leaf_call] = Regex.run(~r/<\.leaf_editor\b.*?\/>/s, source)

      refute leaf_call =~ "gettext_backend"
    end

    # What dropping the catalogue rests on (Leaf 0.16): given neither a
    # backend nor a `locale`, Leaf reads its own catalogue in Gettext's
    # global locale, which core sets for every admin page, and it has one
    # for each language this module ships.
    test "Leaf's controls use English on 0.15 and the page locale from 0.16" do
      translated? = Version.match?(to_string(Application.spec(:leaf, :vsn)), ">= 0.16.0")

      locales =
        "priv/gettext/*/LC_MESSAGES/default.po"
        |> Path.wildcard()
        |> Enum.map(&(&1 |> Path.split() |> Enum.at(2)))

      assert "en" in locales
      assert length(locales) >= 10

      for locale <- locales do
        html =
          Gettext.with_locale(locale, fn ->
            render_component(Leaf, id: "leaf-#{locale}", content: "")
          end)

        buttons =
          html
          |> LazyHTML.from_fragment()
          |> LazyHTML.query(~s(button[data-toolbar-action="bold"]))

        assert [title] = buttons |> LazyHTML.attribute("title") |> Enum.uniq()
        assert title != ""

        if translated? and locale != "en" do
          refute title == "Bold", "Leaf's toolbar is in English under #{locale}"
        else
          assert title == "Bold"
        end
      end
    end
  end

  defp msgstrs(%Expo.Message.Singular{msgstr: msgstr}), do: [IO.iodata_to_binary(msgstr)]

  defp msgstrs(%Expo.Message.Plural{msgstr: msgstr}),
    do: msgstr |> Map.values() |> Enum.map(&IO.iodata_to_binary/1)

  defp msgids(%Expo.Message.Singular{msgid: id}), do: [IO.iodata_to_binary(id)]

  defp msgids(%Expo.Message.Plural{msgid: id, msgid_plural: plural}),
    do: [IO.iodata_to_binary(id), IO.iodata_to_binary(plural)]

  defp placeholders(strings) do
    strings
    |> Enum.flat_map(&Regex.scan(~r/%\{\w+\}/, &1))
    |> List.flatten()
    |> MapSet.new()
  end
end
