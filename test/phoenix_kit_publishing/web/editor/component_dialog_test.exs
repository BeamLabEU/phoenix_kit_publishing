defmodule PhoenixKit.Modules.Publishing.Web.Editor.ComponentDialogTest do
  @moduledoc """
  The component form's pure half: reading a component's source, validating
  and normalising the form, and writing the markup back without losing what
  the form does not know.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias PhoenixKit.Modules.Publishing.Web.Editor.ComponentDialog

  describe "parse/1" do
    test "reads a self-closing tag, attributes in order, either quote" do
      assert ComponentDialog.parse(~s( <Image file_uuid="a" alt='Say "hi"' />\n)) ==
               {:ok, "Image", [{"file_uuid", "a"}, {"alt", ~s(Say "hi")}], nil}
    end

    test "reads a block tag with its body" do
      assert {:ok, "Gallery", [{"height", "520"}], "\n<Image file_uuid=\"a\"/>\n"} =
               ComponentDialog.parse(
                 ~s(<Gallery height="520">\n<Image file_uuid="a"/>\n</Gallery>)
               )
    end

    test "refuses prose and two components at once" do
      assert ComponentDialog.parse("some prose") == {:error, :not_a_component}
      assert ComponentDialog.parse("<CTA>a</CTA> and <CTA>b</CTA>") == {:error, :not_a_component}
      assert ComponentDialog.parse("<CTA>a</CTA>\n\n<CTA>b</CTA>") == {:error, :not_a_component}
    end
  end

  describe "from_markup/2" do
    test "fills the form and keeps unknown attributes and bodies it does not edit" do
      {:ok, dialog} =
        ComponentDialog.from_markup(
          ~s(<Gallery height="520" background="none">\n<Image file_uuid="a"/>\n</Gallery>),
          bookmark: "bm"
        )

      assert dialog.mode == :edit
      assert dialog.bookmark == "bm"
      assert dialog.values["height"] == "520"
      assert dialog.extra == [{"background", "none"}]

      markup = dialog |> ComponentDialog.change(%{"turns" => "3"}) |> ComponentDialog.to_markup()

      # The attributes it had keep their order; the new one comes after them.
      assert markup ==
               ~s(<Gallery height="520" background="none" turns="3">\n<Image file_uuid="a"/>\n</Gallery>)
    end

    test "a block video's body is its caption, written back as the attribute" do
      {:ok, dialog} =
        ComponentDialog.from_markup(~s(<Video url="https://youtu.be/dQw4w9WgXcQ">Cap</Video>))

      assert dialog.values["caption"] == "Cap"
      {:ok, dialog} = ComponentDialog.submit(dialog)

      assert ComponentDialog.to_markup(dialog) ==
               ~s(<Video url="https://www.youtube.com/watch?v=dQw4w9WgXcQ" caption="Cap" />)
    end

    test "names a tag without a form" do
      assert ComponentDialog.from_markup(~s(<EntityForm slug="x" />)) ==
               {:error, {:unsupported, "EntityForm"}}

      assert ComponentDialog.from_markup(nil) == {:error, :not_a_component}
    end
  end

  describe "validation" do
    test "each component's required input" do
      for {tag, field} <- [
            {"Video", "url"},
            {"Image", "src"},
            {"Audio", "src"},
            {"Showcase", "src"},
            {"Embed", "src"},
            {"Headline", "body"},
            {"CTA", "body"},
            {"Note", "note"}
          ] do
        dialog = ComponentDialog.new(tag) |> ComponentDialog.change(%{"body" => ""})
        assert {:error, %{errors: errors}} = ComponentDialog.submit(dialog), tag
        assert Map.has_key?(errors, field), "#{tag} must require #{field}"
      end
    end

    test "numbers stay in their component's range" do
      dialog =
        ComponentDialog.new("Embed") |> ComponentDialog.change(%{"src" => "/d", "height" => "9"})

      assert {:error, %{errors: %{"height" => _}}} = ComponentDialog.submit(dialog)
    end

    test "links must be http(s) or root-relative" do
      dialog =
        ComponentDialog.new("Embed") |> ComponentDialog.change(%{"src" => "javascript:alert(1)"})

      assert {:error, %{errors: %{"src" => _}}} = ComponentDialog.submit(dialog)

      dialog =
        ComponentDialog.new("Embed") |> ComponentDialog.change(%{"src" => "//evil.example"})

      assert {:error, %{errors: %{"src" => _}}} = ComponentDialog.submit(dialog)
    end

    test "a picked file stands in for a link, and clears the link" do
      dialog =
        ComponentDialog.new("Audio")
        |> ComponentDialog.change(%{"src" => "https://x/a.mp3"})
        |> ComponentDialog.put_media("file_uuid", "0198aaaa-0000-7000-8000-000000000000", "a.mp3")

      assert dialog.values["src"] == ""
      assert {:ok, dialog} = ComponentDialog.submit(dialog)

      assert ComponentDialog.to_markup(dialog) ==
               ~s(<Audio file_uuid="0198aaaa-0000-7000-8000-000000000000" />)
    end
  end

  describe "markup" do
    test "checkboxes write true or nothing" do
      dialog =
        ComponentDialog.new("Video")
        |> ComponentDialog.change(%{"url" => "/a.mp4", "loop" => "true"})

      assert ComponentDialog.to_markup(dialog) == ~s(<Video url="/a.mp4" loop="true" />)

      dialog = ComponentDialog.change(dialog, %{"loop" => "false"})
      assert ComponentDialog.to_markup(dialog) == ~s(<Video url="/a.mp4" />)
    end

    test "values cannot break out of their attribute or tag" do
      dialog =
        ComponentDialog.new("Note")
        |> ComponentDialog.change(%{
          "body" => "the </Note> phrase",
          "note" => ~s(Say "hi" <b>\nnow)
        })

      {:ok, dialog} = ComponentDialog.submit(dialog)
      markup = ComponentDialog.to_markup(dialog)

      assert markup == ~s(<Note note="Say ”hi” b now">the &lt;/Note> phrase</Note>)
      # A note sits inside its sentence; everything else is its own block.
      assert ComponentDialog.insert_text(dialog) == markup
    end

    test "a showcase keeps its markdown body on its own lines" do
      dialog =
        ComponentDialog.new("Showcase", %{"body" => "### Hi\n\nText"})
        |> ComponentDialog.change(%{"src" => "/a.jpg", "side" => "right"})

      {:ok, dialog} = ComponentDialog.submit(dialog)

      assert ComponentDialog.insert_text(dialog) ==
               ~s(<Showcase src="/a.jpg" side="right" overlap="18" height="medium">\n### Hi\n\nText\n</Showcase>\n\n)
    end

    # The loaded core decides: `style=` where core's CTA lists its styles,
    # else `primary="true"` or nothing (the outline default).
    test "the CTA style writes style=, or primary=\"true\" or nothing on an older core" do
      if ComponentDialog.core_cta_styles() do
        dialog =
          ComponentDialog.new("CTA")
          |> ComponentDialog.change(%{"body" => "Go", "style" => "secondary"})

        assert ComponentDialog.to_markup(dialog) == ~s(<CTA style="secondary">Go</CTA>)
      else
        dialog =
          ComponentDialog.new("CTA")
          |> ComponentDialog.change(%{"body" => "Go", "primary" => "true"})

        assert ComponentDialog.to_markup(dialog) == ~s(<CTA primary="true">Go</CTA>)

        dialog = ComponentDialog.change(dialog, %{"primary" => ""})
        assert ComponentDialog.to_markup(dialog) == ~s(<CTA>Go</CTA>)
      end
    end
  end

  describe "nothing is lost or let through" do
    @file_uuid "0198aaaa-0000-7000-8000-000000000000"

    test "a video's body beside a caption attribute is kept" do
      {:ok, dialog} =
        ComponentDialog.from_markup(
          ~s(<Video file_uuid="#{@file_uuid}" caption="Shown">Separate body</Video>)
        )

      assert dialog.values["caption"] == "Shown"
      {:ok, dialog} = ComponentDialog.submit(dialog)

      assert ComponentDialog.to_markup(dialog) ==
               ~s(<Video file_uuid="#{@file_uuid}" caption="Shown">Separate body</Video>)
    end

    test "a headline's width is one the renderer reads" do
      for bad <- ["wide", "-5", "101", "20px"] do
        dialog =
          ComponentDialog.new("Headline")
          |> ComponentDialog.change(%{"body" => "Hi", "stretch" => bad})

        assert {:error, %{errors: %{"stretch" => _}}} = ComponentDialog.submit(dialog), bad
      end

      for good <- ["", "0", "20", "100"] do
        dialog =
          ComponentDialog.new("Headline")
          |> ComponentDialog.change(%{"body" => "Hi", "stretch" => good})

        assert {:ok, _} = ComponentDialog.submit(dialog), good
      end
    end

    test "an uploaded video wins over a link, which is dropped" do
      {:ok, dialog} =
        ComponentDialog.from_markup(~s(<Video file_uuid="#{@file_uuid}" url="oops" />))

      assert {:ok, dialog} = ComponentDialog.submit(dialog)
      assert ComponentDialog.to_markup(dialog) == ~s(<Video file_uuid="#{@file_uuid}" />)

      # The form says so while both are there.
      {:ok, dialog} =
        ComponentDialog.from_markup(~s(<Video file_uuid="#{@file_uuid}" url="oops" />))

      html = render_component(&ComponentDialog.dialog/1, dialog: dialog)

      assert html =~ "data-note=\"url\""
    end

    test "clearing a picked file clears its name" do
      dialog =
        ComponentDialog.new("Image")
        |> ComponentDialog.put_media("file_uuid", @file_uuid, "old.jpg")
        |> ComponentDialog.clear_media("file_uuid")

      assert dialog.labels == %{}

      dialog = ComponentDialog.put_media(dialog, "file_uuid", @file_uuid, nil)
      refute Map.has_key?(dialog.labels, "file_uuid")
    end

    test "attributes the form does not know round-trip as written, empty ones too" do
      {:ok, dialog} =
        ComponentDialog.from_markup(
          ~s(<Embed src="/d" data-x="  spaced  " empty="" class="a  b" />)
        )

      assert ComponentDialog.to_markup(dialog) ==
               ~s(<Embed src="/d" data-x="  spaced  " empty="" class="a  b" />)
    end

    test "params that are not a map change nothing" do
      dialog = ComponentDialog.new("Embed") |> ComponentDialog.change(%{"src" => "/d"})

      for params <- [nil, [], "x", ["a"]] do
        assert ComponentDialog.change(dialog, params).values == dialog.values
      end
    end
  end

  describe "text the page's XML parser refuses" do
    alias PhoenixKit.Modules.Publishing.Renderer

    test "an ampersand or a `<` in a headline or a call to action renders, and reads back" do
      for {tag, values} <- [
            {"Headline", %{"body" => "Tom & Jerry < Spike"}},
            {"CTA",
             %{"body" => "Terms & conditions", "action" => "/go?utm_source=a&utm_medium=b"}}
          ] do
        {:ok, dialog} =
          tag
          |> ComponentDialog.new()
          |> ComponentDialog.change(values)
          |> ComponentDialog.submit()

        markup = ComponentDialog.to_markup(dialog)
        html = Renderer.render_markdown(ComponentDialog.insert_text(dialog))

        refute html =~ "Error rendering", markup

        {:ok, again} = ComponentDialog.from_markup(markup)
        assert again.values["body"] == values["body"]
        assert Map.take(again.values, Map.keys(values)) == values
        assert ComponentDialog.to_markup(again) == markup
      end
    end

    test "the components read by pattern keep the text as typed" do
      dialog = ComponentDialog.new("Showcase") |> ComponentDialog.change(%{"body" => "A & B"})
      assert ComponentDialog.to_markup(dialog) =~ "A & B"
    end
  end
end
