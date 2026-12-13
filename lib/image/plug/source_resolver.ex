defmodule Image.Plug.SourceResolver do
  @moduledoc """
  Behaviour for source resolvers.

  A resolver turns a `t:Image.Plug.Source.t/0` into an open
  `Vix.Vips.Image` plus a small bag of metadata used for HTTP cache
  headers (`content_type`, `etag_seed`, optionally `last_modified` and
  `byte_size`).

  A resolver typically handles one `Image.Plug.Source` kind. The
  default `Image.Plug.SourceResolver.Composite` dispatches by kind to
  a configured set of per-kind resolvers.

  `c:load/2` is required. `c:etag_seed/2` is optional: it identifies a
  source without loading it, which `Image.Plug` uses for the overlays a
  `Draw` layer names. Implement it when `c:load/2` is slow; without it,
  `etag_seed/3` loads the overlay to identify it.

  `Image.Plug` adds `pages: :all` to the options of `c:load/2` when the
  response may be an animation (GIF or WebP output from an animated
  source), and `pages: 1` otherwise. A resolver that opens with
  `Image.open/2` passes it on; one that ignores it serves the first frame
  of an animation.

  For a still whose pipeline starts by scaling the whole image down,
  `Image.Plug` also adds `shrink:`, a function of the header image (see
  `Image.Plug.Pipeline.ShrinkOnLoad`). A resolver that opens with
  `Image.open/2` or the Req stream functions passes it on, and the image
  is opened at a fraction of its size; one that ignores it opens the
  whole image, which serves the same response more slowly.

  `Image.Plug` calls a resolver in a task of its own, under
  `Image.Plug.Renderer.load/2`, and kills the task when the request's
  `:request_timeout` runs out. A resolver that raises gives a 500
  (`:internal`) with the stack in the log.

  """

  alias Image.Plug.{Error, Source}

  @typedoc """
  Metadata about the resolved source. The plug uses these values to
  build cache headers and to fingerprint the response for ETag
  computation.

  * `:content_type` — the MIME type of the source bytes.

  * `:etag_seed` — any stable per-source binary that changes when the
    source's bytes do. `Image.Plug.Cache` hashes this together with the
    pipeline fingerprint and the rendering version to compute the
    response ETag.

  * `:last_modified` — optional `DateTime` to emit as `Last-Modified`.

  * `:byte_size` — optional integer; informational.

  * `:cache_control` — optional `Cache-Control` directive to forward
    on the response.

  * `:immutable?` — `true` when the source's bytes never change under
    the same reference (a content-addressed path, say). Without a
    `:cache_control` of its own the response then carries
    `public, max-age=31536000, immutable`.

  * `:source_size` — `{width, height}` of the source before it was opened
    shrunk. `Image.Plug` sets it from the `shrink:` function; a resolver
    leaves it out.

  """
  @type meta :: %{
          required(:content_type) => String.t(),
          required(:etag_seed) => binary(),
          optional(:last_modified) => DateTime.t(),
          optional(:byte_size) => non_neg_integer(),
          optional(:cache_control) => String.t(),
          optional(:immutable?) => boolean(),
          optional(:source_size) => {pos_integer(), pos_integer()}
        }

  @doc """
  Loads the source bytes referenced by `source` and opens them as a
  `Vix.Vips.Image`.

  Returns the open image plus a `t:meta/0` map.

  """
  @callback load(Source.t(), options :: keyword()) ::
              {:ok, Vix.Vips.Image.t(), meta()} | {:error, Error.t()}

  @doc """
  Returns the `etag_seed` that `c:load/2` would put in its meta for
  `source`, without decoding the image.

  `Image.Plug` calls this for each overlay a `Draw` layer names, so the
  response ETag covers every overlay's identity, and the overlays
  themselves are loaded only for a request that renders. It must apply the same checks
  as `c:load/2` and return the same seed. Optional: for a resolver that
  does not implement it, `etag_seed/3` calls `c:load/2` instead.

  """
  @callback etag_seed(Source.t(), options :: keyword()) ::
              {:ok, binary()} | {:error, Error.t()}

  @optional_callbacks etag_seed: 2

  @doc """
  Returns a source's `etag_seed` from a resolver.

  ### Arguments

  * `resolver` is a module implementing this behaviour.

  * `source` is the `t:Image.Plug.Source.t/0` to identify.

  * `options` is the resolver's keyword list of options.

  ### Options

  * The resolver's own options, passed to it unchanged; see the
    resolver's documentation.

  ### Returns

  * `{:ok, etag_seed}` from `c:etag_seed/2` when `resolver` implements
    it, and otherwise from the meta `c:load/2` returns, or

  * `{:error, %Image.Plug.Error{}}` when the source cannot be resolved.

  ### Example

      iex> {:ok, source} = Image.Plug.Source.url("https://example.com/a.png")
      iex> {:ok, seed} =
      ...>   Image.Plug.SourceResolver.etag_seed(Image.Plug.SourceResolver.HTTP, source,
      ...>     allowed_hosts: ["example.com"]
      ...>   )
      iex> seed == :crypto.hash(:sha256, "https://example.com/a.png")
      true

  """
  @spec etag_seed(module(), Source.t(), keyword()) :: {:ok, binary()} | {:error, Error.t()}
  def etag_seed(resolver, %Source{} = source, options) do
    if Code.ensure_loaded?(resolver) and function_exported?(resolver, :etag_seed, 2) do
      resolver.etag_seed(source, options)
    else
      etag_seed_from_load(resolver, source, options)
    end
  end

  defp etag_seed_from_load(resolver, source, options) do
    with {:ok, _image, meta} <- resolver.load(source, options) do
      {:ok, meta.etag_seed}
    end
  end
end
