defmodule PhoenixKit.Modules.Publishing.Web.RtlClassesTest do
  @moduledoc """
  The editor's header and the component form read in a right-to-left
  language too: spacing and alignment that follow the text direction use
  the logical utilities (`me-1`, `ms-auto`, `text-start`), not the
  physical ones, which stay on the left or right whatever the direction.
  """

  use ExUnit.Case, async: true

  @files ~w(lib/phoenix_kit_publishing/web/editor.ex
            lib/phoenix_kit_publishing/web/editor/component_dialog.ex)

  @physical ~w(mr-1 ml-auto text-left)

  for file <- @files do
    test "#{Path.basename(file)} has no physical #{Enum.join(@physical, ", ")}" do
      source = File.read!(unquote(file))

      for class <- @physical do
        refute source =~ ~r/(?<![\w:-])#{class}(?![\w-])/,
               "#{unquote(file)} uses #{class}"
      end
    end
  end
end
