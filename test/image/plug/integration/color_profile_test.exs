defmodule Image.Plug.Integration.ColorProfileTest do
  @moduledoc """
  Serves sources with a colour profile of their own through each provider,
  in each format, and checks that the response shows the colours of the
  source. How each CDN serves one was measured on 2026-12-12 for imgix and
  Cloudinary. For ImageKit it is from its documentation.
  """

  use ExUnit.Case, async: true
  import Plug.Test

  alias Image.ICCProfile

  @moduletag :tmp_dir

  @red [200, 50, 20]
  # The same colour in Display P3.
  @red_in_p3 [184, 63, 36]

  @cloudflare Image.Plug.Provider.Cloudflare
  @imgix Image.Plug.Provider.Imgix
  @cloudinary Image.Plug.Provider.Cloudinary
  @image_kit Image.Plug.Provider.ImageKit
  @iiif Image.Plug.Provider.IIIF

  setup %{tmp_dir: tmp_dir} do
    image = Image.new!(64, 48, color: @red)
    {:ok, wide} = Image.to_colorspace(image, :p3, [])
    {:ok, cmyk} = Image.to_colorspace(image, :cmyk)

    Image.write!(wide, Path.join(tmp_dir, "wide.png"))
    Image.write!(wide, Path.join(tmp_dir, "wide.jpg"), quality: 100)
    Image.write!(cmyk, Path.join(tmp_dir, "cmyk.jpg"), quality: 100)
    Image.write!(image, Path.join(tmp_dir, "plain.png"))
    :ok
  end

  defp fetch(provider, path, tmp_dir) do
    options =
      Image.Plug.init(
        provider: {provider, []},
        source_resolver: {Image.Plug.SourceResolver.File, root: tmp_dir},
        on_error: :status_text
      )

    conn = Image.Plug.call(conn(:get, path), options)
    assert conn.status == 200, "#{path}: #{conn.status} #{conn.resp_body}"
    Image.from_binary!(conn.resp_body)
  end

  defp assert_color(image, expected, tolerance, path) do
    actual = Enum.take(Image.get_pixel!(image, 20, 20), 3)

    for {value, wanted} <- Enum.zip(actual, expected) do
      assert_in_delta value, wanted, tolerance, "#{path}: #{inspect(actual)}"
    end
  end

  defp profile?(image) do
    match?({:ok, _profile}, ICCProfile.embedded(image))
  end

  test "Cloudflare, ImageKit and IIIF serve a source with a profile in sRGB", %{tmp_dir: tmp_dir} do
    paths =
      for source <- ["wide.png", "wide.jpg"],
          {provider, path} <- [
            {@cloudflare, "/cdn-cgi/image/format=jpeg/#{source}"},
            {@cloudflare, "/cdn-cgi/image/format=webp,metadata=none/#{source}"},
            {@cloudflare, "/cdn-cgi/image/format=avif,metadata=keep/#{source}"},
            {@cloudflare, "/cdn-cgi/image/width=40/#{source}"},
            {@image_kit, "/tr:f-jpg/#{source}"},
            {@image_kit, "/tr:f-png,cp-true/#{source}"},
            {@image_kit, "/#{source}"},
            {@iiif, "/iiif/3/#{source}/full/max/0/default.png"}
          ] do
        {provider, path}
      end

    for {provider, path} <- paths do
      image = fetch(provider, path, tmp_dir)
      assert_color(image, @red, 4, path)
      refute ICCProfile.required?(image), path

      # `metadata=keep` keeps the profile too, which is that of sRGB by then.
      assert profile?(image) == (path =~ "metadata=keep"), path
    end
  end

  test "imgix and Cloudinary serve the colours and the profile of the source", %{tmp_dir: tmp_dir} do
    for {provider, path} <- [
          {@imgix, "/wide.png"},
          {@imgix, "/wide.jpg"},
          {@imgix, "/wide.png?fm=jpg"},
          {@imgix, "/wide.png?fm=webp&w=40"},
          {@imgix, "/wide.png?fm=avif"},
          {@cloudinary, "/demo/image/upload/wide.png"},
          {@cloudinary, "/demo/image/upload/f_jpg,fl_force_strip/wide.png"},
          {@cloudinary, "/demo/image/upload/f_webp,w_40/wide.jpg"}
        ] do
      image = fetch(provider, path, tmp_dir)
      assert_color(image, @red_in_p3, 4, path)
      assert ICCProfile.required?(image), path
    end
  end

  test "a URL that asks for sRGB gets it without a profile", %{tmp_dir: tmp_dir} do
    for {provider, path} <- [
          {@imgix, "/wide.png?cs=srgb"},
          {@imgix, "/wide.png?cs=strip&fm=jpg"},
          {@cloudinary, "/demo/image/upload/cs_srgb/wide.png"},
          {@cloudinary, "/demo/image/upload/fl_strip_profile/wide.png"}
        ] do
      image = fetch(provider, path, tmp_dir)
      assert_color(image, @red, 4, path)
      refute profile?(image), path
    end
  end

  test "a CMYK source is served in sRGB by every provider", %{tmp_dir: tmp_dir} do
    for {provider, path} <- [
          {@cloudflare, "/cdn-cgi/image/format=jpeg/cmyk.jpg"},
          {@imgix, "/cmyk.jpg"},
          {@cloudinary, "/demo/image/upload/f_jpg/cmyk.jpg"},
          {@image_kit, "/tr:f-jpg/cmyk.jpg"},
          {@iiif, "/iiif/3/cmyk.jpg/full/max/0/default.jpg"}
        ] do
      image = fetch(provider, path, tmp_dir)
      assert Image.colorspace(image) == :srgb, path
      # Outside the colours that CMYK can hold.
      assert_color(image, @red, 25, path)
      refute profile?(image), path
    end
  end

  test "an effect shows the same colours whatever the profile of the source", %{tmp_dir: tmp_dir} do
    for {provider, before, later} <- [
          {@cloudflare, "/cdn-cgi/image/brightness=1.2,saturation=1.3,format=png/", ""},
          {@image_kit, "/tr:e-contrast,f-png/", ""},
          {@imgix, "/", "?bri=15&con=20&sat=10&gam=10&fm=png"}
        ] do
      from_plain = fetch(provider, before <> "plain.png" <> later, tmp_dir)
      from_wide = fetch(provider, before <> "wide.png" <> later, tmp_dir)
      {:ok, shown} = Image.to_colorspace(from_wide, :srgb)

      expected = Enum.take(Image.get_pixel!(from_plain, 20, 20), 3)
      assert_color(shown, expected, 5, before <> later)
    end
  end
end
