# Cloudinary conformance

This guide documents `image_plug`'s conformance to the [Cloudinary delivery URL grammar](https://cloudinary.com/documentation/transformation_reference) — what we implement, where we differ, and what we deliberately don't ship.

The reference is [Cloudinary's published transformation reference](https://cloudinary.com/documentation/transformation_reference). When this guide and Cloudinary's docs disagree, treat Cloudinary's docs as the contract and file an issue against `image_plug`.

## URL forms

| Form | Cloudinary | `image_plug` | Notes |
|---|---|---|---|
| `<host>/<account>/image/upload/<transforms>/<source>` (single stage) | ✅ | ✅ | The everyday delivery URL. Source resolved by the configured `Image.Plug.SourceResolver`. |
| `<host>/<account>/image/upload/<stage1>/<stage2>/<source>` (chained transforms) | ✅ | ✅ | Each stage is applied to the result of the one before, as Cloudinary does; see [Chained transforms](#chained-transforms). |
| `<host>/<account>/image/fetch/<transforms>/<https-url>` (web proxy) | ✅ | ✅ | Cloudinary accepts the absolute URL either fully percent-encoded or in the natural form (split across path segments); both work. Source kind is `:url`. |
| `<host>/<account>/image/upload/s--<sig>--/<transforms>/<source>` (signed) | ✅ | ✅ | The 32-character SHA-256 signature, which Cloudinary's SDKs write with `long_url_signature: true`. Their default 8-character signature is refused. |
| `<host>/<account>/image/upload/<transforms>/v<version>/<source>` | ✅ | ✅ | The version is dropped: it only tells Cloudinary's caches apart. |
| Eager / named / responsive transformations (`t_<name>`) | ✅ | ❌ | Server-side aliases; not modelled by the IR. Returns `:unsupported_option`. |
| Conditional transformations (`if_...`) | ✅ | ❌ | Not supported. |
| Video / raw resource types | ✅ | ❌ | We're an image server. `<resource-type>` is parsed but only `image` is exercised. |

## Provider configuration

```elixir
plug Image.Plug,
  provider: {Image.Plug.Provider.Cloudinary,
             mount: "",
             account: "demo",
             strict?: true,
             signing: %{keys: [secret], required?: true}},
  source_resolver: ...
```

* `:mount` — path prefix to strip before treating the rest as a Cloudinary URL. Defaults to `""` (root).

* `:account` — when set, asserts the URL's account segment matches this value (rejects mismatches with `:malformed_url`). When `nil` (default), any account segment is accepted and reported through the recogniser.

* `:strict?` — `true` (default) rejects unknown Cloudinary option keys with `:unknown_option`. `false` logs and ignores.

* `:signing` — `nil` or `%{keys: [...], required?: bool}`, the keys being Cloudinary API secrets.

## Option-key conformance

Every option Cloudinary documents in [the transformation reference](https://cloudinary.com/documentation/transformation_reference). ✅ = full conformance. ⚠️ = partial / behavioural difference. ❌ = not implemented.

### Sizing

| Key | Status | Notes |
|---|---|---|
| `w_<n>` | ✅ | Pixels, or with a decimal point a fraction of the image as the stage receives it: `w_0.5` is half the width and `w_1.0` all of it. Two decimals count and the size is rounded down, as on the live CDN. When `h_` is not given it takes the same fraction; a whole `h_` beside a relative `w_` is a multiple of the height. A negative side, even `w_-0`, is one pixel whatever `dpr_`, and so is the other side when it is not given, as on the live CDN. No side may be over 65,500 pixels. |
| `h_<n>` | ✅ | As `w_`, relative to the height. |
| `dpr_<n>` | ⚠️ | Any positive number, such as `1.5` or `2.0`, with the size rounded to whole pixels. Written as a decimal, even `dpr_1.0`, it makes `c_fit` and `c_limit` round each side of the box toward the image's own, up when reducing and down when enlarging, as on the live CDN, where `dpr_2` and other integers round to the nearest. There is no cap. `dpr_auto` is the client's `Sec-CH-DPR` hint, or its `DPR` hint, rounded up to a whole number and read as a decimal, and `1.0` without one; the response varies on both headers. The live CDN's `Content-DPR` response header is not sent. |
| `c_scale` | ✅ | Maps to `Resize{fit: :squeeze}` (force exact dims). It is also the default when no `c_` is given. |
| `c_fit` | ✅ | Maps to `Resize{fit: :contain}`. The side that follows from the aspect ratio is rounded and the image stretched to the rounded box, as on the live CDN, for `c_limit`, `c_mfit` and the pad modes too. |
| `c_limit` | ✅ | Maps to `Resize{fit: :scale_down}`. |
| `c_mfit` | ✅ | Maps to `Resize{fit: :scale_up}`: an image smaller than the box is enlarged to fit; one larger in either dimension is returned untouched. Matches live Cloudinary. |
| `c_fill` | ✅ | Maps to `Resize{fit: :cover}`. A reduction cuts the box's aspect ratio out of the image in whole pixels, the cut side and its offset rounded down (a point centres it, rounding half up), then scales the cut, as `c_lfill` and `c_thumb` do. With one side, the other is rounded and that box filled. Measured on the live CDN at 1 to 2 levels, its resampling. |
| `c_lfill` | ✅ | Maps to `Resize{fit: :crop}`: fills the box but never enlarges, so an image smaller than the box is returned at its size. |
| `c_crop` | ✅ | Maps to `Resize{fit: :extract}`: the region is cut out of the original without resizing, and cut short where it runs past an edge; nothing left is a 400. A missing side follows the image's aspect ratio. With no gravity or `g_north_west`, `x_`/`y_` are its top-left corner; with another compass gravity they move it in from the edges it names, or right and down where it is centred, and the region is first made no larger than the image less the offset. A negative offset counts from the top left whatever the gravity. A decimal in any of `w_`, `h_`, `x_` and `y_` makes all four relative to the image, to two decimals, so `x_1` is the whole width. `g_xy_center` centres it on `x_`/`y_`, and `g_auto` and `g_face` ignore them. Matches the live CDN in 44 measured cases. |
| `c_thumb` | ✅ | Maps to `Resize{fit: :cover}` (face-aware thumbnail when combined with `g_face`). |
| `c_pad` | ✅ | Maps to `Resize{fit: :pad}`. A spare pixel of padding goes to the top or left, as on the live CDN. |
| `c_fill_pad` | ⚠️ | Pads the whole image, as `c_pad` does. Cloudinary first crops away what it finds of little interest, so that there is less to pad. It needs `g_auto`, or is a 400, as on the live CDN. |
| `c_lpad` | ✅ | Maps to `Resize{fit: :pad_scale_down}`: fitted inside the box without enlarging, then padded to it. Matches live Cloudinary. |
| `c_mpad` | ✅ | Maps to `Resize{fit: :pad_unscaled}`: never scaled, padded to the box, with the canvas grown where the image is larger. Matches live Cloudinary. |
| `c_auto` / `c_auto_pad` | ❌ | Content-aware resizing is not implemented. Returns `:invalid_option`. |
| `c_imagga_crop` / `c_imagga_scale` | ⚠️ | Approximated as `:cover` / `:squeeze`; the AI-driven crop selection is not implemented. |
| `g_<position>` | ✅ | `north`, `south`, `east`, `west`, `north_east`, etc. → compass gravities. With `c_pad`, `c_lpad` and `c_mpad` they say which edges of the box the image is against. |
| `x_<n>` + `y_<n>` with padding | ✅ | Move the image in from the edges `g_` names, or right and down where it is centred. They may be negative, are not scaled by `dpr_`, and are relative to the image when the sides are. An image moved past an edge is clipped. Without relative sides, a decimal is an `:invalid_option`, where Cloudinary fails on the size. |
| A gravity that chooses what to keep | ✅ | With a size, `g_auto`, `g_face` and `g_xy_center` need `c_crop`, `c_fill`, `c_lfill`, `c_thumb` or `c_fill_pad`. With another mode, or none, they are a 400, as on the live CDN. |
| `g_face` / `g_faces` | ✅ | Face-aware crop via YuNet when the optional [`:image_vision`](https://hex.pm/packages/image_vision) dep is loaded; `c_crop` centres its region on the largest face. Where no face is found, or without it, north is used, or the fallback that follows: `g_face:center`, `g_face:north`, `g_face:xy_center` (the point `x_`/`y_` give) or `g_face:auto` with `g_auto`'s qualifiers. North wins over the others and `auto` over all, as on the live CDN, which matches in every case measured on an image with no face. `x_`/`y_` are otherwise ignored. `g_faces` keeps the largest face rather than all of them. |
| `g_auto` | ⚠️ | libvips' `:attention` saliency crop: the modes that resize crop there, and `c_crop` cuts its region there with `Image.smart_crop/3`. Cloudinary's own model picks other regions, and `c_thumb` zooms in. Every qualifier is taken: `subject` and `classic`, focal gravities such as `faces`, `no_faces`, `dog` or `dog_avoid`, one `aoi_<x>_<y>_<width>_<height>`, a thumb aggressiveness and `thirds_0`, in any order, and all are approximated the same way. Names are not checked against Cloudinary's models, which depend on the account; `custom`, a position, a negative number or a malformed `aoi_` is a 400, as live. |
| `g_<object>`, `g_adv_face` and the other add-on gravities | ❌ | Objects such as `g_cat` need Cloudinary's add-ons. They return `:invalid_option`. |
| `g_xy_center` + `x_<n>` + `y_<n>` | ✅ | Focal point in source pixels (integers), as Cloudinary takes it; the crop is centred on it. A missing `x_` or `y_` is 0, so without either the crop is at the top left, as live. As an extension, decimals in 0..1 are a focal point relative to the image, the crop again centred on it; Cloudinary takes them only for `c_crop`. `x` and `y` must use the same form. |

### Format / output

| Key | Status | Notes |
|---|---|---|
| `q_<n>[:<chroma>]` | ✅ | A fraction is dropped, and a value over 100, or below 0, is 100, as on the live CDN. `q_0` and a value below 1 keep the source's quality and write a baseline JPEG on the live CDN; we use the default quality (85), as libvips cannot read the quality of a JPEG. `<chroma>` is `444`, which keeps the colour of a JPEG whole, or `420`, `422` or `440`, which halve it (4:2:0). Without it a JPEG samples its colour as a JPEG source does, and keeps it whole from any other source, as on the live CDN. |
| `q_auto[:<level>][:<chroma>]` | ⚠️ | `<level>` is `best`, `good`, `eco`, `low` or `sensitive`, and `<chroma>` as for `q_<n>`; any other value is refused, as on the live CDN. All levels map to the encoder default (85) plus `compression: :fast`. Cloudinary's content-aware quality model, which also chooses the chroma sampling by the picture, is not implemented. |
| `f_jpg` / `f_jpe` / `f_jpeg` / `f_png` / `f_webp` / `f_avif` / `f_jxl` / `f_gif` | ✅ | Written in lower case; any other value is refused, as on the live CDN. `f_jxl` is JPEG XL whatever the `Accept` header names, where libvips has `libjxl`, and WebP where it has not. |
| `f_auto` | ✅ | JPEG XL, then AVIF, then WebP, when the `Accept` header names them and libvips can write them, as on the live CDN; never JPEG XL or AVIF for an animation. Without an `f_`, the image keeps the source's format, whatever the `Accept` header names. Cloudinary serves the original file when there are no transforms; we encode it again, which removes its metadata. |
| `f_jp2` | ❌ | We don't encode JPEG 2000. Returns `:invalid_option`. |
| `pg_<n>` | ✅ | One frame of an animated source: `pg_1` is the first and `pg_0` the last. See [Animated sources](#animated-sources). |
| `fl_strip_profile` | ✅ | Converts to sRGB by the colour profile of the source, and removes it. |
| `fl_force_strip` / `fl_preserve_transparency` | ⚠️ | Recognised and silently accepted (force-strip is implicit when `metadata=:none`; preserve-transparency is implicit on RGBA pipelines). |
| `fl_progressive` | ✅ | Bare, `:semi` and `:steep` make a progressive JPEG and `:none` a baseline one; the scan scripts of `:semi` and `:steep` are not reproduced. Without the flag a JPEG is progressive when it has more than 13,000 pixels with `q_auto` or no `q_`, and baseline with a numeric `q_`, as on Cloudinary. |
| `fl_lossy` | ✅ | Sets `Format.lossy = true`; threaded through to libvips on WebP (lossless = false), AVIF (lossless = false), and PNG (palette quantisation). |

### Effects

| Key | Status | Notes |
|---|---|---|
| `b_rgb:<hex>` / `b_<color>` | ✅ | Hex (`rgb:RRGGBB[AA]`) or named colour. Fills transparency, and the padding of `c_pad`, `c_lpad` and `c_mpad`, which is transparent without it (white in a JPEG), as Cloudinary does. Except with a padded resize it is filled in last, so it shows behind rounded corners, an opacity and a translucent border. A translucent colour stays translucent; in a JPEG it is opaque, or over white with a padded resize, as on the live CDN. `b_auto` is not supported. |
| `e_blur:<n>` | ✅ | A Gaussian blur of sigma `n / 100`, in pixels of the resized image, as on the live CDN. `0` and `1` do nothing, anything over `2000` is `2000`, and `e_blur` alone is `100`. |
| `e_sharpen:<n>` | ✅ | An unsharp mask with a Gaussian of sigma `n / 100`, as on the live CDN. `0` does nothing and anything over `2000` is `2000`. `e_sharpen` alone is its own mask, of sigma `1.5`, not the documented `100`. |
| `e_brightness:<n>` | ✅ | Multiplies the lightness of the colour in HSL by `1 + n/100`. `-99` is the least and `e_brightness` alone is `80`. |
| `e_saturation:<n>` | ✅ | Multiplies the saturation of the colour in HSL by `1 + n/100`. `e_saturation` alone is `80`. |
| `e_contrast:<n>` | ✅ | A sigmoid around the middle of each channel, described below. `-100..100`, and a number outside is the nearest end. The `level_<n>;type_<type>` form is not supported. |
| `e_gamma:<n>` | ✅ | `v ** (1 / (1 + n/100))` for a channel `v` from 0 to 1. `-50..150`, and a number outside is the nearest end. |
| `e_grayscale` / `e_greyscale` | ✅ | `Adjust{method: :luma, saturation: 0.0}`, the same grey as the live CDN. A colour profile is dropped, as there. |
| `e_sepia` / `e_sepia:<n>` | ✅ | ImageMagick's sepia tone at `<n>` percent (default `80`): a tone from the luma, a contrast stretch of the whole image and a sigmoid on its brightness, as on the live CDN. Any integer is taken; `0` and below are mostly yellow there too. Matches the live CDN to within a level on average. |
| `e_vignette` / `e_vignette:<n>` | ✅ | `0..100`, default 20; a number outside is the nearest end. Fades the image to transparency (white in a JPEG) along an ellipse inset by a tenth of each side, with a Gaussian edge of sigma `n / 2`, within about a level of the live CDN from `20` up. Cloudinary also makes what was already transparent show its hidden colour; we keep it transparent. |
| `e_pixelate` / `e_pixelate:<n>` | ✅ | `<n>` is the block size in pixels, up to `200` and multiplied by `dpr_`, as on the live CDN. `0` and below do nothing. Without a value a block is a tenth of the square root of the image's area, and at least `10`. Wraps `Image.pixelate/2`. |
| `e_pixelate_faces` / `e_pixelate_faces:<n>` | ⚠️ | Detects faces and pixelates only those regions when the optional [`:image_vision`](https://hex.pm/packages/image_vision) dependency is loaded. Without `:image_vision`, the operation silently no-operations (request still succeeds, image returned unchanged). `<n>` is as for `e_pixelate`, and without a value the blocks of each face are sized from its own box. |
| `e_cartoonify[:<line_strength>][:<color_reduction>\|bw]` | ✅ | `Image.cartoonify/2`, calibrated to the live CDN, which takes Cloudinary's numbers as they are: a mean difference of 9 to 19 levels in colour and 24 to 28 for `bw`, mostly where the outlines fall. Read as live reads it: each number by its leading digits and clamped to `0..100`, an empty line strength 50, a missing colour reduction 0.8 times the line strength (so `e_cartoonify` is `50:40`), and no value refused. |
| `e_replace_color:<to>[:<tolerance>[:<from>]]` | ⚠️ | Moves every pixel near `<from>` by the difference between the two colours, which keeps the shading, as the live CDN does. `<tolerance>` is 50 by default. Without `<from>` Cloudinary replaces a prominent colour of the image, and does not document which: ours is near it on most photos and another one on some, so name it for the same result. A tolerance that is not a number is a 400, where Cloudinary reads it as 0. Colours accept hex (`ffffff`), `rgb:RRGGBB` form, and CSS names. |
| `e_fade` / `e_fade:<n>` | ✅ | A video effect, which changes nothing in a still image, as on the live CDN. `<n>` is a whole number of either sign; anything else is refused. |
| `e_improve` / `e_auto_brightness` / `e_auto_color` / `e_auto_contrast` | ⚠️ | All four map to `Image.enhance/2`, a sensible-defaults stack of luminance equalisation + saturation boost + mild sharpen. Cloudinary's hosted versions are ML-driven; output is visually similar but not byte-identical. |
| `e_redeye` | ❌ | Returns `:unsupported_option`. |

The contrast is `(s(v) - s(0)) / (s(1) - s(0))` for a channel `v` from 0 to 1, where `s(v) = 1 / (1 + exp(n / 10 * (0.5 - v)))`. Below `0` it is the inverse of the curve for `-n`. All four work on the values as they are stored, as on the live CDN. See `Image.Plug.Pipeline.HslAdjust`.

### Geometry

| Key | Status | Notes |
|---|---|---|
| `a_<n>` | ✅ | Any whole angle, clockwise; a dot separates angles that are added, so `a_22.5` is 27 degrees, as on the live CDN; negative is counter-clockwise. Within a stage the image is rotated before it is resized, as Cloudinary does. Corners are transparent, white in a JPEG, or the colour of `b_`. |
| `a_ignore` | ✅ | Keeps the pixels as stored. Without it the image is turned upright from its EXIF orientation, as Cloudinary does by default. |
| `a_auto_right` / `a_auto_left` / `a_vflip` / `a_hflip` | ❌ | Compound rotation modes not implemented. |
| `bo_<W>px_solid_<color>` | ✅ | Uniform-width border in the colours of `b_`, or `transparent`, added around the image after its effects and scaled by `dpr_`, as on the live CDN. A translucent colour keeps its opacity, and the border follows the corners of `r_`, at the live radius. The border is drawn on a canvas of `b_`, so a translucent `b_` shows twice under the image and once under the border, as on the live CDN. Cloudinary leaves a faint translucent line between the border and a rounded corner; we do not. Per-side border not supported in Cloudinary's grammar. A fraction in `<W>` is dropped, and an odd pixel from a decimal `dpr_` goes to the left and top. |
| `e_trim[:<tolerance>][:<colour>]` | ✅ | Trims edges within `tolerance` percent (0–100, default 10) of the corner colour, or of a named or hex colour, on each channel. A colour name after a sign, an empty colour, `rgb` and `hsl` are black, and the colour ends at a further colon, as on the live CDN. Calibrated against live Cloudinary. Transparent edges are trimmed. In a chained URL the trim runs before the resize, wherever it is written. |
| `r_<n>` / `r_max` | ✅ | `n` is the corner radius in pixels, scaled by `dpr_` and at most half the shorter side; `r_max` cuts out the ellipse that fills the image, a circle for a square one. Within half a pixel of the live edge. A fraction in `<n>` is dropped. |
| `o_<n>` (opacity) | ✅ | `n` is `0..100` opacity percentage. Wraps `Image.multiply_alpha/2`; adds an opaque alpha band when missing. Decimals are kept. |

### Overlays

| Key | Status | Notes |
|---|---|---|
| `l_<public-id>` | ⚠️ | Single-layer base form supported; the public-id is resolved through the configured `SourceResolver` as a path. Composite overlay positioning (`g_`/`x_`/`y_` per-overlay) is not implemented. |
| `l_text:<font>:<text>` | ❌ | Text overlays not implemented. |
| `u_<public-id>` | ❌ | Underlays not implemented. |

### Misc

| Key | Status | Notes |
|---|---|---|
| `cs_srgb` / `cs_tinysrgb` / `cs_cmyk` / `cs_no_cmyk` | ✅ | Converts by the colour profile of the source, if it has one, and removes it. `cs_tinysrgb` and `cs_no_cmyk` both map to `:srgb` (Cloudinary's tinification is a product layer, not a libvips colorspace). |
| `cs_<other>` (Adobe RGB, custom ICC profiles) | ⚠️ | `Image.to_colorspace/3` (ICC-driven) shipped in `:image` 0.67 and the IR has `Operations.IccTransform{}` wired through the interpreter. URL parsers deliberately don't synthesise this operation — custom ICC paths shouldn't be URL-controllable. Compose `IccTransform` programmatically when needed. |
| `t_<name>` | ❌ | Named (server-side alias) transformations are not modelled by the IR. Returns `:unsupported_option`. |
| `if_<predicate>` | ❌ | Conditional transforms not implemented. |
| `vc_<codec>` / `ac_<codec>` / `br_<rate>` | ❌ | Video-only options. Returns `:unsupported_option`. |

## Behavioural differences

### Colour profiles

A source with an ICC colour profile of its own, such as a Display P3 photo from a phone or an Adobe RGB one from a camera, stays in its own colours, and its profile is written with it even when the rest of the metadata is removed. The live CDN does the same. A colour in the URL is written as it is, in the colours of the source. `cs_srgb`, `cs_tinysrgb` and `fl_strip_profile` convert to sRGB and remove the profile. A CMYK source is converted to sRGB. An overlay is converted to the colours of the image it is drawn on, where Cloudinary writes its values unconverted, so that its colours change.

An UltraHDR photo keeps its gain map in a JPEG, so it stays bright on an HDR screen. The map follows resizes, crops and rotations, and is left out where it no longer fits the picture, such as after an overlay.

### EXIF orientation

Every source, and every overlay, is turned upright from its EXIF orientation before any transform runs, so sizes, crops and rotations apply to the picture as it is meant to be viewed. The output carries no orientation to apply again. Cloudinary does the same by default; `a_ignore` turns it off.

### Where the source starts

A path segment is a transformation when each of its comma-separated parts is lowercase letters, an underscore and a value, and the source starts at the first segment that is not, as on Cloudinary. A folder such as `my_photos` is therefore read as a transformation and refused, there and here. Put a version before the folder, `v1/my_photos/cat.jpg`, as Cloudinary's SDKs do for every source in a folder. Cloudinary also reads a transformation written after a version, such as `v1/w_100/cat.jpg`; we take everything after a version as the source.

### Chained transforms

Cloudinary chains transforms with `/`: `c_crop,w_400,h_400/c_scale,w_200`. Each stage is applied to the result of the one before, so that URL crops a 400×400 region and then scales it to 200×200, and `e_sharpen/w_200/e_sharpen` sharpens at both resolutions. The pipeline keeps the stages apart, separated by `Image.Plug.Pipeline.Operations.Stage`, and orders the operations of each stage on their own. The output settings (`f_`, `q_`, `fl_`, `dpr_`) belong to the whole delivery, whichever stage carries them, except that `dpr_` also scales the stage it is in; without its own, a stage is scaled only if it is the last with a size, or comes after that. The results were checked against the live CDN for chained crops, scales, pads and rotations.

### Repeated parameters

When a component repeats a parameter, the last one applies and the others are ignored, as on Cloudinary. All effects are one parameter, `e_`, so `e_sepia,e_blur:400` is the blur alone, and `e_brightness:50,e_contrast:50` the contrast alone. Put each effect in a component of its own to apply them all: `e_sepia/e_blur:400`. An ignored value is not checked, so `w_0,w_100` is 100 wide. Flags (`fl_`) are the exception: they add up.

### Signed numbers

A number written with a plus sign, such as `w_+300` or `e_blur:+300`, is an `:invalid_option`, as Cloudinary refuses it. `e_contrast`, `e_replace_color`, `e_trim` and `e_cartoonify` read `+20` as 20, as on the live CDN.

### Canonical-string for signing

The signature is the SHA-256 digest of `<transforms>/<source><api_secret>`, in URL-safe base64 cut to 32 characters. The version and any query are left out, and the source is signed escaped as the SDKs escape it (`cat%402x.png`), however the URL writes it. It is tested against URLs signed by Cloudinary's SDK.

### Account segment is required

Cloudinary URLs always carry an account segment (`<host>/<account>/image/upload/...`) even when self-hosted. The provider requires it structurally; configuring `:account` lets the provider reject mismatches with `:malformed_url` rather than silently routing them through.

### `q_auto` doesn't auto-tune quality

Cloudinary's `q_auto` (and its variants `q_auto:eco`, `q_auto:good`, `q_auto:best`) selects an output quality based on image content analysis. The Image library doesn't expose a content-aware quality knob, so we leave the encoder default (85) in place and set `compression: :fast`. This produces sensible output but isn't byte-identical to Cloudinary's hosted result.

### Animated sources

An animated GIF or WebP source keeps its animation when the response is GIF or WebP, and any other format is made from its first frame, as on the live CDN. Each frame runs the whole transformation; see [Animated sources](usage.html#animated-sources). `pg_<n>` picks one frame as the live CDN does, measured on 2026-12-13: `pg_1` is the first, `pg_0` the last and `pg_-1` the one before it, a number past either end keeps the animation, and a still image refuses any frame but 1 with a 400. `f_auto` never picks AVIF for an animation, where the live CDN serves an animated AVIF to a browser that takes one.

## Conformance summary

| Category | Conformance | Notes |
|---|---|---|
| URL forms | High | Upload, fetch, signed and chained-transform URLs all wire-compatible. |
| Sizing options (`w`/`h`/`c_`/`g_`/`x_`/`y_`) | High | `c_imagga_*` and `g_auto:*` approximated. |
| Output format (`f_`, `q_`, `dpr_`) | High | `q_auto` doesn't auto-tune; `q_0` doesn't keep the source's quality. |
| Effects (`b_`/`e_blur`/`e_sharpen`/colour adjusts/`e_grayscale`/`e_replace_color`) | Medium | Common effects work, and `e_replace_color` with a `<from>` and `e_vignette` match the live CDN; `e_improve` and `e_auto_*` are approximated with `Image.enhance/2`, and `e_cartoonify` follows the live CDN within the placement of its outlines. |
| Geometry (`a_`/`bo_`/`r_`/`o_`) | Medium | `a_` takes any angle; `a_ignore` keeps the stored orientation; `r_` and `o_` match the live CDN; the compound modes (`a_hflip`, `a_vflip`, `a_auto_right`, `a_auto_left`) are not implemented. |
| Overlays (`l_`) | Partial | Base layer form only. |
| Colour-space (`cs_`) | High | Named colorspaces (`srgb`, `tinysrgb`, `cmyk`, `no_cmyk`) supported; arbitrary ICC profiles deferred. |
| Signed URLs | High | URLs signed by Cloudinary's SDKs with `long_url_signature: true` verify, and the reverse. The 8-character signature is refused. |

## Reporting gaps

Open an issue at the project's GitHub. Include the request URL, the expected behaviour per Cloudinary's docs (with a link), and the actual response.
