defmodule PhoenixKit.Modules.Publishing.BodyImagesTest do
  @moduledoc """
  Pictures pasted or dropped into the body (issue #73): what is refused
  before anything is stored. Storing itself is core's
  `Storage.store_file_in_buckets/7`, the media picker's upload path.
  """

  use ExUnit.Case, async: true

  alias PhoenixKit.Modules.Publishing.BodyImages

  @user "0198d3e2-0000-7000-8000-0000000000aa"
  @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, "IHDR">>

  defp data_url(bytes, mime \\ "image/png"), do: "data:#{mime};base64," <> Base.encode64(bytes)

  test "a paste over the cap is refused before it is decoded" do
    huge = String.duplicate("A", div(BodyImages.max_bytes() * 4, 3) + 100)

    assert BodyImages.store_data_url("data:image/png;base64," <> huge, "x.png", @user) ==
             {:error, :too_large}
  end

  test "an SVG is refused, whatever it is called or claims to be" do
    svg = ~s|<svg xmlns="http://www.w3.org/2000/svg" onload="alert(1)"></svg>|

    assert BodyImages.store_data_url(data_url(svg, "image/png"), "cat.png", @user) ==
             {:error, :not_an_image}

    assert BodyImages.store_data_url(data_url(svg, "image/svg+xml"), "x.svg", @user) ==
             {:error, :not_an_image}
  end

  test "a format browsers do not paint is refused" do
    tiff = <<"II", 42, 0, 8, 0, 0, 0>> <> :binary.copy(<<0>>, 32)
    assert BodyImages.store_data_url(data_url(tiff), "scan.tif", @user) == {:error, :not_an_image}
  end

  test "a malformed data URL is refused" do
    assert BodyImages.store_data_url("data:image/png,not-base64", "x", @user) ==
             {:error, :invalid}

    assert BodyImages.store_data_url("data:image/png;base64,***", "x", @user) ==
             {:error, :invalid}

    assert BodyImages.store_data_url("https://example.test/x.png", "x", @user) ==
             {:error, :invalid}

    assert BodyImages.store_data_url(data_url(""), "x", @user) == {:error, :invalid}
    assert BodyImages.store_data_url(nil, "x", @user) == {:error, :invalid}
  end

  test "nothing is stored without a signed-in person" do
    assert BodyImages.store_data_url(data_url(@png), "x.png", nil) == {:error, :no_user}
  end

  @tag :tmp_dir
  test "a dropped file over the upload cap is refused", %{tmp_dir: dir} do
    path = Path.join(dir, "big.png")
    File.write!(path, @png)
    assert BodyImages.store_path(path, "big.png", @user, 4) == {:error, :too_large}
  end

  @tag :tmp_dir
  test "a dropped file that is not a picture is refused", %{tmp_dir: dir} do
    path = Path.join(dir, "notes.png")
    File.write!(path, "just text, named like a picture")
    assert BodyImages.store_path(path, "notes.png", @user) == {:error, :not_an_image}
  end
end
