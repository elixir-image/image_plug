# Animated sources

**Status:** in progress, 2026-12-13

Kip chose, on 2026-12-13, to animate on all providers in 0.5.0 rather than serve the first frame, which every provider did until then (D5 in the independent review).

## What the live CDNs do

* **Cloudinary** — measured on `demo/kitten_fighting.gif` (140 frames), 2026-12-13. An animated GIF or WebP keeps every frame for `f_gif`, `f_webp` and no `f_`, through `w_200`. `f_auto` serves an animated AVIF (an `avis` sequence) to a browser that accepts AVIF, and animated WebP to one that accepts WebP. `f_png` and `f_jpg` give the first frame.

* **imgix, ImageKit, Cloudflare** — no public animated source was found to measure. Their documentation: imgix animates and has `frame=1` for the first frame; ImageKit applies transformations to every frame; Cloudflare keeps the animation unless `anim=false`.

## What libvips and Image can do

* `pages: :all` opens every frame as one tall image with `page-height`, `delay` and `loop`.

* `Image.map_join_pages/2` runs a function on each frame as an ordinary image and joins them, keeping `delay` and `loop` (measured).

* GIF and WebP are written as animations. AVIF is written as a collection of still images (brand `avif`, not `avis`), which a browser shows as its first frame, so image_plug cannot serve an animated AVIF.

## Decisions

* **Load all frames only when the request could animate** — `anim?` on and an output type of GIF, WebP or automatic. Overlays always load their first frame.

* **Keep the animation only for GIF and WebP output** — after loading, the first frame is cut out for any other chosen type, before anything reads the image's size.

* **Automatic format with an animation** picks animated WebP when `Accept` names it, and otherwise GIF, never AVIF.

* **Every frame runs the whole pipeline** with `Image.map_join_pages/2`, because most operations (rotate, pad, border, blur, overlays) treat a tall image as one image. Content-dependent choices (trim, faces, saliency, `b_auto`) are made per frame.

* **Frames that come out different sizes** (a trim that differs per frame) serve the first frame, rather than a broken animation.

* **`:max_pixels` counts every frame** — each frame's operations get `div(max_pixels, frames)`.

* **First-frame parameters** — Cloudflare `anim=false`, imgix `frame=1` and Cloudinary `pg_<n>` give a still image. IIIF is a still-image API and never animates.

* **Cloudinary `pg_`, as measured** — an integer, a fraction dropped (`2.9` is 2), and `+2`, `.5`, `1e1` refused with a 400. `1` to the frame count pick that frame, `0` the last and `-1` the one before it; a number past either end keeps the animation. A still image refuses any frame but `1` with a 400.

* **Image dependency** — `Image.open/2` on a stream refused `:pages` for JPEG and PNG, so the resolvers could not pass it for every source. Kip chose to fix that in Image (2026-12-13).

## Tasks

* [x] **Resolvers** — `SourceResolver.File` and `.HTTP` take a `:pages` option for `Image.open/2`.

* [x] **Plug** — load with `pages: :all` when the request could animate, and cut to the first frame when the chosen format cannot animate.

* [x] **Interpreter** — per-frame execution with the frame-size guard and the per-frame pixel budget.

* [x] **Encoder** — automatic format skips AVIF for an animation.

* [x] **Providers** — imgix `frame=1`, Cloudinary `pg_<n>`, IIIF without animation.

* [x] **Tests, guides, CHANGELOG** — replace the "first frame" statements of D5.
