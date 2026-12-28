defmodule PhoenixKit.Modules.Publishing.FileReferences do
  @moduledoc """
  The places in this module's tables that point at a stored file, for the
  orphan-file check of core's storage (`c:PhoenixKit.Module.file_references/0`).

  A file one of these rows names is in use and must never be read as an orphan:
  core would queue it for `DeleteOrphanedFileJob`. Each pair is a table and the
  condition "this table does not reference the file"; core leaves the pair out
  when the table does not exist, and ANDs every pair it keeps.

  The first two pairs are the ones core's own copy holds for these tables
  (`Storage.builtin_file_references/0`), verbatim (but for the schema prefix of
  a prefixed install, which core's copy does not write): while this module supplies a
  list, core's copy of its tables steps aside. The rest are the other places a
  post names a file — the same list `MediaAdoption` files into a group's folder:
  a version's `audio_uuid`, a content row's legacy `featured_image_id`, its
  own featured image (`featured_image_override_uuid`) and its OG image
  (`og.image_uuid`), and the body's `file_uuid="…"` component
  attributes and baked `/file/<uuid>/…` URLs. Without them a picture shown
  only through an `<Image>` in a live post counted as an orphan, and
  "Delete all orphaned" took it off the page. Trashed posts and drafts count
  too: both can come back.
  """

  import Ecto.Query, only: [dynamic: 2]

  alias PhoenixKit.Modules.Publishing.PublishingContent
  alias PhoenixKit.Modules.Publishing.PublishingVersion
  alias PhoenixKit.Modules.Publishing.TableName

  # A PHK component's `file_uuid="…"` and a baked `…/file/<uuid>/…` URL, as in
  # `MediaAdoption` and `PostAccess.FileGuard`. Whitespace around `=` is
  # allowed: Saxy (the component parser) accepts `file_uuid = "…"`, so the
  # page renders and the file guard protects such a reference — the orphan
  # check must see it too. Postgres ARE syntax; matched case-insensitively
  # below.
  @body_refs ~S<(?:file_uuid\s*=\s*["']|/file/)([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})>

  # The fragments name their tables themselves, so they carry the install's
  # schema prefix themselves (`TableName`): a bare name is looked up through
  # `search_path` and is "relation does not exist" on a prefixed install. A
  # fragment must be a literal, hence strings built here, at compile time (the
  # prefix is compile-time configuration), and spliced in with `unquote`.
  contents = TableName.qualified(PublishingContent)
  versions = TableName.qualified(PublishingVersion)

  contents_featured =
    "NOT EXISTS (SELECT 1 FROM #{contents} pc WHERE pc.data->>'featured_image_uuid' = ?::text)"

  versions_featured =
    "NOT EXISTS (SELECT 1 FROM #{versions} pv WHERE pv.data->>'featured_image_uuid' = ?::text)"

  versions_audio =
    "NOT EXISTS (SELECT 1 FROM #{versions} pv WHERE pv.data->>'audio_uuid' = ?::text)"

  contents_other =
    "NOT EXISTS (SELECT 1 FROM #{contents} pc WHERE pc.data->>'featured_image_id' = ?::text OR pc.data->'og'->>'image_uuid' = ?::text OR pc.data->>'featured_image_override_uuid' = ?::text)"

  contents_body =
    "NOT EXISTS (SELECT 1 FROM #{contents} pc CROSS JOIN LATERAL regexp_matches(pc.content, ?, 'g') AS m WHERE lower(m[1]) = ?::text)"

  @spec pairs() :: [{String.t(), Ecto.Query.dynamic_expr()}]
  def pairs do
    [
      {"phoenix_kit_publishing_contents",
       dynamic(
         [f],
         fragment(
           unquote(contents_featured),
           f.uuid
         )
       )},
      {"phoenix_kit_publishing_versions",
       dynamic(
         [f],
         fragment(
           unquote(versions_featured),
           f.uuid
         )
       )},
      {"phoenix_kit_publishing_versions",
       dynamic(
         [f],
         fragment(
           unquote(versions_audio),
           f.uuid
         )
       )},
      {"phoenix_kit_publishing_contents",
       dynamic(
         [f],
         fragment(
           unquote(contents_other),
           f.uuid,
           f.uuid,
           f.uuid
         )
       )},
      {"phoenix_kit_publishing_contents",
       dynamic(
         [f],
         fragment(
           unquote(contents_body),
           ^@body_refs,
           f.uuid
         )
       )}
    ]
  end
end
