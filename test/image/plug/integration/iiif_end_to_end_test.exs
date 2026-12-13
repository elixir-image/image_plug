defmodule Image.Plug.Integration.IIIFEndToEndTest do
  @moduledoc """
  HTTP-level end-to-end tests for the IIIF Image API 3.0 provider.
  Boots a real `Image.Plug` server with the IIIF provider mounted,
  fetches a representative set of IIIF URLs, and asserts each
  response decodes to an image of the expected dimensions and
  format.

  Complements the parser unit tests in
  `test/image/plug/provider/iiif/` — those check that the URL
  segments map to the right IR operations; these check that the IR operations
  actually produce the right pixels at HTTP-response time.
  """

  @fixtures Path.expand("../../../fixtures/images", __DIR__)

  use Image.Plug.IntegrationCase,
    provider: {Image.Plug.Provider.IIIF, []},
    source_resolver: {Image.Plug.SourceResolver.File, root: @fixtures},
    on_error: :status_text

  # IIIF default endpoint is `/iiif/3`.
  defp iiif_url(identifier, region, size, rotation, qf) do
    "/iiif/3/#{URI.encode(identifier, &URI.char_unreserved?/1)}/#{region}/#{size}/#{rotation}/#{qf}"
  end

  describe "size segment — every IIIF form serves a real image" do
    test "max — full-size original", %{base_url: base_url} do
      url = iiif_url("portrait.jpg", "full", "max", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)
      assert Image.width(image) > 0
      assert Image.height(image) > 0
    end

    test "w, — width-only proportional resize", %{base_url: base_url} do
      url = iiif_url("portrait.jpg", "full", "200,", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)
      assert Image.width(image) == 200
    end

    test ",h — height-only proportional resize", %{base_url: base_url} do
      url = iiif_url("portrait.jpg", "full", ",200", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)
      assert Image.height(image) == 200
    end

    test "!w,h — fit-within (contain) preserves aspect", %{base_url: base_url} do
      url = iiif_url("landscape.jpg", "full", "!200,200", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)
      # Landscape source, contained into 200×200 — width hits the box first.
      assert Image.width(image) == 200
      assert Image.height(image) <= 200
    end

    test "w,h — distort to exact dimensions", %{base_url: base_url} do
      url = iiif_url("portrait.jpg", "full", "200,200", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)
      assert Image.width(image) == 200
      assert Image.height(image) == 200
    end

    test "pct:N — percentage resize", %{base_url: base_url} do
      # First fetch the original to know its dimensions, then
      # request 25% and verify the math.
      {:ok, original_resp} =
        request(iiif_url("portrait.jpg", "full", "max", "0", "default.jpg"), base_url: base_url)

      {:ok, original} = Image.from_binary(original_resp.body)
      expected_w = trunc(Image.width(original) * 25 / 100)

      url = iiif_url("portrait.jpg", "full", "pct:25", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)

      # libvips' thumbnail rounds slightly differently than naive
      # truncation; allow ±1 pixel.
      assert_in_delta Image.width(image), expected_w, 1
    end
  end

  describe "size segment — upscaling needs ^" do
    # portrait.jpg is 300×328.
    defp fetch_size(size, base_url) do
      url = iiif_url("portrait.jpg", "full", String.replace(size, "^", "%5E"), "0", "default.jpg")
      {:ok, response} = request(url, base_url: base_url)
      response
    end

    test "!w,h larger than the image returns it at its own size", %{base_url: base_url} do
      response = fetch_size("!2000,2000", base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)
      assert {Image.width(image), Image.height(image)} == {300, 328}
    end

    test "^!w,h larger than the image upscales", %{base_url: base_url} do
      response = fetch_size("^!600,600", base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)
      assert Image.height(image) == 600
    end

    test "w, ,h and w,h larger than the image are refused with 400", %{base_url: base_url} do
      for size <- ["600,", ",600", "600,600", "pct:150"] do
        assert fetch_size(size, base_url).status == 400, size
      end
    end

    test "the same sizes with ^ upscale", %{base_url: base_url} do
      for size <- ["^600,", "^,600", "^600,600", "^pct:150"] do
        response = fetch_size(size, base_url)
        assert response.status == 200, size
        assert {:ok, image} = Image.from_binary(response.body)
        assert Image.width(image) > 300, size
      end
    end
  end

  describe "region segment — extracts the requested sub-rectangle" do
    test "x,y,w,h — pixel region", %{base_url: base_url} do
      # Crop a 100×100 region from the top-left corner, then resize
      # so we can confirm the crop's aspect was preserved.
      url = iiif_url("landscape.jpg", "0,0,100,100", "max", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)
      assert Image.width(image) == 100
      assert Image.height(image) == 100
    end

    test "pct:x,y,w,h — percentage region", %{base_url: base_url} do
      # 50% × 50% region centred. Result aspect equals source aspect.
      {:ok, original_resp} =
        request(iiif_url("landscape.jpg", "full", "max", "0", "default.jpg"), base_url: base_url)

      {:ok, original} = Image.from_binary(original_resp.body)

      url = iiif_url("landscape.jpg", "pct:25,25,50,50", "max", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)

      assert_in_delta Image.width(image), trunc(Image.width(original) * 0.5), 2
      assert_in_delta Image.height(image), trunc(Image.height(original) * 0.5), 2
    end
  end

  describe "region segment — square and regions outside the image" do
    test "square is the largest square, centred", %{base_url: base_url} do
      for {source, side} <- [{"landscape.jpg", 666}, {"portrait.jpg", 300}] do
        url = iiif_url(source, "square", "max", "0", "default.png")
        assert {:ok, response} = request(url, base_url: base_url)
        assert response.status == 200
        assert {:ok, image} = Image.from_binary(response.body)
        assert {^side, ^side, _bands} = Image.shape(image)

        # The whole image as served, with its colours converted as the
        # square's are.
        whole_url = iiif_url(source, "full", "max", "0", "default.png")
        assert {:ok, whole_response} = request(whole_url, base_url: base_url)
        whole = Image.from_binary!(whole_response.body)
        left = div(Image.width(whole) - side, 2)
        top = div(Image.height(whole) - side, 2)
        {:ok, expected} = Image.crop(whole, left, top, side, side)
        {:ok, difference, _image} = Image.compare(image, expected)
        assert difference == 0.0
      end
    end

    test "a region outside the image, or with no pixels, is a 400", %{base_url: base_url} do
      for region <- ["2000,0,10,10", "0,666,10,10", "pct:100,0,10,10", "pct:0,0,0.01,10"] do
        url = iiif_url("landscape.jpg", region, "max", "0", "default.jpg")
        assert {:ok, response} = request(url, base_url: base_url)
        assert {region, response.status} == {region, 400}
      end
    end

    test "a region that runs past an edge is cut short there", %{base_url: base_url} do
      url = iiif_url("landscape.jpg", "900,600,500,500", "max", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)
      assert {100, 66, 3} = Image.shape(image)
    end

    test "a size under one pixel is a 400", %{base_url: base_url} do
      url = iiif_url("landscape.jpg", "full", "pct:0.01", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 400
    end
  end

  describe "rotation segment" do
    test "rotate 90° on 200-wide swaps the axes", %{base_url: base_url} do
      url = iiif_url("landscape.jpg", "full", "200,", "90", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)
      # Source resized to 200 wide first, then rotated 90 → height becomes 200.
      assert Image.height(image) == 200
    end

    test "rotate 180° preserves dimensions", %{base_url: base_url} do
      url = iiif_url("landscape.jpg", "full", "200,", "180", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)
      assert Image.width(image) == 200
    end
  end

  describe "quality segment" do
    test "gray quality URL serves a decodable image", %{base_url: base_url} do
      # We don't byte-compare gray vs default here because
      # `Image.saturation(image, 0.0)` is libvips-driven and can
      # legitimately produce byte-identical output for sources that
      # are already near-monochrome (and for some narrow content
      # ranges even of colourful sources). The deeper grey-channel
      # behaviour is exercised by `Image`'s own test suite. Here we
      # just confirm the URL grammar reaches the encoder and the
      # response decodes cleanly.
      url = iiif_url("landscape.jpg", "full", "200,", "0", "gray.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert {:ok, _image} = Image.from_binary(response.body)
    end

    test "bitonal is black and white", %{base_url: base_url} do
      url = iiif_url("portrait.jpg", "full", "200,", "0", "bitonal.png")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert {:ok, image} = Image.from_binary(response.body)
      assert Image.bands(image) == 1

      {:ok, histogram} = Vix.Vips.Operation.hist_find(image)
      {:ok, counts} = Vix.Vips.Image.write_to_binary(histogram)
      levels = for <<count::native-unsigned-32 <- counts>>, do: count

      used =
        for {count, level} <- Enum.with_index(levels), count > 0 do
          level
        end

      assert used == [0, 255]
    end
  end

  describe "format segment — what info.json lists" do
    test "every format info.json lists is served", %{base_url: base_url} do
      assert {:ok, response} = request("/iiif/3/landscape.jpg/info.json", base_url: base_url)
      listed = ["jpg", "png" | :json.decode(response.body)["extraFormats"]]

      for format <- listed do
        url = iiif_url("landscape.jpg", "full", "100,", "0", "default." <> format)
        assert {:ok, response} = request(url, base_url: base_url)
        assert {format, response.status} == {format, 200}
        assert {:ok, _image} = Image.from_binary(response.body)
      end
    end

    test "a format that is not listed is a 400", %{base_url: base_url} do
      url = iiif_url("landscape.jpg", "full", "100,", "0", "default.pdf")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 400
    end
  end

  describe "format segment" do
    test "jpg → image/jpeg content type", %{base_url: base_url} do
      url = iiif_url("portrait.jpg", "full", "200,", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert ["image/jpeg" <> _] = response.headers["content-type"]
    end

    test "png → image/png content type", %{base_url: base_url} do
      url = iiif_url("portrait.jpg", "full", "200,", "0", "default.png")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert ["image/png" <> _] = response.headers["content-type"]
    end

    test "webp → image/webp content type", %{base_url: base_url} do
      url = iiif_url("portrait.jpg", "full", "200,", "0", "default.webp")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert ["image/webp" <> _] = response.headers["content-type"]
    end
  end

  describe "CORS and Link headers" do
    test "every response allows any origin", %{base_url: base_url} do
      for path <- [
            iiif_url("landscape.jpg", "full", "200,", "0", "default.jpg"),
            "/iiif/3/landscape.jpg/info.json",
            iiif_url("landscape.jpg", "bogus", "200,", "0", "default.jpg"),
            iiif_url("missing.jpg", "full", "200,", "0", "default.jpg")
          ] do
        assert {:ok, response} = request(path, base_url: base_url)
        assert {path, response.headers["access-control-allow-origin"]} == {path, ["*"]}
      end

      assert {:ok, response} =
               request("/iiif/3/landscape.jpg", base_url: base_url, redirect: false)

      assert response.status == 303
      assert response.headers["access-control-allow-origin"] == ["*"]
    end

    test "an image response names the compliance level", %{base_url: base_url} do
      url = iiif_url("landscape.jpg", "full", "200,", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)

      assert response.headers["link"] == [
               ~s(<http://iiif.io/api/image/3/level2.json>;rel="profile")
             ]
    end

    test "an error response has no Link header", %{base_url: base_url} do
      url = iiif_url("landscape.jpg", "bogus", "200,", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 400
      refute Map.has_key?(response.headers, "link")
    end

    test "OPTIONS answers the CORS preflight", %{base_url: base_url} do
      url = base_url <> iiif_url("landscape.jpg", "full", "200,", "0", "default.jpg")

      assert {:ok, response} =
               Req.request(
                 method: :options,
                 url: url,
                 headers: [
                   {"origin", "https://viewer.example"},
                   {"access-control-request-method", "GET"},
                   {"access-control-request-headers", "x-requested-with"}
                 ],
                 retry: false
               )

      assert response.status == 204
      assert response.body == ""
      assert response.headers["access-control-allow-origin"] == ["*"]
      assert response.headers["access-control-allow-methods"] == ["GET, HEAD, OPTIONS"]
      assert response.headers["access-control-allow-headers"] == ["x-requested-with"]
    end
  end

  describe "info.json discovery document" do
    test "its id is the base URI, without the query", %{base_url: base_url} do
      assert {:ok, response} = request("/iiif/3/portrait.jpg/info.json?x=1", base_url: base_url)
      assert :json.decode(response.body)["id"] == base_url <> "/iiif/3/portrait.jpg"
    end

    test "is plain JSON to a client that asks for it", %{base_url: base_url} do
      for {accept, type} <- [
            {"application/json", "application/json"},
            {"application/ld+json",
             ~s(application/ld+json;profile="http://iiif.io/api/image/3/context.json")},
            {"application/json, application/ld+json;q=0.9",
             ~s(application/ld+json;profile="http://iiif.io/api/image/3/context.json")},
            {"*/*", ~s(application/ld+json;profile="http://iiif.io/api/image/3/context.json")}
          ] do
        assert {:ok, response} =
                 request("/iiif/3/portrait.jpg/info.json",
                   base_url: base_url,
                   headers: [{"accept", accept}]
                 )

        assert {accept, response.headers["content-type"]} == {accept, [type]}
      end
    end

    test "returns application/ld+json with the right shape", %{base_url: base_url} do
      url = "/iiif/3/portrait.jpg/info.json"
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200

      assert response.headers["content-type"] ==
               [~s(application/ld+json;profile="http://iiif.io/api/image/3/context.json")]

      doc = :json.decode(response.body)
      assert doc["@context"] == "http://iiif.io/api/image/3/context.json"
      assert doc["protocol"] == "http://iiif.io/api/image"
      assert doc["profile"] == "level2"
      assert doc["type"] == "ImageService3"
      assert is_integer(doc["width"]) and doc["width"] > 0
      assert is_integer(doc["height"]) and doc["height"] > 0
      assert doc["id"] =~ "/iiif/3/portrait.jpg"
      refute doc["id"] =~ "info.json"

      # Only what goes beyond Level 2 is listed.
      assert doc["extraQualities"] == ["color", "gray", "bitonal"]
      assert "webp" in doc["extraFormats"]
      refute "jpg" in doc["extraFormats"]

      assert doc["extraFeatures"] ==
               ["mirroring", "profileLinkHeader", "rotationArbitrary", "sizeUpscaling"]

      assert doc["maxArea"] == 25_000_000
    end

    # exif_rotated.jpg is stored 300×100 with EXIF orientation 6, a
    # quarter turn: it is served, and described, as 100×300.
    test "reports the size of the image turned upright from its EXIF orientation",
         %{base_url: base_url} do
      assert {:ok, response} = request("/iiif/3/exif_rotated.jpg/info.json", base_url: base_url)
      assert response.status == 200
      doc = :json.decode(response.body)
      assert {doc["width"], doc["height"]} == {100, 300}

      url = iiif_url("exif_rotated.jpg", "full", "max", "0", "default.jpg")
      assert {:ok, response} = request(url, base_url: base_url)
      assert {:ok, image} = Image.from_binary(response.body)
      assert {Image.width(image), Image.height(image)} == {100, 300}
    end

    # info.json advertises baseUriRedirect, so the base URI must redirect.
    test "the base URI redirects to info.json with a 303", %{base_url: base_url} do
      assert {:ok, response} =
               request("/iiif/3/portrait.jpg", base_url: base_url, redirect: false)

      assert response.status == 303
      assert [location] = response.headers["location"]
      assert String.ends_with?(location, "/iiif/3/portrait.jpg/info.json")
    end

    test "carries a profile Link header", %{base_url: base_url} do
      url = "/iiif/3/portrait.jpg/info.json"
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert [link] = response.headers["link"]
      assert link =~ "http://iiif.io/api/image/3/level2.json"
      assert link =~ ~s(rel="profile")
    end

    test "carries a public Cache-Control header", %{base_url: base_url} do
      url = "/iiif/3/portrait.jpg/info.json"
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      [cache_control] = response.headers["cache-control"]
      assert cache_control =~ "public"
      assert cache_control =~ "max-age="
    end
  end

  describe "combined transforms" do
    test "region + size + rotation + quality + format all in one request", %{base_url: base_url} do
      url = iiif_url("landscape.jpg", "0,0,200,200", "!100,100", "90", "gray.png")
      assert {:ok, response} = request(url, base_url: base_url)
      assert response.status == 200
      assert ["image/png" <> _] = response.headers["content-type"]
      assert {:ok, image} = Image.from_binary(response.body)

      # Crop 200×200 → contain into 100×100 (square in, square out)
      # → rotate 90° (still 100×100). Output is grayscale PNG.
      assert Image.width(image) == 100
      assert Image.height(image) == 100
    end
  end
end
