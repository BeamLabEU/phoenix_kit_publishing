defmodule PhoenixKit.Modules.Publishing.Web.EditorComponentDialogTest do
  @moduledoc """
  The editor's PHK component form (`Web.Editor.ComponentDialog`).

  Leaf's video button used to insert `<Video url="">Optional caption
  text</Video>`, a block whose only editor was Leaf's raw source box. It now
  opens a form that asks for the link (or an uploaded file) and inserts a
  finished component; Cancel inserts nothing. The Edit component button
  takes a selected component's source from Leaf's selection and writes the
  edited tag back over its bookmark; a double-click on a component (Leaf's
  `tag_edit`) opens the same form on a ref and writes back with
  `:replace_tag`.
  """

  use PhoenixKitPublishing.LiveCase, async: false

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Web.Editor
  alias PhoenixKit.Modules.Publishing.Web.Editor.ComponentDialog
  alias PhoenixKitPublishing.Test.MediaFixtures

  setup do
    slug = "dialog-#{System.unique_integer([:positive])}"
    {:ok, _} = Groups.add_group(slug, mode: "slug")
    {:ok, post} = Posts.create_post(slug, %{title: "P", slug: "p", content: "Body"})

    {:ok, view, _html} =
      build_conn()
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{slug}/#{post[:uuid]}/edit")

    %{view: view, slug: slug, uuid: post[:uuid]}
  end

  defp assigns_of(view) do
    view.pid |> :sys.get_state() |> get_in([Access.key(:socket), Access.key(:assigns)])
  end

  defp open_video_dialog(view) do
    send(view.pid, {:leaf_insert_request, %{editor_id: "content-editor", type: :video}})
    render(view)
  end

  defp edit_action(view, markdown, bookmark \\ "bm-1") do
    send(
      view.pid,
      {:leaf_toolbar_action,
       %{
         editor_id: "content-editor",
         id: "phk-edit",
         selection: %{text: "", range: nil, markdown: markdown, bookmark: bookmark}
       }}
    )

    render(view)
  end

  # Folded into Leaf's "More" menu a button shows its `glyph`, else a
  # generic icon: each component names one of Leaf's icons.
  test "each folding component button names an icon for Leaf's More menu" do
    known = ~w(heading image video callout link code-block table squares-plus)

    for btn <- Editor.component_toolbar_buttons(),
        Map.get(btn, :collapse) != false do
      assert btn[:glyph] in known, btn.id
    end
  end

  describe "the video button" do
    test "opens the form instead of inserting an empty template", %{view: view} do
      html = open_video_dialog(view)

      assert html =~ ~s(id="component-dialog-form")
      assert html =~ "Choose from media library"
      refute_push_event(view, "leaf-command:content-editor", %{action: "insert_markdown"})
    end

    test "refuses an empty or unplayable link and inserts nothing", %{view: view} do
      open_video_dialog(view)

      html =
        view
        |> form("#component-dialog-form", component: %{"url" => ""})
        |> render_submit()

      assert html =~ "Paste a video link or choose an uploaded video."

      html =
        view
        |> form("#component-dialog-form", component: %{"url" => "https://example.com/page"})
        |> render_change()

      assert html =~ "not a video we can play"

      view
      |> form("#component-dialog-form", component: %{"url" => "javascript:alert(1)"})
      |> render_submit()

      assert assigns_of(view)[:component_dialog]
      refute_push_event(view, "leaf-command:content-editor", %{action: "insert_markdown"})
    end

    test "inserts a normalised, filled component as its own block", %{view: view} do
      open_video_dialog(view)

      view
      |> form("#component-dialog-form",
        component: %{"url" => "https://youtu.be/dQw4w9WgXcQ?t=90", "caption" => "The talk"}
      )
      |> render_submit()

      assert_push_event(view, "leaf-command:content-editor", %{
        action: "insert_markdown",
        text: text
      })

      assert text ==
               ~s(<Video url="https://www.youtube.com/watch?v=dQw4w9WgXcQ" caption="The talk" start="90" />\n\n)

      refute assigns_of(view)[:component_dialog]
    end

    test "shows what the link was read as", %{view: view} do
      open_video_dialog(view)

      html =
        view
        |> form("#component-dialog-form", component: %{"url" => "https://vimeo.com/76979871"})
        |> render_change()

      assert html =~ "Vimeo video 76979871"
    end

    test "cancel inserts nothing", %{view: view} do
      open_video_dialog(view)
      render_click(view, "component_dialog_cancel", %{})

      refute assigns_of(view)[:component_dialog]
      refute render(view) =~ ~s(id="component-dialog-form")
      refute_push_event(view, "leaf-command:content-editor", %{action: "insert_markdown"})
    end

    test "an uploaded video comes from a video-only media picker", %{view: view} do
      open_video_dialog(view)
      render_click(view, "component_dialog_pick_media", %{"field" => "file_uuid"})

      a = assigns_of(view)
      assert a[:show_media_selector]
      assert a[:media_selector_target] == "component_dialog_video"
      # The form steps aside while the picker is open, and keeps its state.
      assert a[:component_dialog].picking == "file_uuid"

      file =
        MediaFixtures.file!(%{
          original_file_name: "clip.mp4",
          mime_type: "video/mp4",
          file_type: "video",
          ext: "mp4"
        })

      send(view.pid, {:media_selected, [file.uuid]})
      html = render(view)

      assert html =~ "clip.mp4"
      assert html =~ "Uploaded video file"
      refute assigns_of(view)[:show_media_selector]

      view |> form("#component-dialog-form", component: %{"caption" => ""}) |> render_submit()

      assert_push_event(view, "leaf-command:content-editor", %{
        action: "insert_markdown",
        text: text
      })

      assert text == ~s(<Video file_uuid="#{file.uuid}" />\n\n)
    end

    test "a long file name stays inside the dialog: cut with an ellipsis, full name on hover",
         %{view: view} do
      open_video_dialog(view)
      render_click(view, "component_dialog_pick_media", %{"field" => "file_uuid"})
      name = String.duplicate("verylongfilename", 12) <> ".mp4"

      file =
        MediaFixtures.file!(%{
          original_file_name: name,
          mime_type: "video/mp4",
          file_type: "video",
          ext: "mp4"
        })

      send(view.pid, {:media_selected, [file.uuid]})

      assert has_element?(
               view,
               "[data-media-label].max-w-full.min-w-0[title='#{name}'] span.min-w-0.truncate",
               name
             )
    end

    test "a picked file that is not a video is refused", %{view: view} do
      open_video_dialog(view)
      render_click(view, "component_dialog_pick_media", %{"field" => "file_uuid"})

      image = MediaFixtures.file!()
      send(view.pid, {:media_selected, [image.uuid]})
      html = render(view)

      assert html =~ "isn&#39;t a video" or html =~ "isn't a video"
      assert assigns_of(view)[:component_dialog].values["file_uuid"] == ""
    end

    test "a read-only editor opens no form", %{view: view} do
      :sys.replace_state(view.pid, fn state ->
        update_in(state.socket.assigns, &Map.put(&1, :translation_locked?, true))
      end)

      open_video_dialog(view)
      refute assigns_of(view)[:component_dialog]
    end
  end

  describe "the headline button" do
    test "asks for the text and width, the selection as its text", %{view: view} do
      send(
        view.pid,
        {:leaf_toolbar_action,
         %{
           editor_id: "content-editor",
           id: "phk-headline",
           selection: %{text: "Big news", range: nil}
         }}
      )

      html = render(view)
      assert html =~ "Insert headline"
      assert assigns_of(view)[:component_dialog].values["body"] == "Big news"
      refute_push_event(view, "leaf-command:content-editor", %{action: "insert_markdown"})

      view
      |> form("#component-dialog-form", component: %{"body" => "Big news", "stretch" => "50"})
      |> render_submit()

      assert_push_event(view, "leaf-command:content-editor", %{
        action: "insert_markdown",
        text: ~s(<Headline stretch="50">Big news</Headline>\n\n)
      })
    end

    test "an empty headline is refused", %{view: view} do
      send(
        view.pid,
        {:leaf_toolbar_action,
         %{editor_id: "content-editor", id: "phk-headline", selection: %{text: "", range: nil}}}
      )

      render(view)

      html =
        view
        |> form("#component-dialog-form", component: %{"body" => "  "})
        |> render_submit()

      assert html =~ "can&#39;t be empty" or html =~ "can't be empty"
      refute_push_event(view, "leaf-command:content-editor", %{action: "insert_markdown"})
    end

    test "editing keeps a hand-written width the list does not offer", %{view: view} do
      html = edit_action(view, ~s(<Headline stretch="20">Hi</Headline>))
      assert html =~ ~s(<option value="20" selected)
    end
  end

  defp tag_edit(view, raw, ref \\ "tag-1") do
    {:ok, tag, attrs, inner} = ComponentDialog.parse(raw)

    send(
      view.pid,
      {:leaf_tag_edit,
       %{
         editor_id: "content-editor",
         ref: ref,
         tag: tag,
         attrs: Map.new(attrs),
         attr_order: Enum.map(attrs, &elem(&1, 0)),
         inner: inner,
         raw: raw
       }}
    )

    render(view)
  end

  describe "double-click on a component (Leaf's tag_edit)" do
    test "the editor hands Leaf the component tags to edit with its form", %{view: view} do
      assert render(view) =~ ~s(data-tag-edit="*")
    end

    test "opens the form on the block's source", %{view: view} do
      html = tag_edit(view, ~s(<Video url="https://youtu.be/dQw4w9WgXcQ" caption="Hi" />))

      dialog = assigns_of(view)[:component_dialog]
      assert dialog.mode == :edit
      assert dialog.tag_ref == "tag-1"
      refute dialog.bookmark
      assert dialog.values["caption"] == "Hi"
      assert html =~ "Edit video"
    end

    test "writes back on the ref, attributes in the order they were written", %{view: view} do
      tag_edit(view, ~s(<Headline data-x="keep" stretch="30" extra="1">Old</Headline>))

      view
      |> form("#component-dialog-form", component: %{"body" => "New", "stretch" => "30"})
      |> render_submit()

      assert_push_event(view, "leaf-command:content-editor", %{
        action: "replace_tag",
        ref: "tag-1",
        markdown: markdown
      })

      assert markdown == ~s(<Headline data-x="keep" stretch="30" extra="1">New</Headline>)
    end

    test "an untouched component goes back as it was", %{view: view} do
      raw = ~s(<CTA href="/go" zeta="z" style="primary" alpha="a">Go</CTA>)
      tag_edit(view, raw)
      dialog = assigns_of(view)[:component_dialog]

      if ComponentDialog.core_cta_styles() do
        assert {:ok, submitted} = ComponentDialog.submit(dialog)
        assert ComponentDialog.to_markup(submitted) == raw
      end
    end

    test "cancel releases the ref and writes nothing", %{view: view} do
      tag_edit(view, ~s(<Headline stretch="30">Hi</Headline>))
      render_click(view, "component_dialog_cancel", %{})

      assert_push_event(view, "leaf-command:content-editor", %{
        action: "release_tag",
        ref: "tag-1"
      })

      refute_push_event(view, "leaf-command:content-editor", %{action: "replace_tag"})
    end

    test "a component without a form goes to Leaf's source editor", %{view: view} do
      for raw <- [~s(<EntityForm slug="contact" />), ~s(<Subheadline>Small</Subheadline>)] do
        tag_edit(view, raw, "ref-" <> raw)
        refute assigns_of(view)[:component_dialog]

        assert_push_event(view, "leaf-command:content-editor", %{
          action: "edit_tag_source",
          ref: "ref-" <> ^raw
        })
      end
    end

    test "a second double-click while a form is open is released", %{view: view} do
      tag_edit(view, ~s(<Headline stretch="30">One</Headline>), "tag-1")
      tag_edit(view, ~s(<Headline stretch="30">Two</Headline>), "tag-2")

      assert assigns_of(view)[:component_dialog].tag_ref == "tag-1"

      assert_push_event(view, "leaf-command:content-editor", %{
        action: "release_tag",
        ref: "tag-2"
      })
    end

    test "another form opened over it releases the ref first", %{view: view} do
      tag_edit(view, ~s(<Headline stretch="30">One</Headline>), "tag-1")
      open_video_dialog(view)

      assert_push_event(view, "leaf-command:content-editor", %{
        action: "release_tag",
        ref: "tag-1"
      })

      assert assigns_of(view)[:component_dialog].tag == "Video"
    end

    test "a version switch closes the form and releases the ref", ctx do
      {:ok, _} = Publishing.create_version_from(ctx.slug, ctx.uuid, 1)
      tag_edit(ctx.view, ~s(<Headline stretch="30">One</Headline>), "tag-1")

      render_patch(ctx.view, "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?v=2")

      assert_push_event(ctx.view, "leaf-command:content-editor", %{
        action: "release_tag",
        ref: "tag-1"
      })

      assert assigns_of(ctx.view)[:component_dialog] == nil
    end

    test "a double-click from the old text during a switch is released", ctx do
      {:ok, _} = Publishing.create_version_from(ctx.slug, ctx.uuid, 1)
      render_patch(ctx.view, "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?v=2")
      # Leaf has not answered the hand-over's flush yet.
      assert is_binary(assigns_of(ctx.view)[:awaiting_buffer_ref])

      tag_edit(ctx.view, ~s(<Headline stretch="30">Old</Headline>), "tag-7")

      assert_push_event(ctx.view, "leaf-command:content-editor", %{
        action: "release_tag",
        ref: "tag-7"
      })

      assert assigns_of(ctx.view)[:component_dialog] == nil
    end

    test "an Edit-component click from the old text during a switch is refused", ctx do
      {:ok, _} = Publishing.create_version_from(ctx.slug, ctx.uuid, 1)
      render_patch(ctx.view, "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?v=2")
      assert is_binary(assigns_of(ctx.view)[:awaiting_buffer_ref])

      edit_action(ctx.view, ~s(<Headline stretch="30">Old</Headline>), "bm-old")

      assert_push_event(ctx.view, "leaf-command:content-editor", %{
        action: "discard_bookmark",
        bookmark: "bm-old"
      })

      assert assigns_of(ctx.view)[:component_dialog] == nil
    end

    test "a toolbar form opened during a switch is refused", ctx do
      {:ok, _} = Publishing.create_version_from(ctx.slug, ctx.uuid, 1)
      render_patch(ctx.view, "/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?v=2")
      assert is_binary(assigns_of(ctx.view)[:awaiting_buffer_ref])

      open_video_dialog(ctx.view)

      assert assigns_of(ctx.view)[:component_dialog] == nil
    end

    test "a translation locking the editor closes the form", ctx do
      tag_edit(ctx.view, ~s(<Headline stretch="30">One</Headline>), "tag-1")
      language = assigns_of(ctx.view)[:current_language]

      send(ctx.view.pid, {:translation_started, ctx.slug, ctx.uuid, [language], "1"})
      render(ctx.view)
      assert assigns_of(ctx.view)[:translation_locked?]

      assert_push_event(ctx.view, "leaf-command:content-editor", %{
        action: "release_tag",
        ref: "tag-1"
      })

      assert assigns_of(ctx.view)[:component_dialog] == nil
    end

    test "a repeated attribute keeps its place, new ones go last", %{view: view} do
      tag_edit(view, ~s(<Headline extra="a" data-x="k" extra="b">Old</Headline>))

      view
      |> form("#component-dialog-form", component: %{"body" => "New", "stretch" => "30"})
      |> render_submit()

      assert_push_event(view, "leaf-command:content-editor", %{
        action: "replace_tag",
        markdown: markdown
      })

      assert markdown == ~s(<Headline extra="a" data-x="k" extra="b" stretch="30">New</Headline>)
    end

    test "a write-back Leaf could not apply is reported", %{view: view} do
      send(
        view.pid,
        {:leaf_tag_replaced, %{editor_id: "content-editor", ref: "t", status: :conflict}}
      )

      assert render(view) =~ "left as it is"

      send(
        view.pid,
        {:leaf_tag_replaced, %{editor_id: "content-editor", ref: "t", status: :unknown}}
      )

      assert render(view) =~ "nothing was changed"
    end
  end

  describe "edit component" do
    test "opens the form filled from the selected component", %{view: view} do
      html = edit_action(view, ~s(<Video url="">\n  Optional caption text\n</Video>))

      dialog = assigns_of(view)[:component_dialog]
      assert dialog.mode == :edit
      assert dialog.bookmark == "bm-1"
      assert dialog.values["caption"] == "Optional caption text"
      assert html =~ "Edit video"
    end

    test "the CTA's sizes go small to large", %{view: view} do
      edit_action(view, ~s(<CTA action="/x">Go</CTA>))
      html = view |> element("#component-dialog-form select[name='component[size]']") |> render()
      labels = Regex.scan(~r/<option[^>]*>([^<]+)</, html, capture: :all_but_first)
      assert List.flatten(labels) |> Enum.map(&String.trim/1) == ["Small", "Medium", "Large"]
    end

    test "the banner style's preview is the panel with its title", %{view: view} do
      edit_action(view, ~s(<CTA style="banner" title="Ready?" action="/x">Go</CTA>))

      assert has_element?(view, "#component-dialog-cta-preview [data-cta-style=banner]", "Ready?")

      assert has_element?(
               view,
               "#component-dialog-cta-preview [data-cta-style=banner] .btn",
               "Go"
             )
    end

    test "a long CTA title and button text wrap inside the preview", %{view: view} do
      long = String.duplicate("Unbreakable", 20)
      edit_action(view, ~s(<CTA style="banner" title="#{long}" action="/x">#{long}</CTA>))

      assert has_element?(
               view,
               "#component-dialog-cta-preview [data-cta-style=banner] span.min-w-0.wrap-anywhere",
               long
             )

      assert has_element?(
               view,
               "#component-dialog-cta-preview .btn.max-w-full.whitespace-normal.wrap-anywhere",
               long
             )
    end

    test "writes the edited tag back over the bookmark", %{view: view} do
      edit_action(view, ~s(<CTA action="/old" class="x">Go</CTA>))

      # A core whose CTA lists its styles reads `style`; an older one
      # `primary="true"`.
      {style, written} =
        if ComponentDialog.core_cta_styles(),
          do: {%{"style" => "primary"}, ~s(style="primary")},
          else: {%{"primary" => "true"}, ~s(primary="true")}

      view
      |> form("#component-dialog-form",
        component: Map.merge(%{"body" => "Sign up", "action" => "/signup"}, style)
      )
      |> render_submit()

      assert_push_event(view, "leaf-command:content-editor", %{
        action: "apply_bookmark",
        bookmark: "bm-1",
        markdown: markdown
      })

      # The attribute the form does not know stays.
      assert markdown =~ ~s(<CTA action="/signup" )
      assert markdown =~ written
      assert markdown =~ ~s( class="x")
      assert String.ends_with?(markdown, ">Sign up</CTA>")
    end

    test "another form opened over it lets Leaf forget the bookmark", %{view: view} do
      edit_action(view, ~s(<Headline stretch="30">Hi</Headline>), "bm-9")
      open_video_dialog(view)

      assert_push_event(view, "leaf-command:content-editor", %{
        action: "discard_bookmark",
        bookmark: "bm-9"
      })
    end

    test "closing the form gives the focus back to the text", %{view: view} do
      edit_action(view, ~s(<Headline stretch="30">Hi</Headline>))

      dialog = view |> element("#component-dialog") |> render()

      # Whichever of Leaf's surfaces is shown (visual or hybrid, Markdown,
      # HTML): the hidden ones cannot take focus, the shown one does.
      for surface <- ~w(content-editor-visual content-editor-markdown-textarea
                        content-editor-html-textarea) do
        assert dialog =~ ~r/phx-remove="[^"]*#{surface}/, surface
        assert has_element?(view, "##{surface}"), surface
      end
    end

    test "cancelling an edit lets Leaf forget the bookmark", %{view: view} do
      edit_action(view, ~s(<Headline stretch="30">Hi</Headline>))
      render_click(view, "component_dialog_cancel", %{})

      assert_push_event(view, "leaf-command:content-editor", %{
        action: "discard_bookmark",
        bookmark: "bm-1"
      })

      refute_push_event(view, "leaf-command:content-editor", %{action: "apply_bookmark"})
    end

    # Hints are notes (core's "Note" flash), not "Success!".
    test "without a selected component it explains how", %{view: view} do
      html = edit_action(view, "just some prose")

      refute assigns_of(view)[:component_dialog]
      assert html =~ "Click a component once to select it"
      assert assigns_of(view).flash["warning"] =~ "Click a component once"
      refute assigns_of(view).flash["info"]
    end

    # Leaf 0.14.1 sends no selection for a clicked block once the mouse has
    # moved to the button: the way that works is the double-click.
    test "with no selection from Leaf it points at the double-click", %{view: view} do
      edit_action(view, nil, nil)

      refute assigns_of(view)[:component_dialog]
      assert assigns_of(view).flash["warning"] =~ "Double-click the component"
    end

    test "a component without a form points at its source editor", %{view: view} do
      html = edit_action(view, ~s(<EntityForm slug="contact" />))

      refute assigns_of(view)[:component_dialog]
      assert html =~ "has no form yet"
      assert assigns_of(view).flash["warning"] =~ "has no form yet"
    end

    test "a write-back Leaf could not apply is reported", %{view: view} do
      send(
        view.pid,
        {:leaf_bookmark, %{editor_id: "content-editor", bookmark: "b", status: :conflict}}
      )

      assert render(view) =~ "left as it is"
    end
  end
end
