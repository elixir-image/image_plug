defmodule Image.Plug.Cache do
  @moduledoc """
  HTTP-cache helpers used by `Image.Plug`.

  It computes a stable ETag from the source's `etag_seed`, the
  normalised pipeline's fingerprint and the versions of the rendering
  code, evaluates `If-None-Match` for conditional GETs, and produces a
  default `Cache-Control` directive.

  The ETag is a strong validator. `compute/4` returns it bare, as it is
  used for the key of a derivative cache, and `Image.Plug` puts it in
  double quotes in the `ETag` header. It is computed as:

      base64url(sha256(meta.etag_seed <> "|" <> pipeline_fingerprint <> "|" <> chosen_format <> "|" <> rendering_version <> layer_seeds))

  where `layer_seeds` is `"|" <> seed` for the `etag_seed` of each
  distinct overlay source a `Draw` layer names, in order, and empty when
  the pipeline draws nothing. The pipeline fingerprint names an overlay
  only by its source reference, so without the seeds a replaced overlay
  file would keep its ETag.

  Because the pipeline is normalised first, two URLs that differ
  only in option order produce the same ETag — bandwidth-friendly
  and cache-friendly.

  `rendering_version/0` names the versions of image_plug, `image`,
  `vix`, `image_vision` (when present) and libvips. Upgrading any of
  them changes every ETag, so a browser or CDN revalidating with
  `If-None-Match` gets the new rendering rather than a `304`, and an
  `Image.Plug.DerivativeCache` (keyed on the ETag) renders afresh
  instead of serving entries from before the upgrade. The codec
  libraries a system libvips links against (libheif, libaom, libjpeg)
  are not visible from Elixir: rebuilding libvips against a new codec
  without changing its version leaves the ETag unchanged.

  """

  alias Image.Plug.Pipeline

  # image_plug's own version, fixed when this module compiles.
  @image_plug_version Mix.Project.config()[:version]

  # The applications whose code shapes the rendered bytes. `:image_vision`
  # is optional and supplies the face detector for face-aware crops.
  @rendering_applications [:image, :vix, :image_vision]

  @rendering_version_key {__MODULE__, :rendering_version}

  # By default `inspect/2` leaves out what comes after 50 items, which eight
  # overlays reach, and the end of a string over 4096 characters.
  @inspect_options [limit: :infinity, printable_limit: :infinity]

  @typedoc """
  The shape returned by `compute/4`. The plug attaches these to the
  conn before the body is sent.

  """
  @type cache_info :: %{
          required(:etag) => String.t(),
          required(:cache_control) => String.t(),
          optional(:last_modified) => DateTime.t(),
          optional(:vary) => [String.t()]
        }

  @default_cache_control "public, max-age=3600, stale-while-revalidate=86400"

  # For a source the resolver marks `immutable?: true`: its bytes never
  # change under the same URL, so caches need never revalidate.
  @immutable_cache_control "public, max-age=31536000, immutable"

  @doc """
  Computes cache headers for a given source meta + normalised
  pipeline + chosen output format.

  ### Arguments

  * `meta` is the `Image.Plug.SourceResolver.meta` map.

  * `pipeline` is the (normalised) `Image.Plug.Pipeline`.

  * `chosen_format` is an atom describing the actual output format
    selected by the encoder (e.g. `:webp` even when the request was
    `format=auto`). Caller passes this so that two requests choosing
    different formats get different ETags.

  * `options` is a keyword list of options.

  ### Options

  * `:rendering_version` is the string naming the versions of the
    rendering code that the ETag covers. The default is
    `rendering_version/0`. Pass another value to compute the ETag a
    different set of library versions gives the same request.

  * `:layer_seeds` is a list of the `etag_seed`s of the overlay sources
    the pipeline's `Draw` layers name, in the order they first appear.
    The default is `[]`. Each seed is hashed after the rendering
    version, so a changed overlay gives a new ETag.

  ### Returns

  * A `t:cache_info/0` map. `:vary` holds `"Accept"` when the request's
    `Accept` header chooses the format, then the pipeline's own `:vary`
    headers.

  ### Example

      iex> pipeline = Image.Plug.Pipeline.new(provider: Image.Plug.Provider.Cloudflare)
      iex> info = Image.Plug.Cache.compute(%{etag_seed: "photo.jpg|1024|0"}, pipeline, :webp)
      iex> info.cache_control
      "public, max-age=3600, stale-while-revalidate=86400"
      iex> info.etag == Image.Plug.Cache.compute(%{etag_seed: "photo.jpg|1024|0"}, pipeline, :webp,
      ...>   rendering_version: "image_plug=0.0.0").etag
      false

  """
  @spec compute(map(), Pipeline.t(), atom(), keyword()) :: cache_info()
  def compute(meta, %Pipeline{} = pipeline, chosen_format, options \\ []) do
    version = Keyword.get_lazy(options, :rendering_version, &rendering_version/0)
    layer_seeds = Keyword.get(options, :layer_seeds, [])
    etag = etag(meta, pipeline, chosen_format, version, layer_seeds)
    base = %{etag: etag, cache_control: cache_control(meta), vary: vary(pipeline)}

    case Map.get(meta, :last_modified) do
      %DateTime{} = ts -> Map.put(base, :last_modified, ts)
      _ -> base
    end
  end

  @doc """
  Returns whether the request's `If-None-Match` header matches the
  computed ETag, so the response can be a 304.

  `If-None-Match: *` matches any ETag, since a request that gets this
  far has an image to answer with. Also accepts the weak form,
  `W/"..."`, and the ETag without its quotes, since some intermediaries
  weaken or strip them.

  ### Arguments

  * `conn` is a `t:Plug.Conn.t/0`.

  * `etag` is the response's ETag without quotes, as `compute/4` returns
    it.

  ### Returns

  * `true` when any entry of any `If-None-Match` header matches or is
    `*`, or

  * `false` otherwise.

  ### Example

      iex> conn =
      ...>   Plug.Test.conn(:get, "/")
      ...>   |> Plug.Conn.put_req_header("if-none-match", ~s(W/"abc", "def"))
      iex> Image.Plug.Cache.fresh?(conn, "def")
      true
      iex> Image.Plug.Cache.fresh?(conn, "xyz")
      false

  """
  @spec fresh?(Plug.Conn.t(), String.t()) :: boolean()
  def fresh?(%Plug.Conn{} = conn, etag) when is_binary(etag) do
    quoted = quoted_etag(etag)

    conn
    |> Plug.Conn.get_req_header("if-none-match")
    |> Enum.any?(fn header ->
      header
      |> String.split(",", trim: true)
      |> Enum.any?(fn entry ->
        normalised =
          entry
          |> String.trim()
          |> String.replace_prefix("W/", "")

        normalised in ["*", etag, quoted]
      end)
    end)
  end

  @doc """
  Computes a stable fingerprint for a normalised pipeline. Used by
  `compute/4` and exposed for tests.

  ### Arguments

  * `pipeline` is an `Image.Plug.Pipeline`.

  ### Returns

  * A 32-byte SHA-256 digest of the pipeline's operations and output format.
    Pipelines with the same operations and output have the same fingerprint.

  ### Example

      iex> alias Image.Plug.Pipeline
      iex> a = Pipeline.append(Pipeline.new(), %Pipeline.Operations.Resize{width: 100})
      iex> b = Pipeline.append(Pipeline.new(), %Pipeline.Operations.Resize{width: 200})
      iex> byte_size(Image.Plug.Cache.fingerprint(a))
      32
      iex> Image.Plug.Cache.fingerprint(a) == Image.Plug.Cache.fingerprint(b)
      false

  """
  @spec fingerprint(Pipeline.t()) :: binary()
  def fingerprint(%Pipeline{operations: operations, output: output}) do
    payload = [
      Enum.map(operations, &operation_fingerprint/1),
      "|",
      operation_fingerprint(output)
    ]

    :crypto.hash(:sha256, IO.iodata_to_binary(payload))
  end

  defp operation_fingerprint(%struct{} = operation) do
    fields =
      operation
      |> Map.from_struct()
      |> Enum.sort_by(fn {k, _} -> Atom.to_string(k) end)
      |> Enum.map(fn {k, v} -> [Atom.to_string(k), "=", inspect(v, @inspect_options)] end)
      |> Enum.intersperse(";")

    [inspect(struct), "{", fields, "}"]
  end

  @doc """
  Returns the versions of the code that renders a response: image_plug,
  `image`, `vix`, `image_vision` when it is present, and libvips.

  The ETag includes this string, so an upgrade of any of them gives every
  response a new ETag. The value is stored once when an
  `Image.Plug.Renderer` starts; before then it is computed on each call.

  ### Returns

  * A string such as `"image_plug=0.5.0;image=1.0.0;vix=0.44.1;image_vision=none;libvips=8.18.8"`.

  ### Example

      iex> Image.Plug.Cache.rendering_version() =~ ~r/\\Aimage_plug=/
      true

  """
  @spec rendering_version() :: String.t()
  def rendering_version do
    version = :persistent_term.get(@rendering_version_key, nil)

    if is_nil(version) do
      compute_rendering_version()
    else
      version
    end
  end

  @doc false
  # Called from `Image.Plug.Renderer.init/1`, which runs once at startup
  # whether the application or the host starts the renderer. Writes only
  # when nothing is stored, so a restarted renderer writes nothing.
  @spec store_rendering_version() :: :ok
  def store_rendering_version do
    if is_nil(:persistent_term.get(@rendering_version_key, nil)) do
      :persistent_term.put(@rendering_version_key, compute_rendering_version())
    end

    :ok
  end

  defp compute_rendering_version do
    applications =
      Enum.map(@rendering_applications, fn application ->
        [Atom.to_string(application), "=", application_version(application)]
      end)

    [
      "image_plug=",
      @image_plug_version,
      ";",
      Enum.intersperse(applications, ";"),
      ";libvips=",
      Vix.Vips.version()
    ]
    |> IO.iodata_to_binary()
  end

  # An application that is on the code path but not loaded (a host that
  # sets `runtime: false`) has no spec until it is loaded.
  defp application_version(application) do
    if is_nil(Application.spec(application, :vsn)) do
      _ = Application.load(application)
    end

    version = Application.spec(application, :vsn)

    if is_nil(version) do
      "none"
    else
      List.to_string(version)
    end
  end

  defp etag(meta, pipeline, chosen_format, version, layer_seeds) do
    digest =
      :crypto.hash(:sha256, [
        meta.etag_seed,
        "|",
        fingerprint(pipeline),
        "|",
        Atom.to_string(chosen_format),
        "|",
        version,
        Enum.map(layer_seeds, &["|", &1])
      ])

    Base.url_encode64(digest, padding: false)
  end

  defp quoted_etag(etag) do
    ~s("#{etag}")
  end

  defp cache_control(meta) do
    case Map.get(meta, :cache_control) do
      value when is_binary(value) and value != "" -> value
      _none -> default_cache_control(Map.get(meta, :immutable?))
    end
  end

  defp default_cache_control(true) do
    @immutable_cache_control
  end

  defp default_cache_control(_mutable) do
    @default_cache_control
  end

  defp vary(%Pipeline{vary: headers} = pipeline) do
    accept_vary(pipeline) ++ headers
  end

  # The `Accept` header chooses the format of an `:auto` output, and whether
  # an AVIF, JPEG XL or WebP output that has an `:unaccepted` fallback is
  # encoded.
  defp accept_vary(%Pipeline{output: %{type: :auto}}) do
    ["Accept"]
  end

  defp accept_vary(%Pipeline{output: %{type: type, unaccepted: unaccepted}})
       when type in [:avif, :jxl, :webp] and not is_nil(unaccepted) do
    ["Accept"]
  end

  defp accept_vary(%Pipeline{}) do
    []
  end
end
