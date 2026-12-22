defmodule PhoenixKit.Integration.Publishing.OgOverrideTest do
  @moduledoc """
  Round-trip tests for the per-post, per-language OpenGraph override:
  editor form fields (og_title/og_description/og_image_uuid) → content.data["og"]
  → surfaced back as post.metadata.og by the mapper.
  """
  use PhoenixKit.DataCase, async: true

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts

  defp create_group do
    {:ok, group} =
      Groups.add_group("OG Group #{System.unique_integer([:positive])}", mode: "slug")

    group
  end

  describe "OG override round-trip" do
    test "saving og_* fields persists them under metadata.og" do
      group = create_group()
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Base Title"})

      {:ok, updated} =
        Posts.update_post(
          group["slug"],
          post,
          %{
            "og_title" => "Social Title",
            "og_description" => "Social Desc",
            "og_image_uuid" => "018e3c4a-9f6b-7890-abcd-ef1234567890"
          },
          %{}
        )

      assert updated[:metadata][:og] == %{
               "title" => "Social Title",
               "description" => "Social Desc",
               "image_uuid" => "018e3c4a-9f6b-7890-abcd-ef1234567890"
             }

      # Persisted, not just echoed: survives a fresh read.
      {:ok, reread} = Posts.read_post(group["slug"], post[:uuid], nil, nil)
      assert reread[:metadata][:og]["title"] == "Social Title"
    end

    test "a partial override only stores the filled field" do
      group = create_group()
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Base"})

      {:ok, updated} =
        Posts.update_post(group["slug"], post, %{"og_title" => "Only Title"}, %{})

      assert updated[:metadata][:og] == %{"title" => "Only Title"}
    end

    test "blanking all og fields clears the override" do
      group = create_group()
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Base"})
      {:ok, set} = Posts.update_post(group["slug"], post, %{"og_title" => "X"}, %{})
      assert set[:metadata][:og]["title"] == "X"

      {:ok, cleared} =
        Posts.update_post(
          group["slug"],
          set,
          %{"og_title" => "", "og_description" => "", "og_image_uuid" => ""},
          %{}
        )

      assert cleared[:metadata][:og] == nil
    end

    test "a save that carries no og_* fields preserves the existing override" do
      group = create_group()
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Base"})
      {:ok, _} = Posts.update_post(group["slug"], post, %{"og_title" => "Keep Me"}, %{})
      {:ok, reloaded} = Posts.read_post(group["slug"], post[:uuid], nil, nil)

      {:ok, after_unrelated} =
        Posts.update_post(group["slug"], reloaded, %{"title" => "New Title"}, %{})

      assert after_unrelated[:metadata][:og]["title"] == "Keep Me"
    end

    test "a field save carrying only og_title keeps the stored description and image" do
      # An existing post's save carries only the fields this editor changed
      # (Web.Editor.Persistence.fields_to_save/1). Rebuilding the whole og map
      # from such a partial params erased the stored description and image
      # whenever only the title was edited.
      group = create_group()
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Base"})

      {:ok, full} =
        Posts.update_post(
          group["slug"],
          post,
          %{
            "og_title" => "T1",
            "og_description" => "Desc 1",
            "og_image_uuid" => "018e3c4a-9f6b-7890-abcd-ef1234567890"
          },
          %{}
        )

      {:ok, retitled} = Posts.update_post(group["slug"], full, %{"og_title" => "T2"}, %{})

      assert retitled[:metadata][:og] == %{
               "title" => "T2",
               "description" => "Desc 1",
               "image_uuid" => "018e3c4a-9f6b-7890-abcd-ef1234567890"
             }

      # Persisted, not just echoed.
      {:ok, reread} = Posts.read_post(group["slug"], post[:uuid], nil, nil)
      assert reread[:metadata][:og]["description"] == "Desc 1"
      assert reread[:metadata][:og]["image_uuid"] == "018e3c4a-9f6b-7890-abcd-ef1234567890"
    end

    test "blanking one og field clears only that key" do
      group = create_group()
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Base"})

      {:ok, full} =
        Posts.update_post(
          group["slug"],
          post,
          %{"og_title" => "T1", "og_description" => "Desc 1"},
          %{}
        )

      {:ok, cleared} =
        Posts.update_post(group["slug"], full, %{"og_description" => ""}, %{})

      assert cleared[:metadata][:og] == %{"title" => "T1"}
    end
  end

  describe "Publishing.og_resolve/2 — the phoenix_kit_og template-wiring seam" do
    test "post_group_slug resolves to the group's slug" do
      group = create_group()
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Base"})

      assert Publishing.og_resolve("post_group_slug", %{resource: post}) == group["slug"]
    end

    test "post_group_name resolves to the group's display name, not its slug" do
      group = create_group()
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Base"})

      assert Publishing.og_resolve("post_group_name", %{resource: post}) == group["name"]
      assert group["name"] != group["slug"]
    end

    test "post_url builds an absolute URL from the conn + the post's own group/slug" do
      group = create_group()
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Base"})
      conn = %Plug.Conn{scheme: :https, host: "example.com", port: 443}

      url = Publishing.og_resolve("post_url", %{resource: post, conn: conn, language: nil})

      assert url =~ "https://example.com/"
      assert url =~ group["slug"]
    end

    test "post_url is nil without a conn in context (can't build an absolute URL)" do
      group = create_group()
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Base"})

      assert Publishing.og_resolve("post_url", %{resource: post}) == nil
    end
  end
end
