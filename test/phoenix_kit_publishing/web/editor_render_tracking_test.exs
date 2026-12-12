defmodule PhoenixKit.Modules.Publishing.Web.EditorRenderTrackingTest do
  @moduledoc """
  A keystroke in a live document changes `@leaf_collab` on every editor in
  it. The editor's template must stay change-tracked, so that change
  re-renders only what reads it: a template variable or a helper handed
  `assigns` used to re-render — and re-send — the whole page (the toolbar,
  the metadata form, every Leaf attribute) to every editor on every
  keystroke.
  """

  use PhoenixKitPublishing.LiveCase, async: false

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Web.Components.AccessPanel
  alias PhoenixKit.Modules.Publishing.Web.Editor
  alias PhoenixKit.Settings
  alias PhoenixKitPublishing.Test.Repo, as: TestRepo

  @ann "019cce93-0000-7000-8000-0000000c0aa1"
  @ben "019cce93-0000-7000-8000-0000000c0bb2"

  setup do
    for {uuid, email} <- [{@ann, "ann-live@example.com"}, {@ben, "ben-live@example.com"}] do
      TestRepo.query!(
        """
        INSERT INTO phoenix_kit_users (uuid, email, first_name, hashed_password, inserted_at, updated_at)
        VALUES ($1::uuid, $2, $3, 'x', now(), now())
        ON CONFLICT (email) DO NOTHING
        """,
        [Ecto.UUID.dump!(uuid), email, "X"]
      )
    end

    {:ok, group} = Groups.add_group("Tracked #{System.unique_integer([:positive])}", mode: "slug")
    {:ok, post} = Posts.create_post(group["slug"], %{title: "Tracked", slug: "tracked"})

    {:ok, _} =
      Publishing.update_post(
        group["slug"],
        post,
        %{"content" => "Hello there.", "status" => "draft"},
        publish: false
      )

    %{slug: group["slug"], uuid: post[:uuid]}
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

  defp type(view, at, insert, seq) do
    %{revision: revision} = assigns_of(view).leaf_collab

    send(
      view.pid,
      {:leaf_operation,
       %{
         editor_id: "content-editor",
         at: at,
         remove: 0,
         insert: insert,
         rendered: %{at: at, remove: 0, insert: insert},
         revision: revision,
         seq: seq,
         base_length: nil,
         debug: nil
       }}
    )
  end

  # Everything `pid` sends its client while `fun` runs: the rendered diffs
  # and the pushed events, as the socket would carry them.
  defp client_messages(pids, fun) do
    test = self()
    tracer = spawn(fn -> collect(test, []) end)
    for pid <- pids, do: :erlang.trace(pid, true, [:send, {:tracer, tracer}])
    fun.()
    for pid <- pids, do: :erlang.trace(pid, false, [:send])
    send(tracer, :done)

    receive do
      {:collected, messages} -> messages
    after
      5_000 -> flunk("no trace report")
    end
  end

  # How often `pids` call `mfa` while `fun` runs.
  defp calls_to(mfa, pids, fun) do
    test = self()
    tracer = spawn(fn -> count_calls(test, 0) end)
    :erlang.trace_pattern(mfa, true, [:local])
    for pid <- pids, do: :erlang.trace(pid, true, [:call, {:tracer, tracer}])
    fun.()
    for pid <- pids, do: :erlang.trace(pid, false, [:call])
    :erlang.trace_pattern(mfa, false, [:local])
    send(tracer, :done)

    receive do
      {:calls, count} -> count
    after
      5_000 -> flunk("no trace report")
    end
  end

  defp count_calls(test, count) do
    receive do
      {:trace, _pid, :call, _mfa} -> count_calls(test, count + 1)
      :done -> send(test, {:calls, count})
    end
  end

  defp collect(test, acc) do
    receive do
      {:trace, from, :send, %Phoenix.Socket.Message{} = msg, _to} ->
        collect(test, [{from, msg} | acc])

      {:trace, _from, :send, _msg, _to} ->
        collect(test, acc)

      :done ->
        send(test, {:collected, Enum.reverse(acc)})
    end
  end

  test "a keystroke re-renders neither the toolbar nor the metadata form, for anyone", ctx do
    ann = open(ctx, @ann, "ann-live@example.com")
    ben = open(ctx, @ben, "ben-live@example.com")
    # The first keystroke flips the Saved indicator; measure the next ones.
    type(ann, 12, "!", 1)
    _ = render(ben)

    messages =
      client_messages([ann.pid, ben.pid], fn ->
        for i <- 2..4, do: type(ann, 12 + i - 1, "!", i)
        _ = render(ann)
        _ = render(ben)
        assert assigns_of(ben).leaf_collab.content == "Hello there.!!!!"
      end)

    diffs = for {_pid, %{event: "diff", payload: payload}} <- messages, do: inspect(payload)
    assert diffs != []

    for diff <- diffs do
      refute diff =~ "status-pill", "the status row was re-sent on a keystroke"
      refute diff =~ "settings-display", "the settings drawer was re-sent on a keystroke"
      refute diff =~ "post-featured-checkbox", "the metadata form was re-sent on a keystroke"
      refute diff =~ "open_new_version_modal", "the toolbar was re-sent on a keystroke"
    end

    # The typist's own messages carry Leaf's acknowledgements and nothing of
    # the page. (About 1.4 KB a keystroke, nearly all of it Leaf's own
    # component re-sending its attributes on each `send_update`; the page
    # used to add another 5 KB.)
    typist_bytes =
      for {pid, msg} <- messages, pid == ann.pid, reduce: 0 do
        acc -> acc + :erlang.external_size(msg)
      end

    assert typist_bytes < 3 * 2_500
  end

  # The template of `render/1`, as written: the `~H` sigil right after
  # `def render(assigns)`.
  defp render_template do
    source = File.read!("lib/phoenix_kit_publishing/web/editor.ex")
    [_, after_def] = String.split(source, "  def render(assigns) do\n", parts: 2)
    [_, template_and_rest] = String.split(after_def, ~s(~H"""\n), parts: 2)
    [template, _] = String.split(template_and_rest, ~s(\n    """\n), parts: 2)
    template
  end

  test "render/1's template has no template variable and hands no helper `assigns`" do
    template = render_template()
    assert template =~ "media-selector-modal"

    variables = Regex.scan(~r/<%\s*[a-z_][A-Za-z0-9_]*[?!]?\s*=(?![=>~])/, template)
    assert variables == [], "template variables in render/1: #{inspect(variables)}"

    handed = Regex.scan(~r/assigns\[|\(assigns\)|assigns\./, template)
    assert handed == [], "`assigns` read in render/1's template: #{inspect(handed)}"
  end

  describe "a keystroke in another language" do
    setup ctx do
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

      {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.uuid, "de-DE", 1)
      {:ok, german} = Publishing.read_post_by_uuid(ctx.uuid, "de-DE", 1)

      {:ok, _} =
        Publishing.update_post(
          ctx.slug,
          german,
          %{
            "title" => "Geteilt",
            "content" => "Hallo.",
            "published_at" => "2020-06-01T10:00:00Z",
            "custom_fields" => %{"package" => "billing"}
          },
          publish: false
        )

      :ok
    end

    test "re-sends nothing after the settings form either", ctx do
      ann = open(ctx, @ann, "ann-live@example.com", "de-DE")
      ben = open(ctx, @ben, "ben-live@example.com", "de-DE")
      page = render(ann)
      assert page =~ "clear-translation-button"
      # The date field (core's or the browser's) carries the stored date.
      assert page =~ ~s(value="2020-06-01T)
      assert page =~ "billing"
      type(ann, 6, "!", 1)
      _ = render(ben)

      messages =
        client_messages([ann.pid, ben.pid], fn ->
          for i <- 2..4, do: type(ann, 6 + i - 1, "!", i)
          _ = render(ann)
          _ = render(ben)
          assert assigns_of(ben).leaf_collab.content == "Hallo.!!!!"
        end)

      diffs = for {_pid, %{event: "diff", payload: payload}} <- messages, do: inspect(payload)
      assert diffs != []

      for diff <- diffs do
        refute diff =~ "Clear translation", "the clear-translation button was re-sent"
        refute diff =~ "Displays as:", "the published-at preview was re-sent"
        refute diff =~ "billing", "the custom fields were re-sent"
        refute diff =~ "Copy from v", "the new-version modal was re-sent"
        refute diff =~ "Leave without saving", "the cancel modal was re-sent"
      end

      # The access panel (after the settings form) is not even updated.
      updates =
        calls_to({AccessPanel, :update, 2}, [ann.pid, ben.pid], fn ->
          for i <- 5..7, do: type(ann, 6 + i - 1, "!", i)
          _ = render(ann)
          _ = render(ben)
          assert assigns_of(ben).leaf_collab.content == "Hallo.!!!!!!!"
        end)

      assert updates == 0, "the access panel was updated #{updates} times on keystrokes"
    end
  end

  test "Leaf's content attribute stays the text the session joined with", ctx do
    ann = open(ctx, @ann, "ann-live@example.com")
    before = assigns_of(ann)
    assert before.leaf_content == "Hello there."

    type(ann, 12, "!", 1)
    _ = render(ann)

    # The room's text moved on; the attribute Leaf reads once at mount did
    # not, so the parent's re-render hands Leaf nothing to take as a new
    # document.
    assert assigns_of(ann).leaf_collab.content == "Hello there.!"
    assert assigns_of(ann).leaf_content == "Hello there."
  end

  test "render_assigns/1 follows the assigns it derives from" do
    base = %{
      readonly?: false,
      translation_locked?: false,
      is_autosaving: false,
      leaf_collab: nil,
      content: "Body",
      editor_mode: :html,
      collab_doc: nil,
      ai_selected_endpoint_uuid: nil,
      ai_selected_prompt_uuid: nil,
      ai_translation_status: nil
    }

    derived = Editor.render_assigns(base)
    refute derived.edit_disabled?
    assert derived.leaf_content == "Body"
    assert derived.leaf_mode == :html
    # Leaf's own video entries are denied in every document (`Collaborative.deny/1`).
    assert derived.leaf_deny == [:video]
    assert derived.leaf_protect_navigation?

    assert Editor.render_assigns(%{base | translation_locked?: true}).save_disabled?

    refute Editor.render_assigns(base).clear_translation?

    translated =
      Map.merge(base, %{
        is_primary_language: false,
        current_language: "de-DE",
        post: %{available_languages: ["en-US", "de-DE"]}
      })

    assert Editor.render_assigns(translated).clear_translation?
    refute Editor.render_assigns(%{translated | current_language: "fr-FR"}).clear_translation?
    refute Editor.render_assigns(%{translated | is_primary_language: true}).clear_translation?
    assert Editor.render_assigns(%{base | is_autosaving: true}).save_disabled?

    live = %{
      base
      | collab_doc: "doc",
        leaf_collab: %{session_id: "s1", content: "Room text", conflict: true, collaboration: %{}}
    }

    derived = Editor.render_assigns(live)
    assert derived.leaf_conflict?
    assert derived.leaf_mode == :markdown
    assert derived.leaf_deny == [:html_mode, :video]
    refute derived.leaf_protect_navigation?
    assert derived.leaf_content_pin == {"s1", "Room text"}

    # Same session, newer text: the pinned text stays.
    moved = put_in(live.leaf_collab.content, "Room text, typed on")

    assert Editor.render_assigns(Map.put(moved, :leaf_content_pin, {"s1", "Room text"})).leaf_content ==
             "Room text"

    # Another session (a switch, a reconnect): its own text.
    rejoined = %{moved | leaf_collab: %{moved.leaf_collab | session_id: "s2"}}

    assert Editor.render_assigns(Map.put(rejoined, :leaf_content_pin, {"s1", "Room text"})).leaf_content ==
             "Room text, typed on"
  end
end
