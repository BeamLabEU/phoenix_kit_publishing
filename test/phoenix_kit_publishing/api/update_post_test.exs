defmodule PhoenixKit.Modules.Publishing.API.UpdatePostTest do
  use PhoenixKit.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitPublishing.ActivityLogAssertions

  alias PhoenixKit.Modules.Publishing.API.{Danger, TextScan}
  alias PhoenixKit.Modules.Publishing.{Groups, Posts, PublishingContent, PublishingPost}
  alias PhoenixKitPublishing.Test.ApiCase
  alias PhoenixKitPublishing.Test.ApiFixtures, as: Fx
  alias PhoenixKitPublishing.Test.MediaFixtures
  alias PhoenixKitPublishing.Test.Repo, as: TestRepo

  setup do
    Fx.languages!()
    g = Fx.group!()
    post = Fx.post!(g["slug"], %{title: "Hello", slug: "hello"})
    Fx.body!(g["slug"], post[:uuid], "# Body")
    %{g: g, post: post}
  end

  defp edit(ctx, fields, overrides \\ %{}),
    do:
      ApiCase.call(
        "publishing.update_post",
        Map.merge(%{"post" => Fx.ref(ctx.post)}, fields),
        overrides
      )

  defp body(ctx, language \\ "en-US"), do: Fx.content(ctx.post[:uuid], language).content

  test "custom_fields that would be stored cut, dropped or merged are refused", ctx do
    many = for i <- 1..31, into: %{}, do: {"k#{i}", "v"}

    for fields <- [
          many,
          %{"long" => String.duplicate("x", 2001)},
          %{"A b" => "first", "a-b" => "second"},
          %{"nested" => %{"x" => 1}},
          %{"list" => ["a"]},
          %{"!!!" => "no name left"}
        ] do
      assert {:error, :validation_failed, _message,
              %{errors: [%{path: "custom_fields", reason: "invalid_custom_fields"}]}} =
               edit(ctx, %{"custom_fields" => fields})
    end

    refute Map.has_key?(Fx.version(ctx.post[:uuid]).data, "custom_fields")

    # numbers and booleans are text; a blank value leaves its field out
    assert {:ok, %{"action" => "updated"}} =
             edit(ctx, %{"custom_fields" => %{"n" => 3, "ok" => true, "gone" => " "}})

    assert Fx.version(ctx.post[:uuid]).data["custom_fields"] == %{"n" => "3", "ok" => "true"}
  end

  test "custom_fields: replaced as a whole, unchanged when equal, null clears, get_post returns them",
       ctx do
    assert {:ok,
            %{
              "action" => "updated",
              "changed" => [%{"field" => "custom_fields", "scope" => "version"}]
            }} =
             edit(ctx, %{"custom_fields" => %{"Package" => "billing", "version" => "1.0"}})

    assert Fx.version(ctx.post[:uuid]).data["custom_fields"] == %{
             "package" => "billing",
             "version" => "1.0"
           }

    assert {:ok, %{"action" => "unchanged"}} =
             edit(ctx, %{"custom_fields" => %{"package" => "billing", "version" => "1.0"}})

    assert {:ok, %{"fields" => %{"custom_fields" => %{"version" => "1.0"}}}} =
             ApiCase.call("publishing.get_post", %{"post" => Fx.ref(ctx.post)})

    assert {:ok, %{"action" => "updated"}} = edit(ctx, %{"custom_fields" => nil})
    refute Map.has_key?(Fx.version(ctx.post[:uuid]).data, "custom_fields")
  end

  test "a draft edit updates title and content, keeps the slug and never publishes", ctx do
    assert {:ok, %{"action" => "updated", "changed" => changed}} =
             edit(ctx, %{"title" => "New", "content" => "new body"})

    assert changed |> Enum.map(& &1["field"]) |> Enum.sort() == ["content", "title"]
    assert Enum.all?(changed, &(&1["scope"] == "language"))
    db = Fx.db_post(ctx.post[:uuid])
    assert db.slug == "hello" and db.active_version_uuid == nil
    assert Fx.version(ctx.post[:uuid]).status == "draft"
    assert body(ctx) == "new body"
  end

  test "the context write is called with publish: false and none of the keys the tool never sends",
       ctx do
    ApiCase.trace_update_post!()

    assert {:ok, %{"action" => "updated"}} = edit(ctx, %{"title" => "Traced"})

    assert_receive {:traced, [_group, _post, params, opts]}, 1000
    assert Keyword.fetch!(opts, :publish) == false

    for key <- ~w(status published_at url_slug tags) do
      refute Map.has_key?(params, key), key
    end
  end

  test "status, published_at, url_slug, tags and force are rejected by the schema", ctx do
    for key <- ~w(status published_at url_slug tags force) do
      assert {:error, :validation_failed, _, _} = edit(ctx, %{key => "x", "title" => "T"}), key
    end
  end

  test "no field at all is empty_update", ctx do
    assert {:error, :validation_failed, _, %{errors: [%{reason: "empty_update"}]}} =
             edit(ctx, %{})
  end

  test "an update that changes nothing answers unchanged and writes no activity row", ctx do
    {:ok, _} = edit(ctx, %{"title" => "Same"})
    n = length(list_activities())
    assert {:ok, %{"action" => "unchanged"}} = edit(ctx, %{"title" => "Same"})
    assert length(list_activities()) == n
  end

  test "a body of 262,144 bytes of brackets, which the text rule lets through, saves in bounded time",
       ctx do
    body = String.duplicate("[", 262_144)
    refute TextScan.dangerous?(body)

    {us, result} = :timer.tc(fn -> edit(ctx, %{"content" => body}) end)

    assert {:ok, %{"action" => "updated"}} = result
    assert us < 5_000_000
  end

  test "the unchanged preview asks for a confirmation exactly when the gate would", ctx do
    Fx.body!(ctx.g["slug"], ctx.post[:uuid], "plain <b>bold</b>")
    input = %{"post" => Fx.ref(ctx.post), "content" => "plain <b>bold</b>"}

    assert Danger.update_post(input, %{})

    assert {:preview, %{"requires_confirmation" => true, "rows" => [%{"action" => "unchanged"}]},
            _} = edit(ctx, %{"content" => "plain <b>bold</b>"}, %{dry_run?: true})

    Fx.body!(ctx.g["slug"], ctx.post[:uuid], "plain text")
    refute Danger.update_post(%{input | "content" => "plain text"}, %{})

    assert {:preview, %{"requires_confirmation" => false, "rows" => [%{"action" => "unchanged"}]},
            _} =
             edit(ctx, %{"content" => "plain text"}, %{dry_run?: true})
  end

  test "description is version-level: it applies to every language and is reported with scope version",
       ctx do
    Fx.translation!(ctx.g["slug"], ctx.post[:uuid], "de-DE", "Hallo", "Inhalt")

    assert {:ok, %{"changed" => [%{"field" => "description", "scope" => "version"}]}} =
             edit(ctx, %{"description" => "d", "language" => "de-DE"})

    assert Fx.version(ctx.post[:uuid]).data["description"] == "d"

    assert {:ok, %{"fields" => %{"description" => "d"}}} =
             ApiCase.call("publishing.get_post", %{
               "post" => Fx.ref(ctx.post),
               "language" => "en-US"
             })
  end

  test "og_title alone keeps the stored og description and image", ctx do
    image = MediaFixtures.file!().uuid

    {:ok, _} =
      edit(ctx, %{"og_title" => "T1", "og_description" => "Desc 1", "og_image_id" => image})

    {:ok, _} = edit(ctx, %{"og_title" => "T2"})
    og = PublishingContent.get_og(Fx.content(ctx.post[:uuid]))
    assert og["title"] == "T2" and og["description"] == "Desc 1" and og["image_uuid"] == image
  end

  test "a language metadata edit invalidates an earlier revision", ctx do
    {:ok, %{"revision" => revision}} =
      ApiCase.call("publishing.get_post", %{"post" => Fx.ref(ctx.post)})

    assert {:ok, _} = edit(ctx, %{"og_title" => "Edited elsewhere"})

    assert {:error, :revision_mismatch, _, %{current_revision: current}} =
             edit(ctx, %{"og_title" => "Stale edit", "if_revision" => revision})

    refute current == revision
    assert Fx.content(ctx.post[:uuid]).data["og"]["title"] == "Edited elsewhere"
  end

  test "a confirmation fingerprint binds the stored language metadata", ctx do
    assert {:ok, _} = edit(ctx, %{"og_title" => "Original"})

    assert {:preview, _, before} =
             edit(ctx, %{"og_title" => "Replacement"}, %{dry_run?: true})

    assert {:ok, _} = edit(ctx, %{"og_title" => "Edited elsewhere"})

    assert {:preview, _, after_edit} =
             edit(ctx, %{"og_title" => "Replacement"}, %{dry_run?: true})

    refute before == after_edit
  end

  test "category_ids of the group are accepted, of another group refused", ctx do
    own = Fx.category!(ctx.g["slug"], "Own")
    foreign = Fx.category!(Fx.group!()["slug"], "Foreign")
    assert {:ok, %{"action" => "updated"}} = edit(ctx, %{"category_ids" => [own.uuid]})
    assert Fx.version(ctx.post[:uuid]).data["category_uuids"] == [own.uuid]

    assert {:error, :validation_failed, _, %{errors: [%{reason: "unknown_category"}]}} =
             edit(ctx, %{"category_ids" => [foreign.uuid]})
  end

  # Rows hold lower-case uuids; an upper-case id from a client is the same id.
  test "an upper-case category id is the same category", ctx do
    own = Fx.category!(ctx.g["slug"], "Upper")

    assert {:ok, %{"action" => "updated"}} =
             edit(ctx, %{"category_ids" => [String.upcase(own.uuid)]})

    assert Fx.version(ctx.post[:uuid]).data["category_uuids"] == [own.uuid]
  end

  test "null clears a text field (stored as an empty string)", ctx do
    {:ok, _} = edit(ctx, %{"description" => "d"})

    assert {:ok, %{"changed" => [%{"field" => "description"}]}} =
             edit(ctx, %{"description" => nil})

    assert Fx.version(ctx.post[:uuid]).data["description"] == ""
  end

  test "null or an empty string on a field that was never set is unchanged and writes no activity row",
       ctx do
    n = length(list_activities())

    for fields <- [
          %{"description" => nil},
          %{"description" => ""},
          %{"og_title" => nil},
          %{"og_title" => ""},
          %{"seo_title" => nil, "excerpt" => "", "og_description" => nil}
        ] do
      assert {:ok, %{"action" => "unchanged"}} = edit(ctx, fields), inspect(fields)
    end

    assert length(list_activities()) == n
  end

  test "title: 500 characters is accepted, 501 is refused; the limit counts characters, not bytes",
       ctx do
    assert {:ok, %{"action" => "updated"}} =
             edit(ctx, %{"title" => String.duplicate("é", 300)})

    assert Fx.content(ctx.post[:uuid]).title == String.duplicate("é", 300)

    assert {:ok, %{"action" => "updated"}} = edit(ctx, %{"title" => String.duplicate("a", 500)})

    assert {:error, :validation_failed, _, %{errors: [%{path: "title", limit: 500}]}} =
             edit(ctx, %{"title" => String.duplicate("a", 501)})

    assert Fx.content(ctx.post[:uuid]).title == String.duplicate("a", 500)
  end

  for {kind, overrides} <- [{"write", %{}}, {"dry run", %{dry_run?: true}}] do
    test "with the categories table broken the category_ids check of a #{kind} raises, never unknown_category",
         ctx do
      own = Fx.category!(ctx.g["slug"], "Own")

      TestRepo.query!(
        "ALTER TABLE phoenix_kit_publishing_categories RENAME TO phoenix_kit_publishing_categories_x"
      )

      assert_raise Postgrex.Error, fn ->
        edit(ctx, %{"category_ids" => [own.uuid]}, unquote(Macro.escape(overrides)))
      end

      # rolled back with the sandbox transaction
    end
  end

  test "the fingerprint pins the language the write lands in, also when the language is omitted",
       ctx do
    Fx.translation!(ctx.g["slug"], ctx.post[:uuid], "de-DE", "Hallo", "Inhalt")

    preview = fn ->
      assert {:preview, _, fingerprint} = edit(ctx, %{"title" => "New"}, %{dry_run?: true})
      fingerprint
    end

    before = preview.()
    assert before == preview.()

    # the primary language, which an omitted language means, changes between preview and confirm
    Fx.languages!(["de-DE", "en-US"])
    refute preview.() == before
  end

  test "category_ids compare as a set and duplicates are stored once", ctx do
    a = Fx.category!(ctx.g["slug"], "Cat A")
    b = Fx.category!(ctx.g["slug"], "Cat B")

    assert {:ok, %{"action" => "updated"}} = edit(ctx, %{"category_ids" => [a.uuid, b.uuid]})

    assert {:ok, %{"action" => "unchanged"}} = edit(ctx, %{"category_ids" => [b.uuid, a.uuid]})

    assert {:ok, %{"action" => "updated"}} =
             edit(ctx, %{"category_ids" => [a.uuid, a.uuid]})

    assert Fx.version(ctx.post[:uuid]).data["category_uuids"] == [a.uuid]

    assert {:ok, %{"action" => "unchanged"}} = edit(ctx, %{"category_ids" => [a.uuid, a.uuid]})
  end

  test "a post of a timestamp group is edited by id: title and content change", _ctx do
    ts = Fx.group!(mode: "timestamp")
    stamp = Fx.post!(ts["slug"], %{title: "Stamp"})
    Fx.body!(ts["slug"], stamp[:uuid], "old stamp body")

    assert {:ok, %{"action" => "updated", "changed" => changed, "post" => post}} =
             ApiCase.call("publishing.update_post", %{
               "post" => %{"id" => stamp[:uuid]},
               "title" => "Stamp 2",
               "content" => "new stamp body"
             })

    assert changed |> Enum.map(& &1["field"]) |> Enum.sort() == ["content", "title"]
    assert post["id"] == stamp[:uuid]
    assert Fx.content(stamp[:uuid]).title == "Stamp 2"
    assert Fx.content(stamp[:uuid]).content == "new stamp body"
    assert Fx.db_post(stamp[:uuid]).slug in [nil, ""]
  end

  test "a language with no row is language_missing and the primary body is untouched", ctx do
    assert {:error, :validation_failed, _, %{errors: [%{reason: "language_missing"}]}} =
             edit(ctx, %{"title" => "X", "language" => "de-DE"})

    assert body(ctx) == "# Body"
  end

  test "a primary row stored under the legacy base code is named as such, and one read of the module repairs it",
       ctx do
    TestRepo.update_all(
      from(c in PublishingContent, where: c.version_uuid == ^Fx.version(ctx.post[:uuid]).uuid),
      set: [language: "en"]
    )

    for overrides <- [%{}, %{dry_run?: true}] do
      assert {:error, :validation_failed, _,
              %{errors: [%{reason: "language_missing", message: message}]}} =
               edit(ctx, %{"title" => "X"}, overrides)

      assert message =~ "legacy"
      refute message =~ "set_translation"
    end

    # the API's own read does not repair; the module's read (the admin editor's) does
    assert {:ok, _} = ApiCase.call("publishing.get_post", %{"post" => Fx.ref(ctx.post)})
    assert Fx.content(ctx.post[:uuid], "en") != nil

    assert {:ok, _} = Posts.read_post_by_uuid(ctx.post[:uuid])
    assert {:ok, %{"action" => "updated"}} = edit(ctx, %{"title" => "X"})
    assert Fx.content(ctx.post[:uuid], "en-US").title == "X"
  end

  test "a language that is no longer enabled is language_not_enabled with allowed",
       ctx do
    Fx.translation!(ctx.g["slug"], ctx.post[:uuid], "de-DE", "Hallo", "Inhalt")
    Fx.languages!(["en-US"])

    assert {:error, :validation_failed, _,
            %{errors: [%{reason: "language_not_enabled", allowed: ["en-US"]}]}} =
             edit(ctx, %{"title" => "X", "language" => "de-DE"})
  end

  test "slug: renames in a slug group; invalid, taken by another post and timestamp groups are refused; the same slug is no change",
       ctx do
    assert {:ok, %{"changed" => [%{"field" => "slug", "scope" => "post"}]}} =
             edit(ctx, %{"slug" => "renamed"})

    assert Fx.db_post(ctx.post[:uuid]).slug == "renamed"

    assert {:error, :validation_failed, _, %{errors: [%{reason: "invalid_slug"}]}} =
             edit(ctx, %{"slug" => "Not Valid"})

    Fx.post!(ctx.g["slug"], %{title: "Other", slug: "other"})

    assert {:error, :validation_failed, _, %{errors: [%{reason: "slug_taken"}]}} =
             edit(ctx, %{"slug" => "other"})

    assert {:ok, %{"action" => "unchanged"}} = edit(ctx, %{"slug" => "renamed"})

    ts = Fx.group!(mode: "timestamp")
    stamp = Fx.post!(ts["slug"], %{title: "Stamp"})

    assert {:error, :validation_failed, _, %{errors: [%{reason: "slug_not_allowed"}]}} =
             ApiCase.call("publishing.update_post", %{
               "post" => %{"id" => stamp[:uuid]},
               "slug" => "x"
             })
  end

  test "a dry run of a rename onto a taken slug is slug_taken, for live and trashed posts alike",
       ctx do
    other = Fx.post!(ctx.g["slug"], %{title: "Other", slug: "other"})

    assert {:error, :validation_failed, _, %{errors: [%{reason: "slug_taken"}]}} =
             edit(ctx, %{"slug" => "other"}, %{dry_run?: true})

    {:ok, _} = Posts.trash_post(ctx.g["slug"], other[:uuid])

    assert {:error, :validation_failed, _, %{errors: [%{reason: "slug_taken"}]}} =
             edit(ctx, %{"slug" => "other"}, %{dry_run?: true})

    assert {:preview, _, _} = edit(ctx, %{"slug" => "free-slug"}, %{dry_run?: true})
  end

  test "no draft and no explicit version is no_draft_version; an explicit live version needs the confirmation context",
       ctx do
    Fx.publish!(ctx.g["slug"], ctx.post[:uuid])

    assert {:error, :validation_failed, _, %{errors: [%{reason: "no_draft_version"}]}} =
             edit(ctx, %{"title" => "X"})

    assert {:ok, %{"action" => "updated"}} =
             edit(ctx, %{"title" => "X", "version" => 1}, %{confirmation_uuid: "c"})
  end

  test "a trashed post is post_trashed and a trashed group is group_trashed", ctx do
    {:ok, _} = Posts.trash_post(ctx.g["slug"], ctx.post[:uuid])

    assert {:error, :validation_failed, _, %{errors: [%{reason: "post_trashed"}]}} =
             edit(ctx, %{"title" => "X"})

    g2 = Fx.group!()
    p2 = Fx.post!(g2["slug"], %{title: "T", slug: "t"})
    {:ok, _} = Groups.trash_group(g2["slug"])

    assert {:error, :validation_failed, _, %{errors: [%{reason: "group_trashed"}]}} =
             ApiCase.call("publishing.update_post", %{
               "post" => %{"id" => p2[:uuid]},
               "title" => "X"
             })
  end

  test "a NUL byte in any text field is a validation error with the path, never a 500",
       ctx do
    for field <-
          ~w(title content description seo_title excerpt og_title og_description featured_image_id og_image_id) do
      assert {:error, :validation_failed, _, %{errors: [%{path: ^field}]}} =
               edit(ctx, %{field => "a\u0000b"}),
             field
    end

    assert {:error, :validation_failed, _, %{errors: [%{path: "slug"}]}} =
             edit(ctx, %{"slug" => "a\u0000b"})
  end

  test "a NUL byte in the post ref is invalid_ref, never a raise", ctx do
    assert {:error, :validation_failed, _, %{errors: [%{reason: "invalid_ref"}]}} =
             ApiCase.call("publishing.update_post", %{
               "post" => %{"group" => ctx.g["slug"], "slug" => "a\u0000b"},
               "title" => "X"
             })
  end

  test "an empty or blank title is refused like create_post does, null included", ctx do
    for title <- [nil, "", "   "] do
      assert {:error, :validation_failed, _,
              %{errors: [%{path: "title", reason: "title_required"}]}} =
               edit(ctx, %{"title" => title}),
             inspect(title)
    end

    assert Fx.content(ctx.post[:uuid]).title == "Hello"
  end

  test "image ids must be UUIDs or null: junk is refused, a UUID is stored canonical, null clears",
       ctx do
    for field <- ~w(featured_image_id og_image_id) do
      assert {:error, :validation_failed, _, %{errors: [%{path: ^field}]}} =
               edit(ctx, %{field => "not-a-uuid"}),
             field
    end

    image = MediaFixtures.file!().uuid

    assert {:ok, %{"changed" => [%{"field" => "featured_image_id", "scope" => "version"}]}} =
             edit(ctx, %{"featured_image_id" => String.upcase(image)})

    assert Fx.version(ctx.post[:uuid]).data["featured_image_uuid"] == image

    assert {:ok, %{"changed" => [%{"field" => "featured_image_id"}]}} =
             edit(ctx, %{"featured_image_id" => nil})

    assert Fx.version(ctx.post[:uuid]).data["featured_image_uuid"] in [nil, ""]
  end

  test "an image id must name a usable file of the media library, in a write and in a dry run",
       ctx do
    trashed = MediaFixtures.file!(%{status: "trashed"}).uuid

    hidden =
      MediaFixtures.file!(%{system_managed: true, status: "active"}).uuid

    for field <- ~w(featured_image_id og_image_id),
        id <- [Ecto.UUID.generate(), trashed, hidden],
        overrides <- [%{}, %{dry_run?: true}] do
      assert {:error, :validation_failed, _, %{errors: [%{path: ^field, reason: "unknown_file"}]}} =
               edit(ctx, %{field => id}, overrides),
             "#{field} #{id}"
    end

    assert Fx.version(ctx.post[:uuid]).data["featured_image_uuid"] in [nil, ""]
  end

  test "an image id of ANOTHER library's file is refused as unknown_file", ctx do
    # A hidden private library's file must not become a post's public
    # featured image through a forged id: the tool promises media-library
    # files, and Storage.get_file/1 reads any library.
    other_library = MediaFixtures.library!()
    foreign = MediaFixtures.file!(%{library_uuid: other_library.uuid}).uuid

    for field <- ~w(featured_image_id og_image_id featured_image_override_id),
        overrides <- [%{}, %{dry_run?: true}] do
      assert {:error, :validation_failed, _, %{errors: [%{path: ^field, reason: "unknown_file"}]}} =
               edit(ctx, %{field => foreign}, overrides),
             "#{field}"
    end

    assert Fx.version(ctx.post[:uuid]).data["featured_image_uuid"] in [nil, ""]
  end

  test "featured, sitemap_exclude and featured_image_id are written to the version data with scope version",
       ctx do
    image = MediaFixtures.file!().uuid

    assert {:ok, %{"action" => "updated", "changed" => changed}} =
             edit(ctx, %{
               "featured" => true,
               "sitemap_exclude" => true,
               "featured_image_id" => image
             })

    assert changed |> Enum.map(& &1["field"]) |> Enum.sort() ==
             ["featured", "featured_image_id", "sitemap_exclude"]

    assert Enum.all?(changed, &(&1["scope"] == "version"))
    data = Fx.version(ctx.post[:uuid]).data
    assert data["featured"] == true and data["sitemap_exclude"] == true
    assert data["featured_image_uuid"] == image

    assert {:ok, %{"action" => "unchanged"}} =
             edit(ctx, %{"featured" => true, "sitemap_exclude" => true})
  end

  test "a dry run on the live version requires the confirmation; HTML in the body does too; a plain draft edit does not",
       ctx do
    assert {:preview, %{"requires_confirmation" => true}, _} =
             edit(ctx, %{"content" => "<div>raw html</div>"}, %{dry_run?: true})

    assert {:preview, %{"requires_confirmation" => false}, _} =
             edit(ctx, %{"content" => "plain"}, %{dry_run?: true})

    Fx.publish!(ctx.g["slug"], ctx.post[:uuid])

    assert {:preview, %{"requires_confirmation" => true, "rows" => [row]}, _} =
             edit(ctx, %{"title" => "X", "version" => 1}, %{dry_run?: true})

    assert row["live"] == true and row["public"] != "none"
  end

  test "a bare non-http URL in a draft body requires the confirmation", ctx do
    for url <- ["ftp://evil.example/x", "intent://scan/#Intent;scheme=zxing;end", "xmpp:a@b.c"] do
      assert {:preview, %{"requires_confirmation" => true}, _} =
               edit(ctx, %{"content" => "see " <> url}, %{dry_run?: true})
    end

    assert {:preview, %{"requires_confirmation" => false}, _} =
             edit(ctx, %{"content" => "see https://example.com/x"}, %{dry_run?: true})
  end

  test "the preview clips long text to 500 characters and labels version-level fields", ctx do
    long = String.duplicate("é", 600)

    assert {:preview, %{"rows" => [%{"changes" => changes}]}, _} =
             edit(ctx, %{"description" => long, "featured" => true}, %{dry_run?: true})

    assert changes["description"]["to"] == String.duplicate("é", 500)
    assert changes["description"]["scope"] == "version"
    assert %{"scope" => "version", "from" => false, "to" => true} = changes["featured"]
  end

  test "content: 262,144 bytes is accepted, 262,145 is content_too_large", ctx do
    ok = String.duplicate("a", 262_144)
    assert {:ok, %{"action" => "updated"}} = edit(ctx, %{"content" => ok})

    assert {:error, :validation_failed, _, %{errors: [%{reason: "content_too_large"}]}} =
             edit(ctx, %{"content" => ok <> "a"})
  end

  test "if_revision: a stale value is revision_mismatch with current_revision, the current one passes",
       ctx do
    {:ok, %{"revision" => rev}} =
      ApiCase.call("publishing.get_post", %{"post" => Fx.ref(ctx.post)})

    {:ok, _} = edit(ctx, %{"title" => "Changed"})

    assert {:error, :revision_mismatch, _, %{current_revision: current}} =
             edit(ctx, %{"title" => "Again", "if_revision" => rev})

    assert current =~ ~r/\A[0-9a-f]{64}\z/

    assert {:ok, %{"action" => "updated"}} =
             edit(ctx, %{"title" => "Again", "if_revision" => current})
  end

  test "the activity row is auto, attributed, and lists field names but never values", ctx do
    {:ok, _} = edit(ctx, %{"title" => "Secret Title 123", "description" => "Secret Desc"})

    row =
      Enum.find(
        list_activities(),
        &(&1.action == "publishing.post.updated" and &1.mode == "auto")
      )

    assert row.metadata["via"] == "api" and row.metadata["tool"] == "publishing.update_post"
    assert Enum.sort(row.metadata["fields"]) == ["description", "title"]
    refute inspect(row.metadata) =~ "Secret"
  end

  test "a dry run leaves ALL tables unchanged and previews live, public and scope", ctx do
    before = Fx.table_state()

    assert {:preview, preview, fingerprint} =
             edit(ctx, %{"title" => "New", "content" => "# Body\n\nadded line"}, %{dry_run?: true})

    assert Fx.table_state() == before

    assert [%{"action" => "update", "live" => false, "public" => "none", "changes" => changes}] =
             preview["rows"]

    assert %{"scope" => "language", "from" => "Hello", "to" => "New"} = changes["title"]
    assert changes["content"]["scope"] == "language"
    assert changes["content"]["diff"]["text"] =~ "+added line"
    assert preview["requires_confirmation"] == false
    assert fingerprint =~ ~r/\A[0-9a-f]{64}\z/
  end

  test "a dry run that changes nothing previews an unchanged row and writes nothing", ctx do
    {:ok, _} = edit(ctx, %{"title" => "Same"})
    before = Fx.table_state()

    assert {:preview, %{"rows" => [%{"action" => "unchanged"}], "requires_confirmation" => false},
            fingerprint} = edit(ctx, %{"title" => "Same"}, %{dry_run?: true})

    assert fingerprint =~ ~r/\A[0-9a-f]{64}\z/
    assert Fx.table_state() == before
  end

  test "a dry run does not heal a stale post, while the module's own read does", ctx do
    # A stale pointer: active_version_uuid names a version that is still a draft.
    version = Fx.version(ctx.post[:uuid])
    import Ecto.Query

    TestRepo.update_all(from(p in PublishingPost, where: p.uuid == ^ctx.post[:uuid]),
      set: [active_version_uuid: version.uuid]
    )

    stale = Fx.db_post(ctx.post[:uuid])
    assert stale.active_version_uuid == version.uuid

    assert {:preview, _, _} = edit(ctx, %{"title" => "New"}, %{dry_run?: true})
    assert Fx.db_post(ctx.post[:uuid]).active_version_uuid == version.uuid

    {:ok, _} = Posts.read_post_by_uuid(ctx.post[:uuid])

    assert Fx.db_post(ctx.post[:uuid]).active_version_uuid == nil,
           "the fixture is not stale: this test would be vacuous"
  end

  test "the preview of a body change shows the changed line; beyond 4 KB the diff says truncated",
       ctx do
    long = Enum.map_join(1..400, "\n", &"line #{&1}")
    Fx.body!(ctx.g["slug"], ctx.post[:uuid], long)
    new = String.replace(long, "line 200\n", "line 200 CHANGED\n")

    assert {:preview, %{"rows" => [%{"changes" => %{"content" => %{"diff" => diff}}}]}, _} =
             edit(ctx, %{"content" => new}, %{dry_run?: true})

    assert diff["text"] =~ "+line 200 CHANGED" and diff["truncated"] == false

    rewritten =
      Enum.map_join(
        1..400,
        "\n",
        &"completely different line number #{&1} with some padding text"
      )

    assert {:preview, %{"rows" => [%{"changes" => %{"content" => %{"diff" => big}}}]}, _} =
             edit(ctx, %{"content" => rewritten}, %{dry_run?: true})

    assert big["truncated"] == true and byte_size(big["text"]) <= 4096
  end

  test "the fingerprint follows the post state and the new body, not the diff text", ctx do
    {:preview, _, f1} = edit(ctx, %{"content" => "new A"}, %{dry_run?: true})
    {:preview, _, f1b} = edit(ctx, %{"content" => "new A"}, %{dry_run?: true})
    {:preview, _, f2} = edit(ctx, %{"content" => "new B"}, %{dry_run?: true})
    assert f1 == f1b and f1 != f2
    Fx.body!(ctx.g["slug"], ctx.post[:uuid], "someone else edited")
    {:preview, _, f3} = edit(ctx, %{"content" => "new A"}, %{dry_run?: true})
    assert f3 != f1
  end
end
