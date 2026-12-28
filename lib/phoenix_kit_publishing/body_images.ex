defmodule PhoenixKit.Modules.Publishing.BodyImages do
  @moduledoc """
  Pictures pasted or dropped into a post's body (issue #73), stored in the
  media library so the body holds an `<Image file_uuid="…"/>`.

  Before this, Leaf put a pasted picture into the body as an inline
  `data:` image, which the public page's cleaner removes: the picture was
  in the editor and nowhere else.

  Two ways in, one set of checks:

    * `store_data_url/3` — Leaf's `{:leaf_paste_image, …}` (a paste, or a
      drop of one picture onto the text), whose bytes arrive base64-encoded
      in the event. Capped at `max_bytes/0` decoded, the encoded length
      checked before decoding.
    * `store_path/3` — a file of the editor's drop area (a LiveView upload,
      chunked, any number of pictures).

  Only a picture the browser shows is taken, by its bytes, never by its
  name or the type the browser claims (`PhoenixKit.Modules.Storage.Sniff`):
  PNG, JPEG, GIF, WebP and AVIF. An SVG (which can carry script), a
  renamed file of another kind and HEIC/TIFF (which browsers do not paint)
  are refused. Storing goes through `Storage.store_file_in_buckets/7`, the
  media picker's own upload path, which queues the variants instead of
  making them in the caller's process.
  """

  alias PhoenixKit.Modules.Storage
  alias PhoenixKit.Modules.Storage.Sniff
  alias PhoenixKit.Users.Auth

  @max_bytes 5 * 1024 * 1024
  @max_upload_bytes 20 * 1024 * 1024
  @formats [:png, :jpeg, :gif, :webp, :avif]
  @extensions %{png: "png", jpeg: "jpg", gif: "gif", webp: "webp", avif: "avif"}

  @type error :: :too_large | :not_an_image | :invalid | :no_user | :storage_failed

  @doc "The largest picture taken through a paste, decoded (5 MiB)."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  The largest picture taken through the drop area (20 MiB): an upload is
  sent in chunks, so it can be larger than a paste.
  """
  @spec max_upload_bytes() :: pos_integer()
  def max_upload_bytes, do: @max_upload_bytes

  @doc "The file extensions the drop area accepts (its `accept`)."
  @spec accept() :: [String.t()]
  def accept, do: ~w(.png .jpg .jpeg .gif .webp .avif)

  @doc """
  Stores a pasted picture given as a `data:` URL. `{:ok, file_uuid}` or
  `{:error, reason}`; nothing is stored on an error.
  """
  @spec store_data_url(term(), term(), term()) :: {:ok, String.t()} | {:error, error()}
  def store_data_url(data_url, name, user_uuid)
      when is_binary(data_url) and is_binary(user_uuid) do
    with {:ok, encoded} <- base64_part(data_url),
         :ok <- encoded_size(encoded),
         {:ok, bytes} <- decode(encoded),
         :ok <- size(byte_size(bytes), @max_bytes) do
      with_temp_file(bytes, &store_path(&1, name, user_uuid, @max_bytes))
    end
  end

  def store_data_url(_data_url, _name, nil), do: {:error, :no_user}
  def store_data_url(_data_url, _name, _user_uuid), do: {:error, :invalid}

  @doc """
  Stores the picture at `path` (an upload's temporary file). `name` is the
  file's name as the writer's computer had it; only its stem is kept.
  """
  @spec store_path(Path.t(), term(), term(), pos_integer()) ::
          {:ok, String.t()} | {:error, error()}
  def store_path(path, name, user_uuid, max \\ @max_upload_bytes)

  def store_path(path, name, user_uuid, max) when is_binary(user_uuid) do
    with {:ok, %{size: size}} <- File.stat(path),
         :ok <- size(size, max),
         {:ok, format} <- picture_format(path) do
      store(path, format, name, user_uuid)
    else
      {:error, reason} when reason in [:too_large, :not_an_image] -> {:error, reason}
      _ -> {:error, :invalid}
    end
  end

  def store_path(_path, _name, _user_uuid, _max), do: {:error, :no_user}

  defp base64_part("data:" <> rest) do
    case String.split(rest, ",", parts: 2) do
      [meta, encoded] ->
        if String.ends_with?(meta, ";base64"), do: {:ok, encoded}, else: {:error, :invalid}

      _ ->
        {:error, :invalid}
    end
  end

  defp base64_part(_other), do: {:error, :invalid}

  # Base64 is 4 characters for 3 bytes: refuse before decoding what could
  # only decode to more than the cap.
  defp encoded_size(encoded) do
    if byte_size(encoded) > div(@max_bytes * 4, 3) + 4, do: {:error, :too_large}, else: :ok
  end

  defp decode(encoded) do
    case Base.decode64(encoded, ignore: :whitespace) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, :invalid}
    end
  end

  defp size(bytes, max) when bytes > max, do: {:error, :too_large}
  defp size(0, _max), do: {:error, :invalid}
  defp size(_bytes, _max), do: :ok

  defp picture_format(path) do
    case Sniff.sniff(path) do
      {:ok, %{format: format}} when format in @formats -> {:ok, format}
      _ -> {:error, :not_an_image}
    end
  end

  defp store(path, format, name, user_uuid) do
    ext = Map.fetch!(@extensions, format)

    case Storage.store_file_in_buckets(
           path,
           "image",
           user_uuid,
           Auth.calculate_file_hash(path),
           ext,
           file_name(name, ext),
           mime_type: Sniff.mime(format)
         ) do
      # The same bytes again: core answers the row it has, which may be in the
      # trash (a 404 for readers, pruned later). It is wanted again.
      {:ok, file, :duplicate} -> {:ok, Storage.revive_duplicate(file).uuid}
      {:ok, file} -> {:ok, file.uuid}
      {:error, _reason} -> {:error, :storage_failed}
    end
  rescue
    _ -> {:error, :storage_failed}
  end

  # The stem of the name the browser gave, with the extension of what the
  # bytes are.
  defp file_name(name, ext) when is_binary(name) do
    stem =
      name
      |> Path.basename()
      |> Path.rootname()
      |> String.replace(~r/[^\p{L}\p{N} ._-]/u, "")
      |> String.trim()
      |> String.slice(0, 100)

    if stem == "", do: "image.#{ext}", else: "#{stem}.#{ext}"
  end

  defp file_name(_name, ext), do: "image.#{ext}"

  defp with_temp_file(bytes, fun) do
    # Unpredictable name, created EXCLUSIVELY: `File.write!/2` alone follows
    # a pre-planted symlink at a guessable path (unique_integer is node-local
    # and sequential), overwriting another file with attacker-influenced
    # bytes; [:exclusive] refuses to open anything that already exists.
    path =
      Path.join(
        System.tmp_dir!(),
        "pk-publishing-paste-#{Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)}"
      )

    try do
      :ok = File.write!(path, bytes, [:exclusive])
      fun.(path)
    after
      File.rm(path)
    end
  end
end
