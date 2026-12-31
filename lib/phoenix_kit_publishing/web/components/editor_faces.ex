defmodule PhoenixKit.Modules.Publishing.Web.Components.EditorFaces do
  @moduledoc """
  The faces of the people editing something: beside a language or a version
  in the editor, on a post row of the group's post list.

  Renders core's `user_avatar_group/1`: a stacked group with "+N", spans
  only, so it is valid inside the buttons it sits in.

  `people` is a list of `%{user, name, uuid}` (`PresenceHelpers.faces/2`),
  each optionally with a `:detail` (e.g. the languages someone is in) that
  is added to the tooltip and label but never to the name the initials
  come from.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitPublishing.Gettext

  alias PhoenixKitWeb.Components.Core.UserInfo

  attr :people, :list, required: true
  attr :max, :integer, default: 3
  attr :size, :string, default: "xs", values: ~w(xs sm md)
  attr :scope, :any, default: nil
  attr :label, :string, default: nil, doc: "the tooltip; defaults to the names"
  attr :class, :any, default: nil
  attr :rest, :global

  def editor_faces(assigns) do
    assigns = assign(assigns, :label, assigns.label || names_label(assigns.people))

    ~H"""
    <span
      :if={@people != []}
      class={["inline-flex items-center align-middle", @class]}
      title={@label}
      role="group"
      aria-label={@label}
      {@rest}
    >
      <UserInfo.user_avatar_group
        people={@people}
        max={@max}
        size={@size}
        scope={@scope}
        tooltip={false}
      />
    </span>
    """
  end

  defp names_label(people) do
    case Enum.map(people, &label_name/1) do
      [] -> nil
      [one] -> gettext("%{name} is editing", name: one)
      names -> gettext("%{names} are editing", names: Enum.join(names, ", "))
    end
  end

  defp label_name(%{detail: detail, name: name}) when is_binary(detail) and detail != "",
    do: "#{name} (#{detail})"

  defp label_name(%{name: name}), do: name
end
