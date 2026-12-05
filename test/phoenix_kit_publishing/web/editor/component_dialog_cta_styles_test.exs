defmodule PhoenixKit.Modules.Publishing.Web.Editor.ComponentDialogCtaStylesTest do
  @moduledoc """
  The CTA form's Style picker follows the loaded core: a core whose CTA
  lists its styles (`styles/0`) gets `style`/`size`/`title`, an older one
  only `primary="true"` or the outline default.
  """
  use ExUnit.Case, async: false

  alias PhoenixKit.Modules.Publishing.Web.Editor.ComponentDialog

  defmodule StyledCTA do
    @moduledoc false
    def styles, do: [:primary, :outline, :banner, :something_new]
  end

  setup do
    on_exit(fn -> Application.delete_env(:phoenix_kit_publishing, :cta_component) end)
  end

  defp style_field(tag \\ "CTA"),
    do: tag |> ComponentDialog.spec() |> Enum.find(&(&1.name in ["style", "primary"]))

  test "a core without styles/0 offers filled or outline through `primary`" do
    Application.put_env(:phoenix_kit_publishing, :cta_component, __MODULE__.NoSuchModule)

    assert %{name: "primary", options: [{_, "true"}, {_, ""}]} = style_field()

    dialog = ComponentDialog.new("CTA") |> ComponentDialog.change(%{"body" => "Go"})
    assert ComponentDialog.to_markup(dialog) == ~s(<CTA primary="true">Go</CTA>)
  end

  test "a core with styles/0 gets the styles both sides know, plus size and title" do
    Application.put_env(:phoenix_kit_publishing, :cta_component, StyledCTA)

    %{name: "style", options: options} = style_field()
    # Only what core renders AND the dialog has a label for.
    assert Enum.map(options, &elem(&1, 1)) == ~w(primary outline banner)

    names = "CTA" |> ComponentDialog.spec() |> Enum.map(& &1.name)
    assert "size" in names and "title" in names

    dialog =
      ComponentDialog.new("CTA")
      |> ComponentDialog.change(%{
        "body" => "Go",
        "style" => "banner",
        "size" => "lg",
        "title" => "Ready?"
      })

    assert ComponentDialog.to_markup(dialog) ==
             ~s(<CTA style="banner" size="lg" title="Ready?">Go</CTA>)
  end

  test "editing an older CTA under a styled core opens it as its style" do
    Application.put_env(:phoenix_kit_publishing, :cta_component, StyledCTA)

    {:ok, dialog} = ComponentDialog.from_markup(~s(<CTA primary="true" action="/x">Go</CTA>))
    assert dialog.values["style"] == "primary"
    assert ComponentDialog.to_markup(dialog) == ~s(<CTA action="/x" style="primary">Go</CTA>)

    {:ok, dialog} = ComponentDialog.from_markup(~s(<CTA>Go</CTA>))
    assert dialog.values["style"] == "outline"
  end

  test "a CTA with a style keeps no primary= beside it" do
    Application.put_env(:phoenix_kit_publishing, :cta_component, StyledCTA)

    {:ok, dialog} =
      ComponentDialog.from_markup(~s(<CTA style="banner" primary="true" action="/x">Go</CTA>))

    assert dialog.extra == []
    # In the order they were written.
    assert ComponentDialog.to_markup(dialog) == ~s(<CTA style="banner" action="/x">Go</CTA>)
  end

  defmodule OutlineOnlyCTA do
    @moduledoc false
    def styles, do: [:outline, :banner]
  end

  test "a fresh CTA starts on the first style the core lists" do
    Application.put_env(:phoenix_kit_publishing, :cta_component, OutlineOnlyCTA)

    dialog = ComponentDialog.new("CTA") |> ComponentDialog.change(%{"body" => "Go"})
    assert dialog.values["style"] == "outline"
    assert ComponentDialog.to_markup(dialog) == ~s(<CTA style="outline">Go</CTA>)
  end
end
