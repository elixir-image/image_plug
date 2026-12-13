defmodule Image.Plug.Integration.ImageKitTest do
  @moduledoc """
  End-to-end ImageKit provider: stand up a Bandit configured with
  `Image.Plug.Provider.ImageKit`, fire ImageKit-style URLs, assert
  the pipeline runs and the bytes match.
  """

  @fixtures Path.expand("../../../fixtures/images", __DIR__)

  use Image.Plug.IntegrationCase,
    provider: {Image.Plug.Provider.ImageKit, []},
    source_resolver: {Image.Plug.SourceResolver.File, root: @fixtures},
    on_error: :status_text

  test "tr:w- + f- produces an image of the right width + format", %{base_url: base_url} do
    {:ok, response} =
      request("/tr:w-200,f-jpg/portrait.jpg", base_url: base_url)

    assert response.status == 200
    assert response.headers["content-type"] == ["image/jpeg"]
    {:ok, decoded} = Image.from_binary(response.body)
    assert Image.width(decoded) == 200
  end

  # Live ImageKit paints the corners of a rotation white in a JPEG, and what
  # else is transparent black.
  test "a JPEG has white rotation corners and is otherwise black behind transparency", %{
    base_url: base_url
  } do
    for {transforms, expected} <- [
          {"w-100,rt-45,f-jpg", [255, 255, 255]},
          {"w-100,rt-45:b-10_ff000050,f-jpg", [128, 0, 0]}
        ] do
      {:ok, response} = request("/tr:#{transforms}/portrait.jpg", base_url: base_url)
      {:ok, decoded} = Image.from_binary(response.body)

      for {value, channel} <- Enum.zip(Image.get_pixel!(decoded, 2, 2), expected) do
        assert_in_delta value, channel, 8
      end
    end
  end

  test "dpr-auto reads Sec-CH-DPR, then DPR, and varies on both", %{base_url: base_url} do
    for {headers, width} <- [
          {[], 100},
          {[{"dpr", "2"}], 200},
          {[{"sec-ch-dpr", "1.5"}, {"dpr", "2"}], 150}
        ] do
      {:ok, response} =
        request("/tr:w-100,dpr-auto/portrait.jpg", base_url: base_url, headers: headers)

      assert response.status == 200
      assert "Accept, Sec-CH-DPR, DPR, Save-Data" in response.headers["vary"]
      {:ok, decoded} = Image.from_binary(response.body)
      assert {headers, Image.width(decoded)} == {headers, width}
    end
  end

  test "cm-extract with explicit dims produces exact dims", %{base_url: base_url} do
    {:ok, response} =
      request("/tr:w-150,h-150,cm-extract,f-jpg/portrait.jpg", base_url: base_url)

    assert response.status == 200
    {:ok, decoded} = Image.from_binary(response.body)
    assert Image.width(decoded) == 150
    assert Image.height(decoded) == 150
  end

  test "f-auto respects Accept header", %{base_url: base_url} do
    {:ok, response} =
      request("/tr:f-auto/portrait.jpg",
        base_url: base_url,
        headers: [{"accept", "image/webp"}]
      )

    assert response.status == 200
    assert response.headers["content-type"] == ["image/webp"]
  end

  test "query-string tr= form also works", %{base_url: base_url} do
    {:ok, response} =
      request("/portrait.jpg?tr=w-200,f-jpg", base_url: base_url)

    assert response.status == 200
    {:ok, decoded} = Image.from_binary(response.body)
    assert Image.width(decoded) == 200
  end

  test "no transforms = passthrough source", %{base_url: base_url} do
    {:ok, response} = request("/portrait.jpg", base_url: base_url)
    assert response.status == 200
  end

  test "e-shadow renders a drop shadow and returns 200", %{base_url: base_url} do
    {:ok, response} =
      request("/tr:e-shadow-bl-8_st-50,f-png,lo-true/portrait.jpg", base_url: base_url)

    assert response.status == 200
    {:ok, decoded} = Image.from_binary(response.body)
    # Drop shadow always emits an alpha channel (the silhouette). Without
    # `lo-true` the PNG is a palette, which drops an alpha that is wholly
    # opaque, as on the live CDN.
    assert Image.has_alpha?(decoded)
  end

  test "unknown key returns 400 :unknown_option", %{base_url: base_url} do
    {:ok, response} =
      request("/tr:notarealkey-1/portrait.jpg", base_url: base_url)

    assert response.status == 400
    assert response.headers["x-image-plug-error"] == ["unknown_option"]
  end

  describe "signing (separate plug)" do
    @signing_keys ["imagekit-integration-test-key"]

    setup do
      {:ok, server_pid} =
        Bandit.start_link(
          plug:
            {Image.Plug,
             [
               provider:
                 {Image.Plug.Provider.ImageKit, signing: %{keys: @signing_keys, required?: true}},
               source_resolver: {Image.Plug.SourceResolver.File, root: @fixtures},
               on_error: :status_text
             ]},
          port: 0,
          startup_log: false
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server_pid)

      on_exit(fn ->
        if Process.alive?(server_pid) do
          Process.exit(server_pid, :shutdown)
        end
      end)

      %{signed_base_url: "http://127.0.0.1:#{port}"}
    end

    test "unsigned URL → 401 :signature_required", %{signed_base_url: base_url} do
      {:ok, response} =
        Req.get(base_url <> "/tr:w-200/portrait.jpg", decode_body: false)

      assert response.status == 401
      assert response.headers["x-image-plug-error"] == ["signature_required"]
    end

    test "validly-signed URL → 200", %{signed_base_url: base_url} do
      path = "/tr:w-200,f-jpg/portrait.jpg"
      signed = Image.Plug.Provider.ImageKit.Signing.sign(path, @signing_keys)

      {:ok, response} = Req.get(base_url <> signed, decode_body: false)
      assert response.status == 200
    end

    test "tampered signature → 401 :invalid_signature", %{signed_base_url: base_url} do
      path = "/tr:w-200,f-jpg/portrait.jpg"
      signed = Image.Plug.Provider.ImageKit.Signing.sign(path, @signing_keys)
      tampered = String.replace(signed, "ik-s=", "ik-s=00000000")

      {:ok, response} = Req.get(base_url <> tampered, decode_body: false)
      assert response.status == 401
      assert response.headers["x-image-plug-error"] == ["invalid_signature"]
    end
  end
end
