defmodule PhoenixKit.Modules.Publishing.Web.Components.EditorFaces do
  @moduledoc """
  The faces of the people editing something: beside a language or a version
  in the editor, on a post row of the group's post list.

  Renders core's `user_avatar_group/1` when the loaded core has it (a
  stacked group with "+N" and the names in a tooltip), and otherwise a small
  stack of core's `user_avatar/1` — the component every core in this
  module's range ships — so the faces show on a released core too.

  `people` is a list of `%{user, name, uuid}` (`PresenceHelpers.faces/2`).
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitPublishing.Gettext

  import PhoenixKitWeb.Components.Core.UserInfo, only: [user_avatar: 1]

  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKitWeb.Components.Core.UserInfo

  attr :people, :list, required: true
  attr :max, :integer, default: 3
  attr :size, :string, default: "xs", values: ~w(xs sm md)
  attr :scope, :any, default: nil
  attr :label, :string, default: nil, doc: "the tooltip; defaults to the names"
  attr :class, :any, default: nil
  attr :rest, :global

  def editor_faces(assigns) do
    assigns =
      assigns
      |> assign(:label, assigns.label || names_label(assigns.people))
      |> assign(:core?, core_group?())

    ~H"""
    <span
      :if={@people != []}
      class={["inline-flex items-center align-middle", @class]}
      title={@label}
      {@rest}
    >
      <%= if @core? do %>
        {core_group(%{
          people: @people,
          max: @max,
          size: @size,
          scope: @scope,
          tooltip: false
        })}
      <% else %>
        <span class="inline-flex items-center -space-x-1.5" aria-label={@label} role="img">
          <.user_avatar
            :for={person <- Enum.take(@people, @max)}
            user={person.user}
            name={person.name}
            size={@size}
            gravatar={gravatar?(@scope)}
            class="ring-2 ring-base-100"
          />
          <span
            :if={length(@people) > @max}
            class="relative inline-flex items-center justify-center w-6 h-6 rounded-full ring-2 ring-base-100 bg-base-300 text-[10px] font-semibold text-base-content/70"
          >
            +{length(@people) - @max}
          </span>
        </span>
      <% end %>
    </span>
    """
  end

  @doc false
  # Whether the loaded core ships `user_avatar_group/1`.
  @spec core_group?() :: boolean()
  def core_group? do
    Code.ensure_loaded?(UserInfo) and function_exported?(UserInfo, :user_avatar_group, 1)
  end

  # Called at runtime, never named at compile time, so a core without the
  # component compiles this module cleanly. A function component called
  # directly gets every attr it reads, defaults included.
  defp core_group(attrs) do
    assigns =
      Map.merge(
        %{
          __changed__: nil,
          extra: nil,
          gravatar: nil,
          drawer: false,
          class: nil,
          rest: %{}
        },
        attrs
      )

    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    apply(UserInfo, :user_avatar_group, [assigns])
  end

  defp gravatar?(scope), do: Scope.has_module_access?(scope, "users")

  defp names_label(people) do
    case Enum.map(people, & &1.name) do
      [] -> nil
      [one] -> gettext("%{name} is editing", name: one)
      names -> gettext("%{names} are editing", names: Enum.join(names, ", "))
    end
  end
end
