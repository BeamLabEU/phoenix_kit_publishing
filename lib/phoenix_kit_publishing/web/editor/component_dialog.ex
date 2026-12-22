defmodule PhoenixKit.Modules.Publishing.Web.Editor.ComponentDialog do
  @moduledoc """
  The editor's form for a PHK component: inserting one from the toolbar and
  editing one already in the body.

  Leaf draws a preserved tag as a block whose only editor is its raw source
  (double-click). For a component that needs input — a video's URL, an
  embed's address, a showcase's picture — that meant inserting an empty
  template and then finding the attribute in the source. This module is the
  form instead: a spec per component (`spec/1`), the dialog's state (`new/2`,
  `from_markup/2`), validation and normalisation (`change/2`, `submit/1`) and
  the markup it writes (`to_markup/1`). The modal itself is `dialog/1`; the
  editor LiveView owns the events and the Leaf commands.

  Editing opens on a double-click (or Enter) on a component's block: Leaf's
  `tag_edit` (0.14) hands the editor `{:leaf_tag_edit, %{ref, raw, …}}`, and
  the result goes back with `action: :replace_tag` on that ref (`tag_ref`),
  or the ref is released on Cancel. The ✎ toolbar button is the other way
  in: it takes the selection Leaf hands a toolbar button
  (`selection.markdown`: a click on a block selects it) and writes back
  through `:apply_bookmark` (`bookmark`). Either is one Undo step and stays
  put while the document moves. Attributes keep the order they were
  written in (`order`), new ones after them; attributes the form does not
  know are kept as they were, and so is the body of a component whose body
  the form does not edit (a gallery's pictures).
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitPublishing.Gettext

  import PhoenixKitWeb.Components.Core.Modal, only: [modal: 1]
  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]

  alias Phoenix.LiveView.JS
  alias PhoenixKit.Modules.Publishing.PageBuilder.Components.Video
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers
  alias PhoenixKit.Modules.Storage.URLSigner

  @attr_regex ~r/([\w-]+)=(?:"([^"]*)"|'([^']*)')/
  @attrs_part ~S<((?:\s+[\w-]+=(?:"[^"]*"|'[^']*'))*)>
  @self_closing_regex Regex.compile!("^<([A-Z][A-Za-z]*)" <> @attrs_part <> ~S"\s*/>$", "s")
  @block_regex Regex.compile!("^<([A-Z][A-Za-z]*)" <> @attrs_part <> ~S"\s*>(.*)</\1>$", "s")

  @tags ~w(Video Image Audio Embed Headline CTA Showcase Note Gallery Grid)

  # The editor's Leaf component.
  @leaf_id "content-editor"

  @type field :: %{
          required(:name) => String.t(),
          required(:label) => String.t(),
          required(:type) =>
            :text | :textarea | :url | :number | :select | :radio | :checkbox | :media,
          optional(:options) => [{String.t(), String.t()}],
          optional(:media) => :video | :image | :audio,
          optional(:placeholder) => String.t(),
          optional(:help) => String.t(),
          optional(:min) => integer(),
          optional(:max) => integer()
        }

  @type t :: %{
          mode: :insert | :edit,
          tag: String.t(),
          values: %{String.t() => String.t()},
          errors: %{String.t() => String.t()},
          extra: [{String.t(), String.t()}],
          inner: String.t() | nil,
          bookmark: String.t() | nil,
          tag_ref: String.t() | nil,
          order: [String.t()],
          scope: term(),
          labels: %{String.t() => String.t()},
          picking: String.t() | nil
        }

  @doc "The components the dialog has a form for."
  @spec tags() :: [String.t()]
  def tags, do: @tags

  @doc "Whether `tag` has a form."
  @spec supported?(term()) :: boolean()
  def supported?(tag), do: tag in @tags

  @doc "A fresh dialog for inserting `tag`, with `values` filled in."
  @spec new(String.t(), map(), keyword()) :: t()
  def new(tag, values \\ %{}, opts \\ []) when tag in @tags do
    defaults =
      tag
      |> spec()
      |> Map.new(&{&1.name, ""})
      |> Map.merge(default_values(tag))

    %{
      mode: :insert,
      tag: tag,
      values: Map.merge(defaults, values),
      errors: %{},
      extra: [],
      inner: nil,
      bookmark: nil,
      tag_ref: nil,
      order: [],
      scope: Keyword.get(opts, :scope),
      labels: %{},
      picking: nil
    }
  end

  @doc """
  A dialog for editing the component `markup` (one PHK tag, as Leaf hands
  over a selected block). `{:error, :not_a_component}` when the markup is
  not exactly one tag; `{:error, {:unsupported, tag}}` for a tag without a
  form.
  """
  @spec from_markup(String.t() | nil, keyword()) ::
          {:ok, t()} | {:error, :not_a_component | {:unsupported, String.t()}}
  def from_markup(markup, opts \\ [])

  def from_markup(markup, opts) when is_binary(markup) do
    with {:ok, tag, attrs, inner} <- parse(markup) do
      if supported?(tag),
        do: {:ok, edit_state(tag, attrs, inner, opts)},
        else: {:error, {:unsupported, tag}}
    end
  end

  def from_markup(_markup, _opts), do: {:error, :not_a_component}

  @doc """
  Splits one PHK tag into `{:ok, tag, [{name, value}], inner | nil}`: the
  attributes in their order, the body for a block tag, nil for a
  self-closing one.
  """
  @spec parse(String.t()) ::
          {:ok, String.t(), [{String.t(), String.t()}], String.t() | nil}
          | {:error, :not_a_component}
  def parse(markup) when is_binary(markup) do
    text = String.trim(markup)

    cond do
      match = Regex.run(@self_closing_regex, text) ->
        [_, tag, attrs] = match
        {:ok, tag, parse_attrs(attrs), nil}

      match = Regex.run(@block_regex, text) ->
        [_, tag, attrs, inner] = match

        # Two blocks of the same tag selected together also match; the
        # first one's closing tag inside is the tell.
        if String.contains?(inner, "</#{tag}>"),
          do: {:error, :not_a_component},
          else: {:ok, tag, parse_attrs(attrs), inner}

      true ->
        {:error, :not_a_component}
    end
  end

  defp parse_attrs(string) do
    @attr_regex
    |> Regex.scan(string)
    |> Enum.map(fn
      [_, key, double] -> {key, double}
      [_, key, "", single] -> {key, single}
    end)
  end

  defp edit_state(tag, attrs, inner, opts) do
    names = tag |> spec() |> Enum.map(& &1.name)
    attr_map = Map.new(attrs)

    {attrs, attr_map} = migrate_cta(tag, attrs, attr_map, names)

    values =
      names
      |> Enum.reject(&(&1 == "body"))
      |> Map.new(&{&1, Map.get(attr_map, &1, "")})
      |> put_body(tag, inner, names)
      |> Map.new(fn {name, value} -> {name, from_xml(value, tag)} end)

    %{
      new(tag, %{}, opts)
      | mode: :edit,
        values: values,
        extra: Enum.reject(attrs, fn {k, _} -> k in names end),
        inner: kept_inner(tag, names, attr_map, inner),
        bookmark: Keyword.get(opts, :bookmark),
        tag_ref: Keyword.get(opts, :tag_ref),
        order: Enum.map(attrs, &elem(&1, 0))
    }
  end

  # The form's own body field replaces the body, and so does a Video's
  # caption when the body is the caption; any other body (a gallery's
  # pictures, a video body beside a caption attribute) is kept as it was.
  defp kept_inner(_tag, _names, _attr_map, nil), do: nil

  defp kept_inner("Video", _names, attr_map, inner) do
    if blank?(attr_map["caption"]) or blank?(inner), do: nil, else: inner
  end

  defp kept_inner(_tag, names, _attr_map, inner),
    do: if("body" in names, do: nil, else: inner)

  # Under a core with CTA styles, an older `primary="true"` (or its absence,
  # the outline button) opens as the matching style and is written as one.
  # A `primary=` beside a `style=` is dropped: the style is what is written.
  defp migrate_cta("CTA", attrs, attr_map, names) do
    if "style" in names do
      without_primary = Enum.reject(attrs, &(elem(&1, 0) == "primary"))

      style =
        cond do
          Map.has_key?(attr_map, "style") -> attr_map["style"]
          attr_map["primary"] == "true" -> "primary"
          true -> "outline"
        end

      {without_primary, without_primary |> Map.new() |> Map.put("style", style)}
    else
      {attrs, attr_map}
    end
  end

  defp migrate_cta(_tag, attrs, attr_map, _names), do: {attrs, attr_map}

  # A `<Video>` written as a block carries its caption as the body; the form
  # edits it as the caption and writes it back as the attribute.
  defp put_body(values, "Video", inner, _names) do
    if blank?(values["caption"]) and is_binary(inner),
      do: Map.put(values, "caption", String.trim(inner)),
      else: values
  end

  defp put_body(values, _tag, inner, names) do
    if "body" in names, do: Map.put(values, "body", String.trim(inner || "")), else: values
  end

  # -- specs -----------------------------------------------------------------

  @doc "The dialog's title for `tag`."
  @spec title(t()) :: String.t()
  def title(%{mode: :insert, tag: tag}), do: gettext("Insert %{component}", component: label(tag))
  def title(%{mode: :edit, tag: tag}), do: gettext("Edit %{component}", component: label(tag))

  @doc "A human name for a component."
  @spec label(String.t()) :: String.t()
  def label("Video"), do: gettext("video")
  def label("Image"), do: gettext("image")
  def label("Audio"), do: gettext("audio player")
  def label("Embed"), do: gettext("live demo")
  def label("Headline"), do: gettext("headline")
  def label("CTA"), do: gettext("call to action")
  def label("Showcase"), do: gettext("showcase band")
  def label("Note"), do: gettext("author note")
  def label("Gallery"), do: gettext("gallery")
  def label("Grid"), do: gettext("image grid")
  def label(tag), do: tag

  @doc """
  Lets Leaf forget what an edit form holds on to: the `tag_edit` ref it
  answers with `:release_tag`, or the toolbar's bookmark. Nothing for an
  insert form.
  """
  @spec release(t() | nil) :: :ok
  def release(%{mode: :edit, tag_ref: ref}) when is_binary(ref) do
    Phoenix.LiveView.send_update(Leaf, id: @leaf_id, action: :release_tag, ref: ref)
    :ok
  end

  def release(%{mode: :edit, bookmark: bookmark}) when is_binary(bookmark) do
    Phoenix.LiveView.send_update(Leaf,
      id: @leaf_id,
      action: :discard_bookmark,
      bookmark: bookmark
    )

    :ok
  end

  def release(_dialog), do: :ok

  @doc """
  Closes the editor's open form (`:component_dialog`), if any, releasing
  what it holds (`release/1`). The document it was opened on is going away
  — a language or version switch, a translation locking the editor — or
  another form takes its place.
  """
  @spec close(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def close(socket) do
    case socket.assigns[:component_dialog] do
      nil ->
        socket

      dialog ->
        release(dialog)
        assign(socket, :component_dialog, nil)
    end
  end

  @doc "The fields of `tag`'s form, in the order its attributes are written."
  @spec spec(String.t()) :: [field()]
  def spec("Video") do
    [
      %{
        name: "url",
        label: gettext("Video link"),
        type: :url,
        placeholder: "https://www.youtube.com/watch?v=…",
        help: gettext("A YouTube or Vimeo link, or a link to a video file (.mp4, .webm, .mov).")
      },
      %{name: "file_uuid", label: gettext("Or an uploaded video"), type: :media, media: :video},
      %{name: "caption", label: gettext("Caption"), type: :text},
      %{name: "ratio", label: gettext("Shape"), type: :select, options: ratio_options()},
      %{name: "start", label: gettext("Start at (seconds)"), type: :number, min: 0, max: 86_400},
      %{name: "autoplay", label: gettext("Play automatically (muted)"), type: :checkbox},
      %{name: "loop", label: gettext("Loop"), type: :checkbox}
    ]
  end

  def spec("Image") do
    [
      %{name: "file_uuid", label: gettext("Picture"), type: :media, media: :image},
      %{
        name: "src",
        label: gettext("Or a picture link"),
        type: :url,
        placeholder: "https://…"
      },
      %{name: "alt", label: gettext("Alt text"), type: :text},
      %{name: "file_variant", label: gettext("Size"), type: :select, options: variant_options()},
      %{name: "align", label: gettext("Width"), type: :select, options: align_options()}
    ]
  end

  def spec("Audio") do
    [
      %{name: "file_uuid", label: gettext("Audio file"), type: :media, media: :audio},
      %{name: "src", label: gettext("Or an audio link"), type: :url, placeholder: "https://…"},
      %{name: "title", label: gettext("Title"), type: :text},
      %{name: "caption", label: gettext("Caption"), type: :text}
    ]
  end

  def spec("Embed") do
    [
      %{
        name: "src",
        label: gettext("Page to show"),
        type: :url,
        placeholder: "https://… or /demos/…",
        help: gettext("Any page that can stand on its own; it is shown in a sandboxed frame.")
      },
      %{name: "title", label: gettext("Title"), type: :text},
      %{name: "height", label: gettext("Height (px)"), type: :number, min: 160, max: 1200},
      %{name: "caption", label: gettext("Caption"), type: :text}
    ]
  end

  def spec("Headline") do
    [
      %{name: "body", label: gettext("Headline text"), type: :text},
      %{
        name: "stretch",
        label: gettext("Width"),
        type: :select,
        options: stretch_options(),
        help: gettext("How far the headline reaches past the text column.")
      }
    ]
  end

  def spec("CTA") do
    [
      %{name: "body", label: gettext("Button text"), type: :text},
      %{name: "action", label: gettext("Link"), type: :url, placeholder: "https://… or /page"}
    ] ++ cta_style_fields(core_cta_styles())
  end

  def spec("Showcase") do
    [
      %{name: "file_uuid", label: gettext("Picture"), type: :media, media: :image},
      %{name: "src", label: gettext("Or a picture link"), type: :url, placeholder: "https://…"},
      %{name: "alt", label: gettext("Alt text"), type: :text},
      %{name: "side", label: gettext("Picture side"), type: :select, options: side_options()},
      %{name: "tone", label: gettext("Text tone"), type: :select, options: tone_options()},
      %{name: "overlap", label: gettext("Overlap (%)"), type: :number, min: 0, max: 40},
      %{name: "height", label: gettext("Height"), type: :select, options: height_options()},
      %{
        name: "body",
        label: gettext("Text beside the picture"),
        type: :textarea,
        help: gettext("Markdown.")
      }
    ]
  end

  def spec("Note") do
    [
      %{name: "body", label: gettext("Annotated phrase"), type: :text},
      %{name: "note", label: gettext("Note"), type: :textarea}
    ]
  end

  def spec("Gallery") do
    [
      %{name: "height", label: gettext("Height (px)"), type: :number, min: 200, max: 1200},
      %{name: "radius", label: gettext("Radius (px)"), type: :number, min: 120, max: 900},
      %{name: "turns", label: gettext("Turns"), type: :number, min: 1, max: 6},
      %{name: "strands", label: gettext("Strands"), type: :number, min: 1, max: 4},
      %{name: "speed", label: gettext("Seconds per turn"), type: :number, min: 10, max: 600},
      %{name: "motion", label: gettext("Motion"), type: :select, options: motion_options()}
    ]
  end

  # The pictures are the dialog's `inner` (one `<Image>` per line), as a
  # gallery's are; the form edits the layout only.
  def spec("Grid") do
    [
      %{name: "columns", label: gettext("Columns"), type: :number, min: 1, max: 6},
      %{name: "columns_sm", label: gettext("Columns on a phone"), type: :number, min: 1, max: 6},
      %{name: "gap", label: gettext("Gap (e.g. 1rem or 12px)"), type: :text},
      %{name: "ratio", label: gettext("Shape"), type: :select, options: grid_ratio_options()},
      %{name: "fit", label: gettext("Fit"), type: :select, options: grid_fit_options()}
    ]
  end

  def spec(_tag), do: []

  # A core whose CTA lists its styles (`styles/0`) reads `style`, `size` and
  # a banner's `title`; an older one only `primary="true"` (filled) against
  # its outline default. Both are offered from `cta_styles/0`.
  defp cta_style_fields(nil) do
    options =
      for {value, label} <- cta_styles(), value in ["primary", "outline"] do
        {label, if(value == "primary", do: "true", else: "")}
      end

    [%{name: "primary", label: gettext("Style"), type: :radio, options: options}]
  end

  defp cta_style_fields(core_styles) do
    [
      %{
        name: "style",
        label: gettext("Style"),
        type: :radio,
        options: for({value, label} <- cta_styles(), value in core_styles, do: {label, value})
      },
      %{
        name: "size",
        label: gettext("Size"),
        type: :select,
        # Small to large; Medium (no attribute) is the default.
        options: [{gettext("Small"), "sm"}, {gettext("Medium"), ""}, {gettext("Large"), "lg"}]
      },
      %{
        name: "title",
        label: gettext("Banner title"),
        type: :text,
        help: gettext("Shown above the button in the banner style.")
      }
    ]
  end

  @doc """
  Every CTA style the dialog knows, `{value, label}`, in the order it offers
  them. A new core style is one line here; the dialog offers only the ones
  the loaded core lists.
  """
  @spec cta_styles() :: [{String.t(), String.t()}]
  def cta_styles do
    [
      {"primary", gettext("Primary (filled)")},
      {"secondary", gettext("Secondary")},
      {"accent", gettext("Accent")},
      {"outline", gettext("Outline")},
      {"soft", gettext("Soft")},
      {"link", gettext("Text link")},
      {"banner", gettext("Banner")}
    ]
  end

  @doc false
  # The styles the loaded core's CTA renders, or nil for a core that only
  # knows `primary`. The module is swappable (`:cta_component`) for tests.
  @spec core_cta_styles() :: [String.t()] | nil
  def core_cta_styles do
    module =
      Application.get_env(
        :phoenix_kit_publishing,
        :cta_component,
        PhoenixKit.Modules.Shared.Components.CTA
      )

    if Code.ensure_loaded?(module) and function_exported?(module, :styles, 0) do
      Enum.map(module.styles(), &to_string/1)
    end
  rescue
    _ -> nil
  end

  defp default_values("Video"), do: %{"ratio" => ""}
  defp default_values("Embed"), do: %{"height" => "480"}
  defp default_values("Headline"), do: %{"stretch" => "30"}

  # A fresh CTA starts on the first style the dialog offers for this core.
  defp default_values("CTA") do
    case core_cta_styles() do
      nil ->
        %{"primary" => "true"}

      core_styles ->
        %{"style" => first_cta_style(core_styles)}
    end
  end

  defp default_values("Gallery"), do: %{"height" => "520", "radius" => "420", "turns" => "2"}
  defp default_values("Grid"), do: %{"columns" => "3", "gap" => "1rem"}

  defp default_values("Showcase"),
    do: %{"side" => "left", "overlap" => "18", "height" => "medium"}

  defp default_values(_tag), do: %{}

  defp first_cta_style(core_styles) do
    case Enum.find(cta_styles(), fn {value, _label} -> value in core_styles end) do
      {value, _label} -> value
      nil -> ""
    end
  end

  defp ratio_options,
    do: [
      {gettext("Widescreen (16:9)"), ""},
      {"4:3", "4:3"},
      {gettext("Square (1:1)"), "1:1"},
      {gettext("Cinema (21:9)"), "21:9"}
    ]

  defp variant_options,
    do: [
      {gettext("Original"), ""},
      {gettext("Large"), "large"},
      {gettext("Medium"), "medium"},
      {gettext("Small"), "small"}
    ]

  defp align_options,
    do: [
      {gettext("Text column"), ""},
      {gettext("Wide"), "wide"},
      {gettext("Full width"), "full"}
    ]

  defp stretch_options,
    do: [
      {gettext("Text column"), "0"},
      {gettext("A little wider (+15%)"), "15"},
      {gettext("Wide (+30%)"), "30"},
      {gettext("Wider (+50%)"), "50"},
      {gettext("Widest (+100%)"), "100"}
    ]

  defp side_options, do: [{gettext("Left"), "left"}, {gettext("Right"), "right"}]

  defp tone_options,
    do: [
      {gettext("Page"), ""},
      {gettext("Dark"), "dark"},
      {gettext("Light"), "light"},
      {gettext("None"), "none"}
    ]

  defp height_options,
    do: [
      {gettext("Automatic"), ""},
      {gettext("Short"), "short"},
      {gettext("Medium"), "medium"},
      {gettext("Tall"), "tall"}
    ]

  defp grid_ratio_options do
    [
      {gettext("As the pictures are"), ""},
      {gettext("Square (1:1)"), "1/1"},
      {gettext("Landscape (4:3)"), "4/3"},
      {gettext("Wide (16:9)"), "16/9"},
      {gettext("Portrait (3:4)"), "3/4"}
    ]
  end

  defp grid_fit_options,
    do: [{gettext("Fill the shape (crop)"), ""}, {gettext("Whole picture"), "contain"}]

  defp motion_options, do: [{gettext("Drift"), ""}, {gettext("Follow the scroll"), "scroll"}]

  # -- changes ---------------------------------------------------------------

  @doc """
  Takes the form's params (`%{"field" => value}`) into the dialog, with each
  field's error. Checkboxes absent from the params are off.
  """
  @spec change(t(), map()) :: t()
  def change(%{tag: tag} = state, params) when is_map(params) do
    values =
      tag
      |> spec()
      |> Enum.reduce(state.values, fn
        %{type: :checkbox, name: name}, acc ->
          Map.put(acc, name, if(Map.get(params, name) in ["true", "on"], do: "true", else: ""))

        %{type: :media}, acc ->
          acc

        %{name: name}, acc ->
          case Map.fetch(params, name) do
            {:ok, value} when is_binary(value) -> Map.put(acc, name, value)
            _ -> acc
          end
      end)

    %{state | values: values}
    |> put_picture_alts(Map.get(params, "picture_alt"))
    |> validate()
  end

  # Params that are not a map (a client sending `component=x`) change nothing.
  def change(state, _params), do: state

  # ============================================================================
  # Pictures of a Grid or a Gallery (issue #73)
  # ============================================================================

  @picture_tags ~w(Grid Gallery)
  @picture_image_regex ~r/^<Image\s+([^>]*?)\s*\/>$/
  @picture_markdown_regex ~r/^!\[([^\]]*)\]\(([^)\s]+)\)$/

  @doc """
  The pictures of a Grid's or a Gallery's body, one map per picture
  (`:kind` `:image` for an `<Image>` line, `:markdown` for `![alt](url)`),
  in order. `nil` when the body holds anything else (prose, another tag):
  the form then keeps the body exactly as it is and offers no list.
  """
  @spec pictures(t()) :: [map()] | nil
  def pictures(%{tag: tag, inner: inner}) when tag in @picture_tags and is_binary(inner) do
    items =
      inner
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&parse_picture/1)

    if Enum.all?(items, & &1), do: items, else: nil
  end

  def pictures(_state), do: nil

  defp parse_picture(line) do
    cond do
      match = Regex.run(@picture_image_regex, line) ->
        attrs = parse_attrs(Enum.at(match, 1))
        map = Map.new(attrs)
        %{kind: :image, attrs: attrs, file_uuid: map["file_uuid"], alt: map["alt"] || ""}

      match = Regex.run(@picture_markdown_regex, line) ->
        [_, alt, src] = match
        %{kind: :markdown, alt: alt, src: src}

      true ->
        nil
    end
  end

  defp picture_line(%{kind: :image, attrs: attrs, alt: alt}) do
    attrs =
      if List.keymember?(attrs, "alt", 0),
        do: List.keyreplace(attrs, "alt", 0, {"alt", alt}),
        else: attrs ++ [{"alt", alt}]

    attrs
    |> Enum.reject(fn {k, v} -> k == "alt" and blank?(v) end)
    |> Enum.map_join("", fn {k, v} -> ~s( #{k}="#{attr_value(v)}") end)
    |> then(&"<Image#{&1}/>")
  end

  defp picture_line(%{kind: :markdown, alt: alt, src: src}),
    do: "![#{alt |> String.replace(["[", "]", "\n"], "") |> String.trim()}](#{src})"

  defp put_pictures(state, pictures),
    do: %{state | inner: "\n" <> Enum.map_join(pictures, "\n", &picture_line/1) <> "\n"}

  defp put_picture_alts(state, alts) when is_map(alts) do
    case pictures(state) do
      nil ->
        state

      pictures ->
        pictures
        |> Enum.with_index()
        |> Enum.map(fn {picture, i} -> put_alt(picture, Map.get(alts, Integer.to_string(i))) end)
        |> then(&put_pictures(state, &1))
    end
  end

  defp put_picture_alts(state, _alts), do: state

  defp put_alt(picture, alt) when is_binary(alt), do: %{picture | alt: String.slice(alt, 0, 500)}
  defp put_alt(picture, _alt), do: picture

  @doc """
  Moves a picture one place up or down, or removes it. An index outside
  the list, or a body that is not a picture list, changes nothing.
  """
  @spec picture_action(t(), String.t(), term()) :: t()
  def picture_action(state, action, index) do
    with pictures when is_list(pictures) <- pictures(state),
         {i, ""} <- Integer.parse(to_string(index)),
         true <- i >= 0 and i < length(pictures) do
      case action do
        "up" when i > 0 -> put_pictures(state, swap(pictures, i, i - 1))
        "down" when i < length(pictures) - 1 -> put_pictures(state, swap(pictures, i, i + 1))
        "remove" -> state |> put_pictures(List.delete_at(pictures, i)) |> validate()
        _ -> state
      end
    else
      _ -> state
    end
  end

  defp swap(list, a, b) do
    list |> List.replace_at(a, Enum.at(list, b)) |> List.replace_at(b, Enum.at(list, a))
  end

  @doc "Adds `<Image>` lines (picked files) after the pictures there are."
  @spec append_pictures(t(), String.t()) :: t()
  def append_pictures(state, lines) when is_binary(lines) do
    case pictures(%{state | inner: lines}) do
      nil ->
        state

      new ->
        added = for %{kind: :image, file_uuid: uuid} <- new, is_binary(uuid), do: uuid

        state
        |> put_pictures((pictures(state) || []) ++ new)
        |> Map.update(:added_files, added, &(&1 ++ added))
        |> validate()
    end
  end

  @doc "Sets a media field to a picked file (and clears its link alternative)."
  @spec put_media(t(), String.t(), String.t(), String.t() | nil) :: t()
  def put_media(state, field, file_uuid, file_label) do
    values =
      state.values
      |> Map.put(field, file_uuid)
      |> Map.put(link_field(state.tag), "")

    labels = if file_label, do: Map.put(state.labels, field, file_label), else: state.labels

    validate(%{state | values: values, labels: labels, picking: nil})
  end

  @doc "Sets the body the form does not edit (a gallery's pictures)."
  @spec put_inner(t(), String.t()) :: t()
  def put_inner(state, inner) when is_binary(inner), do: %{state | inner: inner}

  @doc "Empties a media field."
  @spec clear_media(t(), String.t()) :: t()
  def clear_media(state, field) do
    validate(%{
      state
      | values: Map.put(state.values, field, ""),
        labels: Map.delete(state.labels, field)
    })
  end

  @doc "The media kind of a field (`:video`, `:image`, `:audio`), or nil."
  @spec media_kind(t(), String.t()) :: :video | :image | :audio | nil
  def media_kind(%{tag: tag}, field) do
    Enum.find_value(spec(tag), fn
      %{name: ^field, type: :media, media: kind} -> kind
      _ -> nil
    end)
  end

  defp link_field("Video"), do: "url"
  defp link_field(_tag), do: "src"

  @doc """
  Validates and, when it passes, normalises the dialog: `{:ok, state}` ready
  for `to_markup/1`, or `{:error, state}` carrying the errors.
  """
  @spec submit(t()) :: {:ok, t()} | {:error, t()}
  def submit(state) do
    state = state |> normalise() |> validate()
    if state.errors == %{}, do: {:ok, state}, else: {:error, state}
  end

  # An uploaded video wins over a link: the link is not written (the form
  # says so while both are there).
  defp normalise(%{tag: "Video", values: values} = state) do
    case {blank?(values["file_uuid"]), Video.classify(values["url"])} do
      {false, _} ->
        %{state | values: Map.put(values, "url", "")}

      {true, {:youtube, _id, url}} ->
        start =
          if blank?(values["start"]),
            do: values["url"] |> Video.start_seconds() |> maybe_to_string(),
            else: values["start"]

        %{state | values: %{values | "url" => url} |> Map.put("start", start || "")}

      {true, {_kind, _id, url}} ->
        %{state | values: %{values | "url" => url}}

      _ ->
        state
    end
  end

  defp normalise(state), do: state

  defp maybe_to_string(nil), do: nil
  defp maybe_to_string(n), do: Integer.to_string(n)

  defp validate(%{tag: tag, values: values} = state) do
    errors =
      tag
      |> spec()
      |> Enum.reduce(%{}, fn field, acc -> check_field(acc, field, values[field.name]) end)
      |> check_component(tag, values)
      |> check_pictures(state)

    %{state | errors: errors}
  end

  defp check_field(acc, %{type: :number, name: name} = field, value) do
    if blank?(value) do
      acc
    else
      case Integer.parse(String.trim(value)) do
        {n, ""} when n >= field.min and n <= field.max ->
          acc

        _ ->
          Map.put(
            acc,
            name,
            gettext("A whole number from %{min} to %{max}.", min: field.min, max: field.max)
          )
      end
    end
  end

  defp check_field(acc, %{type: :url, name: "url"}, _value), do: acc

  # The renderer reads `stretch` as a whole percent from 0 to 100.
  defp check_field(acc, %{name: "stretch"}, value) do
    case Integer.parse(String.trim(value || "")) do
      _ when value in [nil, ""] ->
        acc

      {n, ""} when n in 0..100 ->
        acc

      _ ->
        Map.put(
          acc,
          "stretch",
          gettext("A whole number from %{min} to %{max}.", min: 0, max: 100)
        )
    end
  end

  defp check_field(acc, %{type: :url, name: name}, value) do
    if blank?(value) or link_ok?(value),
      do: acc,
      else: Map.put(acc, name, gettext("Use an https:// link or a path starting with /."))
  end

  defp check_field(acc, _field, _value), do: acc

  defp check_component(errors, "Video", values) do
    cond do
      not blank?(values["file_uuid"]) ->
        errors

      blank?(values["url"]) ->
        Map.put(errors, "url", gettext("Paste a video link or choose an uploaded video."))

      Video.classify(values["url"]) == :error ->
        Map.put(
          errors,
          "url",
          gettext(
            "This link is not a video we can play. Use a YouTube or Vimeo link, or a link to a .mp4, .webm, .ogv or .mov file."
          )
        )

      true ->
        errors
    end
  end

  defp check_component(errors, tag, values) when tag in ~w(Image Audio Showcase) do
    if blank?(values["file_uuid"]) and blank?(values["src"]),
      do: Map.put_new(errors, "src", gettext("Choose a file or paste a link.")),
      else: errors
  end

  defp check_component(errors, "Embed", values) do
    if blank?(values["src"]),
      do: Map.put(errors, "src", gettext("Enter the page to show.")),
      else: errors
  end

  defp check_component(errors, tag, values) when tag in ~w(Headline CTA) do
    if blank?(values["body"]),
      do: Map.put(errors, "body", gettext("This can't be empty.")),
      else: errors
  end

  defp check_component(errors, "Note", values) do
    errors
    |> then(
      &if(blank?(values["body"]),
        do: Map.put(&1, "body", gettext("This can't be empty.")),
        else: &1
      )
    )
    |> then(
      &if(blank?(values["note"]),
        do: Map.put(&1, "note", gettext("This can't be empty.")),
        else: &1
      )
    )
  end

  defp check_component(errors, _tag, _values), do: errors

  defp check_pictures(errors, state) do
    if pictures(state) == [],
      do: Map.put(errors, "pictures", gettext("Add at least one picture.")),
      else: errors
  end

  defp link_ok?(value) do
    value = String.trim(value)

    String.starts_with?(value, ["https://", "http://"]) or
      (String.starts_with?(value, "/") and not String.starts_with?(value, "//"))
  end

  defp blank?(value), do: not is_binary(value) or String.trim(value) == ""

  # -- markup ----------------------------------------------------------------

  @doc """
  The component's markup. An edited component's attributes in the order
  they were written (`order`), then the ones it gains, in the form's order;
  the ones the form does not know as they were; empty values left out.
  """
  @spec to_markup(t()) :: String.t()
  def to_markup(%{tag: tag, values: values} = state) do
    fields = spec(tag)

    # The form's values trimmed and empty ones left out; the attributes it
    # does not know exactly as they were, an empty one included.
    form_attrs =
      fields
      |> Enum.reject(&(&1.name == "body"))
      |> Enum.map(&{&1.name, values[&1.name]})
      |> Enum.reject(fn {_k, v} -> blank?(v) end)
      |> Enum.map(fn {k, v} -> {k, String.trim(v)} end)

    attrs =
      (form_attrs ++ state.extra)
      |> in_written_order(Map.get(state, :order, []))
      |> Enum.map_join("", fn {k, v} -> ~s( #{k}="#{v |> attr_value() |> to_xml(tag)}") end)

    body =
      if Enum.any?(fields, &(&1.name == "body")),
        do: tag |> inner_text(values["body"]) |> to_xml(tag),
        else: state.inner

    write(tag, attrs, body)
  end

  # Stable: attributes the component did not have keep the form's order,
  # after those it had. A name written twice (`extra="a" … extra="b"`) keeps
  # both places: the n-th attribute of a name takes the n-th place written
  # with it.
  defp in_written_order(attrs, []), do: attrs

  defp in_written_order(attrs, order) do
    places =
      order
      |> Enum.with_index()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    last = length(order)

    attrs
    |> Enum.map_reduce(%{}, fn {k, _v} = attr, seen ->
      nth = Map.get(seen, k, 0)
      {{attr, Enum.at(Map.get(places, k, []), nth, last)}, Map.put(seen, k, nth + 1)}
    end)
    |> elem(0)
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  defp write("Showcase", attrs, body), do: "<Showcase#{attrs}>\n#{body}\n</Showcase>"
  defp write(tag, attrs, nil), do: "<#{tag}#{attrs} />"
  defp write(tag, attrs, body), do: "<#{tag}#{attrs}>#{body}</#{tag}>"

  @doc """
  What an insert hands Leaf: the markup as its own block (a trailing line
  break makes Leaf insert a block), a note inline, inside its sentence.
  """
  @spec insert_text(t()) :: String.t()
  def insert_text(%{tag: "Note"} = state), do: to_markup(state)
  def insert_text(state), do: to_markup(state) <> "\n\n"

  # Values sit in double quotes: the renderer's attribute reader ends a value
  # at its own quote and the Note reader accepts only double quotes, so a `"`
  # in the text becomes a typographic one. `<` and `>` would end the tag for
  # the renderer's scanners, and a line break has no place in an attribute.
  defp attr_value(value) do
    value
    |> String.replace(~r/[\r\n]+/, " ")
    |> String.replace("\"", "”")
    |> String.replace(["<", ">"], "")
  end

  # The tags the page renders through its XML parser, which refuses the whole
  # component over a bare `&` or `<`. The others are read by pattern, entities
  # and all, so they keep the text as typed.
  @xml_tags ~w(Headline CTA)

  defp to_xml(text, tag) when tag in @xml_tags do
    text
    |> String.replace(~r/&(?!(?:[A-Za-z]+|#\d+|#x[0-9A-Fa-f]+);)/, "&amp;")
    |> String.replace(~r{<(?![A-Za-z/])}, "&lt;")
  end

  defp to_xml(text, _tag), do: text

  # What the form shows for text `to_xml/2` wrote.
  defp from_xml(text, tag) when tag in @xml_tags and is_binary(text) do
    text
    |> String.replace(~r/&lt;(?![A-Za-z\/])/, "<")
    |> String.replace("&amp;", "&")
  end

  defp from_xml(text, _tag), do: text

  defp inner_text(tag, value) do
    value
    |> to_string()
    |> String.trim()
    |> String.replace("</#{tag}", "&lt;/#{tag}")
  end

  # -- the modal -------------------------------------------------------------

  @doc """
  The modal. `dialog` is the state (nil renders nothing); `hidden` keeps it
  closed while the media picker is open over it.
  """
  attr :dialog, :map, default: nil
  attr :hidden, :boolean, default: false

  def dialog(assigns) do
    assigns =
      assign(assigns,
        fields: if(assigns.dialog, do: spec(assigns.dialog.tag), else: []),
        pictures: assigns.dialog && pictures(assigns.dialog),
        source: assigns.dialog && video_source(assigns.dialog)
      )

    # Closed (Cancel, Insert, Esc) the form leaves the page, and focus with
    # it, to the body: it goes back to the text being written. Leaf shows one
    # surface per mode (visual and hybrid, Markdown, HTML) and hides the
    # others, which cannot take focus, so the shown one ends up with it.
    ~H"""
    <.modal
      :if={@dialog}
      id="component-dialog"
      show={not @hidden}
      on_close="component_dialog_cancel"
      max_width="lg"
      phx-remove={
        JS.focus(
          to:
            "#content-editor-visual, #content-editor-markdown-textarea, #content-editor-html-textarea"
        )
      }
    >
      <:title>{title(@dialog)}</:title>
      <form
        id="component-dialog-form"
        phx-change="component_dialog_change"
        phx-submit="component_dialog_submit"
        class="space-y-3"
        data-component={@dialog.tag}
      >
        <.field :for={field <- @fields} field={field} dialog={@dialog} />

        <.picture_list :if={@pictures} pictures={@pictures} error={@dialog.errors["pictures"]} />

        <div
          :if={@dialog.tag == "CTA"}
          id="component-dialog-cta-preview"
          class="rounded-lg border border-base-300 bg-base-200/50 p-3 text-center"
        >
          <%!-- The banner style is a panel with its title beside the
            button, as core's CTA draws it. --%>
          <div
            :if={@dialog.values["style"] == "banner"}
            class="rounded-box bg-primary/10 px-4 py-3 flex flex-wrap items-center justify-between gap-3 text-start"
            data-cta-style="banner"
          >
            <span
              :if={(@dialog.values["title"] || "") |> String.trim() != ""}
              class="min-w-0 font-semibold text-base-content wrap-anywhere"
            >
              {@dialog.values["title"]}
            </span>
            <span class={["btn pointer-events-none max-w-full h-auto whitespace-normal wrap-anywhere" | cta_preview_classes(@dialog.values)]}>
              {cta_preview_text(@dialog.values["body"])}
            </span>
          </div>
          <span
            :if={@dialog.values["style"] != "banner"}
            class={["btn pointer-events-none max-w-full h-auto whitespace-normal wrap-anywhere" | cta_preview_classes(@dialog.values)]}
          >
            {cta_preview_text(@dialog.values["body"])}
          </span>
        </div>

        <div
          :if={@source}
          id="component-dialog-preview"
          class="rounded-lg border border-base-300 bg-base-200/50 p-3 text-sm"
        >
          <div class="flex items-center gap-2 text-base-content/80">
            <.icon name="hero-video-camera" class="size-4" />
            <span>{source_label(@source)}</span>
          </div>
          <video
            :if={match?({:upload, _}, @source)}
            src={elem(@source, 1)}
            controls
            preload="metadata"
            class="mt-2 max-h-48 w-full rounded"
          >
          </video>
        </div>

        <p :if={@dialog.mode == :edit and @dialog.extra != []} class="text-xs text-base-content/60">
          {gettext("Other attributes are kept as they are: %{names}",
            names: Enum.map_join(@dialog.extra, ", ", &elem(&1, 0))
          )}
        </p>

        <div class="modal-action">
          <button type="button" class="btn btn-ghost" phx-click="component_dialog_cancel">
            {gettext("Cancel")}
          </button>
          <button type="submit" class="btn btn-primary" id="component-dialog-submit">
            {if @dialog.mode == :edit, do: gettext("Update"), else: gettext("Insert")}
          </button>
        </div>
      </form>
    </.modal>
    """
  end

  attr :pictures, :list, required: true
  attr :error, :string, default: nil

  # A Grid's or a Gallery's pictures: order, alt text, remove, add more.
  defp picture_list(assigns) do
    assigns = assign(assigns, :last, length(assigns.pictures) - 1)

    ~H"""
    <fieldset id="component-dialog-pictures" class="space-y-2">
      <legend class="text-sm font-medium mb-1">{gettext("Pictures")}</legend>
      <div
        :for={{picture, i} <- Enum.with_index(@pictures)}
        id={"component-dialog-picture-#{i}"}
        class="flex items-center gap-2 rounded-lg border border-base-300 p-2"
      >
        <img
          :if={thumb = picture_thumb(picture)}
          src={thumb}
          alt=""
          class="size-12 shrink-0 rounded object-cover bg-base-200"
          loading="lazy"
        />
        <div :if={!picture_thumb(picture)} class="size-12 shrink-0 rounded bg-base-200" />
        <input
          type="text"
          name={"component[picture_alt][#{i}]"}
          value={picture.alt}
          placeholder={gettext("Alt text (what the picture shows)")}
          aria-label={gettext("Alt text of picture %{n}", n: i + 1)}
          class="input input-sm input-bordered min-w-0 flex-1"
          phx-debounce="300"
        />
        <button
          type="button"
          class="btn btn-ghost btn-xs btn-square"
          phx-click="component_dialog_picture"
          phx-value-action="up"
          phx-value-index={i}
          disabled={i == 0}
          aria-label={gettext("Move picture %{n} up", n: i + 1)}
        >
          <.icon name="hero-arrow-up" class="size-4" />
        </button>
        <button
          type="button"
          class="btn btn-ghost btn-xs btn-square"
          phx-click="component_dialog_picture"
          phx-value-action="down"
          phx-value-index={i}
          disabled={i == @last}
          aria-label={gettext("Move picture %{n} down", n: i + 1)}
        >
          <.icon name="hero-arrow-down" class="size-4" />
        </button>
        <button
          type="button"
          class="btn btn-ghost btn-xs btn-square text-error"
          phx-click="component_dialog_picture"
          phx-value-action="remove"
          phx-value-index={i}
          aria-label={gettext("Remove picture %{n}", n: i + 1)}
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
      <p :if={@error} class="text-xs text-error">{@error}</p>
      <button
        type="button"
        id="component-dialog-add-pictures"
        class="btn btn-sm btn-outline gap-1"
        phx-click="component_dialog_add_pictures"
      >
        <.icon name="hero-plus" class="size-4" />
        {gettext("Add pictures")}
      </button>
    </fieldset>
    """
  end

  defp picture_thumb(%{kind: :image, file_uuid: uuid}) when is_binary(uuid),
    do: Helpers.featured_image_preview_url(uuid)

  defp picture_thumb(%{kind: :markdown, src: "http" <> _ = src}), do: src
  defp picture_thumb(_picture), do: nil

  attr :field, :map, required: true
  attr :dialog, :map, required: true

  defp field(%{field: %{type: :media}} = assigns) do
    assigns =
      assign(assigns,
        value: assigns.dialog.values[assigns.field.name],
        file_label: assigns.dialog.labels[assigns.field.name]
      )

    ~H"""
    <div class="space-y-1" data-field={@field.name}>
      <span class="label-text text-sm font-medium">{@field.label}</span>
      <div class="flex flex-wrap items-center gap-2">
        <span
          :if={@value not in [nil, ""]}
          class="badge badge-ghost max-w-full min-w-0"
          title={@file_label || @value}
          data-media-label
        >
          <span class="min-w-0 truncate">{@file_label || @value}</span>
        </span>
        <button
          type="button"
          class="btn btn-sm btn-outline"
          phx-click="component_dialog_pick_media"
          phx-value-field={@field.name}
          id={"component-dialog-pick-#{@field.name}"}
        >
          <.icon name="hero-photo" class="size-4" />
          {gettext("Choose from media library")}
        </button>
        <button
          :if={@value not in [nil, ""]}
          type="button"
          class="btn btn-sm btn-ghost"
          phx-click="component_dialog_clear_media"
          phx-value-field={@field.name}
        >
          {gettext("Remove")}
        </button>
      </div>
    </div>
    """
  end

  defp field(%{field: %{type: :radio}} = assigns) do
    ~H"""
    <fieldset class="space-y-1" data-field={@field.name}>
      <legend class="label-text text-sm font-medium">{@field.label}</legend>
      <div class="flex flex-wrap gap-4">
        <label :for={{label, value} <- @field.options} class="flex items-center gap-2 text-sm">
          <input
            type="radio"
            class="radio radio-sm"
            name={"component[#{@field.name}]"}
            value={value}
            checked={(@dialog.values[@field.name] || "") == value}
          />
          {label}
        </label>
      </div>
    </fieldset>
    """
  end

  defp field(%{field: %{type: :checkbox}} = assigns) do
    ~H"""
    <label class="flex items-center gap-2 text-sm" data-field={@field.name}>
      <input type="hidden" name={"component[#{@field.name}]"} value="false" />
      <input
        type="checkbox"
        class="checkbox checkbox-sm"
        name={"component[#{@field.name}]"}
        value="true"
        checked={@dialog.values[@field.name] == "true"}
      />
      {@field.label}
    </label>
    """
  end

  defp field(assigns) do
    assigns =
      assign(assigns,
        value: assigns.dialog.values[assigns.field.name] || "",
        error: assigns.dialog.errors[assigns.field.name],
        note: field_note(assigns.dialog, assigns.field.name),
        id: "component-dialog-field-#{assigns.field.name}"
      )

    ~H"""
    <div class="space-y-1" data-field={@field.name}>
      <label for={@id} class="label-text text-sm font-medium">{@field.label}</label>
      <%= case @field.type do %>
        <% :textarea -> %>
          <textarea
            id={@id}
            name={"component[#{@field.name}]"}
            rows="4"
            class={["textarea textarea-bordered w-full", @error && "textarea-error"]}
          >{@value}</textarea>
        <% :select -> %>
          <select
            id={@id}
            name={"component[#{@field.name}]"}
            class="select select-bordered w-full"
          >
            <option
              :for={{label, value} <- options_with(@field.options, @value)}
              value={value}
              selected={value == @value}
            >
              {label}
            </option>
          </select>
        <% type -> %>
          <input
            id={@id}
            type={if type == :number, do: "number", else: "text"}
            inputmode={if type == :url, do: "url"}
            name={"component[#{@field.name}]"}
            value={@value}
            placeholder={@field[:placeholder]}
            phx-debounce="300"
            class={["input input-bordered w-full", @error && "input-error"]}
          />
      <% end %>
      <p :if={@error} class="text-xs text-error" data-error={@field.name}>{@error}</p>
      <p :if={@note} class="text-xs text-warning" data-note={@field.name}>{@note}</p>
      <p :if={!@error && @field[:help]} class="text-xs text-base-content/60">{@field.help}</p>
    </div>
    """
  end

  # A Video with both an uploaded file and a link writes the file only.
  defp field_note(%{tag: "Video", values: values}, "url") do
    if not blank?(values["file_uuid"]) and not blank?(values["url"]),
      do: gettext("An uploaded video is chosen, so this link will not be saved.")
  end

  defp field_note(_dialog, _field), do: nil

  # A value written by hand that the select does not list (`stretch="20"`)
  # stays selectable, so opening the form never changes it.
  defp options_with(options, value) do
    if value in [nil, ""] or Enum.any?(options, fn {_l, v} -> v == value end),
      do: options,
      else: options ++ [{value, value}]
  end

  defp cta_preview_classes(values) do
    style =
      case values do
        %{"style" => style} when is_binary(style) and style != "" -> style
        %{"primary" => "true"} -> "primary"
        _ -> "outline"
      end

    size =
      case values["size"] do
        "sm" -> "btn-sm"
        "lg" -> "btn-lg"
        _ -> nil
      end

    [cta_style_class(style), size]
  end

  defp cta_style_class("secondary"), do: "btn-secondary"
  defp cta_style_class("accent"), do: "btn-accent"
  defp cta_style_class("outline"), do: "btn-outline"
  defp cta_style_class("soft"), do: "btn-soft btn-primary"
  defp cta_style_class("link"), do: "btn-link"
  defp cta_style_class(_primary_or_banner), do: "btn-primary"

  defp cta_preview_text(body) do
    case String.trim(body || "") do
      "" -> gettext("Button text")
      text -> text
    end
  end

  # What the Video dialog will insert, for the preview line.
  defp video_source(%{tag: "Video", values: values}) do
    file_uuid = values["file_uuid"]

    if is_binary(file_uuid) and Shared.uuid_format?(file_uuid) do
      {:upload, URLSigner.signed_url(String.downcase(file_uuid), "original")}
    else
      with :error <- Video.classify(values["url"]), do: nil
    end
  rescue
    _ -> nil
  end

  defp video_source(_dialog), do: nil

  defp source_label({:upload, _}), do: gettext("Uploaded video file")
  defp source_label({:youtube, id, _}), do: gettext("YouTube video %{id}", id: id)
  defp source_label({:vimeo, id, _}), do: gettext("Vimeo video %{id}", id: id)
  defp source_label({:file, _, _}), do: gettext("Video file")
end
