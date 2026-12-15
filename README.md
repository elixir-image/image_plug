# Image.Plug

A pluggable Plug-based image server for Elixir. Maps URLs to a canonical image-processing pipeline executed via the [`image`](https://hex.pm/packages/image) library, with named, stored variants. Ships URL providers for Cloudflare Images, imgix, Cloudinary, ImageKit and the IIIF Image API 3.0.

## Features

* **Pluggable URL grammars** — swap your image CDN's URL syntax (Cloudflare Images, Cloudinary, imgix, ImageKit, IIIF Image API 3.0) without changing the source resolver, the variant store, or the rest of your application. The same canonical pipeline drives every transform.

* **Plug-based** — mounts under any prefix from a `Plug.Router` or a Phoenix endpoint.

* **Streaming** — `image` decodes the source progressively (`Image.open/2` for files; `Image.from_req_stream_with_response/2` for HTTP) and the encoder pipes its output through `Plug.Conn.send_chunked/2` + `Plug.Conn.chunk/2` so libvips never materialises the full encoded body in BEAM memory. TIFF and HEIF, whose encoders need to seek, are the exception: they are encoded into memory and sent as one chunk.

* **Cloudflare-compatible** — recognises both `/cdn-cgi/image/<options>/<source>` and `imagedelivery.net/<account>/<image-id>/<variant-or-options>` URL forms; supports the documented option set including `width`, `height`, `fit`, `gravity` (named, compass, and `XxY`), `dpr`, `quality`, `format` (incl. `auto` content-negotiation and `json` metadata), `metadata`, `anim`, `compression`, `background`, `blur`, `sharpen`, `brightness`, `contrast`, `gamma`, `saturation`, `rotate`, `flip`, `trim`, `border`, `segment`, `onerror`, and a `draw=` URL grammar for overlays. Animated GIF and WebP sources stay animated, on every provider.

* **Variants** — named, stored pipelines that the Cloudflare provider's hosted URL form references by name. Includes an HTTP admin plug for variant CRUD.

* **Cache-aware** — strong ETag derived from the source's `etag_seed`, the normalised pipeline's fingerprint, any overlays' `etag_seed`s and the versions of the rendering libraries; `If-None-Match` returns 304 without re-encoding; sensible `Cache-Control` defaults; `Vary: Accept` for `format=auto`.

* **Soft AVIF and JPEG XL fallback** — if libvips lacks AVIF or JPEG XL write support, requests for either encode as WebP and the response is tagged with `x-image-plug-format-fallback: avif->webp` or `jxl->webp`. Detected once at boot.

* **Friendly error policy** — defaults to a placeholder PNG in dev (so broken URLs render visibly in the browser) and in prod to the source re-encoded in its own format (so a transform bug doesn't break the page).

* **Responsive markup companion** — for Phoenix LiveView apps, [`image_components`](https://hex.pm/packages/image_components) provides `<.image>` and `<.picture>` components that write `<img srcset sizes>` and `<picture>` markup in the same URL grammars `image_plug` parses: `image_plug` serves the bytes, `image_components` writes the markup that asks for them.

## Supported Elixir and OTP versions

`image_plug` supports **Elixir 1.17** and later on **OTP 26** and later, and is tested on every Elixir release from 1.17 to 1.20 with each OTP release it supports.

On OTP 26, also add the [json_polyfill](https://hex.pm/packages/json_polyfill) package, `{:json_polyfill, "~> 0.2 or ~> 1.0"}`: it provides the OTP 27 `:json` module. OTP 27 and later need no extra dependency.

## Installation

Add `:image_plug` to your dependencies:

```elixir
def deps do
  [
    {:image_plug, "~> 0.5"},
    {:req, "~> 0.7"}  # optional, for the HTTP source resolver
  ]
end
```

The `:image` library is a transitive dependency. By default it downloads a precompiled `libvips`; see the [`image` notes on installing libvips](https://hexdocs.pm/image/readme.html#installing-libvips) to use a system `libvips` instead.

## Quick start

Mount the request plug under your image path and configure a source resolver:

```elixir
defmodule MyAppWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :my_app

  plug Image.Plug,
    provider: {Image.Plug.Provider.Cloudflare,
               mount: "/img",
               hosted_account_hash: "abc123"},
    source_resolver: {Image.Plug.SourceResolver.Composite,
                      file: [root: Path.expand("priv/static/uploads")],
                      http: [allowed_hosts: ["assets.example.com"]]}

  plug MyAppWeb.Router
end
```

Then a request to `https://example.com/img/cdn-cgi/image/width=600,fit=cover,format=auto/photos/sunset.jpg` resolves the source, runs the pipeline, content-negotiates the format (AVIF or WebP when the `Accept` header names it, otherwise the source's own format), and streams the result.

`Image.Plug` claims only image URLs under the provider's `:mount`; for Cloudflare that means URLs carrying its `cdn-cgi/image` marker or hosted account hash below the mount, here `/img/cdn-cgi/image/...`. **Every other request passes through untouched** to the rest of the endpoint pipeline, so it is safe to place `plug Image.Plug` ahead of `plug MyAppWeb.Router` — your normal routes are unaffected. Give the provider a `:mount` prefix so it only intercepts image URLs. See the [usage guide](https://hexdocs.pm/image_plug/usage.html#mounting-in-phoenix) for the full routing rules.

## Variants

Variants are reusable named pipelines. The Cloudflare provider's hosted URL form `/<account>/<image-id>/<variant-name>`, recognised when the provider is given `:hosted_account_hash`, resolves the variant against the configured `Image.Plug.VariantStore`. The other providers' grammars have no variant syntax: Cloudinary `t_<name>` and ImageKit `n-<name>` are refused as unsupported.

With `Image.Plug.SourceResolver.File` (directly or through `Composite`), the image id is a path under the resolver's root and may contain `/`; the last segment is always the variant or an options string. The account hash is just a URL prefix, so an application that already serves uploads at `/uploads/<site>/media/...` can use it as is:

```elixir
plug Image.Plug,
  provider: {Image.Plug.Provider.Cloudflare, hosted_account_hash: "uploads"},
  source_resolver:
    {Image.Plug.SourceResolver.File,
     root: "/var/lib/my_app/uploads", allowed_paths: ["*/media/**"]}
```

`/uploads/acme/media/2026/photo.jpg/thumbnail` reads `acme/media/2026/photo.jpg` under the root and applies the `thumbnail` variant; `/uploads/acme/media/2026/photo.jpg/width=400` applies inline options instead. A URL with no variant segment uses the implicit `public` variant only when the image id is a single segment.

Define variants at boot:

```elixir
# config/config.exs
config :image_plug,
  variants: [
    {"thumbnail", "width=200,height=200,fit=cover,format=webp"},
    {"hero",      "width=1600,format=auto,quality=82"}
  ]
```

…or programmatically:

```elixir
Image.Plug.put_variant("thumbnail", "width=200,height=200,fit=cover,format=webp")
{:ok, variant} = Image.Plug.get_variant("thumbnail")
:ok = Image.Plug.delete_variant("thumbnail")
```

The implicit `"public"` variant is always seeded and resolves to the empty pipeline (Cloudflare's "no transforms" default). It needs a signature when signing is required.

## HTTP admin API

Mount `Image.Plug.Admin` under whatever path you protect with auth:

```elixir
forward "/admin/variants",
  to: Image.Plug.Admin,
  init_opts: [provider: Image.Plug.Provider.Cloudflare]
```

Routes mirror Cloudflare's variant API:

| Method   | Path     | Action |
|---|---|---|
| `GET`    | `/`      | List all variants. |
| `GET`    | `/:name` | Fetch one variant. |
| `POST`   | `/`      | Create a variant. 409 on name conflict. |
| `PUT`    | `/:name` | Upsert. |
| `PATCH`  | `/:name` | Partial update. |
| `DELETE` | `/:name` | Delete. |

Bodies use the canonical JSON shape `{"name": ..., "options": ..., "metadata": {...}, "never_require_signed_urls": false}`. The plug does **not** authenticate requests — wrap it in your host's auth pipeline.

## Configuration reference

`Image.Plug.init/1` accepts:

| Option | Default | Meaning |
|---|---|---|
| `:provider` | _required_ | `{module, opts}` for an `Image.Plug.Provider`. |
| `:source_resolver` | _required_ | `{module, opts}` for an `Image.Plug.SourceResolver`. |
| `:variant_store` | `{Image.Plug.VariantStore.ETS, []}` | `{module, opts}`. |
| `:on_error` | `:auto` | `:auto` \| `:render_error_image` \| `:fallback_to_source` \| `:status_text` \| `:raise` \| `{:status, code}`. See "Error policy" below. |
| `:max_pixels` | `25_000_000` | Largest image a resize, pad, border, rotation or overlay may produce; larger requests get a 413. |
| `:max_source_pixels` | `250_000_000` | Largest source image that will be decoded; larger sources get a 413. |
| `:request_timeout` | `10_000` | Budget in ms for loading the source, waiting for a render slot, rendering and streaming; 503 if still waiting for a slot, 504 if still loading or rendering. A response still streaming is aborted, so a client or cache sees it as failed, not as a complete image. |
| `:renderer` | `Image.Plug.Renderer` | The `Image.Plug.Renderer` that runs this mount's renders. |
| `:derivative_cache` | `nil` | `{module, opts}` for an `Image.Plug.DerivativeCache` that answers repeat requests without libvips. |
| `:telemetry_prefix` | `[:image_plug]` | Atom list prepended to telemetry event names. |
| `:signing` | `nil` | `%{keys: [...], required?: boolean}` to verify `?sig=` signed URLs. The imgix, Cloudinary and ImageKit providers take their own `:signing`; see the [usage guide](https://hexdocs.pm/image_plug/usage.html#signed-urls). |

The provider's own options (passed in the `{module, opts}` tuple) include the mount path. Set `mount:` to the path prefix `Image.Plug` should serve — for example `{Image.Plug.Provider.Cloudflare, mount: "/img"}`. When mounted in a Phoenix endpoint ahead of your router, requests outside that prefix pass through to the router untouched; see [Mounting in Phoenix](https://hexdocs.pm/image_plug/usage.html#mounting-in-phoenix).

## Rendering and supervision

libvips work (the pipeline, the encode and the streaming of the body) runs in a task under `Image.Plug.Renderer`, never in the connection process, and at most `:max_concurrency` renders run at once; the rest queue for a slot within their `:request_timeout`. Sources are loaded in tasks of their own that take no slot, so a slow upstream does not hold back renders. The `:image_plug` application starts the renderer for you:

```elixir
# config/config.exs — optional; defaults to System.schedulers_online()
config :image_plug, max_concurrency: 8
```

To own the process in your own supervision tree instead, set the dependency to `runtime: false` so the application does not start it, and list the renderer yourself, ahead of the endpoint:

```elixir
# mix.exs
{:image_plug, "~> 0.5", runtime: false}

# lib/my_app/application.ex
children = [
  {Image.Plug.Renderer, max_concurrency: 8},
  MyAppWeb.Endpoint
]
```

With `runtime: false`, also list `Image.Plug.VariantStore.ETS` (it owns the variant table) if you use named variants, and `{Image.Plug.DerivativeCache.File, dir: ...}` if you use the file derivative cache. `Image.Plug.SourceResolver.HTTP` needs `Image.Supervisor` in the list, ahead of the endpoint, and `:req` in your application's `:extra_applications`. See `Image.Plug.Renderer` for the timeout rules.

## Error policy

`:on_error` controls what happens when the pipeline can't produce a result:

* `:auto` (default) — selects `:render_error_image` in `:dev`/`:test` and `:fallback_to_source` in `:prod`. The selection key is `Application.get_env(:image_plug, :env, Mix.env())` so releases behave correctly.

* `:render_error_image` — generates a 400×300 PNG placeholder with the error tag and message painted on. Returns 200 so the broken image still renders visibly in browsers. `Cache-Control: no-store`.

* `:fallback_to_source` — re-encodes the loaded source image in its source format, under the request's metadata policy (`:copyright` unless the URL chose otherwise), and streams it. Logs the failure at `:error`. Returns 200 with `x-image-plug-error: <tag>` and `Cache-Control: no-store`. Answers as `:status_text` when there is no loaded source to fall back to: a URL that does not parse, or a source that fails to load.

* `:status_text` — text/plain body, status code mapped from the error tag (`Image.Plug.Error.status/1`), `x-image-plug-error` header.

* `:raise` — propagate the error.

* `{:status, code}` — use the given status code with a text body.

A request refused for its size or its time budget (413, 503, 504) gets a `:status_text` response under either `:render_error_image` or `:fallback_to_source`, so the refusal reaches the client and caches.

## Telemetry

The plug emits two events for each request it is called with, under the configured `:telemetry_prefix` (default `[:image_plug]`): `start`, then `stop` or, if a handler raises, `exception`. A request that is not addressed to the plug, and so passes through, gets them too, with a `nil` status.

* `[:image_plug, :request, :start]` — at request entry. Measurements: `%{system_time}`. Metadata: `%{request_path, provider}`.

* `[:image_plug, :request, :stop]` — at request completion. Measurements: `%{duration}` (monotonic native units). Metadata: `%{request_path, provider, status, error_tag, cache}`, where `cache` is the derivative cache's `"hit"` or `"miss"`, or `nil`.

* `[:image_plug, :request, :exception]` — in place of `stop`, only if a handler raises or a response is cut short, when `reason` is an [`Image.Plug.IncompleteResponseError`](https://hexdocs.pm/image_plug/Image.Plug.IncompleteResponseError.html). Measurements: `%{duration}`. Metadata includes `%{kind, reason, stacktrace}`.

## AVIF support

AVIF requires libvips built with `libheif` plus an AV1 encoder (`libaom` or `librav1e`). On builds without those, requests for `format=avif` are served as WebP with `x-image-plug-format-fallback: avif->webp`. A warning is logged once at startup. Check at runtime with `Image.Plug.Capabilities.avif_write?/0`.

## JPEG XL support

JPEG XL requires libvips built with `libjxl`, which the libvips that `vix` ships precompiled is not: build libvips yourself and compile `vix` against it with `VIX_COMPILATION_MODE=PLATFORM_PROVIDED_LIBVIPS`. On builds without it, a JPEG XL output is served as WebP with `x-image-plug-format-fallback: jxl->webp`. Check at runtime with `Image.Plug.Capabilities.jxl_write?/0`.

## Caching

Every successful response carries:

* A strong ETag derived from `meta.etag_seed`, the normalised pipeline's fingerprint, the negotiated format, the `etag_seed` of each overlay a `draw` names, and the versions of image_plug, `image`, `vix`, `image_vision` and libvips. Two URLs that differ only in option order produce the same ETag; a changed source or overlay, or an upgrade of any of those libraries, produces a new one.

* `Cache-Control: public, max-age=3600, stale-while-revalidate=86400` by default. The source resolver can override via `meta.cache_control`.

* `Vary: Accept` when the `Accept` header chooses the format (`format=auto`), so the cache keeps the formats apart.

* `Vary` also names the client-hint headers a URL reads, as the live CDN does: `DPR` and `Sec-CH-DPR` for Cloudinary `dpr_auto` and ImageKit `dpr-auto`, the headers imgix `ch=` names (`DPR`, `Width`, `Save-Data`), and `Save-Data` for an ImageKit URL without `q-`.

Conditional GET via `If-None-Match` returns 304 without invoking libvips.

### Derivative cache

When nothing caches in front of `Image.Plug` (a self-hosted site with no CDN, say), every new request decodes and encodes again. A derivative cache stores each rendered response under its ETag and answers repeats without libvips:

```elixir
# config/runtime.exs
config :image_plug, :derivative_cache,
  dir: "/var/cache/image_plug",
  max_bytes: 2_000_000_000

# endpoint
plug Image.Plug, ..., derivative_cache: Image.Plug.DerivativeCache.File
```

Only complete, successful renders are stored; the key is the ETag, so a changed source or overlay, a different `Accept`, or an upgrade of the rendering libraries gets its own entry, and entries from before an upgrade are never served. Responses carry `x-image-plug-cache: hit` or `miss`. When `config :image_plug, :derivative_cache` names a `:dir` the application starts a janitor that keeps the directory under `:max_bytes`, evicting the least recently used entries; with `runtime: false`, list `{Image.Plug.DerivativeCache.File, dir: ..., max_bytes: ...}` in your supervision tree instead. See `Image.Plug.DerivativeCache` to plug in another store.

## Documentation

* [Usage](https://hexdocs.pm/image_plug/usage.html) — mounting `Image.Plug` in Phoenix or `Plug.Router`, configuring provider + source resolver + variant store, error policy, telemetry.

* [Sources](https://hexdocs.pm/image_plug/sources.html) — how source resolution works, the default file resolver, the streaming HTTP resolver, the Composite by-kind dispatcher, and a worked S3-resolver example.

* [Face-aware crops](https://hexdocs.pm/image_plug/face_aware.html) — how `gravity=:face` and `face_zoom` integrate with the optional `:image_vision` dependency, and the URL grammar across the four providers.

* [`image_plug` as a CDN-side service](https://hexdocs.pm/image_plug/cdn_origin.html) — deploying as the origin behind CloudFront / Fastly / Cloudflare / nginx, tuning `Cache-Control` for immutable vs mutable URLs, content-negotiation with `Vary: Accept`, invalidation strategies, and operational concerns.

* Per-CDN conformance: [Cloudflare](https://hexdocs.pm/image_plug/cloudflare_conformance.html), [imgix](https://hexdocs.pm/image_plug/imgix_conformance.html), [Cloudinary](https://hexdocs.pm/image_plug/cloudinary_conformance.html), [ImageKit](https://hexdocs.pm/image_plug/image_kit_conformance.html), [IIIF Image API 3.0](https://hexdocs.pm/image_plug/iiif_conformance.html) — what each provider's URL grammar parses, with a `✅` / `⚠️` / `❌` matrix.

The full API reference is on [HexDocs](https://hexdocs.pm/image_plug).

## License

`image_plug` is released under the Apache License 2.0; see [LICENSE.md](https://github.com/elixir-image/image_plug/blob/v0.5.0/LICENSE.md).
