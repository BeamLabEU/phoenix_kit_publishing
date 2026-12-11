defmodule PhoenixKit.Modules.Publishing.Web.EditorLanguageFacesTest do
  @moduledoc """
  The editor's language line shows the other people in this version beside
  the language each of them is in: through core's `language_switcher`
  `:item_extra` slot right after that language; on an older core (no slot)
  as a button with the language's code after the line, as before.

  Which path runs depends on the loaded core: the Hex core runs the
  fallback, `PHOENIX_KIT_PATH=<a core with the slot>` the language line.
  """

  use PhoenixKitPublishing.LiveCase, async: false

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Web.Editor
  alias PhoenixKit.Modules.Publishing.Web.PostEditors
  alias PhoenixKit.Settings
  alias PhoenixKitPublishing.Test.Repo, as: TestRepo

  @ann "019cce93-0000-7000-8000-0000000c0aa1"
  @ben "019cce93-0000-7000-8000-0000000c0bb2"

  setup do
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

    for {uuid, email} <- [{@ann, "ann-live@example.com"}, {@ben, "ben-live@example.com"}] do
      TestRepo.query!(
        """
        INSERT INTO phoenix_kit_users (uuid, email, first_name, hashed_password, inserted_at, updated_at)
        VALUES ($1::uuid, $2, $3, 'x', now(), now())
        ON CONFLICT (email) DO NOTHING
        """,
        [Ecto.UUID.dump!(uuid), email, String.capitalize(hd(String.split(email, "-")))]
      )
    end

    {:ok, group} = Groups.add_group("Faces #{System.unique_integer([:positive])}", mode: "slug")
    slug = group["slug"]
    {:ok, post} = Posts.create_post(slug, %{title: "Shared", slug: "shared"})

    {:ok, _} =
      Publishing.update_post(slug, post, %{"content" => "Hello.", "status" => "draft"},
        publish: false
      )

    {:ok, _} = Publishing.add_language_to_post(slug, post[:uuid], "de-DE", 1)

    %{slug: slug, uuid: post[:uuid]}
  end

  defp open(ctx, user_uuid, email, lang \\ "en-US") do
    {:ok, view, _html} =
      build_conn()
      |> put_test_scope(fake_scope(user_uuid: user_uuid, email: email))
      |> live("/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=#{lang}&v=1")

    _ = render(view)
    view
  end

  defp assigns_of(view), do: :sys.get_state(view.pid).socket.assigns

  test "someone in another language: their face beside that language", ctx do
    ann = open(ctx, @ann, "ann-live@example.com")
    _ben = open(ctx, @ben, "ben-live@example.com", "de-DE")
    _ = render(ann)

    assert has_element?(ann, "button#language-people-de-DE")

    if PostEditors.language_slot?() do
      # Inside the switcher, right after the German item; no code repeated
      # and no separate group after the line.
      assert has_element?(ann, "#editor-language-line > div button#language-people-de-DE")
      refute has_element?(ann, "#editor-language-line > button#language-people-de-DE")
      refute has_element?(ann, "#language-people-de-DE", "DE")
      assert assigns_of(ann).languages_elsewhere == []
    else
      # As before: after the line, with the language's code.
      assert has_element?(ann, "#editor-language-line > button#language-people-de-DE", "DE")
      assert [{"de-DE", [_]}] = assigns_of(ann).languages_elsewhere
    end

    assert has_element?(ann, "#language-people-de-DE[title^='Editing DE-DE']")
    refute has_element?(ann, "#editor-document-people")
  end

  test "someone in the same language: beside it on the line, and in the toolbar", ctx do
    ann = open(ctx, @ann, "ann-live@example.com")
    _ben = open(ctx, @ben, "ben-live@example.com")
    _ = render(ann)

    assert has_element?(ann, "#editor-document-people")

    if PostEditors.language_slot?() do
      # Shown, not a link: it is the document Ann is in.
      assert has_element?(ann, "#editor-language-line span#language-people-en-US")
      refute has_element?(ann, "button#language-people-en-US")
    else
      refute has_element?(ann, "#language-people-en-US")
    end
  end

  test "nobody else: no faces on the line" do
    derived =
      Editor.render_assigns(%{
        ai_selected_endpoint_uuid: nil,
        ai_selected_prompt_uuid: nil,
        ai_translation_status: nil,
        post: %{uuid: "p", available_languages: ["en-US", "de-DE"], language_statuses: %{}},
        all_enabled_languages: ["en-US", "de-DE"],
        current_language: "en-US",
        current_language_enabled: true,
        current_language_known: true,
        current_version: 1,
        post_editors: []
      })

    assert derived.language_line?
    assert Enum.map(derived.editor_languages, & &1.code) |> Enum.sort() == ["de-DE", "en-US"]
    assert derived.languages_elsewhere == []
    assert derived.language_faces_on_line? == PostEditors.language_slot?()
  end

  test "a language the line does not show keeps its face button with the code" do
    entry = fn uuid, lang ->
      %{user_uuid: uuid, user_email: "x@example.com", user_name: "X", version: 1, language: lang}
    end

    derived =
      Editor.render_assigns(%{
        ai_selected_endpoint_uuid: nil,
        ai_selected_prompt_uuid: nil,
        ai_translation_status: nil,
        post: %{uuid: "p", available_languages: ["en-US", "de-DE"], language_statuses: %{}},
        all_enabled_languages: ["en-US", "de-DE"],
        current_language: "en-US",
        current_language_enabled: true,
        current_language_known: true,
        current_version: 1,
        post_editors: [entry.(@ann, "fr"), entry.(@ben, "de-DE")],
        people_users: %{}
      })

    langs = Enum.map(derived.languages_elsewhere, &elem(&1, 0))

    if PostEditors.language_slot?(),
      do: assert(langs == ["fr"]),
      else: assert(langs == ["de-DE", "fr"])
  end

  test "one language and no post: no line" do
    derived =
      Editor.render_assigns(%{
        ai_selected_endpoint_uuid: nil,
        ai_selected_prompt_uuid: nil,
        ai_translation_status: nil,
        post: nil,
        all_enabled_languages: ["en-US"],
        current_language: "en-US",
        current_language_enabled: true,
        current_language_known: true
      })

    refute derived.language_line?
    assert derived.editor_languages == []
  end

  defp entry(uuid, lang) do
    %{user_uuid: uuid, user_email: "x@example.com", user_name: "X", version: 1, language: lang}
  end

  defp derive(extra) do
    Editor.render_assigns(
      Map.merge(
        %{
          ai_selected_endpoint_uuid: nil,
          ai_selected_prompt_uuid: nil,
          ai_translation_status: nil,
          post: %{uuid: "p", available_languages: ["en-US", "de-DE"], language_statuses: %{}},
          all_enabled_languages: ["en-US", "de-DE"],
          current_language: "en-US",
          current_language_enabled: true,
          current_language_known: true,
          current_version: 1,
          people_users: %{}
        },
        extra
      )
    )
  end

  test "presence in another spelling of a language finds that language" do
    derived = derive(%{post_editors: [entry(@ann, "EN-us"), entry(@ben, "de-de")]})

    # The document is Ann's language whatever its case.
    assert [_] = derived.collab_others.document

    if PostEditors.language_slot?() do
      assert [_] = derived.language_faces["de-DE"]
      assert [_] = derived.language_faces["en-US"]
      assert derived.languages_elsewhere == []
    else
      assert [{"de-de", [_]}] = derived.languages_elsewhere
    end
  end

  # Leaf 0.14 keeps a blurred person's caret, unfocused (alexdont/leaf#27):
  # whoever has carets in this document and none focused is drawn dimmed.
  test "a person whose carets are all kept from a blur is away" do
    alias PhoenixKit.Modules.Publishing.PresenceHelpers

    ann = Map.merge(entry(@ann, "en-US"), %{user_name: "Ann", collab_sessions: ["a1", "a2"]})
    ben = Map.merge(entry(@ben, "en-US"), %{user_name: "Ben", collab_sessions: ["b1"]})

    caret = fn session, name, uuid, focused ->
      %{id: session, label: name, color: PresenceHelpers.color_for(uuid), focused: focused}
    end

    derived =
      derive(%{
        post_editors: [ann, ben],
        leaf_collab: %{
          conflict: false,
          collaboration: nil,
          people: [
            caret.("a1", "Ann", @ann, false),
            caret.("a2", "Ann", @ann, false),
            caret.("b1", "Ben", @ben, true)
          ]
        }
      })

    assert [%{name: "Ann"}] = derived.collab_others.document_away
    assert [%{name: "Ben"}] = derived.collab_others.document

    # One focused caret of the two (another tab) keeps the person here; no
    # caret at all (not clicked into the text yet) is here too.
    derived =
      derive(%{
        post_editors: [ann, ben],
        leaf_collab: %{
          conflict: false,
          collaboration: nil,
          people: [caret.("a1", "Ann", @ann, false), caret.("a2", "Ann", @ann, true)]
        }
      })

    assert derived.collab_others.document_away == []
    assert length(derived.collab_others.document) == 2
  end

  # Carets are matched to faces by the room session each presence carries,
  # not by name and colour (8 colours; two people may share a name).
  describe "who is away, by room session" do
    alias PhoenixKit.Modules.Publishing.PresenceHelpers

    defp in_doc(uuid, name, sessions) do
      uuid |> entry("en-US") |> Map.merge(%{user_name: name, collab_sessions: sessions})
    end

    defp caret(session, label, uuid, focused) do
      %{id: session, label: label, color: PresenceHelpers.color_for(uuid), focused: focused}
    end

    defp room(people), do: %{conflict: false, collaboration: nil, people: people}

    # Another uuid with Ann's colour.
    defp twin_of(uuid) do
      color = PresenceHelpers.color_for(uuid)

      Stream.repeatedly(&Ecto.UUID.generate/0)
      |> Enum.find(&(&1 != uuid and PresenceHelpers.color_for(&1) == color))
    end

    test "two people with one name and colour are told apart" do
      twin = twin_of(@ann)

      derived =
        derive(%{
          post_editors: [in_doc(@ann, "Alex", ["s1"]), in_doc(twin, "Alex", ["s2"])],
          leaf_collab: room([caret("s1", "Alex", @ann, false)])
        })

      assert [%{uuid: @ann}] = derived.collab_others.document_away
      assert [%{uuid: ^twin}] = derived.collab_others.document

      derived =
        derive(%{
          post_editors: [in_doc(@ann, "Alex", ["s1"]), in_doc(twin, "Alex", ["s2"])],
          leaf_collab: room([caret("s1", "Alex", @ann, false), caret("s2", "Alex", twin, true)])
        })

      assert [%{uuid: @ann}] = derived.collab_others.document_away
    end

    test "the viewer's own other tab is nobody else's caret" do
      me = twin_of(@ann)

      derived =
        derive(%{
          phoenix_kit_current_user: %{uuid: me},
          post_editors: [in_doc(@ann, "Ann", ["s1"]), in_doc(me, "Ann", ["s9"])],
          leaf_collab: room([caret("s9", "Ann", me, false)])
        })

      assert derived.collab_others.document_away == []
      assert [%{uuid: @ann}] = derived.collab_others.document
    end

    test "a tab without a caret keeps its person here" do
      derived =
        derive(%{
          post_editors: [in_doc(@ann, "Ann", ["s1", "s2"])],
          leaf_collab: room([caret("s1", "Ann", @ann, false)])
        })

      assert derived.collab_others.document_away == []
    end

    test "an away person stays away when Leaf drops the kept caret" do
      editors = [in_doc(@ann, "Ann", ["s1"])]

      first =
        derive(%{post_editors: editors, leaf_collab: room([caret("s1", "Ann", @ann, false)])})

      assert [%{uuid: @ann}] = first.collab_others.document_away

      # idle_after later: the caret is gone, Ann's presence is not.
      later =
        derive(%{post_editors: editors, leaf_collab: room([]), caret_focus: first.caret_focus})

      assert [%{uuid: @ann}] = later.collab_others.document_away

      # Back in the text: here.
      back =
        derive(%{
          post_editors: editors,
          leaf_collab: room([caret("s1", "Ann", @ann, true)]),
          caret_focus: later.caret_focus
        })

      assert back.collab_others.document_away == []

      # A new session (a reconnect) is not the old one's state.
      gone =
        derive(%{
          post_editors: [in_doc(@ann, "Ann", ["s3"])],
          leaf_collab: room([]),
          caret_focus: first.caret_focus
        })

      assert gone.collab_others.document_away == []
      assert gone.caret_focus == %{}
    end
  end

  test "a presence without a language goes on no language" do
    derived = derive(%{post_editors: [entry(@ann, nil), entry(@ben, "de-DE")]})

    assert derived.collab_others.document == []
    refute Map.has_key?(derived.collab_others.languages, nil)
    refute Enum.any?(derived.languages_elsewhere, fn {lang, _} -> is_nil(lang) end)
    # With the version's faces it still is.
    assert length(derived.collab_others.versions[1]) == 2
  end

  test "a lone language on the line: the faces go after it with the code" do
    derived =
      derive(%{
        post: %{uuid: "p", available_languages: ["en-US"], language_statuses: %{}},
        all_enabled_languages: ["en-US"],
        current_language_known: false,
        post_editors: [entry(@ben, "de-DE")]
      })

    assert derived.language_line?
    assert length(derived.editor_languages) == 1
    refute derived.language_faces_on_line?
    assert [{"de-DE", [_]}] = derived.languages_elsewhere
  end

  test "no language line: someone in another language still shows", ctx do
    _ben = open(ctx, @ben, "ben-live@example.com", "de-DE")

    {:ok, _} =
      Settings.update_json_setting("languages_config", %{
        "languages" => [
          %{
            "code" => "en-US",
            "name" => "English",
            "is_default" => true,
            "is_enabled" => true,
            "position" => 0
          }
        ]
      })

    ann = open(ctx, @ann, "ann-live@example.com")
    refute assigns_of(ann).language_line?
    refute has_element?(ann, "#editor-language-line")
    assert has_element?(ann, "#editor-languages-elsewhere #language-people-de-DE", "DE-DE")
  end
end
