# Image sources

This guide describes how `image_plug` resolves a source reference (the path / URL / hosted-asset-id parsed out of an incoming request) into bytes that libvips can decode. It covers the default file resolver, the bundled HTTP resolver, the `Composite` dispatcher that lets one mount serve all three kinds, and how to write your own — with a worked S3 example.

## The model

A request reaching `image_plug` carries an opaque source reference. The provider URL parser turns that reference into a [`%Image.Plug.Source{}`](`Image.Plug.Source`) struct with one of three `kind`s:

* `:path` — an absolute path string like `"/cat.jpg"`. Comes from URLs like `/cdn-cgi/image/width=600/cat.jpg`.

* `:url` — an absolute `http(s)://` URL. Comes from URLs like `/cdn-cgi/image/width=600/https%3A%2F%2Fexample.com%2Fcat.jpg`.

* `:hosted` — a `{account_hash, image_id}` tuple. Comes from URLs like `/<account>/<image-id>/<variant>` (the Cloudflare hosted form).

A `Image.Plug.SourceResolver` consumes one such struct and returns either an open `Vix.Vips.Image` plus a small bag of HTTP-cache metadata, or an `Image.Plug.Error`. Sources never carry image bytes themselves; they are pure references the resolver knows how to look up.

The resolver is configured per-mount via the `:source_resolver` option on `Image.Plug`:

```elixir
forward "/img", Image.Plug,
  provider: {Image.Plug.Provider.Cloudflare, []},
  source_resolver: {Image.Plug.SourceResolver.File, root: "/var/lib/uploads"}
```

The shape is `{ResolverModule, options}` — a module implementing the [`Image.Plug.SourceResolver`](`Image.Plug.SourceResolver`) behaviour and a keyword list passed to its `load/2`.

## The default: serving files from disk

The most common configuration is `Image.Plug.SourceResolver.File`. It maps `:path` sources to files under a configured root directory:

```elixir
forward "/img", Image.Plug,
  provider: {Image.Plug.Provider.Cloudflare, []},
  source_resolver:
    {Image.Plug.SourceResolver.File, root: "/var/lib/image-uploads"}
```

A request to `/img/cdn-cgi/image/width=600/cat.jpg` reads `/var/lib/image-uploads/cat.jpg`, opens it via `Image.open/2`, and streams the transformed result.

### Configuration

* `:root` (required) — absolute path to the directory under which source files live.

* `:allowed_paths` — the paths under the root that may be served: a list of globs or regexes matched against the path relative to the root, or `:any` (the default). In a glob, `*` matches within one path segment, `**` across segments and `?` one character. A path that matches no pattern is refused with `:source_not_allowed` (403) before the file is touched.

* `:allowed_formats` — the source formats that will be decoded: a list of `Image.Plug.SourceFormat` format atoms, or `:any`. The default is JPEG, PNG, WebP, AVIF, HEIF and GIF. The format is identified from the file's bytes, not its extension, so an SVG or PDF named `photo.jpg` is still refused, with `:unsupported_source_format` (415). Overlay sources (`draw=` and the equivalents) go through the same check, so add `:svg` here if you composite SVG watermarks.

* `:fail_on` — how damaged a source may be before it is refused with a 415, as for `Image.open/2`. The default, `:truncated`, refuses a JPEG, PNG or GIF that is cut short. With `:none` it is served with the missing part blank.

### Serving only part of the root

When the root holds files that must never be served, such as visitor form uploads beside the public media, list what may be served. With uploads laid out as `<site>/media/...` and `<site>/forms/...`:

```elixir
source_resolver:
  {Image.Plug.SourceResolver.File,
   root: "/var/lib/uploads",
   allowed_paths: ["*/media/**"]}
```

`/site/media/a.jpg` and `/site/media/2026/b.jpg` are served; `/site/forms/cv.pdf` is refused with a 403 whether or not it exists.

### Path traversal and symlinks

`Image.Plug.Source.path/1` rejects `..` segments before the source reaches the resolver, and the resolver checks that the expanded path is inside the root. It then resolves every symlink in the path and refuses one whose real location is outside the real root, and it opens the resolved file. `:allowed_paths` is matched against the resolved location, so a symlink cannot lead from an allowed directory into a disallowed one.

### Choosing the right `:root`

Three patterns are common:

* **Pin to an absolute path.** Recommended for production. Set `root: "/var/lib/uploads"` or `root: System.fetch_env!("UPLOAD_DIR")`. The path lives outside your release tree, survives redeploys, and is straightforward to mount as a Docker volume.

* **`Path.expand("priv/static/uploads")` at boot.** Convenient in development; uploads land in `priv/static/` so `Plug.Static` can also serve them as the original. Fragile in releases — `priv/static/` lives inside the BEAM tree, and depending on how the path is captured (`Application.app_dir(:my_app, ...)` vs. compile-time `__DIR__`) you can get a resolver pointed at a path that doesn't exist at runtime.

* **Read it from `config/runtime.exs`.** The most flexible. A router's `forward` and an endpoint's `plug` evaluate their options at compile time, so a `System.fetch_env!/1` call written there runs too early; pass `otp_app:` instead and `Image.Plug` reads its configuration from the application environment on each request — see "Configuring the directory at runtime" below.

### Configuring the directory at runtime

When the upload directory comes from an environment variable read in `config/runtime.exs`, pass `otp_app:` and put the options that vary there. Options given inline beside `otp_app:` are defaults that the application environment overrides key by key:

```elixir
# router.ex
forward "/img", Image.Plug,
  otp_app: :my_app,
  provider: {Image.Plug.Provider.Cloudflare, []}

# config/runtime.exs
config :my_app, Image.Plug,
  source_resolver: {Image.Plug.SourceResolver.File, root: System.fetch_env!("UPLOAD_DIR")}
```

The configuration is read and validated on each request, so a change to it applies from the next one. Pass `key:` to read a key other than `Image.Plug`, for instance to run two mounts with different configuration.

## Streaming HTTP sources

`Image.Plug.SourceResolver.HTTP` resolves `:url` sources by streaming bytes from `http(s)://` URLs into libvips chunk-by-chunk:

```elixir
forward "/img", Image.Plug,
  provider: {Image.Plug.Provider.Cloudflare, []},
  source_resolver:
    {Image.Plug.SourceResolver.HTTP, allowed_hosts: ["assets.example.com", "cdn.example.com"]}
```

A request to `/img/cdn-cgi/image/width=600/https%3A%2F%2Fassets.example.com%2Fcat.jpg` issues a streaming GET against the inner URL, hands the response body to `Vix.Vips.Image.new_from_enum/1`, and pipes the encoded output back to the client without ever materialising the full body in BEAM memory.

### Configuration

* `:allowed_hosts` (required) — a list of hostname strings the resolver will fetch from. Hosts not on the list are rejected with `:invalid_option`, and so is a redirect to one, before any request is made to it: list every host an allowed host redirects to. Pass `:any` to disable the allow-list (only sensible when this resolver sits behind a host-supplied auth/auditing layer).

* `:allowed_formats` — as for the file resolver: the source formats that will be decoded, defaulting to JPEG, PNG, WebP, AVIF, HEIF and GIF. The body streams straight into libvips, so the format is checked against the loader libvips picked, after the header is read and before any pixels are decoded.

* `:timeout` — milliseconds to wait for a connection, for the response, and for each chunk of the body. Defaults to `5_000`. An upstream that takes longer, or that answers with an error, is a 502 (`:source_fetch_error`) without another try. The plug's `:request_timeout` bounds the whole load.

* `:fail_on` — as for the file resolver.

The HTTP resolver depends on `:req` (a transitive dep of `image`); add it to your application's deps if it is not already present.

## Serving multiple kinds from one mount: `Composite`

Most production deployments want one URL prefix that handles both file paths and remote URLs (and possibly hosted asset ids). `Image.Plug.SourceResolver.Composite` dispatches by source kind to a configured set of per-kind resolvers:

```elixir
forward "/img", Image.Plug,
  provider: {Image.Plug.Provider.Cloudflare, []},
  source_resolver:
    {Image.Plug.SourceResolver.Composite,
     file:   [root: "/var/lib/uploads"],
     http:   [allowed_hosts: ["assets.example.com"]],
     hosted: {MyApp.AssetResolver, table: :my_assets}}
```

* `:file` — keyword list passed to `Image.Plug.SourceResolver.File`.

* `:http` — keyword list passed to `Image.Plug.SourceResolver.HTTP`.

* `:hosted` — `{module, options}` tuple for the host's hosted-asset resolver (see "Custom resolvers" below).

A kind not configured returns `:invalid_option` at request time, so you can omit any kind you don't intend to serve.

## Custom resolvers

The `Image.Plug.SourceResolver` behaviour has one required callback and one optional one:

```elixir
@callback load(Source.t(), options :: keyword()) ::
            {:ok, Vix.Vips.Image.t(), meta()} | {:error, Image.Plug.Error.t()}

@callback etag_seed(Source.t(), options :: keyword()) ::
            {:ok, binary()} | {:error, Image.Plug.Error.t()}
```

`etag_seed/2` returns the `:etag_seed` that `load/2` would put in its meta, without loading the image. `Image.Plug` calls it for each overlay a `draw` names, so the response ETag covers the overlay's identity, and the overlay itself is loaded only for a request that renders. A resolver without it is asked to `load/2` each overlay to identify it, on every request, so implement it when `load/2` is slow (a network fetch, say).

Both run in a task, not in the connection process, and the task is killed when the request's `:request_timeout` runs out. A resolver that raises gives a 500 (`:internal`), with the stack in the log.

`meta()` is a small map used by the `Image.Plug.Cache` layer to build response cache headers (`ETag`, `Last-Modified`, `Cache-Control`, `Content-Type`) and to fingerprint responses. The minimum required fields are:

* `:content_type` — MIME type of the source bytes.

* `:etag_seed` — any stable per-source binary that changes when the source's bytes do; `Image.Plug.Cache` hashes this with the pipeline fingerprint to compute the response ETag.

Optional fields: `:last_modified`, `:byte_size`, `:cache_control`, `:immutable?`.

A skeleton resolver:

```elixir
defmodule MyApp.AssetResolver do
  @behaviour Image.Plug.SourceResolver

  alias Image.Plug.{Error, Source}

  @impl Image.Plug.SourceResolver
  def load(%Source{kind: :hosted, ref: {account, image_id}}, options) do
    with {:ok, bytes, meta} <- fetch(account, image_id, options),
         {:ok, image} <- decode(bytes) do
      {:ok, image,
       %{
         content_type: meta.content_type,
         etag_seed: meta.etag_seed,
         last_modified: meta.last_modified,
         byte_size: meta.byte_size
       }}
    end
  end

  def load(%Source{kind: kind}, _options) do
    {:error, Error.new(:invalid_option, "unsupported source kind", details: %{kind: kind})}
  end

  # The `:assets` option, a map of `{account, image_id}` to
  # `{bytes, meta}`, stands in for your own store. Every step returns an
  # `Image.Plug.Error`, so the `with` above passes a failure straight back.
  defp fetch(account, image_id, options) do
    assets = Keyword.get(options, :assets, %{})

    case Map.fetch(assets, {account, image_id}) do
      {:ok, {bytes, meta}} ->
        {:ok, bytes, meta}

      :error ->
        {:error,
         Error.new(:source_not_found, "asset not found",
           details: %{account: account, image_id: image_id}
         )}
    end
  end

  defp decode(bytes) do
    case Image.from_binary(bytes) do
      {:ok, _image} = success ->
        success

      {:error, reason} ->
        {:error,
         Error.new(:unsupported_source_format, "asset could not be decoded",
           details: %{reason: reason}
         )}
    end
  end
end
```

The behaviour does not require a one-resolver-per-kind layout. Composite is a convenience that dispatches by kind, but a custom resolver is free to handle multiple kinds itself, or only one.

## Worked example: an S3 source resolver

A common deployment is uploads stored in S3, pulled on demand for transformation. The minimum viable implementation uses `Req` with `:aws_sigv4` to sign GETs against a bucket:

```elixir
defmodule MyApp.S3Resolver do
  @moduledoc """
  Source resolver that streams images from an S3 bucket.

  Maps `Image.Plug.Source{kind: :path}` onto
  `s3://<bucket>/<region-aware-key>` and streams the signed GET into
  libvips chunk-by-chunk via `Image.from_req_stream_with_response/2`.

  ### Configuration

  * `:bucket` — required; the S3 bucket name.

  * `:region` — required; the bucket's AWS region (e.g. `\"us-east-1\"`).

  * `:credentials` — required; a 0-arity function that returns
    `%{access_key_id: ..., secret_access_key: ..., token: ...}`. The
    indirection lets you plug in `ExAws.Config.new/1` or a refreshing
    IAM role provider without forcing a hard dep here.

  * `:key_prefix` — optional; prepended to the source path before
    looking up the object. Defaults to `\"\"`.

  * `:timeout` — milliseconds between chunks. Defaults to `5_000`.
  """

  @behaviour Image.Plug.SourceResolver

  alias Image.Plug.{Error, Source}

  @impl Image.Plug.SourceResolver
  def load(%Source{kind: :path, ref: "/" <> path}, options) do
    bucket = Keyword.fetch!(options, :bucket)
    region = Keyword.fetch!(options, :region)
    creds_fun = Keyword.fetch!(options, :credentials)
    prefix = Keyword.get(options, :key_prefix, "")
    timeout = Keyword.get(options, :timeout, 5_000)

    key = Path.join(prefix, path)
    url = "https://#{bucket}.s3.#{region}.amazonaws.com/#{URI.encode(key)}"
    creds = creds_fun.()

    aws_sigv4 = [
      access_key_id: creds.access_key_id,
      secret_access_key: creds.secret_access_key,
      token: Map.get(creds, :token),
      service: "s3",
      region: region
    ]

    request = Req.new(url: url, aws_sigv4: aws_sigv4)

    case Image.from_req_stream_with_response(request, timeout: timeout) do
      {:ok, image, response} ->
        {:ok, image,
         %{
           content_type: content_type_for(key),
           etag_seed: "s3:#{bucket}/#{key}:#{Req.Response.get_header(response, "etag")}"
         }}

      {:error, %Image.Error{reason: :http_error, value: 404}} ->
        {:error, Error.new(:source_not_found, "S3 object not found",
          details: %{bucket: bucket, key: key})}

      {:error, reason} ->
        {:error, Error.new(:source_not_found, "S3 fetch failed",
          details: %{bucket: bucket, key: key, reason: reason})}
    end
  end

  def load(%Source{kind: kind}, _options) do
    {:error, Error.new(:invalid_option, "S3Resolver only handles :path sources",
      details: %{kind: kind})}
  end

  defp content_type_for(key) do
    case Path.extname(key) do
      ".jpg"  -> "image/jpeg"
      ".jpeg" -> "image/jpeg"
      ".png"  -> "image/png"
      ".gif"  -> "image/gif"
      ".webp" -> "image/webp"
      ".avif" -> "image/avif"
      _       -> "application/octet-stream"
    end
  end
end
```

Wire it in:

```elixir
forward "/img", Image.Plug,
  provider: {Image.Plug.Provider.Cloudflare, []},
  source_resolver:
    {MyApp.S3Resolver,
     bucket: "my-app-uploads",
     region: "us-east-1",
     credentials: &MyApp.S3Credentials.fetch/0,
     key_prefix: "originals/"}
```

The credentials are a named function, so the router can compile them into its options. With ExAws it reads the resolved configuration:

```elixir
defmodule MyApp.S3Credentials do
  def fetch do
    config = ExAws.Config.new(:s3)

    %{
      access_key_id: config.access_key_id,
      secret_access_key: config.secret_access_key,
      token: config[:security_token]
    }
  end
end
```

A request to `/img/cdn-cgi/image/width=600/cat.jpg` now signs and streams `s3://my-app-uploads/originals/cat.jpg` through libvips and returns a JPEG at most 600 pixels wide (Cloudflare's default fit never enlarges) without ever buffering the source object in memory.

### A few production notes

* **`etag_seed`.** The example above derives the ETag seed from the bucket, the key and the object's S3 ETag, which `Image.from_req_stream_with_response/2` returns with the image from the same GET. An object replaced in place therefore gets a new ETag. Implement `c:Image.Plug.SourceResolver.etag_seed/2` with a `HEAD` request too if the resolver serves `draw` overlays.

* **`last_modified`.** The same response carries the upstream `Last-Modified` header, from which you can populate `:last_modified`. The skeleton above skips it for simplicity.

* **Caching the credentials provider.** `&ExAws.Config.new/0` resolves on every request — cheap for static credentials but expensive for IAM-role refresh. Wrap with a cached provider in production.

* **S3 vs the CDN edge.** This pattern has `image_plug` doing the transform, with S3 just providing the bytes. If you want S3 to *serve* the transformed image too (rather than `image_plug` re-transforming on every request), put a CDN like CloudFront in front of `image_plug` — the response ETag and `Cache-Control` headers will keep transformed bytes at the edge. See the caching section in the README.

## Related

* `Image.Plug.SourceResolver` — the behaviour.

* `Image.Plug.SourceResolver.File` — file-on-disk resolver.

* `Image.Plug.SourceResolver.HTTP` — streaming-HTTP resolver.

* `Image.Plug.SourceResolver.Composite` — by-kind dispatcher.

* `Image.Plug.Source` — the source-reference struct providers produce.

* `Image.Plug.Cache` — how `:etag_seed`, the pipeline fingerprint and the rendering version combine to produce the response ETag.
