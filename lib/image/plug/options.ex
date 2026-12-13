defmodule Image.Plug.Options do
  @moduledoc """
  Validated, frozen configuration for `Image.Plug`.

  Built once at compile/boot time by `Image.Plug.init/1`. The
  request path then only reads struct fields.

  Construct with `new!/1`. Direct struct construction is discouraged —
  the validator enforces invariants such as "the provider module must
  export `parse/2`" that are not visible from the struct shape alone.

  """

  @type module_with_options :: {module(), keyword()}

  @typedoc """
  Signing configuration. `nil` disables signing entirely.

  When set, every request URL is verified against the configured
  `:keys` list (HMAC-SHA256). When `:required?` is `true`, an
  unsigned URL produces `:signature_required`. When `:required?` is
  `false`, unsigned URLs pass through but a signed URL with an
  invalid signature still 401s — defense in depth.

  """
  @type signing_options ::
          nil
          | %{
              required(:keys) => [String.t(), ...],
              optional(:required?) => boolean()
            }

  @type t :: %__MODULE__{
          provider: module(),
          provider_options: keyword(),
          source_resolver: module(),
          source_resolver_options: keyword(),
          variant_store: module(),
          variant_store_options: keyword(),
          on_error: Image.Plug.Pipeline.on_error(),
          max_pixels: pos_integer(),
          max_source_pixels: pos_integer(),
          request_timeout: pos_integer(),
          renderer: atom(),
          derivative_cache: module() | nil,
          derivative_cache_options: keyword(),
          telemetry_prefix: [atom(), ...],
          signing: signing_options()
        }

  @enforce_keys [:provider, :source_resolver]
  defstruct provider: nil,
            provider_options: [],
            source_resolver: nil,
            source_resolver_options: [],
            variant_store: Image.Plug.VariantStore.ETS,
            variant_store_options: [],
            on_error: :auto,
            max_pixels: 25_000_000,
            max_source_pixels: 250_000_000,
            request_timeout: 10_000,
            renderer: Image.Plug.Renderer,
            derivative_cache: nil,
            derivative_cache_options: [],
            telemetry_prefix: [:image_plug],
            signing: nil

  @doc """
  Validates a keyword list and returns an `Image.Plug.Options`
  struct.

  ### Arguments

  * `options` is a keyword list. The `:provider` and `:source_resolver`
    keys are required. Each must be a `{module, options}` tuple.

  ### Options

  * `:provider` (required) — `{module, options}` for an
    `Image.Plug.Provider` implementation.

  * `:source_resolver` (required) — `{module, options}` for an
    `Image.Plug.SourceResolver` implementation.

  * `:variant_store` — `{module, options}` for an
    `Image.Plug.VariantStore` implementation, the options given to it
    on each call. Defaults to `{Image.Plug.VariantStore.ETS, []}`.
    Variant persistence is configured on the store's process, not
    here; see `Image.Plug.VariantStore.ETS`.

  * `:on_error` — error policy atom or `{:status, code}` tuple.
    Defaults to `:auto`.

  * `:max_pixels` — the largest image, in pixels, that a transform may
    produce. A request whose resize, pad, border, rotation or overlay
    size would exceed it is refused with a 413 (`:output_too_large`)
    before libvips allocates the image. Transforms that keep or reduce
    the size are refused only when they have so many steps that the image
    would have to be computed into memory between them at a size over the
    limit (see `Image.Plug.Pipeline.Chain`). Defaults to `25_000_000`. Whatever the
    limit, an image with a side longer than its output format takes
    (see `Image.Plug.Pipeline.Encoder`) is refused in the same way.

  * `:max_source_pixels` — the largest source image, in pixels, that
    will be decoded, including overlay sources. A larger source is
    refused with a 413 (`:source_too_large`) after its header is read
    and before any pixels are decoded. Defaults to `250_000_000`,
    which admits every current phone camera and refuses decompression
    bombs.

  * `:request_timeout` — the budget for each request, in
    milliseconds, covering loading the source and any overlays, waiting
    for a render slot, rendering and streaming the body. A request still
    waiting for a slot when it runs out gets a 503 (`:overloaded`); a
    load or a render still running gets a 504 (`:request_timeout`); a body still streaming is cut short and
    the response aborted, as `Image.Plug.IncompleteResponseError`
    describes. See `Image.Plug.Renderer`. Defaults to `10_000`.

  * `:renderer` — the name of the `Image.Plug.Renderer` that runs this
    mount's renders. Defaults to `Image.Plug.Renderer`, which the
    `:image_plug` application starts.

  * `:derivative_cache` — `{module, options}` (or a bare module) for an
    `Image.Plug.DerivativeCache` that stores rendered responses under
    their ETag and answers repeat requests without libvips, such as
    `{Image.Plug.DerivativeCache.File, dir: "/var/cache/image_plug"}`.
    Defaults to `nil`, no cache.

  * `:telemetry_prefix` — list of atoms prepended to telemetry event
    names. Defaults to `[:image_plug]`.

  ### Returns

  * An `Image.Plug.Options` struct.

  ### Example

      iex> defmodule TestProv do
      ...>   @behaviour Image.Plug.Provider
      ...>   @impl true
      ...>   def parse(_conn, _options), do: {:error, Image.Plug.Error.new(:not_implemented, "test")}
      ...> end
      iex> defmodule TestRes do
      ...>   @behaviour Image.Plug.SourceResolver
      ...>   @impl true
      ...>   def load(_source, _options), do: {:error, Image.Plug.Error.new(:not_implemented, "test")}
      ...> end
      iex> options = Image.Plug.Options.new!(
      ...>   provider: {TestProv, []},
      ...>   source_resolver: {TestRes, []}
      ...> )
      iex> options.provider
      TestProv
      iex> options.on_error
      :auto

  """
  @spec new!(keyword()) :: t()
  def new!(options) when is_list(options) do
    {provider_mod, provider_opts} = take_module!(options, :provider)
    {resolver_mod, resolver_opts} = take_module!(options, :source_resolver)

    {store_mod, store_opts} =
      Keyword.get(options, :variant_store, {Image.Plug.VariantStore.ETS, []})
      |> normalise_module!(:variant_store)

    refute_store_persistence!(store_opts)

    {cache_mod, cache_opts} = derivative_cache!(Keyword.get(options, :derivative_cache))

    on_error = Keyword.get(options, :on_error, :auto)
    validate_on_error!(on_error)

    %__MODULE__{
      provider: provider_mod,
      provider_options: provider_opts,
      source_resolver: resolver_mod,
      source_resolver_options: resolver_opts,
      variant_store: store_mod,
      variant_store_options: store_opts,
      on_error: on_error,
      max_pixels: positive_integer!(options, :max_pixels, 25_000_000),
      max_source_pixels: positive_integer!(options, :max_source_pixels, 250_000_000),
      request_timeout: positive_integer!(options, :request_timeout, 10_000),
      renderer: renderer!(Keyword.get(options, :renderer, Image.Plug.Renderer)),
      derivative_cache: cache_mod,
      derivative_cache_options: cache_opts,
      telemetry_prefix: Keyword.get(options, :telemetry_prefix, [:image_plug]),
      signing: validate_signing!(Keyword.get(options, :signing))
    }
  end

  defp positive_integer!(options, key, default) do
    case Keyword.get(options, key, default) do
      limit when is_integer(limit) and limit > 0 ->
        limit

      other ->
        raise ArgumentError,
              "Image.Plug: #{inspect(key)} must be a positive integer, got: #{inspect(other)}"
    end
  end

  defp derivative_cache!(nil) do
    {nil, []}
  end

  defp derivative_cache!(value) do
    {module, cache_options} = normalise_module!(value, :derivative_cache)

    if Code.ensure_loaded?(module) and function_exported?(module, :get, 2) and
         function_exported?(module, :put, 4) do
      {module, cache_options}
    else
      raise ArgumentError,
            "Image.Plug: :derivative_cache #{inspect(module)} must implement Image.Plug.DerivativeCache"
    end
  end

  defp renderer!(renderer) when is_atom(renderer) and not is_nil(renderer) do
    renderer
  end

  defp renderer!(other) do
    raise ArgumentError,
          "Image.Plug: :renderer must be a renderer name (an atom), got: #{inspect(other)}"
  end

  # These options are given to the store on each call; persistence
  # belongs to the process that owns the table, so it would be ignored.
  defp refute_store_persistence!(store_options) do
    if Keyword.has_key?(store_options, :persistence) do
      raise ArgumentError,
            "Image.Plug: :persistence is not a :variant_store option; configure it with " <>
              "`config :image_plug, :variant_persistence, {module, options}`, or give it to " <>
              "`Image.Plug.VariantStore.ETS.child_spec/1` when you start the store yourself"
    end

    :ok
  end

  defp validate_signing!(nil) do
    nil
  end

  defp validate_signing!(%{keys: [_ | _] = keys} = signing) when is_list(keys) do
    if Enum.all?(keys, &is_binary/1) do
      Map.put_new(signing, :required?, false)
    else
      raise ArgumentError,
            "Image.Plug: :signing :keys must all be binaries, got: #{inspect(keys)}"
    end
  end

  defp validate_signing!(other) do
    raise ArgumentError,
          "Image.Plug: :signing must be nil or %{keys: [\"...\"], required?: bool}, got: #{inspect(other)}"
  end

  defp take_module!(options, key) do
    case Keyword.fetch(options, key) do
      {:ok, value} -> normalise_module!(value, key)
      :error -> raise ArgumentError, "Image.Plug: required option #{inspect(key)} is missing"
    end
  end

  defp normalise_module!({module, opts}, _key) when is_atom(module) and is_list(opts) do
    {module, opts}
  end

  defp normalise_module!(module, _key) when is_atom(module) do
    {module, []}
  end

  defp normalise_module!(other, key) do
    raise ArgumentError,
          "Image.Plug: option #{inspect(key)} must be a module or " <>
            "a {module, keyword} tuple, got: #{inspect(other)}"
  end

  defp validate_on_error!(value) do
    case value do
      v when v in [:auto, :render_error_image, :fallback_to_source, :status_text, :raise] ->
        :ok

      {:status, code} when is_integer(code) and code in 100..599 ->
        :ok

      other ->
        raise ArgumentError,
              "Image.Plug: :on_error must be :auto, :render_error_image, " <>
                ":fallback_to_source, :status_text, :raise, or {:status, code}, got: #{inspect(other)}"
    end
  end
end
