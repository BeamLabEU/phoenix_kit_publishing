defmodule PhoenixKit.Modules.Publishing.Presence do
  @moduledoc """
  Presence for the post editor: who is editing which post, version and
  language.

  Nobody is locked out by it — several people edit one post at once, the
  body through a live-editing room (`Publishing.Collab`) and the other
  fields saved one by one. Presence only answers "who is here": faces beside
  each language and version in the editor, and on each post row of the
  group's post list. `Publishing.PresenceHelpers` tracks and reads it.

  Phoenix.Presence removes an entry when its LiveView process dies, so a
  closed tab disappears on its own.

  ## Topics

    * `publishing_post_editors:<post uuid>` — the editor's own view of a post
    * `publishing_group_editors:<group slug>` — the group's post list
  """

  use Phoenix.Presence,
    otp_app: :phoenix_kit,
    pubsub_server: :phoenix_kit_internal_pubsub
end
