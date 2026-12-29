defmodule PhoenixKit.Modules.Publishing.Errors do
  @moduledoc """
  Central mapping from error atoms (returned by the Publishing module's
  public API) to translated human-readable strings.

  Keeping the API layer locale-agnostic means callers and integration
  consumers can pattern-match on atoms and decide their own presentation.
  Anything user-facing (flash messages, error banners) goes through
  `message/1` which wraps each mapping in `gettext/1` using the
  `PhoenixKitPublishing.Gettext` backend.

  ## Supported reason shapes

    * plain atoms — `:not_found`, `:slug_already_exists`, `:title_required`,
      `:invalid_mode`, `:no_published_version`, etc.
    * tagged tuples — `{:ai_translation_failed, reason}`,
      `{:ai_extract_failed, reason}`, `{:ai_request_failed, reason}`,
      `{:source_post_read_failed, reason}`, `{:publish_failed, reason}`,
      `{:has_posts, count}`
    * strings — passed through unchanged (legacy / interpolated messages)
    * `%Ecto.Changeset{}` — a humanized, two-error-capped summary of its
      field errors (defensive: changesets are normally normalized to atoms
      upstream, but if one reaches the UI it must not render as a struct)
    * unknown reasons — rendered as `"Unexpected error: <inspect>"` via
      gettext so nothing ever silently surfaces a raw struct

  ## Log-safe error inspection

  `truncate_for_log/2` is the canonical way to render an opaque error
  reason inside `Logger.*` calls that target external HTTP responses or
  large AI payloads. It coerces the value to a string via `inspect/1`
  and clips it to a fixed character budget so a runaway response body
  never floods the logs.

  ## Example

      iex> PhoenixKit.Modules.Publishing.Errors.message(:not_found)
      "Not found"

      iex> PhoenixKit.Modules.Publishing.Errors.message({:ai_translation_failed, :timeout})
      "AI translation failed: :timeout"
  """

  use Gettext, backend: PhoenixKitPublishing.Gettext

  alias PhoenixKit.Modules.Publishing.Groups
  alias PhoenixKitWeb.Components.Core.Input

  @max_log_bytes 500

  @typedoc "Atoms returned by Publishing's public API on error."
  @type error_atom ::
          :already_exists
          | :cache_miss
          | :category_not_found
          | :invalid_published_at
          | :schedule_in_past
          | :slot_taken
          | :already_live
          | :cannot_delete_live
          | :category_cycle
          | :comments_unavailable
          | :conflicts_with_post_slug
          | :conflicts_with_previous_slug
          | :content_copy_failed
          | :db_update_failed
          | :destination_exists
          | :group_not_active
          | :group_not_found
          | :invalid_content
          | :invalid_format
          | :invalid_mode
          | :scheduled_posts
          | :invalid_name
          | :invalid_order
          | :invalid_path
          | :invalid_slug
          | :invalid_status
          | :invalid_type
          | :invalid_version
          | :cannot_delete_primary_language
          | :last_language
          | :last_version
          | :no_active_version
          | :no_post
          | :no_published_version
          | :no_uuid
          | :no_version
          | :not_found
          | :not_published
          | :params_not_applied
          | :parent_not_found
          | :parent_wrong_group
          | :post_not_found
          | :post_trashed
          | :resource_not_found
          | :reserved_language_code
          | :reserved_route_word
          | :slug_already_exists
          | :slug_taken
          | :source_not_found
          | :timestamp_collision_unresolvable
          | :title_required
          | :unpublished
          | :version_access_disabled
          | :version_not_found
          | :version_moved
          | :ai_disabled
          | :ai_no_prompt
          | :ai_endpoint_not_found
          | :ai_endpoint_disabled

  @typedoc "Tagged-tuple errors that carry a downstream reason."
  @type tagged_error ::
          {:ai_translation_failed, term()}
          | {:ai_extract_failed, term()}
          | {:ai_request_failed, term()}
          | {:source_post_read_failed, term()}
          | {:publish_failed, term()}
          | {:has_posts, non_neg_integer()}

  @doc """
  Translates an error reason (atom, tagged tuple, or string) into a
  user-facing string via gettext.
  """
  @spec message(error_atom() | tagged_error() | term()) :: String.t()
  def message(:already_exists), do: gettext("Already exists")
  def message(:cache_miss), do: gettext("Cache miss")
  def message(:cannot_delete_live), do: gettext("Cannot delete the live version")

  def message(:category_cycle),
    do: gettext("A category can't be moved inside itself or one of its own children")

  def message(:comments_unavailable), do: gettext("Comments are not available")
  def message(:conflicts_with_post_slug), do: gettext("URL slug conflicts with another post")

  def message(:conflicts_with_previous_slug),
    do: gettext("URL slug is a previous address of another post")

  def message(:content_copy_failed), do: gettext("Could not copy the content to the new version")
  def message(:db_update_failed), do: gettext("Database update failed")
  def message(:destination_exists), do: gettext("Destination already exists")
  def message(:group_not_active), do: gettext("Group is in the trash")
  def message(:group_not_found), do: gettext("Group not found")
  def message(:invalid_content), do: gettext("Invalid content")
  def message(:invalid_format), do: gettext("Invalid format")
  def message(:invalid_mode), do: gettext("Invalid mode")

  def message(:scheduled_posts),
    do: gettext("This group has scheduled posts; publish or unschedule them first")

  def message(:invalid_name), do: gettext("Invalid name")
  def message(:invalid_order), do: gettext("Invalid order")
  def message(:invalid_path), do: gettext("Invalid path")
  def message(:invalid_slug), do: gettext("Invalid slug")
  def message(:category_not_found), do: gettext("Category not found")
  def message(:invalid_published_at), do: gettext("Invalid publish date")
  def message(:schedule_in_past), do: gettext("Pick a time later than now.")
  def message(:slot_taken), do: gettext("Another post of this group is published at that minute.")
  def message(:already_live), do: gettext("This version is live already.")
  def message(:invalid_status), do: gettext("Invalid status")
  def message(:invalid_type), do: gettext("Invalid type")
  def message(:invalid_version), do: gettext("Invalid version")

  def message(:cannot_delete_primary_language),
    do:
      gettext(
        "The primary language's content anchors the post and can't be deleted — edit it instead"
      )

  def message(:last_language), do: gettext("Cannot delete the last language")
  def message(:last_version), do: gettext("Cannot delete the last version")
  def message(:no_active_version), do: gettext("The post has no live version")
  def message(:no_post), do: gettext("No post")
  def message(:no_published_version), do: gettext("No published version")
  def message(:no_uuid), do: gettext("No UUID")
  def message(:no_version), do: gettext("The post has no version")
  def message(:not_found), do: gettext("Not found")
  def message(:not_published), do: gettext("Not published")

  def message(:params_not_applied),
    do: gettext("Save the changes against the new version — creating one doesn't apply them")

  def message(:parent_not_found), do: gettext("Parent category not found")
  def message(:parent_wrong_group), do: gettext("Parent category belongs to another group")
  def message(:post_not_found), do: gettext("Post not found")
  def message(:post_trashed), do: gettext("Post is trashed")
  def message(:resource_not_found), do: gettext("Resource not found")

  def message(:reserved_language_code),
    do: gettext("Slug conflicts with a reserved language code")

  def message(:reserved_route_word), do: gettext("Slug conflicts with a reserved route word")
  def message(:slug_already_exists), do: gettext("Slug already exists")
  def message(:slug_taken), do: gettext("Slug taken")
  def message(:source_not_found), do: gettext("Source version not found")

  def message(:timestamp_collision_unresolvable),
    do:
      gettext(
        "Every time slot on this post's date is taken. Change the date or time, then try again."
      )

  def message(:title_required), do: gettext("Title is required to publish")
  def message(:unpublished), do: gettext("Unpublished")
  def message(:version_access_disabled), do: gettext("Version access is disabled")
  def message(:version_not_found), do: gettext("Version not found")

  def message(:version_moved),
    do: gettext("The post's versions changed at the same moment. Try again.")

  def message(:ai_disabled), do: gettext("AI module is not enabled")
  def message(:ai_no_prompt), do: gettext("No AI prompt selected")
  def message(:ai_endpoint_not_found), do: gettext("AI endpoint not found")
  def message(:ai_endpoint_disabled), do: gettext("AI endpoint is disabled")

  def message({:ai_translation_failed, reason}) do
    gettext("AI translation failed: %{reason}", reason: truncate_for_log(reason))
  end

  def message({:ai_extract_failed, reason}) do
    gettext("Failed to extract AI response: %{reason}", reason: truncate_for_log(reason))
  end

  def message({:ai_request_failed, reason}) do
    gettext("AI request failed: %{reason}", reason: truncate_for_log(reason))
  end

  def message({:source_post_read_failed, reason}) do
    gettext("Failed to read source post: %{reason}", reason: truncate_for_log(reason))
  end

  # `update_post/4` saved the content and was then refused the publish it was
  # asked for. The inner reason is one of this module's own, so it is
  # translated rather than inspected.
  def message({:has_posts, count}) when is_integer(count) do
    ngettext(
      "The group still holds %{count} post",
      "The group still holds %{count} posts",
      count
    )
  end

  def message({:publish_failed, reason}) do
    gettext("Saved as a draft, but it could not be published: %{reason}",
      reason: message(reason)
    )
  end

  # Changesets normally get normalized to atoms upstream, but if one reaches
  # the UI directly, render a short humanized summary of its field errors
  # rather than an inspected struct. Capped at two errors so a wall of
  # validation messages can't fill a flash; the editor form has no inline
  # error display to fall back on, so this summary is the only signal.
  def message(%Ecto.Changeset{} = changeset) do
    case humanize_changeset_errors(changeset) do
      [] -> gettext("Some fields are invalid. Please review and try again.")
      parts -> Enum.join(parts, "; ")
    end
  end

  # Passthrough for strings so legacy callers returning {:error, "..."}
  # still render something. New code should return atoms / tagged tuples.
  def message(reason) when is_binary(reason), do: reason

  def message(reason) do
    gettext("Unexpected error: %{reason}", reason: truncate_for_log(reason))
  end

  defp humanize_changeset_errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(&translate_changeset_error/1)
    |> Enum.flat_map(fn {field, msgs} ->
      Enum.map(msgs, fn msg ->
        gettext("%{field} %{message}", field: humanize_field(field), message: msg)
      end)
    end)
    |> Enum.take(2)
  end

  # Ecto's own messages ("can't be blank", "should be at most %{count}
  # character(s)") through core's `errors` catalogue, which every core locale
  # ships; a message core does not know comes back as it is. Whatever gettext
  # leaves (or a lookup that raised) is interpolated here, so a value that is
  # not a string (a type tuple, an enum list) cannot crash the flash.
  defp translate_changeset_error({msg, opts}) do
    translated =
      try do
        Input.translate_error({msg, bindings(opts)})
      rescue
        _ -> msg
      end

    Enum.reduce(opts, translated, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", safe_to_string(value))
    end)
  end

  # `count` stays a number (it picks the plural form); every other value is made
  # a string first, since gettext interpolates with `to_string/1`.
  defp bindings(opts) do
    for {key, value} <- opts, is_atom(key) do
      if key == :count and is_integer(value),
        do: {key, value},
        else: {key, safe_to_string(value)}
    end
  end

  # Ecto error opts can carry values that don't convert to a string: tuples
  # like a `{:array, :string}` type raise Protocol.UndefinedError, and lists
  # (e.g. an inclusion/subset `enum: [:draft, :published]`) raise ArgumentError.
  # Building the flash must never crash, so fall back to inspect/1 on anything
  # to_string/1 rejects.
  defp safe_to_string(value) when is_binary(value), do: value

  defp safe_to_string(value) do
    to_string(value)
  rescue
    _ -> inspect(value)
  end

  # Acronyms kept fully uppercased — plain String.capitalize/1 would downcase
  # them to "Url slug" / "Seo title".
  @field_acronyms ~w(url seo og ai id api ip html css uuid)

  # "active_version_uuid" -> "Active version"; "url_slug" -> "URL slug" — strip
  # the internal *_uuid suffix, split on underscores, uppercase known acronyms,
  # and sentence-case the first word so we surface neither raw column names nor
  # lowercased acronyms to users.
  defp humanize_field(field) do
    field
    |> to_string()
    |> String.replace_suffix("_uuid", "")
    |> String.split("_", trim: true)
    |> Enum.with_index()
    |> Enum.map_join(" ", &humanize_word/1)
  end

  defp humanize_word({word, _idx}) when word in @field_acronyms, do: String.upcase(word)
  defp humanize_word({word, 0}), do: String.capitalize(word)
  defp humanize_word({word, _idx}), do: word

  @doc """
  Renders any error reason as a log-safe string clipped to `max` chars.

  Use inside `Logger.*` calls that may include external HTTP response
  bodies, AI completions, or other unbounded payloads — without the
  cap a single failed AI request can flood logs with tens of KB.

  Returns the inspected form unchanged when it fits, or appends an
  ellipsis hint when truncated.
  """
  @spec truncate_for_log(term(), pos_integer()) :: String.t()
  def truncate_for_log(reason, max \\ @max_log_bytes) when is_integer(max) and max > 0 do
    string = if is_binary(reason), do: reason, else: inspect(reason)
    size = byte_size(string)

    if size > max do
      clip_to_utf8_boundary(string, max) <>
        "… (truncated, " <> Integer.to_string(size) <> " bytes)"
    else
      string
    end
  end

  # Take the first `max` bytes of a binary, walking back to the nearest
  # UTF-8 codepoint boundary so the clipped prefix is always a valid
  # string. `max` is in bytes (logs are sized in bytes, not graphemes);
  # the boundary walk is bounded by 3 since UTF-8 sequences are at most
  # 4 bytes.
  defp clip_to_utf8_boundary(_string, max) when max <= 0, do: ""

  defp clip_to_utf8_boundary(string, max) do
    candidate = binary_part(string, 0, max)

    if String.valid?(candidate) do
      candidate
    else
      clip_to_utf8_boundary(string, max - 1)
    end
  end

  @doc """
  The message for a refused group slug: "reserved" when the slug is well
  formed but the address is already taken (`users`, `sitemap`, a language
  code …), the format rules otherwise.
  """
  @spec group_slug_message(String.t() | nil) :: String.t()
  def group_slug_message(slug) do
    if Groups.reserved_group_slug?(slug) do
      gettext(
        "The slug \"%{slug}\" is reserved: PhoenixKit or another module already uses that address. Please choose a different slug.",
        slug: String.trim(slug)
      )
    else
      gettext(
        "Invalid slug format. Please use only lowercase letters, numbers, and hyphens (e.g. my-group-name)"
      )
    end
  end
end
