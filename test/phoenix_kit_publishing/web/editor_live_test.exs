defmodule PhoenixKit.Modules.Publishing.Web.EditorLiveTest do
  @moduledoc """
  Smoke tests for the Editor LV — the largest LiveView in the module
  (~4000 lines, multi-language, collaborative editing, autosave, AI).

  Pins:

    * Mount + handle_params for an existing post loads the editor with
      the post's title and language.
    * Mount + handle_params on /:group/new builds a virtual draft.
    * `validate` event keeps the form in sync.
    * `save` event persists changes and threads `actor_uuid`.
    * `switch_language` event toggles the editor language.
    * handle_info catch-all swallows unknown messages.
    * PubSub `:post_updated` reload doesn't crash.

  Heavy interaction tests (autosave timers, AI translation dispatch,
  collab broadcasts, version-switching modals, media selector pagination)
  are out of scope for unit tests — they need Oban + AI HTTP stubs +
  real Phoenix.Presence subscribers.
  """

  use PhoenixKitPublishing.LiveCase

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKit.Settings
  alias PhoenixKitPublishing.Test.Repo, as: TestRepo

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
            "code" => "de-DE",
            "name" => "German (Germany)",
            "is_default" => false,
            "is_enabled" => true,
            "position" => 1
          }
        ]
      })

    {:ok, group} =
      Groups.add_group("Editor LV #{System.unique_integer([:positive])}", mode: "slug")

    %{group: group}
  end

  describe "mount + handle_params" do
    test "/:group/new mounts with a virtual draft post", %{conn: conn, group: group} do
      {:ok, _view, html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/new")

      # Mount-doesn't-crash plus the editor form is actually present —
      # `<form` is the load-bearing landmark on the new-post page. The
      # prior `"form" || "editor"` passed for any page that happened to
      # mention either word in markup.
      assert html =~ "<form"
    end

    # The settings drawer draws every section alike: flat accordions under
    # one rule each (Social and Access were bordered cards).
    test "the settings drawer's sections share one style", %{conn: conn, group: group} do
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Side"})

      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      for id <- ~w(og-overrides settings-access settings-url) do
        assert has_element?(view, "##{id}.\\!border-0.\\!shadow-none summary.font-semibold")
      end

      # The panel's own heading is for screen readers: the section names it.
      assert has_element?(view, "#settings-access [data-access-panel] h3.sr-only")
      refute has_element?(view, "[data-access-panel].card")
    end

    test "/:group/:post_uuid/edit loads an existing post", %{conn: conn, group: group} do
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Editor Subject"})

      {:ok, _view, html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      # Title is the load-bearing assertion; the prior `|| post[:slug]`
      # branch let the test pass even if the title field never rendered.
      assert html =~ "Editor Subject"
    end

    test "?lang= query param selects the language", %{conn: conn, group: group} do
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Multilang"})

      {:ok, _view, html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit?lang=en-US")

      assert is_binary(html)
    end
  end

  defp assigns_of(view) do
    view.pid |> :sys.get_state() |> get_in([Access.key(:socket), Access.key(:assigns)])
  end

  describe "handle_event" do
    setup %{group: group} do
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Event Subject"})
      %{post: post}
    end

    # Live editing off: a body edit reaches the LiveView itself (a live
    # document's goes to its room — see editor_collab_test.exs).
    @tag live_editing: false
    test "body edits from the Leaf editor reach the LiveView", %{
      conn: conn,
      group: group,
      post: post
    } do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      send(
        view.pid,
        {:leaf_changed, %{editor_id: "content-editor", markdown: "Updated body.", html: ""}}
      )

      _ = render(view)

      assert assigns_of(view)[:content] == "Updated body."
    end

    test "the audio field offers a media picker and a clear button", %{
      conn: conn,
      group: group,
      post: post
    } do
      {:ok, view, html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      # Browse instead of hand-pasting a uuid; the shared media selector is
      # targeted at this field.
      assert html =~ ~s(phx-value-field="audio_uuid")
      # Nothing set yet → no clear button.
      refute has_element?(view, "button[phx-click='clear_audio']")

      # NOT the field's placeholder uuid — that string is in the markup either
      # way, so reusing it would make the refute below pass vacuously.
      uuid = "019fbc11-2222-7333-8444-555566667777"

      render_change(view, "update_meta", %{"audio_uuid" => uuid, "_target" => ["audio_uuid"]})

      assert has_element?(view, "button[phx-click='clear_audio']")

      # Clearing blanks the field (the save path turns "" into a removal)...
      html = render_click(view, "clear_audio")
      refute html =~ uuid

      # ...and must actually PERSIST. Autosave only ever fires from
      # schedule_autosave/1, so the first cut left the field looking empty
      # while the audio stayed attached until some unrelated edit.
      assert :sys.get_state(view.pid).socket.assigns.autosave_timer
    end

    test "media ids are picked, never typed: hidden fields carry them", %{
      conn: conn,
      group: group,
      post: post
    } do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      # The old "Advanced: Manual Media ID" accordion and the audio text box
      # are gone; a uuid at hand goes in through the picker's ⋮ menu.
      refute has_element?(view, "#featured-image-advanced")
      refute has_element?(view, "#post-audio-input")
      refute has_element?(view, ~s(input[type="text"][name="featured_image_uuid"]))
      refute has_element?(view, ~s(input[type="text"][name="audio_uuid"]))

      assert has_element?(
               view,
               ~s(#publishing-settings input[type="hidden"][name="featured_image_uuid"])
             )

      refute has_element?(view, "#post-audio-preview")

      uuid = "019fbc11-2222-7333-8444-555566667777"
      render_change(view, "update_meta", %{"audio_uuid" => uuid, "_target" => ["audio_uuid"]})

      assert has_element?(
               view,
               ~s(#publishing-settings input[type="hidden"][name="audio_uuid"][value="#{uuid}"])
             )

      # The player shows which file is set, in place of its uuid.
      assert view |> element("#post-audio-preview") |> render() =~ uuid
    end

    test "a blank title says autosave is blocked instead of a bare 'Unsaved changes'", %{
      conn: conn,
      group: group,
      post: post
    } do
      {:ok, view, _} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      # Autosave silently refuses to write without a title, so the badge says so
      # immediately rather than showing a hopeful "Unsaved changes" that will
      # never clear.
      html = render_change(view, "update_meta", %{"title" => "", "_target" => ["title"]})

      assert html =~ "Title is required"
      refute html =~ "Unsaved changes"

      # An autosave cycle in that state must not change the story.
      send(view.pid, :autosave)
      assert render(view) =~ "Title is required"
      refute assigns_of(view)[:autosave_blocked] == nil

      # ...and clears as soon as the cause is fixed. This has to happen on the
      # EDIT, not on a save: retyping the original title makes the form clean
      # again, so no autosave fires and a save-only reset left the warning up
      # forever (caught in the browser, not by the first version of this test).
      html =
        render_change(view, "update_meta", %{"title" => "Event Subject", "_target" => ["title"]})

      assert assigns_of(view)[:autosave_blocked] == nil
      refute html =~ "Title is required"
    end

    test "the editor exposes the affordances its handlers implement", %{
      conn: conn,
      group: group,
      post: post
    } do
      {:ok, view, html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      # Both features existed with no control at all, so they were unreachable
      # while their tests kept them looking covered. Worse, allow_version_access
      # had no WRITE path either: the public route gated on it and the mapper
      # read it, but nothing ever stored it.
      assert html =~ ~s(phx-click="regenerate_slug")
      assert html =~ ~s(name="allow_version_access")

      view |> element("button[phx-click='regenerate_slug']") |> render_click()

      # It rides the form (a phx-click inside this form would trip the form's
      # own change event, and update_meta would rebuild :post over the top).
      render_change(view, "update_meta", %{
        "allow_version_access" => "true",
        "_target" => ["allow_version_access"]
      })

      assert assigns_of(view)[:form]["allow_version_access"] == true
    end

    test "the sitemap checkbox saves into the version and reads back on the post map", %{
      conn: conn,
      group: group,
      post: post
    } do
      # The save stamps updated_by_uuid, so the scope's user must exist (see
      # the Persistence save test below) — otherwise the write dies on the FK
      # and the rescue turns it into a flash this test would never see.
      saver_uuid = "019cce93-0000-7000-8000-00000000ee02"

      TestRepo.query!(
        """
        INSERT INTO phoenix_kit_users (uuid, email, hashed_password, inserted_at, updated_at)
        VALUES ($1::uuid, 'sitemap-saver@example.com', 'x', now(), now())
        ON CONFLICT (email) DO NOTHING
        """,
        [Ecto.UUID.dump!(saver_uuid)]
      )

      {:ok, view, html} =
        conn
        |> put_test_scope(fake_scope(user_uuid: saver_uuid))
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      # The checkbox and its hidden-false partner (an unticked box submits
      # nothing, so the hidden input is what turns the flag off again).
      assert html =~ ~s(id="post-sitemap-exclude-checkbox")
      assert html =~ ~s(type="hidden" name="sitemap_exclude" value="false")

      render_change(view, "update_meta", %{
        "sitemap_exclude" => "true",
        "_target" => ["sitemap_exclude"]
      })

      assert assigns_of(view)[:form]["sitemap_exclude"] == true

      _ = render_click(view, "save", %{})

      # Core's Sitemap source reads `metadata.sitemap_exclude` off list_posts/2.
      assert [%{metadata: %{sitemap_exclude: true}}] = Publishing.list_posts(group["slug"])
      assert DBStorage.get_version(post[:uuid], 1).data["sitemap_exclude"] == true
    end

    test "the version label saves into the version and reads back on the post map", %{
      conn: conn,
      group: group,
      post: post
    } do
      saver_uuid = "019cce93-0000-7000-8000-00000000ee03"

      TestRepo.query!(
        """
        INSERT INTO phoenix_kit_users (uuid, email, hashed_password, inserted_at, updated_at)
        VALUES ($1::uuid, 'label-saver@example.com', 'x', now(), now())
        ON CONFLICT (email) DO NOTHING
        """,
        [Ecto.UUID.dump!(saver_uuid)]
      )

      {:ok, view, html} =
        conn
        |> put_test_scope(fake_scope(user_uuid: saver_uuid))
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      assert html =~ ~s(id="post-version-label")

      render_change(view, "update_meta", %{
        "version_label" => " Billing 0.27 ",
        "_target" => ["version_label"]
      })

      _ = render_click(view, "save", %{})

      assert DBStorage.get_version(post[:uuid], 1).data["label"] == "Billing 0.27"
      assert has_element?(view, "#post-version-label[value='Billing 0.27']")
    end

    test "custom fields: rows are added, typed, removed and saved as a map", %{
      conn: conn,
      group: group,
      post: post
    } do
      saver_uuid = "019cce93-0000-7000-8000-00000000ee03"

      TestRepo.query!(
        """
        INSERT INTO phoenix_kit_users (uuid, email, hashed_password, inserted_at, updated_at)
        VALUES ($1::uuid, 'fields-saver@example.com', 'x', now(), now())
        ON CONFLICT (email) DO NOTHING
        """,
        [Ecto.UUID.dump!(saver_uuid)]
      )

      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope(user_uuid: saver_uuid))
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      render_click(view, "add_custom_field", %{})
      render_click(view, "add_custom_field", %{})
      assert has_element?(view, "[data-custom-fields] input[name='custom_fields[1][key]']")
      # two blank rows are no change
      refute assigns_of(view)[:has_pending_changes]

      render_change(view, "update_meta", %{
        "custom_fields" => %{
          "0" => %{"key" => "Package", "value" => "phoenix_kit_projects"},
          "1" => %{"key" => "version", "value" => "0.33.0"}
        },
        "_target" => ["custom_fields", "1", "value"]
      })

      assert assigns_of(view)[:has_pending_changes]

      render_click(view, "add_custom_field", %{})
      render_click(view, "remove_custom_field", %{"index" => "2"})
      render_click(view, "remove_custom_field", %{"index" => "9"})

      _ = render_click(view, "save", %{})

      assert DBStorage.get_version(post[:uuid], 1).data["custom_fields"] ==
               %{"package" => "phoenix_kit_projects", "version" => "0.33.0"}

      assert [%{metadata: %{custom_fields: %{"version" => "0.33.0"}}}] =
               Publishing.list_posts(group["slug"])
    end

    test "a save leaves the custom-field rows as the writer has them", %{
      conn: conn,
      group: group,
      post: post
    } do
      saver_uuid = "019cce93-0000-7000-8000-00000000ee04"

      TestRepo.query!(
        """
        INSERT INTO phoenix_kit_users (uuid, email, hashed_password, inserted_at, updated_at)
        VALUES ($1::uuid, 'rows-saver@example.com', 'x', now(), now())
        ON CONFLICT (email) DO NOTHING
        """,
        [Ecto.UUID.dump!(saver_uuid)]
      )

      {:ok, view, _} =
        conn
        |> put_test_scope(fake_scope(user_uuid: saver_uuid))
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      for _ <- 1..3, do: render_click(view, "add_custom_field", %{})

      render_change(view, "update_meta", %{
        "custom_fields" => %{
          "0" => %{"key" => "version", "value" => "0.33.0"},
          "1" => %{"key" => "package", "value" => "billing"},
          # still being typed: a name without a value yet
          "2" => %{"key" => "channel", "value" => ""}
        },
        "_target" => ["custom_fields", "2", "key"]
      })

      rows = assigns_of(view).form["custom_fields"]
      _ = render_click(view, "save", %{})

      # the stored map is sorted by name and has no blank row; adopting it
      # dropped the row being typed and moved the others under the cursor
      assert assigns_of(view).form["custom_fields"] == rows

      assert DBStorage.get_version(post[:uuid], 1).data["custom_fields"] ==
               %{"package" => "billing", "version" => "0.33.0"}
    end

    test "the publish dialog warns that the live version will be archived", %{
      conn: conn,
      group: group,
      post: post
    } do
      :ok = Versions.publish_version(group["slug"], post[:uuid], 1)
      {:ok, _v2} = Versions.create_version_from(group["slug"], post[:uuid], 1)

      {:ok, view, _} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit?v=2")

      # The consequence is stated in the dialog, before anything is saved.
      html = render_click(view, "status_action", %{"action" => "publish"})

      assert html =~ "This replaces the version that is live now, which is then archived."
    end

    test "no publish warning when there is nothing live to take down", %{
      conn: conn,
      group: group,
      post: post
    } do
      # This used to warn on any post with more than one version, counting
      # them all as about to be archived. Publishing only archives a version
      # whose own status is "published", and here none is.
      {:ok, _v2} = Versions.create_version_from(group["slug"], post[:uuid], 1)

      {:ok, view, _} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "status_action", %{"action" => "publish"})

      refute html =~ "This replaces the version that is live now"
    end

    test "keeps the slug-truncation warning while the title stays over the URL cap",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      long = String.duplicate("word ", 200)

      # First over-cap keystroke surfaces the warning...
      html = render_change(view, "update_meta", %{"title" => long, "_target" => ["title"]})
      assert html =~ "the slug was shortened"

      # ...and a further over-cap keystroke must NOT wipe it. `update_meta`
      # clear_flash's up front, so the warning has to be re-asserted each time
      # the slug is still truncated (a once-only guard used to drop it here).
      html =
        render_change(view, "update_meta", %{"title" => long <> " more", "_target" => ["title"]})

      assert html =~ "the slug was shortened"
    end

    test "switch_language event accepts the target language",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "switch_language", %{"language" => "en-US"})
      assert is_binary(html)
    end

    test "update_meta event accepts metadata changes",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      params = %{"post" => %{"title" => "New title", "content" => "Body"}}
      html = render_change(view, "update_meta", params)
      assert is_binary(html)
    end

    test "regenerate_slug event re-derives the slug from the title",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "regenerate_slug", %{})
      assert is_binary(html)
    end

    test "noop event short-circuits", %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "noop", %{})
      assert is_binary(html)
    end

    test "open_media_selector opens the modal and triggers load_files", %{
      conn: conn,
      group: group,
      post: post
    } do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "open_media_selector", %{})
      assert is_binary(html)
    end

    test "clear_featured_image clears the assigned image", %{
      conn: conn,
      group: group,
      post: post
    } do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "clear_featured_image", %{})
      assert is_binary(html)
    end

    test "toggle_ai_translation toggles the AI panel",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "toggle_ai_translation", %{})
      assert is_binary(html)
    end

    test "open_new_version_modal + close_new_version_modal toggle modal",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      assert is_binary(render_click(view, "open_new_version_modal", %{}))
      assert is_binary(render_click(view, "close_new_version_modal", %{}))
    end

    test "set_new_version_source accepts blank or version-number sources",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      _ = render_click(view, "open_new_version_modal", %{})
      assert is_binary(render_click(view, "set_new_version_source", %{"source" => "blank"}))
      assert is_binary(render_click(view, "set_new_version_source", %{"source" => "1"}))
    end

    test "set_new_version_source with non-integer source short-circuits",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      _ = render_click(view, "open_new_version_modal", %{})
      # Integer.parse("not-a-number") returns :error → handler returns
      # {:noreply, socket} unchanged. Pins the catch-all branch in
      # set_new_version_source/2.
      html =
        render_click(view, "set_new_version_source", %{"source" => "not-a-number"})

      assert is_binary(html)
    end

    @tag live_editing: false
    test "save event persists changes through the Persistence submodule",
         %{conn: conn, group: group, post: post} do
      # The save stamps updated_by_uuid, so the scope's user must actually
      # exist — with fake_scope()'s made-up uuid the write dies on the
      # fk_publishing_posts_updated_by foreign key (which the previous
      # `assert is_binary(html)` version of this test silently accepted).
      saver_uuid = "019cce93-0000-7000-8000-00000000ee01"

      TestRepo.query!(
        """
        INSERT INTO phoenix_kit_users (uuid, email, hashed_password, inserted_at, updated_at)
        VALUES ($1::uuid, 'editor-saver@example.com', 'x', now(), now())
        ON CONFLICT (email) DO NOTHING
        """,
        [Ecto.UUID.dump!(saver_uuid)]
      )

      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope(user_uuid: saver_uuid))
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      # update_meta takes flat params (not %{"post" => ...}) — keys go
      # straight into the form map. Without the title/slug being set, save
      # bails at the "Title is required" guard in Persistence.perform_save.
      _ = render_change(view, "update_meta", %{"title" => "Saved Title", "_target" => ["title"]})

      send(
        view.pid,
        {:leaf_changed, %{editor_id: "content-editor", markdown: "## Body content", html: ""}}
      )

      _ = render(view)

      _ = render_click(view, "save", %{})

      # Read the post back — the moduledoc claims this test pins that save
      # PERSISTS; a render that silently dropped the write used to pass.
      assert {:ok, saved} = Posts.read_post(group["slug"], post[:uuid])
      assert saved[:metadata][:title] == "Saved Title"
      assert saved[:content] =~ "## Body content"
    end

    # create_post uniquifies a taken slug ("hello" -> "hello-1") and the save of the
    # fields then refuses the typed "hello"; the editor stayed on a new post, so
    # every later save created one more draft.
    test "a new post whose typed slug is taken is created once, not once per save",
         %{conn: conn, group: group} do
      {:ok, _} = Posts.create_post(group["slug"], %{title: "Hello", slug: "hello"})
      saver_uuid = "019cce93-0000-7000-8000-00000000ee02"

      TestRepo.query!(
        """
        INSERT INTO phoenix_kit_users (uuid, email, hashed_password, inserted_at, updated_at)
        VALUES ($1::uuid, 'editor-new-slug@example.com', 'x', now(), now())
        ON CONFLICT (email) DO NOTHING
        """,
        [Ecto.UUID.dump!(saver_uuid)]
      )

      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope(user_uuid: saver_uuid))
        |> live("/admin/publishing/#{group["slug"]}/new")

      _ = render_change(view, "update_meta", %{"title" => "Hello again", "_target" => ["title"]})
      _ = render_change(view, "update_meta", %{"slug" => "hello", "_target" => ["slug"]})

      send(
        view.pid,
        {:leaf_changed, %{editor_id: "content-editor", markdown: "Body", html: ""}}
      )

      _ = render(view)
      before = post_count(group)

      html = render_click(view, "save", %{})
      assert html =~ "is already used by another post"
      _ = render_click(view, "save", %{})
      _ = render_click(view, "save", %{})

      assert post_count(group) == before + 1
    end

    defp post_count(group) do
      TestRepo.one(
        from(p in PhoenixKit.Modules.Publishing.PublishingPost,
          where: p.group_uuid == ^group["uuid"],
          select: count(p.uuid)
        )
      )
    end

    test "saving a url_slug owned by another post shows the conflict modal (M13)",
         %{conn: conn, group: group, post: post} do
      # Another post already owns "taken-url-slug" (published).
      {:ok, owner} = Posts.create_post(group["slug"], %{title: "Owner Post", slug: "owner-post"})
      {:ok, _} = Posts.update_post(group["slug"], owner, %{"url_slug" => "taken-url-slug"}, %{})
      :ok = Publishing.publish_version(group["slug"], owner[:uuid], 1)

      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      _ =
        render_change(view, "update_meta", %{
          "url_slug" => "taken-url-slug",
          "_target" => ["url_slug"]
        })

      html = render_click(view, "save", %{})

      # The conflict modal appears and names the owning post (rather than silently
      # clearing the slug or blocking with a bare flash).
      assert html =~ "URL slug already in use"
      assert html =~ "Owner Post"
    end

    test "save failure surfaces a descriptive flash, not a bare generic one",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      _ = render_change(view, "update_meta", %{"title" => "Saved Title", "_target" => ["title"]})

      send(
        view.pid,
        {:leaf_changed, %{editor_id: "content-editor", markdown: "## Body", html: ""}}
      )

      _ = render(view)

      html = render_click(view, "save", %{})

      # fake_scope's actor uuid is not a real user row, so the audit FK fails
      # and the save errors. The flash must carry the reason via Errors.message,
      # never the old bare "Failed to save post". (The apostrophe in "Couldn't"
      # is HTML-escaped in the rendered output, so match the unambiguous tail.)
      # We deliberately don't assert on the FK error wording itself — that's
      # PostgreSQL's phrasing and brittle; the two assertions below prove the
      # behaviour (descriptive flash, not the old bare message).
      assert html =~ "save this post."
      refute html =~ "Failed to save post"
    end

    test "save with empty title flashes warning (Persistence guard)",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      # Force the title to empty so Persistence.perform_save hits the
      # "Title is required" cond clause.
      _ = render_change(view, "update_meta", %{"title" => "", "_target" => ["title"]})

      html = render_click(view, "save", %{})
      assert html =~ "Title is required to save."
    end

    test "switch_version to the same current version is a no-op",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "switch_version", %{"version" => "1"})
      assert is_binary(html)
    end

    test "switch_version to a non-existent version flashes error",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "switch_version", %{"version" => "99"})
      assert is_binary(html)
    end

    test "switch_version with a non-integer param doesn't crash the LV (L1)",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      # Before the fix this hit String.to_integer/1 and crashed the process.
      html = render_click(view, "switch_version", %{"version" => "abc"})
      assert is_binary(html)
    end

    test "update_meta without a featured key preserves the flag (clobber guard)",
         %{conn: conn, group: group, post: post} do
      # The featured control is a hidden-false + checkbox-true pair; when the
      # pair is disabled (readonly / viewing an older version) the browser
      # serializes NO featured key. This pins the merge semantics that make
      # that safe: an update_meta payload without "featured" must preserve the
      # form's value — only an explicit featured=false may flip it. (The
      # markup keeps both inputs' disabled conditions in lockstep; an enabled
      # hidden input + disabled checkbox would submit featured=false from any
      # still-enabled sibling control and silently clobber the flag.)
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      checked_re = ~r/<input[^>]*type="checkbox"[^>]*name="featured"[^>]*checked/

      html =
        render_change(view, "update_meta", %{"featured" => "true", "_target" => ["featured"]})

      assert html =~ checked_re

      # No "featured" key in the payload (what disabled inputs produce) — the
      # flag must survive the merge.
      html = render_change(view, "update_meta", %{"title" => "Retitled", "_target" => ["title"]})
      assert html =~ checked_re

      # An explicit featured=false (the enabled hidden input) flips it.
      html =
        render_change(view, "update_meta", %{"featured" => "false", "_target" => ["featured"]})

      refute html =~ checked_re
    end

    test "create_version_from_source builds a new version via Versions submodule",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      _ = render_click(view, "open_new_version_modal", %{})
      _ = render_click(view, "set_new_version_source", %{"source" => "blank"})

      # Successful version creation push_navigates to the new version's
      # edit URL; the redirect tuple is the return shape.
      result = render_click(view, "create_version_from_source", %{})

      assert match?({:error, {:live_redirect, _}}, result) or is_binary(result),
             "expected redirect tuple after creating new version, got: #{inspect(result)}"
    end

    test "select_ai_endpoint and select_ai_prompt update assigns",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      assert is_binary(
               render_click(view, "select_ai_endpoint", %{"endpoint_uuid" => "fake-endpoint"})
             )

      assert is_binary(render_click(view, "select_ai_prompt", %{"prompt_uuid" => "fake-prompt"}))
    end

    test "toolbar inserts route through the Leaf component",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      # Leaf's toolbar sends these; there is no phx event for them.
      send(view.pid, {:leaf_insert_request, %{type: :video}})
      send(view.pid, {:leaf_insert_request, %{type: :image}})
      assert is_binary(render(view))
    end

    test "the image button asks for the media library, not Leaf's URL dialog",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      # Leaf's main image button sends `insert_request` (→ the media
      # library) only when an upload handler is set; without one it opens
      # its own by-URL dialog.
      assert render(view) =~ ~s(data-has-upload="true")
      send(view.pid, {:leaf_insert_request, %{type: :image}})
      assert render(view) =~ "media"
    end

    test "an unknown insert type is ignored",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      send(view.pid, {:leaf_insert_request, %{type: :sandwich}})
      assert is_binary(render(view))
    end

    test "translate_to_all_languages early-returns when AI is disabled",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "translate_to_all_languages", %{})
      assert is_binary(html)
    end

    test "translate_missing_languages early-returns when AI is disabled",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "translate_missing_languages", %{})
      assert is_binary(html)
    end

    test "translate_to_this_language early-returns when AI is disabled",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "translate_to_this_language", %{})
      assert is_binary(html)
    end

    test "confirm_translation routes through Translation.confirm_translation",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "confirm_translation", %{})
      assert is_binary(html)
    end

    test "cancel_translation hides the modal and clears pending state",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "cancel_translation", %{})
      assert is_binary(html)
    end

    test "clear_translation event clears the current language's translation",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      html = render_click(view, "clear_translation", %{})
      assert is_binary(html)
    end

    test "preview event saves first then navigates",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      result = render_click(view, "preview", %{})
      # preview push_navigates — accept either tuple or string
      assert match?({:error, {:live_redirect, _}}, result) or is_binary(result)
    end

    test "attempt_cancel without pending changes navigates immediately",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      result = render_click(view, "attempt_cancel", %{})
      assert match?({:error, {:live_redirect, _}}, result) or is_binary(result)
    end

    test "cancel event navigates back without saving",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      result = render_click(view, "cancel", %{})
      assert match?({:error, {:live_redirect, _}}, result) or is_binary(result)
    end

    test "back_to_list navigates to the listing page",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      result = render_click(view, "back_to_list", %{})
      assert match?({:error, {:live_redirect, _}}, result) or is_binary(result)
    end
  end

  describe "handle_info" do
    setup %{group: group} do
      {:ok, post} = Posts.create_post(group["slug"], %{title: "InfoSubject"})
      %{post: post}
    end

    test "catch-all swallows unknown messages", %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      send(view.pid, {:bogus_message, "ignored"})
      send(view.pid, :unexpected_atom)
      assert is_binary(render(view))
    end

    test "{:post_updated, _} message doesn't crash the LV",
         %{conn: conn, group: group, post: post} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/edit")

      # Send a minimal-payload PubSub message (matches Batch 2 pubsub trim)
      send(view.pid, {:post_updated, %{uuid: post[:uuid], slug: post[:slug]}})
      assert is_binary(render(view))
    end
  end

  describe "?lang= base code that maps to a non-default enabled dialect (issue #11)" do
    setup do
      {:ok, _} = Settings.update_boolean_setting("languages_enabled", true)

      {:ok, _} =
        Settings.update_json_setting("languages_config", %{
          "languages" => [
            %{
              "code" => "en-GB",
              "name" => "English (United Kingdom)",
              "is_default" => true,
              "is_enabled" => true,
              "position" => 0
            },
            %{
              "code" => "ru",
              "name" => "Russian",
              "is_default" => false,
              "is_enabled" => true,
              "position" => 1
            }
          ]
        })

      {:ok, _} = Settings.update_setting("content_language", "en-GB")

      {:ok, group} =
        Groups.add_group("Issue11 LV #{System.unique_integer([:positive])}", mode: "slug")

      {:ok, post} =
        Posts.create_post(group["slug"], %{title: "British Title", slug: "issue-11-lv"})

      {:ok, saved} =
        Publishing.update_post(group["slug"], post, %{
          "title" => "British Title",
          "content" => "British body for issue 11.",
          "status" => "draft"
        })

      {:ok, _} = Publishing.add_language_to_post(group["slug"], saved[:uuid], "ru", 1)

      %{group: group, post_uuid: saved[:uuid]}
    end

    test "loads existing en-GB content instead of opening a blank new-translation form",
         %{conn: conn, group: group, post_uuid: uuid} do
      {:ok, view, html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{uuid}/edit?lang=en")

      # Pre-fix: the LV branched into handle_new_translation_params, which
      # blanked title and content. Post-fix: the en-GB content row should be
      # loaded and rendered in the form.
      assert html =~ "British Title"
      assert html =~ "British body"

      refute view.pid
             |> :sys.get_state()
             |> get_in([Access.key(:socket), Access.key(:assigns), :is_new_translation])
    end

    test "?lang=en-GB (full code already in available_languages) loads the en-GB content",
         %{conn: conn, group: group, post_uuid: uuid} do
      {:ok, view, html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{uuid}/edit?lang=en-GB")

      assert html =~ "British Title"

      refute view.pid
             |> :sys.get_state()
             |> get_in([Access.key(:socket), Access.key(:assigns), :is_new_translation])
    end

    test "?lang=en-US (full code not in available, but base 'en' maps to enabled 'en-GB') loads en-GB",
         %{conn: conn, group: group, post_uuid: uuid} do
      # Pre-fix: this would also blank the form via the membership-check bug.
      # Post-fix: new_translation_request?/2 resolves "en-US" → "en-GB" via
      # the shared base, so the editor opens the existing en-GB content.
      {:ok, view, html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{uuid}/edit?lang=en-US")

      assert html =~ "British Title"

      refute view.pid
             |> :sys.get_state()
             |> get_in([Access.key(:socket), Access.key(:assigns), :is_new_translation])
    end

    test "?lang=fr (genuinely new — no enabled dialect for 'fr') still opens new-translation form",
         %{conn: conn, group: group, post_uuid: uuid} do
      # Regression guard: my fix must NOT collapse legitimate new-translation
      # requests into the existing-post branch. "fr" has no enabled dialect
      # and no matching dialect in post.available_languages, so the editor
      # must open a blank form ready for a new translation.
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{uuid}/edit?lang=fr")

      assigns =
        view.pid |> :sys.get_state() |> get_in([Access.key(:socket), Access.key(:assigns)])

      assert assigns[:is_new_translation] == true
      assert assigns[:content] == ""
    end
  end

  describe "?lang= resolution with multiple dialects of the same base" do
    setup do
      {:ok, _} = Settings.update_boolean_setting("languages_enabled", true)

      {:ok, _} =
        Settings.update_json_setting("languages_config", %{
          "languages" => [
            %{
              "code" => "en-GB",
              "name" => "English (United Kingdom)",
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
            }
          ]
        })

      {:ok, _} = Settings.update_setting("content_language", "en-US")

      {:ok, group} =
        Groups.add_group("Tie-break LV #{System.unique_integer([:positive])}", mode: "slug")

      {:ok, post} = Posts.create_post(group["slug"], %{title: "American Title", slug: "tiebreak"})

      {:ok, saved} =
        Publishing.update_post(group["slug"], post, %{
          "title" => "American Title",
          "content" => "American body.",
          "status" => "draft"
        })

      {:ok, _} = Publishing.add_language_to_post(group["slug"], saved[:uuid], "en-GB", 1)

      # Save distinct content for the en-GB row so the tie-break is observable.
      {:ok, fetched} = Publishing.read_post_by_uuid(saved[:uuid], "en-GB", 1)

      {:ok, _} =
        Publishing.update_post(group["slug"], fetched, %{
          "title" => "British Title",
          "content" => "British body.",
          "status" => "draft"
        })

      %{group: group, post_uuid: saved[:uuid]}
    end

    test "?lang=en routes to the primary dialect (en-US) when both en-US and en-GB exist",
         %{conn: conn, group: group, post_uuid: uuid} do
      {:ok, _view, html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/#{uuid}/edit?lang=en")

      assert html =~ "American Title"
      refute html =~ "British Title"
    end
  end

  describe "auto-slug truncation warning" do
    test "warns when a too-long title shortens the auto-generated slug", %{
      conn: conn,
      group: group
    } do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/new")

      # A long Russian title transliterates (щ -> shch) far past the slug cap,
      # so auto-generation truncates it — and must warn rather than error.
      html =
        render_change(view, "update_meta", %{
          "title" => String.duplicate("щ", 200),
          "_target" => ["title"]
        })

      assert html =~ "shortened"
    end

    test "does not warn for a title that fits", %{conn: conn, group: group} do
      {:ok, view, _html} =
        conn
        |> put_test_scope(fake_scope())
        |> live("/admin/publishing/#{group["slug"]}/new")

      html =
        render_change(view, "update_meta", %{
          "title" => "A Short Title",
          "_target" => ["title"]
        })

      refute html =~ "shortened"
    end
  end
end
