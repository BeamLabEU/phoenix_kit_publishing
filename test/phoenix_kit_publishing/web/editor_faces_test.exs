defmodule PhoenixKit.Modules.Publishing.Web.Components.EditorFacesTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias PhoenixKit.Modules.Publishing.Web.Components.EditorFaces
  alias PhoenixKit.Modules.Publishing.Web.PostEditors

  test "a person's detail goes into the label, never into the name the initials come from" do
    html =
      render_component(&EditorFaces.editor_faces/1,
        people: [%{user: nil, name: "Anna Tamm", detail: "EN, RU", uuid: "u-anna"}]
      )

    assert html =~ "aria-label=\"Anna Tamm (EN, RU) is editing\""
    refute html =~ ~r/>\s*\(\s*</
    refute html =~ "(EN, RU)</span>"
  end

  test "the post list hands the faces the plain name and the languages as detail" do
    editors = %{
      by_post: %{
        "p1" => [
          %{user_uuid: "u-anna", user_name: "Anna Tamm", user_email: "a@x.test", language: "en"},
          %{user_uuid: "u-anna", user_name: "Anna Tamm", user_email: "a@x.test", language: "ru"},
          %{
            user_uuid: "u-boris",
            user_name: "Boris Ivanov",
            user_email: "b@x.test",
            language: "en"
          }
        ]
      },
      users: %{}
    }

    html = render_component(&PostEditors.post_faces/1, editors: editors, post_uuid: "p1")

    assert html =~ "Anna Tamm (EN, RU)"
    assert html =~ "Boris Ivanov (EN)"
    # The faces themselves never see "(EN)": no initial is taken from it.
    refute html =~ ~r/>\s*\(\s*</
    refute html =~ ~r/>\s*E[NE]?\s*</
  end

  test "a person in one language under two spellings names it once" do
    html =
      render_component(&PostEditors.title_faces/1,
        people: [
          %{user: nil, name: "Anna Tamm", uuid: "u-anna", language: "de-DE"},
          %{user: nil, name: "Anna Tamm", uuid: "u-anna", language: "de-de"},
          %{user: nil, name: "Anna Tamm", uuid: "u-anna", language: nil}
        ]
      )

    assert html =~ "Anna Tamm (DE-DE) is editing"
  end
end
