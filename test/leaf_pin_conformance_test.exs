defmodule PhoenixKitPublishing.LeafPinConformanceTest do
  use ExUnit.Case, async: true

  # 0.14.2 is the floor: it stops hybrid mode deleting inline HTML and images
  # from a paragraph being edited (#31) and storing toolbar superscript and
  # inline components escaped (#32); 0.14.1 stopped stored strikethrough,
  # tables and empty lines being lost (#17, #18) and live editing's first edit
  # becoming the baseline (#20). Core 3.11, this module's floor, requires 0.14,
  # and the editor passes `style_nonce` (0.13.5) to `<.leaf_editor>`, whose
  # declared attributes warn on an older Leaf. Before that, 0.10.1 carried the fixes this
  # editor walks into (`insert_markdown` text arriving backslash-escaped, text
  # after a `[[…]]` link dropped on save) and 0.9.0 `tag_previews`/`media_url`.
  test "Leaf is 0.14.2 or later, without excluding later 0.x minors" do
    {:leaf, requirement} =
      Enum.find(Mix.Project.config()[:deps], &(elem(&1, 0) == :leaf))

    for version <- ["0.9.0", "0.10.1", "0.13.5", "0.13.9", "0.14.0", "0.14.1", "1.0.0"] do
      refute Version.match?(version, requirement)
    end

    for version <- ["0.14.2", "0.14.9", "0.15.0", "0.99.0"] do
      assert Version.match?(version, requirement)
    end
  end
end
