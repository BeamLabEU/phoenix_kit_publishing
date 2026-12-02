defmodule PhoenixKitPublishing.LeafPinConformanceTest do
  use ExUnit.Case, async: true

  # 0.9.0 is the first Leaf with `tag_previews` and `media_url`, which the editor
  # passes on every render. 0.10.1 is the floor because 0.10.0's new escaping came
  # with bugs this editor walks straight into: text from `insert_markdown` (the
  # component toolbar) could arrive backslash-escaped, and text typed after a
  # `[[…]]` link was dropped on save. 0.13.7 is the floor for live editing: the
  # editor joins a `Leaf.Collab.Room` per document (`join/2` with `deny:`,
  # `leave/1`, the room's `:idle_after`, `{:leaf_conflict, …}`). The ceiling is
  # 0.14.0: live editing leans on Leaf internals a minor may change
  # (test/leaf_internals_conformance_test.exs); raise it with that test.
  test "Leaf has live editing, and stays on the 0.13 line whose internals live editing uses" do
    {:leaf, requirement} =
      Enum.find(Mix.Project.config()[:deps], &(elem(&1, 0) == :leaf))

    for version <- ["0.5.1", "0.8.0", "0.9.0", "0.10.0", "0.10.1", "0.13.6", "0.14.0", "1.0.0"] do
      refute Version.match?(version, requirement)
    end

    for version <- ["0.13.7", "0.13.8", "0.13.99"] do
      assert Version.match?(version, requirement)
    end
  end
end
