defmodule PhoenixKitPublishing.LeafPinConformanceTest do
  use ExUnit.Case, async: true

  # 0.15 is the floor: the editor passes `html_mode` to `<.leaf_editor>`
  # (the HTML tab is opt-in from 0.15; an older Leaf does not declare the
  # attribute). The ceiling stays open through later 0.x minors: a
  # three-segment `~>` held a release behind in hosts resolving a newer Leaf
  # alongside core. What earlier versions brought is in AGENTS.md.
  test "Leaf is 0.15 or later, without excluding later 0.x minors" do
    {:leaf, requirement} =
      Enum.find(Mix.Project.config()[:deps], &(elem(&1, 0) == :leaf))

    for version <- ~w(0.14.2 0.14.99 1.0.0) do
      refute Version.match?(version, requirement)
    end

    for version <- ~w(0.15.0 0.15.1 0.16.0 0.99.0) do
      assert Version.match?(version, requirement)
    end
  end
end
