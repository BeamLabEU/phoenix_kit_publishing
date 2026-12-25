defmodule PhoenixKit.Modules.Publishing.TableNameTest do
  @moduledoc """
  The table names hand-written SQL uses. A bare `phoenix_kit_publishing_posts`
  in a SQL string is looked up through `search_path`, so on an install with
  `config :phoenix_kit, prefix: "kit"` it was "relation does not exist"; the
  schema prefix is compile-time configuration, so the suite (which runs without
  one) checks the two forms of the name and that no raw SQL is left unqualified.
  """
  use ExUnit.Case, async: true

  alias PhoenixKit.Modules.Publishing.PublishingPost
  alias PhoenixKit.Modules.Publishing.TableName

  test "without a prefix the name is the bare source" do
    assert TableName.qualified(nil, "phoenix_kit_publishing_posts") ==
             "phoenix_kit_publishing_posts"
  end

  test "with a prefix the name is qualified, each part quoted" do
    assert TableName.qualified("kit", "phoenix_kit_publishing_posts") ==
             ~s("kit"."phoenix_kit_publishing_posts")

    assert TableName.qualified(~s(od"d), "t") == ~s("od""d"."t")
  end

  test "a schema module gives its own source and prefix" do
    assert TableName.qualified(PublishingPost) ==
             TableName.qualified(
               PublishingPost.__schema__(:prefix),
               PublishingPost.__schema__(:source)
             )
  end

  # The regression this guards is an omission, so it is checked where it can
  # recur: any `FROM`/`JOIN` on a literal table of this module in `lib/`
  # (migrations and the schema manifest qualify theirs with their own prefix).
  test "no SQL in lib/ names one of this module's tables unqualified" do
    offenders =
      "lib/**/*.ex"
      |> Path.wildcard()
      |> Enum.reject(&(&1 =~ ~r{/migrations/|/expected_schema\.ex$}))
      |> Enum.flat_map(fn path ->
        path
        |> File.stream!()
        |> Stream.with_index(1)
        |> Enum.filter(fn {line, _} -> line =~ ~r/\b(FROM|JOIN)\s+phoenix_kit_publishing_/ end)
        |> Enum.map(fn {_, number} -> "#{path}:#{number}" end)
      end)

    assert offenders == []
  end
end
