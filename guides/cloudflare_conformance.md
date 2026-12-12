# Cloudflare Images conformance

This guide documents `image_plug`'s conformance to the [Cloudflare Images URL grammar](https://developers.cloudflare.com/images/transform-images/transform-via-url/) — what we implement, where we differ, and what we deliberately don't ship.

The reference is [Cloudflare's published URL spec](https://developers.cloudflare.com/images/transform-images/transform-via-url/). When this guide and Cloudflare's documentation disagree, treat Cloudflare's docs as the contract and file an issue against `image_plug`.

## URL forms

| Form | Cloudflare | `image_plug` | Notes |
| --- | --- | --- | --- |
| `/cdn-cgi/image/<options>/<source>` (path source) | ✅ | ✅ | Full support. |
| `/cdn-cgi/image/<options>/<https-source>` (URL source) | ✅ | ✅ | Inner URL must be percent-encoded so the path-split survives intermediaries. |
| `/<account_hash>/<image-id>/<variant-or-options>` (hosted) | ✅ | ✅ | Resolves variants against the configured `Image.Plug.VariantStore`. The implicit `"public"` variant is always seeded. |
| `/<account_hash>/<image-id>/<variant>?sig=...&exp=...` (signed URLs) | ✅ | ✅ | Same parameter names (`sig`, `exp`), same algorithm (HMAC-SHA256), same canonical-string rule for the typical signed-URL case. URL format is interchangeable with Cloudflare's hosted Images service. The HMAC value differs only because the secret is deployment-specific. Configure via `Image.Plug.Signing` and the plug's `:signing` option. A variant stored with `never_require_signed_urls?: true` is served unsigned, like Cloudflare's `neverRequireSignedURLs`; every other variant, `public` included, needs a signature. |
| Workers binding (`fetch(request, { cf: { image: ... } })`) | ✅ | n/a | This is a JS API on Cloudflare's edge, not a URL form. `image_plug` is server-side Elixir; the Workers API has no analogue here. |

## Provider configuration

Both URL forms come from the same provider. Configure via:

```elixir
plug Image.Plug,
  provider: {Image.Plug.Provider.Cloudflare,
             mount: "/img",
             hosted_account_hash: "abc123",
             strict?: true,
             variants_enabled?: true},
  source_resolver: ...
```

* `:hosted_account_hash` — when set, the hosted form is recognised. When `nil` (default), only `/cdn-cgi/image/...` is.

* `:variants_enabled?` — `false` disables variant lookup; hosted-form requests with a variant tail return `:variant_not_found`.

* `:strict?` — `true` (default) rejects unknown option keys with `:unknown_option`; `false` logs and ignores them.

## Option-key conformance

Every key Cloudflare documents in [the URL options reference](https://developers.cloudflare.com/images/transform-images/transform-via-url/). ✅ = full conformance. ⚠️ = partial / behavioural difference. ❌ = not implemented.

### Resize / sizing

| Key (alias) | Status | Notes |
| --- | --- | --- |
| `width` (`w`) | ✅ | Pixels or `auto`. A fraction is dropped, as Cloudflare does. A side that follows from the aspect ratio is rounded down to a whole pixel, as Cloudflare does. |
| `height` (`h`) | ✅ | Pixels; a fraction is dropped. |
| `fit` | ✅ | `aspect-crop`, `contain`, `cover`, `crop`, `pad`, `scale-down`, `scale-up`, `squeeze` — every documented value. `pad` never enlarges the image within the canvas and `scale-up` never shrinks it, as Cloudflare documents. With no `fit`, `scale-down`, Cloudflare's default. |
| `gravity` (`g`) | ✅ | Cloudflare's `auto`, `face`, `left`, `right`, `top`, `bottom` and normalised `XxY` forms. As an extension, `north`, `south`, `east`, `west`, `northeast`, `northwest`, `southeast` and `southwest` are accepted too; Cloudflare does not define them. `face` uses YuNet via the optional `:image_vision` dep when present; falls back to libvips' `:attention` saliency crop otherwise. |
| `dpr` | ✅ | Multiplies output dimensions, and may be a decimal such as `1.5`. A value outside 1..3 is taken as the nearer of the two, as on the live CDN. |
| `zoom` / `face-zoom` | ⚠️ | Acts on the largest detected face when the optional [`:image_vision`](https://hex.pm/packages/image_vision) dependency is loaded — `0.0` keeps loose context, `1.0` tight-crops to the bounding box. Without `:image_vision`, falls back to libvips' `:attention` saliency crop (still a sensible result, just not face-aware). |

### Output / format

| Key (alias) | Status | Notes |
| --- | --- | --- |
| `quality` (`q`) | ✅ | `1..100` or named (`high`, `medium-high`, `medium-low`, `low`). |
| `format` (`f`) | ✅ | `auto`, `avif`, `webp`, `jpeg`, `baseline-jpeg`, `json`, plus `png` (we add this; Cloudflare emits PNG only via source-format pass-through). |
| `metadata` | ✅ | `keep` preserves all EXIF; `none` strips everything; `copyright` (default) preserves copyright + orientation via `Image.minimize_metadata/2`. |
| `anim` | ⚠️ | Parsed and stored on the IR; encoder does not yet act on it. Animated WebP and GIF sources are decoded and encoded as their first frame only. |
| `compression` | ⚠️ | `fast` is parsed and stored; encoder does not yet wire it through to libvips' speed knobs. |
| `slow-connection-quality` (`scq`) | ⚠️ | Parsed and stored; we do not yet inspect the `Save-Data` request header to choose between `quality` and `scq_quality`. |

### Effects

| Key | Status | Notes |
| --- | --- | --- |
| `background` | ✅ | Hex (`#rgb`/`#rrggbb`/`#rrggbbaa`), CSS name, `rgb()` / `rgba()`. Fills transparency, and the padding of `fit=pad`, which is white without it. |
| `blur` | ✅ | `0..250`, rounded to a whole radius as Cloudflare does. Cloudflare blurs with a triangular kernel of radius `N`; a Gaussian of the same spread, sigma `sqrt(N(N + 2)) / 2`, stands in for it and differs by under 1.2 levels in 255 from the live CDN. Larger values clamp to 250. |
| `sharpen` | ✅ | `0..10`, decimals allowed: that many times the difference between a pixel and the average of the 3×3 pixels around it, as on the live CDN. |
| `brightness` | ✅ | Multiplier; 1.0 is a no-op. |
| `contrast` | ✅ | Multiplier. |
| `gamma` | ✅ | Multiplier. Routed via `Vix.Vips.Operation.gamma/2` since the `Image` library doesn't expose a top-level helper. |
| `saturation` | ✅ | Multiplier. |

### Geometry

| Key | Status | Notes |
| --- | --- | --- |
| `rotate` | ⚠️ | Cloudflare documents `90`, `180`, `270`. We accept any multiple of 90 (and reject the rest), so `360` works while Cloudflare may reject it. Rotation runs before the resize, so `width` and `height` refer to the rotated image, as Cloudflare documents. |
| `flip` | ✅ | `h`, `v`, `hv`. Runs before rotation and resizing, as Cloudflare documents. |
| `trim` | ✅ | `border` (auto-trim) and explicit `top;right;bottom;left`. |
| `border` | ✅ | Uniform `color=<color>;width=N` and per-side `color=<color>;top=N;right=N;bottom=N;left=N`, in output pixels, with the colours of `background`. Added around the image. A translucent colour keeps its opacity. Cloudflare takes a border only in its Workers binding, so it was not compared with the live CDN. |

### Drawing / overlays

| Key | Status | Notes |
| --- | --- | --- |
| `draw` | ⚠️ | Cloudflare's docs only define `draw` for the Workers binding (a JSON array). We invent a URL grammar of the form `draw=url(<absolute-url>);width=N;height=N;fit=...;gravity=...;opacity=0.5;repeat=true|x|y;top=N;right=N;bottom=N;left=N;background=#hex;rotate=90`. Multiple `draw=` entries become multiple layers in declaration order. The inner `url(...)` and `;` separators must be percent-encoded so the path-split survives. Each overlay is loaded through the source resolver (SVG only if `:allowed_formats` admits it), sized by the same `fit` and `gravity` rules as the main image (`pad` pads transparently), rotated, backed by `background`, faded by `opacity`, tiled by `repeat` (`true` over the whole image from its top-left corner, `x` a row at the overlay's vertical position, `y` a column at its horizontal position) and composited at its position. |

### Misc

| Key | Status | Notes |
| --- | --- | --- |
| `segment` | ⚠️ | `foreground` is parsed and stored on the IR. The interpreter is currently a no-op; subject segmentation lands in a future milestone. |
| `onerror` | ⚠️ | `redirect` is parsed and maps to `pipeline.on_error = :fallback_to_source`. We do not yet honour the URL-level value over the plug-level `:on_error` config — the plug config wins. |

## Behavioural differences

### EXIF orientation

Every source, and every overlay, is turned upright from its EXIF orientation before any transform runs, so sizes, crops and rotations apply to the picture as it is meant to be viewed. The output carries no orientation to apply again. Cloudflare documents the same.

These are intentional choices where `image_plug` does something Cloudflare does not (or vice versa).

### Format negotiation for `format=auto`

Cloudflare picks AVIF → WebP → original-format based on the `Accept` header and the source's content-type. We do the same, gated by `Image.Plug.Capabilities.avif_write?/0` — if libvips lacks AVIF write support at boot, the AVIF tier is skipped and `format=avif` (whether requested explicitly or via `auto`) is served as WebP, with `x-image-plug-format-fallback: avif->webp` on the response. Cloudflare's edge always has AVIF; ours depends on the build. Document this loudly to users.

### The format when the URL names none

As on Cloudflare, a `/cdn-cgi/image/` URL with no `format` keeps the source's format, whatever the `Accept` header names, and a hosted image (`/<account_hash>/<image-id>/<variant-or-options>`) is negotiated as with `format=auto`. The source's format is JPEG, PNG, WebP, AVIF or GIF. An SVG becomes a PNG, and a source that browsers do not all show, such as HEIC or TIFF, becomes a JPEG.

### Output format negotiation: `image/*` and `*/*` in `Accept`

AVIF and WebP are chosen only when the `Accept` header names them. `image/*` and `*/*` choose neither, because browsers that cannot decode AVIF send them too (Safari before version 16 sends `image/webp,image/png,image/svg+xml,image/*;q=0.8,*/*;q=0.5`). A type with a quality of 0 (`image/avif;q=0`) is refused and not chosen, as HTTP defines it; Cloudflare sends AVIF all the same. Any other quality is ignored, here and on Cloudflare. A request whose `Accept` header names neither gets the source's own format. The ETag, and the derivative-cache key, name the negotiated format, so a cache never serves one client's format to another.

### Option-cardinality

Cloudflare's docs are silent on what happens when an option key appears twice (`width=200,width=400`). We treat duplicates as last-wins through the parser, then the normaliser enforces "at most one" cardinality per op kind and raises `:invalid_option` if multiple op-emitting keys collide after parsing (e.g. two `width=` entries that produce two `Resize` ops would fail normalisation). In practice the parser already de-duplicates inside one Resize op so this only matters for the few keys that emit a fresh op each time. Behaviour is consistent and predictable; it may differ from Cloudflare's edge.

### ETag derivation

Cloudflare's URLs are content-addressed by their CDN; ours derive a strong ETag from `meta.etag_seed` (provided by the source resolver) plus the normalised pipeline's fingerprint plus the chosen output format plus each overlay's `etag_seed` plus the rendering library versions (see `Image.Plug.Cache`). Two URLs that differ only in option order produce the same ETag. If you mirror Cloudflare's URLs through `image_plug` and want a single consistent cache key across both deployments, you'll need to either canonicalise URLs upstream or accept different ETags.

### `<picture>` markup is the client's responsibility

Cloudflare's documented URL grammar is consumed by client markup the developer writes by hand or via a JS helper. We do the same: `image_plug` serves bytes, and the [`image_components`](https://hex.pm/packages/image_components) sister package emits `<.image>` and `<.picture>` markup using the same URL grammar.

## Conformance summary

| Category | Conformance | Notes |
| --- | --- | --- |
| URL forms | High | Both `/cdn-cgi/image/...` and hosted forms, signed or not. |
| Sizing options (`width`/`height`/`fit`/`gravity`/`dpr`) | High | `face-zoom` acts only when the optional `:image_vision` dependency is loaded. |
| Output format negotiation (`format=auto`, `Accept`) | High | AVIF gated on libvips capability; documented soft fallback. |
| Effects (`background`/`blur`/`sharpen`/colour adjustments) | Full | Every documented value handled. |
| Geometry (`rotate`/`flip`/`trim`/`border`) | Full | `rotate` is slightly more permissive than Cloudflare. |
| Drawing/overlays (`draw=`) | Partial | URL grammar invented (Cloudflare doesn't define one); size, fit, gravity, rotation, position, opacity, background and `repeat=true|x|y` implemented. |
| Metadata (`metadata=copyright`) | Partial | Treats `:copyright` as `:none` for now. |
| Animation (`anim=false`) | Stub | Parsed; encoder doesn't yet collapse animated inputs. |
| Subject segmentation (`segment=foreground`) | Stub | Parsed; interpreter is a no-op. |
| URL-level `onerror=redirect` | Partial | Parsed; plug-level `:on_error` config wins until the request-level override lands. |
| Signed URLs | Full | Same parameter names (`sig`, `exp`), algorithm (HMAC-SHA256), and canonical string as Cloudflare's hosted Images. URL format interchangeable; HMAC value differs because secrets do. |

## Reporting gaps

Open an issue at the project's GitHub. Include the request URL, the expected behaviour per Cloudflare's docs (with a link), and the actual response.

