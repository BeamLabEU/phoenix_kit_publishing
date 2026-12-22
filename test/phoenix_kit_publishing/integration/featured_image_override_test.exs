defmodule PhoenixKit.Modules.Publishing.Integration.FeaturedImageOverrideTest do
  @moduledoc """
  Issue #74: the featured image is one value per version, shared by every
  language, and a language may have its own in its place
  (`content.data["featured_image_override_uuid"]`). Changing or clearing a
  translation's own image never touches another language's.
  """

  use PhoenixKitPublishing.DataCase, async: false

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.API.GetPost
  alias PhoenixKit.Modules.Publishing.API.SetTranslation
  alias PhoenixKit.Modules.Publishing.API.UpdatePost
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.FileReferences
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.PublishingContent
  alias PhoenixKit.Modules.Publishing.Web.Editor.Forms
  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers
  alias PhoenixKitPublishing.Test.ApiCase
  alias PhoenixKitPublishing.Test.ApiFixtures
  alias PhoenixKitPublishing.Test.MediaFixtures

  setup do
    ApiFixtures.languages!(["en-US", "de-DE", "fr-FR"])
    group = ApiFixtures.group!()
    slug = group["slug"]
    post = ApiFixtures.post!(slug, %{title: "Shared picture", content: "English body."})
    ApiFixtures.translation!(slug, post.uuid, "de-DE", "Geteiltes Bild", "Deutscher Text.")
    ApiFixtures.translation!(slug, post.uuid, "fr-FR", "Image partagée", "Texte français.")

    shared = MediaFixtures.file!()
    german = MediaFixtures.file!()

    {:ok, en} = Posts.read_post_by_uuid(post.uuid, "en-US", 1)

    {:ok, _} =
      Posts.update_post(slug, en, %{"featured_image_uuid" => shared.uuid}, publish: false)

    %{slug: slug, post: post, shared: shared.uuid, german: german.uuid}
  end

  defp read(post, language) do
    {:ok, read} = Posts.read_post_by_uuid(post.uuid, language, 1)
    read
  end

  defp set_override(slug, post, language, value) do
    {:ok, _} =
      Posts.update_post(slug, read(post, language), %{"featured_image_override_uuid" => value},
        publish: false
      )
  end

  test "every language shows the shared image until it has its own", ctx do
    for lang <- ~w(en-US de-DE fr-FR) do
      assert read(ctx.post, lang).metadata.featured_image_uuid == ctx.shared
      assert read(ctx.post, lang).metadata.featured_image_override_uuid == nil
    end
  end

  test "a translation's own image replaces the shared one there only (the issue's steps)", ctx do
    set_override(ctx.slug, ctx.post, "de-DE", ctx.german)

    assert read(ctx.post, "de-DE").metadata.featured_image_uuid == ctx.german
    assert read(ctx.post, "de-DE").metadata.featured_image_shared_uuid == ctx.shared
    assert read(ctx.post, "en-US").metadata.featured_image_uuid == ctx.shared
    assert read(ctx.post, "fr-FR").metadata.featured_image_uuid == ctx.shared

    # Clearing it in the translation brings the shared one back there,
    # and nothing changes for the others.
    set_override(ctx.slug, ctx.post, "de-DE", "")

    assert read(ctx.post, "de-DE").metadata.featured_image_uuid == ctx.shared
    assert read(ctx.post, "en-US").metadata.featured_image_uuid == ctx.shared

    row = DBStorage.get_content(DBStorage.get_version(ctx.post.uuid, 1).uuid, "de-DE")
    refute Map.has_key?(row.data, "featured_image_override_uuid")
  end

  test "a save without the key keeps the override (AI translation, other fields)", ctx do
    set_override(ctx.slug, ctx.post, "de-DE", ctx.german)

    {:ok, _} =
      Posts.update_post(ctx.slug, read(ctx.post, "de-DE"), %{"title" => "Neuer Titel"},
        publish: false
      )

    assert read(ctx.post, "de-DE").metadata.featured_image_uuid == ctx.german
  end

  test "the editor's shared field reads the shared image in a translation with its own", ctx do
    set_override(ctx.slug, ctx.post, "de-DE", ctx.german)

    form = Forms.stored_form(read(ctx.post, "de-DE"))
    assert form["featured_image_uuid"] == ctx.shared
    assert form["featured_image_override_uuid"] == ctx.german

    # Normalisation (every keystroke) keeps the override.
    assert Forms.normalize_form(form)["featured_image_override_uuid"] == ctx.german
  end

  test "a new translation made from one with its own image starts on the shared one", ctx do
    set_override(ctx.slug, ctx.post, "de-DE", ctx.german)

    blank = Helpers.blank_translation_metadata(read(ctx.post, "de-DE").metadata)
    assert blank.featured_image_uuid == ctx.shared
    assert blank.featured_image_override_uuid == nil
  end

  test "listing cards show each language's own image", ctx do
    set_override(ctx.slug, ctx.post, "de-DE", ctx.german)
    ApiFixtures.publish!(ctx.slug, ctx.post.uuid)

    image = fn language ->
      {:ok, %{entries: [entry]}} = Publishing.list_published(ctx.slug, language: language)
      entry.featured_image_uuid
    end

    assert image.("de-DE") == ctx.german
    assert image.("en-US") == ctx.shared
    assert image.("fr-FR") == ctx.shared
  end

  test "a file used only as a language's own image is not an orphan", ctx do
    set_override(ctx.slug, ctx.post, "de-DE", ctx.german)

    referenced? = fn uuid ->
      Enum.any?(FileReferences.pairs(), fn {table, condition} ->
        query =
          from(f in PhoenixKit.Modules.Storage.File,
            where: f.uuid == ^uuid,
            where: ^dynamic([f], not (^condition)),
            select: f.uuid
          )

        table == "phoenix_kit_publishing_contents" and repo().all(query) != []
      end)
    end

    assert referenced?.(ctx.german)
  end

  test "the API sets, reports and clears a language's own image", ctx do
    api_ctx = ApiCase.ctx()
    post_ref = %{"id" => ctx.post.uuid}

    {:ok, _} =
      SetTranslation.call(
        %{
          "post" => post_ref,
          "language" => "fr-FR",
          "title" => "Image partagée",
          "content" => "Texte français.",
          "featured_image_override_id" => ctx.german
        },
        api_ctx
      )

    assert read(ctx.post, "fr-FR").metadata.featured_image_uuid == ctx.german
    assert read(ctx.post, "en-US").metadata.featured_image_uuid == ctx.shared

    {:ok, body} = GetPost.call(%{"post" => post_ref, "language" => "fr-FR"}, api_ctx)
    assert body["fields"]["featured_image_override_id"] == ctx.german
    assert body["fields"]["featured_image_id"] == ctx.shared

    # Only the override changes: still a write, not "unchanged".
    {:ok, cleared} =
      UpdatePost.call(
        %{"post" => post_ref, "language" => "fr-FR", "featured_image_override_id" => nil},
        api_ctx
      )

    refute cleared["action"] == "unchanged"
    assert read(ctx.post, "fr-FR").metadata.featured_image_uuid == ctx.shared
  end

  test "the override is per language: the schema helper reads it" do
    content = %PublishingContent{data: %{"featured_image_override_uuid" => "  "}}
    assert PublishingContent.get_featured_image_override(content) == nil
    assert PublishingContent.get_featured_image_override(nil) == nil
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
