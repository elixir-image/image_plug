# ImageKit conformance

This guide documents `image_plug`'s conformance to the [ImageKit URL grammar](https://imagekit.io/docs/transformations) — what we implement, where we differ, and what we deliberately don't ship.

The reference is [ImageKit's published transformation docs](https://imagekit.io/docs/transformations). When this guide and ImageKit's docs disagree, treat ImageKit's docs as the contract and file an issue against `image_plug`.

## URL forms

| Form | ImageKit | `image_plug` | Notes |
|---|---|---|---|
| `<host>/<endpoint>/tr:<transforms>/<source>` (path-prefix) | ✅ | ✅ | The default form. Source path resolved by the configured `Image.Plug.SourceResolver`. |
| `<host>/<endpoint>/<source>?tr=<transforms>` (query-string) | ✅ | ✅ | Both forms recognised on inbound. The component-side adapter emits the path-prefix form. |
| `<host>/<endpoint>/<source>` (no transforms) | ✅ | ✅ | The format is negotiated, as with transforms. The image is encoded again and its metadata removed. |
| Chained transforms (`tr:w-200,h-100:rt-90`) | ✅ | ✅ | Each stage is applied to the result of the one before, as ImageKit does; see [Chained transforms](#chained-transforms). |
| Signed URLs (`?ik-s=<hex>` + `?ik-t=<unix>`) | ✅ | ✅ | HMAC-SHA1 of the URL after the endpoint and the expiry, as ImageKit and its SDKs sign. |
| Remote-image endpoint (absolute `https://...` source) | ✅ | ✅ | Recognised; resolved by `SourceResolver.HTTP` when configured. |
| Named transformations (`tr:n-<name>`) | ✅ | ❌ | Server-side aliases; not modelled by the IR. Returns `:unsupported_option`. |

## Provider configuration

```elixir
plug Image.Plug,
  provider: {Image.Plug.Provider.ImageKit,
             mount: "",
             endpoint: "your_imagekit_id",
             strict?: true,
             signing: %{keys: [secret], required?: true}},
  source_resolver: ...
```

* `:mount` — path prefix to strip first. Defaults to `""` (root).

* `:endpoint` — additional path segment to strip after `:mount`. ImageKit URLs commonly include a per-account endpoint id (e.g. `/your_imagekit_id/`). Defaults to `""`.

* `:strict?` — `true` (default) rejects unknown ImageKit option keys with `:unknown_option`. `false` logs and ignores.

* `:signing` — `nil` or `%{keys: [...], required?: bool}`, the keys being ImageKit private keys. The endpoint is not signed, so set `:endpoint` when your URLs have one.

## Option-key conformance

Every option ImageKit documents in [the transformation reference](https://imagekit.io/docs/transformations). ✅ = full conformance. ⚠️ = partial / behavioural difference. ❌ = not implemented.

### Sizing

| Key | Status | Notes |
|---|---|---|
| `w-<n>` | ✅ | Pixels from 1, or below 1 a fraction of the image's width: `w-0.5` is half of it, as on ImageKit. |
| `h-<n>` | ✅ | As `w-`, relative to the height. |
| `dpr-<n>` | ✅ | A number from 0.1 to 5, such as `1.5` or `.5`, with the size rounded to whole pixels. Any other number is ignored, as on the live CDN. |
| `dpr-auto` | ✅ | The `Sec-CH-DPR` request header, or the `DPR` header, when it is from 0.1 to 5, and ignored otherwise, as on the live CDN. The response varies on both headers, where the live CDN names only the one sent. |
| `c-maintain_ratio` | ✅ | The default when no `c-` is given. Maps to `Resize{fit: :cover}`: exactly the requested size, the excess cropped. |
| `c-force` | ✅ | Maps to `Resize{fit: :squeeze}`. |
| `c-at_max` | ✅ | Maps to `Resize{fit: :scale_down}`: within the requested size, never enlarged. |
| `c-at_least` | ✅ | Maps to `Resize{fit: :outside}`: scaled, keeping the aspect ratio, to the smallest size that covers the requested one; nothing is cropped. |
| `c-at_max_enlarge` | ⚠️ | Approximated as `:contain`; the upscaling-when-smaller behaviour is not implemented. |
| `cm-extract` | ✅ | Maps to `Resize{fit: :extract}`: the requested size is cut out of the original without resizing, placed by `fo-`, `x`/`y` or `xc`/`yc`; a dimension not given follows the image's aspect ratio. A box that runs past the right or bottom edge is cut short there, whether `x`/`y` or `xc`/`yc` place it, and one that would start before the left or top edge starts at it, as on the live CDN. A box wholly outside the image is refused, where the live CDN serves the original, as image_plug does with the production `on_error`. |
| `cm-pad_extract` | ✅ | Maps to `Resize{fit: :pad_extract}`: never scaled; the canvas is the box, with a section cut where the image is larger, placed by `fo-`, `x`/`y` or `xc`/`yc`, and padding where it is smaller. A section that runs past an edge is cut short and padded. With one side given it is an ordinary resize. Matches live ImageKit pixel for pixel, but that ImageKit returns the original when `x` or `y` is outside the image. |
| `cm-pad_resize` | ✅ | Maps to `Resize{fit: :pad}`. `fo-` says which edges of the box the image is against, and `x`/`y` and `xc`/`yc` do nothing, as on ImageKit. |
| `c-` and `cm-` together | ✅ | The crop mode (`cm-`) applies and the crop strategy (`c-`) is ignored, whichever comes first, as on ImageKit. |
| `c-` with a crop mode, `cm-` with a crop strategy | ✅ | Refused as an invalid option. ImageKit reads crop strategies only under `c-` and crop modes only under `cm-`, and ignores them elsewhere. |
| `fo-<position>` | ✅ | `top`, `bottom`, `left`, `right`, `top_left`, etc. → compass gravities. |
| `fo-face` | ✅ | Face-aware crop via YuNet when the optional [`:image_vision`](https://hex.pm/packages/image_vision) dep is loaded. Where no face is found, or without it, the crop is centred, as on the live CDN. |
| `fo-auto` | ⚠️ | Maps to libvips' `:attention` saliency crop, and `cm-extract` and `cm-pad_extract` cut their region there with `Image.smart_crop/3`. ImageKit's content-aware crop is approximated. |
| `x-<n>` + `y-<n>` / `xc-<n>` + `yc-<n>` | ✅ | `x`/`y` place the crop's top-left corner and `xc`/`yc` its centre: in the pixels of the resized image with `c-maintain_ratio`, and of the original with `cm-extract`, as ImageKit does. Each axis is placed on its own, so `x-10,yc-200` mixes the two, and `x` or `y` wins over `xc` or `yc` on the same axis, as on the live CDN. An axis with neither starts at 0, and they take precedence over a `fo-` position. A decimal is pixels with a fraction: `cm-extract` and `cm-pad_extract` round it half up, and `xc`/`yc` round the corner half up in any crop, as on the live CDN. A crop that resizes refuses an `x` or `y` with a fraction, where the live CDN fails the request and serves the original; the live CDN does serve one past the slack, clamped. With the production `on_error`, image_plug serves the source too. |
| `fo-custom` | ⚠️ | A centred crop: ImageKit would use a focus area stored with the asset, which image_plug has not. |

### Format / output

| Key | Status | Notes |
|---|---|---|
| `q-<n>` | ✅ | 1..100. Without it a `Save-Data: on` request header makes the quality 50, as on the live CDN, and the response varies on `Save-Data`. |
| `f-jpg` / `f-jpeg` / `f-png` / `f-webp` / `f-avif` | ✅ | Any other value, `f-gif` and `f-jxl` among them, is ignored, as on the live CDN. A JPEG is black behind transparency, except for the corners of a rotation, which are white, as on the live CDN. |
| `f-auto` | ✅ | AVIF, then WebP, when the `Accept` header names them, and never JPEG XL, as on the live CDN. It is also what a URL with no `f-` gets, as with ImageKit's automatic format conversion, which is on unless the account turns it off. |
| `lo-true` / `lo-false` (lossless) | ✅ | Sets `Format.lossy`; threaded to libvips for WebP / AVIF (lossless wire format) and PNG. A PNG is a palette unless `lo-true` is given, with fewer colours at a lower quality, as on the live CDN: from about 25 colours at `q-10` to 256 at `q-80` on a photograph. A palette drops an alpha that is wholly opaque, as the live CDN's does. |
| `pr-true` / `pr-false` (progressive) | ✅ | Sets `Format.progressive`; threaded to libvips on JPEG / PNG. Without it a JPEG is baseline at any size, as on ImageKit. |
| `cp-true` / `cp-false` | ✅ | The response is in sRGB without a colour profile either way. See [Colour profiles](#colour-profiles). |
| `cp-<n>` (chroma subsampling) | ⚠️ | An extension, not an ImageKit parameter. `cp-0` = `:auto` (libvips default); `cp-1` = `:on` (4:2:0); `cp-2` / `cp-3` = `:off` (4:4:4 full chroma). Threaded to libvips on JPEG / AVIF. |

### Effects

| Key | Status | Notes |
|---|---|---|
| `bg-<color>` | ✅ | `RRGGBB`, followed by anything, or a CSS colour name in lower case. When the colour is eight or more hex digits, the seventh and eighth are the opacity as a decimal percentage, as far as they are digits (`50` is 50%, `9A` is 9%, `A0` is opaque); as on the live CDN. A colour ImageKit cannot read, such as `F00`, `RED` or `transparent`, leaves `bg-` out, as on the live CDN. Fills transparency, and the padding of `cm-pad_resize` and `cm-pad_extract`, which without it is white, or transparent on an image with transparency. Colours the corners of `rt-` as well. A translucent colour stays translucent, and is over black in a JPEG, as on the live CDN. It lies behind an image with transparency, after `e-grayscale`, which does not make it grey, and under the border. On an opaque image it colours only what is added: the padding, which `e-grayscale` makes grey, and the corners of `rt-`, in the colour divided by its opacity, as ImageKit turns the image premultiplied. With `r-` it lies behind all of it, the border too. With `e-grayscale` and a turn that is not a quarter, the grey of the padding is divided by its opacity, as on the live CDN. |
| `bl-<n>` | ✅ | A Gaussian blur of sigma `n`, in pixels of the resized image. `0` renders as `1` and anything over `100` as `100`, as on the live CDN, whose output it matches. |
| `e-sharpen-<n>` | ✅ | `1..10` is a sigma of `n`, as on the live CDN. `e-sharpen` alone, and any level over `10`, sharpen mildly, as they do there. |
| `e-usm-<radius>-<sigma>-<amount>-<threshold>` | ✅ | An unsharp mask with all four values, as on the live CDN. A radius of `0` is as far as the Gaussian reaches. Values left out are `1`, `1`, `2` and `0.004`. |
| `o-<n>` | ✅ | Opacity as a percentage, 0 to 100. `bg-` does not fill behind it. A value over 100 is refused; ImageKit reads it on another scale. |
| `e-grayscale` / `e-greyscale` | ✅ | `Adjust{method: :encoded, saturation: 0.0}`, the same grey as the live CDN, also for the border and the padding. |
| `e-contrast` | ✅ | Stretches the lightness to the full range, with the darkest and the lightest 1% of the pixels cut off, as on the live CDN. A value after it makes no difference. |
| `e-shadow` / `e-shadow-bl-<n>_st-<n>_x-<n>_y-<n>_c-<hex>` | ✅ | Wraps `Image.drop_shadow/2`. Each component is optional; defaults: `bl=10` (sigma 5.0), `st=50`, `x=0`, `y=10`, `c=000000`. `x` and `y` run from -100 to 100, with `N5` (or `-5`) for -5. ImageKit's `bl` is doubled by libvips' Gaussian sigma convention (`sigma = bl / 2`). |
| `e-gradient` | ❌ | Needs a gradient overlay helper — returns `:unsupported_option`. |
| `e-removedotbg` / `e-bgremove` | ⚠️ | `Image.Background.remove/2` ships in the optional [`:image_vision`](https://hex.pm/packages/image_vision) library (BiRefNet-lite). Not yet wired into an `image_plug` IR operation — pending an `Operations.RemoveBackground{}` operation behind a `Code.ensure_loaded?/1` guard. |
| `e-changebg` / `e-edit` | ❌ | Generative-AI calls; not implemented. |
| `e-retouch` | ⚠️ | Maps to `Image.enhance/2`, a sensible-defaults stack of luminance equalisation + saturation boost + mild sharpen. ImageKit's hosted version is ML-driven; output is visually similar but not byte-identical. |
| `e-upscale` | ❌ | Model-driven super-resolution; not implemented. |

### Geometry

| Key | Status | Notes |
|---|---|---|
| `rt-<n>` | ⚠️ | Any angle, clockwise; `rt-N<n>` is counter-clockwise. Within a stage the image is rotated before it is resized, as ImageKit does. Corners are transparent, white in a JPEG. `rt-auto` is accepted and adds nothing: every image is turned upright from its EXIF orientation. |
| `b-<W>_<color>` / `b-<W>-<color>` | ✅ | Uniform-width border in the colours of `bg-`, added around the image before its effects, which change it too, and not scaled by `dpr-`, as on the live CDN. With it, `cm-pad_resize` and `cm-pad_extract` do not pad, as on the live CDN. A translucent colour keeps its opacity. The colour is read as for `bg-`, and one ImageKit cannot read is black. A border whose width is not a whole number, or that has no colour, or a colour with `-` or `_` in it, is left out; as on the live CDN. Per-side border not supported in ImageKit's grammar. |
| `t-true` / `t-<1..99>` / `t-false` | ✅ | Trims edges matching the corner colour, up to the given per-channel difference (`t-true` is `t-10`), calibrated against live ImageKit. `t-false` turns trimming off. |
| `r-<n>` / `r-max` (rounded corners) | ✅ | The corners are transparent, or the colour of `bg-`. A radius over half the longer side, and `r-max`, cut the image to the square at its centre (rounded down) and make a circle of it, as on the live CDN. A radius over half the shorter side makes elliptical corners, each radius reduced to half its own side, as on the live CDN. With `b-` in the same stage, the bordered image is cut back to the size the URL asked for from its top-left corner, so the border is cut off on the right or below, as on the live CDN. |
| `fl-h` / `fl-v` / `fl-h_v` (flip) | ✅ | Flips the image before it is rotated and resized, as on the live CDN. |

### Overlays

| Key | Status | Notes |
|---|---|---|
| `l-image,i-<path>,…,l-end` | ✅ | The path has `@@` for `/`, and is resolved through the configured `SourceResolver`. See [Image layers](#image-layers). |
| `l-image,ie-<base64>,…,l-end` | ✅ | The base64 of a path or of an `https://` URL, in the standard or the URL-safe alphabet. |
| `lx-`, `ly-`, `lxc-`, `lyc-`, `lap-`, `lfo-` | ⚠️ | Pixels, with `N10` for 10 from the far edge. Arithmetic, such as `lx-bw_mul_0.2`, returns `:unsupported_option`. |
| `lm-<mode>` (layer mode) | ❌ | Returns `:unsupported_option`. |
| `l-text`, `l-video`, `l-subtitles`, and `i-ik_canvas` solid blocks | ❌ | Return `:unsupported_option`. |
| `oi-<image-path>` | ⚠️ | An extension: the image is drawn centred and unscaled. The live CDN no longer accepts it; use `l-image`. |
| `ot-<text>`, `obg-<color>` | ❌ | Not implemented. |

### Misc

| Key | Status | Notes |
|---|---|---|
| `ik-s` | ✅ | The signature (handled by `Image.Plug.Provider.ImageKit.Signing`). |
| `ik-t` | ✅ | Used by signing; the verifier rejects after this unix-seconds timestamp. It must have 10 digits, as every time from 2001 to 2286 has. |
| `n-<name>` | ❌ | Named (server-side alias) transformations not modelled by the IR. Returns `:unsupported_option`. |
| `ar-<W>-<H>` (aspect-ratio shortcut) | ✅ | When given alongside exactly one of `w`/`h`, derives the other from the ratio. With both `w` and `h` already explicit, `ar-` is a no-operation. |
| `z-<n>` (zoom) | ⚠️ | Acts on the largest detected face when the optional [`:image_vision`](https://hex.pm/packages/image_vision) dependency is loaded. `0.0` keeps loose context, `1.0` tight-crops to the face bounding box. Without `:image_vision`, the option is parsed but does not affect the output (the regular thumbnail / `fo-` gravity flow still runs). |

## Behavioural differences

### Colour profiles

A source with an ICC colour profile of its own, such as a Display P3 photo from a phone or an Adobe RGB one from a camera, is converted to sRGB, and the response has no profile. ImageKit documents the same as its default. `cp-true`, which there adds an sRGB profile to the response, changes nothing here, as an image without a profile is shown as sRGB. A CMYK source is converted to sRGB too.

An UltraHDR photo keeps its gain map in a JPEG, so it stays bright on an HDR screen. The map follows resizes, crops and rotations, and is left out where it no longer fits the picture, such as after an overlay, or where the photo is converted to sRGB.

### EXIF orientation

Every source, and every overlay, is turned upright from its EXIF orientation before any transform runs, so sizes, crops and rotations apply to the picture as it is meant to be viewed. The output carries no orientation to apply again. ImageKit's documentation describes auto-rotation from the EXIF tag but does not say whether it is the default without `rt-auto`.

### Chained transforms

ImageKit chains transforms with `:`: `tr:w-400,h-200,cm-extract:w-200`. Each stage is applied to the result of the one before, so that URL extracts a 400×200 region and then scales it to 200×100. The pipeline keeps the stages apart, separated by `Image.Plug.Pipeline.Operations.Stage`, and orders the operations of each stage on their own. The output settings (`f-`, `q-`, `lo-`, `pr-`, `cs-`, `dpr-`) belong to the whole delivery, whichever stage carries them. A translucent `bg-` treats the image a stage starts from as ImageKit does: when that image has transparency, from `rt-` or `r-` in the stage before, `bg-` lies behind it. The results were checked against the live CDN for chained extracts, resizes, pads and rotations.

### Repeated parameters

When a stage repeats a parameter, the first one applies and the others are ignored, as on ImageKit: `w-100,w-200` is 100 wide. Each effect is a parameter of its own, so `e-grayscale,e-contrast` applies both, and `e-sharpen-5,e-sharpen-20` only the first.

### Order of effects

The order of the effects in a stage makes no difference, as on ImageKit. They are applied in this order: `e-grayscale`, `bl-`, `e-sharpen`, `o-`, the overlay, `e-contrast`, `e-usm`, `r-`. So `e-sharpen` and `e-usm` can be used together, and `e-contrast` and `e-usm` change the overlay as well as the image. To apply them in another order, put them in stages of their own: `e-usm-2-2-0.8-0.024:e-sharpen-5`.

### Image layers

A layer is an image drawn on the image: `l-image,i-logo.png,w-100,lx-N10,ly-N10,l-end` is 100 wide and stands 10 pixels from the right and the bottom. The parameters between `l-image` and `l-end` belong to the layer, and those outside them to the image. These rules were measured on the live CDN:

* **Transforms** — a layer takes the transforms of an image (sizes, crops, `rt-`, `fl-`, `b-`, `bg-`, `bl-`, `r-`, `o-`, the effects, and `:` chains), applied in the same order. `dpr-` in a layer is that layer's own, and one on the image does not scale its layers.

* **Trimming** — a layer is trimmed, as with `t-true`, unless it has `t-false`.

* **Position** — a layer is centred, or placed by `lfo-`. With any of `lx-`, `ly-`, `lxc-` and `lyc-`, `lfo-` is ignored and an axis with no offset starts at the left or the top. `lxc-` and `lyc-` place the middle of the layer, and `lap-` names the point the offsets are measured from. A layer is moved to stay inside the image.

* **Several layers** — of layers separated by commas, only the last is drawn. Separate them with `:` to draw them all.

* **Nested layers** — a layer may hold layers, three deep, each placed within the one that holds it.

A layer larger than the image is cut to it. ImageKit serves the original image instead, with no transforms.

### Path-prefix vs query-string

ImageKit accepts both `tr:w-200/sample.jpg` and `sample.jpg?tr=w-200`. The provider recognises both — and even accepts a mix (`tr:w-200/sample.jpg?tr=q-80` produces the merged set `w-200,q-80`). The component-side adapter only emits the path-prefix form (the documented default). Mixing is permitted on inbound for compatibility with hand-rolled URLs.

### Canonical-string for signing

The signature is the lowercase hex HMAC-SHA1, keyed with the private key, of the URL after the mount and endpoint, without its leading slash and without `ik-t` and `ik-s`, followed directly by the expiry. A URL with no `ik-t` is signed with the expiry `9999999999`. It is tested against the signed URLs of ImageKit's SDK.

### Animated sources

An animated GIF or WebP source keeps its animation when the response is GIF or WebP, and any other format is made from its first frame, as on the live CDN. Each frame runs the whole transformation; see [Animated sources](usage.html#animated-sources).

## Conformance summary

| Category | Conformance | Notes |
|---|---|---|
| URL forms | Full | Path-prefix, query-string, signed and chained-transform URLs all wire-compatible. |
| Sizing options (`w`/`h`/`c-`/`fo-`/`x`/`y`) | High | `c-at_max_enlarge` and `fo-auto` approximated. |
| Output format (`f-`, `q-`, `dpr-`, `lo-`, `pr-`, `cp-`) | High | A palette PNG holds about as many colours as the live CDN's on a photograph, but a few fewer on a logo (14 against 16 at the default quality), as the quantisers differ. |
| Effects (`bg-`/`bl-`/`e-sharpen`/`e-grayscale`/`e-contrast`/`e-usm`) | Medium | Common effects and `e-shadow` work; `e-gradient` and the AI-driven effects are not implemented. |
| Geometry (`rt-`/`fl-`/`b-`/`t-`/`r-`) | High | `rt-auto` adds nothing, as every image is turned upright. |
| Overlays (`l-image`) | Medium | Image layers work; text, video, solid blocks, layer modes and arithmetic are not implemented. |
| Signed URLs | Full | URLs signed by ImageKit's SDKs verify, and the reverse. |

## Reporting gaps

Open an issue at the project's GitHub. Include the request URL, the expected behaviour per ImageKit's docs (with a link), and the actual response.
