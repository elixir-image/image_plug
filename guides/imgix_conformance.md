# imgix conformance

This guide documents `image_plug`'s conformance to the [imgix URL grammar](https://docs.imgix.com/en/latest/apis/rendering) — what we implement, where we differ, and what we deliberately don't ship.

The reference is [imgix's published rendering API](https://docs.imgix.com/en/latest/apis/rendering). When this guide and imgix's docs disagree, treat imgix's docs as the contract and file an issue against `image_plug`.

## URL forms

| Form | imgix | `image_plug` | Notes |
|---|---|---|---|
| `<host>/<source-path>?<options>` (web folder) | ✅ | ✅ | Source path resolved by the configured `Image.Plug.SourceResolver`. |
| `<host>/<percent-encoded-https-url>?<options>` (web proxy) | ✅ | ✅ | Single percent-encoded path segment. Resolved by `SourceResolver.HTTP`. |
| Signed URLs (`?s=<hex>`) | ✅ | ✅ | MD5 of the secure URL token, path and query, as imgix and its SDKs sign. |
| URL templating / placeholders | ✅ | ❌ | Out of scope; that's a publishing-time feature, not a request-time one. |

## Provider configuration

```elixir
plug Image.Plug,
  provider: {Image.Plug.Provider.Imgix,
             mount: "",
             strict?: true,
             signing: %{keys: [secret], required?: true}},
  source_resolver: ...
```

* `:mount` — path prefix to strip before treating the rest as the source. Defaults to `""` (root). Most imgix deployments live at the root of their (sub)domain.

* `:strict?` — `true` (default) rejects an imgix parameter that isn't implemented, such as `txt`, with `:unsupported_option`, and a value that can't be read, such as `monochrome=xyz` or an unknown `crop`, with `:invalid_option`. `false` logs and ignores either parameter, as imgix ignores a value it can't read (measured for every parameter in this guide). Parameters that aren't imgix's, such as `?vsn=d` from Phoenix or `utm_source`, are ignored either way, as imgix does. So a misspelled name is ignored too.

* `:signing` — `nil` or `%{keys: [...], required?: bool}`, the keys being imgix secure URL tokens.

## Option-key conformance

Every option imgix documents in [the rendering reference](https://docs.imgix.com/en/latest/apis/rendering). ✅ = full conformance. ⚠️ = partial / behavioural difference. ❌ = not implemented.

### Sizing

| Key | Status | Notes |
|---|---|---|
| `w` | ✅ | Pixels above 1, or up to 1 a fraction of the image's width: `w=0.5` is half of it and `w=1` all of it, as on imgix. |
| `h` | ✅ | As `w`, relative to the height. |
| Sizes past 16384 | ✅ | As on the live CDN, a box with a side longer than 16384 pixels, counting `dpr` and the side that follows from the aspect ratio, is scaled down until that side is 16384, both sides by one factor: `w=200&h=20000` is a box of 163.84 by 16384, and `clip` fits the image in it at 164x123. `max_pixels` still refuses an output too large for it. |
| `dpr` | ✅ | Any positive number, such as `1.5`, with the size rounded to whole pixels, and at most 5, as on the live CDN. |
| `ch=dpr` | ✅ | A positive `DPR` request header, up to 8, is the density in place of `dpr`, as on the live CDN, which reads no `Sec-CH-DPR`. |
| `ch=width` | ✅ | A whole-number `Width` request header is the width in place of `w`, or of no size, but not of `h` alone, and is not scaled by `dpr`, as on the live CDN, which reads no `Sec-CH-Width`. `Width: 0` is ignored, where the live CDN serves 1x1. |
| `ch=save-data` | ✅ | A `Save-Data: on` request header is `auto=compress`, as on the live CDN. With any `ch` the response varies on the headers it names, in its order; other names are ignored. |
| `fit=clip` | ✅ | Maps to `Resize{fit: :contain}`. |
| `fit=clamp` | ✅ | The `fit=clip` result, centred in the box and filled to it by repeating its edge pixels, as imgix does (`crop` and `bg` do not apply). Matches the live CDN pixel for pixel. |
| `fit=crop` | ⚠️ | + `crop=` for position. The image is scaled to cover the box and the box cut from it, a spare half pixel going after it across the image and before it down the image, as imgix does. imgix resamples differently: of 20 crops measured on three images, 16 are 0.5 to 3.5 levels off the live CDN, and four are 4 to 8.2 off, where imgix cuts a pixel lower down the image or scales to a covering width a pixel narrower. |
| `fit=facearea` | ✅ | Face-aware crop via YuNet when the optional [`:image_vision`](https://hex.pm/packages/image_vision) dep is loaded. Where no face is found, or without it, it is `fit=crop` with its `crop`, as on the live CDN. |
| `fit=fill` | ✅ | Maps to `Resize{fit: :pad}`; combine with `bg=`. The image is rounded up to whole pixels, a spare row of padding goes above it and a spare column right of it, and `crop` does nothing, as on live imgix. Where the padding is at the sides, imgix repeats the last column of the image once or twice and we do not. |
| `fit=fillmax` | ✅ | Maps to `Resize{fit: :pad_scale_down}`: fitted inside the box without enlarging, then padded to it as `fit=fill` is. Matches live imgix. |
| `fit=max` | ✅ | Never upscale. |
| `fit=min` | ✅ | Maps to `Resize{fit: :aspect_crop}`: cropped to the requested aspect ratio and never enlarged, so an image smaller than the box gives the largest region of that ratio. |
| `fit=scale` | ✅ | Force exact dimensions. |
| `crop=top/bottom/left/right` | ✅ | Maps to compass gravities. |
| `crop=top,left` etc. | ✅ | A list, in any order and any case. `entropy` and `edges` win over the rest, then `focalpoint`, then the edges, of which `top` wins over `bottom` and `left` over `right`, as on the live CDN. A value imgix does not define is an `:invalid_option`, or ignored with `strict?: false`, as imgix ignores it. |
| `crop=faces` | ✅ | Face-aware crop when `:image_vision` is loaded. Where no face is found, or without it, the rest of the list applies (`crop=faces,top` is the top), or the centre, as on the live CDN. |
| `crop=entropy` / `edges` | ⚠️ | Both map to libvips' `:attention` saliency crop, which picks other regions than imgix. |
| `crop=focalpoint` + `fp-x` + `fp-y` | ✅ | 0..1 focal point; the crop is centred on it and clamped to the image, with 0.5 for one not given, as imgix does. A value outside 0..1 is at the nearest edge. |
| `fp-x` / `fp-y` without `crop=focalpoint` | ✅ | As on the live CDN, each places the crop by that fraction of the spare width or height, over any edge `crop=` names; the edge or the centre places the other axis, and `crop=faces` falls back to that place. A half pixel rounds back across the image and on down it. |

### Format / output

| Key | Status | Notes |
|---|---|---|
| `q` | ✅ | 1..100. |
| `fm=jpg` / `jpeg` / `pjpg` / `png` / `webp` / `avif` / `jxl` / `gif` | ✅ | Read in any case, and a value imgix does not know is ignored, as on the live CDN. `jxl` is JPEG XL where libvips has `libjxl`, and WebP where it has not. `pjpg` is a progressive JPEG. Any other JPEG is progressive when it has more than 16,384 pixels (128 × 128) and baseline otherwise, as on imgix. |
| `fm=jp2` / `jxr` / `json` / `blurhash` / `mp4` / `webm` | ❌ | Not encoded. Returns `:unsupported_option`. |
| `auto=format` | ✅ | AVIF, then WebP, when the `Accept` header names them, and otherwise the source's format. Never JPEG XL, as on the live CDN. Without it or `fm`, the image keeps the source's format, whatever the `Accept` header names. |
| `auto=compress` | ✅ | Quality 45 unless `q` is given, and a PNG is a JPEG when the image is opaque and a palette PNG otherwise, as on the live CDN. Its smaller sRGB profile is not written, and our JPEG tables differ from the CDN's at every quality. |
| `auto=enhance` | ⚠️ | Maps to `Image.enhance/2`, a sensible-defaults stack of luminance equalisation + saturation boost + mild sharpen. Imgix's hosted version is ML-driven; output is visually similar but not byte-identical. |
| `auto=redeye` | ❌ | Returns `:unsupported_option`. |
| `frame=1` | ✅ | The first frame of an animated source. Any other value is ignored. |

### Effects

| Key | Status | Notes |
|---|---|---|
| `bg` | ✅ | Hex `RGB`, `ARGB`, `RRGGBB` or `AARRGGBB` (alpha first, as imgix reads it), or a colour keyword. Fills transparency, and pads `fit=fill` and `fit=fillmax`. A translucent colour stays translucent, and is opaque in a JPEG, as on the live CDN. |
| `fill=solid` / `fill-color` | ✅ | `fill-color` pads `fit=fill` and `fit=fillmax`, ahead of `bg`, and the image is laid over the padding colour, so it fills the image's transparency too, as on the live CDN; `fill=solid` with no colour pads with transparency. With no colour at all imgix does not pad: `fill` acts as `clip` and `fillmax` as `max`. `fill=blur` and `fill=gen` are not supported. |
| `blur` | ✅ | A Gaussian blur of sigma `n / 10`, in pixels of the resized image, over linear light and with the image mirrored at its edges, as on the live CDN. Decimals are read, up to `6` does nothing, and anything over `2000` is `2000`. |
| `sharp` | ✅ | An unsharp mask of sigma `1.7` and amount `n / 50`, over linear light, as on the live CDN. Decimals are read, values over `100` sharpen further, and a negative value blurs (`sharp=-50` is a gaussian of sigma `1.7`), as they do there. |
| `bri` | ✅ | Adds `N` percent of the full range to each channel, after the contrast. |
| `con` | ✅ | Multiplies the distance of each channel from the middle by `1 + N/100`. |
| `sat` | ✅ | Multiplies the distance of each channel from the grey `0.2126 R + 0.7152 G + 0.0722 B` by `1 + N/100`. |
| `gam` | ✅ | Raises each channel, as light, to the power `3 ** log2(1 + N/100)`, so above `0` is darker. |
| `sepia` | ✅ | A tone from the luminance in Display P3, mixed in by the percentage in linear light, as on the live CDN. Decimals are read, over `100` goes further, and `0` or below does nothing. Within a level on average. |
| `monochrome=<color>` | ✅ | The colour, read in Apple's generic RGB, laid over the luminance in linear Display P3, as much as its alpha says (`80ff0000` is half). Applied after `gam` and before `sat`, `con`, `bri` and `sepia`, in one pass with them, as on the live CDN. Within a level on average. |
| `px` (pixelate) | ✅ | Block size in pixels, to a decimal, multiplied by `dpr`. A size over `100` is `100`, and `1` or less does nothing. As imgix does, the blocks are exactly that size from the top left, padding included, the last ones cut off at the right and bottom, and each takes the colour between the pixels at the centre of its full size, kept within the image. The edges of blocks of a decimal size may fall a pixel from imgix's. |

`gam` applies first, then `sat`, `con` and `bri`, whatever their order in the URL, on the values of the image in the Display P3 colour space, as on the live CDN. Decimals are read, and a number outside `-100..100` goes on along the same line, as it does there. See `Image.Plug.Pipeline.DisplayP3Adjust`.

### Geometry

| Key | Status | Notes |
|---|---|---|
| `flip=h/v/hv` | ✅ | |
| `rot` | ✅ | Any angle, counter-clockwise. The image keeps its frame and is zoomed so no corner shows, as imgix does. Padding is added after it. |
| `orient` / `or` (EXIF orientation override) | ✅ | `1..8` per the EXIF orientation enumeration, or `90`, `180`, `270`. Replaces the image's own orientation before it is turned upright, as imgix does. |
| `trim=auto` | ⚠️ | Maps to `Trim{mode: :border}`, trimming edges matching the top-left pixel. `trimmd` and `trimsd` are refused with `:unsupported_option`. |
| `trim=color` + `trimcolor` | ⚠️ | Trims edges matching `trimcolor` (or the top-left pixel without it). `trimtol` is refused with `:unsupported_option`, so the tolerance is always 10 per channel. |
| `border=W,<color>` | ✅ | Uniform-width border in the colours of `bg`, drawn over the edges of the image, which keeps its size, after its effects and scaled by `dpr`, as imgix does. A translucent colour is blended as light. Fractional and relative widths, and the forms imgix reads without a comma, are described under "Border" below. Per-side border not supported in imgix's grammar. |

### Overlays

| Key | Status | Notes |
|---|---|---|
| `mark` (overlay URL) | ✅ | Resolved through the configured `SourceResolver`. If your deployment doesn't include `:url` resolution, `mark=https://...` errors with `:invalid_option`. Drawn bottom-right, 5 pixels from the edges, by default. `mark[1]` to `mark[3]` are further layers, each with its own indexed styles (`mark-w[1]`). `mark-base` prefixes a relative `mark`. |
| `mark-w`, `mark-h`, `mark-scale`, `mark-fit` | ✅ | Pixels, or a decimal fraction of the base less `mark-pad` on both sides; `mark-scale` is a percentage of the base width less one pad. `mark-fit` is `clip`, `crop`, `max` or `scale`. Measured on the live CDN; a few sizes differ by one pixel in rounding. |
| `mark-align`, `mark-pad`, `mark-x`, `mark-y`, `mark-anchor` | ✅ | Alignment and padding (pixels or a fraction of the base) as imgix does; `mark-x` / `mark-y` place the anchor point and replace their axis's alignment. Measured on the live CDN. |
| `mark-alpha`, `mark-rot` | ✅ | Opacity 0–100; rotation counter-clockwise at any angle, with transparent corners. |
| `mark-tile=grid` | ✅ | Tiled `mark-pad` apart, as imgix lays out its default grid. imgix's own tiling with an explicit alignment is inconsistent (`bottom,right` draws one tile), so the alignment is not applied to tiles. |
| `mark-if-min-width`, `mark-if-min-height` | ✅ | The mark is drawn only on a base at least this size. |
| Unhyphenated spellings (`markalign`, `markpad`, …) | ✅ | The same parameters. |

### Misc

| Key | Status | Notes |
|---|---|---|
| `cs=srgb` / `cs=tinysrgb` / `cs=strip` / `cs=cmyk` | ✅ | Wraps `Image.to_colorspace/2`. Converts by the colour profile of the source, if it has one, and removes it. All four give sRGB, `cmyk` included, as on the live CDN. Read in any case, and a value imgix does not know is ignored, as live. |
| `cs=adobergb1998` / `cs=rgb` | ✅ | Convert to Adobe RGB (1998) and to Apple's Generic RGB and embed the profile, as on the live CDN. The profiles are `image`'s own compatible ones, so the pixels match live and the profile bytes differ. |
| `expires` | ✅ | Used by signing; the verifier rejects after this unix-seconds timestamp. |
| `s` | ✅ | The signature. |
| `ixlib` / `ixid` | ✅ | imgix client-identification keys. Recognised and silently ignored. |
| Other names (`width`, `height`, `f`, `fillcolor`, `mono`, `trim-color`, `m`, `mw`, …) | ✅ | Every name imgix has for a supported parameter. If both names are given, the usual one counts. |

## Behavioural differences

### Numbers

imgix reads most numbers as C's `strtod` does, and so does image_plug for `w`, `h`, `q`, `rot`, `blur`, `bri`, `gam`, `sat`, `px`, `sepia`, `fp-x` and `fp-y`: spaces around the number, a sign, an exponent and hexadecimal are all read, so `w=1e2`, `w=0x64`, `w=%2B100` and `w=100.` are each `w=100`. A number past 999,999,999 is read as that, and one that is not finite, such as `1e400` or `Infinity`, is not read. The live CDN reads some numbers in ways image_plug does not follow: `sharp` and `con` read `%2B50` and `0x32` as something other than 50, a negative `sat` reads `-5e1` as something other than -50, and `dpr` and the `monochrome` intensity ignore an exponent. image_plug refuses those forms, or ignores them with `strict?: false`.

### Border

image_plug reads `border` as the live CDN does. With a comma, `border=W,COLOR` takes a width in pixels, which may have a fraction: `border=10.5,red` covers the eleventh pixel in from each edge half way, blended as light, and a corner pixel takes the larger of its two shares. A width written with a decimal point and no more than 1 is a fraction of the image's shorter side, so `border=0.25,red` on a 200x150 image is 37.5 pixels, while `border=1,red` is one pixel. Without a comma, the width is the whole number at the start, any one character follows it, and the rest is the colour: `border=10xFF0000` is `border=10,FF0000`, and `border=1e2` is a one-pixel border of colour `2`. A colour of letters and digits that is not a name or a hexadecimal colour is black. On a photo with a colour profile of its own, such as Adobe RGB, the colour is written in that profile less what it has below zero in Display P3, as imgix draws it, so `00FF00` is the green of Display P3, `#65fe00` in Adobe RGB. A width of 0, a colour with any other character, an empty colour, or more than one comma draws no border: image_plug refuses those, or ignores them with `strict?: false`.

### Colour profiles

A source with an ICC colour profile of its own, such as a Display P3 photo from a phone or an Adobe RGB one from a camera, stays in its own colours, and its profile is written with it even when the rest of the metadata is removed. The live CDN does the same. A colour in the URL is written as it is, in the colours of the source. `cs=srgb` and `cs=strip` convert to sRGB and remove the profile. imgix writes an sRGB profile for `cs=srgb`, which shows the same colours. A CMYK source is converted to sRGB, and an overlay to the colours of the image it is drawn on.

An UltraHDR photo keeps its gain map in a JPEG, so it stays bright on an HDR screen. The map follows resizes, crops and rotations, and is left out where it no longer fits the picture, such as after an overlay.

### EXIF orientation

Every source, and every overlay, is turned upright from its EXIF orientation before any transform runs, so sizes, crops and rotations apply to the picture as it is meant to be viewed. The output carries no orientation to apply again. imgix does the same; `orient` replaces the orientation it uses.

### Canonical-string for signing

The signature is the lowercase hex MD5 digest of `<token><path>?<query>`, with the path and query as they stand in the URL and without `s`; with no query there is no `?`. The path includes any `:mount`. It is tested against imgix's published examples and URLs signed by its SDK.

### Multi-value `auto`

`auto=format,compress` is two effects in one parameter. The parser splits on `,` before per-effect dispatch. If any one effect is unsupported (`auto=redeye` for example) the whole parameter errors with `:unsupported_option` naming the offending sub-value.

### `crop=` requires `fit=crop` to take effect

imgix documents that `crop=` is only honoured when `fit=crop` (or `fit=facearea`) is set. The provider doesn't enforce this — `crop=top` without `fit=` parses cleanly and the gravity is recorded on the Resize operation. If no resize happens (no `w`/`h`), the gravity is moot. Behaviour matches imgix's: silently ignored.

### Animated sources

An animated GIF or WebP source keeps its animation when the response is GIF or WebP, and any other format is made from its first frame, as on the live CDN. Each frame runs the whole transformation; see [Animated sources](usage.html#animated-sources). `frame=1` serves the first frame; imgix documents no other value, and any other is ignored.

## Conformance summary

| Category | Conformance | Notes |
|---|---|---|
| URL forms | Full | Web folder + web proxy + signed. |
| Sizing options (`w`/`h`/`fit`/`crop`/`fp-x`/`fp-y`) | High | Every documented fit mode. |
| Output format (`fm`, `auto=format`) | High | `auto=enhance` approximated with `Image.enhance/2`; `fm=jp2`, `jxr`, `json`, `blurhash`, `mp4` and `webm` not encoded. |
| Effects (`bg`/`blur`/`sharp`/colour adjusts/`monochrome`/`sepia`) | High | Measured against the live CDN. |
| Geometry (`flip`/`rot`/`trim`/`border`) | High | `rot` takes any angle. |
| Overlays (`mark*`) | High | Every documented watermark parameter, measured on the live CDN; tiling with an explicit alignment follows imgix's default grid. |
| Colour-space (`cs`) | High | Every value imgix takes: `srgb`, `tinysrgb`, `strip`, `cmyk`, `adobergb1998` and `rgb`. |
| Signed URLs | Full | URLs signed by imgix's SDKs verify, and the reverse. |

## Reporting gaps

Open an issue at the project's GitHub. Include the request URL, the expected behaviour per imgix's docs (with a link), and the actual response.
