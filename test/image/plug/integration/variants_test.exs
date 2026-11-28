defmodule Image.Plug.Integration.VariantsTest do
  @moduledoc """
  End-to-end variant resolution: seed a variant, fetch the hosted
  URL form, assert the response matches the seeded transform.

  Sources come from the plain `Image.Plug.SourceResolver.File`, which
  reads a hosted image id as a path under its root.

  Uses an isolated `VariantStore.ETS` instance per test module so
  the seed doesn't leak into the application-level singleton store
  used by other integration tests.
  """

  @fixtures Path.expand("../../../fixtures/images", __DIR__)

  use ExUnit.Case, async: false

  # A root holding `portrait.jpg`, `site/media/2026/portrait.jpg` and
  # `site/forms/cv.jpg`, served by the plain File resolver.
  defp build_root do
    root =
      Path.join(System.tmp_dir!(), "image_plug_variants_#{System.unique_integer([:positive])}")

    for dir <- ["site/media/2026", "site/forms"] do
      File.mkdir_p!(Path.join(root, dir))
    end

    portrait = Path.join(@fixtures, "portrait.jpg")

    for file <- ["portrait.jpg", "site/media/2026/portrait.jpg", "site/forms/cv.jpg"] do
      File.cp!(portrait, Path.join(root, file))
    end

    root
  end

  setup_all do
    root = build_root()
    table = :"variants_integration_#{System.unique_integer([:positive])}"
    server = :"#{table}_server"

    {:ok, store_pid} =
      Image.Plug.VariantStore.ETS.Server.start_link(
        name: server,
        table: table,
        seed: []
      )

    {:ok, _} =
      Image.Plug.put_variant(
        "thumbnail",
        "width=120,height=120,fit=cover,format=jpeg",
        table: table,
        server: server
      )

    {:ok, server_pid} =
      Bandit.start_link(
        plug:
          {Image.Plug,
           [
             provider: {Image.Plug.Provider.Cloudflare, hosted_account_hash: "acct"},
             source_resolver:
               {Image.Plug.SourceResolver.File,
                root: root, allowed_paths: ["portrait.jpg", "*/media/**"]},
             variant_store: {Image.Plug.VariantStore.ETS, [table: table, server: server]},
             on_error: :status_text
           ]},
        port: 0,
        startup_log: false
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server_pid)

    on_exit(fn ->
      if Process.alive?(server_pid), do: Process.exit(server_pid, :shutdown)
      if Process.alive?(store_pid), do: GenServer.stop(store_pid)
      File.rm_rf!(root)
    end)

    {:ok, %{base_url: "http://127.0.0.1:#{port}", port: port}}
  end

  test "hosted URL with a known variant returns the seeded transform", %{base_url: base_url} do
    {:ok, response} = Req.get(base_url <> "/acct/portrait.jpg/thumbnail", decode_body: false)

    assert response.status == 200
    assert response.headers["content-type"] == ["image/jpeg; charset=utf-8"]

    {:ok, decoded} = Image.from_binary(response.body)
    assert Image.width(decoded) == 120
    assert Image.height(decoded) == 120
  end

  test "implicit `public` variant always resolves", %{base_url: base_url} do
    {:ok, response} = Req.get(base_url <> "/acct/portrait.jpg", decode_body: false)
    assert response.status == 200
  end

  test "unknown variant returns 404 with the right error tag", %{base_url: base_url} do
    {:ok, response} =
      Req.get(base_url <> "/acct/portrait.jpg/no-such-variant", decode_body: false)

    assert response.status == 404
    assert response.headers["x-image-plug-error"] == ["variant_not_found"]
  end

  test "an image id may contain `/`", %{base_url: base_url} do
    {:ok, response} =
      Req.get(base_url <> "/acct/site/media/2026/portrait.jpg/thumbnail", decode_body: false)

    assert response.status == 200

    {:ok, decoded} = Image.from_binary(response.body)
    assert Image.width(decoded) == 120
  end

  test "hosted URLs take options in place of a variant", %{base_url: base_url} do
    {:ok, response} =
      Req.get(base_url <> "/acct/site/media/2026/portrait.jpg/width=50,format=jpeg",
        decode_body: false
      )

    assert response.status == 200

    {:ok, decoded} = Image.from_binary(response.body)
    assert Image.width(decoded) == 50
  end

  test "hosted URLs are subject to the resolver's path allow-list", %{base_url: base_url} do
    {:ok, response} = Req.get(base_url <> "/acct/site/forms/cv.jpg/thumbnail", decode_body: false)

    assert response.status == 403
    assert response.headers["x-image-plug-error"] == ["source_not_allowed"]
  end
end
