defmodule PhoenixKit.Modules.Publishing.Web.AudioPickerTest do
  @moduledoc """
  The Audio version field opens a picker containing only audio.

  It used to open the whole library and refuse a wrong choice afterwards,
  which puts the mistake after the effort: you browse, pick a file, and only
  then learn that kind isn't allowed. The refusal stays as a backstop — this
  pins that the user isn't offered the wrong thing in the first place.

  > #### Needs local core {: .warning}
  >
  > `lock_file_type` (and `:audio` as a filter at all) landed in core after
  > the pin in `mix.exs`, so the narrowing test fails against the published
  > package — the old modal ignores the attr and keeps its type `<select>`.
  > Run with `PHOENIX_KIT_PATH=../phoenix_kit mix test` until core ships it.
  """

  use PhoenixKitPublishing.LiveCase, async: false

  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKitPublishing.Test.MediaFixtures

  setup do
    slug = "audiopick-#{System.unique_integer([:positive])}"
    {:ok, _} = Groups.add_group(slug, mode: "slug")
    {:ok, post} = Posts.create_post(slug, %{title: "P", slug: "p", content: "Body"})

    {:ok, view, _html} =
      build_conn()
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{slug}/#{post[:uuid]}/edit")

    %{view: view}
  end

  defp assigns_of(view) do
    view.pid |> :sys.get_state() |> get_in([Access.key(:socket), Access.key(:assigns)])
  end

  test "opening it for audio narrows the picker to audio and locks it", %{view: view} do
    render_click(view, "open_media_selector", %{"field" => "audio_uuid"})

    html = render(view)
    assert assigns_of(view)[:media_selector_target] == "audio_uuid"

    # The type <select> is what would let someone browse back to everything.
    refute html =~ "All Files",
           "a locked picker must not offer its way back to the other types"
  end

  test "the featured and OpenGraph image pickers take images only", %{view: view} do
    # A featured or social image is shown as a picture; a PDF or a video
    # there renders broken. Locked, the picker (and a media ID typed into it)
    # offers and accepts images only.
    for field <- ["featured_image_uuid", "og_image_uuid"] do
      render_click(view, "open_media_selector", %{"field" => field})

      refute render(view) =~ "All Files", "#{field}: the picker must stay on images"
    end
  end

  test "a non-audio file is still refused if it reaches the handler", %{view: view} do
    render_click(view, "open_media_selector", %{"field" => "audio_uuid"})

    # The picker no longer offers this, but the message is still reachable —
    # a stale tab, a forged event — so the server keeps its own guard.
    send(view.pid, {:media_selected, [Ecto.UUID.generate()]})

    html = render(view)
    assert html =~ "isn&#39;t audio" or html =~ "isn't audio"
  end

  # Older cores ignore `lock_file_type`, and a forged `{:media_selected, …}`
  # skips the picker altogether: the server checks the kind itself.
  describe "a file of the wrong kind for an image slot" do
    setup do
      %{
        pdf:
          MediaFixtures.file!(%{
            mime_type: "application/pdf",
            file_type: "document",
            ext: "pdf",
            original_file_name: "doc.pdf"
          }),
        png: MediaFixtures.file!()
      }
    end

    test "is refused for the featured and OpenGraph images", %{view: view, pdf: pdf, png: png} do
      for field <- ["featured_image_uuid", "og_image_uuid"] do
        render_click(view, "open_media_selector", %{"field" => field})
        send(view.pid, {:media_selected, [pdf.uuid]})
        html = render(view)

        assert html =~ "isn&#39;t an image", field
        refute html =~ "isn&#39;t audio", field
        assert assigns_of(view).form[field] in [nil, ""], field

        render_click(view, "open_media_selector", %{"field" => field})
        send(view.pid, {:media_selected, [png.uuid]})
        _ = render(view)
        assert assigns_of(view).form[field] == png.uuid, field
      end
    end

    # A file whose kind cannot be read (the lookup raises: here an id that
    # is not a uuid) is refused like a wrong one, not let through.
    test "is refused when its kind cannot be checked", %{view: view} do
      for field <- ["featured_image_uuid", "og_image_uuid"] do
        render_click(view, "open_media_selector", %{"field" => field})
        send(view.pid, {:media_selected, ["not-a-uuid"]})
        html = render(view)

        assert html =~ "isn&#39;t an image", field
        assert assigns_of(view).form[field] in [nil, ""], field
      end
    end

    test "is not inserted from the toolbar's image button", %{view: view, pdf: pdf} do
      send(view.pid, {:leaf_insert_request, %{editor_id: "content-editor", type: :image}})
      _ = render(view)
      send(view.pid, {:media_selected, [pdf.uuid]})
      html = render(view)

      assert html =~ "isn&#39;t an image"
      refute_push_event(view, "leaf-command:content-editor", %{action: "insert_markdown"})
      refute assigns_of(view).inserting_image_component
    end
  end
end
