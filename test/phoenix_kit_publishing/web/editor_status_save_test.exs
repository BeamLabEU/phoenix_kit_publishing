defmodule PhoenixKit.Modules.Publishing.Web.EditorStatusSaveTest do
  @moduledoc """
  The fields the editor mirrors into its post map as the writer types
  (status, slug, url_slug: the public URL preview follows them) are still
  saved: a save writes what changed since the post was loaded, not since
  the last keystroke.
  """

  use PhoenixKitPublishing.LiveCase, async: false

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Web.Editor
  alias PhoenixKit.Settings
  alias PhoenixKitPublishing.Test.Repo, as: TestRepo

  @ann "019cce93-0000-7000-8000-0000000e0aa1"

  setup do
    TestRepo.query!(
      """
      INSERT INTO phoenix_kit_users (uuid, email, first_name, hashed_password, inserted_at, updated_at)
      VALUES ($1::uuid, 'ann-s@example.com', 'Ann', 'x', now(), now())
      ON CONFLICT (email) DO NOTHING
      """,
      [Ecto.UUID.dump!(@ann)]
    )

    {:ok, group} = Groups.add_group("Stat #{System.unique_integer([:positive])}", mode: "slug")
    slug = group["slug"]
    {:ok, post} = Posts.create_post(slug, %{title: "Status subject", slug: "status-subject"})

    {:ok, _} =
      Publishing.update_post(slug, post, %{"content" => "Body.", "status" => "draft"},
        publish: false
      )

    %{slug: slug, uuid: post[:uuid]}
  end

  defp open(ctx, lang \\ nil) do
    query = if lang, do: "?lang=#{lang}&v=1", else: "?v=1"

    {:ok, view, _} =
      build_conn()
      |> put_test_scope(fake_scope(user_uuid: @ann, email: "ann-s@example.com"))
      |> live("/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit" <> query)

    _ = render(view)
    view
  end

  defp enable_german do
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
  end

  defp stored(ctx) do
    {:ok, post} = Publishing.read_post_by_uuid(ctx.uuid, nil, 1)
    post
  end

  for live <- [true, false] do
    @tag live_editing: live
    test "a status and a slug changed in the form are saved (live editing #{live})", ctx do
      view = open(ctx)

      render_change(view, "update_meta", %{"slug" => "renamed-subject", "_target" => ["slug"]})
      send(view.pid, :autosave)
      _ = render(view)
      assert stored(ctx).slug == "renamed-subject"

      render_change(view, "update_meta", %{"status" => "archived", "_target" => ["status"]})
      _ = render_click(view, "save", %{})

      assert stored(ctx).metadata.status == "archived"
      assert stored(ctx).slug == "renamed-subject"
    end

    @tag live_editing: live
    test "a translation's custom URL slug typed in the form is saved (live editing #{live})",
         ctx do
      enable_german()
      {:ok, _} = Publishing.add_language_to_post(ctx.slug, ctx.uuid, "de-DE", 1)
      {:ok, german} = Publishing.read_post_by_uuid(ctx.uuid, "de-DE", 1)

      {:ok, _} =
        Publishing.update_post(ctx.slug, german, %{"title" => "Thema", "content" => "Text."},
          publish: false
        )

      view = open(ctx, "de-DE")

      render_change(view, "update_meta", %{
        "url_slug" => "eigene-adresse",
        "_target" => ["url_slug"]
      })

      _ = render_click(view, "save", %{})

      {:ok, stored} = Publishing.read_post_by_uuid(ctx.uuid, "de-DE", 1)
      assert stored.url_slug == "eigene-adresse"
    end
  end

  test "the drawer's click classes hold no patch back" do
    for way <- [:open, :close], [_op, args] <- Editor.drawer_js(way).ops do
      assert args[:blocking] == false
    end
  end
end
