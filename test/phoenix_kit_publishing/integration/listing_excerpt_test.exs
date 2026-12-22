defmodule PhoenixKit.Modules.Publishing.Integration.ListingExcerptTest do
  @moduledoc """
  An excerpt stored through the machine API (`update_post`, on the
  version) is what the listing shows for the site's primary language; it
  carries no language, so another language keeps its own first paragraph.
  """

  use PhoenixKitPublishing.DataCase, async: false

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.API.UpdatePost
  alias PhoenixKitPublishing.Test.ApiCase
  alias PhoenixKitPublishing.Test.ApiFixtures

  setup do
    ApiFixtures.languages!(["en-US", "de-DE"])
    group = ApiFixtures.group!()
    slug = group["slug"]
    post = ApiFixtures.post!(slug, %{title: "Release notes", content: "English first paragraph."})
    ApiFixtures.translation!(slug, post.uuid, "de-DE", "Versionshinweise", "Deutscher Absatz.")
    %{slug: slug, post: post}
  end

  defp excerpt(slug, language) do
    {:ok, %{entries: [entry]}} = Publishing.list_published(slug, language: language)
    entry.excerpt
  end

  test "the stored excerpt replaces the first paragraph for the primary language", ctx do
    {:ok, _} =
      UpdatePost.call(
        %{"post" => %{"id" => ctx.post.uuid}, "excerpt" => "What changed in this release."},
        ApiCase.ctx()
      )

    ApiFixtures.publish!(ctx.slug, ctx.post.uuid)

    assert excerpt(ctx.slug, "en-US") =~ "What changed in this release."
    assert excerpt(ctx.slug, "de-DE") =~ "Deutscher Absatz."
  end

  test "without one, every language shows its first paragraph", ctx do
    ApiFixtures.publish!(ctx.slug, ctx.post.uuid)

    assert excerpt(ctx.slug, "en-US") =~ "English first paragraph."
    assert excerpt(ctx.slug, "de-DE") =~ "Deutscher Absatz."
  end
end
