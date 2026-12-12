defmodule Image.Plug.DerivativeCache do
  @moduledoc """
  Behaviour for a cache of encoded responses ("derivatives").

  Without a derivative cache every request that misses the HTTP caches
  in front of `Image.Plug` decodes the source and encodes the result
  again. With one, a rendered response is stored under its ETag and
  later requests for the same transform are answered from the store,
  without libvips.

  The cache is opt-in, per mount:

      plug Image.Plug,
        provider: {Image.Plug.Provider.Cloudflare, []},
        source_resolver: {Image.Plug.SourceResolver.File, root: "/var/lib/uploads"},
        derivative_cache:
          {Image.Plug.DerivativeCache.File, dir: "/var/cache/image_plug"}

  ### Keys

  The key is the response's ETag, computed by `Image.Plug.Cache` from
  the source's identity (for files: path, size and modification time),
  the normalised pipeline, the negotiated output format, the identity of
  each overlay a `Draw` layer names, and
  `Image.Plug.Cache.rendering_version/0` (the versions of image_plug,
  `image`, `vix`, `image_vision` and libvips). Two URLs that differ only
  in option order share an entry. A changed source or overlay, or an
  upgrade of any of those libraries, gets a new key, so a cache that
  outlives a deploy (a persistent volume, say) never serves renders from
  before it; the old entries are left for eviction. Keys contain only
  `A-Z`, `a-z`, `0-9`, `-` and `_`.

  ### What is stored

  Only complete, successful renders. A body cut short by a timeout or
  a disconnecting client, an error response, or a fallback image is
  never stored. Entries are written from the render task after the
  body has been sent, so a write never delays a response.

  ### Implementations

  `Image.Plug.DerivativeCache.File` stores entries on disk and evicts
  the least recently used ones to stay under a size limit. A host can
  supply its own module (an object store, a shared volume) that
  implements the callbacks below.

  """

  @typedoc "A cache key: a response ETag."
  @type key :: String.t()

  @typedoc "What is stored beside a body to rebuild its response."
  @type entry :: %{content_type: String.t(), headers: [{String.t(), String.t()}]}

  @typedoc "A cached body: a file to send, or the bytes themselves."
  @type body :: {:file, Path.t()} | {:bytes, iodata()}

  @doc """
  Looks up the response stored under `key`.

  Returns `{:ok, body, entry}` on a hit and `{:error, :not_found}` on
  a miss. Any other error is treated as a miss by `Image.Plug`.

  The file of a `{:file, path}` body must stay in place until the
  response has been sent: the web server opens it by name, after it has
  sent the headers. A cache that deletes files must therefore first stop
  returning them, and delete them some time later, as
  `Image.Plug.DerivativeCache.File` does.

  """
  @callback get(key(), options :: keyword()) ::
              {:ok, body(), entry()} | {:error, :not_found | term()}

  @doc """
  Stores a complete response body under `key`.

  Called from the render task after the response has been sent. A
  failure is logged by `Image.Plug` and does not affect any response.

  """
  @callback put(key(), body :: iodata(), entry(), options :: keyword()) ::
              :ok | {:error, term()}
end
