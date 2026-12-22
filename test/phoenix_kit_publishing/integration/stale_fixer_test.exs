defmodule PhoenixKit.Integration.Publishing.StaleFixerTest do
  # async: false because every test in this file mutates the shared
  # `content_language` setting (ETS-cached singleton). Two parallel runs
  # in the same Elixir VM clobber each other's content_language, which
  # made test ":96 url slug lookup repairs legacy base-language slugs"
  # flake roughly 1-in-15 runs before this was switched off.
  use PhoenixKit.DataCase, async: false

  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.PublishingPost
  alias PhoenixKit.Modules.Publishing.StaleFixer
  alias PhoenixKit.Modules.Publishing.Versions
  alias PhoenixKit.Settings

  # Backdate a post past the empty-post grace period so the stale fixer acts on it.
  defp age_post(uuid, seconds_ago) do
    past = DateTime.add(DateTime.utc_now(), -seconds_ago, :second) |> DateTime.truncate(:second)

    from(p in PublishingPost, where: p.uuid == ^uuid)
    |> Repo.update_all(set: [inserted_at: past])
  end

  defp unique_name, do: "stale-fixer-group-#{System.unique_integer([:positive])}"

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

    :ok
  end

  test "normalizes legacy base-language content to the enabled dialect" do
    {:ok, _} = Settings.update_setting("content_language", "en")
    {:ok, group} = Groups.add_group(unique_name(), mode: "slug")
    {:ok, post} = Posts.create_post(group["slug"], %{title: "Legacy English"})

    [version] = DBStorage.list_versions(post.uuid)
    [content] = DBStorage.list_contents(version.uuid)

    {:ok, _} = Settings.update_setting("content_language", "en-US")

    StaleFixer.fix_stale_content(content)

    [normalized] = DBStorage.list_contents(version.uuid)
    assert normalized.language == "en-US"
  end

  test "removes duplicate legacy base-language content when dialect content already exists" do
    {:ok, _} = Settings.update_setting("content_language", "en-US")
    {:ok, group} = Groups.add_group(unique_name(), mode: "slug")
    {:ok, post} = Posts.create_post(group["slug"], %{title: "Dialect English"})

    [version] = DBStorage.list_versions(post.uuid)

    {:ok, legacy} =
      DBStorage.create_content(%{
        version_uuid: version.uuid,
        language: "en",
        title: "Legacy English",
        content: "Legacy body",
        status: "published",
        url_slug: "legacy-english",
        data: %{"previous_url_slugs" => ["older-legacy"]}
      })

    StaleFixer.fix_stale_content(legacy)

    contents = DBStorage.list_contents(version.uuid)

    assert Enum.map(contents, & &1.language) == ["en-US"]
    refute Enum.any?(contents, &(&1.uuid == legacy.uuid))
  end

  test "public post reads lazily normalize legacy base-language content" do
    {:ok, _} = Settings.update_setting("content_language", "en")
    {:ok, group} = Groups.add_group(unique_name(), mode: "slug")

    {:ok, post} =
      Posts.create_post(group["slug"], %{title: "Lazy Normalize", slug: "lazy-normalize"})

    {:ok, _} = Settings.update_setting("content_language", "en-US")

    assert {:ok, read_post} = Posts.read_post(group["slug"], "lazy-normalize", "en-US", nil)
    assert read_post.language == "en-US"

    [version] = DBStorage.list_versions(post.uuid)
    assert Enum.map(DBStorage.list_contents(version.uuid), & &1.language) == ["en-US"]
  end

  test "url slug lookup repairs legacy base-language slugs for the primary dialect" do
    {:ok, _} = Settings.update_setting("content_language", "en-US")
    {:ok, group} = Groups.add_group(unique_name(), mode: "slug")

    {:ok, post} =
      Posts.create_post(group["slug"], %{
        title: "Markdown Rendering Demo",
        slug: "markdown-rendering-demo"
      })

    [version] = DBStorage.list_versions(post.uuid)
    [content] = DBStorage.list_contents(version.uuid)

    {:ok, legacy_content} =
      DBStorage.update_content(content, %{language: "en", url_slug: "markdown-rendering-demo"})

    assert legacy_content.language == "en"
    assert legacy_content.url_slug == "markdown-rendering-demo"

    # The post is unpublished (no `Versions.publish_version/3` call), so
    # the public `find_by_url_slug/3` won't surface it — by design. The
    # stale-fixer self-healing flow uses the `_any_version` variant which
    # includes drafts. (The healing logic that mutates the legacy `en`
    # row into `en-US` is exercised at the DBStorage layer underneath.)
    assert {:ok, resolved_post} =
             Posts.find_by_url_slug_any_version(group["slug"], "en-US", "markdown-rendering-demo")

    assert resolved_post.language == "en-US"

    [normalized] = DBStorage.list_contents(version.uuid)
    assert normalized.language == "en-US"
    assert normalized.url_slug == "markdown-rendering-demo"
  end

  test "normalization prefers the primary dialect when multiple dialects share the base" do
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
            "code" => "en-GB",
            "name" => "English (United Kingdom)",
            "is_default" => false,
            "is_enabled" => true,
            "position" => 1
          }
        ]
      })

    {:ok, _} = Settings.update_setting("content_language", "en")
    {:ok, group} = Groups.add_group(unique_name(), mode: "slug")
    {:ok, post} = Posts.create_post(group["slug"], %{title: "Prefer Primary Dialect"})
    [version] = DBStorage.list_versions(post.uuid)
    [content] = DBStorage.list_contents(version.uuid)

    {:ok, _} = Settings.update_setting("content_language", "en-US")

    StaleFixer.fix_stale_content(content)

    [normalized] = DBStorage.list_contents(version.uuid)
    assert normalized.language == "en-US"
  end

  test "timestamp-mode post reads lazily normalize legacy base-language content" do
    {:ok, _} = Settings.update_setting("content_language", "en")
    {:ok, group} = Groups.add_group(unique_name(), mode: "timestamp")

    {:ok, post} = Posts.create_post(group["slug"], %{title: "Timestamp Normalize"})

    {:ok, _} = Settings.update_setting("content_language", "en-US")

    date_str = Date.to_iso8601(post.date)
    time_str = post.time |> Time.to_string() |> String.slice(0, 5)

    assert {:ok, read_post} =
             Posts.read_post(group["slug"], "#{date_str}/#{time_str}", "en-US", nil)

    assert read_post.language == "en-US"

    [version] = DBStorage.list_versions(post.uuid)
    assert Enum.map(DBStorage.list_contents(version.uuid), & &1.language) == ["en-US"]
  end

  test "demotes a published version that has no active version back to draft (M4 heal)" do
    {:ok, _} = Settings.update_setting("content_language", "en-US")
    {:ok, group} = Groups.add_group(unique_name(), mode: "slug")
    {:ok, post} = Posts.create_post(group["slug"], %{title: "Orphan Published", content: "body"})

    [v1] = DBStorage.list_versions(post.uuid)

    # Simulate the M4 inconsistency: the version is marked published, but the post
    # was never activated (the publish transaction rolled back after the status
    # write under the old non-atomic flow).
    {:ok, _} = DBStorage.update_version(v1, %{status: "published"})
    db_post = DBStorage.get_post_by_uuid(post.uuid, [:group])
    assert db_post.active_version_uuid == nil

    StaleFixer.fix_stale_post(db_post)

    [healed] = DBStorage.list_versions(post.uuid)
    assert healed.status == "draft"
  end

  test "a publish that landed after the fixer's read keeps its version (M4 CAS)" do
    {:ok, _} = Settings.update_setting("content_language", "en-US")
    {:ok, group} = Groups.add_group(unique_name(), mode: "slug")
    {:ok, post} = Posts.create_post(group["slug"], %{title: "Raced Publish", content: "body"})

    # The fixer read the post while it had no active version...
    stale = DBStorage.get_post_by_uuid(post.uuid, [:group])
    assert stale.active_version_uuid == nil

    # ...and a real publish committed before the fixer wrote.
    :ok = Versions.publish_version(group["slug"], post.uuid, 1)
    [v1] = DBStorage.list_versions(post.uuid)
    assert v1.status == "published"

    StaleFixer.fix_stale_post(stale)

    # The compare-and-set saw the active version and left the row alone; the
    # old unconditional write drafted a live post.
    [after_fix] = DBStorage.list_versions(post.uuid)
    assert after_fix.status == "published"
    assert DBStorage.get_post_by_uuid(post.uuid).active_version_uuid == v1.uuid
  end

  test "trashes (not hard-deletes) an empty post past the grace period (M9)" do
    {:ok, group} = Groups.add_group(unique_name(), mode: "timestamp")
    {:ok, post} = Posts.create_post(group["slug"], %{})
    age_post(post.uuid, 600)

    db_post = DBStorage.get_post_by_uuid(post.uuid, [:group])
    StaleFixer.fix_stale_post(db_post)

    reloaded = DBStorage.get_post_by_uuid(post.uuid)
    # Soft-deleted (recoverable), not hard-deleted.
    assert reloaded
    refute is_nil(reloaded.trashed_at)
  end

  test "does NOT trash a version that has only a featured image (M9)" do
    {:ok, group} = Groups.add_group(unique_name(), mode: "timestamp")
    {:ok, post} = Posts.create_post(group["slug"], %{})
    [v1] = DBStorage.list_versions(post.uuid)
    {:ok, _} = DBStorage.update_version(v1, %{data: %{"featured_image_uuid" => "img-123"}})
    age_post(post.uuid, 600)

    db_post = DBStorage.get_post_by_uuid(post.uuid, [:group])
    StaleFixer.fix_stale_post(db_post)

    reloaded = DBStorage.get_post_by_uuid(post.uuid)
    # A featured-image-only version is content — must not be auto-trashed.
    assert is_nil(reloaded.trashed_at)
  end

  test "does NOT trash a version that has only an audio file" do
    {:ok, group} = Groups.add_group(unique_name(), mode: "timestamp")
    {:ok, post} = Posts.create_post(group["slug"], %{})
    [v1] = DBStorage.list_versions(post.uuid)
    {:ok, _} = DBStorage.update_version(v1, %{data: %{"audio_uuid" => "audio-123"}})
    age_post(post.uuid, 600)

    db_post = DBStorage.get_post_by_uuid(post.uuid, [:group])
    StaleFixer.fix_stale_post(db_post)

    # An audio-only version is content too — FileReferences protects the
    # file, so the auto-trash must not discard the post holding it.
    assert is_nil(DBStorage.get_post_by_uuid(post.uuid).trashed_at)
  end

  test "does NOT trash a post whose only content is a legacy per-language image or an OG image" do
    {:ok, group} = Groups.add_group(unique_name(), mode: "timestamp")

    # Legacy V1 per-language featured image, still served by the mapper.
    {:ok, legacy} = Posts.create_post(group["slug"], %{})
    [v1] = DBStorage.list_versions(legacy.uuid)
    [c1] = DBStorage.list_contents(v1.uuid)

    {:ok, _} =
      DBStorage.update_content(c1, %{data: %{"featured_image_uuid" => "img-legacy"}})

    # An OG image override alone.
    {:ok, og_only} = Posts.create_post(group["slug"], %{})
    [v2] = DBStorage.list_versions(og_only.uuid)
    [c2] = DBStorage.list_contents(v2.uuid)
    {:ok, _} = DBStorage.update_content(c2, %{data: %{"og" => %{"image_uuid" => "og-img"}}})

    age_post(legacy.uuid, 600)
    age_post(og_only.uuid, 600)

    StaleFixer.fix_stale_post(DBStorage.get_post_by_uuid(legacy.uuid, [:group]))
    StaleFixer.fix_stale_post(DBStorage.get_post_by_uuid(og_only.uuid, [:group]))

    assert is_nil(DBStorage.get_post_by_uuid(legacy.uuid).trashed_at)
    assert is_nil(DBStorage.get_post_by_uuid(og_only.uuid).trashed_at)
  end

  test "auto-trashing an empty post drops its pending release markers" do
    # `DBStorage.trash_post/1` clears pending releases in its transaction so
    # a restore revives nothing; the auto-trash took a plain update_post and
    # left the marker, so a restore before the release time let the worker
    # publish the discarded draft.
    {:ok, group} = Groups.add_group(unique_name(), mode: "slug")
    {:ok, post} = Posts.create_post(group["slug"], %{})
    {:ok, _v2} = Versions.create_version_from(group["slug"], post.uuid, 1)

    [_v1, v2] = DBStorage.list_versions(post.uuid)

    {:ok, _} =
      DBStorage.update_version(v2, %{
        data: Map.put(v2.data || %{}, "scheduled_at", "2026-12-31T10:00")
      })

    age_post(post.uuid, 600)

    StaleFixer.fix_stale_post(DBStorage.get_post_by_uuid(post.uuid, [:group]))

    assert not is_nil(DBStorage.get_post_by_uuid(post.uuid).trashed_at)
    [_, v2_after] = DBStorage.list_versions(post.uuid)
    refute Map.has_key?(v2_after.data || %{}, "scheduled_at")
  end

  test "reading an empty post past the grace period by uuid answers not found once it is trashed" do
    {:ok, group} = Groups.add_group(unique_name(), mode: "slug")
    {:ok, post} = Posts.create_post(group["slug"], %{})
    age_post(post.uuid, 600)

    assert {:error, :not_found} = Posts.read_post_by_uuid(post.uuid)
    refute is_nil(DBStorage.get_post_by_uuid(post.uuid).trashed_at)
  end

  test "sweep_posts/1 repairs a whole group as fix_stale_post/1 does, post by post" do
    {:ok, group} = Groups.add_group(unique_name(), mode: "timestamp")
    {:ok, empty} = Posts.create_post(group["slug"], %{})
    {:ok, kept} = Posts.create_post(group["slug"], %{})
    [v1] = DBStorage.list_versions(kept.uuid)
    {:ok, _} = DBStorage.update_version(v1, %{data: %{"featured_image_uuid" => "img-123"}})
    {:ok, fresh} = Posts.create_post(group["slug"], %{})
    age_post(empty.uuid, 600)
    age_post(kept.uuid, 600)

    assert :ok = StaleFixer.sweep_posts(DBStorage.list_posts(group["slug"]))

    refute is_nil(DBStorage.get_post_by_uuid(empty.uuid).trashed_at)
    # Content (a featured image) and the grace period still protect a post.
    assert is_nil(DBStorage.get_post_by_uuid(kept.uuid).trashed_at)
    assert is_nil(DBStorage.get_post_by_uuid(fresh.uuid).trashed_at)
  end

  test "sweep_posts/1 leaves a post that gained content after the chunk was read" do
    {:ok, group} = Groups.add_group(unique_name(), mode: "timestamp")
    {:ok, post} = Posts.create_post(group["slug"], %{})
    age_post(post.uuid, 600)
    [version] = DBStorage.list_versions(post.uuid)
    test_pid = self()
    handler = {__MODULE__, make_ref()}

    # An autosave landing right after the sweep read the chunk's contents
    # (the batch read is the one query of contents by a list of versions).
    :telemetry.attach(
      handler,
      [:phoenix_kit_publishing, :test, :repo, :query],
      fn _event, _measurements, %{source: source, query: sql}, _config ->
        if self() == test_pid and source == "phoenix_kit_publishing_contents" and
             sql =~ "= ANY(" do
          :telemetry.detach(handler)

          from(c in PhoenixKit.Modules.Publishing.PublishingContent,
            where: c.version_uuid == ^version.uuid
          )
          |> Repo.update_all(set: [content: "Autosaved text."])
        end
      end,
      nil
    )

    try do
      StaleFixer.sweep_posts(DBStorage.list_posts(group["slug"]))
    after
      :telemetry.detach(handler)
    end

    assert [%{content: "Autosaved text."}] = DBStorage.list_contents(version.uuid)
    assert is_nil(DBStorage.get_post_by_uuid(post.uuid).trashed_at)
  end
end
