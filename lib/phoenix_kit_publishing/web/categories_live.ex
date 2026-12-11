defmodule PhoenixKit.Modules.Publishing.Web.CategoriesLive do
  @moduledoc """
  Admin management for a group's category taxonomy (WordPress-parity),
  in the house folder-tree style (catalogue/entities patterns): a
  full-width indented tree table with handle-only drag reorder among
  siblings (SortableGrid), kebab row menus, a "Move to…" dialog for
  re-parenting (core's tree picker, self + descendants excluded),
  and a modal add/edit form. Routed at
  `/admin/publishing/categories/:group`.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitPublishing.Gettext

  import PhoenixKitWeb.Components.Core.EmptyState

  require Logger

  alias PhoenixKit.Modules.Publishing
  alias PhoenixKit.Modules.Publishing.Categories
  alias PhoenixKit.Modules.Publishing.PublishingCategory
  alias PhoenixKit.Modules.Publishing.PubSub, as: PublishingPubSub
  alias PhoenixKit.Modules.Publishing.Shared
  alias PhoenixKit.Modules.Publishing.SiteSettings
  alias PhoenixKit.Utils.Routes
  alias PhoenixKit.Utils.Tree
  alias PhoenixKitWeb.Components.TreePicker

  @impl true
  def mount(%{"group" => group_slug}, _session, socket) do
    case Publishing.fetch_group(group_slug) do
      {:ok, group} ->
        # Subscribed BEFORE the first read, so a change that lands between
        # the two is delivered rather than lost.
        if connected?(socket), do: PublishingPubSub.subscribe_to_categories(group_slug)

        {:ok,
         socket
         |> assign(:project_title, SiteSettings.project_title())
         |> assign(:page_title, gettext("Categories"))
         |> assign(:page_subtitle, group["name"])
         |> assign(:page_section, gettext("Publishing"))
         |> assign(:page_section_path, Routes.path("/admin/publishing"))
         |> assign(:page_crumbs, [
           %{
             label: group["name"] || group_slug,
             path: Routes.path("/admin/publishing/#{group_slug}")
           }
         ])
         |> assign(:current_path, Routes.path("/admin/publishing/categories/#{group_slug}"))
         |> assign(:group, group)
         |> assign(:group_slug, group_slug)
         |> assign(:editing, nil)
         |> assign(:form, blank_form())
         |> assign(:parent_pick, Tree.root_id())
         |> assign(:form_open, false)
         |> assign(:move, nil)
         |> reload_tree()}

      {:error, _} ->
        {:ok,
         socket
         |> put_flash(:error, gettext("The requested group could not be found."))
         |> push_navigate(to: Routes.path("/admin/publishing"))}
    end
  end

  @impl true
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # ===========================================================================
  # Form (modal)
  # ===========================================================================

  @impl true
  def handle_event("new", _params, socket),
    do: {:noreply, open_form(socket, blank_form(), nil)}

  def handle_event("new_child", %{"uuid" => parent_uuid}, socket),
    do: {:noreply, open_form(socket, blank_form(parent_uuid), nil)}

  def handle_event("edit", %{"uuid" => uuid}, socket) do
    case get_group_category(socket, uuid) do
      {:ok, category} ->
        params = %{
          "name" => category.name,
          "slug" => category.slug,
          "parent_uuid" => category.parent_uuid || "",
          "description" => category.description || "",
          "position" => to_string(category.position),
          "color" => PublishingCategory.color(category) || "",
          "icon" => PublishingCategory.icon(category) || "",
          "seo_title" => PublishingCategory.seo_title(category) || "",
          "seo_description" => PublishingCategory.seo_description(category) || ""
        }

        {:noreply, open_form(socket, to_form(params, as: :category), category.uuid)}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Category not found")) |> reload_tree()}
    end
  end

  def handle_event("cancel_form", _params, socket) do
    {:noreply, close_form(socket)}
  end

  def handle_event("validate", %{"category" => params}, socket) do
    params = Map.put(params, "parent_uuid", parent_param(socket.assigns.parent_pick))
    {:noreply, assign(socket, :form, to_form(params, as: :category))}
  end

  def handle_event("save", %{"category" => params}, socket) do
    attrs =
      params
      |> Map.take(["name", "slug", "description", "position" | PublishingCategory.display_keys()])
      |> put_parent(socket)
      # A cleared position input arrives as "" — Ecto would cast it to nil and
      # the DB rejects NULL; treat blank as the 0 default instead.
      |> Map.update("position", "0", fn
        "" -> "0"
        value -> value
      end)

    opts = [actor_uuid: Shared.actor_uuid_from_socket(socket)]

    result =
      case socket.assigns.editing do
        nil -> Categories.create_category(socket.assigns.group_slug, attrs, opts)
        uuid -> Categories.update_category(uuid, attrs, opts)
      end

    case result do
      {:ok, _category} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           if(socket.assigns.editing,
             do: gettext("Category updated"),
             else: gettext("Category created")
           )
         )
         |> close_form()
         |> reload_tree()}

      {:error, %Ecto.Changeset{} = changeset} ->
        changeset = translate_display_errors(changeset)

        {:noreply,
         socket
         |> put_flash(:error, changeset_error_message(changeset))
         |> assign(:form, to_form(changeset, as: :category))}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, parent_error_message(reason))
         |> assign(:form, to_form(params, as: :category))}
    end
  end

  # ===========================================================================
  # Move to… (re-parent dialog)
  # ===========================================================================

  def handle_event("open_move", %{"uuid" => uuid}, socket) do
    case get_group_category(socket, uuid) do
      {:ok, category} ->
        {:noreply,
         socket
         |> assign(:form_open, false)
         |> assign(:editing, nil)
         |> assign(:move, %{
           uuid: uuid,
           name: category.name,
           parent_uuid: category.parent_uuid || "",
           pick: category.parent_uuid || Tree.root_id(),
           tree: parent_tree(socket.assigns.tree, uuid)
         })}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Category not found")) |> reload_tree()}
    end
  end

  def handle_event("cancel_move", _params, socket) do
    {:noreply, assign(socket, :move, nil)}
  end

  # The target is the server's pick (`move.pick`), not the posted value — a
  # crafted or stale post cannot move the category elsewhere.
  def handle_event("confirm_move", _params, socket) do
    parent_uuid = socket.assigns.move && parent_param(socket.assigns.move.pick)

    case socket.assigns.move do
      # The picker opens on the current parent, so submitting the
      # dialog untouched must do nothing. Without this, moving to the parent a
      # row already has appends it at the end of its own sibling group — a
      # silent reorder from one careless click on the DEFAULT state.
      %{parent_uuid: current} when current == parent_uuid ->
        {:noreply, assign(socket, :move, nil)}

      %{uuid: uuid} ->
        opts = [actor_uuid: Shared.actor_uuid_from_socket(socket)]

        case Categories.move_category(uuid, parent_uuid, opts) do
          {:ok, _} ->
            {:noreply,
             socket
             |> put_flash(:info, gettext("Category moved"))
             |> assign(:move, nil)
             |> reload_tree()}

          {:error, %Ecto.Changeset{} = changeset} ->
            {:noreply, put_flash(socket, :error, changeset_error_message(changeset))}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, parent_error_message(reason))}
        end

      nil ->
        {:noreply, socket}
    end
  end

  # ===========================================================================
  # Drag reorder (SortableGrid)
  # ===========================================================================

  def handle_event("reorder_categories", %{"ordered_ids" => ordered_ids} = params, socket)
      when is_list(ordered_ids) do
    moved_id = params["moved_id"]
    opts = [actor_uuid: Shared.actor_uuid_from_socket(socket)]

    case Categories.reorder_categories(socket.assigns.group_slug, ordered_ids, opts) do
      # changed == 0 means nothing moved — most often a drop ACROSS parents,
      # which the context discards by design. Flashing green there tells the
      # user a reparent happened while the row snaps back.
      {:ok, 0} ->
        {:noreply,
         socket
         |> put_flash(:warning, gettext("Order unchanged — use “Move to…” to change a parent."))
         |> reload_tree()}

      {:ok, _changed} ->
        {:noreply,
         socket
         |> reload_tree()
         |> flash_reorder(moved_id, :ok)}

      {:error, _} ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("Failed to save the new order"))
         |> reload_tree()
         |> flash_reorder(moved_id, :error)}
    end
  end

  # Defensive: malformed payloads from a misbehaving client.
  def handle_event("reorder_categories", _params, socket) do
    {:noreply, put_flash(socket, :error, gettext("Failed to save the new order"))}
  end

  # ===========================================================================
  # Delete
  # ===========================================================================

  def handle_event("delete", %{"uuid" => uuid}, socket) do
    with {:ok, _category} <- get_group_category(socket, uuid),
         {:ok, _} <-
           Categories.delete_category(uuid, actor_uuid: Shared.actor_uuid_from_socket(socket)) do
      socket = if socket.assigns.editing == uuid, do: close_form(socket), else: socket

      socket =
        case socket.assigns.move do
          %{uuid: ^uuid} -> assign(socket, :move, nil)
          _ -> socket
        end

      {:noreply,
       socket
       |> put_flash(:info, gettext("Category deleted — its children moved to the top level"))
       |> reload_tree()}
    else
      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Couldn't delete this category."))}
    end
  end

  # A parent picked in the form. The server owns it (`parent_pick`): the
  # picker renders — and its hidden input posts — from this assign, so a
  # validate still carrying the old value cannot undo the pick.
  @impl true
  def handle_info({TreePicker, "category-parent-picker", id}, socket),
    do: {:noreply, assign(socket, :parent_pick, id)}

  # A parent picked in the Move dialog; the dialog's form posts it on Move.
  def handle_info(
        {TreePicker, "category-move-picker", id},
        %{assigns: %{move: %{} = move}} = socket
      ),
      do: {:noreply, assign(socket, :move, %{move | pick: id})}

  # Another admin changed this group's tree. The page reloads it; an open
  # form or Move dialog stays open — its parent tree is re-pruned inside
  # `reload_tree/1`, so the change shows up there too.
  def handle_info({:categories_changed, _group_slug}, socket),
    do: {:noreply, reload_tree(socket)}

  def handle_info(msg, socket) do
    Logger.debug("[Publishing.CategoriesLive] unhandled message: #{inspect(msg)}")
    {:noreply, socket}
  end

  # ===========================================================================
  # Helpers
  # ===========================================================================

  defp close_form(socket) do
    socket
    |> assign(:editing, nil)
    |> assign(:form, blank_form())
    |> assign(:form_open, false)
    |> refresh_parent_tree()
  end

  # Page-scope guard: every uuid arriving from the client must belong to
  # THIS group — a crafted event can't touch another group's taxonomy.
  defp get_group_category(socket, uuid) do
    group_uuid = socket.assigns.group["uuid"]

    case Categories.fetch_category(uuid) do
      {:ok, %{group_uuid: ^group_uuid} = category} -> {:ok, category}
      {:ok, _foreign} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp flash_reorder(socket, moved_id, status) when is_binary(moved_id) do
    push_event(socket, "sortable:flash", %{uuid: moved_id, status: to_string(status)})
  end

  # nil (no moved row reported) or a crafted non-binary value — no flash.
  defp flash_reorder(socket, _moved_id, _status), do: socket

  defp blank_form(parent_uuid \\ "") do
    to_form(
      %{
        "name" => "",
        "slug" => "",
        "parent_uuid" => parent_uuid,
        "description" => "",
        "position" => "0",
        "color" => "",
        "icon" => "",
        "seo_title" => "",
        "seo_description" => ""
      },
      as: :category
    )
  end

  defp reload_tree(socket) do
    tree = Categories.list_tree(socket.assigns.group_slug)
    counts = Categories.published_post_counts(socket.assigns.group_slug)

    # Drag handles only show where dragging can do something: >1 sibling.
    sibling_counts =
      tree
      |> Enum.map(fn {category, _depth} -> category.parent_uuid end)
      |> Enum.frequencies()

    # Categories with children get a folder icon.
    parents_with_children =
      tree
      |> Enum.map(fn {category, _depth} -> category.parent_uuid end)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    socket
    |> assign(:tree, tree)
    |> assign(:counts, counts)
    |> assign(:sibling_counts, sibling_counts)
    |> assign(:parents_with_children, parents_with_children)
    |> refresh_parent_tree()
    |> refresh_move_tree()
  end

  # The Move dialog's target tree was a snapshot taken when it opened, so a
  # category created or moved by another admin while it sat open was not
  # offered. Re-prune it from the fresh tree, keeping the pick.
  defp refresh_move_tree(%{assigns: %{move: %{uuid: uuid} = move, tree: tree}} = socket),
    do: assign(socket, :move, %{move | tree: parent_tree(tree, uuid)})

  defp refresh_move_tree(socket), do: socket

  # Precomputed on tree/editing changes, not per render (validate fires per
  # keystroke).
  defp refresh_parent_tree(socket),
    do: assign(socket, :parent_tree, parent_tree(socket.assigns.tree, socket.assigns[:editing]))

  # Opening the form takes its parent from the form's params; from then on
  # only a pick changes it.
  defp open_form(socket, form, editing) do
    pick = parent_pick(form)

    socket
    |> assign(:editing, editing)
    |> assign(:form, form)
    |> assign(:parent_pick, pick)
    |> assign(:parent_at_open, pick)
    |> assign(:form_open, true)
    |> assign(:move, nil)
    |> refresh_parent_tree()
  end

  # A new category always names its parent. An edit names it only when the
  # picker was touched: the pick is a snapshot from when the form opened, and
  # a move made elsewhere since (the Move dialog, another admin) must not be
  # undone by a rename pressed on a stale form. It also keeps renames off the
  # group's row lock, which only re-parents need.
  defp put_parent(attrs, %{assigns: %{editing: nil}} = socket),
    do: Map.put(attrs, "parent_uuid", parent_param(socket.assigns.parent_pick))

  defp put_parent(attrs, socket) do
    if socket.assigns.parent_pick == socket.assigns.parent_at_open,
      do: attrs,
      else: Map.put(attrs, "parent_uuid", parent_param(socket.assigns.parent_pick))
  end

  # The parent picker's tree: every category, nested, under a row that means
  # no parent — without `excluding` and everything under it, which would
  # make a cycle. The context re-checks; this keeps invalid picks out.
  defp parent_tree(tree, excluding) do
    nodes =
      tree
      |> Enum.map(&elem(&1, 0))
      |> Tree.from_flat(node: &%{name: &1.name, icon: "hero-tag"})
      |> Tree.prune(List.wrap(excluding))

    [Tree.root(gettext("None (top level)"), nodes)]
  end

  defp parent_param(pick), do: if(pick == Tree.root_id(), do: "", else: pick)

  # The form's parent field is a params map value; the picker reads it as a
  # row id, "root" for none.
  defp parent_pick(form) do
    case form[:parent_uuid].value do
      uuid when is_binary(uuid) and uuid != "" -> uuid
      _ -> Tree.root_id()
    end
  end

  defp changeset_error_message(%Ecto.Changeset{errors: errors}) do
    display_error =
      Enum.find_value(PublishingCategory.display_error_keys(), &Keyword.get(errors, &1))

    cond do
      Keyword.has_key?(errors, :slug) or Keyword.has_key?(errors, :group_uuid) ->
        gettext("That slug is already used in this group.")

      display_error ->
        elem(display_error, 0)

      true ->
        gettext("Couldn't save this category — check the fields and try again.")
    end
  end

  # The schema's colour, icon and SEO errors in the admin's language, so the
  # input under which each shows and the flash both read as a sentence.
  defp translate_display_errors(%Ecto.Changeset{errors: errors} = changeset) do
    keys = PublishingCategory.display_error_keys()

    errors =
      Enum.map(errors, fn
        {key, {_message, opts}} = error ->
          if key in keys, do: {key, {display_error_text(key, opts), []}}, else: error
      end)

    %{changeset | errors: errors}
  end

  defp display_error_text(:color, _opts),
    do: gettext("Use a hex colour such as #4f46e5 or a theme colour such as primary.")

  defp display_error_text(:icon, _opts),
    do: gettext("Use a Heroicons name such as hero-cube.")

  defp display_error_text(:seo_title, opts),
    do: gettext("The SEO title can be at most %{count} characters.", count: opts[:count])

  defp display_error_text(:seo_description, opts),
    do: gettext("The SEO description can be at most %{count} characters.", count: opts[:count])

  defp parent_error_message(:category_cycle),
    do: gettext("A category can't be moved under one of its own subcategories.")

  defp parent_error_message(:parent_wrong_group),
    do: gettext("The parent must belong to the same group.")

  defp parent_error_message(:parent_not_found),
    do: gettext("That parent no longer exists.")

  defp parent_error_message(_), do: gettext("Couldn't save this category.")

  # The tree's indent as a class (literal, so Tailwind sees each one) rather
  # than an inline `style`; deeper levels share the last step.
  defp depth_indent(0), do: nil
  defp depth_indent(1), do: "pl-5"
  defp depth_indent(2), do: "pl-10"
  defp depth_indent(3), do: "pl-15"
  defp depth_indent(_), do: "pl-20"

  @impl true
  def render(assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6">
      <.admin_page_header>
        <:actions>
          <.button type="button" size="sm" phx-click="new">
            <.icon name="hero-plus" class="w-4 h-4" />
            {gettext("New category")}
          </.button>
        </:actions>
      </.admin_page_header>

      <div class="card bg-base-100 shadow-sm border border-base-200">
        <div class="card-body p-4">
          <%= if @tree == [] do %>
            <.empty_state
              icon="hero-tag"
              title={gettext("No categories yet — create the first one.")}
              class="py-8"
            >
              <.button type="button" size="sm" phx-click="new">
                <.icon name="hero-plus" class="w-4 h-4" />
                {gettext("New category")}
              </.button>
            </.empty_state>
          <% else %>
            <.table_default variant="zebra" size="sm" wrapper_class="">
              <.table_default_header>
                <tr>
                  <.drag_handle_header_cell />
                  <.table_default_header_cell>{gettext("Name")}</.table_default_header_cell>
                  <.table_default_header_cell>{gettext("Slug")}</.table_default_header_cell>
                  <.table_default_header_cell class="text-right">
                    {gettext("Posts")}
                  </.table_default_header_cell>
                  <.table_default_header_cell class="w-px" />
                </tr>
              </.table_default_header>
              <.sortable_tbody
                id="categories-tree"
                event="reorder_categories"
                enabled={length(@tree) > 1}
              >
                <%!-- A right-click on the row opens its ⋮ menu at the pointer,
                  as on the kit's other lists. --%>
                <.sortable_row
                  :for={{category, depth} <- @tree}
                  item_id={category.uuid}
                  data-row-menu-context
                >
                  <%= if Map.get(@sibling_counts, category.parent_uuid, 0) > 1 do %>
                    <.drag_handle_cell title={gettext("Drag to reorder (among siblings)")} />
                  <% else %>
                    <td class="w-8"></td>
                  <% end %>
                  <.table_default_cell>
                    <div class={["flex min-w-0 items-center gap-2", depth_indent(depth)]}>
                      <%= if MapSet.member?(@parents_with_children, category.uuid) do %>
                        <.icon name="hero-folder" class="w-4 h-4 shrink-0 text-warning" />
                      <% else %>
                        <.icon name="hero-tag" class="w-4 h-4 shrink-0 text-base-content/40" />
                      <% end %>
                      <span class="font-medium min-w-0 wrap-anywhere" data-category-name>{category.name}</span>
                    </div>
                  </.table_default_cell>
                  <.table_default_cell class="font-mono text-xs text-base-content/60">
                    <%!-- One line, cut with "…" (full slug on hover): a slug
                      has no spaces, so it would otherwise set the column's
                      width and push the table off a phone. --%>
                    <span
                      class="block max-w-24 truncate sm:max-w-48 lg:max-w-xs"
                      title={category.slug}
                      data-category-slug
                    >
                      {category.slug}
                    </span>
                  </.table_default_cell>
                  <.table_default_cell class="text-right tabular-nums">
                    {Map.get(@counts, category.uuid, 0)}
                  </.table_default_cell>
                  <.table_default_cell class="text-right">
                    <.table_row_menu mode="auto" id={"cat-menu-#{category.uuid}"}>
                      <.table_row_menu_button
                        phx-click="edit"
                        phx-value-uuid={category.uuid}
                        icon="hero-pencil-square"
                        label={gettext("Edit")}
                      />
                      <.table_row_menu_button
                        phx-click="new_child"
                        phx-value-uuid={category.uuid}
                        icon="hero-plus"
                        label={gettext("New subcategory")}
                      />
                      <.table_row_menu_button
                        phx-click="open_move"
                        phx-value-uuid={category.uuid}
                        icon="hero-folder-arrow-down"
                        label={gettext("Move to…")}
                        variant="secondary"
                      />
                      <.table_row_menu_divider />
                      <.table_row_menu_button
                        phx-click="delete"
                        phx-value-uuid={category.uuid}
                        phx-disable-with={gettext("Deleting…")}
                        icon="hero-trash"
                        label={gettext("Delete")}
                        variant="error"
                        data-confirm={
                          gettext(
                            "Delete “%{name}”? Its subcategories move to the top level and posts lose this category.",
                            name: category.name
                          )
                        }
                      />
                    </.table_row_menu>
                  </.table_default_cell>
                </.sortable_row>
              </.sortable_tbody>
            </.table_default>
          <% end %>
        </div>
      </div>

      <%!-- Add / edit form (modal) --%>
      <.modal show={@form_open} on_close="cancel_form" id="category-form-modal">
        <:title>
          <%= if @editing do %>
            {gettext("Edit category")}
          <% else %>
            {gettext("New category")}
          <% end %>
        </:title>
        <.form
          for={@form}
          id="category-form"
          phx-change="validate"
          phx-submit="save"
          class="space-y-3"
        >
          <.input field={@form[:name]} label={gettext("Name")} required />
          <.input
            field={@form[:slug]}
            label={gettext("Slug")}
            placeholder={gettext("auto from the name")}
          />
          <div>
            <.label>{gettext("Parent")}</.label>
            <.live_component
              module={TreePicker}
              id="category-parent-picker"
              tree={@parent_tree}
              value={@parent_pick}
              field
              name="category[parent_uuid]"
            />
          </div>
          <.input field={@form[:position]} type="number" label={gettext("Position")} />
          <.textarea field={@form[:description]} label={gettext("Description")} rows="2" />
          <div class="grid gap-3 sm:grid-cols-2">
            <div>
              <.input
                field={@form[:color]}
                label={gettext("Colour")}
                placeholder={gettext("#4f46e5 or primary")}
                list="category-color-tokens"
              />
              <datalist id="category-color-tokens">
                <option :for={token <- PublishingCategory.colors()} value={token} />
              </datalist>
            </div>
            <div>
              <.input
                field={@form[:icon]}
                label={gettext("Icon")}
                placeholder="hero-cube"
                list="category-icon-suggestions"
              />
              <datalist id="category-icon-suggestions">
                <option :for={icon <- PublishingCategory.suggested_icons()} value={icon} />
              </datalist>
              <div
                :if={@form[:icon].value not in [nil, ""]}
                class="mt-1 flex items-center gap-2 text-xs text-base-content/60"
                data-icon-preview
              >
                <.icon name={@form[:icon].value} class="size-4" />
                <span :if={@form[:icon].value not in PublishingCategory.suggested_icons()}>
                  {gettext("Not in the suggested set: shows only if the site's CSS includes it.")}
                </span>
              </div>
            </div>
          </div>
          <p class="text-xs text-base-content/60 -mt-1">
            {gettext(
              "Shown on the category's chips. Colour: a hex value or a theme colour; icon: a Heroicons name."
            )}
          </p>
          <.input field={@form[:seo_title]} label={gettext("SEO title")} />
          <.textarea
            field={@form[:seo_description]}
            label={gettext("SEO description")}
            rows="2"
          />
          <.form_actions
            cancel_click="cancel_form"
            submit_label={if @editing, do: gettext("Save"), else: gettext("Create")}
            class="pt-2"
          />
        </.form>
      </.modal>

      <%!-- Move to… (re-parent dialog) --%>
      <.modal show={@move != nil} on_close="cancel_move" id="category-move-modal">
        <:title>
          <.icon name="hero-folder-arrow-down" class="w-5 h-5 shrink-0" />
          <span class="min-w-0 wrap-anywhere">{gettext("Move “%{name}”", name: @move && @move.name)}</span>
        </:title>
        <.form for={to_form(%{}, as: :move)} id="category-move-form" phx-submit="confirm_move">
          <div :if={@move}>
            <.label>{gettext("New parent")}</.label>
            <.live_component
              module={TreePicker}
              id="category-move-picker"
              tree={@move.tree}
              value={@move.pick}
              current={if @move.parent_uuid == "", do: Tree.root_id(), else: @move.parent_uuid}
              name="move[parent_uuid]"
            />
          </div>
          <.form_actions
            cancel_click="cancel_move"
            submit_label={gettext("Move")}
            submitting_label={gettext("Moving…")}
            class="pt-4"
          />
        </.form>
      </.modal>
    </div>
    """
  end
end
