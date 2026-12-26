defmodule PhoenixKit.Modules.Publishing.TableName do
  @moduledoc """
  A table's name as raw SQL has to write it: qualified with the schema prefix
  the install uses (`config :phoenix_kit, prefix: "kit"`), each part quoted.
  Without a prefix it is the bare name, so the SQL of an unprefixed install is
  what it always was.

  Ecto qualifies a query built on a schema by itself (`PhoenixKit.SchemaPrefix`),
  but a hand-written SQL string or `fragment/1` is sent as written, and a bare
  `phoenix_kit_publishing_posts` there resolves through the role's
  `search_path`: on a prefixed install that leaves `search_path` alone it is
  `relation does not exist`.
  """

  @doc "A schema module's table: prefix and source, each quoted, or the bare source without a prefix."
  @spec qualified(module()) :: String.t()
  def qualified(schema) when is_atom(schema),
    do: qualified(schema.__schema__(:prefix), schema.__schema__(:source))

  @doc "The same from the two parts, for a table that has no schema module."
  @spec qualified(String.t() | nil, String.t()) :: String.t()
  def qualified(nil, source) when is_binary(source), do: source

  def qualified(prefix, source) when is_binary(prefix) and is_binary(source),
    do: quote_name(prefix) <> "." <> quote_name(source)

  defp quote_name(name), do: ~s(") <> String.replace(name, ~s("), ~s("")) <> ~s(")
end
