defmodule PhoenixKit.Modules.Publishing.Web.CollabPerfBenchTest do
  @moduledoc false
  # Measures the per-keystroke cost of live editing: two editors in one
  # document, one types N operations, the other must receive them all.
  # Excluded by default (`test_helper.exs`); run on demand:
  #
  #     mix test --only collab_bench test/phoenix_kit_publishing/web/collab_perf_bench_test.exs
  #
  # BENCH_OPS (default 200) sets the burst; BENCH_PROFILE=1 | peer | typist
  # adds a per-function time profile of the LiveView processes (slower).

  use PhoenixKitPublishing.LiveCase, async: false

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Collab
  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKitPublishing.Test.Repo, as: TestRepo

  @moduletag :collab_bench

  @ann "019cce93-0000-7000-8000-0000000c0aa1"
  @ben "019cce93-0000-7000-8000-0000000c0bb2"

  setup do
    for {uuid, email} <- [{@ann, "ann-live@example.com"}, {@ben, "ben-live@example.com"}] do
      TestRepo.query!(
        """
        INSERT INTO phoenix_kit_users (uuid, email, first_name, hashed_password, inserted_at, updated_at)
        VALUES ($1::uuid, $2, $3, 'x', now(), now())
        ON CONFLICT (email) DO NOTHING
        """,
        [Ecto.UUID.dump!(uuid), email, "X"]
      )
    end

    {:ok, group} = Groups.add_group("Bench #{System.unique_integer([:positive])}", mode: "slug")
    slug = group["slug"]
    {:ok, post} = Posts.create_post(slug, %{title: "Bench", slug: "bench"})

    paragraph =
      "Lorem ipsum **dolor** sit amet, [consectetur](https://example.com) adipiscing elit, " <>
        "sed do eiusmod tempor incididunt ut labore et dolore magna aliqua."

    body = Enum.map_join(1..40, "\n\n", fn i -> "## Part #{i}\n\n" <> paragraph end)

    {:ok, _} =
      Publishing.update_post(slug, post, %{"content" => body, "status" => "draft"},
        publish: false
      )

    %{slug: slug, uuid: post[:uuid], body: body}
  end

  defp open(ctx, user_uuid, email) do
    {:ok, view, _html} =
      build_conn()
      |> put_test_scope(fake_scope(user_uuid: user_uuid, email: email))
      |> live("/admin/publishing/#{ctx.slug}/#{ctx.uuid}/edit?lang=en-US&v=1")

    _ = render(view)
    view
  end

  defp assigns_of(view), do: :sys.get_state(view.pid).socket.assigns

  defp op(at, revision, seq),
    do:
      {:leaf_operation,
       %{
         editor_id: "content-editor",
         at: at,
         remove: 0,
         insert: "a",
         rendered: %{at: at, remove: 0, insert: "a"},
         revision: revision,
         seq: seq,
         base_length: nil,
         debug: nil
       }}

  defp wait_revision(view, target, deadline) do
    cond do
      assigns_of(view).leaf_collab.revision >= target ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("revision #{target} not reached")

      true ->
        Process.sleep(2)
        wait_revision(view, target, deadline)
    end
  end

  defp drain(acc) do
    receive do
      msg -> drain([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "per-keystroke cost, two editors", ctx do
    ann = open(ctx, @ann, "ann-live@example.com")
    ben = open(ctx, @ben, "ben-live@example.com")
    # The editor may resolve the requested dialect to a base language.
    # Measure the room the two editors actually joined.
    doc = assigns_of(ann).collab_doc
    assert is_binary(doc) and assigns_of(ben).collab_doc == doc
    room_pid = Collab.whereis(doc)
    assert is_pid(room_pid)
    _ = drain([])

    n = String.to_integer(System.get_env("BENCH_OPS", "200"))
    %{revision: r0} = assigns_of(ann).leaf_collab

    pids = [ann.pid, ben.pid, room_pid]
    profile? = System.get_env("BENCH_PROFILE") in ["1", "peer", "typist"]

    pids =
      case System.get_env("BENCH_PROFILE") do
        "peer" -> [ben.pid]
        "typist" -> [ann.pid]
        _ -> pids
      end

    if profile?, do: start_profile(pids)
    tracer = unless profile?, do: start_send_meter([ann.pid, ben.pid])
    {red_ann0, red_ben0} = {reductions(ann.pid), reductions(ben.pid)}
    t0 = System.monotonic_time(:microsecond)

    # Burst: everything queued at once, so the time to drain is the cost.
    for i <- 1..n, do: send(ann.pid, op(10 + i - 1, r0, i))

    wait_revision(ann, r0 + n, System.monotonic_time(:millisecond) + 120_000)
    t_ann = System.monotonic_time(:microsecond) - t0
    wait_revision(ben, r0 + n, System.monotonic_time(:millisecond) + 120_000)
    _ = render(ben)
    t_ben = System.monotonic_time(:microsecond) - t0
    counts = if profile?, do: stop_profile(pids), else: []
    sent = if tracer, do: stop_send_meter(tracer, [ann.pid, ben.pid]), else: %{}
    msgs = drain([])

    pushes =
      msgs
      |> Enum.flat_map(fn
        {_ref, {:push_event, event, payload}} -> [{event, byte_size(Jason.encode!(payload))}]
        _ -> []
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {e, sizes} -> {e, {length(sizes), Enum.sum(sizes)}} end)

    IO.puts("""

    === collab bench: #{n} ops, body #{byte_size(ctx.body)} bytes ===
    typist LV drained:  #{div(t_ann, 1000)} ms  (#{Float.round(t_ann / n / 1000, 2)} ms/op)
    peer LV drained:    #{div(t_ben, 1000)} ms  (#{Float.round(t_ben / n / 1000, 2)} ms/op)
    reductions/op typist #{div(reductions(ann.pid) - red_ann0, n)}, peer #{div(reductions(ben.pid) - red_ben0, n)}
    room alive: #{Process.alive?(room_pid)}
    push_events seen by test clients (count, bytes): #{inspect(pushes)}
    test-proc msgs: #{length(msgs)}
    bytes sent by LV processes to the client, per op: typist #{div(Map.get(sent, ann.pid, 0), n)}, peer #{div(Map.get(sent, ben.pid, 0), n)}
    """)

    if profile?, do: print_counts(counts)
  end

  for rate <- [10, 20, 40] do
    test "paced typing at #{rate}/s: lag behind the last keystroke", ctx do
      paced(ctx, unquote(rate))
    end
  end

  defp paced(ctx, rate) do
    ann = open(ctx, @ann, "ann-live@example.com")
    ben = open(ctx, @ben, "ben-live@example.com")
    _ = drain([])
    n = rate * 5
    %{revision: r0} = assigns_of(ann).leaf_collab
    t0 = System.monotonic_time(:millisecond)

    for i <- 1..n do
      due = t0 + div((i - 1) * 1000, rate)
      wait = due - System.monotonic_time(:millisecond)
      if wait > 0, do: Process.sleep(wait)
      send(ann.pid, op(10 + i - 1, r0, i))
    end

    t_last = System.monotonic_time(:millisecond)
    {:message_queue_len, q_ann} = Process.info(ann.pid, :message_queue_len)
    {:message_queue_len, q_ben} = Process.info(ben.pid, :message_queue_len)
    wait_revision(ben, r0 + n, System.monotonic_time(:millisecond) + 120_000)
    lag = System.monotonic_time(:millisecond) - t_last
    _ = drain([])

    IO.puts(
      "paced #{rate}/s x #{n}: peer caught up #{lag} ms after the last keystroke " <>
        "(queues at that moment: typist #{q_ann}, peer #{q_ben})"
    )
  end

  defp reductions(pid), do: pid |> Process.info(:reductions) |> elem(1)

  # What each LiveView process sends to its client (the LiveViewTest proxy
  # stands in for the socket): the rendered diffs and pushed events.
  defp start_send_meter(pids) do
    parent = self()

    tracer =
      spawn(fn ->
        receive do
          :go -> send_meter_loop(%{}, parent)
        end
      end)

    for pid <- pids, do: :erlang.trace(pid, true, [:send, {:tracer, tracer}])
    send(tracer, :go)
    tracer
  end

  defp send_meter_loop(acc, parent) do
    receive do
      {:trace, from, :send, msg, _to} ->
        bytes =
          case msg do
            %Phoenix.Socket.Message{} -> :erlang.external_size(msg)
            {_, %Phoenix.Socket.Message{}} -> :erlang.external_size(msg)
            _ -> 0
          end

        send_meter_loop(Map.update(acc, from, bytes, &(&1 + bytes)), parent)

      {:report, to} ->
        send(to, {:send_meter, acc})
    end
  end

  defp stop_send_meter(tracer, pids) do
    for pid <- pids, Process.alive?(pid), do: :erlang.trace(pid, false, [:send])
    Process.sleep(50)
    send(tracer, {:report, self()})

    receive do
      {:send_meter, acc} -> acc
    after
      5_000 -> %{}
    end
  end

  # Per-function call counts and own time in the three processes, the way
  # eprof measures (call_time breakpoints + call trace flag on the pids).
  defp start_profile(pids) do
    :erlang.trace_pattern({:_, :_, :_}, true, [:call_time])
    :erlang.trace_pattern(:on_load, true, [:call_time])
    for pid <- pids, do: :erlang.trace(pid, true, [:call])
  end

  defp stop_profile(pids) do
    for pid <- pids, Process.alive?(pid), do: :erlang.trace(pid, false, [:call])

    result =
      for {mod, _} <- :code.all_loaded(),
          {fun, arity} <- safe_functions(mod),
          {:call_time, [_ | _] = per_pid} <- [:erlang.trace_info({mod, fun, arity}, :call_time)] do
        {count, us} =
          Enum.reduce(per_pid, {0, 0}, fn {_pid, c, s, u}, {ac, au} ->
            {ac + c, au + s * 1_000_000 + u}
          end)

        {{mod, fun, arity}, count, us}
      end

    :erlang.trace_pattern({:_, :_, :_}, false, [:call_time])
    :erlang.trace_pattern(:on_load, false, [:call_time])
    result
  end

  defp safe_functions(mod) do
    mod.module_info(:functions)
  rescue
    _ -> []
  end

  defp print_counts(rows) do
    total = rows |> Enum.map(&elem(&1, 2)) |> Enum.sum()
    IO.puts("profiled own time total: #{div(total, 1000)} ms")

    rows
    |> Enum.group_by(fn {{mod, _, _}, _, _} -> mod end, fn {_, _, us} -> us end)
    |> Enum.map(fn {mod, list} -> {mod, Enum.sum(list)} end)
    |> Enum.sort_by(&(-elem(&1, 1)))
    |> Enum.take(25)
    |> Enum.each(fn {mod, us} -> IO.puts("  #{div(us, 1000)} ms  #{inspect(mod)}") end)

    IO.puts("top functions:")

    rows
    |> Enum.sort_by(&(-elem(&1, 2)))
    |> Enum.take(30)
    |> Enum.each(fn {{m, f, a}, c, us} ->
      IO.puts("  #{div(us, 1000)} ms  #{c}x  #{inspect(m)}.#{f}/#{a}")
    end)

    IO.puts("app functions by calls:")

    rows
    |> Enum.filter(fn {{m, _, _}, _, _} ->
      String.starts_with?(inspect(m), ["Leaf", "PhoenixKit", "PhoenixKitWeb"])
    end)
    |> Enum.sort_by(&(-elem(&1, 2)))
    |> Enum.take(45)
    |> Enum.each(fn {{m, f, a}, c, us} ->
      IO.puts("  #{div(us, 1000)} ms  #{c}x  #{inspect(m)}.#{f}/#{a}")
    end)

    interesting = [Leaf, Leaf.Markdown, MDEx, PhoenixKit.Modules.Publishing.Renderer]

    rows
    |> Enum.filter(fn {{m, f, _}, _, _} ->
      m in interesting and f in [:update, :render, :markdown_to_html, :to_html, :component_tags]
    end)
    |> Enum.each(fn {{m, f, a}, c, us} ->
      IO.puts("  calls: #{inspect(m)}.#{f}/#{a} #{c}x #{div(us, 1000)} ms")
    end)
  end
end
