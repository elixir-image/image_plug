# User guide

A practical end-to-end walkthrough: what to install, how to wire `image_plug` into a Phoenix or `Plug.Router` app, the configuration knobs, security considerations, deployment caveats, and recommended best practices.

For the URL grammar itself, see the conformance guide for whichever provider you're using: [Cloudflare](cloudflare_conformance.md), [imgix](imgix_conformance.md), [Cloudinary](cloudinary_conformance.md), [ImageKit](image_kit_conformance.md), or the [IIIF Image API](iiif_conformance.md). For per-module API reference, see the generated module docs.

## Contents

* [Quick start](#quick-start).

* [Mounting in Phoenix](#mounting-in-phoenix).

* [Mounting in `Plug.Router`](#mounting-in-plugrouter).

* [Source resolvers](#source-resolvers).

* [Variants](#variants) (including [persistence](#persistence)).

* [Caching](#caching).

* [Error handling](#error-handling).

* [Telemetry](#telemetry).

* [Signed URLs](#signed-urls).

* [Security considerations](#security-considerations).

* [Deployment caveats](#deployment-caveats).

* [Best practices](#best-practices).

## Quick start

```elixir
def deps do
  [
    {:image_plug, "~> 0.5"},
    {:req, "~> 0.7"}  # optional, only if you use the HTTP source resolver
  ]
end
```

The `:image` library is a transitive dependency. By default it downloads a precompiled `libvips`; see the [`image` notes on installing libvips](https://hexdocs.pm/image/readme.html#installing-libvips) to use a system `libvips` instead.

Mount the plug, configure a source resolver, you're done:

```elixir
plug Image.Plug,
  provider: {Image.Plug.Provider.Cloudflare, []},
  source_resolver: {Image.Plug.SourceResolver.File,
                    root: Application.app_dir(:my_app, "priv/static/uploads")}
```

A request to `/cdn-cgi/image/width=400,format=webp/photos/sunset.jpg` resolves the source, runs the pipeline, encodes the result as WebP, and streams it. With `format=auto` the format is negotiated from the `Accept` header; with no `format` it is the source's own.

Pick the provider that matches the URL grammar your clients speak:

* `Image.Plug.Provider.Cloudflare` — path-segment grammar, `/cdn-cgi/image/<options>/<source>`. Wire-format-compatible with Cloudflare's hosted Images service. See the [Cloudflare conformance guide](cloudflare_conformance.md).

* `Image.Plug.Provider.Imgix` — query-string grammar, `/<source>?w=400&fm=webp`. Wire-format-compatible with imgix's hosted service. See the [imgix conformance guide](imgix_conformance.md).

* `Image.Plug.Provider.Cloudinary` — chained-transform path grammar, `/<account>/image/upload/<transforms>/<source>`. Wire-format-compatible with Cloudinary's hosted service. See the [Cloudinary conformance guide](cloudinary_conformance.md).

* `Image.Plug.Provider.ImageKit` — `tr:`-prefix grammar, `/<endpoint>/tr:<transforms>/<source>` (also accepts `?tr=` query-string form). Wire-format-compatible with ImageKit's hosted service. See the [ImageKit conformance guide](image_kit_conformance.md).

* `Image.Plug.Provider.IIIF` — the IIIF Image API 3.0, `/iiif/3/<identifier>/<region>/<size>/<rotation>/<quality>.<format>`, with `info.json`. See the [IIIF conformance guide](iiif_conformance.md).

The provider only governs URL parsing, signing and each service's defaults — all five share the same canonical pipeline IR, the same source resolvers, and the same renderer.

## Mounting in Phoenix

Mount the plug in your endpoint, before `MyAppWeb.Router`:

```elixir
defmodule MyAppWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :my_app

  plug Plug.Static, at: "/", from: :my_app, gzip: false, only: ~w(assets fonts images favicon.ico)

  plug Image.Plug,
    provider: {Image.Plug.Provider.Cloudflare,
               mount: "/img",
               hosted_account_hash: "abc123"},
    source_resolver: {Image.Plug.SourceResolver.Composite,
                      file: [root: Application.app_dir(:my_app, "priv/static/uploads")],
                      http: [allowed_hosts: ["assets.example.com"]]}

  # ... session, parsers, etc.
  plug MyAppWeb.Router
end
```

Place `Image.Plug` *after* `Plug.Static` (so static assets win when their paths overlap) and *before* parsers (no body to parse on image requests).

### How requests are routed

`Image.Plug` handles only the requests it recognises as image requests — those under the provider's configured `:mount` (for the Cloudflare provider, only those that also carry its `cdn-cgi/image` marker or hosted account hash). **Every other request passes straight through untouched.** The rest of your endpoint pipeline — session, parsers, and finally `MyAppWeb.Router` — then handles your normal routes exactly as it would without `image_plug`. A request to `/`, `/users/42`, or `/api/...` never touches image processing.

This is what makes it safe to place `plug Image.Plug` at the top of a Phoenix endpoint, ahead of your router. Two rules follow:

* **Give the provider a `:mount` prefix** (e.g. `mount: "/img"`) so it claims only URLs under that path. Without one, providers whose grammar treats every path as an image source — imgix, and ImageKit's query-string form — would try to serve `/` and every other route. The Cloudflare provider is the exception: it also recognises its `/cdn-cgi/image/` marker at the root, so `mount: ""` is safe with it.

* A **genuinely malformed image URL** *under* the mount — for example `/img/cdn-cgi/image/width=600` with no source segment — is still handled by `Image.Plug`, which returns an error response per your `:on_error` policy rather than passing it through. Passthrough is for requests that are not image requests at all, not for broken ones.

When `Image.Plug` does serve (or error on) a request it **halts** the connection, so nothing further in the pipeline runs for that request. When it passes through, it returns the connection untouched and un-halted, so the next plug runs normally.

If you run `Image.Plug` as the *only* plug of a standalone server (a Bandit `plug:` entry with nothing after it), there is nowhere for a passed-through request to go — add a fallback route (a `Plug.Router` with `forward "/img", to: Image.Plug` and a `match _` that returns 404) if you need to serve non-image paths from the same server. Inside a Phoenix endpoint this never arises, because the router is always downstream.

## Mounting in `Plug.Router`

```elixir
defmodule MyImageServer do
  use Plug.Router
  plug :match
  plug :dispatch

  forward "/img",
    to: Image.Plug,
    init_opts: [
      provider: {Image.Plug.Provider.Cloudflare, []},
      source_resolver: {Image.Plug.SourceResolver.File, root: "priv/uploads"}
    ]
end
```

Then `Bandit.start_link(plug: MyImageServer, port: 4000)` or your supervisor of choice.

### Mounting multiple providers side-by-side

Nothing stops you from running several URL grammars in the same app — mount the plug once per grammar on different paths, with a different `:provider` for each:

```elixir
defmodule MyImageServer do
  use Plug.Router
  plug :match
  plug :dispatch

  forward "/cf",
    to: Image.Plug,
    init_opts: [
      provider: {Image.Plug.Provider.Cloudflare, []},
      source_resolver: {Image.Plug.SourceResolver.File, root: "priv/uploads"}
    ]

  forward "/ix",
    to: Image.Plug,
    init_opts: [
      provider: {Image.Plug.Provider.Imgix, []},
      source_resolver: {Image.Plug.SourceResolver.File, root: "priv/uploads"}
    ]

  forward "/cl",
    to: Image.Plug,
    init_opts: [
      provider: {Image.Plug.Provider.Cloudinary, account: "demo"},
      source_resolver: {Image.Plug.SourceResolver.File, root: "priv/uploads"}
    ]

  forward "/ik",
    to: Image.Plug,
    init_opts: [
      provider: {Image.Plug.Provider.ImageKit, []},
      source_resolver: {Image.Plug.SourceResolver.File, root: "priv/uploads"}
    ]
end
```

Now `/cf/cdn-cgi/image/width=400/photo.jpg`, `/ix/photo.jpg?w=400`, `/cl/demo/image/upload/w_400/photo.jpg`, and `/ik/tr:w-400/photo.jpg` all render the same 400-pixel-wide image from the same source, each with the defaults of its CDN (output format, colour profile, progressive JPEG) — useful when migrating clients off one URL grammar onto another, or when you genuinely have multiple consumer ecosystems.

## Source resolvers

Every request needs to know where the source bytes come from. `image_plug` ships three resolvers and a dispatcher:

### `Image.Plug.SourceResolver.File`

Reads from a configured root directory.

```elixir
{Image.Plug.SourceResolver.File, root: "/var/lib/uploads"}
```

* `:root` (required) — absolute path. Must exist at boot.

* Path-traversal blocked at two levels (`Image.Plug.Source.path/1` rejects `..`; the resolver re-validates the canonical path is still under root).

* Streaming-friendly decode: passes the file path to `Image.open/2` via `File.stream!(path, 2048, [])`.

* `:fail_on` — how damaged a source may be before it is refused with a 415, as for `Image.open/2`. The default, `:truncated`, refuses a JPEG, PNG or GIF that is cut short, such as one whose upload was interrupted. With `:none` it is served, and cached, with the missing part blank. A JPEG or GIF that lacks only its end marker counts as cut short although it looks whole, so use `:none` if the root holds many of those.

### `Image.Plug.SourceResolver.HTTP`

Streams from `http(s)://` URLs via `Image.from_req_stream_with_response/2`. Requires the optional `:req` dependency.

```elixir
{Image.Plug.SourceResolver.HTTP, allowed_hosts: ["assets.example.com"]}
```

* `:allowed_hosts` (required) — list of hostnames, or `:any` to disable the allow-list. It applies to every redirect too, so list the hosts an allowed host redirects to.

* `:timeout` — milliseconds to wait for a connection, for the response and between chunks (default 5000). An upstream that takes longer, or that answers with an error, is a 502 at once, without retries.

* `:fail_on` — as for the file resolver.

* The `etag_seed` is the URL with the upstream `ETag`, or with `Last-Modified` when there is no `ETag`, so a changed upstream image gets a new ETag. An upstream that sends neither is identified by its URL alone.

### `Image.Plug.SourceResolver.Composite`

Dispatches by `Source.kind` to a configured per-kind resolver.

```elixir
{Image.Plug.SourceResolver.Composite,
 file:   [root: "/var/lib/uploads"],
 http:   [allowed_hosts: ["assets.example.com"]],
 hosted: {MyApp.AssetResolver, table: :my_assets}}
```

The `:hosted` value is `{module, options}` for a host that keeps its own asset store, plugged in through the `Image.Plug.SourceResolver` behaviour. Without it, hosted sources go to the `:file` resolver, which reads the image id as a path under its root.

## Variants

A variant is a named, stored `Image.Plug.Pipeline`. The Cloudflare provider's hosted URL form `/<account>/<image-id>/<variant>` resolves variants against the configured store. With the file resolver the image id is a path under its root and may contain `/` (`/<account>/site/media/photo.jpg/thumbnail`); the last segment is always the variant or an options string.

Seed at boot via app env:

```elixir
# config/config.exs
config :image_plug,
  variants: [
    {"thumbnail", "width=200,height=200,fit=cover,format=webp"},
    {"hero",      "width=1600,format=auto,quality=82"},
    {"avatar",    "width=64,height=64,fit=cover,gravity=face,format=auto"}
  ]
```

Or programmatically at runtime:

```elixir
Image.Plug.put_variant("thumbnail", "width=200,height=200,fit=cover,format=webp")
{:ok, variant} = Image.Plug.get_variant("thumbnail")
{:ok, variants} = Image.Plug.list_variants()
:ok = Image.Plug.delete_variant("thumbnail")
```

The implicit `"public"` variant is always seeded (Cloudflare's "no transforms" default). `Image.Plug.put_variant("public", ...)` overrides it. Like any other variant, it needs a signature when signing is required, unless it is stored with `never_require_signed_urls?: true`.

### Persistence

By default the ETS variant store is in-memory — variants disappear on restart unless they're seeded from `Application.get_env(:image_plug, :variants)`. To persist runtime CRUD changes (variants created/updated via `Image.Plug.put_variant/3` or the HTTP admin API), configure a persistence backend:

```elixir
# config/runtime.exs
config :image_plug, :variant_persistence,
  {Image.Plug.VariantStore.Persistence.File,
   path: "/var/lib/image_plug/variants.json"}
```

What this does:

* At application boot, before the application-env seeds run, the persistence backend's `load/1` callback hydrates the ETS table from disk.

* After every successful `put` or `delete`, the backend's `write/4` callback writes the change through to the persistent store. Write-through, fire-and-forget — failures are logged at `:warning` but don't fail the originating CRUD call.

The shipped `Image.Plug.VariantStore.Persistence.File` backend is JSON-on-disk with atomic writes (write-temp-then-rename). Suitable for a few thousand variants. For larger or higher-write-rate workloads, write your own backend implementing `Image.Plug.VariantStore.Persistence` (`load/1` + `write/4`); a database-backed implementation is two callbacks plus your own ORM call.

Only variants whose `:options` field is set (i.e. created from a CDN-grammar options string, which the public CRUD API and the HTTP admin both do) round-trip through persistence. Variants built from a `Pipeline` struct directly are skipped with a warning — set the `:options` field too if you want them persisted.

### HTTP admin API

For programmatic CRUD over HTTP, mount `Image.Plug.Admin` under whatever path your auth pipeline guards:

```elixir
forward "/admin/variants",
  to: Image.Plug.Admin,
  init_opts: [provider: Image.Plug.Provider.Cloudflare]
```

Routes mirror Cloudflare's variant API (`GET /`, `GET /:name`, `POST /`, `PUT /:name`, `PATCH /:name`, `DELETE /:name`). Bodies use `{"name": ..., "options": ..., "metadata": {...}, "never_require_signed_urls": false}`. Respond codes: 200/201/400/404/409.

The admin plug does **not** authenticate. Wrap it.

## Caching

Every successful response carries:

* A strong `ETag` derived from `meta.etag_seed` (provided by the source resolver) plus the normalised pipeline's fingerprint plus the chosen output format plus the `etag_seed` of each overlay plus the versions of image_plug, `image`, `vix`, `image_vision` and libvips. Two URLs that differ only in option order produce the same ETag, and upgrading any of those libraries changes every ETag.

* `Cache-Control: public, max-age=3600, stale-while-revalidate=86400` by default. Override per-request by having the source resolver populate `meta.cache_control`.

* `Vary: Accept` when the `Accept` header chooses the format (`format=auto`), so caches keep the formats apart.

* `Vary` also names the client-hint headers a URL reads, as the live CDN does: `DPR` and `Sec-CH-DPR` for Cloudinary `dpr_auto` and ImageKit `dpr-auto`, the headers imgix `ch=` names (`DPR`, `Width`, `Save-Data`), and `Save-Data` for an ImageKit URL without `q-`.

* `Last-Modified` when the source resolver provides one.

Conditional GET via `If-None-Match` returns 304 *without invoking libvips* — the ETag is computed from cheap inputs (source seed + pipeline fingerprint + format atom + overlay seeds + a rendering version computed once at startup).

## Error handling

The `:on_error` config value picks the policy:

* `:auto` (default) — selects `:render_error_image` in `:dev`/`:test`, `:fallback_to_source` in `:prod`. The selection key is `Application.get_env(:image_plug, :env, Mix.env())` so releases behave correctly.

* `:render_error_image` — generates a 400×300 PNG placeholder with the error tag and message painted on. Returns 200 so the broken image renders visibly. `Cache-Control: no-store`. Best for development.

* `:fallback_to_source` — re-encodes the loaded source image in its source format, under the request's metadata policy (`:copyright` unless the URL chose otherwise), and streams it. Logs the failure at `:error`. Returns 200 with `x-image-plug-error: <tag>` and `Cache-Control: no-store`. Answers as `:status_text` when there is no loaded source to fall back to: a URL that does not parse, or a source that fails to load. Best for production: a transform bug doesn't break the page.

* `:status_text` — text/plain body, status code mapped from the error tag (`Image.Plug.Error.status/1`), `x-image-plug-error` header. Best for APIs / tests.

* `:raise` — propagate the error. Useful in unit tests.

* `{:status, code}` — use the given status code with a text body.

A request refused for its size or its time budget (413, 503, 504) gets a `:status_text` response under either `:render_error_image` or `:fallback_to_source`, so the refusal reaches the client and caches.

Error tags map to status codes via `Image.Plug.Error.status/1`: `:malformed_url`/`:invalid_option`/`:unknown_option`/`:unsupported_option` → 400, `:signature_required`/`:invalid_signature`/`:signature_expired` → 401, `:source_not_allowed` → 403, `:variant_not_found`/`:source_not_found` → 404, `:variant_already_exists` → 409, `:source_too_large`/`:output_too_large` → 413, `:unsupported_source_format`/`:unsupported_output_format` → 415, `:pipeline_failed`/`:internal` → 500, `:not_implemented` → 501, `:source_fetch_error` → 502, `:overloaded` → 503, `:request_timeout` → 504.

## Telemetry

Two events for each request the plug is called with, under the configured `:telemetry_prefix` (default `[:image_plug]`): `start`, then `stop` or, if a handler raises, `exception`. A request that passes through, not being addressed to the plug, gets them too, with a `nil` status.

* `[:image_plug, :request, :start]` — at request entry. Measurements: `%{system_time}`. Metadata: `%{request_path, provider}`.

* `[:image_plug, :request, :stop]` — at request completion. Measurements: `%{duration}` in monotonic native units. Metadata: `%{request_path, provider, status, error_tag, cache}`, where `cache` is the derivative cache's `"hit"` or `"miss"`, or `nil`.

* `[:image_plug, :request, :exception]` — in place of `stop`, only when a handler raises (the plug catches, emits, re-raises) or a response is cut short, when `reason` is an `Image.Plug.IncompleteResponseError`. Measurements: `%{duration}`. Metadata: `%{kind, reason, stacktrace}`.

Wire into `:telemetry_metrics` for Prometheus / StatsD:

```elixir
defmodule MyApp.Telemetry do
  import Telemetry.Metrics

  def metrics do
    [
      summary("image_plug.request.stop.duration",
        unit: {:native, :millisecond},
        tags: [:status, :error_tag]),
      counter("image_plug.request.exception.count")
    ]
  end
end
```

## Signed URLs

When you serve images that should only be accessed by authorised clients, require signed URLs. Each provider checks the scheme of the CDN it follows, so a URL signed by that CDN's own SDK, or by `image_components`, verifies here:

* **Cloudflare** — HMAC-SHA256 of the path and query, as `?sig=<hex>`, with an optional `?exp=<unix-seconds>`.

* **imgix** — MD5 of the secure URL token, path and query, as `?s=<hex>`, with an optional `?expires=<unix-seconds>`.

* **Cloudinary** — SHA-256 of the transformation, source and API secret, cut to 32 URL-safe base64 characters and inserted as `s--<signature>--` after the delivery type. This is the SDKs' `long_url_signature`; their default 8-character signature is refused. The version and the query are not signed, and there is no expiry.

* **ImageKit** — HMAC-SHA1 of the URL after the endpoint and the expiry, as `?ik-s=<hex>`, with an optional `?ik-t=<unix-seconds>`. Set the provider's `:endpoint` when your URLs have one, since it is not signed.

### Configuration

For imgix, Cloudinary and ImageKit, `:signing` is an option of the provider:

```elixir
plug Image.Plug,
  provider:
    {Image.Plug.Provider.Imgix,
     signing: %{keys: [System.fetch_env!("IMGIX_SECURE_URL_TOKEN")], required?: true}},
  source_resolver: {Image.Plug.SourceResolver.File, root: "/var/lib/images"}
```

For Cloudflare and IIIF, it is an option of the plug:

```elixir
plug Image.Plug,
  provider: {Image.Plug.Provider.Cloudflare, mount: "/img"},
  source_resolver: {Image.Plug.SourceResolver.File, root: "/var/lib/images"},
  signing: %{keys: [System.fetch_env!("IMAGE_PLUG_SIGNING_KEY")], required?: true}
```

The plug's own `:signing` checks only the `?sig=` signature, whatever the provider. Set on an imgix, Cloudinary or ImageKit plug, it refuses the URLs those services sign.

* `:keys` — non-empty list of secret strings. Verification accepts any key in the list (for rotation); signing helpers always use the first.

* `:required?` — when `true`, an unsigned URL returns 401 `:signature_required`. When `false` (default), unsigned URLs pass through but a *signed* URL with an *invalid* signature still 401s. The default is "defense in depth" — useful during a gradual rollout where some clients haven't been updated yet.

### Generating signed URLs

```elixir
path = "/cdn-cgi/image/width=200,format=webp/photos/sunset.jpg"
signed = Image.Plug.Signing.sign(path, ["my-secret"])
# => "/cdn-cgi/image/width=200,format=webp/photos/sunset.jpg?sig=a1b2..."
```

`Image.Plug.Provider.Imgix.Signing`, `Image.Plug.Provider.Cloudinary.Signing` and `Image.Plug.Provider.ImageKit.Signing` have the same `sign/3` for the other providers.

For client-side rendering via `image_components`, pass the secret to the URL builder as `sign: ["my-secret"]`. See the [`image_components` user guide](https://hexdocs.pm/image_components/usage.html) for the markup-level integration.

### Expiry

Pass `:expires_at` to bound the URL's validity window:

```elixir
expiry = DateTime.utc_now() |> DateTime.add(3600, :second)
signed = Image.Plug.Signing.sign(path, ["my-secret"], expires_at: expiry)
# => "/cdn-cgi/image/.../sunset.jpg?exp=1735848000&sig=a1b2..."
```

The verifier rejects expired URLs with 401 `:signature_expired`.

### Key rotation

To rotate signing keys without breaking outstanding URLs:

1. Add the new key to the front of `:keys`: `keys: ["new-key", "old-key"]`.
2. Restart the plug. Verification accepts URLs signed with either key; signing helpers use the new key.
3. Wait for the longest expected URL lifetime (typically your CDN cache TTL).
4. Drop the old key from `:keys`.

### Conformance with hosted services

The imgix, Cloudinary and ImageKit signers are tested against URLs signed by those services' own SDKs, so signed URLs work in both directions with the same secret. The Cloudflare one uses the parameters, algorithm and signed string of [Cloudflare Images' signed URLs](https://developers.cloudflare.com/images/manage-images/serve-images/serve-private-images/).

Practical consequence: the same `image_components` markup can target either an `image_plug` deployment or the corresponding hosted service by switching the `:host` config and the signing secret — the URL grammar is identical end to end.

## Security considerations

* **Path traversal**. The `File` resolver rejects `..` segments at two levels (the `Source.path/1` constructor and the resolver's canonical-path check). If you write a custom resolver, replicate this check — never join user-supplied path components into a filesystem path without verifying the result stays under your root.

* **HTTP source allow-list**. The `HTTP` resolver requires an explicit `:allowed_hosts` list, which every redirect must satisfy too. `:any` is supported but only sensible behind your own auth/audit layer. Without an allow-list, a malicious URL can turn your image server into an open proxy that fetches arbitrary internal hostnames.

* **Source size limits**. The HTTP resolver does not yet impose a body-size cap; it relies on whatever limits the configured `Req` request honours. For untrusted sources, configure `Req` (or proxy through a CDN that caps body size) explicitly.

* **AdminPlug authentication**. `Image.Plug.Admin` does not authenticate. Wrap it in your auth pipeline (`plug :require_admin`, basic-auth, OAuth, whatever you use). Anyone who can hit the admin route can create/delete variants.

* **Variant injection**. Variants are stored opaquely. A variant whose pipeline embeds a `draw=` operation pointing at an external URL will fetch from that URL on every request. If you accept variant definitions from untrusted users (typically you should not), scrub `draw=` layers or restrict to local sources.

* **`:render_error_image` in production**. The placeholder PNG embeds the error tag and message in plain text. Don't enable in prod for public-facing endpoints unless you're comfortable with that information being visible to clients. The default `:auto` policy picks `:fallback_to_source` in prod for exactly this reason.

* **`max_pixels`**. The plug refuses, with a 413 and the `output_too_large` error tag, any request whose resize, pad, border, rotation or overlay size would produce an image larger than `:max_pixels` (default 25 MP). So is a result with a side longer than its output format takes: 16384 pixels for AVIF, 16383 for WebP, 65500 for JPEG and 65535 for GIF. With `format=auto` such an image is sent as WebP or in the source's own format instead, if that takes it, and the response carries `x-image-plug-format-fallback`. The check runs on image headers before libvips allocates anything, in every provider grammar. Operations that keep or reduce the size are not refused, so a large source can still be served or downscaled. The exception is an image that stays over the limit through many stages, or through several costly effects at once on a transparent image: libvips cannot run a chain of any length, so the image is computed into memory every few steps, and that too is bounded by `:max_pixels`. Resize in the first stage to avoid it.

* **`max_source_pixels`**. Sources larger than `:max_source_pixels` (default 250 MP, enough for any current phone camera) are refused with a 413 and the `source_too_large` tag before their pixels are decoded. This is the defence against decompression bombs; lower it if visitors can upload sources.

* **Size refusals are always a status response.** `output_too_large` and `source_too_large` answer 413 even under `:fallback_to_source` and `:render_error_image`, which would otherwise answer 200 and, for the fallback, re-encode the source on every refused request.

* **`request_timeout`**. Default 10 s budget per request, covering the load of the source and any overlays, the wait for a render slot, the render and the streaming of the body; a request still waiting for a slot gets a 503, and a load or a render still running a 504. A response still streaming is aborted, so a client needs to be able to download an image within the budget. Lower for public APIs; raise for batch jobs and slow clients.

* **`max_concurrency`**. Renders run in tasks under `Image.Plug.Renderer`, at most `config :image_plug, max_concurrency: n` at once (default: the number of schedulers). Lower it if memory is tight.

## Deployment caveats

### libvips capability detection

AVIF write support depends on libvips being built with `libheif` plus an AV1 encoder (`libaom` or `librav1e`). On builds without those, `format=avif` requests serve as WebP and the response carries `x-image-plug-format-fallback: avif->webp`. A warning logs once at startup. Check at runtime with `Image.Plug.Capabilities.avif_write?/0`.

JPEG XL write support depends on libvips being built with `libjxl`, which the libvips that `vix` ships precompiled is not. On builds without it, a JPEG XL output serves as WebP and the response carries `x-image-plug-format-fallback: jxl->webp`. Check at runtime with `Image.Plug.Capabilities.jxl_write?/0`.

If your client code requires AVIF specifically (e.g. you've decided AVIF is your single output format and don't want WebP fallback), validate at boot:

```elixir
unless Image.Plug.Capabilities.avif_write?() do
  raise "this deployment requires libvips built with AVIF write support"
end
```

### Memory

libvips is C; image decode/encode work happens outside the BEAM heap. Two implications:

* The BEAM's per-process heap stays small even for huge images. Don't add memory-tuning workarounds based on Erlang process memory; libvips is the consumer.

* OOMs from libvips look like `:enomem` or NIF crashes, not Erlang errors. Set OS-level limits (cgroups, `ulimit`) if running multiple workers; one libvips operation can spike RSS by 2-4× the source's uncompressed size momentarily.

### Shrink-on-load

A request that starts by scaling the whole image down (a width or height alone, a fit, a pad or a squeeze), or by covering a box and cutting it out at a compass gravity or a point relative to the image, opens a JPEG or WebP source shrunk, as libvips `thumbnail` does: a JPEG at 1/2, 1/4 or 1/8 of its size and a WebP at the size asked for. The response is the same size, made in less time and memory. ImageKit's own resize is this, so it matches the live CDN more closely, and so do Cloudflare's on a JPEG; Cloudinary and imgix differ from the live CDNs about as much either way. A background colour comes along on an opaque source, where it changes nothing. Crops by faces or saliency, crops placed in pixels, Cloudinary's crops (which cut whole pixels of the source), a background on a source with transparency, a region before the resize, animations and a WebP on Cloudflare decode the whole source.

A custom `Image.Plug.SourceResolver` receives the factor function as `shrink:` in its options; one that passes it on to `Image.open/2` or the Req stream functions opens the source shrunk, and one that does not decodes it whole.

### Source caching

`image_plug` does not cache source bytes: every render reads its source again. A derivative cache (below) answers repeated requests without reading the source at all; for many different transforms of the same remote source, put a CDN or a caching proxy in front of the origin `SourceResolver.HTTP` reads from.

### Per-derivative cache

Configure `:derivative_cache` (see `Image.Plug.DerivativeCache`) to store each rendered response under its ETag and answer repeats without libvips. The ETag is canonicalised, so the same variant always produces the same key, and it covers the rendering library versions, so an upgrade never serves renders from before it.

### Animated sources

An animated GIF or WebP source keeps its animation when the response is GIF or WebP, on every provider, as the CDNs do:

* **Every frame** runs the whole URL as an image of its own, so a resize, crop, rotation, border or overlay applies to each frame, and the frame timing and loop count are kept.

* **Automatic format** (`format=auto`, `f_auto`, `auto=format`) serves an animation as WebP when the `Accept` header names it and otherwise in the source's format, never as AVIF: libvips writes AVIF as still images, which a browser shows as the first frame.

* **Any other output** (PNG, JPEG, AVIF, JSON) is made from the first frame.

* **One frame** is asked for with Cloudflare `anim=false`, imgix `frame=1` and Cloudinary `pg_<n>` (`pg_1` is the first frame, `pg_0` the last). The IIIF provider always serves the first frame.

* **`:max_pixels` and `:max_source_pixels`** count every frame: each frame's output may have `max_pixels` divided by the number of frames.

* **Content-aware operations** (trim, face and saliency gravity, `b_auto`) decide for each frame. When the frames then come out different sizes, the first frame is served instead of the animation.

A custom `Image.Plug.SourceResolver` receives `pages: :all` in its options when the response may animate; one that does not pass it on to `Image.open/2` serves the first frame.

### Telemetry overhead

The plug emits two events per request, `start` and then `stop` or `exception`, including requests it passes through. That is small beside any decode and encode.

## Best practices

### URL design

* Pick one of: `/cdn-cgi/image/<options>/<source>` (ad-hoc transforms) or `/<account>/<image-id>/<variant>` (curated, stored variants). Mix sparingly — the URL surface is easier to reason about when one form dominates.

* Use named variants for everything user-facing. Ad-hoc URLs are convenient in development but make pricing, caching, and security audits harder at scale.

* Configure `mount: "/img"` (or similar) so `/img/cdn-cgi/image/...` cleanly separates from your application routes.

### Format choice

* `format=auto` is the right default for content images. The `Accept`-header negotiation picks AVIF or WebP when the browser names them (and, for Cloudinary's `f_auto`, JPEG XL before either), and otherwise the source's own format, and `Vary: Accept` lets caches differentiate.

* Specify `format=jpeg` explicitly for hero/LCP images where you want a single canonical URL across all browsers (avoids `Vary` cache fragmentation).

* `format=json` is for metadata extraction, not rendering. Rate-limit it if exposed publicly.

### Quality

* `quality=82` for content images (Cloudflare's documented sweet spot).

* `quality=high` (90) for photography portfolios.

* Don't over-tune. The visual difference between 75 and 85 is invisible to most users; the byte difference is significant.

### `:on_error`

* Stick with `:auto`. It does the right thing in dev (placeholder PNG that surfaces the error in the browser) and prod (fallback to source so a transform bug doesn't blank the page).

* Override to `:status_text` only when you're building an API where the consumer expects HTTP error semantics rather than a fallback image.

### Variants and cache hygiene

* When you change a variant's options, the ETag changes (because the pipeline fingerprint changes), and a derivative cache renders the new options at once. Browsers and CDNs that stored the old response keep serving it without asking until its `max-age` expires; when they then revalidate, the old ETag no longer matches and they get the new rendering. Either lower the `Cache-Control: max-age` default to suit your tolerance for staleness, or rename the variant (`thumbnail` → `thumbnail-v2`) when you want an immediate cache bust.

### Sister package: `image_components`

For Phoenix LiveView apps, install [`image_components`](https://hex.pm/packages/image_components) to render `<.image>` and `<.picture>` markup in the same URL grammars `image_plug` parses. The `:host` option lets you point the component at a different deployment than the one rendering the LiveView, mirroring `unpic`'s `domain` option.

## Where to go next

* [Cloudflare conformance guide](cloudflare_conformance.md) — option-by-option support matrix for the Cloudflare grammar.

* [Imgix conformance guide](imgix_conformance.md) — option-by-option support matrix for the imgix grammar.

* [Cloudinary conformance guide](cloudinary_conformance.md) — option-by-option support matrix for the Cloudinary grammar.

* [ImageKit conformance guide](image_kit_conformance.md) — option-by-option support matrix for the ImageKit grammar.

* [IIIF conformance guide](iiif_conformance.md) — what the IIIF provider serves against the IIIF Image API 3.0 at Level 2.

* [Sources](sources.md) — the source resolvers, and how to write one.

* [`image_plug` as a CDN-side service](cdn_origin.md) — running `image_plug` as the origin behind a CDN.

* [Face-aware crops](face_aware.md) — the face gravities and the optional `:image_vision` dependency.

* The `Image.Plug` moduledoc — request lifecycle in detail.

* The `Image.Plug.Pipeline` moduledoc — how to build pipelines programmatically.

* The `Image.Plug.Provider` moduledoc — how to write a provider for a different URL grammar.

