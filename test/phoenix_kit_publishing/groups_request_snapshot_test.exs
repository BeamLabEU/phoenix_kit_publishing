defmodule PhoenixKit.Modules.Publishing.GroupsRequestSnapshotTest do
  @moduledoc """
  `Groups.with_request_snapshot/1`: inside it the group reads of one public
  request share one query and answer what they answer outside it; the
  snapshot ends with the block.
  """

  use PhoenixKitPublishing.DataCase, async: false

  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKitPublishing.QueryCounter

  setup do
    {:ok, blog} =
      Groups.add_group("Snapshot Blog #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, news} = Groups.add_group("Snapshot News #{System.unique_integer([:positive])}")
    {:ok, gone} = Groups.add_group("Snapshot Gone #{System.unique_integer([:positive])}")
    {:ok, _} = Groups.trash_group(gone["slug"])
    %{slugs: [blog["slug"], news["slug"], gone["slug"]]}
  end

  defp reads(slugs) do
    for slug <- slugs ++ ["no-such-group"] do
      {Groups.fetch_group(slug), Groups.get_group_mode(slug)}
    end ++ [Groups.list_groups(), Groups.list_groups("trashed"), Groups.list_groups(nil)]
  end

  test "the reads answer the same, from one query", %{slugs: slugs} do
    outside = reads(slugs)

    {inside, queries} =
      QueryCounter.collect(fn -> Groups.with_request_snapshot(fn -> reads(slugs) end) end)

    assert inside == outside
    assert length(queries) == 1
  end

  test "the snapshot ends with the block, and a nested block reuses it", %{slugs: [slug | _]} do
    {_, queries} =
      QueryCounter.collect(fn ->
        Groups.with_request_snapshot(fn ->
          Groups.fetch_group(slug)
          Groups.with_request_snapshot(fn -> Groups.fetch_group(slug) end)
          Groups.fetch_group(slug)
        end)
      end)

    assert length(queries) == 1

    {_, after_block} = QueryCounter.collect(fn -> Groups.fetch_group(slug) end)
    assert length(after_block) == 1
  end
end
