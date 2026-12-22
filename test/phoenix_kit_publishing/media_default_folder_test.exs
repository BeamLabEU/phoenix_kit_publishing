defmodule PhoenixKit.Modules.Publishing.MediaDefaultFolderTest do
  @moduledoc """
  A group's default media folder (issue #73): without the host's hooks,
  the files picked, pasted or dropped in a group's editor are filed into
  the folder picked on the group's edit page. It is a key of its own
  (`data["default_media_folder_uuid"]`), so the hooks and the reorganizer,
  which own `data["media_folder_uuid"]`, never move it.
  """

  use PhoenixKitPublishing.DataCase, async: false

  import PhoenixKitPublishing.Test.MediaFixtures

  alias PhoenixKit.Modules.Publishing.MediaFolders

  @app :phoenix_kit_publishing

  setup do
    for key <- [:attachments_parent_folder, :attachments_folder_name],
        do: Application.delete_env(@app, key)

    group = group!("Blog #{System.unique_integer([:positive])}")
    %{group: group, folder: folder!("Blog pictures")}
  end

  test "without a default folder nothing is filed", %{group: group} do
    file = file!()
    refute MediaFolders.filing?(group.slug)
    assert MediaFolders.file_for_post(group.slug, nil, [file.uuid], nil) == :disabled
    assert reload(file).folder_uuid == nil
  end

  test "with one, a file with no home is filed there", %{group: group, folder: folder} do
    {:ok, _} = MediaFolders.set_default_folder(group, folder.uuid)
    file = file!()

    assert MediaFolders.filing?(group.slug)
    assert MediaFolders.file_for_post(group.slug, nil, [file.uuid], nil) == :ok
    assert reload(file).folder_uuid == folder.uuid
  end

  test "it is its own key: the hooks' pointer is untouched", %{group: group, folder: folder} do
    {:ok, updated} = MediaFolders.set_default_folder(group, folder.uuid)

    assert updated.data["default_media_folder_uuid"] == folder.uuid
    refute Map.has_key?(updated.data, "media_folder_uuid")
  end

  test "only a live folder of the Media library is taken", %{group: group} do
    other = folder!("Elsewhere", nil, %{library_uuid: library!().uuid})

    assert MediaFolders.set_default_folder(group, other.uuid) == {:error, :not_a_media_folder}
    assert MediaFolders.set_default_folder(group, "nope") == {:error, :not_a_media_folder}
  end

  test "clearing it keeps the group's other data", %{group: group, folder: folder} do
    {:ok, set} = MediaFolders.set_default_folder(group, folder.uuid)
    {:ok, cleared} = MediaFolders.set_default_folder(set, nil)

    refute Map.has_key?(cleared.data, "default_media_folder_uuid")

    assert Map.drop(cleared.data, ["default_media_folder_uuid"]) ==
             Map.drop(set.data, ["default_media_folder_uuid"])
  end

  test "with the host's hooks configured, the hooks decide", %{group: group, folder: folder} do
    Application.put_env(@app, :attachments_parent_folder, {MediaFolders, :module_folder})
    Application.put_env(@app, :attachments_folder_name, {MediaFolders, :folder_name})

    on_exit(fn ->
      for key <- [:attachments_parent_folder, :attachments_folder_name],
          do: Application.delete_env(@app, key)
    end)

    {:ok, _} = MediaFolders.set_default_folder(group, folder.uuid)
    file = file!()
    assert MediaFolders.file_for_post(group.slug, nil, [file.uuid], nil) == :ok
    refute reload(file).folder_uuid == folder.uuid
  end
end
