defmodule PhoenixKitPublishing.LeafPinConformanceTest do
  use ExUnit.Case, async: true

  # 0.9.0 is the first Leaf with `tag_previews` and `media_url`, which the editor
  # passes on every render. 0.10.1 is the floor because 0.10.0's new escaping came
  # with bugs this editor walks straight into: text from `insert_markdown` (the
  # component toolbar) could arrive backslash-escaped, and text typed after a
  # `[[…]]` link was dropped on save. 0.13.7 is the floor for live editing: the
  # editor joins a `Leaf.Collab.Room` per document (`join/2` with `deny:`,
  # `leave/1`, the room's `:idle_after`, `{:leaf_conflict, …}`). 0.14.1 is the
  # floor now: 0.14.0 (never published) stops stored strikethrough and empty
  # lines from being lost (alexdont/leaf#17, #18) and live editing's first
  # edit after a page load from replacing the room's document (#20). The
  # ceiling is the next minor: live editing leans on Leaf internals a minor may
  # change (test/leaf_internals_conformance_test.exs); raise it with that test.
  test "Leaf is 0.14.1 or later, on the 0.14 line whose internals live editing uses" do
    {:leaf, requirement} =
      Enum.find(Mix.Project.config()[:deps], &(elem(&1, 0) == :leaf))

    for version <- ~w(0.5.1 0.10.1 0.13.7 0.13.10 0.14.0 0.15.0 1.0.0) do
      refute Version.match?(version, requirement)
    end

    for version <- ~w(0.14.1 0.14.2 0.14.99) do
      assert Version.match?(version, requirement)
    end
  end
end
