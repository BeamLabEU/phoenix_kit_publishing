defmodule PhoenixKit.Modules.Publishing.CtaRenderTest do
  @moduledoc """
  A `<CTA>` written by the editor's form reaches core's CTA through the
  renderer and the sanitizer with every attribute it carries: `style`,
  `size` and a banner's `title` on a core whose CTA lists its styles
  (`styles/0`), `primary="true"` on any core.

  Which half runs depends on the loaded core: the Hex core (3.10) knows only
  `primary`, `PHOENIX_KIT_PATH=<core with CTA styles>` the rest.
  """
  use ExUnit.Case, async: true

  alias PhoenixKit.Modules.Publishing.Renderer
  alias PhoenixKit.Modules.Publishing.Web.Editor.ComponentDialog

  @cta PhoenixKit.Modules.Shared.Components.CTA

  # Called through `apply/3`: an older core has neither function, and naming
  # them warns at compile time there.
  # credo:disable-for-next-line Credo.Check.Refactor.Apply
  defp core(fun), do: apply(@cta, fun, [])

  defp styled_core?, do: Code.ensure_loaded?(@cta) and function_exported?(@cta, :styles, 0)

  defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

  defp classes(html, selector),
    do: html |> query(selector) |> LazyHTML.attribute("class") |> List.first() || ""

  test "the older primary=\"true\" renders a filled button on every core" do
    html = Renderer.render_markdown(~s(<CTA primary="true" action="/signup">Sign up</CTA>))

    assert classes(html, ~s(a[href="/signup"])) =~ "btn-primary"
    assert html =~ "Sign up"
  end

  test "a banner CTA renders as core's banner, its title above the button" do
    markup =
      ~s(<CTA style="banner" size="lg" title="Ready to try it?" action="/signup">Start</CTA>)

    html = Renderer.render_markdown(markup)

    assert [_] = html |> query(~s(a[href="/signup"])) |> Enum.to_list()
    assert html =~ "Start"

    if styled_core?() do
      # The panel, its heading and a large primary button, all through the
      # sanitizer (the informational `data-cta-style` is dropped with every
      # other data attribute).
      assert html =~ "bg-primary/10"
      assert [title] = html |> query("div.rounded-box > p") |> Enum.to_list()
      assert LazyHTML.text(title) =~ "Ready to try it?"
      button = classes(html, ~s(a[href="/signup"]))
      assert button =~ "btn-primary"
      assert button =~ "btn-lg"
      refute html =~ "data-cta-style"
    else
      # An older core ignores what it does not know: the outline button.
      refute html =~ "Ready to try it?"
      assert classes(html, ~s(a[href="/signup"])) =~ "btn-outline"
    end
  end

  test "each style and size the dialog offers renders as that style" do
    if styled_core?() do
      for {style, class} <- [
            {"primary", "btn-primary"},
            {"secondary", "btn-secondary"},
            {"accent", "btn-accent"},
            {"outline", "btn-outline"},
            {"soft", "btn-soft"},
            {"link", "btn-link"}
          ] do
        html = Renderer.render_markdown(~s(<CTA style="#{style}" size="sm" action="/x">Go</CTA>))
        button = classes(html, ~s(a[href="/x"]))
        assert button =~ class, "style #{style}: #{button}"
        assert button =~ "btn-sm"
      end
    end
  end

  describe "the form against the loaded core's CTA" do
    test "offers exactly the styles core lists, and writes what core reads" do
      field = "CTA" |> ComponentDialog.spec() |> Enum.find(&(&1.name in ["style", "primary"]))

      if styled_core?() do
        core_styles = Enum.map(core(:styles), &to_string/1)
        known = Enum.map(ComponentDialog.cta_styles(), &elem(&1, 0))
        # Every style core renders has a label here, and the reverse.
        assert Enum.sort(known) == Enum.sort(core_styles)
        assert field.name == "style"
        assert Enum.map(field.options, &elem(&1, 1)) == known

        sizes = "CTA" |> ComponentDialog.spec() |> Enum.find(&(&1.name == "size"))
        # "" is core's default size, md.
        for {_label, value} <- sizes.options,
            do: assert(value == "" or value in core(:sizes))

        dialog =
          ComponentDialog.new("CTA")
          |> ComponentDialog.change(%{
            "body" => "Start",
            "action" => "/signup",
            "style" => "banner",
            "size" => "lg",
            "title" => "Ready?"
          })

        markup = ComponentDialog.to_markup(dialog)

        assert markup ==
                 ~s(<CTA action="/signup" style="banner" size="lg" title="Ready?">Start</CTA>)

        assert Renderer.render_markdown(markup) =~ "Ready?"
      else
        assert field.name == "primary"

        dialog =
          ComponentDialog.new("CTA")
          |> ComponentDialog.change(%{"body" => "Start", "action" => "/signup"})

        markup = ComponentDialog.to_markup(dialog)
        assert markup == ~s(<CTA action="/signup" primary="true">Start</CTA>)
        assert classes(Renderer.render_markdown(markup), ~s(a[href="/signup"])) =~ "btn-primary"
      end
    end
  end
end
