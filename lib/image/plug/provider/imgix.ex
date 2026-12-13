defmodule Image.Plug.Provider.Imgix do
  @moduledoc """
  Imgix URL provider.

  Wires `Image.Plug.Provider.Imgix.URL` (URL recognition),
  `Image.Plug.Provider.Imgix.Signing` (optional signature verification),
  and `Image.Plug.Provider.Imgix.Options` (option parsing) into the
  `Image.Plug.Provider` behaviour.

  Mount under any path (typically the root of an imgix-style
  subdomain). Every request under the mount is treated as a
  transform request whose options come from the query string.

  ### Options

  * `:mount` — string path prefix the plug is mounted under.
    Stripped before treating the rest as the source path. Defaults
    to `""`.

  * `:strict?` — `true` (default) rejects an imgix parameter that is
    not implemented, such as `txt`, with `:unsupported_option`.
    `false` logs and ignores it. Parameters that are not imgix's,
    such as the `vsn` of a Phoenix static path, are always ignored.

  * `:signing` — `nil` (default; no signing) or
    `%{keys: [...], required?: bool}`. When set, every request
    URL must carry a valid `?s=<hex>` parameter, the one imgix's
    SDKs write. It covers the whole path, `:mount` included. See
    `Image.Plug.Provider.Imgix.Signing`.

  ### URL forms recognised

  * `<mount>/<source-path>?<options>` — web-folder source.

  * `<mount>/<percent-encoded-https-url>?<options>` — web-proxy
    source.

  ### Conformance

  See `guides/imgix_conformance.md` for the per-option support
  matrix and the documented gaps.

  """

  @behaviour Image.Plug.Provider

  alias Image.Plug.Error
  alias Image.Plug.Provider.Imgix.{Options, Signing, URL}

  @impl Image.Plug.Provider
  def parse(%Plug.Conn{} = conn, options) when is_list(options) do
    case URL.parse(conn, Keyword.take(options, [:mount])) do
      :unrecognised ->
        {:ok, :skip}

      {:ok, %{shape: :imgix, options: query_string, source: source}} ->
        with :ok <- verify_signature(conn, options),
             {:ok, pipeline} <- Options.parse(query_string, parser_options(conn, options)) do
          {:ok, {:pipeline, pipeline, source}}
        end

      {:error, _reason} = error ->
        error
    end
  end

  # imgix reads the `DPR` and `Width` hints only, not `Sec-CH-DPR` or
  # `Sec-CH-Width` (measured on the live CDN, 2026-12-13).
  defp parser_options(conn, options) do
    options
    |> Keyword.take([:strict?])
    |> Keyword.put(:client_dpr, request_header(conn, "dpr"))
    |> Keyword.put(:client_width, request_header(conn, "width"))
    |> Keyword.put(:save_data, request_header(conn, "save-data"))
  end

  defp request_header(conn, name) do
    List.first(Plug.Conn.get_req_header(conn, name))
  end

  defp verify_signature(conn, options) do
    case Keyword.get(options, :signing) do
      nil ->
        :ok

      %{keys: [_ | _] = keys} = signing ->
        Signing.verify(
          request_path_with_query(conn),
          keys,
          required?: Map.get(signing, :required?, false)
        )

      other ->
        {:error,
         Error.new(
           :invalid_option,
           "imgix :signing must be nil or %{keys: [...], required?: bool}",
           details: %{got: inspect(other)}
         )}
    end
  end

  defp request_path_with_query(%Plug.Conn{request_path: path, query_string: ""}) do
    path
  end

  defp request_path_with_query(%Plug.Conn{request_path: path, query_string: q}) do
    "#{path}?#{q}"
  end
end
