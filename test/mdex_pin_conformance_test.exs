defmodule PhoenixKitPublishing.MDExPinConformanceTest do
  use ExUnit.Case, async: true

  alias PhoenixKit.Modules.Publishing.Renderer.Sanitizer

  # 0.15.2 is the floor: `Renderer.Sanitizer` passes the cleaner
  # `filter_style_properties: nil`, an option MDEx has from 0.15.2 and an
  # older one refuses. Without it, 0.15.2 and later drop every CSS property
  # outside their default list. The ceiling stays open through later 0.x
  # minors, as it was under `~> 0.13`.
  test "MDEx is 0.15.2 or later, without excluding later 0.x minors" do
    {:mdex, requirement} =
      Enum.find(Mix.Project.config()[:deps], &(elem(&1, 0) == :mdex))

    for version <- ~w(0.13.0 0.15.0 0.15.1 1.0.0) do
      refute Version.match?(version, requirement)
    end

    for version <- ~w(0.15.2 0.15.3 0.16.0 0.99.0) do
      assert Version.match?(version, requirement)
    end
  end

  # What the option is passed for, on the MDEx this suite runs with: the
  # properties the renderer's own components write are outside MDEx's
  # default list, and the value is not rewritten.
  describe "the cleaner keeps a style attribute as it was written" do
    test "custom properties and margins, in both profiles" do
      for clean <- [&Sanitizer.author/1, &Sanitizer.page/1] do
        assert clean.(~s(<div style="--pk-sc-overlap:40%;--pk-hx-d1:-1.5s">a</div>)) ==
                 ~s(<div style="--pk-sc-overlap:40%;--pk-hx-d1:-1.5s">a</div>)

        assert clean.(~s|<div style="margin-inline: calc(-1 * 10%); position: relative">a</div>|) ==
                 ~s|<div style="margin-inline: calc(-1 * 10%); position: relative">a</div>|
      end
    end

    test "an unsafe declaration takes the whole attribute with it" do
      for clean <- [&Sanitizer.author/1, &Sanitizer.page/1] do
        assert clean.(~s|<div style="color:red;background:url(/x.png)">a</div>|) ==
                 "<div>a</div>"
      end
    end
  end
end
