defmodule Image.Plug.SourceResolver.HTTP do
  @moduledoc """
  Source resolver that streams images from `http(s)://` URLs.

  Decoding is streaming-friendly: the body flows from the socket
  into libvips chunk-by-chunk via
  `Image.from_req_stream_with_response/2`, which uses `Req.get/2`
  with `into: :self`, feeds bytes into
  `Vix.Vips.Image.new_from_enum/1`, and returns the response headers
  alongside the image.

  ### The ETag seed

  The `etag_seed` names the URL and the version of the image the
  upstream served: the URL with the upstream `ETag` header, or with
  `Last-Modified` when there is no `ETag`. A changed upstream image
  therefore gets a new ETag and a new derivative cache key. An
  upstream that sends neither header is identified by its URL alone,
  so a change there is not seen until the URL changes.

  `c:Image.Plug.SourceResolver.etag_seed/2`, which identifies a `draw`
  overlay without decoding it, takes the same headers from a `HEAD`
  request with no retries. If the `HEAD` fails or is refused (an S3
  presigned `GET` URL refuses `HEAD`, for example), it falls back to
  the URL alone, and any real fetch error is reported by the `GET`.

  ### Configuration

  * `:allowed_hosts` (required) — list of hostname strings the
    resolver will fetch from. Hosts not on the list are rejected
    with `:invalid_option`. Pass `:any` to disable the allow-list
    (only sensible when this resolver sits behind a host-supplied
    auth/auditing layer).

  * `:allowed_formats` — the source formats the resolver will decode,
    as a list of `t:Image.Plug.SourceFormat.format/0` atoms, or `:any`.
    Defaults to `Image.Plug.SourceFormat.default_formats/0`, the raster
    formats browsers and phones produce. The format is identified from
    the loader libvips chose, by content rather than by URL, and a
    source in any other format is refused with
    `:unsupported_source_format` before its pixels are decoded.

  * `:timeout` — milliseconds to wait between chunks, and for the
    response to an overlay's `HEAD`. Defaults to `5_000`.

  ### Limitations

  * The upstream `Last-Modified` is used in the seed but is not
    forwarded as the response's `:last_modified`.

  * Response body size is bounded by whatever limits the configured
    `Req` request honours; we do not impose an additional cap in
    this resolver.

  * Requires the optional `:req` dependency. If `Req` is not loaded
    the resolver returns `:not_implemented` at request time.

  """

  @behaviour Image.Plug.SourceResolver

  # Image defines `from_req_stream_with_response/2` only when Req is
  # loaded, and Req is an optional dependency. `ensure_req_loaded/0`
  # checks for it at runtime.
  @compile {:no_warn_undefined,
            [
              {Image, :from_req_stream_with_response, 2},
              {Req, :head, 2},
              {Req.Response, :get_header, 2}
            ]}

  @default_timeout 5_000

  alias Image.Plug.{Error, Source, SourceFormat}

  @impl Image.Plug.SourceResolver
  def load(%Source{kind: :url, ref: url}, options) when is_binary(url) do
    allowed_formats = Keyword.get(options, :allowed_formats, SourceFormat.default_formats())

    with :ok <- ensure_req_loaded(),
         :ok <- ensure_host_allowed(url, Keyword.fetch!(options, :allowed_hosts)),
         {:ok, image, response} <- open_stream(url, options),
         {:ok, format} <- SourceFormat.loaded(image),
         :ok <- SourceFormat.ensure_allowed(format, allowed_formats) do
      meta = %{
        content_type: SourceFormat.content_type(format),
        etag_seed: seed(url, response),
        byte_size: 0
      }

      {:ok, image, meta}
    end
  end

  def load(%Source{kind: kind}, _options) do
    unsupported_kind(kind)
  end

  @impl Image.Plug.SourceResolver
  def etag_seed(%Source{kind: :url, ref: url}, options) when is_binary(url) do
    with :ok <- ensure_req_loaded(),
         :ok <- ensure_host_allowed(url, Keyword.fetch!(options, :allowed_hosts)) do
      {:ok, seed(url, head(url, options))}
    end
  end

  def etag_seed(%Source{kind: kind}, _options) do
    unsupported_kind(kind)
  end

  defp unsupported_kind(kind) do
    {:error,
     Error.new(:invalid_option, "SourceResolver.HTTP only handles :url sources",
       details: %{got_kind: kind}
     )}
  end

  defp ensure_req_loaded do
    if Code.ensure_loaded?(Req) and
         function_exported?(Image, :from_req_stream_with_response, 2) do
      :ok
    else
      {:error,
       Error.new(
         :not_implemented,
         "SourceResolver.HTTP requires the optional :req dependency to be loaded"
       )}
    end
  end

  defp ensure_host_allowed(_url, :any), do: :ok

  defp ensure_host_allowed(url, allowed_hosts) when is_list(allowed_hosts) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) ->
        if host in allowed_hosts do
          :ok
        else
          {:error,
           Error.new(:invalid_option, "source host is not on the allow-list",
             details: %{host: host, allowed: allowed_hosts}
           )}
        end

      _ ->
        {:error, Error.new(:invalid_option, "could not extract host from URL")}
    end
  end

  # The seed names the URL and the version the upstream served: its
  # `ETag`, else its `Last-Modified`, else nothing beyond the URL, which
  # keeps the seed of an upstream without validators what it always was.
  defp seed(url, response) do
    case validator(response) do
      {name, value} -> :crypto.hash(:sha256, [url, 0, name, 0, value])
      nil -> :crypto.hash(:sha256, url)
    end
  end

  defp validator(nil) do
    nil
  end

  defp validator(response) do
    etag = Req.Response.get_header(response, "etag")
    last_modified = Req.Response.get_header(response, "last-modified")

    case {etag, last_modified} do
      {[value | _], _} -> {"etag", value}
      {[], [value | _]} -> {"last-modified", value}
      {[], []} -> nil
    end
  end

  # A `HEAD` that fails or is refused yields no validators, so the seed
  # falls back to the URL. No retries: this runs in the connection
  # process, outside the render's `:request_timeout`.
  defp head(url, options) do
    timeout = Keyword.get(options, :timeout, @default_timeout)

    case Req.head(url, receive_timeout: timeout, retry: false) do
      {:ok, %{status: status} = response} when status in 200..299 -> response
      {:ok, _response} -> nil
      {:error, _exception} -> nil
    end
  end

  defp open_stream(url, options) do
    timeout = Keyword.get(options, :timeout, @default_timeout)

    case Image.from_req_stream_with_response(url, timeout: timeout) do
      {:ok, image, response} ->
        {:ok, image, response}

      {:error, reason} ->
        {:error,
         Error.new(:source_fetch_error, "failed to fetch source over HTTP",
           details: %{url: url, reason: inspect(reason)}
         )}
    end
  end
end
