# Plan 0005 — Shrink-on-load

**Status:** implemented (v0.5.0), 2026-12-13

Kip, 2026-12-13: shrink-on-load is a large performance and memory win with libvips, so image_plug uses it wherever it does not change what a CDN does.

Whole-image fits, placed crops and squeezes on every provider are done (2026-12-13). A `Background` before the resize rides along for an opaque source. Crops by faces or saliency, crops placed in pixels and Cloudinary's whole-pixel crops decode the whole source.

## Problem

Today a resolver decodes the whole source (`Image.open/2`, `Image.from_req_stream_with_response/2`) and the interpreter then resizes it. libvips can instead decode JPEG at 1/2, 1/4 or 1/8 size (libjpeg DCT scaling, `shrink`) and WebP at any scale (libwebp, `scale`), and only reduce the rest. A 6000 px JPEG asked for at 300 px then decodes 750 px instead of 6000 px: about 64 times less memory and time in the decode.

It is also what ImageKit does. Measured on 2026-12-13 against live `f-png,lo-true` samples (mean / max difference out of 255):

| Source and URL | Decoded whole (now) | `thumbnail_buffer` (shrink-on-load) |
|---|---|---|
| ImageKit WebP 600 px, `w-300` | 1.58 / 22 | 0.0 / 0 |
| ImageKit JPEG 1000 px, `w-250` | 0.57 / 9 | 0.0 / 0 |
| ImageKit JPEG 1000 px, `w-500` | 0.0 / 0 | 0.0 / 0 |
| ImageKit JPEG 1000 px, `w-333` | 0.66 / 16 | 0.66 / 16 |
| Cloudinary `sample.jpg`, `w_216` | 1.42 / 28 | 1.37 / 28 |
| imgix `hotairballoon.jpg`, `w=500` | 0.94 / 63 | 0.82 / 64 |

Cloudinary and imgix are not libvips either way; shrink-on-load moves them slightly closer. Cloudflare has not been measured.

## What libvips `thumbnail` does

* Reads the header, computes the target from the original size, then reopens with a loader option.

* JPEG: the largest `shrink` of 8, 4 or 2 that leaves at least a factor of 2 for the final reduce (`shrink >= 16` gives 8, `>= 8` gives 4, `>= 4` gives 2, otherwise 1). The final reduce is lanczos3 to the exact target.

* WebP: `scale` set to the exact factor, so libwebp decodes straight to the target size.

* Other formats: no shrink (PNG, GIF), or a pyramid level (TIFF, HEIF thumbnails), not needed here.

## Design

### In Image

`Image.open/2` (and `from_binary/2` and the Req stream forms) could not use `:shrink`, because the factor depends on the source's size, which is only known once the header is read, and a stream's bytes are gone by then. The option belongs in Image (rule 9):

* `:shrink` also takes a function of the header-only image that returns the factor. Image opens the header, calls it, and reopens from the bytes it already holds with the loader option the format takes (`shrink` for JPEG and UltraHDR, `scale` for WebP, nothing for other formats).

* Recording the original size on the image was dropped: setting a header field goes through `Vix.Vips.MutableImage`, which decodes the whole image. The caller learns the size from the header image its function is given.

### In image_plug

1. **When it is allowed.** `Pipeline.ShrinkOnLoad.shrink_function/1`: ImageKit, Cloudinary and imgix pipelines whose first operation, after any `Orientation`, is a `Resize` that scales the whole image (`:contain`, `:scale_down`, `:squeeze`, the pad fits, or `:cover`/`:crop` with one side and no whole-pixel cut), without `:face`/`:auto` gravity or `largest?`. A `Background`, `Trim` or `Crop` before it keeps the whole decode. Overlay sources keep the whole decode.

2. **The factor.** The larger ratio of the source to the scaled size, which is the side the box binds, as libvips takes it. The scaled size comes from `Interpreter.scaled_size/2`, which runs the resize without its padding on a lazy `black` stand-in of the source's size that libvips never computes. An animated header gives 1.

3. **Loading.** `Image.Plug` passes the function to `c:load/2` as `:shrink`, as it does `:pages`. `File`, `HTTP` and `Composite` pass it on to Image. A resolver that ignores it decodes the whole image, which serves the same response more slowly. The function sends the header size to the loading process when it shrinks, and it reaches the meta as `:source_size`.

4. **Sizes.** The interpreter scales the shrunk image to the size the resize would scale the whole source to, then runs the resize with its sides in pixels of the source, so it only pads or places. The output size never changes with the shrink.

5. **Per CDN.** On for ImageKit (exact) and Cloudflare JPEG (closer). On for Cloudinary and imgix, which differ from live about as much either way (imgix `frog.jpg`: `w=300` 0.52 whole against 0.67 shrunk, `w=600` 0.52 against 0.46). Off for a WebP on Cloudflare, which decodes it whole (0.80 whole, 1.90 shrunk). On for IIIF, whose API defines only the size.

6. **Crops.** A cover with both sides is prescaled to its covering size (`Interpreter.scaled_size/2`, rounded as the provider rounds it) and then only cut. Eligible when the gravity is a compass point or relative (`{:xy, _, _}`, `{:focal, _, _}`) and the position offsets are 0; not for `whole_pixels?` (Cloudinary), which cuts source pixels first.

7. **Squeeze.** Shrunk by the smaller of its two reductions, so that neither side is enlarged after the decode.

### Interactions to check

* Animations (`pages: :all`): WebP `scale` applies to every frame; JPEG has none.

* EXIF orientation: libjpeg shrinks before the rotation, so sizes swap as now.

* UltraHDR gain maps: the map is decoded at its own size; check Image keeps it aligned after a shrink.

* ICC profiles, `fail_on: :truncated`, the source `ETag` and `:max_pixels` (compare the original size).

## Tasks

* [x] **Crops** — `:cover` and `:crop` with both sides and a compass gravity or relative point. ImageKit moves closer to live (1.33 → 1.22, one crop 0.38 → 0.00), imgix either way within 0.4, Cloudflare closer (0.88 → 0.59). 2026-12-13.

* [x] **Pads with a background** — a `Background` before the resize changes nothing in an opaque source, so the source is shrunk and the background runs after the scale; a source with alpha is decoded whole. 2026-12-13.

* [x] **Cloudflare and IIIF** — Cloudflare JPEG closer (0.83 → 0.59, 1.37 → 0.63), WebP whole; IIIF on. A squeeze was shrunk by its larger reduction and enlarged after; fixed. 2026-12-13.

### Done

* [x] **Image API** — `:shrink` takes a function of the header image (`Image.open/2`, `from_binary/2`, Req streams). 2026-12-13.

* [x] **Eligibility** — `Pipeline.ShrinkOnLoad`. 2026-12-13.

* [x] **Interpreter sizes** — the shrunk image is scaled to the size of the whole-source resize. 2026-12-13.

* [x] **Resolvers** — `File`, `HTTP` and `Composite` pass `:shrink` on; the behaviour documents it. 2026-12-13.

* [x] **Measure** — ImageKit `w-300` on a WebP and `w-250` on a JPEG now match live exactly (0.0 / 0, from 1.58 / 22 and 0.57 / 9); Cloudinary and imgix move slightly closer. An 18 MP JPEG at `w-300` renders in 82 ms instead of 109 ms, with 84 MB less peak memory. 2026-12-13.
