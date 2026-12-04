# Let the host take over editing a preserved tag (double-click / Enter on a selected block)

**Leaf version:** 0.13.7
**Filed from:** phoenix_kit_publishing (post editor, PHK components)

## Use case

A host declares its components in `preserve_tags` (`<Video>`, `<Image>`,
`<Showcase>`, `<CTA>`, …) and Leaf draws each one as an atomic block. The
only way to change one is double-click → Leaf's raw source textarea
("Edit `<Video>` source"). For a writer that is a code editor: they have to
know the attribute names, quote the values and keep the tag well-formed.

The host already knows each component's attributes and can show a proper
form for it (a URL field with validation, a media-library picker, selects
for the known values). What it cannot do is *hear* the double-click, so it
cannot open that form at the moment the writer asks to edit the block.

What we do today (Leaf 0.13.7, public API only): a `toolbar_extra` button
"Edit component". The writer clicks a block once (Leaf selects it and parks
the DOM selection on it), presses the button, and the host receives
`selection.markdown` (the block's source) plus a `bookmark`, opens its form,
and writes the result back with `action: :apply_bookmark`. It works, but it
is two gestures where the writer expects one, it is not discoverable (the
block itself still says "Double-click to edit" and opens the raw editor),
and it depends on the selection-to-markdown mapping rather than on an
explicit contract.

## Proposed API

An opt-in assign, so existing hosts keep the raw source editor:

```heex
<.live_component
  module={Leaf}
  id="content-editor"
  preserve_tags={~w(Video Image Showcase CTA)}
  tag_edit={:host}            # or a list of tag names: ["Video", "Image"]
/>
```

With `tag_edit` set, a double-click on a block of a listed tag (and Enter
on a selected one) does not open the raw editor; Leaf sends:

```elixir
{:leaf_tag_edit,
 %{
   editor_id: "content-editor",
   tag: "Video",
   attrs: %{"url" => "https://…", "caption" => "…"},  # parsed, as tag_previews/media_url see them
   attr_order: ["url", "caption"],                      # optional, to keep the writer's order
   inner: nil | "body text",                            # nil for a self-closing tag
   raw: "<Video url=\"…\" caption=\"…\" />",
   ref: "tag-17"                                        # a bookmark-like handle on this block
 }}
```

The host answers with one of:

```elixir
# Replace the block (one Undo step; a :leaf_changed follows, as for apply_bookmark)
send_update(Leaf, id: "content-editor", action: :replace_tag, ref: "tag-17",
  markdown: "<Video url=\"…\" caption=\"…\" />")

# Leave it (forget the ref)
send_update(Leaf, id: "content-editor", action: :release_tag, ref: "tag-17")

# Fall back to Leaf's own raw editor for this block
send_update(Leaf, id: "content-editor", action: :edit_tag_source, ref: "tag-17")
```

and Leaf reports the outcome like a bookmark:
`{:leaf_tag_replaced, %{ref, status: :applied | :conflict | :unknown}}`
(`:conflict` when the block was edited or deleted meanwhile, e.g. by a
collaborator in a live room).

Two smaller asks that fall out of the same need:

1. The block's hint text ("Double-click to edit") should follow
   `tag_edit` (e.g. "Double-click to edit" stays, but it opens the host's
   form) and should be translatable through the host's gettext backend like
   the rest of Leaf's UI strings.
2. `insert_markdown` could answer with a `ref` for the inserted block, so a
   host can insert a component and immediately open its form on it (insert
   first, fill after), or select it.

## Why not do it host-side

The atomic block's dblclick listener lives inside the hook
(`_onAtomicDblClick` → `_openAtomicEditor`) on `phx-update="ignore"` markup,
and the host ships no JS of its own (phoenix_kit_publishing has no hooks by
design). Patching Leaf's hook from the outside would break on every Leaf
release; this belongs in Leaf's contract next to `toolbar_extra`,
`:apply_bookmark` and `tag_previews`.
