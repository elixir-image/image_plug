defmodule Image.Plug.Provider.IIIF do
  @moduledoc """
  [IIIF Image API 3.0](https://iiif.io/api/image/3.0/) URL provider.

  Recognises and parses the IIIF Image API URL form into the canonical
  `Image.Plug.Pipeline` IR. Targets [Compliance Level 2](https://iiif.io/api/image/3.0/compliance/),
  the level most production servers implement.

  ### URL form

      <mount>/<endpoint>/<identifier>/<region>/<size>/<rotation>/<quality>.<format>

  Where:

  * `<mount>` is whatever path prefix the plug is `forward`-mounted at
    in the host's router. Stripped before recognition.

  * `<endpoint>` is an optional per-server prefix segment (e.g. `iiif/3`
    for a vanilla deployment, `image` for Wellcome Collection's server).
    Configured via the provider's `:endpoint` option.

  * `<identifier>` is the source asset's identifier — typically a
    filename or content-addressed key. Percent-encoded; `%2F` separates
    sub-paths within the identifier.

  * `<region>` is `full` | `square` | `<x,y,w,h>` | `pct:<x,y,w,h>`.

  * `<size>` is `max` | `^max` | `<w>,` | `,<h>` | `<w>,<h>` |
    `!<w>,<h>` | `pct:<n>` and any of those forms with the `^` upscale
    prefix. Without `^` the image is never made larger than the
    region: `!<w>,<h>` stops at the region's own size, and the other
    forms answer 400 when they would exceed it.

  * `<rotation>` is any number `0..360`, optionally prefixed with `!`
    for mirror-then-rotate. Decimal angles are accepted.

  * `<quality>` is `default` | `color` | `gray` | `bitonal`.

  * `<format>` is `jpg` | `png`, or `gif` | `webp` | `tif` | `jp2` |
    `avif` where the local libvips writes it, as
    `Image.Plug.Provider.IIIF.InfoJson.formats/0` lists them.

  Two endpoints are also defined by the spec:

  * `<mount>/<endpoint>/<identifier>/info.json` — the discovery
    document. Handled by `Image.Plug.Provider.IIIF.InfoJson`.

  * `<mount>/<endpoint>/<identifier>` — the base URI, answered with a
    `303 See Other` redirect to its info.json, as the spec requires.

  An `OPTIONS` request to any of them is answered as a CORS preflight,
  and every response allows any origin; see `response_headers/2`.

  ### Options

  * `:mount` — string path prefix this plug is mounted under.
    Defaults to `""`. Stripped from `path_info` before parsing.

  * `:endpoint` — additional path segment between mount and
    identifier. Defaults to `"iiif/3"` (matching the IIIF reference
    server convention). Set to `""` for servers that publish at the
    mount root.

  * `:strict?` — if `true` (default), unknown URL segments produce
    an `:malformed_url` error. If `false`, the parser is more
    permissive — useful while migrating older Image API 2.x URLs.

  ### Compliance

  Level 2 of the IIIF Image API 3.0 spec, with mirroring, arbitrary
  rotation, upscaling and the profile `Link` header besides. The full
  compliance matrix ships in `guides/iiif_conformance.md`.

  """

  @behaviour Image.Plug.Provider

  alias Image.Plug.Provider.IIIF.{Options, URL}

  @allow_any_origin {"access-control-allow-origin", "*"}
  @profile_link {"link", ~s(<http://iiif.io/api/image/3/level2.json>;rel="profile")}

  @impl Image.Plug.Provider
  def parse(%Plug.Conn{} = conn, options) when is_list(options) do
    case URL.parse(conn, Keyword.take(options, [:mount, :endpoint])) do
      :unrecognised ->
        {:ok, :skip}

      {:ok, recognised} ->
        build_result(conn.method, recognised, options)

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Returns the headers the IIIF Image API asks for on a response.

  Every response allows any origin (`Access-Control-Allow-Origin: *`),
  as the `cors` feature requires, and a successful one names the
  compliance level in a `Link` header, as `profileLinkHeader` does.

  ### Arguments

  * `conn` is the response about to be sent, with its status set.

  * `options` is the provider's keyword list of options, which this
    function does not use.

  ### Returns

  * A list of `{name, value}` headers.

  ### Example

      iex> conn = %Plug.Conn{status: 200}
      iex> Image.Plug.Provider.IIIF.response_headers(conn, [])
      [
        {"access-control-allow-origin", "*"},
        {"link", ~s(<http://iiif.io/api/image/3/level2.json>;rel="profile")}
      ]

  """
  @impl Image.Plug.Provider
  @spec response_headers(Plug.Conn.t(), keyword()) :: [{String.t(), String.t()}]
  def response_headers(%Plug.Conn{status: status}, _options) when status in 200..299 do
    [@allow_any_origin, @profile_link]
  end

  def response_headers(%Plug.Conn{}, _options) do
    [@allow_any_origin]
  end

  # A browser asks before a request it may not send as it is.
  defp build_result("OPTIONS", %{source: source}, _options) do
    {:ok, {:info, :cors_preflight, source}}
  end

  defp build_result(_method, %{kind: :info_json, source: source}, _options) do
    # `Image.Plug` reads the source via the configured resolver,
    # extracts width/height, and hands them to
    # `Image.Plug.Provider.IIIF.InfoJson.build/3`.
    {:ok, {:info, :iiif_image_info, source}}
  end

  defp build_result(_method, %{kind: :base_uri, source: source}, _options) do
    {:ok, {:info, :iiif_base_uri, source}}
  end

  defp build_result(_method, %{kind: :image, options_segments: segments, source: source}, options) do
    with {:ok, pipeline} <- Options.parse(segments, Keyword.take(options, [:strict?])) do
      {:ok, {:pipeline, pipeline, source}}
    end
  end
end
