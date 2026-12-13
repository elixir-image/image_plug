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
  request. If the `HEAD` fails or is refused (an S3
  presigned `GET` URL refuses `HEAD`, for example), it falls back to
  the URL alone, and any real fetch error is reported by the `GET`.

  ### Configuration

  * `:allowed_hosts` (required) — list of hostname strings the
    resolver will fetch from. Hosts not on the list are rejected
    with `:invalid_option`, and so is a redirect to one, before any
    request is made to it. List every host an allowed host redirects
    to. Pass `:any` to disable the allow-list (only sensible when
    this resolver sits behind a host-supplied auth/auditing layer).

  * `:allowed_formats` — the source formats the resolver will decode,
    as a list of `t:Image.Plug.SourceFormat.format/0` atoms, or `:any`.
    Defaults to `Image.Plug.SourceFormat.default_formats/0`, the raster
    formats browsers and phones produce. The format is identified from
    the loader libvips chose, by content rather than by URL, and a
    source in any other format is refused with
    `:unsupported_source_format` before its pixels are decoded.

  * `:timeout` — milliseconds to wait for a connection, for the
    response, and for each chunk of the body. Defaults to `5_000`. An
    upstream that takes longer, or that answers with an error, is
    `:source_fetch_error` (502) without another try. However slowly the
    body arrives, the plug's `:request_timeout` ends the request.

  * `:fail_on` — how damaged a source may be before it is refused with
    `:unsupported_source_format` (415), as for
    `Image.Plug.SourceResolver.File`. Defaults to `:truncated`, which
    refuses a JPEG, PNG or GIF that is cut short at the upstream. A
    download that stops part-way is `:source_fetch_error` whatever this
    is, if the upstream gave the length or used chunks.

  * `:pages` — `1` or `:all`, as for `Image.Plug.SourceResolver.File`.
    `Image.Plug` sets it for each request. Defaults to `1`.

  * `:shrink` — a function of the header image, as for
    `Image.Plug.SourceResolver.File`. `Image.Plug` sets it for a request
    that scales the whole image down. Omit it to open the whole image.

  ### Start order

  Two things must be running before a request is served: the `:req`
  application, whose connection pool makes the requests, and
  `Image.Supervisor`, which runs the downloads. The `:image_plug`
  application starts both. A host that sets `:image_plug` to
  `runtime: false` starts them itself: it adds `:req` to its
  `:extra_applications`, and lists `Image.Supervisor` in its supervision
  tree, ahead of the endpoint. Without `Image.Supervisor` every source is
  an `:internal` error (500), and without `:req` a `:source_fetch_error`
  (502).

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

  defmodule RefusedURLError do
    @moduledoc false

    # Carries the error for a refused URL out of the Req request that was
    # about to fetch it. Req takes only an exception there.
    defexception [:error]

    @impl Exception
    def message(%{error: error}) do
      error.message
    end
  end

  # Image defines `from_req_stream_with_response/2` only when Req is
  # loaded, and Req is an optional dependency. `ensure_req_loaded/0`
  # checks for it at runtime.
  @compile {:no_warn_undefined,
            [
              {Image, :from_req_stream_with_response, 2},
              {Req, :head, 1},
              {Req, :merge, 2},
              {Req, :new, 1},
              {Req.Request, :append_request_steps, 2},
              {Req.Request, :halt, 2},
              {Req.Response, :get_header, 2}
            ]}

  @default_timeout 5_000

  # The reasons `Image.from_req_stream_with_response/2` gives when the
  # request fails. `:not_started` and `:invalid_option` are mistakes in the
  # host's setup, and with any other reason the body arrived and is not an
  # image libvips can open.
  @request_failures [:request_failed, :http_error, :timed_out]

  @host_name ~r/\A[A-Za-z0-9._~-]+\z/

  # Whitespace and control characters, which `URI.parse/1` lets through.
  @unsafe_characters ~r/[\s\x00-\x1f\x7f]/

  alias Image.Plug.{Error, Source, SourceFormat}

  @impl Image.Plug.SourceResolver
  def load(%Source{kind: :url, ref: url}, options) when is_binary(url) do
    allowed_formats = Keyword.get(options, :allowed_formats, SourceFormat.default_formats())

    with :ok <- ensure_req_loaded(),
         :ok <- ensure_url_allowed(URI.parse(url), Keyword.fetch!(options, :allowed_hosts)),
         {:ok, fail_on} <- SourceFormat.fail_on(options),
         {:ok, image, response} <- open_stream(url, fail_on, options),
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
         :ok <- ensure_url_allowed(URI.parse(url), Keyword.fetch!(options, :allowed_hosts)) do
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

  # A request that checks its URL as its last step. Req runs the steps
  # again for each redirect it follows, so no hop is fetched unchecked.
  #
  # Req would retry a failed request three times, over seven seconds or
  # more, while the client waits. Only a connection the upstream closed
  # is tried again, once: a pooled connection can have been closed while
  # it was idle.
  defp request(url, options) do
    allowed_hosts = Keyword.fetch!(options, :allowed_hosts)
    timeout = Keyword.get(options, :timeout, @default_timeout)

    [
      url: url,
      receive_timeout: timeout,
      retry: &retry?/2,
      max_retries: 1,
      retry_delay: 0,
      retry_log_level: false
    ]
    |> Req.new()
    |> put_connect_timeout(timeout)
    |> Req.Request.append_request_steps(
      image_plug_allowed_url: fn request -> check_request(request, allowed_hosts) end
    )
  end

  defp retry?(_request, %{__struct__: Req.TransportError, reason: :closed}) do
    true
  end

  defp retry?(_request, _response_or_exception) do
    false
  end

  # Req refuses `:connect_options` beside a `:finch` pool, which a host
  # can have set for every request with `Req.default_options/1`. The pool
  # then has its own connect timeout.
  defp put_connect_timeout(%{options: %{finch: _pool}} = request, _timeout) do
    request
  end

  defp put_connect_timeout(%{options: options} = request, timeout) do
    connect_options =
      options
      |> Map.get(:connect_options, [])
      |> Keyword.put_new(:timeout, timeout)

    Req.merge(request, connect_options: connect_options)
  end

  defp check_request(request, allowed_hosts) do
    case ensure_url_allowed(request.url, allowed_hosts) do
      :ok -> request
      {:error, error} -> Req.Request.halt(request, %RefusedURLError{error: error})
    end
  end

  defp ensure_url_allowed(%URI{} = uri, allowed_hosts) do
    with :ok <- ensure_fetchable(uri) do
      ensure_host_allowed(uri.host, allowed_hosts)
    end
  end

  # Req exits the calling process, or raises, for a URL it cannot connect
  # to, such as one with a port out of range.
  defp ensure_fetchable(%URI{scheme: scheme, host: host, port: port} = uri)
       when scheme in ["http", "https"] and is_binary(host) and port in 1..65_535 do
    if valid_host?(host) and not Regex.match?(@unsafe_characters, URI.to_string(uri)) do
      :ok
    else
      unfetchable(uri)
    end
  end

  defp ensure_fetchable(%URI{} = uri) do
    unfetchable(uri)
  end

  defp unfetchable(uri) do
    {:error,
     Error.new(:invalid_option, "source URL is not a valid http or https URL",
       details: %{scheme: uri.scheme, host: uri.host, port: uri.port}
     )}
  end

  defp valid_host?(host) do
    Regex.match?(@host_name, host) or
      match?({:ok, _address}, :inet.parse_address(String.to_charlist(host)))
  end

  defp ensure_host_allowed(_host, :any) do
    :ok
  end

  defp ensure_host_allowed(host, allowed_hosts) when is_list(allowed_hosts) do
    if host in allowed_hosts do
      :ok
    else
      {:error,
       Error.new(:invalid_option, "source host is not on the allow-list",
         details: %{host: host, allowed: allowed_hosts}
       )}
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
  # falls back to the URL.
  defp head(url, options) do
    url
    |> request(options)
    |> Req.head()
    |> successful_response()
  rescue
    # Finch raises when no pooled connection frees up in time, and exits
    # when its pool goes down. This is the boundary with it.
    _exception -> nil
  catch
    :exit, _reason -> nil
  end

  defp successful_response({:ok, %{status: status} = response}) when status in 200..299 do
    response
  end

  defp successful_response(_refused_or_failed) do
    nil
  end

  defp open_stream(url, fail_on, options) do
    timeout = Keyword.get(options, :timeout, @default_timeout)

    stream_options =
      [timeout: timeout, fail_on: fail_on, pages: Keyword.get(options, :pages, 1)] ++
        Keyword.take(options, [:shrink])

    case Image.from_req_stream_with_response(request(url, options), stream_options) do
      {:ok, image, response} ->
        {:ok, image, response}

      {:error, %Image.Error{value: %RefusedURLError{error: error}}} ->
        {:error, error}

      {:error, %Image.Error{reason: reason} = error} when reason in @request_failures ->
        {:error,
         Error.new(:source_fetch_error, "failed to fetch source over HTTP",
           details: %{url: url, reason: inspect(error)}
         )}

      {:error, %Image.Error{reason: :not_started, message: message}} ->
        {:error, Error.new(:internal, message, details: %{url: url})}

      {:error, %Image.Error{reason: :invalid_option, message: message}} ->
        {:error, Error.new(:invalid_option, "SourceResolver.HTTP: " <> message)}

      {:error, reason} ->
        {:error,
         Error.new(:unsupported_source_format, "could not decode source image",
           details: %{url: url, reason: inspect(reason)}
         )}
    end
  end
end
