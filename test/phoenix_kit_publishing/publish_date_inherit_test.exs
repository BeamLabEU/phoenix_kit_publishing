defmodule PhoenixKit.Modules.Publishing.PublishDateInheritTest do
  @moduledoc """
  Publishing a new version of a post keeps the post's first publication
  date: a slug-mode post sorts by its live version's `published_at`, so a
  revision stamped "now" jumped to the top of the listing and the feed.
  """

  use PhoenixKitPublishing.DataCase, async: false

  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Versions

  setup do
    slug = "pubdate-#{System.unique_integer([:positive])}"
    {:ok, _} = Groups.add_group(slug, mode: "slug")
    {:ok, post} = Posts.create_post(slug, %{title: "S", slug: "s", content: "body"})
    %{slug: slug, post: post}
  end

  test "a new version takes the post's first publication date, not now", ctx do
    :ok = Versions.publish_version(ctx.slug, ctx.post.uuid, 1)

    month_ago = DateTime.utc_now() |> DateTime.add(-30, :day) |> DateTime.truncate(:second)

    {:ok, _} =
      DBStorage.update_version(DBStorage.get_version(ctx.post.uuid, 1), %{published_at: month_ago})

    {:ok, _} = Versions.create_version_from(ctx.slug, ctx.post.uuid, 1)
    v2 = DBStorage.get_version(ctx.post.uuid, 2)
    {:ok, _} = DBStorage.update_version(v2, %{published_at: nil})

    :ok = Versions.publish_version(ctx.slug, ctx.post.uuid, 2)

    assert DBStorage.get_version(ctx.post.uuid, 2).published_at == month_ago
  end

  test "a version's own date still wins", ctx do
    :ok = Versions.publish_version(ctx.slug, ctx.post.uuid, 1)
    {:ok, _} = Versions.create_version_from(ctx.slug, ctx.post.uuid, 1)

    chosen = ~U[2026-01-02 03:04:05Z]

    {:ok, _} =
      DBStorage.update_version(DBStorage.get_version(ctx.post.uuid, 2), %{published_at: chosen})

    :ok = Versions.publish_version(ctx.slug, ctx.post.uuid, 2)

    assert DBStorage.get_version(ctx.post.uuid, 2).published_at == chosen
  end

  test "a date typed on a draft that was never published is not inherited", ctx do
    :ok = Versions.publish_version(ctx.slug, ctx.post.uuid, 1)
    first = DBStorage.get_version(ctx.post.uuid, 1).published_at

    {:ok, _} = Versions.create_version_from(ctx.slug, ctx.post.uuid, 1)

    {:ok, _} =
      DBStorage.update_version(DBStorage.get_version(ctx.post.uuid, 2), %{
        published_at: ~U[2020-01-02 03:04:05Z]
      })

    {:ok, _} = Versions.create_version_from(ctx.slug, ctx.post.uuid, 1)
    :ok = Versions.publish_version(ctx.slug, ctx.post.uuid, 3)

    assert DBStorage.get_version(ctx.post.uuid, 3).published_at == first
  end

  test "an unpublished post keeps its first publication date for the next version", ctx do
    :ok = Versions.publish_version(ctx.slug, ctx.post.uuid, 1)
    month_ago = DateTime.utc_now() |> DateTime.add(-30, :day) |> DateTime.truncate(:second)

    {:ok, _} =
      DBStorage.update_version(DBStorage.get_version(ctx.post.uuid, 1), %{published_at: month_ago})

    :ok = Versions.unpublish_post(ctx.slug, ctx.post.uuid)
    {:ok, _} = Versions.create_version_from(ctx.slug, ctx.post.uuid, 1)
    :ok = Versions.publish_version(ctx.slug, ctx.post.uuid, 2)

    assert DBStorage.get_version(ctx.post.uuid, 2).published_at == month_ago
  end

  test "a post never published before is dated now", ctx do
    before = DateTime.utc_now() |> DateTime.add(-5, :second)
    :ok = Versions.publish_version(ctx.slug, ctx.post.uuid, 1)

    assert DateTime.compare(DBStorage.get_version(ctx.post.uuid, 1).published_at, before) == :gt
  end
end
