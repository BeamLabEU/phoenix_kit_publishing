defmodule PhoenixKitPublishing.LeafPinConformanceTest do
  use ExUnit.Case, async: true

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
