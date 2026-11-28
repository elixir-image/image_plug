defmodule Image.Plug.SourceFormatTest do
  use ExUnit.Case, async: true
  doctest Image.Plug.SourceFormat

  alias Image.Plug.{Error, SourceFormat}

  @fixture Path.expand("../../fixtures/images/sample.jpg", __DIR__)

  @svg ~s(<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"></svg>)

  @written [
    {".png", :png},
    {".webp", :webp},
    {".avif", :avif},
    {".gif", :gif},
    {".tif", :tiff}
  ]

  # The libheif in the precompiled libvips has no HEVC encoder, so
  # HEIC is checked only where this libvips can write it.
  @written_if_encodable [
    {".heic", :heif}
  ]

  defp head(path) do
    File.open!(path, [:read, :binary], &IO.binread(&1, 4096))
  end

  describe "sniff/1 and loaded/1" do
    @describetag :tmp_dir

    test "agree on every format libvips writes here", %{tmp_dir: tmp_dir} do
      image = Image.open!(@fixture)

      for {suffix, format} <- @written do
        path = Path.join(tmp_dir, "x" <> suffix)
        assert {:ok, _} = Image.write(image, path)
        assert_identified(path, suffix, format)
      end

      for {suffix, format} <- @written_if_encodable do
        path = Path.join(tmp_dir, "x" <> suffix)

        if match?({:ok, _}, Image.write(image, path)) do
          assert_identified(path, suffix, format)
        end
      end
    end

    test "identify a TIFF from a head too short for libtiff" do
      for head <- [<<"II", 42, 0, 8, 0, 0, 0>>, <<"MM", 0, 42, 0, 0, 0, 8>>, <<"II", 43, 0, 8>>] do
        assert SourceFormat.sniff(head) == {:ok, :tiff}
      end
    end

    test "identify a TIFF written by libvips from its first 4 KB", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "large.tif")
      {:ok, image} = Image.new(1_000, 1_000, color: :red)
      assert {:ok, _} = Image.write(image, path)

      assert SourceFormat.sniff(head(path)) == {:ok, :tiff}
    end

    test "identify a JPEG by content" do
      assert SourceFormat.sniff(head(@fixture)) == {:ok, :jpeg}
      assert SourceFormat.loaded(Image.open!(@fixture)) == {:ok, :jpeg}
    end

    test "identify an SVG whatever it is called", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "photo.jpg")
      File.write!(path, @svg)

      assert SourceFormat.sniff(head(path)) == {:ok, :svg}
      assert SourceFormat.loaded(Image.open!(path)) == {:ok, :svg}
    end
  end

  defp assert_identified(path, suffix, format) do
    assert SourceFormat.sniff(head(path)) == {:ok, format}, suffix

    opened = Image.open!(File.stream!(path, 2048, []))
    assert SourceFormat.loaded(opened) == {:ok, format}, suffix
  end

  describe "ensure_allowed/2" do
    test "refuses SVG and PDF under the default allow-list" do
      for format <- [:svg, :pdf, :tiff, :magick, :other] do
        assert {:error, %Error{tag: :unsupported_source_format}} =
                 SourceFormat.ensure_allowed(format, SourceFormat.default_formats())
      end
    end

    test "rejects a malformed allow-list" do
      for allowed <- [[], [:jpeg, :bmp], "jpeg", nil] do
        assert {:error, %Error{tag: :invalid_option}} =
                 SourceFormat.ensure_allowed(:jpeg, allowed)
      end
    end
  end
end
