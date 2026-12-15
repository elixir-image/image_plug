defmodule Image.Plug.Pipeline.EncoderTest do
  use ExUnit.Case, async: true

  alias Image.Plug.Pipeline.Encoder
  alias Image.Plug.Pipeline.Operations

  doctest Encoder

  @fixture Path.expand("../../../fixtures/images/sample.jpg", __DIR__)
  @animated Path.expand("../../../fixtures/images/animated.webp", __DIR__)

  setup do
    {:ok, image} = Image.open(@fixture)
    %{image: image}
  end

  describe "stream output" do
    for {type, expected_content_type, magic} <- [
          {:jpeg, "image/jpeg", <<0xFF, 0xD8, 0xFF>>},
          {:baseline_jpeg, "image/jpeg", <<0xFF, 0xD8, 0xFF>>},
          {:png, "image/png", <<0x89, "PNG">>},
          {:webp, "image/webp", "RIFF"}
        ] do
      test "#{type} streams with the right content-type and magic bytes", %{image: image} do
        format = %Operations.Format{type: unquote(type), quality: 80, metadata: :copyright}

        assert {:ok, {:stream, stream}, unquote(expected_content_type)} =
                 Encoder.encode(image, format)

        bytes = Enum.into(stream, <<>>)
        assert byte_size(bytes) > 0
        assert binary_part(bytes, 0, byte_size(unquote(magic))) == unquote(magic)
      end
    end
  end

  describe "buffered output" do
    test "JPEG returns iodata with correct magic bytes", %{image: image} do
      format = %Operations.Format{type: :jpeg, quality: 80, metadata: :copyright}

      assert {:ok, {:bytes, bytes}, "image/jpeg"} = Encoder.encode(image, format, buffer: :bytes)

      flat = IO.iodata_to_binary(bytes)
      assert byte_size(flat) > 0
      assert binary_part(flat, 0, 3) == <<0xFF, 0xD8, 0xFF>>
    end

    test "JPEG flattens transparency onto the matte" do
      image = Image.new!(8, 8, color: [255, 0, 0, 0], bands: 4)

      for {matte, value} <- [{"white", 255}, {"black", 0}] do
        assert {:ok, {:bytes, bytes}, "image/jpeg"} =
                 Encoder.encode(image, %Operations.Format{type: :jpeg, matte: matte},
                   buffer: :bytes
                 )

        assert [^value, ^value, ^value] =
                 bytes
                 |> Image.from_binary!()
                 |> Image.get_pixel!(4, 4)
      end
    end

    test "JPEG flattens transparency onto white" do
      transparent = Image.new!(10, 10, color: [255, 0, 0, 0])

      for type <- [:jpeg, :baseline_jpeg] do
        format = %Operations.Format{type: type, quality: 95}

        assert {:ok, {:bytes, bytes}, "image/jpeg"} =
                 Encoder.encode(transparent, format, buffer: :bytes)

        {:ok, decoded} = Image.from_binary(IO.iodata_to_binary(bytes))

        assert Image.get_pixel!(decoded, 5, 5) == [255, 255, 255]
      end
    end

    test "{:above_pixels, limit} makes a JPEG progressive only above the limit" do
      for {width, height, progressive?} <- [
            {128, 128, false},
            {129, 128, true},
            {1000, 16, false}
          ] do
        image = Image.new!(width, height, color: [90, 120, 150])
        format = %Operations.Format{type: :jpeg, progressive: {:above_pixels, 16_384}}

        assert {:ok, {:bytes, bytes}, "image/jpeg"} =
                 Encoder.encode(image, format, buffer: :bytes)

        assert {{width, height}, progressive?} ==
                 {{width, height}, progressive_jpeg?(IO.iodata_to_binary(bytes))}
      end
    end

    test "{:above_pixels, limit} leaves other formats as they are" do
      image = Image.new!(300, 300, color: [90, 120, 150])

      for type <- [:baseline_jpeg, :png] do
        format = %Operations.Format{type: type, progressive: {:above_pixels, 16_384}}
        plain = %Operations.Format{type: type}
        assert {:ok, {:bytes, bytes}, _type} = Encoder.encode(image, format, buffer: :bytes)
        assert {:ok, {:bytes, expected}, _type} = Encoder.encode(image, plain, buffer: :bytes)
        assert IO.iodata_to_binary(bytes) == IO.iodata_to_binary(expected)
      end
    end

    test "PNG keeps transparency" do
      transparent = Image.new!(10, 10, color: [255, 0, 0, 0])
      format = %Operations.Format{type: :png}

      assert {:ok, {:bytes, bytes}, "image/png"} =
               Encoder.encode(transparent, format, buffer: :bytes)

      {:ok, decoded} = Image.from_binary(IO.iodata_to_binary(bytes))

      assert Image.has_alpha?(decoded)
    end
  end

  describe "invalid write options" do
    for buffer <- [:stream, :bytes] do
      test "return a :pipeline_failed error, not a raise, with buffer: #{buffer}", %{image: image} do
        format = %Operations.Format{type: :jpeg, quality: 1000}

        assert {:error, %Image.Plug.Error{tag: :pipeline_failed, details: %{reason: reason}}} =
                 Encoder.encode(image, format, buffer: unquote(buffer))

        assert reason =~ "quality"
      end
    end
  end

  describe "json output" do
    test "returns the metadata shape with width/height/bands/has_alpha", %{image: image} do
      assert {:ok, {:bytes, iodata}, "application/json"} =
               Encoder.encode(image, %Operations.Format{type: :json})

      decoded = :json.decode(IO.iodata_to_binary(iodata))
      assert decoded["width"] == Image.width(image)
      assert decoded["height"] == Image.height(image)
      assert is_integer(decoded["bands"])
      assert is_boolean(decoded["has_alpha"])
    end
  end

  describe "auto format" do
    test "picks AVIF when client accepts AVIF and libvips supports it", %{image: image} do
      result =
        Encoder.encode(image, %Operations.Format{type: :auto},
          accept: "image/avif,image/webp,image/*",
          source_content_type: "image/jpeg"
        )

      if Image.Plug.Capabilities.avif_write?() do
        assert {:ok, _body, "image/avif"} = result
      else
        # AVIF unsupported -> falls through to WebP via the soft fallback.
        assert {:ok, _body, "image/webp", _headers} = result
      end
    end

    test "auto_format/2 chooses only a format the Accept header names" do
      avif =
        if Image.Plug.Capabilities.avif_write?() do
          :avif
        else
          :webp
        end

      for {accept, source, expected} <- [
            {"image/avif,image/webp,*/*", "image/jpeg", avif},
            # Safari before AVIF support: image/* must not choose AVIF.
            {"image/webp,image/png,image/svg+xml,image/*;q=0.8,*/*;q=0.5", "image/jpeg", :webp},
            {"*/*", "image/jpeg", :jpeg},
            {"image/*", "image/png", :png},
            {nil, nil, :jpeg},
            # A quality of 0 refuses a type (RFC 9110).
            {"image/avif;q=0", "image/jpeg", :jpeg},
            {"image/avif ; q=0.000, image/webp", "image/jpeg", :webp},
            {"image/avif;Q=0,image/webp;q=0", "image/png", :png},
            {"image/webp, image/avif;q=0.001", "image/jpeg", avif},
            {"image/avif;v=1;q=0, image/webp;q=1", "image/jpeg", :webp},
            # Type names are matched whole and in any case.
            {"IMAGE/WEBP", "image/jpeg", :webp},
            {"image/avif-sequence, image/webpx", "image/jpeg", :jpeg},
            # A quality that cannot be read refuses nothing.
            {"image/webp;q=", "image/jpeg", :webp},
            {"image/webp;q=zero", "image/jpeg", :webp},
            {"", "image/jpeg", :jpeg},
            {",;,;q=0", "image/jpeg", :jpeg},
            {"*/*", "image/gif", :gif},
            {"*/*", "image/svg+xml", :png},
            {"*/*", "image/webp", :webp}
          ] do
        assert Encoder.auto_format(accept, source) == expected
      end
    end

    test ":source keeps the source's format whatever the Accept header names", %{image: image} do
      for {source, expected} <- [
            {"image/jpeg", "image/jpeg"},
            {"image/png", "image/png"},
            {"image/webp", "image/webp"},
            {"image/gif", "image/gif"},
            {"image/svg+xml", "image/png"},
            {"image/heic", "image/jpeg"},
            {nil, "image/jpeg"}
          ] do
        assert {:ok, _body, ^expected} =
                 Encoder.encode(image, %Operations.Format{type: :source},
                   accept: "image/avif,image/webp,*/*",
                   source_content_type: source
                 )
      end
    end

    test "picks WebP when AVIF is not in Accept", %{image: image} do
      assert {:ok, _body, "image/webp"} =
               Encoder.encode(image, %Operations.Format{type: :auto},
                 accept: "image/webp",
                 source_content_type: "image/jpeg"
               )
    end

    test "falls back to source content-type when no preferred type is acceptable", %{image: image} do
      assert {:ok, _body, "image/jpeg"} =
               Encoder.encode(image, %Operations.Format{type: :auto},
                 accept: "text/html",
                 source_content_type: "image/jpeg"
               )
    end
  end

  describe "gif output" do
    test "is a GIF, or a PNG noted as the fallback where libvips cannot write GIF" do
      image = Image.new!(8, 8, color: [200, 30, 30])
      result = Encoder.encode(image, %Operations.Format{type: :gif}, buffer: :bytes)

      if Image.Plug.Capabilities.gif_write?() do
        assert {:ok, {:bytes, bytes}, "image/gif"} = result
        assert binary_part(IO.iodata_to_binary(bytes), 0, 6) == "GIF89a"
      else
        assert {:ok, _body, "image/png", [{"x-image-plug-format-fallback", "gif->png"}]} = result
      end
    end
  end

  describe "png_or_jpeg and unaccepted types" do
    defp content_type(image, format, accept) do
      case Encoder.encode(image, format, accept: accept, source_content_type: "image/webp") do
        {:ok, _body, content_type} -> content_type
        {:ok, _body, content_type, _headers} -> content_type
      end
    end

    test ":png_or_jpeg is PNG with an alpha band and JPEG without, whatever the source" do
      format = %Operations.Format{type: :png_or_jpeg}
      opaque = Image.new!(8, 8, color: [200, 30, 30])
      {:ok, translucent} = Image.add_alpha(opaque, 128)

      assert content_type(opaque, format, "image/webp,*/*") == "image/jpeg"
      assert content_type(translucent, format, "image/webp,*/*") == "image/png"
    end

    test "an AVIF or WebP the Accept header does not name is the :unaccepted type" do
      opaque = Image.new!(8, 8, color: [200, 30, 30])

      for {type, accept, expected} <- [
            {:webp, "image/webp,*/*", "image/webp"},
            {:webp, "*/*", "image/jpeg"},
            {:webp, "image/webp;q=0,*/*", "image/jpeg"},
            {:avif, "image/webp,*/*", "image/jpeg"},
            {:jxl, "image/webp,*/*", "image/jpeg"},
            {:auto, "*/*", "image/jpeg"},
            {:auto, "image/webp,*/*", "image/webp"},
            {:png, "*/*", "image/png"}
          ] do
        format = %Operations.Format{type: type, unaccepted: :png_or_jpeg}
        assert {type, accept, content_type(opaque, format, accept)} == {type, accept, expected}
      end
    end

    test "with no :unaccepted type, WebP and AVIF are encoded whatever Accept says" do
      opaque = Image.new!(8, 8, color: [200, 30, 30])

      assert content_type(opaque, %Operations.Format{type: :webp}, "*/*") == "image/webp"
      assert content_type(opaque, %Operations.Format{type: :auto}, "*/*") == "image/webp"
    end
  end

  describe "the largest side a format takes" do
    @max_sides [webp: 16_383, jpeg: 65_500, baseline_jpeg: 65_500, gif: 65_535]

    test "an image at the limit is encoded, and one a pixel longer is refused" do
      for {type, side} <- @max_sides, {width, height} <- [{side, 2}, {2, side}] do
        {:ok, fits} = Image.new(width, height, color: :red)
        {:ok, over} = Image.new(max(width, 2) + 1, max(height, 2) + 1, color: :red)

        assert {:ok, {:bytes, _}, _} =
                 Encoder.encode(fits, %Operations.Format{type: type}, buffer: :bytes)

        assert {:error, %Image.Plug.Error{tag: :output_too_large, details: details}} =
                 Encoder.encode(over, %Operations.Format{type: type})

        assert %{type: ^type, max_side: ^side} = details
      end
    end

    test "a provider's own limit refuses a longer side in any format" do
      {:ok, fits} = Image.new(20, 2, color: :red)
      {:ok, over} = Image.new(21, 2, color: :red)

      for type <- [:png, :jpeg] do
        format = %Operations.Format{type: type, max_side: 20}

        assert {:ok, {:bytes, _}, _} = Encoder.encode(fits, format, buffer: :bytes)

        assert {:error, %Image.Plug.Error{tag: :output_too_large, details: details}} =
                 Encoder.encode(over, format)

        assert %{type: ^type, max_side: 20} = details
      end
    end

    test "compress_png writes an opaque PNG as a JPEG and one with alpha as a palette PNG" do
      format = %Operations.Format{type: :png, compress_png: true}
      {:ok, opaque} = Image.new(20, 20, color: [200, 30, 30])
      {:ok, translucent} = Image.new(20, 20, color: [200, 30, 30, 128])

      assert {:ok, {:bytes, _}, "image/jpeg"} = Encoder.encode(opaque, format, buffer: :bytes)

      assert {:ok, {:bytes, png}, "image/png"} =
               Encoder.encode(translucent, format, buffer: :bytes)

      # The colour type in the IHDR chunk: 3 is a palette.
      assert <<_signature_and_header::binary-size(25), 3, _rest::binary>> = png
    end

    test "palette_quality keeps fewer colours in a palette PNG at a lower quality" do
      {:ok, thumbnail} =
        Image.thumbnail(Path.expand("../../../fixtures/images/landscape.jpg", __DIR__), 200)

      # Encoded twice, so not read sequentially.
      {:ok, image} = Vix.Vips.Image.copy_memory(thumbnail)

      palette_size = fn quality ->
        format = %Operations.Format{type: :png, lossy: true, palette_quality: quality}
        {:ok, {:bytes, png}, "image/png"} = Encoder.encode(image, format, buffer: :bytes)
        {position, _length} = :binary.match(png, "PLTE")
        <<length::32>> = binary_part(png, position - 4, 4)
        div(length, 3)
      end

      assert palette_size.(5) < palette_size.(nil)
    end

    test "PNG has no limit that a render reaches" do
      {:ok, image} = Image.new(200_000, 2, color: :red)

      assert {:ok, {:bytes, _}, _} =
               Encoder.encode(image, %Operations.Format{type: :png}, buffer: :bytes)
    end

    test ":auto falls back to a format that takes the image" do
      {:ok, long} = Image.new(2, 20_000, color: :red)
      accept = "image/avif,image/webp,*/*"

      chosen =
        if Image.Plug.Capabilities.avif_write?() do
          "avif"
        else
          "webp"
        end

      for {source, type} <- [{"image/jpeg", "jpeg"}, {"image/png", "png"}] do
        content_type = "image/#{type}"
        header = {"x-image-plug-format-fallback", "#{chosen}->#{type}"}

        assert {:ok, _body, ^content_type, [^header]} =
                 Encoder.encode(long, %Operations.Format{type: :auto},
                   accept: accept,
                   source_content_type: source
                 )
      end
    end

    test ":auto is refused when no format it may use takes the image" do
      {:ok, long} = Image.new(2, 70_000, color: :red)

      assert {:error, %Image.Plug.Error{tag: :output_too_large}} =
               Encoder.encode(long, %Operations.Format{type: :auto},
                 accept: "image/webp",
                 source_content_type: "image/jpeg"
               )
    end
  end

  describe "avif fallback" do
    test "encodes WebP and adds the fallback header when libvips lacks AVIF", %{image: image} do
      unless Image.Plug.Capabilities.avif_write?() do
        assert {:ok, _body, "image/webp", headers} =
                 Encoder.encode(image, %Operations.Format{type: :avif, quality: 60})

        assert {"x-image-plug-format-fallback", "avif->webp"} in headers
      end
    end

    test "encodes AVIF directly when libvips supports it", %{image: image} do
      if Image.Plug.Capabilities.avif_write?() do
        assert {:ok, _body, "image/avif"} =
                 Encoder.encode(image, %Operations.Format{type: :avif, quality: 60})
      end
    end
  end

  describe "jpeg xl output" do
    # A bare JPEG XL codestream, or the ISO-BMFF container that holds one.
    defp jxl?(<<0xFF, 0x0A, _rest::binary>>) do
      true
    end

    defp jxl?(<<0, 0, 0, 0x0C, "JXL ", 0x0D, 0x0A, 0x87, 0x0A, _rest::binary>>) do
      true
    end

    defp jxl?(_bytes) do
      false
    end

    defp jxl_bytes(image, format, encode_options \\ []) do
      assert {:ok, {:bytes, bytes}, "image/jxl"} =
               Encoder.encode(image, format, [{:buffer, :bytes} | encode_options])

      IO.iodata_to_binary(bytes)
    end

    @tag :jxl
    test "streams and buffers a JPEG XL", %{image: image} do
      format = %Operations.Format{type: :jxl, quality: 80}

      assert {:ok, {:stream, stream}, "image/jxl"} = Encoder.encode(image, format)
      assert jxl?(Enum.into(stream, <<>>))

      bytes = jxl_bytes(image, format)
      assert jxl?(bytes)

      {:ok, decoded} = Image.from_binary(bytes)
      assert Image.shape(decoded) == Image.shape(image)
    end

    @tag :jxl
    test "follows the quality, and writes losslessly when not lossy" do
      {:ok, photo} = Image.open(Path.expand("../../../fixtures/images/landscape.jpg", __DIR__))
      low = jxl_bytes(photo, %Operations.Format{type: :jxl, quality: 20})
      high = jxl_bytes(photo, %Operations.Format{type: :jxl, quality: 95})
      assert byte_size(low) < byte_size(high)

      lossless = jxl_bytes(photo, %Operations.Format{type: :jxl, lossy: false})
      {:ok, decoded} = Image.from_binary(lossless)
      assert Image.shape(decoded) == Image.shape(photo)
      assert {:ok, +0.0, _difference} = Image.compare(decoded, photo)
    end

    @tag :jxl
    test "keeps transparency", %{image: image} do
      {:ok, translucent} = Image.add_alpha(image, 128)
      bytes = jxl_bytes(translucent, %Operations.Format{type: :jxl})

      {:ok, decoded} = Image.from_binary(bytes)
      assert Image.has_alpha?(decoded)
    end

    @tag :jxl
    test "is encoded only when the Accept header names it, given an :unaccepted type",
         %{image: image} do
      format = %Operations.Format{type: :jxl, unaccepted: :png_or_jpeg}

      assert {:ok, _body, "image/jxl"} = Encoder.encode(image, format, accept: "image/jxl,*/*")
      assert {:ok, _body, "image/jpeg"} = Encoder.encode(image, format, accept: "*/*")
    end

    @tag :jxl
    test "is the format the cache key names" do
      assert Encoder.written_type(:jxl) == :jxl
    end

    @tag :jxl
    test "is the first of :auto_types the Accept header names", %{image: image} do
      format = %Operations.Format{type: :auto, auto_types: [:jxl, :avif, :webp]}
      safari = "image/webp,image/avif,image/jxl,image/png,image/*;q=0.8,*/*;q=0.5"
      avif = Encoder.written_type(:avif)

      for {accept, expected} <- [
            {safari, :jxl},
            {"image/jxl;q=0,image/avif,image/webp,*/*", avif},
            {"image/webp,*/*", :webp},
            {"*/*", :jpeg}
          ] do
        assert Encoder.output_type(format, accept, "image/jpeg") == expected
      end

      assert {:ok, _body, "image/jxl"} =
               Encoder.encode(image, format, accept: safari, source_content_type: "image/jpeg")

      assert Encoder.auto_format(safari, "image/jpeg", [:jxl, :webp]) == :jxl
    end

    @tag :jxl
    test "is never chosen for an animation" do
      format = %Operations.Format{type: :auto, auto_types: [:jxl, :avif, :webp]}

      assert Encoder.output_type(format, "image/jxl,image/webp,*/*", "image/gif", true) == :webp
      assert Encoder.output_type(format, "image/jxl,*/*", "image/webp", true) == :webp
    end

    test "is not chosen by default, nor by imgix, ImageKit or Cloudflare" do
      format = %Operations.Format{type: :auto}

      assert Encoder.output_type(format, "image/jxl,*/*", "image/png") == :png
      assert Encoder.auto_format("image/jxl,image/webp,*/*", "image/png") == :webp
    end

    @tag :no_jxl
    test "is passed over by :auto, with no fallback header, when libvips cannot write it",
         %{image: image} do
      format = %Operations.Format{type: :auto, auto_types: [:jxl, :webp]}

      assert {:ok, _body, "image/webp"} =
               Encoder.encode(image, format,
                 accept: "image/jxl,image/webp,*/*",
                 source_content_type: "image/jpeg"
               )
    end

    @tag :no_jxl
    test "is served as WebP, with the fallback header, when libvips cannot write it",
         %{image: image} do
      assert {:ok, {:bytes, bytes}, "image/webp", headers} =
               Encoder.encode(image, %Operations.Format{type: :jxl}, buffer: :bytes)

      assert {"x-image-plug-format-fallback", "jxl->webp"} in headers
      assert "RIFF" <> _rest = IO.iodata_to_binary(bytes)
    end

    @tag :no_jxl
    test "is named as WebP in the cache key when libvips cannot write it" do
      assert Encoder.written_type(:jxl) == :webp
    end
  end

  describe "metadata policy" do
    # gps.jpg is sample.jpg tagged with GPS, a copyright and EXIF
    # orientation 6.
    @gps_fixture Path.expand("../../../fixtures/images/gps.jpg", __DIR__)

    defp encode_bytes(image, type, metadata) do
      format = %Operations.Format{type: type, quality: 80, metadata: metadata}
      assert {:ok, {:bytes, bytes}, _content_type} = Encoder.encode(image, format, buffer: :bytes)
      Image.from_binary!(bytes)
    end

    defp gps_fields(image) do
      {:ok, names} = Vix.Vips.Image.header_field_names(image)
      Enum.filter(names, &String.starts_with?(&1, "exif-ifd3"))
    end

    defp header(image, name) do
      case Vix.Vips.Image.header_value(image, name) do
        {:ok, value} -> value
        {:error, _} -> nil
      end
    end

    test ":copyright drops GPS and keeps copyright and orientation" do
      for type <- [:jpeg, :png, :webp] do
        encoded = encode_bytes(Image.open!(@gps_fixture), type, :copyright)

        assert gps_fields(encoded) == [], inspect(type)
        assert header(encoded, "orientation") == 6, inspect(type)
        assert header(encoded, "exif-ifd0-Copyright") =~ "Example Copyright", inspect(type)
      end
    end

    test "each keeps a colour profile that is not sRGB, and a GIF is in sRGB" do
      {:ok, wide} = Image.to_colorspace(Image.new!(16, 16, color: [200, 50, 20]), :p3, [])
      {:ok, profile} = Image.ICCProfile.embedded(wide)

      for metadata <- [:copyright, :none, :keep] do
        for type <- [:jpeg, :baseline_jpeg, :png, :webp, :avif] do
          encoded = encode_bytes(wide, type, metadata)
          assert Image.ICCProfile.embedded(encoded) == {:ok, profile}, "#{type} #{metadata}"
        end

        encoded = encode_bytes(wide, :gif, metadata)
        assert {:error, _no_profile} = Image.ICCProfile.embedded(encoded)
        assert [red, _green, _blue | _alpha] = Image.get_pixel!(encoded, 5, 5)
        assert_in_delta red, 200, 4
      end
    end

    test ":keep keeps GPS" do
      encoded = encode_bytes(Image.open!(@gps_fixture), :jpeg, :keep)

      assert gps_fields(encoded) != []
    end

    test ":copyright strips every tag but orientation when the EXIF cannot be read" do
      source = Image.open!(@gps_fixture)

      # The source's own EXIF, GPS included, with its byte-order mark
      # corrupted so that `Image.exif/1` cannot read it. Whether the
      # stripping then happens in `Image.minimize_metadata/2` (as in
      # `image` 0.75) or in the encoder's own fallback, nothing but
      # orientation may survive.
      {:ok, <<"Exif", 0, 0, _byte_order::binary-2, rest::binary>>} =
        Vix.Vips.Image.header_value(source, "exif-data")

      unreadable = <<"Exif", 0, 0, "XX", rest::binary>>

      {:ok, malformed} =
        Vix.Vips.Image.mutate(source, fn image ->
          Vix.Vips.MutableImage.set(image, "exif-data", :VipsBlob, unreadable)
        end)

      assert {:error, _} = Image.exif(malformed)

      for type <- [:jpeg, :png] do
        encoded = encode_bytes(malformed, type, :copyright)

        assert gps_fields(encoded) == [], inspect(type)
        assert is_nil(header(encoded, "exif-ifd0-Copyright")), inspect(type)
        assert header(encoded, "orientation") == 6, inspect(type)
      end
    end
  end

  # Whether a JPEG's start-of-frame marker is the progressive one.
  defp progressive_jpeg?(<<0xFF, 0xD8, segments::binary>>) do
    progressive_frame?(segments)
  end

  defp progressive_frame?(<<0xFF, 0xC2, _rest::binary>>) do
    true
  end

  defp progressive_frame?(<<0xFF, marker, _rest::binary>>) when marker in [0xC0, 0xC1] do
    false
  end

  defp progressive_frame?(<<0xFF, _marker, length::16, rest::binary>>) do
    progressive_frame?(binary_part(rest, length - 2, byte_size(rest) - length + 2))
  end

  describe "animation" do
    @chrome "image/avif,image/webp,image/apng,image/*,*/*;q=0.8"

    defp frames(body) do
      binary = IO.iodata_to_binary(body)
      image = Image.from_binary!(binary, pages: :all)
      div(Image.height(image), Image.Plug.Pipeline.Frames.frame_height(image))
    end

    test "WebP and GIF keep every frame" do
      image = Image.open!(@animated, pages: :all)

      assert {:ok, {:bytes, webp}, "image/webp"} =
               Encoder.encode(image, %Operations.Format{type: :webp}, buffer: :bytes)

      assert frames(webp) == 12

      if Image.Plug.Capabilities.gif_write?() do
        assert {:ok, {:bytes, gif}, "image/gif"} =
                 Encoder.encode(image, %Operations.Format{type: :gif}, buffer: :bytes)

        assert frames(gif) == 12
      end
    end

    test "any other type is written from the first frame" do
      image = Image.open!(@animated, pages: :all)

      assert {:ok, {:bytes, png}, "image/png"} =
               Encoder.encode(image, %Operations.Format{type: :png}, buffer: :bytes)

      assert Image.shape(Image.from_binary!(IO.iodata_to_binary(png))) == {400, 400, 4}
    end

    test "auto never picks AVIF for an animation" do
      image = Image.open!(@animated, pages: :all)
      format = %Operations.Format{type: :auto}

      assert {:ok, {:bytes, body}, "image/webp"} =
               Encoder.encode(image, format,
                 accept: @chrome,
                 source_content_type: "image/webp",
                 buffer: :bytes
               )

      assert frames(body) == 12
      assert Encoder.output_type(format, @chrome, "image/webp", true) == :webp

      assert Encoder.output_type(format, "image/avif,*/*", "image/gif", true) ==
               Encoder.source_format("image/gif")
    end
  end

  describe "chroma subsampling" do
    test ":source samples the colour of a JPEG as the source JPEG does, and whole otherwise" do
      image = Image.new!(32, 32, color: [200, 40, 90])
      format = %Operations.Format{type: :jpeg, chroma_subsampling: :source}

      for {source, written} <- [
            {"4:2:0", "4:2:0"},
            {"4:2:2", "4:2:0"},
            {"4:4:4", "4:4:4"},
            {nil, "4:4:4"}
          ] do
        assert {:ok, {:bytes, bytes}, "image/jpeg"} =
                 Encoder.encode(image, format, buffer: :bytes, source_chroma_subsampling: source)

        encoded = Image.from_binary!(IO.iodata_to_binary(bytes))

        assert {:ok, ^written} = Vix.Vips.Image.header_value(encoded, "jpeg-chroma-subsample")
      end
    end
  end
end
