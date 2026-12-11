defmodule PhoenixKit.Modules.Publishing.PresenceHelpersTest do
  @moduledoc """
  Who is editing what: the editor tracks itself on its post's and its
  group's presence topics, and the lists fold one person's tabs into one
  entry per place.
  """

  # Real Presence.track calls: global state per topic, so sequential.
  use ExUnit.Case, async: false

  alias PhoenixKit.Modules.Publishing.PresenceHelpers

  defp uniq, do: System.unique_integer([:positive])

  defp user(n), do: %{uuid: "user-#{n}", email: "user#{n}@example.com"}

  defp place(post, version, language, group \\ "blog") do
    %{group_slug: group, post_uuid: post, version: version, language: language}
  end

  # Each "editor" is its own process, as each LiveView is.
  defp editor(socket_id, user, place) do
    parent = self()

    pid =
      spawn(fn ->
        PresenceHelpers.track_editor(socket_id, user, place)
        send(parent, {:tracked, socket_id})

        receive do
          {:move, new_place} ->
            PresenceHelpers.track_editor(socket_id, user, new_place, place)
            send(parent, {:moved, socket_id})
            Process.sleep(:infinity)

          :stop ->
            :ok
        end
      end)

    assert_receive {:tracked, ^socket_id}
    pid
  end

  test "topics are keyed by post uuid and group slug" do
    assert PresenceHelpers.post_topic("p-1") == "publishing_post_editors:p-1"
    assert PresenceHelpers.group_topic("blog") == "publishing_group_editors:blog"
  end

  test "an editor is listed on its post with where it is" do
    post = "post-#{uniq()}"
    pid = editor("phx-a", user(1), place(post, 2, "et"))

    assert [entry] = PresenceHelpers.list_post_editors(post)
    assert entry.user_uuid == "user-1"
    assert entry.user_name == "user1"
    assert entry.version == 2
    assert entry.language == "et"
    assert entry.socket_ids == ["phx-a"]
    assert entry.color =~ ~r/^#[0-9a-f]{6}$/

    send(pid, :stop)
  end

  test "one person in two tabs of one place is one entry; another place is another" do
    post = "post-#{uniq()}"
    a = editor("phx-a", user(1), place(post, 1, "en"))
    b = editor("phx-b", user(1), place(post, 1, "en"))
    c = editor("phx-c", user(1), place(post, 1, "ru"))
    d = editor("phx-d", user(2), place(post, 1, "ru"))

    entries = PresenceHelpers.list_post_editors(post)

    assert length(entries) == 3

    assert Enum.find(entries, &(&1.language == "en")).socket_ids |> Enum.sort() == [
             "phx-a",
             "phx-b"
           ]

    assert entries
           |> Enum.filter(&(&1.language == "ru"))
           |> Enum.map(& &1.user_uuid)
           |> Enum.sort() ==
             ["user-1", "user-2"]

    for pid <- [a, b, c, d], do: send(pid, :stop)
  end

  test "the group list has every post being edited, one entry per person and language" do
    group = "g-#{uniq()}"
    post_a = "post-#{uniq()}"
    post_b = "post-#{uniq()}"
    a = editor("phx-a", user(1), place(post_a, 1, "en", group))
    b = editor("phx-b", user(1), place(post_a, 2, "en", group))
    c = editor("phx-c", user(2), place(post_b, 1, "de", group))

    by_post = PresenceHelpers.list_group_editors(group)

    assert by_post |> Map.keys() |> Enum.sort() == Enum.sort([post_a, post_b])
    # Two versions of one language are one face on the post row.
    assert [%{user_uuid: "user-1"}] = by_post[post_a]
    assert [%{user_uuid: "user-2", language: "de"}] = by_post[post_b]

    for pid <- [a, b, c], do: send(pid, :stop)
  end

  test "moving to another language updates the entry in place" do
    post = "post-#{uniq()}"
    pid = editor("phx-a", user(1), place(post, 1, "en"))

    send(pid, {:move, place(post, 1, "fr")})
    assert_receive {:moved, "phx-a"}

    assert [%{language: "fr"}] = PresenceHelpers.list_post_editors(post)
    send(pid, :stop)
  end

  test "moving to another post leaves the first one" do
    post_a = "post-#{uniq()}"
    post_b = "post-#{uniq()}"
    pid = editor("phx-a", user(1), place(post_a, 1, "en"))

    send(pid, {:move, place(post_b, 1, "en")})
    assert_receive {:moved, "phx-a"}

    assert PresenceHelpers.list_post_editors(post_a) == []
    assert [_] = PresenceHelpers.list_post_editors(post_b)
    send(pid, :stop)
  end

  test "a closed editor disappears on its own" do
    post = "post-#{uniq()}"
    pid = editor("phx-a", user(1), place(post, 1, "en"))
    ref = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}

    Process.sleep(50)
    assert PresenceHelpers.list_post_editors(post) == []
  end

  test "faces fold entries into one face per person, with a user stand-in when unknown" do
    entries = [
      %{user_uuid: "u1", user_email: "a@x.io", user_name: "Ann"},
      %{user_uuid: "u1", user_email: "a@x.io", user_name: "Ann"},
      %{user_uuid: "u2", user_email: "b@x.io", user_name: "Ben"}
    ]

    users = %{"u2" => %{uuid: "u2", email: "b@x.io", custom_fields: %{}}}

    assert [
             %{name: "Ann", uuid: "u1", user: %{uuid: "u1", email: "a@x.io"}},
             %{name: "Ben", uuid: "u2", user: %{custom_fields: %{}}}
           ] = PresenceHelpers.faces(entries, users)
  end

  test "a user keeps one caret colour" do
    assert PresenceHelpers.color_for("abc") == PresenceHelpers.color_for("abc")
    assert PresenceHelpers.color_for(nil) =~ "#"
  end
end
