defmodule Image.Plug do
  @moduledoc """
  The library's request entry point.

  Mount this plug under whatever path your host application uses (e.g.
  `forward "/img", to: Image.Plug, init_opts: [...]` for
  `Plug.Router`, or `plug Image.Plug, [...]` from a Phoenix
  endpoint).

  ### Passthrough

  A request whose URL the configured provider does not recognise as an
  image request is passed through untouched: the plug returns the
  connection un-halted and unsent so the host application's remaining
  plugs handle it. This makes `plug Image.Plug` safe to mount at the
  root of a Phoenix endpoint ahead of your router — only genuine image
  URLs are claimed; everything else flows on. A URL that clearly
  intends an image request but is malformed still produces an error
  response.

  When the plug is mounted as the *sole* plug of a standalone server
  (for example a Bandit `plug:` entry with nothing downstream), an
  unrecognised URL has nowhere to pass through to; add a fallback
  route (e.g. a `Plug.Router` `match _` that returns 404) if you need
  to serve non-image paths from the same endpoint.

  ### Runtime configuration for releases

  A Phoenix endpoint calls a plug's `init/1` at *compile time*, so
  options passed inline to `plug Image.Plug, ...` — including a
  provider's `:mount` path — are frozen into the compiled module and
  cannot be read from `config/runtime.exs` or environment variables at
  boot. To configure the plug at runtime (the usual case for an Elixir
  release), pass `otp_app:`:

      # endpoint.ex
      plug Image.Plug, otp_app: :my_app

      # config/runtime.exs
      config :my_app, Image.Plug,
        provider: {Image.Plug.Provider.Cloudflare, mount: System.fetch_env!("IMAGE_MOUNT")},
        source_resolver: {Image.Plug.SourceResolver.HTTP, []}

  In this mode `init/1` stores only the app reference; the full
  configuration is read from the application environment and validated
  on each request, so a change to it applies from the next request.
  Inline options given alongside `otp_app:` act as defaults that the
  application-environment config overrides per key. Pass `:key` to
  override the config key (it defaults to `Image.Plug`).

  Alternatively, without any `Image.Plug`-specific option, Phoenix's own
  `config :my_app, MyAppWeb.Endpoint, plug_init_mode: :runtime` makes
  the endpoint run every plug's `init/1` at boot, after which inline
  `System.get_env/1` calls resolve; note that this applies to the whole
  endpoint, not just this plug.

  ### Request lifecycle

  Each request flows through:

  1. `provider.parse/2` — produces either a fully-formed pipeline +
     source, a variant lookup + source, or a passthrough source.

  2. Variant resolution against the configured
     `Image.Plug.VariantStore`. Variant URLs of the form
     `/<account>/<image-id>/<variant-name>` are expanded to the
     stored pipeline; ad-hoc URLs skip this step.

  3. `Image.Plug.Pipeline.Normaliser.normalise/1`.

  4. `source_resolver.load/2` — opens the source as a
     `Vix.Vips.Image`, preferring streaming decode.

  5. `Image.Plug.Pipeline.Interpreter.execute/2`.

  6. `Image.Plug.Pipeline.Encoder.encode/3` — produces a streaming
     body when possible.

  7. The plug pipes the body to the client via
     `Plug.Conn.send_chunked/2` + `Plug.Conn.chunk/2`. Buffered bytes
     bodies, which HTTP/1.0 clients are given, use
     `Plug.Conn.send_resp/3`. A streamed body that cannot be finished
     aborts the response: see `Image.Plug.IncompleteResponseError`.

  """

  @behaviour Plug

  alias Image.Plug.{Error, IncompleteResponseError, Pipeline, Renderer, SourceFormat, Variant}
  alias Image.Plug.Options

  require Logger

  # Errors that refuse a request outright. They are always answered
  # with their status code, never with a fallback image: re-encoding
  # the source for a request that was too large, or that ran out of
  # time or render capacity, would spend exactly what the refusal
  # protects.
  @refusal_tags [:output_too_large, :source_too_large, :overloaded, :request_timeout]

  @version Mix.Project.config()[:version]

  @default_store Image.Plug.VariantStore.ETS

  @typedoc """
  Deferred configuration produced by `init/1` when the `:otp_app` option
  is given. The full options are read from the application environment and
  validated on each `call/2`, so that a release can configure the plug
  from `config/runtime.exs`.

  """
  @type runtime_config :: {:runtime, otp_app :: atom(), key :: atom(), defaults :: keyword()}

  @impl Plug
  @doc """
  Validates configuration and returns the options passed to every
  `call/2` invocation.

  Configuration errors are programmer errors, so they raise
  `ArgumentError` at boot time rather than failing each request.

  With `otp_app: :my_app` the configuration is read from the
  application environment (`Application.get_env(:my_app, Image.Plug)`)
  on each request instead of at compile time. This is what lets an
  Elixir release configure the plug — for example a runtime `:mount`
  path — from `config/runtime.exs`. Inline options are defaults that
  the application-environment config overrides per key. In this mode
  configuration errors surface on the first request rather than at
  boot.

  ### Arguments

  * `options` is a keyword list of options.

  ### Options

  * `:otp_app` — an application whose environment holds the
    configuration, read on each request. When it is not given the
    other options are validated now.

  * `:key` — with `:otp_app`, the application-environment key that
    holds the configuration. Defaults to `Image.Plug`.

  * Every other option is described in `Image.Plug.Options`.

  ### Returns

  * An `Image.Plug.Options` struct, or

  * `{:runtime, otp_app, key, defaults}` when `:otp_app` is given.

  Raises `ArgumentError` when an option is missing or malformed,
  including an `:otp_app` that is not an atom.

  ### Example

      iex> options = Image.Plug.init(otp_app: :my_app)
      iex> elem(options, 0)
      :runtime

  """
  @spec init(keyword()) :: Options.t() | runtime_config()
  def init(options) when is_list(options) do
    case Keyword.pop(options, :otp_app) do
      {nil, options} ->
        Options.new!(options)

      {otp_app, options} when is_atom(otp_app) and not is_nil(otp_app) ->
        {key, defaults} = Keyword.pop(options, :key, __MODULE__)
        {:runtime, otp_app, key, defaults}

      {otp_app, _options} ->
        raise ArgumentError, "the :otp_app option must be an atom, got: #{inspect(otp_app)}"
    end
  end

  @impl Plug
  @doc """
  Handles a single request end-to-end.

  A request the provider does not recognise (outside its mount, say)
  passes through untouched, so a router can hand it to the next plug.
  A recognised request is resolved, transformed and encoded, and the
  connection is sent and halted: with the image, with a 304 when the
  client's `If-None-Match` matches, or with the response the
  `:on_error` policy chooses.

  ### Arguments

  * `conn` is a `t:Plug.Conn.t/0`.

  * `options` is the value `init/1` returned.

  ### Returns

  * The connection, sent and halted when the request was recognised,
    or unchanged when it was not.

  ### Example

      iex> options =
      ...>   Image.Plug.init(
      ...>     provider: {Image.Plug.Provider.Cloudflare, []},
      ...>     source_resolver:
      ...>       {Image.Plug.SourceResolver.File, root: Path.expand("test/fixtures/images")}
      ...>   )
      iex> conn = Image.Plug.call(Plug.Test.conn(:get, "/cdn-cgi/image/width=40/sample.jpg"), options)
      iex> {conn.status, conn.halted}
      {200, true}

  """
  @spec call(Plug.Conn.t(), Options.t() | runtime_config()) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn, {:runtime, otp_app, key, defaults}) do
    call(conn, runtime_options(otp_app, key, defaults))
  end

  def call(%Plug.Conn{} = original_conn, %Options{} = options) do
    start_time = System.monotonic_time()
    metadata = %{request_path: original_conn.request_path, provider: options.provider}

    # `:request_timeout` is a budget for the whole request, so the
    # deadline is fixed here and every load and render takes what remains.
    deadline = System.monotonic_time(:millisecond) + options.request_timeout

    conn =
      original_conn
      |> Plug.Conn.put_private(:image_plug_deadline, deadline)
      |> register_provider_headers(options)

    :telemetry.execute(
      options.telemetry_prefix ++ [:request, :start],
      %{system_time: System.system_time()},
      metadata
    )

    try do
      result =
        case run(conn, options) do
          # The request is not addressed to this plug. Return the conn
          # untouched and un-halted so the host application's remaining
          # plugs handle it. This is what makes `plug Image.Plug` safe to
          # mount at the root of a Phoenix endpoint.
          :skip ->
            original_conn

          # A response was sent, so the conn must be halted; otherwise a
          # following plug in an endpoint pipeline sends again and raises
          # `Plug.Conn.AlreadySentError`.
          {:ok, conn} ->
            Plug.Conn.halt(conn)

          {:error, %Error{} = error, context} ->
            Plug.Conn.halt(respond_error(conn, error, options, context))
        end

      stop_metadata =
        Map.merge(metadata, %{
          status: result.status,
          error_tag: error_tag(result),
          cache: cache_status(result)
        })

      :telemetry.execute(
        options.telemetry_prefix ++ [:request, :stop],
        %{duration: System.monotonic_time() - start_time},
        stop_metadata
      )

      result
    catch
      kind, reason ->
        :telemetry.execute(
          options.telemetry_prefix ++ [:request, :exception],
          %{duration: System.monotonic_time() - start_time},
          Map.merge(metadata, %{kind: kind, reason: reason, stacktrace: __STACKTRACE__})
        )

        abort_response(reason, conn)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  # An exception after the status line is enough for Bandit to drop an
  # HTTP/1.1 connection and for Cowboy to reset an HTTP/2 stream. Not for
  # the other two, measured on Bandit 1.15 and Cowboy 2.22: Bandit leaves
  # the HTTP/2 client waiting unless the stream's process dies, and Cowboy
  # ends an HTTP/1.1 body as if it were whole unless the connection does.
  defp abort_response(%IncompleteResponseError{}, %Plug.Conn{adapter: {adapter, state}} = conn) do
    case {adapter, Plug.Conn.get_http_protocol(conn), state} do
      {Bandit.Adapter, :"HTTP/2", _state} -> Process.exit(self(), :kill)
      {Plug.Cowboy.Conn, :"HTTP/1.1", %{pid: connection}} -> Process.exit(connection, :kill)
      _other -> true
    end
  end

  defp abort_response(_reason, _conn) do
    true
  end

  # Adds the provider's own headers to whatever response is sent. A request
  # the provider does not recognise returns the original conn, so they are
  # added only to responses this plug sends.
  defp register_provider_headers(conn, %Options{provider: provider} = options) do
    if provider_headers?(provider) do
      Plug.Conn.register_before_send(conn, fn sending ->
        sending
        |> provider.response_headers(options.provider_options)
        |> Enum.reduce(sending, fn {key, value}, acc ->
          Plug.Conn.put_resp_header(acc, key, value)
        end)
      end)
    else
      conn
    end
  end

  defp provider_headers?(provider) do
    Code.ensure_loaded?(provider) and function_exported?(provider, :response_headers, 2)
  end

  # Resolves and validates the application-environment configuration for the
  # `:otp_app` mode on each request. Resolution takes under a microsecond, so
  # nothing is cached, and a change to the application environment applies
  # from the next request.
  defp runtime_options(otp_app, key, defaults) do
    app_config = Application.get_env(otp_app, key, [])
    Options.new!(Keyword.merge(defaults, app_config))
  end

  defp cache_status(%Plug.Conn{} = conn) do
    case Plug.Conn.get_resp_header(conn, "x-image-plug-cache") do
      [status | _] -> status
      [] -> nil
    end
  end

  defp error_tag(%Plug.Conn{} = conn) do
    case Plug.Conn.get_resp_header(conn, "x-image-plug-error") do
      [tag | _] -> tag
      [] -> nil
    end
  end

  defp run(conn, options) do
    with {:ok, parsed} <- wrap(options.provider.parse(conn, options.provider_options)) do
      dispatch_parsed(conn, parsed, options)
    end
  end

  # Passthrough: the provider did not recognise the URL as its own.
  defp dispatch_parsed(_conn, :skip, _options) do
    :skip
  end

  defp dispatch_parsed(conn, {:info, kind, source} = parsed, options) do
    with :ok <- wrap_unit(verify_signature(conn, parsed, options)) do
      run_info(conn, kind, source, options)
    end
  end

  defp dispatch_parsed(conn, parsed, options) do
    with :ok <- wrap_unit(verify_signature(conn, parsed, options)) do
      run_render(conn, parsed, options)
    end
  end

  defp run_render(conn, parsed, options) do
    with {:ok, pipeline, source} <- wrap(resolve(parsed, options)),
         {:ok, normalised} <- wrap(Pipeline.Normaliser.normalise(pipeline)),
         {:ok, loaded, meta} <- wrap(load_render_source(conn, source, normalised, options)),
         {:ok, image} <- wrap(frames(loaded, normalised, accept_header(conn), meta)),
         :ok <-
           wrap_unit(check_source_pixels(source_size(image, meta), options.max_source_pixels)),
         {:ok, layer_seeds} <- layer_seeds(conn, normalised, image, meta, options) do
      chosen_format = chosen_format(normalised, accept_header(conn), meta, image)

      cache =
        Image.Plug.Cache.compute(meta, normalised, chosen_format, layer_seeds: layer_seeds)

      if Image.Plug.Cache.fresh?(conn, cache.etag) do
        {:ok, send_not_modified(conn, cache)}
      else
        serve(conn, normalised, image, meta, options, cache)
      end
    end
  end

  # A still whose pipeline starts by scaling the whole image down is opened
  # shrunk (see `Image.Plug.Pipeline.ShrinkOnLoad`). The resolver passes the
  # function to `Image.open/2`, which calls it with the header in the
  # process that loads. When it shrinks, it sends the size before the
  # shrink there, and the load reads it back into the meta as
  # `:source_size`.
  defp load_render_source(conn, source, normalised, options) do
    pages = pages(normalised)
    shrink = Pipeline.ShrinkOnLoad.shrink_function(normalised)

    if is_nil(shrink) do
      load_source(conn, source, options, pages)
    else
      load_shrunk_source(conn, source, options, pages, shrink)
    end
  end

  defp load_shrunk_source(conn, source, options, pages, shrink) do
    resolver_options = Keyword.put(options.source_resolver_options, :pages, pages)

    within_deadline(conn, options, fn ->
      loader = self()
      reference = make_ref()

      reported_shrink = fn header ->
        factor = shrink.(header)

        if factor > 1 do
          send(loader, {reference, {Image.width(header), Image.height(header)}})
        end

        factor
      end

      resolver_options
      |> Keyword.put(:shrink, reported_shrink)
      |> then(&options.source_resolver.load(source, &1))
      |> with_source_size(reference)
    end)
  end

  defp with_source_size({:ok, image, meta}, reference) do
    receive do
      {^reference, size} -> {:ok, image, Map.put(meta, :source_size, size)}
    after
      0 -> {:ok, image, meta}
    end
  end

  defp with_source_size(error, _reference) do
    error
  end

  # The size of the source before it was opened shrunk.
  defp source_size(image, meta) do
    Map.get_lazy(meta, :source_size, fn -> {Image.width(image), Image.height(image)} end)
  end

  # Every call to the resolver goes through `Renderer.load/2`, so that a
  # slow upstream cannot hold the request past its `:request_timeout`.
  defp load_source(conn, source, options, pages \\ 1) do
    resolver_options = Keyword.put(options.source_resolver_options, :pages, pages)

    within_deadline(conn, options, fn ->
      options.source_resolver.load(source, resolver_options)
    end)
  end

  # Every frame of an animated source is loaded when the response may keep
  # them (an output that may be GIF or WebP, with animation not turned off)
  # or when a frame other than the first is asked for.
  defp pages(%Pipeline{output: %Pipeline.Operations.Format{frame: frame}})
       when is_integer(frame) and frame != 1 do
    :all
  end

  defp pages(%Pipeline{output: %Pipeline.Operations.Format{anim?: true, frame: nil, type: type}})
       when type in [:gif, :webp, :auto, :source] do
    :all
  end

  defp pages(_pipeline) do
    1
  end

  # The frame asked for is cut out first. What is left keeps its frames only
  # when the chosen format writes them; otherwise its first frame is cut
  # out, before anything reads the size.
  defp frames(image, %Pipeline{output: output}, accept, meta) do
    with {:ok, selected} <- selected_frame(image, output) do
      animated? = Pipeline.Frames.animated?(selected)
      type = Pipeline.Encoder.output_type(output, accept, Map.get(meta, :content_type), animated?)

      if animated? and output.anim? and Pipeline.Frames.animates?(type) do
        {:ok, selected}
      else
        Pipeline.Frames.first(selected)
      end
    end
  end

  defp selected_frame(image, %Pipeline.Operations.Format{frame: nil}) do
    {:ok, image}
  end

  defp selected_frame(image, %Pipeline.Operations.Format{frame: frame}) do
    Pipeline.Frames.select(image, frame)
  end

  defp within_deadline(conn, options, fun) do
    Renderer.load(fun, renderer: options.renderer, timeout: remaining_time(conn))
  end

  # The `etag_seed` of each distinct overlay source the pipeline's `Draw`
  # layers name, so the ETag changes when an overlay does. The resolver's
  # `etag_seed/2` identifies a source without loading it, so the overlays
  # are loaded only for a request that renders. A failure carries the
  # base image as context, as a failure inside the render does.
  defp layer_seeds(conn, normalised, image, meta, options) do
    sources = layer_sources(normalised)

    case load_layer_seeds(conn, sources, options) do
      {:ok, seeds} ->
        {:ok, seeds}

      {:error, %Error{} = error} ->
        {:error, error, %{image: image, meta: meta, metadata: normalised.output.metadata}}
    end
  end

  defp layer_sources(%Pipeline{operations: operations}) do
    operations
    |> drawn_sources()
    |> Enum.uniq()
  end

  # A layer's own operations may draw more layers.
  defp drawn_sources(operations) do
    for %Pipeline.Operations.Draw{layers: layers} <- operations,
        %Pipeline.Operations.Draw.Layer{source: source, operations: layer_operations} <- layers,
        drawn <- [source | drawn_sources(layer_operations)] do
      drawn
    end
  end

  defp load_layer_seeds(_conn, [], _options) do
    {:ok, []}
  end

  defp load_layer_seeds(conn, [_ | _] = sources, options) do
    within_deadline(conn, options, fn -> collect_layer_seeds(sources, options, []) end)
  end

  defp collect_layer_seeds([], _options, seeds) do
    {:ok, Enum.reverse(seeds)}
  end

  defp collect_layer_seeds([source | rest], options, seeds) do
    resolver = options.source_resolver
    resolver_options = options.source_resolver_options

    with {:ok, seed} <- Image.Plug.SourceResolver.etag_seed(resolver, source, resolver_options) do
      collect_layer_seeds(rest, options, [seed | seeds])
    end
  end

  # Answers from the derivative cache when it holds this response, and
  # renders it otherwise.
  defp serve(conn, normalised, image, meta, options, cache) do
    case cached(options, cache.etag) do
      {:ok, body, entry} ->
        conn = put_cache_status(conn, options, "hit")
        {:ok, send_body(conn, body, entry.content_type, entry.headers, cache)}

      :miss ->
        render_and_send(conn, normalised, image, meta, options, cache)
    end
  end

  defp render_and_send(conn, normalised, image, meta, options, cache) do
    context = %{image: image, meta: meta, metadata: normalised.output.metadata}
    conn = put_cache_status(conn, options, "miss")

    case run_encode(conn, normalised, image, meta, options, cache) do
      {:ok, _} = ok -> ok
      {:error, %Error{} = error} -> {:error, error, context}
    end
  end

  defp cached(%{derivative_cache: nil}, _key) do
    :miss
  end

  defp cached(%{derivative_cache: module, derivative_cache_options: cache_options}, key) do
    case module.get(key, cache_options) do
      {:ok, body, entry} ->
        {:ok, body, entry}

      {:error, :not_found} ->
        :miss

      {:error, reason} ->
        Logger.warning("image_plug: derivative cache lookup failed: #{inspect(reason)}")
        :miss
    end
  end

  # Stores a fully delivered render under its ETag. Runs in the render
  # task, after the response has been sent.
  defp cache_writer(%{derivative_cache: nil}, _key) do
    nil
  end

  defp cache_writer(%{derivative_cache: module, derivative_cache_options: cache_options}, key) do
    fn body, content_type, headers ->
      entry = %{content_type: content_type, headers: headers}

      case module.put(key, body, entry, cache_options) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("image_plug: derivative cache write failed: #{inspect(reason)}")
      end
    end
  end

  defp put_cache_status(conn, %{derivative_cache: nil}, _status) do
    conn
  end

  defp put_cache_status(conn, _options, status) do
    Plug.Conn.put_resp_header(conn, "x-image-plug-cache", status)
  end

  # Info-document requests (currently only IIIF Image API 3.0
  # `info.json`). Loads the source long enough to read its
  # dimensions, builds the JSON document, and sends it as JSON-LD, or
  # as plain JSON to a client that asks for that. No transform happens —
  # the source bytes are not encoded into the response.
  defp run_info(conn, :iiif_image_info, source, options) do
    with {:ok, image, _meta} <- wrap(load_source(conn, source, options)) do
      id = iiif_base_uri(conn)

      doc =
        Image.Plug.Provider.IIIF.InfoJson.build(id, upright_dimensions(image),
          max_area: options.max_pixels
        )

      body =
        doc
        |> :json.encode()
        |> IO.iodata_to_binary()

      conn
      |> Plug.Conn.put_resp_header("content-type", iiif_info_type(accept_header(conn)))
      |> Plug.Conn.put_resp_header("vary", "accept")
      |> Plug.Conn.put_resp_header("cache-control", "public, max-age=86400")
      |> Plug.Conn.send_resp(200, body)
      |> then(&{:ok, &1})
    end
  end

  # A bare IIIF identifier, the image's base URI, redirects to its
  # info.json (IIIF Image API 3.0 §2.2).
  defp run_info(conn, :iiif_base_uri, _source, _options) do
    conn
    |> Plug.Conn.put_resp_header("location", iiif_base_uri(conn) <> "/info.json")
    |> Plug.Conn.put_resp_header("cache-control", "public, max-age=86400")
    |> Plug.Conn.send_resp(303, "")
    |> then(&{:ok, &1})
  end

  # A CORS preflight: no body, the methods a client may use, and the
  # headers it asked to send. The provider adds the allowed origin.
  defp run_info(conn, :cors_preflight, _source, _options) do
    requested = Plug.Conn.get_req_header(conn, "access-control-request-headers")

    conn
    |> Plug.Conn.put_resp_header("access-control-allow-methods", "GET, HEAD, OPTIONS")
    |> put_allowed_headers(requested)
    |> Plug.Conn.put_resp_header("access-control-max-age", "86400")
    |> Plug.Conn.send_resp(204, "")
    |> then(&{:ok, &1})
  end

  defp put_allowed_headers(conn, []) do
    conn
  end

  defp put_allowed_headers(conn, [_ | _] = requested) do
    Plug.Conn.put_resp_header(conn, "access-control-allow-headers", Enum.join(requested, ", "))
  end

  # The size of the image once it is turned upright from its EXIF
  # orientation, as every render sees it: orientations 5 to 8 are a
  # quarter turn, which swaps the width and height.
  defp upright_dimensions(image) do
    width = Image.width(image)
    height = Image.height(image)

    case Vix.Vips.Image.header_value(image, "orientation") do
      {:ok, orientation} when orientation in 5..8 -> {height, width}
      _other -> {width, height}
    end
  end

  # The image's base URI, which is the `id` of its info.json: the request
  # URL without its query and without `/info.json` (IIIF Image API 3.0
  # §5.2).
  defp iiif_base_uri(%Plug.Conn{} = conn) do
    conn
    |> Plug.Conn.request_url()
    |> URI.parse()
    |> Map.put(:query, nil)
    |> URI.to_string()
    |> String.replace_suffix("/info.json", "")
  end

  # JSON-LD with the IIIF context as its profile, unless the client asks
  # for plain JSON and not for JSON-LD (IIIF Image API 3.0 §5.1).
  defp iiif_info_type(accept) do
    if plain_json?(accept) do
      "application/json"
    else
      ~s(application/ld+json;profile="http://iiif.io/api/image/3/context.json")
    end
  end

  defp plain_json?(nil) do
    false
  end

  defp plain_json?(accept) do
    types =
      accept
      |> String.split(",")
      |> Enum.map(&media_type/1)

    "application/json" in types and "application/ld+json" not in types
  end

  defp media_type(entry) do
    entry
    |> String.split(";", parts: 2)
    |> hd()
    |> String.trim()
    |> String.downcase()
  end

  # Lifts `{:ok, ...}` and `{:error, %Error{}}` into the
  # `{:error, error, nil}` shape used by `respond_error/4` for
  # errors that occur before the source is loaded.
  defp wrap({:ok, _} = ok) do
    ok
  end

  defp wrap({:ok, _, _} = ok) do
    ok
  end

  defp wrap({:ok, _, _, _} = ok) do
    ok
  end

  defp wrap({:error, %Error{} = error}) do
    {:error, error, nil}
  end

  defp wrap_unit(:ok) do
    :ok
  end

  defp wrap_unit({:error, %Error{} = error}) do
    {:error, error, nil}
  end

  # Verifies the request signature when the plug is configured with
  # `:signing`. Returns `:ok` when no signing config is present (the
  # default), when a valid signature is supplied, or when signatures
  # are not required and none was supplied. A variant stored with
  # `never_require_signed_urls?: true` needs no signature, though one
  # that is supplied is still checked.
  defp verify_signature(_conn, _parsed, %{signing: nil}) do
    :ok
  end

  defp verify_signature(
         %Plug.Conn{} = conn,
         parsed,
         %{signing: %{keys: keys} = signing} = options
       ) do
    required? = Map.get(signing, :required?, false) and not unsigned_variant?(parsed, options)

    Image.Plug.Signing.verify(request_path_with_query(conn), keys, required?: required?)
  end

  # Overrides change what a variant renders, so a request that carries
  # them still needs a signature.
  defp unsigned_variant?({:variant, name, [], _source}, options) do
    case options.variant_store.get(name, options.variant_store_options) do
      {:ok, %Image.Plug.Variant{never_require_signed_urls?: true}} -> true
      _other -> false
    end
  end

  defp unsigned_variant?(_parsed, _options) do
    false
  end

  defp request_path_with_query(%Plug.Conn{request_path: path, query_string: ""}) do
    path
  end

  defp request_path_with_query(%Plug.Conn{request_path: path, query_string: q}) do
    "#{path}?#{q}"
  end

  defp run_encode(conn, normalised, image, meta, options, cache) do
    with {:ok, layers} <- load_layers(conn, layer_sources(normalised), options) do
      run_encode(conn, normalised, image, layers, meta, options, cache)
    end
  end

  defp run_encode(conn, normalised, image, layers, meta, options, cache) do
    interpreter_options = [
      resolve_layer_source: &Map.fetch!(layers, &1),
      max_pixels: options.max_pixels,
      output_format: chosen_format(normalised, accept_header(conn), meta, image),
      source_size: Map.get(meta, :source_size)
    ]

    encode_options = [
      animated: Pipeline.Frames.animated?(image),
      source_content_type: meta.content_type,
      source_chroma_subsampling: chroma_subsampling(image),
      accept: accept_header(conn),
      buffer: body_form(conn)
    ]

    # Runs in a render task: the interpreter, the encode, and the
    # enumeration of the encoded stream all happen there.
    render = fn ->
      with :ok <- ensure_readable(image, normalised.output),
           {:ok, transformed} <-
             Pipeline.Interpreter.execute(normalised, image, interpreter_options) do
        normalise_encode(Pipeline.Encoder.encode(transformed, normalised.output, encode_options))
      end
    end

    with {:ok, body, content_type, extra_headers} <-
           render(render, conn, options, on_complete: cache_writer(options, cache.etag)) do
      {:ok, send_body(conn, body, content_type, extra_headers, cache)}
    end
  end

  # How a JPEG source samples its colour, which Cloudinary keeps.
  defp chroma_subsampling(image) do
    case Vix.Vips.Image.header_value(image, "jpeg-chroma-subsample") do
      {:ok, sampling} when is_binary(sampling) -> sampling
      _other -> nil
    end
  end

  # A JSON document is made from the header, so the pixels are not read.
  defp ensure_readable(_image, %Pipeline.Operations.Format{type: :json}) do
    :ok
  end

  defp ensure_readable(image, _output) do
    SourceFormat.ensure_readable(image)
  end

  # HTTP/1.0 has no chunks: a streamed body ends where the connection
  # does, and a client cannot tell whether it is whole. It is buffered
  # instead, and sent with its length. nginx asks its upstream in HTTP/1.0
  # unless told otherwise.
  defp body_form(conn) do
    if Plug.Conn.get_http_protocol(conn) == :"HTTP/1.0" do
      :bytes
    else
      :stream
    end
  end

  defp render(fun, conn, options, extra \\ []) do
    Renderer.run(fun, [renderer: options.renderer, timeout: remaining_time(conn)] ++ extra)
  end

  defp remaining_time(%Plug.Conn{private: %{image_plug_deadline: deadline}}) do
    max(deadline - System.monotonic_time(:millisecond), 0)
  end

  # The format the encoder will emit, for a cache key that differs
  # across negotiated outputs. The encoder makes the same choice with
  # the same function, so the key always matches the body: an AVIF or JPEG
  # XL that this libvips cannot write is named as the WebP it is served as.
  defp chosen_format(%Pipeline{output: output}, accept, meta, image) do
    animated? = Pipeline.Frames.animated?(image)

    output
    |> Pipeline.Encoder.output_type(accept, Map.get(meta, :content_type), animated?)
    |> Pipeline.Encoder.written_type()
  end

  defp normalise_encode({:ok, body, content_type}) do
    {:ok, body, content_type, []}
  end

  defp normalise_encode({:ok, body, content_type, headers}) do
    {:ok, body, content_type, headers}
  end

  defp normalise_encode({:error, _} = error) do
    error
  end

  defp accept_header(conn) do
    case Plug.Conn.get_req_header(conn, "accept") do
      [] -> nil
      [_ | _] = values -> Enum.join(values, ", ")
    end
  end

  # Loads the overlays before the render takes a slot, so a slow upstream
  # does not hold one. Each is kept with the result of its load, so an
  # overlay that fails matters only if its layer is drawn.
  defp load_layers(_conn, [], _options) do
    {:ok, %{}}
  end

  defp load_layers(conn, [_ | _] = sources, options) do
    within_deadline(conn, options, fn ->
      {:ok, Map.new(sources, &{&1, load_layer(&1, options)})}
    end)
  end

  # An overlay is drawn from its first frame, on every frame of an animation.
  defp load_layer(source, options) do
    resolver_options = Keyword.put(options.source_resolver_options, :pages, 1)

    with {:ok, image, _meta} <- options.source_resolver.load(source, resolver_options),
         :ok <-
           check_source_pixels(
             {Image.width(image), Image.height(image)},
             options.max_source_pixels
           ) do
      {:ok, image}
    end
  end

  # Refuses a source larger than `:max_source_pixels`. Reads only the
  # header, so it runs before libvips decodes any pixels.
  defp check_source_pixels({width, height}, max_source_pixels) do
    if width * height > max_source_pixels do
      {:error,
       Error.new(
         :source_too_large,
         "the source of #{width}x#{height} pixels exceeds the limit of #{max_source_pixels} pixels",
         details: %{width: width, height: height, max_source_pixels: max_source_pixels}
       )}
    else
      :ok
    end
  end

  defp resolve({:pipeline, pipeline, source}, _options) do
    {:ok, pipeline, source}
  end

  defp resolve({:passthrough, source}, _options) do
    # Passthrough still runs through the interpreter (a no-operation pass) and
    # the encoder, so an image is turned upright, limited in size and
    # rid of its metadata whether or not the URL asks for a transform.
    pipeline = Pipeline.new(output: %Pipeline.Operations.Format{type: :source})

    {:ok, pipeline, source}
  end

  defp resolve({:variant, name, overrides, source}, options) do
    case options.variant_store.get(name, options.variant_store_options) do
      {:ok, variant} ->
        merged = apply_variant_overrides(variant.pipeline, overrides)
        {:ok, merged, source}

      {:error, :not_found} ->
        {:error, Error.new(:variant_not_found, "no such variant", details: %{name: name})}
    end
  end

  # Per-request overrides arrive as a keyword list of
  # `Image.Plug.Pipeline` field replacements. The override shape
  # we currently honour is `{:output, %Operations.Format{}}` to swap the
  # output format. More override shapes land alongside the providers
  # that emit them.
  defp apply_variant_overrides(pipeline, []) do
    pipeline
  end

  defp apply_variant_overrides(pipeline, overrides) when is_list(overrides) do
    Enum.reduce(overrides, pipeline, fn
      {:output, %Image.Plug.Pipeline.Operations.Format{} = format}, acc ->
        Image.Plug.Pipeline.put_output(acc, format)

      {:on_error, value}, acc ->
        %{acc | on_error: value}

      _other, acc ->
        acc
    end)
  end

  defp send_body(conn, {:stream, stream}, content_type, extra_headers, cache) do
    conn
    |> put_cache_headers(cache)
    |> put_extra_headers(extra_headers)
    |> put_content_type(content_type)
    |> Plug.Conn.send_chunked(200)
    |> stream_chunks(stream)
  end

  defp send_body(conn, {:file, path}, content_type, extra_headers, cache) do
    conn
    |> put_cache_headers(cache)
    |> put_extra_headers(extra_headers)
    |> put_content_type(content_type)
    |> Plug.Conn.send_file(200, path)
  end

  defp send_body(conn, {:bytes, bytes}, content_type, extra_headers, cache) do
    conn
    |> put_cache_headers(cache)
    |> put_extra_headers(extra_headers)
    |> put_content_type(content_type)
    |> Plug.Conn.send_resp(200, bytes)
  end

  defp send_not_modified(conn, cache) do
    conn
    |> put_cache_headers(cache)
    |> Plug.Conn.send_resp(304, "")
  end

  # `Plug.Conn.put_resp_content_type/2` appends `charset=utf-8`, which
  # is meaningful only for text. Image bodies are binary, and RFC 8259
  # defines no charset parameter for JSON, so only `text/*` keeps it.
  defp put_content_type(conn, "text/" <> _ = content_type) do
    Plug.Conn.put_resp_content_type(conn, content_type)
  end

  defp put_content_type(conn, content_type) do
    Plug.Conn.put_resp_content_type(conn, content_type, nil)
  end

  defp put_cache_headers(conn, cache) do
    conn
    |> Plug.Conn.put_resp_header("etag", ~s("#{cache.etag}"))
    |> Plug.Conn.put_resp_header("cache-control", cache.cache_control)
    |> put_vary(cache)
    |> put_last_modified(cache)
  end

  defp put_vary(conn, %{vary: []}) do
    conn
  end

  # Added beside a `Vary` the host has set, such as `Origin` for CORS.
  defp put_vary(conn, %{vary: [_ | _] = vary}) do
    Plug.Conn.prepend_resp_headers(conn, [{"vary", Enum.join(vary, ", ")}])
  end

  defp put_last_modified(conn, %{last_modified: %DateTime{} = ts}) do
    Plug.Conn.put_resp_header(conn, "last-modified", format_http_date(ts))
  end

  defp put_last_modified(conn, _cache) do
    conn
  end

  defp format_http_date(%DateTime{} = ts) do
    # RFC 7231 IMF-fixdate: "Sun, 06 Nov 1994 08:49:37 GMT"
    Calendar.strftime(ts, "%a, %d %b %Y %H:%M:%S GMT")
  end

  defp put_extra_headers(conn, headers) do
    Enum.reduce(headers, conn, fn {key, value}, acc ->
      Plug.Conn.put_resp_header(acc, key, value)
    end)
  end

  defp stream_chunks(conn, stream) do
    Enum.reduce_while(stream, conn, fn chunk, acc ->
      case Plug.Conn.chunk(acc, chunk) do
        {:ok, acc} ->
          {:cont, acc}

        {:error, :closed} ->
          {:halt, acc}

        {:error, reason} ->
          raise IncompleteResponseError,
            tag: :send_failed,
            reason: "a chunk could not be sent: #{inspect(reason)}"
      end
    end)
  end

  defp respond_error(conn, %Error{} = error, options, context) do
    log_error(error)

    case error_policy(error, resolved_on_error(options.on_error)) do
      :raise ->
        raise "image_plug: #{error.tag}: #{error.message}"

      :fallback_to_source ->
        case context do
          %{image: image, meta: meta, metadata: metadata} ->
            send_fallback_source(conn, error, image, meta, metadata, options)

          _ ->
            send_status_error(conn, error)
        end

      :render_error_image ->
        send_error_image(conn, error)

      :status_text ->
        send_status_error(conn, error)

      {:status, code} when is_integer(code) ->
        send_status_error(conn, %{error | tag: error.tag}, code)
    end
  end

  # A request refused for its size gets a status response whatever the
  # policy. Falling back to the source would re-encode it on every
  # refused request, and both fallback policies answer 200, which
  # hides the refusal from the client and from caches.
  defp error_policy(%Error{tag: tag}, policy)
       when tag in @refusal_tags and policy in [:fallback_to_source, :render_error_image] do
    :status_text
  end

  defp error_policy(_error, policy) do
    policy
  end

  defp resolved_on_error(:auto) do
    auto_policy(detect_env())
  end

  defp resolved_on_error(other) do
    other
  end

  # Detects the runtime environment. Returns, in priority order:
  #
  #   1. the value of `config :image_plug, :env, ...` when set;
  #   2. `Mix.env/0` when Mix is loaded (interactive, dev, test);
  #   3. `nil` — meaning "no env detected", the typical shape of a mix
  #      release (which strips Mix by design).
  defp detect_env do
    cond do
      env = Application.get_env(:image_plug, :env) -> env
      Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) -> Mix.env()
      true -> nil
    end
  end

  @doc false
  # Pure mapping from detected env to a concrete error policy. Public for
  # unit testing only — the Mix-unavailable branch cannot otherwise be
  # exercised from a test suite that itself runs under Mix.
  #
  # `nil` (release / undetected) maps to the production-safe policy so that
  # a release without explicit configuration does not serve a visible error
  # image; the previous default was `:render_error_image`, which caused
  # exactly that in production releases.
  def __auto_policy__(env) do
    auto_policy(env)
  end

  defp auto_policy(:prod) do
    :fallback_to_source
  end

  defp auto_policy(nil) do
    :fallback_to_source
  end

  defp auto_policy(_env) do
    :render_error_image
  end

  defp send_status_error(conn, error, status \\ nil) do
    status = status || Error.status(error)
    body = "image_plug: #{error.tag}: #{error.message}"

    conn
    |> put_content_type("text/plain")
    |> Plug.Conn.put_resp_header("x-image-plug-error", to_string(error.tag))
    |> Plug.Conn.put_resp_header("cache-control", "no-store")
    |> put_retry_after(error)
    |> Plug.Conn.send_resp(status, body)
  end

  defp put_retry_after(conn, %Error{tag: :overloaded}) do
    Plug.Conn.put_resp_header(conn, "retry-after", "1")
  end

  defp put_retry_after(conn, _error) do
    conn
  end

  # The source is re-encoded under the request's own metadata policy
  # (`:copyright` unless the URL chose otherwise), exactly as a normal
  # response would be, so a failed transform cannot ship GPS or other
  # tags that a successful one would have stripped.
  defp send_fallback_source(conn, error, image, meta, metadata, options) do
    format = %Pipeline.Operations.Format{
      type: Pipeline.Encoder.source_format(Map.get(meta, :content_type)),
      metadata: metadata
    }

    encode = fn -> normalise_encode(Pipeline.Encoder.encode(image, format, buffer: :bytes)) end

    case render(encode, conn, options) do
      {:ok, {:bytes, bytes}, content_type, _headers} ->
        conn
        |> put_content_type(content_type)
        |> Plug.Conn.put_resp_header("x-image-plug-error", to_string(error.tag))
        |> Plug.Conn.put_resp_header("cache-control", "no-store")
        |> Plug.Conn.send_resp(200, bytes)

      _ ->
        send_status_error(conn, error)
    end
  end

  defp send_error_image(conn, error) do
    body = render_error_placeholder(error)

    conn
    |> put_content_type("image/png")
    |> Plug.Conn.put_resp_header("x-image-plug-error", to_string(error.tag))
    |> Plug.Conn.put_resp_header("cache-control", "no-store")
    |> Plug.Conn.send_resp(200, body)
  end

  # Renders a PNG placeholder (400×300) with the error tag and message
  # painted onto a high-contrast background. Built from libvips create
  # operations (`Image.new/3`, `Image.Draw.rect/6`, `Image.Text.text/2`)
  # rather than a loader, so it still renders when the host blocks
  # libvips' untrusted loaders such as SVG.
  defp render_error_placeholder(%Error{} = error) do
    case build_error_placeholder(error) do
      {:ok, bytes} ->
        bytes

      {:error, reason} ->
        fallback_error_bytes(reason)
    end
  rescue
    # A NIF boundary: libvips can raise rather than return an error.
    exception -> fallback_error_bytes(exception)
  end

  defp build_error_placeholder(%Error{tag: tag, message: message}) do
    with {:ok, canvas} <- Image.new(400, 300, color: "#fde2e2"),
         {:ok, canvas} <-
           Image.Draw.rect(canvas, 2, 2, 396, 296,
             color: "#b71c1c",
             fill: false,
             stroke_width: 4
           ),
         {:ok, canvas} <-
           draw_text(canvas, "image_server error", 20, 40,
             font_size: 22,
             font_weight: :bold,
             text_fill_color: "#b71c1c"
           ),
         {:ok, canvas} <-
           draw_text(canvas, to_string(tag), 20, 85,
             font: "monospace",
             font_size: 16,
             text_fill_color: "#7f1010"
           ),
         {:ok, canvas} <-
           draw_text(canvas, String.slice(message, 0, 120), 20, 120,
             font_size: 14,
             text_fill_color: "#7f1010",
             width: 360
           ) do
      Image.write(canvas, :memory, suffix: ".png")
    end
  end

  # `Image.Text.text/2` HTML-escapes the string, so the error message
  # cannot inject Pango markup.
  defp draw_text(canvas, string, x, y, options) do
    with {:ok, text} <- Image.Text.text(string, options) do
      Image.compose(canvas, text, x: x, y: y)
    end
  end

  # A 1×1 transparent PNG, used only when the placeholder itself cannot be
  # rendered. Logged, so a host sees why its error images are blank.
  defp fallback_error_bytes(reason) do
    Logger.warning(fn ->
      "image_plug: could not render the error placeholder, serving a 1×1 PNG: " <>
        inspect(reason)
    end)

    <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1, 8, 6,
      0, 0, 0, 31, 21, 196, 137, 0, 0, 0, 13, 73, 68, 65, 84, 120, 156, 99, 0, 1, 0, 0, 5, 0, 1,
      13, 10, 45, 180, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130>>
  end

  defp log_error(%Error{} = error) do
    Logger.error(fn ->
      "image_plug request failed: tag=#{error.tag} message=#{error.message} " <>
        "details=#{inspect(error.details)}"
    end)
  end

  # ---------- public helpers ----------

  @doc """
  Returns the library version as a string.

  ### Returns

  * A semver-like version string such as `"0.1.0-dev"`.

  ### Example

      iex> is_binary(Image.Plug.version())
      true

  """
  @spec version() :: String.t()
  def version do
    @version
  end

  @doc """
  Returns the default telemetry prefix used by the request plug.

  ### Returns

  * The list of atoms `[:image_plug]`.

  ### Example

      iex> Image.Plug.default_telemetry_prefix()
      [:image_plug]

  """
  @spec default_telemetry_prefix() :: [atom(), ...]
  def default_telemetry_prefix do
    [:image_plug]
  end

  @doc """
  Inserts or updates a variant.

  ### Arguments

  * `name_or_variant` is either a variant name string or a complete
    `Image.Plug.Variant` struct.

  * When the first argument is a name, the second argument is either
    a Cloudflare-style options string, an `Image.Plug.Pipeline`
    struct, or a `{provider_module, options_string}` tuple.

  ### Options

  * `:store` — `{module, options}` tuple identifying the store.
    Defaults to `{Image.Plug.VariantStore.ETS, []}`.

  * `:metadata` — arbitrary metadata map stored on the variant.

  * `:never_require_signed_urls?` — when `true`, a request that names
    the variant alone, with no overrides, is served without a signature
    even when the plug's `:signing` requires one. A signature that is
    supplied is still checked. Defaults to `false`.

  * `:server` — the store process to write through, for a store that
    takes one (the ETS store's owner process).

  ### Returns

  * `{:ok, variant}` on success, or

  * `{:error, reason}` on failure (e.g. invalid options string).

  ### Example

      iex> {:ok, variant} = Image.Plug.put_variant("doc-put-thumb", "width=100,fit=cover")
      iex> variant.name
      "doc-put-thumb"
      iex> Image.Plug.delete_variant("doc-put-thumb")
      :ok

  """
  @spec put_variant(Variant.t() | String.t(), term(), keyword()) ::
          {:ok, Variant.t()} | {:error, term()}
  def put_variant(name_or_variant, definition_or_options \\ [], options \\ [])

  def put_variant(%Variant{} = variant, options, _ignored) when is_list(options) do
    {store, store_options} = store(options)
    store.put(variant, Keyword.merge(store_options, Keyword.take(options, [:server, :table])))
  end

  def put_variant(name, definition, options) when is_binary(name) do
    case to_variant(name, definition, options) do
      {:ok, variant} -> put_variant(variant, options, [])
      {:error, _} = error -> error
    end
  end

  @doc """
  Fetches a variant by name.

  ### Arguments

  * `name` is the variant's name.

  * `options` is a keyword list of options.

  ### Options

  * `:store` — `{module, options}` tuple identifying the store.
    Defaults to `{Image.Plug.VariantStore.ETS, []}`.

  * `:table` — the table to read, for a store that takes one (the ETS
    store's table name).

  ### Returns

  * `{:ok, variant}` when the variant exists, or

  * `{:error, :not_found}` when it does not.

  ### Example

      iex> case Image.Plug.get_variant("public") do
      ...>   {:ok, variant} -> variant.name
      ...>   {:error, _} -> nil
      ...> end
      "public"

  """
  @spec get_variant(String.t(), keyword()) ::
          {:ok, Variant.t()} | {:error, :not_found}
  def get_variant(name, options \\ []) when is_binary(name) do
    {store, store_options} = store(options)
    store.get(name, Keyword.merge(store_options, Keyword.take(options, [:table])))
  end

  @doc """
  Deletes a variant by name.

  ### Arguments

  * `name` is the variant's name.

  * `options` is a keyword list of options.

  ### Options

  * `:store` — `{module, options}` tuple identifying the store.
    Defaults to `{Image.Plug.VariantStore.ETS, []}`.

  * `:server` — the store process to write through, for a store that
    takes one (the ETS store's owner process).

  ### Returns

  * `:ok` on success, or

  * `{:error, :not_found}` if the variant does not exist.

  ### Example

      iex> Image.Plug.delete_variant("no-such-variant")
      {:error, :not_found}

  """
  @spec delete_variant(String.t(), keyword()) :: :ok | {:error, :not_found}
  def delete_variant(name, options \\ []) when is_binary(name) do
    {store, store_options} = store(options)
    store.delete(name, Keyword.merge(store_options, Keyword.take(options, [:server])))
  end

  @doc """
  Lists every variant in the store.

  ### Arguments

  * `options` is a keyword list of options.

  ### Options

  * `:store` — `{module, options}` tuple identifying the store.
    Defaults to `{Image.Plug.VariantStore.ETS, []}`.

  * `:table` — the table to read, for a store that takes one (the ETS
    store's table name).

  ### Returns

  * `{:ok, variants}`. The order is store-defined; the default ETS
    store sorts by name.

  ### Example

      iex> {:ok, variants} = Image.Plug.list_variants()
      iex> Enum.any?(variants, &(&1.name == "public"))
      true

  """
  @spec list_variants(keyword()) :: {:ok, [Variant.t()]}
  def list_variants(options \\ []) do
    {store, store_options} = store(options)
    store.list(Keyword.merge(store_options, Keyword.take(options, [:table])))
  end

  defp store(options) do
    case Keyword.get(options, :store, {@default_store, []}) do
      module when is_atom(module) ->
        {module, []}

      {module, store_options} when is_atom(module) and is_list(store_options) ->
        {module, store_options}
    end
  end

  defp to_variant(name, %Pipeline{} = pipeline, options) do
    {:ok,
     %Variant{
       name: name,
       pipeline: pipeline,
       options: nil,
       metadata: Keyword.get(options, :metadata, %{}),
       never_require_signed_urls?: Keyword.get(options, :never_require_signed_urls?, false)
     }}
  end

  defp to_variant(name, options_string, options) when is_binary(options_string) do
    to_variant(name, {Image.Plug.Provider.Cloudflare, options_string}, options)
  end

  defp to_variant(name, {provider, options_string}, options)
       when is_atom(provider) and is_binary(options_string) do
    case parse_with(provider, options_string) do
      {:ok, pipeline} ->
        {:ok,
         %Variant{
           name: name,
           pipeline: pipeline,
           options: options_string,
           metadata: Keyword.get(options, :metadata, %{}),
           never_require_signed_urls?: Keyword.get(options, :never_require_signed_urls?, false)
         }}

      {:error, _} = error ->
        error
    end
  end

  defp to_variant(_name, other, _options) do
    {:error,
     Image.Plug.Error.new(
       :invalid_option,
       "variant definition must be an options string, a Pipeline, or a {provider, string} tuple",
       details: %{got: inspect(other)}
     )}
  end

  defp parse_with(Image.Plug.Provider.Cloudflare, options_string) do
    Image.Plug.Provider.Cloudflare.Options.parse(options_string)
  end

  defp parse_with(provider, _options_string) do
    {:error,
     Image.Plug.Error.new(
       :invalid_option,
       "no options-string parser registered for provider",
       details: %{provider: provider}
     )}
  end
end
