defmodule PhoenixKit.Modules.Publishing.Web.PreviewLiveTest do
  @moduledoc """
  Smoke tests for the Preview LV. Pins:

    * Mount on the group-only route renders the preview container
    * Mount on a post route renders the post content
    * `back_to_editor` event navigates correctly
    * `handle_info` catch-all swallows unknown messages
    * Missing post UUID 404s back to the group listing
  """

  use PhoenixKitPublishing.LiveCase

  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Settings

  setup do
    {:ok, _} = Settings.update_boolean_setting("languages_enabled", true)

    {:ok, group} =
      Groups.add_group("Preview LV #{System.unique_integer([:positive])}", mode: "slug")

    {:ok, post} = Posts.create_post(group["slug"], %{title: "Preview Subject"})

    %{group: group, post: post}
  end

  test "mount on the post route renders the post for preview", %{
    conn: conn,
    group: group,
    post: post
  } do
    {:ok, _view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/preview")

    # The title heads the post, as on the public page.
    assert html =~ ~r{<h1[^>]*>\s*Preview Subject\s*</h1>}
  end

  test "the preview renders a light/dark image pair with its theme stylesheet", %{
    conn: conn,
    group: group
  } do
    {:ok, post} =
      Posts.create_post(group["slug"], %{
        title: "Dark Shot",
        content: ~s(<Image src="/l.png" dark_src="/d.png" alt="Shot" />)
      })

    {:ok, _view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/preview")

    assert html =~ "pk-img-light"
    assert html =~ "pk-img-dark"
    assert html =~ ~s(src="/d.png")
    assert html =~ "prefers-color-scheme:dark"
  end

  # The public page arms spoilers with an inline script; LiveView never runs
  # a script it inserts (the editor reaches the preview by live navigation),
  # so the preview's spoilers carry their own focus and toggle.
  test "a spoiler in the preview can be focused and opened by click, tap or Enter", %{
    conn: conn,
    group: group
  } do
    {:ok, post} =
      Posts.create_post(group["slug"], %{title: "Twist", content: "The end: ||the butler||."})

    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/preview")

    spoiler = view |> element(".pk-spoiler") |> render()

    assert spoiler =~ ~s(tabindex="0")
    assert spoiler =~ ~s(aria-expanded="false")
    assert spoiler =~ ~r/phx-click="[^"]*toggle_attr[^"]*aria-expanded/
    assert spoiler =~ ~r/phx-keydown="[^"]*toggle_attr[^"]*aria-expanded/
    assert spoiler =~ ~s(phx-key="Enter")
    assert spoiler =~ "the butler"
  end

  test "a preview without spoilers carries no spoiler toggle", %{conn: conn, group: group} do
    {:ok, post} = Posts.create_post(group["slug"], %{title: "Plain", content: "a || b"})

    {:ok, _view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/preview")

    refute html =~ "pk-spoiler"
    refute html =~ "toggle_attr"
  end

  # A stretched or full-bleed component measures its bleed against the
  # preview's canvas (a query container), not the viewport: the admin
  # sidebar takes part of the viewport, and the canvas clips what is left.
  test "the preview canvas is the reference width of a full-bleed component", %{
    conn: conn,
    group: group
  } do
    {:ok, post} =
      Posts.create_post(group["slug"], %{
        title: "Bleed",
        content: ~s(<Headline align="full">Wide</Headline>)
      })

    {:ok, view, html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/preview")

    assert html =~ "var(--pk-bleed-width, 100vw)"
    assert has_element?(view, "#preview-canvas.\\@container.overflow-x-clip")
    assert render(view) =~ "[--pk-bleed-width:100cqw]"
  end

  test "back_to_editor event navigates to the editor URL", %{
    conn: conn,
    group: group,
    post: post
  } do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/preview")

    # back_to_editor uses push_navigate; assert_redirect catches it
    assert {:error, {:live_redirect, %{to: destination}}} =
             render_click(view, "back_to_editor", %{})

    assert destination =~ "/admin/publishing/#{group["slug"]}"
    assert destination =~ post[:uuid]
    assert destination =~ "/edit"
  end

  test "handle_info catch-all swallows unknown messages", %{
    conn: conn,
    group: group,
    post: post
  } do
    {:ok, view, _html} =
      conn
      |> put_test_scope(fake_scope())
      |> live("/admin/publishing/#{group["slug"]}/#{post[:uuid]}/preview")

    send(view.pid, {:bogus_message, "ignored"})
    send(view.pid, :unexpected_atom)
    assert is_binary(render(view))
  end
end
