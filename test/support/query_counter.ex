defmodule PhoenixKitPublishing.QueryCounter do
  @moduledoc """
  Counts the database queries a block of code runs, in every process.

  A page load runs its queries in more than one process: the dead render in
  the test process, the connected mount in the LiveView process, async
  assigns in tasks. Ecto's telemetry handler runs in the process that issued
  the query, so the handler sends each one to the collecting process instead
  of reading `self()`.

  Only meaningful in a test module that is not `async: true`: queries other
  tests run at the same time would be counted too (async modules finish
  before synchronous ones start).

      {result, queries} = QueryCounter.collect(fn -> get(conn, "/blog") end)
      length(queries)

  Each query is `%{source: table | nil, sql: String.t(), params: list}`.
  `summary/1` groups them by source (and, for a settings read, by key) for a
  readable failure message.
  """

  @event [:phoenix_kit_publishing, :test, :repo, :query]

  @doc "Runs `fun` and returns `{result, queries}`, oldest query first."
  def collect(fun) when is_function(fun, 0) do
    collector = self()
    ref = make_ref()
    handler_id = {__MODULE__, ref}

    :ok =
      :telemetry.attach(
        handler_id,
        @event,
        fn _event, _measurements, metadata, _config ->
          query = %{source: metadata[:source], sql: metadata[:query], params: metadata[:params]}
          send(collector, {ref, Map.put(query, :caller, caller())})
        end,
        nil
      )

    try do
      result = fun.()
      {result, drain(ref, [])}
    after
      :telemetry.detach(handler_id)
    end
  end

  @doc "Number of queries `fun` runs."
  def count(fun), do: fun |> collect() |> elem(1) |> length()

  @doc "One line per distinct query (source and SQL prefix) with its count."
  def summary(queries) do
    queries
    |> Enum.frequencies_by(fn
      %{source: "phoenix_kit_settings", params: params} = query ->
        "phoenix_kit_settings: #{inspect(params)}" <> caller_line(query)

      %{source: source, sql: sql} = query ->
        "#{source || "-"}: #{String.slice(sql, 0, 140)}" <> caller_line(query)
    end)
    |> Enum.sort_by(fn {_line, n} -> -n end)
    |> Enum.map_join("\n", fn {line, n} -> "  #{n}× #{line}" end)
  end

  defp caller_line(%{caller: nil}), do: ""
  defp caller_line(%{caller: caller}), do: "\n      from " <> caller

  # With PK_QUERY_TRACE=1, the module's own frames that led to the query, so
  # a report says which call to change.
  defp caller do
    if System.get_env("PK_QUERY_TRACE") == "1" do
      {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

      stack
      |> Enum.filter(fn {mod, _f, _a, _loc} ->
        mod |> Atom.to_string() |> String.contains?("Publishing")
      end)
      |> Enum.take(4)
      |> Enum.map_join(" < ", fn {mod, fun, arity, loc} ->
        short = mod |> Module.split() |> Enum.take(-2) |> Enum.join(".")
        "#{short}.#{fun}/#{arity}:#{loc[:line]}"
      end)
    end
  end

  # Late messages of a query that finished just after `fun` returned (a
  # LiveView process answering after the test process moved on) are picked up
  # by a short receive; there is no stable end-of-work signal for them.
  defp drain(ref, acc) do
    receive do
      {^ref, query} -> drain(ref, [query | acc])
    after
      50 -> Enum.reverse(acc)
    end
  end
end
