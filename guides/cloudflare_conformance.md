# Cloudflare Images conformance

This guide documents `image_plug`'s conformance to the [Cloudflare Images URL grammar](https://developers.cloudflare.com/images/transform-images/transform-via-url/) — what we implement, where we differ, and what we deliberately don't ship.

The reference is [Cloudflare's published URL spec](https://developers.cloudflare.com/images/transform-images/transform-via-url/). When this guide and Cloudflare's documentation disagree, treat Cloudflare's docs as the contract and file an issue against `image_plug`.

## URL forms

| Form | Cloudflare | `image_plug` | Notes |
|---|---|---|---|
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
|---|---|---|
| `width` (`w`) | ✅ | Pixels or `auto`. A fraction is dropped, as Cloudflare does. A side that follows from the aspect ratio is rounded down to a whole pixel, as Cloudflare does. |
| `height` (`h`) | ✅ | Pixels; a fraction is dropped. |
| `fit` | ✅ | `aspect-crop`, `contain`, `cover`, `crop`, `pad`, `scale-down`, `scale-up`, `squeeze` — every documented value. `scale-up` never shrinks the image, as Cloudflare documents. Cloudflare documents that `pad` never enlarges the image either, but the live CDN enlarges it to fill the box, and so do we: within 0.2 to 1.0 levels of the live CDN. With no `fit`, `scale-down`, Cloudflare's default. A side that follows from the aspect ratio is rounded down, as is the covered side of `cover` and `crop`, whose box is then cut from the middle with half a pixel rounding up: within 0.4 to 1.1 levels of the live CDN at the sizes and gravities measured. |
| `gravity` (`g`) | ✅ | Cloudflare's `auto`, `face`, `left`, `right`, `top`, `bottom` and normalised `XxY` forms. As an extension, `north`, `south`, `east`, `west`, `northeast`, `northwest`, `southeast` and `southwest` are accepted too; Cloudflare does not define them. `face` uses YuNet via the optional `:image_vision` dep when present. Where no face is found, or without it, the crop is centred, as on the live CDN. |
| `dpr` | ✅ | Multiplies output dimensions, and may be a decimal such as `1.5`. A value outside 1..3 is taken as the nearer of the two, as on the live CDN. |
| `zoom` / `face-zoom` | ⚠️ | Acts on the largest detected face when the optional [`:image_vision`](https://hex.pm/packages/image_vision) dependency is loaded — `0.0` keeps loose context, `1.0` tight-crops to the bounding box. Without `:image_vision`, falls back to libvips' `:attention` saliency crop (still a sensible result, just not face-aware). |

### Output / format

| Key (alias) | Status | Notes |
|---|---|---|
| `quality` (`q`) | ✅ | `1..100` or named (`high`, `medium-high`, `medium-low`, `low`). |
| `format` (`f`) | ✅ | `auto`, `avif`, `webp`, `jpeg`, `baseline-jpeg`, `json`. `jxl` is refused, as on the live CDN, and `auto` never chooses JPEG XL. `avif` and `webp` are encoded only for a request whose `Accept` header names them, and are otherwise PNG when the image has an alpha band and JPEG when it has none, as on the live CDN; such responses carry `Vary: Accept`. `png` is an extension that always gives PNG: Cloudflare accepts it but treats it as no `format`, which gives a JPEG for an opaque image. A JPEG is progressive from 22,500 pixels (150 × 150) and baseline below, as on Cloudflare; `baseline-jpeg` always baseline. |
| `metadata` | ✅ | `keep` preserves all EXIF; `none` strips everything; `copyright` (default) preserves copyright + orientation via `Image.minimize_metadata/2`. |
| `anim` | ✅ | An animated GIF or WebP source keeps its animation for GIF and WebP output; `anim=false` serves the first frame. |
| `compression` | ⚠️ | `fast` is parsed and stored; encoder does not yet wire it through to libvips' speed knobs. |
| `slow-connection-quality` (`scq`) | ⚠️ | Parsed and stored; we do not yet inspect the `Save-Data` request header to choose between `quality` and `scq_quality`. |

### Effects

| Key | Status | Notes |
|---|---|---|
| `background` | ✅ | Hex (`#rgb`/`#rrggbb`), CSS name, or `rgb()`, `rgba()`, `hsl()` and `hsla()` with commas, escaped (`%2C`) or not. As an extension, the other CSS forms Cloudflare refuses, such as `#rrggbbaa` and `rgb(255 0 0)`, work too. Fills transparency, and the padding of `fit=pad`, which is white without it. A `fit=pad` to a box with no `background` puts the image on white too, even where it adds no padding, and a `fit=pad` with one side leaves transparency as it is, as on the live CDN. A translucent colour stays translucent, and is opaque in a JPEG, as on the live CDN. |
| `blur` | ✅ | `0..250`, rounded to a whole radius as Cloudflare does. Cloudflare blurs with a triangular kernel of radius `N`; a Gaussian of the same spread, sigma `sqrt(N(N + 2)) / 2`, stands in for it and differs by under 1.2 levels in 255 from the live CDN. Larger values clamp to 250. |
| `sharpen` | ✅ | `0..10`, decimals allowed: that many times the difference between a pixel and the average of the 3×3 pixels around it, as on the live CDN. |
| `brightness` | ✅ | `0..255`. Multiplies the stored value `v` (0 to 255): `v * brightness`. `0` changes nothing, as on Cloudflare, so use `0.001` for black. |
| `contrast` | ✅ | `0..255`. `(v - 127.5) * contrast + 127.5`. `0` changes nothing, so use `0.001` for grey. |
| `gamma` | ✅ | `0..255`. `255 * (v / 255) ** (1 / gamma)`, so more than `1` is lighter. `0` changes nothing. |
| `saturation` | ✅ | `0..255`. Below `1` a mix, in linear light, with the grey of the same luminance; `0` is that grey. Above `1` a boost of the Okhsl saturation, described below. |

`gamma` applies first, then `brightness`, `contrast` and `saturation`, whatever their order in the URL. A value is clipped after the contrast, not between the brightness and the contrast. A value over `255` is a 400, and an empty one changes nothing.

A `saturation` over `1` turns the Okhsl saturation `s` of a pixel into `1 - (1 - s) ** (2 * saturation - 1)`. Over `2.5` the exponent stays at `4` and `(saturation - 2.5) * 2 / 3` is added, up to `1`. The lightness and the hue are kept. These formulas were measured on the live CDN in December 2026 and come within 0.4 of a level in 255 of it on average. Cloudflare also tints pure greys over `2.5`, from its own rounding errors; here they stay grey. Images with transparency were not measured.

### Geometry

| Key | Status | Notes |
|---|---|---|
| `rotate` | ⚠️ | Cloudflare documents `90`, `180`, `270`. We accept any multiple of 90 (and reject the rest), so `360` works while Cloudflare may reject it. Rotation runs before the resize, so `width` and `height` refer to the rotated image, as Cloudflare documents. |
| `flip` | ✅ | `h`, `v`, `hv`. Runs before rotation and resizing, as Cloudflare documents. |
| `trim` | ✅ | `border` (auto-trim) and explicit `top;right;bottom;left`. |
| `border` | ✅ | Uniform `color=<color>;width=N` and per-side `color=<color>;top=N;right=N;bottom=N;left=N`, in output pixels, with the colours of `background`. Added around the image. A translucent colour keeps its opacity. Cloudflare takes a border only in its Workers binding and refuses one in a URL with a 400, so this grammar is an extension: each field is given once as `key=value`, a width is not mixed with sides, and any other value is refused. An empty `border=` is ignored, as on the live CDN. |

### Drawing / overlays

| Key | Status | Notes |
|---|---|---|
| `draw` | ⚠️ | Cloudflare's docs only define `draw` for the Workers binding (a JSON array). We invent a URL grammar of the form `draw=url(<absolute-url>);width=N;height=N;fit=...;gravity=...;opacity=0.5;repeat=true|x|y;top=N;right=N;bottom=N;left=N;background=#hex;rotate=90`. Multiple `draw=` entries become multiple layers in declaration order. The inner `url(...)` and `;` separators must be percent-encoded so the path-split survives. Each overlay is loaded through the source resolver (SVG only if `:allowed_formats` admits it), sized by the same `fit` and `gravity` rules as the main image (`pad` pads transparently), rotated, backed by `background`, faded by `opacity`, tiled by `repeat` (`true` over the whole image from its top-left corner, `x` a row at the overlay's vertical position, `y` a column at its horizontal position) and composited at its position. |

### Misc

| Key | Status | Notes |
|---|---|---|
| `segment` | ⚠️ | `foreground` is parsed and stored on the IR. The interpreter is currently a no-operation; subject segmentation lands in a future milestone. |
| `onerror` | ⚠️ | `redirect` is parsed and maps to `pipeline.on_error = :fallback_to_source`. We do not yet honour the URL-level value over the plug-level `:on_error` config — the plug config wins. |

## Behavioural differences

### Colour profiles

A source with an ICC colour profile of its own, such as a Display P3 photo from a phone or an Adobe RGB one from a camera, is converted to sRGB, and the response has no profile, or one of sRGB with `metadata=keep`. This has not been compared with the live CDN. A CMYK source is converted to sRGB too.

An UltraHDR photo keeps its gain map in a JPEG, so it stays bright on an HDR screen. The map follows resizes, crops and rotations, and is left out where it no longer fits the picture, such as after an overlay, or where the photo is converted to sRGB.

### EXIF orientation

Every source, and every overlay, is turned upright from its EXIF orientation before any transform runs, so sizes, crops and rotations apply to the picture as it is meant to be viewed. The output carries no orientation to apply again. Cloudflare documents the same.

These are intentional choices where `image_plug` does something Cloudflare does not (or vice versa).

### Format negotiation for `format=auto`

Cloudflare picks AVIF, then WebP, from the `Accept` header, and otherwise PNG when the image has an alpha band and JPEG when it has none, whatever the source's format (measured on the live CDN, 2026-12-13). We do the same, gated by `Image.Plug.Capabilities.avif_write?/0` — if libvips lacks AVIF write support at boot, the AVIF tier is skipped and `format=avif` (whether requested explicitly or via `auto`) is served as WebP, with `x-image-plug-format-fallback: avif->webp` on the response. Cloudflare's edge always has AVIF; ours depends on the build. Document this loudly to users.

### The format when the URL names none

As on Cloudflare, a `/cdn-cgi/image/` URL with no `format` is PNG when the image has an alpha band and JPEG when it has none, whatever the source's format and the `Accept` header: an opaque PNG source becomes a JPEG, and a WebP or GIF source with transparency a PNG. A hosted image (`/<account_hash>/<image-id>/<variant-or-options>`) is negotiated as with `format=auto`.

### Output format negotiation: `image/*` and `*/*` in `Accept`

AVIF and WebP are chosen only when the `Accept` header names them. `image/*` and `*/*` choose neither, because browsers that cannot decode AVIF send them too (Safari before version 16 sends `image/webp,image/png,image/svg+xml,image/*;q=0.8,*/*;q=0.5`). A type with a quality of 0 (`image/avif;q=0`) is refused and not chosen, as HTTP defines it; Cloudflare sends AVIF all the same. Any other quality is ignored, here and on Cloudflare. A request whose `Accept` header names neither gets a PNG or a JPEG, by the image's alpha band. The ETag, and the derivative-cache key, name the negotiated format, so a cache never serves one client's format to another.

### Repeated options

When an option is repeated, the last one applies and the others are ignored, as on Cloudflare: `width=100,width=200` is 200 wide, and so is `w=100,width=200`. An ignored value is not checked, so `width=abc,width=200` is 200 wide too. The exception is `draw`, whose URL form is ours: each one adds a layer.

### ETag derivation

Cloudflare's URLs are content-addressed by their CDN; ours derive a strong ETag from `meta.etag_seed` (provided by the source resolver) plus the normalised pipeline's fingerprint plus the chosen output format plus each overlay's `etag_seed` plus the rendering library versions (see `Image.Plug.Cache`). Two URLs that differ only in option order produce the same ETag. If you mirror Cloudflare's URLs through `image_plug` and want a single consistent cache key across both deployments, you'll need to either canonicalise URLs upstream or accept different ETags.

### `<picture>` markup is the client's responsibility

Cloudflare's documented URL grammar is consumed by client markup the developer writes by hand or via a JS helper. We do the same: `image_plug` serves bytes, and the [`image_components`](https://hex.pm/packages/image_components) sister package emits `<.image>` and `<.picture>` markup using the same URL grammar.

## Conformance summary

| Category | Conformance | Notes |
|---|---|---|
| URL forms | High | Both `/cdn-cgi/image/...` and hosted forms, signed or not. |
| Sizing options (`width`/`height`/`fit`/`gravity`/`dpr`) | High | `face-zoom` acts only when the optional `:image_vision` dependency is loaded. |
| Output format negotiation (`format=auto`, `Accept`) | High | AVIF gated on libvips capability; documented soft fallback. |
| Effects (`background`/`blur`/`sharpen`/colour adjustments) | Full | Every documented value handled. |
| Geometry (`rotate`/`flip`/`trim`/`border`) | Full | `rotate` is slightly more permissive than Cloudflare. |
| Drawing/overlays (`draw=`) | Partial | URL grammar invented (Cloudflare doesn't define one); size, fit, gravity, rotation, position, opacity, background and `repeat=true|x|y` implemented. |
| Metadata (`metadata`) | Full | `keep`, `none`, and `copyright`, which keeps the copyright and orientation. |
| Animation (`anim`) | Full | Animated sources keep every frame for GIF and WebP output, and `anim=false` serves the first frame. |
| Subject segmentation (`segment=foreground`) | Stub | Parsed; interpreter is a no-operation. |
| URL-level `onerror=redirect` | Partial | Parsed; plug-level `:on_error` config wins until the request-level override lands. |
| Signed URLs | Full | Same parameter names (`sig`, `exp`), algorithm (HMAC-SHA256), and canonical string as Cloudflare's hosted Images. URL format interchangeable; HMAC value differs because secrets do. |

## Reporting gaps

Open an issue at the project's GitHub. Include the request URL, the expected behaviour per Cloudflare's docs (with a link), and the actual response.

