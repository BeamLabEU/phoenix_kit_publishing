defmodule PhoenixKit.Modules.Publishing.Web.Editor.MediaNamesTest do
  @moduledoc """
  What a picked file's name becomes: a picture's alt text leaves out a name
  that says nothing about it, a title (an audio player's) keeps it.
  """

  use PhoenixKitPublishing.DataCase, async: true

  import PhoenixKitPublishing.Test.MediaFixtures

  alias PhoenixKit.Modules.Publishing.Web.Editor.Helpers

  defp named(name), do: file!(%{original_file_name: name}).uuid

  test "a picture gets no alt text from a name that says nothing" do
    for name <- ["image.png", "Image.png", "IMG_1234.jpg", "Capture d'écran 2026.png", "7.png"] do
      refute Helpers.image_component_markup(named(name)) =~ "alt=", name
    end
  end

  test "a name that only starts like a generic one is kept" do
    assert Helpers.image_component_markup(named("Capture_the_flag.png")) =~
             ~s(alt="Capture the flag")
  end

  test "a title keeps the file's name, whatever it is" do
    assert Helpers.media_title(named("01.mp3")) == "01"
    assert Helpers.media_title(named("untitled.mp3")) == "untitled"
    assert Helpers.media_title(named("_.mp3")) == "Image"
  end
end
