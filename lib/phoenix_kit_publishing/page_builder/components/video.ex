defmodule PhoenixKit.Modules.Publishing.PageBuilder.Components.Video do
  @moduledoc """
  The `<Video>` PHK component as publishing renders it:

      <Video url="https://www.youtube.com/watch?v=dQw4w9WgXcQ" caption="The talk" />
      <Video url="https://vimeo.com/76979871" />
      <Video url="https://cdn.example.com/clip.mp4" />
      <Video file_uuid="0198…" caption="Uploaded clip" />

  YouTube (`url` or `video_id`) goes to core's
  `PhoenixKit.Modules.Shared.Components.Video` untouched, so a YouTube post
  renders exactly as before. Publishing adds three sources core's component
  does not know, each of which used to render core's "Unable to load video"
  box:

    * **Vimeo** (`vimeo.com/<id>`, `vimeo.com/<id>/<hash>` for an unlisted
      video, `player.vimeo.com/video/<id>`): the Vimeo player in an iframe,
      with `dnt=1`.
    * **An uploaded file** (`file_uuid`): a native `<video controls>` on the
      file's signed kit URL, the way `<Audio>` plays its file.
    * **A direct file URL** (`http(s)://…` or root-relative, whose path
      ends in `.mp4`, `.webm`, `.ogv`, `.ogg`, `.mov` or `.m4v`; a query or
      fragment may follow): a native `<video>`.

  A URL holding a backslash, whitespace or a control character is refused
  whatever it looks like: a browser reads `/\\host` (and `/` + tab + `/host`)
  as `//host`, another site.

  `file_uuid` wins over `url`. The caption is the `caption` attribute or the
  block body (`<Video url="…">Caption</Video>`). `ratio` (`16:9`, `4:3`,
  `1:1`, `21:9`) shapes the Vimeo frame as it shapes YouTube's; `autoplay`,
  `muted`, `loop` and `start` apply to a file and to Vimeo (`start` on a
  file is a media fragment, `#t=<seconds>`, on its address). Every element
  and attribute emitted is in the sanitiser's page profile (`video`,
  `iframe` with `allow`/`allowfullscreen`).

  `classify/1` is the same reading of a URL, for the editor's Video dialog:
  it validates what the writer pasted and normalises it before it is
  inserted, so what the dialog accepts is exactly what this renders.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitPublishing.Gettext

  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Shared.Components.Video, as: CoreVideo
  alias PhoenixKit.Modules.Storage.URLSigner

  @youtube_hosts ~w(youtube.com www.youtube.com m.youtube.com music.youtube.com)
  @youtube_short_hosts ~w(youtu.be)
  @vimeo_hosts ~w(vimeo.com www.vimeo.com player.vimeo.com)
  @file_extensions ~w(.mp4 .webm .ogv .ogg .mov .m4v)

  @typedoc "What a video URL points at, as `classify/1` reads it."
  @type source ::
          {:youtube, String.t(), String.t()}
          | {:vimeo, String.t(), String.t()}
          | {:file, String.t(), String.t()}

  @spec render(map()) :: Phoenix.LiveView.Rendered.t()
  def render(assigns) do
    attributes = assigns[:attributes] || %{}

    case render_source(attributes) do
      {:upload, src} -> render_file(assigns, src, attributes)
      {:file, src} -> render_file(assigns, src, attributes)
      {:vimeo, embed} -> render_vimeo(assigns, embed, attributes)
      :core -> CoreVideo.render(assigns)
    end
  end

  @doc """
  Reads a pasted video URL: `{:youtube, id, url}`, `{:vimeo, id, url}` or
  `{:file, url, url}` with the URL normalised (a YouTube link of any shape
  becomes `https://www.youtube.com/watch?v=<id>`, a Vimeo one
  `https://vimeo.com/<id>`), or `:error` for anything this component cannot
  play.

      iex> Video.classify("https://youtu.be/dQw4w9WgXcQ")
      {:youtube, "dQw4w9WgXcQ", "https://www.youtube.com/watch?v=dQw4w9WgXcQ"}
  """
  @spec classify(term()) :: source() | :error
  def classify(url) when is_binary(url) do
    url = String.trim(url)

    cond do
      url == "" -> :error
      unsafe_characters?(url) -> :error
      root_relative?(url) -> classify_path(url)
      true -> classify_absolute(url)
    end
  end

  def classify(_url), do: :error

  @doc """
  The start offset a YouTube URL carries (`t=90`, `t=1m30s`, `start=90`), in
  seconds, or nil. The dialog moves it into the `start` attribute, which is
  what the player reads.
  """
  @spec start_seconds(String.t()) :: non_neg_integer() | nil
  def start_seconds(url) when is_binary(url) do
    with %URI{query: query} when is_binary(query) <- URI.parse(String.trim(url)),
         params = URI.decode_query(query),
         seconds when is_integer(seconds) <-
           parse_offset(params["t"]) || parse_offset(params["start"]) do
      seconds
    else
      _ -> nil
    end
  end

  def start_seconds(_url), do: nil

  # -- sources ---------------------------------------------------------------

  defp render_source(attributes) do
    file_uuid = Map.get(attributes, "file_uuid")

    if is_binary(file_uuid) and Shared.uuid_format?(file_uuid) do
      {:upload, URLSigner.signed_url(String.downcase(file_uuid), "original")}
    else
      case classify(Map.get(attributes, "url")) do
        {:vimeo, _id, url} -> {:vimeo, vimeo_embed_url(url, attributes)}
        {:file, url, _} -> {:file, url}
        # YouTube, a `video_id`, or nothing usable: core's component, which
        # draws its own "Unable to load video" box for the last.
        _ -> :core
      end
    end
  end

  # A backslash, whitespace or a control character anywhere: a browser
  # drops tabs and newlines and reads `\` as `/`, so `/\evil.example/a.mp4`
  # or `/<tab>/evil.example/a.mp4` would load from another site.
  defp unsafe_characters?(url), do: Regex.match?(~r/[\\\s\x00-\x1F\x7F]/u, url)

  # `/path`, never `//host` (a protocol-relative link to another site).
  defp root_relative?("/" <> rest), do: not String.starts_with?(rest, "/")
  defp root_relative?(_url), do: false

  # Only the path decides: `/clip.mp4?x=1` and `/clip.mp4#t=5` are files,
  # `/clip.html?name=clip.mp4` is not.
  defp classify_path(url) do
    case URI.parse(url) do
      %URI{scheme: nil, host: nil, path: path} ->
        if file_path?(path), do: {:file, url, url}, else: :error

      _ ->
        :error
    end
  end

  defp classify_absolute(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["http", "https"] and is_binary(host) ->
        classify_host(String.downcase(host), uri, url)

      _ ->
        :error
    end
  end

  defp classify_host(host, uri, url) do
    cond do
      host in @youtube_short_hosts -> youtube(first_segment(uri.path))
      host in @youtube_hosts -> youtube(youtube_id(uri))
      host in @vimeo_hosts -> vimeo(uri)
      file_path?(uri.path) -> {:file, url, url}
      true -> :error
    end
  end

  defp youtube(id) when is_binary(id) do
    if Regex.match?(~r/^[A-Za-z0-9_-]{6,20}$/, id),
      do: {:youtube, id, "https://www.youtube.com/watch?v=" <> id},
      else: :error
  end

  defp youtube(_id), do: :error

  # watch?v=, /embed/<id>, /shorts/<id>, /live/<id>, /v/<id>.
  defp youtube_id(%URI{path: path, query: query}) do
    segments = String.split(path || "", "/", trim: true)

    case segments do
      [kind, id | _] when kind in ~w(embed shorts live v) -> id
      _ -> query && URI.decode_query(query)["v"]
    end
  end

  # vimeo.com/<id>, vimeo.com/<id>/<hash> (an unlisted video),
  # vimeo.com/channels/<c>/<id>, /groups/<g>/videos/<id>,
  # /showcase/<n>/video/<id>, /album/<n>/video/<id>,
  # player.vimeo.com/video/<id>?h=<hash>. A path hash exists only in the
  # `<id>/<hash>` form; elsewhere the video is the LAST number in the path
  # (a showcase's or channel's own number comes before it) and a hash only
  # comes as `h=`.
  defp vimeo(%URI{path: path, query: query}) do
    segments = String.split(path || "", "/", trim: true)
    query_hash = query && URI.decode_query(query)["h"]

    case segments do
      [id, path_hash] ->
        if numeric?(id),
          do: vimeo_ok(id, vimeo_hash(path_hash) || vimeo_hash(query_hash)),
          else: vimeo_last(segments, query_hash)

      _ ->
        vimeo_last(segments, query_hash)
    end
  end

  defp vimeo_last(segments, query_hash) do
    case segments |> Enum.filter(&numeric?/1) |> List.last() do
      nil -> :error
      id -> vimeo_ok(id, vimeo_hash(query_hash))
    end
  end

  defp numeric?(segment), do: Regex.match?(~r/^\d+$/, segment)

  defp vimeo_hash(hash) when is_binary(hash) do
    if Regex.match?(~r/^[0-9a-f]{6,20}$/, hash), do: hash
  end

  defp vimeo_hash(_hash), do: nil

  defp vimeo_ok(id, nil), do: {:vimeo, id, "https://vimeo.com/" <> id}
  defp vimeo_ok(id, hash), do: {:vimeo, id, "https://vimeo.com/" <> id <> "/" <> hash}

  defp vimeo_embed_url(url, attributes) do
    [id | rest] = url |> String.replace_prefix("https://vimeo.com/", "") |> String.split("/")

    params =
      [
        {"h", List.first(rest)},
        {"dnt", "1"},
        {"autoplay", flag(attributes, "autoplay")},
        {"muted", flag(attributes, "muted")},
        {"loop", flag(attributes, "loop")}
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    fragment =
      case parse_offset(Map.get(attributes, "start")) do
        nil -> ""
        seconds -> "#t=#{seconds}s"
      end

    "https://player.vimeo.com/video/" <> id <> "?" <> URI.encode_query(params) <> fragment
  end

  defp flag(attributes, key), do: if(truthy?(Map.get(attributes, key)), do: "1")

  defp first_segment(path),
    do: path |> to_string() |> String.split("/", trim: true) |> List.first()

  defp file_path?(path) when is_binary(path) do
    String.downcase(Path.extname(path)) in @file_extensions
  end

  defp file_path?(_path), do: false

  defp parse_offset(nil), do: nil

  defp parse_offset(value) when is_binary(value) do
    value = String.trim(value)

    case Integer.parse(value) do
      {n, ""} when n >= 0 ->
        n

      _ ->
        case Regex.run(~r/^(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?$/, value) do
          [match | parts] when match != "" ->
            [h, m, s] = parts |> Enum.concat(["", "", ""]) |> Enum.take(3) |> Enum.map(&to_int/1)
            h * 3600 + m * 60 + s

          _ ->
            nil
        end
    end
  end

  defp parse_offset(_value), do: nil

  defp to_int(""), do: 0
  defp to_int(digits), do: String.to_integer(digits)

  defp truthy?(value) when is_binary(value),
    do: String.downcase(String.trim(value)) in ["true", "1", "yes", "on"]

  defp truthy?(_value), do: false

  defp caption(assigns, attributes) do
    [Map.get(attributes, "caption"), assigns[:content]]
    |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))
  end

  defp ratio_class(attributes) do
    case Map.get(attributes, "ratio") do
      "4:3" -> "aspect-[4/3]"
      "1:1" -> "aspect-square"
      "21:9" -> "aspect-[21/9]"
      _ -> "aspect-video"
    end
  end

  # -- markup ----------------------------------------------------------------

  defp render_file(assigns, src, attributes) do
    assigns =
      assigns
      |> assign(:src, with_start(src, parse_offset(Map.get(attributes, "start"))))
      |> assign(:caption, caption(assigns, attributes))
      |> assign(:autoplay, truthy?(Map.get(attributes, "autoplay")))
      # A browser only autoplays a muted video, so autoplay implies muted.
      |> assign(
        :muted,
        truthy?(Map.get(attributes, "muted")) or truthy?(Map.get(attributes, "autoplay"))
      )
      |> assign(:loop, truthy?(Map.get(attributes, "loop")))

    ~H"""
    <figure class="phk-video my-6 space-y-4">
      <video
        src={@src}
        controls
        preload="metadata"
        playsinline
        autoplay={@autoplay}
        muted={@muted}
        loop={@loop}
        class="w-full rounded-2xl shadow-xl bg-base-200"
      >
        {gettext("Your browser does not support the video element.")}
      </video>
      <figcaption :if={@caption} class="text-sm text-base-content/70 text-center">
        {@caption}
      </figcaption>
    </figure>
    """
  end

  # `start` on a file: a media fragment (`#t=<seconds>`), which every
  # browser's player seeks to. It replaces a fragment the address had.
  defp with_start(src, seconds) when is_integer(seconds) and seconds > 0 do
    [base | _] = String.split(src, "#", parts: 2)
    base <> "#t=" <> Integer.to_string(seconds)
  end

  defp with_start(src, _seconds), do: src

  defp render_vimeo(assigns, embed, attributes) do
    assigns =
      assigns
      |> assign(:embed, embed)
      |> assign(:caption, caption(assigns, attributes))
      |> assign(:ratio_class, ratio_class(attributes))

    ~H"""
    <div class="phk-video space-y-4">
      <div class={[
        "relative w-full overflow-hidden rounded-2xl shadow-xl bg-base-200",
        @ratio_class
      ]}>
        <iframe
          src={@embed}
          class="absolute inset-0 h-full w-full"
          title={gettext("Vimeo video")}
          allow="autoplay; fullscreen; picture-in-picture"
          allowfullscreen
          loading="lazy"
        ></iframe>
      </div>
      <p :if={@caption} class="text-sm text-base-content/70 text-center">
        {@caption}
      </p>
    </div>
    """
  end
end
