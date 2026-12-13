# IIIF Image API 3.0 conformance

This guide documents `image_plug`'s conformance to the [IIIF Image API 3.0](https://iiif.io/api/image/3.0/) specification — what we implement, what we deliberately don't, and the [Compliance Level](https://iiif.io/api/image/3.0/compliance/) we target.

The reference is the [IIIF Image API 3.0 specification](https://iiif.io/api/image/3.0/) and the [IIIF Image API Validator](https://iiif.io/api/image/validator/). When this guide and the IIIF spec disagree, treat the spec as the contract and file an issue against `image_plug`.

## Compliance level

`image_plug`'s IIIF provider targets **[Compliance Level 2](https://iiif.io/api/image/3.0/compliance/)**. Level 2 is the level most production servers (Cantaloupe, Loris, IIPImage) implement; it covers the full set of region / size / rotation / quality / format combinations that real IIIF clients (Universal Viewer, Mirador, OpenSeadragon) need.

We do not currently target Level 3 (which adds more granular size syntax and per-feature negotiation).

## URL forms recognised

| Form | IIIF | `image_plug` | Notes |
| --- | --- | --- | --- |
| `<prefix>/<id>/<region>/<size>/<rotation>/<quality>.<format>` | ✅ | ✅ | The standard image-request URL. All five segments required. |
| `<prefix>/<id>/info.json` | ✅ | ✅ | The Image Information document. Returned as JSON-LD, or as plain JSON to a client whose `Accept` asks for `application/json` and not JSON-LD. |
| `<prefix>/<id>` (bare identifier) | ✅ (303 redirect to info.json) | ✅ | Answered with `303 See Other` to `<prefix>/<id>/info.json`, as Level 2's `baseUriRedirect` feature requires. |
| `OPTIONS` on any of these | ✅ (CORS preflight) | ✅ | Answered with a 204 that allows `GET`, `HEAD` and `OPTIONS` and the headers the client asked to send. |

The `<prefix>` segment is fully configurable via the `:endpoint` option — `"iiif/3"` (default), `"image"`, `""` (mount-root), or anything else. The plug's outer mount path is also stripped before recognition via the `:mount` option.

## Region segment

| Form | `image_plug` | Notes |
| --- | --- | --- |
| `full` | ✅ | No `Crop` operation produced. |
| `square` | ✅ | `Operations.Crop{units: :square}`: the largest square, centred in the longer side. |
| `<x>,<y>,<w>,<h>` (pixels) | ✅ | `Operations.Crop{units: :pixels}`. Non-negative integers only; anything else is a 400. A region that runs past an edge is cut short there (spec §4.1). |
| `pct:<x>,<y>,<w>,<h>` | ✅ | `Operations.Crop{units: :percent}`. Decimal digits and a `.` only. Resolved against actual source dimensions at apply time. |

A region that starts outside the image, or that is less than one pixel wide or high once resolved, is a 400, as the spec asks.

## Size segment

| Form | `image_plug` | Notes |
| --- | --- | --- |
| `max` | ✅ | `Operations.Resize{largest?: true, upscale?: false}`: the region at its own size, or scaled down to `maxArea` (`:max_pixels`) when it is larger. |
| `^max` | ✅ | `Operations.Resize{largest?: true, upscale?: true}`: the region scaled, up or down, to `maxArea`. |
| `<w>,` | ✅ | Width-only resize; height computed from source aspect. Wider than the region: 400. |
| `,<h>` | ✅ | Height-only resize. Taller than the region: 400. |
| `<w>,<h>` | ✅ | Distorts to exact dimensions (`fit: :squeeze`). Larger than the region: 400. |
| `!<w>,<h>` | ✅ | Fits within the bounding box, preserving aspect (`fit: :contain`); never larger than the region. |
| `pct:<n>` | ✅ | Resize by percentage; mapped to `Operations.Resize{size_pct: n}`. `n` over 100, or a size under one pixel: 400. |
| `^` prefix on any of the above | ✅ | Sets `Resize.upscale?: true`. |

`max` and `^max` also keep each side within what the output format takes, such as 16,383 pixels for WebP.

## Rotation segment

| Form | `image_plug` | Notes |
| --- | --- | --- |
| `0` | ✅ | Dropped by the normaliser. |
| Integer `1`–`360` | ✅ | `Operations.Rotate{angle: n}` (integer preserved). |
| Float `0.0`–`360.0` | ✅ | `Operations.Rotate{angle: n}` (float preserved). Decimal digits and a `.` only; a sign or an exponent is a 400. |
| `!N` (mirror-then-rotate) | ✅ | Mirrored horizontally, then rotated by N, as the spec orders them. |

Rotation applies to the image turned upright from its EXIF orientation: every source is oriented before any transform runs.

## Quality segment

| Form | `image_plug` | Notes |
| --- | --- | --- |
| `default` | ✅ | No quality-related operation. A source with a colour profile of its own, or in CMYK, is converted to sRGB. |
| `color` | ✅ | Treated identically to `default` (the spec allows this). |
| `gray` | ✅ | `Operations.Adjust{saturation: 0.0}`. |
| `bitonal` | ✅ | `Operations.Threshold{level: 128}`, with `Image.threshold/2`: grey values of 128 and over are white and the rest black. An alpha band is kept. |

`extraQualities` lists `color`, `gray` and `bitonal`, the qualities beyond `default`, as the spec defines the property.

## Format segment

| Extension | IR `Format.type` | Notes |
| --- | --- | --- |
| `jpg`, `jpeg` | `:jpeg` | Always supported. |
| `png` | `:png` | Always supported. |
| `gif` | `:gif` | Gated on `Image.Plug.Capabilities.gif_write?/0`. |
| `webp` | `:webp` | Always supported (libvips bundled). |
| `tif`, `tiff` | `:tiff` | Gated on `Image.Plug.Capabilities.tiff_write?/0` (most builds support it). |
| `jp2` | `:jp2` | Gated on `Image.Plug.Capabilities.jp2_write?/0` (requires libvips built with `libopenjp2`). |
| `avif` | `:avif` | Gated on `Image.Plug.Capabilities.avif_write?/0`. Not one of the spec's formats; listed under `extraFormats`. |
| `pdf` | — | Not supported: a 400. |

`Image.Plug.Provider.IIIF.InfoJson.formats/0` is the one list: info.json advertises exactly the formats the parser accepts, and any other is a 400.

## info.json discovery document

The `<id>/info.json` endpoint serves the IIIF [Image Information document](https://iiif.io/api/image/3.0/#5-image-information). What we emit:

| Property | Value | Notes |
| --- | --- | --- |
| `@context` | `http://iiif.io/api/image/3/context.json` | The Image API 3.0 JSON-LD context. |
| `id` | The image's base URI | The request URL without its query and without `/info.json`. |
| `type` | `ImageService3` | |
| `protocol` | `http://iiif.io/api/image` | |
| `profile` | `level2` | We're a Level 2 server. |
| `width`, `height` | Source dimensions | Read from the source resolver at request time. |
| `maxArea` | `:max_pixels` | The largest image the server produces, which `sizeUpscaling` requires. |
| `extraQualities` | `["color", "gray", "bitonal"]` | The qualities beyond `default`. |
| `extraFormats` | Capability-gated subset of `["gif", "webp", "tif", "jp2", "avif"]` | The formats beyond Level 2's `jpg` and `png`. |
| `extraFeatures` | `["mirroring", "profileLinkHeader", "rotationArbitrary", "sizeUpscaling"]` | The features beyond those Level 2 requires. `canonicalLinkHeader` is not supported. |

Response headers:

* `Content-Type: application/ld+json;profile="http://iiif.io/api/image/3/context.json"`, or `application/json` when asked for (spec §5.1), with `Vary: Accept`.

* `Link: <http://iiif.io/api/image/3/level2.json>;rel="profile"`, on image responses too (spec §6).

* `Access-Control-Allow-Origin: *`, on every response, errors and redirects included (the `cors` feature).

* `Cache-Control: public, max-age=86400` (info.json is highly cacheable).

What we do **not** emit (Level 3 / Image API 4.0 features):

* `sizes` and `tiles` arrays — the discrete-tile and pyramid-aware features used by IIIF zoom-image viewers.

* `service` extensions — auth, search, content-state.

* `partOf`, `seeAlso`, `rights` JSON-LD relations.

These are non-blocking for image-rendering clients but block heavyweight viewers like OpenSeadragon's pyramid mode. Roadmap.

## Mounting the IIIF provider

In an endpoint, ahead of the router, the provider's default `:endpoint` of `"iiif/3"` serves `/iiif/3/<id>/...`:

```elixir
plug Image.Plug,
  provider: {Image.Plug.Provider.IIIF, []},
  source_resolver: {Image.Plug.SourceResolver.File, root: "/var/lib/iiif"}
```

A router's `forward` strips its own path before `Image.Plug` sees the request, so set `:endpoint` to what is left. This serves `/iiif/3/<id>/...` too:

```elixir
forward "/iiif/3", Image.Plug,
  provider: {Image.Plug.Provider.IIIF, endpoint: ""},
  source_resolver: {Image.Plug.SourceResolver.File, root: "/var/lib/iiif"}
```

And this serves `/imageserver/iiif/3/<id>/...`:

```elixir
forward "/imageserver", Image.Plug,
  provider: {Image.Plug.Provider.IIIF, endpoint: "iiif/3"},
  source_resolver: {Image.Plug.SourceResolver.File, root: "/var/lib/iiif"}
```

The full source-resolver story (file, HTTP, S3, custom) is in [`sources.md`](sources.md). The CDN-fronting story (CloudFront/Fastly/Cloudflare in front of the IIIF mount) is in [`cdn_origin.md`](cdn_origin.md) — IIIF's URL grammar is just as cache-friendly as the four CDN providers.

## Known gaps and roadmap

* **`canonicalLinkHeader`** — no response names its canonical URL, so the feature is not advertised.

* **info.json `sizes` / `tiles` arrays** — needed for IIIF tile-pyramid clients (OpenSeadragon, Universal Viewer's pyramid mode).

* **Authentication / Authorization API integration** — IIIF Image API can sit behind the IIIF Auth API; not modelled.

## Related

* [`sources.md`](sources.md) — source resolution, including the S3 worked example.

* [`cdn_origin.md`](cdn_origin.md) — running `image_plug` as the origin behind a CDN; applies equally to the IIIF mount.

* [`face_aware.md`](face_aware.md) — face-aware crops; not used by IIIF (no `gravity=face` equivalent in the IIIF spec).

* [`image_components`'s IIIF guide](https://hexdocs.pm/image_components/iiif.html) — the client-side story; how `<.image provider={:iiif}>` produces URLs this provider parses.
