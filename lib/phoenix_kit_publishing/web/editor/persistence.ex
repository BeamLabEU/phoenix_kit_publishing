defmodule PhoenixKit.Modules.Publishing.Web.Editor.Persistence do
  @moduledoc """
  Post persistence operations for the publishing editor.

  Handles create, update, and save operations for posts,
  including version creation and translation saving.
  """

  use Gettext, backend: PhoenixKitPublishing.Gettext

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Collab.Store
  alias PhoenixKit.Modules.Publishing.Constants
  alias PhoenixKit.Modules.Publishing.DBStorage
  alias PhoenixKit.Modules.Publishing.Errors
  alias PhoenixKit.Modules.Publishing.Posts
  alias PhoenixKit.Modules.Publishing.Renderer
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.SlugHelpers
  alias PhoenixKit.Modules.Publishing.Web.Editor
  alias PhoenixKit.Modules.Publishing.Web.Editor.Collaborative
  alias PhoenixKit.Modules.Publishing.Web.Editor.Forms
  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers

  require Logger

  # ============================================================================
  # Save Orchestration
  # ============================================================================

  @doc """
  Performs save operation with validation and routing.
  With `:sync_timestamp`, apply the confirmed publication time to the post's
  address even when the version already carries that minute.
  Returns {:noreply, socket}.
  """
  @spec perform_save(Phoenix.LiveView.Socket.t(), keyword()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def perform_save(socket, opts \\ []) do
    is_autosaving = Map.get(socket.assigns, :is_autosaving, false)
    title = (socket.assigns.form["title"] || "") |> String.trim()
    slug = (socket.assigns.form["slug"] || "") |> String.trim()

    # An autosave blocked by a missing title/slug used to return silently, so the
    # writer kept typing behind an "Unsaved changes" badge while NOTHING was
    # ever written. Flashing on every 500ms cycle would nag, so the reason is
    # parked on the socket and the badge states it instead.
    cond do
      title == "" ->
        blocked(socket, is_autosaving, gettext("Title is required to save."))

      socket.assigns.group_mode == "slug" and slug == "" ->
        blocked(
          socket,
          is_autosaving,
          gettext(
            "Slug is required. Enter a title to auto-generate one, or type a slug manually."
          )
        )

      true ->
        socket
        |> Phoenix.Component.assign(:autosave_blocked, nil)
        |> do_perform_save_with_params(opts)
    end
  end

  # Autosave can't proceed: park the reason for the badge. A manual Save also
  # flashes, because the writer just asked for it and deserves an answer.
  defp blocked(socket, is_autosaving?, message) do
    socket = Phoenix.Component.assign(socket, :autosave_blocked, message)

    if is_autosaving? do
      {:noreply, socket}
    else
      {:noreply, Phoenix.LiveView.put_flash(socket, :warning, message)}
    end
  end

  @form_fields ~w(status published_at slug featured_image_uuid featured_image_override_uuid
                   featured category_uuids
                   audio_uuid allow_version_access sitemap_exclude version_label url_slug
                   title og_title og_description og_image_uuid custom_fields)

  defp do_perform_save_with_params(socket, opts) do
    fields = fields_to_save(socket)
    fields = if opts[:sync_timestamp], do: ["published_at" | fields], else: fields

    params =
      socket.assigns.form
      |> Map.take(fields)
      |> then(fn params ->
        if Map.has_key?(params, "custom_fields"),
          do: Map.update!(params, "custom_fields", &Forms.custom_fields_map/1),
          else: params
      end)
      |> put_body(socket)

    if params == %{} and not (socket.assigns[:is_new_post] || socket.assigns[:is_new_translation]) do
      # Nothing of the form moved (a live body is the room's to write).
      {:noreply, nothing_to_save(socket)}
    else
      save_params(socket, params)
    end
  end

  defp nothing_to_save(socket) do
    socket =
      socket
      |> Helpers.mark_clean()
      |> Phoenix.Component.assign(:restoring_body?, false)

    if socket.assigns[:is_autosaving],
      do: socket,
      else: Phoenix.LiveView.put_flash(socket, :info, gettext("Post saved"))
  end

  defp save_params(socket, params) do
    params =
      params
      |> normalize_typed_slug("slug")
      |> normalize_typed_slug("url_slug")

    params = restore_default_url_slug(params, socket)

    params =
      case {socket.assigns.group_mode, Map.get(params, "slug")} do
        {"slug", slug} when is_binary(slug) and slug != "" ->
          params

        {"slug", _} ->
          Map.delete(params, "slug")

        _ ->
          Map.delete(params, "slug")
      end

    # Validate url_slug before saving (for translations AND the primary
    # language's mirror — a mirror that happens to collide with another
    # post's custom url_slug must still be caught and blocked, not silently
    # written).
    # For post slug conflicts, we auto-clear and show a notice instead of blocking
    case validate_url_slug_for_save(socket, params) do
      {:ok, validated_params} ->
        do_perform_save(socket, drop_primary_language_url_slug(socket, validated_params))

      {:ok, validated_params, notice} ->
        socket = Phoenix.LiveView.put_flash(socket, :warning, notice)
        do_perform_save(socket, drop_primary_language_url_slug(socket, validated_params))

      {:slug_conflict, info} ->
        # Don't silently clear or save — show the user which post owns the slug
        # (with a link) so they can rename theirs or jump to the other one. The
        # form keeps their typed slug so they can edit it after closing.
        #
        # `autosave_blocked` also parks the reason: the changes stay pending, so
        # without this every subsequent keystroke rescheduled autosave, which
        # re-hit this branch and re-opened the modal the writer had just closed.
        {:noreply,
         socket
         |> Phoenix.Component.assign(:slug_conflict_info, info)
         |> Phoenix.Component.assign(:show_slug_conflict_modal, true)
         |> Phoenix.Component.assign(
           :autosave_blocked,
           gettext("That slug is taken — pick another to save.")
         )}

      {:error, reason} ->
        error_message = url_slug_error_message(reason)
        {:noreply, Phoenix.LiveView.put_flash(socket, :error, error_message)}
    end
  end

  # What a save writes. A new post writes everything (its row is being
  # made). An existing one writes only the fields this editor changed:
  # several people edit a post at once, and writing the whole form put this
  # editor's stale copy of every field over what the others saved since it
  # loaded. A new translation is between the two: its language row is being
  # made, so the language's own fields are all written, but the version's
  # fields (and the post's slug) exist already — and its editor hears no
  # colleague's field saves (it has no row to re-read them from), so only
  # those it changed itself are written. The fields saved are remembered for
  # the broadcast that tells the others (`Collaborative.broadcast_fields_saved/2`).
  @translation_row_fields ~w(title url_slug og_title og_description og_image_uuid
                              featured_image_override_uuid)

  defp fields_to_save(socket) do
    cond do
      socket.assigns[:is_new_post] ->
        @form_fields

      socket.assigns[:is_new_translation] ->
        Enum.uniq(@translation_row_fields ++ Collaborative.changed_fields(socket))

      true ->
        Collaborative.changed_fields(socket)
    end
  end

  # The body rides the save only when the document is not live: a live
  # document's body is written by its room (`Publishing.Collab`).
  defp put_body(params, socket) do
    content = socket.assigns.content

    cond do
      Collaborative.live?(socket) ->
        params

      socket.assigns[:is_new_post] || socket.assigns[:is_new_translation] ->
        Map.put(params, "content", content)

      content != socket.assigns.post[:content] ->
        Map.put(params, "content", content)

      true ->
        params
    end
  end

  # The slug inputs save on a 500ms debounce, so a save routinely fires
  # mid-word — "dogs-" one keystroke away from "dogs-house". validate_slug
  # rejects a trailing hyphen (and uppercase, and doubled hyphens), which
  # failed the WHOLE save with "lowercase letters, numbers, and hyphens only"
  # while the writer was, in fact, typing a hyphen. Normalize the typed value
  # through slugify — the same treatment generate_unique_slug gives a
  # preferred slug on create — and let the input keep the raw text: the
  # completed word saves normalized on the next pause. A value that
  # normalizes away entirely ("-") counts as absent and falls into the
  # existing empty-value handling below.
  # `cap: false`: the default cap trims to the 60-char SEO budget, which is
  # right for slugs DERIVED from titles but silently truncated a writer's
  # deliberately long typed slug (the input allows 200, the changeset 500).
  # Normalization here is about shape, not length.
  defp normalize_typed_slug(params, key) do
    case Map.get(params, key) do
      val when is_binary(val) and val != "" ->
        Map.put(params, key, SlugHelpers.slugify(val, cap: false))

      _ ->
        params
    end
  end

  # The UI promises "leave empty to generate it from this translation's
  # title", but the domain layer deliberately reads a blank url_slug as
  # "leave it alone" (protecting programmatic partial maps — see
  # upsert_post_content). Translate the promise here into an EXPLICIT write
  # (which also files an erased custom slug as a 301) of
  # a slug from the translation's own title (issue #54: an `et` page used to
  # be stamped with the primary language's transliterated slug). The field is
  # empty only for a new translation or one the writer erased: a saved one
  # shows the slug it serves, the post slug included (`Forms.post_form/1`).
  #
  # Timestamp posts have no slug — leave blank alone. On the primary language
  # the field is only a mirror and is dropped before the write anyway.
  defp restore_default_url_slug(%{"url_slug" => ""} = params, socket) do
    post_slug = socket.assigns.post[:slug]

    if post_slug in [nil, ""] or socket.assigns[:is_primary_language],
      do: params,
      else:
        Map.put(
          params,
          "url_slug",
          # A field save may not carry the title (it did not change): the
          # form's is the one the slug follows either way.
          free_title_url_slug(socket, Map.get(params, "title") || socket.assigns.form["title"])
        )
  end

  defp restore_default_url_slug(params, _socket), do: params

  # Like the AI translation path: the title's slug only when it is free in
  # this group and language, otherwise the post slug. A slug the writer never
  # typed must not end in the conflict modal.
  defp free_title_url_slug(socket, title) do
    post_slug = socket.assigns.post[:slug]
    candidate = Forms.default_translation_url_slug(title, post_slug)

    owner_slug =
      socket.assigns[:db_post_slug] || persisted_post_slug(socket.assigns.post) ||
        socket.assigns.post[:uuid]

    case Publishing.validate_url_slug(
           socket.assigns.group_slug,
           candidate,
           editor_language(socket.assigns),
           owner_slug
         ) do
      {:ok, _} -> candidate
      {:error, _} -> post_slug
    end
  end

  # On the primary language no url_slug input is rendered — the slug IS the
  # URL — so the form's "url_slug" is only a mirror of where the content was
  # at the last read, never something the writer typed. Persisting it wrote
  # that stale mirror over the content row BEFORE sync_default_url_slugs
  # ran, and since the stale value no longer matched the pre-rename post
  # slug, the sync couldn't recognize the row as default-tracking: every
  # quick rename burst left the public URL one save behind the slug. Drop
  # it and let upsert's absent-means-leave-alone plus the rename sync own
  # the primary URL. Translations keep theirs — their input is real.
  #
  # This runs AFTER validate_url_slug_for_save, not before: the mirror is
  # still worth validating for a conflict (it can legitimately equal another
  # post's custom url_slug — see the M13 test in editor_live_test.exs), it
  # just must never be the thing that gets WRITTEN on the primary language.
  defp drop_primary_language_url_slug(socket, params) do
    if socket.assigns[:is_primary_language],
      do: Map.delete(params, "url_slug"),
      else: params
  end

  defp validate_url_slug_for_save(socket, params) do
    url_slug = Map.get(params, "url_slug", "")

    if url_slug != "" do
      group_slug = socket.assigns.group_slug
      language = editor_language(socket.assigns)

      post_slug =
        socket.assigns[:db_post_slug] || persisted_post_slug(socket.assigns.post) ||
          socket.assigns.post[:uuid]

      case Publishing.validate_url_slug(group_slug, url_slug, language, post_slug) do
        {:ok, _} ->
          {:ok, params}

        {:error, :conflicts_with_post_slug} ->
          auto_clear_and_notify(params, group_slug, post_slug, url_slug, language, :conflicts)

        {:error, :slug_already_exists} ->
          {:slug_conflict, build_slug_conflict_info(group_slug, url_slug, language)}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:ok, params}
    end
  end

  # The uniqueness check excludes "this post" by its slug — but the in-memory
  # post mirrors the FORM (update_post_from_form rewrites :slug on every
  # keystroke), so mid-rename it carries the NEW, not-yet-saved slug. Excluding
  # by that meant the post's own DB rows (still under the old slug) counted as
  # "another post", and every rename died on a self-collision ("<old slug> is
  # already in use") the writer could not resolve. Resolve the persisted slug
  # by uuid, which is stable across renames; a post not yet in the DB has
  # nothing to exclude.
  #
  # `@db_post_slug` (assigned on load and refreshed after every save) already
  # IS that slug, so this read is only the fallback for a socket that predates
  # the assign — not a query per save.
  defp persisted_post_slug(post) do
    case post[:uuid] do
      nil ->
        post[:slug]

      uuid ->
        case DBStorage.get_post_by_uuid(uuid) do
          %{slug: slug} -> slug
          nil -> post[:slug]
        end
    end
  end

  # Look up the post that already owns `url_slug` so the conflict modal can name
  # it and link to it (drafts included). Degrades to a title-less notice if the
  # owner can't be resolved.
  defp build_slug_conflict_info(group_slug, url_slug, language) do
    case DBStorage.find_by_url_slug_any_version(group_slug, language, url_slug) do
      %{title: title, version: %{post: %{uuid: uuid}}} ->
        %{
          slug: url_slug,
          title: title,
          edit_url: Helpers.build_edit_url(group_slug, %{uuid: uuid})
        }

      _ ->
        %{slug: url_slug, title: nil, edit_url: nil}
    end
  end

  defp auto_clear_and_notify(params, group_slug, post_slug, url_slug, language, reason) do
    cleared_params = Map.put(params, "url_slug", "")
    cleared_languages = Publishing.clear_url_slug_from_post(group_slug, post_slug, url_slug)
    notice = slug_cleared_notice(reason, url_slug, language, length(cleared_languages))
    {:ok, cleared_params, notice}
  end

  defp slug_cleared_notice(:conflicts, slug, _language, count) when count > 1 do
    gettext(
      "Custom URL slug '%{slug}' was cleared from %{count} translations because it conflicts with another post's post slug",
      slug: slug,
      count: count
    )
  end

  defp slug_cleared_notice(:conflicts, slug, language, _count) do
    gettext(
      "Custom URL slug '%{slug}' for %{language} was cleared because it conflicts with another post's post slug",
      slug: slug,
      language: language
    )
  end

  defp url_slug_error_message(:invalid_format),
    do: gettext("URL slug must be lowercase letters, numbers, and hyphens only")

  defp url_slug_error_message(:reserved_language_code),
    do: gettext("URL slug cannot be a language code")

  defp url_slug_error_message(:reserved_route_word),
    do: gettext("URL slug cannot be a reserved word (admin, api, assets, etc.)")

  defp url_slug_error_message(:conflicts_with_previous_slug),
    do:
      gettext(
        "URL slug is a previous address of another post — using it would hijack that post's redirect"
      )

  defp do_perform_save(socket, params) do
    is_new_post = Map.get(socket.assigns, :is_new_post, false)
    is_new_translation = Map.get(socket.assigns, :is_new_translation, false)

    # Check if translation was created in background
    {socket, params, is_new_translation} =
      if is_new_translation do
        case check_background_translation_creation(socket) do
          {socket, true} -> {socket, params, true}
          {socket, false} -> rebase_on_stored_translation(socket, params)
        end
      else
        {socket, params, false}
      end

    cond do
      is_new_post ->
        create_new_post(socket, params)

      is_new_translation ->
        create_new_translation(socket, params)

      true ->
        update_existing_post(socket, params)
    end
  end

  defp check_background_translation_creation(socket) do
    target_language = socket.assigns.current_language

    # Check if content was created in DB for this language.
    # Verify the returned post's language matches — resolve_content falls back
    # to the primary language when the requested language doesn't exist yet,
    # which would trick us into thinking the translation was already created.
    case re_read_post(socket, target_language, socket.assigns.post[:version]) do
      {:ok, real_post}
      when real_post.language == target_language ->
        # The body baseline stays what this editor loaded (an empty new
        # translation): the row's body is somebody else's, and the save's
        # body check must refuse to write over it rather than take it as
        # the text this editor started from.
        socket =
          socket
          |> Phoenix.Component.assign(:post, %{
            real_post
            | content: socket.assigns.post[:content] || ""
          })
          |> Editor.assign_page_trail(real_post)
          |> Phoenix.Component.assign(:is_new_translation, false)

        {socket, false}

      _ ->
        {socket, true}
    end
  end

  # The language somebody else added meanwhile: the fields this editor left
  # blank, and a url_slug that only followed the title, are theirs. They are
  # taken into the form, so neither this save nor the next one clears them.
  defp rebase_on_stored_translation(socket, params) do
    stored = Forms.stored_form(socket.assigns.post)
    form = socket.assigns.form

    theirs =
      Enum.filter(@translation_row_fields, fn field ->
        form[field] in [nil, ""] or
          (field == "url_slug" and socket.assigns[:url_slug_manually_set] != true)
      end)

    form = Map.merge(form, Map.take(stored, theirs))
    {Phoenix.Component.assign(socket, :form, form), Map.drop(params, theirs), false}
  end

  # ============================================================================
  # Create Operations
  # ============================================================================

  defp create_new_post(socket, params) do
    scope = socket.assigns[:phoenix_kit_current_scope]

    actor_uuid = Shared.actor_uuid_from_socket(socket)

    create_opts =
      if socket.assigns.group_mode == "slug" do
        %{
          title: Map.get(params, "title"),
          slug: Map.get(params, "slug")
        }
      else
        %{}
      end
      |> Map.put(:scope, scope)
      |> Map.put(:actor_uuid, actor_uuid)

    case Publishing.create_post(socket.assigns.group_slug, create_opts) do
      {:ok, new_post} ->
        uuid = new_post[:uuid]

        case Publishing.update_post(socket.assigns.group_slug, new_post, params, %{
               scope: scope,
               actor_uuid: actor_uuid,
               # Save only: a post created here stays a draft until it is published as a step of its own.
               publish: false
             }) do
          {:ok, updated_post} ->
            # Preserve UUID from create_post (update_post may not include it)
            result = {:ok, if(uuid, do: Map.put(updated_post, :uuid, uuid), else: updated_post)}

            handle_post_update_result(socket, result, gettext("Post created and saved"), %{
              is_new_post: false
            })

          error ->
            # The post exists now, whatever the save of its fields says. Left as a
            # new post, the next autosave created ANOTHER one: a typed slug that was
            # taken made one more `hello-N` draft on every pause.
            socket
            |> adopt_created_post(new_post)
            |> handle_post_update_result(error, gettext("Post created and saved"), %{
              is_new_post: false
            })
        end

      {:error, error} ->
        handle_post_creation_error(socket, error, gettext("Couldn't create this post."))
    end
  end

  defp create_new_translation(socket, params) do
    scope = socket.assigns[:phoenix_kit_current_scope]
    actor_uuid = Shared.actor_uuid_from_socket(socket)

    current_version = socket.assigns[:current_version]

    case Publishing.add_language_to_post(
           socket.assigns.group_slug,
           socket.assigns.post.uuid,
           socket.assigns.current_language,
           current_version,
           actor_uuid: actor_uuid
         ) do
      {:ok, new_post} ->
        case Publishing.update_post(socket.assigns.group_slug, new_post, params, %{
               scope: scope,
               actor_uuid: actor_uuid,
               # Save only: a post created here stays a draft until it is published as a step of its own.
               publish: false
             }) do
          {:ok, _updated_post} = result ->
            handle_post_update_result(
              socket,
              result,
              gettext("Translation created and saved"),
              %{is_new_translation: false}
            )

          error ->
            # The language row exists now; a retry must save into it, not add it again.
            socket
            |> Phoenix.Component.assign(:post, new_post)
            |> Phoenix.Component.assign(:is_new_translation, false)
            |> handle_post_update_result(
              error,
              gettext("Translation created and saved"),
              %{is_new_translation: false}
            )
        end

      {:error, reason} ->
        {:noreply,
         Phoenix.LiveView.put_flash(
           socket,
           :error,
           gettext("Couldn't create this translation.") <> " " <> Errors.message(reason)
         )}
    end
  end

  defp adopt_created_post(socket, new_post) do
    socket
    |> Phoenix.Component.assign(:post, new_post)
    |> Phoenix.Component.assign(:is_new_post, false)
    |> Phoenix.Component.assign(:db_post_slug, new_post[:slug])
    # The uuid this unsaved draft became: pictures added before the first
    # save and still on their way belong to this document now
    # (`Editor.same_body_doc?/2`) — and to no other post.
    |> put_became_uuid(new_post[:uuid])
  end

  defp put_became_uuid(socket, nil), do: socket

  defp put_became_uuid(socket, uuid),
    do: Phoenix.Component.assign(socket, :draft_became_uuid, uuid)

  # ============================================================================
  # Update Operations
  # ============================================================================

  # Saves write the version being edited; a new version is only ever made by
  # "New version" (`Publishing.should_create_new_version?/3` answers false, so
  # the save-time branch that used to sit here could never run).
  defp update_existing_post(socket, params) do
    update_post_in_place(socket, params, socket.assigns[:phoenix_kit_current_scope])
  end

  defp update_post_in_place(socket, params, scope) do
    group_slug = socket.assigns.group_slug
    # Ensure the post's language matches the current editing language,
    # not the stale language from when the post was initially loaded
    post = %{socket.assigns.post | language: socket.assigns.current_language}
    current_version = socket.assigns[:current_version]
    # Use saved_status (stored status) not post.metadata.status (form-updated status)
    saved_status = socket.assigns[:saved_status] || Map.get(post.metadata, :status, "draft")
    new_status = Map.get(params, "status")

    # Check if this is a status change TO published for a versioned post
    is_publishing =
      should_publish_version?(
        new_status,
        saved_status,
        current_version
      )

    # The body this save writes becomes the editor's baseline when it goes
    # through — never a later re-read, which may already hold somebody
    # else's newer body (`handle_post_save_success/2`).
    socket = Phoenix.Component.assign(socket, :sent_body, Map.get(params, "content"))

    case Publishing.update_post(group_slug, post, params, %{
           scope: scope,
           actor_uuid: Shared.actor_uuid_from_socket(socket),
           # The editor publishes as its own step (handle_successful_update).
           publish: false,
           locked_check: body_check(socket, params)
         }) do
      {:ok, updated_post} ->
        handle_successful_update(
          socket,
          updated_post,
          is_publishing,
          post,
          current_version
        )

      {:error, error} ->
        handle_post_in_place_error(socket, error)
    end
  end

  # All languages are equal — status is version-level, no per-language enforcement needed
  defp should_publish_version?(new_status, current_status, current_version) do
    Constants.published?(new_status) and
      not Constants.published?(current_status) and
      current_version != nil
  end

  # ============================================================================
  # Success/Error Handlers
  # ============================================================================

  defp handle_successful_update(
         socket,
         updated_post,
         false = _is_publishing,
         _post,
         _version
       ) do
    requested_status = socket.assigns.form["status"]
    saved_status = get_in(updated_post, [:metadata, :status])

    {:noreply, socket} = handle_post_save_success(socket, updated_post)

    # The domain deliberately drops a draft/archived status on the LIVE
    # version (unpublishing is unpublish_post's job) — but the editor
    # offered the select, saved, flashed success, and snapped the select
    # back with no explanation. Say what actually happened.
    socket =
      if requested_status != saved_status and Constants.published?(saved_status) do
        Phoenix.LiveView.put_flash(
          socket,
          :warning,
          gettext(
            "The live version stays published — to take it offline, use Unpublish on the group page."
          )
        )
      else
        socket
      end

    {:noreply, socket}
  end

  defp handle_successful_update(
         socket,
         updated_post,
         true = _is_publishing,
         post,
         current_version
       ) do
    group_slug = socket.assigns.group_slug

    # Use user UUID so all tabs for the same user recognize their own publishes
    user_uuid =
      get_in(socket.assigns, [:phoenix_kit_current_scope, Access.key(:user), Access.key(:uuid)])

    case Publishing.publish_version(group_slug, post.uuid, current_version,
           source_id: user_uuid,
           actor_uuid: user_uuid
         ) do
      :ok ->
        handle_post_save_success(socket, updated_post)

      {:error, reason} ->
        # The content DID save (update_post committed before this publish
        # attempt) — mark the buffer clean so language/version switches
        # aren't blocked by flush_before_switch endlessly re-hitting the
        # same publish failure. And name the actual reason: the old
        # unconditional "archiving the other versions failed" wording sent
        # a blank-primary-title user (:title_required) hunting a phantom
        # archiving problem.
        message =
          case reason do
            :title_required ->
              gettext(
                "Post saved as a draft, but it can't be published: the primary language needs a title."
              )

            _ ->
              gettext("Post saved, but publishing failed.") <> " " <> Errors.message(reason)
          end

        # The save itself went through: the editor takes it as saved (its
        # body baseline included), or its next save would read the body it
        # just wrote as somebody else's.
        {:noreply, socket} = handle_post_save_success(socket, updated_post)
        {:noreply, Phoenix.LiveView.put_flash(socket, :warning, message)}
    end
  end

  # Keep the writer's live text buffers through a save's form rebuild. The
  # client can hold keystrokes newer than what the save captured (debounce
  # in flight); re-rendering the inputs with the save's echo made the patch
  # overwrite the focused field and undo them — edits crawled one character
  # per save cycle. Saving is synchronous within the LV process, so the
  # current form IS what was just saved: keeping its values means the value
  # attribute doesn't change across the save render and the patch leaves
  # the input alone. Only fields with a RENDERED input in the current mode
  # are preserved — on the primary language there is no url_slug input, and
  # preserving that mirrored value froze it one save behind, failing the URL
  # preview's default-tracking comparison (mirror != persisted slug); the
  # input-less field adopts the echo, which can't fight a typist who has no
  # input to type in. New posts and new translations adopt everything —
  # creation may legitimately rewrite the slug (uniquification), and the
  # writer isn't focused in these fields then. The custom-field rows are kept
  # too: the stored form is a map (sorted by name, blank rows gone), and the
  # inputs are named by row index, so adopting it mid-typing dropped the row
  # being typed and moved the others under the writer's cursor.
  defp preserve_live_buffers(form, socket) do
    if socket.assigns[:is_new_post] || socket.assigns[:is_new_translation] do
      form
    else
      preserved_keys =
        if socket.assigns[:is_primary_language],
          do: ["title", "slug", "custom_fields"],
          else: ["title", "url_slug", "custom_fields"]

      # Only what this editor changed: a field it did not touch takes the
      # stored value, or a colleague's save of it that the re-read carries
      # would read as this editor's change and be written back.
      mine = Collaborative.changed_fields(socket)
      Map.merge(form, Map.take(socket.assigns.form, Enum.filter(preserved_keys, &(&1 in mine))))
    end
  end

  # A successful write: drop the render cache for the post and tell the
  # other editors of the post which fields moved.
  defp broadcast_saved(socket, post, fields) do
    invalidate_post_cache(socket.assigns.group_slug, post)

    Collaborative.broadcast_fields_saved(socket, fields)
  end

  # The body baseline is what this editor knows the row held: the body it
  # just saved, else the one it had. A re-read may already hold another
  # writer's newer body; taking that would make this editor's next save
  # write over it unchecked.
  # A kept copy whose text this save just wrote is not needed any more (as
  # the live store does for a room's write).
  # Drops the copies of the body this save wrote (`Posts.settle_live_copy/4`).
  # `true` when the row no longer holds it — somebody wrote over it right
  # after — so the save is treated as refused: what is on screen gets kept
  # and their body loaded, and this editor is not marked saved.
  defp settle_saved_copy(socket) do
    case socket.assigns[:sent_body] do
      sent when is_binary(sent) ->
        %{uuid: uuid} = socket.assigns.post

        case Posts.settle_live_copy(
               uuid,
               socket.assigns[:current_version] || 1,
               socket.assigns.current_language,
               sent
             ) do
          {:moved, _} ->
            send(self(), :publishing_body_refused)
            true

          _ ->
            false
        end

      _ ->
        false
    end
  end

  defp with_body_baseline(refreshed_post, socket, moved?) do
    baseline =
      case socket.assigns[:sent_body] do
        sent when is_binary(sent) and not moved? -> sent
        _ -> socket.assigns.post[:content]
      end

    if Collaborative.live?(socket) or is_nil(baseline),
      do: refreshed_post,
      else: %{refreshed_post | content: baseline}
  end

  defp assign_public_url(socket, post, current_language) do
    language = post[:language] || current_language
    Phoenix.Component.assign(socket, :public_url, Helpers.build_public_url(post, language))
  end

  defp handle_post_save_success(socket, post) do
    socket = Phoenix.Component.assign(socket, :body_unkept, false)
    moved? = settle_saved_copy(socket)

    group_slug = socket.assigns.group_slug
    saved_fields = fields_to_save(socket)
    broadcast_saved(socket, post, saved_fields)

    # A save that WORKS must retract a previous failure. update_meta now
    # deliberately preserves :error across keystrokes (so an autosave failure
    # isn't wiped by the next character), which means nothing else would ever
    # clear it: the writer would see red "Autosave failed" and green "Post
    # saved" side by side, indefinitely.
    socket = Phoenix.LiveView.clear_flash(socket, :error)

    flash_message =
      if socket.assigns.is_autosaving or moved?,
        do: nil,
        else: gettext("Post saved")

    # Re-read post to get fresh cross-version statuses
    current_version = socket.assigns[:current_version]
    current_language = socket.assigns[:current_language]

    refreshed_post =
      case re_read_post(socket, current_language, current_version) do
        {:ok, fresh_post} ->
          fresh_post

        {:error, reason} ->
          Logger.warning(
            "Failed to re-read post after save: #{inspect(reason)}, post: #{post[:slug] || post[:uuid]}"
          )

          # Status is version-level — all languages share the same status
          new_status = Map.get(post.metadata, :status, "draft")
          available_langs = Map.get(post, :available_languages, [current_language])
          updated_statuses = Map.new(available_langs, fn lang -> {lang, new_status} end)
          Map.put(post, :language_statuses, updated_statuses)
      end

    refreshed_post = with_body_baseline(refreshed_post, socket, moved?)

    form =
      group_slug
      |> Forms.post_form_with_primary_status(refreshed_post, current_version)
      |> preserve_live_buffers(socket)

    is_published = Constants.published?(form["status"])

    # Update saved_status to reflect the newly saved status
    new_saved_status = form["status"]

    socket =
      socket
      |> Phoenix.Component.assign(:post, refreshed_post)
      |> Editor.assign_page_trail(refreshed_post)
      |> Phoenix.Component.assign(:db_post_slug, refreshed_post[:slug])
      # The save may have settled another slug than the one typed (an
      # emptied url_slug takes the title's): the link follows the stored one.
      |> assign_public_url(refreshed_post, current_language)
      |> Forms.assign_form_with_tracking(form)
      |> then(&if(is_binary(&1.assigns[:sent_body]), do: Collaborative.load_stash(&1), else: &1))
      |> Phoenix.Component.assign(:sent_body, nil)
      |> Phoenix.Component.assign(:restoring_body?, false)
      |> Collaborative.clear_hints(saved_fields)
      |> then(&if(moved?, do: &1, else: Helpers.mark_clean(&1)))
      |> Phoenix.Component.assign(:editing_published_version, is_published)
      |> Phoenix.Component.assign(:saved_status, new_saved_status)
      |> Phoenix.Component.assign(:language_statuses, refreshed_post.language_statuses)
      |> Phoenix.Component.assign(:version_statuses, refreshed_post.version_statuses)
      |> Phoenix.Component.assign(:version_dates, Map.get(refreshed_post, :version_dates, %{}))

    {:noreply,
     if(flash_message, do: Phoenix.LiveView.put_flash(socket, :info, flash_message), else: socket)}
  end

  # The row's body is the baseline of the non-live path; a live document's
  # editor keeps the room's text, which is newer than any row.
  @doc false
  # Keeps a copy of a body (`Posts.keep_live_text/5`, through the swappable
  # keeper tests use to make a keep fail). Never raises.
  @spec keep_text(String.t(), pos_integer(), String.t(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def keep_text(post_uuid, version, language, text, opts) do
    {module, function} = Store.keeper()
    apply(module, function, [post_uuid, version, language, text, opts])
  rescue
    e -> {:error, {:keep_raised, Exception.message(e)}}
  end

  # A body saved outside a live room carries the body this editor loaded
  # (or last saved): when the stored one has changed since — another editor
  # saved meanwhile — the save is refused under the post's lock instead of
  # writing over it (`handle_post_in_place_error(_, :body_changed)`).
  defp body_check(socket, %{"content" => mine}) do
    language = socket.assigns.current_language

    if socket.assigns[:restoring_body?] do
      # "Use this text": written over whatever the row holds, on purpose —
      # but that body is kept as a copy first, under the same lock.
      fn locked_post, version -> keep_stored_body(locked_post, version, language, mine) end
    else
      expected = socket.assigns.post[:content] || ""
      fn _locked_post, version -> same_body(version, language, expected) end
    end
  end

  defp body_check(_socket, _params), do: nil

  defp keep_stored_body(_locked_post, nil, _language, _mine), do: :ok

  defp keep_stored_body(locked_post, version, language, mine) do
    case DBStorage.get_content(version.uuid, language) do
      %{content: stored} when is_binary(stored) and stored != "" and stored != mine ->
        case keep_text(locked_post.uuid, version.version_number, language, stored, stored: true) do
          :ok -> :ok
          {:error, _} -> {:error, :keep_failed}
        end

      _ ->
        :ok
    end
  end

  defp same_body(nil, _language, _expected), do: :ok

  defp same_body(version, language, expected) do
    case DBStorage.get_content(version.uuid, language) do
      %{content: stored} -> if (stored || "") == expected, do: :ok, else: {:error, :body_changed}
      _ -> :ok
    end
  end

  @doc """
  Puts the stored body in the editor in place of what was on screen (kept
  as a copy already), and says so.
  """
  @spec take_stored_body(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def take_stored_body(socket) do
    post = socket.assigns.post

    case re_read_post(socket, socket.assigns.current_language, socket.assigns[:current_version]) do
      {:ok, fresh} ->
        theirs = fresh.content || ""

        socket =
          socket
          |> Phoenix.Component.assign(:post, %{post | content: theirs})
          |> Phoenix.Component.assign(:content, theirs)
          |> Phoenix.Component.assign(:body_unkept, false)
          # The next refusal keeps a copy of its own instead of replacing
          # this one (`keep_screen_body/1`).
          |> new_body_run()

        # Pending only for the fields now, worked out before the body goes
        # to Leaf, so Leaf takes it as saved (`set_editor_content/2`) and
        # its own re-serialisation does not read as an edit.
        pending? = Collaborative.pending?(socket, socket.assigns.form)
        if pending?, do: Process.send_after(self(), :autosave, 500)

        socket
        |> Phoenix.Component.assign(:has_pending_changes, pending?)
        |> Helpers.set_editor_content(theirs)
        |> Collaborative.load_stash()
        |> Phoenix.LiveView.put_flash(
          :warning,
          gettext(
            "Someone saved this text meanwhile. Yours was kept as a copy below — use it to put your version back."
          )
        )

      {:error, _} ->
        unkept(socket)
    end
  end

  @doc "Starts a new run for this editor's kept copies (`keep_screen_body/1`)."
  @spec new_body_run(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def new_body_run(socket) do
    Phoenix.Component.assign(
      socket,
      :body_run,
      6 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    )
  end

  @doc """
  Keeps what is on screen as this editor's copy of the body (its run: a
  later copy replaces it while it is the newest).
  """
  @spec keep_screen_body(Phoenix.LiveView.Socket.t()) :: :ok | {:error, term()}
  def keep_screen_body(socket) do
    %{uuid: uuid} = socket.assigns.post

    keep_text(
      uuid,
      socket.assigns[:current_version] || 1,
      socket.assigns.current_language,
      socket.assigns.content || "",
      run: socket.assigns[:body_run]
    )
  end

  @doc "The editor's state when its refused text could not be kept."
  @spec unkept(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def unkept(socket) do
    socket
    |> Phoenix.Component.assign(:body_unkept, true)
    |> Phoenix.Component.assign(:has_pending_changes, true)
  end

  defp handle_post_in_place_error(socket, :invalid_format) do
    {:noreply,
     Phoenix.LiveView.put_flash(
       socket,
       :error,
       gettext(
         "Invalid slug format. Please use only lowercase letters, numbers, and hyphens (e.g. my-post-title)"
       )
     )}
  end

  defp handle_post_in_place_error(socket, :reserved_language_code) do
    {:noreply,
     Phoenix.LiveView.put_flash(
       socket,
       :error,
       gettext(
         "This slug is reserved because it's a language code (like 'en', 'es', 'fr'). Please choose a different slug to avoid routing conflicts."
       )
     )}
  end

  # Somebody else saved the body meanwhile. What is on screen is kept as
  # this editor's copy (replacing its previous one) and the stored body is
  # loaded in its place (`Web.Editor`, after Leaf hands over its last
  # keystrokes); the copy's "Use this text" puts it back through a normal,
  # checked save. When the copy cannot be kept, nothing on screen is
  # replaced: the editor stays unsaved and says so (`:body_unkept`).
  defp handle_post_in_place_error(socket, :body_changed) do
    case keep_screen_body(socket) do
      # On the way to a switch Leaf has handed its last keystrokes over
      # already: the stored body is loaded now and the switch goes on.
      :ok when socket.assigns.saving_for_switch? == true ->
        {:noreply, take_stored_body(socket)}

      :ok ->
        send(self(), :publishing_body_refused)
        {:noreply, Collaborative.load_stash(socket)}

      {:error, _} ->
        {:noreply, unkept(socket)}
    end
  end

  defp handle_post_in_place_error(socket, :keep_failed) do
    {:noreply,
     Phoenix.LiveView.put_flash(
       socket,
       :error,
       gettext(
         "The kept text was not put back: the text it would replace could not be kept as a copy first. Try again."
       )
     )}
  end

  defp handle_post_in_place_error(socket, :slug_already_exists) do
    {:noreply, Phoenix.LiveView.put_flash(socket, :error, slug_taken_message(socket))}
  end

  defp handle_post_in_place_error(socket, reason) do
    post_id = socket.assigns[:post] && socket.assigns.post[:uuid]
    Logger.warning("[Publishing.Editor] Save failed for post #{post_id}: #{inspect(reason)}")

    {:noreply,
     Phoenix.LiveView.put_flash(
       socket,
       :error,
       gettext("Couldn't save this post.") <> " " <> Errors.message(reason)
     )}
  end

  defp handle_post_update_result(socket, update_result, success_message, extra_assigns) do
    case update_result do
      {:ok, updated_post} ->
        broadcast_saved(socket, updated_post, @form_fields)

        flash_message =
          if socket.assigns.is_autosaving,
            do: nil,
            else: success_message

        # A new post's first save: the uuid this unsaved draft became, so
        # pictures added before it and still on their way are inserted into
        # this document — and no other (`Editor.same_body_doc?/2`).
        became_uuid =
          if socket.assigns[:is_new_post] && is_binary(updated_post[:uuid]),
            do: updated_post[:uuid],
            else: nil

        alias PhoenixKit.Modules.Publishing.Web.Editor.Forms
        form = updated_post |> Forms.post_form() |> preserve_live_buffers(socket)

        public_url = Helpers.build_public_url(updated_post, updated_post.language)

        socket =
          socket
          |> Phoenix.Component.assign(:post, updated_post)
          |> Editor.assign_page_trail(updated_post)
          |> Phoenix.Component.assign(:db_post_slug, updated_post[:slug])
          |> Phoenix.Component.assign(:public_url, public_url)
          |> Forms.assign_form_with_tracking(form)
          |> Phoenix.Component.assign(:content, updated_post.content)
          |> Phoenix.Component.assign(:available_languages, updated_post.available_languages)
          |> Helpers.mark_clean()
          |> Phoenix.Component.assign(extra_assigns)
          |> put_became_uuid(became_uuid)
          # The row exists now: the document goes live, keeping what is on
          # screen (a keystroke typed during the save included).
          |> Collaborative.sync(same_scope: true)
          |> maybe_patch_edit_url(updated_post)

        {:noreply,
         if(flash_message,
           do: Phoenix.LiveView.put_flash(socket, :info, flash_message),
           else: socket
         )}

      {:error, error} ->
        handle_post_update_error(socket, error)
    end
  end

  # Patch the address bar only when the edit URL actually changed — a new
  # post landing on its real UUID URL, or a save that moved to another
  # version. The edit URL is UUID-based, so routine saves (slug renames
  # included) resolve to the SAME url — and patching to it anyway re-ran
  # handle_params, whose DB reload clobbered any keystrokes whose debounced
  # event landed between the save and the reload: form reset from the DB,
  # mark_clean defusing the pending autosave, editor silently behind what
  # the writer typed until a full page refresh.
  defp maybe_patch_edit_url(socket, updated_post) do
    target =
      Helpers.build_edit_url(socket.assigns.group_slug, updated_post,
        lang: updated_post.language,
        version: updated_post[:version]
      )

    if target == socket.assigns[:current_edit_url] do
      socket
    else
      socket
      |> Phoenix.Component.assign(:current_edit_url, target)
      |> Phoenix.LiveView.push_patch(to: target)
    end
  end

  defp handle_post_update_error(socket, :invalid_format) do
    {:noreply,
     Phoenix.LiveView.put_flash(
       socket,
       :error,
       gettext(
         "Invalid slug format. Please use only lowercase letters, numbers, and hyphens (e.g. my-post-title)"
       )
     )}
  end

  defp handle_post_update_error(socket, :reserved_language_code) do
    {:noreply,
     Phoenix.LiveView.put_flash(
       socket,
       :error,
       gettext(
         "This slug is reserved because it's a language code (like 'en', 'es', 'fr'). Please choose a different slug to avoid routing conflicts."
       )
     )}
  end

  defp handle_post_update_error(socket, :slug_already_exists) do
    {:noreply, Phoenix.LiveView.put_flash(socket, :error, slug_taken_message(socket))}
  end

  defp handle_post_update_error(socket, :title_required) do
    {:noreply,
     Phoenix.LiveView.put_flash(
       socket,
       :error,
       gettext("Title is required.")
     )}
  end

  defp handle_post_update_error(socket, reason) do
    post_id = socket.assigns[:post] && socket.assigns.post[:uuid]
    Logger.warning("[Publishing.Editor] Update failed for post #{post_id}: #{inspect(reason)}")

    {:noreply,
     Phoenix.LiveView.put_flash(
       socket,
       :error,
       gettext("Couldn't save this post.") <> " " <> Errors.message(reason)
     )}
  end

  # Clear, actionable message for a duplicate post slug. Names the offending
  # slug (slugs are unique per group) so the user knows exactly what to change.
  defp slug_taken_message(socket) do
    slug =
      socket.assigns |> Map.get(:form, %{}) |> Map.get("slug", "") |> to_string() |> String.trim()

    if slug == "" do
      gettext(
        "That slug is already used by another post in this group. Please choose a different one."
      )
    else
      gettext(
        "The slug \"%{slug}\" is already used by another post in this group. Choose a different slug or change the title.",
        slug: slug
      )
    end
  end

  defp slug_constraint_error?(changeset) do
    Keyword.has_key?(changeset.errors, :slug) or
      Enum.any?(changeset.errors, fn
        {:group_uuid, {_, opts}} ->
          Keyword.get(opts, :constraint_name) == "idx_publishing_posts_group_slug"

        _ ->
          false
      end)
  end

  defp handle_post_creation_error(socket, :invalid_slug, _fallback_message) do
    {:noreply,
     Phoenix.LiveView.put_flash(
       socket,
       :error,
       gettext(
         "Invalid slug format. Please use only lowercase letters, numbers, and hyphens (e.g. my-post-title)"
       )
     )}
  end

  defp handle_post_creation_error(socket, :slug_already_exists, _fallback_message) do
    {:noreply, Phoenix.LiveView.put_flash(socket, :error, slug_taken_message(socket))}
  end

  defp handle_post_creation_error(socket, %Ecto.Changeset{} = changeset, fallback_message) do
    if slug_constraint_error?(changeset) do
      handle_post_creation_error(socket, :slug_already_exists, fallback_message)
    else
      group = socket.assigns[:group_slug]

      Logger.warning(
        "[Publishing.Editor] Post creation failed in #{group}: #{inspect(changeset.errors)}"
      )

      {:noreply,
       Phoenix.LiveView.put_flash(
         socket,
         :error,
         fallback_message <> " " <> Errors.message(changeset)
       )}
    end
  end

  defp handle_post_creation_error(socket, reason, fallback_message) do
    group = socket.assigns[:group_slug]
    Logger.warning("[Publishing.Editor] Post creation failed in #{group}: #{inspect(reason)}")

    {:noreply,
     Phoenix.LiveView.put_flash(
       socket,
       :error,
       fallback_message <> " " <> Errors.message(reason)
     )}
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp re_read_post(socket, language \\ nil, version \\ nil) do
    post = socket.assigns.post
    # Default to the editor's pinned version (current_version), not the latest —
    # reload_post/reload_translated_content/refresh_available_languages all run
    # while pinned to a specific version, and reading the latest would load the
    # wrong version's content and misdirect the next save (commit 59381a3's bug,
    # surviving in these sibling reload paths).
    version = version || socket.assigns[:current_version]
    Publishing.read_post_by_uuid(post.uuid, language, version)
  end

  defp invalidate_post_cache(group_slug, post) do
    # The render key is the uuid when the post has one (`build_cache_key/2`).
    # Clearing only the slug leaves that entry until the TTL.
    [post[:uuid], post[:slug]]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.each(&Renderer.invalidate_cache(group_slug, &1, post.language))
  end

  defp editor_language(assigns), do: Helpers.editor_language(assigns)

  # ============================================================================
  # Reload Operations
  # ============================================================================

  @doc """
  Reload content after AI translation completes for the current language.
  """
  @spec reload_translated_content(Phoenix.LiveView.Socket.t(), String.t(), atom()) ::
          Phoenix.LiveView.Socket.t()
  def reload_translated_content(socket, flash_msg, flash_level) do
    group_slug = socket.assigns.group_slug
    current_language = socket.assigns[:current_language]

    case re_read_post(socket, current_language) do
      {:ok, updated_post} ->
        current_version = socket.assigns[:current_version]
        form = Forms.post_form_with_primary_status(group_slug, updated_post, current_version)

        socket
        |> Phoenix.Component.assign(:post, %{updated_post | group: group_slug})
        |> Editor.assign_page_trail(updated_post)
        |> Forms.assign_form_with_tracking(form)
        |> Phoenix.Component.assign(:available_languages, updated_post.available_languages)
        |> Helpers.mark_clean()
        |> hand_over_translated_body(updated_post.content)
        |> Phoenix.LiveView.put_flash(flash_level, flash_msg)

      {:error, _reason} ->
        Phoenix.LiveView.put_flash(socket, flash_level, flash_msg)
    end
  end

  @doc """
  Refresh available_languages and language_statuses (for language switcher updates).
  """
  @spec refresh_available_languages(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_available_languages(socket) do
    case re_read_post(socket) do
      {:ok, updated_post} ->
        socket
        |> Phoenix.Component.assign(:available_languages, updated_post.available_languages)
        |> Phoenix.Component.assign(
          :post,
          socket.assigns.post
          |> Map.put(:available_languages, updated_post.available_languages)
          |> Map.put(:language_statuses, updated_post.language_statuses)
        )

      {:error, _reason} ->
        socket
    end
  end

  # A live document was handed the translation by its room already
  # (`Collab.replace_body/4`, from the translation's own save).
  defp hand_over_translated_body(socket, content) do
    if Collaborative.live?(socket),
      do: socket,
      else: Helpers.set_editor_content(socket, content)
  end
end
