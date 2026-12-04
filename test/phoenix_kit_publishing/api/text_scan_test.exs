defmodule PhoenixKit.Modules.Publishing.API.TextScanTest do
  use ExUnit.Case, async: true

  alias PhoenixKit.Modules.Publishing.API.TextScan

  defp kinds(text),
    do: text |> TextScan.scan() |> Map.fetch!("findings") |> Enum.map(& &1["kind"])

  @dangerous [
    # html
    {"html", "a <script>alert(1)</script>"},
    {"html", "<SCRIPT >x"},
    {"html", ~s|<img src=x onerror=alert(1)>|},
    {"html", ~s(<a href="x">y</a>)},
    {"html", "text </div>"},
    {"html", "<!-- c -->"},
    {"html", "<!DOCTYPE html>"},
    {"html", "<?php echo 1 ?>"},
    {"html", ~s(<CTA action="x">)},
    {"html", ~s(<Image src="x"/>)},
    {"html", ~s(<Note note="x">)},
    {"html", "<Showcase"},
    {"html", "<https://h>"},
    {"html", "<javascript:alert(1)>"},
    {"html", "#<script>"},
    {"html", "```\n<script>x</script>\n```"},
    {"html", "````\n<b>\n````"},
    {"html", "    <b>indented code"},
    {"html", "inline `<b>` code"},
    {"html", "\\<b>"},
    {"html", "ends with <a"},
    {"html", ~s(# Decor<span class="text-primary">3D</span>print)},
    # post_link
    {"post_link", "[[post:00000000-0000-0000-0000-000000000000]]"},
    {"post_link", "[[POST:00000000-0000-0000-0000-000000000000|alias]]"},
    {"post_link", "prose [[post:x]] more"},
    {"post_link", "```\n[[post:x]]\n```"},
    # the renderer reads these as the token: backslash escapes and entities are decoded
    # before `resolve_post_links/2` sees the HTML
    {"post_link", "\\[\\[post:00000000-0000-0000-0000-000000000000|x\\]\\]"},
    {"post_link", "&#91;&#91;post:00000000-0000-0000-0000-000000000000|x]]"},
    {"post_link", "&#x5B;&#X5b;post:00000000-0000-0000-0000-000000000000]]"},
    {"post_link", "&lbrack;&lsqb;post:00000000-0000-0000-0000-000000000000]]"},
    {"post_link", "[[&#112;ost&colon;00000000-0000-0000-0000-000000000000]]"},
    {"post_link", "[\\[post\\:00000000-0000-0000-0000-000000000000]]"},
    # scheme
    {"scheme", "javascript:alert(1)"},
    {"scheme", "JavaScript:alert(1)"},
    {"scheme", "Java Script:alert(1)"},
    {"scheme", "java\tscript:alert(1)"},
    {"scheme", "java\nscript:alert(1)"},
    {"scheme", "java\u00A0script:alert(1)"},
    {"scheme", "java\u200Bscript:alert(1)"},
    {"scheme", "vbscript:x"},
    {"scheme", "data:text/html,x"},
    {"scheme", "DATA:x"},
    {"scheme", "see javascript: docs"},
    {"scheme", "metadata: pinned false positive"},
    # link_scheme
    {"link_scheme", "[x](ftp://h)"},
    {"link_scheme", "[x](sms:1)"},
    {"link_scheme", "[x](ssh://h)"},
    {"link_scheme", "![x](data:image/png;base64,AAAA)"},
    {"link_scheme", "[x][r]\n\n[r]: ftp://h"},
    {"link_scheme", "[x]( ftp://h)"},
    {"link_scheme", "[x](&#106;avascript:alert(1))"},
    {"link_scheme", "[x](&#x6A;avascript:alert(1))"},
    {"link_scheme", "[x](java&Tab;script:alert(1))"},
    {"link_scheme", "[x](javascript&colon;alert(1))"},
    {"link_scheme", "[x](jav\\ascript:alert(1))"},
    {"link_scheme", "[r]: &#106;avascript:alert(1)"},
    {"link_scheme", "[x](//evil.example/x)"},
    {"link_scheme", "[x]( //evil.example/x)"},
    {"link_scheme", "[x](<//evil.example/x>)"},
    {"link_scheme", "[r]: //evil.example/x"},
    {"link_scheme", "![x](//evil.example/i.png)"},
    {"link_scheme", "[x](a\u0001b)"},
    {"link_scheme", "[x](a\u007Fb)"},
    {"link_scheme", "[x](a\\b)"},
    # autolink_scheme: the renderer autolinks a bare scheme://... of any scheme
    {"autolink_scheme", "ftp://evil.example/x"},
    {"autolink_scheme", "FTP://evil.example/x"},
    {"autolink_scheme", "file:///etc/passwd"},
    {"autolink_scheme", "intent://scan/#Intent;scheme=zxing;end"},
    {"autolink_scheme", "irc://x"},
    {"autolink_scheme", "ssh://x"},
    {"autolink_scheme", "git://x"},
    {"autolink_scheme", "chrome://settings"},
    {"autolink_scheme", "svn+ssh://h/p"},
    {"autolink_scheme", "1ftp://x"},
    {"autolink_scheme", "a_ftp://x"},
    {"autolink_scheme", "see (ftp://x) here"},
    {"autolink_scheme", "https://h/redirect?to=ftp://x"},
    {"autolink_scheme", "javascript://x%0aalert(1)"},
    {"autolink_scheme", "xmpp:a@b.c"},
    {"autolink_scheme", "XMPP:a@b.c"},
    {"autolink_scheme", "prose xmpp:a@b.c.d more"},
    # an entity that decodes to a character of the address completes the xmpp: link
    {"autolink_scheme", "xmpp&colon;a@b.c"},
    {"autolink_scheme", "xmpp&#58;a@b.c"},
    {"autolink_scheme", "xmpp&#058;a@b.c"},
    {"autolink_scheme", "xmpp&#0000058;a@b.c"},
    {"autolink_scheme", "xmpp&#x3a;a@b.c"},
    {"autolink_scheme", "xmpp&#x3A;a@b.c"},
    {"autolink_scheme", "xmpp&#x03a;a@b.c"},
    {"autolink_scheme", "&#120;mpp:a@b.c"},
    {"autolink_scheme", "x&#109;pp&colon;a&#64;b.c"},
    # the email autolinker keeps the local-part characters in front of mailto: / xmpp:
    {"autolink_scheme", "x-mailto:a@b.c"},
    {"autolink_scheme", "x.mailto:a@b.c"},
    {"autolink_scheme", "x+mailto:a@b.c"},
    {"autolink_scheme", "x_mailto:a@b.c"},
    {"autolink_scheme", "1mailto:a@b.c"},
    {"autolink_scheme", "X-MAILTO:a@b.c"},
    {"autolink_scheme", "x&#45;mailto:a@b.c"},
    {"autolink_scheme", "x&period;mailto:a@b.c"},
    {"autolink_scheme", "x&plus;mailto:a@b.c"},
    {"autolink_scheme", "x&lowbar;mailto:a@b.c"},
    {"autolink_scheme", "x-mailto&colon;a@b.c"},
    {"autolink_scheme", "&#120;-mailto:a@b.c"},
    {"autolink_scheme", "see x-xmpp:a@b.c.d"},
    # a bare scheme://, even with an entity for its colon, is not left to the renderer
    {"autolink_scheme", "ftp&colon;//x.example"},
    {"autolink_scheme", "ftp&#58;//x.example"},
    {"autolink_scheme", "ftp&colon;&sol;&sol;evil.example"},
    {"autolink_scheme", "javascript&colon;&sol;&sol;%0aalert(1)"},
    {"autolink_scheme", "x&UnderBar;mailto:a@b.c"}
  ]

  @clean [
    "# Heading\n\n- a\n- b\n\n| a | b |\n|---|---|\n| 1 | 2 |",
    "- [ ] task\n- [x] done",
    "> quote\n\n*em* **strong** ~~gone~~",
    "text[^1]\n\n[^1]: note",
    "#hashtag and #another",
    "one = 1, a & b, A > B, 1 < 2, a <= b, <3",
    "&amp; and &lt;script&gt; as text",
    "a bare &#106;avascript: in prose",
    "[x](http://h/p) [x](https://h/p) [x](HTTPS://h)",
    "[x](mailto:a@b.c) [x](tel:+123)",
    "[x](/path) [x](/a//b) [x](#frag) [x](?a=1&b=2) [x](page.html) [x](../up) [x](a/b:c)",
    "![x](/file/uuid/large/ab12)",
    "see http://h/p and HTTPS://h/p and https://h/?next=https://other/x",
    "(https://h/paren) and +http://h/x",
    # not autolinked by the renderer (checked against it), so not flagged
    "Mail us at mailto:a@b.c or (mailto:a@b.c) or <3 mailto:a@b.c",
    "see: mailto:a@b.c, /mailto:a@b.c and =mailto:a@b.c",
    "Tom &amp; Jerry, it&#39;s &copy; 2026&nbsp;&mdash; &#x27;ok&#x27;",
    "x&hyphen;mailto:a@b.c and mailto&amp;colon;a@b.c",
    "xmpp&amp;colon;a@b.c and &amp;#58; and &#58 and &colon",
    "Hours: 9-5. Note: sms:+123 skype:abc tel:+123 foo:bar ftp:/x ://h",
    "[x](https://h/p?a=1&b=2)",
    "[r]: https://h/p",
    # An empty line of the editor: `&nbsp;` on a line of its own.
    "Para one.\n\n&nbsp;\n\n&nbsp;\n\nPara two.",
    ""
  ]

  describe "dangerous?/1 and scan/1" do
    for {kind, text} <- @dangerous do
      test "dangerous #{kind}: #{inspect(text)}" do
        text = unquote(text)
        assert TextScan.dangerous?(text)
        assert unquote(kind) in kinds(text)
        assert %{"dangerous" => true, "count" => count} = TextScan.scan(text)
        assert count >= 1
      end
    end

    for text <- @clean do
      test "clean: #{inspect(text)}" do
        text = unquote(text)
        refute TextScan.dangerous?(text)

        assert %{"dangerous" => false, "count" => 0, "truncated" => false, "findings" => []} =
                 TextScan.scan(text)
      end
    end

    test "a non-binary is dangerous (fail closed)" do
      for term <- [nil, 1, %{}, ["a"], :atom] do
        assert TextScan.dangerous?(term)
        assert [%{"kind" => "not_scanned"}] = TextScan.scan(term)["findings"]
      end
    end

    test "invalid UTF-8 does not crash and fragments stay valid UTF-8 (JSON-safe)" do
      text = "ok " <> <<0xFF, 0xFE>> <> " <b>bad"
      assert %{"findings" => [%{"fragment" => fragment}]} = TextScan.scan(text)
      assert String.valid?(fragment)
      assert {:ok, _} = Jason.encode(TextScan.scan(text))
      refute TextScan.dangerous?(<<0xFF, 0xFE, "plain">>)
    end

    test "a body over 2,097,152 bytes is not scanned and counts as dangerous" do
      text = String.duplicate("a", 2_097_153)
      assert TextScan.dangerous?(text)
      assert [%{"kind" => "not_scanned", "line" => 1}] = TextScan.scan(text)["findings"]
    end
  end

  describe "findings" do
    test "line numbers: first line, last line, after 1,000 lines, after CRLF" do
      assert [%{"line" => 1}] = TextScan.scan("<b>x")["findings"]
      assert [%{"line" => 3}] = TextScan.scan("a\nb\n<b>")["findings"]
      text = String.duplicate("line\n", 1000) <> "<b>"
      assert [%{"line" => 1001}] = TextScan.scan(text)["findings"]
      assert [%{"line" => 3}] = TextScan.scan("a\r\nb\r\n<b>")["findings"]
    end

    test "the line of a scheme match is the line of its first kept character" do
      assert [%{"kind" => "scheme", "line" => 2}] =
               TextScan.scan("a\njava\u200Bscript:x")["findings"]
    end

    test "fragment: from the match to the end of its line, 80 characters, control characters escaped" do
      long = "<b>" <> String.duplicate("x", 200)
      assert [%{"fragment" => fragment}] = TextScan.scan(long)["findings"]
      assert String.length(fragment) == 80
      assert String.starts_with?(fragment, "<b>x")

      assert [%{"fragment" => f}] = TextScan.scan("<b>a\u0001b\nnext line")["findings"]
      assert f == "<b>a\\x01b"
    end

    test "fragment: a line ends at LF, CRLF and a bare CR" do
      for text <- ["<b>x\nnext", "<b>x\r\nnext", "<b>x\rnext"] do
        assert [%{"fragment" => "<b>x"}] = TextScan.scan(text)["findings"]
      end
    end

    test "at most 20 findings, true count, truncated, text order" do
      text = Enum.map_join(1..30, "\n", fn i -> "<b#{i}>" end)
      scan = TextScan.scan(text)
      assert scan["count"] == 30
      assert scan["truncated"] == true
      assert length(scan["findings"]) == 20
      assert Enum.map(scan["findings"], & &1["line"]) == Enum.to_list(1..20)
    end

    test "findings of different rules come back in text order" do
      text = "javascript:x\n<b>\n[[post:1]]"

      assert Enum.map(TextScan.scan(text)["findings"], & &1["kind"]) == [
               "scheme",
               "html",
               "post_link"
             ]
    end
  end

  describe "entity-encoded findings" do
    test "report the line and fragment of the source text, not of the decoded text" do
      text = "first &#58;&#58; line\nsecond &#58; x&#45;mailto:a@b.c tail"

      assert %{"findings" => [finding]} = TextScan.scan(text)

      assert finding == %{
               "kind" => "autolink_scheme",
               "line" => 2,
               "fragment" => "x&#45;mailto:a@b.c tail"
             }
    end

    test "an entity-encoded xmpp: after many entities keeps its original offset" do
      text = String.duplicate("&#58;", 50) <> " xmpp&colon;a@b.c"

      assert %{"findings" => [%{"fragment" => "xmpp&colon;a@b.c"}]} = TextScan.scan(text)
    end

    test "an entity that decodes to a line break does not move the line number" do
      text = "a&#10;b\nxmpp&colon;a@b.c"

      assert %{"findings" => [%{"line" => 2}]} = TextScan.scan(text)
    end
  end

  describe "size and cost" do
    @size 262_144
    defp pad(unit),
      do: unit |> String.duplicate(div(@size, byte_size(unit)) + 1) |> binary_part(0, @size)

    # The best of three runs: a scheduler hiccup or a busy CI box shows up in one run, while a
    # quadratic scan is slow in every one of them. The budget is a few times the measured cost
    # (about 70 ms for the slowest input on an idle machine; async tests of other modules run
    # beside this one), and a quadratic scan of 262,144 bytes takes seconds.
    defp timed(text) do
      1..3
      |> Enum.map(fn _ -> elem(:timer.tc(fn -> TextScan.scan(text) end), 0) end)
      |> Enum.min()
    end

    test "every worst-case 262,144-byte input scans in linear time" do
      inputs = %{
        "all <" => pad("<"),
        "<a repeated" => pad("<a"),
        "[ repeated" => pad("["),
        "]( repeated" => pad("]("),
        "]( then a long run" => "](" <> String.duplicate("a", @size - 2),
        "]: repeated" => pad("]:"),
        "whitespace only" => pad(" "),
        "java then spaces" => "java" <> String.duplicate(" ", @size - 4),
        ": repeated" => pad(":"),
        "& and backslash" => pad("&\\"),
        "one long line" => pad("word "),
        "://  repeated" => pad("://"),
        "a:// repeated" => pad("a://"),
        "scheme chars then ://" => binary_part(pad("a1+.-"), 0, @size - 3) <> "://",
        "scheme chars only" => pad("a1+.-"),
        "xmpp: repeated" => pad("xmpp:"),
        "decimal entities" => pad("&#58;"),
        "padded entities" => "&#" <> String.duplicate("0", @size - 5) <> "58;",
        "hex entities" => pad("&#x3a;"),
        "named entities" => pad("&colon;"),
        "entity and prefix" => pad("x&#45;mailto&colon;"),
        "mailto: repeated" => pad("-mailto:"),
        "ampersands" => pad("&")
      }

      for {name, text} <- inputs do
        assert byte_size(text) == @size, name
        took = timed(text)
        assert took < 500_000, "#{name} took #{took} us"
      end
    end
  end

  test "max_body_bytes is 262,144" do
    assert TextScan.max_body_bytes() == 262_144
  end
end
