defmodule PhoenixKit.Modules.Publishing.Web.EditorPageHeadingTest do
  @moduledoc """
  The post editor's header names the post (`page_heading`, linked to its
  overview) and the browser tab reads "Edit <title>" (`page_title`). Both
  follow the title the editor holds: on a language or version switch, when
  a colleague saves a new title, and when the group is renamed under it.
  """

  use PhoenixKitPublishing.LiveCase, async: false

  @moduletag live_editing: false

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Routes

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
          },
          %{
            "code" => "fr-FR",
            "name" => "French",
            "is_default" => false,
            "is_enabled" => true,
            "position" => 2
          }
        ]
      })

    {:ok, group} =
      Groups.add_group("Heading #{System.unique_integer([:positive])}", mode: "slug")

    slug = group["slug"]
    {:ok, post} = Posts.create_post(slug, %{title: "English title", slug: "heading-post"})

    {:ok, saved} =
      Publishing.update_post(slug, post, %{
        "title" => "English title",
        "content" => "English body.",
        "status" => "draft"
      })

    {:ok, _} = Publishing.add_language_to_post(slug, saved[:uuid], "de-DE", 1)
    {:ok, german} = Publishing.read_post_by_uuid(saved[:uuid], "de-DE", 1)

    {:ok, _} =
      Publishing.update_post(slug, german, %{
        "title" => "Deutscher Titel",
        "content" => "Deutscher Text.",
        "status" => "draft"
      })

    %{slug: slug, uuid: saved[:uuid]}
  end

  defp edit_path(slug, uuid, lang, version),
    do: "/admin/publishing/#{slug}/#{uuid}/edit?lang=#{lang}&v=#{version}"

  defp open_editor(ctx, lang \\ "en-US") do
    {:ok, view, _html} =
      build_conn()
      |> put_test_scope(fake_scope())
      |> live(edit_path(ctx.slug, ctx.uuid, lang, 1))

    view
  end

  defp header(view) do
    assigns = :sys.get_state(view.pid).socket.assigns

    %{
      title: assigns[:page_title],
      heading: assigns[:page_heading],
      heading_path: assigns[:page_heading_path],
      crumbs: Enum.map(assigns[:page_crumbs] || [], & &1.label)
    }
  end

  test "names the post, linked to its overview, with only the group as a crumb", ctx do
    view = open_editor(ctx)
    post_path = Routes.path("/admin/publishing/#{ctx.slug}/#{ctx.uuid}")

    assert %{
             title: "Edit English title",
             heading: "English title",
             heading_path: ^post_path,
             crumbs: [_group_name]
           } = header(view)
  end

  test "a language switch names the translation", ctx do
    view = open_editor(ctx)

    render_patch(view, edit_path(ctx.slug, ctx.uuid, "de-DE", 1))

    assert %{title: "Edit Deutscher Titel", heading: "Deutscher Titel"} = header(view)
  end

  test "a new translation keeps the source post's title", ctx do
    view = open_editor(ctx)

    render_patch(view, edit_path(ctx.slug, ctx.uuid, "fr-FR", 1))

    assert %{title: "Edit English title", heading: "English title"} = header(view)
  end

  test "a version switch names that version's title", ctx do
    {:ok, _} = Versions.create_version_from(ctx.slug, ctx.uuid, 1)
    {:ok, v2} = Publishing.read_post_by_uuid(ctx.uuid, "en-US", 2)
    {:ok, _} = Publishing.update_post(ctx.slug, v2, %{"title" => "Second draft title"})

    view = open_editor(ctx)
    render_patch(view, edit_path(ctx.slug, ctx.uuid, "en-US", 2))

    assert %{title: "Edit Second draft title", heading: "Second draft title"} = header(view)
  end

  test "a colleague's saved title renames the header and the tab", ctx do
    view = open_editor(ctx)

    {:ok, english} = Publishing.read_post_by_uuid(ctx.uuid, "en-US", 1)
    {:ok, _} = Publishing.update_post(ctx.slug, english, %{"title" => "Renamed elsewhere"})

    send(
      view.pid,
      {:post_fields_saved,
       %{
         post_uuid: ctx.uuid,
         version: 1,
         language: "en-US",
         fields: ["title"],
         by: "Someone",
         source: "another-socket"
       }}
    )

    _ = render(view)

    assert %{title: "Edit Renamed elsewhere", heading: "Renamed elsewhere"} = header(view)
  end

  test "a patch that reloads nothing keeps the heading", ctx do
    view = open_editor(ctx)

    # Core clears `page_heading` on every patch after the first params; the
    # catch-all clause must put it back.
    :sys.replace_state(view.pid, fn state ->
      socket = state.socket
      %{state | socket: %{socket | assigns: Map.delete(socket.assigns, :page_heading)}}
    end)

    render_patch(view, "/admin/publishing/#{ctx.slug}/edit")

    assert %{heading: "English title"} = header(view)
  end
end
