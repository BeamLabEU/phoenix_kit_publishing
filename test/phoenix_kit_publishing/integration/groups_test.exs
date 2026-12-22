defmodule PhoenixKit.Integration.Publishing.GroupsTest do
  use PhoenixKit.DataCase, async: true

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.ListingCache
  alias PhoenixKit.Modules.Publishing.Posts

  defp unique_name, do: "Test Group #{System.unique_integer([:positive])}"

  # ============================================================================
  # add_group/2
  # ============================================================================

  describe "add_group/2" do
    test "creates group with defaults (timestamp mode, blog type)" do
      {:ok, group} = Groups.add_group(unique_name())

      assert group["slug"]
      assert group["mode"] == "timestamp"
      assert group["status"] == "active"
      assert group["type"] == "blog"
      assert group["item_singular"] == "post"
      assert group["item_plural"] == "posts"
    end

    test "creates slug-mode group" do
      {:ok, group} = Groups.add_group(unique_name(), mode: "slug")
      assert group["mode"] == "slug"
    end

    test "creates faq type group" do
      {:ok, group} = Groups.add_group(unique_name(), type: "faq")
      assert group["item_singular"] == "question"
      assert group["item_plural"] == "questions"
    end

    test "creates legal type group" do
      {:ok, group} = Groups.add_group(unique_name(), type: "legal")
      assert group["item_singular"] == "document"
      assert group["item_plural"] == "documents"
    end

    test "creates group with custom slug" do
      slug = "custom-slug-#{System.unique_integer([:positive])}"
      {:ok, group} = Groups.add_group(unique_name(), slug: slug)
      assert group["slug"] == slug
    end

    test "creates group with custom item names" do
      {:ok, group} =
        Groups.add_group(unique_name(), item_singular: "recipe", item_plural: "recipes")

      assert group["item_singular"] == "recipe"
      assert group["item_plural"] == "recipes"
    end

    test "creates group with all options combined" do
      {:ok, group} =
        Groups.add_group(unique_name(),
          mode: "slug",
          type: "faq",
          item_singular: "entry",
          item_plural: "entries"
        )

      assert group["mode"] == "slug"
      assert group["item_singular"] == "entry"
      assert group["item_plural"] == "entries"
    end

    test "auto-generates unique slug for duplicate names" do
      name = unique_name()
      {:ok, first} = Groups.add_group(name)
      {:ok, second} = Groups.add_group(name)
      assert first["slug"] != second["slug"]
    end

    test "rejects empty name" do
      assert {:error, :invalid_name} = Groups.add_group("")
    end

    test "rejects whitespace-only name" do
      assert {:error, :invalid_name} = Groups.add_group("   ")
    end

    # The mode is locked at creation: an unknown one used to become a
    # timestamp group for good, which left the `:invalid_mode` branches of
    # add_group/2 and Web.New unreachable.
    test "an invalid mode is refused, not replaced by the default" do
      assert {:error, :invalid_mode} = Groups.add_group(unique_name(), mode: "invalid")
    end

    test "normalizes mode case" do
      {:ok, group} = Groups.add_group(unique_name(), mode: "SLUG")
      assert group["mode"] == "slug"
    end

    test "auto-generates slug from name" do
      {:ok, group} = Groups.add_group("My Great Blog")
      assert group["slug"] =~ "my-great-blog"
    end

    test "map opts work same as keyword opts" do
      {:ok, group} = Groups.add_group(unique_name(), %{mode: "slug", type: "faq"})
      assert group["mode"] == "slug"
    end
  end

  # ============================================================================
  # fetch_group/1
  # ============================================================================

  describe "fetch_group/1" do
    test "returns group by slug" do
      {:ok, created} = Groups.add_group(unique_name())
      assert {:ok, found} = Groups.fetch_group(created["slug"])
      assert found["slug"] == created["slug"]
      assert found["name"] == created["name"]
    end

    test "returns all data fields" do
      {:ok, created} = Groups.add_group(unique_name(), type: "faq", mode: "slug")
      {:ok, found} = Groups.fetch_group(created["slug"])

      assert found["mode"] == "slug"
      assert found["status"] == "active"
      assert found["item_singular"] == "question"
    end

    test "returns trashed group (fetch_group finds any status)" do
      {:ok, group} = Groups.add_group(unique_name())
      {:ok, _} = Groups.trash_group(group["slug"])
      {:ok, found} = Groups.fetch_group(group["slug"])
      assert found["status"] == "trashed"
    end

    test "returns error for nonexistent slug" do
      assert {:error, :not_found} = Groups.fetch_group("nonexistent-slug")
    end
  end

  describe "get_group/1 (deprecated delegate)" do
    # `phoenix_kit_legal` still calls the old name through the facade, so the
    # delegate keeps the tuple shape. Called through a variable module: a
    # static call to a deprecated function is a compile warning.
    test "still answers with the tuple shape of fetch_group/1" do
      {:ok, created} = Groups.add_group(unique_name())

      assert {:ok, found} = deprecated_get_group(Groups, created["slug"])
      assert found["slug"] == created["slug"]
      assert {:error, :not_found} = deprecated_get_group(Groups, "nonexistent-slug")
    end

    test "the facade's get_group/1 answers with the same tuple shape" do
      {:ok, created} = Groups.add_group(unique_name())

      assert {:ok, %{"slug" => slug}} = deprecated_get_group(Publishing, created["slug"])
      assert slug == created["slug"]
      assert {:error, :not_found} = deprecated_get_group(Publishing, "nonexistent-slug")
    end
  end

  defp deprecated_get_group(mod, slug), do: mod.get_group(slug)

  # ============================================================================
  # list_groups/0 and list_groups/1
  # ============================================================================

  describe "list_groups/0 and list_groups/1" do
    test "lists active groups" do
      {:ok, group} = Groups.add_group(unique_name())
      groups = Groups.list_groups()
      slugs = Enum.map(groups, & &1["slug"])
      assert group["slug"] in slugs
    end

    test "excludes trashed groups from default listing" do
      {:ok, group} = Groups.add_group(unique_name())
      {:ok, _} = Groups.trash_group(group["slug"])
      groups = Groups.list_groups()
      slugs = Enum.map(groups, & &1["slug"])
      refute group["slug"] in slugs
    end

    test "lists trashed groups when filtered" do
      {:ok, group} = Groups.add_group(unique_name())
      {:ok, _} = Groups.trash_group(group["slug"])
      trashed = Groups.list_groups("trashed")
      slugs = Enum.map(trashed, & &1["slug"])
      assert group["slug"] in slugs
    end

    test "returns maps with expected keys" do
      {:ok, _} = Groups.add_group(unique_name())
      [group | _] = Groups.list_groups()

      assert Map.has_key?(group, "slug")
      assert Map.has_key?(group, "name")
      assert Map.has_key?(group, "mode")
      assert Map.has_key?(group, "status")
    end
  end

  # ============================================================================
  # update_group/2
  # ============================================================================

  describe "update_group/2" do
    test "updates group name" do
      {:ok, group} = Groups.add_group(unique_name())
      new_name = unique_name()
      {:ok, updated} = Groups.update_group(group["slug"], %{name: new_name})
      assert updated["name"] == new_name
    end

    test "a map-shaped name or slug param is refused or ignored, not a 500" do
      # A crafted `group[name][x]=1` arrives as a map; `to_string/1` on it
      # raised Protocol.UndefinedError and 500'd the update.
      {:ok, group} = Groups.add_group(unique_name())

      assert {:error, :invalid_name} = Groups.update_group(group["slug"], %{name: %{"x" => 1}})

      assert {:ok, updated} = Groups.update_group(group["slug"], %{slug: %{"x" => 1}})
      assert updated["slug"] == group["slug"]
    end

    test "updates group slug" do
      {:ok, group} = Groups.add_group(unique_name())
      new_slug = "updated-slug-#{System.unique_integer([:positive])}"
      {:ok, updated} = Groups.update_group(group["slug"], %{slug: new_slug})
      assert updated["slug"] == new_slug
      assert {:error, :not_found} = Groups.fetch_group(group["slug"])
    end

    test "renaming the slug invalidates the old slug's listing cache (L6)" do
      {:ok, group} = Groups.add_group(unique_name(), mode: "slug")
      old_slug = group["slug"]

      :ok = ListingCache.regenerate(old_slug)
      assert ListingCache.exists?(old_slug)

      {:ok, _} =
        Groups.update_group(old_slug, %{slug: "renamed-#{System.unique_integer([:positive])}"})

      # The old slug's cache entry must be dropped, not left dangling.
      refute ListingCache.exists?(old_slug)
    end

    test "preserves unchanged fields on partial update" do
      {:ok, group} = Groups.add_group(unique_name(), mode: "slug")
      {:ok, updated} = Groups.update_group(group["slug"], %{name: "New Name"})
      assert updated["mode"] == "slug"
      assert updated["slug"] == group["slug"]
    end

    test "rejects empty name update" do
      {:ok, group} = Groups.add_group(unique_name())
      assert {:error, :invalid_name} = Groups.update_group(group["slug"], %{name: ""})
    end

    test "returns error for nonexistent group" do
      assert {:error, :not_found} = Groups.update_group("nonexistent", %{name: "New"})
    end
  end

  # ============================================================================
  # update_group/3 — per-group display settings + name_i18n (data JSONB)
  # ============================================================================

  describe "update_group/3 display settings" do
    test "persists boolean and enum settings" do
      {:ok, group} = Groups.add_group(unique_name())

      {:ok, updated} =
        Groups.update_group(group["slug"], %{
          "show_post_count" => "true",
          "post_width" => "wide",
          "listing_sort" => "oldest"
        })

      assert updated["show_post_count"] == true
      assert updated["post_width"] == "wide"
      assert updated["listing_sort"] == "oldest"
    end

    test "ignores an out-of-whitelist enum value, keeping the stored one" do
      {:ok, group} = Groups.add_group(unique_name())
      {:ok, _} = Groups.update_group(group["slug"], %{"post_width" => "wide"})
      {:ok, updated} = Groups.update_group(group["slug"], %{"post_width" => "gigantic"})
      assert updated["post_width"] == "wide"
    end

    test "a partial update leaves unrelated settings intact" do
      {:ok, group} = Groups.add_group(unique_name())
      {:ok, _} = Groups.update_group(group["slug"], %{"show_reading_time" => "true"})
      {:ok, updated} = Groups.update_group(group["slug"], %{name: unique_name()})
      assert updated["show_reading_time"] == true
    end

    test "the GroupSettings validate → update_group round-trip persists atom-keyed input" do
      # Regression: validate_params/1 used to keep atom keys, which
      # merge_group_config (string-keyed) silently ignored.
      alias PhoenixKit.Modules.Publishing.GroupSettings

      {:ok, group} = Groups.add_group(unique_name())

      assert {:ok, params} =
               GroupSettings.validate_params(%{post_width: "narrow", show_breadcrumbs: true})

      {:ok, updated} = Groups.update_group(group["slug"], params)
      assert updated["post_width"] == "narrow"
      assert updated["show_breadcrumbs"] == true
    end
  end

  describe "update_group/3 name_i18n" do
    test "stores non-blank per-language overrides and drops blank ones" do
      {:ok, group} = Groups.add_group(unique_name())

      {:ok, updated} =
        Groups.update_group(group["slug"], %{
          "name_i18n" => %{"fr-FR" => "  Blogue  ", "et" => ""}
        })

      assert updated["name_i18n"] == %{"fr-FR" => "Blogue"}
    end

    test "an all-blank submission clears the overrides" do
      {:ok, group} = Groups.add_group(unique_name())
      {:ok, _} = Groups.update_group(group["slug"], %{"name_i18n" => %{"fr" => "Blogue"}})
      {:ok, updated} = Groups.update_group(group["slug"], %{"name_i18n" => %{"fr" => "  "}})
      assert updated["name_i18n"] == %{}
    end

    test "drops non-binary override values instead of raising" do
      # Crafted params (group[name_i18n][en][x]=y) or a programmatic caller can
      # hand a nested map — to_string/1 on it used to raise Protocol.UndefinedError.
      {:ok, group} = Groups.add_group(unique_name())

      {:ok, updated} =
        Groups.update_group(group["slug"], %{
          "name_i18n" => %{"en" => %{"x" => "y"}, "fr" => "Blogue", "ru" => 42}
        })

      assert updated["name_i18n"] == %{"fr" => "Blogue"}
    end

    test "caps an override at the primary name's max length" do
      alias PhoenixKit.Modules.Publishing.Constants

      {:ok, group} = Groups.add_group(unique_name())
      long = String.duplicate("a", Constants.max_group_name_length() + 50)

      {:ok, updated} = Groups.update_group(group["slug"], %{"name_i18n" => %{"fr" => long}})

      assert String.length(updated["name_i18n"]["fr"]) == Constants.max_group_name_length()
    end
  end

  describe "translated_group_name/2" do
    test "resolves exact, base-tolerant, and fallback lookups on the public map" do
      {:ok, group} = Groups.add_group(unique_name())

      {:ok, updated} =
        Groups.update_group(group["slug"], %{"name_i18n" => %{"fr-FR" => "Blogue"}})

      # Exact + base-tolerant in both directions.
      assert Groups.translated_group_name(updated, "fr-FR") == "Blogue"
      assert Groups.translated_group_name(updated, "fr") == "Blogue"
      # No translation -> primary name.
      assert Groups.translated_group_name(updated, "de") == updated["name"]
      # Nil language -> primary name.
      assert Groups.translated_group_name(updated, nil) == updated["name"]
    end
  end

  # ============================================================================
  # trash_group/1 and restore_group/1
  # ============================================================================

  describe "trash and restore lifecycle" do
    test "trash_group/1 soft-deletes group" do
      {:ok, group} = Groups.add_group(unique_name())
      assert {:ok, _slug} = Groups.trash_group(group["slug"])
      {:ok, found} = Groups.fetch_group(group["slug"])
      assert found["status"] == "trashed"
    end

    test "restore_group/1 restores trashed group" do
      {:ok, group} = Groups.add_group(unique_name())
      {:ok, _} = Groups.trash_group(group["slug"])
      assert {:ok, _slug} = Groups.restore_group(group["slug"])
      {:ok, found} = Groups.fetch_group(group["slug"])
      assert found["status"] == "active"
    end

    test "trashed group not in default listing, restored group is" do
      {:ok, group} = Groups.add_group(unique_name())
      slug = group["slug"]

      {:ok, _} = Groups.trash_group(slug)
      refute slug in Enum.map(Groups.list_groups(), & &1["slug"])

      {:ok, _} = Groups.restore_group(slug)
      assert slug in Enum.map(Groups.list_groups(), & &1["slug"])
    end
  end

  # ============================================================================
  # remove_group/2
  # ============================================================================

  describe "remove_group/2" do
    test "hard-deletes empty group" do
      {:ok, group} = Groups.add_group(unique_name())
      assert {:ok, _} = Groups.remove_group(group["slug"])
      assert {:error, :not_found} = Groups.fetch_group(group["slug"])
    end

    test "refuses to delete group with posts unless forced" do
      {:ok, group} = Groups.add_group(unique_name())
      {:ok, _post} = Posts.create_post(group["slug"], %{})
      assert {:error, {:has_posts, count}} = Groups.remove_group(group["slug"])
      assert count >= 1
    end

    test "force-deletes group with posts" do
      {:ok, group} = Groups.add_group(unique_name())
      {:ok, _post} = Posts.create_post(group["slug"], %{})
      assert {:ok, _} = Groups.remove_group(group["slug"], force: true)
      assert {:error, :not_found} = Groups.fetch_group(group["slug"])
    end

    test "force-delete cascades to all posts and versions" do
      {:ok, group} = Groups.add_group(unique_name())
      {:ok, post} = Posts.create_post(group["slug"], %{title: "Will Be Deleted"})
      {:ok, _} = Groups.remove_group(group["slug"], force: true)

      # Post should be gone
      assert {:error, _} = Posts.read_post(group["slug"], post[:uuid], nil, nil)
    end

    test "can remove trashed group" do
      {:ok, group} = Groups.add_group(unique_name())
      {:ok, _} = Groups.trash_group(group["slug"])
      assert {:ok, _} = Groups.remove_group(group["slug"])
      assert {:error, :not_found} = Groups.fetch_group(group["slug"])
    end
  end

  # ============================================================================
  # group_name/1 and get_group_mode/1
  # ============================================================================

  describe "group_name/1" do
    test "returns group name by slug" do
      {:ok, group} = Groups.add_group(unique_name())
      assert Groups.group_name(group["slug"]) == group["name"]
    end

    test "returns nil for nonexistent slug" do
      assert Groups.group_name("nonexistent") == nil
    end
  end

  describe "get_group_mode/1" do
    test "returns timestamp for timestamp-mode group" do
      {:ok, group} = Groups.add_group(unique_name(), mode: "timestamp")
      assert Groups.get_group_mode(group["slug"]) == "timestamp"
    end

    test "returns slug for slug-mode group" do
      {:ok, group} = Groups.add_group(unique_name(), mode: "slug")
      assert Groups.get_group_mode(group["slug"]) == "slug"
    end
  end

  # ============================================================================
  # preset_types/0 and valid_types/0
  # ============================================================================

  describe "preset_types/0" do
    test "returns list of type definitions with required fields" do
      types = Groups.preset_types()
      assert length(types) >= 3

      for type <- types do
        assert Map.has_key?(type, :type)
        assert Map.has_key?(type, :label)
        assert Map.has_key?(type, :item_singular)
        assert Map.has_key?(type, :item_plural)
      end
    end
  end

  describe "valid_types/0" do
    test "includes all preset types" do
      valid = Groups.valid_types()
      assert "blog" in valid
      assert "faq" in valid
      assert "legal" in valid
    end
  end
end
