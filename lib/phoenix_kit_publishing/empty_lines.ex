defmodule PhoenixKit.Modules.Publishing.EmptyLines do
  @moduledoc """
  Empty lines of a stored body, the way Leaf (0.14+) writes and draws them.

  A line the writer leaves empty with Enter is stored as one more newline than
  the blank line that separates two blocks anyway: `"A\\n\\n\\nB"` is `A`, one
  empty line, `B`; `"A\\n\\n\\n\\nB"` two; `"A\\n\\n\\n"` one below the last
  line. Markdown reads any number of blank lines as one, so the public page
  would show no gap where the editor does. `mark/2` gives each such line a
  paragraph of its own holding `marker/0`, which the renderer turns into an
  empty paragraph (`<p><br></p>`, as the editor draws it).

  The rules are Leaf's (`Leaf.Markdown.to_html/2`), kept line for line:

    * nothing is marked in a body without three newlines in a row; where
      there are, a line holding only whitespace is blank too;
    * between two lines, `n` blank lines are `n - 1` empty lines; below the
      last line, `n` trailing newlines are `n - 2`;
    * blank lines above the first line of the document are not kept;
    * blank lines inside a fenced code block are the code's own, and so are
      those between two lines of an indented code block;
    * a preserved tag (`protect:` — the PHK components, which the editor
      hands Leaf as `preserve_tags`) is one opaque line: blank lines inside
      a `<Gallery>…</Gallery>` are its own.

  `PhoenixKitPublishing.EmptyLinesTest` checks the result against Leaf's
  own rendering.

  Beyond Leaf: an escaped tag (`\\<Gallery>`) and a tag inside a tilde
  fence are text, not a preserved tag; and nothing the author writes can
  pass for a marker or a preserved tag's token, which carry a nonce made
  for each call (`new_marker/0`).
  """

  @marker_open "\u{E012}"
  @marker_close "\u{E013}"
  @token_prefix "PKEMPTYLINESTAG"
  @token_suffix "PKEMPTYLINESEND"

  @doc """
  A fresh marker for `mark/2` and `show/2`: two private-use characters around
  a random nonce, so text of the author's never equals it.
  """
  @spec new_marker() :: String.t()
  def new_marker, do: @marker_open <> nonce() <> @marker_close

  defp nonce, do: 8 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  @doc """
  The markdown with each empty line given a paragraph holding the marker.

  Options: `protect:` — tag names whose elements are opaque (default none);
  `marker:` — the marker to write (default a fresh `new_marker/0`; pass one
  to find the paragraphs again with `show/2`).
  """
  @spec mark(String.t(), keyword()) :: String.t()
  def mark(markdown, opts \\ []) when is_binary(markdown) do
    if String.contains?(markdown, "\n\n\n") do
      marker = Keyword.get_lazy(opts, :marker, &new_marker/0)
      {protected, store} = protect(markdown, Keyword.get(opts, :protect, []))

      protected
      |> String.split("\n")
      |> mark_lines([], nil, :start, marker)
      |> Enum.reverse()
      |> Enum.join("\n")
      |> restore(store)
    else
      markdown
    end
  end

  @doc """
  The html with each paragraph holding `marker` (as `mark/2` wrote it)
  emptied: `<p><br></p>`, as the editor draws an empty line; the paragraph's
  attributes are kept. A marker left anywhere else is removed.
  """
  @spec show(String.t(), String.t()) :: String.t()
  def show(html, marker) when is_binary(html) and is_binary(marker) do
    if String.contains?(html, marker) do
      re = Regex.compile!("(<p\\b[^>]*>)" <> Regex.escape(marker) <> "</p>")

      re
      |> Regex.replace(html, "\\1<br></p>")
      |> String.replace(marker, "")
    else
      html
    end
  end

  @doc """
  How many empty lines the markdown holds, by Leaf's rules (see the moduledoc).
  """
  @spec count(String.t(), keyword()) :: non_neg_integer()
  def count(markdown, opts \\ []) when is_binary(markdown) do
    marker = new_marker()

    markdown
    |> mark(Keyword.put(opts, :marker, marker))
    |> String.split("\n")
    |> Enum.count(&(&1 == marker))
  end

  # The placeholder an empty line travels as through a translation: html, so
  # a model keeps it ("keep HTML tags unchanged"), and of a shape a body does
  # not hold itself — an `&nbsp;` paragraph of the author's (the old editor's
  # spacer) or an `&nbsp;` in indented code is text and travels as it is.
  # Left in a body by mistake it renders as a line break.
  @placeholder "<br data-pk-empty-line>"
  @placeholder_line_re ~r/^ {0,3}<br\s+data-pk-empty-line\s*\/?>[ \t]*\r?$/im

  @doc "The line an empty line travels as through `to_placeholders/2`."
  @spec placeholder() :: String.t()
  def placeholder, do: @placeholder

  @doc """
  The markdown with each empty line written as a `placeholder/0` paragraph,
  for a reader that would lose a run of blank lines: an AI translation reads
  and writes markdown, and a model keeps a paragraph where it squeezes blank
  lines. `from_placeholders/1` turns them back.

  Options: `protect:` as for `mark/2` (a component's body travels as it is).
  """
  @spec to_placeholders(String.t(), keyword()) :: String.t()
  def to_placeholders(markdown, opts \\ []) when is_binary(markdown) do
    if String.contains?(markdown, "\n\n\n") do
      marker = new_marker()

      markdown
      |> mark(Keyword.put(opts, :marker, marker))
      |> String.replace(marker, @placeholder)
    else
      markdown
    end
  end

  @doc """
  The empty lines `to_placeholders/2` wrote as placeholder paragraphs turned
  back into Leaf's newlines, however the blank lines around them came back.
  Where there are placeholders, line ends come back as `\\n` (a model may
  answer with CRLF). Inside a
  fenced code block nothing changes; placeholders above the first line are
  dropped, as Leaf does.
  """
  @spec from_placeholders(String.t()) :: String.t()
  def from_placeholders(markdown) when is_binary(markdown) do
    if Regex.match?(@placeholder_line_re, markdown) do
      markdown
      |> String.replace("\r\n", "\n")
      |> String.split("\n")
      |> unplace([], nil, nil)
      |> Enum.reverse()
      |> Enum.join("\n")
    else
      markdown
    end
  end

  defp placeholder?(line), do: Regex.match?(@placeholder_line_re, line)

  # run: nil before any text, else {blank lines, placeholders} waiting.
  defp unplace([], acc, _fence, nil), do: acc

  defp unplace([], acc, _fence, {blanks, 0}), do: List.duplicate("", blanks) ++ acc
  defp unplace([], acc, _fence, {_blanks, k}), do: List.duplicate("", k + 2) ++ acc

  defp unplace([line | rest], acc, fence, run) when fence != nil do
    unplace(rest, [line | acc], if(closes_fence?(line, fence), do: nil, else: fence), run)
  end

  defp unplace([line | rest], acc, nil, run) do
    case {line_kind(line), run} do
      # Above the first line of text: not kept.
      {kind, nil} when kind != :text -> unplace(rest, acc, nil, nil)
      {:placeholder, {blanks, k}} -> unplace(rest, acc, nil, {blanks, k + 1})
      {:blank, {blanks, k}} -> unplace(rest, acc, nil, {blanks + 1, k})
      {:text, run} -> unplace(rest, [line | place_run(acc, run)], opens_fence(line), {0, 0})
    end
  end

  defp line_kind(line) do
    cond do
      placeholder?(line) -> :placeholder
      String.trim(line) == "" -> :blank
      true -> :text
    end
  end

  # Between two lines: the blank lines as they were, or with placeholders,
  # one separating blank line and one more per placeholder.
  defp place_run(acc, nil), do: acc
  defp place_run(acc, {blanks, 0}), do: List.duplicate("", blanks) ++ acc
  defp place_run(acc, {_blanks, k}), do: List.duplicate("", k + 1) ++ acc

  # acc: lines so far (reversed); fence: the open fence's marker or nil;
  # run: the blank lines waiting to be placed, or :start before any text.
  defp mark_lines([], acc, _fence, run, marker), do: flush_blank(acc, run, nil, :end, marker)

  defp mark_lines([line | rest], acc, fence, run, marker) do
    blank? = String.trim(line) == ""

    cond do
      fence != nil ->
        fence = if closes_fence?(line, fence), do: nil, else: fence
        mark_lines(rest, [line | acc], fence, 0, marker)

      blank? and run == :start ->
        mark_lines(rest, [line | acc], fence, :start, marker)

      blank? ->
        mark_lines(rest, acc, fence, run + 1, marker)

      true ->
        acc = flush_blank(acc, run, line, :between, marker)
        mark_lines(rest, [line | acc], opens_fence(line), 0, marker)
    end
  end

  defp flush_blank(acc, :start, _next, _where, _marker), do: acc
  defp flush_blank(acc, 0, _next, _where, _marker), do: acc

  # Between two lines, `n` blank lines: one separates them, the rest are
  # empty lines. Below the last line the split leaves `n` entries for `n`
  # newlines, the first two of which only end the last block.
  defp flush_blank(acc, n, next, where, marker) do
    empties = if where == :between, do: n - 1, else: n - 2
    plain = fn -> Enum.reduce(1..n//1, acc, fn _, a -> ["" | a] end) end

    cond do
      empties < 1 -> plain.()
      where == :between and code_line?(hd(acc)) and code_line?(next) -> plain.()
      true -> Enum.reduce(1..empties//1, ["" | acc], fn _, a -> ["", marker | a] end)
    end
  end

  defp code_line?(nil), do: false
  defp code_line?(line), do: String.starts_with?(line, ["    ", "\t"])

  defp opens_fence(line) do
    case Regex.run(~r/^ {0,3}(`{3,}|~{3,})/, line) do
      [_, marker] -> marker
      _ -> nil
    end
  end

  defp closes_fence?(line, marker) do
    case Regex.run(~r/^ {0,3}(`{3,}|~{3,})\s*$/, line) do
      [_, closer] ->
        String.first(closer) == String.first(marker) and
          String.length(closer) >= String.length(marker)

      _ ->
        false
    end
  end

  # Each preserved tag (outside code) becomes one token, as Leaf's editor
  # extracts them before it marks empty lines: whatever blank lines a tag's
  # body holds are its own.
  @tag_attrs ~S{(?:\s+(?:[^>"']|"[^"]*"|'[^']*')*?)?\s*}

  defp protect(markdown, []), do: {markdown, %{}}

  defp protect(markdown, tags) do
    # Leaf's code ranges, plus each fenced block found line by line: a tag
    # inside a `~~~` fence is a sample too (Leaf's range is backticks only).
    code_ranges =
      ~r/```.*?```|`[^`\n]*`/s
      |> Regex.scan(markdown, return: :index)
      |> Enum.map(&hd/1)
      |> Kernel.++(fence_ranges(markdown))

    ranges =
      tags
      |> Enum.flat_map(fn tag ->
        t = Regex.escape(to_string(tag))
        tag_ranges(markdown, t)
      end)
      |> Enum.reject(fn {start, _len} ->
        Enum.any?(code_ranges, fn {cs, cl} -> start >= cs and start < cs + cl end)
      end)
      |> Enum.sort_by(fn {start, len} -> {start, -len} end)
      |> outermost()

    # The nonce keeps a token unlike any text of the author's, which
    # `restore/2` would otherwise replace with a component's source.
    nonce = nonce()

    # One walk over the body: a replacement per range copied all of it each time.
    {pieces, store, at} =
      ranges
      |> Enum.with_index()
      |> Enum.reduce({[], %{}, 0}, fn {{start, len}, i}, {pieces, store, at} ->
        token = @token_prefix <> nonce <> "x" <> Integer.to_string(i) <> @token_suffix
        before = binary_part(markdown, at, start - at)

        {[pieces, before, token], Map.put(store, token, binary_part(markdown, start, len)),
         start + len}
      end)

    rest = binary_part(markdown, at, byte_size(markdown) - at)
    {IO.iodata_to_binary([pieces, rest]), store}
  end

  defp restore(markdown, store) when map_size(store) == 0, do: markdown

  defp restore(markdown, store),
    do: String.replace(markdown, Map.keys(store), &Map.fetch!(store, &1))

  # Every unescaped `<Tag …/>` and every `<Tag …>` with the close that
  # balances it (a tag inside a tag of the same name nests), found in one
  # pass over the tag's opens and closes. An open no unescaped close
  # balances runs to the first close after it, escaped or not (as a lazy
  # `<Tag>.*?</Tag>` would); one with no close at all is no range. A lazy
  # match per candidate rescanned the rest of the text for every open
  # without a close: quadratic on a body of thousands of them.
  defp tag_ranges(markdown, t) do
    tokens =
      "<#{t}\\b#{@tag_attrs}(/?)>|</#{t}\\s*>"
      |> Regex.compile!("is")
      |> Regex.scan(markdown, return: :index)
      |> Enum.map(fn
        [{at, len}, {_, 1}] -> {:self, at, len, escaped?(markdown, at)}
        [{at, len}, _] -> {:open, at, len, escaped?(markdown, at)}
        [{at, len}] -> {:close, at, len, escaped?(markdown, at)}
      end)

    {ranges, unmatched} = pair_tokens(tokens)
    ranges ++ run_to_next_close(unmatched, tokens)
  end

  defp pair_tokens(tokens) do
    {ranges, stack} =
      Enum.reduce(tokens, {[], []}, fn
        {_kind, _at, _len, true}, acc ->
          acc

        # Its own range, and, as in Leaf, an open when same-name tags
        # are balanced: it takes a close, which then closes nothing.
        {:self, at, len, false}, {ranges, stack} ->
          {[{at, len} | ranges], [:self | stack]}

        {:open, at, _len, false}, {ranges, stack} ->
          {ranges, [at | stack]}

        {:close, _at, _len, false}, {ranges, [:self | stack]} ->
          {ranges, stack}

        {:close, at, len, false}, {ranges, [open | stack]} ->
          {[{open, at + len - open} | ranges], stack}

        {:close, _at, _len, false}, acc ->
          acc
      end)

    {ranges, Enum.reject(stack, &(&1 == :self))}
  end

  defp run_to_next_close([], _tokens), do: []

  defp run_to_next_close(opens, tokens) do
    closes = for {:close, at, len, _} <- tokens, do: {at, at + len}
    opens |> Enum.sort() |> next_close(closes, [])
  end

  defp next_close([], _closes, acc), do: acc
  defp next_close(_opens, [], acc), do: acc

  defp next_close([open | rest] = opens, [{at, stop} | more] = closes, acc) do
    if at > open,
      do: next_close(rest, closes, [{open, stop - open} | acc]),
      else: next_close(opens, more, acc)
  end

  # A `<` after an odd number of backslashes is escaped text. Counted
  # backwards from `at` only: rescanning the whole prefix per candidate made
  # a body of thousands of escaped tags quadratic.
  defp escaped?(markdown, at), do: rem(backslashes_before(markdown, at, 0), 2) == 1

  defp backslashes_before(markdown, at, count) when at > 0 do
    case :binary.at(markdown, at - 1) do
      ?\\ -> backslashes_before(markdown, at - 1, count + 1)
      _ -> count
    end
  end

  defp backslashes_before(_markdown, _at, count), do: count

  # The fenced code blocks, as {start, length} byte ranges: from the opening
  # fence line to the closing one (or the end of the text).
  defp fence_ranges(markdown) do
    markdown
    |> String.split("\n")
    |> Enum.reduce({[], 0, nil}, &fence_line/2)
    |> then(fn
      {ranges, _at, nil} -> ranges
      {ranges, _at, {start, _}} -> [{start, byte_size(markdown) - start} | ranges]
    end)
  end

  # open: nil outside a fence, else {its start, its marker}.
  defp fence_line(line, {ranges, at, nil}) do
    next = at + byte_size(line) + 1

    case opens_fence(line) do
      nil -> {ranges, next, nil}
      marker -> {ranges, next, {at, marker}}
    end
  end

  defp fence_line(line, {ranges, at, {start, marker} = open}) do
    next = at + byte_size(line) + 1

    if closes_fence?(line, marker),
      do: {[{start, next - 1 - start} | ranges], next, nil},
      else: {ranges, next, open}
  end

  # Drop ranges inside an earlier one (sorted by start, longest first).
  defp outermost(ranges) do
    ranges
    |> Enum.reduce({[], -1}, fn {start, len}, {kept, reach} ->
      if start < reach, do: {kept, reach}, else: {[{start, len} | kept], start + len}
    end)
    |> elem(0)
    |> Enum.reverse()
  end
end
