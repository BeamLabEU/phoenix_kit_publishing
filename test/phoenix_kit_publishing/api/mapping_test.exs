defmodule PhoenixKit.Modules.Publishing.API.MappingTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias PhoenixKit.Modules.Publishing.API.Common

  # code, reason (nil = none), for each module error
  @mapped %{
    not_found: {:not_found, nil},
    post_not_found: {:not_found, nil},
    group_not_found: {:not_found, nil},
    category_not_found: {:not_found, nil},
    resource_not_found: {:not_found, nil},
    no_post: {:not_found, nil},
    source_not_found: {:validation_failed, "version_not_found"},
    invalid_version: {:validation_failed, "version_not_found"},
    version_not_found: {:validation_failed, "version_not_found"},
    title_required: {:validation_failed, "title_required"},
    slug_already_exists: {:validation_failed, "slug_taken"},
    slug_taken: {:validation_failed, "slug_taken"},
    already_exists: {:validation_failed, "slug_taken"},
    conflicts_with_post_slug: {:validation_failed, "slug_taken"},
    conflicts_with_previous_slug: {:validation_failed, "slug_taken"},
    invalid_slug: {:validation_failed, "invalid_slug"},
    invalid_format: {:validation_failed, "invalid_slug"},
    reserved_language_code: {:validation_failed, "reserved_language_code"},
    reserved_route_word: {:validation_failed, "reserved_route_word"},
    invalid_name: {:validation_failed, "invalid_name"},
    invalid_mode: {:validation_failed, "invalid_mode"},
    invalid_published_at: {:validation_failed, "invalid_published_at"},
    invalid_type: {:validation_failed, "invalid_type"},
    post_trashed: {:validation_failed, "post_trashed"},
    not_published: {:validation_failed, "not_published"},
    no_published_version: {:validation_failed, "not_published"},
    category_cycle: {:validation_failed, "category_cycle"},
    parent_not_found: {:validation_failed, "parent_not_found"},
    parent_wrong_group: {:validation_failed, "parent_wrong_group"},
    timestamp_collision_unresolvable: {:validation_failed, "slot_taken"},
    ai_disabled: {:validation_failed, "ai_not_configured"},
    ai_no_prompt: {:validation_failed, "ai_not_configured"},
    ai_endpoint_not_found: {:validation_failed, "ai_not_configured"},
    ai_endpoint_disabled: {:validation_failed, "ai_not_configured"},
    went_live: {:revision_mismatch, nil},
    locked_check_failed: {:internal_error, nil}
  }

  # Everything else is internal_error
  @internal ~w(db_update_failed content_copy_failed params_not_applied no_uuid cache_miss no_active_version no_version
               invalid_content invalid_path invalid_order invalid_status cannot_delete_live cannot_delete_primary_language
               last_language last_version destination_exists version_access_disabled unpublished scheduled_posts)a

  # A literal copy of Errors.error_atom() (lib/phoenix_kit_publishing/errors.ex) plus the extra atoms the API maps.
  @error_atoms ~w(already_exists cache_miss cannot_delete_live category_cycle conflicts_with_post_slug db_update_failed
    destination_exists group_not_found invalid_content invalid_format invalid_mode invalid_name invalid_order invalid_path
    invalid_slug invalid_status invalid_type invalid_version cannot_delete_primary_language last_language last_version no_post
    no_published_version no_uuid not_found not_published params_not_applied parent_not_found parent_wrong_group post_not_found
    post_trashed resource_not_found reserved_language_code reserved_route_word slug_already_exists slug_taken
    timestamp_collision_unresolvable title_required unpublished version_access_disabled ai_disabled ai_no_prompt
    ai_endpoint_not_found ai_endpoint_disabled category_not_found invalid_published_at scheduled_posts)a ++
                 ~w(source_not_found no_active_version no_version conflicts_with_previous_slug version_not_found
                     content_copy_failed went_live locked_check_failed)a

  test "every module error atom is mapped or listed as internal" do
    for atom <- Enum.uniq(@error_atoms) do
      assert Map.has_key?(@mapped, atom) or atom in @internal, "#{atom} is not classified"
    end
  end

  test "mapped atoms classify as the table says" do
    capture_log(fn ->
      for {atom, {code, reason}} <- @mapped do
        assert {^code, ^reason, _message, _context} = Common.classify(atom), inspect(atom)
      end
    end)
  end

  test "locked_check_failed is mapped by name, not through the catch-all" do
    log =
      capture_log(fn ->
        assert {:internal_error, nil, _, %{}} = Common.classify(:locked_check_failed)
      end)

    assert log =~ "locked check"
    refute log =~ "unclassified"
  end

  test "the log line of an unclassified error names the shape and tag, never the payload" do
    log =
      capture_log(fn ->
        Common.classify({:ai_request_failed, "secret upstream body"})
        Common.classify("secret string reason")
        Common.classify(%{secret: "secret map value"})
        Common.classify(:odd_tag)
        Common.classify(%ArgumentError{message: "secret struct message"})
      end)

    refute log =~ "secret"
    assert log =~ "{ai_request_failed, ...}"
    assert log =~ "odd_tag"
    assert log =~ "ArgumentError"
  end

  test "unclassified atoms and odd shapes are internal_error, and the reason is never returned" do
    capture_log(fn ->
      for reason <- @internal ++ [:something_new, {:publish_failed, :x}, "string", nil, %{}] do
        assert {:internal_error, nil, message, context} = Common.classify(reason)
        refute message =~ "something_new"
        assert context == %{}
      end
    end)
  end

  test "went_live carries its reason in the context" do
    assert {:revision_mismatch, nil, _, %{reason: "went_live"}} = Common.classify(:went_live)
  end

  test "a changeset becomes validation_failed with field paths, never inspect output" do
    changeset =
      {%{}, %{slug: :string}}
      |> Ecto.Changeset.cast(%{slug: "x"}, [:slug])
      |> Ecto.Changeset.add_error(:slug, "is bad", validation: :format)

    assert {:validation_failed, nil, _msg, %{errors: [%{path: "slug", message: "is bad"}]}} =
             Common.classify(changeset)
  end

  test "a unique-constraint changeset is classified by constraint NAME" do
    slug = %Ecto.Changeset{
      valid?: false,
      data: %{},
      errors: [
        group_uuid:
          {"has already been taken",
           [constraint: :unique, constraint_name: "idx_publishing_posts_group_slug"]}
      ]
    }

    slot = %Ecto.Changeset{
      valid?: false,
      data: %{},
      errors: [
        group_uuid:
          {"has already been taken",
           [constraint: :unique, constraint_name: "idx_publishing_posts_group_date_time_unique"]}
      ]
    }

    assert {:validation_failed, "slug_taken", _, _} = Common.classify(slug)
    assert {:validation_failed, "slot_taken", _, _} = Common.classify(slot)
  end

  test "a static scan finds no {:error, atom} / {:error, atom, ...} or rollback(atom) in the sources that the table does not cover" do
    known =
      MapSet.new(
        # `PostAccess` (per-post access control): a reader's denial
        # (`authorize_view/2`) and the Access panel's write errors. No API
        # tool calls `PostAccess`, so none of them can reach `Common`.
        # Live editing (`Collab`, `Posts.write_live_body/5`): a room's
        # store refusing a body changed outside it, a room that cannot
        # start, the document's lock not had in time, a kept copy that
        # could not be written (the room's store answering `:store`). No API tool writes through a room: a body
        # write goes through `Collab.write_body/5`, which answers what the
        # write itself answers.
        # `ScheduledRelease` (the editor's schedule): no API tool calls it;
        # the API's `schedule_post` still moves the post date. Only the
        # editor's schedule rejects an older draft with `:version_moved`.
        # The release check (`publish_version/4`'s `:release_of`, `not_scheduled`,
        # `not_a_draft`, `superseded`) is an option no API tool passes.
        # `BodyImages` (a picture pasted or dropped into the editor's body)
        # and `MediaFolders.set_default_folder/2` (the group's edit page):
        # no API tool calls either.
        @error_atoms ++
          ~w(group_not_active wrong_group no_translated_name not_configured other_library miss comments_unavailable)a ++
          ~w(password login forbidden invalid_kind empty_rule password_too_short rate_limited)a ++
          ~w(password_too_long no_defaults)a ++
          ~w(conflict unavailable busy stash_failed store late)a ++
          ~w(already_live schedule_in_past version_moved not_scheduled not_a_draft superseded)a ++
          ~w(no_user invalid too_large not_an_image storage_failed not_a_media_folder)a
      )

    atoms =
      for path <- Path.wildcard("lib/phoenix_kit_publishing/**/*.ex"),
          not String.contains?(path, "/web/"),
          not String.contains?(path, "/api/"),
          [_full | groups] <-
            Regex.scan(~r/\{:error, :([a-z_]+)[,}]|rollback\(:([a-z_]+)\)/, File.read!(path)),
          atom <- groups,
          atom != "",
          do: String.to_atom(atom)

    unknown = atoms |> Enum.uniq() |> Enum.reject(&MapSet.member?(known, &1))

    assert unknown == [],
           "new error atoms upstream: #{inspect(unknown)}; classify them in Common and this test"
  end
end
