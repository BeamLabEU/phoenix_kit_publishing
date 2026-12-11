defmodule PhoenixKit.Modules.Publishing.EmptyLinesBoundsTest do
  @moduledoc """
  Empty-line marking runs on every public render of an author's body, so its
  cost must stay linear in the body size: an escaped `\\<Gallery>` candidate
  must not rescan the text before it.
  """

  use ExUnit.Case, async: true

  alias PhoenixKit.Modules.Publishing.EmptyLines

  defp within(ms, fun) do
    task = Task.async(fun)

    case Task.yield(task, ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, value} -> {:ok, value}
      _ -> :timeout
    end
  end

  test "thousands of escaped component tags are marked in bounded time" do
    body = String.duplicate("Use \\<Gallery> here.\n\n\n", 20_000)

    assert {:ok, count} =
             within(3_000, fn -> EmptyLines.count(body, protect: ["Gallery"]) end)

    assert count > 0
  end

  test "thousands of unclosed component tags are marked in bounded time" do
    body = String.duplicate("<Gallery>\n\n\nText.\n", 20_000)

    assert {:ok, _count} =
             within(3_000, fn -> EmptyLines.count(body, protect: ["Gallery"]) end)
  end

  test "thousands of components are put back in bounded time" do
    body = "Text.\n\n\n" <> String.duplicate("<Image/>\n", 20_000)

    assert {:ok, marked} =
             within(3_000, fn ->
               EmptyLines.mark(body, protect: ["Image"], marker: EmptyLines.new_marker())
             end)

    assert length(String.split(marked, "<Image/>")) == 20_001
  end

  test "escaped and unescaped tags are still told apart" do
    assert EmptyLines.count("\\\\<Gallery>\n![a](/a.png)\n\n\n![b](/b.png)\n</Gallery>",
             protect: ["Gallery"]
           ) == 0

    assert EmptyLines.count("\\<Gallery>\n\n\nx", protect: ["Gallery"]) == 1
  end
end
