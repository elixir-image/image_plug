defmodule Image.Plug.Provider.ImageKit do
  @moduledoc """
  ImageKit URL provider.

  Wires `Image.Plug.Provider.ImageKit.URL` (URL recognition),
  `Image.Plug.Provider.ImageKit.Signing` (optional signature verification),
  and `Image.Plug.Provider.ImageKit.Options` (option parsing) into
  the `Image.Plug.Provider` behaviour.

  Mount under any path (typically the root of an imagekit-style
  domain or behind a per-account endpoint segment).

  ### Options

  * `:mount` — string path prefix the plug is mounted under.
    Stripped before processing. Defaults to `""`.

  * `:endpoint` — additional path prefix to strip after `:mount`.
    ImageKit URLs commonly include a per-account endpoint segment
    (e.g. `/your_imagekit_id/`). Defaults to `""`.

  * `:strict?` — `true` (default) rejects unknown ImageKit option
    keys with `:unknown_option`. `false` logs and ignores them.

  * `:signing` — `nil` (default; no signing) or
    `%{keys: [...], required?: bool}`. When set, every request URL
    must carry a valid `?ik-s=<hex>` parameter, the one ImageKit's
    SDKs write. It covers the URL after the mount and `:endpoint`, so
    set `:endpoint` when URLs have one. See
    `Image.Plug.Provider.ImageKit.Signing`.

  ### URL forms recognised

  * `<mount>/<endpoint>/tr:<transforms>/<source>` — path-prefix
    transforms.

  * `<mount>/<endpoint>/<source>?tr=<transforms>` — query-string
    transforms.

  ### Conformance

  See `guides/image_kit_conformance.md` for the per-option support
  matrix and the documented gaps.

  """

  @behaviour Image.Plug.Provider

  alias Image.Plug.Error
  alias Image.Plug.Provider.ImageKit.{Options, Signing, URL}

  @impl Image.Plug.Provider
  def parse(%Plug.Conn{} = conn, options) when is_list(options) do
    case URL.parse(conn, Keyword.take(options, [:mount, :endpoint])) do
      :unrecognised ->
        {:ok, :skip}

      {:ok, parsed} ->
        build_result(conn, parsed, options)

      {:error, _reason} = error ->
        error
    end
  end

  defp build_result(conn, parsed, options) do
    with :ok <- verify_signature(conn, options),
         {:ok, pipeline} <- Options.parse(parsed.options, parser_options(conn, options)) do
      {:ok, {:pipeline, pipeline, parsed.source}}
    end
  end

  defp parser_options(conn, options) do
    options
    |> Keyword.take([:strict?])
    |> Keyword.put(:client_dpr, client_dpr(conn))
    |> Keyword.put(:save_data, List.first(Plug.Conn.get_req_header(conn, "save-data")))
  end

  # The client's device pixel ratio for `dpr-auto`: `Sec-CH-DPR` wins over
  # `DPR`, as on the live CDN.
  defp client_dpr(conn) do
    case Plug.Conn.get_req_header(conn, "sec-ch-dpr") do
      [hint | _rest] -> hint
      [] -> List.first(Plug.Conn.get_req_header(conn, "dpr"))
    end
  end

  defp verify_signature(conn, options) do
    case Keyword.get(options, :signing) do
      nil ->
        :ok

      %{keys: [_ | _] = keys} = signing ->
        Signing.verify(
          request_path_with_query(conn),
          keys,
          required?: Map.get(signing, :required?, false),
          endpoint: endpoint(conn, options)
        )

      other ->
        {:error,
         Error.new(
           :invalid_option,
           "imagekit :signing must be nil or %{keys: [...], required?: bool}",
           details: %{got: inspect(other)}
         )}
    end
  end

  # ImageKit does not sign the URL endpoint, which here is everything before the
  # transformation: where the plug is mounted, and `:endpoint`.
  defp endpoint(conn, options) do
    segments =
      for key <- [:mount, :endpoint],
          segment <-
            options
            |> Keyword.get(key, "")
            |> String.split("/", trim: true) do
        segment
      end

    {endpoint, _rest} = Image.Plug.Signing.split_request_path(conn, segments)
    endpoint
  end

  defp request_path_with_query(%Plug.Conn{request_path: path, query_string: ""}) do
    path
  end

  defp request_path_with_query(%Plug.Conn{request_path: path, query_string: q}) do
    "#{path}?#{q}"
  end
end
