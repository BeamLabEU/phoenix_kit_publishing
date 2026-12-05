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
  """

  @marker "\u{E012}\u{E013}"
  @token_prefix "PKEMPTYLINESTAG"
  @token_suffix "PKEMPTYLINESEND"

  @doc "What stands in an empty line's paragraph between `mark/2` and the html."
  @spec marker() :: String.t()
  def marker, do: @marker

  @doc """
  The markdown with each empty line given a paragraph holding `marker/0`.

  Options: `protect:` — tag names whose elements are opaque (default none).
  """
  @spec mark(String.t(), keyword()) :: String.t()
  def mark(markdown, opts \\ []) when is_binary(markdown) do
    if String.contains?(markdown, "\n\n\n") do
      {protected, store} = protect(markdown, Keyword.get(opts, :protect, []))

      protected
      |> String.split("\n")
      |> mark_lines([], nil, :start)
      |> Enum.reverse()
      |> Enum.join("\n")
      |> restore(store)
    else
      markdown
    end
  end

  @doc """
  The html with each marked paragraph emptied: `<p><br></p>`, as the editor
  draws an empty line. A marker left anywhere else is removed.
  """
  @spec show(String.t()) :: String.t()
  def show(html) when is_binary(html) do
    if String.contains?(html, @marker) do
      html
      |> String.replace("<p>" <> @marker <> "</p>", "<p><br></p>")
      |> String.replace(@marker, "")
    else
      html
    end
  end

  @doc """
  How many empty lines the markdown holds, by Leaf's rules (see the moduledoc).
  """
  @spec count(String.t(), keyword()) :: non_neg_integer()
  def count(markdown, opts \\ []) when is_binary(markdown) do
    markdown
    |> mark(opts)
    |> String.split("\n")
    |> Enum.count(&(&1 == @marker))
  end

  @placeholder "&nbsp;"
  @placeholder_line_re ~r/^[ \t]*(?:&nbsp;|&#160;|&#xa0;|\x{00A0})[ \t]*$/imu

  @doc """
  The markdown with each empty line written as an `&nbsp;` paragraph, for a
  reader that would lose a run of blank lines: an AI translation reads and
  writes markdown, and a model keeps a paragraph where it squeezes blank
  lines. `from_placeholders/1` turns them back.
  """
  @spec to_placeholders(String.t()) :: String.t()
  def to_placeholders(markdown) when is_binary(markdown) do
    if String.contains?(markdown, "\n\n\n"),
      do: markdown |> mark() |> String.replace(@marker, @placeholder),
      else: markdown
  end

  @doc """
  The empty lines `to_placeholders/1` wrote as `&nbsp;` paragraphs (or a
  model's `&#160;` / U+00A0 for them) turned back into Leaf's newlines, however
  the blank lines around them came back. Inside a fenced code block nothing
  changes; placeholders above the first line are dropped, as Leaf does.
  """
  @spec from_placeholders(String.t()) :: String.t()
  def from_placeholders(markdown) when is_binary(markdown) do
    if Regex.match?(@placeholder_line_re, markdown) do
      markdown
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

  # Before the blank test: `String.trim/1` takes U+00A0 for whitespace.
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
  defp mark_lines([], acc, _fence, run), do: flush_blank(acc, run, nil, :end)

  defp mark_lines([line | rest], acc, fence, run) do
    blank? = String.trim(line) == ""

    cond do
      fence != nil ->
        mark_lines(rest, [line | acc], if(closes_fence?(line, fence), do: nil, else: fence), 0)

      blank? and run == :start ->
        mark_lines(rest, [line | acc], fence, :start)

      blank? ->
        mark_lines(rest, acc, fence, run + 1)

      true ->
        acc = flush_blank(acc, run, line, :between)
        mark_lines(rest, [line | acc], opens_fence(line), 0)
    end
  end

  defp flush_blank(acc, :start, _next, _where), do: acc
  defp flush_blank(acc, 0, _next, _where), do: acc

  # Between two lines, `n` blank lines: one separates them, the rest are
  # empty lines. Below the last line the split leaves `n` entries for `n`
  # newlines, the first two of which only end the last block.
  defp flush_blank(acc, n, next, where) do
    empties = if where == :between, do: n - 1, else: n - 2
    plain = fn -> Enum.reduce(1..n//1, acc, fn _, a -> ["" | a] end) end

    cond do
      empties < 1 -> plain.()
      where == :between and code_line?(hd(acc)) and code_line?(next) -> plain.()
      true -> Enum.reduce(1..empties//1, ["" | acc], fn _, a -> ["", @marker | a] end)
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
    code_ranges =
      ~r/```.*?```|`[^`\n]*`/s
      |> Regex.scan(markdown, return: :index)
      |> Enum.map(&hd/1)

    ranges =
      tags
      |> Enum.flat_map(fn tag ->
        t = Regex.escape(to_string(tag))
        re = Regex.compile!("<#{t}\\b#{@tag_attrs}/>|<#{t}\\b#{@tag_attrs}>.*?</#{t}>", "is")

        re
        |> Regex.scan(markdown, return: :index)
        |> Enum.map(fn [range | _] -> balance_range(markdown, t, range) end)
      end)
      |> Enum.reject(fn {start, _len} ->
        Enum.any?(code_ranges, fn {cs, cl} -> start >= cs and start < cs + cl end)
      end)
      |> Enum.sort_by(fn {start, len} -> {start, -len} end)
      |> outermost()

    ranges
    |> Enum.reverse()
    |> Enum.with_index()
    |> Enum.reduce({markdown, %{}}, fn {{start, len}, i}, {md, store} ->
      token = @token_prefix <> Integer.to_string(i) <> @token_suffix
      raw = binary_part(md, start, len)
      rest = binary_part(md, start + len, byte_size(md) - start - len)
      {binary_part(md, 0, start) <> token <> rest, Map.put(store, token, raw)}
    end)
  end

  defp restore(markdown, store) when map_size(store) == 0, do: markdown

  defp restore(markdown, store),
    do: Enum.reduce(store, markdown, fn {token, raw}, md -> String.replace(md, token, raw) end)

  # A tag inside a tag of the same name: the lazy match ends at the inner
  # close; walk opens and closes until the depth is back to zero.
  defp balance_range(markdown, t, {start, len} = range) do
    re = Regex.compile!("<#{t}\\b|</#{t}\\s*>", "i")
    rest = binary_part(markdown, start, byte_size(markdown) - start)

    re
    |> Regex.scan(rest, return: :index)
    |> Enum.map(&hd/1)
    |> Enum.reduce_while(0, fn {at, l}, depth ->
      depth = if binary_part(rest, at, 2) == "</", do: depth - 1, else: depth + 1
      if depth == 0, do: {:halt, {:done, at + l}}, else: {:cont, depth}
    end)
    |> case do
      {:done, stop} when stop > len -> {start, stop}
      _ -> range
    end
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
