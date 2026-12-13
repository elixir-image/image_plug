defmodule Image.Plug.Pipeline.ShrinkOnLoadTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias Image.Plug.Pipeline.{Interpreter, Normaliser, ShrinkOnLoad}
  alias Image.Plug.Provider

  doctest ShrinkOnLoad

  @fixtures Path.expand("../../../fixtures/images", __DIR__)

  # Wraps the File resolver and tells the test which `:shrink` it was given.
  defmodule ReportingResolver do
    @behaviour Image.Plug.SourceResolver

    @impl Image.Plug.SourceResolver
    def load(source, options) do
      {report_to, options} = Keyword.pop(options, :report_to)
      send(report_to, {:shrink, Keyword.get(options, :shrink)})
      Image.Plug.SourceResolver.File.load(source, options)
    end
  end

  defp pipeline(Provider.Imgix, url) do
    {:ok, pipeline} = Provider.Imgix.Options.parse(url, [])
    normalised(pipeline)
  end

  defp pipeline(Provider.IIIF, url) do
    [region, size, rotation, quality] = String.split(url, "/")
    {:ok, pipeline} = Provider.IIIF.Options.parse({region, size, rotation, quality}, [])
    normalised(pipeline)
  end

  defp pipeline(provider, url) do
    {:ok, pipeline} = Module.concat(provider, Options).parse(url)
    normalised(pipeline)
  end

  defp normalised(pipeline) do
    {:ok, pipeline} = Normaliser.normalise(pipeline)
    pipeline
  end

  defp fixture(name) do
    File.read!(Path.join(@fixtures, name))
  end

  # Renders `binary` as the plug does with shrink-on-load, and from the
  # whole image.
  defp render_both(pipeline, binary) do
    {:ok, whole} = Interpreter.execute(pipeline, Image.from_binary!(binary), output_format: :png)
    shrink = ShrinkOnLoad.shrink_function(pipeline)
    assert is_function(shrink, 1)
    test = self()

    reported = fn header ->
      send(test, {:source_size, {Image.width(header), Image.height(header)}})
      shrink.(header)
    end

    {:ok, opened} = Image.from_binary(binary, shrink: reported)
    assert_received {:source_size, size}

    {:ok, shrunk} =
      Interpreter.execute(pipeline, opened, output_format: :png, source_size: size)

    {whole, shrunk, opened}
  end

  describe "shrink_function/1" do
    test "is a function for a pipeline that scales the whole image" do
      for {provider, url} <- [
            {Provider.ImageKit, "w-100"},
            {Provider.ImageKit, "w-200,h-100,c-at_max"},
            {Provider.ImageKit, "w-200,h-150,cm-pad_resize"},
            {Provider.Cloudinary, "w_100,c_fit"},
            {Provider.Cloudinary, "w_100,h_100,c_pad"},
            {Provider.Imgix, "w=100&h=100&fit=clip"},
            {Provider.Imgix, "w=0.1"},
            {Provider.Imgix, "w=100&bg=fff"},
            {Provider.ImageKit, "w-200,h-150,cm-pad_resize,bg-FF0000"},
            {Provider.Cloudinary, "w_100,h_100,c_pad,b_red"},
            {Provider.ImageKit, "w-100,h-100"},
            {Provider.ImageKit, "w-100,h-200,fo-top"},
            {Provider.Imgix, "w=100&h=100&fit=crop"},
            {Provider.Imgix, "w=100&h=100&fit=crop&crop=focalpoint&fp-x=0.3&fp-y=0.7"},
            {Provider.Cloudflare, "width=100"},
            {Provider.Cloudflare, "width=100,height=50,fit=cover,gravity=left"},
            {Provider.IIIF, "full/100,/0/default.jpg"},
            {Provider.IIIF, "full/100,50/0/default.jpg"}
          ] do
        assert is_function(ShrinkOnLoad.shrink_function(pipeline(provider, url)), 1),
               "#{inspect(provider)} #{url}"
      end
    end

    test "is nil when the pipeline needs the whole source" do
      for {provider, url} <- [
            {Provider.ImageKit, "w-100,fo-face"},
            {Provider.ImageKit, "w-100,h-100,c-maintain_ratio,fo-auto"},
            {Provider.Cloudinary, "w_100,h_100,c_fill"},
            {Provider.Cloudinary, "c_crop,w_100,h_100"},
            {Provider.Imgix, "w=100&h=100&fit=crop&crop=faces"},
            {Provider.Imgix, "w=100&h=100&fit=crop&crop=entropy"},
            {Provider.Imgix, "trim=auto&w=100"},
            {Provider.IIIF, "10,10,200,200/100,/0/default.jpg"},
            {Provider.IIIF, "square/100,/0/default.jpg"}
          ] do
        assert is_nil(ShrinkOnLoad.shrink_function(pipeline(provider, url))),
               "#{inspect(provider)} #{url}"
      end
    end

    test "gives the factor the resize reduces the source by" do
      shrink = ShrinkOnLoad.shrink_function(pipeline(Provider.ImageKit, "w-100"))
      assert shrink.(Image.new!(1000, 666)) == 10.0
    end

    # The background fills the transparent parts before the resize, so a
    # source with them is scaled whole.
    test "gives 1 for a background before the resize of a source with alpha" do
      shrink = ShrinkOnLoad.shrink_function(pipeline(Provider.Imgix, "w=100&bg=fff"))
      assert shrink.(Image.new!(1000, 666, bands: 4)) == 1
      assert shrink.(Image.new!(1000, 666)) == 10.0
    end

    # A squeeze is shrunk by the side it reduces least, or the other would be
    # enlarged after the decode.
    test "gives a squeeze the smaller of its two reductions" do
      shrink = ShrinkOnLoad.shrink_function(pipeline(Provider.ImageKit, "w-100,h-10,c-force"))
      assert shrink.(Image.new!(1000, 1000)) == 10.0
    end

    # Measured on the live CDN, 2026-12-13: Cloudflare decodes a WebP whole.
    test "gives 1 for a WebP on Cloudflare" do
      shrink = ShrinkOnLoad.shrink_function(pipeline(Provider.Cloudflare, "width=50"))
      assert shrink.(Image.open!(Path.join(@fixtures, "sample.webp"))) == 1
      assert shrink.(Image.open!(Path.join(@fixtures, "landscape.jpg"))) > 1
    end

    test "gives 1 for a resize that enlarges" do
      shrink = ShrinkOnLoad.shrink_function(pipeline(Provider.ImageKit, "w-2000"))
      assert shrink.(Image.new!(1000, 666)) == 1
    end

    test "turns the header upright before working out the factor" do
      # 300x100 stored with orientation 6 is 100x300 upright, so a height
      # of 50 reduces it by 6, where the stored height would give 2.
      shrink = ShrinkOnLoad.shrink_function(pipeline(Provider.ImageKit, "h-50"))
      header = Image.open!(Path.join(@fixtures, "exif_rotated.jpg"))
      assert shrink.(header) == 6.0
    end
  end

  describe "a source opened shrunk" do
    test "renders the size the whole source renders" do
      for {provider, url, name} <- [
            {Provider.ImageKit, "w-100", "landscape.jpg"},
            {Provider.ImageKit, "h-77", "sample.webp"},
            {Provider.ImageKit, "w-0.1", "landscape.jpg"},
            {Provider.ImageKit, "w-200,h-100,c-at_max", "landscape.jpg"},
            {Provider.ImageKit, "h-50", "exif_rotated.jpg"},
            {Provider.Cloudinary, "w_0.13", "landscape.jpg"},
            {Provider.Cloudinary, "w_150,h_60,c_fit", "sample.webp"},
            {Provider.Cloudinary, "w_99,dpr_2.0", "landscape.jpg"},
            {Provider.Imgix, "w=111&h=200&fit=clip", "landscape.jpg"},
            {Provider.Imgix, "w=120&h=120&fit=fill", "sample.webp"},
            {Provider.Imgix, "w=0.1", "landscape.jpg"},
            {Provider.Imgix, "w=100&h=30&fit=scale", "landscape.jpg"},
            {Provider.Imgix, "w=120&h=120&fit=fill&bg=f00", "landscape.jpg"},
            {Provider.ImageKit, "w-200,h-150,cm-pad_resize,bg-FF0000", "landscape.jpg"},
            {Provider.Cloudinary, "w_100,h_100,c_pad,b_red", "landscape.jpg"},
            {Provider.ImageKit, "w-101,h-33", "landscape.jpg"},
            {Provider.ImageKit, "w-33,h-101,fo-left", "sample.webp"},
            {Provider.ImageKit, "w-90,h-90,fo-bottom_right", "landscape.jpg"},
            {Provider.ImageKit, "w-100,h-10,c-force", "sample.webp"},
            {Provider.Imgix, "w=101&h=33&fit=crop&crop=top,left", "landscape.jpg"},
            {Provider.Imgix, "w=99&h=99&fit=crop&crop=focalpoint&fp-x=0.9&fp-y=0.1",
             "sample.webp"},
            {Provider.Cloudflare, "width=97", "landscape.jpg"},
            {Provider.Cloudflare, "width=101,height=33,fit=cover", "landscape.jpg"},
            {Provider.Cloudflare, "width=99,height=50,fit=crop,gravity=0.2x0.8", "landscape.jpg"},
            {Provider.IIIF, "full/101,33/0/default.jpg", "sample.webp"},
            {Provider.IIIF, "full/pct:7/0/default.jpg", "landscape.jpg"},
            {Provider.IIIF, "full/,61/90/default.jpg", "landscape.jpg"}
          ] do
        {whole, shrunk, _opened} = render_both(pipeline(provider, url), fixture(name))

        assert Image.shape(shrunk) == Image.shape(whole), "#{inspect(provider)} #{url} #{name}"
      end
    end

    # A factor of 10 is a JPEG shrink of 4: libvips leaves the last factor
    # of 2 or more to the resize.
    test "is decoded at a fraction of its size" do
      {_whole, _shrunk, opened} =
        render_both(pipeline(Provider.ImageKit, "w-100"), fixture("landscape.jpg"))

      assert {Image.width(opened), Image.height(opened)} == {250, 166}
    end

    # Measured on the live CDN, 2026-12-13: imgix `bg` leaves an opaque
    # photo as it is.
    test "a background leaves an opaque source as it is without one" do
      {_whole, with_background, _opened} =
        render_both(pipeline(Provider.Imgix, "w=120&bg=f00"), fixture("landscape.jpg"))

      {_whole, without, _opened} =
        render_both(pipeline(Provider.Imgix, "w=120"), fixture("landscape.jpg"))

      assert {:ok, +0.0, _difference} = Image.compare(with_background, without)
    end

    test "differs from the whole source only as libvips thumbnail does" do
      {whole, shrunk, _opened} =
        render_both(pipeline(Provider.Cloudinary, "w_120"), fixture("landscape.jpg"))

      {:ok, difference} = Image.Math.subtract(Image.cast!(whole, {:f, 32}), shrunk)
      mean = Vix.Vips.Operation.avg!(Image.Math.abs!(difference))

      assert mean < 2
    end
  end

  describe "Image.Plug" do
    defp call(path, provider) do
      options =
        Image.Plug.init(
          provider: {provider, []},
          source_resolver: {ReportingResolver, root: @fixtures, report_to: self()},
          on_error: :status_text
        )

      :get
      |> conn(path)
      |> Image.Plug.call(options)
    end

    test "gives the resolver a shrink function and serves the size asked for" do
      conn = call("/tr:w-100/landscape.jpg", Provider.ImageKit)

      assert conn.status == 200
      assert_received {:shrink, shrink} when is_function(shrink, 1)
      assert Image.width(Image.from_binary!(conn.resp_body)) == 100
    end

    test "gives the resolver no shrink function for a crop by saliency" do
      conn = call("/tr:w-100,h-100,fo-auto/landscape.jpg", Provider.ImageKit)

      assert conn.status == 200
      assert_received {:shrink, nil}
    end

    test "keeps every frame of an animation" do
      conn = call("/tr:w-50/animated.webp", Provider.ImageKit)

      assert conn.status == 200
      assert Image.pages(Image.from_binary!(conn.resp_body, pages: :all)) > 1
    end

    test "refuses a source over :max_source_pixels by its size before the shrink" do
      options =
        Image.Plug.init(
          provider: {Provider.ImageKit, []},
          source_resolver: {ReportingResolver, root: @fixtures, report_to: self()},
          max_source_pixels: 600_000,
          on_error: :status_text
        )

      conn =
        :get
        |> conn("/tr:w-100/landscape.jpg")
        |> Image.Plug.call(options)

      assert conn.status == 413
    end
  end
end
