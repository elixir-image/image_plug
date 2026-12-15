# Changelog

All notable changes to this project will be documented in this file. See [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [v0.6.0] — 2026-12-15

### Added

* JPEG XL output: `Format` takes `type: :jxl`, written where libvips has `libjxl` (`Capabilities.jxl_write?/0`) and served as WebP, tagged `jxl->webp`, where it does not. Requires `image ~> 1.3`.

* Cloudinary `f_jxl` and imgix `fm=jxl` write JPEG XL, and Cloudinary `f_auto` prefers it to AVIF and WebP when the `Accept` header names it, as the live CDNs do. `Format` has `:auto_types`, the types `:auto` chooses from.

### Changed

* The face-aware guide adds `:exla` and `config :nx, default_backend: EXLA.Backend`, which `image_vision` 0.7 no longer brings; without them a face detection pass takes about 400 ms instead of 30 ms.

### Fixed

* An AVIF or GIF output that libvips cannot write has the ETag of the WebP or PNG it is served as, so servers with different libvips builds never share an ETag for different bodies.

## [v0.5.0] — 2026-12-14

### Breaking changes

* `Image.Plug.Pipeline.Ops` is `Image.Plug.Pipeline.Operations`, the `:ops` of `Image.Plug.Pipeline` and `Draw.Layer` is `:operations`, and its `op` type is `operation`. `Resize`'s `:pad_x`, `:pad_y` and `place_padding/2` are `:x_position`, `:y_position` and `place/2`.

* Cloudinary `e_` is one parameter, as on the live CDN, so of several in a component only the last applies. Write `e_sepia/e_blur:400`, not `e_sepia,e_blur:400`, for both.

* imgix, ImageKit and Cloudinary signatures are those of the vendors, so URLs signed by their SDKs verify and URLs signed by earlier versions of image_plug or image_components do not. Upgrade both together and sign stored URLs again.

* ImageKit `x-`/`y-` decimals are pixels, as on the live CDN, not the fraction of the slack: `cm-extract` rounds them half up, and a crop that resizes refuses them, as the live CDN fails such a request.

* The seeded `"public"` variant needs a signature when signing is required. Store it with `never_require_signed_urls?: true` to serve it unsigned.

* With no format in the URL, `/cdn-cgi/image/`, imgix and Cloudinary images keep the source's format, as on the live CDNs, instead of being negotiated from `Accept`. Ask for `format=auto`, `auto=format` or `f_auto` to negotiate.

### Added

* imgix `ch=dpr`, `ch=width` and `ch=save-data`, and ImageKit `dpr-auto` and `Save-Data`, read the client's hints as the live CDNs do, and the response varies on them. `Format` has a `:compress_png` for imgix `auto=compress`.

* Cloudinary `dpr_auto` is the client's `Sec-CH-DPR` or `DPR` hint rounded up, as on the live CDN, and the response varies on both. `Pipeline` has a `:vary` field for the headers a provider reads.

* imgix `strict?: false` ignores a parameter whose value cannot be read, such as `monochrome=xyz` or an unknown `crop`, as the live CDN does, and logs it; `strict?: true`, the default, still refuses it.

* Requests that scale the whole image down, or cover a box and cut it at a compass gravity or a relative point, open a JPEG or WebP source shrunk, as libvips `thumbnail` does, for less time and memory. ImageKit now matches the live CDN exactly on many sizes; resolvers receive the factor as `shrink:`.

* Animated GIF and WebP sources stay animated in GIF and WebP output on every provider, each frame running the whole URL; other formats get the first frame.

* Cloudinary `pg_<n>`, imgix `frame=1` and Cloudflare `anim=false` serve one frame, as the live CDNs do. Resolvers receive `pages: :all` when the response may animate.

* imgix `cs=adobergb1998` and `cs=rgb` convert to Adobe RGB (1998) and Apple Generic RGB and embed the profile, with the compatible profiles of `image`.

* `Image.Plug.Provider` has an optional `c:Image.Plug.Provider.response_headers/2`, whose headers go on every response to a request the provider recognised. IIIF uses it for CORS and its profile `Link`, and answers `OPTIONS` as a CORS preflight.

* `Resize` `largest?: true` sizes the image as large as `:max_pixels` and the output format allow, for IIIF `max` and `^max`; `Crop` `units: :square` cuts the largest centred square, and `Operations.Threshold` turns an image black and white.

* `Resize` `:face_fallback` — the gravity used in place of `:face` where no face is found or `:image_vision` is not loaded, set by each provider to what its CDN uses. Cloudinary `c_crop,g_face` centres its region on the largest face.

* `Image.Plug.Pipeline.Operations.Pixelate` and `PixelateFaces` take `scale: {:auto, ratio}`, which sizes the blocks from the image or the face.

* `Image.Plug.Renderer.load/2` runs a source load in a task, within a deadline and without a render slot.

* `Image.Plug.SourceFormat.ensure_readable/1` checks that an opened image can be decoded, and `SourceResolver.File` and `HTTP` take `:fail_on` to set how damaged a source may be.

* `Image.Plug.Pipeline.Operations.Resize` takes sides relative to the image (`{:relative, fraction, :nearest | :down}`), a side as a ratio of the other, and a decimal `:dpr`.

* `Operations.Format` gains the `:source` type, `Image.Plug.Pipeline.Encoder` gains `source_format/1`, and `Image.Plug.Capabilities` gains `gif_write?/0`.

* `Image.Plug.Pipeline.Operations.Draw.Layer` gains `:margin`, `:anchor`, `:min_base`, `repeat: :grid`, any-angle `:rotate`, and fractional sizes and offsets resolved against the base.

* `:scale_up`, `:pad_scale_down` and `:pad_unscaled` fits serve Cloudflare `scale-up`, Cloudinary `c_mfit`, `c_lpad` and `c_mpad`, and imgix `fillmax`, at the sizes the live CDNs produce.

* Cloudinary `e_trim[:<tolerance>][:<colour>]` and ImageKit `t-true`/`t-<n>`/`t-false` trim borders, with tolerances calibrated against the live CDNs.

* Cloudinary `a_`, ImageKit `rt-` (with `N` for counter-clockwise) and imgix `rot` (counter-clockwise, zoomed to keep the frame) take any angle. Exposed corners are transparent.

* `c:Image.Plug.SourceResolver.etag_seed/2`, an optional callback that identifies a source without decoding it, implemented by the File, HTTP and Composite resolvers. `Image.Plug.Cache.rendering_version/0` names the library versions the ETag covers.

* ImageKit image layers: `l-image,i-<path>,…,l-end`, with transforms, a position and nested layers, as on the live CDN. Also `r-` (rounded corners), `o-` (opacity) and `fl-` (flip).

* `Image.Plug.Pipeline.Operations.Draw.Layer` gains `:ops`, a pipeline run on the layer, and `{:inside, across, down}` positions. `Operations.Rounded` gains `:circle`, and `Operations.Resize` gains `:clear_padding?`.

* `Image.Plug.Pipeline.Operations.Equalize` stretches the lightness of an image to the full range.

* `Image.Plug.Pipeline.Operations.Adjust` gains `:method`. `:encoded`, `:display_p3` and `:hsl` apply the strengths as Cloudflare, imgix and Cloudinary do.

* `Image.Plug.Pipeline.Operations.ReplaceColor` gains `:method`. `:shift` keeps the shading of the colour it replaces, and `:paint`, the default, does not.

* `Image.Plug.Pipeline.Operations.Format` gains `:color_profile`, `:srgb` or `:keep`. Cloudinary `fl_strip_profile` and ImageKit `cp-true` and `cp-false` are accepted.

* `Image.Plug.Pipeline.Chain.reduce/5` threads an accumulator through the operations, and `Operations.Stage` has `group?:` for the boundaries between groups of one stage of a URL.

### Changed

* The middle of a centred crop with an odd margin rounds up, as on ImageKit and Cloudflare, so the crop can move by a pixel.

* On ImageKit the first of a repeated option applies, not the last. On Cloudinary and Cloudflare a value that a later one replaces is no longer checked, so `w_0,w_100` is not a 400.

* A Cloudflare size with no `fit`, on the image or a `draw=` layer, is `scale-down` (never enlarged), Cloudflare's documented default, instead of `contain`.

* A Cloudinary size with no `c_` is `c_scale`, Cloudinary's default: both dimensions stretch to them (`:squeeze`) instead of fitting inside (`:contain`).

* ImageKit crop modes (`extract`, `pad_resize`, `pad_extract`) are read only under `cm-` and crop strategies only under `c-`, as ImageKit reads them; `c-extract` and the other pairings, accepted before, are now refused.

* Requires Image 1.1 (`{:image, "~> 1.1"}`) for `Image.from_req_stream_with_response/2` and `Image.stream/2`.

* Declares `image_vision ~> 0.6` as an optional dependency and handles its `{:ok, faces}` returns in `Image.Plug.FaceAware`.

* Requires `plug ~> 1.20`, `vix ~> 0.45`, which fixes a VM crash under concurrent streamed saves, `telemetry ~> 1.4` and, when the HTTP resolver is used, `req ~> 0.7`, the versions the suite runs against.

### Fixed

* A render or a source load that fails as soon as it starts is reported with its own reason, not as "no process": the task now waits until the caller monitors it.

* A number too large for a float in a URL, such as 400 nines, is refused with a 400 on Elixir 1.17 to 1.19 too, where `Float.parse/1` raised; `Image.Plug.Provider.Number.parse_finite_float/1` reads it on every version.

* ImageKit writes a PNG as a palette unless `lo-true` is given, with fewer colours at a lower quality, as on the live CDN. `Format` has a `:palette_quality` for it.

* imgix `auto=compress` writes quality 45 unless `q` is given, and a PNG as a JPEG when opaque and as a palette PNG otherwise, as on the live CDN.

* imgix `dpr` is at most 5, and ImageKit `dpr-` takes 0.1 to 5 and ignores any other number, as on the live CDNs, instead of capping both at 3.

* Cloudinary `dpr_` has no cap of 3, and no side may be over 65,500 pixels in any format, as on the live CDN. `Operations.Format` has a `:max_side` for it.

* Cloudinary negative `w_` and `h_` are one pixel whatever the density, and `q_0` writes a baseline JPEG, as on the live CDN.

* Cloudinary `e_trim` reads a colour name after a sign, an empty colour, `rgb` and `hsl` as black, as the live CDN does.

* Cloudinary `e_fade` changes nothing in a still image and takes a whole number of either sign, as on the live CDN, instead of fading the bottom edge.

* imgix `px` makes blocks of exactly the size from the top left, each the colour at its centre, as the live CDN does. `Operations.Pixelate` has a `:method`, `:average` or `:center`.

* imgix `border` on a photo with a wide colour profile is drawn in the gamut of Display P3, as the live CDN does. `Operations.Border` has a `:gamut`.

* imgix `border` is read and drawn as the live CDN does: a fractional width covers its edge pixel in proportion, up to 1 with a decimal point it is a fraction of the shorter side, and an unreadable colour is black. `Operations.Border` widths may be fractional or `{:relative, fraction}`.

* imgix scales a box with a side past 16384 pixels down to 16384, both sides by one factor, as the live CDN does, so `w=200&h=20000` is 164x123. `Operations.Resize` has a `:max_side` field for it.

* imgix `sharp` takes a negative value, which blurs as on the live CDN: `sharp=-50` is a gaussian of sigma 1.7. It needs the negative `:amount` of `Image.unsharp_mask/2`.

* imgix `fp-x` and `fp-y` place a crop by the fraction of the slack without `crop=focalpoint`, take 0.5 when one is missing, and are clamped to 0..1, as the live CDN does. A crop placed by a point rounds a half pixel as live does.

* imgix numbers are read as the live CDN reads them, as C's `strtod` does: `w=1e2`, `w=0x64` and `w=+100` are `w=100`, for the sizes, `q`, `rot`, `blur`, `bri`, `gam`, `sat`, `px`, `sepia` and the focal point.

* A background on an opaque JPEG or WebP no longer stops it opening shrunk, so imgix `bg`, ImageKit `bg-` and Cloudinary `b_` leave an opaque photo as it is without them, as the live CDNs do.

* ImageKit places each axis of a crop on its own, so `x-10,yc-200` is served instead of refused, and a `cm-extract` box centred by `xc`/`yc` past the right or bottom edge is cut short there, as the live CDN does.

* Cloudinary refuses a number written with a plus sign (`w_+300`, `a_+90`, `e_blur:+300`), as the live CDN does; `e_contrast`, `e_replace_color`, `e_trim` and `e_cartoonify` still read it.

* Cloudinary `c_fit` and `c_limit` with a `dpr_` written as a decimal, such as `dpr_1.0` or `dpr_1.37`, round each side of the box toward the image, as the live CDN does, instead of coming out a pixel off.

* ImageKit `r-` past half the shorter side makes elliptical corners, each radius reduced to half its own side, and fits its arcs to the radius as given, as the live CDN does. This needs `Image.rounded/2` with `radius: {x_radius, y_radius}`.

* ImageKit `r-` cuts the square for a circle only past half the longer side, centred rounding down, and with `b-` cuts the bordered image back to the size asked for from its top-left corner, as the live CDN does. `Operations.Rounded` gains `:cut`.

* ImageKit `bg-` and `b-` read colours as the live CDN does: the opacity of `RRGGBBnn` as far as `nn` are digits, names in lower case only, and anything after six hex digits ignored. A colour that cannot be read leaves `bg-` out and draws `b-` black, and a `b-` that cannot be read is left out, where both were refused.

* Cloudinary JPEGs sample their colour as the source JPEG does, and whole from any other source, as the live CDN does; `q_` takes a `:444`, `:420`, `:422` or `:440` chroma and refuses an unknown `q_auto` level. `Operations.Format` gains `chroma_subsampling: :source`.

* Cloudinary `q_` drops a fraction, reads a value over 100 or below 0 as 100, and takes `q_0` as the live CDN does.

* ImageKit translucent `bg-` colours the padding and the `rt-` corners of an opaque image itself, the corners and the grey padding of a turned image divided by its opacity, and lies behind an image with transparency, or a stage that starts from one, under its border and without `e-grayscale` greying it, as the live CDN does. `Operations.Background` gains `:opaque_fill`.

* Cloudinary `bo_` with a translucent `b_` lays `b_` twice under the image and its padding and once under the border, as the live CDN does; it was once everywhere.

* Cloudinary `e_cartoonify` renders with `Image.cartoonify/2` and reads `[:<line_strength>][:<color_reduction>|bw]` as the live CDN does, where it only posterized and refused most values.

* `Operations.Posterize` with 256 levels quantises a 16-bit image as `Image.posterize/2` does, where it was skipped as a no-op, which it is only for 8-bit.

* imgix `cs=tinysrgb` converts to sRGB, `cs=cmyk` gives sRGB rather than CMYK, `cs` is read in any case and an unknown value is ignored, as on the live CDN.

* imgix `fm=gif` and Cloudinary `f_gif` encode a GIF, as the live CDNs do. imgix reads `fm` in any case and ignores an unknown value, and ImageKit ignores an `f-` it does not encode, `f-gif` among them, as theirs do.

* A crop centred on a point given in pixels, such as Cloudinary `g_xy_center` with `x_` and `y_` and the point `g_face` falls back to, is placed exactly, where it could be a pixel off.

* imgix `fit=fill` and `fit=fillmax` lay the image over the padding colour, so `fill-color` fills its transparency too, ahead of `bg`, as the live CDN does.

* Cloudflare encodes `format=webp` and `format=avif` only for a request that accepts them, and a URL with no format, or a format the request does not accept, as PNG with an alpha band and JPEG without, as the live CDN does. `Operations.Format` gains the `:png_or_jpeg` type and the `:unaccepted` field.

* Cloudflare `fit=pad` enlarges a small image to fill the box, as the live CDN does, though Cloudflare documents that it does not.

* Cloudflare `fit=pad` to a box puts a transparent image on white when no `background` is given, as the live CDN does, rather than keeping its transparency inside white padding.

* imgix `fit=crop` puts a spare half pixel after the box across the image, as imgix does, up to 9 levels nearer the live CDN. `Resize` positions gain `:center_down`, and a `:cover` or `:crop` placed by a compass gravity follows `:x_position` and `:y_position`.

* Cloudflare `fit=cover` and `fit=crop` round the covered side down, as its other fits do, so the box is cut a pixel nearer the live CDN, up to 4 levels closer.

* Cloudinary works out its boxes in whole pixels: fits stretch to the rounded box, and a reducing `c_fill`, `c_lfill` or `c_thumb` cuts whole pixels before it scales, up to 12 levels nearer the live CDN. `Resize` gains `:whole_pixels?`.

* JPEGs are progressive where each CDN makes them so: imgix `fm=pjpg` always (it was baseline), and above 16,384 pixels on imgix, from 22,500 on Cloudflare and above 13,000 on Cloudinary unless `q_` is a number, which also takes `fl_progressive:none`, `:semi` and `:steep`.

* IIIF info.json lists only what the server does: formats the parser takes, `maxArea`, and the qualities and features beyond Level 2. Its `id` drops the query, and it is plain JSON when asked for.

* IIIF `bitonal` is black and white (it was 0 and 128), and `square` the centred square, not the whole image; a region outside the image, a size under a pixel, and a signed or exponent number are a 400; `max` and `^max` honour `maxArea`.

* A face crop with no face found, or without `:image_vision`, takes each CDN's fallback rather than a saliency crop: the centre for Cloudflare and ImageKit, the rest of `crop` for imgix, and north or the gravity after `g_face` for Cloudinary.

* Cloudinary takes `g_face:center`, `g_face:auto`, `g_face:xy_center` and `g_auto`'s qualifiers, and `g_xy_center` without `x_`/`y_` is the top left. imgix takes a `crop` list in any order and case, and `fit=facearea` is face-aware.

* Cloudinary `c_crop,g_auto`, ImageKit `cm-extract` and `cm-pad_extract` with `fo-auto`, and `:aspect_crop` with `:auto` cut their region where `Image.smart_crop/3` finds the most interest, not at the centre.

* Cloudflare `border` refuses a value outside its `color`, `width` and per-side fields, each given once as `key=value`, where it drew no border or ignored the rest. An empty `border=` is ignored, as on the live CDN.

* `:request_timeout` is enforced on a response to a slow client, which could hold a render slot for as long as it kept reading. The slot is freed when the time runs out.

* A URL with many stages or layers, or a few costly effects on a transparent image, no longer ends the Erlang VM. The image is computed into memory every few steps, or refused with a 413 if it is over `:max_pixels`.

* A JPEG made from an UltraHDR photo keeps its gain map with the default `metadata` setting as well. A border or a colour drawn over the photo no longer glows on an HDR screen.

* A translucent background colour leaves the image translucent instead of filling it with the opaque colour, also behind an overlay. A JPEG gets what each live CDN makes of it.

* ImageKit `bg-` colours the corners of `rt-`, as on the live CDN. They were transparent, or white in a JPEG.

* Cloudinary `e_grayscale` and ImageKit `e-grayscale` give the same grey as the live CDNs, and ImageKit's grey includes the border and the padding.

* Cloudinary `e_sepia` is ImageMagick's sepia tone, as on the live CDN, at a default of 80 and any integer. imgix `sepia` and `monochrome` match the live CDN, with decimals, over 100, and the alpha of the colour.

* Cloudinary `c_crop` places, sizes and cuts its region as the live CDN does: `x_`/`y_` with any gravity, negative offsets, and a decimal making all of `w_`, `h_`, `x_` and `y_` relative.

* Cloudinary `c_crop` and ImageKit `cm-extract` with one side follow the image's aspect ratio, and a region past an edge is cut short there, not moved back.

* imgix `auto=enhance` comes before the adjustments and `monochrome` between `gam` and `sat`, as on the live CDN, and they run in one pass.

* Cloudinary `b_` fills the corners that `a_` leaves around an opaque image before the effect of the component, as on the live CDN.

* Cloudinary `g_auto`, `g_face` and `g_xy_center` with a size and a crop mode that does not crop, and `c_fill_pad` without `g_auto`, are a 400, as on the live CDN.

* Cloudinary `e_replace_color` shifts the colour and keeps the shading, as on the live CDN, instead of painting one flat colour. With no source colour it replaces a prominent one of the image.

* A source with a colour profile of its own, such as a Display P3 phone photo, has the right colours. imgix and Cloudinary keep its profile; Cloudflare, ImageKit and IIIF convert it, and any CMYK source, to sRGB.

* imgix `bri` adds `N`% of the full range, `con` and `sat` scale about mid-grey and the grey, and `gam` is the power `3 ** log2(1 + N/100)`, all in Display P3, as on the live CDN. `gam` ran the wrong way.

* Cloudinary `e_contrast` is a sigmoid, `e_brightness` and `e_saturation` scale the HSL lightness and saturation, and `e_gamma` is `v ** (1 / (1 + N/100))`, with the limits and defaults of the live CDN.

* Cloudflare `brightness` is `v * N`, `contrast` `(v - 127.5) * N + 127.5` and `saturation` a linear mix or an Okhsl boost, as on the live CDN. They were up to 150 levels off.

* Cloudflare `brightness`, `contrast` and `gamma` of `0` change nothing, and one of these or a `saturation` over `255` is a 400, as on the live CDN. A `gamma` of `0` or over 1000 was a 500.

* Cloudflare effects and `dpr` take an empty value, spaces around the number and a bare decimal point, such as `brightness=.9`, as on the live CDN.

* ImageKit's `e-contrast` stretches the lightness from its 1% and 99% points to the full range, as on the live CDN, instead of raising the contrast by 1.1.

* A `:cover` or `:crop` resize by one side scales by that side and cuts nothing off. It scaled to the rounded other side, up to 10 levels off ImageKit on a small image.

* ImageKit trims an image after rotating it, and pads an image that has transparency with transparency, as on the live CDN.

* Cloudflare colours with commas, such as `background=rgb(255,0,0)`, work in `background`, `border` and `draw`. They were a 400, escaped or not, including the `rgba(…)` image_components writes.

* A Cloudflare `draw` background that is not a colour is a 400, not a 500.

* ImageKit's `e-sharpen` and `e-usm` in one stage both apply. `e-contrast` and `e-usm` come after blur, sharpen and the overlay, as on the live CDN.

* ImageKit's `cm-` applies over `c-` in the same stage whichever comes first, as on the live CDN. The last one written used to apply.

* An HTTP source requested while `Image.Supervisor` is not running is a 500 (`:internal`) that says so, and a wrong `:timeout` is named as one, rather than either being a 415.

* An entry evicted from `Image.Plug.DerivativeCache.File` while it is being sent no longer causes a 500 or a response cut short: its body stays on disk for at least a minute.

* The derivative cache's janitor takes time in proportion to the number of entries, not to its square.

* Cloudinary `e_pixelate` and imgix `px` keep the size of the image and follow the live CDNs: blocks grow with `dpr`, stop at 200 and 100 pixels, and without a value are sized from the image.

* An HTTP source that arrives but is not an image gets a 415 (`:unsupported_source_format`) rather than a 502.

* `:request_timeout` covers loading the source and overlays, which could hold a request for over a minute. Overlays load before a render takes its slot, so a slow upstream no longer holds one.

* `SourceResolver.HTTP` applies `:timeout` to connecting and to the response, and no longer retries a failed upstream: a 500 is a 502 at once, not after seven seconds.

* A source resolver that raises or exits gets a 500 (`:internal`) and a logged stack, where it raised out of the plug.

* A JPEG, PNG or GIF source that is cut short, in a file or at an upstream, gets a 415 rather than a cacheable 200 with part of the picture missing, and so does a request that draws one as an overlay.

* A narrow crop of a much larger image, such as `w=100&h=60000&fit=crop`, is cropped before it is enlarged, so it renders in a fraction of a second instead of running out of time.

* A result with a side longer than its format takes, such as 65500 pixels for JPEG, gets a 413 rather than a 500. With `format=auto` it falls back to a format that takes it.

* Numbers too large to calculate with get a 400 or are limited in every provider, where they raised or gave a 500. So does a Cloudflare `trim` that removes the whole image.

* `Draw` overlays given one side are checked against `:max_pixels` at their full size, and ImageKit `e-shadow` offsets run from -100 to 100, with `N` for a minus sign.

* `Vary: Accept` is sent only when `Accept` chooses the format, and no longer replaces a `Vary` the host has set, such as `Origin`.

* The `ETag` header is in double quotes, as HTTP requires, `If-None-Match: *` answers 304, and `format=auto` reads every `Accept` header and does not send a type it refuses with `q=0`.

* The ETag covers every overlay. Past the seventh, a change of overlay left it the same, so a cache, the derivative cache included, could answer with another URL's image.

* A streamed response that cannot be finished, because the client is too slow for `:request_timeout` or the encode fails, is aborted (`Image.Plug.IncompleteResponseError`). It ended as a complete 200 with an ETag, so caches kept the cut-off image.

* An encode that fails before its first byte, such as a WebP wider than 16383 pixels, is answered as an error, not an empty 200. HTTP/1.0 clients get the whole body with a `content-length`.

* Cloudinary transformations with a decimal point, such as `dpr_2.0` or `w_0.5`, are read; they gave a 404. Folders such as `2024_trip` or `Photos_1` are part of the source, as on Cloudinary, and no longer refused.

* `dpr` may be a decimal such as `1.5` in every provider; it was refused, or a 404 on Cloudinary. Cloudflare's is kept between 1 and 3.

* Relative sizes such as imgix `w=0.5`, ImageKit `w-0.5` and Cloudinary `w_0.5` give the sizes the live CDNs do, as do decimal Cloudinary `a_`, `r_`, `bo_`, `o_`, `q_` and `c_crop` offsets.

* imgix, Cloudinary and ImageKit URLs with no transforms, and imgix `?auto=format` alone, keep transparency and the right format; they were always an opaque JPEG.

* A GIF source keeps its format where the source's format is used; it became a PNG, or a JPEG with `on_error: :fallback_to_source`.

* An imgix signature made for one URL no longer verifies for that URL with parameters added, which a property of MD5 allowed without the token.

* imgix URLs with a parameter that is not imgix's, such as the `?vsn=d` of a Phoenix static path, are served; they gave a 400. Parameters imgix defines and image_plug does not implement are still refused, now as `:unsupported_option`.

* The other names imgix has for its parameters, such as `width` for `w` and `mono` for `monochrome`, are read.

* A colour that is not one is an `:invalid_option` error (400) in every provider; borders, backgrounds and replaced colours gave a 500, as did every named border colour on Cloudinary, imgix and ImageKit.

* Borders match the live CDNs: imgix draws inside the image, `dpr` scales those of imgix and Cloudinary, and translucent colours keep their opacity and blend as light on imgix. `Image.Plug.Pipeline.Operations.Border` gains `:placement`, `:order` and `:radius`.

* Cloudinary `b_` shows behind rounded corners, opacity and translucent borders, and `dpr_` scales `r_` and the stages Cloudinary scales, not only its own. `Image.Plug.Pipeline.Operations.Background` gains `:order`.

* Cloudinary `e_vignette` fades to transparency as the live CDN does, with its default of 20; it darkened the corners. `r_max` cuts an ellipse, not a pill, and `r_` borders have the live radius.

* ImageKit JPEGs are black behind transparency, with white rotation corners, as on the live CDN; both were white. `Operations.Format` gains `:matte`, and `Operations.Rotate` `:jpeg_corners`.

* Sizes round as the live CDNs' do: a side worked out with `dpr` is rounded once, not doubled, and Cloudflare's are rounded down, with a new `:rounding` field on `Operations.Resize`.

* Padded images sit where the live CDNs put them: Cloudinary `g_`, `x_` and `y_` and ImageKit `fo-` place them, and the spare pixel is on the right side. `Operations.Resize` gains `:x_position`, `:y_position` and `place_padding/2`.

* imgix `rot` turns a padded image and not its padding, and the image is rounded up to whole pixels.

* ImageKit `cm-pad_extract` cuts where `fo-`, `x`/`y` or `xc`/`yc` say, is an ordinary resize with one side, and `b-` drops its padding and that of `cm-pad_resize`. One of `x` and `y` or `xc` and `yc` no longer needs the other.

* Cloudinary relative sides with `dpr_`, such as `w_0.33,dpr_2.0`, round to the nearest pixel as the live CDN's do; they could be one or two pixels short.

* Cloudinary signatures are checked when the plug has a `:mount` or is forwarded to; a forged one was accepted there when signing was not required.

* A version in a Cloudinary URL (`v1234/cat.jpg`) is dropped, as Cloudinary does; it was read as a folder.

* Rounded corners on a 16-bit image left it almost transparent.

* `Operations.ReplaceColor` puts a colour into a greyscale image; it wrote the matching grey. A coloured `:from` no longer matches its grey there.

* A colour border or background on a greyscale image is in colour; it was grey.

* Cloudflare `sharpen`, Cloudinary `e_sharpen`, imgix `sharp` and ImageKit `e-sharpen` render at the live CDN's strength, and ImageKit `e-usm` uses all four of its values. `Image.Plug.Pipeline.Operations.Sharpen` gains `:method` and the fields of an unsharp mask.

* Blurring or sharpening a transparent image no longer shows the colour hidden by transparent pixels at its edges, as on the live CDNs. The fix is in `Image.blur/2` and `Image.sharpen/2`.

* imgix `blur` and Cloudinary `e_blur` render at the live CDN's strength: imgix was ten times too weak. `Image.Plug.Pipeline.Operations.Blur` gains `:mask`, `:light` and `:edges` for how each CDN blurs.

* **Security**: `Image.Plug.SourceResolver.HTTP` checks `:allowed_hosts` on every redirect, not only the first URL, so an allowed host can no longer send it to an internal one. List every host your sources redirect to.

* A `draw` URL that cannot be fetched, such as one with port 99999, is an `:invalid_option` error handled by `:on_error`; it raised, giving a 500.

* Cloudflare `blur=<n>` renders at the live CDN's strength for small values: `blur=1` was too weak to see. `n` rounds to a whole pixel radius.

* ImageKit blur is read from `bl-<n>`, as ImageKit defines it, at the strength the live CDN renders. `e-blur`, which ImageKit ignores, is now an unknown option.

* imgix `fit=clamp` fills the box by repeating the image's edge pixels, through a new `:pad_extend` resize fit; it was treated as `fit=clip`.

* imgix watermarks honour every `mark-*` parameter (size, fit, alignment, padding, position, anchor, opacity, rotation, tiling, gates), up to four `mark[N]` layers and `mark-base`, as measured on the live CDN; only `mark` was read before.

* Cloudinary (`/`) and ImageKit (`:`) chained transformations apply each stage to the result of the one before; the stages collapsed into one, last write winning. Stages are separated by the new `Image.Plug.Pipeline.Operations.Stage`.

* Padding takes the background colour (`background`, `b_`, `bg-`, `bg`, imgix `fill-color`) and each CDN's default; it was always white. imgix `fill` pads only with a colour, as imgix does.

* imgix 4- and 8-digit hex colours are read alpha first, and ImageKit's `RRGGBBnn` as a percentage opacity.

* Variant persistence configured as documented was ignored. It now goes in `config :image_plug, :variant_persistence` or `ETS.child_spec/1`'s `:persistence`, and init refuses it among the `:variant_store` options.

* A resolver's `immutable?: true` now gives `Cache-Control: public, max-age=31536000, immutable`; it was documented but did nothing.

* IIIF: a bare identifier redirects to its `info.json` with a 303, and `!N` mirrors before rotating, as `info.json` already advertised.

* `format=auto` chooses AVIF or WebP only when the `Accept` header names it, not for `image/*` or `*/*`, and the ETag now always names the format the body is in; a derivative cache could serve AVIF to a client that asked for WebP.

* A resize given one side lands on it exactly: `width=400` of a 1000×666 image gave 399×266 for the contain, scale-down and pad fits.

* ImageKit `cm-pad_extract` never scales, with the new `:pad_extract` fit: it pads where the image is smaller than the box and cuts where it is larger.

* Sources and overlays are turned upright from their EXIF orientation before any op, as the CDNs do; a resize of a rotated photo came out at the wrong size. Cloudinary `a_ignore` and imgix `orient` (and `or`) override it, and IIIF `info.json` reports the upright size.

* Cloudflare `fit=pad`, on the image or a `draw=` layer, no longer enlarges the image within the canvas, as Cloudflare documents.

* A trim colour is honoured: imgix `trimcolor` with `trim=color` was ignored. ImageKit `t-` is trim, not a named transformation (`n-`).

* Cloudflare, Cloudinary and ImageKit rotate before resizing, so the size refers to the rotated image, and Cloudflare flips before rotating. JPEG output flattens transparency onto white.

* Cloudinary `c_crop` cuts the region from the original without resizing (`:extract`, with `x_`/`y_` as its top-left corner), and `c_lfill` fills without enlarging (`:crop`).

* imgix `fit=min` crops to the requested aspect ratio without enlarging, with the new `:aspect_crop` fit, which also serves Cloudflare `fit=aspect-crop`.

* `Image.Plug.FaceAware.face_crop/2` and `pixelate_faces/2` return an error for an out-of-range argument instead of raising, and `Image.Plug.init/1` raises `ArgumentError`, not `CaseClauseError`, for a non-atom `:otp_app`.

* The ETag, and so the derivative cache key, now covers the image_plug, `image`, `vix`, `image_vision` and libvips versions. An upgrade no longer serves renders from before it or answers `304` for changed bytes.

* The ETag now covers each `draw` overlay's identity, so replacing an overlay file gives a new ETag and a fresh render.

* `Image.Plug.Capabilities` probes AVIF, TIFF and JP2 support once, when the renderer starts, instead of writing `:persistent_term` on first use.

* With `otp_app:`, the plug reads its configuration on each request instead of memoising it in `:persistent_term`, so a change to the application environment applies from the next request.

* `SourceResolver.HTTP` seeds the ETag with the upstream `ETag`, or `Last-Modified`, from the same GET (a `HEAD` for overlays), so a changed upstream image gets a new ETag and derivative cache key.

* The `:render_error_image` placeholder is drawn without libvips' SVG loader, so it no longer degrades to a 1×1 PNG when the host blocks untrusted loaders.

* `Image.Plug.FaceAware.pixelate_faces/2` keeps the image's bands instead of adding an alpha band, and overlapping faces are pixelated once.

* A `fit: :cover` or `:crop` resize with a compass or focal-point gravity crops at that gravity; it used to crop at the centre.

* Cloudinary `g_xy_center` accepts `x`/`y` in source pixels, as Cloudinary does, and centres the crop there; it used to reject them.

* imgix `crop=focalpoint` centres the crop on `fp-x`/`fp-y` (the new `{:focal, x, y}` gravity), as imgix does, rather than placing it by the slack fraction.

* ImageKit `c-maintain_ratio`, the default, crops to the requested size instead of fitting inside it; `x`/`y` (top-left) and `xc`/`yc` (centre) place the crop, with or without `fo-custom`.

* ImageKit `c-at_least` covers the requested size without cropping (the new `:outside` fit), and `cm-extract` cuts it from the original without resizing (`:extract`).

* `draw` overlays apply their `opacity`, `background`, `repeat`, `gravity` and `fit` (`pad`, `scale_down`), and an opaque base stays opaque.

## [v0.4.0] — 2026-12-11

### Breaking changes

* Requires Image 1.0 (`{:image, "~> 1.0"}`).

### Fixed

* A border trim of a uniform image returns the image unchanged again, rather than failing the request. Image 1.0 reports it as `:nothing_to_trim`.

* A variant stored with `never_require_signed_urls?: true` is now served without a signature when signing is required. The flag was stored but never read.

* Compiling without Req no longer warns that `Image.from_req_stream/2` is undefined. The HTTP source resolver already checks for Req at runtime.

## [v0.3.0] — 2026-11-29

### Breaking changes

* Sources are now refused by default unless they are JPEG, PNG, WebP, AVIF, HEIF or GIF (415), and output or source sizes beyond `:max_pixels` or `:max_source_pixels` get a 413. Add formats with `:allowed_formats` and raise the limits to serve what was served before.

* IIIF sizes without `^` that are larger than the region now get a 400 instead of an upscaled image, and a request that runs out of time before rendering gets a 504.

### Added

* `Image.Plug.Renderer` runs every render in a supervised task, at most `config :image_plug, :max_concurrency` at once, with the rest queued; a host can own it with `runtime: false`. Hosts pick a renderer per mount with `:renderer`.

* A derivative cache: `:derivative_cache` stores each complete render under its ETag and answers repeats without libvips. `Image.Plug.DerivativeCache.File` keeps entries on disk under `:max_bytes` with a supervised janitor.

* `Image.Plug.VariantStore.ETS.child_spec/1` lets a host that uses `runtime: false` start the variant table's owner in its own tree.

### Changed

* Requires `image ~> 0.73` and calls `Image.multiply_alpha/2` in place of `Image.opacity/2`, which `image` 0.75 deprecates.

### Fixed

* `:max_pixels` is now enforced: a resize, pad, border, rotation or overlay size that would exceed it gets a 413 `:output_too_large` before libvips allocates, in every provider grammar. A new `:max_source_pixels` option (default 250 MP) refuses oversized sources the same way.

* `SourceResolver.File` gains `:allowed_paths` (globs or regexes) and both resolvers gain `:allowed_formats`, which identifies formats by content and defaults to raster formats, so SVG and PDF are refused. The File resolver now also refuses symlinks that lead outside its root, as documented.

* The `:fallback_to_source` response now follows the request's metadata policy instead of keeping every tag, so GPS no longer ships. `metadata: :copyright` now strips every tag but orientation when the EXIF cannot be read, instead of keeping them all.

* Named variants now work through the Cloudflare hosted form with the file resolver: `SourceResolver.File` (and `Composite` without a `:hosted` resolver) reads the image id as a path, and an id may contain `/`.

* A TIFF source allowed by `:allowed_formats` is no longer refused where libvips is built without ImageMagick, as the precompiled libvips is; TIFF and BigTIFF are recognised by their magic bytes.

* Image responses no longer carry `charset=utf-8` in their content type; JSON responses drop it too, and only `text/*` keeps it.

* IIIF sizes without `^` no longer upscale: `!w,h` stops at the region's own size, and `w,`, `,h`, `w,h` or `pct:n` larger than the region get a 400, as the Image API requires.

* Cloudflare URLs whose options set only the output (`format=webp`, `format=json`, `quality=60`) are no longer ignored and served as JPEG.

* Seeding a variant with a plain options string (`config :image_plug, variants: [{"thumbnail", "width=200"}]`, as the README shows) no longer crashes the application at start; an unrecognised seed is logged and skipped.

* `:request_timeout` is now enforced: a request still waiting for a render slot gets a 503 `:overloaded` with `retry-after`, and a render still running gets a 504.

* The README and guides install `{:image_plug, "~> 0.3.0"}` instead of `"~> 0.1"`, and the face-aware guide names `image_vision ~> 0.4.0` with its `nx`/`exla ~> 0.12` floor.

## [v0.2.1] — 2026-08-19

### Added

* `Image.Plug` accepts `otp_app: :my_app` to read its configuration from the application environment on the first request instead of at compile time, so an Elixir release can configure the plug (for example a runtime `:mount` path) from `config/runtime.exs`. Inline options act as defaults overridden per key; an optional `:key` overrides the config key.

### Fixed

* `Image.Plug` no longer serves a visible error image from a mix release when `:on_error` is left at its default `:auto`. Mix is stripped from releases by design, so `Mix.env/0` was unavailable and env detection fell through to the dev-time `:render_error_image` policy. `:auto` now maps an undetected env to the production-safe `:fallback_to_source`, matching the behaviour of an explicit `config :image_plug, :env, :prod`. Thanks to @sntran for the report. Closes #3.

## [v0.2.0] — 2026-07-22

### Changed

* Requires `image ~> 0.72` and adopts its unified `:background` option (replacing the removed `:background_color`) in the background, border and pad pipeline operations.

### Fixed

* `Image.Plug` now passes through requests whose URL the provider does not recognise as an image request, returning the connection untouched and un-halted so the host application's remaining plugs handle it. This applies uniformly across all bundled providers (Cloudflare, imgix, Cloudinary, ImageKit and IIIF): a request only errors when its URL names the provider's image grammar but is malformed. Previously every non-image URL produced an error response, so mounting `plug Image.Plug` ahead of a Phoenix router intercepted all routes. Thanks to @sntran for the report. Closes #2.

* `Image.Plug` now halts the connection after sending a response. Previously a served or errored request left the connection un-halted, so a following plug in an endpoint pipeline sent again and raised `Plug.Conn.AlreadySentError`.

### Documentation

* Documents how to mount `Image.Plug` inside a larger Phoenix router, explaining passthrough routing and the role of the provider `:mount` prefix. See the [usage guide](https://hexdocs.pm/image_plug/usage.html#mounting-in-phoenix).

## [v0.1.0] — 2026-05-23

### Adds

* A canonical, provider-neutral **pipeline IR** with `Trim`, `Background`, `Resize`, `Rotate`, `Flip`, `Border`, `Adjust`, `Colorspace`, `IccTransform`, `Sepia`, `Tint`, `ReplaceColor`, `Posterize`, `Pixelate`, `Blur`, `Sharpen`, `Draw`, `Segment`, `Vignette`, `Fade`, `Rounded`, `DropShadow`, `Opacity`, `Orientation`, `Enhance` ops, plus a `Format` struct for output configuration. The pipeline normaliser enforces a Sharp-style canonical order and per-op no-op detection.

* A pluggable **`Image.Plug.Provider`** behaviour with four implementations out of the box:

  * **Cloudflare Images** — recognises `/cdn-cgi/image/<options>/<source>` and `imagedelivery.net/<account>/<image-id>/<variant-or-options>`; parses the documented option set including a `draw=` URL grammar for overlays.

  * **imgix** — query-string format with the documented option set.

  * **Cloudinary** — `<account>/image/upload/<options>/<source>` with multi-stage chained transforms (flattened to one comma-joined option set in v0.1).

  * **ImageKit** — both URL forms (path-prefix `tr:...` and query-string `?tr=...`).

  * **IIIF Image API 3.0 provider** — targets [Compliance Level 2](https://iiif.io/api/image/3.0/compliance/). Parses the standard `<prefix>/<id>/<region>/<size>/<rotation>/<quality>.<format>` form plus the `<prefix>/<id>/info.json` discovery document. Mount with `forward "/iiif/3", Image.Plug, provider: {Image.Plug.Provider.IIIF, []}`. See `guides/iiif_conformance.md` for the per-segment compliance matrix.

* Each adapter ships with a documented per-option **conformance matrix** (`✅` / `⚠️` / `❌`) under `guides/`.

### Pipeline operations

* **Resize family** — `:contain`, `:cover`, `:crop`, `:pad`, `:scale_down`, `:squeeze` fit modes; gravity (named, compass, focal-point); DPR; aspect-ratio shortcuts (ImageKit `ar-W-H`).

* **Geometry** — rotate (multiples of 90°), flip, trim (border-aware and explicit), border, EXIF orientation override (`Image.set_orientation/2`).

* **Colour** — brightness, contrast, saturation, gamma; sepia (`Image.sepia/2`); single-colour tint (`Image.tint/2`); colourspace conversion (`Image.to_colorspace/2`); ICC-profile-driven conversion via `Ops.IccTransform` (`Image.to_colorspace/3`); colour replace (`Image.replace_color/2`); content-aware enhance (`Image.enhance/2`).

* **Pixel-domain effects** — pixelate (`Image.pixelate/2`); posterize / cartoonify (`Image.posterize/2`); blur and sharpen.

* **Mask & alpha** — vignette (`Image.vignette/2`); fade (`Image.fade/2`); rounded corners via SVG mask (`Image.rounded/2`); drop shadow (`Image.drop_shadow/2`); mid-pipeline opacity (`Image.opacity/2`).

* **Face-aware crop & pixelation** — `Resize{gravity: :face}` (Cloudflare `g=face`, imgix `fit=facearea` / `crop=faces`, Cloudinary `g_face`, ImageKit `fo-face`) pre-crops to the most prominent detected face when the optional [`:image_vision`](https://hex.pm/packages/image_vision) dependency is loaded. `face_zoom` (Cloudflare `face-zoom`, ImageKit `z-`) controls how much context surrounds the face. `Ops.PixelateFaces` (Cloudinary `e_pixelate_faces`) pixelates only the face regions. Without `:image_vision`, face-aware ops fall back to libvips' `:attention` saliency crop or no-op silently — the wire-up never errors on missing dependency.

* **Overlays** — `Draw` op with multi-layer composition; per-layer source resolution, sizing, rotation, and positioning.

* **Output format** — JPEG (baseline + progressive), PNG, WebP, AVIF, JSON (metadata endpoint), `:auto` (Accept-driven negotiation). Per-format encoder flags: `:lossy`, `:progressive`, `:chroma_subsampling`. Selective EXIF preservation via `metadata=:copyright` (preserves copyright + orientation through the strip).

### Streaming & performance

* **Streaming decode** — `Image.open/2` for files, `Image.from_req_stream/2` for HTTP via Req. Source bytes are progressively decoded by libvips.

* **Streaming encode** — `Image.stream!/2` piped through `Plug.Conn.send_chunked/2` so the encoded body never materialises in BEAM memory.

* **AVIF soft fallback** — requests for `format=avif` on libvips builds without libheif/AV1 support encode as WebP and tag the response with `x-image-plug-format-fallback: avif->webp`. Detected once at boot via `Image.Plug.Capabilities.probe/0`.

### Cache & HTTP semantics

* **Strong ETag** derived from the source's `etag_seed` and the normalised pipeline's fingerprint. Conditional `If-None-Match` GETs return `304 Not Modified` without invoking libvips.

* **Sensible defaults** for `Cache-Control` and `Vary: Accept` (the latter on `format=auto`).

### Variants

* **`Image.Plug.VariantStore`** behaviour with an **ETS-backed default**; the implicit `"public"` variant is always seeded.

* **`Image.Plug.VariantStore.Persistence`** behaviour with `Image.Plug.VariantStore.Persistence.File` (JSON-on-disk with atomic writes). Variants hydrate on boot; write-through on every CRUD.

* **`Image.Plug.Admin`** exposes the variant CRUD over HTTP/JSON.

### Security

* **HMAC-SHA256 signed URLs** via `Image.Plug.Signing` and the plug's `:signing` config; supports key rotation and optional `?exp=<unix-seconds>` expiry. URL format wire-compatible with Cloudflare's hosted signed URLs (same `sig` / `exp` parameter names, same algorithm).

* **Provider-specific signing** for imgix (HMAC-SHA256 `?s=`), Cloudinary (SHA-256 `s--<sig>--` in-path segment, 32 url-safe-base64 chars), and ImageKit (HMAC-SHA1 `?ik-s=` + `?ik-t=`). All wire-format-compatible with the hosted services.

### Telemetry & error handling

* **Per-request telemetry** under `[:image_plug, :request, :start | :stop | :exception]`.

* **Friendly error policy**: a placeholder PNG in dev (so broken URLs render visibly in the browser) and a stream of the original source bytes in prod (so a transform bug doesn't break the page).

### Companion library

* For Phoenix LiveView markup that builds against the same URL grammar, see [`image_components`](https://hex.pm/packages/image_components) — `<.image>` and `<.picture>` components with responsive `srcset`, lazy loading, blurhash placeholders, and art-direction.

See [the README](https://hexdocs.pm/image_plug/readme.html) and the [user guide](https://hexdocs.pm/image_plug/usage.html) for setup, configuration, and security guidance. The four `*_conformance.md` guides under `guides/` document per-option support for each provider.
